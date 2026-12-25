import UIKit
import XCTest

@testable import Kestrel

/// Sidebar pin plumbing, loose-file recency, timestamped new-file
/// naming/collisions, Scratchpad autosave debounce/flush, cloud
/// badge state, and conflict decisions (issue #73).
@MainActor
final class ScratchpadSidebarTests: XCTestCase {
    private var utc: TimeZone { TimeZone(secondsFromGMT: 0)! }

    private func utcDate(
        year: Int = 2026, month: Int = 12, day: Int = 15,
        hour: Int = 18, minute: Int = 42
    ) -> Date {
        var components = DateComponents()
        components.timeZone = utc
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    private func makeScratchpad() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Scratchpad73-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: - Timestamp naming and collisions

    func testTimestampNameUsesLocalMinuteFormat() {
        XCTAssertEqual(
            ScratchpadFileNamer.baseName(at: utcDate(), timeZone: utc),
            "Scratch 2026-12-15 18.42")
        XCTAssertEqual(
            ScratchpadFileNamer.candidateName(
                at: utcDate(), taken: [], timeZone: utc),
            "Scratch 2026-12-15 18.42.txt")
    }

    func testCollisionSuffixGoesBeforeExtensionAndIncrements() {
        let taken: Set<String> = ["Scratch 2026-12-15 18.42.txt"]
        XCTAssertEqual(
            ScratchpadFileNamer.candidateName(
                at: utcDate(), taken: taken, timeZone: utc),
            "Scratch 2026-12-15 18.42 2.txt")

        let takenMore: Set<String> = [
            "Scratch 2026-12-15 18.42.txt",
            "Scratch 2026-12-15 18.42 2.txt",
            "Scratch 2026-12-15 18.42 3.txt",
        ]
        XCTAssertEqual(
            ScratchpadFileNamer.candidateName(
                at: utcDate(), taken: takenMore, timeZone: utc),
            "Scratch 2026-12-15 18.42 4.txt")
    }

    func testCandidateNameHonoursExtension() {
        XCTAssertEqual(
            ScratchpadFileNamer.candidateName(
                at: utcDate(), taken: [], extension: ".md", timeZone: utc),
            "Scratch 2026-12-15 18.42.md")
        XCTAssertEqual(
            ScratchpadFileNamer.candidateName(
                at: utcDate(), taken: [], extension: "swift", timeZone: utc),
            "Scratch 2026-12-15 18.42.swift")
    }

    func testCreatorNeverOverwritesAnExistingTimestampedFile() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("Scratch 2026-12-15 18.42.txt")
        try "mine\n".write(to: first, atomically: true, encoding: .utf8)

        let creator = ScratchpadNewFileCreator(now: { self.utcDate() }, timeZone: utc)
        let created = try creator.create(in: root)

        XCTAssertEqual(created.lastPathComponent, "Scratch 2026-12-15 18.42 2.txt")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "mine\n")
        XCTAssertEqual(try String(contentsOf: created, encoding: .utf8), "")

