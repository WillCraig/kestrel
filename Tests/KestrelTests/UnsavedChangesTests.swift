import XCTest
import KestrelBuffer
import KestrelEditor
import KestrelProject

@testable import Kestrel

/// Issue #50: unsaved-change indicators (saved-baseline dirty
/// semantics), external-change classification (Swift planner and
/// the native editor oracle agreeing), and the crash-recovery swap
/// store round-trip. S4-T migrated the former KestrelEditorHandle
/// C-ABI oracle assertions onto KestrelEditor.Editor /
/// KestrelBuffer.Buffer and LocalFs atomic saves.
@MainActor
final class UnsavedChangesTests: XCTestCase {

    // MARK: - Native editor helpers (shared with the former C-ABI oracle)

    private func openedEditor(_ text: String) throws -> KestrelEditor.Editor {
        KestrelEditor.Editor(
            buffer: try KestrelBuffer.Buffer.load(bytes: [UInt8](text.utf8)))
    }

    private func selectAllAndPaste(
        _ editor: KestrelEditor.Editor, _ text: String
    ) throws {
        let all = KestrelEditor.SelectionSet([
            KestrelEditor.Selection(anchor: 0, head: editor.buffer.lenChars),
        ])
        _ = try editor.handle(.setSelections(all))
        _ = try editor.handle(.paste(text))
    }

