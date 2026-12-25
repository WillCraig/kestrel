import Foundation

// Debug Adapter Protocol (DAP) wire codec (issue #194).
//
// DAP is JSON over a byte stream with `Content-Length` headers:
//
//   Content-Length: 42\r\n
//   \r\n
//   {"seq":1,"type":"request","command":"initialize",...}
//
// The daemon only pipes bytes between the app and a debug adapter on the
// host (`dap_spawn`/`dap_data`/`dap_close`); every DAP message is decoded
// and built here, app-side. This mirrors the LSP codec in
// `RemoteLspSession.swift` but is its own value model because DAP's
// envelope shape (seq/type/command/request_seq/success/body) differs.

/// Why a DAP frame could not be decoded.
enum DAPCodecError: Error, Equatable, LocalizedError {
    case missingContentLength
    case invalidContentLength(String)
    case messageTooLarge(Int)
    case malformedMessage(String)
    case invalidUTF8

    var errorDescription: String? {
        switch self {
        case .missingContentLength:
            return "DAP message has no Content-Length header"
        case .invalidContentLength(let value):
            return "DAP Content-Length “\(value)” is not a valid size"
        case .messageTooLarge(let bytes):
            return "DAP message of \(bytes) bytes exceeds the limit"
        case .malformedMessage(let detail):
            return "DAP message is malformed: \(detail)"
        case .invalidUTF8:
            return "DAP message body is not UTF-8"
        }
    }
}

/// Largest accepted DAP payload (32 MiB): large enough for variables
/// snapshots, small enough to bound hostile/broken adapter memory.
let maxDAPMessageBytes = 32 * 1024 * 1024

