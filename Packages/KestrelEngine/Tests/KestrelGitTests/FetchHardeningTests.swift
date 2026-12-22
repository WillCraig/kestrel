import XCTest
import Foundation
@testable import KestrelGit

private func hardeningAdvertisement(_ lines: [String]) throws -> [UInt8] {
    var bytes = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
    for line in lines {
        bytes.append(contentsOf: try encodePktLine(line + "\n"))
    }
    bytes.append(contentsOf: flushPktLine)
    return bytes
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Error?

    func set(_ error: Error?) {
        lock.lock()
        value = error
        lock.unlock()
    }

    func get() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class StringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    private var port: UInt16 = 0

    func set(_ text: String) {
        lock.lock()
        value = text
        lock.unlock()
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func setPort(_ port: UInt16) {
        lock.lock()
        self.port = port
        lock.unlock()
    }

    func portValue() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return port
    }
}

/// Adversarial coverage for ref transactions, symlink-safe ref writes,
/// fast-forward validation, redirect/content-type checks and in-flight cancel.
final class FetchHardeningTests: XCTestCase {
    private func makeTwoCommitRepo(_ label: String) throws -> (TestRepo, Repository, String, String) {
        let repo = TestRepo(label: label)
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = repo.gitOut(["rev-parse", "HEAD"])
        repo.write("a.txt", "two\n")
        repo.commitAll("second")
        let second = repo.gitOut(["rev-parse", "HEAD"])
        let handle = try Repository.open(repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        return (repo, handle, first, second)
    }

    func testSymlinkedParentComponentsAreRejectedForRefWritesAndFetch() throws {
        let (repo, handle, first, _) = try makeTwoCommitRepo("symlink-refs")
        let outside = repo.dir + "/outside-refs"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: repo.dir + "/.git/refs/remotes", withDestinationPath: outside)

        XCTAssertThrowsError(
            try handle.writeRefFile("refs/remotes/origin/main", hex: first)
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outside + "/origin/main"),
            "writeRefFile must not follow symlinked ref parents")

