import XCTest

@testable import KestrelSSH

private func hexBytes(_ string: String) -> [UInt8] {
    var result: [UInt8] = []
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        result.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return result
}

private func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

private final class ScriptedTimeoutStream: SSHByteStream {
    private var data: [UInt8]
    private var offset = 0
    private var call = 0
    private let timeoutCalls: Set<Int>

    init(_ data: [UInt8], timeoutCalls: Set<Int>) {
        self.data = data
        self.timeoutCalls = timeoutCalls
    }

    func writeAll(_ bytes: [UInt8], deadline: SSHDeadline?) throws {}
    func readExactly(_ count: Int, deadline: SSHDeadline?) throws -> [UInt8] {
        call += 1
        if timeoutCalls.contains(call) { throw SSHStreamError.timeout }
        guard data.count - offset >= count else { throw SSHStreamError.eof }
        let slice = Array(data[offset..<(offset + count)])
        offset += count
        return slice
    }
    func readLine(maxLength: Int, deadline: SSHDeadline?) throws -> [UInt8] {
        throw SSHStreamError.eof
    }
    func shutdown() {}
    func close() {}
}

final class SSHChaChaPolyTests: XCTestCase {
    // RFC 8439 section 2.3.2 ChaCha20 block function test vector.
    func testChaCha20BlockRFC8439Vector() {
        let key = Array(UInt8(0)...UInt8(31))
        let nonce = hexBytes("000000090000004a00000000")
        let block = SSHChaCha20.block(key: key, counter: 1, nonce: nonce)
        XCTAssertEqual(
            hexString(block),
            "10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e"
                + "d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e")
    }

    // RFC 8439 section 2.4.2 ChaCha20 encryption vector.
    func testChaCha20XorRFC8439Vector() {
        let key = Array(UInt8(0)...UInt8(31))
        let nonce = hexBytes("000000000000004a00000000")
        let plaintext = Array(
            "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it."
                .utf8)
        let ciphertext = SSHChaCha20.xor(key: key, counter: 1, nonce: nonce, data: plaintext)
        XCTAssertEqual(
            hexString(ciphertext),
            "6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0b"
                + "f91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d8"
                + "07ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab7793736"
                + "5af90bbf74a35be6b40b8eedf2785e42874d")
    }

    // RFC 8439 section 2.5.2 Poly1305 vector.
    func testPoly1305RFC8439Vector() {
        let key = hexBytes("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b")
        let message = Array("Cryptographic Forum Research Group".utf8)
        XCTAssertEqual(
            hexString(SSHPoly1305.authenticate(key: key, message: message)),
            "a8061dc1305136c6c22b8baf0c0127a9")
    }

    // Cross-checked against OpenSSL 4.1.1 EVP_MAC POLY1305 on all-0xff key
    // and all-0xff message blocks (carry edge cases).
    func testPoly1305CarryEdgeCases() {
        let key = [UInt8](repeating: 0xff, count: 32)
        let message = [UInt8](repeating: 0xff, count: 64)
        let cases: [(Int, String)] = [
            (16, "fbffff17faffff17faffff17faffff17"),
            (17, "7cfe7ff768f81f2763f8bf565df85f86"),
            (32, "5400801f3f00204f3900c07e330060ae"),
            (64, "900fe32bc15fa8d7bca8efe4c7e37eb1"),
        ]
        for (length, expected) in cases {
            let tag = SSHPoly1305.authenticate(key: key, message: Array(message[0..<length]))
            XCTAssertEqual(hexString(tag), expected, "length \(length)")
        }
    }

