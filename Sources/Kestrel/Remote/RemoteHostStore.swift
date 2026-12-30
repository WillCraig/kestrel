import Foundation

/// Errors surfaced by ``RemoteHostStore`` to the settings UI.
enum RemoteStoreError: Error, LocalizedError {
    case validation([String])

    var errorDescription: String? {
        switch self {
        case .validation(let messages):
            return messages.joined(separator: "\n")
        }
    }
}

/// Observable store for remote hosts and their daemon tokens.
///
/// Host records persist as JSON in `UserDefaults`. Daemon tokens never
/// touch `UserDefaults`: they are written only to the Keychain via
/// ``RemoteTokenStoring``, keyed by host id, and loaded on demand by the
/// connect paths.
@MainActor
final class RemoteHostStore: ObservableObject {
    @Published private(set) var hosts: [RemoteHost] = []
    /// Set when persisted data could not be decoded; the UI shows an
    /// error banner instead of silently pretending nothing is configured.
    @Published private(set) var loadError: String?

    private let defaults: UserDefaults
    private let tokenStore: RemoteTokenStoring

    private static let hostsKey = "kestrel.remote.hosts.v1"

    private var didLoadPersistedMetadata = false

    /// Whether persisted hosts have been loaded from defaults.
    var isLoaded: Bool { didLoadPersistedMetadata }

    /// - Parameter deferLoadUntilNeeded: when true, the JSON decode
    ///   of persisted hosts is postponed until `ensureLoaded()`
    ///   (issue #9: every editor window creates a store, but only the
    ///   Remote Hosts screen needs the data before the first frame).
    ///   Defaults to loading eagerly, preserving existing behaviour.
    init(
        defaults: UserDefaults = .standard,
        tokenStore: RemoteTokenStoring = KeychainRemoteTokenStore(),
        deferLoadUntilNeeded: Bool = false
    ) {
        self.defaults = defaults
        self.tokenStore = tokenStore
        if !deferLoadUntilNeeded {
            ensureLoaded()
        }
    }

    /// Loads persisted hosts exactly once. Every public entry point
    /// calls this first, so deferred stores are correct from any call
    /// site; the settings view also calls it on appear.
    func ensureLoaded() {
        guard !didLoadPersistedMetadata else { return }
        didLoadPersistedMetadata = true
        load()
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

    // MARK: - Persistence (metadata only, never tokens)

    private func load() {
        do {
            if let data = defaults.data(forKey: Self.hostsKey) {
                hosts = try JSONDecoder().decode([RemoteHost].self, from: data)
            }
        } catch {
            loadError =
                "Saved remote settings could not be read (\(error.localizedDescription)). Existing entries were left untouched."
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.hostsKey)
        }
    }
}
