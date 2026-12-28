// Blob-backed styled grid: state lives in Blood (KestrelTerminalBlood); this
// Swift facade preserves the public KestrelTerminal.Grid API for callers/tests.
import Foundation
import KestrelTerminalBlood

public struct Grid {
    internal var blob: [UInt64] = []

    public init(cols: Int, rows: Int, scrollbackLimit: Int) {
        let c = UInt64(max(cols, 1))
        let r = UInt64(max(rows, 1))
        let l = UInt64(max(scrollbackLimit, 0))
        var capacity: UInt64 = 1024
        while true {
            var b = [UInt64](repeating: 0, count: Int(capacity))
            let needed = b.withUnsafeMutableBufferPointer { bp in
                kestrel_terminal_init(bp.baseAddress, bp.count, c, r, l).needed
            }
            if needed == 0 {
                blob = b
                break
            }
            capacity = needed
        }
    }

    public static func withDefaults(cols: Int, rows: Int) -> Grid {
        Grid(cols: cols, rows: rows, scrollbackLimit: DEFAULT_SCROLLBACK_LIMIT)
    }

    // MARK: - Meta / properties

    private func meta(_ index: Int) -> UInt64 {
        var words = [UInt64](repeating: 0, count: 12)
        blob.withUnsafeBufferPointer { bp in
            words.withUnsafeMutableBufferPointer { out in
                kestrel_terminal_meta(bp.baseAddress, bp.count, out.baseAddress, out.count)
            }
        }
        return words[index]
    }

    public var cols: Int { Int(meta(0)) }
    public var rows: Int { Int(meta(1)) }
    public var scrollbackLen: Int { Int(meta(2)) }
    public var cursor: CursorPos { CursorPos(col: Int(meta(3)), row: Int(meta(4))) }
    public var cursorVisible: Bool { meta(5) != 0 }
    public var inAltScreen: Bool { meta(6) != 0 }
    public var scrollbackLimit: Int {
        get { Int(meta(7)) }
        set { setScrollbackLimit(newValue) }
    }
    public var pen: Style {
        decodeStyle(fg: meta(8), bg: meta(9), ul: meta(10), flags: meta(11))
    }

    // MARK: - Mutating operations

    private mutating func grow(to needed: UInt64) {
        if blob.count < Int(needed) {
            blob.append(contentsOf: [UInt64](repeating: 0, count: Int(needed) - blob.count))
        }
    }

    public mutating func feed(_ bytes: [UInt8]) {
        if bytes.isEmpty { return }
        var off = 0
        while off < bytes.count {
            let res: kestrel_terminal_TermResult = blob.withUnsafeMutableBufferPointer { bp in
                bytes.withUnsafeBufferPointer { ip in
                    kestrel_terminal_feed(
                        bp.baseAddress, bp.count,
                        ip.baseAddress!.advanced(by: off), bytes.count - off)
                }
            }
            off += Int(res.consumed)
            if res.needed > UInt64(blob.count) {
                grow(to: res.needed)
                continue
            }
            if res.consumed == 0 { break }
        }
    }

    public mutating func resize(cols newColsRaw: Int, rows newRowsRaw: Int) {
        let c = UInt64(max(newColsRaw, 1))
        let r = UInt64(max(newRowsRaw, 1))
        while true {
            let res: kestrel_terminal_TermResult = blob.withUnsafeMutableBufferPointer { bp in
                kestrel_terminal_resize(bp.baseAddress, bp.count, c, r)
            }
            if res.needed == 0 { return }
            if res.needed > UInt64(blob.count) {
                grow(to: res.needed)
                continue
            }
            return
        }
    }

    public mutating func reset() {
        _ = blob.withUnsafeMutableBufferPointer { bp in
            kestrel_terminal_reset(bp.baseAddress, bp.count, 1)
        }
    }

    public mutating func setCursor(col: Int, row: Int) {
        _ = blob.withUnsafeMutableBufferPointer { bp in
            kestrel_terminal_set_cursor(
                bp.baseAddress, bp.count,
                UInt64(max(col, 0)), UInt64(max(row, 0)))
        }
    }

    public mutating func setPen(_ style: Style) {
        let words = encodeStyle(style)
        _ = blob.withUnsafeMutableBufferPointer { bp in
            kestrel_terminal_set_pen(bp.baseAddress, bp.count, words.0, words.1, words.2, words.3)
        }
    }

    public mutating func setScrollbackLimit(_ limit: Int) {
        _ = blob.withUnsafeMutableBufferPointer { bp in
            kestrel_terminal_set_scrollback_limit(bp.baseAddress, bp.count, UInt64(max(limit, 0)))
        }
    }

    // MARK: - Row / cell reads

    private func rowWords(kind: UInt64, index: Int) -> [UInt64]? {
        if index < 0 { return nil }
        let count = 1 + cols * 5
        var out = [UInt64](repeating: 0, count: count)
        let ok = blob.withUnsafeBufferPointer { bp in
            out.withUnsafeMutableBufferPointer { op in
                kestrel_terminal_row_words(
                    bp.baseAddress, bp.count, kind, UInt64(index), op.baseAddress, op.count)
            }
        }
        return ok == 0 ? nil : out
    }

