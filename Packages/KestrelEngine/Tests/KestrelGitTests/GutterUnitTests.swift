import XCTest
@testable import KestrelGit

final class GutterUnitTests: XCTestCase {
    private func gutter(_ base: String) -> BufferGutter {
        BufferGutter(path: "f.txt", source: .index, baseText: base).withDebounce(0.010)
    }

    private func markPairs(_ values: [(Int, GutterMark)]) -> [String] {
        values.map { "\($0.0):\($0.1.rawValue)" }
    }

    // core/crates/git/src/gutter.rs::debounce_coalesces_and_applies_newest
    func testDebounceCoalescesAndAppliesNewest() {
        var g = gutter("a\nb\nc\n")
        let t0: TimeInterval = 0
        XCTAssertTrue(g.requestUpdate("a\nB\nc\n", version: 1, now: t0))
        XCTAssertTrue(g.requestUpdate("a\nB2\nc\n", version: 2, now: t0))
        XCTAssertNil(g.poll(now: t0), "inside debounce")
        let update = g.poll(now: t0 + 0.011)
        XCTAssertEqual(update?.version, 2)
        XCTAssertEqual(update?.hunks, [hunk(1..<2, 1..<2)])
        XCTAssertEqual(g.appliedVersion(), 2)
        XCTAssertNil(g.poll(now: t0 + 1.0))
    }

    // core/crates/git/src/gutter.rs::stale_versions_are_ignored
    func testStaleVersionsAreIgnored() {
        var g = gutter("a\n")
        let t0: TimeInterval = 0
        XCTAssertTrue(g.requestUpdate("b\n", version: 5, now: t0))
        XCTAssertFalse(g.requestUpdate("c\n", version: 3, now: t0), "older than queued")
        let update = g.poll(now: t0 + 1.0)
        XCTAssertEqual(update?.version, 5)
        XCTAssertFalse(g.requestUpdate("d\n", version: 5, now: t0), "equal to applied")
        _ = g.updateImmediate("e\n", version: 4)
        XCTAssertEqual(g.appliedVersion(), 5, "stale immediate ignored")
        XCTAssertEqual(g.hunks.count, 1)
    }

    // core/crates/git/src/gutter.rs::incremental_updates_match_full_diff
    func testIncrementalUpdatesMatchFullDiff() {
        var g = gutter("a\nb\nc\nd\ne\n")
        _ = g.updateImmediate("a\nB\nc\nd\ne\n", version: 1)
        XCTAssertEqual(g.hunks, [hunk(1..<2, 1..<2)])
        _ = g.updateImmediate("a\nB\nc\nD\ne\nf\n", version: 2)
        XCTAssertEqual(g.hunks, [hunk(1..<2, 1..<2), hunk(3..<4, 3..<4), hunk(5..<5, 5..<6)])
        _ = g.updateImmediate("a\nB\nc\nd\ne\nf\n", version: 3)
        XCTAssertEqual(g.hunks, [hunk(1..<2, 1..<2), hunk(5..<5, 5..<6)],
                       "reverted edit drops its hunk")
    }

    // core/crates/git/src/gutter.rs::marks_and_navigation
    func testMarksAndNavigation() {
        var g = gutter("a\nb\nc1\nc2\nc3\nd\ne\n")
        _ = g.updateImmediate("a\nB\nc1\nc2\nc3\ne\nf\n", version: 1)
        XCTAssertEqual(g.hunks.count, 3, "\(g.hunks)")
        let count = 7
        XCTAssertNil(g.markAt(0, newLineCount: count))
        XCTAssertEqual(g.markAt(1, newLineCount: count), .modified)
        XCTAssertEqual(g.markAt(4, newLineCount: count), .deleted)
        XCTAssertNil(g.markAt(5, newLineCount: count))
        XCTAssertEqual(g.markAt(6, newLineCount: count), .added)
        XCTAssertEqual(
            markPairs(g.marksInRange(0..<count, newLineCount: count)),
            ["1:modified", "4:deleted", "6:added"])
        XCTAssertEqual(
            markPairs(g.marksInRange(4..<6, newLineCount: count)),
            ["4:deleted"])
        XCTAssertEqual(g.nextHunk(fromLine: 0, newLineCount: count), 0)
        XCTAssertEqual(g.nextHunk(fromLine: 1, newLineCount: count), 1)
        XCTAssertEqual(g.nextHunk(fromLine: 4, newLineCount: count), 2)
        XCTAssertEqual(g.nextHunk(fromLine: 6, newLineCount: count), 0, "wraps to first")
        XCTAssertEqual(g.nextHunk(fromLine: 99, newLineCount: count), 0, "wraps past end")
        XCTAssertEqual(g.prevHunk(fromLine: 0, newLineCount: count), 2, "wraps to last")
        XCTAssertEqual(g.prevHunk(fromLine: 6, newLineCount: count), 1)
        XCTAssertEqual(g.prevHunk(fromLine: 4, newLineCount: count), 0)
        XCTAssertEqual(g.hunkAtLine(4, newLineCount: count), 1)
        XCTAssertNil(g.hunkAtLine(5, newLineCount: count))
        XCTAssertNil(g.nextHunk(fromLine: 0, newLineCount: 0), "no lines, no navigation")
    }

    // core/crates/git/src/gutter.rs::navigation_empty_and_preview
    func testNavigationEmptyAndPreview() {
        var g = gutter("a\nb\n")
        XCTAssertNil(g.nextHunk(fromLine: 0, newLineCount: 2))
        XCTAssertNil(g.prevHunk(fromLine: 0, newLineCount: 2))
        XCTAssertNil(g.hunkPreview(0))
        _ = g.updateImmediate("a\nB\nc\n", version: 1)
        let preview = g.hunkPreview(0)
        XCTAssertEqual(preview?.oldLines, ["b\n"])
        XCTAssertEqual(preview?.newLines, ["B\n", "c\n"])
        XCTAssertEqual(preview?.mark, .modified)
        XCTAssertNil(g.hunkPreview(99))
    }

    // core/crates/git/src/gutter.rs::reload_base_rediffs_against_new_base
    func testReloadBaseRediffsAgainstNewBase() {
        var g = gutter("a\n")
        _ = g.updateImmediate("b\n", version: 1)
        XCTAssertEqual(g.hunks.count, 1)
        let update = g.reloadBase("b\n")
        XCTAssertEqual(update?.hunks.count, 0, "now matches new base")
        XCTAssertEqual(update?.version, 1)
        XCTAssertEqual(g.baseText, "b\n")
    }
}
