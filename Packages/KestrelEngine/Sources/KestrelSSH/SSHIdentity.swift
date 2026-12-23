import CryptoKit
// Public keys, host keys, and OpenSSH private-key identities.
//
// D2: pure Swift over CryptoKit/Security — Ed25519 (Curve25519.Signing),
// ECDSA P-256/P-384/P-521, and RSA host-key verification via Security
// SecKey. Private key material is never printed or logged.
import Foundation
import Security

/// Supported NIST ECDSA curves for SSH keys.
public enum SSHECDSACurve: String, Equatable, Hashable, Sendable {
    case nistp256
    case nistp384
    case nistp521

    public var algorithmName: String { "ecdsa-sha2-\(rawValue)" }
    public var coordinateSize: Int {
        switch self {
        case .nistp256: return 32
        case .nistp384: return 48
        case .nistp521: return 66
        }
    }
    public var publicPointSize: Int { 1 + 2 * coordinateSize }
}

/// Typed host/public key material.
public enum SSHHostKeyData: Equatable, Hashable, Sendable {
    /// Raw 32-byte Ed25519 public key.
    case ed25519(publicKey: [UInt8])
    /// NIST curve plus uncompressed X9.63 point (`0x04 || X || Y`).
    case ecdsa(curve: SSHECDSACurve, publicPoint: [UInt8])
    /// RSA public exponent and modulus, unsigned big-endian without sign byte.
    case rsa(exponent: [UInt8], modulus: [UInt8])
}

/// A server public host key: algorithm name, raw wire blob, and typed data.
public struct SSHHostKey: Equatable, Hashable, Sendable {
    /// Algorithm name inside the key blob (`ssh-ed25519`, `ecdsa-sha2-*`,
    /// or `ssh-rsa`).
    public let algorithm: String
    /// The exact SSH wire blob of the public key.
    public let blob: [UInt8]
    /// Parsed, typed key material.
    public let data: SSHHostKeyData

    /// Parses a public key blob (as sent in KEX_ECDH_REPLY or stored in
    /// known_hosts).
    public init(blob: [UInt8]) throws {
        var reader = SSHReader(blob)
        let algorithm = try reader.readStringUTF8()
        let parsed: SSHHostKeyData
        switch algorithm {
        case "ssh-ed25519":
            let key = try reader.readString()
            guard key.count == 32 else {
                throw SSHError.protocolError("Ed25519 public key has invalid length")
            }
            parsed = .ed25519(publicKey: key)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard
                let curve = SSHECDSACurve(
                    rawValue: String(algorithm.dropFirst("ecdsa-sha2-".count)))
            else {
                throw SSHError.unsupportedAlgorithm(algorithm)
            }
            let curveName = try reader.readStringUTF8()
            guard curveName == curve.rawValue else {
                throw SSHError.protocolError("ECDSA curve name does not match algorithm")
            }
            let point = try reader.readString()
            guard point.count == curve.publicPointSize, point.first == 0x04 else {
                throw SSHError.protocolError("invalid ECDSA public point encoding")
            }
            // Validate the point is actually on the curve.
            try sshValidateECDSAPublicPoint(curve: curve, point: point)
            parsed = .ecdsa(curve: curve, publicPoint: point)
        case "ssh-rsa", "rsa-sha2-256", "rsa-sha2-512":
            let exponent = try reader.readMPInt()
            let modulus = try reader.readMPInt()
            guard !exponent.isEmpty, !modulus.isEmpty else {
                throw SSHError.protocolError("empty RSA public key component")
            }
            parsed = .rsa(exponent: exponent, modulus: modulus)
        default:
            throw SSHError.unsupportedAlgorithm(algorithm)
        }
        guard reader.isAtEnd else {
            throw SSHError.protocolError("trailing bytes in public key blob")
        }
        self.algorithm = algorithm
        self.blob = blob
        self.data = parsed
    }

    public init(ed25519PublicKey key: [UInt8]) throws {
        guard key.count == 32 else {
            throw SSHError.invalidArgument("Ed25519 public key must be 32 bytes")
        }
        var writer = SSHWriter()
        writer.writeString("ssh-ed25519")
        writer.writeString(key)
        try self.init(blob: writer.bytes)
    }

    public init(ecdsaCurve curve: SSHECDSACurve, publicPoint: [UInt8]) throws {
        var writer = SSHWriter()
        writer.writeString(curve.algorithmName)
        writer.writeString(curve.rawValue)
        writer.writeString(publicPoint)
        try self.init(blob: writer.bytes)
    }

    public init(rsaExponent exponent: [UInt8], modulus: [UInt8]) throws {
        var writer = SSHWriter()
        writer.writeString("ssh-rsa")
        writer.writeMPInt(exponent)
        writer.writeMPInt(modulus)
        try self.init(blob: writer.bytes)
    }

