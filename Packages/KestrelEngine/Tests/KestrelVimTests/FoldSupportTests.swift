// Ports of fold motion/operator/visual tests from core/crates/vim/src/
// motion.rs, operator.rs, visual.rs and state.rs fold_* feed tests.
import XCTest

@testable import KestrelVim

final class FoldSupportTests: XCTestCase {
    private func withFolds(_ text: String, _ folds: [(Int, Int)], closed: Bool) -> VimState {
        let s = VimState(text)
        _ = s.setFoldRows(folds, closed: closed)
        return s
    }

    private func lineOff(_ text: String, _ line: Int) -> Int {
        let scalars = Array(text.unicodeScalars)
        var cur = 0
        var lineNo = 0
        if line == 0 { return 0 }
        for (i, sc) in scalars.enumerated() where sc == "\n" {
            lineNo += 1
            cur = i + 1
            if lineNo == line { return cur }
        }
        return scalars.count
    }

    private func lineOfCursor(_ s: VimState) -> Int {
        lineOf(s.chars, s.cursor)
    }

    private func foldedApply(
        _ text: String, _ cursor: Int, _ keys: String,
        _ hidden: [Range<Int>]
    ) -> Int? {
        let spec = parseMotion(keys)!
        var ctx = MotionContext()
        ctx.hiddenLines = hidden
        return applyMotion(text, cursor, spec, &ctx)
    }

    // core/crates/vim/src/motion.rs::tests::fold_motion_class_table_and_opens_folds_on_land
    func testFoldMotionClassTable() {
        XCTAssertTrue(opensFoldsOnLand(.markToLine("a")))
        XCTAssertTrue(opensFoldsOnLand(.markToExact("a")))
        XCTAssertTrue(opensFoldsOnLand(.percent))
        for motion in [
            Motion.down, .up, .wordForward, .wordBackward,
            .firstLine, .lastLine, .paragraphForward, .lineEnd,
        ] {
            XCTAssertFalse(opensFoldsOnLand(motion), "\(motion)")
        }
    }

    // core/crates/vim/src/motion.rs::tests::fold_visible_line_stepping_and_counts
    func testFoldVisibleLineSteppingAndCounts() {
        let text = (0..<10).map { "l\($0)" }.joined(separator: "\n")
        XCTAssertEqual(text.count, 29)
        let hidden = [2..<4, 5..<7]
        XCTAssertEqual(foldedApply(text, 0, "j", hidden), 3)
        XCTAssertEqual(foldedApply(text, 3, "j", hidden), 12)
        XCTAssertEqual(foldedApply(text, 12, "j", hidden), 21)
        XCTAssertEqual(foldedApply(text, 21, "k", hidden), 12)
        XCTAssertEqual(foldedApply(text, 12, "k", hidden), 3)
        XCTAssertEqual(foldedApply(text, 0, "3j", hidden), 21)
        XCTAssertEqual(foldedApply(text, 0, "2$", hidden), 4)
        XCTAssertEqual(foldedApply(text, 0, "3+", hidden), 21)
        XCTAssertEqual(foldedApply(text, 21, "2-", hidden), 3)
        XCTAssertEqual(foldedApply(text, 0, "3_", hidden), 12)
        let eofFold = "a\nb\nc\nd\ne\nf"
        let hiddenEof = [3..<6]
        XCTAssertEqual(foldedApply(eofFold, 0, "G", hiddenEof), 4)
    }

    // core/crates/vim/src/motion.rs::tests::fold_screen_motions_walk_visible_lines
    func testFoldScreenMotions() {
        let text = (0..<10).map { "x\($0)" }.joined(separator: "\n")
        let hidden = [2..<4]
        var ctx = MotionContext()
        ctx.viewportTop = 0
        ctx.pageLines = 5
        ctx.hiddenLines = hidden
        let top = parseMotion("H")!
        let mid = parseMotion("M")!
        let bottom = parseMotion("L")!
        XCTAssertEqual(applyMotion(text, 0, top, &ctx), 0)
        XCTAssertEqual(applyMotion(text, 0, mid, &ctx), 12)
        XCTAssertEqual(applyMotion(text, 0, bottom, &ctx), 18)
        let top2 = parseMotion("2H")!
        let bottom2 = parseMotion("2L")!
        XCTAssertEqual(applyMotion(text, 0, top2, &ctx), 3)
        XCTAssertEqual(applyMotion(text, 0, bottom2, &ctx), 15)
    }

