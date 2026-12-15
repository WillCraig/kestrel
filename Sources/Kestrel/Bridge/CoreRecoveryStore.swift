import Foundation
import KestrelCore

/// One crash-recovery entry as listed by core
/// (`kestrel_recovery_list`, issue #451): the JSON objects carry
/// `id`, `key`, `target_path`, `saved_at_ms`, `payload_len`,
/// `payload_hash`, `saved_fingerprint` (string or null) and
/// `differs_from_target`. Entries are oldest first; corrupt
/// entries are skipped by core.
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

/// Swift bridge to kestrel-core's crash-recovery swap store
/// (`kestrel_recovery_save` / `_list` / `_restore` / `_discard`,
/// core #451; issue #50).
///
/// The shell owns the flow core prescribes: debounced saves while
/// a buffer is dirty, a list on launch whose entries are restore
/// candidates, restore feeding the buffer text back into a
/// document, and discard after a successful explicit save or a
/// declined restore. Every call is stateless in core (the
/// directory is an argument; the store is created per call), so
/// this type is just the directory plus the C plumbing — every
/// `KestrelString` out-parameter is copied into Swift storage and
/// released exactly once with `kestrel_string_free`.
///
/// Not thread-safe beyond core's own atomic entry writes: call
/// from the main thread like the rest of the bridge.
public final class CoreRecoveryStore {
    /// Directory holding the entry files. Created by core on first
    /// save/list; also created lazily here so tests can point a
    /// manager at it.
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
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

    private var directoryPath: String { directory.path }

    /// Saves `payload` as the recovery entry for `key` (the
    /// document's path), recorded against `targetPath`, creating
    /// the directory when missing. Re-saving the same key
    /// overwrites the same entry in place. Returns the entry id
    /// (also derivable as `ContentHash.recoveryID(forKey:)`), or
    /// nil on failure.
    @discardableResult
    public func save(key: String, targetPath: String, payload: Data) -> String? {
        var outID = KestrelString(ptr: nil, len: 0)
        let bytes = [UInt8](payload)
        let status = directoryPath.withCString { dir in
            key.withCString { keyPtr in
                targetPath.withCString { targetPtr in
                    bytes.withUnsafeBufferPointer { buffer in
                        kestrel_recovery_save(
                            dir, keyPtr, targetPtr,
                            buffer.baseAddress, bytes.count, &outID)
                    }
                }
            }
        }
        guard kestrelStatusIsOk(status) else {
            _ = kestrel_string_free(&outID)
            return nil
        }
        return CoreTaskRunner.takeString(&outID)
    }

    /// All recovery entries under the directory, oldest first.
    /// A missing directory lists as empty (core creates it). Any
    /// failure — status, non-JSON, decode — reads as no entries:
    /// a broken store must never block launch.
    public func entries() -> [RecoveryEntry] {
        var outJSON = KestrelString(ptr: nil, len: 0)
        let status = directoryPath.withCString { dir in
            kestrel_recovery_list(dir, &outJSON)
        }
        guard kestrelStatusIsOk(status) else {
            _ = kestrel_string_free(&outJSON)
            return []
        }
        let json = CoreTaskRunner.takeString(&outJSON)
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(
                [RecoveryEntry].self, from: data)
        else { return [] }
        return decoded
    }

    /// The payload bytes for entry `id`, or nil when missing,
    /// corrupt (core verifies length + hash), or malformed.
    public func restore(id: String) -> Data? {
        var outBytes = KestrelString(ptr: nil, len: 0)
        let status = directoryPath.withCString { dir in
            id.withCString { idPtr in
                kestrel_recovery_restore(dir, idPtr, &outBytes)
            }
        }
        guard kestrelStatusIsOk(status) else {
            _ = kestrel_string_free(&outBytes)
            return nil
        }
        return CoreTaskRunner.takeData(&outBytes)
    }

    /// Discards entry `id`. Discarding a missing (well-formed) id
    /// succeeds — cleanup races between save/restore/discard are
    /// expected. Returns false only on a real failure.
    @discardableResult
    public func discard(id: String) -> Bool {
        let status = directoryPath.withCString { dir in
            id.withCString { idPtr in
                kestrel_recovery_discard(dir, idPtr)
            }
        }
        return kestrelStatusIsOk(status)
    }

    /// Discards the entry for `key` when one exists (the common
    /// cleanup after a buffer saves cleanly).
    @discardableResult
    public func discard(key: String) -> Bool {
        discard(id: ContentHash.recoveryID(forKey: key))
    }
}
