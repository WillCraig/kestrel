import XCTest
import Foundation
@testable import KestrelGit

private final class FetchParityCancelSink: ProgressSink, @unchecked Sendable {
    var onEvent: ((ProgressEvent) -> Void)?

    func progress(_ event: ProgressEvent) {
        onEvent?(event)
    }
}

private struct FetchParityFixture {
    let seed: TestRepo
    let bare: TestRepo
    let local: TestRepo
    let first: String
    let second: String
    let featTip: String
    let tagOid: String

    init(label: String) throws {
        seed = TestRepo(label: "\(label)-seed")
        bare = TestRepo(label: "\(label)-bare", bare: true)
        seed.write("a.txt", "one\n")
        seed.commitAll("first")
        first = seed.gitOut(["rev-parse", "HEAD"])
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        seed.gitOk(["checkout", "-b", "feat"])
        seed.write("f.txt", "feat\n")
        seed.commitAll("feat")
        featTip = seed.gitOut(["rev-parse", "HEAD"])
        seed.gitOk(["push", "origin", "feat"])
        seed.gitOk(["checkout", "main"])
        seed.gitOk(["tag", "-a", "v1", "-m", "tag"])
        tagOid = seed.gitOut(["rev-parse", "v1"])
        seed.gitOk(["push", "origin", "v1"])

        local = TestRepo(label: "\(label)-local", initialize: false)
        local.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, local.dir])
        local.configure()
        // Use the built-in default refspecs (heads + tags) for named-remote
        // coverage of both branch and tag FETCH_HEAD lines.
        local.gitOk(["config", "--unset-all", "remote.origin.fetch"])

        seed.write("b.txt", "two\n")
        seed.commitAll("second")
        second = seed.gitOut(["rev-parse", "HEAD"])
        seed.gitOk(["push", "origin", "main"])
    }

    func advance(file: String = "c.txt", contents: String = "three\n", message: String = "third") -> String {
        seed.write(file, contents)
        seed.commitAll(message)
        seed.gitOk(["push", "origin", "main"])
        return seed.gitOut(["rev-parse", "HEAD"])
    }

    func removeLocalLogs() {
        try? FileManager.default.removeItem(atPath: local.dir + "/.git/logs")
    }

    func logPath(_ ref: String) -> String {
        local.dir + "/.git/logs/" + ref
    }

    func readLog(_ ref: String) -> String {
        (try? String(contentsOfFile: logPath(ref), encoding: .utf8)) ?? ""
    }

    func logLines(_ ref: String) -> [String] {
        readLog(ref).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    func fetchHead() -> String {
        (try? String(contentsOfFile: local.dir + "/.git/FETCH_HEAD", encoding: .utf8)) ?? ""
    }
}

final class FetchParityTests: XCTestCase {
    func testFETCH_HEADRemoteHeadAndReflogsAfterLocalFetch() throws {
        let fixture = try FetchParityFixture(label: "parity-local-sideeffects")
        fixture.removeLocalLogs()
        // Clone already had origin/feat and tag v1; delete them locally so
        // the first fetch exercises creation reflogs/FETCH_HEAD entries.
        fixture.local.gitOk(["update-ref", "-d", "refs/remotes/origin/feat"])
        fixture.local.gitOk(["tag", "-d", "v1"])
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())

        let outcome = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertFalse(outcome.refs.isEmpty)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/feat"), fixture.featTip)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)

        let display = displayRemoteURL(fixture.bare.dir)
        let expected = "\(fixture.second)\t\tbranch 'main' of \(display)\n"
            + "\(fixture.featTip)\tnot-for-merge\tbranch 'feat' of \(display)\n"
            + "\(fixture.tagOid)\tnot-for-merge\ttag 'v1' of \(display)\n"
        XCTAssertEqual(fixture.fetchHead(), expected)

        let remoteHead = fixture.local.dir + "/.git/refs/remotes/origin/HEAD"
        XCTAssertEqual(
            try String(contentsOfFile: remoteHead, encoding: .utf8),
            "ref: refs/remotes/origin/main\n")

