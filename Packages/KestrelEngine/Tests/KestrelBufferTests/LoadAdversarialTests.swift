import XCTest

@testable import KestrelBuffer

private struct LoadAdversarialLcg {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 11
    }
}

private func loadChunked(_ data: [UInt8], _ chunk: Int) -> Buffer {
    try! Buffer.load(bytes: data, options: LoadOptions(chunkSize: chunk))
}

/// Ports core/crates/buffer/tests/load_adversarial.rs.
final class LoadAdversarialTests: XCTestCase {
    // core/crates/buffer/tests/load_adversarial.rs::chunk_split_equivalence_random_bytes
    func testChunkSplitEquivalenceRandomBytes() {
        var rng = LoadAdversarialLcg(0x0123_4567_89ab_cdef)
        for testCase in 0..<300 {
            let len = Int(rng.next() % 600)
            var data: [UInt8] = []
            data.reserveCapacity(len)
            for _ in 0..<len {
                let r = rng.next()
                let b: UInt8
                switch r % 8 {
                case 0: b = UInt8(r % 256)
                case 1: b = [0x00, 0xFF, 0xFE, 0xEF, 0xBB, 0xBF, 0x0D, 0x0A][Int(r % 8)]
                case 2: b = UInt8(r % 128)
                case 3: b = [0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80][Int(r % 9)]
                case 4: b = [0xD8, 0x00, 0xDC, 0x61][Int(r % 4)]
                default: b = UInt8(r % 256)
                }
                data.append(b)
            }
            let base = loadChunked(data, 64 * 1024)
            let bm = base.meta
            for chunk in [1, 2, 3, 5, 7, 16, 64] {
                let b = loadChunked(data, chunk)
                let m = b.meta
                XCTAssertEqual(
                    b.text, base.text, "case \(testCase) chunk \(chunk) text data=\(data)")
                XCTAssertEqual(
                    m.replacementCount, bm.replacementCount,
                    "case \(testCase) chunk \(chunk) replacements")
                XCTAssertEqual(m.encoding, bm.encoding, "case \(testCase) chunk \(chunk) encoding")
                XCTAssertEqual(
                    m.lineEndingCounts, bm.lineEndingCounts,
                    "case \(testCase) chunk \(chunk) line endings")
                XCTAssertEqual(m.isBinary, bm.isBinary, "case \(testCase) chunk \(chunk) binary")
                XCTAssertEqual(m.sourceBytes, bm.sourceBytes)
            }
            // 1-byte reads through the default chunk size as well.
            let slower = loadChunked(data, 1)
            XCTAssertEqual(slower.text, base.text, "case \(testCase) slow-reader text")
            XCTAssertEqual(
                slower.meta.replacementCount, bm.replacementCount,
                "case \(testCase) slow-reader replacements")
        }
    }

    // core/crates/buffer/tests/load_adversarial.rs::line_ending_counts_after_random_edits
    func testLineEndingCountsAfterRandomEdits() {
        let pieces = ["a", "\r", "\n", "\r\n", "b\r\n", "\n\n", "\r\r", "é😀", ""]
        var rng = LoadAdversarialLcg(99)
        for testCase in 0..<200 {
            var buf = Buffer.fromText("start\r\nmid\nend\r")
            for step in 0..<60 {
                let len = buf.lenChars
                let at = len == 0 ? 0 : Int(rng.next() % UInt64(len + 1))
                let piece = pieces[Int(rng.next() % UInt64(pieces.count))]
                switch rng.next() % 3 {
                case 0:
                    buf.insert(at: at, piece)
                case 1:
                    let span = Int(rng.next() % 4)
                    let end = min(at + span, len)
                    if end > at { buf.delete(at..<end) }
                default:
                    let span = Int(rng.next() % 4)
                    let end = min(at + span, len)
                    buf.replace(at..<end, with: piece)
                }
                XCTAssertEqual(
                    buf.lineEnding, detectLineEndings(buf.text),
                    "case \(testCase) step \(step) text=\(buf.text.debugDescription)")
                XCTAssertEqual(
                    buf.meta.lineEndingCounts, countLineEndings(buf.text),
                    "case \(testCase) step \(step) text=\(buf.text.debugDescription)")
            }
        }
    }

    // core/crates/buffer/tests/load_adversarial.rs::large_single_line_and_many_lines
    func testLargeSingleLineAndManyLines() {
        // Bounded daily-use shapes: a single long line and a many-line file
        // over the configured large-file threshold (scaled down from Rust's
        // 10 MiB / 600k lines so debug tests stay fast while exercising the
        // same two shapes and assertions).
        let singleLength = 1_000_000
        var text = String(repeating: "x", count: singleLength)
        text += "\n"
        let singleOptions = LoadOptions(
            largeFileMode: LargeFileMode(thresholdBytes: UInt64(singleLength)))
        var b = try! Buffer.load(bytes: Array(text.utf8), options: singleOptions)
        XCTAssertTrue(b.isLargeFile)
        XCTAssertEqual(b.lineCount, 2)
        b.insert(at: 0, "HEAD")
        b.insert(at: b.lenChars - 1, "TAIL")
        XCTAssertTrue(b.text.hasPrefix("HEAD"))
        XCTAssertEqual(b.slice(500_000..<500_010), "xxxxxxxxxx")

        let many = String(repeating: "let value = compute(input, 42);\n", count: 20_000)
        let expectedBytes = UInt64(many.utf8.count)
        let manyOptions = LoadOptions(largeFileMode: LargeFileMode(thresholdBytes: 100_000))
        let b2 = try! Buffer.load(bytes: Array(many.utf8), options: manyOptions)
        XCTAssertEqual(b2.lineCount, 20_001)
        XCTAssertEqual(b2.meta.sourceBytes, expectedBytes)
        XCTAssertTrue(b2.isLargeFile)
        XCTAssertFalse(b2.featurePolicy.lspEnabledByDefault)
    }
}
