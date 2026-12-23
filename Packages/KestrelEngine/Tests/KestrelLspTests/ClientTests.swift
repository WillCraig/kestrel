import KestrelTestSupport
// Ported from core/crates/lsp/src/client.rs
import XCTest

@testable import KestrelLsp

final class RecordingHandler: LspHandler {
    private let lock = NSLock()
    private var _notifications: [KestrelLsp.Notification] = []
    private var _requests: [ServerRequest] = []
    let config: LspJSON
    let answerConfig: Bool

    init(config: LspJSON = .null, answerConfig: Bool = false) {
        self.config = config
        self.answerConfig = answerConfig
    }

    var notifications: [KestrelLsp.Notification] {
        withLocked(lock) { _notifications }
    }

    var requests: [ServerRequest] {
        withLocked(lock) { _requests }
    }

    func onNotification(_ notification: KestrelLsp.Notification) {
        withLocked(lock) { _notifications.append(notification) }
    }

    func onServerRequest(_ request: ServerRequest) -> Result<LspJSON?, LspError> {
        withLocked(lock) { _requests.append(request) }
        switch request.method {
        case "workspace/configuration" where answerConfig:
            do {
                return .success(
                    try workspaceConfigurationResponse(params: request.params, config: config))
            } catch let error as LspError {
                return .failure(error)
            } catch {
                return .failure(.serialization(String(describing: error)))
            }
        case "window/workDoneProgress/create":
            return .success(.null)
        default:
            return .failure(rpcMethodNotFound(method: request.method))
        }
    }
}

final class ClientTests: XCTestCase {
    private func incrementalCapabilities() -> LspJSON {
        lspObject([
            ("positionEncoding", .string("utf-16")),
            (
                "textDocumentSync",
                lspObject([
                    ("openClose", .bool(true)),
                    ("change", .int(2)),
                    ("save", lspObject([("includeText", .bool(true))])),
                ])
            ),
            ("hoverProvider", .bool(true)),
        ])
    }

    private func serverInitialize(
        _ server: LspTransport<InMemoryEndpoint, InMemoryEndpoint>,
        capabilities: LspJSON
    ) async throws -> LspJSON {
        let req = try await serverNext(server)
        XCTAssertEqual(req["method"], .string("initialize"))
        try await server.send(
            lspObject([
                ("jsonrpc", .string("2.0")),
                ("id", req["id"]),
                (
                    "result",
                    lspObject([
                        ("capabilities", capabilities),
                        (
                            "serverInfo",
                            lspObject([
                                ("name", .string("fake-lsp")),
                                ("version", .string("1.2.3")),
                            ])
                        ),
                    ])
                ),
            ]))
        let initialized = try await serverNext(server)
        XCTAssertEqual(initialized["method"], .string("initialized"))
        return req
    }

    private func initializedClient(
        capabilities: LspJSON,
        handler: RecordingHandler = RecordingHandler()
    ) async throws -> (
        LspClient,
        RecordingHandler,
        LspTransport<InMemoryEndpoint, InMemoryEndpoint>,
        InMemoryEndpoint
    ) {
        let (clientEndpoint, serverEndpoint) = InMemoryEndpoint.makePair()
        let client = LspClient(reader: clientEndpoint, writer: clientEndpoint, handler: handler)
        let server = LspTransport(reader: serverEndpoint, writer: serverEndpoint)
        let handshake = Task {
            () async throws -> LspTransport<InMemoryEndpoint, InMemoryEndpoint> in
            _ = try await serverInitialize(server, capabilities: capabilities)
            return server
        }
        let result = try await client.initialize(
            params: initializeParams(
                workspaceFolders: [WorkspaceFolder(uri: "file:///ws", name: "ws")],
                capabilities: defaultClientCapabilities()
            ),
            timeout: .seconds(5)
        )
        XCTAssertEqual(result.serverInfo?.name, "fake-lsp")
        let readyServer = try await handshake.value
        return (client, handler, readyServer, serverEndpoint)
    }

