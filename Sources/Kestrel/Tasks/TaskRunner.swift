import Foundation

/// Task execution: builds the remote `Exec` request for an expanded
/// task, streams its output into the run panel, parses problems
/// live, and supports cancel + rerun-last (issue #25).
///
/// Swift mirror of `kestrel_tasks::run` + `run_session` in
/// kestrel-core (PR #187), on the §-pattern this app already uses
/// for the not-yet-exported C ABI surface (`RemoteConnectionTester`
/// is the same seam for SSH reachability): the runner, capture and
/// problem parsing are real and unit-tested here; the transport is
/// a protocol whose live implementation arrives when the core
/// exec/SSH client is linked through the C ABI. Until then
/// `PendingWireExecTransport` reports that honestly — it never
/// fakes a run.

/// Which output stream a chunk arrived on (mirrors the remote
/// protocol's `Stream`).
public enum TaskOutputStream: Equatable {
    case stdout
    case stderr
}

/// One environment entry on the wire, in sorted-key order (mirrors
/// `EnvEntry`).
public struct TaskEnvEntry: Equatable, Hashable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// The wire `Exec` request for one task run (mirrors
/// `Request::Exec`): program, args, resolved working directory and
/// environment. Tasks carry no stdin or deadline in the v1 file
/// format, so both are `nil`.
public struct RemoteExecRequest: Equatable {
    public var id: UInt64
    public var program: String
    public var args: [String]
    public var cwd: String?
    public var env: [TaskEnvEntry]
    public var stdin: String?
    public var timeoutMs: UInt64?

    public init(
        id: UInt64,
        program: String,
        args: [String],
        cwd: String?,
        env: [TaskEnvEntry],
        stdin: String? = nil,
        timeoutMs: UInt64? = nil
    ) {
        self.id = id
        self.program = program
        self.args = args
        self.cwd = cwd
        self.env = env
        self.stdin = stdin
        self.timeoutMs = timeoutMs
    }
}

/// Resolves a possibly-relative working directory against the
/// workspace `root`. Absolute paths and an empty root pass
/// through; a relative path with no root stays relative (the
/// daemon resolves it against its own project root). Mirrors
/// `resolve_cwd`.
public func resolveExecCwd(root: String, cwd: String?) -> String? {
    guard let cwd else { return nil }
    if cwd.hasPrefix("/") || root.isEmpty {
        return cwd
    }
    if cwd.isEmpty {
        return root
    }
    var trimmedRoot = root
    while trimmedRoot.hasSuffix("/") {
        trimmedRoot.removeLast()
    }
    return "\(trimmedRoot)/\(cwd)"
}

/// Builds the wire `Exec` request for one expanded task: cwd
/// resolved against `root`, env entries in sorted key order, stdin
/// and the per-step deadline carried through (issue #31; named
/// tasks from the v1 file format leave both unset).
/// Mirrors `exec_request_for_task`.
public func execRequest(id: UInt64, task: ExpandedTask, root: String) -> RemoteExecRequest {
    RemoteExecRequest(
        id: id,
        program: task.command,
        args: task.args,
        cwd: resolveExecCwd(root: root, cwd: task.cwd),
        env: task.env.keys.sorted().map { TaskEnvEntry(key: $0, value: task.env[$0] ?? "") },
        stdin: task.stdin,
        timeoutMs: task.timeoutMs
    )
}

/// How a finished run ended (mirrors `RunOutcome`).
public enum TaskRunOutcome: Equatable {
    /// The process exited on its own (0 = success by convention).
    case exited(Int32)
    /// The stream ended in a terminal error (spawn failure,
    /// daemon timeout, cancellation, …). `code` is the wire error
    /// name (`cancelled`, `timeout`, `unavailable`, …).
    case failed(code: String, message: String)

    public var succeeded: Bool {
        if case .exited(0) = self { return true }
        return false
    }

    public var exitCode: Int32? {
        if case .exited(let code) = self { return code }
        return nil
    }
}

/// Handle for in-flight exec work; `cancel()` asks the remote
/// host to abort the run (the stream then finishes, normally
/// with a `cancelled` failure).
public protocol TaskCancellable {
    func cancel()
}

/// No-op cancellation handle.
public struct NullTaskCancellable: TaskCancellable {
    public init() {}
    public func cancel() {}
}

/// The seam between the runner and the remote host. The live
/// implementation sends `RemoteExecRequest` over the kestrel-core
/// SSH/exec channel and forwards daemon `Output` frames to
/// `onOutput` and the terminal frame to `onCompletion`.
/// Callbacks may arrive on any thread; the runner hops to the
/// main actor.
public protocol RemoteExecTransport {
    func execute(
        _ request: RemoteExecRequest,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) -> TaskCancellable
}

