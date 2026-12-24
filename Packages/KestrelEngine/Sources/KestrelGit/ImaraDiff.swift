// Exact Swift port of imara-diff 0.2.0's Histogram algorithm, Myers
// fallback, and `postprocess_lines` (MIT/Apache-2.0, vendored in the
// Rust crate's Cargo registry; behavior mirrored line-for-line so
// KestrelGit hunk attribution matches kestrel-core's `diff.rs`).
//
// The port operates on interned line tokens (Int ids) and boolean
// removed/added flag arrays, exactly like the Rust crate. It is only
// invoked for hard diff regions that the fast resync scan cannot align,
// matching `diff.rs::histogram_hunks`.
import Foundation

private let imaraMaxChainLen = 63

private enum ImaraOccurrences {
    case none
    case some
    case common
}

// MARK: - Postprocess helpers (util.rs)

private func imaraFindNextChange(_ changes: [Bool], pos: Int) -> Int? {
    var index = pos
    while index < changes.count {
        if changes[index] { return index - pos }
        index += 1
    }
    return nil
}

private func imaraFindHunkEnd(_ changes: [Bool], pos: Int) -> Int {
    var index = pos
    while index < changes.count && changes[index] {
        index += 1
    }
    return index
}

private func imaraFindHunkStart(_ changes: [Bool], pos: Int) -> Int {
    var index = pos
    var count = 0
    while index > 0 && changes[index - 1] {
        index -= 1
        count += 1
    }
    return pos - count
}

private struct ImaraHunkRange {
    var beforeStart = 0
    var beforeEnd = 0
    var afterStart = 0
    var afterEnd = 0

    mutating func nextHunk(removed: [Bool], added: [Bool]) -> Bool {
        guard let off = imaraFindNextChange(added, pos: afterEnd) else { return false }
        var offBefore = 0
        while true {
            let unchangedTokens =
                imaraFindNextChange(removed, pos: beforeEnd)
                ?? (removed.count - beforeEnd)
            if offBefore + unchangedTokens > off {
                beforeStart = beforeEnd + (off - offBefore)
                beforeEnd = beforeStart
                break
            }
            offBefore += unchangedTokens
            beforeStart = beforeEnd + unchangedTokens
            beforeEnd = imaraFindHunkEnd(removed, pos: beforeEnd + unchangedTokens)
            if offBefore == off {
                break
            }
        }
        afterStart = afterEnd + off
        afterEnd = imaraFindHunkEnd(added, pos: afterStart)
        return true
    }
}

private struct ImaraIndents {
    var indent: UInt8
    var prevIndent: UInt8
    var nextIndent: UInt8
    var leadingBlanks: UInt8
    var trailingBlanks: UInt8
}

private let imaraBlank: UInt8 = UInt8.max
private let imaraIndentMax: UInt8 = 200
private let imaraBlankCap = 20

private func imaraIndentOfLine(_ line: String) -> UInt8 {
    var level = 0
    for byte in line.utf8 {
        switch byte {
        case 0x20:  // space
            level += 1
        case 0x09:  // tab
            level += 8 - level % 8
        case 0x0D, 0x0A, 0x0C:  // \r \n \f
            continue
        default:
            return UInt8(truncatingIfNeeded: level)
        }
        if level >= Int(imaraIndentMax) {
            return UInt8(truncatingIfNeeded: level)
        }
    }
    return imaraBlank
}

private func imaraIndentsAtToken(
    tokens: [Int],
    indentLevels: [UInt8],
    tokenIndex: Int
) -> ImaraIndents {
    var leadingBlanks = tokenIndex
    var prevIndent = imaraBlank
    var blanks = 0
    var index = tokenIndex - 1
    var found = false
    while index >= 0 {
        if blanks == imaraBlankCap {
            leadingBlanks = blanks
            prevIndent = 0
            found = true
            break
        }
        let level = indentLevels[tokens[index]]
        if level != imaraBlank {
            leadingBlanks = blanks
            prevIndent = level
            found = true
            break
        }
        blanks += 1
        index -= 1
    }
    if !found {
        leadingBlanks = tokenIndex
        prevIndent = imaraBlank
    }

    var trailingBlanks = tokenIndex
    var nextIndent = imaraBlank
    if tokenIndex < tokens.count {
        var blanksAfter = 0
        var scan = tokenIndex + 1
        var foundAfter = false
        while scan < tokens.count {
            if blanksAfter == imaraBlankCap {
                trailingBlanks = blanksAfter
                nextIndent = 0
                foundAfter = true
                break
            }
            let level = indentLevels[tokens[scan]]
            if level != imaraBlank {
                trailingBlanks = blanksAfter
                nextIndent = level
                foundAfter = true
                break
            }
            blanksAfter += 1
            scan += 1
        }
        if !foundAfter {
            trailingBlanks = tokenIndex
            nextIndent = imaraBlank
        }
    } else {
        trailingBlanks = 0
        nextIndent = imaraBlank
    }

    let indent = tokenIndex < tokens.count ? indentLevels[tokens[tokenIndex]] : imaraBlank
    return ImaraIndents(
        indent: indent,
        prevIndent: prevIndent,
        nextIndent: nextIndent,
        leadingBlanks: UInt8(truncatingIfNeeded: leadingBlanks),
        trailingBlanks: UInt8(truncatingIfNeeded: trailingBlanks))
}

