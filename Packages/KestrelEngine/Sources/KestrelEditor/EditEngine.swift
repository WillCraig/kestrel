// Ported from core/crates/editor/src/edit.rs
import Foundation
import KestrelBuffer

/// One primitive replacement: substitute `text` for the chars in `range`.
public struct Edit: Equatable, Hashable, Sendable {
    public var range: Range<Int>
    public var text: String
    public init(range: Range<Int>, text: String) {
        self.range = range
        self.text = text
    }
    public var insertedChars: Int { text.unicodeScalars.count }
    public var removedChars: Int {
        let (diff, overflow) = range.upperBound.subtractingReportingOverflow(range.lowerBound)
        if overflow { return range.upperBound > range.lowerBound ? Int.max : 0 }
        return max(0, diff)
    }
}

public struct Transaction: Equatable, Sendable, UndoableEdit {
    public internal(set) var edits: [Edit]
    public internal(set) var inverseEdits: [Edit]
    public internal(set) var selectionsBefore: SelectionSet
    public internal(set) var selectionsAfter: SelectionSet
    public var isEmpty: Bool { edits.isEmpty }
    public var inverse: Transaction {
        Transaction(
            edits: inverseEdits, inverseEdits: edits,
            selectionsBefore: selectionsAfter, selectionsAfter: selectionsBefore)
    }
    public func inverted() -> Transaction { inverse }
    public func apply(_ buffer: inout Buffer) {
        EditEngine.applyEdits(&buffer, edits)
    }
    public func applyInverse(_ buffer: inout Buffer) {
        EditEngine.applyEdits(&buffer, inverseEdits)
    }
}

public struct EditOutcome: Equatable, Sendable {
    public var selections: SelectionSet
    public var transaction: Transaction
}

public enum EditError: Error, Equatable {
    case selectionOutOfBounds(offset: Int, lenChars: Int)
}

public struct NewlineContext {
    public let buffer: Buffer
    public let offset: Int
    public let line: String
    public let lineIndent: String
    public let column: Int
}

public struct DiffHunk: Equatable {
    public var old: Range<Int>
    public var new: Range<Int>
    public init(old: Range<Int>, new: Range<Int>) {
        self.old = old
        self.new = new
    }
}

