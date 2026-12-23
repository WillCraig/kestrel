// Ported from core/crates/lsp/src/transport.rs
// LSP base-protocol framing over injected async byte streams.
import Foundation
import KestrelRemoteProto

/// Maximum size of a frame header, including the `\r\n\r\n` terminator.
public let MAX_HEADER_BYTES: Int = 8 * 1024

/// Maximum size of a frame body (one JSON message).
public let MAX_BODY_BYTES: Int = 32 * 1024 * 1024

/// Byte-stream seams used by the framed transport and client. Production
/// wires a pipe or the remote LSP transport; tests use an in-memory duplex.
public protocol LspByteReader {
    /// Reads the next available bytes, or `nil` on clean EOF.
    func readChunk() async throws -> [UInt8]?
}

public protocol LspByteWriter {
    func writeChunk(_ bytes: [UInt8]) async throws
    func flushChunk() async throws
}

extension LspByteWriter {
    public func flushChunk() async throws {}
}

public protocol LspByteStream: LspByteReader, LspByteWriter {
    func shutdownStream() async
}

extension LspByteStream {
    public func shutdownStream() async {}
}

/// A stream-level failure surfaced through the byte seams.
public struct LspStreamError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Frames a JSON-RPC body with an LSP `Content-Length` header.
public func encodeMessage(_ body: String) -> [UInt8] {
    encodeBytes(Array(body.utf8))
}

/// Frames raw body bytes with an LSP `Content-Length` header.
public func encodeBytes(_ body: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(32 + body.count)
    out.append(contentsOf: "Content-Length: ".utf8)
    out.append(contentsOf: String(body.count).utf8)
    out.append(contentsOf: "\r\n\r\n".utf8)
    out.append(contentsOf: body)
    return out
}

/// Builds a JSON-RPC request body.
public func request(id: UInt64, method: String, params: LspJSON) -> String {
    serializeLSPJSON(
        lspObject([
            ("jsonrpc", .string("2.0")),
            ("id", .uint(id)),
            ("method", .string(method)),
            ("params", params),
        ]))
}

/// Why a frame could not be decoded.
public enum FrameError: Error, Equatable, CustomStringConvertible {
    case missingContentLength
    case invalidHeader
    case invalidUtf8
    case headerTooLarge
    case bodyTooLarge(UInt64)
    case duplicateContentLength
    case invalidContentLength
    case truncated

    public var description: String {
        switch self {
        case .missingContentLength: return "missing Content-Length header"
        case .invalidHeader: return "invalid frame header"
        case .invalidUtf8: return "frame body is not valid UTF-8"
        case .headerTooLarge: return "frame header exceeds \(MAX_HEADER_BYTES) bytes"
        case .bodyTooLarge(let count):
            return "frame body of \(count) bytes exceeds limit \(MAX_BODY_BYTES)"
        case .duplicateContentLength: return "duplicate Content-Length header"
        case .invalidContentLength: return "invalid Content-Length value"
        case .truncated: return "stream ended mid-frame"
        }
    }
}

private func parseHeader(_ buf: [UInt8]) throws -> (bodyLength: Int, headerLength: Int)? {
    let searchLen = min(buf.count, MAX_HEADER_BYTES)
    var headerEnd: Int?
    if searchLen >= 4 {
        var i = 0
        while i + 4 <= searchLen {
            if buf[i] == 0x0D && buf[i + 1] == 0x0A && buf[i + 2] == 0x0D && buf[i + 3] == 0x0A {
                headerEnd = i
                break
            }
            i += 1
        }
    }
    guard let headerEnd else {
        if buf.count >= MAX_HEADER_BYTES {
            throw FrameError.headerTooLarge
        }
        return nil
    }
    guard let header = String(bytes: buf[0..<headerEnd], encoding: .utf8) else {
        throw FrameError.invalidHeader
    }
    var length: Int?
    for line in header.components(separatedBy: "\r\n") {
        if line.isEmpty { continue }
        guard let colon = line.firstIndex(of: ":") else {
            throw FrameError.invalidHeader
        }
        let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
        let value = line[line.index(after: colon)...].trimmingCharacters(
            in: .whitespacesAndNewlines)
        if key.lowercased() == "content-length" {
            if length != nil {
                throw FrameError.duplicateContentLength
            }
            var digits = value
            if digits.hasPrefix("+") { digits.removeFirst() }
            guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                let parsed = UInt64(digits)
            else {
                throw FrameError.invalidContentLength
            }
            if parsed > UInt64(MAX_BODY_BYTES) {
                throw FrameError.bodyTooLarge(parsed)
            }
            guard let converted = Int(exactly: parsed) else {
                throw FrameError.bodyTooLarge(parsed)
            }
            length = converted
        }
    }
    guard let length else {
        throw FrameError.missingContentLength
    }
    return (length, headerEnd + 4)
}