private struct ImaraScore {
    var indent: Int32
    var penalty: Int32
}

private let startOfFilePenalty: Int32 = 1
private let endOfFilePenalty: Int32 = 21
private let totalBlankLineWeight: Int32 = -30
private let trailingBlankLinesWeight: Int32 = 6
private let relativeIndentPenalty: Int32 = -4
private let relativeIndentWithBlankPenalty: Int32 = 10
private let relativeOutdentPenalty: Int32 = 24
private let relativeOutdentWithBlankPenalty: Int32 = 17
private let relativeDedentPenalty: Int32 = 23
private let relativeDedentWithBlankPenalty: Int32 = 17
private let indentWeight: Int32 = 60

private func imaraScore(for indents: ImaraIndents) -> ImaraScore {
    var penalty: Int32 = 0
    if indents.prevIndent == imaraBlank && indents.leadingBlanks == 0 {
        penalty += startOfFilePenalty
    }
    if indents.nextIndent == imaraBlank && indents.trailingBlanks == 0 {
        penalty += endOfFilePenalty
    }
    let trailingBlankLines: Int32 =
        indents.indent == imaraBlank
        ? Int32(indents.trailingBlanks) + 1
        : 0
    let totalBlankLines = trailingBlankLines + Int32(indents.leadingBlanks)
    penalty +=
        totalBlankLineWeight * totalBlankLines
        + trailingBlankLines * trailingBlankLinesWeight
    let indent = indents.indent == imaraBlank ? indents.nextIndent : indents.indent
    if indent != imaraBlank && indents.prevIndent != imaraBlank {
        if indent == indents.prevIndent {
            // equal
        } else if indent < indents.prevIndent {
            if indents.nextIndent <= indent {
                penalty +=
                    totalBlankLines != 0
                    ? relativeDedentWithBlankPenalty
                    : relativeDedentPenalty
            } else {
                penalty +=
                    totalBlankLines != 0
                    ? relativeOutdentWithBlankPenalty
                    : relativeOutdentPenalty
            }
        } else {
            penalty +=
                totalBlankLines != 0
                ? relativeIndentWithBlankPenalty
                : relativeIndentPenalty
        }
    }
    return ImaraScore(
        indent: indent == imaraBlank ? -1 : Int32(indent),
        penalty: penalty)
}

private func imaraScoreForRange(
    range: Range<Int>,
    tokens: [Int],
    indentLevels: [UInt8]
) -> ImaraScore {
    let start = imaraScore(
        for: imaraIndentsAtToken(
            tokens: tokens, indentLevels: indentLevels, tokenIndex: range.lowerBound))
    let end = imaraScore(
        for: imaraIndentsAtToken(
            tokens: tokens, indentLevels: indentLevels, tokenIndex: range.upperBound))
    return ImaraScore(indent: start.indent + end.indent, penalty: start.penalty + end.penalty)
}

private func imaraIsImprovement(_ score: ImaraScore, over previous: ImaraScore) -> Bool {
    let indentScore: Int32
    if previous.indent < score.indent {
        indentScore = indentWeight
    } else if previous.indent > score.indent {
        indentScore = -indentWeight
    } else {
        indentScore = 0
    }
    return (indentScore + score.penalty - previous.penalty) <= 0
}

private func imaraBestSliderEnd(
    tokens: [Int],
    indentLevels: [UInt8],
    hunk: Range<Int>,
    earliestEnd: Int
) -> Int {
    let maxSliding = 100
    var topSliderEnd = earliestEnd
    if topSliderEnd < hunk.lowerBound - 1 {
        topSliderEnd = hunk.lowerBound - 1
    }
    if hunk.upperBound > topSliderEnd + maxSliding {
        topSliderEnd = hunk.upperBound - maxSliding
    }
    let groupSize = hunk.upperBound - hunk.lowerBound
    var bestScore = imaraScoreForRange(
        range: (topSliderEnd - groupSize)..<topSliderEnd,
        tokens: tokens, indentLevels: indentLevels)
    var bestSliderEnd = topSliderEnd
    var sliderEnd = topSliderEnd + 1
    while sliderEnd <= hunk.upperBound {
        let score = imaraScoreForRange(
            range: (sliderEnd - groupSize)..<sliderEnd,
            tokens: tokens, indentLevels: indentLevels)
        if imaraIsImprovement(score, over: bestScore) {
            bestScore = score
            bestSliderEnd = sliderEnd
        }
        sliderEnd += 1
    }
    return bestSliderEnd
}

