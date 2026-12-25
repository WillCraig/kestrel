import Foundation
import os

/// Runs startup work that the first frame does not need, after the
/// first frame (issue #9: "lazy init of anything not needed for
/// first frame").
///
/// Tasks are registered with a priority (lower runs first, ties keep
/// registration order) and held until `runDeferredTasks()` — called
/// when `LaunchProfiler` marks the first frame, with a safety call
/// from the first window shortly after appear so a window with no
/// Metal surface can never strand them. Running is idempotent;
/// tasks registered afterwards run immediately.
///
/// Each task runs inside its own signpost (category `Launch`,
/// name `DeferredTask`) so Instruments shows what the deferral
/// bought. Not thread-safe: register/run from the main thread,
/// matching `MemoryWatchdog` and `EngineBuffer`.
public final class DeferredStartupTasks {
    /// Process-wide scheduler used by the app launch path.
    public static let shared = DeferredStartupTasks()

    private struct Task {
        let name: String
        let priority: Int
        let sequence: Int
        let work: () -> Void
    }

    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "Launch")
    private var pending: [Task] = []
    private var nextSequence = 0
    public private(set) var hasRun = false

    public init() {}

    /// Number of tasks waiting for the first frame.
    public var pendingCount: Int { pending.count }

    /// Names of pending tasks, in the order they will run.
    public var pendingNames: [String] {
        ordered(pending).map(\.name)
    }

    /// Registers work for after the first frame. If the deferred
    /// phase already ran, `work` executes synchronously now.
    public func register(name: String, priority: Int = 0, work: @escaping () -> Void) {
        if hasRun {
            runTask(name: name, work: work)
            return
        }
        pending.append(Task(name: name, priority: priority, sequence: nextSequence, work: work))
        nextSequence += 1
    }

    /// Runs every pending task in priority order. Safe to call any
    /// number of times; only the first call runs tasks.
    public func runDeferredTasks() {
        guard !hasRun else { return }
        hasRun = true
        let tasks = ordered(pending)
        pending = []
        for task in tasks {
            runTask(name: task.name, work: task.work)
        }
    }

    /// Hooks this scheduler to `profiler`: deferred tasks run when
    /// the profiler marks the first frame (immediately if it already
    /// has). Call once at launch; the safety `runDeferredTasks()`
    /// call from the window covers scenes where no frame is marked.
    public func runWhenFirstFrameReady(profiler: LaunchProfiler = .shared) {
        profiler.whenFirstFrameReady { [weak self] in
            self?.runDeferredTasks()
        }
    }

    private func ordered(_ tasks: [Task]) -> [Task] {
        tasks.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.sequence < rhs.sequence
        }
    }

    private func runTask(name: String, work: () -> Void) {
        let label = signpostName(forTask: name)
        let state = signposter.beginInterval(label)
        work()
        signposter.endInterval(label, state)
    }

    /// Signpost interval names must be static strings, so known
    /// tasks map to their own span; unknown names share one span.
    private func signpostName(forTask name: String) -> StaticString {
        switch name {
        case "RestoreWorkspace": return "DeferredTask:RestoreWorkspace"
        case "StartMemoryWatchdog": return "DeferredTask:StartMemoryWatchdog"
        default: return "DeferredTask"
        }
    }
}
