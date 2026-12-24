// Port of core/crates/vim/src/operator.rs.
import Foundation

public enum Operator: Equatable, Hashable, Sendable {
    case delete, change, yank
    case indentRight, indentLeft, equal
    case toggleCase, lowercase, uppercase, format

    public static func fromChar(_ c: Unicode.Scalar) -> Operator? {
        switch c {
        case "d": return .delete
        case "c": return .change
        case "y": return .yank
        case ">": return .indentRight
        case "<": return .indentLeft
        case "=": return .equal
        default: return nil
        }
    }

    public static func parse(_ keys: String) -> (Operator, Int)? {
        let chars = Array(keys.unicodeScalars)
        guard let first = chars.first else { return nil }
        if first == "g" {
            guard chars.count >= 2 else { return nil }
            switch chars[1] {
            case "~": return (.toggleCase, 2)
            case "u": return (.lowercase, 2)
            case "U": return (.uppercase, 2)
            case "q": return (.format, 2)
            default: return nil
            }
        }
        guard let op = Operator.fromChar(first) else { return nil }
        return (op, 1)
    }

    public var keys: String {
        switch self {
        case .delete: return "d"
        case .change: return "c"
        case .yank: return "y"
        case .indentRight: return ">"
        case .indentLeft: return "<"
        case .equal: return "="
        case .toggleCase: return "g~"
        case .lowercase: return "gu"
        case .uppercase: return "gU"
        case .format: return "gq"
        }
    }

    public var charKey: String {
        switch self {
        case .delete: return "d"
        case .change: return "c"
        case .yank: return "y"
        case .indentRight: return ">"
        case .indentLeft: return "<"
        case .equal: return "="
        case .toggleCase: return "~"
        case .lowercase: return "u"
        case .uppercase: return "U"
        case .format: return "q"
        }
    }

    public var modifiesText: Bool {
        switch self {
        case .yank, .format, .equal: return false
        default: return true
        }
    }

    public var entersInsert: Bool { self == .change }
}

public enum TextObjectKind: Equatable, Hashable, Sendable {
    case word, bigWord
    case quote(Unicode.Scalar)
    case bracket(Unicode.Scalar)
    case anyQuote, anyBracket, argument
    case paragraph, sentence, tag
}

public struct TextObjectSpec: Equatable, Hashable, Sendable {
    public var kind: TextObjectKind
    public var outer: Bool

    public init(kind: TextObjectKind, outer: Bool) {
        self.kind = kind
        self.outer = outer
    }

    public static func parse(_ keys: String) -> (TextObjectSpec, Int)? {
        let chars = Array(keys.unicodeScalars)
        guard chars.count >= 2 else { return nil }
        let outer: Bool
        switch chars[0] {
        case "i": outer = false
        case "a": outer = true
        default: return nil
        }
        let kind: TextObjectKind
        switch chars[1] {
        case "w": kind = .word
        case "W": kind = .bigWord
        case "p": kind = .paragraph
        case "s": kind = .sentence
        case "\"", "'", "`": kind = .quote(chars[1])
        case "(", ")": kind = .bracket("(")
        case "[", "]": kind = .bracket("[")
        case "{", "}": kind = .bracket("{")
        case "<", ">": kind = .bracket("<")
        case "b": kind = .anyBracket
        case "B": kind = .bracket("{")
        case "q": kind = .anyQuote
        case "a": kind = .argument
        case "t": kind = .tag
        default: return nil
        }
        return (TextObjectSpec(kind: kind, outer: outer), 2)
    }

    public var keys: String {
        let w = outer ? "a" : "i"
        switch kind {
        case .word: return w + "w"
        case .bigWord: return w + "W"
        case .quote(let q): return w + String(Character(q))
        case .bracket(let o): return w + String(Character(o))
        case .anyQuote: return w + "q"
        case .anyBracket: return w + "b"
        case .argument: return w + "a"
        case .paragraph: return w + "p"
        case .sentence: return w + "s"
        case .tag: return w + "t"
        }
    }
}

public enum RangeKind: Equatable, Sendable {
    case charwise, linewise
}

public struct OpRange: Equatable, Sendable {
    public var start: Int
    public var end: Int
    public var kind: RangeKind

    public init(start: Int, end: Int, kind: RangeKind) {
        self.start = start
        self.end = end
        self.kind = kind
    }

    public func normalized() -> OpRange {
        start <= end ? self : OpRange(start: end, end: start, kind: kind)
    }

    func clampedBounds(_ len: Int) -> (Int, Int) {
        let r = normalized()
        let s = min(max(0, r.start), len)
        let e = min(max(s, r.end), len)
        return (s, e)
    }

    public func content(_ chars: VChars) -> RegisterContent {
        let (s, e) = clampedBounds(chars.count)
        let text = sliceToString(chars, s..<e)
        return kind == .linewise ? .linewise(text) : .charwise(text)
    }

