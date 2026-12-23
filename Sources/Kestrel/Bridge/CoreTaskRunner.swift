import Foundation
import KestrelCore

/// Swift bridge to the remote-task C ABI in kestrel-core
/// (`kestrel_task_runner_*`, `crates/capi/src/tasks.rs`, core #201,
/// shipped in PR #235 and extended by #237).
///
/// The core runner is a pure frame state machine — it performs no
/// I/O. `start`/`rerunLast`/`cancel` hand back daemon frame bytes
/// (4-byte big-endian length + JSON, the `kestrel-remote-proto`
/// wire format) for the shell to send verbatim;
/// `feed(frame:)` consumes one daemon response frame and returns
/// the streamed events (output chunks, newly matched problems,
/// the finished summary) plus any next-step frame a plan compile
/// step produced. Variable expansion (`$FILE`/`$ROOT`/`$LINE`),
/// cwd resolution, problem matching and run summaries all happen
/// in the core; this type owns only handle lifetime, `KestrelString`
/// byte copies and JSON mapping.
///
/// Not thread-safe (like every core handle): drive one runner from
/// one thread/queue. `CapiExecTransport` serialises calls on its
/// session queue.
///
/// Every `KestrelString` out-parameter is copied into Swift-owned
/// storage and released exactly once with `kestrel_string_free`
/// (freeing a zeroed out is a core-supported no-op).
final class CoreTaskRunner {
    private var handle: OpaquePointer?

    init() {
        handle = kestrel_task_runner_new()
    }

    deinit {
        if let handle {
            _ = kestrel_task_runner_close(handle)
        }
    }

    var isValid: Bool { handle != nil }

    // MARK: - Status codes

