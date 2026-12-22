// KestrelRegex — linear-time bytecode regex engine (Thompson NFA / PikeVM).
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
    private let scalars: [Unicode.Scalar]
    private var at: Int
    private var lastMatchEnd: Int?
    private var finished: Bool

    init(regex: Regex, scalars: [Unicode.Scalar], from: Int) {
        self.regex = regex
        self.scalars = scalars
        self.at = Swift.min(Swift.max(from, 0), scalars.count)
        self.lastMatchEnd = nil
        self.finished = false
    }

    public func makeIterator() -> RegexMatchIterator {
        self
    }

    public mutating func next() -> RegexMatch? {
        if finished { return nil }
        let n = scalars.count
        while at <= n {
            guard let slots = regex.rawSearch(scalars: scalars, from: at) else {
                finished = true
                return nil
            }
            let start = slots[0]
            let end = slots[1]
            if start == end, let last = lastMatchEnd, last == end {
                if end >= n {
                    finished = true
                    return nil
                }
                at = end + 1
                continue
            }
            lastMatchEnd = end
            if end >= n {
                finished = true
            } else if start == end {
                at = end + 1
            } else {
                at = end
            }
            return regex.makeMatch(slots: slots, scalars: scalars)
        }
        finished = true
        return nil
    }
}
