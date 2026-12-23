import Foundation
import Security
import KestrelGit

/// Remote plumbing for the source-control model: transport selection,
/// fail-closed SSH host-key verification through the app's known-hosts
/// pins and trust prompt, and a Keychain-backed HTTPS Basic credential
/// provider. No plaintext secrets are written to UserDefaults or logs.
struct SourceControlRemoteEnvironment {
    var credentials: CredentialProvider?
    var ssh: SshAuthProvider?
    var httpTransport: GitRemoteTransport?
    var sshTransport: GitRemoteTransport?
    var localTransport: GitRemoteTransport?

    static func live() -> SourceControlRemoteEnvironment {
        SourceControlRemoteEnvironment(
            credentials: KeychainGitCredentialProvider(),
            ssh: SourceControlSSHAuthProvider())
    }
}

// MARK: - Keychain HTTPS credentials

/// Generic-password Keychain store for Git HTTPS Basic credentials,
/// keyed by URL origin (`scheme://host:port`). Items are device-only and
/// non-synchronizable, mirroring `KeychainSSHKeyStore`. Never logs or
/// persists credentials in UserDefaults.
final class KeychainGitCredentialProvider: CredentialProvider, @unchecked Sendable {
    struct StoredCredential: Codable {
        var username: String
        var password: String
    }

    private let service: String

    init(service: String = "com.willcraig.kestrel.git-credentials") {
        self.service = service
    }

    static func originKey(for url: String) -> String? {
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port ?? defaultPort
        return "\(scheme)://\(host):\(port)"
    }

    func getCredentials(_ request: CredentialRequest) -> Credential? {
        guard let account = Self.originKey(for: request.url) else { return nil }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let username = request.username, !username.isEmpty {
            // Prefer the requested username when stored items carry one.
            query[kSecAttrLabel as String] = username
        }
        var item: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound, query[kSecAttrLabel as String] != nil {
            query.removeValue(forKey: kSecAttrLabel as String)
            status = SecItemCopyMatching(query as CFDictionary, &item)
        }
        guard status == errSecSuccess,
              let data = item as? Data,
              let stored = try? JSONDecoder().decode(StoredCredential.self, from: data)
        else { return nil }
        return Credential(username: stored.username, password: stored.password)
    }

    func storeCredentials(_ url: String, _ credential: Credential) {
        guard let account = Self.originKey(for: url),
              let data = try? JSONEncoder().encode(
                StoredCredential(username: credential.username, password: credential.password))
        else { return }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: credential.username,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let addStatus = SecItemAdd(
            baseQuery.merging(attributes) { _, new in new } as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            _ = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        }
    }
}

// MARK: - SSH auth provider

/// Bridges KestrelGit's synchronous SSH auth seam to the app's Keychain
/// identities, known-hosts pins and host-key trust prompt.
///
/// Host-key policy is fail-closed:
/// - A recorded pin for `host:port` must match the presented fingerprint;
///   a mismatch is a changed key and is rejected immediately (no prompt).
/// - An unknown host key is rejected unless a prompt handler is attached
///   and the user explicitly trusts it; trust records the pin and
///   rejection stores nothing.
/// - `checkHostKey` runs on the transport's background thread. The prompt
///   itself is presented on the MainActor and the transport thread waits
///   on a semaphore with a bounded timeout — the MainActor is never
///   blocked waiting for the prompt it has to dismiss.
final class SourceControlSSHAuthProvider: SshAuthProvider, @unchecked Sendable {
    typealias PEMProvider = @Sendable (_ user: String, _ host: String) -> String?
    typealias PromptHandler = @Sendable (
        _ host: String, _ port: UInt16, _ fingerprint: String,
        _ keyType: String, _ channelID: UUID
    ) async -> Bool
    typealias PromptCanceller = @Sendable (_ channelID: UUID) -> Void

    private let lock = NSLock()
    private var knownHosts: RemoteKnownHostsStore
    private var pemProvider: PEMProvider?
    private var promptHandler: PromptHandler?
    private var promptCanceller: PromptCanceller?
    private let promptTimeout: TimeInterval

