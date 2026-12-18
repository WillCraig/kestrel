import UIKit
import os

/// Trackpad/mouse support for `MetalEditorView` (issue #7): I-beam
/// pointer over the text, click / double-click / triple-click /
/// Shift-click / option-drag column selection, momentum scrolling,
/// and a right-click context menu.
///
/// Touch input keeps its existing paths in `MetalEditorView.swift`;
/// this extension only handles touches whose `type` is
/// `.indirectPointer` (mouse and trackpad pointer touches). The pure
/// decisions — which range a click selects, which ranges a column
/// drag covers, how momentum decays — live in
/// `PointerSelectionPlanner` and `MomentumScroller` so they are
/// unit-tested without pointer hardware. Storage and the bridges
/// into the view's private edit core (`setColumnSelectionRanges`,
/// `performColumnEdit`, scroll clamping) are additive members in
/// `MetalEditorView.swift`.
extension MetalEditorView {

    /// Installs the pointer and context-menu interactions. Called
    /// once from the view's initializer.
    func installPointerSupport() {
        addInteraction(UIPointerInteraction(delegate: self))
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    // MARK: - I-beam hover

    /// Display cell (line, tab-expanded column) under a point, in
    /// content coordinates — the cell form column selection needs,
    /// which `charIndex(forPoint:)` (a nearest-char index) loses
    /// when the point is past a short line's end.
    func lineAndDisplayColumn(forPoint point: CGPoint) -> (line: Int, column: Int) {
        let metrics = currentFontMetrics
        guard metrics.lineHeight > 0, metrics.charAdvance > 0 else { return (0, 0) }
        let rawDisplayRow = Int(floor(
            (point.y + scrollOffset.y - builder.contentInsetTop) / metrics.lineHeight))
        let map = foldMap
        let displayRow = max(0, min(rawDisplayRow, max(0, map.displayRowCount - 1)))
        let line = map.logicalLine(forDisplayRow: displayRow) ?? displayRow
        let leftInset = builder.textLeftInset(
            lineCount: currentLineCount(), metrics: metrics, theme: theme)
        let rawColumn = (point.x + scrollOffset.x - leftInset) / metrics.charAdvance
        return (max(0, line), max(0, Int(rawColumn.rounded())))
    }

    // MARK: - Pointer clicks and drags

    /// Mouse/trackpad button press. Mirrors the touch path's
    /// become-first-responder + caret placement, extended with
    /// tap count and modifiers: Shift extends, Option starts a
    /// column selection, double-click selects a word, triple-click
    /// a line.
    func handlePointerTouchBegan(_ touch: UITouch, modifiers: UIKeyModifierFlags) {
        let point = touch.location(in: self)
        cancelMomentum()
        // Issue #741 shell slice S: a plain click on a closed fold's
        // gutter indicator or placeholder toggles it open.
        if modifiers.isEmpty, touch.tapCount <= 1,
           let header = foldToggleTarget(forPoint: point) {
            _ = toggleFoldAtTap(headerLine: header)
            return
        }
        if modifiers.contains(.alternate) {
            let cell = lineAndDisplayColumn(forPoint: point)
            columnDragAnchorLine = cell.line
            columnDragAnchorColumn = cell.column
            isColumnPointerDrag = true
            updateColumnSelection(forPoint: point)
            return
        }
        let outcome = PointerSelectionPlanner.clickOutcome(
            in: text,
            clickCharIndex: charIndex(forPoint: point),
            tapCount: max(1, touch.tapCount),
            extend: modifiers.contains(.shift),
            currentCaretCharIndex: caretCharIndex,
            currentAnchorCharIndex: selectionAnchor)
        pointerDragAnchorCharIndex = outcome.anchorCharIndex ?? outcome.caretCharIndex
        applyCaretSelection(index: outcome.caretCharIndex, anchor: outcome.anchorCharIndex)
    }

    /// Mouse/trackpad drag: extends the selection from the drag
    /// anchor (plain click or Shift-click), or grows the column
    /// rectangle (option-drag).
    func handlePointerTouchMoved(to point: CGPoint) {
        if isColumnPointerDrag {
            updateColumnSelection(forPoint: point)
            return
        }
        guard let anchor = pointerDragAnchorCharIndex else { return }
        applyCaretSelection(index: charIndex(forPoint: point), anchor: anchor)
    }

    /// Button release: drag state ends, but the selection — linear
    /// or column — stays, exactly like a finished touch drag.
    func handlePointerTouchEnded() {
        isColumnPointerDrag = false
        pointerDragAnchorCharIndex = nil
    }

    /// Recomputes the column rectangle for the drag's current cell
    /// and publishes it. The caret tracks the moving edge so
    /// accessibility announcements follow the drag; the column
    /// ranges themselves are what gets drawn and edited.
    func updateColumnSelection(forPoint point: CGPoint) {
        let interval = pointerSignposter.beginInterval("ColumnSelectUpdate")
        defer { pointerSignposter.endInterval("ColumnSelectUpdate", interval) }
        let cell = lineAndDisplayColumn(forPoint: point)
        let ranges = PointerSelectionPlanner.columnRanges(
            in: text,
            anchorLine: columnDragAnchorLine,
            anchorColumn: columnDragAnchorColumn,
            currentLine: cell.line,
            currentColumn: cell.column,
            tabWidth: builder.tabWidth)
        // Setting the caret first clears any previous column ranges
        // (see `setCaret`); publishing the new ranges after is what
        // keeps this drag's rectangle alive.
        applyCaretSelection(
            index: charIndex(forPoint: point),
            anchor: ranges.first?.lowerBound)
        setColumnSelectionRanges(ranges)
    }

    // MARK: - Column edits (called from the view's edit actions)

    /// Typing with a column selection inserts into every segment.
    /// Returns false when no column selection is active.
    func insertTextIntoColumnSelection(_ insertion: String) -> Bool {
        guard let ranges = columnSelectionRanges, !ranges.isEmpty else { return false }
        performColumnEdit(ranges: ranges, insertions: Array(repeating: insertion, count: ranges.count))
        return true
    }

    /// Backspace/Delete with a column selection removes every segment.
    func deleteColumnSelection() -> Bool {
        guard let ranges = columnSelectionRanges, !ranges.isEmpty else { return false }
        performColumnEdit(ranges: ranges, insertions: Array(repeating: "", count: ranges.count))
        return true
    }

    /// Copies the column segments, one per line.
    func copyColumnSelection() -> Bool {
        guard let ranges = columnSelectionRanges, !ranges.isEmpty else { return false }
        UIPasteboard.general.string = ranges
            .map { substring(charRange: $0) }
            .joined(separator: "\n")
        return true
    }

    /// Pastes into a column selection: line-per-segment when the
    /// pasted text has exactly one line per segment, otherwise the
    /// whole paste into every segment.
    func pasteIntoColumnSelection() -> Bool {
        guard let ranges = columnSelectionRanges, !ranges.isEmpty,
              let pasted = UIPasteboard.general.string else { return false }
        let normalized = pasted.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if normalized.hasSuffix("\n") { lines.removeLast() }
        let insertions = lines.count == ranges.count
            ? lines
            : Array(repeating: normalized.trimmingCharacters(in: CharacterSet(charactersIn: "\n")), count: ranges.count)
        performColumnEdit(ranges: ranges, insertions: insertions)
        return true
    }

    // MARK: - Momentum scrolling

    /// Begins momentum from a scroll velocity (points/second,
    /// content-offset space) left over by a pan gesture.
    func beginMomentum(velocity: CGPoint) {
        // Reduce Motion (issue #5): no glide — the caller's
        // advanceMomentum ticks then find nothing active. The
        // pan itself still scrolled 1:1 with the finger.
        momentumScroller.begin(
            velocity: velocity, reduceMotionEnabled: reduceMotionEnabled)
        momentumLastTimestamp = 0
    }

    /// Stops momentum (new pointer press cancels a glide, like
    /// grabbing a scrolling view). Also cancels any smooth-scroll
    /// animation (issue #32) — a grab always wins.
    func cancelMomentum() {
        momentumScroller.cancel()
        momentumLastTimestamp = 0
        cancelSmoothScroll()
    }

    /// Advances momentum for one display-link frame and applies the
    /// delta, stopping an axis at its content bound. Called from
    /// `displayLinkFired` (up to 120 Hz on ProMotion) while a
    /// momentum scroll is active.
    func advanceMomentum(at timestamp: TimeInterval) {
        guard momentumScroller.isActive else { return }
        let interval = pointerSignposter.beginInterval("MomentumScrollTick")
        defer { pointerSignposter.endInterval("MomentumScrollTick", interval) }
        // First tick after the flick has no real elapsed time yet;
        // use one nominal 120 Hz frame. Later ticks clamp `dt` so a
        // stalled link (backgrounding, debugger) can't jump.
        let dt: CGFloat = momentumLastTimestamp == 0
            ? 1.0 / 120.0
            : CGFloat(min(max(timestamp - momentumLastTimestamp, 0), 0.05))
        momentumLastTimestamp = timestamp
        let delta = momentumScroller.tick(dt: dt)
        guard delta != .zero else {
            momentumLastTimestamp = 0
            return
        }
        let proposed = CGPoint(x: scrollOffset.x + delta.x, y: scrollOffset.y + delta.y)
        let clamped = pointerClampedScrollOffset(proposed)
        if clamped.x != proposed.x { momentumScroller.setVelocity(x: 0) }
        if clamped.y != proposed.y { momentumScroller.setVelocity(y: 0) }
        applyPointerScrollOffset(clamped)
        if !momentumScroller.isActive { momentumLastTimestamp = 0 }
    }

    // MARK: - Context menu

    /// The editor's right-click menu. Copy/Cut enable only with a
    /// selection (column selections count), Paste only with strings
    /// on the pasteboard. Separate from the touch edit menu, which
    /// carries the same actions for direct manipulation.
    func makePointerContextMenu() -> UIMenu {
        let hasColumn = columnSelectionRanges != nil && !(columnSelectionRanges?.isEmpty ?? true)
        let hasSelection = hasColumn || !selectedRange.isEmpty
        let hasColumnContent = columnSelectionRanges?.contains { !$0.isEmpty } ?? false
        let canCut = hasColumnContent || !selectedRange.isEmpty
        func action(_ title: String, enabled: Bool, _ body: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: nil, attributes: enabled ? [] : .disabled) { _ in
                body()
            }
        }
        let copy = action("Copy", enabled: hasSelection) { [weak self] in self?.copy(nil) }
        let cut = action("Cut", enabled: canCut) { [weak self] in self?.cut(nil) }
        let paste = action("Paste", enabled: UIPasteboard.general.hasStrings) { [weak self] in self?.paste(nil) }
        let selectAll = action("Select All", enabled: true) { [weak self] in self?.selectAll(nil) }
        return UIMenu(title: "", children: [copy, cut, paste, selectAll])
    }
}

