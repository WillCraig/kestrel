import XCTest
import Foundation
import KestrelSSH
@testable import KestrelGit

// MARK: - Test doubles

struct SSHKeyRequestRecord: Equatable {
    var user: String
    var host: String
}

struct SSHHostKeyCheckRecord: Equatable {
    var host: String
    var port: UInt16
    var fingerprint: String
}

final class SSHTestAuthProvider: SshAuthProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    private var accepted: Set<String>
    private var rejectAll: Bool
    private var keyRequestLog: [SSHKeyRequestRecord] = []
    private var hostKeyCheckLog: [SSHHostKeyCheckRecord] = []

    init(
        keyData: Data? = nil,
        acceptedFingerprints: Set<String> = [],
        rejectAll: Bool = false
    ) {
        self.key = keyData
        self.accepted = acceptedFingerprints
        self.rejectAll = rejectAll
    }

    static func withValidKey(
        acceptedFingerprints: Set<String> = [],
        rejectAll: Bool = false
    ) -> SSHTestAuthProvider {
        let pem = try! KestrelSSH.Identity.generateEd25519().opensshPEM()
        return SSHTestAuthProvider(
            keyData: Data(pem.utf8),
            acceptedFingerprints: acceptedFingerprints,
            rejectAll: rejectAll)
    }

    var keyRequests: [SSHKeyRequestRecord] {
        lock.lock(); defer { lock.unlock() }
        return keyRequestLog
    }

    var hostKeyChecks: [SSHHostKeyCheckRecord] {
        lock.lock(); defer { lock.unlock() }
        return hostKeyCheckLog
    }

    func privateKey(user: String, host: String) -> Data? {
        lock.lock()
        keyRequestLog.append(SSHKeyRequestRecord(user: user, host: host))
        let value = key
        lock.unlock()
        return value
    }

    func checkHostKey(host: String, port: UInt16, fingerprintSha256B64: String) -> Bool {
        lock.lock()
        hostKeyCheckLog.append(SSHHostKeyCheckRecord(
            host: host, port: port, fingerprint: fingerprintSha256B64))
        let acceptedValue = rejectAll ? false : accepted.contains(fingerprintSha256B64)
        lock.unlock()
        return acceptedValue
    }
}

final class ScriptedSSHChannel: SSHGitChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SSHGitChannelEvent]
    private var sentBytes: [UInt8] = []
    private var sentChunkLog: [[UInt8]] = []
    private var eofCountValue = 0
    private var closeCountValue = 0
    private var closeTimeoutLog: [Duration] = []
    private var nextEventTimeoutLog: [Duration] = []

    var exitCodeValue: UInt32?
    var stderrTailText: String = ""
    var nextEventError: Error?
    var sendError: Error?
    var eofError: Error?
    var onSend: ((ScriptedSSHChannel, [UInt8]) throws -> Void)?
    var onEOF: ((ScriptedSSHChannel) throws -> Void)?
    var onNextEvent: ((ScriptedSSHChannel, Duration) throws -> Void)?

    init(events: [SSHGitChannelEvent] = []) {
        self.events = events
    }

    var exitCode: UInt32? {
        lock.lock(); defer { lock.unlock() }
        return exitCodeValue
    }

    var currentSent: [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return sentBytes
    }

    var sentChunks: [[UInt8]] {
        lock.lock(); defer { lock.unlock() }
        return sentChunkLog
    }

    var eofCount: Int {
        lock.lock(); defer { lock.unlock() }
        return eofCountValue
    }

    var closeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return closeCountValue
    }

    var closeTimeouts: [Duration] {
        lock.lock(); defer { lock.unlock() }
        return closeTimeoutLog
    }

    var nextEventTimeouts: [Duration] {
        lock.lock(); defer { lock.unlock() }
        return nextEventTimeoutLog
    }

    func enqueue(_ event: SSHGitChannelEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func enqueue(_ newEvents: [SSHGitChannelEvent]) {
        guard !newEvents.isEmpty else { return }
        lock.lock()
        events.append(contentsOf: newEvents)
        lock.unlock()
    }

    func clearTranscript() {
        lock.lock()
        sentBytes.removeAll()
        sentChunkLog.removeAll()
        eofCountValue = 0
        lock.unlock()
    }

    func nextEvent(timeout: Duration) throws -> SSHGitChannelEvent? {
        lock.lock()
        nextEventTimeoutLog.append(timeout)
        let hook = onNextEvent
        let error = nextEventError
        lock.unlock()
        if let hook {
            try hook(self, timeout)
        }
        if let error { throw error }
        lock.lock()
        if events.isEmpty {
            lock.unlock()
            return nil
        }
        let event = events.removeFirst()
        lock.unlock()
        return event
    }

    func send(_ data: [UInt8], timeout: Duration) throws {
        if let error = sendError { throw error }
        if let hook = onSend {
            try hook(self, data)
        }
        lock.lock()
        sentBytes.append(contentsOf: data)
        sentChunkLog.append(data)
        lock.unlock()
    }

    func sendEOF(timeout: Duration) throws {
        lock.lock()
        eofCountValue += 1
        let hook = onEOF
        let error = eofError
        lock.unlock()
        if let error { throw error }
        if let hook {
            try hook(self)
        }
    }

    func close(timeout: Duration) {
        lock.lock()
        closeCountValue += 1
        closeTimeoutLog.append(timeout)
        lock.unlock()
    }
}

final class ScriptedSSHSession: SSHGitSession, @unchecked Sendable {
    let channel: ScriptedSSHChannel
    var openError: Error?
    private let lock = NSLock()
    private var commandLog: [String] = []
    private var openTimeoutLog: [Duration] = []
    private var disconnectCountValue = 0
    private var disconnectTimeoutLog: [Duration] = []

    init(channel: ScriptedSSHChannel = ScriptedSSHChannel()) {
        self.channel = channel
    }

    var commands: [String] {
        lock.lock(); defer { lock.unlock() }
        return commandLog
    }

    var openTimeouts: [Duration] {
        lock.lock(); defer { lock.unlock() }
        return openTimeoutLog
    }

    var disconnectCount: Int {
        lock.lock(); defer { lock.unlock() }
        return disconnectCountValue
    }

    var disconnectTimeouts: [Duration] {
        lock.lock(); defer { lock.unlock() }
        return disconnectTimeoutLog
    }

    func openExecChannel(_ command: String, timeout: Duration) throws -> SSHGitChannel {
        lock.lock()
        commandLog.append(command)
        openTimeoutLog.append(timeout)
        lock.unlock()
        if let openError { throw openError }
        return channel
    }

    func disconnect(timeout: Duration) {
        lock.lock()
        disconnectCountValue += 1
        disconnectTimeoutLog.append(timeout)
        lock.unlock()
    }
}

final class SSHFactoryRecorder: @unchecked Sendable {
    var calls = 0
    var configs: [ConnectionConfig] = []
    var targets: [SshTarget] = []
    var timeouts: [Duration] = []

    func record(config: ConnectionConfig, target: SshTarget, timeout: Duration) {
        calls += 1
        configs.append(config)
        targets.append(target)
        timeouts.append(timeout)
    }
}

final class SSHTestTransport {
    let session: ScriptedSSHSession
    let channel: ScriptedSSHChannel
    let recorder: SSHFactoryRecorder
    let transport: SSHRemoteTransport

    init(timeout: TimeInterval = 5) {
        let channel = ScriptedSSHChannel()
        let session = ScriptedSSHSession(channel: channel)
        let recorder = SSHFactoryRecorder()
        self.channel = channel
        self.session = session
        self.recorder = recorder
        self.transport = SSHRemoteTransport(timeout: timeout) { config, target, duration in
            recorder.record(config: config, target: target, timeout: duration)
            return session
        }
    }
}

// MARK: - Protocol/request scripting helpers

func enqueueChunkedData(
    _ channel: ScriptedSSHChannel, _ bytes: [UInt8], chunkSize: Int
) {
    guard !bytes.isEmpty else { return }
    if chunkSize <= 0 {
        channel.enqueue(.data(bytes))
        return
    }
    var offset = 0
    while offset < bytes.count {
        let end = min(offset + chunkSize, bytes.count)
        channel.enqueue(.data(Array(bytes[offset..<end])))
        offset = end
    }
}

func sshUploadAdvertisement(
    headOid: String?,
    refs: [(name: String, oid: String)],
    capabilities: String = "multi_ack thin-pack side-band-64k ofs-delta symref=HEAD:refs/heads/main"
) throws -> [UInt8] {
    var lines: [String] = []
    if let headOid {
        lines.append("\(headOid) HEAD\0\(capabilities)\n")
    } else {
        lines.append("\(GitHash.zeroOid()) capabilities^{}\0\(capabilities)\n")
    }
    for ref in refs {
        lines.append("\(ref.oid) \(ref.name)\n")
    }
    var out: [UInt8] = []
    for line in lines {
        out.append(contentsOf: try encodePktLine(line))
    }
    out.append(contentsOf: flushPktLine)
    return out
}

func sshReceiveAdvertisement(
    refs: [(name: String, oid: String)],
    capabilities: String = "report-status delete-refs side-band-64k ofs-delta"
) throws -> [UInt8] {
    var lines: [String] = []
    if refs.isEmpty {
        lines.append("\(GitHash.zeroOid()) capabilities^{}\0\(capabilities)\n")
    } else {
        for (index, ref) in refs.enumerated() {
            let suffix = index == 0 ? "\0\(capabilities)" : ""
            lines.append("\(ref.oid) \(ref.name)\(suffix)\n")
        }
    }
    var out: [UInt8] = []
    for line in lines {
        out.append(contentsOf: try encodePktLine(line))
    }
    out.append(contentsOf: flushPktLine)
    return out
}

func sshUploadResponseBytes(
    pack: [UInt8],
    progress: [String] = [],
    sideband: Bool = true,
    sidebandChunkSize: Int = 4096
) throws -> [UInt8] {
    var out = try encodePktLine("NAK\n")
    if !sideband {
        out.append(contentsOf: pack)
        return out
    }
    for line in progress {
        out.append(contentsOf: try encodePktLine([2] + Array((line + "\n").utf8)))
    }
    var offset = 0
    while offset < pack.count {
        let end = min(offset + sidebandChunkSize, pack.count)
        out.append(contentsOf: try encodePktLine([1] + Array(pack[offset..<end])))
        offset = end
    }
    out.append(contentsOf: flushPktLine)
    return out
}