// MARK: - Postprocessor (postprocess.rs)

private struct ImaraPostprocessor {
    var added: [Bool]
    let removed: [Bool]
    let tokens: [Int]
    let indentLevels: [UInt8]
    var hunk = ImaraHunkRange()

    mutating func run() {
        while hunk.nextHunk(removed: removed, added: added) {
            var earliestEnd = 0
            var isModification = false
            while true {
                while slideUp() {}
                earliestEnd = hunk.afterEnd
                isModification = hunk.beforeStart != hunk.beforeEnd
                let hunkSizeUnexpanded = hunk.afterEnd - hunk.afterStart
                while slideDown() {
                    isModification = isModification || hunk.beforeStart != hunk.beforeEnd
                }
                if hunkSizeUnexpanded == hunk.afterEnd - hunk.afterStart {
                    break
                }
            }
            if hunk.afterEnd == earliestEnd {
                continue
            }
            if isModification {
                while hunk.beforeStart == hunk.beforeEnd {
                    if !slideUp() { break }
                }
            } else {
                let sliderEnd = imaraBestSliderEnd(
                    tokens: tokens,
                    indentLevels: indentLevels,
                    hunk: hunk.afterStart..<hunk.afterEnd,
                    earliestEnd: earliestEnd)
                var step = sliderEnd
                while step < hunk.afterEnd {
                    _ = slideUp()
                    step += 1
                }
            }
        }
    }

    private mutating func slideDown() -> Bool {
        guard hunk.afterEnd < tokens.count else { return false }
        let nextToken = tokens[hunk.afterEnd]
        guard tokens[hunk.afterStart] == nextToken else { return false }
        added[hunk.afterStart] = false
        added[hunk.afterEnd] = true
        hunk.afterStart += 1
        hunk.afterEnd = imaraFindHunkEnd(added, pos: hunk.afterEnd)
        hunk.beforeStart = hunk.beforeEnd + 1
        hunk.beforeEnd = imaraFindHunkEnd(removed, pos: hunk.beforeStart)
        return true
    }

    private mutating func slideUp() -> Bool {
        if hunk.afterStart == 0 { return false }
        if tokens[hunk.afterStart - 1] != tokens[hunk.afterEnd - 1] { return false }
        added[hunk.afterStart - 1] = true
        added[hunk.afterEnd - 1] = false
        hunk.afterEnd -= 1
        hunk.afterStart = imaraFindHunkStart(added, pos: hunk.afterStart - 1)
        hunk.beforeEnd = hunk.beforeStart - 1
        hunk.beforeStart = imaraFindHunkStart(removed, pos: hunk.beforeStart - 1)
        return true
    }
}

// MARK: - Histogram algorithm (histogram.rs, histogram/lcs.rs)

private struct ImaraLcs {
    var beforeStart = 0
    var afterStart = 0
    var len = 0
}

private struct ImaraLcsSearch {
    var lcs = ImaraLcs()
    var minOccurrences = imaraMaxChainLen + 1
    var foundCs = false

    mutating func run(before: [Int], after: [Int], occurrences: [[Int]]) {
        var pos = 0
        while pos < after.count {
            let token = after[pos]
            let count = occurrences[token].count
            if count != 0 {
                foundCs = true
                if count <= minOccurrences {
                    pos = updateLcs(
                        afterPos: pos, token: token,
                        occurrences: occurrences, before: before, after: after)
                    continue
                }
            }
            pos += 1
        }
    }

    func success() -> Bool {
        !foundCs || minOccurrences <= imaraMaxChainLen
    }

