// Ports the daemon stateful manager behaviour from core/crates/remote:
// ExecManager (exec.rs), PtyManager (pty.rs), LspManager (lsp.rs),
// DaemonFs + watch/search (fs.rs), and the daemon dispatch gates/token/
// capabilities/v2 protocol from main.rs, exercised in-process through
// DaemonServer and a captured ResponseSink.
#if os(macOS)
    import XCTest
    import Foundation
    import KestrelRemoteProto
    @testable import KestrelRemote

    final class FrameBuffer: @unchecked Sendable {
        let sink: ResponseSink
        private let condition = NSCondition()
        private var frames: [Response] = []

        init() {
            let buffer = FrameHolder()
            self.sink = ResponseSink { frame in
                buffer.append(frame)
                return true
            }
            self.holder = buffer
        }

        private let holder: FrameHolder

        func collect(id: UInt64, timeout: TimeInterval = 5) -> [Response] {
            holder.collect(id: id, timeout: timeout)
        }

        func next(timeout: TimeInterval = 5) -> Response? {
            holder.next(timeout: timeout)
        }

        func waitFor(
            timeout: TimeInterval = 5, predicate: (Response) -> Bool
        ) -> [Response] {
            holder.waitFor(timeout: timeout, predicate: predicate)
        }
    }

    final class FrameHolder: @unchecked Sendable {
        private let condition = NSCondition()
        private var frames: [Response] = []

        func append(_ frame: [UInt8]) {
            let decoded: (Response, Int)? = try! decode(frame)
            guard let (response, _) = decoded else { return }
            condition.lock()
            frames.append(response)
            condition.broadcast()
            condition.unlock()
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

        func next(timeout: TimeInterval) -> Response? {
            condition.lock()
            let deadline = Date(timeIntervalSinceNow: timeout)
            while frames.isEmpty {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    condition.unlock()
                    return nil
                }
                if !condition.wait(until: Date(timeIntervalSinceNow: remaining)),
                    Date() >= deadline, frames.isEmpty
                {
                    condition.unlock()
                    return nil
                }
            }
            let frame = frames.removeFirst()
            condition.unlock()
            return frame
        }

        func waitFor(timeout: TimeInterval, predicate: (Response) -> Bool) -> [Response] {
            condition.lock()
            let deadline = Date(timeIntervalSinceNow: timeout)
            var collected: [Response] = []
            while true {
                var index = 0
                while index < frames.count {
                    if predicate(frames[index]) {
                        collected.append(frames.remove(at: index))
                        condition.unlock()
                        return collected
                    }
                    index += 1
                }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    condition.unlock()
                    return collected
                }
                if !condition.wait(until: Date(timeIntervalSinceNow: remaining)),
                    Date() >= deadline
                {
                    condition.unlock()
                    return collected
                }
            }
        }
    }

    final class DaemonTempRoot {
        let path: String

        init(label: String = "daemon") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(
                "kestrel-\(label)-\(getpid())-\(UUID().uuidString)")
            try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            path = url.path
        }

        deinit {
            try? FileManager.default.removeItem(atPath: path)
        }

        @discardableResult
        func write(_ relative: String, _ contents: String) -> String {
            let full = (path as NSString).appendingPathComponent(relative)
            let parent = (full as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: parent, withIntermediateDirectories: true)
            try? Data(contents.utf8).write(to: URL(fileURLWithPath: full))
            return full
        }

        @discardableResult
        func write(_ relative: String, bytes: [UInt8]) -> String {
            let full = (path as NSString).appendingPathComponent(relative)
            let parent = (full as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(
                atPath: parent, withIntermediateDirectories: true)
            try? Data(bytes).write(to: URL(fileURLWithPath: full))
            return full
        }

        func full(_ relative: String) -> String {
            (path as NSString).appendingPathComponent(relative)
        }

        func mkdir(_ relative: String) {
            let full = self.full(relative)
            try? FileManager.default.createDirectory(
                atPath: full, withIntermediateDirectories: true)
        }
    }

    func makeServer(
        roots: [String]? = nil, token: String? = nil, buffer: FrameBuffer,
        ptyConfig: PtyConfig = .default, lspConfig: LspConfig = .default
    ) throws -> DaemonServer {
        try DaemonServer(
            roots: roots, requiredToken: token, sink: buffer.sink, ptyConfig: ptyConfig,
            lspConfig: lspConfig)
    }

    func hello(
        id: UInt64 = 1, protocolMajor: UInt32 = 2, caps: Capabilities = .all(),
        token: String? = nil
    ) -> Request {
        .hello(
            id: id, protocol: protocolMajor, version: "test", capabilities: caps, authToken: token)
    }

    @discardableResult
    func handshake(_ server: DaemonServer, _ buffer: FrameBuffer, id: UInt64 = 1) -> [Response] {
        XCTAssertTrue(server.handle(hello(id: id)))
        return buffer.collect(id: id)
    }

    func execRequest(
        id: UInt64, _ program: String, _ args: [String] = [], cwd: String? = nil,
        env: [EnvEntry] = [], stdin: String? = nil, timeoutMs: UInt64? = nil
    ) -> Request {
        .exec(
            id: id, program: program, args: args, cwd: cwd, env: env, stdin: stdin,
            timeoutMs: timeoutMs)
    }

    func streamText(_ frames: [Response], id: UInt64, stream: KestrelRemoteProto.Stream) -> String {
        var out = ""
        for frame in frames {
            if case .output(let seen, let seenStream, let data) = frame,
                seen == id, seenStream == stream
            {
                out += data
            }
        }
        return out
    }

    final class StatefulDaemonExecTests: XCTestCase {
        func testExecEchoStderrExitEnvCwdStdinAndSpawnFailure() throws {
            let root = DaemonTempRoot(label: "exec")
            let sub = root.full("sub")
            try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
            root.write("notes.txt", "inside\n")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            _ = handshake(server, buffer)

            server.handle(execRequest(id: 2, "echo", ["hello"]))
            let echo = buffer.collect(id: 2)
            XCTAssertEqual(streamText(echo, id: 2, stream: .stdout), "hello\n")
            XCTAssertEqual(echo.last, .exit(id: 2, code: 0))

            server.handle(
                execRequest(id: 3, "sh", ["-c", "echo out; echo err >&2; exit 7"]))
            let mixed = buffer.collect(id: 3)
            XCTAssertEqual(streamText(mixed, id: 3, stream: .stdout), "out\n")
            XCTAssertEqual(streamText(mixed, id: 3, stream: .stderr), "err\n")
            XCTAssertEqual(mixed.last, .exit(id: 3, code: 7))

            server.handle(
                execRequest(
                    id: 4, "sh", ["-c", "pwd; echo $KESTREL_TEST_ENV"], cwd: "sub",
                    env: [EnvEntry(key: "KESTREL_TEST_ENV", value: "layered")]))
            let envOut = streamText(buffer.collect(id: 4), id: 4, stream: .stdout)
            XCTAssertTrue(envOut.contains("sub"), envOut)
            XCTAssertTrue(envOut.contains("layered"), envOut)

            server.handle(execRequest(id: 5, "sh", ["-c", "pwd"]))
            let defaultCwdOut = streamText(buffer.collect(id: 5), id: 5, stream: .stdout)
            XCTAssertTrue(defaultCwdOut.contains(root.path), defaultCwdOut)

            // Spawn failure is a terminal Io error with no Exit, and the daemon
            // keeps serving.
            server.handle(execRequest(id: 6, "/nonexistent/kestrel-nope"))
            let failed = buffer.collect(id: 6)
            XCTAssertEqual(failed.count, 1)
            if case .error(let id, let code, _) = failed[0] {
                XCTAssertEqual(id, 6)
                XCTAssertEqual(code, .io)
            } else {
                XCTFail("expected spawn Io error, got \(failed)")
            }

            // Signal-killed child reports 128 + signo.
            server.handle(execRequest(id: 7, "sh", ["-c", "kill -TERM $$"]))
            let signaled = buffer.collect(id: 7)
            XCTAssertEqual(signaled.last, .exit(id: 7, code: 143))

            // stdin is piped and closed.
            server.handle(execRequest(id: 8, "cat", stdin: "piped in\n"))
            let cat = buffer.collect(id: 8)
            XCTAssertEqual(streamText(cat, id: 8, stream: .stdout), "piped in\n")
            XCTAssertEqual(cat.last, .exit(id: 8, code: 0))

            // Ids are reusable after the terminal frame.
            server.handle(execRequest(id: 2, "echo", ["reused"]))
            XCTAssertEqual(streamText(buffer.collect(id: 2), id: 2, stream: .stdout), "reused\n")
            server.shutdown()
        }

        func testExecTimeoutCancelDuplicateAndShutdown() throws {
            let root = DaemonTempRoot(label: "exec-cancel")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            _ = handshake(server, buffer)

            server.handle(execRequest(id: 10, "sleep", ["30"], timeoutMs: 100))
            let timedOut = buffer.collect(id: 10)
            if case .error(let id, let code, _) = timedOut.last {
                XCTAssertEqual(id, 10)
                XCTAssertEqual(code, .timeout)
            } else {
                XCTFail("expected timeout, got \(timedOut)")
            }

            server.handle(execRequest(id: 11, "sleep", ["30"]))
            // Duplicate while running is refused without disturbing the stream.
            server.handle(execRequest(id: 11, "echo", ["dupe"]))
            let duplicate = buffer.waitFor { response in
                if case .error(let id, let code, _) = response, id == 11, code == .invalidInput {
                    return true
                }
                return false
            }
            XCTAssertEqual(duplicate.count, 1)

            // Cancel kills the child; the Ack precedes the Cancelled terminal.
            server.handle(.cancel(id: 12, target: 11))
            var ackIndex: Int?
            var cancelledIndex: Int?
            var seen: [Response] = []
            while seen.count < 10 {
                guard let frame = buffer.next(timeout: 3) else { break }
                seen.append(frame)
                if case .ack(let id) = frame, id == 12 { ackIndex = seen.count - 1 }
                if case .error(let id, let code, _) = frame, id == 11, code == .cancelled {
                    cancelledIndex = seen.count - 1
                    break
                }
            }
            XCTAssertNotNil(ackIndex, "\(seen)")
            XCTAssertNotNil(cancelledIndex, "\(seen)")
            if let ackIndex, let cancelledIndex {
                XCTAssertLessThan(ackIndex, cancelledIndex, "\(seen)")
            }

            // Large output streams in multiple chunks without deadlocking.
            server.handle(
                execRequest(
                    id: 13, "sh",
                    ["-c", "awk 'BEGIN { for (i = 0; i < 20000; i++) print \"kestrel-line\" }'"]))
            let large = buffer.collect(id: 13, timeout: 10)
            XCTAssertEqual(large.last, .exit(id: 13, code: 0))
            let text = streamText(large, id: 13, stream: .stdout)
            XCTAssertEqual(text.components(separatedBy: "\n").count - 1, 20000)
            XCTAssertGreaterThan(
                large.filter {
                    if case .output = $0 { return true }
                    return false
                }.count, 4)

            // Shutdown kills a long-running child and returns promptly.
            server.handle(execRequest(id: 14, "sleep", ["30"]))
            Thread.sleep(forTimeInterval: 0.1)
            let started = Date()
            server.shutdown()
            XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
        }

        func testExecRootsConfinement() throws {
            let base = DaemonTempRoot(label: "roots")
            let proj = base.full("proj")
            let shared = base.full("shared")
            let outside = base.full("outside")
            for dir in [proj, shared, outside] {
                try FileManager.default.createDirectory(
                    atPath: dir, withIntermediateDirectories: true)
            }
            try FileManager.default.createDirectory(
                atPath: (proj as NSString).appendingPathComponent("sub"),
                withIntermediateDirectories: true)
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [proj, shared], buffer: buffer)
            _ = handshake(server, buffer)

            server.handle(
                execRequest(id: 1, "sh", ["-c", "touch marker"], cwd: outside))
            let forbidden = buffer.collect(id: 1)
            XCTAssertEqual(forbidden.count, 1)
            if case .error(let id, let code, _) = forbidden[0] {
                XCTAssertEqual(id, 1)
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail("expected Forbidden, got \(forbidden)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/marker"))

            server.handle(execRequest(id: 2, "echo", ["no"], cwd: "../outside"))
            let escape = buffer.collect(id: 2)
            if case .error(let id, let code, _) = escape.last {
                XCTAssertEqual(id, 2)
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail("expected Forbidden, got \(escape)")
            }

            server.handle(execRequest(id: 3, "echo", ["in-shared"], cwd: shared))
            let sharedOut = buffer.collect(id: 3)
            XCTAssertEqual(streamText(sharedOut, id: 3, stream: .stdout), "in-shared\n")

            server.handle(execRequest(id: 4, "sh", ["-c", "pwd"], cwd: "sub"))
            let subOut = streamText(buffer.collect(id: 4), id: 4, stream: .stdout)
            XCTAssertTrue(subOut.contains("proj"), subOut)
            XCTAssertTrue(
                subOut.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("sub"), subOut)

            server.handle(execRequest(id: 5, "sh", ["-c", "pwd"]))
            let defaultOut = streamText(buffer.collect(id: 5), id: 5, stream: .stdout)
            XCTAssertTrue(defaultOut.contains("proj"), defaultOut)
            server.shutdown()
        }
    }

    final class StatefulDaemonFsTests: XCTestCase {
        func testFsReadWriteListStatSlicesAndSymlinks() throws {
            let root = DaemonTempRoot(label: "fs")
            let outside = DaemonTempRoot(label: "fs-outside")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            _ = handshake(server, buffer)
            // Atomic write + read round-trip preserving CRLF bytes.
            root.mkdir("src")
            server.handle(
                .fsWrite(id: 1, path: "src/main.rs", data: "fn main() {}\r\n", atomic: true))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 1))
            XCTAssertEqual(
                try String(contentsOfFile: root.full("src/main.rs"), encoding: .utf8),
                "fn main() {}\r\n")
            server.handle(
                .fsRead(id: 2, path: "src/main.rs", offset: nil, maxBytes: nil))
            XCTAssertEqual(
                buffer.collect(id: 2),
                [.fsReadResult(id: 2, path: "src/main.rs", data: "fn main() {}\r\n", eof: true)])

            server.handle(.fsStat(id: 3, path: "src/main.rs"))
            let statFrames = buffer.collect(id: 3)
            if case .fsStatResult(_, let stat) = statFrames.last {
                XCTAssertEqual(stat.kind, .file)
                XCTAssertEqual(stat.size, 14)
                XCTAssertEqual(stat.path, "src/main.rs")
                XCTAssertFalse(stat.path.hasPrefix("/"))
            } else {
                XCTFail("expected stat result, got \(statFrames)")
            }

            root.write("src/.hidden", "h")
            server.handle(.fsList(id: 4, path: "src", includeHidden: false))
            let listFrames = buffer.collect(id: 4)
            if case .fsListResult(_, _, let entries) = listFrames.last {
                XCTAssertEqual(entries.map(\.name), ["main.rs"])
                XCTAssertEqual(entries.first?.kind, .file)
            } else {
                XCTFail("expected list result, got \(listFrames)")
            }
            server.handle(.fsList(id: 5, path: "src", includeHidden: true))
            if case .fsListResult(_, _, let entries) = buffer.collect(id: 5).last {
                XCTAssertEqual(entries.map(\.name), [".hidden", "main.rs"])
            } else {
                XCTFail("expected list result with hidden")
            }

            // UTF-8 slice boundaries: valid trailing partial char shrinks, a
            // leading mid-character offset skips continuation bytes.
            root.write("utf8.txt", "héllo wörld")
            server.handle(.fsRead(id: 6, path: "utf8.txt", offset: 0, maxBytes: 2))
            XCTAssertEqual(
                buffer.collect(id: 6),
                [.fsReadResult(id: 6, path: "utf8.txt", data: "h", eof: false)])
            server.handle(.fsRead(id: 7, path: "utf8.txt", offset: 1, maxBytes: 2))
            XCTAssertEqual(
                buffer.collect(id: 7),
                [.fsReadResult(id: 7, path: "utf8.txt", data: "é", eof: false)])
            server.handle(.fsRead(id: 8, path: "utf8.txt", offset: 2, maxBytes: 3))
            XCTAssertEqual(
                buffer.collect(id: 8),
                [.fsReadResult(id: 8, path: "utf8.txt", data: "ll", eof: false)])
            server.handle(.fsRead(id: 9, path: "utf8.txt", offset: 999, maxBytes: nil))
            XCTAssertEqual(
                buffer.collect(id: 9),
                [.fsReadResult(id: 9, path: "utf8.txt", data: "", eof: true)])

            root.write("bad.bin", bytes: [0xFF, 0xFE, 0x00])
            server.handle(.fsRead(id: 10, path: "bad.bin", offset: nil, maxBytes: nil))
            if case .error(let id, let code, _) = buffer.collect(id: 10).last {
                XCTAssertEqual(id, 10)
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail("expected invalid UTF-8 error")
            }

            // Path errors.
            server.handle(.fsRead(id: 11, path: "src", offset: nil, maxBytes: nil))
            if case .error(_, let code, _) = buffer.collect(id: 11).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(.fsList(id: 12, path: "src/main.rs", includeHidden: false))
            if case .error(_, let code, _) = buffer.collect(id: 12).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(.fsStat(id: 13, path: "missing"))
            if case .error(_, let code, _) = buffer.collect(id: 13).last {
                XCTAssertEqual(code, .notFound)
            } else {
                XCTFail()
            }
            server.handle(.fsRead(id: 14, path: "/etc/passwd", offset: nil, maxBytes: nil))
            if case .error(_, let code, _) = buffer.collect(id: 14).last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }

            // Plain write, read-only refusal and directory refusal.
            server.handle(.fsWrite(id: 15, path: "plain.txt", data: "plain", atomic: false))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 15))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o444], ofItemAtPath: root.full("plain.txt"))
            server.handle(.fsWrite(id: 16, path: "plain.txt", data: "no", atomic: true))
            if case .error(_, let code, _) = buffer.collect(id: 16).last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: root.full("plain.txt"))
            server.handle(.fsWrite(id: 17, path: "src", data: "x", atomic: true))
            if case .error(_, let code, _) = buffer.collect(id: 17).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }

            // Atomic write through a live in-root symlink preserves the link;
            // dangling and escaping symlinks are refused.
            root.write("target.txt", "old")
            let linkPath = root.full("link.txt")
            XCTAssertEqual(symlink("target.txt", linkPath), 0)
            server.handle(.fsWrite(id: 18, path: "link.txt", data: "new", atomic: true))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 18))
            XCTAssertEqual(
                try String(contentsOfFile: root.full("target.txt"), encoding: .utf8), "new")
            var linkInfo = stat()
            XCTAssertEqual(lstat(linkPath, &linkInfo), 0)
            XCTAssertEqual(Int32(linkInfo.st_mode) & Int32(S_IFMT), Int32(S_IFLNK))

            let dangling = root.full("dangling.txt")
            XCTAssertEqual(symlink("nowhere.txt", dangling), 0)
            server.handle(.fsWrite(id: 19, path: "dangling.txt", data: "x", atomic: true))
            if case .error(_, let code, _) = buffer.collect(id: 19).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            let outsideFile = outside.write("secret.txt", "secret")
            let escape = root.full("escape.txt")
            XCTAssertEqual(symlink(outsideFile, escape), 0)
            server.handle(.fsWrite(id: 20, path: "escape.txt", data: "x", atomic: true))
            if case .error(_, let code, _) = buffer.collect(id: 20).last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            server.shutdown()
        }

        func testFsV2MutationsAndGates() throws {
            let root = DaemonTempRoot(label: "fs-v2")
            root.write("src/Day14.java", "class Day14 {}\n")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)

            // Session 1: protocol 1 advertising everything -> no FsMutate.
            XCTAssertTrue(server.handle(hello(id: 1, protocolMajor: 1)))
            let pong1 = buffer.collect(id: 1)
            if case .pong(_, let protocolMajor, _, let caps) = pong1.first {
                XCTAssertEqual(protocolMajor, 1)
                XCTAssertTrue(caps.fsRead && caps.fsWrite)
                XCTAssertFalse(caps.fsMutate)
            } else {
                XCTFail("expected pong")
            }
            server.handle(.fsCreateDir(id: 2, path: root.full("inputs"), all: true))
            if case .error(_, let code, _) = buffer.collect(id: 2).last {
                XCTAssertEqual(code, .unsupportedProtocol)
            } else {
                XCTFail()
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.full("inputs")))

            // Session 2: protocol 2 without fs_mutate -> Forbidden.
            var caps = Capabilities()
            caps.fsRead = true
            XCTAssertTrue(server.handle(hello(id: 3, protocolMajor: 2, caps: caps)))
            _ = buffer.collect(id: 3)
            server.handle(
                .fsCopy(
                    id: 4, path: root.full("src/Day14.java"), to: root.full("src/Day15.java"),
                    overwrite: false))
            if case .error(_, let code, _) = buffer.collect(id: 4).last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.full("src/Day15.java")))

            // Session 3: protocol 2 + FsMutate -> mutations succeed.
            XCTAssertTrue(server.handle(hello(id: 5, protocolMajor: 2, caps: .all())))
            _ = buffer.collect(id: 5)
            let from = root.full("src/Day14.java")
            let to = root.full("src/Day15.java")

            server.handle(.fsCopy(id: 6, path: from, to: to, overwrite: false))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 6))
            XCTAssertEqual(try String(contentsOfFile: to, encoding: .utf8), "class Day14 {}\n")

            server.handle(.fsCopy(id: 7, path: from, to: to, overwrite: false))
            if case .error(_, let code, _) = buffer.collect(id: 7).last {
                XCTAssertEqual(code, .alreadyExists)
            } else {
                XCTFail()
            }
            server.handle(.fsCopy(id: 8, path: from, to: to, overwrite: true))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 8))
            server.handle(.fsCopy(id: 9, path: from, to: from, overwrite: false))
            if case .error(_, let code, _) = buffer.collect(id: 9).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }

            server.handle(.fsCreateDir(id: 10, path: root.full("inputs/day15"), all: true))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 10))
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.full("inputs/day15")))
            server.handle(.fsCreateDir(id: 11, path: root.full("inputs/day15"), all: true))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 11))
            server.handle(.fsCreateDir(id: 12, path: root.full("inputs/day15"), all: false))
            if case .error(_, let code, _) = buffer.collect(id: 12).last {
                XCTAssertEqual(code, .alreadyExists)
            } else {
                XCTFail()
            }

            let moved = root.full("inputs/day15/Day15.java")
            server.handle(.fsRename(id: 13, path: to, to: moved, overwrite: false))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 13))
            XCTAssertTrue(FileManager.default.fileExists(atPath: moved))
            XCTAssertFalse(FileManager.default.fileExists(atPath: to))

            server.handle(
                .fsRename(id: 14, path: root.path, to: root.full("elsewhere"), overwrite: false))
            if case .error(_, let code, _) = buffer.collect(id: 14).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(
                .fsRename(
                    id: 15, path: root.full("inputs"), to: root.full("inputs/inner"),
                    overwrite: false))
            if case .error(_, let code, _) = buffer.collect(id: 15).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }

            server.handle(.fsRemove(id: 16, path: root.full("inputs/day15")))
            if case .error(_, let code, _) = buffer.collect(id: 16).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(.fsRemove(id: 17, path: root.path))
            if case .error(_, let code, _) = buffer.collect(id: 17).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(.fsRemove(id: 18, path: moved))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 18))
            XCTAssertFalse(FileManager.default.fileExists(atPath: moved))
            server.handle(.fsRemove(id: 19, path: root.full("inputs/day15")))
            XCTAssertEqual(buffer.next(timeout: 2), .ack(id: 19))

            // Read-only destination copy is PermissionDenied in v2.
            let ro = root.full("ro.txt")
            root.write("ro.txt", "keep")
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o444], ofItemAtPath: ro)
            server.handle(.fsCopy(id: 20, path: from, to: ro, overwrite: true))
            if case .error(_, let code, _) = buffer.collect(id: 20).last {
                XCTAssertEqual(code, .permissionDenied)
            } else {
                XCTFail()
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: ro)

            // Paths outside roots are refused on both ends.
            server.handle(
                .fsCopy(id: 21, path: from, to: "/tmp/kestrel-escape.txt", overwrite: false))
            if case .error(_, let code, _) = buffer.collect(id: 21).last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            server.shutdown()
        }

        func testSearchAndWatch() throws {
            let root = DaemonTempRoot(label: "search")
            root.write("src/a.rs", "// needle here\nlet x = 1\n")
            root.write("src/b.txt", "needle in text\nNEEDLE upper\n")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            _ = handshake(server, buffer)
            let fsRoot = root.path

            server.handle(
                .search(
                    id: 1, root: fsRoot, pattern: "needle", regex: false, caseSensitive: false,
                    glob: nil, maxResults: nil))
            var hits: [SearchHit] = []
            while let frame = buffer.next(timeout: 3) {
                if case .searchResult(let id, let hit) = frame, id == 1 { hits.append(hit) }
                if frame.id == 1, case .exit = frame { break }
            }
            XCTAssertEqual(hits.count, 3)
            XCTAssertTrue(hits.allSatisfy { $0.line == 1 || $0.line == 2 })
            XCTAssertTrue(
                hits.contains {
                    $0.path.hasSuffix("a.rs") && $0.line == 1 && $0.text == "// needle here"
                })

            server.handle(
                .search(
                    id: 2, root: fsRoot, pattern: "NEEDLE", regex: false, caseSensitive: true,
                    glob: "*.txt", maxResults: nil))
            var upperHits: [SearchHit] = []
            while let frame = buffer.next(timeout: 3) {
                if case .searchResult(_, let hit) = frame, frame.id == 2 { upperHits.append(hit) }
                if frame.id == 2, case .exit = frame { break }
            }
            XCTAssertEqual(upperHits.count, 1)
            XCTAssertTrue(upperHits[0].path.hasSuffix("b.txt"))
            XCTAssertEqual(upperHits[0].line, 2)

            server.handle(
                .search(
                    id: 3, root: fsRoot, pattern: "needle|upper", regex: true, caseSensitive: false,
                    glob: nil, maxResults: 1))
            var limited: [SearchHit] = []
            while let frame = buffer.next(timeout: 3) {
                if case .searchResult(_, let hit) = frame, frame.id == 3 { limited.append(hit) }
                if frame.id == 3, case .exit = frame { break }
            }
            XCTAssertEqual(limited.count, 1)

            // Errors.
            server.handle(
                .search(
                    id: 4, root: fsRoot, pattern: "", regex: false, caseSensitive: true, glob: nil,
                    maxResults: nil))
            if case .error(_, let code, _) = buffer.collect(id: 4).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(
                .search(
                    id: 5, root: fsRoot, pattern: "(", regex: true, caseSensitive: true, glob: nil,
                    maxResults: nil))
            if case .error(_, let code, _) = buffer.collect(id: 5).last {
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(
                .search(
                    id: 6, root: root.full("missing"), pattern: "x", regex: false,
                    caseSensitive: true, glob: nil, maxResults: nil))
            if case .error(_, let code, _) = buffer.collect(id: 6).last {
                XCTAssertEqual(code, .notFound)
            } else {
                XCTFail()
            }
            server.handle(
                .search(
                    id: 7, root: "/etc", pattern: "x", regex: false, caseSensitive: true, glob: nil,
                    maxResults: nil))
            if case .error(_, let code, _) = buffer.collect(id: 7).last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }

            // Watch registration is complete synchronously: a file created after
            // the request is reported.
            server.handle(.fsWatch(id: 8, path: fsRoot, recursive: true))
            let livePath = root.write("live.rs", "// live\n")
            let created = buffer.waitFor(timeout: 3) { response in
                if case .fsWatchEvent(let id, .created(let path)) = response,
                    id == 8, path.hasSuffix("live.rs")
                {
                    return true
                }
                return false
            }
            XCTAssertEqual(created.count, 1)
            root.write("live.rs", "// changed\n")
            let modified = buffer.waitFor(timeout: 3) { response in
                if case .fsWatchEvent(let id, .modified(let path)) = response,
                    id == 8, path == livePath
                {
                    return true
                }
                return false
            }
            XCTAssertEqual(modified.count, 1)

            // Cancel ends the watch stream with Cancelled and acks the Cancel.
            server.handle(.cancel(id: 9, target: 8))
            let cancelled = buffer.collect(id: 8)
            XCTAssertEqual(
                cancelled.last, .error(id: 8, code: .cancelled, message: "watch cancelled"))
            let ack = buffer.collect(id: 9)
            XCTAssertEqual(ack.last, .ack(id: 9))

            // Watching a missing path fails promptly with NotFound.
            server.handle(.fsWatch(id: 10, path: "missing-dir", recursive: false))
            if case .error(_, let code, _) = buffer.collect(id: 10).last {
                XCTAssertEqual(code, .notFound)
            } else {
                XCTFail()
            }

            // Shutdown ends active watches with Exit 0.
            server.handle(.fsWatch(id: 11, path: fsRoot, recursive: false))
            server.shutdown()
            let ended = buffer.collect(id: 11)
            XCTAssertEqual(ended.last, .exit(id: 11, code: 0))
        }

        func testFSEventsWatchCreateModifyRenameDeleteAndClose() throws {
            let root = DaemonTempRoot(label: "fsevents-watch")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            _ = handshake(server, buffer)
            server.handle(.fsWatch(id: 30, path: root.path, recursive: true))
            // Wait for the stream to settle (the watch start is synchronous, the
            // safety rescan lands at 50 ms; FSEvents coalesces at 100 ms).
            let originalURL = URL(fileURLWithPath: root.full("orig.txt"))
            try "first\n".write(to: originalURL, atomically: true, encoding: .utf8)
            let created = buffer.waitFor(timeout: 5) { response in
                if case .fsWatchEvent(let id, .created(let path)) = response,
                    id == 30, path == originalURL.path
                {
                    return true
                }
                return false
            }
            XCTAssertEqual(created.count, 1)

            try "first line, now modified with more bytes\n".write(
                to: originalURL, atomically: true, encoding: .utf8)
            let modified = buffer.waitFor(timeout: 5) { response in
                if case .fsWatchEvent(let id, .modified(let path)) = response,
                    id == 30, path == originalURL.path
                {
                    return true
                }
                return false
            }
            XCTAssertEqual(modified.count, 1)

            let renamedURL = URL(fileURLWithPath: root.full("renamed.txt"))
            try FileManager.default.moveItem(at: originalURL, to: renamedURL)
            let renamed = buffer.waitFor(timeout: 5) { response in
                if case .fsWatchEvent(let id, .renamed(let from, let to)) = response,
                    id == 30, from == originalURL.path, to == renamedURL.path
                {
                    return true
                }
                return false
            }
            XCTAssertEqual(renamed.count, 1)

            try FileManager.default.removeItem(at: renamedURL)
            let removed = buffer.waitFor(timeout: 5) { response in
                if case .fsWatchEvent(let id, .removed(let path)) = response,
                    id == 30, path == renamedURL.path
                {
                    return true
                }
                return false
            }
            XCTAssertEqual(removed.count, 1)

            // Cancel tears down the FSEvents stream: no events after the terminal.
            server.handle(.cancel(id: 31, target: 30))
            let terminal = buffer.collect(id: 30, timeout: 5)
            XCTAssertEqual(
                terminal.last, .error(id: 30, code: .cancelled, message: "watch cancelled"))
            let afterCancel = root.write("after-cancel.txt", "no event\n")
            _ = afterCancel
            let leaked = buffer.waitFor(timeout: 0.6) { response in
                if case .fsWatchEvent(let id, _) = response { return id == 30 }
                return false
            }
            XCTAssertTrue(leaked.isEmpty, "watch emitted events after close: \(leaked)")
            server.shutdown()
        }
    }

    final class StatefulDaemonPtyLspTests: XCTestCase {
        func testPtyEchoResizeCloseAndErrors() throws {
            let buffer = FrameBuffer()
            let server = try makeServer(roots: nil, buffer: buffer)
            _ = handshake(server, buffer)

            server.handle(
                .ptyOpen(
                    id: 7, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 80, rows: 24))
            let opened = buffer.waitFor(timeout: 2) { response in
                if case .ptyOpened(let id) = response { return id == 7 }
                return false
            }
            XCTAssertEqual(opened.count, 1)
            server.handle(.ptyInput(id: 7, data: "echo hi-from-pty\r\n"))
            var output = ""
            var sawEcho = false
            let echoed = buffer.waitFor(timeout: 3) { frame in
                if case .ptyOutput(let id, let data) = frame, id == 7 {
                    output += data
                    if output.components(separatedBy: "hi-from-pty").count - 1 >= 2 {
                        sawEcho = true
                        return true
                    }
                }
                return false
            }
            XCTAssertEqual(echoed.count, sawEcho ? 1 : 0, output)

            server.handle(.ptyResize(id: 7, cols: 120, rows: 40))
            server.handle(.ptyInput(id: 7, data: "stty size\r\n"))
            var resizedOutput = ""
            let resized = buffer.waitFor(timeout: 3) { frame in
                if case .ptyOutput(let id, let data) = frame, id == 7 {
                    resizedOutput += data
                    return resizedOutput.contains("40 120")
                }
                return false
            }
            XCTAssertEqual(resized.count, 1, resizedOutput)

            server.handle(.ptyClose(id: 7))
            let closed = buffer.collect(id: 7)
            XCTAssertEqual(closed.last?.id, 7)
            if case .exit(let id, _) = closed.last {
                XCTAssertEqual(id, 7)
            } else {
                XCTFail("expected Exit, got \(closed)")
            }

            // Input/resize to a finished session produce no frame and do not
            // disturb the daemon.
            server.handle(.ptyInput(id: 7, data: "echo too-late\r\n"))
            server.handle(.ptyResize(id: 7, cols: 10, rows: 10))
            XCTAssertNil(buffer.next(timeout: 0.2))

            server.handle(
                .ptyOpen(
                    id: 8, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 0, rows: 24))
            if case .error(let id, let code, _) = buffer.collect(id: 8).last {
                XCTAssertEqual(id, 8)
                XCTAssertEqual(code, .invalidInput)
            } else {
                XCTFail()
            }
            server.handle(
                .ptyOpen(
                    id: 9, command: "/nonexistent/kestrel-nope", args: [], cwd: nil, env: [],
                    cols: 80, rows: 24))
            if case .error(let id, let code, _) = buffer.collect(id: 9).last {
                XCTAssertEqual(id, 9)
                XCTAssertEqual(code, .io)
            } else {
                XCTFail()
            }

            // A real session still works after the errors, and cancel ends the
            // stream with Cancelled.
            server.handle(
                .ptyOpen(
                    id: 10, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 80, rows: 24))
            _ = buffer.waitFor(timeout: 2) { response in
                if case .ptyOpened(let id) = response { return id == 10 }
                return false
            }
            server.handle(.cancel(id: 11, target: 10))
            let cancelledFrames = buffer.collect(id: 10, timeout: 5)
            XCTAssertEqual(
                cancelledFrames.last,
                .error(id: 10, code: .cancelled, message: "cancelled by client"))
            server.shutdown()
        }

        func testPtyRootsAndShutdown() throws {
            let base = DaemonTempRoot(label: "pty-roots")
            let proj = base.full("proj")
            let outside = base.full("outside")
            try FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                atPath: outside, withIntermediateDirectories: true)
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [proj], buffer: buffer)
            _ = handshake(server, buffer)
            server.handle(
                .ptyOpen(
                    id: 1, command: "/bin/sh", args: [], cwd: outside, env: [], cols: 80,
                    rows: 24))
            let forbidden = buffer.collect(id: 1)
            XCTAssertEqual(forbidden.last?.id, 1)
            if case .error(_, let code, _) = forbidden.last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail("expected Forbidden, got \(forbidden)")
            }
            XCTAssertFalse(
                forbidden.contains {
                    if case .ptyOpened = $0 { return true }
                    return false
                })

            // Shutdown kills a sleeping session promptly.
            server.handle(
                .ptyOpen(
                    id: 2, command: "/bin/sleep", args: ["30"], cwd: nil, env: [], cols: 80,
                    rows: 24))
            _ = buffer.waitFor(timeout: 2) { response in
                if case .ptyOpened(let id) = response { return id == 2 }
                return false
            }
            let started = Date()
            server.shutdown()
            XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
        }

        func testLspEchoCloseCancelAndErrors() throws {
            let base = DaemonTempRoot(label: "lsp")
            let proj = base.full("proj")
            let outside = base.full("outside")
            try FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                atPath: outside, withIntermediateDirectories: true)
            let buffer = FrameBuffer()
            let server = try makeServer(
                roots: [proj], buffer: buffer,
                lspConfig: LspConfig(shutdownGrace: .milliseconds(100)))
            _ = handshake(server, buffer)

            server.handle(.lspSpawn(id: 1, program: "/bin/cat", args: [], cwd: nil, env: []))
            let spawned = buffer.waitFor(timeout: 2) { response in
                if case .lspSpawned(let id) = response { return id == 1 }
                return false
            }
            XCTAssertEqual(spawned.count, 1)
            server.handle(.lspData(id: 1, data: "abc"))
            let echoed = buffer.waitFor(timeout: 3) { frame in
                if case .lspData(let id, let data) = frame, id == 1 { return data == "abc" }
                return false
            }
            XCTAssertEqual(echoed.count, 1)
            server.handle(.lspClose(id: 1))
            let closed = buffer.collect(id: 1)
            XCTAssertEqual(closed.last, .exit(id: 1, code: 0))

            // Spawn failures and duplicate/cap/root checks.
            server.handle(.lspSpawn(id: 2, program: "", args: [], cwd: nil, env: []))
            if case .error(let id, let code, _) = buffer.collect(id: 2).last {
                XCTAssertEqual(id, 2)
                XCTAssertEqual(code, .io)
            } else {
                XCTFail()
            }
            server.handle(
                .lspSpawn(id: 3, program: "/nonexistent/kestrel-nope", args: [], cwd: nil, env: []))
            if case .error(_, let code, _) = buffer.collect(id: 3).last {
                XCTAssertEqual(code, .io)
            } else {
                XCTFail()
            }
            server.handle(.lspSpawn(id: 4, program: "/bin/sh", args: [], cwd: outside, env: []))
            let forbidden = buffer.collect(id: 4)
            if case .error(_, let code, _) = forbidden.last {
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            XCTAssertFalse(
                forbidden.contains {
                    if case .lspSpawned = $0 { return true }
                    return false
                })

            // Duplicate id does not disturb the live session.
            server.handle(.lspSpawn(id: 5, program: "/bin/cat", args: [], cwd: nil, env: []))
            _ = buffer.waitFor(timeout: 2) { response in
                if case .lspSpawned(let id) = response { return id == 5 }
                return false
            }
            server.handle(.lspSpawn(id: 5, program: "/bin/cat", args: [], cwd: nil, env: []))
            let duplicate = buffer.waitFor(timeout: 2) { response in
                if case .error(let id, let code, _) = response, id == 5, code == .invalidInput {
                    return true
                }
                return false
            }
            XCTAssertEqual(duplicate.count, 1)
            server.handle(.lspData(id: 5, data: "still"))
            _ = buffer.waitFor(timeout: 2) { frame in
                if case .lspData(let id, let data) = frame, id == 5 { return data == "still" }
                return false
            }
            server.handle(.lspClose(id: 5))
            XCTAssertEqual(buffer.collect(id: 5).last, .exit(id: 5, code: 0))

            // Close terminates a silent server after the grace; cancel ends
            // Cancelled.
            server.handle(.lspSpawn(id: 6, program: "/bin/sleep", args: ["30"], cwd: nil, env: []))
            _ = buffer.waitFor(timeout: 2) { response in
                if case .lspSpawned(let id) = response { return id == 6 }
                return false
            }
            server.handle(.lspClose(id: 6))
            let silentClosed = buffer.collect(id: 6, timeout: 3)
            XCTAssertNotNil(silentClosed.last)
            if case .exit = silentClosed.last {
            } else {
                XCTFail("expected Exit, got \(silentClosed)")
            }

            server.handle(.lspSpawn(id: 7, program: "/bin/sleep", args: ["30"], cwd: nil, env: []))
            _ = buffer.waitFor(timeout: 2) { response in
                if case .lspSpawned(let id) = response { return id == 7 }
                return false
            }
            server.handle(.cancel(id: 8, target: 7))
            let cancelled = buffer.collect(id: 7, timeout: 3)
            XCTAssertEqual(
                cancelled.last, .error(id: 7, code: .cancelled, message: "cancelled by client"))
            server.shutdown()
        }
    }

    final class StatefulDaemonGateTests: XCTestCase {
        func testCapabilityProtocolAndTokenGates() throws {
            let root = DaemonTempRoot(label: "gates")
            let buffer = FrameBuffer()
            let server = try makeServer(
                roots: [root.path], token: "0123456789abcdef", buffer: buffer)

            // Token gate: wrong/missing token refuses and closes the session;
            // pre-Hello work gets no capability; correct token opens it.
            XCTAssertTrue(server.handle(execRequest(id: 1, "echo", ["sneaky"])))
            if case .error(let id, let code, _) = buffer.collect(id: 1).last {
                XCTAssertEqual(id, 1)
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            XCTAssertFalse(server.handle(hello(id: 2, token: nil)))
            if case .error(let id, let code, _) = buffer.collect(id: 2).last {
                XCTAssertEqual(id, 2)
                XCTAssertEqual(code, .forbidden)
            } else {
                XCTFail()
            }
            XCTAssertFalse(server.handle(hello(id: 3, token: "wrong-token-0123456789abcdef")))
            _ = buffer.collect(id: 3)

            // A fresh server for the positive path.
            let buffer2 = FrameBuffer()
            let server2 = try makeServer(
                roots: [root.path], token: "0123456789abcdef", buffer: buffer2)
            XCTAssertTrue(server2.handle(hello(id: 1, token: "0123456789abcdef")))
            if case .pong = buffer2.collect(id: 1).first {} else { XCTFail("expected pong") }
            server2.handle(execRequest(id: 2, "echo", ["authenticated"]))
            let out = buffer2.collect(id: 2)
            XCTAssertEqual(streamText(out, id: 2, stream: .stdout), "authenticated\n")

            server2.shutdown()
            server.shutdown()
        }

        /// Issue #192: the interactive shell is code execution, so
        /// pty_open goes through the same token + capability gates as
        /// every other daemon op: refused before Hello or when the
        /// client did not ask for `pty`, served after an authenticated
        /// handshake that negotiated `pty`.
        func testPtyRequiresNegotiatedCapabilityAndToken() throws {
            let root = DaemonTempRoot(label: "pty-gates")
            let buffer = FrameBuffer()
            let server = try makeServer(
                roots: [root.path], token: "0123456789abcdef", buffer: buffer)
            // Unauthenticated handshake closes the session.
            XCTAssertFalse(server.handle(hello(id: 1, token: nil)))
            _ = buffer.collect(id: 1)
            // Pre-Hello pty_open has no negotiated capabilities → Forbidden.
            server.handle(.ptyOpen(
                id: 2, command: "/bin/sh", args: ["-c", "echo sneaky"],
                cwd: nil, env: [], cols: 80, rows: 24))
            guard case .error(let id, let code, _) = buffer.collect(id: 2).last else {
                return XCTFail("expected Forbidden for pre-Hello pty_open")
            }
            XCTAssertEqual(id, 2)
            XCTAssertEqual(code, .forbidden)

            // Authenticated handshake that withholds pty still refuses it.
            let buffer2 = FrameBuffer()
            let server2 = try makeServer(
                roots: [root.path], token: "0123456789abcdef", buffer: buffer2)
            let noPtyCaps = Capabilities(
                exec: true, pty: false, lsp: false, fsRead: false,
                fsWrite: false, fsWatch: false, search: false, fsMutate: false)
            XCTAssertTrue(server2.handle(hello(
                id: 1, token: "0123456789abcdef", caps: noPtyCaps)))
            _ = buffer2.collect(id: 1)
            server2.handle(.ptyOpen(
                id: 2, command: "/bin/sh", args: [], cwd: nil, env: [], cols: 80, rows: 24))
            guard case .error(let id2, let code2, let message2) = buffer2.collect(id: 2).last
            else {
                return XCTFail("expected Forbidden for unnegotiated pty_open")
            }
            XCTAssertEqual(id2, 2)
            XCTAssertEqual(code2, .forbidden)
            XCTAssertTrue(message2.contains("Pty capability was not negotiated"), message2)

            // Token + negotiated pty opens a real shell and closes cleanly.
            let buffer3 = FrameBuffer()
            let server3 = try makeServer(
                roots: [root.path], token: "0123456789abcdef", buffer: buffer3)
            XCTAssertTrue(server3.handle(hello(id: 1, token: "0123456789abcdef")))
            _ = buffer3.collect(id: 1)
            server3.handle(.ptyOpen(
                id: 2, command: "/bin/sh", args: [], cwd: nil, env: [],
                cols: 80, rows: 24))
            let opened = buffer3.waitFor(timeout: 2) { response in
                if case .ptyOpened(let id) = response { return id == 2 }
                return false
            }
            XCTAssertEqual(opened.count, 1)
            server3.handle(.ptyClose(id: 2))
            let closed = buffer3.collect(id: 2)
            if case .exit(let id, _) = closed.last {
                XCTAssertEqual(id, 2)
            } else {
                XCTFail("expected Exit, got \(closed)")
            }
            server3.shutdown()
            server2.shutdown()
            server.shutdown()
        }

        func testStatelessFallbackCancelAndMalformedHello() throws {
            let root = DaemonTempRoot(label: "fallback")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            XCTAssertTrue(server.handle(hello(id: 4, protocolMajor: 99)))
            if case .error(let id, let code, _) = buffer.collect(id: 4).last {
                XCTAssertEqual(id, 4)
                XCTAssertEqual(code, .unsupportedProtocol)
            } else {
                XCTFail()
            }
            XCTAssertTrue(server.handle(.cancel(id: 8, target: 7)))
            XCTAssertEqual(buffer.collect(id: 8).last, .ack(id: 8))
            // Default rollout: no roots means fs confined to cwd; explicit roots
            // tested above. A direct hello negotiates capabilities.
            XCTAssertTrue(server.handle(hello(id: 9, protocolMajor: 2, caps: .all())))
            if case .pong(_, let protocolMajor, _, let caps) = buffer.collect(id: 9).last {
                XCTAssertEqual(protocolMajor, 2)
                XCTAssertTrue(caps.fsMutate)
            } else {
                XCTFail()
            }
            server.shutdown()
        }
    }

    final class DaemonWatchStressTests: XCTestCase {
        func testFSEventsWatchStressUnsubscribeDuringChurn() throws {
            let root = DaemonTempRoot(label: "fsevents-stress")
            let buffer = FrameBuffer()
            let server = try makeServer(roots: [root.path], buffer: buffer)
            _ = handshake(server, buffer)

            let writerQueue = DispatchQueue(label: "kestrel.test.fsevents.writer")
            let stopLock = NSLock()
            var stopWriter = false
            let writerDone = DispatchSemaphore(value: 0)
            writerQueue.async {
                var counter = 0
                while true {
                    stopLock.lock()
                    let shouldStop = stopWriter
                    stopLock.unlock()
                    if shouldStop { break }
                    counter += 1
                    let path = root.full("churn-\(counter % 16).txt")
                    try? "payload \(counter) \(String(repeating: "x", count: counter % 64))\n"
                        .write(toFile: path, atomically: true, encoding: .utf8)
                    if counter % 3 == 0 {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                    if counter % 7 == 0 {
                        try? FileManager.default.createDirectory(
                            atPath: root.full("d\(counter % 4)"), withIntermediateDirectories: true)
                    }
                }
                writerDone.signal()
            }

            var closedIds: Set<UInt64> = []
            // Sequential subscribe/immediate-unsubscribe cycles under active churn.
            for cycle in 0..<50 {
                let watchID = UInt64(10_000 + cycle * 2)
                let cancelID = watchID + 1
                closedIds.insert(watchID)
                server.handle(.fsWatch(id: watchID, path: root.path, recursive: true))
                server.handle(.cancel(id: cancelID, target: watchID))
                let terminal = buffer.collect(id: watchID, timeout: 5)
                XCTAssertEqual(
                    terminal.last,
                    .error(id: watchID, code: .cancelled, message: "watch cancelled"),
                    "cycle \(cycle) terminal")
                let ack = buffer.collect(id: cancelID, timeout: 5)
                XCTAssertEqual(ack.last, .ack(id: cancelID), "cycle \(cycle) ack")
            }

            // Concurrent subscribe/close overlap from multiple threads.
            let group = DispatchGroup()
            let failureLock = NSLock()
            var failures = 0
            for index in 0..<12 {
                let watchID = UInt64(30_000 + index * 2)
                let cancelID = watchID + 1
                closedIds.insert(watchID)
                group.enter()
                Thread.detachNewThread {
                    server.handle(.fsWatch(id: watchID, path: root.path, recursive: true))
                    server.handle(.cancel(id: cancelID, target: watchID))
                    let terminal = buffer.collect(id: watchID, timeout: 5)
                    let ack = buffer.collect(id: cancelID, timeout: 5)
                    let ok: Bool =
                        {
                            if case .error(let id, let code, let message) = terminal.last {
                                return id == watchID && code == .cancelled
                                    && message == "watch cancelled"
                            }
                            return false
                        }() && ack.last == .ack(id: cancelID)
                    if !ok {
                        failureLock.lock()
                        failures += 1
                        failureLock.unlock()
                    }
                    group.leave()
                }
            }
            XCTAssertEqual(group.wait(timeout: .now() + .seconds(15)), .success)
            XCTAssertEqual(failures, 0)

            stopLock.lock()
            stopWriter = true
            stopLock.unlock()
            writerDone.wait()

            // No events for any closed watch id may be delivered after close.
            let leaked = buffer.waitFor(timeout: 0.3) { response in
                closedIds.contains(response.id)
            }
            XCTAssertTrue(leaked.isEmpty, "post-close watch events leaked: \(leaked)")
            server.shutdown()
        }
    }

#endif
