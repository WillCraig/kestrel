// Pure-Swift SSH Git remote transport using KestrelSSH (no processes, no
// network APIs outside SshConnection). Fetch speaks the v0/v1 smart
// upload-pack protocol directly over an exec channel; push speaks v0/v1
// receive-pack and pull reuses the shared fetch + fast-forward finish path.
//
// URL/remote resolution shares `parseSshUrl`/`resolveFetchRemote`/
// `resolveRemoteURL`, and protocol behavior shares the pure-Swift
// pkt-line/advertisement/upload-pack stream decoders with smart HTTP,
// plus PushSupport validation/pack/report helpers with local and HTTP.
import Foundation
import KestrelSSH

// MARK: - Injectable channel/session seam

enum SSHGitChannelEvent: Equatable, Sendable {
    case data([UInt8])
    case extendedData(type: UInt32, data: [UInt8])
    case exitStatus(UInt32)
    case exitSignal(name: String, coreDumped: Bool, message: String, language: String)
    case eof
    case closed
    case other
}

protocol SSHGitChannel: AnyObject {
    var exitCode: UInt32? { get }
    var stderrTailText: String { get }
    func nextEvent(timeout: Duration) throws -> SSHGitChannelEvent?
    func send(_ data: [UInt8], timeout: Duration) throws
    func sendEOF(timeout: Duration) throws
    func close(timeout: Duration)
}

protocol SSHGitSession: AnyObject {
    func openExecChannel(_ command: String, timeout: Duration) throws -> SSHGitChannel
    func disconnect(timeout: Duration)
}

typealias SSHGitSessionFactory = (
    _ config: ConnectionConfig, _ target: SshTarget, _ timeout: Duration
) throws -> SSHGitSession

// MARK: - KestrelSSH adapters

private final class KestrelSSHGitSession: SSHGitSession {
    private let connection: SshConnection

    init(connection: SshConnection) {
        self.connection = connection
    }

    func openExecChannel(_ command: String, timeout: Duration) throws -> SSHGitChannel {
        let channel = try connection.openExecChannelSync(command, timeout: timeout)
        return KestrelSSHGitChannel(channel: channel)
    }

    func disconnect(timeout: Duration) {
        connection.disconnectSync(timeout: timeout)
    }
}

private final class KestrelSSHGitChannel: SSHGitChannel {
    private let channel: SSHChannel

    init(channel: SSHChannel) {
        self.channel = channel
    }

    var exitCode: UInt32? { channel.exitCode }
    var stderrTailText: String { channel.stderrTailText }

    func nextEvent(timeout: Duration) throws -> SSHGitChannelEvent? {
        guard let event = try channel.nextEvent(timeout: timeout) else { return nil }
        switch event {
        case .data(let data):
            return .data(data)
        case .extendedData(let type, let data):
            return .extendedData(type: type, data: data)
        case .exitStatus(let status):
            return .exitStatus(status)
        case .exitSignal(let name, let coreDumped, let message, let language):
            return .exitSignal(
                name: name, coreDumped: coreDumped, message: message, language: language)
        case .eof:
            return .eof
        case .closed:
            return .closed
        case .requestSuccess, .requestFailure:
            return .other
        }
    }

    func send(_ data: [UInt8], timeout: Duration) throws {
        try channel.send(data, timeout: timeout)
    }

    func sendEOF(timeout: Duration) throws {
        try channel.sendEOF(timeout: timeout)
    }

    func close(timeout: Duration) {
        channel.close(timeout: timeout)
    }
}

/// Host-key verifier adapter: delegates every decision to the caller's
/// `SshAuthProvider` using the SSH SHA-256 fingerprint format (unpadded
/// base64, no `SHA256:` prefix). Never trusts unknown keys itself.
final class SSHAuthHostKeyVerifier: HostKeyVerifier, @unchecked Sendable {
    let provider: SshAuthProvider
    let expectedHost: String
    let expectedPort: UInt16
    private let lock = NSLock()
    private var checkCount = 0
    private var lastFingerprint: String?
    private var rejectedFlag = false

