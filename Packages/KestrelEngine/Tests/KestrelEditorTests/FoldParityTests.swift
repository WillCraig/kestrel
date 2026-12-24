import KestrelSyntax
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private func foldParityFR(_ sb: Int, _ eb: Int, _ sr: Int, _ er: Int) -> FoldRange {
    FoldRange(startByte: sb, endByte: eb, startRow: sr, endRow: er)
}

private func foldParityState(_ ranges: [FoldRange]) -> FoldState {
    var s = FoldState()
    s.install(ranges)
    return s
}

private var foldParityNested: FoldState {
    foldParityState([
        foldParityFR(0, 100, 0, 9),
        foldParityFR(20, 50, 2, 5),
        foldParityFR(25, 40, 3, 4),
        foldParityFR(200, 250, 11, 13),
    ])
}

private func foldParityLineOfAscii(_ text: String, _ byte: Int) -> Int {
    let n = min(max(0, byte), text.utf8.count)
    return text.utf8.prefix(n).filter { $0 == 0x0A }.count
}

private func foldParityMakeFold(_ text: String, _ startByte: Int, _ endByte: Int) -> FoldRange {
    foldParityFR(
        startByte, endByte,
        foldParityLineOfAscii(text, startByte),
        foldParityLineOfAscii(text, endByte))
}

/// Ports the remaining fold.rs tests (core/crates/editor/src/fold.rs).
final class FoldParityTests: XCTestCase {
    // core/crates/editor/src/fold.rs::close_on_header_line_counts_as_enclosing
    func testCloseOnHeaderLineCountsAsEnclosing() {
        var s = foldParityNested
        s.apply(.close, line: 2)
        XCTAssertEqual(s.hiddenLines, [3..<6])
        var s2 = foldParityNested
        s2.apply(.close, line: 0)
        XCTAssertEqual(s2.hiddenLines, [1..<10])
    }

