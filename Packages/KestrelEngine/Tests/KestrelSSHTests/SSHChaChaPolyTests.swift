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
}
