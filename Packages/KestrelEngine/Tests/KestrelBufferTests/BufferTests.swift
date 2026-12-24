import XCTest

@testable import KestrelBuffer

final class BufferTests: XCTestCase {
    // Port of core/crates/buffer/src/lib.rs tests
    // core/crates/buffer/src/lib.rs::insert_delete_and_lines
    func testInsertDeleteAndLines() {
        var b = Buffer.fromText("hello\nworld")
        XCTAssertEqual(b.lineCount, 2)
        b.insert(at: 5, ", kestrel")
        XCTAssertEqual(b.line(0), "hello, kestrel\n")
        b.delete(0..<7)
        XCTAssertEqual(b.text, "kestrel\nworld")
        XCTAssertEqual(b.version, 2)
        XCTAssertFalse(b.isEmpty)
    }

    // core/crates/buffer/src/lib.rs::line_breaks_follow_ropey_cr_lines_semantics
    func testLineBreaksFollowRopeyCrLinesSemantics() {
        let cases: [(String, [String])] = [
            ("", [""]), ("a\n", ["a\n", ""]), ("a\r\nb", ["a\r\n", "b"]), ("a\rb", ["a\r", "b"]),
            ("a\u{b}b", ["a\u{b}b"]), ("a\u{c}b", ["a\u{c}b"]), ("a\u{85}b", ["a\u{85}b"]),
            ("a\u{2028}b", ["a\u{2028}b"]), ("a\u{2029}b", ["a\u{2029}b"]),
        ]
        for (text, expected) in cases {
            let buffer = Buffer.fromText(text)
            XCTAssertEqual(buffer.lineCount, expected.count, text)
            for (idx, e) in expected.enumerated() {
                XCTAssertEqual(buffer.line(idx), e, "\(text) line \(idx)")
            }
        }
    }

    // core/crates/buffer/src/lib.rs::for_each_line_in_range_matches_line_oracle
    func testForEachLineInRangeMatchesLineOracle() {
        let cases = [
            "", "a", "a\n", "a\nb", "a\nb\n", "a\r\nb\rc\n\r\nd", "\n\n", "\r\n",
            "no breaks at all", "héllo\nwörld\r\nthird",
        ]
        for text in cases {
            let buffer = Buffer.fromText(text)
            let count = buffer.lineCount
            for start in 0...(count + 1) {
                for end in start...(count + 1) {
                    var out: [String] = []
                    buffer.forEachLine(in: start..<end) { out.append($0) }
                    let upper = min(end, count)
                    let expected = start < upper ? (start..<upper).map { buffer.line($0) } : []
                    XCTAssertEqual(out, expected, "\(text) \(start)..\(end)")
                }
            }
            // Inverted and past-the-end ranges visit nothing.
            var visited: [String] = []
            buffer.forEachLine(in: count..<min(count, buffer.lineCount)) { visited.append($0) }
            XCTAssertTrue(visited.isEmpty)
            visited = []
            buffer.forEachLine(in: Int.max..<Int.max) { visited.append($0) }
            XCTAssertTrue(visited.isEmpty)
            // Swift's Range cannot represent a reversed range (3..<1 traps at
            // construction); the clamped empty and past-the-end ranges above
            // cover the same "visits nothing" contract.
        }
    }

    // core/crates/buffer/src/lib.rs::for_each_line_in_range_long_lines_crossing_chunks
    func testForEachLineInRangeLongLinesCrossingChunks() {
        func collectRange(_ buffer: Buffer, _ range: Range<Int>) -> [String] {
            var out: [String] = []
            buffer.forEachLine(in: range) { out.append($0) }
            return out
        }
        for pad in 0..<600 {
            let text =
                String(repeating: "p", count: pad)
                + "\n" + String(repeating: "x", count: 2500)
                + String(repeating: "y", count: 17)
                + "\r\nlast\r" + String(repeating: "z", count: 1300)
            let buffer = Buffer.fromText(text)
            let expected: [String] = (0..<buffer.lineCount).map { buffer.line($0) }
            XCTAssertEqual(collectRange(buffer, 0..<buffer.lineCount), expected, "pad \(pad)")
            XCTAssertEqual(collectRange(buffer, 1..<3), Array(expected[1..<3]), "pad \(pad)")
        }
    }

