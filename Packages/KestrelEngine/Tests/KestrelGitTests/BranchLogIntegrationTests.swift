import XCTest
import Foundation
@testable import KestrelGit

final class BranchLogIntegrationTests: XCTestCase {
    private func twoBranchRepo() -> TestRepo {
        let repo = TestRepo()
        repo.write("shared.txt", "main\n")
        repo.write("only_main.txt", "main only\n")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        repo.write("shared.txt", "feature\n")
        repo.write("only_feature.txt", "feature only\n")
        repo.commitAll("feature work")
        repo.gitOk(["checkout", "main"])
        return repo
    }

    private func threeCommitRepo() -> TestRepo {
        let repo = TestRepo()
        repo.write("a.txt", "a1\n")
        repo.write("b.txt", "b1\n")
        repo.commitAll("first commit")
        repo.write("a.txt", "a2\n")
        repo.gitOk(["commit", "-am", "second commit\n\nbody line one\nbody line two"])
        repo.write("a.txt", "a3\n")
        repo.write("b.txt", "b2\n")
        repo.commitAll("third commit")
        return repo
    }

    // core/crates/git/tests/branch_log.rs::branches_list_local_remote_and_upstream
    func testBranchesListLocalRemoteAndUpstream() throws {
        let repo = twoBranchRepo()
        let branches = try repo.open().branches()
        XCTAssertEqual(branches.map(\.name), ["feature", "main"], "locals sorted: \(branches)")
        let main = try XCTUnwrap(branches.first { $0.name == "main" })
        XCTAssertFalse(main.isRemote)
        XCTAssertTrue(main.isCurrent)
        XCTAssertEqual(main.fullName, "refs/heads/main")
        XCTAssertEqual(main.tipOid?.count, 40)
        XCTAssertNil(main.upstream)
        let feature = try XCTUnwrap(branches.first { $0.name == "feature" })
        XCTAssertFalse(feature.isCurrent)
    }

