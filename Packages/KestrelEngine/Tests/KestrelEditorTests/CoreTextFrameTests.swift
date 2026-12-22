import CoreText
import KestrelBuffer
import KestrelRender
import KestrelSyntax
import KestrelText
import XCTest

@testable import KestrelEditor

/// Additive CoreText direct-frame path (architecture §4.4 / §6.1–6.2).
/// The app's Metal renderer treats `EncodedGlyph.glyphID` as a real
/// `CGGlyph` for a supplied `CTFont`; these tests pin glyph identity,
/// font advances/metrics, default-frame non-regression, fold/wrap/
/// highlight/selection/gutter/caret order, clipping, and cache isolation.
final class CoreTextFrameTests: XCTestCase {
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
        _ string: String,
        font: CTFont,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [UInt32] {
        var utf16 = Array(string.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
        XCTAssertTrue(ok, "test font must resolve \(string)", file: file, line: line)
        return glyphs.map { UInt32($0) }
    }

    private struct CTLineGlyphSample {
        var glyph: UInt32
        var x: Float
        var advance: Float
        var fontName: String
    }

    private func ctLineSamples(_ string: String, font: CTFont) -> [CTLineGlyphSample] {
        let attributes = [kCTFontAttributeName as String: font] as CFDictionary
        guard
            let attributed = CFAttributedStringCreate(
                nil, string as CFString, attributes)
        else { return [] }
        let line = CTLineCreateWithAttributedString(attributed)
        let rawRuns = CTLineGetGlyphRuns(line)
        var out: [CTLineGlyphSample] = []
        for runIndex in 0..<CFArrayGetCount(rawRuns) {
            let rawRun = CFArrayGetValueAtIndex(rawRuns, runIndex)
            let run = unsafeBitCast(rawRun, to: CTRun.self)
            let count = CTRunGetGlyphCount(run)
            if count <= 0 { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            let range = CFRange(location: 0, length: count)
            CTRunGetGlyphs(run, range, &glyphs)
            CTRunGetPositions(run, range, &positions)
            CTRunGetAdvances(run, range, &advances)
            let attrs = CTRunGetAttributes(run) as NSDictionary
            let runFont = attrs[kCTFontAttributeName as String] as! CTFont
            let name = CTFontCopyPostScriptName(runFont) as String
            for i in 0..<count where glyphs[i] != 0 && glyphs[i] != 0xFFFF {
                out.append(
                    CTLineGlyphSample(
                        glyph: UInt32(glyphs[i]),
                        x: Float(positions[i].x),
                        advance: Float(advances[i].width),
                        fontName: name))
            }
        }
        return out
    }

    private func glyphRuns(
        _ frame: EncodedFrame,
        rgba: UInt32? = nil
    ) -> [GlyphRun] {
        frame.primitives.compactMap { primitive in
            guard case .glyphRun(let x, let y, let runRGBA, let glyphs) = primitive else {
                return nil
            }
            if let rgba, runRGBA != rgba { return nil }
            return GlyphRun(x: x, y: y, rgba: runRGBA, glyphs: glyphs)
        }
    }

    private func ctLineGlyphIDs(_ string: String, font: CTFont) -> [UInt32] {
        let attributes = [kCTFontAttributeName as String: font] as CFDictionary
        guard
            let attributed = CFAttributedStringCreate(
                nil, string as CFString, attributes)
        else { return [] }
        let line = CTLineCreateWithAttributedString(attributed)
        let rawRuns = CTLineGetGlyphRuns(line)
        var out: [UInt32] = []
        for runIndex in 0..<CFArrayGetCount(rawRuns) {
            let rawRun = CFArrayGetValueAtIndex(rawRuns, runIndex)
            let run = unsafeBitCast(rawRun, to: CTRun.self)
            let count = CTRunGetGlyphCount(run)
            if count <= 0 { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            for glyph in glyphs where glyph != 0 && glyph != 0xFFFF {
                out.append(UInt32(glyph))
            }
        }
        return out
    }

    // architecture §4.4 / §6.1: frame glyph ids are real CGGlyphs for the selected
    // CTFont, positions advance by that font's column advance, and line metrics
    // come from the same font so MetalEditorGlyphAtlas can rasterize them.
    func testCoreTextFrameUsesSelectedFontGlyphsAdvancesAndMetrics() throws {
        let text = "let x = 1;\nsecond"
        let editor = Editor.fromText(text)
        editor.setFontSize(17)
        let font = monoFont(17)
        let shaper = CoreTextMonospaceShaper()
        let advance = shaper.charAdvance(for: font)
        let metrics = shaper.fontMetrics(font)

        let frame = editor.frameWithCoreText(Viewport(0, 2, 400), font: font)
        let runs = glyphRuns(frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs.count, 2)

        let expected0 = cgGlyphs("let x = 1;", font: font)
        let expected1 = cgGlyphs("second", font: font)
        XCTAssertEqual(runs[0].glyphs.map { $0.glyphID }, expected0)
        XCTAssertEqual(runs[1].glyphs.map { $0.glyphID }, expected1)
        XCTAssertNotEqual(
            expected0, "let x = 1;".unicodeScalars.map { $0.value },
            "frame must carry CGGlyphs, not Unicode scalar glyph ids")

        let gutterW = 3 * advance
        XCTAssertEqual(runs[0].x, gutterW, accuracy: 1e-4)
        XCTAssertEqual(runs[1].x, gutterW, accuracy: 1e-4)
        XCTAssertEqual(runs[0].y, metrics.ascent, accuracy: 1e-4)
        XCTAssertEqual(runs[1].y, metrics.lineHeight + metrics.ascent, accuracy: 1e-4)
        for (index, glyph) in runs[0].glyphs.enumerated() {
            XCTAssertEqual(glyph.dx, Float(index) * advance, accuracy: 1e-3)
            XCTAssertEqual(glyph.dy, 0)
        }
        let damage = try XCTUnwrap(frame.damage.first)
        XCTAssertEqual(damage.h, 2 * metrics.lineHeight, accuracy: 1e-3)

        // Every non-space ASCII glyph must rasterize through the selected font.
        let scalars = Array("let x = 1;".unicodeScalars)
        for (index, glyph) in runs[0].glyphs.enumerated() where scalars[index] != " " {
            XCTAssertNotNil(
                CTFontCreatePathForGlyph(font, CGGlyph(glyph.glyphID), nil),
                "glyph \(glyph.glyphID) for \(scalars[index]) must exist in selected CTFont")
        }

        // The public alias was removed; the direct frame path is the only API.
        XCTAssertEqual(
            editor.frameWithCoreText(Viewport(0, 2, 400), font: font, theme: .default),
            frame)
        // KDL1 remains lossless for direct CoreText frames.
        let blob = try encode(frame)
        XCTAssertEqual(try decode(blob), frame)
    }

    // architecture §4.4: representative non-ASCII and combining clusters keep
    // real CoreText glyph identity and the width model.
    func testCoreTextFrameNonASCIIAndCombiningGlyphIdentity() throws {
        let text = "café\ne\u{301}\n→Ω"
        let editor = Editor.fromText(text)
        let font = monoFont(editor.fontSize)
        let shaper = CoreTextMonospaceShaper()
        let advance = shaper.charAdvance(for: font)

        let frame = editor.frameWithCoreText(Viewport(0, 3, 400), font: font)
        let runs = glyphRuns(frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs.count, 3)
        XCTAssertEqual(runs[0].glyphs.map { $0.glyphID }, cgGlyphs("café", font: font))
        XCTAssertEqual(runs[0].glyphs.map { $0.dx }, (0..<4).map { Float($0) * advance })
        XCTAssertEqual(runs[1].glyphs.count, 1)
        XCTAssertEqual(runs[1].glyphs[0].glyphID, cgGlyphs("é", font: font)[0])
        XCTAssertNotEqual(runs[1].glyphs[0].glyphID, 0xE9)
        XCTAssertEqual(runs[1].x, 3 * advance, accuracy: 1e-4)
        XCTAssertEqual(runs[2].glyphs.map { $0.glyphID }, cgGlyphs("→Ω", font: font))
        for glyph in runs[1].glyphs + runs[2].glyphs {
            XCTAssertNotNil(CTFontCreatePathForGlyph(font, CGGlyph(glyph.glyphID), nil))
        }
        XCTAssertNoThrow(try encode(frame))
    }

    func testCoreTextFrameFontKeyOverloadUsesEditorFontSize() throws {
        let editor = Editor.fromText("font key path")
        editor.setFontSize(16)
        let shaper = CoreTextMonospaceShaper()
        let resolved = shaper.resolvedFont(.monospace(), size: 16)
        let byKey = editor.frameWithCoreText(Viewport(0, 1, 400), fontKey: .monospace())
        let byFont = editor.frameWithCoreText(
            Viewport(0, 1, 400), font: resolved, fontKey: .monospace())
        XCTAssertEqual(byKey, byFont)
        XCTAssertFalse(byKey.primitives.isEmpty)
        let runs = glyphRuns(byKey, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(
            runs[0].glyphs.map { $0.glyphID },
            cgGlyphs("font key path", font: resolved))
        XCTAssertNotEqual(
            runs[0].glyphs.map { $0.glyphID },
            "font key path".unicodeScalars.map { $0.value })
        XCTAssertNoThrow(try encode(byKey))
    }

    // architecture §6.2 / frame.rs: the default scalar-id MonospaceShaper path
    // must stay byte-identical even after a direct CoreText frame populates
    // the shared editor cache/wrap map with different glyphs and advances.
    func testDefaultMonospaceFramesStayByteIdenticalAcrossCoreTextFrames() throws {
        let text = "let café = 中;\nsecond\tline\nthird"
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText(text), config)
        editor.setHighlights([HighlightSpan(range: 4..<8, rgba: 0xFF79_C6FF)])
        let viewport = Viewport(0, 4, 90)

        let before = editor.frameWithTheme(viewport, theme: .default)
        let beforeBytes = try encode(before)
        let after = editor.frameWithTheme(viewport, theme: .default)
        XCTAssertEqual(after, before)
        XCTAssertEqual(try encode(after), beforeBytes)

        let font = monoFont(editor.fontSize)
        let core = editor.frameWithCoreText(viewport, font: font, theme: .default)
        XCTAssertNotEqual(core, before)
        XCTAssertNoThrow(try encode(core))

        let afterCore = editor.frameWithTheme(viewport, theme: .default)
        XCTAssertEqual(afterCore, before)
        XCTAssertEqual(try encode(afterCore), beforeBytes)

        let fresh = Editor.withConfig(Buffer.fromText(text), config)
        fresh.setHighlights([HighlightSpan(range: 4..<8, rgba: 0xFF79_C6FF)])
        XCTAssertEqual(fresh.frameWithTheme(viewport, theme: .default), before)

        // Default frames still emit scalar glyph ids (not CoreText glyphs).
        let coreGlyphs = glyphRuns(core).flatMap { $0.glyphs.map { $0.glyphID } }
        let defaultGlyphs = glyphRuns(after).flatMap { $0.glyphs.map { $0.glyphID } }
        XCTAssertNotEqual(coreGlyphs, defaultGlyphs)
    }

    // architecture §6.2 / frame.rs: fold hiding, placeholder suffix, gutter
    // line numbers, and the caret keep their exact paint order on the CoreText path.
    func testCoreTextFrameFoldPlaceholderGutterAndCaretOrder() throws {
        let text = "header\nhidden1\nhidden2\ntail"
        let editor = Editor.fromText(text)
        let foldStart = editor.buffer.lineStartChar(0)
        let foldEnd = editor.buffer.lineStartChar(3) - 1
        editor.setFoldRanges([
            FoldRange(
                startByte: editor.buffer.charToByte(foldStart),
                endByte: editor.buffer.charToByte(foldEnd),
                startRow: 0, endRow: 2)
        ])
        editor.applyFoldAction(.close, line: 0)

        let font = monoFont(editor.fontSize)
        var theme = FrameTheme.default
        theme.gutterForeground = 0x1122_33FF
        theme.foldPlaceholder = 0x4455_66FF
        let frame = editor.frameWithCoreText(Viewport(0, 2, 400), font: font, theme: theme)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 3])
        XCTAssertEqual(editor.lastFrameInfo?.totalDisplayRows, 2)

        let primitives = frame.primitives
        let foldRectIndex = try XCTUnwrap(
            primitives.firstIndex { primitive in
                if case .rect(_, _, _, _, let rgba) = primitive {
                    return rgba == theme.foldBackground
                }
                return false
            })
        let textIndex = try XCTUnwrap(
            primitives.firstIndex { primitive in
                if case .glyphRun(_, _, let rgba, _) = primitive {
                    return rgba == theme.foreground
                }
                return false
            })
        let suffixIndex = try XCTUnwrap(
            primitives.firstIndex { primitive in
                if case .glyphRun(_, _, let rgba, _) = primitive {
                    return rgba == theme.foldPlaceholder
                }
                return false
            })
        let gutterIndex = try XCTUnwrap(
            primitives.firstIndex { primitive in
                if case .glyphRun(_, _, let rgba, _) = primitive {
                    return rgba == theme.gutterForeground
                }
                return false
            })
        let caretIndex = try XCTUnwrap(
            primitives.lastIndex { primitive in
                if case .caret = primitive { return true }
                return false
            })
        XCTAssertEqual(caretIndex, primitives.count - 1)
        XCTAssertLessThan(foldRectIndex, textIndex)
        XCTAssertLessThan(textIndex, suffixIndex)
        XCTAssertLessThan(suffixIndex, gutterIndex)
        XCTAssertLessThan(gutterIndex, caretIndex)

        let textRuns = glyphRuns(frame, rgba: theme.foreground)
        XCTAssertEqual(textRuns.count, 2)
        XCTAssertEqual(textRuns[0].glyphs.map { $0.glyphID }, cgGlyphs("header", font: font))
        XCTAssertEqual(textRuns[1].glyphs.map { $0.glyphID }, cgGlyphs("tail", font: font))

        let suffixRuns = glyphRuns(frame, rgba: theme.foldPlaceholder)
        XCTAssertEqual(suffixRuns.count, 1)
        XCTAssertEqual(
            suffixRuns[0].glyphs.map { $0.glyphID },
            cgGlyphs("  ... 2 lines", font: font))

        let gutterRuns = glyphRuns(frame, rgba: theme.gutterForeground)
        XCTAssertEqual(gutterRuns.count, 2)
        XCTAssertEqual(gutterRuns[0].glyphs.map { $0.glyphID }, cgGlyphs("1", font: font))
        XCTAssertEqual(gutterRuns[1].glyphs.map { $0.glyphID }, cgGlyphs("4", font: font))
        XCTAssertEqual(gutterRuns[0].y, textRuns[0].y, accuracy: 1e-4)
        XCTAssertNoThrow(try encode(frame))
    }

    // architecture §6.2: wrapped continuation rows, highlight run splitting,
    // selection rects under text, and paint order work with CoreText glyphs.
    func testCoreTextFrameWrapHighlightAndSelectionOrder() throws {
        let config = EditorConfig(wrapEnabled: true, fontSize: 14)
        let editor = Editor.withConfig(Buffer.fromText("aaa bbb ccc"), config)
        let font = monoFont(14)
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let viewport = Viewport(0, 2, 11.5 * advance)
        let selection = Selection(anchor: 0, head: 4)
        _ = try editor.handle(.setSelections(SelectionSet([selection])))
        editor.setHighlights([HighlightSpan(range: 0..<3, rgba: 0xFF79_C6FF)])

        let frame = editor.frameWithCoreText(viewport, font: font)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 0])

