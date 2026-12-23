import KestrelTestSupport
import XCTest

@testable import KestrelGit

final class DiffTests: XCTestCase {
    private func numberedLines(_ prefix: String, _ count: Int) -> String {
        var out = ""
        for i in 0..<count { out += "\(prefix)_\(i)\n" }
        return out
    }

    private func check(
        _ old: String, _ new: String, file: StaticString = #filePath, line: UInt = #line
    ) -> [Hunk] {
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

    // MARK: - Rust/imara-diff histogram golden ranges
    //
    // Expected hunk ranges were generated by compiling a small Rust
    // harness against imara-diff 0.2.0 using the exact scan_diff +
    // histogram_hunks code from core/crates/git/src/diff.rs.

    private func ambiguousRepeated(
        crlf: Bool,
        missingFinalNewline: Bool
    ) -> (old: String, new: String) {
        let eol = crlf ? "\r\n" : "\n"
        var old = ""
        var new = ""
        for i in 0..<70 {
            if i == 10 || i == 30 || i == 50 {
                old += "R" + eol
            } else if missingFinalNewline && i == 69 {
                old += "last_o"
            } else {
                old += "o\(i)" + eol
            }
            if i == 5 || i == 25 || i == 45 {
                new += "R" + eol
            } else if missingFinalNewline && i == 69 {
                new += "last_n"
            } else {
                new += "n\(i)" + eol
            }
        }
        return (old, new)
    }

    private let histogramRepeatAmbiguousExpected = [
        Hunk(oldRange: 0..<10, newRange: 0..<5),
        Hunk(oldRange: 11..<30, newRange: 6..<25),
        Hunk(oldRange: 31..<50, newRange: 26..<45),
        Hunk(oldRange: 51..<70, newRange: 46..<70),
    ]

    func testHistogramGoldenAmbiguousRepeatedLines() {
        let (old, new) = ambiguousRepeated(crlf: false, missingFinalNewline: false)
        let hunks = diffTexts(old, new)
        applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
        XCTAssertEqual(hunks, histogramRepeatAmbiguousExpected)
    }

    func testHistogramGoldenAmbiguousRepeatedLinesCRLF() {
        let (old, new) = ambiguousRepeated(crlf: true, missingFinalNewline: false)
        let hunks = diffTexts(old, new)
        applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
        XCTAssertEqual(hunks, histogramRepeatAmbiguousExpected)
    }

    func testHistogramGoldenAmbiguousRepeatedLinesMissingFinalNewline() {
        let (old, new) = ambiguousRepeated(crlf: false, missingFinalNewline: true)
        let hunks = diffTexts(old, new)
        applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
        XCTAssertEqual(hunks, histogramRepeatAmbiguousExpected)
    }

    func testHistogramGoldenRepeatedBlock() {
        var old = ""
        var new = ""
        for i in 0..<70 { old += "o\(i)\n" }
        for _ in 0..<20 { old += "x\n" }
        for i in 0..<70 { new += "n\(i)\n" }
        for _ in 0..<25 { new += "x\n" }
        old += "tail_old\n"
        new += "tail_new\n"
        let hunks = diffTexts(old, new)
        applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
        XCTAssertEqual(
            hunks,
            [
                Hunk(oldRange: 0..<70, newRange: 0..<70),
                Hunk(oldRange: 90..<91, newRange: 90..<96),
            ])
    }

    func testHistogramGoldenRepeatedBlockOverOccurrenceCap() {
        var old = ""
        var new = ""
        for i in 0..<70 { old += "o\(i)\n" }
        for i in 0..<70 { new += "n\(i)\n" }
        for _ in 0..<70 { old += "x\n" }
        for _ in 0..<75 { new += "x\n" }
        old += "tail_old\n"
        new += "tail_new\n"
        let hunks = diffTexts(old, new)
        applyOK(old: splitLines(old), new: splitLines(new), hunks: hunks)
        XCTAssertEqual(
            hunks,
            [
                Hunk(oldRange: 0..<70, newRange: 0..<70),
                Hunk(oldRange: 140..<141, newRange: 140..<146),
            ])
    }

    func testGoldenResyncAttributionTable() {
        let cases: [(old: String, new: String, expected: [Hunk])] = [
            (
                "}\n}\n}\n", "}\nX\n}\n}\n",
                [Hunk(oldRange: 1..<1, newRange: 1..<2)]
            ),
            (
                "\n\n\na\n\n\n", "\n\na\n\n\n\n",
                [
                    Hunk(oldRange: 2..<3, newRange: 2..<2),
                    Hunk(oldRange: 6..<6, newRange: 5..<6),
                ]
            ),
            (
                "a\nb\na\nb\na\n", "b\na\nb\na\nb\n",
                [
                    Hunk(oldRange: 0..<0, newRange: 0..<1),
                    Hunk(oldRange: 4..<5, newRange: 5..<5),
                ]
            ),
            (
                "a\nb\nb\nc\n", "a\nb\nb\nb\nc\n",
                [Hunk(oldRange: 3..<3, newRange: 3..<4)]
            ),
            ("a\nb\nc\n", "a\nB\nc\n", [Hunk(oldRange: 1..<2, newRange: 1..<2)]),
            (
                "a\r\nb\r\nc\r\n", "a\nb\r\nc\n",
                [Hunk(oldRange: 0..<3, newRange: 0..<3)]
            ),
            ("a\nb\nc", "a\nB\nc", [Hunk(oldRange: 1..<2, newRange: 1..<2)]),
            ("a\nb\nc", "a\nb\nc\n", [Hunk(oldRange: 2..<3, newRange: 2..<3)]),
            ("a\nb\nc\n", "a\nb\nc", [Hunk(oldRange: 2..<3, newRange: 2..<3)]),
            ("a\nb\nb", "a\nb\nb\nb", [Hunk(oldRange: 2..<2, newRange: 2..<3)]),
            (
                "a\nb\nb\nb\nc\n", "a\nb\nb\nc\n",
                [Hunk(oldRange: 3..<4, newRange: 3..<3)]
            ),
            (
                "1\n2\n2\n2\n3\n4\n5\n5\n5\n6\n", "1\n2\n2\nX\n3\n4\n5\n5\n6\n",
                [
                    Hunk(oldRange: 3..<4, newRange: 3..<4),
                    Hunk(oldRange: 8..<9, newRange: 8..<8),
                ]
            ),
            (
                "one\ntwo\nx\none\ntwo\ny\n", "one\ntwo\ny\none\ntwo\nx\n",
                [
                    Hunk(oldRange: 2..<2, newRange: 2..<5),
                    Hunk(oldRange: 3..<6, newRange: 6..<6),
                ]
            ),
        ]
        for item in cases {
            let hunks = diffTexts(item.old, item.new)
            applyOK(old: splitLines(item.old), new: splitLines(item.new), hunks: hunks)
            XCTAssertEqual(hunks, item.expected, "old=\(item.old.debugDescription)")
        }
    }
    // Random histogram_hunks parity table generated by the Rust harness
    // against imara-diff 0.2.0 (same LCG as below). The final entry is
    // the Myers fallback case: every shared token occurs >= 64 times, so
    // Histogram's LCS search fails its MAX_CHAIN_LEN success check.
    func testHistogramDirectParityWithRustImara() {
        let pool = ["a\n", "b\n", "c\n", "\n", "}\n"]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 33
        }
        let expected: [[Hunk]] = [
            [
                Hunk(oldRange: 1..<5, newRange: 1..<1),
                Hunk(oldRange: 6..<15, newRange: 2..<2),
                Hunk(oldRange: 16..<19, newRange: 3..<3),
            ],
            [
                Hunk(oldRange: 0..<0, newRange: 0..<6),
                Hunk(oldRange: 1..<4, newRange: 7..<7),
                Hunk(oldRange: 7..<12, newRange: 10..<10),
                Hunk(oldRange: 14..<14, newRange: 12..<13),
                Hunk(oldRange: 15..<17, newRange: 14..<16),
            ],
            [
                Hunk(oldRange: 0..<0, newRange: 0..<4),
                Hunk(oldRange: 2..<4, newRange: 6..<8),
                Hunk(oldRange: 6..<10, newRange: 10..<10),
                Hunk(oldRange: 11..<12, newRange: 11..<13),
                Hunk(oldRange: 15..<16, newRange: 16..<17),
                Hunk(oldRange: 18..<22, newRange: 19..<19),
            ],
            [
                Hunk(oldRange: 0..<3, newRange: 0..<2),
                Hunk(oldRange: 5..<8, newRange: 4..<6),
                Hunk(oldRange: 12..<15, newRange: 10..<11),
                Hunk(oldRange: 17..<19, newRange: 13..<14),
            ],
            [
                Hunk(oldRange: 0..<1, newRange: 0..<3),
                Hunk(oldRange: 3..<3, newRange: 5..<18),
                Hunk(oldRange: 6..<7, newRange: 21..<21),
                Hunk(oldRange: 8..<21, newRange: 22..<22),
            ],
            [
                Hunk(oldRange: 1..<1, newRange: 1..<3),
                Hunk(oldRange: 2..<6, newRange: 4..<4),
                Hunk(oldRange: 8..<8, newRange: 6..<9),
                Hunk(oldRange: 10..<11, newRange: 11..<13),
                Hunk(oldRange: 12..<15, newRange: 14..<14),
            ],
            [
                Hunk(oldRange: 0..<3, newRange: 0..<0),
                Hunk(oldRange: 4..<8, newRange: 1..<4),
                Hunk(oldRange: 11..<11, newRange: 7..<8),
                Hunk(oldRange: 12..<12, newRange: 9..<11),
                Hunk(oldRange: 13..<14, newRange: 12..<14),
                Hunk(oldRange: 16..<18, newRange: 16..<16),
                Hunk(oldRange: 20..<21, newRange: 18..<18),
            ],
            [
                Hunk(oldRange: 0..<4, newRange: 0..<1),
                Hunk(oldRange: 6..<6, newRange: 3..<10),
                Hunk(oldRange: 7..<7, newRange: 11..<17),
            ],
            [
                Hunk(oldRange: 0..<13, newRange: 0..<0)
            ],
            [
                Hunk(oldRange: 0..<2, newRange: 0..<0),
                Hunk(oldRange: 5..<12, newRange: 3..<4),
                Hunk(oldRange: 14..<17, newRange: 6..<6),
            ],
            [
                Hunk(oldRange: 0..<0, newRange: 0..<22)
            ],
            [
                Hunk(oldRange: 0..<6, newRange: 0..<0),
                Hunk(oldRange: 7..<7, newRange: 1..<2),
                Hunk(oldRange: 9..<10, newRange: 4..<4),
                Hunk(oldRange: 13..<13, newRange: 7..<18),
            ],
            [
                Hunk(oldRange: 0..<65, newRange: 0..<0),
                Hunk(oldRange: 130..<130, newRange: 65..<130),
            ],
        ]
        for caseIndex in 0..<12 {
            let count1 = Int(next() % 25)
            let count2 = Int(next() % 25)
            var lines1: [String] = []
            var lines2: [String] = []
            for _ in 0..<count1 { lines1.append(pool[Int(next() % 5)]) }
            for _ in 0..<count2 { lines2.append(pool[Int(next() % 5)]) }
            let got = histogramHunks(lines1, lines2)
            XCTAssertEqual(got, expected[caseIndex], "case \(caseIndex)")
            applyOK(
                old: lines1, new: lines2,
                hunks: got.map { Hunk(oldRange: $0.oldRange, newRange: $0.newRange) })
        }
        var myersOld: [String] = []
        var myersNew: [String] = []
        for _ in 0..<65 { myersOld.append("a\n") }
        for _ in 0..<65 { myersOld.append("b\n") }
        for _ in 0..<65 { myersNew.append("b\n") }
        for _ in 0..<65 { myersNew.append("a\n") }
        XCTAssertEqual(histogramHunks(myersOld, myersNew), expected[12])
    }

}
