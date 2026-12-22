import XCTest
import Foundation
import Darwin
@testable import KestrelGit

final class CommitIntegrationTests: XCTestCase {
    private func seededRepo() -> TestRepo {
        let repo = TestRepo()
        repo.write("tracked.txt", "one\n")
        repo.commitAll("seed")
        return repo
    }

    private func optionsWithMessage(_ message: String) -> CommitOptions {
        CommitOptions(message: message)
    }

    private func log1(_ repo: TestRepo, _ format: String) -> String {
        repo.gitOut(["log", "-1", "--format=\(format)"])
    }

    // core/crates/git/tests/commit.rs::commit_staged_file_with_config_identity
    func testCommitStagedFileWithConfigIdentity() throws {
        let repo = seededRepo()
        let seedOid = try XCTUnwrap(try repo.open().headOid)
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let oid = try handle.commit(optionsWithMessage("second commit"))
        XCTAssertEqual(try repo.open().headOid, oid)
        XCTAssertEqual(log1(repo, "%an"), "Kestrel Test")
        XCTAssertEqual(log1(repo, "%ae"), "kestrel-test@example.com")
        XCTAssertEqual(log1(repo, "%cn"), "Kestrel Test")
        XCTAssertEqual(log1(repo, "%s"), "second commit")
        XCTAssertEqual(log1(repo, "%P"), seedOid)
        XCTAssertTrue(try repo.open().status().isEmpty, "clean after commit")
        let info = try XCTUnwrap(try handle.headCommit())
        XCTAssertEqual(info.oid, oid)
        XCTAssertEqual(info.parents, [seedOid])
        XCTAssertEqual(info.treeOid, log1(repo, "%T"))
        XCTAssertEqual(info.author, Identity("Kestrel Test", "kestrel-test@example.com"))
        XCTAssertEqual(info.message, "second commit\n")
        let authorSecs = info.authorTime.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        XCTAssertEqual(authorSecs, log1(repo, "%at"), "author timestamp round-trips")
        let byOid = try handle.commitInfo(oid)
        XCTAssertEqual(byOid, info)
    }

