import Foundation
import KestrelBuffer
import KestrelEditor

/// Errors `CoreFindEngine` reports to the find UI (issue #54).
enum CoreFindError: Error, Equatable {
    /// The engine could not run: the caller falls back to the Swift
    /// mirror engine.
    case unavailable
    /// The pattern does not compile under the linear-time regex engine
    /// (or is empty with regex mode on): surface the find bar's
    /// invalid-pattern state rather than silently switching engines.
    case invalidPattern
}

/// Native Swift in-file find/replace over the shell document text,
/// backed by `KestrelEditor`'s find/replace engine (Rust-compatible
/// linear-time regex dialect). Translates the engine's scalar offsets
/// back into the shell's `Character` ranges and `FindMatch` coordinates.
///
/// The Swift `FindReplaceEngine` mirror stays as the fallback for
/// project search (which walks files rather than an editor buffer).
/// Semantics differences are the engine's by design: patterns the
/// linear-time engine rejects (lookaround, backreferences) are invalid
/// here even though the ICU-backed mirror accepts them, and whole-word
/// boundaries and capture expansion (`$1`, `${name}`, `$$`) follow it.
enum CoreFindEngine {
    private static func engineOptions(_ options: FindOptions) -> KestrelEditor.FindOptions {
        KestrelEditor.FindOptions(
            caseSensitive: options.caseSensitive,
            wholeWord: options.wholeWord,
            regex: options.useRegex)
    }

    private static func mapError(_ error: Error) -> CoreFindError {
        if let findError = error as? KestrelEditor.FindError {
            switch findError {
            case .invalidRegex, .emptyQuery:
                return .invalidPattern
            case .edit:
                return .unavailable
            }
        }
        return .unavailable
    }

    /// Enumerates every non-overlapping match of `query` in `text`,
    /// left to right, capped at `FindReplaceEngine.maxMatches`.
    static func findAll(
        query: String, options: FindOptions, in text: String
    ) throws -> [FindMatch] {
        guard !query.isEmpty else { return [] }
        let buffer = Buffer(text: text)
        var iterator: FindIterator
        do {
            iterator = try KestrelEditor.findIter(buffer, query, engineOptions(options))
        } catch {
            throw mapError(error)
        }
        let offsetMap = UTF16OffsetMap(text)
        let chars = Array(text)
        let lines = EditorFrameBuilder().splitLines(text)
        var matches: [FindMatch] = []
        var lineIndex = 0
        while matches.count < FindReplaceEngine.maxMatches,
            let found = iterator.nextMatch()
        {
            let start16 = buffer.charToUTF16(found.range.lowerBound)
            let end16 = buffer.charToUTF16(found.range.upperBound)
            let range = offsetMap.charRange(forUTF16Range: start16..<end16)
            while lineIndex + 1 < lines.count,
                lines[lineIndex + 1].startCharIndex <= range.lowerBound
            {
                lineIndex += 1
            }
            let lineStart =
                lines.isEmpty ? 0 : lines[min(lineIndex, lines.count - 1)].startCharIndex
            matches.append(
                FindMatch(
                    range: range,
                    matchedText: range.isEmpty ? "" : String(chars[range]),
                    line: min(lineIndex, max(0, lines.count - 1)),
                    column: max(0, range.lowerBound - lineStart)))
        }
        return matches
    }

    /// Replaces every occurrence in one transaction and returns the
    /// resulting text plus the replacement count — applied by the caller
    /// as one shell edit.
    static func replaceAll(
        in text: String, query: String, replacement: String, options: FindOptions
    ) throws -> (text: String, count: Int) {
        guard !query.isEmpty else { return (text, 0) }
        var buffer = Buffer(text: text)
        let outcome: ReplaceOutcome
        do {
            outcome = try KestrelEditor.replaceAll(
                &buffer, query, engineOptions(options), replacement)
        } catch {
            throw mapError(error)
        }
        let newText = buffer.slice(0..<buffer.lenChars)
        return (newText, outcome.replacements)
    }

    /// The edit for replacing one current match: runs the engine's
    /// replace-next at the match start and diffs the resulting text
    /// against the original to recover the single `(range, insertion)`
    /// edit in Character units. Nil when the match no longer resolves.
    static func replacementEdit(
        for match: FindMatch, in text: String,
        query: String, replacement: String, options: FindOptions
    ) throws -> (range: Range<Int>, insertion: String)? {
        var buffer = Buffer(text: text)
        let offsetMap = UTF16OffsetMap(text)
        let match16 = offsetMap.utf16Offset(forCharIndex: match.range.lowerBound)
            ..< offsetMap.utf16Offset(forCharIndex: match.range.upperBound)
        let startChar = buffer.utf16ToChar(match16.lowerBound)
        let outcome: ReplaceOutcome?
        do {
            outcome = try KestrelEditor.replaceNext(
                &buffer, query, engineOptions(options), replacement,
                fromChar: startChar, wrap: false)
        } catch {
            throw mapError(error)
        }
        guard let outcome, outcome.replacements > 0 else { return nil }
        let newText = buffer.slice(0..<buffer.lenChars)
        return textEdit(from: text, to: newText)
    }

    /// The single Character-range edit turning `old` into `new`
    /// (common prefix/suffix trim). Used to present a buffer mutation
    /// as one undoable shell edit.
    static func textEdit(
        from old: String, to new: String
    ) -> (range: Range<Int>, insertion: String)? {
        let oldChars = Array(old)
        let newChars = Array(new)
        var prefix = 0
        let limit = min(oldChars.count, newChars.count)
        while prefix < limit, oldChars[prefix] == newChars[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < limit - prefix,
            oldChars[oldChars.count - 1 - suffix]
                == newChars[newChars.count - 1 - suffix]
        {
            suffix += 1
        }
        let range = prefix..<(oldChars.count - suffix)
        let insertion = String(newChars[prefix..<(newChars.count - suffix)])
        return (range, insertion)
    }
}
