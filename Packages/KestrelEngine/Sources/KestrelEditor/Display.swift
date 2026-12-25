// Ported from core/crates/editor/src/display.rs
import Foundation
import KestrelText

public struct FrameFoldInfo: Equatable, Sendable {
    public var hiddenLines: Int
    public var level: UInt32
    public var endLine: Int
    public init(hiddenLines: Int = 0, level: UInt32 = 0, endLine: Int = 0) {
        self.hiddenLines = hiddenLines; self.level = level; self.endLine = endLine
    }
}

public struct FrameRowInfo: Equatable, Sendable {
    public var displayRow: Int
    public var logicalLine: Int
    public var fold: FrameFoldInfo?
    public init(displayRow: Int, logicalLine: Int, fold: FrameFoldInfo?) {
        self.displayRow = displayRow; self.logicalLine = logicalLine; self.fold = fold
    }
}

public struct FrameInfo: Equatable, Sendable {
    public var firstRow: Int = 0
    public var rowCount: Int = 0
    public var totalDisplayRows: Int = 0
    public var totalLogicalLines: Int = 0
    public var firstLogicalLine: Int?
    public var lastLogicalLine: Int?
    public var anchoredFirstRow: Int = 0
    public var rows: [FrameRowInfo] = []
    public init() {}
}

public struct DisplayCache {
    var key: (UInt64, UInt64)?
    var wrapped = false
    public var hiddenLinePrefix: [Int] = []
    public var hiddenRowPrefix: [Int] = []
    public var rebuilds: UInt64 = 0

    mutating func ensure(lineCount: Int, foldVersion: UInt64, wrapGeneration: UInt64,
                         hidden: [Range<Int>], wrap: WrapMap?) {
        let wrappedNow = wrap != nil
        let newKey = (foldVersion, wrapGeneration)
        if key?.0 == newKey.0 && key?.1 == newKey.1 && wrapped == wrappedNow { return }
        key = newKey
        wrapped = wrappedNow
        rebuilds &+= 1
        hiddenLinePrefix = [0]
        var lines = 0
        for r in hidden {
            lines += max(0, r.upperBound - r.lowerBound)
            hiddenLinePrefix.append(lines)
        }
        hiddenRowPrefix = []
        if let map = wrap {
            hiddenRowPrefix.append(0)
            var rows = 0
            for r in hidden {
                let start = min(r.lowerBound, lineCount)
                let end = min(r.upperBound, lineCount)
                let hiddenRows = wrapRowStart(map, end, lineCount) - wrapRowStart(map, start, lineCount)
                rows += max(0, hiddenRows)
                hiddenRowPrefix.append(rows)
            }
        } else {
            hiddenRowPrefix = hiddenLinePrefix
        }
    }
}

public struct DisplayState {
    var cache = DisplayCache()
    public var lastFrameInfo: FrameInfo?
    public var lastFrameAnchorLine: Int?
    public var lastFrameFoldVersion: UInt64?
    public init() {}
}

private func wrapRowStart(_ map: WrapMap, _ line: Int, _ lineCount: Int) -> Int {
    if line >= lineCount { return map.rowCount }
    return map.rowRangeForLine(line)?.lowerBound ?? map.rowCount
}

public struct DisplayMap {
    let lineCount: Int
    public let hidden: [Range<Int>]
    let wrap: WrapMap?
    let hiddenLinePrefix: [Int]
    let hiddenRowPrefix: [Int]

