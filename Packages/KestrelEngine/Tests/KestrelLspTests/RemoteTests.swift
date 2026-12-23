import Foundation
import KestrelTestSupport
// Ported from core/crates/lsp/src/remote.rs
import XCTest

@testable import KestrelLsp

private final class FakeChannel: RemoteLspChannel, @unchecked Sendable {
    let requestContinuation: AsyncStream<Request>.Continuation
    private var iterator: AsyncStream<Response>.Iterator

    init(
        requestContinuation: AsyncStream<Request>.Continuation,
        responses: AsyncStream<Response>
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

private enum FakeMode {
    case lsp
    case echo
    case rejectSpawn
}

private func fakeChannel(mode: FakeMode) -> (FakeChannel, LockedValue<[String]>) {
    let (requestStream, requestContinuation) = AsyncStream<Request>.makeStream()
    let (responseStream, responseContinuation) = AsyncStream<Response>.makeStream()
    let channel = FakeChannel(requestContinuation: requestContinuation, responses: responseStream)
    let log = LockedValue<[String]>([])
    Task {
        await runFakeDaemon(
            mode: mode,
            requests: requestStream,
            responses: responseContinuation,
            log: log
        )
    }
    return (channel, log)
}

private func runFakeDaemon(
    mode: FakeMode,
    requests: AsyncStream<Request>,
    responses: AsyncStream<Response>.Continuation,
    log: LockedValue<[String]>
) async {
    var decoder = FrameDecoder()
    var rootUri: LspJSON = .null
    var openUri: LspJSON = .null
    for await request in requests {
        switch request {
        case .lspSpawn(let id, let program, let args, let cwd, let env):
            let cwdText = cwd.map { "Some(\"\($0)\")" } ?? "None"
            log.with { $0.append("spawn \(program) \(args) cwd=\(cwdText) env=\(env.count)") }
            if mode == .rejectSpawn {
                responses.yield(.error(id: id, code: .io, message: "no such program on host"))
            } else {
                responses.yield(.lspSpawned(id: id))
            }
        case .lspData(let id, let data):
            if mode == .echo {
                responses.yield(.lspData(id: id, data: data))
                continue
            }
            guard let bodies = try? decoder.feed(Array(data.utf8)) else { continue }
            for body in bodies {
                guard let value = parseLSPJSON(bytes: body) else { continue }
                log.with { $0.append("msg \(serializeLSPJSON(value))") }
                let method = value["method"].asString ?? ""
                func reply(_ result: LspJSON) {
                    let responseObject = lspObject([
                        ("jsonrpc", .string("2.0")),
                        ("id", value.value(forKey: "id") ?? .null),
                        ("result", result),
                    ])
                    let framed = encodeBytes(Array(serializeLSPJSON(responseObject).utf8))
                    responses.yield(
                        .lspData(
                            id: id,
                            data: String(decoding: framed, as: UTF8.self)
                        ))
                }
                switch method {
                case "initialize":
                    let params = value["params"]
                    let folders = params["workspaceFolders"]
                    if let first = folders.asArray?.first {
                        rootUri = first["uri"]
                    } else {
                        rootUri = params["rootUri"]
                    }
                    reply(
                        lspObject([
                            (
                                "capabilities",
                                lspObject([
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
                            ),
                            ("serverInfo", lspObject([("name", .string("fake-lsp"))])),
                        ]))
                case "textDocument/didOpen":
                    openUri = value["params"]["textDocument"]["uri"]
                    let notification = lspObject([
                        ("jsonrpc", .string("2.0")),
                        ("method", .string("textDocument/publishDiagnostics")),
                        (
                            "params",
                            lspObject([
                                ("uri", openUri),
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
                                                            ("line", .int(0)),
                                                            ("character", .int(0)),
                                                        ])
                                                    ),
                                                    (
                                                        "end",
                                                        lspObject([
                                                            ("line", .int(0)),
                                                            ("character", .int(1)),
                                                        ])
                                                    ),
                                                ])
                                            ),
                                            ("severity", .int(1)),
                                            ("message", .string("remote diag")),
                                        ])
                                    ])
                                ),
                            ])
                        ),
                    ])
                    let framed = encodeBytes(Array(serializeLSPJSON(notification).utf8))
                    responses.yield(
                        .lspData(
                            id: id,
                            data: String(decoding: framed, as: UTF8.self)
                        ))
                case "textDocument/hover":
                    reply(
                        lspObject([
                            ("uri", value["params"]["textDocument"]["uri"]),
                            ("openUri", openUri),
                            ("rootUri", rootUri),
                        ]))
                case "shutdown":
                    reply(.null)
                default:
                    break
                }
            }
        case .lspClose(let id):
            log.with { $0.append("lsp-close") }
            responses.yield(.exit(id: id, code: 0))
        default:
            break
        }
    }
}