/// A JSON value used for DAP arguments/bodies. Numeric values distinguish
/// integer and floating point so round-trips preserve `line: 7` as an int.
enum DAPValue: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([DAPValue])
    case object([String: DAPValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Int.self) { self = .int(value); return }
        if let value = try? container.decode(Double.self) { self = .double(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([DAPValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: DAPValue].self) { self = .object(value); return }
        throw DAPCodecError.malformedMessage("unsupported JSON value")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    // MARK: - Accessors

    subscript(key: String) -> DAPValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value.isFinite && value.rounded() == value:
            return Int(exactly: value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [DAPValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: DAPValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    // MARK: - Convenience constructors

    static func strings(_ values: [String]) -> DAPValue {
        .array(values.map { .string($0) })
    }

    static func stringMap(_ values: [String: String]) -> DAPValue {
        .object(values.mapValues { .string($0) })
    }

    static func ints(_ values: [Int]) -> DAPValue {
        .array(values.map { .int($0) })
    }
}

/// One decoded DAP protocol message. Requests carry `command` + `body`
/// (wire `arguments`); responses carry `command`, `requestSeq`, `success`,
/// optional `message` + `body`; events carry `event` + optional `body`.
struct DAPMessage: Equatable, Sendable {
    enum Kind: String, Sendable {
        case request
        case response
        case event
    }

    var seq: Int
    var type: Kind
    /// Request/response command (`initialize`, `stopped`, …).
    var command: String?
    /// Event name when `type == .event`.
    var event: String?
    /// For responses: the `seq` of the request being answered.
    var requestSeq: Int?
    /// For responses: whether the request succeeded.
    var success: Bool?
    /// For failed responses: adapter-provided error message.
    var message: String?
    /// Request `arguments` / response & event `body`.
    var body: DAPValue?

    init(
        seq: Int,
        type: Kind,
        command: String? = nil,
        event: String? = nil,
        requestSeq: Int? = nil,
        success: Bool? = nil,
        message: String? = nil,
        body: DAPValue? = nil
    ) {
        self.seq = seq
        self.type = type
        self.command = command
        self.event = event
        self.requestSeq = requestSeq
        self.success = success
        self.message = message
        self.body = body
    }

    // MARK: - Wire mapping

    /// Maps the decoded JSON value onto a DAP envelope, validating the
    /// fields each message type requires.
    init(json: DAPValue) throws {
        guard let seq = json["seq"]?.intValue else {
            throw DAPCodecError.malformedMessage("missing seq")
        }
        guard let rawType = json["type"]?.stringValue,
              let type = Kind(rawValue: rawType) else {
            throw DAPCodecError.malformedMessage("missing or unknown type")
        }
        self.seq = seq
        self.type = type
        switch type {
        case .request:
            guard let command = json["command"]?.stringValue, !command.isEmpty else {
                throw DAPCodecError.malformedMessage("request has no command")
            }
            self.command = command
            self.body = json["arguments"]
        case .response:
            guard let command = json["command"]?.stringValue, !command.isEmpty else {
                throw DAPCodecError.malformedMessage("response has no command")
            }
            guard let requestSeq = json["request_seq"]?.intValue else {
                throw DAPCodecError.malformedMessage("response has no request_seq")
            }
            guard let success = json["success"]?.boolValue else {
                throw DAPCodecError.malformedMessage("response has no success flag")
            }
            self.command = command
            self.requestSeq = requestSeq
            self.success = success
            self.message = json["message"]?.stringValue
            self.body = json["body"]
        case .event:
            guard let name = json["event"]?.stringValue, !name.isEmpty else {
                throw DAPCodecError.malformedMessage("event has no name")
            }
            self.event = name
            self.body = json["body"]
        }
    }

    /// The JSON object for this message (without the Content-Length frame).
    func jsonValue() -> DAPValue {
        var object: [String: DAPValue] = [
            "seq": .int(seq),
            "type": .string(type.rawValue),
        ]
        switch type {
        case .request:
            object["command"] = .string(command ?? "")
            if let body { object["arguments"] = body }
        case .response:
            object["command"] = .string(command ?? "")
            object["request_seq"] = .int(requestSeq ?? 0)
            object["success"] = .bool(success ?? false)
            if let message { object["message"] = .string(message) }
            if let body { object["body"] = body }
        case .event:
            object["event"] = .string(event ?? "")
            if let body { object["body"] = body }
        }
        return .object(object)
    }

    /// Encodes this message as one Content-Length framed DAP payload.
    func encodeFrame() throws -> Data {
        let body = try JSONEncoder().encode(jsonValue())
        var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        frame.append(body)
        return frame
    }

    /// UTF-8 text of the frame (fed into `dap_data` strings).
    func encodedString() throws -> String {
        guard let text = String(data: try encodeFrame(), encoding: .utf8) else {
            throw DAPCodecError.invalidUTF8
        }
        return text
    }
}

/// Incremental decoder for a DAP byte stream (adapter stdout chunks).
/// Handles arbitrary chunk splits across headers and bodies, multiple
/// messages per chunk, and never traps on arbitrary input.
struct DAPFrameDecoder {
    private var buffer: [UInt8] = []

    init() {}

    var bufferedByteCount: Int { buffer.count }

    mutating func append(_ data: Data) {
        buffer.append(contentsOf: data)
    }

    mutating func append(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
    }

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    /// Pulls the next complete DAP message off the buffer, or nil when
    /// more bytes are needed. Throws `DAPCodecError` for a malformed
    /// header or body (the caller fails the session instead of hanging).
    mutating func nextMessage() throws -> DAPMessage? {
        let terminator: [UInt8] = [13, 10, 13, 10] // \r\n\r\n
        guard let headerEnd = firstRange(of: terminator, in: buffer) else {
            // Cap a runaway header without a terminator so garbage cannot
            // grow the buffer without bound.
            if buffer.count > 64 * 1024 {
                throw DAPCodecError.malformedMessage("header exceeds 64 KiB")
            }
            return nil
        }
        let headerBytes = buffer[0..<headerEnd]
        guard let headerText = String(bytes: headerBytes, encoding: .ascii) ?? String(bytes: headerBytes, encoding: .utf8) else {
            throw DAPCodecError.malformedMessage("header is not ASCII")
        }
        var contentLength: Int?
        for line in headerText.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard let parsed = Int(value), parsed >= 0 else {
                    throw DAPCodecError.invalidContentLength(value)
                }
                contentLength = parsed
            }
        }
        guard let length = contentLength else {
            throw DAPCodecError.missingContentLength
        }
        guard length <= maxDAPMessageBytes else {
            throw DAPCodecError.messageTooLarge(length)
        }
        let bodyStart = headerEnd + terminator.count
        guard buffer.count >= bodyStart + length else { return nil }
        let bodyBytes = buffer[bodyStart..<(bodyStart + length)]
        let bodyData = Data(bodyBytes)
        let value: DAPValue
        do {
            value = try JSONDecoder().decode(DAPValue.self, from: bodyData)
        } catch {
            throw DAPCodecError.malformedMessage("invalid JSON body")
        }
        let message: DAPMessage
        do {
            message = try DAPMessage(json: value)
        } catch let error as DAPCodecError {
            throw error
        } catch {
            throw DAPCodecError.malformedMessage("\(error)")
        }
        buffer.removeFirst(bodyStart + length)
        return message
    }

    private func firstRange(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let last = haystack.count - needle.count
        var index = 0
        while index <= last {
            if haystack[index] == needle[0] {
                var matches = true
                for offset in 1..<needle.count where haystack[index + offset] != needle[offset] {
                    matches = false
                    break
                }
                if matches { return index }
            }
            index += 1
        }
        return nil
    }
}
