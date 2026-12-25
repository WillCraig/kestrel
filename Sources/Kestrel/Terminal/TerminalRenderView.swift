import CoreText
import KestrelTerminal
import SwiftUI
import UIKit

/// Cell metrics for a terminal font: monospace advance width, line
/// height and the inner padding shared by the pane's columns/rows
/// calculation and the canvas renderer.
struct TerminalMetrics: Equatable {
    static let horizontalPadding: CGFloat = 8
    static let verticalPadding: CGFloat = 8

    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let font: UIFont

    init(font: UIFont) {
        self.font = font
        let ctFont = font as CTFont
        var character = [UniChar](Array("M".utf16))
        var glyph = [CGGlyph](repeating: 0, count: 1)
        if CTFontGetGlyphsForCharacters(ctFont, &character, &glyph, 1) {
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
            self.cellWidth = advance.width > 0 ? advance.width : max(1, font.pointSize * 0.6)
        } else {
            self.cellWidth = max(1, font.pointSize * 0.6)
        }
        self.cellHeight = ceil(max(1, font.lineHeight) * 1.18)
    }

    func columns(forWidth width: CGFloat) -> Int {
        let available = max(0, width - Self.horizontalPadding * 2)
        return max(20, Int(available / cellWidth))
    }

    func rows(forHeight height: CGFloat) -> Int {
        let available = max(0, height - Self.verticalPadding * 2)
        return max(4, Int(available / cellHeight))
    }
}

/// Terminal colours derived from the editor theme (issue #192): the
/// default fg/bg, cursor and selection come from the resolved editor
/// theme; the 16 ANSI slots use the Dracula / Kestrel Day palettes and
/// 16–255 fall back to the engine's xterm cube.
struct TerminalPalette: Equatable {
    let background: UIColor
    let foreground: UIColor
    let cursor: UIColor
    let selection: UIColor
    let ansi: [UIColor]

    init(theme: EditorFrameBuilder.Theme, isLight: Bool) {
        background = Self.uiColor(theme.background)
        foreground = Self.uiColor(theme.foreground)
        cursor = Self.uiColor(theme.caret)
        selection = Self.uiColor(theme.selection)
        let hexPalette: [UInt32] = isLight
            ? [
                0x21252FFF, 0xC41F1FFF, 0x116B35FF, 0x7D6200FF,
                0x1D5FD6FF, 0xC2185BFF, 0x0A6D82FF, 0x21252FFF,
                0x5A6376FF, 0xE53935FF, 0x2E7D32FF, 0xA67C00FF,
                0x4A90E2FF, 0xAD1457FF, 0x00838FFF, 0x000000FF,
            ]
            : [
                0x21222CFF, 0xFF5555FF, 0x50FA7BFF, 0xF1FA8CFF,
                0xBD93F9FF, 0xFF79C6FF, 0x8BE9FDFF, 0xF8F8F2FF,
                0x6272A4FF, 0xFF6E6EFF, 0x69FF94FF, 0xFFFFA5FF,
                0xD6ACFFFF, 0xFF92DFFF, 0xA4FFFFFF, 0xFFFFFFFF,
            ]
        ansi = hexPalette.map(Self.uiColor)
    }