/// Minimal hunk-level byte diff (separated hunks, char-aligned UTF-8 offsets).
public func diffHunks(_ old: String, _ new: String) -> [DiffHunk] {
    if old == new { return [] }
    let oldBytes = Array(old.utf8)
    let newBytes = Array(new.utf8)
    let limit = min(oldBytes.count, newBytes.count)
    var prefix = 0
    while prefix < limit && oldBytes[prefix] == newBytes[prefix] { prefix += 1 }
    func isCharBoundary(_ bytes: [UInt8], _ idx: Int) -> Bool {
        idx == 0 || idx == bytes.count || (bytes[idx] & 0xC0) != 0x80
    }
    while prefix > 0 && !(isCharBoundary(oldBytes, prefix) && isCharBoundary(newBytes, prefix)) {
        prefix -= 1
    }
    let maxSuffix = min(oldBytes.count - prefix, newBytes.count - prefix)
    var suffix = 0
    while suffix < maxSuffix
        && oldBytes[oldBytes.count - 1 - suffix] == newBytes[newBytes.count - 1 - suffix]
    {
        suffix += 1
    }
    while suffix > 0
        && !(isCharBoundary(oldBytes, oldBytes.count - suffix)
            && isCharBoundary(newBytes, newBytes.count - suffix))
    {
        suffix -= 1
    }
    let oldEnd = oldBytes.count - suffix
    let newEnd = newBytes.count - suffix
    if prefix == oldEnd || prefix == newEnd {
        return [DiffHunk(old: prefix..<oldEnd, new: prefix..<newEnd)]
    }
    // Diff the differing middle by scalar tokens using a simple Myers LCS.
    let oldMid = Array(String(decoding: oldBytes[prefix..<oldEnd], as: UTF8.self).unicodeScalars)
    let newMid = Array(String(decoding: newBytes[prefix..<newEnd], as: UTF8.self).unicodeScalars)
    let oldOffsets = charByteOffsets(oldMid, base: prefix)
    let newOffsets = charByteOffsets(newMid, base: prefix)
    let n = oldMid.count
    let m = newMid.count
    var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
    if n > 0 && m > 0 {
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] =
                    oldMid[i] == newMid[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
    }
    var ops: [(Int, Int, Int, Int)] = []  // oldStart, oldEnd, newStart, newEnd (char indices)
    var i = 0
    var j = 0
    var cur: (Int, Int, Int, Int)?
    while i < n || j < m {
        if i < n && j < m && oldMid[i] == newMid[j] {
            if let c = cur {
                ops.append(c)
                cur = nil
            }
            i += 1
            j += 1
        } else if j < m && (i == n || dp[i][j + 1] >= dp[i + 1][j]) {
            if cur == nil { cur = (i, i, j, j) }
            j += 1
            cur!.3 = j
        } else {
            if cur == nil { cur = (i, i, j, j) }
            i += 1
            cur!.1 = i
        }
    }
    if let c = cur { ops.append(c) }
    var hunks: [DiffHunk] = []
    for (os, oe, ns, ne) in ops {
        let h = DiffHunk(old: oldOffsets[os]..<oldOffsets[oe], new: newOffsets[ns]..<newOffsets[ne])
        if var last = hunks.last, last.old.upperBound == h.old.lowerBound,
            last.new.upperBound == h.new.lowerBound
        {
            last.old = last.old.lowerBound..<h.old.upperBound
            last.new = last.new.lowerBound..<h.new.upperBound
            hunks[hunks.count - 1] = last
        } else {
            hunks.append(h)
        }
    }
    return hunks
}

private func charByteOffsets(_ scalars: [Unicode.Scalar], base: Int) -> [Int] {
    var out = [base]
    var off = base
    for sc in scalars {
        off += sc.utf8.count
        out.append(off)
    }
    return out
}

public enum EditEngine {
    struct Planned {
        var range: Range<Int>
        var replacement: String
        var cursorAfter: Int
    }

    static func applyEdits(_ buffer: inout Buffer, _ edits: [Edit]) {
        for edit in edits.reversed() {
            buffer.replace(edit.range, with: edit.text)
        }
    }

    static func normalize(_ selections: SelectionSet) -> [Selection] {
        var sorted = selections.selections
        sorted.sort { a, b in
            if a.start != b.start { return a.start < b.start }
            return a.end < b.end
        }
        var merged: [Selection] = []
        for s in sorted {
            if let last = merged.last, s.start <= last.end {
                let end = max(last.end, s.end)
                merged[merged.count - 1] = Selection(anchor: last.start, head: end)
            } else {
                merged.append(s)
            }
        }
        return merged
    }

    static func validate(_ buffer: Buffer, _ selections: [Selection]) throws {
        let len = buffer.lenChars
        for s in selections where s.end > len {
            throw EditError.selectionOutOfBounds(offset: s.end, lenChars: len)
        }
    }

    static func prepare(_ buffer: Buffer, _ selections: SelectionSet) throws -> [Selection] {
        let normalized = normalize(selections)
        try validate(buffer, normalized)
        return normalized
    }

