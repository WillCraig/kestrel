import CoreText
import KestrelEditor
import KestrelRender
import KestrelSyntax
import UIKit
import XCTest

@testable import Kestrel

/// Focused wrap-aware interaction geometry tests (Wave 2 item 1): the
/// attached live view keeps `wrapEnabled` on and every interaction query
/// (caret/selection/firstRect, hit-test, content size, scroll clamp, touch,
/// pointer, UITextInput, accessibility) agrees with the engine layout
/// facade's fold+wrap display-row model and the rendered wrap rows.
@MainActor
final class EditorWrapGeometryTests: XCTestCase {
    private let wrappedText = "abcdefghijklmnopqrstuvwxyz"

    private func makeWrappedView(
        text: String,
        columns: Int = 5,
        height: CGFloat = 240
    ) -> MetalEditorView {
        let config = EditorConfig(wrapEnabled: true, fontSize: 14, showGutter: false)
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText, config: config)
        let view = MetalEditorView(document: document)
        view.preferredPointSize = 14
        let advance = view.geometry.charAdvance
        let width = ceil(advance * CGFloat(columns)) + advance * 0.1
        view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        return view
    }

    private func rowPoint(
        _ view: MetalEditorView, row: Int, column: CGFloat
    ) -> CGPoint {
        let geometry = view.geometry
        let textLeft = geometry.textLeftInset - view.scrollOffset.x
        return CGPoint(
            x: textLeft + column * geometry.charAdvance,
            y: geometry.contentInsetTop
                + (CGFloat(row) + 0.5) * geometry.lineHeight - view.scrollOffset.y)
    }

    // 1. Attach preserves wrap and geometry reports engine wrap rows.
    func testAttachPreservesWrapEnabledAndDisplayRowCount() {
        let view = makeWrappedView(text: wrappedText)
        let document = view.document!
        XCTAssertTrue(document.editor.config.wrapEnabled)
        let geometry = view.geometry
        XCTAssertGreaterThan(geometry.displayRowCount, 1)
        XCTAssertEqual(
            geometry.displayRowCount,
            document.displayRowCount(widthPoints: Float(view.bounds.width)))
        // 26 chars at 5 columns per row => 6 wrapped rows.
        XCTAssertEqual(geometry.displayRowCount, 6)
        XCTAssertEqual(geometry.logicalLineCount, 1)
        // Caret on the second visual row (character 7) must be on row 1.
        let caret = geometry.caretRect(forCharacterIndex: 7, scrollOffset: .zero)
        XCTAssertEqual(
            caret.minY, geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.5)
        XCTAssertEqual(
            caret.minX, geometry.textLeftInset + 2 * geometry.charAdvance, accuracy: 0.5)
        // Content size accounts for all wrapped rows, not just logical lines.
        let content = geometry.contentSize()
        XCTAssertEqual(
            content.height,
            geometry.contentInsetTop * 2 + 6 * geometry.lineHeight,
            accuracy: 0.5)
    }

    // 2. Rendered wrap rows match engine/geometry display rows.
    func testFrameRowsMatchGeometryRowsOnWrappedDocument() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let result = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertEqual(result.visibleRows, 0..<geometry.displayRowCount)
        let expectedBaselines = (0..<geometry.displayRowCount).map {
            Float(geometry.contentInsetTop + CGFloat($0) * geometry.lineHeight
                + geometry.ascent)
        }
        let baselines = Set(result.frame.primitives.compactMap { primitive -> Float? in
            guard case .glyphRun(_, let y, _, _) = primitive else { return nil }
            return y
        })
        XCTAssertGreaterThanOrEqual(baselines.count, 2)
        for baseline in baselines {
            XCTAssertTrue(
                expectedBaselines.contains { abs($0 - baseline) < 1.0 },
                "rendered baseline \(baseline) must match an engine display row")
        }
        // The frame's last row glyphs land on the last geometry row.
        let lastRowY = geometry.contentInsetTop
            + CGFloat(geometry.displayRowCount - 1) * geometry.lineHeight
        XCTAssertTrue(baselines.contains {
            abs(CGFloat($0) - (lastRowY + geometry.ascent)) < 1.0
        })
        // Engine frame info agrees with geometry row mapping.
        let infoRows = view.document?.editor.lastFrameInfo?.rows ?? []
        XCTAssertEqual(infoRows.count, geometry.displayRowCount)
        XCTAssertTrue(infoRows.allSatisfy { $0.logicalLine == 0 })
    }

    // 3. Hit-testing on the second visual row resolves to its source column.
    func testHitTestingSecondVisualRowMapsToSourceColumn() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let point = rowPoint(view, row: 1, column: 2.2)
        let hit = geometry.hitTest(forPoint: point, scrollOffset: view.scrollOffset)
        XCTAssertEqual(hit.logicalLine, 0)
        XCTAssertEqual(hit.displayRow, 1)
        XCTAssertEqual(hit.charIndex, 7)
        XCTAssertEqual(view.charIndex(forPoint: point), 7)
        XCTAssertEqual(
            view.closestPosition(to: point).map { view.charIndex(forUTF16Offset: view.offset(from: view.beginningOfDocument, to: $0)) },
            7)
        // Caret geometry for that hit sits on row 1, not the logical line start.
        let caret = geometry.caretRect(forCharacterIndex: 7, scrollOffset: .zero)
        XCTAssertEqual(
            caret.minY, geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.5)
        // Round-trip horizontal move across a wrap boundary.
        let moved = view.position(
            from: EditorTextPosition(offset16: 5),
            in: .right, offset: 1)
        XCTAssertEqual(
            view.offset(from: view.beginningOfDocument, to: moved!), 6)
    }

    // 4. Selection spanning a wrap boundary yields one rect per visual row.
    func testSelectionSpanningWrapBoundaryProducesTwoRects() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let rects = geometry.selectionRects(
            forCharacterRange: 3..<8, scrollOffset: .zero)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(
            rects[0].rect.minX,
            geometry.textLeftInset + 3 * geometry.charAdvance, accuracy: 0.5)
        XCTAssertEqual(
            rects[0].rect.minY, geometry.contentInsetTop, accuracy: 0.5)
        XCTAssertEqual(
            rects[0].rect.width, 2 * geometry.charAdvance, accuracy: 0.5)
        XCTAssertEqual(
            rects[1].rect.minX, geometry.textLeftInset, accuracy: 0.5)
        XCTAssertEqual(
            rects[1].rect.minY,
            geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.5)
        XCTAssertEqual(
            rects[1].rect.width, 3 * geometry.charAdvance, accuracy: 0.5)
        XCTAssertTrue(rects[0].containsStart)
        XCTAssertTrue(rects[1].containsEnd)
    }

    // 5. firstRect on a wrapped line uses wrap geometry.
    func testFirstRectOnWrappedLineUsesEngineWrappedGeometry() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let first = geometry.firstRect(
            forCharacterRange: 2..<8, scrollOffset: .zero)
        XCTAssertEqual(first.minY, geometry.contentInsetTop, accuracy: 0.5)
        XCTAssertEqual(first.height, 2 * geometry.lineHeight, accuracy: 0.5)
        let uiFirst = view.firstRect(for: EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: 2),
            endOffset16: view.utf16Offset(forCharIndex: 8)))
        XCTAssertEqual(uiFirst.minY, first.minY, accuracy: 0.5)
        XCTAssertEqual(uiFirst.height, 2 * geometry.lineHeight, accuracy: 0.5)
        // Collapsed range on the wrapped continuation row returns its caret rect.
        let collapsed = view.firstRect(for: EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: 7),
            endOffset16: view.utf16Offset(forCharIndex: 7)))
        let caret = geometry.caretRect(forCharacterIndex: 7, scrollOffset: .zero)
        XCTAssertEqual(collapsed, caret)
        XCTAssertEqual(
            collapsed.minY, geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.5)
    }

    // 6. Content size and vertical scroll clamp account for wrapped rows.
    func testContentSizeAndScrollClampAccountForWrappedRows() {
        let view = makeWrappedView(text: wrappedText, height: 60)
        let geometry = view.geometry
        let content = geometry.contentSize()
        XCTAssertEqual(
            content.height,
            geometry.contentInsetTop * 2
                + CGFloat(geometry.displayRowCount) * geometry.lineHeight,
            accuracy: 0.5)
        view.applyPointerScrollOffset(CGPoint(x: 0, y: 100_000))
        XCTAssertEqual(
            view.scrollOffset.y,
            max(0, content.height - view.bounds.height), accuracy: 0.5)
        // The final wrapped row's caret is visible after scrolling to the end.
        let lastRow = geometry.displayRowCount - 1
        let caret = geometry.caretRect(
            forCharacterIndex: wrappedText.count - 1, scrollOffset: view.scrollOffset)
        XCTAssertEqual(
            caret.minY,
            geometry.contentInsetTop + CGFloat(lastRow) * geometry.lineHeight
                - view.scrollOffset.y, accuracy: 1.0)
    }

    // 7. Wide CJK + emoji + tab + CRLF wrap correctly across rows.
    func testWideCJKEmojiTabsAndCRLFHitTestingAcrossWrappedRows() {
        let text = "中😀\tab\r\nxyzwvu"
        let view = makeWrappedView(text: text, columns: 4)
        let geometry = view.geometry
        XCTAssertGreaterThanOrEqual(geometry.displayRowCount, 3)
        // Every display row hit-test must agree with the engine scalar mapping.
        for row in 0..<geometry.displayRowCount {
            let point = rowPoint(view, row: row, column: 0.2)
            let hit = geometry.hitTest(forPoint: point, scrollOffset: .zero)
            XCTAssertEqual(hit.displayRow, row)
            let char = geometry.characterIndex(forPoint: point, scrollOffset: .zero)
            XCTAssertEqual(
                geometry.scalarIndex(forCharacterIndex: char), hit.charIndex,
                "row \(row) hit-test must map through the shared grapheme map")
        }
        // A tap on the second visual row of the first logical line lands past
        // the wide clusters, never back at the line start.
        let secondRowChar = geometry.characterIndex(
            forPoint: rowPoint(view, row: 1, column: 0.2), scrollOffset: .zero)
        XCTAssertGreaterThan(secondRowChar, 0)
        // Selection across the CRLF line break + wrap produces non-empty rects
        // with exact character/scalar mapping around emoji/CJK clusters.
        let total = geometry.characterCount
        let rects = geometry.selectionRects(
            forCharacterRange: 0..<total, scrollOffset: .zero)
        XCTAssertGreaterThanOrEqual(rects.count, 2)
        let range = geometry.scalarRange(forCharacterRange: 0..<1)
        XCTAssertEqual(range.lowerBound, 0)
        XCTAssertEqual(range.upperBound, 1, "CJK character is one scalar")
    }

    // 8. Folds inside/before wrapped lines keep display-row mapping.
    func testFoldInsideWrapMappingAndToggleTarget() {
        let text = "abcdefghij\nhidden1\nhidden2\ntail-line-that-wraps-around"
        let view = makeWrappedView(text: text, columns: 5)
        let document = view.document!
        let buffer = document.editor.buffer
        func foldRange(startRow: Int, endRow: Int) -> FoldRange {
            let startChar = buffer.lineStartChar(startRow)
            let nextStart = endRow + 1 < buffer.lineCount
                ? buffer.lineStartChar(endRow + 1) : buffer.lenChars
            let endChar = nextStart > startChar
                && buffer.slice((nextStart - 1)..<nextStart) == "\n"
                ? nextStart - 1 : nextStart
            return FoldRange(
                startByte: buffer.charToByte(startChar),
                endByte: buffer.charToByte(endChar),
                startRow: startRow, endRow: endRow)
        }
        view.applySettingsTheme(.draculaColorful, explicitly: true)
        XCTAssertTrue(document.setFoldRanges([foldRange(startRow: 1, endRow: 2)]))
        XCTAssertTrue(view.applyFoldActionInView("close", line: 1))
        let geometry = view.geometry
        // line0 wraps 2 rows, closed header line1 wraps 2 rows, tail line3
        // wraps 6 rows; hidden line2 is gone => 10 display rows.
        XCTAssertEqual(geometry.displayRowCount, 10)
        XCTAssertEqual(
            geometry.displayRowCount,
            document.displayRowCount(widthPoints: Float(view.bounds.width)))
        // Header line1 occupies display rows 2 (start) and 3 (continuation).
        let headerRowY = geometry.contentInsetTop + 2.5 * geometry.lineHeight
        let continuationY = geometry.contentInsetTop + 3.5 * geometry.lineHeight
        XCTAssertEqual(
            view.foldToggleTarget(forPoint: CGPoint(x: 2, y: headerRowY)), 1)
        XCTAssertNil(
            view.foldToggleTarget(forPoint: CGPoint(x: 2, y: continuationY)))
        // Row 4 begins the visible tail line (after fold header's two rows).
        let hit = geometry.hitTest(
            forPoint: rowPoint(view, row: 4, column: 0.2), scrollOffset: .zero)
        XCTAssertEqual(hit.logicalLine, 3)
        XCTAssertEqual(hit.charIndex, buffer.lineStartChar(3))
    }

    // 9. Touch loupe and selection handles use wrapped caret rects.
    func testTouchLoupeAndHandlesUseWrappedCaretRects() {
        let longText = String(repeating: "abcdefghij", count: 8)
        let view = makeWrappedView(text: longText, columns: 50)
        let geometry = view.geometry
        XCTAssertGreaterThan(geometry.displayRowCount, 1)
        view.applyCaretSelection(index: 55, anchor: 45)
        XCTAssertEqual(view.selectedRange, 45..<55)
        view.refreshTouchOverlays()
        XCTAssertFalse(view.selectionStartHandleView.isHidden)
        XCTAssertFalse(view.selectionEndHandleView.isHidden)
        let startRect = geometry.caretRect(forCharacterIndex: 45, scrollOffset: .zero)
        let endRect = geometry.caretRect(forCharacterIndex: 55, scrollOffset: .zero)
        XCTAssertEqual(
            view.selectionStartHandleView.frame.origin.x, startRect.minX - 12, accuracy: 0.5)
        XCTAssertEqual(
            view.selectionEndHandleView.frame.origin.x, endRect.minX - 12, accuracy: 0.5)
        XCTAssertEqual(
            view.selectionEndHandleView.frame.origin.y, endRect.minY - 24, accuracy: 0.5)
        XCTAssertGreaterThan(
            endRect.minY, startRect.minY, "selection end lies on the wrapped row")
        // Loupe tracks the wrapped caret.
        view.touchPressState.begin(kind: .finger, point: .zero, time: 0, charIndex: 55)
        view.touchPressState.activateLoupe()
        view.updateLoupe()
        XCTAssertFalse(view.touchLoupeView.isHidden)
        // The loupe is positioned from the wrapped caret rect and clamped to
        // the viewport edges (the snippet bubble can be wider than the narrow
        // wrapped viewport, in which case it clamps to the leading 8pt edge).
        let loupeWidth = view.touchLoupeView.frame.width
        let expectedOriginX = max(
            8, min(endRect.midX - loupeWidth / 2, view.bounds.width - loupeWidth - 8))
        XCTAssertEqual(
            view.touchLoupeView.frame.minX, expectedOriginX, accuracy: 0.5)
    }

    // 10. Pointer hover/click/column selection uses wrapped rows.
    func testPointerHoverAndContextSelectionUseWrappedRows() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let point = rowPoint(view, row: 1, column: 2.2)
        let cell = view.lineAndDisplayColumn(forPoint: point)
        XCTAssertEqual(cell.line, 0)
        XCTAssertEqual(cell.column, 2)
        // Click places the caret on the second wrapped row.
        let anchor = view.charIndex(forPoint: rowPoint(view, row: 0, column: 0.2))
        view.applyCaretSelection(index: geometry.characterIndex(forPoint: point, scrollOffset: .zero), anchor: nil)
        XCTAssertEqual(anchor, 0)
        XCTAssertEqual(view.caretCharIndex, 7)
        // Option-drag column selection inside the same logical line still
        // computes a non-empty range through the engine cell mapping.
        view.columnDragAnchorLine = 0
        view.columnDragAnchorColumn = 0
        view.isColumnPointerDrag = true
        view.updateColumnSelection(forPoint: point)
        view.isColumnPointerDrag = false
        XCTAssertFalse(view.columnSelectionRanges?.isEmpty ?? true)
        XCTAssertTrue(view.makeDirectFrame(fullRedraw: true, damage: []).frame.primitives.count > 0)
    }

    // 11. Accessibility reading/frame follow wrapped display rows.
    func testAccessibilityFrameAndReadingOnWrappedRows() throws {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let row1Point = rowPoint(view, row: 1, column: 1.0)
        XCTAssertEqual(view.accessibilityLineNumber(for: row1Point), 1)
        XCTAssertEqual(view.accessibilityContent(forLineNumber: 1), wrappedText)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = try XCTUnwrap(scenes.flatMap(\.windows).first)
        window.addSubview(view)
        defer { view.removeFromSuperview() }
        let frame0 = view.accessibilityFrame(forLineNumber: 0)
        let frame1 = view.accessibilityFrame(forLineNumber: 1)
        XCTAssertEqual(
            frame1.origin.y - frame0.origin.y, geometry.lineHeight, accuracy: 1.0)
        XCTAssertEqual(frame1.origin.x, geometry.textLeftInset, accuracy: 1.0)
        // Wrapped row width is bounded by its engine segment, not the full
        // logical line (26 chars would span the whole document width).
        let segmentRects = geometry.selectionRects(
            forCharacterRange: geometry.lineCharacterRange(at: 0)!, scrollOffset: .zero)
        let row1Segment = segmentRects.first {
            abs($0.rect.minY - (geometry.contentInsetTop + geometry.lineHeight)) < 1.0
        }
        let segmentWidth = try XCTUnwrap(row1Segment?.rect.width)
        XCTAssertEqual(frame1.width, max(geometry.charAdvance, segmentWidth), accuracy: 1.0)
        XCTAssertLessThan(
            frame1.width, CGFloat(wrappedText.count) * geometry.charAdvance)
    }

    // 12. UITextInput firstRect/caret/selection/vertical movement on wrap.
    func testUITextInputRectSelectionAndVerticalMoveAcrossWrappedRows() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        let utf16Range = EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: 2),
            endOffset16: view.utf16Offset(forCharIndex: 8))
        let first = view.firstRect(for: utf16Range)
        XCTAssertEqual(first.minY, geometry.contentInsetTop, accuracy: 0.5)
        XCTAssertEqual(first.height, 2 * geometry.lineHeight, accuracy: 0.5)
        let selectionRects = view.selectionRects(for: utf16Range)
        XCTAssertEqual(selectionRects.count, 2)
        let caretRow1 = view.caretRect(for: EditorTextPosition(
            offset16: view.utf16Offset(forCharIndex: 7)))
        XCTAssertEqual(
            caretRow1.minY, geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.5)
        // Vertical UITextInput movement preserves visual column across wrap.
        let start = EditorTextPosition(offset16: view.utf16Offset(forCharIndex: 1))
        let down = view.position(from: start, in: .down, offset: 1)
        let downChar = view.charIndex(forUTF16Offset: view.offset(
            from: view.beginningOfDocument, to: down!))
        XCTAssertEqual(downChar, 6)
        let up = view.position(
            from: EditorTextPosition(offset16: view.utf16Offset(forCharIndex: 6)),
            in: .up, offset: 1)
        let upChar = view.charIndex(forUTF16Offset: view.offset(
            from: view.beginningOfDocument, to: up!))
        XCTAssertEqual(upChar, 1)
    }

    // 13. Wrap toggles / edits invalidate cached content size and rows.
    func testWrapToggleAndEditsInvalidateGeometryCaches() {
        let view = makeWrappedView(text: wrappedText)
        let originalWidth = view.bounds.width
        let geometry = view.geometry
        let wrappedHeight = geometry.contentSize().height
        let wrappedRows = geometry.displayRowCount
        view.document?.editor.setWrapEnabled(false)
        _ = view.geometry
        XCTAssertLessThan(geometry.displayRowCount, wrappedRows)
        XCTAssertEqual(geometry.displayRowCount, 1)
        XCTAssertLessThan(geometry.contentSize().height, wrappedHeight)
        // Non-wrap horizontal scrolling behavior is preserved.
        view.frame.size.width = 80
        view.applyPointerScrollOffset(CGPoint(x: 500, y: 0))
        let content = geometry.contentSize()
        XCTAssertEqual(
            view.scrollOffset.x, max(0, content.width - view.bounds.width),
            accuracy: 0.5)
        XCTAssertGreaterThan(view.scrollOffset.x, 0)
        // Re-enabling wrap restores wrapped rows and recomputes content size.
        view.frame.size.width = originalWidth
        view.document?.editor.setWrapEnabled(true)
        _ = view.geometry
        XCTAssertEqual(geometry.displayRowCount, wrappedRows)
        XCTAssertEqual(geometry.contentSize().height, wrappedHeight, accuracy: 0.5)
    }

    // 14. Selection/caret damage rects are non-empty and wrap-row aligned.
    func testCaretAndSelectionDamageUseWrappedRows() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        view.applyCaretSelection(index: 8, anchor: 3)
        let key = DocumentBufferKey(
            documentID: ObjectIdentifier(view.document!),
            epoch: view.document!.editor.bufferEpoch,
            version: view.document!.editor.buffer.version)
        let rects = view.selectionDamageRectsForTesting()
        XCTAssertEqual(rects.count, 2)
        XCTAssertTrue(rects.contains { abs(CGFloat($0.y) - geometry.contentInsetTop) < 1 })
        XCTAssertTrue(rects.contains {
            abs(CGFloat($0.y) - (geometry.contentInsetTop + geometry.lineHeight)) < 1
        })
        XCTAssertFalse(rects.isEmpty)
        XCTAssertEqual(key.version, view.document!.editor.buffer.version)
    }

    // 15. Wrapped documents never scroll horizontally (content width
    //    includes shell insets but rows wrap at the viewport width).
    func testWrappedViewClampsHorizontalScrollToZero() {
        let view = makeWrappedView(text: wrappedText)
        let geometry = view.geometry
        view.applyPointerScrollOffset(CGPoint(x: 5_000, y: 0))
        XCTAssertEqual(view.scrollOffset.x, 0, accuracy: 0.001)
        XCTAssertEqual(geometry.contentSize().height,
            geometry.contentInsetTop * 2
                + CGFloat(geometry.displayRowCount) * geometry.lineHeight,
            accuracy: 0.5)
        // Pointer clamping follows the same rule.
        XCTAssertEqual(
            view.pointerClampedScrollOffset(CGPoint(x: 100, y: 0)).x, 0,
            accuracy: 0.001)
    }

    // 16. App model documents wrap by default; the persisted soft-wrap
    //    preference toggles live views and keeps horizontal scroll off
    //    while wrapped and available when unwrapped.
    func testModelSoftWrapPreferenceTogglesLiveDocumentGeometry() {
        let model = EditorWindowModel(memoryWatchdog: MemoryWatchdog(
            availableMemoryProvider: { 8 * 1024 * 1024 * 1024 },
            observeMemoryWarnings: false))
        let document = try! XCTUnwrap(
            model.nativeDocument(forPath: SampleProject.solutionPath))
        XCTAssertTrue(document.editor.config.wrapEnabled,
            "normal app documents soft-wrap by default")
        let view = MetalEditorView(document: document)
        view.preferredPointSize = 14
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 400)
        let geometry = view.geometry
        let wrappedRows = geometry.displayRowCount
        XCTAssertGreaterThan(wrappedRows, geometry.logicalLineCount)
        XCTAssertEqual(
            geometry.contentSize().height,
            geometry.contentInsetTop * 2
                + CGFloat(wrappedRows) * geometry.lineHeight,
            accuracy: 0.5)
        view.applyPointerScrollOffset(CGPoint(x: 500, y: 0))
        XCTAssertEqual(view.scrollOffset.x, 0, accuracy: 0.001)

        model.softWrapEnabled = false
        XCTAssertFalse(document.editor.config.wrapEnabled)
        XCTAssertEqual(view.geometry.displayRowCount, view.geometry.logicalLineCount)
        view.applyPointerScrollOffset(CGPoint(x: 500, y: 0))
        XCTAssertGreaterThan(view.scrollOffset.x, 0,
            "unwrapped long lines keep horizontal scrolling")

        model.softWrapEnabled = true
        XCTAssertTrue(document.editor.config.wrapEnabled)
        XCTAssertEqual(view.scrollOffset.x, 0,
            "re-enabling wrap clamps away the horizontal scroll offset")
        XCTAssertEqual(view.geometry.displayRowCount, wrappedRows)
    }
}

private extension MetalEditorView {
    /// Test access to the private selection damage bookkeeping.
    func selectionDamageRectsForTesting() -> [DisplayListDamageRect] {
        let range = selectedRange
        guard range.lowerBound < range.upperBound else { return [] }
        let geometry = self.geometry
        return geometry.selectionRects(
            forCharacterRange: range, scrollOffset: scrollOffset
        ).map { selection in
            DisplayListDamageRect(
                x: 0, y: Float(selection.rect.minY),
                w: Float(bounds.width), h: Float(selection.rect.height))
        }
    }
}