    /// Builds a known_hosts key from the file's algorithm and base64 fields.
    public init(knownHostsAlgorithm: String, base64Blob: String) throws {
        guard let raw = Data(base64Encoded: base64Blob) else {
            throw SSHError.knownHosts("invalid base64 key blob")
        }
        let parsed = try SSHHostKey(blob: Array(raw))
        // RSA host-key algorithms are negotiated by hash while known_hosts
        // stores ssh-rsa; canonicalization handles both. The recorded
        // algorithm must otherwise agree with the blob.
        guard parsed.canonicalAlgorithm == SSHHostKey.canonicalAlgorithmName(knownHostsAlgorithm)
        else {
            throw SSHError.knownHosts("known_hosts algorithm does not match key blob")
        }
        self = parsed
    }

    /// Canonical key type for known_hosts matching: RSA host-key algorithms
    /// negotiated by hash record `ssh-rsa`.
    public var canonicalAlgorithm: String {
        Self.canonicalAlgorithmName(algorithm)
    }

    static func canonicalAlgorithmName(_ algorithm: String) -> String {
        if algorithm == "ssh-rsa" || algorithm.hasPrefix("rsa-sha2-") {
            return "ssh-rsa"
        }
        return algorithm
    }

    /// Canonical wire blob: RSA is rebuilt as `ssh-rsa` with minimal mpints.
    public var canonicalBlob: [UInt8] {
        switch data {
        case .ed25519(let key):
            var writer = SSHWriter()
            writer.writeString("ssh-ed25519")
            writer.writeString(key)
            return writer.bytes
        case .ecdsa(let curve, let point):
            var writer = SSHWriter()
            writer.writeString(curve.algorithmName)
            writer.writeString(curve.rawValue)
            writer.writeString(point)
            return writer.bytes
        case .rsa(let exponent, let modulus):
            var writer = SSHWriter()
            writer.writeString("ssh-rsa")
            writer.writeMPInt(exponent)
            writer.writeMPInt(modulus)
            return writer.bytes
        }
    }

    /// Canonical form of this key.
    public var canonical: SSHHostKey {
        if canonicalBlob == blob && canonicalAlgorithm == algorithm {
            return self
        }
        return (try? SSHHostKey(blob: canonicalBlob)) ?? self
    }

    /// SHA-256 fingerprint: unpadded base64, no `SHA256:` prefix.
    public var fingerprint: String {
        sshFingerprint(of: canonicalBlob)
    }

    /// Verifies a signature blob over `data` under the negotiated host-key
    /// algorithm (e.g. `rsa-sha2-256`, `ecdsa-sha2-nistp256`).
    public func verifySignature(
        signatureBlob: [UInt8],
        negotiatedAlgorithm: String,
        data: [UInt8]
    ) throws -> Bool {
        var reader = SSHReader(signatureBlob)
        let signatureAlgorithm = try reader.readStringUTF8()
        let signatureBytes = try reader.readString()
        guard reader.isAtEnd else {
            throw SSHError.protocolError("trailing bytes in signature blob")
        }
        switch dataKey {
        case .ed25519(let key):
            guard negotiatedAlgorithm == "ssh-ed25519", signatureAlgorithm == "ssh-ed25519" else {
                throw SSHError.protocolError("signature algorithm mismatch for Ed25519 host key")
            }
            guard signatureBytes.count == 64 else { return false }
            let publicKey: Curve25519.Signing.PublicKey
            do {
                publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
            } catch {
                throw SSHError.cryptoError("invalid Ed25519 host key")
            }
            return publicKey.isValidSignature(Data(signatureBytes), for: Data(data))
        case .ecdsa(let curve, let point):
            guard negotiatedAlgorithm == curve.algorithmName,
                signatureAlgorithm == curve.algorithmName
            else {
                throw SSHError.protocolError("signature algorithm mismatch for ECDSA host key")
            }
            return try sshVerifyECDSASignature(
                curve: curve, publicPoint: point, signatureBytes: signatureBytes, data: data)
        case .rsa(let exponent, let modulus):
            guard signatureAlgorithm == negotiatedAlgorithm else {
                throw SSHError.protocolError("signature algorithm mismatch for RSA host key")
            }
            return try sshVerifyRSASignature(
                exponent: exponent,
                modulus: modulus,
                signatureAlgorithm: signatureAlgorithm,
                signature: signatureBytes,
                data: data
            )
        }
    }

    private var dataKey: SSHHostKeyData { data }
}

// MARK: - Fingerprints / helpers

/// SHA-256 fingerprint of a public key blob (unpadded base64, no prefix).
func sshFingerprint(of blob: [UInt8]) -> String {
    let digest = SHA256.hash(data: Data(blob))
    return Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
}

func sshBase64(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString()
}

