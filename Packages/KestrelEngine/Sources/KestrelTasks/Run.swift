// Ported from core/crates/tasks/src/run.rs
// Running tasks end to end over the remote protocol: build the Exec request for
// a task expansion or RunPlan, stream output frames into a RunCapture and a
// ProblemParser, support Cancel, sequence a plan's compile step into its run
// step, and re-issue the last run.
import KestrelRemoteProto

/// Why a run could not be started.
public enum RunnerError: Error, Equatable, CustomStringConvertible, Sendable {
    /// The (expanded) command is empty — nothing to execute.
    case emptyCommand
    /// A run is already in flight; the carried id is the in-flight exec's request id.
    case alreadyRunning(UInt64)
    /// The step carries a `stdinFile` but no stdin contents were supplied.
    case missingStdin
    /// A compile step carries a `stdinFile`, reserved for the run step only.
    case unexpectedStdin

    public var description: String {
        switch self {
        case .emptyCommand:
            return "task command is empty"
        case .alreadyRunning(let id):
            return "a run (id \(id)) is already in flight"
        case .missingStdin:
            return "step needs stdin_file contents but none were supplied"
        case .unexpectedStdin:
            return "compile step must not carry stdin_file"
        }
    }
}

/// Outcome of feeding one daemon frame to `TaskRunner.apply`.
public enum ApplyOutcome: Equatable, Sendable {
    /// Frame did not belong to the active run.
    case ignored
    /// Frame consumed (an `Output` chunk for the active run).
    case consumed
    /// A compile step succeeded; send this `Exec` request to start the run step.
    case next(Request)
    /// The run (or plan) is complete.
    case finished(RunSummary)
}

/// A completed run: outcome, matched problems, and totals across every step.
public struct RunSummary: Equatable, Sendable {
    /// Display label (task label or run-step label).
    public var label: String
    /// How the final step ended.
    public var outcome: RunOutcome
    /// All problems matched across all steps, in output order.
    public var problems: [Problem]
    /// Wall time from first send to final terminal frame.
    public var elapsedMs: UInt64
    /// Completed output lines across both streams and all steps.
    public var lineCount: Int

    public init(
        label: String,
        outcome: RunOutcome,
        problems: [Problem],
        elapsedMs: UInt64,
        lineCount: Int
    ) {
        self.label = label
        self.outcome = outcome
        self.problems = problems
        self.elapsedMs = elapsedMs
        self.lineCount = lineCount
    }

    /// The final exit code, when the run exited (vs. errored).
    public func exitCode() -> Int32? {
        if case .exited(let code) = outcome { return code }
        return nil
    }

    /// Whether the run succeeded (exit 0).
    public func succeeded() -> Bool {
        exitCode() == 0
    }
}

/// Builds the wire `Exec` request for an expanded task.
public func execRequestForTask(
    _ id: UInt64, _ task: ExpandedTask, _ root: String
) -> Request {
    .exec(
        id: id,
        program: task.command,
        args: task.args,
        cwd: resolveCwd(root, task.cwd),
        env: envEntries(task.env),
        stdin: nil,
        timeoutMs: nil
    )
}

/// Builds the wire `Exec` request for one `RunConfig` step.
public func execRequestForConfig(
    _ id: UInt64, _ cfg: RunConfig, stdin: String?
) -> Request {
    .exec(
        id: id,
        program: cfg.program,
        args: cfg.args,
        cwd: cfg.cwd,
        env: envEntries(cfg.env),
        stdin: stdin,
        timeoutMs: cfg.timeoutMs
    )
}

/// Builds a wire `Cancel` request.
public func cancelRequest(_ id: UInt64, target: UInt64) -> Request {
    .cancel(id: id, target: target)
}

/// Resolves a possibly-relative working directory against the workspace `root`.
public func resolveCwd(_ root: String, _ cwd: String?) -> String? {
    guard let cwd else { return nil }
    if cwd.hasPrefix("/") || root.isEmpty {
        return cwd
    }
    if cwd.isEmpty {
        return root
    }
    var trimmed = root
    while trimmed.hasSuffix("/") {
        trimmed.removeLast()
    }
    return "\(trimmed)/\(cwd)"
}

/// The env map of a task as wire entries, sorted by key.
public func envEntries(_ env: [String: String]) -> [EnvEntry] {
    env.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map { key in
        EnvEntry(key: key, value: env[key] ?? "")
    }
}

private enum LastRun {
    case task(ExpandedTask, String)
    case config(RunConfig, String?)
    case plan(RunPlan, String?)
}

/// Per-stream problem parsers with problems merged in completion order.
struct ParserSet {
    var stdout: ProblemParser
    var stderr: ProblemParser
    var problems: [Problem] = []