func sshReceiveResponseBytes(
    reportLines: [String],
    sideband: Bool,
    progress: [String] = [],
    sidebandChunkSize: Int = 512
) throws -> [UInt8] {
    let inner = try pktLineReport(reportLines)
    guard sideband else { return inner }
    var out: [UInt8] = []
    for line in progress {
        out.append(contentsOf: try encodePktLine([2] + Array((line + "\n").utf8)))
    }
    var offset = 0
    while offset < inner.count {
        let end = min(offset + sidebandChunkSize, inner.count)
        out.append(contentsOf: try encodePktLine([1] + Array(inner[offset..<end])))
        offset = end
    }
    out.append(contentsOf: flushPktLine)
    return out
}

func configureScriptedUpload(
    channel: ScriptedSSHChannel,
    advertisement: [UInt8],
    chunkSize: Int = 7,
    stderr: String = "",
    exitStatus: UInt32? = 0,
    onEOFResponse: @escaping (ScriptedSSHChannel) throws -> [UInt8]
) {
    enqueueChunkedData(channel, advertisement, chunkSize: chunkSize)
    channel.onEOF = { ch in
        if !stderr.isEmpty {
            ch.enqueue(.extendedData(type: 1, data: Array(stderr.utf8)))
        }
        let response = try onEOFResponse(ch)
        enqueueChunkedData(ch, response, chunkSize: chunkSize)
        if let exitStatus {
            ch.enqueue(.exitStatus(exitStatus))
        }
        ch.enqueue(.eof)
        ch.enqueue(.closed)
    }
}

func configureFixedScriptedUpload(
    channel: ScriptedSSHChannel,
    advertisement: [UInt8],
    response: [UInt8],
    chunkSize: Int = 7,
    stderr: String = "",
    exitStatus: UInt32? = 0
) {
    configureScriptedUpload(
        channel: channel,
        advertisement: advertisement,
        chunkSize: chunkSize,
        stderr: stderr,
        exitStatus: exitStatus
    ) { _ in response }
}

func configureScriptedReceive(
    channel: ScriptedSSHChannel,
    advertisement: [UInt8],
    chunkSize: Int = 7,
    stderr: String = "",
    exitStatus: UInt32? = 0,
    onEOFResponse: @escaping (ScriptedSSHChannel) throws -> [UInt8]
) {
    enqueueChunkedData(channel, advertisement, chunkSize: chunkSize)
    channel.onEOF = { ch in
        if !stderr.isEmpty {
            ch.enqueue(.extendedData(type: 1, data: Array(stderr.utf8)))
        }
        let response = try onEOFResponse(ch)
        enqueueChunkedData(ch, response, chunkSize: chunkSize)
        if let exitStatus {
            ch.enqueue(.exitStatus(exitStatus))
        }
        ch.enqueue(.eof)
        ch.enqueue(.closed)
    }
}

func configureFixedScriptedReceive(
    channel: ScriptedSSHChannel,
    advertisement: [UInt8],
    response: [UInt8],
    chunkSize: Int = 7,
    stderr: String = "",
    exitStatus: UInt32? = 0
) {
    configureScriptedReceive(
        channel: channel,
        advertisement: advertisement,
        chunkSize: chunkSize,
        stderr: stderr,
        exitStatus: exitStatus
    ) { _ in response }
}

func decodePktLineSequence(_ bytes: [UInt8]) throws -> [String] {
    var parser = PktLineParser(bytes)
    var out: [String] = []
    while parser.remainingCount > 0 {
        guard let line = try parser.next() else {
            out.append("<truncated:\(parser.remainingCount)>")
            break
        }
        switch line {
        case .data(let payload):
            out.append(String(decoding: payload, as: UTF8.self))
        case .flush:
            out.append("<flush>")
        case .delim:
            out.append("<delim>")
        case .responseEnd:
            out.append("<response-end>")
        }
    }
    return out
}

func decodePushRequestFrame(_ bytes: [UInt8]) throws -> (lines: [String], pack: [UInt8]) {
    var parser = PktLineParser(bytes)
    var lines: [String] = []
    while true {
        guard let line = try parser.next() else {
            throw GitError.object("truncated push request pkt-line")
        }
        switch line {
        case .flush:
            return (lines, parser.remainingBytes)
        case .data(let payload):
            lines.append(String(decoding: payload, as: UTF8.self))
        case .delim, .responseEnd:
            throw GitError.object("unexpected pkt-line in push request")
        }
    }
}

func makeFetchPack(remoteDir: String, wants: [String]) throws -> [UInt8] {
    let remoteRepo = try Repository.open(remoteDir)
    let objects = try collectLocalFetchObjects(
        remote: remoteRepo, wants: wants, haves: [], cancel: CancelToken())
    return try buildPack(repo: remoteRepo, objects: objects)
}

func makeLocalCommitRepo(
    label: String,
    file: String = "a.txt",
    contents: String = "one\n",
    message: String = "first"
) -> (repo: TestRepo, head: String) {
    let repo = TestRepo(label: label)
    repo.write(file, contents)
    repo.commitAll(message)
    return (repo, repo.gitOut(["rev-parse", "HEAD"]))
}

func makeRemoteTwoCommitRepo(label: String) -> (repo: TestRepo, first: String, second: String) {
    let repo = TestRepo(label: label)
    repo.write("a.txt", "one\n")
    repo.commitAll("first")
    let first = repo.gitOut(["rev-parse", "HEAD"])
    repo.write("b.txt", "two\n")
    repo.commitAll("second")
    let second = repo.gitOut(["rev-parse", "HEAD"])
    return (repo, first, second)
}

func pseudoRandomBytes(count: Int, seed: UInt64 = 0x1234_5678_9abc_def0) -> [UInt8] {
    var state = seed
    var out: [UInt8] = []
    out.reserveCapacity(count)
    for _ in 0..<count {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        out.append(UInt8((state >> 33) & 0xff))
    }
    return out
}

// MARK: - Real-git-backed fake channel helpers (no sshd/network)

func rawUploadAdvertisement(_ bareDir: String) throws -> [UInt8] {
    let result = try runGitBinary(
        dir: bareDir,
        args: ["upload-pack", "--stateless-rpc", "--advertise-refs", "."])
    guard result.status == 0 else {
        throw GitError.object(
            "upload-pack advertise failed: \(String(decoding: result.stderr, as: UTF8.self))")
    }
    return Array(result.stdout)
}

func rawReceiveAdvertisement(_ bareDir: String) throws -> [UInt8] {
    let result = try runGitBinary(
        dir: bareDir,
        args: ["receive-pack", "--stateless-rpc", "--advertise-refs", "."])
    guard result.status == 0 else {
        throw GitError.object(
            "receive-pack advertise failed: \(String(decoding: result.stderr, as: UTF8.self))")
    }
    return Array(result.stdout)
}

func attachRealUploadPack(
    channel: ScriptedSSHChannel, bareDir: String, chunkSize: Int = 11
) {
    channel.onEOF = { ch in
        let result = try runGitBinary(
            dir: bareDir,
            args: ["upload-pack", "--stateless-rpc", "."],
            input: ch.currentSent)
        guard result.status == 0 else {
            throw GitError.object(
                "upload-pack failed: \(String(decoding: result.stderr, as: UTF8.self))")
        }
        enqueueChunkedData(ch, Array(result.stdout), chunkSize: chunkSize)
        ch.enqueue(.exitStatus(0))
        ch.enqueue(.eof)
        ch.enqueue(.closed)
    }
}

func attachRealReceivePack(
    channel: ScriptedSSHChannel, bareDir: String, chunkSize: Int = 11
) {
    channel.onEOF = { ch in
        let result = try runGitBinary(
            dir: bareDir,
            args: ["receive-pack", "--stateless-rpc", "."],
            input: ch.currentSent)
        guard result.status == 0 else {
            throw GitError.object(
                "receive-pack failed: \(String(decoding: result.stderr, as: UTF8.self))")
        }
        enqueueChunkedData(ch, Array(result.stdout), chunkSize: chunkSize)
        ch.enqueue(.exitStatus(0))
        ch.enqueue(.eof)
        ch.enqueue(.closed)
    }
}

func prepareRealFetch(channel: ScriptedSSHChannel, bareDir: String, chunkSize: Int = 11) throws {
    channel.clearTranscript()
    enqueueChunkedData(channel, try rawUploadAdvertisement(bareDir), chunkSize: chunkSize)
}

func prepareRealReceive(
    channel: ScriptedSSHChannel, bareDir: String, chunkSize: Int = 11
) throws {
    channel.clearTranscript()
    enqueueChunkedData(channel, try rawReceiveAdvertisement(bareDir), chunkSize: chunkSize)
}

// MARK: - Tests

final class SSHRemoteTransportTests: XCTestCase {
    // MARK: URL/target resolution + command quoting

    func testSSHURLResolutionValidationDefaultsAndQuoting() throws {
        let defaulted = try resolveSSHGitTarget("ssh://example.com/repo.git")
        XCTAssertEqual(defaulted, SshTarget(
            user: "git", host: "example.com", port: 22, path: "/repo.git"))
        let explicit = try resolveSSHGitTarget(
            "ssh://alice@example.com:2222/srv/repo.git")
        XCTAssertEqual(explicit, SshTarget(
            user: "alice", host: "example.com", port: 2222, path: "/srv/repo.git"))
        let scp = try resolveSSHGitTarget("git@example.com:WillCraig/kestrel.git")
        XCTAssertEqual(scp, SshTarget(
            user: "git", host: "example.com", port: 22, path: "WillCraig/kestrel.git"))
        let absoluteScp = try resolveSSHGitTarget("alice@example.com:/srv/repo.git")
        XCTAssertEqual(absoluteScp.path, "/srv/repo.git")

        XCTAssertEqual(
            sshGitCommand(program: "git-upload-pack", path: "/srv/weird repo.git"),
            "git-upload-pack '/srv/weird repo.git'")
        XCTAssertEqual(
            sshGitCommand(program: "git-receive-pack", path: "we're repo.git"),
            "git-receive-pack 'we'\\''re repo.git'")

        let invalid = [
            "git@example.com:",
            "ssh://example.com/",
            "ssh://example.com:notaport/repo.git",
            "ssh://example.com:0/repo.git",
            "ssh://@example.com/repo.git",
            "ssh:///repo.git",
            "git@host:-evil",
            "git@host:repo\nname",
            "git@host:repo\u{0}name",
            "ssh://host/repo\u{0}name",
            "ssh://bad host/repo.git",
            "ssh://-bad/repo.git",
            "https://example.com/repo.git",
            "/tmp/repo.git",
            "git@host",
        ]
        for url in invalid {
            XCTAssertThrowsError(try resolveSSHGitTarget(url), "expected reject for \(url)")
        }
    }

