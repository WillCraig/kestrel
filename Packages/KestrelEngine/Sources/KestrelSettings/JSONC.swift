// A small, dependency-free JSONC parser that keeps source spans.
//
// JSONC here is JSON plus `//` line comments, `/* … */` block comments and
// trailing commas — the dialect editors use for settings files. The parser is
// hand-written recursive descent over Unicode scalar values and retains the
// exact byte range and line/column of every value and object key. A leading
// UTF-8 BOM is accepted and skipped.
//
// Grammar notes (all deviations from strict JSON are deliberate):
// * comments may appear anywhere whitespace may;
// * one trailing comma is allowed before `]` or `}` — `[1,,2]` is an error;
// * duplicate object keys are an error, reported at the second key with a
//   pointer back to the first;
// * nesting deeper than `MAX_DEPTH` is an error;
// * numbers follow the JSON grammar (`01`, `1.`, `.5`, `+1` are rejected).
//
// Port of `core/crates/settings/src/jsonc.rs`.

import Foundation

/// Maximum nesting depth accepted by the parser.
public let MAX_DEPTH: Int = 128

/// A source range in the parsed text.
///
/// Offsets are byte offsets into the original `String` (UTF-8 bytes). Lines
/// and columns are 1-based; columns count Unicode scalar values, not bytes or
/// UTF-16 code units.
public struct Span: Equatable, Hashable, Sendable {
    /// Byte offset of the first covered byte.
    public var startOffset: Int
    /// Byte offset one past the last covered byte.
    public var endOffset: Int
    /// 1-based line of the first covered character.
    public var startLine: Int
    /// 1-based column (in chars) of the first covered character.
    public var startCol: Int
    /// 1-based line of the character just past the span.
    public var endLine: Int
    /// 1-based column (in chars) just past the span.
    public var endCol: Int

    public init(
        startOffset: Int,
        endOffset: Int,
        startLine: Int,
        startCol: Int,
        endLine: Int,
        endCol: Int
    ) {
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.startLine = startLine
        self.startCol = startCol
        self.endLine = endLine
        self.endCol = endCol
    }

    /// The zero span used for values with no source (e.g. coded defaults).
    public static let unknown = Span(
        startOffset: 0,
        endOffset: 0,
        startLine: 0,
        startCol: 0,
        endLine: 0,
        endCol: 0
    )

    /// Whether this span came from actual source text.
    public var isKnown: Bool { startLine != 0 }

    /// Human-readable `line:col` of the start, or `?` when unknown.
    public var location: String {
        isKnown ? "\(startLine):\(startCol)" : "?"
    }
}

/// A value paired with the source span it was parsed from.
public struct Spanned<Value> {
    /// The parsed value.
    public var value: Value
    /// Where the value appeared in the source.
    public var span: Span

    public init(value: Value, span: Span) {
        self.value = value
        self.span = span
    }
}

extension Spanned: Equatable where Value: Equatable {}
extension Spanned: Sendable where Value: Sendable {}

/// A JSON number kept in its source form so no precision is lost silently.
public struct JsoncNumber: Equatable, Sendable, CustomStringConvertible {
    private let rawValue: String

    init(raw: String) {
        self.rawValue = raw
    }

    /// The number exactly as written in the source.
    public var raw: String { rawValue }

    /// Parses the number as `Double` (always succeeds for parser-produced
    /// values; extremely large exponents saturate to infinity).
    public func asF64() -> Double {
        if let value = Double(rawValue), value.isFinite {
            return value
        }
        if let value = Double(rawValue), value.isInfinite {
            return value
        }
        // `Double(String)` returns nil for overflow on some platforms.
        if rawValue.hasPrefix("-") {
            return -.infinity
        }
        return .infinity
    }

    /// The integer value, if it is integral and fits in `Int64`.
    /// `2.0` and `1e2` count as integers here.
    public func asI64() -> Int64? {
        if let value = Int64(rawValue) {
            return value
        }
        let f = asF64()
        // Strict upper bound (#836): `Int64.max as Double` rounds to 2^63,
        // so `f <= Int64.max as Double` would admit 2^63 itself and saturate.
        if f.isFinite
            && f.truncatingRemainder(dividingBy: 1.0) == 0.0
            && f >= -9223372036854775808.0
            && f < 9223372036854775808.0
        {
            return Int64(f)
        }
        return nil
    }

