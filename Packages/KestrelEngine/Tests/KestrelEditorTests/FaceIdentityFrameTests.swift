import CoreText
import KestrelBuffer
import KestrelRender
import KestrelSyntax
import KestrelText
import XCTest

@testable import KestrelEditor

/// U0-FaceIdentity direct-frame contract (architecture §4.4 / §6.1–6.2;
/// UIKit cutover plan §2.7 item 3 / §7 blocker 1). Legacy/default and
/// primary-only frames keep withholding fallback spans; opt-in per-face mode
/// carries real fallback CGGlyph ids plus resolved face identity per glyph.
final class FaceIdentityFrameTests: XCTestCase {
    private struct GlyphRun {
        var x: Float
        var y: Float
        var rgba: UInt32
        var glyphs: [EncodedGlyph]
    }

    private func monoFont(_ size: Float = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, CGFloat(size), nil)
    }

    private func cgGlyphs(
        _ string: String, font: CTFont,
        file: StaticString = #filePath, line: UInt = #line
    ) -> [UInt32] {
        var utf16 = Array(string.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
        XCTAssertTrue(ok, "test font must resolve \(string)", file: file, line: line)
        return glyphs.map { UInt32($0) }
    }

    private func glyphRuns(
        _ frame: EncodedFrame, rgba: UInt32? = nil
    ) -> [GlyphRun] {
        frame.primitives.compactMap { primitive in
            guard case .glyphRun(let x, let y, let runRGBA, let glyphs) = primitive
            else { return nil }
            if let rgba, runRGBA != rgba { return nil }
            return GlyphRun(x: x, y: y, rgba: runRGBA, glyphs: glyphs)
        }
    }

    private func fnv1a64(_ bytes: [UInt8]) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01B3
        }
        return hash
    }

    // Legacy/default CoreText frames continue withholding fallback glyphs and
    // reporting unsupported spans; explicit perFaceGlyphs == false is equal.
    func testLegacyDefaultStillWithholdsFallbackSpansAndEncodes() throws {
        let editor = Editor.withConfig(
            Buffer.fromText("a中bक्"), EditorConfig(showGutter: false))
        let font = monoFont()
        let viewport = Viewport(0, 1, 400)

        let legacy = editor.frameWithCoreTextResult(viewport, font: font)
        XCTAssertTrue(legacy.hasUnsupportedFallback)
        XCTAssertEqual(legacy.unsupportedFallbackSpans.count, 2)
        XCTAssertEqual(legacy.unsupportedFallbackSpans[0].range, 1..<2)
        XCTAssertEqual(legacy.unsupportedFallbackSpans[1].range, 3..<5)
        XCTAssertEqual(legacy.unsupportedFallbackSpans[1].glyphIDs.count, 2)

        let explicitOff = editor.frameWithCoreTextResult(
            viewport, font: font, perFaceGlyphs: false)
        XCTAssertEqual(explicitOff, legacy)
        let offFrame = editor.frameWithCoreText(
            viewport, font: font, perFaceGlyphs: false)
        XCTAssertEqual(offFrame, legacy.frame)

        let defaultRequest = EditorFrameRequest(viewport: viewport)
        XCTAssertFalse(defaultRequest.options.perFaceGlyphs)
        let requestOff = editor.frameWithCoreTextResult(
            defaultRequest, font: font)
        XCTAssertEqual(requestOff, legacy)

        let runs = glyphRuns(legacy.frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(
            runs[0].glyphs.map { $0.glyphID },
            CoreTextMonospaceShaper().shape("ab", resolvedFont: font)
                .glyphs.map { $0.glyphId })
        XCTAssertTrue(runs[0].glyphs.allSatisfy { $0.faceIdentity == nil })

        let bytes = try encode(legacy.frame)
        XCTAssertEqual(try decode(bytes), legacy.frame)
        XCTAssertEqual(try encode(explicitOff.frame), bytes)
        XCTAssertEqual(
            fnv1a64(bytes), 4_916_713_774_813_204_006,
            "pinned legacy CoreText bytes")
    }

    // Opt-in per-face mode emits fallback glyphs with real CGGlyph ids,
    // positions, colors/order-independent glyph identity, and no withheld
    // unsupported spans; KDL1 rejects the face-tagged frame explicitly.
    func testPerFaceModeEmitsFallbackGlyphsWithIdentity() throws {
        let text = "a中bक्"
        let editor = Editor.withConfig(
            Buffer.fromText(text), EditorConfig(showGutter: false))
        let font = monoFont()
        let viewport = Viewport(0, 1, 400)
        let shaper = CoreTextMonospaceShaper()
        let expected = shaper.shape(text, resolvedFont: font)
        let primaryName = CTFontCopyPostScriptName(font) as String

        let result = editor.frameWithCoreTextResult(
            viewport, font: font, perFaceGlyphs: true)
        XCTAssertFalse(result.hasUnsupportedFallback)
        XCTAssertTrue(result.unsupportedFallbackSpans.isEmpty)
        let frame = editor.frameWithCoreText(
            viewport, font: font, perFaceGlyphs: true)
        XCTAssertEqual(frame, result.frame)

        let runs = glyphRuns(result.frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].x, 0)
        XCTAssertEqual(runs[0].glyphs.count, expected.glyphs.count)
        XCTAssertEqual(
            runs[0].glyphs.map { $0.glyphID },
            expected.glyphs.map { $0.glyphId })

        var fallbackCount = 0
        for (encoded, shaped) in zip(runs[0].glyphs, expected.glyphs) {
            XCTAssertEqual(encoded.dx, shaped.x, accuracy: 1e-4)
            XCTAssertEqual(encoded.dy, 0)
            if shaped.face == .fallback {
                fallbackCount += 1
                XCTAssertNotNil(encoded.faceIdentity)
                XCTAssertEqual(encoded.faceIdentity, shaped.faceIdentity)
                XCTAssertNotEqual(encoded.faceIdentity?.postScriptName, primaryName)
                XCTAssertEqual(encoded.faceIdentity?.pointSize, 14)
                XCTAssertFalse(encoded.isPrimaryFace)
            } else {
                XCTAssertNil(encoded.faceIdentity)
                XCTAssertTrue(encoded.isPrimaryFace)
            }
        }
        XCTAssertGreaterThanOrEqual(fallbackCount, 3)
        XCTAssertEqual(fallbackCount, expected.glyphs.filter { $0.face == .fallback }.count)
        // Real CGGlyph ids, not Unicode scalar ids, for fallback clusters.
        XCTAssertTrue(
            runs[0].glyphs.contains {
                $0.glyphID != UInt32(0x4E2D)
                    && $0.faceIdentity?.postScriptName == "PingFangSC-Regular"
            })

        // KDL1 v1 is unchanged and refuses non-primary face metadata loudly.
        XCTAssertThrowsError(try encode(result.frame)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }
        XCTAssertThrowsError(try encodedLen(result.frame)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }
    }

    // Overlay request path: per-face fallback glyphs preserve highlight
    // colors, selection rect order before glyph runs, and caret last.
    func testPerFaceOverlayPreservesColorsOrderAndSelection() throws {
        let text = "a中b"
        let editor = Editor.withConfig(
            Buffer.fromText(text), EditorConfig(showGutter: false))
        let font = monoFont()
        let theme = EditorFrameTheme(
            background: 0x1010_10FF, foreground: 0xCCCC_CCFF,
            caret: 0xFFFF_FFFF, selection: 0x4444_44FF)
        let highlight: UInt32 = 0xFF00_00FF
        let overlay = EditorFrameOverlay(
            additionalSelectionRanges: [1..<2],
            highlightSpans: [HighlightSpan(range: 1..<2, rgba: highlight)])
        let request = EditorFrameRequest(
            viewport: Viewport(0, 1, 400), theme: theme, overlay: overlay,
            options: EditorFrameOptions(
                showGutter: false, perFaceGlyphs: true))
        let result = editor.frameWithCoreTextResult(request, font: font)
        XCTAssertTrue(result.unsupportedFallbackSpans.isEmpty)

        let selectionIndex = try XCTUnwrap(
            result.frame.primitives.firstIndex { primitive in
                if case .rect(_, _, _, _, let rgba) = primitive {
                    return rgba == theme.selection
                }
                return false
            })
        let runs = glyphRuns(result.frame)
        XCTAssertEqual(runs.count, 3)
        XCTAssertEqual(runs[0].rgba, theme.foreground)
        XCTAssertEqual(runs[1].rgba, highlight)
        XCTAssertEqual(runs[2].rgba, theme.foreground)
        XCTAssertEqual(runs[0].glyphs.map { $0.glyphID }.count, 1)
        XCTAssertNil(runs[0].glyphs[0].faceIdentity)
        XCTAssertEqual(runs[2].glyphs.map { $0.glyphID }.count, 1)
        XCTAssertNil(runs[2].glyphs[0].faceIdentity)

        let fallbackGlyph = try XCTUnwrap(runs[1].glyphs.first)
        XCTAssertEqual(runs[1].glyphs.count, 1)
        XCTAssertEqual(fallbackGlyph.faceIdentity?.postScriptName, "PingFangSC-Regular")
        XCTAssertEqual(runs[1].x, CoreTextMonospaceShaper().charAdvance(for: font), accuracy: 1e-3)
        XCTAssertNotEqual(fallbackGlyph.glyphID, UInt32(0x4E2D))

        let firstGlyphIndex = try XCTUnwrap(
            result.frame.primitives.firstIndex { primitive in
                if case .glyphRun = primitive { return true }
                return false
            })
        XCTAssertLessThan(selectionIndex, firstGlyphIndex)
        guard case .caret = result.frame.primitives.last else {
            return XCTFail("caret must remain final")
        }
        // Primary-only request over the same overlay still withholds fallback.
        let legacyRequest = EditorFrameRequest(
            viewport: Viewport(0, 1, 400), theme: theme, overlay: overlay,
            options: EditorFrameOptions(showGutter: false))
        let legacy = editor.frameWithCoreTextResult(legacyRequest, font: font)
        XCTAssertEqual(legacy.unsupportedFallbackSpans.count, 1)
        XCTAssertEqual(legacy.unsupportedFallbackSpans[0].range, 1..<2)
        XCTAssertNoThrow(try encode(legacy.frame))
    }

    // Per-face mode preserves wrap/tabs/folds/CRLF behavior and paint order;
    // carried fallback glyphs are not reported withheld and encoder rejects.
    func testPerFacePreservesWrapTabsFoldsAndCRLF() throws {
        let config = EditorConfig(
            wrapEnabled: true, fontSize: 14, tabWidth: 4,
            showGutter: false)
        let editor = Editor.withConfig(
            Buffer.fromText("a中\tb中 c中"), config)
        let font = monoFont()
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let wrapRequest = EditorFrameRequest(
            viewport: Viewport(0, 8, 6.5 * advance),
            options: EditorFrameOptions(
                showGutter: false, perFaceGlyphs: true))
        let wrapped = editor.frameWithCoreTextResult(wrapRequest, font: font)
        XCTAssertTrue(wrapped.unsupportedFallbackSpans.isEmpty)
        XCTAssertGreaterThan(editor.lastFrameInfo?.totalDisplayRows ?? 0, 1)
        let wrappedGlyphs = glyphRuns(wrapped.frame)
            .flatMap { $0.glyphs }
        let wrappedFallbacks = wrappedGlyphs.filter { $0.faceIdentity != nil }
        XCTAssertEqual(wrappedFallbacks.count, 3)
        XCTAssertTrue(
            wrappedFallbacks.allSatisfy {
                $0.faceIdentity?.postScriptName == "PingFangSC-Regular"
            })
        XCTAssertThrowsError(try encode(wrapped.frame)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }

        // Folds hide body rows, keep placeholder suffix/gutter order and
        // still carry visible fallback glyphs in per-face mode.
        let folded = Editor.fromText("header中\nhidden1\nhidden2\ntail中")
        folded.config.showGutter = false
        folded.setFoldRanges([
            FoldRange(
                startByte: folded.buffer.charToByte(folded.buffer.lineStartChar(0)),
                endByte: folded.buffer.charToByte(folded.buffer.lineStartChar(3) - 1),
                startRow: 0, endRow: 2)
        ])
        folded.applyFoldAction(.close, line: 0)
        let foldRequest = EditorFrameRequest(
            viewport: Viewport(0, 2, 400),
            theme: EditorFrameTheme(
                background: 0x282A_36FF, foreground: 0xF8F8_F2FF,
                caret: 0xF8F8_F2FF, selection: 0x4447_5AD9,
                foldPlaceholder: 0x1122_33FF),
            options: EditorFrameOptions(
                showGutter: false, perFaceGlyphs: true))
        let foldResult = folded.frameWithCoreTextResult(
            foldRequest, font: font)
        XCTAssertTrue(foldResult.unsupportedFallbackSpans.isEmpty)
        XCTAssertEqual(folded.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 3])
        let foldGlyphs = glyphRuns(foldResult.frame)
            .flatMap { $0.glyphs }
        XCTAssertEqual(foldGlyphs.filter { $0.faceIdentity != nil }.count, 2)
        let suffixColor = foldRequest.theme.resolvedFoldPlaceholder
        let suffixGlyphs = glyphRuns(foldResult.frame, rgba: suffixColor)
            .flatMap { $0.glyphs }
        XCTAssertFalse(suffixGlyphs.isEmpty)
        XCTAssertTrue(suffixGlyphs.allSatisfy { $0.faceIdentity == nil })
        // Legacy fold request over the same editor withholds and reports both.
        let legacyFold = folded.frameWithCoreTextResult(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 400),
                theme: foldRequest.theme),
            font: font)
        XCTAssertEqual(legacyFold.unsupportedFallbackSpans.count, 2)
        XCTAssertNoThrow(try encode(legacyFold.frame))

        // CRLF sanity on the scalar-correct overlay/request path.
        let crlf = Editor.withConfig(
            Buffer.fromText("a中\r\nb"), EditorConfig(showGutter: false))
        let crlfResult = crlf.frameWithCoreTextResult(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 400),
                options: EditorFrameOptions(perFaceGlyphs: true)),
            font: font)
        XCTAssertTrue(crlfResult.unsupportedFallbackSpans.isEmpty)
        let crlfGlyphs = glyphRuns(crlfResult.frame)
            .flatMap { $0.glyphs }
        XCTAssertEqual(crlfGlyphs.filter { $0.faceIdentity != nil }.count, 1)
        XCTAssertEqual(crlfGlyphs.filter { $0.faceIdentity == nil }.count, 2)
        XCTAssertEqual(crlf.lastFrameInfo?.totalDisplayRows, 2)
    }

    // Primary-only frames in per-face mode keep the legacy representation
    // and KDL1 round-trip byte-identically.
    func testPerFacePrimaryOnlyFramesEncodeAndRoundTripIdentically() throws {
        let editor = Editor.withConfig(
            Buffer.fromText("abc\nxyz"), EditorConfig(showGutter: false))
        let font = monoFont()
        let viewport = Viewport(0, 2, 400)
        let off = editor.frameWithCoreTextResult(
            viewport, font: font
        ).frame
        let on = editor.frameWithCoreTextResult(
            viewport, font: font, perFaceGlyphs: true)
        XCTAssertTrue(on.unsupportedFallbackSpans.isEmpty)
        XCTAssertEqual(on.frame, off)
        XCTAssertEqual(try encode(on.frame), try encode(off))
        XCTAssertEqual(try decode(try encode(on.frame)), on.frame)
        XCTAssertTrue(
            glyphRuns(on.frame).flatMap { $0.glyphs }
                .allSatisfy { $0.isPrimaryFace && $0.faceIdentity == nil })

        let requestOn = EditorFrameRequest(
            viewport: viewport,
            options: EditorFrameOptions(
                showGutter: false, perFaceGlyphs: true))
        let overlayFrame = editor.frameWithCoreTextResult(
            requestOn, font: font
        ).frame
        let blob = try encode(overlayFrame)
        XCTAssertEqual(try decode(blob), overlayFrame)
        XCTAssertTrue(
            glyphRuns(overlayFrame).flatMap { $0.glyphs }
                .allSatisfy { $0.faceIdentity == nil })

        // Explicit perFaceGlyphs: false remains the legacy default request.
        let offRequest = EditorFrameRequest(
            viewport: viewport,
            options: EditorFrameOptions(perFaceGlyphs: false))
        XCTAssertEqual(
            editor.frameWithCoreTextResult(offRequest, font: font),
            editor.frameWithCoreTextResult(
                EditorFrameRequest(viewport: viewport), font: font))
    }

    // Auxiliary overlay paths (gutter numbers, fold indicator, easymotion
    // labels) work in per-face mode with gutter visible: primary auxiliary
    // glyphs stay primary, fallback text/easymotion glyphs carry identity,
    // and no unsupported spans are reported for carried faces.
    func testPerFaceOverlayAuxiliaryGutterFoldIndicatorAndEasymotion() throws {
        let text = "head 中\nhidden\n中tail"
        let editor = Editor.fromText(text)
        let font = monoFont()
        editor.setFoldRanges([
            FoldRange(
                startByte: editor.buffer.charToByte(editor.buffer.lineStartChar(0)),
                endByte: editor.buffer.charToByte(editor.buffer.lineStartChar(2) - 1),
                startRow: 0, endRow: 1)
        ])
        editor.applyFoldAction(.close, line: 0)
        let theme = EditorFrameTheme(
            background: 0x282A_36FF, foreground: 0xF8F8_F2FF,
            caret: 0xF8F8_F2FF, selection: 0x4447_5AD9,
            gutterBackground: 0x2122_2CFF, gutterForeground: 0x6272_A4FF,
            gutterActiveForeground: 0x0123_45FF,
            showLineNumbers: true, foldPlaceholder: 0x4455_66FF,
            foldIndicator: 0xABCD_EFFF, showFoldIndicator: true,
            easymotionBackground: 0x1122_33FF)
        let overlay = EditorFrameOverlay(
            easymotionLabels: [
                EditorFrameEasymotionLabel(scalarOffset: 0, label: "文")
            ])
        let viewport = Viewport(0, 2, 400)
        let request = EditorFrameRequest(
            viewport: viewport, theme: theme, overlay: overlay,
            options: EditorFrameOptions(perFaceGlyphs: true))
        let result = editor.frameWithCoreTextResult(request, font: font)
        XCTAssertTrue(result.unsupportedFallbackSpans.isEmpty)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 2])

        let allGlyphs = glyphRuns(result.frame).flatMap { $0.glyphs }
        let fallbackGlyphs = allGlyphs.filter { $0.faceIdentity != nil }
        XCTAssertEqual(fallbackGlyphs.count, 3)
        XCTAssertTrue(
            fallbackGlyphs.allSatisfy {
                $0.faceIdentity?.postScriptName == "PingFangSC-Regular"
            })

        // Active gutter number "1" and inactive gutter number "3" are menlo
        // primary glyphs; fold indicator "+" is also primary.
        let activeGutter = glyphRuns(
            result.frame, rgba: theme.gutterActiveForeground
        )
        .flatMap { $0.glyphs }
        XCTAssertEqual(activeGutter.map { $0.glyphID }, cgGlyphs("1", font: font))
        XCTAssertTrue(activeGutter.allSatisfy { $0.faceIdentity == nil })
        let inactiveGutter = glyphRuns(
            result.frame, rgba: theme.gutterForeground
        )
        .flatMap { $0.glyphs }
        XCTAssertEqual(inactiveGutter.map { $0.glyphID }, cgGlyphs("3", font: font))
        XCTAssertTrue(inactiveGutter.allSatisfy { $0.faceIdentity == nil })
        let foldIndicator = glyphRuns(result.frame, rgba: theme.foldIndicator)
            .flatMap { $0.glyphs }
        XCTAssertEqual(foldIndicator.map { $0.glyphID }, cgGlyphs("+", font: font))
        XCTAssertTrue(foldIndicator.allSatisfy { $0.faceIdentity == nil })

        // Easymotion fallback cell rect exists under the label glyph.
        XCTAssertTrue(
            result.frame.primitives.contains { primitive in
                if case .rect(_, _, let w, _, let rgba) = primitive {
                    return rgba == theme.resolvedEasymotionBackground && w >= 0
                }
                return false
            })

        // Legacy false over the same auxiliary request withholds all three
        // fallback spans (easymotion label, header 中, tail 中).
        let legacy = editor.frameWithCoreTextResult(
            EditorFrameRequest(
                viewport: viewport, theme: theme, overlay: overlay),
            font: font)
        XCTAssertEqual(legacy.unsupportedFallbackSpans.count, 3)
        XCTAssertNoThrow(try encode(legacy.frame))
    }
}
