import Darwin
import Foundation
import KestrelRemoteProto
// Behaviour tests for the real kestrel-remote --stdio binary over pipes:
// CLI/startup errors, token gate, Hello negotiation, capability/protocol
// gates, stateful Exec/Fs/Search/Watch/PTY/LSP sessions, Cancel, root
// confinement, v2 mutations and EOF shutdown. Ported from
// core/crates/remote/tests/daemon_stdio*.rs.
import XCTest

private func binaryPath() -> String {
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    return packageRoot.appendingPathComponent(".build/debug/kestrel-remote").path
}

private final class DecodedFrames: @unchecked Sendable {
    private let condition = NSCondition()
    private var frames: [Response] = []
    private var decoder = FrameDecoder<Response>()
    var eof = false

    func append(_ data: Data) {
        condition.lock()
        decoder.append(data)
        do {
            while let frame = try decoder.nextFrame() {
                frames.append(frame)
            }
        } catch {
            // Malformed output is asserted by absence of expected frames.
        }
        condition.broadcast()
        condition.unlock()
    }

    func markEOF() {
        condition.lock()
        eof = true
        condition.broadcast()
        condition.unlock()
    }

    func next(timeout: TimeInterval) -> Response? {
        condition.lock()
        let deadline = Date(timeIntervalSinceNow: timeout)
        while frames.isEmpty {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                condition.unlock()
                return nil
            }
            if !condition.wait(until: Date(timeIntervalSinceNow: remaining)), frames.isEmpty {
                condition.unlock()
                return nil
            }
        }
        let frame = frames.removeFirst()
        condition.unlock()
        return frame
    }

    func collect(id: UInt64, timeout: TimeInterval) -> [Response] {
        condition.lock()
        let deadline = Date(timeIntervalSinceNow: timeout)
        var result: [Response] = []
        while true {
            var index = 0
            while index < frames.count {
                if frames[index].id == id {
                    let frame = frames.remove(at: index)
                    result.append(frame)
                    if frame.isTerminal {
                        condition.unlock()
                        return result
                    }
                } else {
                    index += 1
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                condition.unlock()
                return result
            }
            if !condition.wait(until: Date(timeIntervalSinceNow: remaining)),
                Date() >= deadline
            {
                condition.unlock()
                return result
            }
        }
    }

    func waitFor(
        timeout: TimeInterval, predicate: (Response) -> Bool
    ) -> Response? {
        condition.lock()
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            if let index = frames.firstIndex(where: predicate) {
                let frame = frames.remove(at: index)
                condition.unlock()
                return frame
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                condition.unlock()
                return nil
            }
            if !condition.wait(until: Date(timeIntervalSinceNow: remaining)),
                Date() >= deadline
            {
                condition.unlock()
                return nil
            }
        }
    }
}

private final class DaemonHarness: @unchecked Sendable {
    let process = Process()
    let stdinPipe = Pipe()
    let frames = DecodedFrames()
    private let stderrPipe = Pipe()
    // Keep pipe readers alive; the lock guards the tail string.
    private let stderrLock = NSLock()
    private var stderrTail = ""

    init(args: [String], env: [String: String]? = nil) throws {
        process.executableURL = URL(fileURLWithPath: binaryPath())
        process.arguments = args
        process.standardInput = stdinPipe
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        if let env {
            var merged = ProcessInfo.processInfo.environment
            for (key, value) in env { merged[key] = value }
            for key in env.keys where env[key] == nil { merged.removeValue(forKey: key) }
            process.environment = merged
        }
        try process.run()
        let frames = self.frames
        Thread.detachNewThread {
            while true {
                let data = stdoutPipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                frames.append(data)
            }
            frames.markEOF()
        }
        Thread.detachNewThread { [weak self] in
            while true {
                let data = self?.stderrPipe.fileHandleForReading.availableData ?? Data()
                if data.isEmpty { break }
                guard let self else { break }
                self.stderrLock.lock()
                self.stderrTail += String(decoding: data, as: UTF8.self)
                if self.stderrTail.count > 4096 {
                    self.stderrTail = String(self.stderrTail.suffix(4096))
                }
                self.stderrLock.unlock()
            }
        }
    }

    deinit {
        forceStop()
    }

    /// Always reap the daemon process on test failure/teardown so no orphan
    /// or spawned child process survives the test run.
    func forceStop() {
        try? stdinPipe.fileHandleForWriting.close()
        let gracefulDeadline = Date(timeIntervalSinceNow: 1.0)
        while process.isRunning && Date() < gracefulDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning {
            process.terminate()
            let killDeadline = Date(timeIntervalSinceNow: 1.0)
            while process.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        if process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }

    var stderrText: String {
        stderrLock.lock()
        defer { stderrLock.unlock() }
        return stderrTail
    }

    func send(_ req: Request) throws {
        let frame = try tryEncode(req)
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(frame))
    }

    func closeInput() {
        try? stdinPipe.fileHandleForWriting.close()
    }

    func waitForExit(timeout: TimeInterval) -> Int32? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning { return nil }
        return process.terminationStatus
    }
}

private func allCaps() -> Capabilities { .all() }

private func hello(
    id: UInt64 = 1, protocolMajor: UInt32 = 2, caps: Capabilities = .all(),
    token: String? = nil
) -> Request {
    .hello(
        id: id, protocol: protocolMajor, version: "daemon-stdio-test",
        capabilities: caps, authToken: token)
}

private final class TempDir {
    let path: String
    init(label: String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "kestrel-daemon-\(label)-\(getpid())-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.path
    }
    deinit { try? FileManager.default.removeItem(atPath: path) }
    func full(_ relative: String) -> String {
        (path as NSString).appendingPathComponent(relative)
    }
    @discardableResult
    func write(_ relative: String, _ text: String) -> String {
        let full = self.full(relative)
        let parent = (full as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: full))
        return full
    }
    func mkdir(_ relative: String) {
        try? FileManager.default.createDirectory(
            atPath: full(relative), withIntermediateDirectories: true)
    }
}

private func runCLI(args: [String], env: [String: String]? = nil) -> (
    status: Int32, stdout: String, stderr: String
) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: binaryPath())
    process.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    process.standardInput = FileHandle.nullDevice
    if let env {
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in env { merged[key] = value }
        process.environment = merged
    }
    try! process.run()
    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (
        process.terminationStatus,
        String(decoding: outData, as: UTF8.self),
        String(decoding: errData, as: UTF8.self)
    )
}

final class DaemonStdioCliTests: XCTestCase {
    func testHelpVersionAndStartupErrors() {
        let version = runCLI(args: ["--version"])
        XCTAssertEqual(version.status, 0)
        XCTAssertEqual(version.stdout, "kestrel-remote 0.1.0\n")
        let help = runCLI(args: ["--help"])
        XCTAssertEqual(help.status, 0)
        XCTAssertTrue(help.stdout.contains("USAGE"))
        let badFlag = runCLI(args: ["--nope"])
        XCTAssertEqual(badFlag.status, 2)
        XCTAssertTrue(badFlag.stderr.contains("unknown flag"))
        let badRoot = runCLI(args: ["--stdio", "--root", "/definitely/not/a/root"])
        XCTAssertEqual(badRoot.status, 2)
        XCTAssertTrue(badRoot.stdout.isEmpty)
        XCTAssertFalse(badRoot.stderr.isEmpty)

        var envWithoutToken = ProcessInfo.processInfo.environment
        envWithoutToken.removeValue(forKey: "KESTREL_REMOTE_TOKEN")
        let noToken = runCLIWithEnvironment(
            args: ["--stdio", "--require-token"], env: envWithoutToken)
        XCTAssertEqual(noToken.status, 2)
        XCTAssertTrue(noToken.stderr.contains("KESTREL_REMOTE_TOKEN"), noToken.stderr)
        XCTAssertTrue(noToken.stdout.isEmpty)

        var shortEnv = ProcessInfo.processInfo.environment
        shortEnv["KESTREL_REMOTE_TOKEN"] = "too-short"
        let short = runCLIWithEnvironment(
            args: ["--stdio", "--require-token"], env: shortEnv)
        XCTAssertEqual(short.status, 2)
        XCTAssertTrue(short.stderr.contains("at least 16"), short.stderr)
        XCTAssertFalse(short.stderr.contains("too-short"), short.stderr)
        XCTAssertTrue(short.stdout.isEmpty)
    }