    init(provider: SshAuthProvider, expectedHost: String, expectedPort: UInt16) {
        self.provider = provider
        self.expectedHost = expectedHost
        self.expectedPort = expectedPort
    }

    var checks: Int {
        lock.lock(); defer { lock.unlock() }
        return checkCount
    }

    var lastCheckedFingerprint: String? {
        lock.lock(); defer { lock.unlock() }
        return lastFingerprint
    }

    var didReject: Bool {
        lock.lock(); defer { lock.unlock() }
        return rejectedFlag
    }

    func verify(host: String, port: UInt16, key: SSHHostKey) throws -> Bool {
        let fingerprint = key.fingerprint
        // Defense-in-depth: the SSH stack must verify the host/port this
        // adapter was configured for. A mismatch is rejected fail-closed
        // without consulting the provider (never trust a key presented for
        // another target).
        guard host.lowercased() == expectedHost.lowercased(), port == expectedPort else {
            lock.lock()
            checkCount += 1
            lastFingerprint = fingerprint
            rejectedFlag = true
            lock.unlock()
            return false
        }
        let accepted = provider.checkHostKey(
            host: host, port: port, fingerprintSha256B64: fingerprint)
        lock.lock()
        checkCount += 1
        lastFingerprint = fingerprint
        if !accepted { rejectedFlag = true }
        lock.unlock()
        return accepted
    }
}

// MARK: - SSH target validation / command construction

private func sshHasControlCharacters(_ value: String) -> Bool {
    value.unicodeScalars.contains { scalar in
        let v = scalar.value
        return v == 0 || v < 0x20 || v == 0x7f
    }
}

private func sshHasWhitespace(_ value: String) -> Bool {
    value.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) }
}

/// Validates a parsed SSH target before any connection or command building.
/// Defaults come from `parseSshUrl`: ssh:// without user uses `git`, invalid
/// ports are rejected (rather than treated as a host containing `:`), and
/// missing/control/option-like paths fail closed. Path shell metacharacters
/// are allowed because the path is passed through `shellQuote`.
func validateSSHGitTarget(_ target: SshTarget) throws -> SshTarget {
    guard !target.user.isEmpty, !sshHasControlCharacters(target.user),
          !sshHasWhitespace(target.user), !target.user.contains("/"),
          !target.user.contains("@"), !target.user.contains(":"),
          !target.user.hasPrefix("-")
    else {
        throw GitError.object("invalid SSH remote user")
    }
    guard !target.host.isEmpty, !sshHasControlCharacters(target.host),
          !sshHasWhitespace(target.host), !target.host.contains("/"),
          !target.host.contains("@"), !target.host.contains(":"),
          !target.host.hasPrefix("-"), target.host != "."
    else {
        throw GitError.object("invalid SSH remote host")
    }
    guard target.port != 0 else {
        throw GitError.object("invalid SSH remote port")
    }
    guard !target.path.isEmpty, !target.path.allSatisfy({ $0 == "/" }) else {
        throw GitError.object("missing SSH remote repository path")
    }
    guard !sshHasControlCharacters(target.path), !target.path.hasPrefix("-") else {
        throw GitError.object("invalid SSH remote repository path")
    }
    return target
}

func resolveSSHGitTarget(_ url: String) throws -> SshTarget {
    guard transportForUrl(url) == .ssh else {
        throw GitError.object("SSH remote transport only supports SSH remote URLs")
    }
    guard let parsed = parseSshUrl(url) else {
        throw GitError.object("cannot parse SSH remote URL")
    }
    return try validateSSHGitTarget(parsed)
}

func sshGitCommand(program: String, path: String) -> String {
    "\(program) \(shellQuote(path))"
}

// MARK: - Auth/config construction

