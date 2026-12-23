import CryptoKit
// SSH binary packet protocol (RFC 4253 §6) with AES-GCM AEAD
// (RFC 5647 / OpenSSH aes128-gcm@openssh.com, aes256-gcm@openssh.com) and
// OpenSSH's chacha20-poly1305@openssh.com construction.
//
// For AES-GCM the packet length field is plaintext AAD; padding_length ||
// payload || padding is encrypted and authenticated with a 16-byte tag. The
// 12-byte nonce starts as the KEX-derived IV and increments its trailing
// 64-bit invocation counter after each packet.
//
// For chacha20-poly1305@openssh.com the 4-byte packet length is encrypted
// with the header key K2, the body with the main key K1 (counter 1), and
// Poly1305 authenticates the encrypted length and encrypted body. Both
// ciphers use the running SSH packet sequence number (which never resets
// across NEWKEYS/rekey) where the construction calls for it.
//
// No unencrypted ("none") cipher is ever offered or accepted after NEWKEYS.
import Foundation

/// Supported transport cipher suites.
public enum SSHCipherSuite: String, Equatable, Hashable, Sendable {
    case aes128GCM = "aes128-gcm@openssh.com"
    case aes256GCM = "aes256-gcm@openssh.com"
    case chacha20Poly1305 = "chacha20-poly1305@openssh.com"

    public var keyLength: Int {
        switch self {
        case .aes128GCM: return 16
        case .aes256GCM: return 32
        case .chacha20Poly1305: return 64
        }
    }
    public var ivLength: Int {
        switch self {
        case .aes128GCM, .aes256GCM: return 12
        case .chacha20Poly1305: return 0
        }
    }
    public var blockSize: Int {
        switch self {
        case .aes128GCM, .aes256GCM: return 16
        case .chacha20Poly1305: return 8
        }
    }
    public var tagLength: Int { 16 }
}

/// Per-direction cipher state used by the packet codec.
protocol SSHPacketCipherState: AnyObject {
    var suite: SSHCipherSuite { get }

    /// Seals a framed packet body (padding_length || payload || padding).
    /// Returns the complete wire packet (header || ciphertext || tag).
    func seal(body: [UInt8], sequence: UInt32) throws -> [UInt8]

    /// Reads one complete packet from `stream` and returns the plaintext
    /// payload. The header length field may itself be encrypted.
    func open(
        from stream: SSHByteStream, deadline: SSHDeadline?, sequence: UInt32,
        maxPacketLength: Int
    ) throws -> [UInt8]
}

/// AES-GCM per-direction state (key + running invocation counter).
final class SSHAEADState: SSHPacketCipherState {
    let suite: SSHCipherSuite
    let key: SymmetricKey
    private var iv: [UInt8]

    init(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws {
        guard suite != .chacha20Poly1305 else {
            throw SSHError.invalidArgument("chacha20-poly1305 uses SSHChaChaPolyState")
        }
        guard key.count == suite.keyLength else {
            throw SSHError.invalidArgument("cipher key has wrong length")
        }
        guard iv.count == suite.ivLength else {
            throw SSHError.invalidArgument("cipher IV has wrong length")
        }
        self.suite = suite
        self.key = SymmetricKey(data: Data(key))
        self.iv = iv
    }

    func nextNonce() throws -> AES.GCM.Nonce {
        let nonceData = Data(iv)
        // Increment the trailing 8-byte invocation counter (RFC 5647).
        var index = iv.count - 1
        while index >= 4 {
            iv[index] &+= 1
            if iv[index] != 0 { break }
            index -= 1
        }
        do {
            return try AES.GCM.Nonce(data: nonceData)
        } catch {
            throw SSHError.cryptoError("invalid AES-GCM nonce")
        }
    }

    func seal(body: [UInt8], sequence: UInt32) throws -> [UInt8] {
        let lengthBytes = SSHPacketCodec.lengthBytes(body.count)
        let nonce = try nextNonce()
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(
                Data(body), using: key, nonce: nonce, authenticating: Data(lengthBytes))
        } catch {
            throw SSHError.cryptoError("AES-GCM seal failed")
        }
        return lengthBytes + Array(sealed.ciphertext) + Array(sealed.tag)
    }