    static func execute(_ buffer: inout Buffer, _ before: [Selection], _ planned: [Planned])
        -> EditOutcome
    {
        var edits: [Edit] = []
        var inverse: [Edit] = []
        var cursors: [Selection] = []
        var shift = 0
        for plan in planned {
            let deletedLen = plan.range.upperBound - plan.range.lowerBound
            let insertedLen = plan.replacement.unicodeScalars.count
            if deletedLen > 0 || insertedLen > 0 {
                let deleted = deletedLen > 0 ? buffer.slice(plan.range) : ""
                let start = plan.range.lowerBound + shift
                inverse.append(Edit(range: start..<(start + insertedLen), text: deleted))
                edits.append(Edit(range: plan.range, text: plan.replacement))
            }
            let at = plan.range.lowerBound + shift + plan.cursorAfter
            cursors.append(.cursor(at))
            shift += insertedLen - deletedLen
        }
        applyEdits(&buffer, edits)
        var after: [Selection] = []
        for c in cursors {
            if let last = after.last, c.start <= last.end { continue }
            after.append(c)
        }
        let beforeSet = SelectionSet(before)
        let afterSet = SelectionSet(after)
        return EditOutcome(
            selections: afterSet,
            transaction: Transaction(
                edits: edits, inverseEdits: inverse, selectionsBefore: beforeSet,
                selectionsAfter: afterSet))
    }

    public static func replaceRange(
        _ buffer: inout Buffer, range: Range<Int>, text: String,
        before: SelectionSet, after: SelectionSet
    ) throws -> EditOutcome {
        if range.lowerBound > range.upperBound {
            throw EditError.selectionOutOfBounds(
                offset: range.lowerBound, lenChars: buffer.lenChars)
        }
        var outcome = try replaceRanges(
            &buffer, ranges: [range], texts: [text],
            before: [Selection(anchor: range.lowerBound, head: range.upperBound)])
        outcome.transaction.selectionsBefore = before
        outcome.transaction.selectionsAfter = after
        outcome.selections = after
        return outcome
    }

    public static func replaceHunks(
        _ buffer: inout Buffer, hunks: [Edit],
        before: SelectionSet, after: SelectionSet
    ) throws -> EditOutcome {
        let len = buffer.lenChars
        var prevEnd = 0
        for h in hunks {
            if h.range.lowerBound > h.range.upperBound || h.range.upperBound > len
                || h.range.lowerBound < prevEnd
            {
                throw EditError.selectionOutOfBounds(
                    offset: h.range.lowerBound > h.range.upperBound
                        ? h.range.lowerBound : max(h.range.upperBound, h.range.lowerBound),
                    lenChars: len)
            }
            prevEnd = h.range.upperBound
        }
        var edits: [Edit] = []
        var inverse: [Edit] = []
        var shift = 0
        for h in hunks {
            let deletedLen = h.removedChars
            let insertedLen = h.insertedChars
            if deletedLen == 0 && insertedLen == 0 { continue }
            let deleted = deletedLen > 0 ? buffer.slice(h.range) : ""
            let start = h.range.lowerBound + shift
            inverse.append(Edit(range: start..<(start + insertedLen), text: deleted))
            edits.append(h)
            shift += insertedLen - deletedLen
        }
        applyEdits(&buffer, edits)
        return EditOutcome(
            selections: after,
            transaction: Transaction(
                edits: edits, inverseEdits: inverse, selectionsBefore: before,
                selectionsAfter: after))
    }

    static func replaceRanges(
        _ buffer: inout Buffer, ranges: [Range<Int>], texts: [String],
        before: [Selection]
    ) throws -> EditOutcome {
        let len = buffer.lenChars
        for r in ranges where r.lowerBound < 0 || r.upperBound > len {
            throw EditError.selectionOutOfBounds(
                offset: r.lowerBound < 0 ? r.lowerBound : r.upperBound,
                lenChars: len)
        }
        if ranges.count != texts.count {
            throw EditError.selectionOutOfBounds(
                offset: ranges.last?.upperBound ?? 0, lenChars: len)
        }
        let planned = zip(ranges, texts).map { r, t in
            Planned(range: r, replacement: t, cursorAfter: t.unicodeScalars.count)
        }
        return execute(&buffer, before, planned)
    }

