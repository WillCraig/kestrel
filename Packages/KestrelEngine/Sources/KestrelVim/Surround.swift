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

public func surroundPair(_ chars: VChars, _ cursorIn: Int, _ target: Unicode.Scalar)
    -> SurroundPair?
{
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
    let chosen =
        containing
        ?? pairs.filter { $0.0 >= cursor }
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

public func addSurround(
    _ text: String, _ rangeStart: Int, _ rangeEnd: Int,
    _ target: Unicode.Scalar
) -> (String, Int) {
    let chars = toChars(text)
    let start = min(rangeStart, chars.count)
    let end = min(max(start, rangeEnd), chars.count)
    let (openText, closeText) = surroundDelimiters(target)
    let openLen = openText.unicodeScalars.count
    let newChars = applySurroundEdits(chars, [(end, 0, closeText), (start, 0, openText)])
    let cursor = clampNormalCursor(newChars, start + openLen)
    return (charsToString(newChars), cursor)
}

public func surroundLines(
    _ text: String, _ firstLine: Int, _ lastLine: Int,
    _ target: Unicode.Scalar
) -> (String, Int) {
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

public func deleteSurround(_ text: String, _ cursorIn: Int, _ pairIn: SurroundPair) -> (String, Int)
{
    let chars = toChars(text)
    let cursor = clampNormalCursor(chars, cursorIn)
    guard let pair = sanitizePair(chars.count, pairIn) else { return (text, cursor) }
    let newChars = applySurroundEdits(chars, [(pair.close, 1, ""), (pair.open, 1, "")])
    let shift = (cursor > pair.open ? 1 : 0) + (cursor > pair.close ? 1 : 0)
    return (charsToString(newChars), clampNormalCursor(newChars, cursor - shift))
}

public func changeSurround(
    _ text: String, _ cursorIn: Int, _ pairIn: SurroundPair,
    _ newTarget: Unicode.Scalar
) -> (String, Int) {
    let chars = toChars(text)
    let cursor = clampNormalCursor(chars, cursorIn)
    guard let pair = sanitizePair(chars.count, pairIn) else { return (text, cursor) }
    let (openText, closeText) = surroundDelimiters(newTarget)
    let openDelta = openText.unicodeScalars.count - 1
    let closeDelta = closeText.unicodeScalars.count - 1
    let newChars = applySurroundEdits(
        chars, [(pair.close, 1, closeText), (pair.open, 1, openText)])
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

// MARK: - <Plug> surround path (core/crates/vim/src/plugins.rs)

public enum SurroundTarget: Equatable, Sendable {
    case single(Unicode.Scalar)
    case tag(String)
}

func surroundPairForChar(_ c: Unicode.Scalar) -> (String, String, Bool)? {
    switch c {
    case "\"": return ("\"", "\"", false)
    case "'": return ("'", "'", false)
    case "`": return ("`", "`", false)
    case "(": return ("(", ")", true)
    case ")": return ("(", ")", false)
    case "[": return ("[", "]", true)
    case "]": return ("[", "]", false)
    case "{": return ("{", "}", true)
    case "}": return ("{", "}", false)
    case "<": return ("<", ">", true)
    case ">": return ("<", ">", false)
    case "b": return ("(", ")", false)
    case "B": return ("{", "}", false)
    case "r": return ("[", "]", false)
    case "a": return ("<", ">", false)
    default: return nil
    }
}

public func surroundTargetDelimiters(_ target: SurroundTarget) -> (String, String, Bool)? {
    switch target {
    case .single(let c): return surroundPairForChar(c)
    case .tag(let input):
        guard let parts = tagInputParts(input) else { return nil }
        return ("<\(parts.full)>", "</\(parts.name)>", false)
    }
}

public func tagInputParts(_ input: String) -> (name: String, full: String)? {
    let full = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if full.isEmpty || full.contains("<") || full.contains(">")
        || full.contains("\n") || full.contains("\r")
    {
        return nil
    }
    let name = full.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
    if !validTagName(name) { return nil }
    return (name, full)
}

public func validTagInput(_ input: String) -> Bool {
    tagInputParts(input) != nil
}

public func validTagName(_ name: String) -> Bool {
    let scalars = Array(name.unicodeScalars)
    if scalars.isEmpty || scalars.count > 64 { return false }
    for sc in scalars {
        let v = sc.value
        let asciiAlpha = (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
        let asciiDigit = v >= 48 && v <= 57
        let allowed = asciiAlpha || asciiDigit || sc == "-" || sc == "_" || sc == ":" || sc == "."
        if !allowed { return false }
    }
    let first = scalars[0].value
    return (first >= 65 && first <= 90) || (first >= 97 && first <= 122)
}

public func wrapRange(
    _ text: String, _ startIn: Int, _ endIn: Int,
    _ target: SurroundTarget
) -> String? {
    guard let (open, close, pad) = surroundTargetDelimiters(target) else { return nil }
    let chars = toChars(text)
    let start = min(startIn, chars.count)
    let end = max(start, min(endIn, chars.count))
    var out = Array(chars[..<start])
    out.append(contentsOf: toChars(open).map { $0 })
    if pad && end > start { out.append(" ") }
    out.append(contentsOf: chars[start..<end])
    if pad && end > start { out.append(" ") }
    out.append(contentsOf: toChars(close))
    out.append(contentsOf: chars[end...])
    return charsToString(out)
}

public struct Surrounding: Equatable, Sendable {
    public var openStart: Int
    public var innerStart: Int
    public var innerEnd: Int
    public var closeEnd: Int
    public var pad: Bool
}

private func canonicalBracket(_ open: Unicode.Scalar) -> (Unicode.Scalar, Unicode.Scalar) {
    switch open {
    case "(", ")", "b": return ("(", ")")
    case "[", "]", "r": return ("[", "]")
    case "{", "}", "B": return ("{", "}")
    case "<", ">", "a": return ("<", ">")
    default: return ("(", ")")
    }
}

private func findBracketPair(_ chars: VChars, _ cursor: Int, _ openIn: Unicode.Scalar) -> (
    Int, Int
)? {
    let (open, close) = canonicalBracket(openIn)
    var depth = 0
    var i = min(cursor, max(0, chars.count - 1))
    while true {
        let c = chars[i]
        if c == close {
            depth += 1
        } else if c == open {
            if depth == 0 {
                var d = 0
                var pos = i
                while pos < chars.count {
                    let ch = chars[pos]
                    if ch == open {
                        d += 1
                    } else if ch == close {
                        d -= 1
                        if d == 0 { return (i, pos) }
                    }
                    pos += 1
                }
                return nil
            }
            depth -= 1
        }
        if i == 0 { break }
        i -= 1
    }
    return nil
}

private func findQuotePair(_ chars: VChars, _ cursorIn: Int, _ quote: Unicode.Scalar) -> (Int, Int)?
{
    let cursor = min(cursorIn, max(0, chars.count - 1))
    let ls = lineStart(chars, cursor)
    let le = lineEnd(chars, ls)
    let positions = unescapedQuotePositions(chars, ls, le, quote)
    var pairs: [(Int, Int)] = []
    var i = 0
    while i + 1 < positions.count {
        pairs.append((positions[i], positions[i + 1]))
        i += 2
    }
    if let inside = pairs.first(where: { cursor >= $0.0 && cursor <= $0.1 }) { return inside }
    return pairs.first(where: { $0.0 > cursor })
}

private struct TagPair {
    var name: String
    var openStart: Int
    var innerStart: Int
    var innerEnd: Int
    var closeEnd: Int
}

private func findTagPairs(_ chars: VChars) -> [TagPair] {
    var stack: [TagPair] = []
    var done: [TagPair] = []
    var i = 0
    while i < chars.count {
        if chars[i] != "<" {
            i += 1
            continue
        }
        var j = i + 1
        let closing = j < chars.count && chars[j] == "/"
        if closing { j += 1 }
        let nameStart = j
        while j < chars.count {
            let c = chars[j]
            let v = c.value
            let ok =
                (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                || c == "-" || c == "_" || c == ":" || c == "."
            if !ok { break }
            j += 1
        }
        if j == nameStart {
            i += 1
            continue
        }
        let name = sliceToString(chars, nameStart..<j)
        var k = j
        while k < chars.count && chars[k] != ">" { k += 1 }
        if k >= chars.count { break }
        let selfClosing = k > j && chars[k - 1] == "/"
        if closing {
            if let pos = stack.lastIndex(where: { $0.name == name && $0.innerEnd == Int.max }) {
                var pair = stack.remove(at: pos)
                pair.innerEnd = i
                pair.closeEnd = k + 1
                done.append(pair)
            }
        } else if !selfClosing {
            stack.append(
                TagPair(
                    name: name, openStart: i, innerStart: k + 1,
                    innerEnd: Int.max, closeEnd: Int.max))
        }
        i = k + 1
    }
    return done
}

private func findTagSurrounding(_ chars: VChars, _ cursor: Int) -> TagPair? {
    let pairs = findTagPairs(chars)
    return
        pairs
        .filter { cursor >= $0.openStart && cursor < $0.closeEnd }
        .min { ($0.closeEnd - $0.openStart) < ($1.closeEnd - $1.openStart) }
}

public func findSurrounding(_ text: String, _ cursorIn: Int, _ target: SurroundTarget)
    -> Surrounding?
{
    let chars = toChars(text)
    if chars.isEmpty { return nil }
    let cursor = min(max(0, cursorIn), chars.count - 1)
    switch target {
    case .tag:
        guard let pair = findTagSurrounding(chars, cursor) else { return nil }
        return Surrounding(
            openStart: pair.openStart, innerStart: pair.innerStart,
            innerEnd: pair.innerEnd, closeEnd: pair.closeEnd, pad: false)
    case .single(let c):
        guard let (_, _, pad) = surroundPairForChar(c) else { return nil }
        let pair: (Int, Int)?
        if c == "\"" || c == "'" || c == "`" {
            pair = findQuotePair(chars, cursor, c)
        } else {
            pair = findBracketPair(chars, cursor, c)
        }
        guard let (openPos, closePos) = pair else { return nil }
        return Surrounding(
            openStart: openPos, innerStart: openPos + 1,
            innerEnd: closePos, closeEnd: closePos + 1, pad: pad)
    }
}

private func strippedInner(_ chars: VChars, _ pair: Surrounding) -> VChars {
    var inner = Array(chars[pair.innerStart..<pair.innerEnd])
    if pair.pad {
        if inner.first == " " { inner.removeFirst() }
        if inner.last == " " { inner.removeLast() }
    }
    return inner
}

public func deleteSurrounding(_ text: String, _ cursor: Int, _ target: SurroundTarget) -> String? {
    guard let pair = findSurrounding(text, cursor, target) else { return nil }
    let chars = toChars(text)
    let inner = strippedInner(chars, pair)
    var out = Array(chars[..<pair.openStart])
    out.append(contentsOf: inner)
    out.append(contentsOf: chars[pair.closeEnd...])
    return charsToString(out)
}

public func changeSurrounding(
    _ text: String, _ cursor: Int,
    _ oldTarget: SurroundTarget,
    _ newTarget: SurroundTarget
) -> String? {
    guard let pair = findSurrounding(text, cursor, oldTarget) else { return nil }
    guard let (newOpen, newClose, newPad) = surroundTargetDelimiters(newTarget) else { return nil }
    let chars = toChars(text)
    let inner = strippedInner(chars, pair)
    var out = Array(chars[..<pair.openStart])
    out.append(contentsOf: toChars(newOpen))
    if newPad && !inner.isEmpty { out.append(" ") }
    out.append(contentsOf: inner)
    if newPad && !inner.isEmpty { out.append(" ") }
    out.append(contentsOf: toChars(newClose))
    out.append(contentsOf: chars[pair.closeEnd...])
    return charsToString(out)
}
