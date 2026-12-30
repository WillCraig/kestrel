import XCTest
@testable import Kestrel

/// LineDiffer (office-appliance P3B): pure-Swift replacement for the
/// deleted SourceControl `LineDiffer`. The diff core is the standard
/// library's `CollectionDifference`; these tests pin the display layer —
/// op sequencing, context expansion, hunk merging, headers, CRLF
/// splitting, and the context-0 empty-side anchors.
final class LineDifferTests: XCTestCase {

    func testSplitLinesKeepsTerminatorsAndTrailingPartial() {
        XCTAssertEqual(LineDiffer.splitLines(""), [])
        XCTAssertEqual(LineDiffer.splitLines("a\nb\n"), ["a\n", "b\n"])
        XCTAssertEqual(LineDiffer.splitLines("a\nb"), ["a\n", "b"])
        XCTAssertEqual(LineDiffer.splitLines("\n\n"), ["\n", "\n"])
    }

    func testSplitLinesSplitsCRLFFiles() {
        // "\r\n" is one Character in Swift; a naive "\n" compare would
        // return the whole file as a single line (P3B review blocker).
        XCTAssertEqual(LineDiffer.splitLines("a\r\nb\r\n"), ["a\r\n", "b\r\n"])
        XCTAssertEqual(LineDiffer.splitLines("a\r\nb"), ["a\r\n", "b"])
        XCTAssertEqual(
            LineDiffer.displayHunks(old: "a\r\nb\r\n", new: "a\r\nx\r\nb\r\n").count, 1,
            "CRLF files diff line by line, not as one blob")
    }

    func testPureInsertionAndDeletionHunks() {
        let insert = LineDiffer.displayHunks(old: "a\nb\n", new: "a\nx\nb\n")
        XCTAssertEqual(insert.count, 1)
        XCTAssertEqual(insert[0].lines.map(\.kind), [.context, .added, .context])
        XCTAssertEqual(insert[0].lines[1].text, "x\n")
        XCTAssertEqual(insert[0].newRange, 1..<2)

        let delete = LineDiffer.displayHunks(old: "a\nx\nb\n", new: "a\nb\n")
        XCTAssertEqual(delete.count, 1)
        XCTAssertEqual(delete[0].lines.map(\.kind), [.context, .removed, .context])
        XCTAssertEqual(delete[0].oldRange, 1..<2)
    }

