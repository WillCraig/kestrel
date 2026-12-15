import UIKit
import XCTest

@testable import Kestrel

/// Issue #6: touch/Pencil selection ergonomics — tap placement,
/// double-tap word / triple-tap line, tap-hold loupe, selection
/// handles, Pencil hover preview, Scribble suppression and the
/// multi-finger gestures. Pure planner rules run headlessly here;
/// view behaviour is exercised through the same internal entry
/// points the touch handlers call. (XCUITests and a gesture screen
/// recording are deferred per the tonight-only-unit-tests rule;
/// the real-recognizer wiring is exercised via the handlers'
/// shared entry points.)
final class TouchSelectionTests: XCTestCase {
    private let builder = EditorFrameBuilder()
    /// Deterministic synthetic metrics: 10pt advance, 20pt lines,
    /// default builder insets (top 10, left 14).
    private let metrics = EditorFontMetrics(
        lineHeight: 20, ascent: 15, descent: 5, charAdvance: 10, pointSize: 17)

    // MARK: - Point → nearest grapheme

    private func plannerCharIndex(_ point: CGPoint, in text: String) -> Int {
        TouchSelectionPlanner.charIndex(
            forPoint: point, in: text, builder: builder,
            metrics: metrics, scrollOffset: .zero)
    }

