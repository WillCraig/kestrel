import KestrelSyntax
import XCTest

@testable import KestrelEditor

final class FoldTests: XCTestCase {
    private func fr(_ sb: Int, _ eb: Int, _ sr: Int, _ er: Int) -> FoldRange {
        FoldRange(startByte: sb, endByte: eb, startRow: sr, endRow: er)
    }
    private func state(_ ranges: [FoldRange]) -> FoldState {
        var s = FoldState()
        s.install(ranges)
        return s
    }
    private var nested: FoldState {
        state([fr(0, 100, 0, 9), fr(20, 50, 2, 5), fr(25, 40, 3, 4), fr(200, 250, 11, 13)])
    }

    // core/crates/editor/src/fold.rs::fold_action_spellings_are_stable
    func testActionSpellings() {
        let cases: [(FoldAction, String)] = [
            (.close, "close"), (.open, "open"), (.toggle, "toggle"),
            (.closeRecursive, "close_recursive"), (.openRecursive, "open_recursive"),
            (.toggleRecursive, "toggle_recursive"), (.openAtCursor, "open_at_cursor"),
            (.update, "update"), (.reset, "reset"), (.foldMore, "fold_more"),
            (.foldLess, "fold_less"), (.closeAll, "close_all"), (.openAll, "open_all"),
        ]
        for (a, s) in cases { XCTAssertEqual(a.asString, s) }
    }

    // fold.rs::install_drops_invalid_sorts_dedups_laminarizes_and_labels_levels
    func testInstallNormalizes() {
        var s = FoldState()
        s.install([
            fr(0, 100, 0, 10), fr(0, 100, 0, 10), fr(20, 120, 2, 12), fr(10, 80, 1, 8),
            fr(15, 50, 1, 5), fr(100, 140, 10, 14), fr(5, 5, 1, 2), fr(8, 4, 1, 2),
            fr(30, 40, 3, 3), fr(30, 40, 5, 4), fr(80, 90, 6, 9), fr(85, 90, 7, 9),
        ])
        let keys = s.ranges.map { ($0.key.startByte, $0.key.endByte, $0.startRow, $0.level) }
        XCTAssertEqual(keys.map { $0.0 }, [0, 10, 15, 80, 85, 100])
        XCTAssertEqual(keys.map { $0.1 }, [100, 80, 50, 90, 90, 140])
        XCTAssertEqual(keys.map { $0.2 }, [0, 1, 1, 6, 7, 10])
        XCTAssertEqual(keys.map { $0.3 }, [1, 2, 3, 2, 3, 1])
        XCTAssertEqual(s.maxLevel, 3)
        XCTAssertEqual(s.version, 1)
    }

    // fold.rs::install_caps_level_at_fold_level_all_open
    func testInstallCapsLevel() {
        var s = FoldState()
        s.install((0..<110).map { fr($0, 1000 - $0, $0, 500 + $0) })
        XCTAssertEqual(s.ranges.count, 110)
        XCTAssertEqual(s.ranges.last?.level, 99)
        XCTAssertTrue(s.ranges.allSatisfy { $0.level <= 99 })
    }

    // fold.rs::install_reconciles_manual_by_exact_key_only
    func testInstallReconcilesManual() {
        var s = state([fr(0, 10, 0, 5), fr(20, 30, 7, 9)])
        s.apply(.close, line: 0)
        s.apply(.close, line: 8)
        XCTAssertEqual(s.manual.count, 2)
        let outer = FoldKey(startByte: 0, endByte: 10)
        s.install([fr(0, 10, 0, 5), fr(21, 30, 7, 9)])
        XCTAssertEqual(s.manual.count, 1)
        XCTAssertEqual(s.manual[outer], true)
        XCTAssertNotNil(s.isClosedHeader(0))
        s.install([fr(21, 30, 7, 9)])
        XCTAssertTrue(s.manual.isEmpty)
        XCTAssertNil(s.isClosedHeader(0))
    }

    // fold.rs::install_identical_ranges_do_not_bump_version
    func testInstallIdenticalNoBump() {
        var s = state([fr(0, 10, 0, 5)])
        let v = s.version
        s.install([fr(0, 10, 0, 5)])
        XCTAssertEqual(s.version, v)
    }

    // fold.rs::hidden_lines_are_outermost_disjoint_sorted_and_disabled_empty
    func testHiddenLines() {
        var s = nested
        XCTAssertTrue(s.hiddenLines.isEmpty)
        s.apply(.close, line: 3)
        s.apply(.close, line: 4)
        s.apply(.close, line: 12)
        XCTAssertEqual(s.hiddenLines, [3..<6, 12..<14])
        s.apply(.close, line: 0, count: 5)
        XCTAssertEqual(s.hiddenLines, [1..<10, 12..<14])
        s.setEnabled(false)
        XCTAssertTrue(s.hiddenLines.isEmpty)
        XCTAssertEqual(s.version, 6)
        s.setEnabled(true)
        XCTAssertEqual(s.hiddenLines, [1..<10, 12..<14])
    }

