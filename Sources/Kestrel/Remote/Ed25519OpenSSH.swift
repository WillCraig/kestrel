import CryptoKit
import Foundation
import os

/// Errors importing or generating an Ed25519 identity in OpenSSH format.
enum Ed25519KeyError: Error, LocalizedError {
    case notOpenSSHPrivateKey
    case malformed(String)
    case encryptedNotSupported(cipher: String)
    case unsupportedType(String)
    case publicKeyMismatch

    var errorDescription: String? {
        switch self {
        case .notOpenSSHPrivateKey:
            return "Paste the full private key in OpenSSH format, starting with -----BEGIN OPENSSH PRIVATE KEY----- (the file ~/.ssh/id_ed25519 on your Mac)."
        case .malformed(let detail):
            return "This does not look like a valid Ed25519 private key. \(detail)"
        case .encryptedNotSupported(let cipher):
            return "This key is encrypted (\(cipher)). Import an unencrypted key, or generate a new key on this iPad instead."
        case .unsupportedType(let type):
            return "Only Ed25519 keys are supported for import right now (found \(type)). Generate an Ed25519 key on this iPad instead."
        case .publicKeyMismatch:
            return "The public and private halves of this key do not match, so it was not imported."
        }
    }
}

/// A generated or imported Ed25519 identity, encoded for the ssh stack.
///
/// The private half is rendered as an unencrypted OpenSSH PEM
/// (`-----BEGIN OPENSSH PRIVATE KEY-----`) — the exact text format the
/// kestrel-core russh client loads via `Identity::from_openssh`. Callers
/// must treat `privateKeyPEM` as secret and keep it in the Keychain only.
struct Ed25519Identity {
    /// OpenSSH PEM text of the (unencrypted) private key.
    let privateKeyPEM: String
    /// `authorized_keys` line: `ssh-ed25519 <base64> [comment]`.
    let publicKeyLine: String
    /// SHA-256 fingerprint, base64 without padding (43 chars), as printed
    /// after `SHA256:` by `ssh-keygen -lf`.
    let fingerprint: String
    /// Raw 32-byte public key.
    let publicKeyRaw: Data
}

private let sshSignposter = OSSignposter(
    subsystem: "com.willcraig.kestrel", category: "RemoteKeys")

/// On-device Ed25519 generation and OpenSSH import/export, using CryptoKit.
///
/// Only the platform glue lives here; verification of the key against a
/// host happens in kestrel-core (russh) once the connection test is wired.
enum Ed25519OpenSSH {
    static let keyType = "ssh-ed25519"

    /// Generates a fresh Ed25519 keypair on device.
    static func generate(comment: String) -> Ed25519Identity {
        let state = sshSignposter.beginInterval("generateEd25519")
        defer { sshSignposter.endInterval("generateEd25519", state) }
        let signingKey = Curve25519.Signing.PrivateKey()
        return identity(
            seed: signingKey.rawRepresentation,
            publicRaw: signingKey.publicKey.rawRepresentation,
            comment: comment)
    }

