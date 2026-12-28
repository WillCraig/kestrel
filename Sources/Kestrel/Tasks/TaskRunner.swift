import Foundation

/// Task execution: streams an expanded task's output into the run
/// panel, collects problems, and supports cancel + rerun-last
/// (issues #25, #30).
///
/// Live execution goes through the linked core: `RemoteExecTransportBridge`
/// drives `RemoteTaskRunner` (the `kestrel_task_runner_*` C ABI,
/// kestrel-core PR #235 + #237), which turns the task into a daemon
/// `Exec` frame, streams output back, matches problems in the
/// core, and finishes with a run summary. Frames travel over a
/// `RemoteFrameChannel` (see `RemoteFrameChannel.swift`); the
/// provider vends the TCP daemon channel (issue #24), so a host
/// with no reachable endpoint reports `unavailable` honestly —
/// it never fakes a run.
/// `ScriptedExecTransport` remains the test/preview double. For
/// scripted/replayed runs the view model falls back to the Swift
/// `ProblemParser` (KestrelTasksBlood via TaskProblem.swift); runs whose
/// transport reports core problems use those verbatim.
///
/// Multi-step plans (compile → run, issue #31) sequence here in
/// the view model: `run(steps:...)` executes each expanded step
/// over the same transport, advancing only on `exited(0)`, with
/// output and problems (core-reported or mirror-parsed, per
/// step) accumulating in one scrollback. The live transport
/// starts each step through the core's `start_plan` export, so
/// a step's stdin and deadline reach the daemon frame;
/// sequencing stays Swift-side because the view model owns the
/// scrollback, per-step problem folding and panel state.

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
/// environment. Named tasks carry no stdin or deadline in the
/// v1 file format, so both stay `nil` there; run-plan steps
/// (issue #31) set stdin (the puzzle input) and a deadline.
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
/// resolved against `root`, env entries in sorted key order,
/// stdin and deadline carried through when the task sets them
/// (issue #31). Mirrors `exec_request_for_task`.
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
/// implementation (`RemoteExecTransportBridge`) hands the expanded task to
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
///
/// `init(script:)` queues one entry per `execute` call, for
/// multi-step runs (compile → run, issue #31); once the queue
/// drains, further calls replay the last entry — the
/// single-entry behaviour older tests rely on for reruns.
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
    private var queue: [(chunks: [(TaskOutputStream, String)], problems: [TaskProblem], outcome: TaskRunOutcome)]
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
        queue = [(chunks, problems, outcome)]
    }

    public init(script: [(chunks: [(TaskOutputStream, String)], outcome: TaskRunOutcome)]) {
        chunks = script.last?.chunks ?? []
        problems = []
        outcome = script.last?.outcome ?? .exited(0)
        queue = script.map { (chunks: $0.chunks, problems: [], outcome: $0.outcome) }
    }

    public init(script: [(chunks: [(TaskOutputStream, String)], problems: [TaskProblem], outcome: TaskRunOutcome)]) {
        chunks = script.last?.chunks ?? []
        problems = script.last?.problems ?? []
        outcome = script.last?.outcome ?? .exited(0)
        queue = script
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
        let entry: (chunks: [(TaskOutputStream, String)], problems: [TaskProblem], outcome: TaskRunOutcome) =
            queue.isEmpty ? (chunks, problems, outcome) : queue.removeFirst()
        for (stream, text) in entry.chunks {
            onOutput(stream, text)
        }
        for problem in entry.problems {
            onProblem(problem)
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
    private var partials: [TaskOutputStream: String] = [:]
    private var cancellable: TaskCancellable?
    /// Problems from finished steps of a multi-step run (issue
    /// #31), prepended to the live step's problems so a compile
    /// failure's diagnostics stay visible beside the run's.
    private var completedProblems: [TaskProblem] = []
    /// Problems reported by the transport itself (core matchers
    /// on the live path) for the current step. Once any arrive
    /// they replace the Swift mirror parser's results for this
    /// step.
    private var stepCoreProblems: [TaskProblem] = []
    private var stepReceivedCoreProblems = false
    /// This step's streamed output text (issue #47), retained so
    /// the finish/fold path can run the core one-shot problems
    /// parser over it when the mirror found nothing, and graft
    /// mirror-parsed stack frames onto core problems. Capped:
    /// accumulation stops past `maxStepOutputChars`, leaving the
    /// mirror path as the source for pathological scrollback.
    private var stepOutputText = ""
    private static let maxStepOutputChars = 1_000_000
    private var startedAt: Date?
    private var lastRun: (steps: [ExpandedTask], root: String, file: String?, line: Int?)?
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
            steps: [spec.expand(context)], root: root,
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
        run(steps: [expanded], root: root, file: nil, line: nil, transport: transport)
    }

    /// Runs an expanded multi-step plan (compile → run, issue
    /// #31): each step must exit 0 before the next starts; a
    /// failed or cancelled step finishes the whole run with that
    /// outcome. Output and problems accumulate across steps in
    /// one scrollback; the retained plan (steps + root +
    /// file/line context) is what `rerunLast` repeats.
    public func run(
        steps: [ExpandedTask],
        root: String,
        file: String?,
        line: Int?,
        transport: RemoteExecTransport
    ) {
        guard let first = steps.first else { return }
        cancel()
        generation += 1
        let runGeneration = generation
        lastRun = (steps, root, file, line)
        currentLabel = steps[steps.count - 1].label
        outcome = nil
        statusText = nil
        outputLines = []
        partials = [:]
        problems = []
        completedProblems = []
        stepCoreProblems = []
        stepReceivedCoreProblems = false
        stepOutputText = ""
        parser = ProblemParser.forProgram(first.command)
        startedAt = Date()
        state = .running(label: first.label)
        startStep(
            index: 0, steps: steps, root: root, file: file, line: line,
            transport: transport, generation: runGeneration)
    }

    /// Executes step `index` of the in-flight run; on success of
    /// a non-final step, folds this step's problems into the
    /// completed set and advances to the next step.
    private func startStep(
        index: Int,
        steps: [ExpandedTask],
        root: String,
        file: String?,
        line: Int?,
        transport: RemoteExecTransport,
        generation runGeneration: Int
    ) {
        let step = steps[index]
        state = .running(label: step.label)
        cancellable = transport.execute(
            task: step,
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
                    if index + 1 < steps.count, outcome.succeeded {
                        self.foldStepProblems()
                        self.flushPartials()
                        self.problems = self.completedProblems
                        self.parser = ProblemParser.forProgram(steps[index + 1].command)
                        self.startStep(
                            index: index + 1, steps: steps, root: root,
                            file: file, line: line, transport: transport,
                            generation: runGeneration)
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
        run(
            steps: lastRun.steps, root: lastRun.root,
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
        completedProblems = []
        stepCoreProblems = []
        stepReceivedCoreProblems = false
        stepOutputText = ""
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
        stepCoreProblems = []
        stepReceivedCoreProblems = false
        stepOutputText = ""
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
        stepReceivedCoreProblems = true
        stepCoreProblems.append(problem)
        problems = completedProblems + stepCoreProblems
    }

    /// Closes out the current step at a plan transition: flushes
    /// the mirror parser (mirror path only) and folds this
    /// step's problems into `completedProblems`.
    private func foldStepProblems() {
        if !stepReceivedCoreProblems {
            _ = parser.finish()
        }
        completedProblems += resolvedStepProblems()
        stepCoreProblems = []
        stepReceivedCoreProblems = false
        stepOutputText = ""
    }

    /// This step's final problems (issue #47): the transport's
    /// core problems when it reported any; else the streamed
    /// mirror parse (already finished by the caller); else —
    /// when the mirror found nothing in output the core
    /// matchers might still recognise (Gradle `* Where:` blocks,
    /// Kotlin script carets, …) — the core one-shot parser over
    /// the step's accumulated output. Either way, stack frames
    /// parsed from the step output are grafted on (the core
    /// exports no structured Java/Python frames at this pin).
    private func resolvedStepProblems() -> [TaskProblem] {
        let base: [TaskProblem]
        if stepReceivedCoreProblems {
            base = stepCoreProblems
        } else if !parser.problems.isEmpty {
            base = parser.problems
        } else if !stepOutputText.isEmpty,
                  let coreProblems = try? TaskProblemsParser.parseProblems(stepOutputText),
                  !coreProblems.isEmpty {
            base = coreProblems
        } else {
            base = parser.problems
        }
        return RunProblemDisplay.attachStackFrames(to: base, parsedFromOutput: stepOutputText)
    }

    private func appendOutput(stream: TaskOutputStream, chunk: String) {
        if stepOutputText.count < Self.maxStepOutputChars {
            stepOutputText += chunk
        }
        // Live runs report core-matched problems themselves; the
        // Swift mirror parser only backs transports that stream
        // output alone (scripted/replayed runs).
        if !stepReceivedCoreProblems {
            _ = parser.feed(chunk)
            problems = completedProblems + parser.problems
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
        // (an unterminated diagnostic at EOF still counts) — on
        // the mirror path only; core problems are already final.
        flushPartials()
        if !stepReceivedCoreProblems {
            _ = parser.finish()
        }
        // Issue #47: a successful run clears the problems list
        // (and with it the editor markers) — stale diagnostics
        // from an earlier failure must not outlive a green run.
        // A failed run keeps this run's problems, frames grafted.
        if outcome.succeeded {
            problems = []
        } else {
            problems = completedProblems + resolvedStepProblems()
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
