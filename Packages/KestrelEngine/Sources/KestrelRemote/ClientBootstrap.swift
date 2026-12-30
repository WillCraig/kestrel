// Daemon start command and remote path/home validation pure helpers.
// Ported from core/crates/remote/src/client/bootstrap.rs.
import Foundation

/// Default per-step deadline for daemon bootstrap.
public let defaultBootstrapCommandTimeout: Duration = .seconds(60)

/// Where the daemon binary lives on the host and how it is started.
public struct BootstrapConfig: Equatable, Sendable {
    /// Absolute remote directory holding `bin/kestrel-remote`; `nil`
    /// resolves `$HOME/.kestrel`.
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
