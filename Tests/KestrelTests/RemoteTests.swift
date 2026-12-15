import XCTest
@testable import Kestrel

/// In-memory `SSHKeyStoring` double: same contract as the Keychain store,
/// no hardware keychain involved.
final class InMemorySSHKeyStore: SSHKeyStoring {
    private(set) var storage: [UUID: String] = [:]

    func savePrivateKey(_ pem: String, id: UUID) throws {
        storage[id] = pem
    }

    func loadPrivateKey(id: UUID) throws -> String? {
        storage[id]
    }

    func deletePrivateKey(id: UUID) throws {
        storage.removeValue(forKey: id)
    }
}

/// In-memory `RemoteTokenStoring` double: same contract as the
/// Keychain token store, no hardware keychain involved.
final class InMemoryTokenStore: RemoteTokenStoring {
    private let lock = NSLock()
    private var storageByID: [UUID: String] = [:]

    var storage: [UUID: String] {
        lock.lock()
        defer { lock.unlock() }
        return storageByID
    }

    func saveToken(_ token: String, id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storageByID[id] = token
    }

    func loadToken(id: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storageByID[id]
    }

    func deleteToken(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        storageByID.removeValue(forKey: id)
    }
}

/// Throwaway test keys (generated for the kestrel-core test suite only).
/// The encrypted key's passphrase is "test-pass".
private enum Fixtures {
    static let plainEd25519 = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        QyNTUxOQAAACA+E5TV02Nj5ZT12XZSA1itu63mCTcNAV2M+bqvnyYUVAAAAJCjM3V1ozN1
        dQAAAAtzc2gtZWQyNTUxOQAAACA+E5TV02Nj5ZT12XZSA1itu63mCTcNAV2M+bqvnyYUVA
        AAAEAutwvu/3+aJhhnEIbu9wMwTDF+V3m8hdgqzdyUen76zD4TlNXTY2PllPXZdlIDWK27
        reYJNw0BXYz5uq+fJhRUAAAADXVidW50dUBjdXJzb3I=
        -----END OPENSSH PRIVATE KEY-----
        """

    static let encryptedEd25519 = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAg8BZ9j+
        pjtjqw3hlNFE++AAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIPJB4YsgtEi0l780
        3OBUqrREkNqfA+Xvr9KwbKIQwb8XAAAAkFlS9+uha716ic2gpT/7rpRB4zeAS5NZMRSlG9
        uYZkGBKRPFIiqs+Wgxs94Nj/KgrYpp00CdlPzripaa6ew/tZnR1w3XIKsS9W21TvnXEHep
        YEtoyhk/nnrJLve02PbR1TC1K1KVjho4kbREsSdee8XH4vhnxUScb7TE51IdtubvsVTxx6
        bn7QW8vJ0IY9kLCA==
        -----END OPENSSH PRIVATE KEY-----
        """
}

