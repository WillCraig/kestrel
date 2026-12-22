// Fast line diff engine (resync scan + LCS/histogram-style fallback).
// Ported from core/crates/git/src/diff.rs.
import Foundation

private let confirmRun = 3
private let maxResyncSkip = 64

/// A change to a contiguous block of lines. Ranges are half-open line
/// indices in the base and live texts.
public struct Hunk: Equatable, Hashable, Sendable {
    public var oldRange: Range<Int>
    public var newRange: Range<Int>

    public init(oldRange: Range<Int>, newRange: Range<Int>) {
        self.oldRange = oldRange
        self.newRange = newRange
    }

    public init(oldRange: Range<Int>, newRange: Range<Int>, unchecked: Bool) {
        if unchecked {
            self.oldRange = Range(uncheckedBounds: (oldRange.lowerBound, oldRange.upperBound))
            self.newRange = Range(uncheckedBounds: (newRange.lowerBound, newRange.upperBound))
        } else {
            self.oldRange = oldRange
            self.newRange = newRange
        }
    }

    public var oldLen: Int { max(0, oldRange.upperBound - oldRange.lowerBound) }
    public var newLen: Int { max(0, newRange.upperBound - newRange.lowerBound) }

    public func mark() -> GutterMark {
        gutterForHunk(oldLines: oldLen, newLines: newLen)
    }

    /// Line in the live text the gutter should mark for this hunk.
    public func gutterLine(newLineCount: Int) -> Int? {
        if newLineCount == 0 { return nil }
        let line: Int
        switch mark() {
        case .deleted:
            line = max(0, newRange.lowerBound - 1)
        case .added, .modified:
            line = newRange.lowerBound
        }
        return min(line, newLineCount - 1)
    }
}

/// Region of old/new lines that changed since the last diff.
public struct EditWindow: Equatable, Hashable, Sendable {
    public var oldRange: Range<Int>
    public var newRange: Range<Int>

    public init(oldRange: Range<Int>, newRange: Range<Int>) {
        self.oldRange = oldRange
        self.newRange = newRange
    }

    public init(old: Range<Int>, new: Range<Int>) {
        self.oldRange = old
        self.newRange = new
    }
}

/// Splits `text` into lines including their `\n` terminators.
public func splitLines(_ text: String) -> [String] {
    if text.isEmpty { return [] }
    let utf8 = Array(text.utf8)
    var lines: [String] = []
    var start = 0
    var i = 0
    while i < utf8.count {
        if utf8[i] == 0x0A {
            lines.append(String(decoding: utf8[start..<(i + 1)], as: UTF8.self))
            start = i + 1
        }
        i += 1
    }
    if start < utf8.count {
        lines.append(String(decoding: utf8[start...], as: UTF8.self))
    }
    return lines
}

public func diffTexts(_ old: String, _ new: String) -> [Hunk] {
    diffLines(splitLines(old), splitLines(new))
}

public func diffLines(_ old: [String], _ new: [String]) -> [Hunk] {
    var hunks: [Hunk] = []
    scanDiff(old, new, oldOffset: 0, newOffset: 0, hunks: &hunks)
    mergeAdjacent(&hunks)
    return hunks
}

public func diffWindow(_ old: [String], _ new: [String], window: EditWindow) -> [Hunk] {
    let oldRange = clampRange(window.oldRange, old.count)
    let newRange = clampRange(window.newRange, new.count)
    var hunks = diffLines(
        Array(old[oldRange.lowerBound..<oldRange.upperBound]),
        Array(new[newRange.lowerBound..<newRange.upperBound]))
    for i in hunks.indices {
        hunks[i].oldRange = (hunks[i].oldRange.lowerBound + oldRange.lowerBound)
            ..< (hunks[i].oldRange.upperBound + oldRange.lowerBound)
        hunks[i].newRange = (hunks[i].newRange.lowerBound + newRange.lowerBound)
            ..< (hunks[i].newRange.upperBound + newRange.lowerBound)
    }
    return hunks
}

public func changedSpan(old: [String], new: [String]) -> EditWindow {
    var prefix = 0
    while prefix < old.count && prefix < new.count && old[prefix] == new[prefix] {
        prefix += 1
    }
    let maxSuffix = min(old.count - prefix, new.count - prefix)
    var suffix = 0
    while suffix < maxSuffix && old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
        suffix += 1
    }
    return EditWindow(
        oldRange: prefix..<(old.count - suffix),
        newRange: prefix..<(new.count - suffix))
}

func clampRange(_ range: Range<Int>, _ len: Int) -> Range<Int> {
    let start = min(max(0, range.lowerBound), len)
    let end = max(start, min(range.upperBound, len))
    return start..<end
}