/// Placeholder transport used until the core SSH client is linked
/// (the same honest seam as `PlaceholderRemoteConnectionTester`):
/// performs no network traffic and finishes immediately with an
/// `unavailable` failure explaining what is missing. The detail
/// includes the exact command that would run, so the host can be
/// prepared (key installed, folder present) today.
public struct PendingWireExecTransport: RemoteExecTransport {
    /// Display name of the selected host, for the message.
    public var hostDisplayName: String
    /// Remote workspace folder the task would run in, shown in
    /// the message when the task itself sets no cwd (on the wire
    /// a nil cwd means the daemon's workspace root).
    public var workspaceRoot: String?

    public init(hostDisplayName: String, workspaceRoot: String? = nil) {
        self.hostDisplayName = hostDisplayName
        self.workspaceRoot = workspaceRoot
    }

    public func execute(
        _ request: RemoteExecRequest,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) -> TaskCancellable {
        let cwd = (request.cwd ?? workspaceRoot).map { " in \($0)" } ?? ""
        let command = ([request.program] + request.args).joined(separator: " ")
        onOutput(.stderr, """
        Kestrel can't run tasks on \(hostDisplayName) yet: live remote \
        exec arrives when the kestrel-core SSH client is linked into \
        the app. The task is ready to go — it would run \
        `\(command)`\(cwd) over SSH once the link lands.
        """)
        onCompletion(.failed(
            code: "unavailable",
            message: "Live remote exec is not linked yet (see output)."))
        return NullTaskCancellable()
    }
}

/// Test/preview transport replaying a fixed script of output
/// chunks followed by one outcome. Delivery is synchronous, which
/// the runner tolerates (state is set to running before execute).
///
/// `init(script:)` queues one `(chunks, outcome)` entry per
/// `execute` call, for multi-step runs (compile → run, issue #31);
/// once the queue drains, further calls replay the last entry —
/// the single-entry behaviour older tests rely on for reruns.
public final class ScriptedExecTransport: RemoteExecTransport {
    public var chunks: [(TaskOutputStream, String)]
    public var outcome: TaskRunOutcome
    private var queue: [(chunks: [(TaskOutputStream, String)], outcome: TaskRunOutcome)]
    public private(set) var requests: [RemoteExecRequest] = []
    public private(set) var cancelCount = 0

    public init(chunks: [(TaskOutputStream, String)], outcome: TaskRunOutcome) {
        self.chunks = chunks
        self.outcome = outcome
        queue = [(chunks, outcome)]
    }

    public init(script: [(chunks: [(TaskOutputStream, String)], outcome: TaskRunOutcome)]) {
        chunks = script.last?.chunks ?? []
        outcome = script.last?.outcome ?? .exited(0)
        queue = script
    }

    private final class Handle: TaskCancellable {
        var onCancel: () -> Void
        init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
        func cancel() { onCancel() }
    }

    public func execute(
        _ request: RemoteExecRequest,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) -> TaskCancellable {
        requests.append(request)
        let entry: (chunks: [(TaskOutputStream, String)], outcome: TaskRunOutcome) =
            queue.isEmpty ? (chunks, outcome) : queue.removeFirst()
        for (stream, text) in entry.chunks {
            onOutput(stream, text)
        }
        onCompletion(entry.outcome)
        return Handle { [weak self] in
            self?.cancelCount += 1
        }
    }
}

/// Default scrollback lines kept in the run panel (mirrors
/// `DEFAULT_MAX_LINES`, there per stream; here combined).
public let defaultMaxRunLines = 2_000

/// Formats a duration in milliseconds compactly: `0ms`, `999ms`,
/// `1.25s`, `12.34s`, `1m05s`, `2h03m`. Sub-second values keep raw
/// milliseconds; seconds keep centiseconds (truncated, never
/// rounded up into the next second). Mirrors `format_elapsed`.
public func formatElapsed(ms: UInt64) -> String {
    if ms < 1_000 {
        return "\(ms)ms"
    }
    let totalSecs = ms / 1_000
    if totalSecs < 60 {
        let centis = (ms / 10) % 100
        return String(format: "%d.%02ds", totalSecs, centis)
    } else if totalSecs < 3_600 {
        return String(format: "%dm%02ds", totalSecs / 60, totalSecs % 60)
    } else {
        return String(format: "%dh%02dm", totalSecs / 3_600, (totalSecs / 60) % 60)
    }
}