    // core/crates/buffer/src/lib.rs::line_clamps_out_of_range_index_to_last_line
    func testLineClampsOutOfRange() {
        let b = Buffer.fromText("a\nb")
        XCTAssertEqual(b.line(99), "b")
        XCTAssertEqual(Buffer.fromText("").line(99), "")
        XCTAssertEqual(Buffer.fromText("a\n").line(2), "")
    }

    // core/crates/buffer/src/lib.rs::anchors_stay_consistent_across_replace
    func testAnchorsStayConsistentAcrossReplace() {
        var b = Buffer.fromText("hello world")
        let before = b.anchorAt(2, bias: .left)
        let after = b.anchorAt(9, bias: .right)
        b.replace(4..<7, with: "XY")
        XCTAssertEqual(UInt64(b.editLogLen), b.version - b.editLogBaseVersion)
        XCTAssertEqual(before.resolve(b), 2)
        XCTAssertEqual(after.resolve(b), 8)
    }

    // core/crates/buffer/src/lib.rs::slice_replace_and_line_indexing
    func testSliceReplaceAndLineIndexing() {
        var b = Buffer.fromText("héllo\nwörld\n")
        XCTAssertEqual(b.slice(1..<3), "él")
        XCTAssertEqual(b.slice(0..<0), "")
        b.replace(4..<5, with: "o!")
        XCTAssertEqual(b.text, "héllo!\nwörld\n")
        XCTAssertEqual(b.version, 2)
        b.replace(6..<6, with: "")
        XCTAssertEqual(b.version, 2)
        XCTAssertEqual(b.lineOfChar(0), 0)
        XCTAssertEqual(b.lineOfChar(6), 0)
        XCTAssertEqual(b.lineOfChar(7), 1)
        XCTAssertEqual(b.lineOfChar(b.lenChars), 2)
        XCTAssertEqual(b.lineStartChar(0), 0)
        XCTAssertEqual(b.lineStartChar(1), 7)
        XCTAssertEqual(b.lineStartChar(2), b.lenChars)
    }

    // core/crates/buffer/src/lib.rs::edit_log_prunes_automatically_past_threshold
    func testEditLogPrunesAutomaticallyPastThreshold() {
        let edits = EDIT_LOG_PRUNE_THRESHOLD + 500
        var b = Buffer.fromText("")
        let ancient = b.anchorAt(0, bias: .left)
        for _ in 0..<edits {
            let at = b.lenChars
            b.insert(at: at, "x")
        }
        XCTAssertEqual(b.version, UInt64(edits))
        XCTAssertLessThanOrEqual(b.editLogLen, EDIT_LOG_PRUNE_THRESHOLD + 1)
        XCTAssertEqual(UInt64(b.editLogLen), b.version - b.editLogBaseVersion)
        XCTAssertGreaterThan(b.editLogBaseVersion, 0)
        XCTAssertLessThanOrEqual(b.editLogBaseVersion + UInt64(EDIT_LOG_RETAINED), b.version)
        let recent = b.anchorAt(b.lenChars - 1, bias: .left)
        b.insert(at: b.lenChars, "y")
        XCTAssertEqual(recent.resolve(b), b.lenChars - 2)
        XCTAssertLessThanOrEqual(ancient.resolve(b), b.lenChars)
        let cloned = b
        XCTAssertEqual(cloned.editLogLen, b.editLogLen)
        XCTAssertEqual(cloned.text, b.text)
    }

    // core/crates/buffer/src/lib.rs::snapshot_rebases_the_edit_log
    func testSnapshotRebasesTheEditLog() {
        var b = Buffer.fromText("hello world")
        for _ in 0..<100 { b.insert(at: b.lenChars, "!") }
        let pre = b.anchorAt(5, bias: .left)
        var snap = b.snapshot()
        XCTAssertEqual(snap.version, b.version)
        XCTAssertEqual(snap.text, b.text)
        XCTAssertEqual(snap.editLogLen, 0)
        XCTAssertEqual(snap.editLogBaseVersion, snap.version)
        let anchor = snap.anchorAt(5, bias: .right)
        snap.insert(at: 5, "say: ")
        XCTAssertEqual(anchor.resolve(snap), 10)
        XCTAssertEqual(snap.slice(0..<5), "hello")
        XCTAssertFalse(b.text.contains("say:"))
        XCTAssertEqual(pre.resolve(b), 5)
    }