final class RemoteTests: XCTestCase {
    private func waitForLog(
        _ log: LockedValue<[String]>,
        _ needle: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let found = await waitUntil {
            log.with { lines in lines.contains { $0.contains(needle) } }
        }
        XCTAssertTrue(
            found, "log never gained \(needle): \(log.with { $0 })", file: file, line: line)
    }

    // core/crates/lsp/src/remote.rs::uri_mapping_rewrites_under_root_only
    func testURIMappingRewritesUnderRootOnly() {
        let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/ws")
        XCTAssertEqual(mapping.clientRootUri, "file:///client/ws")
        XCTAssertEqual(mapping.remoteRootUri, "file:///remote/ws")
        XCTAssertEqual(mapping.toRemoteUri("file:///client/ws"), "file:///remote/ws")
        XCTAssertEqual(
            mapping.toRemoteUri("file:///client/ws/src/a.rs"), "file:///remote/ws/src/a.rs")
        XCTAssertEqual(mapping.toRemoteUri("file:///client/ws2/a.rs"), "file:///client/ws2/a.rs")
        XCTAssertEqual(mapping.toRemoteUri("file:///elsewhere/a.rs"), "file:///elsewhere/a.rs")
        XCTAssertEqual(mapping.toRemoteUri("untitled:Untitled-1"), "untitled:Untitled-1")
        XCTAssertEqual(mapping.toClientUri("file:///remote/ws/a.rs"), "file:///client/ws/a.rs")
        let slashed = UriMapping(clientRoot: "file:///client/ws/", remoteRoot: "/remote/ws/")
        XCTAssertEqual(slashed.toRemoteUri("file:///client/ws/a.rs"), "file:///remote/ws/a.rs")
    }

    // core/crates/lsp/src/remote.rs::uri_mapping_json_rewrites_nested_uris_and_root_path
    func testURIMappingJSONRewritesNestedURIsAndRootPath() {
        let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/ws")
        let outbound = parseLSPJSON(
            """
            {
              "rootUri": "file:///client/ws",
              "rootPath": "/client/ws",
              "workspaceFolders": [{"uri": "file:///client/ws", "name": "ws"}],
              "textDocument": {"uri": "file:///client/ws/src/a.rs"},
              "locations": [{"uri": "file:///remote/ws/already.rs"}],
              "text": "mention file:///client/ws inside prose stays a plain string value",
              "count": 3
            }
            """)!
        let mapped = mapping.mapClientToRemoteJson(outbound)
        XCTAssertEqual(mapped["rootUri"].asString, "file:///remote/ws")
        XCTAssertEqual(mapped["rootPath"].asString, "/remote/ws")
        XCTAssertEqual(mapped["workspaceFolders"][0]["uri"].asString, "file:///remote/ws")
        XCTAssertEqual(mapped["textDocument"]["uri"].asString, "file:///remote/ws/src/a.rs")
        XCTAssertEqual(mapped["locations"][0]["uri"].asString, "file:///remote/ws/already.rs")
        XCTAssertEqual(
            mapped["text"].asString,
            "mention file:///client/ws inside prose stays a plain string value"
        )
        XCTAssertEqual(mapped["count"].asInt, 3)

        let inbound = parseLSPJSON(
            """
            {"uri": "file:///remote/ws/src/a.rs", "diagnostics": [{"message": "file:///remote/ws prose"}]}
            """)!
        let back = mapping.mapRemoteToClientJson(inbound)
        XCTAssertEqual(back["uri"].asString, "file:///client/ws/src/a.rs")
        XCTAssertEqual(back["diagnostics"][0]["message"].asString, "file:///remote/ws prose")
    }

