import KestrelBuffer
import KestrelSyntax
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private let viewFoldText = "fn a() {\n  one\n  two\n}\nfn b() {\n  three\n}\n"

private func viewFoldLines(_ text: String, _ startRow: Int, _ endRow: Int) -> FoldRange {
    let bytes = Array(text.utf8)
    var starts = [0]
    for (i, b) in bytes.enumerated() where b == 0x0A { starts.append(i + 1) }
    let startByte = starts[startRow]
    let nextStart = endRow + 1 < starts.count ? starts[endRow + 1] : bytes.count
    let endByte =
        (nextStart > startByte && bytes[nextStart - 1] == 0x0A)
        ? nextStart - 1 : nextStart
    return FoldRange(startByte: startByte, endByte: endByte, startRow: 0, endRow: 0)
}

private func viewFoldEditor() -> Editor {
    let editor = Editor.fromText(viewFoldText)
    editor.setFoldRanges([
        viewFoldLines(viewFoldText, 0, 3),
        viewFoldLines(viewFoldText, 4, 6),
    ])
    return editor
}

private func viewCursors(_ editor: Editor) -> [Int] {
    editor.selections.asSlice.map { $0.head }
}

private func viewAssertCursorsVisible(
    _ editor: Editor,
    file: StaticString = #filePath, line: UInt = #line
) {
    let hidden = editor.foldState.hiddenLines
    for sel in editor.selections.asSlice {
        for offset in [sel.anchor, sel.head] {
            XCTAssertLessThanOrEqual(offset, editor.buffer.lenChars, file: file, line: line)
            let hiddenLine = editor.buffer.lineOfChar(offset)
            XCTAssertFalse(
                hidden.contains { $0.contains(hiddenLine) },
                "selection endpoint \(offset) on hidden line \(hiddenLine) (hidden \(hidden))",
                file: file, line: line)
        }
    }
}

