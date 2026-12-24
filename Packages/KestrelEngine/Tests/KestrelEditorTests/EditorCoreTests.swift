import KestrelBuffer
import KestrelRender
import KestrelSyntax
import KestrelText
import KestrelTheme
import XCTest

@testable import KestrelEditor

final class EditorCoreTests: XCTestCase {
    private func cursors(_ e: Editor) -> [Int] {
        e.selections.asSlice.map { s in
            XCTAssertEqual(s.anchor, s.head, "expected collapsed cursors")
            return s.head
        }
    }
    private func caretCount(_ frame: EncodedFrame) -> Int {
        frame.primitives.filter {
            if case .caret = $0 { return true }
            return false
        }.count
    }

    // core/crates/editor/src/view.rs::insert_at_every_cursor_is_one_undo_step
    func testInsertAtEveryCursorOneUndoStep() throws {
        let editor = Editor.fromText("a b c")
        var set = SelectionSet()
        for at in [0, 2, 4] { set.add(.cursor(at)) }
        _ = try editor.handle(.setSelections(set))
        let outcome = try editor.handle(.insertText("x"))
        XCTAssertEqual(editor.buffer.text, "xa xb xc")
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(outcome.transaction?.edits.count, 3)
        editor.flushUndoGroup()
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "a b c")
        XCTAssertEqual(cursors(editor), [0, 2, 4])
        XCTAssertFalse(editor.canUndo)
        XCTAssertTrue(editor.canRedo)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "xa xb xc")
        XCTAssertEqual(cursors(editor), [1, 4, 7])
    }

    // view.rs::typing_burst_groups_until_flushed
    func testTypingBurstGroups() throws {
        let editor = Editor.fromText("")
        for ch in ["a", "b", "c"] { _ = try editor.handle(.insertText(ch)) }
        XCTAssertEqual(editor.buffer.text, "abc")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "")
        XCTAssertFalse(editor.canUndo)
        _ = try editor.handle(.redo)
        editor.flushUndoGroup()
        _ = try editor.handle(.insertText("d"))
        editor.flushUndoGroup()
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abc")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "")
    }

    // view.rs::paste_and_newline_are_standalone_steps
    func testPasteAndNewlineStandalone() throws {
        let editor = Editor.fromText("ab")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(1)])))
        _ = try editor.handle(.paste("XY"))
        _ = try editor.handle(.insertNewline)
        XCTAssertEqual(editor.buffer.text, "aXY\nb")
        editor.flushUndoGroup()
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "aXYb")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "ab")
    }

    // view.rs::backspace_and_delete_forward_edit_all_cursors
    func testBackspaceDeleteForwardAllCursors() throws {
        let editor = Editor.fromText("abcd")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(2), .cursor(4)])))
        _ = try editor.handle(.backspace)
        XCTAssertEqual(editor.buffer.text, "ac")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abcd")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0), .cursor(3)])))
        _ = try editor.handle(.deleteForward)
        XCTAssertEqual(editor.buffer.text, "bc")
    }

    // view.rs::noop_edits_are_not_recorded
    func testNoopEditsNotRecorded() throws {
        let editor = Editor.fromText("ab")
        let outcome = try editor.handle(.backspace)
        XCTAssertFalse(outcome.bufferChanged)
        XCTAssertNil(outcome.transaction)
        XCTAssertFalse(editor.canUndo)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertFalse(try editor.handle(.undo).bufferChanged)
        XCTAssertFalse(try editor.handle(.redo).bufferChanged)
    }

    // view.rs::movement_moves_heads_collapses_and_keeps_goal
    func testMovementGoalColumn() throws {
        let editor = Editor.fromText("long line here\nx\nanother line")
        _ = try editor.handle(.setSelections(SelectionSet([Selection(anchor: 0, head: 4)])))
        _ = try editor.handle(.move(.graphemeRight))
        XCTAssertEqual(cursors(editor), [5])
        _ = try editor.handle(.move(.down))
        _ = try editor.handle(.move(.down))
        XCTAssertEqual(cursors(editor), [22])
        _ = try editor.handle(.move(.documentStart))
        XCTAssertEqual(cursors(editor), [0])
    }

    // view.rs::set_selections_clamps_stale_offsets
    func testSetSelectionsClamps() throws {
        let editor = Editor.fromText("abc")
        _ = try editor.handle(.setSelections(SelectionSet([Selection(anchor: 999, head: 500)])))
        XCTAssertEqual(cursors(editor), [3])
        XCTAssertEqual(editor.selections.asSlice[0].anchor, 3)
    }

    // view.rs::undo_after_movement_restores_pre_edit_selections
    func testUndoAfterMovement() throws {
        let editor = Editor.fromText("hello")
        _ = try editor.handle(.insertText("x"))
        XCTAssertEqual(cursors(editor), [1])
        _ = try editor.handle(.move(.documentEnd))
        XCTAssertEqual(cursors(editor), [6])
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "hello")
        XCTAssertEqual(cursors(editor), [0])
    }

    // view.rs::edit_after_undo_branches_instead_of_losing_redo
    func testEditAfterUndoBranches() throws {
        let editor = Editor.fromText("")
        _ = try editor.handle(.paste("a"))
        _ = try editor.handle(.undo)
        _ = try editor.handle(.paste("b"))
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "")
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "b")
    }

    // view.rs::snapshot_is_independent_and_cheap
    func testSnapshotIndependent() throws {
        let editor = Editor.fromText("abc")
        for _ in 0..<10 {
            _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
            _ = try editor.handle(.insertText("x"))
        }
        let snap = editor.snapshot()
        XCTAssertEqual(snap.editLogLen, 0)
        XCTAssertEqual(snap.text, editor.buffer.text)
        _ = try editor.handle(.insertText("y"))
        XCTAssertNotEqual(snap.text, editor.buffer.text)
    }

    // view.rs::find_next_and_prev_move_the_selection_and_wrap
    func testFindNextPrevSelection() throws {
        let editor = Editor.fromText("one two one three one")
        let found = try editor.findNextMatch("one", wrap: false)
        XCTAssertEqual(found?.range, 0..<3)
        XCTAssertEqual(editor.selections.asSlice[0], Selection(anchor: 0, head: 3))
        let found2 = try editor.findNextMatch("one", wrap: false)
        XCTAssertEqual(found2?.range, 8..<11)
        let prev = try editor.findPrevMatch("one", wrap: false)
        XCTAssertEqual(prev?.range, 0..<3)
        XCTAssertNil(try editor.findPrevMatch("one", wrap: false))
        XCTAssertEqual(editor.selections.asSlice[0], Selection(anchor: 0, head: 3))
        let wrapped = try editor.findPrevMatch("one", wrap: true)
        XCTAssertEqual(wrapped?.range, 18..<21)
        let nextWrapped = try editor.findNextMatch("one", wrap: true)
        XCTAssertEqual(nextWrapped?.range, 0..<3)
        XCTAssertNil(try editor.findNextMatch("four", wrap: true))
    }

    // view.rs::find_match_count_honours_case_whole_word_and_regex_flags
    func testFindMatchCount() throws {
        let editor = Editor.fromText("Cat cat scatter CAT")
        XCTAssertEqual(try editor.findMatchCount("cat", .default), 2)
        XCTAssertEqual(try editor.findMatchCount("cat", .default.withCaseSensitive(false)), 4)
        XCTAssertEqual(
            try editor.findMatchCount("cat", .default.withCaseSensitive(false).withWholeWord(true)),
            3)
        XCTAssertEqual(
            try editor.findMatchCount("c.t", .default.withCaseSensitive(false).withRegex(true)), 4)
        XCTAssertEqual(try editor.findMatchCount("dog", .default.withCaseSensitive(false)), 0)
    }

    // view.rs::replace_next_match_is_one_undo_step_restoring_selections
    func testReplaceNextMatchUndo() throws {
        let editor = Editor.fromText("hello world hello")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(6)])))
        XCTAssertEqual(try editor.replaceNextMatch("hello", .default, "hi", wrap: false), 1)
        XCTAssertEqual(editor.buffer.text, "hello world hi")
        XCTAssertEqual(cursors(editor), [14])
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "hello world hello")
        XCTAssertEqual(cursors(editor), [6])
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        XCTAssertEqual(try editor.replaceNextMatch("hello", .default, "hi", wrap: true), 1)
        XCTAssertEqual(editor.buffer.text, "hi world hello")
        XCTAssertEqual(cursors(editor), [2])
    }

    // view.rs::replace_all_matches_is_one_undo_step_with_regex_expansion
    func testReplaceAllMatchesRegexUndo() throws {
        let editor = Editor.fromText("k1 = v22; k3 = v4;")
        let opts = FindOptions.default.withRegex(true)
        XCTAssertEqual(try editor.replaceAllMatches("([a-z])([0-9]+)", opts, "$2$1"), 4)
        XCTAssertEqual(editor.buffer.text, "1k = 22v; 3k = 4v;")
        XCTAssertEqual(cursors(editor), [2, 8, 12, 17])
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "k1 = v22; k3 = v4;")
        XCTAssertEqual(cursors(editor), [0])
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "1k = 22v; 3k = 4v;")
    }

    // view.rs::apply_replace_range_is_one_transaction_restoring_selections
    func testApplyReplaceRange() throws {
        let editor = Editor.fromText("hello world")
        let after = SelectionSet([.cursor(0)])
        let outcome = try editor.applyReplaceRange(
            0..<6, "bye ", selectionsAfter: after, groupableTyping: false)
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "bye world")
        editor.flushUndoGroup()
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "hello world")
        XCTAssertEqual(cursors(editor), [0])
        XCTAssertThrowsError(
            try editor.applyReplaceRange(
                50..<60, "x", selectionsAfter: after, groupableTyping: false))
        XCTAssertEqual(editor.buffer.text, "hello world")
    }

    // dirty.rs tests adapted to Editor
    // core/crates/editor/src/dirty.rs::fresh_editor_is_clean_and_edits_make_it_dirty
    // core/crates/editor/src/dirty.rs::mark_saved_cleans_and_later_edits_dirty_again
    func testDirtyTrackingAndExternalChange() throws {
        let editor = Editor.fromText("hello")
        XCTAssertFalse(editor.isDirty)
        _ = try editor.handle(.paste("!"))
        XCTAssertTrue(editor.isDirty)
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
        _ = try editor.handle(.paste("?"))
        XCTAssertTrue(editor.isDirty)
        let e2 = Editor.fromText("ab")
        _ = try e2.handle(.setSelections(SelectionSet([.cursor(e2.buffer.lenChars)])))
        _ = try e2.handle(.paste("c"))
        e2.markSaved()
        _ = try e2.handle(.setSelections(SelectionSet([.cursor(e2.buffer.lenChars)])))
        _ = try e2.handle(.paste("d"))
        XCTAssertTrue(e2.isDirty)
        _ = try e2.handle(.undo)
        XCTAssertEqual(e2.buffer.text, "abc")
        XCTAssertFalse(e2.isDirty)
        _ = try e2.handle(.redo)
        XCTAssertTrue(e2.isDirty)
        // external classification
        let e3 = Editor.fromText("abc")
        XCTAssertEqual(e3.checkExternalChange(diskBytes: Array("abc".utf8)), .unchanged)
        XCTAssertEqual(e3.checkExternalChange(diskBytes: Array("abc!".utf8)), .externalOnly)
        XCTAssertEqual(e3.checkExternalChange(diskBytes: nil), .deleted)
        let e4 = Editor.fromText("abc")
        _ = try e4.handle(.setSelections(SelectionSet([.cursor(e4.buffer.lenChars)])))
        _ = try e4.handle(.paste("x"))
        XCTAssertEqual(e4.checkExternalChange(diskBytes: Array("abc".utf8)), .localOnly)
        XCTAssertEqual(e4.checkExternalChange(diskBytes: Array("abc!".utf8)), .conflict)
        XCTAssertEqual(e4.checkExternalChange(diskBytes: Array("abcx".utf8)), .unchanged)
    }

    // view.rs::reseed_clamps_selections_resets_undo_and_keeps_indent_language
    func testReseed() throws {
        let editor = Editor.fromText("hello world")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(8)])))
        XCTAssertTrue(editor.reseed(Buffer.fromText("hi")))
        XCTAssertEqual(editor.buffer.text, "hi")
        XCTAssertEqual(editor.selections.asSlice[0].head, 2)
        XCTAssertFalse(editor.isDirty)
        XCTAssertFalse(editor.reseed(Buffer.fromText("hi")))
    }

    // frame.rs::frame_contains_text_gutter_and_caret
    func testFrameContainsTextGutterCaret() throws {
        let editor = Editor.fromText("fn main() {}\nsecond\n")
        let frame = editor.frame(Viewport(0, 2, 400))
        let blob = try encode(frame)
        XCTAssertEqual(try decode(blob), frame)
        guard case .rect(let x, let y, let w, let h, let rgba) = frame.primitives.first else {
            return XCTFail()
        }
        XCTAssertEqual(rgba, FrameTheme.default.background)
        XCTAssertEqual(x, 0)
        XCTAssertEqual(y, 0)
        XCTAssertEqual(w, 400)
        XCTAssertEqual(
            h, 2 * editor.shaper.fontMetrics(FontKey.monospace(), size: editor.fontSize).lineHeight)
        let runs = frame.primitives.filter {
            if case .glyphRun = $0 { return true }
            return false
        }.count
        XCTAssertGreaterThanOrEqual(runs, 2)
        let numberIds: [UInt32] = frame.primitives.compactMap { p in
            guard case .glyphRun(_, _, let rgba, let glyphs) = p,
                rgba == FrameTheme.default.gutterForeground
            else { return nil }
            return glyphs.first?.glyphID
        }
        XCTAssertEqual(numberIds, [UInt32(UInt8(ascii: "1")), UInt32(UInt8(ascii: "2"))])
        XCTAssertEqual(caretCount(frame), 1)
        if case .caret(let x, let y, _, _) = frame.primitives.last! {
            XCTAssertEqual(x, editor.gutterWidth, accuracy: 1e-4)
            XCTAssertEqual(y, 0)
        } else {
            XCTFail("expected caret")
        }
    }

    // frame.rs::relative_line_numbers_render_distances_from_cursor_line
    func testRelativeLineNumbers() throws {
        let editor = Editor.fromText("l1\nl2\nl3\nl4")
        func gutterTexts() -> [String] {
            let frame = editor.frame(Viewport(0, 4, 400))
            return frame.primitives.compactMap { p in
                guard case .glyphRun(_, _, let rgba, let glyphs) = p,
                    rgba == FrameTheme.default.gutterForeground
                else { return nil }
                return String(
                    glyphs.compactMap { g in Unicode.Scalar(g.glyphID).map { Character($0) } })
            }
        }
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(4)])))
        XCTAssertEqual(gutterTexts(), ["1", "2", "3", "4"])
        editor.setRelativeLineNumbers(true)
        XCTAssertEqual(gutterTexts(), ["1", "2", "1", "2"])
        editor.setAbsoluteLineNumbers(false)
        XCTAssertEqual(gutterTexts(), ["1", "0", "1", "2"])
        editor.setShowGutter(false)
        XCTAssertTrue(gutterTexts().isEmpty)
        XCTAssertEqual(editor.gutterWidth, 0)
    }

    // frame.rs::only_visible_lines_are_shaped_on_a_huge_file
    func testOnlyVisibleLinesShaped() {
        var text = ""
        for i in 0..<100_000 { text += "    let value_\(i) = compute(input, 42);\n" }
        let editor = Editor.fromText(text)
        let before = editor.layoutCacheStats
        let frame = editor.frame(Viewport(50_000, 60, 800))
        let after = editor.layoutCacheStats
        let misses = after.misses - before.misses
        XCTAssertLessThanOrEqual(misses, 130)
        XCTAssertGreaterThanOrEqual(misses, 60)
        XCTAssertFalse(frame.primitives.isEmpty)
        let misses2 = editor.layoutCacheStats.misses
        _ = editor.frame(Viewport(50_000, 60, 800))
        XCTAssertEqual(editor.layoutCacheStats.misses, misses2)
    }

    // frame.rs::selection_rect_and_multi_carets
    func testSelectionAndCarets() throws {
        let editor = Editor.fromText("hello world")
        _ = try editor.handle(
            .setSelections(SelectionSet([Selection(anchor: 0, head: 5), .cursor(11)])))
        let frame = editor.frame(Viewport(0, 1, 400))
        let selections = frame.primitives.filter {
            if case .rect(_, _, _, _, let rgba) = $0 { return rgba == FrameTheme.default.selection }
            return false
        }
        XCTAssertEqual(selections.count, 1)
        if case .rect(let x, _, let w, _, _) = selections[0] {
            XCTAssertEqual(x, editor.gutterWidth, accuracy: 1e-4)
            XCTAssertGreaterThan(w, 0)
        }
        XCTAssertEqual(caretCount(frame), 2)
    }

    // frame.rs::highlights_split_runs_and_never_block
    func testHighlightsSplitRuns() throws {
        let editor = Editor.fromText("let keyword = 1;")
        func countGlyphs(_ frame: EncodedFrame, _ rgba: UInt32) -> Int {
            frame.primitives.reduce(0) { acc, p in
                if case .glyphRun(_, _, let r, let glyphs) = p, r == rgba {
                    return acc + glyphs.count
                }
                return acc
            }
        }
        let plain = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(countGlyphs(plain, FrameTheme.default.foreground), 16)
        editor.setHighlights([HighlightSpan(range: 4..<11, rgba: 0xFF79_C6FF)])
        XCTAssertEqual(editor.highlights.count, 1)
        let frame = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(countGlyphs(frame, 0xFF79_C6FF), 7)
        XCTAssertNoThrow(try encode(frame))
        editor.clearHighlights()
        XCTAssertTrue(editor.highlights.isEmpty)
        let after = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(countGlyphs(after, 0xFF79_C6FF), 0)
    }

    // frame.rs::degenerate_viewports_encode_without_panicking
    func testDegenerateViewports() throws {
        let editor = Editor.fromText("abc\ndef")
        for vp in [
            Viewport(0, 0, 0), Viewport(99, 10, 100), Viewport(0, 5, .nan), Viewport(0, 5, -10),
            Viewport(0, 5, .infinity),
        ] {
            let frame = editor.frame(vp)
            XCTAssertNoThrow(try encode(frame))
        }
    }

    // frame.rs::unwrapped_fold_frame_hides_rows_and_emits_placeholder
    func testFoldFrameHidesRowsAndPlaceholder() {
        let text = "fn a() {\n    QQQQ1();\n    QQQQ2();\nTAIL();"
        let editor = Editor.fromText(text)
        let start = text.range(of: "fn a() {")!.lowerBound.utf8Offset(in: text)
        let end = editor.buffer.charToByte(editor.buffer.lineStartChar(2))
        editor.setFoldRanges([FoldRange(startByte: start, endByte: end, startRow: 0, endRow: 2)])
        editor.applyFoldAction(.close, line: 0)
        let frame = editor.frame(Viewport(0, 4, 420))
        XCTAssertFalse(frame.primitives.isEmpty)
        let textGlyphs = frame.primitives.reduce(0) { acc, p in
            if case .glyphRun(_, _, let rgba, let glyphs) = p,
                rgba == FrameTheme.default.foldPlaceholder
            {
                return acc + glyphs.count
            }
            return acc
        }
        XCTAssertGreaterThan(textGlyphs, 0)
        let info = editor.lastFrameInfo!
        XCTAssertEqual(info.totalLogicalLines, 4)
        XCTAssertEqual(info.totalDisplayRows, 2)
    }

    // frame.rs::keystroke_then_frame_shows_the_new_glyph
    func testKeystrokeThenFrame() throws {
        let editor = Editor.fromText("ac")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(1)])))
        _ = try editor.handle(.insertText("b"))
        let frame = editor.frame(Viewport(0, 1, 400))
        let glyphs = frame.primitives.reduce(0) { acc, p in
            if case .glyphRun(_, _, let rgba, let g) = p, rgba == FrameTheme.default.foreground {
                return acc + g.count
            }
            return acc
        }
        XCTAssertGreaterThanOrEqual(glyphs, 3)
    }
}