    // core/crates/git/tests/commit.rs::commit_with_identity_overrides
    func testCommitWithIdentityOverrides() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let options = CommitOptions(
            message: "custom identities",
            author: Identity("Ada Author", "ada@example.com"),
            committer: Identity("Carl Committer", "carl@example.com"))
        _ = try handle.commit(options)
        XCTAssertEqual(log1(repo, "%an"), "Ada Author")
        XCTAssertEqual(log1(repo, "%ae"), "ada@example.com")
        XCTAssertEqual(log1(repo, "%cn"), "Carl Committer")
        XCTAssertEqual(log1(repo, "%ce"), "carl@example.com")
    }

    // core/crates/git/tests/commit.rs::commit_with_nothing_staged_is_an_error
    func testCommitWithNothingStagedIsAnError() throws {
        let repo = seededRepo()
        let before = try repo.open().headOid
        XCTAssertThrowsError(try repo.open().commit(optionsWithMessage("empty"))) { e in
            XCTAssertEqual(e as? GitError, .nothingToCommit)
        }
        repo.write("tracked.txt", "unstaged\n")
        XCTAssertThrowsError(try repo.open().commit(optionsWithMessage("empty"))) { e in
            XCTAssertEqual(e as? GitError, .nothingToCommit)
        }
        XCTAssertEqual(try repo.open().headOid, before, "HEAD must not move on failure")
    }

    // core/crates/git/tests/commit.rs::allow_empty_commits_the_same_tree
    func testAllowEmptyCommitsTheSameTree() throws {
        let repo = seededRepo()
        let before = try XCTUnwrap(try repo.open().headOid)
        let tree = log1(repo, "%T")
        var options = optionsWithMessage("empty commit")
        options.allowEmpty = true
        let oid = try repo.open().commit(options)
        XCTAssertNotEqual(oid, before)
        XCTAssertEqual(log1(repo, "%T"), tree)
        XCTAssertEqual(log1(repo, "%P"), before)
    }

    // core/crates/git/tests/commit.rs::first_commit_on_unborn_branch
    func testFirstCommitOnUnbornBranch() throws {
        let repo = TestRepo()
        repo.write("new.txt", "hello\n")
        let handle = try repo.open()
        try handle.stageFile("new.txt")
        let oid = try handle.commit(optionsWithMessage("initial"))
        let info = try XCTUnwrap(try handle.headCommit())
        XCTAssertEqual(info.oid, oid)
        XCTAssertTrue(info.parents.isEmpty, "root commit has no parents")
        XCTAssertEqual(repo.gitOut(["rev-list", "--count", "HEAD"]), "1")
        XCTAssertEqual(try repo.open().branchName, "main")
    }

    // core/crates/git/tests/commit.rs::empty_index_on_unborn_branch_needs_allow_empty
    func testEmptyIndexOnUnbornBranchNeedsAllowEmpty() throws {
        let repo = TestRepo()
        XCTAssertThrowsError(try repo.open().commit(optionsWithMessage("nothing"))) { e in
            XCTAssertEqual(e as? GitError, .nothingToCommit)
        }
        var options = optionsWithMessage("empty root")
        options.allowEmpty = true
        let oid = try repo.open().commit(options)
        let info = try repo.open().commitInfo(oid)
        XCTAssertTrue(info.parents.isEmpty)
        XCTAssertEqual(repo.gitOut(["ls-tree", "-r", "--name-only", "HEAD"]), "")
    }

    // core/crates/git/tests/commit.rs::empty_messages_are_rejected
    func testEmptyMessagesAreRejected() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let before = try repo.open().headOid
        XCTAssertThrowsError(try handle.commit(optionsWithMessage("   \n  "))) { e in
            XCTAssertEqual(e as? GitError, .emptyCommitMessage)
        }
        let commentsOnly = CommitOptions(template: "# just a comment\n# another\n")
        XCTAssertThrowsError(try handle.commit(commentsOnly)) { e in
            XCTAssertEqual(e as? GitError, .emptyCommitMessage)
        }
        XCTAssertThrowsError(try handle.commit(CommitOptions())) { e in
            XCTAssertEqual(e as? GitError, .emptyCommitMessage)
        }
        XCTAssertEqual(try repo.open().headOid, before)
    }

    // core/crates/git/tests/commit.rs::template_is_cleaned_before_commit
    func testTemplateIsCleanedBeforeCommit() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let template = "# heading\nreal subject\n\n\nbody line  \n# trailing comment\n"
        let options = CommitOptions(template: template)
        _ = try handle.commit(options)
        let info = try XCTUnwrap(try handle.headCommit())
        XCTAssertEqual(info.message, "real subject\n\nbody line\n")
        XCTAssertEqual(log1(repo, "%s"), "real subject")
        XCTAssertEqual(cleanCommitMessage(template), info.message)
    }

    // core/crates/git/tests/commit.rs::default_template_cleans_to_empty_until_edited
    func testDefaultTemplateCleansToEmptyUntilEdited() {
        XCTAssertEqual(cleanCommitMessage(defaultCommitTemplate()), "")
    }

    // core/crates/git/tests/commit.rs::missing_identity_is_an_error_and_creates_no_commit
    func testMissingIdentityIsAnErrorAndCreatesNoCommit() throws {
        let keys = [
            "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM",
            "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
            "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
        ]
        let saved: [String: String?] = Dictionary(uniqueKeysWithValues: keys.map { ($0, ProcessInfo.processInfo.environment[$0]) })
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        for key in keys where key != "GIT_CONFIG_GLOBAL" && key != "GIT_CONFIG_NOSYSTEM" {
            unsetenv(key)
        }
        defer {
            for (key, value) in saved {
                if let value { setenv(key, value, 1) } else { unsetenv(key) }
            }
        }
        let repo = TestRepo()
        repo.gitOk(["config", "--unset", "user.name"])
        repo.gitOk(["config", "--unset", "user.email"])
        repo.write("new.txt", "hello\n")
        let handle = try repo.open()
        try handle.stageFile("new.txt")
        XCTAssertThrowsError(try handle.commit(optionsWithMessage("who am i"))) { e in
            guard case GitError.missingIdentity = e else {
                return XCTFail("expected MissingIdentity, got \(e)")
            }
        }
        XCTAssertNil(try repo.open().headOid, "no commit may be created")
    }

    // core/crates/git/tests/commit.rs::invalid_identity_overrides_are_rejected
    func testInvalidIdentityOverridesAreRejected() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let before = try repo.open().headOid
        let badIdentities = [
            Identity("", "a@example.com"),
            Identity("Nobody", ""),
            Identity("Bad <actor>", "a@example.com"),
            Identity("Nobody", "a<@example.com"),
            Identity("Two\nLines", "a@example.com"),
        ]
        for bad in badIdentities {
            let options = CommitOptions(message: "x", author: bad)
            XCTAssertThrowsError(try handle.commit(options), "\(bad) must be rejected") { e in
                guard case GitError.invalidIdentity = e else {
                    return XCTFail("expected InvalidIdentity, got \(e)")
                }
            }
        }
        XCTAssertEqual(try repo.open().headOid, before)
    }

    // core/crates/git/tests/commit.rs::amend_rewords_preserving_author_parents_and_tree
    func testAmendRewordsPreservingAuthorParentsAndTree() throws {
        let repo = seededRepo()
        let seedOid = try XCTUnwrap(try repo.open().headOid)
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let original = try handle.commit(optionsWithMessage("second"))
        let beforeInfo = try XCTUnwrap(try handle.headCommit())
        XCTAssertEqual(beforeInfo.oid, original)
        let amended = try handle.amend(optionsWithMessage("second (reworded)"))
        XCTAssertNotEqual(amended, original)
        let info = try XCTUnwrap(try handle.headCommit())
        XCTAssertEqual(info.oid, amended)
        XCTAssertEqual(info.parents, [seedOid], "amend keeps the same parents")
        XCTAssertEqual(info.author, beforeInfo.author)
        XCTAssertEqual(info.authorTime, beforeInfo.authorTime, "author timestamp preserved")
        XCTAssertEqual(info.treeOid, beforeInfo.treeOid, "reword-only amend keeps the tree")
        XCTAssertEqual(info.message, "second (reworded)\n")
        XCTAssertEqual(repo.gitOut(["rev-list", "--count", "HEAD"]), "2")
        XCTAssertEqual(log1(repo, "%s"), "second (reworded)")
    }

    // core/crates/git/tests/commit.rs::amend_with_staged_changes_updates_tree_and_keeps_message
    func testAmendWithStagedChangesUpdatesTreeAndKeepsMessage() throws {
        let repo = seededRepo()
        let seedOid = try XCTUnwrap(try repo.open().headOid)
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        _ = try handle.commit(optionsWithMessage("second"))
        repo.write("tracked.txt", "three\n")
        try handle.stageFile("tracked.txt")
        let amended = try handle.amend(CommitOptions())
        let info = try handle.commitInfo(amended)
        XCTAssertEqual(info.parents, [seedOid])
        XCTAssertEqual(info.message, "second\n", "no message option keeps old message")
        XCTAssertEqual(repo.gitOut(["show", "HEAD:tracked.txt"]), "three")
        XCTAssertTrue(try handle.status().isEmpty, "amended tree matches index and worktree")
    }

    // core/crates/git/tests/commit.rs::amend_root_commit_works
    func testAmendRootCommitWorks() throws {
        let repo = TestRepo()
        repo.write("tracked.txt", "one\n")
        repo.commitAll("root")
        let rootOid = try XCTUnwrap(try repo.open().headOid)
        repo.write("tracked.txt", "one v2\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let amended = try handle.amend(optionsWithMessage("root (amended)"))
        XCTAssertNotEqual(amended, rootOid)
        let info = try XCTUnwrap(try handle.headCommit())
        XCTAssertTrue(info.parents.isEmpty)
        XCTAssertEqual(repo.gitOut(["rev-list", "--count", "HEAD"]), "1")
        XCTAssertEqual(repo.gitOut(["show", "HEAD:tracked.txt"]), "one v2")
    }

    // core/crates/git/tests/commit.rs::amend_preserves_original_author_when_config_changed
    func testAmendPreservesOriginalAuthorWhenConfigChanged() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        _ = try handle.commit(optionsWithMessage("second"))
        let before = try XCTUnwrap(try handle.headCommit())
        repo.gitOk(["config", "user.name", "Someone Else"])
        repo.gitOk(["config", "user.email", "else@example.com"])
        let reopened = try repo.open()
        _ = try reopened.amend(optionsWithMessage("second v2"))
        let info = try XCTUnwrap(try reopened.headCommit())
        XCTAssertEqual(info.author, before.author, "author is the original commit's")
        XCTAssertEqual(info.authorTime, before.authorTime)
        XCTAssertEqual(info.committer, Identity("Someone Else", "else@example.com"))
    }

    // core/crates/git/tests/commit.rs::amend_author_override_keeps_author_timestamp
    func testAmendAuthorOverrideKeepsAuthorTimestamp() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        _ = try handle.commit(optionsWithMessage("second"))
        let before = try XCTUnwrap(try handle.headCommit())
        let options = CommitOptions(author: Identity("New Author", "new@example.com"))
        _ = try handle.amend(options)
        let info = try XCTUnwrap(try handle.headCommit())
        XCTAssertEqual(info.author, Identity("New Author", "new@example.com"))
        XCTAssertEqual(info.authorTime, before.authorTime)
        XCTAssertEqual(info.message, before.message)
    }

    // core/crates/git/tests/commit.rs::amend_without_head_commit_errors
    func testAmendWithoutHeadCommitErrors() throws {
        let repo = TestRepo()
        repo.write("new.txt", "x\n")
        let handle = try repo.open()
        try handle.stageFile("new.txt")
        XCTAssertThrowsError(try handle.amend(optionsWithMessage("nope"))) { e in
            XCTAssertEqual(e as? GitError, .noHeadCommit)
        }
    }

    // core/crates/git/tests/commit.rs::commit_with_unmerged_entries_errors
    func testCommitWithUnmergedEntriesErrors() throws {
        let repo = seededRepo()
        repo.gitOk(["checkout", "-b", "feature"])
        repo.write("tracked.txt", "feature\n")
        repo.gitOk(["commit", "-am", "feature change"])
        repo.gitOk(["checkout", "main"])
        repo.write("tracked.txt", "main\n")
        repo.gitOk(["commit", "-am", "main change"])
        let merged = repo.git(["merge", "feature"]).0
        XCTAssertFalse(merged, "merge must conflict")
        XCTAssertThrowsError(try repo.open().commit(optionsWithMessage("resolve later"))) { e in
            guard case GitError.unmergedEntries = e else {
                return XCTFail("expected UnmergedEntries, got \(e)")
            }
        }
    }

    // core/crates/git/tests/commit.rs::nested_paths_produce_the_correct_tree
    func testNestedPathsProduceTheCorrectTree() throws {
        let repo = TestRepo()
        repo.write("a/b/c.txt", "deep\n")
        repo.write("a/d.txt", "mid\n")
        repo.write("top.txt", "top\n")
        let handle = try repo.open()
        try handle.stageFiles(["a/b/c.txt", "a/d.txt", "top.txt"])
        _ = try handle.commit(optionsWithMessage("nested"))
        XCTAssertEqual(
            repo.gitOut(["ls-tree", "-r", "--name-only", "HEAD"]),
            "a/b/c.txt\na/d.txt\ntop.txt")
        XCTAssertEqual(repo.gitOut(["show", "HEAD:a/b/c.txt"]), "deep")
        repo.write("a/b/c.txt", "deeper\n")
        try handle.stageFile("a/b/c.txt")
        _ = try handle.commit(optionsWithMessage("nested v2"))
        XCTAssertEqual(repo.gitOut(["show", "HEAD:a/b/c.txt"]), "deeper")
        XCTAssertEqual(repo.gitOut(["show", "HEAD:a/d.txt"]), "mid")
        XCTAssertEqual(repo.gitOut(["show", "HEAD:top.txt"]), "top")
    }

    // core/crates/git/tests/commit.rs::detached_head_commit_advances_head_not_branch
    func testDetachedHeadCommitAdvancesHeadNotBranch() throws {
        let repo = seededRepo()
        let seedOid = try XCTUnwrap(try repo.open().headOid)
        repo.write("tracked.txt", "two\n")
        repo.commitAll("second")
        let branchTip = try XCTUnwrap(try repo.open().headOid)
        repo.gitOk(["checkout", "--detach", seedOid])
        repo.write("tracked.txt", "detached work\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let oid = try handle.commit(optionsWithMessage("detached commit"))
        XCTAssertEqual(try repo.open().headOid, oid)
        XCTAssertEqual(repo.gitOut(["rev-parse", "main"]), branchTip, "branch untouched")
        let info = try handle.commitInfo(oid)
        XCTAssertEqual(info.parents, [seedOid])
    }

    // core/crates/git/tests/commit.rs::hooks_are_documented_unsupported_and_not_run
    func testHooksAreDocumentedUnsupportedAndNotRun() throws {
        let repo = seededRepo()
        let hook = repo.dir + "/.git/hooks/pre-commit"
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: hook))
        _ = chmodPath(hook, 0o755)
        repo.write("tracked.txt", "two\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        let oid = try handle.commit(optionsWithMessage("hook would fail"))
        XCTAssertEqual(try repo.open().headOid, oid)
    }

    // core/crates/git/tests/commit.rs::commit_info_rejects_bad_oids
    func testCommitInfoRejectsBadOids() throws {
        let repo = seededRepo()
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.commitInfo("not-hex"))
        XCTAssertThrowsError(try handle.commitInfo("zzzz"))
    }
}
