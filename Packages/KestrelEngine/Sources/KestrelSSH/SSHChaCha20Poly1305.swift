// Pure-Swift ChaCha20 (RFC 8439 / D. J. Bernstein's original 64-bit-nonce
// layout) and Poly1305 (RFC 8439) used by OpenSSH's
// `chacha20-poly1305@openssh.com` cipher construction.
//
// The construction follows OpenSSH cipher-chachapoly.c exactly:
//   * 64-byte key split into main key K1 = key[0..<32] and header key
//     K2 = key[32..<64].
//   * The 8-byte packet sequence number is encoded big-endian; OpenSSH feeds
//     it as the 64-bit ChaCha nonce, which in RFC 8439's 96-bit nonce layout
//     is the 12-byte nonce `00 00 00 00 || seq_be64`.
//   * Poly1305 one-time key = first 32 bytes of ChaCha20(K1, counter 0).
//   * The 4-byte packet length is encrypted with K2, counter 0.
//   * The packet body is encrypted with K1, counter 1.
//   * The tag is Poly1305 over encrypted_length || encrypted_body.
import Foundation

enum SSHChaCha20 {
    private static let sigma: [UInt32] = [
        0x6170_7865, 0x3320_646e, 0x7962_2d32, 0x6b20_6574,
    ]

    @inline(__always)
    private static func rotl(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value << count) | (value >> (32 - count))
    }

    @inline(__always)
    private static func quarterRound(
        _ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32
    ) {
        a = a &+ b
        d = rotl(d ^ a, 16)
        c = c &+ d
        b = rotl(b ^ c, 12)
        a = a &+ b
        d = rotl(d ^ a, 8)
        c = c &+ d
        b = rotl(b ^ c, 7)
    }

    @inline(__always)
    private static func loadLE32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    @inline(__always)
    private static func storeLE32(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    /// One 64-byte ChaCha20 keystream block for a 256-bit key, 32-bit block
    /// counter, and 96-bit nonce (RFC 8439 §2.3 layout).
    static func block(key: [UInt8], counter: UInt32, nonce: [UInt8]) -> [UInt8] {
        precondition(key.count == 32)
        precondition(nonce.count == 12)
        var state = [UInt32](repeating: 0, count: 16)
        state[0] = sigma[0]
        state[1] = sigma[1]
        state[2] = sigma[2]
        state[3] = sigma[3]
        for index in 0..<8 {
            state[4 + index] = loadLE32(key, index * 4)
        }
        state[12] = counter
        state[13] = loadLE32(nonce, 0)
        state[14] = loadLE32(nonce, 4)
        state[15] = loadLE32(nonce, 8)

        var x0 = state[0]
        var x1 = state[1]
        var x2 = state[2]
        var x3 = state[3]
        var x4 = state[4]
        var x5 = state[5]
        var x6 = state[6]
        var x7 = state[7]
        var x8 = state[8]
        var x9 = state[9]
        var x10 = state[10]
        var x11 = state[11]
        var x12 = state[12]
        var x13 = state[13]
        var x14 = state[14]
        var x15 = state[15]
        for _ in 0..<10 {
            quarterRound(&x0, &x4, &x8, &x12)
            quarterRound(&x1, &x5, &x9, &x13)
            quarterRound(&x2, &x6, &x10, &x14)
            quarterRound(&x3, &x7, &x11, &x15)
            quarterRound(&x0, &x5, &x10, &x15)
            quarterRound(&x1, &x6, &x11, &x12)
            quarterRound(&x2, &x7, &x8, &x13)
            quarterRound(&x3, &x4, &x9, &x14)
        }
        let summed = [
            x0 &+ state[0], x1 &+ state[1], x2 &+ state[2], x3 &+ state[3],
            x4 &+ state[4], x5 &+ state[5], x6 &+ state[6], x7 &+ state[7],
            x8 &+ state[8], x9 &+ state[9], x10 &+ state[10], x11 &+ state[11],
            x12 &+ state[12], x13 &+ state[13], x14 &+ state[14], x15 &+ state[15],
        ]
        var output = [UInt8](repeating: 0, count: 64)
        for index in 0..<16 {
            storeLE32(summed[index], into: &output, at: index * 4)
        }
        return output
    }

    /// OpenSSH's 64-bit-nonce block function: the sequence number is encoded
    /// big-endian and placed in the low 8 bytes of a 96-bit nonce whose first
    /// 4 bytes are zero (matching OpenSSH `chacha_ivsetup(ctx, seqbuf, ...)`).
    static func block(key: [UInt8], counter: UInt32, sequence: UInt64) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 12)
        for index in 0..<8 {
            nonce[4 + index] = UInt8(truncatingIfNeeded: sequence >> UInt64(56 - index * 8))
        }
        return block(key: key, counter: counter, nonce: nonce)
    }

    /// XORs `data` with the ChaCha20 keystream starting at `counter`
    /// (96-bit nonce layout).
    static func xor(key: [UInt8], counter: UInt32, nonce: [UInt8], data: [UInt8]) -> [UInt8] {
        precondition(key.count == 32)
        precondition(nonce.count == 12)
        var output = [UInt8](repeating: 0, count: data.count)
        var blockCounter = counter
        var offset = 0
        while offset < data.count {
            let stream = block(key: key, counter: blockCounter, nonce: nonce)
            let chunk = min(64, data.count - offset)
            for index in 0..<chunk {
                output[offset + index] = data[offset + index] ^ stream[index]
            }
            blockCounter &+= 1
            offset += chunk
        }
        return output
    }

    /// XORs `data` with the OpenSSH 64-bit-sequence keystream.
    static func xor(key: [UInt8], counter: UInt32, sequence: UInt64, data: [UInt8]) -> [UInt8] {
        var nonce = [UInt8](repeating: 0, count: 12)
        for index in 0..<8 {
            nonce[4 + index] = UInt8(truncatingIfNeeded: sequence >> UInt64(56 - index * 8))
        }
        return xor(key: key, counter: counter, nonce: nonce, data: data)
    }
}