    public func content(_ text: String) -> RegisterContent {
        content(toChars(text))
    }

    public func isLarge(_ chars: VChars) -> Bool {
        if kind == .linewise { return true }
        let (s, e) = clampedBounds(chars.count)
        return chars[s..<e].contains("\n")
    }

    public func isLarge(_ text: String) -> Bool { isLarge(toChars(text)) }

    public func lines(_ chars: VChars) -> (Int, Int) {
        let (s, e) = clampedBounds(chars.count)
        let last = e > s ? e - 1 : s
        return (lineOf(chars, s), lineOf(chars, last))
    }

    public func lines(_ text: String) -> (Int, Int) { lines(toChars(text)) }
}

// MARK: - Ranges

func rangeForMotion(
    _ chars: VChars, _ cursor: Int, _ spec: MotionSpec,
    _ ctx: inout MotionContext
) -> OpRange? {
    rangeForMotionRaw(chars, cursor, spec, &ctx).map {
        expandRangeOverFolds(chars, $0, ctx.hiddenLines)
    }
}

func rangeForMotionRaw(
    _ chars: VChars, _ cursor: Int, _ spec: MotionSpec,
    _ ctx: inout MotionContext
) -> OpRange? {
    let cursor = clampNormalCursor(chars, cursor)
    let effect = spec.effect(ctx)
    guard let target = applyMotion(chars, cursor, spec, &ctx) else {
        if spec.motion == .wordForward || spec.motion == .wordForwardBig {
            let le = lineEndContent(chars, cursor)
            if cursor < le {
                return OpRange(start: cursor, end: le, kind: .charwise)
            }
        }
        if spec.motion == .right {
            let le = lineEndContent(chars, cursor)
            if cursor < le {
                return OpRange(start: cursor, end: le, kind: .charwise)
            }
        }
        return nil
    }
    switch effect {
    case .linewise:
        let lo = min(cursor, target)
        let hi = max(cursor, target)
        return OpRange(start: lineStart(chars, lo), end: lineEnd(chars, hi), kind: .linewise)
    case .inclusive:
        let lo = min(cursor, target)
        let hi = max(cursor, target)
        return OpRange(start: lo, end: min(chars.count, hi + 1), kind: .charwise)
    case .exclusive:
        if target > cursor {
            var end = target
            if target > 0 && chars[target - 1] == "\n" {
                if target >= 2 && chars[target - 2] == "\r" {
                    end = target - 2
                } else {
                    end = target - 1
                }
            }
            if (spec.motion == .wordForward || spec.motion == .wordForwardBig)
                && !chars.isEmpty && target == chars.count - 1
            {
                end = target + 1
            }
            if spec.motion == .right {
                let le = lineEndContent(chars, cursor)
                let last = max(0, le - 1)
                if cursor < le && target == last && satAdd(cursor, spec.repeatCount) > last {
                    end = target + 1
                }
            }
            return OpRange(start: cursor, end: min(chars.count, end), kind: .charwise)
        } else {
            return OpRange(start: target, end: cursor, kind: .charwise)
        }
    }
}

public func rangeForMotion(
    _ text: String, _ cursor: Int, _ spec: MotionSpec,
    _ ctx: inout MotionContext
) -> OpRange? {
    rangeForMotion(toChars(text), cursor, spec, &ctx)
}

public func linewiseRange(_ chars: VChars, _ cursor: Int, _ count: Int) -> OpRange {
    let ranges = lineRanges(chars)
    let li = min(lineOf(chars, cursor), ranges.count - 1)
    let last = min(satAdd(li, max(1, count) - 1), ranges.count - 1)
    return OpRange(start: ranges[li].0, end: ranges[last].1, kind: .linewise)
}

public func linewiseRange(_ text: String, _ cursor: Int, _ count: Int) -> OpRange {
    linewiseRange(toChars(text), cursor, count)
}

func effectiveSpec(_ raw: MotionSpec, _ opCount: Int?) -> MotionSpec {
    let total = multiplyCounts(opCount, raw.count)
    return MotionSpec(motion: raw.motion, count: total)
}

func multiplyCounts(_ a: Int?, _ b: Int?) -> Int? {
    switch (a, b) {
    case (nil, nil): return nil
    case (let x?, nil): return x
    case (nil, let y?): return y
    case (let x?, let y?):
        let (r, overflow) = x.multipliedReportingOverflow(by: y)
        return overflow ? Int.max : r
    }
}

func isDoubled(_ op: Operator, _ c: Unicode.Scalar) -> Bool {
    switch op {
    case .delete: return c == "d"
    case .change: return c == "c"
    case .yank: return c == "y"
    case .indentRight: return c == ">"
    case .indentLeft: return c == "<"
    case .equal: return c == "="
    case .toggleCase: return c == "~"
    case .lowercase: return c == "u"
    case .uppercase: return c == "U"
    case .format: return c == "q"
    }
}

