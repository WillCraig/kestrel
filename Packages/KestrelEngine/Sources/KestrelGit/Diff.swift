// Fast line diff engine (resync scan + imara-diff Histogram/postprocess
// fallback). Ported from core/crates/git/src/diff.rs.
import Foundation
import CKestrelGitBlood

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
    bloodDiffHunks(old, new, histogramOnly: false)
}

public func diffWindow(_ old: [String], _ new: [String], window: EditWindow) -> [Hunk] {
    let oldRange = clampRange(window.oldRange, old.count)
    let newRange = clampRange(window.newRange, new.count)
    var hunks = diffLines(
        Array(old[oldRange.lowerBound..<oldRange.upperBound]),
        Array(new[newRange.lowerBound..<newRange.upperBound]))
    for i in hunks.indices {
        let oldStart = hunks[i].oldRange.lowerBound + oldRange.lowerBound
        let oldEnd = hunks[i].oldRange.upperBound + oldRange.lowerBound
        hunks[i].oldRange = oldStart..<oldEnd
        let newStart = hunks[i].newRange.lowerBound + newRange.lowerBound
        let newEnd = hunks[i].newRange.upperBound + newRange.lowerBound
        hunks[i].newRange = newStart..<newEnd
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
            last.newRange.upperBound == hunk.newRange.lowerBound
        {
            last.oldRange = last.oldRange.lowerBound..<hunk.oldRange.upperBound
            last.newRange = last.newRange.lowerBound..<hunk.newRange.upperBound
            merged[merged.count - 1] = last
        } else {
            merged.append(hunk)
        }
    }
    hunks = merged
}

// MARK: - Blood diff core (KestrelGitBlood)
//
// The resync scan, histogram fallback (imara-diff Histogram + Myers +
// postprocess_lines) and hunk generation live in Blood
// (Packages/KestrelGitBlood, `kestrel_git_diff_hunks`). Swift only
// interns lines to token ids and marshals caller-owned buffers:
// hunk outputs are flat (oldStart, oldEnd, newStart, newEnd) u64
// quadruples, sized with a two-call needed-count query.

struct InternedLineIDs {
    var oldIDs: [Int64]
    var newIDs: [Int64]
    var lineBytes: [UInt8]
    var lineOffsets: [UInt32]
}

func internLineIDs(old: [String], new: [String]) -> InternedLineIDs {
    var ids: [String: Int] = [:]
    var lines: [String] = []
    func intern(_ line: String) -> Int64 {
        if let existing = ids[line] { return Int64(existing) }
        let id = lines.count
        ids[line] = id
        lines.append(line)
        return Int64(id)
    }
    let oldIDs = old.map(intern)
    let newIDs = new.map(intern)
    var lineBytes: [UInt8] = []
    var lineOffsets: [UInt32] = [0]
    lineBytes.reserveCapacity(old.count + new.count)
    for line in lines {
        lineBytes.append(contentsOf: line.utf8)
        lineOffsets.append(UInt32(lineBytes.count))
    }
    return InternedLineIDs(
        oldIDs: oldIDs, newIDs: newIDs, lineBytes: lineBytes, lineOffsets: lineOffsets)
}

private func callBloodHunks(
    _ interned: InternedLineIDs,
    histogramOnly: Bool,
    outHunks: UnsafeMutableBufferPointer<UInt64>
) -> Int64 {
    var writtenCount: UInt32 = 0
    return interned.oldIDs.withUnsafeBufferPointer { oldBuffer in
        interned.newIDs.withUnsafeBufferPointer { newBuffer in
            interned.lineBytes.withUnsafeBufferPointer { bytesBuffer in
                interned.lineOffsets.withUnsafeBufferPointer { offsetsBuffer in
                    if histogramOnly {
                        return kestrel_git_histogram_hunks(
                            oldBuffer.baseAddress, oldBuffer.count,
                            newBuffer.baseAddress, newBuffer.count,
                            bytesBuffer.baseAddress, bytesBuffer.count,
                            offsetsBuffer.baseAddress, offsetsBuffer.count,
                            outHunks.baseAddress, outHunks.count,
                            &writtenCount, 1)
                    }
                    return kestrel_git_diff_hunks(
                        oldBuffer.baseAddress, oldBuffer.count,
                        newBuffer.baseAddress, newBuffer.count,
                        bytesBuffer.baseAddress, bytesBuffer.count,
                        offsetsBuffer.baseAddress, offsetsBuffer.count,
                        outHunks.baseAddress, outHunks.count,
                        &writtenCount, 1)
                }
            }
        }
    }
}

