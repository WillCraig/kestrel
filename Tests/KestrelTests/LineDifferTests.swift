import XCTest
@testable import Kestrel

/// LineDiffer (office-appliance P3B): pure-Swift replacement for the
/// deleted SourceControl `LineDiffer`, pinned here after the implementer's
/// standalone harness. The diff core is the standard library's
/// `CollectionDifference`; these tests pin the display layer —
/// op sequencing, context expansion, hunk merging, headers, and the
/// round-trip property the external-change diff sheet relies on.
final class LineDifferTests: XCTestCase {

    func testSplitLinesKeepsTerminatorsAndTrailingPartial() {
        XCTAssertEqual(LineDiffer.splitLines(""), [])
        XCTAssertEqual(LineDiffer.splitLines("a\nb\n"), ["a\n", "b\n"])
        XCTAssertEqual(LineDiffer.splitLines("a\nb"), ["a\n", "b"])
        XCTAssertEqual(LineDiffer.splitLines("\n\n"), ["\n", "\n"])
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
        // Two changes three lines apart with context 1: gap 3 > 2*1 → two hunks.
        let apart = LineDiffer.displayHunks(
            old: "1\n2\n3\n4\n5\n6\n7\n", new: "1\nX\n3\n4\n5\nY\n7\n", context: 1)
        XCTAssertEqual(apart.count, 2)
        // The same changes one line apart merge into a single hunk.
        let near = LineDiffer.displayHunks(
            old: "1\n2\n3\n4\n", new: "1\nX\n3\nY\n4\n", context: 1)
        XCTAssertEqual(near.count, 1)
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

    func testReconstructionAppliesHunksToOldText() {
        // The diff sheet's core property: applying each hunk's removed/added
        // lines to the old text yields the new text.
        let old = "keep\none\nkeep2\ntwo\nkeep3\nthree\nkeep4\n"
        let new = "keep\nONE\nkeep2\nTWO\nkeep3\nTHREE\nkeep4\n"
        var oldLines = LineDiffer.splitLines(old)
        let newLines = LineDiffer.splitLines(new)
        for hunk in LineDiffer.displayHunks(old: old, new: new, context: 0) {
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
