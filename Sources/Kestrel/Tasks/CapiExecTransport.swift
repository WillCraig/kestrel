import Foundation

/// Live remote task execution through kestrel-capi (issue #30).
///
/// Drives the core `KestrelTaskRunner` state machine
/// (`CoreTaskRunner`): the expanded task becomes a one-step run
/// plan started through `start_plan`, so the step's stdin
/// (puzzle input) and deadline reach the daemon `Exec` frame —
/// the spec start (`start_task`) has neither field. Daemon
/// response frames are fed back as they stream in, output
/// chunks and core-matched problems flow to the run panel as
/// events, and cancel sends the core's `Cancel` frame. The actual
/// bytes travel over a `RemoteFrameChannel` to the
/// `kestrel-remote` daemon on the configured host; the channel is
/// obtained per run from `channelProvider`.
///
/// The provider vends the TCP daemon channel (issue #24); a host
/// with no reachable endpoint finishes runs with an honest
/// `unavailable` failure naming the exact command that would run.
/// The whole core-driven path is tested against
/// `FakeDaemonChannel`.
///
/// Threading: one session per run, serialised on its own queue
/// (core handles are not thread-safe). Callbacks may fire on that
/// queue; `TaskRunViewModel` already hops to the main actor.
final class CapiExecTransport: RemoteExecTransport {
    private let host: RemoteHost
    private let channelProvider: (RemoteHost) -> RemoteFrameChannel?
    private let authTokenProvider: (RemoteHost) -> String?

    /// - Parameter authTokenProvider: resolves the host's daemon
    ///   token (Keychain) for the task Hello. Declared before
    ///   `channelProvider` so existing trailing-closure call sites
    ///   keep binding the channel factory. Defaults to no token.
    init(
        host: RemoteHost,
        authTokenProvider: @escaping (RemoteHost) -> String? = { _ in nil },
        channelProvider: @escaping (RemoteHost) -> RemoteFrameChannel?
    ) {
        self.host = host
        self.channelProvider = channelProvider
        self.authTokenProvider = authTokenProvider
    }

    func execute(
        task: ExpandedTask,
        root: String,
        file: String?,
        line: Int?,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onProblem: @escaping (TaskProblem) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) -> TaskCancellable {
        guard let channel = channelProvider(host) else {
            let cwd = resolveExecCwd(root: root, cwd: task.cwd) ?? root
            let preview = task.commandLinePreview
            onOutput(.stderr, """
            Kestrel can't run tasks on \(host.displayName) yet: no \
            connection could be opened to its kestrel-remote daemon. \
            The task is ready to go — it would run `\(preview)` in \
            \(cwd) once the host's daemon endpoint is reachable.
            """)
            onCompletion(.failed(
                code: "unavailable",
                message: "Remote connection unavailable (see output)."))
            return NullTaskCancellable()
        }
        let session = CapiExecSession(
            channel: channel,
            hostDisplayName: host.displayName,
            authToken: authTokenProvider(host),
            onOutput: onOutput,
            onProblem: onProblem,
            onCompletion: onCompletion)
        // Note: `file`/`line` are not forwarded to the core. The
        // task arrives already expanded by `TaskRunViewModel`
        // against the same context, so the core start is called
        // with no `$FILE`/`$LINE` substitution of its own — the
        // pre-expanded values are final.
        session.start(task: task, root: root)
        return session
    }
}

/// One live run: owns the per-run `CoreTaskRunner`, the frame
/// channel, the hello handshake and re-framing state.
private final class CapiExecSession: TaskCancellable {
    private let queue = DispatchQueue(label: "kestrel.capi-exec-session")
    private let channel: RemoteFrameChannel
    private let runner = CoreTaskRunner()
    private let hostDisplayName: String
    private let authToken: String?
    private let onOutput: (TaskOutputStream, String) -> Void
    private let onProblem: (TaskProblem) -> Void
    private let onCompletion: (TaskRunOutcome) -> Void

    private var splitter = FrameSplitter()
    private var awaitingHello = true
    private var pendingExecFrame: Data?
    private var finished = false
    private var started = false