        let third = try creator.create(in: root)
        XCTAssertEqual(third.lastPathComponent, "Scratch 2026-12-15 18.42 3.txt")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "mine\n")
    }

    func testNewScratchFilePaletteCommandIdentity() {
        XCTAssertEqual(ScratchpadCommand.newFileID, "new-scratch-file")
        XCTAssertEqual(ScratchpadCommand.newFileTitle, "New Scratch File")
        XCTAssertEqual(ScratchpadAutosave.debounceInterval, 1)
    }

    // MARK: - Loose-file recency ordering

    private func entry(
        _ name: String,
        directory: Bool = false,
        modified: Date? = nil
    ) -> DirectoryEntry {
        DirectoryEntry(
            url: URL(fileURLWithPath: "/Scratchpad/\(name)"),
            isDirectory: directory,
            modificationDate: modified)
    }

    func testLooseFilesSortMostRecentlyModifiedFirstBelowFolders() {
        let old = utcDate(hour: 9)
        let mid = utcDate(hour: 12)
        let new = utcDate(hour: 18)
        let entries = [
            entry("old.txt", modified: old),
            entry("zeta-project", directory: true, modified: new),
            entry("new.txt", modified: new),
            entry("alpha-project", directory: true, modified: old),
            entry("mid.txt", modified: mid),
        ]
        XCTAssertEqual(
            ScratchpadOrdering.sorted(entries).map(\.name),
            ["alpha-project", "zeta-project", "new.txt", "mid.txt", "old.txt"])
    }

    func testRecencyTiesBreakByNameAndMissingDatesSortLast() {
        let same = utcDate()
        let entries = [
            entry("b.txt", modified: same),
            entry("undated.txt"),
            entry("a.txt", modified: same),
        ]
        XCTAssertEqual(
            ScratchpadOrdering.sorted(entries).map(\.name),
            ["a.txt", "b.txt", "undated.txt"])
    }

    func testLoaderModificationDatesDriveRecencySort() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let older = root.appendingPathComponent("older.txt")
        let newer = root.appendingPathComponent("newer.txt")
        try "old".write(to: older, atomically: true, encoding: .utf8)
        try "new".write(to: newer, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: utcDate(hour: 9)],
            ofItemAtPath: older.path)
        try FileManager.default.setAttributes(
            [.modificationDate: utcDate(hour: 20)],
            ofItemAtPath: newer.path)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("proj"), withIntermediateDirectories: false)

        let loaded = FileBrowserLoader.contents(of: root)
        XCTAssertEqual(
            ScratchpadOrdering.sorted(loaded).map(\.name),
            ["proj", "newer.txt", "older.txt"])
    }

    // MARK: - Cloud (evicted file) state

    func testEvictedStateBadgesAndDownloadsOnOpen() {
        let evicted = ScratchpadCloudState.state(downloadingStatus: .notDownloaded)
        XCTAssertEqual(evicted, .notDownloaded)
        XCTAssertTrue(evicted.needsBadge)
        XCTAssertTrue(ScratchpadCloudState.shouldStartDownload(evicted))

        for status: URLUbiquitousItemDownloadingStatus in [.downloaded, .current] {
            let state = ScratchpadCloudState.state(downloadingStatus: status)
            XCTAssertEqual(state, .downloaded)
            XCTAssertFalse(state.needsBadge)
            XCTAssertFalse(ScratchpadCloudState.shouldStartDownload(state))
        }

        let unknown = ScratchpadCloudState.state(downloadingStatus: nil)
        XCTAssertEqual(unknown, .unknown)
        XCTAssertFalse(unknown.needsBadge)
        XCTAssertFalse(ScratchpadCloudState.shouldStartDownload(unknown))
    }

    func testLocalFilesAreNeverEvicted() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("loose.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)

        let loaded = FileBrowserLoader.contents(of: root)
        XCTAssertEqual(loaded.map(\.isEvictedFromCloud), [false])
        XCTAssertFalse(ScratchpadCloudDownloader.startDownloadingIfNeeded(at: file))
    }

    // MARK: - Conflict decisions

    func testConflictDecisionTruthTable() {
        typealias D = ScratchpadConflictDecision
        // Converged / only the buffer moved: saving is safe.
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "a", diskText: "a"), .noConflict)
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "b", diskText: "a"), .noConflict)
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "b", diskText: "b"), .noConflict)
        // Only the disk moved: reloading loses nothing.
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "a", diskText: "b"), .reloadIsSafe)
        // Both moved apart, or no baseline to prove otherwise: the
        // user must choose — never auto-picked.
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "b", diskText: "c"), .needsUserChoice)
        XCTAssertEqual(
            D.decide(savedText: nil, bufferText: "b", diskText: "c"), .needsUserChoice)
        // Gone on disk: the buffer is the only copy.
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "b", diskText: nil), .deletedOnDisk)
    }

    func testKeepBothNameFormatsAndCollides() {
        XCTAssertEqual(
            ScratchpadConflictNamer.candidateName(
                forOriginalName: "notes.txt", taken: [], at: utcDate(), timeZone: utc),
            "notes (conflict from 2026-12-15 18.42).txt")
        XCTAssertEqual(
            ScratchpadConflictNamer.candidateName(
                forOriginalName: "notes.txt",
                taken: ["notes (conflict from 2026-12-15 18.42).txt"],
                at: utcDate(), timeZone: utc),
            "notes (conflict from 2026-12-15 18.42) 2.txt")
        XCTAssertEqual(
            ScratchpadConflictNamer.candidateName(
                forOriginalName: "README", taken: [], at: utcDate(), timeZone: utc),
            "README (conflict from 2026-12-15 18.42)")
        XCTAssertEqual(
            ScratchpadConflictNamer.candidateName(
                forOriginalName: ".gitignore", taken: [], at: utcDate(), timeZone: utc),
            ".gitignore (conflict from 2026-12-15 18.42)")
    }

    func testKeepBothPreservesBothVersionsAndNeverOverwrites() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("notes.txt")
        try "other device version\n".write(
            to: original, atomically: true, encoding: .utf8)
        let preExistingSibling = root.appendingPathComponent(
            "notes (conflict from 2026-12-15 18.42).txt")
        try "earlier conflict\n".write(
            to: preExistingSibling, atomically: true, encoding: .utf8)

        let sibling = try ScratchpadConflictResolver.keepBoth(
            bufferText: "my version\n",
            otherText: "other device version\n",
            originalURL: original,
            at: utcDate(), timeZone: utc)

        XCTAssertEqual(
            sibling.lastPathComponent,
            "notes (conflict from 2026-12-15 18.42) 2.txt")
        XCTAssertEqual(
            try String(contentsOf: sibling, encoding: .utf8),
            "other device version\n")
        XCTAssertEqual(
            try String(contentsOf: original, encoding: .utf8), "my version\n")
        XCTAssertEqual(
            try String(contentsOf: preExistingSibling, encoding: .utf8),
            "earlier conflict\n")
    }

    // MARK: - Autosave: debounce, flush, scope

    private func scratchModel(
        root: URL,
        debounce: TimeInterval
    ) -> EditorWindowModel {
        let model = EditorWindowModel(autosaveDebounce: debounce)
        model.scratchpadRoot = root
        return model
    }

    private func seedScratchFile(
        in root: URL, name: String = "loose.txt", text: String = "v1\n"
    ) throws -> URL {
        let file = root.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    func testAutosaveWritesAfterQuietPeriodWithoutSynchronousWrite() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 0.05)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("v2\n", forPath: file.path)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")

        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v2\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    func testFlushAutosaveWritesImmediatelyAndCancelsTimer() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("flushed\n", forPath: file.path)
        XCTAssertEqual(model.flushAutosave(), [])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "flushed\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)

        // The cancelled timer must not resurrect a stale snapshot:
        // a later edit stays on its own (long) fuse.
        model.updateText("second\n", forPath: file.path)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "flushed\n")
    }

    func testTabSwitchFlushesPendingAutosave() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try seedScratchFile(in: root, name: "first.txt")
        let second = try seedScratchFile(in: root, name: "second.txt", text: "s1\n")
        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: first))
        XCTAssertTrue(model.openTextFile(at: second))
        model.select(path: first.path)

        model.updateText("first edited\n", forPath: first.path)
        model.select(path: second.path)

        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first edited\n")
        XCTAssertEqual(model.document(forPath: first.path)?.isDirty, false)
    }

    func testAutosaveDoesNotApplyOutsideScratchpad() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("Elsewhere73-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let file = try seedScratchFile(in: elsewhere)
        let model = scratchModel(root: root, debounce: 0.05)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("v2\n", forPath: file.path)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, true)
    }

    func testAutosaveRefusesToOverwriteExternalChangeAndReportsIt() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 60)
        var conflicts: [String] = []
        model.onAutosaveConflict = { conflicts.append($0) }
        XCTAssertTrue(model.openTextFile(at: file))

        // Another device edits under the open buffer (different
        // size, so the fingerprint certainly moves).
        try "edited elsewhere, longer\n".write(
            to: file, atomically: true, encoding: .utf8)
        model.updateText("my buffered edit\n", forPath: file.path)

        XCTAssertEqual(model.flushAutosave(), [file.path])
        XCTAssertEqual(conflicts, [file.path])
        XCTAssertEqual(
            try String(contentsOf: file, encoding: .utf8),
            "edited elsewhere, longer\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, true)
    }

    func testAutosaveCoalescesATypingBurstIntoTheLatestText() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 0.2)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("v2\n", forPath: file.path)
        model.updateText("v3 final\n", forPath: file.path)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")

        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v3 final\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    func testFlushWithNoPendingEditIsAHarmlessNoOp() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: file))

        XCTAssertEqual(model.flushAutosave(), [])
        XCTAssertTrue(model.flushAutosave(forPath: file.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    func testAutosaveAppliesInsideScratchpadProjectFolders() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = try seedScratchFile(in: project, name: "main.txt")
        let model = scratchModel(root: root, debounce: 0.05)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("fn main() {}\n", forPath: file.path)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "fn main() {}\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    func testCandidateNameWithEmptyExtensionHasNoDot() {
        XCTAssertEqual(
            ScratchpadFileNamer.candidateName(
                at: utcDate(), taken: [], extension: "", timeZone: utc),
            "Scratch 2026-12-15 18.42")
    }

    func testConflictDecisionWithoutBaselineOrWithDeletedDisk() {
        typealias D = ScratchpadConflictDecision
        // No baseline, but buffer and disk already agree: safe.
        XCTAssertEqual(
            D.decide(savedText: nil, bufferText: "same", diskText: "same"), .noConflict)
        // The file vanished: the buffer is the only copy, even when
        // it matches the last saved text.
        XCTAssertEqual(
            D.decide(savedText: "a", bufferText: "a", diskText: nil), .deletedOnDisk)
        XCTAssertEqual(
            D.decide(savedText: nil, bufferText: "b", diskText: nil), .deletedOnDisk)
    }

    func testEditingBackToSavedContentCancelsPendingAutosave() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 0.05)
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("transient\n", forPath: file.path)
        model.updateText("v1\n", forPath: file.path)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    // MARK: - Unresolved iCloud conflicts fail closed

    func testUnresolvedICloudConflictRefusesAutosaveAndReportsIt() async throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 0.05)
        model.hasUnresolvedICloudConflict = {
            $0.standardizedFileURL.path == file.standardizedFileURL.path
        }
        var conflicts: [String] = []
        model.onAutosaveConflict = { conflicts.append($0) }
        XCTAssertTrue(model.openTextFile(at: file))

        model.updateText("my buffered edit\n", forPath: file.path)
        try await Task.sleep(nanoseconds: 300_000_000)

        // Fail closed: disk keeps the other version, buffer keeps the
        // edit (still dirty), and the window is told to prompt.
        XCTAssertEqual(conflicts, [file.path])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, true)
        XCTAssertEqual(model.document(forPath: file.path)?.text, "my buffered edit\n")

        // Explicit flush also refuses and reports rather than writing.
        XCTAssertEqual(model.flushAutosave(), [file.path])
        XCTAssertEqual(conflicts, [file.path, file.path])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")
    }

    func testUnresolvedICloudConflictRefusesExplicitSaveUnlessKeepMineForcesIt() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root)
        let model = scratchModel(root: root, debounce: 60)
        model.hasUnresolvedICloudConflict = { _ in true }
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("mine\n", forPath: file.path)

        XCTAssertTrue(model.hasUnresolvedScratchpadConflict(forPath: file.path))
        XCTAssertFalse(model.saveDocument(forPath: file.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "v1\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, true)

        // Keep Mine is the explicit user choice and writes with force.
        XCTAssertTrue(model.saveDocument(forPath: file.path, forceOverwrite: true))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "mine\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    func testUnresolvedConflictDetectorIsScopedToScratchpadFiles() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratchFile = try seedScratchFile(in: root)
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("ElsewhereConflict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let otherFile = try seedScratchFile(in: elsewhere)

        let model = scratchModel(root: root, debounce: 60)
        model.hasUnresolvedICloudConflict = { _ in true }
        XCTAssertTrue(model.openTextFile(at: scratchFile))
        XCTAssertTrue(model.openTextFile(at: otherFile))

        // Ordinary workspaces keep explicit-save behavior even if the
        // detector would report a conflict for their path.
        model.updateText("outside edit\n", forPath: otherFile.path)
        XCTAssertFalse(model.hasUnresolvedScratchpadConflict(forPath: otherFile.path))
        XCTAssertTrue(model.saveDocument(forPath: otherFile.path))
        XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), "outside edit\n")

        model.updateText("scratch edit\n", forPath: scratchFile.path)
        XCTAssertTrue(model.hasUnresolvedScratchpadConflict(forPath: scratchFile.path))
        XCTAssertFalse(model.saveDocument(forPath: scratchFile.path))
        XCTAssertEqual(try String(contentsOf: scratchFile, encoding: .utf8), "v1\n")
    }

    func testUseOtherConflictVersionWritesOtherTextAndReloadsClean() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root, text: "local current\n")
        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: file))
        model.updateText("my buffered edit\n", forPath: file.path)
        XCTAssertTrue(model.document(forPath: file.path)?.isDirty == true)

        let used = model.useOtherConflictVersion(
            forPath: file.path, text: "other device version\n")

        XCTAssertTrue(used)
        XCTAssertEqual(
            try String(contentsOf: file, encoding: .utf8), "other device version\n")
        XCTAssertEqual(
            model.document(forPath: file.path)?.text, "other device version\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
    }

    func testUseOtherRefusesPathsOutsideScratchpadAndKeepsDisk() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("ElsewhereUseOther-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let otherFile = try seedScratchFile(in: elsewhere, text: "original\n")

        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: otherFile))
        model.updateText("edited\n", forPath: otherFile.path)

        XCTAssertFalse(model.useOtherConflictVersion(
            forPath: otherFile.path, text: "other\n"))
        XCTAssertEqual(
            try String(contentsOf: otherFile, encoding: .utf8), "original\n")
        XCTAssertEqual(
            model.document(forPath: otherFile.path)?.text, "edited\n")
    }

    // MARK: - Restoration of clean documents (issue #106)

    func testRestoredCleanScratchDocReloadsFromDiskOnOpen() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root, text: "on disk\n")
        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: file))
        XCTAssertEqual(model.document(forPath: file.path)?.text, "on disk\n")
        XCTAssertEqual(model.document(forPath: file.path)?.isDirty, false)
        // Clean documents carry no text in restoration state.
        XCTAssertNil(model.restorationState().documentTexts[file.path])

        let restored = EditorWindowModel()
        restored.apply(model.restorationState())
        // Reloaded from disk at restore time, still clean: typing
        // here and autosaving must not clobber the on-disk content.
        XCTAssertEqual(restored.document(forPath: file.path)?.text, "on disk\n")
        XCTAssertEqual(restored.document(forPath: file.path)?.isDirty, false)

        XCTAssertTrue(restored.openTextFile(at: file))
        XCTAssertEqual(restored.document(forPath: file.path)?.text, "on disk\n")
    }

    // MARK: - Lead bug regression (issue #188): stale find/replace on switch

    /// Dirty Test.swift open, Switch Without Saving into the Scratchpad:
    /// a whole-document Replace All request deferred from the previous
    /// document must never be applied to the newly selected scratch
    /// document (which previously overwrote the scratch file on disk
    /// via autosave with Test.swift's buffer).
    func testSwitchingToScratchDocNeverReplaysPreviousDocumentsReplaceAll() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratchFile = try seedScratchFile(
            in: root, name: "Scratch 2026-12-25 13.46.txt", text: "scratch original\n")
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("Workspace188-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let testFile = elsewhere.appendingPathComponent("Test.swift")
        try "struct Greeter {}\n".write(to: testFile, atomically: true, encoding: .utf8)

        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: testFile))
        model.updateText("struct shouter {}\n", forPath: testFile.path)
        XCTAssertTrue(model.openTextFile(at: scratchFile))
        model.select(path: testFile.path)
        XCTAssertEqual(try String(contentsOf: testFile, encoding: .utf8), "struct Greeter {}\n")

        let testDocument = try XCTUnwrap(model.nativeDocument(forPath: testFile.path))
        let scratchDocument = try XCTUnwrap(model.nativeDocument(forPath: scratchFile.path))
        let view = MetalEditorView(document: testDocument)

        // Replace All computes a whole-document request against Test.swift.
        let replaced = "struct shouter {}\n"
        let staleRequest = EditorFindReplaceRequest(
            range: 0..<testDocument.text.count,
            insertion: replaced,
            targetPath: testFile.path)
        view.applyFindReplace(staleRequest)
        XCTAssertEqual(testDocument.text, replaced)

        // Switch to the scratch file (as the workspace switch does).
        model.select(path: scratchFile.path)
        view.attach(document: scratchDocument)

        // A deferred replay of the old document's request must be refused.
        view.applyFindReplace(staleRequest)
        XCTAssertEqual(scratchDocument.text, "scratch original\n")
        XCTAssertEqual(model.document(forPath: scratchFile.path)?.isDirty, false)

        // Autosave/flush must leave the scratch file on disk untouched.
        XCTAssertEqual(model.flushAutosave(), [])
        XCTAssertEqual(
            try String(contentsOf: scratchFile, encoding: .utf8), "scratch original\n")
        XCTAssertEqual(
            try String(contentsOf: testFile, encoding: .utf8), "struct Greeter {}\n")
    }

    func testRestoredMissingScratchDocStaysEmptyPlaceholder() throws {
        let root = try makeScratchpad()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try seedScratchFile(in: root, text: "on disk\n")
        let model = scratchModel(root: root, debounce: 60)
        XCTAssertTrue(model.openTextFile(at: file))

        try FileManager.default.removeItem(at: file)

        let restored = EditorWindowModel()
        restored.apply(model.restorationState())
        XCTAssertEqual(restored.document(forPath: file.path)?.text, "")
        XCTAssertEqual(restored.document(forPath: file.path)?.isDirty, false)
    }
}
