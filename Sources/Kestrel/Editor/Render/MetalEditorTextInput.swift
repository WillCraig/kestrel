import UIKit

/// `UITextPosition` carrying a UTF-16 offset (the unit `UITextInput`
/// speaks). Positions are immutable value snapshots.
final class EditorTextPosition: UITextPosition {
    let offset16: Int

    init(offset16: Int) {
        self.offset16 = offset16
        super.init()
    }
}

/// `UITextRange` over UTF-16 offsets. `start`/`end` are derived
/// positions; `isEmpty` follows the protocol contract.
final class EditorTextRange: UITextRange {
    let startOffset16: Int
    let endOffset16: Int

    init(startOffset16: Int, endOffset16: Int) {
        self.startOffset16 = min(startOffset16, endOffset16)
        self.endOffset16 = max(startOffset16, endOffset16)
        super.init()
    }

    override var start: UITextPosition {
        EditorTextPosition(offset16: startOffset16)
    }

    override var end: UITextPosition {
        EditorTextPosition(offset16: endOffset16)
    }

    override var isEmpty: Bool { startOffset16 == endOffset16 }
}

/// `UITextSelectionRect` backed by a stored rect (used by the system
/// to draw selection-related affordances; our own selection is drawn
/// by Metal as display-list rects).
final class EditorSelectionRect: UITextSelectionRect {
    private let storedRect: CGRect
    private let starts: Bool
    private let ends: Bool

    init(rect: CGRect, containsStart: Bool, containsEnd: Bool) {
        storedRect = rect
        starts = containsStart
        ends = containsEnd
        super.init()
    }

    override var rect: CGRect { storedRect }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var containsStart: Bool { starts }
    override var containsEnd: Bool { ends }
    override var isVertical: Bool { false }
}

// MARK: - UITextInput

extension MetalEditorView: UITextInput {
    /// Stored, not discarded (#3 stubbed this to nil): the system
    /// installs a delegate to coordinate IME/dictation sessions and
    /// expects `textDidChange`/`selectionDidChange` callbacks, which
    /// the view forwards from its edit/caret paths (issue #4).
    public var inputDelegate: UITextInputDelegate? {
        get { storedInputDelegate }
        set { storedInputDelegate = newValue }
    }

    public var selectedTextRange: UITextRange? {
        get {
            let range = selectedRange
            return EditorTextRange(
                startOffset16: utf16Offset(forCharIndex: range.lowerBound),
                endOffset16: utf16Offset(forCharIndex: range.upperBound))
        }
        set {
            if let newValue {
                setSelectedTextRange(newValue)
            }
        }
    }

    public func setSelectedTextRange(_ range: UITextRange?) {
        // An externally requested selection ends any composition
        // (committing its text); selection changes *inside* marked
        // text arrive via `setMarkedText`'s selected-range parameter.
        commitMarkedTextIfNeeded()
        guard let range = range as? EditorTextRange else { return }
        let lower = charIndex(forUTF16Offset: range.startOffset16)
        let upper = charIndex(forUTF16Offset: range.endOffset16)
        if lower == upper {
            setCaretFromTextInput(upper, anchor: nil)
        } else {
            setCaretFromTextInput(upper, anchor: lower)
        }
    }

    public var markedTextRange: UITextRange? {
        guard let markedTextRange16 else { return nil }
        return EditorTextRange(
            startOffset16: markedTextRange16.lowerBound,
            endOffset16: markedTextRange16.upperBound)
    }

    public var markedTextStyle: [NSAttributedString.Key: Any]? { get { nil } set {} }

    public var beginningOfDocument: UITextPosition {
        EditorTextPosition(offset16: 0)
    }

    public var endOfDocument: UITextPosition {
        EditorTextPosition(offset16: utf16Offset(forCharIndex: text.count))
    }

    public func text(in range: UITextRange) -> String? {
        guard let range = range as? EditorTextRange else { return nil }
        return substring(utf16Range: range.startOffset16..<range.endOffset16)
    }

