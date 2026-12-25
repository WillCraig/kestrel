// Port of core/crates/remote-proto/tests/behaviour.rs: streaming/termination,
// cancellation and negotiation contracts over full message sequences.
import XCTest
@testable import KestrelRemoteProto

final class BehaviourTests: XCTestCase {
    private func assertStreamTerminatesOnce(
        _ messages: [Response], id: UInt64,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertFalse(messages.isEmpty, file: file, line: line)
        for (index, message) in messages.enumerated() {
            XCTAssertEqual(
                message.id, id, "message \(index) must carry the operation id",
                file: file, line: line)
            if index + 1 < messages.count {
                XCTAssertFalse(
                    message.isTerminal, "message \(index) terminated the stream early",
                    file: file, line: line)
            } else {
                XCTAssertTrue(
                    message.isTerminal, "stream must end with a terminal message",
                    file: file, line: line)
            }
        }
    }

    // Port of behaviour.rs::exec_stream_ends_with_exit
    func testExecStreamEndsWithExit() {
        let stream: [Response] = [
            .output(id: 7, stream: .stdout, data: "Compiling app\n"),
            .output(id: 7, stream: .stderr, data: "warning: unused\n"),
            .exit(id: 7, code: 0),
        ]
        assertStreamTerminatesOnce(stream, id: 7)
    }

    // Port of behaviour.rs::search_stream_ends_with_error
    func testSearchStreamEndsWithError() {
        let stream: [Response] = [
            .searchResult(
                id: 41,
                hit: SearchHit(
                    path: "/w/a.rs", line: 1, column: nil, text: "fn main() {}")),
            .error(id: 41, code: .io, message: "permission denied"),
        ]
        assertStreamTerminatesOnce(stream, id: 41)
    }

    // Port of behaviour.rs::pty_lifecycle_open_output_close_exit
    func testPtyLifecycleOpenOutputCloseExit() {
        let stream: [Response] = [
            .ptyOpened(id: 11),
            .ptyOutput(id: 11, data: "hello\r\n"),
            .exit(id: 11, code: 0),
        ]
        assertStreamTerminatesOnce(stream, id: 11)
        XCTAssertEqual(Request.ptyInput(id: 11, data: "x").id, 11)
        XCTAssertEqual(Request.ptyClose(id: 11).id, 11)
    }

    // Port of behaviour.rs::cancel_acknowledges_own_id_and_target_ends_cancelled
    func testCancelAcknowledgesOwnIdAndTargetEndsCancelled() {
        let cancel = Request.cancel(id: 9, target: 7)
        XCTAssertEqual(cancel.id, 9, "Ack correlates to Cancel's own id")
        let replies: [Response] = [
            .ack(id: 9),
            .error(id: 7, code: .cancelled, message: "cancelled by client"),
        ]
        XCTAssertEqual(replies[0].id, cancel.id)
        XCTAssertTrue(replies.allSatisfy { $0.isTerminal })
    }

    // Port of behaviour.rs::negotiation_accepts_current_major_only
    func testNegotiationAcceptsCurrentMajorOnly() {
        XCTAssertEqual(negotiateProtocol(1), .success(1))
        XCTAssertEqual(negotiateProtocol(2), .success(2))
        XCTAssertEqual(protocolVersion, 2)
        for bad: UInt32 in [0, 3, 99] {
            XCTAssertEqual(
                negotiateProtocol(bad),
                .failure(
                    .unsupportedProtocol(
                        clientProtocol: bad, minSupported: 1, maxSupported: 2)))
        }
        XCTAssertEqual(
            NegotiationError.unsupportedProtocol(
                clientProtocol: 3, minSupported: 1, maxSupported: 2
            ).errorCode,
            .unsupportedProtocol)
    }

