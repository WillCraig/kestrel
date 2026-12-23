import CryptoKit
import Darwin
import XCTest

@testable import KestrelSSH

private final class TestTempDir {
    let path: String
    let knownHosts: String

    init() {
        path =
            FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-ssh-conn-\(UUID().uuidString)").path
        knownHosts = path + "/known_hosts"
        try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private func makeConfig(
    for server: FakeSSHServer,
    identity: Identity = Identity.generateEd25519(),
    verifier: (any HostKeyVerifier)? = nil,
    timeout: Duration = .seconds(10)
) -> ConnectionConfig {
    let resolvedVerifier: any HostKeyVerifier =
        verifier ?? FixedHostKeyVerifier(server.hostKey.hostKeyFingerprint)
    return ConnectionConfig(
        host: "127.0.0.1", username: "testuser", identity: identity,
        verifier: resolvedVerifier
    )
    .withPort(server.port)
    .withTimeout(timeout)
}

private func unusedLocalPort() throws -> UInt16 {
    let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else {
        throw NSError(domain: "Test", code: Int(errno), userInfo: nil)
    }
    defer { Darwin.close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bindResult = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0 else {
        throw NSError(domain: "Test", code: Int(errno), userInfo: nil)
    }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(descriptor, $0, &length)
        }
    }
    guard nameResult == 0 else {
        throw NSError(domain: "Test", code: Int(errno), userInfo: nil)
    }
    return UInt16(bigEndian: bound.sin_port)
}

final class SSHConnectionTests: XCTestCase {
    // MARK: - Handshake / auth

