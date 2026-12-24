// Port of core/crates/vim/src/motion.rs.
import Foundation

public enum Motion: Equatable, Hashable, Sendable {
    case left, down, up, right
    case wordForward, wordForwardBig, wordBackward, wordBackwardBig
    case wordEndForward, wordEndForwardBig, wordEndBackward, wordEndBackwardBig
    case lineStart, firstNonBlank, column
    case nextLineFirstNonBlank, prevLineFirstNonBlank, downLinesFirstNonBlank
    case lineEnd, lastNonBlank
    case firstLine, lastLine
    case findChar(Unicode.Scalar)
    case findCharBackward(Unicode.Scalar)
    case tillChar(Unicode.Scalar)
    case tillCharBackward(Unicode.Scalar)
    case repeatFind, repeatFindReverse
    case percent
    case paragraphForward, paragraphBackward
    case screenTop, screenMiddle, screenBottom
    case sectionOpenBackward, sectionOpenForward, sectionCloseForward, sectionCloseBackward
    case unmatchedBraceBackward, unmatchedBraceForward
    case sentenceForward, sentenceBackward
    case markToLine(Unicode.Scalar)
    case markToExact(Unicode.Scalar)

    public var bodyKeys: String {
        switch self {
        case .left: return "h"
        case .down: return "j"
        case .up: return "k"
        case .right: return "l"
        case .wordForward: return "w"
        case .wordForwardBig: return "W"
        case .wordBackward: return "b"
        case .wordBackwardBig: return "B"
        case .wordEndForward: return "e"
        case .wordEndForwardBig: return "E"
        case .wordEndBackward: return "ge"
        case .wordEndBackwardBig: return "gE"
        case .lineStart: return "0"
        case .firstNonBlank: return "^"
        case .column: return "|"
        case .nextLineFirstNonBlank: return "+"
        case .prevLineFirstNonBlank: return "-"
        case .downLinesFirstNonBlank: return "_"
        case .lineEnd: return "$"
        case .lastNonBlank: return "g_"
        case .firstLine: return "gg"
        case .lastLine: return "G"
        case .findChar(let c): return "f\(Character(c))"
        case .findCharBackward(let c): return "F\(Character(c))"
        case .tillChar(let c): return "t\(Character(c))"
        case .tillCharBackward(let c): return "T\(Character(c))"
        case .repeatFind: return ";"
        case .repeatFindReverse: return ","
        case .percent: return "%"
        case .paragraphForward: return "}"
        case .paragraphBackward: return "{"
        case .screenTop: return "H"
        case .screenMiddle: return "M"
        case .screenBottom: return "L"
        case .sectionOpenBackward: return "[["
        case .sectionOpenForward: return "]]"
        case .sectionCloseForward: return "]["
        case .sectionCloseBackward: return "[]"
        case .unmatchedBraceBackward: return "[{"
        case .unmatchedBraceForward: return "]}"
        case .sentenceForward: return ")"
        case .sentenceBackward: return "("
        case .markToLine(let c): return "'\(Character(c))"
        case .markToExact(let c): return "`\(Character(c))"
        }
    }
}

public enum MotionEffect: Equatable, Sendable {
    case inclusive, exclusive, linewise
}

public enum GoalColumn: Equatable, Sendable {
    case column(Int)
    case endOfLine
}

public enum FindKind: Equatable, Sendable { case find, till }

public struct LastFind: Equatable, Sendable {
    public var ch: Unicode.Scalar
    public var kind: FindKind
    public var backward: Bool
}

public struct MotionSpec: Equatable, Sendable {
    public var motion: Motion
    public var count: Int?

    public init(motion: Motion, count: Int? = nil) {
        self.motion = motion
        self.count = count
    }

    public var repeatCount: Int { count ?? 1 }

    public func effect(_ ctx: MotionContext) -> MotionEffect {
        switch motion {
        case .left, .right, .wordForward, .wordForwardBig, .wordBackward, .wordBackwardBig,
            .lineStart, .firstNonBlank, .paragraphForward, .paragraphBackward,
            .screenTop, .screenMiddle, .screenBottom, .sectionOpenBackward,
            .sectionOpenForward, .sectionCloseForward, .sectionCloseBackward,
            .unmatchedBraceBackward, .unmatchedBraceForward,
            .sentenceForward, .sentenceBackward, .markToExact:
            return .exclusive
        case .down, .up, .nextLineFirstNonBlank, .prevLineFirstNonBlank,
            .downLinesFirstNonBlank, .firstLine, .lastLine, .markToLine:
            return .linewise
        case .wordEndForward, .wordEndForwardBig, .wordEndBackward, .wordEndBackwardBig,
            .lineEnd, .lastNonBlank, .column, .findChar, .tillChar:
            return .inclusive
        case .findCharBackward, .tillCharBackward:
            return .exclusive
        case .percent:
            return count != nil ? .linewise : .inclusive
        case .repeatFind:
            return repeatFindEffect(ctx.lastFind, false)
        case .repeatFindReverse:
            return repeatFindEffect(ctx.lastFind, true)
        }
    }
}

