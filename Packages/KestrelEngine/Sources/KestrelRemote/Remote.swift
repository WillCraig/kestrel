// kestrel-remote daemon stateless request contract: version, token floor,
// constant-time comparison, stateless Hello/Cancel/roots gate.
// Ported from core/crates/remote/src/lib.rs.
import Foundation
import KestrelRemoteProto

/// Daemon version reported in `Pong` and compared by the client bootstrap.
public let remoteVersion = "0.1.0"

/// Environment variable carrying the shared-secret daemon token for
/// `--require-token`. The secret comes from the environment, never argv.
public let remoteTokenEnv = "KESTREL_REMOTE_TOKEN"

/// Shortest token `--require-token` accepts at startup; shorter values are
/// a configuration error (exit 2).
public let minTokenLen = 16

/// Token length below which startup warns (but still serves).
public let recommendedTokenLen = 32

/// Reads the daemon token from `remoteTokenEnv` (`nil` when unset).
public func tokenFromEnv(
    _ env: [String: String] = ProcessInfo.processInfo.environment
) -> String? {
    env[remoteTokenEnv]
}

/// Why a `--require-token` startup was refused (never echoes the secret).
public struct RemoteTokenError: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Resolves the effective required token for a `--require-token` startup:
/// `.success(nil)` when the flag is off, `.success(token)` when required
/// and valid, and `.failure(reason)` — never echoing the token — when
/// required but the env value is missing, empty, or too short.
public func checkRequiredToken(
    requireToken: Bool,
    envToken: String?
) -> Result<String?, RemoteTokenError> {
    if !requireToken {
        return .success(nil)
    }
    guard let token = envToken else {
        return .failure(RemoteTokenError(
            "--require-token given but \(remoteTokenEnv) is not set "
                + "(set it to the shared-secret daemon token first)"))
    }
    if token.isEmpty {
        return .failure(RemoteTokenError(
            "--require-token given but \(remoteTokenEnv) is empty "
                + "(set it to the shared-secret daemon token)"))
    }
    let length = token.utf8.count
    if length < minTokenLen {
        return .failure(RemoteTokenError(
            "--require-token given but \(remoteTokenEnv) is \(length) characters; "
                + "at least \(minTokenLen) are required"))
    }
    return .success(token)
}

/// Constant-time token comparison: true iff `provided` is non-nil and
/// byte-identical to `expected`. The loop runs over the longer input and
/// folds the length difference into the accumulator.
public func tokenMatches(provided: String?, expected: String) -> Bool {
    guard let provided else { return false }
    let a = Array(provided.utf8)
    let b = Array(expected.utf8)
    var diff = a.count ^ b.count
    let total = max(a.count, b.count)
    for i in 0..<total {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        diff |= Int(x ^ y)
    }
    return diff == 0
}

/// Handles one request without root restriction. Equivalent to
/// `handleWithRoots(req, roots: nil)`.
public func handle(_ req: Request) -> [Response] {
    handleWithRoots(req, roots: nil)
}

/// Handles one request, optionally restricted to daemon `roots`.
///
/// The stateless contract implements `Hello` (protocol negotiation and
/// capability intersection), `Cancel` (acked), and the roots gate for
/// path-bearing requests. Stateful operations (`Exec`, `Pty*`, `Lsp*`,
/// `Fs*`, `Search`) answer `ErrorCode.notImplemented` here; the daemon
/// binary intercepts them for ExecManager/PtyManager/LspManager/DaemonFs
/// before this fallback (pending slices).
public func handleWithRoots(_ req: Request, roots: RootSet?) -> [Response] {
    if let roots, let forbidden = forbiddenResponse(req, roots: roots) {
        return [forbidden]
    }
    switch req {
    case .hello(let id, let `protocol`, _, let capabilities, _):
        switch negotiateProtocol(`protocol`) {
        case .success(let negotiated):
            var caps = negotiateCapabilities(capabilities, Capabilities.all())
            if negotiated < 2 {
                caps.fsMutate = false
            }
            return [
                .pong(
                    id: id,
                    protocol: negotiated,
                    version: remoteVersion,
                    capabilities: caps)
            ]
        case .failure(let error):
            return [
                .error(
                    id: id,
                    code: error.errorCode,
                    message: error.description)
            ]
        }
    case .cancel(let id, _):
        return [.ack(id: id)]
    default:
        return [
            .error(id: req.id, code: .notImplemented, message: "not implemented yet")
        ]
    }
}

/// The terminal `ErrorCode.forbidden` response for `req` when the path it
/// would touch resolves outside `roots`, or `nil` when it may proceed.
public func forbiddenResponse(_ req: Request, roots: RootSet) -> Response? {
    gatedPathForbidden(req, roots: roots).map { forbidden in
        .error(
            id: req.id,
            code: .forbidden,
            message: forbidden.description)
    }
}

/// The root-containment check for one request: the first path that
/// resolves outside `roots`. Two-path v2 mutations check both ends.
func gatedPathForbidden(_ req: Request, roots: RootSet) -> ForbiddenPath? {
    var paths: [String] = []
    switch req {
    case .fsRead(_, let path, _, _),
        .fsWrite(_, let path, _, _),
        .fsList(_, let path, _),
        .fsStat(_, let path),
        .fsWatch(_, let path, _),
        .fsCreateDir(_, let path, _),
        .fsRemove(_, let path):
        paths.append(path)
    case .fsCopy(_, let path, let to, _),
        .fsRename(_, let path, let to, _):
        paths.append(path)
        paths.append(to)
    case .search(_, let root, _, _, _, _, _):
        paths.append(root)
    case .exec(_, _, _, let cwd, _, _, _),
        .ptyOpen(_, _, _, let cwd, _, _, _),
        .lspSpawn(_, _, _, let cwd, _),
        .dapSpawn(_, _, _, let cwd, _):
        if let cwd { paths.append(cwd) }
    default:
        break
    }
    for path in paths {
        if case .failure(let forbidden) = roots.resolve(path) {
            return forbidden
        }
    }
    return nil
}
