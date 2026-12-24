import Foundation
import KestrelTestSupport
// Ported from core/crates/lsp/tests/java_jdtls.rs
// End-to-end Java (jdtls) journeys over in-memory local and fake-remote
// transports. No Java or jdtls binary is involved in these two tests; the
// real OS-process stdio simulator lives in RealJdtlsStdioTests.swift.
import XCTest

@testable import KestrelLsp

private let JAVA_SRC =
    "package aoc.day01;\n\npublic class Day01 {\n    int solve() {\n        return 42\n    }\n}\n"
private let CLIENT_URI = "file:///client/ws/sub/src/main/java/aoc/day01/Day01.java"
private let REMOTE_URI = "file:///remote/ws/sub/src/main/java/aoc/day01/Day01.java"
private let JOURNEY_TIMEOUT: Duration = .seconds(10)

private func gradlePlan(_ root: String) throws -> LaunchPlan {
    let present: Set<String> = [
        "\(root)/settings.gradle.kts",
        "\(root)/sub/build.gradle.kts",
    ]
    let registry = ServerRegistry.builtin()
    let path = "\(root)/sub/src/main/java/aoc/day01/Day01.java"
    return try XCTUnwrap(
        registry.launchForPath(path, settings: EngineSettings(), exists: { present.contains($0) }))
}

private func jdtlsCapabilities() -> LspJSON {
    parseLSPJSON(
        """
        {
          "positionEncoding": "utf-16",
          "textDocumentSync": {
            "openClose": true,
            "change": 2,
            "save": {"includeText": true}
          },
          "completionProvider": {"triggerCharacters": ["."], "resolveProvider": true},
          "hoverProvider": true,
          "definitionProvider": true,
          "signatureHelpProvider": {"triggerCharacters": ["("]},
          "documentSymbolProvider": true
        }
        """)!
}

private func replyTo(
    _ server: LspTransport<InMemoryEndpoint, InMemoryEndpoint>,
    id: LspJSON,
    result: LspJSON
) async {
    try? await server.send(
        lspObject([
            ("jsonrpc", .string("2.0")),
            ("id", id),
            ("result", result),
        ]))
}

