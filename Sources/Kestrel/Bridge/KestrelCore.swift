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
/// Not thread-safe: use from a single thread (the main thread, per the
/// core's foreground contract in kestrel-core's ARCHITECTURE.md).
final class KestrelCore {
    private var buffer = kestrel_buffer_new()

    /// Version reported by the linked core (`kestrel_version`).
    var version: String {
        guard let versionPtr = kestrel_version() else { return "unknown" }
        return String(cString: versionPtr)
    }

    init() {}

    deinit {
        if let buffer {
            kestrel_buffer_free(buffer)
        }
    }

    /// Inserts `text` at `charIndex` (a character index, not a byte offset).
    /// Returns false without trapping on a missing buffer or an
    /// out-of-range index, mirroring `kestrel_buffer_insert`.
    @discardableResult
    func insert(_ text: String, atCharIndex charIndex: Int) -> Bool {
        guard let buffer, charIndex >= 0 else { return false }
        return text.withCString { kestrel_buffer_insert(buffer, charIndex, $0) }
    }

    /// Number of characters in the engine buffer.
    var characterCount: Int {
        guard let buffer else { return 0 }
        return kestrel_buffer_len_chars(buffer)
    }
}
