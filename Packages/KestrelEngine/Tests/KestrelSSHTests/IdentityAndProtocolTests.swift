import CryptoKit
import KestrelTestSupport
import XCTest

@testable import KestrelSSH

private func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

private func bytes(fromHex string: String) -> [UInt8] {
    var result: [UInt8] = []
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        result.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return result
}

private func fixtureURL(_ name: String) -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")
        .appendingPathComponent(name)
}

private func fixtureKey(_ name: String) throws -> Identity {
    let pem = try String(contentsOf: fixtureURL(name), encoding: .utf8)
    return try Identity(opensshPEM: pem)
}

final class IdentityAndProtocolTests: XCTestCase {
    // Throwaway key copied from core/crates/remote/src/client/config.rs.
    private let rustEd25519Key = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACA+E5TV02Nj5ZT12XZSA1itu63mCTcNAV2M+bqvnyYUVAAAAJCjM3V1ozN1
        dQAAAAtzc2gtZWQyNTUxOQAAACA+E5TV02Nj5ZT12XZSA1itu63mCTcNAV2M+bqvnyYUVA
        AAAEAutwvu/3+aJhhnEIbu9wMwTDF+V3m8hdgqzdyUen76zD4TlNXTY2PllPXZdlIDWK27
        reYJNw0BXYz5uq+fJhRUAAAADXVidW50dUBjdXJzb3I=
        -----END OPENSSH PRIVATE KEY-----
        """

    private let rustEncryptedEd25519Key = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAg8BZ9j+
        pjtjqw3hlNFE++AAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIPJB4YsgtEi0l780
        3OBUqrREkNqfA+Xvr9KwbKIQwb8XAAAAkFlS9+uha716ic2gpT/7rpRB4zeAS5NZMRSlG9
        uYZkGBKRPFIiqs+Wgxs94Nj/KgrYpp00CdlPzripaa6ew/tZnR1w3XIKsS9W21TvnXEHep
        YEtoyhk/nnrJLve02PbR1TC1K1KVjho4kbREsSdee8XH4vhnxUScb7TE51IdtubvsVTxx6
        bn7QW8vJ0IY9kLCA==
        -----END OPENSSH PRIVATE KEY-----
        """

    // MARK: - Identity parsing / generation

    // core/crates/remote/src/client/config.rs::ed25519_openssh_key_loads
    func testEd25519OpenSSHKeyLoads() throws {
        let identity = try Identity(opensshPEM: rustEd25519Key)
        XCTAssertEqual(identity.kind, .ed25519)
        XCTAssertEqual(identity.fingerprint, "m1YQgTnCy+r9lNSyhcugFmDXHe45HXNJCLsLHamjXjQ")
        XCTAssertEqual(identity.fingerprint.count, 43)
        XCTAssertTrue(identity.publicKeyLine(comment: "c").hasPrefix("ssh-ed25519 "))
    }

    // core/crates/remote/src/client/config.rs::encrypted_ed25519_needs_passphrase
    func testEncryptedEd25519NeedsPassphraseTypedError() throws {
        XCTAssertThrowsError(try Identity(opensshPEM: rustEncryptedEd25519Key, passphrase: nil)) {
            error in
            guard case SSHIdentityError.passphraseRequired(let cipher) = error else {
                return XCTFail("expected passphraseRequired, got \(error)")
            }
            XCTAssertEqual(cipher, "aes256-ctr")
        }
        XCTAssertThrowsError(
            try Identity(opensshPEM: rustEncryptedEd25519Key, passphrase: "wrong")
        ) { error in
            guard case SSHIdentityError.incorrectPassphrase = error else {
                return XCTFail("expected incorrectPassphrase, got \(error)")
            }
        }
        // Encrypted aes256-ctr/bcrypt container decrypts with the right
        // passphrase (passphrase "test-pass" from the Rust fixture).
        let decrypted = try Identity(
            opensshPEM: rustEncryptedEd25519Key, passphrase: "test-pass")
        XCTAssertEqual(decrypted.kind, .ed25519)
        XCTAssertEqual(decrypted.fingerprint, "8Qe4ppq2GNZJTNviabsKJPbs9Z8ZwBrL9AALHzf7KoA")
    }

