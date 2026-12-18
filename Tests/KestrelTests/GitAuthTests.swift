import XCTest
import KestrelCore
@testable import Kestrel

// MARK: - Test doubles

/// In-memory `GitCredentialStoring` with the same contract as the
/// Keychain store (no hardware Keychain involved).
final class InMemoryGitCredentialStore: GitCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: GitCredential] = [:]

    func saveCredential(url: String, username: String, password: String) throws {
        let key = GitRemoteURL.normalizedKey(url)
        guard !key.isEmpty else { throw GitAuthError.invalidURL }
        guard !username.isEmpty else { throw GitAuthError.missingUsername }
        lock.lock()
        defer { lock.unlock() }
        storage[key] = GitCredential(username: username, password: password)
    }

    func loadCredential(url: String, username: String?) throws -> GitCredential? {
        let key = GitRemoteURL.normalizedKey(url)
        lock.lock()
        defer { lock.unlock() }
        guard var stored = storage[key] else { return nil }
        if stored.username.isEmpty, let username, !username.isEmpty {
            stored.username = username
        }
        return stored
    }

    func deleteCredential(url: String) throws {
        let key = GitRemoteURL.normalizedKey(url)
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }

    var storedKeys: [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(storage.keys)
    }
}

final class StubSSHKeyResolver: GitSSHKeyResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: Data] = [:]
    private(set) var requestedTargets: [String] = []

    func setKey(user: String, host: String, pem: String) {
        lock.lock()
        defer { lock.unlock() }
        keys["\(user)@\(host)"] = Data(pem.utf8)
    }

    func privateKeyPEM(user: String, host: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        requestedTargets.append("\(user)@\(host)")
        return keys["\(user)@\(host)"]
    }
}

final class StubHostKeyPrompter: GitHostKeyPrompting, @unchecked Sendable {
    private let lock = NSLock()
    var answer = false
    private(set) var questions: [(host: String, port: Int, fingerprint: String)] = []
    private(set) var cancelCount = 0

    func ask(host: String, port: Int, fingerprint: String, timeout: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        questions.append((host, port, fingerprint))
        return answer
    }

    func cancelPending() {
        lock.lock()
        defer { lock.unlock() }
        cancelCount += 1
    }
}

/// Prompter double that pins the endpoint with `pinnedFingerprint`
/// while the trust question is open (another request or window won
/// the race) and then answers Trust.
final class RacingHostKeyPrompter: GitHostKeyPrompting, @unchecked Sendable {
    private let knownHosts: RemoteKnownHostsStore
    private let pinnedFingerprint: String
    private(set) var questions = 0

    init(knownHosts: RemoteKnownHostsStore, pinnedFingerprint: String) {
        self.knownHosts = knownHosts
        self.pinnedFingerprint = pinnedFingerprint
    }

    func ask(host: String, port: Int, fingerprint: String, timeout: TimeInterval) -> Bool {
        questions += 1
        knownHosts.record(
            fingerprint: pinnedFingerprint, keyType: "ssh", host: host, port: port)
        return true
    }

    func cancelPending() {}
}

private final class LockedBool {
    private let lock = NSLock()
    private var storage: Bool?
    init(_ initial: Bool? = nil) { storage = initial }
    var value: Bool? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            storage = newValue
        }
    }
}

