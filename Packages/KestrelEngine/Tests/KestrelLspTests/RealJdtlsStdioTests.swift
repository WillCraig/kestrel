import Foundation
import KestrelTestSupport
// Protocol-faithful jdtls stdio simulator journeys over REAL child-process
// OS pipes (Foundation Process), exercised through KestrelLsp's real
// LspTransport/LspClient/SessionHandler/registry-launch-plan path.
//
// Real jdtls is NOT installed on the test host (`command -v jdtls` is empty),
// so these tests are honestly named simulator journeys. The simulator is
// /usr/bin/python3 (verified present; otherwise the tests skip), speaking
// genuine LSP `Content-Length` framing on stdin/stdout.
import XCTest

@testable import KestrelLsp

#if os(macOS)
    import Darwin

    private let REAL_JAVA_SRC =
        "package aoc.day01;\n\npublic class Day01 {\n    int solve() {\n        return 42\n    }\n}\n"

    private let jdtlsStdioSimulatorScript = #"""
        import json
        import sys
        import time


        def read_exact(n):
            data = b""
            while len(data) < n:
                chunk = sys.stdin.buffer.read(n - len(data))
                if not chunk:
                    return None
                data += chunk
            return data


        def read_message():
            headers = b""
            while not headers.endswith(b"\r\n\r\n"):
                c = sys.stdin.buffer.read(1)
                if not c:
                    return None
                headers += c
            length = None
            for line in headers.decode("ascii", "replace").split("\r\n"):
                if line.lower().startswith("content-length:"):
                    length = int(line.split(":", 1)[1].strip())
            if length is None:
                return None
            body = read_exact(length)
            if body is None:
                return None
            return json.loads(body.decode("utf-8"))


        def send(obj):
            body = json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
            header = ("Content-Length: %d\r\n\r\n" % len(body)).encode("ascii")
            sys.stdout.buffer.write(header + body)
            sys.stdout.buffer.flush()


        def log(message):
            send({"jsonrpc": "2.0", "method": "window/logMessage",
                  "params": {"type": 3, "message": message}})


        def main():
            mode = sys.argv[1] if len(sys.argv) > 1 else "normal"
            versions = {}
            capabilities = {
                "positionEncoding": "utf-16",
                "textDocumentSync": {"openClose": True, "change": 2,
                                     "save": {"includeText": True}},
                "completionProvider": {"triggerCharacters": ["."],
                                       "resolveProvider": True},
                "hoverProvider": True,
                "definitionProvider": True,
                "signatureHelpProvider": {"triggerCharacters": ["("]},
                "documentSymbolProvider": True,
                "diagnosticProvider": {"interFileDependencies": False,
                                       "workspaceDiagnostics": False},
            }

            def diag(message):
                return {
                    "range": {"start": {"line": 4, "character": 15},
                              "end": {"line": 4, "character": 17}},
                    "severity": 1,
                    "source": "jdtls",
                    "code": "semicolon",
                    "message": message,
                }

            while True:
                msg = read_message()
                if msg is None:
                    break
                if "method" not in msg and "id" in msg:
                    if msg.get("id") == "cfg-1":
                        text = json.dumps(msg.get("result"), separators=(",", ":"),
                                          ensure_ascii=False)
                        log("config:" + text)
                    continue
                method = msg.get("method", "")
                msg_id = msg.get("id")
                if mode == "hang":
                    time.sleep(60)
                    continue
                if mode == "crash" and method == "textDocument/hover":
                    sys.exit(1)
                if method == "initialize":
                    params = msg.get("params", {})
                    folders = params.get("workspaceFolders") or []
                    folder_uri = folders[0].get("uri") if folders else None
                    log("initialize root=%s folder=%s hasInitOptions=%s" % (
                        params.get("rootUri"), folder_uri,
                        "false" if params.get("initializationOptions") is None else "true"))
                    send({"jsonrpc": "2.0", "id": msg_id, "result": {
                        "capabilities": capabilities,
                        "serverInfo": {"name": "jdtls-stdio-simulator", "version": "1.0"}}})
                elif method == "initialized":
                    send({"jsonrpc": "2.0", "id": "cfg-1",
                          "method": "workspace/configuration",
                          "params": {"items": [{"section": "java"}]}})
                elif method == "textDocument/didOpen":
                    uri = msg["params"]["textDocument"]["uri"]
                    version = msg["params"]["textDocument"]["version"]
                    versions[uri] = version
                    log("didOpen version=%d" % version)
                    send({"jsonrpc": "2.0",
                          "method": "textDocument/publishDiagnostics",
                          "params": {"uri": uri, "version": version,
                                     "diagnostics": [diag("';' expected")]}})
                elif method == "textDocument/didChange":
                    uri = msg["params"]["textDocument"]["uri"]
                    version = msg["params"]["textDocument"]["version"]
                    versions[uri] = version
                    log("didChange version=%d" % version)
                    send({"jsonrpc": "2.0",
                          "method": "textDocument/publishDiagnostics",
                          "params": {"uri": uri, "version": version,
                                     "diagnostics": [diag("updated")]}})
                elif method == "textDocument/completion":
                    context = msg.get("params", {}).get("context") or {}
                    kind = context.get("triggerKind", 0)
                    if kind == 3:
                        items = [{"label": "solve", "kind": 2},
                                 {"label": "solveFast", "kind": 2}]
                        send({"jsonrpc": "2.0", "id": msg_id, "result": {
                            "isIncomplete": False, "items": items}})
                    else:
                        items = [
                            {"label": "solve", "kind": 2, "insertTextFormat": 2,
                             "insertText": "solve(${1:value})",
                             "textEdit": {
                                 "range": {"start": {"line": 4, "character": 15},
                                           "end": {"line": 4, "character": 17}},
                                 "newText": "solve(${1:value})$0"},
                             "additionalTextEdits": [{
                                 "range": {"start": {"line": 0, "character": 0},
                                           "end": {"line": 0, "character": 0}},
                                 "newText": "import java.util.*;\n"}],
                             "data": {"day": 1}},
                            {"label": "solveAll", "kind": 2},
                            {"label": "solveXyz", "kind": 2},
                        ]
                        send({"jsonrpc": "2.0", "id": msg_id, "result": {
                            "isIncomplete": True, "items": items}})
                elif method == "completionItem/resolve":
                    label = msg["params"]["label"]
                    send({"jsonrpc": "2.0", "id": msg_id, "result": {
                        "label": label, "detail": "int solveFast()",
                        "documentation": {"kind": "markdown",
                                          "value": "Resolves the day."},
                        "additionalTextEdits": []}})
                elif method == "textDocument/hover":
                    send({"jsonrpc": "2.0", "id": msg_id, "result": {
                        "contents": {"kind": "markdown",
                                     "value": "```java\nint solve()\n```\n\nReturns the answer."},
                        "range": {"start": {"line": 3, "character": 8},
                                  "end": {"line": 3, "character": 13}}}})
                elif method == "textDocument/definition":
                    uri = msg["params"]["textDocument"]["uri"]
                    send({"jsonrpc": "2.0", "id": msg_id, "result": [{
                        "originSelectionRange": {
                            "start": {"line": 3, "character": 8},
                            "end": {"line": 3, "character": 13}},
                        "targetUri": uri,
                        "targetRange": {
                            "start": {"line": 2, "character": 0},
                            "end": {"line": 6, "character": 1}},
                        "targetSelectionRange": {
                            "start": {"line": 3, "character": 8},
                            "end": {"line": 3, "character": 13}}}]})
                elif method == "textDocument/signatureHelp":
                    send({"jsonrpc": "2.0", "id": msg_id, "result": {
                        "signatures": [{"label": "solve()", "parameters": []}],
                        "activeSignature": 0, "activeParameter": 0}})
                elif method == "textDocument/diagnostic":
                    params = msg.get("params", {})
                    uri = params["textDocument"]["uri"]
                    previous = params.get("previousResultId")
                    version = versions.get(uri, 1)
                    if previous == "r1" and version >= 2:
                        send({"jsonrpc": "2.0", "id": msg_id, "result": {
                            "kind": "full", "resultId": "r2",
                            "items": [diag("updated")]}})
                    elif previous is not None:
                        rid = previous if previous == "r2" else "r1"
                        send({"jsonrpc": "2.0", "id": msg_id, "result": {
                            "kind": "unchanged", "resultId": rid}})
                    else:
                        send({"jsonrpc": "2.0", "id": msg_id, "result": {
                            "kind": "full", "resultId": "r1",
                            "items": [diag("';' expected")]}})
                elif method == "shutdown":
                    send({"jsonrpc": "2.0", "id": msg_id, "result": None})
                elif method == "exit":
                    break
                elif msg_id is not None:
                    send({"jsonrpc": "2.0", "id": msg_id, "result": None})
            sys.exit(0)


        main()
        """#

    /// Real OS-process LSP byte stream over Foundation Process stdin/stdout pipes.
    private final class ProcessLspConnection: LspByteStream, @unchecked Sendable {
        let process = Process()
        private let stdinPipe = Pipe()
        private let stdoutPipe = Pipe()
        private let stderrPipe = Pipe()
        private let stateLock = NSLock()
        private var stdinClosed = false
        private var started = false
        private var reaped = false

        private let outLock = NSLock()
        private var outBuf: [UInt8] = []
        private var outWaiters: [CheckedContinuation<[UInt8]?, Never>] = []
        private var outEof = false

        private let errLock = NSLock()
        private var errBuf = Data()

        init(executable: String, arguments: [String]) throws {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            try process.run()
            started = true

            let outFd = stdoutPipe.fileHandleForReading.fileDescriptor
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = Darwin.read(outFd, &buffer, buffer.count)
                    if count > 0 {
                        self?.deliverOutput(Array(buffer[0..<count]))
                    } else if count == 0 {
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
                self?.markOutputEof()
            }
            let errFd = stderrPipe.fileHandleForReading.fileDescriptor
            DispatchQueue.global(qos: .utility).async { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 32_768)
                while true {
                    let count = Darwin.read(errFd, &buffer, buffer.count)
                    if count > 0 {
                        self?.appendStderr(Data(buffer[0..<count]))
                    } else if count == 0 {
                        break
                    } else if errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }

        deinit { forceCleanup() }

        private func deliverOutput(_ bytes: [UInt8]) {
            var waiter: CheckedContinuation<[UInt8]?, Never>?
            outLock.lock()
            if !outWaiters.isEmpty {
                waiter = outWaiters.removeFirst()
            } else {
                outBuf.append(contentsOf: bytes)
            }
            outLock.unlock()
            waiter?.resume(returning: bytes)
        }

        private func markOutputEof() {
            outLock.lock()
            outEof = true
            let waiters = outWaiters
            outWaiters = []
            outLock.unlock()
            for waiter in waiters { waiter.resume(returning: nil) }
        }

        private func appendStderr(_ data: Data) {
            errLock.lock()
            errBuf.append(data)
            errLock.unlock()
        }

        var stderrText: String {
            errLock.lock()
            defer { errLock.unlock() }
            return String(decoding: errBuf, as: UTF8.self)
        }

        var isRunning: Bool { started && process.isRunning }

        func readChunk() async throws -> [UInt8]? {
            await withCheckedContinuation { continuation in
                var immediate: [UInt8]?
                var eof = false
                var wait = false
                outLock.lock()
                if !outBuf.isEmpty {
                    immediate = outBuf
                    outBuf = []
                } else if outEof {
                    eof = true
                } else {
                    outWaiters.append(continuation)
                    wait = true
                }
                outLock.unlock()
                if wait { return }
                if let immediate {
                    continuation.resume(returning: immediate)
                } else if eof {
                    continuation.resume(returning: nil)
                }
            }
        }

        func writeChunk(_ bytes: [UInt8]) async throws {
            stateLock.lock()
            let closed = stdinClosed
            stateLock.unlock()
            if closed { throw LspStreamError("simulator stdin is closed") }
            do {
                try stdinPipe.fileHandleForWriting.write(contentsOf: Data(bytes))
            } catch {
                throw LspStreamError("simulator stdin write failed: \(error)")
            }
        }

        func flushChunk() async throws {}

        func shutdownStream() async {
            stateLock.lock()
            let alreadyClosed = stdinClosed
            stdinClosed = true
            stateLock.unlock()
            if !alreadyClosed {
                try? stdinPipe.fileHandleForWriting.close()
            }
        }

        func waitForExit(timeout: TimeInterval) -> Bool {
            guard started else { return true }
            stateLock.lock()
            let alreadyReaped = reaped
            stateLock.unlock()
            if alreadyReaped { return true }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if !process.isRunning {
                    stateLock.lock()
                    if !reaped {
                        reaped = true
                        stateLock.unlock()
                        process.waitUntilExit()
                    } else {
                        stateLock.unlock()
                    }
                    return true
                }
                usleep(10_000)
            }
            if !process.isRunning {
                stateLock.lock()
                if !reaped {
                    reaped = true
                    stateLock.unlock()
                    process.waitUntilExit()
                } else {
                    stateLock.unlock()
                }
                return true
            }
            return false
        }

        /// Bounded cleanup: close stdin, give the child a moment, terminate,
        /// then SIGKILL. Never waits indefinitely; reaps the child.
        func forceCleanup(timeout: TimeInterval = 0.5) {
            guard started else { return }
            stateLock.lock()
            let alreadyClosed = stdinClosed
            stdinClosed = true
            stateLock.unlock()
            if !alreadyClosed { try? stdinPipe.fileHandleForWriting.close() }
            if waitForExit(timeout: 0.15) { return }
            stateLock.lock()
            let alreadyReaped = reaped
            stateLock.unlock()
            if !alreadyReaped, process.isRunning { process.terminate() }
            if waitForExit(timeout: timeout) { return }
            if !alreadyReaped, process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = waitForExit(timeout: timeout)
        }
    }

    private final class LifecycleProbeHandler: LspHandler, @unchecked Sendable {
        private let lock = NSLock()
        private var closeCalls = 0
        private var closeError: LspError?

        var closedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return closeCalls
        }

        func onServerRequest(_ request: ServerRequest) -> Result<LspJSON?, LspError> {
            _ = request
            return .success(.null)
        }

        func onClose(_ error: LspError?) {
            lock.lock()
            closeCalls += 1
            closeError = error
            lock.unlock()
        }
    }

    private func simulatorInterpreter() -> String? {
        for path in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    final class RealJdtlsStdioTests: XCTestCase {
        private func makePlan() throws -> LaunchPlan {
            let present: Set<String> = ["/ws/settings.gradle.kts", "/ws/sub/build.gradle.kts"]
            let registry = ServerRegistry.builtin()
            return try XCTUnwrap(
                registry.launchForPath(
                    "/ws/sub/src/main/java/aoc/day01/Day01.java",
                    settings: EngineSettings(),
                    exists: { present.contains($0) }))
        }

        private func makeConnection(mode: String) throws -> ProcessLspConnection {
            guard let interpreter = simulatorInterpreter() else {
                throw XCTSkip("no python3 interpreter available for the jdtls stdio simulator")
            }
            return try ProcessLspConnection(
                executable: interpreter,
                arguments: ["-c", jdtlsStdioSimulatorScript, mode])
        }

        private func waitUntilAsync(
            _ what: String,
            timeout: TimeInterval = 8,
            _ condition: @escaping () -> Bool
        ) async {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("timed out waiting for \(what)")
        }

        private func logMessages(_ handler: SessionHandler) -> [String] {
            handler.notifications().compactMap { notification in
                guard notification.method == "window/logMessage" else { return nil }
                return notification.params["message"].asString
            }
        }

        // Protocol-faithful jdtls stdio simulator journey (real jdtls absent on
        // host; /usr/bin/python3 child over real OS pipes).
        func testProtocolFaithfulJdtlsStdioSimulatorJourney() async throws {
            let plan = try makePlan()
            XCTAssertEqual(plan.command, "jdtls")
            XCTAssertEqual(plan.rootPath, "/ws")
            XCTAssertEqual(plan.args, ["-data", "/ws/.gradle/jdtls-workspace"])
            XCTAssertEqual(plan.languageIds, ["java"])

            let connection = try makeConnection(mode: "normal")
            defer { connection.forceCleanup() }
            let handler = SessionHandler(
                fromPlan: plan, buffers: { _ in Buffer(text: REAL_JAVA_SRC) })
            let client = LspClient(reader: connection, writer: connection, handler: handler)

            let result = try await client.initialize(
                params: plan.initializeParams(capabilities: defaultClientCapabilities()),
                timeout: .seconds(5))
            XCTAssertEqual(result.serverInfo?.name, "jdtls-stdio-simulator")
            XCTAssertEqual(result.serverInfo?.version, "1.0")

            // Server saw the plan's Gradle settings root and no init options.
            await waitUntilAsync("initialize log") {
                self.logMessages(handler).contains { $0.contains("root=file:///ws") }
            }
            let initLog = try XCTUnwrap(logMessages(handler).first { $0.contains("initialize") })
            XCTAssertTrue(initLog.contains("folder=file:///ws"), initLog)
            XCTAssertTrue(initLog.contains("hasInitOptions=false"), initLog)

            // workspace/configuration answered by SessionHandler from plan config.
            await waitUntilAsync("configuration log") {
                self.logMessages(handler).contains {
                    $0.contains("config:") && $0.contains("automatic")
                }
            }
            let cfgLog = try XCTUnwrap(logMessages(handler).first { $0.contains("config:") })
            XCTAssertTrue(cfgLog.contains("updateBuildConfiguration"), cfgLog)
            XCTAssertTrue(cfgLog.contains("enabled"), cfgLog)

            let uri = "file:///ws/sub/src/main/java/aoc/day01/Day01.java"
            try await client.didOpen(uri: uri, languageId: "java", version: 1, text: REAL_JAVA_SRC)
            await waitUntilAsync("published diagnostics") {
                handler.diagnostics().stored(uri).count == 1
            }
            let buffer = Buffer(text: REAL_JAVA_SRC)
            let store = handler.diagnostics()
            let resolved = store.document(uri, buffer: buffer)
            XCTAssertEqual(resolved.count, 1)
            XCTAssertEqual(buffer.slice(resolved[0].range), "42")
            XCTAssertEqual(store.countsFor(uri).errors, 1)
            XCTAssertEqual(store.stored(uri)[0].diagnostic.source, "jdtls")
            await waitUntilAsync("didOpen log") {
                self.logMessages(handler).contains { $0.contains("didOpen version=1") }
            }

            // Snippet completion + additionalTextEdits + trigger/refresh/resolve.
            let negotiated = try XCTUnwrap(client.negotiated())
            let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
            XCTAssertTrue(policy.isTriggerCharacter("."))
            let session = CompletionSession(policy: policy)
            try await session.request(
                client: client, uri: uri, position: pos(4, 17),
                trigger: .triggerCharacter("."), timeout: .seconds(5))
            XCTAssertTrue(session.isActive)
            XCTAssertTrue(session.isIncomplete)
            let solveItem = try XCTUnwrap(session.items.first { $0.label == "solve" })
            XCTAssertEqual(solveItem.insertTextFormat, .snippet)
            let insertion = expandItem(solveItem)
            XCTAssertEqual(insertion.text, "solve(value)")
            XCTAssertTrue(insertion.tabstops.contains { $0.index == 1 })
            let extraEdits = try XCTUnwrap(solveItem.additionalTextEdits)
            XCTAssertEqual(extraEdits.count, 1)
            XCTAssertEqual(extraEdits[0].newText, "import java.util.*;\n")
            XCTAssertEqual(extraEdits[0].range, range(0, 0, 0, 0))
            let hits = session.refilter(query: "solveA", limit: 10)
            XCTAssertEqual(hits[0].item.label, "solveAll")
            let outcome = try await session.handleQueryChange(
                client: client, uri: uri, position: pos(4, 21), query: "solveF",
                limit: 10, timeout: .seconds(5))
            switch outcome {
            case .refreshed(let refreshed):
                XCTAssertEqual(refreshed[0].item.label, "solveFast")
            default:
                XCTFail("expected Refreshed, got \(outcome)")
            }
            XCTAssertFalse(session.isIncomplete)
            let resolvedItem = try await session.resolveIndex(
                client: client, index: 1, timeout: .seconds(5))
            switch resolvedItem.documentation {
            case .markupContent(let content):
                XCTAssertEqual(content.value, "Resolves the day.")
            default:
                XCTFail("expected resolved documentation")
            }

            // Pull diagnostics resultIds: full r1 -> unchanged r1, then after
            // didChange version 2 -> full r2 -> unchanged r2.
            var pullStore = DiagnosticsStore()
            func pull(_ previous: String?) async throws -> DocumentDiagnosticReport {
                var members: [JSONMember] = [
                    JSONMember(key: "textDocument", value: lspObject([("uri", .string(uri))]))
                ]
                if let previous {
                    members.append(JSONMember(key: "previousResultId", value: .string(previous)))
                }
                let value = try await client.request(
                    method: "textDocument/diagnostic",
                    params: .object(members),
                    timeout: .seconds(5))
                return try DocumentDiagnosticReport(json: value)
            }
            let fullR1 = try await pull(nil)
            guard case .full(let fullReport) = fullR1.kind else {
                XCTFail("expected full r1 report")
                return
            }
            XCTAssertEqual(fullReport.resultId, "r1")
            var atom = try XCTUnwrap(fullReport.items.first)
            _ = pullStore.applyPullResponse(
                uri, report: fullR1, version: 1, buffer: buffer, bufferFor: { _ in buffer })
            XCTAssertEqual(pullStore.resultIdOf(uri), "r1")
            XCTAssertEqual(pullStore.stored(uri).count, 1)
            var outcomePull = pullStore.applyPullReport(
                uri, report: .full(FullDocumentDiagnosticReport(resultId: "r1", items: [atom])),
                version: 1, buffer: buffer)
            XCTAssertEqual(outcomePull, .applied(count: 1))

            let unchangedR1 = try await pull("r1")
            guard case .unchanged(let unchangedReport) = unchangedR1.kind else {
                XCTFail("expected unchanged r1 report")
                return
            }
            XCTAssertEqual(unchangedReport.resultId, "r1")
            outcomePull = pullStore.applyPullReport(
                uri, report: unchangedR1.kind, version: 1, buffer: buffer)
            XCTAssertEqual(outcomePull, .unchanged(count: 1))
            XCTAssertEqual(pullStore.resultIdOf(uri), "r1")

            // didChange tracks version and server publishes an updated version.
            try await client.didChangeFull(uri: uri, text: REAL_JAVA_SRC + "\n// edited\n")
            XCTAssertEqual(client.documentVersion(uri), 2)
            await waitUntilAsync("didChange version=2 log") {
                self.logMessages(handler).contains { $0.contains("didChange version=2") }
            }
            await waitUntilAsync("updated publishDiagnostics") {
                handler.diagnostics().stored(uri).first?.diagnostic.message == "updated"
            }
            XCTAssertEqual(handler.diagnostics().versionOf(uri), 2)

            let fullR2 = try await pull("r1")
            guard case .full(let fullReport2) = fullR2.kind else {
                XCTFail("expected full r2 report")
                return
            }
            XCTAssertEqual(fullReport2.resultId, "r2")
            atom = try XCTUnwrap(fullReport2.items.first)
            XCTAssertEqual(atom.message, "updated")
            outcomePull = pullStore.applyPullReport(
                uri, report: fullR2.kind, version: 2, buffer: buffer)
            XCTAssertEqual(outcomePull, .applied(count: 1))
            XCTAssertEqual(pullStore.resultIdOf(uri), "r2")
            let unchangedR2 = try await pull("r2")
            guard case .unchanged(let unchangedReport2) = unchangedR2.kind else {
                XCTFail("expected unchanged r2 report")
                return
            }
            XCTAssertEqual(unchangedReport2.resultId, "r2")
            outcomePull = pullStore.applyPullReport(
                uri, report: unchangedR2.kind, version: 2, buffer: buffer)
            XCTAssertEqual(outcomePull, .unchanged(count: 1))
            XCTAssertEqual(pullStore.resultIdOf(uri), "r2")

            // Navigation requests.
            let nav = await NavigationService.fromInitializedClient(client)
            let hoverValue = try await nav.hover(uri, pos(3, 9))
            let hover = try XCTUnwrap(hoverValue)
            XCTAssertTrue(hover.markdown.contains("```java\nint solve()"), "\(hover.markdown)")
            let targets = try await nav.definition(uri, pos(3, 9))
            XCTAssertEqual(targets.count, 1)
            XCTAssertEqual(targets[0].uri, uri)
            XCTAssertEqual(targets[0].selectionRange().start, pos(3, 8))
            let helpValue = try await nav.signatureHelp(uri, pos(3, 13))
            let help = try XCTUnwrap(helpValue)
            XCTAssertEqual(help.signatures[0].label, "solve()")

            // Graceful shutdown/exit and bounded wait for the real child.
            _ = try await client.shutdown(timeout: .seconds(5))
            XCTAssertEqual(client.state(), .exited)
            await client.close()
            XCTAssertTrue(
                connection.waitForExit(timeout: 3.0),
                "simulator exit; stderr=\(connection.stderrText)")
            XCTAssertEqual(connection.process.terminationStatus, 0)
            XCTAssertFalse(connection.isRunning)
        }

        // Protocol-faithful simulator crash cleanup: abrupt child exit mid-request.
        func testProtocolFaithfulJdtlsSimulatorCrashCleanup() async throws {
            let plan = try makePlan()
            let connection = try makeConnection(mode: "crash")
            defer { connection.forceCleanup() }
            let handler = LifecycleProbeHandler()
            let client = LspClient(reader: connection, writer: connection, handler: handler)
            let result = try await client.initialize(
                params: plan.initializeParams(capabilities: defaultClientCapabilities()),
                timeout: .seconds(5))
            XCTAssertEqual(result.serverInfo?.name, "jdtls-stdio-simulator")

            let uri = "file:///ws/sub/src/main/java/aoc/day01/Day01.java"
            try await client.didOpen(uri: uri, languageId: "java", version: 1, text: REAL_JAVA_SRC)

            do {
                _ = try await client.request(
                    method: "textDocument/hover",
                    params: lspObject([
                        ("textDocument", lspObject([("uri", .string(uri))])),
                        ("position", lspObject([("line", .int(3)), ("character", .int(9))])),
                    ]),
                    timeout: .seconds(3))
                XCTFail("hover unexpectedly succeeded after server crash")
            } catch let error as LspError {
                switch error {
                case .connectionClosed, .closed, .transport:
                    break
                default:
                    XCTFail("expected connectionClosed on crash, got \(error)")
                }
            }
            await waitUntilAsync("handler onClose after crash") { handler.closedCount >= 1 }
            await client.close()
            XCTAssertTrue(
                connection.waitForExit(timeout: 3.0),
                "crashed child must exit and be reaped; stderr=\(connection.stderrText)")
            XCTAssertEqual(connection.process.terminationStatus, 1)
            XCTAssertFalse(connection.isRunning)
        }

        // Protocol-faithful simulator timeout forced cleanup: hung child killed.
        func testProtocolFaithfulJdtlsSimulatorTimeoutForcedCleanup() async throws {
            let plan = try makePlan()
            let connection = try makeConnection(mode: "hang")
            defer { connection.forceCleanup() }
            let handler = LifecycleProbeHandler()
            let client = LspClient(reader: connection, writer: connection, handler: handler)

            do {
                _ = try await client.initialize(
                    params: plan.initializeParams(capabilities: defaultClientCapabilities()),
                    timeout: .milliseconds(300))
                XCTFail("initialize unexpectedly succeeded against hung server")
            } catch let error as LspError {
                guard case .timeout(let method, _) = error else {
                    XCTFail("expected timeout, got \(error)")
                    return
                }
                XCTAssertEqual(method, "initialize")
            }
            await client.close()
            XCTAssertTrue(
                connection.isRunning, "hung child should still be alive before forced cleanup")
            let started = Date()
            connection.forceCleanup()
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertLessThan(elapsed, 3.0, "forced cleanup must be bounded")
            XCTAssertFalse(connection.isRunning)
            XCTAssertTrue(connection.waitForExit(timeout: 0.5))
        }
    }
#endif
