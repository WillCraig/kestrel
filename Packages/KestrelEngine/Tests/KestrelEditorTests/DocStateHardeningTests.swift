import KestrelBuffer
import KestrelSyntax
import XCTest

@testable import KestrelEditor

/// Semantic fold-state comparison helper: `FoldState.version` is an
/// observable monotonic cache key and intentionally differs across a
/// snapshot restore, so equality checks compare presentation semantics.
func assertFoldStateSemanticallyEqual(
    _ actual: FoldState, _ expected: FoldState, _ message: String = "",
    file: StaticString = #filePath, line: UInt = #line
) {
    XCTAssertEqual(actual.ranges, expected.ranges, message, file: file, line: line)
    XCTAssertEqual(actual.manual, expected.manual, message, file: file, line: line)
    XCTAssertEqual(actual.foldlevel, expected.foldlevel, message, file: file, line: line)
    XCTAssertEqual(actual.enabled, expected.enabled, message, file: file, line: line)
    XCTAssertEqual(actual.hiddenLines, expected.hiddenLines, message, file: file, line: line)
}

/// U0-DocStateHardening: guarded document state, monotonic fold versions,
/// non-committing unchanged fold refreshes, and save undo-group flushing.
final class DocStateHardeningTests: XCTestCase {
    private func cursor(_ editor: Editor, _ at: Int) throws {
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(at)])))
    }

    private func foldRange(_ editor: Editor, startRow: Int, endRow: Int) -> FoldRange {
        let b = editor.buffer
        let startChar = b.lineStartChar(startRow)
        let nextStart = endRow + 1 < b.lineCount ? b.lineStartChar(endRow + 1) : b.lenChars
        let endChar =
            nextStart > startChar && b.slice((nextStart - 1)..<nextStart) == "\n"
            ? nextStart - 1 : nextStart
        return FoldRange(
            startByte: b.charToByte(startChar), endByte: b.charToByte(endChar),
            startRow: startRow, endRow: endRow)
    }

    private func installClosedFold(_ editor: Editor, startRow: Int, endRow: Int) {
        editor.setFoldRanges([foldRange(editor, startRow: startRow, endRow: endRow)])
        editor.applyFoldAction(.close, line: startRow)
    }

    // Buffer is a value type: a value read from `Editor.buffer` is an
    // independent snapshot and cannot mutate editor state.
    func testBufferReadIsIndependentValueSnapshot() throws {
        let editor = Editor.fromText("abc")
        let snapshot = editor.buffer
        var localCopy = snapshot
        _ = try editor.handle(.insertText("!"))
        XCTAssertEqual(editor.buffer.text, "!abc")
        XCTAssertEqual(snapshot.text, "abc", "buffer value read before edit is unchanged")
        XCTAssertEqual(localCopy.text, "abc")
        // Mutating a local buffer copy does not reach the editor buffer.
        localCopy = Buffer.fromText("local")
        XCTAssertEqual(localCopy.text, "local")
        XCTAssertEqual(editor.buffer.text, "!abc")
        XCTAssertEqual(editor.snapshot().text, "!abc")
    }

    // Cancel restores the pre-composition fold snapshot but must never
    // move `foldState.version` backwards; restoring a changed state bumps
    // past the preview version so fold-version-keyed caches invalidate.
    func testCancelAfterPreviewRevealedFoldKeepsFoldVersionMonotonic() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        try cursor(editor, 4)
        let foldsBefore = editor.foldState
        let versionBefore = foldsBefore.version
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])

        _ = try editor.updateMarkedComposition(
            replacing: 6..<8, with: "Z",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        let previewVersion = editor.foldState.version
        XCTAssertNotEqual(previewVersion, versionBefore)
        XCTAssertGreaterThan(previewVersion, versionBefore)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertFalse(editor.isComposingMarkedText)
        assertFoldStateSemanticallyEqual(editor.foldState, foldsBefore)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        XCTAssertGreaterThanOrEqual(
            editor.foldState.version, previewVersion,
            "cancel must not rewind fold version below the preview state")
        XCTAssertGreaterThan(
            editor.foldState.version, previewVersion,
            "restoring a changed fold state must advance the cache key")
        XCTAssertGreaterThanOrEqual(editor.foldState.version, versionBefore)
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(4)]))
    }

    // Preview edits inside a closed fold remap its byte range without
    // revealing it; cancel restores the original range and keeps the
    // observed fold version monotonic.
    func testCancelAfterPreviewRemappedFoldKeepsFoldVersionMonotonic() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        try cursor(editor, 4)
        let foldsBefore = editor.foldState
        let versionBefore = foldsBefore.version
        let originalFold = try XCTUnwrap(foldsBefore.ranges.first)

        _ = try editor.updateMarkedComposition(
            replacing: 5..<5, with: "X",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "l0\nl1X\nl2\nl3\nl4\n")
        let previewFold = try XCTUnwrap(editor.foldState.ranges.first)
        XCTAssertNotEqual(previewFold.key, originalFold.key)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        let previewVersion = editor.foldState.version
        XCTAssertGreaterThan(previewVersion, versionBefore)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertFalse(editor.isComposingMarkedText)
        assertFoldStateSemanticallyEqual(editor.foldState, foldsBefore)
        XCTAssertEqual(editor.foldState.ranges.first?.key, originalFold.key)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        XCTAssertGreaterThanOrEqual(editor.foldState.version, previewVersion)
        XCTAssertGreaterThanOrEqual(editor.foldState.version, versionBefore)
    }

    // A cancel that leaves folds semantically untouched (including a
    // no-op cancel outside composition) keeps the fold version stable.
    func testNoOpFoldCancelKeepsFoldVersion() throws {
        let editor = Editor.fromText("ab")
        try cursor(editor, 2)
        let foldVersion = editor.foldState.version

        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "x",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.foldState.version, foldVersion)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertTrue(cancel.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertEqual(editor.foldState.version, foldVersion)

        // Empty composition preview + cancel is a net-zero no-op.
        _ = try editor.updateMarkedComposition(
            replacing: 1..<1, with: "",
            selectedRange16: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        let emptyCancel = editor.cancelMarkedComposition()
        XCTAssertFalse(emptyCancel.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertEqual(editor.foldState.version, foldVersion)

        // Cancel while not composing does not touch fold state.
        let idleCancel = editor.cancelMarkedComposition()
        XCTAssertFalse(idleCancel.bufferChanged)
        XCTAssertNil(idleCancel.transaction)
        XCTAssertEqual(editor.foldState.version, foldVersion)
    }

    // An unchanged syntax-fold refresh during marked composition is a
    // true no-op: it must not commit the preview, snap selections, or
    // bump the fold version.
    func testUnchangedFoldRefreshDuringCompositionDoesNotCommit() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        let foldBefore = editor.foldState
        let versionBefore = foldBefore.version
        try cursor(editor, 15)

        _ = try editor.updateMarkedComposition(
            replacing: 15..<15, with: "X",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\nX")
        XCTAssertEqual(editor.markedCompositionText, "X")
        XCTAssertEqual(editor.foldState.version, versionBefore)
        let selectionsAfterPreview = editor.selections

        // Duplicates and invalid ranges normalize to the same effective
        // installed folds, so this refresh must be treated as unchanged.
        let current = foldRange(editor, startRow: 1, endRow: 3)
        editor.setFoldRanges([
            current,
            current,
            FoldRange(
                startByte: current.startByte, endByte: current.endByte,
                startRow: current.startRow, endRow: current.endRow),
            FoldRange(startByte: 4, endByte: 4, startRow: 1, endRow: 1),
        ])

        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.markedCompositionText, "X")
        XCTAssertEqual(editor.markedCompositionRange, 15..<16)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\nX")
        XCTAssertEqual(editor.selections, selectionsAfterPreview)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)
        XCTAssertEqual(editor.foldState.version, versionBefore)
        assertFoldStateSemanticallyEqual(editor.foldState, foldBefore)
    }

    // A changed syntax-fold refresh during composition still commits the
    // active composition first, preserving the marked text as one undo step.
    func testChangedFoldRefreshDuringCompositionCommitsFirst() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        try cursor(editor, 15)
        _ = try editor.updateMarkedComposition(
            replacing: 15..<15, with: "X",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        let versionBefore = editor.foldState.version

        let replacement = foldRange(editor, startRow: 0, endRow: 4)
        editor.setFoldRanges([replacement])

        XCTAssertFalse(
            editor.isComposingMarkedText,
            "changed fold ranges commit the active composition first")
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\nX")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)
        XCTAssertEqual(editor.foldState.ranges.count, 1)
        XCTAssertEqual(editor.foldState.ranges.first?.startRow, 0)
        XCTAssertEqual(editor.foldState.ranges.first?.endRow, 4)
        XCTAssertGreaterThan(editor.foldState.version, versionBefore)
        let tx = editor.undoTree.transaction(editor.undoTree.currentNode)?.edits.first
        XCTAssertEqual(tx?.edits, [Edit(range: 15..<15, text: "X")])
    }

    // Capturing save bytes closes the pending typing group so the next
    // typing burst becomes a separate undo transaction.
    func testCaptureSaveBytesFlushesPendingTypingGroup() throws {
        let editor = Editor.fromText("")
        _ = try editor.handle(.insertText("a"))
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 1)

        XCTAssertEqual(editor.captureSaveBytes(), Array("a".utf8))
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)
        XCTAssertTrue(editor.hasPendingSaveCapture)

        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
        XCTAssertFalse(editor.hasPendingSaveCapture)

        // Immediately typing within the usual grouping window must not
        // coalesce across the save boundary.
        _ = try editor.handle(.insertText("b"))
        XCTAssertEqual(editor.buffer.text, "ab")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "a", "undo removes only the post-save edit")
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "")
        XCTAssertTrue(editor.isDirty)
    }

    // Synchronous save paths without `captureSaveBytes()` still flush
    // the typing group at `markSaved()`.
    func testMarkSavedFlushesPendingTypingGroupOnSyncPath() throws {
        let editor = Editor.fromText("")
        _ = try editor.handle(.insertText("a"))
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        editor.markSaved()
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertFalse(editor.isDirty)

        _ = try editor.handle(.insertText("b"))
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "a")
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
    }

    // Save-boundary flushing must not change async stale-capture
    // semantics (#642/#723): a stale markSaved stays dirty with its
    // capture pending, and still closes the in-flight typing group.
    func testSaveFlushPreservesStaleAsyncCaptureSemantics() throws {
        let editor = Editor.fromText("")
        _ = try editor.handle(.insertText("a"))
        XCTAssertEqual(editor.captureSaveBytes(), Array("a".utf8))
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)

        // Start an async save of "a", then an edit lands before markSaved.
        XCTAssertEqual(editor.captureSaveBytes(), Array("a".utf8))
        XCTAssertTrue(editor.hasPendingSaveCapture)
        _ = try editor.handle(.insertText("b"))
        XCTAssertEqual(editor.buffer.text, "ab")
        editor.markSaved()
        XCTAssertTrue(editor.isDirty, "stale mark must not adopt edited live buffer")
        XCTAssertTrue(editor.hasPendingSaveCapture)
        XCTAssertEqual(editor.undoTree.transactionCount, 2)

        // Typing after the stale mark must not coalesce with the
        // in-flight edit; undo removes only the newest edit.
        _ = try editor.handle(.insertText("c"))
        XCTAssertEqual(editor.buffer.text, "abc")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(editor.hasPendingSaveCapture)

        // A fresh capture still adopts the live buffer on markSaved.
        XCTAssertEqual(editor.captureSaveBytes(), Array("ab".utf8))
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
        XCTAssertFalse(editor.hasPendingSaveCapture)
    }
}
