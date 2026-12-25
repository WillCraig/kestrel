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
        supportsDap: Bool = true
    ) async throws -> (RemoteDaemonClient, ScriptedDaemonChannel) {
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [sourcePath: "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n"],
            dirs: [root, root + "/src", root + "/.kestrel"],
            supportsDap: supportsDap)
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
}
