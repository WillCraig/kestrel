import XCTest

@testable import Kestrel

/// Location resolution, creation, local fallback, and iCloud migration
/// naming for the Scratchpad folder (issue #70).
final class ScratchpadStoreTests: XCTestCase {
    func testFreeNameStaysUnchanged() {
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(for: "notes.txt", taken: []),
            "notes.txt")
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(for: ".gitignore", taken: ["notes.txt"]),
            ".gitignore")
    }

    func testFileClashInsertsLocalBeforeExtension() {
        let name = ScratchpadMigrationNames.destinationName(
            for: "notes.txt",
            taken: ["notes.txt"])
        XCTAssertEqual(name, "notes (local).txt")
    }

    func testNameWithoutExtensionAppendsLocalSuffix() {
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(for: "README", taken: ["README"]),
            "README (local)")
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(for: "aoc-2026", taken: ["aoc-2026"]),
            "aoc-2026 (local)")
    }

    func testHiddenFileWithoutFurtherDotAppendsLocalSuffix() {
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(
                for: ".gitignore",
                taken: [".gitignore"]),
            ".gitignore (local)")
    }

    func testMultiDotNameKeepsFinalExtension() {
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(
                for: "archive.tar.gz",
                taken: ["archive.tar.gz"]),
            "archive.tar (local).gz")
    }

    func testNumberedLocalSuffixSkipsNamesAlreadyTaken() {
        let taken: Set<String> = [
            "notes.txt",
            "notes (local).txt",
            "notes (local 2).txt",
        ]
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(for: "notes.txt", taken: taken),
            "notes (local 3).txt")
    }

    func testResolveUsesICloudDocumentsScratchpadAndCreatesIt() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedDirectory(localScratch)

        let resolution = try await ScratchpadStore(files: files).resolve()

        XCTAssertFalse(resolution.location.isLocalOnly)
        XCTAssertEqual(path(resolution.location.url), path(icloudScratch))
        XCTAssertTrue(files.itemExists(at: icloudScratch))
        XCTAssertTrue(resolution.moved.isEmpty)
        XCTAssertEqual(files.requestedContainerIdentifier, ScratchpadStore.containerIdentifier)
        XCTAssertEqual(ScratchpadStore.containerIdentifier, "iCloud.com.willcraig.kestrel")
    }

    func testUbiquityLookupRunsOffTheMainThread() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        _ = try await ScratchpadStore(files: files).resolve()
        XCTAssertEqual(files.ubiquityLookupOnMainThread, false)
    }

    func testResolveFallsBackToLocalDocumentsWhenUbiquityIsNil() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: nil, localDocuments: localDocuments)
        try files.seedFile(localScratch.appendingPathComponent("kept.txt"), data: Data("stay".utf8))

        let resolution = try await ScratchpadStore(files: files).resolve()

        XCTAssertTrue(resolution.location.isLocalOnly)
        XCTAssertEqual(path(resolution.location.url), path(localScratch))
        XCTAssertEqual(ScratchpadStore.localOnlyBanner, "Scratchpad is stored only on this iPad")
        XCTAssertTrue(files.itemExists(at: localScratch))
        XCTAssertTrue(resolution.moved.isEmpty)
        XCTAssertTrue(files.ubiquitousMoves.isEmpty)
        XCTAssertEqual(files.fileData(at: localScratch.appendingPathComponent("kept.txt")), Data("stay".utf8))
    }

    func testSecondResolveDoesNotRecreateOrMigrateAgain() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedFile(localScratch.appendingPathComponent("once.txt"), data: Data("a".utf8))
        let store = ScratchpadStore(files: files)

        let first = try await store.resolve()
        let second = try await store.resolve()

        XCTAssertEqual(first.moved, [ScratchpadMovedItem(fromName: "once.txt", toName: "once.txt")])
        XCTAssertEqual(second.location, first.location)
        XCTAssertTrue(second.moved.isEmpty)
        XCTAssertEqual(files.ubiquitousMoves.count, 1)
        XCTAssertFalse(files.itemExists(at: localScratch.appendingPathComponent("once.txt")))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("once.txt")),
            Data("a".utf8))
    }

    func testFileBlockingTheScratchpadPathIsNotReplaced() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedFile(icloudScratch, data: Data("not a folder".utf8))

        do {
            _ = try await ScratchpadStore(files: files).resolve()
            XCTFail("Expected resolve to refuse a file occupying the Scratchpad path")
        } catch ScratchpadStoreError.ioFailure(_) {
            XCTAssertEqual(files.fileData(at: icloudScratch), Data("not a folder".utf8))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMigrationMovesUniqueFilesAndProjectFolders() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedFile(localScratch.appendingPathComponent("loose.txt"), data: Data("loose".utf8))
        try files.seedFile(
            localScratch.appendingPathComponent("proj").appendingPathComponent("main.txt"),
            data: Data("fn main".utf8))
        try files.seedFile(icloudScratch.appendingPathComponent("already.txt"), data: Data("cloud".utf8))

        let resolution = try await ScratchpadStore(files: files).resolve()

        XCTAssertEqual(resolution.moved, [
            ScratchpadMovedItem(fromName: "loose.txt", toName: "loose.txt"),
            ScratchpadMovedItem(fromName: "proj", toName: "proj"),
        ])
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("loose.txt")),
            Data("loose".utf8))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("proj").appendingPathComponent("main.txt")),
            Data("fn main".utf8))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("already.txt")),
            Data("cloud".utf8))
        XCTAssertFalse(files.itemExists(at: localScratch.appendingPathComponent("loose.txt")))
        XCTAssertFalse(files.itemExists(at: localScratch.appendingPathComponent("proj")))
        XCTAssertEqual(
            files.ubiquitousMoves.map(\.destination.lastPathComponent),
            ["loose.txt", "proj"])
    }

    func testMigrationKeepsBothItemsWhenTheNameIsTaken() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedFile(icloudScratch.appendingPathComponent("notes.txt"), data: Data("from icloud".utf8))
        try files.seedFile(localScratch.appendingPathComponent("notes.txt"), data: Data("from ipad".utf8))
        try files.seedFile(localScratch.appendingPathComponent(".gitignore"), data: Data("target/\n".utf8))

        let resolution = try await ScratchpadStore(files: files).resolve()

        XCTAssertEqual(resolution.moved, [
            ScratchpadMovedItem(fromName: ".gitignore", toName: ".gitignore"),
            ScratchpadMovedItem(fromName: "notes.txt", toName: "notes (local).txt"),
        ])
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("notes.txt")),
            Data("from icloud".utf8))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("notes (local).txt")),
            Data("from ipad".utf8))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent(".gitignore")),
            Data("target/\n".utf8))
    }

    func testMigrationSuffixesDoNotCollideWithEachOther() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedFile(icloudScratch.appendingPathComponent("notes.txt"), data: Data("cloud".utf8))
        try files.seedFile(localScratch.appendingPathComponent("notes.txt"), data: Data("one".utf8))
        try files.seedFile(localScratch.appendingPathComponent("notes (local).txt"), data: Data("two".utf8))

        let resolution = try await ScratchpadStore(files: files).resolve()

        XCTAssertEqual(resolution.moved, [
            ScratchpadMovedItem(fromName: "notes (local).txt", toName: "notes (local).txt"),
            ScratchpadMovedItem(fromName: "notes.txt", toName: "notes (local 2).txt"),
        ])
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("notes.txt")),
            Data("cloud".utf8))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("notes (local).txt")),
            Data("two".utf8))
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("notes (local 2).txt")),
            Data("one".utf8))
    }

    func testMigrationFailureLeavesTheRemainingLocalItemInPlace() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: container, localDocuments: localDocuments)
        try files.seedFile(localScratch.appendingPathComponent("first.txt"), data: Data("1".utf8))
        try files.seedFile(localScratch.appendingPathComponent("second.txt"), data: Data("2".utf8))
        files.failMoveOfSourceNames = ["second.txt"]

        do {
            _ = try await ScratchpadStore(files: files).resolve()
            XCTFail("Expected migration to surface the move failure")
        } catch ScratchpadStoreError.ioFailure(_) {
            XCTAssertEqual(
                files.fileData(at: icloudScratch.appendingPathComponent("first.txt")),
                Data("1".utf8))
            XCTAssertEqual(
                files.fileData(at: localScratch.appendingPathComponent("second.txt")),
                Data("2".utf8))
            XCTAssertFalse(files.itemExists(at: icloudScratch.appendingPathComponent("second.txt")))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testResolveCreatesLocalScratchpadWhenNothingExistsYet() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: nil, localDocuments: localDocuments)

        let resolution = try await ScratchpadStore(files: files).resolve()

        XCTAssertTrue(resolution.location.isLocalOnly)
        XCTAssertEqual(path(resolution.location.url), path(localScratch))
        XCTAssertTrue(files.itemExists(at: localScratch))
        XCTAssertTrue(resolution.moved.isEmpty)
    }

    func testResolveWhenICloudAppearsLaterMigratesTheLocalFallback() async throws {
        let files = FakeScratchpadFiles(ubiquityRoot: nil, localDocuments: localDocuments)
        let store = ScratchpadStore(files: files)

        let localFirst = try await store.resolve()
        XCTAssertTrue(localFirst.location.isLocalOnly)
        try files.seedFile(localScratch.appendingPathComponent("offline.txt"), data: Data("made offline".utf8))

        files.ubiquityRoot = container
        let cloudSecond = try await store.resolve()

        XCTAssertFalse(cloudSecond.location.isLocalOnly)
        XCTAssertEqual(path(cloudSecond.location.url), path(icloudScratch))
        XCTAssertEqual(cloudSecond.moved, [
            ScratchpadMovedItem(fromName: "offline.txt", toName: "offline.txt"),
        ])
        XCTAssertEqual(
            files.fileData(at: icloudScratch.appendingPathComponent("offline.txt")),
            Data("made offline".utf8))
        XCTAssertFalse(files.itemExists(at: localScratch.appendingPathComponent("offline.txt")))
    }

    func testHiddenFileWithExtensionKeepsFinalExtension() {
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(
                for: ".config.json",
                taken: [".config.json"]),
            ".config (local).json")
    }

    func testTrailingDotNameAppendsLocalSuffixAtTheEnd() {
        XCTAssertEqual(
            ScratchpadMigrationNames.destinationName(for: "notes.", taken: ["notes."]),
            "notes. (local)")
    }

    func testSystemFileManagerCreatesTheResolvedScratchpad() async throws {
        let files = FileManagerScratchpadFiles()
        let resolution = try await ScratchpadStore(files: files).resolve()
        var isDirectory: ObjCBool = false
        let created = FileManager.default.fileExists(
            atPath: resolution.location.url.path,
            isDirectory: &isDirectory)
        XCTAssertTrue(created)
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(resolution.location.url.lastPathComponent, ScratchpadStore.folderName)

        if resolution.location.isLocalOnly {
            XCTAssertEqual(
                path(resolution.location.url.deletingLastPathComponent()),
                path(files.localDocumentsURL()))
            XCTAssertTrue(resolution.moved.isEmpty)
        } else {
            XCTAssertEqual(
                resolution.location.url.deletingLastPathComponent().lastPathComponent,
                "Documents")
        }
    }

    private var container: URL {
        URL(fileURLWithPath: "/icloud/container", isDirectory: true)
    }

    private var localDocuments: URL {
        URL(fileURLWithPath: "/local/Documents", isDirectory: true)
    }

    private var icloudScratch: URL {
        container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent(ScratchpadStore.folderName, isDirectory: true)
    }

    private var localScratch: URL {
        localDocuments.appendingPathComponent(ScratchpadStore.folderName, isDirectory: true)
    }

    private func path(_ url: URL) -> String {
        let raw = url.path
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        return String(raw.dropLast())
    }
}

