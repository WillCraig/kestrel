// JSON helpers for KestrelLsp.
//
// The LSP wire bodies reuse KestrelRemoteProto.LspJSON (the ordered JSON
// model) and add the small strict parser/serializer and accessor helpers the
// LSP layer needs. Serialization sorts object keys by UTF-8 bytes, matching
// serde_json::Value's BTreeMap ordering used by the Rust client.
import Foundation
import KestrelRemoteProto

/// Convenience alias for the ordered JSON value used on the LSP wire.
public typealias LspJSON = KestrelRemoteProto.JSONValue

/// Builds an ordered JSON object from key/value pairs.
public func lspObject(_ pairs: [(String, LspJSON)]) -> LspJSON {
    .object(pairs.map { JSONMember(key: $0.0, value: $0.1) })
}

extension KestrelRemoteProto.JSONValue {
    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var asString: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    public var asBool: Bool? {
        if case .bool(let flag) = self { return flag }
        return nil
    }

    public var asInt: Int? {
        switch self {
        case .int(let number):
            return Int(exactly: number)
        case .uint(let number):
            return Int(exactly: number)
        default:
            return nil
        }
    }

    public var asInt64: Int64? {
        switch self {
        case .int(let number):
            return number
        case .uint(let number):
            return number <= UInt64(Int64.max) ? Int64(number) : nil
        default:
            return nil
        }
    }

    public var asDouble: Double? {
        switch self {
        case .int(let number): return Double(number)
        case .uint(let number): return Double(number)
        case .double(let number): return number
        default: return nil
        }
    }

    public var asArray: [LspJSON]? {
        if case .array(let items) = self { return items }
        return nil
    }

    public var asObjectMembers: [JSONMember]? {
        if case .object(let members) = self { return members }
        return nil
    }

    /// Last value stored for `key` (or `nil` when the key is absent).
    public func value(forKey key: String) -> LspJSON? {
        guard case .object(let members) = self else { return nil }
        var found: LspJSON?
        for member in members where member.key == key {
            found = member.value
        }
        return found
    }

    public func hasKey(_ key: String) -> Bool {
        value(forKey: key) != nil
    }

    public subscript(key: String) -> LspJSON {
        value(forKey: key) ?? .null
    }

    public subscript(index: Int) -> LspJSON {
        if case .array(let items) = self, items.indices.contains(index) {
            return items[index]
        }
        return .null
    }

    /// Dictionary view (last duplicate wins), convenient for map-shaped wire
    /// values such as `changes` or `relatedDocuments`.
    public var asObject: [String: LspJSON]? {
        guard case .object(let members) = self else { return nil }
        var result: [String: LspJSON] = [:]
        for member in members {
            result[member.key] = member.value
        }
        return result
    }

    public func serialized() -> String {
        serializeLSPJSON(self)
    }
}

// MARK: - Strict parser

private struct LSPJSONParseFailure: Error {
    let message: String
}

private struct LSPJSONParser {
    let bytes: [UInt8]
    var pos: Int = 0
    let end: Int
    var depth: Int = 0

    init(bytes: [UInt8]) {
        self.bytes = bytes
        self.end = bytes.count
    }

    mutating func parseDocument() throws -> LspJSON {
        skipWhitespace()
        let value = try parseValue()
        skipWhitespace()
        guard pos == end else {
            throw LSPJSONParseFailure(message: "trailing characters after JSON value")
        }
        return value
    }

    private mutating func skipWhitespace() {
        while pos < end {
            switch bytes[pos] {
            case 0x20, 0x09, 0x0A, 0x0D:
                pos += 1
            default:
                return
            }
        }
    }

    private func peek() -> UInt8? { pos < end ? bytes[pos] : nil }

    private mutating func parseValue() throws -> LspJSON {
        guard let byte = peek() else {
            throw LSPJSONParseFailure(message: "unexpected end of input")
        }
        switch byte {
        case 0x7B: return try parseObject()
        case 0x5B: return try parseArray()
        case 0x22: return .string(try parseString())
        case 0x74:
            try expectLiteral("true")
            return .bool(true)
        case 0x66:
            try expectLiteral("false")
            return .bool(false)
        case 0x6E:
            try expectLiteral("null")
            return .null
        case 0x2D, 0x30...0x39: return try parseNumber()
        default:
            throw LSPJSONParseFailure(message: "unexpected byte")
        }
    }

