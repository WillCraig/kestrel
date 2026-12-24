import KestrelBuffer
import XCTest

@testable import KestrelEditor

private enum TextEdit: Equatable, UndoableEdit {
    case insert(pos: Int, ch: Character)
    case delete(pos: Int, ch: Character)
    func inverted() -> TextEdit {
        switch self {
        case .insert(let pos, let ch): return .delete(pos: pos, ch: ch)
        case .delete(let pos, let ch): return .insert(pos: pos, ch: ch)
        }
    }
}

private func applyTextEdit(_ doc: inout [Character], _ edit: TextEdit) {
    switch edit {
    case .insert(let pos, let ch): doc.insert(ch, at: pos)
    case .delete(let pos, let ch):
        let removed = doc.remove(at: pos)
        XCTAssertEqual(removed, ch)
    }
}

final class EditTests: XCTestCase {
    // core/crates/editor/src/lib.rs::overlapping_selections_merge
    func testOverlappingSelectionsMerge() {
        var set = SelectionSet()
        set.add(Selection(anchor: 10, head: 4))
        set.add(.cursor(20))
        set.add(Selection(anchor: 8, head: 12))
        XCTAssertEqual(set.len, 2)
        XCTAssertEqual(set[0], Selection(anchor: 4, head: 12))
        XCTAssertEqual(set[1], Selection.cursor(20))
    }

    private func cursorsAt(_ positions: [Int]) -> SelectionSet {
        var s = SelectionSet()
        for p in positions { s.add(.cursor(p)) }
        return s
    }
    private func ranges(_ ranges: [(Int, Int)]) -> SelectionSet {
        var s = SelectionSet()
        for (a, b) in ranges { s.add(Selection(anchor: a, head: b)) }
        return s
    }
    private func cursorPositions(_ set: SelectionSet) -> [Int] {
        set.asSlice.map { s in
            XCTAssertEqual(s.anchor, s.head)
            return s.head
        }
    }

    // edit.rs::diff_hunks_produces_separate_spans_and_reconstructs_new_text
    func testDiffHunksSeparateSpans() {
        func apply(_ old: String, _ new: String, _ hunks: [DiffHunk]) -> String {
            var out = ""
            var cursor = 0
            let oldU = Array(old.utf8)
            let newU = Array(new.utf8)
            for h in hunks {
                XCTAssertGreaterThanOrEqual(h.old.lowerBound, cursor)
                out += String(decoding: oldU[cursor..<h.old.lowerBound], as: UTF8.self)
                out += String(decoding: newU[h.new], as: UTF8.self)
                cursor = h.old.upperBound
            }
            out += String(decoding: oldU[cursor...], as: UTF8.self)
            return out
        }
        let old = "foo one\nfn x() {\n  body\n}\nfoo two\n"
        let new = "longreplace one\nfn x() {\n  body\n}\nlongreplace two\n"
        let hunks = diffHunks(old, new)
        XCTAssertGreaterThanOrEqual(hunks.count, 2)
        XCTAssertEqual(hunks.first?.old.lowerBound, 0)
        XCTAssertEqual(apply(old, new, hunks), new)
        let disjoint = diffHunks("aaa\nMIDDLE\nbbb", "xxx\nMIDDLE\nyyy")
        XCTAssertEqual(
            disjoint, [DiffHunk(old: 0..<3, new: 0..<3), DiffHunk(old: 11..<14, new: 11..<14)])
        XCTAssertTrue(diffHunks(old, old).isEmpty)
        let one = diffHunks("café", "cafè")
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(apply("café", "cafè", one), "cafè")
    }

    // edit.rs::insert_types_at_every_cursor
    func testInsertTypesAtEveryCursor() throws {
        var buffer = Buffer.fromText("a b c")
        let outcome = try EditEngine.insertText(
            &buffer, selections: cursorsAt([0, 2, 4]), text: "xx")
        XCTAssertEqual(buffer.text, "xxa xxb xxc")
        XCTAssertEqual(cursorPositions(outcome.selections), [2, 6, 10])
    }

    // edit.rs::insert_replaces_forward_and_reversed_selections
    func testInsertReplacesSelections() throws {
        var buffer = Buffer.fromText("hello world")
        let outcome = try EditEngine.insertText(&buffer, selections: ranges([(4, 1)]), text: "i")
        XCTAssertEqual(buffer.text, "hio world")
        XCTAssertEqual(cursorPositions(outcome.selections), [2])
    }

