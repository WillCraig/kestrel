import XCTest
import CryptoKit
import KestrelTestSupport
@testable import KestrelSSH

private final class TempKnownHostsDir {
    let path: String
    let knownHosts: String

    init() {
        path = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-ssh-kh-\(UUID().uuidString)").path
        knownHosts = path + "/known_hosts"
        try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

final class KnownHostsTests: XCTestCase {
    private func freshKey() throws -> SSHHostKey {
        try SSHHostKey(blob: Identity.generateEd25519().publicKeyBlob)
    }

    // core/crates/remote/src/client/known_hosts.rs::strict_rejects_unknown_host
    func testStrictRejectsUnknownHost() throws {
        let tmp = TempKnownHostsDir()
        let verifier = KnownHostsVerifier.strict(path: tmp.knownHosts)
        XCTAssertFalse(try verifier.verify(host: "host.local", port: 22, key: try freshKey()))
    }

    // core/crates/remote/src/client/known_hosts.rs::accept_new_learns_then_matches
    func testAcceptNewLearnsThenMatches() throws {
        let tmp = TempKnownHostsDir()
        let key = try freshKey()
        let verifier = KnownHostsVerifier.withCallback(
            path: tmp.knownHosts, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 22, key: key))
        let strict = KnownHostsVerifier.strict(path: tmp.knownHosts)
        XCTAssertTrue(try strict.verify(host: "host.local", port: 22, key: key))
        let contents = try String(contentsOfFile: tmp.knownHosts, encoding: .utf8)
        XCTAssertTrue(contents.contains("host.local"), contents)
        XCTAssertTrue(contents.contains("ssh-ed25519"), contents)
    }

    // core/crates/remote/src/client/known_hosts.rs::reject_callback_leaves_file_untouched
    func testRejectCallbackLeavesFileUntouched() throws {
        let tmp = TempKnownHostsDir()
        let verifier = KnownHostsVerifier.withCallback(
            path: tmp.knownHosts, callback: RejectUnknownHost())
        XCTAssertFalse(try verifier.verify(host: "host.local", port: 22, key: try freshKey()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.knownHosts))
    }

    // core/crates/remote/src/client/known_hosts.rs::callback_receives_host_port_and_fingerprint
    func testCallbackReceivesHostPortAndFingerprint() throws {
        let tmp = TempKnownHostsDir()
        final class Seen: @unchecked Sendable {
            var entries: [(String, UInt16, String)] = []
        }
        let seen = Seen()
        let callback = FnHostKeyCallback { host, port, fingerprint in
            seen.entries.append((host, port, fingerprint))
            return true
        }
        let verifier = KnownHostsVerifier.withCallback(
            path: tmp.knownHosts, callback: callback)
        let key = try freshKey()
        XCTAssertTrue(try verifier.verify(host: "builder.lan", port: 2222, key: key))
        XCTAssertEqual(seen.entries.count, 1)
        XCTAssertEqual(seen.entries[0].0, "builder.lan")
        XCTAssertEqual(seen.entries[0].1, 2222)
        XCTAssertEqual(seen.entries[0].2, key.fingerprint)
    }

    // core/crates/remote/src/client/known_hosts.rs::changed_key_is_hard_error
    func testChangedKeyIsHardError() throws {
        let tmp = TempKnownHostsDir()
        let first = try freshKey()
        let verifier = KnownHostsVerifier.withCallback(
            path: tmp.knownHosts, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 22, key: first))
        let impostor = try freshKey()
        XCTAssertThrowsError(
            try verifier.verify(host: "host.local", port: 22, key: impostor)
        ) { error in
            guard case SSHError.hostKeyChanged(let fingerprint, let line) = error else {
                return XCTFail("expected HostKeyChanged, got \(error)")
            }
            XCTAssertEqual(fingerprint, impostor.fingerprint)
            XCTAssertGreaterThanOrEqual(line, 1)
        }
    }

