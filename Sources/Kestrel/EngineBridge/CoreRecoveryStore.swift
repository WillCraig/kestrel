import Foundation
import KestrelProject

/// One crash-recovery entry listed from the Swift recovery store: the
/// entry carries `id`, `key`, `target_path`, `saved_at_ms`, `payload_len`,
/// `payload_hash`, `saved_fingerprint` (string or null) and
/// `differs_from_target`. Entries are oldest first; corrupt entries are
/// skipped by the store.
public struct RecoveryEntry: Decodable, Equatable, Identifiable {
    public let id: String
    public let key: String
    public let targetPath: String
    public let savedAtMs: UInt64
    public let payloadLen: UInt64
    public let payloadHash: String
    public let savedFingerprint: String?
    public let differsFromTarget: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case key
        case targetPath = "target_path"
        case savedAtMs = "saved_at_ms"
        case payloadLen = "payload_len"
        case payloadHash = "payload_hash"
        case savedFingerprint = "saved_fingerprint"
        case differsFromTarget = "differs_from_target"
    }

    init(engineEntry: KestrelProject.RecoveryEntry) {
        self.id = engineEntry.id
        self.key = engineEntry.key
        self.targetPath = engineEntry.targetPath
        self.savedAtMs = engineEntry.savedAtMs
        self.payloadLen = engineEntry.payloadLen
        self.payloadHash = engineEntry.payloadHash
        self.savedFingerprint = engineEntry.savedFingerprint
        self.differsFromTarget = engineEntry.differsFromTarget
    }

    /// Save time as a `Date` (unix epoch milliseconds above).
    public var savedAt: Date {
        Date(timeIntervalSince1970: Double(savedAtMs) / 1000)
    }

    /// File name for prompts: the target's last path component,
    /// falling back to the key (untitled buffers record no target).
    public var displayName: String {
        let source = targetPath.isEmpty ? key : targetPath
        let name = (source as NSString).lastPathComponent
        return name.isEmpty ? source : name
    }
}

/// Crash-recovery swap store backed by `KestrelProject.RecoveryStore`
/// (format v3 write, v1-v3 read; identical on-disk `.kestrel-recovery`
/// files to the previous Rust bridge). The filesystem backend is rooted at
/// `/` so absolute `target_path` values resolve for `differs_from_target`
/// exactly as the Rust C ABI did.
///
/// The shell owns the flow: debounced saves while a buffer is dirty, a
/// list on launch whose entries are restore candidates, restore feeding the
/// buffer text back into a document, and discard after a successful
/// explicit save or a declined restore. Not thread-safe beyond the store's
/// own atomic entry writes: call from the main thread like the rest of the
/// window model.
public final class CoreRecoveryStore {
    /// Directory holding the entry files. Created on first save; also
    /// created lazily here so tests can point a manager at it.
    public let directory: URL
    private let store: RecoveryStore

    public init(directory: URL) {
        self.directory = directory
        let fs = try! LocalFs(root: "/")
        self.store = RecoveryStore(fs: fs, dir: directory.path)
    }

    /// The app's recovery directory:
    /// `Application Support/Kestrel/Recovery`. Falls back to a
    /// temporary directory if the support directory is somehow
    /// unavailable — recovery failing open beats failing launch.
    public static func defaultStore() -> CoreRecoveryStore {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return CoreRecoveryStore(
            directory: support
                .appendingPathComponent("Kestrel", isDirectory: true)
                .appendingPathComponent("Recovery", isDirectory: true))
    }

    /// Saves `payload` as the recovery entry for `key` (the document's
    /// path), recorded against `targetPath`, creating the directory when
    /// missing. Re-saving the same key overwrites the same entry in place.
    /// Returns the entry id (also derivable as
    /// `ContentHash.recoveryID(forKey:)`), or nil on failure.
    @discardableResult
    public func save(key: String, targetPath: String, payload: Data) -> String? {
        do {
            return try store.save(
                key: key, targetPath: targetPath, payload: [UInt8](payload),
                savedFingerprint: nil)
        } catch {
            return nil
        }
    }

    /// All recovery entries under the directory, oldest first.
    /// A missing directory lists as empty. Any failure reads as no
    /// entries: a broken store must never block launch.
    public func entries() -> [RecoveryEntry] {
        do {
            return try store.list().map(RecoveryEntry.init(engineEntry:))
        } catch {
            return []
        }
    }

    /// The payload bytes for entry `id`, or nil when missing, corrupt
    /// (verified length + hash), or malformed.
    public func restore(id: String) -> Data? {
        do {
            return Data(try store.restore(id))
        } catch {
            return nil
        }
    }

    /// Discards entry `id`. Discarding a missing (well-formed) id
    /// succeeds — cleanup races between save/restore/discard are
    /// expected. Returns false only on a real failure.
    @discardableResult
    public func discard(id: String) -> Bool {
        do {
            try store.discard(id)
            return true
        } catch {
            return false
        }
    }

    /// Discards the entry for `key` when one exists (the common
    /// cleanup after a buffer saves cleanly).
    @discardableResult
    public func discard(key: String) -> Bool {
        discard(id: ContentHash.recoveryID(forKey: key))
    }
}
