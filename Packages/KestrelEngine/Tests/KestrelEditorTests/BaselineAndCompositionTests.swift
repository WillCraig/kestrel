import KestrelBuffer
import KestrelSyntax
import KestrelTheme
import XCTest

@testable import KestrelEditor

/// Saved-baseline absence and async-save race semantics (cutover plan
/// §2.3/§2.7; architecture §4.3; issues #450, #642, #723).
final class SavedBaselineTests: XCTestCase {
    private func select(_ editor: Editor, anchor: Int, head: Int) throws {
        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: anchor, head: head)
                ])))
    }

    private func cursor(_ editor: Editor, _ at: Int) throws {
        try select(editor, anchor: at, head: at)
    }

    private func paste(_ editor: Editor, at offset: Int, _ text: String) throws {
        try cursor(editor, offset)
        _ = try editor.handle(.paste(text))
    }

    // origin: Tests/KestrelTests/UnsavedChangesTests.swift::testPlannerTruthTable
    // (no-baseline rows), core/crates/editor/src/dirty.rs::external_change_classification_covers_all_five
    func testNoBaselineIsDirtyAndExternalTruthTable() throws {
        let editor = Editor.fromText("carried\n")
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)

        editor.clearSavedBaseline()
        XCTAssertFalse(editor.savedBaselinePresent)
        XCTAssertNil(editor.savedBaselineFingerprint)
        XCTAssertTrue(editor.isDirty, "no-baseline carried text always reads dirty")

        let same = Array("carried\n".utf8)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: same), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("different\n".utf8)), .conflict)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: nil), .deleted)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: []), .conflict)

        // Empty buffer vs empty-but-present disk is unchanged, not deleted.
        let empty = Editor.fromText("")
        empty.clearSavedBaseline()
        XCTAssertTrue(empty.isDirty)
        XCTAssertEqual(empty.checkExternalChange(diskBytes: []), .unchanged)
        XCTAssertEqual(
            empty.checkExternalChange(diskBytes: Array("x".utf8)), .conflict)
        XCTAssertEqual(empty.checkExternalChange(diskBytes: nil), .deleted)

        // Editing away and back without a baseline stays dirty.
        try paste(editor, at: editor.buffer.lenChars, "!")
        XCTAssertEqual(editor.buffer.text, "carried\n!")
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: same), .conflict)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("carried\n!".utf8)), .unchanged)
        _ = try editor.handle(.backspace)
        XCTAssertEqual(editor.buffer.text, "carried\n")
        XCTAssertTrue(editor.isDirty)

        // markSaved re-establishes the baseline and the normal truth table.
        editor.markSaved()
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertNotNil(editor.savedBaselineFingerprint)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: same), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("different\n".utf8)), .externalOnly)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: nil), .deleted)
    }

    // origin: Tests/KestrelTests/UnsavedChangesTests.swift::testPruneAndRestoreRecoveredEntry
    // Recovered entry with readable disk uses disk text as baseline.
    func testRecoveredReadableDiskUsesDiskBaseline() throws {
        let diskText = "on disk\n"
        let payload = "recovered\n"
        let editor = Editor.fromText("stale\n")
        _ = editor.reseed(Buffer.fromText(diskText))
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)

        // Restore the recovered payload over the reloaded disk baseline.
        _ = try editor.applyReplaceRange(
            0..<editor.buffer.lenChars, payload,
            selectionsAfter: SelectionSet([.cursor(payload.unicodeScalars.count)]),
            groupableTyping: false)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array(diskText.utf8)), .localOnly,
            "recovered-with-readable-disk keeps the disk baseline")
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array(payload.utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("other\n".utf8)), .conflict)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: nil), .deleted)

        // A payload identical to disk is clean despite the reseed/edit versions.
        let same = Editor.fromText("stale\n")
        _ = same.reseed(Buffer.fromText(diskText))
        _ = try same.applyReplaceRange(
            0..<same.buffer.lenChars, diskText,
            selectionsAfter: SelectionSet([.cursor(diskText.unicodeScalars.count)]),
            groupableTyping: false)
        XCTAssertTrue(same.savedBaselinePresent)
        XCTAssertFalse(same.isDirty)
        XCTAssertEqual(
            same.checkExternalChange(diskBytes: Array(diskText.utf8)), .unchanged)
    }

    // origin: tests/KestrelTests/UnsavedChangesTests.swift::testModelExternalVerdicts
    // Recovery with missing or unreadable disk has no baseline.
    func testRecoveredMissingOrUnreadableDiskHasNoBaseline() throws {
        let payload = "recovered\n"
        let editor = Editor.fromText("stale\n")
        _ = editor.reseed(Buffer.fromText(payload))
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)
        editor.clearSavedBaseline()
        XCTAssertFalse(editor.savedBaselinePresent)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: nil), .deleted)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array(payload.utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("different\n".utf8)), .conflict)

        // Saving establishes the baseline again.
        editor.markSaved()
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array(payload.utf8)), .unchanged)
    }

    // origin: core/crates/editor/src/dirty.rs::reseed_marks_clean
    func testCleanReloadReseedEstablishesBaselineAndClearAfterReseedStaysDirty() throws {
        let editor = Editor.fromText("old")
        try paste(editor, at: 0, "!")
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(editor.reseed(Buffer.fromText("new disk text")))
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("new disk text".utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("changed".utf8)), .externalOnly)

        // Carried-text dirty document: reseed then clear the baseline.
        let carried = Editor.fromText("stale")
        _ = carried.reseed(Buffer.fromText("carried text"))
        carried.clearSavedBaseline()
        XCTAssertFalse(carried.savedBaselinePresent)
        XCTAssertTrue(carried.isDirty)
        XCTAssertEqual(
            carried.checkExternalChange(diskBytes: Array("carried text".utf8)), .unchanged)
        XCTAssertEqual(
            carried.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)
        XCTAssertEqual(carried.checkExternalChange(diskBytes: nil), .deleted)
    }

    // origin: core/crates/editor/src/dirty.rs::editing_away_and_back_by_content_reads_clean
    // and core/crates/editor/src/view.rs::mark_saved lifecycle; metadata
    // (settings/folds/highlights/indent) must not disturb the baseline.
    func testEditBackToSavedCleansAndMetadataPreservesBaseline() throws {
        let editor = Editor.fromText("hello")
        XCTAssertFalse(editor.isDirty)
        try paste(editor, at: 5, " world")
        XCTAssertTrue(editor.isDirty)
        _ = try editor.applyReplaceRange(
            0..<editor.buffer.lenChars, "hello",
            selectionsAfter: SelectionSet([.cursor(5)]),
            groupableTyping: false)
        XCTAssertFalse(editor.isDirty, "content hash matches saved baseline again")

        // Rename-like shell metadata is outside Editor; all editor-level
        // metadata/display mutations preserve the baseline state.
        editor.setWrapEnabled(true)
        editor.setShowGutter(false)
        editor.setFontSize(18)
        editor.setIndentLanguage(.rust)
        editor.setSyntaxHighlights(
            [KestrelSyntax.HighlightSpan(startByte: 0, endByte: 5, scope: .keyword)],
            theme: Theme.kestrelNight())
        editor.setFoldEnabled(false)
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)
        XCTAssertTrue(
            editor.currentFingerprint().matchesContent(editor.savedFingerprint))

        editor.clearSavedBaseline()
        editor.setWrapEnabled(false)
        editor.setSyntaxHighlights([], theme: Theme.kestrelNight())
        XCTAssertFalse(editor.savedBaselinePresent)
        XCTAssertTrue(editor.isDirty)
    }

    // origin: core/crates/editor/src/dirty.rs::large_buffer_is_dirty_skips_hash_fallback
    // Large files keep version-only isDirty; no-baseline truth table still
    // uses full hashing for explicit external classification.
    func testLargeFileVersionOnlyDirtyWithBaselineAbsence() throws {
        let largeLength = 8 * 1024 * 1024
        let text = String(repeating: "a", count: largeLength)
        let editor = Editor.fromText(text)
        XCTAssertTrue(editor.buffer.isLargeFile)
        XCTAssertFalse(editor.isDirty)
        let savedBytes = editor.buffer.toBytes()

        _ = try editor.applyReplaceRange(
            largeLength..<largeLength, "!",
            selectionsAfter: SelectionSet([.cursor(largeLength + 1)]),
            groupableTyping: false)
        XCTAssertTrue(editor.isDirty)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.lenChars, largeLength)
        XCTAssertTrue(
            editor.isDirty, "large files read dirty by version alone after undo")
        // Explicit external classification still hashes in full.
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: savedBytes), .unchanged)

        editor.markSaved()
        XCTAssertFalse(editor.isDirty)

        editor.clearSavedBaseline()
        XCTAssertFalse(editor.savedBaselinePresent)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: savedBytes), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("different".utf8)), .conflict)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: nil), .deleted)

        editor.markSaved()
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)
    }

    // origin: core/crates/capi/src/editor.rs::mark_saved_after_interleaved_edit_stays_dirty
    // origin: core/crates/capi/src/editor.rs::mark_saved_after_replace_bytes_reseed_stays_dirty_on_post_reseed_edit
    func testMarkSavedRaceSemantics() throws {
        let editor = Editor.fromText("abc")
        XCTAssertEqual(editor.captureSaveBytes(), Array("abc".utf8))
        XCTAssertTrue(editor.hasPendingSaveCapture)

        // Edit lands while the shell writes the captured bytes.
        try paste(editor, at: 3, "!")
        XCTAssertEqual(editor.buffer.text, "abc!")
        XCTAssertTrue(editor.isDirty)
        editor.markSaved()
        XCTAssertTrue(editor.isDirty, "stale mark must not adopt the live buffer")
        XCTAssertTrue(editor.hasPendingSaveCapture)

        // Fresh capture of the live buffer then marks clean.
        XCTAssertEqual(editor.captureSaveBytes(), Array("abc!".utf8))
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
        XCTAssertFalse(editor.hasPendingSaveCapture)

        // Pending adoption is content-keyed, not version-keyed: undo back
        // to the capture still cleans.
        XCTAssertEqual(editor.captureSaveBytes(), Array("abc!".utf8))
        _ = try editor.handle(.paste("?"))
        XCTAssertEqual(editor.buffer.text, "abc!?")
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abc!")
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)

        // Issue #723: reseed retains the pending save capture.
        let reseeded = Editor.fromText("abc")
        XCTAssertEqual(reseeded.captureSaveBytes(), Array("abc".utf8))
        _ = reseeded.reseed(Buffer.fromText("xyz"))
        XCTAssertTrue(reseeded.savedBaselinePresent)
        XCTAssertFalse(reseeded.isDirty)
        try paste(reseeded, at: 3, "!")
        XCTAssertEqual(reseeded.buffer.text, "xyz!")
        XCTAssertTrue(reseeded.isDirty)
        reseeded.markSaved()
        XCTAssertTrue(
            reseeded.isDirty, "stale mark after reseed+edit stays dirty")
        XCTAssertTrue(reseeded.hasPendingSaveCapture)
        XCTAssertEqual(reseeded.captureSaveBytes(), Array("xyz!".utf8))
        reseeded.markSaved()
        XCTAssertFalse(reseeded.isDirty)

        // Synchronous saves may explicitly discard a stale capture before
        // re-baselining the live buffer.
        let sync = Editor.fromText("abc")
        _ = sync.captureSaveBytes()
        try paste(sync, at: 3, "!")
        sync.discardPendingSave()
        XCTAssertFalse(sync.hasPendingSaveCapture)
        sync.markSaved()
        XCTAssertFalse(sync.isDirty)
    }

    // Composition interacts with baseline absence/generic dirty tracking.
    func testCompositionWithClearedBaselineAndSave() throws {
        let editor = Editor.fromText("carried")
        editor.clearSavedBaseline()
        try cursor(editor, 7)
        _ = try editor.updateMarkedComposition(
            replacing: 7..<7, with: "!",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isDirty)
        _ = editor.commitMarkedComposition()
        XCTAssertEqual(editor.buffer.text, "carried!")
        XCTAssertTrue(editor.isDirty)
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "carried")
        XCTAssertTrue(editor.isDirty)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "carried!")
        XCTAssertFalse(editor.isDirty)
    }

    // Save paths are explicit non-IME commands: captureSaveBytes and
    // markSaved commit an active composition (keeping marked text) before
    // capturing/baselining bytes, so a later cancel cannot revert saved text.
    func testCaptureSaveBytesAndMarkSavedDuringPreviewCommitComposition() throws {
        let editor = Editor.fromText("saved")
        try cursor(editor, 5)
        _ = try editor.updateMarkedComposition(
            replacing: 5..<5, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertTrue(editor.isDirty)

        XCTAssertEqual(editor.captureSaveBytes(), Array("savedに".utf8))
        XCTAssertFalse(
            editor.isComposingMarkedText,
            "captureSaveBytes commits active composition first")
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertTrue(editor.hasPendingSaveCapture)
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertTrue(editor.canUndo)

        // Composition was already committed, so cancel is a no-op and cannot
        // revert content that was serialized.
        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertFalse(cancel.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertFalse(editor.isComposingMarkedText)

        editor.markSaved()
        XCTAssertFalse(editor.hasPendingSaveCapture)
        XCTAssertFalse(editor.isDirty)
        XCTAssertNotNil(editor.savedBaselineFingerprint)

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "saved")
        XCTAssertTrue(editor.isDirty, "undo leaves pre-save content dirty")
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertFalse(editor.isDirty, "redo matches the saved baseline bytes")
    }

    func testMarkSavedDuringPreviewCommitsCompositionFirst() throws {
        let editor = Editor.fromText("saved")
        try cursor(editor, 5)
        _ = try editor.updateMarkedComposition(
            replacing: 5..<5, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)

        editor.markSaved()
        XCTAssertFalse(
            editor.isComposingMarkedText,
            "markSaved commits active composition first")
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertFalse(editor.isDirty)

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "saved")
        XCTAssertTrue(editor.isDirty)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertFalse(editor.isDirty)
    }
}

