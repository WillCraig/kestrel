import CoreText
import KestrelBuffer
import KestrelEditor
import KestrelRender
import KestrelSyntax
import KestrelText
import Metal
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
            theme: theme,
            characterMap: UTF16OffsetMap(document?.text ?? ""))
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

    private func makeLiveDrawable(
        device: MTLDevice, width: Int, height: Int
    ) throws -> LiveFakeMetalDrawable {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height,
            mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        return LiveFakeMetalDrawable(texture: texture, layer: CAMetalLayer())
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

    // Live system-mono primary font resolves CoreText's hidden UI fallback
    // faces (.PingFangUITextSC-Regular / .AppleColorEmojiUI), so CJK glyphs
    // keep alpha ink and emoji render as colored RGBA through the direct
    // renderer end to end.
    func testLiveFrameSystemMonoRendersCJKFallbackAndColorEmoji() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let font = MetalEditorView.ctFont(from: MetalEditorView.makeEditorFont())
        let text = "中😀汉字日本語\nlet x = \"😀中\"\n"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let result = LiveEditorFrameSource.makeFrame(
            request(
                document: document, font: font,
                viewportSize: CGSize(width: 400, height: 300)))
        let glyphs = glyphRecords(result.frame).flatMap(\.glyphs)
        XCTAssertTrue(glyphs.contains {
            $0.faceIdentity?.postScriptName.contains("Emoji") == true
        })
        XCTAssertTrue(glyphs.contains {
            $0.faceIdentity?.postScriptName.contains("PingFang") == true
        })

        let renderer = try XCTUnwrap(MetalEditorRenderer(device: device))
        let scale: CGFloat = 2
        let width = 800
        let height = 600
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height,
            mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let commandBuffer = try XCTUnwrap(
            renderer.commandQueue.makeCommandBuffer())
        let done = expectation(description: "live frame renders")
        commandBuffer.addCompletedHandler { _ in done.fulfill() }
        XCTAssertTrue(
            renderer.encode(
                frame: result.frame, into: target, on: commandBuffer,
                font: font, scale: scale,
                clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)))
        commandBuffer.commit()
        XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 20), .completed)

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            target.getBytes(
                base, bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var brightPixels = 0
        var coloredPixels = 0
        for index in stride(from: 0, to: bytes.count, by: 4) {
            let blue = Int(bytes[index])
            let green = Int(bytes[index + 1])
            let red = Int(bytes[index + 2])
            let maxChannel = max(red, green, blue)
            if maxChannel > 180 { brightPixels += 1 }
            if maxChannel > 100, maxChannel - min(red, green, blue) > 30 {
                coloredPixels += 1
            }
        }
        XCTAssertGreaterThan(brightPixels, 1000, "CJK/ASCII ink must render")
        XCTAssertGreaterThan(
            coloredPixels, 200,
            "emoji fallback must render colored RGBA ink")
        XCTAssertGreaterThanOrEqual(renderer.atlas.coveragePageCount, 1)
        XCTAssertGreaterThanOrEqual(renderer.atlas.colorPageCount, 1)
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
        let context = document.editor.activeLayoutContext
        let advance = context.charAdvance
        let lineHeight = context.lineHeight
        let ascent = context.ascent
        let gutterWidth = context.gutterWidth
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
        let easymotionY = 10 + 2 * lineHeight
        XCTAssertTrue(selectionYs.contains { abs($0 - easymotionY) < 0.001 })
        XCTAssertTrue(selectionRects.contains {
            abs($0.x - textLeft) < 0.001
                && abs($0.w - advance) < 0.001
                && abs($0.y - easymotionY) < 0.001
        }, "easymotion label paints its cell at the target column")

        // Problem squiggles and gutter markers use theme severity colours;
        // length 0 still paints only the gutter marker. Squiggles anchor at
        // gutter-offset textLeft (intended engine fix; the legacy builder
        // used contentInsetLeft only and drifted under the gutter).
        let warnings = rects.filter { $0.rgba == theme.diagnosticWarning }
        let errors = rects.filter { $0.rgba == theme.diagnosticError }
        XCTAssertEqual(warnings.count, 5, "4 squiggle segments + line marker")
        XCTAssertEqual(errors.count, 1, "empty-length problem paints only marker")
        XCTAssertTrue(errors.contains {
            abs($0.x - 3) < 0.001 && abs($0.w - 4) < 0.001
                && abs($0.h - (lineHeight - 6)) < 0.001
        })
        let warningSquiggles = warnings
            .filter { $0.x > 3 && abs($0.w - (advance + 0.5)) < 0.001 }
            .sorted { $0.x < $1.x }
        XCTAssertEqual(warningSquiggles.count, 4)
        for (step, rect) in warningSquiggles.enumerated() {
            XCTAssertEqual(
                rect.x, textLeft + Float(6 + step) * advance, accuracy: 0.01,
                "squiggle step \(step) aligns under gutter-offset text")
            XCTAssertEqual(
                rect.y, 10 + ascent + 2 + (step % 2 == 0 ? 0 : 1.5),
                accuracy: 0.01)
        }

        // The easymotion label is shaped with real glyphs ("z" replaces "o").
        let zGlyph = try XCTUnwrap(cgGlyph("z", font: font))
        let glyphs = glyphRecords(frame)
        XCTAssertTrue(glyphs.contains { record in
            abs(record.y - (easymotionY + ascent)) < 0.001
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
        XCTAssertEqual(caretH, lineHeight, accuracy: 0.01)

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
        let engineMetrics = CoreTextMonospaceShaper().fontMetrics(font)
        let lineHeight = CGFloat(engineMetrics.lineHeight)
        let height = lineHeight * 5
        let scrollY = lineHeight * 20 + 4.5
        var input = request(
            document: document, font: font, theme: theme,
            viewportSize: CGSize(width: 400, height: height),
            scrollOffset: CGPoint(x: 0, y: scrollY))
        let atZeroX = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(atZeroX.frame.isFullRedraw)
        XCTAssertGreaterThan(atZeroX.visibleRows.lowerBound, 0)

        let context = document.editor.activeLayoutContext
        XCTAssertEqual(context.lineHeight, engineMetrics.lineHeight, accuracy: 0.001)
        let gutterWidth = context.gutterWidth
        let textLeft = 14 + gutterWidth
        let baseRuns = glyphRecords(atZeroX.frame)
        let firstRow = atZeroX.visibleRows.lowerBound
        let firstBaseline = 10
            + Float(firstRow) * context.lineHeight
            + context.ascent - Float(scrollY)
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
        XCTAssertEqual(partial.damage, .rects([damage]))
        input.damage = .fullRedraw
        let full = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(full.frame.isFullRedraw)
        XCTAssertEqual(full.damage, .fullRedraw)
        input.damage = nil
        XCTAssertTrue(
            LiveEditorFrameSource.makeFrame(input).frame.isFullRedraw)
        input.damage = .rects([])
        let empty = LiveEditorFrameSource.makeFrame(input)
        XCTAssertTrue(empty.frame.isFullRedraw)
        XCTAssertEqual(empty.damage, .fullRedraw)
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
        let carets = columnFrame.primitives.compactMap {
            primitive -> (Float, Float)? in
            guard case .caret(let x, let y, _, _) = primitive else { return nil }
            return (x, y)
        }
        XCTAssertEqual(
            carets.count, 1,
            "column selection suppresses live selections but keeps the caret")
        XCTAssertEqual(carets[0].0, 14 + 5 * advance, accuracy: 0.01)
        XCTAssertEqual(carets[0].1, 10, accuracy: 0.01)
    }

    // MARK: - B1: horizontal scroll content canvas

    func testLiveFrameHorizontalScrollKeepsRightStripContent() throws {
        let font = monoFont(14)
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let text = String(repeating: "abcdefghij", count: 20)
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let viewportWidth: CGFloat = 120
        let viewportHeight: CGFloat = 120
        let scrollColumns = 30
        let scrollX = CGFloat(Float(scrollColumns) * advance + 2)
        XCTAssertGreaterThan(scrollX, viewportWidth / 2)
        XCTAssertGreaterThan(scrollX, CGFloat(advance))
        let theme = EditorFrameBuilder.Theme.kestrelNight
        var input = LiveEditorFrameRequest(
            document: document,
            viewportSize: CGSize(width: viewportWidth, height: viewportHeight),
            scrollOffset: CGPoint(x: scrollX, y: 0),
            font: font,
            theme: theme,
            characterMap: UTF16OffsetMap(text))
        let selectionRange = (scrollColumns + 2)..<(scrollColumns + 6)
        input.additionalSelectionRanges = [selectionRange]
        input.problemUnderlines = [
            RunProblemUnderline(
                lineIndex: 0, columnIndex: scrollColumns + 3,
                length: 2, severity: .error)
        ]
        input.easymotionLabels = [
            EasymotionLabelOverlay(characterOffset: scrollColumns + 8, label: "z")
        ]
        let result = LiveEditorFrameSource.makeFrame(input)
        let context = document.editor.activeLayoutContext
        XCTAssertEqual(context.charAdvance, advance, accuracy: 0.001)
        let textLeft = 14 + context.gutterWidth
        let scroll = Float(scrollX)
        let baseline = 10 + context.ascent

        // A glyph from well past the old unscrolled clip boundary must
        // still be emitted and land inside the scrolled viewport.
        let probeColumn = scrollColumns + 6
        let expectedProbeX =
            textLeft + Float(probeColumn) * advance - scroll
        XCTAssertGreaterThan(expectedProbeX, textLeft)
        XCTAssertLessThan(expectedProbeX, Float(viewportWidth))
        let runs = glyphRecords(result.frame)
        let points = runs.flatMap { run in
            run.glyphs.map {
                (x: run.x + $0.dx, y: run.y, rgba: run.rgba, id: $0.glyphID)
            }
        }
        XCTAssertTrue(points.contains {
            abs($0.x - expectedProbeX) < 0.1
                && abs($0.y - baseline) < 0.1
                && $0.rgba == theme.foreground
        }, "right-of-clip glyphs must survive horizontal scrolling")
        let maxX = points.map(\.x).max() ?? -.infinity
        XCTAssertGreaterThanOrEqual(
            maxX, Float(viewportWidth) - 2 * advance,
            "content canvas must reach the right viewport edge")

        // Selection range at columns 32..<36 is positioned/scaled in
        // content coordinates then translated into the viewport.
        let selectionRects = result.frame.primitives.compactMap {
            primitive -> (x: Float, y: Float, w: Float, h: Float, rgba: UInt32)? in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive
            else { return nil }
            return (x, y, w, h, rgba)
        }.filter { $0.rgba == theme.selection }
        let expectedSelectionX =
            textLeft + Float(selectionRange.lowerBound) * advance - scroll
        let selectionRect = try XCTUnwrap(selectionRects.first {
            abs($0.w - 4 * advance) < 0.01
        })
        XCTAssertEqual(selectionRect.x, expectedSelectionX, accuracy: 0.01)
        XCTAssertEqual(selectionRect.y, 10, accuracy: 0.01)

        // Easymotion cell and shaped label glyph are also inside the
        // scrolled viewport.
        let expectedEasymotionX =
            textLeft + Float(scrollColumns + 8) * advance + 0 - scroll
        XCTAssertTrue(selectionRects.contains {
            abs($0.x - expectedEasymotionX) < 0.01
                && abs($0.w - advance) < 0.01
        }, "easymotion cell must translate into the scrolled viewport")
        let zGlyph = try XCTUnwrap(cgGlyph("z", font: font))
        XCTAssertTrue(points.contains {
            $0.id == UInt32(zGlyph) && abs($0.x - expectedEasymotionX) < 0.1
        })

        // Problem squiggle also lands inside the viewport at its column.
        let errorRects = result.frame.primitives.compactMap {
            primitive -> (x: Float, y: Float, w: Float, h: Float)? in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive,
                  rgba == theme.diagnosticError, abs(h - 1.6) < 0.01
            else { return nil }
            return (x, y, w, h)
        }
        let expectedSquiggleX =
            textLeft + Float(scrollColumns + 3) * advance - scroll
        XCTAssertEqual(
            errorRects.map(\.x).min() ?? -1, expectedSquiggleX, accuracy: 0.01)
        XCTAssertLessThan(
            expectedSquiggleX + 2 * advance, Float(viewportWidth))
    }

    // MARK: - Non-ASCII overlay + syntax span mapping

    func testLiveFrameMapsNonASCIIOverlaysAndSyntaxSpans() throws {
        let font = monoFont(14)
        let text = "😀e\u{301}中\r\nक्a"
        let characters = Array(text)
        XCTAssertEqual(characters.count, 6)
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let colorEmoji: UInt32 = 0xAA0000FF
        let colorCombining: UInt32 = 0x00AA00FF
        let colorDevanagari: UInt32 = 0x0000AAFF
        let colorASCII: UInt32 = 0xAA00AAFF
        let theme = EditorFrameBuilder.Theme.kestrelNight
        var input = request(document: document, font: font, theme: theme)
        input.syntaxSpans = [
            SyntaxHighlightSpan(range: 0..<1, rgba: colorEmoji),
            SyntaxHighlightSpan(range: 1..<2, rgba: colorCombining),
            SyntaxHighlightSpan(range: 4..<5, rgba: colorDevanagari),
            SyntaxHighlightSpan(range: 5..<6, rgba: colorASCII),
        ]
        // Character ranges: combining cluster, CRLF cluster, Devanagari
        // conjunct, plus an easymotion label over 中 (Character 2).
        input.additionalSelectionRanges = [1..<2, 3..<4, 4..<5]
        input.easymotionLabels = [
            EasymotionLabelOverlay(characterOffset: 2, label: "z")
        ]
        let result = LiveEditorFrameSource.makeFrame(input)
        let runs = glyphRecords(result.frame)
        let colors = Set(runs.map(\.rgba))
        XCTAssertTrue(colors.contains(colorEmoji))
        XCTAssertTrue(colors.contains(colorCombining))
        XCTAssertTrue(colors.contains(colorDevanagari))
        XCTAssertTrue(colors.contains(colorASCII))
        let context = document.editor.activeLayoutContext
        let selectionRects = result.frame.primitives.compactMap {
            primitive -> (x: Float, y: Float, w: Float, h: Float)? in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive,
                  rgba == theme.selection
            else { return nil }
            return (x, y, w, h)
        }
        XCTAssertEqual(
            selectionRects.count, 4,
            "combining, Devanagari, CRLF cell, and easymotion cell")
        XCTAssertTrue(selectionRects.contains {
            abs($0.y - 10) < 0.01
        })
        XCTAssertTrue(selectionRects.contains {
            abs($0.y - (10 + context.lineHeight)) < 0.01
        })
        let zGlyph = try XCTUnwrap(cgGlyph("z", font: font))
        XCTAssertTrue(runs.flatMap(\.glyphs).contains {
            $0.glyphID == UInt32(zGlyph)
        }, "easymotion label over CJK cluster must shape a real glyph")

        // Syntax spans supplied by the live highlighter provider path map
        // the same way.
        let providerColor: UInt32 = 0x11AA22FF
        var providerInput = input
        providerInput.syntaxSpans = []
        providerInput.syntaxSpansProvider = { range in
            XCTAssertEqual(range, 0..<2)
            return [SyntaxHighlightSpan(range: 1..<2, rgba: providerColor)]
        }
        let providerFrame = LiveEditorFrameSource.makeFrame(providerInput).frame
        XCTAssertTrue(glyphRecords(providerFrame).contains {
            $0.rgba == providerColor
        })
    }

    // MARK: - M3: fold hidden selection geometry

    func testLiveFrameFoldHiddenSelectionCoversFullViewportWithGutter() throws {
        let font = monoFont(14)
        let document = NativeEditorDocument(
            path: "", text: "header\nhidden1\nhidden2\ntail",
            baseline: .currentText)
        XCTAssertTrue(document.setFoldRanges([
            foldRange(document, startRow: 1, endRow: 2)
        ]))
        XCTAssertTrue(document.applyFoldAction(.close, line: 1))
        let buffer = document.editor.buffer
        // A linear selection from the closed header through the hidden body
        // to the next visible line; endpoints stay on visible lines so the
        // engine's selection snapping does not collapse it.
        _ = try document.setSelection(
            anchor: buffer.lineStartChar(1), head: buffer.lineStartChar(3))
        let theme = EditorFrameBuilder.Theme.draculaColorful
        let result = LiveEditorFrameSource.makeFrame(
            request(document: document, font: font, theme: theme))
        let context = document.editor.activeLayoutContext
        XCTAssertGreaterThan(context.gutterWidth, 0)
        XCTAssertEqual(
            document.editor.lastFrameInfo?.rows.map(\.logicalLine), [0, 1, 3])
        let selectionRects = result.frame.primitives.compactMap {
            primitive -> (x: Float, y: Float, w: Float, h: Float)? in
            guard case .rect(let x, let y, let w, let h, let rgba) = primitive,
                  rgba == theme.selection
            else { return nil }
            return (x, y, w, h)
        }
        let headerRect = try XCTUnwrap(selectionRects.first {
            abs($0.y - (10 + context.lineHeight)) < 0.01
        })
        XCTAssertEqual(
            headerRect.x, 0, accuracy: 0.001,
            "legacy shell paints hidden-fold selection across gutter/inset")
        XCTAssertEqual(headerRect.w, 400, accuracy: 0.001)
        XCTAssertEqual(headerRect.h, context.lineHeight, accuracy: 0.001)
    }

    // MARK: - M1: engine CoreText metrics with leading fonts

    func testLiveFrameUsesEngineMetricsForLeadingFont() throws {
        let font = try leadingFont()
        let leading = CTFontGetLeading(font)
        XCTAssertGreaterThan(leading, 0.01)
        let shellMetrics = EditorFontMetrics.metrics(for: font)
        let engineMetrics = CoreTextMonospaceShaper().fontMetrics(font)
        let engineAdvance = CoreTextMonospaceShaper().charAdvance(for: font)
        XCTAssertGreaterThan(
            shellMetrics.lineHeight, CGFloat(engineMetrics.lineHeight),
            "shell metrics include leading; engine FontMetrics is ascent+descent")

        let text = (0..<30).map { "row \($0) text" }.joined(separator: "\n")
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let lineHeight = CGFloat(engineMetrics.lineHeight)
        let scrollY = lineHeight * 10 + 3
        let result = LiveEditorFrameSource.makeFrame(
            LiveEditorFrameRequest(
                document: document,
                viewportSize: CGSize(width: 400, height: lineHeight * 4),
                scrollOffset: CGPoint(x: 0, y: scrollY),
                font: font,
                theme: .kestrelNight,
                characterMap: UTF16OffsetMap(text)))
        let context = document.editor.activeLayoutContext
        XCTAssertTrue(context.isCoreText)
        XCTAssertEqual(
            context.lineHeight, engineMetrics.lineHeight, accuracy: 0.001)
        XCTAssertEqual(context.charAdvance, engineAdvance, accuracy: 0.001)
        let theme = EditorFrameBuilder.Theme.kestrelNight
        let rows = glyphRecords(result.frame).filter {
            $0.rgba == theme.foreground
        }
        let baselines = Array(Set(rows.map {
            ($0.y * 100).rounded() / 100
        })).sorted()
        XCTAssertGreaterThanOrEqual(baselines.count, 2)
        for pair in zip(baselines, baselines.dropFirst()) {
            XCTAssertEqual(
                pair.1 - pair.0, engineMetrics.lineHeight, accuracy: 0.05,
                "translated row pitch must follow engine lineHeight")
        }
        let firstRow = result.visibleRows.lowerBound
        let expectedFirstBaseline =
            10 + Float(firstRow) * engineMetrics.lineHeight
                + engineMetrics.ascent - Float(scrollY)
        XCTAssertTrue(baselines.contains {
            abs($0 - expectedFirstBaseline) < 0.1
        }, "first visible baseline must use engine ascent/lineHeight")
        XCTAssertLessThan(
            engineMetrics.lineHeight, Float(shellMetrics.lineHeight) - 0.01)
    }

    // MARK: - M2: dropped direct frames retry

    func testViewRetriesDroppedDirectFrameWithFullRedraw() throws {
        let view = MetalEditorView(text: "retry me")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let renderer = try XCTUnwrap(view.directRenderer)
        let scale = max(1, view.displayScale)
        let drawable = try makeLiveDrawable(
            device: renderer.device,
            width: max(1, Int(400 * scale)),
            height: max(1, Int(200 * scale)))
        XCTAssertTrue(view.needsFrame)
        XCTAssertTrue(view.fullRedrawPending)

        // First attempt fails inside the renderer (blit failure); the view
        // must preserve pending redraw state and retry on the next tick.
        renderer.simulateBlitEncoderFailureForTesting = true
        XCTAssertFalse(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertFalse(renderer.lastRenderPresented)
        XCTAssertTrue(view.needsFrame)
        XCTAssertTrue(view.fullRedrawPending)
        XCTAssertFalse(view.didRenderFirstFrame)

        renderer.simulateBlitEncoderFailureForTesting = false
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(renderer.lastRenderPresented)
        XCTAssertFalse(view.needsFrame)
        XCTAssertFalse(view.fullRedrawPending)
        XCTAssertTrue(view.pendingDamage.isEmpty)
        XCTAssertTrue(view.didRenderFirstFrame)

        // A dropped partial frame must never skip or replay stale damage:
        // the next tick retries as a full redraw, and the renderer clears
        // its retained backing (never scissors a recovery frame).
        let rect = DisplayListDamageRect(x: 0, y: 20, w: 400, h: 18)
        view.requestRedraw(.damage([rect]))
        XCTAssertTrue(view.needsFrame)
        XCTAssertEqual(view.pendingDamage.count, 1)
        renderer.simulateBlitEncoderFailureForTesting = true
        XCTAssertFalse(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(view.needsFrame)
        XCTAssertTrue(view.fullRedrawPending,
                      "dropped frame must escalate the next attempt to full redraw")
        XCTAssertTrue(view.pendingDamage.isEmpty)
        renderer.simulateBlitEncoderFailureForTesting = false
        var presented = false
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && !presented {
            presented = view.renderNextFrameForTesting(drawable: drawable)
            if !presented {
                XCTAssertTrue(
                    view.needsFrame,
                    "a dropped/backpressured frame must stay pending")
                XCTAssertTrue(view.fullRedrawPending)
                XCTAssertTrue(view.pendingDamage.isEmpty)
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        XCTAssertTrue(presented, "retried frame must present")
        XCTAssertTrue(renderer.didUseFullRedrawLastFrame,
                      "retry after a dropped frame must be a full redraw")
        XCTAssertEqual(renderer.lastFrameDamage, .fullRedraw)
        XCTAssertFalse(view.needsFrame)
        XCTAssertFalse(view.fullRedrawPending)
        XCTAssertTrue(view.pendingDamage.isEmpty)
    }

    // MARK: - Engine damage adoption

    // Typing one character damages only the edited row band.
    func testTypingCharacterDamagesOnlyAffectedRows() throws {
        let text = "let a = 1\nlet b = 2\nlet c = 3\nlet d = 4"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        let renderer = try XCTUnwrap(view.directRenderer)
        let scale = max(1, view.displayScale)
        let drawable = try makeLiveDrawable(
            device: renderer.device,
            width: max(1, Int(400 * scale)),
            height: max(1, Int(240 * scale)))
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))

        // Put the caret mid-way through logical line 2 and consume the
        // caret-move frame so only the edit's damage is inspected.
        let caret = 24 // "let b = 2": line 2 starts at 20, column 4.
        view.applyCaretSelection(index: caret, anchor: nil)
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(view.pendingDamage.isEmpty)
        XCTAssertFalse(view.fullRedrawPending)

        view.performEdit(range: caret..<caret, insertion: "x")
        XCTAssertFalse(view.fullRedrawPending,
                       "single-line typing must not request a full redraw")
        let geometry = view.geometry
        XCTAssertEqual(view.pendingDamage.count, 1)
        let rect = view.pendingDamage[0]
        XCTAssertEqual(CGFloat(rect.x), 0, accuracy: 0.01)
        XCTAssertEqual(
            CGFloat(rect.y),
            geometry.contentInsetTop + 2 * geometry.lineHeight,
            accuracy: 0.6)
        XCTAssertEqual(CGFloat(rect.w), 400, accuracy: 0.01)
        XCTAssertEqual(CGFloat(rect.h), geometry.lineHeight, accuracy: 0.6)
        XCTAssertLessThan(CGFloat(rect.h), view.bounds.height)
    }

    // Wrapped lines and folded layouts damage exact visual display rows.
    func testWrappedAndFoldedEditsDamageVisualRows() throws {
        // Wrapped line 0 (multiple visual rows) followed by flat lines.
        let config = EditorConfig(
            wrapEnabled: true, fontSize: 14, showGutter: false)
        let wrappedText = "abcdefghijklmnopqrst\nsecond\nthird"
        let document = NativeEditorDocument(
            path: "", text: wrappedText, baseline: .currentText, config: config)
        let view = MetalEditorView(document: document)
        view.preferredPointSize = 14
        let advance = view.geometry.charAdvance
        let columns = 6
        view.frame = CGRect(
            x: 0, y: 0, width: ceil(advance * CGFloat(columns)) + advance * 0.1,
            height: 240)
        let renderer = try XCTUnwrap(view.directRenderer)
        let scale = max(1, view.displayScale)
        let drawable = try makeLiveDrawable(
            device: renderer.device,
            width: max(1, Int(view.bounds.width * scale)),
            height: max(1, Int(view.bounds.height * scale)))
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))

        let width = Float(view.bounds.width)
        let totalRows = document.editor.displayRowCount(widthPoints: width)
        let line0Rows = (0..<totalRows).filter {
            document.editor.logicalLineForDisplayRow($0, widthPoints: width) == 0
        }
        XCTAssertGreaterThanOrEqual(line0Rows.count, 2,
                                    "line 0 must wrap across visual rows")
        XCTAssertEqual(Array(line0Rows), Array(0..<line0Rows.count))

        view.applyCaretSelection(index: 1, anchor: nil)
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(view.pendingDamage.isEmpty)

        view.performEdit(range: 1..<2, insertion: "Z")
        XCTAssertFalse(view.fullRedrawPending)
        let geometry = view.geometry
        XCTAssertEqual(view.pendingDamage.count, 1)
        let wrapRect = view.pendingDamage[0]
        XCTAssertEqual(
            CGFloat(wrapRect.y), geometry.contentInsetTop, accuracy: 0.6)
        XCTAssertEqual(
            CGFloat(wrapRect.h),
            CGFloat(line0Rows.count) * geometry.lineHeight,
            accuracy: 0.6)
        XCTAssertEqual(CGFloat(wrapRect.x), 0, accuracy: 0.01)
        XCTAssertEqual(CGFloat(wrapRect.w), view.bounds.width, accuracy: 0.01)

        // Folded Java file: a closed method fold hides its body; the line
        // after the fold occupies visual row 2 (not logical row 5).
        let javaText = """
        class A {
            void f() {
                int x = 1;
                int y = 2;
            }
            int z = 3;
        }
        """
        let foldDoc = NativeEditorDocument(
            path: "Test.java", text: javaText, baseline: .currentText)
        let foldView = MetalEditorView(document: foldDoc)
        foldView.highlightFilename = "Test.java"
        foldView.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        _ = foldView.syncFoldsForCurrentText()
        let methodFold = try XCTUnwrap(
            foldDoc.foldRanges.first { $0.startRow == 1 && $0.endRow >= 4 })
        XCTAssertTrue(foldView.applyFoldActionInView("close", line: 1))
        let foldedRowCount = foldDoc.displayRowCount(widthPoints: 400)
        XCTAssertLessThan(
            foldedRowCount, foldDoc.editor.buffer.lineCount,
            "closed fold must hide lines")
        let targetLine = methodFold.endRow + 1
        let foldedRow = try XCTUnwrap(
            (0..<foldedRowCount).first {
                foldDoc.editor.logicalLineForDisplayRow($0, widthPoints: 400)
                    == targetLine
            },
            "target line after the fold must be visible")
        let foldRenderer = try XCTUnwrap(foldView.directRenderer)
        let foldDrawable = try makeLiveDrawable(
            device: foldRenderer.device,
            width: max(1, Int(400 * max(1, foldView.displayScale))),
            height: max(1, Int(240 * max(1, foldView.displayScale))))
        XCTAssertTrue(foldView.renderNextFrameForTesting(drawable: foldDrawable))

        let targetStart = Int(foldDoc.editor.buffer.lineStartChar(targetLine))
        let column = 8
        foldView.applyCaretSelection(index: targetStart + column, anchor: nil)
        XCTAssertTrue(foldView.renderNextFrameForTesting(drawable: foldDrawable))
        XCTAssertTrue(foldView.pendingDamage.isEmpty)

        foldView.performEdit(
            range: (targetStart + column)..<(targetStart + column + 1),
            insertion: "4")
        XCTAssertFalse(foldView.fullRedrawPending)
        let foldGeometry = foldView.geometry
        XCTAssertEqual(foldView.pendingDamage.count, 1)
        let foldRect = foldView.pendingDamage[0]
        XCTAssertEqual(
            CGFloat(foldRect.y),
            foldGeometry.contentInsetTop
                + CGFloat(foldedRow) * foldGeometry.lineHeight,
            accuracy: 0.6)
        XCTAssertEqual(
            CGFloat(foldRect.h), foldGeometry.lineHeight, accuracy: 0.6)

        // Consume the partial frame, then edit a hidden line inside the
        // closed fold: the fold reveals (structural change) -> full redraw.
        XCTAssertTrue(foldView.renderNextFrameForTesting(drawable: foldDrawable))
        let hiddenLine = methodFold.startRow + 1
        let hiddenStart = Int(foldDoc.editor.buffer.lineStartChar(hiddenLine))
        foldView.performEdit(
            range: hiddenStart..<(hiddenStart + 1), insertion: "I")
        XCTAssertTrue(foldView.fullRedrawPending,
                      "editing inside a closed fold changes fold structure")
    }

    // MARK: - Vim caret/current-line/selection damage

    private func damageCoversRow(
        _ view: MetalEditorView, y: CGFloat, height: CGFloat
    ) -> Bool {
        let center = CGPoint(
            x: view.bounds.width / 2,
            y: y + height / 2)
        return view.pendingDamage.contains { rect in
            let box = CGRect(
                x: CGFloat(rect.x), y: CGFloat(rect.y),
                width: CGFloat(rect.w), height: CGFloat(rect.h))
            return box.contains(center)
        }
    }

    // Moving in Vim mutates the shared Editor selection before the view
    // applies the snapshot. Both the old and new caret rows (current-line
    // background + active gutter line number) must be damaged, otherwise
    // every visited row keeps a stale highlight band.
    func testVimMotionDamagesOldAndNewCaretRows() throws {
        let document = NativeEditorDocument(
            path: "", text: "alpha\nbeta\ngamma", baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        view.vimEnabled = true
        let renderer = try XCTUnwrap(view.directRenderer)
        let scale = max(1, view.displayScale)
        let drawable = try makeLiveDrawable(
            device: renderer.device,
            width: max(1, Int(400 * scale)),
            height: max(1, Int(240 * scale)))
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(view.pendingDamage.isEmpty)

        let geometry = view.geometry
        let oldRow = geometry.contentInsetTop
        _ = view.feedVimKey(.char("j"))
        XCTAssertEqual(view.caretCharIndex, 6)
        XCTAssertFalse(view.fullRedrawPending,
                       "Vim motion should use partial damage")
        XCTAssertTrue(
            damageCoversRow(view, y: oldRow, height: geometry.lineHeight),
            "previous caret row must be damaged so its current-line/gutter highlight clears")
        XCTAssertTrue(
            damageCoversRow(
                view, y: geometry.contentInsetTop + geometry.lineHeight,
                height: geometry.lineHeight),
            "new caret row must be damaged so its current-line/gutter highlight paints")
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(view.pendingDamage.isEmpty)
    }

    // A direct caret move clears Vim-owned overlay ranges (visual/block
    // selections, yank flash); the cleared rows must be damaged too.
    func testCaretMoveDamagesClearedVimOverlayRows() throws {
        let view = MetalEditorView(text: "alpha\nbeta\ngamma")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        let renderer = try XCTUnwrap(view.directRenderer)
        let scale = max(1, view.displayScale)
        let drawable = try makeLiveDrawable(
            device: renderer.device,
            width: max(1, Int(400 * scale)),
            height: max(1, Int(240 * scale)))
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        XCTAssertTrue(view.pendingDamage.isEmpty)

        let geometry = view.geometry
        view.vimAdditionalSelectionRanges = [6..<10]
        view.vimYankFlashRanges = [11..<16]
        view.applyCaretSelection(index: 0, anchor: nil)
        XCTAssertNil(view.vimAdditionalSelectionRanges)
        XCTAssertNil(view.vimYankFlashRanges)
        XCTAssertFalse(view.fullRedrawPending)
        XCTAssertTrue(
            damageCoversRow(
                view, y: geometry.contentInsetTop + geometry.lineHeight,
                height: geometry.lineHeight),
            "old visual/block selection row must be repainted")
        XCTAssertTrue(
            damageCoversRow(
                view, y: geometry.contentInsetTop + 2 * geometry.lineHeight,
                height: geometry.lineHeight),
            "old yank-flash row must be repainted")
    }

    // A Vim motion after a yank clears the flash without a full redraw, so
    // the flashed row must be part of the partial damage.
    func testVimMotionAfterYankDamagesFlashRow() throws {
        let document = NativeEditorDocument(
            path: "", text: "hello world", baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        view.vimEnabled = true
        let renderer = try XCTUnwrap(view.directRenderer)
        let scale = max(1, view.displayScale)
        let drawable = try makeLiveDrawable(
            device: renderer.device,
            width: max(1, Int(400 * scale)),
            height: max(1, Int(240 * scale)))
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))
        for key in ["y", "i", "w"] {
            _ = view.feedVimKey(.char(Character(key)))
        }
        XCTAssertEqual(view.vimYankFlashRanges, [0..<5])
        XCTAssertTrue(view.renderNextFrameForTesting(drawable: drawable))

        let geometry = view.geometry
        _ = view.feedVimKey(.char("l"))
        XCTAssertNil(view.vimYankFlashRanges)
        XCTAssertFalse(view.fullRedrawPending)
        XCTAssertTrue(
            damageCoversRow(
                view, y: geometry.contentInsetTop, height: geometry.lineHeight),
            "cleared yank-flash row must be repainted by the motion")
    }

    // Disabling Vim must clear transient Vim painting (block/hollow caret,
    // flash, labels) with a full repaint instead of leaving stale pixels.
    func testDisablingVimClearsTransientPaintState() {
        let view = MetalEditorView(text: "alpha\nbeta")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        view.vimEnabled = true
        view.vimAdditionalSelectionRanges = [0..<5]
        view.vimYankFlashRanges = [6..<10]
        view.vimEasymotionLabels = [
            EasymotionLabelOverlay(characterOffset: 0, label: "z")
        ]
        view.vimEnabled = false
        XCTAssertNil(view.vimAdditionalSelectionRanges)
        XCTAssertNil(view.vimYankFlashRanges)
        XCTAssertNil(view.vimEasymotionLabels)
        XCTAssertEqual(view.vimCaretShape, .bar)
        XCTAssertTrue(view.fullRedrawPending)
    }

    // Theme, font size, wrap toggle, resize and composition force full redraw
    // even when only partial damage was requested.
    func testStructuralChangesForceFullRedraw() {
        let config = EditorConfig(
            wrapEnabled: true, fontSize: 14, showGutter: false)
        let document = NativeEditorDocument(
            path: "", text: "one two three four\nsecond\nthird",
            baseline: .currentText, config: config)
        let view = MetalEditorView(document: document)
        view.preferredPointSize = 14
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
        let partial = [DisplayListDamageRect(x: 0, y: 10, w: 100, h: 20)]

        func partialIsFull() -> Bool {
            view.makeDirectFrame(fullRedraw: false, damage: partial).frame.isFullRedraw
        }
        XCTAssertTrue(view.makeDirectFrame(fullRedraw: true, damage: []).frame.isFullRedraw)
        XCTAssertFalse(partialIsFull(), "unchanged structure keeps partial damage")

        view.theme = .kestrelDay
        XCTAssertTrue(view.fullRedrawPending)
        XCTAssertTrue(partialIsFull(), "theme change must force full redraw")

        view.preferredPointSize = 20
        XCTAssertTrue(view.fullRedrawPending)
        XCTAssertTrue(partialIsFull(), "font size change must force full redraw")

        view.document?.editor.setWrapEnabled(false)
        XCTAssertTrue(partialIsFull(), "wrap toggle must force full redraw")

        view.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        XCTAssertTrue(partialIsFull(), "resize must force full redraw")

        view.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertTrue(partialIsFull(), "composition change must force full redraw")
        view.cancelMarkedText()
    }

    // MARK: - Actual display-link drawable

    func testHostedViewDisplayLinkPresentsDirectFrame() throws {
        let view = MetalEditorView(text: "display link direct frame")
        let window = UIWindow(
            frame: CGRect(x: 0, y: 0, width: 400, height: 240))
        view.frame = window.bounds
        window.addSubview(view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            view.removeFromSuperview()
        }
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if view.didRenderFirstFrame,
               view.directRenderer?.lastRenderPresented == true
            {
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertGreaterThan(view.liveDirectFrameBuilds, 0)
        XCTAssertTrue(
            view.didRenderFirstFrame,
            "display link must present the first live direct frame")
        XCTAssertEqual(view.directRenderer?.lastRenderPresented, true)
        XCTAssertFalse(view.needsFrame)
    }
}

private final class LiveFakeMetalDrawable: NSObject, CAMetalDrawable {
    let texture: MTLTexture
    let layer: CAMetalLayer
    var presentedCount = 0
    var presentedTime: CFTimeInterval = 0
    var drawableID: Int = 0

    init(texture: MTLTexture, layer: CAMetalLayer) {
        self.texture = texture
        self.layer = layer
    }

    func present() { presentedCount += 1 }
    func present(at presentationTime: CFTimeInterval) { presentedCount += 1 }
    func present(afterMinimumDuration duration: CFTimeInterval) {
        presentedCount += 1
    }
    func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) {}

    @objc(addPresentScheduledHandler:)
    func addPresentScheduledHandler(_ handler: Any) {
        let block = unsafeBitCast(
            handler as AnyObject,
            to: (@convention(block) () -> Void).self)
        block()
    }
}