/// Decodes one framed message from the start of `buf`.
public func decodeMessage(_ buf: [UInt8]) throws -> (body: String, consumed: Int)? {
    guard let (length, headerLen) = try parseHeader(buf) else { return nil }
    let (end, overflow) = headerLen.addingReportingOverflow(length)
    if overflow { throw FrameError.bodyTooLarge(UInt64(length)) }
    if buf.count < end { return nil }
    guard let body = String(bytes: buf[headerLen..<end], encoding: .utf8) else {
        throw FrameError.invalidUtf8
    }
    return (body, end)
}

/// Streaming frame decoder: feed arbitrary chunks, get complete bodies out.
public struct FrameDecoder {
    private var buffer: [UInt8] = []

    public init() {}

    public var bufferedLen: Int { buffer.count }
    public var isEmpty: Bool { buffer.isEmpty }

    public mutating func clear() {
        buffer.removeAll()
    }

    /// Feeds `chunk` and returns the bodies of all frames it completed.
    public mutating func feed(_ chunk: [UInt8]) throws -> [[UInt8]] {
        buffer.append(contentsOf: chunk)
        var out: [[UInt8]] = []
        while let (length, headerLen) = try parseHeader(buffer) {
            let (end, overflow) = headerLen.addingReportingOverflow(length)
            if overflow { throw FrameError.bodyTooLarge(UInt64(length)) }
            if buffer.count < end { break }
            out.append(Array(buffer[headerLen..<end]))
            buffer.removeFirst(end)
        }
        return out
    }

    /// Fails with `.truncated` if a partial frame remains.
    public func finish() throws {
        if !buffer.isEmpty { throw FrameError.truncated }
    }
}

/// Transport-level failures while reading or writing framed messages.
public enum TransportError: Error, Equatable, CustomStringConvertible {
    case io(String)
    case frame(FrameError)
    case json(String)
    case unexpectedEof

    public var description: String {
        switch self {
        case .io(let message): return "transport I/O error: \(message)"
        case .frame(let error): return "transport framing error: \(error)"
        case .json(let message): return "transport JSON error: \(message)"
        case .unexpectedEof: return "stream ended mid-frame"
        }
    }
}

/// Reads framed JSON messages from an async byte source.
public final class MessageReader<R: LspByteReader> {
    private let inner: R
    private var decoder = FrameDecoder()
    private var ready: [[UInt8]] = []
    private var eof = false

    public init(inner: R) {
        self.inner = inner
    }

    /// Reads the next complete message as JSON. Returns `nil` on clean EOF
    /// at a frame boundary; malformed JSON bodies are skipped.
    public func recv() async throws -> LspJSON? {
        while true {
            if !ready.isEmpty {
                let body = ready.removeFirst()
                if let value = parseLSPJSON(bytes: body) {
                    return value
                }
                continue
            }
            if eof {
                if decoder.isEmpty { return nil }
                throw TransportError.unexpectedEof
            }
            let chunk: [UInt8]?
            do {
                chunk = try await inner.readChunk()
            } catch let error as TransportError {
                throw error
            } catch let error as FrameError {
                throw TransportError.frame(error)
            } catch {
                throw TransportError.io(String(describing: error))
            }
            guard let chunk else {
                eof = true
                continue
            }
            do {
                ready.append(contentsOf: try decoder.feed(chunk))
            } catch let error as FrameError {
                throw TransportError.frame(error)
            }
        }
    }
}

/// Writes framed JSON messages to an async byte sink.
public final class MessageWriter<W: LspByteWriter> {
    private let inner: W

    public init(inner: W) {
        self.inner = inner
    }

    public func send(_ value: LspJSON) async throws {
        let body = Array(serializeLSPJSON(value).utf8)
        do {
            try await inner.writeChunk(encodeBytes(body))
            try await inner.flushChunk()
        } catch let error as TransportError {
            throw error
        } catch {
            throw TransportError.io(String(describing: error))
        }
    }
}

/// A bidirectional framed-JSON transport over one reader and one writer.
public final class LspTransport<R: LspByteReader, W: LspByteWriter> {
    private let reader: MessageReader<R>
    private let writer: MessageWriter<W>

    public init(reader: R, writer: W) {
        self.reader = MessageReader(inner: reader)
        self.writer = MessageWriter(inner: writer)
    }

    public func recv() async throws -> LspJSON? {
        try await reader.recv()
    }

    public func send(_ value: LspJSON) async throws {
        try await writer.send(value)
    }
}