    public func hiddenRangeIndex(_ line: Int) -> Int? {
        var lo = 0, hi = hidden.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if hidden[mid].upperBound <= line { lo = mid + 1 } else { hi = mid }
        }
        guard lo < hidden.count else { return nil }
        let r = hidden[lo]
        return (r.lowerBound <= line && line < r.upperBound) ? lo : nil
    }

    private func hiddenLinesBefore(_ line: Int) -> Int {
        var lo = 0, hi = hidden.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if hidden[mid].upperBound <= line { lo = mid + 1 } else { hi = mid }
        }
        return hiddenLinePrefix[lo]
    }

    private func hiddenRowsBefore(_ line: Int) -> Int {
        var lo = 0, hi = hidden.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if hidden[mid].upperBound <= line { lo = mid + 1 } else { hi = mid }
        }
        return hiddenRowPrefix[lo]
    }

    public func visibleLineIndex(_ line: Int) -> Int {
        if let idx = hiddenRangeIndex(line) {
            let header = max(0, hidden[idx].lowerBound - 1)
            return max(0, header - hiddenLinesBefore(header))
        }
        return max(0, line - hiddenLinesBefore(line))
    }

    private func displayRowOfVisibleLine(_ line: Int) -> Int {
        if let map = wrap {
            let raw = wrapRowStart(map, line, lineCount)
            return max(0, raw - hiddenRowsBefore(line))
        }
        return max(0, line - hiddenLinesBefore(line))
    }

    public func totalDisplayRows() -> Int {
        if let map = wrap {
            let h = hiddenRowPrefix.last ?? 0
            return max(0, map.rowCount - h)
        }
        let h = hiddenLinePrefix.last ?? 0
        return max(0, lineCount - h)
    }

    public func displayRowForLine(_ line: Int) -> Int? {
        if line < 0 || line >= lineCount { return nil }
        if let idx = hiddenRangeIndex(line) {
            let header = max(0, hidden[idx].lowerBound - 1)
            return displayRowOfVisibleLine(header)
        }
        return displayRowOfVisibleLine(line)
    }

    private func gapIndexForDisplayRow(_ row: Int) -> Int {
        var lo = 0, hi = hidden.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let boundary: Int
            if let map = wrap {
                boundary = wrapRowStart(map, hidden[mid].lowerBound, lineCount) - hiddenRowPrefix[mid]
            } else {
                boundary = hidden[mid].lowerBound - hiddenLinePrefix[mid]
            }
            if boundary <= row { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    public func rawWrapRowForDisplayRow(_ row: Int) -> Int? {
        guard let map = wrap else { return nil }
        if row < 0 || row >= totalDisplayRows() { return nil }
        let gap = gapIndexForDisplayRow(row)
        let raw = row + hiddenRowPrefix[gap]
        return raw < map.rowCount ? raw : nil
    }

    public func logicalLineForDisplayRow(_ row: Int) -> Int? {
        if row < 0 || row >= totalDisplayRows() { return nil }
        if let map = wrap {
            guard let raw = rawWrapRowForDisplayRow(row) else { return nil }
            return map.lineForRow(raw)
        }
        let gap = gapIndexForDisplayRow(row)
        let line = row + hiddenLinePrefix[gap]
        return line < lineCount ? line : nil
    }

    /// Display-row range occupied by `line` in the visible layout. Hidden
    /// lines map to their covering closed fold header's visible range so
    /// edits inside a closed fold damage the row that represents them.
    public func displayRowRange(for line: Int) -> Range<Int>? {
        guard line >= 0, line < lineCount else { return nil }
        if let idx = hiddenRangeIndex(line) {
            let header = max(0, hidden[idx].lowerBound - 1)
            return visibleDisplayRowRange(for: header)
        }
        return visibleDisplayRowRange(for: line)
    }

    private func visibleDisplayRowRange(for line: Int) -> Range<Int> {
        if let map = wrap {
            let rawStart = wrapRowStart(map, line, lineCount)
            let count = map.rowCountForLine(line) ?? 1
            let start = max(0, rawStart - hiddenRowsBefore(line))
            return start..<(start + max(0, count))
        }
        let start = max(0, line - hiddenLinesBefore(line))
        return start..<(start + 1)
    }
}

extension Editor {
    func ensureDisplayAt(_ widthPoints: Float) {
        let width = widthPoints.isFinite && widthPoints > 0 ? widthPoints : 0
        let context = activeLayoutContext
        let gutter = gutterWidth
        let textWidth = max(0, width - gutter)
        ensureWrapMap(
            textWidth: textWidth,
            charAdvance: context.charAdvance,
            tabWidth: context.tabWidth)
        refreshDisplayCache()
    }

    func refreshDisplayCache() {
        let hidden = foldState.hiddenLines
        display.cache.ensure(lineCount: buffer.lineCount, foldVersion: foldState.version,
                             wrapGeneration: wrapGeneration, hidden: hidden, wrap: wrapMap)
    }

    func displayMap() -> DisplayMap {
        DisplayMap(lineCount: buffer.lineCount, hidden: foldState.hiddenLines, wrap: wrapMap,
                   hiddenLinePrefix: display.cache.hiddenLinePrefix,
                   hiddenRowPrefix: display.cache.hiddenRowPrefix)
    }

    public var lastFrameInfo: FrameInfo? { display.lastFrameInfo }

    public func displayRowCount(widthPoints: Float) -> Int {
        ensureDisplayAt(widthPoints)
        return displayMap().totalDisplayRows()
    }

    public func logicalLineForDisplayRow(_ row: Int, widthPoints: Float) -> Int? {
        ensureDisplayAt(widthPoints)
        return displayMap().logicalLineForDisplayRow(row)
    }

    public func displayRowForLogicalLine(_ line: Int, widthPoints: Float) -> Int? {
        ensureDisplayAt(widthPoints)
        return displayMap().displayRowForLine(line)
    }

    public func viewportLogicalLines(_ viewport: Viewport) -> Range<Int> {
        ensureDisplayAt(viewport.widthPoints)
        let map = displayMap()
        let total = map.totalDisplayRows()
        let first = min(max(0, viewport.firstRow), total)
        let produced = min(max(0, viewport.rowCount), max(0, total - first))
        if produced == 0 { return 0..<0 }
        guard let firstLine = map.logicalLineForDisplayRow(first),
              let lastLine = map.logicalLineForDisplayRow(first + produced - 1) else { return 0..<0 }
        return firstLine..<(lastLine + 1)
    }

    func visibleLogicalIndex(_ line: Int) -> Int {
        let l = min(max(0, line), max(0, buffer.lineCount - 1))
        if foldState.hiddenLines.isEmpty { return l }
        refreshDisplayCache()
        return displayMap().visibleLineIndex(l)
    }
}
