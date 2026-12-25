// Additive U0-FrameOverlay damage metadata (architecture §6.1–6.2;
// UIKit cutover plan §2.7 item 4).
//
// KDL1's frame damage semantics are unchanged: an `EncodedFrame` with an
// empty `damage` list is a full redraw, while non-empty rects list the
// viewport-space regions to repaint. This file adds an explicit request
// damage enum plus a pure old/new-state calculator so the host can skip
// unchanged frames, request a full redraw, or redraw only changed
// row bands without spelling out shell-specific damage math.
//
// Coordinates in `EditorFrameDamageState` are the engine frame's row
// based viewport coordinates: a display row `r` occupies
// `y = r * lineHeight`, local to the viewport whose top display row is
// `firstRow` (slot = row - firstRow). The shell's `EditorFrameBuilder`
// used points with content insets/scroll offset; the host maps its
// scroll offset to `firstRow` before calling this helper. Folds or soft
// wrap make logical lines and display rows diverge; when the state
// carries `lineDisplayRowRanges` (populated by `Editor.frameDamageState`)
// the calculator damages the exact visual rows, otherwise it falls back
// to a full redraw rather than guessing a band. Identical snapshots
// return `.none`, so hosts must still force a full redraw on any fold
// range/open-state change even when the snapshot is otherwise unchanged.

import Foundation
import KestrelRender

/// Additive frame damage instruction. `.none` means nothing visible
/// changed and the host may skip rendering; `.fullRedraw` maps to KDL1's
/// empty damage list; `.rects` maps to the encoded damage rects. Note
/// that an `EncodedFrame` still encodes `.none` as `damage: []` (KDL1 full
/// redraw) when passed to the frame builder, so a host optimizing redraws
/// must check `damage == .none` before building/rendering.
public enum EditorFrameDamage: Equatable, Sendable {
    case none
    case fullRedraw
    case rects([DamageRect])

    /// Whether this damage covers the whole viewport. `.none` means the
    /// host may skip rendering entirely, so it is not a full redraw.
    public var isFullRedraw: Bool {
        switch self {
        case .none:
            return false
        case .fullRedraw:
            return true
        case .rects(let rects):
            return rects.isEmpty
        }
    }
}

/// Snapshot of the editor inputs that affect frame output. This is a
/// value type (no live buffer reference) so damage calculation is pure
/// and unit-testable. `lines` are logical line contents without line
/// terminators; `lineStarts` are scalar offsets of each line's first
/// scalar (when omitted, one scalar terminator per line is assumed).
///
/// Scope: tracks lines/lineStarts, firstRow/rowCount/lineHeight,
/// gutterWidth, selections, and the fold/wrap active flag. It does NOT
/// capture theme changes, syntax highlight/token-remap changes, overlay
/// spans/find/easymotion/diagnostics, caret shape/colour, fold content
/// changes, or other style/overlay state; the host must request a full
/// redraw when those change. Damage is row-based and intentionally falls
/// back to full redraw for folds/soft wrap and scroll changes. Because
/// identical snapshots return `.none` before the fold/wrap flag is checked,
/// the host must also force a full redraw on any fold range/open-state
/// change (or wrap-config change) regardless of snapshot equality.
public struct EditorFrameDamageState: Equatable, Sendable {
    public var lines: [String]
    public var lineStarts: [Int]
    public var firstRow: Int
    public var rowCount: Int
    public var lineHeight: Float
    public var gutterWidth: Float
    public var selections: [Range<Int>]
    /// True when folds or soft wrap are active (logical lines and
    /// display rows no longer map 1:1). When `lineDisplayRowRanges` is
    /// supplied, changes damage the exact visual rows instead of falling
    /// back to a full redraw. Identical snapshots still return `.none`, so
    /// the host must force full redraw on fold range/open-state changes
    /// regardless of equality.
    public var hasVariableRowLayout: Bool
    /// Optional mapping from each logical line to the visible display-row
    /// range it occupies (absolute 0-based document display rows). Hidden
    /// lines map to the row range of the covering closed fold's header so
    /// an edit inside a fold damages the visible header row. When this is
    /// nil (or does not match `lines.count`) a variable-row layout still
    /// falls back to `.fullRedraw`.
    public var lineDisplayRowRanges: [Range<Int>]?

