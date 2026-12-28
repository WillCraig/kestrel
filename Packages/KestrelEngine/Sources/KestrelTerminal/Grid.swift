// Ported from core/crates/terminal/src/grid.rs
// Styled cell grid with capped scrollback and resize reflow.

/// Default scrollback retention, in rows, for `Grid.withDefaults`.
public let DEFAULT_SCROLLBACK_LIMIT = 10_000

/// An RGB colour triple.
public struct RGB: Equatable, Hashable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }
}

/// A terminal colour: the default, an indexed palette entry, or truecolour.
public enum Color: Equatable, Hashable {
    /// Foreground/background inherited from the theme.
    case `default`
    /// Palette index `0...255`.
    case indexed(UInt8)
    /// 24-bit colour from SGR `38;2;r;g;b`.
    case rgb(UInt8, UInt8, UInt8)

    /// Converts an indexed colour to RGB using the conventional xterm palette
    /// (system colours, the 6x6x6 cube, then the grey ramp).
    public static func ansi256ToRGB(_ index: UInt8) -> RGB {
        if index < 16 {
            let system: [(UInt8, UInt8, UInt8)] = [
                (0, 0, 0), (128, 0, 0), (0, 128, 0), (128, 128, 0),
                (0, 0, 128), (128, 0, 128), (0, 128, 128), (192, 192, 192),
                (128, 128, 128), (255, 0, 0), (0, 255, 0), (255, 255, 0),
                (0, 0, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255),
            ]
            let entry = system[Int(index)]
            return RGB(r: entry.0, g: entry.1, b: entry.2)
        }
        if index <= 231 {
            let n = Int(index) - 16
            let levels: [UInt8] = [0, 95, 135, 175, 215, 255]
            return RGB(r: levels[n / 36], g: levels[(n / 6) % 6], b: levels[n % 6])
        }
        let v = UInt8(8 + 10 * Int(index - 232))
        return RGB(r: v, g: v, b: v)
    }

    /// RGB approximation of this colour; `.default` maps to black.
    public func toRGB() -> RGB {
        switch self {
        case .default:
            return RGB(r: 0, g: 0, b: 0)
        case .indexed(let i):
            return Color.ansi256ToRGB(i)
        case .rgb(let r, let g, let b):
            return RGB(r: r, g: g, b: b)
        }
    }

    /// Whether this is the theme-default colour.
    public var isDefault: Bool {
        if case .default = self { return true }
        return false
    }
}

/// Underline rendering style (SGR 4 and its colon sub-styles).
public enum Underline: Equatable, Hashable {
    case none
    case single
    case double
    case curly
    case dotted
    case dashed

    /// Whether any underline is present.
    public var isPresent: Bool {
        self != .none
    }

    internal static func fromCode(_ code: UInt16) -> Underline {
        switch code {
        case 0: return .none
        case 2: return .double
        case 3: return .curly
        case 4: return .dotted
        case 5: return .dashed
        default: return .single
        }
    }
}

/// Per-cell text style: colours plus the SGR attributes build output uses.
public struct Style: Equatable, Hashable {
    public var fg: Color
    public var bg: Color
    public var bold: Bool
    public var dim: Bool
    public var italic: Bool
    public var underline: Underline
    public var blink: Bool
    public var reverse: Bool
    public var hidden: Bool
    public var strikethrough: Bool
    public var underlineColor: Color

    public init(
        fg: Color = .default,
        bg: Color = .default,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Underline = .none,
        blink: Bool = false,
        reverse: Bool = false,
        hidden: Bool = false,
        strikethrough: Bool = false,
        underlineColor: Color = .default
    ) {
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.italic = italic
        self.underline = underline
        self.blink = blink
        self.reverse = reverse
        self.hidden = hidden
        self.strikethrough = strikethrough
        self.underlineColor = underlineColor
    }

    /// Foreground colour after applying reverse video.
    public var effectiveFg: Color {
        reverse ? bg : fg
    }

    /// Background colour after applying reverse video.
    public var effectiveBg: Color {
        reverse ? fg : bg
    }

    /// Style used for erased cells: blank glyphs carrying the current background.
    internal static func erasedWithBg(_ bg: Color) -> Style {
        Style(bg: bg)
    }
}

