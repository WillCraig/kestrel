// Wire framing: 4-byte big-endian length prefix + UTF-8 JSON payload.
// Ported from core/crates/remote-proto/src/lib.rs.
import Foundation

/// Current wire protocol major spoken by this build: the major its `Hello`
/// asks for, and the highest major it accepts.
public let protocolVersion: UInt32 = 2
/// Lowest protocol major this build accepts in the handshake.
public let minSupportedProtocol: UInt32 = 1
/// Highest protocol major this build accepts in the handshake.
public let maxSupportedProtocol: UInt32 = 2
/// Frames larger than this are rejected.
public let maxFrame: Int = 16 * 1024 * 1024

/// Why decoding one frame failed.
public enum DecodeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Declared frame length exceeds `maxFrame`.
    case tooLarge(Int)
    /// Payload bytes are not valid JSON for the target type.
    case json(String)

    public var description: String {
        switch self {
        case .tooLarge(let count):
            return "frame of \(count) bytes exceeds limit"
        case .json(let message):
            return "invalid frame json: \(message)"
        }
    }
}

/// Why encoding one frame failed.
public enum EncodeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Serialized message exceeds `maxFrame` bytes.
    case tooLarge(Int)
    /// Payload could not be serialized to JSON.
    case json(String)

    public var description: String {
        switch self {
        case .tooLarge(let count):
            return "encoded message of \(count) bytes exceeds limit \(maxFrame)"
        case .json(let message):
            return "invalid message json: \(message)"
        }
    }
}

/// Encodes a message as one frame (4-byte BE length + UTF-8 JSON), failing
/// with `EncodeError.tooLarge` when the serialized message exceeds `maxFrame`.
public func tryEncode<Message: WireMessage>(_ message: Message) throws -> [UInt8] {
    let json = encodeJSON(message)
    let byteCount = json.utf8.count
    if byteCount > maxFrame {
        throw EncodeError.tooLarge(byteCount)
    }
    let length = UInt32(byteCount)
    var output: [UInt8] = []
    output.reserveCapacity(4 + byteCount)
    output.append(UInt8((length >> 24) & 0xFF))
    output.append(UInt8((length >> 16) & 0xFF))
    output.append(UInt8((length >> 8) & 0xFF))
    output.append(UInt8(length & 0xFF))
    output.append(contentsOf: json.utf8)
    return output
}

/// Encodes a message as one frame, trapping if it exceeds `maxFrame`.
public func encode<Message: WireMessage>(_ message: Message) -> [UInt8] {
    do {
        return try tryEncode(message)
    } catch {
        preconditionFailure("protocol message exceeds MAX_FRAME and cannot be framed")
    }
}

/// Decodes one frame from the start of `buffer`.
///
/// Returns `nil` when more bytes are needed (either the length prefix or the
/// payload is incomplete); otherwise returns the message and the number of
/// consumed bytes. Throws when the declared length exceeds `maxFrame` or the
/// payload is not valid JSON for `Message`. Never traps on arbitrary input.
public func decode<Message: WireMessage, Bytes: RandomAccessCollection>(
    _ buffer: Bytes
) throws -> (Message, Int)?
where Bytes.Element == UInt8, Bytes.Index == Int {
    guard buffer.count >= 4 else { return nil }
    let base = buffer.startIndex
    let b0 = UInt32(buffer[base])
    let b1 = UInt32(buffer[base + 1])
    let b2 = UInt32(buffer[base + 2])
    let b3 = UInt32(buffer[base + 3])
    let declared = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
    if declared > maxFrame {
        throw DecodeError.tooLarge(declared)
    }
    let total = 4 + declared
    guard buffer.count >= total else { return nil }

    let payloadStart = base + 4
    let payloadEnd = payloadStart + declared
    let value = try parseJSONDocument(buffer, from: payloadStart, to: payloadEnd)
    do {
        let message = try Message.fromWireJSON(value)
        return (message, total)
    } catch let failure as WireDecodeFailure {
        throw DecodeError.json(failure.message)
    } catch {
        throw DecodeError.json(String(describing: error))
    }
}

/// Incremental chunk feeder for a stream of length-prefixed frames.
public struct FrameDecoder<Message: WireMessage> {
    private var pending: [UInt8] = []

    public init() {}

    public var bufferedByteCount: Int { pending.count }

    public mutating func append<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        pending.append(contentsOf: bytes)
    }

    public mutating func append(_ data: Data) {
        pending.append(contentsOf: data)
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: false)
    }

    /// Returns the next complete frame, or `nil` when the buffer only holds a
    /// prefix of one.
    public mutating func nextFrame() throws -> Message? {
        let decoded: (Message, Int)? = try decode(pending)
        guard let (message, used) = decoded else { return nil }
        pending.removeFirst(used)
        return message
    }
}
