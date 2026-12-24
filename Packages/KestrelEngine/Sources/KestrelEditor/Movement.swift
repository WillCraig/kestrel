// Ported from core/crates/editor/src/movement.rs
// Positions are Unicode-scalar (char) offsets; grapheme boundaries use Swift's
// extended grapheme cluster segmentation (matching UAX #29).
import Foundation

public enum WordKind: Equatable, Sendable {
    case word
    case subword
}

public enum Motion: Equatable, Sendable {
    case graphemeLeft
    case graphemeRight
    case wordForward(WordKind)
    case wordBackward(WordKind)
    case wordEnd(WordKind)
    case lineStart
    case smartLineStart
    case lineEnd
    case paragraphForward
    case paragraphBackward
    case documentStart
    case documentEnd
    case up
    case down
}

public func applyMotion(
    _ text: String, _ pos: Int, _ motion: Motion,
    goalColumn: Int? = nil
) -> (Int, Int?) {
    switch motion {
    case .graphemeLeft: return (prevGrapheme(text, pos), nil)
    case .graphemeRight: return (nextGrapheme(text, pos), nil)
    case .wordForward(let k): return (nextWordStart(text, pos, k), nil)
    case .wordBackward(let k): return (prevWordStart(text, pos, k), nil)
    case .wordEnd(let k): return (nextWordEnd(text, pos, k), nil)
    case .lineStart: return (lineStart(text, pos), nil)
    case .smartLineStart: return (smartLineStart(text, pos), nil)
    case .lineEnd: return (lineEnd(text, pos), nil)
    case .paragraphForward: return (nextParagraphStart(text, pos), nil)
    case .paragraphBackward: return (prevParagraphStart(text, pos), nil)
    case .documentStart: return (0, nil)
    case .documentEnd: return (text.unicodeScalars.count, nil)
    case .up: return moveUp(text, pos, goalColumn: goalColumn)
    case .down: return moveDown(text, pos, goalColumn: goalColumn)
    }
}

public func applyMotionFolded(
    _ text: String, _ pos: Int, _ motion: Motion,
    goalColumn: Int? = nil, hidden: [Range<Int>]
) -> (Int, Int?) {
    if hidden.isEmpty { return applyMotion(text, pos, motion, goalColumn: goalColumn) }
    let p = snapHiddenLanding(text, pos, hidden)
    switch motion {
    case .up: return moveUpFolded(text, p, goalColumn, hidden)
    case .down: return moveDownFolded(text, p, goalColumn, hidden)
    default:
        let (landed, goal) = applyMotion(text, p, motion, goalColumn: goalColumn)
        return (snapHiddenLanding(text, landed, hidden), goal)
    }
}

// MARK: - Grapheme helpers

private func scalarCount(_ s: String) -> Int { s.unicodeScalars.count }

private func charToUTF8Byte(_ scalars: [Unicode.Scalar], _ pos: Int) -> Int {
    var b = 0
    let n = max(0, min(pos, scalars.count))
    for i in 0..<n { b += scalars[i].utf8.count }
    return b
}

private func graphemeClusters(_ text: String) -> [(start: Int, end: Int, string: String)] {
    var out: [(Int, Int, String)] = []
    var offset = 0
    for ch in text {
        let s = String(ch)
        let n = s.unicodeScalars.count
        out.append((offset, offset + n, s))
        offset += n
    }
    return out
}

private func isASCII(_ s: String) -> Bool { s.utf8.allSatisfy { $0 < 128 } }

public func nextGrapheme(_ text: String, _ pos: Int) -> Int {
    if isASCII(text) {
        let n = text.utf8.count
        let p = max(0, min(pos, n))
        if p == n { return p }
        let bytes = Array(text.utf8)
        if bytes[p] == 0x0D && p + 1 < n && bytes[p + 1] == 0x0A { return p + 2 }
        return p + 1
    }
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == len { return len }
    for (_, end, _) in graphemeClusters(text) {
        if end > p { return end }
    }
    return len
}