    // core/crates/remote/src/client/known_hosts.rs::non_default_port_uses_bracket_form
    func testNonDefaultPortUsesBracketForm() throws {
        let tmp = TempKnownHostsDir()
        let key = try freshKey()
        let verifier = KnownHostsVerifier.withCallback(
            path: tmp.knownHosts, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 2222, key: key))
        let contents = try String(contentsOfFile: tmp.knownHosts, encoding: .utf8)
        XCTAssertTrue(contents.hasPrefix("[host.local]:2222 "), contents)
        let strict = KnownHostsVerifier.strict(path: tmp.knownHosts)
        XCTAssertFalse(try strict.verify(host: "host.local", port: 22, key: key))
        XCTAssertTrue(try strict.verify(host: "host.local", port: 2222, key: key))
    }

    // core/crates/remote/src/client/known_hosts.rs::fixed_verifier_pins_fingerprint
    func testFixedVerifierPinsFingerprint() throws {
        let key = try freshKey()
        let verifier = FixedHostKeyVerifier("SHA256:\(key.fingerprint)=")
        XCTAssertTrue(try verifier.verify(host: "anything", port: 22, key: key))
        XCTAssertFalse(try verifier.verify(host: "anything", port: 22, key: try freshKey()))
        XCTAssertEqual(verifier.fingerprint, key.fingerprint)
    }

    // core/crates/remote/src/client/known_hosts.rs::default_path_ends_with_ssh_known_hosts
    func testDefaultPathEndsWithSSHKnownHosts() throws {
        let path = try KnownHostsVerifier.defaultPath(env: ["HOME": "/Users/tester"])
        XCTAssertEqual(path, "/Users/tester/.ssh/known_hosts")
        let fallback = try KnownHostsVerifier.defaultPath(
            env: ["USERPROFILE": "/Users/win"])
        XCTAssertTrue(fallback.hasSuffix(".ssh/known_hosts"))
        XCTAssertThrowsError(try KnownHostsVerifier.defaultPath(env: [:]))
    }

    func testNoLearnVerifierNeverWritesFile() throws {
        let tmp = TempKnownHostsDir()
        let key = try freshKey()
        let verifier = KnownHostsVerifier.withCallbackNoLearn(
            path: tmp.knownHosts, callback: AcceptNewHost())
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 22, key: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.knownHosts))
        // Every connect re-prompts because nothing was persisted.
        XCTAssertTrue(try verifier.verify(host: "host.local", port: 22, key: key))
    }

    func testPromptTimeoutRejectsFailClosedAndDoesNotLearn() throws {
        let tmp = TempKnownHostsDir()
        let slowCallback = FnHostKeyCallback { _, _, _ in
            Thread.sleep(forTimeInterval: 0.25)
            return true
        }
        let verifier = KnownHostsVerifier(
            path: tmp.knownHosts,
            callback: slowCallback,
            learnOnTrust: true,
            promptTimeout: .milliseconds(50)
        )
        let started = Date()
        let accepted = try verifier.verify(host: "host.local", port: 22, key: try freshKey())
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertFalse(accepted)
        XCTAssertLessThan(elapsed, 1.0)
        XCTAssertGreaterThanOrEqual(elapsed, 0.03)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.knownHosts))
    }

    func testHashedHostFixtureMatches() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/known_hosts_hashed")
        let contents = try String(contentsOf: fixture, encoding: .utf8)
        let file = KnownHostsFile(contents: contents)
        XCTAssertEqual(file.entries.count, 1)
        let key = file.entries[0].key
        XCTAssertEqual(file.entries[0].hosts.first?.hasPrefix("|1|"), true)
        XCTAssertEqual(
            try file.check(host: "hashed.example", port: 2222, key: key), .match)
        XCTAssertEqual(
            try file.check(host: "hashed.example", port: 22, key: key), .unknown)
        XCTAssertEqual(
            try file.check(host: "other.example", port: 2222, key: key), .unknown)
        // A different key for the hashed host is a changed key.
        let other = try freshKey()
        guard case .changed(let line) = try file.check(
            host: "hashed.example", port: 2222, key: other)
        else {
            return XCTFail("expected changed for different key")
        }
        XCTAssertEqual(line, 1)
    }

    func testWildcardsNegationCommentsAndRevokedMarkers() throws {
        let key = try freshKey()
        let blob = sshBase64(key.canonicalBlob)
        let secondBlob = sshBase64(try freshKey().canonicalBlob)
        let contents = """
            # comment line

            *.example.com,!bad.example.com ssh-ed25519 \(blob) wildcard
            @cert-authority ca.trusted.net ssh-ed25519 \(blob) ca
            good.example.com,*.wild.test ssh-ed25519 \(blob) wildcard2
            malformed.example.com ssh-rsa \(blob) mismatched-alg-is-skipped
            """
        let parsed = KnownHostsFile(contents: contents)
        XCTAssertEqual(parsed.entries.count, 3)
        XCTAssertEqual(parsed.entries[0].lineNumber, 3)
        XCTAssertEqual(parsed.entries[1].marker, "@cert-authority")
        // cert-authority entries do not directly pin host keys.
        XCTAssertEqual(
            try parsed.check(host: "ca.trusted.net", port: 22, key: key), .unknown)
        XCTAssertEqual(
            try parsed.check(host: "build.example.com", port: 22, key: key), .match)
        XCTAssertEqual(
            try parsed.check(host: "bad.example.com", port: 22, key: key), .unknown)
        XCTAssertEqual(
            try parsed.check(host: "host.wild.test", port: 22, key: key), .match)

        // @revoked: the matching key is a hard failure, even if another key
        // is learned for the same host.
        let revoked = """
            @revoked host.local ssh-ed25519 \(blob)
            host.local ssh-ed25519 \(secondBlob)
            """
        let revokedFile = KnownHostsFile(contents: revoked)
        guard case .changed(let line) = try revokedFile.check(
            host: "host.local", port: 22, key: key)
        else {
            return XCTFail("expected revoked key to be rejected")
        }
        XCTAssertEqual(line, 1)
    }

    func testRSAKnownHostsCanonicalization() throws {
        let identity = Identity.generateEd25519()
        let key = try SSHHostKey(blob: identity.publicKeyBlob)
        // Canonicalization of a rsa-sha2-* key blob maps to ssh-rsa. Use the
        // fixture RSA public key from known_hosts.pub.
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/id_rsa.pub")
        let line = try String(contentsOf: fixture, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = line.split(separator: " ").map(String.init)
        XCTAssertEqual(tokens[0], "ssh-rsa")
        let rsaKey = try SSHHostKey(knownHostsAlgorithm: tokens[0], base64Blob: tokens[1])
        guard case .rsa(let exponent, let modulus) = rsaKey.data else {
            return XCTFail("expected RSA key data")
        }
        XCTAssertFalse(exponent.isEmpty)
        XCTAssertFalse(modulus.isEmpty)
        XCTAssertEqual(rsaKey.canonicalAlgorithm, "ssh-rsa")
        XCTAssertEqual(rsaKey.fingerprint, "+ZQSUFAJftil77VSc6w+m+URYoNnmsjgrPHfECqrrGg")
        let learned = KnownHostsFile.learnLine(host: "host", port: 22, key: rsaKey)
        XCTAssertTrue(learned.hasPrefix("host ssh-rsa "), learned)
        // Ed25519 key still works as before.
        XCTAssertEqual(key.fingerprint.count, 43)
    }

    func testKnownHostsPropertyParseNeverCrashes() {
        let harness = PropertyHarness(seed: 0x4B48_0001, runs: 128)
        harness.check({ rng in
            let length = rng.nextInt(upperBound: 256)
            return (0..<length).map { _ in UInt8(rng.next() & 0xFF) }
        }) { bytes in
            let text = String(decoding: bytes, as: UTF8.self)
            let file = KnownHostsFile(contents: text)
            _ = try? file.check(host: "host.local", port: 22, key: try! SSHHostKey(
                blob: Identity.generateEd25519().publicKeyBlob))
        }
    }

    func testGlobMatchProperty() {
        let harness = PropertyHarness(seed: 0x4B48_0002, runs: 128)
        harness.check({ rng in
            let patterns = ["*", "?", "**.local", "host.*", "a?c", "**", "foo*bar"]
            return patterns[rng.nextInt(upperBound: patterns.count)]
        }) { pattern in
            _ = KnownHostsFile.globMatch(pattern: pattern, text: "host.local")
        }
        XCTAssertTrue(KnownHostsFile.globMatch(pattern: "*.local", text: "host.local"))
        XCTAssertTrue(KnownHostsFile.globMatch(pattern: "HOST.LOCAL", text: "host.local"))
        XCTAssertTrue(KnownHostsFile.globMatch(pattern: "host?local", text: "host.local"))
        XCTAssertFalse(KnownHostsFile.globMatch(pattern: "host?", text: "host.local"))
    }
}
