// Pure transport limits and retry classification from the SSH client
// transport (connection handling itself is a separate slice).
// Ported from core/crates/remote/src/client/transport.rs.
import Foundation

/// Default SSH port.
public let defaultRemotePort: UInt16 = 22
/// Default timeout for TCP + SSH handshake + authentication.
public let defaultConnectTimeout: Duration = .seconds(15)
/// Default per-stream output cap for one-shot remote commands.
public let defaultMaxExecOutputBytes = 1024 * 1024

/// Bounds for one-shot remote `exec` calls: per-stream output caps and an
/// optional overall deadline. A zero cap means unbounded; a zero timeout
/// disables the deadline.
public struct ExecLimits: Equatable, Sendable {
    public var maxStdoutBytes: Int
    public var maxStderrBytes: Int
    public var timeout: Duration

    public init(
        maxStdoutBytes: Int = defaultMaxExecOutputBytes,
        maxStderrBytes: Int = defaultMaxExecOutputBytes,
        timeout: Duration = .zero
    ) {
        self.maxStdoutBytes = maxStdoutBytes
        self.maxStderrBytes = maxStderrBytes
        self.timeout = timeout
    }

    public static let `default` = ExecLimits()

    public func withTimeout(_ timeout: Duration) -> ExecLimits {
        var copy = self
        copy.timeout = timeout
        return copy
    }

    public func unboundedOutput() -> ExecLimits {
        var copy = self
        copy.maxStdoutBytes = 0
        copy.maxStderrBytes = 0
        return copy
    }
}

/// Whether retrying a connection after `error` can never succeed, so the
/// backoff loop should fail fast instead.
public func isPermanentFailure(_ error: RemoteClientError) -> Bool {
    switch error {
    case .hostKeyChanged, .hostKeyRejected, .authFailed:
        return true
    default:
        return false
    }
}