    private func runCLIWithEnvironment(
        args: [String], env: [String: String]
    ) -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binaryPath())
        process.arguments = args
        process.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        try! process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    func testTokenGateRefusesAndClosesSession() throws {
        let token = "0123456789abcdef"
        let missing = try DaemonHarness(
            args: ["--stdio", "--require-token"], env: ["KESTREL_REMOTE_TOKEN": token])
        try missing.send(hello(id: 1, token: nil))
        let refused = missing.frames.collect(id: 1, timeout: 5)
        XCTAssertEqual(refused.count, 1)
        if case .error(let id, let code, _) = refused.first {
            XCTAssertEqual(id, 1)
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected Forbidden, got \(refused)")
        }
        XCTAssertEqual(missing.waitForExit(timeout: 5), 0)

        let wrong = try DaemonHarness(
            args: ["--stdio", "--require-token"], env: ["KESTREL_REMOTE_TOKEN": token])
        try wrong.send(hello(id: 2, token: "wrong-token-0123456789abcdef"))
        let wrongFrames = wrong.frames.collect(id: 2, timeout: 5)
        if case .error(_, let code, _) = wrongFrames.first {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected Forbidden, got \(wrongFrames)")
        }
        XCTAssertEqual(wrong.waitForExit(timeout: 5), 0)

        // Pre-Hello work is refused, then the correct token opens the session.
        let ok = try DaemonHarness(
            args: ["--stdio", "--require-token"], env: ["KESTREL_REMOTE_TOKEN": token])
        try ok.send(
            .exec(
                id: 10, program: "echo", args: ["sneaky"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        let denied = ok.frames.collect(id: 10, timeout: 5)
        if case .error(_, let code, _) = denied.last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected Forbidden before Hello, got \(denied)")
        }
        try ok.send(hello(id: 11, token: token))
        let pong = ok.frames.collect(id: 11, timeout: 5)
        if case .pong = pong.first {} else { XCTFail("expected Pong, got \(pong)") }
        try ok.send(
            .exec(
                id: 12, program: "echo", args: ["authenticated"], cwd: nil, env: [],
                stdin: nil, timeoutMs: nil))
        let out = ok.frames.collect(id: 12, timeout: 5)
        XCTAssertEqual(out.last, .exit(id: 12, code: 0))
        ok.closeInput()
        XCTAssertEqual(ok.waitForExit(timeout: 5), 0)
    }
}

final class DaemonStdioSessionTests: XCTestCase {
    func testExecFsSearchWatchPtyAndLspOverPipes() throws {
        let root = TempDir(label: "stdio")
        root.mkdir("src")
        let daemon = try DaemonHarness(args: ["--stdio", "--root", root.path])
        try daemon.send(hello())
        let pong = daemon.frames.collect(id: 1, timeout: 5)
        if case .pong(_, let protocolMajor, _, let caps) = pong.first {
            XCTAssertEqual(protocolMajor, 2)
            XCTAssertTrue(caps.exec && caps.pty && caps.lsp && caps.fsMutate)
        } else {
            XCTFail("expected Pong, got \(pong)")
        }

        // Exec streaming + terminal Exit.
        try daemon.send(
            .exec(
                id: 2, program: "sh",
                args: ["-c", "echo out; echo err >&2"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        let execFrames = daemon.frames.collect(id: 2, timeout: 5)
        var stdout = ""
        var stderr = ""
        for frame in execFrames {
            if case .output(let id, let stream, let data) = frame, id == 2 {
                if stream == .stdout { stdout += data } else { stderr += data }
            }
        }
        XCTAssertEqual(stdout, "out\n")
        XCTAssertEqual(stderr, "err\n")
        XCTAssertEqual(execFrames.last, .exit(id: 2, code: 0))

        // Spawn failure then daemon survives; cancel acks before terminal.
        try daemon.send(
            .exec(
                id: 3, program: "/nonexistent/kestrel-nope", args: [], cwd: nil, env: [],
                stdin: nil, timeoutMs: nil))
        let failed = daemon.frames.collect(id: 3, timeout: 5)
        if case .error(_, let code, _) = failed.last {
            XCTAssertEqual(code, .io)
        } else {
            XCTFail("expected Io error, got \(failed)")
        }
        try daemon.send(
            .exec(
                id: 4, program: "sleep", args: ["30"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        try daemon.send(.cancel(id: 5, target: 4))
        var sawAck = false
        var sawCancelled = false
        while !sawCancelled {
            guard let frame = daemon.frames.next(timeout: 5) else { break }
            if case .ack(let id) = frame, id == 5 { sawAck = true }
            if case .error(let id, let code, _) = frame, id == 4, code == .cancelled {
                sawCancelled = true
            }
        }
        XCTAssertTrue(sawAck)
        XCTAssertTrue(sawCancelled)

        // Fs atomic write/read + v2 mutations.
        try daemon.send(
            .fsWrite(id: 10, path: "src/main.rs", data: "fn main() {}\r\n", atomic: true))
        XCTAssertEqual(daemon.frames.collect(id: 10, timeout: 5).last, .ack(id: 10))
        try daemon.send(.fsRead(id: 11, path: "src/main.rs", offset: nil, maxBytes: nil))
        XCTAssertEqual(
            daemon.frames.collect(id: 11, timeout: 5).last,
            .fsReadResult(id: 11, path: "src/main.rs", data: "fn main() {}\r\n", eof: true))
        try daemon.send(
            .fsCopy(
                id: 12, path: root.full("src/main.rs"), to: root.full("src/main2.rs"),
                overwrite: false))
        XCTAssertEqual(daemon.frames.collect(id: 12, timeout: 5).last, .ack(id: 12))
        try daemon.send(.fsCreateDir(id: 13, path: root.full("inputs/day1"), all: true))
        XCTAssertEqual(daemon.frames.collect(id: 13, timeout: 5).last, .ack(id: 13))
        try daemon.send(
            .fsRename(
                id: 14, path: root.full("src/main2.rs"), to: root.full("inputs/day1/Main.java"),
                overwrite: false))
        XCTAssertEqual(daemon.frames.collect(id: 14, timeout: 5).last, .ack(id: 14))
        try daemon.send(.fsRemove(id: 15, path: root.full("inputs/day1/Main.java")))
        XCTAssertEqual(daemon.frames.collect(id: 15, timeout: 5).last, .ack(id: 15))
        try daemon.send(.fsRead(id: 16, path: "/etc/passwd", offset: nil, maxBytes: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 16, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail()
        }

        // Search streams hits then Exit 0.
        try daemon.send(
            .search(
                id: 20, root: root.path, pattern: "fn main", regex: false,
                caseSensitive: true, glob: nil, maxResults: nil))
        let searchFrames = daemon.frames.collect(id: 20, timeout: 5)
        XCTAssertEqual(searchFrames.last, .exit(id: 20, code: 0))
        XCTAssertTrue(
            searchFrames.contains {
                if case .searchResult(_, let hit) = $0, hit.line == 1 {
                    return hit.path.hasSuffix("src/main.rs")
                }
                return false
            })

        // Watch sees a created file, then cancels cleanly.
        try daemon.send(.fsWatch(id: 21, path: root.path, recursive: true))
        Thread.sleep(forTimeInterval: 0.05)
        let livePath = root.write("live.rs", "// live\n")
        let created = daemon.frames.waitFor(timeout: 3) { response in
            if case .fsWatchEvent(let id, .created(let path)) = response,
                id == 21, path == livePath
            {
                return true
            }
            return false
        }
        XCTAssertNotNil(created)
        try daemon.send(.cancel(id: 22, target: 21))
        let watchTerminal = daemon.frames.collect(id: 21, timeout: 3)
        XCTAssertEqual(
            watchTerminal.last, .error(id: 21, code: .cancelled, message: "watch cancelled"))
        XCTAssertEqual(daemon.frames.collect(id: 22, timeout: 3).last, .ack(id: 22))

        // PTY: input echo, resize, close -> Exit.
        try daemon.send(
            .ptyOpen(
                id: 30, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 80, rows: 24))
        _ = daemon.frames.waitFor(timeout: 3) { response in
            if case .ptyOpened(let id) = response { return id == 30 }
            return false
        }
        try daemon.send(.ptyInput(id: 30, data: "echo hi-from-binary\r\n"))
        var ptyText = ""
        let sawPtyEcho = daemon.frames.waitFor(timeout: 3) { response in
            if case .ptyOutput(let id, let data) = response, id == 30 {
                ptyText += data
                if ptyText.components(separatedBy: "hi-from-binary").count - 1 >= 2 {
                    return true
                }
            }
            return false
        }
        XCTAssertNotNil(sawPtyEcho, ptyText)
        try daemon.send(.ptyResize(id: 30, cols: 120, rows: 40))
        try daemon.send(.ptyInput(id: 30, data: "stty size\r\n"))
        var resizeText = ""
        let sawResize = daemon.frames.waitFor(timeout: 3) { response in
            if case .ptyOutput(let id, let data) = response, id == 30 {
                resizeText += data
                return resizeText.contains("40 120")
            }
            return false
        }
        XCTAssertNotNil(sawResize, resizeText)
        try daemon.send(.ptyClose(id: 30))
        let ptyTerminal = daemon.frames.collect(id: 30, timeout: 5)
        if case .exit(let id, _) = ptyTerminal.last {
            XCTAssertEqual(id, 30)
        } else {
            XCTFail("expected PTY Exit, got \(ptyTerminal)")
        }
        try daemon.send(
            .ptyOpen(
                id: 31, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 0, rows: 24))
        if case .error(let id, let code, _) = daemon.frames.collect(id: 31, timeout: 3).last {
            XCTAssertEqual(id, 31)
            XCTAssertEqual(code, .invalidInput)
        } else {
            XCTFail()
        }

        // LSP: data round-trip through /bin/cat, close -> Exit.
        try daemon.send(.lspSpawn(id: 40, program: "/bin/cat", args: [], cwd: nil, env: []))
        _ = daemon.frames.waitFor(timeout: 3) { response in
            if case .lspSpawned(let id) = response { return id == 40 }
            return false
        }
        try daemon.send(.lspData(id: 40, data: "lsp-bytes"))
        let lspData = daemon.frames.waitFor(timeout: 3) { response in
            if case .lspData(let id, let data) = response, id == 40 {
                return data == "lsp-bytes"
            }
            return false
        }
        XCTAssertNotNil(lspData)
        try daemon.send(.lspClose(id: 40))
        XCTAssertEqual(daemon.frames.collect(id: 40, timeout: 5).last, .exit(id: 40, code: 0))

        daemon.closeInput()
        XCTAssertEqual(daemon.waitForExit(timeout: 5), 0)
    }

    func testCapabilityProtocolGatesAndRootConfinement() throws {
        let base = TempDir(label: "stdio-roots")
        let proj = base.full("proj")
        let outside = base.full("outside")
        try FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        base.write("proj/a.txt", "needle\n")
        let daemon = try DaemonHarness(args: ["--stdio", "--root", proj])

        // Empty capabilities: everything stateful is refused.
        try daemon.send(hello(id: 1, protocolMajor: 2, caps: Capabilities()))
        _ = daemon.frames.collect(id: 1, timeout: 5)
        try daemon.send(
            .exec(
                id: 2, program: "echo", args: ["no"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 2, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail()
        }
        try daemon.send(.fsRead(id: 3, path: "a.txt", offset: nil, maxBytes: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 3, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail()
        }

        // Protocol 1 negotiates without FsMutate; v2 mutation is refused.
        try daemon.send(hello(id: 4, protocolMajor: 1, caps: .all()))
        let pong1 = daemon.frames.collect(id: 4, timeout: 5)
        if case .pong(_, let protocolMajor, _, let caps) = pong1.first {
            XCTAssertEqual(protocolMajor, 1)
            XCTAssertFalse(caps.fsMutate)
        } else {
            XCTFail()
        }
        try daemon.send(.fsCreateDir(id: 5, path: proj + "/newdir", all: true))
        if case .error(_, let code, _) = daemon.frames.collect(id: 5, timeout: 5).last {
            XCTAssertEqual(code, .unsupportedProtocol)
        } else {
            XCTFail()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: proj + "/newdir"))

        // Re-Hello protocol 2 all: v1 ops work, outside cwds/paths forbidden.
        try daemon.send(hello(id: 6, protocolMajor: 2, caps: .all()))
        _ = daemon.frames.collect(id: 6, timeout: 5)
        try daemon.send(
            .exec(
                id: 7, program: "sh", args: ["-c", "touch marker"], cwd: outside, env: [],
                stdin: nil, timeoutMs: nil))
        let forbiddenExec = daemon.frames.collect(id: 7, timeout: 5)
        XCTAssertEqual(forbiddenExec.count, 1)
        if case .error(_, let code, _) = forbiddenExec.last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/marker"))
        try daemon.send(.fsRead(id: 8, path: "a.txt", offset: nil, maxBytes: nil))
        of: do {
            let frames = daemon.frames.collect(id: 8, timeout: 5)
            guard case .fsReadResult(_, _, let data, true) = frames.last else {
                XCTFail("expected read result, got \(frames)")
                break of
            }
            XCTAssertEqual(data, "needle\n")
        }

        // EOF kills a sleeping child and exits promptly.
        try daemon.send(
            .exec(
                id: 9, program: "sleep", args: ["30"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        Thread.sleep(forTimeInterval: 0.1)
        let started = Date()
        daemon.closeInput()
        XCTAssertEqual(daemon.waitForExit(timeout: 5), 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
    }
}

// End-to-end wire coverage against the real kestrel-remote binary spawned
// with --stdio --root <tempRoot> --require-token (token via env per CLI).
final class DaemonStdioWireE2ETests: XCTestCase {
    private let token = "0123456789abcdef0123456789abcdef"

    func testBadAndMissingTokenRejectedCleanly() throws {
        let root = TempDir(label: "e2e-token")
        let bad = try DaemonHarness(
            args: ["--stdio", "--root", root.path, "--require-token"],
            env: ["KESTREL_REMOTE_TOKEN": token])
        defer { bad.forceStop() }
        try bad.send(hello(id: 1, token: "wrong-token-0123456789abcdef"))
        let refused = bad.frames.collect(id: 1, timeout: 5)
        guard case .error(let id, let code, _) = refused.last else {
            return XCTFail("expected Forbidden, got \(refused)")
        }
        XCTAssertEqual(id, 1)
        XCTAssertEqual(code, .forbidden)
        XCTAssertEqual(bad.waitForExit(timeout: 5), 0)

        let missing = try DaemonHarness(
            args: ["--stdio", "--root", root.path, "--require-token"],
            env: ["KESTREL_REMOTE_TOKEN": token])
        defer { missing.forceStop() }
        try missing.send(hello(id: 2, token: nil))
        let missingFrames = missing.frames.collect(id: 2, timeout: 5)
        guard case .error(_, let missingCode, _) = missingFrames.last else {
            return XCTFail("expected Forbidden, got \(missingFrames)")
        }
        XCTAssertEqual(missingCode, .forbidden)
        XCTAssertEqual(missing.waitForExit(timeout: 5), 0)
    }

    func testFullDaemonWireJourney() throws {
        let base = TempDir(label: "e2e-root")
        let root = base.full("proj")
        let outside = base.full("outside")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        base.write("outside/secret.txt", "outside secret\n")
        let outsideFile = base.full("outside/secret.txt")
        let daemon = try DaemonHarness(
            args: ["--stdio", "--root", root, "--require-token"],
            env: ["KESTREL_REMOTE_TOKEN": token])
        defer { daemon.forceStop() }

        // Token-gated Hello -> Pong (protocol 2 + all capabilities).
        try daemon.send(hello(id: 1, protocolMajor: 2, caps: .all(), token: token))
        let pong = daemon.frames.collect(id: 1, timeout: 5)
        guard case .pong(_, let negotiated, _, let caps) = pong.first else {
            return XCTFail("expected Pong, got \(pong)")
        }
        XCTAssertEqual(negotiated, 2)
        XCTAssertTrue(
            caps.exec && caps.pty && caps.fsRead && caps.fsWrite && caps.fsWatch && caps.search
                && caps.fsMutate)

        // Root containment: '../' escapes and symlinks pointing outside are refused.
        try daemon.send(.fsRead(id: 2, path: "../outside/secret.txt", offset: nil, maxBytes: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 2, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected forbidden relative escape")
        }
        try daemon.send(
            .fsRead(id: 3, path: root + "/../outside/secret.txt", offset: nil, maxBytes: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 3, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected forbidden absolute escape")
        }
        let escapeLink = root + "/escape-link"
        try FileManager.default.createSymbolicLink(atPath: escapeLink, withDestinationPath: outside)
        try daemon.send(.fsList(id: 4, path: escapeLink, includeHidden: false))
        if case .error(_, let code, _) = daemon.frames.collect(id: 4, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected forbidden symlink escape")
        }
        try daemon.send(
            .fsRead(id: 5, path: escapeLink + "/secret.txt", offset: nil, maxBytes: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 5, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected forbidden symlink read")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/secret.txt"))

        // Exec run: stdout/stderr + exit code.
        try daemon.send(
            .exec(
                id: 10, program: "sh", args: ["-c", "echo exec-out; echo exec-err >&2; exit 3"],
                cwd: nil, env: [], stdin: nil, timeoutMs: nil))
        let execFrames = daemon.frames.collect(id: 10, timeout: 5)
        var stdout = ""
        var stderr = ""
        for frame in execFrames {
            if case .output(_, let stream, let data) = frame {
                if stream == .stdout { stdout += data } else { stderr += data }
            }
        }
        XCTAssertEqual(stdout, "exec-out\n")
        XCTAssertEqual(stderr, "exec-err\n")
        XCTAssertEqual(execFrames.last, .exit(id: 10, code: 3))

        // Exec timeout -> typed timeout terminal within a bounded deadline.
        let timeoutStarted = Date()
        try daemon.send(
            .exec(
                id: 11, program: "sh", args: ["-c", "sleep 10"], cwd: nil, env: [],
                stdin: nil, timeoutMs: 150))
        let timeoutFrames = daemon.frames.collect(id: 11, timeout: 4)
        if case .error(let id, let code, let message) = timeoutFrames.last {
            XCTAssertEqual(id, 11)
            XCTAssertEqual(code, .timeout)
            XCTAssertTrue(message.contains("150"), message)
        } else {
            XCTFail("expected timeout error, got \(timeoutFrames)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(timeoutStarted), 4.0)

        // Exec cancel: Ack for Cancel id, Cancelled terminal for target id.
        try daemon.send(
            .exec(
                id: 12, program: "sleep", args: ["30"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        Thread.sleep(forTimeInterval: 0.1)
        try daemon.send(.cancel(id: 13, target: 12))
        var sawAck = false
        var sawCancelled = false
        let cancelDeadline = Date(timeIntervalSinceNow: 5)
        while !(sawAck && sawCancelled) && Date() < cancelDeadline {
            guard let frame = daemon.frames.next(timeout: 0.5) else { continue }
            if case .ack(let id) = frame, id == 13 { sawAck = true }
            if case .error(let id, let code, _) = frame, id == 12, code == .cancelled {
                sawCancelled = true
            }
        }
        XCTAssertTrue(sawAck)
        XCTAssertTrue(sawCancelled)
    }

    func testFsPtyWatchSearchAndEOFFullJourney() throws {
        let root = TempDir(label: "e2e-fs")
        let daemon = try DaemonHarness(
            args: ["--stdio", "--root", root.path, "--require-token"],
            env: ["KESTREL_REMOTE_TOKEN": token])
        defer { daemon.forceStop() }
        try daemon.send(hello(id: 100, protocolMajor: 2, caps: .all(), token: token))
        _ = daemon.frames.collect(id: 100, timeout: 5)

        // Fs write/read/list/stat.
        try daemon.send(.fsCreateDir(id: 99, path: "dir", all: true))
        XCTAssertEqual(daemon.frames.collect(id: 99, timeout: 5).last, .ack(id: 99))
        try daemon.send(.fsWrite(id: 101, path: "dir/a.txt", data: "alpha needle\n", atomic: true))
        XCTAssertEqual(daemon.frames.collect(id: 101, timeout: 5).last, .ack(id: 101))
        try daemon.send(.fsWrite(id: 102, path: "b.txt", data: "beta needle\n", atomic: false))
        XCTAssertEqual(daemon.frames.collect(id: 102, timeout: 5).last, .ack(id: 102))
        try daemon.send(.fsRead(id: 103, path: "dir/a.txt", offset: nil, maxBytes: nil))
        XCTAssertEqual(
            daemon.frames.collect(id: 103, timeout: 5).last,
            .fsReadResult(id: 103, path: "dir/a.txt", data: "alpha needle\n", eof: true))
        try daemon.send(.fsList(id: 104, path: root.path, includeHidden: false))
        let listFrames = daemon.frames.collect(id: 104, timeout: 5)
        guard case .fsListResult(_, _, let entries) = listFrames.last else {
            return XCTFail("expected fsListResult, got \(listFrames)")
        }
        let names = Set(entries.map(\.name))
        XCTAssertTrue(names.contains("dir"))
        XCTAssertTrue(names.contains("b.txt"))
        let dirEntry = entries.first { $0.name == "dir" }
        XCTAssertEqual(dirEntry?.kind, .directory)
        try daemon.send(.fsStat(id: 105, path: "dir/a.txt"))
        let statFrames = daemon.frames.collect(id: 105, timeout: 5)
        guard case .fsStatResult(_, let stat) = statFrames.last else {
            return XCTFail("expected fsStatResult, got \(statFrames)")
        }
        XCTAssertEqual(stat.kind, .file)
        XCTAssertEqual(stat.size, UInt64("alpha needle\n".utf8.count))
        XCTAssertFalse(stat.readonly)

        // v2 copy/rename/mkdir/remove.
        try daemon.send(
            .fsCopy(id: 110, path: root.full("b.txt"), to: root.full("copy.txt"), overwrite: false))
        XCTAssertEqual(daemon.frames.collect(id: 110, timeout: 5).last, .ack(id: 110))
        try daemon.send(
            .fsRename(
                id: 111, path: root.full("copy.txt"), to: root.full("moved.txt"),
                overwrite: false))
        XCTAssertEqual(daemon.frames.collect(id: 111, timeout: 5).last, .ack(id: 111))
        try daemon.send(.fsCreateDir(id: 112, path: root.full("newdir/sub"), all: true))
        XCTAssertEqual(daemon.frames.collect(id: 112, timeout: 5).last, .ack(id: 112))
        try daemon.send(.fsRemove(id: 113, path: root.full("moved.txt")))
        XCTAssertEqual(daemon.frames.collect(id: 113, timeout: 5).last, .ack(id: 113))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.full("newdir/sub")))

        // Symlink and read-only guards fail closed.
        let link = root.full("dangling")
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: root.full("missing-target"))
        try daemon.send(.fsRead(id: 120, path: link, offset: nil, maxBytes: nil))
        if case .error(_, let code, _) = daemon.frames.collect(id: 120, timeout: 5).last {
            XCTAssertEqual(code, .notFound)
        } else {
            XCTFail("expected dangling symlink refusal")
        }
        let readonlyPath = root.full("readonly.txt")
        try "locked\n".write(toFile: readonlyPath, atomically: true, encoding: .utf8)
        _ = chmod(readonlyPath, 0o444)
        try daemon.send(.fsWrite(id: 121, path: readonlyPath, data: "overwrite\n", atomic: false))
        if case .error(_, let code, let message) = daemon.frames.collect(id: 121, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
            XCTAssertTrue(message.contains("read-only"), message)
        } else {
            XCTFail("expected read-only refusal")
        }
        try daemon.send(.fsWrite(id: 122, path: readonlyPath, data: "overwrite\n", atomic: true))
        if case .error(_, let code, _) = daemon.frames.collect(id: 122, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
        } else {
            XCTFail("expected read-only refusal for atomic write")
        }
        XCTAssertEqual(try String(contentsOfFile: readonlyPath, encoding: .utf8), "locked\n")

        // Watch subscribes, real file writes on disk produce event frames.
        try daemon.send(.fsWatch(id: 130, path: root.path, recursive: true))
        Thread.sleep(forTimeInterval: 0.15)
        let watched = root.write("watch-live.txt", "one\n")
        let created = daemon.frames.waitFor(timeout: 5) { response in
            if case .fsWatchEvent(let id, .created(let path)) = response,
                id == 130, path == watched
            {
                return true
            }
            return false
        }
        XCTAssertNotNil(created, "no watch create event for \(watched)")
        root.write("watch-live.txt", "one two three\n")
        let modified = daemon.frames.waitFor(timeout: 5) { response in
            if case .fsWatchEvent(let id, .modified(let path)) = response,
                id == 130, path == watched
            {
                return true
            }
            return false
        }
        XCTAssertNotNil(modified, "no watch modify event for \(watched)")
        try daemon.send(.cancel(id: 131, target: 130))
        let watchTerminal = daemon.frames.collect(id: 130, timeout: 5)
        XCTAssertEqual(
            watchTerminal.last, .error(id: 130, code: .cancelled, message: "watch cancelled"))
        XCTAssertEqual(daemon.frames.collect(id: 131, timeout: 5).last, .ack(id: 131))

        // Search request produces matching hit + Exit 0.
        try daemon.send(
            .search(
                id: 140, root: root.path, pattern: "needle", regex: false, caseSensitive: true,
                glob: "*.txt", maxResults: nil))
        let searchFrames = daemon.frames.collect(id: 140, timeout: 5)
        XCTAssertEqual(searchFrames.last, .exit(id: 140, code: 0))
        let matched = searchFrames.contains { frame in
            if case .searchResult(_, let hit) = frame, hit.path.hasSuffix("b.txt"),
                hit.line == 1, hit.text.contains("needle")
            {
                return true
            }
            return false
        }
        XCTAssertTrue(matched, "expected b.txt search hit, got \(searchFrames)")

        // PTY spawn -> write/read -> resize -> close.
        try daemon.send(
            .ptyOpen(
                id: 150, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 80, rows: 24))
        let opened = daemon.frames.waitFor(timeout: 3) { response in
            if case .ptyOpened(let id) = response { return id == 150 }
            return false
        }
        XCTAssertNotNil(opened)
        try daemon.send(.ptyInput(id: 150, data: "echo pty-wire-e2e\r\n"))
        var ptyText = ""
        let sawEcho = daemon.frames.waitFor(timeout: 3) { response in
            if case .ptyOutput(let id, let data) = response, id == 150 {
                ptyText += data
                if ptyText.components(separatedBy: "pty-wire-e2e").count - 1 >= 2 { return true }
            }
            return false
        }
        XCTAssertNotNil(sawEcho, ptyText)
        try daemon.send(.ptyResize(id: 150, cols: 100, rows: 30))
        try daemon.send(.ptyInput(id: 150, data: "stty size\r\n"))
        var resizeText = ""
        let sawResize = daemon.frames.waitFor(timeout: 3) { response in
            if case .ptyOutput(let id, let data) = response, id == 150 {
                resizeText += data
                return resizeText.contains("30 100")
            }
            return false
        }
        XCTAssertNotNil(sawResize, resizeText)
        try daemon.send(.ptyClose(id: 150))
        let ptyTerminal = daemon.frames.collect(id: 150, timeout: 5)
        if case .exit(let id, _) = ptyTerminal.last {
            XCTAssertEqual(id, 150)
        } else {
            XCTFail("expected PTY Exit, got \(ptyTerminal)")
        }

        // stdin EOF -> bounded shutdown that kills running children and exits.
        try daemon.send(
            .exec(
                id: 160, program: "sleep", args: ["30"], cwd: nil, env: [], stdin: nil,
                timeoutMs: nil))
        Thread.sleep(forTimeInterval: 0.1)
        let started = Date()
        daemon.closeInput()
        XCTAssertEqual(daemon.waitForExit(timeout: 5), 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
    }
}

// DAP channel coverage (issue #194) against the real kestrel-remote binary
// driving the checked-in Python fake adapter over pipes.
private final class DapFrameReader {
    private var buffer = Data()
    private var pending: [[String: Any]] = []

    func append(_ text: String) {
        buffer.append(Data(text.utf8))
        while let message = next() { pending.append(message) }
    }

    private func next() -> [String: Any]? {
        let separator = Data([13, 10, 13, 10])
        guard let headerRange = buffer.range(of: separator) else { return nil }
        let header = String(decoding: buffer.subdata(in: 0..<headerRange.lowerBound), as: UTF8.self)
        var length: Int?
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        guard let length else { return nil }
        let bodyStart = headerRange.upperBound
        guard buffer.count >= bodyStart + length else { return nil }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + length))
        buffer.removeSubrange(0..<(bodyStart + length))
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    private func collect(
        frames: DecodedFrames, sessionID: UInt64, timeout: TimeInterval,
        until predicate: ([String: Any]) -> Bool
    ) -> [String: Any]? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if let index = pending.firstIndex(where: predicate) {
                return pending.remove(at: index)
            }
            if let frame = frames.waitFor(timeout: 0.05, predicate: { response in
                if case .dapData(let id, _) = response, id == sessionID { return true }
                return false
            }), case .dapData(_, let data) = frame {
                append(data)
            }
        }
        if let index = pending.firstIndex(where: predicate) {
            return pending.remove(at: index)
        }
        return nil
    }

    func waitResponse(
        requestSeq: Int, frames: DecodedFrames, sessionID: UInt64, timeout: TimeInterval = 5
    ) -> [String: Any]? {
        collect(frames: frames, sessionID: sessionID, timeout: timeout) { message in
            (message["type"] as? String) == "response"
                && (message["request_seq"] as? NSNumber)?.intValue == requestSeq
        }
    }

    func waitEvent(
        name: String, frames: DecodedFrames, sessionID: UInt64, timeout: TimeInterval = 5
    ) -> [String: Any]? {
        collect(frames: frames, sessionID: sessionID, timeout: timeout) { message in
            (message["type"] as? String) == "event" && (message["event"] as? String) == name
        }
    }

    /// Waits for the first DAP event whose name is in `names` (e.g.
    /// `stopped` or `exited` after `configurationDone`).
    func waitAnyEvent(
        names: Set<String>, frames: DecodedFrames, sessionID: UInt64,
        timeout: TimeInterval = 5
    ) -> [String: Any]? {
        collect(frames: frames, sessionID: sessionID, timeout: timeout) { message in
            (message["type"] as? String) == "event"
                && names.contains(message["event"] as? String ?? "")
        }
    }
}

final class DaemonStdioDapTests: XCTestCase {
    private func fixturePath() -> String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake_dap_adapter.py").path
    }

    private func dapFrame(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return "Content-Length: \(data.count)\r\n\r\n" + String(decoding: data, as: UTF8.self)
    }

    func testDapSpawnAndProtocolRoundTripAgainstFakeAdapter() throws {
        let root = TempDir(label: "dap-e2e")
        let program = root.write("main.swift", "print(\"hi\")\n")
        let daemon = try DaemonHarness(args: ["--stdio", "--root", root.path])
        defer { daemon.forceStop() }
        try daemon.send(hello(id: 1, caps: .all()))
        let pong = daemon.frames.collect(id: 1, timeout: 5)
        guard case .pong(_, _, _, let negotiated) = pong.first else {
            return XCTFail("expected Pong, got \(pong)")
        }
        XCTAssertTrue(negotiated.dap, "daemon must negotiate the dap capability")

        // Spawn the fake adapter process through the daemon.
        try daemon.send(
            .dapSpawn(
                id: 50, program: "python3", args: [fixturePath()], cwd: nil, env: []))
        let spawned = daemon.frames.waitFor(timeout: 5) { response in
            if case .dapSpawned(let id) = response { return id == 50 }
            return false
        }
        XCTAssertNotNil(spawned, "expected dap_spawned for id 50")
        // Adapter stderr is forwarded as dap_stderr frames instead of being
        // drained and discarded.
        let stderrFrame = daemon.frames.waitFor(timeout: 5) { response in
            if case .dapStderr(let id, let data) = response {
                return id == 50 && data.contains("fake-dap: adapter started")
            }
            return false
        }
        XCTAssertNotNil(stderrFrame, "expected adapter stderr as dap_stderr frame")

        let reader = DapFrameReader()
        var nextSeq = 1
        func sendRequest(_ command: String, _ arguments: [String: Any]? = nil) throws -> Int {
            let seq = nextSeq
            nextSeq += 1
            var message: [String: Any] = [
                "seq": seq, "type": "request", "command": command,
            ]
            if let arguments { message["arguments"] = arguments }
            try daemon.send(.dapData(id: 50, data: dapFrame(message)))
            return seq
        }
        func response(_ seq: Int) -> [String: Any] {
            guard let message = reader.waitResponse(
                requestSeq: seq, frames: daemon.frames, sessionID: 50)
            else {
                XCTFail("no DAP response for sequence \(seq)")
                return [:]
            }
            return message
        }

        // initialize -> response + initialized event.
        let initSeq = try sendRequest("initialize", [
            "clientID": "daemon-test", "adapterID": "fake",
            "linesStartAt1": true, "columnsStartAt1": true,
        ])
        let initResponse = response(initSeq)
        XCTAssertEqual(initResponse["success"] as? Bool, true)
        XCTAssertEqual(initResponse["command"] as? String, "initialize")
        let initBody = initResponse["body"] as? [String: Any]
        XCTAssertEqual(initBody?["supportsConfigurationDoneRequest"] as? Bool, true)
        XCTAssertNotNil(
            reader.waitEvent(name: "initialized", frames: daemon.frames, sessionID: 50))

        // launch -> response.
        let launchSeq = try sendRequest("launch", [
            "program": program, "args": [], "cwd": root.path,
        ])
        XCTAssertEqual(response(launchSeq)["success"] as? Bool, true)

        // setBreakpoints -> verified breakpoint.
        let bpSeq = try sendRequest("setBreakpoints", [
            "source": ["name": "main.swift", "path": program],
            "breakpoints": [["line": 4]],
        ])
        let bpBody = response(bpSeq)["body"] as? [String: Any]
        let breakpoints = bpBody?["breakpoints"] as? [[String: Any]]
        XCTAssertEqual(breakpoints?.first?["verified"] as? Bool, true)
        XCTAssertEqual(breakpoints?.first?["line"] as? Int, 4)

        // configurationDone -> stopped at the breakpoint.
        let doneSeq = try sendRequest("configurationDone")
        XCTAssertEqual(response(doneSeq)["success"] as? Bool, true)
        let stopped = reader.waitEvent(name: "stopped", frames: daemon.frames, sessionID: 50)
        XCTAssertEqual((stopped?["body"] as? [String: Any])?["reason"] as? String, "breakpoint")
        XCTAssertEqual((stopped?["body"] as? [String: Any])?["threadId"] as? Int, 1)

        // threads + stackTrace resolve the host source path and line.
        let threadsSeq = try sendRequest("threads")
        let threads = (response(threadsSeq)["body"] as? [String: Any])?["threads"] as? [[String: Any]]
        XCTAssertEqual(threads?.first?["name"] as? String, "main")

        let stackSeq = try sendRequest("stackTrace", ["threadId": 1])
        let frames = (response(stackSeq)["body"] as? [String: Any])?["stackFrames"] as? [[String: Any]]
        XCTAssertEqual(frames?.first?["line"] as? Int, 4)
        let source = frames?.first?["source"] as? [String: Any]
        XCTAssertEqual(source?["path"] as? String, program)

        // scopes + variables (first level and nested reference).
        let scopesSeq = try sendRequest("scopes", ["frameId": 100])
        let scopes = (response(scopesSeq)["body"] as? [String: Any])?["scopes"] as? [[String: Any]]
        XCTAssertEqual(scopes?.first?["name"] as? String, "Locals")
        XCTAssertEqual(scopes?.first?["variablesReference"] as? Int, 1000)

        let varsSeq = try sendRequest("variables", ["variablesReference": 1000])
        let vars = (response(varsSeq)["body"] as? [String: Any])?["variables"] as? [[String: Any]]
        XCTAssertEqual(vars?.first?["name"] as? String, "x")
        XCTAssertEqual(vars?.first?["value"] as? String, "42")
        let objectVar = vars?.first { ($0["name"] as? String) == "obj" }
        XCTAssertEqual(objectVar?["variablesReference"] as? Int, 1001)

        let nestedSeq = try sendRequest("variables", ["variablesReference": 1001])
        let nested = (response(nestedSeq)["body"] as? [String: Any])?["variables"] as? [[String: Any]]
        XCTAssertEqual(nested?.first?["name"] as? String, "field")
        XCTAssertEqual(nested?.first?["value"] as? String, "hello")

        // continue -> response, exited + terminated events.
        let continueSeq = try sendRequest("continue", ["threadId": 1])
        XCTAssertEqual(response(continueSeq)["success"] as? Bool, true)
        let exited = reader.waitEvent(name: "exited", frames: daemon.frames, sessionID: 50)
        XCTAssertEqual((exited?["body"] as? [String: Any])?["exitCode"] as? Int, 0)
        XCTAssertNotNil(reader.waitEvent(name: "terminated", frames: daemon.frames, sessionID: 50))

        // disconnect -> response then adapter exit (terminal daemon Exit).
        let disconnectSeq = try sendRequest("disconnect")
        XCTAssertEqual(response(disconnectSeq)["success"] as? Bool, true)
        let terminal = daemon.frames.collect(id: 50, timeout: 5)
        guard case .exit(let exitID, let code) = terminal.last else {
            return XCTFail("expected adapter Exit, got \(terminal)")
        }
        XCTAssertEqual(exitID, 50)
        XCTAssertEqual(code, 0)

        // Capability gate: a Hello without dap refuses dap_spawn.
        let noDap = Capabilities(exec: true)
        try daemon.send(hello(id: 60, caps: noDap))
        _ = daemon.frames.collect(id: 60, timeout: 5)
        try daemon.send(
            .dapSpawn(id: 61, program: "python3", args: [fixturePath()], cwd: nil, env: []))
        if case .error(_, let code, let message) = daemon.frames.collect(id: 61, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
            XCTAssertTrue(message.contains("Dap capability"), message)
        } else {
            XCTFail("expected Forbidden for unnegotiated Dap capability")
        }

        // Roots gate on cwd and spawn failure surface as terminal errors.
        try daemon.send(hello(id: 62, caps: .all()))
        _ = daemon.frames.collect(id: 62, timeout: 5)
        let outside = TempDir(label: "dap-outside")
        try daemon.send(
            .dapSpawn(
                id: 63, program: "python3", args: [fixturePath()], cwd: outside.path, env: []))
        if case .error(_, let code, let message) = daemon.frames.collect(id: 63, timeout: 5).last {
            XCTAssertEqual(code, .forbidden)
            XCTAssertTrue(message.contains("debug adapter cwd forbidden"), message)
        } else {
            XCTFail("expected Forbidden for cwd outside roots")
        }
        try daemon.send(
            .dapSpawn(
                id: 64, program: "/nonexistent/kestrel-dap-nope", args: [], cwd: nil, env: []))
        if case .error(_, let code, _) = daemon.frames.collect(id: 64, timeout: 5).last {
            XCTAssertEqual(code, .io)
        } else {
            XCTFail("expected Io for missing adapter binary")
        }
        daemon.closeInput()
        XCTAssertEqual(daemon.waitForExit(timeout: 5), 0)
    }
    // MARK: - Real lldb-dap end to end (issue #194 phase 2)

    private func lldbDapExecutable() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "lldb-dap"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// Compiles a tiny C program with debug info, spawns the real
    /// `xcrun lldb-dap` through the daemon's dap_* frames, and drives the
    /// full DAP journey: initialize -> launch -> setBreakpoints ->
    /// configurationDone -> stopped(breakpoint) -> threads/stackTrace/
    /// scopes/variables (real values) -> evaluate -> continue ->
    /// exited/terminated -> disconnect. Skips cleanly on hosts without
    /// Xcode's lldb-dap or a C compiler.
    func testDapRealLldbAdapterMatchesBreakpointAndReadsVariables() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/cc") else {
            throw XCTSkip("cc is not installed; skipping real lldb-dap E2E")
        }
        guard lldbDapExecutable() != nil else {
            throw XCTSkip("xcrun lldb-dap is not available (no Xcode); skipping real lldb-dap E2E")
        }
        let root = TempDir(label: "dap-reallldb")
        let source = root.write("main.c", """
            #include <stdio.h>
            int add(int a, int b) {
                int sum = a + b;
                return sum;
            }
            int main(void) {
                int result = add(40, 2);
                printf("result=%d\\n", result);
                return 0;
            }

            """)
        let binary = root.full("main")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compile.arguments = ["-g", "-O0", "-o", binary, source]
        let compileErr = Pipe()
        compile.standardError = compileErr
        compile.standardOutput = Pipe()
        try compile.run()
        let compileErrData = compileErr.fileHandleForReading.readDataToEndOfFile()
        compile.waitUntilExit()
        guard compile.terminationStatus == 0 else {
            return XCTFail(
                "cc failed to build lldb fixture: "
                + String(decoding: compileErrData, as: UTF8.self))
        }

        let daemon = try DaemonHarness(args: ["--stdio", "--root", root.path])
        defer { daemon.forceStop() }
        try daemon.send(hello(id: 1, caps: .all()))
        let pong = daemon.frames.collect(id: 1, timeout: 5)
        guard case .pong(_, _, _, let negotiated) = pong.first else {
            return XCTFail("expected Pong, got \(pong)")
        }
        XCTAssertTrue(negotiated.dap)

        let sessionID: UInt64 = 70
        // Same adapter command the app's built-in launch config uses.
        try daemon.send(
            .dapSpawn(id: sessionID, program: "xcrun", args: ["lldb-dap"], cwd: root.path, env: []))
        let spawned = daemon.frames.waitFor(timeout: 10) { response in
            if case .dapSpawned(let id) = response { return id == sessionID }
            return false
        }
        XCTAssertNotNil(spawned, "expected dap_spawned for real lldb-dap")

        let reader = DapFrameReader()
        var nextSeq = 1
        func sendRequest(_ command: String, _ arguments: [String: Any]? = nil) throws -> Int {
            let seq = nextSeq
            nextSeq += 1
            var message: [String: Any] = [
                "seq": seq, "type": "request", "command": command,
            ]
            if let arguments { message["arguments"] = arguments }
            try daemon.send(.dapData(id: sessionID, data: dapFrame(message)))
            return seq
        }
        func response(_ seq: Int, timeout: TimeInterval = 15) -> [String: Any] {
            guard let message = reader.waitResponse(
                requestSeq: seq, frames: daemon.frames, sessionID: sessionID,
                timeout: timeout)
            else {
                XCTFail("no DAP response for sequence \(seq)")
                return [:]
            }
            return message
        }

        // initialize -> response.
        let initSeq = try sendRequest("initialize", [
            "clientID": "daemon-test", "clientName": "Kestrel", "adapterID": "lldb",
            "pathFormat": "path", "linesStartAt1": true, "columnsStartAt1": true,
            "supportsConfigurationDoneRequest": true, "supportsRunInTerminalRequest": false,
        ])
        let initResponse = response(initSeq)
        XCTAssertEqual(initResponse["success"] as? Bool, true)
        XCTAssertEqual(initResponse["command"] as? String, "initialize")

        // launch -> response, then the adapter emits initialized.
        let launchSeq = try sendRequest("launch", [
            "program": binary, "args": [], "cwd": root.path,
        ])
        XCTAssertEqual(response(launchSeq)["success"] as? Bool, true)
        XCTAssertNotNil(
            reader.waitEvent(
                name: "initialized", frames: daemon.frames, sessionID: sessionID,
                timeout: 15),
            "lldb-dap never emitted initialized")

        // setBreakpoints on `int sum = a + b;` (line 3) -> verified.
        let bpSeq = try sendRequest("setBreakpoints", [
            "source": ["name": "main.c", "path": source],
            "breakpoints": [["line": 3]],
        ])
        let bpResponse = response(bpSeq)
        XCTAssertEqual(bpResponse["success"] as? Bool, true)
        let bpBody = bpResponse["body"] as? [String: Any]
        let breakpoints = bpBody?["breakpoints"] as? [[String: Any]]
        XCTAssertEqual(breakpoints?.first?["verified"] as? Bool, true)
        XCTAssertEqual(breakpoints?.first?["line"] as? Int, 3)

        // configurationDone -> stopped at the breakpoint.
        let doneSeq = try sendRequest("configurationDone")
        XCTAssertEqual(response(doneSeq)["success"] as? Bool, true)
        guard let stopped = reader.waitEvent(
            name: "stopped", frames: daemon.frames, sessionID: sessionID, timeout: 20),
            let stoppedBody = stopped["body"] as? [String: Any],
            let threadID = (stoppedBody["threadId"] as? NSNumber)?.intValue
        else {
            return XCTFail("lldb-dap never hit the breakpoint")
        }
        XCTAssertEqual(stoppedBody["reason"] as? String, "breakpoint")

        // threads -> stackTrace -> scopes -> variables on the hit thread.
        let threadsSeq = try sendRequest("threads")
        let threadsResponse = response(threadsSeq)
        let threads = (threadsResponse["body"] as? [String: Any])?["threads"] as? [[String: Any]]
        XCTAssertTrue(
            threads?.contains { ($0["id"] as? NSNumber)?.intValue == threadID } == true,
            "stopped thread \(threadID) missing from threads \(String(describing: threads))")

        let stackSeq = try sendRequest("stackTrace", [
            "threadId": threadID, "startFrame": 0, "levels": 20,
        ])
        let stackResponse = response(stackSeq)
        let frames = (stackResponse["body"] as? [String: Any])?["stackFrames"] as? [[String: Any]]
        guard let frame = frames?.first,
              let frameID = (frame["id"] as? NSNumber)?.intValue
        else {
            return XCTFail("stackTrace returned no frames")
        }
        XCTAssertEqual(frame["name"] as? String, "add")
        XCTAssertEqual((frame["line"] as? NSNumber)?.intValue, 3)
        let frameSource = frame["source"] as? [String: Any]
        XCTAssertEqual(frameSource?["path"] as? String, source)

        let scopesSeq = try sendRequest("scopes", ["frameId": frameID])
        let scopesResponse = response(scopesSeq)
        let scopes = (scopesResponse["body"] as? [String: Any])?["scopes"] as? [[String: Any]]
        guard let locals = scopes?.first(where: { ($0["name"] as? String) == "Locals" }),
              let localsReference = (locals["variablesReference"] as? NSNumber)?.intValue,
              localsReference > 0
        else {
            return XCTFail("scopes returned no Locals reference")
        }

        let varsSeq = try sendRequest("variables", ["variablesReference": localsReference])
        let varsResponse = response(varsSeq)
        let variables = (varsResponse["body"] as? [String: Any])?["variables"] as? [[String: Any]]
        let byName = Dictionary(
            uniqueKeysWithValues: (variables ?? []).compactMap { variable -> (String, String)? in
                guard let name = variable["name"] as? String,
                      let value = variable["value"] as? String else { return nil }
                return (name, value)
            })
        XCTAssertEqual(byName["a"], "40", "locals were \(byName)")
        XCTAssertEqual(byName["b"], "2", "locals were \(byName)")

        // evaluate in repl context against the stopped frame.
        let evalSeq = try sendRequest("evaluate", [
            "expression": "a + b", "frameId": frameID, "context": "repl",
        ])
        let evalResponse = response(evalSeq)
        XCTAssertEqual(evalResponse["success"] as? Bool, true)
        let evalResult = (evalResponse["body"] as? [String: Any])?["result"] as? String
        XCTAssertTrue(evalResult?.contains("42") == true, "eval result: \(evalResult ?? "nil")")

        // continue -> program prints result=42 and exits 0.
        let continueSeq = try sendRequest("continue", ["threadId": threadID])
        XCTAssertEqual(response(continueSeq)["success"] as? Bool, true)
        let exited = reader.waitEvent(
            name: "exited", frames: daemon.frames, sessionID: sessionID, timeout: 20)
        XCTAssertEqual(
            (exited?["body"] as? [String: Any])?["exitCode"] as? Int, 0,
            "expected exit code 0, got \(String(describing: exited))")
        XCTAssertNotNil(
            reader.waitEvent(
                name: "terminated", frames: daemon.frames, sessionID: sessionID, timeout: 10))

        // disconnect -> response and the daemon's terminal Exit frame.
        let disconnectSeq = try sendRequest("disconnect")
        _ = reader.waitResponse(
            requestSeq: disconnectSeq, frames: daemon.frames, sessionID: sessionID,
            timeout: 5)
        let terminal = daemon.frames.waitFor(timeout: 10) { response in
            if case .exit(let id, _) = response { return id == sessionID }
            return false
        }
        guard case .exit(let exitID, let code)? = terminal else {
            return XCTFail("expected adapter Exit for id \(sessionID)")
        }
        XCTAssertEqual(exitID, sessionID)
        XCTAssertEqual(code, 0)

        daemon.closeInput()
        XCTAssertEqual(daemon.waitForExit(timeout: 5), 0)
    }

    // MARK: - Real lldb-dap conditional breakpoint (issue #194 phase 3)

    /// Compiles a C loop and runs two real lldb-dap sessions through the
    /// daemon's dap_* channel: a condition that is never true must not
    /// stop (program exits 0), and `i == 2` must stop on the loop body
    /// with `i` evaluating to 2 and then run to exit 0 without another
    /// stop (the false iterations 0, 1, 3, 4 are skipped). Skips cleanly
    /// when lldb-dap or cc is unavailable.
    func testDapRealLldbConditionalBreakpointFalseThenTrue() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/cc") else {
            throw XCTSkip("cc is not installed; skipping real lldb-dap conditional E2E")
        }
        guard lldbDapExecutable() != nil else {
            throw XCTSkip("xcrun lldb-dap is not available (no Xcode); skipping real lldb-dap conditional E2E")
        }
        let root = TempDir(label: "dap-reallldb-cond")
        let source = root.write("main.c", """
            #include <stdio.h>
            int main(void) {
                int total = 0;
                for (int i = 0; i < 5; i++) {
                    total += i;
                }
                printf("total=%d\\n", total);
                return 0;
            }

            """)
        let binary = root.full("main")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compile.arguments = ["-g", "-O0", "-o", binary, source]
        let compileErr = Pipe()
        compile.standardError = compileErr
        compile.standardOutput = Pipe()
        try compile.run()
        let compileErrData = compileErr.fileHandleForReading.readDataToEndOfFile()
        compile.waitUntilExit()
        guard compile.terminationStatus == 0 else {
            return XCTFail(
                "cc failed to build lldb conditional fixture: "
                + String(decoding: compileErrData, as: UTF8.self))
        }

        let daemon = try DaemonHarness(args: ["--stdio", "--root", root.path])
        defer { daemon.forceStop() }
        try daemon.send(hello(id: 1, caps: .all()))
        let pong = daemon.frames.collect(id: 1, timeout: 5)
        guard case .pong(_, _, _, let negotiated) = pong.first else {
            return XCTFail("expected Pong, got \(pong)")
        }
        XCTAssertTrue(negotiated.dap)

        struct ConditionalRun {
            var stopped: [String: Any]?
            var frame: [String: Any]?
            var iValue: String?
            var exitCode: Int?
            var extraStop: [String: Any]?
        }

        func run(condition: String, sessionID: UInt64) throws -> ConditionalRun {
            try daemon.send(.dapSpawn(
                id: sessionID, program: "xcrun", args: ["lldb-dap"],
                cwd: root.path, env: []))
            let spawned = daemon.frames.waitFor(timeout: 10) { response in
                if case .dapSpawned(let id) = response { return id == sessionID }
                return false
            }
            XCTAssertNotNil(spawned, "expected dap_spawned for session \(sessionID)")

            let reader = DapFrameReader()
            var nextSeq = 1
            func sendRequest(_ command: String, _ arguments: [String: Any]? = nil) throws -> Int {
                let seq = nextSeq
                nextSeq += 1
                var message: [String: Any] = [
                    "seq": seq, "type": "request", "command": command,
                ]
                if let arguments { message["arguments"] = arguments }
                try daemon.send(.dapData(id: sessionID, data: dapFrame(message)))
                return seq
            }
            func response(_ seq: Int, timeout: TimeInterval = 15) -> [String: Any] {
                guard let message = reader.waitResponse(
                    requestSeq: seq, frames: daemon.frames, sessionID: sessionID,
                    timeout: timeout)
                else {
                    XCTFail("no DAP response for sequence \(seq)")
                    return [:]
                }
                return message
            }

            let initSeq = try sendRequest("initialize", [
                "clientID": "daemon-test", "clientName": "Kestrel", "adapterID": "lldb",
                "pathFormat": "path", "linesStartAt1": true, "columnsStartAt1": true,
                "supportsConfigurationDoneRequest": true,
                "supportsRunInTerminalRequest": false,
            ])
            let initResponse = response(initSeq)
            XCTAssertEqual(initResponse["success"] as? Bool, true)
            let caps = initResponse["body"] as? [String: Any]
            XCTAssertEqual(
                caps?["supportsConditionalBreakpoints"] as? Bool, true,
                "lldb-dap should advertise supportsConditionalBreakpoints: \(String(describing: caps))")

            let launchSeq = try sendRequest("launch", [
                "program": binary, "args": [], "cwd": root.path,
            ])
            XCTAssertEqual(response(launchSeq)["success"] as? Bool, true)
            XCTAssertNotNil(
                reader.waitEvent(
                    name: "initialized", frames: daemon.frames, sessionID: sessionID,
                    timeout: 15),
                "lldb-dap never emitted initialized")

            // `total += i;` is line 5 in main.c.
            let bpSeq = try sendRequest("setBreakpoints", [
                "source": ["name": "main.c", "path": source],
                "breakpoints": [["line": 5, "condition": condition]],
            ])
            let bpResponse = response(bpSeq)
            XCTAssertEqual(bpResponse["success"] as? Bool, true)
            let breakpoints = (bpResponse["body"] as? [String: Any])?["breakpoints"] as? [[String: Any]]
            XCTAssertEqual(
                breakpoints?.first?["verified"] as? Bool, true,
                "conditional breakpoint should verify: \(String(describing: breakpoints))")

            let doneSeq = try sendRequest("configurationDone")
            XCTAssertEqual(response(doneSeq)["success"] as? Bool, true)
            let first = reader.waitAnyEvent(
                names: ["stopped", "exited"], frames: daemon.frames,
                sessionID: sessionID, timeout: 20)
            if (first?["event"] as? String) == "stopped" {
                let stoppedBody = first?["body"] as? [String: Any]
                let threadID = (stoppedBody?["threadId"] as? NSNumber)?.intValue ?? 1
                XCTAssertEqual(stoppedBody?["reason"] as? String, "breakpoint")
                let threadsSeq = try sendRequest("threads")
                _ = response(threadsSeq)
                let stackSeq = try sendRequest("stackTrace", [
                    "threadId": threadID, "startFrame": 0, "levels": 20,
                ])
                let stackResponse = response(stackSeq)
                let stackBody = stackResponse["body"] as? [String: Any]
                let stackFrames = stackBody?["stackFrames"] as? [[String: Any]]
                let frame = stackFrames?.first
                let frameID = (frame?["id"] as? NSNumber)?.intValue ?? 0
                XCTAssertEqual(frame?["name"] as? String, "main")
                XCTAssertEqual((frame?["line"] as? NSNumber)?.intValue, 5)
                let evalSeq = try sendRequest("evaluate", [
                    "expression": "i", "frameId": frameID, "context": "repl",
                ])
                let evalResponse = response(evalSeq)
                let iValue = (evalResponse["body"] as? [String: Any])?["result"] as? String
                let continueSeq = try sendRequest("continue", ["threadId": threadID])
                XCTAssertEqual(response(continueSeq)["success"] as? Bool, true)
                let exited = reader.waitEvent(
                    name: "exited", frames: daemon.frames, sessionID: sessionID,
                    timeout: 20)
                let exitCode = (exited?["body"] as? [String: Any])?["exitCode"] as? Int
                // Any second stop on the false iterations would have been
                // emitted before `exited` and still be pending here.
                let extraStop = reader.waitEvent(
                    name: "stopped", frames: daemon.frames, sessionID: sessionID,
                    timeout: 1)
                _ = reader.waitEvent(
                    name: "terminated", frames: daemon.frames, sessionID: sessionID,
                    timeout: 5)
                let discSeq = try sendRequest("disconnect")
                _ = response(discSeq, timeout: 5)
                _ = daemon.frames.waitFor(timeout: 10) { response in
                    if case .exit(let id, _) = response { return id == sessionID }
                    return false
                }
                return ConditionalRun(
                    stopped: first, frame: frame, iValue: iValue,
                    exitCode: exitCode, extraStop: extraStop)
            } else {
                let exitCode = (first?["body"] as? [String: Any])?["exitCode"] as? Int
                _ = reader.waitEvent(
                    name: "terminated", frames: daemon.frames, sessionID: sessionID,
                    timeout: 5)
                let strayStop = reader.waitEvent(
                    name: "stopped", frames: daemon.frames, sessionID: sessionID,
                    timeout: 1)
                let discSeq = try sendRequest("disconnect")
                _ = response(discSeq, timeout: 5)
                _ = daemon.frames.waitFor(timeout: 10) { response in
                    if case .exit(let id, _) = response { return id == sessionID }
                    return false
                }
                return ConditionalRun(
                    stopped: nil, frame: nil, iValue: nil,
                    exitCode: exitCode, extraStop: strayStop)
            }
        }

        // Condition never true: lldb-dap must run to exit 0 with no stop.
        let falseRun = try run(condition: "i == 99", sessionID: 71)
        XCTAssertNil(falseRun.stopped, "false condition must not stop: \(String(describing: falseRun.stopped))")
        XCTAssertNil(falseRun.extraStop, "false condition must not stop: \(String(describing: falseRun.extraStop))")
        XCTAssertEqual(falseRun.exitCode, 0, "false-condition run should exit 0")

        // Condition true only at i == 2: first stop has i == 2, and
        // continue runs to exit 0 without another stop.
        let trueRun = try run(condition: "i == 2", sessionID: 72)
        XCTAssertNotNil(trueRun.stopped, "condition i == 2 must stop")
        XCTAssertEqual(trueRun.frame?["name"] as? String, "main")
        XCTAssertEqual((trueRun.frame?["line"] as? NSNumber)?.intValue, 5)
        XCTAssertTrue(
            trueRun.iValue?.contains("2") == true,
            "condition i == 2 stopped with i = \(trueRun.iValue ?? "nil")")
        XCTAssertNil(trueRun.extraStop, "continue from i == 2 must not stop again: \(String(describing: trueRun.extraStop))")
        XCTAssertEqual(trueRun.exitCode, 0)

        daemon.closeInput()
        XCTAssertEqual(daemon.waitForExit(timeout: 5), 0)
    }
}