    private mutating func updateLcs(
        afterPos: Int,
        token: Int,
        occurrences: [[Int]],
        before: [Int],
        after: [Int]
    ) -> Int {
        var nextTokenIdx2 = afterPos + 1
        let occs = occurrences[token]
        var occIndex = 0
        var tokenIdx1 = occs[0]

        occurrenceLoop: while true {
            var occ = occs.count
            var start1 = tokenIdx1
            var start2 = afterPos
            while true {
                if start1 == 0 || start2 == 0 { break }
                if start1 <= before.count && start2 <= after.count
                    && before[start1 - 1] == after[start2 - 1]
                {
                    start1 -= 1
                    start2 -= 1
                    occ = min(occ, occurrences[before[start1]].count)
                } else {
                    break
                }
            }

            var end1 = tokenIdx1 + 1
            var end2 = afterPos + 1
            while end1 < before.count && end2 < after.count
                && before[end1] == after[end2]
            {
                occ = min(occ, occurrences[before[end1]].count)
                end1 += 1
                end2 += 1
            }

            if nextTokenIdx2 < end2 {
                nextTokenIdx2 = end2
            }
            let len = end2 - start2
            if lcs.len < len || minOccurrences > occ {
                minOccurrences = occ
                lcs = ImaraLcs(beforeStart: start1, afterStart: start2, len: len)
            }

            var advanced = false
            occIndex += 1
            while occIndex < occs.count {
                let nextTokenIdx = occs[occIndex]
                if nextTokenIdx > end2 {
                    tokenIdx1 = nextTokenIdx
                    advanced = true
                    break
                }
                occIndex += 1
            }
            if !advanced { break occurrenceLoop }
        }
        return nextTokenIdx2
    }
}

// MARK: - Myers fallback (myers.rs, myers/*.rs)

private final class ImaraChangeFlags {
    var before: [Bool]
    var after: [Bool]

    init(before: [Bool], after: [Bool]) {
        self.before = before
        self.after = after
    }
}

private struct ImaraFileSlice {
    let tokens: [Int]
    let indices: [Int]
    var lo: Int
    var hi: Int
    let flags: ImaraChangeFlags
    let isBefore: Bool

    var length: Int { hi - lo }
    var isEmpty: Bool { hi <= lo }

    func token(_ index: Int) -> Int { tokens[lo + index] }

    func sliced(_ range: Range<Int>) -> ImaraFileSlice {
        var copy = self
        copy.lo = lo + range.lowerBound
        copy.hi = lo + range.upperBound
        return copy
    }

    func markChanged() {
        guard isBefore else {
            for index in lo..<hi {
                flags.after[indices[index]] = true
            }
            return
        }
        for index in lo..<hi {
            flags.before[indices[index]] = true
        }
    }

    mutating func stripCommon(_ other: inout ImaraFileSlice) {
        let prefix = imaraSliceCommonPrefix(self, other)
        var suffix = imaraSliceCommonPostfix(self, other, afterPrefix: prefix)
        lo += prefix
        other.lo += prefix
        suffix = min(suffix, min(length, other.length))
        hi -= suffix
        other.hi -= suffix
    }
}

private func imaraSliceCommonPrefix(_ a: ImaraFileSlice, _ b: ImaraFileSlice) -> Int {
    var count = 0
    let limit = min(a.length, b.length)
    while count < limit && a.token(count) == b.token(count) {
        count += 1
    }
    return count
}

private func imaraSliceCommonPostfix(
    _ a: ImaraFileSlice, _ b: ImaraFileSlice, afterPrefix prefix: Int
) -> Int {
    let remainingA = a.length - prefix
    let remainingB = b.length - prefix
    let limit = min(remainingA, remainingB)
    var count = 0
    while count < limit
        && a.token(a.length - 1 - count) == b.token(b.length - 1 - count)
    {
        count += 1
    }
    return count
}

private func imaraSliceCommonPostfixOffsets(
    _ a: ImaraFileSlice, _ aOffset: Int,
    _ b: ImaraFileSlice, _ bOffset: Int
) -> Int {
    var count = 0
    while count < aOffset && count < bOffset
        && a.token(aOffset - 1 - count) == b.token(bOffset - 1 - count)
    {
        count += 1
    }
    return count
}

private func imaraSliceCommonPrefixOffsets(
    _ a: ImaraFileSlice, _ aOffset: Int,
    _ b: ImaraFileSlice, _ bOffset: Int
) -> Int {
    var count = 0
    while aOffset + count < a.length && bOffset + count < b.length
        && a.token(aOffset + count) == b.token(bOffset + count)
    {
        count += 1
    }
    return count
}

private func imaraSqrt(_ value: Int) -> Int {
    if value <= 0 { return 1 }
    let bits = Int.bitWidth - value.leadingZeroBitCount
    let nbits = bits / 2
    return 1 << nbits
}

private struct ImaraMiddleSnakeSearch {
    var kvec: [Int: Int] = [:]
    var kmin: Int
    var kmax: Int
    let dmin: Int
    let dmax: Int
    let backward: Bool

    init(backward: Bool, file1: ImaraFileSlice, file2: ImaraFileSlice) {
        self.backward = backward
        self.dmin = -file2.length
        self.dmax = file1.length
        let kmid = backward ? dmin + dmax : 0
        self.kmin = kmid
        self.kmax = kmid
        let initial = backward ? file1.length : 0
        self.writeXPos(k: kmid, value: initial)
    }

    func contains(_ k: Int) -> Bool {
        kmin <= k && k <= kmax
    }

    private mutating func writeXPos(k: Int, value: Int) {
        kvec[k] = value
    }