    func color(for color: KestrelTerminal.Color, default defaultColor: UIColor) -> UIColor {
        switch color {
        case .default:
            return defaultColor
        case .indexed(let index):
            if index < 16 { return ansi[Int(index)] }
            let rgb = KestrelTerminal.Color.ansi256ToRGB(index)
            return UIColor(
                red: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255,
                blue: CGFloat(rgb.b) / 255, alpha: 1)
        case .rgb(let r, let g, let b):
            return UIColor(
                red: CGFloat(r) / 255, green: CGFloat(g) / 255,
                blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    static func uiColor(_ rgba: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((rgba >> 24) & 0xFF) / 255,
            green: CGFloat((rgba >> 16) & 0xFF) / 255,
            blue: CGFloat((rgba >> 8) & 0xFF) / 255,
            alpha: CGFloat(rgba & 0xFF) / 255)
    }
}

/// The UIKit terminal canvas and keyboard responder (issue #192).
///
/// Rendering reuses `KestrelTerminal.Grid` directly: the view never
/// parses VT itself, it only paints cells (foreground/background,
/// bold/italic/dim/underline/reverse, cursor, selection) and forwards
/// keyboard bytes through `TerminalInputEncoder` to the model's remote
/// PTY session. Scrollback scrolls with a drag or Shift-PageUp/Down;
/// selecting text is a long-press drag, copied with ⌘C.
final class TerminalRenderView: UIView, UIKeyInput {
    private weak var model: RemoteTerminalModel?
    private var palette = TerminalPalette(theme: .kestrelNight, isLight: false)
    private var font: UIFont = .monospacedSystemFont(ofSize: 15, weight: .regular)
    private var metrics = TerminalMetrics(font: .monospacedSystemFont(ofSize: 15, weight: .regular))

    /// Rows scrolled up from the live screen (0 = following cursor).
    private(set) var scrollOffset: Int = 0

    /// Selection endpoints in global row coordinates (scrollback then
    /// screen), or nil when nothing is selected.
    private var selectionAnchor: GridPoint?
    private var selectionHead: GridPoint?
    private var panStartOffset: Int = 0
    private var didAutoFocus = false
    private lazy var boldFont = derivedFont(traits: .traitBold)
    private lazy var italicFont = derivedFont(traits: .traitItalic)
    private lazy var boldItalicFont = derivedFont(traits: [.traitBold, .traitItalic])

    private struct GridPoint: Equatable {
        var row: Int
        var col: Int
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureGestures()
        configureInputTraits()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureGestures()
        configureInputTraits()
    }

    private func configureInputTraits() {
        backgroundColor = .clear
        isOpaque = true
        contentMode = .redraw
        isMultipleTouchEnabled = false
    }

    private func configureGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        let press = UILongPressGestureRecognizer(
            target: self, action: #selector(handleLongPress(_:)))
        press.minimumPressDuration = 0.35
        pan.require(toFail: press)
        addGestureRecognizer(tap)
        addGestureRecognizer(press)
        addGestureRecognizer(pan)
    }

    // MARK: - Configuration

    func configure(model: RemoteTerminalModel, palette: TerminalPalette, font: UIFont) {
        self.model = model
        if self.palette != palette { self.palette = palette }
        if self.font != font {
            self.font = font
            metrics = TerminalMetrics(font: font)
            boldFont = derivedFont(traits: .traitBold)
            italicFont = derivedFont(traits: .traitItalic)
            boldItalicFont = derivedFont(traits: [.traitBold, .traitItalic])
        }
        setNeedsDisplay()
    }

    /// Called when the model's grid revision changed: clamp scrollback
    /// after a resize/shorter scrollback, then repaint.
    func terminalUpdated() {
        let scrollbackLen = model?.terminal.grid.scrollbackLen ?? 0
        if scrollOffset > scrollbackLen {
            scrollOffset = scrollbackLen
        }
        setNeedsDisplay()
    }

    private func derivedFont(traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else {
            return font
        }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !didAutoFocus else { return }
        didAutoFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            _ = self.becomeFirstResponder()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        setNeedsDisplay()
    }

    override var canBecomeFirstResponder: Bool { true }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        palette.background.setFill()
        context.fill(bounds)
        guard let model else { return }
        let grid = model.terminal.grid
        let cols = grid.cols
        let rows = grid.rows
        let scrollbackLen = grid.scrollbackLen
        let clampedOffset = min(max(0, scrollOffset), scrollbackLen)
        let totalRows = scrollbackLen + rows
        let topGlobal = max(0, scrollbackLen - clampedOffset)
        let fitCols = min(cols, max(1, metrics.columns(forWidth: bounds.width)))
        let fitRows = min(rows, max(1, metrics.rows(forHeight: bounds.height)))
        let originX = TerminalMetrics.horizontalPadding
        let originY = TerminalMetrics.verticalPadding
        let cellWidth = metrics.cellWidth
        let cellHeight = metrics.cellHeight
        let baselineOffset = (cellHeight - font.lineHeight) / 2
        let selection = normalizedSelection()
        let cursor = grid.cursor
        let cursorGlobalRow = scrollbackLen + cursor.row
        let focused = isFirstResponder

        for displayRow in 0..<fitRows {
            let globalRow = topGlobal + displayRow
            guard globalRow < totalRows, let row = rowForGlobal(globalRow, grid: grid) else {
                continue
            }
            let y = originY + CGFloat(displayRow) * cellHeight
            for col in 0..<fitCols {
                guard let cell = row.cellAt(col) else { continue }
                let x = originX + CGFloat(col) * cellWidth
                let cellRect = CGRect(x: x, y: y, width: cellWidth, height: cellHeight)
                var fg = palette.color(for: cell.style.fg, default: palette.foreground)
                var bg = palette.color(for: cell.style.bg, default: palette.background)
                if cell.style.reverse { swap(&fg, &bg) }
                let isSelected = isCellSelected(
                    globalRow: globalRow, col: col, selection: selection)
                if bg != palette.background {
                    bg.setFill()
                    context.fill(cellRect)
                }
                if isSelected {
                    palette.selection.setFill()
                    context.fill(cellRect)
                }
                let isCursorCell = clampedOffset == 0 && globalRow == cursorGlobalRow
                    && col == cursor.col && grid.cursorVisible
                if isCursorCell {
                    if focused {
                        palette.cursor.setFill()
                        context.fill(cellRect)
                    } else {
                        palette.cursor.setStroke()
                        context.setLineWidth(1)
                        context.stroke(cellRect.insetBy(dx: 0.5, dy: 0.5))
                    }
                }
                guard !cell.isContinuation, cell.ch.value != 0x20, !cell.style.hidden else {
                    continue
                }
                var glyphColor = fg
                if isCursorCell, focused { glyphColor = palette.background }
                if cell.style.dim { glyphColor = glyphColor.withAlphaComponent(0.65) }
                let chosenFont: UIFont
                switch (cell.style.bold, cell.style.italic) {
                case (true, true): chosenFont = boldItalicFont
                case (true, false): chosenFont = boldFont
                case (false, true): chosenFont = italicFont
                case (false, false): chosenFont = font
                }
                let scalar = String(cell.ch)
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: chosenFont,
                    .foregroundColor: glyphColor,
                ]
                (scalar as NSString).draw(
                    at: CGPoint(x: x, y: y + baselineOffset),
                    withAttributes: attributes)
                if cell.style.underline.isPresent {
                    let underlineColor = palette.color(
                        for: cell.style.underlineColor, default: fg)
                    underlineColor.setFill()
                    context.fill(
                        CGRect(
                            x: x, y: y + cellHeight - 2,
                            width: cellWidth, height: 1))
                }
                if cell.style.strikethrough {
                    fg.setFill()
                    context.fill(
                        CGRect(
                            x: x, y: y + cellHeight * 0.55,
                            width: cellWidth, height: 1))
                }
            }
        }
    }