public func prevGrapheme(_ text: String, _ pos: Int) -> Int {
    if isASCII(text) {
        let n = text.utf8.count
        let p = max(0, min(pos, n))
        if p == 0 { return 0 }
        let bytes = Array(text.utf8)
        if bytes[p - 1] == 0x0A && p >= 2 && bytes[p - 2] == 0x0D { return p - 2 }
        return p - 1
    }
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == 0 { return 0 }
    var best = 0
    for (start, end, _) in graphemeClusters(text) {
        if end >= p { return start }
        best = end
    }
    return best
}

public func isGraphemeBoundary(_ text: String, _ pos: Int) -> Bool {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == 0 || p == len { return true }
    if isASCII(text) {
        let bytes = Array(text.utf8)
        return !(p > 0 && p < bytes.count && bytes[p - 1] == 0x0D && bytes[p] == 0x0A)
    }
    return graphemeClusters(text).contains { $0.start == p || $0.end == p }
}

private func snapDownChar(_ text: String, _ pos: Int) -> Int {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == 0 || p == len { return p }
    if isASCII(text) {
        let bytes = Array(text.utf8)
        if bytes[p - 1] == 0x0D && bytes[p] == 0x0A { return p - 1 }
        return p
    }
    if isGraphemeBoundary(text, p) { return p }
    return prevGrapheme(text, p)
}

private func graphemeCount(_ s: String) -> Int {
    if isASCII(s) {
        let bytes = Array(s.utf8)
        var crlf = 0
        if bytes.count >= 2 {
            for i in 0..<(bytes.count - 1) where bytes[i] == 0x0D && bytes[i + 1] == 0x0A {
                crlf += 1
            }
        }
        return bytes.count - crlf
    }
    return s.count
}

private func graphemeAfter(_ text: String, _ start: Int) -> (Int, Int, String)? {
    let len = scalarCount(text)
    if start >= len { return nil }
    for (s, e, g) in graphemeClusters(text) where s == start {
        return (s, e, g)
    }
    return nil
}

private func graphemeBefore(_ text: String, _ end: Int) -> (Int, Int, String)? {
    if end <= 0 { return nil }
    var found: (Int, Int, String)?
    for (s, e, g) in graphemeClusters(text) where e <= end {
        found = (s, e, g)
    }
    return found
}

// MARK: - Word classes

private enum CharClass { case lineBreak, space, underscore, upper, lower, digit, punct }
private enum Group { case word, punct, separator }

private func classOf(_ grapheme: String) -> CharClass {
    guard let c = grapheme.unicodeScalars.first else { return .punct }
    if c == "\r" || c == "\n" { return .lineBreak }
    if c == "_" { return .underscore }
    if c.properties.isWhitespace { return .space }
    let isAlphabetic = c.properties.isAlphabetic
    if c.properties.numericType != nil && !isAlphabetic { return .digit }
    if isAlphabetic {
        return c.properties.isUppercase ? .upper : .lower
    }
    return .punct
}

private func groupOf(_ c: CharClass, _ kind: WordKind) -> Group {
    switch c {
    case .lineBreak, .space: return .separator
    case .underscore: return kind == .word ? .word : .separator
    case .upper, .lower, .digit: return .word
    case .punct: return .punct
    }
}

private func isWordStart(
    _ prev: CharClass?, _ curr: CharClass, _ next: CharClass?, _ kind: WordKind
) -> Bool {
    if groupOf(curr, kind) == .separator { return false }
    guard let prev = prev else { return true }
    if groupOf(prev, kind) == .separator { return true }
    if groupOf(prev, kind) != groupOf(curr, kind) { return true }
    if kind == .subword {
        func letterOrDigit(_ c: CharClass) -> Bool { c == .upper || c == .lower || c == .digit }
        if letterOrDigit(prev) && letterOrDigit(curr) {
            if (prev == .digit) != (curr == .digit) { return true }
            if curr == .upper {
                if prev == .lower { return true }
                if prev == .upper { return next == .lower }
            }
        }
    }
    return false
}

public func nextWordStart(_ text: String, _ pos: Int, _ kind: WordKind) -> Int {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == len { return len }
    let start = snapDownChar(text, p)
    var prevClass = graphemeBefore(text, start).map { classOf($0.2) }
    var cur = start
    var first = true
    while let (gStart, gEnd, g) = graphemeAfter(text, cur) {
        let curr = classOf(g)
        if first {
            first = false
        } else {
            let nextClass = graphemeAfter(text, gEnd).map { classOf($0.2) }
            if isWordStart(prevClass, curr, nextClass, kind) { return gStart }
        }
        prevClass = curr
        cur = gEnd
    }
    return len
}

