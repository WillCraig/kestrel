// RSA private-key import/export for identities: PKCS#1 and PKCS#8 PEM
// parsing plus OpenSSH ssh-rsa private-key blocks, bridged to Security
// SecKey for PKCS#1 v1.5 SHA-256/SHA-512 signing.
import Foundation
import Security

enum SSHRSA {
    struct LoadedKey {
        let seckey: SecKey
        let modulus: [UInt8]
        let exponent: [UInt8]
        let publicKeyBlob: [UInt8]
    }

    // MARK: - DER helpers

    private struct DERReader {
        let bytes: [UInt8]
        var offset = 0

        var isAtEnd: Bool { offset == bytes.count }

        mutating func readByte() throws -> UInt8 {
            guard offset < bytes.count else {
                throw SSHIdentityError.malformed("truncated DER data")
            }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func readLength() throws -> Int {
            let first = try readByte()
            if first & 0x80 == 0 { return Int(first) }
            let count = Int(first & 0x7f)
            guard count > 0, count <= 4 else {
                throw SSHIdentityError.malformed("invalid DER length")
            }
            var value = 0
            for _ in 0..<count {
                value = (value << 8) | Int(try readByte())
            }
            guard value >= 0, value <= bytes.count - offset else {
                throw SSHIdentityError.malformed("DER length exceeds input")
            }
            return value
        }

        mutating func readTLV(tag expected: UInt8) throws -> [UInt8] {
            let tag = try readByte()
            guard tag == expected else {
                throw SSHIdentityError.malformed("unexpected DER tag \(tag)")
            }
            let length = try readLength()
            guard length <= bytes.count - offset else {
                throw SSHIdentityError.malformed("DER value exceeds input")
            }
            let value = Array(bytes[offset..<(offset + length)])
            offset += length
            return value
        }

        mutating func readUnsignedInteger() throws -> [UInt8] {
            var value = try readTLV(tag: 0x02)
            guard !value.isEmpty else {
                throw SSHIdentityError.malformed("empty DER integer")
            }
            if value[0] & 0x80 != 0 {
                throw SSHIdentityError.malformed("negative DER integer")
            }
            var start = 0
            while start < value.count && value[start] == 0 { start += 1 }
            value = Array(value[start...])
            return value
        }
    }

    private static func derLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        var value = length
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xff), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private static func derInteger(_ unsignedBigEndian: [UInt8]) -> [UInt8] {
        var start = 0
        while start < unsignedBigEndian.count && unsignedBigEndian[start] == 0 { start += 1 }
        var magnitude = start == unsignedBigEndian.count ? [0] : Array(unsignedBigEndian[start...])
        if magnitude[0] & 0x80 != 0 { magnitude.insert(0, at: 0) }
        return [0x02] + derLength(magnitude.count) + magnitude
    }

    private static func derSequence(_ content: [UInt8]) -> [UInt8] {
        [0x30] + derLength(content.count) + content
    }

    private static func bitLength(_ value: [UInt8]) -> Int {
        var start = 0
        while start < value.count && value[start] == 0 { start += 1 }
        guard start < value.count else { return 0 }
        return (value.count - start - 1) * 8 + (8 - value[start].leadingZeroBitCount)
    }

    // MARK: - Big-endian unsigned arithmetic (for dP/dQ derivation)