private func runFakeJdtlsLocal(
    _ server: LspTransport<InMemoryEndpoint, InMemoryEndpoint>,
    seen: LockedValue<[LspJSON]>,
    replies: LockedValue<[LspJSON]>,
    exited: LockedValue<Bool>
) async {
    var sentConfigRequest = false
    while true {
        let msg: LspJSON?
        do {
            msg = try await server.recv()
        } catch {
            break
        }
        guard let msg else { break }
        let method = msg["method"].asString ?? ""
        let hasId = msg.value(forKey: "id") != nil
        if method.isEmpty && hasId {
            replies.with { $0.append(msg) }
            continue
        }
        seen.with { $0.append(msg) }
        let id = msg.value(forKey: "id") ?? .null
        switch method {
        case "initialize":
            await replyTo(
                server, id: id,
                result: lspObject([
                    ("capabilities", jdtlsCapabilities()),
                    (
                        "serverInfo",
                        lspObject([
                            ("name", .string("fake-jdtls")),
                            ("version", .string("1.0")),
                        ])
                    ),
                ]))
        case "initialized":
            if !sentConfigRequest {
                sentConfigRequest = true
                try? await server.send(
                    lspObject([
                        ("jsonrpc", .string("2.0")),
                        ("id", .string("cfg-1")),
                        ("method", .string("workspace/configuration")),
                        (
                            "params",
                            lspObject([
                                ("items", .array([lspObject([("section", .string("java"))])]))
                            ])
                        ),
                    ]))
            }
        case "textDocument/didOpen":
            try? await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("method", .string("textDocument/publishDiagnostics")),
                    (
                        "params",
                        lspObject([
                            ("uri", msg["params"]["textDocument"]["uri"]),
                            ("version", .int(1)),
                            (
                                "diagnostics",
                                .array([
                                    lspObject([
                                        (
                                            "range",
                                            lspObject([
                                                (
                                                    "start",
                                                    lspObject([
                                                        ("line", .int(4)), ("character", .int(15)),
                                                    ])
                                                ),
                                                (
                                                    "end",
                                                    lspObject([
                                                        ("line", .int(4)), ("character", .int(17)),
                                                    ])
                                                ),
                                            ])
                                        ),
                                        ("severity", .int(1)),
                                        ("source", .string("jdtls")),
                                        ("message", .string("';' expected")),
                                    ])
                                ])
                            ),
                        ])
                    ),
                ]))
        case "textDocument/completion":
            let kind = msg["params"]["context"]["triggerKind"].asInt ?? 0
            if kind == 3 {
                await replyTo(
                    server, id: id,
                    result: lspObject([
                        ("isIncomplete", .bool(false)),
                        (
                            "items",
                            .array([
                                lspObject([("label", .string("solve")), ("kind", .int(2))]),
                                lspObject([("label", .string("solveFast")), ("kind", .int(2))]),
                            ])
                        ),
                    ]))
            } else {
                await replyTo(
                    server, id: id,
                    result: lspObject([
                        ("isIncomplete", .bool(true)),
                        (
                            "items",
                            .array([
                                lspObject([("label", .string("solve")), ("kind", .int(2))]),
                                lspObject([("label", .string("solveAll")), ("kind", .int(2))]),
                                lspObject([("label", .string("solveXyz")), ("kind", .int(2))]),
                            ])
                        ),
                    ]))
            }
        case "completionItem/resolve":
            await replyTo(
                server, id: id,
                result: lspObject([
                    ("label", msg["params"]["label"]),
                    ("detail", .string("int solveFast()")),
                    (
                        "documentation",
                        lspObject([
                            ("kind", .string("markdown")),
                            ("value", .string("Resolves the day.")),
                        ])
                    ),
                ]))
        case "textDocument/hover":
            await replyTo(
                server, id: id,
                result: lspObject([
                    (
                        "contents",
                        lspObject([
                            ("kind", .string("markdown")),
                            ("value", .string("```java\nint solve()\n```\n\nReturns the answer.")),
                        ])
                    ),
                    (
                        "range",
                        lspObject([
                            ("start", lspObject([("line", .int(3)), ("character", .int(8))])),
                            ("end", lspObject([("line", .int(3)), ("character", .int(13))])),
                        ])
                    ),
                ]))
        case "textDocument/definition":
            await replyTo(
                server, id: id,
                result: .array([
                    lspObject([
                        (
                            "originSelectionRange",
                            lspObject([
                                ("start", lspObject([("line", .int(3)), ("character", .int(8))])),
                                ("end", lspObject([("line", .int(3)), ("character", .int(13))])),
                            ])
                        ),
                        ("targetUri", msg["params"]["textDocument"]["uri"]),
                        (
                            "targetRange",
                            lspObject([
                                ("start", lspObject([("line", .int(2)), ("character", .int(0))])),
                                ("end", lspObject([("line", .int(6)), ("character", .int(1))])),
                            ])
                        ),
                        (
                            "targetSelectionRange",
                            lspObject([
                                ("start", lspObject([("line", .int(3)), ("character", .int(8))])),
                                ("end", lspObject([("line", .int(3)), ("character", .int(13))])),
                            ])
                        ),
                    ])
                ]))
        case "textDocument/signatureHelp":
            await replyTo(
                server, id: id,
                result: lspObject([
                    (
                        "signatures",
                        .array([
                            lspObject([("label", .string("solve()")), ("parameters", .array([]))])
                        ])
                    ),
                    ("activeSignature", .int(0)),
                    ("activeParameter", .int(0)),
                ]))
        case "shutdown":
            await replyTo(server, id: id, result: .null)
        case "exit":
            exited.with { $0 = true }
            return
        default:
            if hasId { await replyTo(server, id: id, result: .null) }
        }
    }
}

