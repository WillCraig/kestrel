import XCTest
@testable import Kestrel

/// Issue #194: app-side DAP session journey against the scripted fake
/// daemon (which speaks real DAP frames over the dap_* daemon channel),
/// plus capability gating, breakpoint resends, stepping and the
/// window-scoped debug model with `.kestrel/launch.json` discovery.
@MainActor
final class RemoteDapSessionTests: XCTestCase {
    private let root = "/remote/ws"
    private var sourcePath: String { root + "/src/main.swift" }

    private func waitUntil(
        timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeClient(
        supportsDap: Bool = true, dapMultiThread: Bool = false,
        dapExtraCapabilities: [String: Any] = [:]
    ) async throws -> (RemoteDaemonClient, ScriptedDaemonChannel) {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [sourcePath: "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n"],
            dirs: [root, root + "/src", root + "/.kestrel"],
            supportsDap: supportsDap,
            dapMultiThread: dapMultiThread,
            dapExtraCapabilities: dapExtraCapabilities)
        let client = RemoteDaemonClient()
        try await client.connect(channel: fake)
        return (client, fake)
    }

    private func fakeLaunchConfiguration() -> LaunchConfiguration {
        LaunchConfiguration(
            name: "Fake Swift",
            type: "fake",
            request: "launch",
            program: "${workspaceRoot}/src/main.swift",
            args: ["--demo"],
            cwd: "${workspaceRoot}",
            env: ["MODE": "test"],
            adapter: "python3",
            adapterArgs: ["fake.py"])
    }

    private func resolvedFakeLaunch() throws -> ResolvedDebugLaunch {
        try fakeLaunchConfiguration()
            .resolve(workspaceRoot: root, activeFile: sourcePath).get()
    }

    private func isStopped(_ session: RemoteDapSession) -> Bool {
        if case .stopped = session.state { return true }
        return false
    }

    // MARK: - Full fake-adapter journey