    /// Native equivalent of `kestrel_editor_save_to_path`: serialize the
    /// buffer in its loaded encoding/BOM/line endings and atomically write
    /// it via KestrelProject.LocalFs (temp sibling + fsync + rename,
    /// permissions preserved), then mark the editor saved. A failed write
    /// throws before `markSaved`, leaving dirty untouched. The native engine
    /// has no single `Editor.saveToPath` method; the shell composes these
    /// three steps, which this helper pins.
    private func save(_ editor: KestrelEditor.Editor, to path: String) -> Bool {
        do {
            let fs = try KestrelProject.LocalFs(root: "/")
            try fs.writeAtomic(path, editor.buffer.toBytes())
            editor.markSaved()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Planner truth table

    func testPlannerTruthTable() {
        typealias P = ExternalChangePlanner
        // Untouched.
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "a", diskText: "a"), .unchanged)
        // Only disk moved.
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "a", diskText: "b"), .externalOnly)
        // Only buffer moved.
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "b", diskText: "a"), .localOnly)
        // Both moved to the same content: converged, no prompt.
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "b", diskText: "b"), .unchanged)
        // Both moved apart.
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "b", diskText: "c"), .conflict)
        // Deleted beats everything (core: Deleted first).
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "a", diskText: nil), .deleted)
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "b", diskText: nil), .deleted)
        // Empty-but-present is not deleted.
        XCTAssertEqual(P.classify(savedText: "", bufferText: "", diskText: ""), .unchanged)
        // Both sides converged on empty: unchanged (core checks
        // disk == buffer first), not a conflict.
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "", diskText: ""), .unchanged)
        XCTAssertEqual(P.classify(savedText: "a", bufferText: "", diskText: "b"), .conflict)
        // No baseline: identical is fine, anything else conflicts.
        XCTAssertEqual(P.classify(savedText: nil, bufferText: "x", diskText: "x"), .unchanged)
        XCTAssertEqual(P.classify(savedText: nil, bufferText: "x", diskText: "y"), .conflict)
        XCTAssertEqual(P.classify(savedText: nil, bufferText: "x", diskText: nil), .deleted)
    }

    // MARK: - FNV-1a content hash (core `content_hash` parity)

    func testContentHashMatchesCoreVectors() {
        // FNV-1a 64 offset basis for the empty input.
        XCTAssertEqual(ContentHash.hexDigest(of: []), "cbf29ce484222325")
        // Published FNV-1a-64 test vector for "a".
        XCTAssertEqual(ContentHash.hexDigest(of: [UInt8]("a".utf8)), "af63dc4c8601ec8c")
        XCTAssertEqual(ContentHash.recoveryID(forKey: "a"), "af63dc4c8601ec8c")
    }

    // MARK: - Native editor: dirty tracking + classification oracle

    func testCoreIsDirtyLifecycle() throws {
        // S4-T: ported from KestrelEditorHandle(bytes:) onto
        // KestrelBuffer.Buffer.load + KestrelEditor.Editor. Bytes load into
        // the buffer as its saved baseline, so isDirty reads clean until an
        // edit diverges.
        let editor = try openedEditor("hello\n")
        XCTAssertFalse(editor.isDirty)

        // Replay an edit: select-all + paste diverges from saved.
        try selectAllAndPaste(editor, "hello world\n")
        XCTAssertTrue(editor.isDirty)

        // Editing back to the exact saved content cleans again
        // (core #450 contract).
        try selectAllAndPaste(editor, "hello\n")
        XCTAssertFalse(editor.isDirty)

        // markSaved re-baselines after a durable write.
        try selectAllAndPaste(editor, "changed\n")
        XCTAssertTrue(editor.isDirty)
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
    }

    func testCoreClassifierAgreesWithPlanner() throws {
        // S4-T: the oracle is now KestrelEditor.Editor.checkExternalChange
        // directly (the same native path ExternalChangeClassifier wraps),
        // seeded by selecting all and pasting the live buffer text.
        let cases: [(saved: String, buffer: String, disk: String?, ExternalChangeVerdict)] = [
            ("a\n", "a\n", "a\n", .unchanged),
            ("a\n", "a\n", "b\n", .externalOnly),
            ("a\n", "b\n", "a\n", .localOnly),
            ("a\n", "b\n", "b\n", .unchanged),
            ("a\n", "b\n", "c\n", .conflict),
            ("a\n", "b\n", nil, .deleted),
            ("", "", "", .unchanged),
            ("a\n", "", "", .unchanged),
            ("a\n", "", "b\n", .conflict),
            ("a\n", "", nil, .deleted),
            ("héllo\n", "héllo!\n", "a\n", .conflict),
        ]
        for (saved, buffer, disk, expected) in cases {
            let diskBytes = disk.map { [UInt8]($0.utf8) }
            let core = try nativeExternalVerdict(
                savedText: saved, bufferText: buffer, diskBytes: diskBytes)
            XCTAssertEqual(
                core, expected,
                "core verdict for saved=\(saved.debugDescription) buffer=\(buffer.debugDescription) disk=\(String(describing: disk))")
            XCTAssertEqual(
                ExternalChangePlanner.classify(
                    savedText: saved, bufferText: buffer, diskText: disk),
                expected,
                "planner verdict must mirror core")
        }
    }

    private func nativeExternalVerdict(
        savedText: String, bufferText: String, diskBytes: [UInt8]?
    ) throws -> ExternalChangeVerdict {
        let editor = KestrelEditor.Editor.fromText(savedText)
        try selectAllAndPaste(editor, bufferText)
        switch editor.checkExternalChange(diskBytes: diskBytes) {
        case .unchanged: return .unchanged
        case .externalOnly: return .externalOnly
        case .localOnly: return .localOnly
        case .conflict: return .conflict
        case .deleted: return .deleted
        }
    }

    func testCoreSaveBytesAndSaveToPath() throws {
        // S4-T: ported off KestrelEditorHandle(bytes:) / saveBytes /
        // saveToPath onto Buffer.load/toBytes + LocalFs.writeAtomic +
        // Editor.markSaved composition (see `save(_:to:)`).
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let editor = try openedEditor("one\n")
        XCTAssertEqual(editor.buffer.toBytes(), [UInt8]("one\n".utf8))

        try selectAllAndPaste(editor, "two\n")
        XCTAssertTrue(editor.isDirty)

        let target = directory.appendingPathComponent("Day01.java")
        XCTAssertTrue(save(editor, to: target.path))
        XCTAssertFalse(editor.isDirty)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "two\n")

        // A failed save (missing parent) leaves dirty untouched.
        try selectAllAndPaste(editor, "three\n")
        XCTAssertFalse(save(
            editor,
            to: directory.appendingPathComponent("missing/Day01.java").path))
        XCTAssertTrue(editor.isDirty)
    }

    // MARK: - Recovery store round-trip

    func testRecoveryStoreRoundTrip() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EditorRecoveryStore(
            directory: directory.appendingPathComponent("Recovery"))

        XCTAssertTrue(store.entries().isEmpty)

        let key = "/tmp/Day01.java"
        let payload = Data("recovered text\n".utf8)
        let id = store.save(key: key, targetPath: key, payload: payload)
        XCTAssertEqual(id, ContentHash.recoveryID(forKey: key))

        let entries = store.entries()
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.key, key)
        XCTAssertEqual(entry.targetPath, key)
        XCTAssertEqual(entry.payloadLen, UInt64(payload.count))
        XCTAssertEqual(entry.payloadHash, ContentHash.hexDigest(of: payload))
        XCTAssertEqual(entry.savedFingerprint, nil)
        // Target doesn't exist through the store root: core's safe
        // answer is "differs" for a non-empty payload.
        XCTAssertTrue(entry.differsFromTarget)

        XCTAssertEqual(store.restore(id: entry.id), payload)

        // Re-saving the same key overwrites in place (same id).
        let payload2 = Data("v2\n".utf8)
        XCTAssertEqual(
            store.save(key: key, targetPath: key, payload: payload2), entry.id)
        XCTAssertEqual(store.entries().count, 1)
        XCTAssertEqual(store.restore(id: entry.id), payload2)

        // Discard is idempotent for well-formed ids.
        XCTAssertTrue(store.discard(id: entry.id))
        XCTAssertTrue(store.entries().isEmpty)
        XCTAssertTrue(store.discard(id: entry.id))
        XCTAssertNil(store.restore(id: entry.id))
    }

    // MARK: - Model: saved-baseline dirty semantics

    func testDocumentDirtyDerivesFromSavedBaseline() {
        var clean = EditorDocument(path: "/tmp/a.txt", text: "one")
        XCTAssertFalse(clean.isDirty)
        clean.text = "two"
        XCTAssertTrue(clean.isDirty)
        clean.text = "one"
        XCTAssertFalse(clean.isDirty, "editing back to saved content cleans")

        let noBaseline = EditorDocument(path: "/tmp/b.txt", text: "x", isDirty: true)
        XCTAssertTrue(noBaseline.isDirty)
        XCTAssertNil(noBaseline.savedText)

        let explicit = EditorDocument(
            path: "/tmp/c.txt", text: "edited", savedText: "original")
        XCTAssertTrue(explicit.isDirty)
    }

    func testModelEditBackToSavedReadsClean() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Day01.java")
        try "line one\n".write(to: file, atomically: true, encoding: .utf8)

        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)

        model.updateText("line one edited\n", forPath: file.path)
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, true)

        model.updateText("line one\n", forPath: file.path)
        XCTAssertEqual(
            model.document(forPath: file.path)?.isDirty, false,
            "undoing back to the saved content cleans the tab")

        model.updateText("line one edited\n", forPath: file.path)
        XCTAssertTrue(model.saveDocument(forPath: file.path))
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
        XCTAssertEqual(
            model.document(forPath: file.path)?.savedText, "line one edited\n")
    }

    // MARK: - Model: external-change verdicts

    func testModelExternalVerdicts() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Day01.java")
        try "saved\n".write(to: file, atomically: true, encoding: .utf8)

        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))

        // Untouched.
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .unchanged)
        XCTAssertTrue(model.externalConflicts().isEmpty)

        // External edit only (buffer clean): reloadable, no prompt.
        try "external\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .externalOnly)
        XCTAssertTrue(model.externalConflicts().isEmpty)

        // Buffer edits too: conflict, promptable.
        model.updateText("mine\n", forPath: file.path)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .conflict)
        XCTAssertEqual(
            model.externalConflicts().map(\.path), [file.path])

        // Keep-mine path: force save wins and re-baselines.
        XCTAssertTrue(model.saveDocument(forPath: file.path, forceOverwrite: true))
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .unchanged)
        XCTAssertTrue(model.externalConflicts().isEmpty)

        // Deletion under a dirty buffer.
        model.updateText("mine again\n", forPath: file.path)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(model.externalChangeVerdict(forPath: file.path), .deleted)
        XCTAssertEqual(
            model.externalConflicts().map(\.verdict), [.deleted])
    }

    // MARK: - Model: recovery writes, prune, restore

    func testDebouncedRecoveryWriteAndDiscardOnSave() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Day01.java")
        try "saved\n".write(to: file, atomically: true, encoding: .utf8)
        let store = EditorRecoveryStore(
            directory: directory.appendingPathComponent("Recovery"))

        let model = EditorWindowModel(
            recoveryStore: store, recoveryDebounce: 0.05)
        XCTAssertTrue(model.openTextFile(at: file))
        XCTAssertTrue(store.entries().isEmpty)

        model.updateText("unsaved edit\n", forPath: file.path)
        // Debounced: nothing synchronously…
        XCTAssertTrue(store.entries().isEmpty)
        // …then the swap entry lands with the dirty text. Poll instead
        // of a fixed sleep: fixed sleeps flake when the debounce task is
        // starved under parallel simulator load (headless gate, Dec 2026).
        var entries = store.entries()
        let deadline = Date().addingTimeInterval(10)
        while entries.count != 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
            entries = store.entries()
        }
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(
            store.restore(id: entry.id), Data("unsaved edit\n".utf8))

        // Saving discards the entry (core's flow).
        XCTAssertTrue(model.saveDocument(forPath: file.path))
        XCTAssertTrue(store.entries().isEmpty)

        // Editing back to saved content discards a pending entry.
        model.updateText("second edit\n", forPath: file.path)
        model.flushRecoveryWrites()
        XCTAssertEqual(store.entries().count, 1)
        model.updateText("unsaved edit\n", forPath: file.path)
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testPruneAndRestoreRecoveredEntry() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Day01.java")
        try "on disk\n".write(to: file, atomically: true, encoding: .utf8)
        let store = EditorRecoveryStore(
            directory: directory.appendingPathComponent("Recovery"))

        // Entry whose payload already equals the file: pruned.
        _ = store.save(
            key: file.path, targetPath: file.path,
            payload: Data("on disk\n".utf8))
        // Entry with genuinely unsaved text (production keys are
        // document paths; a second file keeps this entry's key, and
        // therefore its save-time discard, honest): kept.
        let liveFile = directory.appendingPathComponent("Day02.java")
        try "day two on disk\n".write(to: liveFile, atomically: true, encoding: .utf8)
        let liveID = store.save(
            key: liveFile.path, targetPath: liveFile.path,
            payload: Data("recovered\n".utf8))
        XCTAssertNotNil(liveID)

        let model = EditorWindowModel(recoveryStore: store)
        XCTAssertEqual(model.pruneObsoleteRecoveryEntries(), 1)
        let remaining = model.recoveryEntries()
        XCTAssertEqual(remaining.count, 1)
        let entry = try XCTUnwrap(remaining.first)

        // Restore opens the file dirty against current disk text.
        XCTAssertTrue(model.restoreRecoveredEntry(entry))
        let document = try XCTUnwrap(model.document(forPath: liveFile.path))
        XCTAssertEqual(document.text, "recovered\n")
        XCTAssertEqual(document.savedText, "day two on disk\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(model.selectedFileID, liveFile.path)

        // The entry survives restore (discard happens on save).
        XCTAssertEqual(store.entries().count, 1)
        XCTAssertTrue(model.saveDocument(forPath: liveFile.path))
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testRestoreRefusesToClobberDirtyOpenDocument() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Day01.java")
        try "on disk\n".write(to: file, atomically: true, encoding: .utf8)
        let store = EditorRecoveryStore(
            directory: directory.appendingPathComponent("Recovery"))
        _ = store.save(
            key: file.path, targetPath: file.path,
            payload: Data("recovered\n".utf8))

        let model = EditorWindowModel(recoveryStore: store)
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("my live edits\n", forPath: file.path)

        let entry = try XCTUnwrap(store.entries().first)
        XCTAssertFalse(model.restoreRecoveredEntry(entry))
        XCTAssertEqual(
            model.document(forPath: file.path)?.text, "my live edits\n")
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "KestrelUnsavedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        return directory
    }
}
