import XCTest
import Foundation
@testable import KestrelGit

private func realReceivePackHandler(
    bareDir: String
) -> (TestHTTPServer.Request) -> TestHTTPServer.Response {
    return { request in
        if request.method == "GET",
           request.path.hasPrefix("/origin.git/info/refs"),
           request.path.contains("service=git-receive-pack")
        {
            do {
                let advertisement = try receivePackAdvertisement(bareDir: bareDir)
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-advertisement"],
                    body: advertisement)
            } catch {
                return TestHTTPServer.Response(
                    status: 500,
                    headers: ["Content-Type": "text/plain"],
                    body: Array("\(error)".utf8))
            }
        }
        if request.method == "POST", request.path == "/origin.git/git-receive-pack" {
            do {
                let response = try runReceivePack(bareDir: bareDir, body: request.body)
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-result"],
                    body: response)
            } catch {
                return TestHTTPServer.Response(
                    status: 500,
                    headers: ["Content-Type": "text/plain"],
                    body: Array("\(error)".utf8))
            }
        }
        return TestHTTPServer.Response(
            status: 404,
            headers: ["Content-Type": "text/plain"],
            body: Array("not found".utf8))
    }
}

private func httpURL(port: UInt16) -> String {
    "http://127.0.0.1:\(port)/origin.git"
}

private func gitCommit(_ repo: TestRepo, _ rel: String, _ contents: String, _ message: String) -> String {
    repo.write(rel, contents)
    repo.commitAll(message)
    return repo.gitOut(["rev-parse", "HEAD"])
}

private func decodeRequestPktLines(_ body: [UInt8]) throws -> (lines: [String], pack: [UInt8]) {
    var parser = PktLineParser(body)
    var lines: [String] = []
    while true {
        let line = try parser.nextRequired()
        if line == .flush { break }
        guard case .data(let payload) = line else {
            throw GitError.object("unexpected pkt-line in request")
        }
        lines.append(String(decoding: payload, as: UTF8.self))
    }
    return (lines, parser.remainingBytes)
}

private func staticReceiveServer(
    advertisement: [UInt8],
    receiveResponse: @escaping (TestHTTPServer.Request) -> TestHTTPServer.Response
) throws -> TestHTTPServer {
    try TestHTTPServer { request in
        if request.method == "GET",
           request.path.hasPrefix("/origin.git/info/refs"),
           request.path.contains("service=git-receive-pack")
        {
            return TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-receive-pack-advertisement"],
                body: advertisement)
        }
        if request.method == "POST", request.path == "/origin.git/git-receive-pack" {
            return receiveResponse(request)
        }
        return TestHTTPServer.Response(status: 404)
    }
}

private func simpleReportResponse(_ lines: [String]) -> (TestHTTPServer.Request) -> TestHTTPServer.Response {
    { _ in
        TestHTTPServer.Response(
            status: 200,
            headers: ["Content-Type": "application/x-git-receive-pack-result"],
            body: try! pktLineReport(lines))
    }
}