func repeatFindEffect(_ last: LastFind?, _ reverse: Bool) -> MotionEffect {
    guard let find = last else { return .exclusive }
    let backward = find.backward != reverse
    return backward ? .exclusive : .inclusive
}

public struct MotionContext {
    public var goalColumn: GoalColumn = .column(0)
    public var viewportTop = 0
    public var pageLines = 10
    public var lastFind: LastFind?
    public var marks: [Unicode.Scalar: (Int, Int)] = [:]
    public var hiddenLines: [Range<Int>] = []

    public init(goalColumn: GoalColumn = .column(0)) {
        self.goalColumn = goalColumn
    }
}

public func parseMotion(_ keys: String) -> MotionSpec? {
    guard let (count, rest) = parseMotionCount(keys) else { return nil }
    guard let motion = parseMotionBody(rest) else { return nil }
    return MotionSpec(motion: motion, count: count)
}

func parseMotionCount(_ keys: String) -> (Int?, String)? {
    let scalars = Array(keys.unicodeScalars)
    if let first = scalars.first, first.value >= 49 && first.value <= 57 {
        var value = 0
        var end = 0
        while end < scalars.count {
            let d = scalars[end].value
            if d < 48 || d > 57 { break }
            let digit = Int(d - 48)
            if value > Int.max / 10 {
                value = Int.max
            } else {
                value = value * 10 + digit
            }
            end += 1
        }
        return (max(1, value), charsToString(Array(scalars[end...])))
    }
    return (nil, keys)
}

func parseMotionBody(_ rest: String) -> Motion? {
    switch rest {
    case "h": return .left
    case "j": return .down
    case "k": return .up
    case "l": return .right
    case "w": return .wordForward
    case "W": return .wordForwardBig
    case "b": return .wordBackward
    case "B": return .wordBackwardBig
    case "e": return .wordEndForward
    case "E": return .wordEndForwardBig
    case "ge": return .wordEndBackward
    case "gE": return .wordEndBackwardBig
    case "0": return .lineStart
    case "^": return .firstNonBlank
    case "+": return .nextLineFirstNonBlank
    case "-": return .prevLineFirstNonBlank
    case "_": return .downLinesFirstNonBlank
    case "|": return .column
    case "$": return .lineEnd
    case "g_": return .lastNonBlank
    case "gg": return .firstLine
    case "G": return .lastLine
    case ";": return .repeatFind
    case ",": return .repeatFindReverse
    case "%": return .percent
    case "H": return .screenTop
    case "M": return .screenMiddle
    case "L": return .screenBottom
    case "}": return .paragraphForward
    case "{": return .paragraphBackward
    case "[[": return .sectionOpenBackward
    case "]]": return .sectionOpenForward
    case "][": return .sectionCloseForward
    case "[]": return .sectionCloseBackward
    case "[{": return .unmatchedBraceBackward
    case "]}": return .unmatchedBraceForward
    case ")": return .sentenceForward
    case "(": return .sentenceBackward
    default: return parseFindBody(rest)
    }
}

func parseFindBody(_ rest: String) -> Motion? {
    let scalars = Array(rest.unicodeScalars)
    guard scalars.count == 2 else { return nil }
    switch scalars[0] {
    case "f": return .findChar(scalars[1])
    case "F": return .findCharBackward(scalars[1])
    case "t": return .tillChar(scalars[1])
    case "T": return .tillCharBackward(scalars[1])
    case "'": return .markToLine(scalars[1])
    case "`": return .markToExact(scalars[1])
    default: return nil
    }
}

public func opensFoldsOnLand(_ motion: Motion) -> Bool {
    switch motion {
    case .markToLine, .markToExact, .percent: return true
    default: return false
    }
}

// MARK: - Engine

struct VimMotionEngine {
    let chars: VChars
    let cursor: Int

    init(_ chars: VChars, _ cursor: Int) {
        self.chars = chars
        self.cursor = min(max(0, cursor), chars.count)
    }