    func testPointSnapsAtGraphemeMidpoint() {
        let text = "abcd\nxy"
        // Column 1.0 (x=24) is left-of-centre in 'b' (cols 1...2):
        // caret before 'b'. Column 1.5 is the midpoint: caret
        // after 'b' — the cluster-midpoint rule.
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 24, y: 15), in: text), 1)
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 29, y: 15), in: text), 2)
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 19, y: 15), in: text), 1)
    }

    func testPointNeverLandsInsideEmoji() {
        let text = "a\u{1F600}b"
        // Every column maps to a grapheme boundary: before the
        // emoji (1) or after it (2), never inside its surrogates.
        for x in stride(from: 14.0, through: 54.0, by: 2.0) {
            XCTAssertTrue([0, 1, 2, 3].contains(plannerCharIndex(CGPoint(x: x, y: 15), in: text)))
        }
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 34, y: 15), in: text), 2)
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 39, y: 15), in: text), 3)
    }

    func testPointClampsPastLineEndAndBelowText() {
        let text = "abcd\nxy"
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 999, y: 15), in: text), 4,
                       "past the line end clamps to that line's end (the newline index)")
        XCTAssertEqual(plannerCharIndex(CGPoint(x: 14, y: 999), in: text), 5,
                       "below the text clamps to the last line's start")
    }

    // MARK: - Word ranges (double-tap)

    func testWordRangeSelectsIdentifiers() {
        let text = "hello world"
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 1, in: text), 0..<5)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 8, in: text), 6..<11)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 11, in: text), 6..<11,
                       "caret at document end probes the last character")
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 99, in: text), 6..<11)
    }

    func testWordRangeTreatsUnderscoreAndDigitsAsWordCharacters() {
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 4, in: "foo.bar_baz(qux)"), 4..<11)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 5, in: "x1 = 42"), 5..<7)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 0, in: "x1 = 42"), 0..<2)
    }

    func testWordRangeSelectsPunctuationAndWhitespaceRuns() {
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 3, in: "foo.bar"), 3..<4,
                       "double-tap on '.' selects just the dot, not the whole path")
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 5, in: "hello world"), 5..<6)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 2, in: "a  \t b"), 1..<5,
                       "spaces and tabs on one line form one run")
    }

    func testWordRangeSelectsSingleEmojiGrapheme() {
        let text = "a\u{1F600}b"
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 1, in: text), 1..<2)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 0, in: text), 0..<1)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 2, in: text), 2..<3)
    }

    func testWordRangeNeverCrossesLineBreak() {
        let text = "ab\ncd"
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 1, in: text), 0..<2)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 3, in: text), 3..<5)
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 2, in: text), 2..<3,
                       "the break character itself selects alone")
        XCTAssertEqual(TouchSelectionPlanner.wordRange(at: 0, in: ""), 0..<0)
    }

    // MARK: - Line ranges (triple-tap)

    func testLineRangeSelectsLineWithoutBreak() {
        let text = "one\ntwo\nthree"
        XCTAssertEqual(TouchSelectionPlanner.lineRange(at: 0, in: text, builder: builder), 0..<3)
        XCTAssertEqual(TouchSelectionPlanner.lineRange(at: 5, in: text, builder: builder), 4..<7)
        XCTAssertEqual(TouchSelectionPlanner.lineRange(at: 3, in: text, builder: builder), 0..<3,
                       "caret on the break belongs to the line it ends")
        XCTAssertEqual(TouchSelectionPlanner.lineRange(at: 13, in: text, builder: builder), 8..<13)
        XCTAssertEqual(TouchSelectionPlanner.lineRange(at: 0, in: "", builder: builder), 0..<0)
        XCTAssertEqual(TouchSelectionPlanner.lineRange(at: 2, in: "a\n", builder: builder), 2..<2,
                       "trailing empty line selects empty")
    }

    // MARK: - Loupe snippet

    func testLoupeSnippetWindowsAroundCaret() {
        XCTAssertEqual(
            TouchSelectionPlanner.loupeSnippet(
                in: "hello world", caretCharIndex: 6, builder: builder).text,
            "hello world")
        let windowed = TouchSelectionPlanner.loupeSnippet(
            in: "hello world", caretCharIndex: 6, builder: builder, contextRadius: 2)
        XCTAssertEqual(windowed.text, "o wo")
        XCTAssertEqual(windowed.caretOffset, 2)
        let atStart = TouchSelectionPlanner.loupeSnippet(
            in: "hello", caretCharIndex: 0, builder: builder, contextRadius: 2)
        XCTAssertEqual(atStart.text, "he")
        XCTAssertEqual(atStart.caretOffset, 0)
        let atEnd = TouchSelectionPlanner.loupeSnippet(
            in: "hello", caretCharIndex: 5, builder: builder, contextRadius: 2)
        XCTAssertEqual(atEnd.text, "lo")
        XCTAssertEqual(atEnd.caretOffset, 2)
    }

    func testLoupeSnippetStaysOnLineAndExpandsTabs() {
        let multiline = TouchSelectionPlanner.loupeSnippet(
            in: "ab\ncdef", caretCharIndex: 4, builder: builder)
        XCTAssertEqual(multiline.text, "cdef")
        XCTAssertEqual(multiline.caretOffset, 1)

        let tabbed = TouchSelectionPlanner.loupeSnippet(
            in: "a\tbc", caretCharIndex: 2, builder: builder)
        XCTAssertEqual(tabbed.text, "a   bc", "tab at column 1 expands to the next stop (4)")
        XCTAssertEqual(tabbed.caretOffset, 4, "caret offset is in displayed characters")
        XCTAssertEqual(
            TouchSelectionPlanner.loupeSnippet(in: "", caretCharIndex: 0, builder: builder).text,
            "")
    }

    // MARK: - Tap sequence

    func testTapSequenceEscalatesSingleDoubleTriple() {
        var tracker = TapSequenceTracker()
        let point = CGPoint(x: 100, y: 100)
        XCTAssertEqual(tracker.registerTap(at: point, time: 10), 1)
        XCTAssertEqual(tracker.registerTap(at: point, time: 10.2), 2)
        XCTAssertEqual(tracker.registerTap(at: point, time: 10.4), 3)
        XCTAssertEqual(tracker.registerTap(at: point, time: 10.5), 1,
                       "fourth rapid tap starts a new sequence")
    }

    func testTapSequenceTimesOutAndRespectsSlop() {
        var tracker = TapSequenceTracker()
        XCTAssertEqual(tracker.registerTap(at: CGPoint(x: 0, y: 0), time: 0), 1)
        XCTAssertEqual(tracker.registerTap(at: CGPoint(x: 0, y: 0), time: 0.5), 1,
                       "past the 0.35s window the sequence restarts")
        XCTAssertEqual(tracker.registerTap(at: CGPoint(x: 100, y: 0), time: 0.6), 1,
                       "a tap far from the last point restarts the sequence")
        XCTAssertEqual(tracker.registerTap(at: CGPoint(x: 105, y: 0), time: 0.7), 2)
        tracker.reset()
        XCTAssertEqual(tracker.registerTap(at: CGPoint(x: 105, y: 0), time: 0.8), 1,
                       "reset (drag/scroll) invalidates the sequence")
    }

    // MARK: - Press state / loupe activation

    func testPressBecomesLoupeOnlyWhenHeldStill() {
        var press = TouchPressState()
        press.begin(kind: .finger, point: CGPoint(x: 50, y: 50), time: 0, charIndex: 3)
        XCTAssertFalse(press.shouldActivateLoupe(at: 0.2))
        XCTAssertTrue(press.shouldActivateLoupe(at: 0.35))
        XCTAssertTrue(press.kind.showsLoupe)
    }

    func testPressDragCancelsLoupe() {
        var press = TouchPressState()
        press.begin(kind: .finger, point: CGPoint(x: 50, y: 50), time: 0, charIndex: 3)
        press.updateMovement(to: CGPoint(x: 55, y: 50))
        XCTAssertTrue(press.shouldActivateLoupe(at: 0.4), "within slop still loupe-eligible")
        press.updateMovement(to: CGPoint(x: 50 + TouchPressState.movementSlop + 1, y: 50))
        XCTAssertTrue(press.movedBeyondSlop)
        XCTAssertFalse(press.shouldActivateLoupe(at: 1.0))
    }

    func testPencilAndPointerNeverLoupeButHover() {
        XCTAssertFalse(TouchInputKind.pencil.showsLoupe)
        XCTAssertFalse(TouchInputKind.pointer.showsLoupe)
        XCTAssertTrue(TouchInputKind.pencil.showsHoverPreview)
        XCTAssertTrue(TouchInputKind.pointer.showsHoverPreview)
        XCTAssertFalse(TouchInputKind.finger.showsHoverPreview)

        var press = TouchPressState()
        press.begin(kind: .pencil, point: CGPoint(x: 50, y: 50), time: 0, charIndex: 3)
        XCTAssertFalse(press.shouldActivateLoupe(at: 1.0),
                       "Pencil lands precisely; no loupe needed")
    }

    func testLoupeEffectivePointOffsetsAboveFinger() {
        var press = TouchPressState()
        press.begin(kind: .finger, point: CGPoint(x: 50, y: 200), time: 0, charIndex: 3)
        XCTAssertEqual(press.effectivePoint(for: CGPoint(x: 50, y: 200)),
                       CGPoint(x: 50, y: 200), "no offset before activation")
        press.activateLoupe()
        XCTAssertEqual(press.effectivePoint(for: CGPoint(x: 50, y: 200)),
                       CGPoint(x: 50, y: 200 - TouchPressState.loupeVerticalOffset))
        XCTAssertFalse(press.shouldActivateLoupe(at: 1.0), "already active")
        press.cancel()
        XCTAssertFalse(press.isActive)
        XCTAssertEqual(press.effectivePoint(for: CGPoint(x: 50, y: 200)),
                       CGPoint(x: 50, y: 200))
    }

    // MARK: - Handle resolution

    func testHandleDragMovesOnlyItsEnd() {
        let start = TouchSelectionPlanner.selectionAfterHandleDrag(
            kind: .start, targetCharIndex: 5, selection: 2..<8,
            anchorCharIndex: 2, caretCharIndex: 8, textCount: 20)
        XCTAssertEqual(start.anchorCharIndex, 5)
        XCTAssertEqual(start.caretCharIndex, 8)

        let end = TouchSelectionPlanner.selectionAfterHandleDrag(
            kind: .end, targetCharIndex: 5, selection: 2..<8,
            anchorCharIndex: 2, caretCharIndex: 8, textCount: 20)
        XCTAssertEqual(end.anchorCharIndex, 2)
        XCTAssertEqual(end.caretCharIndex, 5)
    }

    func testHandleDragClampsAndCrossesAndPreservesOrientation() {
        let clamped = TouchSelectionPlanner.selectionAfterHandleDrag(
            kind: .start, targetCharIndex: 99, selection: 2..<8,
            anchorCharIndex: 2, caretCharIndex: 8, textCount: 20)
        XCTAssertEqual(clamped.anchorCharIndex, 20)

        let reversed = TouchSelectionPlanner.selectionAfterHandleDrag(
            kind: .end, targetCharIndex: 12, selection: 2..<8,
            anchorCharIndex: 8, caretCharIndex: 2, textCount: 20)
        XCTAssertEqual(reversed.anchorCharIndex, 12, "anchor was the upper end and stays it")
        XCTAssertEqual(reversed.caretCharIndex, 2)

        let fromCaret = TouchSelectionPlanner.selectionAfterHandleDrag(
            kind: .end, targetCharIndex: 7, selection: 4..<4,
            anchorCharIndex: nil, caretCharIndex: 4, textCount: 20)
        XCTAssertEqual(fromCaret.anchorCharIndex, 4)
        XCTAssertEqual(fromCaret.caretCharIndex, 7)
    }

    // MARK: - Hover + multi-finger map

    func testHoverPreviewClampsToDocument() {
        XCTAssertEqual(TouchSelectionPlanner.hoverPreviewCharIndex(candidate: -2, textCount: 10), 0)
        XCTAssertEqual(TouchSelectionPlanner.hoverPreviewCharIndex(candidate: 99, textCount: 10), 10)
        XCTAssertEqual(TouchSelectionPlanner.hoverPreviewCharIndex(candidate: 5, textCount: 10), 5)
    }

    func testMultiFingerGestureMap() {
        XCTAssertEqual(TouchSelectionPlanner.gestureAction(for: .tap(touchCount: 2, tapCount: 1)), .undo)
        XCTAssertEqual(TouchSelectionPlanner.gestureAction(for: .tap(touchCount: 3, tapCount: 1)), .redo)
        XCTAssertNil(TouchSelectionPlanner.gestureAction(for: .tap(touchCount: 1, tapCount: 1)))
        XCTAssertNil(TouchSelectionPlanner.gestureAction(for: .tap(touchCount: 2, tapCount: 2)),
                     "double-tap counts are selection gestures, not productivity gestures")
        XCTAssertNil(TouchSelectionPlanner.gestureAction(for: .tap(touchCount: 4, tapCount: 1)))

        XCTAssertEqual(
            TouchSelectionPlanner.gestureAction(for: .swipe(touchCount: 3, direction: .left)), .undo)
        XCTAssertEqual(
            TouchSelectionPlanner.gestureAction(for: .swipe(touchCount: 3, direction: .right)), .redo)
        XCTAssertEqual(
            TouchSelectionPlanner.gestureAction(for: .swipe(touchCount: 3, direction: .down)), .cut)
        XCTAssertEqual(
            TouchSelectionPlanner.gestureAction(for: .swipe(touchCount: 3, direction: .up)), .copy)
        XCTAssertNil(
            TouchSelectionPlanner.gestureAction(for: .swipe(touchCount: 2, direction: .left)),
            "two-finger swipes scroll, they do not edit")

        XCTAssertEqual(TouchSelectionPlanner.gestureAction(for: .pinchOut(touchCount: 3)), .paste)
        XCTAssertNil(TouchSelectionPlanner.gestureAction(for: .pinchOut(touchCount: 2)))
    }

    // MARK: - View: tap escalation

    private func point(forCharIndex charIndex: Int, in view: MetalEditorView) -> CGPoint {
        let rect = view.builder.caretRect(
            text: view.text, caretCharIndex: charIndex,
            scrollOffset: .zero, metrics: view.currentFontMetrics)
        return CGPoint(x: rect.minX + 1, y: rect.minY + 1)
    }

    private func selectCharRange(in view: MetalEditorView, range: Range<Int>) {
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: range.lowerBound),
            endOffset16: view.utf16Offset(forCharIndex: range.upperBound)))
    }

    func testViewDoubleTapSelectsWordTripleTapLine() {
        let view = MetalEditorView(text: "hello world")
        view.selectWord(atCharIndex: 8)
        XCTAssertEqual(view.selectedRange, 6..<11)
        XCTAssertEqual(view.caretCharIndex, 11)
        XCTAssertEqual(view.selectionAnchor, 6)

        let multiline = MetalEditorView(text: "one\ntwo\nthree")
        multiline.selectLine(at: point(forCharIndex: 5, in: multiline))
        XCTAssertEqual(multiline.selectedRange, 4..<7)
    }

    func testViewRegisterCompletedTapEscalates() {
        let view = MetalEditorView(text: "hello world")
        let point = point(forCharIndex: 1, in: view)
        XCTAssertEqual(view.registerCompletedTap(at: point, time: 100), 1)
        XCTAssertEqual(view.caretCharIndex, 1)
        XCTAssertTrue(view.selectedRange.isEmpty)

        XCTAssertEqual(view.registerCompletedTap(at: point, time: 100.2), 2)
        XCTAssertEqual(view.selectedRange, 0..<5, "second tap selects the word")

        XCTAssertEqual(view.registerCompletedTap(at: point, time: 100.4), 3)
        XCTAssertEqual(view.selectedRange, 0..<11, "third tap selects the (only) line")

        XCTAssertEqual(view.registerCompletedTap(at: point, time: 100.5), 1)
        XCTAssertTrue(view.selectedRange.isEmpty, "sequence restarts collapsed at the caret")
    }

    func testViewTapPlacementUsesNearestGrapheme() {
        let view = MetalEditorView(text: "abcd")
        let metrics = view.currentFontMetrics
        let rect = view.builder.caretRect(
            text: view.text, caretCharIndex: 2, scrollOffset: .zero, metrics: metrics)
        // Left quarter of grapheme 2 → caret before it; right
        // three-quarters → caret after it.
        view.placeCaretForTouch(at: CGPoint(
            x: rect.minX + metrics.charAdvance * 0.25, y: rect.minY + 1))
        XCTAssertEqual(view.caretCharIndex, 2)
        view.placeCaretForTouch(at: CGPoint(
            x: rect.minX + metrics.charAdvance * 0.75, y: rect.minY + 1))
        XCTAssertEqual(view.caretCharIndex, 3)
    }

    func testViewWordSelectOnEmptyDocumentCollapses() {
        let view = MetalEditorView(text: "")
        view.selectWord(atCharIndex: 0)
        XCTAssertEqual(view.selectedRange, 0..<0)
        XCTAssertEqual(view.caretCharIndex, 0)
    }

    // MARK: - View: handles

    func testViewHandlesFollowSelectionAndDrag() {
        let view = MetalEditorView(text: "hello world")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        selectCharRange(in: view, range: 6..<11)
        XCTAssertFalse(view.selectionStartHandleView.isHidden)
        XCTAssertFalse(view.selectionEndHandleView.isHidden)

        view.dragSelectionHandle(.end, toCharIndex: 8)
        XCTAssertEqual(view.selectedRange, 6..<8)
        view.dragSelectionHandle(.start, toCharIndex: 9)
        XCTAssertEqual(view.selectedRange, 8..<9, "start handle crossing the end swaps roles")

        // Collapsing the selection hides the handles.
        let collapsed = view.utf16Offset(forCharIndex: 3)
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: collapsed, endOffset16: collapsed))
        XCTAssertTrue(view.selectionStartHandleView.isHidden)
        XCTAssertTrue(view.selectionEndHandleView.isHidden)
    }

    func testViewHandlesHiddenBeforeLayout() {
        let view = MetalEditorView(text: "hello world")
        selectCharRange(in: view, range: 0..<5)
        XCTAssertTrue(view.selectionStartHandleView.isHidden,
                      "zero bounds: handles stay hidden rather than misplacing")
    }

    func testViewHandleDragPointConvertsThroughOffset() {
        let view = MetalEditorView(text: "hello world")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        selectCharRange(in: view, range: 6..<11)
        let startHandle = view.selectionStartHandleView
        // Resting handle point converts back to the start (6).
        view.handleSelectionHandleDragPoint(
            .start, point: CGPoint(x: startHandle.frame.midX, y: startHandle.frame.midY))
        XCTAssertEqual(view.selectedRange, 6..<11)
        // Two characters right moves the start to 8.
        let advance = view.currentFontMetrics.charAdvance
        view.handleSelectionHandleDragPoint(.start, point: CGPoint(
            x: startHandle.frame.midX + advance * 2, y: startHandle.frame.midY))
        XCTAssertEqual(view.selectedRange, 8..<11)
    }

    func testViewHandleVoiceOverAdjustment() {
        let view = MetalEditorView(text: "hello world")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        selectCharRange(in: view, range: 6..<9)
        view.selectionEndHandleView.accessibilityIncrement()
        XCTAssertEqual(view.selectedRange, 6..<10)
        view.selectionStartHandleView.accessibilityIncrement()
        XCTAssertEqual(view.selectedRange, 7..<10)
        view.selectionStartHandleView.accessibilityDecrement()
        XCTAssertEqual(view.selectedRange, 6..<10)
    }

    // MARK: - View: loupe + hover + scribble

    func testViewLoupeShowsDuringLoupeDragOnly() {
        let view = MetalEditorView(text: "hello world")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        XCTAssertTrue(view.touchLoupeView.isHidden)

        let point = point(forCharIndex: 4, in: view)
        view.touchPressState.begin(kind: .finger, point: point, time: 0, charIndex: 4)
        view.touchPressState.activateLoupe()
        view.updateLoupe()
        XCTAssertFalse(view.touchLoupeView.isHidden)
        XCTAssertGreaterThan(view.touchLoupeView.frame.width, 0)
        XCTAssertTrue(view.touchLoupeView.frame.minX >= 0)
        XCTAssertTrue(view.touchLoupeView.frame.maxX <= 400)

        view.cancelActiveTouchPress()
        XCTAssertTrue(view.touchLoupeView.isHidden)
    }

    func testViewPencilHoverPreviewShowsAndHides() {
        let view = MetalEditorView(text: "hello world")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        let point = point(forCharIndex: 3, in: view)
        let expectedRect = view.builder.caretRect(
            text: view.text, caretCharIndex: 3,
            scrollOffset: .zero, metrics: view.currentFontMetrics)

        view.updatePencilHover(at: point)
        XCTAssertFalse(view.pencilHoverPreviewView.isHidden)
        XCTAssertEqual(view.pencilHoverPreviewView.frame.minX, expectedRect.minX, accuracy: 0.01)
        XCTAssertEqual(view.pencilHoverPreviewView.frame.minY, expectedRect.minY, accuracy: 0.01)

        view.updatePencilHover(at: nil)
        XCTAssertTrue(view.pencilHoverPreviewView.isHidden)

        // While a touch is down, hover never previews.
        view.touchPressState.begin(kind: .pencil, point: point, time: 0, charIndex: 3)
        view.updatePencilHover(at: point)
        XCTAssertTrue(view.pencilHoverPreviewView.isHidden)
        view.cancelActiveTouchPress()
    }

    func testViewScribbleIsSuppressedEverywhere() {
        let view = MetalEditorView(text: "code")
        XCTAssertEqual(
            view.interactions.compactMap { $0 as? UIScribbleInteraction }.count, 1,
            "the view installs a Scribble interaction whose delegate refuses every location")
        XCTAssertFalse(view.scribbleInteraction(
            UIScribbleInteraction(delegate: view), shouldBeginAt: .zero))
        XCTAssertFalse(view.scribbleInteraction(
            UIScribbleInteraction(delegate: view), shouldBeginAt: CGPoint(x: 200, y: 200)))
    }

    // MARK: - View: gestures + edit menu

    func testViewGestureActionsCopyAndCut() {
        let view = MetalEditorView(text: "hello world")
        selectCharRange(in: view, range: 6..<11)
        view.performTouchGestureAction(.copy)
        XCTAssertEqual(UIPasteboard.general.string, "world")

        selectCharRange(in: view, range: 6..<11)
        view.performTouchGestureAction(.cut)
        XCTAssertEqual(view.text, "hello ")
        XCTAssertEqual(UIPasteboard.general.string, "world")
    }

    func testViewEditMenuIncludesUndoRedo() {
        let view = MetalEditorView(text: "hello")
        let interaction = UIEditMenuInteraction(delegate: view)
        let configuration = UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero)
        let menu = view.editMenuInteraction(
            interaction, menuFor: configuration, suggestedActions: [])
        let titles = menu?.children.compactMap { ($0 as? UICommand)?.title } ?? []
        for expected in ["Undo", "Redo", "Copy", "Cut", "Paste", "Select All"] {
            XCTAssertTrue(titles.contains(expected), "edit menu missing \(expected): \(titles)")
        }
    }

    func testViewCanPerformUndoRedoMatchesUndoManager() {
        let view = MetalEditorView(text: "")
        view.insertText("x")
        // Whatever the undo manager state (a standalone view may
        // have none until it's in a window), canPerformAction
        // must agree with it — never claim an action that no-ops
        // silently in the menu, or hide one that would work.
        XCTAssertEqual(
            view.canPerformAction(#selector(MetalEditorView.touchUndo(_:)), withSender: nil),
            view.undoManager?.canUndo == true)
        XCTAssertEqual(
            view.canPerformAction(#selector(MetalEditorView.touchRedo(_:)), withSender: nil),
            view.undoManager?.canRedo == true)
    }

    func testViewTouchKindsDoNotLoupe() {
        // The planner decision the touch timer uses (kind →
        // showsLoupe) is covered in the press-state tests; here we
        // pin the view's overlay defaults a fresh view ships with.
        let view = MetalEditorView(text: "hello")
        XCTAssertTrue(view.touchLoupeView.isHidden)
        XCTAssertTrue(view.pencilHoverPreviewView.isHidden)
        XCTAssertTrue(view.selectionStartHandleView.isHidden)
        XCTAssertTrue(view.selectionEndHandleView.isHidden)
        XCTAssertFalse(view.touchPressState.isActive)
    }
}