    /// The integer value, if it is a non-negative integer fitting in `UInt32`.
    public func asU32() -> UInt32? {
        guard let value = asI64(), value >= 0, value <= Int64(UInt32.max) else {
            return nil
        }
        return UInt32(value)
    }

    /// Whether this number has an integral value.
    public func isInteger() -> Bool {
        asI64() != nil
    }

    public var description: String { rawValue }
}

/// One object member: a spanned key and its spanned value.
public struct JsoncMember: Equatable, Sendable {
    public var key: Spanned<String>
    public var value: Spanned<JsoncValue>

    public init(key: Spanned<String>, value: Spanned<JsoncValue>) {
        self.key = key
        self.value = value
    }
}

/// A parsed JSONC value. Object members keep source order.
public enum JsoncValue: Equatable, Sendable {
    /// `null`
    case null
    /// `true` / `false`
    case bool(Bool)
    /// A number (see `JsoncNumber`).
    case number(JsoncNumber)
    /// A decoded string (escapes already resolved).
    case string(String)
    /// `[ … ]`, elements in source order.
    case array([Spanned<JsoncValue>])
    /// `{ … }`, members in source order; keys are duplicate-free.
    case object([JsoncMember])

    /// Short lowercase name of the value's kind, for error messages.
    public var kindName: String {
        switch self {
        case .null: return "null"
        case .bool: return "boolean"
        case .number: return "number"
        case .string: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    /// The members if this is an object.
    public var asObject: [JsoncMember]? {
        if case .object(let members) = self { return members }
        return nil
    }

    /// The elements if this is an array.
    public var asArray: [Spanned<JsoncValue>]? {
        if case .array(let items) = self { return items }
        return nil
    }

    /// The string if this is a string.
    public var asString: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// The boolean if this is a boolean.
    public var asBool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    /// The number if this is a number.
    public var asNumber: JsoncNumber? {
        if case .number(let n) = self { return n }
        return nil
    }

    /// The value for `key` if this is an object containing it.
    public func get(_ key: String) -> Spanned<JsoncValue>? {
        guard let members = asObject else { return nil }
        return members.first(where: { $0.key.value == key })?.value
    }

    /// Converts to a `JSONValue`. Integers that fit in `Int64`/`UInt64`
    /// stay exact; anything larger degrades to `Double` precision.
    public func toJSONValue() -> JSONValue {
        switch self {
        case .null:
            return .null
        case .bool(let b):
            return .bool(b)
        case .number(let n):
            if let value = Int64(n.raw) {
                return .int(value)
            } else if let value = UInt64(n.raw) {
                return .uint(value)
            } else {
                let value = n.asF64()
                if value.isFinite {
                    return .double(value)
                }
                return .null
            }
        case .string(let s):
            return .string(s)
        case .array(let items):
            return .array(items.map { $0.value.toJSONValue() })
        case .object(let members):
            var object: [String: JSONValue] = [:]
            for member in members {
                object[member.key.value] = member.value.value.toJSONValue()
            }
            return .object(object)
        }
    }
}

/// A parse failure with the exact source span that caused it.
public struct JsoncError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    private let messageText: String
    private let errorSpan: Span

    /// Creates an error pointing at `span`.
    public init(message: String, span: Span) {
        self.messageText = message
        self.errorSpan = span
    }

    /// What went wrong, without location decoration.
    public func message() -> String { messageText }

    /// Where it went wrong.
    public func span() -> Span { errorSpan }

    /// 1-based line of the failure.
    public func line() -> Int { errorSpan.startLine }

    /// 1-based column (in chars) of the failure.
    public func column() -> Int { errorSpan.startCol }

    public var description: String {
        "\(messageText) at line \(errorSpan.startLine) column \(errorSpan.startCol)"
    }

    public var errorDescription: String? { description }
}

/// Parses `input` as one JSONC value, rejecting trailing content.
/// Whitespace and comments around the value are allowed.
public enum JSONC {
    public static func parse(_ input: String) throws -> Spanned<JsoncValue> {
        var parser = Parser(input)
        try parser.skipWSAndComments()
        if parser.peek() == nil {
            throw parser.errorHere("expected a JSON value, found end of input")
        }
        let value = try parser.parseValue(depth: 0)
        try parser.skipWSAndComments()
        if parser.peek() != nil {
            throw parser.errorHere("unexpected trailing content after value")
        }
        return value
    }
}

fileprivate struct Parser {
    private struct Location {
        var offset: Int
        var line: Int
        var col: Int
    }

    private var chars: [Unicode.Scalar]
    /// Byte offset of each scalar index, plus a sentinel for EOF.
    private var offsets: [Int]
    private var pos: Int
    private var line: Int
    private var col: Int

    init(_ input: String) {
        var chars: [Unicode.Scalar] = []
        chars.reserveCapacity(input.utf8.count)
        var offsets: [Int] = []
        offsets.reserveCapacity(input.utf8.count + 1)
        var offset = 0
        for scalar in input.unicodeScalars {
            offsets.append(offset)
            chars.append(scalar)
            offset += String(scalar).utf8.count
        }
        offsets.append(offset)
        self.chars = chars
        self.offsets = offsets
        self.pos = 0
        self.line = 1
        self.col = 1
        // Accept (and skip) one leading UTF-8 BOM; byte offsets still
        // index the original input, the BOM just is not a column.
        if self.peek() == "\u{FEFF}" {
            self.pos += 1
        }
    }

    fileprivate func peek() -> Unicode.Scalar? {
        guard pos >= 0, pos < chars.count else { return nil }
        return chars[pos]
    }

    private func peekNth(_ n: Int) -> Unicode.Scalar? {
        let index = pos + n
        guard index >= 0, index < chars.count else { return nil }
        return chars[index]
    }

    private func offset() -> Int {
        offsets[pos]
    }

    private func here() -> Location {
        Location(offset: offset(), line: line, col: col)
    }

    private func spanSince(_ start: Location) -> Span {
        Span(
            startOffset: start.offset,
            endOffset: offset(),
            startLine: start.line,
            startCol: start.col,
            endLine: line,
            endCol: col
        )
    }

    fileprivate func errorHere(_ message: String) -> JsoncError {
        let start = here()
        let span: Span
        if peek() != nil {
            let endOffset = offsets[pos + 1]
            span = Span(
                startOffset: start.offset,
                endOffset: endOffset,
                startLine: start.line,
                startCol: start.col,
                endLine: start.line,
                endCol: start.col + 1
            )
        } else {
            span = spanSince(start)
        }
        return JsoncError(message: message, span: span)
    }

    private func errorSpan(_ message: String, _ span: Span) -> JsoncError {
        JsoncError(message: message, span: span)
    }

    private mutating func advance() -> Unicode.Scalar? {
        guard let ch = peek() else { return nil }
        pos += 1
        switch ch.value {
        case 0x0A: // '\n'
            line += 1
            col = 1
        case 0x0D: // '\r'
            // Treat CRLF as a single newline.
            if peek() == "\n" {
                pos += 1
            }
            line += 1
            col = 1
        default:
            col += 1
        }
        return ch
    }

    private static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func hexDigit(_ scalar: Unicode.Scalar) -> UInt32? {
        switch scalar.value {
        case 0x30...0x39: return scalar.value - 0x30
        case 0x41...0x46: return scalar.value - 0x41 + 10
        case 0x61...0x66: return scalar.value - 0x61 + 10
        default: return nil
        }
    }

    fileprivate mutating func skipWSAndComments() throws {
        while true {
            guard let ch = peek() else { return }
            if Parser.isWhitespace(ch) {
                _ = advance()
            } else if ch == "/" && peekNth(1) == "/" {
                _ = advance()
                _ = advance()
                while let c = peek() {
                    if c == "\n" || c == "\r" {
                        break
                    }
                    _ = advance()
                }
            } else if ch == "/" && peekNth(1) == "*" {
                let start = here()
                _ = advance()
                _ = advance()
                var closed = false
                while let c = peek() {
                    if c == "*" && peekNth(1) == "/" {
                        _ = advance()
                        _ = advance()
                        closed = true
                        break
                    }
                    _ = advance()
                }
                if !closed {
                    throw errorSpan("unterminated block comment", spanSince(start))
                }
            } else if ch == "/" {
                throw errorHere("unexpected '/'")
            } else {
                return
            }
        }
    }

    fileprivate mutating func parseValue(depth: Int) throws -> Spanned<JsoncValue> {
        let start = here()
        guard let ch = peek() else {
            throw errorHere("expected a JSON value, found end of input")
        }
        let value: JsoncValue
        switch ch.value {
        case 0x7B: // '{'
            if depth >= MAX_DEPTH {
                throw errorHere("nesting is too deep")
            }
            value = try parseObject(depth: depth)
        case 0x5B: // '['
            if depth >= MAX_DEPTH {
                throw errorHere("nesting is too deep")
            }
            value = try parseArray(depth: depth)
        case 0x22: // '"'
            value = .string(try parseString())
        case 0x74: // 't'
            try parseLiteral("true")
            value = .bool(true)
        case 0x66: // 'f'
            try parseLiteral("false")
            value = .bool(false)
        case 0x6E: // 'n'
            try parseLiteral("null")
            value = .null
        case 0x2D: // '-'
            value = .number(try parseNumber())
        default:
            if Parser.isASCIIDigit(ch) {
                value = .number(try parseNumber())
            } else {
                throw errorHere("expected a JSON value")
            }
        }
        return Spanned(value: value, span: spanSince(start))
    }

    private mutating func parseLiteral(_ literal: String) throws {
        let start = here()
        for expected in literal.unicodeScalars {
            if peek() != expected {
                throw errorSpan(
                    "invalid literal, expected `\(literal)`",
                    spanSince(start)
                )
            }
            _ = advance()
        }
    }

    private mutating func parseNumber() throws -> JsoncNumber {
        let start = here()
        var raw = String()
        if peek() == "-" {
            if let ch = advance() {
                raw.unicodeScalars.append(ch)
            }
        }
        // Integer part: `0` alone or a non-zero digit followed by digits.
        if peek() == "0" {
            if let ch = advance() {
                raw.unicodeScalars.append(ch)
            }
            if let c = peek(), Parser.isASCIIDigit(c) {
                throw errorSpan("numbers may not have leading zeros", spanSince(start))
            }
        } else if let c = peek(), c.value >= 0x31 && c.value <= 0x39 {
            while let c = peek(), Parser.isASCIIDigit(c) {
                if let advanced = advance() {
                    raw.unicodeScalars.append(advanced)
                }
            }
        } else {
            throw errorSpan("expected a digit in number", spanSince(start))
        }
        if peek() == "." {
            if let ch = advance() {
                raw.unicodeScalars.append(ch)
            }
            guard let next = peek(), Parser.isASCIIDigit(next) else {
                throw errorSpan("expected a digit after decimal point", spanSince(start))
            }
            while let c = peek(), Parser.isASCIIDigit(c) {
                if let advanced = advance() {
                    raw.unicodeScalars.append(advanced)
                }
            }
        }
        if peek() == "e" || peek() == "E" {
            if let ch = advance() {
                raw.unicodeScalars.append(ch)
            }
            if peek() == "+" || peek() == "-" {
                if let ch = advance() {
                    raw.unicodeScalars.append(ch)
                }
            }
            guard let next = peek(), Parser.isASCIIDigit(next) else {
                throw errorSpan("expected a digit in exponent", spanSince(start))
            }
            while let c = peek(), Parser.isASCIIDigit(c) {
                if let advanced = advance() {
                    raw.unicodeScalars.append(advanced)
                }
            }
        }
        return JsoncNumber(raw: raw)
    }

    private mutating func parseString() throws -> String {
        let start = here()
        // Caller guarantees the current char is the opening quote.
        _ = advance()
        var out = String()
        while true {
            guard let c = peek() else {
                throw errorSpan("unterminated string", spanSince(start))
            }
            if c == "\"" {
                _ = advance()
                return out
            } else if c == "\\" {
                _ = advance()
                try parseEscape(stringStart: start, out: &out)
            } else if c.value < 0x20 {
                throw errorHere("unescaped control character in string")
            } else {
                out.unicodeScalars.append(c)
                _ = advance()
            }
        }
    }

    private mutating func parseEscape(
        stringStart: Location,
        out: inout String
    ) throws {
        guard let e = peek() else {
            throw errorSpan("unterminated string", spanSince(stringStart))
        }
        _ = advance()
        switch e.value {
        case 0x22: out.unicodeScalars.append("\"")
        case 0x5C: out.unicodeScalars.append("\\")
        case 0x2F: out.unicodeScalars.append("/")
        case 0x62: out.unicodeScalars.append("\u{08}")
        case 0x66: out.unicodeScalars.append("\u{0C}")
        case 0x6E: out.unicodeScalars.append("\n")
        case 0x72: out.unicodeScalars.append("\r")
        case 0x74: out.unicodeScalars.append("\t")
        case 0x75: // 'u'
            let first = try parseHex4(stringStart: stringStart)
            if first >= 0xD800 && first < 0xDC00 {
                // High surrogate: a low surrogate must follow.
                if peek() == "\\" && peekNth(1) == "u" {
                    _ = advance()
                    _ = advance()
                    let second = try parseHex4(stringStart: stringStart)
                    if !(second >= 0xDC00 && second < 0xE000) {
                        throw errorSpan(
                            "high surrogate not followed by a low surrogate",
                            spanSince(stringStart)
                        )
                    }
                    let combined = 0x10000
                        + ((UInt32(first) - 0xD800) << 10)
                        + (UInt32(second) - 0xDC00)
                    out.unicodeScalars.append(
                        Unicode.Scalar(combined) ?? Unicode.Scalar(0xFFFD)!
                    )
                } else {
                    throw errorSpan(
                        "lone high surrogate in string escape",
                        spanSince(stringStart)
                    )
                }
            } else if first >= 0xDC00 && first < 0xE000 {
                throw errorSpan(
                    "lone low surrogate in string escape",
                    spanSince(stringStart)
                )
            } else {
                out.unicodeScalars.append(
                    Unicode.Scalar(UInt32(first)) ?? Unicode.Scalar(0xFFFD)!
                )
            }
        default:
            throw errorSpan(
                "invalid string escape `\\\(String(e))`",
                spanSince(stringStart)
            )
        }
    }

    private mutating func parseHex4(stringStart: Location) throws -> UInt16 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let c = peek() else {
                throw errorSpan("unterminated string", spanSince(stringStart))
            }
            guard let digit = Parser.hexDigit(c) else {
                throw errorHere("invalid hex digit in \\u escape")
            }
            value = value * 16 + digit
            _ = advance()
        }
        return UInt16(value)
    }

    private mutating func parseArray(depth: Int) throws -> JsoncValue {
        _ = advance() // '['
        var items: [Spanned<JsoncValue>] = []
        try skipWSAndComments()
        if peek() == "]" {
            _ = advance()
            return .array(items)
        }
        while true {
            try skipWSAndComments()
            items.append(try parseValue(depth: depth + 1))
            try skipWSAndComments()
            if peek() == "," {
                _ = advance()
                try skipWSAndComments()
                if peek() == "]" {
                    // Trailing comma.
                    _ = advance()
                    return .array(items)
                }
            } else if peek() == "]" {
                _ = advance()
                return .array(items)
            } else {
                throw errorHere("expected ',' or ']' in array")
            }
        }
    }

    private mutating func parseObject(depth: Int) throws -> JsoncValue {
        _ = advance() // '{'
        var members: [JsoncMember] = []
        try skipWSAndComments()
        if peek() == "}" {
            _ = advance()
            return .object(members)
        }
        while true {
            try skipWSAndComments()
            let keyStart = here()
            if peek() != "\"" {
                throw errorHere("expected a string object key")
            }
            let keyText = try parseString()
            let keySpan = spanSince(keyStart)
            if let existing = members.first(where: { $0.key.value == keyText }) {
                throw JsoncError(
                    message: "duplicate key \"\(keyText)\" (first defined at line \(existing.value.span.startLine) column \(existing.value.span.startCol))",
                    span: keySpan
                )
            }
            let key = Spanned(value: keyText, span: keySpan)
            try skipWSAndComments()
            if peek() != ":" {
                throw errorHere("expected ':' after object key")
            }
            _ = advance()
            try skipWSAndComments()
            let value = try parseValue(depth: depth + 1)
            members.append(JsoncMember(key: key, value: value))
            try skipWSAndComments()
            if peek() == "," {
                _ = advance()
                try skipWSAndComments()
                if peek() == "}" {
                    // Trailing comma.
                    _ = advance()
                    return .object(members)
                }
            } else if peek() == "}" {
                _ = advance()
                return .object(members)
            } else {
                throw errorHere("expected ',' or '}' in object")
            }
        }
    }
}