    var len: Int { chars.count }

    func classAt(_ i: Int) -> VimCharClass? {
        guard i >= 0 && i < chars.count else { return nil }
        if chars[i] == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" { return .blank }
        return charClass(chars[i])
    }

    func lineStartOf(_ i: Int) -> Int { lineStart(chars, i) }
    func lineEndOf(_ i: Int) -> Int { lineEnd(chars, i) }
    func contentEndOf(_ i: Int) -> Int { lineEndContent(chars, i) }
    func colOf(_ i: Int) -> Int { i - lineStart(chars, i) }

    func totalLines() -> Int {
        chars.filter { $0 == "\n" }.count + 1
    }

    func moveDown(_ lineStartPos: Int, _ count: Int) -> Int {
        var pos = lineStartPos
        let last = lineStart(chars, chars.count)
        guard count > 0 else { return pos }
        for _ in 0..<count {
            let e = lineEnd(chars, pos)
            if e < chars.count && e < last {
                pos = e + 1
            } else {
                break
            }
        }
        return pos
    }

    func moveUp(_ lineStartPos: Int, _ count: Int) -> Int {
        var pos = lineStartPos
        for _ in 0..<count {
            if pos == 0 { break }
            pos = lineStart(chars, pos - 1)
        }
        return pos
    }

    func moveDownVisible(_ lineStartPos: Int, _ count: Int, _ hidden: [Range<Int>]) -> Int {
        if hidden.isEmpty { return moveDown(lineStartPos, count) }
        let line = lineOf(chars, lineStartPos)
        let target = visibleLineAfterSteps(hidden, line, count, true, totalLines())
        if target == line { return lineStartPos }
        return moveDown(0, target)
    }

    func moveUpVisible(_ lineStartPos: Int, _ count: Int, _ hidden: [Range<Int>]) -> Int {
        if hidden.isEmpty { return moveUp(lineStartPos, count) }
        let line = lineOf(chars, lineStartPos)
        let target = visibleLineAfterSteps(hidden, line, count, false, totalLines())
        if target == line { return lineStartPos }
        return moveDown(0, target)
    }

    func snapHiddenLanding(_ motion: Motion, _ pos: Int, _ hidden: [Range<Int>]) -> Int {
        if hidden.isEmpty { return pos }
        let line = lineOf(chars, pos)
        guard let range = hiddenRangeContaining(hidden, line) else { return pos }
        let header = max(0, range.lowerBound - 1)
        let headerStart = moveDown(0, header)
        switch motion {
        case .firstLine, .lastLine, .paragraphForward, .paragraphBackward,
            .sentenceForward, .sentenceBackward,
            .sectionOpenBackward, .sectionOpenForward,
            .sectionCloseForward, .sectionCloseBackward,
            .unmatchedBraceBackward, .unmatchedBraceForward:
            return firstNonblankOfLine(headerStart)
        default:
            return headerStart
        }
    }

    func adjustForwardWordOrigin(_ origin: Int, _ hidden: [Range<Int>]) -> Int? {
        let lastLine = max(0, totalLines() - 1)
        let line = lineOf(chars, origin)
        let range =
            hiddenRangeContaining(hidden, line)
            ?? hiddenRangeStartingAt(hidden, line + 1)
        guard let range = range else { return origin }
        if range.upperBound > lastLine { return nil }
        let afterStart = moveDown(0, range.upperBound)
        return max(0, afterStart - 1)
    }

    func forwardWordOriginAfterRange(_ range: Range<Int>) -> Int? {
        let lastLine = max(0, totalLines() - 1)
        if range.upperBound > lastLine { return nil }
        let afterStart = moveDown(0, range.upperBound)
        return max(0, afterStart - 1)
    }

    func adjustBackwardWordOrigin(_ origin: Int, _ hidden: [Range<Int>]) -> Int? {
        let line = lineOf(chars, origin)
        if hiddenRangeStartingAt(hidden, line + 1) != nil {
            return lineStartOf(origin)
        }
        if let range = hiddenRangeContaining(hidden, line) {
            let header = max(0, range.lowerBound - 1)
            return moveDown(0, header)
        }
        return origin
    }