// MARK: - Text objects

public func unescapedQuotePositions(
    _ chars: VChars, _ ls: Int, _ le: Int,
    _ quote: Unicode.Scalar
) -> [Int] {
    var out: [Int] = []
    var i = ls
    while i < le {
        if chars[i] == quote {
            var slashes = 0
            var j = i
            while j > ls && chars[j - 1] == "\\" {
                slashes += 1
                j -= 1
            }
            if slashes % 2 == 0 { out.append(i) }
        }
        i += 1
    }
    return out
}

func bracketPairsFor(
    _ chars: VChars, _ open: Unicode.Scalar,
    _ close: Unicode.Scalar
) -> [(Int, Int)] {
    var stack: [Int] = []
    var pairs: [(Int, Int)] = []
    for (i, c) in chars.enumerated() {
        if c == open {
            stack.append(i)
        } else if c == close {
            if let o = stack.popLast() { pairs.append((o, i)) }
        }
    }
    return pairs
}

func wordRange(_ chars: VChars, _ cursorIn: Int, big: Bool, outer: Bool, count: Int) -> (Int, Int)?
{
    if chars.isEmpty { return nil }
    let cursor = min(cursorIn, chars.count - 1)
    let isBreak: (Int) -> Bool = { i in
        chars[i] == "\n" || (chars[i] == "\r" && i + 1 < chars.count && chars[i + 1] == "\n")
    }
    if isBreak(cursor) { return (cursor, cursor) }
    func cls(_ c: Unicode.Scalar) -> VimCharClass {
        if isBlank(c) || c == "\n" { return .blank }
        if big || isWordChar(c) { return .keyword }
        return .punct
    }
    let ccls = cls(chars[cursor])
    var start = cursor
    var end = cursor + 1
    while start > 0 && !isBreak(start - 1) && cls(chars[start - 1]) == ccls { start -= 1 }
    while end < chars.count && !isBreak(end) && cls(chars[end]) == ccls { end += 1 }
    if !outer {
        for _ in 1..<min(count, 100_000) {
            if end >= chars.count || isBreak(end) { break }
            let nextCls = cls(chars[end])
            var e = end
            while e < chars.count && !isBreak(e) && cls(chars[e]) == nextCls { e += 1 }
            if e == end { break }
            end = e
        }
        return (start, end)
    }
    let le = contentEnd(chars, lineEnd(chars, end))
    if ccls == .blank {
        var e = end
        while e < le && cls(chars[e]) != .blank { e += 1 }
        if e == end {
            var s = start
            while s > 0 && chars[s - 1] != "\n" && cls(chars[s - 1]) != .blank { s -= 1 }
            start = s
        }
        end = e
    } else {
        var e = end
        while e < le && isBlank(chars[e]) { e += 1 }
        if e == end {
            while start > 0 && isBlank(chars[start - 1]) { start -= 1 }
        }
        end = e
    }
    for _ in 1..<min(count, 100_000) {
        let le2 = contentEnd(chars, lineEnd(chars, end))
        var e = end
        while e < le2 && cls(chars[e]) != .blank { e += 1 }
        while e < le2 && isBlank(chars[e]) { e += 1 }
        if e == end { break }
        end = e
    }
    return (start, end)
}

func quoteRange(
    _ chars: VChars, _ cursor: Int, _ quote: Unicode.Scalar,
    outer: Bool, count: Int
) -> (Int, Int)? {
    let ls = lineStart(chars, cursor)
    let le = lineEnd(chars, cursor)
    let positions = unescapedQuotePositions(chars, ls, le, quote)
    if positions.count < 2 { return nil }
    var pairs: [(Int, Int)] = []
    var i = 0
    while i + 1 < positions.count {
        pairs.append((positions[i], positions[i + 1]))
        i += 2
    }
    let idx: Int
    if let p = pairs.firstIndex(where: { cursor >= $0.0 && cursor <= $0.1 }) {
        idx = p
    } else if let p = pairs.firstIndex(where: { $0.0 > cursor }) {
        idx = p
    } else {
        return nil
    }
    let first = max(0, satSub(idx, max(0, count - 1)))
    let last = min(pairs.count - 1, satAdd(idx, max(0, count - 1)))
    var (start, end): (Int, Int)
    if outer {
        start = pairs[first].0
        end = pairs[last].1 + 1
        while end < le && isBlank(chars[end]) { end += 1 }
    } else {
        start = pairs[first].0 + 1
        end = pairs[last].1
    }
    return (start, min(end, chars.count))
}

