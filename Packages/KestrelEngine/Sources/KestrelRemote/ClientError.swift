// Error type for the SSH client transport and daemon channel.
// Ported from core/crates/remote/src/client/error.rs.
import Foundation
import KestrelRemoteProto

/// Errors returned by the client transport.
public enum RemoteClientError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Underlying I/O failure (TCP connect, reading a file, …).
    case io(String)
    /// Failure inside the SSH transport (protocol, crypto, channel plumbing).
    case ssh(String)
    /// The server rejected the public-key authentication attempt.
    case authFailed
    /// The host key is unknown and was rejected by the verifier.
    case hostKeyRejected(fingerprint: String)
    /// The host key differs from the key recorded in known_hosts.
    case hostKeyChanged(fingerprint: String, line: Int)
    /// Reading or parsing the known_hosts file failed.
    case knownHosts(String)
    /// Parsing an identity (private key) failed.
    case badKey(String)
    /// A connect or handshake exceeded the configured timeout.
    case timeout
    /// A caller-chosen deadline expired before the operation completed.
    case deadlineExceeded(operation: String, timeout: Duration)
    /// A one-shot remote command exceeded the caller's per-stream cap.
    case outputTooLarge(command: String, stream: String, limit: Int)
    /// A caller argument is invalid (a programming error).
    case invalidArgument(String)
    /// The peer closed the channel or connection mid-operation.
    case closed
    /// A frame from the daemon could not be decoded.
    case `protocol`(DecodeError)
    /// An outgoing request could not be framed.
    case encode(EncodeError)
    /// The daemon answered with an unexpected protocol version.
    case protocolMismatch(expected: UInt32, got: UInt32)
    /// The daemon answered a request with `Response.error`.
    case remoteError(String)
    /// A remote shell command exited non-zero (or produced no exit status).
    case remoteCommand(command: String, status: UInt32?, stderr: String)
    /// The host OS/architecture is not supported.
    case unsupportedHost(String)
    /// No supplied daemon binary matches the detected host.
    case noMatchingDaemon(os: String, arch: String)
    /// `$HOME` on the host did not look like an absolute path.
    case invalidRemoteHome(String)

    public var description: String {
        switch self {
        case .io(let message):
            return "i/o error: \(message)"
        case .ssh(let message):
            return "ssh error: \(message)"
        case .authFailed:
            return "server rejected public-key authentication"
        case .hostKeyRejected(let fingerprint):
            return "unknown host key rejected (SHA256:\(fingerprint))"
        case .hostKeyChanged(let fingerprint, let line):
            return "host key changed (known_hosts line \(line), SHA256:\(fingerprint)); refusing to connect"
        case .knownHosts(let message):
            return "known_hosts error: \(message)"
        case .badKey(let message):
            return "invalid identity key: \(message)"
        case .timeout:
            return "connection timed out"
        case .deadlineExceeded(let operation, let timeout):
            return "\(operation) timed out after \(timeout)"
        case .outputTooLarge(let command, let stream, let limit):
            return "remote command `\(command)` produced more than \(limit) bytes of \(stream) output"
        case .invalidArgument(let message):
            return "invalid argument: \(message)"
        case .closed:
            return "connection closed by peer"
        case .protocol(let error):
            return "daemon protocol error: \(error)"
        case .encode(let error):
            return "cannot frame request: \(error)"
        case .protocolMismatch(let expected, let got):
            return "daemon protocol mismatch: client speaks \(expected), daemon speaks \(got)"
        case .remoteError(let message):
            return "daemon error: \(message)"
        case .remoteCommand(let command, let status, let stderr):
            let statusText = status.map(String.init) ?? "nil"
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "remote command `\(command)` failed (status \(statusText)): \(trimmed)"
        case .unsupportedHost(let what):
            return "unsupported host: \(what)"
        case .noMatchingDaemon(let os, let arch):
            return "no kestrel-remote binary for \(os)/\(arch)"
        case .invalidRemoteHome(let home):
            return "invalid remote $HOME: \"\(home)\""
        }
    }
}

/// Convenience alias for client results.
public typealias RemoteClientResult<T> = Result<T, RemoteClientError>
