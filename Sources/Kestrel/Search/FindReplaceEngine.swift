import Foundation

/// In-buffer find/replace options (issue #37), mirroring
/// `FindOptions` in kestrel-core's `crates/editor/src/find.rs`
/// (core PR #92): case sensitivity, whole-word boundaries (Unicode
/// alphanumeric + `_`), and regex mode with `^`/`$` as line anchors.
///
/// Swift mirror, like `EditorKeyCommands` and the task model. The
/// in-file find bar now runs on the core C ABI first (core #530,
/// via `EditorFindEngine`, issue #54); this mirror remains the
/// fallback when core cannot run and still backs project search
/// (which walks files, not a buffer), on the same Character-index
/// units the editor view uses. The semantics pinned by
/// `FindReplaceTests` (non-overlapping leftmost matches,
/// zero-length regex matches, `$1`/`${name}`/`$$` capture
/// expansion) are the core contract both engines follow.
///
/// Known divergences from the Rust `regex` crate: ICU accepts
/// backreferences/lookaround that Rust rejects, and case folding
/// uses Foundation's simple folding rather than the core's
/// offset-remapping full folding (the `İ` expansion edge). Match
/// ranges are always exact against the original text.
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

/// Errors the find engine can report without touching the text.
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

/// Pure find/replace over a document string: compile the query,
/// enumerate non-overlapping matches left to right, and splice
/// replacements (regex capture expansion in regex mode, verbatim
/// insertion in literal mode). No view or model state lives here,
/// so every rule is unit-testable without a window.
public enum FindReplaceEngine {
    /// Hard cap on collected matches, so a pathological pattern
    /// (`x*` over a huge file) cannot exhaust memory building the
    /// match list ahead of the UI's highlight cap.
    public static let maxMatches = 100_000

    /// One raw occurrence before line/column decoration; `result`
    /// carries the regex match for capture expansion (regex mode
    /// only, nil for literals).
    private struct Occurrence {
        var range: Range<Int>
        var result: NSTextCheckingResult?
    }

    // MARK: - Finding

    /// All non-overlapping matches of `query` in `text`, left to
    /// right. An empty query matches nothing (the find bar shows
    /// "No results" rather than an error for a blank field); an
    /// invalid regex throws `FindError.invalidRegex`.
    public static func findAll(query: String, options: FindOptions, in text: String) throws -> [FindMatch] {
        guard !query.isEmpty else { return [] }
        let occurrences = try occurrences(query: query, options: options, in: text)
        let chars = Array(text)
        let lines = EditorFrameBuilder().splitLines(text)
        var matches: [FindMatch] = []
        matches.reserveCapacity(occurrences.count)
        var lineIndex = 0
        for occurrence in occurrences {
            let lower = occurrence.range.lowerBound
            while lineIndex + 1 < lines.count, lines[lineIndex + 1].startCharIndex <= lower {
                lineIndex += 1
            }
            let lineStart = lines.isEmpty ? 0 : lines[min(lineIndex, lines.count - 1)].startCharIndex
            matches.append(FindMatch(
                range: occurrence.range,
                matchedText: String(chars[occurrence.range]),
                line: min(lineIndex, max(0, lines.count - 1)),
                column: max(0, lower - lineStart)))
        }
        return matches
    }

    /// Validates that `query` compiles under `options` (the project
    /// search transport calls this before walking any files, so an
    /// invalid regex fails fast instead of after a scan).
    public static func validate(query: String, options: FindOptions) throws {
        guard !query.isEmpty, options.useRegex else { return }
        _ = try compiledRegex(query, options: options)
    }

    // MARK: - Navigation indices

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

    // MARK: - Replacing

    /// The insertion text for replacing `match` inside `text`:
    /// capture expansion (`$1`, `${name}`, `$0`, `$$`) in regex
    /// mode, the replacement verbatim in literal mode. Falls back
    /// to the matched text when the match no longer resolves in
    /// `text` (stale match from before an edit), mirroring the
    /// core's documented fallback.
    public static func expandedReplacement(
        for match: FindMatch, in text: String,
        query: String, replacement: String, options: FindOptions
    ) throws -> String {
        guard options.useRegex else { return replacement }
        let found = try occurrences(query: query, options: options, in: text)
        for occurrence in found where occurrence.range == match.range {
            if let result = occurrence.result {
                let regex = try compiledRegex(query, options: options)
                return expandReplacement(
                    template: replacement, result: result, in: text, regex: regex)
            }
            break
        }
        return match.matchedText
    }