final class JavaJdtlsTests: XCTestCase {
    private func waitUntilAsync(
        _ what: String,
        timeout: TimeInterval = 10,
        _ condition: @escaping () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    // core/crates/lsp/tests/java_jdtls.rs::java_journey_over_local_transport
    func testJavaJourneyOverLocalTransport() async throws {
        let plan = try gradlePlan("/ws")
        XCTAssertEqual(plan.command, "jdtls")
        XCTAssertEqual(plan.rootPath, "/ws")
        XCTAssertEqual(plan.args, ["-data", "/ws/.gradle/jdtls-workspace"])
        XCTAssertEqual(plan.languageIds, ["java"])

        let (clientEndpoint, serverEndpoint) = InMemoryEndpoint.makePair()
        let server = LspTransport(reader: serverEndpoint, writer: serverEndpoint)
        let seen = LockedValue<[LspJSON]>([])
        let replies = LockedValue<[LspJSON]>([])
        let exited = LockedValue<Bool>(false)
        let serverTask = Task {
            await runFakeJdtlsLocal(server, seen: seen, replies: replies, exited: exited)
        }
        defer { serverTask.cancel() }

        let handler = SessionHandler(fromPlan: plan, buffers: { _ in Buffer(text: JAVA_SRC) })
        let client = LspClient(reader: clientEndpoint, writer: clientEndpoint, handler: handler)
        let result = try await client.initialize(
            params: plan.initializeParams(capabilities: defaultClientCapabilities()),
            timeout: JOURNEY_TIMEOUT
        )
        XCTAssertEqual(result.serverInfo?.name, "fake-jdtls")

        let initMsg = try XCTUnwrap(
            seen.with { $0.first { $0["method"].asString == "initialize" } })
        XCTAssertEqual(initMsg["params"]["rootUri"].asString, "file:///ws")
        XCTAssertEqual(initMsg["params"]["workspaceFolders"][0]["uri"].asString, "file:///ws")
        XCTAssertTrue(initMsg["params"].value(forKey: "initializationOptions")?.isNull ?? true)

        await waitUntilAsync("configuration reply") {
            replies.with { $0.contains { $0["id"].asString == "cfg-1" } }
        }
        let cfg = try XCTUnwrap(replies.with { $0.first { $0["id"].asString == "cfg-1" } })
        XCTAssertEqual(
            cfg["result"][0]["configuration"]["updateBuildConfiguration"].asString, "automatic")
        XCTAssertEqual(cfg["result"][0]["format"]["enabled"].asBool, true)

        let uri = "file:///ws/sub/src/main/java/aoc/day01/Day01.java"
        try await client.didOpen(uri: uri, languageId: "java", version: 1, text: JAVA_SRC)
        await waitUntilAsync("diagnostics stored") {
            handler.diagnostics().stored(uri).count == 1
        }
        let buffer = Buffer(text: JAVA_SRC)
        let store = handler.diagnostics()
        let resolved = store.document(uri, buffer: buffer)
        XCTAssertEqual(resolved.count, 1)
        XCTAssertEqual(buffer.slice(resolved[0].range), "42")
        XCTAssertEqual(store.countsFor(uri).errors, 1)
        let open = try XCTUnwrap(
            seen.with { $0.first { $0["method"].asString == "textDocument/didOpen" } })
        XCTAssertEqual(open["params"]["textDocument"]["languageId"].asString, "java")
        XCTAssertEqual(open["params"]["textDocument"]["uri"].asString, uri)

        let negotiated = try XCTUnwrap(client.negotiated())
        let policy = try XCTUnwrap(TriggerPolicy.fromProvider(negotiated))
        XCTAssertTrue(policy.isTriggerCharacter("."))
        let session = CompletionSession(policy: policy)
        try await session.request(
            client: client, uri: uri, position: pos(4, 17),
            trigger: .triggerCharacter("."), timeout: JOURNEY_TIMEOUT)
        XCTAssertTrue(session.isActive)
        XCTAssertTrue(session.isIncomplete)
        let hits = session.refilter(query: "solveA", limit: 10)
        XCTAssertEqual(hits[0].item.label, "solveAll")
        let outcome = try await session.handleQueryChange(
            client: client, uri: uri, position: pos(4, 21), query: "solveF",
            limit: 10, timeout: JOURNEY_TIMEOUT)
        switch outcome {
        case .refreshed(let refreshed):
            XCTAssertEqual(refreshed[0].item.label, "solveFast")
        default:
            XCTFail("expected Refreshed, got \(outcome)")
        }
        XCTAssertFalse(session.isIncomplete)
        let resolvedItem = try await session.resolveIndex(
            client: client, index: 1, timeout: JOURNEY_TIMEOUT)
        switch resolvedItem.documentation {
        case .markupContent(let content):
            XCTAssertEqual(content.value, "Resolves the day.")
        default:
            XCTFail("expected resolved documentation")
        }
        let kinds: [Int] = seen.with { log in
            log.filter { $0["method"].asString == "textDocument/completion" }
                .map { $0["params"]["context"]["triggerKind"].asInt ?? -1 }
        }
        XCTAssertEqual(kinds, [2, 3])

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

        _ = try await client.shutdown(timeout: JOURNEY_TIMEOUT)
        await client.close()
        await waitUntilAsync("server exit") { exited.with { $0 } }
    }

    // MARK: - Remote transport journey (fake daemon channel)

    private final class JdtlsFakeChannel: RemoteLspChannel, @unchecked Sendable {
        let requestContinuation: AsyncStream<Request>.Continuation
        private var iterator: AsyncStream<Response>.Iterator

        init(
            requestContinuation: AsyncStream<Request>.Continuation, responses: AsyncStream<Response>
        ) {
            self.requestContinuation = requestContinuation
            self.iterator = responses.makeAsyncIterator()
        }

        func sendRequest(_ request: Request) async throws {
            requestContinuation.yield(request)
        }

        func nextResponse() async throws -> Response? {
            await iterator.next()
        }
    }

    private struct FakeDaemonLog: Sendable {
        var spawnProgram: String?
        var spawnArgs: [String] = []
        var spawnCwd: String?
        var spawnEnvCount: Int = 0
        var seen: [LspJSON] = []
        var closed = false
    }

    private func runFakeJdtlsDaemon(
        requests: AsyncStream<Request>,
        responses: AsyncStream<Response>.Continuation,
        log: LockedValue<FakeDaemonLog>
    ) async {
        var decoder = FrameDecoder()
        for await request in requests {
            switch request {
            case .lspSpawn(let id, let program, let args, let cwd, let env):
                log.with {
                    $0.spawnProgram = program
                    $0.spawnArgs = args
                    $0.spawnCwd = cwd
                    $0.spawnEnvCount = env.count
                }
                responses.yield(.lspSpawned(id: id))
            case .lspData(let id, let data):
                let bodies: [[UInt8]]
                do {
                    bodies = try decoder.feed(Array(data.utf8))
                } catch {
                    continue
                }
                for body in bodies {
                    guard let value = parseLSPJSON(bytes: body) else { continue }
                    log.with { $0.seen.append(value) }
                    let method = value["method"].asString ?? ""
                    func framed(_ result: LspJSON) {
                        let payload = lspObject([
                            ("jsonrpc", .string("2.0")),
                            ("id", value.value(forKey: "id") ?? .null),
                            ("result", result),
                        ])
                        let bytes = encodeBytes(Array(serializeLSPJSON(payload).utf8))
                        responses.yield(
                            .lspData(id: id, data: String(decoding: bytes, as: UTF8.self)))
                    }
                    switch method {
                    case "initialize":
                        framed(
                            lspObject([
                                ("capabilities", jdtlsCapabilities()),
                                ("serverInfo", lspObject([("name", .string("fake-jdtls"))])),
                            ]))
                    case "textDocument/didOpen":
                        let notification = lspObject([
                            ("jsonrpc", .string("2.0")),
                            ("method", .string("textDocument/publishDiagnostics")),
                            (
                                "params",
                                lspObject([
                                    ("uri", value["params"]["textDocument"]["uri"]),
                                    (
                                        "diagnostics",
                                        .array([
                                            lspObject([
                                                (
                                                    "range",
                                                    lspObject([
                                                        (
                                                            "start",
                                                            lspObject([
                                                                ("line", .int(4)),
                                                                ("character", .int(15)),
                                                            ])
                                                        ),
                                                        (
                                                            "end",
                                                            lspObject([
                                                                ("line", .int(4)),
                                                                ("character", .int(17)),
                                                            ])
                                                        ),
                                                    ])
                                                ),
                                                ("severity", .int(1)),
                                                ("message", .string("';' expected")),
                                            ])
                                        ])
                                    ),
                                ])
                            ),
                        ])
                        let bytes = encodeBytes(Array(serializeLSPJSON(notification).utf8))
                        responses.yield(
                            .lspData(id: id, data: String(decoding: bytes, as: UTF8.self)))
                    case "textDocument/hover":
                        framed(
                            lspObject([
                                (
                                    "contents",
                                    lspObject([
                                        ("kind", .string("markdown")),
                                        ("value", .string("```java\nint solve()\n```")),
                                    ])
                                ),
                                ("echoUri", value["params"]["textDocument"]["uri"]),
                            ]))
                    case "shutdown":
                        framed(.null)
                    default:
                        break
                    }
                }
            case .lspClose(let id):
                log.with { $0.closed = true }
                responses.yield(.exit(id: id, code: 0))
            default:
                break
            }
        }
    }

    // core/crates/lsp/tests/java_jdtls.rs::java_journey_over_remote_transport
    func testJavaJourneyOverRemoteTransport() async throws {
        let plan = try gradlePlan("/remote/ws")
        XCTAssertEqual(plan.rootPath, "/remote/ws")

        let (requestStream, requestContinuation) = AsyncStream<Request>.makeStream()
        let (responseStream, responseContinuation) = AsyncStream<Response>.makeStream()
        let log = LockedValue<FakeDaemonLog>(FakeDaemonLog())
        let daemon = Task {
            await runFakeJdtlsDaemon(
                requests: requestStream, responses: responseContinuation, log: log)
        }
        defer {
            requestContinuation.finish()
            responseContinuation.finish()
            daemon.cancel()
        }
        let channel = JdtlsFakeChannel(
            requestContinuation: requestContinuation, responses: responseStream)
        let handler = SessionHandler(fromPlan: plan, buffers: { _ in Buffer(text: JAVA_SRC) })
        let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/ws")
        let options = RemoteLspOptions.fromLaunchPlan(plan, uriMapping: mapping)
        let transport = try await RemoteLspTransport.connect(
            channel: channel, sessionID: 42, options: options)

        let spawn = log.with { ($0.spawnProgram, $0.spawnArgs, $0.spawnCwd) }
        XCTAssertEqual(spawn.0, "jdtls")
        XCTAssertEqual(spawn.1, ["-data", "/remote/ws/.gradle/jdtls-workspace"])
        XCTAssertEqual(spawn.2, "/remote/ws")

        let client = LspClient(reader: transport, writer: transport, handler: handler)
        let result = try await client.initialize(
            params: plan.initializeParams(capabilities: defaultClientCapabilities()),
            timeout: JOURNEY_TIMEOUT)
        XCTAssertEqual(result.serverInfo?.name, "fake-jdtls")

        try await client.didOpen(uri: CLIENT_URI, languageId: "java", version: 1, text: JAVA_SRC)
        await waitUntilAsync("remote diagnostics stored") {
            handler.diagnostics().stored(CLIENT_URI).count == 1
        }
        let initSeen = try XCTUnwrap(
            log.with { $0.seen.first { $0["method"].asString == "initialize" } })
        XCTAssertEqual(
            initSeen["params"]["workspaceFolders"][0]["uri"].asString, "file:///remote/ws")
        let openSeen = try XCTUnwrap(
            log.with { $0.seen.first { $0["method"].asString == "textDocument/didOpen" } })
        XCTAssertEqual(openSeen["params"]["textDocument"]["uri"].asString, REMOTE_URI)
        XCTAssertEqual(openSeen["params"]["textDocument"]["languageId"].asString, "java")

        let hover = try await client.request(
            method: "textDocument/hover",
            params: lspObject([
                ("textDocument", lspObject([("uri", .string(CLIENT_URI))])),
                ("position", lspObject([("line", .int(3)), ("character", .int(9))])),
            ]),
            timeout: JOURNEY_TIMEOUT)
        XCTAssertEqual(hover["echoUri"].asString, CLIENT_URI)
        XCTAssertEqual(hover["contents"]["value"].asString, "```java\nint solve()\n```")

        _ = try await client.shutdown(timeout: JOURNEY_TIMEOUT)
        await client.close()
        await waitUntilAsync("lsp close recorded") { log.with { $0.closed } }
    }
}
