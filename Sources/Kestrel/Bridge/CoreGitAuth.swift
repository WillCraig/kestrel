import Foundation
import Security
import KestrelCore

// MARK: - Errors

/// Auth-store failures. Messages never include secret material.
enum GitAuthError: Error, LocalizedError, Equatable {
    case keychain(OSStatus)
    case invalidURL
    case missingUsername

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "Keychain error (\(status)). Nothing was saved."
        case .invalidURL:
            return "Enter the remote URL (for example https://github.com/user/repo.git)."
        case .missingUsername:
            return "Enter the username for this remote."
        }
    }
}

// MARK: - HTTPS credentials (Keychain)

/// One HTTPS credential for a git remote (issue #118).
struct GitCredential: Codable, Equatable, Sendable {
    var username: String
    var password: String
}

/// Storage for HTTPS git credentials. Production uses the iOS
/// Keychain; tests and previews substitute an in-memory store.
protocol GitCredentialStoring: AnyObject, Sendable {
    /// Saves (or replaces) the credential for `url`. Never log the
    /// password.
    func saveCredential(url: String, username: String, password: String) throws
    /// Loads the credential for `url`, or `nil` if none is stored.
    /// `username` is the name the remote already knows, if any; it
    /// fills in an empty stored username.
    func loadCredential(url: String, username: String?) throws -> GitCredential?
    /// Deletes the credential for `url`, if present.
    func deleteCredential(url: String) throws
}

/// Normalizes a remote URL into the credential store's lookup key:
/// lowercase scheme/host, default port dropped, userinfo/query/fragment
/// stripped, trailing slash trimmed. Keeps the path (including a
/// `.git` suffix) because different repositories on one host are
/// different credentials.
enum GitRemoteURL {
    static func normalizedKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !scheme.isEmpty, !host.isEmpty else {
            var fallback = trimmed
            while fallback.count > 1 && fallback.hasSuffix("/") {
                fallback.removeLast()
            }
            return fallback
        }
        components.scheme = scheme
        components.host = host
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80) {
            components.port = nil
        }
        var path = components.percentEncodedPath
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        components.percentEncodedPath = path == "/" ? "" : path
        return components.string ?? trimmed
    }
}

/// Keychain-backed `GitCredentialStoring`.
///
/// Items use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and are
/// explicitly non-synchronizable (the attribute is omitted, which
/// means false, like `KeychainSSHKeyStore` and
/// `KeychainRemoteTokenStore`): credentials never enter iCloud
/// Keychain sync and never leave this iPad. The account is the
/// normalized remote URL; the secret payload is JSON
/// `{username, password}` stored in the item's data.
final class KeychainGitCredentialStore: GitCredentialStoring, @unchecked Sendable {
    static let defaultService = "com.willcraig.kestrel.git-credentials"

    private let service: String

    init(service: String = KeychainGitCredentialStore.defaultService) {
        self.service = service
    }

    func saveCredential(url: String, username: String, password: String) throws {
        let account = GitRemoteURL.normalizedKey(url)
        guard !account.isEmpty else { throw GitAuthError.invalidURL }
        guard !username.isEmpty else { throw GitAuthError.missingUsername }
        let data = try JSONEncoder().encode(GitCredential(username: username, password: password))
        var query = baseQuery(account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        // No kSecAttrSynchronizable (see class docs).
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(baseQuery(account: account) as CFDictionary, update as CFDictionary)
            guard updateStatus == errSecSuccess else { throw GitAuthError.keychain(updateStatus) }
        } else if status != errSecSuccess {
            throw GitAuthError.keychain(status)
        }
    }