        let mainLog = fixture.logLines("refs/remotes/origin/main")
        XCTAssertEqual(mainLog.count, 1)
        XCTAssertTrue(mainLog[0].hasPrefix("\(fixture.first) \(fixture.second) "), mainLog[0])
        XCTAssertTrue(mainLog[0].contains("\tfetch origin: fast-forward"), mainLog[0])
        let featLog = fixture.logLines("refs/remotes/origin/feat")
        XCTAssertEqual(featLog.count, 1)
        XCTAssertTrue(
            featLog[0].hasPrefix("\(GitHash.zeroOid()) \(fixture.featTip) "), featLog[0])
        XCTAssertTrue(featLog[0].contains("\tfetch origin: storing head"), featLog[0])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.logPath("refs/tags/v1")))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.logPath("refs/heads/main")))

        // Up-to-date fetch still rewrites FETCH_HEAD, but appends no ref reflog.
        let again = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(again.refs.isEmpty)
        XCTAssertEqual(fixture.fetchHead(), expected)
        XCTAssertEqual(fixture.logLines("refs/remotes/origin/main").count, 1)
        XCTAssertEqual(
            try String(contentsOfFile: remoteHead, encoding: .utf8),
            "ref: refs/remotes/origin/main\n")

        // core.logAllRefUpdates=false with no existing reflogs suppresses them.
        fixture.removeLocalLogs()
        fixture.local.gitOk(["config", "core.logAllRefUpdates", "false"])
        let third = fixture.advance()
        _ = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(fixture.fetchHead().contains(third))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.logPath("refs/remotes/origin/main")))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.logPath("refs/remotes/origin/HEAD")))

        // An existing reflog is still appended to even when the config is false.
        let existing = fixture.logPath("refs/remotes/origin/main")
        try FileManager.default.createDirectory(
            atPath: (existing as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try Data("marker line\n".utf8).write(to: URL(fileURLWithPath: existing))
        let fourth = fixture.advance(file: "d.txt", contents: "four\n", message: "fourth")
        _ = try repo.fetch(remote: .named("origin"), options: options)
        let appended = fixture.readLog("refs/remotes/origin/main")
        XCTAssertTrue(appended.hasPrefix("marker line\n"), appended)
        XCTAssertTrue(appended.contains("\(third) \(fourth) "), appended)
        XCTAssertTrue(appended.contains("\tfetch origin: fast-forward"), appended)
    }

    func testFETCH_HEADMergeMarkingDetachedAndConfigBranchMerge() throws {
        let fixture = try FetchParityFixture(label: "parity-local-merge")
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())

        // branch.<current>.merge selects the remote branch marked for merge.
        fixture.local.gitOk(["config", "branch.main.merge", "refs/heads/feat"])
        _ = try repo.fetch(remote: .named("origin"), options: options)
        let lines = fixture.fetchHead().split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix(fixture.featTip + "\t\t"), lines[0])
        XCTAssertTrue(lines[0].contains("branch 'feat' of"), lines[0])
        XCTAssertTrue(lines[1].contains("\(fixture.second)\tnot-for-merge\t"), lines[1])
        XCTAssertTrue(lines[2].contains("tag 'v1' of"), lines[2])

        // Detached HEAD marks every fetched ref not-for-merge.
        fixture.local.gitOk(["checkout", "--detach"])
        try FileManager.default.removeItem(
            atPath: fixture.local.dir + "/.git/refs/remotes/origin/HEAD")
        _ = try repo.fetch(remote: .named("origin"), options: options)
        let detached = fixture.fetchHead().split(separator: "\n").map(String.init)
        XCTAssertEqual(detached.count, 3)
        for line in detached {
            XCTAssertTrue(line.contains("\tnot-for-merge\t"), line)
        }
        // Fetching an ad-hoc URL does not create a remote-tracking HEAD.
        try FileManager.default.removeItem(
            atPath: fixture.local.dir + "/.git/refs/remotes/origin/HEAD")
        _ = try repo.fetch(remote: .url(fixture.bare.dir), options: options)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.local.dir + "/.git/refs/remotes/origin/HEAD"))
        for line in fixture.fetchHead().split(separator: "\n").map(String.init) {
            XCTAssertTrue(line.contains("\tnot-for-merge\t"), line)
        }
    }

    func testFETCH_HEADFailureCancellationAndSymlinkSafety() throws {
        let fixture = try FetchParityFixture(label: "parity-local-failure")
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let fetchHeadPath = fixture.local.dir + "/.git/FETCH_HEAD"
        try Data("OLD-FETCH-HEAD\n".utf8).write(
            to: URL(fileURLWithPath: fetchHeadPath))

        // Ref transaction failure (lock) leaves FETCH_HEAD, refs and temp files clean.
        let lockPath = fixture.local.dir + "/.git/refs/remotes/origin/main.lock"
        try FileManager.default.createDirectory(
            atPath: (lockPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lockPath))
        XCTAssertThrowsError(
            try repo.fetch(remote: .named("origin"), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("locked"), message)
        }
        XCTAssertEqual(try String(contentsOfFile: fetchHeadPath, encoding: .utf8), "OLD-FETCH-HEAD\n")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.first)
        try FileManager.default.removeItem(atPath: lockPath)

        // Pre-cancelled fetch writes nothing.
        let preCancelled = CancelToken()
        preCancelled.cancel()
        XCTAssertThrowsError(
            try repo.fetch(remote: .named("origin"), options: RemoteOptions(cancel: preCancelled))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertEqual(try String(contentsOfFile: fetchHeadPath, encoding: .utf8), "OLD-FETCH-HEAD\n")

        // Cancellation during handshake writes nothing.
        let sink = FetchParityCancelSink()
        let progressCancel = CancelToken()
        sink.onEvent = { event in
            if event.phase == "handshake" { progressCancel.cancel() }
        }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .named("origin"),
                options: RemoteOptions(progress: sink, cancel: progressCancel))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertEqual(try String(contentsOfFile: fetchHeadPath, encoding: .utf8), "OLD-FETCH-HEAD\n")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.first)

        // Symlinked FETCH_HEAD is refused before any ref or victim write.
        try FileManager.default.removeItem(atPath: fetchHeadPath)
        let victim = fixture.local.dir + "/fetch-head-victim.txt"
        try Data("VICTIM\n".utf8).write(to: URL(fileURLWithPath: victim))
        try FileManager.default.createSymbolicLink(
            atPath: fetchHeadPath, withDestinationPath: victim)
        XCTAssertThrowsError(
            try repo.fetch(remote: .named("origin"), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("symlinked FETCH_HEAD"), message)
        }
        XCTAssertEqual(try String(contentsOfFile: victim, encoding: .utf8), "VICTIM\n")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.first)

        let gitDirEntries = try FileManager.default.contentsOfDirectory(
            atPath: fixture.local.dir + "/.git")
        XCTAssertFalse(gitDirEntries.contains { $0.hasPrefix(".kestrel-git-fetch-tmp") })
    }

    func testRemoteHeadSymrefUpdatesFallbackAndAvoidsWrongTarget() throws {
        let fixture = try FetchParityFixture(label: "parity-local-remote-head")
        fixture.removeLocalLogs()
        let remoteHeadPath = fixture.local.dir + "/.git/refs/remotes/origin/HEAD"
        try? FileManager.default.removeItem(atPath: remoteHeadPath)
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())

        _ = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertEqual(
            try String(contentsOfFile: remoteHeadPath, encoding: .utf8),
            "ref: refs/remotes/origin/main\n")
        let createdLog = fixture.logLines("refs/remotes/origin/HEAD")
        XCTAssertEqual(createdLog.count, 1)
        XCTAssertTrue(
            createdLog[0].hasPrefix("\(GitHash.zeroOid()) \(fixture.second) "), createdLog[0])
        XCTAssertTrue(createdLog[0].contains("fetch origin: updating HEAD"), createdLog[0])

        // Remote HEAD switched to feat: local remote HEAD follows the symref
        // even when no branch refs changed (up-to-date fetch).
        fixture.bare.gitOk(["symbolic-ref", "HEAD", "refs/heads/feat"])
        _ = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertEqual(
            try String(contentsOfFile: remoteHeadPath, encoding: .utf8),
            "ref: refs/remotes/origin/feat\n")
        let switchedLog = fixture.logLines("refs/remotes/origin/HEAD")
        XCTAssertEqual(switchedLog.count, 2)
        XCTAssertTrue(
            switchedLog[1].hasPrefix("\(fixture.second) \(fixture.featTip) "), switchedLog[1])

        // No advertised HEAD symref: fall back to the branch matching HEAD OID.
        fixture.bare.gitOk(["update-ref", "--no-deref", "HEAD", fixture.second])
        _ = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertEqual(
            try String(contentsOfFile: remoteHeadPath, encoding: .utf8),
            "ref: refs/remotes/origin/main\n")

        // A symref to an unadvertised/missing branch must not overwrite HEAD
        // with a wrong target.
        fixture.bare.gitOk(["symbolic-ref", "HEAD", "refs/heads/missing-branch"])
        _ = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertEqual(
            try String(contentsOfFile: remoteHeadPath, encoding: .utf8),
            "ref: refs/remotes/origin/main\n")

        // A symlinked remote HEAD is refused fail-closed without ref updates.
        fixture.bare.gitOk(["symbolic-ref", "HEAD", "refs/heads/feat"])
        let victim = fixture.local.dir + "/remote-head-victim.txt"
        try Data("VICTIM\n".utf8).write(to: URL(fileURLWithPath: victim))
        try FileManager.default.removeItem(atPath: remoteHeadPath)
        try FileManager.default.createSymbolicLink(
            atPath: remoteHeadPath, withDestinationPath: victim)
        fixture.seed.write("z.txt", "z\n")
        fixture.seed.commitAll("fourth")
        fixture.seed.gitOk(["push", "origin", "main"])
        let fourth = fixture.seed.gitOut(["rev-parse", "HEAD"])
        XCTAssertThrowsError(
            try repo.fetch(remote: .named("origin"), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("symlinked"), message)
        }
        XCTAssertEqual(try String(contentsOfFile: victim, encoding: .utf8), "VICTIM\n")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertNotEqual(repo.resolveRef("refs/remotes/origin/main"), fourth)
    }

    func testRefTransactionReflogRulesDeletionAndRollback() throws {
        let repo = TestRepo(label: "parity-ref-txn-reflog")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = repo.gitOut(["rev-parse", "HEAD"])
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let second = repo.gitOut(["rev-parse", "HEAD"])
        try FileManager.default.removeItem(atPath: repo.dir + "/.git/logs")
        let handle = try repo.open()

        try handle.writeRefFile("refs/remotes/origin/main", hex: first)
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(
                localRef: "refs/remotes/origin/main",
                oldOid: first,
                newOid: second,
                reflogMessage: "custom fetch message")
        ])
        let mainLog = repo.dir + "/.git/logs/refs/remotes/origin/main"
        let entry = try String(contentsOfFile: mainLog, encoding: .utf8)
        XCTAssertTrue(entry.hasPrefix("\(first) \(second) "), entry)
        XCTAssertTrue(entry.contains("\tcustom fetch message"), entry)

        // Stale CAS failure writes no reflog entry.
        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/main", oldOid: first, newOid: second)
            ])
        )
        XCTAssertEqual(
            try String(contentsOfFile: mainLog, encoding: .utf8), entry)

        // Late rename failure rolls back earlier refs and writes no reflogs.
        try handle.writeRefFile("refs/remotes/origin/a-ok", hex: first)
        let blocked = repo.dir + "/.git/refs/remotes/origin/z-blocked"
        try FileManager.default.createDirectory(atPath: blocked, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/a-ok",
                    oldOid: first,
                    newOid: second,
                    reflogMessage: "should not log"),
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/z-blocked",
                    oldOid: nil,
                    newOid: second,
                    reflogMessage: "should not log"),
            ])
        )
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/a-ok"), first)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: repo.dir + "/.git/logs/refs/remotes/origin/a-ok"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: repo.dir + "/.git/logs/refs/remotes/origin/z-blocked"))

        // Deletion records an old -> zero entry for the committed deletion.
        try handle.writeRefFile("refs/heads/topic", hex: second)
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(
                localRef: "refs/heads/topic",
                oldOid: second,
                newOid: GitHash.zeroOid(),
                reflogMessage: "delete topic")
        ], reflogMessage: nil)
        XCTAssertNil(handle.resolveRef("refs/heads/topic"))
        let deleteLog = try String(
            contentsOfFile: repo.dir + "/.git/logs/refs/heads/topic", encoding: .utf8)
        XCTAssertTrue(
            deleteLog.contains("\(second) \(GitHash.zeroOid()) "), deleteLog)
        XCTAssertTrue(deleteLog.contains("\tdelete topic"), deleteLog)

        // core.logAllRefUpdates=false suppresses creation but existing logs append.
        repo.gitOk(["config", "core.logAllRefUpdates", "false"])
        try handle.writeRefFile("refs/remotes/origin/quiet", hex: first)
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(
                localRef: "refs/remotes/origin/quiet", oldOid: first, newOid: second)
        ])
        let quietLog = repo.dir + "/.git/logs/refs/remotes/origin/quiet"
        XCTAssertFalse(FileManager.default.fileExists(atPath: quietLog))
        try FileManager.default.createDirectory(
            atPath: (quietLog as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try Data("existing\n".utf8).write(to: URL(fileURLWithPath: quietLog))
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(
                localRef: "refs/remotes/origin/quiet", oldOid: second, newOid: first)
        ])
        let quietText = try String(contentsOfFile: quietLog, encoding: .utf8)
        XCTAssertTrue(quietText.hasPrefix("existing\n"), quietText)
        XCTAssertTrue(quietText.contains("\(second) \(first) "), quietText)
    }

    func testBareReflogDefaultAndLogAllAlwaysRules() throws {
        let seed = TestRepo(label: "parity-bare-rules-seed")
        seed.write("a.txt", "one\n")
        seed.commitAll("first")
        let first = seed.gitOut(["rev-parse", "HEAD"])
        seed.write("a.txt", "two\n")
        seed.commitAll("second")
        let second = seed.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "parity-bare-rules-bare", bare: true)
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        let handle = try Repository.open(bare.dir)

        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(localRef: "refs/heads/one", oldOid: nil, newOid: first)
        ])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: bare.dir + "/logs/refs/heads/one"))

        bare.gitOk(["config", "core.logAllRefUpdates", "true"])
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(localRef: "refs/heads/one", oldOid: first, newOid: second)
        ])
        let logPath = bare.dir + "/logs/refs/heads/one"
        let text = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertTrue(text.contains("\(first) \(second) "), text)

        // Tags are not logged under true, but are under always/existing.
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(localRef: "refs/tags/v1", oldOid: nil, newOid: second)
        ])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: bare.dir + "/logs/refs/tags/v1"))
        bare.gitOk(["config", "core.logAllRefUpdates", "always"])
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(localRef: "refs/tags/v1", oldOid: second, newOid: first)
        ])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: bare.dir + "/logs/refs/tags/v1"))
    }

    func testPullFastForwardWritesBranchAndHEADReflogsAndRollbackLeavesNone() throws {
        let fixture = try FetchParityFixture(label: "parity-pull-reflog")
        fixture.removeLocalLogs()
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let outcome = try repo.pull(remote: .named("origin"), options: options)
        XCTAssertEqual(
            outcome, .fastForwarded(branch: "main", from: fixture.first, to: fixture.second))
        XCTAssertEqual(repo.headOid, fixture.second)

        let branchLog = fixture.logLines("refs/heads/main")
        XCTAssertEqual(branchLog.count, 1)
        XCTAssertTrue(branchLog[0].hasPrefix("\(fixture.first) \(fixture.second) "), branchLog[0])
        XCTAssertTrue(branchLog[0].contains("\tpull: fast-forward"), branchLog[0])
        let headLog = fixture.logLines("HEAD")
        XCTAssertEqual(headLog.count, 1)
        XCTAssertTrue(headLog[0].hasPrefix("\(fixture.first) \(fixture.second) "), headLog[0])
        XCTAssertTrue(headLog[0].contains("\tpull: fast-forward"), headLog[0])
        let remoteLog = fixture.logLines("refs/remotes/origin/main")
        XCTAssertEqual(remoteLog.count, 1)
        XCTAssertTrue(remoteLog[0].contains("\tfetch origin: fast-forward"), remoteLog[0])

        // Pull rollback when the branch ref is locked: fetch side effects
        // commit, but branch/HEAD reflogs and worktree stay rolled back.
        let rollbackFixture = try FetchParityFixture(label: "parity-pull-reflog-rollback")
        rollbackFixture.removeLocalLogs()
        let rollbackRepo = try Repository.open(
            rollbackFixture.local.dir, remoteTransport: LocalRemoteTransport())
        let lockPath = rollbackFixture.local.dir + "/.git/refs/heads/main.lock"
        try FileManager.default.createDirectory(
            atPath: (lockPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lockPath))
        XCTAssertThrowsError(
            try rollbackRepo.pull(remote: .named("origin"), options: options)
        )
        XCTAssertEqual(rollbackRepo.headOid, rollbackFixture.first)
        XCTAssertEqual(rollbackRepo.resolveRef("refs/heads/main"), rollbackFixture.first)
        XCTAssertEqual(
            rollbackRepo.resolveRef("refs/remotes/origin/main"), rollbackFixture.second)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: rollbackFixture.local.dir + "/b.txt"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: rollbackFixture.logPath("refs/heads/main")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rollbackFixture.logPath("HEAD")))
    }

    func testLocalPushDeletionWritesRemoteReflogWhenEnabled() throws {
        let fixture = try FetchParityFixture(label: "parity-push-reflog")
        fixture.bare.gitOk(["config", "core.logAllRefUpdates", "true"])
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())

        fixture.local.gitOk(["checkout", "-b", "topic"])
        fixture.local.write("t.txt", "topic\n")
        fixture.local.commitAll("topic")
        let topicTip = fixture.local.gitOut(["rev-parse", "HEAD"])
        let created = try repo.push(
            remote: .named("origin"), refspecs: ["topic:topic"], options: options)
        XCTAssertTrue(created.unpackOk)
        XCTAssertEqual(fixture.bare.gitOut(["rev-parse", "refs/heads/topic"]), topicTip)
        let topicLog = fixture.bare.dir + "/logs/refs/heads/topic"
        let createdLog = try String(contentsOfFile: topicLog, encoding: .utf8)
        XCTAssertTrue(createdLog.contains("\(GitHash.zeroOid()) \(topicTip) "), createdLog)
        XCTAssertTrue(createdLog.contains("\tpush"), createdLog)

        let deleted = try repo.push(
            remote: .named("origin"), refspecs: [":topic"], options: options)
        XCTAssertTrue(deleted.unpackOk)
        XCTAssertTrue(deleted.refs.first?.accepted ?? false)
        XCTAssertFalse(fixture.bare.exists("refs/heads/topic"))
        let deletedLog = try String(contentsOfFile: topicLog, encoding: .utf8)
        XCTAssertTrue(deletedLog.contains("\(topicTip) \(GitHash.zeroOid()) "), deletedLog)
    }

    func testFetchSideEffectParityAcrossLocalHTTPAndSSH() throws {
        let zero = GitHash.zeroOid()
        let options = RemoteOptions(cancel: CancelToken())

        // Local named fetch.
        do {
            let fixture = try FetchParityFixture(label: "parity-transport-local")
            fixture.removeLocalLogs()
            try? FileManager.default.removeItem(
                atPath: fixture.local.dir + "/.git/refs/remotes/origin/HEAD")
            let repo = try Repository.open(
                fixture.local.dir, remoteTransport: LocalRemoteTransport())
            _ = try repo.fetch(remote: .named("origin"), options: options)
            let display = displayRemoteURL(fixture.bare.dir)
            XCTAssertTrue(fixture.fetchHead().hasPrefix(
                "\(fixture.second)\t\tbranch 'main' of \(display)\n"),
                fixture.fetchHead())
            XCTAssertEqual(
                try String(contentsOfFile: fixture.local.dir + "/.git/refs/remotes/origin/HEAD", encoding: .utf8),
                "ref: refs/remotes/origin/main\n")
            let log = fixture.logLines("refs/remotes/origin/main")
            XCTAssertTrue(log.last?.hasPrefix("\(fixture.first) \(fixture.second) ") ?? false)
            XCTAssertTrue(log.last?.contains("\tfetch origin: fast-forward") ?? false)
        }

        // Smart HTTP named fetch.
        do {
            let fixture = try HTTPGitFixture(label: "parity-transport-http")
            let server = try TestHTTPServer(handler: fixture.makeUploadPackHandler())
            defer { server.stop() }
            let url = fixture.httpURL(port: server.port)
            try parityGitOK(fixture.localDir, ["config", "remote.origin.url", url])
            try? FileManager.default.removeItem(atPath: fixture.localDir + "/.git/logs")
            try? FileManager.default.removeItem(
                atPath: fixture.localDir + "/.git/refs/remotes/origin/HEAD")
            let repo = try Repository.open(
                fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
            _ = try repo.fetch(remote: .named("origin"), options: options)
            let fetchHead = try String(
                contentsOfFile: fixture.localDir + "/.git/FETCH_HEAD", encoding: .utf8)
            let expectedPrefix = "\(fixture.second)\t\tbranch 'main' of \(displayRemoteURL(url))\n"
            XCTAssertTrue(fetchHead.hasPrefix(expectedPrefix), fetchHead)
            XCTAssertEqual(
                try String(contentsOfFile: fixture.localDir + "/.git/refs/remotes/origin/HEAD", encoding: .utf8),
                "ref: refs/remotes/origin/main\n")
            let logText = try String(
                contentsOfFile: fixture.localDir + "/.git/logs/refs/remotes/origin/main",
                encoding: .utf8)
            XCTAssertTrue(logText.contains("\(fixture.first) \(fixture.second) "), logText)
            XCTAssertTrue(logText.contains("\tfetch origin: fast-forward"), logText)
        }

        // SSH named fetch over scripted fake channels.
        do {
            let fixture = try HTTPGitFixture(label: "parity-transport-ssh")
            try parityGitOK(fixture.localDir, ["config", "remote.origin.url", "git@example.com:parity.git"])
            try? FileManager.default.removeItem(atPath: fixture.localDir + "/.git/logs")
            try? FileManager.default.removeItem(
                atPath: fixture.localDir + "/.git/refs/remotes/origin/HEAD")
            let env = SSHTestTransport(timeout: 15)
            let pack = try makeFetchPack(remoteDir: fixture.bareDir, wants: [fixture.second])
            let ad = try sshUploadAdvertisement(
                headOid: fixture.second,
                refs: [("refs/heads/main", fixture.second)],
                capabilities: "multi_ack thin-pack side-band-64k ofs-delta symref=HEAD:refs/heads/main")
            let response = try sshUploadResponseBytes(pack: pack, sideband: true)
            configureFixedScriptedUpload(
                channel: env.channel, advertisement: ad, response: response, chunkSize: 7)
            let repo = try Repository.open(
                fixture.localDir, remoteTransport: env.transport)
            _ = try repo.fetch(
                remote: .named("origin"),
                options: RemoteOptions(
                    ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
            let fetchHead = try String(
                contentsOfFile: fixture.localDir + "/.git/FETCH_HEAD", encoding: .utf8)
            let expectedPrefix = "\(fixture.second)\t\tbranch 'main' of git@example.com:parity\n"
            XCTAssertTrue(fetchHead.hasPrefix(expectedPrefix), fetchHead)
            XCTAssertEqual(
                try String(contentsOfFile: fixture.localDir + "/.git/refs/remotes/origin/HEAD", encoding: .utf8),
                "ref: refs/remotes/origin/main\n")
            let logText = try String(
                contentsOfFile: fixture.localDir + "/.git/logs/refs/remotes/origin/main",
                encoding: .utf8)
            XCTAssertTrue(logText.hasPrefix("\(fixture.first) \(fixture.second) "), logText)
            XCTAssertTrue(logText.contains("\tfetch origin: fast-forward"), logText)
            XCTAssertNotEqual(fixture.first, zero)
        }
    }

    func testFetchDisplayRedactsCredentialsInFETCHHEADAndReflogLabel() throws {
        let fixture = try FetchParityFixture(label: "parity-redact-url")
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let refspecs = try parseFetchRefspecs(defaultFetchRefspecStrings)
        let advertisement = RefAdvertisement(
            refs: ["refs/heads/main": fixture.second],
            headOid: fixture.second)
        let resolved = "https://user:secret-token@example.com/org/repo.git"
        let data = buildFetchHeadData(
            repository: repo,
            advertisement: advertisement,
            resolvedURL: resolved,
            refspecs: refspecs)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("secret-token"), text)
        XCTAssertFalse(text.contains("user:"), text)
        XCTAssertTrue(text.contains("branch 'main' of https://example.com/org/repo"), text)
        let context = FetchFinalizationContext(
            remote: .url(resolved),
            resolvedURL: resolved,
            advertisement: advertisement,
            refspecs: refspecs)
        XCTAssertEqual(context.reflogLabel, "https://example.com/org/repo")
        XCTAssertEqual(
            displayRemoteURL("git@example.com:org/repo.git"),
            "git@example.com:org/repo")
        XCTAssertEqual(
            displayRemoteURL("ssh://git@example.com/org/repo.git"),
            "ssh://example.com/org/repo")
    }

    func testRemoteHeadNotCreatedWhenHeadBranchUnmapped() throws {
        let fixture = try FetchParityFixture(label: "parity-remote-head-unmapped")
        let remoteHeadPath = fixture.local.dir + "/.git/refs/remotes/origin/HEAD"
        try? FileManager.default.removeItem(atPath: remoteHeadPath)
        fixture.local.gitOk([
            "config", "remote.origin.fetch",
            "+refs/heads/feat:refs/remotes/origin/feat",
        ])
        fixture.local.gitOk(["update-ref", "-d", "refs/remotes/origin/feat"])
        fixture.local.gitOk(["update-ref", "-d", "refs/remotes/origin/main"])
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let outcome = try repo.fetch(
            remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/feat"), fixture.featTip)
        XCTAssertNil(repo.resolveRef("refs/remotes/origin/main"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteHeadPath))
        XCTAssertTrue(
            outcome.refs.allSatisfy { $0.localRef == "refs/remotes/origin/feat" },
            "\(outcome.refs)")
        let fetchHead = fixture.fetchHead()
        XCTAssertTrue(fetchHead.contains("branch 'feat'"), fetchHead)
        XCTAssertFalse(fetchHead.contains("branch 'main'"), fetchHead)
    }

    func testRefTransactionSurfacesPostCommitReflogFailuresAndKeepsRefs() throws {
        let repo = TestRepo(label: "parity-postcommit-reflog")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = repo.gitOut(["rev-parse", "HEAD"])
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let second = repo.gitOut(["rev-parse", "HEAD"])
        let handle = try repo.open()
        try handle.writeRefFile("refs/remotes/origin/main", hex: first)

        let logsDir = repo.dir + "/.git/logs/refs/remotes/origin"
        try FileManager.default.createDirectory(atPath: logsDir, withIntermediateDirectories: true)
        let victim = repo.dir + "/reflog-victim.txt"
        try Data("VICTIM\n".utf8).write(to: URL(fileURLWithPath: victim))
        let logPath = logsDir + "/main"
        try FileManager.default.createSymbolicLink(
            atPath: logPath, withDestinationPath: victim)

        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/main",
                    oldOid: first,
                    newOid: second,
                    reflogMessage: "should fail")
            ])
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(
                message.contains("ref updates committed but reflog append failed"), message)
            XCTAssertTrue(message.contains("refs/remotes/origin/main"), message)
        }
        // Refs remain committed after the post-commit log failure; the
        // symlinked reflog victim is untouched.
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), second)
        XCTAssertEqual(try String(contentsOfFile: victim, encoding: .utf8), "VICTIM\n")
    }

    func testPullRollsBackBranchWhenBranchReflogCannotBeAppended() throws {
        let fixture = try FetchParityFixture(label: "parity-pull-branch-reflog-fail")
        try? FileManager.default.removeItem(atPath: fixture.local.dir + "/.git/logs")
        let logsRefs = fixture.local.dir + "/.git/logs/refs"
        try FileManager.default.createDirectory(atPath: logsRefs, withIntermediateDirectories: true)
        let victimDir = fixture.local.dir + "/logs-victim"
        try FileManager.default.createDirectory(atPath: victimDir, withIntermediateDirectories: true)
        let headsLink = logsRefs + "/heads"
        try FileManager.default.createSymbolicLink(
            atPath: headsLink, withDestinationPath: victimDir)

        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        XCTAssertThrowsError(
            try repo.pull(
                remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("reflog"), message)
        }
        // Ref transaction committed the branch before the reflog failure; the
        // pull rollback must still revert the branch and worktree/index.
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.local.dir + "/b.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: victimDir + "/main"))
    }

    func testFetchEmptyRemoteWritesEmptyFETCHHEADAndNoRemoteHead() throws {
        let fixture = try FetchParityFixture(label: "parity-empty-remote")
        let empty = TestRepo(label: "parity-empty-remote-bare", bare: true)
        fixture.local.gitOk(["config", "remote.empty.url", empty.dir])
        fixture.local.gitOk([
            "config", "remote.empty.fetch", "+refs/heads/*:refs/remotes/empty/*",
        ])
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        let outcome = try repo.fetch(
            remote: .named("empty"), options: RemoteOptions(cancel: CancelToken()))
        XCTAssertTrue(outcome.refs.isEmpty)
        XCTAssertFalse(outcome.receivedPack)
        let fetchHeadPath = fixture.local.dir + "/.git/FETCH_HEAD"
        XCTAssertTrue(FileManager.default.fileExists(atPath: fetchHeadPath))
        XCTAssertEqual(fixture.fetchHead(), "")
        let remoteDir = fixture.local.dir + "/.git/refs/remotes/empty"
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteDir + "/HEAD"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteDir))
        XCTAssertFalse(
            repo.allRefNames(prefix: "refs/remotes").contains { $0.hasPrefix("refs/remotes/empty/") })
    }

    func testFetchIgnoresAndCleansStaleTempEntriesInRefsNamespace() throws {
        let fixture = try FetchParityFixture(label: "parity-ref-temp")
        let refsDir = fixture.local.dir + "/.git/refs/remotes/origin"
        try FileManager.default.createDirectory(atPath: refsDir, withIntermediateDirectories: true)
        let stale = refsDir + "/.kestrel-git-fetch-tmp-999999-0-main"
        try Data("stale\n".utf8).write(to: URL(fileURLWithPath: stale))
        let repo = try Repository.open(fixture.local.dir, remoteTransport: LocalRemoteTransport())
        _ = try repo.fetch(
            remote: .named("origin"), options: RemoteOptions(cancel: CancelToken()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale))
        XCTAssertFalse(
            repo.allRefNames(prefix: "refs/remotes").contains {
                $0.contains(".kestrel-git-fetch-tmp-")
            })
        let rootEntries = try FileManager.default.contentsOfDirectory(
            atPath: fixture.local.dir + "/.git")
        XCTAssertFalse(rootEntries.contains { $0.hasPrefix(".kestrel-git-fetch-tmp-") })
    }
}

private func parityGitOK(_ dir: String, _ args: [String]) throws {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw GitError.object(
            "git \(args.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))")
    }
}