    /// Parses an unencrypted OpenSSH Ed25519 private key (PEM text).
    ///
    /// Accepts keys produced by `ssh-keygen` and by ``generate(comment:)``.
    /// Encrypted keys and non-Ed25519 keys are rejected with a descriptive
    /// error; the private key is verified against its public half via
    /// CryptoKit before being trusted.
    static func parse(privateKeyPEM pem: String) throws -> Ed25519Identity {
        let state = sshSignposter.beginInterval("importEd25519")
        defer { sshSignposter.endInterval("importEd25519", state) }
        let blob = try decodePEM(pem)
        var reader = Reader(blob)
        let magic = try reader.readBytes(15)
        guard magic == Data("openssh-key-v1\0".utf8) else {
            throw Ed25519KeyError.malformed("Missing openssh-key-v1 header.")
        }
        let cipher = try reader.readString()
        let kdf = try reader.readString()
        _ = try reader.readString() // kdfoptions
        guard cipher == [UInt8]("none".utf8) else {
            throw Ed25519KeyError.encryptedNotSupported(
                cipher: String(bytes: cipher, encoding: .utf8) ?? "unknown")
        }
        guard kdf == [UInt8]("none".utf8) else {
            throw Ed25519KeyError.encryptedNotSupported(
                cipher: String(bytes: kdf, encoding: .utf8) ?? "unknown")
        }
        let keyCount = try reader.readUInt32()
        guard keyCount >= 1 else {
            throw Ed25519KeyError.malformed("Key file contains no keys.")
        }
        let embeddedPublic = try reader.readString()
        let publicRaw = try parsePublicBlob(Data(embeddedPublic))
        let privateSection = try reader.readString()
        let parsed = try parsePrivateSection(Data(privateSection))
        guard parsed.publicRaw == publicRaw else {
            throw Ed25519KeyError.publicKeyMismatch
        }
        // Verify the seed really produces the claimed public key.
        let signingKey: Curve25519.Signing.PrivateKey
        do {
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: parsed.seed)
        } catch {
            throw Ed25519KeyError.malformed("Private key has an invalid length.")
        }
        guard signingKey.publicKey.rawRepresentation == publicRaw else {
            throw Ed25519KeyError.publicKeyMismatch
        }
        return identity(seed: parsed.seed, publicRaw: publicRaw, comment: "")
    }

    /// `authorized_keys` line for a raw 32-byte Ed25519 public key.
    static func publicKeyLine(publicRaw: Data, comment: String) -> String {
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let encoded = wirePublicKey(publicRaw).base64EncodedString()
        return trimmed.isEmpty ? "\(keyType) \(encoded)" : "\(keyType) \(encoded) \(trimmed)"
    }

    /// SHA-256 fingerprint (base64, no padding) of a raw Ed25519 public key.
    static func fingerprint(publicRaw: Data) -> String {
        let digest = SHA256.hash(data: wirePublicKey(publicRaw))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Encoding

    private static func identity(seed: Data, publicRaw: Data, comment: String) -> Ed25519Identity {
        Ed25519Identity(
            privateKeyPEM: encodePrivatePEM(seed: seed, publicRaw: publicRaw),
            publicKeyLine: publicKeyLine(publicRaw: publicRaw, comment: comment),
            fingerprint: fingerprint(publicRaw: publicRaw),
            publicKeyRaw: publicRaw)
    }

    /// SSH wire encoding of an Ed25519 public key: string(type) || string(key).
    static func wirePublicKey(_ publicRaw: Data) -> Data {
        sshString(Data(keyType.utf8)) + sshString(publicRaw)
    }

    private static func encodePrivatePEM(seed: Data, publicRaw: Data) -> String {
        let check = UInt32.random(in: UInt32.min ... UInt32.max)
        var plain = Data()
        plain += uint32(check)
        plain += uint32(check)
        plain += sshString(Data(keyType.utf8))
        plain += sshString(publicRaw)
        plain += sshString(seed + publicRaw) // 64 bytes: seed || public
        // Pad to a multiple of the 8-byte block size with 1, 2, 3, ...
        var padding: [UInt8] = []
        while (plain.count + padding.count) % 8 != 0 {
            padding.append(UInt8(padding.count + 1))
        }
        plain += Data(padding)

        var blob = Data("openssh-key-v1\0".utf8)
        blob += sshString(Data("none".utf8))
        blob += sshString(Data("none".utf8))
        blob += sshString(Data())
        blob += uint32(1)
        blob += sshString(wirePublicKey(publicRaw))
        blob += sshString(plain)
        return pemEncode(blob)
    }

    private static func pemEncode(_ blob: Data) -> String {
        let base64 = blob.base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index ..< end]))
            index = end
        }
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            + lines.joined(separator: "\n")
            + "\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private static func decodePEM(_ pem: String) throws -> Data {
        let begin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        let end = "-----END OPENSSH PRIVATE KEY-----"
        guard let beginRange = pem.range(of: begin), let endRange = pem.range(of: end) else {
            throw Ed25519KeyError.notOpenSSHPrivateKey
        }
        let body = pem[beginRange.upperBound ..< endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard let data = Data(base64Encoded: body) else {
            throw Ed25519KeyError.malformed("The base64 body could not be decoded.")
        }
        return data
    }

    // MARK: - Decoding helpers

    private static func parsePublicBlob(_ blob: Data) throws -> Data {
        var reader = Reader(blob)
        let typeBytes = try reader.readString()
        guard typeBytes == [UInt8](keyType.utf8) else {
            let type = String(bytes: typeBytes, encoding: .utf8) ?? "unknown"
            throw Ed25519KeyError.unsupportedType(type.isEmpty ? "unknown" : type)
        }
        let raw = try reader.readString()
        guard raw.count == 32 else {
            throw Ed25519KeyError.malformed("Public key has an unexpected length.")
        }
        return Data(raw)
    }

    private static func parsePrivateSection(_ section: Data) throws -> (seed: Data, publicRaw: Data) {
        var reader = Reader(section)
        let check1 = try reader.readUInt32()
        let check2 = try reader.readUInt32()
        guard check1 == check2 else {
            throw Ed25519KeyError.encryptedNotSupported(cipher: "encrypted")
        }
        let typeBytes = try reader.readString()
        guard typeBytes == [UInt8](keyType.utf8) else {
            let type = String(bytes: typeBytes, encoding: .utf8) ?? "unknown"
            throw Ed25519KeyError.unsupportedType(type.isEmpty ? "unknown" : type)
        }
        let publicRaw = try reader.readString()
        let privateRaw = try reader.readString()
        guard publicRaw.count == 32, privateRaw.count == 64 else {
            throw Ed25519KeyError.malformed("Private key section has an unexpected length.")
        }
        let seed = Data(privateRaw.prefix(32))
        guard Data(privateRaw.suffix(32)) == Data(publicRaw) else {
            throw Ed25519KeyError.publicKeyMismatch
        }
        return (seed, Data(publicRaw))
    }

    private static func sshString(_ data: Data) -> Data {
        uint32(UInt32(data.count)) + data
    }

    private static func uint32(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

/// Bounds-checked cursor over SSH wire data; throws instead of trapping.
private struct Reader {
    private let data: Data
    private var offset = 0

    init(_ data: Data) { self.data = data }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else {
            throw Ed25519KeyError.malformed("Unexpected end of key data.")
        }
        defer { offset += count }
        return data.subdata(in: offset ..< offset + count)
    }

    mutating func readUInt32() throws -> UInt32 {
        let bytes = try readBytes(4)
        return UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
    }

    mutating func readString() throws -> [UInt8] {
        let length = Int(try readUInt32())
        return [UInt8](try readBytes(length))
    }
}
