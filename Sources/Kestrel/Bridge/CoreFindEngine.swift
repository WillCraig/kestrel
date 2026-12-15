import Foundation

/// Errors `CoreFindEngine` reports to the find UI (issue #54).
enum CoreFindError: Error, Equatable {
    /// The core editor could not run (inert handle or a core
    /// failure): the caller falls back to the Swift mirror engine.
    case unavailable
    /// The pattern does not compile under the core's regex engine
    /// (or is empty with regex mode on): surface the find bar's
    /// invalid-pattern state rather than silently switching engines.
    case invalidPattern
}

/// Core-backed in-file find/replace (core #530, issue #54): runs
/// the pinned kestrel-core find/replace C ABI
/// (`kestrel_editor_find_next/prev/count`,
/// `kestrel_editor_replace_next/all`) over an ephemeral shadow
/// editor seeded with the document text — the same oracle pattern
/// as `CoreExternalClassifier` — and translates the core's UTF-16
/// ranges back into the shell's `Character` ranges and
/// `FindMatch` coordinates.
///
/// The Swift `FindReplaceEngine` mirror stays as the fallback for
/// when core cannot run (and for project search, which walks files
/// rather than an editor buffer). Semantics differences are the
/// core's by design: patterns core's Rust `regex` crate rejects
/// (lookaround, backreferences) are invalid here even though the
/// ICU-backed mirror accepts them, and whole-word boundaries and
/// capture expansion (`$1`, `${name}`, `$$`) follow core.
enum CoreFindEngine {
    /// Cached shadow editor for `findAll`, kept alive across
    /// refreshes with its text (wave-2C S3): an unchanged text
    /// reuses the handle outright, an edited text syncs by the
    /// one diff-scoped paste (`KestrelEditorHandle.syncText`)
    /// instead of reseeding a fresh editor per keystroke.
    /// `findAll` never mutates the buffer (selection moves only,
    /// reset explicitly per step below), so reuse cannot leak
    /// state between searches; the mutating replace calls keep
    /// their own one-shot handles. Main-thread only, like every
    /// core handle.
    private static var cachedHandle: KestrelEditorHandle?
    private static var cachedHandleText: String?

    private static func reusableHandle(forText text: String) throws -> KestrelEditorHandle {
        if let handle = cachedHandle, handle.isOpen, let cached = cachedHandleText {
            if cached == text { return handle }
            if handle.syncText(from: cached, to: text) {
                cachedHandleText = text
                return handle
            }
        }
        cachedHandle?.close()
        let fresh = KestrelEditorHandle(text: text)
        guard fresh.isOpen else { throw CoreFindError.unavailable }
        cachedHandle = fresh
        cachedHandleText = text
        return fresh
    }

