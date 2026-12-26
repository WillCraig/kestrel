import XCTest
@testable import Kestrel

/// Issue #194: DAP message codec, model parsing, host-path resolution,
/// launch configuration and breakpoint persistence contracts.
final class DAPCodecTests: XCTestCase {
    // MARK: - Message codec

    func testMessageRoundTripForRequestResponseAndEvent() throws {
        let request = DAPMessage(
            seq: 3, type: .request, command: "setBreakpoints",
            body: .object([
                "source": .object(["path": .string("/w/src/main.swift")]),
                "breakpoints": .array([.object(["line": .int(4)])]),
            ]))
        let response = DAPMessage(
            seq: 9, type: .response, command: "setBreakpoints", requestSeq: 3,
            success: false, message: "no such source")
        let event = DAPMessage(
            seq: 10, type: .event, event: "stopped",
            body: .object(["reason": .string("breakpoint"), "threadId": .int(1)]))
        for message in [request, response, event] {
            let frame = try message.encodeFrame()
            let text = String(decoding: frame, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("Content-Length: "), text)
            XCTAssertTrue(text.contains("\r\n\r\n"), text)
            var decoder = DAPFrameDecoder()
            decoder.append(frame)
            XCTAssertEqual(try decoder.nextMessage(), message)
            XCTAssertEqual(decoder.bufferedByteCount, 0)
        }
        // Wire field names: requests use `arguments`; responses/events `body`.
        let requestText = String(decoding: try request.encodeFrame(), as: UTF8.self)
        XCTAssertTrue(requestText.contains("\"arguments\""), requestText)
        XCTAssertFalse(requestText.contains("\"body\""), requestText)
        let responseText = String(decoding: try response.encodeFrame(), as: UTF8.self)
        XCTAssertTrue(responseText.contains("\"request_seq\":3"), responseText)
        XCTAssertTrue(responseText.contains("\"success\":false"), responseText)
        let eventText = String(decoding: try event.encodeFrame(), as: UTF8.self)
        XCTAssertTrue(eventText.contains("\"event\":\"stopped\""), eventText)
    }

    func testEncoderPreservesIntegerAndDoubleValues() throws {
        let message = DAPMessage(
            seq: 1, type: .request, command: "stackTrace",
            body: .object([
                "threadId": .int(7), "levels": .int(20), "ratio": .double(0.5),
                "flag": .bool(true), "missing": .null,
            ]))
        let decoded = try roundTrip(message)
        XCTAssertEqual(decoded, message)
        XCTAssertEqual(decoded.body?["threadId"], .int(7))
        XCTAssertEqual(decoded.body?["threadId"]?.intValue, 7)
        XCTAssertEqual(decoded.body?["ratio"], .double(0.5))
        XCTAssertTrue(decoded.body?["flag"]?.boolValue == true)
        XCTAssertEqual(decoded.body?["missing"], .null)
    }

    func testDecoderHandlesArbitraryChunkSplitsAndMultipleMessages() throws {
        let messages = [
            DAPMessage(seq: 1, type: .request, command: "initialize", body: .object([:])),
            DAPMessage(
                seq: 2, type: .response, command: "initialize", requestSeq: 1,
                success: true, body: .object(["supportsConfigurationDoneRequest": .bool(true)])),
            DAPMessage(
                seq: 3, type: .event, event: "initialized"),
            DAPMessage(
                seq: 4, type: .event, event: "output",
                body: .object(["output": .string("héllo €\n"), "category": .string("stdout")])),
        ]
        var stream = Data()
        for message in messages {
            stream.append(try message.encodeFrame())
        }
        // Every single split point (header, body, multibyte JSON, between frames).
        for split in 0...stream.count {
            var decoder = DAPFrameDecoder()
            decoder.append(stream.prefix(split))
            var decoded: [DAPMessage] = []
            while let message = try decoder.nextMessage() { decoded.append(message) }
            decoder.append(stream.dropFirst(split))
            while let message = try decoder.nextMessage() { decoded.append(message) }
            XCTAssertEqual(decoded, messages, "split at \(split)")
        }
        // Byte-at-a-time feed.
        var decoder = DAPFrameDecoder()
        var decoded: [DAPMessage] = []
        for byte in stream {
            decoder.append([byte])
            while let message = try decoder.nextMessage() { decoded.append(message) }
        }
        XCTAssertEqual(decoded, messages)
    }

