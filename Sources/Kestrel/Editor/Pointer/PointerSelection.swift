import Foundation

/// Pure click/column selection planning for pointer input (issue #7).
///
/// Everything here is a function of the document text and the click's
/// character index / display column only — no UIKit, no view state —
/// so the behaviour that `MetalEditorView` applies on a trackpad or
/// mouse click is unit-testable without pointer hardware. Indices are
/// `Character` (grapheme cluster) offsets, the unit the editor view's
/// caret and selection already use (issue #3/#4).
public enum PointerSelectionPlanner {

    // MARK: - Word / line ranges under a click

    private enum CharacterClass: Equatable {
        case word
        case whitespace
        case newline
        case other
    }

    private static func classify(_ ch: Character) -> CharacterClass {
        if ch == "\n" || ch == "\r\n" || ch == "\r" { return .newline }
        if ch == "_" || ch.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
            return .word
        }
        if ch == " " || ch == "\t" { return .whitespace }
        return .other
    }

    /// The character a click at `charIndex` acts on: the character to
    /// the right of the insertion point, or the last character when
    /// clicking at end-of-document. Nil for an empty document.
    private static func probedCharacter(at charIndex: Int, in chars: [Character]) -> Character? {
        guard !chars.isEmpty else { return nil }
        let clamped = max(0, min(charIndex, chars.count - 1))
        return chars[clamped]
    }

    /// Range a double-click selects: the run of same-class characters
    /// around the clicked character. Word characters (letters,
    /// digits, underscore, combining marks) form identifiers, so
    /// double-clicking `foo_bar2` selects all of it; a run of spaces
    /// or punctuation selects as one unit, and a newline selects just
    /// itself. Newlines never join a surrounding run.
    public static func wordRange(at charIndex: Int, in text: String) -> Range<Int> {
        let chars = Array(text)
        guard let probe = probedCharacter(at: charIndex, in: chars) else { return 0..<0 }
        let probeIndex = max(0, min(charIndex, chars.count - 1))
        let kind = classify(probe)
        var lower = probeIndex
        while lower > 0, classify(chars[lower - 1]) == kind { lower -= 1 }
        var upper = probeIndex + 1
        while upper < chars.count, classify(chars[upper]) == kind { upper += 1 }
        return lower..<upper
    }

    /// Range a triple-click selects: the whole line containing the
    /// click, including its trailing line break when it has one (so
    /// typing over the selection replaces the entire line record).
    /// The final line has no trailing break to include.
    public static func lineRange(at charIndex: Int, in text: String) -> Range<Int> {
        let lines = EditorFrameBuilder().splitLines(text)
        guard let first = lines.first else { return 0..<0 }
        let clamped = max(0, min(charIndex, first.startCharIndex + text.count))
        var lineIndex = lines.count - 1
        for (i, line) in lines.enumerated() where clamped >= line.startCharIndex {
            lineIndex = i
        }
        let line = lines[lineIndex]
        let end = lineIndex + 1 < lines.count
            ? lines[lineIndex + 1].startCharIndex
            : line.startCharIndex + line.text.count
        return line.startCharIndex..<end
    }

    // MARK: - Click outcome

    /// Where a click leaves the caret and selection anchor.
    public struct ClickOutcome: Equatable {
        public var caretCharIndex: Int
        public var anchorCharIndex: Int?

        public init(caretCharIndex: Int, anchorCharIndex: Int?) {
            self.caretCharIndex = caretCharIndex
            self.anchorCharIndex = anchorCharIndex
        }
    }

    /// Plans a pointer click. `tapCount` is `UITouch.tapCount`
    /// (1 = click, 2 = double-click, 3+ = triple-click). With
    /// `extend` (Shift held) the existing anchor — the live selection
    /// anchor, or the caret if there is no selection — stays fixed
    /// and the caret jumps to the click, or to the far edge of the
    /// clicked word/line for a multi-click, so Shift+double-click
    /// extends by whole words.
    public static func clickOutcome(
        in text: String,
        clickCharIndex: Int,
        tapCount: Int,
        extend: Bool,
        currentCaretCharIndex: Int,
        currentAnchorCharIndex: Int?
    ) -> ClickOutcome {
        let click = max(0, min(clickCharIndex, text.count))
        if extend {
            let anchor = currentAnchorCharIndex ?? currentCaretCharIndex
            let target: Int
            if tapCount >= 3 {
                let line = lineRange(at: click, in: text)
                target = click >= anchor ? line.upperBound : line.lowerBound
            } else if tapCount == 2 {
                let word = wordRange(at: click, in: text)
                target = click >= anchor ? word.upperBound : word.lowerBound
            } else {
                target = click
            }
            return ClickOutcome(caretCharIndex: target, anchorCharIndex: anchor)
        }
        if tapCount >= 3 {
            let line = lineRange(at: click, in: text)
            return ClickOutcome(caretCharIndex: line.upperBound, anchorCharIndex: line.lowerBound)
        }
        if tapCount == 2 {
            let word = wordRange(at: click, in: text)
            return ClickOutcome(caretCharIndex: word.upperBound, anchorCharIndex: word.lowerBound)
        }
        return ClickOutcome(caretCharIndex: click, anchorCharIndex: nil)
    }

    // MARK: - Column (rectangular) selection

    /// Character index on `line` for a tab-expanded display column,
    /// snapping at cluster midpoints exactly like
    /// `EditorFrameBuilder.charIndex(forLine:displayColumn:in:)` —
    /// a column inside a tab's span goes to its nearer edge. Columns
    /// past the line end clamp to the line end.
    static func charIndex(
        in line: EditorFrameBuilder.TextLine,
        displayColumn: Int,
        tabWidth: Int
    ) -> Int {
        var column = 0.0
        var charOffset = 0
        let target = Double(displayColumn)
        for ch in line.text {
            let width: Double = ch == "\t" ? Double(tabWidth - (Int(column) % tabWidth)) : 1
            if target < column + width / 2 { break }
            column += width
            charOffset += 1
        }
        return line.startCharIndex + charOffset
    }

    /// One range per line between the anchor and current display
    /// cells (inclusive), for an option-drag column selection.
    /// Ranges come back in ascending line order and never overlap,
    /// which is the shape `performColumnEdit` needs. A line shorter
    /// than the rectangle contributes an empty range at its end, so
    /// typing inserts at the end of short lines and copying yields
    /// an empty line for them.
    public static func columnRanges(
        in text: String,
        anchorLine: Int,
        anchorColumn: Int,
        currentLine: Int,
        currentColumn: Int,
        tabWidth: Int = 4
    ) -> [Range<Int>] {
        let lines = EditorFrameBuilder(tabWidth: tabWidth).splitLines(text)
        guard !lines.isEmpty else { return [] }
        let lastLine = lines.count - 1
        let top = max(0, min(min(anchorLine, currentLine), lastLine))
        let bottom = max(0, min(max(anchorLine, currentLine), lastLine))
        let loColumn = max(0, min(anchorColumn, currentColumn))
        let hiColumn = max(0, max(anchorColumn, currentColumn))
        return (top...bottom).map { lineIndex in
            let line = lines[lineIndex]
            let start = charIndex(in: line, displayColumn: loColumn, tabWidth: tabWidth)
            let end = charIndex(in: line, displayColumn: hiColumn, tabWidth: tabWidth)
            return start..<end
        }
    }
}

