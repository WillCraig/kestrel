import KestrelTestSupport
// Ported from core/crates/lsp/src/transport.rs
import XCTest

@testable import KestrelLsp

final class TransportTests: XCTestCase {
    // core/crates/lsp/src/transport.rs::frame_roundtrip_and_partial
    func testFrameRoundtripAndPartial() throws {
        let body = request(id: 1, method: "initialize", params: lspObject([]))
        let framed = encodeMessage(body)
        XCTAssertNil(try decodeMessage(Array(framed.dropLast())))
        let decoded = try decodeMessage(framed)
        XCTAssertEqual(decoded?.body, body)
        XCTAssertEqual(decoded?.consumed, framed.count)
        XCTAssertThrowsError(try decodeMessage(Array("Foo: 1\r\n\r\n{}".utf8))) { error in
            XCTAssertEqual(error as? FrameError, .missingContentLength)
        }
    }

    // core/crates/lsp/src/transport.rs::decoder_handles_split_and_coalesced_frames
    func testDecoderHandlesSplitAndCoalescedFrames() throws {
        var framed = encodeMessage("{\"a\":1}")
        framed.append(contentsOf: encodeMessage("{\"b\":2}"))
        var decoder = FrameDecoder()
        var out: [[UInt8]] = []
        var i = 0
        while i < framed.count {
            let end = min(i + 3, framed.count)
            out.append(contentsOf: try decoder.feed(Array(framed[i..<end])))
            i = end
        }
        XCTAssertEqual(out, [Array("{\"a\":1}".utf8), Array("{\"b\":2}".utf8)])
        XCTAssertNoThrow(try decoder.finish())
    }

    // core/crates/lsp/src/transport.rs::decoder_rejects_bad_headers
    func testDecoderRejectsBadHeaders() {
        let cases: [(String, FrameError)] = [
            ("Content-Length: x\r\n\r\n{}", .invalidContentLength),
            ("Content-Length: -1\r\n\r\n{}", .invalidContentLength),
            ("Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}", .duplicateContentLength),
            ("NoColonHere\r\n\r\n{}", .invalidHeader),
        ]
        for (raw, want) in cases {
            var decoder = FrameDecoder()
            XCTAssertThrowsError(try decoder.feed(Array(raw.utf8))) { error in
                XCTAssertEqual(error as? FrameError, want, "input: \(raw)")
            }
        }
    }

    // core/crates/lsp/src/transport.rs::duplicate_content_length_is_rejected_whatever_the_values
    func testDuplicateContentLengthIsRejectedWhateverTheValues() throws {
        let cases = [
            "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}",
            "Content-Length: 2\r\nContent-Length: 100\r\n\r\n{}",
            "Content-Length: 100\r\nContent-Length: 2\r\n\r\n{}",
            "content-length: 2\r\nContent-Length: 2\r\n\r\n{}",
            "Content-Length: 2\r\nCONTENT-LENGTH: 3\r\n\r\n{}",
        ]
        for raw in cases {
            XCTAssertThrowsError(try decodeMessage(Array(raw.utf8))) { error in
                XCTAssertEqual(error as? FrameError, .duplicateContentLength, "input: \(raw)")
            }
            var decoder = FrameDecoder()
            XCTAssertThrowsError(try decoder.feed(Array(raw.utf8))) { error in
                XCTAssertEqual(error as? FrameError, .duplicateContentLength, "input: \(raw)")
            }
        }
        let raw = Array("Content-Length: 2\r\n\r\n{}".utf8)
        let decoded = try decodeMessage(raw)
        XCTAssertEqual(decoded?.body, "{}")
        XCTAssertEqual(decoded?.consumed, raw.count)
    }

    // core/crates/lsp/src/transport.rs::decoder_rejects_oversized_and_overflowing_lengths
    func testDecoderRejectsOversizedAndOverflowingLengths() {
        let huge = Array("Content-Length: 18446744073709551615\r\n\r\n".utf8)
        var decoder = FrameDecoder()
        XCTAssertThrowsError(try decoder.feed(huge)) { error in
            XCTAssertEqual(error as? FrameError, .bodyTooLarge(UInt64.max))
        }
        let justOver = Array("Content-Length: \(MAX_BODY_BYTES + 1)\r\n\r\n".utf8)
        var decoder2 = FrameDecoder()
        XCTAssertThrowsError(try decoder2.feed(justOver)) { error in
            XCTAssertEqual(error as? FrameError, .bodyTooLarge(UInt64(MAX_BODY_BYTES + 1)))
        }
    }