    // core/crates/editor/src/fold.rs::toggle_opens_only_when_innermost_is_closed_else_closes
    func testToggleOpensOnlyWhenInnermostClosedElseCloses() {
        var s = foldParityNested
        s.apply(.toggle, line: 3)
        let deepest = FoldKey(startByte: 25, endByte: 40)
        XCTAssertEqual(s.manual[deepest], true)
        XCTAssertEqual(s.hiddenLines, [4..<5])
        s.apply(.toggle, line: 3)
        XCTAssertEqual(s.manual[deepest], false)
        XCTAssertTrue(s.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/fold.rs::reset_clears_manual_and_enables_without_reveal
    func testResetClearsManualAndEnablesWithoutReveal() {
        var s = foldParityNested
        s.setFoldlevel(0)
        let outer = FoldKey(startByte: 0, endByte: 100)
        s.manual[outer] = false
        s.apply(.reset, line: 3, count: 9)
        XCTAssertTrue(s.enabled)
        XCTAssertTrue(s.manual.isEmpty)
        XCTAssertEqual(s.hiddenLines, [1..<10, 12..<14])
    }

    // core/crates/editor/src/fold.rs::open_at_cursor_reveals_all_enclosing_closed_folds_and_ignores_count
    func testOpenAtCursorRevealsAllEnclosingClosedFoldsAndIgnoresCount() {
        var s = foldParityNested
        s.setFoldlevel(0)
        s.apply(.openAtCursor, line: 3, count: 1)
        XCTAssertEqual(s.manual.count, 3)
        XCTAssertEqual(s.hiddenLines, [12..<14])
        XCTAssertTrue(s.enabled)
    }

    // core/crates/editor/src/fold.rs::reveal_line_opens_only_closed_enclosing_folds
    func testRevealLineOpensOnlyClosedEnclosingFolds() {
        var s = foldParityNested
        s.apply(.close, line: 3, count: 3)
        s.revealLine(3)
        XCTAssertTrue(s.hiddenLines.isEmpty)
        let version = s.version
        s.revealLine(10)
        XCTAssertEqual(s.version, version)
    }

    // core/crates/editor/src/fold.rs::disabled_hides_nothing_and_actions_follow_enable_rules
    func testDisabledHidesNothingAndActionsFollowEnableRules() {
        let closing: [(FoldAction, Int)] = [
            (.close, 3), (.closeRecursive, 3), (.toggle, 3), (.toggleRecursive, 3),
            (.foldMore, 0), (.closeAll, 0), (.update, 3), (.reset, 0),
        ]
        for (action, line) in closing {
            var s = foldParityNested
            s.setEnabled(false)
            XCTAssertTrue(s.hiddenLines.isEmpty)
            s.apply(action, line: line)
            XCTAssertTrue(s.enabled, "\(action) must re-enable foldenable")
        }
        let opening: [(FoldAction, Int)] = [
            (.open, 3), (.openRecursive, 3), (.openAtCursor, 3), (.foldLess, 0), (.openAll, 0),
        ]
        for (action, line) in opening {
            var s = foldParityNested
            s.setEnabled(false)
            s.apply(action, line: line)
            XCTAssertFalse(s.enabled, "\(action) must not change foldenable")
            XCTAssertTrue(s.hiddenLines.isEmpty)
        }
    }

    // core/crates/editor/src/fold.rs::manual_state_is_retained_while_disabled_and_applies_on_reenable
    func testManualStateIsRetainedWhileDisabledAndAppliesOnReenable() {
        var s = foldParityNested
        s.apply(.close, line: 3)
        XCTAssertEqual(s.hiddenLines, [4..<5])
        s.setEnabled(false)
        XCTAssertTrue(s.hiddenLines.isEmpty)
        s.apply(.reset, line: 3)
        XCTAssertTrue(s.manual.isEmpty)
        s.setEnabled(true)
        XCTAssertTrue(s.hiddenLines.isEmpty)

        var s2 = foldParityNested
        s2.setFoldlevel(0)
        s2.setEnabled(false)
        s2.apply(.openRecursive, line: 3)
        XCTAssertTrue(s2.manual.values.allSatisfy { !$0 })
        s2.setEnabled(true)
        XCTAssertEqual(s2.hiddenLines, [12..<14])

        var s3 = foldParityNested
        s3.setFoldlevel(0)
        s3.setEnabled(false)
        s3.apply(.open, line: 3)
        let outer = FoldKey(startByte: 0, endByte: 100)
        XCTAssertEqual(s3.manual[outer], false)
        XCTAssertFalse(s3.enabled)
        s3.setEnabled(true)
        XCTAssertEqual(s3.hiddenLines, [3..<6, 12..<14])

        var s4 = foldParityNested
        s4.apply(.close, line: 3)
        s4.setEnabled(false)
        s4.apply(.open, line: 3)
        XCTAssertFalse(s4.enabled)
        s4.setEnabled(true)
        XCTAssertTrue(s4.hiddenLines.isEmpty)

        var s5 = foldParityNested
        s5.setEnabled(false)
        s5.apply(.close, line: 3)
        XCTAssertTrue(s5.enabled)
        XCTAssertEqual(s5.hiddenLines, [4..<5])
    }

    // core/crates/editor/src/fold.rs::no_ranges_visibility_is_noop_but_global_state_records
    func testNoRangesVisibilityIsNoopButGlobalStateRecords() {
        var s = FoldState()
        for action in [
            FoldAction.close, .open, .toggle, .closeRecursive, .openRecursive,
            .toggleRecursive, .openAtCursor,
        ] {
            s.apply(action, line: 0)
        }
        XCTAssertTrue(s.hiddenLines.isEmpty)
        XCTAssertTrue(s.manual.isEmpty)
        XCTAssertEqual(s.version, 0)
        s.apply(.foldMore, line: 0)
        XCTAssertEqual(s.foldlevel, 98)
        s.apply(.foldLess, line: 0)
        XCTAssertEqual(s.foldlevel, 99)
        s.apply(.closeAll, line: 0)
        XCTAssertEqual(s.foldlevel, 0)
        s.apply(.openAll, line: 0)
        XCTAssertEqual(s.foldlevel, 99)
        s.apply(.reset, line: 0)
        XCTAssertTrue(s.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/fold.rs::adopt_fold_closed_state_intersects_manual_and_clamps_level
    func testAdoptFoldClosedStateIntersectsManualAndClampsLevel() {
        var s = foldParityNested
        let outer = FoldKey(startByte: 0, endByte: 100)
        let stale = FoldKey(startByte: 7, endByte: 8)
        var incoming: [FoldKey: Bool] = [:]
        incoming[outer] = true
        incoming[stale] = true
        s.adoptFoldClosedState(manual: incoming, foldlevel: 500, enabled: false)
        XCTAssertEqual(s.manual.count, 1)
        XCTAssertEqual(s.manual[outer], true)
        XCTAssertEqual(s.foldlevel, FOLD_LEVEL_ALL_OPEN)
        XCTAssertFalse(s.enabled)
        XCTAssertTrue(s.hiddenLines.isEmpty)

        s.adoptFoldClosedState(manual: [:], foldlevel: -3, enabled: true)
        XCTAssertTrue(s.manual.isEmpty)
        XCTAssertEqual(s.foldlevel, 0)
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.hiddenLines, [1..<10, 12..<14])
    }

    // core/crates/editor/src/fold.rs::set_foldlevel_clear_manual_and_clear_behavior
    func testSetFoldlevelClearManualAndClearBehavior() {
        var s = foldParityNested
        s.apply(.close, line: 3)
        s.setFoldlevel(1)
        XCTAssertEqual(s.foldlevel, 1)
        XCTAssertFalse(s.manual.isEmpty)
        s.setFoldlevelClearManual(-10)
        XCTAssertEqual(s.foldlevel, 0)
        XCTAssertTrue(s.manual.isEmpty)

        var s2 = foldParityNested
        s2.setFoldlevel(5)
        s2.setEnabled(false)
        s2.clearRanges()
        XCTAssertTrue(s2.ranges.isEmpty)
        XCTAssertTrue(s2.manual.isEmpty)
        XCTAssertEqual(s2.foldlevel, 5)
        XCTAssertFalse(s2.enabled)
        s2.clear()
        XCTAssertTrue(s2.ranges.isEmpty)
        XCTAssertTrue(s2.manual.isEmpty)
        XCTAssertEqual(s2.foldlevel, FOLD_LEVEL_ALL_OPEN)
        XCTAssertTrue(s2.enabled)
    }

    // core/crates/editor/src/fold.rs::version_bumps_on_effective_changes_only
    func testVersionBumpsOnEffectiveChangesOnly() {
        var s = FoldState()
        XCTAssertEqual(s.version, 0)
        s.setFoldlevel(99)
        s.setEnabled(true)
        XCTAssertEqual(s.version, 0)
        s.setFoldlevel(50)
        XCTAssertEqual(s.version, 1)
        s.setEnabled(false)
        XCTAssertEqual(s.version, 2)
        s.setEnabled(false)
        XCTAssertEqual(s.version, 2)
        s.install([])
        XCTAssertEqual(s.version, 2)
    }

    // core/crates/editor/src/fold.rs::remap_pure_insertion_start_end_and_interior
    func testRemapPureInsertionStartEndAndInterior() {
        let text = "aa\nbb\ncc\ndd\n"
        let a = 3
        let inserted = "X\n"
        let newText = String(text.prefix(a)) + inserted + String(text.dropFirst(a))
        let lineDelta = 1
        var s = foldParityState([foldParityMakeFold(text, 3, 8)])
        s.remapEdit(replacedBytes: a..<a, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        var fold = s.ranges[0]
        XCTAssertEqual(fold.key.startByte, a + inserted.utf8.count)
        XCTAssertEqual(fold.key.endByte, 8 + inserted.utf8.count)
        XCTAssertEqual(fold.startRow, 2)
        XCTAssertEqual(fold.endRow, 3)

        var s2 = foldParityState([foldParityMakeFold(text, 0, 3)])
        s2.remapEdit(replacedBytes: a..<a, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        fold = s2.ranges[0]
        XCTAssertEqual(fold.key.startByte, 0)
        XCTAssertEqual(fold.key.endByte, a + inserted.utf8.count)
        XCTAssertEqual(fold.startRow, 0)
        XCTAssertEqual(fold.endRow, 2)

        var s3 = foldParityState([foldParityFR(0, 2, 0, 1)])
        s3.remapEdit(replacedBytes: a..<a, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        fold = s3.ranges[0]
        XCTAssertEqual(fold.key.startByte, 0)
        XCTAssertEqual(fold.key.endByte, 2)
        XCTAssertEqual(fold.startRow, 0)
        XCTAssertEqual(fold.endRow, 1)

        var s4 = foldParityState([foldParityMakeFold(text, 6, 11)])
        s4.remapEdit(replacedBytes: a..<a, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        fold = s4.ranges[0]
        XCTAssertEqual(fold.key.startByte, 6 + inserted.utf8.count)
        XCTAssertEqual(fold.key.endByte, 11 + inserted.utf8.count)
        XCTAssertEqual(fold.startRow, 3)
        XCTAssertEqual(fold.endRow, 4)
    }

    // core/crates/editor/src/fold.rs::remap_replacement_boundaries_and_interior_affinity
    func testRemapReplacementBoundariesAndInteriorAffinity() {
        let text = "aaaa\nbbbb\ncccc\ndddd\n"
        let a = 5
        let b = 9
        let inserted = "ZZ"
        let prefix = String(text.prefix(a))
        let suffix = String(text.dropFirst(b))
        let newText = prefix + inserted + suffix
        let lineDelta = 0
        let oldBytes = Array(text.utf8)

        var s = foldParityState([foldParityMakeFold(text, a, 14)])
        _ = oldBytes
        s.remapEdit(replacedBytes: a..<b, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        var fold = s.ranges[0]
        XCTAssertEqual(fold.key.startByte, a)
        XCTAssertEqual(fold.key.endByte, 14 - (b - a) + inserted.utf8.count)

        var s2 = foldParityState([foldParityMakeFold(text, 0, a)])
        s2.remapEdit(replacedBytes: a..<b, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        XCTAssertEqual(s2.ranges[0].key.endByte, a)

        var s3 = foldParityState([foldParityMakeFold(text, b, 14)])
        s3.remapEdit(replacedBytes: a..<b, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        XCTAssertEqual(s3.ranges[0].key.startByte, a + inserted.utf8.count)

        var s4 = foldParityState([foldParityMakeFold(text, 0, b)])
        s4.remapEdit(replacedBytes: a..<b, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        XCTAssertEqual(s4.ranges[0].key.endByte, a + inserted.utf8.count)

        var s5 = foldParityState([foldParityFR(6, 8, 1, 2)])
        s5.remapEdit(replacedBytes: a..<b, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        fold = s5.ranges[0]
        XCTAssertEqual(fold.key.startByte, a)
        XCTAssertEqual(fold.key.endByte, a + inserted.utf8.count)
        XCTAssertEqual(fold.startRow, 1)
        XCTAssertEqual(fold.endRow, 1)

        var s6 = foldParityState([foldParityMakeFold(text, 0, 14)])
        s6.remapEdit(replacedBytes: a..<b, newByteLen: inserted.utf8.count, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        fold = s6.ranges[0]
        XCTAssertEqual(fold.key.startByte, 0)
        XCTAssertEqual(fold.key.endByte, 14 - (b - a) + inserted.utf8.count)
    }

    // core/crates/editor/src/fold.rs::remap_delete_whole_fold_collapses_to_empty_key_and_reconciles_away
    func testRemapDeleteWholeFoldCollapsesToEmptyKeyAndReconcilesAway() {
        let text = "aaaa\nbbbb\ncccc\ndddd\n"
        let a = 5
        let b = 14
        let newText = String(text.prefix(a)) + String(text.dropFirst(b))
        let lineDelta = -1
        var s = foldParityState([foldParityMakeFold(text, a, b)])
        s.apply(.close, line: 1)
        s.remapEdit(replacedBytes: a..<b, newByteLen: 0, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        let deleted = s.ranges[0]
        XCTAssertEqual(deleted.key.startByte, a)
        XCTAssertEqual(deleted.key.endByte, a)
        XCTAssertEqual(deleted.startRow, 1)
        XCTAssertEqual(deleted.endRow, 1)
        XCTAssertTrue(s.hiddenLines.isEmpty)
        XCTAssertEqual(s.manual.count, 1)
        s.install([])
        XCTAssertTrue(s.ranges.isEmpty)
        XCTAssertTrue(s.manual.isEmpty)
        XCTAssertTrue(s.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/fold.rs::remap_shifts_rows_for_folds_after_and_recomputes_intersecting
    func testRemapShiftsRowsForFoldsAfterAndRecomputesIntersecting() {
        let text = "l0\nl1\nl2\nl3\nl4\n"
        let a = 3
        let b = 5
        let newText = String(text.prefix(a)) + "l1a\nl1b" + String(text.dropFirst(b))
        let insertedLen = 8
        let lineDelta = 1
        var s = foldParityState([
            foldParityMakeFold(text, 0, b),
            foldParityMakeFold(text, b + 1, 12),
        ])
        s.remapEdit(replacedBytes: a..<b, newByteLen: insertedLen, lineDelta: lineDelta) {
            foldParityLineOfAscii(newText, $0)
        }
        let folds = s.ranges
        XCTAssertEqual(folds.count, 2)
        XCTAssertEqual(folds[0].key.startByte, 0)
        XCTAssertEqual(folds[0].key.endByte, a + insertedLen)
        XCTAssertEqual(folds[0].startRow, 0)
        XCTAssertEqual(folds[0].endRow, foldParityLineOfAscii(newText, a + insertedLen))
        let byteDelta = insertedLen - (b - a)
        XCTAssertEqual(folds[1].key.startByte, (b + 1) + byteDelta)
        XCTAssertEqual(folds[1].key.endByte, 12 + byteDelta)
        XCTAssertEqual(folds[1].startRow, 3)
        XCTAssertEqual(folds[1].endRow, 5)
    }

    // core/crates/editor/src/fold.rs::remap_maps_manual_keys_with_same_affinity
    func testRemapMapsManualKeysWithSameAffinity() {
        var s = foldParityState([foldParityFR(5, 15, 1, 3)])
        s.apply(.close, line: 2)
        let oldKey = FoldKey(startByte: 5, endByte: 15)
        XCTAssertEqual(s.manual.keys.first, oldKey)
        s.remapEdit(replacedBytes: 5..<5, newByteLen: 2, lineDelta: 0) { $0 / 5 }
        let newKey = FoldKey(startByte: 7, endByte: 17)
        XCTAssertEqual(s.manual.keys.first, newKey)
        XCTAssertEqual(s.manual[newKey], true)
        XCTAssertEqual(s.ranges[0].key, newKey)
    }

    // core/crates/editor/src/fold.rs::install_always_yields_laminar_sorted_leveled_folds
    func testInstallAlwaysYieldsLaminarSortedLeveledFolds() {
        var rng = SplitMix64(seed: 0x1A57_A11F_01D5)
        for _ in 0..<64 {
            let rawCount = Int(rng.next() % 41)
            var ranges: [FoldRange] = []
            for _ in 0..<rawCount {
                ranges.append(
                    foldParityFR(
                        Int(rng.next() % 500), Int(rng.next() % 500),
                        Int(rng.next() % 50), Int(rng.next() % 60)))
            }
            let closeLine = Int(rng.next() % 60)
            let count = Int(rng.next() % 5)
            var state = FoldState()
            state.install(ranges)
            assertFoldInstallInvariants(state)
            state.setFoldlevel(0)
            state.setEnabled(true)
            assertFoldInstallInvariants(state)
            state.apply(.close, line: closeLine, count: count == 0 ? nil : count)
            assertFoldInstallInvariants(state)
            state.apply(.openAtCursor, line: closeLine, count: nil)
            assertFoldInstallInvariants(state)
            state.setEnabled(false)
            XCTAssertTrue(state.hiddenLines.isEmpty)
            state.setEnabled(true)
            assertFoldInstallInvariants(state)
        }
    }

    private func assertFoldInstallInvariants(_ state: FoldState) {
        let ranges = state.ranges
        for fold in ranges {
            XCTAssertLessThan(fold.key.startByte, fold.key.endByte)
            XCTAssertGreaterThan(fold.endRow, fold.startRow)
            XCTAssertGreaterThanOrEqual(fold.level, 1)
            XCTAssertLessThanOrEqual(fold.level, UInt32(FOLD_LEVEL_ALL_OPEN))
        }
        for i in 1..<max(ranges.count, 1) {
            let a = ranges[i - 1]
            let b = ranges[i]
            let ordered =
                a.key.startByte < b.key.startByte
                || (a.key.startByte == b.key.startByte && a.key.endByte >= b.key.endByte)
            XCTAssertTrue(ordered)
            XCTAssertNotEqual(a.key, b.key, "no duplicate keys")
        }
        for i in 0..<ranges.count {
            for j in (i + 1)..<ranges.count {
                let a = ranges[i].key
                let b = ranges[j].key
                let disjoint = a.endByte <= b.startByte || b.endByte <= a.startByte
                let aContainsB = a.startByte <= b.startByte && b.endByte <= a.endByte
                let bContainsA = b.startByte <= a.startByte && a.endByte <= b.endByte
                XCTAssertTrue(disjoint || aContainsB || bContainsA)
            }
        }
        var stack: [Int] = []
        for fold in ranges {
            while let last = stack.last, fold.key.startByte >= last { stack.removeLast() }
            if let last = stack.last { XCTAssertLessThanOrEqual(fold.key.endByte, last) }
            let expected = UInt32(min(stack.count + 1, Int(FOLD_LEVEL_ALL_OPEN)))
            XCTAssertEqual(fold.level, expected)
            stack.append(fold.key.endByte)
        }
        let hidden = state.hiddenLines
        for r in hidden { XCTAssertLessThan(r.lowerBound, r.upperBound) }
        for i in 1..<max(hidden.count, 1) {
            XCTAssertLessThanOrEqual(hidden[i - 1].upperBound, hidden[i].lowerBound)
        }
    }

    // core/crates/editor/src/fold.rs::arbitrary_actions_keep_hidden_disjoint_and_deterministic
    func testArbitraryActionsKeepHiddenDisjointAndDeterministic() {
        let actions: [FoldAction] = [
            .close, .open, .toggle, .closeRecursive, .openRecursive, .toggleRecursive,
            .openAtCursor, .update, .reset, .foldMore, .foldLess, .closeAll, .openAll,
        ]
        var rng = SplitMix64(seed: 0xA2B1_7A41_7C71_0E5)
        for _ in 0..<64 {
            let rawCount = Int(rng.next() % 21)
            var ranges: [FoldRange] = []
            for _ in 0..<rawCount {
                ranges.append(
                    foldParityFR(
                        Int(rng.next() % 500), Int(rng.next() % 500),
                        Int(rng.next() % 50), Int(rng.next() % 60)))
            }
            let actionCount = Int(rng.next() % 31)
            var ops: [(FoldAction, Int, Int)] = []
            for _ in 0..<actionCount {
                ops.append(
                    (
                        actions[Int(rng.next() % UInt64(actions.count))],
                        Int(rng.next() % 50), Int(rng.next() % 4)
                    ))
            }
            var state = FoldState()
            state.install(ranges)
            for (action, line, count) in ops {
                state.apply(action, line: line, count: count == 0 ? nil : count)
                let hidden = state.hiddenLines
                for r in hidden { XCTAssertLessThan(r.lowerBound, r.upperBound) }
                for i in 1..<max(hidden.count, 1) {
                    XCTAssertLessThanOrEqual(hidden[i - 1].upperBound, hidden[i].lowerBound)
                }
                if !state.enabled { XCTAssertTrue(hidden.isEmpty) }
            }
        }
    }

    // core/crates/editor/src/fold.rs::remap_matches_independent_model_on_ascii
    func testRemapMatchesIndependentModelOnAscii() {
        var rng = SplitMix64(seed: 0x4E4D_4150_4245_4C5)
        let insertAlphabet: [Character] = Array("abcdefghijklmnopqrstuvwxyz\n")
        for _ in 0..<64 {
            let lineCount = 1 + Int(rng.next() % 6)
            var lines: [String] = []
            for _ in 0..<lineCount {
                let len = 1 + Int(rng.next() % 8)
                var line = ""
                for _ in 0..<len {
                    let c = insertAlphabet[Int(rng.next() % 26)]
                    line.append(c)
                }
                lines.append(line)
            }
            let text = lines.joined(separator: "\n") + "\n"
            let editStart = Int(rng.next() % 80)
            let editEnd = Int(rng.next() % 80)
            let insertedCount = Int(rng.next() % 7)
            var inserted = ""
            for _ in 0..<insertedCount {
                inserted.append(insertAlphabet[Int(rng.next() % UInt64(insertAlphabet.count))])
            }
            let rawFoldCount = Int(rng.next() % 9)
            var rawFolds: [(Int, Int)] = []
            for _ in 0..<rawFoldCount {
                rawFolds.append((Int(rng.next() % 80), Int(rng.next() % 80)))
            }
            let manualBit = rng.next() % 2 == 1
            let len = text.utf8.count
            var a = min(editStart, len)
            var b = min(editEnd, len)
            if a > b { swap(&a, &b) }
            let oldBytes = Array(text.utf8)
            let newText =
                String(decoding: oldBytes[..<a], as: UTF8.self) + inserted
                + String(decoding: oldBytes[b...], as: UTF8.self)
            let removedNewlines = oldBytes[a..<b].filter { $0 == 0x0A }.count
            let insertedNewlines = inserted.utf8.filter { $0 == 0x0A }.count
            let lineDelta = insertedNewlines - removedNewlines
            func oldLine(_ byte: Int) -> Int { foldParityLineOfAscii(text, byte) }
            func newLine(_ byte: Int) -> Int { foldParityLineOfAscii(newText, byte) }
            var ranges: [FoldRange] = []
            for (s0, e0) in rawFolds {
                let s = min(s0, len)
                let e = min(e0, len)
                if s >= e { continue }
                let f = foldParityFR(s, e, oldLine(s), oldLine(e))
                if f.endRow > f.startRow { ranges.append(f) }
            }
            var state = FoldState()
            state.install(ranges)
            if let fold = state.ranges.first {
                if manualBit {
                    state.apply(.close, line: fold.startRow)
                } else {
                    state.apply(.open, line: fold.startRow)
                }
            }
            let oldRanges = state.ranges
            let oldManual = state.manual
            state.remapEdit(
                replacedBytes: a..<b, newByteLen: inserted.utf8.count,
                lineDelta: lineDelta
            ) { newLine($0) }

            func refStart(_ p: Int) -> Int {
                if p < a { return p }
                if p == a { return a == b ? a + inserted.utf8.count : a }
                if p < b { return a }
                if p == b { return a + inserted.utf8.count }
                return p - (b - a) + inserted.utf8.count
            }
            func refEnd(_ p: Int) -> Int {
                if p < a { return p }
                if p == a { return a == b ? a + inserted.utf8.count : a }
                if p <= b { return a + inserted.utf8.count }
                return p - (b - a) + inserted.utf8.count
            }
            let expectedRanges: [InstalledFold] = oldRanges.map { fold in
                let startByte = refStart(fold.key.startByte)
                let endByte = refEnd(fold.key.endByte)
                return InstalledFold(
                    key: FoldKey(startByte: startByte, endByte: endByte),
                    startRow: newLine(startByte), endRow: newLine(endByte), level: fold.level)
            }
            XCTAssertEqual(state.ranges, expectedRanges)
            var expectedManual: [FoldKey: Bool] = [:]
            for (key, closed) in oldManual {
                expectedManual[
                    FoldKey(
                        startByte: refStart(key.startByte),
                        endByte: refEnd(key.endByte))] = closed
            }
            XCTAssertEqual(state.manual, expectedManual)
            let hidden = state.hiddenLines
            for r in hidden { XCTAssertLessThan(r.lowerBound, r.upperBound) }
            for i in 1..<max(hidden.count, 1) {
                XCTAssertLessThanOrEqual(hidden[i - 1].upperBound, hidden[i].lowerBound)
            }
        }
    }
}