func makeSSHConnectionConfig(
    target: SshTarget,
    provider: SshAuthProvider,
    timeout: TimeInterval
) throws -> ConnectionConfig {
    guard let keyData = provider.privateKey(user: target.user, host: target.host) else {
        throw GitError.object(
            "no SSH private key available for \(target.user)@\(target.host)")
    }
    guard !keyData.isEmpty else {
        throw GitError.object(
            "SSH private key for \(target.user)@\(target.host) is empty")
    }
    guard let pem = String(data: keyData, encoding: .utf8) else {
        throw GitError.object(
            "SSH private key for \(target.user)@\(target.host) is not UTF-8 OpenSSH PEM text")
    }
    let identity: KestrelSSH.Identity
    do {
        identity = try KestrelSSH.Identity(opensshPEM: pem)
    } catch let error as SSHIdentityError {
        // SSHIdentityError descriptions never include key material.
        throw GitError.object(
            "invalid SSH private key for \(target.user)@\(target.host): \(error.description)")
    } catch {
        throw GitError.object(
            "invalid SSH private key for \(target.user)@\(target.host)")
    }
    let verifier = SSHAuthHostKeyVerifier(
        provider: provider, expectedHost: target.host, expectedPort: target.port)
    let connectTimeout = timeout > 0 ? sshDuration(timeout) : .zero
    return ConnectionConfig(
        host: target.host,
        username: target.user,
        identity: identity,
        verifier: verifier
    )
    .withPort(target.port)
    .withTimeout(connectTimeout)
}

// MARK: - Timeouts / error helpers

func sshDuration(_ seconds: TimeInterval) -> Duration {
    // Non-finite/non-positive timeouts disable or fall back to zero cleanly;
    // finite huge values are clamped well below Int64.max (Int64.max is not
    // exactly representable as Double, so converting min(Double(Int64.max),
    // ...) could trap).
    guard seconds.isFinite, seconds > 0 else { return .zero }
    let maxNanos = Double(Int64.max / 2)
    let scaled = seconds * 1_000_000_000
    let clamped = scaled.isFinite ? min(scaled, maxNanos) : maxNanos
    guard clamped >= 1 else { return .nanoseconds(1) }
    return .nanoseconds(Int64(clamped))
}

private func sshTimeoutText(_ seconds: TimeInterval) -> String {
    if seconds >= 10 { return String(format: "%.1f", seconds) }
    return String(format: "%.3f", seconds)
}

struct SSHOperationDeadline {
    let timeoutSeconds: TimeInterval
    private let start: TimeInterval

    init(timeout: TimeInterval) {
        self.timeoutSeconds = timeout.isFinite && timeout > 0 ? timeout : 0
        self.start = Date().timeIntervalSinceReferenceDate
    }

    func remaining() throws -> Duration {
        guard timeoutSeconds > 0 else { return .zero }
        let elapsed = Date().timeIntervalSinceReferenceDate - start
        let remaining = timeoutSeconds - elapsed
        if remaining <= 0 {
            throw GitError.object(
                "SSH operation timed out after \(sshTimeoutText(timeoutSeconds))s")
        }
        return sshDuration(remaining)
    }

    var closeTimeout: Duration {
        guard timeoutSeconds > 0 else { return .seconds(5) }
        return sshDuration(min(5, timeoutSeconds))
    }
}

private struct SSHStderrCollector {
    static let limit = 16 * 1024
    private var bytes: [UInt8] = []

    mutating func append(_ data: [UInt8]) {
        guard !data.isEmpty else { return }
        if data.count >= Self.limit {
            bytes = Array(data.suffix(Self.limit))
            return
        }
        bytes.append(contentsOf: data)
        if bytes.count > Self.limit {
            bytes.removeFirst(bytes.count - Self.limit)
        }
    }

    var text: String {
        String(decoding: bytes, as: UTF8.self)
    }
}

private func sshStderrTailForMessage(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.count <= 4096 { return trimmed }
    return "..." + String(trimmed.suffix(4096))
}

private func sshEffectiveStderr(_ collector: SSHStderrCollector, _ channel: SSHGitChannel) -> String {
    let collected = collector.text
    if !collected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return collected
    }
    return channel.stderrTailText
}

private func sshTargetLabel(_ target: SshTarget) -> String {
    "\(target.user)@\(target.host):\(target.port)"
}