    private func rowForGlobal(_ globalRow: Int, grid: KestrelTerminal.Grid) -> KestrelTerminal.Row? {
        if globalRow < grid.scrollbackLen {
            return grid.scrollbackRow(globalRow)
        }
        return grid.screenRow(globalRow - grid.scrollbackLen)
    }

    // MARK: - Selection & scrollback

    private func normalizedSelection() -> (start: GridPoint, end: GridPoint)? {
        guard let anchor = selectionAnchor, let head = selectionHead else { return nil }
        if anchor.row < head.row || (anchor.row == head.row && anchor.col <= head.col) {
            return (anchor, head)
        }
        return (head, anchor)
    }

    private func isCellSelected(
        globalRow: Int, col: Int, selection: (start: GridPoint, end: GridPoint)?
    ) -> Bool {
        guard let selection else { return false }
        if globalRow < selection.start.row || globalRow > selection.end.row {
            return false
        }
        if selection.start.row == selection.end.row {
            return col >= selection.start.col && col <= selection.end.col
        }
        if globalRow == selection.start.row { return col >= selection.start.col }
        if globalRow == selection.end.row { return col <= selection.end.col }
        return true
    }

    private func selectedText() -> String? {
        guard let selection = normalizedSelection(), let model else { return nil }
        let grid = model.terminal.grid
        var lines: [String] = []
        for globalRow in selection.start.row...selection.end.row {
            guard let row = rowForGlobal(globalRow, grid: grid) else { continue }
            let startCol = globalRow == selection.start.row ? selection.start.col : 0
            let endCol = globalRow == selection.end.row ? selection.end.col : max(0, row.cells.count - 1)
            guard startCol <= endCol else { continue }
            var text = ""
            for col in startCol...endCol {
                guard let cell = row.cellAt(col), !cell.isContinuation else { continue }
                text.unicodeScalars.append(cell.ch)
            }
            while text.last == " " { text.removeLast() }
            lines.append(text)
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n")
    }

    private func gridPoint(at location: CGPoint) -> GridPoint? {
        guard let model else { return nil }
        let grid = model.terminal.grid
        let scrollbackLen = grid.scrollbackLen
        let totalRows = scrollbackLen + grid.rows
        let clampedOffset = min(max(0, scrollOffset), scrollbackLen)
        let topGlobal = max(0, scrollbackLen - clampedOffset)
        let displayRow = Int((location.y - TerminalMetrics.verticalPadding) / metrics.cellHeight)
        let col = Int((location.x - TerminalMetrics.horizontalPadding) / metrics.cellWidth)
        let globalRow = min(max(0, topGlobal + displayRow), totalRows - 1)
        let clampedCol = min(max(0, col), grid.cols - 1)
        return GridPoint(row: globalRow, col: clampedCol)
    }

    func scrollBack(by rows: Int) {
        guard let model else { return }
        let scrollbackLen = model.terminal.grid.scrollbackLen
        scrollOffset = min(scrollbackLen, max(0, scrollOffset + rows))
        setNeedsDisplay()
    }

    func scrollForward(by rows: Int) {
        scrollOffset = max(0, scrollOffset - rows)
        setNeedsDisplay()
    }

    // MARK: - Gestures

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        if selectionAnchor != nil || selectionHead != nil {
            selectionAnchor = nil
            selectionHead = nil
            setNeedsDisplay()
        }
        _ = becomeFirstResponder()
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let model else { return }
        switch recognizer.state {
        case .began:
            panStartOffset = scrollOffset
        case .changed:
            let translation = recognizer.translation(in: self).y
            let deltaRows = Int((translation / metrics.cellHeight).rounded(.towardZero))
            let scrollbackLen = model.terminal.grid.scrollbackLen
            let next = min(scrollbackLen, max(0, panStartOffset + deltaRows))
            if next != scrollOffset {
                scrollOffset = next
                setNeedsDisplay()
            }
        default:
            break
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            _ = becomeFirstResponder()
            guard let point = gridPoint(at: recognizer.location(in: self)) else { return }
            selectionAnchor = point
            selectionHead = point
            setNeedsDisplay()
        case .changed:
            guard let point = gridPoint(at: recognizer.location(in: self)) else { return }
            if selectionHead != point {
                selectionHead = point
                setNeedsDisplay()
            }
        default:
            break
        }
    }

