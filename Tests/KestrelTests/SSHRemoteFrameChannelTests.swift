import XCTest
@testable import Kestrel

/// Scripted `RemoteSshCarrier` double: records sends/decisions and
/// lets the test fire carrier events (ready/data/host-key/close) on
/// demand. Send outcomes can be scripted (e.g. WouldBlock first).
final class FakeRemoteSshCarrier: RemoteSshCarrier {
    let handlers: RemoteSshCarrierHandlers
    private let lock = NSLock()

    private(set) var sentFrames: [Data] = []
    private(set) var decisions: [(UInt64, Bool)] = []
    private(set) var closeCount = 0

    /// Scripted outcomes consumed in order; `.sent` once exhausted.
    var sendOutcomes: [RemoteSshSendOutcome] = []
    var kind: RemoteSshFailureKind = .noFailure
    var errorText = ""

    init(handlers: RemoteSshCarrierHandlers) {
        self.handlers = handlers
    }

    func send(_ data: Data) -> RemoteSshSendOutcome {
        lock.lock()
        defer { lock.unlock() }
        let outcome = sendOutcomes.isEmpty ? .sent : sendOutcomes.removeFirst()
        if outcome == .sent {
            sentFrames.append(data)
        }
        return outcome
    }

    func decide(requestID: UInt64, trusted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        decisions.append((requestID, trusted))
    }

    var failureKind: RemoteSshFailureKind { kind }
    var lastError: String { errorText }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closeCount += 1
    }

    // MARK: - Scripted events

    func fireReady() { handlers.ready() }
    func fireData(_ data: Data) { handlers.data(data) }

    func fireHostKey(
        id: UInt64 = 7,
        host: String = "mac.local",
        port: UInt16 = 2222,
        fingerprint: String = "FP123",
        keyType: String = "ssh-ed25519"
    ) {
        handlers.hostKey(RemoteSshHostKeyRequest(
            requestID: id, host: host, port: port,
            fingerprint: fingerprint, keyType: keyType))
    }

    func fireClose(kind: RemoteSshFailureKind, message: String) {
        self.kind = kind
        errorText = message
        handlers.close(kind, message)
    }
}

/// Captures the last carrier created by a fake factory.
final class FakeCarrierFactory {
    var last: FakeRemoteSshCarrier?

    func make(_ handlers: RemoteSshCarrierHandlers) -> RemoteSshCarrier? {
        let carrier = FakeRemoteSshCarrier(handlers: handlers)
        last = carrier
        return carrier
    }
}

/// Lock-guarded capture box for handler callbacks landing on the
/// shim's queue while tests poll from the main actor.
final class CallbackCapture<Value> {
    private let lock = NSLock()
    private var storage: Value?

    func set(_ value: Value) {
        lock.lock()
        defer { lock.unlock() }
        storage = value
    }

    var value: Value? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@MainActor
final class SSHRemoteFrameChannelTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var knownHosts: RemoteKnownHostsStore!
    private var coordinator: RemoteHostKeyPromptCoordinator!
    private var factory: FakeCarrierFactory!
    private var host: RemoteHost!

