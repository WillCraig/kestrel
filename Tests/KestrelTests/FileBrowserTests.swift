import XCTest

@testable import Kestrel

/// Unit tests for issue #43 (file browser robustness): file
/// operations (create/rename/delete without clobbering), atomic
/// writes, external-change detection and refresh, unsaved-changes
/// policy, and the async/windowed tree store behind large folders.
/// No XCUITests tonight, per coordinator instruction.
@MainActor
final class FileBrowserTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelFileBrowserTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func item(_ name: String, in directory: URL? = nil) -> URL {
        (directory ?? tempRoot).appendingPathComponent(name)
    }

    private func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Name validation

    func testValidatedNameRejectsUnusableNames() {
        for name in ["", "   ", ".", "..", "a/b", "dir/file.txt", "a\0b", "tab\tname"] {
            XCTAssertThrowsError(try FileOperations.validatedName(name), "name: \(name.debugDescription)") { error in
                XCTAssertTrue(error is FileOperationError, "name: \(name.debugDescription)")
            }
        }
    }

    func testValidatedNameTrimsAndAllowsDotfiles() throws {
        XCTAssertEqual(try FileOperations.validatedName("  day01.py  "), "day01.py")
        XCTAssertEqual(try FileOperations.validatedName(".gitignore"), ".gitignore")
        XCTAssertEqual(try FileOperations.validatedName("my notes.md"), "my notes.md")
    }

    // MARK: - Create

    func testCreateFileMakesEmptyFileAndRejectsDuplicateWithoutClobbering() throws {
        let operations = FileOperations()
        let url = try operations.createFile(named: "day01.py", in: tempRoot)
        XCTAssertEqual(url.path, item("day01.py").path)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "")

        try write("sentinel\n", to: url)
        XCTAssertThrowsError(try operations.createFile(named: "day01.py", in: tempRoot)) { error in
            XCTAssertEqual(error as? FileOperationError, .alreadyExists(url.path))
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "sentinel\n")
    }

    func testCreateFolderAndDuplicateRejection() throws {
        let operations = FileOperations()
        let folder = try operations.createFolder(named: "Day 01", in: tempRoot)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)

        XCTAssertThrowsError(try operations.createFolder(named: "Day 01", in: tempRoot)) { error in
            XCTAssertEqual(error as? FileOperationError, .alreadyExists(folder.path))
        }
        // A file with the same name also blocks folder creation.
        let file = try operations.createFile(named: "notes.md", in: tempRoot)
        XCTAssertThrowsError(try operations.createFolder(named: "notes.md", in: tempRoot)) { error in
            XCTAssertEqual(error as? FileOperationError, .alreadyExists(file.path))
        }
    }

    func testCreateInMissingOrNonDirectoryThrows() throws {
        let operations = FileOperations()
        XCTAssertThrowsError(try operations.createFile(named: "x.py", in: item("gone"))) { error in
            XCTAssertEqual(error as? FileOperationError, .notFound(item("gone").path))
        }
        let file = try operations.createFile(named: "plain.py", in: tempRoot)
        XCTAssertThrowsError(try operations.createFolder(named: "sub", in: file)) { error in
            XCTAssertEqual(error as? FileOperationError, .notDirectory(file.path))
        }
    }

    // MARK: - Rename / delete

    func testRenameMovesFilePreservingContent() throws {
        let operations = FileOperations()
        let original = item("old.py")
        try write("print(1)\n", to: original)

        let renamed = try operations.rename(original, to: "new.py")
        XCTAssertEqual(renamed.path, item("new.py").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try String(contentsOf: renamed, encoding: .utf8), "print(1)\n")
    }

    func testRenameOntoExistingThrowsAndKeepsBoth() throws {
        let operations = FileOperations()
        try write("a", to: item("a.py"))
        try write("b", to: item("b.py"))

        XCTAssertThrowsError(try operations.rename(item("a.py"), to: "b.py")) { error in
            XCTAssertEqual(error as? FileOperationError, .alreadyExists(item("b.py").path))
        }
        XCTAssertEqual(try String(contentsOf: item("a.py"), encoding: .utf8), "a")
        XCTAssertEqual(try String(contentsOf: item("b.py"), encoding: .utf8), "b")
    }

    func testRenameSameNameIsNoOpAndMissingThrows() throws {
        let operations = FileOperations()
        let url = try operations.createFile(named: "same.py", in: tempRoot)
        XCTAssertEqual(try operations.rename(url, to: "same.py"), url)
        XCTAssertThrowsError(try operations.rename(item("ghost.py"), to: "x.py")) { error in
            XCTAssertEqual(error as? FileOperationError, .notFound(item("ghost.py").path))
        }
    }

    func testDeleteRemovesFilesAndFolderTrees() throws {
        let operations = FileOperations()
        try write("x", to: item("gone.py"))
        try operations.delete(item("gone.py"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: item("gone.py").path))

        let folder = try operations.createFolder(named: "tree", in: tempRoot)
        try write("y", to: folder.appendingPathComponent("leaf.txt"))
        try operations.delete(folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        XCTAssertThrowsError(try operations.delete(item("gone.py"))) { error in
            XCTAssertEqual(error as? FileOperationError, .notFound(item("gone.py").path))
        }
    }

    // MARK: - Atomic writes

    func testAtomicWriteCreatesAndOverwrites() throws {
        let url = item("saved.py")
        try AtomicFileWriter.write(text: "one\n", to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "one\n")
        try AtomicFileWriter.write(text: "two\n", to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "two\n")
        // No temp residue after success.
        let names = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path)
        XCTAssertEqual(names, ["saved.py"])
    }

    func testAtomicWritePreservesPermissions() throws {
        let url = item("private.txt")
        try write("secret\n", to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        try AtomicFileWriter.write(text: "rotated\n", to: url)

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testAtomicWriteFailureLeavesOriginalAndNoTempBehind() throws {
        // Renaming a file over an existing directory must fail —
        // and the temp file must be cleaned up, dir untouched.
        let directory = item("target-dir")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let before = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path).sorted()

        XCTAssertThrowsError(try AtomicFileWriter.write(text: "payload", to: directory))

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let after = try FileManager.default.contentsOfDirectory(atPath: tempRoot.path).sorted()
        XCTAssertEqual(after, before, "no .kestrel-tmp residue may remain")
    }

    func testAtomicWriteToMissingDirectoryThrows() {
        XCTAssertThrowsError(
            try AtomicFileWriter.write(text: "x", to: item("nope/deep/file.txt")))
    }

    // MARK: - Snapshots

    func testDirectorySnapshotDetectsChildChanges() throws {
        try write("a", to: item("a.txt"))
        let first = try XCTUnwrap(DirectorySnapshot.snapshot(of: tempRoot))
        XCTAssertFalse(first.hasChanged(comparedTo: DirectorySnapshot.snapshot(of: tempRoot)!))

        try write("b", to: item("b.txt"))
        let added = DirectorySnapshot.snapshot(of: tempRoot)!
        XCTAssertTrue(first.hasChanged(comparedTo: added))

        try FileOperations().rename(item("b.txt"), to: "c.txt")
        let renamed = DirectorySnapshot.snapshot(of: tempRoot)!
        XCTAssertTrue(added.hasChanged(comparedTo: renamed))
        XCTAssertNil(DirectorySnapshot.snapshot(of: item("missing")))
    }

    // MARK: - Document model: rename/delete remapping

    func testRenameDocumentPreservesDirtyBufferAndSelection() throws {
        let file = item("before.py")
        try write("print(1)\n", to: file)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("print(2)\n", forPath: file.path)
        XCTAssertEqual(model.selectedDocument?.isDirty, true)

        let newPath = item("after.py").path
        XCTAssertTrue(model.renameDocument(from: file.path, to: newPath))
        let document = try XCTUnwrap(model.document(forPath: newPath))
        XCTAssertEqual(document.text, "print(2)\n")
        XCTAssertTrue(document.isDirty)
        XCTAssertEqual(model.selectedFileID, newPath)
        XCTAssertNil(model.document(forPath: file.path))
    }

    func testRenameFolderRemapsOpenChildren() throws {
        let folder = item("day01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let child = folder.appendingPathComponent("solution.py")
        try write("x\n", to: child)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: child))

        let newFolder = item("day-01")
        XCTAssertEqual(model.renameDocumentsUnder(folder.path, to: newFolder.path), 1)
        XCTAssertNotNil(model.document(forPath: newFolder.appendingPathComponent("solution.py").path))
        XCTAssertNil(model.document(forPath: child.path))
    }

    func testCloseDocumentsAtOrUnderClosesFolderChildrenOnly() throws {
        let folder = item("proj")
        let sibling = item("keep.py")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("a", to: folder.appendingPathComponent("a.py"))
        try write("b", to: folder.appendingPathComponent("b.py"))
        try write("k", to: sibling)

        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: folder.appendingPathComponent("a.py")))
        XCTAssertTrue(model.openTextFile(at: folder.appendingPathComponent("b.py")))
        XCTAssertTrue(model.openTextFile(at: sibling))
        XCTAssertEqual(model.selectedFileID, sibling.path)

        let closed = model.closeDocuments(atOrUnder: folder.path)
        XCTAssertEqual(Set(closed), [
            folder.appendingPathComponent("a.py").path,
            folder.appendingPathComponent("b.py").path,
        ])
        XCTAssertNotNil(model.document(forPath: sibling.path))
        XCTAssertEqual(model.selectedFileID, sibling.path)
        XCTAssertEqual(model.closeDocuments(atOrUnder: folder.path), [])
    }

    // MARK: - External changes: fingerprints, conflicts, refresh

    func testSaveRefusesExternalChangeUntilForced() throws {
        let file = item("conflict.py")
        try write("original line\n", to: file)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("my edit\n", forPath: file.path)

        // Another app edits the file underneath the dirty buffer.
        try write("external edit with more bytes\n", to: file)
        XCTAssertTrue(model.hasExternalChange(forPath: file.path))
        XCTAssertFalse(model.saveDocument(forPath: file.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "external edit with more bytes\n")
        XCTAssertEqual(model.selectedDocument?.text, "my edit\n")
        XCTAssertEqual(model.selectedDocument?.isDirty, true)

        XCTAssertTrue(model.saveDocument(forPath: file.path, forceOverwrite: true))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "my edit\n")
        XCTAssertEqual(model.selectedDocument?.isDirty, false)
        XCTAssertFalse(model.hasExternalChange(forPath: file.path))
    }

    func testReloadFromDiskDiscardsBufferAndCleans() throws {
        let file = item("reload.py")
        try write("v1\n", to: file)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("draft\n", forPath: file.path)
        try write("v2 from disk\n", to: file)

        XCTAssertTrue(model.reloadDocumentFromDisk(forPath: file.path))
        XCTAssertEqual(model.selectedDocument?.text, "v2 from disk\n")
        XCTAssertEqual(model.selectedDocument?.isDirty, false)
    }

    func testRefreshReloadsCleanButNeverDirty() throws {
        let cleanFile = item("clean.py")
        let dirtyFile = item("dirty.py")
        try write("clean v1\n", to: cleanFile)
        try write("dirty v1\n", to: dirtyFile)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: cleanFile))
        XCTAssertTrue(model.openTextFile(at: dirtyFile))
        model.updateText("dirty draft\n", forPath: dirtyFile.path)

        try write("clean v2 longer\n", to: cleanFile)
        try write("dirty v2 longer\n", to: dirtyFile)

        let reloaded = model.refreshCleanDocumentsFromDisk(under: tempRoot)
        XCTAssertEqual(reloaded, [cleanFile.path])
        XCTAssertEqual(model.document(forPath: cleanFile.path)?.text, "clean v2 longer\n")
        XCTAssertEqual(model.document(forPath: dirtyFile.path)?.text, "dirty draft\n")
        XCTAssertEqual(model.document(forPath: dirtyFile.path)?.isDirty, true)
    }

    func testSaveRecreatesExternallyDeletedFile() throws {
        let file = item("phoenix.py")
        try write("v1\n", to: file)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("resurrected\n", forPath: file.path)
        try FileManager.default.removeItem(at: file)

        XCTAssertFalse(model.hasExternalChange(forPath: file.path))
        XCTAssertTrue(model.saveDocument(forPath: file.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "resurrected\n")
    }

    func testSaveAllLocalDocumentsReportsFailures() throws {
        let good = item("good.py")
        let conflicted = item("conflicted.py")
        try write("g1\n", to: good)
        try write("c1\n", to: conflicted)
        let model = EditorWindowModel()
        XCTAssertTrue(model.openTextFile(at: good))
        XCTAssertTrue(model.openTextFile(at: conflicted))
        model.updateText("g2\n", forPath: good.path)
        model.updateText("c2\n", forPath: conflicted.path)
        try write("external longer\n", to: conflicted)

        let failed = model.saveAllLocalDocuments()
        XCTAssertEqual(failed, [conflicted.path])
        XCTAssertEqual(try String(contentsOf: good, encoding: .utf8), "g2\n")
        XCTAssertEqual(model.document(forPath: good.path)?.isDirty, false)
        XCTAssertEqual(model.document(forPath: conflicted.path)?.isDirty, true)
    }

    // MARK: - Unsaved-changes policy

    private func doc(_ path: String, dirty: Bool = true) -> EditorDocument {
        EditorDocument(path: path, text: "", isDirty: dirty)
    }

    func testUnsavedPolicyCountsOnlyDirtyLocalUnderRoot() {
        let root = item("ws")
        let documents = [
            doc(root.appendingPathComponent("a.py").path),
            doc(root.appendingPathComponent("sub/b.py").path),
            doc(root.appendingPathComponent("clean.py").path, dirty: false),
            doc(item("outside.py").path),
            doc(SampleProject.solutionPath),
            EditorDocument(
                path: root.appendingPathComponent("remote.py").path,
                text: "", isDirty: true,
                origin: .remote(hostID: UUID(), hostName: "host")),
        ]
        let dirty = UnsavedChangesPolicy.dirtyLocalDocuments(documents, under: root)
        XCTAssertEqual(dirty.map(\.path), [
            root.appendingPathComponent("a.py").path,
            root.appendingPathComponent("sub/b.py").path,
        ])
        XCTAssertTrue(UnsavedChangesPolicy.requiresConfirmation(for: documents, under: root))
        XCTAssertFalse(UnsavedChangesPolicy.requiresConfirmation(
            for: [doc(root.appendingPathComponent("clean.py").path, dirty: false)], under: root))
        // No workspace open: any dirty local file counts.
        XCTAssertEqual(
            UnsavedChangesPolicy.dirtyLocalDocuments(documents, under: nil).count, 3)
    }

    func testUnsavedSummaryWording() {
        XCTAssertEqual(UnsavedChangesPolicy.summary(dirtyDocuments: []),
                       "No files have unsaved changes.")
        XCTAssertEqual(UnsavedChangesPolicy.summary(dirtyDocuments: [doc("/ws/a.py")]),
                       "“a.py” has unsaved changes.")
        XCTAssertEqual(
            UnsavedChangesPolicy.summary(dirtyDocuments: [doc("/ws/a.py"), doc("/ws/b.py")]),
            "“a.py” and “b.py” have unsaved changes.")
        XCTAssertEqual(
            UnsavedChangesPolicy.summary(dirtyDocuments: [
                doc("/ws/a.py"), doc("/ws/b.py"), doc("/ws/c.py"), doc("/ws/d.py"),
            ]),
            "“a.py”, “b.py” and 2 more have unsaved changes.")
    }

    // MARK: - Tree store: async load, windowing, races

    private func fakeEntries(in directory: URL, count: Int) -> [DirectoryEntry] {
        (0..<count).map {
            DirectoryEntry(
                url: directory.appendingPathComponent("file\($0).txt"),
                isDirectory: false)
        }
    }

    private func waitUntilLoaded(_ store: WorkspaceTreeStore, _ directory: URL) async {
        for _ in 0..<200 {
            if await store.isLoaded(directory) { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitUntilLoadCalls(_ counter: LoadCounter, reach expected: Int) async {
        for _ in 0..<200 {
            if await counter.value >= expected { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testTreeStoreWindowsLargeListings() async {
        let all = fakeEntries(in: tempRoot, count: 600)
        let store = await MainActor.run {
            WorkspaceTreeStore(loader: { _ in all })
        }
        await store.loadIfNeeded(tempRoot)
        await waitUntilLoaded(store, tempRoot)

        var window = await store.visibleEntries(for: tempRoot)
        XCTAssertEqual(window.total, 600)
        XCTAssertEqual(window.visible.count, DirectoryWindowPolicy.pageSize)
        XCTAssertTrue(window.hasMore)

        await store.showMore(in: tempRoot)
        window = await store.visibleEntries(for: tempRoot)
        XCTAssertEqual(window.visible.count, DirectoryWindowPolicy.pageSize * 2)

        await store.showMore(in: tempRoot)
        window = await store.visibleEntries(for: tempRoot)
        XCTAssertEqual(window.visible.count, 600)
        XCTAssertFalse(window.hasMore)
    }

    func testTreeStoreDeduplicatesConcurrentLoads() async {
        let counter = LoadCounter()
        let store = await MainActor.run {
            WorkspaceTreeStore(loader: { _ in
                await counter.next()
                return []
            })
        }
        await store.loadIfNeeded(tempRoot)
        await store.loadIfNeeded(tempRoot)
        await store.loadIfNeeded(tempRoot)
        await waitUntilLoaded(store, tempRoot)
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
    }

    func testTreeStoreStaleLoadDoesNotOverwriteReload() async {
        let counter = LoadCounter()
        let stale = fakeEntries(in: tempRoot, count: 1)
        let fresh = [DirectoryEntry(url: item("fresh.txt"), isDirectory: false)]
        let store = await MainActor.run {
            WorkspaceTreeStore(loader: { _ in
                let call = await counter.next()
                if call == 1 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    return stale
                }
                return fresh
            })
        }
        await store.loadIfNeeded(tempRoot)   // slow, will go stale
        await store.reload(tempRoot)          // fast, supersedes it
        await waitUntilLoaded(store, tempRoot)
        var entries = await store.entries(for: tempRoot)
        XCTAssertEqual(entries.map(\.name), ["fresh.txt"])

        // Let the stale load finish; it must be dropped.
        try? await Task.sleep(nanoseconds: 400_000_000)
        entries = await store.entries(for: tempRoot)
        XCTAssertEqual(entries.map(\.name), ["fresh.txt"])
    }

    /// The sidebar `.task` can start the switched workspace's root load
    /// before `treeStore.reset()` runs for the workspace change (issue
    /// #98): reset cancels it, and the editor then calls `reload(newRoot)`
    /// while the re-rendered `.task` calls `loadIfNeeded(newRoot)`. That
    /// combined path must load the new root exactly once and drop the
    /// cancelled load's late result.
    func testTreeStoreResetThenReloadLoadsNewRootOnceAndDropsStale() async {
        let newRoot = item("new-root")
        let stale = [DirectoryEntry(url: item("stale-root.txt"), isDirectory: false)]
        let fresh = [DirectoryEntry(url: item("fresh-root.txt"), isDirectory: false)]
        let counter = LoadCounter()
        let gate = LoadGate()
        let store = await MainActor.run {
            WorkspaceTreeStore(loader: { _ in
                let call = await counter.next()
                if call == 1 {
                    await gate.wait() // stale load ignores cancellation
                    return stale
                }
                return fresh
            })
        }
        await store.loadIfNeeded(newRoot)
        await waitUntilLoadCalls(counter, reach: 1)
        await store.reset()
        await store.reload(newRoot)
        await store.loadIfNeeded(newRoot)
        await waitUntilLoaded(store, newRoot)
        var names = await store.entries(for: newRoot).map(\.name)
        XCTAssertEqual(names, ["fresh-root.txt"])
        let callsBeforeRelease = await counter.value
        XCTAssertEqual(callsBeforeRelease, 2,
                       "reload plus task loadIfNeeded must not double-load")

        await gate.release()
        try? await Task.sleep(nanoseconds: 150_000_000)
        names = await store.entries(for: newRoot).map(\.name)
        XCTAssertEqual(names, ["fresh-root.txt"],
                       "the cancelled load must not overwrite fresh rows")
        let callsAfterRelease = await counter.value
        XCTAssertEqual(callsAfterRelease, 2)
    }

    /// Closing the workspace (nil workspace URL) only resets the store:
    /// an in-flight load must be cancelled and its late result discarded,
    /// leaving the tree blank rather than resurrecting rows (issue #98).
    func testTreeStoreResetDropsInFlightLoadWhenWorkspaceCloses() async {
        let root = item("closed-root")
        let stale = [DirectoryEntry(url: item("closed-root.txt"), isDirectory: false)]
        let counter = LoadCounter()
        let gate = LoadGate()
        let store = await MainActor.run {
            WorkspaceTreeStore(loader: { _ in
                _ = await counter.next()
                await gate.wait()
                return stale
            })
        }
        await store.loadIfNeeded(root)
        await waitUntilLoadCalls(counter, reach: 1)
        await store.reset()
        let loadedAfterReset = await store.isLoaded(root)
        let loadingAfterReset = await store.isLoading(root)
        let entriesAfterReset = await store.entries(for: root)
        XCTAssertFalse(loadedAfterReset)
        XCTAssertFalse(loadingAfterReset)
        XCTAssertTrue(entriesAfterReset.isEmpty)

        await gate.release()
        try? await Task.sleep(nanoseconds: 150_000_000)
        let loadedAfterStale = await store.isLoaded(root)
        let entriesAfterStale = await store.entries(for: root)
        XCTAssertFalse(loadedAfterStale, "reset must discard the cancelled load's late result")
        XCTAssertTrue(entriesAfterStale.isEmpty)
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
    }

    func testTreeStoreRemoveStateDropsSubtree() async {
        let child = item("sub")
        let childEntries = fakeEntries(in: child, count: 2)
        let rootEntries = [DirectoryEntry(url: child, isDirectory: true)]
        let store = await MainActor.run {
            WorkspaceTreeStore(loader: { url in
                url.path == child.path ? childEntries : rootEntries
            })
        }
        await store.loadIfNeeded(tempRoot)
        await waitUntilLoaded(store, tempRoot)
        await store.loadIfNeeded(child)
        await waitUntilLoaded(store, child)
        let childCount = await store.entries(for: child).count
        XCTAssertEqual(childCount, 2)

        await store.removeState(under: child)
        let childLoaded = await store.isLoaded(child)
        let rootLoaded = await store.isLoaded(tempRoot)
        XCTAssertFalse(childLoaded)
        XCTAssertTrue(rootLoaded)
    }

    func testContentsAsyncHandlesThousandsOfEntries() async throws {
        let directory = item("huge")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0..<1200 {
            let path = directory.appendingPathComponent("f\(index).txt").path
            XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: nil, attributes: nil))
        }
        for name in ["zeta", "Alpha", "mid"] {
            try FileManager.default.createDirectory(
                at: directory.appendingPathComponent(name), withIntermediateDirectories: false)
        }

        let entries = await FileBrowserLoader.contentsAsync(of: directory)
        XCTAssertEqual(entries.count, 1203)
        XCTAssertEqual(entries.prefix(3).map(\.name), ["Alpha", "mid", "zeta"])
        XCTAssertTrue(entries.prefix(3).allSatisfy(\.isDirectory))
        XCTAssertTrue(entries.dropFirst(3).allSatisfy { !$0.isDirectory })
    }

    // MARK: - Watcher smoke (real vnode events are not asserted:
    // delivery timing on the simulator is not deterministic; the
    // snapshot/store logic above covers the refresh decisions).

    func testDirectoryWatcherWatchStopIsIdempotent() {
        let watcher = DirectoryWatcher()
        watcher.onChange = {}
        watcher.watch([tempRoot, item("missing")])
        watcher.stop()
        watcher.stop()
    }
}

/// Thread-safe call counter for injected tree-store loaders.
private actor LoadCounter {
    private(set) var value = 0

    func next() -> Int {
        value += 1
        return value
    }
}

/// One-shot async gate: holds a test loader in flight until the test
/// releases it, without timing-dependent sleeps.
private actor LoadGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