// MARK: - Engine geometry adapter overloads (Stage U3)

@MainActor
extension PointerSelectionPlanner {
    private enum GeometryWordKind: Equatable {
        case word
        case whitespace
        case newline
        case other
    }

    private static func geometryClassify(_ ch: Character) -> GeometryWordKind {
        if ch == "\n" || ch == "\r\n" || ch == "\r" { return .newline }
        if ch == "_" || ch.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
            return .word
        }
        if ch == " " || ch == "\t" { return .whitespace }
        return .other
    }

    /// Range a double-click selects, computed from the engine line model
    /// and shared grapheme map (no full-document `Array(text)` copy).
    static func wordRange(at charIndex: Int, geometry: EditorGeometryAdapter) -> Range<Int> {
        let total = geometry.characterCount
        guard total > 0 else { return 0..<0 }
        let clamped = max(0, min(charIndex, total))
        let probe = clamped < total ? clamped : total - 1
        let lineIndex = geometry.logicalLine(forCharacterIndex: probe)
        guard let lineRange = geometry.lineCharacterRange(at: lineIndex),
              let line = geometry.line(at: lineIndex)
        else { return 0..<0 }
        if probe >= lineRange.upperBound {
            return probe..<min(probe + 1, total)
        }
        let offset = probe - lineRange.lowerBound
        let characters = Array(line.text)
        guard offset >= 0, offset < characters.count else { return 0..<0 }
        let kind = geometryClassify(characters[offset])
        if kind == .newline {
            return probe..<min(probe + 1, total)
        }
        var lower = offset
        while lower > 0, geometryClassify(characters[lower - 1]) == kind {
            lower -= 1
        }
        var upper = offset + 1
        while upper < characters.count, geometryClassify(characters[upper]) == kind {
            upper += 1
        }
        return (lineRange.lowerBound + lower)..<(lineRange.lowerBound + upper)
    }

    /// Whole line including its trailing line break when present (one
    /// CRLF `Character`); final line excludes any nonexistent break.
    static func lineRange(at charIndex: Int, geometry: EditorGeometryAdapter) -> Range<Int> {
        geometry.lineRangeIncludingTerminator(at: charIndex)
    }

    /// Click/double-click/triple-click outcome with Character-indexed
    /// view inputs/outputs, resolving word/line ranges through the engine
    /// layout line model.
    static func clickOutcome(
        in geometry: EditorGeometryAdapter,
        clickCharIndex: Int,
        tapCount: Int,
        extend: Bool,
        currentCaretCharIndex: Int,
        currentAnchorCharIndex: Int?
    ) -> ClickOutcome {
        let total = geometry.characterCount
        let click = max(0, min(clickCharIndex, total))
        if extend {
            let anchor = currentAnchorCharIndex ?? currentCaretCharIndex
            let target: Int
            if tapCount >= 3 {
                let line = lineRange(at: click, geometry: geometry)
                target = click >= anchor ? line.upperBound : line.lowerBound
            } else if tapCount == 2 {
                let word = wordRange(at: click, geometry: geometry)
                target = click >= anchor ? word.upperBound : word.lowerBound
            } else {
                target = click
            }
            return ClickOutcome(caretCharIndex: target, anchorCharIndex: anchor)
        }
        if tapCount >= 3 {
            let line = lineRange(at: click, geometry: geometry)
            return ClickOutcome(caretCharIndex: line.upperBound, anchorCharIndex: line.lowerBound)
        }
        if tapCount == 2 {
            let word = wordRange(at: click, geometry: geometry)
            return ClickOutcome(caretCharIndex: word.upperBound, anchorCharIndex: word.lowerBound)
        }
        return ClickOutcome(caretCharIndex: click, anchorCharIndex: nil)
    }

    /// One Character range per logical line between the anchor/current
    /// display cells (inclusive), resolved through the engine's
    /// tab-expanded display-column hit-testing (wide clusters and tabs
    /// follow the engine width model).
    static func columnRanges(
        in geometry: EditorGeometryAdapter,
        anchorLine: Int,
        anchorColumn: Int,
        currentLine: Int,
        currentColumn: Int
    ) -> [Range<Int>] {
        let lineCount = max(1, geometry.logicalLineCount)
        let lastLine = lineCount - 1
        let top = max(0, min(min(anchorLine, currentLine), lastLine))
        let bottom = max(0, min(max(anchorLine, currentLine), lastLine))
        let loColumn = max(0, min(anchorColumn, currentColumn))
        let hiColumn = max(0, max(anchorColumn, currentColumn))
        return (top...bottom).map { lineIndex in
            let start = geometry.charIndex(
                forLine: lineIndex, displayColumn: Double(loColumn))
            let end = geometry.charIndex(
                forLine: lineIndex, displayColumn: Double(hiColumn))
            return min(start, end)..<max(start, end)
        }
    }
}
