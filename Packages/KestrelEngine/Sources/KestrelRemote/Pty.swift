// PTY daemon pure pieces: output batching, terminal size validation,
// signal-name mapping, command/env resolution and config sanitization.
// Process/PTY allocation is a separate slice.
// Ported from core/crates/remote/src/pty.rs.
import Foundation
import KestrelRemoteProto

/// Coalesces raw PTY output bytes into `PtyOutput` frame texts of at most
/// roughly `maxBytes` bytes (a single push may overshoot by less than the
/// pushed chunk), decoding UTF-8 with a `LossyUtf8Decoder` so characters
/// split across a batch boundary are held for the next batch instead of
/// being mangled.
public struct OutputBatcher: Sendable {
    private var decoder = LossyUtf8Decoder()
    private var buf: [UInt8] = []
    private var maxBytes: Int

    /// Creates a batcher flushing at `maxBytes` raw bytes (clamped to at
    /// least 1 so a zero config cannot spin).
    public init(maxBytes: Int) {
        self.maxBytes = max(1, maxBytes)
    }

    /// The raw-byte threshold at which `push` flushes.
    public var threshold: Int { maxBytes }

    /// Raw bytes buffered but not yet decoded into a frame.
    public var pendingBytes: Int { buf.count }

    /// Appends `chunk`, returning a frame's text when the batch reaches the
    /// threshold. Returns `nil` while still filling, or when the flushed
    /// bytes decode to nothing (a split character held by the decoder).
    public mutating func push(_ chunk: [UInt8]) -> String? {
        buf.append(contentsOf: chunk)
        if buf.count >= maxBytes {
            return flush()
        }
        return nil
    }

    /// Decodes and returns whatever is buffered now (`nil` when empty or
    /// when the bytes form only a split character so far).
    public mutating func flush() -> String? {
        if buf.isEmpty { return nil }
        let bytes = buf
        buf.removeAll(keepingCapacity: true)
        let text = decoder.push(bytes)
        return text.isEmpty ? nil : text
    }

    /// Flushes the last partial batch and the decoder's held bytes.
    public mutating func finish() -> String? {
        var out = flush() ?? ""
        out += decoder.finish()
        return out.isEmpty ? nil : out
    }
}

/// Why a PTY operation failed. `errorCode` maps each variant onto the wire
/// `ErrorCode` used in terminal `Error` frames.
public enum PtyError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Terminal width or height was zero; both must be at least 1.
    case invalidSize(cols: UInt16, rows: UInt16)
    /// A session with this id is already in flight.
    case duplicateId(UInt64)
    /// The manager already runs `maxSessions` sessions.
    case tooManySessions(max: Int)
    /// No live session has this id.
    case notFound(UInt64)
    /// The session's bounded input queue is full.
    case inputQueueFull(UInt64)
    /// Allocating the PTY or spawning its child failed.
    case spawnFailed(String)
    /// Resizing the PTY failed.
    case resizeFailed(String)
    /// The requested cwd resolves outside every daemon root.
    case forbidden(String)

    public var description: String {
        switch self {
        case .invalidSize(let cols, let rows):
            return "invalid terminal size \(cols)x\(rows): both must be at least 1"
        case .duplicateId(let id):
            return "pty session id \(id) is already running"
        case .tooManySessions(let max):
            return "too many pty sessions (max \(max))"
        case .notFound(let id):
            return "no pty session with id \(id)"
        case .inputQueueFull(let id):
            return "pty session \(id) input queue is full"
        case .spawnFailed(let message):
            return "failed to start pty session: \(message)"
        case .resizeFailed(let message):
            return "failed to resize pty: \(message)"
        case .forbidden(let message):
            return "forbidden: \(message)"
        }
    }

    /// The wire `ErrorCode` a daemon reports for this failure.
    public var errorCode: ErrorCode {
        switch self {
        case .invalidSize, .duplicateId:
            return .invalidInput
        case .notFound:
            return .notFound
        case .spawnFailed, .resizeFailed:
            return .io
        case .forbidden:
            return .forbidden
        case .tooManySessions, .inputQueueFull:
            return .internal
        }
    }

    /// The terminal `Response.error` frame carrying this failure for `id`.
    public func toResponse(id: UInt64) -> Response {
        .error(id: id, code: errorCode, message: description)
    }
}

/// Validates a terminal size from the wire: both dimensions must be at
/// least 1.
public func validateSize(cols: UInt16, rows: UInt16) throws {
    if cols == 0 || rows == 0 {
        throw PtyError.invalidSize(cols: cols, rows: rows)
    }
}

