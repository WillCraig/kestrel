// Error taxonomy, configuration, and output types for the pure-Swift SSH-2
// client. Ported from core/crates/remote/src/client/{config,error,transport}.rs
// with the public API shaped for KestrelRemote's channel layer.
import Foundation

/// Defaults shared by the SSH client.
public enum SSHDefaults {
    /// Default SSH port.
    public static let port: UInt16 = 22
    /// Default timeout for TCP connect + SSH handshake + public-key auth.
    public static let connectTimeout: Duration = .seconds(15)
    /// Default bound on an unknown-host confirmation prompt. Expiry rejects
    /// the host key (fail-closed).
    public static let hostKeyPromptTimeout: Duration = .seconds(120)
    /// Bounded tail of daemon stderr kept for diagnostics (most recent win).
    public static let stderrTailBytes = 16 * 1024
    /// Default bound for best-effort channel/connection teardown.
    public static let closeTimeout: Duration = .seconds(5)
    /// Default per-channel local/remote window.
    public static let channelWindow: UInt32 = 2 * 1024 * 1024
    /// Default maximum channel packet payload.
    public static let channelMaxPacket: UInt32 = 32 * 1024
    /// Largest accepted SSH binary packet payload (defensive bound). SSH
    /// channel packets are bounded by `channelMaxPacket` (32 KiB); 1 MiB
    /// leaves generous headroom while capping hostile length advertisements.
    public static let maxPacketLength = 1 * 1024 * 1024
    /// Client identification string (without CRLF).
    public static let clientVersion = "SSH-2.0-KestrelSSH_1.0"
}

/// Errors returned by the SSH client transport.
public enum SSHError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Underlying I/O failure after the connection was established.
    case io(String)
    /// TCP connect failed (refused, DNS failure, no route).
    case unreachable(String)
    /// SSH protocol or framing violation.
    case protocolError(String)
    /// A cryptographic operation failed (bad signature, AEAD auth failure).
    case cryptoError(String)
    /// The server rejected the public-key authentication attempt.
    case authFailed
    /// The host key is unknown and was rejected by the verifier.
    case hostKeyRejected(fingerprint: String)
    /// The host key differs from the key recorded in known_hosts. Never
    /// auto-trusted.
    case hostKeyChanged(fingerprint: String, line: Int)
    /// Reading, parsing, or updating known_hosts failed.
    case knownHosts(String)
    /// The connect/handshake/auth setup exceeded its deadline.
    case timeout
    /// A caller-chosen deadline expired before an operation completed.
    case deadlineExceeded(operation: String, timeout: Duration)
    /// A one-shot remote command exceeded a per-stream cap.
    case outputTooLarge(command: String, stream: String, limit: Int)
    /// A caller argument is invalid (programming error).
    case invalidArgument(String)
    /// The peer closed the channel or connection mid-operation.
    case closed
    /// The server refused a channel open request.
    case channelOpenFailed(reason: UInt32, description: String)
    /// The server refused a channel request (e.g. exec).
    case channelRequestFailed(request: String)
    /// A remote shell command exited non-zero (or produced no exit status).
    case remoteCommand(command: String, status: UInt32?, stderr: String)
    /// No mutually supported algorithm or an unsupported key/algorithm.
    case unsupportedAlgorithm(String)

    public var description: String {
        switch self {
        case .io(let message):
            return "i/o error: \(message)"
        case .unreachable(let message):
            return "unreachable: \(message)"
        case .protocolError(let message):
            return "ssh protocol error: \(message)"
        case .cryptoError(let message):
            return "ssh crypto error: \(message)"
        case .authFailed:
            return "server rejected public-key authentication"
        case .hostKeyRejected(let fingerprint):
            return "unknown host key rejected (SHA256:\(fingerprint))"
        case .hostKeyChanged(let fingerprint, let line):
            return
                "host key changed (known_hosts line \(line), SHA256:\(fingerprint)); refusing to connect"
        case .knownHosts(let message):
            return "known_hosts error: \(message)"
        case .timeout:
            return "connection timed out"
        case .deadlineExceeded(let operation, let timeout):
            return "\(operation) timed out after \(timeout)"
        case .outputTooLarge(let command, let stream, let limit):
            return
                "remote command `\(command)` produced more than \(limit) bytes of \(stream) output"
        case .invalidArgument(let message):
            return "invalid argument: \(message)"
        case .closed:
            return "connection closed by peer"
        case .channelOpenFailed(let reason, let description):
            return "channel open failed (reason \(reason)): \(description)"
        case .channelRequestFailed(let request):
            return "channel request `\(request)` failed"
        case .remoteCommand(let command, let status, let stderr):
            let statusText = status.map(String.init) ?? "nil"
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "remote command `\(command)` failed (status \(statusText)): \(trimmed)"
        case .unsupportedAlgorithm(let algorithm):
            return "unsupported algorithm: \(algorithm)"
        }
    }
}

