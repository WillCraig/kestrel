import XCTest
import Foundation
@testable import KestrelGit

private final class LocalRecordingProgressSink: ProgressSink, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ProgressEvent] = []
    var onEvent: ((ProgressEvent) -> Void)?

    func progress(_ event: ProgressEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
        onEvent?(event)
    }

    var recorded: [ProgressEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private func localOpen(_ dir: String) throws -> Repository {
    try Repository.open(dir, remoteTransport: LocalRemoteTransport())
}

private func assertObjectError(
    _ error: Error,
    contains needle: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case GitError.object(let message) = error else {
        XCTFail("expected GitError.object, got \(error)", file: file, line: line)
        return
    }
    XCTAssertTrue(message.contains(needle), message, file: file, line: line)
}

/// Bare origin with one commit, a local clone, and lazily cloned scratch
/// clones for advancing origin. All git CLI usage is test-fixture only.
private final class LocalRemoteFixture {
    let labelName: String
    let seed: TestRepo
    let bare: TestRepo
    let local: TestRepo
    let first: String
    private var otherRepo: TestRepo?

    init(label: String, file: String = "a.txt", contents: String = "one\n") throws {
        labelName = label
        seed = TestRepo(label: "\(label)-seed")
        seed.write(file, contents)
        seed.commitAll("first")
        first = seed.gitOut(["rev-parse", "HEAD"])
        bare = TestRepo(label: "\(label)-bare", bare: true)
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        local = TestRepo(label: "\(label)-local", initialize: false)
        local.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, local.dir])
        local.configure()
    }

    private func scratchRepo() -> TestRepo {
        if let existing = otherRepo { return existing }
        let created = TestRepo(label: "\(labelName)-other", initialize: false)
        created.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, created.dir])
        created.configure()
        otherRepo = created
        return created
    }

    @discardableResult
    func advance(
        file: String = "b.txt",
        contents: String = "two\n",
        message: String = "second"
    ) throws -> String {
        let other = scratchRepo()
        other.write(file, contents)
        other.commitAll(message)
        other.gitOk(["push", "origin", "main"])
        return other.gitOut(["rev-parse", "HEAD"])
    }

    @discardableResult
    func advanceReplacing(
        remove: [String],
        add: [(String, String)],
        message: String = "replace"
    ) throws -> String {
        let other = scratchRepo()
        for path in remove {
            try FileManager.default.removeItem(atPath: other.dir + "/" + path)
        }
        for (path, contents) in add {
            other.write(path, contents)
        }
        other.commitAll(message)
        other.gitOk(["push", "origin", "main"])
        return other.gitOut(["rev-parse", "HEAD"])
    }
}

final class LocalRemoteTransportTests: XCTestCase {
    // MARK: - Resolution / availability

