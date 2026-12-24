import XCTest
import Foundation
@testable import KestrelGit

// MARK: - Binary-safe git fixture runner (tests only)

struct GitBinaryProcessResult {
    var status: Int32
    var stdout: Data
    var stderr: Data
}

private final class GitBinaryPipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func setOut(_ data: Data) {
        lock.lock(); out = data; lock.unlock()
    }

    func setErr(_ data: Data) {
        lock.lock(); err = data; lock.unlock()
    }

    var output: (Data, Data) {
        lock.lock(); defer { lock.unlock() }
        return (out, err)
    }
}

/// Test-only binary-safe git runner used by smart-HTTP fixture handlers.
/// Production KestrelGit code never spawns processes.
func runGitBinary(
    dir: String,
    args: [String],
    input: [UInt8] = []
) throws -> GitBinaryProcessResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: dir)
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_TERMINAL_PROMPT"] = "0"
    for key in [
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
        "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE",
        "GIT_CONFIG_COUNT", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_CONFIG_SYSTEM",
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
    let box = GitBinaryPipeBox()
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
    let (out, err) = box.output
    return GitBinaryProcessResult(status: process.terminationStatus, stdout: out, stderr: err)
}

func receivePackAdvertisement(bareDir: String) throws -> [UInt8] {
    let result = try runGitBinary(
        dir: bareDir,
        args: ["receive-pack", "--stateless-rpc", "--advertise-refs", "."])
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPTestSupport", code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "receive-pack advertise failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return try encodePktLine("# service=git-receive-pack\n")
        + flushPktLine + Array(result.stdout)
}

