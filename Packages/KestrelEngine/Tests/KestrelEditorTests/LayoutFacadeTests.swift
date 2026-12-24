import CoreGraphics
import CoreText
import KestrelBuffer
import KestrelRender
import KestrelSyntax
import KestrelText
import XCTest

@testable import KestrelEditor

/// Additive engine layout/hit-test facade (architecture §4.4 / §6.1–6.4 / §7;
/// UIKit cutover plan §2.7 item 8, Stage U0-Layout).
///
/// Fixtures are ported from the shell's `EditorFrameBuilder`,
/// `TouchSelectionTests`/`TouchSelectionPlanner`, and `FoldsTests` where
/// noted, plus CoreText/default-context switching and fold+wrap cases that
/// the shell builder could not represent. No app target code is imported.
final class LayoutFacadeTests: XCTestCase {
    // Deterministic synthetic metrics matching the shell's touch fixtures:
    // 10pt advance, 20pt line height, default builder insets (top 10, left 14).
    // MonospaceShaper ratio 0.5 at 20pt gives advance 10 and FontMetrics
    // lineHeight 20 (ascent 16, descent 4).
    private func syntheticEditor(
        _ text: String,
        tabWidth: Int = 4,
        showGutter: Bool = false,
        wrap: Bool = false
    ) -> Editor {
        let config = EditorConfig(
            wrapEnabled: wrap, fontSize: 20, tabWidth: tabWidth,
            showGutter: showGutter)
        let editor = Editor(buffer: Buffer.fromText(text), config: config)
        editor.shaper = MonospaceShaper()
            .withCharWidthRatio(0.5)
            .withTabWidth(tabWidth)
        return editor
    }