    init(
        channel: RemoteFrameChannel,
        hostDisplayName: String,
        authToken: String? = nil,
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onProblem: @escaping (TaskProblem) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) {
        self.channel = channel
        self.hostDisplayName = hostDisplayName
        self.authToken = authToken
        self.onOutput = onOutput
        self.onProblem = onProblem
        self.onCompletion = onCompletion
    }

    func start(task: ExpandedTask, root: String) {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.channel.onData = { [weak self] data in
                self?.queue.async { [weak self] in self?.handleData(data) }
            }
            self.channel.onClose = { [weak self] reason in
                self?.queue.async { [weak self] in self?.handleClose(reason) }
            }
            do {
                let started = try self.runner.startPlan(
                    planJSON: Self.planJSON(task: task, root: root),
                    stdin: task.stdin)
                self.pendingExecFrame = started.frame
            } catch let error as CoreTaskRunnerError {
                let code: String
                switch error {
                case .nullHandle: code = "internal"
                case .core: code = "invalid_argument"
                }
                self.fail(
                    code: code,
                    message: error.localizedDescription,
                    outputLine: "Couldn't start \(task.label): \(error.localizedDescription)")
                return
            } catch {
                self.fail(
                    code: "internal",
                    message: "\(error)",
                    outputLine: "Couldn't start \(task.label): \(error)")
                return
            }
            self.channel.sendFrame(RemoteHelloFrame.make(authToken: self.authToken))
        }
    }

    /// Asks the core for the `Cancel` frame and sends it. The run
    /// finishes when the daemon's terminal `cancelled` frame is
    /// fed back (the fake and real daemons both answer cancel that
    /// way); a channel that closes first finishes it from
    /// `handleClose` instead.
    func cancel() {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            do {
                if let cancelFrame = try self.runner.cancel() {
                    self.channel.sendFrame(cancelFrame.frame)
                }
            } catch {
                self.fail(
                    code: "internal",
                    message: "Couldn't cancel the task: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Channel events (on `queue`)

    private func handleData(_ data: Data) {
        guard !finished else { return }
        let frames: [Data]
        do {
            frames = try splitter.push(data)
        } catch {
            fail(
                code: "unavailable",
                message: "The remote host sent data that isn't a Kestrel frame stream (\(error.localizedDescription)).")
            return
        }
        for frame in frames {
            handleFrame(frame)
            if finished { break }
        }
    }

    private func handleFrame(_ frame: Data) {
        guard let json = RemoteProtoFrame.decodeJSON(frame),
              let type = json["type"] as? String else {
            fail(
                code: "internal",
                message: "The remote host sent an unreadable frame.")
            return
        }
        if awaitingHello {
            if type == "pong" {
                awaitingHello = false
                if let execFrame = pendingExecFrame {
                    pendingExecFrame = nil
                    channel.sendFrame(execFrame)
                }
                return
            }
            if type == "error" {
                let code = json["code"] as? String ?? "unavailable"
                let message = json["message"] as? String
                    ?? "The remote host refused the connection handshake."
                // A `--require-token` refusal is its own failure kind,
                // not a generic handshake error: say what to fix.
                if code == "forbidden",
                   message.range(of: "authentication", options: .caseInsensitive) != nil {
                    fail(
                        code: "authentication_failed",
                        message: "Authentication failed: the daemon token was missing or incorrect. Set the same shared-secret token on \(hostDisplayName) (KESTREL_REMOTE_TOKEN, with --require-token) and in this host's settings in Remote Hosts.",
                        outputLine: "Authentication failed — the daemon refused this session's token before granting exec. Check the host's daemon token in Remote Hosts against KESTREL_REMOTE_TOKEN on \(hostDisplayName).")
                    return
                }
                fail(code: code, message: message)
                return
            }
            // Any other frame before the pong (an ack, a stray
            // response) falls through: the core runner ignores
            // foreign ids, so feeding it is harmless.
        }

        let result: CoreTaskFeedResult
        do {
            result = try runner.feed(frame: frame)
        } catch {
            fail(
                code: "internal",
                message: "Couldn't process output from \(hostDisplayName): \(error.localizedDescription)")
            return
        }
        for event in result.events {
            if finished { break }
            switch event {
            case .output(let stream, let data):
                onOutput(stream, data)
            case .problem(let problem):
                onProblem(problem)
            case .nextStep:
                // The feed result carries the step's frame below.
                break
            case .finished(let summary):
                finish(outcome: summary.outcome)
            }
        }
        if finished { return }
        if result.outcome == .finished {
            finish(outcome: result.summary?.outcome
                ?? .failed(code: "internal", message: "Run finished without a summary."))
            return
        }
        if let nextFrame = result.nextFrame {
            channel.sendFrame(nextFrame)
        }
    }

    private func handleClose(_ reason: String?) {
        guard !finished else { return }
        fail(
            code: "unavailable",
            message: reason
                ?? "The connection to \(hostDisplayName) closed before the task finished.")
    }

    // MARK: - Termination (exactly once)

    private func finish(outcome: TaskRunOutcome) {
        guard !finished else { return }
        finished = true
        onCompletion(outcome)
        channel.close()
    }

    private func fail(code: String, message: String, outputLine: String? = nil) {
        guard !finished else { return }
        finished = true
        if let outputLine {
            onOutput(.stderr, outputLine)
        }
        onCompletion(.failed(code: code, message: message))
        channel.close()
    }

    // MARK: - Run plan JSON

    /// Encodes one (pre-expanded) task as the one-step run-plan
    /// JSON the core `start_plan` export consumes
    /// (`{"compile":null,"run":{…}}`, steps in `RunConfig` shape).
    ///
    /// The plan step carries the task's stdin contents'
    /// declaring file (`stdin_file`) exactly when contents are
    /// present: the core accepts the `start_plan` stdin argument
    /// only when the step names a `stdin_file`, and refuses a
    /// named file with no contents. Contents were already read
    /// by the shell (see `expandedTasks(for:…)`), so the path is
    /// that local declaration — a marker when the caller inlined
    /// contents without a file — and never reaches the daemon;
    /// the text itself travels as the `stdin` argument. A task
    /// whose input file was unreadable has contents `nil` and
    /// runs bare, as before. `cwd` is resolved against `root`
    /// here because plan steps carry a final working directory
    /// (the spec start resolved relative `cwd` in the core).
    private static func planJSON(task: ExpandedTask, root: String) -> String {
        let stdinFile: String?
        if task.stdin != nil {
            stdinFile = task.stdinFile ?? "<stdin>"
        } else {
            stdinFile = nil
        }
        let step = RunPlanStepJSON(
            label: task.label,
            program: task.command,
            args: task.args,
            cwd: resolveExecCwd(root: root, cwd: task.cwd),
            env: task.env.isEmpty ? nil : task.env,
            stdinFile: stdinFile,
            timeoutMs: task.timeoutMs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(RunPlanJSON(run: step)),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

/// One `RunConfig` step as the core `start_plan` export consumes
/// it. `label`/`program`/`args` are always present; the optional
/// fields encode only when set (empty `env` omitted, mirroring
/// the core's serde `skip_serializing_if`).
private struct RunPlanStepJSON: Encodable {
    var label: String
    var program: String
    var args: [String]
    var cwd: String?
    var env: [String: String]?
    var stdinFile: String?
    var timeoutMs: UInt64?

    private enum CodingKeys: String, CodingKey {
        case label, program, args, cwd, env
        case stdinFile = "stdin_file"
        case timeoutMs = "timeout_ms"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(program, forKey: .program)
        try container.encode(args, forKey: .args)
        try container.encodeIfPresent(cwd, forKey: .cwd)
        try container.encodeIfPresent(env, forKey: .env)
        try container.encodeIfPresent(stdinFile, forKey: .stdinFile)
        try container.encodeIfPresent(timeoutMs, forKey: .timeoutMs)
    }
}

/// A serialized `RunPlan` with no compile step: this transport
/// starts one expanded task per run (the view model sequences
/// plan steps), so `compile` is always explicit `null`.
private struct RunPlanJSON: Encodable {
    var run: RunPlanStepJSON

    private enum CodingKeys: String, CodingKey {
        case compile, run
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeNil(forKey: .compile)
        try container.encode(run, forKey: .run)
    }
}