    private func decodeRow(_ words: [UInt64]) -> Row {
        let wrapped = words[0] != 0
        let c = (words.count - 1) / 5
        var cells: [Cell] = []
        cells.reserveCapacity(c)
        for i in 0..<c {
            let o = 1 + i * 5
            let scalarValue = words[o]
            let scalar = Unicode.Scalar(UInt32(truncatingIfNeeded: scalarValue)) ?? "\u{FFFD}"
            let style = decodeStyle(
                fg: words[o + 1], bg: words[o + 2], ul: words[o + 3], flags: words[o + 4])
            cells.append(Cell(ch: scalar, style: style))
        }
        return Row(cells: cells, wrapped: wrapped)
    }

    public func screenRow(_ row: Int) -> Row? {
        guard row >= 0, row < rows, let words = rowWords(kind: 1, index: row) else { return nil }
        return decodeRow(words)
    }

    public func scrollbackRow(_ idx: Int) -> Row? {
        guard idx >= 0, idx < scrollbackLen, let words = rowWords(kind: 0, index: idx) else {
            return nil
        }
        return decodeRow(words)
    }

    public func cellAt(col: Int, row: Int) -> Cell? {
        screenRow(row)?.cellAt(col)
    }

    public var plainText: String {
        var out = String()
        var prevWrapped = false
        var seenAny = false
        let sb = scrollbackLen
        let total = sb + rows
        for r in 0..<total {
            let row = r < sb ? scrollbackRow(r) : screenRow(r - sb)
            guard let row else { continue }
            if seenAny && !prevWrapped { out.append("\n") }
            out.append(row.text)
            prevWrapped = row.isWrapped
            seenAny = true
        }
        while out.hasSuffix("\n") { out.removeLast() }
        return out
    }

    public func toPlainText() -> String { plainText }

    public func screenRowLinks(_ row: Int) -> [FileLink] {
        guard let r = screenRow(row) else { return [] }
        return detectLinksInRow(r)
    }

    public func scrollbackRowLinks(_ idx: Int) -> [FileLink] {
        guard let r = scrollbackRow(idx) else { return [] }
        return detectLinksInRow(r)
    }

    public func allLinks() -> [LocatedLink] {
        var out: [LocatedLink] = []
        for i in 0..<scrollbackLen {
            guard let row = scrollbackRow(i) else { continue }
            for link in detectLinksInRow(row) {
                out.append(LocatedLink(location: .scrollback(i), link: link))
            }
        }
        for i in 0..<rows {
            guard let row = screenRow(i) else { continue }
            for link in detectLinksInRow(row) {
                out.append(LocatedLink(location: .screen(i), link: link))
            }
        }
        return out
    }
}

// MARK: - Word encoding

private func decodeColor(_ word: UInt64) -> Color {
    switch word & 3 {
    case 1:
        return .indexed(UInt8((word >> 8) & 255))
    case 2:
        return .rgb(
            UInt8((word >> 8) & 255),
            UInt8((word >> 16) & 255),
            UInt8((word >> 24) & 255))
    default:
        return .default
    }
}

private func encodeColor(_ color: Color) -> UInt64 {
    switch color {
    case .default:
        return 0
    case .indexed(let index):
        return 1 | (UInt64(index) << 8)
    case .rgb(let r, let g, let b):
        return 2 | (UInt64(r) << 8) | (UInt64(g) << 16) | (UInt64(b) << 24)
    }
}

private func decodeUnderline(_ ordinal: UInt64) -> Underline {
    switch ordinal & 7 {
    case 1: return .single
    case 2: return .double
    case 3: return .curly
    case 4: return .dotted
    case 5: return .dashed
    default: return .none
    }
}

private func encodeUnderline(_ underline: Underline) -> UInt64 {
    switch underline {
    case .none: return 0
    case .single: return 1
    case .double: return 2
    case .curly: return 3
    case .dotted: return 4
    case .dashed: return 5
    }
}

private func decodeStyle(fg: UInt64, bg: UInt64, ul: UInt64, flags: UInt64) -> Style {
    Style(
        fg: decodeColor(fg),
        bg: decodeColor(bg),
        bold: flags & 256 != 0,
        dim: flags & 512 != 0,
        italic: flags & 1024 != 0,
        underline: decodeUnderline(flags),
        blink: flags & 2048 != 0,
        reverse: flags & 4096 != 0,
        hidden: flags & 8192 != 0,
        strikethrough: flags & 16384 != 0,
        underlineColor: decodeColor(ul))
}

private func encodeStyle(_ style: Style) -> (UInt64, UInt64, UInt64, UInt64) {
    var flags = encodeUnderline(style.underline)
    if style.bold { flags |= 256 }
    if style.dim { flags |= 512 }
    if style.italic { flags |= 1024 }
    if style.blink { flags |= 2048 }
    if style.reverse { flags |= 4096 }
    if style.hidden { flags |= 8192 }
    if style.strikethrough { flags |= 16384 }
    return (encodeColor(style.fg), encodeColor(style.bg), encodeColor(style.underlineColor), flags)
}