/// Whether retrying a connect after `error` can never succeed and a backoff
/// loop should fail fast instead.
public func isPermanentFailure(_ error: SSHError) -> Bool {
    switch error {
    case .hostKeyChanged, .hostKeyRejected, .authFailed:
        return true
    default:
        return false
    }
}

/// Errors parsing or exporting an OpenSSH private key identity.
public enum SSHIdentityError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOpenSSHPrivateKey
    case malformed(String)
    case unsupportedKeyType(String)
    /// The key is encrypted and no passphrase was supplied.
    case passphraseRequired(cipher: String)
    /// The key is encrypted with a cipher/KDF not supported by this build.
    case encryptedKeyUnsupported(cipher: String, kdf: String)
    /// The supplied passphrase failed to decrypt the private key (the
    /// decrypted check integers do not match).
    case incorrectPassphrase
    /// The public and private halves (or the embedded public key) disagree.
    case publicKeyMismatch

    public var description: String {
        switch self {
        case .notOpenSSHPrivateKey:
            return "not an OpenSSH private key (expected -----BEGIN OPENSSH PRIVATE KEY-----)"
        case .malformed(let detail):
            return "malformed private key: \(detail)"
        case .unsupportedKeyType(let type):
            return "unsupported private key type: \(type)"
        case .passphraseRequired(let cipher):
            return "private key is encrypted (\(cipher)); a passphrase is required"
        case .encryptedKeyUnsupported(let cipher, let kdf):
            return "encrypted private keys (\(cipher)/\(kdf)) are not supported by this build"
        case .incorrectPassphrase:
            return "incorrect passphrase for encrypted private key"
        case .publicKeyMismatch:
            return "public and private halves of the key do not match"
        }
    }
}

/// Everything needed to open one SSH connection to a host.
///
/// `@unchecked Sendable`: the identity is immutable and the verifier is only
/// invoked on the connecting thread during the handshake.
public struct ConnectionConfig: @unchecked Sendable {
    /// Hostname or IP literal of the host.
    public var host: String
    /// SSH port (default 22).
    public var port: UInt16
    /// Remote username to authenticate as.
    public var username: String
    /// Private key presented for public-key authentication.
    public var identity: Identity
    /// Decides whether the server's host key is trusted.
    public var verifier: any HostKeyVerifier
    /// Timeout for TCP connect + handshake + authentication.
    /// `.zero` disables the timeout.
    public var connectTimeout: Duration
    /// Bound on an unknown-host prompt. `.zero` disables the bound.
    public var hostKeyPromptTimeout: Duration
    /// Idle interval between `keepalive@openssh.com` global requests.
    /// `.zero` disables keepalives.
    public var keepaliveInterval: Duration
    /// Number of unanswered keepalives tolerated before closing with a
    /// typed timeout error.
    public var keepaliveCountMax: Int
    /// Client-initiated rekey byte threshold (payload bytes sent since the
    /// last key exchange). `0` disables byte-triggered rekeying.
    public var rekeyBytesLimit: Int
    /// Client-initiated rekey time threshold. `.zero` disables
    /// time-triggered rekeying.
    public var rekeyTimeLimit: Duration

