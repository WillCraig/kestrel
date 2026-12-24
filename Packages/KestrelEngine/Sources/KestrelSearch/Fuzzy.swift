// Ported from core/crates/search/src/fuzzy.rs
import Foundation

private let MIN_PARALLEL_CANDIDATES = 8192
private let MIN_CANDIDATES_PER_WORKER = 4096
private let NEG_INF: Int32 = Int32.min / 4

let SCORE_MATCH: Int32 = 16
let BONUS_EXACT_CASE: Int32 = 1
let BONUS_CONSECUTIVE: Int32 = 5
let BONUS_BOUNDARY_START: Int32 = 8
let BONUS_PATH_SEPARATOR: Int32 = 8
let BONUS_WORD_BOUNDARY: Int32 = 7
let BONUS_CAMEL_CASE: Int32 = 7
let BONUS_NUMBER_TRANSITION: Int32 = 6
let BONUS_FILENAME_START: Int32 = 4
let BONUS_IN_FILENAME: Int32 = 2
let PENALTY_LEADING_PER_CHAR: Int32 = -1
let PENALTY_GAP_START: Int32 = -3
let PENALTY_GAP_EXTENSION: Int32 = -1
let PENALTY_TRAILING_PER_CHAR: Int32 = -1

public struct FuzzyMatch: Equatable {
    public var score: Int32
    public var indices: [UInt32]
    public init(score: Int32, indices: [UInt32]) {
        self.score = score
        self.indices = indices
    }
}

public struct ScoredCandidate: Equatable {
    public var candidate: String
    public var index: Int
    public var score: Int32
    public var indices: [UInt32]
}

protocol FuzzyUnit: Equatable {
    static func fuzzyEq(_ a: Self, _ b: Self, _ caseSensitive: Bool) -> Bool
    var isPathSeparator: Bool { get }
    var isAlphanumeric: Bool { get }
    var isLowercase: Bool { get }
    var isUppercase: Bool { get }
    var isDigit: Bool { get }
    var isAlphabetic: Bool { get }
}

extension UInt8: FuzzyUnit {
    static func fuzzyEq(_ a: UInt8, _ b: UInt8, _ cs: Bool) -> Bool {
        if cs { return a == b }
        if a == b { return true }
        let la = a >= 65 && a <= 90 ? a + 32 : a
        let lb = b >= 65 && b <= 90 ? b + 32 : b
        return la == lb
    }
    var isPathSeparator: Bool { self == 47 || self == 92 }
    var isAlphanumeric: Bool {
        (self >= 48 && self <= 57) || (self >= 65 && self <= 90) || (self >= 97 && self <= 122)
    }
    var isLowercase: Bool { self >= 97 && self <= 122 }
    var isUppercase: Bool { self >= 65 && self <= 90 }
    var isDigit: Bool { self >= 48 && self <= 57 }
    var isAlphabetic: Bool { (self >= 65 && self <= 90) || (self >= 97 && self <= 122) }
}

extension Unicode.Scalar: FuzzyUnit {
    static func fuzzyEq(_ a: Unicode.Scalar, _ b: Unicode.Scalar, _ cs: Bool) -> Bool {
        if cs { return a == b }
        if a == b { return true }
        return String(a).lowercased() == String(b).lowercased()
    }
    var isPathSeparator: Bool { self == "/" || self == "\\" }
    var isAlphanumeric: Bool {
        properties.isAlphabetic || properties.numericType != nil
            || properties.generalCategory == .decimalNumber
    }
    var isLowercase: Bool { properties.isLowercase }
    var isUppercase: Bool { properties.isUppercase }
    var isDigit: Bool {
        let t = properties.numericType
        return t == .decimal || t == .digit
    }
    var isAlphabetic: Bool { properties.isAlphabetic }
}

func isCaseSensitive(_ query: String) -> Bool {
    for sc in query.unicodeScalars where sc.properties.isUppercase { return true }
    return false
}

private func filenameStart<U: FuzzyUnit>(_ candidate: [U]) -> Int {
    var i = candidate.count - 1
    while i >= 0 {
        if candidate[i].isPathSeparator { return i + 1 }
        i -= 1
    }
    return 0
}