    func testEd25519ConnectsAndDetectsHost() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let identity = Identity.generateEd25519()
        let connection = try SshConnection.connectSync(makeConfig(for: server, identity: identity))
        defer { connection.disconnectSync() }
        XCTAssertEqual(connection.serverVersion, "SSH-2.0-FakeSSH_1.0")
        XCTAssertTrue(connection.serverSignatureAlgorithms.contains("rsa-sha2-512"))
        let output = try connection.execSync("uname -sm")
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdoutStr, "Linux x86_64\n")
        XCTAssertTrue(output.stderr.isEmpty)
        XCTAssertTrue(output.success)
        let commands = server.state.snapshot { $0.commands }
        XCTAssertTrue(commands.contains(where: { $0.contains("uname -sm") }), "\(commands)")
        XCTAssertEqual(server.state.snapshot { $0.lastAuthUsername }, "testuser")
        XCTAssertEqual(server.state.snapshot { $0.lastAuthAlgorithm }, "ssh-ed25519")
    }

    func testECDSACurvesAuthenticate() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        for curve in [SSHECDSACurve.nistp256, .nistp384, .nistp521] {
            let identity = Identity.generateECDSA(curve: curve)
            let connection = try SshConnection.connectSync(
                makeConfig(for: server, identity: identity))
            let output = try connection.execSync("echo-probe")
            XCTAssertEqual(output.status, 0)
            XCTAssertEqual(output.stdoutStr, "echo-ok\n")
            XCTAssertEqual(
                server.state.snapshot { $0.lastAuthAlgorithm }, curve.algorithmName)
            connection.disconnectSync()
        }
    }

    func testHostKeyTypesAccepted() throws {
        let hostKeys: [FakeHostKey] = [
            .defaultEd25519(),
            .ecdsaP256(P256.Signing.PrivateKey()),
            .ecdsaP384(P384.Signing.PrivateKey()),
            .ecdsaP521(P521.Signing.PrivateKey()),
            try .rsa2048(),
        ]
        for hostKey in hostKeys {
            let server = try FakeSSHServer(hostKey: hostKey)
            let connection = try SshConnection.connectSync(makeConfig(for: server))
            let output = try connection.execSync("echo-probe")
            XCTAssertEqual(output.status, 0)
            XCTAssertEqual(output.stdoutStr, "echo-ok\n")
            connection.disconnectSync()
            server.stop()
        }
    }

    func testCipherSuitesAESGCM() throws {
        for suite in [SSHCipherSuite.aes128GCM, .aes256GCM] {
            let server = try FakeSSHServer(cipher: suite)
            let connection = try SshConnection.connectSync(makeConfig(for: server))
            let output = try connection.execSync("echo-probe")
            XCTAssertEqual(output.status, 0)
            XCTAssertEqual(output.stdoutStr, "echo-ok\n")
            connection.disconnectSync()
            server.stop()
        }
    }

    // core/crates/remote/src/client/tests.rs::unknown_host_key_rejected_with_strict_verifier
    func testUnknownHostKeyRejectedWithStrictVerifier() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let tmp = TestTempDir()
        let config = makeConfig(
            for: server, verifier: KnownHostsVerifier.strict(path: tmp.knownHosts))
        XCTAssertThrowsError(try SshConnection.connectSync(config)) { error in
            guard case SSHError.hostKeyRejected(let fingerprint) = error else {
                return XCTFail("expected hostKeyRejected, got \(error)")
            }
            XCTAssertEqual(fingerprint, server.hostKey.hostKeyFingerprint)
        }
        XCTAssertEqual(server.state.snapshot { $0.authAttempts }, 0)
    }

    // core/crates/remote/src/client/tests.rs::accept_new_host_learns_key_then_strict_connects
    func testAcceptNewHostLearnsKeyThenStrictConnects() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let tmp = TestTempDir()
        let first = makeConfig(
            for: server,
            verifier: KnownHostsVerifier.withCallback(
                path: tmp.knownHosts, callback: AcceptNewHost()))
        let connection = try SshConnection.connectSync(first)
        connection.disconnectSync()
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmp.knownHosts))
        let contents = try String(contentsOfFile: tmp.knownHosts, encoding: .utf8)
        XCTAssertTrue(
            contents.hasPrefix("[127.0.0.1]:\(server.port) ssh-ed25519 "), contents)

        // A rejecting callback learns nothing.
        let rejectingDir = TestTempDir()
        let rejecting = makeConfig(
            for: server,
            verifier: KnownHostsVerifier.withCallback(
                path: rejectingDir.knownHosts, callback: RejectUnknownHost()))
        XCTAssertThrowsError(try SshConnection.connectSync(rejecting)) { error in
            guard case SSHError.hostKeyRejected = error else {
                return XCTFail("expected hostKeyRejected, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: rejectingDir.knownHosts))

        let second = makeConfig(
            for: server, verifier: KnownHostsVerifier.strict(path: tmp.knownHosts))
        let strictConnection = try SshConnection.connectSync(second)
        strictConnection.disconnectSync()
    }

    // core/crates/remote/src/client/tests.rs::changed_host_key_fails_over_the_wire
    func testChangedHostKeyFailsOverTheWire() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let tmp = TestTempDir()
        let otherKey = try SSHHostKey(blob: Identity.generateEd25519().publicKeyBlob)
        try KnownHostsFile.learnFile(
            path: tmp.knownHosts, host: "127.0.0.1", port: server.port, key: otherKey)
        let config = makeConfig(
            for: server, verifier: KnownHostsVerifier.strict(path: tmp.knownHosts))
        XCTAssertThrowsError(try SshConnection.connectSync(config)) { error in
            guard case SSHError.hostKeyChanged(let fingerprint, let line) = error else {
                return XCTFail("expected hostKeyChanged, got \(error)")
            }
            XCTAssertEqual(fingerprint, server.hostKey.hostKeyFingerprint)
            XCTAssertEqual(line, 1)
        }
        XCTAssertEqual(server.state.snapshot { $0.authAttempts }, 0)
    }

    // core/crates/remote/src/client/tests.rs::server_rejecting_auth_yields_auth_failed
    func testServerRejectingAuthYieldsAuthFailed() throws {
        let server = try FakeSSHServer(configure: { $0.acceptAuth = false })
        defer { server.stop() }
        XCTAssertThrowsError(try SshConnection.connectSync(makeConfig(for: server))) { error in
            guard case SSHError.authFailed = error else {
                return XCTFail("expected authFailed, got \(error)")
            }
        }
    }

    // core/crates/remote/src/client/tests.rs::connect_times_out_when_host_stalls_auth
    func testConnectTimesOutWhenHostStallsAuth() throws {
        let server = try FakeSSHServer(configure: { $0.hangAuth = true })
        defer { server.stop() }
        let config = makeConfig(for: server, timeout: .milliseconds(300))
        let started = Date()
        XCTAssertThrowsError(try SshConnection.connectSync(config)) { error in
            guard case SSHError.timeout = error else {
                return XCTFail("expected timeout, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
    }

    func testConnectUnreachablePortIsTyped() throws {
        let port = try unusedLocalPort()
        let config = ConnectionConfig(
            host: "127.0.0.1", username: "testuser",
            identity: Identity.generateEd25519(), verifier: AcceptAllVerifier()
        )
        .withPort(port)
        .withTimeout(.seconds(2))
        XCTAssertThrowsError(try SshConnection.connectSync(config)) { error in
            guard case SSHError.unreachable = error else {
                return XCTFail("expected unreachable, got \(error)")
            }
        }
    }

    func testUnsupportedProtocolVersionIsProtocolError() throws {
        let server = try FakeSSHServer(configure: { $0.serverVersion = "SSH-1.5-Old" })
        defer { server.stop() }
        XCTAssertThrowsError(try SshConnection.connectSync(makeConfig(for: server))) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
    }

    // MARK: - Exec / data paths

    func testExecCapturesStdoutStderrExitStatusAndHandlesSplitPackets() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }

        let both = try connection.execSync("both-probe")
        XCTAssertEqual(both.status, 7)
        XCTAssertEqual(both.stdoutStr, "out\n")
        XCTAssertEqual(both.stderrStr, "err\n")
        XCTAssertFalse(both.success)

        XCTAssertThrowsError(try connection.execCheckedSync("both-probe")) { error in
            guard case SSHError.remoteCommand(let command, let status, let stderr) = error else {
                return XCTFail("expected remoteCommand, got \(error)")
            }
            XCTAssertEqual(command, "both-probe")
            XCTAssertEqual(status, 7)
            XCTAssertEqual(stderr, "err\n")
        }

        let split = try connection.execSync("split-probe")
        XCTAssertEqual(split.status, 0)
        XCTAssertEqual(split.stdoutStr, "split-output-data\n")

        let home = try connection.execSync("printf %s \"$HOME\"")
        XCTAssertEqual(home.stdoutStr, "/home/testuser")
        let missingVersion = try connection.execSync("kestrel-remote --version")
        XCTAssertEqual(missingVersion.status, 127)
        server.state.update { $0.installedVersion = "0.2.0" }
        let version = try connection.execSync("kestrel-remote --version")
        XCTAssertEqual(version.status, 0)
        XCTAssertEqual(version.stdoutStr, "kestrel-remote 0.2.0\n")
    }

    // core/crates/remote/src/client/tests.rs::exec_caps_output_per_stream_and_by_default
    func testExecCapsOutputPerStreamAndByDefault() throws {
        let chatty = [UInt8](repeating: 0x78, count: defaultMaxExecOutputBytes + 4096)
        let server = try FakeSSHServer(configure: { $0.chattyStdout = chatty })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }

        let tight = ExecLimits(
            maxStdoutBytes: 1024, maxStderrBytes: 1024, timeout: .seconds(10))
        XCTAssertThrowsError(try connection.execSync("chatty-probe", limits: tight)) { error in
            guard case SSHError.outputTooLarge(let command, let stream, let limit) = error else {
                return XCTFail("expected outputTooLarge, got \(error)")
            }
            XCTAssertEqual(command, "chatty-probe")
            XCTAssertEqual(stream, "stdout")
            XCTAssertEqual(limit, 1024)
        }
        XCTAssertThrowsError(try connection.execSync("chatty-probe")) { error in
            guard case SSHError.outputTooLarge(_, let stream, let limit) = error else {
                return XCTFail("expected outputTooLarge, got \(error)")
            }
            XCTAssertEqual(stream, "stdout")
            XCTAssertEqual(limit, defaultMaxExecOutputBytes)
        }
        // The oversize failures dropped only their channel; the connection
        // remains usable.
        let next = try connection.execSync("echo-probe")
        XCTAssertEqual(next.stdoutStr, "echo-ok\n")
    }

    // core/crates/remote/src/client/tests.rs::exec_streaming_delivers_chunks_without_buffering
    func testExecStreamingDeliversChunksWithoutBuffering() throws {
        let server = try FakeSSHServer(configure: {
            $0.chattyStdout = [UInt8](repeating: 0x79, count: 128 * 1024)
        })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }

        let limits = ExecLimits(maxStdoutBytes: 0, maxStderrBytes: 0, timeout: .seconds(10))
        var seenStdout = 0
        var chunks = 0
        let output = try connection.execStreamingSync("chatty-probe", limits: limits) {
            stream, data in
            XCTAssertEqual(stream, .stdout)
            seenStdout += data.count
            chunks += 1
        }
        XCTAssertEqual(output.status, 0)
        XCTAssertTrue(output.stdout.isEmpty, "streamed output must not buffer")
        XCTAssertTrue(output.stderr.isEmpty)
        XCTAssertEqual(seenStdout, 128 * 1024)
        XCTAssertGreaterThanOrEqual(chunks, 1)
    }

    // core/crates/remote/src/client/tests.rs::exec_with_limits_times_out_when_host_stalls
    func testExecWithLimitsTimesOutWhenHostStalls() throws {
        let server = try FakeSSHServer(configure: { $0.hangExec = true })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }

        let limits = ExecLimits.default.withTimeout(.milliseconds(200))
        let started = Date()
        XCTAssertThrowsError(try connection.execSync("hang-probe", limits: limits)) { error in
            guard case SSHError.deadlineExceeded(let operation, let timeout) = error else {
                return XCTFail("expected deadlineExceeded, got \(error)")
            }
            XCTAssertEqual(operation, "SshConnection::exec")
            XCTAssertEqual(timeout, .milliseconds(200))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5.0)
    }

    func testStreamingChannelEchoesDataAndClosesOnEOF() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let channel = try connection.openExecChannelSync("stdin-probe", timeout: .seconds(5))
        let payload = (0..<100_000).map { UInt8(($0 * 31 + 7) & 0xFF) }
        try channel.send(payload, timeout: .seconds(5))

        let deadline = SSHDeadline(timeout: .seconds(10))
        var echoed: [UInt8] = []
        while echoed.count < payload.count {
            guard
                let event = try channel.nextEvent(
                    deadline: deadline, operation: "test.echo")
            else {
                XCTFail("channel closed before echoing all data")
                break
            }
            if case .data(let data) = event {
                echoed.append(contentsOf: data)
            }
        }
        XCTAssertEqual(echoed, payload)

        try channel.sendEOF(timeout: .seconds(5))
        var sawExit = false
        var sawClosed = false
        while let event = try channel.nextEvent(deadline: deadline, operation: "test.close") {
            switch event {
            case .exitStatus(let status):
                XCTAssertEqual(status, 0)
                sawExit = true
            case .closed:
                sawClosed = true
            default:
                break
            }
            if sawClosed { break }
        }
        XCTAssertTrue(sawExit)
        XCTAssertTrue(sawClosed)
        channel.close(timeout: .seconds(1))
        XCTAssertTrue(channel.isClosed)
        XCTAssertEqual(channel.exitCode, 0)
    }

    func testUploadChannelCollectsDataAndBoundedStderrTail() throws {
        let uploadStderr = [UInt8](repeating: 0x65, count: 200 * 1024)
        let server = try FakeSSHServer(configure: {
            $0.uploadStderr = uploadStderr
            $0.uploadExitStatus = 3
        })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }

        let channel = try connection.openExecChannelSync(
            "mkdir -p '/home/testuser/.kestrel/bin' && cat > '/home/testuser/.kestrel/bin/kestrel-remote'",
            timeout: .seconds(5))
        let binary = Array("REPLACEMENT-BINARY".utf8)
        try channel.send(binary, timeout: .seconds(5))
        try channel.sendEOF(timeout: .seconds(5))

        let deadline = SSHDeadline(timeout: .seconds(10))
        var sawClosed = false
        while let event = try channel.nextEvent(deadline: deadline, operation: "test.upload") {
            if case .closed = event {
                sawClosed = true
                break
            }
        }
        XCTAssertTrue(sawClosed)
        XCTAssertEqual(server.state.snapshot { $0.uploaded }, binary)
        XCTAssertEqual(channel.exitCode, 3)
        XCTAssertEqual(channel.stderrTail.count, SSHDefaults.stderrTailBytes)
        XCTAssertEqual(
            channel.stderrTail,
            Array(uploadStderr.suffix(SSHDefaults.stderrTailBytes)))
        XCTAssertTrue(channel.stderrTailText.allSatisfy { $0 == "e" })
    }

    func testChannelStderrTailIsBoundedTo16KiBAndExitStatusCaptured() throws {
        let stderrBytes = (0..<(200 * 1024)).map { UInt8($0 & 0xFF) }
        let server = try FakeSSHServer(configure: { $0.chattyStderr = stderrBytes })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let channel = try connection.openExecChannelSync("stderr-chatty", timeout: .seconds(5))
        let deadline = SSHDeadline(timeout: .seconds(10))
        var seenStderr = 0
        while let event = try channel.nextEvent(deadline: deadline, operation: "test.stderr") {
            switch event {
            case .extendedData(let type, let data):
                XCTAssertEqual(type, 1)
                seenStderr += data.count
            case .closed:
                break
            default:
                break
            }
            if event == .closed { break }
        }
        XCTAssertEqual(seenStderr, stderrBytes.count)
        XCTAssertEqual(channel.exitCode, 0)
        XCTAssertEqual(channel.stderrTail.count, SSHDefaults.stderrTailBytes)
        XCTAssertEqual(
            channel.stderrTail, Array(stderrBytes.suffix(SSHDefaults.stderrTailBytes)))
    }

    // core/crates/remote/src/client/tests.rs::ensure_daemon_surfaces_daemon_startup_stderr
    func testDaemonStartupFailureSurfacesStderrAndStatus() throws {
        let server = try FakeSSHServer(configure: {
            $0.daemonStartupFailure = (
                "kestrel-remote: --root /definitely/not/a/root: no such directory\n", 2
            )
        })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let channel = try connection.openExecChannelSync(
            "kestrel-remote --stdio --root /definitely/not/a/root", timeout: .seconds(5))
        let deadline = SSHDeadline(timeout: .seconds(5))
        var stderrText = ""
        var closed = false
        while let event = try channel.nextEvent(deadline: deadline, operation: "test.daemon") {
            if case .extendedData(_, let data) = event {
                stderrText += String(decoding: data, as: UTF8.self)
            }
            if case .closed = event {
                closed = true
                break
            }
        }
        XCTAssertTrue(closed)
        XCTAssertEqual(channel.exitCode, 2)
        XCTAssertTrue(stderrText.contains("no such directory"), stderrText)
        XCTAssertTrue(channel.stderrTailText.contains("no such directory"))
    }

    func testChannelCloseTimeoutDoesNotHangOnSilentPeer() throws {
        let server = try FakeSSHServer(configure: {
            $0.hangExec = true
            $0.ignoreChannelClose = true
        })
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let channel = try connection.openExecChannelSync("hang-probe", timeout: .seconds(5))
        let started = Date()
        channel.close(timeout: .milliseconds(100))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(channel.isClosed)
        XCTAssertGreaterThanOrEqual(elapsed, 0.05)
        XCTAssertLessThan(elapsed, 2.0)
    }

    func testConnectionLossClosesOpenChannel() throws {
        let server = try FakeSSHServer()
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        let channel = try connection.openExecChannelSync("stdin-probe", timeout: .seconds(5))
        server.stop()
        let deadline = SSHDeadline(timeout: .seconds(3))
        var closed = false
        while let event = try channel.nextEvent(deadline: deadline, operation: "test.loss") {
            if case .closed = event {
                closed = true
                break
            }
        }
        XCTAssertTrue(closed)
        XCTAssertTrue(channel.isClosed)
        XCTAssertTrue(connection.isClosed)
        connection.disconnectSync(timeout: .seconds(1))
    }

    // core/crates/remote/src/client/tests.rs::upload_bounds_stderr_tail_on_failure
    func testUploadStreamsBinaryAndBoundsStderrOnFailure() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let binary = Array("REPLACEMENT-BINARY".utf8)
        try connection.uploadSync(
            "/home/testuser/.kestrel/bin/kestrel-remote", bytes: binary)
        XCTAssertEqual(server.state.snapshot { $0.uploaded }, binary)
        let commands = server.state.snapshot { $0.commands }
        XCTAssertTrue(commands.contains(where: { $0.contains("cat >") }), "\(commands)")
        XCTAssertTrue(commands.contains(where: { $0.contains("chmod 755") && $0.contains("mv") }))

        let flooding = try FakeSSHServer(configure: {
            $0.uploadStderr = [UInt8](repeating: 0x65, count: 200 * 1024)
            $0.uploadExitStatus = 3
        })
        defer { flooding.stop() }
        let failingConnection = try SshConnection.connectSync(makeConfig(for: flooding))
        defer { failingConnection.disconnectSync() }
        XCTAssertThrowsError(
            try failingConnection.uploadSync(
                "/home/testuser/.kestrel/bin/kestrel-remote", bytes: Array("BIN".utf8))
        ) { error in
            guard case SSHError.remoteCommand(let command, let status, let stderr) = error else {
                return XCTFail("expected remoteCommand, got \(error)")
            }
            XCTAssertTrue(command.contains("cat >"), command)
            XCTAssertEqual(status, 3)
            XCTAssertFalse(stderr.isEmpty)
            XCTAssertLessThanOrEqual(stderr.count, 64 * 1024)
        }
    }

    // MARK: - Cipher / RSA / encrypted-key wire coverage

    func testChaCha20Poly1305SessionAndAESGCMFallback() throws {
        let server = try FakeSSHServer(cipher: .chacha20Poly1305)
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        let output = try connection.execSync("echo-probe")
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdoutStr, "echo-ok\n")
        connection.disconnectSync()

        // Peer that only proposes AES-GCM still negotiates cleanly.
        let aesServer = try FakeSSHServer(cipher: .aes256GCM)
        defer { aesServer.stop() }
        let aesConnection = try SshConnection.connectSync(makeConfig(for: aesServer))
        XCTAssertEqual(try aesConnection.execSync("echo-probe").stdoutStr, "echo-ok\n")
        aesConnection.disconnectSync()
    }

    func testEncryptedIdentityAndRSAUserauthOverChaChaWire() throws {
        let server = try FakeSSHServer(cipher: .chacha20Poly1305)
        defer { server.stop() }
        let fixtureDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let encryptedKeyPEM = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAg8BZ9j+
            pjtjqw3hlNFE++AAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIPJB4YsgtEi0l780
            3OBUqrREkNqfA+Xvr9KwbKIQwb8XAAAAkFlS9+uha716ic2gpT/7rpRB4zeAS5NZMRSlG9
            uYZkGBKRPFIiqs+Wgxs94Nj/KgrYpp00CdlPzripaa6ew/tZnR1w3XIKsS9W21TvnXEHep
            YEtoyhk/nnrJLve02PbR1TC1K1KVjho4kbREsSdee8XH4vhnxUScb7TE51IdtubvsVTxx6
            bn7QW8vJ0IY9kLCA==
            -----END OPENSSH PRIVATE KEY-----
            """
        let encryptedIdentity = try Identity(
            opensshPEM: encryptedKeyPEM, passphrase: "test-pass")
        let encryptedConnection = try SshConnection.connectSync(
            makeConfig(for: server, identity: encryptedIdentity))
        XCTAssertEqual(try encryptedConnection.execSync("echo-probe").stdoutStr, "echo-ok\n")
        encryptedConnection.disconnectSync()
        XCTAssertEqual(server.state.snapshot { $0.lastAuthAlgorithm }, "ssh-ed25519")

        let rsaPEM = try String(
            contentsOf: fixtureDir.appendingPathComponent("id_rsa"), encoding: .utf8)
        let rsaIdentity = try Identity(opensshPEM: rsaPEM)
        let rsaConnection = try SshConnection.connectSync(
            makeConfig(for: server, identity: rsaIdentity))
        XCTAssertEqual(try rsaConnection.execSync("echo-probe").stdoutStr, "echo-ok\n")
        rsaConnection.disconnectSync()
        XCTAssertEqual(server.state.snapshot { $0.lastAuthAlgorithm }, "rsa-sha2-512")
    }

    func testRSAUserauthHonorsServerSigAlgsAndRejectsSHA1Only() throws {
        let sha256Server = try FakeSSHServer(configure: {
            $0.serverSignatureAlgorithms = "ssh-ed25519,rsa-sha2-256"
        })
        defer { sha256Server.stop() }
        let fixtureDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let rsaIdentity = try Identity(
            opensshPEM: try String(
                contentsOf: fixtureDir.appendingPathComponent("id_rsa"), encoding: .utf8))
        let connection = try SshConnection.connectSync(
            makeConfig(for: sha256Server, identity: rsaIdentity))
        XCTAssertEqual(try connection.execSync("echo-probe").status, 0)
        connection.disconnectSync()
        XCTAssertEqual(sha256Server.state.snapshot { $0.lastAuthAlgorithm }, "rsa-sha2-256")

        let sha1Server = try FakeSSHServer(configure: {
            $0.serverSignatureAlgorithms = "ssh-rsa"
        })
        defer { sha1Server.stop() }
        XCTAssertThrowsError(
            try SshConnection.connectSync(makeConfig(for: sha1Server, identity: rsaIdentity))
        ) { error in
            guard case SSHError.unsupportedAlgorithm = error else {
                return XCTFail("expected unsupportedAlgorithm, got \(error)")
            }
        }
        XCTAssertEqual(sha1Server.state.snapshot { $0.authAttempts }, 0)
    }

    func testLoopbackEndToEndJourneyPinnedHostKeyChachaRSAAndEncryptedKey() throws {
        let tmp = TestTempDir()
        let server = try FakeSSHServer(cipher: .chacha20Poly1305)
        defer { server.stop() }
        // Pin the wrong host key first: must fail closed before auth.
        let otherKey = try SSHHostKey(blob: Identity.generateEd25519().publicKeyBlob)
        try KnownHostsFile.learnFile(
            path: tmp.knownHosts, host: "127.0.0.1", port: server.port, key: otherKey)
        let fixtureDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let rsaIdentity = try Identity(
            opensshPEM: try String(
                contentsOf: fixtureDir.appendingPathComponent("id_rsa"), encoding: .utf8))
        let wrongPinConfig = ConnectionConfig(
            host: "127.0.0.1", username: "testuser", identity: rsaIdentity,
            verifier: KnownHostsVerifier.strict(path: tmp.knownHosts)
        ).withPort(server.port).withTimeout(.seconds(10))
        XCTAssertThrowsError(try SshConnection.connectSync(wrongPinConfig)) { error in
            guard case SSHError.hostKeyChanged = error else {
                return XCTFail("expected hostKeyChanged, got \(error)")
            }
        }
        XCTAssertEqual(server.state.snapshot { $0.authAttempts }, 0)

        // Learn the real key; subsequent strict connects pin it.
        try KnownHostsFile.learnFile(
            path: tmp.knownHosts, host: "127.0.0.1", port: server.port,
            key: try SSHHostKey(blob: server.hostKey.blob))
        let encryptedKeyPEM = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAg8BZ9j+
            pjtjqw3hlNFE++AAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIPJB4YsgtEi0l780
            3OBUqrREkNqfA+Xvr9KwbKIQwb8XAAAAkFlS9+uha716ic2gpT/7rpRB4zeAS5NZMRSlG9
            uYZkGBKRPFIiqs+Wgxs94Nj/KgrYpp00CdlPzripaa6ew/tZnR1w3XIKsS9W21TvnXEHep
            YEtoyhk/nnrJLve02PbR1TC1K1KVjho4kbREsSdee8XH4vhnxUScb7TE51IdtubvsVTxx6
            bn7QW8vJ0IY9kLCA==
            -----END OPENSSH PRIVATE KEY-----
            """
        let encryptedIdentity = try Identity(
            opensshPEM: encryptedKeyPEM, passphrase: "test-pass")
        let identities: [(Identity, String)] = [
            (rsaIdentity, "rsa-sha2-512"), (encryptedIdentity, "ssh-ed25519"),
        ]
        for (identity, expectedAlgorithm) in identities {
            let config = ConnectionConfig(
                host: "127.0.0.1", username: "testuser", identity: identity,
                verifier: KnownHostsVerifier.strict(path: tmp.knownHosts)
            ).withPort(server.port).withTimeout(.seconds(10))
            let connection = try SshConnection.connectSync(config)
            let output = try connection.execSync("both-probe")
            XCTAssertEqual(output.stdoutStr, "out\n")
            XCTAssertEqual(output.stderrStr, "err\n")
            XCTAssertEqual(output.status, 7)
            XCTAssertFalse(output.success)
            let channel = try connection.openExecChannelSync("echo-probe", timeout: .seconds(5))
            let deadline = SSHDeadline(timeout: .seconds(5))!
            var sawClosed = false
            while let event = try channel.nextEvent(deadline: deadline, operation: "journey") {
                if case .closed = event {
                    sawClosed = true
                    break
                }
            }
            XCTAssertTrue(sawClosed)
            XCTAssertEqual(server.state.snapshot { $0.lastAuthAlgorithm }, expectedAlgorithm)
            connection.disconnectSync()
        }
    }

    // MARK: - Async API

    func testAsyncConnectExecAndDisconnect() async throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let connection = try await SshConnection.connect(makeConfig(for: server))
        let output = try await connection.exec("echo-probe")
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdoutStr, "echo-ok\n")
        let channel = try await connection.openExecChannel("split-probe", timeout: .seconds(5))
        var collected: [UInt8] = []
        while let event = try channel.nextEvent(timeout: .seconds(5)) {
            if case .data(let data) = event { collected.append(contentsOf: data) }
            if case .closed = event { break }
        }
        XCTAssertEqual(String(decoding: collected, as: UTF8.self), "split-output-data\n")
        await connection.disconnect()
        XCTAssertTrue(connection.isClosed)
    }
}

private struct AcceptAllVerifier: HostKeyVerifier {
    func verify(host: String, port: UInt16, key: SSHHostKey) throws -> Bool {
        true
    }
}