func bracketPairChars(_ open: Unicode.Scalar) -> (Unicode.Scalar, Unicode.Scalar) {
    switch open {
    case "(": return ("(", ")")
    case "[": return ("[", "]")
    case "{": return ("{", "}")
    case "<": return ("<", ">")
    default: return ("(", ")")
    }
}

func matchPairBackward(
    _ chars: VChars, _ closePos: Int, _ open: Unicode.Scalar,
    _ close: Unicode.Scalar
) -> Int? {
    var depth = 0
    var i = closePos
    while true {
        let c = chars[i]
        if c == close {
            depth += 1
        } else if c == open {
            depth -= 1
            if depth == 0 { return i }
        }
        if i == 0 { return nil }
        i -= 1
    }
}

func findBracketOpen(
    _ chars: VChars, _ cursor: Int, _ open: Unicode.Scalar,
    _ close: Unicode.Scalar
) -> Int? {
    if cursor >= chars.count { return nil }
    if chars[cursor] == close {
        if let lo = matchPairBackward(chars, cursor, open, close) { return lo }
    }
    var depth = 0
    var i = cursor
    while true {
        let c = chars[i]
        if c == close {
            depth += 1
        } else if c == open {
            if depth == 0 { return i }
            depth -= 1
        }
        if i == 0 { return nil }
        i -= 1
    }
}

func findBracketClose(
    _ chars: VChars, _ openPos: Int, _ open: Unicode.Scalar,
    _ close: Unicode.Scalar
) -> Int? {
    var depth = 0
    var i = openPos
    while i < chars.count {
        let c = chars[i]
        if c == open {
            depth += 1
        } else if c == close {
            depth -= 1
            if depth == 0 { return i }
        }
        i += 1
    }
    return nil
}

func bracketRange(
    _ chars: VChars, _ cursor: Int, _ openIn: Unicode.Scalar,
    outer: Bool, count: Int
) -> (Int, Int)? {
    let (open, close) = bracketPairChars(openIn)
    var from = cursor
    var found: (Int, Int)?
    for _ in 0..<min(count, 100_000) {
        guard let lo = findBracketOpen(chars, from, open, close) else { break }
        guard let hi = findBracketClose(chars, lo, open, close) else { break }
        found = (lo, hi)
        if lo == 0 { break }
        from = lo - 1
    }
    guard let (lo, hi) = found else { return nil }
    return outer ? (lo, hi + 1) : (lo + 1, hi)
}

func anyQuoteRange(_ chars: VChars, _ cursor: Int, outer: Bool, count: Int) -> (Int, Int)? {
    let ls = lineStart(chars, cursor)
    let le = lineEnd(chars, cursor)
    var pairs: [(Int, Int)] = []
    for q in [Unicode.Scalar("\""), "'", "`"] {
        let pos = unescapedQuotePositions(chars, ls, le, q)
        var i = 0
        while i + 1 < pos.count {
            pairs.append((pos[i], pos[i + 1]))
            i += 2
        }
    }
    if pairs.isEmpty { return nil }
    let containing = pairs.filter { $0.0 < cursor && cursor <= $0.1 }
        .sorted { ($0.1 - $0.0, $0.0) < ($1.1 - $1.0, $1.0) }
    let chosen: (Int, Int)
    if !containing.isEmpty {
        chosen = containing[min(max(1, count) - 1, containing.count - 1)]
    } else {
        let forward = pairs.filter { $0.0 >= cursor }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        if forward.isEmpty { return nil }
        chosen = forward[min(max(1, count) - 1, forward.count - 1)]
    }
    return outer ? (chosen.0, chosen.1 + 1) : (chosen.0 + 1, chosen.1)
}

func anyBracketRange(_ chars: VChars, _ cursor: Int, outer: Bool, count: Int) -> (Int, Int)? {
    var containing: [(Int, Int)] = []
    for (o, c) in [
        (Unicode.Scalar("("), Unicode.Scalar(")")),
        ("[", "]"), ("{", "}"),
    ] {
        for pair in bracketPairsFor(chars, o, c) where pair.0 <= cursor && cursor <= pair.1 {
            containing.append(pair)
        }
    }
    if containing.isEmpty { return nil }
    containing.sort { ($0.1 - $0.0, $0.0) < ($1.1 - $1.0, $1.0) }
    let chosen = containing[min(max(1, count) - 1, containing.count - 1)]
    return outer ? (chosen.0, chosen.1 + 1) : (chosen.0 + 1, chosen.1)
}

