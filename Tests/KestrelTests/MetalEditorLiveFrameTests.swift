import CoreText
import KestrelBuffer
import KestrelEditor
import KestrelRender
import KestrelSyntax
import KestrelText
import UIKit
import XCTest

@testable import Kestrel

/// U1c2 live direct CoreText/per-face frame source tests: the view's
/// `LiveEditorFrameSource` adapter, `NativeEditorDocument` frame seam,
/// view renderer selection (direct with honest legacy fallback), overlay/
/// theme/caret parity, fold/wrap/scroll/damage behavior, nil/empty/
/// preview-only safety, and font/theme/scale cache invalidation.
@MainActor
final class MetalEditorLiveFrameTests: XCTestCase {
    private struct GlyphRecord {
        var x: Float
        var y: Float
        var rgba: UInt32
        var glyphs: [KestrelRender.EncodedGlyph]
    }

    private func monoFont(_ size: CGFloat = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private func glyphRecords(_ frame: EncodedFrame) -> [GlyphRecord] {
        frame.primitives.compactMap { primitive in
            guard case .glyphRun(let x, let y, let rgba, let glyphs) = primitive
            else { return nil }
            return GlyphRecord(x: x, y: y, rgba: rgba, glyphs: glyphs)
        }
    }

    private func cgGlyph(_ string: String, font: CTFont) -> CGGlyph? {
        var utf16 = Array(string.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        guard CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
        else { return nil }
        return glyphs.first
    }

    private func request(
        document: NativeEditorDocument?,
        font: CTFont,
        theme: EditorFrameBuilder.Theme = .kestrelNight,
        viewportSize: CGSize = CGSize(width: 400, height: 200),
        scrollOffset: CGPoint = .zero
    ) -> LiveEditorFrameRequest {
        LiveEditorFrameRequest(
            document: document,
            viewportSize: viewportSize,
            scrollOffset: scrollOffset,
            font: font,
            metrics: EditorFontMetrics.metrics(for: font),
            theme: theme,
            characterMap: UTF16OffsetMap(document?.text ?? ""))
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

    // MARK: - CoreText per-face source

    func testLiveFrameUsesCoreTextPerFaceGlyphsAndFallbackIdentities() throws {
        let font = monoFont(14)
        let document = NativeEditorDocument(
            path: "", text: "a中bक्c", baseline: .currentText)
        let result = LiveEditorFrameSource.makeFrame(
            request(document: document, font: font))
        XCTAssertTrue(result.unsupportedFallbackSpans.isEmpty)
        XCTAssertFalse(result.frame.primitives.isEmpty)

        guard case .rect(let bx, let by, let bw, let bh, let bg) =
            result.frame.primitives.first
        else { return XCTFail("first primitive must be the viewport background") }
        XCTAssertEqual(bx, 0)
        XCTAssertEqual(by, 0)
        XCTAssertEqual(bw, 400, accuracy: 0.001)
        XCTAssertEqual(bh, 200, accuracy: 0.001)
        XCTAssertEqual(bg, EditorFrameBuilder.Theme.kestrelNight.background)

        let records = glyphRecords(result.frame)
        let allGlyphs = records.flatMap(\.glyphs)
        XCTAssertTrue(allGlyphs.contains { $0.faceIdentity == nil })
        let fallbackIdentities = Set(allGlyphs.compactMap(\.faceIdentity))
        XCTAssertGreaterThanOrEqual(fallbackIdentities.count, 2,
            "CJK and Devanagari must use distinct fallback faces")
        let primaryName = CTFontCopyPostScriptName(font) as String
        for identity in fallbackIdentities {
            XCTAssertNotEqual(identity.postScriptName, primaryName)
            XCTAssertEqual(identity.pointSize, 14)
        }

        // Real CGGlyph ids, not scalar code points.
        let aGlyph = try XCTUnwrap(cgGlyph("a", font: font))
        XCTAssertTrue(allGlyphs.contains { $0.glyphID == UInt32(aGlyph) })
        XCTAssertGreaterThanOrEqual(
            allGlyphs.filter { $0.faceIdentity != nil }.count, 3)

        // The direct frame encodes through the per-face vertex encoder.
        let atlas = MetalEditorGlyphAtlas(device: nil)
        let primaryHandle = atlas.fontHandle(for: font, scale: 2)
        let capacity = MetalEditorVertexEncoder.requiredVertexCapacity(
            for: result.frame)
        var vertices = [MetalEditorRendererVertex](
            repeating: MetalEditorRendererVertex(
                x: 0, y: 0, r: 0, g: 0, b: 0, a: 0, u: 0, v: 0, textured: 0),
            count: max(1, capacity))
        let count = vertices.withUnsafeMutableBufferPointer { buffer in
            MetalEditorVertexEncoder.encode(
                frame: result.frame, atlas: atlas, font: primaryHandle,
                scale: 2, caretWidthPoints: 1.4,
                into: buffer.baseAddress!, capacity: capacity)
        }
        XCTAssertGreaterThan(count, 0)
        XCTAssertTrue(vertices.prefix(count).contains { $0.textured == 1 })
        XCTAssertGreaterThan(atlas.cachedGlyphCount, 0)

        // The additive NativeEditorDocument frame API exposes the same
        // per-face CoreText result for the attached authority.
        let direct = document.frameWithCoreTextResult(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400),
                options: EditorFrameOptions(
                    showGutter: false, perFaceGlyphs: true)),
            font: font)
        XCTAssertFalse(direct.hasUnsupportedFallback)
        XCTAssertTrue(direct.unsupportedFallbackSpans.isEmpty)
    }

    // MARK: - View direct pipeline / legacy fallback

    func testViewDirectPathSkipsLegacyEncoderAndFallbackIsHonest() throws {
        let view = MetalEditorView(text: "let x = 1\nlet y = 2")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let direct = try XCTUnwrap(
            view.directRenderer,
            "the app bundle must provide build-time default.metallib")
        XCTAssertTrue(view.usesDirectFramePath)
        XCTAssertNil(
            view.legacyRenderer,
            "legacy renderer is only constructed when direct init fails")

        view.legacyFrameEncoderForTesting = { _ in
            XCTFail("DisplayListCodec.encode must not run on the live direct path")
            return []
        }
        let prepared = view.prepareDisplayFrame(fullRedraw: true, damage: [])
        guard case .direct(let result) = prepared else {
            return XCTFail("live path must select the direct CoreText frame")
        }
        XCTAssertFalse(result.frame.primitives.isEmpty)
        XCTAssertTrue(result.frame.isFullRedraw)
        XCTAssertEqual(view.liveDirectFrameBuilds, 1)
        XCTAssertEqual(view.legacyFrameEncodes, 0)

        // Forced legacy fallback (simulating direct init failure) still
        // builds and encodes through DisplayListCodec exactly once.
        view.legacyRenderer = MetalDisplayListRenderer(device: direct.device)
        view.disableDirectFramePathForTesting = true
        var encodeCalls = 0
        view.legacyFrameEncoderForTesting = { frame in
            encodeCalls += 1
            return try DisplayListCodec.encode(frame)
        }
        let fallback = view.prepareDisplayFrame(fullRedraw: true, damage: [])
        guard case .legacy(let blob) = fallback else {
            return XCTFail("forced fallback must use the legacy encoder")
        }
        XCTAssertFalse(blob.isEmpty)
        XCTAssertEqual(Array(blob.prefix(4)), Array("KDL1".utf8))
        XCTAssertEqual(encodeCalls, 1)
        XCTAssertEqual(view.legacyFrameEncodes, 1)
        XCTAssertEqual(view.liveDirectFrameBuilds, 1)
    }

    // MARK: - Overlay / theme / caret parity

    func testLiveFrameOverlayThemeAndCaretParity() throws {
        let font = monoFont(14)
        let text = "alpha beta\ngamma delta\nomega\nlast"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        _ = try document.setSelection(anchor: 0, head: 5)
        let theme = EditorFrameBuilder.Theme(
            background: 0x102030FF,
            foreground: 0xE0E0E0FF,
            caret: 0x00FF00FF,
            selection: 0x334455CC,
            currentLine: nil,
            lineNumberForeground: 0x8899AAFF,
            lineNumberActiveForeground: 0xCCDDEEFF,
            gutterBackground: 0x111111FF,
            showLineNumbers: true,
            vimPalette: .dracula,
            diagnosticError: 0xAA0000FF,
            diagnosticWarning: 0xBB8800FF,
            diagnosticNote: 0x00AAAAFF,
            foldBackground: nil,
            foldPlaceholder: 0x999999FF,
            foldIndicator: 0x777777FF)
        var input = request(document: document, font: font, theme: theme)
        input.additionalSelectionRanges = [6..<10]
        input.problemUnderlines = [
            RunProblemUnderline(
                lineIndex: 0, columnIndex: 6, length: 4, severity: .warning),
            RunProblemUnderline(
                lineIndex: 1, columnIndex: 0, length: 0, severity: .error),
        ]
        input.easymotionLabels = [
            EasymotionLabelOverlay(characterOffset: 23, label: "z")
        ]
        input.caretShape = .bar
        input.vimMode = .insert
        let result = LiveEditorFrameSource.makeFrame(input)
        let frame = result.frame
        let metrics = EditorFontMetrics.metrics(for: font)
        let advance = Float(metrics.charAdvance)
        let gutterWidth = document.editor.activeLayoutContext.gutterWidth
        let textLeft = 14 + gutterWidth

        let rects = frame.primitives.compactMap {
            primitive -> (x: Float, y: Float, w: Float, h: Float, rgba: UInt32)? in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive
            else { return nil }
            return (x, y, w, h, rgba)
        }
        // Background and fixed-height gutter strip cover the viewport.
        XCTAssertEqual(rects[0].rgba, theme.background)
        XCTAssertEqual(rects[0].x, 0)
        XCTAssertEqual(rects[0].y, 0)
        XCTAssertEqual(rects[0].w, 400, accuracy: 0.001)
        XCTAssertEqual(rects[0].h, 200, accuracy: 0.001)
        XCTAssertEqual(rects[1].rgba, theme.gutterBackground)
        XCTAssertEqual(rects[1].x, 0)
        XCTAssertEqual(rects[1].y, 0)
        XCTAssertEqual(rects[1].w, gutterWidth, accuracy: 0.001)
        XCTAssertEqual(rects[1].h, 200, accuracy: 0.001)

        // Primary selection + additional range + easymotion cell.
        let selectionRects = rects.filter { $0.rgba == theme.selection }
        XCTAssertEqual(selectionRects.count, 3)
        let selectionYs = selectionRects.map { $0.y }
        XCTAssertTrue(selectionYs.contains { abs($0 - 10) < 0.001 })
        let easymotionY = Float(10 + 2 * metrics.lineHeight)
        XCTAssertTrue(selectionYs.contains { abs($0 - easymotionY) < 0.001 })
        XCTAssertTrue(selectionRects.contains {
            abs($0.x - textLeft) < 0.001
                && abs($0.w - advance) < 0.001
                && abs($0.y - easymotionY) < 0.001
        }, "easymotion label paints its cell at the target column")

        // Problem squiggles and gutter markers use theme severity colours;
        // length 0 still paints only the gutter marker.
        let warnings = rects.filter { $0.rgba == theme.diagnosticWarning }
        let errors = rects.filter { $0.rgba == theme.diagnosticError }
        XCTAssertEqual(warnings.count, 5, "4 squiggle segments + line marker")
        XCTAssertEqual(errors.count, 1, "empty-length problem paints only marker")
        XCTAssertTrue(errors.contains {
            abs($0.x - 3) < 0.001 && abs($0.w - 4) < 0.001
                && abs($0.h - Float(metrics.lineHeight - 6)) < 0.001
        })

        // The easymotion label is shaped with real glyphs ("z" replaces "o").
        let zGlyph = try XCTUnwrap(cgGlyph("z", font: font))
        let glyphs = glyphRecords(frame)
        XCTAssertTrue(glyphs.contains { record in
            abs(record.y - (easymotionY + Float(metrics.ascent))) < 0.001
                && record.glyphs.contains { $0.glyphID == UInt32(zGlyph) }
        })

        // Vim insert caret uses the mapped palette colour; bar is the
        // trailing caret primitive at the caret's cell.
        guard case .caret(let caretX, let caretY, let caretH, let caretRGBA) =
            frame.primitives.last
        else { return XCTFail("bar caret must be last in paint order") }
        XCTAssertEqual(caretRGBA, theme.vimPalette.insert)
        XCTAssertEqual(caretX, textLeft + 5 * advance, accuracy: 0.01)
        XCTAssertEqual(caretY, 10, accuracy: 0.01)
        XCTAssertEqual(caretH, Float(metrics.lineHeight), accuracy: 0.01)

        // Hollow-block caret with an explicit override colour.
        var hollow = input
        hollow.additionalSelectionRanges = []
        hollow.problemUnderlines = []
        hollow.easymotionLabels = []
        hollow.caretShape = .hollowBlock
        hollow.caretColor = 0x123456FF
        hollow.vimMode = nil
        let hollowFrame = LiveEditorFrameSource.makeFrame(hollow).frame
        let hollowAvg = hollowFrame.primitives.compactMap {
            primitive -> UInt32? in
            guard case .rect(_, _, _, _, let rgba) = primitive else { return nil }
            return rgba
        }
        XCTAssertEqual(
            hollowAvg.filter { $0 == 0x123456FF }.count, 4,
            "hollow block paints four border rects in the override colour")
        XCTAssertFalse(hollowFrame.primitives.contains {
            if case .caret = $0 { return true }
            return false
        })
    }

    // MARK: - Scroll translation and damage

    func testLiveFrameScrollCoordinatesAndDamageBehavior() throws {
        let font = monoFont(14)
        let text = (0..<60).map { "line \($0) abcdef" }.joined(separator: "\n")
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let line20Start = document.editor.buffer.lineStartChar(20)
        _ = try document.setCursor(at: line20Start)
        let theme = EditorFrameBuilder.Theme(
            background: 0x202020FF, foreground: 0xF0F0F0FF,
            caret: 0xFFFFFFFF, selection: 0x444444AA,
            lineNumberForeground: 0x888888FF,
            lineNumberActiveForeground: 0xFFFFFFFF,
            gutterBackground: 0x181818FF, showLineNumbers: true)
        let metrics = EditorFontMetrics.metrics(for: font)
        let height = metrics.lineHeight * 5
        let scrollY = metrics.lineHeight * 20 + 4.5
        var input = request(
            document: document, font: font, theme: theme,
            viewportSize: CGSize(width: 400, height: height),
            scrollOffset: CGPoint(x: 0, y: scrollY))
        let atZeroX = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(atZeroX.frame.isFullRedraw)
        XCTAssertGreaterThan(atZeroX.visibleRows.lowerBound, 0)

        let gutterWidth = document.editor.activeLayoutContext.gutterWidth
        let textLeft = 14 + gutterWidth
        let baseRuns = glyphRecords(atZeroX.frame)
        let firstRow = atZeroX.visibleRows.lowerBound
        let firstBaseline = 10
            + Float(firstRow) * Float(metrics.lineHeight)
            + Float(metrics.ascent) - Float(scrollY)
        XCTAssertTrue(baseRuns.contains {
            abs($0.y - firstBaseline) < 0.1 && $0.x >= textLeft
        }, "text baseline must be translated into viewport coordinates")
        XCTAssertTrue(baseRuns.contains {
            abs($0.y - firstBaseline) < 0.1 && $0.x < gutterWidth
        }, "gutter numbers stay in the fixed gutter")

        // Background/gutter cover the full viewport height.
        guard case .rect(0, 0, 400, let bgH, _) =
            atZeroX.frame.primitives[0],
            case .rect(0, 0, let gw, let gutterH, _) =
                atZeroX.frame.primitives[1]
        else { return XCTFail("background and gutter rects expected first") }
        XCTAssertEqual(bgH, Float(height), accuracy: 0.001)
        XCTAssertEqual(gw, gutterWidth, accuracy: 0.001)
        XCTAssertEqual(gutterH, Float(height), accuracy: 0.001)

        // Horizontal scroll shifts text-area primitives only; gutter
        // numbers and the gutter strip stay fixed.
        input.scrollOffset.x = 7
        let shifted = LiveEditorFrameSource.makeFrame(input)
        let shiftedRuns = glyphRecords(shifted.frame)
        XCTAssertEqual(shiftedRuns.count, baseRuns.count)
        for run in baseRuns {
            let expectedX = run.x >= textLeft ? run.x - 7 : run.x
            XCTAssertTrue(shiftedRuns.contains {
                abs($0.x - expectedX) < 0.01
                    && abs($0.y - run.y) < 0.01
                    && $0.rgba == run.rgba
                    && $0.glyphs.count == run.glyphs.count
            }, "every glyph run must translate with horizontal scroll")
        }
        guard case .caret(let baseCaretX, _, _, _) =
            atZeroX.frame.primitives.last,
            case .caret(let shiftedCaretX, _, _, _) =
                shifted.frame.primitives.last
        else { return XCTFail("caret expected") }
        XCTAssertEqual(shiftedCaretX, baseCaretX - 7, accuracy: 0.01)
        guard case .rect(0, 0, _, let shiftedGutterH, _) =
            shifted.frame.primitives[1]
        else { return XCTFail("gutter rect expected") }
        XCTAssertEqual(shiftedGutterH, Float(height), accuracy: 0.001)

        // Explicit damage rects pass through untouched; nil/full/empty
        // damage requests are full redraws (KDL1-compatible semantics).
        let damage = DamageRect(x: 0, y: 20, w: 400, h: 18)
        input.damage = .rects([damage])
        let partial = LiveEditorFrameSource.makeFrame(input)
        XCTAssertEqual(partial.frame.damage, [damage])
        XCTAssertFalse(partial.frame.isFullRedraw)
        input.damage = .fullRedraw
        XCTAssertTrue(
            LiveEditorFrameSource.makeFrame(input).frame.isFullRedraw)
        input.damage = nil
        XCTAssertTrue(
            LiveEditorFrameSource.makeFrame(input).frame.isFullRedraw)
        input.damage = .rects([])
        XCTAssertTrue(
            LiveEditorFrameSource.makeFrame(input).frame.isFullRedraw)
        input.damage = nil
    }

    // MARK: - Folds / wrap

    func testLiveFrameFoldAndWrapUseEngineDisplayRows() throws {
        let font = monoFont(14)
        // Closed fold: rows 1..2 fold with the header on line 1, hiding
        // logical line 2.
        let folded = NativeEditorDocument(
            path: "", text: "line0\nline1\nline2\nline3", baseline: .currentText)
        XCTAssertTrue(folded.setFoldRanges([
            foldRange(folded, startRow: 1, endRow: 2)
        ]))
        XCTAssertTrue(folded.applyFoldAction(.close, line: 1))
        let foldResult = LiveEditorFrameSource.makeFrame(
            request(document: folded, font: font))
        XCTAssertEqual(
            folded.editor.lastFrameInfo?.rows.map(\.logicalLine),
            [0, 1, 3])
        XCTAssertEqual(foldResult.visibleRows, 0..<3)
        XCTAssertEqual(foldResult.visibleLogicalLines, 0..<4)
        let foldGlyphs = glyphRecords(foldResult.frame)
        XCTAssertTrue(foldGlyphs.contains { $0.rgba == EditorFrameBuilder.Theme.kestrelNight.foldPlaceholder
            || $0.rgba == EditorFrameBuilder.Theme.kestrelNight.foreground })

        // Soft wrap: one logical line occupies multiple display rows and
        // the engine's display-row window drives the frame.
        let config = EditorConfig(
            wrapEnabled: true, fontSize: 14, showGutter: false)
        let wrapped = NativeEditorDocument(
            path: "", text: "abcdefghij", baseline: .currentText, config: config)
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let width = Float(6) * advance
        var wrapInput = request(
            document: wrapped, font: font,
            viewportSize: CGSize(width: CGFloat(width), height: 200))
        wrapInput.theme = EditorFrameBuilder.Theme.kestrelNight
        let wrapResult = LiveEditorFrameSource.makeFrame(wrapInput)
        XCTAssertGreaterThan(
            wrapped.displayRowCount(widthPoints: width), 1,
            "wrapped text must occupy multiple display rows")
        XCTAssertGreaterThan(
            wrapped.editor.lastFrameInfo?.totalDisplayRows ?? 0, 1)
        XCTAssertGreaterThan(wrapResult.visibleRows.count, 1)
        XCTAssertEqual(wrapResult.visibleLogicalLines, 0..<1)
        XCTAssertTrue(wrapResult.frame.isFullRedraw)
    }

    // MARK: - Empty / preview / nil safety

    func testLiveFrameNilEmptyPreviewAndZeroViewportSafety() throws {
        let font = monoFont(14)
        let theme = EditorFrameBuilder.Theme.kestrelNight
        var input = request(document: nil, font: font, theme: theme)

        // Nil document: truthful viewport background, full redraw.
        let nilResult = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(nilResult.frame.isFullRedraw)
        XCTAssertTrue(nilResult.visibleRows.isEmpty)
        guard case .rect(0, 0, 400, 200, let nilBG) =
            nilResult.frame.primitives.first
        else { return XCTFail("nil document must draw background only") }
        XCTAssertEqual(nilBG, theme.background)
        XCTAssertEqual(nilResult.frame.primitives.count, 1)

        // Empty attached document.
        let empty = NativeEditorDocument(
            path: "", text: "", baseline: .currentText)
        input = request(document: empty, font: font, theme: theme)
        let emptyResult = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(emptyResult.frame.isFullRedraw)
        XCTAssertFalse(emptyResult.frame.primitives.isEmpty)
        guard case .rect(0, 0, 400, 200, let emptyBG) =
            emptyResult.frame.primitives.first
        else { return XCTFail("empty document background expected") }
        XCTAssertEqual(emptyBG, theme.background)

        // Preview-only document renders its bounded excerpt.
        let preview = NativeEditorDocument(
            path: "", text: "preview line\nsecond", baseline: .currentText,
            degradation: .previewOnly, holdsFullText: false)
        XCTAssertTrue(preview.isPreviewOnly)
        input = request(document: preview, font: font, theme: theme)
        let previewResult = LiveEditorFrameSource.makeFrame(input)
        XCTAssertFalse(previewResult.frame.primitives.isEmpty)
        XCTAssertFalse(glyphRecords(previewResult.frame).isEmpty)

        // Zero/negative viewport sanitizes without trapping.
        input.viewportSize = .zero
        let zeroResult = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(zeroResult.frame.isFullRedraw)
        XCTAssertEqual(zeroResult.frame.primitives.count, 1)
        XCTAssertTrue(zeroResult.visibleRows.isEmpty)
    }

    // MARK: - Font / theme / scale invalidation

    func testViewFontThemeAndScaleInvalidateDirectCaches() throws {
        let view = MetalEditorView(text: "let value = 1\nprint(value)")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let renderer = try XCTUnwrap(view.directRenderer)

        func populateAtlas() throws {
            let font = MetalEditorView.ctFont(
                from: MetalEditorView.makeEditorFont())
            let handle = renderer.atlas.fontHandle(
                for: font, scale: max(1, view.contentScaleFactor))
            var chars = Array("A".utf16)
            var glyphs = [CGGlyph](repeating: 0, count: chars.count)
            XCTAssertTrue(
                CTFontGetGlyphsForCharacters(
                    handle.font, &chars, &glyphs, chars.count))
            let glyph = try XCTUnwrap(glyphs.first)
            XCTAssertNotNil(renderer.atlas.entry(glyph: glyph, font: handle))
            XCTAssertGreaterThan(renderer.atlas.cachedGlyphCount, 0)
        }

        try populateAtlas()
        view.preferredPointSize = 23
        XCTAssertEqual(
            renderer.atlas.cachedGlyphCount, 0,
            "font point-size change must invalidate the direct atlas")

        try populateAtlas()
        view.preferredFontFamily = .courier
        XCTAssertEqual(
            renderer.atlas.cachedGlyphCount, 0,
            "font family change must invalidate the direct atlas")

        try populateAtlas()
        view.contentScaleFactor = 3
        view.layoutSubviews()
        XCTAssertEqual(
            renderer.atlas.cachedGlyphCount, 0,
            "display-scale change must invalidate the direct atlas")

        // Theme change repaints with the new background/clear colour.
        view.theme = .kestrelDay
        let themed = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertTrue(themed.frame.isFullRedraw)
        guard case .rect(0, 0, 400, 200, let themedBG) =
            themed.frame.primitives.first
        else { return XCTFail("themed background expected") }
        XCTAssertEqual(themedBG, EditorFrameBuilder.Theme.kestrelDay.background)
        XCTAssertGreaterThanOrEqual(
            themed.frame.primitives.filter {
                if case .rect(_, _, _, _, let rgba) = $0 {
                    return rgba == EditorFrameBuilder.Theme.kestrelDay.background
                }
                return false
            }.count, 1)

        // Partial-damage view frame keeps explicit rects through the
        // adapter and still selects the direct path.
        let damage = DisplayListDamageRect(x: 0, y: 20, w: 400, h: 18)
        let partial = view.makeDirectFrame(
            fullRedraw: false, damage: [damage])
        XCTAssertEqual(
            partial.frame.damage,
            [DamageRect(x: 0, y: 20, w: 400, h: 18)])
        XCTAssertFalse(partial.frame.isFullRedraw)
    }

    // MARK: - View overlay wiring

    func testViewLiveFrameMapsFindProblemsAndColumnSelection() throws {
        let view = MetalEditorView(text: "foo bar foo\nbaz foo")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let theme = EditorFrameBuilder.Theme.kestrelNight
        let advance = Float(view.currentFontMetrics.charAdvance)

        func selectionRects(_ frame: EncodedFrame) -> [(w: Float, h: Float)] {
            frame.primitives.compactMap { primitive in
                guard case .rect(_, _, let w, let h, let rgba) = primitive,
                      rgba == theme.selection else { return nil }
                return (w, h)
            }
        }

        view.findHighlightRanges = [0..<3, 8..<11]
        let findFrame = view.makeDirectFrame(fullRedraw: true, damage: []).frame
        let findRects = selectionRects(findFrame)
        XCTAssertEqual(findRects.count, 2)
        XCTAssertEqual(findRects[0].w, 3 * advance, accuracy: 0.01)
        XCTAssertEqual(findRects[1].w, 3 * advance, accuracy: 0.01)

        view.problemUnderlines = [
            RunProblemUnderline(
                lineIndex: 0, columnIndex: 0, length: 3, severity: .error)
        ]
        let problemFrame = view.makeDirectFrame(
            fullRedraw: true, damage: []).frame
        let errorRects = problemFrame.primitives.filter { primitive in
            guard case .rect(_, _, _, _, let rgba) = primitive else { return false }
            return rgba == theme.diagnosticError
        }
        XCTAssertEqual(errorRects.count, 4, "3 squiggle steps + gutter marker")
        view.problemUnderlines = []
        view.findHighlightRanges = []

        // Column selection owns the visible selection: the linear primary
        // selection is suppressed while the column ranges still paint.
        view.applyCaretSelection(index: 5, anchor: 0)
        let primaryFrame = view.makeDirectFrame(
            fullRedraw: true, damage: []).frame
        XCTAssertEqual(selectionRects(primaryFrame).count, 1)
        view.setColumnSelectionRanges([1..<3])
        let columnFrame = view.makeDirectFrame(
            fullRedraw: true, damage: []).frame
        let columnRects = selectionRects(columnFrame)
        XCTAssertEqual(columnRects.count, 1)
        XCTAssertEqual(columnRects[0].w, 2 * advance, accuracy: 0.01)
    }
}