func sshValidateECDSAPublicPoint(curve: SSHECDSACurve, point: [UInt8]) throws {
    do {
        switch curve {
        case .nistp256:
            _ = try P256.Signing.PublicKey(x963Representation: Data(point))
        case .nistp384:
            _ = try P384.Signing.PublicKey(x963Representation: Data(point))
        case .nistp521:
            _ = try P521.Signing.PublicKey(x963Representation: Data(point))
        }
    } catch {
        throw SSHError.protocolError("ECDSA public key is not a valid curve point")
    }
}

func sshVerifyECDSASignature(
    curve: SSHECDSACurve,
    publicPoint: [UInt8],
    signatureBytes: [UInt8],
    data: [UInt8]
) throws -> Bool {
    var reader = SSHReader(signatureBytes)
    let r = try reader.readMPInt()
    let s = try reader.readMPInt()
    guard reader.isAtEnd else {
        throw SSHError.protocolError("trailing bytes in ECDSA signature")
    }
    let width = curve.coordinateSize
    let rFixed = try sshFixedWidth(r, width: width)
    let sFixed = try sshFixedWidth(s, width: width)
    let rawSignature = rFixed + sFixed
    let message = Data(data)
    switch curve {
    case .nistp256:
        let publicKey = try P256.Signing.PublicKey(x963Representation: Data(publicPoint))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: Data(rawSignature))
        return publicKey.isValidSignature(signature, for: message)
    case .nistp384:
        let publicKey = try P384.Signing.PublicKey(x963Representation: Data(publicPoint))
        let signature = try P384.Signing.ECDSASignature(rawRepresentation: Data(rawSignature))
        return publicKey.isValidSignature(signature, for: message)
    case .nistp521:
        let publicKey = try P521.Signing.PublicKey(x963Representation: Data(publicPoint))
        let signature = try P521.Signing.ECDSASignature(rawRepresentation: Data(rawSignature))
        return publicKey.isValidSignature(signature, for: message)
    }
}

// MARK: - RSA verification via Security

private func sshDERLength(_ length: Int) -> [UInt8] {
    if length < 0x80 { return [UInt8(length)] }
    var value = length
    var bytes: [UInt8] = []
    while value > 0 {
        bytes.insert(UInt8(value & 0xFF), at: 0)
        value >>= 8
    }
    return [0x80 | UInt8(bytes.count)] + bytes
}

private func sshDERInteger(_ unsignedBigEndian: [UInt8]) -> [UInt8] {
    var start = 0
    while start < unsignedBigEndian.count && unsignedBigEndian[start] == 0 {
        start += 1
    }
    var magnitude = start == unsignedBigEndian.count ? [0] : Array(unsignedBigEndian[start...])
    if magnitude[0] & 0x80 != 0 {
        magnitude.insert(0, at: 0)
    }
    return [0x02] + sshDERLength(magnitude.count) + magnitude
}

private func sshDERSequence(_ content: [UInt8]) -> [UInt8] {
    [0x30] + sshDERLength(content.count) + content
}

private func sshRSABitLength(_ modulus: [UInt8]) -> Int {
    var start = 0
    while start < modulus.count && modulus[start] == 0 { start += 1 }
    guard start < modulus.count else { return 0 }
    let first = modulus[start]
    let leading = first.leadingZeroBitCount
    return (modulus.count - start - 1) * 8 + (8 - leading)
}

func sshVerifyRSASignature(
    exponent: [UInt8],
    modulus: [UInt8],
    signatureAlgorithm: String,
    signature: [UInt8],
    data: [UInt8]
) throws -> Bool {
    let securityAlgorithm: SecKeyAlgorithm
    switch signatureAlgorithm {
    case "rsa-sha2-256":
        securityAlgorithm = .rsaSignatureMessagePKCS1v15SHA256
    case "rsa-sha2-512":
        securityAlgorithm = .rsaSignatureMessagePKCS1v15SHA512
    case "ssh-rsa":
        securityAlgorithm = .rsaSignatureMessagePKCS1v15SHA1
    default:
        throw SSHError.unsupportedAlgorithm(signatureAlgorithm)
    }
    let der = sshDERSequence(sshDERInteger(modulus) + sshDERInteger(exponent))
    let attributes: [CFString: Any] = [
        kSecAttrKeyType: kSecAttrKeyTypeRSA,
        kSecAttrKeyClass: kSecAttrKeyClassPublic,
        kSecAttrKeySizeInBits: sshRSABitLength(modulus),
    ]
    var error: Unmanaged<CFError>?
    guard
        let key = SecKeyCreateWithData(
            Data(der) as CFData, attributes as CFDictionary, &error)
    else {
        let message = error?.takeRetainedValue().localizedDescription ?? "invalid RSA public key"
        throw SSHError.cryptoError(message)
    }
    return SecKeyVerifySignature(
        key,
        securityAlgorithm,
        Data(data) as CFData,
        Data(signature) as CFData,
        &error
    )
}