/// One displayed output line in the run panel.
public struct RunOutputLine: Identifiable, Equatable {
    public let id: UUID
    public var stream: TaskOutputStream
    public var text: String

    public init(id: UUID = UUID(), stream: TaskOutputStream, text: String) {
        self.id = id
        self.stream = stream
        self.text = text
    }
}

/// Drives one run at a time from `RemoteExecRequest` to finished
/// summary: streams output through the problem parser as it
/// arrives, keeps the last run for one-key rerun, and forwards
/// cancel to the transport. Mirrors `TaskRunner`/`RunCapture`.
@MainActor
public final class TaskRunViewModel: ObservableObject {
    public enum State: Equatable {
        case idle
        case running(label: String)
        case finished
    }

    @Published public private(set) var state: State = .idle
    /// Completed output lines (plus live partials, see panel).
    @Published public private(set) var outputLines: [RunOutputLine] = []
    /// Problems matched in the current/last run's output.
    @Published public private(set) var problems: [TaskProblem] = []
    /// One-line status: running summary, `exit 0 · 1.25s · 3
    /// lines`, `error cancelled · …`, or a fail-to-start notice.
    @Published public private(set) var statusText: String?
    /// Outcome of the last finished run, if any.
    @Published public private(set) var outcome: TaskRunOutcome?
    /// Label of the current/last run.
    @Published public private(set) var currentLabel: String?

    /// Scrollback cap (combined lines; 0 selects the default).
    public var maxLines: Int

    private var parser = ProblemParser()
    /// Problems from finished steps of a multi-step run (compile →
    /// run, issue #31), prepended to the live step's problems so a
    /// compile failure's diagnostics stay visible beside the run's.
    private var completedProblems: [TaskProblem] = []
    private var partials: [TaskOutputStream: String] = [:]
    private var cancellable: TaskCancellable?
    private var nextRequestID: UInt64 = 1
    private var startedAt: Date?
    private var lastRun: (steps: [ExpandedTask], root: String)?
    private var generation = 0

    public init(maxLines: Int = defaultMaxRunLines) {
        self.maxLines = maxLines > 0 ? maxLines : defaultMaxRunLines
    }

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    public var canRerunLast: Bool { lastRun != nil && !isRunning }

    /// Live partial (unterminated) line per stream, shown dimmed
    /// after the completed lines in the panel.
    public var partialLines: [(stream: TaskOutputStream, text: String)] {
        partials
            .filter { !$0.value.isEmpty }
            .sorted { ($0.key == .stdout && $1.key == .stderr) }
            .map { (stream: $0.key, text: $0.value) }
    }

    /// Expands `spec` against `context` and runs it in `root` (the
    /// remote workspace folder) over `transport`. Starting a run
    /// while one is in flight cancels the previous run first.
    public func run(
        spec: TaskSpec,
        context: TaskContext,
        root: String,
        transport: RemoteExecTransport
    ) {
        run(expanded: spec.expand(context), root: root, transport: transport)
    }

    /// Runs an already-expanded task. The expanded task + root are
    /// retained verbatim for `rerunLast(transport:)` — re-expanding
    /// against a moved caret would run a different command than
    /// the one the user just saw.
    public func run(
        expanded: ExpandedTask,
        root: String,
        transport: RemoteExecTransport
    ) {
        run(steps: [expanded], root: root, transport: transport)
    }

    /// Runs an expanded multi-step plan (compile → run, issue #31):
    /// each step must exit 0 before the next starts; a failed or
    /// cancelled step finishes the whole run with that outcome.
    /// Output and problems accumulate across steps in one
    /// scrollback; the retained plan is what `rerunLast` repeats.
    public func run(
        steps: [ExpandedTask],
        root: String,
        transport: RemoteExecTransport
    ) {
        guard let first = steps.first else { return }
        cancel()
        generation += 1
        let runGeneration = generation
        lastRun = (steps, root)
        currentLabel = steps[steps.count - 1].label
        outcome = nil
        statusText = nil
        outputLines = []
        partials = [:]
        problems = []
        completedProblems = []
        parser = ProblemParser.forProgram(first.command)
        startedAt = Date()
        state = .running(label: first.label)
        startStep(index: 0, steps: steps, root: root, transport: transport, generation: runGeneration)
    }