/// Display width of a scalar in terminal cells: `2` for wide (CJK, fullwidth,
/// most emoji) scalars, `0` for combining/zero-width scalars, and `1` otherwise.
public func charWidth(_ c: Unicode.Scalar) -> Int {
    let cp = c.value
    if (0x0300...0x036F).contains(cp) || (0x0483...0x0489).contains(cp)
        || (0x0591...0x05BD).contains(cp) || cp == 0x05BF
        || (0x05C1...0x05C2).contains(cp) || (0x05C4...0x05C7).contains(cp)
        || (0x0610...0x061A).contains(cp) || (0x064B...0x065F).contains(cp)
        || cp == 0x0670 || (0x06D6...0x06DC).contains(cp) || cp == 0x0E31
        || (0x0E34...0x0E3A).contains(cp) || (0x0E47...0x0E4E).contains(cp)
        || (0x1AB0...0x1AFF).contains(cp) || (0x1DC0...0x1DFF).contains(cp)
        || (0x20D0...0x20F0).contains(cp) || (0xFE00...0xFE0F).contains(cp)
        || (0xFE20...0xFE2F).contains(cp) || (0x200C...0x200D).contains(cp)
        || (0xE0100...0xE01EF).contains(cp)
    {
        return 0
    }
    if (0x1100...0x115F).contains(cp) || (0x2329...0x232A).contains(cp)
        || (0x2E80...0x303E).contains(cp) || (0x3040...0xA4CF).contains(cp)
        || (0xAC00...0xD7A3).contains(cp) || (0xF900...0xFAFF).contains(cp)
        || (0xFE10...0xFE19).contains(cp) || (0xFE30...0xFE6F).contains(cp)
        || (0xFF00...0xFF60).contains(cp) || (0xFFE0...0xFFE6).contains(cp)
        || (0x1F300...0x1F64F).contains(cp) || (0x1F680...0x1F6FF).contains(cp)
        || (0x1F900...0x1F9FF).contains(cp) || (0x1FA70...0x1FAFF).contains(cp)
        || (0x20000...0x2FFFD).contains(cp) || (0x30000...0x3FFFD).contains(cp)
    {
        return 2
    }
    return 1
}

/// One terminal cell: a scalar glyph (or a space for a blank) plus style.
public struct Cell: Equatable, Hashable {
    public internal(set) var ch: Unicode.Scalar
    public internal(set) var style: Style

    public init(ch: Unicode.Scalar = " ", style: Style = Style()) {
        self.ch = ch
        self.style = style
    }

    /// Whether this is the second cell of a wide glyph.
    public var isContinuation: Bool {
        ch.value == 0
    }

    /// Whether this cell is an unstyled blank.
    public var isPlainBlank: Bool {
        ch.value == 0x20 && style == Style()
    }

    internal static func blank(_ style: Style) -> Cell {
        Cell(ch: " ", style: style)
    }

    internal static func continuation(_ style: Style) -> Cell {
        Cell(ch: "\u{0}", style: style)
    }
}

/// One row of cells. `wrapped` marks a soft wrap into the next row.
public struct Row: Equatable {
    public internal(set) var cells: [Cell]
    public internal(set) var wrapped: Bool

    internal static func blank(cols: Int) -> Row {
        Row(cells: Array(repeating: Cell(), count: cols), wrapped: false)
    }

    internal static func blank(cols: Int, style: Style) -> Row {
        Row(cells: Array(repeating: Cell.blank(style), count: cols), wrapped: false)
    }

    /// Whether this row soft-wraps into the next row.
    public var isWrapped: Bool {
        wrapped
    }

    /// Plain text of the row: glyphs (wide continuations skipped) with
    /// trailing blanks trimmed.
    public var text: String {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(cells.count)
        for cell in cells where !cell.isContinuation {
            scalars.append(cell.ch)
        }
        while let last = scalars.last, last.value == 0x20 {
            scalars.removeLast()
        }
        var out = String()
        out.unicodeScalars.append(contentsOf: scalars)
        return out
    }

    /// Cell at `col`, or `nil` when out of range.
    public func cellAt(_ col: Int) -> Cell? {
        guard col >= 0, col < cells.count else { return nil }
        return cells[col]
    }
}

/// Cursor position in screen coordinates (0-based).
public struct CursorPos: Equatable, Hashable {
    public var col: Int
    public var row: Int

    public init(col: Int = 0, row: Int = 0) {
        self.col = col
        self.row = row
    }
}

/// Saved cursor + pen (DECSC / ANSI save-restore share this storage).
internal struct SavedCursor {
    var pos: CursorPos
    var pen: Style
    var wrapPending: Bool

    init(pos: CursorPos = CursorPos(), pen: Style = Style(), wrapPending: Bool = false) {
        self.pos = pos
        self.pen = pen
        self.wrapPending = wrapPending
    }
}