    init(program: String) {
        stdout = ProblemParser.forProgram(program)
        stderr = ProblemParser.forProgram(program)
    }

    mutating func feed(stream: Stream, data: String) {
        let done: [Problem]
        switch stream {
        case .stdout:
            done = stdout.feed(data)
        case .stderr:
            done = stderr.feed(data)
        }
        problems.append(contentsOf: done)
    }

    mutating func finish() {
        let outDone = stdout.finish()
        let errDone = stderr.finish()
        problems.append(contentsOf: outDone)
        problems.append(contentsOf: errDone)
    }
}

struct StepStart {
    var existingParsers: ParserSet? = nil
    var planRun: RunConfig? = nil
    var priorElapsedMs: UInt64 = 0
    var priorLines: Int = 0

    init(
        existingParsers: ParserSet? = nil,
        planRun: RunConfig? = nil,
        priorElapsedMs: UInt64 = 0,
        priorLines: Int = 0
    ) {
        self.existingParsers = existingParsers
        self.planRun = planRun
        self.priorElapsedMs = priorElapsedMs
        self.priorLines = priorLines
    }
}

struct ActiveRun {
    var id: UInt64
    var label: String
    var capture: RunCapture
    var parsers: ParserSet
    var planRun: RunConfig?
    var priorElapsedMs: UInt64
    var priorLines: Int
}

/// Drives one run at a time from `Exec` request to finished summary.
public struct TaskRunner {
    private var nextId: UInt64 = 1
    private var active: ActiveRun?
    private var last: LastRun?
    public private(set) var lastSummary: RunSummary?

    /// A runner allocating request ids from 1 upward.
    public init() {}

    private mutating func allocId() -> UInt64 {
        let id = nextId
        nextId = nextId &+ 1
        if nextId == 0 {
            nextId = 1
        }
        return id
    }

    private func ensureIdle() throws {
        if let active {
            throw RunnerError.alreadyRunning(active.id)
        }
    }

    /// Whether a run is currently in flight on this runner.
    public var isRunning: Bool {
        active != nil
    }

    /// The in-flight exec's request id, if any.
    public var activeId: UInt64? {
        active?.id
    }

    /// The in-flight run's output capture (streamed lines, timing).
    public var capture: RunCapture? {
        active?.capture
    }

    /// Problems matched so far in the active run, or those of the last finished run.
    public var problems: [Problem] {
        if let active {
            return active.parsers.problems
        }
        if let lastSummary {
            return lastSummary.problems
        }
        return []
    }

    private mutating func begin(
        id: UInt64,
        label: String,
        program: String,
        nowMs: UInt64,
        step: StepStart
    ) {
        active = ActiveRun(
            id: id,
            label: label,
            capture: RunCapture(id: id, startedMs: nowMs, maxLines: 0),
            parsers: step.existingParsers ?? ParserSet(program: program),
            planRun: step.planRun,
            priorElapsedMs: step.priorElapsedMs,
            priorLines: step.priorLines
        )
        lastSummary = nil
    }

    /// Starts an expanded task. `root` is the workspace root on the daemon host.
    public mutating func startTask(
        _ task: ExpandedTask, root: String, nowMs: UInt64
    ) throws -> Request {
        try ensureIdle()
        if trimBothWS(task.command).isEmpty {
            throw RunnerError.emptyCommand
        }
        let id = allocId()
        let req = execRequestForTask(id, task, root)
        last = .task(task, root)
        begin(id: id, label: task.label, program: task.command, nowMs: nowMs, step: StepStart())
        return req
    }

    /// Starts one config step, attaching `stdin` contents to its `Exec` when supplied.
    public mutating func startConfig(
        _ cfg: RunConfig, stdin: String?, nowMs: UInt64
    ) throws -> Request {
        try ensureIdle()
        if trimBothWS(cfg.program).isEmpty {
            throw RunnerError.emptyCommand
        }
        if cfg.stdinFile != nil && stdin == nil {
            throw RunnerError.missingStdin
        }
        let id = allocId()
        let req = execRequestForConfig(id, cfg, stdin: stdin)
        last = .config(cfg, stdin)
        begin(id: id, label: cfg.label, program: cfg.program, nowMs: nowMs, step: StepStart())
        return req
    }