    /// Executes step `index` of the in-flight plan; on success of a
    /// non-final step, flushes its output/problems and advances.
    private func startStep(
        index: Int,
        steps: [ExpandedTask],
        root: String,
        transport: RemoteExecTransport,
        generation runGeneration: Int
    ) {
        let step = steps[index]
        state = .running(label: step.label)
        let request = execRequest(id: nextRequestID, task: step, root: root)
        nextRequestID += 1
        cancellable = transport.execute(
            request,
            onOutput: { [weak self] stream, chunk in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runGeneration else { return }
                    self.appendOutput(stream: stream, chunk: chunk)
                }
            },
            onCompletion: { [weak self] outcome in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runGeneration else { return }
                    if index + 1 < steps.count, outcome.succeeded {
                        self.flushPartials()
                        self.completedProblems += self.parser.problems
                        self.problems = self.completedProblems
                        self.parser = ProblemParser.forProgram(steps[index + 1].command)
                        self.startStep(
                            index: index + 1, steps: steps, root: root,
                            transport: transport, generation: runGeneration)
                    } else {
                        self.finish(outcome: outcome)
                    }
                }
            }
        )
        // Synchronous transports may already have finished the run
        // above; only publish the running summary while still live.
        if isRunning {
            statusText = "running · \(elapsedText())"
        }
    }

    /// Re-runs the last started task exactly as expanded.
    /// Returns false when nothing has run yet.
    @discardableResult
    public func rerunLast(transport: RemoteExecTransport) -> Bool {
        guard let lastRun, !isRunning else { return false }
        run(steps: lastRun.steps, root: lastRun.root, transport: transport)
        return true
    }

    /// Cancels the in-flight run, if any. The transport finishes
    /// the stream (normally `failed(cancelled)`), which the runner
    /// then records; with a transport that never answers, the
    /// panel keeps showing the run as running until it does —
    /// same contract as the core `Cancel` request.
    public func cancel() {
        guard isRunning else { return }
        cancellable?.cancel()
    }

    /// Records a run that could not start at all (no host
    /// configured, no workspace folder): one stderr line in the
    /// panel plus a status line. Not rerunnable — there is no
    /// expanded task to retain.
    public func failToStart(message: String) {
        generation += 1
        cancellable = nil
        partials = [:]
        outcome = .failed(code: "unavailable", message: message)
        state = .finished
        statusText = message
        appendLine(stream: .stderr, text: message)
    }

    /// Drops all output/problems/outcome (panel reset). The last
    /// run is kept, so rerun still works after clearing scrollback.
    public func clear() {
        guard !isRunning else { return }
        outputLines = []
        partials = [:]
        problems = []
        completedProblems = []
        parser.reset()
        outcome = nil
        statusText = nil
        state = .idle
    }

    // MARK: - Internals

    private func elapsedMs() -> UInt64 {
        guard let startedAt else { return 0 }
        let ms = Date().timeIntervalSince(startedAt) * 1_000
        return ms > 0 ? UInt64(ms) : 0
    }

    private func elapsedText() -> String {
        formatElapsed(ms: elapsedMs())
    }

    private func appendOutput(stream: TaskOutputStream, chunk: String) {
        _ = parser.feed(chunk)
        problems = completedProblems + parser.problems
        var rest = (partials[stream] ?? "") + chunk
        while let newline = rest.firstIndex(of: "\n") {
            var line = String(rest[..<newline])
            if line.hasSuffix("\r") { line.removeLast() }
            appendLine(stream: stream, text: line)
            rest = String(rest[rest.index(after: newline)...])
        }
        partials[stream] = rest
    }

    private func appendLine(stream: TaskOutputStream, text: String) {
        outputLines.append(RunOutputLine(stream: stream, text: text))
        if outputLines.count > maxLines {
            outputLines.removeFirst(outputLines.count - maxLines)
        }
    }

    /// Moves live partial lines into the completed scrollback
    /// (step transitions and run finish share this).
    private func flushPartials() {
        for (stream, text) in partialLines {
            appendLine(stream: stream, text: text)
        }
        partials = [:]
    }

    private func finish(outcome: TaskRunOutcome) {
        guard isRunning else { return }
        // Flush partial lines into the scrollback, then the parser
        // (an unterminated diagnostic at EOF still counts).
        flushPartials()
        _ = parser.finish()
        problems = completedProblems + parser.problems
        self.outcome = outcome
        cancellable = nil
        state = .finished
        let elapsed = elapsedText()
        switch outcome {
        case .exited(let code):
            let count = outputLines.count
            statusText = "exit \(code) · \(elapsed) · \(count) \(count == 1 ? "line" : "lines")"
        case .failed(let code, _):
            statusText = "error \(code) · \(elapsed)"
        }
    }
}