    // core/crates/lsp/src/remote.rs::options_from_launch_plan_carry_command_args_and_root
    func testOptionsFromLaunchPlanCarryCommandArgsAndRoot() throws {
        let registry = ServerRegistry.builtin()
        let plan = try XCTUnwrap(
            registry.forLanguage(.rust)?.buildLaunch(nil, root: "/remote/ws")
        )
        let options = RemoteLspOptions.fromLaunchPlan(plan, uriMapping: nil)
        XCTAssertEqual(options.program, plan.command)
        XCTAssertEqual(options.args, plan.args)
        XCTAssertEqual(options.cwd, "/remote/ws")
        XCTAssertTrue(options.env.isEmpty)
        XCTAssertNil(options.uriMapping)
    }

    // core/crates/lsp/src/remote.rs::path_uri_conversions_roundtrip_and_encode
    func testPathURIConversionsRoundtripAndEncode() {
        XCTAssertEqual(pathToFileUri("/my proj/café.rs"), "file:///my%20proj/caf%C3%A9.rs")
        XCTAssertEqual(fileUriToPath("file:///my%20proj/caf%C3%A9.rs"), "/my proj/café.rs")
        XCTAssertEqual(fileUriToPath("file://localhost/ws/a.rs"), "/ws/a.rs")
        XCTAssertNil(fileUriToPath("https://example.com/a"))
        let path = "/100%/a%b.rs"
        XCTAssertEqual(fileUriToPath(pathToFileUri(path)), path)
    }

    // core/crates/lsp/src/remote.rs::prop_tests::uri_mapping_roundtrips_any_suffix_under_root
    func testURIMappingRoundtripsAnySuffixUnderRoot() {
        var rng = SplitMix64(seed: 0x7001)
        for _ in 0..<256 {
            let suffix = randomPrintable(&rng, maxLen: 40)
            let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/host/ws")
            let clientUri = "file:///client/ws/\(suffix)"
            let remoteUri = mapping.toRemoteUri(clientUri)
            XCTAssertEqual(remoteUri, "file:///remote/host/ws/\(suffix)")
            XCTAssertEqual(mapping.toClientUri(remoteUri), clientUri)
        }
    }

    // core/crates/lsp/src/remote.rs::prop_tests::uri_mapping_leaves_foreign_values_unchanged
    func testURIMappingLeavesForeignValuesUnchanged() {
        var rng = SplitMix64(seed: 0x7002)
        for _ in 0..<256 {
            let text = randomPrintable(&rng, maxLen: 60)
            let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/ws")
            if !text.hasPrefix("file:///client/ws") && !text.hasPrefix("file:///remote/ws") {
                XCTAssertEqual(mapping.toRemoteUri(text), text)
                XCTAssertEqual(mapping.toClientUri(text), text)
            }
        }
    }

    // core/crates/lsp/src/remote.rs::prop_tests::path_roundtrips_through_file_uri
    func testPathRoundtripsThroughFileURI() {
        var rng = SplitMix64(seed: 0x7003)
        for _ in 0..<256 {
            let length = 1 + rng.nextInt(upperBound: 40)
            var scalars = String.UnicodeScalarView()
            for _ in 0..<length {
                scalars.append(Unicode.Scalar(0x20 + rng.nextInt(upperBound: 95))!)
            }
            let path = String(scalars)
            let full = "/\(path)"
            XCTAssertEqual(fileUriToPath(pathToFileUri(full)), full)
        }
    }

    // core/crates/lsp/src/remote.rs::prop_tests::json_mapping_outbound_is_idempotent
    func testJSONMappingOutboundIsIdempotent() {
        var rng = SplitMix64(seed: 0x7004)
        let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/ws")
        for _ in 0..<256 {
            let text = randomPrintable(&rng, maxLen: 120)
            guard let value = parseLSPJSON(text) else { continue }
            let once = mapping.mapClientToRemoteJson(value)
            let twice = mapping.mapClientToRemoteJson(once)
            XCTAssertEqual(once, twice)
            let onceIn = mapping.mapRemoteToClientJson(value)
            let twiceIn = mapping.mapRemoteToClientJson(onceIn)
            XCTAssertEqual(onceIn, twiceIn)
        }
    }

