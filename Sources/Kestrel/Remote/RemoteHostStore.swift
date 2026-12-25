import Foundation

/// Errors surfaced by ``RemoteHostStore`` to the settings UI.
enum RemoteStoreError: Error, LocalizedError {
    case validation([String])
    case keyInUse(hostNames: [String])
    case keyNotFound

    var errorDescription: String? {
        switch self {
        case .validation(let messages):
            return messages.joined(separator: "\n")
        case .keyInUse(let hostNames):
            return "This key is used by: \(hostNames.joined(separator: ", ")). Reassign those hosts to another key before deleting it."
        case .keyNotFound:
            return "That SSH key no longer exists."
        }
    }
}

/// Observable store for remote hosts and SSH identity metadata.
///
/// Hosts and key *metadata* (labels, public keys, fingerprints) persist
/// as JSON in `UserDefaults`. Private keys never touch `UserDefaults`:
/// they are written only to the Keychain via ``SSHKeyStoring`` and are
/// loaded on demand (for the future core connection test) through
/// ``loadPrivateKeyPEM(for:)`` / ``loadPrivateKeyPEM(id:)``.
@MainActor
final class RemoteHostStore: ObservableObject {
    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var keys: [SSHKeyMetadata] = []
    /// Set when persisted data could not be decoded; the UI shows an
    /// error banner instead of silently pretending nothing is configured.
    @Published private(set) var loadError: String?

    private let defaults: UserDefaults
    private let keyStore: SSHKeyStoring
    private let tokenStore: RemoteTokenStoring

    /// Known-hosts pins (wave 2B): a separate store with its own
    /// defaults key, deliberately not folded into `RemoteHost`
    /// Codable (design §2.6). Defaults to a store over the same
    /// defaults suite so hosts and pins persist side by side.
    let knownHostsStore: RemoteKnownHostsStore

    private static let hostsKey = "kestrel.remote.hosts.v1"
    private static let keysKey = "kestrel.remote.keys.v1"

    private var didLoadPersistedMetadata = false

    /// Whether persisted hosts/keys have been loaded from defaults.
    var isLoaded: Bool { didLoadPersistedMetadata }

    /// - Parameter deferLoadUntilNeeded: when true, the JSON decode
    ///   of persisted hosts/keys is postponed until `ensureLoaded()`
    ///   (issue #9: every editor window creates a store, but only the
    ///   Remote Hosts screen needs the data before the first frame).
    ///   Defaults to loading eagerly, preserving existing behaviour.
    init(
        defaults: UserDefaults = .standard,
        keyStore: SSHKeyStoring = KeychainSSHKeyStore(),
        tokenStore: RemoteTokenStoring = KeychainRemoteTokenStore(),
        knownHostsStore: RemoteKnownHostsStore? = nil,
        deferLoadUntilNeeded: Bool = false
    ) {
        self.defaults = defaults
        self.keyStore = keyStore
        self.tokenStore = tokenStore
        self.knownHostsStore = knownHostsStore ?? RemoteKnownHostsStore(defaults: defaults)
        if !deferLoadUntilNeeded {
            ensureLoaded()
        }
    }

    /// Loads persisted hosts/keys exactly once. Every public entry
    /// point calls this first, so deferred stores are correct from
    /// any call site; the settings view also calls it on appear.
    func ensureLoaded() {
        guard !didLoadPersistedMetadata else { return }
        didLoadPersistedMetadata = true
        load()
    }

    // MARK: - Metadata lookup

    func key(id: UUID?) -> SSHKeyMetadata? {
        ensureLoaded()
        guard let id else { return nil }
        return keys.first { $0.id == id }
    }

    /// `authorized_keys` line for an identity, for the copy-public-key UI.
    func publicKeyLine(id: UUID?) -> String? {
        key(id: id)?.publicKey
    }

    /// Loads the private key PEM from the Keychain for future wiring to
    /// the kestrel-core SSH client (`Identity::from_openssh`). Returns
    /// `nil` when the key is missing. Never log the returned value.
    func loadPrivateKeyPEM(id: UUID) throws -> String? {
        ensureLoaded()
        return try keyStore.loadPrivateKey(id: id)
    }

    func loadPrivateKeyPEM(for host: RemoteHost) throws -> String? {
        ensureLoaded()
        guard let keyID = host.keyID else { return nil }
        return try keyStore.loadPrivateKey(id: keyID)
    }

    /// Loads a host's SSH identity PEM for the carrier, off the main
    /// actor (the channel factories run on assorted queues). Like
    /// the token accessors below this is `nonisolated`: it reads
    /// only the host's `keyID` and the stateless key store, never
    /// published state. Returns nil for keyless hosts (plaintext
    /// TCP) and for a missing Keychain item (SSH then fails
    /// visibly — see `SSHRemoteFrameChannel`). Never log the value.
    nonisolated func sshPrivateKeyPEM(forKeyID id: UUID) -> String? {
        (try? keyStore.loadPrivateKey(id: id)) ?? nil
    }

    /// Loads a host's SSH identity PEM for the carrier, off the main
    /// actor (the channel factories run on assorted queues). Like
    /// the token accessors below this is `nonisolated`: it reads
    /// only the host's `keyID` and the stateless key store, never
    /// published state. Returns nil for keyless hosts (plaintext
    /// TCP) and for a missing Keychain item (SSH then fails
    /// visibly — see `SSHRemoteFrameChannel`). Never log the value.
    nonisolated func sshPrivateKeyPEM(for host: RemoteHost) -> String? {
        guard let keyID = host.keyID else { return nil }
        return (try? keyStore.loadPrivateKey(id: keyID)) ?? nil
    }