// MARK: - Identity

/// Algorithm family of an `Identity`.
public enum IdentityKind: String, Equatable, Sendable, CustomStringConvertible {
    case ed25519
    case rsa
    case ecdsa

    public var description: String {
        switch self {
        case .ed25519: return "Ed25519"
        case .rsa: return "RSA"
        case .ecdsa: return "ECDSA"
        }
    }
}

/// A client private key used for public-key authentication.
///
/// The secret is never exposed: `description`/`debugDescription` print only
/// the kind and fingerprint.
public struct Identity: @unchecked Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible
{
    private enum Material: @unchecked Sendable {
        case ed25519(Curve25519.Signing.PrivateKey)
        case ecdsaP256(P256.Signing.PrivateKey)
        case ecdsaP384(P384.Signing.PrivateKey)
        case ecdsaP521(P521.Signing.PrivateKey)
        case rsa(SecKey)
    }

    private let material: Material
    public let kind: IdentityKind
    public let publicKeyBlob: [UInt8]
    public let fingerprint: String

    private init(material: Material, kind: IdentityKind, publicKeyBlob: [UInt8]) {
        self.material = material
        self.kind = kind
        self.publicKeyBlob = publicKeyBlob
        self.fingerprint = sshFingerprint(of: publicKeyBlob)
    }

    public static func == (lhs: Identity, rhs: Identity) -> Bool {
        lhs.kind == rhs.kind && lhs.publicKeyBlob == rhs.publicKeyBlob
    }

    public var description: String {
        "Identity(kind: \(kind), fingerprint: SHA256:\(fingerprint))"
    }

    public var debugDescription: String { description }

    /// The public half as an OpenSSH public key blob.
    public var publicKeyBase64: String { sshBase64(publicKeyBlob) }

    /// `authorized_keys` line for this identity.
    public func publicKeyLine(comment: String = "") -> String {
        let algorithm = sshPublicKeyAlgorithmName
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? "\(algorithm) \(publicKeyBase64)"
            : "\(algorithm) \(publicKeyBase64) \(trimmed)"
    }

    private var sshPublicKeyAlgorithmName: String {
        var reader = SSHReader(publicKeyBlob)
        return (try? reader.readStringUTF8()) ?? "ssh-ed25519"
    }

    /// The signature algorithm name this identity should use for auth. For
    /// Ed25519/ECDSA this is fixed; RSA (when supported) would choose a SHA-2
    /// scheme from `serverSignatureAlgorithms`.
    public func authAlgorithm(serverSignatureAlgorithms: [String] = []) -> String {
        switch material {
        case .ed25519:
            return "ssh-ed25519"
        case .ecdsaP256:
            return SSHECDSACurve.nistp256.algorithmName
        case .ecdsaP384:
            return SSHECDSACurve.nistp384.algorithmName
        case .ecdsaP521:
            return SSHECDSACurve.nistp521.algorithmName
        case .rsa:
            // Prefer SHA-512, fall back to SHA-256; never SHA-1 ssh-rsa.
            if serverSignatureAlgorithms.contains("rsa-sha2-512") { return "rsa-sha2-512" }
            if serverSignatureAlgorithms.contains("rsa-sha2-256") { return "rsa-sha2-256" }
            return "rsa-sha2-512"
        }
    }

    /// Resolves the authentication signature algorithm for this identity,
    /// enforcing RFC 8332 SHA-2-only RSA when the server advertises
    /// `server-sig-algs`.
    public func resolveAuthAlgorithm(serverSignatureAlgorithms: [String]) throws -> String {
        switch material {
        case .rsa:
            if serverSignatureAlgorithms.isEmpty { return "rsa-sha2-512" }
            if serverSignatureAlgorithms.contains("rsa-sha2-512") { return "rsa-sha2-512" }
            if serverSignatureAlgorithms.contains("rsa-sha2-256") { return "rsa-sha2-256" }
            throw SSHError.unsupportedAlgorithm(
                "RSA user authentication requires rsa-sha2-256 or rsa-sha2-512; server offered \(serverSignatureAlgorithms.joined(separator: ","))"
            )
        default:
            return authAlgorithm(serverSignatureAlgorithms: serverSignatureAlgorithms)
        }
    }

