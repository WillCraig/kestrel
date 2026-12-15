import Foundation
import KestrelCore

/// Whether a core status is `KestrelStatus.Ok` (raw value 0; the
/// C enum imports without a named `.Ok` case in Swift).
func kestrelStatusIsOk(_ status: KestrelStatus) -> Bool {
    status.rawValue == 0
}

/// Swift bridge to the kestrel-core C ABI (`kestrel.h` in
/// `Frameworks/KestrelCore.xcframework`; see
/// `scripts/build-core-xcframework.sh` for how it is produced).
///
/// Wraps the current C surface: `kestrel_version`, buffer create/free,
/// insert-at-char-index, and character count. Since the pinned core
/// moved to `36fbc7f` (main's pin), `kestrel_buffer_insert` and
/// `kestrel_buffer_free` report a `KestrelStatus` instead of
/// bool/void; `insert` maps `.ok` back to the `Bool` its callers
/// already use, and every failure leaves the buffer unchanged (core
/// contract). The shell still owns the displayed string while this
/// type owns the engine buffer's lifetime and reports its length.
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
            _ = kestrel_buffer_free(bufferStorage)
        }
    }

    /// Inserts `text` at `charIndex` (a character index, not a byte offset).
    /// Returns false without trapping on a missing buffer or an
    /// out-of-range index, mirroring the insert export's
    /// `KestrelStatus` reporting (any non-`.ok` status is false).
    @discardableResult
    func insert(_ text: String, atCharIndex charIndex: Int) -> Bool {
        guard let buffer, charIndex >= 0 else { return false }
        // Length-prefixed bytes (core #373): text may contain
        // interior NULs, which the C-string insert would
        // truncate at. Ok maps to the Bool API callers use.
        let bytes = [UInt8](text.utf8)
        return bytes.withUnsafeBufferPointer { bufferPointer in
            kestrelStatusIsOk(kestrel_buffer_insert_bytes(
                buffer, charIndex, bufferPointer.baseAddress, bytes.count))
        }
    }

    /// Number of characters in the engine buffer.
    var characterCount: Int {
        guard let buffer else { return 0 }
        return kestrel_buffer_len_chars(buffer)
    }
}
