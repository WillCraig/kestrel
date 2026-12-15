import Foundation

/// Task execution: streams an expanded task's output into the run
/// panel, collects problems, and supports cancel + rerun-last
/// (issues #25, #30).
///
/// Live execution goes through the linked core: `CapiExecTransport`
/// drives `CoreTaskRunner` (the `kestrel_task_runner_*` C ABI,
/// kestrel-core PR #235 + #237), which turns the task into a daemon
/// `Exec` frame, streams output back, matches problems in the
/// core, and finishes with a run summary. Frames travel over a
/// `RemoteFrameChannel` (see `RemoteFrameChannel.swift`); the SSH
/// channel implementation lands with the remote-connection layer
/// (issue #24), so until a provider vends a channel the transport
/// reports `unavailable` honestly — it never fakes a run.
/// `ScriptedExecTransport` remains the test/preview double. For
/// scripted/replayed runs the view model falls back to the Swift
/// `ProblemParser` mirror (`ProblemMatcher.swift`); runs whose
/// transport reports core problems use those verbatim.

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
/// resolved against `root`, env entries in sorted key order.
/// Mirrors `exec_request_for_task`.
public func execRequest(id: UInt64, task: ExpandedTask, root: String) -> RemoteExecRequest {
    RemoteExecRequest(
        id: id,
        program: task.command,
        args: task.args,
        cwd: resolveExecCwd(root: root, cwd: task.cwd),
        env: task.env.keys.sorted().map { TaskEnvEntry(key: $0, value: task.env[$0] ?? "") }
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
/// implementation (`CapiExecTransport`) hands the expanded task to
/// the core task runner, sends the resulting daemon `Exec` frame
/// over the framed channel, and forwards streamed output to
/// `onOutput`, core-matched problems to `onProblem`, and the
/// terminal outcome to `onCompletion`. `file`/`line` carry the
/// expansion context the task was expanded against (for transports
/// that receive the unexpanded spec; the live transport receives
/// pre-expanded tasks and does not re-forward them). Callbacks may
/// arrive on any thread; the runner hops to the main actor.
public protocol RemoteExecTransport {
    func execute(
        task: ExpandedTask,
        root: String,
        file: String?,
        line: Int?,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onProblem: @escaping (TaskProblem) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) -> TaskCancellable
}

/// Test/preview transport replaying a fixed script of output
/// chunks, problems and one outcome. Delivery is synchronous,
/// which the runner tolerates (state is set to running before
/// execute). When `problems` is empty the view model parses
/// problems from the replayed output with the Swift mirror; set
/// it to exercise the core-problems path instead.
public final class ScriptedExecTransport: RemoteExecTransport {
    /// One recorded `execute` call.
    public struct Execution: Equatable {
        public var task: ExpandedTask
        public var root: String
        public var file: String?
        public var line: Int?

        public init(task: ExpandedTask, root: String, file: String?, line: Int?) {
            self.task = task
            self.root = root
            self.file = file
            self.line = line
        }
    }

    public var chunks: [(TaskOutputStream, String)]
    public var problems: [TaskProblem]
    public var outcome: TaskRunOutcome
    public private(set) var executions: [Execution] = []
    public private(set) var cancelCount = 0

    public init(
        chunks: [(TaskOutputStream, String)],
        outcome: TaskRunOutcome,
        problems: [TaskProblem] = []
    ) {
        self.chunks = chunks
        self.outcome = outcome
        self.problems = problems
    }

    private final class Handle: TaskCancellable {
        var onCancel: () -> Void
        init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
        func cancel() { onCancel() }
    }

    public func execute(
        task: ExpandedTask,
        root: String,
        file: String?,
        line: Int?,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onProblem: @escaping (TaskProblem) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) -> TaskCancellable {
        executions.append(Execution(task: task, root: root, file: file, line: line))
        for (stream, text) in chunks {
            onOutput(stream, text)
        }
        for problem in problems {
            onProblem(problem)
        }
        onCompletion(outcome)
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
    private var partials: [TaskOutputStream: String] = [:]
    private var cancellable: TaskCancellable?
    /// Problems reported by the transport itself (core matchers on
    /// the live path). Once any arrive they replace the Swift
    /// mirror parser's results for this run.
    private var coreProblems: [TaskProblem] = []
    private var receivedCoreProblems = false
    private var startedAt: Date?
    private var lastRun: (task: ExpandedTask, root: String, file: String?, line: Int?)?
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
        run(
            expanded: spec.expand(context), root: root,
            file: context.file, line: context.line, transport: transport)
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
        run(expanded: expanded, root: root, file: nil, line: nil, transport: transport)
    }

    private func run(
        expanded: ExpandedTask,
        root: String,
        file: String?,
        line: Int?,
        transport: RemoteExecTransport
    ) {
        cancel()
        generation += 1
        let runGeneration = generation
        lastRun = (expanded, root, file, line)
        currentLabel = expanded.label
        outcome = nil
        statusText = nil
        outputLines = []
        partials = [:]
        problems = []
        coreProblems = []
        receivedCoreProblems = false
        parser = ProblemParser.forProgram(expanded.command)
        startedAt = Date()
        state = .running(label: expanded.label)

        cancellable = transport.execute(
            task: expanded,
            root: root,
            file: file,
            line: line,
            onOutput: { [weak self] stream, chunk in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runGeneration else { return }
                    self.appendOutput(stream: stream, chunk: chunk)
                }
            },
            onProblem: { [weak self] problem in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runGeneration else { return }
                    self.appendCoreProblem(problem)
                }
            },
            onCompletion: { [weak self] outcome in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == runGeneration else { return }
                    self.finish(outcome: outcome)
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
        run(
            expanded: lastRun.task, root: lastRun.root,
            file: lastRun.file, line: lastRun.line, transport: transport)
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
        coreProblems = []
        receivedCoreProblems = false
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
        coreProblems = []
        receivedCoreProblems = false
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

    private func appendCoreProblem(_ problem: TaskProblem) {
        receivedCoreProblems = true
        coreProblems.append(problem)
        problems = coreProblems
    }

    private func appendOutput(stream: TaskOutputStream, chunk: String) {
        // Live runs report core-matched problems themselves; the
        // Swift mirror parser only backs transports that stream
        // output alone (scripted/replayed runs).
        if !receivedCoreProblems {
            _ = parser.feed(chunk)
            problems = parser.problems
        }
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

    private func finish(outcome: TaskRunOutcome) {
        guard isRunning else { return }
        // Flush partial lines into the scrollback, then the parser
        // (an unterminated diagnostic at EOF still counts) — on
        // the mirror path only; core problems are already final.
        for (stream, text) in partialLines {
            appendLine(stream: stream, text: text)
        }
        partials = [:]
        if receivedCoreProblems {
            problems = coreProblems
        } else {
            _ = parser.finish()
            problems = parser.problems
        }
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