/// In-memory stand-in for `FileManager`. `setUbiquitous` cannot be
/// exercised without a real iCloud container, so migration tests move
/// items here and fail if a destination is already occupied.
private final class FakeScratchpadFiles: ScratchpadFileLocating, @unchecked Sendable {
    var ubiquityRoot: URL?
    let localDocuments: URL
    var failMoveOfSourceNames: Set<String> = []

    private let lock = NSLock()
    private var directories: Set<String> = []
    private var files: [String: Data] = [:]
    private var recordedIdentifier: String?
    private var lookupOnMainThread: Bool?
    private var moves: [(source: URL, destination: URL)] = []

    init(ubiquityRoot: URL?, localDocuments: URL) {
        self.ubiquityRoot = ubiquityRoot
        self.localDocuments = localDocuments
    }

    func ubiquityContainerURL(for containerIdentifier: String?) -> URL? {
        lock.lock()
        recordedIdentifier = containerIdentifier
        lookupOnMainThread = Thread.isMainThread
        let root = ubiquityRoot
        lock.unlock()
        return root
    }

    func localDocumentsURL() -> URL {
        localDocuments
    }

    func itemExists(at url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(url)
        return directories.contains(key) || files[key] != nil
    }

    func createDirectoryIfNeeded(at url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        try insertDirectory(Self.key(url))
    }