    public init(
        host: String,
        username: String,
        identity: Identity,
        verifier: any HostKeyVerifier
    ) {
        self.host = host
        self.port = SSHDefaults.port
        self.username = username
        self.identity = identity
        self.verifier = verifier
        self.connectTimeout = SSHDefaults.connectTimeout
        self.hostKeyPromptTimeout = SSHDefaults.hostKeyPromptTimeout
        self.keepaliveInterval = .zero
        self.keepaliveCountMax = 3
        self.rekeyBytesLimit = 1 << 30
        self.rekeyTimeLimit = .seconds(3600)
    }

    /// Builder-style port override.
    public func withPort(_ port: UInt16) -> ConnectionConfig {
        var copy = self
        copy.port = port
        return copy
    }

    /// Builder-style connect-timeout override.
    public func withTimeout(_ timeout: Duration) -> ConnectionConfig {
        var copy = self
        copy.connectTimeout = timeout
        return copy
    }

    /// Builder-style host-key prompt timeout override.
    public func withHostKeyPromptTimeout(_ timeout: Duration) -> ConnectionConfig {
        var copy = self
        copy.hostKeyPromptTimeout = timeout
        return copy
    }

    /// Builder-style keepalive configuration (`interval == .zero` disables).
    public func withKeepalive(interval: Duration, countMax: Int = 3) -> ConnectionConfig {
        var copy = self
        copy.keepaliveInterval = interval
        copy.keepaliveCountMax = countMax
        return copy
    }

    /// Builder-style client-initiated rekey thresholds (`bytes == 0` or
    /// `time == .zero` disables that trigger).
    public func withRekeyLimits(bytes: Int, time: Duration) -> ConnectionConfig {
        var copy = self
        copy.rekeyBytesLimit = bytes
        copy.rekeyTimeLimit = time
        return copy
    }
}

/// Default per-stream output cap for one-shot exec: 1 MiB.
public let defaultMaxExecOutputBytes = 1024 * 1024

/// Bounds for one-shot exec calls: per-stream caps and an optional deadline.
public struct ExecLimits: Equatable, Sendable {
    /// Maximum stdout bytes retained (also counted in streaming mode).
    /// `0` means unbounded.
    public var maxStdoutBytes: Int
    /// Maximum stderr bytes retained (also counted in streaming mode).
    /// `0` means unbounded.
    public var maxStderrBytes: Int
    /// Overall deadline for open + exec + drain. `.zero` disables it.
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

    /// Builder-style deadline override.
    public func withTimeout(_ timeout: Duration) -> ExecLimits {
        var copy = self
        copy.timeout = timeout
        return copy
    }

    /// Builder-style escape hatch removing both output caps.
    public func unboundedOutput() -> ExecLimits {
        var copy = self
        copy.maxStdoutBytes = 0
        copy.maxStderrBytes = 0
        return copy
    }
}

/// Which stream a streaming exec chunk came from.
public enum ExecStream: Equatable, Sendable {
    case stdout
    case stderr
}

/// Output captured from a one-shot remote command.
public struct CommandOutput: Equatable, Sendable {
    /// Exit status reported by the server, if any.
    public var status: UInt32?
    /// All stdout bytes.
    public var stdout: [UInt8]
    /// All stderr bytes (SSH extended data).
    public var stderr: [UInt8]

    public init(status: UInt32?, stdout: [UInt8], stderr: [UInt8]) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    /// True when the command reported exit status 0.
    public var success: Bool { status == 0 }

    /// stdout as lossy UTF-8.
    public var stdoutStr: String { String(decoding: stdout, as: UTF8.self) }

    /// stderr as lossy UTF-8.
    public var stderrStr: String { String(decoding: stderr, as: UTF8.self) }
}