    private mutating func expectLiteral(_ literal: String) throws {
        let literalBytes = Array(literal.utf8)
        guard pos + literalBytes.count <= end else {
            throw LSPJSONParseFailure(message: "unexpected end of input")
        }
        for (offset, byte) in literalBytes.enumerated()
        where bytes[pos + offset] != byte {
            throw LSPJSONParseFailure(message: "invalid literal")
        }
        pos += literalBytes.count
    }

    private mutating func parseObject() throws -> LspJSON {
        depth += 1
        guard depth <= 128 else {
            throw LSPJSONParseFailure(message: "recursion limit exceeded")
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
                throw LSPJSONParseFailure(message: "expected object key string")
            }
            let key = try parseString()
            skipWhitespace()
            guard peek() == 0x3A else {
                throw LSPJSONParseFailure(message: "expected colon")
            }
            pos += 1
            skipWhitespace()
            let value = try parseValue()
            members.append(JSONMember(key: key, value: value))
            skipWhitespace()
            guard let next = peek() else {
                throw LSPJSONParseFailure(message: "unterminated object")
            }
            if next == 0x2C {
                pos += 1
                continue
            }
            if next == 0x7D {
                pos += 1
                return .object(members)
            }
            throw LSPJSONParseFailure(message: "expected comma or closing brace")
        }
    }

    private mutating func parseArray() throws -> LspJSON {
        depth += 1
        guard depth <= 128 else {
            throw LSPJSONParseFailure(message: "recursion limit exceeded")
        }
        defer { depth -= 1 }
        pos += 1
        var items: [LspJSON] = []
        skipWhitespace()
        if peek() == 0x5D {
            pos += 1
            return .array(items)
        }
        while true {
            skipWhitespace()
            items.append(try parseValue())
            skipWhitespace()
            guard let next = peek() else {
                throw LSPJSONParseFailure(message: "unterminated array")
            }
            if next == 0x2C {
                pos += 1
                continue
            }
            if next == 0x5D {
                pos += 1
                return .array(items)
            }
            throw LSPJSONParseFailure(message: "expected comma or closing bracket")
        }
    }

    private mutating func parseString() throws -> String {
        guard peek() == 0x22 else {
            throw LSPJSONParseFailure(message: "expected string")
        }
        pos += 1
        var out: [UInt8] = []
        while pos < end {
            let byte = bytes[pos]
            if byte == 0x22 {
                pos += 1
                return String(decoding: out, as: UTF8.self)
            }
            if byte < 0x20 {
                throw LSPJSONParseFailure(message: "unescaped control character")
            }
            if byte != 0x5C {
                out.append(byte)
                pos += 1
                continue
            }
            pos += 1
            guard pos < end else {
                throw LSPJSONParseFailure(message: "unterminated escape")
            }
            let escaped = bytes[pos]
            pos += 1
            switch escaped {
            case 0x22: out.append(0x22)
            case 0x5C: out.append(0x5C)
            case 0x2F: out.append(0x2F)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x75:
                let first = try parseHex4()
                let scalarValue: UInt32
                if first >= 0xD800 && first <= 0xDBFF {
                    guard pos + 2 <= end, bytes[pos] == 0x5C, bytes[pos + 1] == 0x75 else {
                        throw LSPJSONParseFailure(message: "unpaired high surrogate")
                    }
                    pos += 2
                    let second = try parseHex4()
                    guard second >= 0xDC00 && second <= 0xDFFF else {
                        throw LSPJSONParseFailure(message: "invalid surrogate pair")
                    }
                    scalarValue = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                } else if first >= 0xDC00 && first <= 0xDFFF {
                    throw LSPJSONParseFailure(message: "lone low surrogate")
                } else {
                    scalarValue = first
                }
                guard let scalar = Unicode.Scalar(scalarValue) else {
                    throw LSPJSONParseFailure(message: "invalid scalar value")
                }
                out.append(contentsOf: Array(String(scalar).utf8))
            default:
                throw LSPJSONParseFailure(message: "invalid escape")
            }
        }
        throw LSPJSONParseFailure(message: "unterminated string")
    }

    private mutating func parseHex4() throws -> UInt32 {
        guard pos + 4 <= end else {
            throw LSPJSONParseFailure(message: "truncated unicode escape")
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
                throw LSPJSONParseFailure(message: "invalid hex digit")
            }
            value = (value << 4) | digit
        }
        return value
    }

    private mutating func parseNumber() throws -> LspJSON {
        let start = pos
        if bytes[pos] == 0x2D {
            pos += 1
            guard pos < end else { throw LSPJSONParseFailure(message: "invalid number") }
        }
        let first = bytes[pos]
        if first == 0x30 {
            pos += 1
            if pos < end, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 {
                throw LSPJSONParseFailure(message: "leading zeros are not allowed")
            }
        } else if first >= 0x31 && first <= 0x39 {
            pos += 1
            while pos < end, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 { pos += 1 }
        } else {
            throw LSPJSONParseFailure(message: "invalid number")
        }
        var isFloat = false
        if pos < end, bytes[pos] == 0x2E {
            isFloat = true
            pos += 1
            guard pos < end, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else {
                throw LSPJSONParseFailure(message: "invalid fraction")
            }
            while pos < end, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 { pos += 1 }
        }
        if pos < end, bytes[pos] == 0x65 || bytes[pos] == 0x45 {
            isFloat = true
            pos += 1
            if pos < end, bytes[pos] == 0x2B || bytes[pos] == 0x2D { pos += 1 }
            guard pos < end, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 else {
                throw LSPJSONParseFailure(message: "invalid exponent")
            }
            while pos < end, bytes[pos] >= 0x30 && bytes[pos] <= 0x39 { pos += 1 }
        }
        let text = String(decoding: bytes[start..<pos], as: UTF8.self)
        if isFloat {
            guard let value = Double(text), value.isFinite else {
                throw LSPJSONParseFailure(message: "number out of range")
            }
            return .double(value)
        }
        if text.hasPrefix("-") {
            guard let value = Int64(text) else {
                throw LSPJSONParseFailure(message: "number out of range")
            }
            return .int(value)
        }
        guard let value = UInt64(text) else {
            throw LSPJSONParseFailure(message: "number out of range")
        }
        return .uint(value)
    }
}

