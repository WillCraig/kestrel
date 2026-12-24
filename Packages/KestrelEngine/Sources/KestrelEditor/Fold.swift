// Ported from core/crates/editor/src/fold.rs
import Foundation
import KestrelSyntax

public let FOLD_LEVEL_ALL_OPEN: Int32 = 99

public enum FoldAction: String, Equatable, Sendable {
    case close
    case open
    case toggle
    case closeRecursive = "close_recursive"
    case openRecursive = "open_recursive"
    case toggleRecursive = "toggle_recursive"
    case openAtCursor = "open_at_cursor"
    case update
    case reset
    case foldMore = "fold_more"
    case foldLess = "fold_less"
    case closeAll = "close_all"
    case openAll = "open_all"
    public var asString: String { rawValue }
}

public struct FoldKey: Hashable, Comparable, Sendable {
    public var startByte: Int
    public var endByte: Int
    public init(startByte: Int, endByte: Int) {
        self.startByte = startByte
        self.endByte = endByte
    }
    public static func < (a: FoldKey, b: FoldKey) -> Bool {
        a.startByte != b.startByte ? a.startByte < b.startByte : a.endByte < b.endByte
    }
}

public struct InstalledFold: Equatable, Sendable {
    public var key: FoldKey
    public var startRow: Int
    public var endRow: Int
    public var level: UInt32
}

public struct FoldState: Equatable {
    public internal(set) var ranges: [InstalledFold] = []
    public internal(set) var manual: [FoldKey: Bool] = [:]
    public internal(set) var foldlevel: Int32 = FOLD_LEVEL_ALL_OPEN
    public internal(set) var enabled: Bool = true
    /// Monotonic cache key bumped whenever installed folds, manual
    /// overrides, fold level, enabled state, or hidden rows change.
    /// It never moves backwards, including across composition cancel.
    public internal(set) var version: UInt64 = 0
    private var hidden: [Range<Int>] = []

    public init() {}

    public mutating func install(_ input: [FoldRange]) {
        let installed = Self.installedFolds(from: input)
        let keys = Set(installed.map { $0.key })
        let newManual = manual.filter { keys.contains($0.key) }
        if installed != ranges || newManual != manual {
            ranges = installed
            manual = newManual
            bump()
        }
    }

    /// Computes the effective installed fold list for `input` (drops
    /// invalid ranges, sorts, dedups, laminarizes, labels levels) without
    /// mutating fold state.
    static func installedFolds(from input: [FoldRange]) -> [InstalledFold] {
        var candidates = input.filter { $0.endByte > $0.startByte && $0.endRow > $0.startRow }
        candidates.sort { a, b in
            a.startByte != b.startByte ? a.startByte < b.startByte : a.endByte > b.endByte
        }
        var deduped: [FoldRange] = []
        for r in candidates {
            if let last = deduped.last, last.startByte == r.startByte, last.endByte == r.endByte {
                continue
            }
            deduped.append(r)
        }
        var installed: [InstalledFold] = []
        var stack: [Int] = []
        for r in deduped {
            while let top = stack.last, r.startByte >= top { stack.removeLast() }
            if let top = stack.last, r.endByte > top { continue }
            let level = UInt32(min(stack.count + 1, Int(FOLD_LEVEL_ALL_OPEN)))
            stack.append(r.endByte)
            installed.append(
                InstalledFold(
                    key: FoldKey(startByte: r.startByte, endByte: r.endByte),
                    startRow: r.startRow, endRow: r.endRow, level: level))
        }
        return installed
    }

    /// Restores the semantic fold snapshot (ranges, manual overrides,
    /// fold level, enabled flag, hidden rows) while keeping `version`
    /// monotonic. If the restored state differs from the current state,
    /// `version` advances past both current and snapshot versions so
    /// fold-version-keyed caches invalidate rather than observing a
    /// rollback to a stale preview version.
    mutating func restoreSnapshot(_ snapshot: FoldState) {
        let semanticChanged =
            ranges != snapshot.ranges
            || manual != snapshot.manual
            || foldlevel != snapshot.foldlevel
            || enabled != snapshot.enabled
            || hidden != snapshot.hidden
        ranges = snapshot.ranges
        manual = snapshot.manual
        foldlevel = snapshot.foldlevel
        enabled = snapshot.enabled
        hidden = snapshot.hidden
        if semanticChanged {
            version = max(version, snapshot.version) &+ 1
        } else if version < snapshot.version {
            version = snapshot.version
        }
    }

