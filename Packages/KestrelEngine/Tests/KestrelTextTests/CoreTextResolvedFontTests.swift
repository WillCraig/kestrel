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
