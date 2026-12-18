import Foundation

/// One pinned SSH host key: a host-public-key fingerprint recorded
/// when the user trusted an unknown host (design §2.5/§2.6).
/// Fingerprints are public values — the SHA256 (base64, no padding,
/// no `SHA256:` prefix) exactly as shown in the trust prompt.
struct RemoteHostKeyPin: Codable, Equatable {
    var fingerprint: String
    var keyType: String
    var firstSeenAt: Date
}

/// Swift-owned known-hosts pin store (wave 2B, design §2.6).
///
/// Deliberately separate from `RemoteHost`'s Codable persistence
/// (`kestrel.remote.hosts.v1`): pins live under their own
/// `UserDefaults` key (`kestrel.remote.knownHosts.v1`, mapping
/// `"host:port"` → pin), so adding pins never changes the host
/// JSON every existing install already stores, and an absent key
/// simply means "no pins yet" — the safe first-use default.
///
/// Pins are integrity data against a changed host key, not secrets:
/// anyone able to rewrite this app's defaults on an unlocked device
/// already owns the Keychain identities. `UserDefaults` storage is
/// the deliberate trade-off (see design §2.6); forgetting a pin is
/// the explicit recovery path for a changed key and never touches
/// the host's identity key.
///
/// Thread-safe: the SSH shim reads pins on its channel queue, the
/// prompt coordinator writes them on the main actor, and Remote
/// Hosts forgets them from the settings UI.
final class RemoteKnownHostsStore {
    static let defaultsKey = "kestrel.remote.knownHosts.v1"

    private let defaults: UserDefaults
    /// Defaults key this store persists under. Remote hosts use
    /// `defaultsKey`; git remotes use a separate namespace
    /// (`GitAuthContext.gitKnownHostsDefaultsKey`) so the two
    /// subsystems never share a stale in-memory pin cache.
    private let storageKey: String
    private let lock = NSLock()
    /// Serializes read-modify-write persistence across store instances
    /// in this process (one per editor window), so two windows pinning
    /// different hosts cannot drop each other's pin.
    private static let persistenceLock = NSLock()
    private var pinsByKey: [String: RemoteHostKeyPin] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storageKey = Self.defaultsKey
        reloadLocked()
    }

    /// Creates a pin store under an explicit defaults key (used by
    /// the git transport's known-hosts store).
    init(defaults: UserDefaults, defaultsKey: String) {
        self.defaults = defaults
        self.storageKey = defaultsKey
        reloadLocked()
    }

    /// Store key for one endpoint: the SSH host and port (the pin
    /// is per-endpoint — the same host on a different port is a
    /// different SSH identity, as in OpenSSH known_hosts).
    static func key(host: String, port: Int) -> String {
        "\(host):\(port)"
    }

    /// Normalizes a fingerprint for stored comparison: trims an
    /// optional `SHA256:` prefix and `=` padding (the forms
    /// `ssh-keygen -lf` and the core both produce).
    static func normalizedFingerprint(_ fingerprint: String) -> String {
        var value = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("SHA256:") {
            value = String(value.dropFirst("SHA256:".count))
        }
        while value.hasSuffix("=") {
            value = String(value.dropLast())
        }
        return value
    }

    /// The pin recorded for an endpoint, if the user trusted it.
    func pin(host: String, port: Int) -> RemoteHostKeyPin? {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        return pinsByKey[Self.key(host: host, port: port)]
    }

    /// Records (or replaces) the pin for an endpoint. Re-recording
    /// the same fingerprint keeps the original `firstSeenAt`;
    /// recording after a Forget starts a fresh first-seen date.
    @discardableResult
    func record(fingerprint: String, keyType: String, host: String, port: Int) -> RemoteHostKeyPin {
        let normalized = Self.normalizedFingerprint(fingerprint)
        lock.lock()
        defer { lock.unlock() }
        Self.persistenceLock.lock()
        defer { Self.persistenceLock.unlock() }
        reloadLocked()
        let key = Self.key(host: host, port: port)
        if let existing = pinsByKey[key], existing.fingerprint == normalized {
            return existing
        }
        let pin = RemoteHostKeyPin(
            fingerprint: normalized,
            keyType: keyType,
            firstSeenAt: Date())
        pinsByKey[key] = pin
        persistLocked()
        return pin
    }

    /// Removes the pin for an endpoint (the explicit changed-key
    /// recovery). The next SSH connection takes the first-use
    /// prompt path again.
    func forget(host: String, port: Int) {
        lock.lock()
        defer { lock.unlock() }
        Self.persistenceLock.lock()
        defer { Self.persistenceLock.unlock() }
        reloadLocked()
        pinsByKey.removeValue(forKey: Self.key(host: host, port: port))
        persistLocked()
    }

    /// Every recorded pin, keyed by `"host:port"` (settings UI).
    var allPins: [String: RemoteHostKeyPin] {
        lock.lock()
        defer { lock.unlock() }
        reloadLocked()
        return pinsByKey
    }

    // MARK: - Persistence

    /// Re-reads the persisted pins under the lock. Called before every
    /// read and write so separate store instances over the same
    /// defaults (one editor window each) never decide on a stale
    /// snapshot: a pin recorded in one window is a hard changed-key
    /// failure in another, never a fresh first-use prompt that could
    /// overwrite it.
    private func reloadLocked() {
        guard let data = defaults.data(forKey: storageKey) else {
            pinsByKey = [:]
            return
        }
        // A corrupt pins blob decodes as an empty store: the safe
        // direction (first-use prompting), never silent trust. The
        // next recorded pin overwrites the blob.
        pinsByKey = (try? JSONDecoder().decode([String: RemoteHostKeyPin].self, from: data)) ?? [:]
    }

    private func persistLocked() {
        if let data = try? JSONEncoder().encode(pinsByKey) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
