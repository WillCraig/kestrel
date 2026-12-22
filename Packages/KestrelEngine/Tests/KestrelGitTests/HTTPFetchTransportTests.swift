import XCTest
import Foundation
@testable import KestrelGit

private final class GitDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var outData = Data()
    private var errData = Data()

    var stdout: Data {
        lock.lock(); defer { lock.unlock() }
        return outData
    }

    var stderr: Data {
        lock.lock(); defer { lock.unlock() }
        return errData
    }

    func setOut(_ data: Data) {
        lock.lock(); outData = data; lock.unlock()
    }

    func setErr(_ data: Data) {
        lock.lock(); errData = data; lock.unlock()
    }
}

/// Test-only oracle helper: runs the system git to build fixture repos and
/// to serve upload-pack responses for the local HTTP fixture. Production
/// KestrelGit transport code never spawns processes.
private func runGitData(
    dir: String,
    args: [String],
    input: [UInt8] = []
) throws -> (status: Int32, stdout: Data, stderr: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_TERMINAL_PROMPT"] = "0"
    for key in [
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
        "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
        "GIT_CONFIG_COUNT",
    ] {
        env.removeValue(forKey: key)
    }
    process.environment = env
    let inPipe = Pipe()
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardInput = inPipe
    process.standardOutput = outPipe
    process.standardError = errPipe
    try process.run()
    let box = GitDataBox()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        box.setOut(outPipe.fileHandleForReading.readDataToEndOfFile())
        group.leave()
    }
    group.enter()
    DispatchQueue.global().async {
        box.setErr(errPipe.fileHandleForReading.readDataToEndOfFile())
        group.leave()
    }
    if !input.isEmpty {
        try? inPipe.fileHandleForWriting.write(contentsOf: Data(input))
    }
    try? inPipe.fileHandleForWriting.close()
    process.waitUntilExit()
    group.wait()
    return (process.terminationStatus, box.stdout, box.stderr)
}

private enum FixtureError: Error, CustomStringConvertible {
    case git(String)

    var description: String {
        switch self {
        case .git(let message): return message
        }
    }
}

/// Test-only fixture: bare origin with two commits (the second modifies a
/// large blob so git upload-pack emits a delta pack), a local clone at the
/// first commit, and a real `git upload-pack --advertise-refs` snapshot.
private final class RemoteFetchFixture {
    let root: String
    let bareDir: String
    let localDir: String
    let first: String
    let second: String
    let advertisement: [UInt8]