/// Streaming Poly1305 authenticator (RFC 8439 §2.5) using 26-bit limbs in
/// `UInt64` accumulators. All intermediates stay below 2^57, so the carry
/// arithmetic is overflow-free; carries are folded after every block and at
/// finalization.
struct SSHPoly1305 {
    private static let mask26: UInt64 = 0x3ff_ffff

    private let r0: UInt64
    private let r1: UInt64
    private let r2: UInt64
    private let r3: UInt64
    private let r4: UInt64
    private let s1: UInt64
    private let s2: UInt64
    private let s3: UInt64
    private let s4: UInt64
    private let pad0: UInt64
    private let pad1: UInt64
    private let pad2: UInt64
    private let pad3: UInt64

    private var h0: UInt64 = 0
    private var h1: UInt64 = 0
    private var h2: UInt64 = 0
    private var h3: UInt64 = 0
    private var h4: UInt64 = 0
    private var buffer: [UInt8] = []
    private var finished = false

    init(key: [UInt8]) {
        precondition(key.count == 32)
        func load32(_ offset: Int) -> UInt64 {
            UInt64(key[offset])
                | UInt64(key[offset + 1]) << 8
                | UInt64(key[offset + 2]) << 16
                | UInt64(key[offset + 3]) << 24
        }
        r0 = load32(0) & 0x3ff_ffff
        r1 = (load32(3) >> 2) & 0x3ff_ff03
        r2 = (load32(6) >> 4) & 0x3ff_c0ff
        r3 = (load32(9) >> 6) & 0x3f0_3fff
        r4 = (load32(12) >> 8) & 0x00f_ffff
        s1 = r1 * 5
        s2 = r2 * 5
        s3 = r3 * 5
        s4 = r4 * 5
        pad0 = load32(16)
        pad1 = load32(20)
        pad2 = load32(24)
        pad3 = load32(28)
    }