        let highlighted = glyphRuns(frame, rgba: 0xFF79_C6FF)
        XCTAssertEqual(highlighted.count, 1)
        XCTAssertEqual(highlighted[0].x, 3 * advance, accuracy: 1e-4)
        XCTAssertEqual(highlighted[0].glyphs.map { $0.glyphID }, cgGlyphs("aaa", font: font))
        XCTAssertEqual(highlighted[0].glyphs.map { $0.dx }, [0, advance, 2 * advance])

        let foreground = glyphRuns(frame, rgba: FrameTheme.default.foreground)
        XCTAssertGreaterThanOrEqual(foreground.count, 1)
        XCTAssertTrue(foreground.allSatisfy { $0.x >= 3 * advance - 1e-4 })
        XCTAssertTrue(foreground.contains { $0.x > 3 * advance + 1e-4 })
        XCTAssertTrue(foreground.contains { $0.y > highlighted[0].y + 1e-4 })

        let selectionIndex = try XCTUnwrap(
            frame.primitives.firstIndex(where: { primitive in
                if case .rect(_, _, _, _, let rgba) = primitive {
                    return rgba == FrameTheme.default.selection
                }
                return false
            }))
        let firstGlyphIndex = try XCTUnwrap(
            frame.primitives.firstIndex(where: { primitive in
                if case .glyphRun = primitive { return true }
                return false
            }))
        XCTAssertLessThan(selectionIndex, firstGlyphIndex)
        if case .caret = frame.primitives.last {
        } else {
            XCTFail("caret must remain the final primitive")
        }
        XCTAssertNoThrow(try encode(frame))
    }

    // frame.rs::issue #509 clipping: only the viewport prefix (+ one column)
    // is emitted, and selection rects clamp to the text width.
    func testCoreTextFrameClipsViewportPrefix() throws {
        let editor = Editor.fromText("abcdefghij")
        let font = monoFont(editor.fontSize)
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let gutterW = 3 * advance
        let viewport = Viewport(0, 1, gutterW + 2 * advance)
        _ = try editor.handle(
            .setSelections(SelectionSet([Selection(anchor: 0, head: 10)])))

        let frame = editor.frameWithCoreText(viewport, font: font)
        let runs = glyphRuns(frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs.flatMap { $0.glyphs.map { $0.glyphID } }, cgGlyphs("abc", font: font))
        let selectionRect = try XCTUnwrap(
            frame.primitives.first { primitive in
                if case .rect(_, _, _, _, let rgba) = primitive {
                    return rgba == FrameTheme.default.selection
                }
                return false
            })
        guard case .rect(let x, _, let w, _, _) = selectionRect else {
            return XCTFail("expected selection rect")
        }
        XCTAssertEqual(x, gutterW, accuracy: 1e-4)
        XCTAssertLessThanOrEqual(w, 2 * advance + 1e-4)
        XCTAssertNoThrow(try encode(frame))
    }

    // architecture §4.4 / §6.2: the editor's per-font cache keys advances,
    // metrics, and layout lines by the selected CTFont, so switching fonts
    // (or switching back) cannot reuse stale metrics or glyph positions.
    func testCoreTextFrameSwitchesFontWithoutStaleMetricsOrCache() throws {
        let editor = Editor.fromText("abc")
        let shaper = CoreTextMonospaceShaper()
        let font14 = monoFont(14)
        let font20 = monoFont(20)
        let frame14 = editor.frameWithCoreText(Viewport(0, 1, 400), font: font14)
        let frame20 = editor.frameWithCoreText(Viewport(0, 1, 400), font: font20)
        XCTAssertNotEqual(frame14, frame20)

        let metrics14 = shaper.fontMetrics(font14)
        let metrics20 = shaper.fontMetrics(font20)
        XCTAssertEqual(
            try XCTUnwrap(frame14.damage.first).h,
            metrics14.lineHeight, accuracy: 1e-3)
        XCTAssertEqual(
            try XCTUnwrap(frame20.damage.first).h,
            metrics20.lineHeight, accuracy: 1e-3)
        let advance20 = shaper.charAdvance(for: font20)
        let runs20 = glyphRuns(frame20, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs20.count, 1)
        XCTAssertEqual(runs20[0].glyphs.map { $0.glyphID }, cgGlyphs("abc", font: font20))
        for (index, glyph) in runs20[0].glyphs.enumerated() {
            XCTAssertEqual(glyph.dx, Float(index) * advance20, accuracy: 1e-3)
        }

        let frame14Again = editor.frameWithCoreText(Viewport(0, 1, 400), font: font14)
        XCTAssertEqual(frame14Again, frame14)
        XCTAssertNoThrow(try encode(frame20))
    }

    // architecture §6.2: direct frames shape only visible rows and reuse the cache.
    func testCoreTextFrameShapesOnlyVisibleRowsAndCachesHits() {
        var text = ""
        for i in 0..<2_000 { text += "let value_\(i) = compute(input);\n" }
        let editor = Editor.fromText(text)
        let font = monoFont(editor.fontSize)
        let before = editor.layoutCacheStats
        let first = editor.frameWithCoreText(Viewport(100, 8, 400), font: font)
        XCTAssertFalse(first.primitives.isEmpty)
        let afterFirst = editor.layoutCacheStats
        XCTAssertLessThanOrEqual(afterFirst.misses - before.misses, 24)
        XCTAssertGreaterThanOrEqual(afterFirst.misses - before.misses, 8)

        let hitsBefore = editor.layoutCacheStats.hits
        _ = editor.frameWithCoreText(Viewport(100, 8, 400), font: font)
        XCTAssertEqual(editor.layoutCacheStats.misses, afterFirst.misses)
        XCTAssertGreaterThan(editor.layoutCacheStats.hits, hitsBefore)
    }

    func testCoreTextFrameSanitizesInvalidFontSizeAndWidthInputs() throws {
        let editor = Editor.fromText("abc\ndef")
        editor.setFontSize(.nan)
        XCTAssertEqual(editor.fontSize, DEFAULT_FONT_SIZE)
        let font = monoFont(editor.fontSize)

        for viewport in [
            Viewport(0, 0, 0),
            Viewport(99, 2, 100),
            Viewport(0, 2, .nan),
            Viewport(0, 2, -10),
            Viewport(0, 2, .infinity),
        ] {
            let frame = editor.frameWithCoreText(viewport, font: font)
            XCTAssertNoThrow(try encode(frame))
        }

        let nanWidth = editor.frameWithCoreText(Viewport(0, 2, .nan), font: font)
        let negativeWidth = editor.frameWithCoreText(Viewport(0, 2, -10), font: font)
        XCTAssertEqual(nanWidth, negativeWidth)

        let unknownKey = FontKey("Kestrel Definitely Missing Font")
        let fallback = editor.frameWithCoreText(Viewport(0, 2, 200), fontKey: unknownKey)
        XCTAssertFalse(fallback.primitives.isEmpty)
        XCTAssertNoThrow(try encode(fallback))
        let metrics = CoreTextMonospaceShaper().fontMetrics(unknownKey, size: 14)
        XCTAssertTrue(metrics.ascent.isFinite && metrics.descent.isFinite)
        XCTAssertTrue(metrics.lineHeight.isFinite && metrics.lineHeight > 0)

        let nanFont = CTFontCreateWithName("Menlo-Regular" as CFString, .nan, nil)
        let nanFontFrame = editor.frameWithCoreText(Viewport(0, 2, 200), font: nanFont)
        XCTAssertFalse(nanFontFrame.primitives.isEmpty)
        XCTAssertNoThrow(try encode(nanFontFrame))

        editor.setFontSize(-5)
        XCTAssertEqual(editor.fontSize, DEFAULT_FONT_SIZE)
        let negativeSize = editor.frameWithCoreText(Viewport(0, 2, 200), fontKey: .monospace())
        XCTAssertNoThrow(try encode(negativeSize))
    }

    // architecture §6.2: viewport inputs sanitize without traps; negative
    // rowCount produces an empty encodable frame, negative firstRow clamps to
    // 0, and NaN width behaves like zero width.
    func testCoreTextFrameNegativeViewportFieldsContract() throws {
        let editor = Editor.fromText("abc\ndef")
        let font = monoFont(editor.fontSize)

        let base = editor.frameWithCoreText(Viewport(0, 2, 400), font: font)
        let negativeFirst = editor.frameWithCoreText(Viewport(-5, 2, 400), font: font)
        XCTAssertEqual(negativeFirst, base)
        XCTAssertEqual(editor.lastFrameInfo?.firstRow, 0)
        XCTAssertEqual(editor.lastFrameInfo?.rowCount, 2)

        let negativeRows = editor.frameWithCoreText(Viewport(0, -2, 400), font: font)
        XCTAssertTrue(glyphRuns(negativeRows).isEmpty)
        XCTAssertEqual(editor.lastFrameInfo?.rowCount, 0)
        XCTAssertEqual(editor.lastFrameInfo?.rows, [])
        XCTAssertEqual(editor.lastFrameInfo?.totalDisplayRows, 2)
        XCTAssertEqual(try XCTUnwrap(negativeRows.damage.first).h, 0)
        XCTAssertNoThrow(try encode(negativeRows))

        let nanWidth = editor.frameWithCoreText(Viewport(0, 2, .nan), font: font)
        let negativeWidth = editor.frameWithCoreText(Viewport(0, 2, -10), font: font)
        XCTAssertEqual(nanWidth, negativeWidth)
        XCTAssertEqual(try XCTUnwrap(nanWidth.damage.first).w, 0)
        XCTAssertNoThrow(try encode(nanWidth))
        for primitive in nanWidth.primitives {
            switch primitive {
            case .rect(let x, let y, let w, let h, _):
                XCTAssertTrue(
                    x.isFinite && y.isFinite && w.isFinite && h.isFinite && w >= 0 && h >= 0)
            case .glyphRun(let x, let y, _, let glyphs):
                XCTAssertTrue(x.isFinite && y.isFinite)
                XCTAssertTrue(glyphs.allSatisfy { $0.dx.isFinite && $0.dy.isFinite })
            case .caret(let x, let y, let h, _):
                XCTAssertTrue(x.isFinite && y.isFinite && h.isFinite && h >= 0)
            }
        }
    }

    // architecture §4.4: multi-glyph non-ASCII clusters emit every CoreText
    // glyph; fallback-face glyphs are withheld from the primary-font frame
    // and reported via the explicit result API instead of being painted as Menlo.
    func testCoreTextFrameMultiGlyphAndFallbackBoundary() throws {
        let editor = Editor.fromText("a\u{0323}\u{0301}")
        let font = monoFont(editor.fontSize)
        let expectedCombining = ctLineGlyphIDs("a\u{0323}\u{0301}", font: font)
        XCTAssertEqual(expectedCombining.count, 2)
        let combining = editor.frameWithCoreTextResult(
            Viewport(0, 1, 400), font: font)
        XCTAssertFalse(combining.hasUnsupportedFallback)
        XCTAssertTrue(combining.unsupportedFallbackSpans.isEmpty)
        let combiningRuns = glyphRuns(
            combining.frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(combiningRuns.count, 1)
        XCTAssertEqual(combiningRuns[0].glyphs.map { $0.glyphID }, expectedCombining)
        XCTAssertNoThrow(try encode(combining.frame))

        let mixed = Editor.fromText("a中b")
        let expectedFallback = ctLineGlyphIDs("中", font: font)
        XCTAssertEqual(expectedFallback.count, 1)
        XCTAssertEqual(expectedFallback[0], UInt32(183))
        let result = mixed.frameWithCoreTextResult(Viewport(0, 1, 400), font: font)
        XCTAssertTrue(result.hasUnsupportedFallback)
        XCTAssertEqual(result.unsupportedFallbackSpans.count, 1)
        XCTAssertEqual(result.unsupportedFallbackSpans[0].range, 1..<2)
        XCTAssertEqual(result.unsupportedFallbackSpans[0].glyphIDs, expectedFallback)
        let primaryRuns = glyphRuns(result.frame, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(
            primaryRuns.flatMap { $0.glyphs.map { $0.glyphID } },
            cgGlyphs("a", font: font) + cgGlyphs("b", font: font))
        XCTAssertFalse(
            primaryRuns.flatMap { $0.glyphs.map { $0.glyphID } }
                .contains(expectedFallback[0]))
        XCTAssertEqual(mixed.frameWithCoreText(Viewport(0, 1, 400), font: font), result.frame)
        XCTAssertNoThrow(try encode(result.frame))

        let control = Editor.fromText("\u{07}a\u{1B}\u{7F}")
        let controlFrame = control.frameWithCoreText(Viewport(0, 1, 400), font: font)
        let controlGlyphs = glyphRuns(
            controlFrame, rgba: FrameTheme.default.foreground
        ).flatMap { $0.glyphs.map { $0.glyphID } }
        XCTAssertEqual(controlGlyphs, cgGlyphs("a", font: font))
        XCTAssertFalse(controlGlyphs.contains(0))
        XCTAssertFalse(controlGlyphs.contains(0xFFFF))
        XCTAssertNoThrow(try encode(controlFrame))
    }

    // architecture §6.2: tab width changes invalidate cached lines and the
    // wrap map for the same font/content, and switching back restores the frame.
    func testCoreTextFrameTabWidthChangesCacheAndWrap() throws {
        let config = EditorConfig(wrapEnabled: true, fontSize: 14, showGutter: false)
        let editor = Editor.withConfig(Buffer.fromText("a\tb"), config)
        let font = monoFont(14)
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        let viewport = Viewport(0, 2, 6.5 * advance)

        let tab4 = editor.frameWithCoreText(viewport, font: font)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0])
        XCTAssertEqual(editor.lastFrameInfo?.totalDisplayRows, 1)
        let tab4Runs = glyphRuns(tab4, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(tab4Runs.count, 1)
        XCTAssertEqual(tab4Runs[0].glyphs.last?.dx ?? .nan, 4 * advance, accuracy: 1e-3)

        let missesAfterTab4 = editor.layoutCacheStats.misses
        let tab4Again = editor.frameWithCoreText(viewport, font: font)
        XCTAssertEqual(tab4Again, tab4)
        XCTAssertEqual(editor.layoutCacheStats.misses, missesAfterTab4)

        // Unwrapped viewport isolates shaping from wrap segments to pin the
        // tab-stop position change for the same text/font.
        let wide = Viewport(0, 1, 1000)
        let wide4 = editor.frameWithCoreText(wide, font: font)
        let wide4Runs = glyphRuns(wide4, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(wide4Runs[0].glyphs.last?.dx ?? .nan, 4 * advance, accuracy: 1e-3)
        let missesBeforeChange = editor.layoutCacheStats.misses

        editor.config.tabWidth = 8
        let wide8 = editor.frameWithCoreText(wide, font: font)
        XCTAssertNotEqual(wide8, wide4)
        XCTAssertGreaterThan(editor.layoutCacheStats.misses, missesBeforeChange)
        let wide8Runs = glyphRuns(wide8, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(wide8Runs[0].glyphs.last?.glyphID, cgGlyphs("b", font: font)[0])
        XCTAssertEqual(wide8Runs[0].glyphs.last?.dx ?? .nan, 8 * advance, accuracy: 1e-3)

        let tab8 = editor.frameWithCoreText(viewport, font: font)
        XCTAssertNotEqual(tab8, tab4)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 0])
        XCTAssertEqual(editor.lastFrameInfo?.totalDisplayRows, 2)
        let tab8Runs = glyphRuns(tab8, rgba: FrameTheme.default.foreground)
        XCTAssertGreaterThanOrEqual(tab8Runs.count, 1)
        XCTAssertEqual(
            tab8Runs.flatMap { $0.glyphs }.map { $0.glyphID }.last,
            cgGlyphs("b", font: font)[0])
        XCTAssertNoThrow(try encode(tab8))

        editor.config.tabWidth = 4
        XCTAssertEqual(editor.frameWithCoreText(viewport, font: font), tab4)
    }

    // architecture §6.2: wrap-enabled frame switch between two CTFonts uses
    // each font's advance for wrap width and glyph positions, and restores the
    // original frame/cache entry when switching back.
    func testCoreTextFrameWrapEnabledFontAdvanceSwitch() throws {
        let config = EditorConfig(wrapEnabled: true, fontSize: 14, showGutter: false)
        let editor = Editor.withConfig(Buffer.fromText("aaa bbb ccc"), config)
        let font14 = monoFont(14)
        let font20 = monoFont(20)
        let advance14 = CoreTextMonospaceShaper().charAdvance(for: font14)
        let advance20 = CoreTextMonospaceShaper().charAdvance(for: font20)
        let viewport = Viewport(0, 3, 8.5 * advance14)

        let frame14 = editor.frameWithCoreText(viewport, font: font14)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map { $0.logicalLine }, [0, 0])
        let misses14 = editor.layoutCacheStats.misses
        let runs14 = glyphRuns(frame14, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs14[0].glyphs[1].dx, advance14, accuracy: 1e-3)

        let frame20 = editor.frameWithCoreText(viewport, font: font20)
        XCTAssertNotEqual(frame20, frame14)
        let rows20 = editor.lastFrameInfo?.rows.map { $0.logicalLine } ?? []
        XCTAssertEqual(rows20, [0, 0, 0])
        XCTAssertGreaterThan(editor.layoutCacheStats.misses, misses14)
        let runs20 = glyphRuns(frame20, rgba: FrameTheme.default.foreground)
        XCTAssertEqual(runs20[0].glyphs[1].dx, advance20, accuracy: 1e-3)
        XCTAssertNoThrow(try encode(frame20))

        XCTAssertEqual(editor.frameWithCoreText(viewport, font: font14), frame14)
    }
}
