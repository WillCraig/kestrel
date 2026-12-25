import XCTest
import KestrelGit

@testable import Kestrel

/// Unit tests for issue #12 (source-control panel engine), migrated in
/// the S9 cutover onto the pure-Swift KestrelGit engine: `LineDiffer`
/// hunk semantics mirroring kestrel-core's diff/stage text transforms,
/// `.gitignore` matching, index parse/serialize, and end-to-end
/// repository flows against real-git fixture repos (created with the
/// `git` CLI and committed under `Fixtures/`, loose-object and
/// `git gc`-packed variants — the `.git` dirs are stored as `dotgit`
/// so this repo can track them).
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
        return destination
    }

    private func displayDiffs(
        _ repository: Repository,
        _ entry: FileStatusEntry
    ) throws -> (staged: [DiffHunk], unstaged: [DiffHunk], binary: Bool) {
        let texts = try repository.fileDiffTexts(for: entry)
        if texts.binary {
            return ([], [], true)
        }
        if texts.isGitlink {
            return ([], [], false)
        }
        let head = texts.headText ?? ""
        let index = texts.indexText ?? ""
        let worktree = texts.worktreeText ?? ""
        return (
            staged: LineDiffer.displayHunks(old: head, new: index),
            unstaged: LineDiffer.displayHunks(old: index, new: worktree),
            binary: false
        )
    }

    // MARK: - LineDiffer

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

    func testApplyHunksRoundTrips() throws {
        let cases: [(String, String)] = [
            ("", ""),
            ("", "new\n"),
            ("old\n", ""),
            ("a\nb", "a\nB"), // no trailing newline
            ("one\ntwo\nthree\n", "one\nTWO\nthree\nfour\n"),
            ("x\nx\nx\n", "x\ny\nx\nx\n"),
        ]
        for (old, new) in cases {
            let hunks = LineDiffer.diffLines(old: old, new: new)
            XCTAssertEqual(try LineDiffer.applyHunksTo(oldText: old, newText: new, hunks: hunks), new)
        }
    }

    func testStageOneOfTwoHunks() throws {
        let index = "a\nB\nc\nd\ne\nf\ng\n"
        let worktree = "a\nb\nc\nd\ne\nf\nG\n"
        let hunks = LineDiffer.diffLines(old: index, new: worktree)
        XCTAssertEqual(hunks.count, 2)
        XCTAssertEqual(
            try LineDiffer.stageHunkText(indexText: index, worktreeText: worktree, hunks: [hunks[0]]),
            "a\nb\nc\nd\ne\nf\ng\n")
    }

    func testUnstageAndDiscardInvert() throws {
        let head = "a\nB\nc\nd\ne\nf\ng\n"
        let index = "a\nb\nc\nd\ne\nf\ng\n"
        let worktree = "a\nb\nc\nd\ne\nf\nG\n"
        let stagedHunks = LineDiffer.diffLines(old: head, new: index)
        XCTAssertEqual(
            try LineDiffer.unstageHunkText(headText: head, indexText: index, hunks: stagedHunks),
            head)
        let unstagedHunks = LineDiffer.diffLines(old: index, new: worktree)
        XCTAssertEqual(
            try LineDiffer.discardHunkText(indexText: index, worktreeText: worktree, hunks: unstagedHunks),
            index)
    }

    func testApplyHunksRejectsInvalidHunks() {
        let text = "a\nb\n"
        // Degenerate empty hunk.
        XCTAssertThrowsError(try LineDiffer.applyHunksTo(
            oldText: text, newText: text, hunks: [GitHunk(oldRange: 0..<0, newRange: 0..<0)]))
        // Out of bounds.
        XCTAssertThrowsError(try LineDiffer.applyHunksTo(
            oldText: text, newText: text, hunks: [GitHunk(oldRange: 0..<3, newRange: 0..<1)]))
        // Overlapping.
        XCTAssertThrowsError(try LineDiffer.applyHunksTo(
            oldText: text, newText: "a\nB\n",
            hunks: [GitHunk(oldRange: 0..<1, newRange: 0..<1), GitHunk(oldRange: 0..<1, newRange: 1..<2)]))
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

    func testCleanCommitMessageMatchesCoreExamples() {
        // Expectations copied from kestrel-core's commit.rs tests.
        XCTAssertEqual(cleanCommitMessage("# note\nfix bug\n\n\nbody  \n# end\n"), "fix bug\n\nbody\n")
        XCTAssertEqual(cleanCommitMessage("# only a comment\n"), "")
        XCTAssertEqual(cleanCommitMessage(""), "")
        XCTAssertEqual(cleanCommitMessage("  \n\t\n"), "")
        XCTAssertEqual(cleanCommitMessage("a  \nb\t\n"), "a\nb\n")
        XCTAssertEqual(cleanCommitMessage("# c\nsubject\n"), "subject\n")
        XCTAssertEqual(cleanCommitMessage("\n\nsubject\n\n\n\nbody\n\n"), "subject\n\nbody\n")
        XCTAssertEqual(cleanCommitMessage("  # not comment\n"), "  # not comment\n")
    }

    // MARK: - GitIgnore

    func testIgnoreBasenamePatternMatchesAtAnyDepth() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "*.log\n"))])
        XCTAssertTrue(stack.isIgnored(path: "x.log", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "deep/nested/x.log", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "x.txt", isDirectory: false))
    }

    func testIgnoreDirOnlyAndAnchoredPatterns() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "build/\n/root-only.txt\n"))])
        XCTAssertTrue(stack.isIgnored(path: "build", isDirectory: true))
        XCTAssertTrue(stack.isIgnored(path: "build/out.txt", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "build", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "root-only.txt", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "sub/root-only.txt", isDirectory: false))
    }

    func testIgnoreNegationReincludes() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "*.log\n!important.log\n"))])
        XCTAssertTrue(stack.isIgnored(path: "a.log", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "important.log", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "sub/important.log", isDirectory: false))
    }

    func testIgnoreNestedLayerBaseScopesPatterns() {
        var stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "*.tmp\n"))])
        stack = stack.extended(base: "sub", gitignoreText: "local.txt\n")
        XCTAssertTrue(stack.isIgnored(path: "sub/local.txt", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "local.txt", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "sub/deep/x.tmp", isDirectory: false))
    }

    func testIgnoreDoubleStarSegments() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "docs/**/draft.md\n"))])
        XCTAssertTrue(stack.isIgnored(path: "docs/draft.md", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "docs/a/b/draft.md", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "docs/a/final.md", isDirectory: false))
    }

    // MARK: - GitIndex

    func testIndexRoundTripPreservesEntriesAndStages() throws {
        var a = GitIndexEntry(oidHex: String(repeating: "a", count: 40), path: "b.txt")
        a.mode = 0o100755
        a.size = 42
        a.mtimeSec = 123
        let conflict1 = GitIndexEntry(oidHex: String(repeating: "1", count: 40), path: "conf.txt", stage: 1)
        let conflict2 = GitIndexEntry(oidHex: String(repeating: "2", count: 40), path: "conf.txt", stage: 2)
        let index = GitIndex(entries: [conflict2, a, conflict1])
        let parsed = try GitIndex.parse(index.serialized())
        XCTAssertEqual(parsed.entries.map(\.path), ["b.txt", "conf.txt", "conf.txt"])
        XCTAssertEqual(parsed.entries[0].mode, 0o100755)
        XCTAssertEqual(parsed.entries[0].size, 42)
        XCTAssertEqual(parsed.entries[0].mtimeSec, 123)
        XCTAssertEqual(parsed.entries[1].stage, 1)
        XCTAssertEqual(parsed.entries[2].stage, 2)
        XCTAssertEqual(parsed.entries[1].oidHex, String(repeating: "1", count: 40))
    }

    func testIndexChecksumTamperIsRejected() throws {
        var index = GitIndex(entries: [GitIndexEntry(oidHex: String(repeating: "a", count: 40), path: "x.txt")])
        var bytes = Array(index.serialized())
        bytes[20] ^= 0xFF
        XCTAssertThrowsError(try GitIndex.parse(Data(bytes)))
        _ = index
        index = GitIndex()
        XCTAssertEqual(index.entries.count, 0)
    }

    func testIndexParsesRealFixtureIndex() throws {
        let root = try copyFixture("LooseRepo")
        let data = try Data(contentsOf: root.appendingPathComponent(".git/index"))
        let parsed = try GitIndex.parse(data)
        XCTAssertEqual(parsed.entries.map(\.path), ["a.txt", "code.py", "staged.txt"])
        XCTAssertEqual(parsed.entries[0].oidHex, "3cc64f73e4bca8c91b8ffe83960ffae3e6a61569")
        XCTAssertEqual(parsed.entries[2].oidHex, "d5a09df94c94924d13f8b5cd72a193b3eddb08cb")
    }

    // MARK: - Repository flows (loose + packed fixtures)

    func testRepositoryFlowLooseFixture() throws {
        try runRepositoryFlow(fixture: "LooseRepo")
    }

    func testRepositoryFlowPackedFixture() throws {
        try runRepositoryFlow(fixture: "PackedRepo")
    }

    private func runRepositoryFlow(fixture: String) throws {
        let root = try copyFixture(fixture)
        let repo = try Repository.discover(root.path)

        // Status: staged added, unstaged modified, untracked ×2, ignores hidden.
        let entries = try repo.status()
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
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
        let fromSubdir = try Repository.discover(subdir.path)
        XCTAssertEqual(fromSubdir.worktreeRoot.path, repo.worktreeRoot.path)

        // Diff for a.txt: one added line at the end.
        let aDiffs = try displayDiffs(repo, XCTUnwrap(byPath["a.txt"]))
        XCTAssertFalse(aDiffs.binary)
        XCTAssertEqual(aDiffs.unstaged.map(\.header), ["@@ -4,0 +5,1 @@"])

        // Stage a.txt and commit (with staged.txt).
        try repo.stageFile("a.txt")
        let commitHex = try repo.commit(CommitOptions(message: "Stage via Kestrel"))
        XCTAssertEqual(commitHex.count, 40)
        XCTAssertTrue(try repo.commitInfo(commitHex).message.contains("Stage via Kestrel"))
        let afterCommit = try repo.status()
        XCTAssertEqual(Set(afterCommit.map(\.path)), ["untracked.txt", ".gitignore"])

        // Hunk-level staging on code.py.
        let codeURL = root.appendingPathComponent("code.py")
        var code = try String(contentsOf: codeURL, encoding: .utf8)
        code = code.replacingOccurrences(of: "two\n", with: "TWO\n")
            .replacingOccurrences(of: "seven\n", with: "SEVEN\n")
        try code.write(to: codeURL, atomically: true, encoding: .utf8)

        var statusNow = try repo.status()
        let codeEntry = try XCTUnwrap(statusNow.first(where: { $0.path == "code.py" }))
        let codeDiffs = try displayDiffs(repo, codeEntry)
        XCTAssertEqual(codeDiffs.unstaged.count, 2)
        try repo.stageHunk("code.py", codeDiffs.unstaged[0].core)

        statusNow = try repo.status()
        let partial = try XCTUnwrap(statusNow.first(where: { $0.path == "code.py" }))
        XCTAssertEqual(partial.indexStatus, .modified)
        XCTAssertEqual(partial.worktreeStatus, .modified)
        let stagedView = try displayDiffs(repo, partial)
        XCTAssertEqual(stagedView.staged.count, 1)
        XCTAssertEqual(stagedView.unstaged.count, 1)

        // Unstage that hunk, then discard the second hunk.
        try repo.unstageHunks("code.py", stagedView.staged.map(\.core))
        statusNow = try repo.status()
        let afterUnstage = try XCTUnwrap(statusNow.first(where: { $0.path == "code.py" }))
        XCTAssertEqual(afterUnstage.indexStatus, .unmodified)
        XCTAssertEqual(afterUnstage.worktreeStatus, .modified)

        let fresh = try displayDiffs(repo, afterUnstage)
        try repo.discardHunk("code.py", fresh.unstaged[1].core, confirmed: true)
        let finalCode = try String(contentsOf: codeURL, encoding: .utf8)
        XCTAssertTrue(finalCode.contains("TWO\n"))
        XCTAssertTrue(finalCode.contains("seven\n"))
        XCTAssertFalse(finalCode.contains("SEVEN"))

        // Amend rewords HEAD (stage code.py first so the tree changes too).
        try repo.stageFile("code.py")
        let amended = try repo.amend(CommitOptions(message: "Reworded subject"))
        XCTAssertTrue(try repo.commitInfo(amended).message.contains("Reworded subject"))

        // Checkout refuses when an affected path is dirty…
        try repo.checkoutBranch("feature/day-1")
        XCTAssertEqual(repo.branchName, "feature/day-1")
        let aContent = try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8)
        XCTAssertTrue(aContent.contains("feature line"))
        try (aContent + "dirty\n").write(
            to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try repo.checkoutBranch("main")) { error in
            guard case GitError.checkoutConflict(let paths) = error else {
                return XCTFail("expected checkoutConflict, got \(error)")
            }
            XCTAssertEqual(paths, ["a.txt"])
        }
        // …and succeeds once the dirty file is restored.
        try repo.discardFile("a.txt", confirmed: true)
        try repo.checkoutBranch("main")
        XCTAssertEqual(repo.branchName, "main")

        // Branch create/delete and name validation.
        _ = try repo.createBranch("tmp/branch")
        try repo.deleteBranch("tmp/branch", force: false)
        XCTAssertThrowsError(try repo.createBranch("bad..name"))
        XCTAssertThrowsError(try repo.createBranch("has space"))
        XCTAssertTrue(Repository.isValidBranchName("feature/day-1"))
    }

    func testDiscoverThrowsForNonRepository() throws {
        let plain = tempRoot.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Repository.discover(plain.path)) { error in
            guard case GitError.discover = error else {
                return XCTFail("expected discover failure, got \(error)")
            }
        }
    }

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

    // MARK: - Model (async, MainActor)

    @MainActor
    func testModelLoadPopulatesSidebarBadgeCountWithoutPanelRefresh() async throws {
        // Regression (#189): the sidebar badge reads `changeCount`;
        // opening a workspace must load status immediately rather than
        // showing 0 until the Source Control panel is visited.
        let root = try copyFixture("LooseRepo")
        let model = SourceControlModel()
        XCTAssertEqual(model.changeCount, 0)
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        XCTAssertEqual(model.changeCount, 4)
    }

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
    func testModelReportsMissingRepositoryAndNoRemote() async throws {
        let plain = tempRoot.appendingPathComponent("plain2", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let model = SourceControlModel()
        await model.load(root: plain)
        XCTAssertEqual(model.loadState, .notARepository(path: "plain2"))

        let root = try copyFixture("PackedRepo")
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)
        // No remote configured: controls are honestly disabled with a reason.
        XCTAssertNil(model.remoteName)
        XCTAssertFalse(model.canSyncRemote)
        XCTAssertNotNil(model.remoteUnavailableMessage)
        await model.pull()
        XCTAssertTrue(model.errorMessage?.contains("No remote is configured") == true)
    }
}