extension String.Index {
    fileprivate func utf8Offset(in s: String) -> Int { s[..<self].utf8.count }
}

final class DisplayFrameTests: XCTestCase {
    private func foldLines(_ text: String, _ startRow: Int, _ endRow: Int) -> FoldRange {
        var starts = [0]
        var idx = 0
        for b in text.utf8 {
            idx += 1
            if b == 0x0A { starts.append(idx) }
        }
        let sb = starts[startRow]
        let nextStart = endRow + 1 < starts.count ? starts[endRow + 1] : text.utf8.count
        let eb =
            (nextStart > sb && Array(text.utf8)[nextStart - 1] == 0x0A) ? nextStart - 1 : nextStart
        return FoldRange(startByte: sb, endByte: eb, startRow: 0, endRow: 0)
    }

    // frame.rs::frame_info_pre_frame_shape_and_encode_frame_records_it
    func testFrameInfoPreFrameAndEncode() throws {
        let editor = Editor.fromText("a\nb")
        XCTAssertNil(editor.lastFrameInfo)
        let pre = FrameInfo()
        XCTAssertEqual(pre.firstRow, 0)
        XCTAssertEqual(pre.rowCount, 0)
        XCTAssertEqual(pre.totalDisplayRows, 0)
        XCTAssertEqual(pre.totalLogicalLines, 0)
        XCTAssertNil(pre.firstLogicalLine)
        XCTAssertNil(pre.lastLogicalLine)
        XCTAssertEqual(pre.anchoredFirstRow, 0)
        XCTAssertTrue(pre.rows.isEmpty)
        let blob = try editor.encodeFrame(Viewport(0, 2, 300))
        XCTAssertFalse(blob.isEmpty)
        let info = editor.lastFrameInfo!
        XCTAssertEqual(info.totalLogicalLines, 2)
        XCTAssertEqual(info.totalDisplayRows, 2)
        XCTAssertEqual(info.rowCount, 2)
        XCTAssertEqual(info.firstLogicalLine, 0)
        XCTAssertEqual(info.lastLogicalLine, 1)
        XCTAssertEqual(info.anchoredFirstRow, 0)
        XCTAssertEqual(info.rows.count, 2)
        let _ = editor.frame(Viewport(99, 3, 300))
        let past = editor.lastFrameInfo!
        XCTAssertEqual(past.firstRow, 2)
        XCTAssertEqual(past.rowCount, 0)
        XCTAssertNil(past.firstLogicalLine)
        XCTAssertNil(past.lastLogicalLine)
        XCTAssertEqual(past.anchoredFirstRow, 2)
    }