    // core/crates/vim/src/motion.rs::tests::fold_gg_and_counted_g_snap_class_c
    func testFoldGgAndCountedG() {
        let text = (0..<10).map { "x\($0)" }.joined(separator: "\n")
        let hidden = [2..<4]
        XCTAssertEqual(foldedApply(text, 27, "3gg", hidden), 3)
        XCTAssertEqual(foldedApply(text, 0, "3G", hidden), 3)
        XCTAssertEqual(foldedApply(text, 0, "7G", hidden), 18)
        XCTAssertEqual(foldedApply(text, 27, "gg", hidden), 0)
        XCTAssertEqual(foldedApply(text, 0, "G", hidden), 27)
    }

    // core/crates/vim/src/motion.rs::tests::fold_word_motions_cross_closed_headers
    func testFoldWordMotions() {
        let text = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let hidden = [2..<4]
        XCTAssertEqual(foldedApply(text, 10, "w", hidden), 45)
        XCTAssertEqual(foldedApply(text, 10, "W", hidden), 45)
        XCTAssertEqual(foldedApply(text, 10, "e", hidden), 49)
        XCTAssertEqual(foldedApply(text, 10, "E", hidden), 49)
        XCTAssertEqual(foldedApply(text, 10, "b", hidden), 6)
        XCTAssertEqual(foldedApply(text, 10, "B", hidden), 6)
        XCTAssertEqual(foldedApply(text, 10, "ge", hidden), 8)
        XCTAssertEqual(foldedApply(text, 10, "gE", hidden), 8)
        XCTAssertEqual(foldedApply(text, 6, "w", hidden), 10)
        XCTAssertEqual(foldedApply(text, 0, "e", hidden), 4)
        XCTAssertEqual(foldedApply(text, 4, "e", hidden), 8)
        XCTAssertEqual(foldedApply(text, 45, "b", hidden), 10)
        XCTAssertEqual(foldedApply(text, 45, "B", hidden), 10)
    }

    // core/crates/vim/src/motion.rs::tests::fold_class_b_motions_return_logical_hidden_target
    func testFoldClassBMotions() {
        let text = "x(a\nHEADER\nhidden )\ny"
        let hidden = [2..<3]
        var ctx = MotionContext()
        ctx.hiddenLines = hidden
        let pct = parseMotion("%")!
        XCTAssertEqual(applyMotion(text, 1, pct, &ctx), 18)
        let pct60 = parseMotion("60%")!
        XCTAssertEqual(applyMotion(text, 0, pct60, &ctx), 11)
        ctx.marks["a"] = (2, 7)
        let mark = parseMotion("`a")!
        XCTAssertEqual(applyMotion(text, 0, mark, &ctx), 18)
    }

    // core/crates/vim/src/motion.rs::tests::fold_class_c_paragraph_snaps_to_header
    func testFoldClassCParagraph() {
        let text = "alpha\nHEADER\n\ntail"
        let hidden = [2..<3]
        var ctx = MotionContext()
        ctx.hiddenLines = hidden
        let para = parseMotion("}")!
        XCTAssertEqual(applyMotion(text, 0, para, &ctx), 6)
        var plain = MotionContext()
        XCTAssertEqual(applyMotion(text, 0, para, &plain), 13)
    }

    // core/crates/vim/src/operator.rs::tests::expand_range_over_folds_covers_touched_closed_folds
    func testExpandRangeOverFolds() {
        let text = "HEADER\nhidden\ntail"
        let hidden = [1..<2]
        let chars = toChars(text)
        let range = OpRange(start: 0, end: 1, kind: .charwise)
        let expanded = expandRangeOverFolds(chars, range, hidden)
        XCTAssertEqual(expanded.kind, .linewise)
        XCTAssertEqual(expanded.start, 0)
        XCTAssertEqual(expanded.end, 13)
        XCTAssertEqual(expandRangeOverFolds(chars, range, []), range)
        let tail = OpRange(start: 14, end: 15, kind: .charwise)
        XCTAssertEqual(expandRangeOverFolds(chars, tail, hidden), tail)
    }