    init(label: String) throws {
        root = makeTempDir("fetch-fixture-\(label)")
        let seedDir = root + "/seed"
        bareDir = root + "/origin.git"
        localDir = root + "/local"
        let otherDir = root + "/other"
        try FileManager.default.createDirectory(atPath: seedDir, withIntermediateDirectories: true)
        try fixtureGitOk(seedDir, ["init", "-b", "main"])
        try fixtureGitOk(seedDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGitOk(seedDir, ["config", "user.name", "Kestrel Test"])
        try fixtureGitOk(seedDir, ["config", "commit.gpgsign", "false"])
        var content = ""
        for index in 0..<200 {
            content += "line \(index) repeated delta-friendly payload text\n"
        }
        try fixtureWriteFile(seedDir + "/a.txt", content)
        try fixtureGitOk(seedDir, ["add", "-A"])
        try fixtureGitOk(seedDir, ["commit", "-m", "first"])
        first = try fixtureGitOutput(seedDir, ["rev-parse", "HEAD"])

        try fixtureGitOk(root, ["clone", "--bare", seedDir, bareDir])
        try fixtureGitOk(root, ["clone", bareDir, localDir])
        try fixtureGitOk(localDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGitOk(localDir, ["config", "user.name", "Kestrel Test"])
        try fixtureGitOk(root, ["clone", bareDir, otherDir])
        try fixtureGitOk(otherDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGitOk(otherDir, ["config", "user.name", "Kestrel Test"])

        var lines = content.components(separatedBy: "\n")
        lines[50] = "changed line fifty"
        try fixtureWriteFile(otherDir + "/a.txt", lines.joined(separator: "\n"))
        try fixtureGitOk(otherDir, ["commit", "-am", "second"])
        try fixtureGitOk(otherDir, ["push", "origin", "main"])
        second = try fixtureGitOutput(otherDir, ["rev-parse", "HEAD"])

        let advertised = try runGitData(
            dir: bareDir,
            args: ["upload-pack", "--stateless-rpc", "--advertise-refs", "."])
        guard advertised.status == 0 else {
            throw FixtureError.git(
                "advertise-refs failed: \(String(decoding: advertised.stderr, as: UTF8.self))")
        }
        let header = try encodePktLine("# service=git-upload-pack\n") + flushPktLine
        advertisement = header + Array(advertised.stdout)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
    }

    func httpURL(port: UInt16) -> String {
        "http://127.0.0.1:\(port)/origin.git"
    }

    func makeHandler() -> (TestHTTPServer.Request) -> TestHTTPServer.Response {
        let advertisement = self.advertisement
        let bareDir = self.bareDir
        return { request in
            if request.method == "GET",
               request.path.hasPrefix("/origin.git/info/refs"),
               request.path.contains("service=git-upload-pack")
            {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            if request.method == "POST", request.path == "/origin.git/git-upload-pack" {
                let result: (status: Int32, stdout: Data, stderr: Data)
                do {
                    result = try runGitData(
                        dir: bareDir,
                        args: ["upload-pack", "--stateless-rpc", "."],
                        input: request.body)
                } catch {
                    return TestHTTPServer.Response(
                        status: 500,
                        headers: ["Content-Type": "text/plain"],
                        body: Array("upload-pack spawn failed: \(error)".utf8))
                }
                guard result.status == 0 else {
                    return TestHTTPServer.Response(
                        status: 500,
                        headers: ["Content-Type": "text/plain"],
                        body: Array(result.stderr))
                }
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-result"],
                    body: Array(result.stdout))
            }
            return TestHTTPServer.Response(
                status: 404,
                headers: ["Content-Type": "text/plain"],
                body: Array("not found".utf8))
        }
    }

}

private func fixtureGitOk(_ dir: String, _ args: [String]) throws {
    let result = runGitTool(dir: dir, args: args, home: nil)
    guard result.ok else {
        throw FixtureError.git("git \(args.joined(separator: " ")) failed in \(dir):\n\(result.output)")
    }
}

private func fixtureGitOutput(_ dir: String, _ args: [String]) throws -> String {
    let result = runGitTool(dir: dir, args: args, home: nil)
    guard result.ok else {
        throw FixtureError.git("git \(args.joined(separator: " ")) failed in \(dir):\n\(result.output)")
    }
    return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func fixtureWriteFile(_ path: String, _ contents: String) throws {
    try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
}

private final class RecordingProgressSink: ProgressSink, @unchecked Sendable {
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
        lock.lock(); defer { lock.unlock() }
        return events
    }
}

final class HTTPFetchTransportTests: XCTestCase {
    // core/crates/git/tests/transport.rs::fetch_local_url_updates_remote_tracking_ref
    // (adapted to the smart-HTTP fixture; the Rust suite uses local gix transport)
    func testFetchOverSmartHTTPUpdatesTrackingRefWithRealDeltaPack() throws {
        let fixture = try RemoteFetchFixture(label: "fetch")
        let server = try TestHTTPServer(handler: fixture.makeHandler())
        defer { server.stop() }
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let progress = RecordingProgressSink()
        let options = RemoteOptions(progress: progress, cancel: CancelToken())

        let outcome = try repo.fetch(
            remote: .url(fixture.httpURL(port: server.port)), options: options)
        XCTAssertTrue(outcome.receivedPack)
        let update = try XCTUnwrap(
            outcome.refs.first { $0.localRef == "refs/remotes/origin/main" })
        XCTAssertEqual(update.oldOid, fixture.first)
        XCTAssertEqual(update.newOid, fixture.second)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)

        XCTAssertTrue(repo.objectStore.hasObject(fixture.second))
        let tree = try repo.peelToTree(fixture.second)
        let entries = try repo.treeEntryMap(tree)
        let blobOid = try XCTUnwrap(entries["a.txt"]?.oid)
        let blob = String(decoding: try repo.readBlobData(blobOid), as: UTF8.self)
        XCTAssertTrue(blob.contains("changed line fifty"))
        XCTAssertTrue(blob.contains("line 0 repeated delta-friendly payload text"))

        let phases = progress.recorded.map(\.phase)
        XCTAssertTrue(phases.contains("fetch"), "\(phases)")
        XCTAssertTrue(phases.contains("handshake"), "\(phases)")
        XCTAssertTrue(phases.contains("receiving pack"), "\(phases)")
        XCTAssertTrue(phases.contains("done"), "\(phases)")
        XCTAssertTrue(
            progress.recorded.contains { $0.phase == "receiving pack" && $0.maximum != nil },
            "expected pack progress counts: \(progress.recorded)")
        XCTAssertTrue(
            progress.recorded.contains { $0.phase == "resolving deltas" && ($0.maximum ?? 0) > 0 },
            "expected real fixture upload-pack to emit a non-zero delta pack: \(progress.recorded)")

        let requests = server.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].method, "GET")
        XCTAssertTrue(requests[0].path.contains("service=git-upload-pack"))
        XCTAssertEqual(requests[1].method, "POST")
        XCTAssertEqual(requests[1].path, "/origin.git/git-upload-pack")
        let requestText = String(decoding: requests[1].body, as: UTF8.self)
        XCTAssertTrue(requestText.contains("want \(fixture.second)"), requestText)
        XCTAssertTrue(requestText.contains("have \(fixture.first)"), requestText)
        XCTAssertTrue(requestText.contains("done\n"), requestText)
    }