    func testDecoderRejectsMalformedHeadersAndBodies() {
        func expectError(_ text: String, _ expected: DAPCodecError, file: StaticString = #filePath, line: UInt = #line) {
            var decoder = DAPFrameDecoder()
            decoder.append(Data(text.utf8))
            XCTAssertThrowsError(try decoder.nextMessage(), file: file, line: line) { error in
                XCTAssertEqual(error as? DAPCodecError, expected, file: file, line: line)
            }
        }
        expectError("X-Other: 2\r\n\r\n{}", .missingContentLength)
        expectError("Content-Length: nope\r\n\r\n{}", .invalidContentLength("nope"))
        expectError("Content-Length: -3\r\n\r\n{}", .invalidContentLength("-3"))
        expectError("Content-Length: 99999999\r\n\r\n", .messageTooLarge(99_999_999))
        expectError("Content-Length: 2\r\n\r\n[]", .malformedMessage("missing seq"))
        expectError("Content-Length: 5\r\n\r\n{bad}", .malformedMessage("invalid JSON body"))
        // Not enough bytes yet: nil, not an error.
        var partial = DAPFrameDecoder()
        partial.append(Data("Content-Length: 10\r\n\r\n{\"seq\":1".utf8))
        XCTAssertNil(try? partial.nextMessage())
    }

    func testMalformedEnvelopeFieldsRejected() throws {
        let bad: [String] = [
            #"{"seq":1,"type":"request"}"#,
            #"{"seq":1,"type":"response","command":"x","request_seq":1}"#,
            #"{"seq":1,"type":"event"}"#,
            #"{"type":"event","event":"x"}"#,
            #"{"seq":1,"type":"bogus"}"#,
        ]
        for json in bad {
            let data = Data(json.utf8)
            let value = try JSONDecoder().decode(DAPValue.self, from: data)
            XCTAssertThrowsError(try DAPMessage(json: value), "expected reject: \(json)")
        }
    }

    private func roundTrip(_ message: DAPMessage) throws -> DAPMessage {
        var decoder = DAPFrameDecoder()
        decoder.append(try message.encodeFrame())
        return try XCTUnwrap(try decoder.nextMessage())
    }

    // MARK: - Typed model parsing