private func sshCommandExitError(
    program: String,
    target: SshTarget,
    status: UInt32?,
    signal: String?,
    stderr: String
) -> GitError {
    var message = "SSH \(program) for \(sshTargetLabel(target)) failed"
    if let signal {
        message += " (\(signal))"
    } else if let status {
        message += " with exit status \(status)"
    } else {
        message += " without exit status"
    }
    let tail = sshStderrTailForMessage(stderr)
    if !tail.isEmpty {
        message += ": \(tail)"
    }
    return GitError.object(message)
}

private func sshAttachStderr(_ error: Error, stderr: String) -> GitError {
    if let git = error as? GitError {
        if git == .cancelled { return git }
        let tail = sshStderrTailForMessage(stderr)
        if tail.isEmpty { return git }
        let base = git.description
        if base.contains(tail) || base.contains("ssh stderr:") { return git }
        return GitError.object("\(base) (ssh stderr: \(tail))")
    }
    let tail = sshStderrTailForMessage(stderr)
    if tail.isEmpty {
        return GitError.object("SSH transport failed: \(error)")
    }
    return GitError.object("SSH transport failed: \(error) (ssh stderr: \(tail))")
}

private func sshMapConnectError(_ error: Error, target: SshTarget) -> GitError {
    if let git = error as? GitError { return git }
    let label = sshTargetLabel(target)
    if let ssh = error as? SSHError {
        switch ssh {
        case .hostKeyRejected(let fingerprint):
            return GitError.object(
                "SSH host key rejected for \(label) (SHA256:\(fingerprint))")
        case .hostKeyChanged(let fingerprint, _):
            return GitError.object(
                "SSH host key changed for \(label) (SHA256:\(fingerprint)); refusing to connect")
        case .authFailed:
            return GitError.object(
                "SSH authentication failed for \(target.user)@\(target.host)")
        case .timeout, .deadlineExceeded:
            return GitError.object("SSH connection to \(label) timed out")
        case .unreachable, .io, .protocolError, .cryptoError, .knownHosts:
            return GitError.object(
                "SSH connection to \(label) failed: \(ssh.description)")
        default:
            return GitError.object(
                "SSH connection to \(label) failed: \(ssh.description)")
        }
    }
    return GitError.object("SSH connection to \(label) failed: \(error)")
}

private func sshMapChannelError(_ error: Error, activity: String, target: SshTarget) -> GitError {
    if let git = error as? GitError { return git }
    let label = sshTargetLabel(target)
    if let ssh = error as? SSHError {
        switch ssh {
        case .timeout, .deadlineExceeded:
            return GitError.object("SSH \(activity) to \(label) timed out")
        case .closed:
            return GitError.object(
                "SSH channel closed while trying to \(activity) \(label)")
        default:
            return GitError.object(
                "SSH \(activity) failed for \(label): \(ssh.description)")
        }
    }
    let message = String(describing: error)
    if message.lowercased().contains("timed out") || message.lowercased().contains("timeout") {
        return GitError.object("SSH \(activity) to \(label) failed: timed out")
    }
    return GitError.object("SSH \(activity) failed for \(label): \(message)")
}

// MARK: - Transport

public final class SSHRemoteTransport: GitRemoteTransport, @unchecked Sendable {
    public let timeout: TimeInterval
    private let sessionFactory: SSHGitSessionFactory

    public init(timeout: TimeInterval = 60) {
        self.timeout = timeout
        self.sessionFactory = SSHRemoteTransport.connectSession
    }

    init(timeout: TimeInterval = 60, sessionFactory: @escaping SSHGitSessionFactory) {
        self.timeout = timeout
        self.sessionFactory = sessionFactory
    }

    public var isAvailable: Bool { true }

    private static func connectSession(
        config: ConnectionConfig, target: SshTarget, timeout: Duration
    ) throws -> SSHGitSession {
        let connection = try SshConnection.connectSync(config)
        return KestrelSSHGitSession(connection: connection)
    }

    private func requireProvider(
        _ options: RemoteOptions, target: SshTarget
    ) throws -> SshAuthProvider {
        guard let provider = options.ssh else {
            throw GitError.object(
                "SSH remote \(sshTargetLabel(target)) requires an SshAuthProvider (private key + host-key check)")
        }
        return provider
    }