        let advertisement = try hardeningAdvertisement(["\(first) refs/heads/main"])
        let server = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { server.stop() }
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        )
        XCTAssertEqual(server.requests.map(\.method), ["GET"])
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outside + "/origin/main"),
            "fetch must not write refs through symlinked parent components")
        XCTAssertNil(handle.resolveRef("refs/remotes/origin/main"))
    }

    func testRefTransactionRejectsConcurrentChangeAndExistingLock() throws {
        let (repo, handle, first, second) = try makeTwoCommitRepo("txn-cas")
        try handle.writeRefFile("refs/remotes/origin/main", hex: second)

        // Expected old OID is stale: a concurrent writer moved the ref first.
        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/main", oldOid: first, newOid: second)
            ])
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected GitError.refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("changed"), message)
        }
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), second)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: repo.dir + "/.git/refs/remotes/origin/main.lock"))

        // Matching expected old OID commits successfully.
        try handle.applyRefUpdatesTransactionally([
            RefUpdateRequest(
                localRef: "refs/remotes/origin/main", oldOid: second, newOid: first)
        ])
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), first)

        // A pre-existing lock on one ref fails before any rename in the set.
        let originDir = repo.dir + "/.git/refs/remotes/origin"
        try FileManager.default.createDirectory(atPath: originDir, withIntermediateDirectories: true)
        let existingLock = originDir + "/z.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: existingLock))
        XCTAssertThrowsError(
            try handle.applyRefUpdatesTransactionally([
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/a", oldOid: nil, newOid: first),
                RefUpdateRequest(
                    localRef: "refs/remotes/origin/z", oldOid: nil, newOid: first),
            ])
        )
        XCTAssertNil(handle.resolveRef("refs/remotes/origin/a"))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: originDir + "/a.lock"))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: existingLock),
            "pre-existing lock must not be removed by a failed transaction")
    }

    func testFetchLateRenameFailureRollsBackEarlierRefAndCleansLocks() throws {
        let (repo, handle, first, second) = try makeTwoCommitRepo("txn-rollback")
        try handle.writeRefFile("refs/remotes/origin/a-ok", hex: first)
        let blocked = repo.dir + "/.git/refs/remotes/origin/z-blocked"
        try FileManager.default.createDirectory(atPath: blocked, withIntermediateDirectories: true)

        let advertisement = try hardeningAdvertisement([
            "\(second) refs/heads/a-ok",
            "\(second) refs/heads/z-blocked",
        ])
        let server = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { server.stop() }

        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected GitError.refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("rolled back") || message.contains("rollback"), message)
        }
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/a-ok"), first)
        XCTAssertNil(handle.resolveRef("refs/remotes/origin/z-blocked"))
        let originDir = repo.dir + "/.git/refs/remotes/origin"
        XCTAssertFalse(FileManager.default.fileExists(atPath: originDir + "/a-ok.lock"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: originDir + "/z-blocked.lock"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocked))
    }

    func testFetchNonForceRejectsNonCommitAndMalformedCommitUpdates() throws {
        let repo = TestRepo(label: "ff-noncommit")
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        let blob = try handle.objectStore.writeBlob(Array("blob data\n".utf8))
        let malformedCommit = try handle.objectStore.writeObject(
            type: "commit", data: Data("not a valid commit\n".utf8))

        for oid in [blob, malformedCommit] {
            let advertisement = try hardeningAdvertisement(["\(oid) refs/heads/main"])
            let server = try TestHTTPServer { request in
                if request.method == "GET" {
                    return TestHTTPServer.Response(
                        status: 200,
                        headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                        body: advertisement)
                }
                return TestHTTPServer.Response(status: 500)
            }
            defer { server.stop() }
            let url = "http://127.0.0.1:\(server.port)/origin.git"
            repo.gitOk(["config", "remote.origin.url", url])
            repo.gitOk([
                "config", "remote.origin.fetch",
                "refs/heads/*:refs/remotes/origin/*",
            ])
            XCTAssertThrowsError(
                try handle.fetch(
                    remote: .named("origin"),
                    options: RemoteOptions(cancel: CancelToken()))
            )
            XCTAssertNil(
                handle.resolveRef("refs/remotes/origin/main"),
                "non-force update to object \(oid) must not write a ref")
            XCTAssertEqual(server.requests.map(\.method), ["GET"])
        }
    }

    func testFetchForcedRefspecAllowsNonCommitObjectDeliberately() throws {
        let repo = TestRepo(label: "forced-noncommit")
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        let blob = try handle.objectStore.writeBlob(Array("forced blob\n".utf8))
        let advertisement = try hardeningAdvertisement(["\(blob) refs/heads/main"])
        let server = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { server.stop() }
        repo.gitOk(["config", "remote.origin.url", "http://127.0.0.1:\(server.port)/origin.git"])
        repo.gitOk([
            "config", "remote.origin.fetch",
            "+refs/heads/*:refs/remotes/origin/*",
        ])
        let outcome = try handle.fetch(
            remote: .named("origin"),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            blob)
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), blob)

        // Deliberate Git `+` parity: forced updates also accept malformed
        // objects that non-force updates reject. Keep this behavior explicit.
        let malformed = try handle.objectStore.writeCommit(Data("not a commit\n".utf8))
        let malformedAd = try hardeningAdvertisement(["\(malformed) refs/heads/main"])
        let malformedServer = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: malformedAd)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { malformedServer.stop() }
        repo.gitOk([
            "config", "remote.origin.url",
            "http://127.0.0.1:\(malformedServer.port)/origin.git",
        ])
        let malformedOutcome = try handle.fetch(
            remote: .named("origin"),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(
            malformedOutcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            malformed)
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), malformed)
    }

    func testObjectStoreRejectsNonHexTraversalIDsAndTagTargets() throws {
        let repo = TestRepo(label: "tag-traversal")
        let handle = try repo.open()
        let escapedName = String(repeating: "e", count: 29)
        let traversal = "aa" + "../../../" + escapedName
        XCTAssertEqual(traversal.count, 40)
        let escapedPath = repo.dir + "/" + escapedName
        try Data("sentinel".utf8).write(to: URL(fileURLWithPath: escapedPath))

        XCTAssertFalse(handle.objectStore.hasObject(traversal))
        XCTAssertThrowsError(try handle.objectStore.readObject(traversal)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("object not found"), message)
            XCTAssertFalse(message.contains("inflate"), message)
            XCTAssertFalse(message.contains("checksum"), message)
        }

        let tagData = Data("object \(traversal)\ntype commit\ntag v1\n\nmsg\n".utf8)
        let tagOid = try handle.objectStore.writeObject(type: "tag", data: tagData)
        XCTAssertThrowsError(try handle.peelToCommit(tagOid)) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(
                message.contains("invalid object id") || message.contains("tag"), message)
            XCTAssertFalse(message.contains("inflate"), message)
            XCTAssertFalse(message.contains("checksum"), message)
        }

        let malformedTag = Data("object \(GitHash.emptyTreeHex)\nno-type-or-tag\n\nmsg\n".utf8)
        let malformedTagOid = try handle.objectStore.writeObject(
            type: "tag", data: malformedTag)
        XCTAssertThrowsError(try handle.peelToCommit(malformedTagOid))

        let treeOid = try handle.objectStore.writeTree(Data())
        let validCommit = "tree \(treeOid)\nauthor A <a@example.com> 1700000000 +0000\ncommitter A <a@example.com> 1700000000 +0000\n\nmsg\n"
        let commitOid = try handle.objectStore.writeCommit(Data(validCommit.utf8))
        let validTagBody = "object \(commitOid)\ntype commit\ntag v1\ntagger T <t@example.com> 1700000000 +0000\nextra-header value\n\nmessage\n"
        let validTagOid = try handle.objectStore.writeObject(
            type: "tag", data: Data(validTagBody.utf8))
        let validChainBody = "object \(validTagOid)\ntype tag\ntag chain\ntagger T <t@example.com> 1700000000 +0000\n\nchain\n"
        let validChainOid = try handle.objectStore.writeObject(
            type: "tag", data: Data(validChainBody.utf8))
        XCTAssertEqual(try handle.peelToCommit(validChainOid), commitOid)
        XCTAssertEqual(try handle.peelToTree(validChainOid), treeOid)

        let badTags = [
            "object \(commitOid)\ntype commit\ntag v1\nbad\tkey value\n\nmsg\n",
            "object \(commitOid)\ntype commit\ntag v1\nbad\u{0}key value\n\nmsg\n",
            "object \(commitOid)\ntype commit\ntag v1\ntagger T <t@example.com> 1700000000\n\nmsg\n",
            "object \(commitOid)\ntype commit\ntag v1\ntagger T <t@example.com> 1700000000 +0000 extra\n\nmsg\n",
            "object \(commitOid)\ntype commit\ntag v1\ntagger T\u{0} <t@example.com> 1700000000 +0000\n\nmsg\n",
            "object \(commitOid)\ntype commit\ntag v1\ntagger T <t@example.com> 1700000000 +0000\u{0}\n\nmsg\n",
        ]
        for body in badTags {
            let oid = try handle.objectStore.writeObject(
                type: "tag", data: Data(body.utf8))
            XCTAssertThrowsError(try handle.peelToCommit(oid), body)
        }
    }

    func testFetchNonForceRejectsMalformedCommitHeadersAndAcceptsRichHeaders() throws {
        let repo = TestRepo(label: "commit-validation")
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        let treeOid = try handle.objectStore.writeTree(Data())
        let validIdentity = "A <a@example.com> 1700000000 +0000"
        let malformed: [(String, String)] = [
            (
                "non-hex tree",
                "tree not-a-sha\nauthor \(validIdentity)\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "non-hex parent",
                "tree \(treeOid)\nparent not-a-sha\nauthor \(validIdentity)\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "missing author",
                "tree \(treeOid)\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "missing committer",
                "tree \(treeOid)\nauthor \(validIdentity)\n\nmsg\n"
            ),
            (
                "malformed author",
                "tree \(treeOid)\nauthor not-an-identity\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "continuation junk",
                "tree \(treeOid)\n junk\nauthor \(validIdentity)\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "missing timezone",
                "tree \(treeOid)\nauthor A <a@example.com> 1700000000\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "trailing identity junk",
                "tree \(treeOid)\nauthor A <a@example.com> 1700000000 +0000 extra\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "malformed timezone",
                "tree \(treeOid)\nauthor A <a@example.com> 1700000000 +000\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "missing identity separator",
                "tree \(treeOid)\nauthor A <a@example.com>1700000000 +0000\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "NUL in author name",
                "tree \(treeOid)\nauthor A\u{0}B <a@example.com> 1700000000 +0000\ncommitter \(validIdentity)\n\nmsg\n"
            ),
            (
                "control in author email",
                "tree \(treeOid)\nauthor A <a@ex\u{7f}ample.com> 1700000000 +0000\ncommitter \(validIdentity)\n\nmsg\n"
            ),
        ]

        for (label, body) in malformed {
            let oid = try handle.objectStore.writeObject(type: "commit", data: Data(body.utf8))
            let advertisement = try hardeningAdvertisement(["\(oid) refs/heads/main"])
            let server = try TestHTTPServer { request in
                if request.method == "GET" {
                    return TestHTTPServer.Response(
                        status: 200,
                        headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                        body: advertisement)
                }
                return TestHTTPServer.Response(status: 500)
            }
            defer { server.stop() }
            repo.gitOk([
                "config", "remote.origin.url",
                "http://127.0.0.1:\(server.port)/origin.git",
            ])
            repo.gitOk([
                "config", "remote.origin.fetch",
                "refs/heads/*:refs/remotes/origin/*",
            ])
            XCTAssertThrowsError(
                try handle.fetch(
                    remote: .named("origin"),
                    options: RemoteOptions(cancel: CancelToken())),
                "expected malformed commit rejection: \(label)")
            XCTAssertNil(
                handle.resolveRef("refs/remotes/origin/main"),
                "malformed commit must not update ref: \(label)")
        }

        // Valid commit with standard optional headers plus multiline
        // gpgsig and mergetag headers.
        let parentBody = "tree \(treeOid)\nauthor \(validIdentity)\ncommitter \(validIdentity)\n\nparent\n"
        let parentOid = try handle.objectStore.writeCommit(Data(parentBody.utf8))
        let richLines = [
            "tree \(treeOid)",
            "parent \(parentOid)",
            "author \(validIdentity)",
            "committer \(validIdentity)",
            "encoding UTF-8",
            "gpgsig -----BEGIN PGP SIGNATURE-----",
            " Version: test",
            " ",
            " abcdef",
            " -----END PGP SIGNATURE-----",
            "mergetag object \(parentOid)",
            " type commit",
            " tag v1",
            " tagger T <t@example.com> 1700000000 +0000",
            " ",
            " merged",
            "",
            "rich commit message",
        ]
        let richBody = richLines.joined(separator: "\n") + "\n"
        let richOid = try handle.objectStore.writeCommit(Data(richBody.utf8))
        let info = try handle.commitInfo(richOid)
        XCTAssertEqual(info.treeOid, treeOid)
        XCTAssertEqual(info.parents, [parentOid])
        XCTAssertEqual(info.author.name, "A")
        XCTAssertEqual(info.committer.email, "a@example.com")
        XCTAssertTrue(info.message.contains("rich commit message"))

        try handle.writeRefFile("refs/remotes/origin/main", hex: parentOid)
        let advertisement = try hardeningAdvertisement(["\(richOid) refs/heads/main"])
        let server = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { server.stop() }
        repo.gitOk([
            "config", "remote.origin.url",
            "http://127.0.0.1:\(server.port)/origin.git",
        ])
        repo.gitOk([
            "config", "remote.origin.fetch",
            "refs/heads/*:refs/remotes/origin/*",
        ])
        _ = try handle.fetch(
            remote: .named("origin"),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), richOid)
    }

    func testSameOriginRedirectSucceedsAndRedirectedErrorsRedactUserinfo() throws {
        let repo = TestRepo(label: "same-origin-redirect")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = repo.gitOut(["rev-parse", "HEAD"])
        let ad = try hardeningAdvertisement(["\(first) refs/heads/main"])
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())

        let baseBox = StringBox()
        let server = try TestHTTPServer { request in
            if request.path.hasPrefix("/origin.git/info/refs") {
                return TestHTTPServer.Response(
                    status: 302,
                    headers: [
                        "Location":
                            "\(baseBox.get())/redirected/info/refs?service=git-upload-pack"
                    ])
            }
            if request.path.hasPrefix("/redirected/info/refs") {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: ad)
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { server.stop() }
        baseBox.set("http://127.0.0.1:\(server.port)")
        let outcome = try handle.fetch(
            remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            first)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertTrue(server.requests[1].path.hasPrefix("/redirected/info/refs"))

        let secretBox = StringBox()
        let failing = try TestHTTPServer { request in
            if request.path.hasPrefix("/origin.git/info/refs") {
                return TestHTTPServer.Response(
                    status: 302,
                    headers: [
                        "Location":
                            "http://redirectuser:redirectsecret@127.0.0.1:\(secretBox.portValue())/redirected/info/refs?service=git-upload-pack"
                    ])
            }
            return TestHTTPServer.Response(status: 404, body: Array("missing".utf8))
        }
        defer { failing.stop() }
        secretBox.setPort(failing.port)
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(failing.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            let description = String(describing: error)
            XCTAssertFalse(description.contains("redirectsecret"), description)
            XCTAssertFalse(description.contains("redirectuser:"), description)
            XCTAssertFalse(description.contains("topsecret"), description)
        }
    }

    func testFetchNonForceRejectsRewindAndAcceptsFastForward() throws {
        let (repo, handle, first, second) = try makeTwoCommitRepo("ff-rewind")
        let config = repo.dir + "/.git/config"
        var text = try String(contentsOfFile: config, encoding: .utf8)
        text += "\n[remote \"origin\"]\n\tfetch = refs/heads/*:refs/remotes/origin/*\n"
        try text.write(toFile: config, atomically: true, encoding: .utf8)
        try handle.writeRefFile("refs/remotes/origin/main", hex: second)

        let rewindAd = try hardeningAdvertisement(["\(first) refs/heads/main"])
        let rewindServer = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: rewindAd)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { rewindServer.stop() }
        let rewindURL = "http://127.0.0.1:\(rewindServer.port)/origin.git"
        repo.gitOk(["config", "remote.origin.url", rewindURL])
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .named("origin"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("fast-forward"), message)
        }
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), second)

        // Moving forward from first -> second with a non-force refspec succeeds.
        try handle.writeRefFile("refs/remotes/origin/main", hex: first)
        let forwardAd = try hardeningAdvertisement(["\(second) refs/heads/main"])
        let forwardServer = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: forwardAd)
            }
            return TestHTTPServer.Response(status: 500)
        }
        defer { forwardServer.stop() }
        repo.gitOk([
            "config", "remote.origin.url",
            "http://127.0.0.1:\(forwardServer.port)/origin.git",
        ])
        _ = try handle.fetch(
            remote: .named("origin"),
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), second)
    }

    func testFetchRequiresExactContentTypeWithParametersAllowed() throws {
        let repo = TestRepo(label: "content-type")
        repo.write("a.txt", "one\n")
        repo.commitAll("first")
        let first = repo.gitOut(["rev-parse", "HEAD"])
        let advertisement = try hardeningAdvertisement(["\(first) refs/heads/main"])
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())

        let wrong = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement-evil"],
                body: advertisement)
        }
        defer { wrong.stop() }
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(wrong.port)/origin.git"), options: options)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("content type"), "\(error)")
        }
        XCTAssertEqual(wrong.requests.count, 1)

        let missing = try TestHTTPServer { _ in
            TestHTTPServer.Response(status: 200, body: advertisement)
        }
        defer { missing.stop() }
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(missing.port)/origin.git"), options: options)
        ) { error in
            XCTAssertTrue(String(describing: error).contains("content type"), "\(error)")
        }

        let params = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-advertisement; charset=utf-8"],
                body: advertisement)
        }
        defer { params.stop() }
        let outcome = try handle.fetch(
            remote: .url("http://127.0.0.1:\(params.port)/origin.git"), options: options)
        XCTAssertEqual(outcome.refs.filter { $0.localRef == "refs/remotes/origin/main" }.count, 1)
        XCTAssertEqual(handle.resolveRef("refs/remotes/origin/main"), first)
    }

    func testFetchRedactsURLUserinfoInErrors() throws {
        let repo = TestRepo(label: "userinfo")
        let server = try TestHTTPServer { _ in
            TestHTTPServer.Response(status: 404, body: Array("missing".utf8))
        }
        defer { server.stop() }
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://user:supersecret@127.0.0.1:\(server.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            let text = String(describing: error)
            XCTAssertFalse(text.contains("supersecret"), text)
            XCTAssertFalse(text.contains("user:"), text)
        }
    }

    func testFetchRejectsCrossOriginRedirects() throws {
        let repo = TestRepo(label: "redirect")
        let target = try TestHTTPServer { _ in
            TestHTTPServer.Response(status: 200, body: Array("unexpected".utf8))
        }
        defer { target.stop() }
        let redirect = try TestHTTPServer { _ in
            TestHTTPServer.Response(
                status: 302,
                headers: [
                    "Location":
                        "http://127.0.0.1:\(target.port)/origin.git/info/refs?service=git-upload-pack"
                ])
        }
        defer { redirect.stop() }
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport())
        XCTAssertThrowsError(
            try handle.fetch(
                remote: .url("http://127.0.0.1:\(redirect.port)/origin.git"),
                options: RemoteOptions(cancel: CancelToken()))
        )
        XCTAssertEqual(redirect.requests.count, 1)
        XCTAssertTrue(target.requests.isEmpty, "cross-origin redirect must not be followed")
    }

    func testFetchCancellationIsEffectiveWhileRequestIsInFlight() throws {
        let repo = TestRepo(label: "inflight-cancel")
        let server = try TestHTTPServer { _ in
            Thread.sleep(forTimeInterval: 0.8)
            return TestHTTPServer.Response(status: 500)
        }
        defer { server.stop() }
        let handle = try Repository.open(
            repo.dir, remoteTransport: SmartHTTPRemoteTransport(timeout: 10))
        let cancel = CancelToken()
        let box = ErrorBox()
        let done = expectation(description: "fetch finished")
        DispatchQueue.global().async {
            do {
                _ = try handle.fetch(
                    remote: .url("http://127.0.0.1:\(server.port)/origin.git"),
                    options: RemoteOptions(cancel: cancel))
                box.set(nil)
            } catch {
                box.set(error)
            }
            done.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while server.requests.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(server.requests.count, 1, "request should be in flight before cancel")
        let cancelStart = Date()
        cancel.cancel()
        wait(for: [done], timeout: 2)
        let elapsed = Date().timeIntervalSince(cancelStart)
        XCTAssertLessThan(elapsed, 0.5, "in-flight cancellation took \(elapsed)s")
        XCTAssertEqual(box.get() as? GitError, .cancelled)
    }
}