    public static func insertText(
        _ buffer: inout Buffer, selections: SelectionSet,
        text: String
    ) throws -> EditOutcome {
        let normalized = try prepare(buffer, selections)
        let count = text.unicodeScalars.count
        let planned = normalized.map { sel in
            Planned(range: sel.start..<sel.end, replacement: text, cursorAfter: count)
        }
        return execute(&buffer, normalized, planned)
    }

    private static func pasteLines(_ clipboard: String) -> [String] {
        // Scan Unicode scalars (not Characters): Swift treats CRLF as one
        // grapheme cluster, so Character matching misses a standalone \n
        // after \r and a lone \r terminator. Mirrors edit.rs paste_lines.
        var lines: [String] = []
        var cur = ""
        let scalars = Array(clipboard.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == "\r" {
                if i + 1 < scalars.count && scalars[i + 1] == "\n" { i += 1 }
                lines.append(cur)
                cur = ""
            } else if c == "\n" {
                lines.append(cur)
                cur = ""
            } else {
                cur.unicodeScalars.append(c)
            }
            i += 1
        }
        if !cur.isEmpty { lines.append(cur) }
        return lines
    }

    public static func paste(
        _ buffer: inout Buffer, selections: SelectionSet,
        clipboard: String
    ) throws -> EditOutcome {
        let normalized = try prepare(buffer, selections)
        let lines = pasteLines(clipboard)
        let distribute = normalized.count > 1 && lines.count == normalized.count
        let planned = normalized.enumerated().map { i, sel -> Planned in
            let text = distribute ? lines[i] : clipboard
            return Planned(
                range: sel.start..<sel.end, replacement: text,
                cursorAfter: text.unicodeScalars.count)
        }
        return execute(&buffer, normalized, planned)
    }

    private static func graphemeWindow(_ buffer: Buffer, _ pos: Int) -> (Int, String) {
        let lineIdx = buffer.lineOfChar(pos)
        let windowStart = buffer.lineStartChar(max(0, lineIdx - 1))
        let windowEnd = buffer.lineRangeChar(lineIdx).upperBound
        return (windowStart, buffer.slice(windowStart..<windowEnd))
    }

    static func nextGrapheme(_ text: String, _ pos: Int) -> Int {
        if text.utf8.allSatisfy({ $0 < 128 }) {
            let bytes = Array(text.utf8)
            let p = min(max(pos, 0), bytes.count)
            if p == bytes.count { return p }
            if bytes[p] == 0x0D && p + 1 < bytes.count && bytes[p + 1] == 0x0A { return p + 2 }
            return p + 1
        }
        let scalars = Array(text.unicodeScalars)
        let p = min(max(pos, 0), scalars.count)
        if p == scalars.count { return p }
        _ = scalars
        var scalarIndex = 0
        for c in text {
            let n = c.unicodeScalars.count
            if scalarIndex == p { return min(scalars.count, scalarIndex + n) }
            if scalarIndex > p { return scalarIndex }
            scalarIndex += n
        }
        return scalars.count
    }

    static func prevGrapheme(_ text: String, _ pos: Int) -> Int {
        if text.utf8.allSatisfy({ $0 < 128 }) {
            let bytes = Array(text.utf8)
            let p = min(max(pos, 0), bytes.count)
            if p == 0 { return 0 }
            if bytes[p - 1] == 0x0A && p >= 2 && bytes[p - 2] == 0x0D { return p - 2 }
            return p - 1
        }
        let scalars = Array(text.unicodeScalars)
        let p = min(max(pos, 0), scalars.count)
        if p == 0 { return 0 }
        var scalarIndex = 0
        for c in text {
            let n = c.unicodeScalars.count
            let next = scalarIndex + n
            if p > scalarIndex && p <= next {
                if p == next { return scalarIndex }
                return scalarIndex
            }
            if scalarIndex > p { return scalarIndex }
            scalarIndex = next
        }
        return 0
    }

    private static func clampOverlapping(_ planned: inout [Planned]) {
        var prevEnd = 0
        for i in planned.indices {
            if planned[i].range.lowerBound < prevEnd {
                planned[i].range = prevEnd..<planned[i].range.upperBound
            }
            prevEnd = planned[i].range.upperBound
        }
    }

