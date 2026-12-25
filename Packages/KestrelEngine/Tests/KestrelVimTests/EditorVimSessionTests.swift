import KestrelEditor
// Focused tests for EditorVimSession: Editor-backed single text/undo
// authority, external sync, coordinate conversions and hooks.
import XCTest

@testable import KestrelVim

final class EditorVimSessionTests: XCTestCase {
    func testEditsGoDirectlyIntoEditorBufferAndUndoTree() throws {
        let editor = Editor.fromText("hello world")
        let session = EditorVimSession(editor: editor)
        XCTAssertEqual(session.vimState.text, "hello world")
        XCTAssertFalse(editor.isDirty)
        let r = session.feed("dw")
        XCTAssertEqual(editor.buffer.text, "world")
        XCTAssertEqual(session.vimState.text, "world")
        XCTAssertTrue(r.bufferChanged)
        XCTAssertFalse(r.appliedEdits.isEmpty)
        XCTAssertEqual(r.appliedEdits, [Edit(range: 0..<6, text: "")])
        XCTAssertEqual(r.mode, .normal)
        XCTAssertEqual(session.cursor, 0)
        XCTAssertEqual(r.selections.asSlice.first?.head, 0)
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(editor.canUndo)
        // Editor itself undoes the Vim edit (single authority).
        let undone = try editor.handle(.undo)
        XCTAssertTrue(undone.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "hello world")
        XCTAssertFalse(editor.isDirty)
        XCTAssertFalse(editor.canUndo)
        let synced = session.syncFromEditor()
        XCTAssertEqual(session.vimState.text, "hello world")
        XCTAssertEqual(synced.cursor, 0)
        XCTAssertEqual(editor.selections.asSlice.first?.head, 0)
    }

    func testSingleUndoStepPerInsertSession() throws {
        let editor = Editor.fromText("base")
        let session = EditorVimSession(editor: editor)
        // Feed one key at a time like a real keyboard.
        for k in ["i", "a", "b", "c", "<Esc>"] {
            _ = session.feed(k)
        }
        XCTAssertEqual(editor.buffer.text, "abcbase")
        XCTAssertEqual(session.vimState.text, "abcbase")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        let undone = try editor.handle(.undo)
        XCTAssertTrue(undone.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "base")
        XCTAssertFalse(editor.canUndo)
        XCTAssertFalse(editor.isDirty)
        session.syncFromEditor()
        XCTAssertEqual(session.vimState.text, "base")
    }

    func testSingleUndoStepPerChangeOperatorAndCountInsert() throws {
        let editor = Editor.fromText("hello world")
        let session = EditorVimSession(editor: editor)
        for k in ["c", "i", "w", "f", "o", "o", "<Esc>"] { _ = session.feed(k) }
        XCTAssertEqual(editor.buffer.text, "foo world")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        let undone = try editor.handle(.undo)
        XCTAssertTrue(undone.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "hello world")
        session.syncFromEditor()
        XCTAssertEqual(session.vimState.text, "hello world")

        let editor2 = Editor.fromText("x")
        let session2 = EditorVimSession(editor: editor2)
        for k in ["2", "i", "h", "e", "y", "<Esc>"] { _ = session2.feed(k) }
        XCTAssertEqual(editor2.buffer.text, "heyheyx")
        XCTAssertEqual(editor2.undoTree.transactionCount, 1)
        let u2 = try editor2.handle(.undo)
        XCTAssertTrue(u2.bufferChanged)
        XCTAssertEqual(editor2.buffer.text, "x")
    }

