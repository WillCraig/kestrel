import Foundation
import os

/// Signpost intervals that make up a cold/warm launch (issue #9).
///
/// Names are the `os_signpost` interval names in the
/// `com.willcraig.kestrel` / `Launch` category, so a trace captured in
/// Instruments (Points of Interest) shows exactly these four spans.
public enum LaunchInterval: String, CaseIterable {
    /// Process start → first editable frame. This is the number the
    /// startup budget gates (cold < 400 ms, warm < 150 ms).
    case launch = "Launch"
    /// Creation of the kestrel-core buffer (`kestrel_buffer_new`),
    /// measured inside `EngineBuffer` on first use — not at launch.
    case coreInit = "CoreInit"
    /// Window creation → first Metal frame actually rendered.
    case firstFrame = "FirstFrame"
    /// Scene-state decode + apply (`restoreIfNeeded`), i.e. getting
    /// the user's previous files/selection back.
    case sessionRestore = "SessionRestore"
}

/// Immutable record of the launch intervals completed so far.
/// Durations are milliseconds because the budget is stated in ms.
public struct LaunchSnapshot: Equatable {
    /// Completed interval durations in milliseconds, keyed by interval.
    public let durationsMilliseconds: [LaunchInterval: Double]

    public init(durationsMilliseconds: [LaunchInterval: Double] = [:]) {
        self.durationsMilliseconds = durationsMilliseconds
    }

    /// Duration of one interval, or nil if it never completed.
    public func durationMilliseconds(for interval: LaunchInterval) -> Double? {
        durationsMilliseconds[interval]
    }

    /// Whole launch (process start → first frame). Falls back to the
    /// first-frame span when `.launch` was never explicitly begun.
    public var totalLaunchMilliseconds: Double? {
        durationsMilliseconds[.launch] ?? durationsMilliseconds[.firstFrame]
    }
}