    fileprivate func xPos(k: Int) -> Int {
        kvec[k] ?? (backward ? Int(Int32.max) : Int(Int32.min))
    }

    mutating func nextD() {
        let initVal = backward ? Int(Int32.max) : Int(Int32.min)
        if kmin > dmin {
            kmin -= 1
            writeXPos(k: kmin - 1, value: initVal)
        } else {
            kmin += 1
        }
        if kmax < dmax {
            kmax += 1
            writeXPos(k: kmax + 1, value: initVal)
        } else {
            kmax -= 1
        }
    }

    enum SearchResult {
        case snake
        case found(tokenIdx1: Int, tokenIdx2: Int)
    }

    mutating func run(
        file1: ImaraFileSlice,
        file2: ImaraFileSlice,
        check: (Int, Int) -> Bool
    ) -> SearchResult? {
        var res: SearchResult?
        var k = kmax
        while k >= kmin {
            var tokenIdx1: Int
            if backward {
                if xPos(k: k - 1) < xPos(k: k + 1) {
                    tokenIdx1 = xPos(k: k - 1)
                } else {
                    tokenIdx1 = xPos(k: k + 1) - 1
                }
            } else {
                if xPos(k: k - 1) >= xPos(k: k + 1) {
                    tokenIdx1 = xPos(k: k - 1) + 1
                } else {
                    tokenIdx1 = xPos(k: k + 1)
                }
            }
            var tokenIdx2 = tokenIdx1 - k
            let off: Int
            if backward {
                if tokenIdx1 > 0 && tokenIdx2 > 0 {
                    off = imaraSliceCommonPostfixOffsets(
                        file1, min(tokenIdx1, file1.length),
                        file2, min(tokenIdx2, file2.length))
                } else {
                    off = 0
                }
            } else if tokenIdx1 < file1.length && tokenIdx2 < file2.length
                && tokenIdx1 >= 0 && tokenIdx2 >= 0
            {
                off = imaraSliceCommonPrefixOffsets(
                    file1, tokenIdx1, file2, tokenIdx2)
            } else {
                off = 0
            }
            if off > 20 {
                res = .snake
            }
            if backward {
                tokenIdx1 -= off
                tokenIdx2 -= off
            } else {
                tokenIdx1 += off
                tokenIdx2 += off
            }
            writeXPos(k: k, value: tokenIdx1)
            if check(k, tokenIdx1) {
                return .found(tokenIdx1: tokenIdx1, tokenIdx2: tokenIdx2)
            }
            k -= 2
        }
        return res
    }

    func bestPosition(file1: ImaraFileSlice, file2: ImaraFileSlice) -> (
        distance: Int, tokenIdx1: Int
    ) {
        var bestDistance = backward ? Int.max : -1
        var bestTokenIdx1 = backward ? Int.max : -1
        var k = kmax
        while k >= kmin {
            var tokenIdx1 = xPos(k: k)
            if backward {
                tokenIdx1 = max(tokenIdx1, 0)
            } else {
                tokenIdx1 = min(tokenIdx1, file1.length)
            }
            var tokenIdx2 = tokenIdx1 - k
            if backward {
                if tokenIdx2 < 0 {
                    tokenIdx1 = k
                    tokenIdx2 = 0
                }
            } else if tokenIdx2 > file2.length {
                tokenIdx1 = file2.length + k
                tokenIdx2 = file2.length
            }
            let distance = tokenIdx1 + tokenIdx2
            if (backward && distance < bestDistance)
                || (!backward && distance > bestDistance)
            {
                bestDistance = distance
                bestTokenIdx1 = tokenIdx1
            }
            k -= 2
        }
        return (bestDistance, bestTokenIdx1)
    }