private func isSubsequence<U: FuzzyUnit>(_ query: [U], _ candidate: [U], _ cs: Bool) -> Bool {
    var ci = 0
    var qi = 0
    while qi < query.count {
        while ci < candidate.count && !U.fuzzyEq(candidate[ci], query[qi], cs) { ci += 1 }
        if ci >= candidate.count { return false }
        ci += 1
        qi += 1
    }
    return true
}

func bonusFor<U: FuzzyUnit>(
    _ prev: U?, _ curr: U, _ next: U?, inFilename: Bool, isFilenameStart: Bool
) -> Int32 {
    var bonus: Int32 = 0
    if inFilename { bonus += BONUS_IN_FILENAME }
    if isFilenameStart { bonus += BONUS_FILENAME_START }
    if let p = prev {
        if p.isPathSeparator {
            bonus += BONUS_PATH_SEPARATOR
        } else if !p.isAlphanumeric {
            bonus += BONUS_WORD_BOUNDARY
        } else {
            let camel =
                (p.isLowercase && curr.isUppercase)
                || (p.isUppercase && curr.isUppercase && next.map { $0.isLowercase } == true)
            if camel {
                bonus += BONUS_CAMEL_CASE
            } else if (p.isAlphabetic && curr.isDigit) || (p.isDigit && curr.isAlphabetic) {
                bonus += BONUS_NUMBER_TRANSITION
            }
        }
    } else {
        bonus += BONUS_BOUNDARY_START
    }
    return bonus
}

func positionBonus<U: FuzzyUnit>(_ candidate: [U], _ pos: Int, _ start: Int) -> Int32 {
    let prev: U? = pos == 0 ? nil : candidate[pos - 1]
    let next: U? = pos + 1 < candidate.count ? candidate[pos + 1] : nil
    return bonusFor(
        prev, candidate[pos], next, inFilename: pos >= start, isFilenameStart: pos == start)
}

func gapPenalty(_ gapLen: Int) -> Int32 {
    PENALTY_GAP_START + PENALTY_GAP_EXTENSION * Int32(gapLen - 1)
}

func exactBonus<U: FuzzyUnit>(_ candidate: U, _ query: U) -> Int32 {
    candidate == query ? BONUS_EXACT_CASE : 0
}

private struct Scratch {
    var prevPos: [Int] = []
    var curPos: [Int] = []
    var prevScores: [Int32] = []
    var curScores: [Int32] = []
}

private func dpScore<U: FuzzyUnit>(
    _ query: [U], _ candidate: [U], _ cs: Bool, _ scratch: inout Scratch
) -> Int32? {
    if query.isEmpty { return 0 }
    if query.count > candidate.count { return nil }
    if !isSubsequence(query, candidate, cs) { return nil }
    let start = filenameStart(candidate)
    scratch.prevPos.removeAll(keepingCapacity: true)
    scratch.prevScores.removeAll(keepingCapacity: true)
    for (i, q) in query.enumerated() {
        scratch.curPos.removeAll(keepingCapacity: true)
        scratch.curScores.removeAll(keepingCapacity: true)
        for (j, c) in candidate.enumerated() {
            if U.fuzzyEq(c, q, cs) { scratch.curPos.append(j) }
        }
        if scratch.curPos.isEmpty { return nil }
        scratch.curScores = Array(repeating: NEG_INF, count: scratch.curPos.count)
        var anyValid = false
        if i == 0 {
            for (idx, pos) in scratch.curPos.enumerated() {
                let matched = SCORE_MATCH + exactBonus(candidate[pos], q)
                let bonus = positionBonus(candidate, pos, start)
                scratch.curScores[idx] = matched + bonus + PENALTY_LEADING_PER_CHAR * Int32(pos)
                anyValid = true
            }
        } else {
            var gapPtr = 0
            var gapBestKey: Int32?
            for (idx, pos) in scratch.curPos.enumerated() {
                while gapPtr < scratch.prevPos.count && scratch.prevPos[gapPtr] + 1 < pos {
                    let prevScore = scratch.prevScores[gapPtr]
                    if prevScore != NEG_INF {
                        let key = prevScore + Int32(scratch.prevPos[gapPtr])
                        gapBestKey = gapBestKey.map { max($0, key) } ?? key
                    }
                    gapPtr += 1
                }
                let bonus = positionBonus(candidate, pos, start)
                let matched = SCORE_MATCH + exactBonus(candidate[pos], q)
                var best: Int32?
                if gapPtr < scratch.prevPos.count && scratch.prevPos[gapPtr] + 1 == pos {
                    let prevScore = scratch.prevScores[gapPtr]
                    if prevScore != NEG_INF { best = prevScore + max(bonus, BONUS_CONSECUTIVE) }
                }
                if let key = gapBestKey {
                    let viaGap = key - Int32(pos) - 1 + bonus
                    best = best.map { max($0, viaGap) } ?? viaGap
                }
                if let b = best {
                    scratch.curScores[idx] = matched + b
                    anyValid = true
                }
            }
        }
        if !anyValid { return nil }
        swap(&scratch.prevPos, &scratch.curPos)
        swap(&scratch.prevScores, &scratch.curScores)
    }
    var best: Int32?
    for (idx, pos) in scratch.prevPos.enumerated() {
        let score = scratch.prevScores[idx]
        if score == NEG_INF { continue }
        let total = score + PENALTY_TRAILING_PER_CHAR * Int32(candidate.count - 1 - pos)
        best = best.map { max($0, total) } ?? total
    }
    return best
}

