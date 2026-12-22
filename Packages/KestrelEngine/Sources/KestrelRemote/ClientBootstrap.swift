// Daemon bootstrap: start command, remote path/home validation, and the
// SSH-driven detect/upload/ensure flow with per-step deadlines.
// Ported from core/crates/remote/src/client/bootstrap.rs.
import Foundation
import KestrelRemoteProto

/// Default per-step deadline for daemon bootstrap.
public let defaultBootstrapCommandTimeout: Duration = .seconds(60)

/// Where the daemon binary lives on the host and how it is started.
public struct BootstrapConfig: Equatable, Sendable {
    /// Absolute remote directory holding `bin/kestrel-remote`; `nil`
    /// resolves `$HOME/.kestrel` over SSH.
    public var remoteDir: String?
    /// Project roots passed to the daemon as `--root <dir>` flags.
    public var roots: [String]
    /// Deadline applied to each bootstrap step (zero disables).
    public var commandTimeout: Duration
    /// Optional shared-secret daemon token sent in the Hello handshake
    /// (`--require-token` daemons); `nil` omits the field.
    public var authToken: String?

    public init(
        remoteDir: String? = nil,
        roots: [String] = [],
        commandTimeout: Duration = defaultBootstrapCommandTimeout,
        authToken: String? = nil
    ) {
        self.remoteDir = remoteDir
        self.roots = roots
        self.commandTimeout = commandTimeout
        self.authToken = authToken
    }

    public static let `default` = BootstrapConfig()
}

/// Validates `$HOME` reported by the host: trims trailing newlines and
/// requires a non-empty absolute path with no whitespace or quotes.
public func validateRemoteHome(_ output: String) throws -> String {
    var home = output
    while home.hasSuffix("\n") { home.removeLast() }
    let valid = home.hasPrefix("/")
        && !home.isEmpty
        && !home.contains(where: { $0.isWhitespace })
        && !home.contains("'")
        && !home.contains("\"")
    guard valid else {
        throw RemoteClientError.invalidRemoteHome(home)
    }
    return home
}

/// Full remote path of the daemon binary
/// (`<remote_dir>/bin/kestrel-remote`), resolving `$HOME/.kestrel` when
/// `remoteDir` is nil.
public func remoteDaemonPath(remoteDir: String?, home: String) -> String {
    let rawDir: String
    if let remoteDir {
        rawDir = remoteDir
    } else {
        rawDir = home + "/.kestrel"
    }
    var dir = rawDir
    while dir.hasSuffix("/") { dir.removeLast() }
    return "\(dir)/bin/kestrel-remote"
}

/// The remote command line that starts the daemon:
/// `<bin> --stdio [--root <dir>]...`, every word shell-quoted.
public func daemonStartCommand(path: String, roots: [String]) -> String {
    var cmd = "\(shellQuote(path)) --stdio"
    for root in roots {
        cmd += " --root "
        cmd += shellQuote(root)
    }
    return cmd
}

/// Result of a successful `ensureDaemon`: the framed daemon channel plus
/// what was learned about the host.
public struct BootstrappedDaemon {
    /// Detected host OS/architecture.
    public var hostInfo: HostInfo
    /// Version string reported by the daemon in its `Pong`.
    public var daemonVersion: String
    /// Capabilities negotiated with the daemon for this session.
    public var capabilities: Capabilities
    /// Framed duplex channel to the running daemon.
    public var channel: DaemonChannel

    public init(
        hostInfo: HostInfo, daemonVersion: String, capabilities: Capabilities,
        channel: DaemonChannel
    ) {
        self.hostInfo = hostInfo
        self.daemonVersion = daemonVersion
        self.capabilities = capabilities
        self.channel = channel
    }
}

private func durationSeconds(_ duration: Duration) -> TimeInterval {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

private final class StepResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Runs one bootstrap step under its deadline, returning `timeout` when the
/// host stalls (a zero timeout disables the bound).
private func bootstrapStep<T>(
    _ timeout: Duration, _ body: @escaping () throws -> T
) throws -> T {
    if timeout <= .zero {
        return try body()
    }
    let box = StepResultBox<T>()
    let semaphore = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        do {
            box.result = .success(try body())
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    let seconds = durationSeconds(timeout)
    guard semaphore.wait(timeout: .now() + seconds) == .success else {
        throw RemoteClientError.timeout
    }
    guard let result = box.result else {
        throw RemoteClientError.timeout
    }
    return try result.get()
}

/// Detects the host OS/architecture via `uname -sm`.
public func detectHost(_ connection: RemoteSshSession) throws -> HostInfo {
    let output = try connection.execCheckedCommand("uname -sm", limits: .default)
    return try HostInfo.parseUnameSm(output.stdoutStr)
}

private func remoteHome(_ connection: RemoteSshSession) throws -> String {
    let output = try connection.execCheckedCommand("printf %s \"$HOME\"", limits: .default)
    return try validateRemoteHome(output.stdoutStr)
}

/// Full remote path of the daemon binary for `config`.
public func daemonPath(_ connection: RemoteSshSession, _ config: BootstrapConfig) throws
    -> String
{
    let dir: String
    if let remoteDir = config.remoteDir {
        dir = remoteDir
    } else {
        dir = try remoteHome(connection) + "/.kestrel"
    }
    var trimmed = dir
    while trimmed.hasSuffix("/") { trimmed.removeLast() }
    return "\(trimmed)/bin/kestrel-remote"
}

/// Installed daemon version at `path`, or `nil` when missing/unreadable
/// (any non-zero exit or exec failure).
private func installedVersion(_ connection: RemoteSshSession, path: String) -> String? {
    let command = "\(shellQuote(path)) --version"
    guard let output = try? connection.execCommand(command, limits: .default),
        output.status == 0
    else { return nil }
    return parseDaemonVersion(output.stdoutStr)
}

/// Ensures the matching `kestrel-remote` is installed on the host and starts
/// it, returning the framed channel after a successful Hello/Pong handshake.
public func ensureDaemon(
    connection: RemoteSshSession,
    binaries: [DaemonBinary],
    config: BootstrapConfig = .default
) throws -> BootstrappedDaemon {
    let timeout = config.commandTimeout
    let hostInfo = try bootstrapStep(timeout) { try detectHost(connection) }
    let binary = try selectDaemonBinary(host: hostInfo, candidates: binaries)
    let path = try bootstrapStep(timeout) { try daemonPath(connection, config) }

    let installed = try bootstrapStep(timeout) {
        installedVersion(connection, path: path)
    }
    if needsUpgrade(installed: installed, desired: binary.version) {
        try bootstrapStep(timeout) {
            try connection.uploadFile(path, bytes: binary.bytes, limits: .default)
        }
    }

    let startCommand = daemonStartCommand(path: path, roots: config.roots)
    let transport = try bootstrapStep(timeout) {
        try connection.openExecTransport(startCommand, timeout: timeout)
    }
    let channel = DaemonChannel(transport: transport)
    let handshake = try bootstrapStep(timeout) {
        try channel.hello(
            id: 1, capabilities: .all(), authToken: config.authToken, timeout: timeout)
    }
    if handshake.protocolMajor != protocolVersion {
        throw RemoteClientError.protocolMismatch(
            expected: protocolVersion, got: handshake.protocolMajor)
    }
    return BootstrappedDaemon(
        hostInfo: hostInfo,
        daemonVersion: handshake.version,
        capabilities: handshake.capabilities,
        channel: channel)
}
