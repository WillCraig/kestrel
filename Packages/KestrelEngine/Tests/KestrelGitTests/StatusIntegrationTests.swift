import XCTest
import Foundation
@testable import KestrelGit

final class StatusIntegrationTests: XCTestCase {
    private func seededRepo() -> TestRepo {
        let repo = TestRepo()
        repo.write("tracked.txt", "one\n")
        repo.commitAll("seed")
        return repo
    }

    private func upstreamAndClone() -> (TestRepo, TestRepo) {
        let seed = TestRepo()
        seed.write("tracked.txt", "seed\n")
        seed.commitAll("seed")
        let bare = TestRepo(label: "bare", bare: true)
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        let clone = TestRepo(label: "clone", initialize: false)
        clone.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, clone.dir])
        clone.configure()
        return (bare, clone)
    }

    private func secondClone(_ bare: TestRepo, _ label: String) -> TestRepo {
        let clone = TestRepo(label: label, initialize: false)
        clone.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, clone.dir])
        clone.configure()
        return clone
    }

    // core/crates/git/tests/status.rs::clean_repo_has_empty_status_branch_and_head
    func testCleanRepoHasEmptyStatusBranchAndHead() throws {
        let repo = seededRepo()
        XCTAssertTrue(try repo.status().isEmpty)
        let handle = try repo.open()
        XCTAssertEqual(handle.branchName, "main")
        XCTAssertNil(try handle.aheadBehind())
        XCTAssertEqual(handle.headOid?.count, 40)
        XCTAssertFalse(handle.isBare)
        XCTAssertEqual(handle.workDir, handle.worktreeRoot.path)
        XCTAssertFalse(handle.workDir?.isEmpty ?? true)
    }

    // core/crates/git/tests/status.rs::modified_unstaged
    func testModifiedUnstaged() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two (longer)\n")
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .unmodified)
        XCTAssertEqual(entry.worktreeStatus, .modified)
    }

    // core/crates/git/tests/status.rs::modified_staged
    func testModifiedStaged() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        repo.gitOk(["add", "tracked.txt"])
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .modified)
        XCTAssertEqual(entry.worktreeStatus, .unmodified)
    }

    // core/crates/git/tests/status.rs::modified_both_axes
    func testModifiedBothAxes() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        repo.gitOk(["add", "tracked.txt"])
        repo.write("tracked.txt", "three\n")
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .modified)
        XCTAssertEqual(entry.worktreeStatus, .modified)
    }

    // core/crates/git/tests/status.rs::added_staged
    func testAddedStaged() throws {
        let repo = seededRepo()
        repo.write("new.txt", "brand new\n")
        repo.gitOk(["add", "new.txt"])
        let entry = try XCTUnwrap(findEntry(try repo.status(), "new.txt"))
        XCTAssertEqual(entry.indexStatus, .added)
        XCTAssertEqual(entry.worktreeStatus, .unmodified)
    }

    // core/crates/git/tests/status.rs::deleted_unstaged
    func testDeletedUnstaged() throws {
        let repo = seededRepo()
        try FileManager.default.removeItem(atPath: repo.dir + "/tracked.txt")
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .unmodified)
        XCTAssertEqual(entry.worktreeStatus, .deleted)
    }

    // core/crates/git/tests/status.rs::deleted_staged
    func testDeletedStaged() throws {
        let repo = seededRepo()
        repo.gitOk(["rm", "-q", "tracked.txt"])
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .deleted)
        XCTAssertEqual(entry.worktreeStatus, .unmodified)
    }

    // core/crates/git/tests/status.rs::untracked_file
    func testUntrackedFile() throws {
        let repo = seededRepo()
        repo.write("new.txt", "untracked\n")
        let entry = try XCTUnwrap(findEntry(try repo.statusFiles(), "new.txt"))
        XCTAssertEqual(entry.indexStatus, .unmodified)
        XCTAssertEqual(entry.worktreeStatus, .untracked)
    }

    // core/crates/git/tests/status.rs::untracked_directory_collapsed_vs_files
    func testUntrackedDirectoryCollapsedVsFiles() throws {
        let repo = seededRepo()
        repo.write("sub/a.txt", "a\n")
        repo.write("sub/b.txt", "b\n")
        let collapsed = try repo.status()
        let entries = collapsed.filter { $0.worktreeStatus == .untracked }
        XCTAssertEqual(entries.count, 1, "collapsed mode reports the directory once: \(collapsed)")
        XCTAssertEqual(entries[0].path, "sub")
        let files = try repo.statusFiles()
        XCTAssertNotNil(findEntry(files, "sub/a.txt"), "files mode: \(files)")
        XCTAssertNotNil(findEntry(files, "sub/b.txt"), "files mode: \(files)")
        XCTAssertNil(findEntry(files, "sub"), "files mode has no dir entry")
    }

    // core/crates/git/tests/status.rs::ignored_excluded_by_default_included_on_request
    func testIgnoredExcludedByDefaultIncludedOnRequest() throws {
        let repo = TestRepo()
        repo.write(".gitignore", "*.log\n")
        repo.write("tracked.txt", "one\n")
        repo.commitAll("seed")
        repo.write("debug.log", "noise\n")
        let defaultStatus = try repo.statusFiles()
        XCTAssertNil(findEntry(defaultStatus, "debug.log"), "ignored hidden: \(defaultStatus)")
        XCTAssertTrue(defaultStatus.isEmpty, "nothing else changed: \(defaultStatus)")
        let withIgnored = try repo.open().statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: true), cancel: CancelToken())
        let entry = try XCTUnwrap(findEntry(withIgnored, "debug.log"))
        XCTAssertEqual(entry.worktreeStatus, .ignored)
        XCTAssertFalse(entry.hasUncommittedChanges)
    }

    // core/crates/git/tests/status.rs::staged_rename_exact
    func testStagedRenameExact() throws {
        let repo = seededRepo()
        repo.gitOk(["mv", "tracked.txt", "renamed.txt"])
        let entries = try repo.status()
        let entry = try XCTUnwrap(findEntry(entries, "renamed.txt"))
        XCTAssertEqual(entry.indexStatus, .renamed)
        XCTAssertEqual(entry.renameFrom, "tracked.txt")
        XCTAssertNil(findEntry(entries, "tracked.txt"), "rename source not separate: \(entries)")
    }

    // core/crates/git/tests/status.rs::staged_rename_with_edit_is_add_plus_delete
    func testStagedRenameWithEditIsAddPlusDelete() throws {
        let repo = seededRepo()
        repo.gitOk(["mv", "tracked.txt", "renamed.txt"])
        repo.write("renamed.txt", "completely different content\n")
        repo.gitOk(["add", "renamed.txt"])
        let entries = try repo.status()
        XCTAssertEqual(findEntry(entries, "tracked.txt")?.indexStatus, .deleted)
        let added = try XCTUnwrap(findEntry(entries, "renamed.txt"))
        XCTAssertEqual(added.indexStatus, .added)
        XCTAssertNil(added.renameFrom)
    }

    // core/crates/git/tests/status.rs::typechange_symlink_unstaged
    func testTypechangeSymlinkUnstaged() throws {
        let repo = seededRepo()
        let tracked = repo.dir + "/tracked.txt"
        try FileManager.default.removeItem(atPath: tracked)
        try FileManager.default.createSymbolicLink(atPath: tracked, withDestinationPath: "missing-target")
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.worktreeStatus, .typeChanged)
    }

    // core/crates/git/tests/status.rs::exec_bit_change_is_modified
    func testExecBitChangeIsModified() throws {
        let repo = seededRepo()
        let tracked = repo.dir + "/tracked.txt"
        XCTAssertTrue(chmodPath(tracked, 0o755))
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertEqual(entry.worktreeStatus, .modified)
        XCTAssertEqual(entry.indexStatus, .unmodified)
    }

    // core/crates/git/tests/status.rs::merge_conflict_is_conflicted
    func testMergeConflictIsConflicted() throws {
        let repo = TestRepo()
        repo.write("tracked.txt", "base\n")
        repo.commitAll("base")
        repo.gitOk(["checkout", "-b", "feature"])
        repo.write("tracked.txt", "feature\n")
        repo.gitOk(["commit", "-am", "feature change"])
        repo.gitOk(["checkout", "main"])
        repo.write("tracked.txt", "main\n")
        repo.gitOk(["commit", "-am", "main change"])
        let merged = repo.git(["merge", "feature"]).0
        XCTAssertFalse(merged, "merge must conflict")
        let entry = try XCTUnwrap(findEntry(try repo.status(), "tracked.txt"))
        XCTAssertTrue(entry.isConflicted, "entry: \(entry)")
        XCTAssertEqual(entry.indexStatus, .conflicted)
    }

    // core/crates/git/tests/status.rs::intent_to_add
    func testIntentToAdd() throws {
        let repo = seededRepo()
        repo.write("new.txt", "about to be added\n")
        repo.gitOk(["add", "-N", "new.txt"])
        let entry = try XCTUnwrap(findEntry(try repo.status(), "new.txt"))
        XCTAssertEqual(entry.worktreeStatus, .intentToAdd)
    }

    // core/crates/git/tests/status.rs::empty_repo_unborn_branch
    func testEmptyRepoUnbornBranch() throws {
        let repo = TestRepo()
        let handle = try repo.open()
        XCTAssertEqual(handle.branchName, "main")
        XCTAssertNil(handle.headOid)
        XCTAssertNil(try handle.aheadBehind())
        repo.write("new.txt", "x\n")
        let untracked = try XCTUnwrap(findEntry(try repo.statusFiles(), "new.txt"))
        XCTAssertEqual(untracked.worktreeStatus, .untracked)
        repo.gitOk(["add", "new.txt"])
        let staged = try XCTUnwrap(findEntry(try repo.status(), "new.txt"))
        XCTAssertEqual(staged.indexStatus, .added)
    }

    // core/crates/git/tests/status.rs::ahead_of_upstream
    func testAheadOfUpstream() throws {
        let (_, work) = upstreamAndClone()
        work.write("tracked.txt", "ahead\n")
        work.gitOk(["commit", "-am", "local commit"])
        let ab = try XCTUnwrap(try work.open().aheadBehind())
        XCTAssertEqual(ab.ahead, 1)
        XCTAssertEqual(ab.behind, 0)
    }

    // core/crates/git/tests/status.rs::behind_after_fetch
    func testBehindAfterFetch() throws {
        let (bare, work) = upstreamAndClone()
        let other = secondClone(bare, "other")
        other.write("tracked.txt", "remote\n")
        other.gitOk(["commit", "-am", "remote commit"])
        other.gitOk(["push", "origin", "main"])
        work.gitOk(["fetch", "origin"])
        let ab = try XCTUnwrap(try work.open().aheadBehind())
        XCTAssertEqual(ab.ahead, 0)
        XCTAssertEqual(ab.behind, 1)
    }

    // core/crates/git/tests/status.rs::ahead_and_behind_diverged
    func testAheadAndBehindDiverged() throws {
        let (bare, work) = upstreamAndClone()
        let other = secondClone(bare, "other")
        other.write("tracked.txt", "remote\n")
        other.gitOk(["commit", "-am", "remote commit"])
        other.gitOk(["push", "origin", "main"])
        work.write("tracked.txt", "local\n")
        work.gitOk(["commit", "-am", "local commit"])
        work.gitOk(["fetch", "origin"])
        let ab = try XCTUnwrap(try work.open().aheadBehind())
        XCTAssertEqual(ab.ahead, 1)
        XCTAssertEqual(ab.behind, 1)
    }

    // core/crates/git/tests/status.rs::discover_from_subdir_and_open_errors
    func testDiscoverFromSubdirAndOpenErrors() throws {
        let repo = seededRepo()
        let deep = repo.dir + "/src/deep/nested"
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        let discovered = try Repository.discover(deep)
        XCTAssertEqual(discovered.branchName, "main")
        XCTAssertEqual(discovered.workDir, discovered.worktreeRoot.path)
        XCTAssertEqual(discovered.workDir, URL(fileURLWithPath: repo.dir).standardizedFileURL.path)
        XCTAssertThrowsError(try Repository.open(repo.dir + "/does-not-exist"))
        let plain = makeTempDir("plain")
        defer { try? FileManager.default.removeItem(atPath: plain) }
        XCTAssertThrowsError(try Repository.open(plain), "a plain directory is not a repository")
    }

    // core/crates/git/tests/status.rs::bare_repository_status_errors_but_branch_works
    func testBareRepositoryStatusErrorsButBranchWorks() throws {
        let bare = TestRepo(label: "bareonly", bare: true)
        let repo = try bare.open()
        XCTAssertTrue(repo.isBare)
        XCTAssertNil(repo.workDir)
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertThrowsError(try repo.status(), "bare repositories have no worktree status")
    }

    // core/crates/git/tests/status.rs::status_is_sorted_by_path
    func testStatusIsSortedByPath() throws {
        let repo = seededRepo()
        repo.write("zeta.txt", "z\n")
        repo.write("alpha.txt", "a\n")
        repo.write("mid/beta.txt", "b\n")
        let entries = try repo.statusFiles()
        let paths = entries.map(\.path)
        XCTAssertEqual(paths, paths.sorted())
        XCTAssertEqual(entries.count, 3)
    }

    // core/crates/git/tests/status.rs::pre_cancelled_status_aborts
    func testPreCancelledStatusAborts() throws {
        let repo = seededRepo()
        let token = CancelToken()
        token.cancel()
        XCTAssertThrowsError(try repo.open().statusWithOptions(StatusOptions(), cancel: token)) { e in
            XCTAssertEqual(e as? GitError, .cancelled)
        }
    }

    // core/crates/git/tests/status.rs::spawn_status_matches_status
    func testSpawnStatusMatchesStatus() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "changed\n")
        repo.write("new.txt", "untracked\n")
        let synchronous = try repo.status()
        let spawned = try repo.open().spawnStatus(StatusOptions()).join()
        XCTAssertEqual(spawned, synchronous)
    }

    // core/crates/git/tests/status.rs::same_handle_status_reflects_own_stage_immediately
    func testSameHandleStatusReflectsOwnStageImmediately() throws {
        let repo = TestRepo()
        repo.write("tracked.txt", "one\n")
        repo.commitAll("seed")
        let handle = try repo.open()
        XCTAssertTrue(try handle.status().isEmpty)
        for i in 0..<25 {
            repo.write("tracked.txt", "content \(i)\n")
            let entries = try handle.status()
            XCTAssertEqual(entries.count, 1, "iteration \(i)")
            XCTAssertEqual(entries[0].worktreeStatus, .modified)
            try handle.stageFile("tracked.txt")
            let staged = try handle.status()
            XCTAssertEqual(staged.count, 1, "iteration \(i): \(staged)")
            XCTAssertEqual(staged[0].indexStatus, .modified)
            XCTAssertEqual(staged[0].worktreeStatus, .unmodified)
        }
    }

    // core/crates/git/tests/status.rs::spawn_status_can_be_cancelled
    func testSpawnStatusCanBeCancelled() throws {
        let repo = TestRepo()
        for i in 0..<2000 {
            repo.write("dir/file_\(i).txt", "content\n")
        }
        repo.commitAll("many files")
        let task = try repo.open().spawnStatus(StatusOptions())
        task.cancel()
        XCTAssertThrowsError(try task.join()) { e in
            XCTAssertEqual(e as? GitError, .cancelled)
        }
    }
}
