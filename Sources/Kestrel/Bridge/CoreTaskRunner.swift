import Foundation
import KestrelCore
import KestrelRemoteProto
import KestrelTasks

/// Native Swift remote-task runner (migrated off the `kestrel_task_runner_*`
/// C ABI).
///
/// Wraps `KestrelTasks.TaskRunner`: a pure frame state machine that turns a
/// task spec / run plan into a daemon `Exec` request, consumes daemon
/// response frames, matches problems with the `KestrelTasks` matchers, and
/// produces run summaries. Frame bytes are encoded/decoded through
/// `KestrelRemoteProto`; this bridge only maps task types and streamed events
/// onto the shell's panel models.
///
/// Not thread-safe (like every runner): drive one runner from one
/// thread/queue. `CapiExecTransport` serialises calls on its session queue.
final class CoreTaskRunner {
    private var runner = TaskRunner()
    private var pendingEvents: [CoreTaskEvent] = []
    private var lastError = ""

    init() {}

    var isValid: Bool { true }

    // MARK: - Status codes (kept for bridge callers/tests)

    /// `KestrelStatus::Ok` as a raw value.
    static let statusOk: UInt32 = 0
    /// `KestrelStatus::NoEvent` as a raw value (poll queue drained).
    static let statusNoEvent: UInt32 = 7

    /// Best-effort last error (empty after a successful call or when no
    /// error has occurred). Never throws.
    func lastErrorMessage() -> String { lastError }

    private func recordFailure(_ message: String) -> CoreTaskRunnerError {
        lastError = message
        return .core(statusRaw: 1, message: message)
    }

    private func encodeFrame(_ request: Request) throws -> Data {
        do {
            return Data(try tryEncode(request))
        } catch {
            throw recordFailure(String(describing: error))
        }
    }

    // MARK: - Run control

    /// Starts a task from its spec JSON and returns the `Exec`
    /// frame to send plus the frame's request id.
    func start(
        specJSON: String,
        root: String,
        file: String?,
        line: Int
    ) throws -> (frame: Data, id: UInt64) {
        let spec: KestrelTasks.TaskSpec
        do {
            spec = try parseTaskSpecJSON(specJSON)
        } catch {
            throw recordFailure(String(describing: error))
        }
        let ctx = KestrelTasks.TaskContext(
            file: file, root: root,
            line: line >= 0 ? UInt32(clamping: line) : nil)
        let task = spec.expand(ctx)
        do {
            let request = try runner.startTask(task, root: root, nowMs: kestrelNowMs())
            let frame = try encodeFrame(request)
            lastError = ""
            return (frame, request.id)
        } catch let error as RunnerError {
            throw recordFailure(error.description)
        } catch {
            throw recordFailure(String(describing: error))
        }
    }

    /// Starts a run plan and returns the first step's `Exec`
    /// frame to send plus the frame's request id.
    func startPlan(
        planJSON: String,
        stdin: String?
    ) throws -> (frame: Data, id: UInt64) {
        let plan: RunPlan
        do {
            plan = try JSONDecoder().decode(RunPlan.self, from: Data(planJSON.utf8))
        } catch {
            throw recordFailure("invalid run plan JSON: \(error)")
        }
        do {
            let request = try runner.startPlan(plan, stdin: stdin, nowMs: kestrelNowMs())
            let frame = try encodeFrame(request)
            lastError = ""
            return (frame, request.id)
        } catch let error as RunnerError {
            throw recordFailure(error.description)
        } catch {
            throw recordFailure(String(describing: error))
        }
    }

    /// Re-issues the last started run with a fresh request id.
    func rerunLast() throws -> (frame: Data, id: UInt64)? {
        do {
            guard let request = try runner.rerunLast(kestrelNowMs()) else {
                lastError = ""
                return nil
            }
            let frame = try encodeFrame(request)
            lastError = ""
            return (frame, request.id)
        } catch let error as RunnerError {
            throw recordFailure(error.description)
        } catch {
            throw recordFailure(String(describing: error))
        }
    }