    private func monoFont(_ size: Float = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, CGFloat(size), nil)
    }

    private func foldRange(
        _ editor: Editor, startRow: Int, endRow: Int
    ) -> FoldRange {
        let start = editor.buffer.lineStartChar(startRow)
        let end = editor.buffer.lineStartChar(endRow + 1) - 1
        return FoldRange(
            startByte: editor.buffer.charToByte(start),
            endByte: editor.buffer.charToByte(end),
            startRow: startRow, endRow: endRow)
    }

    // MARK: - Lines / tabs / columns (EditorFrameBuilder origin)

    // RenderLogicTests.testSplitLinesHandlesLFAndCRLF /
    // testSplitLinesTrailingNewlineYieldsEmptyLastLine, scalar-index contract.
    func testSplitLinesLFCRLFAndTrailingNewlineScalarOffsets() {
        let editor = Editor.fromText("one\r\ntwo\nthree")
        let lines = editor.splitLines()
        XCTAssertEqual(lines.map(\.text), ["one", "two", "three"])
        XCTAssertEqual(lines.map(\.startCharIndex), [0, 5, 9])
        XCTAssertEqual(lines.map(\.endCharIndex), [3, 8, 14])
        XCTAssertEqual(lines.map(\.terminatorLength), [2, 1, 0])

        let trailing = Editor.fromText("a\n")
        let trailingLines = trailing.splitLines()
        XCTAssertEqual(trailingLines.map(\.text), ["a", ""])
        XCTAssertEqual(trailingLines.map(\.startCharIndex), [0, 2])
        XCTAssertEqual(trailingLines.map(\.endCharIndex), [1, 2])
        XCTAssertEqual(trailingLines.last?.terminatorLength, 0)

        let empty = Editor.fromText("")
        XCTAssertEqual(empty.splitLines().map(\.text), [""])
        XCTAssertEqual(empty.splitLines().first?.startCharIndex, 0)
        XCTAssertEqual(empty.splitLines().first?.endCharIndex, 0)
        XCTAssertEqual(empty.line(at: 0)?.text, "")
        XCTAssertNil(empty.line(at: 1))
        XCTAssertEqual(empty.lineText(at: 0), "")
        XCTAssertNil(empty.lineText(at: -1))
    }

    // RenderLogicTests.testExpandedLineAlignsTabsToStops and
    // testLineAndDisplayColumnAccountsForTabs.
    func testExpandedLineAndDisplayColumnParity() {
        let editor = syntheticEditor("a\tb\ncd")
        XCTAssertEqual(editor.expandedLine("a\tb"), "a   b")
        XCTAssertEqual(editor.expandedLine("\tx"), "    x")
        XCTAssertEqual(editor.expandedLine("abcd\tx"), "abcd    x")
        XCTAssertEqual(editor.expandedLine(atLogicalLine: 0), "a   b")
        XCTAssertNil(editor.expandedLine(atLogicalLine: 9))

        let atB = editor.lineAndDisplayColumn(forCharIndex: 2)
        XCTAssertEqual(atB.line, 0)
        XCTAssertEqual(atB.column, 4, "tab at col 1 advances to stop 4")
        let atD = editor.lineAndDisplayColumn(forCharIndex: 5)
        XCTAssertEqual(atD.line, 1)
        XCTAssertEqual(atD.column, 1)

        // RenderLogicTests.testCharIndexForLineAndColumnSnapsAtClusterMidpoint.
        let tabbed = Editor.fromText("a\tb")
        XCTAssertEqual(tabbed.charIndex(forLine: 0, displayColumn: 2), 1)
        XCTAssertEqual(tabbed.charIndex(forLine: 0, displayColumn: 3), 2)
        XCTAssertEqual(tabbed.charIndex(forLine: 0, displayColumn: 99), 3)
        XCTAssertEqual(Editor.fromText("x\ny").charIndex(forLine: 99, displayColumn: 0), 2)
    }

    // EditorFrameBuilder.charIndex midpoint/tie rule (ties downstream),
    // extended to KestrelText wide/emoji/combining clusters and scalar offsets.
    func testCharIndexMidpointTiesAndNonASCIIBoundaries() {
        let tabbed = Editor.fromText("a\tb")
        XCTAssertEqual(tabbed.charIndex(forLine: 0, displayColumn: -1), 0)
        XCTAssertEqual(
            tabbed.charIndex(forLine: 0, displayColumn: 2.5), 2,
            "exact midpoint advances (ties downstream)")
        XCTAssertEqual(
            tabbed.charIndex(forLine: 0, displayColumn: .nan), 3,
            "NaN comparisons fail through to the line end")

        let wide = Editor.fromText("a中b")
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 1.9), 1)
        XCTAssertEqual(
            wide.charIndex(forLine: 0, displayColumn: 2.0), 2,
            "wide cluster midpoint tie advances past 中")
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 3.0), 2)
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 3.5), 3)

        let emoji = Editor.fromText("a😀b")
        XCTAssertEqual(emoji.charIndex(forLine: 0, displayColumn: 1.9), 1)
        XCTAssertEqual(emoji.charIndex(forLine: 0, displayColumn: 2.0), 2)
        XCTAssertEqual(emoji.charIndex(forLine: 0, displayColumn: 3.5), 3)

        let combining = Editor.fromText("e\u{301}x")
        XCTAssertEqual(combining.charIndex(forLine: 0, displayColumn: 0.4), 0)
        XCTAssertEqual(
            combining.charIndex(forLine: 0, displayColumn: 0.5), 2,
            "combining cluster spans two scalars and advances together")
    }

    // FoldsTests.testViewRevealColumnIsCharacterColumnOnTabbedLine.
    func testRevealCharacterColumnOnTabbedLine() {
        let editor = Editor.fromText("\tfoo\nbar")
        XCTAssertEqual(
            editor.charIndex(forLine: 0, characterColumn: 1), 1,
            "character column 2 (0-based 1) is after the leading tab")
        XCTAssertEqual(editor.charIndex(forLine: 0, characterColumn: 4), 4)
        XCTAssertEqual(editor.lineAndCharacterColumn(forCharIndex: 4).line, 0)
        XCTAssertEqual(editor.lineAndCharacterColumn(forCharIndex: 4).column, 4)
        XCTAssertEqual(editor.lineAndCharacterColumn(forCharIndex: 0).line, 0)
        XCTAssertEqual(editor.lineAndCharacterColumn(forCharIndex: 0).column, 0)
    }

    // MARK: - Geometry (EditorFrameBuilder / TouchSelectionTests origins)

    // RenderLogicTests.testFrameHasBackgroundGlyphsAndCaretInPaintOrder and
    // FoldsTests caretRect geometry, with default shell insets and padding.
    func testCaretRectGeometryDefaultAndGutter() {
        let noGutter = syntheticEditor("abcd\nxy", showGutter: false)
        let rect = noGutter.caretRect(forCharIndex: 2)
        XCTAssertEqual(rect.minX, 14 + 2 * 10, accuracy: 0.001)
        XCTAssertEqual(rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(rect.width, 10, accuracy: 0.001)
        XCTAssertEqual(rect.height, 20, accuracy: 0.001)

        let line2 = noGutter.caretRect(forCharIndex: 6)
        XCTAssertEqual(line2.minX, 14 + 10, accuracy: 0.001)
        XCTAssertEqual(line2.minY, 30, accuracy: 0.001)

        // Builder gutter: digits * advance + 2 * max(6, advance * 0.75).
        let withGutter = syntheticEditor("abcd\nxy", showGutter: true)
        XCTAssertEqual(withGutter.layoutGutterWidth(), 25, accuracy: 0.001)
        XCTAssertEqual(withGutter.textLeftInset(), 39, accuracy: 0.001)
        let gutterRect = withGutter.caretRect(forCharIndex: 2)
        XCTAssertEqual(gutterRect.minX, 39 + 2 * 10, accuracy: 0.001)

        // Frame gutter remains (digits + 2) * advance and matches last frame.
        XCTAssertEqual(withGutter.gutterWidth, 30, accuracy: 0.001)
        XCTAssertEqual(
            withGutter.layoutGutterWidth(options: .frame), 30, accuracy: 0.001)
        XCTAssertEqual(
            withGutter.textLeftInset(options: .frame), 30, accuracy: 0.001)
    }

    // RenderLogicTests.testFrameSelectionRectPaintedUnderGlyphs and the
    // shell's UITextInput selectionRects geometry.
    func testSelectionRectsAndFirstRectGeometry() {
        let editor = syntheticEditor("abcd\nxy", showGutter: false)
        let rects = editor.selectionRects(forCharRange: 1..<4)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].rect.minX, 14 + 10, accuracy: 0.001)
        XCTAssertEqual(rects[0].rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(rects[0].rect.width, 30, accuracy: 0.001)
        XCTAssertEqual(rects[0].rect.height, 20, accuracy: 0.001)
        XCTAssertTrue(rects[0].containsStart)
        XCTAssertTrue(rects[0].containsEnd)

        // Multi-line range "cd\nxy" (scalars 2..<7 in "abcd\nxy").
        let multiline = editor.selectionRects(forCharRange: 2..<7)
        XCTAssertEqual(multiline.count, 2)
        XCTAssertEqual(multiline[0].rect.minX, 14 + 20, accuracy: 0.001)
        XCTAssertEqual(multiline[0].rect.width, 20, accuracy: 0.001)
        XCTAssertEqual(multiline[1].rect.minX, 14, accuracy: 0.001)
        XCTAssertEqual(multiline[1].rect.minY, 30, accuracy: 0.001)
        XCTAssertEqual(multiline[1].rect.width, 20, accuracy: 0.001)

        // Selection covering only the newline highlights the line end cell.
        let newline = editor.selectionRects(forCharRange: 4..<5)
        XCTAssertEqual(newline.count, 1)
        XCTAssertEqual(newline[0].rect.minX, 14 + 40, accuracy: 0.001)
        XCTAssertEqual(newline[0].rect.width, 10, accuracy: 0.001)

        // Empty selection has no selection rects; firstRect falls back to caret.
        XCTAssertTrue(editor.selectionRects(forCharRange: 2..<2).isEmpty)
        let first = editor.firstRect(forCharRange: 2..<2)
        XCTAssertEqual(first.minX, 34, accuracy: 0.001)
        XCTAssertEqual(first.width, 10, accuracy: 0.001)

        let span = editor.firstRect(forCharRange: 1..<4)
        XCTAssertEqual(span.minX, 24, accuracy: 0.001)
        XCTAssertEqual(span.width, 30, accuracy: 0.001)
    }

    // RenderLogicTests.testContentSizeUsesWidestLine and
    // testVisibleLineRangePadsAndClamps.
    func testContentSizeVisibleRangeAndGeometryParity() {
        let editor = syntheticEditor("a\nlonger line", showGutter: false)
        let size = editor.contentSize()
        XCTAssertEqual(size.width, 14 * 2 + 11 * 10, accuracy: 0.001)
        XCTAssertEqual(size.height, 10 * 2 + 2 * 20, accuracy: 0.001)

        let gutterEditor = syntheticEditor("a\nlonger line", showGutter: true)
        let gutterSize = gutterEditor.contentSize()
        XCTAssertEqual(
            gutterSize.width, (14 + 25) + 11 * 10 + 14, accuracy: 0.001)

        let lines = (0..<100).map { "line \($0)" }.joined(separator: "\n")
        let tall = syntheticEditor(lines, showGutter: false)
        let range = tall.visibleDisplayRows(
            scrollOffsetY: 0, viewportHeight: 3 * 20)
        XCTAssertEqual(range.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(range.count, 3)
        XCTAssertLessThanOrEqual(range.count, 8)

        let end = tall.visibleDisplayRows(
            scrollOffsetY: 20 * 500, viewportHeight: 3 * 20)
        XCTAssertLessThanOrEqual(end.upperBound, 100)
        XCTAssertEqual(
            Editor.fromText("x").visibleDisplayRows(
                scrollOffsetY: 0, viewportHeight: 100,
                widthPoints: 400
            ).upperBound, 1)

        let geometry = editor.layoutGeometry(widthPoints: 400)
        XCTAssertEqual(geometry.totalDisplayRows, 2)
        XCTAssertEqual(geometry.totalLogicalLines, 2)
        XCTAssertEqual(geometry.contentInsetTop, 10)
        XCTAssertEqual(geometry.contentInsetLeft, 14)
        XCTAssertEqual(geometry.gutterWidth, 0)
        XCTAssertEqual(geometry.textLeftInset, 14)
        XCTAssertEqual(geometry.lineHeight, 20)
        XCTAssertEqual(geometry.charAdvance, 10)
        XCTAssertEqual(geometry.wrapGutterWidth, editor.gutterWidth)
        XCTAssertEqual(geometry.wrapWidth, 400 - editor.gutterWidth)
    }

    // TouchSelectionTests.testPointSnapsAtGraphemeMidpoint /
    // testPointClampsPastLineEndAndBelowText, ported through the engine facade.
    func testHitTestingPointMidpointsTiesAndClamps() {
        let editor = syntheticEditor("abcd\nxy", showGutter: false)
        XCTAssertEqual(editor.charIndex(forPoint: CGPoint(x: 24, y: 15)), 1)
        XCTAssertEqual(editor.charIndex(forPoint: CGPoint(x: 29, y: 15)), 2)
        XCTAssertEqual(
            editor.charIndex(forPoint: CGPoint(x: 19, y: 15)), 1,
            "0.5 midpoint tie advances downstream")
        XCTAssertEqual(editor.charIndex(forPoint: CGPoint(x: 999, y: 15)), 4)
        XCTAssertEqual(
            editor.charIndex(forPoint: CGPoint(x: 14, y: 999)), 5,
            "below the text clamps to the last row")

        let hit = editor.hitTest(CGPoint(x: 24, y: 15))
        XCTAssertEqual(hit.charIndex, 1)
        XCTAssertEqual(hit.logicalLine, 0)
        XCTAssertEqual(hit.displayRow, 0)
        XCTAssertEqual(hit.displayColumn, 1)
        let cell = editor.lineAndDisplayColumn(forPoint: CGPoint(x: 24, y: 15))
        XCTAssertEqual(cell.line, 0)
        XCTAssertEqual(cell.column, 1)

        // TouchSelectionTests.testPointNeverLandsInsideEmoji: the engine
        // width model gives emoji two columns (KestrelText §4.4), so the
        // midpoint lands at display column 2 rather than the shell builder's
        // one-Character-per-emoji column 1.5.
        let emoji = syntheticEditor("a\u{1F600}b", showGutter: false)
        for step in stride(from: 14.0, through: 64.0, by: 2.0) {
            let index = emoji.charIndex(forPoint: CGPoint(x: step, y: 15))
            XCTAssertTrue((0...3).contains(index), "x=\(step) landed on \(index)")
        }
        XCTAssertEqual(emoji.charIndex(forPoint: CGPoint(x: 34, y: 15)), 2)
        XCTAssertEqual(emoji.charIndex(forPoint: CGPoint(x: 49, y: 15)), 3)
    }

    // FoldsTests.testBuilderDrawsPlaceholderGutterIndicatorAndSkipHiddenRows /
    // testBuilderHitTestingResolvesDisplayRowsOnly, with engine fold state.
    func testFoldDisplayRowsCaretHitTestAndContentSize() {
        let text = "func a() {\n    one()\n    two()\n}\nlet z = 3"
        let editor = syntheticEditor(text, showGutter: true)
        editor.setFoldRanges([foldRange(editor, startRow: 0, endRow: 3)])
        editor.applyFoldAction(.close, line: 0)

        XCTAssertEqual(editor.displayRowCount(widthPoints: 400), 2)
        XCTAssertEqual(editor.logicalLineForDisplayRow(0, widthPoints: 400), 0)
        XCTAssertEqual(editor.logicalLineForDisplayRow(1, widthPoints: 400), 4)
        XCTAssertEqual(editor.displayRowForLogicalLine(4, widthPoints: 400), 1)
        XCTAssertEqual(
            editor.displayRowForLogicalLine(2, widthPoints: 400), 0,
            "hidden lines map to the fold header row")

        let line4Start = editor.buffer.lineStartChar(4)
        let caret = editor.caretRect(forCharIndex: line4Start)
        XCTAssertEqual(caret.minY, 10 + 20, accuracy: 0.001)
        XCTAssertEqual(caret.minX, 39, accuracy: 0.001)

        let point = CGPoint(x: 39 + 4 * 10, y: 10 + 20 + 5)
        let hit = editor.hitTest(point)
        XCTAssertEqual(hit.logicalLine, 4)
        XCTAssertEqual(hit.displayRow, 1)
        XCTAssertEqual(hit.displayColumn, 4)
        XCTAssertEqual(hit.charIndex, line4Start + 4)
        let (line, column) = editor.lineAndCharacterColumn(forCharIndex: hit.charIndex)
        XCTAssertEqual(line, 4)
        XCTAssertEqual(column, 4)

        let size = editor.contentSize(widthPoints: 400)
        let placeholder = "  ... 3 lines"
        let expectedColumns = max(10 + placeholder.count, 9)
        let expectedWidth = (14 + 25) + Float(expectedColumns) * 10 + 14
        XCTAssertEqual(size.width, CGFloat(expectedWidth), accuracy: 0.01)
        XCTAssertEqual(size.height, 10 * 2 + 2 * 20, accuracy: 0.01)
        XCTAssertEqual(
            editor.visibleLogicalLines(
                scrollOffsetY: 0, viewportHeight: 40, widthPoints: 400),
            0..<5)
    }

    // Fold + soft-wrap composition: display rows are wrapped segments of
    // visible lines, hidden lines collapse to their header row.
    func testFoldAndWrapDisplayRowsCaretAndHitTesting() {
        let text = "aaa bbb ccc\nhidden\nlast"
        let editor = syntheticEditor(text, showGutter: false, wrap: true)
        editor.setFoldRanges([foldRange(editor, startRow: 0, endRow: 1)])
        editor.applyFoldAction(.close, line: 0)
        let width: Float = 7 * 10

        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 3)
        XCTAssertEqual(editor.logicalLineForDisplayRow(0, widthPoints: width), 0)
        XCTAssertEqual(editor.logicalLineForDisplayRow(1, widthPoints: width), 0)
        XCTAssertEqual(editor.logicalLineForDisplayRow(2, widthPoints: width), 2)
        XCTAssertEqual(editor.displayRowForLogicalLine(2, widthPoints: width), 2)
        XCTAssertEqual(editor.displayRowForLogicalLine(1, widthPoints: width), 0)
        XCTAssertEqual(
            editor.logicalLines(inDisplayRows: 0..<3, widthPoints: width),
            [0, 0, 2])

        // Caret at segment boundary (scalar 8) belongs to the continuation row.
        let boundary = editor.caretRect(forCharIndex: 8, widthPoints: width)
        XCTAssertEqual(boundary.minY, 10 + 20, accuracy: 0.001)
        XCTAssertEqual(boundary.minX, 14, accuracy: 0.001)
        let lastStart = editor.buffer.lineStartChar(2)
        let lastCaret = editor.caretRect(forCharIndex: lastStart, widthPoints: width)
        XCTAssertEqual(lastCaret.minY, 10 + 2 * 20, accuracy: 0.001)

        let hit = editor.hitTest(
            CGPoint(x: 14 + 1.5 * 10, y: 10 + 20 + 5), widthPoints: width)
        XCTAssertEqual(hit.displayRow, 1)
        XCTAssertEqual(hit.logicalLine, 0)
        XCTAssertEqual(hit.charIndex, 10)
        XCTAssertEqual(
            editor.charIndex(forDisplayRow: 1, displayColumn: 1.5, widthPoints: width),
            10)

        let selection = editor.selectionRects(forCharRange: 4..<9, widthPoints: width)
        XCTAssertEqual(selection.count, 2)
        XCTAssertEqual(selection[0].rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(selection[1].rect.minY, 30, accuracy: 0.001)
    }

    // Wrapped continuation rows preserve leading indent as virtual points
    // (WrapTests.testContinuationPreservesIndent origin); caret/hit-testing
    // include the indent in row display columns.
    func testWrappedContinuationIndentGeometry() {
        let text = "    aaaa bbbb cccc"
        let editor = syntheticEditor(text, showGutter: false, wrap: true)
        let width: Float = 10 * 10
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 3)

        // Segment row 1 starts at byte/scalar 9 with 4-column continuation indent.
        let caret = editor.caretRect(forCharIndex: 9, widthPoints: width)
        XCTAssertEqual(caret.minX, 14 + 40, accuracy: 0.001)
        XCTAssertEqual(caret.minY, 10 + 20, accuracy: 0.001)

        let beforeB = editor.hitTest(
            CGPoint(x: 14 + 40 + 0.25 * 10, y: 10 + 20 + 5), widthPoints: width)
        XCTAssertEqual(beforeB.charIndex, 9)
        let afterB = editor.hitTest(
            CGPoint(x: 14 + 40 + 0.5 * 10, y: 10 + 20 + 5), widthPoints: width)
        XCTAssertEqual(afterB.charIndex, 10)
        XCTAssertEqual(afterB.displayColumn, 5)
    }

    // MARK: - CoreText/default layout context

    // CoreTextFrameTests origin: active frame context records the supplied
    // CTFont's advance/metrics and display/wrap/gutter helpers stay in sync
    // without rebuilding after the frame.
    func testCoreTextLayoutContextAndDefaultFrameSwitching() throws {
        let text = "aaa bbb ccc ddd\neee"
        let config = EditorConfig(wrapEnabled: true, fontSize: 14)
        let editor = Editor(buffer: Buffer.fromText(text), config: config)
        let defaultAdvance = editor.shaper.charAdvance(size: editor.fontSize)
        let defaultMetrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)

        // No frame rendered yet: default Monospace metrics from current config.
        let initial = editor.activeLayoutContext
        XCTAssertFalse(initial.isCoreText)
        XCTAssertEqual(initial.charAdvance, defaultAdvance, accuracy: 1e-5)
        XCTAssertEqual(initial.lineHeight, defaultMetrics.lineHeight, accuracy: 1e-5)
        XCTAssertEqual(initial.tabWidth, 4)
        XCTAssertEqual(initial.viewportWidth, 0)
        XCTAssertNil(editor.activeLayoutFont)

        let font14 = monoFont(14)
        let font20 = monoFont(20)
        let shaper = CoreTextMonospaceShaper()
        let advance14 = shaper.charAdvance(for: font14)
        let advance20 = shaper.charAdvance(for: font20)
        let metrics14 = shaper.fontMetrics(font14)
        let metrics20 = shaper.fontMetrics(font20)
        let viewport = Viewport(0, 3, 9 * advance14)

        _ = editor.frameWithCoreText(viewport, font: font14)
        let core14 = editor.activeLayoutContext
        XCTAssertTrue(core14.isCoreText)
        XCTAssertEqual(core14.fontIdentity, CoreTextMonospaceShaper.fontIdentity(for: font14))
        XCTAssertEqual(core14.fontSize, 14)
        XCTAssertEqual(core14.charAdvance, advance14, accuracy: 1e-5)
        XCTAssertEqual(core14.ascent, metrics14.ascent, accuracy: 1e-5)
        XCTAssertEqual(core14.descent, metrics14.descent, accuracy: 1e-5)
        XCTAssertEqual(core14.lineHeight, metrics14.lineHeight, accuracy: 1e-5)
        XCTAssertEqual(core14.tabWidth, 4)
        XCTAssertEqual(core14.viewportWidth, viewport.widthPoints)
        XCTAssertEqual(core14.viewportRowCount, 3)
        XCTAssertEqual(core14.gutterWidth, editor.gutterWidth, accuracy: 1e-5)
        XCTAssertEqual(core14.textWidth, viewport.widthPoints - editor.gutterWidth, accuracy: 1e-5)
        let activeFont = try XCTUnwrap(editor.activeLayoutFont)
        XCTAssertTrue(CFEqual(activeFont, font14))
        let frameCaret = editor.caretRect(
            forCharIndex: 0, widthPoints: viewport.widthPoints, options: .frame)
        XCTAssertEqual(
            frameCaret.minX, CGFloat(editor.gutterWidth), accuracy: 0.001)
        XCTAssertEqual(frameCaret.minY, 0, accuracy: 0.001)
        let viewportLines = editor.viewportLogicalLines(
            Viewport(0, editor.lastFrameInfo?.totalDisplayRows ?? 0, viewport.widthPoints))
        XCTAssertEqual(viewportLines.lowerBound, 0)
        XCTAssertEqual(viewportLines.upperBound, editor.buffer.lineCount)

        // Display queries use the CoreText advance and the already-built wrap
        // map: no rebuild/thrash on the same viewport width.
        let wrapGenAfterFrame = editor.wrapGeneration
        let total = editor.displayRowCount(widthPoints: viewport.widthPoints)
        XCTAssertEqual(total, editor.lastFrameInfo?.totalDisplayRows)
        XCTAssertGreaterThan(total, 1)
        var previousLine = -1
        for row in 0..<total {
            let line = try XCTUnwrap(
                editor.logicalLineForDisplayRow(row, widthPoints: viewport.widthPoints))
            let firstRow = try XCTUnwrap(
                editor.displayRowForLogicalLine(line, widthPoints: viewport.widthPoints))
            XCTAssertLessThanOrEqual(firstRow, row)
            if line != previousLine {
                XCTAssertEqual(firstRow, row)
                previousLine = line
            }
        }
        XCTAssertEqual(
            editor.wrapGeneration, wrapGenAfterFrame,
            "same-width display queries must reuse the CoreText wrap map")
        let digits = String(editor.buffer.lineCount).count
        XCTAssertEqual(editor.gutterWidth, Float(digits + 2) * advance14, accuracy: 1e-4)

        // Switching to another CTFont updates context and re-wraps with the
        // new advance; same-width queries again do not thrash.
        _ = editor.frameWithCoreText(viewport, font: font20)
        let core20 = editor.activeLayoutContext
        XCTAssertEqual(core20.charAdvance, advance20, accuracy: 1e-5)
        XCTAssertEqual(core20.lineHeight, metrics20.lineHeight, accuracy: 1e-5)
        XCTAssertEqual(core20.fontIdentity, CoreTextMonospaceShaper.fontIdentity(for: font20))
        let wrapGenAfterFontSwitch = editor.wrapGeneration
        let total20 = editor.displayRowCount(widthPoints: viewport.widthPoints)
        XCTAssertEqual(total20, editor.lastFrameInfo?.totalDisplayRows)
        XCTAssertEqual(editor.wrapGeneration, wrapGenAfterFontSwitch)

        // Default frame path switches back to Monospace metrics and stays
        // byte-identical to a fresh editor's default frame.
        let beforeDefault = try encode(editor.frameWithTheme(viewport, theme: .default))
        let defaultContext = editor.activeLayoutContext
        XCTAssertFalse(defaultContext.isCoreText)
        XCTAssertEqual(defaultContext.charAdvance, defaultAdvance, accuracy: 1e-5)
        XCTAssertEqual(defaultContext.lineHeight, defaultMetrics.lineHeight, accuracy: 1e-5)
        XCTAssertNil(editor.activeLayoutFont)
        let wrapGenAfterDefault = editor.wrapGeneration
        XCTAssertEqual(
            editor.displayRowCount(widthPoints: viewport.widthPoints),
            editor.lastFrameInfo?.totalDisplayRows)
        XCTAssertEqual(editor.wrapGeneration, wrapGenAfterDefault)

        let fresh = Editor(buffer: Buffer.fromText(text), config: config)
        let freshBytes = try encode(fresh.frameWithTheme(viewport, theme: .default))
        XCTAssertEqual(beforeDefault, freshBytes)
    }

    // No frame yet falls back to current default config; tab-width changes
    // after a CoreText frame rebuild the wrap map with the CoreText advance.
    func testLayoutContextConfigChangesAndNoFrameFallback() {
        let editor = syntheticEditor("a\tb", tabWidth: 4, showGutter: false, wrap: true)
        XCTAssertFalse(editor.activeLayoutContext.isCoreText)
        XCTAssertEqual(editor.activeLayoutContext.charAdvance, 10, accuracy: 1e-5)
        let preFrameRows = editor.displayRowCount(widthPoints: 60)
        XCTAssertEqual(preFrameRows, 1)

        let font = monoFont(14)
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let width = Float(5.5) * advance
        _ = editor.frameWithCoreText(Viewport(0, 2, width), font: font)
        XCTAssertTrue(editor.activeLayoutContext.isCoreText)
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 1)

        // Changing tabWidth updates wrap/shaping context without dropping the
        // last frame's font advance.
        editor.config.tabWidth = 8
        XCTAssertEqual(editor.activeLayoutContext.charAdvance, advance, accuracy: 1e-5)
        XCTAssertEqual(editor.activeLayoutContext.tabWidth, 8)
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 2)
        XCTAssertEqual(editor.expandedLine("a\tb"), "a       b")

        // A later CoreText frame is authoritative again.
        _ = editor.frameWithCoreText(Viewport(0, 2, width), font: font)
        XCTAssertEqual(editor.activeLayoutContext.tabWidth, 8)
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 2)
    }

    // Invalid viewport/geometry inputs sanitize without traps and return
    // finite, non-negative geometry (frame.rs degenerate viewport contract).
    func testInvalidInputsClampAndSanitize() {
        let editor = syntheticEditor("abc\ndef", showGutter: true, wrap: true)
        let font = monoFont(14)
        for viewport in [
            Viewport(0, 0, 0),
            Viewport(-5, -2, -10),
            Viewport(0, 2, .nan),
            Viewport(0, 2, .infinity),
        ] {
            _ = editor.frameWithCoreText(viewport, font: font)
            XCTAssertTrue(editor.activeLayoutContext.charAdvance.isFinite)
            XCTAssertTrue(editor.activeLayoutContext.viewportWidth.isFinite)
            XCTAssertGreaterThanOrEqual(editor.activeLayoutContext.viewportWidth, 0)
            let rect = editor.caretRect(forCharIndex: 99, widthPoints: viewport.widthPoints)
            XCTAssertTrue(rect.minX.isFinite && rect.minY.isFinite)
            XCTAssertTrue(rect.width.isFinite && rect.height.isFinite)
            XCTAssertGreaterThanOrEqual(rect.width, 0)
            let hit = editor.hitTest(
                CGPoint(x: CGFloat.nan, y: .infinity),
                widthPoints: viewport.widthPoints)
            XCTAssertGreaterThanOrEqual(hit.charIndex, 0)
            XCTAssertLessThanOrEqual(hit.charIndex, editor.buffer.lenChars)
            XCTAssertGreaterThanOrEqual(hit.displayRow, 0)
            XCTAssertGreaterThanOrEqual(hit.displayColumn, 0)
            let size = editor.contentSize(widthPoints: viewport.widthPoints)
            XCTAssertTrue(size.width.isFinite && size.height.isFinite)
            XCTAssertGreaterThanOrEqual(size.width, 0)
            XCTAssertGreaterThanOrEqual(size.height, 0)
            let rows = editor.visibleDisplayRows(
                scrollOffsetY: .nan, viewportHeight: -.infinity,
                widthPoints: viewport.widthPoints)
            XCTAssertGreaterThanOrEqual(rows.lowerBound, 0)
            XCTAssertGreaterThanOrEqual(rows.upperBound, rows.lowerBound)
        }

        // Negative/out-of-range char indices and reversed/out-of-bounds ranges.
        let negativeCaret = editor.caretRect(forCharIndex: -99)
        XCTAssertEqual(
            negativeCaret.minX, CGFloat(editor.textLeftInset()), accuracy: 0.001)
        let hugeCaret = editor.caretRect(forCharIndex: 999)
        XCTAssertTrue(hugeCaret.minX.isFinite && hugeCaret.minY.isFinite)
        XCTAssertTrue(editor.selectionRects(forCharRange: -5..<(-1)).isEmpty)
        XCTAssertTrue(editor.selectionRects(forCharRange: 99..<200).isEmpty)
        let clampedSelection = editor.selectionRects(forCharRange: -10..<999)
        XCTAssertFalse(clampedSelection.isEmpty)
        let negCol = editor.lineAndDisplayColumn(forCharIndex: -10)
        XCTAssertEqual(negCol.line, 0)
        XCTAssertEqual(negCol.column, 0)
        let negCharCol = editor.lineAndCharacterColumn(forCharIndex: -10)
        XCTAssertEqual(negCharCol.line, 0)
        XCTAssertEqual(negCharCol.column, 0)
        XCTAssertEqual(editor.charIndex(forLine: -5, displayColumn: 0), 0)
        XCTAssertEqual(editor.charIndex(forDisplayRow: -5, displayColumn: 0), 0)
        XCTAssertEqual(editor.charIndex(forDisplayRow: 999, displayColumn: .nan), 7)
    }

    // MARK: - Review regression coverage (PR #151 blockers)

    // Blocking review item 1: a selection that intersects hidden fold lines
    // must paint the closed-fold header row to the text clip edge (engine
    // Frame.swift selectionCoversHidden + shell EditorFrameBuilder appendSelection).
    func testSelectionRectsFoldHiddenCoverageAndHeaderHighlight() {
        let text = "func a() {\n    one()\n    two()\n}\nlet z = 3"
        let editor = syntheticEditor(text, showGutter: false)
        editor.setFoldRanges([foldRange(editor, startRow: 0, endRow: 3)])
        editor.applyFoldAction(.close, line: 0)
        let width: Float = 400
        let rightEdge = CGFloat(width)

        // Hidden-only selection: full-width header row, not [].
        let hiddenOnly = editor.selectionRects(
            forCharRange: 11..<33, widthPoints: width)
        XCTAssertEqual(hiddenOnly.count, 1)
        XCTAssertEqual(hiddenOnly[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(hiddenOnly[0].rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(
            hiddenOnly[0].rect.width, rightEdge, accuracy: 0.001)
        XCTAssertEqual(hiddenOnly[0].rect.height, 20, accuracy: 0.001)
        XCTAssertFalse(hiddenOnly[0].containsStart)
        XCTAssertFalse(hiddenOnly[0].containsEnd)

        // Spanning selection from the header through hidden lines: full row
        // (not the partial 10-column header content rect).
        let spanning = editor.selectionRects(
            forCharRange: 0..<33, widthPoints: width)
        XCTAssertEqual(spanning.count, 1)
        XCTAssertEqual(spanning[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(spanning[0].rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(spanning[0].rect.width, rightEdge, accuracy: 0.001)
        XCTAssertTrue(spanning[0].containsStart)
        XCTAssertFalse(spanning[0].containsEnd)

        // Starting mid-header still paints the full header row.
        let midHeader = editor.selectionRects(
            forCharRange: 5..<33, widthPoints: width)
        XCTAssertEqual(midHeader.count, 1)
        XCTAssertEqual(midHeader[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(midHeader[0].rect.width, rightEdge, accuracy: 0.001)
        XCTAssertTrue(midHeader[0].containsStart)
        XCTAssertFalse(midHeader[0].containsEnd)

        // Header content alone stays a normal partial selection rect.
        let headerOnly = editor.selectionRects(
            forCharRange: 2..<5, widthPoints: width)
        XCTAssertEqual(headerOnly.count, 1)
        XCTAssertEqual(headerOnly[0].rect.minX, 14 + 2 * 10, accuracy: 0.001)
        XCTAssertEqual(headerOnly[0].rect.width, 30, accuracy: 0.001)

        // Header newline alone is a caret-cell rect, not hidden coverage.
        let headerNewline = editor.selectionRects(
            forCharRange: 10..<11, widthPoints: width)
        XCTAssertEqual(headerNewline.count, 1)
        XCTAssertEqual(headerNewline[0].rect.minX, 14 + 10 * 10, accuracy: 0.001)
        XCTAssertEqual(headerNewline[0].rect.width, 10, accuracy: 0.001)

        // Selection after the fold maps to the visible row below the header.
        let afterFold = editor.selectionRects(
            forCharRange: 33..<38, widthPoints: width)
        XCTAssertEqual(afterFold.count, 1)
        XCTAssertEqual(afterFold[0].rect.minX, 14, accuracy: 0.001)
        XCTAssertEqual(afterFold[0].rect.minY, 30, accuracy: 0.001)
        XCTAssertEqual(afterFold[0].rect.width, 50, accuracy: 0.001)
    }

    // Blocking review item 2: scalar offsets inside CRLF (and other grapheme
    // clusters) snap to cluster boundaries for selection/firstRect geometry,
    // matching caretRect/lineAndDisplayColumn, while empty ranges stay empty.
    func testSelectionRectsCRLFClusterNormalizationAndFirstRect() {
        let editor = syntheticEditor("ab\r\ncd", showGutter: false)
        let atHalf = editor.lineAndDisplayColumn(forCharIndex: 3)
        XCTAssertEqual(atHalf.line, 0)
        XCTAssertEqual(atHalf.column, 2)
        let caret2 = editor.caretRect(forCharIndex: 2)
        let caret3 = editor.caretRect(forCharIndex: 3)
        XCTAssertEqual(caret3.minX, caret2.minX, accuracy: 0.001)
        XCTAssertEqual(caret3.minY, caret2.minY, accuracy: 0.001)
        XCTAssertEqual(caret3.minX, 14 + 20, accuracy: 0.001)
        XCTAssertEqual(caret3.minY, 10, accuracy: 0.001)

        // 3..<4 covers the CRLF cluster half; snap to the whole CRLF cluster
        // (2..<4) -> line 0 terminator cell.
        let r34 = editor.selectionRects(forCharRange: 3..<4)
        XCTAssertEqual(r34.count, 1)
        XCTAssertEqual(r34[0].rect.minX, 34, accuracy: 0.001)
        XCTAssertEqual(r34[0].rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(r34[0].rect.width, 10, accuracy: 0.001)
        XCTAssertEqual(r34[0].rect.height, 20, accuracy: 0.001)

        let f34 = editor.firstRect(forCharRange: 3..<4)
        XCTAssertEqual(f34.minX, 34, accuracy: 0.001)
        XCTAssertEqual(f34.minY, 10, accuracy: 0.001)
        XCTAssertEqual(f34.width, 10, accuracy: 0.001)
        XCTAssertEqual(f34.height, 20, accuracy: 0.001)

        // 3..<5 includes the CRLF cell plus "c" on line 1.
        let r35 = editor.selectionRects(forCharRange: 3..<5)
        XCTAssertEqual(r35.count, 2)
        XCTAssertEqual(r35[0].rect.minX, 34, accuracy: 0.001)
        XCTAssertEqual(r35[0].rect.minY, 10, accuracy: 0.001)
        XCTAssertEqual(r35[0].rect.width, 10, accuracy: 0.001)
        XCTAssertEqual(r35[1].rect.minX, 14, accuracy: 0.001)
        XCTAssertEqual(r35[1].rect.minY, 30, accuracy: 0.001)
        XCTAssertEqual(r35[1].rect.width, 10, accuracy: 0.001)

        // 2..<3 (upper inside CRLF) and 2..<4 both cover the whole terminator.
        for range in [2..<3, 2..<4] {
            let rects = editor.selectionRects(forCharRange: range)
            XCTAssertEqual(rects.count, 1, "range \(range)")
            XCTAssertEqual(rects[0].rect.minX, 34, accuracy: 0.001)
            XCTAssertEqual(rects[0].rect.width, 10, accuracy: 0.001)
        }

        // Empty/collapsed ranges keep their intentional empty selectionRects
        // result; firstRect falls back to the caret rect for the shell adapter.
        XCTAssertTrue(editor.selectionRects(forCharRange: 2..<2).isEmpty)
        XCTAssertTrue(editor.selectionRects(forCharRange: 3..<3).isEmpty)
        let emptyFirst = editor.firstRect(forCharRange: 3..<3)
        XCTAssertEqual(emptyFirst.minX, 34, accuracy: 0.001)
        XCTAssertEqual(emptyFirst.minY, 10, accuracy: 0.001)
        XCTAssertEqual(emptyFirst.width, 10, accuracy: 0.001)

        // 0..<4 ends at line 1's start after the CRLF: firstRect is the line 0
        // row, not a two-row span.
        let f04 = editor.firstRect(forCharRange: 0..<4)
        XCTAssertEqual(f04.minX, 14, accuracy: 0.001)
        XCTAssertEqual(f04.minY, 10, accuracy: 0.001)
        XCTAssertEqual(f04.width, 20, accuracy: 0.001)
        XCTAssertEqual(f04.height, 20, accuracy: 0.001)

        // Combining-mark cluster: selecting one scalar snaps to the cluster.
        let combining = syntheticEditor("e\u{301}x", showGutter: false)
        let cluster = combining.selectionRects(forCharRange: 0..<1)
        XCTAssertEqual(cluster.count, 1)
        XCTAssertEqual(cluster[0].rect.width, 10, accuracy: 0.001)
        let clusterFirst = combining.firstRect(forCharRange: 0..<1)
        XCTAssertEqual(clusterFirst.width, 10, accuracy: 0.001)
        XCTAssertTrue(combining.selectionRects(forCharRange: 1..<1).isEmpty)
    }

    // Blocking review item 3: the default Monospace frame must use the same
    // tab width as the active layout context/facade, even when config.tabWidth
    // is mutated after construction. Unchanged tab width stays byte-identical.
    func testDefaultFrameSynchronizesTabWidthWithConfig() throws {
        let editor = syntheticEditor("a\tb", tabWidth: 4, showGutter: false)
        let viewport = Viewport(0, 2, 400)
        func lastGlyphDX(_ frame: EncodedFrame) -> Float {
            var last: Float = .nan
            for primitive in frame.primitives {
                if case .glyphRun(_, _, _, let glyphs) = primitive,
                    let glyph = glyphs.last
                {
                    last = glyph.dx
                }
            }
            return last
        }

        let frame4 = editor.frameWithTheme(viewport, theme: .default)
        XCTAssertEqual(editor.shaper.tabWidth, 4)
        XCTAssertEqual(editor.activeLayoutContext.tabWidth, 4)
        XCTAssertEqual(editor.expandedLine("a\tb"), "a   b")
        XCTAssertEqual(lastGlyphDX(frame4), 4 * 10, accuracy: 0.001)
        XCTAssertEqual(
            editor.caretRect(forCharIndex: 2, widthPoints: 400).minX,
            14 + 4 * 10, accuracy: 0.001)
        XCTAssertEqual(editor.charIndex(forLine: 0, displayColumn: 4), 2)

        // Mutating config.tabWidth alone must update the default frame source,
        // not just the context/facade.
        editor.config.tabWidth = 8
        let frame8 = editor.frameWithTheme(viewport, theme: .default)
        XCTAssertEqual(editor.shaper.tabWidth, 8)
        XCTAssertEqual(editor.activeLayoutContext.tabWidth, 8)
        XCTAssertEqual(editor.expandedLine("a\tb"), "a       b")
        XCTAssertEqual(lastGlyphDX(frame8), 8 * 10, accuracy: 0.001)
        XCTAssertEqual(
            editor.caretRect(forCharIndex: 2, widthPoints: 400).minX,
            14 + 8 * 10, accuracy: 0.001)
        // Tab 1..8 midpoint 4.5 -> column 4 snaps before the tab (index 1).
        XCTAssertEqual(editor.charIndex(forLine: 0, displayColumn: 4), 1)

        // Wrap map follows the synchronized tab width as well.
        editor.setWrapEnabled(true)
        XCTAssertEqual(editor.displayRowCount(widthPoints: 60), 2)
        editor.config.tabWidth = 4
        _ = editor.frameWithTheme(Viewport(0, 2, 60), theme: .default)
        XCTAssertEqual(editor.shaper.tabWidth, 4)
        XCTAssertEqual(editor.displayRowCount(widthPoints: 60), 1)

        // Switching back restores the byte-identical default frame.
        editor.setWrapEnabled(false)
        let frame4Again = try encode(editor.frameWithTheme(viewport, theme: .default))
        XCTAssertEqual(frame4Again, try encode(frame4))
        let fresh = syntheticEditor("a\tb", tabWidth: 4, showGutter: false)
        XCTAssertEqual(
            frame4Again,
            try encode(fresh.frameWithTheme(viewport, theme: .default)))
    }

    // Follow-up: scalar boundary lookup must handle interior byte offsets by
    // clamping to the scalar start and stay linear over many wrapped rows.
    func testLargeWrappedLineScalarBoundaryMapping() {
        let line = String(repeating: "中", count: 600)
        let editor = syntheticEditor(line, showGutter: false, wrap: true)
        let width: Float = 50  // 5 columns -> two wide clusters (4 cols) per row
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 300)
        let rects = editor.selectionRects(forCharRange: 0..<600, widthPoints: width)
        XCTAssertEqual(rects.count, 300)
        for rect in rects {
            XCTAssertTrue(rect.rect.minX.isFinite && rect.rect.minY.isFinite)
            XCTAssertEqual(rect.rect.minX, 14, accuracy: 0.001)
            XCTAssertEqual(rect.rect.width, 40, accuracy: 0.001)
        }
        let middle = editor.selectionRects(forCharRange: 10..<20, widthPoints: width)
        XCTAssertEqual(middle.count, 5)
        let hit = editor.hitTest(
            CGPoint(x: 14 + 2 * 10 + 5, y: 10 + 5 * 20 + 5),
            widthPoints: width)
        XCTAssertEqual(hit.charIndex, 11)
        XCTAssertEqual(hit.logicalLine, 0)
        XCTAssertEqual(hit.displayRow, 5)
    }

    // Follow-up: contentSize single-slot cache reuse and invalidation across
    // edit/undo, fold toggle, reseed (viewport/font context retained), and
    // font/context changes.
    func testContentSizeCacheReuseAndInvalidation() throws {
        let width: Float = 400
        let editor = syntheticEditor("a\nlonger line", showGutter: false)
        let original = editor.contentSize(widthPoints: width)
        let key1 = editor.layoutContentSizeCache?.key
        XCTAssertNotNil(key1)
        XCTAssertEqual(editor.contentSize(widthPoints: width), original)
        XCTAssertEqual(editor.layoutContentSizeCache?.key, key1)

        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        _ = try editor.handle(.insertText("much much longer prefix "))
        let edited = editor.contentSize(widthPoints: width)
        XCTAssertGreaterThan(edited.width, original.width)
        XCTAssertNotEqual(editor.layoutContentSizeCache?.key, key1)

        _ = try editor.handle(.undo)
        let undone = editor.contentSize(widthPoints: width)
        XCTAssertEqual(undone.width, original.width, accuracy: 0.001)
        XCTAssertEqual(undone.height, original.height, accuracy: 0.001)

        // Fold toggle invalidates and changes height/width.
        let foldedEditor = syntheticEditor(
            "header\nhidden1\nhidden2\ntail", showGutter: false)
        let unfolded = foldedEditor.contentSize(widthPoints: width)
        foldedEditor.setFoldRanges([
            foldRange(foldedEditor, startRow: 0, endRow: 2)
        ])
        foldedEditor.applyFoldAction(.close, line: 0)
        let folded = foldedEditor.contentSize(widthPoints: width)
        XCTAssertLessThan(folded.height, unfolded.height)
        foldedEditor.applyFoldAction(.open, line: 0)
        let reopened = foldedEditor.contentSize(widthPoints: width)
        XCTAssertEqual(reopened.height, unfolded.height, accuracy: 0.001)
        XCTAssertEqual(reopened.width, unfolded.width, accuracy: 0.001)

        // Reseed keeps the last rendered font/viewport context until the next
        // frame, but invalidates display/wrap/content-size caches.
        let font = monoFont(14)
        let reseedEditor = syntheticEditor("short", showGutter: false)
        _ = reseedEditor.frameWithCoreText(Viewport(0, 2, width), font: font)
        let beforeReseed = reseedEditor.contentSize(widthPoints: width)
        let contextBefore = reseedEditor.activeLayoutContext
        let keyBefore = reseedEditor.layoutContentSizeCache?.key
        _ = reseedEditor.reseed(
            Buffer.fromText(String(repeating: "wide ", count: 20) + "\nsecond"))
        let afterReseed = reseedEditor.contentSize(widthPoints: width)
        XCTAssertGreaterThan(afterReseed.width, beforeReseed.width)
        XCTAssertNotEqual(reseedEditor.layoutContentSizeCache?.key, keyBefore)
        XCTAssertTrue(reseedEditor.activeLayoutContext.isCoreText)
        XCTAssertEqual(
            reseedEditor.activeLayoutContext.charAdvance,
            contextBefore.charAdvance, accuracy: 1e-5)
        XCTAssertEqual(
            reseedEditor.activeLayoutContext.viewportWidth,
            contextBefore.viewportWidth, accuracy: 1e-5)

        // CoreText font/context switch and default font-size switch invalidate.
        let fontEditor = syntheticEditor("abc", showGutter: false)
        let font14 = monoFont(14)
        let font20 = monoFont(20)
        _ = fontEditor.frameWithCoreText(Viewport(0, 1, width), font: font14)
        let size14 = fontEditor.contentSize(widthPoints: width)
        let key14 = fontEditor.layoutContentSizeCache?.key
        _ = fontEditor.frameWithCoreText(Viewport(0, 1, width), font: font20)
        let size20 = fontEditor.contentSize(widthPoints: width)
        XCTAssertGreaterThan(size20.height, size14.height)
        XCTAssertNotEqual(fontEditor.layoutContentSizeCache?.key, key14)

        let defaultEditor = syntheticEditor("abc", showGutter: false)
        let small = defaultEditor.contentSize(widthPoints: width)
        defaultEditor.setFontSize(40)
        let large = defaultEditor.contentSize(widthPoints: width)
        XCTAssertGreaterThan(large.width, small.width)
        XCTAssertGreaterThan(large.height, small.height)
    }

    // Second review blocker: `.frame` hidden coverage starts at the selected
    // header column (clipped to the text area) and extends to the right edge,
    // matching engine Frame.swift; shell geometry keeps full viewport rows.
    // Covers gutter/no-gutter mid-header, hidden-only, spanning, multiple
    // folds, and wrapped header rows.
    func testSelectionRectsFrameFoldHiddenCoverageGeometry() {
        let text = "func a() {\n    one()\n    two()\n}\nlet z = 3"
        let width: Float = 400

        let noGutter = syntheticEditor(text, showGutter: false)
        noGutter.setFoldRanges([foldRange(noGutter, startRow: 0, endRow: 3)])
        noGutter.applyFoldAction(.close, line: 0)
        let mid0 = noGutter.selectionRects(
            forCharRange: 5..<33, widthPoints: width, options: .frame)
        XCTAssertEqual(mid0.count, 1)
        XCTAssertEqual(mid0[0].rect.minX, 50, accuracy: 0.001)
        XCTAssertEqual(mid0[0].rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(mid0[0].rect.width, 350, accuracy: 0.001)
        let hidden0 = noGutter.selectionRects(
            forCharRange: 11..<33, widthPoints: width, options: .frame)
        XCTAssertEqual(hidden0.count, 1)
        XCTAssertEqual(hidden0[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(hidden0[0].rect.width, 400, accuracy: 0.001)
        let span0 = noGutter.selectionRects(
            forCharRange: 0..<33, widthPoints: width, options: .frame)
        XCTAssertEqual(span0.count, 1)
        XCTAssertEqual(span0[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(span0[0].rect.width, 400, accuracy: 0.001)

        let gutter = syntheticEditor(text, showGutter: true)
        gutter.setFoldRanges([foldRange(gutter, startRow: 0, endRow: 3)])
        gutter.applyFoldAction(.close, line: 0)
        XCTAssertEqual(gutter.gutterWidth, 30, accuracy: 0.001)
        let midG = gutter.selectionRects(
            forCharRange: 5..<33, widthPoints: width, options: .frame)
        XCTAssertEqual(midG.count, 1)
        XCTAssertEqual(midG[0].rect.minX, 80, accuracy: 0.001)
        XCTAssertEqual(midG[0].rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(midG[0].rect.width, 320, accuracy: 0.001)
        let hiddenG = gutter.selectionRects(
            forCharRange: 11..<33, widthPoints: width, options: .frame)
        XCTAssertEqual(hiddenG.count, 1)
        XCTAssertEqual(hiddenG[0].rect.minX, 30, accuracy: 0.001)
        XCTAssertEqual(hiddenG[0].rect.width, 370, accuracy: 0.001)
        let spanG = gutter.selectionRects(
            forCharRange: 0..<33, widthPoints: width, options: .frame)
        XCTAssertEqual(spanG.count, 1)
        XCTAssertEqual(spanG[0].rect.minX, 30, accuracy: 0.001)
        XCTAssertEqual(spanG[0].rect.width, 370, accuracy: 0.001)
        // Shell geometry keeps the full viewport row for the same selection.
        let shellG = gutter.selectionRects(
            forCharRange: 5..<33, widthPoints: width, options: .shell)
        XCTAssertEqual(shellG.count, 1)
        XCTAssertEqual(shellG[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(shellG[0].rect.width, 400, accuracy: 0.001)

        // Multiple disjoint folds: hidden-only and mid-header coverage.
        let multi = syntheticEditor(
            "h1\nx1\nx2\nh2\ny1\ny2\ntail", showGutter: false)
        multi.setFoldRanges([
            foldRange(multi, startRow: 0, endRow: 2),
            foldRange(multi, startRow: 3, endRow: 5),
        ])
        multi.applyFoldAction(.close, line: 0)
        multi.applyFoldAction(.close, line: 3)
        let both = multi.selectionRects(
            forCharRange: 3..<18, widthPoints: width, options: .frame)
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(both[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(both[0].rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(both[0].rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(both[1].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(both[1].rect.minY, 20, accuracy: 0.001)
        XCTAssertEqual(both[1].rect.width, 400, accuracy: 0.001)
        let midSecond = multi.selectionRects(
            forCharRange: 10..<18, widthPoints: width, options: .frame)
        XCTAssertEqual(midSecond.count, 1)
        XCTAssertEqual(midSecond[0].rect.minX, 10, accuracy: 0.001)
        XCTAssertEqual(midSecond[0].rect.minY, 20, accuracy: 0.001)
        XCTAssertEqual(midSecond[0].rect.width, 390, accuracy: 0.001)

        // Wrapped fold header: each header row starts at its selected column.
        let wrapped = syntheticEditor(
            "aaa bbb\nhidden\ntail", showGutter: false, wrap: true)
        wrapped.setFoldRanges([foldRange(wrapped, startRow: 0, endRow: 1)])
        wrapped.applyFoldAction(.close, line: 0)
        let wrapWidth: Float = 60
        XCTAssertEqual(wrapped.displayRowCount(widthPoints: wrapWidth), 3)
        let midWrapped = wrapped.selectionRects(
            forCharRange: 2..<14, widthPoints: wrapWidth, options: .frame)
        XCTAssertEqual(midWrapped.count, 2)
        XCTAssertEqual(midWrapped[0].rect.minX, 20, accuracy: 0.001)
        XCTAssertEqual(midWrapped[0].rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(midWrapped[0].rect.width, 40, accuracy: 0.001)
        // Row 1 starts at the row origin (continuation indent 0) and the
        // selection covers it from its start, so the full text row is covered.
        XCTAssertEqual(midWrapped[1].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(midWrapped[1].rect.minY, 20, accuracy: 0.001)
        XCTAssertEqual(midWrapped[1].rect.width, 60, accuracy: 0.001)
        let midWrappedRow1 = wrapped.selectionRects(
            forCharRange: 5..<14, widthPoints: wrapWidth, options: .frame)
        XCTAssertEqual(midWrappedRow1.count, 2)
        XCTAssertEqual(midWrappedRow1[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(midWrappedRow1[0].rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(midWrappedRow1[0].rect.width, 60, accuracy: 0.001)
        XCTAssertEqual(midWrappedRow1[1].rect.minX, 10, accuracy: 0.001)
        XCTAssertEqual(midWrappedRow1[1].rect.minY, 20, accuracy: 0.001)
        XCTAssertEqual(midWrappedRow1[1].rect.width, 50, accuracy: 0.001)
        let hiddenWrapped = wrapped.selectionRects(
            forCharRange: 8..<14, widthPoints: wrapWidth, options: .frame)
        XCTAssertEqual(hiddenWrapped.count, 2)
        XCTAssertEqual(hiddenWrapped[0].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(hiddenWrapped[0].rect.minY, 0, accuracy: 0.001)
        XCTAssertEqual(hiddenWrapped[0].rect.width, 60, accuracy: 0.001)
        XCTAssertEqual(hiddenWrapped[1].rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(hiddenWrapped[1].rect.minY, 20, accuracy: 0.001)
        XCTAssertEqual(hiddenWrapped[1].rect.width, 60, accuracy: 0.001)
    }

    // Second review cheap follow-up: FontKey and layout value types are
    // checked Sendable for Swift 6 preparation.
    func testLayoutValueTypesAreSendable() {
        func requireSendable<T: Sendable>(_ value: T) { _ = value }
        requireSendable(FontKey.monospace())
        let editor = Editor.fromText("a")
        requireSendable(editor.activeLayoutContext)
        requireSendable(editor.layoutGeometry(widthPoints: 400))
        requireSendable(EditorLayoutOptions())
        requireSendable(
            EditorTextLine(
                text: "", startCharIndex: 0, endCharIndex: 0, terminatorLength: 0))
        requireSendable(
            EditorHitTest(
                charIndex: 0, logicalLine: 0, displayRow: 0, displayColumn: 0))
        requireSendable(
            EditorSelectionRect(
                rect: .zero, containsStart: false, containsEnd: false))
    }

    // Follow-up: explicit options showGutter field for the shell's
    // theme.showLineNumbers mapping (nil keeps following config.showGutter).
    func testLayoutOptionsShowGutterOverrideForThemeMapping() {
        let editor = syntheticEditor("a\nb", showGutter: true)
        let hidden = EditorLayoutOptions(showGutter: false)
        XCTAssertEqual(editor.layoutGutterWidth(options: hidden), 0)
        XCTAssertEqual(editor.textLeftInset(options: hidden), 14)
        let shown = EditorLayoutOptions(showGutter: true)
        XCTAssertEqual(editor.layoutGutterWidth(options: shown), 25, accuracy: 0.001)
        XCTAssertEqual(editor.textLeftInset(options: shown), 39, accuracy: 0.001)
        XCTAssertEqual(
            editor.layoutGutterWidth(options: EditorLayoutOptions()), 25,
            accuracy: 0.001)
        let hiddenSize = editor.contentSize(
            widthPoints: 400, options: EditorLayoutOptions(showGutter: false))
        let shownSize = editor.contentSize(
            widthPoints: 400, options: EditorLayoutOptions(showGutter: true))
        XCTAssertGreaterThan(shownSize.width, hiddenSize.width)
    }

    // U1c2 live-view priming: paint-time CoreText layout context/wrap map
    // without fabricating rendered frame info or fold-anchor state.
    func testPrimeCoreTextLayoutPrimesContextWithoutFrameInfo() throws {
        let text = "aaa bbb ccc\nddd"
        let editor = Editor(
            buffer: Buffer.fromText(text),
            config: EditorConfig(wrapEnabled: true, fontSize: 14))
        let font = monoFont(14)
        let shaper = CoreTextMonospaceShaper()
        let advance = shaper.charAdvance(for: font)
        let metrics = shaper.fontMetrics(font)
        let width = Float(6) * advance
        let options = EditorFrameOptions(
            showGutter: false, gutterStyle: .padded(),
            contentInsetTop: 10, contentInsetLeft: 14,
            perFaceGlyphs: true)
        XCTAssertNil(editor.lastFrameInfo)

        editor.primeCoreTextLayout(
            font: font, widthPoints: width, options: options)
        XCTAssertNil(editor.lastFrameInfo, "priming must not record a frame")
        let context = editor.activeLayoutContext
        XCTAssertTrue(context.isCoreText)
        XCTAssertEqual(
            context.fontIdentity,
            CoreTextMonospaceShaper.fontIdentity(for: font))
        XCTAssertEqual(context.fontSize, 14, accuracy: 1e-5)
        XCTAssertEqual(context.charAdvance, advance, accuracy: 1e-5)
        XCTAssertEqual(context.lineHeight, metrics.lineHeight, accuracy: 1e-5)
        XCTAssertEqual(context.ascent, metrics.ascent, accuracy: 1e-5)
        XCTAssertEqual(context.descent, metrics.descent, accuracy: 1e-5)
        XCTAssertEqual(context.viewportWidth, width, accuracy: 1e-5)
        XCTAssertEqual(context.tabWidth, 4)
        XCTAssertEqual(context.gutterWidth, 0, accuracy: 1e-5)
        XCTAssertEqual(context.textWidth, width - 14, accuracy: 1e-5)
        XCTAssertEqual(
            context.viewportRowCount, 0,
            "priming records no frame row count until a real frame renders")
        let activeFont = try XCTUnwrap(editor.activeLayoutFont)
        XCTAssertTrue(CFEqual(activeFont, font))

        let layoutOptions = EditorLayoutOptions(
            contentInsetTop: 10, contentInsetLeft: 14,
            gutterStyle: .padded(), showGutter: false)
        XCTAssertGreaterThan(
            editor.displayRowCount(widthPoints: width), 1,
            "wrap map must use the primed CoreText advance")
        let rows = editor.visibleDisplayRows(
            scrollOffsetY: 0, viewportHeight: 60,
            widthPoints: width, options: layoutOptions)
        XCTAssertEqual(rows.lowerBound, 0)
        XCTAssertGreaterThan(rows.upperBound, 0)
        let lines = editor.visibleLogicalLines(
            scrollOffsetY: 0, viewportHeight: 60,
            widthPoints: width, options: layoutOptions)
        XCTAssertEqual(lines.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(lines.upperBound, 1)

        // A real frame with the same font/options keeps the same context
        // and now records frame info.
        let result = editor.frameWithCoreTextResult(
            EditorFrameRequest(
                viewport: Viewport(0, 2, width), options: options),
            font: font)
        XCTAssertFalse(result.hasUnsupportedFallback)
        XCTAssertNotNil(editor.lastFrameInfo)
        XCTAssertEqual(editor.activeLayoutContext.charAdvance, advance, accuracy: 1e-5)
        XCTAssertEqual(editor.activeLayoutContext.viewportWidth, width, accuracy: 1e-5)
    }
}
