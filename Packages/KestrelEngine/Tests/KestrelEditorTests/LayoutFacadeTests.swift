import CoreGraphics
import CoreText
import KestrelBuffer
import KestrelEditor
import KestrelRender
import KestrelSyntax
import KestrelText
import XCTest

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
        XCTAssertEqual(tabbed.charIndex(forLine: 0, displayColumn: 2.5), 2,
                       "exact midpoint advances (ties downstream)")
        XCTAssertEqual(tabbed.charIndex(forLine: 0, displayColumn: .nan), 3,
                       "NaN comparisons fail through to the line end")

        let wide = Editor.fromText("a中b")
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 1.9), 1)
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 2.0), 2,
                       "wide cluster midpoint tie advances past 中")
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 3.0), 2)
        XCTAssertEqual(wide.charIndex(forLine: 0, displayColumn: 3.5), 3)

        let emoji = Editor.fromText("a😀b")
        XCTAssertEqual(emoji.charIndex(forLine: 0, displayColumn: 1.9), 1)
        XCTAssertEqual(emoji.charIndex(forLine: 0, displayColumn: 2.0), 2)
        XCTAssertEqual(emoji.charIndex(forLine: 0, displayColumn: 3.5), 3)

        let combining = Editor.fromText("e\u{301}x")
        XCTAssertEqual(combining.charIndex(forLine: 0, displayColumn: 0.4), 0)
        XCTAssertEqual(combining.charIndex(forLine: 0, displayColumn: 0.5), 2,
                       "combining cluster spans two scalars and advances together")
    }

    // FoldsTests.testViewRevealColumnIsCharacterColumnOnTabbedLine.
    func testRevealCharacterColumnOnTabbedLine() {
        let editor = Editor.fromText("\tfoo\nbar")
        XCTAssertEqual(editor.charIndex(forLine: 0, characterColumn: 1), 1,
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
                widthPoints: 400).upperBound, 1)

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
        XCTAssertEqual(editor.charIndex(forPoint: CGPoint(x: 19, y: 15)), 1,
                       "0.5 midpoint tie advances downstream")
        XCTAssertEqual(editor.charIndex(forPoint: CGPoint(x: 999, y: 15)), 4)
        XCTAssertEqual(editor.charIndex(forPoint: CGPoint(x: 14, y: 999)), 5,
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
        XCTAssertEqual(editor.displayRowForLogicalLine(2, widthPoints: 400), 0,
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
        XCTAssertEqual(editor.wrapGeneration, wrapGenAfterFrame,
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
}