public func prevWordStart(_ text: String, _ pos: Int, _ kind: WordKind) -> Int {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == 0 { return 0 }
    guard var g = graphemeBefore(text, p) else { return 0 }
    while groupOf(classOf(g.2), kind) == .separator {
        guard let prev = graphemeBefore(text, g.0) else { return 0 }
        g = prev
    }
    var nextClass = graphemeAfter(text, g.1).map { classOf($0.2) }
    var curr = classOf(g.2)
    var start = g.0
    while true {
        guard let prev = graphemeBefore(text, start) else { return start }
        let prevClass = classOf(prev.2)
        if isWordStart(prevClass, curr, nextClass, kind) { return start }
        nextClass = curr
        curr = prevClass
        start = prev.0
    }
}

public func nextWordEnd(_ text: String, _ pos: Int, _ kind: WordKind) -> Int {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    if p == len { return len }
    let start = snapDownChar(text, p)
    var cur = start
    var first: (Int, CharClass)?
    while let (gs, ge, g) = graphemeAfter(text, cur) {
        _ = gs
        let cls = classOf(g)
        if groupOf(cls, kind) == .separator {
            cur = ge
        } else {
            first = (ge, cls)
            break
        }
    }
    guard let (firstEnd, firstClass) = first else { return len }
    var prevClass = firstClass
    var prevEnd = firstEnd
    cur = firstEnd
    while let (gs, ge, g) = graphemeAfter(text, cur) {
        let curr = classOf(g)
        if groupOf(curr, kind) == .separator { return prevEnd }
        let nextClass = graphemeAfter(text, ge).map { classOf($0.2) }
        if isWordStart(prevClass, curr, nextClass, kind) { return gs }
        prevClass = curr
        prevEnd = ge
        cur = ge
    }
    return len
}

// MARK: - Lines

private func lineStartScalar(_ text: String, _ pos: Int) -> Int {
    let scalars = Array(text.unicodeScalars)
    let p = max(0, min(pos, scalars.count))
    var i = p
    while i > 0 {
        i -= 1
        if scalars[i] == "\n" { return i + 1 }
        if scalars[i] == "\r" {
            if i + 1 == p && p < scalars.count && scalars[p] == "\n" { continue }
            return i + 1
        }
    }
    return 0
}

private func lineEndScalar(_ text: String, _ pos: Int) -> Int {
    let scalars = Array(text.unicodeScalars)
    var i = max(0, min(pos, scalars.count))
    while i < scalars.count {
        if scalars[i] == "\r" || scalars[i] == "\n" { return i }
        i += 1
    }
    return scalars.count
}

private func nextLineStartScalar(_ text: String, _ ls: Int) -> Int? {
    let scalars = Array(text.unicodeScalars)
    let end = lineEndScalar(text, ls)
    if end >= scalars.count { return nil }
    if scalars[end] == "\r" && end + 1 < scalars.count && scalars[end + 1] == "\n" {
        return end + 2
    }
    return end + 1
}

private func prevLineStartScalar(_ text: String, _ ls: Int) -> Int {
    if ls == 0 { return 0 }
    return lineStartScalar(text, ls - 1)
}

private func isBlankLine(_ text: String, _ ls: Int) -> Bool {
    let scalars = Array(text.unicodeScalars)
    let end = lineEndScalar(text, ls)
    return scalars[ls..<end].allSatisfy { $0.properties.isWhitespace }
}

public func lineStart(_ text: String, _ pos: Int) -> Int {
    let p = max(0, min(pos, scalarCount(text)))
    return lineStartScalar(text, p)
}

public func lineEnd(_ text: String, _ pos: Int) -> Int {
    let p = max(0, min(pos, scalarCount(text)))
    let snapped = snapDownChar(text, p)
    return lineEndScalar(text, snapped)
}

public func smartLineStart(_ text: String, _ pos: Int) -> Int {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    let snapped = snapDownChar(text, p)
    let ls = lineStartScalar(text, snapped)
    let le = lineEndScalar(text, ls)
    let scalars = Array(text.unicodeScalars)
    var firstNonWS = le
    var i = ls
    while i < le {
        if scalars[i] != " " && scalars[i] != "\t" {
            firstNonWS = i
            break
        }
        i += 1
    }
    if snapped == ls { return firstNonWS }
    if snapped == firstNonWS { return ls }
    return firstNonWS
}