    // core/crates/vim/src/operator.rs::tests::motion_range_expands_over_folds_and_empty_matches_plain
    func testMotionRangeExpandsOverFolds() {
        let text = "HEADER\nhidden\ntail"
        let hidden = [1..<2]
        let spec = parseMotion("l")!
        var ctx = MotionContext()
        ctx.hiddenLines = hidden
        let range = rangeForMotion(toChars(text), 0, spec, &ctx)!
        XCTAssertEqual(range.kind, .linewise)
        var ctx2 = MotionContext()
        ctx2.hiddenLines = hidden
        let out = applyOperatorMotion(text, 0, .delete, spec, &ctx2, 4)!
        XCTAssertEqual(out.text, "tail")
        var plain = MotionContext()
        var empty = MotionContext()
        empty.hiddenLines = []
        let spec2 = MotionSpec(motion: .down, count: 1)
        XCTAssertEqual(
            rangeForMotion(toChars(text), 0, spec2, &plain),
            rangeForMotion(toChars(text), 0, spec2, &empty))
    }

    // core/crates/vim/src/visual.rs::tests::expand_visual_selection_over_folds_and_block_span
    func testExpandVisualSelectionOverFolds() {
        let text = "HEADER\nhidden\ntail"
        let chars = toChars(text)
        let hidden = [1..<2]
        let sel = VisualState(kind: .char, anchor: 0).selection(chars, 0)
        let expanded = expandVisualSelectionOverFolds(chars, sel, hidden)
        XCTAssertEqual(expanded.kind, .line)
        XCTAssertEqual(expanded.ranges, [0..<13])
        XCTAssertEqual(expandVisualSelectionOverFolds(chars, sel, []), sel)
        XCTAssertEqual(blockSpanHiddenLines(chars, 0, chars.count, hidden), [1])
        XCTAssertEqual(blockSpanHiddenLines(chars, 0, 6, hidden), [])
    }

    // core/crates/vim/src/state.rs::fold_visible_motions_and_counts_via_feed
    func testFoldVisibleMotionsViaFeed() {
        let text = (0..<10).map { "l\($0)" }.joined(separator: "\n")
        var s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("j")
        XCTAssertEqual(lineOfCursor(s), 1)
        s.feed("j")
        XCTAssertEqual(lineOfCursor(s), 4)
        s.feed("j")
        XCTAssertEqual(lineOfCursor(s), 7)
        s.feed("k")
        XCTAssertEqual(lineOfCursor(s), 4)
        s.feed("k")
        XCTAssertEqual(lineOfCursor(s), 1)
        s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("3j")
        XCTAssertEqual(lineOfCursor(s), 7)
        s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("2$")
        XCTAssertEqual(lineOfCursor(s), 1)
        s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("3+")
        XCTAssertEqual(lineOfCursor(s), 7)
        s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("G")
        XCTAssertEqual(lineOfCursor(s), 9)
        s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("3gg")
        XCTAssertEqual(lineOfCursor(s), 1)
        XCTAssertEqual(s.cursor, lineOff(text, 1))
        s = withFolds(text, [(1, 3), (4, 6)], closed: true)
        s.feed("3G")
        XCTAssertEqual(lineOfCursor(s), 1)
        let s2 = withFolds("a\nb\nc\nd\ne\nf", [(2, 5)], closed: true)
        s2.feed("G")
        XCTAssertEqual(lineOfCursor(s2), 2)
    }

    // core/crates/vim/src/state.rs::fold_h_m_l_via_feed
    func testFoldHML() {
        let text = (0..<10).map { "x\($0)" }.joined(separator: "\n")
        let s = withFolds(text, [(1, 3)], closed: true)
        s.setPageLines(5)
        s.setViewportTop(0)
        s.setCursor(lineOff(text, 9))
        s.feed("H")
        XCTAssertEqual(lineOfCursor(s), 0)
        s.setCursor(lineOff(text, 9))
        s.feed("M")
        XCTAssertEqual(lineOfCursor(s), 4)
        s.setCursor(lineOff(text, 0))
        s.feed("L")
        XCTAssertEqual(lineOfCursor(s), 6)
        s.setCursor(lineOff(text, 9))
        s.feed("2H")
        XCTAssertEqual(lineOfCursor(s), 1)
        s.setCursor(lineOff(text, 0))
        s.feed("2L")
        XCTAssertEqual(lineOfCursor(s), 5)
    }

    // core/crates/vim/src/state.rs::fold_word_motions_via_feed
    func testFoldWordMotionsFeed() {
        let text = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let s = withFolds(text, [(1, 3)], closed: true)
        s.setCursor(lineOff(text, 1))
        s.feed("w")
        XCTAssertEqual(s.cursor, lineOff(text, 4))
        s.setCursor(lineOff(text, 1))
        s.feed("e")
        XCTAssertEqual(s.cursor, lineOff(text, 4) + 4)
        s.setCursor(lineOff(text, 1))
        s.feed("b")
        XCTAssertEqual(s.cursor, lineOff(text, 0) + 6)
        s.setCursor(lineOff(text, 4))
        s.feed("b")
        XCTAssertEqual(lineOfCursor(s), 1)
        XCTAssertEqual(s.cursor, lineOff(text, 1))
    }