    public init(
        lines: [String],
        lineStarts: [Int]? = nil,
        firstRow: Int = 0,
        rowCount: Int = 0,
        lineHeight: Float = 0,
        gutterWidth: Float = 0,
        selections: [Range<Int>] = [],
        hasVariableRowLayout: Bool = false,
        lineDisplayRowRanges: [Range<Int>]? = nil
    ) {
        self.lines = lines
        if let lineStarts, lineStarts.count == lines.count {
            self.lineStarts = lineStarts
        } else {
            var starts: [Int] = []
            starts.reserveCapacity(lines.count)
            var offset = 0
            for line in lines {
                starts.append(offset)
                // Default derivation assumes one scalar terminator per
                // line; callers with CRLF fixtures pass explicit starts.
                offset += line.unicodeScalars.count + 1
            }
            self.lineStarts = starts
        }
        self.firstRow = firstRow
        self.rowCount = rowCount
        self.lineHeight = lineHeight
        self.gutterWidth = gutterWidth
        self.selections = selections
        self.hasVariableRowLayout = hasVariableRowLayout
        self.lineDisplayRowRanges = lineDisplayRowRanges
    }
}

/// Pure damage calculator ported from the shell
/// `EditorFrameBuilder.damageRects` behavior (issue #45/#741 shell
/// damage bands) and extended with scroll/selection state.
public enum EditorFrameDamageCalculator {
    /// Computes the minimum truthful damage between two editor frame
    /// states. Identical states return `.none`. Scroll/row-count/line
    /// height/gutter-width changes, variable-row layouts without a
    /// display-row map, fold/wrap structural changes, or invalid geometry
    /// return `.fullRedraw`. Text edits return one band from the first
    /// differing row to the last (or to the viewport bottom when the
    /// line count changed or a change reflows wrapped rows). With a
    /// `lineDisplayRowRanges` mapping, wrapped and folded layouts damage
    /// their exact visual rows. Selection/caret changes add the affected
    /// old and new rows. Offscreen edits/selections return `.none`.
    public static func compute(
        old: EditorFrameDamageState,
        new: EditorFrameDamageState,
        viewportWidth: Float
    ) -> EditorFrameDamage {
        if old == new { return .none }

        guard let oldGeo = geometry(old), let newGeo = geometry(new) else {
            return .fullRedraw
        }
        // Scroll, viewport height, line height, and gutter width changes
        // move content everywhere (or shift text horizontally when the
        // gutter crosses a digit boundary): damage the whole viewport.
        if oldGeo.firstRow != newGeo.firstRow
            || oldGeo.rowCount != newGeo.rowCount
            || oldGeo.lineHeight != newGeo.lineHeight
            || oldGeo.gutterWidth != newGeo.gutterWidth
        {
            return .fullRedraw
        }
        if old.hasVariableRowLayout != new.hasVariableRowLayout {
            return .fullRedraw
        }
        let variableRows = old.hasVariableRowLayout || new.hasVariableRowLayout
        if variableRows {
            guard let oldRows = old.lineDisplayRowRanges,
                  let newRows = new.lineDisplayRowRanges,
                  oldRows.count == old.lines.count,
                  newRows.count == new.lines.count
            else { return .fullRedraw }
            // A fold open/close or wrap-width change with identical text
            // reflows every row below it; repaint the whole viewport.
            if old.lines == new.lines && oldRows != newRows {
                return .fullRedraw
            }
        }
        guard newGeo.rowCount > 0 else { return .none }

        let rowTop = newGeo.firstRow
        let rowCount = newGeo.rowCount
        let lineHeight = newGeo.lineHeight
        var intervals: [Range<Int>] = []

        func appendRows(_ rows: Range<Int>) {
            let lo = max(rowTop, rows.lowerBound)
            let hi = min(rowTop + rowCount, rows.upperBound)
            guard lo < hi else { return }
            intervals.append((lo - rowTop)..<(hi - rowTop))
        }

        func appendLine(_ line: Int, state: EditorFrameDamageState) {
            appendRows(displayRowRange(for: line, state: state))
        }

        func appendToViewportBottom(fromLine line: Int, state: EditorFrameDamageState) {
            let start = displayRowRange(for: line, state: state).lowerBound
            let lo = max(rowTop, start)
            let hi = rowTop + rowCount
            guard lo < hi else { return }
            intervals.append((lo - rowTop)..<(hi - rowTop))
        }

        if old.lines != new.lines {
            let oldCount = old.lines.count
            let newCount = new.lines.count
            let shared = min(oldCount, newCount)
            var firstDiff = shared
            for index in 0..<shared where old.lines[index] != new.lines[index] {
                firstDiff = index
                break
            }
            if oldCount != newCount {
                // Lines below the first difference shift: damage from
                // that row to the viewport bottom. An insert entirely
                // below the viewport changes nothing visible. Map both
                // layouts because fold/wrap row mappings may differ.
                appendToViewportBottom(fromLine: firstDiff, state: old)
                appendToViewportBottom(fromLine: firstDiff, state: new)
            } else if firstDiff < shared {
                var lastDiff = firstDiff
                for index in stride(from: shared - 1, through: firstDiff, by: -1)
                where old.lines[index] != new.lines[index] {
                    lastDiff = index
                    break
                }
                var rowMapChanged = false
                if variableRows {
                    let oldRows = old.lineDisplayRowRanges ?? []
                    let newRows = new.lineDisplayRowRanges ?? []
                    for index in 0..<shared where oldRows[index] != newRows[index] {
                        rowMapChanged = true
                        break
                    }
                }
                if rowMapChanged {
                    // Reflow (e.g. a wrapped line gained/lost a visual
                    // row) shifts every row below the edit.
                    var earliest = firstDiff
                    if variableRows,
                       let oldRows = old.lineDisplayRowRanges,
                       let newRows = new.lineDisplayRowRanges
                    {
                        for index in 0..<shared
                        where old.lines[index] != new.lines[index]
                            || oldRows[index] != newRows[index]
                        {
                            earliest = index
                            break
                        }
                    }
                    appendToViewportBottom(fromLine: earliest, state: old)
                    appendToViewportBottom(fromLine: earliest, state: new)
                } else {
                    for line in firstDiff...lastDiff {
                        appendLine(line, state: new)
                    }
                }
            }
        }

        if old.selections != new.selections {
            var affectedOld = Set<Int>()
            for range in old.selections {
                for line in lineRange(for: range, state: old) {
                    affectedOld.insert(line)
                }
            }
            for line in affectedOld.sorted() {
                appendLine(line, state: old)
            }
            var affectedNew = Set<Int>()
            for range in new.selections {
                for line in lineRange(for: range, state: new) {
                    affectedNew.insert(line)
                }
            }
            for line in affectedNew.sorted() {
                appendLine(line, state: new)
            }
        }

        let merged = merge(intervals)
        guard !merged.isEmpty else { return .none }
        let width = sanitizeWidth(viewportWidth)
        let rects = merged.map { rows in
            DamageRect(
                x: 0,
                y: Float(rows.lowerBound) * lineHeight,
                w: width,
                h: Float(rows.upperBound - rows.lowerBound) * lineHeight)
        }
        return .rects(rects)
    }