    /// Builds the `Cancel` frame for the active run. Returns `nil`
    /// when idle.
    func cancel() throws -> (frame: Data, id: UInt64)? {
        guard let request = runner.cancel() else {
            lastError = ""
            return nil
        }
        let frame = try encodeFrame(request)
        lastError = ""
        return (frame, request.id)
    }

    /// Feeds exactly one daemon frame (prefix included) to the
    /// runner and drains the events it produced.
    func feed(frame: Data) throws -> CoreTaskFeedResult {
        guard !frame.isEmpty else {
            throw recordFailure("frame bytes are empty")
        }
        var decoder = FrameDecoder<Response>()
        decoder.append(frame)
        let response: Response
        do {
            guard let decoded = try decoder.nextFrame() else {
                throw recordFailure("incomplete frame")
            }
            response = decoded
        } catch let error as CoreTaskRunnerError {
            throw error
        } catch {
            throw recordFailure(String(describing: error))
        }
        guard decoder.bufferedByteCount == 0 else {
            throw recordFailure("frame has trailing bytes; pass exactly one frame")
        }

        let beforeCount = runner.problems.count
        let outcome = runner.apply(response, nowMs: kestrelNowMs())
        var events: [CoreTaskEvent] = []
        var summary: CoreRunSummary?
        var nextFrame: Data?
        var resultOutcome: CoreTaskFeedResult.Outcome = .ignored

        if outcome != .ignored {
            if case .output(_, let stream, let data) = response {
                events.append(.output(
                    stream: stream == .stderr ? .stderr : .stdout, data: data))
            }
            let afterProblems = runner.problems
            if afterProblems.count > beforeCount {
                for problem in afterProblems[beforeCount...] {
                    events.append(.problem(TaskProblem.kestrel(problem)))
                }
            }
        }
        switch outcome {
        case .ignored:
            resultOutcome = .ignored
        case .consumed:
            resultOutcome = .consumed
        case .next(let request):
            resultOutcome = .next
            events.append(.nextStep(id: request.id))
            nextFrame = try encodeFrame(request)
        case .finished(let runSummary):
            resultOutcome = .finished
            let mapped = CoreRunSummary(summary: runSummary)
            summary = mapped
            events.append(.finished(mapped))
        }
        pendingEvents.append(contentsOf: events)
        var drained: [CoreTaskEvent] = []
        while let event = try nextEvent() {
            drained.append(event)
        }
        lastError = ""
        return CoreTaskFeedResult(
            outcome: resultOutcome,
            summary: summary,
            nextFrame: nextFrame,
            events: drained)
    }

    /// Pops the oldest queued event, or `nil` when drained.
    func nextEvent() throws -> CoreTaskEvent? {
        guard !pendingEvents.isEmpty else { return nil }
        return pendingEvents.removeFirst()
    }

    // MARK: - State accessors

    /// Problems matched so far (active run, or the last finished run's
    /// retained problems).
    func problems() throws -> [TaskProblem] {
        runner.problems.map(TaskProblem.kestrel)
    }

    /// The last finished run's summary, or `nil` when no run has finished.
    func lastSummary() throws -> CoreRunSummary? {
        runner.lastSummary.map(CoreRunSummary.init(summary:))
    }

    /// Runner status snapshot (running?, active id, problem and queued-event
    /// counts).
    func status() throws -> CoreTaskRunnerStatus {
        CoreTaskRunnerStatus(
            running: runner.isRunning,
            activeID: runner.activeId,
            hasLast: runner.lastSummary != nil,
            problemCount: runner.problems.count,
            queuedEvents: pendingEvents.count)
    }

    // MARK: - KestrelString plumbing

    /// Copies a core-owned string's bytes and frees it exactly once.
    static func takeData(_ string: inout KestrelString) -> Data {
        var owned = string
        defer { _ = kestrel_string_free(&owned) }
        let source = string
        guard let ptr = source.ptr, source.len > 0 else { return Data() }
        return Data(bytes: ptr, count: source.len)
    }

