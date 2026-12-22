// SSH transport integration: SshConnection wrapper, DaemonChannel framed
// duplex channel over SSH, host-key verifier bridge, and backoff connect
// loop. The pure halves live in ClientChannel.swift / ClientTransport.swift;
// the SSH-2 protocol itself lives in KestrelSSH.
import Foundation
import Darwin
import KestrelRemoteProto
import KestrelSSH

/// Maps an SSH transport error onto the client-facing error taxonomy.
public func mapSSHError(_ error: SSHError) -> RemoteClientError {
    switch error {
    case .io(let message): return .io(message)
    case .unreachable(let message): return .io(message)
    case .protocolError(let message): return .ssh(message)
    case .cryptoError(let message): return .ssh(message)
    case .authFailed: return .authFailed
    case .hostKeyRejected(let fingerprint): return .hostKeyRejected(fingerprint: fingerprint)
    case .hostKeyChanged(let fingerprint, let line):
        return .hostKeyChanged(fingerprint: fingerprint, line: line)
    case .knownHosts(let message): return .knownHosts(message)
    case .timeout: return .timeout
    case .deadlineExceeded(let operation, let timeout):
        return .deadlineExceeded(operation: operation, timeout: timeout)
    case .outputTooLarge(let command, let stream, let limit):
        return .outputTooLarge(command: command, stream: stream, limit: limit)
    case .invalidArgument(let message): return .invalidArgument(message)
    case .closed: return .closed
    case .channelOpenFailed(let reason, let description):
        return .ssh("channel open failed (reason \(reason)): \(description)")
    case .channelRequestFailed(let request):
        return .ssh("channel request `\(request)` failed")
    case .remoteCommand(let command, let status, let stderr):
        return .remoteCommand(command: command, status: status, stderr: stderr)
    case .unsupportedAlgorithm(let algorithm):
        return .ssh("unsupported algorithm: \(algorithm)")
    }
}

/// Adapts a KestrelRemote `HostKeyVerifier` to the `KestrelSSH` verifier
/// protocol used by `KestrelSSH.ConnectionConfig`.
public struct SSHHostKeyVerifierBridge: KestrelSSH.HostKeyVerifier {
    private let verifier: any HostKeyVerifier

    public init(_ verifier: any HostKeyVerifier) {
        self.verifier = verifier
    }

    public func verify(host: String, port: UInt16, key: KestrelSSH.SSHHostKey) throws -> Bool {
        let remoteKey = RemoteHostKey(algorithm: key.algorithm, blob: key.canonicalBlob)
        do {
            return try verifier.verify(host: host, port: port, key: remoteKey)
        } catch let error as RemoteClientError {
            switch error {
            case .hostKeyChanged(let fingerprint, let line):
                throw SSHError.hostKeyChanged(fingerprint: fingerprint, line: line)
            case .knownHosts(let message):
                throw SSHError.knownHosts(message)
            default:
                throw SSHError.io(error.description)
            }
        }
    }
}

/// Builds a `KestrelSSH.ConnectionConfig` from KestrelRemote's host-key
/// verifier and defaults (15 s connect timeout, 120 s host-key prompt).
public func makeSSHConnectionConfig(
    host: String,
    port: UInt16 = defaultRemotePort,
    username: String,
    identity: KestrelSSH.Identity,
    verifier: any HostKeyVerifier,
    connectTimeout: Duration = defaultConnectTimeout,
    hostKeyPromptTimeout: Duration = .seconds(120)
) -> KestrelSSH.ConnectionConfig {
    var config = KestrelSSH.ConnectionConfig(
        host: host, username: username, identity: identity,
        verifier: SSHHostKeyVerifierBridge(verifier))
    config.port = port
    config.connectTimeout = connectTimeout
    config.hostKeyPromptTimeout = hostKeyPromptTimeout
    return config
}

// MARK: - Byte channel transport seam

/// The byte/event channel a `DaemonChannel` speaks over. `SSHChannelTransport`
/// wraps a real SSH session channel; tests provide an in-memory fake.
public protocol DaemonChannelTransport: AnyObject {
    func sendData(_ bytes: [UInt8], timeout: Duration) throws
    func nextEvent(timeout: Duration) throws -> SSHChannelEvent?
    func closeChannel(timeout: Duration)
}

/// Adapts an `SSHChannel` to `DaemonChannelTransport`.
public final class SSHChannelTransport: DaemonChannelTransport, @unchecked Sendable {
    public let channel: SSHChannel

    public init(channel: SSHChannel) {
        self.channel = channel
    }

    public func sendData(_ bytes: [UInt8], timeout: Duration) throws {
        if timeout <= .zero {
            try channel.send(bytes)
        } else {
            try channel.send(bytes, timeout: timeout)
        }
    }