    public static func backspace(_ buffer: inout Buffer, selections: SelectionSet) throws
        -> EditOutcome
    {
        let normalized = try prepare(buffer, selections)
        var planned = normalized.map { sel -> Planned in
            var range: Range<Int>
            if sel.start < sel.end {
                range = sel.start..<sel.end
            } else if sel.start > 0 {
                let (windowStart, window) = graphemeWindow(buffer, sel.start)
                let boundary = prevGrapheme(window, sel.start - windowStart)
                range = (windowStart + boundary)..<sel.start
            } else {
                range = sel.start..<sel.start
            }
            return Planned(range: range, replacement: "", cursorAfter: 0)
        }
        clampOverlapping(&planned)
        return execute(&buffer, normalized, planned)
    }

    public static func deleteForward(_ buffer: inout Buffer, selections: SelectionSet) throws
        -> EditOutcome
    {
        let len = buffer.lenChars
        let normalized = try prepare(buffer, selections)
        var planned = normalized.map { sel -> Planned in
            var range: Range<Int>
            if sel.start < sel.end {
                range = sel.start..<sel.end
            } else if sel.start < len {
                let (windowStart, window) = graphemeWindow(buffer, sel.start)
                let boundary = nextGrapheme(window, sel.start - windowStart)
                range = sel.start..<(windowStart + boundary)
            } else {
                range = sel.start..<sel.start
            }
            return Planned(range: range, replacement: "", cursorAfter: 0)
        }
        clampOverlapping(&planned)
        return execute(&buffer, normalized, planned)
    }

    public static func insertNewline(_ buffer: inout Buffer, selections: SelectionSet) throws
        -> EditOutcome
    {
        try insertNewline(buffer: &buffer, selections: selections) { $0.lineIndent }
    }

    public static func insertNewline(
        buffer: inout Buffer, selections: SelectionSet,
        indentHook: (NewlineContext) -> String
    ) throws -> EditOutcome {
        let normalized = try prepare(buffer, selections)
        var planned: [Planned] = []
        for sel in normalized {
            let offset = sel.start
            let lineIdx = buffer.lineOfChar(offset)
            let lineStart = buffer.lineStartChar(lineIdx)
            let rawLine = buffer.line(lineIdx)
            let rawScalars = Array(rawLine.unicodeScalars)
            let hasCRLF =
                rawScalars.count >= 2
                && rawScalars[rawScalars.count - 2] == "\r"
                && rawScalars[rawScalars.count - 1] == "\n"
            let hasLF = rawScalars.last == "\n"
            let hasCR = rawScalars.last == "\r"
            // Strip the terminator scalar-by-scalar: Swift String.hasSuffix
            // matches extended grapheme clusters, where CRLF is one cluster
            // and does not match "\n" or "\r".
            var line = rawLine
            if hasLF { line.unicodeScalars.removeLast() }
            if hasCR || (hasCRLF && line.unicodeScalars.last == "\r") {
                if line.unicodeScalars.last == "\r" { line.unicodeScalars.removeLast() }
            }
            let indent = String(line.prefix { $0 == " " || $0 == "\t" })
            let ctx = NewlineContext(
                buffer: buffer, offset: offset, line: line,
                lineIndent: indent, column: offset - lineStart)
            let hookIndent = indentHook(ctx)
            let newline: String
            if hasCRLF {
                newline = "\r\n"
            } else if hasLF {
                newline = "\n"
            } else if hasCR {
                newline = "\r"
            } else {
                newline = buffer.lineEnding.newlineString
            }
            let replacement = newline + hookIndent
            planned.append(
                Planned(
                    range: sel.start..<sel.end, replacement: replacement,
                    cursorAfter: replacement.unicodeScalars.count))
        }
        return execute(&buffer, normalized, planned)
    }
}