private let pointerSignposter = OSSignposter(
    subsystem: "com.willcraig.kestrel", category: "EditorPointer")

// MARK: - UIPointerInteraction (I-beam over text)

extension MetalEditorView: UIPointerInteractionDelegate {
    /// One region covering the whole editor surface, identified so
    /// `styleFor` can tell it apart from the default region.
    public func pointerInteraction(
        _ interaction: UIPointerInteraction,
        regionFor request: UIPointerRegionRequest,
        defaultRegion: UIPointerRegion
    ) -> UIPointerRegion? {
        UIPointerRegion(rect: bounds, identifier: "kestrel.editorText" as NSString)
    }

    /// I-beam over the text: a vertical beam about one line tall,
    /// latched to the vertical axis while dragging. Everywhere else
    /// the system arrow is left alone.
    public func pointerInteraction(
        _ interaction: UIPointerInteraction,
        styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
        guard (region.identifier as? String) == "kestrel.editorText" else { return nil }
        let length = max(8, currentFontMetrics.lineHeight * 0.85)
        return UIPointerStyle(
            shape: .verticalBeam(length: length),
            constrainedAxes: .vertical)
    }
}

// MARK: - UIContextMenuInteraction (right-click)

extension MetalEditorView: UIContextMenuInteractionDelegate {
    /// Right-click: if the click lands outside the current
    /// selection, select the word under it first (the macOS
    /// convention), then offer the editor menu.
    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        if columnSelectionRanges == nil {
            let index = charIndex(forPoint: location)
            if index < selectedRange.lowerBound || index > selectedRange.upperBound {
                let word = PointerSelectionPlanner.wordRange(at: index, in: text)
                if !word.isEmpty {
                    applyCaretSelection(index: word.upperBound, anchor: word.lowerBound)
                }
            }
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.makePointerContextMenu()
        }
    }
}
