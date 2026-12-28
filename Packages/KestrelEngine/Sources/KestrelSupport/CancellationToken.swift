import Foundation

/// The one cooperative cancellation token for all of KestrelEngine
/// (search, git, syntax, and future Blood kernels).
///
/// Contract:
/// - References and `clone()`s share a single flag: cancelling through
///   any handle is visible through every handle.
/// - `cancel()` is idempotent and thread-safe; once cancelled a token
///   never becomes un-cancelled.
/// - Cancellation is cooperative: work polls `isCancelled` between
///   chunks and stops itself. Nothing is interrupted mid-operation.
///
/// `@unchecked Sendable` is confined to this type: every Swift access
/// to `state.word` is serialized by `lock`. The one deliberate
/// exception is the native flag word exposed for Blood FFI (see
/// `withNativeFlag` and `docs/blood-cancellation.md`), which is a
/// single aligned word read atomically by the kernel while Swift
/// writes it under the lock.
public final class CancellationToken: @unchecked Sendable {
    private final class State {
        // Raw allocated storage (not a Swift property) so the address
        // is stable for the token's lifetime and can be handed across
        // FFI without holding Swift exclusive access to it.
        let word: UnsafeMutablePointer<UInt32> = {
            let pointer = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
            pointer.initialize(to: 0)
            return pointer
        }()

        deinit {
            word.deinitialize(count: 1)
            word.deallocate()
        }
    }

    private let lock = NSLock()
    private let state = State()

    public init() {}

    /// A fresh handle sharing this flag (identical to assigning `self`).
    public func clone() -> CancellationToken { self }

    /// Cancels all work sharing this token. Idempotent.
    public func cancel() {
        lock.lock()
        state.word.pointee = 1
        lock.unlock()
    }

    /// Whether `cancel()` has been called on this token or a clone.
    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.word.pointee != 0
    }

    /// Runs `body` with a pointer to this token's native flag word
    /// (`0` = running, non-zero = cancelled), for passing across the
    /// Blood FFI seam. The pointer is valid only for the duration of
    /// `body`; the caller must keep the token alive (and must not
    /// hold the token's lock) while an FFI call using it is in
    /// flight. See `docs/blood-cancellation.md`.
    public func withNativeFlag<T>(
        _ body: (UnsafeMutablePointer<UInt32>) -> T
    ) -> T {
        body(state.word)
    }
}