    func testLocalRemoteResolutionPathsFileURLsAndErrors() throws {
        let remote = TestRepo(label: "resolve-origin", bare: true)
        let local = TestRepo(label: "resolve-local")
        local.write("a.txt", "local\n")
        local.commitAll("local base")
        let handle = try localOpen(local.dir)
        XCTAssertTrue(LocalRemoteTransport().isAvailable)
        XCTAssertTrue(handle.remoteTransport.isAvailable)
        // Default Repository.open transport stays honestly unavailable.
        XCTAssertFalse(try Repository.open(local.dir).remoteTransport.isAvailable)

        let options = RemoteOptions(cancel: CancelToken())
        let emptyPath = try handle.fetch(remote: .url(remote.dir), options: options)
        XCTAssertTrue(emptyPath.refs.isEmpty)
        XCTAssertFalse(emptyPath.receivedPack)

        for url in ["file://" + remote.dir, "file://localhost" + remote.dir] {
            let outcome = try handle.fetch(remote: .url(url), options: options)
            XCTAssertTrue(outcome.refs.isEmpty, url)
            XCTAssertFalse(outcome.receivedPack, url)
        }

        let relative = "../" + (remote.dir as NSString).lastPathComponent
        let resolved = try resolveLocalRemotePath(relative, repository: handle)
        XCTAssertEqual(resolved, URL(fileURLWithPath: remote.dir).standardizedFileURL.path)
        local.gitOk(["config", "remote.origin.url", relative])
        let named = try handle.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(named.refs.isEmpty)
        XCTAssertFalse(named.receivedPack)

        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url(tempParent() + "/definitely-missing-\(nextTempNumber())"),
                options: options)
        ) { error in
            assertObjectError(error, contains: "does not exist")
        }

        let notRepo = makeTempDir("local-remote-not-a-repo")
        defer { try? FileManager.default.removeItem(atPath: notRepo) }
        XCTAssertThrowsError(
            try handle.fetch(remote: .url(notRepo), options: options)
        ) { error in
            assertObjectError(error, contains: "not a git repository")
        }

        XCTAssertThrowsError(
            try handle.fetch(remote: .named("missing"), options: options)
        ) { error in
            assertObjectError(error, contains: "no URL configured")
        }
        for url in ["https://example.com/repo.git", "ssh://git@example.com/repo.git"] {
            XCTAssertThrowsError(
                try handle.fetch(remote: .url(url), options: options)
            ) { error in
                assertObjectError(error, contains: "does not support")
            }
        }
        XCTAssertThrowsError(
            try handle.fetch(remote: .url("file://example.com/tmp/repo.git"), options: options)
        ) { error in
            assertObjectError(error, contains: "local host")
        }
        for url in [
            "file://user@localhost" + remote.dir, "file://localhost:1234" + remote.dir,
        ] {
            XCTAssertThrowsError(
                try handle.fetch(remote: .url(url), options: options)
            ) { error in
                assertObjectError(error, contains: "userinfo/port")
            }
        }

        let advertisement = try buildLocalAdvertisement(
            remote: try Repository.open(remote.dir))
        XCTAssertEqual(advertisement.service, "git-upload-pack")
        XCTAssertTrue(advertisement.refs.isEmpty)
        XCTAssertNil(advertisement.headOid)
    }

    // MARK: - Fetch

    func testFetchFirstTimeIncrementalUpToDateTagsAndNamedRefspec() throws {
        let origin = TestRepo(label: "fetch-origin")
        origin.write("a.txt", "one\n")
        origin.commitAll("first")
        let first = origin.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "fetch-bare", bare: true)
        origin.gitOk(["remote", "add", "origin", bare.dir])
        origin.gitOk(["push", "origin", "main"])

        let local = TestRepo(label: "fetch-local")
        local.write("local.txt", "local\n")
        local.commitAll("local base")
        let localHead = local.gitOut(["rev-parse", "HEAD"])
        let repo = try localOpen(local.dir)
        let sink = LocalRecordingProgressSink()
        let options = RemoteOptions(progress: sink, cancel: CancelToken())

        let firstFetch = try repo.fetch(remote: .url(bare.dir), options: options)
        XCTAssertTrue(firstFetch.receivedPack)
        let firstUpdate = try XCTUnwrap(
            firstFetch.refs.first { $0.localRef == "refs/remotes/origin/main" })
        XCTAssertNil(firstUpdate.oldOid)
        XCTAssertEqual(firstUpdate.newOid, first)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), localHead)
        XCTAssertTrue(repo.objectStore.hasObject(first))
        let phases = sink.recorded.map(\.phase)
        XCTAssertTrue(phases.contains("fetch"), "\(phases)")
        XCTAssertTrue(phases.contains("handshake"), "\(phases)")
        XCTAssertTrue(phases.contains("receiving pack"), "\(phases)")
        XCTAssertTrue(phases.contains("done"), "\(phases)")
        XCTAssertTrue(
            sink.recorded.contains { $0.phase == "receiving pack" && $0.maximum != nil },
            "\(sink.recorded)")

        let secondFetch = try repo.fetch(remote: .url(bare.dir), options: options)
        XCTAssertTrue(secondFetch.refs.isEmpty)
        XCTAssertFalse(secondFetch.receivedPack)

        origin.write("b.txt", "two\n")
        origin.commitAll("second")
        let second = origin.gitOut(["rev-parse", "HEAD"])
        origin.gitOk(["push", "origin", "main"])

        let thirdFetch = try repo.fetch(remote: .url(bare.dir), options: options)
        XCTAssertTrue(thirdFetch.receivedPack)
        let secondUpdate = try XCTUnwrap(
            thirdFetch.refs.first { $0.localRef == "refs/remotes/origin/main" })
        XCTAssertEqual(secondUpdate.oldOid, first)
        XCTAssertEqual(secondUpdate.newOid, second)
        XCTAssertTrue(repo.objectStore.hasObject(second))

        origin.gitOk(["tag", "-a", "v1", "-m", "release"])
        let tagOid = origin.gitOut(["rev-parse", "refs/tags/v1"])
        origin.gitOk(["tag", "light"])
        origin.gitOk(["push", "origin", "refs/tags/v1", "refs/tags/light"])

        let tagFetch = try repo.fetch(remote: .url(bare.dir), options: options)
        XCTAssertTrue(tagFetch.receivedPack)
        XCTAssertEqual(
            tagFetch.refs.first { $0.localRef == "refs/tags/v1" }?.newOid, tagOid)
        XCTAssertEqual(repo.resolveRef("refs/tags/v1"), tagOid)
        XCTAssertEqual(repo.resolveRef("refs/tags/light"), second)
        XCTAssertTrue(repo.objectStore.hasObject(tagOid))
        XCTAssertEqual(try repo.peelToCommit(tagOid), second)

        let remoteHandle = try Repository.open(bare.dir)
        let advertisement = try buildLocalAdvertisement(remote: remoteHandle)
        XCTAssertEqual(advertisement.service, "git-upload-pack")
        XCTAssertEqual(advertisement.headOid, second)
        XCTAssertEqual(advertisement.refs["refs/heads/main"], second)
        XCTAssertEqual(advertisement.refs["refs/tags/v1"], tagOid)
        XCTAssertNil(advertisement.refs["HEAD"])
        XCTAssertEqual(advertisement.peeledRefs["refs/tags/v1"], second)
        XCTAssertNil(advertisement.peeledRefs["refs/tags/light"])
        XCTAssertEqual(advertisement.symrefs["HEAD"], "refs/heads/main")

        // Named remote with a custom tracking namespace: objects already
        // exist locally, so only the ref update occurs and no pack is built.
        local.gitOk(["config", "remote.origin.url", bare.dir])
        local.gitOk([
            "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/upstream/*",
        ])
        let namedFetch = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertFalse(namedFetch.receivedPack)
        XCTAssertEqual(namedFetch.refs.count, 1)
        XCTAssertEqual(namedFetch.refs.first?.localRef, "refs/remotes/upstream/main")
        XCTAssertEqual(namedFetch.refs.first?.newOid, second)
        XCTAssertEqual(repo.resolveRef("refs/remotes/upstream/main"), second)
    }

    func testFetchRelativeNamedRemoteAndFileURLTransferObjects() throws {
        let origin = TestRepo(label: "relative-origin")
        origin.write("a.txt", "one\n")
        origin.commitAll("first")
        let first = origin.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "relative-bare", bare: true)
        origin.gitOk(["remote", "add", "origin", bare.dir])
        origin.gitOk(["push", "origin", "main"])

        let local1 = TestRepo(label: "relative-local1")
        local1.write("l.txt", "base\n")
        local1.commitAll("local base")
        let relative = "../" + (bare.dir as NSString).lastPathComponent
        local1.gitOk(["config", "remote.origin.url", relative])
        let repo1 = try localOpen(local1.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let named = try repo1.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(named.receivedPack)
        XCTAssertEqual(
            named.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid, first)
        XCTAssertTrue(repo1.objectStore.hasObject(first))

        let local2 = TestRepo(label: "relative-local2")
        local2.write("l.txt", "base\n")
        local2.commitAll("local base")
        let repo2 = try localOpen(local2.dir)
        let fileFetch = try repo2.fetch(
            remote: .url("file://" + bare.dir), options: options)
        XCTAssertTrue(fileFetch.receivedPack)
        XCTAssertEqual(
            fileFetch.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid, first)
        let upToDate = try repo2.fetch(
            remote: .url("file://localhost" + bare.dir), options: options)
        XCTAssertTrue(upToDate.refs.isEmpty)
        XCTAssertFalse(upToDate.receivedPack)
    }

    func testFetchNonForceRejectsRewindAndNonCommitButForcedRefspecAllows() throws {
        let seed = TestRepo(label: "ff-origin-seed")
        seed.write("a.txt", "one\n")
        seed.commitAll("first")
        let first = seed.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "ff-origin-bare", bare: true)
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        seed.write("a.txt", "two\n")
        seed.commitAll("second")
        let second = seed.gitOut(["rev-parse", "HEAD"])
        seed.gitOk(["push", "origin", "main"])

        let local = TestRepo(label: "ff-local")
        local.write("l.txt", "local\n")
        local.commitAll("local base")
        local.gitOk(["config", "remote.origin.url", bare.dir])
        local.gitOk([
            "config", "remote.origin.fetch", "refs/heads/*:refs/remotes/origin/*",
        ])
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        let initial = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(initial.receivedPack)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), second)

        // Rewind the remote branch: a non-force refspec must reject it.
        bare.gitOk(["update-ref", "refs/heads/main", first])
        XCTAssertThrowsError(
            try repo.fetch(remote: .named("origin"), options: options)
        ) { error in
            assertObjectError(error, contains: "fast-forward")
        }
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), second)

        // A forced refspec allows the rewind.
        local.gitOk([
            "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*",
        ])
        let forced = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertEqual(
            forced.refs.first { $0.localRef == "refs/remotes/origin/main" }?.oldOid, second)
        XCTAssertEqual(
            forced.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid, first)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), first)

        // Non-commit remote ref: non-force refuses, forced deliberately allows.
        let bareRepo = try Repository.open(bare.dir)
        let blob = try bareRepo.objectStore.writeBlob(Array("blob data\n".utf8))
        try bareRepo.writeRefFile("refs/heads/blobonly", hex: blob)
        local.gitOk([
            "config", "remote.origin.fetch",
            "refs/heads/blobonly:refs/remotes/origin/blobonly",
        ])
        XCTAssertThrowsError(
            try repo.fetch(remote: .named("origin"), options: options)
        ) { error in
            assertObjectError(error, contains: "not a commit")
        }
        XCTAssertNil(repo.resolveRef("refs/remotes/origin/blobonly"))

        local.gitOk([
            "config", "remote.origin.fetch",
            "+refs/heads/blobonly:refs/remotes/origin/blobonly",
        ])
        let forcedBlob = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertEqual(
            forcedBlob.refs.first { $0.localRef == "refs/remotes/origin/blobonly" }?.newOid,
            blob)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/blobonly"), blob)
        XCTAssertTrue(repo.objectStore.hasObject(blob))
    }

    func testFetchCancellationAndProgressStopsBeforeRefUpdates() throws {
        let origin = TestRepo(label: "cancel-origin")
        origin.write("a.txt", "one\n")
        origin.commitAll("first")
        let bare = TestRepo(label: "cancel-bare", bare: true)
        origin.gitOk(["remote", "add", "origin", bare.dir])
        origin.gitOk(["push", "origin", "main"])
        let local = TestRepo(label: "cancel-local")
        local.write("l.txt", "base\n")
        local.commitAll("local base")
        let repo = try localOpen(local.dir)

        let preCancelled = CancelToken()
        preCancelled.cancel()
        XCTAssertThrowsError(
            try repo.fetch(remote: .url(bare.dir), options: RemoteOptions(cancel: preCancelled))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertNil(repo.resolveRef("refs/remotes/origin/main"))

        for cancelPhase in ["handshake", "receiving pack"] {
            let token = CancelToken()
            let sink = LocalRecordingProgressSink()
            sink.onEvent = { event in
                if event.phase == cancelPhase { token.cancel() }
            }
            XCTAssertThrowsError(
                try repo.fetch(
                    remote: .url(bare.dir),
                    options: RemoteOptions(progress: sink, cancel: token))
            ) { error in
                XCTAssertEqual(error as? GitError, .cancelled, cancelPhase)
            }
            XCTAssertNil(
                repo.resolveRef("refs/remotes/origin/main"),
                "cancel at \(cancelPhase) must not update refs")
        }

        // Cancel during pack-receipt progress (maximum != nil).
        let ingestToken = CancelToken()
        let ingestSink = LocalRecordingProgressSink()
        ingestSink.onEvent = { event in
            if event.phase == "receiving pack", event.maximum != nil {
                ingestToken.cancel()
            }
        }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(bare.dir),
                options: RemoteOptions(progress: ingestSink, cancel: ingestToken))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertNil(repo.resolveRef("refs/remotes/origin/main"))
    }

    // MARK: - Push

    func testPushNewBranchFastForwardNonFastForwardForceDeleteAndTag() throws {
        let local = TestRepo(label: "push-local")
        local.write("a.txt", "one\n")
        local.commitAll("first")
        let first = local.gitOut(["rev-parse", "HEAD"])
        local.write("a.txt", "two\n")
        local.commitAll("second")
        let second = local.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "push-bare", bare: true)
        let repo = try localOpen(local.dir)
        let sink = LocalRecordingProgressSink()
        let options = RemoteOptions(progress: sink, cancel: CancelToken())

        // New branch on an empty bare remote.
        let created = try repo.push(
            remote: .url(bare.dir), refspecs: ["main:main"], options: options)
        XCTAssertTrue(created.unpackOk)
        XCTAssertGreaterThan(created.packBytes, 0)
        let createdRef = try XCTUnwrap(
            created.refs.first { $0.refName == "refs/heads/main" })
        XCTAssertTrue(createdRef.accepted)
        XCTAssertNil(createdRef.message)
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), second)
        XCTAssertTrue(bareHandle.objectStore.hasObject(second))
        let phases = sink.recorded.map(\.phase)
        XCTAssertTrue(phases.contains("push"), "\(phases)")
        XCTAssertTrue(phases.contains("handshake"), "\(phases)")
        XCTAssertTrue(phases.contains("counting objects"), "\(phases)")
        XCTAssertTrue(phases.contains("building pack"), "\(phases)")
        XCTAssertTrue(phases.contains("sending pack"), "\(phases)")
        XCTAssertTrue(phases.contains("done"), "\(phases)")

        // Fast-forward push.
        local.write("b.txt", "three\n")
        local.commitAll("third")
        let third = local.gitOut(["rev-parse", "HEAD"])
        let ff = try repo.push(
            remote: .url(bare.dir), refspecs: ["main:main"], options: options)
        XCTAssertTrue(ff.unpackOk)
        XCTAssertTrue(ff.refs.first?.accepted ?? false)
        XCTAssertGreaterThan(ff.packBytes, 0)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), third)

        // Delete a branch (loose ref).
        local.gitOk(["branch", "feature", first])
        let branchPush = try repo.push(
            remote: .url(bare.dir), refspecs: ["feature:feature"], options: options)
        XCTAssertTrue(branchPush.refs.first?.accepted ?? false)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/feature"), first)
        let deleted = try repo.push(
            remote: .url(bare.dir), refspecs: [":feature"], options: options)
        XCTAssertTrue(deleted.unpackOk)
        XCTAssertEqual(deleted.packBytes, 0)
        XCTAssertTrue(deleted.refs.first?.accepted ?? false)
        XCTAssertNil(bareHandle.resolveRef("refs/heads/feature"))

        // Delete a branch stored in packed-refs.
        local.gitOk(["branch", "packed", first])
        _ = try repo.push(
            remote: .url(bare.dir), refspecs: ["packed:packed"], options: options)
        bare.gitOk(["pack-refs", "--all", "--prune"])
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/packed"), first)
        let packedDelete = try repo.push(
            remote: .url(bare.dir), refspecs: [":refs/heads/packed"], options: options)
        XCTAssertTrue(packedDelete.refs.first?.accepted ?? false)
        XCTAssertNil(bareHandle.resolveRef("refs/heads/packed"))

        // Annotated tag push includes the tag object and its target.
        local.gitOk(["tag", "-a", "v1", "-m", "release"])
        let tagOid = local.gitOut(["rev-parse", "refs/tags/v1"])
        let tagPush = try repo.push(
            remote: .url(bare.dir), refspecs: ["refs/tags/v1:refs/tags/v1"], options: options)
        XCTAssertTrue(tagPush.unpackOk)
        XCTAssertTrue(tagPush.refs.first?.accepted ?? false)
        XCTAssertGreaterThan(tagPush.packBytes, 0)
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/v1"), tagOid)
        XCTAssertTrue(bareHandle.objectStore.hasObject(tagOid))
        XCTAssertEqual(try bareHandle.peelToCommit(tagOid), third)

        // Non-fast-forward: remote advances independently; local diverges.
        let other = TestRepo(label: "push-other", initialize: false)
        other.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, other.dir])
        other.configure()
        other.write("remote.txt", "remote advance\n")
        other.commitAll("remote advance")
        other.gitOk(["push", "origin", "main"])
        let remoteTip = other.gitOut(["rev-parse", "HEAD"])
        local.write("local.txt", "local advance\n")
        local.commitAll("local advance")
        let localTip = local.gitOut(["rev-parse", "HEAD"])
        let rejected = try repo.push(
            remote: .url(bare.dir), refspecs: ["main:main"], options: options)
        XCTAssertTrue(rejected.unpackOk)
        XCTAssertEqual(rejected.packBytes, 0)
        let rejectedRef = try XCTUnwrap(
            rejected.refs.first { $0.refName == "refs/heads/main" })
        XCTAssertFalse(rejectedRef.accepted)
        XCTAssertEqual(rejectedRef.message, "non-fast-forward")
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), remoteTip)
        XCTAssertFalse(bareHandle.objectStore.hasObject(localTip))

        // Force push overwrites the diverged remote tip.
        let forced = try repo.push(
            remote: .url(bare.dir), refspecs: ["+main:main"], options: options)
        XCTAssertTrue(forced.unpackOk)
        XCTAssertTrue(forced.refs.first?.accepted ?? false)
        XCTAssertGreaterThan(forced.packBytes, 0)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), localTip)
        XCTAssertTrue(bareHandle.objectStore.hasObject(localTip))
    }

    func testPushDefaultRefspecNamedPushURLAndValidation() throws {
        let seed = TestRepo(label: "default-seed")
        seed.write("a.txt", "one\n")
        seed.commitAll("first")
        let first = seed.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "default-bare", bare: true)
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        let local = TestRepo(label: "default-local", initialize: false)
        local.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, local.dir])
        local.configure()
        local.write("b.txt", "two\n")
        local.commitAll("second")
        let second = local.gitOut(["rev-parse", "HEAD"])
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        let defaultPush = try repo.push(
            remote: .named("origin"), refspecs: [], options: options)
        XCTAssertTrue(defaultPush.unpackOk)
        XCTAssertTrue(defaultPush.refs.first?.accepted ?? false)
        XCTAssertEqual(defaultPush.refs.first?.refName, "refs/heads/main")
        XCTAssertEqual(try Repository.open(bare.dir).resolveRef("refs/heads/main"), second)

        let bare2 = TestRepo(label: "default-pushurl", bare: true)
        local.gitOk(["config", "remote.origin.pushurl", bare2.dir])
        local.write("c.txt", "three\n")
        local.commitAll("third")
        let third = local.gitOut(["rev-parse", "HEAD"])
        let pushURLPush = try repo.push(
            remote: .named("origin"), refspecs: [], options: options)
        XCTAssertTrue(pushURLPush.refs.first?.accepted ?? false)
        XCTAssertEqual(try Repository.open(bare2.dir).resolveRef("refs/heads/main"), third)
        XCTAssertEqual(try Repository.open(bare.dir).resolveRef("refs/heads/main"), second)

        // Dangerous/invalid destinations are rejected before any write.
        let invalid = try localOpen(local.dir)
        for bad in ["main:../escape", "main:refs/heads/../escape", "main:"] {
            XCTAssertThrowsError(
                try invalid.push(remote: .url(bare.dir), refspecs: [bad], options: options),
                bad)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bare.dir + "/refs/escape"))

        let missing = tempParent() + "/missing-push-\(nextTempNumber())"
        XCTAssertThrowsError(
            try repo.push(remote: .url(missing), refspecs: ["main:main"], options: options)
        ) { error in
            assertObjectError(error, contains: "does not exist")
        }
        let notRepo = makeTempDir("push-not-repo")
        defer { try? FileManager.default.removeItem(atPath: notRepo) }
        XCTAssertThrowsError(
            try repo.push(remote: .url(notRepo), refspecs: ["main:main"], options: options)
        ) { error in
            assertObjectError(error, contains: "not a git repository")
        }

        local.gitOk(["checkout", "--detach"])
        XCTAssertThrowsError(
            try repo.push(remote: .url(bare.dir), refspecs: [], options: options)
        ) { error in
            assertObjectError(error, contains: "detached")
        }
    }

    func testPushNonBareRemoteUpdatesRefsOnly() throws {
        let remote = TestRepo(label: "nonbare-remote")
        remote.write("a.txt", "base\n")
        remote.commitAll("base")
        let base = remote.gitOut(["rev-parse", "HEAD"])
        let indexBefore = remote.indexBytes()

        let local = TestRepo(label: "nonbare-local")
        local.write("local.txt", "local\n")
        local.commitAll("local commit")
        let localTip = local.gitOut(["rev-parse", "HEAD"])
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let outcome = try repo.push(
            remote: .url(remote.dir), refspecs: ["main:feature"], options: options)
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertTrue(outcome.refs.first?.accepted ?? false)
        XCTAssertGreaterThan(outcome.packBytes, 0)

        let remoteRepo = try localOpen(remote.dir)
        XCTAssertEqual(remoteRepo.resolveRef("refs/heads/feature"), localTip)
        XCTAssertEqual(remoteRepo.resolveRef("refs/heads/main"), base)
        XCTAssertEqual(remoteRepo.headOid, base)
        XCTAssertTrue(remoteRepo.objectStore.hasObject(localTip))
        // Worktree and index are untouched (refs-only push choice).
        XCTAssertEqual(remote.read("a.txt"), "base\n")
        XCTAssertEqual(remote.indexBytes(), indexBefore)
        XCTAssertTrue(try remoteRepo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
    }

    func testPushNgReportViaLockedRefAndCancellation() throws {
        let fixture = try LocalRemoteFixture(label: "push-ng")
        fixture.local.write("b.txt", "two\n")
        fixture.local.commitAll("second")
        let second = fixture.local.gitOut(["rev-parse", "HEAD"])
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        let lockPath = fixture.bare.dir + "/refs/heads/main.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lockPath))
        defer { try? FileManager.default.removeItem(atPath: lockPath) }
        let outcome = try repo.push(
            remote: .url(fixture.bare.dir), refspecs: ["main:main"], options: options)
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertGreaterThan(outcome.packBytes, 0)
        let ref = try XCTUnwrap(outcome.refs.first { $0.refName == "refs/heads/main" })
        XCTAssertFalse(ref.accepted)
        XCTAssertTrue(ref.message?.contains("locked") ?? false, "\(String(describing: ref.message))")
        XCTAssertEqual(
            try Repository.open(fixture.bare.dir).resolveRef("refs/heads/main"), fixture.first)

        try FileManager.default.removeItem(atPath: lockPath)
        let retried = try repo.push(
            remote: .url(fixture.bare.dir), refspecs: ["main:main"], options: options)
        XCTAssertTrue(retried.refs.first?.accepted ?? false)
        XCTAssertEqual(
            try Repository.open(fixture.bare.dir).resolveRef("refs/heads/main"), second)

        // Pre-cancelled and progress-cancelled pushes never update remote refs.
        fixture.local.write("c.txt", "three\n")
        fixture.local.commitAll("third")
        let preCancelled = CancelToken()
        preCancelled.cancel()
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(fixture.bare.dir), refspecs: ["main:main"],
                options: RemoteOptions(cancel: preCancelled))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        let phaseToken = CancelToken()
        let sink = LocalRecordingProgressSink()
        sink.onEvent = { event in
            if event.phase == "counting objects" { phaseToken.cancel() }
        }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(fixture.bare.dir), refspecs: ["main:main"],
                options: RemoteOptions(progress: sink, cancel: phaseToken))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertEqual(
            try Repository.open(fixture.bare.dir).resolveRef("refs/heads/main"), second)
    }

    // MARK: - Pull

    func testPullFastForwardUpdatesBranchHeadWorktreeIndexThenUpToDate() throws {
        let fixture = try LocalRemoteFixture(label: "pull-ff")
        let second = try fixture.advance()
        let repo = try localOpen(fixture.local.dir)
        let sink = LocalRecordingProgressSink()
        let options = RemoteOptions(progress: sink, cancel: CancelToken())

        let outcome = try repo.pull(remote: .named("origin"), options: options)
        XCTAssertEqual(
            outcome, .fastForwarded(branch: "main", from: fixture.first, to: second))
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), second)
        XCTAssertEqual(repo.headOid, second)
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), second)
        XCTAssertEqual(fixture.local.read("b.txt"), "two\n")
        XCTAssertTrue(try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
        let phases = sink.recorded.map(\.phase)
        XCTAssertTrue(phases.contains("pull: fetch"), "\(phases)")
        XCTAssertTrue(phases.contains("handshake"), "\(phases)")
        XCTAssertTrue(phases.contains("pull: fast-forward"), "\(phases)")
        XCTAssertTrue(phases.contains("done"), "\(phases)")

        let again = try repo.pull(remote: .url(fixture.bare.dir), options: options)
        XCTAssertEqual(again, .upToDate)
        XCTAssertEqual(repo.headOid, second)
    }

    func testPullDivergedReportsAheadBehindWithoutMoving() throws {
        let fixture = try LocalRemoteFixture(label: "pull-diverged")
        let second = try fixture.advance()
        fixture.local.write("local.txt", "mine\n")
        fixture.local.commitAll("local only")
        let localTip = fixture.local.gitOut(["rev-parse", "HEAD"])
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        let outcome = try repo.pull(remote: .url(fixture.bare.dir), options: options)
        XCTAssertEqual(outcome, .diverged(ahead: 1, behind: 1))
        XCTAssertEqual(repo.headOid, localTip)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), localTip)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), second)
        XCTAssertEqual(fixture.local.read("a.txt"), "one\n")
        XCTAssertFalse(fixture.local.exists("b.txt"))
    }

    func testPullDetachedNoUpstreamMissingRemoteAndBareErrors() throws {
        let origin = TestRepo(label: "pull-states-origin")
        origin.write("a.txt", "one\n")
        origin.commitAll("first")
        let first = origin.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "pull-states-bare", bare: true)
        origin.gitOk(["remote", "add", "origin", bare.dir])
        origin.gitOk(["push", "origin", "main"])

        let detached = TestRepo(label: "pull-detached")
        detached.write("d.txt", "detached\n")
        detached.commitAll("base")
        detached.gitOk(["checkout", "--detach"])
        let detachedHead = detached.gitOut(["rev-parse", "HEAD"])
        let detachedRepo = try localOpen(detached.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let detachedOutcome = try detachedRepo.pull(
            remote: .url(bare.dir), options: options)
        XCTAssertEqual(detachedOutcome, .detachedHead)
        XCTAssertEqual(detachedRepo.headOid, detachedHead)
        XCTAssertNil(detachedRepo.branchName)

        let noUpstream = TestRepo(label: "pull-no-upstream")
        noUpstream.write("n.txt", "base\n")
        noUpstream.commitAll("base")
        let noUpstreamHead = noUpstream.gitOut(["rev-parse", "HEAD"])
        let noUpstreamRepo = try localOpen(noUpstream.dir)
        let noUpstreamOutcome = try noUpstreamRepo.pull(
            remote: .url(bare.dir), options: options)
        XCTAssertEqual(noUpstreamOutcome, .noUpstream)
        XCTAssertEqual(noUpstreamRepo.headOid, noUpstreamHead)

        let missing = tempParent() + "/pull-missing-\(nextTempNumber())"
        XCTAssertThrowsError(
            try noUpstreamRepo.pull(remote: .url(missing), options: options)
        ) { error in
            assertObjectError(error, contains: "does not exist")
        }

        let bareRepo = try localOpen(bare.dir)
        XCTAssertThrowsError(
            try bareRepo.pull(remote: .url(bare.dir), options: options)
        ) { error in
            assertObjectError(error, contains: "bare")
        }
    }

    func testPullDirtyConflictLeavesWorktreeIndexAndHeadUnchanged() throws {
        let fixture = try LocalRemoteFixture(label: "pull-dirty")
        let second = try fixture.advance(file: "a.txt", contents: "two\n")
        fixture.local.write("a.txt", "dirty local edit\n")
        let indexBefore = fixture.local.indexBytes()
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        XCTAssertThrowsError(
            try repo.pull(remote: .url(fixture.bare.dir), options: options)
        ) { error in
            guard case GitError.checkoutConflict(let paths) = error else {
                return XCTFail("expected checkoutConflict, got \(error)")
            }
            XCTAssertEqual(paths, ["a.txt"])
        }
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), second)
        XCTAssertEqual(fixture.local.read("a.txt"), "dirty local edit\n")
        XCTAssertEqual(fixture.local.indexBytes(), indexBefore)
    }

    func testPullRollsBackWorktreeIndexWhenBranchRefUpdateFails() throws {
        let fixture = try LocalRemoteFixture(label: "pull-rollback")
        let second = try fixture.advance()
        let indexBefore = fixture.local.indexBytes()
        let lockPath = fixture.local.dir + "/.git/refs/heads/main.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lockPath))
        defer { try? FileManager.default.removeItem(atPath: lockPath) }
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        XCTAssertThrowsError(
            try repo.pull(remote: .url(fixture.bare.dir), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("locked"), message)
        }
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertEqual(fixture.local.read("a.txt"), "one\n")
        XCTAssertFalse(fixture.local.exists("b.txt"), "new file must be rolled back")
        XCTAssertEqual(fixture.local.indexBytes(), indexBefore)
        XCTAssertTrue(try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)

        try FileManager.default.removeItem(atPath: lockPath)
        let retried = try repo.pull(remote: .url(fixture.bare.dir), options: options)
        XCTAssertEqual(
            retried, .fastForwarded(branch: "main", from: fixture.first, to: second))
        XCTAssertEqual(fixture.local.read("b.txt"), "two\n")
    }

    func testPullRefusesSymlinkedParentAndNonCommitUpstream() throws {
        let fixture = try LocalRemoteFixture(label: "pull-symlink")
        _ = try fixture.advance(file: "linkdir/file.txt", contents: "from origin\n")
        let outside = makeTempDir("pull-outside")
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try Data("outside secret\n".utf8).write(
            to: URL(fileURLWithPath: outside + "/file.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: fixture.local.dir + "/linkdir", withDestinationPath: outside)
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        XCTAssertThrowsError(
            try repo.pull(remote: .url(fixture.bare.dir), options: options)
        ) { error in
            guard case GitError.invalidPath = error else {
                return XCTFail("expected invalidPath, got \(error)")
            }
        }
        XCTAssertEqual(
            try String(contentsOfFile: outside + "/file.txt", encoding: .utf8),
            "outside secret\n")
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        let linkStat = try XCTUnwrap(lstatPath(fixture.local.dir + "/linkdir"))
        XCTAssertEqual(linkStat.mode & 0o170000, 0o120000)

        // Non-commit upstream tracking tip is rejected clearly and safely.
        let bareRepo = try Repository.open(fixture.bare.dir)
        let blob = try bareRepo.objectStore.writeBlob(Array("blob upstream\n".utf8))
        try bareRepo.writeRefFile("refs/heads/blobonly", hex: blob)
        fixture.local.gitOk(["config", "branch.main.remote", "origin"])
        fixture.local.gitOk(["config", "branch.main.merge", "refs/heads/blobonly"])
        XCTAssertThrowsError(
            try repo.pull(remote: .named("origin"), options: options)
        ) { error in
            assertObjectError(error, contains: "does not point at a commit")
        }
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertEqual(fixture.local.read("a.txt"), "one\n")
    }

    func testPullUnbornBranchAdoptsUpstreamTip() throws {
        let origin = TestRepo(label: "pull-unborn-origin")
        origin.write("a.txt", "one\n")
        origin.commitAll("first")
        let first = origin.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "pull-unborn-bare", bare: true)
        origin.gitOk(["remote", "add", "origin", bare.dir])
        origin.gitOk(["push", "origin", "main"])

        let local = TestRepo(label: "pull-unborn-local")
        local.gitOk(["config", "remote.origin.url", bare.dir])
        local.gitOk(["config", "branch.main.remote", "origin"])
        local.gitOk(["config", "branch.main.merge", "refs/heads/main"])
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let outcome = try repo.pull(remote: .named("origin"), options: options)
        XCTAssertEqual(outcome, .fastForwarded(branch: "main", from: "", to: first))
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), first)
        XCTAssertEqual(repo.headOid, first)
        XCTAssertEqual(local.read("a.txt"), "one\n")
        XCTAssertTrue(try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
    }

    func testPullCarriesOverUnrelatedDirtyFile() throws {
        let fixture = try LocalRemoteFixture(label: "pull-carryover")
        let second = try fixture.advance()
        fixture.local.write("dirty.txt", "carry me\n")
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let outcome = try repo.pull(remote: .url(fixture.bare.dir), options: options)
        XCTAssertEqual(
            outcome, .fastForwarded(branch: "main", from: fixture.first, to: second))
        XCTAssertEqual(fixture.local.read("b.txt"), "two\n")
        XCTAssertEqual(fixture.local.read("dirty.txt"), "carry me\n")
    }

    // MARK: - Review blocker regression tests

    func testPullFastForwardHandlesFileToDirectoryAndDirectoryToFile() throws {
        // Old file "a" -> new directory "a/b".
        let fileToDir = try LocalRemoteFixture(
            label: "pull-file-to-dir", file: "a", contents: "one\n")
        let fileToDirSecond = try fileToDir.advanceReplacing(
            remove: ["a"], add: [("a/b", "in dir\n")])
        let repo1 = try localOpen(fileToDir.local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let outcome1 = try repo1.pull(remote: .url(fileToDir.bare.dir), options: options)
        XCTAssertEqual(
            outcome1,
            .fastForwarded(branch: "main", from: fileToDir.first, to: fileToDirSecond))
        XCTAssertEqual(repo1.headOid, fileToDirSecond)
        XCTAssertEqual(repo1.resolveRef("refs/heads/main"), fileToDirSecond)
        let aStat = try XCTUnwrap(lstatPath(fileToDir.local.dir + "/a"))
        XCTAssertEqual(aStat.mode & 0o170000, 0o040000)
        XCTAssertEqual(fileToDir.local.read("a/b"), "in dir\n")
        XCTAssertTrue(try repo1.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)

        // Old directory "a/b" -> new file "a".
        let dirToFile = try LocalRemoteFixture(
            label: "pull-dir-to-file", file: "a/b", contents: "old nested\n")
        let dirToFileSecond = try dirToFile.advanceReplacing(
            remove: ["a"], add: [("a", "now file\n")])
        let repo2 = try localOpen(dirToFile.local.dir)
        let outcome2 = try repo2.pull(remote: .url(dirToFile.bare.dir), options: options)
        XCTAssertEqual(
            outcome2,
            .fastForwarded(branch: "main", from: dirToFile.first, to: dirToFileSecond))
        XCTAssertEqual(repo2.headOid, dirToFileSecond)
        let nowFileStat = try XCTUnwrap(lstatPath(dirToFile.local.dir + "/a"))
        XCTAssertEqual(nowFileStat.mode & 0o170000, 0o100000)
        XCTAssertEqual(dirToFile.local.read("a"), "now file\n")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dirToFile.local.dir + "/a/b"))
        XCTAssertTrue(try repo2.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
    }

    func testPullRollbackRestoresFileDirectoryTransitionsOnRefFailure() throws {
        let options = RemoteOptions(cancel: CancelToken())

        // File -> dir rollback.
        let fileToDir = try LocalRemoteFixture(
            label: "rollback-file-to-dir", file: "a", contents: "one\n")
        _ = try fileToDir.advanceReplacing(
            remove: ["a"], add: [("a/b", "in dir\n")])
        let fileIndexBefore = fileToDir.local.indexBytes()
        let lock1 = fileToDir.local.dir + "/.git/refs/heads/main.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lock1))
        defer { try? FileManager.default.removeItem(atPath: lock1) }
        let repo1 = try localOpen(fileToDir.local.dir)
        XCTAssertThrowsError(
            try repo1.pull(remote: .url(fileToDir.bare.dir), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("locked"), message)
        }
        XCTAssertEqual(repo1.headOid, fileToDir.first)
        XCTAssertEqual(repo1.resolveRef("refs/heads/main"), fileToDir.first)
        let restoredFileStat = try XCTUnwrap(lstatPath(fileToDir.local.dir + "/a"))
        XCTAssertEqual(restoredFileStat.mode & 0o170000, 0o100000)
        XCTAssertEqual(fileToDir.local.read("a"), "one\n")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fileToDir.local.dir + "/a/b"))
        XCTAssertEqual(fileToDir.local.indexBytes(), fileIndexBefore)
        XCTAssertTrue(try repo1.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)

        // Dir -> file rollback.
        let dirToFile = try LocalRemoteFixture(
            label: "rollback-dir-to-file", file: "a/b", contents: "one\n")
        _ = try dirToFile.advanceReplacing(
            remove: ["a"], add: [("a", "now file\n")])
        let dirIndexBefore = dirToFile.local.indexBytes()
        let lock2 = dirToFile.local.dir + "/.git/refs/heads/main.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lock2))
        defer { try? FileManager.default.removeItem(atPath: lock2) }
        let repo2 = try localOpen(dirToFile.local.dir)
        XCTAssertThrowsError(
            try repo2.pull(remote: .url(dirToFile.bare.dir), options: options)
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("locked"), message)
        }
        XCTAssertEqual(repo2.headOid, dirToFile.first)
        XCTAssertEqual(repo2.resolveRef("refs/heads/main"), dirToFile.first)
        let restoredDirStat = try XCTUnwrap(lstatPath(dirToFile.local.dir + "/a"))
        XCTAssertEqual(restoredDirStat.mode & 0o170000, 0o040000)
        XCTAssertEqual(dirToFile.local.read("a/b"), "one\n")
        XCTAssertEqual(dirToFile.local.indexBytes(), dirIndexBefore)
        XCTAssertTrue(try repo2.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
    }

    func testPullCarriesOverStagedAndUnrelatedDirtyWork() throws {
        let fixture = try LocalRemoteFixture(label: "pull-staged-carryover")
        let second = try fixture.advance()
        fixture.local.write("staged.txt", "staged content\n")
        fixture.local.gitOk(["add", "staged.txt"])
        fixture.local.write("dirty.txt", "dirty content\n")
        let repo = try localOpen(fixture.local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        let outcome = try repo.pull(remote: .url(fixture.bare.dir), options: options)
        XCTAssertEqual(
            outcome, .fastForwarded(branch: "main", from: fixture.first, to: second))
        XCTAssertEqual(fixture.local.read("b.txt"), "two\n")
        XCTAssertEqual(fixture.local.read("staged.txt"), "staged content\n")
        XCTAssertEqual(fixture.local.read("dirty.txt"), "dirty content\n")
        let status = try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken())
        let staged = try XCTUnwrap(status.first { $0.path == "staged.txt" })
        XCTAssertEqual(staged.indexStatus, .added)
        XCTAssertEqual(staged.worktreeStatus, .unmodified)
        let dirty = try XCTUnwrap(status.first { $0.path == "dirty.txt" })
        XCTAssertEqual(dirty.worktreeStatus, .untracked)
    }

    func testPushDeletionRollbackRestoresNestedLooseRefAndDirOnFailedUpdate() throws {
        let local = TestRepo(label: "del-rollback-local")
        local.write("a.txt", "one\n")
        local.commitAll("first")
        let first = local.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "del-rollback-bare", bare: true)
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        _ = try repo.push(remote: .url(bare.dir), refspecs: ["main:main"], options: options)
        _ = try repo.push(
            remote: .url(bare.dir),
            refspecs: ["main:refs/heads/feature/day-1"],
            options: options)
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/feature/day-1"), first)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: bare.dir + "/refs/heads/feature/day-1"))

        local.write("b.txt", "two\n")
        local.commitAll("second")
        // Make refs/heads/zblocked a non-empty directory so renaming its
        // lock file into place fails after the deletion has committed.
        let blockedDir = bare.dir + "/refs/heads/zblocked"
        try FileManager.default.createDirectory(
            atPath: blockedDir, withIntermediateDirectories: true)
        try Data("blocked\n".utf8).write(
            to: URL(fileURLWithPath: blockedDir + "/keep"))

        let outcome = try repo.push(
            remote: .url(bare.dir),
            refspecs: [":refs/heads/feature/day-1", "main:refs/heads/zblocked"],
            options: options)
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertTrue(outcome.refs.allSatisfy { !$0.accepted })
        XCTAssertEqual(
            bareHandle.resolveRef("refs/heads/feature/day-1"), first,
            "deleted nested ref must be restored after rollback")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: bare.dir + "/refs/heads/feature/day-1"))
        XCTAssertNil(bareHandle.resolveRef("refs/heads/zblocked"))
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), first)
    }

    func testPushPackedDeletionRollbackAndPackedTagPeeledLine() throws {
        let local = TestRepo(label: "packed-del-local")
        local.write("a.txt", "one\n")
        local.commitAll("first")
        let first = local.gitOut(["rev-parse", "HEAD"])
        local.gitOk(["branch", "feature/day-1"])
        local.gitOk(["tag", "-a", "v1", "-m", "release"])
        let tagOid = local.gitOut(["rev-parse", "refs/tags/v1"])
        let bare = TestRepo(label: "packed-del-bare", bare: true)
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        for refspec in [
            "main:main", "refs/heads/feature/day-1:refs/heads/feature/day-1",
            "refs/tags/v1:refs/tags/v1",
        ] {
            let push = try repo.push(
                remote: .url(bare.dir), refspecs: [refspec], options: options)
            XCTAssertTrue(push.refs.first?.accepted ?? false, refspec)
        }
        bare.gitOk(["pack-refs", "--all", "--prune"])
        let packedBefore = try String(
            contentsOfFile: bare.dir + "/packed-refs", encoding: .utf8)
        XCTAssertTrue(packedBefore.contains("refs/tags/v1"))
        XCTAssertTrue(packedBefore.contains("^\(first)"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: bare.dir + "/refs/heads/feature/day-1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bare.dir + "/refs/heads/main"))

        // Packed-only deletion rollback: delete nested packed ref and fail
        // the later update; packed-refs must stay byte-identical.
        local.write("b.txt", "two\n")
        local.commitAll("second")
        let blockedDir = bare.dir + "/refs/heads/zblocked"
        try FileManager.default.createDirectory(
            atPath: blockedDir, withIntermediateDirectories: true)
        try Data("blocked\n".utf8).write(
            to: URL(fileURLWithPath: blockedDir + "/keep"))
        let rollbackOutcome = try repo.push(
            remote: .url(bare.dir),
            refspecs: [":refs/heads/feature/day-1", "main:refs/heads/zblocked"],
            options: options)
        XCTAssertTrue(rollbackOutcome.unpackOk)
        XCTAssertTrue(rollbackOutcome.refs.allSatisfy { !$0.accepted })
        let packedAfterRollback = try String(
            contentsOfFile: bare.dir + "/packed-refs", encoding: .utf8)
        XCTAssertEqual(packedAfterRollback, packedBefore)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: bare.dir + "/refs/heads/feature/day-1"))
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/feature/day-1"), first)
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/v1"), tagOid)

        // Successful packed annotated-tag deletion removes its peeled line
        // while preserving unrelated packed refs.
        let deleteTag = try repo.push(
            remote: .url(bare.dir), refspecs: [":refs/tags/v1"], options: options)
        XCTAssertTrue(deleteTag.unpackOk)
        XCTAssertTrue(deleteTag.refs.first?.accepted ?? false)
        XCTAssertNil(bareHandle.resolveRef("refs/tags/v1"))
        let packedAfterDelete = try String(
            contentsOfFile: bare.dir + "/packed-refs", encoding: .utf8)
        XCTAssertFalse(packedAfterDelete.contains("refs/tags/v1"))
        XCTAssertFalse(packedAfterDelete.contains("^\(first)"))
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), first)
    }

    func testPushPackedRefsLockContentionFailsCleanly() throws {
        let seed = TestRepo(label: "packed-lock-seed")
        seed.write("a.txt", "one\n")
        seed.commitAll("first")
        let first = seed.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "packed-lock-bare", bare: true)
        let local = TestRepo(label: "packed-lock-local", initialize: false)
        local.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, local.dir])
        local.configure()
        // Seed the bare remote via CLI (empty bare clone has no refs).
        seed.gitOk(["remote", "add", "origin", bare.dir])
        seed.gitOk(["push", "origin", "main"])
        local.gitOk(["fetch", "origin"])
        local.gitOk(["reset", "--hard", "origin/main"])
        local.write("b.txt", "two\n")
        local.commitAll("second")
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        let packedLock = bare.dir + "/packed-refs.lock"
        try Data("contended\n".utf8).write(to: URL(fileURLWithPath: packedLock))
        defer { try? FileManager.default.removeItem(atPath: packedLock) }
        let outcome = try repo.push(
            remote: .url(bare.dir), refspecs: [":main"], options: options)
        XCTAssertTrue(outcome.unpackOk)
        let ref = try XCTUnwrap(outcome.refs.first { $0.refName == "refs/heads/main" })
        XCTAssertFalse(ref.accepted)
        XCTAssertTrue(ref.message?.contains("locked") ?? false, "\(String(describing: ref.message))")
        XCTAssertTrue(FileManager.default.fileExists(atPath: packedLock))
        XCTAssertEqual(
            try Repository.open(bare.dir).resolveRef("refs/heads/main"), first)
    }

    func testUnforcedBranchPushRejectsBlobTreeTagToBlobAndMalformedCommit() throws {
        let local = TestRepo(label: "noncommit-local")
        local.write("a.txt", "one\n")
        local.commitAll("first")
        let first = local.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "noncommit-bare", bare: true)
        let repo = try localOpen(local.dir)
        let localHandle = try Repository.open(local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        _ = try repo.push(remote: .url(bare.dir), refspecs: ["main:main"], options: options)
        let bareHandle = try Repository.open(bare.dir)

        let blob = try localHandle.objectStore.writeBlob(Array("blob data\n".utf8))
        var treeData = Data("100644 data.txt\0".utf8)
        treeData.append(contentsOf: try XCTUnwrap(GitHash.hexToBytes(blob)))
        let tree = try localHandle.objectStore.writeObject(type: "tree", data: treeData)
        let tagToBlobData = Data(
            "object \(blob)\ntype blob\ntag blobtag\ntagger T <t@example.com> 1700000000 +0000\n\nmsg\n".utf8)
        let tagToBlob = try localHandle.objectStore.writeObject(
            type: "tag", data: tagToBlobData)
        let nestedTagData = Data(
            "object \(tagToBlob)\ntype tag\ntag nested\ntagger T <t@example.com> 1700000000 +0000\n\nmsg\n".utf8)
        let nestedTag = try localHandle.objectStore.writeObject(
            type: "tag", data: nestedTagData)
        let malformedCommit = try localHandle.objectStore.writeObject(
            type: "commit", data: Data("not a valid commit\n".utf8))

        for (label, oid, refspec) in [
            ("blob", blob, "\(blob):main"),
            ("tree", tree, "\(tree):main"),
            ("nested tag-to-blob", nestedTag, "\(nestedTag):main"),
            ("malformed commit", malformedCommit, "\(malformedCommit):main"),
            ("forced blob", blob, "+\(blob):main"),
        ] {
            let outcome = try repo.push(
                remote: .url(bare.dir), refspecs: [refspec], options: options)
            XCTAssertEqual(outcome.packBytes, 0, label)
            let ref = try XCTUnwrap(outcome.refs.first, label)
            XCTAssertFalse(ref.accepted, label)
            XCTAssertEqual(ref.message, "not a commit", label)
            XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), first, label)
        }
        // Creating an unforced branch with a non-commit object is rejected too.
        let createOutcome = try repo.push(
            remote: .url(bare.dir), refspecs: ["\(blob):newbranch"], options: options)
        XCTAssertFalse(createOutcome.refs.first?.accepted ?? true)
        XCTAssertNil(bareHandle.resolveRef("refs/heads/newbranch"))

        // Valid lightweight and annotated tag pushes are unaffected.
        local.gitOk(["tag", "light", first])
        local.gitOk(["tag", "-a", "v1", "-m", "release"])
        let v1 = local.gitOut(["rev-parse", "refs/tags/v1"])
        let lightPush = try repo.push(
            remote: .url(bare.dir),
            refspecs: ["refs/tags/light:refs/tags/light"],
            options: options)
        XCTAssertTrue(lightPush.refs.first?.accepted ?? false)
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/light"), first)
        let tagPush = try repo.push(
            remote: .url(bare.dir),
            refspecs: ["refs/tags/v1:refs/tags/v1"],
            options: options)
        XCTAssertTrue(tagPush.refs.first?.accepted ?? false)
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/v1"), v1)
        XCTAssertTrue(bareHandle.objectStore.hasObject(v1))
        XCTAssertEqual(try bareHandle.peelToCommit(v1), first)
    }

    func testPushMixedAcceptedAndRejectedOnlyPacksAcceptedObjects() throws {
        let local = TestRepo(label: "mixed-local")
        local.write("a.txt", "one\n")
        local.commitAll("first")
        let first = local.gitOut(["rev-parse", "HEAD"])
        local.write("b.txt", "two\n")
        local.commitAll("second")
        let second = local.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "mixed-bare", bare: true)
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())
        _ = try repo.push(remote: .url(bare.dir), refspecs: ["main:main"], options: options)
        _ = try repo.push(remote: .url(bare.dir), refspecs: ["main:feature"], options: options)

        local.gitOk(["checkout", "-b", "accepted", second])
        local.write("accepted.txt", "accepted-only\n")
        local.commitAll("accepted tip")
        let acceptedTip = local.gitOut(["rev-parse", "HEAD"])
        local.gitOk(["checkout", "-b", "rejected", first])
        local.write("rejected.txt", "rejected-only\n")
        local.commitAll("rejected tip")
        let rejectedTip = local.gitOut(["rev-parse", "HEAD"])
        let rejectedBlob = local.gitOut(["rev-parse", "rejected:rejected.txt"])
        XCTAssertNotEqual(acceptedTip, rejectedTip)

        let outcome = try repo.push(
            remote: .url(bare.dir),
            refspecs: ["accepted:main", "rejected:feature"],
            options: options)
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertGreaterThan(outcome.packBytes, 0)
        let acceptedRef = try XCTUnwrap(
            outcome.refs.first { $0.refName == "refs/heads/main" })
        XCTAssertTrue(acceptedRef.accepted)
        let rejectedRef = try XCTUnwrap(
            outcome.refs.first { $0.refName == "refs/heads/feature" })
        XCTAssertFalse(rejectedRef.accepted)
        XCTAssertEqual(rejectedRef.message, "non-fast-forward")
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), acceptedTip)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/feature"), second)
        XCTAssertTrue(bareHandle.objectStore.hasObject(acceptedTip))
        XCTAssertFalse(
            bareHandle.objectStore.hasObject(rejectedTip),
            "rejected refspec tip must not be uploaded")
        XCTAssertFalse(
            bareHandle.objectStore.hasObject(rejectedBlob),
            "objects only reachable from rejected refspec must not be uploaded")
    }

    func testPushSourceRefspecValidationAndTagChainDepth() throws {
        let local = TestRepo(label: "push-validate-local")
        local.write("a.txt", "one\n")
        local.commitAll("first")
        let first = local.gitOut(["rev-parse", "HEAD"])
        let bare = TestRepo(label: "push-validate-bare", bare: true)
        let repo = try localOpen(local.dir)
        let options = RemoteOptions(cancel: CancelToken())

        for bad in [
            "../escape:refs/heads/x", "refs/heads/../evil:refs/heads/x",
            "bad..name:refs/heads/x", "refs/heads/bad name:refs/heads/x",
            "refs/tags/../x:refs/tags/x",
        ] {
            XCTAssertThrowsError(
                try repo.push(remote: .url(bare.dir), refspecs: [bad], options: options),
                bad)
        }
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertNil(bareHandle.resolveRef("refs/heads/x"))
        XCTAssertNil(bareHandle.resolveRef("refs/tags/x"))

        let handle = try Repository.open(local.dir)
        func writeTag(target: String, targetType: String, name: String) throws -> String {
            let body = "object \(target)\ntype \(targetType)\ntag \(name)\ntagger T <t@example.com> 1700000000 +0000\n\nmsg\n"
            return try handle.objectStore.writeObject(type: "tag", data: Data(body.utf8))
        }
        var current = first
        var currentType = "commit"
        var chain: [String] = []
        for index in 1...16 {
            current = try writeTag(target: current, targetType: currentType, name: "t\(index)")
            currentType = "tag"
            chain.append(current)
        }
        let sixteenTags = current
        let okOutcome = try repo.push(
            remote: .url(bare.dir),
            refspecs: ["\(sixteenTags):refs/tags/depth16"],
            options: options)
        XCTAssertTrue(okOutcome.refs.first?.accepted ?? false)
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/depth16"), sixteenTags)

        let seventeenTags = try writeTag(
            target: sixteenTags, targetType: "tag", name: "t17")
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(bare.dir),
                refspecs: ["\(seventeenTags):refs/tags/depth17"],
                options: options)
        ) { error in
            assertObjectError(error, contains: "tag chain too deep")
        }
        XCTAssertNil(bareHandle.resolveRef("refs/tags/depth17"))
    }
}

private func tempParent() -> String {
    NSTemporaryDirectory().hasSuffix("/")
        ? String(NSTemporaryDirectory().dropLast())
        : NSTemporaryDirectory()
}
