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

/// The styled grid: viewport + capped scrollback, with resize reflow.
public struct Grid {
    public internal(set) var cols: Int
    public internal(set) var rows: Int
    public internal(set) var scrollbackLimit: Int
    internal var scrollback: [Row]
    internal var screen: [Row]
    internal var cursorCol: Int
    internal var cursorRow: Int
    public internal(set) var pen: Style
    internal var savedCursor: SavedCursor
    internal var altSaved: SavedScreen?
    internal var inAltScreen: Bool
    internal var insertMode: Bool
    internal var autowrap: Bool
    internal var newlineMode: Bool
    internal var wrapPending: Bool
    public internal(set) var cursorVisible: Bool
    internal var scrollTop: Int
    internal var scrollBottom: Int

    /// Creates a grid of `cols x rows` retaining at most `scrollbackLimit`
    /// scrolled-off rows. Zero dimensions clamp to 1.
    public init(cols: Int, rows: Int, scrollbackLimit: Int) {
        let c = max(cols, 1)
        let r = max(rows, 1)
        self.cols = c
        self.rows = r
        self.scrollbackLimit = scrollbackLimit
        self.scrollback = []
        self.screen = (0..<r).map { _ in Row.blank(cols: c) }
        self.cursorCol = 0
        self.cursorRow = 0
        self.pen = Style()
        self.savedCursor = SavedCursor()
        self.altSaved = nil
        self.inAltScreen = false
        self.insertMode = false
        self.autowrap = true
        self.newlineMode = true
        self.wrapPending = false
        self.cursorVisible = true
        self.scrollTop = 0
        self.scrollBottom = r - 1
    }

    /// Creates a grid retaining `DEFAULT_SCROLLBACK_LIMIT` rows.
    public static func withDefaults(cols: Int, rows: Int) -> Grid {
        Grid(cols: cols, rows: rows, scrollbackLimit: DEFAULT_SCROLLBACK_LIMIT)
    }

    /// Number of retained scrollback rows.
    public var scrollbackLen: Int {
        scrollback.count
    }

    /// Cursor position in screen coordinates.
    public var cursor: CursorPos {
        CursorPos(col: cursorCol, row: cursorRow)
    }

    /// Moves the cursor, clamped into the viewport. Clears wrap-pending.
    public mutating func setCursor(col: Int, row: Int) {
        cursorCol = min(max(col, 0), cols - 1)
        cursorRow = min(max(row, 0), rows - 1)
        wrapPending = false
    }

    /// Sets the pen style for subsequently printed glyphs.
    public mutating func setPen(_ style: Style) {
        pen = style
    }

    /// Screen row `row` (0 = top), or `nil` when out of range.
    public func screenRow(_ row: Int) -> Row? {
        guard row >= 0, row < screen.count else { return nil }
        return screen[row]
    }

    /// Scrollback row `idx` (0 = oldest retained), or `nil`.
    public func scrollbackRow(_ idx: Int) -> Row? {
        guard idx >= 0, idx < scrollback.count else { return nil }
        return scrollback[idx]
    }

    /// Cell at screen `(col, row)`, or `nil` when out of range.
    public func cellAt(col: Int, row: Int) -> Cell? {
        screenRow(row)?.cellAt(col)
    }

    /// Changes the scrollback cap, dropping the oldest rows to fit.
    public mutating func setScrollbackLimit(_ limit: Int) {
        scrollbackLimit = limit
        while scrollback.count > limit {
            scrollback.removeFirst()
        }
    }

    /// Plain text of all retained lines (scrollback then screen), joining
    /// soft-wrapped rows without a newline and hard lines with one. Trailing
    /// blank lines are dropped.
    public var plainText: String {
        var out = String()
        var prevWrapped = false
        var seenAny = false
        for row in scrollback + screen {
            if seenAny && !prevWrapped {
                out.append("\n")
            }
            out.append(row.text)
            prevWrapped = row.isWrapped
            seenAny = true
        }
        while out.hasSuffix("\n") {
            out.removeLast()
        }
        return out
    }

    /// Alias matching `to_plain_text` in the Rust API.
    public func toPlainText() -> String {
        plainText
    }

    /// File links on one screen row.
    public func screenRowLinks(_ row: Int) -> [FileLink] {
        guard let r = screenRow(row) else { return [] }
        return detectLinksInRow(r)
    }

