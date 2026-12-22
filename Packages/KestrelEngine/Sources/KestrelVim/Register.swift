// Port of core/crates/vim/src/register.rs.
import Foundation

public enum RegisterKind: Equatable, Sendable {
    case charwise
    case linewise
    case blockwise(width: Int)
}

public struct RegisterContent: Equatable, Sendable {
    public var text: String
    public var kind: RegisterKind

    public init(text: String, kind: RegisterKind) {
        self.text = text
        self.kind = kind
    }

    public static func charwise(_ text: String) -> RegisterContent {
        RegisterContent(text: text, kind: .charwise)
    }

    public static func linewise(_ text: String) -> RegisterContent {
        RegisterContent(text: text, kind: .linewise)
    }

    public static func blockwise(rows: [String], width: Int) -> RegisterContent {
        RegisterContent(text: rows.joined(separator: "\n"), kind: .blockwise(width: width))
    }

    public func rows() -> [String] {
        if text.isEmpty && kind != .charwise { return [""] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    public func isLarge() -> Bool {
        kind != .charwise || text.contains("\n")
    }
}

public enum RegisterName: Equatable, Hashable, Sendable {
    case unnamed
    case named(Character)
    case append(Character)
    case yank0
    case numbered(Int)
    case smallDelete
    case plus
    case star
    case blackHole
    case search
    case currentFile
    case insertText

    public static func fromChar(_ c: Unicode.Scalar) -> RegisterName? {
        switch c {
        case "\"": return .unnamed
        case "0": return .yank0
        case "1"..."9":
            if let n = Int(String(c)) { return .numbered(n) }
            return nil
        case "-": return .smallDelete
        case "+": return .plus
        case "*": return .star
        case "_": return .blackHole
        case "/": return .search
        case "%": return .currentFile
        case ".": return .insertText
        default:
            if c.value >= 97 && c.value <= 122 {
                return .named(Character(String(c)))
            }
            if c.value >= 65 && c.value <= 90 {
                let lower = String(c).lowercased().unicodeScalars.first ?? c
                return .append(Character(String(lower)))
            }
            return nil
        }
    }

}

public enum RegisterAction: Equatable, Sendable {
    case yank
    case delete
    case change
}

public protocol VimClipboard: AnyObject {
    func setText(_ content: RegisterContent)
    func getText() -> RegisterContent?
}

public final class InMemoryClipboard: VimClipboard {
    public var content: RegisterContent?
    public init() {}
    public func setText(_ content: RegisterContent) { self.content = content }
    public func getText() -> RegisterContent? { content }
    public func seed(_ content: RegisterContent) { self.content = content }
}

public struct Registers: Equatable {
    private var named: [RegisterContent?] = Array(repeating: nil, count: 26)
    private var yank0: RegisterContent?
    private var numbered: [RegisterContent?] = []
    private var small: RegisterContent?
    private var unnamed: RegisterContent?
    private var insertText: RegisterContent?
    private var search = ""
    private var filename = ""
    private var unnamedplus = false
    public var clipboard: VimClipboard = InMemoryClipboard()
    private var clipboardID = UUID()

    public init() {}

    public static func == (a: Registers, b: Registers) -> Bool {
        a.named == b.named && a.yank0 == b.yank0 && a.numbered == b.numbered
            && a.small == b.small && a.unnamed == b.unnamed
            && a.insertText == b.insertText && a.search == b.search
            && a.filename == b.filename && a.unnamedplus == b.unnamedplus
    }

    public mutating func setUnnamedplus(_ on: Bool) { unnamedplus = on }
    public func isUnnamedplus() -> Bool { unnamedplus }
    public mutating func setFilename(_ name: String) { filename = name }
    public func searchText() -> String { search }
    public mutating func setSearchText(_ pattern: String) { search = pattern }

    public mutating func setInsertText(_ text: String) {
        insertText = text.isEmpty ? nil : .charwise(text)
    }

    private mutating func mirrorUnnamed(_ content: RegisterContent) {
        unnamed = content
        if unnamedplus { clipboard.setText(content) }
    }

    static func appendContent(_ old: RegisterContent, _ new: RegisterContent) -> RegisterContent {
        if old.kind == .charwise && new.kind == .charwise {
            return .charwise(old.text + new.text)
        }
        var text = old.text
        if !text.isEmpty || !old.text.isEmpty { text += "\n" }
        text += new.text
        return .linewise(text)
    }

    public mutating func store(_ name: RegisterName, _ content: RegisterContent,
                               _ action: RegisterAction, _ large: Bool) {
        switch name {
        case .blackHole, .search, .currentFile, .insertText:
            return
        case .plus, .star:
            clipboard.setText(content)
            unnamed = content
            if action == .yank { yank0 = content }
        case .named(let c):
            if let i = letterIndex(c) { named[i] = content }
            mirrorUnnamed(content)
        case .append(let c):
            if let i = letterIndex(c) {
                let merged: RegisterContent
                if let old = named[i] {
                    merged = Registers.appendContent(old, content)
                } else {
                    merged = content
                }
                named[i] = merged
                mirrorUnnamed(merged)
            }
        case .yank0:
            yank0 = content
            mirrorUnnamed(content)
        case .numbered(let n):
            let idx = max(1, min(9, n)) - 1
            while numbered.count < 9 { numbered.append(nil) }
            numbered[idx] = content
            mirrorUnnamed(content)
        case .smallDelete:
            small = content
            mirrorUnnamed(content)
        case .unnamed:
            mirrorUnnamed(content)
            switch action {
            case .yank: yank0 = content
            case .delete, .change:
                if large { shiftNumbered(content) } else { small = content }
            }
        }
    }

    private mutating func shiftNumbered(_ content: RegisterContent) {
        while numbered.count < 9 { numbered.append(nil) }
        for i in stride(from: 8, through: 1, by: -1) {
            numbered[i] = numbered[i - 1]
        }
        numbered[0] = content
    }

    public func get(_ name: RegisterName) -> RegisterContent? {
        switch name {
        case .unnamed:
            if unnamedplus {
                return clipboard.getText() ?? unnamed
            }
            return unnamed
        case .named(let c):
            return letterIndex(c).flatMap { named[$0] }
        case .append(let c):
            return letterIndex(c).flatMap { named[$0] }
        case .yank0:
            return yank0
        case .numbered(let n):
            let idx = max(1, min(9, n)) - 1
            return idx < numbered.count ? numbered[idx] : nil
        case .smallDelete:
            return small
        case .plus, .star:
            return clipboard.getText() ?? (unnamedplus ? unnamed : nil)
        case .blackHole:
            return nil
        case .search:
            return .charwise(search)
        case .currentFile:
            return .charwise(filename)
        case .insertText:
            return insertText
        }
    }
}

func letterIndex(_ c: Character) -> Int? {
    guard let s = c.unicodeScalars.first else { return nil }
    let lower = c.lowercased().unicodeScalars.first ?? s
    if lower.value >= 97 && lower.value <= 122 {
        return Int(lower.value - 97)
    }
    return nil
}

public func splice(_ chars: inout VChars, _ range: Range<Int>, _ replacement: VChars) {
    let s = min(max(0, range.lowerBound), chars.count)
    let e = min(max(s, range.upperBound), chars.count)
    chars.replaceSubrange(s..<e, with: replacement)
}

/// Applies a `p` (`after == true`) or `P` put at `cursor`, repeated
/// `count` times. Returns new text (as scalars) and cursor.
public func applyPut(_ chars: VChars, _ cursor: Int, _ content: RegisterContent,
                     after: Bool, count: Int) -> (VChars, Int) {
    if content.text.isEmpty && content.kind != .linewise {
        return (chars, cursor)
    }
    let count = max(1, count)
    switch content.kind {
    case .charwise:
        let repeated = String(repeating: content.text, count: min(count, 1_000_000))
        let repeatedChars = toChars(repeated)
        let len = chars.count
        let insertAt: Int
        if after {
            insertAt = len == 0 ? 0 : min(cursor, len - 1) + 1
        } else {
            insertAt = min(cursor, len)
        }
        var out = chars
        out.insert(contentsOf: repeatedChars, at: insertAt)
        let end = insertAt + repeatedChars.count
        let newCursor = repeatedChars.isEmpty ? cursor : end - 1
        return (out, newCursor)
    case .linewise:
        let ranges = lineRanges(chars)
        let curLine = lineOf(chars, cursor)
        let li = min(curLine, ranges.count - 1)
        let (curLs, curLe) = ranges[li]
        var block = ""
        let rows = content.rows()
        for _ in 0..<min(count, 100_000) {
            for row in rows { block += row + "\n" }
        }
        if block.isEmpty { block = "\n" }
        let len = chars.count
        let insertAt: Int
        if after {
            insertAt = curLe + (charAt(chars, curLe) == "\n" ? 1 : 0)
        } else {
            insertAt = curLs
        }
        let eofAppend = after && insertAt == len && !chars.isEmpty && chars[len - 1] != "\n"
        var insertion = ""
        if eofAppend { insertion += "\n" }
        insertion += block
        if eofAppend && insertion.hasSuffix("\n") {
            insertion.removeLast()
        }
        var out = chars
        out.insert(contentsOf: toChars(insertion), at: min(insertAt, out.count))
        let start = min(after ? curLe + 1 : curLs, out.count)
        let line = lineRangeByIndex(out, lineOf(out, start))
        let newCursor = firstNonblank(out, line)
        return (out, newCursor)
    case .blockwise(let width):
        _ = width
        let col = colOf(chars, cursor)
        let startLine = lineOf(chars, cursor)
        var out = chars
        for (i, row) in content.rows().enumerated() {
            let li = startLine + i
            if li > lineOf(out, out.count) { break }
            var (ls, le) = lineRangeByIndex(out, li)
            while le - ls < col {
                out.insert(" ", at: le)
                le += 1
            }
            let repeated = String(repeating: row, count: min(count, 100_000))
            out.insert(contentsOf: toChars(repeated), at: min(ls + col, out.count))
        }
        return (out, clampNormalCursor(out, cursor))
    }
}
