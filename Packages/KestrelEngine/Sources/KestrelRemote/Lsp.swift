// LSP daemon pure pieces: error mapping and config sanitization. Process
// spawning/pipe plumbing is a separate slice.
// Ported from core/crates/remote/src/lsp.rs.
import Foundation
import KestrelRemoteProto

/// Why an LSP session operation failed. `errorCode` maps each variant onto
/// the wire `ErrorCode` used in terminal `Error` frames.
public enum LspError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A session with this id is already in flight.
    case duplicateId(UInt64)
    /// The manager already runs `maxSessions` sessions.
    case tooManySessions(max: Int)
    /// No live session has this id.
    case notFound(UInt64)
    /// The session's bounded input queue is full.
    case inputQueueFull(UInt64)
    /// Spawning the server process failed (missing program, empty name, …).
    case spawnFailed(String)
    /// The requested working directory resolves outside every daemon root.
    case forbidden(String)

    public var description: String {
        switch self {
        case .duplicateId(let id):
            return "lsp session id \(id) is already running"
        case .tooManySessions(let max):
            return "too many lsp sessions (max \(max))"
        case .notFound(let id):
            return "no lsp session with id \(id)"
        case .inputQueueFull(let id):
            return "lsp session \(id) input queue is full"
        case .spawnFailed(let message):
            return "failed to start language server: \(message)"
        case .forbidden(let message):
            return "language server cwd forbidden: \(message)"
        }
    }

    /// The wire `ErrorCode` a daemon reports for this failure.
    public var errorCode: ErrorCode {
        switch self {
        case .duplicateId: return .invalidInput
        case .notFound: return .notFound
        case .spawnFailed: return .io
        case .forbidden: return .forbidden
        case .tooManySessions, .inputQueueFull: return .internal
        }
    }

    /// The terminal `Response.error` frame carrying this failure for `id`.
    public func toResponse(id: UInt64) -> Response {
        .error(id: id, code: errorCode, message: description)
    }
}

/// Validates an LSP spawn program, rejecting an empty name before any
/// process is started.
public func validateLspProgram(_ program: String) throws {
    if program.isEmpty {
        throw LspError.spawnFailed("program is empty")
    }
}

/// Tunables for an LSP manager. Zero capacities are clamped to 1.
public struct LspConfig: Equatable, Sendable {
    public var maxSessions: Int
    public var readerChunkBytes: Int
    public var readerQueueCapacity: Int
    public var inputQueueCapacity: Int
    public var shutdownGrace: Duration
    public var exitDrainGrace: Duration

    public init(
        maxSessions: Int = 16,
        readerChunkBytes: Int = 8 * 1024,
        readerQueueCapacity: Int = 32,
        inputQueueCapacity: Int = 64,
        shutdownGrace: Duration = .seconds(2),
        exitDrainGrace: Duration = .seconds(1)
    ) {
        self.maxSessions = maxSessions
        self.readerChunkBytes = readerChunkBytes
        self.readerQueueCapacity = readerQueueCapacity
        self.inputQueueCapacity = inputQueueCapacity
        self.shutdownGrace = shutdownGrace
        self.exitDrainGrace = exitDrainGrace
    }

    public static let `default` = LspConfig()

    /// Clamps every capacity to at least 1.
    public func sanitized() -> LspConfig {
        var copy = self
        copy.maxSessions = max(1, copy.maxSessions)
        copy.readerChunkBytes = max(1, copy.readerChunkBytes)
        copy.readerQueueCapacity = max(1, copy.readerQueueCapacity)
        copy.inputQueueCapacity = max(1, copy.inputQueueCapacity)
        return copy
    }
}