    func open(
        from stream: SSHByteStream, deadline: SSHDeadline?, sequence: UInt32,
        maxPacketLength: Int
    ) throws -> [UInt8] {
        let header = try stream.readExactly(4, deadline: deadline)
        let packetLength = SSHPacketCodec.decodeUInt32(header)
        guard packetLength >= 1, packetLength <= UInt32(maxPacketLength) else {
            throw SSHError.protocolError("invalid SSH packet length \(packetLength)")
        }
        let body = try stream.readExactly(Int(packetLength) + 16, deadline: deadline)
        let ciphertext = Data(body[0..<Int(packetLength)])
        let tag = Data(body[Int(packetLength)...])
        let nonce = try nextNonce()
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw SSHError.protocolError("malformed AEAD packet")
        }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(
                box, using: key, authenticating: Data(header))
        } catch {
            throw SSHError.cryptoError("SSH packet AEAD authentication failed")
        }
        guard plaintext.count == Int(packetLength) else {
            throw SSHError.protocolError("decrypted packet length mismatch")
        }
        return try SSHPacketCodec.parseBody(Array(plaintext), blockSize: suite.blockSize)
    }
}

/// OpenSSH chacha20-poly1305 per-direction state. The 64-byte key is
/// K1 (main key, key[0..<32]) || K2 (header/length key, key[32..<64]);
/// nonces are derived from the running packet sequence number.
final class SSHChaChaPolyState: SSHPacketCipherState {
    let suite: SSHCipherSuite = .chacha20Poly1305
    private let mainKey: [UInt8]
    private let headerKey: [UInt8]

    init(key: [UInt8]) throws {
        guard key.count == 64 else {
            throw SSHError.invalidArgument("chacha20-poly1305 key must be 64 bytes")
        }
        self.mainKey = Array(key[0..<32])
        self.headerKey = Array(key[32..<64])
    }

    /// Poly1305 one-time key: first 32 bytes of ChaCha20(K1, counter 0, seq).
    private func polyKey(sequence: UInt64) -> [UInt8] {
        Array(SSHChaCha20.block(key: mainKey, counter: 0, sequence: sequence).prefix(32))
    }

    func seal(body: [UInt8], sequence: UInt32) throws -> [UInt8] {
        let seq = UInt64(sequence)
        let lengthBytes = SSHPacketCodec.lengthBytes(body.count)
        let encryptedLength = SSHChaCha20.xor(
            key: headerKey, counter: 0, sequence: seq, data: lengthBytes)
        let encryptedBody = SSHChaCha20.xor(
            key: mainKey, counter: 1, sequence: seq, data: body)
        let tag = SSHPoly1305.authenticate(
            key: polyKey(sequence: seq), message: encryptedLength + encryptedBody)
        return encryptedLength + encryptedBody + tag
    }

    func open(
        from stream: SSHByteStream, deadline: SSHDeadline?, sequence: UInt32,
        maxPacketLength: Int
    ) throws -> [UInt8] {
        let seq = UInt64(sequence)
        let encryptedLength = try stream.readExactly(4, deadline: deadline)
        let lengthBytes = SSHChaCha20.xor(
            key: headerKey, counter: 0, sequence: seq, data: encryptedLength)
        let packetLength = SSHPacketCodec.decodeUInt32(lengthBytes)
        guard packetLength >= 1, packetLength <= UInt32(maxPacketLength) else {
            throw SSHError.protocolError("invalid SSH packet length \(packetLength)")
        }
        let rest = try stream.readExactly(Int(packetLength) + 16, deadline: deadline)
        let encryptedBody = Array(rest[0..<Int(packetLength)])
        let tag = Array(rest[Int(packetLength)...])
        let expected = SSHPoly1305.authenticate(
            key: polyKey(sequence: seq), message: encryptedLength + encryptedBody)
        guard SSHPoly1305.tagsEqual(expected, tag) else {
            throw SSHError.cryptoError("SSH packet Poly1305 authentication failed")
        }
        let body = SSHChaCha20.xor(
            key: mainKey, counter: 1, sequence: seq, data: encryptedBody)
        return try SSHPacketCodec.parseBody(body, blockSize: suite.blockSize)
    }
}

/// SSH binary packet framing codec.
///
/// Send-side state is guarded by a lock because channel writers call it from
/// caller threads; receive-side state is touched only by the handshake/reader
/// thread.
final class SSHPacketCodec {
    private let sendLock = NSLock()
    private var sendCipher: SSHPacketCipherState?
    private var receiveCipher: SSHPacketCipherState?
    private(set) var sendSequence: UInt32 = 0
    private(set) var receiveSequence: UInt32 = 0
    private let paddingSource: ((Int) -> [UInt8])?

    /// - Parameter padding: test hook supplying deterministic random padding
    ///   bytes; production passes nil for system randomness.
    init(padding: ((Int) -> [UInt8])? = nil) {
        self.paddingSource = padding
    }