    // fold.rs::enclosing_includes_header_and_is_outermost_first
    func testEnclosing() {
        let s = nested
        XCTAssertEqual(s.enclosing(3).map { $0.key.startByte }, [0, 20, 25])
        XCTAssertEqual(s.enclosing(2).map { $0.key.startByte }, [0, 20])
        XCTAssertEqual(s.enclosing(10).count, 0)
        XCTAssertEqual(s.enclosing(11).count, 1)
    }

    // fold.rs::is_closed_header_returns_closed_header_fold
    func testClosedHeader() {
        var s = nested
        XCTAssertNil(s.isClosedHeader(0))
        s.apply(.close, line: 0)
        XCTAssertEqual(s.isClosedHeader(0)?.key.startByte, 0)
        XCTAssertNil(s.isClosedHeader(3))
    }

    // fold.rs::close_closes_innermost_open_fold_then_outward_with_count
    func testCloseCount() {
        var s = nested
        s.apply(.close, line: 3)
        XCTAssertEqual(s.manual.count, 1)
        XCTAssertEqual(s.hiddenLines, [4..<5])
        let innermost = s.enclosing(3).last!.key
        XCTAssertEqual(s.manual[innermost], true)
        var s2 = nested
        s2.apply(.close, line: 3, count: 2)
        XCTAssertEqual(s2.manual.count, 2)
        XCTAssertEqual(s2.hiddenLines, [3..<6])
        var s3 = nested
        s3.apply(.close, line: 3, count: 99)
        XCTAssertEqual(s3.manual.count, 3)
        XCTAssertEqual(s3.hiddenLines, [1..<10])
    }

    // fold.rs::open_opens_outermost_closed_then_inward_with_count
    func testOpenCount() {
        var s = nested
        s.apply(.close, line: 3, count: 3)
        XCTAssertEqual(s.hiddenLines, [1..<10])
        s.apply(.open, line: 3)
        XCTAssertEqual(s.hiddenLines, [3..<6])
        XCTAssertEqual(s.manual[FoldKey(startByte: 0, endByte: 100)], false)
        var s2 = nested
        s2.apply(.close, line: 3, count: 3)
        s2.apply(.open, line: 3, count: 2)
        XCTAssertEqual(s2.hiddenLines, [4..<5])
    }

    // fold.rs::cursor_in_no_fold_is_a_noop
    func testCursorInNoFold() {
        var s = nested
        let v = s.version
        for action in [
            FoldAction.close, .open, .toggle, .closeRecursive, .openRecursive, .toggleRecursive,
            .openAtCursor,
        ] {
            s.apply(action, line: 10, count: 2)
            XCTAssertEqual(s.version, v)
            XCTAssertTrue(s.manual.isEmpty)
        }
    }

    // fold.rs::toggle_decision_is_made_once_and_two_za_toggles_two_folds
    func testToggleCount() {
        var s = nested
        s.apply(.toggle, line: 3, count: 2)
        XCTAssertEqual(s.manual.count, 2)
        XCTAssertEqual(s.hiddenLines, [3..<6])
        s.apply(.toggle, line: 3, count: 2)
        XCTAssertTrue(s.hiddenLines.isEmpty)
        XCTAssertEqual(s.manual.count, 2)
        XCTAssertTrue(s.manual.values.allSatisfy { $0 == false })
    }

    // fold.rs::close_recursive_closes_all_enclosing_and_nested_inside_outermost
    func testCloseRecursive() {
        var s = nested
        s.apply(.closeRecursive, line: 0, count: 1)
        XCTAssertEqual(s.hiddenLines, [1..<10])
        XCTAssertNil(s.manual[FoldKey(startByte: 200, endByte: 250)])
    }

    // fold.rs::open_recursive_opens_enclosing_and_nested_and_ignores_count
    func testOpenRecursive() {
        var s = nested
        s.apply(.closeRecursive, line: 0)
        s.apply(.close, line: 12)
        s.apply(.openRecursive, line: 3, count: 1)
        XCTAssertEqual(s.hiddenLines, [12..<14])
    }

    // fold.rs::toggle_recursive_toggles_outermost_and_applies_to_nested
    func testToggleRecursive() {
        var s = nested
        s.apply(.toggleRecursive, line: 3, count: 2)
        XCTAssertEqual(s.hiddenLines, [1..<10])
        s.apply(.toggleRecursive, line: 3)
        XCTAssertTrue(s.hiddenLines.isEmpty)
    }

