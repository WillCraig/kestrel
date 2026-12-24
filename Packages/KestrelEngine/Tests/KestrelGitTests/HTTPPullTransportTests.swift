import XCTest
import Foundation
@testable import KestrelGit

final class HTTPPullTransportTests: XCTestCase {
    func testPullFastForwardUpdatesBranchHeadWorktreeIndexThenUpToDate() throws {
        let fixture = try HTTPGitFixture(label: "http-pull-ff")
        let server = try TestHTTPServer(handler: fixture.makeUploadPackHandler())
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let sink = HTTPTestProgressSink()
        let options = RemoteOptions(progress: sink, cancel: CancelToken())
        let url = fixture.httpURL(port: server.port)

        let outcome = try repo.pull(remote: .url(url), options: options)
        XCTAssertEqual(
            outcome, .fastForwarded(branch: "main", from: fixture.first, to: fixture.second))
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.second)
        XCTAssertEqual(repo.headOid, fixture.second)
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/b.txt", encoding: .utf8),
            "two\n")
        XCTAssertTrue(try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
        let phases = sink.phases
        for expected in [
            "pull: fetch", "handshake", "receiving pack", "pull: fast-forward", "done",
        ] {
            XCTAssertTrue(phases.contains(expected), "missing \(expected) in \(phases)")
        }

        let again = try repo.pull(remote: .url(url), options: options)
        XCTAssertEqual(again, .upToDate)
        XCTAssertEqual(repo.headOid, fixture.second)
    }

    func testPullDivergedReportsAheadBehindWithoutMoving() throws {
        let fixture = try HTTPGitFixture(label: "http-pull-diverged")
        let server = try TestHTTPServer(handler: fixture.makeUploadPackHandler())
        defer { server.stop() }
        try Data("mine\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/local.txt"))
        try pullTestGitOK(fixture.localDir, ["add", "-A"])
        try pullTestGitOK(fixture.localDir, ["commit", "-m", "local only"])
        let localTip = try pullTestGitOut(fixture.localDir, ["rev-parse", "HEAD"])
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let outcome = try repo.pull(
            remote: .url(fixture.httpURL(port: server.port)),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(outcome, .diverged(ahead: 1, behind: 1))
        XCTAssertEqual(repo.headOid, localTip)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), localTip)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.localDir + "/b.txt"))
    }

    func testPullDetachedNoUpstreamAndBareStates() throws {
        let fixture = try HTTPGitFixture(label: "http-pull-states")
        let server = try TestHTTPServer(handler: fixture.makeUploadPackHandler())
        defer { server.stop() }
        let url = fixture.httpURL(port: server.port)
        let options = RemoteOptions(cancel: CancelToken())

        let detached = TestRepo(label: "http-pull-detached")
        detached.write("d.txt", "detached\n")
        detached.commitAll("base")
        detached.gitOk(["checkout", "--detach"])
        let detachedHead = detached.gitOut(["rev-parse", "HEAD"])
        let detachedRepo = try Repository.open(
            detached.dir, remoteTransport: SmartHTTPRemoteTransport())
        let detachedOutcome = try detachedRepo.pull(remote: .url(url), options: options)
        XCTAssertEqual(detachedOutcome, .detachedHead)
        XCTAssertEqual(detachedRepo.headOid, detachedHead)
        XCTAssertNil(detachedRepo.branchName)

        let noUpstream = TestRepo(label: "http-pull-no-upstream")
        noUpstream.write("n.txt", "base\n")
        noUpstream.commitAll("base")
        let noUpstreamHead = noUpstream.gitOut(["rev-parse", "HEAD"])
        let noUpstreamRepo = try Repository.open(
            noUpstream.dir, remoteTransport: SmartHTTPRemoteTransport())
        let noUpstreamOutcome = try noUpstreamRepo.pull(remote: .url(url), options: options)
        XCTAssertEqual(noUpstreamOutcome, .noUpstream)
        XCTAssertEqual(noUpstreamRepo.headOid, noUpstreamHead)

        let bareRepo = try Repository.open(
            fixture.bareDir, remoteTransport: SmartHTTPRemoteTransport())
        let requestsBeforeBare = server.requests.count
        XCTAssertThrowsError(
            try bareRepo.pull(remote: .url(url), options: options)
        ) { error in
            assertGitObjectErrorContains(error, "bare")
        }
        XCTAssertEqual(server.requests.count, requestsBeforeBare)
    }

    func testPullDirtyConflictLeavesWorktreeIndexAndHeadUnchanged() throws {
        let fixture = try HTTPGitFixture(label: "http-pull-dirty")
        let server = try TestHTTPServer(handler: fixture.makeUploadPackHandler())
        defer { server.stop() }
        try Data("dirty local edit\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/b.txt"))
        let indexBefore = try Data(contentsOf: URL(
            fileURLWithPath: fixture.localDir + "/.git/index"))
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        XCTAssertThrowsError(
            try repo.pull(
                remote: .url(fixture.httpURL(port: server.port)),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.checkoutConflict(let paths) = error else {
                return XCTFail("expected checkoutConflict, got \(error)")
            }
            XCTAssertEqual(paths, ["b.txt"])
        }
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/b.txt", encoding: .utf8),
            "dirty local edit\n")
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/a.txt", encoding: .utf8),
            "one\n")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: fixture.localDir + "/.git/index")),
            indexBefore)
    }

    func testPullRollsBackWorktreeIndexWhenBranchRefUpdateFails() throws {
        let fixture = try HTTPGitFixture(label: "http-pull-rollback")
        let server = try TestHTTPServer(handler: fixture.makeUploadPackHandler())
        defer { server.stop() }
        let indexBefore = try Data(contentsOf: URL(
            fileURLWithPath: fixture.localDir + "/.git/index"))
        let lockPath = fixture.localDir + "/.git/refs/heads/main.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lockPath))
        defer { try? FileManager.default.removeItem(atPath: lockPath) }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let url = fixture.httpURL(port: server.port)

        XCTAssertThrowsError(
            try repo.pull(remote: .url(url), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("locked"), message)
        }
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/a.txt", encoding: .utf8),
            "one\n")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.localDir + "/b.txt"),
            "new file must be rolled back")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: fixture.localDir + "/.git/index")),
            indexBefore)
        XCTAssertTrue(try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)

        try FileManager.default.removeItem(atPath: lockPath)
        let retried = try repo.pull(remote: .url(url), options: options)
        XCTAssertEqual(
            retried, .fastForwarded(branch: "main", from: fixture.first, to: fixture.second))
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/b.txt", encoding: .utf8),
            "two\n")
    }
}

private func pullTestGitOK(_ dir: String, _ args: [String]) throws {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPPullTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "git \(args.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
}

private func pullTestGitOut(_ dir: String, _ args: [String]) throws -> String {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPPullTests", code: 2,
            userInfo: [NSLocalizedDescriptionKey:
                "git \(args.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return String(decoding: result.stdout, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}
