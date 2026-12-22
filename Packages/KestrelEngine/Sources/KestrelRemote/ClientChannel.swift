// Framed channel pure pieces: incremental frame splitting and outgoing
// request framing. The SSH transport/DaemonChannel I/O lives in a separate
// slice.
// Ported from core/crates/remote/src/client/channel.rs.
import Foundation
import KestrelRemoteProto

/// Incremental frame decoder over an append-only byte buffer.
public struct FrameStream: Sendable {
    private var buf: [UInt8] = []

    /// Creates an empty stream.
    public init() {}

    /// Appends bytes received from the channel.
    public mutating func push(_ data: [UInt8]) {
        buf.append(contentsOf: data)
    }

    /// Number of bytes currently buffered (a partial frame, usually).
    public var buffered: Int { buf.count }

    /// Drops all buffered bytes.
    public mutating func clear() {
        buf.removeAll(keepingCapacity: false)
    }

    /// Decodes the next complete message, if one is buffered. Returns `nil`
    /// when more bytes are needed; a malformed frame is a hard error.
    public mutating func nextMessage<T: WireMessage>() throws -> T? {
        let decoded: (T, Int)?
        do {
            decoded = try decode(buf)
        } catch let error as DecodeError {
            throw RemoteClientError.protocol(error)
        } catch {
            throw RemoteClientError.protocol(.json(String(describing: error)))
        }
        guard let (message, used) = decoded else { return nil }
        buf.removeFirst(used)
        return message
    }
}

/// Output captured from a one-shot remote command.
public struct CommandOutput: Equatable, Sendable {
    /// Exit status reported by the server, if any.
    public var status: UInt32?
    /// All stdout bytes.
    public var stdout: [UInt8]
    /// All stderr bytes.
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

/// Frames one outgoing request, failing with `RemoteClientError.encode`
/// instead of trapping when the encoding exceeds `MAX_FRAME`.
public func frameRequest(_ req: Request) throws -> [UInt8] {
    do {
        return try tryEncode(req)
    } catch let error as EncodeError {
        throw RemoteClientError.encode(error)
    } catch {
        throw RemoteClientError.encode(.json(String(describing: error)))
    }
}

/// Bounded tail of daemon stderr retained for diagnostics (most recent
/// bytes win).
public struct DiagnosticStderr: Equatable, Sendable {
    public private(set) var bytes: [UInt8] = []
    public let maxBytes: Int

    public init(maxBytes: Int = 16 * 1024) {
        self.maxBytes = max(1, maxBytes)
    }

    public mutating func append(_ chunk: [UInt8]) {
        bytes.append(contentsOf: chunk)
        if bytes.count > maxBytes {
            bytes.removeFirst(bytes.count - maxBytes)
        }
    }

    public var text: String { String(decoding: bytes, as: UTF8.self) }
}
