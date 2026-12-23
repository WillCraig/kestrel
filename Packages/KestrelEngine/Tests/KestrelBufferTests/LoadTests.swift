import XCTest

@testable import KestrelBuffer

private func loadBytes(_ bytes: [UInt8]) -> Buffer {
    do { return try Buffer.load(bytes: bytes) } catch { fatalError("load failed: \(error)") }
}

private func utf16Bytes(_ text: String, bigEndian: Bool, bom: Bool) -> [UInt8] {
    var out: [UInt8] = []
    if bom { out.append(contentsOf: bigEndian ? Encoding.utf16Be.bom : Encoding.utf16Le.bom) }
    for unit in text.utf16 {
        if bigEndian {
            out.append(UInt8(unit >> 8))
            out.append(UInt8(unit & 0xFF))
        } else {
            out.append(UInt8(unit & 0xFF))
            out.append(UInt8(unit >> 8))
        }
    }
    return out
}

private func utf32Bytes(_ text: String, bigEndian: Bool) -> [UInt8] {
    var out: [UInt8] = bigEndian ? Encoding.utf32Be.bom : Encoding.utf32Le.bom
    for sc in text.unicodeScalars {
        let cp = sc.value
        if bigEndian {
            out.append(contentsOf: [
                UInt8(cp >> 24), UInt8((cp >> 16) & 0xFF), UInt8((cp >> 8) & 0xFF),
                UInt8(cp & 0xFF),
            ])
        } else {
            out.append(contentsOf: [
                UInt8(cp & 0xFF), UInt8((cp >> 8) & 0xFF), UInt8((cp >> 16) & 0xFF),
                UInt8(cp >> 24),
            ])
        }
    }
    return out
}

final class LoadTests: XCTestCase {
    // Port of load.rs tests. Each test name maps to its Rust origin.
    // core/crates/buffer/src/load.rs::utf8_plain_and_metadata
    func testUtf8PlainAndMetadata() {
        let b = loadBytes(Array("héllo\nworld\n".utf8))
        XCTAssertEqual(b.text, "héllo\nworld\n")
        XCTAssertEqual(b.encoding, .utf8)
        XCTAssertFalse(b.meta.hadBom)
        XCTAssertEqual(b.lineEnding, .lf)
        XCTAssertEqual(b.meta.sourceBytes, 13)
        XCTAssertFalse(b.isLargeFile)
        XCTAssertEqual(b.toBytes(), Array("héllo\nworld\n".utf8))
    }

    // core/crates/buffer/src/load.rs::utf8_bom_stripped_flagged_and_roundtrip
    func testUtf8BomStrippedFlaggedAndRoundtrip() {
        var bytes: [UInt8] = [0xEF, 0xBB, 0xBF]
        bytes.append(contentsOf: Array("hello\r\n".utf8))
        let b = loadBytes(bytes)
        XCTAssertEqual(b.text, "hello\r\n")
        XCTAssertTrue(b.meta.hadBom)
        XCTAssertEqual(b.lineEnding, .crlf)
        XCTAssertEqual(b.toBytes(), bytes)
    }

    // core/crates/buffer/src/load.rs::utf8_invalid_bytes_replaced_and_flagged
    func testUtf8InvalidBytesReplacedAndFlagged() {
        let b = loadBytes([
            UInt8(ascii: "a"), 0xFF, UInt8(ascii: "b"), 0xC3, UInt8(ascii: "c"), 0x0A,
        ])
        XCTAssertEqual(b.text, "a\u{FFFD}b\u{FFFD}c\n")
        XCTAssertTrue(b.meta.hadInvalidBytes)
        XCTAssertEqual(b.meta.replacementCount, 2)
        let ok = loadBytes(Array("a\u{FFFD}b".utf8))
        XCTAssertFalse(ok.meta.hadInvalidBytes)
        XCTAssertEqual(ok.text, "a\u{FFFD}b")
    }

