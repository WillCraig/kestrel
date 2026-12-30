import Foundation
import Security

/// Storage for per-host daemon tokens (the `--require-token` shared
/// secret; see README "Remote workspaces" / security posture).
///
/// The token is a secret, so — unlike host metadata — it never
/// touches `UserDefaults` and is never part of the Codable
/// `RemoteHost` record: it lives only in the Keychain, keyed by host
/// UUID, under its own service. Production uses the iOS Keychain;
/// tests substitute an in-memory implementation.
/// `Sendable` because `RemoteHostStore`'s token accessors are
/// `nonisolated` (the task transport resolves tokens off the main
/// actor): conformers keep no mutable unsynchronized state
/// (SecItem calls are thread-safe).
protocol RemoteTokenStoring: AnyObject, Sendable {
    /// Saves the daemon token for one host.
    func saveToken(_ token: String, id: UUID) throws
    /// Loads the daemon token for a host, or `nil` if none is stored.
    func loadToken(id: UUID) throws -> String?
    /// Deletes the daemon token for a host, if present.
    func deleteToken(id: UUID) throws
}

/// Errors from the daemon-token key store.
enum RemoteTokenStoreError: Error, LocalizedError {
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "Keychain error (\(status)). The daemon token was not saved."
        }
    }
}

/// Token shape rules shared by the store, the host form, and tests.
/// The daemon enforces the same floor at startup (exit 2 below
/// [`minimumLength`]); the shell refuses to save a shorter token so
/// the mismatch surfaces at entry time, not at connect time.
enum RemoteDaemonToken {
    /// Shortest accepted token, matching the daemon's startup floor.
    static let minimumLength = 16
    /// Length of a shell-generated token (base64 of 32 random bytes
    /// is 44 characters, padding included).
    static let generatedByteCount = 32

    /// Trims pasteboard/form whitespace and newlines. A token pasted
    /// from a terminal or a `Copy Token` action routinely carries a
    /// trailing newline, which would otherwise become part of the
    /// secret (and guarantee a mismatch).
    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `normalized` is long enough to save.
    static func isAcceptable(_ token: String) -> Bool {
        normalized(token).count >= minimumLength
    }

    /// Generates a fresh token: 32 cryptographically random bytes,
    /// base64-encoded. Throws (rather than returning a weak token)
    /// if the system random source fails.
    static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: generatedByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw RemoteTokenStoreError.keychain(status)
        }
        return Data(bytes).base64EncodedString()
    }
}

/// Keychain-backed `RemoteTokenStoring`.
///
/// Items use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and are
/// explicitly non-synchronizable: a per-host daemon token never enters
/// iCloud Keychain sync and never leaves this iPad.
final class KeychainRemoteTokenStore: RemoteTokenStoring {
    private let service: String

    init(service: String = "com.willcraig.kestrel.remote-token") {
        self.service = service
    }

    func saveToken(_ token: String, id: UUID) throws {
        let data = Data(token.utf8)
        var query = baseQuery(id: id)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        // Deliberately no kSecAttrSynchronizable: omitted means false,
        // so daemon tokens stay off iCloud Keychain even with the
        // Scratchpad CloudDocuments entitlement. Naming the attribute
        // fails with errSecMissingEntitlement until the signed profile
        // grants iCloud.
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(
                baseQuery(id: id) as CFDictionary, update as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw RemoteTokenStoreError.keychain(updateStatus)
            }
        } else if status != errSecSuccess {
            throw RemoteTokenStoreError.keychain(status)
        }
    }

    func loadToken(id: UUID) throws -> String? {
        var query = baseQuery(id: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw RemoteTokenStoreError.keychain(status) }
        guard let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
            throw RemoteTokenStoreError.keychain(errSecDecode)
        }
        return token
    }

    func deleteToken(id: UUID) throws {
        let status = SecItemDelete(baseQuery(id: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RemoteTokenStoreError.keychain(status)
        }
    }

    private func baseQuery(id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }
}