    static func takeString(_ string: inout KestrelString) -> String {
        let data = takeData(&string)
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - JSON helpers

    static func jsonObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              let value = try? JSONSerialization.jsonObject(with: data),
              let object = value as? [String: Any] else { return nil }
        return object
    }

    static func jsonArray(_ data: Data) -> [Any]? {
        guard !data.isEmpty,
              let value = try? JSONSerialization.jsonObject(with: data),
              let array = value as? [Any] else { return nil }
        return array
    }

    static func uint64(_ value: Any?) -> UInt64 {
        if let number = value as? NSNumber { return number.uint64Value }
        if let int = value as? Int { return UInt64(bitPattern: Int64(int)) }
        if let double = value as? Double { return UInt64(double) }
        return 0
    }

    static func int(_ value: Any?) -> Int {
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        return 0
    }
}

/// Current monotonic time in milliseconds (the `now_ms` clock the
/// core ABI expects; uptime-based, so it never runs backwards).
func kestrelNowMs() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds / 1_000_000
}

extension CoreRunSummary {
    /// Maps one `KestrelTasks.RunSummary` onto the panel summary.
    init(summary: RunSummary) {
        let mappedOutcome: TaskRunOutcome
        switch summary.outcome {
        case .exited(let code):
            mappedOutcome = .exited(code)
        case .failed(let code, let message):
            mappedOutcome = .failed(code: code.asString, message: message)
        }
        self.init(
            label: summary.label,
            outcome: mappedOutcome,
            exitCode: summary.exitCode(),
            succeeded: summary.succeeded(),
            elapsedMs: summary.elapsedMs,
            lineCount: summary.lineCount,
            problems: summary.problems.map(TaskProblem.kestrel))
    }
}

extension TaskProblem {
    /// Maps one `KestrelTasks.Problem` onto the panel model.
    static func kestrel(_ problem: KestrelTasks.Problem) -> TaskProblem {
        let severity = ProblemSeverity(rawValue: problem.severity.rawValue) ?? .error
        let kind = MatcherKind(rawValue: problem.kind.rawValue) ?? .clang
        let frames = problem.context.compactMap {
            ProblemStackFrame.parseJavaFrameLine($0.trimmingCharacters(in: .whitespaces))
        }
        return TaskProblem(
            severity: severity,
            message: problem.message,
            file: problem.file,
            line: problem.line.map(Int.init),
            column: problem.col.map(Int.init),
            code: problem.code,
            kind: kind,
            context: problem.context,
            stackFrames: frames)
    }
}

/// Failures from `CoreTaskRunner` calls. `message` is the core's
/// sticky `last_error` for the handle (for example "task command
/// is empty"), suitable for showing in the run panel verbatim.
enum CoreTaskRunnerError: Error, Equatable {
    case nullHandle
    case core(statusRaw: UInt32, message: String)
}

extension CoreTaskRunnerError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .nullHandle:
            return "The core task runner could not be created."
        case .core(_, let message):
            return message.isEmpty ? "The core task runner reported an error." : message
        }
    }
}

/// One streamed event from the core task runner.
enum CoreTaskEvent: Equatable {
    case output(stream: TaskOutputStream, data: String)
    case problem(TaskProblem)
    case nextStep(id: UInt64)
    case finished(CoreRunSummary)
}

/// Result of feeding one daemon frame: the effects outcome, the
/// summary when the run finished, an optional next-step frame to
/// send, and every event the feed queued.
struct CoreTaskFeedResult {
    enum Outcome: Equatable {
        case consumed
        case ignored
        case next
        case finished
    }

    var outcome: Outcome
    var summary: CoreRunSummary?
    var nextFrame: Data?
    var events: [CoreTaskEvent]
}

/// A finished run's summary as reported by the core (mirrors
/// `RunSummary` JSON: label, outcome, exit code, elapsed, line
/// count, problems).
struct CoreRunSummary: Equatable {
    var label: String
    /// `exited(_)` here; failures map losslessly to
    /// `TaskRunOutcome.failed(code:message:)`.
    var outcome: TaskRunOutcome
    var exitCode: Int32?
    var succeeded: Bool
    var elapsedMs: UInt64
    var lineCount: Int
    var problems: [TaskProblem]