    // edit.rs::backspace_deletes_selection_or_char_before_cursor
    func testBackspaceDeletesSelectionOrChar() throws {
        var buffer = Buffer.fromText("abc")
        let outcome = try EditEngine.backspace(&buffer, selections: cursorsAt([0, 2, 3]))
        XCTAssertEqual(buffer.text, "a")
        XCTAssertEqual(cursorPositions(outcome.selections), [0, 1])
        var buffer2 = Buffer.fromText("hello")
        let outcome2 = try EditEngine.backspace(&buffer2, selections: ranges([(1, 4)]))
        XCTAssertEqual(buffer2.text, "ho")
        XCTAssertEqual(cursorPositions(outcome2.selections), [1])
        XCTAssertEqual(outcome2.transaction.edits.count, 1)
    }

    // edit.rs::backspace_at_line_start_joins_lines
    func testBackspaceJoinsLines() throws {
        var buffer = Buffer.fromText("ab\ncd")
        let outcome = try EditEngine.backspace(&buffer, selections: cursorsAt([3]))
        XCTAssertEqual(buffer.text, "abcd")
        XCTAssertEqual(cursorPositions(outcome.selections), [2])
    }

    // edit.rs::backspace_deletes_whole_grapheme_clusters
    func testBackspaceGraphemes() throws {
        var buffer = Buffer.fromText("e\u{301}")
        _ = try EditEngine.backspace(&buffer, selections: cursorsAt([2]))
        XCTAssertEqual(buffer.text, "")
        let family = "👨\u{200d}👩\u{200d}👧\u{200d}👦"
        var buffer2 = Buffer.fromText(family)
        let outcome2 = try EditEngine.backspace(&buffer2, selections: cursorsAt([7]))
        XCTAssertEqual(buffer2.text, "")
        outcome2.transaction.applyInverse(&buffer2)
        XCTAssertEqual(buffer2.text, family)
        var buffer3 = Buffer.fromText("x👍🏽")
        _ = try EditEngine.backspace(&buffer3, selections: cursorsAt([3]))
        XCTAssertEqual(buffer3.text, "x")
    }

    // edit.rs::delete_forward_deletes_whole_grapheme_clusters
    func testDeleteForwardGraphemes() throws {
        var buffer = Buffer.fromText("🇺🇸x")
        let outcome = try EditEngine.deleteForward(&buffer, selections: cursorsAt([0]))
        XCTAssertEqual(buffer.text, "x")
        XCTAssertEqual(cursorPositions(outcome.selections), [0])
        var buffer2 = Buffer.fromText("e\u{301}x")
        _ = try EditEngine.deleteForward(&buffer2, selections: cursorsAt([0]))
        XCTAssertEqual(buffer2.text, "x")
    }

    // edit.rs::grapheme_deletion_treats_crlf_as_one_break
    func testGraphemeDeletionCRLF() throws {
        var b = Buffer.fromText("ab\r\ncd")
        let o = try EditEngine.backspace(&b, selections: cursorsAt([4]))
        XCTAssertEqual(b.text, "abcd")
        XCTAssertEqual(cursorPositions(o.selections), [2])
        var b2 = Buffer.fromText("ab\r\ncd")
        _ = try EditEngine.deleteForward(&b2, selections: cursorsAt([2]))
        XCTAssertEqual(b2.text, "abcd")
        var b3 = Buffer.fromText("ab\rcd")
        _ = try EditEngine.backspace(&b3, selections: cursorsAt([3]))
        XCTAssertEqual(b3.text, "abcd")
        var b4 = Buffer.fromText("ab\r\ncd")
        _ = try EditEngine.backspace(&b4, selections: cursorsAt([3]))
        XCTAssertEqual(b4.text, "ab\ncd")
        var b5 = Buffer.fromText("ab\r\ncd")
        _ = try EditEngine.deleteForward(&b5, selections: cursorsAt([3]))
        XCTAssertEqual(b5.text, "ab\rcd")
    }

    // edit.rs::paste distributes lines / inserts newline with indent
    func testPasteAndNewline() throws {
        var buffer = Buffer.fromText("a\nb")
        let outcome = try EditEngine.paste(
            &buffer, selections: cursorsAt([1, 3]), clipboard: "X\nY\n")
        XCTAssertEqual(buffer.text, "aX\nbY")
        let _ = outcome
        var b2 = Buffer.fromText("  foo\nbar")
        let out = try EditEngine.insertNewline(&b2, selections: cursorsAt([b2.lenChars]))
        XCTAssertEqual(b2.text, "  foo\nbar\n")
        let _ = out
        var b3 = Buffer.fromText("  foo")
        _ = try EditEngine.insertNewline(&b3, selections: cursorsAt([5]))
        XCTAssertEqual(b3.text, "  foo\n  ")
        // Insert newline in the middle of an indented line.
        var b4 = Buffer.fromText("  foo")
        _ = try EditEngine.insertNewline(&b4, selections: cursorsAt([2]))
        XCTAssertEqual(b4.text, "  \n  foo")
    }
}

