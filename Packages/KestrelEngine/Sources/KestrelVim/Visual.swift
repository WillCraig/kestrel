// Port of core/crates/vim/src/visual.rs.
import Foundation

public enum VisualKind: Equatable, Sendable {
    case char, line, block
}

public struct VisualState: Equatable, Sendable {
    public var kind: VisualKind
    public var anchor: Int
    public var toEol: Bool

    public init(kind: VisualKind, anchor: Int, toEol: Bool = false) {
        self.kind = kind
        self.anchor = anchor
        self.toEol = toEol
    }

    public func selection(_ chars: VChars, _ head: Int) -> VisualSelection {
        selectionRange(chars, anchor, head, kind, toEol)
    }

    public func selection(_ text: String, _ head: Int) -> VisualSelection {
        selection(toChars(text), head)
    }
}

public struct VisualSelection: Equatable, Sendable {
    public var kind: VisualKind
    public var ranges: [Range<Int>]
    public var blockLeft: Int
    public var blockRight: Int
    public var toEol: Bool

    public var isBlock: Bool { kind == .block }

    public func opRange(_ chars: VChars) -> OpRange {
        switch kind {
        case .char:
            return OpRange(start: ranges[0].lowerBound, end: ranges[0].upperBound, kind: .charwise)
        case .line:
            return OpRange(start: ranges[0].lowerBound, end: ranges[0].upperBound, kind: .linewise)
        case .block:
            let firstLine = lineOf(chars, ranges[0].lowerBound)
            let lastPos = max(0, ranges[ranges.count - 1].upperBound - 1)
            let lastLine = lineOf(chars, lastPos)
            let lr = lineRanges(chars)
            return OpRange(start: lr[firstLine].0, end: lr[lastLine].1, kind: .linewise)
        }
    }

    public func content(_ chars: VChars) -> RegisterContent {
        switch kind {
        case .char:
            return .charwise(sliceToString(chars, ranges[0]))
        case .line:
            return .linewise(sliceToString(chars, ranges[0]))
        case .block:
            let rows = ranges.map { sliceToString(chars, $0) }
            let maxLen = rows.map { $0.unicodeScalars.count }.max() ?? 0
            let width = toEol ? maxLen : (blockRight + 1 - blockLeft)
            return .blockwise(rows: rows, width: width)
        }
    }

    public func content(_ text: String) -> RegisterContent { content(toChars(text)) }
}

public func selectionRange(_ chars: VChars, _ anchorIn: Int, _ headIn: Int,
                           _ kind: VisualKind, _ toEol: Bool) -> VisualSelection {
    let anchor = clampNormalCursor(chars, anchorIn)
    let head = clampNormalCursor(chars, headIn)
    switch kind {
    case .char:
        let lo = min(anchor, head)
        let hi = max(anchor, head)
        let end = min(hi + 1, chars.count)
        return VisualSelection(kind: .char, ranges: [lo..<end],
                               blockLeft: colOf(chars, lo), blockRight: colOf(chars, hi), toEol: false)
    case .line:
        let lo = lineOf(chars, anchor)
        let hi = lineOf(chars, head)
        let first = min(lo, hi)
        let last = max(lo, hi)
        let s = lineRangeByIndex(chars, first).0
        let e = lineRangeByIndex(chars, last).1
        return VisualSelection(kind: .line, ranges: [s..<e], blockLeft: 0, blockRight: 0, toEol: false)
    case .block:
        let ca = colOf(chars, anchor)
        let ch = colOf(chars, head)
        let left = min(ca, ch)
        let right = max(ca, ch)
        let la = lineOf(chars, anchor)
        let lh = lineOf(chars, head)
        let first = min(la, lh)
        let last = max(la, lh)
        var segs: [Range<Int>] = []
        for li in first...last {
            let ls = lineRangeByIndex(chars, li).0
            let ce = lineEndContent(chars, ls)
            let start = min(ls + left, ce)
            let end: Int
            if toEol {
                end = ce
            } else {
                end = max(start, min(ls + right + 1, ce))
            }
            segs.append(start..<end)
        }
        return VisualSelection(kind: .block, ranges: segs, blockLeft: left, blockRight: right, toEol: toEol)
    }
}

public func selectionRange(_ text: String, _ anchor: Int, _ head: Int,
                           _ kind: VisualKind, _ toEol: Bool) -> VisualSelection {
    selectionRange(toChars(text), anchor, head, kind, toEol)
}

