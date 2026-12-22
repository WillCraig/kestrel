// Port of the transport/channel/bootstrap journeys from
// core/crates/remote/src/client/tests.rs using scripted session/channel
// fakes (the SSH-2 wire itself is covered by KestrelSSHTests). Also covers
// the host-key verifier bridge, error mapping and backoff retries.
#if os(macOS)
import XCTest
import Foundation
import Darwin
import KestrelRemoteProto
import KestrelSSH
@testable import KestrelRemote

private func durationSeconds(_ duration: Duration) -> TimeInterval {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

private final class ScriptedDaemonTransport: DaemonChannelTransport, @unchecked Sendable {
    private let condition = NSCondition()
    private var events: [SSHChannelEvent] = []
    private var closed = false
    private(set) var sentFrames: [[UInt8]] = []
    private(set) var received: [Request] = []
    private(set) var closedTimeout: Duration?
    var onSend: (([UInt8]) -> [SSHChannelEvent])?

    init(initialEvents: [SSHChannelEvent] = []) {
        self.events = initialEvents
    }

    func sendData(_ bytes: [UInt8], timeout: Duration) throws {
        let decoded: (Request, Int)? = try? decode(bytes)
        let responseEvents: [SSHChannelEvent]
        condition.lock()
        sentFrames.append(bytes)
        if let decoded { received.append(decoded.0) }
        let handler = onSend
        condition.unlock()
        responseEvents = handler?(bytes) ?? []
        if !responseEvents.isEmpty {
            enqueue(responseEvents)
        }
    }

    func nextEvent(timeout: Duration) throws -> SSHChannelEvent? {
        condition.lock()
        let deadline: Date? = timeout > .zero ? Date(timeIntervalSinceNow: durationSeconds(timeout)) : nil
        while events.isEmpty {
            if closed {
                condition.unlock()
                return nil
            }
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    condition.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: "ScriptedDaemonTransport.nextEvent", timeout: timeout)
                }
                if !condition.wait(until: Date(timeIntervalSinceNow: remaining)),
                    events.isEmpty
                {
                    condition.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: "ScriptedDaemonTransport.nextEvent", timeout: timeout)
                }
            } else {
                condition.unlock()
                return nil
            }
        }
        let event = events.removeFirst()
        condition.unlock()
        return event
    }

    func enqueue(_ newEvents: [SSHChannelEvent]) {
        condition.lock()
        events.append(contentsOf: newEvents)
        condition.broadcast()
        condition.unlock()
    }

    func closeChannel(timeout: Duration) {
        condition.lock()
        closed = true
        closedTimeout = timeout
        condition.broadcast()
        condition.unlock()
    }
}

private final class FakeSshSession: RemoteSshSession, @unchecked Sendable {
    var uname = "Linux x86_64\n"
    var home = "/home/testuser"
    var installedVersion: String?
    var protocolMajor: UInt32 = 2
    var daemonVersion = "0.2.0"
    var daemonStartupFailure: (stderr: String, status: UInt32)?
    var hangUname = false
    var uploaded: [[UInt8]] = []
    var commands: [String] = []
    var helloTokens: [String?] = []
    var receiveTokenSeen: String?
    var disconnectCount = 0
    var openTimeout: Duration?

    private let lock = NSLock()

    func record(_ command: String) {
        lock.lock()
        commands.append(command)
        lock.unlock()
    }

    func execCommand(_ command: String, limits: KestrelRemote.ExecLimits) throws -> KestrelRemote.CommandOutput {
        record(command)
        if command.contains("uname -sm") {
            if hangUname { Thread.sleep(forTimeInterval: 1.0) }
            return KestrelRemote.CommandOutput(status: 0, stdout: Array(uname.utf8), stderr: [])
        }
        if command.contains("printf %s") {
            return KestrelRemote.CommandOutput(status: 0, stdout: Array(home.utf8), stderr: [])
        }
        if command.contains("--version") {
            if let installedVersion {
                return KestrelRemote.CommandOutput(
                    status: 0, stdout: Array("kestrel-remote \(installedVersion)\n".utf8),
                    stderr: [])
            }
            return KestrelRemote.CommandOutput(status: 127, stdout: [], stderr: [])
        }
        return KestrelRemote.CommandOutput(status: 0, stdout: [], stderr: [])
    }

