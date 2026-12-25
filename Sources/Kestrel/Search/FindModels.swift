import Foundation

/// In-buffer find/replace options (issue #37): case sensitivity,
/// whole-word boundaries (Unicode alphanumeric + `_`), and regex
/// mode with `^`/`$` as line anchors.
///
/// Both the in-file find path (via `KestrelEditor`'s find engine) and
/// project search (via `KestrelSearch` / `KestrelRegex`) use the same
/// linear-time regex dialect. Patterns the linear-time engine rejects
/// (lookaround, backreferences) are invalid in both paths rather than
/// falling back to another engine.
public struct FindOptions: Equatable {
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public var useRegex: Bool

    public init(caseSensitive: Bool = false, wholeWord: Bool = false, useRegex: Bool = false) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.useRegex = useRegex
    }
}

/// Errors the find/project-replace APIs report without touching text.
public enum FindError: Error, Equatable {
    case invalidRegex(String)
}

/// One find occurrence: a Character range in the searched text,
/// the matched substring, and its 0-based line/character column
/// (the editor's coordinates, via `EditorFrameBuilder` line
/// splitting, so `\r\n` and lone `\r` breaks agree everywhere).
public struct FindMatch: Equatable {
    public var range: Range<Int>
    public var matchedText: String
    public var line: Int
    public var column: Int

    public init(range: Range<Int>, matchedText: String, line: Int, column: Int) {
        self.range = range
        self.matchedText = matchedText
        self.line = line
        self.column = column
    }
}

/// Hard cap on collected matches, so a pathological pattern
/// (`x*` over a huge file) cannot exhaust memory building the
/// match list ahead of the UI's highlight cap.
public enum FindLimits {
    public static let maxMatches = 100_000
}

/// Match navigation indices shared by the find bar and its tests:
/// containing/after, next (wrapping), and previous (wrapping).
public enum FindNavigation {
    /// Index of the match the caret is inside (including at its
    /// end, where a just-revealed match leaves the caret), else the
    /// first match starting after the caret, else — wrapping, like
    /// editors do when find opens past the last match — the first
    /// match. Nil when there are no matches.
    public static func indexOfMatch(containingOrAfter caret: Int, in matches: [FindMatch]) -> Int? {
        for (index, match) in matches.enumerated() {
            if caret >= match.range.lowerBound, caret <= match.range.upperBound {
                return index
            }
            if match.range.lowerBound > caret {
                return index
            }
        }
        return matches.isEmpty ? nil : 0
    }

    /// The match after `current` (or the first when `current` is
    /// nil), wrapping at the end. Nil when there are no matches.
    public static func indexOfMatch(after current: Int?, in matches: [FindMatch]) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let current, matches.indices.contains(current) else { return 0 }
        return (current + 1) % matches.count
    }

    /// The match before `current` (or the last when `current` is
    /// nil), wrapping at the start. Nil when there are no matches.
    public static func indexOfMatch(before current: Int?, in matches: [FindMatch]) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let current, matches.indices.contains(current) else { return matches.count - 1 }
        return (current - 1 + matches.count) % matches.count
    }
}