    func foundSnake(ec: Int, file1: ImaraFileSlice, file2: ImaraFileSlice) -> (Int, Int)? {
        let snakeCnt = 20
        let kHeur = 4
        var bestScore = 0
        var bestTokenIdx1 = 0
        var bestTokenIdx2 = 0
        var k = kmax
        while k >= kmin {
            let tokenIdx1 = xPos(k: k)
            let tokenIdx2 = tokenIdx1 - k
            if backward {
                if !(0..<(file1.length - snakeCnt)).contains(tokenIdx1) {
                    k -= 2
                    continue
                }
                if !(0..<(file2.length - snakeCnt)).contains(tokenIdx2) {
                    k -= 2
                    continue
                }
            } else {
                if !(snakeCnt..<file1.length).contains(tokenIdx1) {
                    k -= 2
                    continue
                }
                if !(snakeCnt..<file2.length).contains(tokenIdx2) {
                    k -= 2
                    continue
                }
            }
            let mainDiagonalDistance = abs(k)
            let distance: Int
            if backward {
                distance = (file1.length - tokenIdx1) + (file2.length - tokenIdx2)
            } else {
                distance = tokenIdx1 + tokenIdx2
            }
            let score = distance + mainDiagonalDistance
            if score > kHeur * ec && score > bestScore {
                var isSnake = true
                if backward {
                    for offset
                        in 0..<min(
                            snakeCnt, min(file1.length - tokenIdx1, file2.length - tokenIdx2))
                    {
                        if file1.token(tokenIdx1 + offset) != file2.token(tokenIdx2 + offset) {
                            isSnake = false
                            break
                        }
                    }
                } else {
                    let limit = min(snakeCnt, min(tokenIdx1, tokenIdx2))
                    for offset in 0..<limit {
                        if file1.token(tokenIdx1 - 1 - offset)
                            != file2.token(tokenIdx2 - 1 - offset)
                        {
                            isSnake = false
                            break
                        }
                    }
                }
                if isSnake {
                    bestTokenIdx1 = tokenIdx1
                    bestTokenIdx2 = tokenIdx2
                    bestScore = score
                }
            }
            k -= 2
        }
        return bestScore > 0 ? (bestTokenIdx1, bestTokenIdx2) : nil
    }
}

private struct ImaraMyersSplit {
    var tokenIdx1: Int
    var tokenIdx2: Int
    var minimizedLo: Bool
    var minimizedHi: Bool
}

private struct ImaraMyers {
    let maxCost: Int

    init(len1: Int, len2: Int) {
        let ndiags = len1 + len2 + 3
        self.maxCost = max(imaraSqrt(ndiags), 256)
    }

    mutating func run(
        file1 initialFile1: ImaraFileSlice, file2 initialFile2: ImaraFileSlice,
        needMin initialNeedMin: Bool
    ) {
        var file1 = initialFile1
        var file2 = initialFile2
        var needMin = initialNeedMin
        while true {
            file1.stripCommon(&file2)
            if file1.isEmpty {
                file2.markChanged()
                return
            } else if file2.isEmpty {
                file1.markChanged()
                return
            }
            let split = self.split(file1: file1, file2: file2, needMin: needMin)
            var left1 = file1.sliced(0..<split.tokenIdx1)
            var left2 = file2.sliced(0..<split.tokenIdx2)
            self.run(file1: left1, file2: left2, needMin: split.minimizedLo)
            left1 = file1.sliced(split.tokenIdx1..<file1.length)
            left2 = file2.sliced(split.tokenIdx2..<file2.length)
            file1 = left1
            file2 = left2
            needMin = split.minimizedHi
        }
    }

    private func split(file1: ImaraFileSlice, file2: ImaraFileSlice, needMin: Bool)
        -> ImaraMyersSplit
    {
        var forward = ImaraMiddleSnakeSearch(backward: false, file1: file1, file2: file2)
        var backward = ImaraMiddleSnakeSearch(backward: true, file1: file1, file2: file2)
        // Upstream imara-diff 0.2.0 computes `(file2.len() - file2.len()) & 1`,
        // which evaluates to false; mirror that expression without
        // dead-code warnings.
        let isOdd = ((file2.length - file2.length) & 1) != 0
        var ec = 0
        while ec <= maxCost {
            var foundSnake = false
            forward.nextD()
            if isOdd {
                if let res = forward.run(
                    file1: file1, file2: file2,
                    check: { k, tokenIdx1 in
                        backward.contains(k) && backward.xPos(k: k) <= tokenIdx1
                    })
                {
                    switch res {
                    case .snake:
                        foundSnake = true
                    case .found(let tokenIdx1, let tokenIdx2):
                        return ImaraMyersSplit(
                            tokenIdx1: tokenIdx1, tokenIdx2: tokenIdx2,
                            minimizedLo: true, minimizedHi: true)
                    }
                }
            } else {
                if forward.run(file1: file1, file2: file2, check: { _, _ in false }) != nil {
                    foundSnake = true
                }
            }

            backward.nextD()
            if !isOdd {
                if let res = backward.run(
                    file1: file1, file2: file2,
                    check: { k, tokenIdx1 in
                        forward.contains(k) && tokenIdx1 <= forward.xPos(k: k)
                    })
                {
                    switch res {
                    case .snake:
                        foundSnake = true
                    case .found(let tokenIdx1, let tokenIdx2):
                        return ImaraMyersSplit(
                            tokenIdx1: tokenIdx1, tokenIdx2: tokenIdx2,
                            minimizedLo: true, minimizedHi: true)
                    }
                }
            } else if backward.run(file1: file1, file2: file2, check: { _, _ in false }) != nil {
                foundSnake = true
            }

            if needMin {
                ec += 1
                continue
            }
            if foundSnake && ec > 256 {
                if let (tokenIdx1, tokenIdx2) = forward.foundSnake(
                    ec: ec, file1: file1, file2: file2)
                {
                    return ImaraMyersSplit(
                        tokenIdx1: tokenIdx1, tokenIdx2: tokenIdx2,
                        minimizedLo: true, minimizedHi: false)
                }
                if let (tokenIdx1, tokenIdx2) = backward.foundSnake(
                    ec: ec, file1: file1, file2: file2)
                {
                    return ImaraMyersSplit(
                        tokenIdx1: tokenIdx1, tokenIdx2: tokenIdx2,
                        minimizedLo: false, minimizedHi: true)
                }
            }
            ec += 1
        }
        let (distanceForward, tokenIdx1Forward) = forward.bestPosition(file1: file1, file2: file2)
        let (distanceBackward, tokenIdx1Backward) = backward.bestPosition(
            file1: file1, file2: file2)
        if distanceForward > file1.length + file2.length - distanceBackward {
            return ImaraMyersSplit(
                tokenIdx1: tokenIdx1Forward,
                tokenIdx2: distanceForward - tokenIdx1Forward,
                minimizedLo: true, minimizedHi: false)
        }
        return ImaraMyersSplit(
            tokenIdx1: tokenIdx1Backward,
            tokenIdx2: distanceBackward - tokenIdx1Backward,
            minimizedLo: false, minimizedHi: true)
    }
}