    // Independent OpenSSH chacha20-poly1305 wire vector produced with
    // OpenSSL 4.1.1 EVP_chacha20 + EVP_MAC POLY1305 following
    // cipher-chachapoly.c: key = 00..3f, seq = 0, payload = "hello world",
    // zero padding. Packet is 4 encrypted length + 20 encrypted body + tag.
    func testOpenSSHChaChaPolyPacketVector() throws {
        let key = Array(UInt8(0)...UInt8(63))
        let payload = Array("hello world".utf8)
        let codec = SSHPacketCodec(padding: { count in [UInt8](repeating: 0, count: count) })
        try codec.installSendCipher(suite: .chacha20Poly1305, key: key, iv: [])
        let stream = MemoryByteStream()
        try codec.writePacket(payload, to: stream)
        XCTAssertEqual(
            hexString(stream.written),
            "94450e4d10d0275dc18986a67c133005af434e27f8b1f3f5f540089207245833"
                + "d287d5d3530cc7a8")
        XCTAssertEqual(codec.sendSequence, 1)

        let reader = SSHPacketCodec()
        try reader.installReceiveCipher(suite: .chacha20Poly1305, key: key, iv: [])
        XCTAssertEqual(
            try reader.readPacket(from: MemoryByteStream(readBytes: stream.written)), payload)
        XCTAssertEqual(reader.receiveSequence, 1)
    }
    func testPacketCodecResumesAfterTimeoutBetweenHeaderAndBody() throws {
        let payload = Array("resume-after-timeout".utf8)
        for suite in [SSHCipherSuite.aes128GCM, .chacha20Poly1305] {
            let key =
                suite == .chacha20Poly1305
                ? Array(UInt8(0)...UInt8(63)) : Array(UInt8(0)..<UInt8(16))
            let iv = suite == .chacha20Poly1305 ? [] : Array(UInt8(0)..<UInt8(12))
            let writer = SSHPacketCodec(padding: { count in [UInt8](repeating: 0, count: count) })
            try writer.installSendCipher(suite: suite, key: key, iv: iv)
            let bytes = MemoryByteStream()
            try writer.writePacket(payload, to: bytes)

            // Timeout before the header bytes arrive.
            let reader1 = SSHPacketCodec()
            try reader1.installReceiveCipher(suite: suite, key: key, iv: iv)
            let stream1 = ScriptedTimeoutStream(bytes.written, timeoutCalls: [1])
            XCTAssertThrowsError(try reader1.readPacket(from: stream1)) { error in
                guard case SSHStreamError.timeout = error else {
                    return XCTFail("expected stream timeout, got \(error)")
                }
            }
            XCTAssertEqual(reader1.receiveSequence, 0)
            XCTAssertEqual(try reader1.readPacket(from: stream1), payload)
            XCTAssertEqual(reader1.receiveSequence, 1)

            // Timeout after header and encrypted length were consumed but
            // before body bytes arrive; the codec must retain state.
            let reader2 = SSHPacketCodec()
            try reader2.installReceiveCipher(suite: suite, key: key, iv: iv)
            let stream2 = ScriptedTimeoutStream(bytes.written, timeoutCalls: [2])
            XCTAssertThrowsError(try reader2.readPacket(from: stream2)) { error in
                guard case SSHStreamError.timeout = error else {
                    return XCTFail("expected stream timeout, got \(error)")
                }
            }
            XCTAssertEqual(reader2.receiveSequence, 0)
            XCTAssertEqual(try reader2.readPacket(from: stream2), payload)
            XCTAssertEqual(reader2.receiveSequence, 1)
        }
    }

    func testOversizedPacketLengthRejectedBeforeBodyAllocation() throws {
        XCTAssertEqual(SSHDefaults.maxPacketLength, 1 * 1024 * 1024)
        let oversized = UInt32(SSHDefaults.maxPacketLength + 1)
        let lengthBytes: [UInt8] = [
            UInt8(truncatingIfNeeded: oversized >> 24),
            UInt8(truncatingIfNeeded: oversized >> 16),
            UInt8(truncatingIfNeeded: oversized >> 8),
            UInt8(truncatingIfNeeded: oversized),
        ]
        // Plaintext framing: only the 4-byte header is present; must fail
        // with protocolError (before attempting to read/allocate the body).
        let plain = SSHPacketCodec()
        XCTAssertThrowsError(
            try plain.readPacket(from: MemoryByteStream(readBytes: lengthBytes))
        ) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
        // chacha20-poly1305 encrypted length header is checked the same way.
        let key = Array(UInt8(0)...UInt8(63))
        let encryptedHeader = SSHChaCha20.xor(
            key: Array(key[32..<64]), counter: 0, sequence: 0, data: lengthBytes)
        let chacha = SSHPacketCodec()
        try chacha.installReceiveCipher(suite: .chacha20Poly1305, key: key, iv: [])
        XCTAssertThrowsError(
            try chacha.readPacket(from: MemoryByteStream(readBytes: encryptedHeader))
        ) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
    }

}