func bloodDiffHunks(_ old: [String], _ new: [String], histogramOnly: Bool) -> [Hunk] {
    let interned = internLineIDs(old: old, new: new)
    var emptyOut: [UInt64] = []
    let needed = emptyOut.withUnsafeMutableBufferPointer {
        callBloodHunks(interned, histogramOnly: histogramOnly, outHunks: $0)
    }
    precondition(needed >= 0, "KestrelGitBlood rejected diff input")
    if needed == 0 { return [] }
    var out = [UInt64](repeating: 0, count: Int(needed) * 4)
    let written = out.withUnsafeMutableBufferPointer {
        callBloodHunks(interned, histogramOnly: histogramOnly, outHunks: $0)
    }
    precondition(written == needed, "KestrelGitBlood hunk count changed between calls")
    var hunks: [Hunk] = []
    hunks.reserveCapacity(Int(needed))
    var index = 0
    while index < Int(needed) {
        let base = index * 4
        hunks.append(Hunk(
            oldRange: Int(out[base])..<Int(out[base + 1]),
            newRange: Int(out[base + 2])..<Int(out[base + 3])))
        index += 1
    }
    return hunks
}

/// Hard-region fallback: imara-diff's Histogram algorithm with line
/// post-processing (the same engine kestrel-core's `diff.rs` calls),
/// so hunk attribution matches Rust for ambiguous repeated-line regions.
/// Implemented in Blood; see `kestrel_git_histogram_hunks`.
func histogramHunks(_ old: [String], _ new: [String]) -> [Hunk] {
    bloodDiffHunks(old, new, histogramOnly: true)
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
        let delta =
            (newRange.upperBound - newRange.lowerBound)
            - (oldRange.upperBound - oldRange.lowerBound)
        let reachesEOF =
            oldRange.upperBound == baseLines.count
            && newRange.upperBound == newLines.count

        var out: [Hunk] = []
        out.reserveCapacity(hunks.count + 1)
        var after: [Hunk] = []
        for hunk in hunks {
            if hunk.oldRange.upperBound <= oldRange.lowerBound
                && hunk.newRange.upperBound <= newRange.lowerBound
            {
                out.append(hunk)
            } else if hunk.oldRange.lowerBound >= oldRange.upperBound
                && hunk.newRange.lowerBound >= newRange.upperBound
                && !(reachesEOF
                    && hunk.oldRange.lowerBound == oldRange.upperBound
                    && hunk.newRange.lowerBound == newRange.upperBound)
            {
                let ns = max(0, hunk.newRange.lowerBound + delta)
                let ne = max(ns, hunk.newRange.upperBound + delta)
                after.append(Hunk(oldRange: hunk.oldRange, newRange: ns..<ne))
            }
        }
        var windowHunks = KestrelGit.diffLines(
            Array(baseLines[oldRange.lowerBound..<oldRange.upperBound]),
            Array(newLines[newRange.lowerBound..<newRange.upperBound]))
        for index in windowHunks.indices {
            let oldStart = windowHunks[index].oldRange.lowerBound + oldRange.lowerBound
            let oldEnd = windowHunks[index].oldRange.upperBound + oldRange.lowerBound
            windowHunks[index].oldRange = oldStart..<oldEnd
            let newStart = windowHunks[index].newRange.lowerBound + newRange.lowerBound
            let newEnd = windowHunks[index].newRange.upperBound + newRange.lowerBound
            windowHunks[index].newRange = newStart..<newEnd
        }
        out.append(contentsOf: windowHunks)
        out.append(contentsOf: after)
        mergeAdjacent(&out)
        hunks = out
        return hunks
    }
}