    public mutating func apply(_ action: FoldAction, line: Int, count: Int? = nil) {
        let count = max(1, count ?? 1)
        var changed = false
        switch action {
        case .close:
            var targets: [FoldKey] = []
            for fold in enclosing(line).reversed() where !keyClosed(fold.key, fold.level) {
                targets.append(fold.key)
                if targets.count >= count { break }
            }
            if !targets.isEmpty {
                for k in targets { changed = SetManual(k, true) || changed }
                changed = setEnabledEntry(true) || changed
            }
        case .open:
            var targets: [FoldKey] = []
            for fold in enclosing(line) where storedClosed(fold.key, fold.level) {
                targets.append(fold.key)
                if targets.count >= count { break }
            }
            for k in targets { changed = SetManual(k, false) || changed }
        case .toggle:
            guard let innermost = enclosing(line).last else { break }
            let closed = keyClosed(innermost.key, innermost.level)
            var targets: [FoldKey] = []
            for fold in enclosing(line).reversed() where keyClosed(fold.key, fold.level) == closed {
                targets.append(fold.key)
                if targets.count >= count { break }
            }
            for k in targets { changed = SetManual(k, !closed) || changed }
            if !closed { changed = setEnabledEntry(true) || changed }
        case .closeRecursive:
            if let target = enclosing(line).first {
                for k in subtreeKeys(target.key) { changed = SetManual(k, true) || changed }
                changed = setEnabledEntry(true) || changed
            }
        case .openRecursive:
            if let target = enclosing(line).first {
                for k in subtreeKeys(target.key) { changed = SetManual(k, false) || changed }
            }
        case .toggleRecursive:
            if let target = enclosing(line).first {
                let newClosed = !keyClosed(target.key, target.level)
                for k in subtreeKeys(target.key) { changed = SetManual(k, newClosed) || changed }
                if newClosed { changed = setEnabledEntry(true) || changed }
            }
        case .openAtCursor:
            changed = revealLineInternal(line) || changed
        case .update:
            changed = clearManualEntry() || changed
            changed = setEnabledEntry(true) || changed
            changed = revealLineInternal(line) || changed
        case .reset:
            changed = clearManualEntry() || changed
            changed = setEnabledEntry(true) || changed
        case .foldMore:
            let delta = Int32(min(count, Int(Int32.max)))
            let level = foldlevel > Int32.min + delta ? foldlevel - delta : Int32.min
            changed = setFoldlevelEntry(level) || changed
            changed = clearManualEntry() || changed
            changed = setEnabledEntry(true) || changed
        case .foldLess:
            let delta = Int32(min(count, Int(Int32.max)))
            let level = foldlevel < Int32.max - delta ? foldlevel + delta : Int32.max
            changed = setFoldlevelEntry(level) || changed
            changed = clearManualEntry() || changed
        case .closeAll:
            changed = setFoldlevelEntry(0) || changed
            changed = clearManualEntry() || changed
            changed = setEnabledEntry(true) || changed
        case .openAll:
            changed = setFoldlevelEntry(FOLD_LEVEL_ALL_OPEN) || changed
            changed = clearManualEntry() || changed
        }
        if changed { bump() }
    }

    public var hiddenLines: [Range<Int>] { hidden }

    public func isClosedHeader(_ line: Int) -> InstalledFold? {
        ranges.first {
            $0.startRow == line && $0.endRow > $0.startRow && keyClosed($0.key, $0.level)
        }
    }

    public func enclosing(_ line: Int) -> [InstalledFold] {
        ranges.filter { $0.startRow <= line && line <= $0.endRow }
    }

    public func isEffectiveClosed(_ fold: InstalledFold) -> Bool { keyClosed(fold.key, fold.level) }

    public mutating func remapEdit(
        replacedBytes: Range<Int>, newByteLen: Int, lineDelta: Int,
        lineOfByte: (Int) -> Int
    ) {
        let a = min(replacedBytes.lowerBound, replacedBytes.upperBound)
        let b = max(replacedBytes.lowerBound, replacedBytes.upperBound)
        let newRanges = ranges.map { fold -> InstalledFold in
            let startByte = mapStart(fold.key.startByte, a, b, newByteLen)
            let endByte = mapEnd(fold.key.endByte, a, b, newByteLen)
            let strictlyBefore = fold.key.endByte < a || (fold.key.endByte == a && a < b)
            let strictlyAfter = fold.key.startByte >= b
            let (sr, er): (Int, Int)
            if strictlyBefore {
                (sr, er) = (fold.startRow, fold.endRow)
            } else if strictlyAfter {
                (sr, er) = (shiftRow(fold.startRow, lineDelta), shiftRow(fold.endRow, lineDelta))
            } else {
                (sr, er) = (lineOfByte(startByte), lineOfByte(endByte))
            }
            return InstalledFold(
                key: FoldKey(startByte: startByte, endByte: endByte),
                startRow: sr, endRow: er, level: fold.level)
        }
        var newManual: [FoldKey: Bool] = [:]
        for (key, closed) in manual {
            newManual[
                FoldKey(
                    startByte: mapStart(key.startByte, a, b, newByteLen),
                    endByte: mapEnd(key.endByte, a, b, newByteLen))] = closed
        }
        if newRanges != ranges || newManual != manual {
            ranges = newRanges
            manual = newManual
            bump()
        }
    }

