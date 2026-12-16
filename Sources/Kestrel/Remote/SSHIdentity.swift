import Foundation

/// Non-secret metadata for an SSH identity known to the app.
///
/// The private key itself is never stored here — it lives only in the
/// Keychain (see `KeychainSSHKeyStore`). Everything in this struct is
/// safe to persist in `UserDefaults` and to show in the UI: the public
/// key line and fingerprint are public by design.
struct SSHKeyMetadata: Codable, Identifiable, Hashable {
    let id: UUID
    var label: String
    /// Key algorithm family, e.g. `"ed25519"`.
    var kind: String
    /// SHA-256 fingerprint (base64, no padding) of the public key.
    var fingerprint: String
    /// Full `authorized_keys` line (`ssh-ed25519 AAAA... [comment]`).
    var publicKey: String
    var createdAt: Date

    /// Short display fingerprint, as `ssh-keygen -lf` prints it.
    var displayFingerprint: String { "SHA256:\(fingerprint)" }
}

/// Errors from the SSH key store.
enum SSHKeyStoreError: Error, LocalizedError {
    case keychain(OSStatus)
    case notFound

    var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "Keychain error (\(status)). The key was not saved."
        case .notFound:
            return "That key could not be found in the Keychain."
        }
    }
}

/// Storage for SSH private keys. Production uses the iOS Keychain;
/// tests and previews can substitute an in-memory implementation.
protocol SSHKeyStoring {
    /// Saves OpenSSH PEM private-key text for an identity.
    func savePrivateKey(_ pem: String, id: UUID) throws
    /// Loads OpenSSH PEM private-key text, or `nil` if none is stored.
    func loadPrivateKey(id: UUID) throws -> String?
    /// Deletes the private key, if present.
    func deletePrivateKey(id: UUID) throws
}

/// Keychain-backed `SSHKeyStoring`.
///
/// Items use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and are
/// explicitly non-synchronizable, so private keys never enter iCloud
/// Keychain sync and never leave this iPad. There is deliberately no
/// option to sync them: sharing a signing key between devices defeats
/// per-device revocation.
final class KeychainSSHKeyStore: SSHKeyStoring {
    private let service: String

    init(service: String = "com.willcraig.kestrel.ssh-identity") {
        self.service = service
    }

    func savePrivateKey(_ pem: String, id: UUID) throws {
        let data = Data(pem.utf8)
        var query = baseQuery(id: id)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        // Stay non-synchronizable (`kSecAttrSynchronizable` defaults to
        // false). The Scratchpad's CloudDocuments entitlement must not
        // start syncing private keys. Naming the attribute at all fails
        // with errSecMissingEntitlement (-34018) unless the signed
        // profile grants iCloud, so it stays omitted — equivalent to
        // false — rather than set explicitly.
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(baseQuery(id: id) as CFDictionary, update as CFDictionary)
            guard updateStatus == errSecSuccess else { throw SSHKeyStoreError.keychain(updateStatus) }
        } else if status != errSecSuccess {
            throw SSHKeyStoreError.keychain(status)
        }
    }

    func loadPrivateKey(id: UUID) throws -> String? {
        var query = baseQuery(id: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SSHKeyStoreError.keychain(status) }
        guard let data = item as? Data, let pem = String(data: data, encoding: .utf8) else {
            throw SSHKeyStoreError.keychain(errSecDecode)
        }
        return pem
    }

    func deletePrivateKey(id: UUID) throws {
        let status = SecItemDelete(baseQuery(id: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SSHKeyStoreError.keychain(status)
        }
    }

    private func baseQuery(id: UUID) -> [String: Any] {
        // No kSecAttrSynchronizable (see savePrivateKey): omitted means
        // false, so private keys never enter iCloud Keychain sync, including
        // after the Scratchpad CloudDocuments entitlement is present.
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }
}