public func nextParagraphStart(_ text: String, _ pos: Int) -> Int {
    let p = max(0, min(pos, scalarCount(text)))
    let start = snapDownChar(text, p)
    var ls = lineStartScalar(text, start)
    let len = scalarCount(text)
    while ls < len && !isBlankLine(text, ls) {
        guard let next = nextLineStartScalar(text, ls) else { return len }
        ls = next
    }
    while ls < len && isBlankLine(text, ls) {
        guard let next = nextLineStartScalar(text, ls) else { return len }
        ls = next
    }
    return min(ls, len)
}

public func prevParagraphStart(_ text: String, _ pos: Int) -> Int {
    let p = max(0, min(pos, scalarCount(text)))
    let start = snapDownChar(text, p)
    let ls = lineStartScalar(text, start)
    if !isBlankLine(text, ls) {
        var block = ls
        while block > 0 {
            let prev = prevLineStartScalar(text, block)
            if isBlankLine(text, prev) { break }
            block = prev
        }
        if start > block { return block }
    }
    if ls == 0 { return 0 }
    var cur = prevLineStartScalar(text, ls)
    while true {
        if isBlankLine(text, cur) {
            if cur == 0 { return 0 }
            cur = prevLineStartScalar(text, cur)
        } else {
            var block = cur
            while block > 0 {
                let prev = prevLineStartScalar(text, block)
                if isBlankLine(text, prev) { break }
                block = prev
            }
            return block
        }
    }
}

public func documentStart(_ text: String, _ pos: Int) -> Int { 0 }
public func documentEnd(_ text: String, _ pos: Int) -> Int { scalarCount(text) }

public func graphemeColumn(_ text: String, _ pos: Int) -> Int {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    let snapped = snapDownChar(text, p)
    let ls = lineStartScalar(text, snapped)
    let scalars = Array(text.unicodeScalars)
    return graphemeCount(String(String.UnicodeScalarView(scalars[ls..<snapped])))
}

private func byteAtGraphemeColumn(_ text: String, _ ls: Int, _ end: Int, _ column: Int) -> Int {
    if column == 0 { return ls }
    let scalars = Array(text.unicodeScalars)
    let slice = String(String.UnicodeScalarView(scalars[ls..<end]))
    if isASCII(slice) { return ls + min(column, end - ls) }
    var scalarOffset = 0
    var idx = 0
    for ch in slice {
        if idx == column { return ls + scalarOffset }
        scalarOffset += String(ch).unicodeScalars.count
        idx += 1
    }
    return end
}

public func moveUp(_ text: String, _ pos: Int, goalColumn: Int?) -> (Int, Int?) {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    let snapped = snapDownChar(text, p)
    let ls = lineStartScalar(text, snapped)
    let goal = goalColumn ?? graphemeColumn(text, snapped)
    if ls == 0 { return (0, goal) }
    let pls = prevLineStartScalar(text, ls)
    let end = lineEndScalar(text, pls)
    return (byteAtGraphemeColumn(text, pls, end, goal), goal)
}

public func moveDown(_ text: String, _ pos: Int, goalColumn: Int?) -> (Int, Int?) {
    let len = scalarCount(text)
    let p = max(0, min(pos, len))
    let snapped = snapDownChar(text, p)
    let ls = lineStartScalar(text, snapped)
    let goal = goalColumn ?? graphemeColumn(text, snapped)
    if let nls = nextLineStartScalar(text, ls) {
        let end = lineEndScalar(text, nls)
        return (byteAtGraphemeColumn(text, nls, end, goal), goal)
    }
    return (lineEndScalar(text, ls), goal)
}

// MARK: - Fold-aware motions

private func hiddenRangeContaining(_ hidden: [Range<Int>], _ line: Int) -> Range<Int>? {
    for r in hidden {
        if r.lowerBound <= line && line < r.upperBound { return r }
        if r.lowerBound > line { break }
    }
    return nil
}