private func imaraShouldPruneCommonLine(_ statuses: [ImaraOccurrences], pos: Int) -> Bool {
    let windowSize = 100
    var unmatchedBefore = 0
    var commonBefore = 0
    let start = pos > windowSize ? windowSize : 0
    if start < pos {
        var index = pos - 1
        while index >= start {
            switch statuses[index] {
            case .none:
                unmatchedBefore += 1
            case .common:
                commonBefore += 1
            case .some:
                index = -1
            }
            if index >= start { index -= 1 }
        }
    }
    if unmatchedBefore == 0 { return false }

    let end = min(statuses.count, pos + windowSize)
    var unmatchedAfter = 0
    var commonAfter = 0
    if pos < end {
        var index = pos
        while index < end {
            switch statuses[index] {
            case .none:
                unmatchedAfter += 1
            case .common:
                commonAfter += 1
            case .some:
                index = end
            }
            if index < end { index += 1 }
        }
    }
    if unmatchedAfter == 0 { return false }
    let common = commonBefore + commonAfter
    let unmatched = unmatchedBefore + unmatchedAfter
    return unmatched > 3 * common
}

private func imaraMyersDiff(before: [Int], after: [Int]) -> (removed: [Bool], added: [Bool]) {
    var removed = [Bool](repeating: false, count: before.count)
    var added = [Bool](repeating: false, count: after.count)
    var occurrencesBefore = [Int](
        repeating: 0, count: max(before.max() ?? -1, after.max() ?? -1) + 1)
    var occurrencesAfter = [Int](repeating: 0, count: occurrencesBefore.count)
    for token in before { occurrencesBefore[token] += 1 }
    for token in after { occurrencesAfter[token] += 1 }
    let eqLimit1 = min(imaraSqrt(before.count), 1024)
    let eqLimit2 = min(imaraSqrt(after.count), 1024)

    func classify(_ count: Int, _ limit: Int) -> ImaraOccurrences {
        if count == 0 { return .none }
        if count >= limit { return .common }
        return .some
    }

    let statuses2 = after.map { classify(occurrencesBefore[$0], eqLimit2) }
    let statuses1 = before.map { classify(occurrencesAfter[$0], eqLimit1) }

    var tokens1: [Int] = []
    var indices1: [Int] = []
    for (index, token) in before.enumerated() {
        let status = statuses1[index]
        let prune: Bool
        switch status {
        case .none: prune = true
        case .some: prune = false
        case .common: prune = imaraShouldPruneCommonLine(statuses1, pos: index)
        }
        if prune {
            removed[index] = true
        } else {
            tokens1.append(token)
            indices1.append(index)
        }
    }
    var tokens2: [Int] = []
    var indices2: [Int] = []
    for (index, token) in after.enumerated() {
        let status = statuses2[index]
        let prune: Bool
        switch status {
        case .none: prune = true
        case .some: prune = false
        case .common: prune = imaraShouldPruneCommonLine(statuses2, pos: index)
        }
        if prune {
            added[index] = true
        } else {
            tokens2.append(token)
            indices2.append(index)
        }
    }

    let flags = ImaraChangeFlags(before: removed, after: added)
    let file1 = ImaraFileSlice(
        tokens: tokens1, indices: indices1, lo: 0, hi: tokens1.count,
        flags: flags, isBefore: true)
    let file2 = ImaraFileSlice(
        tokens: tokens2, indices: indices2, lo: 0, hi: tokens2.count,
        flags: flags, isBefore: false)
    var myers = ImaraMyers(len1: tokens1.count, len2: tokens2.count)
    myers.run(file1: file1, file2: file2, needMin: false)
    return (flags.before, flags.after)
}