    func loadCredential(url: String, username: String?) throws -> GitCredential? {
        let account = GitRemoteURL.normalizedKey(url)
        guard !account.isEmpty else { return nil }
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw GitAuthError.keychain(status) }
        guard let data = item as? Data,
              var credential = try? JSONDecoder().decode(GitCredential.self, from: data) else {
            throw GitAuthError.keychain(errSecDecode)
        }
        if credential.username.isEmpty, let username, !username.isEmpty {
            credential.username = username
        }
        return credential
    }

    func deleteCredential(url: String) throws {
        let account = GitRemoteURL.normalizedKey(url)
        guard !account.isEmpty else { return }
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GitAuthError.keychain(status)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

// MARK: - SSH private keys (existing Keychain identities)

/// Resolves the PEM/OpenSSH private-key bytes for a git SSH target
/// (`user@host`), backed by the SSH identities saved in Remote Hosts
/// (private key in the Keychain via `KeychainSSHKeyStore`).
protocol GitSSHKeyResolving: AnyObject, Sendable {
    func privateKeyPEM(user: String, host: String) -> Data?
}

/// Non-secret git SSH key selection: an optional default identity for
/// all SSH remotes plus optional per-`user@host` overrides. Only the
/// identity UUID is stored here; the private key itself stays in the
/// Keychain.
final class GitSSHKeyBindingStore: @unchecked Sendable {
    static let defaultsKey = "kestrel.git.sshKeys.v1"

    struct Config: Codable, Equatable {
        var defaultKeyID: UUID?
        var hostKeyIDs: [String: UUID] = [:]
    }

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var config: Config

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(Config.self, from: data) {
            self.config = decoded
        } else {
            // Corrupt or absent config decodes as "no key selected":
            // the callback then supplies no key and SSH fails visibly,
            // never with a guessed identity.
            self.config = Config()
        }
    }

    static func targetKey(user: String, host: String) -> String {
        "\(user)@\(host.lowercased())"
    }

    /// Exact `user@host` binding, falling back to the default identity.
    func keyID(user: String, host: String) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        return config.hostKeyIDs[Self.targetKey(user: user, host: host)] ?? config.defaultKeyID
    }

    var defaultKeyID: UUID? {
        lock.lock()
        defer { lock.unlock() }
        return config.defaultKeyID
    }

    func setDefaultKey(_ id: UUID?) {
        lock.lock()
        defer { lock.unlock() }
        config.defaultKeyID = id
        persistLocked()
    }

    func setKey(_ id: UUID?, user: String, host: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.targetKey(user: user, host: host)
        if let id {
            config.hostKeyIDs[key] = id
        } else {
            config.hostKeyIDs.removeValue(forKey: key)
        }
        persistLocked()
    }

    private func persistLocked() {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// Existing SSH identity metadata saved by Remote Hosts (public
    /// values only; used by the git authentication picker).
    static func availableIdentities(defaults: UserDefaults = .standard) -> [SSHKeyMetadata] {
        guard let data = defaults.data(forKey: RemoteHostStore.keysDefaultsKey),
              let keys = try? JSONDecoder().decode([SSHKeyMetadata].self, from: data) else {
            return []
        }
        return keys
    }
}

/// Loads the selected identity's private key from the Keychain and
/// hands core the PEM/OpenSSH bytes. Never logs the key.
final class KeychainGitSSHKeyResolver: GitSSHKeyResolving, @unchecked Sendable {
    private let bindings: GitSSHKeyBindingStore
    private let keyStore: SSHKeyStoring

    init(bindings: GitSSHKeyBindingStore, keyStore: SSHKeyStoring = KeychainSSHKeyStore()) {
        self.bindings = bindings
        self.keyStore = keyStore
    }

    func privateKeyPEM(user: String, host: String) -> Data? {
        guard !user.isEmpty, !host.isEmpty,
              let id = bindings.keyID(user: user, host: host) else {
            return nil
        }
        guard let pem = try? keyStore.loadPrivateKey(id: id), !pem.isEmpty else {
            return nil
        }
        return Data(pem.utf8)
    }
}

// MARK: - Host-key verification (fail-closed TOFU)