    // core/crates/vim/src/state.rs::fold_search_n_n_reveal_and_zv
    func testFoldSearchReveal() {
        let text = "start\nHEADER\nhidden alpha\nhidden beta\ntail"
        var s = withFolds(text, [(1, 3)], closed: true)
        s.feed("/hidden<CR>")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s), 2)
        s.feed("2Gzc")
        XCTAssertFalse(s.foldHiddenLines().isEmpty)
        s.feed("n")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s), 2)
        s.feed("2Gzc")
        s.feed("N")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s), 3)
        s = withFolds(text, [(1, 3)], closed: true)
        XCTAssertFalse(s.foldHiddenLines().isEmpty)
        s.setCursor(lineOff(text, 1))
        s.feed("zv")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        s = withFolds(text, [(1, 3)], closed: true)
        s.loadShippedIdeavimrc()
        s.feed("/hidden<CR>")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s), 2)
        s.feed("2Gzc")
        s.feed("n")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
    }

    // core/crates/vim/src/state.rs::fold_percent_marks_and_undo_redo_reveal
    func testFoldPercentMarksUndoRedoReveal() {
        let text = "x(a\nHEADER\nhidden )\ny"
        let s = withFolds(text, [(1, 2)], closed: true)
        s.setCursor(1)
        s.feed("%")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s), 2)
        XCTAssertEqual(s.chars[s.cursor], ")")
        let text2 = "l0\nHEADER\nhidden\nl3"
        let s2 = withFolds(text2, [(1, 2)], closed: true)
        s2.feed("60%")
        XCTAssertTrue(s2.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s2), 2)
        let text3 = "alpha\nHEADER\nhidden mark\ntail"
        let s3 = withFolds(text3, [(1, 2)], closed: false)
        s3.setCursor(lineOff(text3, 2))
        s3.feed("ma")
        s3.feed("gg")
        s3.feed("2Gzc")
        XCTAssertFalse(s3.foldHiddenLines().isEmpty)
        s3.feed("`a")
        XCTAssertTrue(s3.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s3), 2)
        let s4 = withFolds(text3, [(1, 2)], closed: false)
        s4.setCursor(lineOff(text3, 2))
        s4.feed("ma")
        s4.feed("gg2Gzc")
        XCTAssertFalse(s4.foldHiddenLines().isEmpty)
        s4.feed("'a")
        XCTAssertTrue(s4.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s4), 2)
        let text4 = "alpha\nHEADER\nhidden\ntail"
        let s5 = withFolds(text4, [(1, 2)], closed: false)
        s5.setCursor(lineOff(text4, 2))
        s5.feed("iX<Esc>")
        s5.feed("2Gzc")
        XCTAssertFalse(s5.foldHiddenLines().isEmpty)
        s5.feed("u")
        XCTAssertTrue(s5.foldHiddenLines().isEmpty)
        XCTAssertEqual(s5.text, text4)
        XCTAssertEqual(lineOfCursor(s5), 2)
        let s6 = withFolds(text4, [(1, 2)], closed: false)
        s6.setCursor(lineOff(text4, 2))
        s6.feed("iX<Esc>")
        s6.feed("u")
        s6.setCursor(lineOff(text4, 1))
        s6.feed("zc")
        XCTAssertFalse(s6.foldHiddenLines().isEmpty)
        s6.feed("<C-r>")
        XCTAssertTrue(s6.foldHiddenLines().isEmpty)
        XCTAssertEqual(lineOfCursor(s6), 2)
        XCTAssertTrue(s6.text.contains("Xhidden"))
    }

    // core/crates/vim/src/state.rs::fold_ex_goto_snaps_hidden_target_to_header_without_opening
    func testFoldExGotoSnap() {
        let text = "alpha\n  HEADER\nhidden\ntail"
        let s = withFolds(text, [(1, 2)], closed: true)
        s.feed(":3<CR>")
        XCTAssertEqual(lineOfCursor(s), 1)
        XCTAssertEqual(s.cursor, lineOff(text, 1) + 2)
        XCTAssertFalse(s.foldHiddenLines().isEmpty)
    }

    // core/crates/vim/src/state.rs::fold_spanning_operators_expand_to_linewise
    func testFoldSpanningOperators() {
        let folded = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let removed = "above one\nbelow beta\ntail"
        for keys in ["dd", "x", "dl", "dw", "D"] {
            let s = withFolds(folded, [(1, 3)], closed: true)
            s.setCursor(lineOff(folded, 1))
            s.feed(keys)
            XCTAssertEqual(s.text, removed, "operator \(keys)")
            XCTAssertEqual(
                s.registers.get(.unnamed)?.text,
                "HEADER alpha\nhidden one\nhidden two", "register for \(keys)")
        }
        let s = withFolds(folded, [(1, 3)], closed: true)
        s.setCursor(lineOff(folded, 1))
        s.feed("cc<Esc>")
        XCTAssertEqual(s.text, "above one\n\nbelow beta\ntail")
        let s2 = withFolds(folded, [(1, 3)], closed: true)
        s2.setCursor(lineOff(folded, 1))
        s2.feed("yy")
        XCTAssertEqual(s2.text, folded)
        let reg = s2.registers.get(.unnamed)!
        XCTAssertEqual(reg.kind, .linewise)
        XCTAssertEqual(reg.text, "HEADER alpha\nhidden one\nhidden two")
        let s3 = withFolds(folded, [(1, 3)], closed: true)
        s3.setCursor(lineOff(folded, 1))
        s3.feed("dj")
        XCTAssertEqual(s3.text, "above one\ntail")
        let s4 = withFolds(folded, [(1, 3)], closed: true)
        s4.setCursor(lineOff(folded, 0))
        s4.feed("dj")
        XCTAssertEqual(s4.text, "below beta\ntail")
    }

    // core/crates/vim/src/state.rs::fold_visual_line_and_char_operators_expand
    func testFoldVisualOperatorsExpand() {
        let folded = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let s = withFolds(folded, [(1, 3)], closed: true)
        s.setCursor(lineOff(folded, 1))
        s.feed("Vjd")
        XCTAssertEqual(s.text, "above one\ntail")
        let s2 = withFolds(folded, [(1, 3)], closed: true)
        s2.setCursor(lineOff(folded, 0))
        s2.feed("Vjd")
        XCTAssertEqual(s2.text, "below beta\ntail")
        let s3 = withFolds(folded, [(1, 3)], closed: true)
        s3.setCursor(lineOff(folded, 1))
        s3.feed("vd")
        XCTAssertEqual(s3.text, "above one\nbelow beta\ntail")
    }

    // core/crates/vim/src/state.rs::fold_visual_put_replaces_whole_fold
    func testFoldVisualPutReplacesFold() {
        let folded = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let s = withFolds(folded, [(1, 3)], closed: true)
        s.feed("yl")
        s.setCursor(lineOff(folded, 1))
        s.feed("vp")
        XCTAssertFalse(s.text.contains("hidden"), "text was \(s.text)")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        XCTAssertEqual(s.text, "above one\nabelow beta\ntail")
    }

    // core/crates/vim/src/state.rs::fold_visual_block_opens_covering_folds
    func testFoldVisualBlockOpensFolds() {
        let folded = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let s = withFolds(folded, [(1, 3)], closed: true)
        s.setCursor(lineOff(folded, 1))
        s.feed("<C-V>j")
        XCTAssertTrue(s.foldHiddenLines().isEmpty)
        s.feed("ld")
        XCTAssertEqual(
            s.text,
            "above one\nADER alpha\ndden one\ndden two\nlow beta\ntail")
    }

    // core/crates/vim/src/state.rs::fold_scrolloff_zt_zz_zb_and_ctrl_e_y_visible_arithmetic
    func testFoldScrollArithmetic() {
        let text = (0..<10).map { "l\($0)" }.joined(separator: "\n")
        let s = withFolds(text, [(2, 5)], closed: true)
        XCTAssertEqual(s.foldHiddenLines().count, 1)
        XCTAssertEqual(s.foldHiddenLines()[0].count, 3)
        s.setPageLines(5)
        s.options.scrolloff = 2
        s.setViewportTop(0)
        s.setCursor(lineOff(text, 0))
        s.feed("j")
        XCTAssertEqual(s.viewportTopValue(), 0)
        s.feed("j")
        XCTAssertEqual(s.viewportTopValue(), 0)
        s.feed("j")
        XCTAssertEqual(lineOfCursor(s), 6)
        XCTAssertEqual(s.viewportTopValue(), 1)
        s.feed("j")
        XCTAssertEqual(lineOfCursor(s), 7)
        XCTAssertEqual(s.viewportTopValue(), 2)
        s.feed("k")
        XCTAssertEqual(s.viewportTopValue(), 1)
        let s2 = withFolds(text, [(2, 5)], closed: true)
        s2.setPageLines(5)
        s2.options.scrolloff = 0
        s2.setCursor(lineOff(text, 7))
        s2.feed("zt")
        XCTAssertEqual(s2.viewportTopValue(), 7)
        s2.feed("zz")
        XCTAssertEqual(s2.viewportTopValue(), 2)
        s2.feed("zb")
        XCTAssertEqual(s2.viewportTopValue(), 0)
        s2.setCursor(lineOff(text, 6))
        s2.feed("2zt")
        XCTAssertEqual(s2.viewportTopValue(), 2)
        s2.setCursor(lineOff(text, 8))
        s2.feed("2zb")
        XCTAssertEqual(s2.viewportTopValue(), 2)
        let s3 = withFolds(text, [(2, 5)], closed: true)
        s3.setPageLines(5)
        s3.setCursor(lineOff(text, 0))
        s3.feed("<C-e>")
        XCTAssertEqual(s3.viewportTopValue(), 1)
        XCTAssertEqual(lineOfCursor(s3), 1)
        s3.feed("<C-e>")
        XCTAssertEqual(s3.viewportTopValue(), 2)
        XCTAssertEqual(lineOfCursor(s3), 2)
        s3.feed("<C-e>")
        XCTAssertEqual(s3.viewportTopValue(), 6)
        XCTAssertEqual(lineOfCursor(s3), 6)
        s3.feed("<C-y>")
        XCTAssertEqual(s3.viewportTopValue(), 2)
        XCTAssertEqual(lineOfCursor(s3), 6)
    }

    // core/crates/vim/src/state.rs::fold_cursor_clamp_snap_and_viewport_top_normalization
    func testFoldCursorClampSnap() {
        let text = "alpha\nHEADER\nhidden\ntail"
        let s = withFolds(text, [(1, 2)], closed: true)
        s.setCursor(lineOff(text, 2))
        XCTAssertEqual(s.cursor, lineOff(text, 1))
        XCTAssertEqual(lineOfCursor(s), 1)
        s.setViewportTop(2)
        XCTAssertEqual(s.viewportTopValue(), 1)
        let s2 = withFolds(text, [(1, 2)], closed: false)
        s2.setCursor(lineOff(text, 2))
        s2.feed("zc")
        XCTAssertFalse(s2.foldHiddenLines().isEmpty)
        XCTAssertEqual(s2.cursor, lineOff(text, 1))
        XCTAssertEqual(lineOfCursor(s2), 1)
    }

    // core/crates/vim/src/state.rs::fold_empty_hidden_lines_behaves_like_plain_state
    func testFoldEmptyHiddenLinesBehavesPlain() {
        let text = "above one\nHEADER alpha\nhidden one\nhidden two\nbelow beta\ntail"
        let plain = VimState(text)
        let open = withFolds(text, [(1, 3)], closed: false)
        XCTAssertTrue(open.foldHiddenLines().isEmpty)
        for keys in ["j", "j", "k", "dd", "j", "x", "u", "G", "gg", "2w", "D"] {
            plain.feed(keys)
            open.feed(keys)
            XCTAssertEqual(open.text, plain.text, "text after \(keys)")
            XCTAssertEqual(open.cursor, plain.cursor, "cursor after \(keys)")
            XCTAssertEqual(
                open.viewportTopValue(), plain.viewportTopValue(), "viewport after \(keys)")
        }
    }

    // Additive direct hidden-line injection API (item 4): motion stepping and
    // operator expansion over shell-provided hidden ranges.
    func testDirectHiddenFoldLinesAPI() {
        let text = "a\nb\nc\nd\ne"
        let s = VimState(text)
        s.setHiddenFoldLines([2..<4], epoch: 7)
        XCTAssertEqual(s.hiddenFoldLines(), [2..<4])
        s.setCursor(0)
        s.feed("j")
        XCTAssertEqual(lineOf(s.chars, s.cursor), 1)
        s.feed("j")
        XCTAssertEqual(lineOf(s.chars, s.cursor), 4)
        s.feed("k")
        XCTAssertEqual(lineOf(s.chars, s.cursor), 1)
        s.feed("dd")
        XCTAssertEqual(s.text, "a\ne")
        XCTAssertTrue(s.hiddenFoldLines().isEmpty)
    }
}