final class HTTPPushTransportTests: XCTestCase {
    func testPushCreateFastForwardZeroPackUpToDateDeleteAndTagsOverSmartHTTP() throws {
        let local = TestRepo(label: "http-push-basic")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        let second = gitCommit(local, "b.txt", "two\n", "second")
        let bare = TestRepo(label: "http-push-basic-bare", bare: true)
        let server = try TestHTTPServer(handler: realReceivePackHandler(bareDir: bare.dir))
        defer { server.stop() }
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let sink = HTTPTestProgressSink()
        let options = RemoteOptions(progress: sink, cancel: CancelToken())
        let url = httpURL(port: server.port)

        // Create a new branch on an empty remote (includes objects + pack).
        let created = try repo.push(
            remote: .url(url), refspecs: ["main:newbranch"], options: options)
        XCTAssertTrue(created.unpackOk)
        XCTAssertGreaterThan(created.packBytes, 0)
        let createdRef = try XCTUnwrap(
            created.refs.first { $0.refName == "refs/heads/newbranch" })
        XCTAssertTrue(createdRef.accepted)
        XCTAssertNil(createdRef.message)
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/newbranch"), second)
        XCTAssertTrue(bareHandle.objectStore.hasObject(second))

        // Fast-forward main to an object already present remotely: commands
        // still need a valid (empty) pack stream, which servers accept.
        let ffNoPack = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(ffNoPack.unpackOk)
        XCTAssertGreaterThan(ffNoPack.packBytes, 0)
        XCTAssertTrue(ffNoPack.refs.first?.accepted ?? false)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), second)
        XCTAssertTrue(bareHandle.objectStore.hasObject(second))

        // New local commit fast-forwards main with a non-empty pack.
        local.write("c.txt", "three\n")
        local.commitAll("third")
        let third = local.gitOut(["rev-parse", "HEAD"])
        let ff = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(ff.unpackOk)
        XCTAssertGreaterThan(ff.packBytes, 0)
        XCTAssertTrue(ff.refs.first?.accepted ?? false)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), third)
        XCTAssertTrue(bareHandle.objectStore.hasObject(third))

        // Up-to-date push: no POST, no pack, accepted outcome.
        let postCountBeforeUpToDate = server.requests.filter { $0.method == "POST" }.count
        let requestCountBeforeUpToDate = server.requests.count
        let upToDate = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(upToDate.unpackOk)
        XCTAssertEqual(upToDate.packBytes, 0)
        XCTAssertEqual(upToDate.refs.first?.refName, "refs/heads/main")
        XCTAssertTrue(upToDate.refs.first?.accepted ?? false)
        XCTAssertEqual(server.requests.count, requestCountBeforeUpToDate + 1)
        XCTAssertEqual(server.requests.last?.method, "GET")
        XCTAssertEqual(
            server.requests.filter { $0.method == "POST" }.count,
            postCountBeforeUpToDate)

        // Delete a branch: zero-id command, no pack.
        let deleted = try repo.push(
            remote: .url(url), refspecs: [":refs/heads/newbranch"], options: options)
        XCTAssertTrue(deleted.unpackOk)
        XCTAssertEqual(deleted.packBytes, 0)
        XCTAssertTrue(deleted.refs.first?.accepted ?? false)
        XCTAssertNil(bareHandle.resolveRef("refs/heads/newbranch"))
        let deleteRequest = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(deleteRequest.method, "POST")
        let deleteFrames = try decodeRequestPktLines(deleteRequest.body)
        XCTAssertEqual(deleteFrames.lines.count, 1)
        XCTAssertTrue(
            deleteFrames.lines[0].contains("\(second) \(GitHash.zeroOid()) refs/heads/newbranch"),
            deleteFrames.lines[0])
        XCTAssertTrue(deleteFrames.pack.isEmpty)

        // Annotated + lightweight tag creation.
        local.gitOk(["tag", "-a", "v1", "-m", "release"])
        local.gitOk(["tag", "light", first])
        let tagOid = local.gitOut(["rev-parse", "refs/tags/v1"])
        let tagPush = try repo.push(
            remote: .url(url),
            refspecs: ["refs/tags/v1:refs/tags/v1", "refs/tags/light:refs/tags/light"],
            options: options)
        XCTAssertTrue(tagPush.unpackOk)
        XCTAssertGreaterThan(tagPush.packBytes, 0)
        XCTAssertEqual(tagPush.refs.count, 2)
        XCTAssertTrue(tagPush.refs.allSatisfy(\.accepted))
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/v1"), tagOid)
        XCTAssertEqual(bareHandle.resolveRef("refs/tags/light"), first)
        XCTAssertTrue(bareHandle.objectStore.hasObject(tagOid))
        XCTAssertEqual(try bareHandle.peelToCommit(tagOid), third)

        let phases = sink.phases
        for expected in [
            "push", "handshake", "counting objects", "building pack",
            "sending pack", "done",
        ] {
            XCTAssertTrue(phases.contains(expected), "missing \(expected) in \(phases)")
        }
    }

    func testPushNonFastForwardRejectedLocallyAndForcePushOverwrites() throws {
        let local = TestRepo(label: "http-push-nonff")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        let bare = TestRepo(label: "http-push-nonff-bare", bare: true)
        let server = try TestHTTPServer(handler: realReceivePackHandler(bareDir: bare.dir))
        defer { server.stop() }
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let url = httpURL(port: server.port)

        let seed = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(seed.refs.first?.accepted ?? false)
        XCTAssertEqual(try Repository.open(bare.dir).resolveRef("refs/heads/main"), first)

        let other = TestRepo(label: "http-push-nonff-other", initialize: false)
        other.gitOk(["-c", "protocol.file.allow=always", "clone", bare.dir, other.dir])
        other.configure()
        let remoteTip = gitCommit(other, "remote.txt", "remote advance\n", "remote advance")
        other.gitOk(["push", "origin", "main"])
        XCTAssertEqual(try Repository.open(bare.dir).resolveRef("refs/heads/main"), remoteTip)

        let localTip = gitCommit(local, "local.txt", "local advance\n", "local advance")
        XCTAssertNotEqual(localTip, remoteTip)
        let postsBeforeReject = server.requests.filter { $0.method == "POST" }.count
        let requestsBeforeReject = server.requests.count
        let rejected = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(rejected.unpackOk)
        XCTAssertEqual(rejected.packBytes, 0)
        let rejectedRef = try XCTUnwrap(rejected.refs.first)
        XCTAssertFalse(rejectedRef.accepted)
        XCTAssertEqual(rejectedRef.message, "non-fast-forward")
        XCTAssertEqual(server.requests.count, requestsBeforeReject + 1)
        XCTAssertEqual(server.requests.last?.method, "GET")
        XCTAssertEqual(
            server.requests.filter { $0.method == "POST" }.count,
            postsBeforeReject)
        let bareHandle = try Repository.open(bare.dir)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), remoteTip)
        XCTAssertFalse(bareHandle.objectStore.hasObject(localTip))

        let forced = try repo.push(
            remote: .url(url), refspecs: ["+main:main"], options: options)
        XCTAssertTrue(forced.unpackOk)
        XCTAssertTrue(forced.refs.first?.accepted ?? false)
        XCTAssertGreaterThan(forced.packBytes, 0)
        XCTAssertEqual(bareHandle.resolveRef("refs/heads/main"), localTip)
        XCTAssertTrue(bareHandle.objectStore.hasObject(localTip))
    }

    func testPushMixedAcceptedAndRejectedOnlyPacksAcceptedObjects() throws {
        let local = TestRepo(label: "http-push-mixed")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        let second = gitCommit(local, "b.txt", "two\n", "second")
        let bare = TestRepo(label: "http-push-mixed-bare", bare: true)
        local.gitOk(["remote", "add", "origin", bare.dir])
        local.gitOk(["push", "origin", "main"])
        local.gitOk(["push", "origin", "main:feature"])
        let server = try TestHTTPServer(handler: realReceivePackHandler(bareDir: bare.dir))
        defer { server.stop() }

        local.gitOk(["checkout", "-b", "accepted", second])
        let acceptedTip = gitCommit(local, "accepted.txt", "accepted-only\n", "accepted tip")
        local.gitOk(["checkout", "-b", "rejected", first])
        let rejectedTip = gitCommit(local, "rejected.txt", "rejected-only\n", "rejected tip")
        let rejectedBlob = local.gitOut(["rev-parse", "rejected:rejected.txt"])
        XCTAssertNotEqual(acceptedTip, rejectedTip)

        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let outcome = try repo.push(
            remote: .url(httpURL(port: server.port)),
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
        XCTAssertFalse(bareHandle.objectStore.hasObject(rejectedTip))
        XCTAssertFalse(bareHandle.objectStore.hasObject(rejectedBlob))
    }

    func testPushServerNgReportUnpackFailureEmptyAndContentTypeErrors() throws {
        let local = TestRepo(label: "http-push-report-local")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let emptyAd = try makeReceiveAdvertisement(
            capabilities: "report-status delete-refs")

        // Plain pkt-line ok/ng report.
        let ngServer = try staticReceiveServer(
            advertisement: emptyAd,
            receiveResponse: simpleReportResponse([
                "unpack ok", "ng refs/heads/main denied by policy",
            ]))
        defer { ngServer.stop() }
        let ng = try repo.push(
            remote: .url(httpURL(port: ngServer.port)),
            refspecs: ["main:main"], options: options)
        XCTAssertTrue(ng.unpackOk)
        XCTAssertGreaterThan(ng.packBytes, 0)
        let ngRef = try XCTUnwrap(ng.refs.first)
        XCTAssertEqual(ngRef.refName, "refs/heads/main")
        XCTAssertFalse(ngRef.accepted)
        XCTAssertEqual(ngRef.message, "denied by policy")
        let ngPost = try XCTUnwrap(ngServer.requests.last { $0.method == "POST" })
        XCTAssertEqual(
            ngPost.headers["content-type"], "application/x-git-receive-pack-request")
        XCTAssertEqual(
            ngPost.headers["accept"], "application/x-git-receive-pack-result")
        let frames = try decodeRequestPktLines(ngPost.body)
        XCTAssertEqual(frames.lines.count, 1)
        XCTAssertTrue(
            frames.lines[0].contains("\(GitHash.zeroOid()) \(first) refs/heads/main"),
            frames.lines[0])
        let commandParts = frames.lines[0].split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        XCTAssertEqual(commandParts.count, 2)
        let caps = String(commandParts[1])
        XCTAssertTrue(caps.contains("report-status"), caps)
        XCTAssertFalse(caps.contains("thin-pack"), caps)
        XCTAssertEqual(Array(frames.pack.prefix(4)), Array("PACK".utf8))

        // Unpack failure report: unpackOk false and per-ref ng message.
        let unpackFailServer = try staticReceiveServer(
            advertisement: emptyAd,
            receiveResponse: simpleReportResponse([
                "unpack error index-pack failed",
                "ng refs/heads/main unpacker error",
            ]))
        defer { unpackFailServer.stop() }
        let unpackFail = try repo.push(
            remote: .url(httpURL(port: unpackFailServer.port)),
            refspecs: ["main:main"], options: options)
        XCTAssertFalse(unpackFail.unpackOk)
        XCTAssertGreaterThan(unpackFail.packBytes, 0)
        let unpackRef = try XCTUnwrap(unpackFail.refs.first)
        XCTAssertFalse(unpackRef.accepted)
        XCTAssertEqual(unpackRef.message, "unpacker error")

        // Empty response is a hard error, not a silent success.
        let emptyServer = try staticReceiveServer(
            advertisement: emptyAd,
            receiveResponse: { _ in
                TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-result"],
                    body: [])
            })
        defer { emptyServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(httpURL(port: emptyServer.port)),
                refspecs: ["main:main"], options: options)
        ) { error in
            assertGitObjectErrorContains(error, "no report-status")
        }

        // Wrong response content type is rejected.
        let wrongTypeServer = try staticReceiveServer(
            advertisement: emptyAd,
            receiveResponse: { _ in
                TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "text/plain"],
                    body: Array("not a report".utf8))
            })
        defer { wrongTypeServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(httpURL(port: wrongTypeServer.port)),
                refspecs: ["main:main"], options: options)
        ) { error in
            assertGitObjectErrorContains(error, "content type")
        }
    }

    func testPushSidebandReportDemuxProgressAndUnpackNg() throws {
        let local = TestRepo(label: "http-push-sideband")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        _ = gitCommit(local, "b.txt", "two\n", "second")
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status side-band-64k ofs-delta agent=git/2.0",
            refs: [("refs/heads/main", first)])

        let innerOk = try pktLineReport(["unpack ok", "ok refs/heads/main"])
        let progressLine = "Counting objects: 3, done."
        let okResponse = try encodePktLine([2] + Array((progressLine + "\n").utf8))
            + encodePktLine([1] + innerOk) + flushPktLine
        let okServer = try staticReceiveServer(
            advertisement: ad,
            receiveResponse: { _ in
                TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-result"],
                    body: okResponse)
            })
        defer { okServer.stop() }
        let sink = HTTPTestProgressSink()
        let outcome = try repo.push(
            remote: .url(httpURL(port: okServer.port)),
            refspecs: ["main:main"],
            options: RemoteOptions(progress: sink, cancel: CancelToken()))
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertTrue(outcome.refs.first?.accepted ?? false)
        XCTAssertNil(outcome.refs.first?.message)
        XCTAssertGreaterThan(outcome.packBytes, 0)
        XCTAssertTrue(sink.phases.contains(progressLine), "\(sink.phases)")
        let post = try XCTUnwrap(okServer.requests.last { $0.method == "POST" })
        let frames = try decodeRequestPktLines(post.body)
        let capsSplit = frames.lines[0].split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
        XCTAssertEqual(capsSplit.count, 2)
        let caps = String(capsSplit[1])
        XCTAssertTrue(caps.contains("report-status"), caps)
        XCTAssertTrue(caps.contains("side-band-64k"), caps)
        XCTAssertTrue(caps.contains("ofs-delta"), caps)
        XCTAssertTrue(caps.contains("agent=kestrel-git/0.1"), caps)
        XCTAssertFalse(caps.contains("thin-pack"), caps)

        let innerNg = try pktLineReport([
            "unpack error index-pack failed", "ng refs/heads/main unpacker error",
        ])
        let ngResponse = try encodePktLine([1] + innerNg) + flushPktLine
        let ngServer = try staticReceiveServer(
            advertisement: ad,
            receiveResponse: { _ in
                TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-result"],
                    body: ngResponse)
            })
        defer { ngServer.stop() }
        let ng = try repo.push(
            remote: .url(httpURL(port: ngServer.port)),
            refspecs: ["main:main"], options: RemoteOptions(cancel: CancelToken()))
        XCTAssertFalse(ng.unpackOk)
        XCTAssertFalse(ng.refs.first?.accepted ?? true)
        XCTAssertEqual(ng.refs.first?.message, "unpacker error")

        let malformedSideband = try encodePktLine([9] + Array("bad".utf8)) + flushPktLine
        let malformedServer = try staticReceiveServer(
            advertisement: ad,
            receiveResponse: { _ in
                TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-result"],
                    body: malformedSideband)
            })
        defer { malformedServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(httpURL(port: malformedServer.port)),
                refspecs: ["main:main"], options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "sideband")
        }
    }

    func testPushDeletionRequiresDeleteRefsCapability() throws {
        let local = TestRepo(label: "http-push-nodelete-local")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status side-band-64k",
            refs: [("refs/heads/feature", first)])
        let server = try staticReceiveServer(
            advertisement: ad,
            receiveResponse: { _ in TestHTTPServer.Response(status: 500) })
        defer { server.stop() }
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let outcome = try repo.push(
            remote: .url(httpURL(port: server.port)),
            refspecs: [":refs/heads/feature"],
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertEqual(outcome.packBytes, 0)
        let ref = try XCTUnwrap(outcome.refs.first)
        XCTAssertFalse(ref.accepted)
        XCTAssertTrue(ref.message?.contains("delete-refs") ?? false, "\(String(describing: ref.message))")
        XCTAssertEqual(server.requests.map(\.method), ["GET"])
    }

    func testPushAdvertisementValidationAndCapabilityRequirementsFailClosed() throws {
        let local = TestRepo(label: "http-push-ad-local")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        _ = gitCommit(local, "b.txt", "two\n", "second")
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let urlFor: (TestHTTPServer) -> String = { httpURL(port: $0.port) }

        let duplicateAd = try makeReceiveAdvertisement(
            capabilities: "report-status",
            refs: [("refs/heads/main", first), ("refs/heads/main", first)])
        let zeroAd = try makeReceiveAdvertisement(
            capabilities: "report-status",
            refs: [("refs/heads/main", GitHash.zeroOid())])
        let unsafeAd = try makeReceiveAdvertisement(
            capabilities: "report-status",
            refs: [("refs/heads/../escape", first)])
        var malformedAd = try encodePktLine("# service=git-receive-pack\n") + flushPktLine
        malformedAd.append(contentsOf: try encodePktLine("not-an-oid refs/heads/main\n"))
        malformedAd.append(contentsOf: flushPktLine)
        let missingReportAd = try makeReceiveAdvertisement(
            capabilities: "side-band-64k ofs-delta",
            refs: [("refs/heads/main", first)])

        for (label, ad, needle) in [
            ("duplicate", duplicateAd, "duplicate"),
            ("zero", zeroAd, "zero"),
            ("unsafe", unsafeAd, "invalid"),
            ("malformed", malformedAd, "malformed"),
            ("missing report-status", missingReportAd, "report-status"),
        ] {
            let server = try staticReceiveServer(
                advertisement: ad,
                receiveResponse: { _ in TestHTTPServer.Response(status: 500) })
            defer { server.stop() }
            XCTAssertThrowsError(
                try repo.push(
                    remote: .url(urlFor(server)), refspecs: ["main:main"], options: options),
                label
            ) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains(needle), "\(label): \(message)")
            }
            XCTAssertEqual(server.requests.map(\.method), ["GET"], label)
        }

        // Duplicate destinations are rejected after discovery, before POST.
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status",
            refs: [("refs/heads/main", first)])
        let server = try staticReceiveServer(
            advertisement: ad,
            receiveResponse: { _ in TestHTTPServer.Response(status: 500) })
        defer { server.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(urlFor(server)),
                refspecs: ["main:same", "main:same"],
                options: options)
        ) { error in
            assertGitObjectErrorContains(error, "duplicate push destination")
        }
        XCTAssertEqual(server.requests.map(\.method), ["GET"])
    }

    func testPushFailClosedCommitValidationBlocksNonCommitsEvenForced() throws {
        let local = TestRepo(label: "http-push-noncommit")
        let first = gitCommit(local, "a.txt", "one\n", "first")
        let handle = try Repository.open(local.dir)
        let blob = try handle.objectStore.writeBlob(Array("blob data\n".utf8))
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status delete-refs",
            refs: [("refs/heads/main", first)])
        let server = try staticReceiveServer(
            advertisement: ad,
            receiveResponse: { _ in
                XCTFail("non-commit push must not send POST")
                return TestHTTPServer.Response(status: 500)
            })
        defer { server.stop() }
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        for refspec in ["\(blob):main", "+\(blob):main", "\(blob):newbranch"] {
            let outcome = try repo.push(
                remote: .url(httpURL(port: server.port)),
                refspecs: [refspec], options: options)
            XCTAssertEqual(outcome.packBytes, 0, refspec)
            XCTAssertTrue(outcome.unpackOk, refspec)
            let ref = try XCTUnwrap(outcome.refs.first, refspec)
            XCTAssertFalse(ref.accepted, refspec)
            XCTAssertEqual(ref.message, "not a commit", refspec)
        }
        XCTAssertEqual(server.requests.map(\.method), ["GET", "GET", "GET"])
    }

    func testPushCancellationProgressAndResponseLimit() throws {
        let local = TestRepo(label: "http-push-cancel")
        _ = gitCommit(local, "a.txt", "one\n", "first")
        let bare = TestRepo(label: "http-push-cancel-bare", bare: true)
        let server = try TestHTTPServer(handler: realReceivePackHandler(bareDir: bare.dir))
        defer { server.stop() }
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())
        let url = httpURL(port: server.port)

        let pre = CancelToken()
        pre.cancel()
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(url), refspecs: ["main:main"],
                options: RemoteOptions(cancel: pre))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertTrue(server.requests.isEmpty)

        let handshake = CancelToken()
        let handshakeSink = HTTPTestProgressSink()
        handshakeSink.onEvent = { event in
            if event.phase == "handshake" { handshake.cancel() }
        }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(url), refspecs: ["main:main"],
                options: RemoteOptions(progress: handshakeSink, cancel: handshake))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertTrue(server.requests.isEmpty)

        let counting = CancelToken()
        let countingSink = HTTPTestProgressSink()
        countingSink.onEvent = { event in
            if event.phase == "counting objects" { counting.cancel() }
        }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(url), refspecs: ["main:main"],
                options: RemoteOptions(progress: countingSink, cancel: counting))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertEqual(server.requests.map(\.method), ["GET"])

        // In-flight cancellation during a slow POST response.
        let slowAd = try makeReceiveAdvertisement(
            capabilities: "report-status side-band-64k")
        let slowServer = try staticReceiveServer(
            advertisement: slowAd,
            receiveResponse: { _ in
                Thread.sleep(forTimeInterval: 0.8)
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-receive-pack-result"],
                    body: try! pktLineReport(["unpack ok", "ok refs/heads/main"]))
            })
        defer { slowServer.stop() }
        let token = CancelToken()
        let expected = expectation(description: "push finished")
        let errorBox = HTTPTestErrorBox()
        DispatchQueue.global().async {
            do {
                _ = try repo.push(
                    remote: .url(httpURL(port: slowServer.port)),
                    refspecs: ["main:main"],
                    options: RemoteOptions(cancel: token))
                errorBox.set(nil)
            } catch {
                errorBox.set(error)
            }
            expected.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while !slowServer.requests.contains(where: { $0.method == "POST" }) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(slowServer.requests.contains(where: { $0.method == "POST" }))
        let cancelStart = Date()
        token.cancel()
        wait(for: [expected], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 0.5)
        XCTAssertEqual(errorBox.get() as? GitError, .cancelled)

        // Bounded receive-pack response parser limit.
        let oversized = [UInt8](repeating: 0x30, count: packMaxResponseBytes + 1)
        XCTAssertThrowsError(
            try parseReceivePackReport(oversized, sideband: false)
        ) { error in
            assertGitObjectErrorContains(error, "exceeds")
        }
    }
}

private final class HTTPTestErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Error?

    func set(_ error: Error?) {
        lock.lock()
        value = error
        lock.unlock()
    }

    func get() -> Error? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
