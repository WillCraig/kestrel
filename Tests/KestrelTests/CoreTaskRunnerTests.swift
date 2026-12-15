import XCTest
@testable import Kestrel

/// Issue #30: live remote task execution through kestrel-capi.
///
/// `CoreTaskRunner` talks to the real linked core (the unit-test
/// host links `KestrelCore.xcframework` rebuilt from current
/// kestrel-core main), so start/feed/cancel/problems are exercised
/// against the genuine `kestrel_task_runner_*` state machine and
/// genuine `kestrel-remote-proto` frames. The transport tests drive
/// that machine through `CapiExecTransport` + `TaskRunViewModel`
/// with `FakeDaemonChannel` — a scripted daemon speaking the real
/// wire format (the fake transport the issue calls for).
final class CoreTaskRunnerTests: XCTestCase {

    // MARK: - Helpers

    private func gradleSpecJSON(_ task: String) -> String {
        "{\"label\":\"Java: \(task.capitalized) (Gradle)\","
            + "\"command\":\"./gradlew\",\"args\":[\"\(task)\"],"
            + "\"group\":\"\(task == "test" ? "test" : task == "run" ? "run" : "build")\"}"
    }

    private func frameJSON(_ frame: Data) -> [String: Any] {
        guard let json = RemoteProtoFrame.decodeJSON(frame) else {
            XCTFail("frame did not decode as proto JSON: \(frame.count) bytes")
            return [:]
        }
        return json
    }

    private func outputFrame(id: UInt64, stream: String, data: String) -> Data {
        RemoteProtoFrame.encode(json: [
            "type": "output", "id": id, "stream": stream, "data": data,
        ])
    }

    private func exitFrame(id: UInt64, code: Int) -> Data {
        RemoteProtoFrame.encode(json: ["type": "exit", "id": id, "code": code])
    }

    private func errorFrame(id: UInt64, code: String, message: String) -> Data {
        RemoteProtoFrame.encode(json: [
            "type": "error", "id": id, "code": code, "message": message,
        ])
    }

    // MARK: - CoreTaskRunner: start

    func testStartBuildsGradleExecFrame() throws {
        let runner = CoreTaskRunner()
        XCTAssertTrue(runner.isValid)
        let started = try runner.start(
            specJSON: gradleSpecJSON("test"), root: "~/aoc", file: nil, line: -1)
        XCTAssertGreaterThan(started.id, 0)
        let json = frameJSON(started.frame)
        XCTAssertEqual(json["type"] as? String, "exec")
        XCTAssertEqual(CoreTaskRunner.uint64(json["id"]), started.id)
        XCTAssertEqual(json["program"] as? String, "./gradlew")
        XCTAssertEqual(json["args"] as? [String], ["test"])
        // No cwd in the spec: the daemon runs in its workspace root.
        let cwd = json["cwd"]
        XCTAssertTrue(cwd == nil || cwd is NSNull, "cwd was \(String(describing: cwd))")
    }

    func testStartExpandsFileLineCwdAndEnv() throws {
        let runner = CoreTaskRunner()
        let spec = """
        {"label":"Python: Run","command":"python3","args":["$FILE","--line","$LINE"],\
        "cwd":"sub","env":{"PYTHONUNBUFFERED":"1"},"group":"run"}
        """
        let started = try runner.start(
            specJSON: spec, root: "/work/app", file: "day01.py", line: 7)
        let json = frameJSON(started.frame)
        XCTAssertEqual(json["args"] as? [String], ["day01.py", "--line", "7"])
        XCTAssertEqual(json["cwd"] as? String, "/work/app/sub")
        let env = json["env"] as? [[String: Any]] ?? []
        XCTAssertEqual(env.count, 1)
        XCTAssertEqual(env.first?["key"] as? String, "PYTHONUNBUFFERED")
        XCTAssertEqual(env.first?["value"] as? String, "1")
    }

    func testStartRejectsEmptyCommandAndBadJSON() {
        let runner = CoreTaskRunner()
        XCTAssertThrowsError(
            try runner.start(
                specJSON: #"{"label":"Empty","command":""}"#,
                root: "/w", file: nil, line: -1)
        ) { error in
            guard case CoreTaskRunnerError.core(_, let message) = error else {
                return XCTFail("expected core error, got \(error)")
            }
            XCTAssertTrue(
                message.lowercased().contains("empty"),
                "message should explain the empty command: \(message)")
        }
        XCTAssertThrowsError(
            try runner.start(
                specJSON: #"{"label":"Broken"}"#,
                root: "/w", file: nil, line: -1))
        // Failed starts leave the runner idle and reusable.
        XCTAssertNoThrow(
            try runner.start(specJSON: gradleSpecJSON("test"), root: "/w", file: nil, line: -1))
    }

