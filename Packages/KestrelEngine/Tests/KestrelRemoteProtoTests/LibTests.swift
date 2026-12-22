// Port of core/crates/remote-proto/src/lib.rs tests (frame codec and
// additive-evolution rules), plus Swift-specific streaming/escaping coverage.
import XCTest
@testable import KestrelRemoteProto

final class LibTests: XCTestCase {
    private func output(_ data: String) -> Response {
        .output(id: 1, stream: .stdout, data: data)
    }

    // Port of lib.rs::tests::frame_roundtrip
    func testFrameRoundtrip() throws {
        let req = Request.exec(
            id: 7,
            program: "cargo",
            args: ["build"],
            cwd: nil,
            env: [],
            stdin: nil,
            timeoutMs: nil
        )
        let bytes = encode(req)
        let partial: (Request, Int)? = try decode(bytes[0..<3])
        XCTAssertNil(partial)
        let decoded: (Request, Int)? = try decode(bytes)
        let (back, used) = try XCTUnwrap(decoded)
        XCTAssertEqual(back, req)
        XCTAssertEqual(used, bytes.count)
    }

    // Port of lib.rs::tests::concatenated_frames_decode_sequentially
    func testConcatenatedFramesDecodeSequentially() throws {
        let a = encode(Response.ack(id: 1))
        let b = encode(Response.exit(id: 2, code: 3))
        let aLength = a.count
        var buffer = a
        buffer.append(contentsOf: b)
        let firstDecoded: (Response, Int)? = try decode(buffer)
        let (first, used) = try XCTUnwrap(firstDecoded)
        XCTAssertEqual(first, .ack(id: 1))
        XCTAssertEqual(used, aLength)
        let rest = buffer.dropFirst(used)
        let secondDecoded: (Response, Int)? = try decode(rest)
        let (second, used2) = try XCTUnwrap(secondDecoded)
        XCTAssertEqual(second, .exit(id: 2, code: 3))
        XCTAssertEqual(used + used2, buffer.count)
    }

    // Port of lib.rs::tests::oversized_and_garbage_frames_error
    func testOversizedAndGarbageFramesError() {
        let hugeLength = UInt32(maxFrame + 1)
        let huge: [UInt8] = [
            UInt8((hugeLength >> 24) & 0xFF),
            UInt8((hugeLength >> 16) & 0xFF),
            UInt8((hugeLength >> 8) & 0xFF),
            UInt8(hugeLength & 0xFF),
        ]
        XCTAssertThrowsError(try decode(huge) as (Request, Int)?) { error in
            XCTAssertEqual(error as? DecodeError, .tooLarge(Int(hugeLength)))
        }
        let garbage: [UInt8] = [0, 0, 0, 5] + Array("hello".utf8)
        XCTAssertThrowsError(try decode(garbage) as (Request, Int)?) { error in
            guard case .json = error as? DecodeError else {
                return XCTFail("expected DecodeError.json, got \(error)")
            }
        }
    }

