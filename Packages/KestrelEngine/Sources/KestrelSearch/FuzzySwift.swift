// Original Swift fuzzy matcher kept as the legacy engine for the settings
// switch. Selected at runtime through FuzzyEngineSelection.current.

private struct LegacyScratch {
    var prevPos: [Int] = []
    var curPos: [Int] = []
    var prevScores: [Int32] = []
    var curScores: [Int32] = []
}

private func dpScore<U: FuzzyUnit>(
    _ query: [U], _ candidate: [U], _ cs: Bool, _ scratch: inout LegacyScratch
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

private func scoreOnly(_ query: String, _ candidate: String, _ cs: Bool, _ scratch: inout LegacyScratch)
    -> Int32?
{
    if query.isEmpty { return 0 }
    if query.utf8.allSatisfy({ $0 < 128 }) && candidate.utf8.allSatisfy({ $0 < 128 }) {
        return dpScore(Array(query.utf8), Array(candidate.utf8), cs, &scratch)
    }
    return dpScore(Array(query.unicodeScalars), Array(candidate.unicodeScalars), cs, &scratch)
}

func legacyFuzzyMatch(_ query: String, _ candidate: String) -> FuzzyMatch? {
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

func legacyFuzzyScore(_ query: String, _ candidate: String) -> UInt32? {
    var scratch = LegacyScratch()
    guard let s = scoreOnly(query, candidate, isCaseSensitive(query), &scratch) else { return nil }
    return UInt32(max(0, s))
}

func legacyFuzzyBatchScores(_ query: String, _ candidates: [String]) -> [Int32?] {
    var scores = [Int32?](repeating: nil, count: candidates.count)
    if candidates.isEmpty { return scores }
    let cs = isCaseSensitive(query)
    var scratch = LegacyScratch()
    for (i, c) in candidates.enumerated() {
        scores[i] = scoreOnly(query, c, cs, &scratch)
    }
    return scores
}

func legacyFuzzyTopK(_ query: String, _ candidates: [String], _ k: Int) -> [ScoredCandidate] {
    if k == 0 || candidates.isEmpty { return [] }
    let cs = isCaseSensitive(query)
    var scratch = LegacyScratch()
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
        let matched = legacyFuzzyMatch(query, candidates[e.index])
        return ScoredCandidate(
            candidate: candidates[e.index], index: e.index, score: e.score,
            indices: matched?.indices ?? [])
    }
}