    func execCheckedCommand(_ command: String, limits: KestrelRemote.ExecLimits) throws -> KestrelRemote.CommandOutput {
        let output = try execCommand(command, limits: limits)
        if output.status == 0 { return output }
        throw RemoteClientError.remoteCommand(
            command: command, status: output.status, stderr: output.stderrStr)
    }

    func uploadFile(_ remotePath: String, bytes: [UInt8], limits: KestrelRemote.ExecLimits) throws {
        lock.lock()
        uploaded.append(bytes)
        commands.append("cat > '\(remotePath)'")
        lock.unlock()
    }

    func openExecTransport(_ command: String, timeout: Duration) throws -> DaemonChannelTransport {
        record(command)
        openTimeout = timeout
        let transport = ScriptedDaemonTransport()
        if let failure = daemonStartupFailure {
            transport.enqueue([
                .extendedData(type: 1, data: Array(failure.stderr.utf8)),
                .exitStatus(failure.status),
                .closed,
            ])
        }
        transport.onSend = { [weak self] bytes in
            guard let self else { return [] }
            let decoded: (Request, Int)? = try? decode(bytes)
            guard let (request, _) = decoded,
                case .hello(let id, _, _, let caps, let token) = request
            else { return [] }
            self.helloTokens.append(token)
            self.receiveTokenSeen = token
            let pong = Response.pong(
                id: id, protocol: self.protocolMajor, version: self.daemonVersion,
                capabilities: negotiateCapabilities(caps, .all()))
            return [.data(try! tryEncode(pong))]
        }
        return transport
    }

    func disconnectTransport(timeout: Duration) {
        disconnectCount += 1
    }
}

private func linuxBinary() -> DaemonBinary {
    DaemonBinary(
        os: .linux, arch: .x86_64, version: "0.2.0", bytes: Array("REPLACEMENT-BINARY".utf8))
}

private func tempKnownHostsFile() throws -> (path: String, cleanup: () -> Void) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "kestrel-known-hosts-\(UUID().uuidString)")
    return (url.path, { try? FileManager.default.removeItem(at: url) })
}

final class SshClientBridgeTests: XCTestCase {
    func testErrorMappingCoversSSHErrorCases() {
        XCTAssertEqual(mapSSHError(.io("x")), .io("x"))
        XCTAssertEqual(mapSSHError(.unreachable("x")), .io("x"))
        XCTAssertEqual(mapSSHError(.protocolError("x")), .ssh("x"))
        XCTAssertEqual(mapSSHError(.cryptoError("x")), .ssh("x"))
        XCTAssertEqual(mapSSHError(.authFailed), .authFailed)
        XCTAssertEqual(mapSSHError(.hostKeyRejected(fingerprint: "fp")), .hostKeyRejected(fingerprint: "fp"))
        XCTAssertEqual(
            mapSSHError(.hostKeyChanged(fingerprint: "fp", line: 3)),
            .hostKeyChanged(fingerprint: "fp", line: 3))
        XCTAssertEqual(mapSSHError(.knownHosts("k")), .knownHosts("k"))
        XCTAssertEqual(mapSSHError(.timeout), .timeout)
        XCTAssertEqual(
            mapSSHError(.deadlineExceeded(operation: "op", timeout: .seconds(2))),
            .deadlineExceeded(operation: "op", timeout: .seconds(2)))
        XCTAssertEqual(
            mapSSHError(.outputTooLarge(command: "c", stream: "stdout", limit: 9)),
            .outputTooLarge(command: "c", stream: "stdout", limit: 9))
        XCTAssertEqual(mapSSHError(.invalidArgument("a")), .invalidArgument("a"))
        XCTAssertEqual(mapSSHError(.closed), .closed)
        XCTAssertEqual(
            mapSSHError(.remoteCommand(command: "c", status: 2, stderr: "err")),
            .remoteCommand(command: "c", status: 2, stderr: "err"))
    }

