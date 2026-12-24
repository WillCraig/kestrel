import CoreText
import KestrelBuffer
import KestrelEditor
import KestrelRender
import KestrelSyntax
import KestrelText
import UIKit
import XCTest

@testable import Kestrel

/// Stage U3 focused tests: the shared engine layout/geometry adapter and
/// the live view/touch/pointer/accessibility integration built on it.
@MainActor
final class EditorGeometryAdapterTests: XCTestCase {
    private func monoFont(_ size: CGFloat = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private func leadingFont() throws -> CTFont {
        for name in [
            "TimesNewRomanPSMT", "ArialMT",
            "TimesNewRomanPS-BoldMT", "Arial-BoldMT",
        ] {
            let font = CTFontCreateWithName(name as CFString, 14, nil)
            let resolved = CTFontCopyPostScriptName(font) as String
            if resolved == name, CTFontGetLeading(font) > 0.01 {
                return font
            }
        }
        throw XCTSkip("no non-zero-leading font installed on this simulator")
    }

    private func foldRange(
        _ document: NativeEditorDocument, startRow: Int, endRow: Int
    ) -> FoldRange {
        let buffer = document.editor.buffer
        let startChar = buffer.lineStartChar(startRow)
        let nextStart = endRow + 1 < buffer.lineCount
            ? buffer.lineStartChar(endRow + 1) : buffer.lenChars
        let endChar = nextStart > startChar
            && buffer.slice((nextStart - 1)..<nextStart) == "\n"
            ? nextStart - 1 : nextStart
        return FoldRange(
            startByte: buffer.charToByte(startChar),
            endByte: buffer.charToByte(endChar),
            startRow: startRow,
            endRow: endRow)
    }

    private func characterRange(of needle: String, in text: String) -> Range<Int> {
        guard let range = text.range(of: needle) else { return 0..<0 }
        let lower = text.distance(from: text.startIndex, to: range.lowerBound)
        let upper = text.distance(from: text.startIndex, to: range.upperBound)
        return lower..<upper
    }

    private func makeView(
        text: String, frame: CGRect = CGRect(x: 0, y: 0, width: 400, height: 300)
    ) -> MetalEditorView {
        let view = MetalEditorView(text: text)
        view.frame = frame
        return view
    }

    private func hostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    // MARK: - Non-Menlo/leading font parity

    func testLeadingFontFrameAndGeometryShareEngineMetricsRowsAndContentSize() throws {
        let font = try leadingFont()
        let text = (0..<40).map { "row \($0) text" }.joined(separator: "\n")
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let adapter = EditorGeometryAdapter()
        adapter.synchronize(
            document: document, font: font, viewportWidth: 400,
            configuration: EditorGeometrySupport.Configuration(showGutter: false))
        let context = adapter.context
        let engineMetrics = CoreTextMonospaceShaper().fontMetrics(font)
        let engineAdvance = CoreTextMonospaceShaper().charAdvance(for: font)
        XCTAssertTrue(context.isCoreText)
        XCTAssertEqual(context.lineHeight, engineMetrics.lineHeight, accuracy: 0.001)
        XCTAssertEqual(context.charAdvance, engineAdvance, accuracy: 0.001)
        XCTAssertEqual(adapter.lineHeight, CGFloat(engineMetrics.lineHeight), accuracy: 0.001)
        XCTAssertEqual(adapter.charAdvance, CGFloat(engineAdvance), accuracy: 0.001)

        let scrollY = adapter.lineHeight * 10 + 3
        let scroll = CGPoint(x: 0, y: scrollY)
        let content = adapter.contentSize()
        XCTAssertEqual(
            content.height,
            adapter.contentInsetTop * 2 + 40 * adapter.lineHeight,
            accuracy: 0.01)
        XCTAssertGreaterThan(content.width, adapter.textLeftInset)

        // Frame baselines come from the same engine CoreText context.
        let frameResult = LiveEditorFrameSource.makeFrame(
            LiveEditorFrameRequest(
                document: document,
                viewportSize: CGSize(width: 400, height: adapter.lineHeight * 4),
                scrollOffset: scroll,
                font: font,
                theme: .kestrelNight,
                characterMap: UTF16OffsetMap(text)))
        let baselines = Set(frameResult.frame.primitives.compactMap { primitive -> Int? in
            guard case .glyphRun(_, let y, _, _) = primitive else { return nil }
            return Int((y * 100).rounded())
        }).sorted().map { CGFloat($0) / 100 }
        XCTAssertGreaterThanOrEqual(baselines.count, 2)
        for (first, second) in zip(baselines, baselines.dropFirst()) {
            XCTAssertEqual(
                second - first, adapter.lineHeight, accuracy: 0.05,
                "frame row pitch must match geometry line height")
        }
        let firstRow = frameResult.visibleRows.lowerBound
        XCTAssertEqual(
            frameResult.visibleRows,
            adapter.visibleDisplayRows(
                scrollOffsetY: scrollY,
                viewportHeight: adapter.lineHeight * 4))
        let expectedBaseline = adapter.contentInsetTop
            + CGFloat(firstRow) * adapter.lineHeight
            + adapter.ascent - scrollY
        XCTAssertTrue(baselines.contains { abs($0 - expectedBaseline) < 0.1 })

        // Caret rect, hit-testing and frame share engine metrics/rows.
        let line10Start = document.editor.buffer.lineStartChar(10)
        let charIndex = adapter.characterIndex(forScalarIndex: line10Start + 2)
        let caret = adapter.caretRect(forCharacterIndex: charIndex, scrollOffset: scroll)
        XCTAssertEqual(
            caret.minX,
            adapter.textLeftInset + 2 * adapter.charAdvance,
            accuracy: 0.001)
        XCTAssertEqual(
            caret.minY,
            adapter.contentInsetTop + 10 * adapter.lineHeight - scrollY,
            accuracy: 0.001)
        XCTAssertEqual(caret.height, adapter.lineHeight, accuracy: 0.001)

        let hitPoint = CGPoint(
            x: adapter.textLeftInset + 2.2 * adapter.charAdvance,
            y: adapter.contentInsetTop + 10.5 * adapter.lineHeight - scrollY)
        let hit = adapter.hitTest(forPoint: hitPoint, scrollOffset: scroll)
        XCTAssertEqual(hit.logicalLine, 10)
        XCTAssertEqual(hit.displayRow, 10)
        XCTAssertEqual(hit.displayColumn, 2)
        XCTAssertEqual(
            adapter.characterIndex(forScalarIndex: hit.charIndex), charIndex)
        XCTAssertEqual(
            adapter.characterIndex(forPoint: hitPoint, scrollOffset: scroll), charIndex)

        // The direct frame recorded the same active layout context.
        let recorded = document.editor.activeLayoutContext
        XCTAssertEqual(recorded.lineHeight, context.lineHeight, accuracy: 0.001)
        XCTAssertEqual(recorded.charAdvance, context.charAdvance, accuracy: 0.001)
        XCTAssertEqual(recorded.ascent, context.ascent, accuracy: 0.001)
        XCTAssertEqual(recorded.isCoreText, context.isCoreText)
    }

    func testViewNonMenloFontGeometryMatchesDirectFramePitch() {
        let view = MetalEditorView(text: "row0\nrow1\nrow2\nrow3")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        view.preferredFontFamily = .courier
        view.preferredPointSize = 16
        let metrics = view.currentFontMetrics
        let geometry = view.geometry
        XCTAssertEqual(geometry.lineHeight, metrics.lineHeight, accuracy: 0.001)
        XCTAssertEqual(geometry.charAdvance, metrics.charAdvance, accuracy: 0.001)
        XCTAssertEqual(view.currentEditorPointSize, 16, accuracy: 0.001)

        let frame = view.makeDirectFrame(fullRedraw: true, damage: []).frame
        let baselines = Set(frame.primitives.compactMap { primitive -> Int? in
            guard case .glyphRun(_, let y, _, _) = primitive else { return nil }
            return Int((y * 100).rounded())
        }).sorted().map { CGFloat($0) / 100 }
        XCTAssertGreaterThanOrEqual(baselines.count, 2)
        for (first, second) in zip(baselines, baselines.dropFirst()) {
            XCTAssertEqual(second - first, metrics.lineHeight, accuracy: 0.05)
        }

        let content = geometry.contentSize()
        XCTAssertEqual(
            content.height,
            geometry.contentInsetTop * 2 + 4 * metrics.lineHeight,
            accuracy: 0.01)

        let caret = view.geometry.caretRect(
            forCharacterIndex: 0, scrollOffset: .zero)
        XCTAssertEqual(caret.height, metrics.lineHeight, accuracy: 0.001)
        let line2Start = characterRange(of: "row2", in: view.text).lowerBound
        let point = CGPoint(
            x: geometry.contentInsetLeft + 1.2 * metrics.charAdvance,
            y: geometry.contentInsetTop + 2.5 * metrics.lineHeight)
        XCTAssertEqual(view.charIndex(forPoint: point), line2Start + 1)
        XCTAssertEqual(view.geometry.hitTest(forPoint: point, scrollOffset: .zero).logicalLine, 2)
    }

    // MARK: - Folds

    func testFoldHiddenCaretSelectionAndContentSizeUseEngineGeometry() throws {
        let text = "header\nhidden1\nhidden2\ntail"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        XCTAssertTrue(document.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 2)
        ]))
        XCTAssertTrue(document.applyFoldAction(.close, line: 1))
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let adapter = EditorGeometryAdapter()
        adapter.synchronize(
            document: document, font: monoFont(), viewportWidth: 400,
            configuration: EditorGeometrySupport.configuration(theme: theme))
        XCTAssertEqual(adapter.displayRowCount, 3)
        XCTAssertEqual(adapter.logicalLineCount, 4)
        XCTAssertEqual(
            (0..<adapter.displayRowCount).compactMap {
                adapter.logicalLine(forDisplayRow: $0)
            },
            [0, 1, 3])
        XCTAssertGreaterThan(adapter.textLeftInset, adapter.contentInsetLeft)

        // Hidden line 2 maps to the closed fold's header row.
        let hiddenLine = try XCTUnwrap(adapter.line(at: 2))
        let hiddenChar = adapter.characterIndex(forScalarIndex: hiddenLine.startCharIndex)
        let caret = adapter.caretRect(forCharacterIndex: hiddenChar, scrollOffset: .zero)
        XCTAssertEqual(
            caret.minY,
            adapter.contentInsetTop + 1 * adapter.lineHeight,
            accuracy: 0.001,
            "hidden caret maps to the closed fold header row")

        // Header-to-tail selection paints full-viewport header coverage in
        // shell geometry.
        let headerStartScalar = try XCTUnwrap(adapter.line(at: 1)).startCharIndex
        let tailStartScalar = try XCTUnwrap(adapter.line(at: 3)).startCharIndex
        let range: Range<Int> = adapter.characterIndex(forScalarIndex: headerStartScalar)
            ..< adapter.characterIndex(forScalarIndex: tailStartScalar)
        let rects = adapter.selectionRects(forCharacterRange: range, scrollOffset: .zero)
        let headerRect = try XCTUnwrap(rects.first { selection in
            abs(selection.rect.minY
                - (adapter.contentInsetTop + adapter.lineHeight)) < 0.01
        })
        XCTAssertEqual(headerRect.rect.minX, 0, accuracy: 0.001)
        XCTAssertEqual(headerRect.rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(headerRect.rect.height, adapter.lineHeight, accuracy: 0.001)

        // Content height follows visible display rows and width includes the
        // fold placeholder suffix on the header.
        let size = adapter.contentSize()
        XCTAssertEqual(
            size.height,
            adapter.contentInsetTop * 2 + 3 * adapter.lineHeight,
            accuracy: 0.01)
        let placeholder = try XCTUnwrap(document.editor.foldState.isClosedHeader(1))
        let placeholderColumns = 6 + String(placeholder.endRow - placeholder.startRow).count
            + 5 + (placeholder.endRow - placeholder.startRow == 1 ? 0 : 1)
        let headerColumns = adapter.displayColumnCount(of: "hidden1")
        let expectedWidth = adapter.textLeftInset
            + CGFloat(headerColumns + placeholderColumns) * adapter.charAdvance
            + adapter.contentInsetLeft
        XCTAssertEqual(size.width, expectedWidth, accuracy: 0.01)

        // Visible rows from the adapter match direct frame rows.
        let frame = LiveEditorFrameSource.makeFrame(
            LiveEditorFrameRequest(
                document: document,
                viewportSize: CGSize(width: 400, height: 300),
                scrollOffset: .zero,
                font: monoFont(),
                theme: theme,
                characterMap: UTF16OffsetMap(text)))
        XCTAssertEqual(frame.visibleRows, 0..<3)
        XCTAssertEqual(frame.visibleRows, adapter.visibleDisplayRows(
            scrollOffsetY: 0, viewportHeight: 300))
    }

    // MARK: - Scalar / grapheme contract (CRLF, combining, flag, ZWJ, Devanagari)

    func testGraphemeMapSnapsCRLFCombiningFlagZWJAndDevanagari() {
        let clusters = ["a", "e\u{301}", "🇺🇸", "👨‍👩‍👧‍👦", "\r\n", "क्", "z"]
        let text = clusters.joined()
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let adapter = EditorGeometryAdapter()
        adapter.synchronize(
            document: document, font: monoFont(), viewportWidth: 400,
            configuration: EditorGeometrySupport.Configuration(showGutter: false))
        let map = adapter.graphemeMap()
        XCTAssertEqual(map.characterCount, clusters.count)
        XCTAssertEqual(map.scalarCount, text.unicodeScalars.count)
        XCTAssertEqual(map.utf16Count, text.utf16.count)

        var scalar = 0
        var utf16 = 0
        for (index, cluster) in clusters.enumerated() {
            XCTAssertEqual(map.scalarIndex(forCharacter: index), scalar)
            XCTAssertEqual(map.utf16Offset(forCharacter: index), utf16)
            XCTAssertEqual(map.characterIndex(forScalar: scalar), index)
            let clusterScalars = cluster.unicodeScalars.count
            // Scalar offsets inside a cluster (combining mark, second scalar
            // of a flag/ZWJ/CRLF, the virama conjunct) snap back to the
            // cluster start; they never split the grapheme.
            for interior in 1..<max(1, clusterScalars) {
                XCTAssertEqual(
                    map.characterIndex(forScalar: scalar + interior), index,
                    "scalar \(scalar + interior) inside \(cluster.debugDescription) must snap to its cluster")
            }
            scalar += clusterScalars
            utf16 += cluster.utf16.count
        }
        XCTAssertEqual(map.scalarIndex(forCharacter: clusters.count), scalar)
        XCTAssertEqual(map.characterIndex(forScalar: scalar), clusters.count)
        XCTAssertEqual(adapter.scalarIndex(forCharacterIndex: 4), 1 + 2 + 2 + 7)
        XCTAssertEqual(adapter.scalarIndex(forCharacterIndex: 5), 1 + 2 + 2 + 7 + 2)

        // CRLF is one line break in the engine line model.
        let crlfDoc = NativeEditorDocument(
            path: "", text: "one\r\ntwo\r\nthree", baseline: .currentText)
        adapter.synchronize(
            document: crlfDoc, font: monoFont(), viewportWidth: 400,
            configuration: EditorGeometrySupport.Configuration(showGutter: false))
        let lines = adapter.lines()
        XCTAssertEqual(lines.map(\.text), ["one", "two", "three"])
        XCTAssertEqual(lines.map(\.terminatorLength), [2, 2, 0])
        XCTAssertEqual(adapter.logicalLineCount, 3)
        // Character indices: "one"(0-2) CRLF(3) "two"(4-6) CRLF(7) "three"(8-12).
        XCTAssertEqual(adapter.lineCharacterRange(at: 1), 4..<7)
        XCTAssertEqual(adapter.lineRangeIncludingTerminator(at: 7), 4..<8)
        XCTAssertEqual(adapter.logicalLine(forCharacterIndex: 8), 2)
        XCTAssertEqual(adapter.utf16Offset(forCharacterIndex: 4), 5)
        XCTAssertEqual(adapter.characterIndex(forUTF16Offset: 5), 4)
        XCTAssertEqual(adapter.characterIndex(forUTF16Offset: 6), 5)
    }

    func testViewCaretAndTapSnapToClustersAndCRLFLineBreaks() {
        let text = "e\u{301}क्x\n🇺🇸y\r\n👨‍👩‍👧‍👦z"
        let view = makeView(text: text)
        let geometry = view.geometry
        let map = geometry.graphemeMap()
        let charCount = map.characterCount
        XCTAssertEqual(charCount, Array(text).count)

        // UTF-16 offsets inside non-ASCII clusters / CRLF snap to the
        // owning Character boundary and never split the cluster.
        for character in 0..<charCount {
            let start16 = map.utf16Offset(forCharacter: character)
            let end16 = map.utf16Offset(forCharacter: character + 1)
            for offset16 in start16..<end16 {
                XCTAssertEqual(
                    view.charIndex(forUTF16Offset: offset16), character,
                    "UTF-16 offset \(offset16) must snap to Character \(character)")
            }
        }
        let crlfChar = Array(text).firstIndex(of: "\r\n")!
        let crlfUTF16 = map.utf16Offset(forCharacter: crlfChar)
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: crlfUTF16 + 1, endOffset16: crlfUTF16 + 1))
        XCTAssertEqual(view.caretCharIndex, crlfChar)
        XCTAssertEqual(view.selectedRange, crlfChar..<crlfChar)

        // Taps across every cluster of a line only ever return Character
        // boundaries; midpoint ties move past a wide cluster.
        let line1Start = geometry.lineCharacterRange(at: 1)!.lowerBound
        let line1End = geometry.lineCharacterRange(at: 1)!.upperBound
        let y = geometry.contentInsetTop
            + geometry.lineHeight + geometry.lineHeight / 2
        var seen = Set<Int>()
        for step in 0...60 {
            let x = geometry.contentInsetLeft
                + CGFloat(step) * geometry.charAdvance * 0.25
            let hit = TouchSelectionPlanner.charIndex(
                forPoint: CGPoint(x: x, y: y), geometry: geometry, scrollOffset: .zero)
            XCTAssertTrue(
                (line1Start...line1End).contains(hit),
                "tap must land on a Character boundary on the tapped line")
            seen.insert(hit)
        }
        XCTAssertTrue(seen.contains(line1Start))
        XCTAssertTrue(seen.contains(line1End))

        // Word selection on the flag cluster selects the whole Character.
        let flagChar = line1Start
        view.selectWord(atCharIndex: flagChar)
        XCTAssertEqual(view.selectedRange, flagChar..<(flagChar + 1))
        XCTAssertEqual(geometry.scalarRange(forCharacterRange: view.selectedRange).count, 2)

        // CRLF line is one line break: triple-tap line range excludes it,
        // pointer line range includes the single CRLF Character.
        view.selectLine(at: CGPoint(x: geometry.contentInsetLeft + 2, y: y))
        let line1Range = geometry.lineCharacterRange(at: 1)!
        XCTAssertEqual(view.selectedRange, line1Range)
        XCTAssertEqual(
            PointerSelectionPlanner.lineRange(at: line1Range.lowerBound, geometry: geometry),
            line1Range.lowerBound..<(line1Range.upperBound + 1))
    }

    // MARK: - Scroll translation with fixed gutter

    func testScrollTranslationHitTestSelectionAndClampWithGutter() {
        let text = (0..<30).map { "line \($0) abcdefghijklmnopqrstuvwxyz" }
            .joined(separator: "\n")
        let view = makeView(text: text)
        view.applySettingsTheme(.draculaColorful, explicitly: true)
        let geometry = view.geometry
        XCTAssertGreaterThan(geometry.context.gutterWidth, 0)
        let gutter = CGFloat(geometry.context.gutterWidth)
        let leftInset = geometry.contentInsetLeft + gutter
        XCTAssertEqual(geometry.textLeftInset, leftInset, accuracy: 0.001)

        let scroll = CGPoint(x: 17, y: 35)
        let line2StartChar = geometry.lineCharacterRange(at: 2)!.lowerBound
        let targetChar = line2StartChar + 3
        let caret = geometry.caretRect(forCharacterIndex: targetChar, scrollOffset: scroll)
        XCTAssertEqual(
            caret.minX, leftInset + 3 * geometry.charAdvance - scroll.x,
            accuracy: 0.001)
        XCTAssertEqual(
            caret.minY,
            geometry.contentInsetTop + 2 * geometry.lineHeight - scroll.y,
            accuracy: 0.001)
        XCTAssertEqual(caret.width, geometry.charAdvance, accuracy: 0.001)
        XCTAssertEqual(caret.height, geometry.lineHeight, accuracy: 0.001)

        // Hit-testing translates the same viewport point back to line 2 col 3.
        let point = CGPoint(
            x: leftInset + 3.2 * geometry.charAdvance - scroll.x,
            y: geometry.contentInsetTop + 2.5 * geometry.lineHeight - scroll.y)
        let hit = geometry.hitTest(forPoint: point, scrollOffset: scroll)
        XCTAssertEqual(hit.logicalLine, 2)
        XCTAssertEqual(hit.displayRow, 2)
        XCTAssertEqual(hit.displayColumn, 3)
        XCTAssertEqual(
            geometry.characterIndex(forScalarIndex: hit.charIndex), targetChar)
        view.applyPointerScrollOffset(scroll)
        XCTAssertEqual(view.scrollOffset, scroll)
        XCTAssertEqual(view.charIndex(forPoint: point), targetChar)

        let selection = geometry.selectionRects(
            forCharacterRange: targetChar..<(targetChar + 3), scrollOffset: scroll)
        let rect = selection.first!.rect
        XCTAssertEqual(
            rect.minX, leftInset + 3 * geometry.charAdvance - scroll.x,
            accuracy: 0.001)
        XCTAssertEqual(
            rect.minY,
            geometry.contentInsetTop + 2 * geometry.lineHeight - scroll.y,
            accuracy: 0.001)
        XCTAssertEqual(rect.width, 3 * geometry.charAdvance, accuracy: 0.001)
        XCTAssertEqual(rect.height, geometry.lineHeight, accuracy: 0.001)

        // Horizontal translation keeps the gutter fixed: a hit inside the
        // gutter maps to column 0 of the line regardless of scroll.x.
        let gutterHit = geometry.hitTest(
            forPoint: CGPoint(x: gutter / 2, y: point.y),
            scrollOffset: scroll)
        XCTAssertEqual(gutterHit.logicalLine, 2)
        XCTAssertEqual(gutterHit.charIndex, geometry.scalarIndex(forCharacterIndex: line2StartChar))

        // View scroll clamping follows engine content size for both axes.
        let content = geometry.contentSize()
        view.applyPointerScrollOffset(CGPoint(x: 1_000_000, y: 1_000_000))
        XCTAssertEqual(
            view.scrollOffset.x,
            max(0, content.width - view.bounds.width), accuracy: 0.01)
        XCTAssertEqual(
            view.scrollOffset.y,
            max(0, content.height - view.bounds.height), accuracy: 0.01)
        view.applyPointerScrollOffset(CGPoint(x: -50, y: -50))
        XCTAssertEqual(view.scrollOffset, .zero)
    }

    // MARK: - firstRect / selectionRects / handles / loupe / hover

    func testFirstRectSelectionRectsHandlesLoupeAndHoverUseEngineGeometry() throws {
        let text = "abc\ndefgh\nxyz"
        let view = makeView(text: text)
        let geometry = view.geometry
        // Selection "bc\nde" (Characters 1..<6).
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: 1),
            endOffset16: view.utf16Offset(forCharIndex: 6)))
        XCTAssertEqual(view.selectedRange, 1..<6)

        let rects = geometry.selectionRects(
            forCharacterRange: view.selectedRange, scrollOffset: .zero)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(
            rects[0].rect.minX,
            geometry.textLeftInset + geometry.charAdvance, accuracy: 0.001)
        XCTAssertEqual(rects[0].rect.minY, geometry.contentInsetTop, accuracy: 0.001)
        XCTAssertEqual(
            rects[0].rect.width, 2 * geometry.charAdvance, accuracy: 0.001)
        XCTAssertEqual(
            rects[1].rect.minY,
            geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.001)
        XCTAssertEqual(rects[1].rect.minX, geometry.textLeftInset, accuracy: 0.001)
        XCTAssertEqual(
            rects[1].rect.width, 2 * geometry.charAdvance, accuracy: 0.001)

        // UITextInput selectionRects mirror the engine rects.
        let textInputRects = view.selectionRects(for: EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: 1),
            endOffset16: view.utf16Offset(forCharIndex: 6)))
        XCTAssertEqual(textInputRects.count, 2)
        XCTAssertEqual(textInputRects[0].rect, rects[0].rect)
        XCTAssertEqual(textInputRects[1].rect, rects[1].rect)

        // Multi-line firstRect/caretRect use engine geometry.
        let first = view.firstRect(for: EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: 1),
            endOffset16: view.utf16Offset(forCharIndex: 6)))
        XCTAssertEqual(first.minX, geometry.textLeftInset, accuracy: 0.001)
        XCTAssertEqual(first.minY, geometry.contentInsetTop, accuracy: 0.001)
        XCTAssertEqual(first.height, 2 * geometry.lineHeight, accuracy: 0.001)
        let caret6 = geometry.caretRect(forCharacterIndex: 6, scrollOffset: .zero)
        XCTAssertEqual(
            view.caretRect(for: EditorTextPosition(
                offset16: view.utf16Offset(forCharIndex: 6))),
            caret6)

        // Selection handles track the engine caret rects of both ends.
        view.refreshTouchOverlays()
        let startRect = geometry.caretRect(forCharacterIndex: 1, scrollOffset: .zero)
        let endRect = geometry.caretRect(forCharacterIndex: 6, scrollOffset: .zero)
        XCTAssertEqual(
            view.selectionStartHandleView.frame.origin.x, startRect.minX - 12,
            accuracy: 0.01)
        XCTAssertEqual(
            view.selectionStartHandleView.frame.origin.y, startRect.maxY,
            accuracy: 0.01)
        XCTAssertEqual(
            view.selectionEndHandleView.frame.origin.x, endRect.minX - 12,
            accuracy: 0.01)
        XCTAssertEqual(
            view.selectionEndHandleView.frame.origin.y, endRect.minY - 24,
            accuracy: 0.01)

        // Loupe snippet comes from the engine line model and tab expansion.
        let tabbed = "ab\nc\td"
        let tabView = makeView(text: tabbed)
        let snippet = TouchSelectionPlanner.loupeSnippet(
            in: tabView.geometry, caretCharIndex: 5, contextRadius: 2)
        XCTAssertEqual(snippet.text, "c   d")
        XCTAssertEqual(snippet.caretOffset, 4)
        tabView.applyCaretSelection(index: 5, anchor: nil)
        tabView.touchPressState.begin(
            kind: .finger, point: .zero, time: 0, charIndex: 5)
        tabView.touchPressState.activateLoupe()
        tabView.updateLoupe()
        XCTAssertFalse(tabView.touchLoupeView.isHidden)
        let loupeCaret = tabView.geometry.caretRect(
            forCharacterIndex: 5, scrollOffset: .zero)
        XCTAssertLessThanOrEqual(
            tabView.touchLoupeView.frame.minX + tabView.touchLoupeView.frame.width / 2,
            loupeCaret.midX + 2)
        XCTAssertGreaterThanOrEqual(
            tabView.touchLoupeView.frame.minX + tabView.touchLoupeView.frame.width / 2,
            loupeCaret.midX - 2)

        // Pencil hover preview uses the same engine caret rect.
        let hoverPoint = CGPoint(
            x: geometry.caretRect(forCharacterIndex: 3, scrollOffset: .zero).minX + 1,
            y: geometry.contentInsetTop + geometry.lineHeight / 2)
        view.updatePencilHover(at: hoverPoint)
        XCTAssertFalse(view.pencilHoverPreviewView.isHidden)
        let previewCaret = geometry.caretRect(
            forCharacterIndex: view.charIndex(forPoint: hoverPoint), scrollOffset: .zero)
        XCTAssertEqual(
            view.pencilHoverPreviewView.frame.minX, previewCaret.minX, accuracy: 0.01)
        XCTAssertEqual(
            view.pencilHoverPreviewView.frame.minY, previewCaret.minY, accuracy: 0.01)
        view.updatePencilHover(at: nil)
        XCTAssertTrue(view.pencilHoverPreviewView.isHidden)
    }

    // MARK: - Touch integration

    func testTouchTapDragWordAndLineUseEngineGeometry() {
        let text = "foo 🇺🇸 bar\r\nnext"
        let view = makeView(text: text)
        let geometry = view.geometry

        // Tap places caret at engine-mapped cluster boundaries. Column 5.2
        // is just past the wide flag cluster (columns 4..<6) on line 0,
        // so the caret lands at Character 5 (the space after the flag).
        let flagPoint = CGPoint(
            x: geometry.contentInsetLeft + 5.2 * geometry.charAdvance,
            y: geometry.contentInsetTop + geometry.lineHeight / 2)
        view.placeCaretForTouch(at: flagPoint)
        XCTAssertEqual(view.caretCharIndex, 5)

        // Double-tap word and triple-tap line escalation. Column 0.6 is
        // right of the first 'f' midpoint, so the tap lands before 'o'.
        let fooPoint = CGPoint(
            x: geometry.contentInsetLeft + 0.6 * geometry.charAdvance,
            y: geometry.contentInsetTop + geometry.lineHeight / 2)
        XCTAssertEqual(view.registerCompletedTap(at: fooPoint, time: 10), 1)
        XCTAssertEqual(view.caretCharIndex, 1)
        XCTAssertEqual(view.registerCompletedTap(at: fooPoint, time: 10.1), 2)
        XCTAssertEqual(view.selectedRange, 0..<3)
        XCTAssertEqual(view.registerCompletedTap(at: fooPoint, time: 10.2), 3)
        XCTAssertEqual(view.selectedRange, 0..<9)
        XCTAssertEqual(geometry.scalarRange(forCharacterRange: view.selectedRange).count, 10)

        // Dragging a handle through the engine mapping snaps to clusters.
        let line1Range = geometry.lineCharacterRange(at: 1)!
        let line1MidPoint = CGPoint(
            x: geometry.contentInsetLeft + 2.2 * geometry.charAdvance,
            y: geometry.contentInsetTop + 1.5 * geometry.lineHeight)
        view.applyCaretSelection(
            index: line1Range.upperBound,
            anchor: line1Range.lowerBound)
        view.handleSelectionHandleDragPoint(.end, point: CGPoint(
            x: line1MidPoint.x,
            y: line1MidPoint.y - SelectionHandleView.textLineOffset))
        // Column 2.2 on "next" sits before 'x' (Character offset 2).
        XCTAssertEqual(view.caretCharIndex, line1Range.lowerBound + 2)
        XCTAssertEqual(view.selectionAnchor, line1Range.lowerBound)
    }

    // MARK: - Pointer integration

    func testPointerColumnDragAndClicksUseEngineClusters() {
        let text = "a\tb\n🇺🇸x\nक्z"
        let view = makeView(text: text)
        let geometry = view.geometry
        XCTAssertEqual(
            PointerSelectionPlanner.lineRange(at: 0, geometry: geometry),
            geometry.lineRangeIncludingTerminator(at: 0))
        XCTAssertTrue(
            geometry.lineRangeIncludingTerminator(at: 0).upperBound
                > geometry.lineCharacterRange(at: 0)!.upperBound,
            "pointer line selection includes the line break")

        func point(line: Int, column: Int) -> CGPoint {
            CGPoint(
                x: geometry.contentInsetLeft
                    + (CGFloat(column) + 0.4) * geometry.charAdvance,
                y: geometry.contentInsetTop
                    + (CGFloat(line) + 0.5) * geometry.lineHeight)
        }
        let cell = view.lineAndDisplayColumn(forPoint: point(line: 1, column: 2))
        XCTAssertEqual(cell.line, 1)

        view.columnDragAnchorLine = 0
        view.columnDragAnchorColumn = 0
        view.isColumnPointerDrag = true
        view.updateColumnSelection(forPoint: point(line: 2, column: 2))
        view.isColumnPointerDrag = false
        let expected = PointerSelectionPlanner.columnRanges(
            in: geometry,
            anchorLine: 0, anchorColumn: 0,
            currentLine: 2, currentColumn: 2)
        XCTAssertEqual(view.columnSelectionRanges, expected)
        // Independent expected Character ranges for "a\tb" / "🇺🇸x" /
        // "क्z" (Characters: a0 tab1 b2 newline3 flag4 x5 newline6 क्7 z8):
        // line0 0..<1 (before tab midpoint/clamped by col2 -> tab edge?),
        // line1 4..<5 (the whole flag Character), line2 covers the full
        // line through column 2.
        XCTAssertEqual(view.columnSelectionRanges, [0..<1, 4..<5, 7..<9])

        // Click outcomes use engine line/word ranges (including line breaks).
        let line1Start = geometry.lineCharacterRange(at: 1)!.lowerBound
        XCTAssertEqual(line1Start, 4)
        let line1WithBreak = geometry.lineRangeIncludingTerminator(at: line1Start)
        XCTAssertEqual(line1WithBreak, 4..<7)
        let click = PointerSelectionPlanner.clickOutcome(
            in: geometry, clickCharIndex: line1Start,
            tapCount: 3, extend: false, currentCaretCharIndex: 0,
            currentAnchorCharIndex: nil)
        XCTAssertEqual(click.anchorCharIndex, line1WithBreak.lowerBound)
        XCTAssertEqual(click.caretCharIndex, line1WithBreak.upperBound)
        let doubleClick = PointerSelectionPlanner.clickOutcome(
            in: geometry, clickCharIndex: line1Start,
            tapCount: 2, extend: false, currentCaretCharIndex: 0,
            currentAnchorCharIndex: nil)
        XCTAssertEqual(doubleClick.anchorCharIndex, line1Start)
        XCTAssertEqual(doubleClick.caretCharIndex, line1Start + 1)
    }

    // MARK: - Accessibility

    func testAccessibilityReadingContentLineColumnFrameAndCache() throws {
        let text = "alpha beta\r\ngamma\r\n\r\ndelta"
        let view = makeView(text: text, frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.applySettingsTheme(.draculaColorful, explicitly: true)
        let geometry = view.geometry
        let warningRange = characterRange(of: "gamma", in: text)
        view.diagnostics = [
            EditorDiagnostic(
                severity: .warning, message: "unused gamma",
                charRange: warningRange, source: "Swift")
        ]

        // Line numbers are display rows from engine geometry.
        let row1Y = geometry.contentInsetTop + 1.5 * geometry.lineHeight
        XCTAssertEqual(
            view.accessibilityLineNumber(for: CGPoint(x: 20, y: row1Y)), 1)
        XCTAssertEqual(
            view.accessibilityLineNumber(for: CGPoint(x: 20, y: -500)), 0)
        XCTAssertEqual(
            view.accessibilityLineNumber(for: CGPoint(x: 20, y: 10_000)), 3)

        // Engine line content with blank line and diagnostic suffix.
        XCTAssertEqual(view.accessibilityContent(forLineNumber: 0), "alpha beta")
        XCTAssertEqual(
            view.accessibilityContent(forLineNumber: 1),
            "gamma. Warning: unused gamma")
        XCTAssertEqual(view.accessibilityContent(forLineNumber: 2), "Blank line")
        XCTAssertEqual(view.accessibilityContent(forLineNumber: 3), "delta")
        XCTAssertNil(view.accessibilityContent(forLineNumber: 99))

        // Cache: repeated ReadingContent queries reuse the adapter's line cache.
        let lineBuilds = view.geometryAdapter.lineCacheBuildCount
        for _ in 0..<10 {
            _ = view.accessibilityContent(forLineNumber: 1)
            _ = view.accessibilityPageContent()
        }
        XCTAssertEqual(view.geometryAdapter.lineCacheBuildCount, lineBuilds)

        // Frame conversion matches engine line metrics/columns.
        let window = try XCTUnwrap(hostWindow())
        window.addSubview(view)
        window.layoutIfNeeded()
        defer { view.removeFromSuperview() }
        let frame = view.accessibilityFrame(forLineNumber: 1)
        XCTAssertEqual(
            frame.origin.y,
            geometry.contentInsetTop + geometry.lineHeight, accuracy: 0.01)
        XCTAssertEqual(frame.origin.x, geometry.textLeftInset, accuracy: 0.01)
        XCTAssertEqual(frame.height, geometry.lineHeight, accuracy: 0.01)
        XCTAssertEqual(
            frame.width,
            max(geometry.charAdvance,
                5 * geometry.charAdvance),
            accuracy: 0.01)
        XCTAssertEqual(view.accessibilityFrame(forLineNumber: 99), .zero)

        // Page content is viewport bounded and includes visible display rows.
        let page = view.accessibilityPageContent() ?? ""
        XCTAssertTrue(page.contains("alpha beta"))
        XCTAssertTrue(page.contains("gamma"))
        XCTAssertTrue(page.contains("delta"))

        // Spoken caret line/column uses the engine line model (CRLF is one
        // break; line 2 starts after it).
        let line2Start = geometry.lineCharacterRange(at: 1)!.lowerBound
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: line2Start),
            endOffset16: view.utf16Offset(forCharIndex: line2Start)))
        XCTAssertEqual(
            view.accessibilityValue,
            "Line 2, column 1. 1 warning on this line")

        // Scrolled frame/frame coordinates translate consistently (shrink
        // the viewport below content height so vertical scrolling clamps
        // inside the document's scrollable extent).
        view.frame = CGRect(
            x: 0, y: 0, width: 400, height: geometry.lineHeight * 2)
        view.applyPointerScrollOffset(CGPoint(x: 0, y: geometry.lineHeight))
        XCTAssertEqual(view.scrollOffset.y, geometry.lineHeight, accuracy: 0.01)
        let scrolled = view.accessibilityFrame(forLineNumber: 1)
        XCTAssertEqual(
            scrolled.origin.y, frame.origin.y - geometry.lineHeight,
            accuracy: 0.01)

        // Rotor jump selects diagnostics through Character ranges.
        let rotor = view.accessibilityCustomRotors?.first { $0.name == "Diagnostics" }
        let predicate = UIAccessibilityCustomRotorSearchPredicate()
        predicate.searchDirection = .next
        let result = rotor?.itemSearchBlock(predicate)
        XCTAssertEqual(view.selectedRange, warningRange)
        XCTAssertNotNil(result?.targetRange)
    }

    // MARK: - Cache invalidation

    func testGeometryCacheInvalidatesOnFoldFontThemeWidthAndDocumentSwitch() {
        let text = "header\nhidden1\nhidden2\ntail"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        // Install the fold range after attaching: the view's fold
        // coordinator would clear syntax folds for a language-less file.
        document.editor.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 2)
        ])
        let adapter = view.geometryAdapter

        _ = view.geometry
        let initial = adapter.contentSize()
        let initialCount = adapter.contentSizeComputationCount
        XCTAssertEqual(initialCount, 1)
        XCTAssertEqual(
            initial.height,
            adapter.contentInsetTop * 2 + 4 * adapter.lineHeight,
            accuracy: 0.01)
        // Identical query hits the cached content size.
        XCTAssertEqual(adapter.contentSize(), initial)
        XCTAssertEqual(adapter.contentSizeComputationCount, initialCount)

        // Stable geometry calls reuse the primed layout context.
        let stablePrimeCount = adapter.layoutPrimeCount
        for _ in 0..<5 {
            _ = view.geometry
            _ = adapter.contentSize()
            _ = adapter.caretRect(forCharacterIndex: 0, scrollOffset: .zero)
        }
        XCTAssertEqual(adapter.layoutPrimeCount, stablePrimeCount)

        // Fold change invalidates content size (height shrinks to 3 rows).
        XCTAssertTrue(view.applyFoldActionInView("close", line: 1))
        let folded = adapter.contentSize()
        XCTAssertGreaterThan(adapter.contentSizeComputationCount, initialCount)
        XCTAssertEqual(
            folded.height,
            adapter.contentInsetTop * 2 + 3 * adapter.lineHeight,
            accuracy: 0.01)

        // Font change re-primes engine context and recomputes size.
        let beforeFontCount = adapter.contentSizeComputationCount
        let beforePrime = adapter.layoutPrimeCount
        view.preferredPointSize = 24
        _ = view.geometry
        let fontSized = adapter.contentSize()
        XCTAssertGreaterThan(adapter.layoutPrimeCount, beforePrime)
        XCTAssertGreaterThan(adapter.contentSizeComputationCount, beforeFontCount)
        XCTAssertNotEqual(fontSized.height, folded.height)

        // Theme change toggles the gutter: re-primes context and changes
        // content width/insets.
        let beforeThemeCount = adapter.contentSizeComputationCount
        let beforeThemePrime = adapter.layoutPrimeCount
        let oldInset = adapter.textLeftInset
        view.theme = .draculaColorful
        _ = view.geometry
        let themed = adapter.contentSize()
        XCTAssertGreaterThan(adapter.layoutPrimeCount, beforeThemePrime)
        XCTAssertGreaterThan(adapter.contentSizeComputationCount, beforeThemeCount)
        XCTAssertGreaterThan(adapter.textLeftInset, oldInset)
        XCTAssertGreaterThan(themed.width, fontSized.width)

        // Width change re-primes the viewport context and updates size.
        let beforeWidthPrime = adapter.layoutPrimeCount
        let beforeWidthCount = adapter.contentSizeComputationCount
        view.frame.size.width = 520
        _ = view.geometry
        let resized = adapter.contentSize()
        XCTAssertGreaterThan(adapter.layoutPrimeCount, beforeWidthPrime)
        XCTAssertGreaterThan(adapter.contentSizeComputationCount, beforeWidthCount)
        XCTAssertEqual(
            resized.height, themed.height, accuracy: 0.01,
            "height depends on rows/line height, not width")

        // Document switch clears buffer caches and reflects the new text.
        let other = NativeEditorDocument(
            path: "", text: "one\ntwo", baseline: .currentText)
        let beforeLineBuilds = adapter.lineCacheBuildCount
        let beforeMapBuilds = adapter.graphemeMapBuildCount
        view.attach(document: other)
        _ = view.geometry
        let lines = adapter.lines()
        XCTAssertEqual(lines.map(\.text), ["one", "two"])
        XCTAssertEqual(adapter.contentSize().height,
                       adapter.contentInsetTop * 2 + 2 * adapter.lineHeight,
                       accuracy: 0.01)
        XCTAssertGreaterThan(adapter.lineCacheBuildCount, beforeLineBuilds)
        XCTAssertEqual(adapter.graphemeMap().characterCount, 7)
        XCTAssertGreaterThan(adapter.graphemeMapBuildCount, beforeMapBuilds)
    }

    func testIntraClusterScalarSelectionShowsNoHandles() throws {
        let view = makeView(text: "e\u{301}x")
        _ = try XCTUnwrap(view.document).setSelection(anchor: 0, head: 1)
        XCTAssertEqual(view.selectedRange, 0..<0)
        XCTAssertTrue(view.selectionStartHandleView.isHidden)
        XCTAssertTrue(view.selectionEndHandleView.isHidden)

        let flagView = makeView(text: "a🇺🇸b")
        _ = try XCTUnwrap(flagView.document).setSelection(anchor: 1, head: 2)
        XCTAssertEqual(flagView.selectedRange, 1..<1)
        XCTAssertTrue(flagView.selectionStartHandleView.isHidden)
        XCTAssertTrue(flagView.selectionEndHandleView.isHidden)
    }

    func testWrapIsPreservedForAttachedLiveView() {
        let config = EditorConfig(wrapEnabled: true, fontSize: 14, showGutter: false)
        let document = NativeEditorDocument(
            path: "", text: "abcdefghij", baseline: .currentText, config: config)
        XCTAssertTrue(document.editor.config.wrapEnabled)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 60, height: 160)
        XCTAssertTrue(
            document.editor.config.wrapEnabled,
            "attached live view keeps wrap enabled; geometry uses engine wrap rows")
        let result = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertFalse(result.frame.primitives.isEmpty)
        XCTAssertGreaterThan(view.geometry.displayRowCount, 1)
    }

    // MARK: - Review fixes (Character columns, reload cache, wide accessibility)

    func testRevealUsesCharacterColumnsOnNonASCIILines() {
        for text in ["🇺🇸x", "e\u{301}x", "👨‍👩‍👧‍👦x", "क्x"] {
            let view = makeView(text: text)
            view.reveal(line: 1, column: 1)
            XCTAssertEqual(view.caretCharIndex, 0, text)
            view.reveal(line: 1, column: 2)
            XCTAssertEqual(view.caretCharIndex, 1, "column 2 is after the first cluster in \(text.debugDescription)")
            view.reveal(line: 1, column: 3)
            XCTAssertEqual(view.caretCharIndex, 2, "column 3 clamps to the end in \(text.debugDescription)")
        }
        let multiline = makeView(text: "head\n🇺🇸x")
        multiline.reveal(line: 2, column: 2)
        XCTAssertEqual(
            multiline.caretCharIndex, 6,
            "line 2 column 2 targets x after the flag (Characters head\\n🇺🇸x)")
    }

    func testAccessibilityColumnAndSpokenDescriptionUseCharacterColumns() {
        let text = "e\u{301}x\n🇺🇸y\nक्z"
        let view = makeView(text: text)
        func placeCaret(_ charIndex: Int) {
            let offset = view.utf16Offset(forCharIndex: charIndex)
            view.setSelectedTextRange(EditorTextRange(startOffset16: offset, endOffset16: offset))
        }
        placeCaret(1)
        XCTAssertEqual(view.accessibilityValue, "Line 1, column 2")
        placeCaret(4)
        XCTAssertEqual(view.accessibilityValue, "Line 2, column 2")
        placeCaret(7)
        XCTAssertEqual(view.accessibilityValue, "Line 3, column 2")

        let spy = GeometryAnnouncementSpy()
        view.accessibilityAnnouncer = spy
        view.diagnostics = [
            EditorDiagnostic(
                severity: .warning, message: "bad x",
                charRange: 1..<2, source: "Swift")
        ]
        placeCaret(1)
        XCTAssertEqual(
            view.accessibilityValue,
            "Line 1, column 2. 1 warning on this line")
        view.goToNextDiagnostic()
        XCTAssertEqual(
            spy.messages.last?.message,
            "Warning on line 1, column 2: bad x (Swift)")
    }

    func testMarkedTextRoundTripWithEmojiAndCRLF() {
        let emojiView = makeView(text: "a😀b")
        emojiView.setSelectedTextRange(EditorTextRange(startOffset16: 1, endOffset16: 3))
        XCTAssertEqual(emojiView.selectedRange, 1..<2)
        emojiView.setMarkedText("Z", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(emojiView.text, "aZb")
        let marked = emojiView.markedTextRange as? EditorTextRange
        XCTAssertEqual(marked?.startOffset16, 1)
        XCTAssertEqual(marked?.endOffset16, 2)
        emojiView.unmarkText()
        XCTAssertEqual(emojiView.text, "aZb")
        XCTAssertNil(emojiView.markedTextRange)
        XCTAssertEqual(emojiView.caretCharIndex, 2)

        let crlfView = makeView(text: "a\r\nb")
        crlfView.setSelectedTextRange(EditorTextRange(startOffset16: 1, endOffset16: 3))
        XCTAssertEqual(crlfView.selectedRange, 1..<2)
        crlfView.setMarkedText("xy", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(crlfView.text, "axyb")
        let crlfMarked = crlfView.markedTextRange as? EditorTextRange
        XCTAssertEqual(crlfMarked?.startOffset16, 1)
        XCTAssertEqual(crlfMarked?.endOffset16, 3)
        crlfView.setMarkedText(nil, selectedRange: NSRange())
        XCTAssertEqual(crlfView.text, "a\r\nb")
        XCTAssertNil(crlfView.markedTextRange)
        XCTAssertEqual(crlfView.selectedRange, 1..<2)
    }

    func testReloadBufferEpochInvalidatesGeometryCaches() {
        let document = NativeEditorDocument(
            path: "", text: "one\ntwo", baseline: .currentText)
        let adapter = EditorGeometryAdapter()
        func sync() {
            adapter.synchronize(
                document: document, font: monoFont(), viewportWidth: 400,
                configuration: EditorGeometrySupport.Configuration(showGutter: false))
        }
        sync()
        XCTAssertEqual(adapter.lines().map(\.text), ["one", "two"])
        let oldHeight = adapter.contentSize().height
        let oldEpoch = document.editor.bufferEpoch
        let lineBuilds = adapter.lineCacheBuildCount
        let mapBuilds = adapter.graphemeMapBuildCount
        XCTAssertTrue(document.reloadFromBuffer(
            Buffer.fromText("alpha"), metadata: NativeEditorDocument.DocumentMetadata()))
        XCTAssertGreaterThan(document.editor.bufferEpoch, oldEpoch)
        XCTAssertEqual(document.editor.buffer.version, 0,
                       "fresh buffer version restarts at 0; epoch must distinguish")
        sync()
        XCTAssertEqual(adapter.lines().map(\.text), ["alpha"])
        XCTAssertEqual(
            adapter.contentSize().height,
            adapter.contentInsetTop * 2 + adapter.lineHeight,
            accuracy: 0.01)
        XCTAssertNotEqual(adapter.contentSize().height, oldHeight)
        XCTAssertEqual(adapter.graphemeMap().characterCount, 5)
        XCTAssertGreaterThan(adapter.lineCacheBuildCount, lineBuilds)
        XCTAssertGreaterThan(adapter.graphemeMapBuildCount, mapBuilds)
    }

    func testFoldedWideClusterAccessibilityFrameUsesEngineDisplayColumns() throws {
        let text = "🇺🇸x\nhidden1\nhidden2\ntail"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        view.applySettingsTheme(.draculaColorful, explicitly: true)
        document.editor.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 2)
        ])
        XCTAssertTrue(view.applyFoldActionInView("close", line: 1))
        let geometry = view.geometry
        XCTAssertEqual(geometry.displayRowCount, 3)
        let window = try XCTUnwrap(hostWindow())
        window.addSubview(view)
        window.layoutIfNeeded()
        defer { view.removeFromSuperview() }

        let wideFrame = view.accessibilityFrame(forLineNumber: 0)
        XCTAssertEqual(
            wideFrame.width, 3 * geometry.charAdvance, accuracy: 0.01,
            "flag (2 columns) + x (1 column) uses engine display columns")
        let headerFrame = view.accessibilityFrame(forLineNumber: 1)
        let placeholder = view.foldMap.row(at: 1)?.placeholderText.count ?? 0
        let expectedColumns = geometry.displayColumnCount(of: "hidden1") + placeholder
        XCTAssertEqual(
            headerFrame.width, CGFloat(expectedColumns) * geometry.charAdvance,
            accuracy: 0.01)
        XCTAssertEqual(
            headerFrame.width, 19 * geometry.charAdvance, accuracy: 0.01)

        let page = view.accessibilityPageContent() ?? ""
        XCTAssertTrue(page.contains("🇺🇸x"))
        XCTAssertTrue(page.contains("hidden1"))
        XCTAssertTrue(page.contains("tail"))
        XCTAssertFalse(page.contains("hidden2"))
    }

    func testFoldToggleTargetRejectsTopInset() {
        let document = NativeEditorDocument(
            path: "", text: "a\nb\nc\nd", baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        view.applySettingsTheme(.draculaColorful, explicitly: true)
        document.editor.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 2)
        ])
        XCTAssertTrue(view.applyFoldActionInView("close", line: 1))
        let geometry = view.geometry
        // Inside the top content inset: no row is under the point.
        XCTAssertNil(view.foldToggleTarget(forPoint: CGPoint(x: 2, y: 2)))
        XCTAssertNil(view.foldToggleTarget(forPoint: CGPoint(x: 2, y: -100)))
        XCTAssertNil(view.foldToggleTarget(
            forPoint: CGPoint(x: 2, y: CGFloat.greatestFiniteMagnitude)))
        XCTAssertTrue(view.foldMap.hasFolds)
        // Gutter indicator on the actual header row still toggles.
        let headerY = geometry.contentInsetTop
            + geometry.lineHeight + geometry.lineHeight / 2
        XCTAssertEqual(
            view.foldToggleTarget(forPoint: CGPoint(x: 2, y: headerY)), 1)
    }
}

private final class GeometryAnnouncementSpy: AccessibilityAnnouncer {
    var messages: [(message: String, priority: EditorAnnouncementPriority)] = []

    func announce(_ message: String, priority: EditorAnnouncementPriority) {
        messages.append((message, priority))
    }
}