    public func replace(_ range: UITextRange, withText textToInsert: String) {
        guard let range = range as? EditorTextRange else { return }
        // Committing first leaves the text unchanged (the composition
        // is already applied), so the caller's range stays valid and
        // the composition becomes its own undo step.
        commitMarkedTextIfNeeded()
        applyEditFromTextInput(
            charRange: charRange(forUTF16Range: range.startOffset16..<range.endOffset16),
            insertion: textToInsert)
    }

    public func setMarkedText(_ string: String?, selectedRange selectedRange16: NSRange) {
        // Marked text (IME composition, dictation preview) is owned by
        // the attached NativeEditorDocument's single Editor: each
        // update replaces the previously marked span (never appends)
        // without an undo branch; the single undo step lands at commit.
        guard let document, !document.isPreviewOnly else { return }
        guard let string else {
            cancelMarkedText()
            return
        }
        notifyTextInputDelegateTextWillChange()
        notifyTextInputDelegateSelectionWillChange()
        do {
            _ = try document.updateMarkedComposition(
                with: string, selectedRange16: selectedRange16)
        } catch {
            return
        }
        // The document change observer refreshes caches, selection,
        // accessibility, overlays, delegate did-change notifications
        // and redraw. Marked composition deliberately does not sync to
        // the Vim mirror until commit.
    }

    public func unmarkText() {
        commitMarkedTextIfNeeded()
    }