    /// Replaces every occurrence in one pass, returning the new
    /// text and the number of replacements. One call produces one
    /// editor edit (the caller applies it as a single undo step,
    /// matching the core's one-transaction `replace_all`).
    public static func replaceAll(
        in text: String, query: String, replacement: String, options: FindOptions
    ) throws -> (text: String, count: Int) {
        guard !query.isEmpty else { return (text, 0) }
        let found = try occurrences(query: query, options: options, in: text)
        guard !found.isEmpty else { return (text, 0) }
        let regex = options.useRegex ? try compiledRegex(query, options: options) : nil
        var edits: [(range: Range<Int>, insertion: String)] = []
        edits.reserveCapacity(found.count)
        for occurrence in found {
            let insertion: String
            if let result = occurrence.result, let regex {
                insertion = expandReplacement(
                    template: replacement, result: result, in: text, regex: regex)
            } else {
                insertion = replacement
            }
            edits.append((occurrence.range, insertion))
        }
        return (applyingEdits(edits, in: text), edits.count)
    }

    /// Splices non-overlapping, ascending edits into `text`.
    private static func applyingEdits(_ edits: [(range: Range<Int>, insertion: String)], in text: String) -> String {
        let chars = Array(text)
        var result = ""
        result.reserveCapacity(max(0, chars.count))
        var cursor = 0
        for edit in edits {
            guard edit.range.lowerBound >= cursor else { continue }
            result += String(chars[cursor..<edit.range.lowerBound])
            result += edit.insertion
            cursor = edit.range.upperBound
        }
        result += String(chars[cursor..<chars.count])
        return result
    }

    // MARK: - Occurrence enumeration

    private static func occurrences(query: String, options: FindOptions, in text: String) throws -> [Occurrence] {
        if options.useRegex {
            return try regexOccurrences(query: query, options: options, in: text)
        }
        return literalOccurrences(query: query, options: options, in: text)
    }

    private static func literalOccurrences(query: String, options: FindOptions, in text: String) -> [Occurrence] {
        let nsText = text as NSString
        let map = UTF16OffsetMap(text)
        let chars = Array(text)
        let compareOptions: NSString.CompareOptions = options.caseSensitive ? [] : [.caseInsensitive]
        var found: [Occurrence] = []
        var searchRange = NSRange(location: 0, length: nsText.length)
        while searchRange.location < nsText.length, found.count < maxMatches {
            let hit = nsText.range(of: query, options: compareOptions, range: searchRange)
            guard hit.location != NSNotFound else { break }
            let charRange = map.charRange(
                forUTF16Range: hit.lowerBound..<hit.upperBound)
            if !options.wholeWord || isWholeWord(charRange: charRange, in: chars) {
                found.append(Occurrence(range: charRange, result: nil))
            }
            // Non-overlapping: resume past this match. The query is
            // non-empty, so `hit.length` >= 1 and this terminates.
            let next = hit.location + max(1, hit.length)
            guard next <= nsText.length else { break }
            searchRange = NSRange(location: next, length: nsText.length - next)
        }
        return found
    }

    private static func regexOccurrences(query: String, options: FindOptions, in text: String) throws -> [Occurrence] {
        let regex = try compiledRegex(query, options: options)
        let nsText = text as NSString
        let map = UTF16OffsetMap(text)
        let chars = Array(text)
        let results = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var found: [Occurrence] = []
        for result in results.prefix(maxMatches) {
            let charRange = map.charRange(
                forUTF16Range: result.range.lowerBound..<result.range.upperBound)
            if options.wholeWord, !isWholeWord(charRange: charRange, in: chars) {
                continue
            }
            found.append(Occurrence(range: charRange, result: result))
        }
        return found
    }

    private static func compiledRegex(_ query: String, options: FindOptions) throws -> NSRegularExpression {
        var regexOptions: NSRegularExpression.Options = [.anchorsMatchLines]
        if !options.caseSensitive {
            regexOptions.insert(.caseInsensitive)
        }
        do {
            // `^`/`$` as line anchors, like the core's regex mode.
            // ICU dot does not match line terminators by default,
            // matching the Rust regex crate's `.` behaviour.
            return try NSRegularExpression(pattern: query, options: regexOptions)
        } catch {
            throw FindError.invalidRegex(error.localizedDescription)
        }
    }