    private func connectSession(
        target: SshTarget,
        provider: SshAuthProvider,
        deadline: SSHOperationDeadline,
        options: RemoteOptions
    ) throws -> SSHGitSession {
        options.emit("ssh connect")
        try options.cancel.check()
        let config = try makeSSHConnectionConfig(
            target: target, provider: provider, timeout: timeout)
        let sessionTimeout = timeout > 0 ? sshDuration(timeout) : .zero
        do {
            let session = try sessionFactory(config, target, sessionTimeout)
            do {
                _ = try deadline.remaining()
            } catch {
                session.disconnect(timeout: .milliseconds(250))
                throw error
            }
            return session
        } catch {
            throw sshMapConnectError(error, target: target)
        }
    }

    private func openExecChannel(
        session: SSHGitSession,
        command: String,
        target: SshTarget,
        deadline: SSHOperationDeadline,
        options: RemoteOptions
    ) throws -> SSHGitChannel {
        do {
            let channelTimeout = try deadline.remaining()
            return try session.openExecChannel(command, timeout: channelTimeout)
        } catch {
            throw sshMapChannelError(
                error, activity: "open exec channel for `\(command)`", target: target)
        }
    }

    private func sendSegments(
        _ segments: [[UInt8]],
        channel: SSHGitChannel,
        target: SshTarget,
        deadline: SSHOperationDeadline,
        cancel: CancelToken
    ) throws {
        let chunkSize = 32 * 1024
        for data in segments where !data.isEmpty {
            var offset = 0
            while offset < data.count {
                try cancel.check()
                let end = min(offset + chunkSize, data.count)
                let chunk = Array(data[offset..<end])
                let sendTimeout = try deadline.remaining()
                do {
                    try channel.send(chunk, timeout: sendTimeout)
                } catch {
                    throw sshAttachStderr(
                        sshMapChannelError(error, activity: "send", target: target),
                        stderr: channel.stderrTailText)
                }
                offset = end
            }
        }
        try cancel.check()
        let eofTimeout = try deadline.remaining()
        do {
            try channel.sendEOF(timeout: eofTimeout)
        } catch {
            throw sshAttachStderr(
                sshMapChannelError(error, activity: "send EOF", target: target),
                stderr: channel.stderrTailText)
        }
    }

    private func nextEvent(
        channel: SSHGitChannel,
        target: SshTarget,
        deadline: SSHOperationDeadline,
        cancel: CancelToken
    ) throws -> SSHGitChannelEvent? {
        try cancel.check()
        let readTimeout = try deadline.remaining()
        do {
            return try channel.nextEvent(timeout: readTimeout)
        } catch {
            throw sshMapChannelError(error, activity: "read", target: target)
        }
    }

    private func readAdvertisement(
        channel: SSHGitChannel,
        program: String,
        target: SshTarget,
        deadline: SSHOperationDeadline,
        cancel: CancelToken
    ) throws -> RefAdvertisement {
        var decoder = AdvertisementStreamDecoder()
        var stderr = SSHStderrCollector()
        var exitStatus: UInt32?
        var exitSignal: String?
        do {
            readLoop: while !decoder.finished {
                guard let event = try nextEvent(
                    channel: channel, target: target, deadline: deadline, cancel: cancel)
                else {
                    let tail = sshEffectiveStderr(stderr, channel)
                    if let signal = exitSignal {
                        throw sshCommandExitError(
                            program: program, target: target, status: exitStatus,
                            signal: signal, stderr: tail)
                    }
                    if let status = exitStatus, status != 0 {
                        throw sshCommandExitError(
                            program: program, target: target, status: status,
                            signal: nil, stderr: tail)
                    }
                    throw sshAttachStderr(
                        GitError.object(
                            "SSH \(program) closed before ref advertisement completed"),
                        stderr: tail)
                }
                switch event {
                case .data(let data):
                    try decoder.feed(data)
                case .extendedData(let type, let data):
                    // RFC 4254 extended data type 1 is stderr; ignore other
                    // stream types so they never pollute diagnostics.
                    if type == 1 { stderr.append(data) }
                case .exitStatus(let status):
                    exitStatus = status
                case .exitSignal(let name, _, let message, _):
                    exitSignal = message.isEmpty ? name : "\(name): \(message)"
                case .eof:
                    break
                case .closed:
                    let tail = sshEffectiveStderr(stderr, channel)
                    if let signal = exitSignal {
                        throw sshCommandExitError(
                            program: program, target: target, status: exitStatus,
                            signal: signal, stderr: tail)
                    }
                    if let status = exitStatus, status != 0 {
                        throw sshCommandExitError(
                            program: program, target: target, status: status,
                            signal: nil, stderr: tail)
                    }
                    throw sshAttachStderr(
                        GitError.object(
                            "SSH \(program) closed before ref advertisement completed"),
                        stderr: tail)
                case .other:
                    break
                }
            }
        } catch {
            throw sshAttachStderr(
                error, stderr: sshEffectiveStderr(stderr, channel))
        }
        let tail = sshEffectiveStderr(stderr, channel)
        if let signal = exitSignal {
            throw sshCommandExitError(
                program: program, target: target, status: exitStatus,
                signal: signal, stderr: tail)
        }
        if let status = exitStatus, status != 0 {
            throw sshCommandExitError(
                program: program, target: target, status: status,
                signal: nil, stderr: tail)
        }
        return try decoder.finish()
    }