    init(
        label: String,
        outcome: TaskRunOutcome,
        exitCode: Int32?,
        succeeded: Bool,
        elapsedMs: UInt64,
        lineCount: Int,
        problems: [TaskProblem]
    ) {
        self.label = label
        self.outcome = outcome
        self.exitCode = exitCode
        self.succeeded = succeeded
        self.elapsedMs = elapsedMs
        self.lineCount = lineCount
        self.problems = problems
    }

    /// Parses the core summary JSON object. Returns `nil` for
    /// non-objects (JSON `null` included).
    init?(json: [String: Any]) {
        guard let label = json["label"] as? String else { return nil }
        let outcomeJSON = json["outcome"] as? [String: Any] ?? [:]
        let outcomeKind = outcomeJSON["kind"] as? String ?? ""
        let outcome: TaskRunOutcome
        switch outcomeKind {
        case "failed":
            outcome = .failed(
                code: outcomeJSON["code"] as? String ?? "internal",
                message: outcomeJSON["message"] as? String ?? "")
        default:
            // "exited" (and any unknown future kind with a code).
            outcome = .exited(Int32(CoreTaskRunner.int(outcomeJSON["code"])))
        }
        let exitValue = json["exit_code"]
        self.init(
            label: label,
            outcome: outcome,
            exitCode: (exitValue is NSNull || exitValue == nil)
                ? nil
                : Int32(CoreTaskRunner.int(exitValue)),
            succeeded: json["succeeded"] as? Bool ?? outcome.succeeded,
            elapsedMs: CoreTaskRunner.uint64(json["elapsed_ms"]),
            lineCount: CoreTaskRunner.int(json["line_count"]),
            problems: ((json["problems"] as? [Any]) ?? [])
                .compactMap { ($0 as? [String: Any]).map(TaskProblem.coreJSON) })
    }
}

/// Runner status snapshot (mirrors `kestrel_task_runner_status`).
struct CoreTaskRunnerStatus: Equatable {
    var running: Bool
    var activeID: UInt64?
    var hasLast: Bool
    var problemCount: Int
    var queuedEvents: Int

    init(
        running: Bool,
        activeID: UInt64?,
        hasLast: Bool,
        problemCount: Int,
        queuedEvents: Int
    ) {
        self.running = running
        self.activeID = (activeID == 0) ? nil : activeID
        self.hasLast = hasLast
        self.problemCount = problemCount
        self.queuedEvents = queuedEvents
    }
}

extension TaskProblem {
    /// Maps one core problem JSON object (`severity`, `message`,
    /// `file`, `line`, `col`, `code`, `kind`, `context`) onto the
    /// panel model. Unknown severity/kind spellings from a newer
    /// core degrade to the nearest panel kind instead of trapping.
    static func coreJSON(_ json: [String: Any]) -> TaskProblem {
        let severity = ProblemSeverity(
            rawValue: json["severity"] as? String ?? "") ?? .error
        let kind = MatcherKind(
            rawValue: json["kind"] as? String ?? "") ?? .clang
        func optionalInt(_ key: String) -> Int? {
            guard let value = json[key], !(value is NSNull) else { return nil }
            return CoreTaskRunner.int(value)
        }
        let context = (json["context"] as? [String]) ?? []
        // Issue #47: lift any Java frame lines a future core
        // exports via `context` into structured stack frames.
        // At the pinned core the Java matcher anchors one frame
        // and leaves `context` empty, so this is a no-op today;
        // the runner view model grafts frames parsed from the
        // raw output onto core problems instead (see
        // `RunProblemDisplay.attachStackFrames`).
        let frames = context.compactMap {
            ProblemStackFrame.parseJavaFrameLine($0.trimmingCharacters(in: .whitespaces))
        }
        return TaskProblem(
            severity: severity,
            message: json["message"] as? String ?? "",
            file: json["file"] as? String,
            line: optionalInt("line"),
            column: optionalInt("col"),
            code: json["code"] as? String,
            kind: kind,
            context: context,
            stackFrames: frames)
    }
}