    func wordStepFolded(_ from: Int, _ motion: Motion, _ hidden: [Range<Int>]) -> Int? {
        if hidden.isEmpty { return wordStep(from, motion) }
        let forward: Bool
        switch motion {
        case .wordForward, .wordForwardBig, .wordEndForward, .wordEndForwardBig:
            forward = true
        default:
            forward = false
        }
        guard
            let origin = forward
                ? adjustForwardWordOrigin(from, hidden)
                : adjustBackwardWordOrigin(from, hidden)
        else { return nil }
        guard var target = wordStep(origin, motion) else { return nil }
        if forward {
            let limit = hidden.count + 2
            for _ in 0..<limit {
                let line = lineOf(chars, target)
                guard let range = hiddenRangeContaining(hidden, line) else { break }
                guard let nextOrigin = forwardWordOriginAfterRange(range),
                    let next = wordStep(nextOrigin, motion)
                else { return nil }
                target = next
            }
            if hiddenRangeContaining(hidden, lineOf(chars, target)) != nil { return nil }
        } else if let range = hiddenRangeContaining(hidden, lineOf(chars, target)) {
            let header = max(0, range.lowerBound - 1)
            target = moveDown(0, header)
        }
        return target
    }

    func countedWordMotionFolded(
        _ count: Int, _ motion: Motion,
        _ hidden: [Range<Int>]
    ) -> Int? {
        countedWordMotion(count) { self.wordStepFolded($0, motion, hidden) }
    }

    func lastPos() -> Int {
        if chars.isEmpty || chars.last == "\n" { return len }
        return max(0, len - 1)
    }

    func firstNonblankOfLine(_ ls: Int) -> Int {
        let e = contentEndOf(ls)
        var i = ls
        while i < e {
            if chars[i] != " " && chars[i] != "\t" { return i }
            i += 1
        }
        if e == ls { return ls }
        return max(ls, e - 1)
    }

    func lastCharOfLine(_ ls: Int) -> Int {
        let e = contentEndOf(ls)
        if e == ls { return ls }
        return e - 1
    }

    func lastNonblankOfLine(_ ls: Int) -> Int {
        var e = lineEndOf(ls)
        if e > ls && chars[e - 1] == "\r" { e -= 1 }
        var pos = e
        while pos > ls {
            let c = chars[pos - 1]
            if c != " " && c != "\t" { return pos - 1 }
            pos -= 1
        }
        return ls
    }

    func byteAtCol(_ ls: Int, _ col: Int) -> Int {
        let e = contentEndOf(ls)
        if e == ls { return ls }
        let lineLen = e - ls
        if col < 0 { return ls }
        if col >= lineLen { return e - 1 }
        return ls + col
    }

    func isWordStart(_ i: Int, _ big: Bool) -> Bool {
        guard let cls = classAt(i), cls != .blank else { return false }
        if i == 0 { return true }
        guard let prev = classAt(i - 1) else { return true }
        if prev == .blank { return true }
        return !big && prev != cls
    }

    func isWordEnd(_ i: Int, _ big: Bool) -> Bool {
        guard let cls = classAt(i), cls != .blank else { return false }
        guard let next = classAt(i + 1) else { return true }
        if next == .blank { return true }
        return !big && next != cls
    }

    func isEmptyLineStart(_ i: Int) -> Bool {
        if i != lineStartOf(i) { return false }
        if i >= len { return true }
        if chars[i] == "\n" { return true }
        if chars[i] == "\r" && i + 1 < len && chars[i + 1] == "\n" { return true }
        return false
    }

    func nextWordStart(_ from: Int, _ big: Bool) -> Int? {
        guard from < len else { return nil }
        var pos = from + 1
        while true {
            if pos > len { return nil }
            if pos <= len && pos > from && isEmptyLineStart(pos) { return pos }
            if pos == len { return nil }
            if isWordStart(pos, big) { return pos }
            pos += 1
        }
    }

    func prevWordStart(_ from: Int, _ big: Bool) -> Int? {
        guard from > 0 else { return nil }
        var pos = from - 1
        while true {
            if isEmptyLineStart(pos) || isWordStart(pos, big) { return pos }
            if pos == 0 { return nil }
            pos -= 1
        }
    }

    func nextWordEnd(_ from: Int, _ big: Bool) -> Int? {
        var pos = from + 1
        while pos < len {
            if isWordEnd(pos, big) { return pos }
            pos += 1
        }
        return nil
    }

    func prevWordEnd(_ from: Int, _ big: Bool) -> Int? {
        guard from > 0 else { return nil }
        var pos = from - 1
        while true {
            if isEmptyLineStart(pos) || isWordEnd(pos, big) { return pos }
            if pos == 0 { return nil }
            pos -= 1
        }
    }

    func wordForwardStep(_ from: Int, _ big: Bool) -> Int? {
        nextWordStart(from, big) ?? (from < lastPos() ? lastPos() : nil)
    }