    func testNamedRemoteConfigURLRefspecsAndPushURLAndQuotedPath() throws {
        let local = makeLocalCommitRepo(label: "ssh-named-remote")
        local.repo.gitOk([
            "config", "remote.origin.url", "ssh://alice@example.com:2222/srv/repo.git",
        ])
        local.repo.gitOk([
            "config", "remote.origin.fetch",
            "+refs/heads/*:refs/remotes/upstream/*",
        ])
        local.repo.gitOk([
            "config", "remote.origin.pushurl", "git@push.example.com:we're repo.git",
        ])
        let env = SSHTestTransport()
        let ad = try sshUploadAdvertisement(
            headOid: local.head,
            refs: [("refs/heads/main", local.head)])
        enqueueChunkedData(env.channel, ad, chunkSize: 5)
        let repo = try Repository.open(local.repo.dir, remoteTransport: env.transport)
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())

        let fetched = try repo.fetch(remote: .named("origin"), options: options)
        XCTAssertFalse(fetched.receivedPack)
        XCTAssertEqual(fetched.refs, [
            FetchedRefUpdate(
                localRef: "refs/remotes/upstream/main", oldOid: nil, newOid: local.head),
        ])
        XCTAssertEqual(env.recorder.targets.first, SshTarget(
            user: "alice", host: "example.com", port: 2222,
            path: "/srv/repo.git"))
        XCTAssertEqual(env.session.commands, ["git-upload-pack '/srv/repo.git'"])