private func mergeAdjacent(_ hunks: inout [Hunk]) {
    var merged: [Hunk] = []
    merged.reserveCapacity(hunks.count)
    for hunk in hunks {
        if var last = merged.last,
           last.oldRange.upperBound == hunk.oldRange.lowerBound,
           last.newRange.upperBound == hunk.newRange.lowerBound {
            last.oldRange = last.oldRange.lowerBound..<hunk.oldRange.upperBound
            last.newRange = last.newRange.lowerBound..<hunk.newRange.upperBound
            merged[merged.count - 1] = last
        } else {
            merged.append(hunk)
        }
    }
    hunks = merged
}

private func scanDiff(
    _ old: [String],
    _ new: [String],
    oldOffset: Int,
    newOffset: Int,
    hunks: inout [Hunk]
) {
    var i = 0
    var j = 0
    while true {
        while i < old.count && j < new.count && old[i] == new[j] {
            i += 1
            j += 1
        }
        if i == old.count && j == new.count { break }
        if i == old.count {
            hunks.append(Hunk(
                oldRange: (oldOffset + i)..<(oldOffset + i),
                newRange: (newOffset + j)..<(newOffset + new.count)))
            break
        }
        if j == new.count {
            hunks.append(Hunk(
                oldRange: (oldOffset + i)..<(oldOffset + old.count),
                newRange: (newOffset + j)..<(newOffset + j)))
            break
        }
        if let (di, dj) = findResync(old, new, i, j) {
            hunks.append(Hunk(
                oldRange: (oldOffset + i)..<(oldOffset + i + di),
                newRange: (newOffset + j)..<(newOffset + j + dj)))
            i += di
            j += dj
        } else {
            var rest = histogramHunks(Array(old[i...]), Array(new[j...]))
            for index in rest.indices {
                rest[index].oldRange = (rest[index].oldRange.lowerBound + oldOffset + i)
                    ..< (rest[index].oldRange.upperBound + oldOffset + i)
                rest[index].newRange = (rest[index].newRange.lowerBound + newOffset + j)
                    ..< (rest[index].newRange.upperBound + newOffset + j)
            }
            hunks.append(contentsOf: rest)
            break
        }
    }
}

private func findResync(_ old: [String], _ new: [String], _ i: Int, _ j: Int) -> (Int, Int)? {
    let maxTotal = 2 * maxResyncSkip
    var total = 1
    while total <= maxTotal {
        let diLo = max(0, total - maxResyncSkip)
        let diHi = min(total, maxResyncSkip)
        var di = diLo
        while di <= diHi {
            let dj = total - di
            if i + di <= old.count && j + dj <= new.count {
                if confirmsResync(old, new, i + di, j + dj) {
                    return (di, dj)
                }
            }
            di += 1
        }
        total += 1
    }
    return nil
}

private func confirmsResync(_ old: [String], _ new: [String], _ a: Int, _ b: Int) -> Bool {
    var x = a
    var y = b
    var matched = 0
    while x < old.count && y < new.count && old[x] == new[y] {
        x += 1
        y += 1
        matched += 1
        if matched >= confirmRun { return true }
    }
    return (x == old.count && y == new.count)
        || (matched >= 1 && (x == old.count || y == new.count))
}

/// LCS-based fallback for hard regions (replaces imara-diff's Histogram
/// in the pure-Swift port; hunks reconstruct the new text exactly).
private func histogramHunks(_ old: [String], _ new: [String]) -> [Hunk] {
    var prefix = 0
    while prefix < old.count && prefix < new.count && old[prefix] == new[prefix] { prefix += 1 }
    let maxSuffix = min(old.count - prefix, new.count - prefix)
    var suffix = 0
    while suffix < maxSuffix && old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
        suffix += 1
    }
    let oldMid = Array(old[prefix..<(old.count - suffix)])
    let newMid = Array(new[prefix..<(new.count - suffix)])
    if oldMid.isEmpty && newMid.isEmpty { return [] }
    if oldMid.isEmpty || newMid.isEmpty {
        return [Hunk(
            oldRange: prefix..<(prefix + oldMid.count),
            newRange: prefix..<(prefix + newMid.count))]
    }

    let n = oldMid.count
    let m = newMid.count
    if n > 4000 || m > 4000 || n * m > 4_000_000 {
        return [Hunk(
            oldRange: prefix..<(prefix + n),
            newRange: prefix..<(prefix + m))]
    }

    // Suffix LCS lengths: dp[i][j] = LCS(oldMid[i...], newMid[j...]).
    let width = m + 1
    var dp = [Int](repeating: 0, count: (n + 1) * width)
    if n > 0 && m > 0 {
        var i = n - 1
        while i >= 0 {
            var j = m - 1
            while j >= 0 {
                if oldMid[i] == newMid[j] {
                    dp[i * width + j] = dp[(i + 1) * width + (j + 1)] + 1
                } else {
                    dp[i * width + j] = max(dp[(i + 1) * width + j], dp[i * width + (j + 1)])
                }
                j -= 1
            }
            i -= 1
        }
    }

    var hunks: [Hunk] = []
    var i = 0
    var j = 0
    var runOld: Int?
    var runNew: Int?
    func closeRun(atOld oi: Int, atNew ni: Int) {
        if let startOld = runOld, let startNew = runNew {
            hunks.append(Hunk(
                oldRange: (prefix + startOld)..<(prefix + oi),
                newRange: (prefix + startNew)..<(prefix + ni)))
        }
        runOld = nil
        runNew = nil
    }
    while i < n || j < m {
        if i < n && j < m && oldMid[i] == newMid[j] {
            closeRun(atOld: i, atNew: j)
            i += 1
            j += 1
        } else if j == m || (i < n && (j >= m || dp[(i + 1) * width + j] >= dp[i * width + (j + 1)])) {
            if runOld == nil { runOld = i; runNew = j }
            i += 1
        } else {
            if runOld == nil { runOld = i; runNew = j }
            j += 1
        }
    }
    closeRun(atOld: i, atNew: j)
    mergeAdjacent(&hunks)
    return hunks
}

