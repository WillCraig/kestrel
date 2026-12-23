import Darwin
import Foundation
import XCTest

@testable import KestrelGit

/// Non-UTF-8 worktree paths (byte-exact through index/status/stage/
/// commit/diff/discard/checkout) and gitlink (mode 160000) handling.
/// On filesystems that reject non-UTF-8 names (Darwin APFS returns
/// EILSEQ), the byte-path behavior is still exercised through synthetic
/// index/tree/blob objects so U+FFFD collision corruption is ruled out.
final class NonUTF8AndGitlinkTests: XCTestCase {
    private var roots: [String] = []

    override func tearDownWithError() throws {
        for root in roots {
            try? removeDirectoryTreeBytes(Array(root.utf8))
            try? FileManager.default.removeItem(atPath: root)
        }
        roots = []
    }

    // MARK: - Manual repo + raw POSIX helpers (no git CLI)

    private func makeAsciiDir(_ name: String) throws -> String {
        let root = makeTempDir(name)
        roots.append(root)
        return root
    }

    private func initGitDir(_ root: String) throws {
        let git = root + "/.git"
        for dir in ["objects/info", "objects/pack", "refs/heads", "refs/tags"] {
            try FileManager.default.createDirectory(
                atPath: git + "/" + dir, withIntermediateDirectories: true)
        }
        try Data("ref: refs/heads/main\n".utf8).write(
            to: URL(fileURLWithPath: git + "/HEAD"))
        let config = """
            [core]
            \trepositoryformatversion = 0
            \tfilemode = true
            \tbare = false
            [user]
            \tname = Byte Test
            \temail = bytes@example.com

            """
        try Data(config.utf8).write(to: URL(fileURLWithPath: git + "/config"))
    }