func argumentRange(_ chars: VChars, _ cursor: Int, outer: Bool, count: Int) -> (Int, Int)? {
    var containing: [(Int, Int)] = []
    for (o, c) in [
        (Unicode.Scalar("("), Unicode.Scalar(")")),
        ("[", "]"), ("{", "}"), ("<", ">"),
    ] {
        containing.append(contentsOf: bracketPairsFor(chars, o, c))
    }
    containing = containing.filter { $0.0 <= cursor && cursor <= $0.1 }
        .sorted { ($0.1 - $0.0) < ($1.1 - $1.0) }
    guard let first = containing.first else { return nil }
    let contentStart = first.0 + 1
    let contentEnd = first.1
    var commas: [Int] = []
    var depth = 0
    var quote: Unicode.Scalar?
    var i = contentStart
    while i < contentEnd {
        let c = chars[i]
        if let q = quote {
            if c == q { quote = nil }
        } else {
            switch c {
            case "\"", "'", "`": quote = c
            case "(", "[", "{", "<": depth += 1
            case ")", "]", "}", ">": depth -= 1
            case "," where depth == 0: commas.append(i)
            default: break
            }
        }
        i += 1
    }
    var raw: [(Int, Int)] = []
    var start = contentStart
    for comma in commas {
        raw.append((start, comma))
        start = comma + 1
    }
    raw.append((start, contentEnd))
    if raw.isEmpty { return nil }
    var idx = raw.count - 1
    for k in 0..<raw.count {
        let end = raw[k].1
        if cursor < (k < commas.count ? commas[k] : end) || k == raw.count - 1 {
            idx = k
            break
        }
        if cursor <= end {
            idx = k
            break
        }
    }
    if cursor >= contentStart && cursor < contentEnd {
        if let k = commas.firstIndex(of: cursor) { idx = k }
    }
    let lastIdx = min(satAdd(idx, max(1, count) - 1), raw.count - 1)
    let trim: (Int, Int) -> (Int, Int) = { s0, e0 in
        var s = s0
        var e = e0
        while s < e && (chars[s] == " " || chars[s] == "\t" || chars[s] == "\n" || chars[s] == "\r")
        { s += 1 }
        while e > s
            && (chars[e - 1] == " " || chars[e - 1] == "\t" || chars[e - 1] == "\n"
                || chars[e - 1] == "\r")
        { e -= 1 }
        return (s, e)
    }
    let (innerStart, innerEnd) = trim(raw[idx].0, raw[lastIdx].1)
    if !outer { return (innerStart, innerEnd) }
    if lastIdx < commas.count {
        let comma = commas[lastIdx]
        var end = comma + 1
        while end < contentEnd && (chars[end] == " " || chars[end] == "\t") { end += 1 }
        return (innerStart, end)
    }
    if idx > 0 {
        let comma = commas[idx - 1]
        return (comma + 1, innerEnd)
    }
    return (innerStart, innerEnd)
}

func paragraphRange(_ chars: VChars, _ cursor: Int, outer: Bool, count: Int) -> (Int, Int)? {
    let ranges = lineRanges(chars)
    let cur = min(lineOf(chars, cursor), ranges.count - 1)
    let isBlankLine: (Int) -> Bool = { li in
        let (s, e) = ranges[li]
        return chars[s..<e].allSatisfy { $0 == " " || $0 == "\t" }
    }
    if isBlankLine(cur) {
        if !outer { return (ranges[cur].0, ranges[cur].1) }
        var first = cur
        var last = cur
        while first > 0 && isBlankLine(first - 1) { first -= 1 }
        while last + 1 < ranges.count && isBlankLine(last + 1) { last += 1 }
        return (ranges[first].0, ranges[last].1)
    }
    var first = cur
    var last = cur
    while first > 0 && !isBlankLine(first - 1) { first -= 1 }
    while last + 1 < ranges.count && !isBlankLine(last + 1) { last += 1 }
    for _ in 1..<min(count, 100_000) {
        var nextFirst = last + 1
        while nextFirst < ranges.count && isBlankLine(nextFirst) { nextFirst += 1 }
        if nextFirst >= ranges.count { break }
        var l = nextFirst
        while l + 1 < ranges.count && !isBlankLine(l + 1) { l += 1 }
        last = l
    }
    if outer {
        var endLine = last
        while endLine + 1 < ranges.count && isBlankLine(endLine + 1) { endLine += 1 }
        var firstLine = first
        if endLine == last {
            while firstLine > 0 && isBlankLine(firstLine - 1) { firstLine -= 1 }
        }
        return (ranges[firstLine].0, ranges[endLine].1)
    }
    return (ranges[first].0, ranges[last].1)
}

func sentenceSpans(_ chars: VChars) -> [(Int, Int)] {
    var spans: [(Int, Int)] = []
    var start = 0
    while start < chars.count
        && (chars[start] == " " || chars[start] == "\t" || chars[start] == "\n")
    { start += 1 }
    var i = start
    while i < chars.count {
        if (chars[i] == "." || chars[i] == "!" || chars[i] == "?")
            && (i + 1 >= chars.count || chars[i + 1] == " " || chars[i + 1] == "\t"
                || chars[i + 1] == "\n")
        {
            let termEnd = i + 1
            spans.append((start, termEnd))
            var next = termEnd
            while next < chars.count
                && (chars[next] == " " || chars[next] == "\t" || chars[next] == "\n")
            { next += 1 }
            start = next
            i = next
        } else {
            i += 1
        }
    }
    return spans
}

