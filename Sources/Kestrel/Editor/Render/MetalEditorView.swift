import CoreText
import Metal
import QuartzCore
import UIKit
import os

/// Editable Metal editor surface: a `UIView` backed by `CAMetalLayer`
/// that walks the encoded display list (`DisplayListCodec`) each
/// vsync and draws rects, glyph runs and the caret with Metal.
///
/// Frame pacing uses `CADisplayLink` with a preferred frame-rate
/// range up to 120 Hz (ProMotion); the link only encodes a frame when
/// something changed (edit, scroll, selection, caret blink, resize),
/// and edits/caret moves carry damage rects so unchanged regions of
/// the retained backing texture are never redrawn.
///
/// Editing surface: `UITextInput` + `UIKeyInput` (software keyboard,
/// dictation, predictive text), hardware-keyboard commands (arrows,
/// shift-extend, Cmd+↑/↓, Home/End, Cmd+A), tap-to-place caret,
/// drag-to-select, two-finger pan scrolling, and Copy/Cut/Paste via
/// the edit menu. Engine semantics (rope, selections, undo tree) stay
/// in kestrel-core; this view owns the current text until the C ABI
/// grows a read-back/edit surface, and reports every change through
/// `onTextChange` for the SwiftUI model to persist.
///
/// Accessibility: the view is a single accessibility element whose
/// label/value announce the document and caret line/column; the font
/// tracks Dynamic Type (`preferredContentSizeCategory`).
public final class MetalEditorView: UIView {
    /// Called after every text/caret change performed in the view:
    /// `(newText, caretCharacterIndex)`.
    public var onTextChange: ((String, Int) -> Void)?

    /// The document text. Setting it programmatically (SwiftUI binding)
    /// preserves the caret/scroll position as far as possible and
    /// requests a full redraw.
    public var text: String = "" {
        didSet {
            caretCharIndex = min(caretCharIndex, text.count)
            if let anchor = selectionAnchor {
                selectionAnchor = min(anchor, text.count)
            }
            clampScrollOffset()
            // Edit transactions set `text` too, but request their own
            // line-band damage below; only external sets force full.
            if !suppressTextRedraw {
                requestRedraw(.full)
            }
        }
    }

    public private(set) var caretCharIndex: Int = 0
    /// Anchor of a selection drag / shift-extend, in character
    /// indices; nil means a collapsed caret.
    public private(set) var selectionAnchor: Int?
    public private(set) var scrollOffset: CGPoint = .zero

    /// Whether a Metal device is available (the SwiftUI host falls
    /// back to `TextEditor` when it is not).
    public static var isMetalAvailable: Bool {
        MTLCreateSystemDefaultDevice() != nil
    }

    /// The frame builder that turns text into display-list primitives.
    public let builder = EditorFrameBuilder()
    public var theme: EditorFrameBuilder.Theme = .kestrelNight {
        didSet { requestRedraw(.full) }
    }

    // MARK: - Private state

