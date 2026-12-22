import CoreText
import XCTest

@testable import KestrelText

/// Direct CTFont shaping contract for architecture §4.4: the CoreText
/// concrete shaper must emit real `CGGlyph` ids and the supplied font's
/// advances/metrics, and the layout cache must isolate those entries from
/// the deterministic scalar-id `MonospaceShaper` path.
final class CoreTextResolvedFontTests: XCTestCase {
    private func monoFont(size: CGFloat = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private func glyphs(
        _ string: String, font: CTFont, file: StaticString = #filePath, line: UInt = #line
    ) -> [CGGlyph] {
        var utf16 = Array(string.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
        XCTAssertTrue(ok, "test font must resolve \(string)", file: file, line: line)
        return glyphs
    }

    private func advance(of glyph: CGGlyph, font: CTFont) -> Float {
        var glyph = glyph
        var advance = CGSize.zero
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
        return Float(advance.width)
    }

    private struct CTLineGlyph {
        var glyph: CGGlyph
        var x: Float
        var advance: Float
        var face: GlyphFace
        var fontName: String
    }

    private func ctLineGlyphs(_ string: String, font: CTFont) -> [CTLineGlyph] {
        let attributes = [kCTFontAttributeName as String: font] as CFDictionary
        guard
            let attributed = CFAttributedStringCreate(
                nil, string as CFString, attributes)
        else { return [] }
        let line = CTLineCreateWithAttributedString(attributed)
        let rawRuns = CTLineGetGlyphRuns(line)
        var out: [CTLineGlyph] = []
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
            let face: GlyphFace = CFEqual(runFont, font) ? .primary : .fallback
            let name = CTFontCopyPostScriptName(runFont) as String
            for i in 0..<count where glyphs[i] != 0 && glyphs[i] != 0xFFFF {
                out.append(
                    CTLineGlyph(
                        glyph: glyphs[i],
                        x: Float(positions[i].x),
                        advance: Float(advances[i].width),
                        face: face,
                        fontName: name))
            }
        }
        return out
    }

    // architecture §4.4: CoreTextMonospaceShaper names CoreText a final concrete shaper;
    // the supplied CTFont must be used directly rather than resolving FontKey.monospace().
    func testResolvedFontASCIIAndNonASCIIUseRealCGGlyphsAndFontAdvances() {
        let shaper = CoreTextMonospaceShaper()
        let font = monoFont(size: 17)
        let spaceGlyph = glyphs(" ", font: font)[0]
        let spaceAdvance = advance(of: spaceGlyph, font: font)
        XCTAssertEqual(shaper.charAdvance(for: font), spaceAdvance, accuracy: 1e-5)

        let metrics = shaper.fontMetrics(font)
        XCTAssertEqual(metrics.ascent, Float(CTFontGetAscent(font)), accuracy: 1e-5)
        XCTAssertEqual(metrics.descent, Float(CTFontGetDescent(font)), accuracy: 1e-5)
        XCTAssertEqual(metrics.lineHeight, metrics.ascent + metrics.descent, accuracy: 1e-5)
        XCTAssertGreaterThan(metrics.lineHeight, 0)

        for line in ["let x = 1;", "abc", "café"] {
            let laid = shaper.shape(line, resolvedFont: font)
            let expected = glyphs(line, font: font).map { UInt32($0) }
            XCTAssertEqual(laid.glyphs.map { $0.glyphId }, expected, line)
            XCTAssertNotEqual(
                laid.glyphs.map { $0.glyphId },
                line.unicodeScalars.map { $0.value },
                "CoreText glyph ids must be CGGlyphs, not Unicode scalars"
            )
            for (index, glyph) in laid.glyphs.enumerated() {
                XCTAssertEqual(
                    glyph.x, Float(index) * spaceAdvance, accuracy: 1e-4, "\(line) x[\(index)]")
                XCTAssertEqual(
                    glyph.advance, spaceAdvance, accuracy: 1e-4, "\(line) advance[\(index)]")
            }
            let expectedWidth = Float(line.unicodeScalars.count) * spaceAdvance
            XCTAssertEqual(laid.width, expectedWidth, accuracy: 1e-4, line)
        }

        // Decomposed combining cluster: CTLine composes it to a real glyph in the
        // selected font (the precomposed "é" glyph), not the Unicode scalar.
        let combining = "e\u{301}"
        let laidCombining = shaper.shape(combining, resolvedFont: font)
        let composedGlyph = glyphs("é", font: font)[0]
        XCTAssertEqual(laidCombining.glyphs.count, 1)
        XCTAssertEqual(laidCombining.glyphs[0].glyphId, UInt32(composedGlyph))
        XCTAssertNotEqual(laidCombining.glyphs[0].glyphId, UInt32(0xE9))
        XCTAssertEqual(laidCombining.glyphs[0].advance, spaceAdvance, accuracy: 1e-4)
        XCTAssertEqual(laidCombining.sourceCharCount, 2)
        XCTAssertNotNil(CTFontCreatePathForGlyph(font, composedGlyph, nil))
    }

    func testResolvedFontFromFontKeyAndInvalidFontOrSizeFallbacks() {
        let shaper = CoreTextMonospaceShaper()
        let resolved = shaper.resolvedFont(.monospace(), size: 15)
        XCTAssertEqual(Float(CTFontGetSize(resolved)), 15, accuracy: 1e-5)
        let laid = shaper.shape("ab", resolvedFont: resolved)
        XCTAssertEqual(laid.glyphs.count, 2)
        XCTAssertTrue(laid.glyphs.allSatisfy { $0.glyphId != 0 })
        XCTAssertTrue(laid.width.isFinite && laid.width > 0)

        let invalidSize = shaper.resolvedFont(.monospace(), size: .nan)
        XCTAssertEqual(Float(CTFontGetSize(invalidSize)), DEFAULT_FONT_SIZE, accuracy: 1e-5)

        // Unknown family falls back to a CoreText system font without failing.
        let unknown = FontKey("Kestrel Missing Font Family")
        let fallbackFont = shaper.resolvedFont(unknown, size: 14)
        XCTAssertTrue(shaper.charAdvance(for: fallbackFont).isFinite)
        XCTAssertTrue(shaper.charAdvance(for: fallbackFont) > 0)
        let fallback = shaper.shape("hello", font: unknown, size: 14)
        XCTAssertEqual(fallback.glyphs.count, 5)
        XCTAssertTrue(fallback.glyphs.allSatisfy { $0.glyphId != 0 })
        XCTAssertTrue(fallback.width.isFinite && fallback.width > 0)

        // A CTFont can carry a non-finite size; metrics must sanitize instead
        // of poisoning frame primitives.
        let nanFont = CTFontCreateWithName("Menlo-Regular" as CFString, .nan, nil)
        let nanMetrics = shaper.fontMetrics(nanFont)
        XCTAssertTrue(nanMetrics.ascent.isFinite && nanMetrics.descent.isFinite)
        XCTAssertTrue(nanMetrics.lineHeight.isFinite && nanMetrics.lineHeight > 0)
        let nanAdvance = shaper.charAdvance(for: nanFont)
        XCTAssertTrue(nanAdvance.isFinite && nanAdvance > 0)
    }

    // architecture §4.4: zero-advance CTRun glyphs (Thai tone mark after
    // ก) are emitted with their own position/advance rather than dropped.
    func testZeroAdvanceCTRunGlyphsArePreserved() {
        let shaper = CoreTextMonospaceShaper()
        let font = monoFont(size: 14)
        let line = "ก้"
        let expected = ctLineGlyphs(line, font: font)
        XCTAssertEqual(expected.count, 2)
        XCTAssertTrue(expected.contains { $0.advance == 0 })
        XCTAssertTrue(expected.allSatisfy { $0.face == .fallback })
        let laid = shaper.shape(line, resolvedFont: font)
        XCTAssertEqual(laid.clusters.count, 1)
        XCTAssertEqual(laid.clusters[0].charRange, 0..<2)
        XCTAssertEqual(laid.clusters[0].byteRange, 0..<line.utf8.count)
        XCTAssertEqual(laid.glyphs.count, expected.count)
        for (glyph, sample) in zip(laid.glyphs, expected) {
            XCTAssertEqual(glyph.clusterIndex, 0)
            XCTAssertEqual(glyph.glyphId, UInt32(sample.glyph))
            XCTAssertEqual(glyph.x, sample.x, accuracy: 1e-4)
            XCTAssertEqual(glyph.advance, sample.advance, accuracy: 1e-4)
            XCTAssertEqual(glyph.face, .fallback)
        }
        XCTAssertNil(
            LaidOutLine.invariantViolation(
                runs: laid.runs, glyphs: laid.glyphs, clusters: laid.clusters))
    }

    // architecture §4.4: non-ASCII clusters may shape to multiple CTRun glyphs.
    // Emit every glyph in CoreText order with its own position/advance and face
    // classification instead of truncating to a one-glyph-per-cluster contract.
    func testMultiGlyphClustersEmitEveryCTRunGlyphWithOffsetsAndFaces() {
        let shaper = CoreTextMonospaceShaper()
        let font = monoFont(size: 14)
        let spaceAdvance = shaper.charAdvance(for: font)

        // Menlo a + U+0323 + U+0301: one grapheme cluster, two Menlo glyphs.
        let combining = "a\u{0323}\u{0301}"
        let expectedCombining = ctLineGlyphs(combining, font: font)
        XCTAssertEqual(expectedCombining.count, 2)
        XCTAssertTrue(expectedCombining.allSatisfy { $0.face == .primary })
        let laidCombining = shaper.shape(combining, resolvedFont: font)
        XCTAssertEqual(laidCombining.clusters.count, 1)
        let cluster = laidCombining.clusters[0]
        XCTAssertEqual(cluster.charRange, 0..<3)
        XCTAssertEqual(cluster.byteRange, 0..<combining.utf8.count)
        XCTAssertEqual(cluster.x, 0)
        XCTAssertEqual(cluster.advance, spaceAdvance, accuracy: 1e-4)
        XCTAssertEqual(laidCombining.glyphs.count, expectedCombining.count)
        for (glyph, expected) in zip(laidCombining.glyphs, expectedCombining) {
            XCTAssertEqual(glyph.clusterIndex, 0)
            XCTAssertEqual(glyph.glyphId, UInt32(expected.glyph))
            XCTAssertEqual(glyph.x, expected.x, accuracy: 1e-4)
            XCTAssertEqual(glyph.advance, expected.advance, accuracy: 1e-4)
            XCTAssertEqual(glyph.face, .primary)
        }
        XCTAssertNotEqual(laidCombining.glyphs[0].advance, spaceAdvance)
        XCTAssertNil(
            LaidOutLine.invariantViolation(
                runs: laidCombining.runs, glyphs: laidCombining.glyphs,
                clusters: laidCombining.clusters))
        XCTAssertEqual(laidCombining.width, spaceAdvance, accuracy: 1e-4)

        // Devanagari क्: two glyphs from the fallback Devanagari face, not Menlo.
        let devanagari = "क्"
        let expectedDevanagari = ctLineGlyphs(devanagari, font: font)
        XCTAssertEqual(expectedDevanagari.count, 2)
        XCTAssertTrue(expectedDevanagari.allSatisfy { $0.face == .fallback })
        XCTAssertTrue(expectedDevanagari.allSatisfy { $0.fontName != "Menlo-Regular" })
        let laidDevanagari = shaper.shape(devanagari, resolvedFont: font)
        XCTAssertEqual(laidDevanagari.clusters.count, 1)
        let devanagariCluster = laidDevanagari.clusters[0]
        XCTAssertEqual(devanagariCluster.charRange, 0..<2)
        XCTAssertEqual(devanagariCluster.byteRange, 0..<devanagari.utf8.count)
        XCTAssertEqual(
            devanagariCluster.advance,
            Float(graphemeWidth(devanagari)) * spaceAdvance, accuracy: 1e-4)
        XCTAssertEqual(laidDevanagari.glyphs.count, expectedDevanagari.count)
        for (glyph, expected) in zip(laidDevanagari.glyphs, expectedDevanagari) {
            XCTAssertEqual(glyph.clusterIndex, 0)
            XCTAssertEqual(glyph.glyphId, UInt32(expected.glyph))
            XCTAssertEqual(glyph.x, expected.x, accuracy: 1e-4)
            XCTAssertEqual(glyph.advance, expected.advance, accuracy: 1e-4)
            XCTAssertEqual(glyph.face, .fallback)
        }
        XCTAssertNil(
            LaidOutLine.invariantViolation(
                runs: laidDevanagari.runs, glyphs: laidDevanagari.glyphs,
                clusters: laidDevanagari.clusters))

        // 中: CoreText fallback PingFang glyph, explicitly not a Menlo glyph.
        let chinese = "中"
        let expectedChinese = ctLineGlyphs(chinese, font: font)
        XCTAssertEqual(expectedChinese.count, 1)
        XCTAssertEqual(expectedChinese[0].face, .fallback)
        XCTAssertEqual(expectedChinese[0].fontName, "PingFangSC-Regular")
        let laidChinese = shaper.shape(chinese, resolvedFont: font)
        XCTAssertEqual(laidChinese.clusters.count, 1)
        XCTAssertEqual(
            laidChinese.clusters[0].advance, 2 * spaceAdvance, accuracy: 1e-4)
        XCTAssertEqual(laidChinese.glyphs.count, 1)
        XCTAssertEqual(laidChinese.glyphs[0].glyphId, UInt32(expectedChinese[0].glyph))
        XCTAssertEqual(laidChinese.glyphs[0].face, .fallback)
        XCTAssertEqual(laidChinese.glyphs[0].advance, expectedChinese[0].advance, accuracy: 1e-4)
        XCTAssertNil(
            LaidOutLine.invariantViolation(
                runs: laidChinese.runs, glyphs: laidChinese.glyphs,
                clusters: laidChinese.clusters))
    }

    // architecture §4.4: control characters remain zero-width and never emit
    // glyph 0 or the CoreText 0xFFFF control/notdef placeholder.
    func testLeadingAndTrailingControlsEmitNoNotdefGlyphs() {
        let shaper = CoreTextMonospaceShaper()
        let font = monoFont(size: 14)
        let spaceAdvance = shaper.charAdvance(for: font)
        let controlGlyphs: Set<UInt32> = [0, 0xFFFF]

        for line in ["\u{07}abc", "\u{1B}\u{7F}abc", "\u{0001}é"] {
            let laid = shaper.shape(line, resolvedFont: font)
            XCTAssertTrue(
                laid.glyphs.allSatisfy { !controlGlyphs.contains($0.glyphId) }, line)
            XCTAssertTrue(
                LaidOutLine.invariantViolation(
                    runs: laid.runs, glyphs: laid.glyphs, clusters: laid.clusters) == nil,
                line)
        }

        let asciiLeading = shaper.shape("\u{07}abc", resolvedFont: font)
        XCTAssertEqual(asciiLeading.clusters.count, 4)
        XCTAssertEqual(asciiLeading.clusters[0].charRange, 0..<1)
        XCTAssertEqual(asciiLeading.clusters[0].advance, 0)
        XCTAssertEqual(asciiLeading.glyphs.count, 3)
        XCTAssertEqual(asciiLeading.glyphs.map { $0.clusterIndex }, [1, 2, 3])
        XCTAssertTrue(asciiLeading.glyphs.allSatisfy { $0.face == .primary })
        XCTAssertEqual(asciiLeading.glyphs[0].x, 0, accuracy: 1e-4)
        XCTAssertEqual(asciiLeading.glyphs[1].x, spaceAdvance, accuracy: 1e-4)

        let asciiTrailing = shaper.shape("a\u{07}", resolvedFont: font)
        XCTAssertEqual(asciiTrailing.clusters.count, 1)
        XCTAssertEqual(asciiTrailing.clusters[0].charRange, 0..<2)
        XCTAssertEqual(asciiTrailing.glyphs.count, 1)
        XCTAssertEqual(asciiTrailing.glyphs[0].glyphId, UInt32(glyphs("a", font: font)[0]))

        let nonASCIITrailing = shaper.shape("é\u{07}", resolvedFont: font)
        XCTAssertEqual(nonASCIITrailing.clusters.count, 1)
        XCTAssertEqual(nonASCIITrailing.clusters[0].charRange, 0..<2)
        XCTAssertEqual(nonASCIITrailing.clusters[0].byteRange, 0..<3)
        XCTAssertEqual(nonASCIITrailing.glyphs.count, 1)
        XCTAssertEqual(
            nonASCIITrailing.glyphs[0].glyphId,
            UInt32(glyphs("é", font: font)[0]))
        XCTAssertFalse(controlGlyphs.contains(nonASCIITrailing.glyphs[0].glyphId))
    }

    // architecture §4.4 / §6.2: cache identity includes tab width, resolved font,
    // and the actual column advance so tabWidth/advance changes cannot reuse a
    // stale shaped line.
    func testLayoutCacheKeysTabWidthAndExplicitAdvance() {
        let cache = LayoutCache(capacity: 8)
        let fontKey = FontKey.monospace()
        let ctFont = monoFont(size: 14)
        let shaper4 = CoreTextMonospaceShaper(tabWidth: 4)
        let shaper8 = CoreTextMonospaceShaper(tabWidth: 8)
        let advance = shaper4.charAdvance(for: ctFont)
        let line = "a\tb"

        let four = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper4, ctFont: ctFont)
        let eight = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper8, ctFont: ctFont)
        XCTAssertNotEqual(four.width, eight.width)
        XCTAssertEqual(cache.stats.misses, 2)