    // core/crates/lsp/src/transport.rs::decoder_rejects_unterminated_huge_header
    func testDecoderRejectsUnterminatedHugeHeader() {
        var decoder = FrameDecoder()
        let junk = [UInt8](repeating: UInt8(ascii: "x"), count: MAX_HEADER_BYTES + 1)
        XCTAssertThrowsError(try decoder.feed(junk)) { error in
            XCTAssertEqual(error as? FrameError, .headerTooLarge)
        }
    }

    // core/crates/lsp/src/transport.rs::decoder_accepts_case_whitespace_and_extra_headers
    func testDecoderAcceptsCaseWhitespaceAndExtraHeaders() throws {
        let raw = Array(
            "content-type: application/vscode-jsonrpc; charset=utf-8\r\nContent-Length:   7  \r\n\r\n{\"a\":1}"
                .utf8
        )
        var decoder = FrameDecoder()
        XCTAssertEqual(try decoder.feed(raw), [Array("{\"a\":1}".utf8)])
    }

    // core/crates/lsp/src/transport.rs::finish_reports_truncation
    func testFinishReportsTruncation() throws {
        var decoder = FrameDecoder()
        _ = try decoder.feed(Array("Content-Length: 5\r\n\r\nab".utf8))
        XCTAssertThrowsError(try decoder.finish()) { error in
            XCTAssertEqual(error as? FrameError, .truncated)
        }
    }

    // core/crates/lsp/src/transport.rs::transport_roundtrip_and_clean_eof
    func testTransportRoundtripAndCleanEof() async throws {
        let (a, b) = InMemoryEndpoint.makePair()
        let client = LspTransport(reader: a, writer: a)
        let server = LspTransport(reader: b, writer: b)
        try await client.send(
            lspObject([
                ("jsonrpc", .string("2.0")),
                ("id", .uint(1)),
                ("method", .string("ping")),
            ]))
        let got = try await server.recv()
        XCTAssertEqual(got?["method"], .string("ping"))
        try await server.send(
            lspObject([
                ("jsonrpc", .string("2.0")),
                ("id", .uint(1)),
                ("result", .null),
            ]))
        let reply = try await client.recv()
        XCTAssertEqual(reply?["result"], .null)
        b.close()
        let eof = try await client.recv()
        XCTAssertNil(eof)
    }

    // core/crates/lsp/src/transport.rs::transport_reports_mid_frame_eof
    func testTransportReportsMidFrameEof() async throws {
        let (readerEndpoint, writerEndpoint) = InMemoryEndpoint.makePair()
        try await writerEndpoint.writeChunk(Array("Content-Length: 10\r\n\r\nab".utf8))
        writerEndpoint.close()
        let reader = MessageReader(inner: readerEndpoint)
        do {
            _ = try await reader.recv()
            XCTFail("expected UnexpectedEof")
        } catch let error as TransportError {
            XCTAssertEqual(error, .unexpectedEof)
        }
    }

    // core/crates/lsp/src/transport.rs::fuzz_checks::arbitrary_bytes_never_panic
    func testArbitraryBytesNeverPanic() {
        var rng = SplitMix64(seed: 0x1111)
        for _ in 0..<256 {
            let data = randomBytes(&rng, maxLen: 255)
            _ = try? decodeMessage(data)
            var decoder = FrameDecoder()
            var i = 0
            while i < data.count {
                let end = min(i + 7, data.count)
                do {
                    _ = try decoder.feed(Array(data[i..<end]))
                } catch {
                    break
                }
                i = end
            }
            _ = try? decoder.finish()
        }
    }

    // core/crates/lsp/src/transport.rs::fuzz_checks::encoded_bodies_survive_arbitrary_chunking
    func testEncodedBodiesSurviveArbitraryChunking() throws {
        var rng = SplitMix64(seed: 0x2222)
        for _ in 0..<256 {
            let bodyCount = rng.nextInt(upperBound: 7)
            var bodies: [String] = []
            for _ in 0..<bodyCount {
                bodies.append(randomPrintable(&rng, maxLen: 120))
            }
            var framed: [UInt8] = []
            for body in bodies {
                framed.append(contentsOf: encodeMessage(body))
            }
            var points: [Int] = []
            let splitCount = rng.nextInt(upperBound: 13)
            for _ in 0..<splitCount {
                let split = rng.nextInt(upperBound: 64)
                points.append(framed.isEmpty ? 0 : split % (framed.count + 1))
            }
            points.sort()
            var decoder = FrameDecoder()
            var out: [[UInt8]] = []
            var last = 0
            for point in points where point >= last {
                out.append(contentsOf: try decoder.feed(Array(framed[last..<point])))
                last = point
            }
            out.append(contentsOf: try decoder.feed(Array(framed[last...])))
            XCTAssertEqual(out, bodies.map { Array($0.utf8) })
        }
    }
}