        // Push uses remote.<name>.pushurl and shell-quotes the path.
        let receiveAd = try sshReceiveAdvertisement(
            refs: [("refs/heads/main", local.head)],
            capabilities: "report-status delete-refs")
        env.channel.clearTranscript()
        enqueueChunkedData(env.channel, receiveAd, chunkSize: 5)
        let pushed = try repo.push(
            remote: .named("origin"), refspecs: ["main:main"], options: options)
        XCTAssertTrue(pushed.unpackOk)
        XCTAssertEqual(pushed.packBytes, 0)
        XCTAssertEqual(pushed.refs, [
            PushRefOutcome(refName: "refs/heads/main", accepted: true, message: nil),
        ])
        XCTAssertEqual(env.recorder.targets.last, SshTarget(
            user: "git", host: "push.example.com", port: 22,
            path: "we're repo.git"))
        XCTAssertEqual(
            env.session.commands.last, "git-receive-pack 'we'\\''re repo.git'")
    }

    // MARK: Auth / host-key adapter

    func testSSHAuthProviderMissingMalformedKeyFailsClosedWithoutConnecting() throws {
        let local = makeLocalCommitRepo(label: "ssh-auth-bad")
        let url = "ssh://git@example.com/repo.git"

        let missingEnv = SSHTestTransport()
        let missing = SSHTestAuthProvider(keyData: nil)
        let missingRepo = try Repository.open(
            local.repo.dir, remoteTransport: missingEnv.transport)
        XCTAssertThrowsError(try missingRepo.fetch(
            remote: .url(url),
            options: RemoteOptions(ssh: missing, cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "no SSH private key available")
        }
        XCTAssertEqual(missingEnv.recorder.calls, 0)
        XCTAssertEqual(missing.keyRequests, [
            SSHKeyRequestRecord(user: "git", host: "example.com"),
        ])

        let malformedEnv = SSHTestTransport()
        let malformed = SSHTestAuthProvider(
            keyData: Data("SECRETKEYMATERIAL-not-a-pem".utf8))
        let malformedRepo = try Repository.open(
            local.repo.dir, remoteTransport: malformedEnv.transport)
        XCTAssertThrowsError(try malformedRepo.fetch(
            remote: .url(url),
            options: RemoteOptions(ssh: malformed, cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("invalid SSH private key"), message)
            XCTAssertFalse(message.contains("SECRETKEYMATERIAL"), message)
        }
        XCTAssertEqual(malformedEnv.recorder.calls, 0)

        let noProviderEnv = SSHTestTransport()
        let noProviderRepo = try Repository.open(
            local.repo.dir, remoteTransport: noProviderEnv.transport)
        XCTAssertThrowsError(try noProviderRepo.fetch(
            remote: .url(url), options: RemoteOptions(cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "requires an SshAuthProvider")
        }
        XCTAssertEqual(noProviderEnv.recorder.calls, 0)
    }

    func testSSHAuthConfigHostKeyAdapterPinsSHA256FingerprintAndRejectsFailClosed() throws {
        let local = makeLocalCommitRepo(label: "ssh-auth-hostkey")
        let identity = KestrelSSH.Identity.generateEd25519()
        let pem = try identity.opensshPEM()
        let hostKey = try SSHHostKey(ed25519PublicKey: [UInt8](repeating: 9, count: 32))
        let fingerprint = hostKey.fingerprint
        XCTAssertFalse(fingerprint.hasPrefix("SHA256:"))
        XCTAssertFalse(fingerprint.hasSuffix("="))

        // Provider rejects the host key: verify adapter returns false and the
        // connect fails closed with no channel opened.
        let rejectingProvider = SSHTestAuthProvider(
            keyData: Data(pem.utf8), acceptedFingerprints: [])
        let rejectingEnv = SSHTestTransport()
        let rejectingSession = rejectingEnv.session
        let rejectingRecorder = SSHFactoryRecorder()
        let rejectingTransport = SSHRemoteTransport(timeout: 5) { config, target, duration in
            rejectingRecorder.record(config: config, target: target, timeout: duration)
            let accepted = try config.verifier.verify(
                host: target.host, port: target.port, key: hostKey)
            if !accepted {
                throw SSHError.hostKeyRejected(fingerprint: hostKey.fingerprint)
            }
            return rejectingSession
        }
        let rejectingRepo = try Repository.open(
            local.repo.dir, remoteTransport: rejectingTransport)
        XCTAssertThrowsError(try rejectingRepo.fetch(
            remote: .url("ssh://alice@example.com:2222/srv/repo.git"),
            options: RemoteOptions(ssh: rejectingProvider, cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("host key rejected"), message)
            XCTAssertTrue(message.contains("SHA256:\(fingerprint)"), message)
            XCTAssertFalse(message.contains("BEGIN OPENSSH PRIVATE KEY"), message)
        }
        XCTAssertEqual(rejectingRecorder.calls, 1)
        XCTAssertEqual(rejectingProvider.hostKeyChecks, [
            SSHHostKeyCheckRecord(host: "example.com", port: 2222, fingerprint: fingerprint),
        ])
        let rejectedConfig = try XCTUnwrap(rejectingRecorder.configs.first)
        XCTAssertEqual(rejectedConfig.host, "example.com")
        XCTAssertEqual(rejectedConfig.port, 2222)
        XCTAssertEqual(rejectedConfig.username, "alice")
        XCTAssertEqual(rejectedConfig.identity.publicKeyBase64, identity.publicKeyBase64)
        XCTAssertGreaterThan(rejectedConfig.connectTimeout, .zero)
        XCTAssertGreaterThan(rejectingRecorder.timeouts.first ?? .zero, .zero)
        let rejectingVerifier = try XCTUnwrap(
            rejectedConfig.verifier as? SSHAuthHostKeyVerifier)
        XCTAssertTrue(rejectingVerifier.didReject)
        XCTAssertEqual(rejectingVerifier.checks, 1)
        XCTAssertEqual(rejectingVerifier.lastCheckedFingerprint, fingerprint)
        XCTAssertTrue(rejectingEnv.session.commands.isEmpty)

        // Provider accepts the exact fingerprint: handshake proceeds.
        let acceptingProvider = SSHTestAuthProvider(
            keyData: Data(pem.utf8), acceptedFingerprints: [fingerprint])
        let acceptingEnv = SSHTestTransport()
        let acceptingRecorder = SSHFactoryRecorder()
        let acceptingSession = acceptingEnv.session
        let acceptingTransport = SSHRemoteTransport(timeout: 5) { config, target, duration in
            acceptingRecorder.record(config: config, target: target, timeout: duration)
            let accepted = try config.verifier.verify(
                host: target.host, port: target.port, key: hostKey)
            if !accepted {
                throw SSHError.hostKeyRejected(fingerprint: hostKey.fingerprint)
            }
            return acceptingSession
        }
        let ad = try sshUploadAdvertisement(
            headOid: local.head, refs: [("refs/heads/main", local.head)])
        enqueueChunkedData(acceptingEnv.channel, ad, chunkSize: 5)
        let acceptingRepo = try Repository.open(
            local.repo.dir, remoteTransport: acceptingTransport)
        _ = try acceptingRepo.fetch(
            remote: .url("ssh://alice@example.com:2222/srv/repo.git"),
            options: RemoteOptions(ssh: acceptingProvider, cancel: CancelToken()))
        XCTAssertEqual(acceptingProvider.hostKeyChecks.first?.fingerprint, fingerprint)
        let acceptingVerifier = try XCTUnwrap(
            acceptingRecorder.configs.first?.verifier as? SSHAuthHostKeyVerifier)
        XCTAssertFalse(acceptingVerifier.didReject)
    }

    // MARK: Fetch

    func testSSHFetchAdvertisementSidebandChunkedPackProgressAndRefUpdate() throws {
        let remote = makeRemoteTwoCommitRepo(label: "ssh-fetch-remote")
        let head = remote.second
        let pack = try makeFetchPack(remoteDir: remote.repo.dir, wants: [head])
        let ad = try sshUploadAdvertisement(
            headOid: head, refs: [("refs/heads/main", head)])
        let response = try sshUploadResponseBytes(
            pack: pack,
            progress: ["Enumerating objects: 5, done.", "Counting objects: 100% (5/5)"],
            sideband: true,
            sidebandChunkSize: 700)
        let env = SSHTestTransport()
        configureFixedScriptedUpload(
            channel: env.channel,
            advertisement: ad,
            response: response,
            chunkSize: 7)
        let sink = HTTPTestProgressSink()
        let local = TestRepo(label: "ssh-fetch-local")
        let repo = try Repository.open(local.dir, remoteTransport: env.transport)
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(),
            progress: sink,
            cancel: CancelToken())

        let outcome = try repo.fetch(
            remote: .url("git@example.com:repo.git"), options: options)
        XCTAssertTrue(outcome.receivedPack)
        XCTAssertEqual(outcome.refs, [
            FetchedRefUpdate(
                localRef: "refs/remotes/origin/main", oldOid: nil, newOid: head),
        ])
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), head)
        XCTAssertTrue(repo.objectStore.hasObject(remote.first))
        XCTAssertTrue(repo.objectStore.hasObject(remote.second))
        XCTAssertEqual(env.session.commands, ["git-upload-pack 'repo.git'"])
        XCTAssertEqual(env.channel.eofCount, 1)
        XCTAssertEqual(env.channel.closeCount, 1)
        XCTAssertEqual(env.session.disconnectCount, 1)
        XCTAssertEqual(env.channel.nextEventTimeouts.count > 0, true)
        XCTAssertTrue(env.channel.sentChunks.allSatisfy { $0.count <= 32 * 1024 })

        let requestLines = try decodePktLineSequence(env.channel.currentSent)
        XCTAssertTrue(
            requestLines.contains { $0.hasPrefix("want \(head) ") && $0.contains("side-band-64k") },
            "\(requestLines)")
        XCTAssertTrue(requestLines.contains("<flush>"), "\(requestLines)")
        XCTAssertTrue(requestLines.contains("done\n"), "\(requestLines)")

        let phases = sink.phases
        for expected in [
            "fetch", "ssh connect", "handshake", "receiving pack",
            "Enumerating objects: 5, done.", "done",
        ] {
            XCTAssertTrue(phases.contains(expected), "missing \(expected) in \(phases)")
        }

        // Up-to-date fetch: advertisement only, no pack request or EOF.
        let secondAd = try sshUploadAdvertisement(
            headOid: head, refs: [("refs/heads/main", head)])
        env.channel.clearTranscript()
        enqueueChunkedData(env.channel, secondAd, chunkSize: 5)
        env.channel.onEOF = nil
        let again = try repo.fetch(
            remote: .url("git@example.com:repo.git"), options: options)
        XCTAssertFalse(again.receivedPack)
        XCTAssertTrue(again.refs.isEmpty)
        XCTAssertTrue(env.channel.currentSent.isEmpty)
        XCTAssertEqual(env.channel.eofCount, 0)
    }

    func testSSHFetchRawPackFallbackWithoutSideband() throws {
        let remote = makeRemoteTwoCommitRepo(label: "ssh-fetch-raw-remote")
        let head = remote.second
        let pack = try makeFetchPack(remoteDir: remote.repo.dir, wants: [head])
        let ad = try sshUploadAdvertisement(
            headOid: head,
            refs: [("refs/heads/main", head)],
            capabilities: "multi_ack thin-pack ofs-delta")
        let response = try sshUploadResponseBytes(pack: pack, sideband: false)
        let env = SSHTestTransport()
        configureFixedScriptedUpload(
            channel: env.channel,
            advertisement: ad,
            response: response,
            chunkSize: 13)
        let local = TestRepo(label: "ssh-fetch-raw-local")
        let repo = try Repository.open(local.dir, remoteTransport: env.transport)
        let outcome = try repo.fetch(
            remote: .url("git@example.com:raw.git"),
            options: RemoteOptions(ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        XCTAssertTrue(outcome.receivedPack)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), head)
        let requestLines = try decodePktLineSequence(env.channel.currentSent)
        XCTAssertTrue(requestLines.contains { $0.hasPrefix("want \(head)") })
        XCTAssertFalse(requestLines.contains { $0.contains("side-band") })
    }

    func testSSHFetchLargeChunkedSidebandPackIngest() throws {
        let remote = TestRepo(label: "ssh-fetch-large-remote")
        let contents = pseudoRandomBytes(count: 140_000)
        remote.writeBytes("big.bin", contents)
        remote.commitAll("large")
        let head = remote.gitOut(["rev-parse", "HEAD"])
        let blob = remote.gitOut(["rev-parse", "HEAD:big.bin"])
        let pack = try makeFetchPack(remoteDir: remote.dir, wants: [head])
        XCTAssertGreaterThan(pack.count, 100_000)
        let ad = try sshUploadAdvertisement(
            headOid: head, refs: [("refs/heads/main", head)])
        let response = try sshUploadResponseBytes(
            pack: pack,
            progress: ["Receiving objects: 100% (3/3)"],
            sideband: true,
            sidebandChunkSize: 16 * 1024)
        let env = SSHTestTransport(timeout: 10)
        configureFixedScriptedUpload(
            channel: env.channel,
            advertisement: ad,
            response: response,
            chunkSize: 97)
        let local = TestRepo(label: "ssh-fetch-large-local")
        let repo = try Repository.open(local.dir, remoteTransport: env.transport)
        let sink = HTTPTestProgressSink()
        let outcome = try repo.fetch(
            remote: .url("ssh://git@example.com/srv/large.git"),
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(),
                progress: sink,
                cancel: CancelToken()))
        XCTAssertTrue(outcome.receivedPack)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), head)
        let object = try repo.objectStore.readObject(blob)
        XCTAssertEqual(object.type, "blob")
        XCTAssertEqual([UInt8](object.data), contents)
        XCTAssertTrue(sink.phases.contains("Receiving objects: 100% (3/3)"))
        XCTAssertTrue(env.channel.sentChunks.allSatisfy { $0.count <= 32 * 1024 })
    }

    func testSSHFetchNonFastForwardFailsUnlessForcedRefspec() throws {
        let remote = makeRemoteTwoCommitRepo(label: "ssh-fetch-nonff-remote")
        let second = remote.second
        let pack = try makeFetchPack(remoteDir: remote.repo.dir, wants: [second])
        let ad = try sshUploadAdvertisement(
            headOid: second, refs: [("refs/heads/main", second)])
        let local = makeLocalCommitRepo(label: "ssh-fetch-nonff-local")
        local.repo.gitOk([
            "update-ref", "refs/remotes/origin/main", local.head,
        ])
        // Named remote with a non-forced refspec (URL defaults are forced `+`).
        local.repo.gitOk([
            "config", "remote.nonforce.url", "git@example.com:nonff.git",
        ])
        local.repo.gitOk([
            "config", "remote.nonforce.fetch",
            "refs/heads/main:refs/remotes/origin/main",
        ])
        let env = SSHTestTransport()
        let response = try sshUploadResponseBytes(pack: pack, sideband: true)
        configureFixedScriptedUpload(
            channel: env.channel, advertisement: ad, response: response, chunkSize: 11)
        let repo = try Repository.open(local.repo.dir, remoteTransport: env.transport)
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())
        XCTAssertThrowsError(try repo.fetch(
            remote: .named("nonforce"),
            options: options)
        ) { error in
            assertGitObjectErrorContains(error, "non-fast-forward")
        }
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), local.head)
        // Objects were ingested but the non-force ref update failed closed.
        XCTAssertTrue(repo.objectStore.hasObject(second))

        // Forced refspec bypasses the commit/fast-forward validation.
        let forcedAd = try sshUploadAdvertisement(
            headOid: second, refs: [("refs/heads/main", second)])
        env.channel.clearTranscript()
        enqueueChunkedData(env.channel, forcedAd, chunkSize: 7)
        env.channel.onEOF = nil
        // Fetch with explicit forced refspec via named remote config.
        local.repo.gitOk([
            "config", "remote.forced.url", "git@example.com:nonff.git",
        ])
        local.repo.gitOk([
            "config", "remote.forced.fetch",
            "+refs/heads/main:refs/remotes/origin/main",
        ])
        let forced = try repo.fetch(remote: .named("forced"), options: options)
        XCTAssertFalse(forced.receivedPack)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), second)
    }

    func testSSHFetchProtocolFailuresMalformedAdvertisementAndResponseErrors() throws {
        let local = TestRepo(label: "ssh-fetch-errors-local")
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())

        // Malformed advertisement ref line.
        let badAdEnv = SSHTestTransport()
        var badAd: [UInt8] = []
        badAd.append(contentsOf: try encodePktLine("not-an-oid refs/heads/main\n"))
        badAd.append(contentsOf: flushPktLine)
        configureFixedScriptedUpload(
            channel: badAdEnv.channel, advertisement: badAd, response: [])
        let badAdRepo = try Repository.open(
            local.dir, remoteTransport: badAdEnv.transport)
        XCTAssertThrowsError(try badAdRepo.fetch(
            remote: .url("git@example.com:badad.git"), options: options)) { error in
            assertGitObjectErrorContains(error, "object id")
        }

        // Channel closes before advertisement flush.
        let closedAdEnv = SSHTestTransport()
        closedAdEnv.channel.enqueue([
            .data(try encodePktLine("\(GitHash.zeroOid()) capabilities^{}\0side-band-64k\n")),
            .exitStatus(0),
            .closed,
        ])
        let closedAdRepo = try Repository.open(
            local.dir, remoteTransport: closedAdEnv.transport)
        XCTAssertThrowsError(try closedAdRepo.fetch(
            remote: .url("git@example.com:closed.git"), options: options)) { error in
            assertGitObjectErrorContains(error, "before ref advertisement completed")
        }

        // Sideband remote error packet.
        let remote = makeRemoteTwoCommitRepo(label: "ssh-fetch-errors-remote")
        let ad = try sshUploadAdvertisement(
            headOid: remote.second, refs: [("refs/heads/main", remote.second)])
        let remoteErrorEnv = SSHTestTransport()
        let errorResponse =
            try encodePktLine([3] + Array("fatal: not our ref\n".utf8)) + flushPktLine
        configureFixedScriptedUpload(
            channel: remoteErrorEnv.channel, advertisement: ad, response: errorResponse)
        let remoteErrorRepo = try Repository.open(
            local.dir, remoteTransport: remoteErrorEnv.transport)
        XCTAssertThrowsError(try remoteErrorRepo.fetch(
            remote: .url("git@example.com:err.git"), options: options)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("fatal: not our ref"), message)
        }

        // Response with no pack bytes.
        let noPackEnv = SSHTestTransport()
        configureFixedScriptedUpload(
            channel: noPackEnv.channel,
            advertisement: ad,
            response: try encodePktLine("NAK\n") + flushPktLine)
        let noPackRepo = try Repository.open(
            local.dir, remoteTransport: noPackEnv.transport)
        XCTAssertThrowsError(try noPackRepo.fetch(
            remote: .url("git@example.com:nopack.git"), options: options)) { error in
            assertGitObjectErrorContains(error, "no pack")
        }
    }

    // MARK: Push

    func testSSHPushRealReceivePackCreateFastForwardUpToDateDeleteAndTags() throws {
        let fixture = try HTTPGitFixture(label: "ssh-push-real", seedSecondCommit: false)
        let env = SSHTestTransport(timeout: 15)
        attachRealReceivePack(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 13)
        let repo = try Repository.open(fixture.localDir, remoteTransport: env.transport)
        let sink = HTTPTestProgressSink()
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(),
            progress: sink,
            cancel: CancelToken())
        let url = "git@example.com:origin.git"
        let bare = try Repository.open(fixture.bareDir)

        // Advance local main with a new commit.
        try Data("two\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/b.txt"))
        _ = try runGitBinary(dir: fixture.localDir, args: ["add", "-A"])
        _ = try runGitBinary(dir: fixture.localDir, args: ["commit", "-m", "second"])
        let second = try fixture.localGitOut(["rev-parse", "HEAD"])
        XCTAssertNotEqual(second, fixture.first)

        // Create branch with a pack.
        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 13)
        let created = try repo.push(
            remote: .url(url), refspecs: ["main:feature"], options: options)
        XCTAssertTrue(created.unpackOk)
        XCTAssertGreaterThan(created.packBytes, 0)
        XCTAssertEqual(created.refs, [
            PushRefOutcome(refName: "refs/heads/feature", accepted: true, message: nil),
        ])
        XCTAssertEqual(bare.resolveRef("refs/heads/feature"), second)
        XCTAssertTrue(bare.objectStore.hasObject(second))
        let createLines = try decodePushRequestFrame(env.channel.currentSent).lines
        XCTAssertTrue(
            createLines[0].contains("\u{0}report-status") && createLines[0].contains("side-band-64k"),
            createLines[0])
        XCTAssertTrue(createLines[0].contains("\(GitHash.zeroOid()) \(second) refs/heads/feature"))

        // Fast-forward main.
        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 13)
        let ff = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(ff.unpackOk)
        XCTAssertGreaterThan(ff.packBytes, 0)
        XCTAssertEqual(bare.resolveRef("refs/heads/main"), second)

        // Up-to-date: no commands, no request, no pack.
        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 13)
        let upToDate = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(upToDate.unpackOk)
        XCTAssertEqual(upToDate.packBytes, 0)
        XCTAssertEqual(upToDate.refs, [
            PushRefOutcome(refName: "refs/heads/main", accepted: true, message: nil),
        ])
        XCTAssertTrue(env.channel.currentSent.isEmpty)
        XCTAssertEqual(env.channel.eofCount, 0)

        // Delete branch: zero-id command, no pack bytes.
        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 13)
        let deleted = try repo.push(
            remote: .url(url), refspecs: [":refs/heads/feature"], options: options)
        XCTAssertTrue(deleted.unpackOk)
        XCTAssertEqual(deleted.packBytes, 0)
        XCTAssertTrue(deleted.refs.first?.accepted ?? false)
        XCTAssertNil(bare.resolveRef("refs/heads/feature"))
        let deleteSent = env.channel.currentSent
        let deleteFrame = try decodePushRequestFrame(deleteSent)
        XCTAssertEqual(deleteFrame.lines.count, 1)
        XCTAssertTrue(
            deleteFrame.lines[0].contains(
                "\(second) \(GitHash.zeroOid()) refs/heads/feature"),
            deleteFrame.lines[0])
        XCTAssertTrue(deleteFrame.pack.isEmpty)

        // Annotated + lightweight tag creation.
        _ = try runGitBinary(dir: fixture.localDir, args: ["tag", "-a", "v1", "-m", "release"])
        _ = try runGitBinary(dir: fixture.localDir, args: ["tag", "light", fixture.first])
        let tagOid = try fixture.localGitOut(["rev-parse", "refs/tags/v1"])
        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 13)
        let tags = try repo.push(
            remote: .url(url),
            refspecs: ["refs/tags/v1:refs/tags/v1", "refs/tags/light:refs/tags/light"],
            options: options)
        XCTAssertTrue(tags.unpackOk)
        XCTAssertGreaterThan(tags.packBytes, 0)
        XCTAssertEqual(tags.refs.count, 2)
        XCTAssertTrue(tags.refs.allSatisfy(\.accepted))
        XCTAssertEqual(bare.resolveRef("refs/tags/v1"), tagOid)
        XCTAssertEqual(bare.resolveRef("refs/tags/light"), fixture.first)
        XCTAssertTrue(bare.objectStore.hasObject(tagOid))

        for expected in [
            "push", "ssh connect", "handshake", "counting objects",
            "building pack", "sending pack", "done",
        ] {
            XCTAssertTrue(sink.phases.contains(expected), "missing \(expected) in \(sink.phases)")
        }
    }

    func testSSHPushNonFastForwardRejectedLocallyAndForceOverwrites() throws {
        let fixture = try HTTPGitFixture(label: "ssh-push-force", seedSecondCommit: false)
        let env = SSHTestTransport(timeout: 15)
        attachRealReceivePack(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let repo = try Repository.open(fixture.localDir, remoteTransport: env.transport)
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())
        let url = "git@example.com:force.git"
        let bare = try Repository.open(fixture.bareDir)

        try Data("two\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/b.txt"))
        _ = try runGitBinary(dir: fixture.localDir, args: ["add", "-A"])
        _ = try runGitBinary(dir: fixture.localDir, args: ["commit", "-m", "second"])
        let second = try fixture.localGitOut(["rev-parse", "HEAD"])
        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let pushed = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(pushed.refs.first?.accepted ?? false)
        XCTAssertEqual(bare.resolveRef("refs/heads/main"), second)

        // Diverge from the remote: reset to first and commit a sibling.
        _ = try runGitBinary(dir: fixture.localDir, args: ["reset", "--hard", fixture.first])
        try Data("alt\n".utf8).write(
            to: URL(fileURLWithPath: fixture.localDir + "/alt.txt"))
        _ = try runGitBinary(dir: fixture.localDir, args: ["add", "-A"])
        _ = try runGitBinary(dir: fixture.localDir, args: ["commit", "-m", "alt"])
        let alt = try fixture.localGitOut(["rev-parse", "HEAD"])

        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let rejected = try repo.push(
            remote: .url(url), refspecs: ["main:main"], options: options)
        XCTAssertTrue(rejected.unpackOk)
        XCTAssertEqual(rejected.packBytes, 0)
        XCTAssertEqual(rejected.refs, [
            PushRefOutcome(
                refName: "refs/heads/main", accepted: false, message: "non-fast-forward"),
        ])
        XCTAssertTrue(env.channel.currentSent.isEmpty)
        XCTAssertEqual(env.channel.eofCount, 0)
        XCTAssertEqual(bare.resolveRef("refs/heads/main"), second)

        try prepareRealReceive(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let forced = try repo.push(
            remote: .url(url), refspecs: ["+main:main"], options: options)
        XCTAssertTrue(forced.unpackOk)
        XCTAssertGreaterThan(forced.packBytes, 0)
        XCTAssertTrue(forced.refs.allSatisfy(\.accepted))
        XCTAssertEqual(bare.resolveRef("refs/heads/main"), alt)
        XCTAssertTrue(bare.objectStore.hasObject(alt))

        // Deleting a ref when the remote does not advertise delete-refs is
        // rejected locally without sending a request.
        let noDeleteAd = try sshReceiveAdvertisement(
            refs: [("refs/heads/main", alt)],
            capabilities: "report-status side-band-64k")
        let noDeleteEnv = SSHTestTransport()
        enqueueChunkedData(noDeleteEnv.channel, noDeleteAd, chunkSize: 5)
        let noDeleteRepo = try Repository.open(
            fixture.localDir, remoteTransport: noDeleteEnv.transport)
        let deleteRejected = try noDeleteRepo.push(
            remote: .url(url), refspecs: [":refs/heads/main"], options: options)
        XCTAssertTrue(deleteRejected.unpackOk)
        XCTAssertEqual(deleteRejected.packBytes, 0)
        XCTAssertEqual(deleteRejected.refs, [
            PushRefOutcome(
                refName: "refs/heads/main",
                accepted: false,
                message: "remote does not advertise delete-refs capability"),
        ])
        XCTAssertTrue(noDeleteEnv.channel.currentSent.isEmpty)
        XCTAssertEqual(noDeleteEnv.channel.eofCount, 0)
    }

    func testSSHPushReportStatusSidebandNgUnpackFailureAndMalformedResponses() throws {
        let local = makeLocalCommitRepo(label: "ssh-push-report")
        let head = local.head
        let zero = GitHash.zeroOid()
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())
        let url = "git@example.com:report.git"

        // Sideband report with ok + ng + progress.
        let sidebandAd = try sshReceiveAdvertisement(
            refs: [], capabilities: "report-status delete-refs side-band-64k")
        let sidebandResponse = try sshReceiveResponseBytes(
            reportLines: [
                "unpack ok", "ok refs/heads/main", "ng refs/heads/dev protected branch",
            ],
            sideband: true,
            progress: ["Counting objects: 100% (1/1)"])
        let sideEnv = SSHTestTransport()
        configureFixedScriptedReceive(
            channel: sideEnv.channel,
            advertisement: sidebandAd,
            response: sidebandResponse,
            chunkSize: 9)
        let sideSink = HTTPTestProgressSink()
        let sideRepo = try Repository.open(
            local.repo.dir, remoteTransport: sideEnv.transport)
        let sideOutcome = try sideRepo.push(
            remote: .url(url),
            refspecs: ["main:refs/heads/main", "main:refs/heads/dev"],
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(),
                progress: sideSink,
                cancel: CancelToken()))
        XCTAssertTrue(sideOutcome.unpackOk)
        XCTAssertEqual(sideOutcome.packBytes, UInt64(
            try decodePushRequestFrame(sideEnv.channel.currentSent).pack.count))
        XCTAssertEqual(sideOutcome.refs, [
            PushRefOutcome(refName: "refs/heads/main", accepted: true, message: nil),
            PushRefOutcome(
                refName: "refs/heads/dev", accepted: false, message: "protected branch"),
        ])
        let sideFrame = try decodePushRequestFrame(sideEnv.channel.currentSent)
        XCTAssertEqual(sideFrame.lines.count, 2)
        XCTAssertTrue(sideFrame.lines[0].contains("\u{0}report-status side-band-64k"))
        XCTAssertTrue(sideFrame.lines[0].contains("\(zero) \(head) refs/heads/main"))
        XCTAssertTrue(sideFrame.lines[1].contains("\(zero) \(head) refs/heads/dev"))
        XCTAssertFalse(sideFrame.lines[1].contains("\u{0}"))
        XCTAssertTrue(sideFrame.pack.starts(with: Array("PACK".utf8)))
        XCTAssertTrue(sideSink.phases.contains("Counting objects: 100% (1/1)"))
        XCTAssertTrue(sideSink.phases.contains("done"))

        // Non-sideband report with unpack failure: ok status becomes rejected.
        let plainAd = try sshReceiveAdvertisement(
            refs: [], capabilities: "report-status")
        let plainResponse = try pktLineReport([
            "unpack error index-pack failed", "ok refs/heads/main",
        ])
        let plainEnv = SSHTestTransport()
        configureFixedScriptedReceive(
            channel: plainEnv.channel,
            advertisement: plainAd,
            response: plainResponse)
        let plainRepo = try Repository.open(local.repo.dir, remoteTransport: plainEnv.transport)
        let plainOutcome = try plainRepo.push(
            remote: .url(url), refspecs: ["main:refs/heads/main"], options: options)
        XCTAssertFalse(plainOutcome.unpackOk)
        XCTAssertEqual(plainOutcome.refs, [
            PushRefOutcome(
                refName: "refs/heads/main",
                accepted: false,
                message: "error index-pack failed"),
        ])
        let plainFrame = try decodePushRequestFrame(plainEnv.channel.currentSent)
        XCTAssertTrue(plainFrame.lines[0].contains("\u{0}report-status"))
        XCTAssertFalse(plainFrame.lines[0].contains("side-band"))

        // ng with an empty reason must never be treated as ok.
        let emptyReasonResponse = try pktLineReport([
            "unpack ok", "ng refs/heads/main ",
        ])
        let emptyReasonEnv = SSHTestTransport()
        configureFixedScriptedReceive(
            channel: emptyReasonEnv.channel,
            advertisement: plainAd,
            response: emptyReasonResponse)
        let emptyReasonRepo = try Repository.open(
            local.repo.dir, remoteTransport: emptyReasonEnv.transport)
        let emptyReason = try emptyReasonRepo.push(
            remote: .url(url), refspecs: ["main:refs/heads/main"], options: options)
        XCTAssertEqual(emptyReason.refs.first?.accepted, false)
        XCTAssertEqual(emptyReason.refs.first?.message, "rejected")

        // Strictly malformed/empty response streams fail closed.
        let badCases: [(String, [UInt8], String)] = [
            ("empty response", [], "empty response"),
            (
                "truncated report",
                try encodePktLine("unpack ok\n") + encodePktLine("ok refs/heads/main\n"),
                "missing flush-pkt"
            ),
            ("missing status", try pktLineReport(["unpack ok"]), "missing report-status"),
            (
                "extra status",
                try pktLineReport([
                    "unpack ok", "ok refs/heads/main", "ok refs/heads/extra",
                ]),
                "unexpected report-status"
            ),
            ("raw text", Array("not pkt line".utf8), "pkt-line"),
        ]
        for (label, response, needle) in badCases {
            let env = SSHTestTransport()
            configureFixedScriptedReceive(
                channel: env.channel, advertisement: plainAd, response: response)
            let repo = try Repository.open(
                local.repo.dir, remoteTransport: env.transport)
            XCTAssertThrowsError(try repo.push(
                remote: .url(url), refspecs: ["main:refs/heads/main"], options: options),
                label
            ) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains(needle), "\(label): \(message)")
            }
            XCTAssertGreaterThanOrEqual(env.channel.closeCount, 1, label)
            XCTAssertGreaterThanOrEqual(env.session.disconnectCount, 1, label)
        }
    }

    func testSSHPushLargePackChunkedWriteAndIngest() throws {
        let local = TestRepo(label: "ssh-push-large-local")
        let contents = pseudoRandomBytes(count: 150_000)
        local.writeBytes("big.bin", contents)
        local.commitAll("large")
        let head = local.gitOut(["rev-parse", "HEAD"])
        let blob = local.gitOut(["rev-parse", "HEAD:big.bin"])
        let remote = TestRepo(label: "ssh-push-large-remote", bare: true)
        let ad = try sshReceiveAdvertisement(
            refs: [], capabilities: "report-status side-band-64k ofs-delta")
        let env = SSHTestTransport(timeout: 15)
        configureScriptedReceive(
            channel: env.channel,
            advertisement: ad,
            chunkSize: 11
        ) { ch in
            let (lines, pack) = try decodePushRequestFrame(ch.currentSent)
            XCTAssertGreaterThan(pack.count, 100_000)
            XCTAssertTrue(pack.starts(with: Array("PACK".utf8)))
            let remoteRepo = try Repository.open(remote.dir)
            _ = try ingestPack(pack, into: remoteRepo.objectStore, cancel: CancelToken())
            let parts = lines[0].split(separator: "\u{0}", maxSplits: 1).map(String.init)
            let fields = parts[0].split(separator: " ").map(String.init)
            let request = RefUpdateRequest(
                localRef: fields[2],
                oldOid: fields[0] == GitHash.zeroOid() ? nil : fields[0],
                newOid: fields[1])
            try remoteRepo.applyRefUpdatesTransactionally([request])
            return try sshReceiveResponseBytes(
                reportLines: ["unpack ok", "ok \(fields[2])"],
                sideband: parts.count > 1 && parts[1].contains("side-band-64k"),
                progress: ["Unpacking objects: 100% (3/3)"])
        }
        let repo = try Repository.open(local.dir, remoteTransport: env.transport)
        let outcome = try repo.push(
            remote: .url("ssh://git@example.com/srv/big.git"),
            refspecs: ["main:main"],
            options: RemoteOptions(ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        XCTAssertTrue(outcome.unpackOk)
        XCTAssertEqual(outcome.refs, [
            PushRefOutcome(refName: "refs/heads/main", accepted: true, message: nil),
        ])
        XCTAssertGreaterThan(outcome.packBytes, 100_000)
        XCTAssertGreaterThanOrEqual(env.channel.sentChunks.count, 4)
        XCTAssertTrue(env.channel.sentChunks.allSatisfy { $0.count <= 32 * 1024 })
        let bare = try Repository.open(remote.dir)
        XCTAssertEqual(bare.resolveRef("refs/heads/main"), head)
        XCTAssertTrue(bare.objectStore.hasObject(head))
        XCTAssertTrue(bare.objectStore.hasObject(blob))
        let object = try bare.objectStore.readObject(blob)
        XCTAssertEqual([UInt8](object.data), contents)
    }

    // MARK: Pull

    func testSSHPullFastForwardWorktreeAndUpToDate() throws {
        let fixture = try HTTPGitFixture(label: "ssh-pull-ff")
        let env = SSHTestTransport(timeout: 15)
        attachRealUploadPack(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let repo = try Repository.open(fixture.localDir, remoteTransport: env.transport)
        let sink = HTTPTestProgressSink()
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(),
            progress: sink,
            cancel: CancelToken())
        let url = "git@example.com:origin.git"

        try prepareRealFetch(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let outcome = try repo.pull(remote: .url(url), options: options)
        XCTAssertEqual(
            outcome, .fastForwarded(branch: "main", from: fixture.first, to: fixture.second))
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.second)
        XCTAssertEqual(repo.headOid, fixture.second)
        XCTAssertEqual(repo.branchName, "main")
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/b.txt", encoding: .utf8),
            "two\n")
        XCTAssertTrue(try repo.statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken()).isEmpty)
        for expected in [
            "pull: fetch", "ssh connect", "handshake", "receiving pack",
            "pull: fast-forward", "done",
        ] {
            XCTAssertTrue(sink.phases.contains(expected), "missing \(expected) in \(sink.phases)")
        }

        try prepareRealFetch(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let again = try repo.pull(remote: .url(url), options: options)
        XCTAssertEqual(again, .upToDate)
        XCTAssertEqual(repo.headOid, fixture.second)
        XCTAssertTrue(env.channel.currentSent.isEmpty)
    }

    func testSSHPullDivergedDetachedNoUpstreamBareAndDirtyConflictRollback() throws {
        // Diverged local branch reports ahead/behind without moving.
        let divergedFixture = try HTTPGitFixture(label: "ssh-pull-diverged")
        let divergedEnv = SSHTestTransport(timeout: 15)
        attachRealUploadPack(
            channel: divergedEnv.channel, bareDir: divergedFixture.bareDir, chunkSize: 11)
        try Data("mine\n".utf8).write(
            to: URL(fileURLWithPath: divergedFixture.localDir + "/local.txt"))
        _ = try runGitBinary(dir: divergedFixture.localDir, args: ["add", "-A"])
        _ = try runGitBinary(dir: divergedFixture.localDir, args: ["commit", "-m", "local only"])
        let localTip = try divergedFixture.localGitOut(["rev-parse", "HEAD"])
        let divergedRepo = try Repository.open(
            divergedFixture.localDir, remoteTransport: divergedEnv.transport)
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())
        try prepareRealFetch(
            channel: divergedEnv.channel, bareDir: divergedFixture.bareDir, chunkSize: 11)
        let diverged = try divergedRepo.pull(
            remote: .url("git@example.com:diverged.git"), options: options)
        XCTAssertEqual(diverged, .diverged(ahead: 1, behind: 1))
        XCTAssertEqual(divergedRepo.headOid, localTip)
        XCTAssertEqual(divergedRepo.resolveRef("refs/heads/main"), localTip)
        XCTAssertEqual(divergedRepo.resolveRef("refs/remotes/origin/main"), divergedFixture.second)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: divergedFixture.localDir + "/b.txt"))

        // Dirty worktree conflict: checkout conflict leaves worktree/index/head
        // intact while the fetch updated the remote-tracking ref.
        let dirtyFixture = try HTTPGitFixture(label: "ssh-pull-dirty")
        let dirtyEnv = SSHTestTransport(timeout: 15)
        attachRealUploadPack(
            channel: dirtyEnv.channel, bareDir: dirtyFixture.bareDir, chunkSize: 11)
        try Data("dirty local edit\n".utf8).write(
            to: URL(fileURLWithPath: dirtyFixture.localDir + "/b.txt"))
        let indexBefore = try Data(contentsOf: URL(
            fileURLWithPath: dirtyFixture.localDir + "/.git/index"))
        let dirtyRepo = try Repository.open(
            dirtyFixture.localDir, remoteTransport: dirtyEnv.transport)
        try prepareRealFetch(
            channel: dirtyEnv.channel, bareDir: dirtyFixture.bareDir, chunkSize: 11)
        XCTAssertThrowsError(try dirtyRepo.pull(
            remote: .url("git@example.com:dirty.git"), options: options)
        ) { error in
            guard case GitError.checkoutConflict(let paths) = error else {
                return XCTFail("expected checkoutConflict, got \(error)")
            }
            XCTAssertEqual(paths, ["b.txt"])
        }
        XCTAssertEqual(dirtyRepo.headOid, dirtyFixture.first)
        XCTAssertEqual(dirtyRepo.resolveRef("refs/heads/main"), dirtyFixture.first)
        XCTAssertEqual(dirtyRepo.resolveRef("refs/remotes/origin/main"), dirtyFixture.second)
        XCTAssertEqual(
            try String(contentsOfFile: dirtyFixture.localDir + "/b.txt", encoding: .utf8),
            "dirty local edit\n")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: dirtyFixture.localDir + "/.git/index")),
            indexBefore)

        // Detached HEAD and no-upstream states on an empty advertised remote.
        let emptyAd = try sshUploadAdvertisement(headOid: nil, refs: [])
        let detached = makeLocalCommitRepo(label: "ssh-pull-detached")
        detached.repo.gitOk(["checkout", "--detach"])
        let detachedHead = detached.repo.gitOut(["rev-parse", "HEAD"])
        let detachedEnv = SSHTestTransport()
        enqueueChunkedData(detachedEnv.channel, emptyAd, chunkSize: 5)
        let detachedRepo = try Repository.open(
            detached.repo.dir, remoteTransport: detachedEnv.transport)
        let detachedOutcome = try detachedRepo.pull(
            remote: .url("git@example.com:empty.git"), options: options)
        XCTAssertEqual(detachedOutcome, .detachedHead)
        XCTAssertEqual(detachedRepo.headOid, detachedHead)

        let noUpstream = makeLocalCommitRepo(label: "ssh-pull-no-upstream")
        let noUpstreamEnv = SSHTestTransport()
        enqueueChunkedData(noUpstreamEnv.channel, emptyAd, chunkSize: 5)
        let noUpstreamRepo = try Repository.open(
            noUpstream.repo.dir, remoteTransport: noUpstreamEnv.transport)
        let noUpstreamOutcome = try noUpstreamRepo.pull(
            remote: .url("git@example.com:empty.git"), options: options)
        XCTAssertEqual(noUpstreamOutcome, .noUpstream)
        XCTAssertEqual(noUpstreamRepo.headOid, noUpstream.head)

        // Bare repositories refuse pull before any connection.
        let bareEnv = SSHTestTransport()
        let bareRepo = try Repository.open(
            dirtyFixture.bareDir, remoteTransport: bareEnv.transport)
        XCTAssertThrowsError(try bareRepo.pull(
            remote: .url("git@example.com:bare.git"), options: options)
        ) { error in
            assertGitObjectErrorContains(error, "bare")
        }
        XCTAssertEqual(bareEnv.recorder.calls, 0)
        XCTAssertEqual(bareEnv.session.commands.count, 0)
    }

    func testSSHPullRollsBackWorktreeIndexWhenBranchRefUpdateFails() throws {
        let fixture = try HTTPGitFixture(label: "ssh-pull-rollback")
        let env = SSHTestTransport(timeout: 15)
        attachRealUploadPack(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let repo = try Repository.open(fixture.localDir, remoteTransport: env.transport)
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())
        let url = "git@example.com:rollback.git"
        let indexBefore = try Data(contentsOf: URL(
            fileURLWithPath: fixture.localDir + "/.git/index"))
        let lockPath = fixture.localDir + "/.git/refs/heads/main.lock"
        try Data("locked\n".utf8).write(to: URL(fileURLWithPath: lockPath))
        defer { try? FileManager.default.removeItem(atPath: lockPath) }

        try prepareRealFetch(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        XCTAssertThrowsError(try repo.pull(remote: .url(url), options: options)) { error in
            guard case GitError.refEdit(let message) = error else {
                return XCTFail("expected refEdit, got \(error)")
            }
            XCTAssertTrue(message.contains("locked"), message)
        }
        XCTAssertEqual(repo.headOid, fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/heads/main"), fixture.first)
        XCTAssertEqual(repo.resolveRef("refs/remotes/origin/main"), fixture.second)
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/a.txt", encoding: .utf8),
            "one\n")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.localDir + "/b.txt"), "new file must be rolled back")
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: fixture.localDir + "/.git/index")),
            indexBefore)

        try FileManager.default.removeItem(atPath: lockPath)
        try prepareRealFetch(channel: env.channel, bareDir: fixture.bareDir, chunkSize: 11)
        let retried = try repo.pull(remote: .url(url), options: options)
        XCTAssertEqual(
            retried, .fastForwarded(branch: "main", from: fixture.first, to: fixture.second))
        XCTAssertEqual(
            try String(contentsOfFile: fixture.localDir + "/b.txt", encoding: .utf8),
            "two\n")
    }

    // MARK: Cancellation, timeout, stderr, exit status, bounds

    func testSSHTransportCancellationTimeoutsAndCleanup() throws {
        // Pre-cancelled cancellation never touches the transport factory.
        let local = makeLocalCommitRepo(label: "ssh-cancel-local")
        let cancel = CancelToken()
        cancel.cancel()
        let preEnv = SSHTestTransport()
        let preRepo = try Repository.open(local.repo.dir, remoteTransport: preEnv.transport)
        XCTAssertThrowsError(try preRepo.fetch(
            remote: .url("git@example.com:repo.git"),
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(), cancel: cancel))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertEqual(preEnv.recorder.calls, 0)

        // Cancellation during fetch progress closes channel and disconnects.
        let remote = makeRemoteTwoCommitRepo(label: "ssh-cancel-remote")
        let pack = try makeFetchPack(remoteDir: remote.repo.dir, wants: [remote.second])
        let ad = try sshUploadAdvertisement(
            headOid: remote.second, refs: [("refs/heads/main", remote.second)])
        let response = try sshUploadResponseBytes(
            pack: pack, progress: ["Counting objects: 1%"], sideband: true)
        let cancelEnv = SSHTestTransport()
        configureFixedScriptedUpload(
            channel: cancelEnv.channel, advertisement: ad, response: response)
        let cancelSink = HTTPTestProgressSink()
        let progressToken = CancelToken()
        cancelSink.onEvent = { event in
            if event.phase == "Counting objects: 1%" {
                progressToken.cancel()
            }
        }
        let cancelRepo = try Repository.open(
            local.repo.dir, remoteTransport: cancelEnv.transport)
        XCTAssertThrowsError(try cancelRepo.fetch(
            remote: .url("git@example.com:cancel.git"),
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(),
                progress: cancelSink,
                cancel: progressToken))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertGreaterThanOrEqual(cancelEnv.channel.closeCount, 1)
        XCTAssertGreaterThanOrEqual(cancelEnv.session.disconnectCount, 1)

        // Cancellation mid-pack-send stops sending further chunks and cleans up.
        let bigContents = pseudoRandomBytes(count: 140_000)
        let pushLocal = TestRepo(label: "ssh-cancel-push-local")
        pushLocal.writeBytes("big.bin", bigContents)
        pushLocal.commitAll("large")
        let pushAd = try sshReceiveAdvertisement(
            refs: [], capabilities: "report-status side-band-64k")
        let pushEnv = SSHTestTransport(timeout: 10)
        enqueueChunkedData(pushEnv.channel, pushAd, chunkSize: 5)
        let sendToken = CancelToken()
        var cancelledAfterChunk = false
        pushEnv.channel.onSend = { _, _ in
            if !cancelledAfterChunk {
                cancelledAfterChunk = true
                sendToken.cancel()
            }
        }
        pushEnv.channel.onEOF = { ch in
            ch.enqueue(.exitStatus(0))
            ch.enqueue(.eof)
            ch.enqueue(.closed)
        }
        let pushRepo = try Repository.open(
            pushLocal.dir, remoteTransport: pushEnv.transport)
        XCTAssertThrowsError(try pushRepo.push(
            remote: .url("git@example.com:cancel-push.git"),
            refspecs: ["main:main"],
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(), cancel: sendToken))
        ) { error in
            XCTAssertEqual(error as? GitError, .cancelled)
        }
        XCTAssertTrue(cancelledAfterChunk)
        XCTAssertEqual(pushEnv.channel.sentChunks.count, 1)
        XCTAssertEqual(pushEnv.channel.eofCount, 0)
        XCTAssertGreaterThanOrEqual(pushEnv.channel.closeCount, 1)
        XCTAssertGreaterThanOrEqual(pushEnv.session.disconnectCount, 1)

        // Channel timeout/error from KestrelSSH maps to a safe timed-out error.
        let timeoutEnv = SSHTestTransport(timeout: 0.5)
        timeoutEnv.channel.nextEventError = SSHError.deadlineExceeded(
            operation: "nextEvent", timeout: .milliseconds(1))
        let timeoutRepo = try Repository.open(
            local.repo.dir, remoteTransport: timeoutEnv.transport)
        XCTAssertThrowsError(try timeoutRepo.fetch(
            remote: .url("git@example.com:timeout.git"),
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("timed out"), message)
        }
        XCTAssertGreaterThanOrEqual(timeoutEnv.channel.closeCount, 1)
        XCTAssertGreaterThanOrEqual(timeoutEnv.session.disconnectCount, 1)

        // Connection timeout from the connector maps without opening channels.
        let connectTimeoutSession = ScriptedSSHSession()
        let connectRecorder = SSHFactoryRecorder()
        let connectTransport = SSHRemoteTransport(timeout: 0.25) { config, target, duration in
            connectRecorder.record(config: config, target: target, timeout: duration)
            throw SSHError.timeout
        }
        let connectRepo = try Repository.open(
            local.repo.dir, remoteTransport: connectTransport)
        XCTAssertThrowsError(try connectRepo.fetch(
            remote: .url("git@example.com:connect-timeout.git"),
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("timed out"), message)
        }
        XCTAssertEqual(connectRecorder.calls, 1)
        XCTAssertTrue(connectTimeoutSession.commands.isEmpty)

        // Deadline helper expires and zero disables the deadline.
        let shortDeadline = SSHOperationDeadline(timeout: 0.01)
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertThrowsError(try shortDeadline.remaining()) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("timed out"), message)
        }
        XCTAssertEqual(try SSHOperationDeadline(timeout: 0).remaining(), .zero)
    }

    func testSSHFetchStderrTailExitStatusSignalAndMissingExitFailClosed() throws {
        let remote = makeRemoteTwoCommitRepo(label: "ssh-exit-remote")
        let pack = try makeFetchPack(remoteDir: remote.repo.dir, wants: [remote.second])
        let ad = try sshUploadAdvertisement(
            headOid: remote.second, refs: [("refs/heads/main", remote.second)])
        let response = try sshUploadResponseBytes(pack: pack, sideband: true)
        let local = TestRepo(label: "ssh-exit-local")
        let options = RemoteOptions(
            ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken())

        // Non-zero exit with stderr tail: the tail is bounded and included.
        let failEnv = SSHTestTransport()
        let longStderr = String(repeating: "x", count: 6000) + "\nFATAL-TAIL-MARKER\n"
        configureFixedScriptedUpload(
            channel: failEnv.channel,
            advertisement: ad,
            response: [],
            stderr: longStderr,
            exitStatus: 1)
        let failRepo = try Repository.open(local.dir, remoteTransport: failEnv.transport)
        XCTAssertThrowsError(try failRepo.fetch(
            remote: .url("git@example.com:fail.git"), options: options)
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("exit status 1"), message)
            XCTAssertTrue(message.contains("FATAL-TAIL-MARKER"), message)
            XCTAssertLessThan(message.count, 6000)
        }
        XCTAssertGreaterThanOrEqual(failEnv.channel.closeCount, 1)
        XCTAssertGreaterThanOrEqual(failEnv.session.disconnectCount, 1)

        // Missing exit status after a valid response still fails closed.
        let missingEnv = SSHTestTransport()
        configureFixedScriptedUpload(
            channel: missingEnv.channel,
            advertisement: ad,
            response: response,
            exitStatus: nil)
        let missingRepo = try Repository.open(local.dir, remoteTransport: missingEnv.transport)
        XCTAssertThrowsError(try missingRepo.fetch(
            remote: .url("git@example.com:missing.git"), options: options)
        ) { error in
            assertGitObjectErrorContains(error, "without exit status")
        }

        // Exit signal is a failure even with status 0.
        let signalEnv = SSHTestTransport()
        enqueueChunkedData(signalEnv.channel, ad, chunkSize: 7)
        signalEnv.channel.onEOF = { ch in
            enqueueChunkedData(ch, response, chunkSize: 9)
            ch.enqueue(.exitStatus(0))
            ch.enqueue(.exitSignal(
                name: "TERM", coreDumped: false, message: "remote terminated",
                language: ""))
            ch.enqueue(.closed)
        }
        let signalRepo = try Repository.open(local.dir, remoteTransport: signalEnv.transport)
        XCTAssertThrowsError(try signalRepo.fetch(
            remote: .url("git@example.com:signal.git"), options: options)
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("TERM"), message)
            XCTAssertTrue(message.contains("remote terminated"), message)
        }

        // Push non-zero exit and missing status also fail closed.
        let pushLocal = makeLocalCommitRepo(label: "ssh-exit-push-local")
        let pushAd = try sshReceiveAdvertisement(
            refs: [], capabilities: "report-status")
        let report = try pktLineReport(["unpack ok", "ok refs/heads/main"])
        let pushFailEnv = SSHTestTransport()
        configureFixedScriptedReceive(
            channel: pushFailEnv.channel,
            advertisement: pushAd,
            response: report,
            stderr: "fatal: receive-pack failed\n",
            exitStatus: 2)
        let pushFailRepo = try Repository.open(
            pushLocal.repo.dir, remoteTransport: pushFailEnv.transport)
        XCTAssertThrowsError(try pushFailRepo.push(
            remote: .url("git@example.com:pushfail.git"),
            refspecs: ["main:main"],
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("exit status 2"), message)
            XCTAssertTrue(message.contains("receive-pack failed"), message)
        }
        let pushMissingEnv = SSHTestTransport()
        configureFixedScriptedReceive(
            channel: pushMissingEnv.channel,
            advertisement: pushAd,
            response: report,
            exitStatus: nil)
        let pushMissingRepo = try Repository.open(
            pushLocal.repo.dir, remoteTransport: pushMissingEnv.transport)
        XCTAssertThrowsError(try pushMissingRepo.push(
            remote: .url("git@example.com:pushmissing.git"),
            refspecs: ["main:main"],
            options: RemoteOptions(
                ssh: SSHTestAuthProvider.withValidKey(), cancel: CancelToken()))
        ) { error in
            assertGitObjectErrorContains(error, "without exit status")
        }
    }

    func testSSHStreamingProtocolDecodersBoundsAndChunkBoundaries() throws {
        // Upload-pack stream decoder fed one byte at a time across pkt-line
        // headers, progress, sideband pack, and flush boundaries.
        let pack = pseudoRandomBytes(count: 4_096)
        let body = try sshUploadResponseBytes(
            pack: pack,
            progress: ["Enumerating objects: 1, done."],
            sideband: true,
            sidebandChunkSize: 257)
        var progressLines: [String] = []
        var decoder = UploadPackStreamDecoder(
            cancel: nil, onProgress: { progressLines.append($0) })
        for byte in body {
            try decoder.feed([byte])
        }
        let response = try decoder.finish()
        XCTAssertEqual(response.pack, pack)
        XCTAssertEqual(progressLines, ["Enumerating objects: 1, done."])

        // Streaming caps: pack size and response size.
        var smallPackDecoder = UploadPackStreamDecoder(maxPackBytes: 8)
        let cappedBody = try encodePktLine([1] + Array("PACK123456789".utf8))
            + flushPktLine
        XCTAssertThrowsError(try {
            try smallPackDecoder.feed(cappedBody)
        }()) { error in
            assertGitObjectErrorContains(error, "limit")
        }
        var smallResponseDecoder = UploadPackStreamDecoder(maxResponseBytes: 8)
        XCTAssertThrowsError(try {
            try smallResponseDecoder.feed(cappedBody)
        }()) { error in
            assertGitObjectErrorContains(error, "limit")
        }
        var truncatedDecoder = UploadPackStreamDecoder()
        try truncatedDecoder.feed(Array("00".utf8))
        XCTAssertThrowsError(try truncatedDecoder.finish()) { error in
            assertGitObjectErrorContains(error, "truncated")
        }
        var noPackDecoder = UploadPackStreamDecoder()
        try noPackDecoder.feed(try encodePktLine("NAK\n") + flushPktLine)
        XCTAssertThrowsError(try noPackDecoder.finish()) { error in
            assertGitObjectErrorContains(error, "no pack")
        }

        // Raw pack fallback after NAK fed across chunk boundaries.
        var rawDecoder = UploadPackStreamDecoder()
        let rawPack = Array("PACK".utf8) + pseudoRandomBytes(count: 512)
        let rawResponse = try encodePktLine("NAK\n") + rawPack
        for chunk in rawResponse.chunked(into: 3) {
            try rawDecoder.feed(chunk)
        }
        XCTAssertEqual(try rawDecoder.finish().pack, rawPack)

        // Advertisement stream decoder chunk boundaries and size/ref caps.
        let oid = String(repeating: "a", count: 40)
        let ad = try sshUploadAdvertisement(
            headOid: oid,
            refs: [("refs/heads/main", oid)],
            capabilities: "side-band-64k symref=HEAD:refs/heads/main")
        var adDecoder = AdvertisementStreamDecoder()
        for chunk in ad.chunked(into: 2) {
            try adDecoder.feed(chunk)
        }
        XCTAssertTrue(adDecoder.finished)
        let parsedAd = try adDecoder.finish()
        XCTAssertEqual(parsedAd.headOid, oid)
        XCTAssertEqual(parsedAd.refs["refs/heads/main"], oid)
        XCTAssertEqual(parsedAd.symrefs["HEAD"], "refs/heads/main")

        var cappedAdDecoder = AdvertisementStreamDecoder(maxBytes: 4)
        XCTAssertThrowsError(try cappedAdDecoder.feed(ad)) { error in
            assertGitObjectErrorContains(error, "limit")
        }
        var cappedRefDecoder = AdvertisementStreamDecoder(
            limits: AdvertisementLimits(
                maxRefs: 1, maxDerivedBytes: 4096, maxCapabilities: 8, maxSymrefs: 8))
        let tooManyRefs = try sshUploadAdvertisement(
            headOid: nil,
            refs: [("refs/heads/a", oid), ("refs/heads/b", oid)])
        XCTAssertThrowsError(try cappedRefDecoder.feed(tooManyRefs)) { error in
            assertGitObjectErrorContains(error, "limit")
        }
    }
}

private extension Array where Element == UInt8 {
    func chunked(into size: Int) -> [[UInt8]] {
        guard size > 0, !isEmpty else { return isEmpty ? [] : [self] }
        var out: [[UInt8]] = []
        var offset = 0
        while offset < count {
            let end = Swift.min(offset + size, count)
            out.append(Array(self[offset..<end]))
            offset = end
        }
        return out
    }
}

private extension HTTPGitFixture {
    func localGitOut(_ args: [String]) throws -> String {
        let result = try runGitBinary(dir: localDir, args: args)
        guard result.status == 0 else {
            throw GitError.object(
                "local git \(args) failed: \(String(decoding: result.stderr, as: UTF8.self))")
        }
        return String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