    var hasSendCipher: Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        return sendCipher != nil
    }

    var hasReceiveCipher: Bool {
        receiveCipher != nil
    }

    var sendCipherSuite: SSHCipherSuite? {
        sendLock.lock()
        defer { sendLock.unlock() }
        return sendCipher?.suite
    }

    var receiveCipherSuite: SSHCipherSuite? {
        receiveCipher?.suite
    }

    func makeCipher(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws
        -> SSHPacketCipherState
    {
        if suite == .chacha20Poly1305 {
            return try SSHChaChaPolyState(key: key)
        }
        return try SSHAEADState(suite: suite, key: key, iv: iv)
    }

    func installSendCipher(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws {
        let state = try makeCipher(suite: suite, key: key, iv: iv)
        sendLock.lock()
        sendCipher = state
        sendLock.unlock()
    }

    func installReceiveCipher(suite: SSHCipherSuite, key: [UInt8], iv: [UInt8]) throws {
        receiveCipher = try makeCipher(suite: suite, key: key, iv: iv)
    }

    /// Writes one SSH binary packet.
    func writePacket(
        _ payload: [UInt8], to stream: SSHByteStream, deadline: SSHDeadline? = nil
    ) throws {
        sendLock.lock()
        defer { sendLock.unlock() }
        let packet = try encode(payload: payload, cipher: sendCipher, sequence: sendSequence)
        sendSequence &+= 1
        try stream.writeAll(packet, deadline: deadline)
    }

    /// Reads one SSH binary packet, validating framing and authentication.
    func readPacket(from stream: SSHByteStream, deadline: SSHDeadline? = nil) throws -> [UInt8] {
        let payload: [UInt8]
        if let cipher = receiveCipher {
            payload = try cipher.open(
                from: stream, deadline: deadline, sequence: receiveSequence,
                maxPacketLength: SSHDefaults.maxPacketLength)
        } else {
            let header = try stream.readExactly(4, deadline: deadline)
            let packetLength = Self.decodeUInt32(header)
            guard packetLength >= 1, packetLength <= UInt32(SSHDefaults.maxPacketLength) else {
                throw SSHError.protocolError("invalid SSH packet length \(packetLength)")
            }
            let body = try stream.readExactly(Int(packetLength), deadline: deadline)
            payload = try Self.parseBody(body, blockSize: 8)
        }
        receiveSequence &+= 1
        return payload
    }

    /// Encodes a packet with the current send cipher; internal for pinned
    /// protocol vector tests. Does not touch sequence numbers.
    func encode(
        payload: [UInt8], cipher: SSHPacketCipherState?, sequence: UInt32? = nil
    ) throws -> [UInt8] {
        let blockSize = cipher?.suite.blockSize ?? 8
        var paddingLength = (blockSize - ((5 + payload.count) % blockSize)) % blockSize
        if paddingLength < 4 {
            paddingLength += blockSize * ((4 - paddingLength + blockSize - 1) / blockSize)
        }
        guard paddingLength >= 4, paddingLength <= 255 else {
            throw SSHError.protocolError("SSH payload too large to pad")
        }
        let padding: [UInt8]
        if let paddingSource {
            padding = paddingSource(paddingLength)
            guard padding.count == paddingLength else {
                throw SSHError.invalidArgument("padding source returned wrong length")
            }
        } else {
            var rng = SystemRandomNumberGenerator()
            padding = (0..<paddingLength).map { _ in UInt8.random(in: 0...255, using: &rng) }
        }
        var body: [UInt8] = []
        body.reserveCapacity(1 + payload.count + paddingLength)
        body.append(UInt8(paddingLength))
        body.append(contentsOf: payload)
        body.append(contentsOf: padding)
        guard let cipher else {
            return Self.lengthBytes(body.count) + body
        }
        return try cipher.seal(body: body, sequence: sequence ?? sendSequence)
    }

    static func lengthBytes(_ count: Int) -> [UInt8] {
        [
            UInt8((count >> 24) & 0xFF),
            UInt8((count >> 16) & 0xFF),
            UInt8((count >> 8) & 0xFF),
            UInt8(count & 0xFF),
        ]
    }

    static func decodeUInt32(_ bytes: [UInt8]) -> UInt32 {
        UInt32(bytes[0]) << 24
            | UInt32(bytes[1]) << 16
            | UInt32(bytes[2]) << 8
            | UInt32(bytes[3])
    }

    static func parseBody(_ body: [UInt8], blockSize: Int) throws -> [UInt8] {
        guard body.count >= 1 else {
            throw SSHError.protocolError("empty SSH packet body")
        }
        guard (4 + body.count) % blockSize == 0 else {
            throw SSHError.protocolError("SSH packet is not block aligned")
        }
        guard 4 + body.count >= 16 else {
            throw SSHError.protocolError("SSH packet shorter than 16 bytes")
        }
        let paddingLength = Int(body[0])
        guard paddingLength >= 4 else {
            throw SSHError.protocolError("SSH padding too short (\(paddingLength))")
        }
        guard 1 + paddingLength <= body.count else {
            throw SSHError.protocolError("SSH padding exceeds packet length")
        }
        return Array(body[1..<(body.count - paddingLength)])
    }
}