@MainActor
final class RemoteTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var fakeKeys: InMemorySSHKeyStore!
    private var fakeTokens: InMemoryTokenStore!
    private var store: RemoteHostStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.willcraig.kestrel.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        fakeKeys = InMemorySSHKeyStore()
        fakeTokens = InMemoryTokenStore()
        store = RemoteHostStore(defaults: defaults, keyStore: fakeKeys, tokenStore: fakeTokens)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Host validation

    func testValidHostHasNoErrors() {
        let errors = RemoteHostValidation.errors(
            host: "macbook.local", port: 22, username: "will",
            roots: ["/Users/will/projects", "~/advent-of-code-2026"])
        XCTAssertTrue(errors.isEmpty, "\(errors)")
    }

    func testValidationRejectsBadFields() {
        XCTAssertFalse(RemoteHostValidation.errors(host: "", port: 22, username: "will", roots: []).isEmpty)
        XCTAssertFalse(RemoteHostValidation.errors(host: "a b", port: 22, username: "will", roots: []).isEmpty)
        XCTAssertFalse(RemoteHostValidation.errors(host: "mac.local", port: 0, username: "will", roots: []).isEmpty)
        XCTAssertFalse(RemoteHostValidation.errors(host: "mac.local", port: 65_536, username: "will", roots: []).isEmpty)
        XCTAssertFalse(RemoteHostValidation.errors(host: "mac.local", port: 22, username: "will@other", roots: []).isEmpty)
        XCTAssertFalse(RemoteHostValidation.errors(host: "mac.local", port: 22, username: "will", roots: ["relative/path"]).isEmpty)
    }

    func testParseRootsTrimsAndDedupes() {
        let roots = RemoteHostValidation.parseRoots(" /a/b , /a/b\n~/code,, /c ")
        XCTAssertEqual(roots, ["/a/b", "~/code", "/c"])
        XCTAssertEqual(RemoteHostValidation.rootsText(roots), "/a/b\n~/code\n/c")
    }

    func testSSHtargetFormatting() {
        let standard = RemoteHost(name: "", host: "mac.local", username: "will")
        XCTAssertEqual(standard.sshTarget, "will@mac.local")
        XCTAssertEqual(standard.displayName, "will@mac.local")
        let customPort = RemoteHost(name: "AoC Mac", host: "10.0.0.2", port: 2222, username: "will")
        XCTAssertEqual(customPort.sshTarget, "will@10.0.0.2:2222")
        XCTAssertEqual(customPort.displayName, "AoC Mac")
    }

    // MARK: - Ed25519 generation / import

    func testGeneratedKeyRoundTripsThroughOpenSSH() throws {
        let identity = Ed25519OpenSSH.generate(comment: "test")
        XCTAssertTrue(identity.publicKeyLine.hasPrefix("ssh-ed25519 "))
        XCTAssertEqual(identity.fingerprint.count, 43)
        XCTAssertTrue(identity.privateKeyPEM.contains("BEGIN OPENSSH PRIVATE KEY"))

        let reparsed = try Ed25519OpenSSH.parse(privateKeyPEM: identity.privateKeyPEM)
        XCTAssertEqual(reparsed.fingerprint, identity.fingerprint)
        XCTAssertEqual(reparsed.publicKeyRaw, identity.publicKeyRaw)
    }

    func testTwoGeneratedKeysDiffer() {
        let a = Ed25519OpenSSH.generate(comment: "")
        let b = Ed25519OpenSSH.generate(comment: "")
        XCTAssertNotEqual(a.fingerprint, b.fingerprint)
        XCTAssertNotEqual(a.privateKeyPEM, b.privateKeyPEM)
    }

    func testImportsSSHKeygenStyleKey() throws {
        let identity = try Ed25519OpenSSH.parse(privateKeyPEM: Fixtures.plainEd25519)
        XCTAssertEqual(identity.fingerprint.count, 43)
        XCTAssertTrue(identity.publicKeyLine.hasPrefix("ssh-ed25519 "))
    }

    func testGarbageImportIsRejected() {
        XCTAssertThrowsError(try Ed25519OpenSSH.parse(privateKeyPEM: "not a key")) { error in
            XCTAssertTrue(error is Ed25519KeyError)
        }
    }

    func testEncryptedKeyExplainsItself() {
        XCTAssertThrowsError(try Ed25519OpenSSH.parse(privateKeyPEM: Fixtures.encryptedEd25519)) { error in
            guard case Ed25519KeyError.encryptedNotSupported = error else {
                return XCTFail("expected encryptedNotSupported, got \(error)")
            }
        }
    }

    // MARK: - Keychain

    func testKeychainRoundTrip() throws {
        let keychain = KeychainSSHKeyStore(service: "com.willcraig.kestrel.tests.\(UUID().uuidString)")
        let id = UUID()
        let pem = Ed25519OpenSSH.generate(comment: "").privateKeyPEM
        do {
            try keychain.savePrivateKey(pem, id: id)
            XCTAssertEqual(try keychain.loadPrivateKey(id: id), pem)
            try keychain.deletePrivateKey(id: id)
            XCTAssertNil(try keychain.loadPrivateKey(id: id))
        } catch let error as SSHKeyStoreError {
            // Unsigned simulator builds have no keychain entitlement and
            // fail with errSecMissingEntitlement (-34018); signed installs
            // exercise the real round-trip above. Logic coverage comes
            // from the in-memory store tests.
            if case .keychain(let status) = error, status == -34018 {
                throw XCTSkip("Keychain unavailable without signing entitlements (errSecMissingEntitlement)")
            }
            throw error
        }
    }

    // MARK: - Store behaviour

    func testGenerateKeyStoresPrivateKeyOnlyInKeyStore() throws {
        let metadata = try store.generateKey(label: "AoC Mac")
        XCTAssertEqual(metadata.label, "AoC Mac")
        XCTAssertEqual(metadata.kind, "ed25519")
        XCTAssertTrue(metadata.publicKey.hasPrefix("ssh-ed25519 "))

        let pem = try store.loadPrivateKeyPEM(id: metadata.id)
        XCTAssertNotNil(pem)
        XCTAssertTrue(pem?.contains("BEGIN OPENSSH PRIVATE KEY") == true)

        // Nothing secret may reach UserDefaults (privacy invariant).
        for (key, value) in defaults.dictionaryRepresentation() {
            guard let data = value as? Data, let text = String(data: data, encoding: .utf8) else { continue }
            XCTAssertFalse(text.contains("PRIVATE KEY"), "private key leaked into defaults under \(key)")
        }
    }

    func testImportKeyStoresMetadataAndPrivateKey() throws {
        let metadata = try store.importKey(privateKeyPEM: Fixtures.plainEd25519)
        XCTAssertEqual(store.keys.count, 1)
        XCTAssertEqual(store.publicKeyLine(id: metadata.id)?.hasPrefix("ssh-ed25519 "), true)
        XCTAssertNotNil(try store.loadPrivateKeyPEM(id: metadata.id))
    }

    func testHostsPersistAcrossStoreInstances() throws {
        let key = try store.generateKey(label: "persist-test")
        let host = RemoteHost(
            name: "AoC Mac", host: "macbook.local", username: "will",
            roots: ["/Users/will/advent-of-code-2026"], keyID: key.id)
        try store.saveHost(host)

        let reloaded = RemoteHostStore(defaults: defaults, keyStore: fakeKeys)
        XCTAssertEqual(reloaded.hosts, [host])
        XCTAssertEqual(reloaded.keys.map(\.id), [key.id])
    }

    func testSaveHostValidationFailureThrows() throws {
        let key = try store.generateKey()
        let bad = RemoteHost(name: "", host: "", username: "", keyID: key.id)
        XCTAssertThrowsError(try store.saveHost(bad)) { error in
            guard case RemoteStoreError.validation = error else {
                return XCTFail("expected validation error, got \(error)")
            }
        }
        XCTAssertTrue(store.hosts.isEmpty)
    }

    func testKeyInUseCannotBeDeleted() throws {
        let key = try store.generateKey(label: "shared")
        let host = RemoteHost(name: "AoC", host: "mac.local", username: "will", keyID: key.id)
        try store.saveHost(host)

        XCTAssertThrowsError(try store.deleteKey(id: key.id)) { error in
            guard case RemoteStoreError.keyInUse = error else {
                return XCTFail("expected keyInUse, got \(error)")
            }
        }
        store.deleteHost(id: host.id)
        try store.deleteKey(id: key.id)
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertNil(fakeKeys.storage[key.id])
    }

    func testPlaceholderTesterValidatesWithoutFakingConnection() async throws {
        let key = try store.generateKey()
        let host = RemoteHost(
            name: "AoC", host: "macbook.local", port: 22, username: "will", keyID: key.id)
        let tester = PlaceholderRemoteConnectionTester()

        let valid = await tester.test(host: host, key: key)
        guard case .validPendingWire(let detail) = valid else {
            return XCTFail("expected validPendingWire, got \(valid)")
        }
        XCTAssertTrue(detail.contains("ssh will@macbook.local"), detail)

        let broken = RemoteHost(name: "", host: "", username: "", keyID: nil)
        let invalid = await tester.test(host: broken, key: nil)
        guard case .invalid = invalid else {
            return XCTFail("expected invalid, got \(invalid)")
        }
        XCTAssertFalse(invalid.isValid)
    }

    // MARK: - Daemon tokens

    private func makeHostWithKey() throws -> RemoteHost {
        let key = try store.generateKey()
        let host = RemoteHost(name: "AoC", host: "mac.local", username: "will", keyID: key.id)
        try store.saveHost(host)
        return host
    }

    func testDaemonTokenRoundTripsNormalizedThroughStore() throws {
        let host = try makeHostWithKey()
        XCTAssertNil(store.daemonToken(for: host))
        XCTAssertFalse(store.hasDaemonToken(for: host))

        // Paste artefacts (surrounding whitespace/newline) are trimmed.
        try store.setDaemonToken("  test-token-0123456789\n", for: host)
        XCTAssertEqual(store.daemonToken(for: host), "test-token-0123456789")
        XCTAssertTrue(store.hasDaemonToken(for: host))
        XCTAssertEqual(fakeTokens.storage[host.id], "test-token-0123456789")
    }

    func testDaemonTokenRejectsShortValuesAndClearsOnEmpty() throws {
        let host = try makeHostWithKey()
        XCTAssertThrowsError(try store.setDaemonToken("too-short", for: host)) { error in
            guard case RemoteStoreError.validation(let messages) = error else {
                return XCTFail("expected validation error, got \(error)")
            }
            XCTAssertTrue(messages.first?.contains("at least 16") ?? false, "\(messages)")
        }
        XCTAssertNil(store.daemonToken(for: host))

        try store.setDaemonToken("test-token-0123456789", for: host)
        XCTAssertTrue(store.hasDaemonToken(for: host))
        // Clearing the form field (empty) removes the stored token.
        try store.setDaemonToken("", for: host)
        XCTAssertNil(store.daemonToken(for: host))
        XCTAssertNil(fakeTokens.storage[host.id])
    }

    func testGenerateDaemonTokenStoresFreshLongToken() throws {
        let host = try makeHostWithKey()
        let generated = try store.generateDaemonToken(for: host)
        // 32 random bytes, base64: exactly 44 chars, meets the floor.
        XCTAssertEqual(generated.count, 44)
        XCTAssertTrue(RemoteDaemonToken.isAcceptable(generated))
        XCTAssertEqual(store.daemonToken(for: host), generated)

        let regenerated = try store.generateDaemonToken(for: host)
        XCTAssertNotEqual(regenerated, generated)
        XCTAssertEqual(store.daemonToken(for: host), regenerated)
    }

    func testDeleteHostRemovesDaemonToken() throws {
        let host = try makeHostWithKey()
        try store.setDaemonToken("test-token-0123456789", for: host)
        store.deleteHost(id: host.id)
        XCTAssertNil(fakeTokens.storage[host.id])
        XCTAssertNil(store.daemonToken(for: host))
    }

    func testDaemonTokenNeverEntersPersistedHostJSON() throws {
        let host = try makeHostWithKey()
        let secret = "test-token-0123456789"
        try store.setDaemonToken(secret, for: host)
        let persisted = defaults.data(forKey: "kestrel.remote.hosts.v1")
        let json = persisted.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(json.isEmpty, "hosts JSON should have been persisted")
        XCTAssertFalse(json.contains(secret), "daemon token leaked into persisted host settings: \(json)")
    }
}