    init(
        knownHosts: RemoteKnownHostsStore = RemoteKnownHostsStore(),
        pemProvider: PEMProvider? = nil,
        promptHandler: PromptHandler? = nil,
        promptTimeout: TimeInterval = 120
    ) {
        self.knownHosts = knownHosts
        self.pemProvider = pemProvider
        self.promptHandler = promptHandler
        self.promptTimeout = promptTimeout
    }

    /// Wires the app's live stores and UI prompt coordinator. Must be
    /// called on the MainActor (RemoteHostStore/Coordinator isolation).
    @MainActor
    func attach(
        remoteStore: RemoteHostStore,
        promptCoordinator: RemoteHostKeyPromptCoordinator
    ) {
        let hosts = remoteStore.hosts
        lock.lock()
        knownHosts = remoteStore.knownHostsStore
        pemProvider = { _, host in
            let trimmedHost = host.lowercased()
            let match = hosts.first {
                $0.keyID != nil
                    && $0.host.lowercased() == trimmedHost
            } ?? hosts.first { $0.keyID != nil }
            guard let match else { return nil }
            return remoteStore.sshPrivateKeyPEM(for: match)
        }
        promptHandler = { host, port, fingerprint, keyType, channelID in
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    promptCoordinator.present(
                        host: host,
                        port: Int(port),
                        fingerprint: fingerprint,
                        keyType: keyType,
                        channelID: channelID
                    ) { trusted in
                        continuation.resume(returning: trusted)
                    }
                }
            }
        }
        promptCanceller = { channelID in
            Task { @MainActor in
                promptCoordinator.cancelPrompts(for: channelID)
            }
        }
        lock.unlock()
    }

    /// Test hook: replaces the known-hosts store / PEM provider without
    /// touching the app stores.
    func configureForTesting(
        knownHosts: RemoteKnownHostsStore? = nil,
        pemProvider: PEMProvider? = nil,
        promptHandler: PromptHandler? = nil
    ) {
        lock.lock()
        if let knownHosts { self.knownHosts = knownHosts }
        if let pemProvider { self.pemProvider = pemProvider }
        if let promptHandler { self.promptHandler = promptHandler }
        lock.unlock()
    }

    func privateKey(user: String, host: String) -> Data? {
        lock.lock()
        let provider = pemProvider
        lock.unlock()
        guard let pem = provider?(user, host), let data = pem.data(using: .utf8) else {
            return nil
        }
        return data
    }

    private final class PromptWaitBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var result = false

        func complete(_ trusted: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return false }
            result = trusted
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var trustedResult: Bool {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    func checkHostKey(host: String, port: UInt16, fingerprintSha256B64: String) -> Bool {
        let fingerprint = RemoteKnownHostsStore.normalizedFingerprint(fingerprintSha256B64)
        lock.lock()
        let store = knownHosts
        let handler = promptHandler
        let canceller = promptCanceller
        lock.unlock()

        if let pin = store.pin(host: host, port: Int(port)) {
            // Pinned endpoint: accept the exact pinned key; a changed key
            // is rejected fail-closed and never silently re-pinned.
            return RemoteKnownHostsStore.normalizedFingerprint(pin.fingerprint) == fingerprint
        }
        guard let handler else { return false }

        let channelID = UUID()
        let semaphore = DispatchSemaphore(value: 0)
        let box = PromptWaitBox()
        Task {
            let trusted = await handler(host, port, fingerprint, "ssh-host-key", channelID)
            if trusted {
                if box.complete(true) {
                    _ = store.record(
                        fingerprint: fingerprint,
                        keyType: "ssh-host-key",
                        host: host,
                        port: Int(port))
                }
            } else {
                _ = box.complete(false)
            }
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + promptTimeout) == .timedOut {
            box.cancel()
            canceller?(channelID)
            return false
        }
        return box.trustedResult
    }
}