func sentenceRange(_ chars: VChars, _ cursor: Int, outer: Bool, count: Int) -> (Int, Int)? {
    let sentences = sentenceSpans(chars)
    if sentences.isEmpty { return nil }
    var idx = sentences.firstIndex { cursor < $0.1 } ?? sentences.count - 1
    if count > 1 { idx = min(satAdd(idx, count - 1), sentences.count - 1) }
    let (start, termEnd) = sentences[idx]
    let spanEnd: Int
    if idx + 1 < sentences.count {
        spanEnd = sentences[idx + 1].0
    } else {
        var e = termEnd
        while e < chars.count && (chars[e] == " " || chars[e] == "\t") { e += 1 }
        spanEnd = e
    }
    return (start, outer ? spanEnd : termEnd)
}

private enum TagTokenKind { case open, close, selfClose }
private struct TagToken {
    var start: Int
    var end: Int
    var name: String
    var kind: TagTokenKind
}

private func scanTags(_ chars: VChars) -> [TagToken] {
    var tokens: [TagToken] = []
    var i = 0
    while i < chars.count {
        if chars[i] != "<" {
            i += 1
            continue
        }
        if i + 3 < chars.count && chars[i + 1] == "!" && chars[i + 2] == "-" && chars[i + 3] == "-"
        {
            var j = i + 4
            while j + 2 < chars.count
                && !(chars[j] == "-" && chars[j + 1] == "-" && chars[j + 2] == ">")
            { j += 1 }
            i = min(chars.count, j + 3)
            continue
        }
        var j = i + 1
        let closing = j < chars.count && chars[j] == "/"
        if closing { j += 1 }
        if j >= chars.count {
            i += 1
            continue
        }
        let c = chars[j]
        let isAlpha = (c.value >= 65 && c.value <= 90) || (c.value >= 97 && c.value <= 122)
        if !isAlpha && c != "_" {
            i += 1
            continue
        }
        let nameStart = j
        while j < chars.count {
            let v = chars[j].value
            let ok =
                (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
                || chars[j] == "_" || chars[j] == "-" || chars[j] == ":" || chars[j] == "."
            if !ok { break }
            j += 1
        }
        let name = charsToString(Array(chars[nameStart..<j]))
        var quote: Unicode.Scalar?
        var k = j
        while k < chars.count {
            let c2 = chars[k]
            if let q = quote {
                if c2 == q { quote = nil }
            } else if c2 == "\"" || c2 == "'" {
                quote = c2
            } else if c2 == ">" {
                break
            }
            k += 1
        }
        if k >= chars.count { break }
        let kind: TagTokenKind
        if closing {
            kind = .close
        } else {
            var m = k
            while m > nameStart && (chars[m - 1] == " " || chars[m - 1] == "\t") { m -= 1 }
            if m > nameStart && chars[m - 1] == "/" { kind = .selfClose } else { kind = .open }
        }
        tokens.append(TagToken(start: i, end: k + 1, name: name, kind: kind))
        i = k + 1
    }
    return tokens
}

func tagRange(_ chars: VChars, _ cursor: Int, outer: Bool, count: Int) -> (Int, Int)? {
    let tokens = scanTags(chars)
    var stack: [Int] = []
    var pairs: [(Int, Int)] = []
    for (ti, tok) in tokens.enumerated() {
        switch tok.kind {
        case .open: stack.append(ti)
        case .selfClose: break
        case .close:
            if let pos = stack.lastIndex(where: { tokens[$0].name == tok.name }) {
                let oi = stack[pos]
                stack.removeSubrange(pos...)
                pairs.append((oi, ti))
            }
        }
    }
    var enclosing = pairs.filter { tokens[$0.0].start <= cursor && cursor < tokens[$0.1].end }
    if enclosing.isEmpty { return nil }
    enclosing.sort {
        (tokens[$0.1].end - tokens[$0.0].start) < (tokens[$1.1].end - tokens[$1.0].start)
    }
    let idx = min(max(0, count - 1), enclosing.count - 1)
    let (oi, ci) = enclosing[idx]
    return outer ? (tokens[oi].start, tokens[ci].end) : (tokens[oi].end, tokens[ci].start)
}

public func rangeForTextObject(
    _ chars: VChars, _ cursorIn: Int, _ spec: TextObjectSpec,
    _ count: Int
) -> OpRange? {
    let cursor = clampNormalCursor(chars, cursorIn)
    let count = max(1, count)
    let pair: (Int, Int)?
    switch spec.kind {
    case .word: pair = wordRange(chars, cursor, big: false, outer: spec.outer, count: count)
    case .bigWord: pair = wordRange(chars, cursor, big: true, outer: spec.outer, count: count)
    case .quote(let q): pair = quoteRange(chars, cursor, q, outer: spec.outer, count: count)
    case .bracket(let o): pair = bracketRange(chars, cursor, o, outer: spec.outer, count: count)
    case .anyQuote: pair = anyQuoteRange(chars, cursor, outer: spec.outer, count: count)
    case .anyBracket: pair = anyBracketRange(chars, cursor, outer: spec.outer, count: count)
    case .argument: pair = argumentRange(chars, cursor, outer: spec.outer, count: count)
    case .paragraph: pair = paragraphRange(chars, cursor, outer: spec.outer, count: count)
    case .sentence: pair = sentenceRange(chars, cursor, outer: spec.outer, count: count)
    case .tag: pair = tagRange(chars, cursor, outer: spec.outer, count: count)
    }
    guard let (s, e) = pair else { return nil }
    return OpRange(start: s, end: e, kind: spec.kind == .paragraph ? .linewise : .charwise)
}

public func rangeForTextObject(
    _ text: String, _ cursor: Int, _ spec: TextObjectSpec,
    _ count: Int
) -> OpRange? {
    rangeForTextObject(toChars(text), cursor, spec, count)
}

// MARK: - Applying operators

public struct OpApply {
    public var cursor: Int
    public var content: RegisterContent?
    public var enterInsert: Bool
    public var changed: Bool
}

public struct OpOutcome: Equatable {
    public var text: String
    public var cursor: Int
    public var content: RegisterContent?
    public var enterInsert: Bool
    public var changed: Bool
}

func deleteLinewise(_ chars: inout VChars, _ rangeIn: OpRange) -> Int {
    let range = rangeIn.normalized()
    let len = chars.count
    let r = OpRange(
        start: min(max(0, range.start), len),
        end: min(max(0, range.end), len), kind: range.kind)
    let firstLine: Int
    if r.start == 0 || (r.start > 0 && chars[r.start - 1] == "\n") {
        firstLine = lineOf(chars, r.start)
    } else {
        firstLine = 0
    }
    let delEnd = (r.end < len && chars[r.end] == "\n") ? r.end + 1 : min(r.end, len)
    let reachesEof = delEnd >= len
    let s = min(r.start, chars.count)
    let e = min(delEnd, chars.count)
    chars.removeSubrange(s..<max(s, e))
    if reachesEof && r.start > 0 && r.start - 1 < chars.count && chars[r.start - 1] == "\n"
        && !chars.isEmpty
    {
        let at = r.start - 1
        let from = (at > 0 && chars[at - 1] == "\r") ? at - 1 : at
        chars.removeSubrange(from..<min(at + 1, chars.count))
    }
    if chars.isEmpty { return 0 }
    let ranges = lineRanges(chars)
    let li = min(firstLine, ranges.count - 1)
    return firstNonblank(chars, ranges[li])
}

func changeLinewise(_ chars: inout VChars, _ rangeIn: OpRange) -> Int {
    let range = rangeIn.normalized()
    let len = chars.count
    let r = OpRange(
        start: min(max(0, range.start), len),
        end: min(max(0, range.end), len), kind: range.kind)
    let hadTrailingNewline = r.end < len && chars[r.end] == "\n"
    let hadCRLF = hadTrailingNewline && r.end > 0 && chars[r.end - 1] == "\r"
    let delEnd = hadTrailingNewline ? r.end + 1 : r.end
    let start = r.start
    var indentEnd = start
    while indentEnd < min(r.end, len) && (chars[indentEnd] == " " || chars[indentEnd] == "\t") {
        indentEnd += 1
    }
    let indent = Array(chars[start..<indentEnd])
    chars.removeSubrange(min(start, chars.count)..<min(max(start, delEnd), chars.count))
    if hadTrailingNewline {
        if hadCRLF { chars.insert("\r", at: min(start, chars.count)) }
        chars.insert("\n", at: min(start + (hadCRLF ? 1 : 0), chars.count))
    }
    chars.insert(contentsOf: indent, at: min(start, chars.count))
    return min(start + indent.count, chars.count)
}

func shiftLines(_ chars: inout VChars, _ first: Int, _ last: Int, _ op: Operator, _ shiftwidth: Int)
    -> Bool
{
    let sw = max(1, shiftwidth)
    var changed = false
    if first > last { return false }
    for li in stride(from: last, through: first, by: -1) {
        let ranges = lineRanges(chars)
        if li >= ranges.count { continue }
        let (ls, le) = ranges[li]
        if op == .indentRight {
            if ls == le { continue }
            chars.insert(contentsOf: Array(repeating: " ", count: sw), at: ls)
            changed = true
        } else if op == .indentLeft {
            var cols = 0
            var removeEnd = ls
            while removeEnd < le && cols < sw {
                if chars[removeEnd] == " " {
                    cols += 1
                    removeEnd += 1
                } else if chars[removeEnd] == "\t" {
                    cols += sw
                    removeEnd += 1
                } else {
                    break
                }
            }
            if removeEnd > ls {
                chars.removeSubrange(ls..<removeEnd)
                changed = true
            }
        }
    }
    return changed
}

func applyOperatorInPlace(
    _ chars: inout VChars, _ cursorIn: Int, _ op: Operator,
    _ rangeIn: OpRange, _ shiftwidth: Int
) -> OpApply {
    let len = chars.count
    let cursor = clampNormalCursor(chars, cursorIn)
    let norm = rangeIn.normalized()
    let range = OpRange(start: min(norm.start, len), end: min(norm.end, len), kind: norm.kind)
    switch op {
    case .yank:
        return OpApply(
            cursor: range.kind == .linewise ? cursor : range.start,
            content: range.content(chars), enterInsert: false, changed: false)
    case .delete, .change:
        let content = range.content(chars)
        let newCursor: Int
        if op == .change && range.kind == .linewise {
            newCursor = changeLinewise(&chars, range)
        } else if range.kind == .linewise {
            newCursor = deleteLinewise(&chars, range)
        } else {
            let s = min(range.start, chars.count)
            let e = min(max(s, range.end), chars.count)
            chars.removeSubrange(s..<e)
            newCursor =
                op == .change
                ? min(range.start, chars.count) : clampNormalCursor(chars, range.start)
        }
        return OpApply(
            cursor: newCursor, content: content, enterInsert: op == .change, changed: true)
    case .indentRight, .indentLeft:
        let (first, last) = range.lines(chars)
        let changed = shiftLines(&chars, first, last, op, shiftwidth)
        let curLine = min(
            lineOf(chars, min(cursor, chars.count)), max(0, lineRanges(chars).count - 1))
        let lr = lineRangeByIndex(chars, curLine)
        return OpApply(
            cursor: firstNonblank(chars, lr), content: nil, enterInsert: false, changed: changed)
    case .format, .equal:
        let formatCursor: Int
        if range.kind == .linewise {
            let (first, _) = range.lines(chars)
            formatCursor = firstNonblank(chars, lineRangeByIndex(chars, first))
        } else {
            formatCursor = min(range.start, chars.count)
        }
        return OpApply(cursor: formatCursor, content: nil, enterInsert: false, changed: false)
    case .lowercase, .uppercase, .toggleCase:
        let (s, e) = range.clampedBounds(chars.count)
        var changed = false
        if s < e {
            for i in s..<e {
                let m = mapCase(chars[i], op)
                if m != chars[i] { changed = true }
                chars[i] = m
            }
        }
        let caseCursor: Int
        if range.kind == .linewise {
            let (first, _) = range.lines(chars)
            caseCursor = firstNonblank(chars, lineRangeByIndex(chars, first))
        } else {
            caseCursor = min(range.start, chars.count)
        }
        return OpApply(cursor: caseCursor, content: nil, enterInsert: false, changed: changed)
    }
}

public func applyOperator(
    _ text: String, _ cursor: Int, _ op: Operator,
    _ range: OpRange, _ shiftwidth: Int
) -> OpOutcome {
    var chars = toChars(text)
    let out = applyOperatorInPlace(&chars, cursor, op, range, shiftwidth)
    return OpOutcome(
        text: charsToString(chars), cursor: out.cursor, content: out.content,
        enterInsert: out.enterInsert, changed: out.changed)
}

public func applyOperatorMotion(
    _ text: String, _ cursor: Int, _ op: Operator,
    _ spec: MotionSpec, _ ctx: inout MotionContext,
    _ shiftwidth: Int
) -> OpOutcome? {
    guard let range = rangeForMotion(toChars(text), cursor, spec, &ctx) else { return nil }
    return applyOperator(text, cursor, op, range, shiftwidth)
}

public func applyOperatorTextObject(
    _ text: String, _ cursor: Int, _ op: Operator,
    _ spec: TextObjectSpec, _ count: Int,
    _ shiftwidth: Int
) -> OpOutcome? {
    let chars = toChars(text)
    guard let range = rangeForTextObject(chars, cursor, spec, count) else { return nil }
    if op == .change && range.kind == .linewise {
        let content = range.content(chars)
        var owned = chars
        let cur = changeLinewise(&owned, range)
        return OpOutcome(
            text: charsToString(owned), cursor: cur, content: content,
            enterInsert: true, changed: true)
    }
    var out = applyOperator(text, cursor, op, range, shiftwidth)
    if op == .yank && range.kind == .linewise {
        out.cursor = range.start
    }
    return out
}