    private static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let ac = Array(a.drop(while: { $0 == 0 }))
        let bc = Array(b.drop(while: { $0 == 0 }))
        if ac.count != bc.count { return ac.count < bc.count ? -1 : 1 }
        for index in 0..<ac.count where ac[index] != bc[index] {
            return ac[index] < bc[index] ? -1 : 1
        }
        return 0
    }

    private static func subtract(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: a.count)
        var borrow: Int = 0
        var ai = a.count - 1
        var bi = b.count - 1
        while ai >= 0 {
            let av = Int(a[ai])
            let bv = bi >= 0 ? Int(b[bi]) : 0
            var diff = av - bv - borrow
            if diff < 0 {
                diff += 256
                borrow = 1
            } else {
                borrow = 0
            }
            result[ai] = UInt8(diff)
            ai -= 1
            bi -= 1
        }
        var start = 0
        while start < result.count && result[start] == 0 { start += 1 }
        return Array(result[start...])
    }

    private static func subtractOne(_ value: [UInt8]) -> [UInt8] {
        subtract(value, [1])
    }

    /// Binary long division remainder: `dividend mod modulus`.
    static func modulo(_ dividend: [UInt8], _ modulus: [UInt8]) -> [UInt8] {
        guard !modulus.isEmpty else { return [] }
        var remainder: [UInt8] = []
        for byte in dividend {
            for bitIndex in stride(from: 7, through: 0, by: -1) {
                var carry = (byte >> UInt8(bitIndex)) & 1
                if !remainder.isEmpty {
                    var index = remainder.count - 1
                    while index >= 0 {
                        let nextCarry = remainder[index] >> 7
                        remainder[index] = (remainder[index] << 1) | carry
                        carry = nextCarry
                        index -= 1
                    }
                }
                if carry != 0 { remainder.insert(carry, at: 0) }
                while let first = remainder.first, first == 0 { remainder.removeFirst() }
                if !remainder.isEmpty && compare(remainder, modulus) >= 0 {
                    remainder = subtract(remainder, modulus)
                }
            }
        }
        return remainder
    }

    // MARK: - Key construction

    private static func parsePKCS1(_ der: [UInt8]) throws
        -> (n: [UInt8], e: [UInt8], d: [UInt8], p: [UInt8], q: [UInt8], iqmp: [UInt8])
    {
        var reader = DERReader(bytes: der)
        let sequence = try reader.readTLV(tag: 0x30)
        guard reader.isAtEnd else {
            throw SSHIdentityError.malformed("trailing bytes in RSA private key DER")
        }
        var inner = DERReader(bytes: sequence)
        let version = try inner.readUnsignedInteger()
        guard version.isEmpty || version == [0] else {
            throw SSHIdentityError.malformed("unsupported RSA private key version")
        }
        let n = try inner.readUnsignedInteger()
        let e = try inner.readUnsignedInteger()
        let d = try inner.readUnsignedInteger()
        let p = try inner.readUnsignedInteger()
        let q = try inner.readUnsignedInteger()
        _ = try inner.readUnsignedInteger()  // dP
        _ = try inner.readUnsignedInteger()  // dQ
        let iqmp = try inner.readUnsignedInteger()
        guard inner.isAtEnd else {
            throw SSHIdentityError.malformed("trailing fields in RSA private key")
        }
        guard !n.isEmpty, !e.isEmpty, !d.isEmpty, !p.isEmpty, !q.isEmpty else {
            throw SSHIdentityError.malformed("empty RSA private key component")
        }
        return (n, e, d, p, q, iqmp)
    }

    private static func buildKey(
        n: [UInt8], e: [UInt8], d: [UInt8], p: [UInt8], q: [UInt8], iqmp: [UInt8]
    ) throws -> LoadedKey {
        let pMinus1 = subtractOne(p)
        let qMinus1 = subtractOne(q)
        let dP = modulo(d, pMinus1)
        let dQ = modulo(d, qMinus1)
        let der = derSequence(
            derInteger([0]) + derInteger(n) + derInteger(e) + derInteger(d) + derInteger(p)
                + derInteger(q) + derInteger(dP) + derInteger(dQ) + derInteger(iqmp))
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: bitLength(n),
        ]
        var error: Unmanaged<CFError>?
        guard
            let seckey = SecKeyCreateWithData(
                Data(der) as CFData, attributes as CFDictionary, &error)
        else {
            let message = error?.takeRetainedValue().localizedDescription ?? "invalid RSA key"
            throw SSHIdentityError.malformed("RSA private key rejected by Security: \(message)")
        }
        let blob = try SSHHostKey(rsaExponent: e, modulus: n).blob
        return LoadedKey(seckey: seckey, modulus: n, exponent: e, publicKeyBlob: blob)
    }

    /// Builds a Security-backed RSA identity from the OpenSSH ssh-rsa
    /// private-key fields (n, e, d, iqmp, p, q).
    static func loadOpenSSHFields(
        n: [UInt8], e: [UInt8], d: [UInt8], iqmp: [UInt8], p: [UInt8], q: [UInt8]
    ) throws -> LoadedKey {
        try buildKey(n: n, e: e, d: d, p: p, q: q, iqmp: iqmp)
    }

    static func loadPKCS1PEM(_ pem: String, begin: String, end: String) throws -> LoadedKey {
        let der = try decodePEMBody(pem, begin: begin, end: end)
        let fields = try parsePKCS1(der)
        return try buildKey(
            n: fields.n, e: fields.e, d: fields.d, p: fields.p, q: fields.q, iqmp: fields.iqmp)
    }

    static func loadPKCS8PEM(_ pem: String) throws -> LoadedKey {
        let der = try decodePEMBody(
            pem, begin: "-----BEGIN PRIVATE KEY-----", end: "-----END PRIVATE KEY-----")
        var reader = DERReader(bytes: der)
        let sequence = try reader.readTLV(tag: 0x30)
        guard reader.isAtEnd else {
            throw SSHIdentityError.malformed("trailing bytes in PKCS#8 private key")
        }
        var outer = DERReader(bytes: sequence)
        _ = try outer.readUnsignedInteger()  // version
        let algorithm = try outer.readTLV(tag: 0x30)
        let octet = try outer.readTLV(tag: 0x04)
        guard outer.isAtEnd else {
            throw SSHIdentityError.malformed("trailing fields in PKCS#8 private key")
        }
        // AlgorithmIdentifier must be rsaEncryption (1.2.840.113549.1.1.1).
        let rsaOID: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
        guard algorithm.starts(with: rsaOID) else {
            throw SSHIdentityError.unsupportedKeyType("PKCS#8 non-RSA private key")
        }
        let fields = try parsePKCS1(octet)
        return try buildKey(
            n: fields.n, e: fields.e, d: fields.d, p: fields.p, q: fields.q, iqmp: fields.iqmp)
    }

    private static func decodePEMBody(_ pem: String, begin: String, end: String) throws -> [UInt8] {
        guard let beginRange = pem.range(of: begin) else {
            throw SSHIdentityError.notOpenSSHPrivateKey
        }
        guard let endRange = pem.range(of: end, range: beginRange.upperBound..<pem.endIndex) else {
            throw SSHIdentityError.malformed("missing PEM end marker")
        }
        let body = pem[beginRange.upperBound..<endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard !body.isEmpty, let data = Data(base64Encoded: body) else {
            throw SSHIdentityError.malformed("invalid base64 in PEM key")
        }
        return Array(data)
    }

    /// Extracts the PKCS#1 private-key integers for OpenSSH PEM export.
    static func exportOpenSSHFields(_ seckey: SecKey) throws -> (
        n: [UInt8], e: [UInt8], d: [UInt8], iqmp: [UInt8], p: [UInt8], q: [UInt8]
    ) {
        var error: Unmanaged<CFError>?
        guard let der = SecKeyCopyExternalRepresentation(seckey, &error) as Data? else {
            let message = error?.takeRetainedValue().localizedDescription ?? "export failed"
            throw SSHIdentityError.malformed("cannot export RSA private key: \(message)")
        }
        let fields = try parsePKCS1(Array(der))
        return (fields.n, fields.e, fields.d, fields.iqmp, fields.p, fields.q)
    }
}
