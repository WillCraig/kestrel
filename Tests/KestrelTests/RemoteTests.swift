import XCTest

@testable import Kestrel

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

@MainActor
final class RemoteTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var fakeTokens: InMemoryTokenStore!
    private var store: RemoteHostStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.willcraig.kestrel.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        fakeTokens = InMemoryTokenStore()
        store = RemoteHostStore(defaults: defaults, tokenStore: fakeTokens)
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
        XCTAssertFalse(
            RemoteHostValidation.errors(host: "", port: 22, username: "will", roots: []).isEmpty)
        XCTAssertFalse(
            RemoteHostValidation.errors(host: "a b", port: 22, username: "will", roots: []).isEmpty)
        XCTAssertFalse(
            RemoteHostValidation.errors(host: "mac.local", port: 0, username: "will", roots: [])
                .isEmpty)
        XCTAssertFalse(
            RemoteHostValidation.errors(
                host: "mac.local", port: 65_536, username: "will", roots: []
            ).isEmpty)
        XCTAssertFalse(
            RemoteHostValidation.errors(
                host: "mac.local", port: 22, username: "will@other", roots: []
            ).isEmpty)
        XCTAssertFalse(
            RemoteHostValidation.errors(
                host: "mac.local", port: 22, username: "will", roots: ["relative/path"]
            ).isEmpty)
    }

    func testParseRootsTrimsAndDedupes() {
        let roots = RemoteHostValidation.parseRoots(" /a/b , /a/b\n~/code,, /c ")
        XCTAssertEqual(roots, ["/a/b", "~/code", "/c"])
        XCTAssertEqual(RemoteHostValidation.rootsText(roots), "/a/b\n~/code\n/c")
    }

    func testHostTargetFormatting() {
        let standard = RemoteHost(name: "", host: "mac.local", username: "will")
        XCTAssertEqual(standard.hostTarget, "will@mac.local")
        XCTAssertEqual(standard.displayName, "will@mac.local")
        let customPort = RemoteHost(name: "AoC Mac", host: "10.0.0.2", port: 2222, username: "will")
        XCTAssertEqual(customPort.hostTarget, "will@10.0.0.2:2222")
        XCTAssertEqual(customPort.displayName, "AoC Mac")
    }

    // MARK: - Store behaviour

    func testHostsPersistAcrossStoreInstances() throws {
        let host = RemoteHost(
            name: "AoC Mac", host: "macbook.local", username: "will",
            roots: ["/Users/will/advent-of-code-2026"], daemonPort: 7899)
        try store.saveHost(host)

        let reloaded = RemoteHostStore(defaults: defaults, tokenStore: fakeTokens)
        XCTAssertEqual(reloaded.hosts, [host])
    }

    func testSaveHostValidationFailureThrows() {
        let bad = RemoteHost(name: "", host: "", username: "")
        XCTAssertThrowsError(try store.saveHost(bad)) { error in
            guard case RemoteStoreError.validation = error else {
                return XCTFail("expected validation error, got \(error)")
            }
        }
        XCTAssertTrue(store.hosts.isEmpty)
    }

    // MARK: - Daemon tokens

    private func makeHost() throws -> RemoteHost {
        let host = RemoteHost(name: "AoC", host: "mac.local", username: "will")
        try store.saveHost(host)
        return host
    }

    func testDaemonTokenRoundTripsNormalizedThroughStore() throws {
        let host = try makeHost()
        XCTAssertNil(store.daemonToken(for: host))
        XCTAssertFalse(store.hasDaemonToken(for: host))

        // Paste artefacts (surrounding whitespace/newline) are trimmed.
        try store.setDaemonToken("  test-token-0123456789\n", for: host)
        XCTAssertEqual(store.daemonToken(for: host), "test-token-0123456789")
        XCTAssertTrue(store.hasDaemonToken(for: host))
        XCTAssertEqual(fakeTokens.storage[host.id], "test-token-0123456789")
    }

    func testDaemonTokenRejectsShortValuesAndClearsOnEmpty() throws {
        let host = try makeHost()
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
        let host = try makeHost()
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
        let host = try makeHost()
        try store.setDaemonToken("test-token-0123456789", for: host)
        store.deleteHost(id: host.id)
        XCTAssertNil(fakeTokens.storage[host.id])
        XCTAssertNil(store.daemonToken(for: host))
    }

    func testDaemonTokenNeverEntersPersistedHostJSON() throws {
        let host = try makeHost()
        let secret = "test-token-0123456789"
        try store.setDaemonToken(secret, for: host)
        let persisted = defaults.data(forKey: "kestrel.remote.hosts.v1")
        let json = persisted.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertFalse(json.isEmpty, "hosts JSON should have been persisted")
        XCTAssertFalse(
            json.contains(secret), "daemon token leaked into persisted host settings: \(json)")
    }
}
