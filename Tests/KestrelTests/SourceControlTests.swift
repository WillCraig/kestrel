import XCTest

@testable import Kestrel

/// Unit tests for the source-control panel (issue #12 engine,
/// moved onto the core git C ABI in issue #105):
/// `LineDiffer` display semantics for the unsaved-changes prompt,
/// and end-to-end `CoreGitRepository` flows against real-git
/// fixture repos (created with the `git` CLI and committed under
/// `Fixtures/`, loose-object and `git gc`-packed variants — the
/// `.git` dirs are stored as `dotgit` so this repo can track them).
/// The former Swift engine's `.gitignore`/index/hunk-apply suites
/// were deleted with the engine; those semantics now live in-core.
///
/// UI tests for the panel are deferred per tonight's "unit tests
/// only" constraint and tracked as follow-up in the PR.
final class SourceControlTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("KestrelSourceControlTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Fixture helpers

    private func fixtureSourceURL(_ name: String) throws -> URL {
        let bundle = Bundle(for: Self.self)
        if let url = bundle.url(forResource: name, withExtension: nil, subdirectory: "Fixtures") {
            return url
        }
        let enumerator = FileManager.default.enumerator(
            at: bundle.bundleURL, includingPropertiesForKeys: [.isDirectoryKey])!
        while let url = enumerator.nextObject() as? URL {
            if url.lastPathComponent == name,
               (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                return url
            }
            // Don't descend into the app bundle's Frameworks.
            if url.lastPathComponent == "Frameworks" {
                enumerator.skipDescendants()
            }
        }
        throw XCTSkip("fixture \(name) not found in test bundle")
    }

    /// Copies a fixture repo into the test temp dir, renaming the
    /// top-level `dotgit` directory back to `.git`.
    private func copyFixture(_ name: String) throws -> URL {
        let source = try fixtureSourceURL(name).standardizedFileURL
        let destination = tempRoot.appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let enumerator = FileManager.default.enumerator(
            at: source, includingPropertiesForKeys: [.isDirectoryKey])!
        while let url = enumerator.nextObject() as? URL {
            let relative = String(url.path.dropFirst(source.path.count + 1))
            guard !relative.isEmpty else { continue }
            var components = relative.split(separator: "/").map(String.init)
            if components.first == "dotgit" {
                components[0] = ".git"
            }
            let target = destination.appendingPathComponent(components.joined(separator: "/"))
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: target)
            }
        }
        // Git does not track empty directories, so the fixture's empty
        // `.git/refs/heads` was lost when it was committed; gix (and
        // git itself) rejects a repository without a `refs` directory.
        try FileManager.default.createDirectory(
            at: destination.appendingPathComponent(".git/refs/heads"),
            withIntermediateDirectories: true)
        return destination
    }

    // MARK: - LineDiffer (retained for the unsaved-changes prompt)

    func testSplitLinesMirrorsCoreSemantics() {
        XCTAssertEqual(LineDiffer.splitLines(""), [])
        XCTAssertEqual(LineDiffer.splitLines("a\nb\n"), ["a\n", "b\n"])
        XCTAssertEqual(LineDiffer.splitLines("a\nb"), ["a\n", "b"])
        XCTAssertEqual(LineDiffer.splitLines("\n"), ["\n"])
        XCTAssertEqual(LineDiffer.splitLines("a\r\nb\r\n"), ["a\r\n", "b\r\n"])
    }

    func testDiffIdenticalTextsIsEmpty() {
        XCTAssertEqual(LineDiffer.diffLines(old: "a\nb\n", new: "a\nb\n"), [])
        XCTAssertEqual(LineDiffer.diffLines(old: "", new: ""), [])
    }

    func testDiffSingleLineChange() {
        let hunks = LineDiffer.diffLines(old: "a\nb\nc\n", new: "a\nB\nc\n")
        XCTAssertEqual(hunks, [GitHunk(oldRange: 1..<2, newRange: 1..<2)])
    }

    func testDiffInsertAndDelete() {
        XCTAssertEqual(
            LineDiffer.diffLines(old: "a\nc\n", new: "a\nb\nc\n"),
            [GitHunk(oldRange: 1..<1, newRange: 1..<2)])
        XCTAssertEqual(
            LineDiffer.diffLines(old: "a\nb\nc\n", new: "a\nc\n"),
            [GitHunk(oldRange: 1..<2, newRange: 1..<1)])
        XCTAssertEqual(
            LineDiffer.diffLines(old: "", new: "x\n"),
            [GitHunk(oldRange: 0..<0, newRange: 0..<1)])
        XCTAssertEqual(
            LineDiffer.diffLines(old: "x\n", new: ""),
            [GitHunk(oldRange: 0..<1, newRange: 0..<0)])
    }

    func testDiffSeparatesDistantHunks() {
        let old = "a\nB\nc\nd\ne\nf\ng\n"
        let new = "a\nb\nc\nd\ne\nf\nG\n"
        XCTAssertEqual(
            LineDiffer.diffLines(old: old, new: new),
            [GitHunk(oldRange: 1..<2, newRange: 1..<2), GitHunk(oldRange: 6..<7, newRange: 6..<7)])
    }

    func testDisplayHunksExpandContextAndFormatHeader() {
        let display = LineDiffer.displayHunks(
            old: "1\n2\n3\n4\n5\n6\n7\n8\n", new: "1\n2\n3\nFOUR\n5\n6\n7\n8\n")
        XCTAssertEqual(display.count, 1)
        XCTAssertEqual(display[0].header, "@@ -4,1 +4,1 @@")
        XCTAssertEqual(display[0].core, GitHunk(oldRange: 3..<4, newRange: 3..<4))
        // 3 context lines each side.
        XCTAssertEqual(display[0].lines.filter { $0.kind == .context }.count, 6)
        XCTAssertEqual(display[0].lines.filter { $0.kind == .added }.map(\.text), ["FOUR\n"])
        XCTAssertEqual(display[0].lines.filter { $0.kind == .removed }.map(\.text), ["4\n"])
    }

    func testDisplayHunksEmptyOldTextStartsAtZero() {
        let display = LineDiffer.displayHunks(old: "", new: "x\n")
        XCTAssertEqual(display.first?.header, "@@ -0,0 +1,1 @@")
    }

    // MARK: - Repository flows (loose + packed fixtures, via core)

    func testRepositoryFlowLooseFixture() throws {
        try runRepositoryFlow(fixture: "LooseRepo")
    }

    func testRepositoryFlowPackedFixture() throws {
        try runRepositoryFlow(fixture: "PackedRepo")
    }

    private func runRepositoryFlow(fixture: String) throws {
        let root = try copyFixture(fixture)
        let repo = try CoreGitRepository.discover(from: root)

        // Status: staged added, unstaged modified, untracked ×2, ignores hidden.
        let report = try repo.status()
        let byPath = Dictionary(uniqueKeysWithValues: report.entries.map { ($0.path, $0) })
        XCTAssertEqual(byPath["a.txt"]?.worktreeStatus, .modified)
        XCTAssertEqual(byPath["a.txt"]?.indexStatus, .unmodified)
        XCTAssertEqual(byPath["staged.txt"]?.indexStatus, .added)
        XCTAssertEqual(byPath["untracked.txt"]?.worktreeStatus, .untracked)
        XCTAssertEqual(byPath[".gitignore"]?.worktreeStatus, .untracked)
        XCTAssertNil(byPath["x.log"], "ignored files stay hidden")
        XCTAssertNil(byPath["build/out.txt"], "ignored directories stay hidden")
        XCTAssertNil(byPath["code.py"], "clean files are not listed")

        // Branches.
        let branches = try repo.branches()
        XCTAssertEqual(branches.first(where: \.isCurrent)?.name, "main")
        XCTAssertTrue(branches.contains(where: { $0.name == "feature/day-1" }))

        // Discovery from a subdirectory finds the same root.
        let subdir = root.appendingPathComponent("build", isDirectory: true)
        let fromSubdir = try CoreGitRepository.discover(from: subdir)
        XCTAssertEqual(fromSubdir.worktreeRoot.path, repo.worktreeRoot.path)

        // Diff for a.txt: one added line at the end.
        let aDiffs = try repo.diffs(for: XCTUnwrap(byPath["a.txt"]))
        XCTAssertFalse(aDiffs.binary)
        XCTAssertEqual(aDiffs.unstaged.map(\.header), ["@@ -4,0 +5,1 @@"])

        // Stage a.txt and commit (with staged.txt).
        let headBefore = repo.headOID()
        try repo.stageFile(path: "a.txt")
        let commitOID = try repo.commit(message: "Stage via Kestrel")
        XCTAssertEqual(commitOID.count, 40)
        XCTAssertEqual(repo.headOID(), commitOID)
        XCTAssertNotEqual(repo.headOID(), headBefore)
        let afterCommit = try repo.status()
        XCTAssertEqual(Set(afterCommit.entries.map(\.path)), ["untracked.txt", ".gitignore"])

        // File-level staging on code.py (core has no hunk staging).
        let codeURL = root.appendingPathComponent("code.py")
        var code = try String(contentsOf: codeURL, encoding: .utf8)
        code = code.replacingOccurrences(of: "two\n", with: "TWO\n")
            .replacingOccurrences(of: "seven\n", with: "SEVEN\n")
        try code.write(to: codeURL, atomically: true, encoding: .utf8)

        var statusNow = try repo.status()
        let codeEntry = try XCTUnwrap(statusNow.entries.first(where: { $0.path == "code.py" }))
        let codeDiffs = try repo.diffs(for: codeEntry)
        let addedTexts = codeDiffs.unstaged.flatMap { $0.lines }.filter { $0.kind == .added }.map(\.text)
        XCTAssertTrue(addedTexts.contains("TWO"), "core unstaged diff shows first change: \(addedTexts)")
        XCTAssertTrue(addedTexts.contains("SEVEN"), "core unstaged diff shows second change: \(addedTexts)")

        try repo.stageFile(path: "code.py")
        statusNow = try repo.status()
        let stagedEntry = try XCTUnwrap(statusNow.entries.first(where: { $0.path == "code.py" }))
        XCTAssertEqual(stagedEntry.indexStatus, .modified)
        XCTAssertEqual(stagedEntry.worktreeStatus, .unmodified)
        let stagedView = try repo.diffs(for: stagedEntry)
        XCTAssertFalse(stagedView.staged.isEmpty)
        XCTAssertTrue(stagedView.unstaged.isEmpty)

        try repo.unstageFile(path: "code.py")
        statusNow = try repo.status()
        let afterUnstage = try XCTUnwrap(statusNow.entries.first(where: { $0.path == "code.py" }))
        XCTAssertEqual(afterUnstage.indexStatus, .unmodified)
        XCTAssertEqual(afterUnstage.worktreeStatus, .modified)

        // Checkout refuses when an affected path is dirty…
        try repo.checkoutBranch(name: "feature/day-1")
        XCTAssertEqual(repo.headBranchName, "feature/day-1")
        let aContent = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertTrue(aContent.contains("feature line"))
        try (aContent + "dirty\n").write(
            to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try repo.checkoutBranch(name: "main")) { error in
            guard case GitError.io(let detail) = error else {
                return XCTFail("expected GitError.io, got \(error)")
            }
            XCTAssertTrue(detail.contains("uncommitted changes"), "conflict message explains refusal: \(detail)")
        }
        // …and succeeds once the dirty file is restored.
        try aContent.write(
            to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try repo.checkoutBranch(name: "main")
        XCTAssertEqual(repo.headBranchName, "main")

        // Branch create/delete; the engine validates names and reports
        // unknown branches.
        try repo.createBranch(name: "tmp/branch")
        try repo.deleteBranch(name: "tmp/branch", force: true)
        XCTAssertThrowsError(try repo.deleteBranch(name: "no-such-branch", force: false))
        XCTAssertThrowsError(try repo.createBranch(name: "bad..name"))
        XCTAssertThrowsError(try repo.createBranch(name: "has space"))
    }

    func testDiscoverThrowsForNonRepository() throws {
        let plain = tempRoot.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        XCTAssertThrowsError(try CoreGitRepository.discover(from: plain)) { error in
            guard case GitError.notARepository = error else {
                return XCTFail("expected notARepository, got \(error)")
            }
        }
    }

    // MARK: - Model (async, MainActor)

    @MainActor
    func testModelLoadsFixtureAndCommits() async throws {
        let root = try copyFixture("LooseRepo")
        let model = SourceControlModel()
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        XCTAssertEqual(model.currentBranch?.name, "main")
        // a.txt (unstaged) + staged.txt (staged) + 2 untracked.
        XCTAssertEqual(model.changeCount, 4)
        XCTAssertEqual(model.stagedCount, 1)

        await model.stage(path: "a.txt")
        XCTAssertEqual(model.stagedCount, 2)

        model.commitMessage = "Model commit"
        XCTAssertTrue(model.canCommit)
        await model.commit()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.stagedCount, 0)
        XCTAssertEqual(model.commitMessage, "")
    }

    @MainActor
    func testModelReportsMissingRepositoryAndRemoteFailure() async throws {
        let plain = tempRoot.appendingPathComponent("plain2", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let model = SourceControlModel()
        await model.load(root: plain)
        XCTAssertEqual(model.loadState, .notARepository(path: "plain2"))

        let root = try copyFixture("PackedRepo")
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        // The core transport is available (issue #105); with no
        // `origin` remote configured each action surfaces the engine's
        // error instead of faking progress.
        XCTAssertTrue(model.remoteTransport.isAvailable)
        await model.fetch()
        XCTAssertNotNil(model.errorMessage)
        model.clearError()
        await model.pull()
        XCTAssertNotNil(model.errorMessage)
        model.clearError()
        await model.push()
        XCTAssertNotNil(model.errorMessage)
    }
}
