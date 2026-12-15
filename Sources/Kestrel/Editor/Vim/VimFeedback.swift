import Foundation

/// Vim feedback polish (issue #51): the shell-side planners that
/// turn pinned core exports into the status-bar search count and
/// the highlightedyank flash. Engine semantics stay in
/// kestrel-core; these are pure functions of the snapshot fields
/// the pinned `kestrel_vim_status` / effects JSON already carry.

/// One `N of M` search-match position for the Vim status area.
public struct VimSearchMatchCount: Equatable {
    /// 1-based ordinal of the current match.
    public var current: Int
    /// Total number of matches.
    public var total: Int

    public init(current: Int, total: Int) {
        self.current = current
        self.total = total
    }

    public var displayText: String { "\(current) of \(total)" }
}

/// Computes the search match count from the exports the pinned
/// core already provides: the live search pattern
/// (`search_input`), the incsearch preview range, the caret, and
/// the buffer text.
///
/// The core exports no match-count field (checked at the pinned
/// revision and on core main), so counting is shell-side and
/// deliberately literal: it only runs for *plain* patterns (no
/// Vim regex metacharacters or escapes), where a literal scan
/// agrees with the engine. Regex patterns, and any live preview
/// that does not align with a literal occurrence (e.g. an
/// `ignorecase` match the scan cannot see), hide the count
/// rather than showing a wrong one. An exact count for every
/// pattern arrives with a future core export.
public enum VimSearchCountPlanner {
    /// Text longer than this (characters) skips counting so an
    /// incsearch keystroke never stalls on a huge buffer.
    public static let maximumTextCharacters = 2_000_000

    /// Vim regex metacharacters that make a pattern non-plain.
    /// `(`/`)`/`|`/`+`/`?`/`{`/`}` are literal in Vim's default
    /// magic, but suppressing them too keeps the rule simple and
    /// safe: any doubt hides the count.
    private static let regexMetacharacters: Set<Character> = [
        ".", "*", "[", "]", "^", "$", "~", "\\",
        "(", ")", "|", "+", "?", "{", "}",
    ]

    /// Whether `pattern` can be counted with a literal scan.
    public static func isPlainPattern(_ pattern: String) -> Bool {
        !pattern.isEmpty && !pattern.contains { regexMetacharacters.contains($0) }
    }

    /// Non-overlapping left-to-right occurrences of `pattern` in
    /// `text`, as Character ranges.
    public static func occurrences(of pattern: String, in text: String) -> [Range<Int>] {
        guard isPlainPattern(pattern), !text.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var searchStart = text.startIndex
        while let found = text.range(of: pattern, range: searchStart..<text.endIndex) {
            ranges.append(
                Range(
                    uncheckedBounds: (
                        text.distance(from: text.startIndex, to: found.lowerBound),
                        text.distance(from: text.startIndex, to: found.upperBound))))
            searchStart = found.upperBound
        }
        return ranges
    }

    /// The match count for one snapshot state: while the search
    /// cmdline is open the incsearch preview identifies the
    /// current match; after submit (`n`/`N` landings included)
    /// the caret sits at the current match's start. `nil` hides
    /// the count (non-plain pattern, no aligned match, oversized
    /// text).
    public static func matchCount(
        pattern: String,
        text: String,
        incsearchRange: Range<Int>?,
        cursorScalarOffset: Int
    ) -> VimSearchMatchCount? {
        guard isPlainPattern(pattern),
              text.count <= maximumTextCharacters
        else { return nil }
        let matches = occurrences(of: pattern, in: text)
        guard !matches.isEmpty else { return nil }
        let currentIndex: Int?
        if let incsearchRange {
            let preview = VimOffsetConverter.characterRange(
                forScalarRange: incsearchRange, in: text)
            currentIndex = matches.firstIndex(of: preview)
        } else {
            let caret = VimOffsetConverter.characterOffset(
                forScalarOffset: cursorScalarOffset, in: text)
            currentIndex = matches.firstIndex { $0.lowerBound == caret }
        }
        guard let currentIndex else { return nil }
        return VimSearchMatchCount(current: currentIndex + 1, total: matches.count)
    }
}

/// Plans the easymotion label overlay (core #550, issue #54):
/// converts the snapshot's scalar-offset labels to the frame
/// builder's Character-offset overlays. Stale labels (offset past
/// the text end, empty label) drop out; when two labels land on
/// the same Character offset the later one wins. Input order is
/// otherwise preserved (core offers nearest first).
public enum EasymotionLabelPlanner {
    public static func overlays(
        for labels: [VimEasymotionLabel], in text: String
    ) -> [EasymotionLabelOverlay] {
        let scalarCount = text.unicodeScalars.count
        var byOffset: [Int: EasymotionLabelOverlay] = [:]
        var order: [Int] = []
        for label in labels where !label.label.isEmpty {
            guard label.scalarOffset >= 0,
                  label.scalarOffset < scalarCount else { continue }
            let characterOffset = VimOffsetConverter.characterOffset(
                forScalarOffset: label.scalarOffset, in: text)
            guard characterOffset < text.count else { continue }
            if byOffset[characterOffset] == nil { order.append(characterOffset) }
            byOffset[characterOffset] = EasymotionLabelOverlay(
                characterOffset: characterOffset, label: label.label)
        }
        return order.compactMap { byOffset[$0] }
    }
}

/// Plans the highlightedyank flash (issue #51): converts the
/// core's scalar yank ranges to view Character ranges and owns
/// the on-screen duration. The flash itself is painted by
/// `MetalEditorView` through its additional-selection ranges and
/// cleared by a timer the view schedules for this duration.
public enum VimYankFlashPlanner {
    /// How long yanked ranges stay lit (milliseconds). Matches
    /// the usual editor default for yank highlighting.
    public static let durationMilliseconds = 400

    /// Character ranges for scalar `ranges` in `text`: bounds are
    /// clamped to the text, empty pairs drop out, and ranges that
    /// convert to empty drop out. Order is preserved (blockwise
    /// yanks arrive as one segment per row).
    public static func characterRanges(
        forScalarRanges ranges: [Range<Int>],
        in text: String
    ) -> [Range<Int>] {
        let scalarCount = text.unicodeScalars.count
        return ranges.compactMap { range in
            let lower = max(0, min(range.lowerBound, scalarCount))
            let upper = max(lower, min(range.upperBound, scalarCount))
            guard lower < upper else { return nil }
            let converted = VimOffsetConverter.characterRange(
                forScalarRange: lower..<upper, in: text)
            return converted.isEmpty ? nil : converted
        }
    }
}