    func testLastErrorMessageReportsCoreFailureAndIsRepeatable() {
        // Wave-2C S5: `lastErrorMessage` frees its out-string on
        // every path (the non-Ok leak is not directly observable,
        // so this pins the behaviour around it): empty before any
        // failure, the core's message after, stable across repeats.
        let runner = CoreTaskRunner()
        XCTAssertEqual(runner.lastErrorMessage(), "")
        XCTAssertThrowsError(
            try runner.start(
                specJSON: #"{"label":"Empty","command":""}"#,
                root: "/w", file: nil, line: -1))
        let message = runner.lastErrorMessage()
        XCTAssertTrue(message.lowercased().contains("empty"),
                      "core message surfaces verbatim: \(message)")
        XCTAssertEqual(runner.lastErrorMessage(), message,
                       "repeated reads are stable")
    }

    func testStartWhileRunningIsRejected() throws {
        let runner = CoreTaskRunner()
        _ = try runner.start(
            specJSON: gradleSpecJSON("test"), root: "/w", file: nil, line: -1)
        XCTAssertThrowsError(
            try runner.start(specJSON: gradleSpecJSON("run"), root: "/w", file: nil, line: -1))
    }

    // MARK: - CoreTaskRunner: start_plan (stdin + timeout)

    func testStartPlanCarriesStdinAndTimeout() throws {
        let runner = CoreTaskRunner()
        let plan = """
        {"compile":null,"run":{"label":"Python: Run day01.py",\
        "program":"python3","args":["-u","day01.py"],"cwd":"/work/app",\
        "stdin_file":"/work/app/inputs/day01.txt","timeout_ms":120000}}
        """
        let started = try runner.startPlan(planJSON: plan, stdin: "7\n8\n")
        XCTAssertGreaterThan(started.id, 0)
        let json = frameJSON(started.frame)
        XCTAssertEqual(json["type"] as? String, "exec")
        XCTAssertEqual(json["program"] as? String, "python3")
        XCTAssertEqual(json["stdin"] as? String, "7\n8\n")
        XCTAssertEqual(CoreTaskRunner.uint64(json["timeout_ms"]), 120_000)
    }

    func testStartPlanRejectsNamedStdinFileWithoutContents() throws {
        let runner = CoreTaskRunner()
        let plan = """
        {"compile":null,"run":{"label":"Python: Run","program":"python3",\
        "args":["-u","day01.py"],"stdin_file":"/w/inputs/day01.txt"}}
        """
        XCTAssertThrowsError(try runner.startPlan(planJSON: plan, stdin: nil)) { error in
            guard case CoreTaskRunnerError.core(_, let message) = error else {
                return XCTFail("expected core error, got \(error)")
            }
            XCTAssertTrue(
                message.lowercased().contains("stdin"),
                "message should name the missing stdin: \(message)")
        }
        // The refused start leaves the runner idle and reusable.
        let bare = """
        {"compile":null,"run":{"label":"Python: Run","program":"python3",\
        "args":["-u","day01.py"]}}
        """
        let started = try runner.startPlan(planJSON: bare, stdin: nil)
        let json = frameJSON(started.frame)
        XCTAssertGreaterThan(started.id, 0)
        XCTAssertNil(json["stdin"] as? String)
    }

    // MARK: - CoreTaskRunner: feed / problems / summary