    // core/crates/git/tests/branch_log.rs::branches_report_upstream_and_remote_tracking
    func testBranchesReportUpstreamAndRemoteTracking() throws {
        let seed = TestRepo()
        seed.write("tracked.txt", "seed\n")
        seed.commitAll("seed")
        let bare = TestRepo(label: "bare", bare: true)
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        let clone = TestRepo(label: "clone", initialize: false)
        clone.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, clone.dir])
        clone.configure()
        clone.write("tracked.txt", "ahead\n")
        clone.gitOk(["commit", "-am", "local commit"])
        let branches = try clone.open().branches()
        let main = try XCTUnwrap(branches.first { $0.name == "main" })
        XCTAssertEqual(main.upstream, "origin/main")
        XCTAssertEqual(main.upstreamRemote, "origin")
        XCTAssertEqual(main.aheadBehind?.ahead, 1)
        XCTAssertEqual(main.aheadBehind?.behind, 0)
        let remote = try XCTUnwrap(branches.first { $0.name == "origin/main" })
        XCTAssertTrue(remote.isRemote)
        XCTAssertFalse(remote.isCurrent)
    }

    // core/crates/git/tests/branch_log.rs::create_branch_from_head_and_from_commit
    func testCreateBranchFromHeadAndFromCommit() throws {
        let repo = TestRepo()
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = try XCTUnwrap(try repo.open().headOid)
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let handle = try repo.open()
        let atHead = try handle.createBranch("from-head", at: nil)
        XCTAssertEqual(atHead.name, "from-head")
        XCTAssertEqual(atHead.tipOid, handle.headOid)
        let atFirst = try handle.createBranch("from-first", at: first)
        XCTAssertEqual(atFirst.tipOid, first)
        let branches = try handle.branches()
        XCTAssertTrue(branches.contains { $0.name == "from-head" })
        XCTAssertTrue(branches.contains { $0.name == "from-first" })
    }

    // core/crates/git/tests/branch_log.rs::create_branch_validates_names_and_duplicates
    func testCreateBranchValidatesNamesAndDuplicates() throws {
        let repo = twoBranchRepo()
        let handle = try repo.open()
        for bad in ["", "bad..name", "has space", ".hidden", "trailing/", "a.lock"] {
            XCTAssertThrowsError(try handle.createBranch(bad, at: nil), "name \(bad) must be invalid") { e in
                guard case GitError.invalidRefName = e else {
                    return XCTFail("expected InvalidRefName for \(bad), got \(e)")
                }
            }
        }
        _ = try handle.createBranch("feature2", at: nil)
        XCTAssertThrowsError(try handle.createBranch("feature2", at: nil)) { e in
            guard case GitError.refEdit(let m) = e else {
                return XCTFail("expected RefEdit, got \(e)")
            }
            XCTAssertTrue(m.contains("already exists"), "duplicate must report existence: \(m)")
        }
        XCTAssertThrowsError(try handle.createBranch("ok-name", at: "no-such-rev")) { e in
            guard case GitError.branchNotFound = e else {
                return XCTFail("expected BranchNotFound, got \(e)")
            }
        }
    }

    // core/crates/git/tests/branch_log.rs::checkout_branch_switches_worktree_and_head
    func testCheckoutBranchSwitchesWorktreeAndHead() throws {
        let repo = twoBranchRepo()
        let handle = try repo.open()
        try handle.checkoutBranch("feature")
        XCTAssertEqual(handle.branchName, "feature")
        XCTAssertEqual(repo.read("shared.txt"), "feature\n")
        XCTAssertEqual(repo.read("only_feature.txt"), "feature only\n")
        XCTAssertEqual(repo.read("only_main.txt"), "main only\n")
        XCTAssertTrue(try handle.status().isEmpty, "clean after checkout")
        try handle.checkoutBranch("main")
        XCTAssertEqual(handle.branchName, "main")
        XCTAssertEqual(repo.read("shared.txt"), "main\n")
        XCTAssertFalse(repo.exists("only_feature.txt"), "feature-only file removed on switch back")
        XCTAssertTrue(try handle.status().isEmpty)
    }

    // core/crates/git/tests/branch_log.rs::checkout_refuses_dirty_conflict_and_keeps_head
    func testCheckoutRefusesDirtyConflictAndKeepsHead() throws {
        let repo = twoBranchRepo()
        repo.write("shared.txt", "local edits\n")
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.checkoutBranch("feature")) { e in
            guard case GitError.checkoutConflict(let paths) = e else {
                return XCTFail("expected CheckoutConflict, got \(e)")
            }
            XCTAssertEqual(paths, ["shared.txt"])
        }
        XCTAssertEqual(handle.branchName, "main")
        XCTAssertEqual(repo.read("shared.txt"), "local edits\n")
    }

    // core/crates/git/tests/branch_log.rs::checkout_carries_over_dirty_file_unchanged_between_branches
    func testCheckoutCarriesOverDirtyFileUnchangedBetweenBranches() throws {
        let repo = twoBranchRepo()
        repo.write("only_main.txt", "dirty but portable\n")
        let handle = try repo.open()
        try handle.checkoutBranch("feature")
        XCTAssertEqual(repo.read("only_main.txt"), "dirty but portable\n")
        XCTAssertEqual(repo.read("shared.txt"), "feature\n")
    }

    // core/crates/git/tests/branch_log.rs::checkout_refuses_unreadable_dirty_file_and_leaves_it_untouched
    func testCheckoutRefusesUnreadableDirtyFileAndLeavesItUntouched() throws {
        let repo = twoBranchRepo()
        repo.write("only_main.txt", "dirty but unreadable\n")
        let abs = repo.dir + "/only_main.txt"
        XCTAssertTrue(chmodPath(abs, 0o000))
        if (try? Data(contentsOf: URL(fileURLWithPath: abs))) != nil {
            _ = chmodPath(abs, 0o644)
            return
        }
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.checkoutBranch("feature")) { e in
            guard case GitError.io(let m) = e else {
                return XCTFail("expected Io snapshot error, got \(e)")
            }
            XCTAssertTrue(m.contains("only_main.txt"), "\(m)")
        }
        XCTAssertEqual(handle.branchName, "main", "HEAD must not move when snapshot capture fails")
        XCTAssertFalse(repo.exists("only_feature.txt"), "checkout must not have mutated worktree")
        let st = try XCTUnwrap(lstatPath(abs))
        XCTAssertEqual(st.permissions & 0o777, 0, "file mode must be untouched")
        _ = chmodPath(abs, 0o644)
        XCTAssertEqual(repo.read("only_main.txt"), "dirty but unreadable\n",
                       "file bytes must be untouched")
    }

    // core/crates/git/tests/branch_log.rs::checkout_carries_over_dirty_symlink
    func testCheckoutCarriesOverDirtySymlink() throws {
        let repo = TestRepo()
        repo.write("dir/only_main.txt", "main only\n")
        let link = repo.dir + "/dir/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "target-a")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        repo.gitOk(["rm", "-q", "dir/only_main.txt"])
        repo.gitOk(["commit", "-m", "drop only_main"])
        repo.gitOk(["checkout", "main"])
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "target-dirty")
        let handle = try repo.open()
        try handle.checkoutBranch("feature")
        XCTAssertEqual(handle.branchName, "feature")
        XCTAssertFalse(repo.exists("dir/only_main.txt"), "feature branch really dropped the sibling")
        let st = try XCTUnwrap(lstatPath(link))
        XCTAssertEqual(st.mode & 0o170000, 0o120000, "carried-over path must remain a symlink")
        XCTAssertEqual(try readLinkBytes(link), Array("target-dirty".utf8))
    }

    // core/crates/git/tests/branch_log.rs::checkout_refuses_new_file_under_symlinked_parent
    func testCheckoutRefusesNewFileUnderSymlinkedParent() throws {
        let repo = TestRepo()
        repo.write("keep.txt", "keep\n")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        repo.write("sub/file.txt", "feature content\n")
        repo.commitAll("feature adds sub/file.txt")
        repo.gitOk(["checkout", "main"])
        let outside = makeTempDir("checkout-newfile-outside")
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try Data("precious outside\n".utf8).write(to: URL(fileURLWithPath: outside + "/file.txt"))
        try FileManager.default.createSymbolicLink(atPath: repo.dir + "/sub", withDestinationPath: outside)
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.checkoutBranch("feature")) { e in
            guard case GitError.invalidPath(let m) = e else {
                return XCTFail("expected InvalidPath, got \(e)")
            }
            XCTAssertTrue(m.contains("sub/file.txt"), "\(m)")
        }
        XCTAssertEqual(handle.branchName, "main", "HEAD must not move")
        XCTAssertEqual(
            try String(contentsOfFile: outside + "/file.txt", encoding: .utf8),
            "precious outside\n", "outside file must be untouched")
        XCTAssertTrue(lstatIsSymlink(repo.dir + "/sub"), "planted symlink must be untouched")
    }

    // core/crates/git/tests/branch_log.rs::checkout_refuses_tracked_change_under_symlinked_parent
    func testCheckoutRefusesTrackedChangeUnderSymlinkedParent() throws {
        let repo = TestRepo()
        repo.write("sub/file.txt", "main content\n")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        repo.write("sub/file.txt", "feature content\n")
        repo.commitAll("feature changes sub/file.txt")
        repo.gitOk(["checkout", "main"])
        let outside = makeTempDir("checkout-tracked-outside")
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try Data("main content\n".utf8).write(to: URL(fileURLWithPath: outside + "/file.txt"))
        try FileManager.default.removeItem(atPath: repo.dir + "/sub")
        try FileManager.default.createSymbolicLink(atPath: repo.dir + "/sub", withDestinationPath: outside)
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.checkoutBranch("feature")) { e in
            guard case GitError.invalidPath(let m) = e else {
                return XCTFail("expected InvalidPath, got \(e)")
            }
            XCTAssertTrue(m.contains("sub/file.txt"), "\(m)")
        }
        XCTAssertEqual(handle.branchName, "main", "HEAD must not move")
        XCTAssertEqual(
            try String(contentsOfFile: outside + "/file.txt", encoding: .utf8),
            "main content\n", "outside file must be untouched")
        XCTAssertTrue(lstatIsSymlink(repo.dir + "/sub"), "planted symlink must be untouched")
    }

    // core/crates/git/tests/branch_log.rs::checkout_refuses_untracked_collision
    func testCheckoutRefusesUntrackedCollision() throws {
        let repo = twoBranchRepo()
        repo.write("only_feature.txt", "untracked impostor\n")
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.checkoutBranch("feature")) { e in
            guard case GitError.checkoutConflict(let paths) = e else {
                return XCTFail("expected CheckoutConflict, got \(e)")
            }
            XCTAssertTrue(paths.contains("only_feature.txt"), "untracked collision: \(paths)")
        }
        XCTAssertEqual(handle.branchName, "main")
    }

    // core/crates/git/tests/branch_log.rs::checkout_commit_detaches_head
    func testCheckoutCommitDetachesHead() throws {
        let repo = twoBranchRepo()
        let handle = try repo.open()
        let mainTip = try XCTUnwrap(handle.headOid)
        try handle.checkoutCommit(mainTip)
        XCTAssertNil(handle.branchName)
        XCTAssertEqual(handle.headOid, mainTip)
        try handle.checkoutBranch("feature")
        XCTAssertEqual(handle.branchName, "feature")
    }

    // core/crates/git/tests/branch_log.rs::checkout_retargets_tracked_final_symlink
    func testCheckoutRetargetsTrackedFinalSymlink() throws {
        let repo = TestRepo()
        repo.write("target-a.txt", "a\n")
        repo.write("target-b.txt", "b\n")
        try FileManager.default.createSymbolicLink(
            atPath: repo.dir + "/link", withDestinationPath: "target-a.txt")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        try FileManager.default.removeItem(atPath: repo.dir + "/link")
        try FileManager.default.createSymbolicLink(
            atPath: repo.dir + "/link", withDestinationPath: "target-b.txt")
        repo.commitAll("feature retargets link")
        repo.gitOk(["checkout", "main"])
        let handle = try repo.open()
        try handle.checkoutBranch("feature")
        XCTAssertEqual(try readLinkBytes(repo.dir + "/link"), Array("target-b.txt".utf8))
        try handle.checkoutBranch("main")
        XCTAssertEqual(try readLinkBytes(repo.dir + "/link"), Array("target-a.txt".utf8))
    }

    // core/crates/git/tests/branch_log.rs::checkout_symlink_to_regular_replaces_link_not_target
    func testCheckoutSymlinkToRegularReplacesLinkNotTarget() throws {
        let repo = TestRepo()
        repo.write("target-a.txt", "a precious\n")
        try FileManager.default.createSymbolicLink(
            atPath: repo.dir + "/link", withDestinationPath: "target-a.txt")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        try FileManager.default.removeItem(atPath: repo.dir + "/link")
        repo.write("link", "now a regular file\n")
        repo.commitAll("feature makes link a file")
        repo.gitOk(["checkout", "main"])
        let handle = try repo.open()
        try handle.checkoutBranch("feature")
        let st = try XCTUnwrap(lstatPath(repo.dir + "/link"))
        XCTAssertEqual(st.mode & 0o170000, 0o100000, "path must now be a regular file")
        XCTAssertEqual(repo.read("link"), "now a regular file\n")
        XCTAssertEqual(repo.read("target-a.txt"), "a precious\n",
                       "the old link target must be untouched")
    }

    // core/crates/git/tests/branch_log.rs::checkout_regular_to_symlink_replaces_file
    func testCheckoutRegularToSymlinkReplacesFile() throws {
        let repo = TestRepo()
        repo.write("target-a.txt", "a\n")
        repo.write("link", "was a regular file\n")
        repo.commitAll("seed on main")
        repo.gitOk(["checkout", "-b", "feature"])
        try FileManager.default.removeItem(atPath: repo.dir + "/link")
        try FileManager.default.createSymbolicLink(
            atPath: repo.dir + "/link", withDestinationPath: "target-a.txt")
        repo.commitAll("feature makes link a symlink")
        repo.gitOk(["checkout", "main"])
        let handle = try repo.open()
        try handle.checkoutBranch("feature")
        let st = try XCTUnwrap(lstatPath(repo.dir + "/link"))
        XCTAssertEqual(st.mode & 0o170000, 0o120000, "path must now be a symlink")
        XCTAssertEqual(try readLinkBytes(repo.dir + "/link"), Array("target-a.txt".utf8))
    }

    // core/crates/git/tests/branch_log.rs::checkout_missing_branch_errors
    func testCheckoutMissingBranchErrors() throws {
        let repo = twoBranchRepo()
        XCTAssertThrowsError(try repo.open().checkoutBranch("nope")) { e in
            guard case GitError.branchNotFound = e else {
                return XCTFail("expected BranchNotFound, got \(e)")
            }
        }
    }

    // core/crates/git/tests/branch_log.rs::delete_branch_rules
    func testDeleteBranchRules() throws {
        let repo = twoBranchRepo()
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.deleteBranch("main", force: true)) { e in
            guard case GitError.refEdit(let m) = e else {
                return XCTFail("expected RefEdit, got \(e)")
            }
            XCTAssertTrue(m.contains("checked out"), "\(m)")
        }
        XCTAssertThrowsError(try handle.deleteBranch("feature", force: false)) { e in
            guard case GitError.refEdit(let m) = e else {
                return XCTFail("expected RefEdit, got \(e)")
            }
            XCTAssertTrue(m.contains("not fully merged"), "\(m)")
        }
        _ = try handle.createBranch("merged-topic", at: nil)
        try handle.deleteBranch("merged-topic", force: false)
        try handle.deleteBranch("feature", force: true)
        XCTAssertThrowsError(try handle.deleteBranch("feature", force: true)) { e in
            guard case GitError.branchNotFound = e else {
                return XCTFail("expected BranchNotFound, got \(e)")
            }
        }
    }

    // core/crates/git/tests/branch_log.rs::log_pages_newest_first_with_details
    func testLogPagesNewestFirstWithDetails() throws {
        let repo = threeCommitRepo()
        let handle = try repo.open()
        let all = try handle.log(LogOptions())
        XCTAssertEqual(all.map(\.summary), ["third commit", "second commit", "first commit"])
        let second = all[1]
        XCTAssertTrue(second.body.contains("body line one"), "body: \(second.body)")
        XCTAssertEqual(second.authorName, "Kestrel Test")
        XCTAssertEqual(second.authorEmail, "kestrel-test@example.com")
        XCTAssertGreaterThan(second.authorTime, 0)
        XCTAssertEqual(second.shortId.count, 7)
        XCTAssertEqual(second.id.count, 40)
        XCTAssertEqual(second.parents.count, 1)
        XCTAssertEqual(second.parents[0], all[2].id)
        XCTAssertTrue(all[2].parents.isEmpty, "root has no parents")
        let page = try handle.log(LogOptions(limit: 1, skip: 1))
        XCTAssertEqual(page.count, 1)
        XCTAssertEqual(page[0].summary, "second commit")
        let tail = try handle.log(LogOptions(limit: 10, skip: 3))
        XCTAssertTrue(tail.isEmpty)
    }

    // core/crates/git/tests/branch_log.rs::log_from_branch_and_empty_repo
    func testLogFromBranchAndEmptyRepo() throws {
        let repo = threeCommitRepo()
        let handle = try repo.open()
        _ = try handle.createBranch("topic", at: nil)
        let fromTopic = try handle.logFrom("topic", options: LogOptions(limit: 1, skip: 0))
        XCTAssertEqual(fromTopic.first?.summary, "third commit")
        let empty = TestRepo()
        XCTAssertTrue(try empty.open().log(LogOptions()).isEmpty, "unborn HEAD logs empty")
        XCTAssertTrue(try empty.open().branches().isEmpty)
    }

    // core/crates/git/tests/branch_log.rs::file_history_only_commits_touching_path
    func testFileHistoryOnlyCommitsTouchingPath() throws {
        let repo = threeCommitRepo()
        let handle = try repo.open()
        let aHistory = try handle.fileHistory("a.txt", rev: "HEAD", options: LogOptions())
        XCTAssertEqual(aHistory.map(\.summary), ["third commit", "second commit", "first commit"])
        let bHistory = try handle.fileHistory("b.txt", rev: "HEAD", options: LogOptions())
        XCTAssertEqual(bHistory.map(\.summary), ["third commit", "first commit"],
                       "b.txt skipped the second commit")
        let page = try handle.fileHistory("a.txt", rev: "HEAD", options: LogOptions(limit: 1, skip: 1))
        XCTAssertEqual(page.first?.summary, "second commit")
    }

    // core/crates/git/tests/branch_log.rs::file_history_includes_creation_and_deletion
    func testFileHistoryIncludesCreationAndDeletion() throws {
        let repo = TestRepo()
        repo.write("keep.txt", "k\n")
        repo.commitAll("seed")
        repo.write("gone.txt", "here\n")
        repo.commitAll("add gone")
        repo.gitOk(["rm", "-q", "gone.txt"])
        repo.gitOk(["commit", "-m", "remove gone"])
        let history = try repo.open().fileHistory("gone.txt", rev: "HEAD", options: LogOptions())
        XCTAssertEqual(history.map(\.summary), ["remove gone", "add gone"])
    }
}
