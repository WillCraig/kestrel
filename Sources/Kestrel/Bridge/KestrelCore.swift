import Foundation
import KestrelCore

/// Swift bridge to the kestrel-core C ABI (`kestrel.h` in
/// `Frameworks/KestrelCore.xcframework`; see
/// `scripts/build-core-xcframework.sh` for how it is produced).
///
/// Wraps the current C surface: `kestrel_version`, buffer create/free,
/// insert-at-char-index, and character count. The C ABI has no text
/// read-back or range edit yet, so the shell still owns the displayed
/// string while this type owns the engine buffer's lifetime and reports
/// its length.
///
/// The engine buffer is created lazily on first use (issue #9):
/// constructing `KestrelCore` — which every editor window does for
/// the inspector's version label — must not pay `kestrel_buffer_new`
/// before the first frame. Creation is signposted as `.coreInit`.
///
/// Not thread-safe: use from a single thread (the main thread, per the
/// core's foreground contract in kestrel-core's ARCHITECTURE.md).
final class KestrelCore {
    private var bufferStorage: OpaquePointer?

    /// The engine buffer, created (and signposted) on first access.
    private var buffer: OpaquePointer? {
        if let bufferStorage { return bufferStorage }
        let created = LaunchProfiler.shared.withInterval(.coreInit) {
            kestrel_buffer_new()
        }
        bufferStorage = created
        return created
    }

    /// Whether the engine buffer backing storage has been created
    /// yet. False after init and after version-only use; true once
    /// `insert`/`characterCount` needed a buffer.
    var hasCreatedBuffer: Bool { bufferStorage != nil }

    /// Version reported by the linked core (`kestrel_version`).
    /// Does not create the buffer.
    var version: String {
        guard let versionPtr = kestrel_version() else { return "unknown" }
        return String(cString: versionPtr)
    }

    init() {}

    deinit {
        if let bufferStorage {
            kestrel_buffer_free(bufferStorage)
        }
    }

    /// Inserts `text` at `charIndex` (a character index, not a byte offset).
    /// Returns false without trapping on a missing buffer or an
    /// out-of-range index, mirroring `kestrel_buffer_insert`.
    @discardableResult
    func insert(_ text: String, atCharIndex charIndex: Int) -> Bool {
        guard let buffer, charIndex >= 0 else { return false }
        // The current kestrel-core ABI reports a `KestrelStatus`
        // (`Ok` = 0) rather than a Bool; any non-Ok status leaves
        // the buffer unchanged, per the core contract.
        return text.withCString { kestrel_buffer_insert(buffer, charIndex, $0).rawValue == 0 }
    }

    /// Number of characters in the engine buffer.
    var characterCount: Int {
        guard let buffer else { return 0 }
        return kestrel_buffer_len_chars(buffer)
    }
}