    func testReplaceAppearsAsRemovalThenAddition() {
        let hunks = LineDiffer.displayHunks(old: "one\ntwo\nthree\n", new: "one\nTWO\nthree\n")
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].lines.map(\.kind), [.context, .removed, .added, .context])
    }

    func testContextExpansionAndMerging() {
        // Gap 3 with context 1: 3 > 2*1 → two hunks.
        let apart = LineDiffer.displayHunks(
            old: "1\n2\n3\n4\n5\n6\n7\n", new: "1\nX\n3\n4\n5\nY\n7\n", context: 1)
        XCTAssertEqual(apart.count, 2)
        // Gap 2 with context 1: 2 <= 2*1 → touching context windows merge.
        let touching = LineDiffer.displayHunks(
            old: "1\n2\n3\n4\n", new: "1\nX\n3\nY\n4\n", context: 1)
        XCTAssertEqual(touching.count, 1)
    }

    func testDefaultContextYieldsThreeLinesEachSide() {
        let hunks = LineDiffer.displayHunks(
            old: "1\n2\n3\n4\n5\n6\n7\n8\n", new: "1\n2\n3\nX\n5\n6\n7\n8\n")
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].lines.map(\.kind), [
            .context, .context, .context, .removed, .added,
            .context, .context, .context,
        ])
    }

    func testIdenticalTextProducesNoHunks() {
        XCTAssertTrue(LineDiffer.displayHunks(old: "same\n", new: "same\n").isEmpty)
    }

    func testHunkHeaderUsesUnifiedDiffShape() {
        let hunks = LineDiffer.displayHunks(old: "a\nb\nc\nd\n", new: "a\nb\nZ\nd\n", context: 0)
        XCTAssertEqual(hunks.count, 1)
        XCTAssertEqual(hunks[0].header, "@@ -3,1 +3,1 @@")
        XCTAssertEqual(hunks[0].lines.map(\.kind), [.removed, .added])
    }

    func testContextZeroHunksAnchorEmptySidesAtTheChangePoint() {
        // Pure insertion after two old lines: the old side is empty but
        // must anchor at line 2 (0-based 2..<2; git prints an empty
        // range as the 1-based line AFTER WHICH the change sits), not
        // at 0 (P3B review blocker).
        let insert = LineDiffer.displayHunks(
            old: "a\nb\nc\n", new: "a\nb\nX\nY\nc\n", context: 0)
        XCTAssertEqual(insert.count, 1)
        XCTAssertEqual(insert[0].oldRange, 2..<2)
        XCTAssertEqual(insert[0].header, "@@ -2,0 +3,2 @@")

        // Pure deletion after two new lines: the new side anchors at 2.
        let delete = LineDiffer.displayHunks(
            old: "a\nb\nx\ny\nc\n", new: "a\nb\nc\n", context: 0)
        XCTAssertEqual(delete.count, 1)
        XCTAssertEqual(delete[0].newRange, 2..<2)
        XCTAssertEqual(delete[0].header, "@@ -3,2 +2,0 @@")
    }

    func testEmptyOldAndNewSides() {
        let fromEmpty = LineDiffer.displayHunks(old: "", new: "a\nb\n")
        XCTAssertEqual(fromEmpty.count, 1)
        XCTAssertEqual(fromEmpty[0].header, "@@ -0,0 +1,2 @@")
        XCTAssertEqual(fromEmpty[0].lines.map(\.kind), [.added, .added])

        let toEmpty = LineDiffer.displayHunks(old: "a\nb\n", new: "")
        XCTAssertEqual(toEmpty.count, 1)
        XCTAssertEqual(toEmpty[0].header, "@@ -1,2 +0,0 @@")
        XCTAssertEqual(toEmpty[0].lines.map(\.kind), [.removed, .removed])
    }

    func testChangeAtBoundariesAndNoTrailingNewline() {
        let first = LineDiffer.displayHunks(old: "a\nb\n", new: "X\nb\n", context: 0)
        XCTAssertEqual(first[0].header, "@@ -1,1 +1,1 @@")

        let lastNoNewline = LineDiffer.displayHunks(old: "a\nb", new: "a\nB", context: 0)
        XCTAssertEqual(lastNoNewline[0].header, "@@ -2,1 +2,1 @@")
        XCTAssertEqual(lastNoNewline[0].lines.last?.text, "B")
    }

    func testReconstructionAppliesHunksRightToLeftAtContextZero() {
        // Display hunks' ranges are in ORIGINAL coordinates; applying
        // them right-to-left at context 0 keeps every later hunk's
        // range valid while earlier ones mutate the array. The scenario
        // mixes line-count-changing edits so 1-for-1 luck cannot pass.
        let old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"
        let new = "1\nA\n4\n5\n6\n7\n8\n9\nX\nY\nZ\n" // 2-for-1, same, 1-for-3
        let hunks = LineDiffer.displayHunks(old: old, new: new, context: 0)
        XCTAssertGreaterThanOrEqual(hunks.count, 2)

        var oldLines = LineDiffer.splitLines(old)
        let newLines = LineDiffer.splitLines(new)
        for hunk in hunks.reversed() {
            var rebuilt: [String] = []
            for line in hunk.lines {
                switch line.kind {
                case .context: rebuilt.append(line.text)
                case .removed: continue
                case .added: rebuilt.append(line.text)
                }
            }
            oldLines.replaceSubrange(hunk.oldRange, with: rebuilt)
        }
        XCTAssertEqual(oldLines, newLines)
    }
}
