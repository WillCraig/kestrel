import CryptoKit
import Foundation
import Security
import XCTest

@testable import KestrelSSH

#if os(macOS)
    @discardableResult
    private func runSSHKeygen(_ args: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        _ = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private final class SSHKeyTempDir {
        let path: String
        init() {
            path =
                FileManager.default.temporaryDirectory
                .appendingPathComponent("kestrel-ssh-key-\(UUID().uuidString)").path
            try! FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }
        func url(_ name: String) -> String { path + "/" + name }
    }

    private func pemFields(_ pem: String) throws -> (
        header: [UInt8], fields: [[UInt8]], blob: [UInt8]
    ) {
        let lines = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }
        let body = lines.joined()
        guard let data = Data(base64Encoded: body) else { throw NSError(domain: "test", code: 1) }
        let blob = Array(data)
        var offset = 0
        func readString() -> [UInt8] {
            let length =
                Int(blob[offset]) << 24 | Int(blob[offset + 1]) << 16
                | Int(blob[offset + 2]) << 8 | Int(blob[offset + 3])
            offset += 4
            let value = Array(blob[offset..<(offset + length)])
            offset += length
            return value
        }
        let header = Array(blob[0..<15])
        offset = 15
        var strings: [[UInt8]] = []
        for _ in 0..<3 { strings.append(readString()) }
        let keyCount = blob[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        var publicBlobs: [[UInt8]] = []
        for _ in 0..<keyCount { publicBlobs.append(readString()) }
        let privateStart = offset + 4
        let privateSection = readString()
        let fields = strings + [publicBlobs.flatMap { $0 }] + [privateSection]
        return (header, fields, blob)
    }

    private func reencodePEM(
        header: [UInt8], strings: [String], publicBlob: [UInt8], privateSection: [UInt8]
    ) -> String {
        var out = SSHWriter()
        out.writeRaw(header)
        for s in strings { out.writeString(s) }
        out.writeUInt32(1)
        out.writeString(publicBlob)
        out.writeString(privateSection)
        let base64 = Data(out.bytes).base64EncodedString()
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(base64)\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private func testDERLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        var value = length
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xff), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private func testDERInteger(_ unsignedBigEndian: [UInt8]) -> [UInt8] {
        var start = 0
        while start < unsignedBigEndian.count && unsignedBigEndian[start] == 0 { start += 1 }
        var magnitude = start == unsignedBigEndian.count ? [0] : Array(unsignedBigEndian[start...])
        if magnitude[0] & 0x80 != 0 { magnitude.insert(0, at: 0) }
        return [0x02] + testDERLength(magnitude.count) + magnitude
    }

    private func testDERSequence(_ content: [UInt8]) -> [UInt8] {
        [0x30] + testDERLength(content.count) + content
    }

    final class SSHIdentityEncryptionTests: XCTestCase {
        func testOpenSSHKeygenEncryptedCiphersPassphrasesAndRounds() throws {
            let dir = SSHKeyTempDir()
            let cases:
                [(type: String, bits: [String], cipher: String, rounds: Int, passphrase: String)] =
                    [
                        ("ed25519", [], "aes256-ctr", 1, "correct horse battery staple"),
                        ("ed25519", [], "aes128-ctr", 3, "pässwörd with space"),
                        ("ecdsa", ["-b", "256"], "aes256-cbc", 2, "cbc-pass phrase"),
                        ("rsa", ["-b", "2048"], "aes256-ctr", 1, "rsa pass phrase"),
                        ("ed25519", [], "aes128-cbc", 16, "cbc-128 default rounds"),
                        ("ed25519", [], "aes192-cbc", 16, "cbc-192 default rounds"),
                    ]
            for (index, item) in cases.enumerated() {
                let path = dir.url("key\(index)")
                let args =
                    ["-q", "-t", item.type] + item.bits + [
                        "-N", item.passphrase, "-f", path, "-Z", item.cipher, "-a",
                        "\(item.rounds)",
                    ]
                XCTAssertEqual(try runSSHKeygen(args), 0)
                _ = chmod(path, 0o600)
                let pem = try String(contentsOfFile: path, encoding: .utf8)
                let pubLine = try String(contentsOfFile: path + ".pub", encoding: .utf8)
                    .split(separator: " ").map(String.init)
                XCTAssertThrowsError(try Identity(opensshPEM: pem)) { error in
                    guard case SSHIdentityError.passphraseRequired(let cipher) = error else {
                        return XCTFail("expected passphraseRequired, got \(error)")
                    }
                    XCTAssertEqual(cipher, item.cipher)
                }
                XCTAssertThrowsError(
                    try Identity(opensshPEM: pem, passphrase: item.passphrase + "x")
                ) {
                    error in
                    guard case SSHIdentityError.incorrectPassphrase = error else {
                        return XCTFail("expected incorrectPassphrase, got \(error)")
                    }
                }
                let identity = try Identity(opensshPEM: pem, passphrase: item.passphrase)
                XCTAssertEqual(identity.publicKeyBase64, pubLine[1], "\(item.cipher)")
                let message = Array("encrypted-key-sign-\(index)".utf8)
                let hostKey = try SSHHostKey(blob: identity.publicKeyBlob)
                let algorithm = identity.authAlgorithm()
                let signature = try identity.signatureBlob(
                    signedData: message, algorithm: algorithm)
                XCTAssertTrue(
                    try hostKey.verifySignature(
                        signatureBlob: signature, negotiatedAlgorithm: algorithm, data: message))

                // Tamper one ciphertext byte: must fail closed.
                let parsed = try pemFields(pem)
                var blob = parsed.blob
                blob[blob.count - 1] ^= 0x40
                let tampered =
                    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
                    + Data(blob).base64EncodedString() + "\n-----END OPENSSH PRIVATE KEY-----\n"
                XCTAssertThrowsError(
                    try Identity(opensshPEM: tampered, passphrase: item.passphrase))
            }
        }

        func testCorruptCheckintAndPaddingFailClosed() throws {
            let identity = Identity.generateEd25519()
            let pem = try identity.opensshPEM(comment: "wide")
            var blob = try pemFields(pem).blob
            // Locate the private section: it is the final SSH string in the blob.
            let lines = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            let raw = Array(Data(base64Encoded: lines)!)
            var offset = 15
            func skipString() -> Int {
                let start = offset
                let len =
                    Int(raw[offset]) << 24 | Int(raw[offset + 1]) << 16
                    | Int(raw[offset + 2]) << 8 | Int(raw[offset + 3])
                offset += 4 + len
                return start
            }
            _ = skipString()
            _ = skipString()
            _ = skipString()
            offset += 4  // key count
            _ = skipString()  // public
            let lengthPos = offset
            offset += 4
            let privateStart = offset
            XCTAssertEqual(offset, privateStart)
            // Checkint mismatch (checkint2 byte flipped).
            var badCheck = blob
            badCheck[privateStart + 4] ^= 0x01
            let badCheckPEM =
                "-----BEGIN OPENSSH PRIVATE KEY-----\n"
                + Data(badCheck).base64EncodedString() + "\n-----END OPENSSH PRIVATE KEY-----\n"
            XCTAssertThrowsError(try Identity(opensshPEM: badCheckPEM)) { error in
                guard case SSHIdentityError.malformed = error else {
                    return XCTFail("expected malformed, got \(error)")
                }
            }
            // Corrupt padding byte.
            let privateEnd = raw.count
            var badPadding = blob
            badPadding[privateEnd - 1] ^= 0x7f
            let badPaddingPEM =
                "-----BEGIN OPENSSH PRIVATE KEY-----\n"
                + Data(badPadding).base64EncodedString() + "\n-----END OPENSSH PRIVATE KEY-----\n"
            XCTAssertThrowsError(try Identity(opensshPEM: badPaddingPEM)) { error in
                guard case SSHIdentityError.malformed = error else {
                    return XCTFail("expected malformed, got \(error)")
                }
            }
        }

        func testPKCS1AndPKCS8RSAPEMKeysLoadAndSign() throws {
            let dir = SSHKeyTempDir()
            let pkcs1Path = dir.url("rsa_pkcs1")
            XCTAssertEqual(
                try runSSHKeygen([
                    "-q", "-t", "rsa", "-b", "2048", "-m", "PEM", "-N", "", "-f", pkcs1Path,
                ]),
                0)
            let pkcs1PEM = try String(contentsOfFile: pkcs1Path, encoding: .utf8)
            XCTAssertTrue(pkcs1PEM.hasPrefix("-----BEGIN RSA PRIVATE KEY-----"))
            let pkcs1 = try Identity(opensshPEM: pkcs1PEM)
            XCTAssertEqual(pkcs1.kind, .rsa)

            let pkcs8Path = dir.url("rsa_pkcs8")
            XCTAssertEqual(
                try runSSHKeygen(["-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", pkcs8Path]), 0)
            XCTAssertEqual(
                try runSSHKeygen(["-q", "-p", "-m", "PKCS8", "-P", "", "-N", "", "-f", pkcs8Path]),
                0)
            let pkcs8PEM = try String(contentsOfFile: pkcs8Path, encoding: .utf8)
            XCTAssertTrue(pkcs8PEM.hasPrefix("-----BEGIN PRIVATE KEY-----"))
            let pkcs8 = try Identity(opensshPEM: pkcs8PEM)
            XCTAssertEqual(pkcs8.kind, .rsa)

            let message = Array("pem-rsa-sign".utf8)
            for identity in [pkcs1, pkcs8] {
                let hostKey = try SSHHostKey(blob: identity.publicKeyBlob)
                for algorithm in ["rsa-sha2-256", "rsa-sha2-512"] {
                    let sig = try identity.signatureBlob(signedData: message, algorithm: algorithm)
                    XCTAssertTrue(
                        try hostKey.verifySignature(
                            signatureBlob: sig, negotiatedAlgorithm: algorithm, data: message))
                }
            }
            XCTAssertThrowsError(
                try Identity(
                    opensshPEM:
                        "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n"))
        }

        func testSignaturesVerifyWithSystemSSHKeygen() throws {
            let dir = SSHKeyTempDir()
            let rsaPEM = try String(
                contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                    .appendingPathComponent("Fixtures").appendingPathComponent("id_rsa"),
                encoding: .utf8)
            let identities = [
                Identity.generateEd25519(), Identity.generateECDSA(),
                try Identity(opensshPEM: rsaPEM),
            ]
            let message = Array("independent-verify-with-ssh-keygen\n".utf8)
            let messageURL = dir.url("message")
            try Data(message).write(to: URL(fileURLWithPath: messageURL))
            for (index, identity) in identities.enumerated() {
                let namespace = "kestrel"
                var preauth = SSHWriter()
                preauth.writeRaw(Array("SSHSIG".utf8))
                preauth.writeString(namespace)
                preauth.writeString("")
                preauth.writeString("sha512")
                preauth.writeString(Array(SHA512.hash(data: Data(message))))
                let algorithm = try identity.resolveAuthAlgorithm(
                    serverSignatureAlgorithms: ["rsa-sha2-512", "rsa-sha2-256"])
                let sigBlob = try identity.signatureBlob(
                    signedData: preauth.bytes, algorithm: algorithm)
                var container = SSHWriter()
                container.writeRaw(Array("SSHSIG".utf8))
                container.writeUInt32(1)
                container.writeString(identity.publicKeyBlob)
                container.writeString(namespace)
                container.writeString("")
                container.writeString("sha512")
                container.writeString(sigBlob)
                let sigPEM =
                    "-----BEGIN SSH SIGNATURE-----\n"
                    + Data(container.bytes).base64EncodedString()
                    + "\n-----END SSH SIGNATURE-----\n"
                let sigURL = dir.url("sig\(index)")
                try sigPEM.write(toFile: sigURL, atomically: true, encoding: .utf8)
                let allowed = dir.url("allowed")
                try ("kestrel-user " + identity.publicKeyLine() + "\n").write(
                    toFile: allowed, atomically: true, encoding: .utf8)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
                process.arguments = [
                    "-Y", "verify", "-f", allowed, "-I", "kestrel-user", "-n", namespace,
                    "-s", sigURL,
                ]
                let stdin = Pipe()
                process.standardInput = stdin
                process.standardOutput = Pipe()
                process.standardError = Pipe()
                try process.run()
                try stdin.fileHandleForWriting.write(contentsOf: Data(message))
                try stdin.fileHandleForWriting.close()
                process.waitUntilExit()
                XCTAssertEqual(
                    process.terminationStatus, 0, "identity \(index) failed ssh-keygen verify")
            }
        }
        func testEncryptedKeyRoundsAboveCapRejectedQuickly() throws {
            var kdfOptions = SSHWriter()
            kdfOptions.writeString([UInt8](repeating: 0x11, count: 16))
            kdfOptions.writeUInt32(100_001)
            var blob = SSHWriter()
            blob.writeRaw(Array("openssh-key-v1".utf8) + [0])
            blob.writeString("aes256-ctr")
            blob.writeString("bcrypt")
            blob.writeString(kdfOptions.bytes)
            blob.writeUInt32(1)
            blob.writeString([0, 0, 0, 0])
            blob.writeString([UInt8](repeating: 0, count: 64))
            let pem =
                "-----BEGIN OPENSSH PRIVATE KEY-----\n"
                + Data(blob.bytes).base64EncodedString() + "\n-----END OPENSSH PRIVATE KEY-----\n"
            let started = Date()
            XCTAssertThrowsError(try Identity(opensshPEM: pem, passphrase: "pw")) { error in
                guard case SSHIdentityError.malformed = error else {
                    return XCTFail("expected malformed for excessive bcrypt rounds, got \(error)")
                }
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
        }

        func testRSA3072KeygenUserauthAndSecKeyVerify() throws {
            let dir = SSHKeyTempDir()
            let keyPath = dir.url("rsa3072")
            XCTAssertEqual(
                try runSSHKeygen(["-q", "-t", "rsa", "-b", "3072", "-N", "", "-f", keyPath]), 0)
            _ = chmod(keyPath, 0o600)
            let pem = try String(contentsOfFile: keyPath, encoding: .utf8)
            let identity = try Identity(opensshPEM: pem)
            XCTAssertEqual(identity.kind, .rsa)

            let message = Array("rsa-3072-auth".utf8)
            let signatureBlob = try identity.signatureBlob(
                signedData: message, algorithm: "rsa-sha2-512")
            let hostKey = try SSHHostKey(blob: identity.publicKeyBlob)
            XCTAssertTrue(
                try hostKey.verifySignature(
                    signatureBlob: signatureBlob, negotiatedAlgorithm: "rsa-sha2-512",
                    data: message))

            var keyReader = SSHReader(identity.publicKeyBlob)
            _ = try keyReader.readStringUTF8()
            let exponent = try keyReader.readMPInt()
            let modulus = try keyReader.readMPInt()
            let der = testDERSequence(testDERInteger(modulus) + testDERInteger(exponent))
            let attributes: [CFString: Any] = [
                kSecAttrKeyType: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass: kSecAttrKeyClassPublic,
                kSecAttrKeySizeInBits: 3072,
            ]
            var cfError: Unmanaged<CFError>?
            guard
                let publicKey = SecKeyCreateWithData(
                    Data(der) as CFData, attributes as CFDictionary, &cfError)
            else {
                return XCTFail("failed to build 3072-bit SecKey public key")
            }
            var sigReader = SSHReader(signatureBlob)
            let sigAlgorithm = try sigReader.readStringUTF8()
            XCTAssertEqual(sigAlgorithm, "rsa-sha2-512")
            let signature = try sigReader.readString()
            XCTAssertTrue(
                SecKeyVerifySignature(
                    publicKey, .rsaSignatureMessagePKCS1v15SHA512, Data(message) as CFData,
                    Data(signature) as CFData, &cfError))

            let server = try FakeSSHServer()
            defer { server.stop() }
            let config = ConnectionConfig(
                host: "127.0.0.1", username: "testuser", identity: identity,
                verifier: FixedHostKeyVerifier(server.hostKey.hostKeyFingerprint)
            ).withPort(server.port).withTimeout(.seconds(10))
            let connection = try SshConnection.connectSync(config)
            XCTAssertEqual(try connection.execSync("echo-probe").stdoutStr, "echo-ok\n")
            connection.disconnectSync()
            XCTAssertEqual(server.state.snapshot { $0.lastAuthAlgorithm }, "rsa-sha2-512")
        }

    }

#endif