    func wordEndForwardStep(_ from: Int, _ big: Bool) -> Int? {
        nextWordEnd(from, big) ?? (from < lastPos() ? lastPos() : nil)
    }

    func wordBackwardStep(_ from: Int, _ big: Bool) -> Int? {
        prevWordStart(from, big) ?? (from > 0 ? 0 : nil)
    }

    func wordEndBackwardStep(_ from: Int, _ big: Bool) -> Int? {
        prevWordEnd(from, big) ?? (from > 0 ? 0 : nil)
    }

    func countedWordMotion(_ count: Int, _ step: (Int) -> Int?) -> Int? {
        var pos = cursor
        var moved = false
        for _ in 0..<count {
            guard let next = step(pos), next != pos else { break }
            pos = next
            moved = true
        }
        return moved ? pos : nil
    }

    func wordStep(_ from: Int, _ motion: Motion) -> Int? {
        switch motion {
        case .wordForward: return wordForwardStep(from, false)
        case .wordForwardBig: return wordForwardStep(from, true)
        case .wordBackward: return wordBackwardStep(from, false)
        case .wordBackwardBig: return wordBackwardStep(from, true)
        case .wordEndForward: return wordEndForwardStep(from, false)
        case .wordEndForwardBig: return wordEndForwardStep(from, true)
        case .wordEndBackward: return wordEndBackwardStep(from, false)
        case .wordEndBackwardBig: return wordEndBackwardStep(from, true)
        default: return nil
        }
    }

    func findAfter(_ from: Int, _ ch: Unicode.Scalar) -> Int? {
        let end = lineEndOf(from)
        var pos = from + 1
        while pos < end {
            if chars[pos] == ch { return pos }
            pos += 1
        }
        return nil
    }

    func findBefore(_ from: Int, _ ch: Unicode.Scalar) -> Int? {
        let start = lineStartOf(from)
        var pos = from - 1
        while pos >= start {
            if chars[pos] == ch { return pos }
            if pos == 0 { return nil }
            pos -= 1
        }
        return nil
    }

    func findOncePos(_ from: Int, _ ch: Unicode.Scalar, _ backward: Bool) -> Int? {
        backward ? findBefore(from, ch) : findAfter(from, ch)
    }

    func directFind(_ ch: Unicode.Scalar, _ backward: Bool, _ till: Bool, _ count: Int) -> Int? {
        var pos = cursor
        for _ in 0..<count {
            guard let found = findOncePos(pos, ch, backward) else { return nil }
            pos = found
        }
        if !till { return pos }
        if backward { return min(len, pos + 1) }
        return max(0, pos - 1)
    }

    func skipAdjacent(_ from: Int, _ backward: Bool) -> Int? {
        if backward {
            guard from > 0 else { return nil }
            let prev = from - 1
            return prev >= lineStartOf(from) ? prev : nil
        }
        guard from < len else { return nil }
        let next = from + 1
        return next <= lineEndOf(from) ? next : nil
    }

    func tillAdjust(_ found: Int, _ backward: Bool, _ till: Bool) -> Int {
        if !till { return found }
        if backward { return min(len, found + 1) }
        return max(0, found - 1)
    }

    func repeatFind(_ last: LastFind, _ reverse: Bool, _ count: Int) -> Int? {
        let backward = last.backward != reverse
        let till = last.kind == .till
        if count == 1 {
            let from: Int
            if till {
                guard let s = skipAdjacent(cursor, backward) else { return nil }
                from = s
            } else {
                from = cursor
            }
            guard let found = findOncePos(from, last.ch, backward) else { return nil }
            return tillAdjust(found, backward, till)
        }
        var pos = cursor
        var found = 0
        for _ in 0..<count {
            guard let f = findOncePos(pos, last.ch, backward) else { return nil }
            found = f
            pos = f
        }
        return tillAdjust(found, backward, till)
    }

    func nextLineStart(_ ls: Int) -> Int? {
        let e = lineEndOf(ls)
        return e < len ? e + 1 : nil
    }

    func prevLineStart(_ ls: Int) -> Int {
        lineStartOf(ls - 1)
    }

    func paragraphStepForward(_ from: Int) -> Int? {
        let startLine = lineStartOf(from)
        var pos = startLine
        while isEmptyLineStart(pos) {
            guard let next = nextLineStart(pos) else { break }
            pos = next
        }
        while true {
            if pos > len { break }
            if isEmptyLineStart(pos) {
                if pos == startLine { break }
                return pos
            }
            guard let next = nextLineStart(pos) else { break }
            pos = next
        }
        return from < lastPos() ? lastPos() : nil
    }