    private func readUploadPackResponse(
        channel: SSHGitChannel,
        target: SshTarget,
        deadline: SSHOperationDeadline,
        cancel: CancelToken,
        onProgress: @escaping (String) -> Void
    ) throws -> UploadPackResponse {
        let program = "git-upload-pack"
        var decoder = UploadPackStreamDecoder(cancel: cancel, onProgress: onProgress)
        var stderr = SSHStderrCollector()
        var exitStatus: UInt32?
        var exitSignal: String?
        do {
            readLoop: while true {
                guard let event = try nextEvent(
                    channel: channel, target: target, deadline: deadline, cancel: cancel)
                else { break readLoop }
                switch event {
                case .data(let data):
                    if !decoder.finished {
                        try decoder.feed(data)
                    }
                case .extendedData(let type, let data):
                    // RFC 4254 extended data type 1 is stderr; ignore other
                    // stream types so they never pollute diagnostics.
                    if type == 1 { stderr.append(data) }
                case .exitStatus(let status):
                    exitStatus = status
                case .exitSignal(let name, _, let message, _):
                    exitSignal = message.isEmpty ? name : "\(name): \(message)"
                case .eof:
                    break
                case .closed:
                    break readLoop
                case .other:
                    break
                }
            }
        } catch {
            throw sshAttachStderr(
                error, stderr: sshEffectiveStderr(stderr, channel))
        }
        let tail = sshEffectiveStderr(stderr, channel)
        if let signal = exitSignal {
            throw sshCommandExitError(
                program: program, target: target, status: exitStatus,
                signal: signal, stderr: tail)
        }
        guard let status = exitStatus else {
            throw sshCommandExitError(
                program: program, target: target, status: nil,
                signal: nil, stderr: tail)
        }
        if status != 0 {
            throw sshCommandExitError(
                program: program, target: target, status: status,
                signal: nil, stderr: tail)
        }
        do {
            return try decoder.finish()
        } catch {
            throw sshAttachStderr(error, stderr: tail)
        }
    }