    public func nextEvent(timeout: Duration) throws -> SSHChannelEvent? {
        if timeout <= .zero {
            return try channel.nextEvent()
        }
        return try channel.nextEvent(timeout: timeout)
    }

    public func closeChannel(timeout: Duration) {
        channel.close(timeout: timeout <= .zero ? SSHDefaults.closeTimeout : timeout)
    }
}

// MARK: - DaemonChannel

/// Framed duplex channel to the `kestrel-remote --stdio` daemon, speaking
/// length-prefixed protocol v1/v2 JSON frames over any `DaemonChannelTransport`.
public final class DaemonChannel: @unchecked Sendable {
    /// Bound on daemon stderr retained for diagnostics (16 KiB tail).
    public static let maxDiagnosticStderr = 16 * 1024
    /// Default best-effort teardown deadline.
    public static let defaultCloseTimeout: Duration = .seconds(5)

    private let transport: DaemonChannelTransport
    private let sendLock = NSLock()
    private let stateLock = NSLock()
    private let receiveLock = NSLock()
    private var frames = FrameStream()
    private var stderr = DiagnosticStderr(maxBytes: DaemonChannel.maxDiagnosticStderr)
    private var exitStatusValue: UInt32?

    public init(transport: DaemonChannelTransport) {
        self.transport = transport
    }

    private func seconds(_ duration: Duration) -> TimeInterval {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private func mapChannelError(_ error: Error, operation: String, timeout: Duration) -> RemoteClientError {
        if let client = error as? RemoteClientError { return client }
        if let ssh = error as? SSHError {
            switch ssh {
            case .timeout:
                if timeout > .zero {
                    return .deadlineExceeded(operation: operation, timeout: timeout)
                }
                return .timeout
            case .deadlineExceeded:
                return .deadlineExceeded(operation: operation, timeout: timeout)
            default:
                return mapSSHError(ssh)
            }
        }
        return .ssh("\(error)")
    }

    /// Sends one framed request, optionally under a deadline (`.zero`
    /// disables it).
    public func send(_ req: Request, timeout: Duration = .zero) throws {
        let bytes = try frameRequest(req)
        sendLock.lock()
        defer { sendLock.unlock() }
        do {
            try transport.sendData(bytes, timeout: timeout)
        } catch {
            throw mapChannelError(error, operation: "DaemonChannel::send", timeout: timeout)
        }
    }

    /// Daemon stderr captured so far (bounded 16 KiB tail).
    public var stderrSoFar: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stderr.text
    }

    /// Exit status reported when the daemon channel closed, if any.
    public var exitStatus: UInt32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return exitStatusValue
    }

    private func closedError() -> RemoteClientError {
        stateLock.lock()
        let status = exitStatusValue
        let text = stderr.text
        stateLock.unlock()
        if status != nil || !text.isEmpty {
            return .remoteCommand(
                command: "kestrel-remote --stdio", status: status, stderr: text)
        }
        return .closed
    }

    /// Awaits the next framed response; returns `nil` when the daemon closes
    /// the channel. Daemon stderr and exit status are retained as diagnostics.
    public func recv(timeout: Duration = .zero) throws -> Response? {
        let deadline: Date? = timeout > .zero ? Date(timeIntervalSinceNow: seconds(timeout)) : nil
        return try recv(deadline: deadline, timeout: timeout)
    }

    private func recv(deadline: Date?, timeout: Duration) throws -> Response? {
        receiveLock.lock()
        defer { receiveLock.unlock() }
        while true {
            stateLock.lock()
            do {
                let response: Response? = try frames.nextMessage()
                if let response {
                    stateLock.unlock()
                    return response
                }
            } catch let error as RemoteClientError {
                stateLock.unlock()
                throw error
            } catch {
                stateLock.unlock()
                throw RemoteClientError.protocol(.json(String(describing: error)))
            }
            stateLock.unlock()

            var eventTimeout: Duration = .zero
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    throw RemoteClientError.deadlineExceeded(
                        operation: "DaemonChannel::recv", timeout: timeout)
                }
                eventTimeout = .nanoseconds(Int64(remaining * 1_000_000_000.0))
            }
            let event: SSHChannelEvent?
            do {
                event = try transport.nextEvent(timeout: eventTimeout)
            } catch {
                throw mapChannelError(error, operation: "DaemonChannel::recv", timeout: timeout)
            }
            guard let event else { return nil }
            switch event {
            case .data(let data):
                stateLock.lock()
                frames.push(data)
                stateLock.unlock()
            case .extendedData(_, let data):
                stateLock.lock()
                stderr.append(data)
                stateLock.unlock()
            case .exitStatus(let status):
                stateLock.lock()
                exitStatusValue = status
                stateLock.unlock()
            case .closed:
                return nil
            default:
                break
            }
        }
    }

    /// Sends `req` and awaits the first response under an optional deadline
    /// covering both legs (`.zero` disables it).
    public func call(_ req: Request, timeout: Duration = .zero) throws -> Response {
        let deadline: Date? = timeout > .zero ? Date(timeIntervalSinceNow: seconds(timeout)) : nil
        try send(req, timeout: timeout)
        if let deadline, deadline.timeIntervalSinceNow <= 0 {
            throw RemoteClientError.deadlineExceeded(
                operation: "DaemonChannel::recv", timeout: timeout)
        }
        if let response = try recv(deadline: deadline, timeout: timeout) {
            return response
        }
        throw closedError()
    }

    /// Performs the protocol Hello handshake and returns the negotiated
    /// `(protocol, daemonVersion, capabilities)` from the Pong.
    public func hello(
        id: UInt64, capabilities: Capabilities, authToken: String? = nil,
        timeout: Duration = .zero
    ) throws -> (protocolMajor: UInt32, version: String, capabilities: Capabilities) {
        let req = Request.hello(
            id: id, protocol: protocolVersion, version: remoteVersion,
            capabilities: capabilities, authToken: authToken)
        let response = try call(req, timeout: timeout)
        switch response {
        case .pong(_, let protocolMajor, let version, let capabilities):
            return (protocolMajor, version, capabilities)
        case .error(_, _, let message):
            throw RemoteClientError.remoteError(message)
        default:
            throw RemoteClientError.remoteCommand(
                command: "kestrel-remote --stdio (hello)", status: nil,
                stderr: "unexpected response: \(response)")
        }
    }

    /// Sends EOF and closes the channel (best effort), bounded by `timeout`.
    public func close(timeout: Duration = DaemonChannel.defaultCloseTimeout) {
        transport.closeChannel(timeout: timeout)
    }
}

