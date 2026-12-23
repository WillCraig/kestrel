import Foundation
import XCTest

@testable import KestrelSSH

private func makeConfig(
    for server: FakeSSHServer, identity: Identity = Identity.generateEd25519()
) -> ConnectionConfig {
    ConnectionConfig(
        host: "127.0.0.1", username: "testuser", identity: identity,
        verifier: FixedHostKeyVerifier(server.hostKey.hostKeyFingerprint)
    )
    .withPort(server.port)
    .withTimeout(.seconds(10))
}

final class SSHKeepaliveRekeyTests: XCTestCase {
    func testKeepaliveTrackerFakeClock() {
        var tracker = SSHKeepaliveTracker(
            interval: .milliseconds(100), countMax: 2, now: 1_000_000_000)
        XCTAssertTrue(tracker.isEnabled)
        XCTAssertEqual(tracker.tick(now: 1_050_000_000), .none)
        XCTAssertEqual(tracker.tick(now: 1_100_000_000), .send)
        XCTAssertEqual(tracker.missed, 1)
        XCTAssertEqual(tracker.tick(now: 1_150_000_000), .none)
        XCTAssertEqual(tracker.tick(now: 1_200_000_000), .send)
        XCTAssertEqual(tracker.missed, 2)
        XCTAssertEqual(tracker.tick(now: 1_250_000_000), .none)
        XCTAssertEqual(tracker.tick(now: 1_300_000_000), .timeout)
        // Any inbound packet resets idle/missed.
        tracker.noteInbound(now: 1_350_000_000)
        XCTAssertEqual(tracker.missed, 0)
        XCTAssertEqual(tracker.tick(now: 1_400_000_000), .none)
        XCTAssertEqual(tracker.tick(now: 1_450_000_000), .send)
        tracker.noteInbound(now: 1_500_000_000)
        XCTAssertEqual(tracker.tick(now: 1_599_999_999), .none)
        XCTAssertEqual(tracker.tick(now: 1_600_000_000), .send)

        var disabled = SSHKeepaliveTracker(interval: .zero, countMax: 2, now: 0)
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(disabled.tick(now: UInt64.max / 2), .none)
    }