/// IME marked-text preview/cancel/one-undo commit seam (cutover plan
/// §2.3/§2.7; architecture §6.3; issue #4).
final class MarkedCompositionTests: XCTestCase {
    private func select(_ editor: Editor, anchor: Int, head: Int) throws {
        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: anchor, head: head)
                ])))
    }

    private func cursor(_ editor: Editor, _ at: Int) throws {
        try select(editor, anchor: at, head: at)
    }

    private func currentTransaction(_ editor: Editor) -> Transaction? {
        let node = editor.undoTree.transaction(editor.undoTree.currentNode)
        XCTAssertEqual(node?.edits.count, 1, "one grouped command transaction per node")
        return node?.edits.first
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testViewMarkedTextUpdatesReplaceInsteadOfAppend
    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testMarkedUpdateReplacesPreviousSpan
    func testMarkedPreviewReplacesAndCommitsOneUndo() throws {
        let editor = Editor.fromText("ab")
        try cursor(editor, 2)
        let version0 = editor.buffer.version
        XCTAssertFalse(editor.isComposingMarkedText)

        let first = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertNil(first.transaction, "preview must not surface an undo transaction")
        XCTAssertTrue(first.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "abに")
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.markedCompositionRange, 2..<3)
        XCTAssertEqual(editor.markedCompositionText, "に")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(3)]))
        let version1 = editor.buffer.version
        XCTAssertGreaterThan(version1, version0, "preview bumps observable buffer version")

        let second = try editor.updateMarkedComposition(
            replacing: 2..<3, with: "にほ",
            selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertNil(second.transaction)
        XCTAssertTrue(second.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "abにほ")
        let version2 = editor.buffer.version
        XCTAssertGreaterThan(version2, version1)
        XCTAssertEqual(editor.markedCompositionRange, 2..<4)
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(4)]))
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)
        XCTAssertFalse(editor.canUndo)

        // Commit does not rewrite text/version; it records exactly one undo step.
        let commit = editor.commitMarkedComposition()
        XCTAssertNotNil(commit.transaction)
        XCTAssertFalse(commit.bufferChanged)
        XCTAssertEqual(editor.buffer.version, version2)
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertNil(editor.markedCompositionRange)
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)

        let tx = try XCTUnwrap(currentTransaction(editor))
        XCTAssertEqual(tx.edits, [Edit(range: 2..<2, text: "にほ")])
        XCTAssertEqual(tx.inverseEdits, [Edit(range: 2..<4, text: "")])
        XCTAssertEqual(
            tx.selectionsBefore, SelectionSet([Selection(anchor: 2, head: 2)]))
        XCTAssertEqual(
            tx.selectionsAfter, SelectionSet([Selection(anchor: 4, head: 4)]))

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(2)]))
        XCTAssertTrue(editor.canRedo)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "abにほ")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(4)]))
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testViewMarkedCancelRestoresReplacedSelection
    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testMarkedCancelRestoresReplacedText
    func testMarkedSelectionReplacementCancelAndCommit() throws {
        let editor = Editor.fromText("hello world")
        try select(editor, anchor: 6, head: 11)
        let original = editor.selections

        let preview = try editor.updateMarkedComposition(
            replacing: 6..<11, with: "わーるど",
            selectedRange16: NSRange(location: 4, length: 0))
        XCTAssertNil(preview.transaction)
        XCTAssertEqual(editor.buffer.text, "hello わーるど")
        XCTAssertEqual(editor.markedCompositionRange, 6..<10)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertTrue(cancel.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "hello world")
        XCTAssertEqual(editor.selections, original)
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertFalse(editor.canUndo)

        _ = try editor.updateMarkedComposition(
            replacing: 6..<11, with: "わーるど",
            selectedRange16: NSRange(location: 4, length: 0))
        let commit = editor.commitMarkedComposition()
        XCTAssertNotNil(commit.transaction)
        XCTAssertEqual(editor.buffer.text, "hello わーるど")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(10)]))
        XCTAssertEqual(editor.undoTree.transactionCount, 1)

        let tx = try XCTUnwrap(currentTransaction(editor))
        XCTAssertEqual(tx.edits, [Edit(range: 6..<11, text: "わーるど")])
        XCTAssertEqual(tx.inverseEdits, [Edit(range: 6..<10, text: "world")])
        XCTAssertEqual(tx.selectionsBefore, original)
        XCTAssertEqual(
            tx.selectionsAfter, SelectionSet([Selection(anchor: 10, head: 10)]))

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "hello world")
        XCTAssertEqual(editor.selections, original)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "hello わーるど")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(10)]))
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testMarkedUpdateReplacesPreviousSpan
    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testMarkedUpdateClampsStaleSelection
    func testMarkedRepeatedNestedAndStaleSelectionStayOneStep() throws {
        let editor = Editor.fromText("ab")
        try cursor(editor, 2)
        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        // Repeated update with the stale original range still replaces
        // the active composition span, never appends or nests.
        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "にほ",
            selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertEqual(editor.buffer.text, "abにほ")
        XCTAssertEqual(editor.markedCompositionRange, 2..<4)
        // Nested/foreign range is ignored in favor of the active span,
        // and an out-of-bounds UTF-16 selection clamps.
        _ = try editor.updateMarkedComposition(
            replacing: 0..<0, with: "にほ",
            selectedRange16: NSRange(location: 99, length: 5))
        XCTAssertEqual(editor.buffer.text, "abにほ")
        XCTAssertEqual(editor.markedCompositionRange, 2..<4)
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(4)]))
        XCTAssertEqual(editor.undoTree.transactionCount, 0)

        _ = editor.commitMarkedComposition()
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        let tx = try XCTUnwrap(currentTransaction(editor))
        XCTAssertEqual(tx.edits.count, 1)
        XCTAssertEqual(tx.edits[0], Edit(range: 2..<2, text: "にほ"))
        XCTAssertEqual(tx.inverseEdits.count, 1)
        XCTAssertEqual(tx.inverseEdits[0], Edit(range: 2..<4, text: ""))

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "ab", "one undo covers all steps")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(2)]))
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testUTF16MapEmojiSurrogatePair
    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testUTF16MapFlagAndCombiningMarks
    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testViewPositionsSnapOffSurrogateBoundaries
    func testMarkedUTF16BoundaryMappingAtFacadeLevel() throws {
        let editor = Editor.fromText("ab")
        try cursor(editor, 2)

        // "a😀b": UTF-16 offsets a=0..1, 😀=1..3, b=3..4. Offset 2
        // lands mid-surrogate and snaps to the start of the emoji scalar.
        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "a😀b",
            selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertEqual(editor.buffer.text, "aba😀b")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(3)]))

        // Replace the active span with regional-indicator flag scalars;
        // UTF-16 selection 1..<5 covers both scalar halves.
        _ = try editor.updateMarkedComposition(
            replacing: 2..<5, with: "x🇺🇸y",
            selectedRange16: NSRange(location: 1, length: 4))
        XCTAssertEqual(editor.buffer.text, "abx🇺🇸y")
        XCTAssertEqual(
            editor.selections,
            SelectionSet([Selection(anchor: 3, head: 5)]))
        // Stale UTF-16 selection clamps to the marked-string end.
        _ = try editor.updateMarkedComposition(
            replacing: 2..<6, with: "x🇺🇸y",
            selectedRange16: NSRange(location: 99, length: 5))
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(6)]))

        // The same boundary mapping the facade uses (Buffer char offsets
        // are Unicode scalars, UTF-16 conversions snap surrogates).
        let buffer = editor.buffer
        XCTAssertEqual(buffer.charToUTF16(2), 2)
        XCTAssertEqual(buffer.charToUTF16(3), 3)
        XCTAssertEqual(buffer.charToUTF16(4), 5)
        XCTAssertEqual(buffer.charToUTF16(5), 7)
        XCTAssertEqual(buffer.charToUTF16(6), 8)
        XCTAssertEqual(buffer.utf16ToChar(4), 3, "mid-surrogate snaps to scalar start")
        XCTAssertEqual(buffer.utf16ToChar(6), 4)
        XCTAssertEqual(buffer.utf16ToChar(8), 6)
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testViewMarkedCancelRestoresReplacedSelection
    // and core/crates/editor/src/undo.rs::branching_preserves_redo_history_and_switches
    // (cancel must not add a branch or disturb earlier history).
    func testCancelAfterMultipleStepsPreservesEarlierUndoHistory() throws {
        let editor = Editor.fromText("one two")
        try select(editor, anchor: 0, head: 3)
        _ = try editor.handle(.paste("ONE"))
        XCTAssertEqual(editor.buffer.text, "ONE two")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        let committedText = editor.buffer.text

        try select(editor, anchor: 4, head: 7)
        let before = editor.selections
        _ = try editor.updateMarkedComposition(
            replacing: 4..<7, with: "二",
            selectedRange16: NSRange(location: 1, length: 0))
        _ = try editor.updateMarkedComposition(
            replacing: 4..<5, with: "二つ",
            selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertEqual(editor.buffer.text, "ONE 二つ")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertEqual(cancel.transaction, nil)
        XCTAssertEqual(editor.buffer.text, committedText)
        XCTAssertEqual(editor.selections, before)
        XCTAssertEqual(editor.undoTree.transactionCount, 1)

        // Undo still reverts the prior paste, not any composition step.
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "one two")
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertFalse(editor.canUndo)
        XCTAssertTrue(editor.canRedo)
    }

    // origin: core/crates/editor/src/view.rs::noop_edits_are_not_recorded
    func testEmptyCompositionAndSelectionDeleteCommit() throws {
        let editor = Editor.fromText("abc")
        try cursor(editor, 1)
        let version = editor.buffer.version

        let emptyPreview = try editor.updateMarkedComposition(
            replacing: 1..<1, with: "",
            selectedRange16: NSRange(location: 0, length: 0))
        XCTAssertFalse(emptyPreview.bufferChanged)
        XCTAssertNil(emptyPreview.transaction)
        XCTAssertEqual(editor.buffer.version, version)
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.markedCompositionRange, 1..<1)

        let emptyCommit = editor.commitMarkedComposition()
        XCTAssertNil(emptyCommit.transaction)
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertFalse(editor.canUndo)

        // No-op cancel/commit when not composing.
        XCTAssertNil(editor.cancelMarkedComposition().transaction)
        XCTAssertFalse(editor.cancelMarkedComposition().bufferChanged)
        XCTAssertNil(editor.commitMarkedComposition().transaction)

        // Replacing a non-empty selection with empty marked text is a
        // real preview delete and one undo transaction on commit.
        try select(editor, anchor: 1, head: 2)
        let deletePreview = try editor.updateMarkedComposition(
            replacing: 1..<2, with: "",
            selectedRange16: NSRange(location: 0, length: 0))
        XCTAssertTrue(deletePreview.bufferChanged)
        XCTAssertEqual(editor.buffer.text, "ac")
        XCTAssertEqual(editor.markedCompositionRange, 1..<1)
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(1)]))

        let deleteCommit = editor.commitMarkedComposition()
        XCTAssertNotNil(deleteCommit.transaction)
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        let tx = try XCTUnwrap(currentTransaction(editor))
        XCTAssertEqual(tx.edits, [Edit(range: 1..<2, text: "")])
        XCTAssertEqual(tx.inverseEdits, [Edit(range: 1..<1, text: "b")])
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abc")
        XCTAssertEqual(
            editor.selections, SelectionSet([Selection(anchor: 1, head: 2)]))
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "ac")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(1)]))

        // Invalid composition range fails closed with no state mutation.
        let beforeText = editor.buffer.text
        XCTAssertThrowsError(
            try editor.updateMarkedComposition(
                replacing: 2..<99, with: "x",
                selectedRange16: NSRange(location: 0, length: 0)))
        XCTAssertEqual(editor.buffer.text, beforeText)
        XCTAssertFalse(editor.isComposingMarkedText)
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testViewInsertTextDuringCompositionCommitsFirst
    // Explicit non-IME commands end composition keeping text, as their
    // own subsequent undo step (or no history on reseed).
    func testExplicitNonIMECommandsCommitCompositionKeepingText() throws {
        let editor = Editor.fromText("ab")
        try cursor(editor, 2)
        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        _ = try editor.handle(.insertText("!"))
        XCTAssertEqual(editor.buffer.text, "abに!")
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertNil(editor.markedCompositionRange)
        editor.flushUndoGroup()
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abに")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(3)]))
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(2)]))

        // Selection command commits the text then moves the selection.
        let moved = Editor.fromText("ab")
        try cursor(moved, 2)
        _ = try moved.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        _ = try moved.handle(.setSelections(SelectionSet([.cursor(0)])))
        XCTAssertEqual(moved.buffer.text, "abに")
        XCTAssertFalse(moved.isComposingMarkedText)
        XCTAssertEqual(moved.selections, SelectionSet([.cursor(0)]))
        XCTAssertEqual(moved.undoTree.transactionCount, 1)
        let movedTx = try XCTUnwrap(currentTransaction(moved))
        XCTAssertEqual(movedTx.selectionsAfter, SelectionSet([.cursor(3)]))

        // applyReplaceRange commits composition then applies its own step.
        let replaced = Editor.fromText("ab")
        try cursor(replaced, 2)
        _ = try replaced.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        _ = try replaced.applyReplaceRange(
            0..<1, "A", selectionsAfter: SelectionSet([.cursor(1)]),
            groupableTyping: false)
        XCTAssertEqual(replaced.buffer.text, "Abに")
        XCTAssertFalse(replaced.isComposingMarkedText)
        XCTAssertEqual(replaced.undoTree.transactionCount, 2)

        // Reseed drops the composition with the old buffer and resets undo.
        let reseeded = Editor.fromText("ab")
        try cursor(reseeded, 2)
        _ = try reseeded.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(reseeded.isDirty)
        _ = reseeded.reseed(Buffer.fromText("disk"))
        XCTAssertEqual(reseeded.buffer.text, "disk")
        XCTAssertFalse(reseeded.isComposingMarkedText)
        XCTAssertTrue(reseeded.savedBaselinePresent)
        XCTAssertFalse(reseeded.isDirty)
        XCTAssertEqual(reseeded.undoTree.transactionCount, 0)
        XCTAssertFalse(reseeded.canUndo)
    }

    // origin: Tests/KestrelTests/EditorTextInputTests.swift::testUTF16MapClampsOutOfBounds
    // and core/crates/editor/src/dirty.rs::undo_back_to_saved_reads_clean_via_hash
    func testMarkedDirtyFingerprintAndUndoBackToSaved() throws {
        let editor = Editor.fromText("saved")
        XCTAssertFalse(editor.isDirty)
        let savedFp = editor.currentFingerprint()
        try cursor(editor, 5)
        _ = try editor.updateMarkedComposition(
            replacing: 5..<5, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.savedFingerprint, savedFp, "preview keeps saved baseline")
        XCTAssertNotEqual(editor.currentFingerprint(), savedFp)

        _ = editor.cancelMarkedComposition()
        XCTAssertEqual(editor.buffer.text, "saved")
        XCTAssertFalse(editor.isDirty, "cancel returns to saved content clean")
        XCTAssertEqual(editor.savedFingerprint, savedFp)

        _ = try editor.updateMarkedComposition(
            replacing: 5..<5, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        _ = editor.commitMarkedComposition()
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.savedFingerprint, savedFp)

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "saved")
        XCTAssertFalse(editor.isDirty)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "savedに")
        XCTAssertTrue(editor.isDirty)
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

    private func assertFoldMutationCommitsComposition(
        _ label: String,
        setup: ((Editor) -> Void)? = nil,
        mutate: (Editor) -> Void,
        verify: (Editor) -> Void = { _ in }
    ) throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        setup?(editor)
        try cursor(editor, 2)
        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "X",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText, "\(label): composition must start")
        XCTAssertEqual(editor.undoTree.transactionCount, 0, "\(label): preview records no undo")

        mutate(editor)
        XCTAssertFalse(
            editor.isComposingMarkedText, "\(label): must commit composition first")
        XCTAssertEqual(
            editor.buffer.text, "l0X\nl1\nl2\nl3\nl4\n", "\(label): keeps marked text")
        XCTAssertEqual(
            editor.undoTree.transactionCount, 1, "\(label): composition is one undo step")
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)
        let tx = editor.undoTree.transaction(editor.undoTree.currentNode)?.edits.first
        XCTAssertEqual(
            tx?.edits, [Edit(range: 2..<2, text: "X")],
            "\(label): committed composition transaction")
        verify(editor)
    }

    // Every public fold mutation is an explicit non-IME command: it commits
    // an active composition (keeping marked text) before mutating folds or
    // snapping selections.
    func testFoldMutationCommandsCommitActiveCompositionFirst() throws {
        let closedFold: (Editor) -> Void = { editor in
            self.installClosedFold(editor, startRow: 1, endRow: 3)
        }
        try assertFoldMutationCommitsComposition(
            "setFoldRanges",
            mutate: { $0.setFoldRanges([self.foldRange($0, startRow: 1, endRow: 3)]) },
            verify: { XCTAssertEqual($0.foldState.ranges.count, 1) })
        try assertFoldMutationCommitsComposition(
            "applyFoldAction",
            setup: { $0.setFoldRanges([self.foldRange($0, startRow: 1, endRow: 3)]) },
            mutate: { $0.applyFoldAction(.close, line: 1) },
            verify: { XCTAssertEqual($0.foldState.hiddenLines, [2..<4]) })
        try assertFoldMutationCommitsComposition(
            "revealLine",
            setup: closedFold,
            mutate: { $0.revealLine(2) },
            verify: { XCTAssertTrue($0.foldState.hiddenLines.isEmpty) })
        try assertFoldMutationCommitsComposition(
            "clearFoldRanges",
            setup: closedFold,
            mutate: { $0.clearFoldRanges() },
            verify: { XCTAssertTrue($0.foldState.ranges.isEmpty) })
        try assertFoldMutationCommitsComposition(
            "setFoldEnabled",
            setup: closedFold,
            mutate: { $0.setFoldEnabled(false) },
            verify: {
                XCTAssertFalse($0.foldState.enabled)
                XCTAssertTrue($0.foldState.hiddenLines.isEmpty)
            })
        try assertFoldMutationCommitsComposition(
            "setFoldlevel",
            setup: closedFold,
            mutate: { $0.setFoldlevel(0) },
            verify: {
                XCTAssertEqual($0.foldState.foldlevel, 0)
                XCTAssertEqual($0.foldState.hiddenLines, [2..<4])
            })
        try assertFoldMutationCommitsComposition(
            "adoptFoldClosedState",
            setup: closedFold,
            mutate: { $0.adoptFoldClosedState(manual: [:], foldlevel: 0, enabled: true) },
            verify: {
                XCTAssertEqual($0.foldState.foldlevel, 0)
                XCTAssertTrue($0.foldState.manual.isEmpty)
                XCTAssertEqual($0.foldState.hiddenLines, [2..<4])
            })
        try assertFoldMutationCommitsComposition(
            "openFoldsForEditRanges",
            setup: closedFold,
            mutate: { editor in
                let start = editor.buffer.lineStartChar(2)
                let end = editor.buffer.lineStartChar(3)
                editor.openFoldsForEditRanges([start..<end])
            },
            verify: { XCTAssertTrue($0.foldState.hiddenLines.isEmpty) })
    }

    // A net-zero cancel restores the pre-composition fold snapshot, even
    // though preview edits temporarily reveal/remap folds. The observable
    // fold version stays monotonic for version-keyed display caches.
    func testCompositionInsideFoldCancelRestoresFolds() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        try cursor(editor, 4)
        let foldsBefore = editor.foldState
        let versionBefore = foldsBefore.version
        let selectionsBefore = editor.selections

        _ = try editor.updateMarkedComposition(
            replacing: 6..<8, with: "Z",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(
            editor.isComposingMarkedText, "preview fold reveal must not auto-commit")
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nZ\nl3\nl4\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty, "preview reveals fold for edit")
        XCTAssertGreaterThan(editor.foldState.version, versionBefore)
        let previewVersion = editor.foldState.version
        XCTAssertEqual(editor.undoTree.transactionCount, 0)

        // Repeated preview keeps the original fold snapshot for cancel.
        _ = try editor.updateMarkedComposition(
            replacing: 6..<7, with: "ZZ",
            selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nZZ\nl3\nl4\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        let previewVersionBeforeCancel = editor.foldState.version
        XCTAssertGreaterThanOrEqual(previewVersionBeforeCancel, previewVersion)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertFalse(editor.isComposingMarkedText)
        assertFoldStateSemanticallyEqual(
            editor.foldState, foldsBefore, "net-zero cancel restores fold snapshot")
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        XCTAssertGreaterThanOrEqual(
            editor.foldState.version, previewVersionBeforeCancel,
            "cancel must not rewind fold version")
        XCTAssertGreaterThanOrEqual(editor.foldState.version, versionBefore)
        XCTAssertEqual(editor.selections, selectionsBefore)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertFalse(editor.canUndo)
        XCTAssertFalse(editor.isDirty)
    }

    // A composition spanning across a closed fold (changing line count)
    // also restores the exact pre-composition fold snapshot on cancel.
    func testCompositionSpanningFoldCancelRestoresFolds() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        try cursor(editor, 1)
        let foldsBefore = editor.foldState
        let versionBefore = foldsBefore.version

        _ = try editor.updateMarkedComposition(
            replacing: 2..<9, with: "!",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "l0!l3\nl4\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        let previewVersion = editor.foldState.version
        XCTAssertGreaterThan(previewVersion, versionBefore)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertFalse(editor.isComposingMarkedText)
        assertFoldStateSemanticallyEqual(editor.foldState, foldsBefore)
        XCTAssertEqual(editor.foldState.hiddenLines, [2..<4])
        XCTAssertGreaterThanOrEqual(
            editor.foldState.version, previewVersion,
            "cancel must not rewind fold version")
        XCTAssertGreaterThanOrEqual(editor.foldState.version, versionBefore)
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(1)]))
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
    }

    // Commit keeps the folds revealed/remapped by preview coherent with the
    // committed text and with undo/redo round-trips.
    func testCompositionInsideFoldCommitKeepsFoldAndUndoCoherent() throws {
        let editor = Editor.fromText("l0\nl1\nl2\nl3\nl4\n")
        installClosedFold(editor, startRow: 1, endRow: 3)
        try cursor(editor, 4)
        let foldsBefore = editor.foldState

        _ = try editor.updateMarkedComposition(
            replacing: 6..<8, with: "ZZZ",
            selectedRange16: NSRange(location: 3, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nZZZ\nl3\nl4\n")
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertNotEqual(editor.foldState.ranges, foldsBefore.ranges)

        let commit = editor.commitMarkedComposition()
        XCTAssertNotNil(commit.transaction)
        XCTAssertFalse(commit.bufferChanged)
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertEqual(editor.undoTree.transactionCount, 1)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nZZZ\nl3\nl4\n")
        XCTAssertNotEqual(editor.foldState.ranges, foldsBefore.ranges)
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty, "commit keeps revealed fold coherent")
        let committedFold = try XCTUnwrap(editor.foldState.ranges.first)
        XCTAssertEqual(committedFold.startRow, 1)
        XCTAssertEqual(committedFold.endRow, 3)
        XCTAssertEqual(committedFold.key, FoldKey(startByte: 3, endByte: 12))
        XCTAssertNil(editor.foldState.isClosedHeader(1))

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nl2\nl3\nl4\n")
        XCTAssertEqual(
            try XCTUnwrap(editor.foldState.ranges.first).key,
            FoldKey(startByte: 3, endByte: 11))
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "l0\nl1\nZZZ\nl3\nl4\n")
        XCTAssertEqual(
            try XCTUnwrap(editor.foldState.ranges.first).key,
            FoldKey(startByte: 3, endByte: 12))
        XCTAssertTrue(editor.foldState.hiddenLines.isEmpty)
    }

    func testApplyReplaceHunksCommitsCompositionFirst() throws {
        let editor = Editor.fromText("abc")
        try cursor(editor, 3)
        _ = try editor.updateMarkedComposition(
            replacing: 3..<3, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)

        let outcome = try editor.applyReplaceHunks(
            [Edit(range: 0..<1, text: "A")],
            selectionsAfter: SelectionSet([.cursor(1)]),
            groupableTyping: false)
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "Abcに")
        XCTAssertEqual(editor.undoTree.transactionCount, 2)
        XCTAssertEqual(editor.undoTree.pendingEditCount, 0)
        let tx = try XCTUnwrap(currentTransaction(editor))
        XCTAssertEqual(tx.edits, [Edit(range: 0..<1, text: "A")])

        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abcに")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(4)]))
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "abc")
        XCTAssertEqual(editor.selections, SelectionSet([.cursor(3)]))
    }

    func testFindAndReplaceCommandsCommitCompositionFirst() throws {
        let findNext = Editor.fromText("one two")
        try cursor(findNext, 3)
        _ = try findNext.updateMarkedComposition(
            replacing: 3..<3, with: "!",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(findNext.isComposingMarkedText)
        let next = try findNext.findNextMatch("two", wrap: false)
        XCTAssertEqual(next?.range, 5..<8)
        XCTAssertFalse(findNext.isComposingMarkedText)
        XCTAssertEqual(findNext.buffer.text, "one! two")
        XCTAssertEqual(findNext.undoTree.transactionCount, 1)
        XCTAssertEqual(
            findNext.selections, SelectionSet([Selection(anchor: 5, head: 8)]))

        let findPrev = Editor.fromText("one two")
        try cursor(findPrev, 7)
        _ = try findPrev.updateMarkedComposition(
            replacing: 7..<7, with: "!",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(findPrev.isComposingMarkedText)
        let prev = try findPrev.findPrevMatch("one", wrap: false)
        XCTAssertEqual(prev?.range, 0..<3)
        XCTAssertFalse(findPrev.isComposingMarkedText)
        XCTAssertEqual(findPrev.buffer.text, "one two!")
        XCTAssertEqual(findPrev.undoTree.transactionCount, 1)

        let replaceNext = Editor.fromText("foo hello")
        try cursor(replaceNext, 3)
        _ = try replaceNext.updateMarkedComposition(
            replacing: 3..<3, with: "!",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(replaceNext.isComposingMarkedText)
        XCTAssertEqual(
            try replaceNext.replaceNextMatch("hello", .default, "hi", wrap: false), 1)
        XCTAssertFalse(replaceNext.isComposingMarkedText)
        XCTAssertEqual(replaceNext.buffer.text, "foo! hi")
        XCTAssertEqual(replaceNext.undoTree.transactionCount, 2)
        _ = try replaceNext.handle(.undo)
        XCTAssertEqual(replaceNext.buffer.text, "foo! hello")
        _ = try replaceNext.handle(.undo)
        XCTAssertEqual(replaceNext.buffer.text, "foo hello")

        let replaceAll = Editor.fromText("k1 k2")
        try cursor(replaceAll, 5)
        _ = try replaceAll.updateMarkedComposition(
            replacing: 5..<5, with: "!",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(replaceAll.isComposingMarkedText)
        XCTAssertEqual(try replaceAll.replaceAllMatches("k", .default, "x"), 2)
        XCTAssertFalse(replaceAll.isComposingMarkedText)
        XCTAssertEqual(replaceAll.buffer.text, "x1 x2!")
        XCTAssertEqual(replaceAll.undoTree.transactionCount, 2)
        _ = try replaceAll.handle(.undo)
        XCTAssertEqual(replaceAll.buffer.text, "k1 k2!")
        _ = try replaceAll.handle(.undo)
        XCTAssertEqual(replaceAll.buffer.text, "k1 k2")
    }
}

/// U1a additive baseline adoption seam: establish a saved baseline from
/// restored/saved text or disk bytes without replacing the live buffer
/// or disturbing undo, selections, composition, or pending save captures.
final class AdoptSavedBaselineTests: XCTestCase {
    private func cursor(_ editor: Editor, _ at: Int) throws {
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(at)])))
    }

    func testAdoptSavedBaselineTextPreservesLiveStateAndTruthTable() throws {
        let editor = Editor.fromText("base")
        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: 0, head: editor.buffer.lenChars)
                ])))
        _ = try editor.handle(.paste("BASE!"))
        try cursor(editor, 2)
        let txBefore = editor.undoTree.transactionCount
        let pendingBefore = editor.undoTree.pendingEditCount
        let versionBefore = editor.buffer.version
        let selectionsBefore = editor.selections

        XCTAssertTrue(editor.adoptSavedBaseline(text: "base"))
        XCTAssertEqual(editor.buffer.text, "BASE!")
        XCTAssertEqual(editor.buffer.version, versionBefore)
        XCTAssertEqual(editor.selections, selectionsBefore)
        XCTAssertEqual(editor.undoTree.transactionCount, txBefore)
        XCTAssertEqual(editor.undoTree.pendingEditCount, pendingBefore)
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertNotNil(editor.savedBaselineFingerprint)
        XCTAssertTrue(
            editor.savedBaselineFingerprint!.matchesContent(
                SavedFingerprint.fromDiskBytes(Array("base".utf8))))
        XCTAssertTrue(editor.isDirty)

        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("base".utf8)), .localOnly)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("BASE!".utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: nil), .deleted)

        // Editing back to the adopted baseline reads clean via hash
        // fallback even though the buffer version does not match the
        // baseline capture version.
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.text, "base")
        XCTAssertFalse(editor.isDirty)
        _ = try editor.handle(.redo)
        XCTAssertEqual(editor.buffer.text, "BASE!")
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("BASE!".utf8)), .unchanged)
    }

    func testAdoptSavedBaselineMatchingLiveContentCleans() throws {
        let editor = Editor.fromText("live")
        editor.clearSavedBaseline()
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(editor.adoptSavedBaseline(text: "live"))
        XCTAssertTrue(editor.savedBaselinePresent)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("live".utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("changed".utf8)), .externalOnly)
    }

    func testAdoptSavedBaselineBytesDecodeLikeExternalCheck() throws {
        // UTF-16LE BOM bytes for "saved\n"; comparison is over decoded
        // content, so UTF-8 disk bytes with the same text also match.
        let discBytes: [UInt8] =
            [0xFF, 0xFE]
            + Array("saved\n".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        let editor = Editor.fromText("live\n")
        XCTAssertTrue(editor.adoptSavedBaseline(bytes: discBytes))
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: discBytes), .localOnly)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("saved\n".utf8)), .localOnly)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("live\n".utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("other\n".utf8)), .conflict)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: []), .conflict)
    }

    func testAdoptSavedBaselinePreservesPendingSaveCaptureRules() throws {
        let editor = Editor.fromText("live")
        XCTAssertEqual(editor.captureSaveBytes(), Array("live".utf8))
        XCTAssertTrue(editor.hasPendingSaveCapture)

        // Adopting a baseline never clears or refreshes the pending
        // async-save capture.
        XCTAssertTrue(editor.adoptSavedBaseline(text: "saved"))
        XCTAssertTrue(editor.hasPendingSaveCapture)
        XCTAssertTrue(editor.isDirty)

        // Stale capture still blocks markSaved from adopting the live
        // buffer (and leaves the capture pending).
        try cursor(editor, 4)
        _ = try editor.handle(.paste("!"))
        editor.markSaved()
        XCTAssertTrue(editor.isDirty)
        XCTAssertTrue(editor.hasPendingSaveCapture)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("live!".utf8)), .unchanged)

        // A fresh capture adopts the live buffer and clears the capture.
        XCTAssertEqual(editor.captureSaveBytes(), Array("live!".utf8))
        editor.markSaved()
        XCTAssertFalse(editor.hasPendingSaveCapture)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("live!".utf8)), .unchanged)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("saved".utf8)), .externalOnly)
    }

    func testAdoptSavedBaselineDoesNotCommitActiveComposition() throws {
        let editor = Editor.fromText("ab")
        try cursor(editor, 2)
        _ = try editor.updateMarkedComposition(
            replacing: 2..<2, with: "に",
            selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "abに")
        XCTAssertTrue(editor.adoptSavedBaseline(text: "ab"))
        XCTAssertTrue(editor.isComposingMarkedText)
        XCTAssertEqual(editor.buffer.text, "abに")
        XCTAssertEqual(editor.undoTree.transactionCount, 0)
        XCTAssertTrue(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("ab".utf8)), .localOnly)

        let cancel = editor.cancelMarkedComposition()
        XCTAssertNil(cancel.transaction)
        XCTAssertEqual(editor.buffer.text, "ab")
        XCTAssertFalse(editor.isComposingMarkedText)
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(
            editor.checkExternalChange(diskBytes: Array("ab".utf8)), .unchanged)
    }

    func testAdoptSavedBaselineTextIsVerbatimAndBytesDecodeLossyBOM() throws {
        // Text adoption fingerprints the supplied String verbatim, so a
        // leading BOM scalar is part of the baseline.
        let bomBytes: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("abc".utf8)
        let textEditor = Editor.fromText("live")
        XCTAssertTrue(textEditor.adoptSavedBaseline(text: "\u{FEFF}abc"))
        // Disk bytes decode through Buffer.load (UTF-8 BOM stripped): disk
        // "abc" differs from both live "live" and the verbatim baseline.
        XCTAssertEqual(
            textEditor.checkExternalChange(diskBytes: bomBytes), .conflict)

        // Bytes adoption uses Buffer.load's BOM-stripped decoded content.
        let bytesEditor = Editor.fromText("live")
        XCTAssertTrue(bytesEditor.adoptSavedBaseline(bytes: bomBytes))
        XCTAssertEqual(
            bytesEditor.checkExternalChange(diskBytes: bomBytes), .localOnly)
        XCTAssertEqual(
            bytesEditor.checkExternalChange(diskBytes: Array("abc".utf8)), .localOnly)
        XCTAssertEqual(
            bytesEditor.checkExternalChange(diskBytes: Array("live".utf8)), .unchanged)

        // Buffer.load is total/lossy: invalid UTF-8 is replaced, so bytes
        // adoption returns true and compares in decoded replacement space.
        let invalid: [UInt8] = [0x61, 0xFF]
        let lossy = Editor.fromText("a\u{FFFD}")
        XCTAssertTrue(lossy.adoptSavedBaseline(bytes: invalid))
        XCTAssertEqual(lossy.checkExternalChange(diskBytes: invalid), .unchanged)
        XCTAssertEqual(
            lossy.checkExternalChange(diskBytes: Array("a\u{FFFD}".utf8)), .unchanged)
        XCTAssertEqual(lossy.checkExternalChange(diskBytes: Array("a".utf8)), .externalOnly)
    }
}