func uploadPackAdvertisement(bareDir: String) throws -> [UInt8] {
    let result = try runGitBinary(
        dir: bareDir,
        args: ["upload-pack", "--stateless-rpc", "--advertise-refs", "."])
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPTestSupport", code: 1,
            userInfo: [NSLocalizedDescriptionKey:
                "upload-pack advertise failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return try encodePktLine("# service=git-upload-pack\n")
        + flushPktLine + Array(result.stdout)
}

func runReceivePack(bareDir: String, body: [UInt8]) throws -> [UInt8] {
    let result = try runGitBinary(
        dir: bareDir,
        args: ["receive-pack", "--stateless-rpc", "."],
        input: body)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPTestSupport", code: 2,
            userInfo: [NSLocalizedDescriptionKey:
                "receive-pack failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return Array(result.stdout)
}

func runUploadPack(bareDir: String, body: [UInt8]) throws -> [UInt8] {
    let result = try runGitBinary(
        dir: bareDir,
        args: ["upload-pack", "--stateless-rpc", "."],
        input: body)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPTestSupport", code: 3,
            userInfo: [NSLocalizedDescriptionKey:
                "upload-pack failed: \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return Array(result.stdout)
}

/// Builds a static v0/v1 receive-pack advertisement for protocol-edge tests.
func makeReceiveAdvertisement(
    capabilities: String,
    refs: [(String, String)] = []
) throws -> [UInt8] {
    var bytes = try encodePktLine("# service=git-receive-pack\n") + flushPktLine
    let zero = GitHash.zeroOid()
    if refs.isEmpty {
        let line = "\(zero) capabilities^{}\0\(capabilities)\n"
        bytes.append(contentsOf: try encodePktLine(line))
    } else {
        for (index, ref) in refs.enumerated() {
            let suffix = index == 0 && !capabilities.isEmpty ? "\0\(capabilities)" : ""
            bytes.append(contentsOf: try encodePktLine("\(ref.1) \(ref.0)\(suffix)\n"))
        }
    }
    bytes.append(contentsOf: flushPktLine)
    return bytes
}

func pktLineReport(_ lines: [String]) throws -> [UInt8] {
    var out: [UInt8] = []
    for line in lines {
        out.append(contentsOf: try encodePktLine(line + "\n"))
    }
    out.append(contentsOf: flushPktLine)
    return out
}

// MARK: - Test credential provider

final class TestCredentialProvider: CredentialProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let credentials: [Credential?]
    private var nextIndex = 0
    private var requestLog: [CredentialRequest] = []
    private var storeLog: [(url: String, credential: Credential)] = []

    init(credential: Credential?) {
        self.credentials = [credential]
    }

    init(credentials: [Credential?]) {
        precondition(!credentials.isEmpty)
        self.credentials = credentials
    }

    func getCredentials(_ request: CredentialRequest) -> Credential? {
        lock.lock()
        defer { lock.unlock() }
        requestLog.append(request)
        let index = min(nextIndex, credentials.count - 1)
        nextIndex += 1
        return credentials[index]
    }

    func storeCredentials(_ url: String, _ credential: Credential) {
        lock.lock()
        storeLog.append((url, credential))
        lock.unlock()
    }

    var requests: [CredentialRequest] {
        lock.lock(); defer { lock.unlock() }
        return requestLog
    }

    var stored: [(url: String, credential: Credential)] {
        lock.lock(); defer { lock.unlock() }
        return storeLog
    }
}

// MARK: - Port box for handlers needing their own server port

final class TestPortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16 = 0

    func set(_ value: UInt16) {
        lock.lock(); port = value; lock.unlock()
    }

    func get() -> UInt16 {
        lock.lock(); defer { lock.unlock() }
        return port
    }
}

// MARK: - Progress sink

final class HTTPTestProgressSink: ProgressSink, @unchecked Sendable {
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

    var phases: [String] { recorded.map(\.phase) }
}

// MARK: - Smart-HTTP fixture (upload-pack fetch/pull and receive-pack push)

final class HTTPGitFixture {
    let root: String
    let bareDir: String
    let localDir: String
    let otherDir: String
    let first: String
    var second: String = ""

    init(label: String, seedSecondCommit: Bool = true) throws {
        root = makeTempDir("http-fixture-\(label)")
        let seedDir = root + "/seed"
        bareDir = root + "/origin.git"
        localDir = root + "/local"
        otherDir = root + "/other"
        try FileManager.default.createDirectory(atPath: seedDir, withIntermediateDirectories: true)
        try fixtureGit(seedDir, ["init", "-b", "main"])
        try fixtureGit(seedDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGit(seedDir, ["config", "user.name", "Kestrel Test"])
        try fixtureGit(seedDir, ["config", "commit.gpgsign", "false"])
        try fixtureWrite(seedDir + "/a.txt", "one\n")
        try fixtureGit(seedDir, ["add", "-A"])
        try fixtureGit(seedDir, ["commit", "-m", "first"])
        first = try fixtureGitOut(seedDir, ["rev-parse", "HEAD"])

        try fixtureGit(root, ["clone", "--bare", seedDir, bareDir])
        try fixtureGit(root, ["clone", bareDir, localDir])
        try fixtureGit(localDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGit(localDir, ["config", "user.name", "Kestrel Test"])
        try fixtureGit(localDir, ["config", "commit.gpgsign", "false"])
        try fixtureGit(root, ["clone", bareDir, otherDir])
        try fixtureGit(otherDir, ["config", "user.email", "kestrel-test@example.com"])
        try fixtureGit(otherDir, ["config", "user.name", "Kestrel Test"])
        try fixtureGit(otherDir, ["config", "commit.gpgsign", "false"])
        if seedSecondCommit {
            try fixtureWrite(otherDir + "/b.txt", "two\n")
            try fixtureGit(otherDir, ["add", "-A"])
            try fixtureGit(otherDir, ["commit", "-m", "second"])
            try fixtureGit(otherDir, ["push", "origin", "main"])
            second = try fixtureGitOut(otherDir, ["rev-parse", "HEAD"])
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
    }

    func httpURL(port: UInt16) -> String {
        "http://127.0.0.1:\(port)/origin.git"
    }

    /// Advances the remote main branch by one commit from the scratch clone.
    @discardableResult
    func advanceRemote(
        file: String = "c.txt",
        contents: String = "three\n",
        message: String = "advance"
    ) throws -> String {
        try fixtureWrite(otherDir + "/" + file, contents)
        try fixtureGit(otherDir, ["add", "-A"])
        try fixtureGit(otherDir, ["commit", "-m", message])
        try fixtureGit(otherDir, ["push", "origin", "main"])
        second = try fixtureGitOut(otherDir, ["rev-parse", "HEAD"])
        return second
    }

    /// Real `git upload-pack` smart-HTTP handler (dynamic advertisement).
    func makeUploadPackHandler(
        authorization: String? = nil
    ) -> (TestHTTPServer.Request) -> TestHTTPServer.Response {
        let bareDir = self.bareDir
        return { request in
            if let authorization {
                let expected = "Basic "
                    + Data(authorization.utf8).base64EncodedString()
                guard request.headers["authorization"] == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: [
                            "WWW-Authenticate": "Basic realm=\"kestrel-test\"",
                            "Content-Type": "text/plain",
                        ],
                        body: Array("authentication required".utf8))
                }
            }
            if request.method == "GET",
               request.path.hasPrefix("/origin.git/info/refs"),
               request.path.contains("service=git-upload-pack")
            {
                do {
                    let advertisement = try uploadPackAdvertisement(bareDir: bareDir)
                    return TestHTTPServer.Response(
                        status: 200,
                        headers: ["Content-Type": "application/x-git-upload-pack-advertisement"],
                        body: advertisement)
                } catch {
                    return TestHTTPServer.Response(
                        status: 500,
                        headers: ["Content-Type": "text/plain"],
                        body: Array("\(error)".utf8))
                }
            }
            if request.method == "POST", request.path == "/origin.git/git-upload-pack" {
                do {
                    let response = try runUploadPack(bareDir: bareDir, body: request.body)
                    return TestHTTPServer.Response(
                        status: 200,
                        headers: ["Content-Type": "application/x-git-upload-pack-result"],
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

    /// Real `git receive-pack` smart-HTTP handler (dynamic advertisement).
    func makeReceivePackHandler(
        authorization: String? = nil
    ) -> (TestHTTPServer.Request) -> TestHTTPServer.Response {
        let bareDir = self.bareDir
        return { request in
            if let authorization {
                let expected = "Basic "
                    + Data(authorization.utf8).base64EncodedString()
                guard request.headers["authorization"] == expected else {
                    return TestHTTPServer.Response(
                        status: 401,
                        headers: [
                            "WWW-Authenticate": "Basic realm=\"kestrel-test\"",
                            "Content-Type": "text/plain",
                        ],
                        body: Array("authentication required".utf8))
                }
            }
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
}

private func fixtureGit(_ dir: String, _ args: [String]) throws {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPTestSupport", code: 4,
            userInfo: [NSLocalizedDescriptionKey:
                "git \(args.joined(separator: " ")) failed in \(dir): \(String(decoding: result.stderr, as: UTF8.self))"])
    }
}

private func fixtureGitOut(_ dir: String, _ args: [String]) throws -> String {
    let result = try runGitBinary(dir: dir, args: args)
    guard result.status == 0 else {
        throw NSError(
            domain: "HTTPTestSupport", code: 5,
            userInfo: [NSLocalizedDescriptionKey:
                "git \(args.joined(separator: " ")) failed in \(dir): \(String(decoding: result.stderr, as: UTF8.self))"])
    }
    return String(decoding: result.stdout, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func fixtureWrite(_ path: String, _ contents: String) throws {
    try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
}

func assertGitObjectErrorContains(
    _ error: Error,
    _ needle: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    guard case GitError.object(let message) = error else {
        XCTFail("expected GitError.object, got \(error)", file: file, line: line)
        return
    }
    XCTAssertTrue(message.contains(needle), message, file: file, line: line)
}
