// KestrelRegex — Swift API over the Blood linear-time regex engine.
//
// Public value types: RegexOptions, RegexError, Regex, RegexMatch,
// RegexCapture. Matching is over Unicode scalar offsets and never
// backtracks; see Regex.swift for the API contract.

/// Typed error for pattern compilation failures.
public enum RegexError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The pattern is invalid or uses a construct outside the supported
    /// Rust `regex` dialect subset (look-around, backreferences, ...).
    case invalidPattern(String)

    public var description: String {
        switch self {
        case .invalidPattern(let message):
            return "invalid regex: \(message)"
        }
    }
}

/// Compile-time options for `Regex`. Inline flags in the pattern can
/// override these inside the pattern (and are restored at group close).
public struct RegexOptions: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// `(?i)`: Unicode simple case folding (ASCII fast path).
    public static let caseInsensitive = RegexOptions(rawValue: 1 << 0)
    /// `(?m)`: `^`/`$` are line anchors (default; matches the editor's
    /// `RegexBuilder::multi_line(true)` usage).
    public static let multiLine = RegexOptions(rawValue: 1 << 1)
    /// `(?s)`: `.` also matches `\n`.
    public static let dotMatchesNewline = RegexOptions(rawValue: 1 << 2)
    /// `(?x)`: ignore whitespace and `#` line comments outside escapes.
    public static let ignoreWhitespace = RegexOptions(rawValue: 1 << 3)

    /// Default options: multi-line line anchors, matching `editor/find.rs`
    /// which builds every find/search regex with `.multi_line(true)`.
    public static let defaultOptions: RegexOptions = [.multiLine]
}

/// A single capture group (or group 0, the whole match). Offsets are in
/// Unicode scalars (not UTF-8 bytes or UTF-16 code units).
public struct RegexCapture: Sendable, Equatable {
    public let start: Int
    public let end: Int
    public let text: String

    public init(start: Int, end: Int, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    public var range: Range<Int> { start..<end }
}

/// One match of a `Regex`, with its capture groups. `captures[0]` is the
/// whole match; `captures[1...]` are the capturing groups in opening
/// parenthesis order. Non-participating groups are `nil`.
public struct RegexMatch: Sendable, Equatable {
    public let start: Int
    public let end: Int
    public let text: String
    public let captures: [RegexCapture?]
    public let named: [String: RegexCapture]

    public init(
        start: Int,
        end: Int,
        text: String,
        captures: [RegexCapture?],
        named: [String: RegexCapture]
    ) {
        self.start = start
        self.end = end
        self.text = text
        self.captures = captures
        self.named = named
    }

    public var range: Range<Int> { start..<end }

    /// Capture group by index; out-of-range indices return `nil`.
    public subscript(index: Int) -> RegexCapture? {
        guard index >= 0 && index < captures.count else { return nil }
        return captures[index]
    }

    /// Named capture group; unknown names return `nil`.
    public subscript(name: String) -> RegexCapture? {
        named[name]
    }
}

/// Iterator yielding non-overlapping leftmost-first matches using the
/// exact `Regex::find_iter` rules: a zero-length match advances one
/// scalar, and a zero-length match immediately after a non-empty match
/// ending at the same offset is suppressed.
public struct RegexMatchIterator: IteratorProtocol, Sequence, Sendable {
    private let regex: Regex
    let bytes: [UInt8]
    private var atScalar: Int
    private var atByte: Int
    private var lastMatchEnd: Int?
    private var finished: Bool
    private var slots: [UInt64]

    init(regex: Regex, bytes: [UInt8], atScalar: Int, atByte: Int) {
        self.regex = regex
        self.bytes = bytes
        self.atScalar = atScalar
        self.atByte = atByte
        self.lastMatchEnd = nil
        self.finished = false
        self.slots = [UInt64](repeating: 0, count: 2 * (regex.captureCount + 1))
    }

    public func makeIterator() -> RegexMatchIterator {
        self
    }

    public mutating func next() -> RegexMatch? {
        guard let (match, _, _) = nextWithBytes() else { return nil }
        return match
    }

    /// Internal raw step returning the match and its UTF-8 byte span.
    mutating func nextWithBytes() -> (RegexMatch, Int, Int)? {
        if finished { return nil }
        while true {
            guard regex.rawSearch(bytes: bytes, fromByte: atByte, fromScalar: atScalar, slots: &slots) else {
                finished = true
                return nil
            }
            let startScalar = Int(slots[0] >> 32)
            let endScalar = Int(slots[1] >> 32)
            let startByte = Int(slots[0] & 0xFFFF_FFFF)
            let endByte = Int(slots[1] & 0xFFFF_FFFF)
            if startScalar == endScalar, let last = lastMatchEnd, last == endScalar {
                if endByte >= bytes.count {
                    finished = true
                    return nil
                }
                atByte = endByte + utf8ScalarLength(bytes[endByte])
                atScalar = endScalar + 1
                continue
            }
            lastMatchEnd = endScalar
            if endByte >= bytes.count {
                finished = true
            } else if startScalar == endScalar {
                atByte = endByte + utf8ScalarLength(bytes[endByte])
                atScalar = endScalar + 1
            } else {
                atByte = endByte
                atScalar = endScalar
            }
            return (regex.makeMatch(bytes: bytes, slots: slots), startByte, endByte)
        }
    }
}

@inline(__always)
func utf8ScalarLength(_ first: UInt8) -> Int {
    if first < 0x80 { return 1 }
    if (first & 0xE0) == 0xC0 { return 2 }
    if (first & 0xF0) == 0xE0 { return 3 }
    if (first & 0xF8) == 0xF0 { return 4 }
    return 1
}

/// Byte offset and clamped scalar offset for a scalar offset into `bytes`.
func byteOffsetForScalar<C: RandomAccessCollection>(bytes: C, target: Int) -> (byte: Int, scalar: Int) where C.Element == UInt8, C.Index == Int {
    if target <= 0 { return (0, 0) }
    let count = bytes.count
    var byte = 0
    var scalar = 0
    while byte < count && scalar < target {
        byte += utf8ScalarLength(bytes[byte])
        scalar += 1
    }
    return (byte, scalar)
}
