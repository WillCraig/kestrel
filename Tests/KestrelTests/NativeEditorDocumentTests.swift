import XCTest
import KestrelBuffer
import KestrelEditor
import KestrelSyntax
import KestrelTheme

@testable import Kestrel

/// U1a NativeEditorDocument authority foundation tests (cutover plan
/// Stage U1; architecture §6.7 one-document authority).
@MainActor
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
        let originalID = document.id
        _ = try document.insertText("// edited\n")
        XCTAssertTrue(document.isDirty)
        document.rename(to: "/tmp/new.swift")
        XCTAssertEqual(document.id, originalID, "id stays stable across rename")
        XCTAssertEqual(document.id, "/tmp/old.swift")
        XCTAssertEqual(document.path, "/tmp/new.swift")
        XCTAssertEqual(document.text, "// edited\nlet x = 1\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("let x = 1\n".utf8)), .localOnly)
    }

    func testStableUntitledIdentityAndShellMetadataMirrorsEditorDocument() {
        let untitled = NativeEditorDocument(path: "", text: "draft")
        XCTAssertTrue(untitled.id.hasPrefix("untitled-"))
        XCTAssertNotEqual(untitled.id, untitled.path)
        let untitledID = untitled.id
        untitled.rename(to: "/tmp/draft.swift")
        XCTAssertEqual(untitled.id, untitledID, "untitled id stays stable across rename")
        XCTAssertEqual(untitled.path, "/tmp/draft.swift")
        XCTAssertEqual(untitled.text, "draft")
        XCTAssertFalse(untitled.isDirty)

        let hostID = UUID()
        let assessment = LargeFileAssessment(
            fileBytes: 1234, availableBytes: 2048, memoryLevel: .normal,
            effectiveThresholdBytes: 1024, degradation: .previewOnly,
            featurePolicy: .largeFile, escalatedByMemory: false,
            previewByteLimit: 512)
        let fingerprint = DiskFingerprint(
            modificationDate: Date(timeIntervalSince1970: 123), sizeBytes: 1234)
        let remote = NativeEditorDocument(
            path: "/remote/file.swift",
            text: "preview",
            isDirty: false,
            origin: .remote(hostID: hostID, hostName: "build-host"),
            fileBytes: 1234,
            degradation: .previewOnly,
            largeFileAssessment: assessment,
            holdsFullText: false,
            diskFingerprint: fingerprint)
        XCTAssertEqual(remote.origin, .remote(hostID: hostID, hostName: "build-host"))
        XCTAssertTrue(remote.isRemote)
        XCTAssertEqual(remote.fileBytes, 1234)
        XCTAssertEqual(remote.degradation, .previewOnly)
        XCTAssertEqual(remote.largeFileAssessment, assessment)
        XCTAssertFalse(remote.holdsFullText)
        XCTAssertEqual(remote.diskFingerprint, fingerprint)
        XCTAssertTrue(remote.isPreviewOnly)

        let localFull = NativeEditorDocument(
            path: "/tmp/full.swift", text: "full",
            origin: .local, degradation: .previewOnly, holdsFullText: true)
        XCTAssertFalse(localFull.isRemote)
        XCTAssertFalse(localFull.isPreviewOnly,
                       "a preview-tier document that still holds full text stays editable")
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

    // MARK: - Change projection, reload and external parity

    func testChangeProjectionNotificationsCoverEditSelectionFoldSaveAndBaseline() throws {
        let document = NativeEditorDocument(path: "/tmp/change", text: "l0\nl1\nl2\nl3")
        var changes: [NativeEditorDocument.Change] = []
        document.onChange = { changes.append($0) }

        try cursor(document, 4)
        XCTAssertEqual(changes.count, 1)
        let selectionChange = changes[0]
        XCTAssertEqual(selectionChange.id, "/tmp/change")
        XCTAssertEqual(selectionChange.path, "/tmp/change")
        XCTAssertEqual(selectionChange.bufferEpoch, 0)
        XCTAssertEqual(selectionChange.bufferVersion, 0)
        XCTAssertEqual(selectionChange.foldVersion, 0)
        XCTAssertFalse(selectionChange.isDirty)
        XCTAssertEqual(selectionChange.selectedRange, 4..<4)
        XCTAssertEqual(selectionChange.caretLine, 2)
        XCTAssertEqual(selectionChange.caretColumn, 2)

        changes.removeAll()
        _ = try document.insertText("!")
        XCTAssertEqual(changes.count, 1)
        let editChange = changes[0]
        XCTAssertEqual(editChange.id, document.id)
        XCTAssertEqual(editChange.path, "/tmp/change")
        XCTAssertEqual(editChange.bufferEpoch, 0)
        XCTAssertEqual(editChange.bufferVersion, document.editor.buffer.version)
        XCTAssertGreaterThan(editChange.bufferVersion, 0)
        XCTAssertEqual(editChange.foldVersion, 0)
        XCTAssertTrue(editChange.isDirty)
        XCTAssertEqual(editChange.selectedRange, 5..<5)
        XCTAssertEqual(editChange.caretLine, 2)
        XCTAssertEqual(editChange.caretColumn, 3)

        changes.removeAll()
        try select(document, 8, 2)
        XCTAssertEqual(changes.count, 1)
        let reversedChange = changes[0]
        XCTAssertEqual(reversedChange.selectedRange, 2..<8)
        XCTAssertEqual(reversedChange.caretLine, 1)
        XCTAssertEqual(reversedChange.caretColumn, 3)
        XCTAssertEqual(document.primarySelection, Selection(anchor: 8, head: 2))

        changes.removeAll()
        let range = foldRange(document, startRow: 1, endRow: 2)
        XCTAssertTrue(document.setFoldRanges([range]))
        XCTAssertEqual(changes.count, 1)
        let installed = changes[0]
        XCTAssertEqual(installed.foldVersion, document.foldVersion)
        XCTAssertGreaterThan(installed.foldVersion, 0)
        XCTAssertFalse(document.setFoldRanges([range]))
        XCTAssertEqual(changes.count, 1, "unchanged fold refresh emits no change")
        changes.removeAll()
        XCTAssertTrue(document.applyFoldAction(.close, line: 1))
        XCTAssertEqual(changes.count, 1)
        let folded = changes[0]
        XCTAssertGreaterThan(folded.foldVersion, installed.foldVersion)
        XCTAssertEqual(folded.foldVersion, document.foldVersion)

        changes.removeAll()
        try cursor(document, 4)
        changes.removeAll()
        let fingerprint = DiskFingerprint(
            modificationDate: Date(timeIntervalSince1970: 10), sizeBytes: 12)
        XCTAssertTrue(document.markSaved(diskFingerprint: fingerprint))
        XCTAssertEqual(changes.count, 1)
        let saved = changes[0]
        XCTAssertFalse(saved.isDirty)
        XCTAssertEqual(saved.id, document.id)
        XCTAssertEqual(saved.bufferVersion, document.editor.buffer.version)
        XCTAssertEqual(saved.foldVersion, document.foldVersion)
        XCTAssertEqual(saved.selectedRange, 4..<4)
        XCTAssertEqual(saved.caretLine, 2)
        XCTAssertEqual(saved.caretColumn, 2)
        XCTAssertEqual(document.diskFingerprint, fingerprint)
        XCTAssertEqual(document.fileBytes, 12)

        changes.removeAll()
        document.clearSavedBaseline()
        XCTAssertEqual(changes.count, 1)
        XCTAssertTrue(changes[0].isDirty)
        changes.removeAll()
        XCTAssertTrue(document.adoptSavedBaseline(text: "different"))
        XCTAssertEqual(changes.count, 1)
        XCTAssertTrue(changes[0].isDirty)
        changes.removeAll()
        XCTAssertTrue(document.adoptSavedBaseline(text: document.text))
        XCTAssertEqual(changes.count, 1)
        XCTAssertFalse(changes[0].isDirty)
        changes.removeAll()
        document.rename(to: "/tmp/change-renamed")
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes[0].id, document.id, "rename emits with stable id")
        XCTAssertEqual(changes[0].path, "/tmp/change-renamed")
        XCTAssertNotEqual(changes[0].path, editChange.path,
                          "rename Change carries the new path and differs")
    }

    func testCleanUntouchedReloadChangeIsDistinguishable() throws {
        let document = NativeEditorDocument(path: "/tmp/reload-change", text: "before")
        var changes: [NativeEditorDocument.Change] = []
        document.onChange = { changes.append($0) }
        try cursor(document, 0)
        let preReload = try XCTUnwrap(changes.last)
        XCTAssertEqual(preReload.id, "/tmp/reload-change")
        XCTAssertEqual(preReload.path, "/tmp/reload-change")
        XCTAssertEqual(preReload.bufferEpoch, 0)
        XCTAssertEqual(preReload.bufferVersion, 0)
        XCTAssertFalse(preReload.isDirty)

        // Clean untouched reload: the fresh Buffer restarts at version 0,
        // but reseed bumps bufferEpoch, so the Change must differ.
        changes.removeAll()
        let fingerprint = DiskFingerprint(
            modificationDate: Date(timeIntervalSince1970: 5), sizeBytes: 5)
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("after"),
            metadata: NativeEditorDocument.DocumentMetadata(
                fileBytes: 5, diskFingerprint: fingerprint, baseline: .currentText)))
        XCTAssertEqual(changes.count, 1)
        let postReload = changes[0]
        XCTAssertEqual(document.text, "after")
        XCTAssertEqual(postReload.id, preReload.id)
        XCTAssertEqual(postReload.path, preReload.path)
        XCTAssertEqual(postReload.bufferVersion, document.editor.buffer.version)
        XCTAssertEqual(postReload.bufferVersion, preReload.bufferVersion,
                       "fresh Buffer.fromText restarts at version 0")
        XCTAssertEqual(postReload.bufferEpoch, document.editor.bufferEpoch)
        XCTAssertEqual(postReload.bufferEpoch, preReload.bufferEpoch + 1)
        XCTAssertNotEqual(postReload, preReload,
                          "reload Change must be distinguishable from pre-reload")
        XCTAssertNotEqual(postReload.bufferEpoch, preReload.bufferEpoch)
        XCTAssertFalse(postReload.isDirty)

        // Editing after reload advances bufferVersion within the new epoch.
        changes.removeAll()
        _ = try document.insertText("!")
        let edited = try XCTUnwrap(changes.last)
        XCTAssertEqual(edited.bufferEpoch, postReload.bufferEpoch)
        XCTAssertGreaterThan(edited.bufferVersion, postReload.bufferVersion)
        XCTAssertNotEqual(edited, postReload)

        // A second reload bumps epoch again and is distinguishable from both.
        changes.removeAll()
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("third"),
            metadata: NativeEditorDocument.DocumentMetadata(baseline: .currentText)))
        let secondReload = try XCTUnwrap(changes.last)
        XCTAssertEqual(secondReload.bufferEpoch, postReload.bufferEpoch + 1)
        XCTAssertNotEqual(secondReload, edited)
        XCTAssertNotEqual(secondReload, postReload)
    }

    func testReloadFromBufferReseedRulesMetadataAndPendingCapture() throws {
        let document = NativeEditorDocument(
            path: "/tmp/reload", text: "old\nline\nlast", savedText: "old\nline\nlast")
        _ = try document.insertText("!")
        _ = document.flushUndoGroup()
        XCTAssertTrue(document.isDirty)
        XCTAssertTrue(document.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 2),
        ]))
        XCTAssertTrue(document.applyFoldAction(.close, line: 1))
        document.setSyntaxHighlights(
            [KestrelSyntax.HighlightSpan(startByte: 0, endByte: 3, scope: .keyword)],
            theme: Theme.kestrelNight())
        XCTAssertEqual(document.editor.highlights.count, 1)
        XCTAssertGreaterThan(document.undoTree.transactionCount, 0)

        let hostID = UUID()
        let assessment = LargeFileAssessment(
            fileBytes: 9, availableBytes: 4096, memoryLevel: .elevated,
            effectiveThresholdBytes: 2048, degradation: .largeFile,
            featurePolicy: .largeFile, escalatedByMemory: true, previewByteLimit: 512)
        let fingerprint = DiskFingerprint(
            modificationDate: Date(timeIntervalSince1970: 99), sizeBytes: 9)
        var changes: [NativeEditorDocument.Change] = []
        document.onChange = { changes.append($0) }

        // Clean reload: reseed clears undo/folds and establishes the loaded
        // buffer as the clean baseline; metadata is replaced.
        let cleanMetadata = NativeEditorDocument.DocumentMetadata(
            origin: .remote(hostID: hostID, hostName: "build-host"),
            fileBytes: 9,
            degradation: .largeFile,
            largeFileAssessment: assessment,
            holdsFullText: true,
            diskFingerprint: fingerprint,
            baseline: .currentText)
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("new\ndisk\n"), metadata: cleanMetadata))
        XCTAssertEqual(document.text, "new\ndisk\n")
        XCTAssertEqual(document.undoTree.transactionCount, 0)
        XCTAssertFalse(document.canUndo)
        XCTAssertTrue(document.foldRanges.isEmpty)
        XCTAssertTrue(document.foldState.hiddenLines.isEmpty)
        XCTAssertTrue(document.editor.highlights.isEmpty,
                      "reseed clears syntax highlights")
        XCTAssertTrue(document.hasSavedBaseline)
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("new\ndisk\n".utf8)), .unchanged)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("other\n".utf8)), .externalOnly)
        XCTAssertEqual(document.origin, .remote(hostID: hostID, hostName: "build-host"))
        XCTAssertTrue(document.isRemote)
        XCTAssertEqual(document.fileBytes, 9)
        XCTAssertEqual(document.degradation, .largeFile)
        XCTAssertEqual(document.largeFileAssessment, assessment)
        XCTAssertTrue(document.holdsFullText)
        XCTAssertEqual(document.diskFingerprint, fingerprint)
        XCTAssertFalse(document.isPreviewOnly)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.last?.isDirty, false)
        XCTAssertEqual(changes.last?.bufferVersion, document.editor.buffer.version)

        // Carried-text dirty reload: reseed then clear baseline after reseed
        // so the document stays dirty and uses the no-baseline truth table.
        changes.removeAll()
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("carried"),
            metadata: NativeEditorDocument.DocumentMetadata(
                origin: .local, fileBytes: 0, degradation: .none,
                largeFileAssessment: nil, holdsFullText: true,
                diskFingerprint: nil, baseline: .absent)))
        XCTAssertEqual(document.text, "carried")
        XCTAssertFalse(document.hasSavedBaseline)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("carried".utf8)), .unchanged)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)
        XCTAssertNil(document.diskFingerprint)
        XCTAssertNil(document.largeFileAssessment)
        XCTAssertEqual(document.fileBytes, 0)
        XCTAssertFalse(document.isRemote)
        XCTAssertEqual(changes.last?.isDirty, true)

        // Recovery with readable disk: recovered payload stays dirty against
        // the readable disk text baseline.
        changes.removeAll()
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("recovered"),
            metadata: NativeEditorDocument.DocumentMetadata(
                fileBytes: 9, diskFingerprint: fingerprint,
                baseline: .savedText("on disk\n"))))
        XCTAssertEqual(document.text, "recovered")
        XCTAssertTrue(document.hasSavedBaseline)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(document.fileBytes, 9)
        XCTAssertEqual(document.diskFingerprint, fingerprint)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("on disk\n".utf8)), .localOnly)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("recovered".utf8)), .unchanged)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)
        XCTAssertEqual(document.checkExternalChange(diskBytes: nil), .deleted)

        // Recovery with missing/unreadable disk: baseline cleared after reseed.
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("recovered"),
            metadata: NativeEditorDocument.DocumentMetadata(baseline: .absent)))
        XCTAssertFalse(document.hasSavedBaseline)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("recovered".utf8)), .unchanged)
        XCTAssertEqual(document.checkExternalChange(diskBytes: nil), .deleted)

        // #723 pending async capture survives reseed and still blocks a stale
        // mark after reseed+edit; fresh capture adopts the live buffer.
        let captureDocument = NativeEditorDocument(path: "/tmp/reload-capture", text: "abc")
        XCTAssertEqual(captureDocument.captureSaveBytes(), Array("abc".utf8))
        XCTAssertTrue(captureDocument.reloadFromBuffer(
            Buffer.fromText("xyz"),
            metadata: NativeEditorDocument.DocumentMetadata()))
        XCTAssertTrue(captureDocument.hasPendingSaveCapture)
        XCTAssertFalse(captureDocument.isDirty)
        try cursor(captureDocument, 3)
        _ = try captureDocument.insertText("!")
        XCTAssertEqual(captureDocument.text, "xyz!")
        XCTAssertFalse(captureDocument.markSaved(diskFingerprint: nil))
        XCTAssertTrue(captureDocument.isDirty)
        XCTAssertTrue(captureDocument.hasPendingSaveCapture)
        XCTAssertEqual(captureDocument.captureSaveBytes(), Array("xyz!".utf8))
        XCTAssertTrue(captureDocument.markSaved(diskFingerprint: nil))
        XCTAssertFalse(captureDocument.hasPendingSaveCapture)
        XCTAssertFalse(captureDocument.isDirty)
    }

    func testLargeFileReloadBaselineKeepsVersionOnlyDirtyRules() throws {
        // Tiny buffer flagged large via LoadOptions so the version-only dirty
        // rule is exercised without an 8 MiB allocation.
        let largeMode = KestrelBuffer.LargeFileMode(thresholdBytes: 1)
        let largeBuffer = try Buffer.load(
            bytes: Array("large".utf8),
            options: LoadOptions(largeFileMode: largeMode))
        XCTAssertTrue(largeBuffer.isLargeFile)
        let document = NativeEditorDocument(path: "/tmp/large-reload", text: "small")
        XCTAssertTrue(document.reloadFromBuffer(
            largeBuffer,
            metadata: NativeEditorDocument.DocumentMetadata(
                fileBytes: 5, baseline: .currentText)))
        XCTAssertTrue(document.editor.buffer.isLargeFile)
        XCTAssertTrue(document.hasSavedBaseline)
        XCTAssertFalse(document.isDirty)

        try cursor(document, 5)
        _ = try document.insertText("!")
        XCTAssertEqual(document.text, "large!")
        XCTAssertTrue(document.isDirty)
        _ = try document.undo()
        XCTAssertEqual(document.text, "large")
        XCTAssertTrue(document.isDirty,
                      "large files stay dirty by version after undo")

        // Reload with absent baseline stays dirty and uses the no-baseline
        // truth table.
        let absentBuffer = try Buffer.load(
            bytes: Array("large".utf8),
            options: LoadOptions(largeFileMode: largeMode))
        XCTAssertTrue(document.reloadFromBuffer(
            absentBuffer,
            metadata: NativeEditorDocument.DocumentMetadata(
                fileBytes: 5, baseline: .absent)))
        XCTAssertTrue(document.editor.buffer.isLargeFile)
        XCTAssertFalse(document.hasSavedBaseline)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("large".utf8)), .unchanged)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("other".utf8)), .conflict)

        // Explicit save re-establishes a clean version-only baseline.
        document.markSaved()
        XCTAssertTrue(document.hasSavedBaseline)
        XCTAssertFalse(document.isDirty)

        // Recovery-readable-disk baseline on a large buffer stays dirty
        // against disk and classifies localOnly/unchanged.
        let recoveredBuffer = try Buffer.load(
            bytes: Array("recovered".utf8),
            options: LoadOptions(largeFileMode: largeMode))
        XCTAssertTrue(document.reloadFromBuffer(
            recoveredBuffer,
            metadata: NativeEditorDocument.DocumentMetadata(
                fileBytes: 9, baseline: .savedText("on disk"))))
        XCTAssertTrue(document.editor.buffer.isLargeFile)
        XCTAssertTrue(document.hasSavedBaseline)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("on disk".utf8)), .localOnly)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("recovered".utf8)), .unchanged)
    }

    func testNoBaselineExternalChangeMatchesShellStrictUTF8TruthTable() {
        let document = NativeEditorDocument(
            path: "/tmp/no-baseline", text: "carried", baseline: .absent)
        XCTAssertFalse(document.hasSavedBaseline)

        // Valid UTF-8 rows agree with ExternalChangePlanner's no-baseline
        // truth table (same -> unchanged, different -> conflict, missing ->
        // deleted).
        for (disk, expected) in [
            ("carried", ExternalChangeVerdict.unchanged),
            ("other", ExternalChangeVerdict.conflict),
        ] {
            XCTAssertEqual(
                document.checkExternalChange(diskBytes: Array(disk.utf8)), expected)
            XCTAssertEqual(
                ExternalChangePlanner.classify(
                    savedText: nil, bufferText: "carried", diskText: disk),
                expected)
        }
        XCTAssertEqual(document.checkExternalChange(diskBytes: nil), .deleted)
        XCTAssertEqual(document.checkExternalChange(diskBytes: []), .conflict)

        // Invalid UTF-8 maps decode failure to conflict in the shell's
        // strict no-baseline path.
        let invalidBytes: [UInt8] = Array("carried".utf8) + [0xFF]
        XCTAssertEqual(document.checkExternalChange(diskBytes: invalidBytes), .conflict)

        // UTF-16LE BOM bytes are not valid strict UTF-8 -> conflict even
        // though the engine's lossy/BOM-aware Buffer.load would decode them
        // to matching text.
        let utf16Saved: [UInt8] = [0xFF, 0xFE]
            + Array("carried".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        XCTAssertEqual(document.checkExternalChange(diskBytes: utf16Saved), .conflict)

        // UTF-8 BOM is valid UTF-8 and Foundation strips it, matching
        // Buffer.load and the shell's String(data:encoding:.utf8) path.
        let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("carried".utf8)
        XCTAssertEqual(document.checkExternalChange(diskBytes: utf8BOM), .unchanged)

        // Strict decoding must not accept a lossy replacement match: a live
        // buffer containing U+FFFD still conflicts with invalid disk bytes
        // where direct engine Buffer.load would compare equal.
        let lossyBuffer = NativeEditorDocument(
            path: "/tmp/lossy", text: "carried\u{FFFD}", baseline: .absent)
        XCTAssertEqual(lossyBuffer.checkExternalChange(diskBytes: invalidBytes), .conflict)

        let empty = NativeEditorDocument(
            path: "/tmp/empty", text: "", baseline: .absent)
        XCTAssertEqual(empty.checkExternalChange(diskBytes: []), .unchanged)
    }

    func testSavedBaselineExternalChangeMatchesEngineAndCoreClassifier() {
        let document = NativeEditorDocument(
            path: "/tmp/saved-bom", text: "carried", savedText: "carried")
        XCTAssertTrue(document.hasSavedBaseline)

        let utf16Saved: [UInt8] = [0xFF, 0xFE]
            + Array("carried".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("carried".utf8)
        let invalidBytes: [UInt8] = Array("carried".utf8) + [0xFF]
        let cases: [([UInt8]?, ExternalChangeVerdict)] = [
            (Array("carried".utf8), .unchanged),
            (utf8BOM, .unchanged),
            (utf16Saved, .unchanged),
            (invalidBytes, .externalOnly),
            (Array("other".utf8), .externalOnly),
            (nil, .deleted),
        ]
        for (diskBytes, expected) in cases {
            XCTAssertEqual(document.checkExternalChange(diskBytes: diskBytes), expected)
            XCTAssertEqual(
                ExternalChangeClassifier.classify(
                    savedText: "carried", bufferText: "carried", diskBytes: diskBytes),
                expected)
        }

        // Dirty saved-baseline parity: valid baseline/live/other, BOM'd
        // baseline bytes, and lossy invalid bytes all match the engine path.
        let dirty = NativeEditorDocument(
            path: "/tmp/saved-dirty", text: "mine", savedText: "saved")
        XCTAssertTrue(dirty.hasSavedBaseline)
        XCTAssertTrue(dirty.isDirty)
        let utf8BOMSaved: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("saved".utf8)
        let utf16SavedBytes: [UInt8] = [0xFF, 0xFE]
            + Array("saved".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        let invalidSavedBytes: [UInt8] = Array("saved".utf8) + [0xFF]
        let dirtyCases: [([UInt8]?, ExternalChangeVerdict)] = [
            (Array("saved".utf8), .localOnly),
            (Array("mine".utf8), .unchanged),
            (Array("other".utf8), .conflict),
            (utf8BOMSaved, .localOnly),
            (utf16SavedBytes, .localOnly),
            (invalidSavedBytes, .conflict),
            (nil, .deleted),
        ]
        for (diskBytes, expected) in dirtyCases {
            XCTAssertEqual(dirty.checkExternalChange(diskBytes: diskBytes), expected)
            XCTAssertEqual(
                ExternalChangeClassifier.classify(
                    savedText: "saved", bufferText: "mine", diskBytes: diskBytes),
                expected)
        }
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
        XCTAssertEqual(document.primarySelection, Selection(anchor: 3, head: 1),
                       "reversed selection preserves anchor/head orientation")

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

    func testGraphemeBoundariesCRLFAndReversedSelectionProjection() throws {
        // CRLF is one grapheme/line break while both scalar halves remain
        // addressable engine scalar offsets.
        let crlf = NativeEditorDocument(path: "/tmp/crlf", text: "a\r\nb")
        XCTAssertEqual(crlf.charCount, 4)
        XCTAssertEqual(crlf.utf16Count, 4)
        XCTAssertEqual(crlf.lineCount, 2)
        try cursor(crlf, 1)
        _ = try crlf.move(.graphemeRight)
        XCTAssertEqual(crlf.primarySelection, .cursor(3),
                       "CRLF advances as one grapheme")
        _ = try crlf.move(.graphemeLeft)
        XCTAssertEqual(crlf.primarySelection, .cursor(1),
                       "CRLF retreats as one grapheme")
        XCTAssertEqual(crlf.utf16Offset(forCharIndex: 3), 3)

        var changes: [NativeEditorDocument.Change] = []
        crlf.onChange = { changes.append($0) }
        try cursor(crlf, 3)
        XCTAssertEqual(changes.last?.caretLine, 2)
        XCTAssertEqual(changes.last?.caretColumn, 1)
        changes.removeAll()
        try cursor(crlf, 1)
        XCTAssertEqual(changes.last?.caretLine, 1)
        XCTAssertEqual(changes.last?.caretColumn, 2,
                       "caret on CRLF terminator clamps to line content end")

        // Regional-indicator flag: 2 scalars, 4 UTF-16 units, one grapheme.
        let flag = NativeEditorDocument(path: "/tmp/flag", text: "a🇺🇸b")
        XCTAssertEqual(flag.charCount, 4)
        XCTAssertEqual(flag.utf16Count, 6)
        XCTAssertEqual(flag.utf16Offset(forCharIndex: 1), 1)
        XCTAssertEqual(flag.utf16Offset(forCharIndex: 3), 5)
        XCTAssertEqual(flag.utf16Offset(forCharIndex: 4), 6)
        try cursor(flag, 1)
        _ = try flag.move(.graphemeRight)
        XCTAssertEqual(flag.primarySelection, .cursor(3),
                       "flag advances past both regional indicators")
        _ = try flag.move(.graphemeLeft)
        XCTAssertEqual(flag.primarySelection, .cursor(1))

        // ZWJ family sequence: 7 scalars, 11 UTF-16 units, one grapheme.
        let zwj = NativeEditorDocument(path: "/tmp/zwj", text: "a👩‍👩‍👧‍👦b")
        XCTAssertEqual(zwj.charCount, 9)
        XCTAssertEqual(zwj.utf16Count, 13)
        XCTAssertEqual(zwj.utf16Offset(forCharIndex: 1), 1)
        XCTAssertEqual(zwj.utf16Offset(forCharIndex: 8), 12)
        XCTAssertEqual(zwj.utf16Offset(forCharIndex: 9), 13)
        try cursor(zwj, 1)
        _ = try zwj.move(.graphemeRight)
        XCTAssertEqual(zwj.primarySelection, .cursor(8),
                       "ZWJ sequence advances as one grapheme")
        _ = try zwj.move(.graphemeLeft)
        XCTAssertEqual(zwj.primarySelection, .cursor(1))

        // Combining mark stays attached to its base scalar in grapheme moves.
        let combining = NativeEditorDocument(
            path: "/tmp/combining-move", text: "e\u{301}!")
        XCTAssertEqual(combining.charCount, 3)
        try cursor(combining, 0)
        _ = try combining.move(.graphemeRight)
        XCTAssertEqual(combining.primarySelection, .cursor(2))
        _ = try combining.move(.graphemeLeft)
        XCTAssertEqual(combining.primarySelection, .cursor(0))

        // Reversed selection keeps anchor/head orientation while Change
        // projects canonical scalar range and caret at head.
        let reversed = NativeEditorDocument(
            path: "/tmp/reversed", text: "hello\nworld")
        var reversedChanges: [NativeEditorDocument.Change] = []
        reversed.onChange = { reversedChanges.append($0) }
        try select(reversed, 8, 2)
        XCTAssertEqual(reversed.primarySelection, Selection(anchor: 8, head: 2))
        XCTAssertEqual(reversed.primarySelectionRange, 2..<8)
        XCTAssertEqual(reversed.primarySelectionUTF16Range, 2..<8)
        XCTAssertEqual(reversedChanges.last?.selectedRange, 2..<8)
        XCTAssertEqual(reversedChanges.last?.caretLine, 1)
        XCTAssertEqual(reversedChanges.last?.caretColumn, 3)
    }

    func testChangeCaretColumnCountsCharactersOnNonASCIILines() throws {
        let cases: [(text: String, offsets: [(Int, Int, Int)])] = [
            ("e\u{301}x", [(0, 1, 1), (1, 1, 1), (2, 1, 2), (3, 1, 3)]),
            ("🇺🇸x", [(0, 1, 1), (1, 1, 1), (2, 1, 2), (3, 1, 3)]),
            ("👨‍👩‍👧‍👦x", [(0, 1, 1), (4, 1, 1), (7, 1, 2), (8, 1, 3)]),
            ("क्x", [(0, 1, 1), (1, 1, 1), (2, 1, 2), (3, 1, 3)]),
            ("a\r\ne\u{301}x", [(3, 2, 1), (5, 2, 2), (6, 2, 3)]),
        ]
        for item in cases {
            let document = NativeEditorDocument(
                path: "/tmp/columns", text: item.text, baseline: .currentText)
            var changes: [NativeEditorDocument.Change] = []
            document.onChange = { changes.append($0) }
            for (offset, expectedLine, expectedColumn) in item.offsets {
                changes.removeAll()
                try cursor(document, offset)
                let change = changes.last ?? document.currentChange()
                XCTAssertEqual(
                    change.caretLine, expectedLine,
                    "\(item.text.debugDescription) scalar \(offset) line")
                XCTAssertEqual(
                    change.caretColumn, expectedColumn,
                    "\(item.text.debugDescription) scalar \(offset) column")
            }
        }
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
        XCTAssertTrue(commands.isDirty,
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

    func testStaleAsyncCaptureAdoptSavedBaselinePreservesPendingRules() throws {
        let document = NativeEditorDocument(path: "/tmp/async-adopt", text: "abc")
        try cursor(document, 3)
        XCTAssertEqual(document.captureSaveBytes(), Array("abc".utf8))
        _ = try document.insertText("!")
        XCTAssertEqual(document.text, "abc!")
        XCTAssertTrue(document.hasPendingSaveCapture)
        XCTAssertTrue(document.isDirty)

        // Adopting a saved baseline never clears or refreshes the pending
        // async-save capture.
        XCTAssertTrue(document.adoptSavedBaseline(text: "saved"))
        XCTAssertTrue(document.hasPendingSaveCapture)
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("saved".utf8)), .localOnly)

        // Stale capture still blocks markSaved from adopting the live buffer;
        // shell metadata must not change on a refused mark. Because no
        // projected Change field changes, onChange stays silent.
        var changes: [NativeEditorDocument.Change] = []
        document.onChange = { changes.append($0) }
        let staleFingerprint = DiskFingerprint(
            modificationDate: Date(timeIntervalSince1970: 1), sizeBytes: 1)
        XCTAssertFalse(document.markSaved(diskFingerprint: staleFingerprint))
        XCTAssertNil(document.diskFingerprint)
        XCTAssertTrue(document.isDirty)
        XCTAssertTrue(document.hasPendingSaveCapture)
        XCTAssertEqual(document.fileBytes, 0)
        XCTAssertTrue(changes.isEmpty,
                      "refused stale mark emits no Change (fields unchanged)")

        // A fresh capture adopts the live buffer and updates metadata.
        XCTAssertEqual(document.captureSaveBytes(), Array("abc!".utf8))
        let freshFingerprint = DiskFingerprint(
            modificationDate: Date(timeIntervalSince1970: 2), sizeBytes: 4)
        XCTAssertTrue(document.markSaved(diskFingerprint: freshFingerprint))
        XCTAssertFalse(document.hasPendingSaveCapture)
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(changes.count, 1)
        XCTAssertFalse(changes[0].isDirty)
        XCTAssertEqual(document.diskFingerprint, freshFingerprint)
        XCTAssertEqual(document.fileBytes, 4)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("abc!".utf8)), .unchanged)
        XCTAssertEqual(
            document.checkExternalChange(diskBytes: Array("saved".utf8)), .externalOnly)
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

    // MARK: - Stable id override and transitional full-text replacement

    func testExplicitStableIDSurvivesRenameAndSetTextReplacementPreservesContract() throws {
        let document = NativeEditorDocument(
            path: "/tmp/old", text: "hello world", id: "/tmp/old#stable")
        XCTAssertEqual(document.id, "/tmp/old#stable")
        document.rename(to: "/tmp/new")
        XCTAssertEqual(document.id, "/tmp/old#stable")
        XCTAssertEqual(document.path, "/tmp/new")
        XCTAssertFalse(document.isDirty)

        try select(document, 8, 11)
        // Transitional whole-text replacement keeps clamped selection and
        // participates in the same undo/baseline authority.
        let outcome = try document.setText("HI")
        XCTAssertTrue(outcome.bufferChanged)
        XCTAssertEqual(document.text, "HI")
        XCTAssertEqual(document.primarySelectionRange, 2..<2,
                       "selection clamps to the new text length")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertTrue(document.canUndo)

        // No-op replacement leaves undo/dirty/selection untouched.
        let noOp = try document.setText("HI")
        XCTAssertFalse(noOp.bufferChanged)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        XCTAssertTrue(document.isDirty)

        _ = try document.undo()
        XCTAssertEqual(document.text, "hello world")
        XCTAssertEqual(document.primarySelectionRange, 8..<11)
        XCTAssertFalse(document.isDirty)
    }

    func testSetTextNoOpAppliesExplicitSelectionsAndCommitsCompositionWithChangeEvents() throws {
        let document = NativeEditorDocument(path: "/tmp/noop", text: "hello")
        try cursor(document, 2)
        var changes: [NativeEditorDocument.Change] = []
        document.onChange = { changes.append($0) }

        // Same text, no explicit selection/composition: true no-op.
        let same = try document.setText("hello")
        XCTAssertFalse(same.bufferChanged)
        XCTAssertEqual(changes.count, 0)
        XCTAssertEqual(document.primarySelectionRange, 2..<2)
        XCTAssertEqual(document.undoTree.transactionCount, 0)

        // Same text with explicit selection: selection updates and emits.
        let selected = try document.setText(
            "hello", selectionsAfter: SelectionSet([.cursor(4)]))
        XCTAssertFalse(selected.bufferChanged)
        XCTAssertEqual(document.primarySelectionRange, 4..<4)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.last?.selectedRange, 4..<4)
        XCTAssertEqual(document.undoTree.transactionCount, 0)

        // Re-applying the current selection is another no-op (no event).
        _ = try document.setText("hello", selectionsAfter: SelectionSet([.cursor(4)]))
        XCTAssertEqual(changes.count, 1)

        // No-op text while composing commits the composition (one undo
        // transaction) and emits so hosts observe the committed state.
        let composing = NativeEditorDocument(path: "/tmp/noop-ime", text: "ab")
        try cursor(composing, 2)
        _ = try composing.updateMarkedComposition(
            with: "に", selectedRange16: NSRange(location: 1, length: 0))
        XCTAssertTrue(composing.isComposingMarkedText)
        XCTAssertEqual(composing.undoTree.transactionCount, 0)
        var composingChanges: [NativeEditorDocument.Change] = []
        composing.onChange = { composingChanges.append($0) }
        let committed = try composing.setText(composing.text)
        XCTAssertFalse(committed.bufferChanged)
        XCTAssertFalse(composing.isComposingMarkedText)
        XCTAssertEqual(composing.text, "abに")
        XCTAssertEqual(composing.undoTree.transactionCount, 1)
        XCTAssertEqual(composingChanges.count, 1)
    }
}