    // fold.rs::zm_zr_adjust_count_clamp_and_clear_manual
    func testFoldMoreLess() {
        var s = nested
        s.setFoldlevel(50)
        s.apply(.close, line: 3)
        s.apply(.foldMore, line: 0)
        XCTAssertEqual(s.foldlevel, 49)
        XCTAssertTrue(s.manual.isEmpty)
        s.apply(.foldMore, line: 0, count: 10)
        XCTAssertEqual(s.foldlevel, 39)
        s.apply(.foldMore, line: 0, count: 100)
        XCTAssertEqual(s.foldlevel, 0)
        s.apply(.foldLess, line: 0)
        XCTAssertEqual(s.foldlevel, 1)
        s.apply(.foldLess, line: 0, count: 5)
        XCTAssertEqual(s.foldlevel, 6)
        s.apply(.foldLess, line: 0, count: 1000)
        XCTAssertEqual(s.foldlevel, FOLD_LEVEL_ALL_OPEN)
        let v = s.version
        s.apply(.foldLess, line: 0)
        XCTAssertEqual(s.version, v)
    }

    // fold.rs::z_m_z_r_set_foldlevel_and_ignore_count
    func testCloseAllOpenAll() {
        var s = nested
        s.setFoldlevel(42)
        s.apply(.close, line: 12)
        s.apply(.closeAll, line: 0, count: 7)
        XCTAssertEqual(s.foldlevel, 0)
        XCTAssertTrue(s.manual.isEmpty)
        XCTAssertEqual(s.hiddenLines, [1..<10, 12..<14])
        s.apply(.openAll, line: 0, count: 7)
        XCTAssertEqual(s.foldlevel, FOLD_LEVEL_ALL_OPEN)
        XCTAssertTrue(s.hiddenLines.isEmpty)
    }

    // fold.rs::update_clears_manual_enables_and_reveals_cursor_line
    func testUpdate() {
        var s = nested
        s.setFoldlevel(0)
        s.apply(.close, line: 12)
        let outer = FoldKey(startByte: 0, endByte: 100)
        s.manual[outer] = false
        // Need bump for manual insert in Rust test (direct map mutation + bump?);
        // apply action Update clears manual then reveals current line.
        s.apply(.update, line: 3, count: 9)
        XCTAssertEqual(s.foldlevel, 0)
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.manual[outer], false)
        XCTAssertEqual(s.manual[FoldKey(startByte: 20, endByte: 50)], false)
        XCTAssertTrue(s.hiddenLines.contains(12..<14))
        XCTAssertFalse(s.hiddenLines.contains(1..<10))
    }

    // fold.rs::remap_delete_whole_fold_collapses_and_reconciles_away
    func testRemapDeleteCollapses() {
        let text = "aaaa\nbbbb\ncccc\ndddd\n"
        let bytes = Array(text.utf8)
        var s = state([fr(0, bytes.count, 0, 4)])
        s.remapEdit(replacedBytes: 0..<bytes.count, newByteLen: 0, lineDelta: -3) { byte in
            Array(bytes[..<min(byte, bytes.count)]).filter { $0 == 0x0A }.count
        }
        XCTAssertEqual(s.ranges[0].key, FoldKey(startByte: 0, endByte: 0))
        s.install(
            s.ranges.map {
                FoldRange(
                    startByte: $0.key.startByte, endByte: $0.key.endByte, startRow: $0.startRow,
                    endRow: $0.endRow)
            })
        XCTAssertTrue(s.ranges.isEmpty)
    }

    // fold.rs::remap_pure_insertion_start_end_and_interior
    func testRemapInsertionAffinity() {
        var s = state([fr(10, 20, 0, 5)])
        s.remapEdit(replacedBytes: 10..<10, newByteLen: 3, lineDelta: 0) { _ in 0 }
        XCTAssertEqual(s.ranges[0].key, FoldKey(startByte: 13, endByte: 23))
        var s2 = state([fr(10, 20, 0, 5)])
        s2.remapEdit(replacedBytes: 20..<20, newByteLen: 2, lineDelta: 0) { _ in 0 }
        XCTAssertEqual(s2.ranges[0].key, FoldKey(startByte: 10, endByte: 22))
        var s3 = state([fr(10, 20, 0, 5)])
        s3.remapEdit(replacedBytes: 15..<15, newByteLen: 4, lineDelta: 0) { _ in 0 }
        XCTAssertEqual(s3.ranges[0].key, FoldKey(startByte: 10, endByte: 24))
    }
}