    /// Enumerates every non-overlapping match of `query` in `text`,
    /// left to right, by stepping `kestrel_editor_find_next` from
    /// an explicit selection anchor (so zero-length regex matches
    /// still advance). Capped at `FindReplaceEngine.maxMatches`,
    /// matching the mirror's collection cap.
    static func findAll(
        query: String, options: FindOptions, in text: String
    ) throws -> [FindMatch] {
        guard !query.isEmpty else { return [] }
        let handle = try reusableHandle(forText: text)

        let offsetMap = UTF16OffsetMap(text)
        let chars = Array(text)
        let lines = EditorFrameBuilder().splitLines(text)
        var matches: [FindMatch] = []
        var minimumStartUTF16 = 0
        var lineIndex = 0
        while matches.count < FindReplaceEngine.maxMatches {
            // Anchor the search explicitly: find_next searches at
            // or after the selection head, so rewinding the caret
            // to `minimumStartUTF16` makes each step independent
            // of where the previous match left the selection
            // (and guarantees progress past zero-length matches).
            guard handle.setSelectionUTF16(
                minimumStartUTF16..<minimumStartUTF16)
            else { throw CoreFindError.unavailable }
            switch handle.findNext(pattern: query, options: options, wrap: false) {
            case .match(let utf16Range):
                guard utf16Range.lowerBound >= minimumStartUTF16 else {
                    // Core should never step backwards from the
                    // anchor; stop rather than loop.
                    return matches
                }
                let range = offsetMap.charRange(forUTF16Range: utf16Range)
                while lineIndex + 1 < lines.count,
                      lines[lineIndex + 1].startCharIndex <= range.lowerBound {
                    lineIndex += 1
                }
                let lineStart = lines.isEmpty
                    ? 0
                    : lines[min(lineIndex, lines.count - 1)].startCharIndex
                matches.append(FindMatch(
                    range: range,
                    matchedText: range.isEmpty
                        ? ""
                        : String(chars[range]),
                    line: min(lineIndex, max(0, lines.count - 1)),
                    column: max(0, range.lowerBound - lineStart)))
                // Non-overlapping: resume past this match (+1 past
                // a zero-length match, like a regex iterator).
                minimumStartUTF16 = utf16Range.upperBound
                    + (utf16Range.isEmpty ? 1 : 0)
                if minimumStartUTF16 > offsetMap.utf16Count { return matches }
            case .noMatch:
                return matches
            case .invalidPattern:
                throw CoreFindError.invalidPattern
            case .failed:
                throw CoreFindError.unavailable
            }
        }
        return matches
    }

    /// Replaces every occurrence via `kestrel_editor_replace_all`
    /// and reads the resulting text back — one core undo step,
    /// applied by the caller as one shell edit.
    static func replaceAll(
        in text: String, query: String, replacement: String, options: FindOptions
    ) throws -> (text: String, count: Int) {
        guard !query.isEmpty else { return (text, 0) }
        let handle = KestrelEditorHandle(text: text)
        guard handle.isOpen else { throw CoreFindError.unavailable }
        switch handle.replaceAll(
            pattern: query, options: options, replacement: replacement) {
        case .replaced(let count):
            guard let newText = handle.text else {
                throw CoreFindError.unavailable
            }
            return (newText, count)
        case .invalidPattern:
            throw CoreFindError.invalidPattern
        case .failed:
            throw CoreFindError.unavailable
        }
    }

    /// The edit for replacing one current match: seeds core with
    /// `text`, selects `match`, runs `kestrel_editor_replace_next`
    /// (which replaces a selection sitting on a match), then diffs
    /// the read-back text against the original to recover the
    /// single `(range, insertion)` edit in Character units. Nil
    /// when the match no longer resolves (core replaced nothing).
    static func replacementEdit(
        for match: FindMatch, in text: String,
        query: String, replacement: String, options: FindOptions
    ) throws -> (range: Range<Int>, insertion: String)? {
        let handle = KestrelEditorHandle(text: text)
        guard handle.isOpen else { throw CoreFindError.unavailable }
        let offsetMap = UTF16OffsetMap(text)
        let matchUTF16 = offsetMap.utf16Offset(forCharIndex: match.range.lowerBound)
            ..< offsetMap.utf16Offset(forCharIndex: match.range.upperBound)
        guard handle.setSelectionUTF16(matchUTF16) else {
            throw CoreFindError.unavailable
        }
        switch handle.replaceNext(
            pattern: query, options: options, replacement: replacement,
            wrap: false) {
        case .replaced(0):
            return nil
        case .replaced:
            guard let newText = handle.text else {
                throw CoreFindError.unavailable
            }
            return textEdit(from: text, to: newText)
        case .invalidPattern:
            throw CoreFindError.invalidPattern
        case .failed:
            throw CoreFindError.unavailable
        }
    }

    /// The single Character-range edit turning `old` into `new`
    /// (common prefix/suffix trim). Used to present a core-buffer
    /// mutation as one undoable shell edit.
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
                == newChars[newChars.count - 1 - suffix] {
            suffix += 1
        }
        let range = prefix..<(oldChars.count - suffix)
        let insertion = String(newChars[prefix..<(newChars.count - suffix)])
        return (range, insertion)
    }
}
