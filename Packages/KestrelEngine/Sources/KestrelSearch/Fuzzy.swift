// Ported from core/crates/search/src/fuzzy.rs
import Foundation
import KestrelFuzzyBlood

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

@inline(__always)
private func withUTF8<R>(_ s: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
    if let result = s.utf8.withContiguousStorageIfAvailable({ body($0) }) {
        return result
    }
    return Array(s.utf8).withUnsafeBufferPointer(body)
}

public func fuzzyMatch(_ query: String, _ candidate: String) -> FuzzyMatch? {
    let capacity = max(1, query.utf8.count)
    var indices = [UInt32](repeating: 0, count: capacity)
    var count: UInt32 = 0
    let score: Int64 = withUTF8(query) { qb in
        withUTF8(candidate) { cb in
            indices.withUnsafeMutableBufferPointer { ib in
                kestrel_fuzzy_match(
                    qb.baseAddress, qb.count, cb.baseAddress, cb.count,
                    ib.baseAddress, ib.count, &count, 1)
            }
        }
    }
    if score == Int64.min { return nil }
    return FuzzyMatch(score: Int32(score), indices: Array(indices[0..<Int(count)]))
}

public func fuzzyScore(_ query: String, _ candidate: String) -> UInt32? {
    let score: Int64 = withUTF8(query) { qb in
        withUTF8(candidate) { cb in
            kestrel_fuzzy_score(qb.baseAddress, qb.count, cb.baseAddress, cb.count)
        }
    }
    if score == Int64.min { return nil }
    return UInt32(max(0, Int32(score)))
}

public func fuzzyBatchScores(_ query: String, _ candidates: [String]) -> [Int32?] {
    let n = candidates.count
    if n == 0 { return [] }
    var flat = [UInt8]()
    flat.reserveCapacity(n * 16)
    var offsets = [UInt32](repeating: 0, count: n + 1)
    for (i, candidate) in candidates.enumerated() {
        flat.append(contentsOf: candidate.utf8)
        offsets[i + 1] = UInt32(flat.count)
    }
    var scores = [Int32](repeating: 0, count: n)
    var found = [UInt8](repeating: 0, count: n)
    _ = withUTF8(query) { qb in
        flat.withUnsafeBufferPointer { fb in
            offsets.withUnsafeBufferPointer { ob in
                scores.withUnsafeMutableBufferPointer { sb in
                    found.withUnsafeMutableBufferPointer { nb in
                        kestrel_fuzzy_batch_scores(
                            qb.baseAddress, qb.count, fb.baseAddress, fb.count,
                            ob.baseAddress, ob.count, sb.baseAddress, sb.count,
                            nb.baseAddress, nb.count)
                    }
                }
            }
        }
    }
    var result = [Int32?](repeating: nil, count: n)
    for i in 0..<n where found[i] != 0 {
        result[i] = scores[i]
    }
    return result
}

public func fuzzyTopK(_ query: String, _ candidates: [String], _ k: Int) -> [ScoredCandidate] {
    if k == 0 || candidates.isEmpty { return [] }
    let scores = fuzzyBatchScores(query, candidates)
    struct Entry {
        var score: Int32
        var index: Int
    }
    var entries: [Entry] = []
    entries.reserveCapacity(min(k, candidates.count))
    for (idx, scoreOpt) in scores.enumerated() {
        guard let score = scoreOpt else { continue }
        if entries.count < k {
            entries.append(Entry(score: score, index: idx))
        } else {
            var worstIdx = 0
            var j = 1
            while j < entries.count {
                let e = entries[j]
                let w = entries[worstIdx]
                if e.score < w.score || (e.score == w.score && e.index > w.index) {
                    worstIdx = j
                }
                j += 1
            }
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
