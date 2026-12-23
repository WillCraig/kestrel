import XCTest
import KestrelBuffer
import KestrelEditor
import KestrelSyntax
import KestrelTheme

@testable import Kestrel

/// U1a NativeEditorDocument authority foundation tests (cutover plan
/// Stage U1; architecture §6.7 one-document authority).
final class NativeEditorDocumentTests: XCTestCase {
    private func cursor(_ document: NativeEditorDocument, _ offset: Int) throws {
        _ = try document.setCursor(at: offset)
    }

    private func select(_ document: NativeEditorDocument, _ anchor: Int, _ head: Int) throws {
        _ = try document.setSelection(anchor: anchor, head: head)
    }

    private func selectAll(_ document: NativeEditorDocument) throws {
        _ = try document.setSelection(anchor: 0, head: document.charCount)
    }

    private func foldRange(
        _ document: NativeEditorDocument, startRow: Int, endRow: Int
    ) -> KestrelSyntax.FoldRange {
        let buffer = document.editor.buffer
        let startChar = buffer.lineStartChar(startRow)
        let nextStart = endRow + 1 < buffer.lineCount
            ? buffer.lineStartChar(endRow + 1) : buffer.lenChars
        let endChar = nextStart > startChar
            && buffer.slice((nextStart - 1)..<nextStart) == "\n"
            ? nextStart - 1 : nextStart
        return KestrelSyntax.FoldRange(
            startByte: buffer.charToByte(startChar),
            endByte: buffer.charToByte(endChar),
            startRow: startRow,
            endRow: endRow)
    }

    // MARK: - Baseline initialization and dirty/external verdicts

