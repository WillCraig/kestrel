import XCTest
import Foundation
@testable import KestrelGit

private func reportTestServer(
    advertisement: [UInt8],
    response: @escaping () -> [UInt8],
    contentType: String = "application/x-git-receive-pack-result",
    status: Int = 200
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
            return TestHTTPServer.Response(
                status: status,
                headers: ["Content-Type": contentType],
                body: response())
        }
        return TestHTTPServer.Response(status: 404)
    }
}

private func reportTestURL(port: UInt16) -> String {
    "http://127.0.0.1:\(port)/origin.git"
}

private func testCommit(
    _ repo: TestRepo,
    _ rel: String,
    _ contents: String,
    _ message: String
) -> String {
    repo.write(rel, contents)
    repo.commitAll(message)
    return repo.gitOut(["rev-parse", "HEAD"])
}

/// Adversarial receive-pack report-status coverage: malformed/truncated
/// streams and omitted/extra/duplicate statuses must fail closed, deletions
/// must not infer success from an empty pack, and ng with an empty reason is
/// never treated as ok.
final class HTTPPushReportHardeningTests: XCTestCase {
    func testDeletionOnlyGarbageTruncatedUnpackErrorAndMissingStatusFailClosed() throws {
        let local = TestRepo(label: "report-del-local")
        let first = testCommit(local, "a.txt", "one\n", "first")
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status delete-refs",
            refs: [("refs/heads/feature", first)])
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())

        let garbageServer = try reportTestServer(
            advertisement: ad,
            response: { Array("not pkt line".utf8) })
        defer { garbageServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: garbageServer.port)),
                refspecs: [":refs/heads/feature"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "pkt-line")
        }

        let truncatedServer = try reportTestServer(
            advertisement: ad,
            response: {
                try! encodePktLine("unpack ok\n")
                    + encodePktLine("ok refs/heads/feature\n")
            })
        defer { truncatedServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: truncatedServer.port)),
                refspecs: [":refs/heads/feature"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "missing flush-pkt")
        }

        let unpackErrorServer = try reportTestServer(
            advertisement: ad,
            response: {
                try! pktLineReport([
                    "unpack error index-pack failed",
                    "ng refs/heads/feature unpacker error",
                ])
            })
        defer { unpackErrorServer.stop() }
        let unpackError = try repo.push(
            remote: .url(reportTestURL(port: unpackErrorServer.port)),
            refspecs: [":refs/heads/feature"],
            options: RemoteOptions(cancel: CancelToken()))
        XCTAssertFalse(unpackError.unpackOk)
        XCTAssertEqual(unpackError.packBytes, 0)
        let unpackErrorRef = try XCTUnwrap(unpackError.refs.first)
        XCTAssertEqual(unpackErrorRef.refName, "refs/heads/feature")
        XCTAssertFalse(unpackErrorRef.accepted)
        XCTAssertEqual(unpackErrorRef.message, "unpacker error")

        let missingStatusServer = try reportTestServer(
            advertisement: ad,
            response: { try! pktLineReport(["unpack ok"]) })
        defer { missingStatusServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: missingStatusServer.port)),
                refspecs: [":refs/heads/feature"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "missing report-status")
        }
    }

    func testOmittedPartialExtraDuplicateStatusesAndMissingUnpackFailClosed() throws {
        let local = TestRepo(label: "report-shape-local")
        _ = testCommit(local, "a.txt", "one\n", "first")
        _ = testCommit(local, "b.txt", "two\n", "second")
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status delete-refs")
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())

        let cases: [(String, [String], String)] = [
            ("omitted status", ["unpack ok"], "missing report-status for refs/heads/main"),
            ("missing unpack", ["ok refs/heads/main"], "missing unpack line"),
            ("duplicate unpack", ["unpack ok", "unpack ok", "ok refs/heads/main"], "duplicate unpack"),
            (
                "duplicate status",
                ["unpack ok", "ok refs/heads/main", "ng refs/heads/main dup"],
                "duplicate status"
            ),
            (
                "extra status",
                ["unpack ok", "ok refs/heads/main", "ok refs/heads/extra"],
                "unexpected report-status"
            ),
            (
                "unknown line",
                ["unpack ok", "bogus line", "ok refs/heads/main"],
                "malformed report-status"
            ),
        ]
        for (label, lines, needle) in cases {
            let server = try reportTestServer(
                advertisement: ad,
                response: { try! pktLineReport(lines) })
            defer { server.stop() }
            XCTAssertThrowsError(
                try repo.push(
                    remote: .url(reportTestURL(port: server.port)),
                    refspecs: ["main:main"],
                    options: RemoteOptions(cancel: CancelToken())),
                label
            ) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains(needle), "\(label): \(message)")
            }
        }

        // Partial status with two pushed commands.
        let partialServer = try reportTestServer(
            advertisement: ad,
            response: { try! pktLineReport(["unpack ok", "ok refs/heads/a"]) })
        defer { partialServer.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: partialServer.port)),
                refspecs: ["main:a", "main:b"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "missing report-status for refs/heads/b")
        }

        // ng with an empty reason must never be accepted as ok.
        for ngLine in ["ng refs/heads/main ", "ng refs/heads/main"] {
            let emptyNgServer = try reportTestServer(
                advertisement: ad,
                response: { try! pktLineReport(["unpack ok", ngLine]) })
            defer { emptyNgServer.stop() }
            let outcome = try repo.push(
                remote: .url(reportTestURL(port: emptyNgServer.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
            XCTAssertTrue(outcome.unpackOk)
            let ref = try XCTUnwrap(outcome.refs.first)
            XCTAssertFalse(ref.accepted, ngLine)
            XCTAssertEqual(ref.message, "rejected", ngLine)
        }

        // Legacy report helper also distinguishes empty-reason ng from ok.
        let legacy = parsePushReport("unpack ok\nng refs/heads/main \n")
        XCTAssertTrue(legacy.unpackOk)
        XCTAssertEqual(legacy.messages["refs/heads/main"], "rejected")
        let malformed = parsePushReport("garbage")
        XCTAssertFalse(malformed.unpackOk)
        XCTAssertTrue(malformed.messages.isEmpty)
    }

    func testNonSidebandRawTextGarbageAndMissingFlushFailClosed() throws {
        let local = TestRepo(label: "report-raw-local")
        _ = testCommit(local, "a.txt", "one\n", "first")
        _ = testCommit(local, "b.txt", "two\n", "second")
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status delete-refs")
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())

        let rawText = try reportTestServer(
            advertisement: ad,
            response: { Array("unpack ok\nok refs/heads/main\n".utf8) })
        defer { rawText.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: rawText.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "pkt-line")
        }

        let missingFlush = try reportTestServer(
            advertisement: ad,
            response: {
                try! encodePktLine("unpack ok\n")
                    + encodePktLine("ok refs/heads/main\n")
            })
        defer { missingFlush.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: missingFlush.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "missing flush-pkt")
        }

        let embeddedNewline = try reportTestServer(
            advertisement: ad,
            response: {
                try! encodePktLine("unpack ok\nok refs/heads/main\n") + flushPktLine
            })
        defer { embeddedNewline.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: embeddedNewline.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "multiple lines")
        }
    }

    func testSidebandChannelOneMustBeFramedReportWithBothFlushes() throws {
        let local = TestRepo(label: "report-sideband-local")
        _ = testCommit(local, "a.txt", "one\n", "first")
        _ = testCommit(local, "b.txt", "two\n", "second")
        let ad = try makeReceiveAdvertisement(
            capabilities: "report-status side-band-64k",
            refs: [("refs/heads/main", local.gitOut(["rev-parse", "HEAD~1"]))])
        let repo = try Repository.open(
            local.dir, remoteTransport: SmartHTTPRemoteTransport())

        let rawChannelText = try reportTestServer(
            advertisement: ad,
            response: {
                try! encodePktLine([1] + Array("unpack ok\nok refs/heads/main\n".utf8))
                    + flushPktLine
            })
        defer { rawChannelText.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: rawChannelText.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "pkt-line")
        }

        let innerMissingFlush = try reportTestServer(
            advertisement: ad,
            response: {
                let inner = try! encodePktLine("unpack ok\n")
                    + encodePktLine("ok refs/heads/main\n")
                return try! encodePktLine([1] + inner) + flushPktLine
            })
        defer { innerMissingFlush.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: innerMissingFlush.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "missing flush-pkt")
        }

        let outerMissingFlush = try reportTestServer(
            advertisement: ad,
            response: {
                let inner = try! pktLineReport(["unpack ok", "ok refs/heads/main"])
                return try! encodePktLine([1] + inner)
            })
        defer { outerMissingFlush.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: outerMissingFlush.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "missing flush-pkt")
        }

        let garbageChannel = try reportTestServer(
            advertisement: ad,
            response: {
                try! encodePktLine([1] + Array("garbage".utf8)) + flushPktLine
            })
        defer { garbageChannel.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: garbageChannel.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "pkt-line")
        }

        let badBand = try reportTestServer(
            advertisement: ad,
            response: {
                let inner = try! pktLineReport(["unpack ok", "ok refs/heads/main"])
                return try! encodePktLine([4] + inner) + flushPktLine
            })
        defer { badBand.stop() }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(reportTestURL(port: badBand.port)),
                refspecs: ["main:main"],
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "sideband")
        }
    }
}
