// Fold-aware motion/operator/visual helpers and the VimState fold bridge
// (ports of core/crates/vim/src/motion.rs helpers, operator.rs
// expand_range_over_folds, visual.rs fold expansion, and state.rs fold
// APIs).
import Foundation
import KestrelEditor
import KestrelSyntax

func hiddenRangeContaining(_ hidden: [Range<Int>], _ line: Int) -> Range<Int>? {
    var lo = 0
    var hi = hidden.count
    while lo < hi {
        let mid = (lo + hi) / 2
        if hidden[mid].upperBound <= line {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    guard lo < hidden.count else { return nil }
    let r = hidden[lo]
    return r.lowerBound <= line && line < r.upperBound ? r : nil
}

func hiddenRangeStartingAt(_ hidden: [Range<Int>], _ start: Int) -> Range<Int>? {
    var lo = 0
    var hi = hidden.count
    while lo < hi {
        let mid = (lo + hi) / 2
        if hidden[mid].lowerBound < start {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    guard lo < hidden.count, hidden[lo].lowerBound == start else { return nil }
    return hidden[lo]
}

func hiddenHeaderLine(_ hidden: [Range<Int>], _ line: Int) -> Int? {
    hiddenRangeContaining(hidden, line).map { max(0, $0.lowerBound - 1) }
}

func normalizeVisibleLine(_ hidden: [Range<Int>], _ line: Int) -> Int {
    hiddenHeaderLine(hidden, line) ?? line
}

func hiddenTotalLines(_ hidden: [Range<Int>]) -> Int {
    hidden.reduce(0) { $0 + max(0, $1.upperBound - $1.lowerBound) }
}

func visibleLineIndex(_ hidden: [Range<Int>], _ line: Int) -> Int {
    var hiddenBefore = 0
    for r in hidden where r.lowerBound < line {
        hiddenBefore += max(0, min(r.upperBound, line) - r.lowerBound)
    }
    return max(0, line - hiddenBefore)
}

func visibleLineAtIndex(_ hidden: [Range<Int>], _ indexIn: Int, _ totalLines: Int) -> Int {
    let lastLine = max(0, totalLines - 1)
    let totalVisible = max(0, totalLines - hiddenTotalLines(hidden))
    let index = min(indexIn, max(0, totalVisible - 1))
    var line = index
    for r in hidden {
        if line < r.lowerBound { break }
        line += max(0, r.upperBound - r.lowerBound)
    }
    return normalizeVisibleLine(hidden, min(line, lastLine))
}

func visibleLineAfterSteps(
    _ hidden: [Range<Int>], _ lineIn: Int, _ count: Int,
    _ forward: Bool, _ totalLines: Int
) -> Int {
    let line = normalizeVisibleLine(hidden, lineIn)
    if hidden.isEmpty {
        let last = max(0, totalLines - 1)
        return forward ? min(last, line + count) : max(0, line - count)
    }
    let index = visibleLineIndex(hidden, line)
    let totalVisible = max(0, totalLines - hiddenTotalLines(hidden))
    let lastIndex = max(0, totalVisible - 1)
    let target = forward ? min(lastIndex, index + count) : max(0, index - count)
    return visibleLineAtIndex(hidden, target, totalLines)
}

/// Expands an operator range over every closed fold it touches: a closed
/// fold included in the range grows to the fold's whole logical line span
/// and the range becomes linewise.
func expandRangeOverFolds(
    _ chars: VChars, _ rangeIn: OpRange,
    _ hidden: [Range<Int>]
) -> OpRange {
    if hidden.isEmpty { return rangeIn }
    let range = rangeIn.normalized()
    let len = chars.count
    let start = min(range.start, len)
    let end = min(range.end, len)
    let lastPos = end > start ? end - 1 : start
    var firstLine = lineOf(chars, start)
    var lastLine = lineOf(chars, lastPos)
    var touched = false
    for r in hidden {
        let foldFirst = max(0, r.lowerBound - 1)
        let foldLast = max(0, r.upperBound - 1)
        if lastLine >= foldFirst && firstLine <= foldLast {
            firstLine = min(firstLine, foldFirst)
            lastLine = max(lastLine, foldLast)
            touched = true
        }
    }
    if !touched { return range }
    let (startLine, _) = lineRangeByIndex(chars, firstLine)
    let (_, endLine) = lineRangeByIndex(chars, lastLine)
    return OpRange(start: startLine, end: endLine, kind: .linewise)
}

func blockSpanHiddenLines(
    _ chars: VChars, _ anchor: Int, _ head: Int,
    _ hidden: [Range<Int>]
) -> [Int] {
    if hidden.isEmpty { return [] }
    let la = lineOf(chars, anchor)
    let lh = lineOf(chars, head)
    let first = min(la, lh)
    let last = max(la, lh)
    var out: [Int] = []
    for line in first...last where hiddenRangeContaining(hidden, line) != nil {
        out.append(line)
    }
    return out
}

func expandVisualSelectionOverFolds(
    _ chars: VChars, _ sel: VisualSelection,
    _ hidden: [Range<Int>]
) -> VisualSelection {
    if hidden.isEmpty || sel.isBlock || sel.ranges.isEmpty { return sel }
    let base = OpRange(
        start: sel.ranges[0].lowerBound, end: sel.ranges[0].upperBound,
        kind: sel.kind == .line ? .linewise : .charwise)
    let expanded = expandRangeOverFolds(chars, base, hidden)
    if expanded == base { return sel }
    return VisualSelection(
        kind: .line, ranges: [expanded.start..<expanded.end],
        blockLeft: 0, blockRight: 0, toEol: false)
}

extension VimState {
    /// Hidden line ranges currently in force: shell-injected direct ranges
    /// when active, else the FoldState snapshot.
    func effectiveHiddenLines() -> [Range<Int>] {
        directHiddenActive ? directHiddenLines : foldState.hiddenLines
    }

    /// Installs a fold snapshot (hidden closed-fold ranges come from
    /// `FoldState.hiddenLines`; `updateHiddenLines` is also available for
    /// hosts that track fold ranges elsewhere).
    public func setFoldState(_ state: FoldState) {
        foldState = state
        directHiddenActive = false
        directHiddenLines = []
        options.foldlevel = foldState.foldlevel
        options.foldenable = foldState.enabled
        motionCtx.hiddenLines = foldState.hiddenLines
        motionFoldVersion = foldState.version
        cursor = snapHiddenCursorPos(cursor)
    }

    /// Convenience for row-indexed syntax folds: builds a FoldState with
    /// folds `(startLine, endLine)` (inclusive rows) and optionally closes
    /// them. Returns false if the row input is empty/invalid.
    @discardableResult
    public func setFoldRows(_ folds: [(start: Int, end: Int)], closed: Bool = true) -> Bool {
        guard !folds.isEmpty else { return false }
        let scalars = chars
        var lineStarts = [0]
        var byteStarts = [0]
        var byteOff = 0
        for (i, sc) in scalars.enumerated() {
            byteOff += sc.utf8.count
            if sc == "\n" {
                lineStarts.append(i + 1)
                byteStarts.append(byteOff)
            }
        }
        lineStarts.append(scalars.count)
        byteStarts.append(byteOff)
        var ranges: [FoldRange] = []
        for (s, e) in folds {
            let startLine = max(0, min(s, lineStarts.count - 2))
            let endLine = max(startLine, min(e, lineStarts.count - 2))
            let startByte = byteStarts[startLine]
            let endStart = byteStarts[min(endLine + 1, byteStarts.count - 1)]
            var endByte = endStart
            if endStart > startByte && endStart <= byteOff {
                let bytes = Array(charsToString(scalars).utf8)
                if endStart - 1 < bytes.count && bytes[endStart - 1] == 10 {
                    endByte = endStart - 1
                }
            }
            ranges.append(
                FoldRange(
                    startByte: startByte, endByte: endByte,
                    startRow: startLine, endRow: endLine))
        }
        var fs = FoldState()
        fs.install(ranges)
        if closed {
            for (s, _) in folds {
                fs.apply(.close, line: max(0, s), count: nil)
            }
        }
        setFoldState(fs)
        return true
    }

    /// Installs closed-fold hidden line ranges directly (0-based, the lines
    /// hidden after each fold header). This is the additive engine API for
    /// hosts that own fold state outside `FoldState`; reverting a cursor
    /// hidden by a closed fold snaps to the fold header.
    public func setHiddenFoldLines(_ ranges: [Range<Int>], epoch: UInt64 = 0) {
        foldHiddenEpoch = epoch
        directHiddenActive = true
        directHiddenLines = ranges
        motionCtx.hiddenLines = ranges
        motionFoldVersion = foldState.version
        cursor = snapHiddenCursorPos(cursor)
        syncGoal()
    }

    public func hiddenFoldLines() -> [Range<Int>] {
        effectiveHiddenLines()
    }

    public func foldHiddenLines() -> [Range<Int>] {
        foldState.hiddenLines
    }

    func syncMotionFoldView() {
        if directHiddenActive {
            motionCtx.hiddenLines = directHiddenLines
            return
        }
        let version = foldState.version
        if version != motionFoldVersion {
            motionCtx.hiddenLines = foldState.hiddenLines
            motionFoldVersion = version
        }
    }

    public func snapHiddenCursor(_ pos: Int) -> Int {
        snapHiddenCursorPos(pos)
    }

    func snapHiddenCursorPos(_ pos: Int) -> Int {
        let hidden = effectiveHiddenLines()
        if hidden.isEmpty { return pos }
        let line = lineOf(chars, pos)
        if let header = hiddenHeaderLine(hidden, line) {
            return lineRangeByIndex(chars, header).0
        }
        return pos
    }

    func revealCursorIfHidden() {
        let line = lineOf(chars, cursor)
        if directHiddenActive {
            if let range = hiddenRangeContaining(directHiddenLines, line) {
                directHiddenLines.removeAll { $0 == range }
                motionCtx.hiddenLines = directHiddenLines
            }
            return
        }
        if hiddenRangeContaining(foldState.hiddenLines, line) != nil {
            foldState.revealLine(line)
            syncMotionFoldView()
        }
    }

    func openBlockVisualFolds() {
        guard let v = visual, v.kind == .block else { return }
        let hidden = effectiveHiddenLines()
        let hiddenLines = blockSpanHiddenLines(chars, v.anchor, cursor, hidden)
        if hiddenLines.isEmpty { return }
        if directHiddenActive {
            for line in hiddenLines {
                if let range = hiddenRangeContaining(directHiddenLines, line) {
                    directHiddenLines.removeAll { $0 == range }
                }
            }
            motionCtx.hiddenLines = directHiddenLines
            return
        }
        for line in hiddenLines {
            foldState.revealLine(line)
        }
        syncMotionFoldView()
    }

    func foldRevealLine(_ line: Int) {
        if directHiddenActive {
            if let range = hiddenRangeContaining(directHiddenLines, line) {
                directHiddenLines.removeAll { $0 == range }
                motionCtx.hiddenLines = directHiddenLines
            }
            return
        }
        foldState.revealLine(line)
        syncMotionFoldView()
    }
}