    // core/crates/buffer/src/load.rs::binary_detection_flags_nul_bytes_in_utf8
    func testBinaryDetectionFlagsNulBytesInUtf8() {
        var bin: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bin.append(contentsOf: Array("IHDR".utf8) + [0, 0, 0, 0x0D])
        XCTAssertTrue(loadBytes(bin).meta.isBinary)
        XCTAssertFalse(loadBytes(Array("hello\nworld\n".utf8)).meta.isBinary)
        XCTAssertFalse(loadBytes([]).meta.isBinary)
        var late = Array(repeating: UInt8(ascii: "a"), count: 2048 + 128)
        late.append(0)
        late.append(contentsOf: Array("tail".utf8))
        XCTAssertTrue(loadBytes(late).meta.isBinary)
        let latin1: [UInt8] = [
            0x63, 0x61, 0x66, 0xE9, 0x20, 0x61, 0x75, 0x20, 0x6C, 0x61, 0x69, 0x74, 0x0A,
        ]
        let b = loadBytes(latin1)
        XCTAssertFalse(b.meta.isBinary)
        XCTAssertTrue(b.meta.hadInvalidBytes)
    }

    // core/crates/buffer/src/load.rs::binary_detection_exempts_utf16_and_covers_from_text
    func testBinaryDetectionExemptsUtf16AndCoversFromText() {
        let bytes = utf16Bytes("héllo\r\n😀\n", bigEndian: false, bom: true)
        XCTAssertTrue(bytes.contains(0))
        XCTAssertFalse(loadBytes(bytes).meta.isBinary)
        XCTAssertFalse(
            loadBytes(utf16Bytes("héllo\r\n😀\n", bigEndian: true, bom: true)).meta.isBinary)
        XCTAssertTrue(Buffer.fromText("a\0b").meta.isBinary)
        XCTAssertFalse(Buffer.fromText("plain\n").meta.isBinary)
    }

    // core/crates/buffer/src/load.rs::utf8_incomplete_sequence_at_eof_replaced
    func testUtf8IncompleteSequenceAtEofReplaced() {
        let b = loadBytes([UInt8(ascii: "a"), 0xE2, 0x82])
        XCTAssertEqual(b.text, "a\u{FFFD}")
        XCTAssertTrue(b.meta.hadInvalidBytes)
    }