    func testUndoRedoKeysRouteThroughEditor() throws {
        let editor = Editor.fromText("one\ntwo")
        let session = EditorVimSession(editor: editor)
        _ = session.feed("dd")
        XCTAssertEqual(editor.buffer.text, "two")
        do {
            let r = session.feed("u")
            XCTAssertEqual(editor.buffer.text, "one\ntwo")
            XCTAssertEqual(session.vimState.text, "one\ntwo")
            XCTAssertTrue(r.bufferChanged)
            XCTAssertFalse(r.appliedEdits.isEmpty)
            XCTAssertTrue(editor.canRedo)
        }
        let r2 = session.feed("<C-r>")
        XCTAssertEqual(editor.buffer.text, "two")
        XCTAssertEqual(session.vimState.text, "two")
        XCTAssertTrue(r2.bufferChanged)
        let r3 = session.feed("u")
        XCTAssertEqual(editor.buffer.text, "one\ntwo")
        XCTAssertTrue(r3.bufferChanged)
        // Ex `:undo` routes through doUndo -> external handler too.
        let r4 = session.runEx("redo")
        XCTAssertEqual(editor.buffer.text, "two")
        XCTAssertTrue(r4.bufferChanged)
    }

    func testExternalEditorEditsSyncWithoutClearingUndoOrBaseline() throws {
        let editor = Editor.fromText("hello")
        let session = EditorVimSession(editor: editor)
        let baseline = editor.savedBaselineFingerprint
        XCTAssertNotNil(baseline)
        let out = try editor.applyReplaceRange(
            0..<5, "HELLO", selectionsAfter: SelectionSet([.cursor(3)]),
            groupableTyping: false)
        XCTAssertTrue(out.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "HELLO")
        XCTAssertTrue(editor.isDirty)
        // The session pulls the external edit + selection lazily on feed.
        let r = session.feed("h")
        XCTAssertEqual(session.vimState.text, "HELLO")
        XCTAssertEqual(editor.buffer.text, "HELLO")
        XCTAssertEqual(session.cursor, 2)
        XCTAssertEqual(r.selections.asSlice.first?.head, 2)
        XCTAssertEqual(editor.savedBaselineFingerprint, baseline)
        XCTAssertTrue(editor.canUndo)
        // External Editor edit still undoable after session sync.
        let undone = try editor.handle(.undo)
        XCTAssertTrue(undone.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "hello")
        session.syncFromEditor()
        XCTAssertEqual(session.vimState.text, "hello")
        XCTAssertEqual(session.cursor, 0)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(editor.savedBaselineFingerprint, baseline)
    }