    // core/crates/lsp/src/client.rs::lifecycle_negotiates_and_shuts_down_in_order
    func testLifecycleNegotiatesAndShutsDownInOrder() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let negotiated = try XCTUnwrap(client.negotiated())
        XCTAssertEqual(negotiated.syncKind, .incremental)
        XCTAssertTrue(negotiated.openClose)
        XCTAssertTrue(negotiated.saveIncludeText)
        XCTAssertEqual(negotiated.positionEncoding, "utf-16")
        XCTAssertEqual(client.state(), .ready)

        let log = LockedValue<[String]>([])
        let serverTask = Task {
            let shutdown = try await serverNext(server)
            XCTAssertEqual(shutdown["method"], .string("shutdown"))
            log.with { $0.append("shutdown") }
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", shutdown["id"]),
                    ("result", .null),
                ]))
            let exit = try await serverNext(server)
            XCTAssertEqual(exit["method"], .string("exit"))
            log.with { $0.append("exit") }
        }
        _ = try await client.shutdown(timeout: .seconds(2))
        XCTAssertEqual(client.state(), .exited)
        try await serverTask.value
        XCTAssertEqual(log.with { $0 }, ["shutdown", "exit"])
        do {
            _ = try await client.request(
                method: "textDocument/hover", params: lspObject([]), timeout: .seconds(1))
            XCTFail("expected Closed")
        } catch let error as LspError {
            XCTAssertEqual(error, .closed)
        }
    }

    // core/crates/lsp/src/client.rs::requests_correlate_out_of_order_with_interleaved_notification
    func testRequestsCorrelateOutOfOrderWithInterleavedNotification() async throws {
        let (client, handler, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let serverTask = Task {
            var reqs: [LspJSON] = []
            for _ in 0..<3 {
                reqs.append(try await serverNext(server))
            }
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("method", .string("textDocument/publishDiagnostics")),
                    (
                        "params",
                        lspObject([
                            ("uri", .string("file:///ws/a.rs")),
                            ("diagnostics", .array([])),
                        ])
                    ),
                ]))
            for (index, req) in reqs.enumerated().reversed() {
                try await server.send(
                    lspObject([
                        ("jsonrpc", .string("2.0")),
                        ("id", req["id"]),
                        (
                            "result",
                            lspObject([
                                ("echo", req["method"]),
                                ("n", .int(Int64(index))),
                            ])
                        ),
                    ]))
            }
        }
        let methods = ["textDocument/hover", "textDocument/completion", "textDocument/definition"]
        let tasks = methods.map { method in
            Task { () async throws -> LspJSON in
                try await client.request(
                    method: method, params: lspObject([]), timeout: .seconds(5))
            }
        }
        var results: [LspJSON] = []
        for task in tasks {
            results.append(try await task.value)
        }
        try await serverTask.value
        let echoes = results.compactMap { $0["echo"].asString }
        XCTAssertEqual(echoes.count, 3)
        XCTAssertEqual(Set(echoes), Set(methods))
        let delivered = await waitUntil {
            handler.notifications.contains { $0.method == "textDocument/publishDiagnostics" }
        }
        XCTAssertTrue(delivered, "handler missed diagnostics")
    }

    // core/crates/lsp/src/client.rs::error_response_surfaces_rpc_error
    func testErrorResponseSurfacesRpcError() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let serverTask = Task {
            let req = try await serverNext(server)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", req["id"]),
                    (
                        "error",
                        lspObject([
                            ("code", .int(-32603)),
                            ("message", .string("boom")),
                            ("data", lspObject([("x", .int(1))])),
                        ])
                    ),
                ]))
        }
        do {
            _ = try await client.request(
                method: "textDocument/hover", params: lspObject([]), timeout: .seconds(2))
            XCTFail("expected Rpc error")
        } catch let error as LspError {
            XCTAssertEqual(
                error,
                .rpc(
                    code: -32603,
                    message: "boom",
                    data: parseLSPJSON("{\"x\":1}")
                )
            )
        }
        try await serverTask.value
    }

    // core/crates/lsp/src/client.rs::timeout_sends_cancel_request
    func testTimeoutSendsCancelRequest() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let seen = LockedValue<(LspJSON?, LspJSON?)>((nil, nil))
        let serverTask = Task {
            let req = try await serverNext(server)
            let cancel = try await serverNext(server)
            seen.with { $0 = (req, cancel) }
        }
        do {
            _ = try await client.request(
                method: "slow/method", params: lspObject([]), timeout: .milliseconds(80))
            XCTFail("expected Timeout")
        } catch let error as LspError {
            if case .timeout(let method, _) = error {
                XCTAssertEqual(method, "slow/method")
            } else {
                XCTFail("expected Timeout, got \(error)")
            }
        }
        try await serverTask.value
        let (req, cancel) = seen.with { $0 }
        XCTAssertEqual(cancel?["method"], .string("$/cancelRequest"))
        XCTAssertEqual(cancel?["params"]["id"], req?["id"])
    }

    // core/crates/lsp/src/client.rs::manual_cancel_resolves_receiver_and_notifies_server
    func testManualCancelResolvesReceiverAndNotifiesServer() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let cancelMethod = LockedValue<String>("")
        let serverTask = Task {
            _ = try await serverNext(server)
            let cancel = try await serverNext(server)
            cancelMethod.with { $0 = cancel["method"].asString ?? "" }
        }
        let (id, handle) = try await client.sendRequest(
            method: "slow/method", params: lspObject([]))
        try await client.cancel(id)
        let result = await handle.result()
        guard case .failure(let error) = result else {
            XCTFail("expected cancellation failure")
            return
        }
        XCTAssertEqual(error, .cancelled(id: id))
        try await serverTask.value
        XCTAssertEqual(cancelMethod.with { $0 }, "$/cancelRequest")
    }

    // core/crates/lsp/src/client.rs::server_requests_are_answered_and_unknown_methods_rejected
    func testServerRequestsAreAnsweredAndUnknownMethodsRejected() async throws {
        let config = parseLSPJSON("{\"editor\":{\"fontSize\":14}}")!
        let handler = RecordingHandler(config: config, answerConfig: true)
        let (client, server) = makeClientPair(handler: handler)
        let replies = LockedValue<[LspJSON]>([])
        let serverTask = Task {
            let initReq = try await serverNext(server)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", initReq["id"]),
                    (
                        "result",
                        lspObject([
                            ("capabilities", lspObject([("textDocumentSync", .int(2))]))
                        ])
                    ),
                ]))
            _ = try await serverNext(server)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", .string("srv-1")),
                    ("method", .string("workspace/configuration")),
                    (
                        "params",
                        lspObject([
                            (
                                "items",
                                .array([
                                    lspObject([("section", .string("editor.fontSize"))]),
                                    lspObject([("section", .string("missing.path"))]),
                                ])
                            )
                        ])
                    ),
                ]))
            let configReply = try await serverNext(server)
            try await server.send(
                lspObject([
                    ("jsonrpc", .string("2.0")),
                    ("id", .int(99)),
                    ("method", .string("client/registerCapability")),
                    ("params", lspObject([("registrations", .array([]))])),
                ]))
            let unknownReply = try await serverNext(server)
            replies.with { $0 = [configReply, unknownReply] }
        }
        _ = try await client.initialize(
            params: initializeParams(capabilities: defaultClientCapabilities()),
            timeout: .seconds(2)
        )
        try await serverTask.value
        let seen = replies.with { $0 }
        XCTAssertEqual(seen[0]["id"], .string("srv-1"))
        let result = seen[0]["result"].asArray
        XCTAssertEqual(result?.count, 2)
        XCTAssertEqual(result?[0].asInt, 14)
        XCTAssertEqual(result?[1], .null)
        XCTAssertEqual(seen[1]["id"].asInt, 99)
        XCTAssertEqual(seen[1]["error"]["code"].asInt64, ERROR_METHOD_NOT_FOUND)
        XCTAssertEqual(handler.requests.count, 2)
    }

    // core/crates/lsp/src/client.rs::document_sync_incremental_tracks_versions
    func testDocumentSyncIncrementalTracksVersions() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let seen = LockedValue<[LspJSON]>([])
        let serverTask = Task {
            var messages: [LspJSON] = []
            for _ in 0..<5 {
                messages.append(try await serverNext(server))
            }
            seen.with { $0 = messages }
        }
        let uri = "file:///ws/main.rs"
        try await client.didOpen(uri: uri, languageId: "rust", version: 1, text: "fn main() {}\n")
        do {
            try await client.didOpen(uri: uri, languageId: "rust", version: 1, text: "x")
            XCTFail("expected DocumentAlreadyOpen")
        } catch let error as LspError {
            XCTAssertEqual(error, .documentAlreadyOpen(uri))
        }
        try await client.didChange(
            uri: uri,
            changes: [
                TextDocumentContentChangeEvent(range: range(0, 0, 0, 2), text: "fn")
            ])
        try await client.didChangeFull(uri: uri, text: "fn main() { println!(); }\n")
        XCTAssertEqual(client.documentVersion(uri), 3)
        try await client.didSave(uri: uri, includeText: "fn main() { println!(); }\n")
        try await client.didClose(uri: uri)
        XCTAssertFalse(client.isOpen(uri))
        do {
            try await client.didChangeFull(uri: uri, text: "too late")
            XCTFail("expected DocumentNotOpen")
        } catch let error as LspError {
            XCTAssertEqual(error, .documentNotOpen(uri))
        }
        try await serverTask.value
        let messages = seen.with { $0 }
        XCTAssertEqual(messages[0]["method"], .string("textDocument/didOpen"))
        XCTAssertEqual(messages[0]["params"]["textDocument"]["version"].asInt, 1)
        XCTAssertEqual(messages[1]["method"], .string("textDocument/didChange"))
        XCTAssertEqual(messages[1]["params"]["textDocument"]["version"].asInt, 2)
        XCTAssertEqual(
            messages[1]["params"]["contentChanges"][0]["range"]["start"]["character"].asInt,
            0
        )
        XCTAssertEqual(messages[2]["params"]["textDocument"]["version"].asInt, 3)
        XCTAssertFalse(messages[2]["params"]["contentChanges"][0].hasKey("range"))
        XCTAssertEqual(messages[3]["method"], .string("textDocument/didSave"))
        XCTAssertEqual(messages[3]["params"]["text"].asString, "fn main() { println!(); }\n")
        XCTAssertEqual(messages[4]["method"], .string("textDocument/didClose"))
    }

    // core/crates/lsp/src/client.rs::full_sync_coalesces_to_last_full_change
    func testFullSyncCoalescesToLastFullChange() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: lspObject([("textDocumentSync", .int(1))])
        )
        let seen = LockedValue<[LspJSON]>([])
        let serverTask = Task {
            let open = try await serverNext(server)
            let change = try await serverNext(server)
            seen.with { $0 = [open, change] }
        }
        let uri = "file:///ws/a.py"
        try await client.didOpen(uri: uri, languageId: "python", version: 7, text: "x = 1\n")
        let ranged = TextDocumentContentChangeEvent(range: range(0, 0, 0, 1), text: "BAD")
        do {
            try await client.didChange(uri: uri, changes: [ranged])
            XCTFail("expected InvalidChange")
        } catch let error as LspError {
            if case .invalidChange = error {
            } else {
                XCTFail("expected InvalidChange, got \(error)")
            }
        }
        try await client.didChange(
            uri: uri,
            changes: [
                ranged,
                TextDocumentContentChangeEvent(range: nil, text: "x = 2\n"),
            ])
        try await serverTask.value
        let messages = seen.with { $0 }
        let changes = messages[1]["params"]["contentChanges"].asArray
        XCTAssertEqual(changes?.count, 1)
        XCTAssertEqual(changes?[0]["text"].asString, "x = 2\n")
        XCTAssertEqual(messages[1]["params"]["textDocument"]["version"].asInt, 8)
    }

    // core/crates/lsp/src/client.rs::requests_before_initialize_and_double_initialize_fail
    func testRequestsBeforeInitializeAndDoubleInitializeFail() async throws {
        let handler = RecordingHandler()
        let (client, server) = makeClientPair(handler: handler)
        do {
            _ = try await client.request(
                method: "textDocument/hover", params: lspObject([]), timeout: .seconds(1))
            XCTFail("expected NotReady")
        } catch let error as LspError {
            XCTAssertEqual(error, .notReady(state: .uninitialized))
        }
        do {
            try await client.notify(
                method: "workspace/didChangeConfiguration", params: lspObject([]))
            XCTFail("expected NotReady")
        } catch let error as LspError {
            if case .notReady = error {} else { XCTFail("expected NotReady, got \(error)") }
        }
        let serverTask = Task {
            _ = try await serverInitialize(server, capabilities: incrementalCapabilities())
        }
        _ = try await client.initialize(
            params: initializeParams(capabilities: defaultClientCapabilities()),
            timeout: .seconds(2)
        )
        try await serverTask.value
        do {
            _ = try await client.initialize(
                params: initializeParams(capabilities: defaultClientCapabilities()),
                timeout: .seconds(1)
            )
            XCTFail("expected InvalidState")
        } catch let error as LspError {
            if case .invalidState = error {} else { XCTFail("expected InvalidState, got \(error)") }
        }
    }

    // core/crates/lsp/src/client.rs::server_eof_fails_pending_requests
    func testServerEofFailsPendingRequests() async throws {
        let (client, _, server, serverEndpoint) = try await initializedClient(
            capabilities: incrementalCapabilities()
        )
        let serverTask = Task {
            _ = try await serverNext(server)
            serverEndpoint.close()
        }
        do {
            _ = try await client.request(
                method: "textDocument/hover", params: lspObject([]), timeout: .seconds(5))
            XCTFail("expected ConnectionClosed")
        } catch let error as LspError {
            if case .connectionClosed = error {
            } else {
                XCTFail("expected ConnectionClosed, got \(error)")
            }
        }
        XCTAssertEqual(client.state(), .exited)
        try await serverTask.value
    }

    // core/crates/lsp/src/client.rs::shutdown_timeout_still_sends_exit
    func testShutdownTimeoutStillSendsExit() async throws {
        let (client, _, server, _) = try await initializedClient(
            capabilities: incrementalCapabilities())
        let exitMethod = LockedValue<String>("")
        let serverTask = Task {
            let shutdown = try await serverNext(server)
            XCTAssertEqual(shutdown["method"], .string("shutdown"))
            var sawCancel = false
            while true {
                let msg = try await serverNext(server)
                if let method = msg["method"].asString {
                    if method == "$/cancelRequest" {
                        sawCancel = true
                    } else {
                        exitMethod.with { $0 = method }
                        break
                    }
                } else {
                    break
                }
            }
            XCTAssertTrue(sawCancel, "expected $/cancelRequest before exit")
        }
        do {
            _ = try await client.shutdown(timeout: .milliseconds(100))
            XCTFail("expected Timeout")
        } catch let error as LspError {
            if case .timeout = error {} else { XCTFail("expected Timeout, got \(error)") }
        }
        XCTAssertEqual(client.state(), .exited)
        try await serverTask.value
        XCTAssertEqual(exitMethod.with { $0 }, "exit")
    }

    // core/crates/lsp/src/client.rs::negotiate_position_encoding_fallbacks
    func testNegotiatePositionEncodingFallbacks() {
        let offered = ["utf-16"]
        XCTAssertEqual(negotiatePositionEncoding(offered: offered, serverPick: nil), "utf-16")
        XCTAssertEqual(negotiatePositionEncoding(offered: offered, serverPick: "utf-8"), "utf-16")
        let offeredUtf8 = ["utf-8", "utf-16"]
        XCTAssertEqual(
            negotiatePositionEncoding(offered: offeredUtf8, serverPick: "utf-8"), "utf-8")
    }

    // core/crates/lsp/src/client.rs::workspace_configuration_resolves_sections
    func testWorkspaceConfigurationResolvesSections() throws {
        let config = parseLSPJSON("{\"editor\":{\"fontSize\":13},\"null_section\":null}")!
        let params = parseLSPJSON(
            """
            {"items":[
              {"section":"editor.fontSize"},
              {"section":"editor"},
              {"section":"nope"},
              {},
              {"section":""},
              {"section":"null_section.deep"}
            ]}
            """)!
        let out = try workspaceConfigurationResponse(params: params, config: config)
        let items = try XCTUnwrap(out.asArray)
        XCTAssertEqual(items.count, 6)
        XCTAssertEqual(items[0].asInt, 13)
        XCTAssertEqual(items[1]["fontSize"].asInt, 13)
        XCTAssertEqual(items[2], .null)
        XCTAssertEqual(items[3], config)
        XCTAssertEqual(items[4], config)
        XCTAssertEqual(items[5], .null)
        do {
            _ = try workspaceConfigurationResponse(params: lspObject([]), config: config)
            XCTFail("expected INVALID_PARAMS")
        } catch let error as LspError {
            if case .rpc(let code, _, _) = error {
                XCTAssertEqual(code, ERROR_INVALID_PARAMS)
            } else {
                XCTFail("expected Rpc, got \(error)")
            }
        }
    }

    // core/crates/lsp/src/client.rs::classify_never_panics_and_tolerates_shapes
    func testClassifyNeverPanicsAndToleratesShapes() {
        let samples = [
            "null", "[]", "{}", "{\"id\":1}", "{\"id\":null,\"result\":1}",
            "{\"method\":\"m\"}", "{\"method\":\"m\",\"id\":2.5}",
            "{\"id\":\"x\",\"error\":{}}", "{\"id\":1,\"result\":null}",
        ]
        for sample in samples {
            _ = classify(parseLSPJSON(sample)!)
        }
        let response = classify(parseLSPJSON("{\"id\":1,\"result\":null}")!)
        if case .success(.response) = response {
        } else {
            XCTFail("expected Response")
        }
    }

    // core/crates/lsp/src/client.rs::default_capabilities_offer_utf16_only
    func testDefaultCapabilitiesOfferUtf16Only() {
        let caps = defaultClientCapabilities()
        let encodings = caps["general"]["positionEncodings"].asArray?.compactMap { $0.asString }
        XCTAssertEqual(encodings, ["utf-16"])
    }

    // core/crates/lsp/src/client.rs::session_handler_answers_configuration_and_acks_progress
    func testSessionHandlerAnswersConfigurationAndAcksProgress() throws {
        let plan = try XCTUnwrap(
            ServerRegistry.builtin().forLanguage(.java)?.buildLaunch(nil, root: "/ws/aoc")
        )
        let handler = SessionHandler(fromPlan: plan, buffers: { _ in nil })
        let configReq = ServerRequest(
            id: .number(7),
            method: "workspace/configuration",
            params: parseLSPJSON(
                """
                {"items":[{"section":"java.configuration"},{"section":"java.format"}]}
                """)!
        )
        let result = try handler.onServerRequest(configReq).get()
        let items = try XCTUnwrap(result?.asArray)
        XCTAssertEqual(items[0]["updateBuildConfiguration"].asString, "automatic")
        XCTAssertEqual(items[1]["enabled"].asBool, true)

        for method in ["window/workDoneProgress/create", "client/registerCapability"] {
            let req = ServerRequest(id: .number(8), method: method, params: lspObject([]))
            let value = try handler.onServerRequest(req).get()
            XCTAssertEqual(value, .some(.null))
        }
        let unknown = ServerRequest(id: .text("srv-1"), method: "java/unknown", params: .null)
        let failure = handler.onServerRequest(unknown)
        guard case .failure(let error) = failure else {
            XCTFail("expected failure")
            return
        }
        XCTAssertEqual(error, rpcMethodNotFound(method: "java/unknown"))
    }

    // core/crates/lsp/src/client.rs::session_handler_routes_publish_diagnostics_into_store
    func testSessionHandlerRoutesPublishDiagnosticsIntoStore() throws {
        let plan = try XCTUnwrap(
            ServerRegistry.builtin().forLanguage(.java)?.buildLaunch(nil, root: "/ws/aoc")
        )
        let uri = "file:///ws/aoc/Day01.java"
        let handler = SessionHandler(
            fromPlan: plan,
            buffers: { candidate in
                candidate == uri ? Buffer(text: "class Day01 { int x }\n") : nil
            })
        let params = parseLSPJSON(
            """
            {
              "uri": "file:///ws/aoc/Day01.java",
              "diagnostics": [{
                "range": {
                  "start": {"line": 0, "character": 20},
                  "end": {"line": 0, "character": 21}
                },
                "severity": 1,
                "message": "';' expected"
              }]
            }
            """)!
        XCTAssertTrue(handler.applyDiagnostics(params))
        let store = handler.diagnostics()
        let stored = store.stored(uri)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].diagnostic.message, "';' expected")
        XCTAssertEqual(store.countsFor(uri).errors, 1)

        XCTAssertFalse(
            handler.applyDiagnostics(
                parseLSPJSON(
                    """
                    {"uri":"file:///ws/aoc/Other.java","diagnostics":[]}
                    """)!))
        XCTAssertFalse(handler.applyDiagnostics(parseLSPJSON("{}")!))

        handler.onNotification(
            KestrelLsp.Notification(
                method: "textDocument/publishDiagnostics",
                params: parseLSPJSON("{\"uri\":\"\(uri)\",\"diagnostics\":[]}")!
            ))
        XCTAssertTrue(handler.diagnostics().stored(uri).isEmpty)
    }

    // core/crates/lsp/src/client.rs::session_handler_notification_log_is_bounded
    func testSessionHandlerNotificationLogIsBounded() {
        let handler = SessionHandler(configuration: lspObject([]), buffers: { _ in nil })
        for i in 0..<(MAX_SESSION_NOTIFICATIONS + 44) {
            handler.onNotification(
                KestrelLsp.Notification(
                    method: "window/logMessage",
                    params: lspObject([("n", .int(Int64(i)))])
                ))
        }
        let log = handler.notifications()
        XCTAssertEqual(log.count, MAX_SESSION_NOTIFICATIONS)
        XCTAssertEqual(log[0].params["n"].asInt, 44)
        XCTAssertEqual(log[log.count - 1].params["n"].asInt, MAX_SESSION_NOTIFICATIONS + 43)
    }

    // core/crates/lsp/src/client.rs::default_capabilities_advertise_navigation
    func testDefaultCapabilitiesAdvertiseNavigation() {
        let caps = defaultClientCapabilities()
        let td = caps["textDocument"]
        let hover = td["hover"]
        XCTAssertEqual(
            hover["contentFormat"].asArray?.compactMap { $0.asString }, ["markdown", "plaintext"])
        let sig = td["signatureHelp"]
        XCTAssertEqual(sig["contextSupport"].asBool, true)
        XCTAssertEqual(sig["signatureInformation"]["activeParameterSupport"].asBool, true)
        for goto in [
            td["definition"], td["declaration"], td["typeDefinition"], td["implementation"],
        ] {
            XCTAssertEqual(goto["linkSupport"].asBool, true)
        }
        XCTAssertEqual(td["documentSymbol"]["hierarchicalDocumentSymbolSupport"].asBool, true)
        let rename = td["rename"]
        XCTAssertEqual(rename["prepareSupport"].asBool, true)
        XCTAssertEqual(rename["honorsChangeAnnotations"].asBool, true)

        let ws = caps["workspace"]
        XCTAssertNil(ws.value(forKey: "applyEdit"))
        let edit = ws["workspaceEdit"]
        XCTAssertEqual(edit["documentChanges"].asBool, true)
        XCTAssertEqual(
            edit["resourceOperations"].asArray?.compactMap { $0.asString },
            ["create", "rename", "delete"]
        )
        XCTAssertFalse(ws["symbol"].isNull)
    }
}