private func headerLineForHidden(_ hidden: [Range<Int>], _ lineIn: Int) -> Int {
    var line = lineIn
    while let r = hiddenRangeContaining(hidden, line) {
        if r.lowerBound == 0 { return 0 }
        let next = r.lowerBound - 1
        if next == line { return line }
        line = next
    }
    return line
}

private func lineIndexAt(_ text: String, _ offset: Int) -> Int {
    let scalars = Array(text.unicodeScalars)
    let end = max(0, min(offset, scalars.count))
    var lines = 0
    var i = 0
    while i < end {
        let s = scalars[i]
        if s == "\r" {
            lines += 1
            if i + 1 < end && scalars[i + 1] == "\n" { i += 2 } else { i += 1 }
        } else if s == "\n" {
            lines += 1
            i += 1
        } else {
            i += 1
        }
    }
    return lines
}

private func lineStartForHeader(_ text: String, _ ls: Int, _ line: Int, _ header: Int) -> Int {
    guard header != line else { return ls }
    var cur = ls
    var currentLine = line
    while currentLine > header && cur > 0 {
        cur = prevLineStartScalar(text, cur)
        currentLine -= 1
    }
    return cur
}

private func snapHiddenLanding(_ text: String, _ pos: Int, _ hidden: [Range<Int>]) -> Int {
    let p = max(0, min(pos, scalarCount(text)))
    let snapped = snapDownChar(text, p)
    let ls = lineStartScalar(text, snapped)
    let line = lineIndexAt(text, ls)
    guard hiddenRangeContaining(hidden, line) != nil else { return p }
    let header = headerLineForHidden(hidden, line)
    return lineStartForHeader(text, ls, line, header)
}

private func visibleStart(_ text: String, _ pos: Int, _ hidden: [Range<Int>]) -> (
    pos: Int, ls: Int, line: Int
) {
    let p = max(0, min(pos, scalarCount(text)))
    let snapped = snapDownChar(text, p)
    var ls = lineStartScalar(text, snapped)
    var line = lineIndexAt(text, ls)
    var byte = snapped
    if hiddenRangeContaining(hidden, line) != nil {
        let header = headerLineForHidden(hidden, line)
        if header != line {
            let hls = lineStartForHeader(text, ls, line, header)
            byte = hls
            ls = hls
            line = header
        }
    }
    return (byte, ls, line)
}

private func lineStartOfLine(_ text: String, _ target: Int) -> Int? {
    var ls = 0
    var line = 0
    if target == 0 { return 0 }
    while line < target {
        guard let next = nextLineStartScalar(text, ls) else { return nil }
        ls = next
        line += 1
    }
    return ls
}

private func nextVisibleLine(_ hidden: [Range<Int>], _ line: Int) -> Int {
    var next = line + 1
    while let r = hiddenRangeContaining(hidden, next), r.upperBound > next {
        next = r.upperBound
    }
    return next
}

private func moveUpFolded(_ text: String, _ pos: Int, _ goalColumn: Int?, _ hidden: [Range<Int>])
    -> (Int, Int?)
{
    let (byte, _, line) = visibleStart(text, pos, hidden)
    let goal = goalColumn ?? graphemeColumn(text, byte)
    guard line > 0 else { return (0, goal) }
    var target = line - 1
    while let r = hiddenRangeContaining(hidden, target) {
        if r.lowerBound == 0 { return (0, goal) }
        let prev = r.lowerBound - 1
        if prev >= line { return (0, goal) }
        target = prev
    }
    guard let tls = lineStartOfLine(text, target) else { return (0, goal) }
    let end = lineEndScalar(text, tls)
    return (byteAtGraphemeColumn(text, tls, end, goal), goal)
}

private func moveDownFolded(_ text: String, _ pos: Int, _ goalColumn: Int?, _ hidden: [Range<Int>])
    -> (Int, Int?)
{
    let (byte, ls, line) = visibleStart(text, pos, hidden)
    let goal = goalColumn ?? graphemeColumn(text, byte)
    let targetLine = nextVisibleLine(hidden, line)
    if targetLine > line, let tls = lineStartOfLine(text, targetLine) {
        let end = lineEndScalar(text, tls)
        return (byteAtGraphemeColumn(text, tls, end, goal), goal)
    }
    return (lineEndScalar(text, ls), goal)
}