    func testExternalEditorSelectionChangeSyncsCursor() throws {
        let editor = Editor.fromText("abcdef")
        let session = EditorVimSession(editor: editor)
        _ = session.feed("l")
        XCTAssertEqual(session.cursor, 1)
        XCTAssertEqual(editor.selections.asSlice.first?.head, 1)
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(4)])))
        let r = session.feed("l")
        XCTAssertEqual(r.cursor, 5)
        XCTAssertEqual(editor.selections.asSlice.first?.head, 5)
        // Editing via Vim now uses the synced cursor.
        let d = session.feed("x")
        XCTAssertEqual(editor.buffer.text, "abcde")
        XCTAssertEqual(d.cursor, 4)
    }

    func testUTF16ScalarAndGraphemeOffsets() {
        let editor = Editor.fromText("a😀b漢")
        let session = EditorVimSession(editor: editor)
        XCTAssertEqual(editor.buffer.lenChars, 4)
        XCTAssertEqual(editor.buffer.charToUTF16(0), 0)
        XCTAssertEqual(editor.buffer.lenUTF16, 5)
        XCTAssertEqual(session.cursor, 0)
        XCTAssertEqual(session.cursorUTF16(), 0)
        var r = session.feed("l")
        XCTAssertEqual(r.cursor, 1)
        XCTAssertEqual(r.cursorUTF16, 1)
        XCTAssertEqual(r.selections.asSlice.first?.head, 1)
        r = session.feed("l")
        XCTAssertEqual(r.cursor, 2)
        XCTAssertEqual(r.cursorUTF16, 3)
        r = session.feed("l")
        XCTAssertEqual(r.cursor, 3)
        XCTAssertEqual(r.cursorUTF16, 4)
        // Delete the CJK scalar at 3: applied patch is scalar-offset based.
        let x = session.feed("x")
        XCTAssertEqual(editor.buffer.text, "a😀b")
        XCTAssertEqual(x.appliedEdits, [Edit(range: 3..<4, text: "")])
        XCTAssertEqual(x.cursor, 2)
        XCTAssertEqual(x.cursorUTF16, 3)
        // UTF-16 boundary API.
        let c = session.setCursorUTF16(1)
        XCTAssertEqual(c.cursor, 1)
        XCTAssertEqual(session.cursorUTF16(), 1)
        let c2 = session.setCursorUTF16(3)
        XCTAssertEqual(c2.cursor, 2)
        XCTAssertEqual(session.cursorUTF16(), 3)
        // Delete emoji (one scalar, two UTF-16 units).
        _ = session.setCursor(1)
        let x2 = session.feed("x")
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertEqual(x2.appliedEdits, [Edit(range: 1..<2, text: "")])
        XCTAssertEqual(session.cursor, 1)
        XCTAssertEqual(session.cursorUTF16(), 1)
        XCTAssertEqual(editor.buffer.lenUTF16, 2)
        // Insert a grapheme cluster (emoji + combining) through insert mode.
        let editor2 = Editor.fromText("ab")
        let s2 = EditorVimSession(editor: editor2)
        _ = s2.feed("i😀<Esc>")
        XCTAssertEqual(editor2.buffer.text, "😀ab")
        XCTAssertEqual(s2.cursor, 0)
        XCTAssertEqual(s2.cursorUTF16(), 0)
        let mv = s2.feed("l")
        XCTAssertEqual(mv.cursor, 1)
        XCTAssertEqual(mv.cursorUTF16, 2)
        XCTAssertEqual(editor2.buffer.text, "😀ab")
    }

    func testCRLFPreservationAndUndo() throws {
        let editor = Editor.fromText("one\r\ntwo\r\nthree")
        let session = EditorVimSession(editor: editor)
        let j = session.feed("j")
        XCTAssertEqual(session.cursor, 5)
        XCTAssertEqual(j.cursorUTF16, 5)
        let dollar = session.feed("$")
        XCTAssertEqual(dollar.cursor, 7)  // last content char, not '\r'
        let x = session.feed("x")
        XCTAssertEqual(editor.buffer.text, "one\r\ntw\r\nthree")
        XCTAssertEqual(x.cursor, 6)
        let und = session.feed("u")
        XCTAssertTrue(und.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "one\r\ntwo\r\nthree")
        let dd = session.feed("dd")
        XCTAssertEqual(editor.buffer.text, "one\r\nthree")
        let ddu = session.feed("u")
        XCTAssertTrue(ddu.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "one\r\ntwo\r\nthree")
    }

    func testExCommandMessagesAndPendingInput() {
        let editor = Editor.fromText("foo bar foo")
        let session = EditorVimSession(editor: editor)
        var r = session.feed(":")
        XCTAssertEqual(r.pendingCommand, ":")
        r = session.feed("s/foo/baz/g")
        XCTAssertEqual(r.pendingCommand, ":s/foo/baz/g")
        r = session.feed("<CR>")
        XCTAssertNil(r.pendingCommand)
        XCTAssertEqual(editor.buffer.text, "baz bar baz")
        XCTAssertTrue(r.bufferChanged)
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        let und = session.feed("u")
        XCTAssertTrue(und.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "foo bar foo")
    }

    func testVimrcOptionsAndIndentAndFoldHooks() {
        let editor = Editor.fromText("ABC\nxyz")
        let session = EditorVimSession(editor: editor)
        let diag = session.loadIdeavimrc("set ignorecase\nset shiftwidth=3\n")
        XCTAssertTrue(diag.isEmpty)
        let found = session.feed("/abc<CR>")
        XCTAssertEqual(found.cursor, 0)
        XCTAssertEqual(session.vimState.search.pattern, "abc")
        XCTAssertTrue(session.feed("u").appliedEdits.isEmpty)  // motion only

        let editor2 = Editor.fromText("x\ny")
        let s2 = EditorVimSession(editor: editor2)
        s2.setIndentProvider { ctx in ctx.isEqualReindent ? "  " : "    " }
        _ = s2.feed("oZ<Esc>")
        XCTAssertEqual(editor2.buffer.text, "x\n    Z\ny")

        let editor3 = Editor.fromText("a\nb\nc\nd\ne")
        let s3 = EditorVimSession(editor: editor3)
        XCTAssertTrue(s3.setFoldRows([(1, 2)], closed: true))
        let r1 = s3.feed("j")
        XCTAssertEqual(s3.cursor, 2)  // line 1 header "b"
        let r2 = s3.feed("j")
        XCTAssertEqual(r2.cursor, 6)  // skips hidden line 2, lands line 3 "d"
        let r3 = s3.feed("k")
        XCTAssertEqual(r3.cursor, 2)
        XCTAssertFalse(s3.vimState.hiddenFoldLines().isEmpty)
        _ = r1
    }

    // MARK: - Issue #131/#183: Reset to Will's defaults never mutates text

    func testShippedResetFromNormalLeavesBufferUnchanged() {
        let editor = Editor.fromText("alpha beta\ngamma")
        let session = EditorVimSession(editor: editor)
        _ = session.loadShippedIdeavimrc()
        _ = session.feed("l")
        let before = editor.buffer.text
        let cursorBefore = session.cursor
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty, "shipped defaults parse cleanly")
        XCTAssertEqual(editor.buffer.text, before)
        XCTAssertEqual(session.cursor, cursorBefore)
        XCTAssertEqual(session.vimState.mode, .normal)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertFalse(editor.isDirty)
    }

    func testShippedResetFromInsertLeavesBufferUnchanged() {
        let editor = Editor.fromText("base")
        let session = EditorVimSession(editor: editor)
        _ = session.loadShippedIdeavimrc()
        _ = session.feed("i")
        _ = session.feed("ab")
        let before = editor.buffer.text
        XCTAssertEqual(before, "abbase")
        let cursorBefore = session.cursor
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty)
        XCTAssertEqual(editor.buffer.text, before, "reset while typing must not corrupt the buffer")
        XCTAssertEqual(session.cursor, cursorBefore)
        XCTAssertEqual(session.vimState.mode, .insert)
        XCTAssertEqual(editor.undoTree.transactionCount, 0, "reset adds no undo step")
        // The same Insert session continues and undoes as one step.
        _ = session.feed("c<Esc>")
        XCTAssertEqual(editor.buffer.text, "abcbase")
        XCTAssertEqual(editor.undoTree.transactionCount, 1,
                       "reset added no undo step: the session is still one undo entry")
        _ = session.feed("u")
        XCTAssertEqual(editor.buffer.text, "base")
    }

    func testShippedResetFromReplaceLeavesBufferUnchanged() {
        let editor = Editor.fromText("abcdef")
        let session = EditorVimSession(editor: editor)
        _ = session.loadShippedIdeavimrc()
        _ = session.feed("R")
        _ = session.feed("X")
        let before = editor.buffer.text
        XCTAssertEqual(before, "Xbcdef")
        let cursorBefore = session.cursor
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty)
        XCTAssertEqual(editor.buffer.text, before)
        XCTAssertEqual(session.cursor, cursorBefore)
        XCTAssertEqual(session.vimState.mode, .replace)
        XCTAssertEqual(editor.undoTree.transactionCount, 0, "reset adds no undo step")
        _ = session.feed("Y<Esc>")
        XCTAssertEqual(editor.buffer.text, "XYcdef")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        _ = session.feed("u")
        XCTAssertEqual(editor.buffer.text, "abcdef")
    }

    func testShippedResetWithPendingOperatorLeavesBufferUnchanged() {
        let editor = Editor.fromText("hello world")
        let session = EditorVimSession(editor: editor)
        _ = session.loadIdeavimrc("set number\n")
        _ = session.feed("d")
        XCTAssertEqual(session.vimState.pendingOperatorValue()?.keys, "d")
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty)
        XCTAssertEqual(editor.buffer.text, "hello world")
        XCTAssertEqual(session.vimState.mode, .normal)
        XCTAssertEqual(session.vimState.pendingOperatorValue()?.keys, "d")
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        _ = session.feed("w")
        XCTAssertEqual(editor.buffer.text, "world", "pending delete operator still applies")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
    }

    func testShippedResetWithPendingCountLeavesBufferUnchanged() {
        let editor = Editor.fromText("one two three four")
        let session = EditorVimSession(editor: editor)
        _ = session.loadShippedIdeavimrc()
        _ = session.feed("2")
        XCTAssertEqual(session.vimState.typedCount(), 2)
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty)
        XCTAssertEqual(editor.buffer.text, "one two three four")
        XCTAssertEqual(session.vimState.mode, .normal)
        XCTAssertEqual(session.vimState.typedCount(), 2)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        _ = session.feed("w")
        XCTAssertEqual(session.cursor, 8, "pending count 2 applies to the next motion")
        XCTAssertEqual(editor.buffer.text, "one two three four")
    }

    func testShippedResetWithPendingMarkLeavesBufferUnchanged() {
        let editor = Editor.fromText("alpha\nbeta\ngamma")
        let session = EditorVimSession(editor: editor)
        _ = session.loadShippedIdeavimrc()
        _ = session.feed("jma")
        _ = session.feed("gg")
        _ = session.feed("'")
        XCTAssertEqual(session.vimState.pendingMarkValue(), "'")
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty)
        XCTAssertEqual(editor.buffer.text, "alpha\nbeta\ngamma")
        XCTAssertEqual(session.vimState.mode, .normal)
        XCTAssertEqual(session.vimState.pendingMarkValue(), "'")
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        _ = session.feed("a")
        XCTAssertEqual(session.cursor, 6, "pending mark jump still lands on line 2")
        XCTAssertEqual(editor.buffer.text, "alpha\nbeta\ngamma")
    }

    func testShippedResetWithPendingBracketLeavesBufferUnchanged() {
        let editor = Editor.fromText("alpha\n{\nbeta")
        let session = EditorVimSession(editor: editor)
        // A user config without the shipped `]b`/`]d`/`]h` mapping prefixes
        // lets `]` sit as a pending bracket motion; reset restores the
        // shipped mappings but must preserve the pending motion.
        _ = session.loadIdeavimrc("set number\n")
        _ = session.feed("]")
        let diagnostics = session.loadShippedIdeavimrc()
        XCTAssertTrue(diagnostics.isEmpty)
        XCTAssertEqual(editor.buffer.text, "alpha\n{\nbeta")
        XCTAssertEqual(session.vimState.mode, .normal)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        _ = session.feed("]")
        XCTAssertEqual(session.cursor, 6, "pending bracket motion still completes")
        XCTAssertEqual(editor.buffer.text, "alpha\n{\nbeta")
    }

    func testMultiCursorExternalSelectionUsesPrimary() throws {
        let editor = Editor.fromText("abcdef")
        let session = EditorVimSession(editor: editor)
        let set = SelectionSet([.cursor(1), .cursor(4)])
        _ = try editor.handle(.setSelections(set))
        let r = session.syncFromEditor()
        XCTAssertEqual(r.cursor, 1)
        let l = session.feed("l")
        XCTAssertEqual(l.cursor, 2)
        XCTAssertEqual(editor.selections.asSlice.first?.head, 2)
    }
}
