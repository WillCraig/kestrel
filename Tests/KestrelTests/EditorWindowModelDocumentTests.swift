import XCTest
import KestrelBuffer
import KestrelEditor

@testable import Kestrel

/// Focused U1b2 EditorWindowModel NativeEditorDocument authority adoption
/// tests (cutover plan Stage U1 §2.3 / §7; architecture §6.7).
@MainActor
final class EditorWindowModelDocumentTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelModelDocTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
        try super.tearDownWithError()
    }

    private func write(_ text: String, to name: String) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeRecoveryStore() -> EditorRecoveryStore {
        EditorRecoveryStore(directory: tempRoot.appendingPathComponent("Recovery"))
    }

    /// Polls for recovery entries instead of sleeping a fixed interval:
    /// fixed sleeps flake when the debounce task is starved under
    /// parallel simulator load (seen in the headless gate, Dec 2026).
    private func waitForRecoveryEntries(
        _ store: EditorRecoveryStore, count: Int, timeout: TimeInterval = 10
    ) async throws -> [RecoveryEntry] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let entries = store.entries()
            if entries.count == count { return entries }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return store.entries()
    }

    private final class MemoryBox {
        var available: UInt64
        init(_ available: UInt64) { self.available = available }
    }

    private func makeWatchdog(_ box: MemoryBox) -> MemoryWatchdog {
        MemoryWatchdog(
            thresholds: .default,
            availableMemoryProvider: { box.available },
            observeMemoryWarnings: false)
    }

    // MARK: - Registry and projection

    func testRegistryBacksProjectionForSamplesAndLookupByPathAndStableID() throws {
        let model = EditorWindowModel(
            memoryWatchdog: MemoryWatchdog(
                availableMemoryProvider: { 8 * 1024 * 1024 * 1024 },
                observeMemoryWarnings: false))
        XCTAssertEqual(model.documents.count, 3)
        let solution = try XCTUnwrap(model.nativeDocument(forPath: SampleProject.solutionPath))
        XCTAssertEqual(solution.id, SampleProject.solutionPath)
        XCTAssertTrue(model.nativeDocument(withID: SampleProject.solutionPath) === solution)
        XCTAssertTrue(solution.hasSavedBaseline)
        XCTAssertFalse(solution.isDirty)
        XCTAssertEqual(model.document(forPath: SampleProject.solutionPath)?.text, solution.text)

        // External/native mutation flows back into the @Published projection.
        _ = try solution.insertText("!")
        XCTAssertEqual(
            model.document(forPath: SampleProject.solutionPath)?.text,
            solution.text)
        XCTAssertEqual(model.selectedDocument?.path, SampleProject.solutionPath)
        XCTAssertTrue(model.document(forPath: SampleProject.solutionPath)?.isDirty ?? false)

        // A file-backed document round-trips metadata from the native authority.
        let file = try write("print(1)\n", to: "open.py")
        XCTAssertTrue(model.openTextFile(at: file))
        let opened = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        XCTAssertEqual(opened.id, file.path)
        let projected = try XCTUnwrap(model.document(forPath: file.path))
        XCTAssertEqual(projected.text, "print(1)\n")
        XCTAssertEqual(projected.savedText, "print(1)\n")
        XCTAssertFalse(projected.isDirty)
        XCTAssertEqual(projected.fileBytes, opened.fileBytes)
        XCTAssertEqual(projected.diskFingerprint, opened.diskFingerprint)
        XCTAssertEqual(model.selectedFileID, file.path)
    }

    // MARK: - Projection equality

    func testProjectedEditorDocumentEqualityExcludesNativeDirtyStorage() throws {
        let file = try write("same\n", to: "equality.py")
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        let projected = try XCTUnwrap(model.document(forPath: file.path))
        let standalone = EditorDocument(
            path: projected.path,
            text: projected.text,
            savedText: projected.savedText,
            origin: projected.origin,
            fileBytes: projected.fileBytes,
            degradation: projected.degradation,
            largeFileAssessment: projected.largeFileAssessment,
            holdsFullText: projected.holdsFullText,
            diskFingerprint: projected.diskFingerprint)
        XCTAssertEqual(projected, standalone)

        // Mutating a projected copy updates computed dirty state instead of
        // freezing equality on stale internal native-dirty storage.
        var mutated = projected
        mutated.text = "edited\n"
        XCTAssertTrue(mutated.isDirty)
        let standaloneEdited = EditorDocument(
            path: projected.path,
            text: "edited\n",
            savedText: projected.savedText,
            origin: projected.origin,
            fileBytes: projected.fileBytes,
            degradation: projected.degradation,
            largeFileAssessment: projected.largeFileAssessment,
            holdsFullText: projected.holdsFullText,
            diskFingerprint: projected.diskFingerprint)
        XCTAssertEqual(mutated, standaloneEdited)
    }

    // MARK: - updateText, dirty/save, undo, external verdict

    func testUpdateTextRoutesThroughNativeEngineAndUndoRefreshesProjection() throws {
        let file = try write("one\n", to: "edit.py")
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))

        model.updateText("two\n", forPath: file.path)
        XCTAssertEqual(native.text, "two\n")
        XCTAssertEqual(model.document(forPath: file.path)?.text, "two\n")
        XCTAssertEqual(model.document(forPath: file.path)?.savedText, "one\n")
        XCTAssertTrue(native.isDirty)
        XCTAssertTrue(model.document(forPath: file.path)?.isDirty ?? false)
        XCTAssertTrue(native.canUndo)

        // Undoing through the native authority cleans back to the baseline
        // and the model's value projection follows the change callback.
        _ = try native.undo()
        XCTAssertEqual(native.text, "one\n")
        XCTAssertEqual(model.document(forPath: file.path)?.text, "one\n")
        XCTAssertEqual(model.document(forPath: file.path)?.savedText, "one\n")
        XCTAssertFalse(native.isDirty)
        XCTAssertFalse(model.document(forPath: file.path)?.isDirty ?? true)

        // Editing back to the saved baseline through updateText also reads clean.
        model.updateText("changed\n", forPath: file.path)
        XCTAssertTrue(model.document(forPath: file.path)?.isDirty ?? false)
        model.updateText("one\n", forPath: file.path)
        XCTAssertFalse(model.document(forPath: file.path)?.isDirty ?? true)
        XCTAssertEqual(model.document(forPath: file.path)?.text, "one\n")
    }

    func testSaveMarksNativeBaselineWithDiskFingerprintAndClearsDirty() throws {
        let file = try write("saved\n", to: "save.py")
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        let originalFingerprint = native.diskFingerprint
        model.updateText("saved plus\n", forPath: file.path)
        XCTAssertTrue(native.isDirty)

        XCTAssertTrue(model.saveDocument(forPath: file.path))
        XCTAssertFalse(native.isDirty)
        XCTAssertTrue(native.hasSavedBaseline)
        XCTAssertNotEqual(native.diskFingerprint, originalFingerprint)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "saved plus\n")
        let projected = try XCTUnwrap(model.document(forPath: file.path))
        XCTAssertEqual(projected.text, "saved plus\n")
        XCTAssertEqual(projected.savedText, "saved plus\n")
        XCTAssertFalse(projected.isDirty)
        XCTAssertEqual(projected.diskFingerprint, native.diskFingerprint)
        XCTAssertEqual(projected.fileBytes, native.fileBytes)

        // Explicit save discards a stale async capture before re-baselining.
        _ = native.captureSaveBytes()
        model.updateText("saved again\n", forPath: file.path)
        XCTAssertTrue(native.hasPendingSaveCapture)
        XCTAssertTrue(model.saveDocument(forPath: file.path))
        XCTAssertFalse(native.hasPendingSaveCapture)
        XCTAssertFalse(native.isDirty)
        XCTAssertEqual(native.text, "saved again\n")
    }

    func testImportedSmallFileHasAbsentNativeBaselineAndNoBaselineExternalVerdicts() throws {
        let file = try write("carried\n", to: "imported.txt")
        let model = EditorWindowModel()
        let imported = try XCTUnwrap(model.importFile(at: file))
        XCTAssertTrue(imported.isDirty)
        XCTAssertNil(imported.savedText)
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        XCTAssertFalse(native.hasSavedBaseline)
        XCTAssertTrue(native.isDirty)
        XCTAssertNil(native.savedBaselineFingerprint)

        // Strict UTF-8 no-baseline truth table: equal -> unchanged,
        // different/invalid -> conflict, missing -> deleted.
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .unchanged)
        try "other\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .conflict)
        try Data([0xFF, 0xFE]).write(to: file)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .conflict)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .deleted)
        XCTAssertEqual(model.externalConflicts().map(\.verdict), [.deleted])
    }

    func testExternalChangeVerdictUsesNativeSavedBaselineAndPreservesGuards() throws {
        let file = try write("original\n", to: "external.py")
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .unchanged)

        try "external\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .externalOnly)
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        XCTAssertEqual(
            native.checkExternalChange(diskBytes: Array("external\n".utf8)), .externalOnly)

        model.updateText("mine\n", forPath: file.path)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .conflict)
        XCTAssertEqual(model.externalConflicts().map(\.path), [file.path])

        // Guards: relative/sample paths and preview/remote documents never classify.
        XCTAssertNil(model.externalChangeVerdict(forPath: SampleProject.solutionPath))
        XCTAssertNil(model.externalChangeVerdict(forPath: "/no/such/open/file"))
        model.openRemoteTextFile(
            atRemotePath: "/remote/ws/a.py", text: "x", hostID: UUID(), hostName: "host")
        XCTAssertNil(model.externalChangeVerdict(forPath: "/remote/ws/a.py"))
    }

    // MARK: - Reload and memory pressure

    func testReloadFromDiskReseedsNativeAuthorityClearingUndoAndFolds() throws {
        let file = try write("v1\nline two\n", to: "reload.py")
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        model.updateText("draft\n", forPath: file.path)
        XCTAssertTrue(native.isDirty)
        XCTAssertTrue(native.canUndo)
        try "v2 from disk\n".write(to: file, atomically: true, encoding: .utf8)

        XCTAssertTrue(model.reloadDocumentFromDisk(forPath: file.path))
        XCTAssertEqual(native.text, "v2 from disk\n")
        XCTAssertFalse(native.isDirty)
        XCTAssertTrue(native.hasSavedBaseline)
        XCTAssertFalse(native.canUndo)
        XCTAssertTrue(native.foldRanges.isEmpty)
        XCTAssertEqual(model.document(forPath: file.path)?.text, "v2 from disk\n")
        XCTAssertEqual(model.document(forPath: file.path)?.savedText, "v2 from disk\n")
        XCTAssertFalse(model.document(forPath: file.path)?.isDirty ?? true)
    }

    func testMemoryPressureTrimReseedsCleanNativeDocumentAsPreviewBaseline() throws {
        let url = tempRoot.appendingPathComponent("pressure.log")
        let line = "0123456789abcdef\n"
        let text = String(repeating: line, count: 3 * 1024 * 1024 / line.utf8.count + 1)
        try text.write(to: url, atomically: true, encoding: .utf8)
        let box = MemoryBox(8 * 1024 * 1024 * 1024)
        let limits = LargeFileLimits(
            fullTextLimitBytes: 64 * 1024 * 1024, previewByteLimit: 128)
        let model = EditorWindowModel(
            memoryWatchdog: makeWatchdog(box), largeFileLimits: limits)
        XCTAssertTrue(model.openTextFile(at: url))
        let native = try XCTUnwrap(model.nativeDocument(forPath: url.path))
        XCTAssertTrue(native.holdsFullText)
        XCTAssertFalse(native.isPreviewOnly)

        // Move focus away so the big document is in the background.
        model.select(path: SampleProject.notesPath)
        box.available = 128 * 1024 * 1024
        model.memoryWatchdog.pollOnce()

        XCTAssertEqual(native.degradation, .previewOnly)
        XCTAssertFalse(native.holdsFullText)
        XCTAssertTrue(native.isPreviewOnly)
        XCTAssertFalse(native.isDirty)
        XCTAssertTrue(native.hasSavedBaseline)
        XCTAssertLessThanOrEqual(native.text.utf8.count, 256)
        let projected = try XCTUnwrap(model.document(forPath: url.path))
        XCTAssertEqual(projected.text, native.text)
        XCTAssertEqual(projected.savedText, native.text)
        XCTAssertFalse(projected.isDirty)
        XCTAssertTrue(projected.isPreviewOnly)
        XCTAssertFalse(model.saveDocument(forPath: url.path))
        model.updateText("nope\n", forPath: url.path)
        XCTAssertEqual(native.text, projected.text)
    }

    func testLargeFileVersionOnlyDirtySurvivesProjectionUndoAndBackToSaved() throws {
        let line = "0123456789abcdef\n"
        let original = String(
            repeating: line, count: (8 * 1024 * 1024) / line.utf8.count + 2)
        let file = try write(original, to: "large-version-dirty.log")
        let box = MemoryBox(8 * 1024 * 1024 * 1024)
        let model = EditorWindowModel(memoryWatchdog: makeWatchdog(box))
        XCTAssertTrue(model.openTextFile(at: file))
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        XCTAssertTrue(native.editor.buffer.isLargeFile)
        XCTAssertFalse(native.isDirty)
        XCTAssertFalse(try XCTUnwrap(model.document(forPath: file.path)).isDirty)

        let edited = original + "!"
        model.updateText(edited, forPath: file.path)
        XCTAssertTrue(native.isDirty)
        XCTAssertTrue(try XCTUnwrap(model.document(forPath: file.path)).isDirty)
        XCTAssertEqual(model.dirtyDocuments(under: nil).map(\.path), [file.path])
        XCTAssertEqual(model.documents(atOrUnder: tempRoot.path).map(\.path), [file.path])

        // Edit -> undo back to the exact saved content: engine large-file
        // dirty is version-only, so both native and projection stay dirty.
        _ = try native.undo()
        XCTAssertEqual(native.text, original)
        XCTAssertTrue(native.isDirty)
        let afterUndo = try XCTUnwrap(model.document(forPath: file.path))
        XCTAssertEqual(afterUndo.text, original)
        XCTAssertEqual(afterUndo.savedText, original)
        XCTAssertTrue(afterUndo.isDirty, "projected large-file dirty must preserve native state")
        XCTAssertEqual(model.dirtyDocuments(under: nil).map(\.path), [file.path])
        XCTAssertTrue(
            try XCTUnwrap(model.documents(atOrUnder: tempRoot.path).first).isDirty)

        // updateText back to the exact saved content also stays dirty.
        model.updateText(edited, forPath: file.path)
        model.updateText(original, forPath: file.path)
        XCTAssertEqual(native.text, original)
        XCTAssertTrue(native.isDirty)
        let afterBackToSaved = try XCTUnwrap(model.document(forPath: file.path))
        XCTAssertEqual(afterBackToSaved.text, original)
        XCTAssertTrue(afterBackToSaved.isDirty)
        XCTAssertEqual(model.dirtyDocuments(under: nil).map(\.path), [file.path])
    }

    // MARK: - Recovery and restoration

    func testRecoveryRestoreUsesReadableDiskAsNativeBaselineAndMissingDiskAsAbsent() throws {
        let readableFile = try write("on disk\n", to: "recover.py")
        let missingFile = tempRoot.appendingPathComponent("gone.py")
        try "was here\n".write(to: missingFile, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: missingFile)
        let store = makeRecoveryStore()
        _ = store.save(
            key: readableFile.path, targetPath: readableFile.path,
            payload: Data("recovered\n".utf8))
        _ = store.save(
            key: missingFile.path, targetPath: missingFile.path,
            payload: Data("recovered missing\n".utf8))
        let model = EditorWindowModel(recoveryStore: store)
        XCTAssertTrue(model.openTextFile(at: readableFile))

        let readableEntry = try XCTUnwrap(
            model.recoveryEntries().first { $0.targetPath == readableFile.path })
        XCTAssertTrue(model.restoreRecoveredEntry(readableEntry))
        let readableNative = try XCTUnwrap(model.nativeDocument(forPath: readableFile.path))
        XCTAssertEqual(readableNative.text, "recovered\n")
        XCTAssertTrue(readableNative.hasSavedBaseline)
        XCTAssertTrue(readableNative.isDirty)
        XCTAssertEqual(
            readableNative.checkExternalChange(diskBytes: Array("on disk\n".utf8)), .localOnly)
        let readableProjected = try XCTUnwrap(model.document(forPath: readableFile.path))
        XCTAssertEqual(readableProjected.savedText, "on disk\n")
        XCTAssertTrue(readableProjected.isDirty)
        XCTAssertEqual(model.selectedFileID, readableFile.path)
        XCTAssertTrue(model.saveDocument(forPath: readableFile.path))
        XCTAssertFalse(readableNative.isDirty)
        XCTAssertTrue(store.entries().allSatisfy { $0.targetPath != readableFile.path })

        let missingEntry = try XCTUnwrap(
            model.recoveryEntries().first { $0.targetPath == missingFile.path })
        XCTAssertTrue(model.restoreRecoveredEntry(missingEntry))
        let missingNative = try XCTUnwrap(model.nativeDocument(forPath: missingFile.path))
        XCTAssertEqual(missingNative.text, "recovered missing\n")
        XCTAssertFalse(missingNative.hasSavedBaseline)
        XCTAssertTrue(missingNative.isDirty)
        XCTAssertEqual(
            missingNative.checkExternalChange(diskBytes: Array("recovered missing\n".utf8)),
            .unchanged)
        XCTAssertEqual(
            missingNative.checkExternalChange(diskBytes: Array("other\n".utf8)), .conflict)
        let missingProjected = try XCTUnwrap(model.document(forPath: missingFile.path))
        XCTAssertNil(missingProjected.savedText)
        XCTAssertTrue(missingProjected.isDirty)
        XCTAssertEqual(model.selectedFileID, missingFile.path)
        model.discardRecovery(forPath: missingFile.path)
    }

    func testRestorationCarriedTextArrivesDirtyWithAbsentNativeBaseline() {
        let model = EditorWindowModel()
        model.updateText("carried edit\n", forPath: SampleProject.solutionPath)
        let state = model.restorationState()
        XCTAssertEqual(state.documentTexts[SampleProject.solutionPath], "carried edit\n")

        let restored = EditorWindowModel(restoration: state)
        let native = restored.nativeDocument(forPath: SampleProject.solutionPath)
        XCTAssertNotNil(native)
        XCTAssertEqual(native?.text, "carried edit\n")
        XCTAssertFalse(native?.hasSavedBaseline ?? true)
        XCTAssertTrue(native?.isDirty ?? false)
        XCTAssertEqual(restored.document(forPath: SampleProject.solutionPath)?.text, "carried edit\n")
        XCTAssertNil(restored.document(forPath: SampleProject.solutionPath)?.savedText)
        XCTAssertTrue(restored.document(forPath: SampleProject.solutionPath)?.isDirty ?? false)
    }

    func testLateApplyCarriedTextUsesAbsentBaselineForDefaultSampleAndInitialFile() throws {
        let originalSample = try XCTUnwrap(
            SampleProject.documents(documentTexts: [:])
                .first { $0.path == SampleProject.solutionPath }?.text)
        let carriedSample = "carried sample edit\n"

        // Production shape: default model first (clean sample docs), then
        // apply(restoration:) carries dirty text for an existing sample path.
        let model = EditorWindowModel()
        XCTAssertFalse(try XCTUnwrap(model.document(forPath: SampleProject.solutionPath)).isDirty)
        model.apply(EditorSceneRestorationState(
            selectedFilePath: SampleProject.solutionPath,
            openFilePaths: [SampleProject.solutionPath],
            documentTexts: [SampleProject.solutionPath: carriedSample]))
        let sampleNative = try XCTUnwrap(
            model.nativeDocument(forPath: SampleProject.solutionPath))
        XCTAssertEqual(sampleNative.text, carriedSample)
        XCTAssertFalse(sampleNative.hasSavedBaseline)
        XCTAssertTrue(sampleNative.isDirty)
        let sampleProjected = try XCTUnwrap(
            model.document(forPath: SampleProject.solutionPath))
        XCTAssertEqual(sampleProjected.text, carriedSample)
        XCTAssertNil(sampleProjected.savedText)
        XCTAssertTrue(sampleProjected.isDirty)
        XCTAssertEqual(
            model.restorationState().documentTexts[SampleProject.solutionPath], carriedSample)
        // Editing back to the old clean sample text stays dirty (no baseline).
        model.updateText(originalSample, forPath: SampleProject.solutionPath)
        XCTAssertEqual(sampleNative.text, originalSample)
        XCTAssertFalse(sampleNative.hasSavedBaseline)
        XCTAssertTrue(sampleNative.isDirty)
        XCTAssertTrue(
            try XCTUnwrap(model.document(forPath: SampleProject.solutionPath)).isDirty)

        // Production shape: initialFile opens clean from disk, then late
        // apply() carries restored dirty text for that same absolute path.
        let diskText = "disk text\n"
        let file = try write(diskText, to: "late-apply.py")
        let initialModel = EditorWindowModel(
            initialFile: FileReference(path: file.path),
            memoryWatchdog: MemoryWatchdog(
                availableMemoryProvider: { 8 * 1024 * 1024 * 1024 },
                observeMemoryWarnings: false))
        XCTAssertFalse(try XCTUnwrap(initialModel.document(forPath: file.path)).isDirty)
        let carriedDisk = "restored carried edit\n"
        initialModel.apply(EditorSceneRestorationState(
            selectedFilePath: file.path,
            openFilePaths: [file.path],
            documentTexts: [file.path: carriedDisk]))
        let fileNative = try XCTUnwrap(initialModel.nativeDocument(forPath: file.path))
        XCTAssertEqual(fileNative.text, carriedDisk)
        XCTAssertFalse(fileNative.hasSavedBaseline)
        XCTAssertTrue(fileNative.isDirty)
        XCTAssertNil(initialModel.document(forPath: file.path)?.savedText)
        XCTAssertTrue(initialModel.document(forPath: file.path)?.isDirty ?? false)
        // No-baseline truth table: differing disk conflicts (not localOnly).
        XCTAssertEqual(initialModel.externalChangeVerdict(forPath: file.path), .conflict)
        // Editing back to the original disk text stays dirty and unchanged.
        initialModel.updateText(diskText, forPath: file.path)
        XCTAssertEqual(fileNative.text, diskText)
        XCTAssertFalse(fileNative.hasSavedBaseline)
        XCTAssertTrue(fileNative.isDirty)
        XCTAssertTrue(initialModel.document(forPath: file.path)?.isDirty ?? false)
        XCTAssertEqual(initialModel.externalChangeVerdict(forPath: file.path), .unchanged)
    }

    func testLateApplyPreservesPreExistingDirtyEdits() {
        let model = EditorWindowModel()
        model.updateText("live unsaved edit\n", forPath: SampleProject.solutionPath)
        let native = model.nativeDocument(forPath: SampleProject.solutionPath)
        XCTAssertTrue(native?.isDirty ?? false)
        model.apply(EditorSceneRestorationState(
            selectedFilePath: SampleProject.solutionPath,
            openFilePaths: [SampleProject.solutionPath],
            documentTexts: [SampleProject.solutionPath: "stale carried edit\n"]))
        XCTAssertEqual(native?.text, "live unsaved edit\n")
        XCTAssertEqual(
            model.document(forPath: SampleProject.solutionPath)?.text,
            "live unsaved edit\n")
        XCTAssertTrue(native?.isDirty ?? false)
        XCTAssertTrue(model.document(forPath: SampleProject.solutionPath)?.isDirty ?? false)
    }

    func testLateApplyEqualCarriedTextReseedsAbsentBaselineAndSchedulesRecovery() async throws {
        let originalSample = try XCTUnwrap(
            SampleProject.documents(documentTexts: [:])
                .first { $0.path == SampleProject.solutionPath }?.text)
        let store = makeRecoveryStore()
        let model = EditorWindowModel(recoveryStore: store, recoveryDebounce: 0.05)
        XCTAssertFalse(try XCTUnwrap(model.document(forPath: SampleProject.solutionPath)).isDirty)
        model.apply(EditorSceneRestorationState(
            openFilePaths: [SampleProject.solutionPath],
            documentTexts: [SampleProject.solutionPath: originalSample]))
        let native = try XCTUnwrap(
            model.nativeDocument(forPath: SampleProject.solutionPath))
        XCTAssertEqual(native.text, originalSample)
        XCTAssertFalse(native.hasSavedBaseline)
        XCTAssertTrue(native.isDirty)
        XCTAssertTrue(model.document(forPath: SampleProject.solutionPath)?.isDirty ?? false)

        let entries = try await waitForRecoveryEntries(store, count: 1)
        XCTAssertEqual(entries.count, 1, "equal-text carried reseed must schedule recovery")
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.key, SampleProject.solutionPath)
        XCTAssertEqual(store.restore(id: entry.id), Data(originalSample.utf8))
        model.discardRecovery(forPath: SampleProject.solutionPath)
    }

    // MARK: - Recovery debounce cancellation

    func testRecoveryDebounceCancellationAndSupersedingGenerationDoNotWriteStalePayload() async throws {
        let file = try write("v1\n", to: "recovery-cancel.txt")
        let store = makeRecoveryStore()
        let model = EditorWindowModel(recoveryStore: store, recoveryDebounce: 0.08)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("v2\n", forPath: file.path)
        model.discardRecovery(forPath: file.path)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(
            store.entries().isEmpty,
            "discarded debounce task must not resurrect a recovery entry")

        model.updateText("v3\n", forPath: file.path)
        model.updateText("v4\n", forPath: file.path)
        let entries = try await waitForRecoveryEntries(store, count: 1)
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(store.restore(id: entry.id), Data("v4\n".utf8),
                       "new schedule supersedes stale generation")
        model.discardRecovery(forPath: file.path)
    }

    // MARK: - Rename and identity

    func testRenamePreservesNativeIdentityBaselineAndUpdatesSelectedPath() throws {
        let file = try write("one\n", to: "before.py")
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        let native = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        let stableID = native.id
        model.updateText("two\n", forPath: file.path)
        XCTAssertTrue(native.isDirty)

        let newPath = tempRoot.appendingPathComponent("after.py").path
        XCTAssertTrue(model.renameDocument(from: file.path, to: newPath))
        XCTAssertEqual(native.id, stableID)
        XCTAssertEqual(native.path, newPath)
        XCTAssertTrue(native.isDirty)
        XCTAssertNil(model.nativeDocument(forPath: file.path))
        XCTAssertTrue(model.nativeDocument(withID: stableID) === native)
        XCTAssertEqual(model.selectedFileID, newPath)
        XCTAssertNil(model.document(forPath: file.path))
        let renamed = try XCTUnwrap(model.document(forPath: newPath))
        XCTAssertEqual(renamed.text, "two\n")
        XCTAssertEqual(renamed.savedText, "one\n")
        XCTAssertTrue(renamed.isDirty)

        // Re-opening the old path must not collide with the renamed
        // document's stable native id.
        XCTAssertTrue(model.openTextFile(at: file))
        let reopened = try XCTUnwrap(model.nativeDocument(forPath: file.path))
        XCTAssertNotEqual(reopened.id, stableID)
        XCTAssertFalse(reopened.id == native.id)
        XCTAssertTrue(model.nativeDocument(withID: reopened.id) === reopened)
        XCTAssertEqual(reopened.text, "one\n")
        XCTAssertFalse(reopened.isDirty)
    }

    // MARK: - Remote async save stale capture

    func testRemoteAsyncSaveEditBetweenCaptureAndResumeKeepsDirtyUntilFreshSave() async throws {
        let path = "/remote/ws/Day01.java"
        let model = EditorWindowModel()
        model.openRemoteTextFile(
            atRemotePath: path, text: "v1", hostID: UUID(), hostName: "host")
        let native = try XCTUnwrap(model.nativeDocument(forPath: path))
        model.updateText("v2", forPath: path)
        XCTAssertTrue(native.isDirty)

        nonisolated(unsafe) var sent: [(String, String)] = []
        model.remoteTextSaver = { path, text in
            sent.append((path, text))
            await MainActor.run {
                model.updateText("v3", forPath: path)
            }
            return true
        }
        let staleResult = await model.saveDocumentAsync(forPath: path)
        XCTAssertTrue(staleResult)
        XCTAssertEqual(sent.first?.1, "v2")
        XCTAssertEqual(native.text, "v3")
        XCTAssertTrue(native.isDirty, "edit during await must not be marked saved")
        XCTAssertTrue(native.hasPendingSaveCapture)

        // Fresh save captures the live text and re-baselines cleanly.
        model.remoteTextSaver = { path, text in
            sent.append((path, text))
            return true
        }
        let freshResult = await model.saveDocumentAsync(forPath: path)
        XCTAssertTrue(freshResult)
        XCTAssertEqual(sent.last?.1, "v3")
        XCTAssertFalse(native.isDirty)
        XCTAssertFalse(native.hasPendingSaveCapture)
        XCTAssertEqual(model.document(forPath: path)?.isDirty, false)
    }
}
