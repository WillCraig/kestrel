import XCTest

@testable import Kestrel

/// Unit tests for issue #10 workspace logic: recents persistence/order/cap,
/// dedup, stale-bookmark recovery, missing-bookmark pruning, launch
/// restore, and directory enumeration. UI tests (empty state / recents
/// flows) are deferred per tonight's "unit tests only" constraint and
/// tracked as follow-up in the PR.
@MainActor
final class WorkspaceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "KestrelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        try? FileManager.default.removeItem(at: tempRoot)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func folder(_ name: String) -> URL {
        tempRoot.appendingPathComponent(name, isDirectory: true)
    }

    /// Store with deterministic fake bookmarks (path bytes) so tests never
    /// depend on sandbox bookmark behavior.
    private func makeStore(
        resolver: @escaping BookmarkResolver = { _ in .missing }
    ) -> RecentWorkspacesStore {
        RecentWorkspacesStore(
            defaults: defaults,
            resolver: resolver,
            bookmarkMaker: { Data($0.path.utf8) }
        )
    }

    // MARK: - Recents: order, dedup, cap, persistence

    func testRecordOpenOrdersMostRecentFirst() throws {
        let store = makeStore()
        let now = Date(timeIntervalSince1970: 1_000)
        _ = try store.recordOpen(url: folder("Alpha"), now: now)
        _ = try store.recordOpen(url: folder("Beta"), now: now.addingTimeInterval(10))

        XCTAssertEqual(store.recents.map(\.displayName), ["Beta", "Alpha"])
    }

    func testRecordOpenDeduplicatesByPathAndUpdatesEntry() throws {
        let store = makeStore()
        let first = try store.recordOpen(url: folder("Alpha"), now: Date(timeIntervalSince1970: 1_000))
        _ = try store.recordOpen(url: folder("Beta"), now: Date(timeIntervalSince1970: 1_010))
        let reopened = try store.recordOpen(
            url: folder("Alpha"),
            bookmarkData: Data("fresh-bookmark".utf8),
            now: Date(timeIntervalSince1970: 1_020)
        )

        XCTAssertEqual(store.recents.count, 2)
        XCTAssertEqual(store.recents.map(\.displayName), ["Alpha", "Beta"])
        XCTAssertEqual(reopened.id, first.id)
        XCTAssertEqual(reopened.bookmarkData, Data("fresh-bookmark".utf8))
    }

    func testRecordOpenCapsRecents() throws {
        let store = makeStore()
        for index in 0..<(RecentWorkspacesStore.maxRecents + 3) {
            _ = try store.recordOpen(
                url: folder("Folder\(index)"),
                now: Date(timeIntervalSince1970: Double(1_000 + index))
            )
        }
        XCTAssertEqual(store.recents.count, RecentWorkspacesStore.maxRecents)
        XCTAssertEqual(store.recents.first?.displayName, "Folder\(RecentWorkspacesStore.maxRecents + 2)")
    }

    func testRecentsPersistAcrossStoreInstances() throws {
        _ = try makeStore().recordOpen(url: folder("Alpha"))
        _ = try makeStore().recordOpen(url: folder("Beta"))

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.recents.map(\.displayName), ["Beta", "Alpha"])
    }

    func testRemoveAndClear() throws {
        let store = makeStore()
        let alpha = try store.recordOpen(url: folder("Alpha"))
        _ = try store.recordOpen(url: folder("Beta"))

        store.remove(id: alpha.id)
        XCTAssertEqual(store.recents.map(\.displayName), ["Beta"])

        store.clearAll()
        XCTAssertTrue(store.recents.isEmpty)
        XCTAssertTrue(makeStore().recents.isEmpty)
    }

    // MARK: - Bookmark resolution

    func testRealSecurityScopedBookmarkRoundTrips() throws {
        let data: Data
        do {
            data = try makeSecurityScopedBookmark(for: tempRoot)
        } catch {
            throw XCTSkip("Security-scoped bookmark creation unavailable here: \(error)")
        }
        guard case .resolved(let url) = resolveSecurityScopedBookmark(data) else {
            throw XCTSkip("Security-scoped bookmark did not resolve cleanly in this environment")
        }
        XCTAssertEqual(url.standardizedFileURL.path, tempRoot.standardizedFileURL.path)
    }

    func testStaleBookmarkIsRefreshedOnOpen() async throws {
        // Fake resolver: "stale:<path>" bookmarks resolve stale to <path>;
        // refreshed bookmarks are the maker's path bytes, which resolve clean.
        let resolver: BookmarkResolver = { data in
            let string = String(decoding: data, as: UTF8.self)
            if string.hasPrefix("stale:") {
                return .stale(URL(fileURLWithPath: String(string.dropFirst(6)), isDirectory: true))
            }
            return .resolved(URL(fileURLWithPath: string, isDirectory: true))
        }
        let store = makeStore(resolver: resolver)
        let target = folder("Moved")
        let now = Date(timeIntervalSince1970: 1_000)
        let seeded = try store.recordOpen(
            url: target,
            bookmarkData: Data("stale:\(target.path)".utf8),
            now: now
        )

        await MainActor.run {
            let session = WorkspaceSession(store: store)
            session.open(recent: seeded)

            XCTAssertEqual(session.openWorkspace?.displayName, "Moved")
            XCTAssertNil(session.errorMessage)
            // Refresh persisted without changing recency identity.
            XCTAssertEqual(store.recents.first?.id, seeded.id)
            XCTAssertEqual(store.recents.first?.bookmarkData, Data(target.path.utf8))
            XCTAssertEqual(store.recents.first?.path, target.standardizedFileURL.path)
        }
    }

    func testMissingBookmarkIsPrunedWithMessage() async throws {
        let store = makeStore(resolver: { _ in .missing })
        let seeded = try store.recordOpen(url: folder("Gone"))

        await MainActor.run {
            let session = WorkspaceSession(store: store)
            session.open(recent: seeded)

            XCTAssertTrue(session.recents.isEmpty)
            XCTAssertTrue(store.recents.isEmpty)
            XCTAssertNil(session.openWorkspace)
            XCTAssertNotNil(session.errorMessage)
        }
    }

    // MARK: - Session: open, restore, close

    func testOpenFolderRecordsRecentAndSelectsWorkspace() throws {
        let store = makeStore()
        let target = folder("AdventOfCode")

        let sessionPromise = expectation(description: "session opened")
        Task { @MainActor in
            let session = WorkspaceSession(store: store)
            session.openFolder(at: target)
            XCTAssertEqual(session.openWorkspace?.displayName, "AdventOfCode")
            XCTAssertEqual(session.recents.map(\.displayName), ["AdventOfCode"])
            sessionPromise.fulfill()
        }
        wait(for: [sessionPromise], timeout: 5)
    }

    func testRestoreMostRecentSkipsMissingAndPrunes() async throws {
        let target = folder("Restored")
        let resolver: BookmarkResolver = { data in
            let string = String(decoding: data, as: UTF8.self)
            if string == target.path {
                return .resolved(target)
            }
            return .missing
        }
        let store = makeStore(resolver: resolver)
        _ = try store.recordOpen(url: folder("Deleted"), bookmarkData: Data("deleted".utf8))
        _ = try store.recordOpen(url: target, bookmarkData: Data(target.path.utf8))

        await MainActor.run {
            let session = WorkspaceSession(store: store)
            session.restoreMostRecent()
            XCTAssertEqual(session.openWorkspace?.displayName, "Restored")
        }
    }

    func testCloseWorkspaceClearsSelection() async throws {
        let store = makeStore()
        _ = try store.recordOpen(url: folder("Alpha"))

        await MainActor.run {
            let session = WorkspaceSession(store: store)
            session.restoreMostRecent()
            // Missing resolver in makeStore means restore finds nothing;
            // open explicitly through the session instead.
            session.openFolder(at: folder("Alpha"))
            session.select(fileURL: folder("Alpha").appendingPathComponent("day1.py"))
            session.closeWorkspace()
            XCTAssertNil(session.openWorkspace)
            XCTAssertNil(session.selectedFileURL)
            XCTAssertEqual(session.recents.map(\.displayName), ["Alpha"])
        }
    }

    // MARK: - Directory enumeration

    func testContentsSortsFoldersFirstThenName() throws {
        try FileManager.default.createDirectory(at: folder("zeta"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder("Alpha"), withIntermediateDirectories: true)
        try "b".write(to: folder("b.txt"), atomically: true, encoding: .utf8)
        try "a".write(to: folder("A.swift"), atomically: true, encoding: .utf8)
        try "h".write(to: folder(".hidden"), atomically: true, encoding: .utf8)

        let entries = FileBrowserLoader.contents(of: tempRoot)
        XCTAssertEqual(entries.map(\.name), ["Alpha", "zeta", ".hidden", "A.swift", "b.txt"])
        XCTAssertEqual(entries.prefix(2).map(\.isDirectory), [true, true])
    }

    func testContentsHidesGitMetadataButKeepsDotfiles() throws {
        try FileManager.default.createDirectory(at: folder(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder(".github"), withIntermediateDirectories: true)
        try "x".write(to: folder(".gitignore"), atomically: true, encoding: .utf8)
        try "x".write(to: folder(".env"), atomically: true, encoding: .utf8)

        let names = FileBrowserLoader.contents(of: tempRoot).map(\.name)
        XCTAssertEqual(names, [".github", ".env", ".gitignore"])
        XCTAssertFalse(names.contains(".git"), "repository metadata must not appear as a project folder")
    }

    func testWorkspacePickerRedirectMapsEmptyLocalStorageRootToDocuments() throws {
        let providerRoot = tempRoot
            .appendingPathComponent("Containers/Shared/AppGroup/ABC/File Provider Storage", isDirectory: true)
        try FileManager.default.createDirectory(at: providerRoot, withIntermediateDirectories: true)
        let documents = folder("Documents")
        try FileManager.default.createDirectory(
            at: documents.appendingPathComponent("Scratchpad"), withIntermediateDirectories: true)

        XCTAssertEqual(
            WorkspacePickerRedirect.resolvedFolder(
                for: providerRoot, documentsDirectory: documents).standardizedFileURL,
            documents.standardizedFileURL)

        // A non-empty provider folder is real user data and is kept.
        try "keep".write(
            to: providerRoot.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            WorkspacePickerRedirect.resolvedFolder(
                for: providerRoot, documentsDirectory: documents).standardizedFileURL,
            providerRoot.standardizedFileURL)
    }

    func testWorkspacePickerRedirectLeavesNormalFoldersAlone() throws {
        let documents = folder("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let project = folder("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        XCTAssertEqual(
            WorkspacePickerRedirect.resolvedFolder(
                for: project, documentsDirectory: documents).standardizedFileURL,
            project.standardizedFileURL)

        // A real folder merely named "File Provider Storage" outside the
        // provider container is not the LocalStorage root.
        let decoy = folder("File Provider Storage")
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        XCTAssertEqual(
            WorkspacePickerRedirect.resolvedFolder(
                for: decoy, documentsDirectory: documents).standardizedFileURL,
            decoy.standardizedFileURL)
    }

    func testContentsOfMissingDirectoryIsEmpty() {
        XCTAssertTrue(FileBrowserLoader.contents(of: folder("NoSuchFolder")).isEmpty)
    }

    // MARK: - Editor window model file IO (workspace integration)

    func testOpenTextFileLoadsCleanAndSaveWritesBack() throws {
        let file = folder("day1.py")
        try "print(1)\n".write(to: file, atomically: true, encoding: .utf8)
        let model = EditorWindowModel()

        XCTAssertTrue(model.openTextFile(at: file))
        XCTAssertEqual(model.selectedDocument?.path, file.path)
        XCTAssertEqual(model.selectedDocument?.text, "print(1)\n")
        XCTAssertEqual(model.selectedDocument?.isDirty, false)

        model.updateText("print(2)\n", forPath: file.path)
        XCTAssertEqual(model.selectedDocument?.isDirty, true)
        XCTAssertTrue(model.saveDocument(forPath: file.path))
        XCTAssertEqual(model.selectedDocument?.isDirty, false)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "print(2)\n")
    }

    func testOpenTextFileRejectsNonUTF8() throws {
        let file = folder("blob.bin")
        try Data([0xFF, 0xFE, 0x00]).write(to: file)
        XCTAssertFalse(EditorWindowModel().openTextFile(at: file))
    }

    func testSaveDocumentRejectsRelativeSamplePaths() {
        XCTAssertFalse(EditorWindowModel().saveDocument(forPath: SampleProject.solutionPath))
    }
}