    func paragraphStepBackward(_ from: Int) -> Int? {
        var pos = lineStartOf(from)
        if isEmptyLineStart(pos) {
            while pos > 0 && isEmptyLineStart(pos) {
                pos = prevLineStart(pos)
            }
        }
        while pos > 0 {
            let above = prevLineStart(pos)
            if isEmptyLineStart(above) { return above }
            pos = above
        }
        return from > 0 ? 0 : nil
    }

    func countedParagraph(_ count: Int, _ forward: Bool) -> Int? {
        var pos = cursor
        for _ in 0..<count {
            guard let p = forward ? paragraphStepForward(pos) : paragraphStepBackward(pos) else {
                return nil
            }
            pos = p
        }
        return pos
    }

    func sectionStep(_ from: Int, _ brace: Unicode.Scalar, _ forward: Bool) -> Int? {
        let cur = lineStartOf(from)
        if forward {
            var pos = nextLineStart(cur)
            while let p = pos {
                if p < len && chars[p] == brace { return p }
                pos = nextLineStart(p)
            }
            return nil
        }
        var pos = cur
        while pos > 0 {
            pos = prevLineStart(pos)
            if pos < len && chars[pos] == brace { return pos }
        }
        return nil
    }

    func countedSection(_ count: Int, _ brace: Unicode.Scalar, _ forward: Bool) -> Int? {
        var pos = cursor
        for _ in 0..<count {
            guard let p = sectionStep(pos, brace, forward) else { return nil }
            pos = p
        }
        return pos
    }

    func unmatchedBraceStep(_ from: Int, _ forward: Bool) -> Int? {
        var depth = 0
        if forward {
            var i = from + 1
            while i < len {
                if chars[i] == "{" {
                    depth += 1
                } else if chars[i] == "}" {
                    if depth == 0 { return i }
                    depth -= 1
                }
                i += 1
            }
            return nil
        } else {
            var i = from
            while i > 0 {
                i -= 1
                if chars[i] == "}" {
                    depth += 1
                } else if chars[i] == "{" {
                    if depth == 0 { return i }
                    depth -= 1
                }
            }
            return nil
        }
    }

    func countedUnmatchedBrace(_ count: Int, _ forward: Bool) -> Int? {
        var pos = cursor
        for _ in 0..<count {
            guard let p = unmatchedBraceStep(pos, forward) else { return nil }
            pos = p
        }
        return pos
    }

    func sentenceStarts() -> [Int] {
        var starts: [Int] = []
        var i = 0
        while i < len && (chars[i] == " " || chars[i] == "\t" || chars[i] == "\n") { i += 1 }
        if i >= len { return starts }
        starts.append(i)
        while i < len {
            if (chars[i] == "." || chars[i] == "!" || chars[i] == "?")
                && (i + 1 >= len || chars[i + 1] == " " || chars[i + 1] == "\t"
                    || chars[i + 1] == "\n")
            {
                var next = i + 1
                while next < len
                    && (chars[next] == " " || chars[next] == "\t" || chars[next] == "\n")
                { next += 1 }
                if next < len { starts.append(next) }
                i = next
            } else {
                i += 1
            }
        }
        return starts
    }

    func countedSentence(_ count: Int, _ forward: Bool) -> Int? {
        let starts = sentenceStarts()
        var pos = cursor
        for _ in 0..<count {
            if forward {
                guard let s = starts.first(where: { $0 > pos }) else { return nil }
                pos = s
            } else {
                guard let s = starts.last(where: { $0 < pos }) else { return nil }
                pos = s
            }
        }
        return pos
    }

    static func bracketPair(_ ch: Unicode.Scalar) -> (Unicode.Scalar, Unicode.Scalar, Bool)? {
        switch ch {
        case "(": return ("(", ")", true)
        case ")": return ("(", ")", false)
        case "[": return ("[", "]", true)
        case "]": return ("[", "]", false)
        case "{": return ("{", "}", true)
        case "}": return ("{", "}", false)
        default: return nil
        }
    }