    mutating func update(_ bytes: [UInt8]) {
        precondition(!finished, "Poly1305 update after finalize")
        var offset = 0
        if !buffer.isEmpty {
            let needed = 16 - buffer.count
            let take = min(needed, bytes.count)
            buffer.append(contentsOf: bytes[0..<take])
            offset = take
            if buffer.count == 16 {
                var block = buffer
                block.append(1)
                processFull(block)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        while bytes.count - offset >= 16 {
            // Copy the 16 bytes plus the implicit 0x01 byte into a scratch
            // buffer so the limb packing stays uniform.
            var block = [UInt8](repeating: 0, count: 17)
            for index in 0..<16 { block[index] = bytes[offset + index] }
            block[16] = 1
            processFull(block)
            offset += 16
        }
        if offset < bytes.count {
            buffer.append(contentsOf: bytes[offset...])
        }
    }

    /// Adds one 17-byte block (`16 data bytes + 0x01 marker byte`) to the
    /// accumulator using limbs loaded little-endian from its first 16 bytes
    /// with the marker bit placed at bit 128 (`1 << 24` in limb 4).
    private mutating func processFull(_ block: [UInt8]) {
        precondition(block.count == 17 && block[16] == 1)
        @inline(__always)
        func load32(_ offset: Int) -> UInt64 {
            UInt64(block[offset])
                | UInt64(block[offset + 1]) << 8
                | UInt64(block[offset + 2]) << 16
                | UInt64(block[offset + 3]) << 24
        }
        h0 += load32(0) & Self.mask26
        h1 += (load32(3) >> 2) & Self.mask26
        h2 += (load32(6) >> 4) & Self.mask26
        h3 += (load32(9) >> 6) & Self.mask26
        h4 += (load32(12) >> 8) | (1 << 24)

        let d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
        let d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
        let d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
        let d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
        let d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0

        var carry = d0 >> 26
        h0 = d0 & Self.mask26
        let e1 = d1 + carry
        carry = e1 >> 26
        h1 = e1 & Self.mask26
        let e2 = d2 + carry
        carry = e2 >> 26
        h2 = e2 & Self.mask26
        let e3 = d3 + carry
        carry = e3 >> 26
        h3 = e3 & Self.mask26
        let e4 = d4 + carry
        carry = e4 >> 26
        h4 = e4 & Self.mask26
        h0 += carry * 5
        carry = h0 >> 26
        h0 &= Self.mask26
        h1 += carry
    }

    /// Processes a partial trailing block (`1..15` bytes) with the implicit
    /// high bit appended at the byte after the data (equivalent to the
    /// 0x01 byte in the full-block representation, but placed at `len`).
    private mutating func processPartial(_ bytes: [UInt8]) {
        precondition(!bytes.isEmpty && bytes.count < 16)
        var block = [UInt8](repeating: 0, count: 16)
        for index in 0..<bytes.count { block[index] = bytes[index] }
        block[bytes.count] = 1
        @inline(__always)
        func load32(_ offset: Int) -> UInt64 {
            UInt64(block[offset])
                | UInt64(block[offset + 1]) << 8
                | UInt64(block[offset + 2]) << 16
                | UInt64(block[offset + 3]) << 24
        }
        h0 += load32(0) & Self.mask26
        h1 += (load32(3) >> 2) & Self.mask26
        h2 += (load32(6) >> 4) & Self.mask26
        h3 += (load32(9) >> 6) & Self.mask26
        h4 += load32(12) >> 8  // no 2^128 bit for a partial block

        let d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
        let d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
        let d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
        let d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
        let d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0

        var carry = d0 >> 26
        h0 = d0 & Self.mask26
        let e1 = d1 + carry
        carry = e1 >> 26
        h1 = e1 & Self.mask26
        let e2 = d2 + carry
        carry = e2 >> 26
        h2 = e2 & Self.mask26
        let e3 = d3 + carry
        carry = e3 >> 26
        h3 = e3 & Self.mask26
        let e4 = d4 + carry
        carry = e4 >> 26
        h4 = e4 & Self.mask26
        h0 += carry * 5
        carry = h0 >> 26
        h0 &= Self.mask26
        h1 += carry
    }

    mutating func finalize() -> [UInt8] {
        precondition(!finished, "Poly1305 finalized twice")
        finished = true
        if !buffer.isEmpty {
            processPartial(buffer)
            buffer.removeAll()
        }

        // Final carry chain.
        var carry = h1 >> 26
        h1 &= Self.mask26
        h2 += carry
        carry = h2 >> 26
        h2 &= Self.mask26
        h3 += carry
        carry = h3 >> 26
        h3 &= Self.mask26
        h4 += carry
        carry = h4 >> 26
        h4 &= Self.mask26
        h0 += carry * 5
        carry = h0 >> 26
        h0 &= Self.mask26
        h1 += carry

        // Compute h + -p and select it when h >= p.
        var g0 = h0 + 5
        carry = g0 >> 26
        g0 &= Self.mask26
        var g1 = h1 + carry
        carry = g1 >> 26
        g1 &= Self.mask26
        var g2 = h2 + carry
        carry = g2 >> 26
        g2 &= Self.mask26
        var g3 = h3 + carry
        carry = g3 >> 26
        g3 &= Self.mask26
        var g4 = (h4 + carry) &- (1 << 26)

        var selectMask = (g4 >> 63) &- 1
        g0 &= selectMask
        g1 &= selectMask
        g2 &= selectMask
        g3 &= selectMask
        g4 &= selectMask
        selectMask = ~selectMask
        h0 = (h0 & selectMask) | g0
        h1 = (h1 & selectMask) | g1
        h2 = (h2 & selectMask) | g2
        h3 = (h3 & selectMask) | g3
        h4 = (h4 & selectMask) | g4

        // Pack the 130-bit accumulator into 4 x 32-bit words.
        var word0 = (h0 | (h1 << 26)) & 0xffff_ffff
        var word1 = ((h1 >> 6) | (h2 << 20)) & 0xffff_ffff
        var word2 = ((h2 >> 12) | (h3 << 14)) & 0xffff_ffff
        var word3 = ((h3 >> 18) | (h4 << 8)) & 0xffff_ffff

        // Add the one-time pad modulo 2^128 with carries.
        var sum = word0 + pad0
        word0 = sum & 0xffff_ffff
        sum = word1 + pad1 + (sum >> 32)
        word1 = sum & 0xffff_ffff
        sum = word2 + pad2 + (sum >> 32)
        word2 = sum & 0xffff_ffff
        sum = word3 + pad3 + (sum >> 32)
        word3 = sum & 0xffff_ffff

        var tag = [UInt8](repeating: 0, count: 16)
        func store(_ word: UInt64, at offset: Int) {
            tag[offset] = UInt8(truncatingIfNeeded: word)
            tag[offset + 1] = UInt8(truncatingIfNeeded: word >> 8)
            tag[offset + 2] = UInt8(truncatingIfNeeded: word >> 16)
            tag[offset + 3] = UInt8(truncatingIfNeeded: word >> 24)
        }
        store(word0, at: 0)
        store(word1, at: 4)
        store(word2, at: 8)
        store(word3, at: 12)
        return tag
    }

    static func authenticate(key: [UInt8], message: [UInt8]) -> [UInt8] {
        var mac = SSHPoly1305(key: key)
        mac.update(message)
        return mac.finalize()
    }

    /// Constant-time comparison of two authentication tags. The loop length
    /// depends only on `lhs.count` and combines the count difference.
    static func tagsEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        var diff = UInt64(lhs.count ^ rhs.count)
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = UInt64(index < lhs.count ? lhs[index] : 0)
            let b = UInt64(index < rhs.count ? rhs[index] : 0)
            diff |= a ^ b
        }
        return diff == 0
    }
}