    /// `KestrelStatus::Ok` as a raw value.
    static let statusOk: UInt32 = 0
    /// `KestrelStatus::NoEvent` as a raw value (poll queue drained).
    static let statusNoEvent: UInt32 = 7

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw CoreTaskRunnerError.nullHandle }
        return handle
    }

    private func check(_ status: KestrelStatus) throws {
        if status.rawValue == Self.statusOk { return }
        throw CoreTaskRunnerError.core(
            statusRaw: status.rawValue, message: lastErrorMessage())
    }

    /// Best-effort last core error for this handle (empty when the
    /// handle is gone or the getter itself fails). Never throws.
    func lastErrorMessage() -> String {
        guard let handle else { return "" }
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_task_runner_last_error(handle, &out)
        // Free on the non-Ok path too (S5): a failed getter can
        // still have filled `out`; freeing the zeroed string is a
        // core-supported no-op, matching every other helper here.
        guard status.rawValue == Self.statusOk else {
            _ = kestrel_string_free(&out)
            return ""
        }
        return Self.takeString(&out)
    }

    // MARK: - Run control

    /// Starts a task from its spec JSON and returns the `Exec`
    /// frame to send plus the frame's request id.
    ///
    /// `specJSON` is one `TaskSpec` object (`label`/`command`
    /// required). `root` is the workspace root on the daemon host
    /// (relative `cwd` resolves against it, `$ROOT` expands to it);
    /// `file`/`line` feed `$FILE`/`$LINE` (pass `nil`/`-1` for
    /// none). Throws `CoreTaskRunnerError` with the core's
    /// message on failure (empty command, a run already in flight,
    /// malformed spec JSON, …) and leaves the runner untouched.
    func start(
        specJSON: String,
        root: String,
        file: String?,
        line: Int
    ) throws -> (frame: Data, id: UInt64) {
        let runner = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status: KestrelStatus = specJSON.withCString { specPtr in
            root.withCString { rootPtr in
                if let file {
                    return file.withCString { filePtr in
                        kestrel_task_runner_start_task(
                            runner, specPtr, rootPtr, filePtr,
                            Int32(line), kestrelNowMs(), &frame, &requestID)
                    }
                }
                return kestrel_task_runner_start_task(
                    runner, specPtr, rootPtr, nil,
                    Int32(line), kestrelNowMs(), &frame, &requestID)
            }
        }
        let frameData = Self.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Starts a run plan and returns the first step's `Exec`
    /// frame to send plus the frame's request id.
    ///
    /// `planJSON` is one serialized `RunPlan`
    /// (`{"compile":{…}|null,"run":{…}}`, steps in `RunConfig`
    /// shape: `label`/`program`/`args` required, `cwd`/`env`/
    /// `stdin_file`/`timeout_ms` optional). Unlike `start`, the
    /// plan path carries stdin and the per-step deadline into the
    /// `Exec` frame: `stdin` is the puzzle-input contents the
    /// shell read from the run step's `stdin_file`; since core
    /// #720 it attaches to the run step's `Exec` whenever supplied,
    /// and omitting it for a plan that names one is refused
    /// (runner untouched). A compile step runs first; the run step's
    /// `Exec` frame arrives as `feed(frame:)`'s `nextFrame` when
    /// the compile exits 0. Throws `CoreTaskRunnerError` with the
    /// core's message on failure.
    func startPlan(
        planJSON: String,
        stdin: String?
    ) throws -> (frame: Data, id: UInt64) {
        let runner = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status: KestrelStatus = planJSON.withCString { planPtr in
            if let stdin {
                return stdin.withCString { stdinPtr in
                    kestrel_task_runner_start_plan(
                        runner, planPtr, stdinPtr,
                        kestrelNowMs(), &frame, &requestID)
                }
            }
            return kestrel_task_runner_start_plan(
                runner, planPtr, nil,
                kestrelNowMs(), &frame, &requestID)
        }
        let frameData = Self.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Re-issues the last started run with a fresh request id.
    /// Returns `nil` when nothing has run yet (core answers `Ok`
    /// with an empty frame and a zeroed id).
    func rerunLast() throws -> (frame: Data, id: UInt64)? {
        let runner = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = kestrel_task_runner_rerun_last(
            runner, kestrelNowMs(), &frame, &requestID)
        let frameData = Self.takeData(&frame)
        try check(status)
        if frameData.isEmpty || requestID == 0 { return nil }
        return (frameData, requestID)
    }

    /// Builds the `Cancel` frame for the active run. Returns `nil`
    /// when idle. The run finishes when the daemon's terminal
    /// frame for the exec is fed back through `feed(frame:)`.
    func cancel() throws -> (frame: Data, id: UInt64)? {
        let runner = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = kestrel_task_runner_cancel(runner, &frame, &requestID)
        let frameData = Self.takeData(&frame)
        try check(status)
        if frameData.isEmpty { return nil }
        return (frameData, requestID)
    }

    /// Feeds exactly one daemon frame (prefix included) to the
    /// runner and drains the events it queued (output chunks,
    /// newly matched problems, `next_step`, `finished`).
    ///
    /// Frames for a foreign id, `Ack`s and frames while idle are
    /// reported as `FeedResult.outcome == .ignored`, never an
    /// error. Malformed input throws (the runner is untouched).
    /// On `.next` (a plan step succeeded) `nextFrame` carries the
    /// run step's `Exec` frame to send.
    func feed(frame: Data) throws -> CoreTaskFeedResult {
        let runner = try requireHandle()
        var frameOut = KestrelString(ptr: nil, len: 0)
        var effectsOut = KestrelString(ptr: nil, len: 0)
        let status: KestrelStatus = frame.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self).baseAddress
            return kestrel_task_runner_feed_frame(
                runner, bytes, frame.count, kestrelNowMs(),
                &frameOut, &effectsOut)
        }
        let nextFrame = Self.takeData(&frameOut)
        let effectsData = Self.takeData(&effectsOut)
        try check(status)

        var outcome: CoreTaskFeedResult.Outcome = .ignored
        var summary: CoreRunSummary?
        if let effects = Self.jsonObject(effectsData),
           let name = effects["outcome"] as? String {
            switch name {
            case "consumed": outcome = .consumed
            case "next": outcome = .next
            case "finished": outcome = .finished
            default: outcome = .ignored
            }
            if let summaryJSON = effects["summary"] as? [String: Any] {
                summary = CoreRunSummary(json: summaryJSON)
            }
        }

        // Drain every queued event (output/problem/finished).
        var events: [CoreTaskEvent] = []
        while let event = try nextEvent() {
            events.append(event)
        }
        return CoreTaskFeedResult(
            outcome: outcome,
            summary: summary,
            nextFrame: nextFrame.isEmpty ? nil : nextFrame,
            events: events)
    }

    /// Pops the oldest queued event, or `nil` when drained.
    func nextEvent() throws -> CoreTaskEvent? {
        let runner = try requireHandle()
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_task_runner_next_event(runner, &out)
        if status.rawValue == Self.statusNoEvent {
            Self.takeData(&out) // zeroed; free is a no-op, keeps pairing obvious
            return nil
        }
        let data = Self.takeData(&out)
        try check(status)
        guard let json = Self.jsonObject(data),
              let kind = json["kind"] as? String else { return nil }
        switch kind {
        case "output":
            let streamName = json["stream"] as? String ?? "stdout"
            let text = json["data"] as? String ?? ""
            return .output(
                stream: streamName == "stderr" ? .stderr : .stdout,
                data: text)
        case "problem":
            guard let problemJSON = json["problem"] as? [String: Any] else {
                return nil
            }
            return .problem(TaskProblem.coreJSON(problemJSON))
        case "next_step":
            return .nextStep(id: Self.uint64(json["id"]))
        case "finished":
            guard let summaryJSON = json["summary"] as? [String: Any],
                  let parsed = CoreRunSummary(json: summaryJSON) else {
                return nil
            }
            return .finished(parsed)
        default:
            return nil
        }
    }

    // MARK: - State accessors

    /// Problems matched so far (active run, or the last finished
    /// run's retained problems).
    func problems() throws -> [TaskProblem] {
        let runner = try requireHandle()
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_task_runner_problems(runner, &out)
        let data = Self.takeData(&out)
        try check(status)
        guard let array = Self.jsonArray(data) else { return [] }
        return array.compactMap { ($0 as? [String: Any]).map(TaskProblem.coreJSON) }
    }

    /// The last finished run's summary, or `nil` when no run has
    /// finished (core answers JSON `null`).
    func lastSummary() throws -> CoreRunSummary? {
        let runner = try requireHandle()
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_task_runner_last_summary(runner, &out)
        let data = Self.takeData(&out)
        try check(status)
        guard let json = Self.jsonObject(data) else { return nil }
        return CoreRunSummary(json: json)
    }

    /// Runner status snapshot (running?, active id, problem and
    /// queued-event counts).
    func status() throws -> CoreTaskRunnerStatus {
        let runner = try requireHandle()
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_task_runner_status(runner, &out)
        let data = Self.takeData(&out)
        try check(status)
        let json = Self.jsonObject(data) ?? [:]
        return CoreTaskRunnerStatus(
            running: json["running"] as? Bool ?? false,
            activeID: Self.uint64(json["active_id"]),
            hasLast: json["has_last"] as? Bool ?? false,
            problemCount: Self.int(json["problem_count"]),
            queuedEvents: Self.int(json["queued_events"]))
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