    // MARK: - Keys

    /// Generates a new Ed25519 identity on device and stores its private
    /// key in the Keychain. Returns the public metadata.
    @discardableResult
    func generateKey(label: String? = nil) throws -> SSHKeyMetadata {
        ensureLoaded()
        let name = cleanLabel(label) ?? "Kestrel key \(keys.count + 1)"
        let identity = Ed25519OpenSSH.generate(comment: "kestrel-\(name)")
        return try storeIdentity(identity, label: name)
    }

    /// Imports an unencrypted OpenSSH Ed25519 private key into the Keychain.
    @discardableResult
    func importKey(label: String? = nil, privateKeyPEM pem: String) throws -> SSHKeyMetadata {
        ensureLoaded()
        let identity = try Ed25519OpenSSH.parse(privateKeyPEM: pem)
        let name = cleanLabel(label) ?? "Imported key \(keys.count + 1)"
        return try storeIdentity(identity, label: name)
    }

    private func storeIdentity(_ identity: Ed25519Identity, label: String) throws -> SSHKeyMetadata {
        let metadata = SSHKeyMetadata(
            id: UUID(),
            label: label,
            kind: "ed25519",
            fingerprint: identity.fingerprint,
            publicKey: identity.publicKeyLine,
            createdAt: Date())
        try keyStore.savePrivateKey(identity.privateKeyPEM, id: metadata.id)
        keys.append(metadata)
        persist()
        return metadata
    }

    /// Deletes a key, refusing while any host still references it.
    func deleteKey(id: UUID) throws {
        ensureLoaded()
        let users = hosts.filter { $0.keyID == id }
        guard users.isEmpty else {
            throw RemoteStoreError.keyInUse(hostNames: users.map(\.displayName))
        }
        try keyStore.deletePrivateKey(id: id)
        keys.removeAll { $0.id == id }
        persist()
    }

    // MARK: - Daemon tokens (Keychain only, never persisted metadata)
    //
    // The token API is `nonisolated`: it touches no published state,
    // and the connect paths that need a host's token are not all on
    // the main actor (the task transport resolves it on its session
    // queue). The backing stores keep no mutable state of their own
    // (SecItem calls are thread-safe), so this is safe.

    /// The stored daemon token for a host, or `nil`. Never log it.
    nonisolated func daemonToken(for host: RemoteHost) -> String? {
        daemonToken(forHostID: host.id)
    }

    nonisolated func daemonToken(forHostID id: UUID) -> String? {
        (try? tokenStore.loadToken(id: id)) ?? nil
    }

    nonisolated func hasDaemonToken(for host: RemoteHost) -> Bool {
        daemonToken(for: host) != nil
    }

    /// Saves (or, for an empty value, clears) a host's daemon token.
    /// Values are normalized (paste artefacts trimmed) and must meet
    /// the daemon's startup floor or a validation error is thrown.
    nonisolated func setDaemonToken(_ token: String, for host: RemoteHost) throws {
        let normalized = RemoteDaemonToken.normalized(token)
        guard !normalized.isEmpty else {
            try tokenStore.deleteToken(id: host.id)
            return
        }
        guard RemoteDaemonToken.isAcceptable(normalized) else {
            throw RemoteStoreError.validation([
                "Daemon token is too short: use at least \(RemoteDaemonToken.minimumLength) characters (32 or more recommended), matching the host's KESTREL_REMOTE_TOKEN."
            ])
        }
        try tokenStore.saveToken(normalized, id: host.id)
    }

    /// Generates a fresh token for a host, stores it, and returns it
    /// (the caller copies it to the pasteboard for the host setup).
    /// Regenerating invalidates the previous token immediately.
    @discardableResult
    nonisolated func generateDaemonToken(for host: RemoteHost) throws -> String {
        let token = try RemoteDaemonToken.generate()
        try tokenStore.saveToken(token, id: host.id)
        return token
    }

    // MARK: - Hosts

    /// Validates and saves a host (insert or replace by `id`).
    func saveHost(_ host: RemoteHost) throws {
        ensureLoaded()
        let errors = RemoteHostValidation.errors(for: host)
        guard errors.isEmpty else { throw RemoteStoreError.validation(errors) }
        if let keyID = host.keyID, key(id: keyID) == nil {
            throw RemoteStoreError.keyNotFound
        }
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        persist()
    }

    func deleteHost(id: UUID) {
        ensureLoaded()
        hosts.removeAll { $0.id == id }
        // The host's daemon token dies with the host: leaving a
        // usable shared secret behind in the Keychain after the
        // settings that explain it are gone would be a leak.
        try? tokenStore.deleteToken(id: id)
        persist()
    }

    // MARK: - Persistence (metadata only, never private keys)

    private func load() {
        do {
            if let data = defaults.data(forKey: Self.hostsKey) {
                hosts = try JSONDecoder().decode([RemoteHost].self, from: data)
            }
            if let data = defaults.data(forKey: Self.keysKey) {
                keys = try JSONDecoder().decode([SSHKeyMetadata].self, from: data)
            }
        } catch {
            loadError = "Saved remote settings could not be read (\(error.localizedDescription)). Existing entries were left untouched."
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.hostsKey)
        }
        if let data = try? JSONEncoder().encode(keys) {
            defaults.set(data, forKey: Self.keysKey)
        }
    }

    private func cleanLabel(_ label: String?) -> String? {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