    // core/crates/lsp/src/remote.rs::prop_tests::encoder_matches_lossy_for_any_split
    func testEncoderMatchesLossyForAnySplit() {
        var rng = SplitMix64(seed: 0x7005)
        for _ in 0..<256 {
            let bytes = randomBytes(&rng, maxLen: 255)
            let splitCount = rng.nextInt(upperBound: 9)
            var points: [Int] = []
            for _ in 0..<splitCount {
                let raw = rng.nextInt(upperBound: 256)
                points.append(min(raw, bytes.count))
            }
            points.sort()
            let uniquePoints = Array(Set(points)).sorted()
            var encoder = Utf8ChunkEncoder()
            var out = ""
            var last = 0
            for point in uniquePoints {
                if point >= last {
                    out += encoder.push(Array(bytes[last..<point]))
                    last = point
                }
            }
            out += encoder.push(Array(bytes[last...]))
            out += encoder.finish()
            XCTAssertEqual(out, String(decoding: bytes, as: UTF8.self))
            XCTAssertEqual(encoder.bufferedLen, 0)
        }
    }

    // core/crates/lsp/src/remote.rs::encoder_holds_split_multibyte_characters
    func testEncoderHoldsSplitMultibyteCharacters() {
        var encoder = Utf8ChunkEncoder()
        let text = "aé✓b"
        var out = ""
        for byte in Array(text.utf8) {
            out += encoder.push([byte])
        }
        out += encoder.finish()
        XCTAssertEqual(out, text)
    }

    // core/crates/lsp/src/remote.rs::encoder_replaces_invalid_sequences_like_lossy
    func testEncoderReplacesInvalidSequencesLikeLossy() {
        let inputs: [[UInt8]] = [
            [0xFF],
            [0x80, 0x80],
            Array("a".utf8) + [0xFF] + Array("b".utf8),
            [0xC3, 0x28],
            [0xF0, 0x9F, 0x98],
            [0xED, 0xA0, 0x80] + Array("ok".utf8),
        ]
        let expected: [String] = [
            "\u{FFFD}",
            "\u{FFFD}\u{FFFD}",
            "a\u{FFFD}b",
            "\u{FFFD}(",
            "\u{FFFD}",
            "\u{FFFD}\u{FFFD}\u{FFFD}ok",
        ]
        for (index, input) in inputs.enumerated() {
            var encoder = Utf8ChunkEncoder()
            var out = encoder.push(input)
            out += encoder.finish()
            XCTAssertEqual(out, expected[index], "input: \(input)")
        }
    }

    // core/crates/lsp/src/remote.rs::connect_surfaces_daemon_spawn_rejection
    func testConnectSurfacesDaemonSpawnRejection() async throws {
        let (channel, _) = fakeChannel(mode: .rejectSpawn)
        do {
            _ = try await RemoteLspTransport.connect(
                channel: channel,
                sessionID: 9,
                options: RemoteLspOptions(program: "/nonexistent/lsp")
            )
            XCTFail("connect unexpectedly succeeded")
        } catch let error as RemoteTransportError {
            if case .remote(let code, _) = error {
                XCTAssertEqual(code, .io)
            } else {
                XCTFail("expected Remote error, got \(error)")
            }
        }
    }