    /// File links on one scrollback row.
    public func scrollbackRowLinks(_ idx: Int) -> [FileLink] {
        guard let r = scrollbackRow(idx) else { return [] }
        return detectLinksInRow(r)
    }

    /// Every file link in scrollback + screen, in display order.
    public func allLinks() -> [LocatedLink] {
        var out: [LocatedLink] = []
        for (i, row) in scrollback.enumerated() {
            for link in detectLinksInRow(row) {
                out.append(LocatedLink(location: .scrollback(i), link: link))
            }
        }
        for (i, row) in screen.enumerated() {
            for link in detectLinksInRow(row) {
                out.append(LocatedLink(location: .screen(i), link: link))
            }
        }
        return out
    }

    /// Resizes the viewport, reflowing wrapped lines to the new width.
    public mutating func resize(cols newColsRaw: Int, rows newRowsRaw: Int) {
        let newCols = max(newColsRaw, 1)
        let newRows = max(newRowsRaw, 1)
        if newCols == cols && newRows == rows {
            return
        }
        let oldScrollbackLen = scrollback.count
        let cursorGlobal = oldScrollbackLen + cursorRow

        let logical = logicalLines(
            rows: scrollback + screen,
            cursor: (cursorGlobal, cursorCol)
        )

        var rowsOut: [Row] = []
        var newCursorGlobal = 0
        var newCursorCol = 0
        var newCursorPending = false
        for (idx, line) in logical.lines.enumerated() {
            let start = rowsOut.count
            if logical.cursorLine == idx {
                let (wrappedRows, pos) = wrapCellsTracked(
                    line,
                    cols: newCols,
                    cursorOffset: logical.cursorOffset
                )
                if let position = pos {
                    newCursorGlobal = start + position.0
                    newCursorCol = position.1
                    newCursorPending = position.2
                }
                rowsOut.append(contentsOf: wrappedRows)
            } else {
                rowsOut.append(contentsOf: wrapCells(line, cols: newCols))
            }
        }

        let screenStart = max(0, rowsOut.count - newRows)
        var newScrollback = Array(rowsOut[0..<screenStart])
        while newScrollback.count > scrollbackLimit {
            newScrollback.removeFirst()
        }
        let dropped = max(0, screenStart - newScrollback.count)
        scrollback = newScrollback
        screen = Array(rowsOut[screenStart..<rowsOut.count])
        while screen.count < newRows {
            screen.append(Row.blank(cols: newCols))
        }
        let shifted = max(0, newCursorGlobal - dropped)
        let cursorRowIndex = max(0, shifted - scrollback.count)
        cursorRow = min(cursorRowIndex, newRows - 1)
        cursorCol = min(newCursorCol, newCols - 1)
        wrapPending = newCursorPending
        cols = newCols
        rows = newRows
        scrollTop = 0
        scrollBottom = newRows - 1

        if var saved = altSaved {
            let savedCursorGlobalRow = saved.cursor.pos.row
            let savedLogical = logicalLines(rows: saved.rows, cursor: nil)
            var out: [Row] = []
            for line in savedLogical.lines {
                out.append(contentsOf: wrapCells(line, cols: newCols))
            }
            while out.count < newRows {
                out.append(Row.blank(cols: newCols))
            }
            if out.count > newRows {
                out = Array(out[0..<newRows])
            }
            saved.rows = out
            saved.cursor.pos.col = min(saved.cursor.pos.col, newCols - 1)
            saved.cursor.pos.row = min(savedCursorGlobalRow, newRows - 1)
            altSaved = saved
        }
    }

    /// Resets the grid: clears scrollback and screen, restores default pen
    /// and modes, homes the cursor, exits the alternate screen.
    public mutating func reset() {
        scrollback.removeAll()
        for index in 0..<screen.count {
            screen[index] = Row.blank(cols: cols)
        }
        cursorCol = 0
        cursorRow = 0
        pen = Style()
        insertMode = false
        autowrap = true
        newlineMode = true
        wrapPending = false
        cursorVisible = true
        scrollTop = 0
        scrollBottom = rows - 1
        inAltScreen = false
        altSaved = nil
        savedCursor = SavedCursor()
    }

    // MARK: - Primitives used by the VT dispatcher

    internal func eraseStyle() -> Style {
        Style.erasedWithBg(pen.bg)
    }

    internal mutating func setScrollRegion(top: Int, bottom: Int) {
        let t = min(max(top, 0), rows - 1)
        let b = min(max(bottom, 0), rows - 1)
        if t < b {
            scrollTop = t
            scrollBottom = b
        }
    }