    func testKeepaliveRequestsResetIdleAndStopOnClose() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        var config = makeConfig(for: server).withKeepalive(
            interval: .milliseconds(40), countMax: 2)
        config.rekeyBytesLimit = 0
        config.rekeyTimeLimit = .zero
        let connection = try SshConnection.connectSync(config)
        XCTAssertTrue(
            server.state.waitUntil(timeout: 2) { $0.keepaliveRequests >= 2 },
            "expected at least two keepalives, got \(server.state.snapshot { $0.keepaliveRequests })"
        )
        XCTAssertFalse(connection.isClosed)
        XCTAssertEqual(try connection.execSync("echo-probe").stdoutStr, "echo-ok\n")
        connection.disconnectSync()
        // Timers are cancelled on close: no keepalives continue arriving.
        Thread.sleep(forTimeInterval: 0.08)
        let afterClose = server.state.snapshot { $0.keepaliveRequests }
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(server.state.snapshot { $0.keepaliveRequests }, afterClose)
    }

    func testKeepaliveTimeoutClosesWithTypedTimeoutError() throws {
        let server = try FakeSSHServer(configure: { $0.dropKeepalives = true })
        defer { server.stop() }
        var config = makeConfig(for: server).withKeepalive(
            interval: .milliseconds(40), countMax: 2)
        config.rekeyBytesLimit = 0
        config.rekeyTimeLimit = .zero
        let connection = try SshConnection.connectSync(config)
        let deadline = Date(timeIntervalSinceNow: 3)
        while !connection.isClosed && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(connection.isClosed)
        XCTAssertEqual(connection.closeError, .timeout)
        XCTAssertGreaterThanOrEqual(server.state.snapshot { $0.keepaliveRequests }, 2)
        XCTAssertThrowsError(try connection.openSessionSync(timeout: .milliseconds(100))) {
            error in
            guard case SSHError.timeout = error else {
                return XCTFail("expected timeout, got \(error)")
            }
        }
    }

    private func makeEchoChannel(_ connection: SshConnection) throws -> SSHChannel {
        try connection.openExecChannelSync("stdin-probe", timeout: .seconds(5))
    }

    private func sendAndReadEcho(
        channel: SSHChannel, payload: [UInt8], deadline: SSHDeadline
    ) throws -> [UInt8] {
        try channel.send(payload, timeout: .seconds(5))
        var received: [UInt8] = []
        while received.count < payload.count {
            guard let event = try channel.nextEvent(deadline: deadline, operation: "test.echo")
            else { break }
            if case .data(let data) = event {
                received.append(contentsOf: data)
            }
        }
        return received
    }

    func testExplicitClientInitiatedRekeyMidChannel() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let channel = try makeEchoChannel(connection)
        let deadline = SSHDeadline(timeout: .seconds(10))!
        let first: [UInt8] = Array("before-rekey-".utf8) + (0..<200).map { UInt8($0 & 0xff) }
        XCTAssertEqual(
            try sendAndReadEcho(channel: channel, payload: first, deadline: deadline), first)

        server.state.update { $0.holdRekey = true }
        let rekeyDone = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var rekeyError: Error?
        Thread.detachNewThread {
            do {
                try connection.rekeySync(timeout: .seconds(5))
            } catch {
                resultLock.lock()
                rekeyError = error
                resultLock.unlock()
            }
            rekeyDone.signal()
        }
        XCTAssertTrue(
            server.state.waitUntil(timeout: 3) { $0.rekeyHeld }, "server never entered held rekey")

        // Sent while the client is inside KEX: must be queued on the client
        // until NEWKEYS, then delivered intact.
        let duringRekey: [UInt8] = (0..<300).map { UInt8(($0 * 7 + 3) & 0xff) }
        try channel.send(duringRekey, timeout: .seconds(5))
        XCTAssertEqual(server.state.snapshot { $0.kexCount }, 1)
        server.state.releaseRekeyHold()
        XCTAssertEqual(rekeyDone.wait(timeout: .now() + .seconds(5)), .success)
        resultLock.lock()
        let capturedError = rekeyError
        resultLock.unlock()
        XCTAssertNil(capturedError)

        XCTAssertEqual(connection.rekeyCount, 1)
        XCTAssertTrue(
            server.state.waitUntil(timeout: 2) { $0.kexCount == 2 },
            "server did not finish rekey: \(server.state.snapshot { $0.kexCount })")
        let keys = server.state.snapshot { $0.derivedClientKeys }
        guard keys.count >= 2 else { return XCTFail("expected two derived keys, got \(keys)") }
        XCTAssertNotEqual(keys[0], keys[1])

        var echoed: [UInt8] = []
        while echoed.count < duringRekey.count {
            guard let event = try channel.nextEvent(deadline: deadline, operation: "test.echo")
            else { break }
            if case .data(let data) = event { echoed.append(contentsOf: data) }
        }
        XCTAssertEqual(echoed, duringRekey)

        let after: [UInt8] = Array("after-rekey-".utf8) + (0..<150).map { UInt8($0 & 0xff) }
        XCTAssertEqual(
            try sendAndReadEcho(channel: channel, payload: after, deadline: deadline), after)
        XCTAssertEqual(connection.rekeyCount, 1)
    }
    func testServerInitiatedRekeyQueuesTrafficAndKeepsSessionID() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        let connection = try SshConnection.connectSync(makeConfig(for: server))
        defer { connection.disconnectSync() }
        let channel = try makeEchoChannel(connection)
        let deadline = SSHDeadline(timeout: .seconds(10))!
        let before: [UInt8] = Array("pre-server-rekey-".utf8)
        XCTAssertEqual(
            try sendAndReadEcho(channel: channel, payload: before, deadline: deadline), before)
        let originalSessionID = connection.sessionID

        server.state.update {
            $0.holdRekey = true
            $0.initiateRekey = true
        }
        let payload2: [UInt8] = (0..<180).map { UInt8(($0 * 3 + 1) & 0xff) }
        let payload3: [UInt8] = (0..<220).map { UInt8(($0 * 5 + 2) & 0xff) }
        // This packet wakes the idle server loop, which starts a
        // server-initiated KEXINIT before processing it.
        try channel.send(payload2, timeout: .seconds(5))
        XCTAssertTrue(
            server.state.waitUntil(timeout: 3) { $0.rekeyHeld },
            "server never reached held server-initiated rekey")
        // Client reader is inside KEX: this send must be queued until NEWKEYS.
        try channel.send(payload3, timeout: .seconds(5))
        XCTAssertEqual(connection.rekeyCount, 0)
        server.state.releaseRekeyHold()

        var received: [UInt8] = []
        let expectedCount = payload2.count + payload3.count
        while received.count < expectedCount {
            guard let event = try channel.nextEvent(deadline: deadline, operation: "test.echo")
            else { break }
            if case .data(let data) = event { received.append(contentsOf: data) }
        }
        XCTAssertEqual(received, payload2 + payload3)
        XCTAssertEqual(connection.rekeyCount, 1)
        XCTAssertTrue(server.state.waitUntil(timeout: 2) { $0.kexCount == 2 })
        let keys = server.state.snapshot { $0.derivedClientKeys }
        guard keys.count >= 2 else { return XCTFail("expected two derived keys, got \(keys)") }
        XCTAssertNotEqual(keys[0], keys[1])
        // Key derivation must use the original session identifier.
        XCTAssertEqual(connection.sessionID, originalSessionID)
        let after: [UInt8] = Array("post-server-rekey-".utf8)
        XCTAssertEqual(
            try sendAndReadEcho(channel: channel, payload: after, deadline: deadline), after)
    }

    func testByteThresholdTriggersClientRekeyDuringLiveStream() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        var config = makeConfig(for: server).withRekeyLimits(
            bytes: 64 * 1024, time: .zero)
        config.rekeyBytesLimit = 64 * 1024
        let connection = try SshConnection.connectSync(config)
        defer { connection.disconnectSync() }
        let channel = try makeEchoChannel(connection)
        let deadline = SSHDeadline(timeout: .seconds(10))!
        let payload = (0..<(160 * 1024)).map { UInt8(($0 * 31 + 7) & 0xff) }
        XCTAssertEqual(
            try sendAndReadEcho(channel: channel, payload: payload, deadline: deadline), payload)
        let waitDeadline = Date(timeIntervalSinceNow: 3)
        while connection.rekeyCount == 0 && Date() < waitDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertGreaterThanOrEqual(connection.rekeyCount, 1)
        XCTAssertTrue(server.state.waitUntil(timeout: 2) { $0.kexCount >= 2 })
        let keys = server.state.snapshot { $0.derivedClientKeys }
        guard keys.count >= 2 else { return XCTFail("expected two derived keys, got \(keys)") }
        XCTAssertNotEqual(keys[0], keys[1])
        let after: [UInt8] = Array("post-byte-rekey-".utf8)
        XCTAssertEqual(
            try sendAndReadEcho(channel: channel, payload: after, deadline: deadline), after)
    }

    func testTimeThresholdTriggersClientRekey() throws {
        let server = try FakeSSHServer()
        defer { server.stop() }
        var config = makeConfig(for: server).withRekeyLimits(
            bytes: 0, time: .milliseconds(80))
        config.rekeyBytesLimit = 0
        config.rekeyTimeLimit = .milliseconds(80)
        let connection = try SshConnection.connectSync(config)
        defer { connection.disconnectSync() }
        let deadline = Date(timeIntervalSinceNow: 3)
        while connection.rekeyCount == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertGreaterThanOrEqual(connection.rekeyCount, 1)
        XCTAssertTrue(server.state.waitUntil(timeout: 2) { $0.kexCount >= 2 })
        let keys = server.state.snapshot { $0.derivedClientKeys }
        guard keys.count >= 2 else { return XCTFail("expected two derived keys, got \(keys)") }
        XCTAssertNotEqual(keys[0], keys[1])
        XCTAssertEqual(try connection.execSync("echo-probe").stdoutStr, "echo-ok\n")
    }

    func testRekeyAcrossAllCipherSuitesContinuesSequenceNumbers() throws {
        for suite in [SSHCipherSuite.aes128GCM, .aes256GCM, .chacha20Poly1305] {
            let server = try FakeSSHServer(cipher: suite)
            defer { server.stop() }
            let connection = try SshConnection.connectSync(makeConfig(for: server))
            defer { connection.disconnectSync() }
            let channel = try makeEchoChannel(connection)
            let deadline = SSHDeadline(timeout: .seconds(10))!
            let before: [UInt8] = Array("suite-before-".utf8) + (0..<64).map { UInt8($0) }
            XCTAssertEqual(
                try sendAndReadEcho(channel: channel, payload: before, deadline: deadline), before)
            try connection.rekeySync(timeout: .seconds(5))
            XCTAssertEqual(connection.rekeyCount, 1)
            XCTAssertTrue(server.state.waitUntil(timeout: 2) { $0.kexCount == 2 })
            let keys = server.state.snapshot { $0.derivedClientKeys }
            guard keys.count >= 2 else { return XCTFail("expected two derived keys for \(suite)") }
            XCTAssertNotEqual(keys[0], keys[1])
            let after: [UInt8] = Array("suite-after-".utf8) + (0..<96).map { UInt8($0 & 0x5a) }
            XCTAssertEqual(
                try sendAndReadEcho(channel: channel, payload: after, deadline: deadline), after)
        }
    }

    func testRekeyDuplicateKexInitSameCookieToleratedConflictingRejected() throws {
        let sameServer = try FakeSSHServer()
        defer { sameServer.stop() }
        let sameConnection = try SshConnection.connectSync(makeConfig(for: sameServer))
        sameServer.state.update { $0.rekeyDuplicateKexInit = "same" }
        try sameConnection.rekeySync(timeout: .seconds(5))
        XCTAssertEqual(sameConnection.rekeyCount, 1)
        XCTAssertTrue(sameServer.state.waitUntil(timeout: 2) { $0.kexCount == 2 })
        XCTAssertEqual(try sameConnection.execSync("echo-probe").stdoutStr, "echo-ok\n")
        sameConnection.disconnectSync()

        let conflictServer = try FakeSSHServer()
        defer { conflictServer.stop() }
        let conflictConnection = try SshConnection.connectSync(makeConfig(for: conflictServer))
        conflictServer.state.update { $0.rekeyDuplicateKexInit = "conflict" }
        XCTAssertThrowsError(try conflictConnection.rekeySync(timeout: .seconds(5))) { error in
            guard case SSHError.protocolError = error else {
                return XCTFail("expected protocolError, got \(error)")
            }
        }
        XCTAssertTrue(conflictConnection.isClosed)
        conflictConnection.disconnectSync(timeout: .seconds(1))
    }

}