/// Ports the remaining view.rs tests (core/crates/editor/src/view.rs).
final class ViewParityTests: XCTestCase {
    // core/crates/editor/src/view.rs::grouped_backspaces_across_lines_undo_and_redo
    func testGroupedBackspacesAcrossLinesUndoAndRedo() throws {
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText("\n\na"), config)
        _ = editor.frame(Viewport(0, 8, 120))
        let commands: [EditorCommand] = [
            .insertText("a"), .move(.wordEnd(.word)), .move(.graphemeRight),
            .backspace, .backspace, .backspace, .backspace, .insertText(""),
        ]
        for cmd in commands {
            _ = try editor.handle(cmd)
            _ = editor.frame(Viewport(0, 6, 90))
        }
        let finalText = editor.buffer.text
        editor.flushUndoGroup()
        while editor.canUndo {
            _ = try editor.handle(.undo)
        }
        XCTAssertEqual(editor.buffer.text, "\n\na")
        while editor.canRedo {
            _ = try editor.handle(.redo)
        }
        XCTAssertEqual(editor.buffer.text, finalText)
    }

    // core/crates/editor/src/view.rs::newline_auto_indents_when_language_set
    func testNewlineAutoIndentsWhenLanguageSet() throws {
        var editor = Editor.fromText("fn main() {")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        _ = try editor.handle(.insertNewline)
        XCTAssertEqual(editor.buffer.text, "fn main() {\n")

        editor = Editor.fromText("fn main() {")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        editor.setIndentLanguage(.rust)
        XCTAssertEqual(editor.indentLanguage, .rust)
        _ = try editor.handle(.insertNewline)
        XCTAssertEqual(editor.buffer.text, "fn main() {\n    ")
        XCTAssertEqual(viewCursors(editor), [editor.buffer.lenChars])

        editor.setIndentLanguage(nil)
        XCTAssertNil(editor.indentLanguage)

        editor = Editor.fromText("def main():")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        editor.setIndentLanguage(.python)
        _ = try editor.handle(.insertNewline)
        XCTAssertEqual(editor.buffer.text, "def main():\n    ")
    }

    // core/crates/editor/src/view.rs::apply_replace_range_with_multi_selection_restores_all_cursors
    func testApplyReplaceRangeWithMultiSelectionRestoresAllCursors() throws {
        let editor = Editor.fromText("aaaa\nbbbb")
        var before = SelectionSet()
        before.add(.cursor(0))
        before.add(.cursor(5))
        _ = try editor.handle(.setSelections(before))
        let after = SelectionSet([.cursor(1)])
        let outcome = try editor.applyReplaceRange(
            0..<1, "X", selectionsAfter: after, groupableTyping: false)
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "Xaaa\nbbbb")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "aaaa\nbbbb")
        XCTAssertEqual(editor.selections, before)
    }

    // core/crates/editor/src/view.rs::apply_replace_range_groupable_typing_groups
    func testApplyReplaceRangeGroupableTypingGroups() throws {
        let editor = Editor.fromText("")
        for (i, ch) in ["a", "b", "c"].enumerated() {
            let after = SelectionSet([.cursor(i + 1)])
            _ = try editor.applyReplaceRange(
                i..<i, ch, selectionsAfter: after, groupableTyping: true)
        }
        XCTAssertEqual(editor.buffer.text, "abc")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "")
    }

    // core/crates/editor/src/view.rs::move_text_cache_invalidates_on_edit
    func testMoveTextCacheInvalidatesOnEdit() throws {
        let editor = Editor.fromText("ab cd")
        _ = try editor.handle(.move(.graphemeRight))
        XCTAssertEqual(viewCursors(editor), [1])
        _ = try editor.handle(.insertText("x"))
        XCTAssertEqual(editor.buffer.text, "axb cd")
        _ = try editor.handle(.move(.graphemeRight))
        XCTAssertEqual(viewCursors(editor), [3])
        _ = try editor.handle(.move(.wordForward(.word)))
        XCTAssertEqual(viewCursors(editor), [4])
    }

    // core/crates/editor/src/view.rs::newline_indent_window_falls_back_past_blank_run
    func testNewlineIndentWindowFallsBackPastBlankRun() throws {
        let editor = Editor.fromText("class A {\n\n\n")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        editor.setIndentLanguage(.java)
        _ = try editor.handle(.insertNewline)
        XCTAssertEqual(editor.buffer.text, "class A {\n\n\n\n    ")
    }

    // core/crates/editor/src/view.rs::move_after_same_version_reseed_uses_new_text
    func testMoveAfterSameVersionReseedUsesNewText() throws {
        let editor = Editor.fromText("aaa bbb")
        _ = try editor.handle(.move(.graphemeRight))
        XCTAssertEqual(viewCursors(editor), [1])
        XCTAssertTrue(editor.reseed(Buffer.fromText("xyzzy plugh")))
        XCTAssertEqual(editor.buffer.version, 0, "fresh buffer restarts version")
        let expected = Editor.fromText("xyzzy plugh")
        _ = try expected.handle(.setSelections(SelectionSet([.cursor(1)])))
        _ = try expected.handle(.move(.wordForward(.word)))
        _ = try editor.handle(.move(.wordForward(.word)))
        XCTAssertEqual(viewCursors(editor), viewCursors(expected))
    }

    // core/crates/editor/src/view.rs::find_errors_leave_buffer_and_selection_untouched
    func testFindErrorsLeaveBufferAndSelectionUntouched() throws {
        let editor = Editor.fromText("hello")
        _ = try editor.handle(.move(.graphemeRight))
        let before = editor.selections
        let regex = FindOptions.default.withRegex(true)
        XCTAssertThrowsError(try editor.findNextMatch("(", regex, wrap: true)) { error in
            guard case .invalidRegex = error as? FindError else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try editor.findMatchCount("", .default)) { error in
            XCTAssertEqual(error as? FindError, .emptyQuery)
        }
        XCTAssertThrowsError(try editor.replaceAllMatches("(", regex, "x")) { error in
            guard case .invalidRegex = error as? FindError else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try editor.replaceNextMatch("", .default, "x", wrap: true)) { error in
            XCTAssertEqual(error as? FindError, .emptyQuery)
        }
        XCTAssertEqual(editor.buffer.text, "hello")
        XCTAssertEqual(editor.selections, before)
        XCTAssertFalse(editor.canUndo)
    }

    // core/crates/editor/src/view.rs::replace_all_with_no_matches_records_no_undo_step
    func testReplaceAllWithNoMatchesRecordsNoUndoStep() throws {
        let editor = Editor.fromText("abc")
        XCTAssertEqual(try editor.replaceAllMatches("zzz", .default, "x"), 0)
        XCTAssertEqual(editor.buffer.text, "abc")
        XCTAssertEqual(viewCursors(editor), [0])
        XCTAssertFalse(editor.canUndo)
    }

    // core/crates/editor/src/view.rs::set_fold_ranges_recomputes_rows_clamps_and_installs_laminar
    func testSetFoldRangesRecomputesRowsClampsAndInstallsLaminar() {
        let editor = Editor.fromText(viewFoldText)
        editor.setFoldRanges([
            FoldRange(startByte: 0, endByte: 22, startRow: 77, endRow: 88),
            FoldRange(startByte: 20, endByte: 30, startRow: 0, endRow: 0),
            FoldRange(startByte: 23, endByte: 41, startRow: 99, endRow: 99),
            FoldRange(startByte: 1000, endByte: 2000, startRow: 1, endRow: 2),
            FoldRange(startByte: 9, endByte: 14, startRow: 0, endRow: 5),
        ])
        let ranges = editor.foldRanges
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].key, FoldKey(startByte: 0, endByte: 22))
        XCTAssertEqual(ranges[0].startRow, 0)
        XCTAssertEqual(ranges[0].endRow, 3)
        XCTAssertEqual(ranges[0].level, 1)
        XCTAssertEqual(ranges[1].key, FoldKey(startByte: 23, endByte: 41))
        XCTAssertEqual(ranges[1].startRow, 4)
        XCTAssertEqual(ranges[1].endRow, 6)
        XCTAssertEqual(ranges[1].level, 1)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/view.rs::fold_action_snaps_selection_and_hidden_line_targets_enclosing_header
    func testFoldActionSnapsSelectionAndHiddenLineTargetsEnclosingHeader() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(17)])))
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.foldState.manual[keyA], true)
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])
        viewAssertCursorsVisible(editor)

        editor.applyFoldAction(.close, line: 5)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4, 5..<7])
        editor.applyFoldAction(.open, line: 5)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        editor.applyFoldAction(.toggle, line: 2)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/view.rs::external_selections_and_outcome_selections_snap_to_header
    func testExternalSelectionsAndOutcomeSelectionsSnapToHeader() throws {
        let editor = viewFoldEditor()
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])

        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: 11, head: 23)
                ])))
        XCTAssertEqual(editor.selections.asSlice, [Selection(anchor: 0, head: 23)])
        viewAssertCursorsVisible(editor)

        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: 17, head: 15)
                ])))
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])

        let after = SelectionSet([.cursor(17)])
        let outcome = try editor.applyReplaceRange(
            0..<4, "fn z", selectionsAfter: after, groupableTyping: false)
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertTrue(editor.buffer.text.hasPrefix("fn z() {"))
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])
        XCTAssertEqual(outcome.selections, editor.selections)
    }

    // core/crates/editor/src/view.rs::hidden_line_edits_open_covering_folds_before_applying
    func testHiddenLineEditsOpenCoveringFoldsBeforeApplying() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        editor.applyFoldAction(.close, line: 2)
        let after = SelectionSet([.cursor(0)])
        _ = try editor.applyReplaceRange(
            0..<4, "fn z", selectionsAfter: after,
            groupableTyping: false)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.foldState.manual[keyA], true)

        _ = try editor.applyReplaceRange(
            17..<20, "TWO", selectionsAfter: after,
            groupableTyping: false)
        XCTAssertEqual(editor.buffer.line(2), "  TWO\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[keyA], false)

        let editor2 = viewFoldEditor()
        editor2.applyFoldAction(.close, line: 2)
        let replaced = try editor2.replaceAllMatches("o", .default, "0")
        XCTAssertEqual(replaced, 2)
        XCTAssertEqual(editor2.buffer.line(1), "  0ne\n")
        XCTAssertEqual(editor2.buffer.line(2), "  tw0\n")
        XCTAssertTrue(editor2.foldState.hiddenLines.isEmpty)
        _ = try editor2.handle(.undo)
        XCTAssertEqual(editor2.buffer.text, viewFoldText)
        XCTAssertTrue(editor2.foldState.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/view.rs::nested_closed_folds_both_open_for_a_hidden_edit
    func testNestedClosedFoldsBothOpenForAHiddenEdit() throws {
        let editor = Editor.fromText(viewFoldText)
        editor.setFoldRanges([
            viewFoldLines(viewFoldText, 0, 3),
            viewFoldLines(viewFoldText, 1, 2),
        ])
        let keyOuter = editor.foldRanges[0].key
        let keyInner = editor.foldRanges[1].key
        editor.applyFoldAction(.close, line: 2)
        editor.applyFoldAction(.close, line: 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.foldState.manual[keyOuter], true)
        XCTAssertEqual(editor.foldState.manual[keyInner], true)

        _ = try editor.applyReplaceRange(
            17..<20, "TWO",
            selectionsAfter: SelectionSet([.cursor(0)]),
            groupableTyping: false)
        XCTAssertEqual(editor.buffer.line(2), "  TWO\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[keyOuter], false)
        XCTAssertEqual(editor.foldState.manual[keyInner], false)
    }

    // core/crates/editor/src/view.rs::undo_and_redo_of_hidden_text_open_the_fold_first
    func testUndoAndRedoOfHiddenTextOpenTheFoldFirst() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(9)])))
        _ = try editor.handle(.insertText("X"))
        XCTAssertEqual(editor.buffer.line(1), "X  one\n")
        let insertedKey = editor.foldRanges[0].key
        XCTAssertEqual(insertedKey, FoldKey(startByte: 0, endByte: 23))

        editor.applyFoldAction(.close, line: 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.foldState.manual[insertedKey], true)
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, viewFoldText)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldRanges[0].key, keyA)
        XCTAssertEqual(editor.foldState.manual[keyA], false)

        editor.applyFoldAction(.close, line: 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.line(1), "X  one\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[insertedKey], false)
    }

    // core/crates/editor/src/view.rs::handle_edit_and_undo_redo_remap_fold_anchors_and_rows
    func testHandleEditAndUndoRedoRemapFoldAnchorsAndRows() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        let keyB = editor.foldRanges[1].key
        editor.applyFoldAction(.close, line: 5)
        XCTAssertEqual(editor.foldState.hiddenLines, [5..<7])

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        _ = try editor.handle(.insertText("\n"))
        XCTAssertEqual(editor.buffer.text, "\n" + viewFoldText)
        var ranges = editor.foldRanges
        XCTAssertEqual(ranges[0].key, FoldKey(startByte: 1, endByte: 23))
        XCTAssertEqual(ranges[0].startRow, 1)
        XCTAssertEqual(ranges[0].endRow, 4)
        XCTAssertEqual(ranges[1].key, FoldKey(startByte: 24, endByte: 42))
        XCTAssertEqual(ranges[1].startRow, 5)
        XCTAssertEqual(ranges[1].endRow, 7)
        XCTAssertEqual(editor.foldState.hiddenLines, [6..<8])
        let movedB = FoldKey(startByte: 24, endByte: 42)
        XCTAssertEqual(editor.foldState.manual[movedB], true)
        XCTAssertEqual(editor.foldState.manual.count, 1)

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, viewFoldText)
        XCTAssertEqual(editor.foldRanges[0].key, keyA)
        XCTAssertEqual(editor.foldRanges[1].key, keyB)
        ranges = editor.foldRanges
        XCTAssertEqual(ranges[1].startRow, 4)
        XCTAssertEqual(ranges[1].endRow, 6)
        XCTAssertEqual(editor.foldState.hiddenLines, [5..<7])
        XCTAssertEqual(editor.foldState.manual[keyB], true)

        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "\n" + viewFoldText)
        XCTAssertEqual(editor.foldRanges[1].key, movedB)
        XCTAssertEqual(editor.foldState.hiddenLines, [6..<8])
    }

    // core/crates/editor/src/view.rs::multi_hunk_replace_remaps_per_hunk_and_preserves_fold_between
    func testMultiHunkReplaceRemapsPerHunkAndPreservesFoldBetween() throws {
        let text = "aa\nfn x() {\n  body\n}\nzz\n"
        let editor = Editor.fromText(text)
        editor.setFoldRanges([viewFoldLines(text, 1, 3)])
        let key = editor.foldRanges[0].key
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        let after = SelectionSet([.cursor(0)])

        _ = try editor.applyReplaceHunks(
            [Edit(range: 0..<2, text: "AA"), Edit(range: 21..<23, text: "ZZ")],
            selectionsAfter: after, groupableTyping: false)
        XCTAssertEqual(editor.buffer.text, "AA\nfn x() {\n  body\n}\nZZ\n")
        XCTAssertEqual(editor.foldRanges[0].key, key)
        XCTAssertEqual(editor.foldRanges[0].startRow, 1)
        XCTAssertEqual(editor.foldRanges[0].endRow, 3)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        XCTAssertEqual(editor.foldState.manual[key], true)

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, text)
        XCTAssertEqual(editor.foldRanges[0].key, key)
        XCTAssertEqual(editor.foldState.manual[key], true)

        _ = try editor.applyReplaceHunks(
            [Edit(range: 0..<0, text: "X\n"), Edit(range: 21..<23, text: "ZZZZ")],
            selectionsAfter: after, groupableTyping: false)
        XCTAssertEqual(editor.buffer.text, "X\naa\nfn x() {\n  body\n}\nZZZZ\n")
        XCTAssertEqual(editor.foldRanges[0].key, FoldKey(startByte: 5, endByte: 22))
        XCTAssertEqual(editor.foldRanges[0].startRow, 2)
        XCTAssertEqual(editor.foldRanges[0].endRow, 4)
        XCTAssertEqual(editor.foldState.hiddenLines, [3..<5])
        let moved = FoldKey(startByte: 5, endByte: 22)
        XCTAssertEqual(editor.foldState.manual[moved], true)
        XCTAssertEqual(editor.foldState.manual.count, 1)
    }

    // core/crates/editor/src/view.rs::multi_hunk_hitting_hidden_line_opens_fold_and_invalid_hunks_do_nothing
    func testMultiHunkHittingHiddenLineOpensFoldAndInvalidHunksDoNothing() throws {
        let text = "aa\nfn x() {\n  body\n}\nzz\n"
        let editor = Editor.fromText(text)
        editor.setFoldRanges([viewFoldLines(text, 1, 3)])
        let key = editor.foldRanges[0].key
        editor.applyFoldAction(.close, line: 2)
        let after = SelectionSet([.cursor(0)])
        _ = try editor.applyReplaceHunks(
            [Edit(range: 0..<2, text: "AA"), Edit(range: 14..<18, text: "BODY")],
            selectionsAfter: after, groupableTyping: false)
        XCTAssertEqual(editor.buffer.text, "AA\nfn x() {\n  BODY\n}\nzz\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[key], false)

        let before = editor.buffer.text
        let sels = editor.selections
        // Swift Range cannot be reversed (Rust's 10..<5 / 20..<0 cases);
        // out-of-bounds and overlapping hunks cover the same atomic
        // failure contract.
        XCTAssertThrowsError(
            try editor.applyReplaceHunks(
                [Edit(range: 0..<999, text: "x")], selectionsAfter: after, groupableTyping: false))
        XCTAssertThrowsError(
            try editor.applyReplaceHunks(
                [Edit(range: 0..<4, text: "x"), Edit(range: 2..<5, text: "y")],
                selectionsAfter: after, groupableTyping: false))
        XCTAssertEqual(editor.buffer.text, before)
        XCTAssertEqual(editor.selections, sels)
    }

    // core/crates/editor/src/view.rs::disabled_hides_nothing_but_reenable_snaps_and_reseed_clears
    func testDisabledHidesNothingButReenableSnapsAndReseedClears() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])

        editor.setFoldEnabled(false)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[keyA], true)
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(17)])))
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(17)])
        editor.setFoldEnabled(true)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])
        viewAssertCursorsVisible(editor)

        editor.setFoldlevel(5)
        editor.setFoldEnabled(false)
        XCTAssertTrue(editor.reseed(Buffer.fromText("fresh\ntext")))
        XCTAssertTrue(editor.foldRanges.isEmpty)
        XCTAssertTrue(editor.foldState.manual.isEmpty)
        XCTAssertEqual(editor.foldState.foldlevel, 99)
        XCTAssertTrue(editor.foldState.enabled)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/view.rs::move_landing_on_hidden_line_snaps_to_header
    func testMoveLandingOnHiddenLineSnapsToHeader() throws {
        let editor = viewFoldEditor()
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        _ = try editor.handle(.move(.down))
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(23)])
        viewAssertCursorsVisible(editor)

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(23)])))
        _ = try editor.handle(.move(.up))
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])
        viewAssertCursorsVisible(editor)
    }

    // core/crates/editor/src/view.rs::reversed_cross_line_hunk_errors_without_panicking
    func testReversedCrossLineHunkErrorsWithoutPanicking() {
        let editor = Editor.fromText("a\nb\nc\nd\n")
        let after = SelectionSet([.cursor(0)])
        // Swift Range requires lowerBound <= upperBound (Rust 8..<0 is not
        // constructible); an out-of-bounds cross-line hunk pins the same
        // error-without-panic/atomic-no-change contract.
        XCTAssertThrowsError(
            try editor.applyReplaceHunks(
                [Edit(range: 8..<20, text: "x")], selectionsAfter: after, groupableTyping: false))
        XCTAssertEqual(editor.buffer.text, "a\nb\nc\nd\n")
    }

    // core/crates/editor/src/view.rs::set_foldlevel_adopt_and_clear_lifecycle_snap_selections
    func testSetFoldlevelAdoptAndClearLifecycleSnapSelections() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(32)])))
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.manual.count, 1)

        editor.setFoldlevel(0)
        XCTAssertTrue(editor.foldState.manual.isEmpty)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4, 5..<7])
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(23)])
        viewAssertCursorsVisible(editor)
        editor.setFoldlevel(99)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)

        var manual: [FoldKey: Bool] = [:]
        manual[keyA] = true
        manual[FoldKey(startByte: 7, endByte: 8)] = true
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(17)])))
        editor.adoptFoldClosedState(manual: manual, foldlevel: 99, enabled: true)
        XCTAssertEqual(editor.foldState.manual.count, 1)
        XCTAssertEqual(editor.foldState.manual[keyA], true)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(editor.selections.asSlice, [Selection.cursor(0)])

        editor.clearFoldRanges()
        XCTAssertTrue(editor.foldRanges.isEmpty)
        XCTAssertTrue(editor.foldState.manual.isEmpty)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
    }

    // core/crates/editor/src/view.rs::handle_command_spanning_hidden_fold_opens_it_before_editing
    func testHandleCommandSpanningHiddenFoldOpensItBeforeEditing() throws {
        let editor = viewFoldEditor()
        editor.applyFoldAction(.close, line: 2)
        let spanning = SelectionSet([Selection(anchor: 0, head: 23)])
        _ = try editor.handle(.setSelections(spanning))
        XCTAssertEqual(editor.selections.asSlice, [Selection(anchor: 0, head: 23)])
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        _ = try editor.handle(.backspace)
        XCTAssertTrue(editor.buffer.text.hasPrefix("fn b() {"))
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[FoldKey(startByte: 0, endByte: 0)], false)
        viewAssertCursorsVisible(editor)
    }

    // core/crates/editor/src/view.rs::multibyte_byte_anchors_normalize_and_remap_by_bytes
    func testMultibyteByteAnchorsNormalizeAndRemapByBytes() throws {
        let text = "é\nline2\nline3\nend\n"
        let editor = Editor.fromText(text)
        editor.setFoldRanges([
            FoldRange(startByte: 3, endByte: 14, startRow: 99, endRow: 99)
        ])
        let key = FoldKey(startByte: 3, endByte: 14)
        XCTAssertEqual(editor.foldRanges[0].key, key)
        XCTAssertEqual(editor.foldRanges[0].startRow, 1)
        XCTAssertEqual(editor.foldRanges[0].endRow, 2)
        editor.applyFoldAction(.close, line: 2)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<3])

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        _ = try editor.handle(.insertText("é"))
        XCTAssertEqual(editor.buffer.text, "é" + text)
        XCTAssertEqual(editor.foldRanges[0].key, FoldKey(startByte: 5, endByte: 16))
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<3])
        let moved = FoldKey(startByte: 5, endByte: 16)
        XCTAssertEqual(editor.foldState.manual[moved], true)

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, text)
        XCTAssertEqual(editor.foldRanges[0].key, key)
        XCTAssertEqual(editor.foldState.manual[key], true)
    }

    // core/crates/editor/src/view.rs::no_fold_edit_path_leaves_fold_state_untouched
    func testNoFoldEditPathLeavesFoldStateUntouched() throws {
        let editor = Editor.fromText("abc")
        _ = try editor.handle(.insertText("X"))
        _ = try editor.handle(.undo)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "Xabc")
        XCTAssertEqual(editor.foldState.version, 0)
        XCTAssertTrue(editor.foldRanges.isEmpty)
    }

    // core/crates/editor/src/view.rs::editor_movement_steps_visible_lines_and_preserves_goal
    func testEditorMovementStepsVisibleLinesAndPreservesGoal() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        let keyB = editor.foldRanges[1].key
        editor.applyFoldAction(.close, line: 0)
        editor.applyFoldAction(.close, line: 4)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4, 5..<7])
        XCTAssertEqual(editor.foldState.manual[keyA], true)
        XCTAssertEqual(editor.foldState.manual[keyB], true)

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(5)])))
        let down = try editor.handle(.move(.down))
        XCTAssertEqual(down.selections.asSlice, [Selection.cursor(28)])
        XCTAssertEqual(editor.goalColumn, 5)
        let down2 = try editor.handle(.move(.down))
        XCTAssertEqual(down2.selections.asSlice, [Selection.cursor(42)])
        let up = try editor.handle(.move(.up))
        XCTAssertEqual(up.selections.asSlice, [Selection.cursor(28)])
        let up2 = try editor.handle(.move(.up))
        XCTAssertEqual(up2.selections.asSlice, [Selection.cursor(5)])
        let up3 = try editor.handle(.move(.up))
        XCTAssertEqual(up3.selections.asSlice, [Selection.cursor(0)])
        viewAssertCursorsVisible(editor)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4, 5..<7])

        let logicalText = "ab\ncd\nef\ngh"
        let logical = Editor.fromText(logicalText)
        logical.setFoldRanges([viewFoldLines(logicalText, 0, 3)])
        logical.applyFoldAction(.close, line: 0)
        XCTAssertEqual(logical.foldState.hiddenLines, [1..<4])
        let outcome = try logical.handle(.move(.documentEnd))
        XCTAssertEqual(outcome.selections.asSlice, [Selection.cursor(0)])
        viewAssertCursorsVisible(logical)
    }

    // core/crates/editor/src/view.rs::editor_find_reveals_folds_on_moving_landings
    func testEditorFindRevealsFoldsOnMovingLandings() throws {
        let editor = viewFoldEditor()
        let keyA = editor.foldRanges[0].key
        editor.applyFoldAction(.close, line: 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])

        XCTAssertEqual(try editor.findMatchCount("one", .default), 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertNil(try editor.findNextMatch("zzz", .default, wrap: false))
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])

        let found = try editor.findNextMatch("one", .default, wrap: false)
        XCTAssertEqual(found?.start, 11)
        XCTAssertEqual(found?.end, 14)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[keyA], false)
        XCTAssertEqual(editor.selections.asSlice, [Selection(anchor: 11, head: 14)])
        viewAssertCursorsVisible(editor)

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        editor.applyFoldAction(.close, line: 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        let prev = try editor.findPrevMatch("two", .default, wrap: true)
        XCTAssertEqual(prev?.start, 17)
        XCTAssertEqual(prev?.end, 20)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[keyA], false)
        XCTAssertEqual(editor.selections.asSlice, [Selection(anchor: 17, head: 20)])
        viewAssertCursorsVisible(editor)

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        editor.applyFoldAction(.close, line: 1)
        XCTAssertEqual(editor.foldState.hiddenLines, [1..<4])
        XCTAssertEqual(try editor.replaceNextMatch("two", .default, "TWO", wrap: false), 1)
        XCTAssertTrue(editor.buffer.line(2).contains("TWO"))
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.foldState.manual[keyA], false)
        viewAssertCursorsVisible(editor)
    }

    // core/crates/editor/src/view.rs::random_fold_operations_keep_cursor_visible_and_anchors_current
    func testRandomFoldOperationsKeepCursorVisibleAndAnchorsCurrent() throws {
        var rng = SplitMix64(seed: 0xF01D_0F73_A70E)
        let actions: [FoldAction] = [
            .close, .open, .toggle, .closeRecursive, .openRecursive, .toggleRecursive,
            .openAtCursor, .update, .reset, .foldMore, .foldLess, .closeAll, .openAll,
        ]
        func assertVisible(_ editor: Editor) {
            let hidden = editor.foldState.hiddenLines
            for sel in editor.selections.asSlice {
                for offset in [sel.anchor, sel.head] {
                    XCTAssertLessThanOrEqual(offset, editor.buffer.lenChars)
                    let line = editor.buffer.lineOfChar(offset)
                    XCTAssertFalse(hidden.contains { $0.contains(line) })
                }
            }
        }
        func assertInvariants(_ editor: Editor) {
            assertVisible(editor)
            let hidden = editor.foldState.hiddenLines
            for r in hidden {
                XCTAssertLessThan(r.lowerBound, r.upperBound)
                XCTAssertLessThanOrEqual(r.upperBound, editor.buffer.lineCount)
            }
            for i in 1..<max(hidden.count, 1) {
                XCTAssertLessThanOrEqual(hidden[i - 1].upperBound, hidden[i].lowerBound)
            }
            let lenBytes = editor.buffer.lenBytes
            let lastLine = max(0, editor.buffer.lineCount - 1)
            let ranges = editor.foldRanges
            for fold in ranges {
                XCTAssertLessThanOrEqual(fold.key.startByte, fold.key.endByte)
                XCTAssertLessThanOrEqual(fold.key.endByte, lenBytes)
                XCTAssertLessThanOrEqual(fold.startRow, fold.endRow)
                XCTAssertLessThanOrEqual(fold.endRow, lastLine)
                XCTAssertGreaterThanOrEqual(fold.level, 1)
                XCTAssertLessThanOrEqual(fold.level, 99)
            }
            for key in editor.foldState.manual.keys {
                XCTAssertTrue(ranges.contains { $0.key == key })
            }
        }
        for _ in 0..<48 {
            let lineCount = 1 + Int(rng.next() % 7)
            var lines: [String] = []
            for _ in 0..<lineCount {
                let n = Int(rng.next() % 6)
                var line = ""
                for _ in 0..<n {
                    line.append(
                        Character(UnicodeScalar(UInt8(ascii: "a") + UInt8(rng.next() % 26))))
                }
                lines.append(line)
            }
            let text = lines.joined(separator: "\n")
            let rawFoldCount = Int(rng.next() % 6)
            var rawFolds: [(Int, Int)] = []
            for _ in 0..<rawFoldCount {
                rawFolds.append((Int(rng.next() % 7), Int(rng.next() % 7)))
            }
            let opCount = Int(rng.next() % 31)
            var ops: [(Int, Int, Int, Int)] = []
            for _ in 0..<opCount {
                ops.append(
                    (
                        Int(rng.next() % 7), Int(rng.next() % 13),
                        Int(rng.next() % 4), Int(rng.next() % 4)
                    ))
            }
            let editor = Editor.fromText(text)
            let bufferLineCount = editor.buffer.lineCount
            var ranges: [FoldRange] = []
            for (a, b) in rawFolds {
                let s = a % bufferLineCount
                let e = b % bufferLineCount
                if s >= e { continue }
                let startChar = editor.buffer.lineStartChar(s)
                let endChar =
                    e + 1 < bufferLineCount
                    ? max(0, editor.buffer.lineStartChar(e + 1) - 1)
                    : editor.buffer.lenChars
                ranges.append(
                    FoldRange(
                        startByte: editor.buffer.charToByte(startChar),
                        endByte: editor.buffer.charToByte(endChar),
                        startRow: 0, endRow: 0))
            }
            editor.setFoldRanges(ranges)
            assertInvariants(editor)

            for (kind, a, b, delta) in ops {
                let len = editor.buffer.lenChars
                switch kind {
                case 0:
                    let action = actions[a % actions.count]
                    let line = b % editor.buffer.lineCount
                    let count = a % 2 == 0 ? nil : (b % 4) + 1
                    editor.applyFoldAction(action, line: line, count: count)
                case 1:
                    editor.setFoldEnabled(a % 2 == 0)
                case 2:
                    editor.setFoldlevel(Int32(delta))
                case 3:
                    var set = SelectionSet()
                    let count = (b % 3) + 1
                    for k in 0..<count {
                        let off = (b * 7 + k * 3 + a) % (len + 1)
                        set.add(.cursor(off))
                    }
                    _ = try editor.handle(.setSelections(set))
                case 4:
                    let textPiece = ["a", "\n", "é"][b % 3]
                    _ = try editor.handle(.insertText(textPiece))
                case 5:
                    if b % 2 == 0 {
                        _ = try editor.handle(.undo)
                    } else {
                        _ = try editor.handle(.redo)
                    }
                default:
                    let after = SelectionSet([.cursor(0)])
                    _ = try editor.applyReplaceRange(
                        0..<0, ["x", "\n"][b % 2], selectionsAfter: after,
                        groupableTyping: false)
                }
                assertInvariants(editor)
            }
        }
    }
}