    func percentBracket() -> Int? {
        let lineEndP = lineEndOf(cursor)
        var pos = cursor
        var initial: (Unicode.Scalar, Int)?
        while pos < lineEndP {
            let ch = chars[pos]
            if VimMotionEngine.bracketPair(ch) != nil {
                initial = (ch, pos)
                break
            }
            pos += 1
        }
        guard let (ch, start) = initial,
            let (open, close, isOpen) = VimMotionEngine.bracketPair(ch)
        else { return nil }
        if isOpen {
            var depth = 0
            var p = start
            while p < len {
                if chars[p] == open {
                    depth += 1
                } else if chars[p] == close {
                    depth -= 1
                    if depth == 0 { return p }
                }
                p += 1
            }
            return nil
        } else {
            var depth = 0
            var p = start
            while true {
                if chars[p] == close {
                    depth += 1
                } else if chars[p] == open {
                    depth -= 1
                    if depth == 0 { return p }
                }
                if p == 0 { return nil }
                p -= 1
            }
        }
    }

    func percentLine(_ count: Int) -> Int? {
        if count > 100 { return nil }
        let lines = totalLines()
        let numerator = count * lines + 99
        let lineNumber = min(max(1, numerator / 100), lines)
        let start = moveDown(0, lineNumber - 1)
        return firstNonblankOfLine(start)
    }

    func screenMotion(_ ctx: MotionContext, _ count: Int, _ which: Int) -> Int? {
        let height = max(1, ctx.pageLines)
        let hidden = ctx.hiddenLines
        if hidden.isEmpty {
            let top = ctx.viewportTop
            let line: Int
            switch which {
            case 0: line = top + max(0, count - 1)
            case 1: line = top + height / 2
            default: line = max(top, top + height - 1 - max(0, count - 1))
            }
            let lastLine = max(0, totalLines() - 1)
            let start = moveDown(0, min(line, lastLine))
            return firstNonblankOfLine(start)
        }
        let total = totalLines()
        let top = normalizeVisibleLine(hidden, ctx.viewportTop)
        let topIndex = visibleLineIndex(hidden, top)
        let lastVisible = max(0, total - hiddenTotalLines(hidden) - 1)
        let index: Int
        switch which {
        case 0: index = topIndex + max(0, count - 1)
        case 1: index = topIndex + height / 2
        default: index = max(topIndex, topIndex + height - 1 - max(0, count - 1))
        }
        let line = visibleLineAtIndex(hidden, min(index, lastVisible), total)
        let start = moveDown(0, line)
        return firstNonblankOfLine(start)
    }