    private func readReceivePackResponse(
        channel: SSHGitChannel,
        target: SshTarget,
        deadline: SSHOperationDeadline,
        cancel: CancelToken
    ) throws -> [UInt8] {
        let program = "git-receive-pack"
        var responseBytes: [UInt8] = []
        var stderr = SSHStderrCollector()
        var exitStatus: UInt32?
        var exitSignal: String?
        do {
            readLoop: while true {
                guard let event = try nextEvent(
                    channel: channel, target: target, deadline: deadline, cancel: cancel)
                else { break readLoop }
                switch event {
                case .data(let data):
                    guard responseBytes.count <= packMaxResponseBytes,
                          data.count <= packMaxResponseBytes - responseBytes.count else {
                        throw GitError.object(
                            "receive-pack response size exceeds the supported limit of \(packMaxResponseBytes) bytes")
                    }
                    responseBytes.append(contentsOf: data)
                case .extendedData(let type, let data):
                    // RFC 4254 extended data type 1 is stderr; ignore other
                    // stream types so they never pollute diagnostics.
                    if type == 1 { stderr.append(data) }
                case .exitStatus(let status):
                    exitStatus = status
                case .exitSignal(let name, _, let message, _):
                    exitSignal = message.isEmpty ? name : "\(name): \(message)"
                case .eof:
                    break
                case .closed:
                    break readLoop
                case .other:
                    break
                }
            }
        } catch {
            throw sshAttachStderr(
                error, stderr: sshEffectiveStderr(stderr, channel))
        }
        let tail = sshEffectiveStderr(stderr, channel)
        if let signal = exitSignal {
            throw sshCommandExitError(
                program: program, target: target, status: exitStatus,
                signal: signal, stderr: tail)
        }
        guard let status = exitStatus else {
            throw sshCommandExitError(
                program: program, target: target, status: nil,
                signal: nil, stderr: tail)
        }
        if status != 0 {
            throw sshCommandExitError(
                program: program, target: target, status: status,
                signal: nil, stderr: tail)
        }
        return responseBytes
    }

    // MARK: - GitRemoteTransport

