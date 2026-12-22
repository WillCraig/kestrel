import XCTest
@testable import KestrelTerminal

final class OutputTests: XCTestCase {
    // MARK: - OutputBuffer (core/crates/terminal/src/lib.rs)

    // core/crates/terminal/src/lib.rs::splits_chunks_and_caps_scrollback
    func testSplitsChunksAndCapsScrollback() {
        var b = OutputBuffer(maxLines: 2)
        b.push("a\nb")
        b.push("c\nd\ne")
        XCTAssertEqual(b.lines, ["bc", "d"])
        XCTAssertEqual(b.partial, "e")
    }

    // core/crates/terminal/src/lib.rs::crlf_line_endings_do_not_leave_trailing_cr
    func testCrlfLineEndingsDoNotLeaveTrailingCR() {
        var b = OutputBuffer(maxLines: 10)
        b.push("hello\r\nworld\r\n")
        XCTAssertEqual(b.lines, ["hello", "world"])

        // Chunk boundary between \r and \n.
        var b2 = OutputBuffer(maxLines: 10)
        b2.push("hello\r")
        b2.push("\nworld\r\n")
        XCTAssertEqual(b2.lines, ["hello", "world"])

        // LF-only lines are untouched, only a single trailing \r is stripped,
        // and a mid-line \r survives.
        var b3 = OutputBuffer(maxLines: 10)
        b3.push("plain\n")
        b3.push("a\r\r\n")
        b3.push("a\rb\n")
        XCTAssertEqual(b3.lines, ["plain", "a\r", "a\rb"])

        // An unterminated trailing \r stays in the partial line.
        var b4 = OutputBuffer(maxLines: 10)
        b4.push("wait\r")
        XCTAssertEqual(b4.partial, "wait\r")
        XCTAssertEqual(b4.lines.count, 0)
    }

    // MARK: - LossyUtf8Decoder (core/crates/remote/src/pty.rs)