/// Unit tests for git remote auth backing (issue #118):
/// Keychain-backed HTTPS credentials, Keychain SSH identity
/// resolution, and fail-closed known-hosts verification with explicit
/// trust. Network transports are not exercised here — no real
/// credentials or servers are used.
final class GitAuthTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "GitAuthTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: - URL normalization

    func testRemoteURLNormalizationKeysCredentialsPerRepository() {
        XCTAssertEqual(
            GitRemoteURL.normalizedKey("https://Example.COM/Org/Repo.git/"),
            "https://example.com/Org/Repo.git")
        XCTAssertEqual(
            GitRemoteURL.normalizedKey("https://user:secret@example.com:443/repo.git"),
            "https://example.com/repo.git")
        XCTAssertEqual(
            GitRemoteURL.normalizedKey("https://example.com:8443/repo.git"),
            "https://example.com:8443/repo.git")
        XCTAssertNotEqual(
            GitRemoteURL.normalizedKey("https://example.com/a.git"),
            GitRemoteURL.normalizedKey("https://example.com/b.git"),
            "different repositories on one host are different credential keys")
        XCTAssertEqual(GitRemoteURL.normalizedKey("  "), "")
    }

    // MARK: - Credential store contract (in-memory double)

    func testCredentialStoreRoundTripAndDelete() throws {
        let store = InMemoryGitCredentialStore()
        XCTAssertNil(try store.loadCredential(url: "https://example.com/repo.git", username: nil))
        try store.saveCredential(url: "https://example.com/repo.git", username: "will", password: "token-1")
        let loaded = try XCTUnwrap(try store.loadCredential(url: "https://EXAMPLE.com/repo.git/", username: nil))
        XCTAssertEqual(loaded.username, "will")
        XCTAssertEqual(loaded.password, "token-1")
        try store.saveCredential(url: "https://example.com/repo.git", username: "will", password: "token-2")
        XCTAssertEqual(
            try store.loadCredential(url: "https://example.com/repo.git", username: nil)?.password,
            "token-2")
        try store.deleteCredential(url: "https://example.com/repo.git")
        XCTAssertNil(try store.loadCredential(url: "https://example.com/repo.git", username: nil))
        XCTAssertThrowsError(try store.saveCredential(url: "", username: "will", password: "x")) { error in
            XCTAssertEqual(error as? GitAuthError, .invalidURL)
        }
        XCTAssertThrowsError(try store.saveCredential(url: "https://example.com/repo.git", username: "", password: "x")) { error in
            XCTAssertEqual(error as? GitAuthError, .missingUsername)
        }
    }

    /// Real Keychain round-trip. On a simulator without Keychain
    /// entitlements (`errSecMissingEntitlement`) this skips rather
    /// than pretending the store worked; a signed device build is
    /// the manual gate for Keychain persistence.
    func testKeychainCredentialStoreRoundTrip() throws {
        let service = "com.willcraig.kestrel.tests.git-credentials.\(UUID().uuidString)"
        let store = KeychainGitCredentialStore(service: service)
        let url = "https://EXAMPLE.com/\(UUID().uuidString)/repo.git"
        defer { try? store.deleteCredential(url: url) }
        do {
            try store.saveCredential(url: url, username: "will", password: "token-1")
        } catch GitAuthError.keychain(let status) where status == errSecMissingEntitlement {
            throw XCTSkip("simulator Keychain unavailable without entitlements (OSStatus \(status))")
        }
        let loaded = try XCTUnwrap(try store.loadCredential(url: url, username: nil))
        XCTAssertEqual(loaded.username, "will")
        XCTAssertEqual(loaded.password, "token-1")

        // Replace (update path) and normalize URL lookup.
        try store.saveCredential(url: url, username: "will", password: "token-2")
        XCTAssertEqual(
            try store.loadCredential(url: url.replacingOccurrences(of: "EXAMPLE.com", with: "example.com") + "/", username: nil)?.password,
            "token-2")
        try store.deleteCredential(url: url)
        XCTAssertNil(try store.loadCredential(url: url, username: nil))
    }

    // MARK: - C callback bridges

    private func makeBox(
        credentials: GitCredentialStoring = InMemoryGitCredentialStore(),
        sshKeys: GitSSHKeyResolving = StubSSHKeyResolver(),
        hostKeys: GitHostKeyDeciding? = nil,
        prompter: StubHostKeyPrompter = StubHostKeyPrompter()
    ) -> (GitAuthBox, RemoteKnownHostsStore) {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.git.knownHosts")
        let gate = hostKeys ?? GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)
        let context = GitAuthContext(credentials: credentials, sshKeys: sshKeys, hostKeys: gate)
        return (GitAuthBox(context: context), knownHosts)
    }

    func testCredentialGetCallbackSuppliesStoredCredentialAsCoreStrings() throws {
        let store = InMemoryGitCredentialStore()
        try store.saveCredential(url: "https://example.com/repo.git", username: "will", password: "s3cret")
        let (box, _) = makeBox(credentials: store)
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        defer { withExtendedLifetime(box) {} }

        var usernameOut = KestrelString(ptr: nil, len: 0)
        var passwordOut = KestrelString(ptr: nil, len: 0)
        let supplied = "https://example.com/repo.git".withCString { url in
            gitCredentialGetCallback(pointer, url, nil, &usernameOut, &passwordOut)
        }
        XCTAssertEqual(supplied, 1)
        let username = CoreTaskRunner.takeString(&usernameOut)
        let password = CoreTaskRunner.takeString(&passwordOut)
        XCTAssertEqual(username, "will")
        XCTAssertEqual(password, "s3cret")
    }

    func testCredentialGetCallbackGivesUpWhenNothingStored() {
        let (box, _) = makeBox()
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        var usernameOut = KestrelString(ptr: nil, len: 0)
        var passwordOut = KestrelString(ptr: nil, len: 0)
        let supplied = "https://example.com/repo.git".withCString { url in
            gitCredentialGetCallback(pointer, url, nil, &usernameOut, &passwordOut)
        }
        XCTAssertEqual(supplied, 0)
        // Nothing was allocated; freeing zeroed/empty strings is a no-op.
        XCTAssertEqual(usernameOut.len, 0)
        XCTAssertEqual(passwordOut.len, 0)
    }

    func testCredentialGetCallbackUsesRequestedUsernameWhenStoredIsEmpty() throws {
        final class EmptyUsernameStore: GitCredentialStoring, @unchecked Sendable {
            func saveCredential(url: String, username: String, password: String) throws {}
            func loadCredential(url: String, username: String?) throws -> GitCredential? {
                GitCredential(username: "", password: "token")
            }
            func deleteCredential(url: String) throws {}
        }
        let (box, _) = makeBox(credentials: EmptyUsernameStore())
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        var usernameOut = KestrelString(ptr: nil, len: 0)
        var passwordOut = KestrelString(ptr: nil, len: 0)
        let supplied = "https://example.com/repo.git".withCString { url in
            "git".withCString { user in
                gitCredentialGetCallback(pointer, url, user, &usernameOut, &passwordOut)
            }
        }
        XCTAssertEqual(supplied, 1)
        XCTAssertEqual(CoreTaskRunner.takeString(&usernameOut), "git")
        XCTAssertEqual(CoreTaskRunner.takeString(&passwordOut), "token")
    }

    func testCredentialStoreCallbackPersistsAcceptedCredential() throws {
        let store = InMemoryGitCredentialStore()
        let (box, _) = makeBox(credentials: store)
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        "https://example.com/repo.git".withCString { url in
            "will".withCString { user in
                "accepted-token".withCString { password in
                    gitCredentialStoreCallback(pointer, url, user, password)
                }
            }
        }
        let stored = try XCTUnwrap(try store.loadCredential(url: "https://example.com/repo.git", username: nil))
        XCTAssertEqual(stored.username, "will")
        XCTAssertEqual(stored.password, "accepted-token")
    }

    func testSSHKeyCallbackClonesSelectedIdentityPEM() {
        let resolver = StubSSHKeyResolver()
        resolver.setKey(user: "git", host: "github.com", pem: "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n")
        let (box, _) = makeBox(sshKeys: resolver)
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        var keyOut = KestrelString(ptr: nil, len: 0)
        let supplied = "git".withCString { user in
            "github.com".withCString { host in
                gitSSHKeyCallback(pointer, user, host, &keyOut)
            }
        }
        XCTAssertEqual(supplied, 1)
        XCTAssertEqual(
            CoreTaskRunner.takeString(&keyOut),
            "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n")
        XCTAssertEqual(resolver.requestedTargets, ["git@github.com"])
    }

    func testSSHKeyCallbackReturnsZeroWhenNoKeySelected() {
        let (box, _) = makeBox()
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        var keyOut = KestrelString(ptr: nil, len: 0)
        let supplied = "git".withCString { user in
            "github.com".withCString { host in
                gitSSHKeyCallback(pointer, user, host, &keyOut)
            }
        }
        XCTAssertEqual(supplied, 0)
        XCTAssertEqual(keyOut.len, 0)
    }

    func testHostKeyCallbackUsesGateDecision() {
        let prompter = StubHostKeyPrompter()
        prompter.answer = true
        let (box, knownHosts) = makeBox(prompter: prompter)
        let pointer = Unmanaged.passUnretained(box).toOpaque()
        let trusted = "".withCString { user in
            "example.com".withCString { host in
                "fingerprint-1".withCString { fp in
                    gitSSHHostKeyCallback(pointer, user, host, 22, fp)
                }
            }
        }
        XCTAssertEqual(trusted, 1)
        XCTAssertEqual(knownHosts.pin(host: "example.com", port: 22)?.fingerprint, "fingerprint-1")
        XCTAssertEqual(prompter.questions.count, 1)
    }

    // MARK: - Fail-closed known-hosts gate

    func testDefaultPromptTimeoutStaysInsideCoreSSHConnectBudget() {
        // Core's `ssh_connect` waits 30 s for connect + handshake +
        // the host-key callback; the prompt must give up before that
        // so the sheet withdraws and fails closed first.
        XCTAssertGreaterThan(GitHostKeyGate.defaultPromptTimeout, 0)
        XCTAssertLessThan(GitHostKeyGate.defaultPromptTimeout, 30)
    }

    func testGateCancelPendingReachesPrompter() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.cancel")
        let prompter = StubHostKeyPrompter()
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)
        gate.cancelPending()
        XCTAssertEqual(prompter.cancelCount, 1)
    }

    func testTrustDoesNotOverwritePinRecordedWhilePromptWasOpen() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.race.diff")
        let prompter = RacingHostKeyPrompter(knownHosts: knownHosts, pinnedFingerprint: "fp-first")
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        XCTAssertFalse(
            gate.trust(host: "example.com", port: 22, fingerprint: "fp-second"),
            "a key that differs from the one pinned while the sheet was open is a changed key")
        XCTAssertEqual(prompter.questions, 1)
        XCTAssertEqual(
            knownHosts.pin(host: "example.com", port: 22)?.fingerprint, "fp-first",
            "the concurrent pin must stay untouched")
    }

    func testTrustAcceptsSameFingerprintPinnedWhilePromptWasOpen() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.race.same")
        let prompter = RacingHostKeyPrompter(knownHosts: knownHosts, pinnedFingerprint: "fp-same")
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        XCTAssertTrue(gate.trust(host: "example.com", port: 22, fingerprint: "SHA256:fp-same="))
        XCTAssertEqual(knownHosts.pin(host: "example.com", port: 22)?.fingerprint, "fp-same")
    }

    func testSeparateStoresOverSameDefaultsSeeCurrentPins() {
        // One store per editor window: a window opened before the pin
        // was recorded must still see it (and a Forget elsewhere).
        let storeA = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.shared")
        let storeB = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.shared")
        storeA.record(fingerprint: "fp-original", keyType: "ssh", host: "example.com", port: 22)
        XCTAssertEqual(storeB.pin(host: "example.com", port: 22)?.fingerprint, "fp-original")
        XCTAssertEqual(storeB.allPins["example.com:22"]?.fingerprint, "fp-original")

        storeB.forget(host: "example.com", port: 22)
        XCTAssertNil(storeA.pin(host: "example.com", port: 22))
    }

    func testChangedHostKeyHardFailsAcrossSeparateStoresOverSameDefaults() {
        let storeA = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.shared.window")
        // Window B's store is created before the pin exists.
        let storeB = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.shared.window")
        storeA.record(fingerprint: "fp-original", keyType: "ssh", host: "example.com", port: 22)

        let prompter = StubHostKeyPrompter()
        prompter.answer = true // a prompt would trust; there must not be one
        let gateB = GitHostKeyGate(knownHosts: storeB, prompts: prompter)

        XCTAssertFalse(gateB.trust(host: "example.com", port: 22, fingerprint: "fp-changed"))
        XCTAssertTrue(prompter.questions.isEmpty, "pinned host must hard-fail, never re-prompt")
        XCTAssertEqual(storeB.pin(host: "example.com", port: 22)?.fingerprint, "fp-original")
        XCTAssertEqual(storeA.pin(host: "example.com", port: 22)?.fingerprint, "fp-original")
    }

    func testUnknownHostRequiresExplicitTrustThenPins() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.gate")
        let prompter = StubHostKeyPrompter()
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        prompter.answer = false
        XCTAssertFalse(gate.trust(host: "Example.com", port: 22, fingerprint: "fp-a"))
        XCTAssertNil(knownHosts.pin(host: "example.com", port: 22), "rejected host must not be pinned")
        XCTAssertEqual(prompter.questions.count, 1)

        prompter.answer = true
        XCTAssertTrue(gate.trust(host: "Example.com", port: 22, fingerprint: "SHA256:fp-a="))
        let pin = knownHosts.pin(host: "example.com", port: 22)
        XCTAssertEqual(pin?.fingerprint, "fp-a")
        XCTAssertEqual(prompter.questions.count, 2)
    }

    func testPinnedMatchingHostKeySkipsPrompt() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.gate")
        knownHosts.record(fingerprint: "fp-a", keyType: "ssh", host: "example.com", port: 22)
        let prompter = StubHostKeyPrompter()
        prompter.answer = false
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        XCTAssertTrue(gate.trust(host: "example.com", port: 22, fingerprint: "fp-a"))
        XCTAssertTrue(gate.trust(host: "EXAMPLE.COM", port: 22, fingerprint: "SHA256:fp-a"))
        XCTAssertTrue(prompter.questions.isEmpty, "a pinned host key must not ask again")
    }

    func testChangedHostKeyHardFailsWithoutPromptAndKeepsOriginalPin() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.gate")
        knownHosts.record(fingerprint: "fp-original", keyType: "ssh", host: "example.com", port: 22)
        let prompter = StubHostKeyPrompter()
        prompter.answer = true // even a prompter that would trust must never be consulted
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        XCTAssertFalse(gate.trust(host: "example.com", port: 22, fingerprint: "fp-changed"))
        XCTAssertTrue(prompter.questions.isEmpty, "changed key must hard-fail, never re-prompt")
        XCTAssertEqual(
            knownHosts.pin(host: "example.com", port: 22)?.fingerprint,
            "fp-original",
            "a changed key must not overwrite the pin")
    }

    func testSameHostOnDifferentPortIsDifferentIdentity() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.gate")
        knownHosts.record(fingerprint: "fp-22", keyType: "ssh", host: "example.com", port: 22)
        let prompter = StubHostKeyPrompter()
        prompter.answer = false
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        XCTAssertFalse(gate.trust(host: "example.com", port: 2222, fingerprint: "fp-22"))
        XCTAssertEqual(prompter.questions.count, 1, "a different port is an unknown host")
    }

    func testGateRejectsMalformedHostPortOrFingerprint() {
        let knownHosts = RemoteKnownHostsStore(defaults: defaults, defaultsKey: "test.gate")
        let prompter = StubHostKeyPrompter()
        prompter.answer = true
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompter)

        XCTAssertFalse(gate.trust(host: "", port: 22, fingerprint: "fp"))
        XCTAssertFalse(gate.trust(host: "example.com", port: 0, fingerprint: "fp"))
        XCTAssertFalse(gate.trust(host: "example.com", port: 22, fingerprint: "   "))
        XCTAssertTrue(prompter.questions.isEmpty)
    }

    // MARK: - Prompt coordinator (main actor + blocking bridge)

    @MainActor
    func testPromptCoordinatorReturnsTrustDecisionFromSheet() async throws {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(true)
        let result = LockedBool()
        let done = expectation(description: "ask returns")
        DispatchQueue.global(qos: .userInitiated).async {
            let trusted = coordinator.ask(host: "example.com", port: 22, fingerprint: "fp", timeout: 5)
            result.value = trusted
            done.fulfill()
        }
        for _ in 0..<300 where coordinator.pending == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let prompt = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(prompt.host, "example.com")
        XCTAssertEqual(prompt.port, 22)
        XCTAssertEqual(prompt.displayFingerprint, "SHA256:fp")
        coordinator.trustCurrent()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(result.value, true)
        XCTAssertNil(coordinator.pending)
    }

    @MainActor
    func testPromptCoordinatorCancelRejects() async throws {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(true)
        let result = LockedBool()
        let done = expectation(description: "ask returns")
        DispatchQueue.global(qos: .userInitiated).async {
            result.value = coordinator.ask(host: "example.com", port: 22, fingerprint: "fp", timeout: 5)
            done.fulfill()
        }
        for _ in 0..<300 where coordinator.pending == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(coordinator.pending)
        coordinator.cancelCurrent()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(result.value, false)
    }

    @MainActor
    func testDetachedCoordinatorRejectsImmediately() async {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(false)
        let result = LockedBool()
        let done = expectation(description: "ask returns")
        let start = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            // Ask off the main thread (as core's transport does) so
            // this exercises the detached path, not the main-thread
            // fail-closed guard.
            result.value = coordinator.ask(
                host: "example.com", port: 22, fingerprint: "fp", timeout: 30)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(result.value, false)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "no UI attached must fail closed, not wait")
        XCTAssertNil(coordinator.pending)
    }

    @MainActor
    func testMainThreadAskFailsClosedImmediately() {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(true)
        XCTAssertFalse(coordinator.ask(host: "example.com", port: 22, fingerprint: "fp", timeout: 5))
        XCTAssertNil(coordinator.pending)
    }

    @MainActor
    func testPromptCoordinatorCancelPendingWithdrawsAndRejects() async throws {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(true)
        let result = LockedBool()
        let done = expectation(description: "ask returns")
        DispatchQueue.global(qos: .userInitiated).async {
            result.value = coordinator.ask(host: "example.com", port: 22, fingerprint: "fp", timeout: 5)
            done.fulfill()
        }
        for _ in 0..<300 where coordinator.pending == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(coordinator.pending)
        coordinator.cancelPending()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(result.value, false)
        for _ in 0..<50 where coordinator.pending != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(coordinator.pending)
    }

    @MainActor
    func testConflictingHostKeyWhilePromptOpenFailsHardWithoutSecondSheet() async throws {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(true)
        let first = LockedBool()
        let second = LockedBool()
        let doneFirst = expectation(description: "first ask returns")
        let doneSecond = expectation(description: "second ask returns")
        DispatchQueue.global(qos: .userInitiated).async {
            first.value = coordinator.ask(
                host: "example.com", port: 22, fingerprint: "fp-a", timeout: 5)
            doneFirst.fulfill()
        }
        for _ in 0..<300 where coordinator.pending == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(coordinator.pending?.fingerprint, "fp-a")

        DispatchQueue.global(qos: .userInitiated).async {
            second.value = coordinator.ask(
                host: "example.com", port: 22, fingerprint: "fp-b", timeout: 5)
            doneSecond.fulfill()
        }
        await fulfillment(of: [doneSecond], timeout: 5)
        XCTAssertEqual(second.value, false, "a different key must fail hard, not queue a sheet")
        XCTAssertEqual(coordinator.pending?.fingerprint, "fp-a", "the original question stays alone")

        coordinator.cancelCurrent()
        await fulfillment(of: [doneFirst], timeout: 5)
        XCTAssertEqual(first.value, false)
        XCTAssertNil(coordinator.pending)
    }

    @MainActor
    func testUnansweredPromptTimesOutClosed() async throws {
        let coordinator = GitHostKeyPromptCoordinator()
        coordinator.setAttached(true)
        let result = LockedBool()
        let done = expectation(description: "ask returns")
        DispatchQueue.global(qos: .userInitiated).async {
            result.value = coordinator.ask(host: "example.com", port: 22, fingerprint: "fp", timeout: 0.15)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(result.value, false)
        // Let the main-actor timeout cleanup withdraw the sheet.
        for _ in 0..<50 where coordinator.pending != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(coordinator.pending)
    }

    // MARK: - SSH key bindings and resolver

    func testBindingStoreDefaultsAndPerHostOverridePersist() throws {
        let bindings = GitSSHKeyBindingStore(defaults: defaults)
        let defaultID = UUID()
        let overrideID = UUID()
        XCTAssertNil(bindings.keyID(user: "git", host: "github.com"))

        bindings.setDefaultKey(defaultID)
        XCTAssertEqual(bindings.keyID(user: "git", host: "github.com"), defaultID)
        XCTAssertEqual(bindings.keyID(user: "git", host: "gitlab.com"), defaultID)

        bindings.setKey(overrideID, user: "git", host: "GitHub.com")
        XCTAssertEqual(bindings.keyID(user: "git", host: "github.com"), overrideID)
        XCTAssertEqual(bindings.keyID(user: "git", host: "gitlab.com"), defaultID)

        // A fresh instance reads the persisted selection back.
        let reloaded = GitSSHKeyBindingStore(defaults: defaults)
        XCTAssertEqual(reloaded.defaultKeyID, defaultID)
        XCTAssertEqual(reloaded.keyID(user: "git", host: "github.com"), overrideID)
    }

    func testResolverLoadsKeychainPrivateKeyForSelectedIdentity() throws {
        let bindings = GitSSHKeyBindingStore(defaults: defaults)
        let keyStore = InMemorySSHKeyStore()
        let keyID = UUID()
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\nfixture\n-----END OPENSSH PRIVATE KEY-----\n"
        try keyStore.savePrivateKey(pem, id: keyID)
        bindings.setDefaultKey(keyID)
        let resolver = KeychainGitSSHKeyResolver(bindings: bindings, keyStore: keyStore)

        let loaded = resolver.privateKeyPEM(user: "git", host: "github.com")
        XCTAssertEqual(loaded, Data(pem.utf8))

        // Missing Keychain item resolves to nil (no key supplied).
        bindings.setDefaultKey(UUID())
        XCTAssertNil(resolver.privateKeyPEM(user: "git", host: "github.com"))

        // No selection resolves to nil.
        bindings.setDefaultKey(nil)
        XCTAssertNil(resolver.privateKeyPEM(user: "git", host: "github.com"))
    }

    func testAvailableIdentitiesReadsRemoteHostsMetadata() throws {
        let key = SSHKeyMetadata(
            id: UUID(),
            label: "Laptop key",
            kind: "ed25519",
            fingerprint: "fp",
            publicKey: "ssh-ed25519 AAAA test",
            createdAt: Date())
        defaults.set(try JSONEncoder().encode([key]), forKey: RemoteHostStore.keysDefaultsKey)
        XCTAssertEqual(GitSSHKeyBindingStore.availableIdentities(defaults: defaults), [key])
    }
}