    public func fetch(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> FetchOutcome {
        try options.cancel.check()
        let resolved = try resolveFetchRemote(repository: repository, remote: remote)
        let target = try resolveSSHGitTarget(resolved.url)
        let refspecs = try parseFetchRefspecs(resolved.refspecStrings)
        let provider = try requireProvider(options, target: target)
        let deadline = SSHOperationDeadline(timeout: timeout)

        let session = try connectSession(
            target: target, provider: provider, deadline: deadline, options: options)
        defer { session.disconnect(timeout: deadline.closeTimeout) }
        let command = sshGitCommand(program: "git-upload-pack", path: target.path)
        let channel = try openExecChannel(
            session: session, command: command, target: target,
            deadline: deadline, options: options)
        defer { channel.close(timeout: deadline.closeTimeout) }

        options.emit("handshake")
        try options.cancel.check()
        let advertisement = try readAdvertisement(
            channel: channel, program: "git-upload-pack", target: target,
            deadline: deadline, cancel: options.cancel)
        try options.cancel.check()
        let plan = try planFetchUpdates(
            repository: repository, advertisement: advertisement, refspecs: refspecs)

        var receivedPack = false
        if !plan.wants.isEmpty {
            options.emit("receiving pack")
            try options.cancel.check()
            let haves = collectFetchHaves(repository: repository)
            let request = try buildUploadPackRequest(
                wants: plan.wants,
                haves: haves,
                advertisedCapabilities: advertisement.capabilities)
            try sendSegments(
                [request], channel: channel, target: target,
                deadline: deadline, cancel: options.cancel)
            let response = try readUploadPackResponse(
                channel: channel, target: target, deadline: deadline,
                cancel: options.cancel
            ) { message in
                options.progress?.progress(ProgressEvent(phase: message))
            }
            try options.cancel.check()
            _ = try ingestPack(
                response.pack,
                into: repository.objectStore,
                cancel: options.cancel
            ) { event in
                options.progress?.progress(event)
            }
            receivedPack = true
        }

        try options.cancel.check()
        let updates = try applyFetchUpdates(
            repository: repository,
            planned: plan.updates,
            cancel: options.cancel,
            finalization: FetchFinalizationContext(
                remote: remote,
                resolvedURL: resolved.url,
                advertisement: advertisement,
                refspecs: refspecs))
        options.emit("done")
        return FetchOutcome(refs: updates, receivedPack: receivedPack)
    }

    public func pull(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> PullOutcome {
        try options.cancel.check()
        if repository.isBare {
            throw GitError.object("cannot pull into a bare repository")
        }
        _ = try fetch(repository: repository, remote: remote, options: options)
        try options.cancel.check()
        return try finishLocalPull(repository: repository, options: options)
    }

    public func push(
        repository: Repository,
        remote: RemoteRef,
        refspecs: [String],
        options: RemoteOptions
    ) throws -> PushOutcome {
        try options.cancel.check()
        let url = try resolveRemoteURL(repository: repository, remote: remote, forPush: true)
        let target = try resolveSSHGitTarget(url)
        let specs: [PushSpec]
        if refspecs.isEmpty {
            specs = [try defaultPushSpec(repo: repository)]
        } else {
            specs = try parsePushRefspecs(repo: repository, refspecs: refspecs)
        }
        for spec in specs {
            guard Repository.isValidRefFullName(spec.dst) else {
                throw GitError.invalidRefName(
                    "push destination \"\(spec.dst)\" is not a valid ref name")
            }
        }
        let provider = try requireProvider(options, target: target)
        let deadline = SSHOperationDeadline(timeout: timeout)

        let session = try connectSession(
            target: target, provider: provider, deadline: deadline, options: options)
        defer { session.disconnect(timeout: deadline.closeTimeout) }
        let command = sshGitCommand(program: "git-receive-pack", path: target.path)
        let channel = try openExecChannel(
            session: session, command: command, target: target,
            deadline: deadline, options: options)
        defer { channel.close(timeout: deadline.closeTimeout) }

        let zero = GitHash.zeroOid()
        options.emit("handshake")
        try options.cancel.check()
        let advertisement = try readAdvertisement(
            channel: channel, program: "git-receive-pack", target: target,
            deadline: deadline, cancel: options.cancel)
        try options.cancel.check()
        guard advertisement.capabilities.contains("report-status") else {
            throw GitError.object(
                "remote receive-pack does not advertise report-status capability")
        }
        let plan = try planSmartHTTPPush(
            repository: repository, specs: specs, advertisement: advertisement)
        let upToDateOutcomes = plan.upToDateUpdates.map {
            PushRefOutcome(refName: $0.dst, accepted: true, message: nil)
        }
        if plan.commandUpdates.isEmpty {
            if !plan.upToDateUpdates.isEmpty {
                options.emit("done")
            }
            return PushOutcome(
                unpackOk: true,
                refs: plan.localRejects + upToDateOutcomes,
                packBytes: 0)
        }

        let pack: [UInt8]
        if plan.commandUpdates.contains(where: { $0.new != nil }) {
            var prepared = try preparePushPack(
                repository: repository,
                updates: plan.commandUpdates,
                advertisedValues: Array(advertisement.refs.values),
                zero: zero,
                options: options)
            if prepared.isEmpty {
                options.emit("building pack")
                try options.cancel.check()
                prepared = try buildPack(
                    repo: repository, objects: [], cancel: options.cancel)
            }
            pack = prepared
        } else {
            try options.cancel.check()
            options.emit("counting objects")
            try options.cancel.check()
            pack = []
        }
        try options.cancel.check()
        options.emit("sending pack")
        try options.cancel.check()
        let frame = try buildReceivePackRequest(
            updates: plan.commandUpdates,
            capabilities: advertisement.capabilities)
        try sendSegments(
            [frame.body, pack], channel: channel, target: target,
            deadline: deadline, cancel: options.cancel)
        let responseBytes = try readReceivePackResponse(
            channel: channel, target: target, deadline: deadline, cancel: options.cancel)
        try options.cancel.check()
        guard !responseBytes.isEmpty else {
            throw GitError.object(
                "push failed: server returned no report-status (empty response)")
        }
        let report = try parseReceivePackReport(
            responseBytes,
            sideband: frame.sideband,
            cancel: options.cancel
        ) { message in
            options.progress?.progress(ProgressEvent(phase: message))
        }
        try options.cancel.check()
        let serverRefs = try pushReportOutcomes(
            updates: plan.commandUpdates,
            report: report)
        options.emit("done")
        return PushOutcome(
            unpackOk: report.unpackOk,
            refs: plan.localRejects + serverRefs + upToDateOutcomes,
            packBytes: UInt64(pack.count))
    }
}

/// Public alias matching the `GitSSH...` naming used by some callers.
public typealias GitSSHRemoteTransport = SSHRemoteTransport