/// Stateful differ for one file, caching the base text and latest hunks
/// and supporting incremental rediff over an EditWindow.
public struct LineDiffer: Equatable, Sendable {
    private var baseLines: [String]
    private var storedBaseText: String
    public private(set) var hunks: [Hunk]
    private var hasDiff: Bool

    public init(baseText: String) {
        self.storedBaseText = baseText
        self.baseLines = splitLines(baseText)
        self.hunks = []
        self.hasDiff = false
    }

    public var baseText: String { storedBaseText }
    public var oldLineCount: Int { baseLines.count }

    public mutating func setBase(_ baseText: String) {
        storedBaseText = baseText
        baseLines = splitLines(baseText)
        hunks = []
        hasDiff = false
    }

    public mutating func diff(_ new: String) -> [Hunk] {
        diffLines(splitLines(new))
    }

    public mutating func diffLines(_ newLines: [String]) -> [Hunk] {
        let result = KestrelGit.diffLines(baseLines, newLines)
        hunks = result
        hasDiff = true
        return hunks
    }

    public mutating func rediff(_ new: String, window: EditWindow) -> [Hunk] {
        rediffLines(splitLines(new), window: window)
    }

    public mutating func rediffLines(_ newLines: [String], window: EditWindow) -> [Hunk] {
        if !hasDiff {
            return diffLines(newLines)
        }
        let oldRange = clampRange(window.oldRange, baseLines.count)
        let newRange = clampRange(window.newRange, newLines.count)
        let delta = (newRange.upperBound - newRange.lowerBound)
            - (oldRange.upperBound - oldRange.lowerBound)
        let reachesEOF = oldRange.upperBound == baseLines.count
            && newRange.upperBound == newLines.count

        var out: [Hunk] = []
        out.reserveCapacity(hunks.count + 1)
        var after: [Hunk] = []
        for hunk in hunks {
            if hunk.oldRange.upperBound <= oldRange.lowerBound
                && hunk.newRange.upperBound <= newRange.lowerBound {
                out.append(hunk)
            } else if hunk.oldRange.lowerBound >= oldRange.upperBound
                && hunk.newRange.lowerBound >= newRange.upperBound
                && !(reachesEOF
                    && hunk.oldRange.lowerBound == oldRange.upperBound
                    && hunk.newRange.lowerBound == newRange.upperBound) {
                let ns = max(0, hunk.newRange.lowerBound + delta)
                let ne = max(ns, hunk.newRange.upperBound + delta)
                after.append(Hunk(oldRange: hunk.oldRange, newRange: ns..<ne))
            }
        }
        var windowHunks = KestrelGit.diffLines(
            Array(baseLines[oldRange.lowerBound..<oldRange.upperBound]),
            Array(newLines[newRange.lowerBound..<newRange.upperBound]))
        for index in windowHunks.indices {
            windowHunks[index].oldRange = (windowHunks[index].oldRange.lowerBound + oldRange.lowerBound)
                ..< (windowHunks[index].oldRange.upperBound + oldRange.lowerBound)
            windowHunks[index].newRange = (windowHunks[index].newRange.lowerBound + newRange.lowerBound)
                ..< (windowHunks[index].newRange.upperBound + newRange.lowerBound)
        }
        out.append(contentsOf: windowHunks)
        out.append(contentsOf: after)
        mergeAdjacent(&out)
        hunks = out
        return hunks
    }
}