    override func setUp() {
        super.setUp()
        suiteName = "com.willcraig.kestrel.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        knownHosts = RemoteKnownHostsStore(defaults: defaults)
        coordinator = RemoteHostKeyPromptCoordinator()
        factory = FakeCarrierFactory()
        host = RemoteHost(
            name: "AoC Mac", host: "mac.local", port: 2222, username: "will",
            roots: ["/work"], keyID: UUID())
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeShim(queue: DispatchQueue? = nil) -> SSHRemoteFrameChannel {
        SSHRemoteFrameChannel(
            host: host,
            identityPEM: "test-pem",
            knownHosts: knownHosts,
            promptCoordinator: coordinator,
            carrierFactory: factory.make,
            queue: queue)
    }

    private func waitUntilOrFail(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let ok = await waitUntil(condition)
        XCTAssertTrue(ok, "condition not met within timeout", file: file, line: line)
    }

    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Pin store

    func testKnownHostsStoreRecordPinForgetRoundTrip() {
        XCTAssertNil(knownHosts.pin(host: "mac.local", port: 22))

        let pin = knownHosts.record(
            fingerprint: "SHA256:abc123==", keyType: "ssh-ed25519", host: "mac.local", port: 22)
        XCTAssertEqual(pin.fingerprint, "abc123")
        XCTAssertEqual(knownHosts.pin(host: "mac.local", port: 22), pin)
        // A different port is a different endpoint (OpenSSH-style).
        XCTAssertNil(knownHosts.pin(host: "mac.local", port: 2222))

        // Re-recording the same key keeps the first-seen date.
        let again = knownHosts.record(
            fingerprint: "abc123", keyType: "ssh-ed25519", host: "mac.local", port: 22)
        XCTAssertEqual(again.firstSeenAt, pin.firstSeenAt)

        // Persists across instances over the same defaults.
        let reloaded = RemoteKnownHostsStore(defaults: defaults)
        XCTAssertEqual(reloaded.pin(host: "mac.local", port: 22), pin)

        reloaded.forget(host: "mac.local", port: 22)
        XCTAssertNil(reloaded.pin(host: "mac.local", port: 22))
        XCTAssertNil(RemoteKnownHostsStore(defaults: defaults).pin(host: "mac.local", port: 22))
    }

    func testLegacyHostsJSONStillDecodes() throws {
        // The pre-wave-2B persisted format (synthesized Codable,
        // deferredToDate) must keep loading untouched.
        let legacy = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"AoC","host":"mac.local",\
        "port":22,"username":"will","roots":["/work"],"daemonPort":7899,\
        "keyID":null,"createdAt":780000000}]
        """
        let hosts = try JSONDecoder().decode([RemoteHost].self, from: Data(legacy.utf8))
        XCTAssertEqual(hosts.count, 1)
        XCTAssertEqual(hosts.first?.host, "mac.local")
        XCTAssertNil(hosts.first?.keyID)
        XCTAssertEqual(hosts.first?.effectiveDaemonPort, 7899)
    }

    // MARK: - Shim buffering

    func testPreReadyFramesBufferAndFlushInOrder() async {
        let shim = makeShim()
        XCTAssertNotNil(factory.last)
        let received = CallbackCapture<Data>()
        shim.onData = { received.set($0) }

        shim.sendFrame(Data("one".utf8))
        shim.sendFrame(Data("two".utf8))
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(factory.last?.sentFrames, [])

        factory.last?.fireReady()
        let flushed = await waitUntil { factory.last?.sentFrames.count == 2 }
        XCTAssertTrue(flushed, "buffered frames never flushed")
        XCTAssertEqual(
            factory.last?.sentFrames.map { String(decoding: $0, as: UTF8.self) },
            ["one", "two"])

        factory.last?.fireData(Data("inbound".utf8))
        await waitUntilOrFail { received.value != nil }
        XCTAssertEqual(received.value.flatMap { String(data: $0, encoding: .utf8) }, "inbound")

        shim.close()
        factory.last?.fireData(Data("late".utf8))
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(received.value.flatMap { String(data: $0, encoding: .utf8) }, "inbound",
                       "data delivered after close")
    }

    func testWouldBlockBuffersAndFlushesInOrder() async {
        let shim = makeShim()
        factory.last?.sendOutcomes = [.wouldBlock]
        let closed = CallbackCapture<String>()
        shim.onClose = { closed.set($0 ?? "") }

        factory.last?.fireReady()
        shim.sendFrame(Data("A".utf8))
        shim.sendFrame(Data("B".utf8))

        let flushed = await waitUntil { factory.last?.sentFrames.count == 2 }
        XCTAssertTrue(flushed, "WouldBlock frame was lost or never flushed")
        XCTAssertEqual(
            factory.last?.sentFrames.map { String(decoding: $0, as: UTF8.self) },
            ["A", "B"])
        XCTAssertNil(closed.value, "channel closed on backpressure")
        shim.close()
    }

    // MARK: - Host-key prompts

    func testPromptTrustDecidesAndRecordsPin() async {
        let shim = makeShim()
        defer { shim.close() }

        factory.last?.fireHostKey()
        await waitUntilOrFail { self.coordinator.pending != nil }
        XCTAssertEqual(coordinator.pending?.displayFingerprint, "SHA256:FP123")

        coordinator.trustCurrent()
        await waitUntilOrFail { self.factory.last?.decisions.count == 1 }
        XCTAssertEqual(factory.last?.decisions.first?.0, 7)
        XCTAssertEqual(factory.last?.decisions.first?.1, true)
        XCTAssertEqual(knownHosts.pin(host: "mac.local", port: 2222)?.fingerprint, "FP123")
        XCTAssertNil(coordinator.pending)
    }

    func testPromptCancelDecidesFalseWithoutPin() async {
        let shim = makeShim()
        defer { shim.close() }

        factory.last?.fireHostKey()
        await waitUntilOrFail { self.coordinator.pending != nil }
        coordinator.cancelCurrent()

        await waitUntilOrFail { self.factory.last?.decisions.count == 1 }
        XCTAssertEqual(factory.last?.decisions.first?.1, false)
        XCTAssertNil(knownHosts.pin(host: "mac.local", port: 2222))
    }

    func testPinnedMatchRecheckAutoAcceptsWithoutSheet() async {
        knownHosts.record(
            fingerprint: "FP123", keyType: "ssh-ed25519", host: "mac.local", port: 2222)
        let shim = makeShim()
        defer { shim.close() }

        factory.last?.fireHostKey()
        await waitUntilOrFail { self.factory.last?.decisions.count == 1 }
        XCTAssertEqual(factory.last?.decisions.first?.1, true)
        XCTAssertNil(coordinator.pending, "sheet presented despite pin")
    }

    func testPinnedMismatchRecheckAutoRejectsWithoutSheet() async {
        knownHosts.record(
            fingerprint: "OTHER", keyType: "ssh-ed25519", host: "mac.local", port: 2222)
        let shim = makeShim()
        defer { shim.close() }

        factory.last?.fireHostKey()
        await waitUntilOrFail { self.factory.last?.decisions.count == 1 }
        XCTAssertEqual(factory.last?.decisions.first?.1, false)
        XCTAssertNil(coordinator.pending)
    }

    // MARK: - Close mapping

    func testChangedKeyCloseMapsToRefusalCopyAndKind() async {
        let shim = makeShim()
        let closed = CallbackCapture<String>()
        shim.onClose = { closed.set($0 ?? "") }

        factory.last?.fireClose(
            kind: .hostKeyChanged,
            message: "host key changed: presented SHA256:NEW, recorded SHA256:OLD")
        await waitUntilOrFail { closed.value != nil }
        let message = closed.value ?? ""
        XCTAssertTrue(message.contains("key has changed"), message)
        XCTAssertTrue(message.contains("NEW"), message)
        XCTAssertTrue(message.contains("forget the pinned key"), message)
        XCTAssertEqual(shim.failureKind, .hostKeyChanged)
    }

    func testLocalCloseSuppressesOnClose() async {
        let shim = makeShim()
        let closed = CallbackCapture<String>()
        shim.onClose = { closed.set($0 ?? "") }

        shim.close()
        try? await Task.sleep(nanoseconds: 150_000_000)
        factory.last?.fireClose(kind: .other, message: "boom")
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(closed.value, "local close surfaced as a remote failure")
        XCTAssertEqual(factory.last?.closeCount, 1)
    }

    /// Regression (#98): the standalone factory-derivation case. The
    /// init-time key failure close can run on the channel queue before
    /// the caller assigns `onClose`; it must stay pending and deliver
    /// once the handler is installed, exactly once.
    func testInitFailureCloseIsDeliveredToLateHandler() {
        let queue = DispatchQueue(label: "test.SSHRemoteFrameChannel.initFailure")
        let shim = SSHRemoteFrameChannel(
            host: host,
            identityPEM: nil,
            knownHosts: knownHosts,
            promptCoordinator: coordinator,
            carrierFactory: { _ in nil },
            queue: queue)
        // Drain the init block while no handler is installed.
        queue.sync {}
        var delivered: [String?] = []
        shim.onClose = { delivered.append($0) }
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first.flatMap { $0 },
                       SSHRemoteFrameChannel.missingKeyMessage(host: host))
        // No duplicate close from a later frame or local close.
        shim.sendFrame(Data("hello".utf8))
        queue.sync {}
        shim.close()
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
    }

    /// Regression (#98): a carrier failure arriving before the caller
    /// installs `onClose` (same construction gap) still surfaces.
    func testCarrierCloseBeforeHandlerInstalledStillDelivered() {
        let queue = DispatchQueue(label: "test.SSHRemoteFrameChannel.lateCarrierClose")
        let shim = makeShim(queue: queue)
        factory.last?.fireClose(kind: .unreachable, message: "link dropped")
        queue.sync {}
        XCTAssertEqual(shim.failureKind, .unreachable)
        var delivered: [String?] = []
        shim.onClose = { delivered.append($0) }
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
        let message = delivered.first.flatMap { $0 } ?? ""
        XCTAssertTrue(message.contains("link dropped"), message)
        shim.close()
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
    }

    /// Regression (#98): the contextless SSH failure channel can also
    /// close before `onClose` is installed; delivery must wait for the
    /// handler and still happen exactly once.
    func testFailedChannelEarlyCloseIsDeliveredToLateHandler() {
        let queue = DispatchQueue(label: "test.FailedRemoteFrameChannel.lateClose")
        let channel = FailedRemoteFrameChannel(message: "SSH context missing", queue: queue)
        channel.sendFrame(Data("hello".utf8))
        queue.sync {}
        var delivered: [String?] = []
        channel.onClose = { delivered.append($0) }
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first ?? nil, "SSH context missing")
        channel.sendFrame(Data("again".utf8))
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
    }

    /// Regression (#98): same lost-close class in the plaintext TCP
    /// channel — an early connect failure reported before the consumer
    /// installs `onClose` must be replayed once to the late handler.
    func testEarlyConnectFailureCloseIsDeliveredToLateHandler() {
        let queue = DispatchQueue(label: "test.TCPRemoteFrameChannel.earlyClose")
        let channel = TCPRemoteFrameChannel(host: "127.0.0.1", port: 70_000, queue: queue)
        queue.sync {}
        var delivered: [String?] = []
        channel.onClose = { delivered.append($0) }
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
        XCTAssertTrue((delivered.first ?? nil)?.contains("out of range") == true,
                      delivered.first.flatMap { $0 } ?? "")
        channel.close()
        queue.sync {}
        XCTAssertEqual(delivered.count, 1)
    }

    // MARK: - Derivation / no downgrade

    func testFactoryDerivationNeverFallsBackToTCP() async {
        let context = RemoteFrameChannelContext(
            knownHosts: knownHosts,
            promptCoordinator: coordinator,
            pemProvider: { _ in nil })

        // Keyed host, PEM unloadable: still an SSH channel, failing
        // visibly as SSH — never a TCPRemoteFrameChannel.
        let keyedChannel = RemoteFrameChannelFactory.makeChannel(host: host, context: context)
        guard keyedChannel is SSHRemoteFrameChannel else {
            return XCTFail("keyed host did not derive SSH channel: \(type(of: keyedChannel))")
        }
        let closed = CallbackCapture<String>()
        keyedChannel.onClose = { closed.set($0 ?? "") }
        keyedChannel.sendFrame(Data("hello".utf8))
        await waitUntilOrFail { closed.value != nil }
        XCTAssertTrue(closed.value?.contains("could not be opened") == true, closed.value ?? "")
        XCTAssertTrue(closed.value?.contains("No plaintext") == true, closed.value ?? "")
        keyedChannel.close()

        // Keyed host, no context at all: Failed channel, still not TCP.
        let contextless = RemoteFrameChannelFactory.makeChannel(host: host, context: nil)
        XCTAssertFalse(contextless is TCPRemoteFrameChannel)
        let failedClosed = CallbackCapture<String>()
        contextless.onClose = { failedClosed.set($0 ?? "") }
        contextless.sendFrame(Data("hello".utf8))
        await waitUntilOrFail { failedClosed.value != nil }
        XCTAssertTrue(failedClosed.value?.contains("SSH is configured") == true, failedClosed.value ?? "")

        // Keyless host: the explicit plaintext-TCP configuration.
        let keyless = RemoteHost(name: "Legacy", host: "mac.local", username: "will")
        let tcpChannel = RemoteFrameChannelFactory.makeChannel(host: keyless, context: context)
        XCTAssertTrue(tcpChannel is TCPRemoteFrameChannel)
        tcpChannel.close()

        XCTAssertTrue(RemoteFrameChannelFactory.usesSSH(host))
        XCTAssertFalse(RemoteFrameChannelFactory.usesSSH(keyless))
    }

    // MARK: - Coordinator queueing

    func testCoordinatorQueuesAndCoalescesSameHost() {
        var answers: [String: Bool] = [:]
        coordinator.present(host: "a.local", port: 22, fingerprint: "F1", keyType: "ssh-ed25519",
                            channelID: UUID()) { answers["a1"] = $0 }
        coordinator.present(host: "b.local", port: 22, fingerprint: "F2", keyType: "ssh-ed25519",
                            channelID: UUID()) { answers["b1"] = $0 }
        XCTAssertEqual(coordinator.pending?.host, "a.local")

        coordinator.trustCurrent()
        XCTAssertEqual(answers["a1"], true)
        XCTAssertNil(answers["b1"])
        XCTAssertEqual(coordinator.pending?.host, "b.local")

        coordinator.cancelCurrent()
        XCTAssertEqual(answers["b1"], false)
        XCTAssertNil(coordinator.pending)

        // Two channels racing the same host+key: one sheet, one
        // decision answers both.
        let channelA = UUID()
        let channelB = UUID()
        coordinator.present(host: "c.local", port: 2222, fingerprint: "F9", keyType: "ssh-ed25519",
                            channelID: channelA) { answers["c1"] = $0 }
        coordinator.present(host: "c.local", port: 2222, fingerprint: "F9", keyType: "ssh-ed25519",
                            channelID: channelB) { answers["c2"] = $0 }
        coordinator.trustCurrent()
        XCTAssertEqual(answers["c1"], true)
        XCTAssertEqual(answers["c2"], true)
        XCTAssertNil(coordinator.pending)

        // Channel teardown rejects its still-queued prompt.
        let channelC = UUID()
        coordinator.present(host: "d.local", port: 22, fingerprint: "F3", keyType: "ssh-ed25519",
                            channelID: channelC) { answers["d1"] = $0 }
        coordinator.cancelPrompts(for: channelC)
        XCTAssertEqual(answers["d1"], false)
        XCTAssertNil(coordinator.pending)
    }

    // MARK: - Live ABI + tester mapping (honest equivalents)

    func testLiveCarrierRejectsGarbagePEMWithoutNetwork() async {
        // No carrierFactory: the real core open parses the PEM and
        // refuses — the shim's only network-free live path. A valid
        // PEM against a fake server is covered core-side.
        let shim = SSHRemoteFrameChannel(
            host: host,
            identityPEM: "not a pem",
            knownHosts: knownHosts,
            promptCoordinator: coordinator)
        let closed = CallbackCapture<String>()
        shim.onClose = { closed.set($0 ?? "") }
        shim.sendFrame(Data("hello".utf8))
        await waitUntilOrFail { closed.value != nil }
        XCTAssertTrue(closed.value?.contains("could not be opened") == true, closed.value ?? "")
        XCTAssertEqual(shim.failureKind, .other)
        shim.close()
    }

    func testTesterReportsHostKeyChangedDistinctly() async {
        let shim = SSHRemoteFrameChannel(
            host: host,
            identityPEM: "test-pem",
            knownHosts: knownHosts,
            promptCoordinator: coordinator,
            carrierFactory: factory.make)
        let tester = LiveRemoteConnectionTester(channelFactory: { _ in shim })
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            factory.last?.fireClose(
                kind: .hostKeyChanged,
                message: "host key changed: presented SHA256:NEW, recorded SHA256:OLD")
        }
        let result = await tester.test(host: host, key: nil)
        guard case .hostKeyChanged(let detail) = result else {
            return XCTFail("expected hostKeyChanged, got \(result)")
        }
        XCTAssertEqual(result.headline, "Host key changed — SSH refused the connection")
        XCTAssertFalse(result.isValid)
        XCTAssertTrue(detail.contains(host.host), detail)
        XCTAssertTrue(detail.contains("NEW"), detail)
    }
}