    public mutating func revealLine(_ line: Int) {
        if revealLineInternal(line) { bump() }
    }

    private mutating func revealLineInternal(_ line: Int) -> Bool {
        var changed = false
        for fold in enclosing(line) where keyClosed(fold.key, fold.level) {
            changed = SetManual(fold.key, false) || changed
        }
        return changed
    }

    public mutating func adoptFoldClosedState(
        manual incoming: [FoldKey: Bool], foldlevel: Int32, enabled: Bool
    ) {
        let keys = Set(ranges.map { $0.key })
        let newManual = incoming.filter { keys.contains($0.key) }
        let newLevel = max(0, min(FOLD_LEVEL_ALL_OPEN, foldlevel))
        if newManual != manual || newLevel != foldlevel || enabled != self.enabled {
            manual = newManual
            self.foldlevel = newLevel
            self.enabled = enabled
            bump()
        }
    }

    public mutating func setFoldlevel(_ level: Int32) {
        if setFoldlevelEntry(level) { bump() }
    }

    public mutating func setFoldlevelClearManual(_ level: Int32) {
        var changed = setFoldlevelEntry(level)
        changed = clearManualEntry() || changed
        if changed { bump() }
    }

    public mutating func setEnabled(_ enabled: Bool) {
        if setEnabledEntry(enabled) { bump() }
    }

    public var maxLevel: UInt32 { ranges.map { $0.level }.max() ?? 0 }

    public mutating func clearRanges() {
        if !ranges.isEmpty || !manual.isEmpty {
            ranges.removeAll()
            manual.removeAll()
            bump()
        }
    }

    public mutating func clear() {
        if !ranges.isEmpty || !manual.isEmpty || foldlevel != FOLD_LEVEL_ALL_OPEN || !enabled {
            ranges.removeAll()
            manual.removeAll()
            foldlevel = FOLD_LEVEL_ALL_OPEN
            enabled = true
            bump()
        }
    }

    private func keyClosed(_ key: FoldKey, _ level: UInt32) -> Bool {
        enabled && storedClosed(key, level)
    }
    private func storedClosed(_ key: FoldKey, _ level: UInt32) -> Bool {
        manual[key] ?? (Int32(level) > foldlevel)
    }
    private func subtreeKeys(_ outer: FoldKey) -> [FoldKey] {
        ranges.filter { $0.key.startByte >= outer.startByte && $0.key.endByte <= outer.endByte }.map
        { $0.key }
    }
    private mutating func SetManual(_ key: FoldKey, _ closed: Bool) -> Bool {
        let prev = manual[key]
        manual[key] = closed
        return prev != closed
    }
    private mutating func clearManualEntry() -> Bool {
        let changed = !manual.isEmpty
        manual.removeAll()
        return changed
    }
    private mutating func setEnabledEntry(_ enabled: Bool) -> Bool {
        if self.enabled != enabled {
            self.enabled = enabled
            return true
        }
        return false
    }
    private mutating func setFoldlevelEntry(_ level: Int32) -> Bool {
        let l = max(0, min(FOLD_LEVEL_ALL_OPEN, level))
        if foldlevel != l {
            foldlevel = l
            return true
        }
        return false
    }
    private mutating func bump() {
        version = version &+ 1
        rebuildHidden()
    }
    private mutating func rebuildHidden() {
        var intervals: [Range<Int>] = []
        if enabled {
            for fold in ranges where fold.endRow > fold.startRow && keyClosed(fold.key, fold.level)
            {
                let start = fold.startRow + 1
                let end = fold.endRow + 1
                if start < end { intervals.append(start..<end) }
            }
        }
        intervals.sort { a, b in
            a.lowerBound != b.lowerBound ? a.lowerBound < b.lowerBound : a.upperBound < b.upperBound
        }
        var merged: [Range<Int>] = []
        for r in intervals {
            if let last = merged.last, r.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                merged.append(r)
            }
        }
        hidden = merged
    }
}

private func mapStart(_ p: Int, _ a: Int, _ b: Int, _ newLen: Int) -> Int {
    if p < a { return p }
    if p == a { return a == b ? a + newLen : a }
    if p < b { return a }
    if p == b { return a + newLen }
    return p - (b - a) + newLen
}

private func mapEnd(_ p: Int, _ a: Int, _ b: Int, _ newLen: Int) -> Int {
    if p < a { return p }
    if p == a { return a == b ? a + newLen : a }
    if p <= b { return a + newLen }
    return p - (b - a) + newLen
}

private func shiftRow(_ row: Int, _ delta: Int) -> Int {
    if delta >= 0 { return row + delta }
    return max(0, row + delta)
}
