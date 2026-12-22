import XCTest
@testable import KestrelEditor
import KestrelBuffer
import KestrelRender
import KestrelText
import KestrelSyntax

final class EditorCoreTests: XCTestCase {
    private func cursors(_ e: Editor) -> [Int] {
        e.selections.asSlice.map { s in XCTAssertEqual(s.anchor, s.head, "expected collapsed cursors"); return s.head }
    }
    private func caretCount(_ frame: EncodedFrame) -> Int {
        frame.primitives.filter { if case .caret = $0 { return true }; return false }.count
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
        XCTAssertEqual(try editor.findMatchCount("cat", .default.withCaseSensitive(false).withWholeWord(true)), 3)
        XCTAssertEqual(try editor.findMatchCount("c.t", .default.withCaseSensitive(false).withRegex(true)), 4)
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
        let outcome = try editor.applyReplaceRange(0..<6, "bye ", selectionsAfter: after, groupableTyping: false)
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "bye world")
        editor.flushUndoGroup()
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "hello world")
        XCTAssertEqual(cursors(editor), [0])
        XCTAssertThrowsError(try editor.applyReplaceRange(50..<60, "x", selectionsAfter: after, groupableTyping: false))
        XCTAssertEqual(editor.buffer.text, "hello world")
    }

    // dirty.rs tests adapted to Editor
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
        guard case let .rect(x, y, w, h, rgba) = frame.primitives.first else { return XCTFail() }
        XCTAssertEqual(rgba, FrameTheme.default.background)
        XCTAssertEqual(x, 0); XCTAssertEqual(y, 0); XCTAssertEqual(w, 400); XCTAssertEqual(h, 2 * editor.shaper.fontMetrics(FontKey.monospace(), size: editor.fontSize).lineHeight)
        let runs = frame.primitives.filter { if case .glyphRun = $0 { return true }; return false }.count
        XCTAssertGreaterThanOrEqual(runs, 2)
        let numberIds: [UInt32] = frame.primitives.compactMap { p in
            guard case let .glyphRun(_, _, rgba, glyphs) = p, rgba == FrameTheme.default.gutterForeground else { return nil }
            return glyphs.first?.glyphID
        }
        XCTAssertEqual(numberIds, [UInt32(UInt8(ascii: "1")), UInt32(UInt8(ascii: "2"))])
        XCTAssertEqual(caretCount(frame), 1)
        if case let .caret(x, y, _, _) = frame.primitives.last! {
            XCTAssertEqual(x, editor.gutterWidth, accuracy: 1e-4)
            XCTAssertEqual(y, 0)
        } else { XCTFail("expected caret") }
    }

    // frame.rs::relative_line_numbers_render_distances_from_cursor_line
    func testRelativeLineNumbers() throws {
        let editor = Editor.fromText("l1\nl2\nl3\nl4")
        func gutterTexts() -> [String] {
            let frame = editor.frame(Viewport(0, 4, 400))
            return frame.primitives.compactMap { p in
                guard case let .glyphRun(_, _, rgba, glyphs) = p, rgba == FrameTheme.default.gutterForeground else { return nil }
                return String(glyphs.compactMap { g in Unicode.Scalar(g.glyphID).map { Character($0) } })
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
        _ = try editor.handle(.setSelections(SelectionSet([Selection(anchor: 0, head: 5), .cursor(11)])))
        let frame = editor.frame(Viewport(0, 1, 400))
        let selections = frame.primitives.filter {
            if case let .rect(_, _, _, _, rgba) = $0 { return rgba == FrameTheme.default.selection }
            return false
        }
        XCTAssertEqual(selections.count, 1)
        if case let .rect(x, _, w, _, _) = selections[0] {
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
                if case let .glyphRun(_, _, r, glyphs) = p, r == rgba { return acc + glyphs.count }
                return acc
            }
        }
        let plain = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(countGlyphs(plain, FrameTheme.default.foreground), 16)
        editor.setHighlights([HighlightSpan(range: 4..<11, rgba: 0xFF79C6FF)])
        XCTAssertEqual(editor.highlights.count, 1)
        let frame = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(countGlyphs(frame, 0xFF79C6FF), 7)
        XCTAssertNoThrow(try encode(frame))
        editor.clearHighlights()
        XCTAssertTrue(editor.highlights.isEmpty)
        let after = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(countGlyphs(after, 0xFF79C6FF), 0)
    }

    // frame.rs::degenerate_viewports_encode_without_panicking
    func testDegenerateViewports() throws {
        let editor = Editor.fromText("abc\ndef")
        for vp in [Viewport(0, 0, 0), Viewport(99, 10, 100), Viewport(0, 5, .nan), Viewport(0, 5, -10), Viewport(0, 5, .infinity)] {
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
            if case let .glyphRun(_, _, rgba, glyphs) = p, rgba == FrameTheme.default.foldPlaceholder { return acc + glyphs.count }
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
            if case let .glyphRun(_, _, rgba, g) = p, rgba == FrameTheme.default.foreground { return acc + g.count }
            return acc
        }
        XCTAssertGreaterThanOrEqual(glyphs, 3)
    }
}

private extension String.Index {
    func utf8Offset(in s: String) -> Int { s[..<self].utf8.count }
}