    private func writeRaw(
        dir: String,
        rel: [UInt8],
        content: [UInt8],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        var absolute = Array(dir.utf8)
        absolute.append(UInt8(ascii: "/"))
        absolute.append(contentsOf: rel)
        let parent = parentPathBytes(absolute)
        if !parent.isEmpty {
            try createDirectoryAllBytes(parent)
        }
        let fd = withByteCPath(absolute) {
            open($0, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o644))
        }
        guard fd >= 0 else {
            XCTFail("open \(displayPath(rel)) failed: \(errnoString())", file: file, line: line)
            return
        }
        defer { close(fd) }
        let bytes = content
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { ptr in
                Darwin.write(fd, ptr.baseAddress!.advanced(by: written), bytes.count - written)
            }
            if count < 0 {
                if errno == EINTR { continue }
                XCTFail("write failed: \(errnoString())", file: file, line: line)
                return
            }
            written += count
        }
    }

    private func readRaw(dir: String, rel: [UInt8]) throws -> [UInt8] {
        var absolute = Array(dir.utf8)
        absolute.append(UInt8(ascii: "/"))
        absolute.append(contentsOf: rel)
        return try readFileBytesRaw(absolute)
    }

    private func makeRawName(_ middle: UInt8, ext: String = ".txt") -> [UInt8] {
        [UInt8(ascii: "a"), middle] + Array(ext.utf8)
    }

    /// Whether the host filesystem accepts raw non-UTF-8 bytes in names.
    private func rawByteNamesSupported(_ root: String) -> Bool {
        var abs = Array(root.utf8)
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

    // MARK: - Non-UTF-8 paths

    func testNonUTF8PathsRoundTripWithoutReplacementCollision() throws {
        let root = try makeAsciiDir("nonutf8")
        try initGitDir(root)
        let repo = try Repository.open(root)

        let nameA = makeRawName(0x80)
        let nameB = makeRawName(0x81)
        XCTAssertEqual(
            String(decoding: nameA, as: UTF8.self),
            String(decoding: nameB, as: UTF8.self),
            "precondition: distinct raw names collide after lossy UTF-8 decoding")
        let dirA: [UInt8] = [UInt8(ascii: "d"), 0x80, UInt8(ascii: "r")]
        let dirB: [UInt8] = [UInt8(ascii: "d"), 0x81, UInt8(ascii: "r")]
        let nestedA = dirA + Array("/f.txt".utf8)
        let nestedB = dirB + Array("/f.txt".utf8)
        let contents: [[UInt8]: [UInt8]] = [
            nameA: Array("A\n".utf8),
            nameB: Array("B\n".utf8),
            nestedA: Array("FA\n".utf8),
            nestedB: Array("FB\n".utf8),
        ]

        if rawByteNamesSupported(root) {
            try exerciseWorktreeBytePaths(
                root: root, repo: repo,
                nameA: nameA, nameB: nameB, nestedA: nestedA, nestedB: nestedB)
        } else {
            try exerciseSyntheticBytePaths(
                repo: repo, names: [nameA, nameB, nestedA, nestedB], contents: contents)
        }
    }

    /// Full worktree round-trip when the filesystem accepts raw bytes.
    private func exerciseWorktreeBytePaths(
        root: String,
        repo: Repository,
        nameA: [UInt8],
        nameB: [UInt8],
        nestedA: [UInt8],
        nestedB: [UInt8]
    ) throws {
        let dirA: [UInt8] = [UInt8(ascii: "d"), 0x80, UInt8(ascii: "r")]
        let dirB: [UInt8] = [UInt8(ascii: "d"), 0x81, UInt8(ascii: "r")]
        try writeRaw(dir: root, rel: nameA, content: Array("A\n".utf8))
        try writeRaw(dir: root, rel: nameB, content: Array("B\n".utf8))
        try writeRaw(dir: root, rel: nestedA, content: Array("FA\n".utf8))
        try writeRaw(dir: root, rel: nestedB, content: Array("FB\n".utf8))

        let listed = try repo.statusWithOptions(StatusOptions(untracked: .files))
        let listedBytes = Set(listed.map(\.pathBytes))
        XCTAssertEqual(listedBytes, [nameA, nameB, nestedA, nestedB])
        let entryA = try XCTUnwrap(listed.first(where: { $0.pathBytes == nameA }))
        XCTAssertEqual(entryA.path, String(decoding: nameA, as: UTF8.self))
        XCTAssertEqual(entryA.worktreeStatus, .untracked)

        // Stage one raw path, then the rest in one batch.
        try repo.stageFile(pathBytes: nameA)
        let afterOne = try repo.statusWithOptions(StatusOptions(untracked: .files))
        XCTAssertEqual(
            afterOne.first(where: { $0.pathBytes == nameA })?.indexStatus, .added)
        XCTAssertEqual(
            afterOne.first(where: { $0.pathBytes == nameB })?.worktreeStatus, .untracked)

        try repo.stageFiles(pathsBytes: [nameB, nestedA, nestedB])
        let index = try repo.loadIndexState()
        XCTAssertEqual(Set(index.entries.map(\.pathBytes)), [nameA, nameB, nestedA, nestedB])
        for entry in index.entries {
            XCTAssertEqual(entry.path, String(decoding: entry.pathBytes, as: UTF8.self))
        }
        // Index serialization/parsing preserves raw bytes exactly.
        let parsed = try GitIndex.parse(index.serialized())
        XCTAssertEqual(Set(parsed.entries.map(\.pathBytes)), [nameA, nameB, nestedA, nestedB])

        let commit1 = try repo.commit(CommitOptions(message: "raw paths"))
        let treeOid = try repo.commitInfo(commit1).treeOid
        let rootTree = try repo.objectStore.readTree(treeOid)
        let rootNames = Set(rootTree.map(\.nameBytes))
        XCTAssertTrue(rootNames.contains(nameA))
        XCTAssertTrue(rootNames.contains(nameB))
        XCTAssertTrue(rootNames.contains(dirA))
        XCTAssertTrue(rootNames.contains(dirB))
        let flat = try repo.treeEntryMapBytes(treeOid)
        XCTAssertEqual(Set(flat.keys), [nameA, nameB, nestedA, nestedB])
        XCTAssertEqual(flat[nameA]?.oid, GitHash.blobID(for: Array("A\n".utf8)))
        XCTAssertEqual(flat[nameB]?.oid, GitHash.blobID(for: Array("B\n".utf8)))
        XCTAssertEqual(flat[nestedA]?.oid, GitHash.blobID(for: Array("FA\n".utf8)))
        XCTAssertEqual(flat[nestedB]?.oid, GitHash.blobID(for: Array("FB\n".utf8)))
        XCTAssertTrue(try repo.status().isEmpty)

        // Diff + discard operate on the exact raw path, not its lossy twin.
        try writeRaw(dir: root, rel: nameA, content: Array("A2\n".utf8))
        let dirty = try repo.status()
        XCTAssertEqual(dirty.count, 1)
        let dirtyEntry = try XCTUnwrap(dirty.first)
        XCTAssertEqual(dirtyEntry.pathBytes, nameA)
        XCTAssertEqual(dirtyEntry.worktreeStatus, .modified)
        let texts = try repo.fileDiffTexts(for: dirtyEntry)
        XCTAssertFalse(texts.binary)
        XCTAssertEqual(texts.headText, "A\n")
        XCTAssertEqual(texts.worktreeText, "A2\n")
        let diffs = try repo.fileDiffs(for: dirtyEntry)
        XCTAssertFalse(diffs.unstaged.isEmpty)
        XCTAssertTrue(diffs.staged.isEmpty)
        try repo.discardFile(pathBytes: nameA, confirmed: true)
        XCTAssertEqual(try readRaw(dir: root, rel: nameA), Array("A\n".utf8))
        XCTAssertEqual(try readRaw(dir: root, rel: nameB), Array("B\n".utf8))

        // Stage/unstage on the other colliding raw path.
        try writeRaw(dir: root, rel: nameB, content: Array("B2\n".utf8))
        try repo.stageFile(pathBytes: nameB)
        let stagedB = try repo.status()
        XCTAssertEqual(stagedB.first(where: { $0.pathBytes == nameB })?.indexStatus, .modified)
        try repo.unstageFile(pathBytes: nameB)
        let unstagedB = try repo.status()
        XCTAssertEqual(
            unstagedB.first(where: { $0.pathBytes == nameB })?.indexStatus, .unmodified)
        XCTAssertEqual(
            unstagedB.first(where: { $0.pathBytes == nameB })?.worktreeStatus, .modified)
        try repo.discardFile(pathBytes: nameB, confirmed: true)
        XCTAssertEqual(try readRaw(dir: root, rel: nameB), Array("B\n".utf8))

        // Branch checkout rewrites raw paths and nested raw directories.
        _ = try repo.createBranch("other")
        try writeRaw(dir: root, rel: nameA, content: Array("A3\n".utf8))
        try repo.stageFile(pathBytes: nameA)
        _ = try repo.commit(CommitOptions(message: "main advances"))
        try repo.checkoutBranch("other")
        XCTAssertEqual(try readRaw(dir: root, rel: nameA), Array("A\n".utf8))
        XCTAssertEqual(try readRaw(dir: root, rel: nestedA), Array("FA\n".utf8))
        XCTAssertEqual(try readRaw(dir: root, rel: nestedB), Array("FB\n".utf8))
        try repo.checkoutBranch("main")
        XCTAssertEqual(try readRaw(dir: root, rel: nameA), Array("A3\n".utf8))
    }

    /// Lossless byte-path coverage without worktree filenames (APFS
    /// rejects non-UTF-8 names with EILSEQ): index entries, blobs, status
    /// attribution, commit trees and diff reads all key by raw bytes.
    private func exerciseSyntheticBytePaths(
        repo: Repository,
        names: [[UInt8]],
        contents: [[UInt8]: [UInt8]]
    ) throws {
        var index = GitIndex()
        for name in names {
            let oid = try repo.writeBlob(contents[name]!)
            var entry = GitIndexEntry(oidHex: oid, pathBytes: name, mode: 0o100644)
            entry.zeroStat()
            index.entries.append(entry)
        }
        index.sortEntries()
        try repo.writeIndexState(index)

        // Two distinct invalid-UTF-8 names share one lossy String, yet
        // status keeps both byte-exact entries.
        let listed = try repo.statusWithOptions(StatusOptions(untracked: .files))
        XCTAssertEqual(Set(listed.map(\.pathBytes)), Set(names))
        XCTAssertEqual(listed.count, names.count)
        for entry in listed {
            XCTAssertEqual(entry.indexStatus, .added)
            XCTAssertEqual(entry.worktreeStatus, .deleted)
            XCTAssertEqual(entry.indexMode, 0o100644)
            XCTAssertFalse(entry.isGitlink)
        }

        let parsed = try GitIndex.parse(index.serialized())
        XCTAssertEqual(Set(parsed.entries.map(\.pathBytes)), Set(names))
        let flatIndex = Dictionary(
            uniqueKeysWithValues: parsed.entries.map { ($0.pathBytes, $0.oidHex) })
        for name in names {
            XCTAssertEqual(flatIndex[name], GitHash.blobID(for: contents[name]!))
        }

        let commit = try repo.commit(CommitOptions(message: "synthetic raw paths"))
        let treeOid = try repo.commitInfo(commit).treeOid
        let flatTree = try repo.treeEntryMapBytes(treeOid)
        XCTAssertEqual(Set(flatTree.keys), Set(names))
        for name in names {
            XCTAssertEqual(flatTree[name]?.mode, 0o100644)
            XCTAssertEqual(flatTree[name]?.oid, GitHash.blobID(for: contents[name]!))
        }

        // Head/index/blob diff lookup uses raw bytes; the missing worktree
        // side shows as an unstaged deletion, never a lossy collision.
        let headEntries = try repo.status()
        let nameA = names[0]
        let entryA = try XCTUnwrap(headEntries.first(where: { $0.pathBytes == nameA }))
        XCTAssertEqual(entryA.indexStatus, .unmodified)
        XCTAssertEqual(entryA.worktreeStatus, .deleted)
        let texts = try repo.fileDiffTexts(for: entryA)
        XCTAssertFalse(texts.binary)
        XCTAssertEqual(texts.headText, String(decoding: contents[nameA]!, as: UTF8.self))
        XCTAssertEqual(texts.indexText, String(decoding: contents[nameA]!, as: UTF8.self))
        XCTAssertEqual(texts.worktreeText, "")

        // Unstage restores from the raw HEAD entry and keeps raw bytes.
        try repo.unstageFile(pathBytes: nameA)
        let afterUnstage = try repo.status()
        XCTAssertEqual(
            afterUnstage.first(where: { $0.pathBytes == nameA })?.indexStatus, .unmodified)
    }

    // MARK: - Gitlinks (mode 160000)

    func testGitlinkReportedDistinctlyNotBlobNotRecursedCommitKeepsMode() throws {
        let root = try makeAsciiDir("gitlink")
        try initGitDir(root)
        let repo = try Repository.open(root)
        let subName = Array("sub".utf8)
        let subPath = root + "/sub"
        let nestedFile = root + "/sub/nested.txt"
        try FileManager.default.createDirectory(
            atPath: subPath + "/.git", withIntermediateDirectories: true)
        try Data("SECRET\n".utf8).write(to: URL(fileURLWithPath: nestedFile))

        // Initial commit: only a.txt tracked; sub is an untracked nested repo.
        try writeRaw(dir: root, rel: Array("a.txt".utf8), content: Array("root\n".utf8))
        try repo.stageFile("a.txt")
        let initial = try repo.commit(CommitOptions(message: "initial"))
        let initialStatus = try repo.statusWithOptions(StatusOptions(untracked: .files))
        let untrackedSub = try XCTUnwrap(
            initialStatus.first(where: { $0.pathBytes == subName }))
        XCTAssertEqual(untrackedSub.worktreeStatus, .untracked)
        XCTAssertFalse(untrackedSub.isGitlink)

        // Put a gitlink entry (mode 160000) in the index, like `git add sub`.
        let targetOid = initial
        var index = try repo.loadIndexState()
        var gitlink = GitIndexEntry(oidHex: targetOid, pathBytes: subName, mode: 0o160000)
        gitlink.zeroStat()
        index.upsert(gitlink)
        try repo.writeIndexState(index)

        let status = try repo.statusWithOptions(StatusOptions(untracked: .files))
        let subEntry = try XCTUnwrap(status.first(where: { $0.pathBytes == subName }))
        XCTAssertEqual(subEntry.indexStatus, .added)
        XCTAssertEqual(subEntry.indexMode, 0o160000)
        XCTAssertEqual(subEntry.worktreeMode, 0o160000)
        XCTAssertTrue(subEntry.isGitlink)
        XCTAssertEqual(subEntry.worktreeStatus, .unmodified)
        XCTAssertFalse(status.contains { $0.pathBytes == Array("sub/nested.txt".utf8) })
        XCTAssertFalse(status.contains { $0.pathBytes == Array("sub/.git".utf8) })
        // Nested submodule content was not stored as a blob.
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET\n".utf8))))

        // Commit keeps mode 160000 and the gitlink object id; no blob for
        // the submodule directory is created.
        let commit = try repo.commit(CommitOptions(message: "add gitlink"))
        let tree = try repo.commitInfo(commit).treeOid
        let entries = try repo.objectStore.readTree(tree)
        let treeLink = try XCTUnwrap(entries.first(where: { $0.nameBytes == subName }))
        XCTAssertEqual(treeLink.mode, 0o160000)
        XCTAssertEqual(treeLink.oidHex, targetOid)
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET\n".utf8))))
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET2\n".utf8))))
        XCTAssertTrue(try repo.status().isEmpty)

        // Staging the submodule path keeps mode 160000 and never recurses
        // or writes nested content as a blob.
        try Data("SECRET2\n".utf8).write(to: URL(fileURLWithPath: nestedFile))
        try repo.stageFile(pathBytes: subName)
        let afterStage = try repo.loadIndexState()
        let stagedLink = try XCTUnwrap(afterStage.entry(forPathBytes: subName))
        XCTAssertEqual(stagedLink.mode, 0o160000)
        XCTAssertEqual(stagedLink.oidHex, targetOid)
        XCTAssertFalse(repo.objectStore.hasObject(GitHash.blobID(for: Array("SECRET2\n".utf8))))
        XCTAssertTrue(try repo.status().isEmpty)

        // Missing gitlink worktree directory reports deleted with mode 160000.
        try FileManager.default.removeItem(atPath: subPath)
        let missingStatus = try repo.status()
        let missing = try XCTUnwrap(missingStatus.first(where: { $0.pathBytes == subName }))
        XCTAssertEqual(missing.indexMode, 0o160000)
        XCTAssertEqual(missing.worktreeStatus, .deleted)
        XCTAssertNil(missing.worktreeMode)
        XCTAssertTrue(missing.isGitlink)

        // Branch checkout never treats a gitlink directory as a plain file
        // (tree_entries skips mode 160000): switching to a branch from before
        // the gitlink leaves the submodule directory untouched.
        try FileManager.default.createDirectory(
            atPath: subPath, withIntermediateDirectories: true)
        try Data("SECRET3\n".utf8).write(to: URL(fileURLWithPath: nestedFile))
        _ = try repo.createBranch("plain", at: initial)
        try repo.checkoutBranch("plain")
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedFile))
        XCTAssertEqual(try String(contentsOfFile: nestedFile, encoding: .utf8), "SECRET3\n")
    }
}
