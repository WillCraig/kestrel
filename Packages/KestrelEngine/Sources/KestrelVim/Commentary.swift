// Port of core/crates/vim/src/commentary.rs.
import Foundation

public struct CommentString: Equatable, Sendable {
    public var prefix: String
    public var suffix: String

    public init(prefix: String, suffix: String) {
        self.prefix = prefix
        self.suffix = suffix
    }

    public static func parse(_ raw: String) -> CommentString {
        if raw.isEmpty { return CommentString(prefix: "", suffix: "") }
        if let r = raw.range(of: "%s") {
            return CommentString(prefix: String(raw[..<r.lowerBound]),
                                 suffix: String(raw[r.upperBound...]))
        }
        return CommentString(prefix: raw + " ", suffix: "")
    }

    public func marker() -> String {
        var s = prefix
        while let last = s.unicodeScalars.last, last == " " || last == "\t" {
            s.unicodeScalars.removeLast()
        }
        return s
    }

    func prefixEndsWithBlank() -> Bool {
        guard let last = prefix.unicodeScalars.last else { return false }
        return last == " " || last == "\t"
    }

    func isActive() -> Bool {
        !marker().isEmpty || !suffix.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

public struct CommentaryOutcome: Equatable, Sendable {
    public var text: String
    public var cursor: Int
    public var changed: Bool
}

private enum LineState { case blank, commented, plain }

private struct CommentEdit {
    var start: Int
    var oldLen: Int
    var text: String
}

private func classifyCommentLine(_ chars: VChars, _ line: (Int, Int), _ cs: CommentString) -> LineState {
    let (ls, le) = line
    if chars[ls..<le].allSatisfy({ $0 == " " || $0 == "\t" }) { return .blank }
    let marker = toChars(cs.marker())
    var i = ls
    while i < le && (chars[i] == " " || chars[i] == "\t") { i += 1 }
    if !marker.isEmpty && le - i >= marker.count && Array(chars[i..<(i + marker.count)]) == marker {
        return .commented
    }
    return .plain
}

private func commentSuffixRemoval(_ cs: CommentString, _ chars: VChars, _ ls: Int, _ le: Int) -> (Int, Int)? {
    let trimmed = cs.suffix.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return nil }
    let needle = toChars(trimmed)
    if le - ls < needle.count || Array(chars[(le - needle.count)..<le]) != needle { return nil }
    var start = le - needle.count
    if let first = cs.suffix.unicodeScalars.first, (first == " " || first == "\t"),
       start > ls && (chars[start - 1] == " " || chars[start - 1] == "\t") {
        start -= 1
    }
    return (start, le)
}

private func mapCommentCursor(_ cursor: Int, _ edits: [CommentEdit]) -> Int {
    var delta = 0
    for edit in edits {
        if cursor <= edit.start { return max(0, cursor + delta) }
        if edit.oldLen > 0 && cursor < edit.start + edit.oldLen {
            return max(0, edit.start + delta)
        }
        delta += edit.text.unicodeScalars.count - edit.oldLen
    }
    return max(0, cursor + delta)
}

public func toggleComment(_ text: String, _ cursorIn: Int, _ firstLine: Int,
                          _ lastLine: Int, _ cs: CommentString) -> CommentaryOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    let cursor = min(max(0, cursorIn), chars.count)
    let unchanged = CommentaryOutcome(text: text, cursor: cursor, changed: false)
    if !cs.isActive() || ranges.isEmpty { return unchanged }
    let first = min(firstLine, ranges.count - 1)
    let last = max(first, min(lastLine, ranges.count - 1))
    let states = (first...last).map { classifyCommentLine(chars, ranges[$0], cs) }
    let anyPlain = states.contains(.plain)
    let anyNonblank = states.contains { $0 != .blank }
    if !anyNonblank { return unchanged }
    var edits: [CommentEdit] = []
    let markerLen = cs.marker().unicodeScalars.count
    for (offset, state) in states.enumerated() {
        let (ls, le) = ranges[first + offset]
        if anyPlain {
            if state != .plain { continue }
            let at = firstNonblank(chars, (ls, le))
            edits.append(CommentEdit(start: at, oldLen: 0, text: cs.prefix))
            if !cs.suffix.isEmpty {
                edits.append(CommentEdit(start: le, oldLen: 0, text: cs.suffix))
            }
        } else {
            if state != .commented { continue }
            var at = ls
            while at < le && (chars[at] == " " || chars[at] == "\t") { at += 1 }
            var removeEnd = at + markerLen
            if cs.prefixEndsWithBlank() && removeEnd < le
                && (chars[removeEnd] == " " || chars[removeEnd] == "\t") {
                removeEnd += 1
            }
            edits.append(CommentEdit(start: at, oldLen: removeEnd - at, text: ""))
            if let span = commentSuffixRemoval(cs, chars, ls, le) {
                edits.append(CommentEdit(start: span.0, oldLen: span.1 - span.0, text: ""))
            }
        }
    }
    if edits.isEmpty { return unchanged }
    edits.sort { $0.start < $1.start }
    let mapped = mapCommentCursor(cursor, edits)
    var out = chars
    for edit in edits.reversed() {
        let s = min(edit.start, out.count)
        let e = min(s + edit.oldLen, out.count)
        out.replaceSubrange(s..<e, with: toChars(edit.text))
    }
    let newCursor = clampNormalCursor(out, mapped)
    return CommentaryOutcome(text: charsToString(out), cursor: newCursor, changed: true)
}
