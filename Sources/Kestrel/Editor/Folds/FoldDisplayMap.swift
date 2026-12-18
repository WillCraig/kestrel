import Foundation

/// One row of the shell's display space: the logical buffer line it
/// paints plus, when that line is a closed fold's header, how many
/// hidden logical lines the fold owns.
///
/// This is a pure value type: the rows are always derived from the
/// core editor handle's display-row mapping (`kestrel_editor_*`), never
/// computed or mutated by the shell as a second fold model.
public struct FoldDisplayRow: Equatable {
    /// Position in the shell's display-row space (unwrapped, 0-based).
    public var displayRow: Int
    /// Logical buffer line painted on this row (0-based).
    public var logicalLine: Int
    /// Number of logical lines hidden inside this closed fold header
    /// (0 for an ordinary or open-fold row).
    public var hiddenLines: Int
    /// Last logical line hidden by this closed fold (inclusive), or nil.
    public var endLine: Int?

    public init(displayRow: Int, logicalLine: Int, hiddenLines: Int = 0, endLine: Int? = nil) {
        self.displayRow = displayRow
        self.logicalLine = logicalLine
        self.hiddenLines = hiddenLines
        self.endLine = endLine
    }

    public var isClosedHeader: Bool { hiddenLines > 0 }

    /// The placeholder suffix core specifies (`docs/vim-folds.md` §1.3).
    public var placeholderText: String {
        guard isClosedHeader else { return "" }
        return "  ... \(hiddenLines) line\(hiddenLines == 1 ? "" : "s")"
    }
}

/// Fold-aware display-row mapping for the unwrapped Metal editor.
///
/// Core owns fold state and hidden rows; this struct only caches the
/// mapping returned by the core editor handle's display-row queries so
/// rendering, scrolling, hit-testing, and caret placement can address
/// display rows without a second fold model. With no closed folds it
/// is the identity map.
public struct FoldDisplayMap: Equatable {
    /// Logical lines in the document (always >= 1 for a text buffer).
    public var logicalLineCount: Int
    /// Display rows, ascending by logical line. The header of a closed
    /// fold carries its hidden-line count and end line.
    public var rows: [FoldDisplayRow]

    /// Identity map (no closed folds).
    public init(logicalLineCount: Int) {
        let count = max(1, logicalLineCount)
        self.logicalLineCount = count
        self.rows = (0..<count).map {
            FoldDisplayRow(displayRow: $0, logicalLine: $0)
        }
    }

    /// Builds a map from core's `logical_line_for_display_row` answers.
    /// `logicalLines` must be ascending and non-empty; a gap between
    /// consecutive rows is a closed fold header whose hidden count is
    /// the gap size (the trailing gap is measured to `logicalLineCount`).
    public init(logicalLines: [Int], logicalLineCount: Int) {
        let lineCount = max(1, logicalLineCount)
        self.logicalLineCount = lineCount
        guard !logicalLines.isEmpty else {
            self.rows = [FoldDisplayRow(displayRow: 0, logicalLine: 0)]
            return
        }
        var built: [FoldDisplayRow] = []
        built.reserveCapacity(logicalLines.count)
        for (rowIndex, logical) in logicalLines.enumerated() {
            let nextLogical = rowIndex + 1 < logicalLines.count
                ? logicalLines[rowIndex + 1]
                : lineCount
            let hidden = max(0, nextLogical - logical - 1)
            let endLine = hidden > 0 ? min(logical + hidden, lineCount - 1) : nil
            built.append(FoldDisplayRow(
                displayRow: rowIndex,
                logicalLine: logical,
                hiddenLines: hidden,
                endLine: endLine))
        }
        self.rows = built
    }

    /// Number of display rows (scroll extent, visible-range math).
    public var displayRowCount: Int { rows.count }

    /// Whether any fold is closed (fast path for the no-fold case).
    public var hasFolds: Bool { rows.contains { $0.isClosedHeader } }

    /// Whether this map is the identity mapping.
    public var isIdentity: Bool {
        guard rows.count == logicalLineCount else { return false }
        for (index, row) in rows.enumerated()
        where row.logicalLine != index || row.hiddenLines != 0 {
            return false
        }
        return true
    }

    /// Display row for a logical line; a line hidden inside a closed
    /// fold maps to its header row (core's documented click/snap rule).
    public func displayRow(forLogicalLine line: Int) -> Int? {
        guard line >= 0, line < logicalLineCount, !rows.isEmpty else { return nil }
        var low = 0
        var high = rows.count - 1
        var answer = 0
        while low <= high {
            let mid = (low + high) / 2
            if rows[mid].logicalLine <= line {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }

    /// Logical line painted on a display row.
    public func logicalLine(forDisplayRow row: Int) -> Int? {
        guard row >= 0, row < rows.count else { return nil }
        return rows[row].logicalLine
    }

    /// Full row metadata for a display row.
    public func row(at row: Int) -> FoldDisplayRow? {
        guard row >= 0, row < rows.count else { return nil }
        return rows[row]
    }

    /// Whether a logical line is hidden by a closed fold.
    public func isHidden(_ logicalLine: Int) -> Bool {
        guard let row = displayRow(forLogicalLine: logicalLine) else { return false }
        return rows[row].logicalLine != logicalLine
    }

    /// The closed fold header row covering `logicalLine` (including the
    /// header line itself), or nil when the line is not in a closed fold.
    public func closedHeader(covering logicalLine: Int) -> FoldDisplayRow? {
        guard let rowIndex = displayRow(forLogicalLine: logicalLine),
              rows[rowIndex].isClosedHeader else { return nil }
        let row = rows[rowIndex]
        let end = row.endLine ?? row.logicalLine
        return logicalLine >= row.logicalLine && logicalLine <= end ? row : nil
    }

    /// Next visible logical line after `logicalLine` in display order, or
    /// nil at the end. Hidden inputs start from their header row.
    public func nextVisibleLine(after logicalLine: Int) -> Int? {
        guard let row = displayRow(forLogicalLine: logicalLine) else { return nil }
        guard row + 1 < rows.count else { return nil }
        return rows[row + 1].logicalLine
    }

    /// Previous visible logical line before `logicalLine` in display
    /// order, or nil at the top. Hidden inputs start from their header.
    public func previousVisibleLine(before logicalLine: Int) -> Int? {
        guard let row = displayRow(forLogicalLine: logicalLine) else { return nil }
        guard row > 0 else { return nil }
        return rows[row - 1].logicalLine
    }

    /// Logical lines displayed in `range` (clamped).
    public func logicalLines(inDisplayRows range: Range<Int>) -> [Int] {
        let lower = max(0, min(range.lowerBound, rows.count))
        let upper = max(lower, min(range.upperBound, rows.count))
        return rows[lower..<upper].map(\.logicalLine)
    }

    /// Logical line count matching `EditorFrameBuilder.splitLines` and
    /// core's line breaks (`\n`, `\r\n`, lone `\r`).
    public static func logicalLineCount(in text: String) -> Int {
        var count = 1
        for character in text
        where character == "\n" || character == "\r" || character == "\r\n" {
            count += 1
        }
        return count
    }
}