    /// Loads a private key from OpenSSH PEM text (`ssh-keygen` format).
    ///
    /// Supports unencrypted Ed25519 and ECDSA (P-256/P-384/P-521) keys.
    /// Encrypted keys fail with a typed passphrase error; wrong/garbage input
    /// fails with a typed identity error.
    public init(opensshPEM pem: String, passphrase: String? = nil) throws {
        if pem.range(of: "-----BEGIN RSA PRIVATE KEY-----") != nil {
            let loaded = try SSHRSA.loadPKCS1PEM(
                pem, begin: "-----BEGIN RSA PRIVATE KEY-----",
                end: "-----END RSA PRIVATE KEY-----")
            self.init(
                material: .rsa(loaded.seckey), kind: .rsa,
                publicKeyBlob: loaded.publicKeyBlob)
            return
        }
        if pem.range(of: "-----BEGIN PRIVATE KEY-----") != nil {
            let loaded = try SSHRSA.loadPKCS8PEM(pem)
            self.init(
                material: .rsa(loaded.seckey), kind: .rsa,
                publicKeyBlob: loaded.publicKeyBlob)
            return
        }
        if pem.range(of: "-----BEGIN ENCRYPTED PRIVATE KEY-----") != nil {
            throw SSHIdentityError.encryptedKeyUnsupported(
                cipher: "pkcs8-encrypted", kdf: "pkcs8")
        }
        let blob = try Self.decodeOpenSSHPEM(pem)
        var reader = SSHReader(blob)
        let magic: [UInt8] = Array("openssh-key-v1".utf8) + [0]
        let header = try reader.readBytes(magic.count)
        guard header == magic else {
            throw SSHIdentityError.malformed("missing openssh-key-v1 header")
        }
        let cipher = try reader.readStringUTF8()
        let kdf = try reader.readStringUTF8()
        let kdfOptions = try reader.readString()
        let keyCount = try reader.readUInt32()
        guard keyCount >= 1, keyCount <= 64 else {
            throw SSHIdentityError.malformed("invalid key count \(keyCount)")
        }
        var publicBlobs: [[UInt8]] = []
        for _ in 0..<keyCount {
            publicBlobs.append(try reader.readString())
        }
        let encryptedSection = try reader.readString()
        guard reader.isAtEnd else {
            throw SSHIdentityError.malformed("trailing bytes after private key section")
        }
        let isEncrypted: Bool
        let privateSection: [UInt8]
        if cipher == "none" && kdf == "none" {
            isEncrypted = false
            privateSection = encryptedSection
        } else {
            isEncrypted = true
            guard passphrase != nil else {
                throw SSHIdentityError.passphraseRequired(
                    cipher: cipher.isEmpty ? "unknown" : cipher)
            }
            guard let cipherSuite = SSHOpenSSHKeyCipher(rawValue: cipher) else {
                throw SSHIdentityError.encryptedKeyUnsupported(
                    cipher: cipher.isEmpty ? "unknown" : cipher, kdf: kdf.isEmpty ? "unknown" : kdf)
            }
            guard kdf == "bcrypt" else {
                throw SSHIdentityError.encryptedKeyUnsupported(
                    cipher: cipher.isEmpty ? "unknown" : cipher, kdf: kdf.isEmpty ? "unknown" : kdf)
            }
            var optionsReader = SSHReader(kdfOptions)
            let salt = try optionsReader.readString()
            let rounds = try optionsReader.readUInt32()
            guard optionsReader.isAtEnd else {
                throw SSHIdentityError.malformed("trailing bytes in bcrypt KDF options")
            }
            guard !salt.isEmpty, rounds >= 1, rounds <= 1_000_000 else {
                throw SSHIdentityError.malformed("invalid bcrypt KDF parameters")
            }
            let passphraseText = passphrase ?? ""
            // Passphrases are byte sequences, but text entry on macOS may
            // present NFC or NFD; try equivalent normalizations only when the
            // text is non-ASCII (where they differ).
            var candidatePasswords: [[UInt8]] = [Array(passphraseText.utf8)]
            let nfc = Array(passphraseText.precomposedStringWithCanonicalMapping.utf8)
            let nfd = Array(passphraseText.decomposedStringWithCanonicalMapping.utf8)
            for candidate in [nfc, nfd] where !candidatePasswords.contains(candidate) {
                candidatePasswords.append(candidate)
            }
            var decrypted: [UInt8]?
            for passwordBytes in candidatePasswords {
                guard
                    let derived = SSHBCryptPBKDF.derive(
                        password: passwordBytes, salt: salt,
                        keyLen: cipherSuite.keyLength + cipherSuite.ivLength,
                        rounds: Int(rounds))
                else {
                    throw SSHIdentityError.incorrectPassphrase
                }
                let key = Array(derived[0..<cipherSuite.keyLength])
                let iv = Array(derived[cipherSuite.keyLength...])
                guard
                    let plaintext = SSHOpenSSHAES.decrypt(
                        cipher: cipherSuite, key: key, iv: iv, data: encryptedSection)
                else {
                    throw SSHIdentityError.malformed("AES decryption of private key failed")
                }
                if plaintext.count >= 8 {
                    let check1 =
                        UInt32(plaintext[0]) << 24 | UInt32(plaintext[1]) << 16
                        | UInt32(plaintext[2]) << 8 | UInt32(plaintext[3])
                    let check2 =
                        UInt32(plaintext[4]) << 24 | UInt32(plaintext[5]) << 16
                        | UInt32(plaintext[6]) << 8 | UInt32(plaintext[7])
                    if check1 == check2 {
                        decrypted = plaintext
                        break
                    }
                }
            }
            guard let decrypted else {
                throw SSHIdentityError.incorrectPassphrase
            }
            privateSection = decrypted
        }
        guard keyCount == 1 else {
            throw SSHIdentityError.malformed("multiple keys in one file are not supported")
        }
        let embeddedPublicBlob = publicBlobs[0]

        var privateReader = SSHReader(privateSection)
        let check1 = try privateReader.readUInt32()
        let check2 = try privateReader.readUInt32()
        guard check1 == check2 else {
            if isEncrypted {
                throw SSHIdentityError.incorrectPassphrase
            }
            throw SSHIdentityError.malformed("private key check integers differ")
        }
        let keyType = try privateReader.readStringUTF8()
        let built: (Material, IdentityKind, [UInt8])
        switch keyType {
        case "ssh-ed25519":
            let publicKey = try privateReader.readString()
            let privateKey = try privateReader.readString()
            guard publicKey.count == 32 else {
                throw SSHIdentityError.malformed("Ed25519 public key has invalid length")
            }
            guard privateKey.count == 64 else {
                throw SSHIdentityError.malformed("Ed25519 private key has invalid length")
            }
            guard Array(privateKey.suffix(32)) == publicKey else {
                throw SSHIdentityError.publicKeyMismatch
            }
            let seed = Data(privateKey.prefix(32))
            let key: Curve25519.Signing.PrivateKey
            do {
                key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            } catch {
                throw SSHIdentityError.malformed("invalid Ed25519 seed")
            }
            guard Array(key.publicKey.rawRepresentation) == publicKey else {
                throw SSHIdentityError.publicKeyMismatch
            }
            let blob = try SSHHostKey(ed25519PublicKey: publicKey).blob
            built = (.ed25519(key), .ed25519, blob)
            _ = try privateReader.readString()  // comment
            try Self.validatePadding(&privateReader)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard
                let curve = SSHECDSACurve(
                    rawValue: String(keyType.dropFirst("ecdsa-sha2-".count)))
            else {
                throw SSHIdentityError.unsupportedKeyType(keyType)
            }
            let curveName = try privateReader.readStringUTF8()
            guard curveName == curve.rawValue else {
                throw SSHIdentityError.malformed("ECDSA curve name mismatch")
            }
            let publicPoint = try privateReader.readString()
            guard publicPoint.count == curve.publicPointSize, publicPoint.first == 0x04 else {
                throw SSHIdentityError.malformed("invalid ECDSA public point")
            }
            let scalar = try privateReader.readMPInt()
            let fixedScalar = try sshFixedWidth(scalar, width: curve.coordinateSize)
            let builtKey = try Self.makeECDSAMaterial(
                curve: curve, scalar: fixedScalar, publicPoint: publicPoint)
            let blob = try SSHHostKey(ecdsaCurve: curve, publicPoint: publicPoint).blob
            built = (builtKey, .ecdsa, blob)
            _ = try privateReader.readString()  // comment
            try Self.validatePadding(&privateReader)
        case "ssh-rsa":
            let n = try privateReader.readMPInt()
            let e = try privateReader.readMPInt()
            let d = try privateReader.readMPInt()
            let iqmp = try privateReader.readMPInt()
            let p = try privateReader.readMPInt()
            let q = try privateReader.readMPInt()
            let loaded = try SSHRSA.loadOpenSSHFields(
                n: n, e: e, d: d, iqmp: iqmp, p: p, q: q)
            built = (.rsa(loaded.seckey), .rsa, loaded.publicKeyBlob)
            _ = try privateReader.readString()  // comment
            try Self.validatePadding(&privateReader)
        default:
            throw SSHIdentityError.unsupportedKeyType(keyType)
        }
        guard embeddedPublicBlob == built.2 else {
            throw SSHIdentityError.publicKeyMismatch
        }
        self.init(material: built.0, kind: built.1, publicKeyBlob: built.2)
    }