/// Parses one strict JSON document from UTF-8 bytes.
public func parseLSPJSON(bytes: [UInt8]) -> LspJSON? {
    guard String(bytes: bytes, encoding: .utf8) != nil else { return nil }
    var parser = LSPJSONParser(bytes: bytes)
    do {
        return try parser.parseDocument()
    } catch {
        return nil
    }
}

/// Parses one strict JSON document from a string.
public func parseLSPJSON(_ text: String) -> LspJSON? {
    parseLSPJSON(bytes: Array(text.utf8))
}

// MARK: - Serializer

/// Compact JSON serializer with UTF-8-sorted object keys, matching
/// serde_json::Value's key ordering on the Rust side.
public func serializeLSPJSON(_ value: LspJSON) -> String {
    var output: [UInt8] = []
    writeLSPJSON(value, into: &output)
    return String(decoding: output, as: UTF8.self)
}

private let lspHexDigits: [UInt8] = Array("0123456789abcdef".utf8)

private func writeLSPJSON(_ value: LspJSON, into output: inout [UInt8]) {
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
        writeLSPJSONString(string, into: &output)
    case .array(let items):
        output.append(0x5B)
        for (index, item) in items.enumerated() {
            if index > 0 { output.append(0x2C) }
            writeLSPJSON(item, into: &output)
        }
        output.append(0x5D)
    case .object(let members):
        let sorted = members.enumerated().sorted { lhs, rhs in
            let a = Array(lhs.element.key.utf8)
            let b = Array(rhs.element.key.utf8)
            if a != b { return a.lexicographicallyPrecedes(b) }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        output.append(0x7B)
        for (index, member) in sorted.enumerated() {
            if index > 0 { output.append(0x2C) }
            writeLSPJSONString(member.key, into: &output)
            output.append(0x3A)
            writeLSPJSON(member.value, into: &output)
        }
        output.append(0x7D)
    }
}

private func writeLSPJSONString(_ string: String, into output: inout [UInt8]) {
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
            output.append(lspHexDigits[Int((value >> 4) & 0xF)])
            output.append(lspHexDigits[Int(value & 0xF)])
        default:
            appendLSPUTF8(scalar, into: &output)
        }
    }
    output.append(0x22)
}

private func appendLSPUTF8(_ scalar: Unicode.Scalar, into output: inout [UInt8]) {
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

/// Shared decode error for the LSP models.
enum LSPModelError: Error, CustomStringConvertible, Equatable {
    case message(String)

    var description: String {
        switch self {
        case .message(let message): return message
        }
    }
}

@inline(__always)
func withLocked<T>(_ lock: NSLock, _ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
}