    // core/crates/remote/src/pty.rs::decoder_passes_valid_text_through
    func testDecoderPassesValidTextThrough() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push(Array("hello ".utf8)), "hello ")
        XCTAssertEqual(decoder.push(Array("wörld ✓".utf8)), "wörld ✓")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/pty.rs::decoder_holds_split_multibyte_characters
    func testDecoderHoldsSplitMultibyteCharacters() {
        let input = "aé✓b"
        var decoder = LossyUtf8Decoder()
        var out = ""
        for byte in input.utf8 {
            out += decoder.push([byte])
        }
        out += decoder.finish()
        XCTAssertEqual(out, input)
    }

    // core/crates/remote/src/pty.rs::decoder_replaces_invalid_sequences_like_from_utf8_lossy
    func testDecoderReplacesInvalidSequencesLikeFromUTF8Lossy() {
        let cases: [[UInt8]] = [
            [0xFF],
            [0x80, 0x80],
            Array("a".utf8) + [0xFF] + Array("b".utf8),
            [0xC3, 0x28],
            [0xE2, 0x82],
            [0xF0, 0x9F, 0x98],
            [0xED, 0xA0, 0x80] + Array("ok".utf8),
        ]
        for input in cases {
            var decoder = LossyUtf8Decoder()
            var out = decoder.push(input)
            out += decoder.finish()
            XCTAssertEqual(out, String(decoding: input, as: UTF8.self))
        }
    }

    // core/crates/remote/src/pty.rs::decoder_matches_one_shot_lossy_for_any_split
    func testDecoderMatchesOneShotLossyForAnySplit() {
        var rng = TestRNG(seed: 0xD3C0_DE01_0000_0001)
        for _ in 0..<256 {
            let bytes = rng.bytes(rng.int(256))
            let splitCount = rng.int(8)
            var points: [Int] = []
            for _ in 0..<splitCount {
                points.append(min(rng.int(256), bytes.count))
            }
            points.sort()
            var unique: [Int] = []
            for p in points where unique.last != p {
                unique.append(p)
            }
            var decoder = LossyUtf8Decoder()
            var out = ""
            var prev = 0
            for point in unique {
                out += decoder.push(Array(bytes[prev..<point]))
                prev = point
            }
            out += decoder.push(Array(bytes[prev..<bytes.count]))
            out += decoder.finish()
            XCTAssertEqual(out, String(decoding: bytes, as: UTF8.self))
        }
    }

    // core/crates/remote/src/pty.rs::decoder_is_identity_on_valid_utf8_fed_byte_by_byte
    func testDecoderIsIdentityOnValidUTF8FedByteByByte() {
        var rng = TestRNG(seed: 0xD3C0_DE02_0000_0001)
        let pool: [Unicode.Scalar] = Array("abcXYZ \n\téö✓あ😀€".unicodeScalars)
        for _ in 0..<256 {
            let length = rng.int(41)
            var text = ""
            for _ in 0..<length {
                text.unicodeScalars.append(pool[rng.int(pool.count)])
            }
            var decoder = LossyUtf8Decoder()
            var out = ""
            for byte in text.utf8 {
                out += decoder.push([byte])
            }
            out += decoder.finish()
            XCTAssertEqual(out, text)
        }
    }

    // MARK: - OutputBatcher (core/crates/remote/src/pty.rs)

    // core/crates/remote/src/pty.rs::batcher_flushes_at_max_bytes_and_on_flush_and_finish
    func testBatcherFlushesAtMaxBytesAndOnFlushAndFinish() {
        var batcher = OutputBatcher(maxBytes: 4)
        XCTAssertNil(batcher.push(Array("ab".utf8)))
        XCTAssertEqual(batcher.push(Array("cd".utf8)), "abcd")
        XCTAssertNil(batcher.push(Array("e".utf8)))
        XCTAssertEqual(batcher.flush(), "e")
        XCTAssertNil(batcher.flush())
        XCTAssertNil(batcher.push(Array("fg".utf8)))
        XCTAssertEqual(batcher.finish(), "fg")
        XCTAssertNil(batcher.finish())
    }

    // core/crates/remote/src/pty.rs::batcher_holds_split_characters_across_flushes
    func testBatcherHoldsSplitCharactersAcrossFlushes() {
        // Flush after the first byte of '✓' (3 bytes): the decoder holds the
        // partial character instead of mangling it.
        var batcher = OutputBatcher(maxBytes: 1024)
        var bytes = Array("a\u{2713}".utf8)
        let rest = Array(bytes[2...])
        bytes = Array(bytes[0..<2])
        XCTAssertNil(batcher.push(bytes))
        XCTAssertEqual(batcher.flush(), "a")
        XCTAssertNil(batcher.push(rest))
        XCTAssertEqual(batcher.finish(), "\u{2713}")
    }

    // core/crates/remote/src/pty.rs::batcher_clamps_zero_max_bytes
    func testBatcherClampsZeroMaxBytes() {
        var batcher = OutputBatcher(maxBytes: 0)
        XCTAssertEqual(batcher.maxBytes, 1)
        XCTAssertEqual(batcher.push(Array("x".utf8)), "x")
    }

    // core/crates/remote/src/pty.rs::batcher_concat_equals_one_shot_lossy
    func testBatcherConcatEqualsOneShotLossy() {
        var rng = TestRNG(seed: 0xD3C0_DE03_0000_0001)
        for _ in 0..<256 {
            let bytes = rng.bytes(rng.int(512))
            let maxBytes = rng.range(1...63)
            let flushEvery = rng.range(1...8)
            var batcher = OutputBatcher(maxBytes: maxBytes)
            var out = ""
            var chunkIndex = 0
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + 7, bytes.count)
                if let text = batcher.push(Array(bytes[offset..<end])) {
                    out += text
                }
                if chunkIndex % flushEvery == 0, let text = batcher.flush() {
                    out += text
                }
                chunkIndex += 1
                offset = end
            }
            if let text = batcher.finish() {
                out += text
            }
            XCTAssertEqual(out, String(decoding: bytes, as: UTF8.self))
        }
    }

    // core/crates/remote/src/exec.rs::decoder_passes_valid_text_through
    func testExecDecoderPassesValidTextThrough() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push(Array("hello ".utf8)), "hello ")
        XCTAssertEqual(decoder.push(Array("wörld\n".utf8)), "wörld\n")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/exec.rs::decoder_holds_split_multibyte_characters
    func testExecDecoderHoldsSplitMultibyteCharacters() {
        // U+20AC (€) is E2 82 AC; feed it one byte at a time.
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push([0xE2]), "")
        XCTAssertEqual(decoder.push([0x82]), "")
        XCTAssertEqual(decoder.push([0xAC]), "€")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/exec.rs::decoder_replaces_invalid_bytes_and_flushes_truncated_tail
    func testExecDecoderReplacesInvalidBytesAndFlushesTruncatedTail() {
        var decoder = LossyUtf8Decoder()
        XCTAssertEqual(decoder.push([0xFF, 0x61, 0x80]), "\u{FFFD}a\u{FFFD}")
        // Truncated 3-byte sequence at EOF.
        XCTAssertEqual(decoder.push([0xE2, 0x82]), "")
        XCTAssertEqual(decoder.finish(), "\u{FFFD}")
        XCTAssertEqual(decoder.finish(), "")
    }

    // core/crates/remote/src/exec.rs::decoder_matches_oneshot_lossy_on_fixed_cases
    func testExecDecoderMatchesOneshotLossyOnFixedCases() {
        let cases: [[UInt8]] = [
            [],
            Array("plain ascii".utf8),
            Array("héllo € \u{1F600}".utf8),
            [0xF0, 0x9F, 0x98, 0x80],
            [0xF0, 0x9F, 0x98],
            [0xED, 0xA0, 0x80],
            [0xC0, 0xAF],
            Array("a".utf8) + [0xFF] + Array("b".utf8) + [0xFE] + Array("c".utf8),
            [0x61, 0xE2, 0x82, 0x62],
        ]
        for input in cases {
            let expected = String(decoding: input, as: UTF8.self)
            // Whole input at once...
            var decoder = LossyUtf8Decoder()
            var got = decoder.push(input)
            got += decoder.finish()
            XCTAssertEqual(got, expected)
            // ...and byte by byte.
            var byteDecoder = LossyUtf8Decoder()
            var byteGot = ""
            for byte in input {
                byteGot += byteDecoder.push([byte])
            }
            byteGot += byteDecoder.finish()
            XCTAssertEqual(byteGot, expected)
        }
    }

    // core/crates/remote/src/exec.rs::property::chunked_decoding_matches_oneshot_lossy
    func testExecChunkedDecodingMatchesOneshotLossy() {
        var rng = TestRNG(seed: 0xD3C0_DE04_0000_0001)
        for _ in 0..<256 {
            let bytes = rng.bytes(rng.int(513))
            let chunkCount = rng.int(25)
            var decoder = LossyUtf8Decoder()
            var got = ""
            var at = 0
            for _ in 0..<chunkCount {
                if at >= bytes.count { break }
                let size = rng.range(1...64)
                let end = min(at + size, bytes.count)
                got += decoder.push(Array(bytes[at..<end]))
                at = end
            }
            if at < bytes.count {
                got += decoder.push(Array(bytes[at..<bytes.count]))
            }
            got += decoder.finish()
            XCTAssertEqual(got, String(decoding: bytes, as: UTF8.self))
        }
    }

    // core/crates/remote/src/exec.rs::property::valid_utf8_survives_byte_by_byte
    func testExecValidUTF8SurvivesByteByByte() {
        var rng = TestRNG(seed: 0xD3C0_DE05_0000_0001)
        let pool: [Unicode.Scalar] = Array("ab \n\téö✓あ😀€".unicodeScalars)
        for _ in 0..<256 {
            let length = rng.int(128)
            var text = ""
            for _ in 0..<length {
                text.unicodeScalars.append(pool[rng.int(pool.count)])
            }
            var decoder = LossyUtf8Decoder()
            var got = ""
            for byte in text.utf8 {
                got += decoder.push([byte])
            }
            got += decoder.finish()
            XCTAssertEqual(got, text)
        }
    }

    /// Deterministic adaptation of core/fuzz/fuzz_targets/terminal_output.rs.
    func testOutputBufferDeterministicFuzzSweep() {
        var rng = TestRNG(seed: 0x0B0F_F022_0000_0001)
        for _ in 0..<128 {
            let raw = rng.bytes(rng.int(1024))
            let text = String(decoding: raw, as: UTF8.self)
            let cap = rng.int(8)
            let chunkSize = rng.int(9)
            var buf = OutputBuffer(maxLines: cap)
            let effectiveCap = max(cap, 1)

            // Empty push is a no-op.
            let beforeLines = buf.lines
            buf.push("")
            XCTAssertEqual(buf.lines, beforeLines)
            XCTAssertEqual(buf.partial, "")

            if chunkSize == 0 {
                buf.push(text)
            } else {
                let bytes = Array(text.utf8)
                var offset = 0
                while offset < bytes.count {
                    let end = min(offset + chunkSize, bytes.count)
                    buf.push(String(decoding: bytes[offset..<end], as: UTF8.self))
                    XCTAssertLessThanOrEqual(buf.lines.count, effectiveCap, "scrollback cap")
                    offset = end
                }
            }
            XCTAssertLessThanOrEqual(buf.lines.count, effectiveCap, "scrollback cap")
            for line in buf.lines {
                XCTAssertFalse(line.contains("\n"), "stored lines have no newline")
            }
            XCTAssertFalse(buf.partial.contains("\n"), "partial line has no newline")
        }

        // No-newline pushes append verbatim to the partial line.
        var plain = OutputBuffer(maxLines: 0)
        plain.push("ab")
        plain.push("cd")
        XCTAssertEqual(plain.partial, "abcd")
        XCTAssertEqual(plain.lines.count, 0)
        plain.push("\n")
        XCTAssertEqual(plain.partial, "")
        XCTAssertEqual(plain.lines, ["abcd"])
    }
}