    /// Starts a plan: the compile step when present, else the run step directly.
    public mutating func startPlan(
        _ plan: RunPlan, stdin: String?, nowMs: UInt64
    ) throws -> Request {
        try ensureIdle()
        if plan.compile?.stdinFile != nil {
            throw RunnerError.unexpectedStdin
        }
        if plan.run.stdinFile != nil && stdin == nil {
            throw RunnerError.missingStdin
        }
        let first = plan.compile ?? plan.run
        if trimBothWS(first.program).isEmpty {
            throw RunnerError.emptyCommand
        }
        let id = allocId()
        let req: Request
        let planRun: RunConfig?
        let program: String
        if let compile = plan.compile {
            req = execRequestForConfig(id, compile, stdin: nil)
            planRun = plan.run
            program = compile.program
        } else {
            req = execRequestForConfig(id, plan.run, stdin: stdin)
            planRun = nil
            program = plan.run.program
        }
        last = .plan(plan, stdin)
        begin(
            id: id, label: plan.run.label, program: program, nowMs: nowMs,
            step: StepStart(planRun: planRun))
        return req
    }

    /// Asks the daemon to abort the active run.
    public mutating func cancel() -> Request? {
        guard let target = active?.id else { return nil }
        let id = allocId()
        return cancelRequest(id, target: target)
    }

    /// Finishes the in-flight run because the connection to the daemon is gone.
    public mutating func connectionLost(_ nowMs: UInt64, message: String) -> RunSummary? {
        guard var active = self.active else { return nil }
        self.active = nil
        let msg: String
        if trimBothWS(message).isEmpty {
            msg = "connection to the remote daemon was lost while the run was in flight"
        } else {
            msg = message
        }
        active.parsers.finish()
        active.capture.onError(code: .io, message: msg, nowMs: nowMs)
        let outcome: RunOutcome
        if let o = active.capture.outcome {
            outcome = o
        } else {
            outcome = .failed(.io, "connection lost while the run was in flight")
        }
        if case .finished(let summary) = finish(active, outcome: outcome, nowMs: nowMs) {
            return summary
        }
        return lastSummary
    }

    /// Re-issues the last started task/plan/config with a fresh request id.
    public mutating func rerunLast(_ nowMs: UInt64) throws -> Request? {
        try ensureIdle()
        guard let last else { return nil }
        switch last {
        case .task(let task, let root):
            return try startTask(task, root: root, nowMs: nowMs)
        case .config(let cfg, let stdin):
            return try startConfig(cfg, stdin: stdin, nowMs: nowMs)
        case .plan(let plan, let stdin):
            return try startPlan(plan, stdin: stdin, nowMs: nowMs)
        }
    }

    /// Feeds one daemon frame.
    public mutating func apply(_ resp: Response, nowMs: UInt64) -> ApplyOutcome {
        guard let activeNow = active else { return .ignored }
        if resp.id != activeNow.id {
            return .ignored
        }
        switch resp {
        case .output(_, let stream, let data):
            var active = activeNow
            active.parsers.feed(stream: stream, data: data)
            _ = active.capture.apply(resp, nowMs: nowMs)
            self.active = active
            return .consumed
        case .exit, .error:
            var active = activeNow
            self.active = nil
            active.parsers.finish()
            _ = active.capture.apply(resp, nowMs: nowMs)
            let outcome: RunOutcome
            if let o = active.capture.outcome {
                outcome = o
            } else {
                return finish(
                    active,
                    outcome: .failed(.internal, "terminal frame without outcome"),
                    nowMs: nowMs
                )
            }
            switch outcome {
            case .exited(0):
                if let runCfg = active.planRun {
                    let elapsed = active.capture.elapsedMs(nowMs) + active.priorElapsedMs
                    let lines = active.capture.lineCount + active.priorLines
                    let id = allocId()
                    let label = active.label
                    begin(
                        id: id, label: label, program: runCfg.program, nowMs: nowMs,
                        step: StepStart(
                            existingParsers: active.parsers,
                            planRun: nil,
                            priorElapsedMs: elapsed,
                            priorLines: lines))
                    var stdin: String? = nil
                    if case .plan(_, let s) = last {
                        stdin = s
                    }
                    return .next(execRequestForConfig(id, runCfg, stdin: stdin))
                }
                return finish(active, outcome: .exited(0), nowMs: nowMs)
            default:
                return finish(active, outcome: outcome, nowMs: nowMs)
            }
        default:
            return .ignored
        }
    }

    private mutating func finish(
        _ active: ActiveRun, outcome: RunOutcome, nowMs: UInt64
    ) -> ApplyOutcome {
        let summary = RunSummary(
            label: active.label,
            outcome: outcome,
            problems: active.parsers.problems,
            elapsedMs: active.capture.elapsedMs(nowMs) + active.priorElapsedMs,
            lineCount: active.capture.lineCount + active.priorLines
        )
        lastSummary = summary
        return .finished(summary)
    }
}