    /// Capture-group names of a pattern, in group order (nil for
    /// unnamed groups). `NSRegularExpression` exposes no names
    /// API, so the pattern is scanned: escapes and character
    /// classes are skipped, plain `(` counts as capturing, and
    /// `(?<name>` / `(?P<name>` record their name (`(?<=`/`(?<!`
    /// lookbehinds are not groups). Exotic constructs (conditionals,
    /// comments) simply miscount — expansion for those patterns
    /// degrades to the numeric groups, never a crash.
    private static func captureGroupNames(in pattern: String) -> [String?] {
        let chars = Array(pattern)
        var groups: [String?] = []
        var inClass = false
        var i = 0
        while i < chars.count {
            let char = chars[i]
            if char == "\\" {
                i += 2
                continue
            }
            if inClass {
                if char == "]" { inClass = false }
                i += 1
                continue
            }
            if char == "[" {
                inClass = true
                i += 1
                continue
            }
            if char == "(" {
                if i + 1 < chars.count, chars[i + 1] == "?" {
                    var nameStart: Int?
                    if i + 2 < chars.count, chars[i + 2] == "<",
                       i + 3 < chars.count, chars[i + 3] != "=", chars[i + 3] != "!" {
                        nameStart = i + 3
                    } else if i + 3 < chars.count, chars[i + 2] == "P", chars[i + 3] == "<" {
                        nameStart = i + 4
                    }
                    if let nameStart {
                        var end = nameStart
                        while end < chars.count, chars[end] != ">" {
                            end += 1
                        }
                        if end < chars.count {
                            groups.append(String(chars[nameStart..<end]))
                            i = end + 1
                            continue
                        }
                    }
                } else {
                    groups.append(nil)
                }
            }
            i += 1
        }
        return groups
    }

    /// Expands a replacement template against one regex match:
    /// `$name` / `${name}` capture references (numeric names are
    /// group indices, `$0` the whole match), `$$` a literal
    /// dollar, and a `$` before anything else stays literal.
    /// Unknown or non-participating groups expand to empty.
    /// Mirrors the core's expansion rule — ICU's own template
    /// syntax supports neither `$$` escapes nor `${name}`, hence
    /// expanding by hand.
    private static func expandReplacement(
        template: String, result: NSTextCheckingResult,
        in text: String, regex: NSRegularExpression
    ) -> String {
        let nsText = text as NSString
        let groupNames = captureGroupNames(in: regex.pattern)
        func groupText(name: String) -> String {
            let index: Int
            if !name.isEmpty, name.allSatisfy({ $0.isNumber }), let numeric = Int(name) {
                index = numeric
            } else if let groupIndex = groupNames.firstIndex(where: { $0 == name }) {
                index = groupIndex + 1
            } else {
                return ""
            }
            guard index >= 0, index < result.numberOfRanges else { return "" }
            let range = result.range(at: index)
            guard range.location != NSNotFound else { return "" }
            return nsText.substring(with: range)
        }
        var expanded = ""
        var position = template.startIndex
        while position < template.endIndex {
            let char = template[position]
            guard char == "$" else {
                expanded.append(char)
                position = template.index(after: position)
                continue
            }
            let next = template.index(after: position)
            guard next < template.endIndex else {
                expanded.append("$")
                break
            }
            let nextChar = template[next]
            if nextChar == "$" {
                expanded.append("$")
                position = template.index(after: next)
            } else if nextChar == "{" {
                let nameStart = template.index(after: next)
                var nameEnd = nameStart
                while nameEnd < template.endIndex, template[nameEnd] != "}" {
                    nameEnd = template.index(after: nameEnd)
                }
                if nameEnd < template.endIndex {
                    expanded += groupText(name: String(template[nameStart..<nameEnd]))
                    position = template.index(after: nameEnd)
                } else {
                    expanded.append("$")
                    position = next
                }
            } else if nextChar.isLetter || nextChar.isNumber || nextChar == "_" {
                var nameEnd = next
                while nameEnd < template.endIndex {
                    let nameChar = template[nameEnd]
                    guard nameChar.isLetter || nameChar.isNumber || nameChar == "_" else { break }
                    nameEnd = template.index(after: nameEnd)
                }
                expanded += groupText(name: String(template[next..<nameEnd]))
                position = nameEnd
            } else {
                expanded.append("$")
                position = next
            }
        }
        return expanded
    }

    /// Word-character boundary check (Unicode alphanumeric + `_`,
    /// the core's definition): the characters either side of the
    /// match must not be word characters.
    private static func isWholeWord(charRange: Range<Int>, in chars: [Character]) -> Bool {
        if charRange.lowerBound > 0, isWordCharacter(chars[charRange.lowerBound - 1]) {
            return false
        }
        if charRange.upperBound < chars.count, isWordCharacter(chars[charRange.upperBound]) {
            return false
        }
        return true
    }

    private static func isWordCharacter(_ char: Character) -> Bool {
        char == "_" || char.isLetter || char.isNumber
    }
}
