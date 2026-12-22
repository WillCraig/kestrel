// Port of core/crates/vim/src/surround.rs.
import Foundation

public struct SurroundPair: Equatable, Sendable {
    public var open: Int
    public var close: Int
    public init(open: Int, close: Int) {
        self.open = open
        self.close = close
    }
}

func surroundBracketType(_ target: Unicode.Scalar) -> (Unicode.Scalar, Unicode.Scalar)? {
    switch target {
    case "(", ")", "b": return ("(", ")")
    case "[", "]", "r": return ("[", "]")
    case "{", "}", "B": return ("{", "}")
    case "<", ">", "a": return ("<", ">")
    default: return nil
    }
}

public func surroundPads(_ target: Unicode.Scalar) -> Bool {
    target == "(" || target == "[" || target == "{" || target == "<"
}

public func surroundDelimiters(_ target: Unicode.Scalar) -> (String, String) {
    if let (open, close) = surroundBracketType(target) {
        if surroundPads(target) {
            return ("\(Character(open)) ", " \(Character(close))")
        }
        return (String(Character(open)), String(Character(close)))
    }
    let s = String(Character(target))
    return (s, s)
}

public func surroundPair(_ chars: VChars, _ cursorIn: Int, _ target: Unicode.Scalar) -> SurroundPair? {
    let cursor = clampNormalCursor(chars, cursorIn)
    if let (open, close) = surroundBracketType(target) {
        let pairs = bracketPairsFor(chars, open, close)
        let containing = pairs.filter { $0.0 <= cursor && cursor <= $0.1 }
            .min { ($0.1 - $0.0, $0.0) < ($1.1 - $1.0, $1.0) }
        if let (o, c) = containing { return SurroundPair(open: o, close: c) }
        if let next = pairs.filter({ $0.0 >= cursor }).min(by: { ($0.0, $0.1) < ($1.0, $1.1) }) {
            return SurroundPair(open: next.0, close: next.1)
        }
        return nil
    }
    let ls = lineStart(chars, cursor)
    let le = lineEnd(chars, cursor)
    let positions: [Int]
    if target == "\"" || target == "'" || target == "`" {
        positions = unescapedQuotePositions(chars, ls, le, target)
    } else {
        positions = (ls..<le).filter { chars[$0] == target }
    }
    var pairs: [(Int, Int)] = []
    var i = 0
    while i + 1 < positions.count {
        pairs.append((positions[i], positions[i + 1]))
        i += 2
    }
    let containing = pairs.filter { $0.0 <= cursor && cursor <= $0.1 }
        .min { ($0.1 - $0.0, $0.0) < ($1.1 - $1.0, $1.0) }
    let chosen = containing ?? pairs.filter { $0.0 >= cursor }
        .min { ($0.0, $0.1) < ($1.0, $1.1) }
    guard let (o, c) = chosen else { return nil }
    return SurroundPair(open: o, close: c)
}

public func surroundPair(_ text: String, _ cursor: Int, _ target: Unicode.Scalar) -> SurroundPair? {
    surroundPair(toChars(text), cursor, target)
}

func applySurroundEdits(_ chars: VChars, _ edits: [(Int, Int, String)]) -> VChars {
    var out = chars
    let sorted = edits.sorted { $0.0 < $1.0 }
    for e in sorted.reversed() {
        let (start, removed, text) = e
        let s = min(start, out.count)
        let eIdx = min(s + removed, out.count)
        out.replaceSubrange(s..<eIdx, with: toChars(text))
    }
    return out
}

public func addSurround(_ text: String, _ rangeStart: Int, _ rangeEnd: Int,
                        _ target: Unicode.Scalar) -> (String, Int) {
    let chars = toChars(text)
    let start = min(rangeStart, chars.count)
    let end = min(max(start, rangeEnd), chars.count)
    let (openText, closeText) = surroundDelimiters(target)
    let openLen = openText.unicodeScalars.count
    let newChars = applySurroundEdits(chars, [(end, 0, closeText), (start, 0, openText)])
    let cursor = clampNormalCursor(newChars, start + openLen)
    return (charsToString(newChars), cursor)
}

public func surroundLines(_ text: String, _ firstLine: Int, _ lastLine: Int,
                          _ target: Unicode.Scalar) -> (String, Int) {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    if ranges.isEmpty { return (text, 0) }
    let first = min(firstLine, ranges.count - 1)
    let last = max(first, min(lastLine, ranges.count - 1))
    let (openText, closeText) = surroundDelimiters(target)
    var edits: [(Int, Int, String)] = []
    for li in first...last {
        let (ls, le) = ranges[li]
        if ls == le { continue }
        edits.append((le, 0, closeText))
        edits.append((ls, 0, openText))
    }
    let newChars = applySurroundEdits(chars, edits)
    let cursor = ranges[first].0
    return (charsToString(newChars), clampNormalCursor(newChars, cursor))
}

func sanitizePair(_ len: Int, _ pair: SurroundPair) -> SurroundPair? {
    if len < 2 || pair.open >= pair.close { return nil }
    let close = min(pair.close, len - 1)
    if pair.open >= close { return nil }
    return SurroundPair(open: pair.open, close: close)
}

public func deleteSurround(_ text: String, _ cursorIn: Int, _ pairIn: SurroundPair) -> (String, Int) {
    let chars = toChars(text)
    let cursor = clampNormalCursor(chars, cursorIn)
    guard let pair = sanitizePair(chars.count, pairIn) else { return (text, cursor) }
    let newChars = applySurroundEdits(chars, [(pair.close, 1, ""), (pair.open, 1, "")])
    let shift = (cursor > pair.open ? 1 : 0) + (cursor > pair.close ? 1 : 0)
    return (charsToString(newChars), clampNormalCursor(newChars, cursor - shift))
}

public func changeSurround(_ text: String, _ cursorIn: Int, _ pairIn: SurroundPair,
                           _ newTarget: Unicode.Scalar) -> (String, Int) {
    let chars = toChars(text)
    let cursor = clampNormalCursor(chars, cursorIn)
    guard let pair = sanitizePair(chars.count, pairIn) else { return (text, cursor) }
    let (openText, closeText) = surroundDelimiters(newTarget)
    let openDelta = openText.unicodeScalars.count - 1
    let closeDelta = closeText.unicodeScalars.count - 1
    let newChars = applySurroundEdits(chars, [(pair.close, 1, closeText), (pair.open, 1, openText)])
    let shifted: Int
    if cursor <= pair.open {
        shifted = cursor
    } else if cursor <= pair.close {
        shifted = cursor + openDelta
    } else {
        shifted = cursor + openDelta + closeDelta
    }
    return (charsToString(newChars), clampNormalCursor(newChars, max(0, shifted)))
}
