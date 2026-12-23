import CoreText
import XCTest

@testable import KestrelText

/// U0-FaceIdentity (architecture §4.4 / §6.1–6.2; UIKit cutover plan §2.7
/// item 3 / §7 blocker 1): real resolved CoreText face identity per shaped
/// glyph so a direct renderer can select the actual fallback CTFont/atlas
/// key instead of painting fallback glyphs through the primary font.
final class GlyphFaceIdentityTests: XCTestCase {
    private func monoFont(_ size: CGFloat = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    }

    private func postScriptName(_ font: CTFont) -> String {
        CTFontCopyPostScriptName(font) as String
    }

    // Real CoreText fallback shaping carries the actual resolved fallback
    // PostScript face (not the primary Menlo face), with sanitized point
    // size, real CT glyph ids, and stable equality across shaper calls.
    func testFallbackGlyphsCarryResolvedFaceIdentityDistinctFromPrimary() {
        let shaper = CoreTextMonospaceShaper()
        let font = monoFont(14)
        let primaryName = postScriptName(font)
        XCTAssertEqual(primaryName, "Menlo-Regular")

        let chinese = shaper.shape("中", resolvedFont: font)
        XCTAssertEqual(chinese.glyphs.count, 1)
        let chineseGlyph = chinese.glyphs[0]
        XCTAssertEqual(chineseGlyph.face, .fallback)
        let chineseFace = chineseGlyph.faceIdentity
        XCTAssertNotNil(chineseFace)
        XCTAssertNotEqual(chineseFace?.postScriptName, primaryName)
        XCTAssertEqual(chineseFace?.postScriptName, "PingFangSC-Regular")
        XCTAssertEqual(chineseFace?.pointSize, 14)
        XCTAssertNotEqual(chineseGlyph.glyphId, UInt32(0x4E2D))
        XCTAssertNotNil(
            CTFontCreatePathForGlyph(
                chineseFace!.resolvedFont(), CGGlyph(chineseGlyph.glyphId), nil))

        let devanagari = "क्"
        let devanagariLine = shaper.shape(devanagari, resolvedFont: font)
        XCTAssertEqual(devanagariLine.glyphs.count, 2)
        XCTAssertTrue(devanagariLine.glyphs.allSatisfy { $0.face == .fallback })
        for glyph in devanagariLine.glyphs {
            let face = glyph.faceIdentity
            XCTAssertNotNil(face)
            XCTAssertNotEqual(face?.postScriptName, primaryName)
            XCTAssertFalse(face!.postScriptName.isEmpty)
            XCTAssertEqual(face?.pointSize, 14)
            XCTAssertNotEqual(face, chineseFace, "Devanagari face must differ from Chinese face")
            XCTAssertNotEqual(glyph.glyphId, UInt32(Unicode.Scalar(devanagari.unicodeScalars.first!).value))
        }
        // Every glyph from the same fallback run shares one identity.
        XCTAssertEqual(
            devanagariLine.glyphs[0].faceIdentity,
            devanagariLine.glyphs[1].faceIdentity)

        // Primary ASCII and primary combining glyphs carry the primary face
        // identity, distinct from every fallback identity.
        let combining = shaper.shape("a\u{0323}\u{0301}", resolvedFont: font)
        XCTAssertEqual(combining.glyphs.count, 2)
        XCTAssertTrue(combining.glyphs.allSatisfy { $0.face == .primary })
        let primaryFace = combining.glyphs[0].faceIdentity
        XCTAssertEqual(primaryFace?.postScriptName, primaryName)
        XCTAssertEqual(primaryFace?.pointSize, 14)
        XCTAssertEqual(combining.glyphs[1].faceIdentity, primaryFace)
        XCTAssertNotEqual(primaryFace, chineseFace)

        let ascii = shaper.shape("abc", resolvedFont: font)
        XCTAssertTrue(ascii.glyphs.allSatisfy { $0.face == .primary })
        XCTAssertTrue(ascii.glyphs.allSatisfy { $0.faceIdentity == primaryFace })

        // Same fallback font/size yields stable equal identity across
        // separately created CTFont instances and repeated shaping.
        let secondFont = monoFont(14)
        let chineseAgain = shaper.shape("中", resolvedFont: secondFont)
        XCTAssertEqual(chineseAgain.glyphs[0].faceIdentity, chineseFace)
        let pingFang = CTFontCreateWithName(
            "PingFangSC-Regular" as CFString, 14, nil)
        XCTAssertEqual(GlyphFaceIdentity(font: pingFang), chineseFace)
        XCTAssertEqual(GlyphFaceIdentity(font: monoFont(14)), primaryFace)
        let hashSet: Set<GlyphFaceIdentity> = [chineseFace!, faceOf(chineseAgain)!]
        XCTAssertEqual(hashSet.count, 1)

        // Different point size changes identity.
        let chinese18 = shaper.shape("中", resolvedFont: monoFont(18))
        XCTAssertNotEqual(chinese18.glyphs[0].faceIdentity, chineseFace)
        XCTAssertEqual(chinese18.glyphs[0].faceIdentity?.pointSize, 18)

        // resolvedFont recreates a usable CTFont with the captured face/size.
        let resolvedPrimary = primaryFace!.resolvedFont()
        XCTAssertEqual(postScriptName(resolvedPrimary), primaryName)
        XCTAssertEqual(Float(CTFontGetSize(resolvedPrimary)), 14, accuracy: 1e-5)
        let resolvedFallback = chineseFace!.resolvedFont()
        XCTAssertEqual(
            postScriptName(resolvedFallback), chineseFace!.postScriptName)
        XCTAssertEqual(Float(CTFontGetSize(resolvedFallback)), 14, accuracy: 1e-5)
        XCTAssertNotNil(
            CTFontCreatePathForGlyph(
                resolvedFallback, CGGlyph(chineseGlyph.glyphId), nil))
    }