    internal mutating func resetScrollRegion() {
        scrollTop = 0
        scrollBottom = rows - 1
    }

    internal mutating func linefeed() {
        wrapPending = false
        if cursorRow == scrollBottom {
            scrollUpRegion(1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    internal mutating func reverseIndex() {
        wrapPending = false
        if cursorRow == scrollTop {
            scrollDownRegion(1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    internal mutating func scrollUpRegion(_ n: Int) {
        let top = scrollTop
        let bottom = scrollBottom
        let count = min(max(n, 0), bottom - top + 1)
        for _ in 0..<count {
            let removed = screen.remove(at: top)
            screen.insert(Row.blank(cols: cols), at: bottom)
            if top == 0 && bottom == rows - 1 && !inAltScreen {
                pushScrollback(removed)
            }
        }
    }

    internal mutating func scrollDownRegion(_ n: Int) {
        let top = scrollTop
        let bottom = scrollBottom
        let count = min(max(n, 0), bottom - top + 1)
        for _ in 0..<count {
            screen.remove(at: bottom)
            screen.insert(Row.blank(cols: cols), at: top)
        }
    }

    internal mutating func pushScrollback(_ row: Row) {
        if scrollbackLimit == 0 { return }
        scrollback.append(row)
        while scrollback.count > scrollbackLimit {
            scrollback.removeFirst()
        }
    }

    internal mutating func wrapToNextLine() {
        screen[cursorRow].wrapped = true
        wrapPending = false
        cursorCol = 0
        if cursorRow == scrollBottom {
            scrollUpRegion(1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    internal mutating func printChar(_ c: Unicode.Scalar) {
        var width = charWidth(c)
        if width == 0 { return }
        if wrapPending {
            if autowrap {
                wrapToNextLine()
            } else {
                wrapPending = false
                cursorCol = 0
            }
        }
        if width == 2 && cols == 1 {
            width = 1
        }
        if width == 2 && cursorCol == cols - 1 {
            if autowrap {
                let style = pen
                screen[cursorRow].cells[cursorCol] = Cell.blank(style)
                wrapToNextLine()
            } else {
                return
            }
        }
        if insertMode {
            for i in stride(from: cols - 1, through: cursorCol, by: -1) {
                let dst = i + width
                if dst < cols {
                    screen[cursorRow].cells[dst] = screen[cursorRow].cells[i]
                }
            }
            for i in cursorCol..<(cursorCol + width) {
                screen[cursorRow].cells[i] = Cell.blank(pen)
            }
        }
        screen[cursorRow].cells[cursorCol] = Cell(ch: c, style: pen)
        if width == 2 {
            screen[cursorRow].cells[cursorCol + 1] = Cell.continuation(pen)
        }
        let next = cursorCol + width
        if next >= cols {
            cursorCol = cols - 1
            if autowrap {
                wrapPending = true
            }
        } else {
            cursorCol = next
        }
    }

    internal mutating func moveUp(_ n: Int) {
        wrapPending = false
        cursorRow = max(0, cursorRow - max(n, 1))
    }

    internal mutating func moveDown(_ n: Int) {
        wrapPending = false
        let amount = max(n, 1)
        if cursorRow > rows - 1 - amount {
            cursorRow = rows - 1
        } else {
            cursorRow += amount
        }
    }

    internal mutating func moveForward(_ n: Int) {
        wrapPending = false
        let amount = max(n, 1)
        if cursorCol > cols - 1 - amount {
            cursorCol = cols - 1
        } else {
            cursorCol += amount
        }
    }

    internal mutating func moveBack(_ n: Int) {
        wrapPending = false
        cursorCol = max(0, cursorCol - max(n, 1))
    }

    internal mutating func eraseDisplay(_ mode: UInt16) {
        let erase = eraseStyle()
        switch mode {
        case 0:
            eraseLineFromCursor(erase)
            if cursorRow + 1 < rows {
                for index in (cursorRow + 1)..<rows {
                    screen[index] = Row.blank(cols: cols, style: erase)
                }
            }
        case 1:
            eraseLineToCursor(erase)
            if cursorRow > 0 {
                for index in 0..<cursorRow {
                    screen[index] = Row.blank(cols: cols, style: erase)
                }
            }
        case 2:
            for index in 0..<rows {
                screen[index] = Row.blank(cols: cols, style: erase)
            }
        case 3:
            for index in 0..<rows {
                screen[index] = Row.blank(cols: cols, style: erase)
            }
            scrollback.removeAll()
        default:
            break
        }
    }

    internal mutating func eraseLine(_ mode: UInt16) {
        let erase = eraseStyle()
        switch mode {
        case 0:
            eraseLineFromCursor(erase)
        case 1:
            eraseLineToCursor(erase)
        case 2:
            screen[cursorRow] = Row.blank(cols: cols, style: erase)
        default:
            break
        }
    }

    private mutating func eraseLineFromCursor(_ erase: Style) {
        let start: Int
        if screen[cursorRow].cells[cursorCol].isContinuation && cursorCol > 0 {
            start = cursorCol - 1
        } else {
            start = cursorCol
        }
        for index in start..<cols {
            screen[cursorRow].cells[index] = Cell.blank(erase)
        }
    }

    private mutating func eraseLineToCursor(_ erase: Style) {
        let end = min(cursorCol + 1, cols)
        for index in 0..<end {
            screen[cursorRow].cells[index] = Cell.blank(erase)
        }
    }

    internal mutating func eraseChars(_ n: Int) {
        let erase = eraseStyle()
        let end = min(cursorCol + max(n, 1), cols)
        for index in cursorCol..<end {
            screen[cursorRow].cells[index] = Cell.blank(erase)
        }
    }

    internal mutating func deleteChars(_ n: Int) {
        let amount = max(n, 1)
        let erase = Cell.blank(eraseStyle())
        for index in cursorCol..<cols {
            if amount < cols - index {
                screen[cursorRow].cells[index] = screen[cursorRow].cells[index + amount]
            } else {
                screen[cursorRow].cells[index] = erase
            }
        }
    }

    internal mutating func insertChars(_ n: Int) {
        let amount = max(n, 1)
        let erase = eraseStyle()
        for index in stride(from: cols - 1, through: cursorCol, by: -1) {
            if index >= cursorCol + amount {
                screen[cursorRow].cells[index] = screen[cursorRow].cells[index - amount]
            } else {
                screen[cursorRow].cells[index] = Cell.blank(erase)
            }
        }
    }

    internal mutating func insertLines(_ n: Int) {
        if cursorRow < scrollTop || cursorRow > scrollBottom { return }
        let amount = max(n, 1)
        for _ in 0..<amount {
            if cursorRow <= scrollBottom {
                screen.remove(at: scrollBottom)
                screen.insert(Row.blank(cols: cols, style: eraseStyle()), at: cursorRow)
            }
        }
    }

    internal mutating func deleteLines(_ n: Int) {
        if cursorRow < scrollTop || cursorRow > scrollBottom { return }
        let amount = max(n, 1)
        for _ in 0..<amount {
            if cursorRow < screen.count {
                screen.remove(at: cursorRow)
                screen.insert(Row.blank(cols: cols, style: eraseStyle()), at: scrollBottom)
            }
        }
    }

    internal mutating func saveCursor() {
        savedCursor = SavedCursor(pos: cursor, pen: pen, wrapPending: wrapPending)
    }

    internal mutating func restoreCursor() {
        let saved = savedCursor
        cursorCol = min(saved.pos.col, cols - 1)
        cursorRow = min(saved.pos.row, rows - 1)
        pen = saved.pen
        wrapPending = saved.wrapPending
    }

    internal mutating func enterAlt(saveCursor shouldSave: Bool) {
        if inAltScreen { return }
        if shouldSave {
            saveCursor()
        }
        let screenCopy = screen
        screen = (0..<rows).map { _ in Row.blank(cols: cols) }
        altSaved = SavedScreen(rows: screenCopy, cursor: savedCursor)
        inAltScreen = true
        resetScrollRegion()
        cursorCol = 0
        cursorRow = 0
        wrapPending = false
    }

    internal mutating func exitAlt(restoreCursor shouldRestore: Bool) {
        if !inAltScreen { return }
        if let saved = altSaved {
            altSaved = nil
            screen = saved.rows
            while screen.count < rows {
                screen.append(Row.blank(cols: cols))
            }
            if screen.count > rows {
                screen = Array(screen[0..<rows])
            }
            if shouldRestore {
                savedCursor = saved.cursor
                restoreCursor()
            }
        } else {
            for index in 0..<screen.count {
                screen[index] = Row.blank(cols: cols)
            }
        }
        inAltScreen = false
        resetScrollRegion()
        cursorCol = min(cursorCol, cols - 1)
        cursorRow = min(cursorRow, rows - 1)
    }
}

// MARK: - Reflow helpers

private struct LogicalLines {
    var lines: [[Cell]]
    var cursorLine: Int?
    var cursorOffset: Int
}

private func logicalLines(
    rows: [Row],
    cursor: (globalRow: Int, col: Int)?
) -> LogicalLines {
    var lines: [[Cell]] = []
    var cursorLine: Int?
    var cursorOffset = 0

    var i = 0
    while i < rows.count {
        let groupStart = i
        var current: [Cell] = []
        while i < rows.count {
            let row = rows[i]
            current.append(contentsOf: row.cells)
            let wrapped = row.isWrapped
            i += 1
            if !wrapped { break }
        }
        var keep = current.count
        while keep > 0 && current[keep - 1].isPlainBlank {
            keep -= 1
        }
        if let cursor = cursor, cursor.globalRow >= groupStart && cursor.globalRow < i {
            let rowInLine = cursor.globalRow - groupStart
            cursorOffset = rowInLine * rows[groupStart].cells.count + cursor.col
            keep = max(keep, cursorOffset)
            cursorLine = lines.count
        }
        current = Array(current[0..<min(keep, current.count)])
        lines.append(current)
    }
    return LogicalLines(lines: lines, cursorLine: cursorLine, cursorOffset: cursorOffset)
}

private func wrapCells(_ cells: [Cell], cols: Int) -> [Row] {
    wrapCellsTracked(cells, cols: cols, cursorOffset: nil).0
}

private func wrapCellsTracked(
    _ cells: [Cell],
    cols rawCols: Int,
    cursorOffset: Int?
) -> ([Row], (Int, Int, Bool)?) {
    let cols = max(rawCols, 1)
    if cells.isEmpty {
        let tracked: (Int, Int, Bool)? = cursorOffset != nil ? (0, 0, false) : nil
        return ([Row.blank(cols: cols)], tracked)
    }
    var rows: [Row] = []
    var cur: [Cell] = []
    cur.reserveCapacity(cols)
    var tracked: (Int, Int, Bool)?
    var idx = 0
    while idx < cells.count {
        let cell = cells[idx]
        if cell.isContinuation {
            let style = cell.style
            if cur.count == cols {
                rows.append(padRow(cur, cols: cols))
                cur = []
                cur.reserveCapacity(cols)
            }
            if cursorOffset == idx {
                tracked = (rows.count, cur.count, false)
            }
            cur.append(Cell.blank(style))
            idx += 1
            continue
        }
        let w = max(charWidth(cell.ch), 1)
        if w == 2 && cols >= 2 && cur.count == cols - 1 {
            cur.append(Cell.blank(Style()))
            rows.append(padRow(cur, cols: cols))
            cur = []
            cur.reserveCapacity(cols)
        }
        if cur.count == cols {
            rows.append(padRow(cur, cols: cols))
            cur = []
            cur.reserveCapacity(cols)
        }
        if cursorOffset == idx {
            tracked = (rows.count, cur.count, false)
        }
        cur.append(cell)
        if w == 2 && cols >= 2 {
            if idx + 1 < cells.count {
                let next = cells[idx + 1]
                if next.isContinuation {
                    if cursorOffset == idx + 1 {
                        tracked = (rows.count, cur.count, false)
                    }
                    cur.append(next)
                    idx += 1
                } else {
                    cur.append(Cell.continuation(cell.style))
                }
            } else {
                cur.append(Cell.continuation(cell.style))
            }
        }
        idx += 1
    }
    let finalLen = cur.count
    rows.append(padRow(cur, cols: cols))
    if tracked == nil, let offset = cursorOffset, offset >= cells.count {
        if finalLen >= cols {
            tracked = (rows.count - 1, cols - 1, true)
        } else {
            tracked = (rows.count - 1, finalLen, false)
        }
    }
    let n = rows.count
    for index in 0..<n {
        rows[index].wrapped = index + 1 != n
    }
    return (rows, tracked)
}

private func padRow(_ input: [Cell], cols: Int) -> Row {
    var cells = input
    if cells.count > cols {
        cells = Array(cells[0..<cols])
    } else if cells.count < cols {
        cells.append(contentsOf: Array(repeating: Cell(), count: cols - cells.count))
    }
    return Row(cells: cells, wrapped: false)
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

private func detectLinksInRow(_ row: Row) -> [FileLink] {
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
