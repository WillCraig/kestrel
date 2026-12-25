import CoreText
import UIKit
import XCTest

@testable import Kestrel

/// Unit tests for the editor frame builder, glyph-atlas packer and
/// rasterizer (issue #3). No XCUITests tonight by instruction.
final class RenderLogicTests: XCTestCase {
    private let builder = EditorFrameBuilder()
    private lazy var font: CTFont = MetalEditorView.ctFont(
        from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
    private lazy var metrics = EditorFontMetrics.metrics(for: font)

    // MARK: - Line splitting / tabs

    func testSplitLinesHandlesLFAndCRLF() {
        let lines = builder.splitLines("one\r\ntwo\nthree")
        XCTAssertEqual(lines.map(\.text), ["one", "two", "three"])
        // Character indices: "\r\n" is one grapheme cluster in Swift,
        // so "two" starts at 4 and "three" at 8.
        XCTAssertEqual(lines.map(\.startCharIndex), [0, 4, 8])
    }

    func testSplitLinesTrailingNewlineYieldsEmptyLastLine() {
        let lines = builder.splitLines("a\n")
        XCTAssertEqual(lines.map(\.text), ["a", ""])
        XCTAssertEqual(lines.last?.startCharIndex, 2)
    }

    func testExpandedLineAlignsTabsToStops() {
        XCTAssertEqual(builder.expandedLine("a\tb"), "a   b")
        XCTAssertEqual(builder.expandedLine("\tx"), "    x")
        XCTAssertEqual(builder.expandedLine("abcd\tx"), "abcd    x")
    }

    func testLineAndDisplayColumnAccountsForTabs() {
        let text = "a\tb\ncd"
        // Characters: a(0) \t(1) b(2) \n(3) c(4) d(5)
        let atB = builder.lineAndDisplayColumn(forCharIndex: 2, in: text)
        XCTAssertEqual(atB.line, 0)
        XCTAssertEqual(atB.column, 4) // tab at col 1 advances to stop 4
        let atD = builder.lineAndDisplayColumn(forCharIndex: 5, in: text)
        XCTAssertEqual(atD.line, 1)
        XCTAssertEqual(atD.column, 1)
    }

    func testCharIndexForLineAndColumnSnapsAtClusterMidpoint() {
        let text = "a\tb"
        // Column 2 is inside the tab span (cols 1...4): nearer to its
        // start edge (1) than its end (4) at the midpoint 2.5 -> caret
        // before the tab; column 3 -> after the tab.
        XCTAssertEqual(builder.charIndex(forLine: 0, displayColumn: 2, in: text), 1)
        XCTAssertEqual(builder.charIndex(forLine: 0, displayColumn: 3, in: text), 2)
        XCTAssertEqual(builder.charIndex(forLine: 0, displayColumn: 99, in: text), 3)
        XCTAssertEqual(builder.charIndex(forLine: 99, displayColumn: 0, in: "x\ny"), 2)
    }

    func testVisibleLineRangePadsAndClamps() {
        let range = builder.visibleLineRange(
            scrollOffsetY: 0, viewportHeight: metrics.lineHeight * 3,
            lineCount: 100, metrics: metrics)
        XCTAssertEqual(range.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(range.count, 3)
        XCTAssertLessThanOrEqual(range.count, 8)

        let end = builder.visibleLineRange(
            scrollOffsetY: metrics.lineHeight * 500, viewportHeight: metrics.lineHeight * 3,
            lineCount: 100, metrics: metrics)
        XCTAssertLessThanOrEqual(end.upperBound, 100)
        XCTAssertEqual(builder.visibleLineRange(
            scrollOffsetY: 0, viewportHeight: 100, lineCount: 0, metrics: metrics).count, 0)
    }

    // MARK: - Frame building

    func testFrameHasBackgroundGlyphsAndCaretInPaintOrder() {
        let frame = builder.build(
            text: "ab\ncd", viewportSize: CGSize(width: 200, height: 200),
            scrollOffset: .zero, caretCharIndex: 4, selection: nil,
            font: font, metrics: metrics)
        XCTAssertTrue(frame.isFullRedraw)
        guard case .rect(_, _, _, _, let bg) = frame.primitives.first else {
            return XCTFail("first primitive must be the background rect")
        }
        XCTAssertEqual(bg, EditorFrameBuilder.Theme.kestrelNight.background)

        let runs = frame.primitives.compactMap { primitive -> (Float, Float, [EncodedGlyph])? in
            if case .glyphRun(let x, let y, _, let glyphs) = primitive { return (x, y, glyphs) }
            return nil
        }
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].2.count, 2)
        XCTAssertEqual(runs[0].2[0].dx, 0)
        XCTAssertGreaterThan(runs[0].2[1].dx, 0)
        // Second line's baseline is one line below the first.
        XCTAssertEqual(runs[1].1 - runs[0].1, Float(metrics.lineHeight), accuracy: 0.01)

        guard case .caret(let x, let y, let h, _) = frame.primitives.last else {
            return XCTFail("last primitive must be the caret")
        }
        // Caret at char 4 = line 1, column 1.
        XCTAssertEqual(x, Float(builder.contentInsetLeft + metrics.charAdvance), accuracy: 0.01)
        XCTAssertEqual(y, Float(builder.contentInsetTop + metrics.lineHeight), accuracy: 0.01)
        XCTAssertEqual(h, Float(metrics.lineHeight), accuracy: 0.01)
    }

