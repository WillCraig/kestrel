import XCTest
import Foundation
@testable import KestrelGit

final class FixtureTests: XCTestCase {
    private func fixtureSourceURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
    }

    /// Copies a fixture repo into a temp dir, renaming top-level `dotgit`
    /// back to `.git`.
    private func copyFixture(_ name: String) throws -> String {
        let source = fixtureSourceURL(name).standardizedFileURL
        let parent = makeTempDir("fixture-\(name)")
        let destination = URL(fileURLWithPath: parent).appendingPathComponent("repo")
        try FileManager.default.copyItem(at: source, to: destination)
        let dotgit = destination.appendingPathComponent("dotgit")
        if FileManager.default.fileExists(atPath: dotgit.path) {
            try FileManager.default.moveItem(
                at: dotgit, to: destination.appendingPathComponent(".git"))
        }
        return destination.path
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIndexParsesRealFixtureIndex
    func testIndexParsesRealFixtureIndex() throws {
        let root = try copyFixture("LooseRepo")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let data = try Data(contentsOf: URL(fileURLWithPath: root + "/.git/index"))
        let parsed = try GitIndex.parse(data)
        XCTAssertEqual(parsed.entries.map(\.path), ["a.txt", "code.py", "staged.txt"])
        XCTAssertEqual(parsed.entries[0].oidHex, "3cc64f73e4bca8c91b8ffe83960ffae3e6a61569")
        XCTAssertEqual(parsed.entries[2].oidHex, "d5a09df94c94924d13f8b5cd72a193b3eddb08cb")
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIndexRoundTripPreservesEntriesAndStages
    func testIndexRoundTripPreservesEntriesAndStages() throws {
        var a = GitIndexEntry(oidHex: String(repeating: "a", count: 40), path: "b.txt")
        a.mode = 0o100755
        a.size = 42
        a.mtimeSec = 123
        let c1 = GitIndexEntry(oidHex: String(repeating: "1", count: 40), path: "conf.txt", stage: 1)
        let c2 = GitIndexEntry(oidHex: String(repeating: "2", count: 40), path: "conf.txt", stage: 2)
        let index = GitIndex(entries: [c2, a, c1])
        let parsed = try GitIndex.parse(index.serialized())
        XCTAssertEqual(parsed.entries.map(\.path), ["b.txt", "conf.txt", "conf.txt"])
        XCTAssertEqual(parsed.entries[0].mode, 0o100755)
        XCTAssertEqual(parsed.entries[0].size, 42)
        XCTAssertEqual(parsed.entries[0].mtimeSec, 123)
        XCTAssertEqual(parsed.entries[1].stage, 1)
        XCTAssertEqual(parsed.entries[2].stage, 2)
        XCTAssertEqual(parsed.entries[1].oidHex, String(repeating: "1", count: 40))
        // v4 round-trip with prefix compression.
        let v4 = try GitIndex.parse(index.serialized(version: 4))
        XCTAssertEqual(v4.entries.map(\.path), parsed.entries.map(\.path))
        XCTAssertEqual(v4.entries[0].oidHex, parsed.entries[0].oidHex)
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIndexChecksumTamperIsRejected
    func testIndexChecksumTamperIsRejected() throws {
        let index = GitIndex(entries: [
            GitIndexEntry(oidHex: String(repeating: "a", count: 40), path: "x.txt")
        ])
        var bytes = [UInt8](index.serialized())
        bytes[20] ^= 0xFF
        XCTAssertThrowsError(try GitIndex.parse(Data(bytes)))
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testRepositoryFlowLooseFixture
    func testRepositoryFlowLooseFixture() throws {
        try runRepositoryFlow(fixture: "LooseRepo")
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testRepositoryFlowPackedFixture
    func testRepositoryFlowPackedFixture() throws {
        try runRepositoryFlow(fixture: "PackedRepo")
    }

    private func runRepositoryFlow(fixture: String) throws {
        let rootPath = try copyFixture(fixture)
        defer { try? FileManager.default.removeItem(atPath: rootPath) }
        let root = URL(fileURLWithPath: rootPath)
        let repo = try Repository.discover(rootPath)
        XCTAssertEqual(repo.workDir, root.standardizedFileURL.path)

        let entries = try repo.status()
        XCTAssertEqual(findEntry(entries, "a.txt")?.worktreeStatus, .modified)
        XCTAssertEqual(findEntry(entries, "a.txt")?.indexStatus, .unmodified)
        XCTAssertEqual(findEntry(entries, "staged.txt")?.indexStatus, .added)
        XCTAssertEqual(findEntry(entries, "untracked.txt")?.worktreeStatus, .untracked)
        XCTAssertEqual(findEntry(entries, ".gitignore")?.worktreeStatus, .untracked)
        XCTAssertNil(findEntry(entries, "x.log"), "ignored files stay hidden")
        XCTAssertNil(findEntry(entries, "build/out.txt"), "ignored dirs stay hidden")
        XCTAssertNil(findEntry(entries, "code.py"), "clean files are not listed")

        let branches = try repo.branches()
        XCTAssertEqual(branches.first(where: \.isCurrent)?.name, "main")
        XCTAssertTrue(branches.contains { $0.name == "feature/day-1" })

        let subdir = root.appendingPathComponent("build", isDirectory: true).path
        let fromSubdir = try Repository.discover(subdir)
        XCTAssertEqual(fromSubdir.workDir, repo.workDir)

        // Diff a.txt against HEAD via pure diff engine.
        let headMap = try repo.treeEntryMap(try repo.commitInfo(try XCTUnwrap(repo.headOid)).treeOid)
        let headA = String(data: try repo.readBlobData(try XCTUnwrap(headMap["a.txt"]?.oid)), encoding: .utf8) ?? ""
        let workA = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertFalse(diffTexts(headA, workA).isEmpty)

        // Stage a.txt and commit with staged.txt.
        try repo.stageFile("a.txt")
        let commitHex = try repo.commit(CommitOptions(message: "Stage via Kestrel"))
        XCTAssertEqual(commitHex.count, 40)
        XCTAssertTrue(try repo.commitInfo(commitHex).message.contains("Stage via Kestrel"))
        let afterCommit = try repo.status()
        XCTAssertEqual(Set(afterCommit.map(\.path)), Set(["untracked.txt", ".gitignore"]))

        // Hunk-level staging on code.py.
        let codeURL = root.appendingPathComponent("code.py")
        var code = try String(contentsOf: codeURL, encoding: .utf8)
        code = code.replacingOccurrences(of: "two\n", with: "TWO\n")
            .replacingOccurrences(of: "seven\n", with: "SEVEN\n")
        try code.write(to: codeURL, atomically: true, encoding: .utf8)

        var statusNow = try repo.status()
        XCTAssertNotNil(findEntry(statusNow, "code.py"))
        let codeHead = try XCTUnwrap(repo.treeEntryMap(try repo.commitInfo(try XCTUnwrap(repo.headOid)).treeOid)["code.py"]?.oid)
        let codeHeadText = String(data: try repo.readBlobData(codeHead), encoding: .utf8) ?? ""
        let codeHunks = diffTexts(codeHeadText, code)
        XCTAssertEqual(codeHunks.count, 2)
        try repo.stageHunks("code.py", [codeHunks[0]])

        statusNow = try repo.status()
        let partial = try XCTUnwrap(findEntry(statusNow, "code.py"))
        XCTAssertEqual(partial.indexStatus, .modified)
        XCTAssertEqual(partial.worktreeStatus, .modified)
        let stagedHunks = diffTexts(codeHeadText, try repo.loadBaseText("code.py", .index) ?? "")
        XCTAssertEqual(stagedHunks.count, 1)
        try repo.unstageHunks("code.py", stagedHunks)

        statusNow = try repo.status()
        let afterUnstage = try XCTUnwrap(findEntry(statusNow, "code.py"))
        XCTAssertEqual(afterUnstage.indexStatus, .unmodified)
        XCTAssertEqual(afterUnstage.worktreeStatus, .modified)
        let freshHunks = diffTexts(try repo.loadBaseText("code.py", .index) ?? "", code)
        XCTAssertEqual(freshHunks.count, 2)
        try repo.discardHunks("code.py", [freshHunks[1]], confirmed: true)
        let finalCode = try String(contentsOf: codeURL, encoding: .utf8)
        XCTAssertTrue(finalCode.contains("TWO\n"))
        XCTAssertTrue(finalCode.contains("seven\n"))
        XCTAssertFalse(finalCode.contains("SEVEN"))

        // Amend rewords HEAD after staging code.py.
        try repo.stageFile("code.py")
        let amended = try repo.amend(CommitOptions(message: "Reworded subject"))
        XCTAssertTrue(try repo.commitInfo(amended).message.contains("Reworded subject"))

        // Checkout feature/day-1; dirty a.txt conflict; discard; switch back.
        try repo.checkoutBranch("feature/day-1")
        XCTAssertEqual(repo.branchName, "feature/day-1")
        let aURL = root.appendingPathComponent("a.txt")
        let aContent = try String(contentsOf: aURL, encoding: .utf8)
        XCTAssertTrue(aContent.contains("feature line"))
        try (aContent + "dirty\n").write(to: aURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try repo.checkoutBranch("main")) { e in
            guard case GitError.checkoutConflict(let paths) = e else {
                return XCTFail("expected checkoutConflict, got \(e)")
            }
            XCTAssertEqual(paths, ["a.txt"])
        }
        try repo.discardFile("a.txt", confirmed: true)
        try repo.checkoutBranch("main")
        XCTAssertEqual(repo.branchName, "main")

        _ = try repo.createBranch("tmp/branch")
        try repo.deleteBranch("tmp/branch", force: false)
        XCTAssertThrowsError(try repo.createBranch("bad..name"))
        XCTAssertThrowsError(try repo.createBranch("has space"))
        XCTAssertTrue(Repository.isValidBranchName("feature/day-1"))
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testBranchNameValidation
    func testBranchNameValidation() {
        XCTAssertTrue(Repository.isValidBranchName("main"))
        XCTAssertTrue(Repository.isValidBranchName("feature/day-1"))
        XCTAssertTrue(Repository.isValidBranchName("release-1.2.3"))
        XCTAssertFalse(Repository.isValidBranchName(""))
        XCTAssertFalse(Repository.isValidBranchName("a..b"))
        XCTAssertFalse(Repository.isValidBranchName("a b"))
        XCTAssertFalse(Repository.isValidBranchName("a~b"))
        XCTAssertFalse(Repository.isValidBranchName("/a"))
        XCTAssertFalse(Repository.isValidBranchName("a/"))
        XCTAssertFalse(Repository.isValidBranchName("a.lock"))
        XCTAssertFalse(Repository.isValidBranchName(".hidden"))
        XCTAssertFalse(Repository.isValidBranchName("a//b"))
    }
}
