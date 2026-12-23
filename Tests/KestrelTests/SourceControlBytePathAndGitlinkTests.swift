import XCTest
import Foundation
import Darwin
import KestrelGit

@testable import Kestrel
@testable import KestrelGit

/// iOS Simulator coverage for non-UTF-8 byte paths and gitlinks processed
/// by KestrelGit directly (no Process / git CLI). Darwin APFS rejects raw
/// non-UTF-8 file names with EILSEQ, so those tests verify byte-exact
/// index/status/tree/blob/diff handling synthetically when the filesystem
/// refuses the names, and exercise the worktree when it accepts them.
final class SourceControlBytePathAndGitlinkTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelBytePathTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? removeDirectoryTreeBytes(Array(tempRoot.path.utf8))
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func initRepo(_ root: URL) throws {
        let git = root.appendingPathComponent(".git", isDirectory: true)
        for dir in ["objects/info", "objects/pack", "refs/heads", "refs/tags"] {
            try FileManager.default.createDirectory(
                at: git.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try Data("ref: refs/heads/main\n".utf8).write(
            to: git.appendingPathComponent("HEAD"))
        let config = """
        [core]
        \trepositoryformatversion = 0
        \tfilemode = true
        \tbare = false
        [user]
        \tname = Sim Byte Test
        \temail = sim-bytes@example.com

        """
        try Data(config.utf8).write(to: git.appendingPathComponent("config"))
    }

    private func rawByteNamesSupported(_ root: URL) -> Bool {
        var abs = Array(root.path.utf8)
        abs.append(UInt8(ascii: "/"))
        abs.append(contentsOf: [UInt8(ascii: "p"), 0x80])
        let fd = withByteCPath(abs) { open($0, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o644)) }
        if fd >= 0 {
            close(fd)
            _ = withByteCPath(abs) { Darwin.unlink($0) }
            return true
        }
        return errno != EILSEQ
    }

    private func writeRaw(dir: URL, rel: [UInt8], content: [UInt8]) throws {
        var abs = Array(dir.path.utf8)
        abs.append(UInt8(ascii: "/"))
        abs.append(contentsOf: rel)
        let parent = parentPathBytes(abs)
        if !parent.isEmpty { try createDirectoryAllBytes(parent) }
        let fd = withByteCPath(abs) {
            open($0, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o644))
        }
        guard fd >= 0 else { throw IOFailure("open raw path: \(errnoString())") }
        defer { close(fd) }
        try writeAllBytes(fd: fd, bytes: content, path: abs)
    }

    func testNonUTF8BytePathsPreserveDistinctRawNames() throws {
        try initRepo(tempRoot)
        let repo = try Repository.open(tempRoot.path)
        let nameA: [UInt8] = [UInt8(ascii: "a"), 0x80, UInt8(ascii: "."), UInt8(ascii: "t")]
        let nameB: [UInt8] = [UInt8(ascii: "a"), 0x81, UInt8(ascii: "."), UInt8(ascii: "t")]
        XCTAssertEqual(
            String(decoding: nameA, as: UTF8.self),
            String(decoding: nameB, as: UTF8.self))
        let contentA = Array("A\n".utf8)
        let contentB = Array("B\n".utf8)

        if rawByteNamesSupported(tempRoot) {
            try writeRaw(dir: tempRoot, rel: nameA, content: contentA)
            try writeRaw(dir: tempRoot, rel: nameB, content: contentB)
            let listed = try repo.statusWithOptions(StatusOptions(untracked: .files))
            XCTAssertEqual(Set(listed.map(\.pathBytes)), [nameA, nameB])
            try repo.stageFiles(pathsBytes: [nameA, nameB])
        } else {
            // Filesystem refuses non-UTF-8 names (EILSEQ); exercise the
            // same byte-path pipeline via synthetic index entries.
            let oidA = try repo.writeBlob(contentA)
            let oidB = try repo.writeBlob(contentB)
            var index = GitIndex()
            var entryA = GitIndexEntry(oidHex: oidA, pathBytes: nameA, mode: 0o100644)
            var entryB = GitIndexEntry(oidHex: oidB, pathBytes: nameB, mode: 0o100644)
            entryA.zeroStat()
            entryB.zeroStat()
            index.entries = [entryA, entryB]
            index.sortEntries()
            try repo.writeIndexState(index)
            let listed = try repo.statusWithOptions(StatusOptions(untracked: .files))
            XCTAssertEqual(Set(listed.map(\.pathBytes)), [nameA, nameB])
            XCTAssertEqual(listed.count, 2)
        }

        let index = try repo.loadIndexState()
        XCTAssertEqual(Set(index.entries.map(\.pathBytes)), [nameA, nameB])
        let parsed = try GitIndex.parse(index.serialized())
        XCTAssertEqual(
            Set(parsed.entries.map(\.pathBytes)), [nameA, nameB],
            "index round-trip must keep distinct raw paths, not collide at U+FFFD")

        let commit = try repo.commit(CommitOptions(message: "raw paths"))
        let tree = try repo.commitInfo(commit).treeOid
        let treeEntries = try repo.objectStore.readTree(tree)
        XCTAssertEqual(Set(treeEntries.map(\.nameBytes)), [nameA, nameB])
        XCTAssertEqual(
            treeEntries.first(where: { $0.nameBytes == nameA })?.oidHex,
            GitHash.blobID(for: contentA))
        XCTAssertEqual(
            treeEntries.first(where: { $0.nameBytes == nameB })?.oidHex,
            GitHash.blobID(for: contentB))

        let statusAfter = try repo.status()
        XCTAssertEqual(Set(statusAfter.map(\.pathBytes)), [nameA, nameB])
        let diffEntry = try XCTUnwrap(statusAfter.first(where: { $0.pathBytes == nameA }))
        let texts = try repo.fileDiffTexts(for: diffEntry)
        XCTAssertFalse(texts.binary)
        XCTAssertEqual(texts.headText, "A\n")
        XCTAssertEqual(texts.indexText, "A\n")
        XCTAssertTrue(try repo.fileDiffs(for: diffEntry).staged.isEmpty)
    }

    func testGitlinkMode160000DistinctNotBlobNotRecursed() throws {
        try initRepo(tempRoot)
        let repo = try Repository.open(tempRoot.path)
        let root = tempRoot.path
        try Data("root\n".utf8).write(
            to: tempRoot.appendingPathComponent("a.txt"))
        try repo.stageFile("a.txt")
        let initial = try repo.commit(CommitOptions(message: "initial"))

        let subPath = root + "/sub"
        let nestedFile = subPath + "/nested.txt"
        try FileManager.default.createDirectory(
            atPath: subPath + "/.git", withIntermediateDirectories: true)
        try Data("SECRET\n".utf8).write(to: URL(fileURLWithPath: nestedFile))

        let subBytes = Array("sub".utf8)
        var index = try repo.loadIndexState()
        var link = GitIndexEntry(oidHex: initial, pathBytes: subBytes, mode: 0o160000)
        link.zeroStat()
        index.upsert(link)
        try repo.writeIndexState(index)

        let status = try repo.statusWithOptions(StatusOptions(untracked: .files))
        let entry = try XCTUnwrap(status.first(where: { $0.pathBytes == subBytes }))
        XCTAssertEqual(entry.indexStatus, .added)
        XCTAssertEqual(entry.indexMode, 0o160000)
        XCTAssertEqual(entry.worktreeMode, 0o160000)
        XCTAssertTrue(entry.isGitlink)
        XCTAssertFalse(status.contains { $0.pathBytes == Array("sub/nested.txt".utf8) })
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET\n".utf8))))

        let commit = try repo.commit(CommitOptions(message: "gitlink"))
        let treeEntries = try repo.objectStore.readTree(try repo.commitInfo(commit).treeOid)
        let treeLink = try XCTUnwrap(treeEntries.first(where: { $0.nameBytes == subBytes }))
        XCTAssertEqual(treeLink.mode, 0o160000)
        XCTAssertEqual(treeLink.oidHex, initial)
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET\n".utf8))))

        // Restaging keeps the gitlink mode/id and never reads submodule bytes.
        try Data("SECRET2\n".utf8).write(to: URL(fileURLWithPath: nestedFile))
        try repo.stageFile(pathBytes: subBytes)
        let restaged = try XCTUnwrap(try repo.loadIndexState().entry(forPathBytes: subBytes))
        XCTAssertEqual(restaged.mode, 0o160000)
        XCTAssertEqual(restaged.oidHex, initial)
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET2\n".utf8))))
    }
}