    func testConfigDefaultsAndVerifierBridge() throws {
        let key = try KestrelSSH.SSHHostKey(ed25519PublicKey: [UInt8](repeating: 7, count: 32))
        let verifier = KestrelRemote.FixedHostKeyVerifier("SHA256:\(key.fingerprint)")
        let identity = KestrelSSH.Identity.generateEd25519()
        let config = makeSSHConnectionConfig(
            host: "host.local", port: 2222, username: "u", identity: identity, verifier: verifier)
        XCTAssertEqual(config.host, "host.local")
        XCTAssertEqual(config.port, 2222)
        XCTAssertEqual(config.connectTimeout, Duration.seconds(15))
        XCTAssertEqual(config.hostKeyPromptTimeout, Duration.seconds(120))

        let bridge = SSHHostKeyVerifierBridge(verifier)
        XCTAssertTrue(try bridge.verify(host: "host.local", port: 2222, key: key))
        let other = try KestrelSSH.SSHHostKey(ed25519PublicKey: [UInt8](repeating: 9, count: 32))
        XCTAssertFalse(try bridge.verify(host: "host.local", port: 2222, key: other))

        // Changed recorded key maps to SSHError.hostKeyChanged.
        let (path, cleanup) = try tempKnownHostsFile()
        defer { cleanup() }
        let otherRemote = RemoteHostKey(algorithm: other.algorithm, blob: other.canonicalBlob)
        let line = KestrelRemote.KnownHostsFile.learnLine(host: "host.local", port: 22, key: otherRemote)
        try Data(line.utf8).write(to: URL(fileURLWithPath: path))
        let strictBridge = SSHHostKeyVerifierBridge(KestrelRemote.KnownHostsVerifier(strictPath: path))
        XCTAssertThrowsError(
            try strictBridge.verify(host: "host.local", port: 22, key: key)
        ) { error in
            guard case SSHError.hostKeyChanged(let fp, _) = error else {
                XCTFail("expected hostKeyChanged, got \(error)")
                return
            }
            XCTAssertEqual(fp, key.fingerprint)
        }

        // A read failure surfaces as knownHosts.
        let dirPath = FileManager.default.temporaryDirectory.appendingPathComponent(
            "kestrel-kh-dir-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dirPath) }
        let badBridge = SSHHostKeyVerifierBridge(KestrelRemote.KnownHostsVerifier(strictPath: dirPath))
        XCTAssertThrowsError(try badBridge.verify(host: "h", port: 22, key: key)) { error in
            guard case SSHError.knownHosts = error else {
                XCTFail("expected knownHosts error, got \(error)")
                return
            }
        }
    }

    func testKnownHostsPromptTimeoutFailsClosed() throws {
        let (path, cleanup) = try tempKnownHostsFile()
        defer { cleanup() }
        let slow = KestrelRemote.FnHostKeyCallback { _, _, _ in
            Thread.sleep(forTimeInterval: 1.0)
            return true
        }
        let verifier = KestrelRemote.KnownHostsVerifier(
            path: path, callback: slow, learnOnTrust: true, promptTimeout: .milliseconds(50))
        let key = try KestrelSSH.SSHHostKey(ed25519PublicKey: [UInt8](repeating: 1, count: 32))
        let remote = RemoteHostKey(algorithm: key.algorithm, blob: key.canonicalBlob)
        let started = Date()
        XCTAssertFalse(try verifier.verify(host: "host", port: 22, key: remote))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}

final class DaemonChannelTests: XCTestCase {
    func testHelloAuthTokenDiagnosticsAndClosedError() throws {
        let session = FakeSshSession()
        let transport = try session.openExecTransport("kestrel-remote --stdio", timeout: .zero)
        let channel = DaemonChannel(transport: transport)
        let result = try channel.hello(id: 1, capabilities: .all(), authToken: "secret-token")
        XCTAssertEqual(result.protocolMajor, 2)
        XCTAssertEqual(result.version, "0.2.0")
        XCTAssertEqual(result.capabilities, .all())
        XCTAssertEqual(session.helloTokens, ["secret-token"])
        channel.close(timeout: .milliseconds(123))
        if let scripted = transport as? ScriptedDaemonTransport {
            XCTAssertEqual(scripted.closedTimeout, .milliseconds(123))
        }
    }

    func testDiagnosticStderrTailAndRemoteCommandOnClose() throws {
        let transport = ScriptedDaemonTransport(initialEvents: [
            .extendedData(type: 1, data: [UInt8](repeating: 0x61, count: 20_000)),
            .extendedData(type: 1, data: Array("TAIL".utf8)),
            .exitStatus(2),
            .closed,
        ])
        let channel = DaemonChannel(transport: transport)
        let req = Request.fsStat(id: 7, path: "x")
        XCTAssertThrowsError(try channel.call(req)) { error in
            guard case RemoteClientError.remoteCommand(let command, let status, let stderr) = error
            else {
                XCTFail("expected remoteCommand, got \(error)")
                return
            }
            XCTAssertEqual(command, "kestrel-remote --stdio")
            XCTAssertEqual(status, 2)
            XCTAssertTrue(stderr.hasSuffix("TAIL"), stderr)
            XCTAssertEqual(stderr.utf8.count, 16 * 1024)
        }
        XCTAssertTrue(channel.stderrSoFar.hasSuffix("TAIL"))
        XCTAssertEqual(channel.exitStatus, 2)
    }

    func testPlainClosedWithoutDiagnosticsIsClosedError() throws {
        let transport = ScriptedDaemonTransport(initialEvents: [.closed])
        let channel = DaemonChannel(transport: transport)
        XCTAssertThrowsError(try channel.call(.fsStat(id: 1, path: "x"))) { error in
            XCTAssertEqual(error as? RemoteClientError, .closed)
        }
    }

    func testCallAndRecvTimeoutsLeaveChannelUsable() throws {
        let session = FakeSshSession()
        let transport = try session.openExecTransport("kestrel-remote --stdio", timeout: .zero)
        let channel = DaemonChannel(transport: transport)
        let started = Date()
        XCTAssertThrowsError(
            try channel.call(.fsStat(id: 77, path: "/home/testuser/x"), timeout: .milliseconds(200))
        ) { error in
            guard case RemoteClientError.deadlineExceeded(let operation, let timeout) = error
            else {
                XCTFail("expected deadlineExceeded, got \(error)")
                return
            }
            XCTAssertEqual(operation, "DaemonChannel::recv")
            XCTAssertEqual(timeout, .milliseconds(200))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.0)
        XCTAssertThrowsError(try channel.recv(timeout: .milliseconds(100))) { error in
            guard case RemoteClientError.deadlineExceeded(let operation, _) = error else {
                XCTFail("expected deadlineExceeded, got \(error)")
                return
            }
            XCTAssertEqual(operation, "DaemonChannel::recv")
        }
        let hello = try channel.hello(id: 78, capabilities: .empty(), timeout: .seconds(2))
        XCTAssertEqual(hello.protocolMajor, 2)
        XCTAssertEqual(hello.version, "0.2.0")
    }

    func testOversizeRequestErrorsAndChannelStaysUsable() throws {
        let session = FakeSshSession()
        let transport = try session.openExecTransport("kestrel-remote --stdio", timeout: .zero)
        let channel = DaemonChannel(transport: transport)
        let big = Request.fsWrite(
            id: 90, path: "big.txt", data: String(repeating: "x", count: 17 << 20), atomic: false)
        XCTAssertThrowsError(try channel.send(big)) { error in
            guard case RemoteClientError.encode(EncodeError.tooLarge) = error else {
                XCTFail("expected encode tooLarge, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try channel.call(big)) { error in
            guard case RemoteClientError.encode(EncodeError.tooLarge) = error else {
                XCTFail("expected encode tooLarge, got \(error)")
                return
            }
        }
        let hello = try channel.hello(id: 91, capabilities: .empty())
        XCTAssertEqual(hello.protocolMajor, 2)
        XCTAssertEqual(hello.version, "0.2.0")
    }
}

final class SshBootstrapTests: XCTestCase {
    func testDetectHostAndUnsupportedPlatform() throws {
        let session = FakeSshSession()
        let host = try detectHost(session)
        XCTAssertEqual(host, HostInfo(os: .linux, arch: .x86_64))
        XCTAssertTrue(session.commands.contains { $0.contains("uname -sm") })
        session.uname = "Plan9 riscv64\n"
        XCTAssertThrowsError(try detectHost(session)) { error in
            guard case RemoteClientError.unsupportedHost = error else {
                XCTFail("expected unsupportedHost, got \(error)")
                return
            }
        }
    }

    func testEnsureDaemonUploadsMissingBinaryThenHandshakes() throws {
        let session = FakeSshSession()
        let daemon = try ensureDaemon(
            connection: session, binaries: [linuxBinary()], config: .default)
        XCTAssertEqual(daemon.hostInfo, HostInfo(os: .linux, arch: .x86_64))
        XCTAssertEqual(daemon.daemonVersion, "0.2.0")
        XCTAssertEqual(daemon.capabilities, .all())
        XCTAssertEqual(session.uploaded, [Array("REPLACEMENT-BINARY".utf8)])
        XCTAssertTrue(session.commands.contains { $0.contains("cat >") })
        XCTAssertTrue(session.commands.contains { $0.contains("--stdio") })
        XCTAssertTrue(
            session.commands.contains { $0.contains("/home/testuser/.kestrel/bin/kestrel-remote") })
        let hello = try daemon.channel.hello(id: 42, capabilities: .empty())
        XCTAssertEqual(hello.protocolMajor, 2)
        XCTAssertEqual(hello.version, "0.2.0")
        daemon.channel.close()
        session.disconnectTransport(timeout: .zero)
        XCTAssertEqual(session.disconnectCount, 1)
    }

    func testEnsureDaemonPassesRootsAndAuthToken() throws {
        let session = FakeSshSession()
        let config = BootstrapConfig(
            roots: [
                "/home/testuser/work/advent-of-code", "/home/testuser/my projects",
                "/home/testuser/a;b",
            ],
            authToken: "daemon-token-0123456789")
        let daemon = try ensureDaemon(
            connection: session, binaries: [linuxBinary()], config: config)
        XCTAssertTrue(
            session.commands.contains {
                $0.contains(
                    "--root '/home/testuser/work/advent-of-code' --root '/home/testuser/my projects' --root '/home/testuser/a;b'"
                )
            }, "\(session.commands)")
        XCTAssertEqual(session.helloTokens, ["daemon-token-0123456789"])
        daemon.channel.close()
    }

    func testEnsureDaemonSkipsUploadWhenVersionCurrent() throws {
        let session = FakeSshSession()
        session.installedVersion = "0.2.0"
        let daemon = try ensureDaemon(
            connection: session, binaries: [linuxBinary()], config: .default)
        XCTAssertTrue(session.uploaded.isEmpty)
        XCTAssertFalse(session.commands.contains { $0.contains("cat >") })
        daemon.channel.close()
    }

    func testEnsureDaemonUpgradesOutdatedBinary() throws {
        let session = FakeSshSession()
        session.installedVersion = "0.1.0"
        let daemon = try ensureDaemon(
            connection: session, binaries: [linuxBinary()], config: .default)
        XCTAssertEqual(session.uploaded, [Array("REPLACEMENT-BINARY".utf8)])
        daemon.channel.close()
    }

    func testEnsureDaemonRejectsProtocolMismatch() throws {
        let session = FakeSshSession()
        session.installedVersion = "0.2.0"
        session.protocolMajor = 99
        XCTAssertThrowsError(
            try ensureDaemon(connection: session, binaries: [linuxBinary()], config: .default)
        ) { error in
            XCTAssertEqual(
                error as? RemoteClientError, .protocolMismatch(expected: 2, got: 99))
        }
    }

    func testEnsureDaemonTimesOutWhenHostStalls() throws {
        let session = FakeSshSession()
        session.hangUname = true
        let config = BootstrapConfig(commandTimeout: .milliseconds(150))
        let started = Date()
        XCTAssertThrowsError(
            try ensureDaemon(connection: session, binaries: [linuxBinary()], config: config)
        ) { error in
            XCTAssertEqual(error as? RemoteClientError, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0)
    }

    func testEnsureDaemonSurfacesDaemonStartupStderr() throws {
        let session = FakeSshSession()
        session.installedVersion = "0.2.0"
        session.daemonStartupFailure = (
            "kestrel-remote: --root /definitely/not/a/root: no such directory\n", 2
        )
        XCTAssertThrowsError(
            try ensureDaemon(connection: session, binaries: [linuxBinary()], config: .default)
        ) { error in
            guard case RemoteClientError.remoteCommand(let command, let status, let stderr) = error
            else {
                XCTFail("expected remoteCommand, got \(error)")
                return
            }
            XCTAssertEqual(command, "kestrel-remote --stdio")
            XCTAssertEqual(status, 2)
            XCTAssertTrue(stderr.contains("no such directory"), stderr)
        }
    }

    func testEnsureDaemonReportsNoMatchingBinary() throws {
        let session = FakeSshSession()
        session.uname = "Darwin arm64\n"
        XCTAssertThrowsError(
            try ensureDaemon(connection: session, binaries: [linuxBinary()], config: .default)
        ) { error in
            XCTAssertEqual(
                error as? RemoteClientError, .noMatchingDaemon(os: "macos", arch: "aarch64"))
        }
    }

    func testInvalidRemoteHomeIsRejected() throws {
        let session = FakeSshSession()
        session.home = "/home/test user"
        session.installedVersion = "0.2.0"
        XCTAssertThrowsError(
            try ensureDaemon(connection: session, binaries: [linuxBinary()], config: .default)
        ) { error in
            XCTAssertEqual(error as? RemoteClientError, .invalidRemoteHome("/home/test user"))
        }
    }
}

final class SshBackoffTests: XCTestCase {
    private func tinyPolicy() -> BackoffPolicy {
        BackoffPolicy(initial: .milliseconds(5), max: .milliseconds(20), multiplier: 2.0, jitter: 0.0)
    }

    func testRetriesUntilAttemptsExhausted() async {
        var attempts = 0
        let started = Date()
        do {
            _ = try await retryWithBackoff(policy: tinyPolicy(), maxAttempts: 3) { () -> Int in
                attempts += 1
                throw RemoteClientError.io("refused")
            }
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? RemoteClientError, .io("refused"))
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.014)
    }

    func testSucceedsAfterTransientFailures() async throws {
        var attempts = 0
        let value = try await retryWithBackoff(policy: tinyPolicy(), maxAttempts: 5) { () -> Int in
            attempts += 1
            if attempts < 3 { throw RemoteClientError.io("transient") }
            return 42
        }
        XCTAssertEqual(value, 42)
        XCTAssertEqual(attempts, 3)
    }

    func testPermanentFailureFailsFast() async {
        var attempts = 0
        let slow = BackoffPolicy(initial: .milliseconds(300), max: .seconds(2), multiplier: 2.0, jitter: 0)
        let started = Date()
        do {
            _ = try await retryWithBackoff(policy: slow, maxAttempts: 4) { () -> Int in
                attempts += 1
                throw RemoteClientError.authFailed
            }
            XCTFail("expected authFailed")
        } catch {
            XCTAssertEqual(error as? RemoteClientError, .authFailed)
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.25)
    }

    func testZeroAttemptsIsInvalidArgument() async {
        do {
            _ = try await retryWithBackoff(policy: tinyPolicy(), maxAttempts: 0) { () -> Int in 1 }
            XCTFail("expected invalidArgument")
        } catch {
            guard case RemoteClientError.invalidArgument = error else {
                XCTFail("expected invalidArgument, got \(error)")
                return
            }
        }
    }

    func testConnectWithBackoffExhaustsAgainstRefusedPort() async {
        // Reserve then release a localhost port so connects fail fast.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        XCTAssertEqual(named, 0)
        let port = UInt16(bigEndian: addr.sin_port)
        close(fd)

        let (path, cleanup) = try! tempKnownHostsFile()
        defer { cleanup() }
        let config = makeSSHConnectionConfig(
            host: "127.0.0.1", port: port, username: "testuser",
            identity: KestrelSSH.Identity.generateEd25519(),
            verifier: KestrelRemote.KnownHostsVerifier(strictPath: path)
        ).withTimeout(.seconds(1))
        let started = Date()
        do {
            _ = try await connectWithBackoff(config: config, policy: tinyPolicy(), maxAttempts: 2)
            XCTFail("expected connect failure")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
        }
    }
}
#endif