    private let renderer: MetalDisplayListRenderer?
    private var displayLink: CADisplayLink?
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "EditorRender")
    private var uiFont: UIFont
    private var fontMetrics: EditorFontMetrics
    private var needsFrame = true
    private var pendingDamage: [DisplayListDamageRect] = []
    private var fullRedrawPending = true
    private var caretBlinkVisible = true
    private var cachedContentSize: CGSize = .zero
    private var cachedContentText: String?
    private var suppressTextRedraw = false
    var markedTextRange16: Range<Int>?

    private enum RedrawRequest {
        case full
        case damage([DisplayListDamageRect])
    }

    // MARK: - Init / layer

    public init(text: String = "") {
        let device = MTLCreateSystemDefaultDevice()
        renderer = device.flatMap { MetalDisplayListRenderer(device: $0) }
        uiFont = MetalEditorView.makeEditorFont()
        fontMetrics = EditorFontMetrics.metrics(for: MetalEditorView.ctFont(from: uiFont))
        super.init(frame: .zero)
        self.text = text
        isAccessibilityElement = true
        accessibilityTraits = [.staticText]
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        addGestureRecognizer(pan)
        if #available(iOS 16.0, *) {
            addInteraction(UIEditMenuInteraction(delegate: self))
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(contentSizeCategoryChanged),
            name: UIContentSizeCategory.didChangeNotification, object: nil)
        updateAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MetalEditorView is created programmatically")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        displayLink?.invalidate()
    }

    public override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    public override var canBecomeFirstResponder: Bool { true }

    static func makeEditorFont() -> UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: 17, weight: .regular)
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: base)
    }

    static func ctFont(from font: UIFont) -> CTFont {
        CTFontCreateWithFontDescriptor(
            font.fontDescriptor as CTFontDescriptor, font.pointSize, nil)
    }

    private var ctFont: CTFont { Self.ctFont(from: uiFont) }

    private var displayScale: CGFloat {
        contentScaleFactor > 0 ? contentScaleFactor : window?.screen.scale ?? 2
    }

    // MARK: - Layout & display link

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let metalLayer, let renderer {
            metalLayer.device = renderer.device
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.framebufferOnly = false
            metalLayer.drawableSize = CGSize(
                width: max(1, bounds.width * displayScale),
                height: max(1, bounds.height * displayScale))
        }
        clampScrollOffset()
        requestRedraw(.full)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
        } else if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(displayLinkFired(_:)))
            // ProMotion: ask for up to 120 Hz, preferring it; the OS
            // still drops to lower rates when nothing is animating.
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 30, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        // Caret blink at ~1.9 Hz: toggle damage for this tick only.
        let blinkPhase = Int(link.timestamp / 0.53) % 2 == 0
        if blinkPhase != caretBlinkVisible {
            caretBlinkVisible = blinkPhase
            requestRedraw(.damage([caretDamageRect()]))
        }
        guard needsFrame, let renderer, let metalLayer,
              bounds.width > 0, bounds.height > 0,
              let drawable = metalLayer.nextDrawable()
        else { return }

        let interval = signposter.beginInterval("EditorFrame")
        defer {
            signposter.endInterval("EditorFrame", interval)
            needsFrame = false
            pendingDamage.removeAll()
            fullRedrawPending = false
        }

        let damage = fullRedrawPending ? [] : pendingDamage
        let frame = builder.build(
            text: text,
            viewportSize: bounds.size,
            scrollOffset: scrollOffset,
            caretCharIndex: caretCharIndex,
            selection: selectedRange,
            font: ctFont,
            metrics: fontMetrics,
            theme: theme,
            damage: damage)
        guard let blob = try? DisplayListCodec.encode(frame) else { return }
        let c = displayListColorComponents(theme.background)
        renderer.renderToDrawable(
            frameBytes: blob,
            drawable: drawable,
            font: ctFont,
            scale: displayScale,
            clearColor: MTLClearColor(red: Double(c.r), green: Double(c.g),
                                      blue: Double(c.b), alpha: Double(c.a)))
    }

    private func requestRedraw(_ request: RedrawRequest) {
        switch request {
        case .full:
            fullRedrawPending = true
            needsFrame = true
        case .damage(let rects):
            if !fullRedrawPending {
                pendingDamage.append(contentsOf: rects)
            }
            needsFrame = true
        }
    }

    // MARK: - Scrolling & content size

    private func currentContentSize() -> CGSize {
        if cachedContentText != text {
            cachedContentText = text
            cachedContentSize = builder.contentSize(text: text, metrics: fontMetrics)
        }
        return cachedContentSize
    }

    private func clampScrollOffset() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let content = currentContentSize()
        let maxX = max(0, content.width - bounds.width)
        let maxY = max(0, content.height - bounds.height)
        scrollOffset = CGPoint(x: min(max(scrollOffset.x, 0), maxX),
                               y: min(max(scrollOffset.y, 0), maxY))
    }

    @objc private func handleScrollPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        scrollOffset = CGPoint(x: scrollOffset.x - translation.x,
                               y: scrollOffset.y - translation.y)
        clampScrollOffset()
        gesture.setTranslation(.zero, in: self)
        requestRedraw(.full)
    }

    // MARK: - Touch: tap-to-place, drag-to-select

    private var dragSelectionStart: Int?
    private var touchSequence: [UITouch: Void] = [:]

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        for touch in touches { touchSequence[touch] = () }
        becomeFirstResponder()
        guard touchSequence.count == 1, let touch = touches.first else { return }
        let index = charIndex(forPoint: touch.location(in: self))
        dragSelectionStart = index
        setCaret(index, anchor: index)
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        // A second finger means the user is pan-scrolling, not selecting.
        guard touchSequence.count == 1, let touch = touches.first,
              let anchor = dragSelectionStart
        else { return }
        let index = charIndex(forPoint: touch.location(in: self))
        setCaret(index, anchor: anchor)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        for touch in touches { touchSequence.removeValue(forKey: touch) }
        if touchSequence.isEmpty {
            dragSelectionStart = nil
            // A plain tap collapses the selection to the caret.
            if let anchor = selectionAnchor, anchor == caretCharIndex {
                selectionAnchor = nil
                setCaret(caretCharIndex, anchor: nil, alreadyReported: true)
            }
        }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        for touch in touches { touchSequence.removeValue(forKey: touch) }
        if touchSequence.isEmpty { dragSelectionStart = nil }
    }

    func charIndex(forPoint point: CGPoint) -> Int {
        let metrics = fontMetrics
        let line = Int(floor((point.y + scrollOffset.y - builder.contentInsetTop) / metrics.lineHeight))
        let column = Double(point.x + scrollOffset.x - builder.contentInsetLeft) / metrics.charAdvance
        return builder.charIndex(forLine: line, displayColumn: column, in: text)
    }

    // MARK: - Caret / selection mutation

    /// The selected character range (collapsed at the caret when there
    /// is no anchor).
    public var selectedRange: Range<Int> {
        guard let anchor = selectionAnchor else { return caretCharIndex..<caretCharIndex }
        return min(anchor, caretCharIndex)..<max(anchor, caretCharIndex)
    }

    private func caretDamageRect() -> DisplayListDamageRect {
        let rect = builder.caretRect(text: text, caretCharIndex: caretCharIndex,
                                     scrollOffset: scrollOffset, metrics: fontMetrics)
        // Pad horizontally so the previous caret pixels are repainted.
        let padded = rect.insetBy(dx: -2, dy: 0)
        return DisplayListDamageRect(x: Float(padded.minX), y: Float(padded.minY),
                                     w: Float(padded.width), h: Float(padded.height))
    }

    private func selectionDamageRects() -> [DisplayListDamageRect] {
        let range = selectedRange
        guard range.lowerBound < range.upperBound else { return [] }
        let metrics = fontMetrics
        let lines = builder.splitLines(text)
        var rects: [DisplayListDamageRect] = []
        for (i, line) in lines.enumerated() {
            let lineEnd = line.startCharIndex + line.text.count
            guard range.lowerBound <= lineEnd, range.upperBound > line.startCharIndex else { continue }
            let y = builder.contentInsetTop + CGFloat(i) * metrics.lineHeight - scrollOffset.y
            rects.append(DisplayListDamageRect(
                x: 0, y: Float(y), w: Float(bounds.width), h: Float(metrics.lineHeight)))
        }
        return rects
    }

    private func setCaret(_ index: Int, anchor: Int?, alreadyReported: Bool = false) {
        let oldCaretDamage = caretDamageRect()
        let oldSelectionDamage = selectionDamageRects()
        caretCharIndex = max(0, min(index, text.count))
        selectionAnchor = anchor.map { max(0, min($0, text.count)) }
        requestRedraw(.damage([oldCaretDamage, caretDamageRect()] + oldSelectionDamage + selectionDamageRects()))
        updateAccessibility()
        if !alreadyReported {
            onTextChange?(text, caretCharIndex)
        }
    }

    /// Applies one edit transaction (replace `range` with `insertion`),
    /// damages only the changed lines, registers undo, and notifies.
    private func applyEdit(range: Range<Int>, insertion: String, registerUndo: Bool = true) {
        let oldText = text
        let lower = max(0, min(range.lowerBound, oldText.count))
        let upper = max(lower, min(range.upperBound, oldText.count))
        var newText = ""
        newText.reserveCapacity(oldText.count - (upper - lower) + insertion.count)
        newText += oldText.prefix(lower)
        newText += insertion
        newText += oldText.suffix(oldText.count - upper)
        let newCaret = lower + insertion.count

        suppressTextRedraw = true
        text = newText
        suppressTextRedraw = false
        caretCharIndex = newCaret
        selectionAnchor = nil
        cachedContentText = nil
        clampScrollOffset()

        let damage = builder.damageRects(oldText: oldText, newText: newText,
                                         viewportSize: bounds.size,
                                         scrollOffset: scrollOffset, metrics: fontMetrics)
        if damage.isEmpty {
            requestRedraw(.full)
        } else {
            requestRedraw(.damage(damage))
        }
        updateAccessibility()
        onTextChange?(newText, newCaret)

        if registerUndo {
            let before = Snapshot(text: oldText, caret: lower, anchor: nil)
            let after = Snapshot(text: newText, caret: newCaret, anchor: nil)
            registerUndoable(from: before, to: after)
        }
    }

    private struct Snapshot {
        var text: String
        var caret: Int
        var anchor: Int?
    }

    private func registerUndoable(from before: Snapshot, to after: Snapshot) {
        let undoManager = self.undoManager
        undoManager?.registerUndo(withTarget: self) { view in
            view.restore(before, registerInverse: after)
        }
        undoManager?.setActionName(after.text == before.text ? "Edit" : "Text")
    }

    private func restore(_ snapshot: Snapshot, registerInverse inverse: Snapshot) {
        text = snapshot.text
        caretCharIndex = snapshot.caret
        selectionAnchor = snapshot.anchor
        cachedContentText = nil
        clampScrollOffset()
        requestRedraw(.full)
        updateAccessibility()
        onTextChange?(text, caretCharIndex)
        registerUndoable(from: inverse, to: snapshot)
    }

    // MARK: - Dynamic Type

    @objc private func contentSizeCategoryChanged() {
        uiFont = Self.makeEditorFont()
        fontMetrics = EditorFontMetrics.metrics(for: ctFont)
        renderer?.atlas.reset()
        cachedContentText = nil
        requestRedraw(.full)
    }

    private func updateAccessibility() {
        let (line, column) = builder.lineAndCharacterColumn(forCharIndex: caretCharIndex, in: text)
        accessibilityLabel = "Editor"
        accessibilityValue = "Line \(line + 1), column \(column + 1)"
        accessibilityHint = "Double-tap to edit. Drag to select text."
    }

    // MARK: - UIKeyInput

    public var hasText: Bool { !selectedRange.isEmpty || caretCharIndex > 0 }

    public func insertText(_ textToInsert: String) {
        let insertion = textToInsert.replacingOccurrences(of: "\r\n", with: "\n")
        applyEdit(range: selectedRange, insertion: insertion)
    }

    public func deleteBackward() {
        let range = selectedRange
        if !range.isEmpty {
            applyEdit(range: range, insertion: "")
        } else if caretCharIndex > 0 {
            applyEdit(range: (caretCharIndex - 1)..<caretCharIndex, insertion: "")
        }
    }

    // MARK: - Hardware keyboard commands

    public override var keyCommands: [UIKeyCommand]? {
        let left = UIKeyCommand.inputLeftArrow
        let right = UIKeyCommand.inputRightArrow
        let up = UIKeyCommand.inputUpArrow
        let down = UIKeyCommand.inputDownArrow
        return [
            Self.keyCommand(title: "Move Left", input: left, action: #selector(moveLeft(_:))),
            Self.keyCommand(title: "Extend Selection Left", input: left, modifiers: .shift, action: #selector(moveLeft(_:))),
            Self.keyCommand(title: "Move Right", input: right, action: #selector(moveRight(_:))),
            Self.keyCommand(title: "Extend Selection Right", input: right, modifiers: .shift, action: #selector(moveRight(_:))),
            Self.keyCommand(title: "Move Up", input: up, action: #selector(moveUp(_:))),
            Self.keyCommand(title: "Extend Selection Up", input: up, modifiers: .shift, action: #selector(moveUp(_:))),
            Self.keyCommand(title: "Move Down", input: down, action: #selector(moveDown(_:))),
            Self.keyCommand(title: "Extend Selection Down", input: down, modifiers: .shift, action: #selector(moveDown(_:))),
            Self.keyCommand(title: "Start of Document", input: up, modifiers: .command, action: #selector(moveToDocumentStart(_:))),
            Self.keyCommand(title: "End of Document", input: down, modifiers: .command, action: #selector(moveToDocumentEnd(_:))),
            Self.keyCommand(title: "Start of Line", input: "\u{F729}", action: #selector(moveToLineStart(_:))),
            Self.keyCommand(title: "End of Line", input: "\u{F72B}", action: #selector(moveToLineEnd(_:))),
            Self.keyCommand(title: "Select All", input: "a", modifiers: .command, action: #selector(selectAll(_:))),
            Self.keyCommand(title: "Delete Forward", input: "\u{F728}", action: #selector(deleteForward(_:))),
            Self.keyCommand(title: "Word Left", input: left, modifiers: .alternate, action: #selector(moveWordLeft(_:))),
            Self.keyCommand(title: "Word Right", input: right, modifiers: .alternate, action: #selector(moveWordRight(_:))),
        ]
    }

    private static func keyCommand(title: String, input: String,
                                   modifiers: UIKeyModifierFlags = [],
                                   action: Selector) -> UIKeyCommand {
        UIKeyCommand(
            title: title, image: nil, action: action, input: input,
            modifierFlags: modifiers, propertyList: nil, alternates: [],
            discoverabilityTitle: title, attributes: [], state: .off)
    }

    private func extendAnchorIfNeeded(from sender: UIKeyCommand?) -> Int? {
        if sender?.modifierFlags.contains(.shift) == true {
            return selectionAnchor ?? caretCharIndex
        }
        return nil
    }

    @objc private func moveLeft(_ sender: UIKeyCommand?) {
        let anchor = extendAnchorIfNeeded(from: sender)
        if anchor == nil, !selectedRange.isEmpty, sender?.modifierFlags.contains(.shift) != true {
            setCaret(selectedRange.lowerBound, anchor: nil)
        } else {
            setCaret(max(0, caretCharIndex - 1), anchor: anchor)
        }
    }

    @objc private func moveRight(_ sender: UIKeyCommand?) {
        let anchor = extendAnchorIfNeeded(from: sender)
        if anchor == nil, !selectedRange.isEmpty, sender?.modifierFlags.contains(.shift) != true {
            setCaret(selectedRange.upperBound, anchor: nil)
        } else {
            setCaret(min(text.count, caretCharIndex + 1), anchor: anchor)
        }
    }

    @objc private func moveUp(_ sender: UIKeyCommand?) {
        moveVertically(by: -1, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func moveDown(_ sender: UIKeyCommand?) {
        moveVertically(by: 1, anchor: extendAnchorIfNeeded(from: sender))
    }

    private func moveVertically(by delta: Int, anchor: Int?) {
        let (line, column) = builder.lineAndDisplayColumn(forCharIndex: caretCharIndex, in: text)
        let target = builder.charIndex(forLine: line + delta, displayColumn: Double(column), in: text)
        setCaret(target, anchor: anchor)
    }

    @objc private func moveToDocumentStart(_ sender: UIKeyCommand?) {
        setCaret(0, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func moveToDocumentEnd(_ sender: UIKeyCommand?) {
        setCaret(text.count, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func moveToLineStart(_ sender: UIKeyCommand?) {
        let (line, _) = builder.lineAndCharacterColumn(forCharIndex: caretCharIndex, in: text)
        let lines = builder.splitLines(text)
        setCaret(lines[max(0, min(line, lines.count - 1))].startCharIndex,
                 anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func moveToLineEnd(_ sender: UIKeyCommand?) {
        let (line, _) = builder.lineAndCharacterColumn(forCharIndex: caretCharIndex, in: text)
        let lines = builder.splitLines(text)
        let target = lines[max(0, min(line, lines.count - 1))]
        setCaret(target.startCharIndex + target.text.count,
                 anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func moveWordLeft(_ sender: UIKeyCommand?) {
        var index = caretCharIndex
        let chars = Array(text)
        while index > 0, chars[index - 1].isWhitespace { index -= 1 }
        while index > 0, !chars[index - 1].isWhitespace { index -= 1 }
        setCaret(index, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func moveWordRight(_ sender: UIKeyCommand?) {
        var index = caretCharIndex
        let chars = Array(text)
        while index < chars.count, chars[index].isWhitespace { index += 1 }
        while index < chars.count, !chars[index].isWhitespace { index += 1 }
        setCaret(index, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc private func deleteForward(_ sender: UIKeyCommand?) {
        let range = selectedRange
        if !range.isEmpty {
            applyEdit(range: range, insertion: "")
        } else if caretCharIndex < text.count {
            applyEdit(range: caretCharIndex..<(caretCharIndex + 1), insertion: "")
        }
    }

    @objc public override func selectAll(_ sender: Any?) {
        setCaret(text.count, anchor: 0)
    }

    // MARK: - Clipboard (edit menu actions)

    @objc public override func copy(_ sender: Any?) {
        let range = selectedRange
        guard range.lowerBound < range.upperBound else { return }
        UIPasteboard.general.string = String(text.prefix(range.upperBound).suffix(range.count))
    }

    @objc public override func cut(_ sender: Any?) {
        copy(sender)
        applyEdit(range: selectedRange, insertion: "")
    }

    @objc public override func paste(_ sender: Any?) {
        guard let pasted = UIPasteboard.general.string else { return }
        applyEdit(range: selectedRange, insertion: pasted)
    }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): return !selectedRange.isEmpty
        case #selector(cut(_:)): return !selectedRange.isEmpty
        case #selector(paste(_:)): return UIPasteboard.general.hasStrings
        case #selector(selectAll(_:)): return true
        case #selector(deleteForward(_:)): return true
        default: return super.canPerformAction(action, withSender: sender)
        }
    }
}

// MARK: - UTF-16 ↔ character-index conversion

extension MetalEditorView {
    func utf16Offset(forCharIndex charIndex: Int) -> Int {
        text.prefix(max(0, min(charIndex, text.count))).utf16.count
    }

    func charIndex(forUTF16Offset offset: Int) -> Int {
        var units = 0
        for (index, ch) in text.enumerated() {
            let width = String(ch).utf16.count
            if units + width > offset { return index }
            units += width
        }
        return text.count
    }

    func substring(utf16Range range: Range<Int>) -> String {
        let lower = charIndex(forUTF16Offset: range.lowerBound)
        let upper = charIndex(forUTF16Offset: range.upperBound)
        guard lower < upper else { return "" }
        return String(text.prefix(upper).suffix(upper - lower))
    }

    func charRange(forUTF16Range range: Range<Int>) -> Range<Int> {
        charIndex(forUTF16Offset: range.lowerBound)..<charIndex(forUTF16Offset: range.upperBound)
    }

    /// Font metrics for the `UITextInput` bridge in a sibling file.
    var currentFontMetrics: EditorFontMetrics { fontMetrics }

    func applyCaretSelection(index: Int, anchor: Int?) {
        setCaret(index, anchor: anchor)
    }

    func performEdit(range: Range<Int>, insertion: String) {
        applyEdit(range: range, insertion: insertion)
    }
}

// MARK: - Edit menu

extension MetalEditorView: UIEditMenuInteractionDelegate {
    public func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        let copy = UICommand(title: "Copy", image: nil, action: #selector(copy(_:)), propertyList: nil)
        let cut = UICommand(title: "Cut", image: nil, action: #selector(cut(_:)), propertyList: nil)
        let paste = UICommand(title: "Paste", image: nil, action: #selector(paste(_:)), propertyList: nil)
        let selectAllItem = UICommand(title: "Select All", image: nil, action: #selector(selectAll(_:)), propertyList: nil)
        return UIMenu(children: [copy, cut, paste, selectAllItem])
    }
}