// MARK: - Public entry point used by Diff.swift

func imaraDiffLines(
    oldLines: [String],
    newLines: [String]
) -> (removed: [Bool], added: [Bool]) {
    var ids: [String: Int] = [:]
    var lines: [String] = []
    func intern(_ line: String) -> Int {
        if let existing = ids[line] { return existing }
        let id = lines.count
        ids[line] = id
        lines.append(line)
        return id
    }
    let before = oldLines.map(intern)
    let after = newLines.map(intern)
    let indentLevels = lines.map(imaraIndentOfLine)

    var removed = [Bool](repeating: false, count: before.count)
    var added = [Bool](repeating: false, count: after.count)

    // strip common prefix/postfix
    var prefix = 0
    while prefix < before.count && prefix < after.count && before[prefix] == after[prefix] {
        prefix += 1
    }
    var suffix = 0
    let maxSuffix = min(before.count - prefix, after.count - prefix)
    while suffix < maxSuffix
        && before[before.count - 1 - suffix] == after[after.count - 1 - suffix]
    {
        suffix += 1
    }
    let beforeMid = Array(before[prefix..<(before.count - suffix)])
    let afterMid = Array(after[prefix..<(after.count - suffix)])
    let numTokens = max(lines.count, 1)
    if !beforeMid.isEmpty || !afterMid.isEmpty {
        let flags = imaraHistogramDiff(
            before: beforeMid, after: afterMid, numTokens: numTokens)
        for index in 0..<flags.removed.count {
            removed[prefix + index] = flags.removed[index]
        }
        for index in 0..<flags.added.count {
            added[prefix + index] = flags.added[index]
        }
    }

    // postprocess_lines: first added removals against `after`, then added
    // against updated `removed` reading the tokens of `before`.
    var first = ImaraPostprocessor(
        added: added, removed: removed, tokens: after, indentLevels: indentLevels)
    first.run()
    added = first.added
    var second = ImaraPostprocessor(
        added: removed, removed: added, tokens: before, indentLevels: indentLevels)
    second.run()
    removed = second.added
    return (removed, added)
}

private func imaraHistogramDiff(
    before: [Int],
    after: [Int],
    numTokens: Int
) -> (removed: [Bool], added: [Bool]) {
    var removed = [Bool](repeating: false, count: before.count)
    var added = [Bool](repeating: false, count: after.count)

    func populate(_ slice: ArraySlice<Int>) -> [[Int]] {
        var occurrences = [[Int]](repeating: [], count: numTokens)
        var local = 0
        for token in slice {
            if occurrences[token].count < imaraMaxChainLen + 1 {
                occurrences[token].append(local)
            }
            local += 1
        }
        return occurrences
    }

    func run(bs initialBs: Int, be initialBe: Int, as initialAs: Int, ae initialAe: Int) {
        var bs = initialBs
        let be = initialBe
        var asPos = initialAs
        let ae = initialAe
        while true {
            if bs == be {
                if asPos < ae {
                    for index in asPos..<ae { added[index] = true }
                }
                return
            }
            if asPos == ae {
                if bs < be {
                    for index in bs..<be { removed[index] = true }
                }
                return
            }
            let beforeSlice = before[bs..<be]
            let afterSlice = after[asPos..<ae]
            let occurrences = populate(beforeSlice)
            var search = ImaraLcsSearch()
            search.run(
                before: Array(beforeSlice),
                after: Array(afterSlice),
                occurrences: occurrences)
            guard search.success() else {
                let result = imaraMyersDiff(
                    before: Array(beforeSlice), after: Array(afterSlice))
                for index in 0..<result.removed.count where result.removed[index] {
                    removed[bs + index] = true
                }
                for index in 0..<result.added.count where result.added[index] {
                    added[asPos + index] = true
                }
                return
            }
            let lcs = search.lcs
            if lcs.len == 0 {
                if bs < be {
                    for index in bs..<be { removed[index] = true }
                }
                if asPos < ae {
                    for index in asPos..<ae { added[index] = true }
                }
                return
            }
            // Recursively process the region before the LCS.
            run(
                bs: bs, be: bs + lcs.beforeStart,
                as: asPos, ae: asPos + lcs.afterStart)
            bs = bs + lcs.beforeStart + lcs.len
            asPos = asPos + lcs.afterStart + lcs.len
        }
    }

    run(bs: 0, be: before.count, as: 0, ae: after.count)
    return (removed, added)
}