    // core/crates/buffer/src/load.rs::utf8_decoder_handles_split_multibyte_and_invalid
    func testUtf8DecoderSplitMultibyteAndInvalid() {
        var d = UTF8Decoder()
        var out: [UInt8] = []
        var repl = 0
        d.decode([0x61, 0xC3], out: &out, replacements: &repl, eof: false)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "a")
        d.decode([0xA9, 0xFF, 0x62], out: &out, replacements: &repl, eof: false)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "aé\u{FFFD}b")
        XCTAssertEqual(repl, 1)
        d.decode([0xE2, 0x82], out: &out, replacements: &repl, eof: false)
        d.decode([], out: &out, replacements: &repl, eof: true)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "aé\u{FFFD}b\u{FFFD}")
        XCTAssertEqual(repl, 2)
    }

    // core/crates/buffer/src/load.rs::utf16_decoder_handles_split_units_and_surrogates
    func testUtf16DecoderSplitUnitsAndSurrogates() {
        let bytes = utf16Bytes("é😀x", bigEndian: false, bom: false)
        var d = UTF16Decoder(bigEndian: false)
        var out = ""
        var repl = 0
        d.decode([bytes[0]], out: &out, replacements: &repl, eof: false)
        for i in 1..<bytes.count {
            d.decode([bytes[i]], out: &out, replacements: &repl, eof: false)
        }
        d.decode([], out: &out, replacements: &repl, eof: true)
        XCTAssertEqual(out, "é😀x")
        XCTAssertEqual(repl, 0)
    }

    // core/crates/buffer/src/load.rs::utf16_bom_le_and_be_decode_and_roundtrip
    func testUtf16BomLeAndBeDecodeAndRoundtrip() {
        for big in [false, true] {
            let bytes = utf16Bytes("héllo\r\n😀\n", bigEndian: big, bom: true)
            let b = loadBytes(bytes)
            XCTAssertEqual(b.text, "héllo\r\n😀\n")
            XCTAssertEqual(b.encoding, big ? .utf16Be : .utf16Le)
            XCTAssertTrue(b.meta.hadBom)
            XCTAssertEqual(b.lineEnding, .mixed)
            XCTAssertEqual(b.toBytes(), bytes)
        }
    }

    // core/crates/buffer/src/load.rs::utf16_write_to_mixed_scripts_byte_identical_le_and_be
    func testUtf16WriteToMixedScriptsByteIdentical() {
        let text = "plain ASCII\téÿĀā 中文日本語 😀𐍈𝄞 𠀀\r\nsecond line\n"
        for big in [false, true] {
            let expected = utf16Bytes(text, bigEndian: big, bom: true)
            let b = loadBytes(expected)
            XCTAssertEqual(b.text, text, "big_endian=\(big)")
            XCTAssertEqual(b.toBytes(), expected, "big_endian=\(big)")
            var written: [UInt8] = []
            try! b.writeTo { written.append(contentsOf: $0) }
            XCTAssertEqual(written, expected, "big_endian=\(big)")
        }
    }

    // core/crates/buffer/src/load.rs::utf16_without_bom_detected_by_heuristic
    func testUtf16WithoutBomDetectedByHeuristic() {
        let text = "fn main() { println!(\"hi\"); }\n"
        for big in [false, true] {
            let bytes = utf16Bytes(text, bigEndian: big, bom: false)
            let b = loadBytes(bytes)
            XCTAssertEqual(b.text, text)
            XCTAssertFalse(b.meta.hadBom)
            XCTAssertEqual(b.toBytes(), bytes)
        }
    }

    // core/crates/buffer/src/load.rs::utf16_unpaired_surrogate_and_odd_byte_replaced
    func testUtf16UnpairedSurrogateAndOddByteReplaced() {
        var bytes: [UInt8] = [0xFF, 0xFE]
        bytes.append(contentsOf: [0x00, 0xD8])
        bytes.append(contentsOf: [0x61, 0x00])
        bytes.append(0x61)
        let b = loadBytes(bytes)
        XCTAssertEqual(b.text, "\u{FFFD}a\u{FFFD}")
        XCTAssertEqual(b.meta.replacementCount, 2)
    }

    // core/crates/buffer/src/load.rs::utf32_bom_le_and_be_decode_and_roundtrip
    func testUtf32BomLeAndBeDecodeAndRoundtrip() {
        for big in [false, true] {
            let bytes = utf32Bytes("héllo\r\n😀\n", bigEndian: big)
            let b = loadBytes(bytes)
            XCTAssertEqual(b.text, "héllo\r\n😀\n")
            XCTAssertEqual(b.encoding, big ? .utf32Be : .utf32Le)
            XCTAssertTrue(b.meta.hadBom)
            XCTAssertFalse(b.meta.encodingLowConfidence)
            XCTAssertFalse(b.meta.isBinary)
            XCTAssertEqual(b.toBytes(), bytes)
        }
        for bom in [Encoding.utf32Le.bom, Encoding.utf32Be.bom] {
            let b = loadBytes(bom)
            XCTAssertTrue(b.isEmpty)
            XCTAssertTrue(b.meta.hadBom)
            XCTAssertEqual(b.toBytes(), bom)
        }
    }

    // core/crates/buffer/src/load.rs::utf32_bom_takes_precedence_over_utf16le_bom_plus_nul
    func testUtf32BomPrecedence() {
        let bytes: [UInt8] = [0xFF, 0xFE, 0x00, 0x00, 0x62, 0x00, 0x62, 0x00]
        let b = loadBytes(bytes)
        XCTAssertEqual(b.encoding, .utf32Le)
        XCTAssertEqual(b.text, "\u{FFFD}")
        XCTAssertEqual(b.meta.replacementCount, 1)
        XCTAssertEqual(detectEncoding([0xFF, 0xFE, 0x00, 0x00]), .utf32Le)
        XCTAssertEqual(detectEncoding([0x00, 0x00, 0xFE, 0xFF]), .utf32Be)
        XCTAssertEqual(detectEncoding([0xFF, 0xFE, 0x61, 0x00]), .utf16Le)
    }

    // core/crates/buffer/src/load.rs::utf32_invalid_scalars_and_trailing_bytes_replaced
    func testUtf32InvalidScalarsAndTrailingBytesReplaced() {
        var bytes = Encoding.utf32Le.bom
        bytes.append(contentsOf: [0x00, 0xD8, 0x00, 0x00])
        bytes.append(contentsOf: [0x00, 0x00, 0x11, 0x00])
        bytes.append(contentsOf: [0x61, 0x00, 0x00, 0x00])
        bytes.append(contentsOf: [0x62, 0x00])
        let b = loadBytes(bytes)
        XCTAssertEqual(b.text, "\u{FFFD}\u{FFFD}a\u{FFFD}")
        XCTAssertEqual(b.meta.replacementCount, 3)
    }

    // core/crates/buffer/src/load.rs::utf32_split_across_streamed_chunks_intact
    func testUtf32SplitAcrossStreamedChunks() {
        let text = String(repeating: "ab😀cd\n", count: 2000)
        let bytes = utf32Bytes(text, bigEndian: false)
        XCTAssertGreaterThan(bytes.count, 2048)
        let options = LoadOptions(chunkSize: 16)
        let b = try! Buffer.load(bytes: bytes, options: options)
        XCTAssertEqual(b.text, text)
        XCTAssertFalse(b.meta.hadInvalidBytes)
        XCTAssertEqual(b.toBytes(), bytes)
    }

    // core/crates/buffer/src/load.rs::detect_encoding_cases
    func testDetectEncodingCases() {
        XCTAssertEqual(detectEncoding([]), .utf8)
        XCTAssertEqual(detectEncoding([0xEF]), .utf8)
        XCTAssertEqual(detectEncoding(Array("plain ascii text\n".utf8)), .utf8)
        XCTAssertEqual(detectEncoding([0xFF, 0xFE]), .utf16Le)
        XCTAssertEqual(detectEncoding([0xFE, 0xFF, 0, 0x61]), .utf16Be)
        XCTAssertEqual(detectEncoding([0xEF, 0xBB, 0xBF, 0x61]), .utf8)
        let long = "hello world, this is long enough"
        XCTAssertEqual(detectEncoding(utf16Bytes(long, bigEndian: false, bom: false)), .utf16Le)
        XCTAssertEqual(detectEncoding(utf16Bytes(long, bigEndian: true, bom: false)), .utf16Be)
    }

    // core/crates/buffer/src/load.rs::tiny_utf16_without_bom_detected_on_perfect_evidence
    func testTinyUtf16WithoutBomDetectedOnPerfectEvidence() {
        for big in [false, true] {
            let bytes = utf16Bytes("ab", bigEndian: big, bom: false)
            XCTAssertEqual(bytes.count, 4)
            let b = loadBytes(bytes)
            XCTAssertEqual(b.text, "ab")
            XCTAssertEqual(b.encoding, big ? .utf16Be : .utf16Le)
            XCTAssertTrue(b.meta.encodingLowConfidence)
            XCTAssertEqual(b.toBytes(), bytes)
        }
    }

    // core/crates/buffer/src/load.rs::single_pair_sample_stays_utf8
    func testSinglePairSampleStaysUtf8() {
        XCTAssertEqual(detectEncoding([0x61, 0]), .utf8)
        let b = loadBytes([0x61, 0])
        XCTAssertEqual(b.text, "a\0")
        XCTAssertFalse(b.meta.encodingLowConfidence)
    }

    // core/crates/buffer/src/load.rs::utf8_with_nuls_is_ambiguous_and_flagged_low_confidence
    func testUtf8WithNulsAmbiguousLowConfidence() {
        let bytes = Array("a\0b\0c\0d\0e\0f\0g\0h\0".utf8)
        let b = loadBytes(bytes)
        XCTAssertEqual(b.encoding, .utf16Le)
        XCTAssertEqual(b.text, "abcdefgh")
        XCTAssertTrue(b.meta.encodingLowConfidence)
    }

    // core/crates/buffer/src/load.rs::utf16_heuristic_confidence_tiers
    func testUtf16HeuristicConfidenceTiers() {
        let long = utf16Bytes("hello world, this is long enough", bigEndian: false, bom: false)
        var b = loadBytes(long)
        XCTAssertEqual(b.encoding, .utf16Le)
        XCTAssertFalse(b.meta.encodingLowConfidence)
        b = loadBytes(utf16Bytes("ab", bigEndian: false, bom: true))
        XCTAssertEqual(b.encoding, .utf16Le)
        XCTAssertFalse(b.meta.encodingLowConfidence)
        var mixed = utf16Bytes("abcdef", bigEndian: false, bom: false)
        mixed[3] = 0x01
        mixed[9] = 0x01
        b = loadBytes(mixed)
        XCTAssertEqual(b.encoding, .utf16Le)
        XCTAssertTrue(b.meta.encodingLowConfidence)
    }

    // core/crates/buffer/src/load.rs::utf16_non_ascii_heavy_without_bom_falls_back_to_utf8
    func testUtf16NonAsciiHeavyFallsBackToUtf8() {
        let bytes = utf16Bytes("中文中文", bigEndian: false, bom: false)
        XCTAssertEqual(detectEncoding(bytes), .utf8)
        let b = loadBytes(bytes)
        XCTAssertEqual(b.encoding, .utf8)
        XCTAssertFalse(b.meta.encodingLowConfidence)
    }

    // core/crates/buffer/src/load.rs::utf8_nuls_past_the_sample_do_not_trigger_utf16
    func testUtf8NulsPastSampleDoNotTriggerUtf16() {
        var text = String(repeating: "a", count: 2048 + 64)
        text.append("\0")
        text += "tail"
        let b = loadBytes(Array(text.utf8))
        XCTAssertEqual(b.encoding, .utf8)
        XCTAssertEqual(b.text, text)
        XCTAssertFalse(b.meta.encodingLowConfidence)
    }

    // core/crates/buffer/src/load.rs::line_ending_detection_cases
    func testLineEndingDetectionCases() {
        XCTAssertEqual(detectLineEndings(""), .none)
        XCTAssertEqual(detectLineEndings("no breaks"), .none)
        XCTAssertEqual(detectLineEndings("a\nb\n"), .lf)
        XCTAssertEqual(detectLineEndings("a\r\nb\r\n"), .crlf)
        XCTAssertEqual(detectLineEndings("a\rb\r"), .cr)
        XCTAssertEqual(detectLineEndings("a\r\nb\nc\r"), .mixed)
        XCTAssertEqual(detectLineEndings("a\n\n"), .lf)
        let counts = countLineEndings("a\r\nb\nc\rd")
        XCTAssertEqual(counts, LineEndingCounts(lf: 1, crlf: 1, cr: 1))
        XCTAssertEqual(LineEnding.crlf.newlineString, "\r\n")
        XCTAssertEqual(LineEnding.mixed.newlineString, "\n")
    }

    // core/crates/buffer/src/load.rs::mixed_line_endings_preserved_on_save
    func testMixedLineEndingsPreservedOnSave() {
        let bytes = Array("a\r\nb\nc\rd\r\n".utf8)
        let b = loadBytes(bytes)
        XCTAssertEqual(b.text, "a\r\nb\nc\rd\r\n")
        XCTAssertEqual(b.lineEnding, .mixed)
        XCTAssertEqual(b.toBytes(), bytes)
        var written: [UInt8] = []
        try! b.writeTo { written.append(contentsOf: $0) }
        XCTAssertEqual(written, bytes)
    }

    // core/crates/buffer/src/load.rs::crlf_split_across_chunk_boundary_detected
    func testCrlfSplitAcrossChunkBoundaryDetected() {
        var data = Array(repeating: UInt8(ascii: "a"), count: 2048 + 15)
        data.append(0x0D)
        data.append(0x0A)
        data.append(contentsOf: Array(repeating: UInt8(ascii: "b"), count: 64))
        let b = try! Buffer.load(bytes: data, options: LoadOptions(chunkSize: 16))
        XCTAssertEqual(b.meta.lineEndingCounts.crlf, 1)
        XCTAssertEqual(b.lineEnding, .crlf)
        XCTAssertTrue(b.text.contains("\r\n"))
    }

    // core/crates/buffer/src/load.rs::multibyte_split_across_streamed_chunks_intact
    func testMultibyteSplitAcrossStreamedChunksIntact() {
        var data = Array(repeating: UInt8(ascii: "a"), count: 2048 + 15)
        data.append(contentsOf: Array("é".utf8))
        data.append(contentsOf: Array(repeating: UInt8(ascii: "b"), count: 64))
        let b = try! Buffer.load(bytes: data, options: LoadOptions(chunkSize: 16))
        XCTAssertTrue(b.text.contains("é"))
        XCTAssertFalse(b.meta.hadInvalidBytes)
    }

    // core/crates/buffer/src/load.rs::progress_callback_paints_first_viewport_early
    func testProgressCallbackPaintsFirstViewportEarly() {
        var data = ""
        for i in 0..<400 { data += "line \(i)\n" }
        let total = UInt64(data.utf8.count)
        var calls: [(UInt64, Int, String)] = []
        let b = try! Buffer.load(bytes: Array(data.utf8), options: LoadOptions(chunkSize: 64)) {
            p, buf in
            calls.append((p.bytesRead, buf.lineCount, buf.line(0)))
        }
        XCTAssertGreaterThan(calls.count, 1)
        XCTAssertLessThan(calls[0].0, total)
        XCTAssertGreaterThanOrEqual(calls[0].1, 1)
        XCTAssertEqual(calls[0].2, "line 0\n")
        for i in 1..<calls.count { XCTAssertLessThanOrEqual(calls[i - 1].0, calls[i].0) }
        XCTAssertEqual(calls.last?.0, total)
        XCTAssertEqual(b.text, data)
    }

    // core/crates/buffer/src/load.rs::empty_file_loads_as_empty_utf8
    func testEmptyFileLoadsAsEmptyUtf8() {
        var calls = 0
        let b = try! Buffer.load(bytes: []) { _, _ in calls += 1 }
        XCTAssertTrue(b.isEmpty)
        XCTAssertEqual(b.encoding, .utf8)
        XCTAssertEqual(b.lineEnding, .none)
        XCTAssertEqual(b.meta.sourceBytes, 0)
        XCTAssertFalse(b.isLargeFile)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(b.toBytes().isEmpty)
    }

    // core/crates/buffer/src/load.rs::bom_only_file_is_empty_with_bom_flag
    func testBomOnlyFileIsEmptyWithBomFlag() {
        let b = loadBytes([0xEF, 0xBB, 0xBF])
        XCTAssertTrue(b.isEmpty)
        XCTAssertTrue(b.meta.hadBom)
        XCTAssertEqual(b.toBytes(), [0xEF, 0xBB, 0xBF])
    }

    // core/crates/buffer/src/load.rs::large_file_mode_policy_and_classification
    func testLargeFileModePolicyAndClassification() {
        let mode = LargeFileMode(thresholdBytes: 1024)
        XCTAssertFalse(mode.isLarge(1023))
        XCTAssertTrue(mode.isLarge(1024))
        XCTAssertEqual(
            mode.policy(1023),
            FeaturePolicy(softWrap: true, highlightScope: .full, lspEnabledByDefault: true))
        XCTAssertEqual(
            mode.policy(1024),
            FeaturePolicy(
                softWrap: false, highlightScope: .viewportOnly, lspEnabledByDefault: false))
        let data = Array(repeating: UInt8(ascii: "a"), count: 1024)
        let b = try! Buffer.load(bytes: data, options: LoadOptions(largeFileMode: mode))
        XCTAssertTrue(b.isLargeFile)
        XCTAssertEqual(b.meta.sourceBytes, 1024)
        XCTAssertEqual(b.meta.largeFileThresholdBytes, 1024)
        XCTAssertFalse(b.featurePolicy.softWrap)
    }

    // core/crates/buffer/src/load.rs::utf16_write_to_batches_writes_at_8kib
    func testUtf16WriteToBatchesWritesAt8kib() {
        let pattern = "aé中😀b"
        var text = ""
        while text.unicodeScalars.count < 50_000 {
            text += pattern
        }
        for big in [false, true] {
            let expected = utf16Bytes(text, bigEndian: big, bom: true)
            let b = loadBytes(expected)
            var buf: [UInt8] = []
            var writes = 0
            try! b.writeTo {
                buf.append(contentsOf: $0)
                writes += 1
            }
            XCTAssertEqual(buf, expected, "big_endian=\(big)")
            let maxWrites = expected.count / 8192 + 3
            XCTAssertLessThanOrEqual(
                writes, maxWrites,
                "big_endian=\(big): \(writes) writes for \(text.unicodeScalars.count) chars (max \(maxWrites))"
            )
            XCTAssertLessThan(writes, text.unicodeScalars.count / 100)
        }
    }

    // core/crates/buffer/src/load.rs::utf16_write_to_spans_flush_boundaries_with_astral_text
    func testUtf16WriteToSpansFlushBoundariesWithAstralText() {
        let text = String(repeating: "😀é中a", count: 3000)
        for big in [false, true] {
            let expected = utf16Bytes(text, bigEndian: big, bom: true)
            XCTAssertGreaterThan(expected.count, 3 * 8192)
            let b = loadBytes(expected)
            XCTAssertEqual(b.text, text, "big_endian=\(big)")
            XCTAssertEqual(b.toBytes(), expected, "big_endian=\(big)")
            let reloaded = loadBytes(b.toBytes())
            XCTAssertEqual(reloaded.text, text, "big_endian=\(big)")
        }
    }

    // core/crates/buffer/src/load.rs::utf16_write_to_propagates_writer_errors
    func testUtf16WriteToPropagatesWriterErrors() throws {
        struct WriterBoom: Error {}
        let text = String(repeating: "aé中😀b", count: 5000)
        let bytes = utf16Bytes(text, bigEndian: false, bom: true)
        let b = loadBytes(bytes)
        // BOM write succeeds, a later batched flush fails.
        var writes = 0
        XCTAssertThrowsError(
            try b.writeTo { _ in
                writes += 1
                if writes >= 3 { throw WriterBoom() }
            })
    }

    // core/crates/buffer/src/load.rs::utf32_decoder_handles_split_units
    func testUtf32DecoderHandlesSplitUnits() {
        let bytes = Array(utf32Bytes("é😀x", bigEndian: false).dropFirst(4))
        var d = UTF32Decoder(bigEndian: false)
        var out = ""
        var repl = 0
        for byte in bytes {
            d.decode([byte], out: &out, replacements: &repl, eof: false)
        }
        d.decode([], out: &out, replacements: &repl, eof: true)
        XCTAssertEqual(out, "é😀x")
        XCTAssertEqual(repl, 0)

        let bytesBE = Array(utf32Bytes("é😀x", bigEndian: true).dropFirst(4))
        var dBE = UTF32Decoder(bigEndian: true)
        var outBE = ""
        var replBE = 0
        var i = 0
        while i < bytesBE.count {
            let end = min(i + 3, bytesBE.count)
            dBE.decode(Array(bytesBE[i..<end]), out: &outBE, replacements: &replBE, eof: false)
            i += 3
        }
        dBE.decode([], out: &outBE, replacements: &replBE, eof: true)
        XCTAssertEqual(outBE, "é😀x")
        XCTAssertEqual(replBE, 0)
    }

    // core/crates/buffer/src/load.rs::tiny_reads_and_bom_split_across_reads
    func testTinyReadsAndBomSplitAcrossReads() {
        var bytes: [UInt8] = [0xEF, 0xBB, 0xBF]
        bytes.append(contentsOf: Array("héllo\n".utf8))
        // Rust's SlowReader returns one byte per read with chunk_size 4.
        // The in-memory loader has no reader seam; chunk_size 1 slices the
        // stream at every byte like that reader does.
        let options = LoadOptions(chunkSize: 1)
        let b = try! Buffer.load(bytes: bytes, options: options)
        XCTAssertEqual(b.text, "héllo\n")
        XCTAssertTrue(b.meta.hadBom)
    }

    // core/crates/buffer/src/load.rs::zero_chunk_size_falls_back_to_default
    func testZeroChunkSizeFallsBackToDefault() {
        let options = LoadOptions(chunkSize: 0)
        let b = try! Buffer.load(bytes: Array("hello\n".utf8), options: options)
        XCTAssertEqual(b.text, "hello\n")
    }

    // core/crates/buffer/src/load.rs::from_text_records_metadata
    func testFromTextRecordsMetadata() {
        let b = Buffer.fromText("a\r\nb\r\n")
        XCTAssertEqual(b.encoding, .utf8)
        XCTAssertEqual(b.lineEnding, .crlf)
        XCTAssertEqual(b.meta.sourceBytes, 6)
        XCTAssertFalse(b.meta.hadBom)
    }

    // core/crates/buffer/src/load.rs::version_stays_zero_during_and_after_load
    func testVersionStaysZeroDuringAndAfterLoad() {
        var versions: [UInt64] = []
        let b = try! Buffer.load(bytes: Array("a\nb\nc\n".utf8), options: LoadOptions()) { _, buf in
            versions.append(buf.version)
        }
        XCTAssertTrue(versions.allSatisfy { $0 == 0 })
        XCTAssertEqual(b.version, 0)
    }

    // core/crates/buffer/src/load.rs::load_arbitrary_bytes_invariants
    func testLoadArbitraryBytesInvariants() {
        var rng = SplitMix64(seed: 0x10AD_B17E5)
        for _ in 0..<128 {
            let len = Int(rng.next() % 257)
            var data: [UInt8] = []
            data.reserveCapacity(len)
            for _ in 0..<len { data.append(UInt8(rng.next() & 0xFF)) }
            let b = loadBytes(data)
            XCTAssertEqual(b.meta.sourceBytes, UInt64(data.count))
            XCTAssertEqual(b.lineEnding, detectLineEndings(b.text))
            XCTAssertEqual(b.meta.hadInvalidBytes, b.meta.replacementCount > 0)
        }
    }

    // core/crates/buffer/src/load.rs::utf8_roundtrips
    func testUtf8Roundtrips() {
        let chars: [Unicode.Scalar] = Array(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 \r\n".unicodeScalars)
        var rng = SplitMix64(seed: 0x8B17_5EED)
        for _ in 0..<128 {
            let len = Int(rng.next() % 129)
            var s = ""
            for _ in 0..<len {
                s.unicodeScalars.append(chars[Int(rng.next() % UInt64(chars.count))])
            }
            let b = loadBytes(Array(s.utf8))
            XCTAssertEqual(b.text, s)
            XCTAssertEqual(b.toBytes(), Array(s.utf8))
            XCTAssertFalse(b.meta.hadInvalidBytes)
        }
    }
}