    func testFakeAdapterJourneyInitializeBreakpointStopVariablesContinue() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())

        let stopped = await waitUntil {
            session.stoppedLocation != nil && session.variablesByReference[1000] != nil
        }
        XCTAssertTrue(stopped, "session never reached the stopped state")
        guard case .stopped(let reason, let threadID, let location) = session.state else {
            return XCTFail("expected stopped state, got \(session.state)")
        }
        XCTAssertEqual(reason, "breakpoint")
        XCTAssertEqual(threadID, 1)
        XCTAssertEqual(location?.path, sourcePath, "stopped location must be a host path")
        XCTAssertEqual(location?.line, 7)

        // Handshake + breakpoint requests reached the adapter in order.
        let commands = fake.dapCommandsReceived()
        for expected in ["initialize", "launch", "setBreakpoints", "configurationDone"] {
            XCTAssertTrue(commands.contains(expected), "missing \(expected) in \(commands)")
        }
        XCTAssertLessThan(
            commands.firstIndex(of: "setBreakpoints") ?? Int.max,
            commands.firstIndex(of: "configurationDone") ?? Int.min)
        XCTAssertEqual(fake.dapBreakpointsReceived()[sourcePath], [7])
        let launchArgs = try XCTUnwrap(fake.dapLaunchArgumentsReceived().first)
        XCTAssertEqual(launchArgs["program"] as? String, sourcePath)
        XCTAssertEqual((launchArgs["args"] as? [String]) ?? [], ["--demo"])
        XCTAssertEqual(launchArgs["cwd"] as? String, root)
        XCTAssertEqual((launchArgs["env"] as? [String: Any])?["MODE"] as? String, "test")

        // Adapter capabilities and breakpoint verification are recorded.
        XCTAssertTrue(session.capabilities?.supportsConfigurationDoneRequest == true)
        XCTAssertEqual(session.breakpointsByPath[sourcePath]?.count, 1)
        XCTAssertEqual(session.breakpointsByPath[sourcePath]?.first?.verified, true)

        // threads -> stackTrace -> scopes -> variables.
        XCTAssertEqual(session.threads, [DAPThread(id: 1, name: "main")])
        XCTAssertEqual(session.stackFrames.count, 1)
        XCTAssertEqual(session.stackFrames[0].name, "main")
        XCTAssertEqual(session.stackFrames[0].line, 7)
        XCTAssertEqual(session.scopes.map(\.name), ["Locals", "Globals"])
        let locals = try XCTUnwrap(session.variablesByReference[1000])
        XCTAssertEqual(locals.map(\.name), ["x", "obj"])
        XCTAssertEqual(locals[0].value, "42")
        XCTAssertEqual(locals[1].variablesReference, 1001)
        // Nested children load lazily on expand, once.
        XCTAssertNil(session.variablesByReference[1001])
        await session.expandVariables(reference: 1001)
        XCTAssertEqual(session.variablesByReference[1001]?.first?.name, "field")
        XCTAssertEqual(session.variablesByReference[1001]?.first?.value, "hello")
        let variablesRequestsBefore = fake.dapCommandsReceived().filter { $0 == "variables" }.count
        await session.expandVariables(reference: 1001)
        let variablesRequestsAfter = fake.dapCommandsReceived().filter { $0 == "variables" }.count
        XCTAssertEqual(variablesRequestsAfter, variablesRequestsBefore)

        // Step over: next -> response + stopped(step) at the next line.
        await session.stepOver()
        let stepped = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 8
            }
            return false
        }
        XCTAssertTrue(stepped, "step over did not reach line 8, state \(session.state)")
        XCTAssertTrue(fake.dapCommandsReceived().contains("next"))

        // Continue: response + exited/terminated events; session ends.
        await session.continueExecution()
        let terminated = await waitUntil {
            if case .terminated(let code) = session.state { return code == 0 }
            return false
        }
        XCTAssertTrue(terminated, "continue did not terminate, state \(session.state)")
        XCTAssertTrue(fake.dapCommandsReceived().contains("continue"))
        let disconnected = await waitUntil { fake.dapDisconnectsReceived() == 1 }
        XCTAssertTrue(disconnected, "terminated session did not send disconnect")
        await client.disconnect()
    }

    // MARK: - Capability gate

    func testOldDaemonWithoutDapCapabilityReportsTooOld() async throws {
        let (client, fake) = try await makeClient(supportsDap: false)
        let session = RemoteDapSession(client: client)
        do {
            try await session.start(launch: try resolvedFakeLaunch())
            XCTFail("expected capability failure")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("Host daemon too old"),
                error.localizedDescription)
        }
        if case .failed(let message) = session.state {
            XCTAssertTrue(message.contains("Host daemon too old"), message)
        } else {
            XCTFail("expected failed state, got \(session.state)")
        }
        XCTAssertTrue(fake.dapCommandsReceived().isEmpty)
        XCTAssertTrue(fake.dapLaunchArgumentsReceived().isEmpty)
        await client.disconnect()
    }

    // MARK: - Breakpoint updates

    func testBreakpointsRecordedBeforeStartAndResentOnUpdateAndClear() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        // Before start: recorded, not sent.
        await session.updateBreakpoints(path: sourcePath, lines: [5])
        XCTAssertTrue(fake.dapCommandsReceived().isEmpty)
        XCTAssertEqual(session.breakpointLinesByPath[sourcePath], [5])

        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { self.isStopped(session) }
        XCTAssertTrue(stopped)
        XCTAssertEqual(fake.dapBreakpointsReceived()[sourcePath], [5])

        // Live update resends the whole file's sorted lines and stores the
        // adapter's verified answer.
        await session.updateBreakpoints(path: sourcePath, lines: [7, 3])
        let updated = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [3, 7] }
        XCTAssertTrue(updated)
        let verified = session.breakpointsByPath[sourcePath] ?? []
        XCTAssertEqual(verified.map(\.line), [3, 7])
        XCTAssertTrue(verified.allSatisfy(\.verified))

        // Clearing sends an empty setBreakpoints and drops the adapter result.
        await session.updateBreakpoints(path: sourcePath, lines: [])
        let cleared = await waitUntil {
            fake.dapBreakpointsReceived()[sourcePath] == []
        }
        XCTAssertTrue(cleared)
        XCTAssertEqual(session.breakpointsByPath[sourcePath]?.isEmpty, true)
        XCTAssertEqual(fake.dapBreakpointsReceived()[sourcePath]?.isEmpty, true)
        await session.stop()
        await client.disconnect()
    }

    // MARK: - Step / pause / frame selection / stop

    func testStepInStepOutPauseSelectFrameAndStop() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let initialStop = await waitUntil { session.stoppedLocation?.line == 7 }
        XCTAssertTrue(initialStop)

        await session.stepIn()
        let steppedIn = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 8
            }
            return false
        }
        XCTAssertTrue(steppedIn)
        await session.stepOver()
        let steppedOver = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 9
            }
            return false
        }
        XCTAssertTrue(steppedOver)
        await session.stepOut()
        let steppedOut = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 10
            }
            return false
        }
        XCTAssertTrue(steppedOut)
        await session.pause()
        let paused = await waitUntil {
            if case .stopped(let reason, _, _) = session.state { return reason == "pause" }
            return false
        }
        XCTAssertTrue(paused)
        await session.selectFrame(100)
        XCTAssertEqual(session.scopes.map(\.name), ["Locals", "Globals"])
        let commands = fake.dapCommandsReceived()
        for expected in ["stepIn", "next", "stepOut", "pause", "scopes"] {
            XCTAssertTrue(commands.contains(expected), "missing \(expected) in \(commands)")
        }

        await session.stop()
        if case .terminated = session.state {} else {
            XCTFail("expected terminated after stop, got \(session.state)")
        }
        let disconnected = await waitUntil { fake.dapDisconnectsReceived() >= 1 }
        XCTAssertTrue(disconnected)
        await client.disconnect()
    }

    // MARK: - Debug console (phase 2)

    func testDebugConsoleCollectsOutputEventsAdapterStderrAndClears() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { session.isStopped && session.variablesByReference[1000] != nil }
        XCTAssertTrue(stopped)

        // Adapter process stderr arrives via the daemon's dap_stderr frame.
        fake.emitDapAdapterStderr("adapter log line\n")
        // DAP output events: stdout chunks join per stream, stderr/console
        // keep their own kinds and never interleave partial lines.
        fake.emitDapOutput(category: "stdout", output: "hello ")
        fake.emitDapOutput(category: "stdout", output: "world\n")
        fake.emitDapOutput(category: "stdout", output: "partial")
        fake.emitDapOutput(category: "stderr", output: "warn line\n")
        fake.emitDapOutput(category: "console", output: "adapter console\n")
        fake.emitDapOutput(category: "stdout", output: " rest\n")
        let collected = await waitUntil {
            session.consoleLines.contains { $0.text == "hello world" && $0.stream == .stdout }
                && session.consoleLines.contains { $0.text == "warn line" && $0.stream == .stderr }
                && session.consoleLines.contains { $0.text == "adapter console" && $0.stream == .console }
                && session.consoleLines.contains { $0.text == "adapter log line" && $0.stream == .adapter }
                && session.consoleLines.contains { $0.text == "partial rest" && $0.stream == .stdout }
        }
        XCTAssertTrue(collected, "console lines: \(session.consoleLines)")
        XCTAssertEqual(session.outputLines, session.consoleLines.map(\.text))

        // Clear button empties the console; the session stays live.
        session.clearConsole()
        XCTAssertTrue(session.consoleLines.isEmpty)
        XCTAssertTrue(session.isActive)

        // Debuggee stdout/stderr output events emitted during continue are
        // routed to the same console.
        await session.continueExecution()
        let terminated = await waitUntil {
            if case .terminated = session.state {
                return session.consoleLines.contains {
                    $0.text == "debuggee stdout" && $0.stream == .stdout
                } && session.consoleLines.contains {
                    $0.text == "debuggee stderr" && $0.stream == .stderr
                }
            }
            return false
        }
        XCTAssertTrue(terminated, "console lines: \(session.consoleLines), state \(session.state)")
        await client.disconnect()
    }

    // MARK: - Evaluate and watch (phase 2)

    func testEvaluateConsoleWatchRefreshAndErrors() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { session.isStopped && session.scopes.isEmpty == false }
        XCTAssertTrue(stopped)
        XCTAssertTrue(session.canEvaluate)

        let outcome = await session.evaluateConsole("x + 1")
        XCTAssertEqual(outcome.result, "43")
        XCTAssertEqual(outcome.type, "int")
        XCTAssertTrue(outcome.isSuccess)
        XCTAssertEqual(session.lastEvaluation, outcome)
        XCTAssertTrue(session.consoleLines.contains { $0.text == "> x + 1" })
        XCTAssertTrue(session.consoleLines.contains { $0.text == "43" })

        let failed = await session.evaluateConsole("missing")
        XCTAssertFalse(failed.isSuccess)
        XCTAssertTrue(failed.error?.contains("no variable named missing") == true, failed.error ?? "nil")
        XCTAssertTrue(session.consoleLines.contains {
            $0.text.contains("no variable named missing") && $0.stream == .stderr
        })

        let empty = await session.evaluateConsole("   ")
        XCTAssertFalse(empty.isSuccess)

        // Console evaluate used repl context and the selected stopped frame.
        let repl = try XCTUnwrap(
            fake.dapEvaluateArgumentsReceived().first { ($0["expression"] as? String) == "x + 1" })
        XCTAssertEqual(repl["context"] as? String, "repl")
        XCTAssertEqual((repl["frameId"] as? NSNumber)?.intValue, 100)

        // Watch list: add evaluates immediately, step refreshes on the new
        // stop, remove drops the row.
        XCTAssertTrue(session.addWatch("counter"))
        XCTAssertFalse(session.addWatch("counter"), "duplicate watch must be rejected")
        let watched = await waitUntil {
            session.watches.first?.result == "7" && session.watches.first?.isLoading == false
        }
        XCTAssertTrue(watched, "watches: \(session.watches)")
        let watchRequest = try XCTUnwrap(
            fake.dapEvaluateArgumentsReceived().last { ($0["expression"] as? String) == "counter" })
        XCTAssertEqual(watchRequest["context"] as? String, "watch")

        await session.stepOver()
        let refreshed = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 8
                    && session.watches.first?.result == "8"
            }
            return false
        }
        XCTAssertTrue(refreshed, "watch did not refresh on stop: \(session.watches), \(session.state)")

        session.removeWatch("counter")
        XCTAssertTrue(session.watches.isEmpty)
        await session.stop()
        await client.disconnect()
    }

    // MARK: - Thread picker and frame selection (phase 2)

    func testThreadPickerAndFrameSelectionDriveScopesAndWatches() async throws {
        let (client, fake) = try await makeClient(dapMultiThread: true)
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil {
            session.isStopped && session.stackFrames.count == 2
                && session.variablesByReference[1000] != nil
        }
        XCTAssertTrue(stopped, "state \(session.state)")
        XCTAssertEqual(session.threads.map(\.name), ["main", "worker"])
        XCTAssertEqual(session.selectedThreadID, 1)
        XCTAssertEqual(session.selectedFrameID, 100)
        XCTAssertEqual(session.stackFrames.map(\.name), ["main", "helper"])
        XCTAssertEqual(session.scopes.map(\.name), ["Locals", "Globals"])

        XCTAssertTrue(session.addWatch("counter"))
        let watched = await waitUntil {
            session.watches.first?.result == "7" && session.watches.first?.isLoading == false
        }
        XCTAssertTrue(watched)

        // Selecting another thread loads that thread's stack and its top
        // frame's scopes/variables; watches re-evaluate in that frame.
        await session.selectThread(2)
        let worker = await waitUntil {
            session.selectedThreadID == 2 && session.selectedFrameID == 200
                && session.scopes.map(\.name) == ["WorkerLocals"]
                && session.variablesByReference[2000]?.first?.value == "render"
                && (fake.dapEvaluateArgumentsReceived().last?["frameId"] as? NSNumber)?.intValue == 200
        }
        XCTAssertTrue(worker, "scope \(session.scopes) vars \(session.variablesByReference)")
        XCTAssertEqual(session.stackFrames.map(\.name), ["workerLoop"])

        // Selecting a non-top frame on thread 1 swaps scopes, variables and
        // the watch evaluation frame.
        await session.selectThread(1)
        let back = await waitUntil {
            session.selectedFrameID == 100 && session.stackFrames.count == 2
        }
        XCTAssertTrue(back)
        await session.selectFrame(101)
        let helper = await waitUntil {
            session.selectedFrameID == 101
                && session.scopes.map(\.name) == ["HelperLocals"]
                && session.variablesByReference[1010]?.first?.value == "99"
                && (fake.dapEvaluateArgumentsReceived().last?["frameId"] as? NSNumber)?.intValue == 101
        }
        XCTAssertTrue(helper, "scope \(session.scopes) vars \(session.variablesByReference)")
        await session.stop()
        await client.disconnect()
    }

    func testExceptionInfoIsFetchedOnlyForExceptionStopWithCapability() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { session.isStopped && session.scopes.isEmpty == false }
        XCTAssertTrue(stopped)
        XCTAssertTrue(session.capabilities?.supportsExceptionInfoRequest == true)
        XCTAssertNil(session.exceptionInfo)
        XCTAssertFalse(fake.dapCommandsReceived().contains("exceptionInfo"))

        fake.emitDapStopped(reason: "exception", threadID: 1)
        let exception = await waitUntil {
            if case .stopped(let reason, _, _) = session.state {
                return reason == "exception" && session.exceptionInfo != nil
            }
            return false
        }
        XCTAssertTrue(exception, "state \(session.state), info \(String(describing: session.exceptionInfo))")
        XCTAssertEqual(session.exceptionInfo?.exceptionID, "TestException")
        XCTAssertEqual(session.exceptionInfo?.detailMessage, "boom at line 7")
        XCTAssertTrue(fake.dapCommandsReceived().contains("exceptionInfo"))

        await session.stop()
        await client.disconnect()
    }

    // MARK: - Conditional breakpoints, hit count, log message (phase 3)

    func testConditionalHitAndLogBreakpointsSentOnlyWithCapabilities() async throws {
        let (client, fake) = try await makeClient(dapExtraCapabilities: [
            "supportsConditionalBreakpoints": true,
            "supportsHitConditionalBreakpoints": true,
            "supportsLogPoints": true,
        ])
        let session = RemoteDapSession(client: client)
        session.seedBreakpointSpecs([sourcePath: [
            BreakpointSpec(
                line: 3, condition: "  x > 1 ", hitCount: "3", logMessage: "x=\\(x)"),
            BreakpointSpec(line: 7),
        ]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { self.isStopped(session) }
        XCTAssertTrue(stopped, "session never stopped, state \(session.state)")

        let payloads = try XCTUnwrap(fake.dapBreakpointPayloadsReceived()[sourcePath])
        XCTAssertEqual(payloads.count, 2)
        XCTAssertEqual(payloads[0]["line"] as? Int, 3)
        XCTAssertEqual(payloads[0]["condition"] as? String, "x > 1")
        XCTAssertEqual(payloads[0]["hitCondition"] as? String, "3")
        XCTAssertEqual(payloads[0]["logMessage"] as? String, "x=\\(x)")
        XCTAssertEqual(payloads[1]["line"] as? Int, 7)
        XCTAssertNil(payloads[1]["condition"])
        XCTAssertNil(payloads[1]["hitCondition"])
        XCTAssertNil(payloads[1]["logMessage"])

        // Live edit resends just the changed condition; cleared fields
        // disappear from the wire payload and the line is now a log point.
        await session.updateBreakpoints(path: sourcePath, specs: [
            BreakpointSpec(line: 3, condition: "y == 2"),
            BreakpointSpec(line: 7, logMessage: "hit"),
        ])
        let resent = await waitUntil {
            let updated = fake.dapBreakpointPayloadsReceived()[sourcePath] ?? []
            return updated.count == 2
                && updated[0]["condition"] as? String == "y == 2"
                && updated[0]["hitCondition"] == nil
                && updated[0]["logMessage"] == nil
                && updated[1]["logMessage"] as? String == "hit"
        }
        XCTAssertTrue(resent, "payloads: \(String(describing: fake.dapBreakpointPayloadsReceived()))")
        await session.stop()
        await client.disconnect()
    }

    func testBreakpointOptionsDroppedWhenAdapterLacksCapabilitiesAndNotedInUI() async throws {
        let capabilities: [String: Any] = [
            "supportsConditionalBreakpoints": false,
            "supportsHitConditionalBreakpoints": false,
            "supportsLogPoints": false,
        ]
        let (client, fake) = try await makeClient(dapExtraCapabilities: capabilities)
        let session = RemoteDapSession(client: client)
        session.seedBreakpointSpecs([sourcePath: [
            BreakpointSpec(line: 3, condition: "x > 1", hitCount: "2", logMessage: "hi"),
            BreakpointSpec(line: 7),
        ]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { self.isStopped(session) }
        XCTAssertTrue(stopped)

        // Options are dropped silently from setBreakpoints, lines remain.
        let payloads = try XCTUnwrap(fake.dapBreakpointPayloadsReceived()[sourcePath])
        XCTAssertEqual(payloads.map { $0["line"] as? Int }, [3, 7])
        for payload in payloads {
            XCTAssertNil(payload["condition"])
            XCTAssertNil(payload["hitCondition"])
            XCTAssertNil(payload["logMessage"])
        }
        XCTAssertEqual(session.breakpointsByPath[sourcePath]?.count, 2)
        XCTAssertNil(session.failureMessage)

        // The stored settings survive for a future capable adapter, and
        // the model exposes a notice explaining what wasn't sent.
        XCTAssertEqual(session.breakpointSpecsByPath[sourcePath]?.first?.condition, "x > 1")
        let suiteName = "com.willcraig.kestrel.tests.debugmodel.capnotice.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = BreakpointStore(defaults: defaults, scopeKey: "notice")
        let model = DebugWorkspaceModel(breakpoints: store)
        let remoteSession = RemoteWorkspaceSession()
        let host = RemoteHost(
            name: "Fake Host", host: "fake.local", username: "will", roots: [root])
        let modelFake = ScriptedDaemonChannel(
            root: root,
            files: [sourcePath: "line1\nline2\nline3\nline4\nline5\nline6\nline7\n"],
            dirs: [root, root + "/src", root + "/.kestrel"],
            dapExtraCapabilities: capabilities)
        await remoteSession.connect(host: host, channelFactory: { _, _ in modelFake })
        await remoteSession.openFolder(at: root)
        XCTAssertTrue(model.toggleBreakpoint(path: sourcePath, line: 3))
        XCTAssertTrue(model.updateBreakpoint(
            path: sourcePath, line: 3,
            condition: "x > 1", hitCount: "2", logMessage: "hi"))
        let config = LaunchConfiguration(
            name: "Fake", type: "fake", request: "launch",
            program: "${workspaceRoot}/src/main.swift",
            adapter: "python3", adapterArgs: ["fake.py"])
        let started = await model.startDebugging(
            configuration: config, remoteSession: remoteSession, activeFile: sourcePath)
        XCTAssertNotNil(started)
        let modelStopped = await waitUntil { model.stoppedLocation?.line == 3 }
        XCTAssertTrue(modelStopped)
        let notice = try XCTUnwrap(model.breakpointCapabilityNotice)
        XCTAssertTrue(notice.contains("conditional breakpoints"), notice)
        XCTAssertTrue(notice.contains("hit-count conditions"), notice)
        XCTAssertTrue(notice.contains("log points"), notice)
        let modelPayload = try XCTUnwrap(modelFake.dapBreakpointPayloadsReceived()[sourcePath]?.first)
        XCTAssertNil(modelPayload["condition"])
        XCTAssertNil(modelPayload["hitCondition"])
        XCTAssertNil(modelPayload["logMessage"])

        await model.stopDebugging()
        remoteSession.disconnect()
        try? await Task.sleep(nanoseconds: 20_000_000)
        await session.stop()
        await client.disconnect()
    }

    // MARK: - Adapter→client requests (phase 3)

    func testAdapterSourceRequestReadsHostFileAndSessionContinues() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { self.isStopped(session) }
        XCTAssertTrue(stopped)

        fake.emitDapAdapterRequest(command: "source", arguments: [
            "source": ["name": "main.swift", "path": sourcePath],
        ])
        let responded = await waitUntil {
            fake.dapResponsesReceived().contains { $0["command"] as? String == "source" }
        }
        XCTAssertTrue(responded, "responses: \(fake.dapResponsesReceived())")
        let response = try XCTUnwrap(
            fake.dapResponsesReceived().first { $0["command"] as? String == "source" })
        XCTAssertEqual(response["type"] as? String, "response")
        XCTAssertEqual(response["success"] as? Bool, true)
        let body = try XCTUnwrap(response["body"] as? [String: Any])
        XCTAssertEqual(body["content"] as? String, "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n")
        XCTAssertEqual(body["mimeType"] as? String, "text/x-swift")
        XCTAssertNotNil(response["request_seq"] as? NSNumber)

        // The session is still live after serving the request: stepping
        // still works and no failure notice was posted.
        XCTAssertNil(session.failureMessage)
        await session.stepOver()
        let stepped = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 8
            }
            return false
        }
        XCTAssertTrue(stepped, "state \(session.state)")
        await session.stop()
        await client.disconnect()
    }

    func testAdapterSourceFailuresAndUnsupportedRequestsRespondWithDAPErrors() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { self.isStopped(session) }
        XCTAssertTrue(stopped)

        // Missing host file: error response, session stays alive.
        fake.emitDapAdapterRequest(command: "source", arguments: [
            "source": ["path": root + "/src/missing.swift"],
        ])
        let missing = await waitUntil {
            fake.dapResponsesReceived().contains {
                $0["command"] as? String == "source" && ($0["success"] as? Bool) == false
            }
        }
        XCTAssertTrue(missing, "responses: \(fake.dapResponsesReceived())")
        let missingResponse = try XCTUnwrap(fake.dapResponsesReceived().first {
            $0["command"] as? String == "source" && ($0["success"] as? Bool) == false
        })
        XCTAssertFalse((missingResponse["message"] as? String ?? "").isEmpty)
        let errorBody = try XCTUnwrap(
            (missingResponse["body"] as? [String: Any])?["error"] as? [String: Any])
        XCTAssertTrue((errorBody["format"] as? String ?? "").contains("Couldn't read source"))
        XCTAssertEqual(errorBody["showUser"] as? Bool, true)
        XCTAssertNotNil(errorBody["id"] as? NSNumber)

        // sourceReference-only source has no host path to read.
        fake.emitDapAdapterRequest(command: "source", arguments: [
            "source": ["name": "memory", "sourceReference": 7],
        ])
        let referenced = await waitUntil {
            fake.dapResponsesReceived().contains {
                ($0["command"] as? String) == "source"
                    && ($0["message"] as? String ?? "").contains("source reference 7")
            }
        }
        XCTAssertTrue(referenced, "responses: \(fake.dapResponsesReceived())")

        // runInTerminal gets a graceful unsupported error (never hangs).
        fake.emitDapAdapterRequest(command: "runInTerminal", arguments: [
            "kind": "integrated", "args": ["/bin/sh"], "cwd": root,
        ])
        let terminal = await waitUntil {
            fake.dapResponsesReceived().contains { $0["command"] as? String == "runInTerminal" }
        }
        XCTAssertTrue(terminal, "responses: \(fake.dapResponsesReceived())")
        let terminalResponse = try XCTUnwrap(fake.dapResponsesReceived().first {
            $0["command"] as? String == "runInTerminal"
        })
        XCTAssertEqual(terminalResponse["success"] as? Bool, false)
        XCTAssertTrue(
            (terminalResponse["message"] as? String ?? "").contains("runInTerminal is not supported"),
            terminalResponse["message"] as? String ?? "nil")

        // Unknown adapter request also gets a DAP error response.
        fake.emitDapAdapterRequest(command: "startDebugging", arguments: [:])
        let unknown = await waitUntil {
            fake.dapResponsesReceived().contains { $0["command"] as? String == "startDebugging" }
        }
        XCTAssertTrue(unknown, "responses: \(fake.dapResponsesReceived())")
        let unknownResponse = try XCTUnwrap(fake.dapResponsesReceived().first {
            $0["command"] as? String == "startDebugging"
        })
        XCTAssertEqual(unknownResponse["success"] as? Bool, false)
        XCTAssertTrue(
            (unknownResponse["message"] as? String ?? "").contains("not supported by Kestrel"))

        // Still alive and stopped after all the failures.
        XCTAssertTrue(session.isStopped)
        XCTAssertNil(session.failureMessage)
        await session.stepOver()
        let stepped = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "step" && location?.line == 8
            }
            return false
        }
        XCTAssertTrue(stepped, "state \(session.state)")
        await session.stop()
        await client.disconnect()
    }

    // MARK: - Restart / restartFrame capability gating (phase 3)

    func testRestartAndRestartFrameNoOpWithoutCapability() async throws {
        let (client, fake) = try await makeClient()
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil { self.isStopped(session) }
        XCTAssertTrue(stopped)
        XCTAssertFalse(session.canRestart)
        XCTAssertFalse(session.canRestartFrame)

        await session.restart()
        await session.restartFrame()
        // Give any stray request a moment; none should be sent.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let commands = fake.dapCommandsReceived()
        XCTAssertFalse(commands.contains("restart"), "commands: \(commands)")
        XCTAssertFalse(commands.contains("restartFrame"), "commands: \(commands)")
        XCTAssertTrue(fake.dapRestartArgumentsReceived().isEmpty)
        XCTAssertTrue(fake.dapRestartFrameArgumentsReceived().isEmpty)
        XCTAssertTrue(session.isStopped)
        XCTAssertNil(session.failureMessage)
        await session.stop()
        await client.disconnect()
    }

    func testRestartAndRestartFrameRunWhenAdapterAdvertisesCapabilities() async throws {
        let (client, fake) = try await makeClient(dapExtraCapabilities: [
            "supportsRestartRequest": true,
            "supportsRestartFrame": true,
        ])
        let session = RemoteDapSession(client: client)
        session.seedBreakpoints([sourcePath: [7]])
        try await session.start(launch: try resolvedFakeLaunch())
        let stopped = await waitUntil {
            self.isStopped(session) && session.selectedFrameID == 100
        }
        XCTAssertTrue(stopped, "state \(session.state)")
        XCTAssertTrue(session.canRestart)
        XCTAssertTrue(session.canRestartFrame)

        await session.restart()
        let restarted = await waitUntil {
            if case .stopped(let reason, _, let location) = session.state {
                return reason == "entry" && location?.line == 7
                    && session.selectedFrameID == 100
            }
            return false
        }
        XCTAssertTrue(restarted, "state \(session.state), commands: \(fake.dapCommandsReceived())")
        XCTAssertTrue(fake.dapCommandsReceived().contains("restart"))
        let restartArguments = try XCTUnwrap(fake.dapRestartArgumentsReceived().first)
        let launchArgs = try XCTUnwrap(restartArguments["arguments"] as? [String: Any])
        XCTAssertEqual(launchArgs["program"] as? String, sourcePath)
        XCTAssertEqual(launchArgs["args"] as? [String], ["--demo"])
        XCTAssertTrue(session.isStopped)
        XCTAssertTrue(session.canRestartFrame, "frame info refreshed after restart")

        await session.restartFrame()
        let frameRestarted = await waitUntil {
            if case .stopped(let reason, _, _) = session.state { return reason == "restart" }
            return false
        }
        XCTAssertTrue(frameRestarted, "state \(session.state), commands: \(fake.dapCommandsReceived())")
        let frameArguments = try XCTUnwrap(fake.dapRestartFrameArgumentsReceived().first)
        XCTAssertEqual((frameArguments["frameId"] as? NSNumber)?.intValue, 100)
        XCTAssertNil(session.failureMessage)
        await session.stop()
        await client.disconnect()
    }

    // MARK: - Window model + remote workspace discovery

    func testDebugWorkspaceModelDiscoversLaunchJSONAndDrivesSession() async throws {
        let launchJSON = """
        {
          "configurations": [
            {
              "name": "Fake App",
              "type": "fake",
              "request": "launch",
              "program": "${workspaceRoot}/src/main.swift",
              "args": ["--demo"],
              "cwd": "${workspaceRoot}",
              "env": { "MODE": "test" },
              "adapter": "python3",
              "adapterArgs": ["fake.py"]
            }
          ]
        }
        """
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [
                sourcePath: "line1\nline2\nline3\nline4\nline5\nline6\nline7\n",
                root + "/.kestrel/launch.json": launchJSON,
            ],
            dirs: [root, root + "/src", root + "/.kestrel"])
        let remoteSession = RemoteWorkspaceSession()
        let host = RemoteHost(
            name: "Fake Host", host: "fake.local", username: "will", roots: [root])
        await remoteSession.connect(host: host, channelFactory: { _, _ in fake })
        XCTAssertTrue(remoteSession.isConnected)
        await remoteSession.openFolder(at: root)
        XCTAssertEqual(remoteSession.openWorkspace?.rootPath, root)

        let suiteName = "com.willcraig.kestrel.tests.debugmodel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = DebugWorkspaceModel(
            breakpoints: BreakpointStore(defaults: defaults, scopeKey: "model"))

        await model.refreshLaunchConfigurations(using: remoteSession)
        XCTAssertNil(model.launchConfigError)
        XCTAssertTrue(model.launchConfigurations.contains { $0.name == "Fake App" })
        XCTAssertTrue(
            model.launchConfigurations.contains { $0.name == LaunchConfiguration.builtInConfigurations[0].name })

        // Breakpoint toggled before any session is persisted in the model.
        XCTAssertTrue(model.toggleBreakpoint(path: sourcePath, line: 7))
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [7])

        let configuration = try XCTUnwrap(
            model.launchConfigurations.first { $0.name == "Fake App" })
        let started = await model.startDebugging(
            configuration: configuration, remoteSession: remoteSession,
            activeFile: sourcePath)
        XCTAssertNotNil(started)
        XCTAssertTrue(model.isActive)
        let stopped = await waitUntil { model.stoppedLocation?.line == 7 }
        XCTAssertTrue(stopped, "model never stopped, state \(model.state)")
        XCTAssertEqual(model.stoppedLocation?.path, sourcePath)
        XCTAssertTrue(model.statusText.contains("Stopped (breakpoint)"), model.statusText)
        XCTAssertEqual(fake.dapBreakpointsReceived()[sourcePath], [7])
        let launchArgs = try XCTUnwrap(fake.dapLaunchArgumentsReceived().first)
        XCTAssertEqual(launchArgs["program"] as? String, sourcePath)

        // Toggling during a live session resends setBreakpoints.
        XCTAssertTrue(model.toggleBreakpoint(path: sourcePath, line: 4))
        let resent = await waitUntil {
            fake.dapBreakpointsReceived()[sourcePath] == [4, 7]
        }
        XCTAssertTrue(resent, "live breakpoint toggle was not resent")

        // Open/save/edit resync resends the same tracked lines.
        let setRequestsBefore = fake.dapCommandsReceived().filter { $0 == "setBreakpoints" }.count
        model.resendBreakpoints(forPath: sourcePath)
        let resentAfterResync = await waitUntil {
            fake.dapCommandsReceived().filter { $0 == "setBreakpoints" }.count
                == setRequestsBefore + 1
        }
        XCTAssertTrue(resentAfterResync, "resendBreakpoints did not resend")
        XCTAssertEqual(fake.dapBreakpointsReceived()[sourcePath], [4, 7])

        await model.stopDebugging()
        if case .terminated = model.state {} else {
            XCTFail("expected terminated after stopDebugging, got \(model.state)")
        }
        XCTAssertFalse(model.isActive)
        remoteSession.disconnect()
        await clientDrain(remoteSession)
    }

    private func clientDrain(_ remoteSession: RemoteWorkspaceSession) async {
        // Give disconnect()'s fire-and-forget actor call a turn to run.
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    func testDebugWorkspaceModelReportsPreconditionWithoutWorkspace() async {
        let model = DebugWorkspaceModel(breakpoints: BreakpointStore(defaults: nil))
        let configuration = LaunchConfiguration.builtInConfigurations[0]
        let started = await model.startDebugging(
            configuration: configuration,
            remoteSession: RemoteWorkspaceSession(),
            activeFile: "/w/main.swift")
        XCTAssertNil(started)
        XCTAssertTrue(
            model.notice?.contains("Connect to a remote host") == true,
            model.notice ?? "nil notice")
        XCTAssertEqual(model.statusText, "No debug session")
    }

    @MainActor
    func testDebugWorkspaceModelStoresWatchesAndDelegatesConsoleAndEvaluate() async throws {
        let launchJSON = """
        {"configurations": [{
          "name": "Fake App", "type": "fake", "request": "launch",
          "program": "${workspaceRoot}/src/main.swift",
          "adapter": "python3", "adapterArgs": ["fake.py"]
        }]}
        """
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [sourcePath: "line1\nline2\nline3\nline4\nline5\nline6\nline7\n",
                    root + "/.kestrel/launch.json": launchJSON],
            dirs: [root, root + "/src", root + "/.kestrel"])
        let remoteSession = RemoteWorkspaceSession()
        let host = RemoteHost(
            name: "Fake Host", host: "fake.local", username: "will", roots: [root])
        await remoteSession.connect(host: host, channelFactory: { _, _ in fake })
        await remoteSession.openFolder(at: root)
        let suiteName = "com.willcraig.kestrel.tests.debugmodel.watches.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = DebugWorkspaceModel(
            breakpoints: BreakpointStore(defaults: defaults, scopeKey: "watches"))

        // Watches added before a session persist on the model and seed the
        // next started session, evaluating as soon as it stops.
        XCTAssertTrue(model.addWatch("x + 1"))
        XCTAssertFalse(model.addWatch("x + 1"))
        XCTAssertEqual(model.watchExpressions, ["x + 1"])
        await model.refreshLaunchConfigurations(using: remoteSession)
        let config = try XCTUnwrap(
            model.launchConfigurations.first { $0.name == "Fake App" })
        _ = await model.startDebugging(
            configuration: config, remoteSession: remoteSession, activeFile: sourcePath)
        let stopped = await waitUntil {
            model.session?.watches.first?.result == "43"
        }
        XCTAssertTrue(stopped, "watches: \(String(describing: model.session?.watches))")

        XCTAssertTrue(model.addWatch("counter"))
        let second = await waitUntil {
            model.session?.watches.count == 2
                && model.session?.watches.last?.result == "7"
        }
        XCTAssertTrue(second)
        model.removeWatch("counter")
        XCTAssertEqual(model.watchExpressions, ["x + 1"])
        XCTAssertEqual(model.session?.watches.map(\.expression), ["x + 1"])

        let outcome = await model.evaluateConsole("x + 1")
        XCTAssertEqual(outcome?.result, "43")
        let consoleCount = model.session?.consoleLines.count ?? 0
        XCTAssertGreaterThan(consoleCount, 0)
        model.clearConsole()
        XCTAssertEqual(model.session?.consoleLines.count, 0)

        // Selecting a thread through the model delegates to the session.
        await model.selectThread(1)
        await model.stopDebugging()
        remoteSession.disconnect()
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}