/// Records launch signpost intervals and the durations behind them
/// (issue #9). Every interval is emitted as an `os_signpost` interval
/// (subsystem `com.willcraig.kestrel`, category `Launch`) for
/// Instruments, and mirrored into an in-memory `LaunchSnapshot` so
/// the startup budget can be evaluated in-process and in unit tests.
///
/// The first completed duration for an interval wins: with several
/// windows/scenes, launch numbers describe the *first* window, not
/// whichever scene happened to finish last.
///
/// Thread-safe (signposts and the deferred-startup trigger can be
/// reached from `CADisplayLink` callbacks); the clock is injectable
/// so tests drive durations deterministically.
public final class LaunchProfiler {
    /// Process-wide profiler, created on first access. Its creation
    /// time is the origin for `.launch` when `begin(.launch)` was
    /// never called explicitly.
    public static let shared = LaunchProfiler()

    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "Launch")
    private let logger = Logger(
        subsystem: "com.willcraig.kestrel", category: "Launch")
    private let nowNanoseconds: () -> UInt64
    private let lock = NSLock()

    private var processStartNanoseconds: UInt64
    private var activeStarts: [LaunchInterval: UInt64] = [:]
    private var activeStates: [LaunchInterval: OSSignpostIntervalState] = [:]
    private var recorded: [LaunchInterval: Double] = [:]
    private var firstFrameHandlers: [() -> Void] = []
    private var didMarkFirstFrame = false

    /// - Parameter nowNanoseconds: monotonic clock. Injectable for tests.
    public init(nowNanoseconds: @escaping () -> UInt64 = {
        DispatchTime.now().uptimeNanoseconds
    }) {
        self.nowNanoseconds = nowNanoseconds
        self.processStartNanoseconds = nowNanoseconds()
    }

    /// Millisecond duration recorded for an interval, if completed.
    public func durationMilliseconds(for interval: LaunchInterval) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return recorded[interval]
    }

    public var snapshot: LaunchSnapshot {
        lock.lock(); defer { lock.unlock() }
        return LaunchSnapshot(durationsMilliseconds: recorded)
    }

    public var hasMarkedFirstFrame: Bool {
        lock.lock(); defer { lock.unlock() }
        return didMarkFirstFrame
    }

    /// Begins a signpost interval. A second `begin` for an interval
    /// that is already running (or already recorded) is ignored, so
    /// extra windows cannot restart the launch clock.
    public func begin(_ interval: LaunchInterval) {
        lock.lock()
        guard activeStarts[interval] == nil, recorded[interval] == nil else {
            lock.unlock()
            return
        }
        let start = nowNanoseconds()
        activeStarts[interval] = start
        let state = signposter.beginInterval(signpostName(for: interval))
        activeStates[interval] = state
        lock.unlock()
    }

    /// Ends a begun interval and records its duration. Ending an
    /// interval that was never begun (or already recorded) is a no-op.
    public func end(_ interval: LaunchInterval) {
        lock.lock()
        guard let start = activeStarts.removeValue(forKey: interval),
              let state = activeStates.removeValue(forKey: interval)
        else {
            lock.unlock()
            return
        }
        let duration = milliseconds(from: start, to: nowNanoseconds())
        if recorded[interval] == nil {
            recorded[interval] = duration
        }
        lock.unlock()
        signposter.endInterval(signpostName(for: interval), state)
    }

    /// Runs `body` inside a signpost interval and records it.
    @discardableResult
    public func withInterval<T>(_ interval: LaunchInterval, _ body: () throws -> T) rethrows -> T {
        begin(interval)
        defer { end(interval) }
        return try body()
    }

    /// Marks the first editable frame: ends `.launch` (from process
    /// start if never begun) and `.firstFrame`, logs the launch
    /// numbers once, and fires handlers registered via
    /// `whenFirstFrameReady`. Idempotent — later calls are no-ops.
    public func markFirstFrame() {
        lock.lock()
        guard !didMarkFirstFrame else {
            lock.unlock()
            return
        }
        didMarkFirstFrame = true
        let handlers = firstFrameHandlers
        firstFrameHandlers = []
        // Implicit starts: launch counts from process start, and the
        // first-frame span counts from process start too unless the
        // window already began it explicitly.
        if activeStarts[.launch] == nil, recorded[.launch] == nil {
            activeStarts[.launch] = processStartNanoseconds
            activeStates[.launch] = signposter.beginInterval(signpostName(for: .launch))
        }
        if activeStarts[.firstFrame] == nil, recorded[.firstFrame] == nil {
            activeStarts[.firstFrame] = processStartNanoseconds
            activeStates[.firstFrame] = signposter.beginInterval(signpostName(for: .firstFrame))
        }
        lock.unlock()

        end(.firstFrame)
        end(.launch)

        let snapshot = self.snapshot
        logger.info(
            "launch complete: total=\(snapshot.totalLaunchMilliseconds ?? -1, privacy: .public)ms coreInit=\(snapshot.durationMilliseconds(for: .coreInit) ?? -1, privacy: .public)ms firstFrame=\(snapshot.durationMilliseconds(for: .firstFrame) ?? -1, privacy: .public)ms sessionRestore=\(snapshot.durationMilliseconds(for: .sessionRestore) ?? -1, privacy: .public)ms")
        for handler in handlers {
            handler()
        }
    }

    /// Runs `handler` once the first frame lands, or immediately if
    /// it already has. Handlers fire synchronously on the caller's
    /// thread; callers needing a specific queue dispatch themselves.
    public func whenFirstFrameReady(_ handler: @escaping () -> Void) {
        lock.lock()
        if didMarkFirstFrame {
            lock.unlock()
            handler()
            return
        }
        firstFrameHandlers.append(handler)
        lock.unlock()
    }

    /// Signpost interval names must be static strings, so the enum
    /// case is mapped here in one exhaustive switch.
    private func signpostName(for interval: LaunchInterval) -> StaticString {
        switch interval {
        case .launch: return "Launch"
        case .coreInit: return "CoreInit"
        case .firstFrame: return "FirstFrame"
        case .sessionRestore: return "SessionRestore"
        }
    }

    private func milliseconds(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        return Double(end - start) / 1_000_000
    }
}