    // core/crates/remote/src/client/config.rs::garbage_key_is_rejected
    func testGarbageKeyIsRejected() {
        XCTAssertThrowsError(try Identity(opensshPEM: "not a key")) { error in
            guard case SSHIdentityError.notOpenSSHPrivateKey = error else {
                return XCTFail("expected notOpenSSHPrivateKey, got \(error)")
            }
        }
        XCTAssertThrowsError(try Identity(opensshPEM: "")) { error in
            guard case SSHIdentityError.notOpenSSHPrivateKey = error else {
                return XCTFail("expected notOpenSSHPrivateKey, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try Identity(
                opensshPEM:
                    "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n"
            )
        )
    }

    // core/crates/remote/src/client/config.rs::debug_never_leaks_secret
    func testDebugNeverLeaksSecret() throws {
        let identity = try fixtureKey("id_ed25519")
        let text = "\(identity) \(String(reflecting: identity))"
        XCTAssertTrue(text.contains("Ed25519"), text)
        XCTAssertTrue(text.contains(identity.fingerprint), text)
        XCTAssertFalse(text.contains("BEGIN OPENSSH PRIVATE KEY"), text)
        XCTAssertFalse(text.contains("b3BlbnNzaC1rZXktdjE"), text)
    }

    // core/crates/remote/src/client/config.rs::generated_identity_is_ed25519
    func testGeneratedIdentityIsEd25519() throws {
        let identity = Identity.generateEd25519()
        XCTAssertEqual(identity.kind, .ed25519)
        XCTAssertEqual(identity.fingerprint.count, 43)
        XCTAssertEqual(identity.publicKeyBlob.count, 4 + 11 + 4 + 32)
        let pem = try identity.opensshPEM(comment: "generated")
        let reloaded = try Identity(opensshPEM: pem)
        XCTAssertEqual(reloaded, identity)
        XCTAssertEqual(reloaded.fingerprint, identity.fingerprint)
        XCTAssertEqual(reloaded.kind, .ed25519)
    }

    func testGeneratedECDSARoundtripsAndMatchesSSHKeygenFingerprints() throws {
        let expectations: [(SSHECDSACurve, String, String)] = [
            (.nistp256, "id_ecdsa_p256", "QiVdIx7lQEmJe9oFAWCAKvmjiLTYBgsyU/x74OoZkAM"),
            (.nistp384, "id_ecdsa_p384", "UYfPrWnDGfnICrxhUAAnU+rnEpG47ml6xKyVT5e3cjA"),
            (.nistp521, "id_ecdsa_p521", "aruXiB6d+hS8Tmc/FXpjjwgF52c7ngMY+rAGsUI+C9M"),
        ]
        for (curve, fixtureName, expectedFingerprint) in expectations {
            let fixture = try fixtureKey(fixtureName)
            XCTAssertEqual(fixture.kind, .ecdsa)
            XCTAssertEqual(fixture.fingerprint, expectedFingerprint)

            let generated = Identity.generateECDSA(curve: curve)
            XCTAssertEqual(generated.kind, .ecdsa)
            XCTAssertEqual(generated.fingerprint.count, 43)
            let pem = try generated.opensshPEM(comment: "ecdsa")
            let reloaded = try Identity(opensshPEM: pem)
            XCTAssertEqual(reloaded, generated)
            XCTAssertEqual(reloaded.fingerprint, generated.fingerprint)
            XCTAssertEqual(reloaded.authAlgorithm(), curve.algorithmName)
        }
        let edFixture = try fixtureKey("id_ed25519")
        XCTAssertEqual(edFixture.fingerprint, "Wf4nPc/ubSE3fdhZT+bq6pq8tQvnKYe8tRFv8blKhAw")
    }

    func testOpenSSHRSAIdentityLoadsAndSigns() throws {
        let identity = try fixtureKey("id_rsa")
        XCTAssertEqual(identity.kind, .rsa)
        XCTAssertEqual(identity.fingerprint, "+ZQSUFAJftil77VSc6w+m+URYoNnmsjgrPHfECqrrGg")
        XCTAssertEqual(identity.authAlgorithm(), "rsa-sha2-512")
        XCTAssertEqual(
            identity.authAlgorithm(serverSignatureAlgorithms: ["rsa-sha2-256"]), "rsa-sha2-256")
        let message = Array("rsa-auth-test".utf8)
        let hostKey = try SSHHostKey(blob: identity.publicKeyBlob)
        let signature = try identity.signatureBlob(
            signedData: message, algorithm: "rsa-sha2-512")
        XCTAssertTrue(
            try hostKey.verifySignature(
                signatureBlob: signature, negotiatedAlgorithm: "rsa-sha2-512", data: message))
        let signature256 = try identity.signatureBlob(
            signedData: message, algorithm: "rsa-sha2-256")
        XCTAssertTrue(
            try hostKey.verifySignature(
                signatureBlob: signature256, negotiatedAlgorithm: "rsa-sha2-256", data: message))
        XCTAssertThrowsError(
            try identity.signatureBlob(signedData: message, algorithm: "ssh-rsa"))
        let pem = try identity.opensshPEM(comment: "rsa-roundtrip")
        let reloaded = try Identity(opensshPEM: pem)
        XCTAssertEqual(reloaded, identity)
    }

    func testOpenSSHRSARejectsSHA1OnlyServer() throws {
        let identity = try fixtureKey("id_rsa")
        XCTAssertThrowsError(
            try identity.resolveAuthAlgorithm(serverSignatureAlgorithms: ["ssh-rsa"])
        ) { error in
            guard case SSHError.unsupportedAlgorithm = error else {
                return XCTFail("expected unsupportedAlgorithm, got \(error)")
            }
        }
        XCTAssertEqual(
            try identity.resolveAuthAlgorithm(serverSignatureAlgorithms: []), "rsa-sha2-512")
    }

    func testIdentityFromFile() throws {
        let identity = try Identity(contentsOfFile: fixtureURL("id_ed25519").path)
        XCTAssertEqual(identity.kind, .ed25519)
        XCTAssertThrowsError(try Identity(contentsOfFile: "/nonexistent/kestrel-id")) { error in
            guard case SSHError.io = error else {
                return XCTFail("expected io error, got \(error)")
            }
        }
    }

    // MARK: - Host keys

    func testHostKeyParsingTypedDataAndFingerprints() throws {
        let ed = try fixtureKey("id_ed25519")
        let edHostKey = try SSHHostKey(blob: ed.publicKeyBlob)
        guard case .ed25519(let edPublic) = edHostKey.data else {
            return XCTFail("expected ed25519 data")
        }
        XCTAssertEqual(edPublic.count, 32)
        XCTAssertEqual(edHostKey.fingerprint, "Wf4nPc/ubSE3fdhZT+bq6pq8tQvnKYe8tRFv8blKhAw")

        let ec = try fixtureKey("id_ecdsa_p256")
        let ecHostKey = try SSHHostKey(blob: ec.publicKeyBlob)
        guard case .ecdsa(let curve, let point) = ecHostKey.data else {
            return XCTFail("expected ecdsa data")
        }
        XCTAssertEqual(curve, .nistp256)
        XCTAssertEqual(point.count, 65)
        XCTAssertEqual(point.first, 0x04)
        XCTAssertEqual(ecHostKey.canonicalAlgorithm, "ecdsa-sha2-nistp256")

        let rsaLine = try String(contentsOf: fixtureURL("id_rsa.pub"), encoding: .utf8)
            .split(separator: " ").map(String.init)
        let rsaHostKey = try SSHHostKey(
            knownHostsAlgorithm: rsaLine[0], base64Blob: rsaLine[1])
        guard case .rsa(let exponent, let modulus) = rsaHostKey.data else {
            return XCTFail("expected rsa data")
        }
        XCTAssertFalse(exponent.isEmpty)
        XCTAssertEqual(modulus.count, 256)
        XCTAssertEqual(rsaHostKey.fingerprint, "+ZQSUFAJftil77VSc6w+m+URYoNnmsjgrPHfECqrrGg")

        var unsupported = SSHWriter()
        unsupported.writeString("ssh-dss")
        unsupported.writeString([1, 2, 3])
        XCTAssertThrowsError(try SSHHostKey(blob: unsupported.bytes)) { error in
            guard case SSHError.unsupportedAlgorithm("ssh-dss") = error else {
                return XCTFail("expected unsupportedAlgorithm, got \(error)")
            }
        }
        XCTAssertThrowsError(try SSHHostKey(blob: [0, 0, 0, 5, 1]))
    }

    // MARK: - Config defaults and errors

    func testConfigDefaultsAndBuilders() {
        let identity = Identity.generateEd25519()
        let config = ConnectionConfig(
            host: "builder.local", username: "will", identity: identity,
            verifier: RejectUnknownHostVerifier())
        XCTAssertEqual(config.port, 22)
        XCTAssertEqual(config.host, "builder.local")
        XCTAssertEqual(config.username, "will")
        XCTAssertEqual(config.connectTimeout, .seconds(15))
        XCTAssertEqual(config.hostKeyPromptTimeout, .seconds(120))
        XCTAssertEqual(SSHDefaults.port, 22)
        XCTAssertEqual(SSHDefaults.connectTimeout, .seconds(15))
        XCTAssertEqual(SSHDefaults.hostKeyPromptTimeout, .seconds(120))
        XCTAssertEqual(SSHDefaults.stderrTailBytes, 16 * 1024)
        XCTAssertEqual(SSHDefaults.closeTimeout, .seconds(5))

        let custom = config.withPort(2222).withTimeout(.seconds(3)).withHostKeyPromptTimeout(
            .milliseconds(50))
        XCTAssertEqual(custom.port, 2222)
        XCTAssertEqual(custom.connectTimeout, .seconds(3))
        XCTAssertEqual(custom.hostKeyPromptTimeout, .milliseconds(50))
        XCTAssertEqual(config.port, 22)
    }

    func testExecLimitsDefaults() {
        let limits = ExecLimits.default
        XCTAssertEqual(limits.maxStdoutBytes, defaultMaxExecOutputBytes)
        XCTAssertEqual(limits.maxStderrBytes, defaultMaxExecOutputBytes)
        XCTAssertEqual(defaultMaxExecOutputBytes, 1024 * 1024)
        XCTAssertEqual(limits.timeout, .zero)
        let timed = limits.withTimeout(.seconds(3))
        XCTAssertEqual(timed.timeout, .seconds(3))
        let uncapped = timed.unboundedOutput()
        XCTAssertEqual(uncapped.maxStdoutBytes, 0)
        XCTAssertEqual(uncapped.maxStderrBytes, 0)
        XCTAssertEqual(uncapped.timeout, .seconds(3))
    }

    func testErrorDescriptionsAndPermanentClassification() {
        let errors: [SSHError] = [
            .authFailed,
            .hostKeyRejected(fingerprint: "fp"),
            .hostKeyChanged(fingerprint: "fp", line: 3),
            .timeout,
            .unreachable("refused"),
            .protocolError("bad"),
            .cryptoError("bad"),
            .closed,
            .knownHosts("bad"),
            .deadlineExceeded(operation: "op", timeout: .seconds(1)),
            .outputTooLarge(command: "cmd", stream: "stdout", limit: 4),
            .invalidArgument("bad"),
            .channelOpenFailed(reason: 3, description: "no"),
            .channelRequestFailed(request: "exec"),
            .remoteCommand(command: "cmd", status: 2, stderr: " err \n"),
            .unsupportedAlgorithm("x"),
            .io("boom"),
        ]
        for error in errors {
            XCTAssertFalse(error.description.isEmpty)
        }
        XCTAssertEqual(SSHError.authFailed.description, "server rejected public-key authentication")
        XCTAssertTrue(SSHError.hostKeyRejected(fingerprint: "x").description.contains("SHA256:x"))
        XCTAssertTrue(
            SSHError.hostKeyChanged(fingerprint: "x", line: 2).description.contains("line 2"))
        XCTAssertTrue(isPermanentFailure(.authFailed))
        XCTAssertTrue(isPermanentFailure(.hostKeyRejected(fingerprint: "x")))
        XCTAssertTrue(isPermanentFailure(.hostKeyChanged(fingerprint: "x", line: 1)))
        XCTAssertFalse(isPermanentFailure(.timeout))
        XCTAssertFalse(isPermanentFailure(.closed))
        XCTAssertFalse(isPermanentFailure(.io("x")))
    }

    func testShellQuotingAndParentDirHelpers() {
        XCTAssertEqual(sshShellQuote("plain"), "'plain'")
        XCTAssertEqual(sshShellQuote(""), "''")
        XCTAssertEqual(sshShellQuote("/a b/c"), "'/a b/c'")
        XCTAssertEqual(sshShellQuote("a'b"), "'a'\\''b'")
        XCTAssertEqual(sshShellQuote("$HOME/x"), "'$HOME/x'")
        XCTAssertEqual(sshRemoteParentDir("/a/b/c"), "/a/b")
        XCTAssertEqual(sshRemoteParentDir("/c"), "/")
        XCTAssertEqual(sshRemoteParentDir("c"), ".")
        XCTAssertEqual(sshRemoteParentDir("/a/"), "/a")
        XCTAssertEqual(sshRemoteParentDir(""), ".")
    }

    // MARK: - Wire vectors

    func testWireEncodingVectors() throws {
        var writer = SSHWriter()
        writer.writeString("abc")
        XCTAssertEqual(hex(writer.bytes), "00000003616263")

        writer = SSHWriter()
        writer.writeMPInt([0x00, 0x80, 0x01])
        XCTAssertEqual(hex(writer.bytes), "00000003008001")
        writer = SSHWriter()
        writer.writeMPInt([])
        XCTAssertEqual(hex(writer.bytes), "00000000")
        writer = SSHWriter()
        writer.writeMPInt([0x00, 0x00])
        XCTAssertEqual(hex(writer.bytes), "00000000")
        writer = SSHWriter()
        writer.writeNameList(["a", "b"])
        XCTAssertEqual(hex(writer.bytes), "00000003612c62")

        var reader = SSHReader(bytes(fromHex: "00000003008001"))
        XCTAssertEqual(try reader.readMPInt(), [0x80, 0x01])
        XCTAssertTrue(reader.isAtEnd)
        var negative = SSHReader(bytes(fromHex: "0000000180"))
        XCTAssertThrowsError(try negative.readMPInt())
        var truncated = SSHReader(bytes(fromHex: "000000040102"))
        XCTAssertThrowsError(try truncated.readString())
        var badBool = SSHReader([2])
        XCTAssertThrowsError(try badBool.readBoolean())
        var badNameList = SSHReader(bytes(fromHex: "00000003612c2c"))
        XCTAssertThrowsError(try badNameList.readNameList())
    }

    func testWirePropertyReaderNeverCrashes() {
        let harness = PropertyHarness(seed: 0x5353_4857, runs: 128)
        harness.check({ rng in
            let length = rng.nextInt(upperBound: 96)
            return (0..<length).map { _ in UInt8(rng.next() & 0xFF) }
        }) { raw in
            var reader = SSHReader(raw)
            _ = try? reader.readUInt32()
            _ = try? reader.readString()
            _ = try? reader.readNameList()
            _ = try? reader.readMPInt()
            _ = try? reader.readBoolean()
        }
        var rng = SplitMix64(seed: 0x1234)
        for _ in 0..<64 {
            let count = rng.nextInt(upperBound: 64)
            let raw = (0..<count).map { _ in UInt8(rng.next() & 0xFF) }
            var writer = SSHWriter()
            writer.writeMPInt(raw)
            var reader = SSHReader(writer.bytes)
            let decoded = (try? reader.readMPInt()) ?? []
            let normalized = Array(raw.drop(while: { $0 == 0 }))
            XCTAssertEqual(decoded, normalized)
            // Re-encoding is canonical.
            var again = SSHWriter()
            again.writeMPInt(decoded)
            XCTAssertEqual(again.bytes, writer.bytes)
        }
    }

    // RFC 7748 §6.1 X25519 test vector, pinned through CryptoKit.
    func testX25519RFC7748Vector() throws {
        let scalar = bytes(
            fromHex: "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4")
        let peer = bytes(
            fromHex: "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c")
        let expected = bytes(
            fromHex: "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552")
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: Data(scalar))
        let publicKey = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Data(peer))
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        let raw = shared.withUnsafeBytes { Array($0) }
        XCTAssertEqual(raw, expected)
    }

    func testExchangeHashAndKeyDerivationVectors() {
        let clientVersion = "SSH-2.0-Client"
        let serverVersion = "SSH-2.0-Server"
        let clientInit: [UInt8] = [1, 2, 3]
        let serverInit: [UInt8] = [4, 5, 6]
        let hostKey: [UInt8] = [7, 8]
        let qc = (0..<32).map { UInt8(($0 * 3 + 1) & 0xFF) }
        let qs = (0..<32).map { UInt8(($0 * 5 + 2) & 0xFF) }
        let shared = (0..<32).map { UInt8(($0 * 7 + 3) & 0xFF) }
        let hash = SSHKeyDerivation.exchangeHash(
            clientVersion: clientVersion,
            serverVersion: serverVersion,
            clientKexInit: clientInit,
            serverKexInit: serverInit,
            hostKeyBlob: hostKey,
            clientEphemeral: qc,
            serverEphemeral: qs,
            sharedSecret: shared
        )
        XCTAssertEqual(
            hex(hash), "6048acbdba72bdaa132977c0b166425e60998a48f590e48a42fc14d70590be2c")
        let mpintK = SSHWriter.mpintEncoded(shared)
        XCTAssertEqual(
            hex(
                SSHKeyDerivation.deriveKey(
                    letter: UInt8(ascii: "A"), length: 12, mpintEncodedSharedSecret: mpintK,
                    exchangeHash: hash, sessionID: hash)),
            "0beca663c55abecc27245d0f")
        XCTAssertEqual(
            hex(
                SSHKeyDerivation.deriveKey(
                    letter: UInt8(ascii: "B"), length: 12, mpintEncodedSharedSecret: mpintK,
                    exchangeHash: hash, sessionID: hash)),
            "e3377525426f1d6f7f208569")
        XCTAssertEqual(
            hex(
                SSHKeyDerivation.deriveKey(
                    letter: UInt8(ascii: "C"), length: 32, mpintEncodedSharedSecret: mpintK,
                    exchangeHash: hash, sessionID: hash)),
            "c69052f534bf23fecc301152b12d64f55ead2a4f5cbd775c45c7ae3b6985dbe5")
        XCTAssertEqual(
            hex(
                SSHKeyDerivation.deriveKey(
                    letter: UInt8(ascii: "D"), length: 16, mpintEncodedSharedSecret: mpintK,
                    exchangeHash: hash, sessionID: hash)),
            "7a3581dfbe3f5cb5c72bdf791bacc94f")
    }

    // MARK: - Packet codec vectors

    func testPlaintextPacketVector() throws {
        let payload = Array("hello world".utf8)
        let codec = SSHPacketCodec(padding: { count in [UInt8](repeating: 0, count: count) })
        let stream = MemoryByteStream()
        try codec.writePacket(payload, to: stream)
        XCTAssertEqual(codec.sendSequence, 1)
        let expected = "00000014" + "08" + hex(payload) + String(repeating: "00", count: 8)
        XCTAssertEqual(hex(stream.written), expected)

        let readerCodec = SSHPacketCodec()
        let input = MemoryByteStream(readBytes: stream.written)
        let decoded = try readerCodec.readPacket(from: input)
        XCTAssertEqual(decoded, payload)
        XCTAssertEqual(readerCodec.receiveSequence, 1)
    }

    func testAESGCMPacketVectors() throws {
        let payload = Array("hello world".utf8)
        let key128 = Array(UInt8(0)..<UInt8(16))
        let iv = Array(UInt8(0)..<UInt8(12))
        let codec = SSHPacketCodec(padding: { count in [UInt8](repeating: 0, count: count) })
        try codec.installSendCipher(suite: .aes128GCM, key: key128, iv: iv)
        let stream = MemoryByteStream()
        try codec.writePacket(payload, to: stream)
        try codec.writePacket(payload, to: stream)
        let packet1 =
            "0000001c8304c2a20a74d72324a00dee36a37008b3261ae653edfdf6e621f12d5b74dbeb81e7ac4486a929f653a86d60"
        let packet2 =
            "0000001c1a7a2e6bc9e2cd3508e9df82da2d7d6d9104b54080635f5a317f732821c82b278d4dba64d2465870a5b15db4"
        XCTAssertEqual(hex(stream.written), packet1 + packet2)

        let readerCodec = SSHPacketCodec()
        try readerCodec.installReceiveCipher(suite: .aes128GCM, key: key128, iv: iv)
        let input = MemoryByteStream(readBytes: stream.written)
        XCTAssertEqual(try readerCodec.readPacket(from: input), payload)
        XCTAssertEqual(try readerCodec.readPacket(from: input), payload)
        XCTAssertEqual(readerCodec.receiveSequence, 2)

        // AES-256-GCM pinned vector.
        let key256 = Array(UInt8(0)..<UInt8(32))
        let iv256 = Array(UInt8(12)..<UInt8(24))
        let codec256 = SSHPacketCodec(
            padding: { count in [UInt8](repeating: 0, count: count) })
        try codec256.installSendCipher(suite: .aes256GCM, key: key256, iv: iv256)
        let stream256 = MemoryByteStream()
        try codec256.writePacket(payload, to: stream256)
        XCTAssertEqual(
            hex(stream256.written),
            "0000001c88960cb41319dc24585824b1918b26e75503edeef67d3baa9ba2fae0232b09fba2b39eef4083010373f77381"
        )
    }

    func testAEADTamperAndMalformedPacketsFailTyped() throws {
        let payload = Array("hello world".utf8)
        let codec = SSHPacketCodec(padding: { count in [UInt8](repeating: 0, count: count) })
        try codec.installSendCipher(
            suite: .aes128GCM, key: Array(UInt8(0)..<UInt8(16)), iv: Array(UInt8(0)..<UInt8(12)))
        let stream = MemoryByteStream()
        try codec.writePacket(payload, to: stream)
        var tampered = stream.written
        tampered[tampered.count - 1] ^= 0x01
        let readerCodec = SSHPacketCodec()
        try readerCodec.installReceiveCipher(
            suite: .aes128GCM, key: Array(UInt8(0)..<UInt8(16)), iv: Array(UInt8(0)..<UInt8(12)))
        XCTAssertThrowsError(
            try readerCodec.readPacket(from: MemoryByteStream(readBytes: tampered))
        ) { error in
            guard case SSHError.cryptoError = error else {
                return XCTFail("expected cryptoError, got \(error)")
            }
        }

        let plainCodec = SSHPacketCodec()
        // Zero packet length.
        XCTAssertThrowsError(
            try plainCodec.readPacket(
                from: MemoryByteStream(readBytes: [0, 0, 0, 0]))
        ) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
        // Oversize packet length.
        XCTAssertThrowsError(
            try plainCodec.readPacket(
                from: MemoryByteStream(readBytes: [0xFF, 0xFF, 0xFF, 0xFF]))
        ) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
        // Padding shorter than 4 (body 12, total 16, aligned).
        let shortPadBody = [UInt8(3)] + [UInt8](repeating: 0, count: 11)
        XCTAssertThrowsError(
            try plainCodec.readPacket(
                from: MemoryByteStream(
                    readBytes: uint32Bytes(UInt32(shortPadBody.count)) + shortPadBody))
        ) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
        // Misaligned packet (length 5, total 9).
        XCTAssertThrowsError(
            try plainCodec.readPacket(
                from: MemoryByteStream(readBytes: uint32Bytes(5) + [UInt8](repeating: 0, count: 5)))
        )
        // Shorter than 16 bytes total (length 4, total 8).
        XCTAssertThrowsError(
            try plainCodec.readPacket(
                from: MemoryByteStream(readBytes: uint32Bytes(4) + [UInt8](repeating: 0, count: 4)))
        )
    }

    private func uint32Bytes(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ]
    }

    func testPacketCodecPropertyRoundtrip() throws {
        let harness = PropertyHarness(seed: 0x5041_434B, runs: 48)
        try harness.check({ rng in
            let length = rng.nextInt(upperBound: 512)
            let payload = (0..<length).map { _ in UInt8(rng.next() & 0xFF) }
            let suiteChoice = rng.nextInt(upperBound: 3)
            let key = (0..<32).map { _ in UInt8(rng.next() & 0xFF) }
            let iv = (0..<12).map { _ in UInt8(rng.next() & 0xFF) }
            return (payload, suiteChoice, key, iv)
        }) { value in
            let (payload, suiteChoice, key, iv) = value
            let writer = SSHPacketCodec(padding: { count in [UInt8](repeating: 0, count: count) })
            let reader = SSHPacketCodec()
            switch suiteChoice {
            case 0:
                break
            case 1:
                try writer.installSendCipher(suite: .aes128GCM, key: Array(key[0..<16]), iv: iv)
                try reader.installReceiveCipher(suite: .aes128GCM, key: Array(key[0..<16]), iv: iv)
            default:
                try writer.installSendCipher(suite: .aes256GCM, key: key, iv: iv)
                try reader.installReceiveCipher(suite: .aes256GCM, key: key, iv: iv)
            }
            let stream = MemoryByteStream()
            try writer.writePacket(payload, to: stream)
            let input = MemoryByteStream(readBytes: stream.written)
            XCTAssertEqual(try reader.readPacket(from: input), payload)
        }
    }
}

private struct RejectUnknownHostVerifier: HostKeyVerifier {
    func verify(host: String, port: UInt16, key: SSHHostKey) throws -> Bool {
        false
    }
}