public struct VisualOutcome {
    public var text: String
    public var cursor: Int
    public var content: RegisterContent?
    public var enterInsert: Bool
    public var changed: Bool
}

public func applyVisualOperator(_ text: String, _ sel: VisualSelection,
                                _ op: Operator, _ shiftwidth: Int) -> VisualOutcome {
    let chars = toChars(text)
    return applyVisualOperator(chars, sel, op, shiftwidth)
}

func applyVisualOperator(_ chars: VChars, _ sel: VisualSelection,
                         _ op: Operator, _ shiftwidth: Int) -> VisualOutcome {
    if !sel.isBlock {
        let range = OpRange(start: sel.ranges[0].lowerBound,
                            end: sel.ranges[0].upperBound,
                            kind: sel.kind == .line ? .linewise : .charwise)
        if op == .change && range.kind == .linewise {
            let content = sel.content(chars)
            var owned = chars
            let cur = changeLinewise(&owned, range)
            return VisualOutcome(text: charsToString(owned), cursor: cur,
                                 content: content, enterInsert: true, changed: true)
        }
        let out = applyOperator(charsToString(chars), range.start, op, range, shiftwidth)
        return VisualOutcome(text: out.text, cursor: out.cursor, content: out.content,
                             enterInsert: out.enterInsert, changed: out.changed)
    }
    let content: RegisterContent?
    switch op {
    case .delete, .change, .yank: content = sel.content(chars)
    default: content = nil
    }
    var owned = chars
    var changed = false
    switch op {
    case .yank:
        return VisualOutcome(text: charsToString(chars), cursor: sel.ranges[0].lowerBound,
                             content: content, enterInsert: false, changed: false)
    case .delete, .change:
        for seg in sel.ranges.reversed() {
            if seg.lowerBound < seg.upperBound {
                let len = owned.count
                let s = min(seg.lowerBound, len)
                let e = min(max(s, seg.upperBound), len)
                owned.removeSubrange(s..<e)
                changed = true
            }
        }
        let len = owned.count
        let topLine = lineOf(owned, min(sel.ranges[0].lowerBound, len))
        let (ls, le) = lineRangeByIndex(owned, topLine)
        let cursor = clampNormalCursor(owned, min(ls + sel.blockLeft, max(le, min(ls + sel.blockLeft, len))))
        return VisualOutcome(text: charsToString(owned), cursor: cursor,
                             content: content, enterInsert: op == .change, changed: changed)
    case .indentRight, .indentLeft:
        let sw = max(1, shiftwidth)
        for seg in sel.ranges.reversed() {
            let ls = lineStart(owned, seg.lowerBound)
            let at = ls + sel.blockLeft
            let ce = lineEndContent(owned, seg.lowerBound)
            if at > ce && !sel.ranges.isEmpty && !sel.toEol { continue }
            if op == .indentRight {
                let insertAt = min(at, ce)
                owned.insert(contentsOf: Array(repeating: " ", count: sw), at: min(insertAt, owned.count))
                changed = true
            } else {
                var cols = 0
                var end = min(at, ce)
                while end < ce && cols < sw {
                    if owned[end] == " " {
                        cols += 1
                        end += 1
                    } else if owned[end] == "\t" {
                        cols += sw
                        end += 1
                    } else { break }
                }
                if end > min(at, ce) {
                    owned.removeSubrange(min(at, ce)..<end)
                    changed = true
                }
            }
        }
        let cursor = clampNormalCursor(owned, sel.ranges[0].lowerBound)
        return VisualOutcome(text: charsToString(owned), cursor: cursor,
                             content: nil, enterInsert: false, changed: changed)
    case .lowercase, .uppercase, .toggleCase:
        for seg in sel.ranges {
            let len = owned.count
            let s = min(seg.lowerBound, len)
            let e = min(max(s, seg.upperBound), len)
            if s < e {
                for i in s..<e { owned[i] = mapCase(owned[i], op) }
                changed = true
            }
        }
        let cursor = clampNormalCursor(owned, sel.ranges[0].lowerBound)
        return VisualOutcome(text: charsToString(owned), cursor: cursor,
                             content: nil, enterInsert: false, changed: changed)
    case .format, .equal:
        return VisualOutcome(text: charsToString(chars), cursor: sel.ranges[0].lowerBound,
                             content: nil, enterInsert: false, changed: false)
    }
}
