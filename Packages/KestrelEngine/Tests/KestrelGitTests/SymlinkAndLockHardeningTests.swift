import Darwin
import Foundation
import XCTest

@testable import KestrelGit

/// Adversarial hardening: symlinked ref parents/finals, HEAD, packed-refs,
/// FETCH_HEAD, remote HEAD, checkout destinations, loose-object shards,
/// stale-vs-live lock ownership, and partial checkout rollback.
final class SymlinkAndLockHardeningTests: XCTestCase {
    private var cleanupPaths: [String] = []

    override func tearDownWithError() throws {
        for path in cleanupPaths.reversed() {
            try? FileManager.default.removeItem(atPath: path)
        }
        cleanupPaths = []
    }

    private func makeOutside(_ label: String) throws -> String {
        let dir = makeTempDir("outside-\(label)")
        cleanupPaths.append(dir)
        return dir
    }

    private func writeOutside(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func readOutside(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    private func makeSymlink(_ link: String, to target: String) throws {
        try? FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    }

    private func createLock(_ path: String, ownerPid: Int32?) throws {
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: path))
        if let ownerPid {
            setLockOwnerPid(path, pid: ownerPid)
        }
    }

    private let deadPid: Int32 = 999_999_999

    func testDeadAndLivePidClassification() {
        XCTAssertFalse(isProcessAlive(deadPid))
        XCTAssertTrue(isProcessAlive(getpid()))
        XCTAssertFalse(isProcessAlive(0))
        XCTAssertFalse(isProcessAlive(-1))
    }

    // MARK: - Ref writes / symlinked parents and finals