    // core/crates/git/tests/transport.rs::fetch_local_url_updates_remote_tracking_ref
    // (up-to-date fetch sends no pack; named remote resolves config URL)
    func testFetchUpToDateSkipsPostAndNamedRemoteUsesConfiguredUrl() throws {
        let fixture = try RemoteFetchFixture(label: "named")
        let server = try TestHTTPServer(handler: fixture.makeHandler())
        defer { server.stop() }
        let url = fixture.httpURL(port: server.port)
        let configured = runGitTool(
            dir: fixture.localDir,
            args: ["config", "remote.origin.url", url],
            home: nil)
        XCTAssertTrue(configured.ok, configured.output)

        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())
        let options = RemoteOptions(cancel: CancelToken())
        let firstFetch = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(firstFetch.receivedPack)
        XCTAssertEqual(
            firstFetch.refs.first { $0.localRef == "refs/remotes/origin/main" }?.newOid,
            fixture.second)
        XCTAssertEqual(server.requests.count, 2)

        let secondFetch = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertTrue(secondFetch.refs.isEmpty)
        XCTAssertFalse(secondFetch.receivedPack)
        let requests = server.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.last?.method, "GET")
        XCTAssertEqual(requests.filter { $0.method == "POST" }.count, 1)
    }

    // core/crates/git/src/transport.rs (cancellation and explicit unsupported transport errors)
    func testFetchCancellationUnsupportedTransportsAndPullPushAreHonest() throws {
        let fixture = try RemoteFetchFixture(label: "cancel")
        let server = try TestHTTPServer(handler: fixture.makeHandler())
        defer { server.stop() }
        let transport = SmartHTTPRemoteTransport()
        XCTAssertTrue(transport.isAvailable)
        let repo = try Repository.open(fixture.localDir, remoteTransport: transport)
        let url = fixture.httpURL(port: server.port)

        let preCancelled = CancelToken()
        preCancelled.cancel()
        XCTAssertThrowsError(
            try repo.fetch(remote: .url(url), options: RemoteOptions(cancel: preCancelled))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertTrue(server.requests.isEmpty)

        let progressCancel = CancelToken()
        let sink = RecordingProgressSink()
        sink.onEvent = { event in
            if event.phase == "handshake" { progressCancel.cancel() }
        }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(url),
                options: RemoteOptions(progress: sink, cancel: progressCancel))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertTrue(server.requests.isEmpty)

        for unsupported in ["ssh://git@example.com/repo.git", fixture.bareDir] {
            XCTAssertThrowsError(
                try repo.fetch(remote: .url(unsupported), options: RemoteOptions(cancel: CancelToken()))
            ) { error in
                guard case GitError.object(let message) = error else {
                    return XCTFail("expected GitError.object, got \(error)")
                }
                XCTAssertTrue(message.contains("not implemented"), message)
                XCTAssertTrue(message.contains("smart HTTP"), message)
            }
        }

        XCTAssertThrowsError(
            try repo.pull(remote: .url(url), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("not implemented"), message)
            XCTAssertTrue(message.contains("pull"), message)
        }
        XCTAssertThrowsError(
            try repo.push(
                remote: .url(url), refspecs: [], options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("not implemented"), message)
            XCTAssertTrue(message.contains("push"), message)
        }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .named("missing"), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("no URL configured"), message)
        }
        XCTAssertTrue(server.requests.isEmpty)
    }

    // core/crates/git/src/transport.rs (explicit HTTP/protocol error paths)
    func testFetchErrorsForHTTPStatusContentTypeMalformedAdvertisementAndSideband() throws {
        let fixture = try RemoteFetchFixture(label: "errors")
        let repo = try Repository.open(
            fixture.localDir, remoteTransport: SmartHTTPRemoteTransport())

        let notFound = try TestHTTPServer { _ in
            TestHTTPServer.Response(status: 404, body: Array("missing".utf8))
        }
        defer { notFound.stop() }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(fixture.httpURL(port: notFound.port)),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("404"), message)
        }

        let html = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "text/html"],
                    body: Array("<html>not git</html>".utf8))
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { html.stop() }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(fixture.httpURL(port: html.port)),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("content type"), message)
        }

        let malformed = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: Array("garbage".utf8))
            }
            return TestHTTPServer.Response(status: 404)
        }
        defer { malformed.stop() }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(fixture.httpURL(port: malformed.port)),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
        }

        let advertisement = fixture.advertisement
        let sidebandError = try TestHTTPServer { request in
            if request.method == "GET" {
                return TestHTTPServer.Response(
                    status: 200,
                    headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                    body: advertisement)
            }
            let body = try! encodePktLine([3] + Array("fatal: test failure\n".utf8)) + flushPktLine
            return TestHTTPServer.Response(
                status: 200,
                headers: ["Content-Type": "application/x-git-upload-pack-result"],
                body: body)
        }
        defer { sidebandError.stop() }
        XCTAssertThrowsError(
            try repo.fetch(
                remote: .url(fixture.httpURL(port: sidebandError.port)),
                options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            guard case GitError.object(let message) = error else {
                return XCTFail("expected GitError.object, got \(error)")
            }
            XCTAssertTrue(message.contains("remote error"), message)
            XCTAssertTrue(message.contains("test failure"), message)
        }
    }

    // core/crates/git/src/transport.rs (default fetch refspec mapping)
    func testFetchRefspecParsingAndWildcardMapping() throws {
        let specs = try parseFetchRefspecs(defaultFetchRefspecStrings)
        XCTAssertEqual(specs.count, 2)
        XCTAssertTrue(specs.allSatisfy(\.force))
        XCTAssertEqual(
            mapFetchRefspec(specs[0], remoteRef: "refs/heads/main"),
            "refs/remotes/origin/main")
        XCTAssertEqual(
            mapFetchRefspec(specs[0], remoteRef: "refs/heads/feature/day-1"),
            "refs/remotes/origin/feature/day-1")
        XCTAssertNil(mapFetchRefspec(specs[0], remoteRef: "refs/tags/v1"))
        XCTAssertEqual(
            mapFetchRefspec(specs[1], remoteRef: "refs/tags/v1"), "refs/tags/v1")
        XCTAssertThrowsError(try parseFetchRefspecs(["main:"]))
        XCTAssertThrowsError(try parseFetchRefspecs(["refs/heads/*:refs/remotes/origin/x"]))
    }
}