    /// Absolute display-row range occupied by logical line `line` in
    /// `state`. Fixed-row layouts map one logical line to one display row;
    /// layouts with an explicit map use the supplied ranges (and an empty
    /// range at the end of the document for out-of-range insertion points).
    private static func displayRowRange(
        for line: Int, state: EditorFrameDamageState
    ) -> Range<Int> {
        if let map = state.lineDisplayRowRanges, map.count == state.lines.count {
            if line < 0 { return 0..<0 }
            if line >= map.count {
                let end = map.last?.upperBound ?? map.count
                return end..<end
            }
            return map[line]
        }
        let clamped = max(0, min(line, state.lines.count))
        return clamped..<(clamped + 1)
    }

    private static func geometry(
        _ state: EditorFrameDamageState
    ) -> (firstRow: Int, rowCount: Int, lineHeight: Float, gutterWidth: Float)? {
        guard state.firstRow >= 0,
              state.rowCount >= 0,
              state.lineHeight.isFinite,
              state.lineHeight > 0,
              state.gutterWidth.isFinite,
              state.gutterWidth >= 0
        else { return nil }
        let height = Float(state.rowCount) * state.lineHeight
        guard height.isFinite else { return nil }
        return (
            firstRow: state.firstRow,
            rowCount: state.rowCount,
            lineHeight: state.lineHeight,
            gutterWidth: state.gutterWidth)
    }

