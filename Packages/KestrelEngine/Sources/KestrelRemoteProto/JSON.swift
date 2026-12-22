// Ordered JSON value model, strict parser and serde-compatible serializer.
// Ported from the serde_json wire contract exercised by
// core/crates/remote-proto/src/lib.rs and v1/*.rs.
//
// The wire contract is byte-exact: field order and key names must match the
// golden fixtures, unknown fields are ignored by the typed decoders, and
// decoding never traps on arbitrary input.
import Foundation

/// One key/value member of a JSON object, preserving insertion order.
public struct JSONMember: Equatable, Sendable {
    public let key: String
    public let value: JSONValue

    public init(key: String, value: JSONValue) {
        self.key = key
        self.value = value
    }
}

/// Ordered JSON value used by the protocol encoder and decoder.
public indirect enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([JSONMember])
}

/// Errors produced by the strict JSON parser.
struct JSONParseError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// Internal wire decoding failure; callers surface it as `DecodeError.json`.
struct WireDecodeFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

// MARK: - Parser

/// Strict RFC 8259 parser matching serde_json's accepted subset.
/// Parses directly from a `RandomAccessCollection` of UTF-8 bytes without
/// copying the payload; recursion is capped so hostile input cannot exhaust
/// the stack.
struct JSONParser<Bytes: RandomAccessCollection>
where Bytes.Element == UInt8, Bytes.Index == Int {
    private let bytes: Bytes
    private let upperBound: Int
    private var pos: Int
    private var depth = 0

    private static var maxDepth: Int { 128 }

    init(bytes: Bytes, from start: Int, to end: Int) {
        self.bytes = bytes
        self.pos = start
        self.upperBound = end
    }

    mutating func parseDocument() throws -> JSONValue {
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        guard pos == upperBound else {
            throw JSONParseError(message: "trailing characters after JSON value")
        }
        return value
    }

    private mutating func skipWhitespace() {
        while pos < upperBound {
            switch bytes[pos] {
            case 0x20, 0x09, 0x0A, 0x0D:
                pos += 1
            default:
                return
            }
        }
    }

    private func peek() -> UInt8? {
        pos < upperBound ? bytes[pos] : nil
    }

    private mutating func parseValue() throws -> JSONValue {
        guard let byte = peek() else {
            throw JSONParseError(message: "unexpected end of input")
        }
        switch byte {
        case 0x7B: return try parseObject()
        case 0x5B: return try parseArray()
        case 0x22: return .string(try parseString())
        case 0x74: try expectLiteral("true"); return .bool(true)
        case 0x66: try expectLiteral("false"); return .bool(false)
        case 0x6E: try expectLiteral("null"); return .null
        case 0x2D, 0x30...0x39: return try parseNumber()
        default:
            throw JSONParseError(message: "unexpected byte 0x\(String(byte, radix: 16))")
        }
    }

    private mutating func expectLiteral(_ literal: StaticString) throws {
        let count = literal.utf8CodeUnitCount
        guard pos + count <= upperBound else {
            throw JSONParseError(message: "unexpected end of input")
        }
        let pointer = literal.utf8Start
        for offset in 0..<count where bytes[pos + offset] != pointer[offset] {
            throw JSONParseError(message: "invalid literal")
        }
        pos += count
    }

    private mutating func parseObject() throws -> JSONValue {
        depth += 1
        guard depth <= Self.maxDepth else {
            throw JSONParseError(message: "recursion limit exceeded")
        }
        defer { depth -= 1 }
        pos += 1
        var members: [JSONMember] = []
        skipWhitespace()
        if peek() == 0x7D {
            pos += 1
            return .object(members)
        }
        while true {
            skipWhitespace()
            guard peek() == 0x22 else {
                throw JSONParseError(message: "expected object key string")
            }
            let key = try parseString()
            skipWhitespace()
            guard peek() == 0x3A else {
                throw JSONParseError(message: "expected ':' after object key")
            }
            pos += 1
            skipWhitespace()
            let value = try parseValue()
            members.append(JSONMember(key: key, value: value))
            skipWhitespace()
            guard let separator = peek() else {
                throw JSONParseError(message: "unterminated object")
            }
            if separator == 0x2C {
                pos += 1
            } else if separator == 0x7D {
                pos += 1
                return .object(members)
            } else {
                throw JSONParseError(message: "expected ',' or '}' in object")
            }
        }
    }

    private mutating func parseArray() throws -> JSONValue {
        depth += 1
        guard depth <= Self.maxDepth else {
            throw JSONParseError(message: "recursion limit exceeded")
        }
        defer { depth -= 1 }
        pos += 1
        var items: [JSONValue] = []
        skipWhitespace()
        if peek() == 0x5D {
            pos += 1
            return .array(items)
        }
        while true {
            skipWhitespace()
            items.append(try parseValue())
            skipWhitespace()
            guard let separator = peek() else {
                throw JSONParseError(message: "unterminated array")
            }
            if separator == 0x2C {
                pos += 1
            } else if separator == 0x5D {
                pos += 1
                return .array(items)
            } else {
                throw JSONParseError(message: "expected ',' or ']' in array")
            }
        }
    }

    private mutating func parseString() throws -> String {
        pos += 1 // opening quote
        var output: [UInt8] = []
        while true {
            guard pos < upperBound else {
                throw JSONParseError(message: "unterminated string")
            }
            let byte = bytes[pos]
            if byte == 0x22 {
                pos += 1
                guard let string = String(bytes: output, encoding: .utf8) else {
                    throw JSONParseError(message: "invalid UTF-8 in string")
                }
                return string
            }
            if byte == 0x5C {
                pos += 1
                guard pos < upperBound else {
                    throw JSONParseError(message: "unterminated escape")
                }
                let escape = bytes[pos]
                pos += 1
                switch escape {
                case 0x22: output.append(0x22)
                case 0x5C: output.append(0x5C)
                case 0x2F: output.append(0x2F)
                case 0x62: output.append(0x08)
                case 0x66: output.append(0x0C)
                case 0x6E: output.append(0x0A)
                case 0x72: output.append(0x0D)
                case 0x74: output.append(0x09)
                case 0x75:
                    let scalar = try parseUnicodeEscape()
                    for unit in String(scalar).utf8 {
                        output.append(unit)
                    }
                default:
                    throw JSONParseError(message: "invalid escape sequence")
                }
            } else if byte < 0x20 {
                throw JSONParseError(message: "unescaped control character in string")
            } else {
                output.append(byte)
                pos += 1
            }
        }
    }

    private mutating func parseUnicodeEscape() throws -> Unicode.Scalar {
        let first = try parseHex4()
        if first >= 0xD800 && first <= 0xDBFF {
            guard pos + 2 <= upperBound,
                  bytes[pos] == 0x5C,
                  bytes[pos + 1] == 0x75 else {
                throw JSONParseError(message: "lone high surrogate")
            }
            pos += 2
            let second = try parseHex4()
            guard second >= 0xDC00 && second <= 0xDFFF else {
                throw JSONParseError(message: "invalid surrogate pair")
            }
            let combined = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
            guard let scalar = Unicode.Scalar(combined) else {
                throw JSONParseError(message: "invalid scalar values")
            }
            return scalar
        }
        if first >= 0xDC00 && first <= 0xDFFF {
            throw JSONParseError(message: "lone low surrogate")
        }
        guard let scalar = Unicode.Scalar(first) else {
            throw JSONParseError(message: "invalid scalar value")
        }
        return scalar
    }

    private mutating func parseHex4() throws -> UInt32 {
        guard pos + 4 <= upperBound else {
            throw JSONParseError(message: "truncated unicode escape")
        }
        var value: UInt32 = 0
        for _ in 0..<4 {
            let byte = bytes[pos]
            pos += 1
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x41...0x46: digit = UInt32(byte - 0x41) + 10
            case 0x61...0x66: digit = UInt32(byte - 0x61) + 10
            default:
                throw JSONParseError(message: "invalid hex digit in unicode escape")
            }
            value = (value << 4) | digit
        }
        return value
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = pos
        if bytes[pos] == 0x2D {
            pos += 1
            guard pos < upperBound else {
                throw JSONParseError(message: "invalid number")
            }
        }
        let firstDigit = bytes[pos]
        if firstDigit == 0x30 {
            pos += 1
            if pos < upperBound, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                throw JSONParseError(message: "leading zeros are not allowed")
            }
        } else if firstDigit >= 0x31 && firstDigit <= 0x39 {
            pos += 1
            while pos < upperBound, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                pos += 1
            }
        } else {
            throw JSONParseError(message: "invalid number")
        }

        var isFloat = false
        if pos < upperBound && bytes[pos] == 0x2E {
            isFloat = true
            pos += 1
            guard pos < upperBound, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else {
                throw JSONParseError(message: "invalid number fraction")
            }
            while pos < upperBound, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                pos += 1
            }
        }
        if pos < upperBound && (bytes[pos] == 0x65 || bytes[pos] == 0x45) {
            isFloat = true
            pos += 1
            if pos < upperBound && (bytes[pos] == 0x2B || bytes[pos] == 0x2D) {
                pos += 1
            }
            guard pos < upperBound, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else {
                throw JSONParseError(message: "invalid number exponent")
            }
            while pos < upperBound, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                pos += 1
            }
        }

        let text = String(decoding: bytes[start..<pos], as: UTF8.self)
        if isFloat {
            guard let value = Double(text), value.isFinite else {
                throw JSONParseError(message: "number out of range")
            }
            return .double(value)
        }
        if text.hasPrefix("-") {
            guard let value = Int64(text) else {
                throw JSONParseError(message: "number out of range")
            }
            return .int(value)
        }
        guard let value = UInt64(text) else {
            throw JSONParseError(message: "number out of range")
        }
        return .uint(value)
    }
}