    // frame.rs::unwrapped_display_queries_round_trip_with_nested_and_disjoint_folds
    func testUnwrappedDisplayQueriesWithFolds() {
        let text = (0..<20).map { "line \($0)" }.joined(separator: "\n")
        let editor = Editor.fromText(text)
        editor.setFoldRanges([
            foldLines(text, 0, 9), foldLines(text, 2, 5), foldLines(text, 12, 14),
        ])
        editor.applyFoldAction(.close, line: 0)
        editor.applyFoldAction(.close, line: 12)
        let width: Float = 400
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<10, 13..<15])
        let total = editor.displayRowCount(widthPoints: width)
        XCTAssertEqual(total, 20 - 9 - 2)
        var visible: [Int] = []
        for row in 0..<total {
            let line = editor.logicalLineForDisplayRow(row, widthPoints: width)!
            XCTAssertFalse(editor.foldState.hiddenLines.contains { $0.contains(line) })
            XCTAssertEqual(editor.displayRowForLogicalLine(line, widthPoints: width), row)
            visible.append(line)
        }
        XCTAssertEqual(visible, [0, 10, 11, 12, 15, 16, 17, 18, 19])
        XCTAssertEqual(editor.displayRowForLogicalLine(5, widthPoints: width), 0)
        XCTAssertEqual(editor.displayRowForLogicalLine(14, widthPoints: width), 3)
        XCTAssertNil(editor.logicalLineForDisplayRow(total, widthPoints: width))
        XCTAssertNil(editor.displayRowForLogicalLine(20, widthPoints: width))
    }

    // frame.rs::viewport_logical_lines_maps_display_rows_to_logical_range
    func testViewportLogicalLines() {
        let text = (0..<12).map { "L\($0)\n" }.joined()
        let editor = Editor.fromText(text)
        editor.setFoldRanges([foldLines(text, 2, 6)])
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.viewportLogicalLines(Viewport(1, 4, 400)), 1..<9)
        XCTAssertEqual(editor.viewportLogicalLines(Viewport(99, 4, 400)), 0..<0)
        XCTAssertEqual(editor.viewportLogicalLines(Viewport(0, 0, 400)), 0..<0)
    }

    // frame.rs::anchored_first_row_tracks_heading_logical_line_across_fold_change
    func testAnchoredFirstRow() {
        let text = (0..<10).map { "L\($0)" }.joined(separator: "\n")
        let editor = Editor.fromText(text)
        editor.setFoldRanges([foldLines(text, 0, 3)])
        _ = editor.frame(Viewport(3, 2, 400))
        XCTAssertEqual(editor.lastFrameInfo?.firstLogicalLine, 3)
        editor.applyFoldAction(.close, line: 0)
        _ = editor.frame(Viewport(3, 2, 400))
        let info = editor.lastFrameInfo!
        XCTAssertEqual(info.firstLogicalLine, 6)
        XCTAssertEqual(info.anchoredFirstRow, 0)
        XCTAssertEqual(info.totalDisplayRows, 7)
        let editor2 = Editor.fromText(text)
        editor2.setFoldRanges([foldLines(text, 0, 3)])
        _ = editor2.frame(Viewport(5, 2, 400))
        XCTAssertEqual(editor2.lastFrameInfo?.firstLogicalLine, 5)
        editor2.applyFoldAction(.close, line: 0)
        _ = editor2.frame(Viewport(5, 2, 400))
        XCTAssertEqual(editor2.lastFrameInfo?.anchoredFirstRow, 2)
        XCTAssertEqual(editor2.displayRowForLogicalLine(5, widthPoints: 400), 2)
    }

    // frame.rs::fold_spanning_viewport_with_crlf_and_unicode_header
    func testFoldSpanningViewportUnicode() throws {
        let text = "fn café() {\r\n    QQQQ中();\r\n    QQQQ文();\r\n}\r\nTAIL();"
        let editor = Editor.fromText(text)
        editor.setFoldRanges([foldLines(text, 0, 2)])
        editor.applyFoldAction(.close, line: 0)
        let frame = editor.frameWithTheme(Viewport(0, 8, 320), theme: .default)
        XCTAssertNoThrow(try encode(frame))
        let glyphs: [UInt32] = frame.primitives.flatMap { p -> [UInt32] in
            if case .glyphRun(_, _, _, let gs) = p { return gs.map { $0.glyphID } }
            return []
        }
        XCTAssertFalse(glyphs.contains(UInt32(0x4E2D)))
        XCTAssertFalse(glyphs.contains(UInt32(0x6587)))
        XCTAssertTrue(glyphs.contains(UInt32(0x54)))
        XCTAssertTrue(glyphs.contains(UInt32(0xE9)))
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 3, 4])
        _ = editor.frameWithTheme(Viewport(1, 4, 320), theme: .default)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [3, 4])
    }

    // frame.rs::wrapped_rows_show_continuations_and_locate_caret
    func testWrappedRowsAndCaret() throws {
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText("aaa bbb ccc ddd\ne"), config)
        let frame = editor.frame(Viewport(0, 3, 140))
        XCTAssertNoThrow(try encode(frame))
        let textRuns = frame.primitives.filter {
            if case .glyphRun(_, _, let rgba, _) = $0 {
                return rgba == FrameTheme.default.foreground
            }
            return false
        }.count
        XCTAssertGreaterThanOrEqual(textRuns, 3)
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(13)])))
        let frame2 = editor.frame(Viewport(0, 3, 140))
        let carets = frame2.primitives.compactMap { p -> Float? in
            if case .caret(_, let y, _, _) = p { return y }
            return nil
        }
        XCTAssertEqual(carets.count, 1)
        XCTAssertGreaterThan(carets[0], 0)
    }

    // frame.rs::wrap_map_stays_in_sync_through_edits
    func testWrapMapStaysInSync() throws {
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText("aaa bbb ccc ddd\neee fff ggg\nh"), config)
        let vp = Viewport(0, 6, 140)
        _ = editor.frame(vp)
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(4)])))
        _ = try editor.handle(.insertText("xxxxxxxxxx "))
        _ = try editor.handle(.insertNewline)
        _ = try editor.handle(.insertText("mid line here"))
        _ = try editor.handle(.backspace)
        _ = try editor.handle(.undo)
        _ = try editor.handle(.undo)
        let frame = editor.frame(vp)
        let fresh = Editor.withConfig(Buffer.fromText(editor.buffer.text), config)
        _ = try fresh.handle(.setSelections(editor.selections))
        XCTAssertEqual(frame, fresh.frame(vp))
    }

    // frame.rs::only_visible_lines_are_shaped_on_a_huge_file already covered in EditorCoreTests
}

final class EditorSyntaxIntegrationTests: XCTestCase {
    func testAutoIndentWithLanguage() throws {
        let editor = Editor.fromText("fn main() {")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        editor.setIndentLanguage(.rust)
        XCTAssertEqual(editor.indentLanguage, .rust)
        _ = try editor.handle(.insertNewline)
        XCTAssertEqual(editor.buffer.text, "fn main() {\n    ")
    }

    func testSetSyntaxHighlightsMapsBytesAndTheme() {
        let editor = Editor.fromText("fn main() {}\n")
        editor.setSyntaxHighlights(
            [KestrelSyntax.HighlightSpan(startByte: 0, endByte: 2, scope: .keyword)],
            theme: Theme.kestrelNight())
        XCTAssertEqual(editor.highlights.count, 1)
        XCTAssertEqual(editor.highlights[0].range, 0..<2)
        let frame = editor.frame(Viewport(0, 1, 400))
        XCTAssertFalse(frame.primitives.isEmpty)
    }
}