    // Port of lib.rs::tests::hello_auth_token_is_additive
    func testHelloAuthTokenIsAdditive() throws {
        let legacy = #"{"type":"hello","id":1,"protocol":1,"version":"0.1.0","capabilities":{"exec":true,"pty":false,"lsp":false,"fs_read":false,"fs_write":false,"fs_watch":false,"search":false,"fs_mutate":false}}"#
        let req: Request = try decodeJSON(legacy)
        guard case .hello(_, _, _, _, let authToken) = req else {
            return XCTFail("expected Hello, got \(req)")
        }
        XCTAssertNil(authToken)

        let frame = encode(req)
        let json = String(decoding: frame.dropFirst(4), as: UTF8.self)
        XCTAssertFalse(json.contains("auth_token"), "tokenless hello grew a field: \(json)")

        let withToken = Request.hello(
            id: 1,
            protocol: 1,
            version: "0.1.0",
            capabilities: Capabilities(exec: true),
            authToken: "test-token-0123456789"
        )
        let tokenFrame = encode(withToken)
        let tokenJSON = String(decoding: tokenFrame.dropFirst(4), as: UTF8.self)
        XCTAssertTrue(tokenJSON.contains(#""auth_token":"test-token-0123456789""#), tokenJSON)
        let decoded: (Request, Int)? = try decode(tokenFrame)
        XCTAssertEqual(try XCTUnwrap(decoded).0, withToken)
    }

    // Port of lib.rs::tests::missing_optional_fields_decode_with_defaults
    func testMissingOptionalFieldsDecodeWithDefaults() throws {
        let exec = #"{"type":"exec","id":1,"program":"ls","args":[],"cwd":null}"#
        let req: Request = try decodeJSON(exec)
        XCTAssertEqual(req.id, 1)
        guard case .exec(_, _, _, _, let env, let stdin, let timeoutMs) = req else {
            return XCTFail("expected Exec, got \(req)")
        }
        XCTAssertEqual(env, [])
        XCTAssertNil(stdin)
        XCTAssertNil(timeoutMs)

        let err = #"{"type":"error","id":2,"message":"boom"}"#
        let resp: Response = try decodeJSON(err)
        XCTAssertEqual(resp, .error(id: 2, code: .internal, message: "boom"))
    }

    // Port of lib.rs::tests::oversized_payload_fails_at_the_sender_not_the_receiver
    // The Rust test also asserts the infallible wrapper panics; Swift's
    // `encode` uses preconditionFailure for that, which XCTest cannot catch
    // in-process, so the sender-side error path is asserted through tryEncode.
    func testOversizedPayloadFailsAtTheSenderNotTheReceiver() {
        let message = output(String(repeating: "a", count: maxFrame + 1024 * 1024))
        XCTAssertThrowsError(try tryEncode(message)) { error in
            guard case .tooLarge(let reported) = error as? EncodeError else {
                return XCTFail("expected TooLarge, got \(error)")
            }
            XCTAssertGreaterThan(reported, maxFrame)
        }
    }

    // Port of lib.rs::tests::exactly_max_frame_encodes_and_roundtrips
    func testExactlyMaxFrameEncodesAndRoundtrips() throws {
        let empty = encode(output(""))
        let overhead = empty.count - 4
        let atLimit = output(String(repeating: "a", count: maxFrame - overhead))
        let frame = try tryEncode(atLimit)
        XCTAssertEqual(frame.count - 4, maxFrame)
        let decoded: (Response, Int)? = try decode(frame)
        let (back, used) = try XCTUnwrap(decoded)
        XCTAssertEqual(back, atLimit)
        XCTAssertEqual(used, frame.count)

        let over = output(String(repeating: "a", count: maxFrame - overhead + 1))
        XCTAssertThrowsError(try tryEncode(over)) { error in
            XCTAssertEqual(error as? EncodeError, .tooLarge(maxFrame + 1))
        }
    }

    // Swift additional coverage: string escaping and UTF-8 round-trip.
    func testStringEscapingAndUnicodeRoundTrip() throws {
        let tricky = "quote\" slash/ back\\ nl\n cr\r tab\t ctl\u{01} nul\u{00} héllo 😀 \u{2028}"
        let req = Request.ptyInput(id: 9, data: tricky)
        let frame = encode(req)
        let decoded: (Request, Int)? = try decode(frame)
        XCTAssertEqual(try XCTUnwrap(decoded).0, req)
        let json = String(decoding: frame.dropFirst(4), as: UTF8.self)
        XCTAssertTrue(json.contains(#"\n"#))
        XCTAssertTrue(json.contains(#"\r"#))
        XCTAssertTrue(json.contains(#"\t"#))
        XCTAssertTrue(json.contains(#"\u0001"#))
        XCTAssertTrue(json.contains(#"\u0000"#))
        XCTAssertTrue(json.contains("héllo 😀"), "non-ASCII must stay raw UTF-8: \(json)")
        // Unicode escape decoding (including surrogate pairs) matches serde_json.
        let escaped: Request = try decodeJSON(
            #"{"type":"pty_input","id":1,"data":"\u00e9\ud83d\ude00"}"#)
        XCTAssertEqual(escaped, .ptyInput(id: 1, data: "é😀"))
    }

    // Swift additional coverage: incremental chunked frame decoding.
    func testFrameDecoderHandlesArbitraryChunkBoundaries() throws {
        let first = encode(Response.output(id: 1, stream: .stdout, data: "hi\n"))
        let second = encode(Response.exit(id: 1, code: 0))
        let combined = first + second
        var decoder = FrameDecoder<Response>()
        var seen: [Response] = []
        for byte in combined {
            decoder.append([byte])
            while let message = try decoder.nextFrame() {
                seen.append(message)
            }
        }
        XCTAssertEqual(seen, [
            .output(id: 1, stream: .stdout, data: "hi\n"),
            .exit(id: 1, code: 0),
        ])
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    // Swift additional coverage: serde field/variant rules.
    func testSerdeCompatibilityRules() throws {
        // Unknown fields are ignored at every object level.
        let withUnknown: Request = try decodeJSON(
            #"{"type":"fs_stat","id":3,"path":"/w/a","future":{"nested":[1,2]},"extra":null}"#)
        XCTAssertEqual(withUnknown, .fsStat(id: 3, path: "/w/a"))

        // Unknown enum variants error for message types and payload enums.
        XCTAssertThrowsError(try decodeJSON("{\"type\":\"ping\",\"id\":1}") as Request)
        XCTAssertThrowsError(try decodeJSON("{\"type\":\"fs_stat\",\"id\":1,\"path\":\"x\"}") as Response)
        XCTAssertThrowsError(
            try decodeJSON(#"{"type":"output","id":1,"stream":"stdio","data":""}"#) as Response)
        XCTAssertThrowsError(
            try decodeJSON(#"{"type":"error","id":1,"code":"teapot","message":"x"}"#) as Response)
        XCTAssertThrowsError(
            try decodeJSON(#"{"type":"fs_stat_result","id":1,"stat":{"path":"x","kind":"fifo"}}"#)
                as Response)

        // Duplicate known fields error; missing required fields error.
        XCTAssertThrowsError(
            try decodeJSON(#"{"type":"cancel","id":1,"id":2,"target":3}"#) as Request)
        let fsList: Request = try decodeJSON(#"{"type":"fs_list","id":1,"path":"x"}"#)
        XCTAssertEqual(fsList, .fsList(id: 1, path: "x", includeHidden: false))
        XCTAssertThrowsError(try decodeJSON(#"{"type":"fs_list","id":1}"#) as Request)

        // Nullable option fields accept null and encode back as null when not skipped.
        let search: Request = try decodeJSON(
            #"{"type":"search","id":1,"root":"r","pattern":"p","glob":null,"max_results":null}"#)
        XCTAssertEqual(
            search,
            .search(
                id: 1, root: "r", pattern: "p", regex: false, caseSensitive: false,
                glob: nil, maxResults: nil))
        XCTAssertTrue(encodeJSON(search).contains(#""glob":null,"max_results":null"#))

        // Non-optional struct fields reject null and malformed JSON never traps.
        XCTAssertThrowsError(
            try decodeJSON(#"{"type":"hello","id":1,"protocol":1,"version":"v","capabilities":null}"#)
                as Request)
        XCTAssertThrowsError(try decodeJSON("{\"type\":\"exec\",\"id\":1,\"program\":\"x\",\"args\":[}") as Request)
        XCTAssertThrowsError(try decodeJSON("{\"type\":\"pty_input\",\"id\":1,\"data\":\"\\ud800\"}") as Request)
        XCTAssertThrowsError(try decodeJSON(Array("{\"type\":\"ack\",\"id\":1}".utf8) + [0xFF]) as Response)
        XCTAssertThrowsError(try decodeJSON("{\"type\":\"ack\",\"id\":1} trailing") as Response)
    }
}