    func dispatch(_ spec: MotionSpec, _ ctx: MotionContext) -> Int? {
        let count = spec.repeatCount
        let ls = lineStartOf(cursor)
        switch spec.motion {
        case .left:
            if cursor == ls { return nil }
            var pos = cursor
            for _ in 0..<count {
                if pos == ls { break }
                pos -= 1
            }
            return pos
        case .right:
            let end = contentEndOf(cursor)
            if cursor >= end { return nil }
            var pos = cursor
            for _ in 0..<count {
                let next = pos + 1
                if next >= end { break }
                pos = next
            }
            return pos == cursor ? nil : pos
        case .down, .up:
            let forward = spec.motion == .down
            let target =
                forward
                ? moveDownVisible(ls, count, ctx.hiddenLines)
                : moveUpVisible(ls, count, ctx.hiddenLines)
            if target == ls { return nil }
            let col: Int
            switch ctx.goalColumn {
            case .column(let c):
                let end = contentEndOf(target)
                let lineLen = end - target
                col = lineLen == 0 ? 0 : min(c, lineLen - 1)
            case .endOfLine:
                let end = contentEndOf(target)
                col = end == target ? 0 : (end - target) - 1
            }
            return byteAtCol(target, col)
        case .wordForward, .wordForwardBig, .wordBackward, .wordBackwardBig,
            .wordEndForward, .wordEndForwardBig, .wordEndBackward, .wordEndBackwardBig:
            let m = spec.motion
            return countedWordMotionFolded(count, m, ctx.hiddenLines)
        case .lineStart:
            return ls
        case .firstNonBlank:
            return firstNonblankOfLine(ls)
        case .nextLineFirstNonBlank:
            let target = moveDownVisible(ls, count, ctx.hiddenLines)
            if target == ls { return nil }
            return firstNonblankOfLine(target)
        case .prevLineFirstNonBlank:
            let target = moveUpVisible(ls, count, ctx.hiddenLines)
            if target == ls { return nil }
            return firstNonblankOfLine(target)
        case .downLinesFirstNonBlank:
            let target = moveDownVisible(ls, count - 1, ctx.hiddenLines)
            return firstNonblankOfLine(target)
        case .column:
            let col0 = (spec.count ?? 1) - 1
            return byteAtCol(ls, col0)
        case .lineEnd:
            if count >= 2 && lineEndOf(cursor) == len { return nil }
            let target = moveDownVisible(ls, count - 1, ctx.hiddenLines)
            return lastCharOfLine(target)
        case .lastNonBlank:
            if count >= 2 && lineEndOf(cursor) == len { return nil }
            let target = moveDownVisible(ls, count - 1, ctx.hiddenLines)
            return lastNonblankOfLine(target)
        case .firstLine:
            let lines = totalLines()
            let rawTarget = spec.count.map { min($0, lines) - 1 } ?? 0
            let targetLine = normalizeVisibleLine(ctx.hiddenLines, rawTarget)
            return firstNonblankOfLine(moveDown(0, targetLine))
        case .lastLine:
            let lines = totalLines()
            let rawTarget = spec.count.map { min($0, lines) - 1 } ?? max(0, lines - 1)
            let targetLine = normalizeVisibleLine(ctx.hiddenLines, rawTarget)
            return firstNonblankOfLine(moveDown(0, targetLine))
        case .findChar(let ch):
            return directFind(ch, false, false, count)
        case .findCharBackward(let ch):
            return directFind(ch, true, false, count)
        case .tillChar(let ch):
            return directFind(ch, false, true, count)
        case .tillCharBackward(let ch):
            return directFind(ch, true, true, count)
        case .repeatFind:
            guard let last = ctx.lastFind else { return nil }
            return repeatFind(last, false, count)
        case .repeatFindReverse:
            guard let last = ctx.lastFind else { return nil }
            return repeatFind(last, true, count)
        case .percent:
            if let n = spec.count { return percentLine(n) }
            return percentBracket()
        case .screenTop:
            return screenMotion(ctx, count, 0)
        case .screenMiddle:
            return screenMotion(ctx, count, 1)
        case .screenBottom:
            return screenMotion(ctx, count, 2)
        case .paragraphForward:
            return countedParagraph(count, true)
        case .paragraphBackward:
            return countedParagraph(count, false)
        case .sectionOpenBackward:
            return countedSection(count, "{", false)
        case .sectionOpenForward:
            return countedSection(count, "{", true)
        case .sectionCloseForward:
            return countedSection(count, "}", true)
        case .sectionCloseBackward:
            return countedSection(count, "}", false)
        case .unmatchedBraceBackward:
            return countedUnmatchedBrace(count, false)
        case .unmatchedBraceForward:
            return countedUnmatchedBrace(count, true)
        case .sentenceForward:
            return countedSentence(count, true)
        case .sentenceBackward:
            return countedSentence(count, false)
        case .markToLine(let ch):
            guard let (line, _) = ctx.marks[ch] else { return nil }
            return firstNonblankOfLine(moveDown(0, line))
        case .markToExact(let ch):
            guard let (line, col) = ctx.marks[ch] else { return nil }
            return byteAtCol(moveDown(0, line), col)
        }
    }
}

public func applyMotion(
    _ chars: VChars, _ cursor: Int, _ spec: MotionSpec,
    _ ctx: inout MotionContext
) -> Int? {
    let engine = VimMotionEngine(chars, cursor)
    let rawTarget = engine.dispatch(spec, ctx)
    let target = rawTarget.map { raw in
        opensFoldsOnLand(spec.motion)
            ? raw
            : engine.snapHiddenLanding(spec.motion, raw, ctx.hiddenLines)
    }
    guard let pos = target else {
        switch spec.motion {
        case .findChar, .findCharBackward, .tillChar, .tillCharBackward,
            .repeatFind, .repeatFindReverse:
            ctx.lastFind = nil
        default: break
        }
        return nil
    }
    switch spec.motion {
    case .findChar(let ch): ctx.lastFind = LastFind(ch: ch, kind: .find, backward: false)
    case .findCharBackward(let ch): ctx.lastFind = LastFind(ch: ch, kind: .find, backward: true)
    case .tillChar(let ch): ctx.lastFind = LastFind(ch: ch, kind: .till, backward: false)
    case .tillCharBackward(let ch): ctx.lastFind = LastFind(ch: ch, kind: .till, backward: true)
    default: break
    }
    switch spec.motion {
    case .down, .up:
        break
    case .lineEnd:
        ctx.goalColumn = .endOfLine
    default:
        ctx.goalColumn = .column(engine.colOf(pos))
    }
    return pos
}

public func applyMotion(
    _ text: String, _ cursor: Int, _ spec: MotionSpec,
    _ ctx: inout MotionContext
) -> Int? {
    applyMotion(toChars(text), cursor, spec, &ctx)
}
