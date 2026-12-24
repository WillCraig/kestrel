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

final class SSHKeyDerivationUnitTests: XCTestCase {
    private func blowfishProcess(key: [UInt8], block: [UInt8]) -> [UInt8] {
        var state = SSHBlowfish()
        state.expand0State(key)
        var left =
            (UInt32(block[0]) << 24) | (UInt32(block[1]) << 16) | (UInt32(block[2]) << 8)
            | UInt32(block[3])
        var right =
            (UInt32(block[4]) << 24) | (UInt32(block[5]) << 16) | (UInt32(block[6]) << 8)
            | UInt32(block[7])
        state.encipher(&left, &right)
        var out: [UInt8] = []
        for shift in stride(from: 24, through: 0, by: -8) {
            out.append(UInt8((left >> UInt32(shift)) & 0xff))
        }
        for shift in stride(from: 24, through: 0, by: -8) {
            out.append(UInt8((right >> UInt32(shift)) & 0xff))
        }
        state.decipher(&left, &right)
        XCTAssertEqual(
            left,
            (UInt32(block[0]) << 24) | (UInt32(block[1]) << 16) | (UInt32(block[2]) << 8)
                | UInt32(block[3]))
        XCTAssertEqual(
            right,
            (UInt32(block[4]) << 24) | (UInt32(block[5]) << 16) | (UInt32(block[6]) << 8)
                | UInt32(block[7]))
        return out
    }

    // Schneier's published Blowfish ECB test vectors (Blowfish reference).
    func testBlowfishSchneierVectors() {
        let cases: [([UInt8], [UInt8], String)] = [
            (hexBytes("0000000000000000"), hexBytes("0000000000000000"), "4ef997456198dd78"),
            (hexBytes("ffffffffffffffff"), hexBytes("ffffffffffffffff"), "51866fd5b85ecb8a"),
            (hexBytes("3000000000000000"), hexBytes("1000000000000001"), "7d856f9a613063f2"),
            (hexBytes("1111111111111111"), hexBytes("1111111111111111"), "2466dd878b963c9d"),
            (Array("abcdefghijklmnopqrstuvwxyz".utf8), Array("BLOWFISH".utf8), "324ed0fef413a203"),
        ]
        for (key, block, expected) in cases {
            XCTAssertEqual(hexString(blowfishProcess(key: key, block: block)), expected)
        }
    }

    // OpenBSD regress/lib/libutil/bcrypt_pbkdf/bcrypt_pbkdf_test.c vectors.
    func testBCryptPBKDFOpenBSDVectors() {
        let basic = SSHBCryptPBKDF.derive(
            password: Array("password".utf8), salt: Array("salt".utf8), keyLen: 32, rounds: 4)
        XCTAssertEqual(
            hexString(basic ?? []),
            "5bbf0cc293587f1c3635555c27796598d47e579071bf427e9d8fbe842aba34d9")

        let nulPassword = SSHBCryptPBKDF.derive(
            password: Array("pass\0word".utf8), salt: Array("sa\0lt".utf8), keyLen: 16, rounds: 4)
        XCTAssertEqual(
            hexString(nulPassword ?? []), "4ba4ac3925c0e8d7f0cdb6bb1684a56f")

        let bigger = SSHBCryptPBKDF.derive(
            password: Array("password".utf8), salt: Array("salt".utf8), keyLen: 64, rounds: 8)
        XCTAssertEqual(
            hexString(bigger ?? []),
            "e1367ec5151a33faac4cc1c144cd23fa15d5548493ecc99b9b5d9c0d3b27bec7"
                + "6227ea66088b849b20ab7aa478010246e74bba51723fefa9f9474d6508845e8d")

        XCTAssertNil(
            SSHBCryptPBKDF.derive(
                password: [], salt: Array("salt".utf8), keyLen: 32, rounds: 4))
        XCTAssertNil(
            SSHBCryptPBKDF.derive(
                password: Array("password".utf8), salt: [], keyLen: 32, rounds: 4))
        XCTAssertNil(
            SSHBCryptPBKDF.derive(
                password: Array("password".utf8), salt: Array("salt".utf8), keyLen: 32, rounds: 0))
    }
}
