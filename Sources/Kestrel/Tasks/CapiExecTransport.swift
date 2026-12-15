import Foundation

/// Live remote task execution through kestrel-capi (issue #30).
///
/// Drives the core `KestrelTaskRunner` state machine
/// (`CoreTaskRunner`): the expanded task becomes a spec the core
/// expands/resolves itself, `start` yields the daemon `Exec` frame,
/// daemon response frames are fed back as they stream in, output
/// chunks and core-matched problems flow to the run panel as
/// events, and cancel sends the core's `Cancel` frame. The actual
/// bytes travel over a `RemoteFrameChannel` to the
/// `kestrel-remote` daemon on the configured host; the channel is
/// obtained per run from `channelProvider`.
///
/// Until the SSH channel implementation is linked (issue #24), the
/// provider returns `nil` and runs finish immediately with an
/// honest `unavailable` failure naming the exact command that
/// would run — the same contract the old placeholder transport
/// had, now with the whole core-driven path behind it real and
/// tested against `FakeDaemonChannel`.
///
/// Threading: one session per run, serialised on its own queue
/// (core handles are not thread-safe). Callbacks may fire on that
/// queue; `TaskRunViewModel` already hops to the main actor.
final class CapiExecTransport: RemoteExecTransport {
    private let host: RemoteHost
    private let channelProvider: (RemoteHost) -> RemoteFrameChannel?

    init(
        host: RemoteHost,
        channelProvider: @escaping (RemoteHost) -> RemoteFrameChannel?
    ) {
        self.host = host
        self.channelProvider = channelProvider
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
            Kestrel can't run tasks on \(host.displayName) yet: the SSH \
            connection to the remote host isn't linked into the app. \
            The task is ready to go — it would run `\(preview)` in \
            \(cwd) over SSH once the remote connection lands.
            """)
            onCompletion(.failed(
                code: "unavailable",
                message: "Remote connection is not linked yet (see output)."))
            return NullTaskCancellable()
        }
        let session = CapiExecSession(
            channel: channel,
            hostDisplayName: host.displayName,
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
        onOutput: @escaping (TaskOutputStream, String) -> Void,
        onProblem: @escaping (TaskProblem) -> Void,
        onCompletion: @escaping (TaskRunOutcome) -> Void
    ) {
        self.channel = channel
        self.hostDisplayName = hostDisplayName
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
            let spec = TaskSpec(
                label: task.label,
                command: task.command,
                args: task.args,
                cwd: task.cwd,
                env: task.env,
                group: task.group)
            do {
                let started = try self.runner.start(
                    specJSON: Self.specJSON(spec), root: root,
                    file: nil, line: -1)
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
            self.channel.sendFrame(RemoteHelloFrame.make())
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
                fail(
                    code: json["code"] as? String ?? "unavailable",
                    message: json["message"] as? String
                        ?? "The remote host refused the connection handshake.")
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

    // MARK: - Spec JSON

    /// Encodes one (pre-expanded) task as the spec JSON the core
    /// `start_task` export consumes — the same `TaskSpec` Codable
    /// shape `.kestrel/tasks.json` entries use.
    private static func specJSON(_ spec: TaskSpec) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(spec),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