/// Decides whether the presented SSH host key is trusted. Called on
/// core's transport thread before authentication; a changed key must
/// return false (hard failure, never auto-trusted).
protocol GitHostKeyDeciding: AnyObject, Sendable {
    func trust(host: String, port: Int, fingerprint: String) -> Bool
    /// Withdraws any outstanding trust question, failing it closed.
    /// Called when a transport operation ends (completed, failed, or
    /// core's SSH connect timeout fired) so a sheet can never outlive
    /// the connection it belongs to.
    func cancelPending()
}

/// Presenter seam for the unknown-host-key trust question. The
/// production implementation (`GitHostKeyPromptCoordinator`) shows a
/// sheet on the main actor and blocks the transport thread for a
/// bounded time; tests inject a stub.
protocol GitHostKeyPrompting: AnyObject, Sendable {
    /// Returns true only on an explicit user Trust. Must return false
    /// on Cancel, timeout, or when no UI is attached.
    func ask(host: String, port: Int, fingerprint: String, timeout: TimeInterval) -> Bool
    /// Withdraws every outstanding question and fails it closed
    /// (Cancel). Safe to call from any thread.
    func cancelPending()
}

/// Fail-closed host-key gate backed by a known-hosts pin store:
/// - pinned + matching fingerprint → trusted (no prompt);
/// - pinned + different fingerprint → rejected immediately (changed
///   key; never prompts, never overwrites the pin, no trust-anyway);
/// - unknown host → explicit Trust prompt only; the pin is recorded
///   only after the user trusts. Cancel/timeout/no UI → rejected.
final class GitHostKeyGate: GitHostKeyDeciding, @unchecked Sendable {
    /// Kept below core's SSH establish budget (`ssh_connect` waits
    /// 30 s for the worker to connect, handshake and run the
    /// host-key callback). Answering inside this window means the
    /// sheet withdraws and fails closed *before* core times the
    /// connection out, instead of staying on screen after the
    /// fetch/push already failed.
    static let defaultPromptTimeout: TimeInterval = 20

    private let knownHosts: RemoteKnownHostsStore
    private let prompts: GitHostKeyPrompting
    private let timeout: TimeInterval

    init(
        knownHosts: RemoteKnownHostsStore,
        prompts: GitHostKeyPrompting,
        timeout: TimeInterval = GitHostKeyGate.defaultPromptTimeout
    ) {
        self.knownHosts = knownHosts
        self.prompts = prompts
        self.timeout = timeout
    }

    func trust(host: String, port: Int, fingerprint: String) -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalized = RemoteKnownHostsStore.normalizedFingerprint(fingerprint)
        guard !cleanHost.isEmpty, !normalized.isEmpty, (1...65535).contains(port) else {
            return false
        }
        if let pin = knownHosts.pin(host: cleanHost, port: port) {
            let pinned = RemoteKnownHostsStore.normalizedFingerprint(pin.fingerprint)
            return pinned == normalized
        }
        guard prompts.ask(host: cleanHost, port: port, fingerprint: normalized, timeout: timeout) else {
            return false
        }
        // A concurrent request (or another window's prompt) may have
        // pinned this endpoint while the question was open. Re-check
        // the persisted pin before trusting: a key that changed while
        // the sheet was up is a changed key (reject, pin untouched),
        // never a fresh first-use that overwrites the pin.
        if let raced = knownHosts.pin(host: cleanHost, port: port) {
            let pinned = RemoteKnownHostsStore.normalizedFingerprint(raced.fingerprint)
            return pinned == normalized
        }
        knownHosts.record(fingerprint: normalized, keyType: "ssh", host: cleanHost, port: port)
        return true
    }

    func cancelPending() {
        prompts.cancelPending()
    }
}

