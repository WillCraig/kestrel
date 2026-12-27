import Foundation
import KestrelBuffer

/// Native Swift engine buffer for the editor shell (migrated off the
/// `kestrel_buffer_*` / `kestrel_version` C ABI).
///
/// The shell still owns the displayed string; this type owns the
/// `KestrelBuffer.Buffer` lifetime and reports its length. The buffer is created
/// lazily on first use (issue #9): constructing `KestrelCore` — which every
/// editor window does for the inspector's version label — must not pay buffer
/// allocation before the first frame. Creation is signposted as `.coreInit`.
///
/// Not thread-safe: use from a single thread (the main thread).
final class KestrelCore {
    private var bufferStorage: KestrelBuffer.Buffer?

    private var buffer: KestrelBuffer.Buffer {
        if let bufferStorage { return bufferStorage }
        let created = LaunchProfiler.shared.withInterval(.coreInit) {
            KestrelBuffer.Buffer()
        }
        bufferStorage = created
        return created
    }

    /// Whether the engine buffer backing storage has been created
    /// yet. False after init and after version-only use; true once
    /// `insert`/`characterCount` needed a buffer.
    var hasCreatedBuffer: Bool { bufferStorage != nil }

    /// Version reported for the inspector. Does not create the buffer.
    var version: String { "0.1.0-swift" }

    init() {}

    /// Inserts `text` at `charIndex` (a character index, not a byte offset).
    /// Returns false without trapping on an out-of-range index.
    @discardableResult
    func insert(_ text: String, atCharIndex charIndex: Int) -> Bool {
        guard charIndex >= 0 else { return false }
        var current = buffer
        guard charIndex <= current.lenChars else { return false }
        current.insert(at: charIndex, text)
        bufferStorage = current
        return true
    }

    /// Number of characters in the engine buffer.
    var characterCount: Int {
        buffer.lenChars
    }
}