    // core/crates/lsp/src/remote.rs::remote_transport_drives_lsp_client_with_uri_mapping
    func testRemoteTransportDrivesLspClientWithURIMapping() async throws {
        let (channel, log) = fakeChannel(mode: .lsp)
        let mapping = UriMapping(clientRoot: "file:///client/ws", remoteRoot: "/remote/ws")
        let transport = try await RemoteLspTransport.connect(
            channel: channel,
            sessionID: 42,
            options: RemoteLspOptions(program: "fake-lsp")
                .args(["--stdio"])
                .cwd("/remote/ws")
                .uriMapping(mapping)
        )
        await waitForLog(log, "spawn fake-lsp")
        XCTAssertTrue(
            log.with { lines in lines.contains { $0.contains("cwd=Some(\"/remote/ws\")") } })
        let handler = RecordingHandler()
        let client = LspClient(reader: transport, writer: transport, handler: handler)
        let result = try await client.initialize(
            params: initializeParams(
                workspaceFolders: [WorkspaceFolder(uri: "file:///client/ws", name: "ws")],
                capabilities: defaultClientCapabilities()
            ),
            timeout: .seconds(5)
        )
        XCTAssertEqual(result.serverInfo?.name, "fake-lsp")
        await waitForLog(log, "file:///remote/ws")

        let clientUri = "file:///client/ws/src/main.rs"
        try await client.didOpen(
            uri: clientUri, languageId: "rust", version: 1, text: "fn main() {}\n")
        await waitForLog(log, "file:///remote/ws/src/main.rs")
        let gotDiagnostics = await waitUntil {
            handler.notifications.contains { $0.method == "textDocument/publishDiagnostics" }
        }
        XCTAssertTrue(gotDiagnostics, "no diagnostics notification")
        if let diagnostic = handler.notifications.first(where: {
            $0.method == "textDocument/publishDiagnostics"
        }) {
            XCTAssertEqual(diagnostic.params["uri"].asString, clientUri)
            XCTAssertEqual(diagnostic.params["diagnostics"][0]["message"].asString, "remote diag")
        }

        let hover = try await client.request(
            method: "textDocument/hover",
            params: lspObject([
                ("textDocument", lspObject([("uri", .string(clientUri))])),
                ("position", lspObject([("line", .int(0)), ("character", .int(0))])),
            ]),
            timeout: .seconds(5)
        )
        XCTAssertEqual(hover["uri"].asString, clientUri)
        XCTAssertEqual(hover["openUri"].asString, clientUri)
        XCTAssertEqual(hover["rootUri"].asString, "file:///client/ws")

        _ = try await client.shutdown(timeout: .seconds(5))
        await client.close()
        await waitForLog(log, "lsp-close")
    }

    // core/crates/lsp/src/remote.rs::split_frame_and_split_character_survive_the_pipe
    func testSplitFrameAndSplitCharacterSurviveThePipe() async throws {
        let (channel, _) = fakeChannel(mode: .echo)
        let transport = try await RemoteLspTransport.connect(
            channel: channel,
            sessionID: 5,
            options: RemoteLspOptions(program: "echo")
        )
        let frame1 = encodeMessage("{\"text\":\"café\"}")
        let eBytes = Array("é".utf8)
        var splitAt = frame1.count
        if frame1.count >= eBytes.count {
            for index in 0...(frame1.count - eBytes.count) {
                if Array(frame1[index..<(index + eBytes.count)]) == eBytes {
                    splitAt = index + 1
                    break
                }
            }
        }
        let frame2 = encodeMessage("{\"n\":2}")
        try await transport.writeChunk(Array(frame1[..<splitAt]))
        try await transport.writeChunk(Array(frame1[splitAt...]) + frame2)
        try await transport.flushChunk()

        let expected = frame1 + frame2
        var got: [UInt8] = []
        while got.count < expected.count {
            guard let chunk = try await transport.readChunk() else { break }
            got.append(contentsOf: chunk)
        }
        XCTAssertEqual(got, expected)
    }

    // core/crates/lsp/src/remote.rs::transport_without_mapping_is_byte_transparent
    func testTransportWithoutMappingIsByteTransparent() async throws {
        let (channel, log) = fakeChannel(mode: .lsp)
        let transport = try await RemoteLspTransport.connect(
            channel: channel,
            sessionID: 11,
            options: RemoteLspOptions(program: "fake-lsp")
        )
        let handler = RecordingHandler()
        let client = LspClient(reader: transport, writer: transport, handler: handler)
        _ = try await client.initialize(
            params: initializeParams(
                workspaceFolders: [WorkspaceFolder(uri: "file:///remote/ws", name: "ws")],
                capabilities: defaultClientCapabilities()
            ),
            timeout: .seconds(5)
        )
        try await client.didOpen(
            uri: "file:///remote/ws/a.rs", languageId: "rust", version: 1, text: "x")
        await waitForLog(log, "\"file:///remote/ws/a.rs\"")
        _ = try await client.shutdown(timeout: .seconds(5))
        await client.close()
    }
}