/// One blocking trust question shown by `GitHostKeyPromptCoordinator`.
/// The core transport callback blocks its own thread on the semaphore
/// while the user answers the sheet on the main actor.
private final class GitHostKeyDecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    private let semaphore = DispatchSemaphore(value: 0)

    /// First decision wins. Returns true when this call resolved it.
    @discardableResult
    func resolve(_ decision: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard value == nil else { return false }
        value = decision
        return true
    }

    func wait(timeout: TimeInterval) -> Bool? {
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func signal() {
        semaphore.signal()
    }

    var resolvedValue: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Presents git SSH unknown-host-key trust prompts one at a time
/// (mirroring `RemoteHostKeyPromptCoordinator`), with a synchronous
/// bridge for core's blocking transport callback.
@MainActor
final class GitHostKeyPromptCoordinator: ObservableObject, GitHostKeyPrompting {
    struct Prompt: Identifiable, Equatable {
        let id: UUID
        var host: String
        var port: Int
        var fingerprint: String

        /// `ssh-keygen -lf` display form.
        var displayFingerprint: String {
            "SHA256:\(RemoteKnownHostsStore.normalizedFingerprint(fingerprint))"
        }

        var target: String {
            port == 22 ? host : "\(host):\(port)"
        }
    }

    @Published private(set) var pending: Prompt?

    private var queue: [Prompt] = []
    private var handlers: [UUID: (Bool) -> Void] = [:]
    private var boxes: [UUID: GitHostKeyDecisionBox] = [:]
    private var isAttached = false

    /// Whether a trust sheet is currently on screen for this
    /// coordinator (set by the view modifier). Without an attached
    /// sheet every unknown host is rejected immediately.
    var attached: Bool { isAttached }

    func setAttached(_ attached: Bool) {
        guard isAttached != attached else { return }
        isAttached = attached
        if !attached {
            // Window gone: fail every outstanding question closed.
            cancelAll()
        }
    }

    /// Withdraws every outstanding question and fails it closed.
    /// Called from the transport thread when a fetch/pull/push ends.
    nonisolated func cancelPending() {
        Task { @MainActor [weak self] in
            self?.cancelAll()
        }
    }

    // MARK: - Synchronous callback bridge (background thread)

    nonisolated func ask(
        host: String,
        port: Int,
        fingerprint: String,
        timeout: TimeInterval
    ) -> Bool {
        // Core calls this on its transport thread (a detached task),
        // never on the main thread. Fail closed if that ever changes
        // so we cannot deadlock the main actor.
        guard !Thread.isMainThread else { return false }
        let box = GitHostKeyDecisionBox()
        let requestID = UUID()
        Task { @MainActor [weak self] in
            guard let self, self.isAttached else {
                if box.resolve(false) { box.signal() }
                return
            }
            self.present(
                id: requestID,
                host: host,
                port: port,
                fingerprint: fingerprint,
                box: box)
        }
        if let decided = box.wait(timeout: timeout) {
            return decided
        }
        // Timed out: withdraw the sheet and fail closed. The first
        // resolve wins, so a late Trust tap can never flip the answer.
        box.resolve(false)
        Task { @MainActor [weak self] in
            self?.withdraw(requestID)
        }
        return false
    }

    // MARK: - Main-actor prompt queue

    private func present(
        id: UUID,
        host: String,
        port: Int,
        fingerprint: String,
        box: GitHostKeyDecisionBox
    ) {
        // The question may already have timed out before this main-actor
        // task ran; never present a sheet for a resolved question.
        guard box.resolvedValue == nil else { return }
        let normalizedFingerprint = RemoteKnownHostsStore.normalizedFingerprint(fingerprint)
        // A different host key for an endpoint that already has a
        // question open is a changed-key race: hard-fail it closed
        // without showing a second sheet (a changed key never gets a
        // trust prompt). Non-blocking: fail the caller now.
        let conflicting = queue.contains { pending in
            pending.host == host && pending.port == port
                && RemoteKnownHostsStore.normalizedFingerprint(pending.fingerprint)
                    != normalizedFingerprint
        }
        if conflicting {
            if box.resolve(false) { box.signal() }
            return
        }
        let prompt = Prompt(
            id: id,
            host: host,
            port: port,
            fingerprint: normalizedFingerprint)
        boxes[id] = box
        handlers[id] = { trusted in
            if box.resolve(trusted) { box.signal() }
        }
        queue.append(prompt)
        refreshPending()
    }

    /// Trust button: accepts the head prompt.
    func trustCurrent() {
        answerCurrent(trusted: true)
    }

    /// Cancel button / sheet dismissal: rejects the head prompt.
    func cancelCurrent() {
        answerCurrent(trusted: false)
    }

    private func withdraw(_ id: UUID) {
        queue.removeAll { $0.id == id }
        handlers.removeValue(forKey: id)?(false)
        boxes.removeValue(forKey: id)
        refreshPending()
    }

    private func cancelAll() {
        let outstanding = queue
        let pendingHandlers = handlers
        queue.removeAll()
        handlers.removeAll()
        boxes.removeAll()
        pending = nil
        for prompt in outstanding {
            pendingHandlers[prompt.id]?(false)
        }
    }

    private func answerCurrent(trusted: Bool) {
        guard let head = queue.first else { return }
        queue.removeFirst()
        let handler = handlers.removeValue(forKey: head.id)
        boxes.removeValue(forKey: head.id)
        handler?(trusted)
        refreshPending()
    }

    private func refreshPending() {
        pending = queue.first
    }
}

// MARK: - Live auth context

/// Dependencies installed into core's git transport callbacks for one
/// repository handle (issue #118).
final class GitAuthContext: @unchecked Sendable {
    /// Separate known-hosts namespace from Remote Hosts' pins.
    static let gitKnownHostsDefaultsKey = "kestrel.git.knownHosts.v1"

    let credentials: GitCredentialStoring
    let sshKeys: GitSSHKeyResolving
    let hostKeys: GitHostKeyDeciding
    /// UI-facing stores (nil on callback-only test contexts).
    let sshBindings: GitSSHKeyBindingStore?
    let knownHosts: RemoteKnownHostsStore?

    init(
        credentials: GitCredentialStoring,
        sshKeys: GitSSHKeyResolving,
        hostKeys: GitHostKeyDeciding,
        sshBindings: GitSSHKeyBindingStore? = nil,
        knownHosts: RemoteKnownHostsStore? = nil
    ) {
        self.credentials = credentials
        self.sshKeys = sshKeys
        self.hostKeys = hostKeys
        self.sshBindings = sshBindings
        self.knownHosts = knownHosts
    }

    /// Production context: HTTPS credentials and SSH identities from
    /// the Keychain, git SSH key binding in UserDefaults (UUIDs only),
    /// and fail-closed host-key verification with explicit TOFU.
    static func live(
        prompts: GitHostKeyPrompting,
        defaults: UserDefaults = .standard,
        credentialService: String = KeychainGitCredentialStore.defaultService
    ) -> GitAuthContext {
        let bindings = GitSSHKeyBindingStore(defaults: defaults)
        let knownHosts = RemoteKnownHostsStore(
            defaults: defaults,
            defaultsKey: gitKnownHostsDefaultsKey)
        let resolver = KeychainGitSSHKeyResolver(bindings: bindings)
        let gate = GitHostKeyGate(knownHosts: knownHosts, prompts: prompts)
        return GitAuthContext(
            credentials: KeychainGitCredentialStore(service: credentialService),
            sshKeys: resolver,
            hostKeys: gate,
            sshBindings: bindings,
            knownHosts: knownHosts)
    }
}

// MARK: - C callback bridges

/// Box carrying the auth context across the C callback boundary.
final class GitAuthBox: @unchecked Sendable {
    let context: GitAuthContext

    init(context: GitAuthContext) {
        self.context = context
    }
}

/// Copies `text`'s UTF-8 bytes into a fresh core-owned
/// `KestrelString` (the core frees it after copying).
@discardableResult
func gitCloneCoreString(_ text: String, into out: UnsafeMutablePointer<KestrelString>) -> Bool {
    let bytes = [UInt8](text.utf8)
    let status = bytes.withUnsafeBufferPointer { buffer in
        kestrel_string_clone(buffer.baseAddress, bytes.count, out)
    }
    return status.rawValue == 0
}

/// `KestrelGitCredentialCallback`: HTTPS `get`. Returns 0 (give up)
/// when no credential is stored for the URL; never prompts or guesses.
func gitCredentialGetCallback(
    _ userData: UnsafeMutableRawPointer?,
    _ url: UnsafePointer<CChar>?,
    _ username: UnsafePointer<CChar>?,
    _ usernameOut: UnsafeMutablePointer<KestrelString>?,
    _ passwordOut: UnsafeMutablePointer<KestrelString>?
) -> Int32 {
    guard let userData, let url, let usernameOut, let passwordOut else { return 0 }
    let context = Unmanaged<GitAuthBox>.fromOpaque(userData).takeUnretainedValue().context
    let urlString = String(cString: url)
    let requestedUser = username.map { String(cString: $0) }
    guard let credential = (try? context.credentials.loadCredential(url: urlString, username: requestedUser)) ?? nil else {
        return 0
    }
    let usernameText = credential.username.isEmpty ? (requestedUser ?? "") : credential.username
    // A passwordless credential would just be rejected by the remote;
    // treat it as "no credential" rather than prompting.
    guard !usernameText.isEmpty, !credential.password.isEmpty else { return 0 }
    guard gitCloneCoreString(usernameText, into: usernameOut) else { return 0 }
    guard gitCloneCoreString(credential.password, into: passwordOut) else {
        _ = kestrel_string_free(usernameOut)
        return 0
    }
    return 1
}

/// `KestrelGitStoreCallback`: persists credentials the remote
/// accepted. Errors are swallowed (the callback returns void) and the
/// password is never logged.
func gitCredentialStoreCallback(
    _ userData: UnsafeMutableRawPointer?,
    _ url: UnsafePointer<CChar>?,
    _ username: UnsafePointer<CChar>?,
    _ password: UnsafePointer<CChar>?
) {
    guard let userData, let url, let username, let password else { return }
    let context = Unmanaged<GitAuthBox>.fromOpaque(userData).takeUnretainedValue().context
    let urlString = String(cString: url)
    let usernameText = String(cString: username)
    let passwordText = String(cString: password)
    guard !usernameText.isEmpty else { return }
    try? context.credentials.saveCredential(url: urlString, username: usernameText, password: passwordText)
}

/// `KestrelGitSshKeyCallback`: supplies the selected identity's
/// private key bytes for `user`@`host`, or 0 when none is selected.
func gitSSHKeyCallback(
    _ userData: UnsafeMutableRawPointer?,
    _ user: UnsafePointer<CChar>?,
    _ host: UnsafePointer<CChar>?,
    _ keyOut: UnsafeMutablePointer<KestrelString>?
) -> Int32 {
    guard let userData, let user, let host, let keyOut else { return 0 }
    let context = Unmanaged<GitAuthBox>.fromOpaque(userData).takeUnretainedValue().context
    guard let pem = context.sshKeys.privateKeyPEM(
        user: String(cString: user),
        host: String(cString: host)), !pem.isEmpty else {
        return 0
    }
    let bytes = [UInt8](pem)
    let status = bytes.withUnsafeBufferPointer { buffer in
        kestrel_string_clone(buffer.baseAddress, bytes.count, keyOut)
    }
    return status.rawValue == 0 ? 1 : 0
}

/// `KestrelGitSshHostKeyCallback`: fail-closed trust decision. The
/// first string argument is core's empty username placeholder.
func gitSSHHostKeyCallback(
    _ userData: UnsafeMutableRawPointer?,
    _ unusedUser: UnsafePointer<CChar>?,
    _ host: UnsafePointer<CChar>?,
    _ port: UInt16,
    _ fingerprint: UnsafePointer<CChar>?
) -> Int32 {
    _ = unusedUser
    guard let userData, let host, let fingerprint else { return 0 }
    let context = Unmanaged<GitAuthBox>.fromOpaque(userData).takeUnretainedValue().context
    let trusted = context.hostKeys.trust(
        host: String(cString: host),
        port: Int(port),
        fingerprint: String(cString: fingerprint))
    return trusted ? 1 : 0
}