private func computeRow<U: FuzzyUnit>(
    _ q: U, _ candidate: [U], _ cs: Bool, _ start: Int,
    _ prevRow: [Int32]?, _ curRow: inout [Int32]
) {
    var gapBest = NEG_INF
    for (j, c) in candidate.enumerated() {
        if let prev = prevRow, j >= 2 {
            let fromNew = prev[j - 2]
            let newGap = fromNew == NEG_INF ? NEG_INF : fromNew + PENALTY_GAP_START
            let extended = gapBest == NEG_INF ? NEG_INF : gapBest + PENALTY_GAP_EXTENSION
            gapBest = max(newGap, extended)
        }
        curRow[j] = NEG_INF
        if !U.fuzzyEq(c, q, cs) { continue }
        let matched = SCORE_MATCH + exactBonus(c, q)
        let bonus = positionBonus(candidate, j, start)
        if let prev = prevRow {
            var best: Int32?
            if j > 0 && prev[j - 1] != NEG_INF {
                best = prev[j - 1] + max(bonus, BONUS_CONSECUTIVE)
            }
            if gapBest != NEG_INF {
                let viaGap = gapBest + bonus
                best = best.map { max($0, viaGap) } ?? viaGap
            }
            if let b = best { curRow[j] = matched + b }
        } else {
            curRow[j] = matched + bonus + PENALTY_LEADING_PER_CHAR * Int32(j)
        }
    }
}

private func bestFinalScore(_ lastRow: [Int32]) -> (Int32, Int)? {
    let n = lastRow.count
    var best: (Int32, Int)?
    for (j, value) in lastRow.enumerated() {
        if value == NEG_INF { continue }
        let total = value + PENALTY_TRAILING_PER_CHAR * Int32(n - 1 - j)
        if let b = best, total <= b.0 { continue }
        best = (total, j)
    }
    return best
}

private func dpMatch<U: FuzzyUnit>(_ query: [U], _ candidate: [U], _ cs: Bool) -> (Int32, [UInt32])?
{
    if query.isEmpty { return (0, []) }
    if query.count > candidate.count || !isSubsequence(query, candidate, cs) { return nil }
    let start = filenameStart(candidate)
    let n = candidate.count
    var rows: [[Int32]] = []
    rows.reserveCapacity(query.count)
    for q in query {
        var cur = Array(repeating: NEG_INF, count: n)
        computeRow(q, candidate, cs, start, rows.last, &cur)
        rows.append(cur)
    }
    guard let (bestScore, bestEnd) = bestFinalScore(rows[rows.count - 1]) else { return nil }
    var positions = Array(repeating: UInt32(0), count: query.count)
    var pos = bestEnd
    var i = query.count - 1
    while i >= 0 {
        positions[i] = UInt32(min(pos, Int(UInt32.max)))
        if i == 0 { break }
        let bonus = positionBonus(candidate, pos, start)
        let matched = SCORE_MATCH + exactBonus(candidate[pos], query[i])
        let target = rows[i][pos]
        var found: Int?
        var k = pos - 1
        while k >= 0 {
            let prevValue = rows[i - 1][k]
            if prevValue != NEG_INF {
                let transition: Int32
                if k + 1 == pos {
                    transition = prevValue + matched + max(bonus, BONUS_CONSECUTIVE)
                } else {
                    transition = prevValue + matched + bonus + gapPenalty(pos - k - 1)
                }
                if transition == target {
                    found = k
                    break
                }
            }
            k -= 1
        }
        guard let f = found else { return nil }
        pos = f
        i -= 1
    }
    return (bestScore, positions)
}