/// A screen buffer parked while the alternate screen is active.
internal struct SavedScreen {
    var rows: [Row]
    var cursor: SavedCursor
}

/// Where a `FileLink` was found: scrollback index or screen row.
public enum LinkLocation: Equatable, Hashable {
    case scrollback(Int)
    case screen(Int)
}

/// A clickable `path:line[:col]` reference detected in a line of text.
public struct FileLink: Equatable, Hashable {
    public var path: String
    public var line: UInt32
    public var col: UInt32
    public var byteStart: Int
    public var byteEnd: Int
    public var cellStart: Int
    public var cellEnd: Int

    public init(
        path: String,
        line: UInt32,
        col: UInt32,
        byteStart: Int,
        byteEnd: Int,
        cellStart: Int = 0,
        cellEnd: Int = 0
    ) {
        self.path = path
        self.line = line
        self.col = col
        self.byteStart = byteStart
        self.byteEnd = byteEnd
        self.cellStart = cellStart
        self.cellEnd = cellEnd
    }
}

/// A `FileLink` together with where it lives in the grid.
public struct LocatedLink: Equatable, Hashable {
    public var location: LinkLocation
    public var link: FileLink

    public init(location: LinkLocation, link: FileLink) {
        self.location = location
        self.link = link
    }
}


// MARK: - Clickable file:line:col detection

private func isAsciiPathChar(_ b: UInt8) -> Bool {
    if (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) {
        return true
    }
    switch b {
    case 0x2F, 0x5C, 0x2E, 0x5F, 0x2D, 0x2B, 0x40, 0x7E, 0x3A, 0x28, 0x29, 0x2C, 0x25:
        return true
    default:
        return false
    }
}

/// Detects `path:line[:col]` and `path(line[,col])` references in `line`.
public func detectLinksInText(_ line: String) -> [FileLink] {
    let bytes = Array(line.utf8)
    var out: [FileLink] = []
    var start: Int?
    var i = 0
    while i < bytes.count {
        if isAsciiPathChar(bytes[i]) {
            if start == nil { start = i }
        } else if let s = start {
            if i > s, let link = parseToken(Array(bytes[s..<i]), byteStart: s) {
                out.append(link)
            }
            start = nil
        }
        i += 1
    }
    if let s = start, bytes.count > s {
        if let link = parseToken(Array(bytes[s..<bytes.count]), byteStart: s) {
            out.append(link)
        }
    }
    return out
}

func detectLinksInRow(_ row: Row) -> [FileLink] {
    var text = String()
    text.reserveCapacity(row.cells.count)
    var charToCell: [Int] = []
    charToCell.reserveCapacity(row.cells.count)
    for (cellIdx, cell) in row.cells.enumerated() {
        if cell.isContinuation { continue }
        charToCell.append(cellIdx)
        text.unicodeScalars.append(cell.ch)
    }
    var links = detectLinksInText(text)
    if links.isEmpty { return links }

    func scalarIndex(forByteOffset target: Int) -> Int {
        if target <= 0 { return 0 }
        var byteCount = 0
        var charIndex = 0
        for scalar in text.unicodeScalars {
            if byteCount >= target { return charIndex }
            let v = scalar.value
            if v < 0x80 { byteCount += 1 }
            else if v < 0x800 { byteCount += 2 }
            else if v < 0x10000 { byteCount += 3 }
            else { byteCount += 4 }
            charIndex += 1
        }
        return charIndex
    }

    for index in 0..<links.count {
        let charStart = scalarIndex(forByteOffset: links[index].byteStart)
        let charEnd = scalarIndex(forByteOffset: links[index].byteEnd)
        links[index].cellStart = charStart < charToCell.count ? charToCell[charStart] : row.cells.count
        if charEnd > charStart {
            let endCell: Int
            if charEnd - 1 < charToCell.count {
                endCell = charToCell[charEnd - 1] + 1
            } else {
                endCell = row.cells.count
            }
            links[index].cellEnd = min(endCell, row.cells.count)
        } else {
            links[index].cellEnd = links[index].cellStart
        }
    }
    return links
}