    private func faceOf(_ line: LaidOutLine) -> GlyphFaceIdentity? {
        line.glyphs.first?.faceIdentity
    }

    // Mixed primary/fallback clusters on one line preserve the primary/
    // fallback classification and each glyph's real resolved face.
    func testMixedLineClustersPreservePerGlyphFaceIdentity() {
        let shaper = CoreTextMonospaceShaper()
        let font = monoFont(16)
        let line = "a中bक्"
        let laid = shaper.shape(line, resolvedFont: font)
        XCTAssertGreaterThanOrEqual(laid.clusters.count, 4)
        XCTAssertGreaterThanOrEqual(laid.glyphs.count, 5)

        let primaryName = postScriptName(font)
        let fallbackFaces = laid.glyphs
            .filter { $0.face == .fallback }
            .compactMap { $0.faceIdentity }
        XCTAssertFalse(fallbackFaces.isEmpty)
        XCTAssertTrue(fallbackFaces.allSatisfy { $0.postScriptName != primaryName })
        XCTAssertTrue(fallbackFaces.allSatisfy { $0.pointSize == 16 })
        let primaryFaces = laid.glyphs
            .filter { $0.face == .primary }
            .compactMap { $0.faceIdentity }
        XCTAssertFalse(primaryFaces.isEmpty)
        XCTAssertTrue(primaryFaces.allSatisfy { $0.postScriptName == primaryName })
        XCTAssertEqual(Set(primaryFaces).count, 1)
        XCTAssertTrue(
            laid.glyphs.allSatisfy { $0.faceIdentity != nil },
            "every CoreText-shaped glyph carries a resolved face identity")
        for glyph in laid.glyphs {
            if glyph.face == .fallback {
                XCTAssertNotEqual(glyph.faceIdentity?.postScriptName, primaryName)
            } else {
                XCTAssertEqual(glyph.faceIdentity?.postScriptName, primaryName)
            }
        }
        // Repeated shaping is Equatable-stable and keeps all positions.
        XCTAssertEqual(shaper.shape(line, resolvedFont: monoFont(16)), laid)
    }

    func testIdentityNormalizesPointSizeAndMatrixAndSupportsSourceCompat() {
        func requireSendable<T: Sendable>(_: T.Type) {}
        requireSendable(GlyphFaceIdentity.self)
        requireSendable(GlyphFaceIdentity.Matrix.self)
        requireSendable(GlyphFaceIdentity.Variation.self)

        let nan = GlyphFaceIdentity(postScriptName: "Menlo-Regular", pointSize: .nan)
        XCTAssertEqual(nan.pointSize, DEFAULT_FONT_SIZE)
        let negative = GlyphFaceIdentity(
            postScriptName: "Menlo-Regular", pointSize: -3)
        XCTAssertEqual(negative.pointSize, DEFAULT_FONT_SIZE)
        let normalizedMatrix = GlyphFaceIdentity.Matrix(
            a: .nan, b: .infinity, c: 0, d: .nan, tx: .nan, ty: 1.5)
        XCTAssertEqual(normalizedMatrix.a, 1)
        XCTAssertEqual(normalizedMatrix.b, 0)
        XCTAssertEqual(normalizedMatrix.d, 1)
        XCTAssertEqual(normalizedMatrix.tx, 0)
        XCTAssertEqual(normalizedMatrix.ty, 1.5)
        let nanFont = CTFontCreateWithName(
            "Menlo-Regular" as CFString, .nan, nil)
        XCTAssertEqual(
            GlyphFaceIdentity(font: nanFont).pointSize, DEFAULT_FONT_SIZE)

        // Legacy Glyph initializer / GlyphFace API remain source-compatible.
        let legacyGlyph = Glyph(
            clusterIndex: 0, glyphId: 65, x: 0, advance: 6, face: .primary)
        XCTAssertEqual(legacyGlyph.face, .primary)
        XCTAssertNil(legacyGlyph.faceIdentity)
        XCTAssertNotEqual(GlyphFace.primary, GlyphFace.fallback)
    }
}
