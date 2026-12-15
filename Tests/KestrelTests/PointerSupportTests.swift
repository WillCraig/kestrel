import UIKit
import XCTest

@testable import Kestrel

/// Issue #7: trackpad/mouse pointer support. Pointer hardware
/// (UITouch of type `.indirectPointer`, display-link momentum) is
/// not available in the simulator test host, so the pure planners
/// are tested directly and the view paths are driven through the
/// same internal entry points the touch handlers call. (XCUITests
/// are deliberately not added tonight per the round's rules.)
final class PointerSupportTests: XCTestCase {

    // MARK: - Word / line ranges

    func testWordRangeSelectsIdentifierWithUnderscoreAndDigits() {
        let text = "hello world_foo2 bar"
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 8, in: text), 6..<16)
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 6, in: text), 6..<16)
    }

    func testWordRangeSelectsPunctuationAndWhitespaceRuns() {
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 1, in: "a+b"), 1..<2)
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 2, in: "a  b"), 1..<3)
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 1, in: "a\nb"), 1..<2)
    }

    func testWordRangeAtDocumentEdges() {
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 3, in: "abc"), 0..<3)
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 99, in: "abc"), 0..<3)
        XCTAssertEqual(PointerSelectionPlanner.wordRange(at: 0, in: ""), 0..<0)
    }

    func testLineRangeIncludesTrailingNewline() {
        let text = "one\ntwo\nthree"
        XCTAssertEqual(PointerSelectionPlanner.lineRange(at: 5, in: text), 4..<8)
        XCTAssertEqual(PointerSelectionPlanner.lineRange(at: 10, in: text), 8..<13)
    }

    func testLineRangeEmptyAndCRLFLines() {
        XCTAssertEqual(PointerSelectionPlanner.lineRange(at: 2, in: "a\n\nb"), 2..<3)
        XCTAssertEqual(PointerSelectionPlanner.lineRange(at: 0, in: "a\r\nb"), 0..<2)
        XCTAssertEqual(PointerSelectionPlanner.lineRange(at: 2, in: "a\r\nb"), 2..<3)
        XCTAssertEqual(PointerSelectionPlanner.lineRange(at: 0, in: ""), 0..<0)
    }

    // MARK: - Click outcomes

    private func outcome(
        _ text: String, click: Int, taps: Int = 1, extend: Bool = false,
        caret: Int = 0, anchor: Int? = nil
    ) -> PointerSelectionPlanner.ClickOutcome {
        PointerSelectionPlanner.clickOutcome(
            in: text, clickCharIndex: click, tapCount: taps, extend: extend,
            currentCaretCharIndex: caret, currentAnchorCharIndex: anchor)
    }

    func testSingleClickPlacesCaret() {
        XCTAssertEqual(outcome("hello world", click: 5),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 5, anchorCharIndex: nil))
        XCTAssertEqual(outcome("hi", click: 99).caretCharIndex, 2, "click clamps to the document")
    }

    func testDoubleAndTripleClickSelectWordAndLine() {
        let text = "hello world\nagain"
        XCTAssertEqual(outcome(text, click: 8, taps: 2),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 11, anchorCharIndex: 6))
        XCTAssertEqual(outcome(text, click: 8, taps: 3),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 12, anchorCharIndex: 0))
        XCTAssertEqual(outcome(text, click: 8, taps: 4),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 12, anchorCharIndex: 0),
                       "tap counts above triple stay line selection")
    }

    func testShiftClickExtendsFromCaretOrAnchor() {
        XCTAssertEqual(outcome("hello world", click: 8, extend: true, caret: 2),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 8, anchorCharIndex: 2))
        XCTAssertEqual(outcome("hello world", click: 5, extend: true, caret: 9, anchor: 3),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 5, anchorCharIndex: 3))
    }

    func testShiftMultiClickExtendsToFarWordOrLineEdge() {
        let text = "hello world\nagain now"
        XCTAssertEqual(outcome(text, click: 8, taps: 2, extend: true, caret: 2),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 11, anchorCharIndex: 2))
        XCTAssertEqual(outcome(text, click: 2, taps: 2, extend: true, caret: 11, anchor: 11),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 0, anchorCharIndex: 11))
        XCTAssertEqual(outcome(text, click: 8, taps: 3, extend: true, caret: 18, anchor: 18),
                       PointerSelectionPlanner.ClickOutcome(caretCharIndex: 0, anchorCharIndex: 18))
    }

    // MARK: - Column ranges

    func testColumnRangesCoverRectangleAcrossShortLines() {
        let text = "abcd\nef\nghijkl"
        let ranges = PointerSelectionPlanner.columnRanges(
            in: text, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)
        XCTAssertEqual(ranges, [1..<3, 6..<7, 9..<11])
    }

    func testColumnRangesAreAscendingWhenDraggingUpwards() {
        let text = "abcd\nef\nghijkl"
        let ranges = PointerSelectionPlanner.columnRanges(
            in: text, anchorLine: 2, anchorColumn: 3, currentLine: 0, currentColumn: 1)
        XCTAssertEqual(ranges, [1..<3, 6..<7, 9..<11])
    }

    func testColumnRangesClampPastLineEndsAndHandleTabs() {
        XCTAssertEqual(
            PointerSelectionPlanner.columnRanges(
                in: "abcd\nef", anchorLine: 1, anchorColumn: 10, currentLine: 1, currentColumn: 12),
            [7..<7], "a rectangle past a short line is an empty range at its end")
        XCTAssertEqual(
            PointerSelectionPlanner.columnRanges(
                in: "\tab\nx", anchorLine: 0, anchorColumn: 0, currentLine: 0, currentColumn: 5),
            [0..<2], "display columns expand the tab to the next tab stop")
        XCTAssertEqual(
            PointerSelectionPlanner.columnRanges(
                in: "", anchorLine: 0, anchorColumn: 0, currentLine: 0, currentColumn: 1),
            [0..<0], "an empty document is one empty line, so one empty segment")
    }

    // MARK: - Momentum

    func testMomentumIgnoresSlowReleasesAndDecaysExponentially() {
        var scroller = MomentumScroller()
        scroller.begin(velocity: CGPoint(x: 0, y: 3))
        XCTAssertFalse(scroller.isActive, "below the stop speed nothing starts")

        scroller.begin(velocity: CGPoint(x: 0, y: 600))
        XCTAssertTrue(scroller.isActive)
        let first = scroller.tick(dt: 1.0 / 120.0)
        XCTAssertEqual(first.y, 5, accuracy: 0.001)
        XCTAssertLessThan(scroller.velocity.y, 600)
        XCTAssertGreaterThan(scroller.velocity.y, 0)
    }

    func testMomentumSettlesAndZeroTicksAreNoOps() {
        var scroller = MomentumScroller()
        scroller.begin(velocity: CGPoint(x: 120, y: 600))
        XCTAssertEqual(scroller.tick(dt: 0), .zero)
        XCTAssertEqual(scroller.tick(dt: -1), .zero)
        var total = CGPoint.zero
        for _ in 0..<600 {
            total.x += scroller.tick(dt: 1.0 / 120.0).x
            total.y += scroller.tick(dt: 1.0 / 120.0).y
            if !scroller.isActive { break }
        }
        XCTAssertFalse(scroller.isActive, "momentum settles")
        XCTAssertEqual(scroller.velocity, .zero)
        XCTAssertGreaterThan(total.y, 100)
        XCTAssertLessThan(total.y, 600, "the glide is bounded by velocity/decay")

        scroller.begin(velocity: CGPoint(x: 0, y: 600))
        XCTAssertEqual(scroller.tick(dt: .nan), .zero)
        XCTAssertFalse(scroller.isActive, "a non-finite dt stops the scroll instead of jumping")
    }

    func testMomentumAxisStopKeepsOtherAxis() {
        var scroller = MomentumScroller()
        scroller.begin(velocity: CGPoint(x: 600, y: 600))
        scroller.setVelocity(x: 0)
        XCTAssertEqual(scroller.velocity.x, 0)
        XCTAssertGreaterThan(scroller.velocity.y, 0)
        XCTAssertTrue(scroller.isActive)
        scroller.cancel()
        XCTAssertFalse(scroller.isActive)
    }

    // MARK: - View: interactions installed, I-beam style

    func testViewInstallsPointerAndContextMenuInteractions() {
        let view = MetalEditorView(text: "abc")
        XCTAssertTrue(view.interactions.contains { $0 is UIPointerInteraction })
        XCTAssertTrue(view.interactions.contains { $0 is UIContextMenuInteraction })
    }

    func testPointerRegionCoversBoundsAndStyleIsBeamOverText() throws {
        let view = makeView(text: "abc")
        let interaction = UIPointerInteraction(delegate: view)
        // XCTUnwrap, not a force-unwrap: a nil region on a host
        // without a pointer service must fail this one test, not
        // trap and kill the whole test host (and the suite's
        // remaining results) with it.
        let region = try XCTUnwrap(view.pointerInteraction(
            interaction,
            regionFor: UIPointerRegionRequest(),
            defaultRegion: UIPointerRegion(rect: view.bounds, identifier: nil)))
        XCTAssertEqual(region.rect, view.bounds)

        let beam = view.pointerInteraction(interaction, styleFor: region)
        XCTAssertNotNil(beam, "the text region gets the I-beam style")

        let elsewhere = UIPointerRegion(rect: view.bounds, identifier: nil)
        XCTAssertNil(view.pointerInteraction(interaction, styleFor: elsewhere),
                     "outside the text region the system pointer is untouched")
    }

    // MARK: - View: column selection editing

    func testColumnDragPublishesRangesAndAnnounces() {
        let view = makeView(text: "abcd\nef\nghijkl")
        selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)
        XCTAssertEqual(view.columnSelectionRanges, [1..<3, 6..<7, 9..<11])
        XCTAssertTrue(view.accessibilityHint?.contains("Column selection active") ?? false)
    }

    func testTypingIntoColumnSelectionInsertsEverywhereOnce() {
        let view = makeView(text: "abcd\nef\nghijkl")
        selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)

        view.insertText("X")

        XCTAssertEqual(view.text, "aXd\neX\ngXjkl")
        XCTAssertEqual(view.caretCharIndex, 9, "caret lands after the last insertion")
        XCTAssertNil(view.columnSelectionRanges)
    }

    func testDeleteBackwardRemovesColumnSegments() {
        let view = makeView(text: "abcd\nef\nghijkl")
        selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)

        view.deleteBackward()

        XCTAssertEqual(view.text, "ad\ne\ngjkl")
        XCTAssertEqual(view.caretCharIndex, 6)
        XCTAssertNil(view.columnSelectionRanges)
    }

    func testKeyboardDeletesRemoveColumnSegmentsNotBoundingRange() {
        for delete: (MetalEditorView) -> Void in [
            { $0.deleteForward(nil) },
            { $0.deleteWordBackward() },
            { $0.deleteWordForward() },
            { $0.deleteToLineStart() },
        ] {
            let view = makeView(text: "abcd\nef\nghijkl")
            selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)
            delete(view)
            XCTAssertEqual(view.text, "ad\ne\ngjkl")
            XCTAssertNil(view.columnSelectionRanges)
        }
    }

    func testCopyAndPasteColumnSelectionPerLine() {
        let view = makeView(text: "abcd\nef\nghijkl")
        selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)

        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "bc\nf\nhi")

        UIPasteboard.general.string = "1\n22\n333"
        view.paste(nil)
        XCTAssertEqual(view.text, "a1d\ne22\ng333jkl")
    }

    func testLinearCaretMoveAndTextChangeClearColumnSelection() {
        let view = makeView(text: "abcd\nef\nghijkl")
        selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)

        let collapsed = view.utf16Offset(forCharIndex: 0)
        view.setSelectedTextRange(EditorTextRange(startOffset16: collapsed, endOffset16: collapsed))
        XCTAssertNil(view.columnSelectionRanges)

        selectColumn(in: view, anchorLine: 0, anchorColumn: 1, currentLine: 2, currentColumn: 3)
        view.text = "replaced"
        XCTAssertNil(view.columnSelectionRanges)
    }

    // MARK: - View: pointer drag select + momentum

    func testPointerDragExtendsSelectionAndKeepsItOnRelease() {
        let view = makeView(text: "hello world")
        view.pointerDragAnchorCharIndex = 0
        view.handlePointerTouchMoved(to: pointForCell(in: view, line: 0, column: 5))
        XCTAssertEqual(view.selectedRange, 0..<5)

        view.handlePointerTouchEnded()
        XCTAssertNil(view.pointerDragAnchorCharIndex)
        XCTAssertEqual(view.selectedRange, 0..<5, "releasing the button keeps the selection")
    }

    func testMomentumAdvancesScrollAndStopsAtBounds() {
        let longText = (0..<100).map { "line\($0) with some text" }.joined(separator: "\n")
        let view = makeView(text: longText)

        view.beginMomentum(velocity: CGPoint(x: 0, y: 600))
        view.advanceMomentum(at: 10)
        let afterFirst = view.scrollOffset.y
        XCTAssertGreaterThan(afterFirst, 0)
        view.advanceMomentum(at: 10 + 1.0 / 120.0)
        XCTAssertGreaterThan(view.scrollOffset.y, afterFirst)

        view.cancelMomentum()
        let settled = view.scrollOffset
        view.advanceMomentum(at: 20)
        XCTAssertEqual(view.scrollOffset, settled)

        // A huge flick clamps at the content bound and stops there.
        let maxY = view.pointerClampedScrollOffset(CGPoint(x: 0, y: 1_000_000)).y
        view.beginMomentum(velocity: CGPoint(x: 0, y: 100_000))
        for step in 0..<240 {
            view.advanceMomentum(at: 30 + Double(step) / 120.0)
        }
        XCTAssertEqual(view.scrollOffset.y, maxY, accuracy: 0.001)
        XCTAssertFalse(view.momentumScroller.isActive)
    }

    // MARK: - View: right-click context menu

    func testContextMenuContentsFollowSelectionState() {
        let view = makeView(text: "hello world")
        UIPasteboard.general.string = "clip"

        var actions = actionsByTitle(view.makePointerContextMenu())
        XCTAssertEqual(Set(actions.keys), ["Copy", "Cut", "Paste", "Select All"])
        XCTAssertEqual(actions["Copy"]?.attributes.contains(.disabled), true)
        XCTAssertEqual(actions["Cut"]?.attributes.contains(.disabled), true)
        XCTAssertEqual(actions["Paste"]?.attributes.contains(.disabled), false)

        selectCharRange(in: view, range: 0..<5)
        actions = actionsByTitle(view.makePointerContextMenu())
        XCTAssertEqual(actions["Copy"]?.attributes.contains(.disabled), false)
        XCTAssertEqual(actions["Cut"]?.attributes.contains(.disabled), false)
    }

    func testRightClickOutsideSelectionSelectsWordFirst() {
        let view = makeView(text: "hello world")
        placeCaret(in: view, charIndex: 0)
        let interaction = UIContextMenuInteraction(delegate: view)
        let point = pointForCell(in: view, line: 0, column: 8)

        let configuration = view.contextMenuInteraction(
            interaction, configurationForMenuAtLocation: point)

        XCTAssertNotNil(configuration)
        XCTAssertEqual(view.selectedRange, 6..<11)
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "world")
    }

    // MARK: - Frame builder: column segments paint as selection

    func testFrameBuilderPaintsAdditionalSelectionRanges() {
        let builder = EditorFrameBuilder()
        let font = MetalEditorView.ctFont(from: MetalEditorView.makeEditorFont())
        let frame = builder.build(
            text: "abcd\nef",
            viewportSize: CGSize(width: 200, height: 100),
            scrollOffset: .zero,
            caretCharIndex: 0,
            selection: nil,
            additionalSelectionRanges: [1..<3, 6..<7],
            font: font)
        let selectionRects = frame.primitives.filter {
            if case .rect(_, _, _, _, let rgba) = $0 {
                return rgba == EditorFrameBuilder.Theme.kestrelNight.selection
            }
            return false
        }
        XCTAssertEqual(selectionRects.count, 2, "one selection rect per column segment")
    }

    // MARK: - Helpers

    private func makeView(text: String) -> MetalEditorView {
        let view = MetalEditorView(text: text)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        return view
    }

    /// Point at the centre of a display cell, in the view's
    /// un-scrolled content coordinates.
    private func pointForCell(in view: MetalEditorView, line: Int, column: Int) -> CGPoint {
        let metrics = view.currentFontMetrics
        return CGPoint(
            x: view.builder.contentInsetLeft + CGFloat(column) * metrics.charAdvance,
            y: view.builder.contentInsetTop + CGFloat(line) * metrics.lineHeight + metrics.lineHeight / 2)
    }

    private func selectColumn(
        in view: MetalEditorView, anchorLine: Int, anchorColumn: Int,
        currentLine: Int, currentColumn: Int
    ) {
        view.columnDragAnchorLine = anchorLine
        view.columnDragAnchorColumn = anchorColumn
        view.isColumnPointerDrag = true
        view.updateColumnSelection(
            forPoint: pointForCell(in: view, line: currentLine, column: currentColumn))
        view.isColumnPointerDrag = false
    }

    private func actionsByTitle(_ menu: UIMenu) -> [String: UIAction] {
        var result: [String: UIAction] = [:]
        for element in menu.children {
            if let action = element as? UIAction {
                result[action.title] = action
            }
        }
        return result
    }

    private func placeCaret(in view: MetalEditorView, charIndex: Int) {
        let offset16 = view.utf16Offset(forCharIndex: charIndex)
        view.setSelectedTextRange(EditorTextRange(startOffset16: offset16, endOffset16: offset16))
    }

    private func selectCharRange(in view: MetalEditorView, range: Range<Int>) {
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: range.lowerBound),
            endOffset16: view.utf16Offset(forCharIndex: range.upperBound)))
    }
}