    func testInitialBaselinesMatchShellEditorDocumentSemantics() throws {
        // Default / savedText == text: clean baseline present.
        let clean = NativeEditorDocument(path: "/tmp/clean.txt", text: "hello\n")
        XCTAssertEqual(clean.id, "/tmp/clean.txt")
        XCTAssertEqual(clean.text, "hello\n")
        XCTAssertTrue(clean.hasSavedBaseline)
        XCTAssertNotNil(clean.savedBaselineFingerprint)
        XCTAssertFalse(clean.isDirty)
        XCTAssertEqual(clean.checkExternalChange(diskBytes: Array("hello\n".utf8)), .unchanged)
        XCTAssertEqual(clean.checkExternalChange(diskBytes: Array("changed\n".utf8)), .externalOnly)
        XCTAssertEqual(clean.checkExternalChange(diskBytes: nil), .deleted)

        let explicitSame = NativeEditorDocument(
            path: "/tmp/same.txt", text: "same", savedText: "same")
        XCTAssertFalse(explicitSame.isDirty)
        XCTAssertTrue(explicitSame.hasSavedBaseline)

        // Explicit absent baseline via legacy isDirty flag / savedText nil.
        let carried = NativeEditorDocument(
            path: "/tmp/carried.txt", text: "carried", isDirty: true)
        XCTAssertFalse(carried.hasSavedBaseline)
        XCTAssertNil(carried.savedBaselineFingerprint)
        XCTAssertTrue(carried.isDirty, "no-baseline carried text always reads dirty")
        XCTAssertEqual(carried.checkExternalChange(diskBytes: Array("carried".utf8)), .unchanged)
        XCTAssertEqual(carried.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)
        XCTAssertEqual(carried.checkExternalChange(diskBytes: nil), .deleted)
        carried.markSaved()
        XCTAssertTrue(carried.hasSavedBaseline)
        XCTAssertFalse(carried.isDirty)
        XCTAssertEqual(carried.checkExternalChange(diskBytes: Array("carried".utf8)), .unchanged)
        XCTAssertEqual(carried.checkExternalChange(diskBytes: Array("other".utf8)), .externalOnly)

        let emptyAbsent = NativeEditorDocument(
            path: "/tmp/empty.txt", text: "", baseline: .absent)
        XCTAssertFalse(emptyAbsent.hasSavedBaseline)
        XCTAssertTrue(emptyAbsent.isDirty)
        XCTAssertEqual(emptyAbsent.checkExternalChange(diskBytes: []), .unchanged)
        XCTAssertEqual(emptyAbsent.checkExternalChange(diskBytes: Array("x".utf8)), .conflict)

        // Explicit savedText differing from the live text: baseline present
        // but dirty, and external classification uses that baseline.
        let dirtySaved = NativeEditorDocument(
            path: "/tmp/dirty.txt", text: "live", savedText: "saved")
        XCTAssertTrue(dirtySaved.hasSavedBaseline)
        XCTAssertTrue(dirtySaved.isDirty)
        XCTAssertEqual(dirtySaved.text, "live")
        XCTAssertTrue(
            dirtySaved.savedBaselineFingerprint!.matchesContent(
                SavedFingerprint.fromDiskBytes(Array("saved".utf8))))
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: Array("saved".utf8)), .localOnly)
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: Array("live".utf8)), .unchanged)
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: nil), .deleted)

        // Editing back to the saved baseline content reads clean via the
        // engine content hash fallback; editing away reads dirty again.
        _ = try dirtySaved.replaceRange(
            0..<4, with: "saved", selectionsAfter: SelectionSet([.cursor(5)]))
        XCTAssertEqual(dirtySaved.text, "saved")
        XCTAssertFalse(dirtySaved.isDirty)
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: Array("saved".utf8)), .unchanged)
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: Array("live".utf8)), .externalOnly)
        _ = try dirtySaved.insertText("!")
        XCTAssertTrue(dirtySaved.isDirty)
        XCTAssertEqual(dirtySaved.checkExternalChange(diskBytes: Array("saved".utf8)), .localOnly)
    }

    func testPathAndIdentityMetadataRenameKeepsLiveBaseline() throws {
        let document = NativeEditorDocument(
            path: "/tmp/old.swift", text: "let x = 1\n", savedText: "let x = 1\n")
        _ = try document.insertText("// edited\n")
        XCTAssertTrue(document.isDirty)
        document.path = "/tmp/new.swift"
        XCTAssertEqual(document.id, "/tmp/new.swift")
        XCTAssertEqual(document.path, "/tmp/new.swift")
        XCTAssertEqual(document.text, "// edited\nlet x = 1\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("let x = 1\n".utf8)), .localOnly)
    }

    func testAdoptAndClearBaselineWithoutChangingLiveState() throws {
        let document = NativeEditorDocument(path: "/tmp/p", text: "base")
        try selectAll(document)
        _ = try document.paste("BASE!")
        try cursor(document, 2)
        let transactionCount = document.undoTree.transactionCount
        let pendingEdits = document.undoTree.pendingEditCount
        let selectionsBefore = document.selections

        XCTAssertTrue(document.adoptSavedBaseline(text: "base"))
        XCTAssertEqual(document.text, "BASE!")
        XCTAssertEqual(document.selections, selectionsBefore)
        XCTAssertEqual(document.undoTree.transactionCount, transactionCount)
        XCTAssertEqual(document.undoTree.pendingEditCount, pendingEdits)
        XCTAssertTrue(document.hasSavedBaseline)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("base".utf8)), .localOnly)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("BASE!".utf8)), .unchanged)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)

        // Bytes adoption decodes like external checks (UTF-16LE BOM here).
        let utf16Saved: [UInt8] = [0xFF, 0xFE]
            + Array("base".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        XCTAssertTrue(document.adoptSavedBaseline(bytes: utf16Saved))
        XCTAssertEqual(document.checkExternalChange(diskBytes: utf16Saved), .localOnly)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("base".utf8)), .localOnly)

        // Undo back to content matching the adopted baseline cleans.
        _ = try document.undo()
        XCTAssertEqual(document.text, "base")
        XCTAssertFalse(document.isDirty)
        _ = try document.redo()
        XCTAssertEqual(document.text, "BASE!")
        XCTAssertTrue(document.isDirty)

        // Clearing requests absence (always dirty, no-baseline truth table).
        document.clearSavedBaseline()
        XCTAssertFalse(document.hasSavedBaseline)
        XCTAssertNil(document.savedBaselineFingerprint)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("BASE!".utf8)), .unchanged)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("base".utf8)), .conflict)
        XCTAssertEqual(document.checkExternalChange(diskBytes: nil), .deleted)
    }

    // MARK: - Selection and UTF-16 mapping

    func testSelectionAndUTF16MappingWithAstralAndCombiningText() throws {
        let document = NativeEditorDocument(path: "/tmp/emoji", text: "a😀b")
        XCTAssertEqual(document.charCount, 3)
        XCTAssertEqual(document.utf16Count, 4)
        XCTAssertEqual(document.utf16Offset(forCharIndex: 0), 0)
        XCTAssertEqual(document.utf16Offset(forCharIndex: 1), 1)
        XCTAssertEqual(document.utf16Offset(forCharIndex: 2), 3)
        XCTAssertEqual(document.utf16Offset(forCharIndex: 3), 4)
        XCTAssertEqual(document.charIndex(forUTF16Offset: 2), 1,
                       "mid-surrogate offsets snap to the scalar start")
        XCTAssertEqual(document.charIndex(forUTF16Offset: 3), 2)
        XCTAssertEqual(document.charIndex(forUTF16Offset: -4), 0)
        XCTAssertEqual(document.charIndex(forUTF16Offset: 99), 3)
        XCTAssertEqual(document.charRange(forUTF16Range: 1..<3), 1..<2)
        XCTAssertEqual(document.utf16Range(forCharRange: 1..<2), 1..<3)

        _ = try document.setSelections(utf16Ranges: [1..<4])
        XCTAssertEqual(document.primarySelectionRange, 1..<3)
        XCTAssertEqual(document.primarySelectionUTF16Range, 1..<4)
        XCTAssertEqual(document.primarySelection, Selection(anchor: 1, head: 3))

        _ = try document.setSelection(anchor: 3, head: 1)
        XCTAssertEqual(document.primarySelectionRange, 1..<3)
        XCTAssertEqual(document.primarySelectionUTF16Range, 1..<4)

        _ = try document.setCursor(at: 2)
        XCTAssertEqual(document.selections, SelectionSet([.cursor(2)]))
        XCTAssertEqual(document.primarySelectionRange, 2..<2)
        XCTAssertEqual(document.primarySelectionUTF16Range, 3..<3)

        _ = try document.move(.graphemeLeft)
        XCTAssertEqual(document.primarySelection, .cursor(1))
        _ = try document.move(.graphemeRight)
        XCTAssertEqual(document.primarySelection, .cursor(2))

        // Scalar offsets, not grapheme clusters: e + combining acute is
        // two scalars (2 chars) but one Character.
        let combining = NativeEditorDocument(path: "/tmp/combining", text: "e\u{301}!")
        XCTAssertEqual(combining.charCount, 3)
        XCTAssertEqual(combining.utf16Count, 3)
        XCTAssertEqual(combining.utf16Offset(forCharIndex: 2), 2)
        XCTAssertEqual(combining.charIndex(forUTF16Offset: 2), 2)
        XCTAssertEqual(combining.charRange(forUTF16Range: 0..<2), 0..<2)
        XCTAssertEqual(combining.utf16Range(forCharRange: 0..<2), 0..<2)
        _ = try combining.setSelections(utf16Ranges: [0..<2])
        XCTAssertEqual(combining.primarySelectionRange, 0..<2)
    }

    // MARK: - Editing and undo grouping

    func testTypingGroupFlushUndoRedoAndSelections() throws {
        let document = NativeEditorDocument(path: "/tmp/edit", text: "hello")
        try cursor(document, 5)
        _ = try document.insertText("a")
        _ = try document.insertText("b")
        XCTAssertEqual(document.text, "helloab")
        XCTAssertEqual(document.undoTree.pendingEditCount, 2)
        XCTAssertEqual(document.undoTree.transactionCount, 0)
        XCTAssertTrue(document.canUndo)
        XCTAssertFalse(document.canRedo)

        XCTAssertNotNil(document.flushUndoGroup())
        XCTAssertEqual(document.undoTree.pendingEditCount, 0)
        XCTAssertEqual(document.undoTree.transactionCount, 1)

        _ = try document.insertText("c")
        XCTAssertEqual(document.undoTree.pendingEditCount, 1)
        XCTAssertEqual(document.undoTree.transactionCount, 1)

        _ = try document.undo()
        XCTAssertEqual(document.text, "helloab")
        XCTAssertEqual(document.primarySelectionRange, 7..<7)
        XCTAssertTrue(document.canRedo)
        _ = try document.undo()
        XCTAssertEqual(document.text, "hello")
        XCTAssertEqual(document.primarySelectionRange, 5..<5)
        _ = try document.redo()
        XCTAssertEqual(document.text, "helloab")
        XCTAssertEqual(document.primarySelectionRange, 7..<7)
        _ = try document.redo()
        XCTAssertEqual(document.text, "helloabc")
        XCTAssertEqual(document.primarySelectionRange, 8..<8)
        XCTAssertFalse(document.canRedo)
    }

    func testReplaceRangeAndHunksAreSingleUndoSteps() throws {
        let document = NativeEditorDocument(path: "/tmp/replace", text: "hello world")
        try cursor(document, 5)
        let outcome = try document.replaceRange(
            0..<5, with: "HI", selectionsAfter: SelectionSet([.cursor(2)]))
        XCTAssertEqual(document.text, "HI world")
        XCTAssertEqual(outcome.selections, SelectionSet([.cursor(2)]))
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(document.primarySelectionRange, 2..<2)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        _ = try document.undo()
        XCTAssertEqual(document.text, "hello world")
        XCTAssertEqual(document.primarySelectionRange, 5..<5,
                       "undo restores the pre-edit selection")

        let hunks = NativeEditorDocument(path: "/tmp/hunks", text: "abcd")
        try cursor(hunks, 0)
        let hunkOutcome = try hunks.replaceHunks(
            [Edit(range: 0..<1, text: "A"), Edit(range: 3..<4, text: "D")],
            selectionsAfter: SelectionSet([.cursor(4)]))
        XCTAssertEqual(hunks.text, "AbcD")
        XCTAssertEqual(hunkOutcome.selections, SelectionSet([.cursor(4)]))
        XCTAssertEqual(hunks.undoTree.transactionCount, 1)
        _ = try hunks.undo()
        XCTAssertEqual(hunks.text, "abcd")
        XCTAssertEqual(hunks.primarySelectionRange, 0..<0)

        // Direct command pass-throughs (insert/paste/backspace/newline)
        // use the same undo authority.
        let commands = NativeEditorDocument(path: "/tmp/cmd", text: "ab")
        try cursor(commands, 1)
        _ = try commands.insertNewline()
        XCTAssertEqual(commands.text, "a\nb")
        _ = try commands.backspace()
        XCTAssertEqual(commands.text, "ab")
        _ = try commands.deleteForward()
        XCTAssertEqual(commands.text, "a")
        _ = try commands.paste("!")
        XCTAssertEqual(commands.text, "a!")
        XCTAssertTrue(commands.canUndo)
        XCTAssertFalse(commands.isDirty == false,
                       "edited document stays dirty against its clean baseline")
    }

    // MARK: - Save capture, boundaries and stale marks

    func testCaptureSaveBytesFlushesTypingGroupAndSaveBoundary() throws {
        let document = NativeEditorDocument(path: "/tmp/save", text: "")
        _ = try document.insertText("a")
        XCTAssertEqual(document.undoTree.pendingEditCount, 1)
        XCTAssertTrue(document.isDirty)

        XCTAssertEqual(document.captureSaveBytes(), Array("a".utf8))
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertEqual(document.undoTree.pendingEditCount, 0)
        XCTAssertTrue(document.hasPendingSaveCapture)
        XCTAssertTrue(document.isDirty, "capture alone does not mark saved")

        document.markSaved()
        XCTAssertFalse(document.hasPendingSaveCapture)
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("a".utf8)), .unchanged)

        // Typing immediately after save cannot coalesce across the boundary.
        _ = try document.insertText("b")
        XCTAssertEqual(document.text, "ab")
        _ = try document.undo()
        XCTAssertEqual(document.text, "a")
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(document.undoTree.transactionCount, 2)

        // Synchronous save without captureSaveBytes also flushes at markSaved.
        let sync = NativeEditorDocument(path: "/tmp/sync", text: "")
        _ = try sync.insertText("a")
        sync.markSaved()
        XCTAssertFalse(sync.isDirty)
        XCTAssertEqual(sync.undoTree.transactionCount, 1)
        _ = try sync.insertText("b")
        _ = try sync.undo()
        XCTAssertEqual(sync.text, "a")
        XCTAssertFalse(sync.isDirty)
    }

    func testAsyncSaveStaleMarkAndDiscardPreserveRules() throws {
        let document = NativeEditorDocument(path: "/tmp/async", text: "abc")
        try cursor(document, 3)
        XCTAssertEqual(document.captureSaveBytes(), Array("abc".utf8))
        _ = try document.insertText("!")
        XCTAssertEqual(document.text, "abc!")
        XCTAssertTrue(document.isDirty)

        document.markSaved()
        XCTAssertTrue(document.isDirty, "stale mark must not adopt the live buffer")
        XCTAssertTrue(document.hasPendingSaveCapture)
        XCTAssertEqual(document.undoTree.transactionCount, 1)

        // The stale mark still flushed the typing group: the next edit
        // undoes independently of the in-flight edit.
        _ = try document.insertText("?")
        XCTAssertEqual(document.text, "abc!?")
        _ = try document.undo()
        XCTAssertEqual(document.text, "abc!")
        XCTAssertTrue(document.isDirty)
        XCTAssertTrue(document.hasPendingSaveCapture)

        XCTAssertEqual(document.captureSaveBytes(), Array("abc!".utf8))
        document.markSaved()
        XCTAssertFalse(document.isDirty)
        XCTAssertFalse(document.hasPendingSaveCapture)

        // Undo away from the captured save content is dirty again.
        _ = try document.undo()
        XCTAssertEqual(document.text, "abc")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(document.checkExternalChange(diskBytes: Array("abc!".utf8)), .localOnly)

        // Synchronous save paths discard stale capture before markSaved.
        let sync = NativeEditorDocument(path: "/tmp/sync2", text: "abc")
        try cursor(sync, 3)
        _ = sync.captureSaveBytes()
        _ = try sync.insertText("!")
        XCTAssertTrue(sync.hasPendingSaveCapture)
        sync.discardPendingSave()
        XCTAssertFalse(sync.hasPendingSaveCapture)
        sync.markSaved()
        XCTAssertFalse(sync.isDirty)
        XCTAssertEqual(sync.checkExternalChange(diskBytes: Array("abc!".utf8)), .unchanged)
    }

    func testSaveCaptureCommitsActiveCompositionFirst() throws {
        let document = NativeEditorDocument(path: "/tmp/save-ime", text: "saved")
        try cursor(document, 5)
        _ = try document.updateMarkedComposition(
            with: "に", selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertTrue(document.isDirty)

        XCTAssertEqual(document.captureSaveBytes(), Array("savedに".utf8))
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertEqual(document.text, "savedに")
        XCTAssertTrue(document.hasPendingSaveCapture)
        XCTAssertEqual(document.undoTree.transactionCount, 1)

        // Composition was committed, so cancel cannot revert captured text.
        let cancel = document.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertEqual(document.text, "savedに")

        document.markSaved()
        XCTAssertFalse(document.isDirty)
        _ = try document.undo()
        XCTAssertEqual(document.text, "saved")
        XCTAssertTrue(document.isDirty)
        _ = try document.redo()
        XCTAssertEqual(document.text, "savedに")
        XCTAssertFalse(document.isDirty)
    }

    // MARK: - Folds and display-row projections

    func testFoldInstallActionsRefreshVersionAndDisplayRows() throws {
        let text = "l0\nl1\nl2\nl3\nl4\nl5"
        let document = NativeEditorDocument(path: "/tmp/folds", text: text)
        XCTAssertEqual(document.foldVersion, 0)
        XCTAssertTrue(document.foldRanges.isEmpty)

        let range = foldRange(document, startRow: 1, endRow: 3)
        XCTAssertTrue(document.setFoldRanges([range]))
        XCTAssertEqual(document.foldRanges.count, 1)
        let installedVersion = document.foldVersion
        XCTAssertGreaterThan(installedVersion, 0)
        XCTAssertFalse(document.foldState.isEffectiveClosed(document.foldRanges[0]),
                       "syntax folds install open")

        // Unchanged refresh is a no-op (no version bump).
        XCTAssertFalse(document.setFoldRanges([range]))
        XCTAssertEqual(document.foldVersion, installedVersion)

        // Closing via string action changes version and hidden rows.
        XCTAssertTrue(document.applyFoldAction("close", line: 1))
        let closedVersion = document.foldVersion
        XCTAssertGreaterThan(closedVersion, installedVersion)
        XCTAssertEqual(document.foldState.hiddenLines, [2..<4])
        XCTAssertEqual(document.displayRowCount(widthPoints: 100_000), 4)
        XCTAssertEqual(document.logicalLineForDisplayRow(1, widthPoints: 100_000), 1)
        XCTAssertEqual(document.displayRowForLogicalLine(1, widthPoints: 100_000), 1)
        XCTAssertEqual(document.displayRowForLogicalLine(2, widthPoints: 100_000), 1)
        XCTAssertEqual(document.logicalLineForDisplayRow(2, widthPoints: 100_000), 4)

        XCTAssertFalse(document.applyFoldAction("not-an-action", line: 1))
        XCTAssertEqual(document.foldVersion, closedVersion)

        // Opening returns the identity row map.
        XCTAssertTrue(document.applyFoldAction(FoldAction.open, line: 1))
        XCTAssertTrue(document.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(document.displayRowCount(widthPoints: 100_000), 6)
        XCTAssertEqual(document.displayRowForLogicalLine(2, widthPoints: 100_000), 2)

        // revealLine opens a covering closed fold and reports change.
        XCTAssertTrue(document.applyFoldAction("close", line: 1))
        XCTAssertEqual(document.foldState.hiddenLines, [2..<4])
        XCTAssertTrue(document.revealLine(2))
        XCTAssertTrue(document.foldState.hiddenLines.isEmpty)
        let afterRevealVersion = document.foldVersion
        XCTAssertFalse(document.revealLine(5))
        XCTAssertEqual(document.foldVersion, afterRevealVersion)
        XCTAssertEqual(document.displayRowCount(widthPoints: 100_000), 6)

        // setFoldEnabled/setFoldlevel/clear pass through to engine state.
        XCTAssertTrue(document.setFoldEnabled(false))
        let disabledVersion = document.foldVersion
        XCTAssertFalse(document.foldState.enabled)
        XCTAssertFalse(document.setFoldEnabled(false))
        XCTAssertEqual(document.foldVersion, disabledVersion)
        XCTAssertTrue(document.setFoldEnabled(true))
        XCTAssertTrue(document.setFoldlevel(1))
        XCTAssertEqual(document.foldState.foldlevel, 1)
        XCTAssertTrue(document.clearFoldRanges())
        XCTAssertTrue(document.foldRanges.isEmpty)
    }

    func testEditInsideClosedFoldOpensItAndUndoRemapsFolds() throws {
        let document = NativeEditorDocument(
            path: "/tmp/fold-edit", text: "l0\nl1\nl2\nl3\nl4\nl5")
        XCTAssertTrue(document.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 3),
        ]))
        XCTAssertTrue(document.applyFoldAction(.close, line: 1))
        XCTAssertEqual(document.foldState.hiddenLines, [2..<4])

        // Edit touching hidden line 2 opens the covering fold first.
        let lineStart = document.editor.buffer.lineStartChar(2)
        _ = try document.replaceRange(
            lineStart..<lineStart, with: "X",
            selectionsAfter: SelectionSet([.cursor(lineStart + 1)]))
        XCTAssertEqual(document.text, "l0\nl1\nXl2\nl3\nl4\nl5")
        XCTAssertTrue(document.foldState.hiddenLines.isEmpty,
                      "editing a hidden line reveals the covering fold")

        // Edit outside the fold remaps rows/byte anchors and keeps it closed.
        let outside = NativeEditorDocument(
            path: "/tmp/fold-outside", text: "l0\nl1\nl2\nl3\nl4")
        XCTAssertTrue(outside.setFoldRanges([
            foldRange(outside, startRow: 1, endRow: 3),
        ]))
        XCTAssertTrue(outside.applyFoldAction(.close, line: 1))
        XCTAssertEqual(outside.foldState.hiddenLines, [2..<4])
        _ = try outside.replaceRange(
            0..<0, with: "head\n", selectionsAfter: SelectionSet([.cursor(5)]))
        XCTAssertEqual(outside.text, "head\nl0\nl1\nl2\nl3\nl4")
        XCTAssertEqual(outside.foldState.hiddenLines, [3..<5],
                       "closed fold shifts down after an outside edit")
        XCTAssertEqual(outside.foldRanges.first?.startRow, 2)
        XCTAssertEqual(outside.displayRowCount(widthPoints: 100_000), 4)

        _ = try outside.undo()
        XCTAssertEqual(outside.text, "l0\nl1\nl2\nl3\nl4")
        XCTAssertEqual(outside.foldState.hiddenLines, [2..<4])
    }

    // MARK: - IME composition

    func testIMEPreviewReplaceCommitAndCancel() throws {
        let document = NativeEditorDocument(path: "/tmp/ime", text: "ab")
        try cursor(document, 2)
        let outcome = try document.updateMarkedComposition(
            with: "に", selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertNil(outcome.transaction)
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertEqual(document.text, "abに")
        XCTAssertEqual(document.markedCompositionRange, 2..<3)
        XCTAssertEqual(document.markedCompositionText, "に")
        XCTAssertEqual(document.markedCompositionUTF16Range, 2..<3)
        XCTAssertEqual(document.primarySelectionRange, 3..<3)
        XCTAssertEqual(document.undoTree.transactionCount, 0)
        XCTAssertTrue(document.isDirty)

        // Repeated update replaces the active marked span (UTF-16 mapping
        // handles an astral scalar in the new marked text).
        let second = try document.updateMarkedComposition(
            with: "😀x", selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertNil(second.transaction)
        XCTAssertEqual(document.text, "ab😀x")
        XCTAssertEqual(document.markedCompositionRange, 2..<4)
        XCTAssertEqual(document.markedCompositionText, "😀x")
        XCTAssertEqual(document.markedCompositionUTF16Range, 2..<5)
        XCTAssertEqual(document.primarySelectionRange, 3..<3,
                       "UTF-16 location 2 is right after the emoji scalar")
        XCTAssertEqual(document.undoTree.transactionCount, 0)

        let cancel = document.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertEqual(document.text, "ab")
        XCTAssertNil(document.markedCompositionRange)
        XCTAssertNil(document.markedCompositionUTF16Range)
        XCTAssertEqual(document.primarySelectionRange, 2..<2)
        XCTAssertEqual(document.undoTree.transactionCount, 0)
        XCTAssertFalse(document.isDirty)

        // Composition replacing a selection commits as one undo step.
        let replace = NativeEditorDocument(path: "/tmp/ime2", text: "hello world")
        try select(replace, 6, 11)
        _ = try replace.updateMarkedComposition(
            with: "わーるど", selectedRange16: NSRange(location: 4, length: 0))
        XCTAssertEqual(replace.text, "hello わーるど")
        _ = try replace.updateMarkedComposition(
            with: "わーるど!", selectedRange16: NSRange(location: 5, length: 0))
        XCTAssertEqual(replace.text, "hello わーるど!")
        let commit = replace.commitMarkedComposition()
        XCTAssertNotNil(commit.transaction)
        XCTAssertFalse(replace.isComposingMarkedText)
        XCTAssertEqual(replace.text, "hello わーるど!")
        XCTAssertEqual(replace.undoTree.transactionCount, 1)
        XCTAssertTrue(replace.isDirty)
        _ = try replace.undo()
        XCTAssertEqual(replace.text, "hello world")
        XCTAssertEqual(replace.primarySelectionRange, 6..<11)
        XCTAssertFalse(replace.isDirty)
        _ = try replace.redo()
        XCTAssertEqual(replace.text, "hello わーるど!")
        XCTAssertTrue(replace.isDirty)
    }

    func testPlainInsertDuringCompositionCommitsFirst() throws {
        let document = NativeEditorDocument(path: "/tmp/ime-insert", text: "ab")
        try cursor(document, 2)
        _ = try document.updateMarkedComposition(
            with: "に", selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(document.isComposingMarkedText)
        _ = try document.insertText("!")
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertEqual(document.text, "abに!")
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertEqual(document.primarySelectionRange, 4..<4)
    }

    func testCompositionCancelRestoresFoldsAndKeepsVersionMonotonic() throws {
        let document = NativeEditorDocument(
            path: "/tmp/ime-folds", text: "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertTrue(document.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 3),
        ]))
        XCTAssertTrue(document.applyFoldAction(.close, line: 1))
        XCTAssertEqual(document.foldState.hiddenLines, [2..<4])
        let foldsBefore = document.foldState
        let versionBefore = document.foldVersion
        try cursor(document, 6)

        // Preview edit at the start of hidden line 2 opens the fold and
        // advances the version without recording undo.
        _ = try document.updateMarkedComposition(
            replacing: 6..<6, with: "X",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(document.isComposingMarkedText)
        XCTAssertTrue(document.foldState.hiddenLines.isEmpty)
        let previewVersion = document.foldVersion
        XCTAssertGreaterThan(previewVersion, versionBefore)

        let cancel = document.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertEqual(document.text, "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertEqual(document.foldState.hiddenLines, [2..<4])
        XCTAssertEqual(document.foldState.ranges, foldsBefore.ranges)
        XCTAssertEqual(document.foldState.manual, foldsBefore.manual)
        XCTAssertEqual(document.foldState.foldlevel, foldsBefore.foldlevel)
        XCTAssertEqual(document.foldState.enabled, foldsBefore.enabled)
        XCTAssertGreaterThan(document.foldVersion, previewVersion,
                             "restoring a changed fold snapshot advances the cache key")
        XCTAssertGreaterThanOrEqual(document.foldVersion, versionBefore)
        XCTAssertEqual(document.primarySelectionRange, 3..<3,
                       "pre-composition selection snapped to the closed fold header")

        // Commit keeps the revealed fold and records one undo branch.
        _ = try document.updateMarkedComposition(
            replacing: 6..<6, with: "X",
            selectedRange16: NSRange(location: 1, length: 0))
        let commit = document.commitMarkedComposition()
        XCTAssertNotNil(commit.transaction)
        XCTAssertFalse(document.isComposingMarkedText)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertEqual(document.text, "l0\nl1\nXl2\nl3\nl4\n")
        XCTAssertTrue(document.foldState.hiddenLines.isEmpty)
    }

    // MARK: - Thin syntax/find pass-throughs and no second authority

    func testSyntaxHighlightAndFindPassThroughsStayOnSingleEngine() throws {
        let document = NativeEditorDocument(path: "/tmp/find", text: "alpha beta alpha")
        let highlight = KestrelSyntax.HighlightSpan(
            startByte: 0, endByte: 5, scope: .keyword)
        document.setSyntaxHighlights([highlight], theme: Theme.kestrelNight())
        XCTAssertEqual(document.text, "alpha beta alpha")
        XCTAssertFalse(document.isDirty)
        XCTAssertTrue(document.hasSavedBaseline)

        XCTAssertEqual(try document.findMatchCount("alpha"), 2)
        let first = try document.findNextMatch("alpha", wrap: true)
        XCTAssertEqual(first?.range, 0..<5)
        XCTAssertEqual(document.primarySelectionRange, 0..<5)
        let second = try document.findNextMatch("alpha", wrap: true)
        XCTAssertEqual(second?.range, 11..<16)
        let prev = try document.findPrevMatch("alpha", wrap: true)
        XCTAssertEqual(prev?.range, 0..<5)

        XCTAssertEqual(try document.replaceNextMatch("alpha", .default, "A", wrap: true), 1)
        XCTAssertEqual(document.text, "A beta alpha")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(try document.replaceAllMatches("alpha", .default, "B"), 1)
        XCTAssertEqual(document.text, "A beta B")
        _ = try document.undo()
        XCTAssertEqual(document.text, "A beta alpha")
        _ = try document.undo()
        XCTAssertEqual(document.text, "alpha beta alpha")
        XCTAssertFalse(document.isDirty)
    }

    func testNoSecondTextAuthoritySnapshotIsolationAndIndependentDocuments() throws {
        let document = NativeEditorDocument(path: "/tmp/authority", text: "one")
        let textBefore = document.text
        let bytesBefore = document.bufferBytes()
        let snapshotBefore = document.snapshot()
        let editorBefore = document.editor

        try cursor(document, 3)
        _ = try document.paste(" two")
        XCTAssertEqual(textBefore, "one", "earlier text projection is a value snapshot")
        XCTAssertEqual(Array("one".utf8), bytesBefore)
        XCTAssertEqual(snapshotBefore.text, "one")
        XCTAssertEqual(snapshotBefore.toBytes(), bytesBefore)
        XCTAssertEqual(document.text, "one two")
        XCTAssertEqual(document.editor.buffer.text, "one two")
        XCTAssertTrue(editorBefore === document.editor,
                      "the document exposes the same single engine instance")

        let snapshotAfter = document.snapshot()
        _ = try document.insertText("!")
        XCTAssertEqual(document.text, "one two!")
        XCTAssertEqual(snapshotAfter.text, "one two")
        XCTAssertEqual(snapshotBefore.text, "one")

        // Independent documents own independent engines/undo histories.
        let other = NativeEditorDocument(path: "/tmp/other", text: "one")
        _ = try other.insertText("?")
        XCTAssertEqual(other.text, "?one")
        XCTAssertEqual(document.text, "one two!")
        XCTAssertFalse(editorBefore === other.editor)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertEqual(other.undoTree.transactionCount, 0)
    }
}