    // MARK: - UIKeyInput

    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        scrollOffset = 0
        selectionAnchor = nil
        selectionHead = nil
        model?.send(TerminalInputEncoder.normalizedText(text))
        setNeedsDisplay()
    }

    func deleteBackward() {
        scrollOffset = 0
        model?.send("\u{7f}")
        setNeedsDisplay()
    }

    override var keyCommands: [UIKeyCommand]? {
        if let cached = cachedKeyCommands { return cached }
        let commands = makeKeyCommands()
        cachedKeyCommands = commands
        return commands
    }

    private var cachedKeyCommands: [UIKeyCommand]?

    private func keyCommand(
        input: String, modifiers: UIKeyModifierFlags, action: Selector
    ) -> UIKeyCommand {
        let command = UIKeyCommand(
            title: "", image: nil, action: action, input: input,
            modifierFlags: modifiers, propertyList: nil, alternates: [],
            discoverabilityTitle: nil, attributes: [], state: .off)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    private func makeKeyCommands() -> [UIKeyCommand] {
        let keySelector = #selector(handleTerminalKeyCommand(_:))
        var commands: [UIKeyCommand] = []
        for scalar in UnicodeScalar("a").value...UnicodeScalar("z").value {
            let letter = String(UnicodeScalar(scalar)!)
            commands.append(keyCommand(input: letter, modifiers: .control, action: keySelector))
        }
        for input in ["[", "\\", "]", "^", "_", " "] {
            commands.append(keyCommand(input: input, modifiers: .control, action: keySelector))
        }
        let arrows = [
            UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow,
            UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow,
        ]
        let arrowModifiers: [UIKeyModifierFlags] = [
            [], .shift, .alternate, .control,
            [.shift, .alternate], [.shift, .control], [.alternate, .control],
        ]
        for input in arrows {
            for modifiers in arrowModifiers {
                commands.append(keyCommand(
                    input: input, modifiers: modifiers, action: keySelector))
            }
        }
        let nav = [
            UIKeyCommand.inputHome, UIKeyCommand.inputEnd,
            UIKeyCommand.inputPageUp, UIKeyCommand.inputPageDown,
            UIKeyCommand.inputDelete,
        ]
        for input in nav {
            for modifiers: UIKeyModifierFlags in [[], .shift, .alternate, .control] {
                commands.append(keyCommand(
                    input: input, modifiers: modifiers, action: keySelector))
            }
        }
        commands.append(keyCommand(input: UIKeyCommand.inputEscape, modifiers: [], action: keySelector))
        commands.append(keyCommand(input: "\t", modifiers: [], action: keySelector))
        commands.append(keyCommand(input: "\t", modifiers: .shift, action: keySelector))
        commands.append(keyCommand(
            input: "a", modifiers: .command, action: #selector(handleSelectAllCommand(_:))))
        commands.append(keyCommand(
            input: "c", modifiers: .command, action: #selector(handleCopyCommand(_:))))
        commands.append(keyCommand(
            input: "v", modifiers: .command, action: #selector(handlePasteCommand(_:))))
        return commands
    }

    @objc private func handleTerminalKeyCommand(_ sender: UIKeyCommand) {
        guard let input = sender.input else { return }
        let modifiers = sender.modifierFlags.intersection(
            [.shift, .control, .alternate, .command])
        if !modifiers.contains(.control), !modifiers.contains(.alternate) {
            if input == UIKeyCommand.inputPageUp, modifiers.contains(.shift) {
                scrollBack(by: max(1, metrics.rows(forHeight: bounds.height) / 2))
                return
            }
            if input == UIKeyCommand.inputPageDown, modifiers.contains(.shift) {
                scrollForward(by: max(1, metrics.rows(forHeight: bounds.height) / 2))
                return
            }
        }
        if modifiers.contains(.control),
           let byte = TerminalInputEncoder.controlByte(for: input) {
            scrollOffset = 0
            model?.send(byte)
            setNeedsDisplay()
            return
        }
        if let sequence = TerminalInputEncoder.specialKey(
            input: input, modifiers: modifiers) {
            scrollOffset = 0
            model?.send(sequence)
            setNeedsDisplay()
        }
    }

    @objc private func handleCopyCommand(_ sender: Any?) {
        if let text = selectedText(), !text.isEmpty {
            UIPasteboard.general.string = text
        }
    }

    @objc private func handlePasteCommand(_ sender: Any?) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        scrollOffset = 0
        selectionAnchor = nil
        selectionHead = nil
        model?.send(TerminalInputEncoder.normalizedText(text))
        setNeedsDisplay()
    }

    @objc private func handleSelectAllCommand(_ sender: Any?) {
        guard let model else { return }
        let grid = model.terminal.grid
        let totalRows = grid.scrollbackLen + grid.rows
        guard totalRows > 0, grid.cols > 0 else { return }
        selectionAnchor = GridPoint(row: 0, col: 0)
        selectionHead = GridPoint(row: totalRows - 1, col: grid.cols - 1)
        setNeedsDisplay()
    }
}

/// Terminal input traits: like the code editor, the terminal is not
/// prose — autocorrection/smart punctuation must never rewrite shell
/// input or escape sequences.
extension TerminalRenderView: UITextInputTraits {
    var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
    var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
    var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
    var smartDashesType: UITextSmartDashesType { get { .no } set {} }
    var smartInsertDeleteType: UITextSmartInsertDeleteType { get { .no } set {} }
    var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
    var textContentType: UITextContentType? { get { nil } set {} }
    var keyboardType: UIKeyboardType { get { .default } set {} }
    var keyboardAppearance: UIKeyboardAppearance { get { .dark } set {} }
}

/// SwiftUI wrapper around `TerminalRenderView`.
struct TerminalCanvas: UIViewRepresentable {
    let model: RemoteTerminalModel
    let palette: TerminalPalette
    let font: UIFont
    let revision: Int

    func makeUIView(context: Context) -> TerminalRenderView {
        let view = TerminalRenderView()
        view.configure(model: model, palette: palette, font: font)
        return view
    }

    func updateUIView(_ uiView: TerminalRenderView, context: Context) {
        uiView.configure(model: model, palette: palette, font: font)
        uiView.terminalUpdated()
    }
}