// MARK: - Writer

/// Compact and pretty JSON serializer matching serde_json's formatting and
/// string escaping (raw UTF-8 for non-ASCII, lowercase \u00xx controls).
enum JSONWriter {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func serialize(_ value: JSONValue, pretty: Bool = false) -> String {
        var output: [UInt8] = []
        write(value, into: &output, pretty: pretty, depth: 0)
        return String(decoding: output, as: UTF8.self)
    }

    private static func write(
        _ value: JSONValue, into output: inout [UInt8], pretty: Bool, depth: Int
    ) {
        switch value {
        case .null:
            output.append(contentsOf: "null".utf8)
        case .bool(let flag):
            output.append(contentsOf: (flag ? "true" : "false").utf8)
        case .int(let number):
            output.append(contentsOf: String(number).utf8)
        case .uint(let number):
            output.append(contentsOf: String(number).utf8)
        case .double(let number):
            output.append(contentsOf: String(number).utf8)
        case .string(let string):
            writeString(string, into: &output)
        case .array(let items):
            if items.isEmpty {
                output.append(contentsOf: "[]".utf8)
                return
            }
            output.append(0x5B) // [
            if pretty {
                output.append(0x0A)
            }
            for (index, item) in items.enumerated() {
                if pretty {
                    writeIndent(depth + 1, into: &output)
                }
                write(item, into: &output, pretty: pretty, depth: depth + 1)
                if index + 1 < items.count {
                    output.append(0x2C) // ,
                }
                if pretty {
                    output.append(0x0A)
                }
            }
            if pretty {
                writeIndent(depth, into: &output)
            }
            output.append(0x5D) // ]
        case .object(let members):
            if members.isEmpty {
                output.append(contentsOf: "{}".utf8)
                return
            }
            output.append(0x7B) // {
            if pretty {
                output.append(0x0A)
            }
            for (index, member) in members.enumerated() {
                if pretty {
                    writeIndent(depth + 1, into: &output)
                }
                writeString(member.key, into: &output)
                output.append(0x3A) // :
                if pretty {
                    output.append(0x20)
                }
                write(member.value, into: &output, pretty: pretty, depth: depth + 1)
                if index + 1 < members.count {
                    output.append(0x2C) // ,
                }
                if pretty {
                    output.append(0x0A)
                }
            }
            if pretty {
                writeIndent(depth, into: &output)
            }
            output.append(0x7D) // }
        }
    }