    private func oracleCounts(_ text: String) -> LineEndingCounts {
        var lf: UInt64 = 0
        var crlf: UInt64 = 0
        var cr: UInt64 = 0
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == "\r" {
                if i + 1 < scalars.count && scalars[i + 1] == "\n" {
                    crlf += 1
                    i += 2
                    continue
                }
                cr += 1
            } else if c == "\n" {
                lf += 1
            }
            i += 1
        }
        return LineEndingCounts(lf: lf, crlf: crlf, cr: cr)
    }

    private func assertCountsMatch(_ b: Buffer, file: StaticString = #filePath, line: UInt = #line)
    {
        XCTAssertEqual(
            b.meta.lineEndingCounts, oracleCounts(b.text), "text \(b.text)", file: file, line: line)
        XCTAssertEqual(b.lineEnding, b.meta.lineEndingCounts.classify, file: file, line: line)
    }

    // core/crates/buffer/src/lib.rs::line_ending_counts_track_edits_including_boundaries
    func testLineEndingCountsTrackEditsIncludingBoundaries() {
        var b = Buffer.fromText("a\nb\n")
        assertCountsMatch(b)
        b.insert(at: b.lenChars, "c\r\nd\r\n")
        XCTAssertEqual(b.lineEnding, .mixed)
        assertCountsMatch(b)
        b = Buffer.fromText("a\r\nb\r\n")
        b.delete(0..<b.lenChars)
        b.insert(at: 0, "x\ny")
        XCTAssertEqual(b.lineEnding, .lf)
        assertCountsMatch(b)
        b = Buffer.fromText("a\rb")
        b.insert(at: 2, "\n")
        XCTAssertEqual(b.text, "a\r\nb")
        XCTAssertEqual(b.lineEnding, .crlf)
        assertCountsMatch(b)
        b.delete(2..<3)
        XCTAssertEqual(b.lineEnding, .cr)
        assertCountsMatch(b)
        b = Buffer.fromText("a\nb")
        b.insert(at: 1, "\r")
        XCTAssertEqual(b.lineEnding, .crlf)
        assertCountsMatch(b)
        b.delete(1..<2)
        XCTAssertEqual(b.lineEnding, .lf)
        assertCountsMatch(b)
        b = Buffer.fromText("a")
        b.insert(at: 1, "\r")
        XCTAssertEqual(b.lineEnding, .cr)
        b.insert(at: 2, "\n")
        XCTAssertEqual(b.lineEnding, .crlf)
        assertCountsMatch(b)
        b = Buffer.fromText("")
        b.insert(at: 0, "x\r\ny")
        XCTAssertEqual(b.lineEnding, .crlf)
        assertCountsMatch(b)
        b = Buffer.fromText("a\nb\n")
        b.replace(0..<b.lenChars, with: "a\r\nb\r\n")
        XCTAssertEqual(b.lineEnding, .crlf)
        assertCountsMatch(b)
    }

    // core/crates/buffer/src/lib.rs::line_ending_counts_survive_random_edits
    func testLineEndingCountsSurviveRandomEdits() {
        var rng = SplitMix64(seed: 0x9E37_79B9)
        let chars: [Unicode.Scalar] = ["a", "\r", "\n"]
        func randomText(_ maxLen: Int) -> String {
            var s = ""
            let n = Int(rng.next() % UInt64(maxLen + 1))
            for _ in 0..<n { s.unicodeScalars.append(chars[Int(rng.next() % 3)]) }
            return s
        }
        for _ in 0..<100 {
            var b = Buffer.fromText(randomText(24))
            assertCountsMatch(b)
            for _ in 0..<20 {
                let kind = rng.next() % 3
                let n = b.lenChars
                let start = min(Int(rng.next() % 24), n)
                let len = Int(rng.next() % 8)
                let end = min(start + len, n)
                let text = randomText(6)
                if kind == 0 {
                    b.insert(at: start, text)
                } else if kind == 1 {
                    b.delete(start..<end)
                } else {
                    b.replace(start..<end, with: text)
                }
                assertCountsMatch(b)
            }
        }
    }

    // Additional COW / value-semantics coverage for Buffer's snapshot-sharing
    // chunk-directory rope (core/crates/buffer/src/lib.rs snapshot semantics).
    func testCopyOnWriteSnapshotImmutability() {
        var original = Buffer.fromText("hello\nworld\n")
        let copy = original
        let snapshot = original.snapshot()
        let anchor = original.anchorAt(6, bias: .right)
        let originalMeta = original.meta
        original.insert(at: 5, "X")
        original.delete(0..<2)
        original.replace(3..<5, with: "ZZ")
        XCTAssertEqual(copy.text, "hello\nworld\n")
        XCTAssertEqual(copy.lenChars, 12)
        XCTAssertEqual(copy.lenBytes, 12)
        XCTAssertEqual(copy.lineCount, 3)
        XCTAssertEqual(copy.version, 0)
        XCTAssertEqual(copy.editLogLen, 0)
        XCTAssertEqual(copy.meta, originalMeta)
        XCTAssertEqual(snapshot.text, "hello\nworld\n")
        XCTAssertEqual(snapshot.version, 0)
        XCTAssertEqual(snapshot.editLogLen, 0)
        XCTAssertEqual(snapshot.editLogBaseVersion, 0)
        XCTAssertEqual(anchor.resolve(copy), 6)
        var copy2 = copy
        copy2.insert(at: 0, "copy:")
        copy2.delete(5..<11)
        XCTAssertEqual(copy2.text, "copy:world\n")
        XCTAssertEqual(copy.text, "hello\nworld\n")
        XCTAssertEqual(snapshot.text, "hello\nworld\n")
        XCTAssertNotEqual(copy2.text, original.text)
        XCTAssertEqual(copy2.toBytes(), Array("copy:world\n".utf8))
    }

    func testAnchorsTenThousandAfterOneThousandEdits() {
        var b = Buffer.fromText(String(repeating: "abcdefghij", count: 20))
        var rng = SplitMix64(seed: 0xC0FF_EE00_1234)
        let anchors: [Anchor] = (0..<10_000).map { i in
            let offset = Int(rng.next() % UInt64(b.lenChars + 1))
            return b.anchorAt(offset, bias: i % 2 == 0 ? .left : .right)
        }
        for i in 0..<1000 {
            let len = b.lenChars
            if i % 3 == 0 {
                let lo = Int(rng.next() % UInt64(len + 1))
                let hi = min(len, lo + Int(rng.next() % 4))
                b.delete(lo..<hi)
            } else {
                let at = Int(rng.next() % UInt64(len + 1))
                b.insert(at: at, rng.next() & 1 == 0 ? "x" : "😀\n")
            }
        }
        let resolved = b.resolveAnchors(anchors)
        XCTAssertEqual(resolved, anchors.map { $0.resolve(b) })
        for r in resolved {
            XCTAssertGreaterThanOrEqual(r, 0)
            XCTAssertLessThanOrEqual(r, b.lenChars)
        }
    }

    func testChunkBoundarySpliceEdges() {
        let prefix = String(repeating: "a", count: 16383)
        let text = prefix + "ébcdef"
        var b = Buffer.fromText(text)
        XCTAssertEqual(b.lenChars, 16383 + 1 + 5)
        let copy = b
        let snapshot = b.snapshot()
        let boundary = b.anchorAt(16383, bias: .right)
        b.insert(at: 16383, "XY😀")
        XCTAssertEqual(b.text, prefix + "XY😀ébcdef")
        XCTAssertEqual(copy.text, text)
        XCTAssertEqual(snapshot.text, text)
        XCTAssertEqual(snapshot.version, 0)
        XCTAssertEqual(b.version, 1)
        XCTAssertEqual(boundary.resolve(b), 16386)
        b.delete(16382..<16385)
        XCTAssertEqual(b.text, String(repeating: "a", count: 16382) + "😀ébcdef")
        XCTAssertEqual(copy.text, text)
        XCTAssertEqual(snapshot.text, text)
        b.insert(at: 0, "head:")
        XCTAssertEqual(b.slice(0..<5), "head:")
        XCTAssertEqual(b.toBytes(), Array(b.text.utf8))
        XCTAssertEqual(copy.toBytes(), Array(text.utf8))
    }
}

extension LineEndingCounts {
    init(lf: UInt64, crlf: UInt64, cr: UInt64) {
        self.init()
        self.lf = lf
        self.crlf = crlf
        self.cr = cr
    }
}