    func testFrameShapesOnlyVisibleLinesWhenScrolled() {
        let text = (0..<200).map { "line \($0)" }.joined(separator: "\n")
        let frame = builder.build(
            text: text, viewportSize: CGSize(width: 400, height: metrics.lineHeight * 5),
            scrollOffset: CGPoint(x: 0, y: metrics.lineHeight * 100),
            caretCharIndex: 0, selection: nil, font: font, metrics: metrics)
        let runs = frame.primitives.filter {
            if case .glyphRun = $0 { return true }
            return false
        }
        XCTAssertGreaterThan(runs.count, 0)
        XCTAssertLessThanOrEqual(runs.count, 12)
    }

    func testFrameSelectionRectPaintedUnderGlyphs() {
        let frame = builder.build(
            text: "hello", viewportSize: CGSize(width: 200, height: 100),
            scrollOffset: .zero, caretCharIndex: 5, selection: 1..<4,
            font: font, metrics: metrics)
        let selectionIndex = frame.primitives.firstIndex(where: {
            if case .rect(let x, _, let w, _, let rgba) = $0 {
                return rgba == EditorFrameBuilder.Theme.kestrelNight.selection && x > 0
            }
            return false
        })
        let glyphIndex = frame.primitives.firstIndex(where: {
            if case .glyphRun = $0 { return true }
            return false
        })
        XCTAssertNotNil(selectionIndex)
        XCTAssertNotNil(glyphIndex)
        XCTAssertLessThan(selectionIndex!, glyphIndex!)
    }

