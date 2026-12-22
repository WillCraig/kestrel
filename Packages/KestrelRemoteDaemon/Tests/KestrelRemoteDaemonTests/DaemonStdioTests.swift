// Behaviour tests for the real kestrel-remote --stdio binary over pipes:
// CLI/startup errors, token gate, Hello negotiation, capability/protocol
// gates, stateful Exec/Fs/Search/Watch/PTY/LSP sessions, Cancel, root
// confinement, v2 mutations and EOF shutdown. Ported from
// core/crates/remote/tests/daemon_stdio*.rs.
import XCTest
import Foundation
import Darwin
import KestrelRemoteProto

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
        if process.isRunning { process.terminate() }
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
        try daemon.send(.fsWrite(id: 10, path: "src/main.rs", data: "fn main() {}\r\n", atomic: true))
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
        XCTAssertEqual(watchTerminal.last, .error(id: 21, code: .cancelled, message: "watch cancelled"))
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