    func testModelParsersReadBodiesAndTolerateMissingFields() {
        let threads = DAPThread.list(from: .object([
            "threads": .array([
                .object(["id": .int(1), "name": .string("main")]),
                .object(["id": .int(2)]),
            ]),
        ]))
        XCTAssertEqual(threads, [DAPThread(id: 1, name: "main"), DAPThread(id: 2, name: "Thread 2")])

        let frames = DAPStackFrame.list(from: .object([
            "stackFrames": .array([
                .object([
                    "id": .int(100), "name": .string("solve"),
                    "source": .object(["name": .string("main.swift"), "path": .string("/w/main.swift")]),
                    "line": .int(12), "column": .int(5),
                ]),
                .object(["id": .int(101), "name": .string("unknown")]),
            ]),
        ]))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].source?.path, "/w/main.swift")
        XCTAssertEqual(frames[0].line, 12)
        XCTAssertEqual(frames[0].column, 5)
        XCTAssertNil(frames[1].source)
        XCTAssertEqual(frames[1].line, 1)

        let scopes = DAPScope.list(from: .object([
            "scopes": .array([
                .object(["name": .string("Locals"), "variablesReference": .int(1000)]),
                .object(["name": .string("Globals"), "variablesReference": .int(0), "expensive": .bool(true)]),
            ]),
        ]))
        XCTAssertEqual(scopes.map(\.name), ["Locals", "Globals"])
        XCTAssertEqual(scopes[0].variablesReference, 1000)
        XCTAssertTrue(scopes[1].expensive)

        let variables = DAPVariable.list(from: .object([
            "variables": .array([
                .object([
                    "name": .string("x"), "value": .string("42"),
                    "type": .string("int"), "variablesReference": .int(0),
                ]),
                .object(["name": .string("obj"), "variablesReference": .int(1001)]),
            ]),
        ]))
        XCTAssertEqual(variables[0].value, "42")
        XCTAssertFalse(variables[0].hasChildren)
        XCTAssertTrue(variables[1].hasChildren)

        let breakpoints = DAPBreakpoint.list(from: .object([
            "breakpoints": .array([
                .object(["id": .int(1), "verified": .bool(true), "line": .int(7)]),
                .object(["verified": .bool(false), "message": .string("no code at line")]),
            ]),
        ]))
        XCTAssertEqual(breakpoints[0], DAPBreakpoint(id: 1, verified: true, line: 7, message: nil))
        XCTAssertFalse(breakpoints[1].verified)
        XCTAssertEqual(breakpoints[1].message, "no code at line")

        let stopped = DAPStoppedEvent(body: .object([
            "reason": .string("breakpoint"), "threadId": .int(1),
            "allThreadsStopped": .bool(true), "description": .string("hit"),
        ]))
        XCTAssertEqual(stopped.reason, "breakpoint")
        XCTAssertEqual(stopped.threadID, 1)
        XCTAssertTrue(stopped.allThreadsStopped)
        XCTAssertEqual(stopped.description, "hit")

        let capabilities = DAPCapabilities(body: .object([
            "supportsConfigurationDoneRequest": .bool(true),
            "supportsConditionalBreakpoints": .bool(true),
        ]))
        XCTAssertTrue(capabilities.supportsConfigurationDoneRequest)
        XCTAssertTrue(capabilities.supportsConditionalBreakpoints)
        XCTAssertFalse(capabilities.supportsTerminateRequest)
        XCTAssertEqual(DAPExitedEvent(body: .object(["exitCode": .int(3)])).exitCode, 3)
    }

    // MARK: - Host path resolution

    func testHostPathResolverAlwaysYieldsHostPaths() {
        XCTAssertEqual(
            DebugHostPathResolver.resolve(path: "/remote/ws/src/main.swift", workspaceRoot: "/remote/ws"),
            "/remote/ws/src/main.swift")
        XCTAssertEqual(
            DebugHostPathResolver.resolve(path: "src/main.swift", workspaceRoot: "/remote/ws"),
            "/remote/ws/src/main.swift")
        XCTAssertEqual(
            DebugHostPathResolver.resolve(path: "file:///remote/ws/src/a%20b.swift", workspaceRoot: "/remote/ws"),
            "/remote/ws/src/a b.swift")
        XCTAssertEqual(
            DebugHostPathResolver.resolve(path: "/remote/ws/src/../lib/a.swift", workspaceRoot: "/remote/ws"),
            "/remote/ws/lib/a.swift")
        XCTAssertEqual(
            DebugHostPathResolver.resolve(path: "./main.swift", workspaceRoot: "/remote/ws/"),
            "/remote/ws/main.swift")
        XCTAssertNil(DebugHostPathResolver.resolve(path: "", workspaceRoot: "/remote/ws"))
        XCTAssertNil(DebugHostPathResolver.resolve(path: "   ", workspaceRoot: "/remote/ws"))
        // Relative escapes stay host-relative and are not silently clamped.
        XCTAssertEqual(
            DebugHostPathResolver.resolve(path: "../other/a.swift", workspaceRoot: "/remote/ws"),
            "/remote/other/a.swift")
    }

    // MARK: - Launch configuration

    private let launchJSON = """
    {
      "version": "0.2.0",
      "configurations": [
        {
          "name": "Debug Main",
          "type": "lldb",
          "request": "launch",
          "program": "${workspaceRoot}/src/main.swift",
          "args": ["--flag", "${fileBasename}"],
          "cwd": "${workspaceRoot}/src",
          "env": { "MODE": "debug" }
        },
        {
          "name": "Attach Fake",
          "type": "fake",
          "request": "attach",
          "program": "${file}",
          "adapter": "/opt/fake-dap",
          "adapterArgs": ["--stdio"]
        }
      ]
    }
    """

    func testLaunchConfigurationParseAndResolve() throws {
        let configs = try LaunchConfiguration.parse(launchJSON)
        XCTAssertEqual(configs.map(\.name), ["Debug Main", "Attach Fake"])
        XCTAssertEqual(configs[0].request, "launch")
        XCTAssertEqual(configs[0].args, ["--flag", "${fileBasename}"])
        XCTAssertEqual(configs[1].request, "attach")
        XCTAssertEqual(configs[1].adapter, "/opt/fake-dap")
        XCTAssertEqual(configs[1].adapterArgs, ["--stdio"])

        let first = try configs[0].resolve(
            workspaceRoot: "/remote/ws", activeFile: "/remote/ws/src/day01.swift").get()
        XCTAssertEqual(first.adapterID, "lldb")
        XCTAssertEqual(first.adapterProgram, "xcrun")
        XCTAssertEqual(first.adapterArgs, ["lldb-dap"])
        XCTAssertEqual(first.request, "launch")
        XCTAssertEqual(first.program, "/remote/ws/src/main.swift")
        XCTAssertEqual(first.args, ["--flag", "day01.swift"])
        XCTAssertEqual(first.cwd, "/remote/ws/src")
        XCTAssertEqual(first.env, ["MODE": "debug"])
        XCTAssertEqual(first.workspaceRoot, "/remote/ws")
        guard case .object(let body) = first.launchArguments else {
            return XCTFail("expected launch arguments object")
        }
        XCTAssertEqual(body["program"], .string("/remote/ws/src/main.swift"))
        XCTAssertEqual(body["args"], .strings(["--flag", "day01.swift"]))
        XCTAssertEqual(body["cwd"], .string("/remote/ws/src"))
        XCTAssertEqual(body["env"], .stringMap(["MODE": "debug"]))

        let attach = try configs[1].resolve(
            workspaceRoot: "/remote/ws", activeFile: "/remote/ws/src/a.py").get()
        XCTAssertEqual(attach.adapterID, "fake")
        XCTAssertEqual(attach.adapterProgram, "/opt/fake-dap")
        XCTAssertEqual(attach.adapterArgs, ["--stdio"])
        XCTAssertEqual(attach.request, "attach")
        XCTAssertEqual(attach.program, "/remote/ws/src/a.py")
        XCTAssertEqual(attach.cwd, "/remote/ws")
    }

    func testBuiltInDefaultUsesLldbDapForActiveFile() throws {
        let builtIns = LaunchConfiguration.builtInConfigurations
        XCTAssertEqual(builtIns.count, 1)
        let config = builtIns[0]
        let resolved = try config.resolve(
            workspaceRoot: "/remote/ws", activeFile: "/remote/ws/src/main.swift").get()
        XCTAssertEqual(resolved.adapterProgram, "xcrun")
        XCTAssertEqual(resolved.adapterArgs, ["lldb-dap"])
        XCTAssertEqual(resolved.adapterID, "lldb")
        XCTAssertEqual(resolved.program, "/remote/ws/src/main.swift")
        XCTAssertEqual(resolved.cwd, "/remote/ws")
        XCTAssertEqual(resolved.request, "launch")
        XCTAssertTrue(LaunchConfiguration.builtInExplanation.contains("lldb-dap"))
        let missingFile = config.resolve(workspaceRoot: "/remote/ws", activeFile: nil)
        guard case .failure(.missingActiveFile) = missingFile else {
            return XCTFail("expected missingActiveFile, got \(missingFile)")
        }
    }

    func testLaunchConfigurationErrorsAreExplicit() throws {
        func resolve(_ config: LaunchConfiguration, active: String? = "/w/a.swift")
            -> LaunchConfigError?
        {
            if case .failure(let error) = config.resolve(workspaceRoot: "/w", activeFile: active) {
                return error
            }
            return nil
        }
        XCTAssertEqual(
            resolve(LaunchConfiguration(name: "x", type: "fake", program: "/w/a")),
            .missingAdapter("fake"))
        XCTAssertEqual(
            resolve(LaunchConfiguration(name: "x", type: "go", program: "/w/a")),
            .unsupportedType("go"))
        XCTAssertEqual(
            resolve(LaunchConfiguration(name: "x", type: "lldb", request: "restart")),
            .unsupportedRequest("restart"))
        XCTAssertEqual(
            resolve(LaunchConfiguration(name: "x", type: "lldb", program: "  ")),
            .missingProgram)
        // Unknown types resolve when an explicit adapter is set.
        let custom = LaunchConfiguration(
            name: "x", type: "go", program: "/w/a", adapter: "dlv", adapterArgs: ["dap"])
        if case .failure(let error) = custom.resolve(workspaceRoot: "/w", activeFile: "/w/a") {
            XCTFail("expected custom adapter success, got \(error)")
        }

        XCTAssertThrowsError(try LaunchConfiguration.parse("not json")) { error in
            guard case LaunchConfigError.invalidJSON = error else {
                return XCTFail("expected invalidJSON, got \(error)")
            }
        }
        XCTAssertThrowsError(try LaunchConfiguration.parse(#"{"configurations":[{"type":"lldb"}]}"#)) {
            XCTAssertEqual($0 as? LaunchConfigError, .missingName)
        }
        XCTAssertThrowsError(try LaunchConfiguration.parse(#"{"configurations":[{"name":"x"}]}"#)) {
            XCTAssertEqual($0 as? LaunchConfigError, .missingType)
        }
        XCTAssertEqual(try LaunchConfiguration.parse(#"{"configurations":[]}"#), [])
    }

    // MARK: - Breakpoint persistence

    @MainActor
    func testBreakpointStoreToggleSetAndPersistence() throws {
        let suiteName = "com.willcraig.kestrel.tests.breakpoints.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BreakpointStore(defaults: defaults, scopeKey: "workspace-a")
        XCTAssertTrue(store.lines(forPath: "/w/a.swift").isEmpty)
        XCTAssertTrue(store.toggle(path: "/w/a.swift", line: 7))
        XCTAssertTrue(store.toggle(path: "/w/a.swift", line: 3))
        XCTAssertFalse(store.toggle(path: "/w/a.swift", line: 7))
        XCTAssertEqual(store.lines(forPath: "/w/a.swift"), [3])
        XCTAssertEqual(store.sortedLines(forPath: "/w/a.swift"), [3])
        XCTAssertTrue(store.toggle(path: "/w/b.swift", line: 2))
        XCTAssertFalse(store.toggle(path: "/w/b.swift", line: 0), "line 0 is invalid")
        XCTAssertFalse(store.toggle(path: "/w/a.swift", line: -1))

        // Recreating the store loads the persisted lines (sorted).
        let reloaded = BreakpointStore(defaults: defaults, scopeKey: "workspace-a")
        XCTAssertEqual(reloaded.sortedLines(forPath: "/w/a.swift"), [3])
        XCTAssertEqual(reloaded.sortedLines(forPath: "/w/b.swift"), [2])
        XCTAssertEqual(reloaded.snapshot["/w/a.swift"], [3])
        // A different scope has its own storage key.
        XCTAssertTrue(BreakpointStore(defaults: defaults, scopeKey: "workspace-b")
            .linesByPath.isEmpty)

        reloaded.set(path: "/w/b.swift", lines: [5, 9, 0])
        XCTAssertEqual(reloaded.sortedLines(forPath: "/w/b.swift"), [5, 9])
        reloaded.set(path: "/w/b.swift", lines: [])
        XCTAssertTrue(reloaded.lines(forPath: "/w/b.swift").isEmpty)
        reloaded.toggle(path: "/w/c.swift", line: 1)
        reloaded.removeAll()
        XCTAssertTrue(reloaded.linesByPath.isEmpty)
        XCTAssertTrue(BreakpointStore(defaults: defaults, scopeKey: "workspace-a")
            .linesByPath.isEmpty)
        // In-memory store (no persistence) still toggles.
        let memory = BreakpointStore(defaults: nil)
        XCTAssertTrue(memory.toggle(path: "/w/x.swift", line: 4))
        XCTAssertEqual(memory.sortedLines(forPath: "/w/x.swift"), [4])
    }

    // MARK: - Phase 3: breakpoint details persistence + legacy decode

    @MainActor
    func testBreakpointDetailsPersistRoundTripAndClearIndividually() throws {
        let suiteName = "com.willcraig.kestrel.tests.breakpoints.details.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BreakpointStore(defaults: defaults, scopeKey: "details")
        XCTAssertTrue(store.toggle(path: "/w/a.swift", line: 3))
        XCTAssertTrue(store.toggle(path: "/w/a.swift", line: 7))
        XCTAssertTrue(store.update(
            path: "/w/a.swift", line: 3,
            condition: "  count > 3 ", hitCount: " 2 ", logMessage: " x=\\(x) "))
        // Whitespace is trimmed; empty fields normalize to nil.
        let saved = try XCTUnwrap(store.spec(forPath: "/w/a.swift", line: 3))
        XCTAssertEqual(saved.condition, "count > 3")
        XCTAssertEqual(saved.hitCount, "2")
        XCTAssertEqual(saved.logMessage, "x=\\(x)")
        XCTAssertTrue(store.update(
            path: "/w/a.swift", line: 7,
            condition: nil, hitCount: nil, logMessage: "trace"))
        XCTAssertFalse(store.update(
            path: "/w/a.swift", line: 99, condition: "nope",
            hitCount: nil, logMessage: nil), "unknown line must not be created")

        let reloaded = BreakpointStore(defaults: defaults, scopeKey: "details")
        XCTAssertEqual(reloaded.sortedLines(forPath: "/w/a.swift"), [3, 7])
        XCTAssertEqual(reloaded.specs(forPath: "/w/a.swift").map(\.line), [3, 7])
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 3)?.condition, "count > 3")
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 3)?.hitCount, "2")
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 3)?.logMessage, "x=\\(x)")
        XCTAssertNil(reloaded.spec(forPath: "/w/a.swift", line: 7)?.condition)
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 7)?.logMessage, "trace")
        XCTAssertEqual(reloaded.snapshot["/w/a.swift"], [3, 7])

        // Clearing an option updates the persisted spec; clearing all
        // fields leaves a plain line breakpoint.
        XCTAssertTrue(reloaded.update(
            path: "/w/a.swift", line: 7,
            condition: nil, hitCount: nil, logMessage: "  "))
        XCTAssertNil(reloaded.spec(forPath: "/w/a.swift", line: 7)?.logMessage)
        XCTAssertFalse(reloaded.spec(forPath: "/w/a.swift", line: 7)?.hasDetails ?? false)
        XCTAssertEqual(reloaded.specs(forPath: "/w/a.swift").map(\.line), [3, 7])

        // Setting lines via the legacy API preserves details on retained
        // lines and drops them for removed lines.
        reloaded.set(path: "/w/a.swift", lines: [3, 9])
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 3)?.condition, "count > 3")
        XCTAssertEqual(reloaded.specs(forPath: "/w/a.swift").map(\.line), [3, 9])
        XCTAssertNil(reloaded.spec(forPath: "/w/a.swift", line: 9)?.condition)
        XCTAssertNil(reloaded.spec(forPath: "/w/a.swift", line: 7))
    }

    @MainActor
    func testLegacyLineOnlyStoredBreakpointsDecodeBackwardsCompatible() throws {
        let suiteName = "com.willcraig.kestrel.tests.breakpoints.legacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Phase 1/2 format: [path: [line, ...]] stored under the same key.
        let legacy = #"{"/w/a.swift":[9,4,0],"/w/b.swift":[]}"#
        defaults.set(Data(legacy.utf8), forKey: "kestrel.debug.breakpoints.legacy")
        let store = BreakpointStore(defaults: defaults, scopeKey: "legacy")
        XCTAssertEqual(store.sortedLines(forPath: "/w/a.swift"), [4, 9])
        XCTAssertEqual(store.specs(forPath: "/w/a.swift").map(\.line), [4, 9])
        XCTAssertTrue(store.specs(forPath: "/w/a.swift").allSatisfy { !$0.hasDetails })
        XCTAssertNil(store.specs(forPath: "/w/b.swift").first)

        // Plain-only stores still encode as the legacy integer arrays.
        XCTAssertFalse(store.toggle(path: "/w/a.swift", line: 4))
        let data = try XCTUnwrap(defaults.data(forKey: "kestrel.debug.breakpoints.legacy"))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: [Int]])
        XCTAssertEqual(object["/w/a.swift"], [9])

        // Adding details writes objects while keeping plain lines as ints;
        // both decode on reload.
        XCTAssertTrue(store.toggle(path: "/w/a.swift", line: 12))
        XCTAssertTrue(store.update(
            path: "/w/a.swift", line: 12, condition: "flag", hitCount: nil, logMessage: nil))
        let reloaded = BreakpointStore(defaults: defaults, scopeKey: "legacy")
        XCTAssertEqual(reloaded.sortedLines(forPath: "/w/a.swift"), [9, 12])
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 9)?.hasDetails, false)
        XCTAssertEqual(reloaded.spec(forPath: "/w/a.swift", line: 12)?.condition, "flag")
    }

    // MARK: - Phase 2 payloads (console, evaluate, exception info)

    func testCapabilitiesParsePhase2Flags() {
        let caps = DAPCapabilities(body: .object([
            "supportsConfigurationDoneRequest": .bool(true),
            "supportsConditionalBreakpoints": .bool(true),
            "supportsHitConditionalBreakpoints": .bool(true),
            "supportsLogPoints": .bool(true),
            "supportsEvaluateForHooks": .bool(true),
            "supportsExceptionInfoRequest": .bool(true),
            "supportsRestartRequest": .bool(true),
            "supportsRestartFrame": .bool(true),
            "supportsSetVariable": .bool(true),
            "supportsStepBack": .bool(true),
        ]))
        XCTAssertTrue(caps.supportsConfigurationDoneRequest)
        XCTAssertTrue(caps.supportsConditionalBreakpoints)
        XCTAssertTrue(caps.supportsHitConditionalBreakpoints)
        XCTAssertTrue(caps.supportsLogPoints)
        XCTAssertTrue(caps.supportsEvaluateForHooks)
        XCTAssertTrue(caps.supportsExceptionInfoRequest)
        XCTAssertTrue(caps.supportsRestartRequest)
        XCTAssertTrue(caps.supportsRestartFrame)
        XCTAssertTrue(caps.supportsSetVariable)
        XCTAssertTrue(caps.supportsStepBack)
        let empty = DAPCapabilities(body: nil)
        XCTAssertFalse(empty.supportsExceptionInfoRequest)
        XCTAssertFalse(empty.supportsConditionalBreakpoints)
    }

    func testOutputEventMapsCategoriesAndParsesEvaluateWatchAndExceptionInfo() {
        let stdout = DAPOutputEvent(body: .object([
            "category": .string("stdout"), "output": .string("hello\n"),
        ]))
        XCTAssertEqual(stdout.stream, .stdout)
        XCTAssertEqual(stdout.output, "hello\n")
        let stderr = DAPOutputEvent(body: .object([
            "category": .string("stderr"), "output": .string("warn\n"),
        ]))
        XCTAssertEqual(stderr.stream, .stderr)
        let console = DAPOutputEvent(body: .object([
            "category": .string("console"), "output": .string("info\n"),
        ]))
        XCTAssertEqual(console.stream, .console)
        // DAP says a missing category means stdout; unknown categories map
        // to console instead of being dropped.
        XCTAssertEqual(
            DAPOutputEvent(body: .object(["output": .string("x")])).stream, .stdout)
        XCTAssertEqual(
            DAPOutputEvent(body: .object([
                "category": .string("telemetry"), "output": .string("metric"),
            ])).stream, .console)
        XCTAssertEqual(
            DAPOutputEvent(body: .object(["category": .string("telemetry")])).output, "")

        let ok = DAPEvaluateOutcome(expression: "x + 1", body: .object([
            "result": .string("42"), "type": .string("int"),
            "variablesReference": .int(7),
        ]))
        XCTAssertTrue(ok.isSuccess)
        XCTAssertEqual(ok.result, "42")
        XCTAssertEqual(ok.type, "int")
        XCTAssertEqual(ok.variablesReference, 7)
        let failed = DAPEvaluateOutcome(expression: "x", error: "no symbol")
        XCTAssertFalse(failed.isSuccess)

        let watch = DAPWatch(expression: "x", result: "42", isLoading: false)
        XCTAssertEqual(watch.id, "x")
        XCTAssertEqual(watch.displayValue, "42")
        XCTAssertEqual(DAPWatch(expression: "x", error: "bad").displayValue, "bad")
        XCTAssertEqual(DAPWatch(expression: "x", isLoading: true).displayValue, "…")

        let info = DAPExceptionInfo(body: .object([
            "exceptionId": .string("NSRangeException"),
            "description": .string("index out of range"),
            "breakMode": .string("always"),
            "details": .object(["message": .string("i=4")]),
        ]))
        XCTAssertEqual(info.exceptionID, "NSRangeException")
        XCTAssertEqual(info.description, "index out of range")
        XCTAssertEqual(info.breakMode, "always")
        XCTAssertEqual(info.detailMessage, "i=4")
    }
}