    public func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let pos = position as? EditorTextPosition else { return nil }
        // `offset` is in UTF-16 units from `position`; negatives clamp,
        // and the result snaps to a character boundary so it can never
        // land between the surrogates of an emoji (issue #4).
        let target16 = max(0, min(pos.offset16 + offset, utf16Offset(forCharIndex: text.count)))
        return EditorTextPosition(offset16: utf16Map.snappedUTF16Offset(target16))
    }

    public func position(from position: UITextPosition, in direction: UITextLayoutDirection,
                         offset: Int) -> UITextPosition? {
        guard let pos = position as? EditorTextPosition else { return nil }
        let step = direction == .left || direction == .up ? -1 : 1
        let charIndex = charIndex(forUTF16Offset: pos.offset16)
        let targetChar: Int
        if direction == .up || direction == .down {
            // `charIndex(forDisplayRow:displayColumn:)` speaks
            // tab-expanded display columns; keep the caret's visual
            // column across vertical moves.
            let (line, column) = builder.lineAndDisplayColumn(forCharIndex: charIndex, in: text)
            let map = foldMap
            let displayRow = map.displayRow(forLogicalLine: line) ?? line
            let targetRow = max(0, min(
                displayRow + step * offset, max(0, map.displayRowCount - 1)))
            targetChar = builder.charIndex(
                forDisplayRow: targetRow, displayColumn: Double(column),
                in: text, foldMap: map)
        } else {
            targetChar = max(0, min(charIndex + step * offset, text.count))
        }
        return EditorTextPosition(offset16: utf16Offset(forCharIndex: targetChar))
    }

    public func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let lhs = position as? EditorTextPosition,
              let rhs = other as? EditorTextPosition
        else { return .orderedSame }
        if lhs.offset16 < rhs.offset16 { return .orderedAscending }
        if lhs.offset16 > rhs.offset16 { return .orderedDescending }
        return .orderedSame
    }

    public func offset(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let from = fromPosition as? EditorTextPosition,
              let to = toPosition as? EditorTextPosition
        else { return 0 }
        return to.offset16 - from.offset16
    }

    public func textRange(from fromPosition: UITextPosition,
                          to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? EditorTextPosition,
              let to = toPosition as? EditorTextPosition
        else { return nil }
        return EditorTextRange(startOffset16: from.offset16, endOffset16: to.offset16)
    }

    public func characterRange(byExtending position: UITextPosition,
                               in direction: UITextLayoutDirection) -> UITextRange? {
        guard let pos = position as? EditorTextPosition else { return nil }
        let at = charIndex(forUTF16Offset: pos.offset16)
        let start = direction == .left || direction == .up ? max(0, at - 1) : at
        let end = min(start + 1, text.count)
        guard start < end else { return nil }
        return EditorTextRange(
            startOffset16: utf16Offset(forCharIndex: start),
            endOffset16: utf16Offset(forCharIndex: end))
    }

    public func position(within range: UITextRange,
                         farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let range = range as? EditorTextRange else { return nil }
        let offset = direction == .left || direction == .up ? range.startOffset16 : range.endOffset16
        return EditorTextPosition(offset16: offset)
    }

    public func baseWritingDirection(for position: UITextPosition,
                                     in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    public func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {
        // The editor view is left-to-right only; nothing to apply.
    }

    public func closestPosition(to point: CGPoint) -> UITextPosition? {
        EditorTextPosition(offset16: utf16Offset(forCharIndex: charIndex(forPoint: point)))
    }

    public func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let range = range as? EditorTextRange else { return nil }
        let candidate = charIndex(forPoint: point)
        let lower = charIndex(forUTF16Offset: range.startOffset16)
        let upper = charIndex(forUTF16Offset: range.endOffset16)
        let clamped = max(lower, min(candidate, upper))
        return EditorTextPosition(offset16: utf16Offset(forCharIndex: clamped))
    }

    public func characterRange(at point: CGPoint) -> UITextRange? {
        let at = charIndex(forPoint: point)
        guard at < text.count else { return nil }
        return EditorTextRange(
            startOffset16: utf16Offset(forCharIndex: at),
            endOffset16: utf16Offset(forCharIndex: at + 1))
    }

    public func firstRect(for range: UITextRange) -> CGRect {
        guard let range = range as? EditorTextRange else { return .zero }
        return rect(forUTF16Range: range.startOffset16..<range.endOffset16)
    }

    public func caretRect(for position: UITextPosition) -> CGRect {
        guard let pos = position as? EditorTextPosition else { return .zero }
        let charIndex = charIndex(forUTF16Offset: pos.offset16)
        return builder.caretRect(text: text, caretCharIndex: charIndex,
                                 scrollOffset: scrollOffset,
                                 metrics: currentFontMetrics, theme: theme,
                                 foldMap: foldMap)
    }

    public func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let range = range as? EditorTextRange else { return [] }
        let charRange = charRange(forUTF16Range: range.startOffset16..<range.endOffset16)
        guard charRange.lowerBound < charRange.upperBound else {
            return [EditorSelectionRect(rect: caretRect(for: range.start),
                                        containsStart: true, containsEnd: true)]
        }
        let metrics = currentFontMetrics
        let lines = builder.splitLines(text)
        let map = foldMap
        var rects: [UITextSelectionRect] = []
        for (i, line) in lines.enumerated() {
            if map.hasFolds, map.isHidden(i) { continue }
            let lineEnd = line.startCharIndex + line.text.count
            let lo = max(charRange.lowerBound, line.startCharIndex)
            let hi = min(charRange.upperBound, lineEnd)
            guard lo < hi else { continue }
            let (_, startCol) = builder.lineAndDisplayColumn(forCharIndex: lo, in: text)
            let (_, endCol) = builder.lineAndDisplayColumn(forCharIndex: hi, in: text)
            let row = map.displayRow(forLogicalLine: i) ?? i
            let rect = CGRect(
                x: builder.textLeftInset(
                    lineCount: lines.count,
                    metrics: metrics, theme: theme)
                    + CGFloat(startCol) * metrics.charAdvance - scrollOffset.x,
                y: builder.contentInsetTop + CGFloat(row) * metrics.lineHeight - scrollOffset.y,
                width: max(metrics.charAdvance, CGFloat(endCol - startCol) * metrics.charAdvance),
                height: metrics.lineHeight)
            rects.append(EditorSelectionRect(
                rect: rect,
                containsStart: lo == charRange.lowerBound,
                containsEnd: hi == charRange.upperBound))
        }
        return rects
    }

    public var tokenizer: UITextInputTokenizer {
        UITextInputStringTokenizer(textInput: self)
    }

    // MARK: - Bridges into the view's edit/selection core

    func rect(forUTF16Range range: Range<Int>) -> CGRect {
        let lower = charIndex(forUTF16Offset: range.lowerBound)
        let upper = charIndex(forUTF16Offset: range.upperBound)
        let metrics = currentFontMetrics
        let map = foldMap
        let (startLine, startCol) = builder.lineAndDisplayColumn(forCharIndex: lower, in: text)
        let (endLine, endCol) = builder.lineAndDisplayColumn(forCharIndex: upper, in: text)
        let startRow = map.displayRow(forLogicalLine: startLine) ?? startLine
        let endRow = map.displayRow(forLogicalLine: endLine) ?? endLine
        let lines = builder.splitLines(text)
        let lastLineEndCol: Int = {
            guard let last = lines.last else { return 0 }
            return builder.lineAndDisplayColumn(
                forCharIndex: last.startCharIndex + last.text.count, in: text).column
        }()
        let x = builder.textLeftInset(
            lineCount: lines.count, metrics: metrics, theme: theme)
            + CGFloat(startCol) * metrics.charAdvance - scrollOffset.x
        let width: CGFloat
        if startRow == endRow {
            width = max(metrics.charAdvance, CGFloat(endCol - startCol) * metrics.charAdvance)
        } else {
            return CGRect(
                x: builder.textLeftInset(
                    lineCount: lines.count, metrics: metrics, theme: theme) - scrollOffset.x,
                y: builder.contentInsetTop + CGFloat(startRow) * metrics.lineHeight - scrollOffset.y,
                width: max(1, CGFloat(lastLineEndCol) * metrics.charAdvance),
                height: CGFloat(endRow - startRow + 1) * metrics.lineHeight)
        }
        return CGRect(
            x: x,
            y: builder.contentInsetTop + CGFloat(startRow) * metrics.lineHeight - scrollOffset.y,
            width: width, height: metrics.lineHeight)
    }

    func setCaretFromTextInput(_ index: Int, anchor: Int?) {
        // Mirrors the private setCaret path: move, damage, notify.
        // Routed through applyCaretSelection so both stay in sync.
        applyCaretSelection(index: index, anchor: anchor)
    }

    func applyEditFromTextInput(charRange range: Range<Int>, insertion: String) {
        performEdit(range: range, insertion: insertion)
    }

    // MARK: - Marked-text lifecycle (issue #4)

    /// Ends the composition by committing it: the document Editor
    /// records the single undo step for the whole composition and
    /// clears the marked state. The text does not change, so callers'
    /// ranges stay valid. No-op when nothing is being composed.
    func commitMarkedTextIfNeeded() {
        guard let document, document.isComposingMarkedText else { return }
        withSuppressedHostUpdates {
            performViewDocumentMutation {
                document.commitMarkedCompositionIfNeeded()
            }
            ensureVimControllerAfterCompositionIfNeeded()
            // Marked composition was kept out of the Vim mirror and
            // syntax fold sync; sync the committed text once and refresh
            // folds, accessibility, overlays and repaint.
            _ = syncFoldsForCurrentText()
            clampScrollOffset()
            syncTextToVimIfNeeded()
            requestRedraw(.full)
            updateAccessibility()
            refreshTouchOverlays()
            notifyTextInputDelegateTextDidChange()
            onTextChange?(text, caretCharIndex)
            seedObservedDocumentState()
        }
        emitHostDocumentChange()
    }

    /// Cancels the composition (`setMarkedText(nil)`): the document
    /// Editor removes the marked span, restores the text it replaced
    /// and the pre-composition selection, and records no undo branch.
    func cancelMarkedText() {
        guard let document, document.isComposingMarkedText else { return }
        notifyTextInputDelegateTextWillChange()
        notifyTextInputDelegateSelectionWillChange()
        _ = document.cancelMarkedComposition()
        // Observer refreshes text/selection/accessibility/overlays and
        // routes the restored text to the Vim mirror; finish a deferred
        // Vim install if the host enabled Vim mid-composition.
        ensureVimControllerAfterCompositionIfNeeded()
        syncTextToVimIfNeeded()
    }

    /// Forwards a text change to the stored `UITextInputDelegate`.
    func notifyTextInputDelegateTextWillChange() {
        storedInputDelegate?.textWillChange(self)
    }

    func notifyTextInputDelegateTextDidChange() {
        storedInputDelegate?.textDidChange(self)
    }

    /// Forwards a selection change to the stored delegate.
    func notifyTextInputDelegateSelectionWillChange() {
        storedInputDelegate?.selectionWillChange(self)
    }

    func notifyTextInputDelegateSelectionDidChange() {
        storedInputDelegate?.selectionDidChange(self)
    }
}