private func scoreOnly(_ query: String, _ candidate: String, _ cs: Bool, _ scratch: inout Scratch)
    -> Int32?
{
    if query.isEmpty { return 0 }
    if query.utf8.allSatisfy({ $0 < 128 }) && candidate.utf8.allSatisfy({ $0 < 128 }) {
        return dpScore(Array(query.utf8), Array(candidate.utf8), cs, &scratch)
    }
    return dpScore(Array(query.unicodeScalars), Array(candidate.unicodeScalars), cs, &scratch)
}

public func fuzzyMatch(_ query: String, _ candidate: String) -> FuzzyMatch? {
    if query.isEmpty { return FuzzyMatch(score: 0, indices: []) }
    let cs = isCaseSensitive(query)
    if query.utf8.allSatisfy({ $0 < 128 }) && candidate.utf8.allSatisfy({ $0 < 128 }) {
        guard let (score, indices) = dpMatch(Array(query.utf8), Array(candidate.utf8), cs) else {
            return nil
        }
        return FuzzyMatch(score: score, indices: indices)
    }
    guard
        let (score, indices) = dpMatch(
            Array(query.unicodeScalars), Array(candidate.unicodeScalars), cs)
    else { return nil }
    return FuzzyMatch(score: score, indices: indices)
}

public func fuzzyScore(_ query: String, _ candidate: String) -> UInt32? {
    var scratch = Scratch()
    guard let s = scoreOnly(query, candidate, isCaseSensitive(query), &scratch) else { return nil }
    return UInt32(max(0, s))
}

public func fuzzyBatchScores(_ query: String, _ candidates: [String]) -> [Int32?] {
    var scores = [Int32?](repeating: nil, count: candidates.count)
    if candidates.isEmpty { return scores }
    let cs = isCaseSensitive(query)
    var scratch = Scratch()
    for (i, c) in candidates.enumerated() {
        scores[i] = scoreOnly(query, c, cs, &scratch)
    }
    return scores
}

public func fuzzyTopK(_ query: String, _ candidates: [String], _ k: Int) -> [ScoredCandidate] {
    if k == 0 || candidates.isEmpty { return [] }
    let cs = isCaseSensitive(query)
    var scratch = Scratch()
    struct Entry {
        var score: Int32
        var index: Int
    }
    var entries: [Entry] = []
    entries.reserveCapacity(min(k, candidates.count))
    for (idx, c) in candidates.enumerated() {
        guard let score = scoreOnly(query, c, cs, &scratch) else { continue }
        if entries.count < k {
            entries.append(Entry(score: score, index: idx))
        } else if let worstIdx = entries.indices.min(by: { a, b in
            let ea = entries[a]
            let eb = entries[b]
            return ea.score != eb.score ? ea.score < eb.score : ea.index > eb.index
        }) {
            let worst = entries[worstIdx]
            if score > worst.score || (score == worst.score && idx < worst.index) {
                entries[worstIdx] = Entry(score: score, index: idx)
            }
        }
    }
    entries.sort { a, b in a.score != b.score ? a.score > b.score : a.index < b.index }
    return entries.prefix(k).map { e in
        let matched = fuzzyMatch(query, candidates[e.index])
        return ScoredCandidate(
            candidate: candidates[e.index], index: e.index, score: e.score,
            indices: matched?.indices ?? [])
    }
}
