import XCTest
@testable import KestrelGit
import KestrelTestSupport

final class DiffTests: XCTestCase {
    private func numberedLines(_ prefix: String, _ count: Int) -> String {
        var out = ""
        for i in 0..<count { out += "\(prefix)_\(i)\n" }
        return out
    }

    private func check(_ old: String, _ new: String, file: StaticString = #filePath, line: UInt = #line) -> [Hunk] {
        let hunks = diffTexts(old, new)
        applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks, file: file, line: line)
        return hunks
    }

    // core/crates/git/src/diff.rs::add_at_start_middle_and_end
    func testAddAtStartMiddleAndEnd() {
        XCTAssertEqual(check("b\nc\n", "a\nb\nc\n"), [hunk(0..<0, 0..<1)])
        XCTAssertEqual(check("a\nc\n", "a\nb\nc\n"), [hunk(1..<1, 1..<2)])
        XCTAssertEqual(check("a\nb\n", "a\nb\nc\n"), [hunk(2..<2, 2..<3)])
        XCTAssertEqual(check("b\nc\n", "a\nb\nc\n")[0].mark(), .added)
    }

    // core/crates/git/src/diff.rs::modify_at_start_middle_and_end
    func testModifyAtStartMiddleAndEnd() {
        XCTAssertEqual(check("a\nb\nc\n", "A\nb\nc\n"), [hunk(0..<1, 0..<1)])
        XCTAssertEqual(check("a\nb\nc\n", "a\nB\nc\n"), [hunk(1..<2, 1..<2)])
        XCTAssertEqual(check("a\nb\nc\n", "a\nb\nC\n"), [hunk(2..<3, 2..<3)])
        XCTAssertEqual(check("a\nb\nc\n", "a\nB\nc\n")[0].mark(), .modified)
        XCTAssertEqual(check("a\nb\nc\nd\n", "a\nX\nY\nd\n"), [hunk(1..<3, 1..<3)])
    }

    // core/crates/git/src/diff.rs::delete_at_start_middle_and_end
    func testDeleteAtStartMiddleAndEnd() {
        XCTAssertEqual(check("a\nb\nc\n", "b\nc\n"), [hunk(0..<1, 0..<0)])
        XCTAssertEqual(check("a\nb\nc\n", "a\nc\n"), [hunk(1..<2, 1..<1)])
        XCTAssertEqual(check("a\nb\nc\n", "a\nb\n"), [hunk(2..<3, 2..<2)])
        XCTAssertEqual(check("a\nb\nc\n", "a\nc\n")[0].mark(), .deleted)
    }

    // core/crates/git/src/diff.rs::no_trailing_newline_is_significant
    func testNoTrailingNewlineIsSignificant() {
        XCTAssertEqual(check("a\nb", "a\nc"), [hunk(1..<2, 1..<2)])
        XCTAssertEqual(check("a\nb", "a\nb\n"), [hunk(1..<2, 1..<2)])
        XCTAssertEqual(check("a\nb\n", "a\nb"), [hunk(1..<2, 1..<2)])
        XCTAssertEqual(check("a\nb", "a\nb\nc"), [hunk(1..<2, 1..<3)])
        XCTAssertEqual(check("a\nb", "a\n"), [hunk(1..<2, 1..<1)])
        XCTAssertTrue(check("a\nb", "a\nb").isEmpty)
    }

    // core/crates/git/src/diff.rs::empty_and_identical_texts
    func testEmptyAndIdenticalTexts() {
        XCTAssertTrue(check("", "").isEmpty)
        XCTAssertEqual(check("", "a\nb\n"), [hunk(0..<0, 0..<2)])
        XCTAssertEqual(check("a\nb\n", ""), [hunk(0..<2, 0..<0)])
        XCTAssertTrue(check("a\nb\n", "a\nb\n").isEmpty)
        XCTAssertTrue(check("\n", "\n").isEmpty)
        XCTAssertEqual(check("", "\n"), [hunk(0..<0, 0..<1)])
    }

    // core/crates/git/src/diff.rs::crlf_difference_is_detected
    func testCrlfDifferenceIsDetected() {
        XCTAssertEqual(check("a\r\nb\r\n", "a\nb\n"), [hunk(0..<2, 0..<2)])
    }

    // core/crates/git/src/diff.rs::scattered_changes_and_repeated_lines_reconstruct
    func testScatteredChangesAndRepeatedLinesReconstruct() {
        _ = check("}\n}\n}\n", "}\nX\n}\n}\n")
        _ = check("\n\n\na\n\n\n", "\n\na\n\n\n\n")
        _ = check("a\nb\na\nb\na\n", "b\na\nb\na\nb\n")
        let hunks = check(
            "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n",
            "1\nX\n3\n4\n5\n6\n7\nY\n9\n")
        XCTAssertEqual(hunks, [hunk(1..<2, 1..<2), hunk(7..<8, 7..<8), hunk(9..<10, 9..<9)])
        XCTAssertEqual(hunks[1].mark(), .modified)
        XCTAssertEqual(hunks[2].mark(), .deleted)
    }

    // core/crates/git/src/diff.rs::large_replacement_falls_back_and_reconstructs
    func testLargeReplacementFallsBackAndReconstructs() {
        let old = numberedLines("old", 500)
        let new = numberedLines("new", 500)
        let hunks = check(old, new)
        XCTAssertEqual(hunks, [hunk(0..<500, 0..<500)])
        let inserted = numberedLines("ins", 300)
        let withIns = inserted + old
        let hunks2 = check(old, withIns)
        XCTAssertEqual(hunks2, [hunk(0..<0, 0..<300)])
    }

    // core/crates/git/src/diff.rs::gutter_line_anchors
    func testGutterLineAnchors() {
        XCTAssertEqual(hunk(1..<1, 1..<2).gutterLine(newLineCount: 5), 1)
        XCTAssertEqual(hunk(1..<2, 1..<3).gutterLine(newLineCount: 5), 1)
        XCTAssertEqual(hunk(2..<3, 2..<2).gutterLine(newLineCount: 5), 1)
        XCTAssertEqual(hunk(0..<2, 0..<0).gutterLine(newLineCount: 5), 0)
        XCTAssertNil(hunk(0..<2, 0..<0).gutterLine(newLineCount: 0))
        XCTAssertEqual(hunk(4..<5, 4..<5).gutterLine(newLineCount: 3), 2)
    }

    // core/crates/git/src/diff.rs::diff_window_matches_full_diff_when_covering_change
    func testDiffWindowMatchesFullDiffWhenCoveringChange() {
        let old = splitLines("a\nb\nc\nd\ne\n")
        let new = splitLines("a\nB\nC\nd\ne\n")
        let window = EditWindow(oldRange: 1..<3, newRange: 1..<3)
        XCTAssertEqual(diffWindow(old, new, window: window), diffLines(old, new))
        let whole = EditWindow(oldRange: 0..<old.count, newRange: 0..<new.count)
        XCTAssertEqual(diffWindow(old, new, window: whole), diffLines(old, new))
    }

    // core/crates/git/src/diff.rs::line_differ_rediff_matches_full_diff
    func testLineDifferRediffMatchesFullDiff() {
        let base = "a\nb\nc\nd\ne\nf\ng\n"
        var differ = LineDiffer(baseText: base)
        let steps = [
            "a\nb\nC\nd\ne\nf\ng\n",
            "a\nb\nC\nd\ne\nf\ng\nh\n",
            "x\na\nb\nC\nd\ne\nf\ng\nh\n",
            "x\na\nb\nC\ne\nf\ng\nh\n",
            "x\na\nb\nC\ne\nf\nG\nH\nh\n",
            "a\nb\nC\ne\nf\nG\nH\nh\n",
        ]
        for new in steps {
            let expected = diffTexts(base, new)
            let window = changedSpanForTest(old: splitLines(base), new: splitLines(new))
            let got = differ.rediff(new, window: window)
            XCTAssertEqual(got, expected, "rediff mismatch for \(new.debugDescription)")
            XCTAssertEqual(differ.hunks, expected)
        }
    }

    // core/crates/git/src/diff.rs::line_differ_rediff_without_prior_diff_is_full
    func testLineDifferRediffWithoutPriorDiffIsFull() {
        var differ = LineDiffer(baseText: "a\nb\nc\n")
        let window = EditWindow(oldRange: 1..<2, newRange: 1..<2)
        let got = differ.rediff("a\nX\nc\n", window: window)
        XCTAssertEqual(got, [hunk(1..<2, 1..<2)])
    }

    // core/crates/git/src/diff.rs::rediff_window_reaching_eof_does_not_duplicate_append
    func testRediffWindowReachingEOFDoesNotDuplicateAppend() {
        var differ = LineDiffer(baseText: "a\nb\nc\n")
        XCTAssertEqual(differ.diff("a\nb\nc\nd\n"), [hunk(3..<3, 3..<4)])
        let whole = EditWindow(oldRange: 0..<3, newRange: 0..<4)
        XCTAssertEqual(
            differ.rediff("B\nb\nc\nd\n", window: whole),
            [hunk(0..<1, 0..<1), hunk(3..<3, 3..<4)])
    }

    // core/crates/git/src/diff.rs::line_differ_set_base_resets
    func testLineDifferSetBaseResets() throws {
        var differ = LineDiffer(baseText: "a\nb\n")
        XCTAssertEqual(differ.diff("a\nB\n"), [hunk(1..<2, 1..<2)])
        differ.setBase("a\nB\n")
        XCTAssertEqual(differ.oldLineCount, 2)
        XCTAssertEqual(differ.baseText, "a\nB\n")
        XCTAssertTrue(differ.hunks.isEmpty)
        XCTAssertTrue(differ.diff("a\nB\n").isEmpty)
        let window = EditWindow(oldRange: 0..<2, newRange: 0..<2)
        XCTAssertEqual(differ.rediff("a\nC\n", window: window), [hunk(1..<2, 1..<2)])
    }

    // core/crates/git/src/diff.rs::split_lines_tokenization
    func testSplitLinesTokenization() {
        XCTAssertEqual(splitLines(""), [])
        XCTAssertEqual(splitLines("a\n"), ["a\n"])
        XCTAssertEqual(splitLines("a\nb"), ["a\n", "b"])
        XCTAssertEqual(splitLines("\n"), ["\n"])
        XCTAssertEqual(splitLines("a\r\nb"), ["a\r\n", "b"])
        for text in ["", "a", "a\n", "\n\n", "a\n\nb\n"] {
            XCTAssertEqual(splitLines(text).joined(), text)
        }
    }

    // core/crates/git/src/diff.rs::hunks_reconstruct_new_from_old
    func testHunksReconstructNewFromOld() {
        let pool = ["a\n", "b\n", "c\n", "\n", "}\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0xA11CE)
        for _ in 0..<256 {
            let oldCount = rng.nextInt(upperBound: 25)
            let newCount = rng.nextInt(upperBound: 25)
            var old = ""
            var new = ""
            for _ in 0..<oldCount { old += pool[rng.nextInt(upperBound: pool.count)] }
            for _ in 0..<newCount { new += pool[rng.nextInt(upperBound: pool.count)] }
            let hunks = diffTexts(old, new)
            applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
        }
    }

    // core/crates/git/src/diff.rs::identical_texts_have_no_hunks
    func testIdenticalTextsHaveNoHunks() {
        let pool = ["a\n", "b\n", "c\n", "\n", "}\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0xB0B)
        for _ in 0..<256 {
            let count = rng.nextInt(upperBound: 25)
            var text = ""
            for _ in 0..<count { text += pool[rng.nextInt(upperBound: pool.count)] }
            XCTAssertTrue(diffTexts(text, text).isEmpty)
        }
    }

    // core/crates/git/src/diff.rs::reversed_hunks_reconstruct_old
    func testReversedHunksReconstructOld() {
        let pool = ["a\n", "b\n", "c\n", "\n", "}\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0xC0FFEE)
        for _ in 0..<256 {
            let oldCount = rng.nextInt(upperBound: 25)
            let newCount = rng.nextInt(upperBound: 25)
            var old = ""
            var new = ""
            for _ in 0..<oldCount { old += pool[rng.nextInt(upperBound: pool.count)] }
            for _ in 0..<newCount { new += pool[rng.nextInt(upperBound: pool.count)] }
            let forward = diffTexts(old, new)
            let swapped = forward.map { Hunk(oldRange: $0.newRange, newRange: $0.oldRange) }
            applyOK(old: splitLines(new), new: splitLines(old), hunks: swapped)
        }
    }

    // core/crates/git/src/diff.rs::edits_of_a_text_reconstruct
    func testEditsOfATextReconstruct() {
        let pool = ["a\n", "b\n", "c\n", "\n", "}\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0xD15EA5E)
        for _ in 0..<256 {
            let count = rng.nextInt(upperBound: 25)
            var lines: [String] = []
            for _ in 0..<count { lines.append(pool[rng.nextInt(upperBound: pool.count)]) }
            let start = lines.count / 3
            let end = min(start + lines.count / 2, lines.count)
            var newLines = Array(lines[..<start])
            newLines.append(contentsOf: ["edited\n", "also edited\n"])
            newLines.append(contentsOf: lines[end...])
            let old = lines.joined()
            let new = newLines.joined()
            let hunks = diffTexts(old, new)
            applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
            let window = changedSpanForTest(old: splitLines(old), new: splitLines(new))
            var differ = LineDiffer(baseText: old)
            XCTAssertEqual(differ.rediff(new, window: window), hunks)
        }
    }
}