    func testSymlinkedRefParentAndRefFinalRefusedOutsideUntouched() throws {
        let repo = TestRepo(label: "symlink-ref")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        let head = try XCTUnwrap(try handle.headCommitOid())
        let outside = try makeOutside("refs")

        // Parent directory inside refs/ is a symlink pointing outside .git.
        let topicDir = repo.dir + "/.git/refs/heads/topic"
        try FileManager.default.createDirectory(
            atPath: topicDir, withIntermediateDirectories: true)
        try FileManager.default.removeItem(atPath: topicDir)
        try makeSymlink(topicDir, to: outside)

        XCTAssertThrowsError(
            try handle.writeRefFile("refs/heads/topic/main", hex: head)
        ) { error in
            guard case GitError.invalidRefName(let message) = error else {
                return XCTFail("expected invalidRefName, got \(error)")
            }
            XCTAssertTrue(message.contains("symlink"), message)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outside + "/main"),
            "must never create refs outside .git through a symlinked parent")
        XCTAssertThrowsError(try handle.createBranch("topic/feature"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/feature"))

        // Final ref component is a symlink to an outside file.
        let outsideTarget = outside + "/target"
        try writeOutside(outsideTarget, "untouched\n")
        let linkRef = repo.dir + "/.git/refs/heads/linkref"
        try makeSymlink(linkRef, to: outsideTarget)
        XCTAssertThrowsError(try handle.writeRefFile("refs/heads/linkref", hex: head)) {
            error in
            guard case GitError.invalidRefName(let message) = error else {
                return XCTFail("expected invalidRefName, got \(error)")
            }
            XCTAssertTrue(message.contains("symlinked ref"), message)
        }
        XCTAssertEqual(try readOutside(outsideTarget), "untouched\n")
        var st = stat()
        XCTAssertEqual(lstat(linkRef, &st), 0)
        XCTAssertEqual(UInt32(st.st_mode) & 0o170000, 0o120000, "symlink must remain a symlink")
    }

    // MARK: - HEAD / packed-refs / FETCH_HEAD symlinks

    func testSymlinkedHeadRefusedForCommitAndCheckout() throws {
        let repo = TestRepo(label: "symlink-head")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        let outside = try makeOutside("head")
        let outsideHead = outside + "/HEAD"
        try writeOutside(outsideHead, "ref: refs/heads/main\n")

        let headPath = repo.dir + "/.git/HEAD"
        try makeSymlink(headPath, to: outsideHead)
        repo.write("a.txt", "two\n")
        XCTAssertNoThrow(try handle.stageFile("a.txt"))
        XCTAssertThrowsError(try handle.writeHeadFile(Array("ref: refs/heads/main\n".utf8))) {
            error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("symlinked HEAD"), message)
        }

        XCTAssertThrowsError(try handle.commit(CommitOptions(message: "blocked"))) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("symlinked HEAD"), message)
        }
        XCTAssertEqual(try readOutside(outsideHead), "ref: refs/heads/main\n")
        var st = stat()
        XCTAssertEqual(lstat(headPath, &st), 0)
        XCTAssertEqual(UInt32(st.st_mode) & 0o170000, 0o120000)

        // Checkout also refuses to proceed with a symlinked HEAD and leaves
        // the worktree/index/outside target untouched.
        let indexBefore = try Data(contentsOf: URL(fileURLWithPath: repo.dir + "/.git/index"))
        XCTAssertThrowsError(try handle.checkoutBranch("main"))
        XCTAssertEqual(try readOutside(outsideHead), "ref: refs/heads/main\n")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: repo.dir + "/.git/index")),
            indexBefore)
        let contentAfter = try String(
            contentsOfFile: repo.dir + "/a.txt", encoding: .utf8)
        XCTAssertEqual(contentAfter, "two\n")
    }

    func testSymlinkedPackedRefsIgnoredOnReadRefusedOnWrite() throws {
        let repo = TestRepo(label: "symlink-packed")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        _ = try handle.createBranch("packed")
        repo.gitOk(["pack-refs", "--all"])
        XCTAssertNotNil(handle.packedRefs()["refs/heads/packed"])
        let packedTip = try XCTUnwrap(handle.resolveRef("refs/heads/packed"))

        let outside = try makeOutside("packed")
        let outsidePacked = outside + "/packed-refs"
        let original = try String(
            contentsOfFile: repo.dir + "/.git/packed-refs", encoding: .utf8)
        try writeOutside(outsidePacked, original)
        try makeSymlink(repo.dir + "/.git/packed-refs", to: outsidePacked)

        XCTAssertTrue(handle.packedRefs().isEmpty, "symlinked packed-refs is not trusted on read")
        XCTAssertThrowsError(try handle.rewritePackedRefsRemoving("refs/heads/packed")) {
            error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("symlinked packed-refs"), message)
        }
        XCTAssertEqual(try readOutside(outsidePacked), original)

        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/heads/packed", oldOid: packedTip, newOid: GitHash.zeroOid())
            ])
        ) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("symlinked packed-refs"), message)
        }
        XCTAssertEqual(try readOutside(outsidePacked), original)
    }

    private func makeLocalRemoteFixture() throws -> (remote: TestRepo, source: TestRepo) {
        let bare = TestRepo(label: "hardening-bare", bare: true)
        let source = TestRepo(label: "hardening-source")
        source.write("a.txt", "one\n")
        source.commitAll("one")
        source.gitOk(["remote", "add", "origin", bare.dir])
        source.gitOk(["push", "origin", "main"])
        return (bare, source)
    }

    func testSymlinkedFetchHeadAndRemoteHeadRefusedOutsideUntouched() throws {
        let fixture = try makeLocalRemoteFixture()
        let remoteOid = try XCTUnwrap(fixture.source.open().resolveRef("refs/heads/main"))

        // FETCH_HEAD symlink.
        let local = TestRepo(label: "fetch-head-local")
        local.gitOk(["remote", "add", "origin", fixture.remote.dir])
        let localHandle = try Repository.open(
            local.dir, remoteTransport: LocalRemoteTransport())
        try localHandle.fetch(
            remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        let outside = try makeOutside("fetch")
        let outsideFetchHead = outside + "/FETCH_HEAD"
        try writeOutside(outsideFetchHead, "untouched\n")
        try makeSymlink(local.dir + "/.git/FETCH_HEAD", to: outsideFetchHead)

        XCTAssertThrowsError(
            try localHandle.fetch(
                remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("symlinked FETCH_HEAD"), message)
        }
        XCTAssertEqual(try readOutside(outsideFetchHead), "untouched\n")
        var st = stat()
        XCTAssertEqual(lstat(local.dir + "/.git/FETCH_HEAD", &st), 0)
        XCTAssertEqual(UInt32(st.st_mode) & 0o170000, 0o120000)
        XCTAssertEqual(localHandle.resolveRef("refs/remotes/origin/main"), remoteOid)

        // Remote-tracking HEAD symlink.
        let local2 = TestRepo(label: "remote-head-local")
        local2.gitOk(["remote", "add", "origin", fixture.remote.dir])
        let handle2 = try Repository.open(
            local2.dir, remoteTransport: LocalRemoteTransport())
        try handle2.fetch(
            remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        let outsideRemoteHead = outside + "/remote-HEAD"
        try writeOutside(outsideRemoteHead, "untouched-remote\n")
        let remoteHeadPath = local2.dir + "/.git/refs/remotes/origin/HEAD"
        try makeSymlink(remoteHeadPath, to: outsideRemoteHead)
        // Advance the remote so the fetch has a ref update to attempt.
        fixture.source.write("a.txt", "two\n")
        fixture.source.commitAll("two")
        fixture.source.gitOk(["push", "origin", "main"])

        XCTAssertThrowsError(
            try handle2.fetch(
                remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("symlinked refs/remotes/origin/HEAD"), message)
        }
        XCTAssertEqual(try readOutside(outsideRemoteHead), "untouched-remote\n")
        // Side-effect prepare fails before refs commit: origin/main stays old.
        XCTAssertEqual(handle2.resolveRef("refs/remotes/origin/main"), remoteOid)
    }

    // MARK: - Symlinks at checkout / discard / stage destinations

    func testStageAndCheckoutNeverWriteThroughSymlink() throws {
        let repo = TestRepo(label: "symlink-worktree")
        repo.write("a.txt", "main\n")
        repo.commitAll("main")
        let handle = try repo.open()
        let outside = try makeOutside("worktree")
        let outsideFile = outside + "/secret.txt"
        try writeOutside(outsideFile, "outside\n")

        // Staging a symlink records the link target, not the target content,
        // and never touches the outside file.
        let aPath = repo.dir + "/a.txt"
        try makeSymlink(aPath, to: outsideFile)
        try handle.stageFile("a.txt")
        let index = try handle.loadIndexState()
        let entry = try XCTUnwrap(index.entry(forPath: "a.txt"))
        XCTAssertEqual(entry.mode, 0o120000)
        let blob = try handle.objectStore.readBlob(entry.oidHex)
        XCTAssertEqual(String(decoding: blob, as: UTF8.self), outsideFile)
        XCTAssertEqual(try readOutside(outsideFile), "outside\n")
        XCTAssertThrowsError(try handle.discardFile("a.txt", confirmed: true)) { error in
            guard case GitError.invalidPath = error else {
                return XCTFail("expected invalidPath for symlink discard, got \(error)")
            }
        }
        XCTAssertEqual(try readOutside(outsideFile), "outside\n")

        // Checkout to a branch that changes the symlinked destination is
        // refused as a conflict; outside file and symlink stay untouched.
        let repo2 = TestRepo(label: "symlink-checkout")
        repo2.write("a.txt", "main\n")
        repo2.commitAll("main")
        let handle2 = try repo2.open()
        _ = try handle2.createBranch("other")
        try handle2.checkoutBranch("other")
        repo2.write("a.txt", "other\n")
        try handle2.stageFile("a.txt")
        _ = try handle2.commit(CommitOptions(message: "other"))
        try handle2.checkoutBranch("main")
        let outside2 = outside + "/checkout-target.txt"
        try writeOutside(outside2, "keep-me\n")
        try makeSymlink(repo2.dir + "/a.txt", to: outside2)

        XCTAssertThrowsError(try handle2.checkoutBranch("other")) { error in
            guard case GitError.checkoutConflict(let paths) = error else {
                return XCTFail("expected checkoutConflict, got \(error)")
            }
            XCTAssertEqual(paths, ["a.txt"])
        }
        XCTAssertEqual(try readOutside(outside2), "keep-me\n")
        var st = stat()
        XCTAssertEqual(lstat(repo2.dir + "/a.txt", &st), 0)
        XCTAssertEqual(UInt32(st.st_mode) & 0o170000, 0o120000)
        XCTAssertEqual(handle2.branchName, "main")
    }

    // MARK: - Loose object shard symlink

    func testSymlinkedObjectShardRefusedOutsideUntouched() throws {
        let repo = TestRepo(label: "symlink-objects")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        let outside = try makeOutside("objects")
        let content = Array("outside object bytes\n".utf8)
        let oid = GitHash.blobID(for: content)
        let shard = String(oid.prefix(2))
        let rest = String(oid.dropFirst(2))
        let shardPath = repo.dir + "/.git/objects/" + shard
        try? FileManager.default.removeItem(atPath: shardPath)
        try makeSymlink(shardPath, to: outside)

        XCTAssertThrowsError(try handle.writeBlob(content)) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("objects shard"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/" + rest))
    }

    // MARK: - Lock staleness policy

    func testIndexLockPolicyPreservesLiveAndForeignReclaimsDead() throws {
        let repo = TestRepo(label: "index-lock")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        let lockPath = repo.dir + "/.git/index.lock"
        let outside = try makeOutside("index-lock")

        // Foreign lock (no Kestrel owner xattr): always preserved.
        try createLock(lockPath, ownerPid: nil)
        XCTAssertThrowsError(try handle.stageFile("a.txt")) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("index.lock is held"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath))
        try FileManager.default.removeItem(atPath: lockPath)

        // Live PID lock: preserved, operation refused.
        try createLock(lockPath, ownerPid: getpid())
        XCTAssertThrowsError(try handle.stageFile("a.txt")) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("index.lock is held"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath))
        try FileManager.default.removeItem(atPath: lockPath)

        // Symlinked lock: never deleted, outside file untouched.
        let outsideLock = outside + "/index-lock-target"
        try writeOutside(outsideLock, "outside-lock\n")
        try makeSymlink(lockPath, to: outsideLock)
        XCTAssertThrowsError(try handle.stageFile("a.txt"))
        var st = stat()
        XCTAssertEqual(lstat(lockPath, &st), 0)
        XCTAssertEqual(UInt32(st.st_mode) & 0o170000, 0o120000)
        XCTAssertEqual(try readOutside(outsideLock), "outside-lock\n")
        try FileManager.default.removeItem(atPath: lockPath)

        // Proven-stale lock (Kestrel xattr + dead PID) is reclaimed and the
        // write succeeds.
        try createLock(lockPath, ownerPid: deadPid)
        XCTAssertNoThrow(try handle.stageFile("a.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockPath))
        XCTAssertEqual(
            try handle.loadIndexState().entry(forPath: "a.txt")?.mode, 0o100644)
    }

    func testRefAndPackedRefsLockPolicy() throws {
        let repo = TestRepo(label: "ref-lock")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        let head = try XCTUnwrap(try handle.headCommitOid())
        let outside = try makeOutside("ref-lock")

        func addLockedRef() throws {
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/heads/locked-test", oldOid: nil, newOid: head,
                    reflogMessage: nil)
            ])
        }

        let refLock = repo.dir + "/.git/refs/heads/locked-test.lock"
        try createLock(refLock, ownerPid: nil)
        XCTAssertThrowsError(try addLockedRef()) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("is locked"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: refLock))
        try FileManager.default.removeItem(atPath: refLock)

        // Live owner preserved.
        try createLock(refLock, ownerPid: getpid())
        XCTAssertThrowsError(try addLockedRef())
        XCTAssertTrue(FileManager.default.fileExists(atPath: refLock))
        try FileManager.default.removeItem(atPath: refLock)

        // Symlinked ref lock preserved and outside untouched.
        let outsideLock = outside + "/ref-lock-target"
        try writeOutside(outsideLock, "outside\n")
        try makeSymlink(refLock, to: outsideLock)
        XCTAssertThrowsError(try addLockedRef())
        XCTAssertEqual(try readOutside(outsideLock), "outside\n")
        try FileManager.default.removeItem(atPath: refLock)

        // Dead-owner lock reclaimed.
        try createLock(refLock, ownerPid: deadPid)
        XCTAssertNoThrow(try addLockedRef())
        XCTAssertFalse(FileManager.default.fileExists(atPath: refLock))
        XCTAssertEqual(handle.resolveRef("refs/heads/locked-test"), head)

        // packed-refs.lock follows the same policy for deletions.
        repo.gitOk(["pack-refs", "--all"])
        let refTip = try XCTUnwrap(handle.resolveRef("refs/heads/locked-test"))
        let packedLock = repo.dir + "/.git/packed-refs.lock"
        try createLock(packedLock, ownerPid: getpid())
        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/heads/locked-test", oldOid: refTip,
                    newOid: GitHash.zeroOid())
            ])
        ) { error in
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertTrue(message.contains("packed-refs is locked"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: packedLock))
        // Switch the same lock file to a dead owner: reclaimed, deletion lands.
        setLockOwnerPid(packedLock, pid: deadPid)
        XCTAssertNoThrow(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/heads/locked-test", oldOid: refTip,
                    newOid: GitHash.zeroOid())
            ]))
        XCTAssertNil(handle.resolveRef("refs/heads/locked-test"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: packedLock))
    }

    // MARK: - Partial checkout rollback

    func testPartialCheckoutFailureRestoresWorktreeIndexAndHead() throws {
        let root = makeTempDir("checkout-rollback")
        cleanupPaths.append(root)
        for dir in [".git/objects/info", ".git/objects/pack", ".git/refs/heads", ".git/refs/tags"] {
            try FileManager.default.createDirectory(
                atPath: root + "/" + dir, withIntermediateDirectories: true)
        }
        try Data("ref: refs/heads/main\n".utf8).write(
            to: URL(fileURLWithPath: root + "/.git/HEAD"))
        let config = """
            [core]
            \trepositoryformatversion = 0
            \tfilemode = true
            \tbare = false
            [user]
            \tname = Rollback
            \temail = rollback@example.com

            """
        try Data(config.utf8).write(to: URL(fileURLWithPath: root + "/.git/config"))
        let repo = try Repository.open(root)
        try Data("a1\n".utf8).write(to: URL(fileURLWithPath: root + "/a.txt"))
        try Data("b1\n".utf8).write(to: URL(fileURLWithPath: root + "/b.txt"))
        try repo.stageFile("a.txt")
        try repo.stageFile("b.txt")
        let mainCommit = try repo.commit(CommitOptions(message: "main"))
        let mainTree = try repo.commitInfo(mainCommit).treeOid
        let indexBefore = try Data(contentsOf: URL(fileURLWithPath: root + "/.git/index"))
        let mainTip = try XCTUnwrap(try repo.resolveRef("refs/heads/main"))

        // Build `other` with changed a.txt/b.txt and a new nested file z/deep.txt.
        _ = try repo.createBranch("other")
        try repo.checkoutBranch("other")
        try Data("a2\n".utf8).write(to: URL(fileURLWithPath: root + "/a.txt"))
        try Data("b2\n".utf8).write(to: URL(fileURLWithPath: root + "/b.txt"))
        try repo.stageFile("a.txt")
        try repo.stageFile("b.txt")
        let otherCommit = try repo.commit(CommitOptions(message: "other"))
        let otherTree = try repo.commitInfo(otherCommit).treeOid
        try repo.checkoutBranch("main")
        XCTAssertEqual(try repo.resolveRef("refs/heads/main"), mainTip)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: root + "/.git/index")), indexBefore)

        // Rewrite `other` tree to include z/deep.txt by committing on a fresh
        // branch from main (no git CLI needed).
        _ = try repo.createBranch("other2")
        try repo.checkoutBranch("other2")
        try Data("a2\n".utf8).write(to: URL(fileURLWithPath: root + "/a.txt"))
        try Data("b2\n".utf8).write(to: URL(fileURLWithPath: root + "/b.txt"))
        try FileManager.default.createDirectory(
            atPath: root + "/z", withIntermediateDirectories: true)
        try Data("deep\n".utf8).write(to: URL(fileURLWithPath: root + "/z/deep.txt"))
        try repo.stageFile("a.txt")
        try repo.stageFile("b.txt")
        try repo.stageFile("z/deep.txt")
        _ = try repo.commit(CommitOptions(message: "other2"))
        try repo.checkoutBranch("main")
        XCTAssertEqual(try repo.branchName, "main")
        XCTAssertEqual(try repo.resolveRef("refs/heads/main"), mainTip)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: root + "/.git/index")), indexBefore)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: root + "/a.txt")), Data("a1\n".utf8))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: root + "/b.txt")), Data("b1\n".utf8))

        // Create z as read-only empty directory so writing z/deep.txt fails
        // after a.txt and b.txt have already been rewritten.
        let zPath = root + "/z"
        if FileManager.default.fileExists(atPath: zPath) {
            try FileManager.default.removeItem(atPath: zPath)
        }
        try FileManager.default.createDirectory(atPath: zPath, withIntermediateDirectories: false)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: zPath)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: zPath)
        }

        XCTAssertThrowsError(try repo.checkoutBranch("other2")) { error in
            // The checkout failure must not leave partial worktree/index changes.
            let message = (error as? GitError)?.description ?? "\(error)"
            XCTAssertFalse(message.contains("rollback failed"), message)
        }

        XCTAssertEqual(try repo.branchName, "main")
        XCTAssertEqual(try repo.resolveRef("refs/heads/main"), mainTip)
        XCTAssertEqual(
            try String(contentsOfFile: root + "/a.txt", encoding: .utf8), "a1\n")
        XCTAssertEqual(
            try String(contentsOfFile: root + "/b.txt", encoding: .utf8), "b1\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/z/deep.txt"))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: root + "/.git/index")), indexBefore)
        // Sanity: the other branches' trees were actually distinct.
        XCTAssertNotEqual(mainTree, otherTree)
        XCTAssertNotEqual(try repo.resolveRef("refs/heads/other2"), mainTip)
        XCTAssertEqual(try repo.status().count, 0)
    }
}