private func pathLooksLikeFile(_ bytes: [UInt8]) -> Bool {
    if bytes.isEmpty { return false }
    if bytes.count >= 3 {
        for i in 0...(bytes.count - 3) where bytes[i] == 0x3A && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x2F {
            return false
        }
    }
    if bytes.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) { return false }
    let hasSep = bytes.contains(0x2F) || bytes.contains(0x5C)
    var hasDotExt = false
    if let dot = bytes.lastIndex(of: 0x2E) {
        let stem = bytes[0..<dot]
        let ext = bytes[(dot + 1)...]
        if !stem.isEmpty && !ext.isEmpty && ext.count <= 16 {
            let validExt = ext.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                    || b == 0x5F || b == 0x2D
            }
            hasDotExt = validExt
        }
    }
    return hasSep || hasDotExt
}

private func parsePositive(_ bytes: [UInt8]) -> UInt32? {
    if bytes.isEmpty { return nil }
    let maxValue = UInt64(UInt32.max)
    var value: UInt64 = 0
    for b in bytes {
        guard b >= 0x30 && b <= 0x39 else { return nil }
        let digit = UInt64(b - 0x30)
        if value > (maxValue - digit) / 10 { return nil }
        value = value * 10 + digit
    }
    if value == 0 { return nil }
    return UInt32(value)
}

private func trimTrailing(_ bytes: [UInt8], _ belongs: (UInt8) -> Bool) -> Int {
    var end = bytes.count
    while end > 0 && belongs(bytes[end - 1]) {
        end -= 1
    }
    return end
}

private func isParenTrimByte(_ b: UInt8) -> Bool {
    b == 0x2E || b == 0x2C || b == 0x3B || b == 0x3A
}

private func isSentenceTrimByte(_ b: UInt8) -> Bool {
    isParenTrimByte(b) || b == 0x29 || b == 0x5D
}

private func parseToken(_ token: [UInt8], byteStart: Int) -> FileLink? {
    let parenLen = trimTrailing(token, isParenTrimByte)
    let parenCandidate = Array(token[0..<parenLen])
    if let link = parseParen(parenCandidate, byteStart: byteStart) {
        return link
    }

    let trimmedLen = trimTrailing(token, isSentenceTrimByte)
    if trimmedLen == 0 { return nil }
    let trimmed = Array(token[0..<trimmedLen])

    var colonPositions: [Int] = []
    for i in 0..<trimmed.count where trimmed[i] == 0x3A {
        colonPositions.append(i)
    }
    if colonPositions.isEmpty { return nil }

    if colonPositions.count >= 2 {
        let last = colonPositions[colonPositions.count - 1]
        let second = colonPositions[colonPositions.count - 2]
        let colS = Array(trimmed[(last + 1)..<trimmed.count])
        let lineS = Array(trimmed[(second + 1)..<last])
        let pathS = Array(trimmed[0..<second])
        if let line = parsePositive(lineS), let col = parsePositive(colS), pathLooksLikeFile(pathS) {
            return FileLink(
                path: String(decoding: pathS, as: UTF8.self),
                line: line,
                col: col,
                byteStart: byteStart,
                byteEnd: byteStart + trimmed.count,
                cellStart: 0,
                cellEnd: 0
            )
        }
    }
    let last = colonPositions[colonPositions.count - 1]
    let pathS = Array(trimmed[0..<last])
    let lineS = Array(trimmed[(last + 1)..<trimmed.count])
    guard let line = parsePositive(lineS), pathLooksLikeFile(pathS) else { return nil }
    return FileLink(
        path: String(decoding: pathS, as: UTF8.self),
        line: line,
        col: 1,
        byteStart: byteStart,
        byteEnd: byteStart + trimmed.count,
        cellStart: 0,
        cellEnd: 0
    )
}

private func parseParen(_ token: [UInt8], byteStart: Int) -> FileLink? {
    guard let open = token.firstIndex(of: 0x28) else { return nil }
    guard token.last == 0x29 else { return nil }
    let path = Array(token[0..<open])
    guard pathLooksLikeFile(path) else { return nil }
    let inside = Array(token[(open + 1)..<(token.count - 1)])
    var parts: [[UInt8]] = []
    var cur: [UInt8] = []
    for b in inside {
        if b == 0x2C {
            parts.append(cur)
            cur = []
        } else {
            cur.append(b)
        }
    }
    parts.append(cur)
    guard !parts.isEmpty, let line = parsePositive(parts[0]) else { return nil }
    let col: UInt32
    if parts.count == 1 {
        col = 1
    } else {
        guard let parsed = parsePositive(parts[1]) else { return nil }
        col = parsed
    }
    if parts.count > 2 { return nil }
    return FileLink(
        path: String(decoding: path, as: UTF8.self),
        line: line,
        col: col,
        byteStart: byteStart,
        byteEnd: byteStart + token.count,
        cellStart: 0,
        cellEnd: 0
    )
}