/// The POSIX signal number for a signal *name* as reported by the host's
/// strsignal-derived status, or `nil` when the name is not recognised.
/// Name forms are limited to signals 1-15 (stable across Linux/macOS);
/// the numeric `"Signal N"` fallback is trusted verbatim in 1...64.
public func signalNumber(_ name: String) -> Int32? {
    if name.hasPrefix("Signal ") {
        let rest = String(name.dropFirst("Signal ".count))
            .trimmingCharacters(in: .whitespaces)
        if let number = Int32(rest), (1...64).contains(number) {
            return number
        }
        return nil
    }
    let upper = name.uppercased()
    let canonical: [(String, Int32)] = [
        ("SIGHUP", 1),
        ("SIGINT", 2),
        ("SIGQUIT", 3),
        ("SIGILL", 4),
        ("SIGTRAP", 5),
        ("SIGABRT", 6),
        ("SIGIOT", 6),
        ("SIGBUS", 7),
        ("SIGFPE", 8),
        ("SIGKILL", 9),
        ("SIGSEGV", 11),
        ("SIGPIPE", 13),
        ("SIGALRM", 14),
        ("SIGTERM", 15),
    ]
    for (token, number) in canonical where upper.contains(token) {
        return number
    }
    let descriptions: [(String, Int32)] = [
        ("HANGUP", 1),
        ("INTERRUPT", 2),
        ("QUIT", 3),
        ("ILLEGAL", 4),
        ("TRAP", 5),
        ("ABORT", 6),
        ("BUS ERROR", 7),
        ("FLOATING", 8),
        ("KILLED", 9),
        ("SEGMENTATION", 11),
        ("BROKEN PIPE", 13),
        ("ALARM", 14),
        ("TERMINATED", 15),
    ]
    for (token, number) in descriptions where upper.contains(token) {
        return number
    }
    return nil
}

/// Abstract child status used to map onto the wire `Exit.code`.
public struct PtyExitStatus: Equatable, Sendable {
    public var exitCode: Int32
    public var signal: String?

    public init(exitCode: Int32, signal: String? = nil) {
        self.exitCode = exitCode
        self.signal = signal
    }

    public init(signal: String, exitCode: Int32 = 1) {
        self.exitCode = exitCode
        self.signal = signal
    }
}

/// Maps a terminal child status onto the wire `Exit.code`: the exit code
/// normally, or `128 + signo` for a signal-killed child. An unrecognised
/// signal name falls back to the status's own exit code.
public func exitCodeForStatus(_ status: PtyExitStatus) -> Int32 {
    guard let name = status.signal else {
        return status.exitCode
    }
    if let signo = signalNumber(name) {
        return 128 + signo
    }
    return status.exitCode
}

/// Resolves the program a PTY session runs: the explicit `command` when
/// given, otherwise `SHELL` from the request's env entries (last wins)
/// when non-empty, else the daemon's own `SHELL`, else `/bin/sh`.
func resolveProgram(
    command: String?,
    env: [EnvEntry],
    daemonShell: String? = ProcessInfo.processInfo.environment["SHELL"]
) -> String {
    if let command { return command }
    for entry in env.reversed() where entry.key == "SHELL" && !entry.value.isEmpty {
        return entry.value
    }
    if let shell = daemonShell, !shell.isEmpty { return shell }
    return "/bin/sh"
}

/// Materialized command for a PTY session (the pure half of Rust's
/// `portable_pty::CommandBuilder`).
public struct PtyCommandSpec: Equatable, Sendable {
    public var program: String
    public var args: [String]
    public var cwd: String?
    public var env: [String: String]

    public func envValue(_ key: String) -> String? { env[key] }
}

/// Builds the command for a PTY session: resolved program and args,
/// working directory, request env layered over the inherited environment,
/// and finally `TERM=xterm-256color` when neither sets `TERM`.
public func buildCommand(
    command: String?,
    args: [String],
    cwd: String?,
    env: [EnvEntry],
    inheritedEnv: [String: String] = ProcessInfo.processInfo.environment
) -> PtyCommandSpec {
    let program = resolveProgram(
        command: command,
        env: env,
        daemonShell: inheritedEnv["SHELL"])
    var merged = inheritedEnv
    for entry in env {
        merged[entry.key] = entry.value
    }
    if merged["TERM"] == nil {
        merged["TERM"] = "xterm-256color"
    }
    return PtyCommandSpec(program: program, args: args, cwd: cwd, env: merged)
}

/// Tunables for a PTY manager: session cap, output batching and bounded
/// queue capacities. Zero capacities are clamped to 1; a zero batch window
/// disables the coalescing wait.
public struct PtyConfig: Equatable, Sendable {
    public var maxSessions: Int
    public var batchMaxBytes: Int
    public var batchWindow: Duration
    public var readerChunkBytes: Int
    public var readerQueueCapacity: Int
    public var inputQueueCapacity: Int

    public init(
        maxSessions: Int = 32,
        batchMaxBytes: Int = 16 * 1024,
        batchWindow: Duration = .milliseconds(2),
        readerChunkBytes: Int = 8 * 1024,
        readerQueueCapacity: Int = 32,
        inputQueueCapacity: Int = 64
    ) {
        self.maxSessions = maxSessions
        self.batchMaxBytes = batchMaxBytes
        self.batchWindow = batchWindow
        self.readerChunkBytes = readerChunkBytes
        self.readerQueueCapacity = readerQueueCapacity
        self.inputQueueCapacity = inputQueueCapacity
    }

    public static let `default` = PtyConfig()

    /// Clamps every capacity to at least 1.
    public func sanitized() -> PtyConfig {
        var copy = self
        copy.maxSessions = max(1, copy.maxSessions)
        copy.batchMaxBytes = max(1, copy.batchMaxBytes)
        copy.readerChunkBytes = max(1, copy.readerChunkBytes)
        copy.readerQueueCapacity = max(1, copy.readerQueueCapacity)
        copy.inputQueueCapacity = max(1, copy.inputQueueCapacity)
        return copy
    }
}