    func testEmptyTextFrameStillHasBackgroundAndCaret() {
        let frame = builder.build(
            text: "", viewportSize: CGSize(width: 100, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics)
        XCTAssertEqual(frame.primitives.count, 2)
    }

    func testContentSizeUsesWidestLine() {
        let size = builder.contentSize(text: "a\nlonger line", metrics: metrics)
        XCTAssertEqual(size.width,
                       builder.contentInsetLeft * 2 + 11 * metrics.charAdvance, accuracy: 0.01)
        XCTAssertEqual(size.height,
                       builder.contentInsetTop * 2 + 2 * metrics.lineHeight, accuracy: 0.01)
    }

    func testDamageRectsSingleLineBand() {
        let rects = builder.damageRects(
            oldText: "a\nb\nc", newText: "a\nB\nc",
            viewportSize: CGSize(width: 300, height: 300),
            scrollOffset: .zero, metrics: metrics)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].x, 0)
        XCTAssertEqual(rects[0].w, 300)
        XCTAssertEqual(rects[0].y, Float(builder.contentInsetTop + metrics.lineHeight), accuracy: 0.01)
        XCTAssertEqual(rects[0].h, Float(metrics.lineHeight), accuracy: 0.01)
    }

    func testDamageRectsLineCountChangeExtendsToBottom() {
        let rects = builder.damageRects(
            oldText: "a\nb", newText: "a\nx\nb",
            viewportSize: CGSize(width: 300, height: 300),
            scrollOffset: .zero, metrics: metrics)
        XCTAssertEqual(rects.count, 1)
        let expectedTop = builder.contentInsetTop + metrics.lineHeight
        XCTAssertEqual(rects[0].y, Float(expectedTop), accuracy: 0.01)
        XCTAssertEqual(rects[0].y + rects[0].h, 300, accuracy: 0.01)
    }

    func testDamageRectsIdenticalTextIsEmpty() {
        XCTAssertTrue(builder.damageRects(
            oldText: "same", newText: "same",
            viewportSize: CGSize(width: 100, height: 100),
            scrollOffset: .zero, metrics: metrics).isEmpty)
    }

    // MARK: - Glyph packer & rasterizer

    func testShelfPackerPlacementWrapAndOverflow() {
        var packer = GlyphShelfPacker(width: 100, height: 40)
        XCTAssertEqual(packer.insert(width: 30, height: 10)?.x, 0)
        XCTAssertEqual(packer.insert(width: 30, height: 10)?.x, 31)
        XCTAssertEqual(packer.insert(width: 30, height: 10)?.x, 62)
        // Next would exceed the row: wraps below the tallest row item.
        let wrapped = packer.insert(width: 30, height: 10)
        XCTAssertEqual(wrapped?.x, 0)
        XCTAssertEqual(wrapped?.y, 11)
        XCTAssertNil(packer.insert(width: 200, height: 10))
        XCTAssertNil(packer.insert(width: 0, height: 10))
        packer.reset()
        XCTAssertEqual(packer.insert(width: 10, height: 10)?.x, 0)
    }

    func testShelfPackerOverflowReturnsNilWhenFull() {
        var packer = GlyphShelfPacker(width: 20, height: 12)
        XCTAssertNotNil(packer.insert(width: 20, height: 12))
        XCTAssertNil(packer.insert(width: 5, height: 5))
    }

    private func glyphID(_ string: String, font: CTFont) -> CGGlyph {
        var glyph = CGGlyph(0)
        let scalars = Array(string.utf16)
        XCTAssertTrue(CTFontGetGlyphsForCharacters(font, scalars, &glyph, 1))
        return glyph
    }

    func testRasterizerProducesInkWithTopFirstOrientation() throws {
        // 'L': stem on the left for the full height plus a foot at the
        // bottom. Left-half ink must dominate, and the bottom third
        // must carry more ink than the top third. A flipped or
        // mirrored raster fails one of these.
        let glyph = glyphID("L", font: font)
        let raster = try XCTUnwrap(GlyphRasterizer.rasterize(glyph: glyph, font: font, scale: 2))
        XCTAssertGreaterThan(raster.width, 0)
        XCTAssertGreaterThan(raster.height, 0)
        XCTAssertEqual(raster.alpha.count, raster.width * raster.height)

        var left = 0, right = 0, top = 0, bottom = 0
        for row in 0..<raster.height {
            for col in 0..<raster.width {
                let value = Int(raster.alpha[row * raster.width + col])
                if col < raster.width / 2 { left += value } else { right += value }
                if row < raster.height / 3 { top += value }
                else if row >= raster.height * 2 / 3 { bottom += value }
            }
        }
        XCTAssertGreaterThan(left, right)
        XCTAssertGreaterThan(bottom, top)
    }

    func testRasterizerDescenderGlyphIsNotClipped() throws {
        // 'p' has ink both above the baseline (the bowl) and below it
        // (the descender, bounds.minY < 0). A sign error in the
        // rasterizer's Y translation clips one part or the other.
        let raster = try XCTUnwrap(GlyphRasterizer.rasterize(
            glyph: glyphID("p", font: font), font: font, scale: 2))
        XCTAssertLessThan(raster.bounds.minY, 0, "test premise: 'p' descends below baseline")
        var topInk = 0, bottomInk = 0
        for row in 0..<raster.height {
            for col in 0..<raster.width {
                let value = Int(raster.alpha[row * raster.width + col])
                if row < raster.height / 3 { topInk += value }
                else if row >= raster.height * 2 / 3 { bottomInk += value }
            }
        }
        XCTAssertGreaterThan(topInk, 0, "bowl of 'p' must be in the top third")
        XCTAssertGreaterThan(bottomInk, 0, "descender of 'p' must be in the bottom third")
    }

    func testRasterizerSpaceHasNoPath() {
        let space = glyphID(" ", font: font)
        XCTAssertNil(GlyphRasterizer.rasterize(glyph: space, font: font, scale: 2))
    }

    // Old path-based rasterizer used as the parity reference while the
    // production rasterizer moves to reusable CTFontDrawGlyphs contexts.
    private func legacyPathRasterize(
        glyph: CGGlyph, font: CTFont, scale: CGFloat
    ) -> (width: Int, height: Int, alpha: [UInt8])? {
        guard let path = CTFontCreatePathForGlyph(font, glyph, nil) else { return nil }
        let bounds = path.boundingBox
        guard !bounds.isEmpty, bounds.width > 0, bounds.height > 0 else { return nil }
        let width = max(1, Int(ceil(bounds.width * max(1, scale))))
        let height = max(1, Int(ceil(bounds.height * max(1, scale))))
        var alpha = [UInt8](repeating: 0, count: width * height)
        let created = alpha.withUnsafeMutableBufferPointer { buffer -> Bool in
            guard let base = buffer.baseAddress,
                let context = CGContext(
                    data: base, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: -bounds.minX * scale, y: -bounds.minY * scale)
            context.scaleBy(x: scale, y: scale)
            context.addPath(path)
            context.drawPath(using: .fill)
            return true
        }
        guard created else { return nil }
        var topFirst = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let source = (height - 1 - row) * width
            for column in 0..<width {
                topFirst[row * width + column] = alpha[source + column]
            }
        }
        return (width, height, topFirst)
    }

    func testRasterizerMatchesLegacyPathForASCIICJKAndCombining() throws {
        let menlo = font
        let pingFang = CTFontCreateWithName(
            "PingFangSC-Regular" as CFString, 17, nil)
        guard (CTFontCopyPostScriptName(pingFang) as String) == "PingFangSC-Regular"
        else {
            throw XCTSkip("PingFangSC-Regular not installed")
        }
        let samples: [(name: String, text: String, font: CTFont)] = [
            ("ASCII", "L", menlo),
            ("CJK", "中", pingFang),
            ("combining", "\u{0301}", menlo),
        ]
        let scale: CGFloat = 2
        let rasterizer = GlyphRasterizer()
        for sample in samples {
            let glyph = glyphID(sample.text, font: sample.font)
            let raster = try XCTUnwrap(
                rasterizer.rasterizeAlpha(
                    glyph: glyph, font: sample.font, scale: scale),
                "\(sample.name) raster must exist")
            let legacy = try XCTUnwrap(
                legacyPathRasterize(glyph: glyph, font: sample.font, scale: scale),
                "\(sample.name) legacy path raster must exist")
            XCTAssertEqual(raster.width, legacy.width, "\(sample.name) width")
            XCTAssertEqual(raster.height, legacy.height, "\(sample.name) height")
            XCTAssertEqual(raster.alpha.count, legacy.alpha.count)
            var maxDifference = 0
            var differingPixels = 0
            var newInk = 0
            var oldInk = 0
            for index in raster.alpha.indices {
                let newValue = Int(raster.alpha[index])
                let oldValue = Int(legacy.alpha[index])
                let difference = abs(newValue - oldValue)
                maxDifference = max(maxDifference, difference)
                if difference > 0 { differingPixels += 1 }
                newInk += newValue
                oldInk += oldValue
            }
            XCTAssertGreaterThan(newInk, 0, "\(sample.name) must have ink")
            XCTAssertLessThanOrEqual(
                maxDifference, 8,
                "\(sample.name) coverage differs too far from path rasterizer "
                    + "(differing=\(differingPixels))")
            let inkDelta = abs(newInk - oldInk)
            XCTAssertLessThanOrEqual(
                inkDelta, max(1, oldInk / 50),
                "\(sample.name) total ink must stay within 2% of the path rasterizer")
        }
    }

    func testAtlasCachesEntriesAndHandlesSpace() {
        let atlas = GlyphAtlas(device: nil)
        let glyph = glyphID("A", font: font)
        let first = atlas.entry(glyph: glyph, font: font, scale: 2)
        let second = atlas.entry(glyph: glyph, font: font, scale: 2)
        XCTAssertEqual(first, second)
        XCTAssertEqual(atlas.cachedGlyphCount, 1)
        XCTAssertFalse(first?.isEmpty ?? true)

        let space = atlas.entry(glyph: glyphID(" ", font: font), font: font, scale: 2)
        XCTAssertTrue(space?.isEmpty ?? false)
    }

    // MARK: - MetalEditorView text operations (no window needed)

    func testViewInsertDeleteAndCaret() {
        let view = MetalEditorView(text: "hello")
        var edits: [(String, Int)] = []
        view.onTextChange = { edits.append(($0, $1)) }

        view.insertText("X")
        XCTAssertEqual(view.text, "Xhello")
        XCTAssertEqual(view.caretCharIndex, 1)

        view.deleteBackward()
        XCTAssertEqual(view.text, "hello")
        XCTAssertEqual(view.caretCharIndex, 0)
        XCTAssertFalse(view.hasText)
        XCTAssertEqual(edits.count, 2)
    }

    func testViewTextInputReplaceAndSelectionWithEmoji() {
        let view = MetalEditorView(text: "a😀b")
        // Select the emoji via UTF-16 offsets (a=0, emoji=1..<3, b=3).
        let range = EditorTextRange(startOffset16: 1, endOffset16: 3)
        view.setSelectedTextRange(range)
        XCTAssertEqual(view.selectedRange, 1..<2)
        XCTAssertEqual(view.text(in: range), "😀")

        view.replace(range, withText: "Z")
        XCTAssertEqual(view.text, "aZb")
        XCTAssertEqual(view.caretCharIndex, 2)
        XCTAssertEqual(view.selectedRange, 2..<2)
    }

    func testViewUTF16ConversionsRoundTrip() {
        let view = MetalEditorView(text: "héllo😀")
        for charIndex in 0...view.text.count {
            XCTAssertEqual(
                view.charIndex(forUTF16Offset: view.utf16Offset(forCharIndex: charIndex)),
                charIndex)
        }
        XCTAssertEqual(view.utf16Offset(forCharIndex: view.text.count),
                       view.text.utf16.count)
    }
}