    func testFeedOutputProblemsAndExit() throws {
        let runner = CoreTaskRunner()
        let started = try runner.start(
            specJSON: #"{"label":"Rust: Build","command":"cargo","args":["build"]}"#,
            root: "/work/app", file: nil, line: -1)
        let id = started.id

        let rustOutput = """
        error[E0308]: mismatched types
          --> src/main.rs:4:13
           |
        4 |     let x: i32 = "hi";
           |                ^^^^ expected integer, found &str

        """
        let fed = try runner.feed(frame: outputFrame(id: id, stream: "stderr", data: rustOutput))
        XCTAssertEqual(fed.outcome, .consumed)
        XCTAssertNil(fed.nextFrame)
        let problems = fed.events.compactMap { event -> TaskProblem? in
            if case .problem(let problem) = event { return problem }
            return nil
        }
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].file, "src/main.rs")
        XCTAssertEqual(problems[0].line, 4)
        XCTAssertEqual(problems[0].column, 13)
        XCTAssertEqual(problems[0].code, "E0308")
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].kind, .rust)
        // The output event itself streams through raw.
        XCTAssertTrue(fed.events.contains {
            if case .output(let stream, let data) = $0 {
                return stream == .stderr && data.contains("mismatched types")
            }
            return false
        })

        let status = try runner.status()
        XCTAssertTrue(status.running)
        XCTAssertEqual(status.activeID, id)
        XCTAssertEqual(status.problemCount, 1)
        XCTAssertEqual(try runner.problems().count, 1)

        let finished = try runner.feed(frame: exitFrame(id: id, code: 101))
        XCTAssertEqual(finished.outcome, .finished)
        XCTAssertEqual(finished.summary?.label, "Rust: Build")
        XCTAssertEqual(finished.summary?.outcome, .exited(101))
        XCTAssertEqual(finished.summary?.succeeded, false)
        XCTAssertEqual(finished.summary?.problems.count, 1)
        XCTAssertTrue(finished.events.contains {
            if case .finished = $0 { return true }
            return false
        })

        let after = try runner.status()
        XCTAssertFalse(after.running)
        XCTAssertTrue(after.hasLast)
        XCTAssertEqual(try runner.lastSummary()?.outcome, .exited(101))
        XCTAssertEqual(try runner.problems().count, 1) // retained after finish
    }

    func testFeedForeignFramesAreIgnored() throws {
        let runner = CoreTaskRunner()
        let started = try runner.start(
            specJSON: gradleSpecJSON("test"), root: "/w", file: nil, line: -1)

        let foreign = try runner.feed(
            frame: outputFrame(id: started.id + 999, stream: "stdout", data: "stray\n"))
        XCTAssertEqual(foreign.outcome, .ignored)
        XCTAssertTrue(foreign.events.isEmpty)

        let ack = try runner.feed(frame: RemoteProtoFrame.encode(json: [
            "type": "ack", "id": 4242,
        ]))
        XCTAssertEqual(ack.outcome, .ignored)
        XCTAssertTrue(try runner.status().running)
    }

    func testFeedMalformedFrameThrowsAndRunnerSurvives() throws {
        let runner = CoreTaskRunner()
        _ = try runner.start(
            specJSON: gradleSpecJSON("test"), root: "/w", file: nil, line: -1)
        XCTAssertThrowsError(try runner.feed(frame: Data()))
        XCTAssertThrowsError(try runner.feed(frame: Data([0, 0, 0, 9, 1, 2, 3])))
        XCTAssertThrowsError(try runner.feed(frame: RemoteProtoFrame.framed(payload: Data("nope".utf8))))
        XCTAssertTrue(try runner.status().running)
    }

    // MARK: - CoreTaskRunner: cancel / rerun

    func testCancelFrameThenCancelledFinish() throws {
        let runner = CoreTaskRunner()
        let started = try runner.start(
            specJSON: gradleSpecJSON("run"), root: "/w", file: nil, line: -1)

        let cancel = try runner.cancel()
        XCTAssertNotNil(cancel)
        let json = frameJSON(cancel!.frame)
        XCTAssertEqual(json["type"] as? String, "cancel")
        XCTAssertEqual(CoreTaskRunner.uint64(json["target"]), started.id)

        let finished = try runner.feed(
            frame: errorFrame(id: started.id, code: "cancelled", message: "cancelled by client"))
        XCTAssertEqual(finished.outcome, .finished)
        guard case .failed(let code, _) = finished.summary?.outcome else {
            return XCTFail("expected failed(cancelled), got \(String(describing: finished.summary?.outcome))")
        }
        XCTAssertEqual(code, "cancelled")
        XCTAssertFalse(try runner.status().running)
    }

    func testCancelAndRerunWhenIdleAreNil() throws {
        let runner = CoreTaskRunner()
        XCTAssertNil(try runner.cancel())
        XCTAssertNil(try runner.rerunLast())
    }

    func testRerunLastReissuesSameTaskWithFreshID() throws {
        let runner = CoreTaskRunner()
        let first = try runner.start(
            specJSON: gradleSpecJSON("test"), root: "/w", file: nil, line: -1)
        _ = try runner.feed(frame: exitFrame(id: first.id, code: 0))

        let rerun = try runner.rerunLast()
        XCTAssertNotNil(rerun)
        XCTAssertNotEqual(rerun!.id, first.id)
        let json = frameJSON(rerun!.frame)
        XCTAssertEqual(json["program"] as? String, "./gradlew")
        XCTAssertEqual(json["args"] as? [String], ["test"])
        XCTAssertTrue(try runner.status().running)
    }

    // MARK: - Frame splitting / hello

    func testFrameSplitterHandlesArbitraryChunking() throws {
        var splitter = FrameSplitter()
        let frame = outputFrame(id: 7, stream: "stdout", data: "hello\n")
        XCTAssertEqual(try splitter.push(frame.prefix(2)), [])
        XCTAssertEqual(try splitter.push(frame[2..<6]), [])
        XCTAssertEqual(try splitter.push(frame[6...]), [frame])

        // Two frames in one chunk come back together, in order.
        let second = exitFrame(id: 7, code: 0)
        XCTAssertEqual(try splitter.push(frame + second), [frame, second])
        XCTAssertEqual(splitter.bufferedCount, 0)
    }

    func testFrameSplitterRejectsOversizedDeclaration() {
        var splitter = FrameSplitter()
        var huge = UInt32(RemoteProtoFrame.maxFrameBytes + 1).bigEndian
        let prefix = Data(bytes: &huge, count: MemoryLayout<UInt32>.size)
        XCTAssertThrowsError(try splitter.push(prefix)) { error in
            guard case FrameSplitterError.frameTooLarge = error else {
                return XCTFail("expected frameTooLarge, got \(error)")
            }
        }
    }

    func testHelloFrameAdvertisesExecWithReservedID() throws {
        let json = frameJSON(RemoteHelloFrame.make())
        XCTAssertEqual(json["type"] as? String, "hello")
        XCTAssertEqual(CoreTaskRunner.uint64(json["id"]), 0)
        // Task hello mirrors RemoteProto.protocolVersion (v2, #57).
        XCTAssertEqual(CoreTaskRunner.int(json["protocol"]), 2)
        let capabilities = json["capabilities"] as? [String: Any]
        XCTAssertEqual(capabilities?["exec"] as? Bool, true)
        // No token configured: the additive field stays off the wire.
        XCTAssertNil(json["auth_token"] as? String)
    }

    func testHelloFrameWithAuthTokenAddsFieldOnlyWhenPresent() throws {
        let withToken = frameJSON(RemoteHelloFrame.make(authToken: "test-token-0123456789"))
        XCTAssertEqual(withToken["auth_token"] as? String, "test-token-0123456789")
        XCTAssertEqual(CoreTaskRunner.uint64(withToken["id"]), 0)
        // An empty token is "no token", never an empty bearer string.
        let empty = frameJSON(RemoteHelloFrame.make(authToken: ""))
        XCTAssertNil(empty["auth_token"] as? String)
        let none = frameJSON(RemoteHelloFrame.make(authToken: nil))
        XCTAssertNil(none["auth_token"] as? String)
    }

    // MARK: - Live transport end to end (fake daemon)

    @MainActor
    private func awaitFinished(
        _ viewModel: TaskRunViewModel,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for _ in 0..<300 where viewModel.isRunning {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertFalse(viewModel.isRunning, "run never finished", file: file, line: line)
    }

    @MainActor
    private func awaitCondition(
        _ description: String,
        file: StaticString = #filePath, line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for: \(description)", file: file, line: line)
    }

    private func makeHost() -> RemoteHost {
        RemoteHost(name: "Builder", host: "builder.local", username: "will")
    }

    @MainActor
    func testLiveGradleRunStreamsOutputProblemsAndExit() async {
        let fake = FakeDaemonChannel()
        fake.execSteps = [
            .output(stream: .stdout, data: "> Task :compileJava\n"),
            .output(stream: .stderr, data: "src/Main.java:14: err"),
            .output(stream: .stderr, data: "or: ';' expected\n"),
            .output(stream: .stdout, data: "BUILD FAILED\n"),
            .exit(code: 1),
        ]
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            spec: TaskSpec(label: "Java: Test (Gradle)", command: "./gradlew", args: ["test"], group: .test),
            context: TaskContext(root: "~/aoc"),
            root: "~/aoc",
            transport: transport)
        await awaitFinished(viewModel)

        // Handshake first, then the exec — genuine frames throughout.
        XCTAssertEqual(fake.sentJSON.compactMap { $0["type"] as? String }, ["hello", "exec"])
        let exec = fake.sentJSON[1]
        XCTAssertEqual(exec["program"] as? String, "./gradlew")
        XCTAssertEqual(exec["args"] as? [String], ["test"])
        // A named task carries no stdin or deadline.
        XCTAssertNil(exec["stdin"] as? String)
        XCTAssertNil(exec["timeout_ms"] as? NSNumber)

        XCTAssertEqual(
            viewModel.outputLines.map(\.text),
            ["> Task :compileJava", "src/Main.java:14: error: ';' expected", "BUILD FAILED"])
        XCTAssertEqual(viewModel.problems.count, 1)
        XCTAssertEqual(viewModel.problems[0].file, "src/Main.java")
        XCTAssertEqual(viewModel.problems[0].line, 14)
        XCTAssertEqual(viewModel.problems[0].kind, .java)
        XCTAssertEqual(viewModel.outcome, .exited(1))
        XCTAssertTrue(viewModel.statusText?.hasPrefix("exit 1 ·") ?? false, viewModel.statusText ?? "nil")
        XCTAssertTrue(fake.isClosed) // transport closes the channel at the end
    }

    @MainActor
    func testLiveRunCarriesStdinTimeoutAndRelativeCwdToDaemon() async {
        // Single-file AoC shape (issue #31): the run step's puzzle
        // input and deadline must reach the daemon Exec frame —
        // the old spec conversion dropped both, so live runs read
        // empty stdin.
        let fake = FakeDaemonChannel()
        fake.execSteps = [.exit(code: 0)]
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(
                label: "Python: Run day01.py",
                command: "python3",
                args: ["-u", "day01.py"],
                cwd: "sub",
                stdin: "7\n8\n",
                stdinFile: "/work/app/inputs/day01.txt",
                timeoutMs: 120_000),
            root: "/work/app",
            transport: transport)
        await awaitFinished(viewModel)

        let exec = fake.sentJSON.first { $0["type"] as? String == "exec" }
        XCTAssertNotNil(exec)
        XCTAssertEqual(exec?["program"] as? String, "python3")
        XCTAssertEqual(exec?["stdin"] as? String, "7\n8\n")
        XCTAssertEqual(CoreTaskRunner.uint64(exec?["timeout_ms"]), 120_000)
        // Relative cwd resolves against the run root, as the old
        // spec start did in the core.
        XCTAssertEqual(exec?["cwd"] as? String, "/work/app/sub")
        XCTAssertEqual(viewModel.outcome, .exited(0))
    }

    @MainActor
    func testLiveRunWithChunkedFrames() async {
        // Daemon bytes arriving a few at a time (SSH/TCP boundaries)
        // must re-frame into the same run.
        let fake = FakeDaemonChannel()
        fake.chunkSize = 3
        fake.execSteps = [
            .output(stream: .stderr, data: "src/Main.java:14: error: ';' expected\n"),
            .exit(code: 1),
        ]
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Build (Gradle)", command: "./gradlew", args: ["build"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.problems.count, 1)
        XCTAssertEqual(viewModel.problems[0].line, 14)
        XCTAssertEqual(viewModel.outcome, .exited(1))
    }

    @MainActor
    func testLiveRunCancelMidRun() async {
        let fake = FakeDaemonChannel()
        fake.autoDeliverSteps = false // withhold the exit until cancelled
        fake.execSteps = [.exit(code: 0)]
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Run (Gradle)", command: "./gradlew", args: ["run"]),
            root: "/w", transport: transport)
        await awaitCondition("exec sent") {
            fake.sentJSON.contains { $0["type"] as? String == "exec" }
        }
        viewModel.cancel()
        await awaitFinished(viewModel)

        XCTAssertTrue(fake.cancelReceived)
        let cancel = fake.sentJSON.first { $0["type"] as? String == "cancel" }
        XCTAssertNotNil(cancel)
        let exec = fake.sentJSON.first { $0["type"] as? String == "exec" }
        XCTAssertEqual(
            CoreTaskRunner.uint64(cancel?["target"]),
            CoreTaskRunner.uint64(exec?["id"]))
        guard case .failed(let code, _) = viewModel.outcome else {
            return XCTFail("expected failed(cancelled), got \(String(describing: viewModel.outcome))")
        }
        XCTAssertEqual(code, "cancelled")
        XCTAssertTrue(viewModel.statusText?.hasPrefix("error cancelled ·") ?? false, viewModel.statusText ?? "nil")
    }

    @MainActor
    func testLiveRunHelloRefusedSendsNoExec() async {
        let fake = FakeDaemonChannel()
        fake.helloReply = .error(code: "unsupported_protocol", message: "protocol 2 required")
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Test (Gradle)", command: "./gradlew", args: ["test"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(fake.sentJSON.compactMap { $0["type"] as? String }, ["hello"])
        guard case .failed(let code, let message) = viewModel.outcome else {
            return XCTFail("expected failure, got \(String(describing: viewModel.outcome))")
        }
        XCTAssertEqual(code, "unsupported_protocol")
        XCTAssertEqual(message, "protocol 2 required")
    }

    @MainActor
    func testLiveRunSendsDaemonTokenInTaskHello() async {
        let fake = FakeDaemonChannel()
        fake.execSteps = [.exit(code: 0)]
        let transport = CapiExecTransport(
            host: makeHost(),
            authTokenProvider: { _ in "test-token-0123456789" },
            channelProvider: { _ in fake })
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Build (Gradle)", command: "./gradlew", args: ["build"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.outcome, .exited(0))
        let hello = fake.sentJSON.first { $0["type"] as? String == "hello" }
        XCTAssertEqual(hello?["auth_token"] as? String, "test-token-0123456789")
    }

    @MainActor
    func testLiveRunAuthenticationRefusedIsDistinctFailure() async {
        let fake = FakeDaemonChannel()
        fake.helloReply = .error(
            code: "forbidden",
            message: "authentication required: missing or incorrect daemon token")
        let transport = CapiExecTransport(
            host: makeHost(),
            authTokenProvider: { _ in "wrong-token-0123456789" },
            channelProvider: { _ in fake })
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Test (Gradle)", command: "./gradlew", args: ["test"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        // The exec is never sent after an auth refusal...
        XCTAssertEqual(fake.sentJSON.compactMap { $0["type"] as? String }, ["hello"])
        // ...and the failure names authentication, not a generic error.
        guard case .failed(let code, let message) = viewModel.outcome else {
            return XCTFail("expected failed(authentication_failed), got \(String(describing: viewModel.outcome))")
        }
        XCTAssertEqual(code, "authentication_failed")
        XCTAssertTrue(message.contains("Authentication failed"), message)
        XCTAssertTrue(
            viewModel.outputLines.contains { $0.text.contains("Authentication failed") },
            "\(viewModel.outputLines.map(\.text))")
    }

    @MainActor
    func testLiveRunChannelCloseFailsRun() async {
        let fake = FakeDaemonChannel()
        fake.autoDeliverSteps = false
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Test (Gradle)", command: "./gradlew", args: ["test"]),
            root: "/w", transport: transport)
        await awaitCondition("exec sent") {
            fake.sentJSON.contains { $0["type"] as? String == "exec" }
        }
        fake.simulateRemoteClose("daemon exited")
        await awaitFinished(viewModel)
        guard case .failed(let code, let message) = viewModel.outcome else {
            return XCTFail("expected failure, got \(String(describing: viewModel.outcome))")
        }
        XCTAssertEqual(code, "unavailable")
        XCTAssertEqual(message, "daemon exited")
    }

    @MainActor
    func testLiveRunEmptyCommandFailsBeforeHello() async {
        let fake = FakeDaemonChannel()
        let transport = CapiExecTransport(host: makeHost()) { _ in fake }
        let viewModel = TaskRunViewModel()
        viewModel.run(
            expanded: ExpandedTask(label: "Broken", command: ""),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertTrue(fake.sentFrames.isEmpty, "no frame may be sent for a task that cannot start")
        guard case .failed(let code, _) = viewModel.outcome else {
            return XCTFail("expected failure, got \(String(describing: viewModel.outcome))")
        }
        XCTAssertEqual(code, "invalid_argument")
        XCTAssertTrue(viewModel.outputLines.contains { $0.text.contains("Couldn't start Broken") })
    }
}