final class UndoTests: XCTestCase {
    private func ins(
        _ tree: inout UndoTree<TextEdit, Int>, _ doc: inout [Character], pos: Int,
        ch: Character, at: UInt64, opts: RecordOptions = .typing
    ) throws {
        let edit = TextEdit.insert(pos: pos, ch: ch)
        applyTextEdit(&doc, edit)
        try tree.record(
            edit, selectionBefore: pos, selectionAfter: pos + 1, atMs: at, options: opts)
    }

    private func applyStep(_ doc: inout [Character], _ step: UndoStep<TextEdit, Int>) {
        for e in step.edits { applyTextEdit(&doc, e) }
    }

    // undo.rs::typing_within_window_groups_into_one_undo
    func testTypingGroups() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 100)
        try ins(&tree, &doc, pos: 2, ch: "c", at: 400)
        XCTAssertEqual(tree.pendingEditCount, 3)
        let step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertTrue(doc.isEmpty)
        XCTAssertEqual(step.selection, 0)
        XCTAssertFalse(tree.canUndo)
    }

    // undo.rs::typing_after_window_starts_new_transaction
    func testTypingAfterWindow() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 301)
        tree.flushPending()
        XCTAssertEqual(tree.transactionCount, 2)
        var step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertEqual(doc, ["a"])
        XCTAssertEqual(step.selection, 1)
        step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertTrue(doc.isEmpty)
    }

    // undo.rs::cursor_jump_and_standalone_edits_break_grouping
    func testCursorJumpAndStandaloneBreakGrouping() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 50, opts: .typingAfterJump)
        XCTAssertEqual(tree.pendingEditCount, 1)
        try ins(&tree, &doc, pos: 2, ch: "c", at: 60, opts: .standalone)
        XCTAssertEqual(tree.pendingEditCount, 0)
        try ins(&tree, &doc, pos: 3, ch: "d", at: 80)
        let step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertEqual(doc, ["a", "b", "c"])
        let step2 = tree.undo()!
        applyStep(&doc, step2)
        XCTAssertEqual(doc, ["a", "b"])
        let step3 = tree.undo()!
        applyStep(&doc, step3)
        XCTAssertEqual(doc, ["a"])
    }

    // undo.rs::explicit_transaction_is_one_undo_step_regardless_of_timing
    func testExplicitTransaction() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try tree.beginTransaction(selectionBefore: 0, atMs: 0)
        try tree.recordInTransaction(.insert(pos: 0, ch: "x"), selectionAfter: 1, atMs: 10)
        applyTextEdit(&doc, .insert(pos: 0, ch: "x"))
        try tree.recordInTransaction(.insert(pos: 1, ch: "y"), selectionAfter: 2, atMs: 5000)
        applyTextEdit(&doc, .insert(pos: 1, ch: "y"))
        let id = try tree.endTransaction(atMs: 5000)
        XCTAssertNotNil(id)
        XCTAssertEqual(tree.transactionCount, 1)
        let step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertTrue(doc.isEmpty)
        let step2 = tree.redo()!
        applyStep(&doc, step2)
        XCTAssertEqual(doc, ["x", "y"])
    }

    // undo.rs::explicit_transaction_guards_and_abort
    func testExplicitTransactionGuardsAndAbort() throws {
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try tree.beginTransaction(selectionBefore: 0, atMs: 0)
        XCTAssertThrowsError(try tree.beginTransaction(selectionBefore: 0, atMs: 1)) { error in
            XCTAssertEqual(error as? UndoError, .transactionAlreadyOpen)
        }
        try tree.recordInTransaction(.insert(pos: 0, ch: "z"), selectionAfter: 1, atMs: 5)
        let edits = try tree.abortTransaction()
        XCTAssertEqual(edits.count, 1)
        XCTAssertThrowsError(try tree.endTransaction(atMs: 6)) { error in
            XCTAssertEqual(error as? UndoError, .noTransactionOpen)
        }
        XCTAssertFalse(tree.canUndo)
    }

    // undo.rs::branching_preserves_redo_history_and_switches
    func testBranching() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0, opts: .standalone)
        let rootChild = tree.currentNode
        let u = tree.undo()!
        applyStep(&doc, u)
        try ins(&tree, &doc, pos: 0, ch: "b", at: 100, opts: .standalone)
        let bNode = tree.currentNode
        XCTAssertEqual(tree.childrenOf(0), [rootChild, bNode])
        // Redo follows the newest branch (B), then switch back to A.
        let u2 = tree.undo()!
        applyStep(&doc, u2)
        let r = tree.redo()!
        applyStep(&doc, r)
        XCTAssertEqual(doc, ["b"])
        XCTAssertEqual(r.to, bNode)
        let u3 = tree.undo()!
        applyStep(&doc, u3)
        let step = try tree.switchBranch(rootChild)
        applyStep(&doc, step)
        XCTAssertEqual(doc, ["a"])
        XCTAssertEqual(step.selection, 1)
        XCTAssertThrowsError(try tree.redoTo(rootChild)) { error in
            XCTAssertEqual(
                error as? UndoError, .notChildOfCurrent(node: rootChild, current: rootChild))
        }
    }

    // undo.rs::pruning_removes_oldest_dead_branches_first
    func testPruningDeadBranchesFirst() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(
            initialSelection: 0,
            config: UndoConfig(maxTransactions: 3, maxEdits: 100, groupWindowMs: 300))
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0, opts: .standalone)
        let a = tree.currentNode
        try ins(&tree, &doc, pos: 1, ch: "b", at: 10, opts: .standalone)
        let step = try tree.jumpTo(0)
        applyStep(&doc, step)
        try ins(&tree, &doc, pos: 0, ch: "x", at: 20, opts: .standalone)
        let x = tree.currentNode
        try ins(&tree, &doc, pos: 1, ch: "y", at: 30, opts: .standalone)
        try ins(&tree, &doc, pos: 2, ch: "z", at: 40, opts: .standalone)
        XCTAssertLessThanOrEqual(tree.transactionCount, 3)
        XCTAssertTrue(tree.contains(x))
        XCTAssertFalse(tree.contains(a))
        XCTAssertThrowsError(try tree.jumpTo(a)) { error in
            XCTAssertEqual(error as? UndoError, .prunedNode(a))
        }
        XCTAssertEqual(doc, ["x", "y", "z"])
    }

    // undo.rs::pruning_single_chain_creates_new_root
    func testPruningSingleChain() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(
            initialSelection: 0,
            config: UndoConfig(maxTransactions: 2, maxEdits: 100, groupWindowMs: 300))
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0, opts: .standalone)
        try ins(&tree, &doc, pos: 1, ch: "b", at: 10, opts: .standalone)
        let rootBefore = tree.rootNode
        try ins(&tree, &doc, pos: 2, ch: "c", at: 20, opts: .standalone)
        XCTAssertEqual(tree.transactionCount, 2)
        XCTAssertNotEqual(tree.rootNode, rootBefore)
        XCTAssertNil(tree.transaction(tree.rootNode))
        let step = tree.undo()!
        applyStep(&doc, step)
        XCTAssertEqual(doc, ["a", "b"])
        let step2 = tree.undo()!
        applyStep(&doc, step2)
        XCTAssertEqual(doc, ["a"])
        XCTAssertEqual(step2.selection, 1)
        XCTAssertNil(tree.undo())
    }

    // undo.rs::jump_to_moves_across_branches_via_lca
    func testJumpToAcrossBranches() throws {
        var doc: [Character] = []
        var tree = UndoTree<TextEdit, Int>(initialSelection: 0)
        try ins(&tree, &doc, pos: 0, ch: "a", at: 0, opts: .standalone)
        let a = tree.currentNode
        try ins(&tree, &doc, pos: 1, ch: "b", at: 10, opts: .standalone)
        let ab = tree.currentNode
        let u = tree.undo()!
        applyStep(&doc, u)
        let u2 = tree.undo()!
        applyStep(&doc, u2)
        try ins(&tree, &doc, pos: 0, ch: "c", at: 20, opts: .standalone)
        let c = tree.currentNode
        // jump from c to ab: undo c, redo a, redo b
        let step = try tree.jumpTo(ab)
        for e in step.edits { applyTextEdit(&doc, e) }
        XCTAssertEqual(doc, ["a", "b"])
        let back = try tree.jumpTo(c)
        for e in back.edits { applyTextEdit(&doc, e) }
        XCTAssertEqual(doc, ["c"])
        let _ = a
    }
}