    private static func writeIndent(_ depth: Int, into output: inout [UInt8]) {
        for _ in 0..<(depth * 2) {
            output.append(0x20)
        }
    }

    private static func writeString(_ string: String, into output: inout [UInt8]) {
        output.append(0x22)
        for scalar in string.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x22:
                output.append(0x5C)
                output.append(0x22)
            case 0x5C:
                output.append(0x5C)
                output.append(0x5C)
            case 0x08:
                output.append(contentsOf: "\\b".utf8)
            case 0x0C:
                output.append(contentsOf: "\\f".utf8)
            case 0x0A:
                output.append(contentsOf: "\\n".utf8)
            case 0x0D:
                output.append(contentsOf: "\\r".utf8)
            case 0x09:
                output.append(contentsOf: "\\t".utf8)
            case 0..<0x20:
                output.append(contentsOf: "\\u00".utf8)
                output.append(hexDigits[Int((value >> 4) & 0xF)])
                output.append(hexDigits[Int(value & 0xF)])
            default:
                appendScalar(scalar, into: &output)
            }
        }
        output.append(0x22)
    }

    private static func appendScalar(_ scalar: Unicode.Scalar, into output: inout [UInt8]) {
        let value = scalar.value
        if value <= 0x7F {
            output.append(UInt8(value))
        } else if value <= 0x7FF {
            output.append(UInt8(0xC0 | (value >> 6)))
            output.append(UInt8(0x80 | (value & 0x3F)))
        } else if value <= 0xFFFF {
            output.append(UInt8(0xE0 | (value >> 12)))
            output.append(UInt8(0x80 | ((value >> 6) & 0x3F)))
            output.append(UInt8(0x80 | (value & 0x3F)))
        } else {
            output.append(UInt8(0xF0 | (value >> 18)))
            output.append(UInt8(0x80 | ((value >> 12) & 0x3F)))
            output.append(UInt8(0x80 | ((value >> 6) & 0x3F)))
            output.append(UInt8(0x80 | (value & 0x3F)))
        }
    }
}