// MARK: - SSH client connection facade

/// The operations bootstrap and other client code need from an SSH session.
/// `SshClientConnection` implements this over `KestrelSSH.SshConnection`;
/// tests can substitute a scripted fake.
public protocol RemoteSshSession: AnyObject {
    func execCommand(_ command: String, limits: ExecLimits) throws -> CommandOutput
    func execCheckedCommand(_ command: String, limits: ExecLimits) throws -> CommandOutput
    func uploadFile(_ remotePath: String, bytes: [UInt8], limits: ExecLimits) throws
    func openExecTransport(_ command: String, timeout: Duration) throws -> DaemonChannelTransport
    func disconnectTransport(timeout: Duration)
}

/// An authenticated SSH connection to one host, with errors mapped to
/// `RemoteClientError` and output mapped to KestrelRemote's `CommandOutput`.
public final class SshClientConnection: RemoteSshSession, @unchecked Sendable {
    private let connection: KestrelSSH.SshConnection

    init(connection: KestrelSSH.SshConnection) {
        self.connection = connection
    }

    /// Connects and authenticates according to `config` (the single deadline
    /// covers TCP, handshake and public-key authentication).
    public static func connect(_ config: KestrelSSH.ConnectionConfig) async throws
        -> SshClientConnection
    {
        do {
            let connection = try await KestrelSSH.SshConnection.connect(config)
            return SshClientConnection(connection: connection)
        } catch let error as SSHError {
            throw mapSSHError(error)
        } catch {
            throw RemoteClientError.io("\(error)")
        }
    }

    public static func connectSync(_ config: KestrelSSH.ConnectionConfig) throws
        -> SshClientConnection
    {
        do {
            let connection = try KestrelSSH.SshConnection.connectSync(config)
            return SshClientConnection(connection: connection)
        } catch let error as SSHError {
            throw mapSSHError(error)
        } catch {
            throw RemoteClientError.io("\(error)")
        }
    }

    private func sshLimits(_ limits: ExecLimits) -> KestrelSSH.ExecLimits {
        KestrelSSH.ExecLimits(
            maxStdoutBytes: limits.maxStdoutBytes,
            maxStderrBytes: limits.maxStderrBytes,
            timeout: limits.timeout)
    }

    private func mapOutput(_ output: KestrelSSH.CommandOutput) -> CommandOutput {
        CommandOutput(status: output.status, stdout: output.stdout, stderr: output.stderr)
    }

