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
    // MARK: - Hunk staging/discard and amend (core #853/#854 exports)

    /// Two distant edits in code.py: change line 2 and append lines
    /// 9-14, so core's diff yields two independent display hunks.
    private func writeTwoHunkCodeEdit(_ root: URL) throws -> String {
        let edited = "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nFOURTEEN\n"
        try edited.write(
            to: root.appendingPathComponent("code.py"), atomically: true, encoding: .utf8)
        return edited
    }

    func testHunkStageUnstageDiscardAndStaleRejection() throws {
        let root = try copyFixture("LooseRepo")
        let repo = try CoreGitRepository.discover(from: root)
        let codeURL = root.appendingPathComponent("code.py")
        _ = try writeTwoHunkCodeEdit(root)

        var entry = try XCTUnwrap(try repo.status().entries.first(where: { $0.path == "code.py" }))
        let initial = try repo.diffs(for: entry)
        XCTAssertEqual(initial.unstaged.count, 2, "two distant edits produce two display hunks")
        let first = initial.unstaged[0]
        let second = initial.unstaged[1]

        // Stage only the first hunk: the second stays in the worktree.
        try repo.stageHunk(path: "code.py", hunk: first.core)
        entry = try XCTUnwrap(try repo.status().entries.first(where: { $0.path == "code.py" }))
        XCTAssertEqual(entry.indexStatus, .modified)
        XCTAssertEqual(entry.worktreeStatus, .modified)
        var diffs = try repo.diffs(for: entry)
        XCTAssertEqual(diffs.staged.count, 1)
        XCTAssertEqual(diffs.unstaged.count, 1)
        XCTAssertEqual(diffs.unstaged.first?.core, second.core)

        // The first hunk is no longer in the worktree diff: stale.
        XCTAssertThrowsError(try repo.stageHunk(path: "code.py", hunk: first.core)) { error in
            guard case GitError.io = error else {
                return XCTFail("expected GitError.io, got \(error)")
            }
        }

        // Stage the remaining hunk, then unstage only the first staged one.
        let remaining = try XCTUnwrap(diffs.unstaged.first)
        try repo.stageHunk(path: "code.py", hunk: remaining.core)
        entry = try XCTUnwrap(try repo.status().entries.first(where: { $0.path == "code.py" }))
        diffs = try repo.diffs(for: entry)
        XCTAssertTrue(diffs.unstaged.isEmpty)
        XCTAssertEqual(diffs.staged.count, 2)
        try repo.unstageHunk(path: "code.py", hunk: diffs.staged[0].core)
        entry = try XCTUnwrap(try repo.status().entries.first(where: { $0.path == "code.py" }))
        diffs = try repo.diffs(for: entry)
        XCTAssertEqual(diffs.staged.count, 1)
        XCTAssertEqual(diffs.unstaged.count, 1)

        // Discard is confirmation-gated: unconfirmed changes nothing.
        let unstagedHunk = try XCTUnwrap(diffs.unstaged.first)
        let beforeDiscard = try String(contentsOf: codeURL, encoding: .utf8)
        XCTAssertThrowsError(
            try repo.discardHunk(path: "code.py", hunk: unstagedHunk.core, confirmed: false))
        XCTAssertEqual(try String(contentsOf: codeURL, encoding: .utf8), beforeDiscard)

        try repo.discardHunk(path: "code.py", hunk: unstagedHunk.core, confirmed: true)
        let afterDiscard = try String(contentsOf: codeURL, encoding: .utf8)
        XCTAssertTrue(
            afterDiscard.hasPrefix("one\ntwo\nthree\n"),
            "only the discarded hunk reverts to the index: \(afterDiscard)")
        XCTAssertTrue(afterDiscard.contains("FOURTEEN"))
        entry = try XCTUnwrap(try repo.status().entries.first(where: { $0.path == "code.py" }))
        diffs = try repo.diffs(for: entry)
        XCTAssertEqual(diffs.staged.count, 1, "the staged hunk is untouched by discard")
        XCTAssertTrue(diffs.unstaged.isEmpty)

        // Discard file: tracked file reverts to index content; untracked
        // is deleted. Both are confirmation-gated.
        let aURL = root.appendingPathComponent("a.txt")
        let aBefore = try String(contentsOf: aURL, encoding: .utf8)
        XCTAssertTrue(aBefore.contains("EXTRA"))
        XCTAssertThrowsError(try repo.discardFile(path: "a.txt", confirmed: false))
        XCTAssertEqual(try String(contentsOf: aURL, encoding: .utf8), aBefore)
        try repo.discardFile(path: "a.txt", confirmed: true)
        XCTAssertFalse(try String(contentsOf: aURL, encoding: .utf8).contains("EXTRA"))
        XCTAssertFalse(try repo.status().entries.contains(where: { $0.path == "a.txt" }))

        let untracked = root.appendingPathComponent("untracked.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: untracked.path))
        try repo.discardFile(path: "untracked.txt", confirmed: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: untracked.path))
    }

    func testStaleDiscardHunkIsRejectedAndLeavesWorktreeUntouched() throws {
        let root = try copyFixture("LooseRepo")
        let repo = try CoreGitRepository.discover(from: root)
        let codeURL = root.appendingPathComponent("code.py")
        _ = try writeTwoHunkCodeEdit(root)

        let entry = try XCTUnwrap(try repo.status().entries.first(where: { $0.path == "code.py" }))
        let shown = try repo.diffs(for: entry)
        let staleHunk = try XCTUnwrap(shown.unstaged.first).core

        // The file changes after the diff was shown, so that hunk is
        // no longer in the current diff.
        let editedLater = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
            + "eleven\ntwelve\nthirteen\nFOURTEEN\nfifteen\n"
        try editedLater.write(to: codeURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(
            try repo.discardHunk(path: "code.py", hunk: staleHunk, confirmed: true))
        XCTAssertEqual(
            try String(contentsOf: codeURL, encoding: .utf8), editedLater,
            "a stale hunk must be rejected before anything is written")
    }

    func testAmendRewordAndStagedChanges() throws {
        let root = try copyFixture("LooseRepo")
        let repo = try CoreGitRepository.discover(from: root)
        let originalHead = try XCTUnwrap(repo.headOID())

        // Amend carries the current index tree: the staged fixture
        // file becomes part of the amended commit (git --amend
        // semantics), and the message replacement changes HEAD's OID.
        let reworded = try repo.amend(message: "Reworded via Kestrel")
        XCTAssertEqual(reworded.count, 40)
        XCTAssertNotEqual(reworded, originalHead)
        XCTAssertEqual(repo.headOID(), reworded)
        XCTAssertTrue(try repo.status().stagedEntries.isEmpty)

        // Nil message keeps HEAD's message while including newly
        // staged changes (the tree change makes HEAD differ).
        try repo.stageFile(path: "a.txt")
        let included = try repo.amend(message: nil)
        XCTAssertEqual(included.count, 40)
        XCTAssertNotEqual(included, reworded)
        XCTAssertEqual(repo.headOID(), included)
        XCTAssertFalse(try repo.status().entries.contains(where: { $0.path == "a.txt" }))

        // Core rejects an empty replacement message and leaves HEAD.
        XCTAssertThrowsError(try repo.amend(message: "")) { error in
            guard case GitError.io = error else {
                return XCTFail("expected GitError.io, got \(error)")
            }
        }
        XCTAssertEqual(repo.headOID(), included)
        // Author identity/timestamp preservation and exact reword
        // message semantics are core #854's tested contract; the
        // bridge passes nil overrides so config/HEAD win.
    }

    @MainActor
    func testModelStagesHunkDiscardsAndAmends() async throws {
        let root = try copyFixture("LooseRepo")
        let model = SourceControlModel()
        await model.load(root: root)
        XCTAssertEqual(model.loadState, .ready)

        _ = try writeTwoHunkCodeEdit(root)
        await model.refresh()
        let entry = try XCTUnwrap(model.report?.entries.first(where: { $0.path == "code.py" }))
        var diffs = await model.diffs(for: entry)
        XCTAssertEqual(diffs.unstaged.count, 2)
        let first = try XCTUnwrap(diffs.unstaged.first)
        let second = try XCTUnwrap(diffs.unstaged.last)

        // Stage one hunk through the model.
        await model.stageHunk(path: "code.py", hunk: first.core)
        XCTAssertNil(model.errorMessage)
        let afterStage = try XCTUnwrap(model.report?.entries.first(where: { $0.path == "code.py" }))
        diffs = await model.diffs(for: afterStage)
        XCTAssertEqual(diffs.staged.count, 1)
        XCTAssertEqual(diffs.unstaged.count, 1)

        // Discard the remaining worktree hunk through the model.
        await model.discardHunk(path: "code.py", hunk: second.core)
        XCTAssertNil(model.errorMessage)
        let afterDiscard = try XCTUnwrap(model.report?.entries.first(where: { $0.path == "code.py" }))
        diffs = await model.diffs(for: afterDiscard)
        XCTAssertTrue(diffs.unstaged.isEmpty)
        XCTAssertEqual(diffs.staged.count, 1)

        // Amend with a new message: staged hunk is included.
        model.amend = true
        model.commitMessage = "Amended via model"
        XCTAssertTrue(model.canCommit)
        let headBefore = model.repositoryForTesting?.headOID()
        await model.commit()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.amend)
        XCTAssertEqual(model.commitMessage, "")
        XCTAssertNotEqual(model.repositoryForTesting?.headOID(), headBefore)
        XCTAssertEqual(model.stagedCount, 0)

        // A second reword with a different message rewrites HEAD again.
        model.amend = true
        model.commitMessage = "Reworded again"
        XCTAssertTrue(model.canCommit)
        let headAfterFirstAmend = model.repositoryForTesting?.headOID()
        await model.commit()
        XCTAssertNil(model.errorMessage)
        XCTAssertNotEqual(model.repositoryForTesting?.headOID(), headAfterFirstAmend)
        XCTAssertFalse(model.amend)

        // Reword-only amend with an empty message keeps HEAD's message
        // (nil passed to core) and is accepted without staged changes.
        model.amend = true
        model.commitMessage = ""
        XCTAssertTrue(model.canCommit)
        await model.commit()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.commitMessage, "")
        XCTAssertFalse(model.amend)
        XCTAssertEqual(model.stagedCount, 0)

        // Discard file through the model (a.txt has an unstaged edit).
        await model.discardFile(path: "a.txt")
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.report?.entries.contains(where: { $0.path == "a.txt" }) ?? true)
    }

}