    func childNames(at url: URL) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(url)
        guard directories.contains(key) else {
            throw ScratchpadStoreError.ioFailure("Not a folder.")
        }
        return children(of: key).sorted()
    }

    func makeUbiquitous(itemAt source: URL, destinationURL: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let src = Self.key(source)
        let dest = Self.key(destinationURL)
        if directories.contains(dest) || files[dest] != nil {
            throw ScratchpadStoreError.destinationExists(destinationURL.lastPathComponent)
        }
        if failMoveOfSourceNames.contains(source.lastPathComponent) {
            throw ScratchpadStoreError.ioFailure("Move failed.")
        }
        if let data = files.removeValue(forKey: src) {
            files[dest] = data
        } else if directories.contains(src) {
            moveDirectory(from: src, to: dest)
        } else {
            throw ScratchpadStoreError.ioFailure("Missing item \(source.lastPathComponent).")
        }
        moves.append((source, destinationURL))
    }

    func seedFile(_ url: URL, data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(url)
        try insertDirectory(Self.key(url.deletingLastPathComponent()))
        if directories.contains(key) {
            throw ScratchpadStoreError.ioFailure("\(url.lastPathComponent) is a folder.")
        }
        files[key] = data
    }

    func seedDirectory(_ url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        try insertDirectory(Self.key(url))
    }

    func fileData(at url: URL) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return files[Self.key(url)]
    }

    var requestedContainerIdentifier: String? {
        lock.lock()
        defer { lock.unlock() }
        return recordedIdentifier
    }

    var ubiquityLookupOnMainThread: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return lookupOnMainThread
    }

    var ubiquitousMoves: [(source: URL, destination: URL)] {
        lock.lock()
        defer { lock.unlock() }
        return moves
    }

    private func insertDirectory(_ key: String) throws {
        if files[key] != nil {
            throw ScratchpadStoreError.ioFailure("\(URL(fileURLWithPath: key).lastPathComponent) exists and is not a folder.")
        }
        var built = ""
        for part in key.split(separator: "/") {
            built += "/" + part
            if files[built] != nil {
                throw ScratchpadStoreError.ioFailure("\(part) exists and is not a folder.")
            }
            directories.insert(built)
        }
    }

    private func children(of key: String) -> [String] {
        let prefix = key + "/"
        var names: Set<String> = []
        for dir in directories where dir.hasPrefix(prefix) {
            let rest = dir.dropFirst(prefix.count)
            if !rest.isEmpty, !rest.contains("/") {
                names.insert(String(rest))
            }
        }
        for file in files.keys where file.hasPrefix(prefix) {
            let rest = file.dropFirst(prefix.count)
            if !rest.isEmpty, !rest.contains("/") {
                names.insert(String(rest))
            }
        }
        return Array(names)
    }

    private func moveDirectory(from src: String, to dest: String) {
        directories.remove(src)
        directories.insert(dest)
        let srcPrefix = src + "/"
        let destPrefix = dest + "/"
        let nestedDirs = directories.filter { $0.hasPrefix(srcPrefix) }
        for dir in nestedDirs {
            directories.remove(dir)
            directories.insert(destPrefix + dir.dropFirst(srcPrefix.count))
        }
        let nestedFiles = files.keys.filter { $0.hasPrefix(srcPrefix) }
        for file in nestedFiles {
            guard let data = files.removeValue(forKey: file) else { continue }
            files[destPrefix + file.dropFirst(srcPrefix.count)] = data
        }
    }

    private static func key(_ url: URL) -> String {
        let raw = url.path
        guard raw.count > 1, raw.hasSuffix("/") else { return raw }
        return String(raw.dropLast())
    }
}