    /// Loads a private key from a file (see `init(opensshPEM:passphrase:)`).
    /// Throws `SSHError.io` if the file cannot be read.
    public init(contentsOfFile path: String, passphrase: String? = nil) throws {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw SSHError.io("cannot read identity file: \(error.localizedDescription)")
        }
        let text = String(decoding: data, as: UTF8.self)
        try self.init(opensshPEM: text, passphrase: passphrase)
    }

    private static func makeECDSAMaterial(
        curve: SSHECDSACurve, scalar: [UInt8], publicPoint: [UInt8]
    ) throws -> Material {
        do {
            switch curve {
            case .nistp256:
                let key = try P256.Signing.PrivateKey(rawRepresentation: Data(scalar))
                guard Array(key.publicKey.x963Representation) == publicPoint else {
                    throw SSHIdentityError.publicKeyMismatch
                }
                return .ecdsaP256(key)
            case .nistp384:
                let key = try P384.Signing.PrivateKey(rawRepresentation: Data(scalar))
                guard Array(key.publicKey.x963Representation) == publicPoint else {
                    throw SSHIdentityError.publicKeyMismatch
                }
                return .ecdsaP384(key)
            case .nistp521:
                let key = try P521.Signing.PrivateKey(rawRepresentation: Data(scalar))
                guard Array(key.publicKey.x963Representation) == publicPoint else {
                    throw SSHIdentityError.publicKeyMismatch
                }
                return .ecdsaP521(key)
            }
        } catch let error as SSHIdentityError {
            throw error
        } catch {
            throw SSHIdentityError.malformed("invalid ECDSA private scalar")
        }
    }

    private static func validatePadding(_ reader: inout SSHReader) throws {
        var expected: UInt8 = 1
        while !reader.isAtEnd {
            let byte = try reader.readByte()
            guard byte == expected else {
                throw SSHIdentityError.malformed("invalid private key padding")
            }
            expected &+= 1
        }
    }

    private static func decodeOpenSSHPEM(_ pem: String) throws -> [UInt8] {
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let end = "-----END OPENSSH PRIVATE KEY-----"
        guard let beginRange = pem.range(of: begin) else {
            throw SSHIdentityError.notOpenSSHPrivateKey
        }
        guard let endRange = pem.range(of: end, range: beginRange.upperBound..<pem.endIndex) else {
            throw SSHIdentityError.malformed("missing END OPENSSH PRIVATE KEY")
        }
        let body = pem[beginRange.upperBound..<endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard !body.isEmpty, let data = Data(base64Encoded: body) else {
            throw SSHIdentityError.malformed("invalid base64 in private key")
        }
        return Array(data)
    }

    /// Generates a fresh Ed25519 identity (tests and ephemeral sessions).
    public static func generateEd25519() -> Identity {
        let key = Curve25519.Signing.PrivateKey()
        var writer = SSHWriter()
        writer.writeString("ssh-ed25519")
        writer.writeString(Array(key.publicKey.rawRepresentation))
        return Identity(material: .ed25519(key), kind: .ed25519, publicKeyBlob: writer.bytes)
    }

    /// Generates a fresh ECDSA identity on `curve`.
    public static func generateECDSA(curve: SSHECDSACurve = .nistp256) -> Identity {
        let material: Material
        let point: [UInt8]
        switch curve {
        case .nistp256:
            let key = P256.Signing.PrivateKey()
            material = .ecdsaP256(key)
            point = Array(key.publicKey.x963Representation)
        case .nistp384:
            let key = P384.Signing.PrivateKey()
            material = .ecdsaP384(key)
            point = Array(key.publicKey.x963Representation)
        case .nistp521:
            let key = P521.Signing.PrivateKey()
            material = .ecdsaP521(key)
            point = Array(key.publicKey.x963Representation)
        }
        var writer = SSHWriter()
        writer.writeString(curve.algorithmName)
        writer.writeString(curve.rawValue)
        writer.writeString(point)
        return Identity(material: material, kind: .ecdsa, publicKeyBlob: writer.bytes)
    }

    /// Exports this unencrypted identity as OpenSSH PEM text (for Keychain
    /// storage or round-trip tests).
    public func opensshPEM(comment: String = "") throws -> String {
        let check = UInt32.random(in: UInt32.min...UInt32.max)
        var privateSection = SSHWriter()
        privateSection.writeUInt32(check)
        privateSection.writeUInt32(check)
        switch material {
        case .ed25519(let key):
            let publicKey = Array(key.publicKey.rawRepresentation)
            let seed = Array(key.rawRepresentation)
            privateSection.writeString("ssh-ed25519")
            privateSection.writeString(publicKey)
            privateSection.writeString(seed + publicKey)
            privateSection.writeString(comment)
        case .ecdsaP256(let key):
            try Self.writeECDSAPrivateBlock(
                key: key, curve: .nistp256,
                scalar: Array(key.rawRepresentation),
                point: Array(key.publicKey.x963Representation),
                comment: comment, into: &privateSection)
        case .ecdsaP384(let key):
            try Self.writeECDSAPrivateBlock(
                key: key, curve: .nistp384,
                scalar: Array(key.rawRepresentation),
                point: Array(key.publicKey.x963Representation),
                comment: comment, into: &privateSection)
        case .ecdsaP521(let key):
            try Self.writeECDSAPrivateBlock(
                key: key, curve: .nistp521,
                scalar: Array(key.rawRepresentation),
                point: Array(key.publicKey.x963Representation),
                comment: comment, into: &privateSection)
        case .rsa(let key):
            let fields = try SSHRSA.exportOpenSSHFields(key)
            privateSection.writeString("ssh-rsa")
            privateSection.writeMPInt(fields.n)
            privateSection.writeMPInt(fields.e)
            privateSection.writeMPInt(fields.d)
            privateSection.writeMPInt(fields.iqmp)
            privateSection.writeMPInt(fields.p)
            privateSection.writeMPInt(fields.q)
            privateSection.writeString(comment)
        }
        var pad: UInt8 = 1
        while privateSection.bytes.count % 8 != 0 {
            privateSection.writeByte(pad)
            pad &+= 1
        }
        var blob = SSHWriter()
        blob.writeRaw(Array("openssh-key-v1".utf8) + [0])
        blob.writeString("none")
        blob.writeString("none")
        blob.writeString([UInt8]())
        blob.writeUInt32(1)
        blob.writeString(publicKeyBlob)
        blob.writeString(privateSection.bytes)
        let base64 = Data(blob.bytes).base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let endIndex =
                base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<endIndex]))
            index = endIndex
        }
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            + lines.joined(separator: "\n")
            + "\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private static func writeECDSAPrivateBlock<K>(
        key: K, curve: SSHECDSACurve, scalar: [UInt8], point: [UInt8], comment: String,
        into writer: inout SSHWriter
    ) throws {
        writer.writeString(curve.algorithmName)
        writer.writeString(curve.rawValue)
        writer.writeString(point)
        writer.writeMPInt(scalar)
        writer.writeString(comment)
    }

    /// Returns the SSH signature blob (string algorithm + string signature)
    /// over `signedData` for public-key authentication.
    public func signatureBlob(signedData: [UInt8], algorithm: String? = nil) throws -> [UInt8] {
        let algorithm = try algorithm ?? resolveAuthAlgorithm(serverSignatureAlgorithms: [])
        var writer = SSHWriter()
        writer.writeString(algorithm)
        switch material {
        case .ed25519(let key):
            guard algorithm == "ssh-ed25519" else {
                throw SSHError.invalidArgument(
                    "Ed25519 identity cannot sign with algorithm \(algorithm)")
            }
            let signature = try key.signature(for: Data(signedData))
            writer.writeString(Array(signature))
        case .ecdsaP256(let key):
            guard algorithm == SSHECDSACurve.nistp256.algorithmName else {
                throw SSHError.invalidArgument("ECDSA P-256 algorithm mismatch")
            }
            let raw = try key.signature(for: Data(signedData)).rawRepresentation
            try Self.writeECDSASignature(
                raw: Array(raw), coordinateSize: 32, into: &writer)
        case .ecdsaP384(let key):
            guard algorithm == SSHECDSACurve.nistp384.algorithmName else {
                throw SSHError.invalidArgument("ECDSA P-384 algorithm mismatch")
            }
            let raw = try key.signature(for: Data(signedData)).rawRepresentation
            try Self.writeECDSASignature(
                raw: Array(raw), coordinateSize: 48, into: &writer)
        case .ecdsaP521(let key):
            guard algorithm == SSHECDSACurve.nistp521.algorithmName else {
                throw SSHError.invalidArgument("ECDSA P-521 algorithm mismatch")
            }
            let raw = try key.signature(for: Data(signedData)).rawRepresentation
            try Self.writeECDSASignature(
                raw: Array(raw), coordinateSize: 66, into: &writer)
        case .rsa(let key):
            let securityAlgorithm: SecKeyAlgorithm
            switch algorithm {
            case "rsa-sha2-256":
                securityAlgorithm = .rsaSignatureMessagePKCS1v15SHA256
            case "rsa-sha2-512":
                securityAlgorithm = .rsaSignatureMessagePKCS1v15SHA512
            default:
                throw SSHError.unsupportedAlgorithm(
                    "RSA identity will not sign with \(algorithm)")
            }
            var error: Unmanaged<CFError>?
            guard
                let signature = SecKeyCreateSignature(
                    key, securityAlgorithm, Data(signedData) as CFData, &error) as Data?
            else {
                let message =
                    error?.takeRetainedValue().localizedDescription
                    ?? "RSA signing failed"
                throw SSHError.cryptoError(message)
            }
            writer.writeString(Array(signature))
        }
        return writer.bytes
    }

    private static func writeECDSASignature(
        raw: [UInt8], coordinateSize: Int, into writer: inout SSHWriter
    ) throws {
        guard raw.count == coordinateSize * 2 else {
            throw SSHError.cryptoError("unexpected ECDSA signature length")
        }
        let r = Array(raw[0..<coordinateSize])
        let s = Array(raw[coordinateSize...])
        var inner = SSHWriter()
        inner.writeMPInt(r)
        inner.writeMPInt(s)
        writer.writeString(inner.bytes)
    }
}
