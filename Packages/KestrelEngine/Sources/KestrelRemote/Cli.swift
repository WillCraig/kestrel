// Command-line parsing for the `kestrel-remote` daemon binary.
// Ported from core/crates/remote/src/cli.rs.
import Foundation

/// One-line usage shown on stderr for bad invocations.
public let cliUsage =
    "usage: kestrel-remote --version | --stdio [--root <dir>]... [--require-token] | --help"

/// Full `--help` text (stdout, exit 0).
public let cliHelp = """
kestrel-remote — Kestrel remote daemon (builds, runs, terminals on this host)

USAGE:
    kestrel-remote --version
    kestrel-remote --stdio [--root <dir>]... [--require-token]
    kestrel-remote --help

OPTIONS:
    --version        Print `kestrel-remote <version>` and exit. The iPad
                     client compares this against the version shipped in
                     the app (the XCFramework engine build) before
                     uploading or reusing the binary on this host.
    --stdio          Serve framed protocol-v1 requests on stdin/stdout
                     until EOF. This is the mode the SSH client launches;
                     stdout carries the wire protocol, diagnostics go to
                     stderr.
    --root <dir>     Restrict the daemon to a project root (repeatable).
                     Exec/PtyOpen cwd and Fs/Search paths must resolve
                     inside a root or the request is refused with Error
                     code `forbidden` and nothing runs. Relative paths
                     resolve against the first root; a missing cwd means
                     the first root. Roots must exist and be directories
                     at startup (a leading ~/ expands to $HOME); symlinks
                     are resolved before the check. With no --root,
                     process cwds are unrestricted (the daemon runs as
                     the SSH user) and Fs/Search are confined to the
                     working directory; a warning says so at startup.
    --root=<dir>     Same as --root <dir>.
    --require-token  Require the shared-secret daemon token in the
                     client's Hello handshake before any capability
                     is granted; a missing or wrong token is refused
                     with `forbidden` and the session closes. The
                     token is read from the KESTREL_REMOTE_TOKEN
                     environment variable (never from argv, which is
                     world-visible in `ps`). Startup fails with exit
                     code 2 when the variable is missing, empty, or
                     shorter than 16 characters, and warns when it is
                     shorter than 32. The token is a bearer secret,
                     not encryption: over a plaintext carrier it
                     stops unauthenticated access but can be read
                     and replayed by anyone on the path.
    -h, --help       Print this help and exit 0.

EXIT CODES:
    0   --version/--help printed, or --stdio reached EOF cleanly.
    2   Usage or configuration error (bad flags, missing/invalid roots);
        the reason is printed on stderr.

"""

/// What the daemon binary should do, as decided by `parseArgs`.
public enum CliMode: Equatable, Sendable {
    /// Print `kestrel-remote <VERSION>` and exit.
    case version
    /// Print `cliHelp` and exit.
    case help
    /// Serve `--stdio`, restricted to `roots` (empty = unrestricted mode).
    case serve(roots: [String], requireToken: Bool)
}

/// A bad command line. `description` is the stderr diagnostic (the binary
/// appends `cliUsage`).
public struct CliError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

private func cliErr(_ message: String) -> CliError { CliError(message) }

/// Parses daemon arguments (excluding argv[0]) into a `CliMode`.
///
/// `--help`/`-h` wins when reached; `--version`/`-V` must stand alone;
/// `--root` requires `--stdio`; anything unrecognized is an error.
public func parseArgs(_ args: [String]) -> Result<CliMode, CliError> {
    var version = false
    var stdio = false
    var requireToken = false
    var roots: [String] = []

    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h":
            return .success(.help)
        case "--version", "-V":
            version = true
        case "--stdio":
            stdio = true
        case "--require-token":
            requireToken = true
        case "--root":
            if i + 1 < args.count && !args[i + 1].hasPrefix("--") {
                roots.append(args[i + 1])
                i += 1
            } else {
                return .failure(cliErr("missing value for --root (expected a directory)"))
            }
        default:
            if arg.hasPrefix("--root=") {
                let value = String(arg.dropFirst("--root=".count))
                if value.isEmpty {
                    return .failure(cliErr("missing value for --root= (expected a directory)"))
                }
                roots.append(value)
            } else if arg.hasPrefix("-") {
                return .failure(cliErr("unknown flag \"\(arg)\""))
            } else {
                return .failure(cliErr("unexpected argument \"\(arg)\""))
            }
        }
        i += 1
    }

    if version && (stdio || !roots.isEmpty || requireToken) {
        return .failure(
            cliErr("--version cannot be combined with --stdio/--root/--require-token"))
    }
    if version { return .success(.version) }
    if !stdio {
        if !roots.isEmpty {
            return .failure(cliErr("--root requires --stdio"))
        }
        if requireToken {
            return .failure(cliErr("--require-token requires --stdio"))
        }
        return .failure(cliErr("no mode given (expected --version or --stdio)"))
    }
    return .success(.serve(roots: roots, requireToken: requireToken))
}