    // Port of behaviour.rs::v1_capabilities_json_without_fs_mutate_decodes_as_false
    func testV1CapabilitiesJsonWithoutFsMutateDecodesAsFalse() throws {
        let v1: Capabilities = try decodeJSON(
            #"{"exec":true,"pty":false,"lsp":false,"fs_read":true,"fs_write":false,"fs_watch":false,"search":true}"#
        )
        XCTAssertTrue(v1.exec && v1.fsRead && v1.search)
        XCTAssertFalse(v1.fsMutate)
        XCTAssertFalse(Capability.fsMutate.enabled(in: v1))
        let v2 = Capabilities.all()
        XCTAssertTrue(Capability.fsMutate.enabled(in: v2))
        let wire = encodeJSON(v2)
        XCTAssertTrue(wire.contains(#""fs_mutate":true"#), wire)
        let back: Capabilities = try decodeJSON(wire)
        XCTAssertEqual(back, v2)
    }

    // Issue #194: the DAP capability is additive over older handshakes.
    func testV1CapabilitiesJsonWithoutDapDecodesAsFalse() throws {
        let legacy: Capabilities = try decodeJSON(
            #"{"exec":true,"pty":false,"lsp":false,"fs_read":true,"fs_write":false,"fs_watch":false,"search":true,"fs_mutate":false}"#
        )
        XCTAssertFalse(legacy.dap)
        XCTAssertFalse(Capability.dap.enabled(in: legacy))
        XCTAssertTrue(Capability.all.contains(.dap))
        let all = Capabilities.all()
        XCTAssertTrue(Capability.dap.enabled(in: all))
        XCTAssertTrue(encodeJSON(all).contains(#""dap":true"#))
        let back: Capabilities = try decodeJSON(encodeJSON(all))
        XCTAssertEqual(back, all)
    }

    // Issue #194: DAP requests carry their capability, ids and tags.
    func testDapRequestsRoundTripAndGateOnCapability() throws {
        let spawn = Request.dapSpawn(
            id: 70, program: "lldb-dap", args: ["--stdio"], cwd: "/w/app",
            env: [EnvEntry(key: "LLDB_LOG", value: "1")])
        let data = Request.dapData(id: 70, data: "Content-Length: 2\r\n\r\n{}")
        let close = Request.dapClose(id: 70)
        for req in [spawn, data, close] {
            XCTAssertEqual(req.requiredCapability, .dap)
            XCTAssertEqual(req.minimumProtocol, 1)
            guard case .object(let members) = req.toWireJSON(),
                  let type = members.first, type.key == "type",
                  case .string(let tag) = type.value else {
                return XCTFail("missing type tag for \(req)")
            }
            switch req {
            case .dapSpawn: XCTAssertEqual(tag, "dap_spawn")
            case .dapData: XCTAssertEqual(tag, "dap_data")
            case .dapClose: XCTAssertEqual(tag, "dap_close")
            default: XCTFail("unexpected")
            }
            let frame = encode(req)
            let decoded: (Request, Int)? = try decode(frame)
            XCTAssertEqual(try XCTUnwrap(decoded).0, req)
        }
        let stream: [Response] = [
            .dapSpawned(id: 70),
            .dapData(id: 70, data: "chunk1"),
            .dapData(id: 70, data: "chunk2"),
            .exit(id: 70, code: 0),
        ]
        assertStreamTerminatesOnce(stream, id: 70)
        for response in stream {
            let frame = encode(response)
            let decoded: (Response, Int)? = try decode(frame)
            XCTAssertEqual(try XCTUnwrap(decoded).0, response)
        }
        XCTAssertEqual(Response.dapSpawned(id: 1).isTerminal, false)
        XCTAssertEqual(Response.dapData(id: 1, data: "x").isTerminal, false)
    }

    // Port of behaviour.rs::v2_fs_mutations_are_gated_by_protocol_and_capability
    func testV2FsMutationsAreGatedByProtocolAndCapability() throws {
        let v2Cases: [Request] = [
            .fsCopy(id: 51, path: "/w/Day14.java", to: "/w/Day15.java", overwrite: false),
            .fsRename(id: 52, path: "/w/a", to: "/w/b", overwrite: true),
            .fsCreateDir(id: 53, path: "/w/inputs", all: true),
            .fsRemove(id: 54, path: "/w/a"),
        ]
        for req in v2Cases {
            XCTAssertEqual(req.minimumProtocol, 2, "\(req)")
            XCTAssertEqual(req.requiredCapability, .fsMutate, "\(req)")
            let wantTag: String
            switch req {
            case .fsCopy: wantTag = "fs_copy"
            case .fsRename: wantTag = "fs_rename"
            case .fsCreateDir: wantTag = "fs_create_dir"
            case .fsRemove: wantTag = "fs_remove"
            default:
                XCTFail("expected a v2 mutation, got \(req)")
                continue
            }
            guard case .object(let members) = req.toWireJSON(),
                  let typeMember = members.first,
                  typeMember.key == "type",
                  case .string(let tag) = typeMember.value else {
                XCTFail("missing type tag for \(req)")
                continue
            }
            XCTAssertEqual(tag, wantTag, "\(req)")
            let frame = encode(req)
            let decoded: (Request, Int)? = try decode(frame)
            XCTAssertEqual(try XCTUnwrap(decoded).0, req)
        }
        XCTAssertEqual(
            Request.fsWrite(id: 55, path: "/w/a", data: "x", atomic: false).minimumProtocol, 1)
        XCTAssertEqual(
            Request.hello(
                id: 56, protocol: 1, version: "v1-client", capabilities: Capabilities(),
                authToken: nil
            ).minimumProtocol,
            1)
        XCTAssertEqual(ErrorCode.alreadyExists.asString, "already_exists")
        XCTAssertEqual(ErrorCode.permissionDenied.asString, "permission_denied")
    }

    // Port of behaviour.rs::capability_intersection_gates_features
    func testCapabilityIntersectionGatesFeatures() {
        let client = Capabilities(exec: true, search: true)
        let server = Capabilities(exec: true, pty: true)
        let negotiated = negotiateCapabilities(client, server)
        XCTAssertTrue(Capability.exec.enabled(in: negotiated))
        XCTAssertFalse(Capability.search.enabled(in: negotiated))
        XCTAssertFalse(Capability.pty.enabled(in: negotiated))

        let cases: [(Request, Capability?)] = [
            (
                .hello(
                    id: 1, protocol: 1, version: "x", capabilities: negotiated,
                    authToken: nil),
                nil
            ),
            (.cancel(id: 2, target: 1), nil),
            (
                .exec(
                    id: 3, program: "ls", args: [], cwd: nil, env: [], stdin: nil,
                    timeoutMs: nil),
                .exec
            ),
            (.fsWrite(id: 4, path: "/w/a", data: "", atomic: false), .fsWrite),
            (
                .search(
                    id: 5, root: "/w", pattern: "x", regex: false, caseSensitive: false,
                    glob: nil, maxResults: nil),
                .search
            ),
            (
                .fsCopy(id: 6, path: "/w/Day14.java", to: "/w/Day15.java", overwrite: false),
                .fsMutate
            ),
        ]
        for (req, want) in cases {
            XCTAssertEqual(req.requiredCapability, want, "\(req)")
        }
    }

    // Port of behaviour.rs::full_session_over_framed_bytes
    func testFullSessionOverFramedBytes() throws {
        let hello = Request.hello(
            id: 1, protocol: 1, version: "0.1.0", capabilities: Capabilities.all(),
            authToken: nil)
        var wire = encode(hello)
        let pong = Response.pong(
            id: 1,
            protocol: try negotiateProtocol(try helloProtocol(wire)).get(),
            version: "0.1.0",
            capabilities: negotiateCapabilities(
                try capsOf(wire), Capabilities.all())
        )
        wire.append(contentsOf: encode(pong))
        wire.append(
            contentsOf: encode(
                Response.output(id: 7, stream: .stdout, data: "ok\n")))
        wire.append(contentsOf: encode(Response.exit(id: 7, code: 0)))

        var rest = wire[...]
        let firstDecoded: (Request, Int)? = try decode(rest)
        let (first, used) = try XCTUnwrap(firstDecoded)
        XCTAssertEqual(first, hello)
        rest = rest.dropFirst(used)
        var seen: [Response] = []
        while !rest.isEmpty {
            let decoded: (Response, Int)? = try decode(rest)
            let (message, consumed) = try XCTUnwrap(decoded)
            seen.append(message)
            rest = rest.dropFirst(consumed)
        }
        XCTAssertEqual(seen[0], pong)
        assertStreamTerminatesOnce(Array(seen.dropFirst()), id: 7)
    }

    private func helloProtocol(_ wire: [UInt8]) throws -> UInt32 {
        let decoded: (Request, Int)? = try decode(wire)
        guard case .hello(_, let `protocol`, _, _, _) = try XCTUnwrap(decoded).0 else {
            XCTFail("expected Hello")
            return 0
        }
        return `protocol`
    }

    private func capsOf(_ wire: [UInt8]) throws -> Capabilities {
        let decoded: (Request, Int)? = try decode(wire)
        guard case .hello(_, _, _, let capabilities, _) = try XCTUnwrap(decoded).0 else {
            XCTFail("expected Hello")
            return Capabilities()
        }
        return capabilities
    }
}