    private static func lineIndex(
        for offset: Int, state: EditorFrameDamageState
    ) -> Int {
        guard !state.lines.isEmpty else { return 0 }
        let starts = state.lineStarts
        let clamped = max(0, offset)
        var low = 0
        var high = starts.count - 1
        var answer = 0
        while low <= high {
            let mid = (low + high) / 2
            if starts[mid] <= clamped {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return max(0, min(answer, state.lines.count - 1))
    }

    private static func lineRange(
        for range: Range<Int>, state: EditorFrameDamageState
    ) -> Range<Int> {
        guard !state.lines.isEmpty else { return 0..<0 }
        let lo = min(range.lowerBound, range.upperBound)
        let hi = max(range.lowerBound, range.upperBound)
        let startLine = lineIndex(for: lo, state: state)
        let endLine = hi > lo ? lineIndex(for: hi - 1, state: state) : startLine
        return startLine..<(max(startLine, endLine) + 1)
    }

    private static func merge(_ intervals: [Range<Int>]) -> [Range<Int>] {
        let sorted = intervals.filter { $0.lowerBound < $0.upperBound }
            .sorted { a, b in
                if a.lowerBound != b.lowerBound { return a.lowerBound < b.lowerBound }
                return a.upperBound < b.upperBound
            }
        var out: [Range<Int>] = []
        for interval in sorted {
            if let last = out.last, interval.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, interval.upperBound)
            } else {
                out.append(interval)
            }
        }
        return out
    }
}

extension Editor {
    /// Snapshots the current editor inputs for `EditorFrameDamageCalculator`.
    /// Uses the active layout context's advance/line height and the
    /// supplied theme/options gutter policy, matching the next frame
    /// request's geometry when the same options are used. For wrap/fold
    /// layouts the snapshot also carries each logical line's visible
    /// display-row range so edits damage exact visual rows. Call once
    /// before an update and once after; the pair feeds `compute`.
    /// Overlay/theme/highlight/fold-content changes are not captured here;
    /// the host must request a full redraw for those (see
    /// `EditorFrameDamageState` scope notes).
    public func frameDamageState(
        for viewport: Viewport,
        theme: EditorFrameTheme = .default,
        options: EditorFrameOptions = .frame
    ) -> EditorFrameDamageState {
        ensureDisplayAt(viewport.widthPoints)
        let context = activeLayoutContext
        let advance = context.charAdvance
        let showGutter = options.showGutter ?? (config.showGutter && theme.showLineNumbers)
        let gutter = editorFrameGutterWidth(
            showGutter: showGutter,
            lineCount: buffer.lineCount,
            advance: advance,
            style: options.gutterStyle)
        let lineCount = buffer.lineCount
        var lines: [String] = []
        var starts: [Int] = []
        lines.reserveCapacity(lineCount)
        starts.reserveCapacity(lineCount)
        for index in 0..<lineCount {
            lines.append(stripTerminatorScalars(buffer.line(index)))
            starts.append(buffer.lineStartChar(index))
        }
        let len = buffer.lenChars
        var rangeList: [Range<Int>] = []
        for selection in selections.asSlice {
            let lo = max(0, min(selection.start, len))
            let hi = max(lo, min(selection.end, len))
            rangeList.append(lo..<hi)
        }
        let hasVariableRows = config.wrapEnabled || !foldState.hiddenLines.isEmpty
        var displayRows: [Range<Int>]?
        if hasVariableRows {
            let map = displayMap()
            var ranges: [Range<Int>] = []
            ranges.reserveCapacity(lineCount)
            for index in 0..<lineCount {
                ranges.append(map.displayRowRange(for: index) ?? 0..<0)
            }
            displayRows = ranges
        }
        return EditorFrameDamageState(
            lines: lines,
            lineStarts: starts,
            firstRow: max(0, viewport.firstRow),
            rowCount: max(0, viewport.rowCount),
            lineHeight: context.lineHeight,
            gutterWidth: gutter,
            selections: rangeList,
            hasVariableRowLayout: hasVariableRows,
            lineDisplayRowRanges: displayRows)
    }
}
