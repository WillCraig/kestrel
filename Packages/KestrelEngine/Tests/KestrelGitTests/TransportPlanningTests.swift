import XCTest
import Foundation
@testable import KestrelGit

/// Pure planning/request/response logic from transport.rs exercised
/// without network or processes (network transport itself is S9).
final class TransportPlanningTests: XCTestCase {
    func testParseAdvertisedRefsFiltersHeadAndPeeled() {
        let refs = parseAdvertisedRefs([
            "2dd7061abb741054a95af65aa5c92202001c455e HEAD\0multi_ack",
            "2dd7061abb741054a95af65aa5c92202001c455e refs/heads/main",
            "63ee45a4c99e7c510b41e495c7234abef538d106 refs/tags/v1",
            "1111111111111111111111111111111111111111 refs/tags/v1^{}",
        ])
        XCTAssertEqual(refs["refs/heads/main"], "2dd7061abb741054a95af65aa5c92202001c455e")
        XCTAssertEqual(refs["refs/tags/v1"], "63ee45a4c99e7c510b41e495c7234abef538d106")
        XCTAssertNil(refs["HEAD"])
        XCTAssertNil(refs["refs/tags/v1^{}"])
    }

    func testPushRefspecPlanningAndNonFastForwardCheck() throws {
        let repo = TestRepo()
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = try XCTUnwrap(try repo.open().headOid)
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let second = try XCTUnwrap(try repo.open().headOid)
        let handle = try repo.open()

        let specs = try parsePushRefspecs(repo: handle, refspecs: ["+main:refs/heads/main"])
        XCTAssertEqual(specs.count, 1)
        XCTAssertEqual(specs[0].srcOid, second)
        XCTAssertEqual(specs[0].dst, "refs/heads/main")
        XCTAssertTrue(specs[0].force)

        let defaultSpec = try defaultPushSpec(repo: handle)
        XCTAssertEqual(defaultSpec.srcOid, second)
        XCTAssertEqual(defaultSpec.dst, "refs/heads/main")
        XCTAssertFalse(defaultSpec.force)

        XCTAssertThrowsError(try parsePushRefspecs(repo: handle, refspecs: ["main:"]))
        XCTAssertFalse(isAncestorOf(repo: handle, ancestor: second, descendant: first))
        XCTAssertTrue(isAncestorOf(repo: handle, ancestor: first, descendant: second))

        // Objects reachable from second but not first: one commit + tree + blob.
        let objects = try collectPushObjects(repo: handle, tips: [second], hide: [first])
        XCTAssertTrue(objects.contains(second))
        XCTAssertFalse(objects.contains(first))
        let pack = try buildPack(repo: handle, objects: objects)
        XCTAssertEqual(Array(pack.prefix(4)), Array("PACK".utf8))
        XCTAssertEqual(pack.count >= 32, true)
        // Pack trailer is SHA-1 over the preceding bytes.
        let body = Array(pack.dropLast(20))
        XCTAssertEqual(Array(pack.suffix(20)), GitHash.sha1(body))
    }

    func testPushObjectCollectionTagAugmentAndPackBuildHonorCancellation() throws {
        let repo = TestRepo()
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        let first = try XCTUnwrap(handle.resolveRef("refs/heads/main"))
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let second = try XCTUnwrap(handle.resolveRef("refs/heads/main"))

        let cancelled = CancelToken()
        cancelled.cancel()
        XCTAssertThrowsError(
            try collectPushObjects(
                repo: handle, tips: [second], hide: [first], cancel: cancelled)
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        var tagChain: [String] = []
        XCTAssertThrowsError(
            try collectTagChain(
                repo: handle, id: second, ordered: &tagChain, cancel: cancelled)
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        var objects = try collectPushObjects(repo: handle, tips: [second], hide: [first])
        do {
            try augmentPushObjectsWithNonCommitTips(
                repository: handle, tips: [second], objects: &objects, cancel: cancelled)
            XCTFail("expected cancellation")
        } catch {
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        var treeSeen = Set<String>()
        var treeObjects: [String] = []
        let treeId = try handle.peelToTree(second)
        XCTAssertThrowsError(
            try collectTree(
                repo: handle, treeId: treeId, seen: &treeSeen,
                ordered: &treeObjects, cancel: cancelled)
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertThrowsError(
            try buildPack(repo: handle, objects: objects, cancel: cancelled)
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
    }

    func testPullCheckoutCancellationLeavesRepositoryUntouched() throws {
        let repo = TestRepo(label: "pull-checkout-cancel")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = repo.gitOut(["rev-parse", "HEAD"])
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let second = repo.gitOut(["rev-parse", "HEAD"])
        repo.gitOk(["reset", "--hard", first])
        let handle = try repo.open()

        let cancelled = CancelToken()
        cancelled.cancel()
        XCTAssertThrowsError(
            try handle.checkoutTreeForPullFastForward(
                tip: second,
                branchFullName: "refs/heads/main",
                expectedOldOid: first,
                cancel: cancelled)
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertEqual(handle.headOid, first)
        XCTAssertEqual(handle.resolveRef("refs/heads/main"), first)
        XCTAssertEqual(
            try String(contentsOfFile: repo.dir + "/a.txt", encoding: .utf8), "one\n")
    }

    func testUnavailableTransportIsHonest() throws {
        let repo = TestRepo()
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let handle = try repo.open()
        XCTAssertFalse(handle.remoteTransport.isAvailable)
        let options = RemoteOptions(cancel: CancelToken())
        XCTAssertThrowsError(try handle.fetch(remote: .url(repo.dir), options: options)) { e in
            guard case GitError.object(let m) = e else {
                return XCTFail("expected honest transport error, got \(e)")
            }
            XCTAssertTrue(m.contains("unavailable"))
        }
        XCTAssertThrowsError(try handle.pull(remote: .url(repo.dir), options: options))
        XCTAssertThrowsError(try handle.push(remote: .url(repo.dir), refspecs: [], options: options))
    }
}