    private func wrap<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as SSHError {
            throw mapSSHError(error)
        } catch let error as RemoteClientError {
            throw error
        } catch {
            throw RemoteClientError.io("\(error)")
        }
    }

    public func execSync(_ command: String, limits: ExecLimits = .default) throws -> CommandOutput {
        try wrap {
            mapOutput(try connection.execSync(command, limits: sshLimits(limits)))
        }
    }

    public func exec(_ command: String, limits: ExecLimits = .default) async throws -> CommandOutput {
        try wrap {
            mapOutput(try connection.execSync(command, limits: sshLimits(limits)))
        }
    }

    public func execCheckedSync(_ command: String, limits: ExecLimits = .default) throws
        -> CommandOutput
    {
        let output = try execSync(command, limits: limits)
        if output.status == 0 { return output }
        throw RemoteClientError.remoteCommand(
            command: command, status: output.status, stderr: output.stderrStr)
    }

    public func execChecked(_ command: String, limits: ExecLimits = .default) async throws
        -> CommandOutput
    {
        try execCheckedSync(command, limits: limits)
    }

    public func uploadSync(
        _ remotePath: String, bytes: [UInt8], limits: ExecLimits = .default
    ) throws {
        try wrap {
            try connection.uploadSync(remotePath, bytes: bytes, limits: sshLimits(limits))
        }
    }

    public func upload(
        _ remotePath: String, bytes: [UInt8], limits: ExecLimits = .default
    ) async throws {
        try uploadSync(remotePath, bytes: bytes, limits: limits)
    }

    public func openExecChannelSync(_ command: String, timeout: Duration = .zero) throws
        -> SSHChannelTransport
    {
        try wrap {
            let channel = try connection.openExecChannelSync(command, timeout: timeout)
            return SSHChannelTransport(channel: channel)
        }
    }

    public func openExecChannel(_ command: String, timeout: Duration = .zero) async throws
        -> SSHChannelTransport
    {
        try openExecChannelSync(command, timeout: timeout)
    }

    public func openSessionSync(timeout: Duration = .zero) throws -> SSHChannel {
        try wrap {
            try connection.openSessionSync(timeout: timeout)
        }
    }

    public func openSession(timeout: Duration = .zero) async throws -> SSHChannel {
        try openSessionSync(timeout: timeout)
    }

    public func disconnectSync(timeout: Duration = SSHDefaults.closeTimeout) {
        connection.disconnectSync(timeout: timeout)
    }

    public func disconnect(timeout: Duration = SSHDefaults.closeTimeout) async {
        connection.disconnectSync(timeout: timeout)
    }

    // RemoteSshSession
    public func execCommand(_ command: String, limits: ExecLimits) throws -> CommandOutput {
        try execSync(command, limits: limits)
    }

    public func execCheckedCommand(_ command: String, limits: ExecLimits) throws -> CommandOutput {
        try execCheckedSync(command, limits: limits)
    }

    public func uploadFile(_ remotePath: String, bytes: [UInt8], limits: ExecLimits) throws {
        try uploadSync(remotePath, bytes: bytes, limits: limits)
    }

    public func openExecTransport(_ command: String, timeout: Duration) throws
        -> DaemonChannelTransport
    {
        try openExecChannelSync(command, timeout: timeout)
    }

    public func disconnectTransport(timeout: Duration) {
        disconnectSync(timeout: timeout)
    }
}

/// Retry helper: exponential backoff with jitter. Permanent failures
/// (changed/rejected host key, rejected auth) fail fast; zero attempts is
/// an invalid argument.
func retryWithBackoff<T>(
    policy: BackoffPolicy,
    maxAttempts: UInt32,
    connect: () async throws -> T
) async throws -> T {
    if maxAttempts == 0 {
        throw RemoteClientError.invalidArgument(
            "connect_with_backoff: max_attempts must be at least 1")
    }
    let now = Date().timeIntervalSince1970
    let seed =
        UInt64(bitPattern: Int64(now * 1_000_000_000))
        ^ (UInt64(getpid()) << 32)
    var backoff = Backoff(policy: policy, seed: seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed)
    var attempt: UInt32 = 0
    while true {
        attempt += 1
        do {
            return try await connect()
        } catch let error as RemoteClientError {
            if attempt >= maxAttempts || isPermanentFailure(error) {
                throw error
            }
            let delay = backoff.nextDelay()
            let components = delay.components
            let nanoseconds =
                components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(nanoseconds))
            }
        }
    }
}

/// Connects with retries (exponential backoff with jitter). Permanent
/// failures (changed/rejected host key, rejected auth) fail fast; zero
/// `maxAttempts` is an invalid argument.
public func connectWithBackoff(
    config: KestrelSSH.ConnectionConfig,
    policy: BackoffPolicy = .default,
    maxAttempts: UInt32
) async throws -> SshClientConnection {
    try await retryWithBackoff(policy: policy, maxAttempts: maxAttempts) {
        try await SshClientConnection.connect(config)
    }
}
