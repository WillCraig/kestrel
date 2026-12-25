import UIKit

/// Touch/Pencil selection support for `MetalEditorView`
/// (issue #6): tap-to-place with double-tap word / triple-tap line
/// escalation, tap-hold loupe drags, draggable selection handles,
/// Pencil hover caret preview, Scribble suppression, and the
/// two-/three-finger productivity gestures.
///
/// The planning rules live in `TouchSelectionPlanner` (pure
/// values); this file is the UIKit glue — recognizers, touch
/// plumbing and overlay views — that feeds them. Stored overlay
/// state is declared on the view itself in `MetalEditorView.swift`
/// (additive, alongside the #3/#4 state); the layout formula in
/// `charIndex(forPoint:)` is delegated to the planner there so
/// every gesture converts points identically.
///
/// Gesture summary:
/// - tap: caret at the nearest grapheme (placed on touch-down)
/// - double-tap: select word; triple-tap: select line
/// - drag: select; tap-hold still, then drag: loupe caret drag
/// - selection handles: drag to adjust either end
/// - Pencil: tap/drag like touch (precisely), hover previews caret
/// - two-finger tap: undo; three-finger tap: redo; three-finger
///   swipe left/right: undo/redo, down: cut, up: copy; three-
///   finger pinch-out: paste
extension MetalEditorView {
    /// Installs the touch overlay views, gesture recognizers,
    /// Scribble suppression and handle callbacks. Called once
    /// from the view's initializer.
    func installTouchSupport() {
        addSubview(pencilHoverPreviewView)
        addSubview(touchLoupeView)
        addSubview(selectionStartHandleView)
        addSubview(selectionEndHandleView)

        // Scribble (handwriting transcription) is disabled in
        // code: Apple Pencil drives caret/selection placement
        // here, and transcribed handwriting would rewrite code
        // tokens. Suppressing at every location also stops nearby
        // text fields from claiming Pencil strokes meant for the
        // editor. (UIScribbleInteractionDelegate below.)
        addInteraction(UIScribbleInteraction(delegate: self))

        let twoFingerTap = UITapGestureRecognizer(
            target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.cancelsTouchesInView = false
        twoFingerTap.delegate = self
        addGestureRecognizer(twoFingerTap)

        let threeFingerTap = UITapGestureRecognizer(
            target: self, action: #selector(handleThreeFingerTap(_:)))
        threeFingerTap.numberOfTouchesRequired = 3
        threeFingerTap.numberOfTapsRequired = 1
        threeFingerTap.cancelsTouchesInView = false
        threeFingerTap.delegate = self
        addGestureRecognizer(threeFingerTap)

        for direction in [UISwipeGestureRecognizer.Direction.left,
                          .right, .down, .up] {
            let swipe = UISwipeGestureRecognizer(
                target: self, action: #selector(handleMultiFingerSwipe(_:)))
            swipe.direction = direction
            swipe.numberOfTouchesRequired = 3
            swipe.cancelsTouchesInView = false
            swipe.delegate = self
            addGestureRecognizer(swipe)
        }

        let pinch = UIPinchGestureRecognizer(
            target: self, action: #selector(handleMultiFingerPinch(_:)))
        pinch.cancelsTouchesInView = false
        pinch.delegate = self
        addGestureRecognizer(pinch)

        // Pencil/pointer hover (M2 iPad Pro Pencil and later,
        // plus pointer devices): previews the caret before
        // contact. Recognizes nothing on unsupported hardware.
        let hover = UIHoverGestureRecognizer(
            target: self, action: #selector(handleHover(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)

        selectionStartHandleView.onDrag = { [weak self] point in
            self?.handleSelectionHandleDragPoint(.start, point: point)
        }
        selectionEndHandleView.onDrag = { [weak self] point in
            self?.handleSelectionHandleDragPoint(.end, point: point)
        }
        selectionStartHandleView.onDragEnded = { [weak self] in
            self?.refreshTouchOverlays()
        }
        selectionEndHandleView.onDragEnded = { [weak self] in
            self?.refreshTouchOverlays()
        }
        selectionStartHandleView.onAdjust = { [weak self] delta in
            self?.adjustSelectionHandle(.start, by: delta)
        }
        selectionEndHandleView.onAdjust = { [weak self] delta in
            self?.adjustSelectionHandle(.end, by: delta)
        }
    }

    // MARK: - Touch plumbing (called from the view's touch overrides)

    /// Clock for press/tap timing (reference-date seconds, the
    /// domain `TouchPressState`/`TapSequenceTracker` expect).
    func touchNow() -> TimeInterval {
        Date().timeIntervalSinceReferenceDate
    }

    func touchInputKind(for touch: UITouch) -> TouchInputKind {
        switch touch.type {
        case .pencil: return .pencil
        case .indirectPointer: return .pointer
        default: return .finger
        }
    }

    /// Precise location: for Pencil this is the subpixel tip
    /// position, which is what makes Pencil placement exact;
    /// for finger/pointer it equals `location(in:)`.
    func touchPoint(for touch: UITouch) -> CGPoint {
        touch.preciseLocation(in: self)
    }

    func handleTouchBegan(_ touches: Set<UITouch>) {
        for touch in touches { touchSequence[touch] = () }
        becomeFirstResponder()
        pencilHoverPreviewView.hide()
        guard touchSequence.count == 1, let touch = touches.first else {
            // A second finger means scrolling / a multi-finger
            // gesture, not selection: abandon the press (and any
            // pending loupe) but keep the selection it made.
            cancelActiveTouchPress()
            tapSequenceTracker.reset()
            return
        }
        let point = touchPoint(for: touch)
        foldTogglePressActive = false
        // Issue #741 shell slice S: tapping a closed fold's gutter
        // indicator or placeholder suffix toggles the fold open
        // (never places a caret on a hidden row).
        if let header = foldToggleTarget(forPoint: point) {
            foldTogglePressActive = true
            touchPressState.cancel()
            _ = toggleFoldAtTap(headerLine: header)
            return
        }
        // Issue #194: a tap on the gutter strip (breakpoint dots live
        // there) toggles the breakpoint for that line instead of moving
        // the caret. Fold indicator taps above still win.
        if let line = gutterLine(forPoint: point) {
            touchPressState.cancel()
            onGutterTap?(line)
            refreshTouchOverlays()
            return
        }
        let index = charIndex(forPoint: point)
        touchPressState.begin(
            kind: touchInputKind(for: touch), point: point,
            time: touchNow(), charIndex: index)
        // Tap-to-place lands immediately (nearest grapheme, via
        // the planner's midpoint rule); double-/triple-tap then
        // upgrade the selection when the tap completes.
        applyCaretSelection(index: index, anchor: index)
        scheduleLoupeTimer()
    }

    func handleTouchMoved(_ touches: Set<UITouch>) {
        guard touchSequence.count == 1, let touch = touches.first,
              touchPressState.isActive
        else { return }
        let point = touchPoint(for: touch)
        touchPressState.updateMovement(to: point)
        if touchPressState.loupeActive {
            let effective = touchPressState.effectivePoint(for: point)
            applyCaretSelection(index: charIndex(forPoint: effective), anchor: nil)
            updateLoupe()
            return
        }
        if touchPressState.movedBeyondSlop {
            cancelLoupeTimer()
            applyCaretSelection(
                index: charIndex(forPoint: point),
                anchor: touchPressState.startCharIndex)
        }
    }

    func handleTouchEnded(_ touches: Set<UITouch>) {
        for touch in touches { touchSequence.removeValue(forKey: touch) }
        guard touchSequence.isEmpty else { return }
        cancelLoupeTimer()
        if foldTogglePressActive {
            foldTogglePressActive = false
            tapSequenceTracker.reset()
            touchPressState.cancel()
            refreshTouchOverlays()
            return
        }
        guard touchPressState.isActive else {
            refreshTouchOverlays()
            return
        }
        let wasLoupe = touchPressState.loupeActive
        let wasDrag = touchPressState.movedBeyondSlop
        let endPoint = touches.first.map { touchPoint(for: $0) } ?? touchPressState.startPoint
        touchPressState.cancel()
        touchLoupeView.hide()
        if wasLoupe || wasDrag {
            // A loupe drag ends as a precise caret placement; a
            // selection drag keeps its selection. Neither is a tap.
            tapSequenceTracker.reset()
        } else {
            _ = registerCompletedTap(at: endPoint, time: touchNow())
        }
        refreshTouchOverlays()
    }

    func handleTouchCancelled(_ touches: Set<UITouch>) {
        for touch in touches { touchSequence.removeValue(forKey: touch) }
        if touchSequence.isEmpty {
            cancelActiveTouchPress()
        }
    }

    // MARK: - Tap escalation (single → word → line)

    /// Registers a completed tap and applies what it escalates
    /// to: 1 places the caret, 2 selects the word, 3 the line.
    /// Returns the sequence count (the touch handlers ignore it;
    /// tests assert on it).
    @discardableResult
    func registerCompletedTap(at point: CGPoint, time: TimeInterval) -> Int {
        let count = tapSequenceTracker.registerTap(at: point, time: time)
        switch count {
        case 2: selectWord(at: point)
        case 3: selectLine(at: point)
        default: placeCaretForTouch(at: point)
        }
        return count
    }

    func placeCaretForTouch(at point: CGPoint) {
        applyCaretSelection(index: charIndex(forPoint: point), anchor: nil)
    }

    func selectWord(at point: CGPoint) {
        selectWord(atCharIndex: charIndex(forPoint: point))
    }

    func selectWord(atCharIndex charIndex: Int) {
        let interval = touchSignposter.beginInterval("SelectWordAt")
        defer { touchSignposter.endInterval("SelectWordAt", interval) }
        let range = TouchSelectionPlanner.wordRange(at: charIndex, geometry: geometry)
        applySelectionRange(range)
    }

    func selectLine(at point: CGPoint) {
        let range = TouchSelectionPlanner.lineRange(
            at: charIndex(forPoint: point), geometry: geometry)
        applySelectionRange(range)
    }

    /// Applies a planner range with the view's convention
    /// (anchor at the lower bound, caret at the upper), collapsing
    /// an empty range to a plain caret.
    private func applySelectionRange(_ range: Range<Int>) {
        if range.isEmpty {
            applyCaretSelection(index: range.lowerBound, anchor: nil)
        } else {
            applyCaretSelection(index: range.upperBound, anchor: range.lowerBound)
        }
    }

    // MARK: - Loupe

    private func scheduleLoupeTimer() {
        guard touchPressState.kind.showsLoupe else { return }
        cancelLoupeTimer()
        let timer = Timer.scheduledTimer(
            withTimeInterval: TouchPressState.longPressDelay, repeats: false
        ) { [weak self] _ in
            self?.loupeTimerFired()
        }
        loupeTimer = timer
    }

    func cancelLoupeTimer() {
        loupeTimer?.invalidate()
        loupeTimer = nil
    }

    private func loupeTimerFired() {
        loupeTimer = nil
        guard touchPressState.shouldActivateLoupe(at: touchNow()) else { return }
        touchPressState.activateLoupe()
        let effective = touchPressState.effectivePoint(for: touchPressState.startPoint)
        applyCaretSelection(index: charIndex(forPoint: effective), anchor: nil)
        updateLoupe()
        refreshTouchOverlays()
    }

    /// Ends any in-flight press touch (second finger, cancel):
    /// timer off, loupe hidden, press state cleared. The
    /// selection the press made so far is kept.
    func cancelActiveTouchPress() {
        cancelLoupeTimer()
        touchPressState.cancel()
        foldTogglePressActive = false
        touchLoupeView.hide()
        refreshTouchOverlays()
    }

    /// Refreshes the loupe bubble's content and position for the
    /// current caret (no-op + hide when the loupe is inactive).
    func updateLoupe() {
        guard touchPressState.loupeActive else {
            touchLoupeView.hide()
            return
        }
        let interval = touchSignposter.beginInterval("LoupeUpdate")
        defer { touchSignposter.endInterval("LoupeUpdate", interval) }
        let geometry = self.geometry
        let snippet = TouchSelectionPlanner.loupeSnippet(
            in: geometry, caretCharIndex: caretCharIndex)
        touchLoupeView.show(snippet: snippet.text, caretOffset: snippet.caretOffset)
        let caretRect = geometry.caretRect(
            forCharacterIndex: caretCharIndex, scrollOffset: scrollOffset)
        let loupeSize = touchLoupeView.frame.size
        var originX = caretRect.midX - loupeSize.width / 2
        var originY = caretRect.minY - loupeSize.height - 10
        if originY < 8 {
            // Caret near the top: hang the loupe below its line
            // rather than off-screen.
            originY = caretRect.maxY + 10
        }
        if bounds.width > 0 {
            originX = max(8, min(originX, bounds.width - loupeSize.width - 8))
        }
        if bounds.height > 0 {
            originY = max(8, min(originY, bounds.height - loupeSize.height - 8))
        }
        touchLoupeView.frame.origin = CGPoint(x: originX, y: originY)
    }

    // MARK: - Selection handles

    /// Refreshes overlay visibility/positions after caret,
    /// selection, layout or scroll changes: handles show only for
    /// a non-empty selection while no touch press is in flight
    /// (the finger would cover them anyway), and the loupe shows
    /// only during a loupe drag. Safe before layout (zero bounds
    /// simply hides everything).
    func refreshTouchOverlays() {
        if touchPressState.loupeActive {
            updateLoupe()
        } else {
            touchLoupeView.hide()
        }
        // Read the document's scalar anchor/head to avoid building the
        // Character map on every caret-only move just to decide whether
        // selection handles are needed.
        let hasSelection: Bool
        if let document {
            if let selection = document.primarySelection {
                if selection.anchor == selection.head {
                    hasSelection = false
                } else {
                    // Compare Character positions: a host-set scalar
                    // selection inside one grapheme is a zero-Character
                    // selection in the view and must not show handles.
                    let anchorChar = geometry.characterIndex(
                        forScalarIndex: selection.anchor)
                    let headChar = geometry.characterIndex(
                        forScalarIndex: selection.head)
                    hasSelection = anchorChar != headChar
                }
            } else {
                hasSelection = false
            }
        } else {
            hasSelection = !selectedRange.isEmpty
        }
        let showHandles = bounds.width > 0 && bounds.height > 0
            && hasSelection && !touchPressState.isActive
        selectionStartHandleView.isHidden = !showHandles
        selectionEndHandleView.isHidden = !showHandles
        guard showHandles else { return }
        positionSelectionHandles()
    }

    private func positionSelectionHandles() {
        let range = selectedRange
        let geometry = self.geometry
        let startRect = geometry.caretRect(
            forCharacterIndex: range.lowerBound, scrollOffset: scrollOffset)
        let endRect = geometry.caretRect(
            forCharacterIndex: range.upperBound, scrollOffset: scrollOffset)
        // Start handle hangs below its line with its tail tip at
        // the line's bottom edge; end handle floats above its
        // line with its tail tip at the line's top edge. Tips
        // centre on the caret x of their respective ends.
        var startOrigin = CGPoint(x: startRect.minX - 12, y: startRect.maxY)
        var endOrigin = CGPoint(x: endRect.minX - 12, y: endRect.minY - 24)
        if bounds.width > 0 {
            startOrigin.x = max(-8, min(startOrigin.x, bounds.width - 16))
            endOrigin.x = max(-8, min(endOrigin.x, bounds.width - 16))
        }
        selectionStartHandleView.frame.origin = startOrigin
        selectionEndHandleView.frame.origin = endOrigin
    }

    /// Converts a handle drag point (superview coordinates) to a
    /// character index, shifting it from the handle's resting
    /// offset back into its text line, then applies the drag.
    func handleSelectionHandleDragPoint(_ kind: SelectionHandleKind, point: CGPoint) {
        let offset = SelectionHandleView.textLineOffset
        let adjusted = CGPoint(
            x: point.x,
            y: point.y + (kind == .start ? -offset : offset))
        dragSelectionHandle(kind, toCharIndex: charIndex(forPoint: adjusted))
    }

    /// Moves one end of the selection to `target` (planner math),
    /// keeping the other end fixed.
    func dragSelectionHandle(_ kind: SelectionHandleKind, toCharIndex target: Int) {
        let result = TouchSelectionPlanner.selectionAfterHandleDrag(
            kind: kind, targetCharIndex: target,
            selection: selectedRange,
            anchorCharIndex: selectionAnchor,
            caretCharIndex: caretCharIndex,
            textCount: geometry.characterCount)
        applyCaretSelection(
            index: result.caretCharIndex, anchor: result.anchorCharIndex)
    }

    /// VoiceOver adjustment: moves one handle end by `delta`
    /// characters.
    func adjustSelectionHandle(_ kind: SelectionHandleKind, by delta: Int) {
        let range = selectedRange
        let target = (kind == .start ? range.lowerBound : range.upperBound) + delta
        dragSelectionHandle(kind, toCharIndex: target)
    }

    // MARK: - Pencil / pointer hover preview

    /// Shows or hides the hover caret preview for a hover at
    /// `point` (nil hides). Suppressed while a touch press is in
    /// flight — contact is placing the caret for real.
    func updatePencilHover(at point: CGPoint?) {
        guard let point, !touchPressState.isActive else {
            pencilHoverPreviewView.hide()
            return
        }
        let geometry = self.geometry
        let candidate = charIndex(forPoint: point)
        let index = TouchSelectionPlanner.hoverPreviewCharIndex(
            candidate: candidate, textCount: geometry.characterCount)
        let rect = geometry.caretRect(
            forCharacterIndex: index, scrollOffset: scrollOffset)
        pencilHoverPreviewView.show(at: rect)
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            updatePencilHover(at: gesture.location(in: self))
        case .ended, .cancelled, .failed:
            pencilHoverPreviewView.hide()
        default:
            break
        }
    }

    // MARK: - Multi-finger productivity gestures

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended,
              let action = TouchSelectionPlanner.gestureAction(
                  for: .tap(touchCount: 2, tapCount: 1))
        else { return }
        performTouchGestureAction(action)
    }

    @objc private func handleThreeFingerTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended,
              let action = TouchSelectionPlanner.gestureAction(
                  for: .tap(touchCount: 3, tapCount: 1))
        else { return }
        performTouchGestureAction(action)
    }

    @objc private func handleMultiFingerSwipe(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let direction: TouchSwipeDirection
        switch gesture.direction {
        case .left: direction = .left
        case .right: direction = .right
        case .down: direction = .down
        case .up: direction = .up
        default: return
        }
        guard let action = TouchSelectionPlanner.gestureAction(
            for: .swipe(touchCount: 3, direction: direction))
        else { return }
        performTouchGestureAction(action)
    }

    @objc private func handleMultiFingerPinch(_ gesture: UIPinchGestureRecognizer) {
        // Two fingers: font size (issue #45). The base is the size
        // on screen when the pinch began; every change resizes
        // live through the host's settings store (throttled to
        // half-point steps by the planner), and scroll-pan stands
        // down for the gesture (see `handleScrollPan`).
        if gesture.numberOfTouches == 2 {
            handleFontPinch(gesture)
            return
        }
        // Three fingers: paste (issue #6). `.began` can fire at
        // scale 1.0 before the fingers have visibly spread, so
        // paste once the pinch-out is unambiguous — and only
        // once per pinch.
        if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            pinchGestureFired = false
            // A third finger landing mid-pinch reroutes here; make
            // sure no font-pinch stand-down outlives the gesture.
            isFontPinching = false
            fontPinchBaseSize = nil
            lastPinchEmittedSize = nil
            return
        }
        guard !pinchGestureFired, gesture.numberOfTouches == 3,
              gesture.scale > 1.05,
              let action = TouchSelectionPlanner.gestureAction(
                  for: .pinchOut(touchCount: 3))
        else { return }
        pinchGestureFired = true
        performTouchGestureAction(action)
    }

    /// Two-finger pinch → editor font size (issue #45). Pure math
    /// is `FontPinchPlanner`; this only owns the gesture lifecycle:
    /// capture the base on `.began`, emit throttled sizes while
    /// `.changed`, release the scroll-pan stand-down at the end.
    private func handleFontPinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            fontPinchBaseSize = Double(currentEditorPointSize)
            lastPinchEmittedSize = fontPinchBaseSize
            isFontPinching = true
        case .changed:
            guard isFontPinching, let baseSize = fontPinchBaseSize,
                  let size = FontPinchPlanner.size(
                      baseSize: baseSize, scale: Double(gesture.scale)),
                  FontPinchPlanner.shouldEmit(
                      size: size, lastEmitted: lastPinchEmittedSize)
            else { return }
            lastPinchEmittedSize = size
            onPinchFontSize?(size)
        case .ended, .cancelled, .failed:
            isFontPinching = false
            fontPinchBaseSize = nil
            lastPinchEmittedSize = nil
        case .possible:
            break
        @unknown default:
            break
        }
    }

    /// Performs a mapped gesture action on the view's existing
    /// undo/clipboard machinery.
    func performTouchGestureAction(_ action: TouchGestureAction) {
        switch action {
        case .undo: undoManager?.undo()
        case .redo: undoManager?.redo()
        case .cut: cut(nil)
        case .copy: copy(nil)
        case .paste: paste(nil)
        }
    }

    /// Edit-menu Undo/Redo targets (also the `canPerformAction`
    /// surface for the system menu).
    @objc func touchUndo(_ sender: Any?) {
        undoManager?.undo()
    }

    @objc func touchRedo(_ sender: Any?) {
        undoManager?.redo()
    }
}

// MARK: - Gesture-recognizer cooperation

extension MetalEditorView: UIGestureRecognizerDelegate {
    /// The multi-finger productivity recognizers and the
    /// two-finger scroll pan must be free to coexist (a two-finger
    /// tap is a pan that never moved); touch-count requirements
    /// already keep the recognizers themselves apart.
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

// MARK: - Scribble suppression

extension MetalEditorView: UIScribbleInteractionDelegate {
    /// Scribble is disabled everywhere in the code editor (see
    /// `installTouchSupport`): Pencil input positions the caret
    /// and extends selections, it never transcribes handwriting.
    public func scribbleInteraction(
        _ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint
    ) -> Bool {
        false
    }
}