        let fourAgain = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper4, ctFont: ctFont)
        let eightAgain = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper8, ctFont: ctFont)
        XCTAssertTrue(fourAgain === four)
        XCTAssertTrue(eightAgain === eight)
        XCTAssertEqual(cache.stats.hits, 2)

        let explicit = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper4, ctFont: ctFont,
            advancePerColumn: advance * 2)
        XCTAssertNotEqual(explicit.width, four.width)
        XCTAssertEqual(cache.stats.misses, 3)
        let sameExplicit = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper4, ctFont: ctFont,
            advancePerColumn: advance * 2)
        XCTAssertTrue(sameExplicit === explicit)
        let defaultAdvance = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper4, ctFont: ctFont,
            advancePerColumn: advance)
        XCTAssertTrue(defaultAdvance === four)
        let invalidAdvance = cache.layoutCoreText(
            line, font: fontKey, size: 14, shaper: shaper4, ctFont: ctFont,
            advancePerColumn: .nan)
        XCTAssertTrue(invalidAdvance === four)
    }

    // architecture §4.4 / §6.2: cache entries are keyed by shaper/font identity;
    // the scalar-id test shaper and real-CGGlyph CoreText shaper must never
    // contaminate each other even with identical text/font/size.
    func testLayoutCacheIsolatesCoreTextAndMonospaceEntries() {
        let cache = LayoutCache(capacity: 8)
        let monospace = MonospaceShaper()
        let coreText = CoreTextMonospaceShaper()
        let font = FontKey.monospace()
        let ctFont = monoFont(size: 14)
        let menloAlpha = glyphs("abc", font: ctFont).map { UInt32($0) }

        let scalarLine = cache.layout("abc", font: font, size: 14, shaper: monospace)
        let coreLine = cache.layoutCoreText(
            "abc", font: font, size: 14, shaper: coreText, ctFont: ctFont)
        XCTAssertEqual(scalarLine.glyphs.map { $0.glyphId }, [97, 98, 99])
        XCTAssertEqual(coreLine.glyphs.map { $0.glyphId }, menloAlpha)
        XCTAssertNotEqual(coreLine.glyphs.map { $0.glyphId }, scalarLine.glyphs.map { $0.glyphId })
        XCTAssertEqual(cache.stats.misses, 2)

        let scalarAgain = cache.layout("abc", font: font, size: 14, shaper: monospace)
        let coreAgain = cache.layoutCoreText(
            "abc", font: font, size: 14, shaper: coreText, ctFont: ctFont)
        XCTAssertTrue(scalarAgain === scalarLine)
        XCTAssertTrue(coreAgain === coreLine)
        XCTAssertEqual(cache.stats.hits, 2)

        // Same FontKey and size with a different CTFont still gets its own entry.
        let pingFang = CTFontCreateWithName("PingFangSC-Regular" as CFString, 14, nil)
        let pingFangLine = cache.layoutCoreText(
            "abc", font: font, size: 14, shaper: coreText, ctFont: pingFang)
        XCTAssertNotEqual(
            pingFangLine.glyphs.map { $0.glyphId }, coreLine.glyphs.map { $0.glyphId })
        XCTAssertEqual(cache.stats.misses, 3)
    }
}
