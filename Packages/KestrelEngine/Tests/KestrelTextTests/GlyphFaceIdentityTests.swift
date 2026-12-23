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
    func testFallbackGlyphsCarryResolvedFaceIdentityDistinctFromPrimary() throws {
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
        let resolvedChinese = try XCTUnwrap(chineseFace?.resolvedFont())
        XCTAssertNotNil(
            CTFontCreatePathForGlyph(
                resolvedChinese, CGGlyph(chineseGlyph.glyphId), nil))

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
        let resolvedPrimary = try XCTUnwrap(primaryFace?.resolvedFont())
        XCTAssertEqual(postScriptName(resolvedPrimary), primaryName)
        XCTAssertEqual(Float(CTFontGetSize(resolvedPrimary)), 14, accuracy: 1e-5)
        XCTAssertEqual(
            GlyphFaceIdentity(font: resolvedPrimary), primaryFace)
        let resolvedFallback = try XCTUnwrap(chineseFace?.resolvedFont())
        XCTAssertEqual(
            postScriptName(resolvedFallback), chineseFace?.postScriptName)
        XCTAssertEqual(Float(CTFontGetSize(resolvedFallback)), 14, accuracy: 1e-5)
        XCTAssertEqual(
            GlyphFaceIdentity(font: resolvedFallback), chineseFace)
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

    func testIdentityNormalizesPointSizeMatrixAndVariationsWithStableHashing() {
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

        // Variation values normalize, duplicate axes collapse with last-wins,
        // and storage is sorted by numeric axis identifier (not localized
        // axis names). Fields are immutable so Set/Dictionary invariants
        // cannot be broken after construction.
        let opsz = UInt32(0x6F70737A) // "opsz"
        let wght = UInt32(0x77676874) // "wght"
        XCTAssertEqual(GlyphFaceIdentity.Variation(axis: "wght", value: 1).axisIdentifier, wght)
        let nanVariation = GlyphFaceIdentity.Variation(
            axisIdentifier: opsz, value: .nan)
        XCTAssertEqual(nanVariation.value, 0)
        XCTAssertEqual(nanVariation.axisTag, "opsz")
        XCTAssertEqual(nanVariation.axis, "opsz")
        let nonPrintable = GlyphFaceIdentity.Variation(
            axisIdentifier: 1, value: 2)
        XCTAssertNil(nonPrintable.axisTag)
        XCTAssertEqual(nonPrintable.axis, "1")

        let identityA = GlyphFaceIdentity(
            postScriptName: "Menlo-Regular",
            pointSize: .nan,
            matrix: normalizedMatrix,
            variations: [
                GlyphFaceIdentity.Variation(axisIdentifier: wght, value: 300),
                nanVariation,
                GlyphFaceIdentity.Variation(axisIdentifier: wght, value: 500),
            ])
        let identityB = GlyphFaceIdentity(
            postScriptName: "Menlo-Regular",
            pointSize: DEFAULT_FONT_SIZE,
            matrix: normalizedMatrix,
            variations: [
                GlyphFaceIdentity.Variation(axisIdentifier: opsz, value: 0),
                GlyphFaceIdentity.Variation(axisIdentifier: wght, value: 500),
            ])
        XCTAssertEqual(identityA, identityB)
        XCTAssertEqual(identityA.variations.map { $0.axisIdentifier }, [opsz, wght])
        XCTAssertEqual(identityA.variations.last?.value, 500)
        XCTAssertEqual(Set([identityA]), Set([identityB]))
        var set: Set<GlyphFaceIdentity> = [identityA]
        XCTAssertTrue(set.contains(identityB))
        set.insert(identityB)
        XCTAssertEqual(set.count, 1)
        let dictionary: [GlyphFaceIdentity: Int] = [identityA: 7]
        XCTAssertEqual(dictionary[identityB], 7)

        // Legacy Glyph initializer / GlyphFace API remain source-compatible.
        let legacyGlyph = Glyph(
            clusterIndex: 0, glyphId: 65, x: 0, advance: 6, face: .primary)
        XCTAssertEqual(legacyGlyph.face, .primary)
        XCTAssertNil(legacyGlyph.faceIdentity)
        XCTAssertNotEqual(GlyphFace.primary, GlyphFace.fallback)

        // CoreText-shaped glyph equality includes the resolved identity; a
        // hand-built glyph with nil identity is not equal even with the same
        // glyph id/position/advance.
        let shaped = CoreTextMonospaceShaper()
            .shape("a", resolvedFont: monoFont(14)).glyphs[0]
        let handBuilt = Glyph(
            clusterIndex: shaped.clusterIndex, glyphId: shaped.glyphId,
            x: shaped.x, advance: shaped.advance, face: .primary)
        XCTAssertNotNil(shaped.faceIdentity)
        XCTAssertNotEqual(shaped, handBuilt)
        XCTAssertEqual(
            shaped,
            Glyph(
                clusterIndex: shaped.clusterIndex, glyphId: shaped.glyphId,
                x: shaped.x, advance: shaped.advance, face: .primary,
                faceIdentity: shaped.faceIdentity))
    }

    // Real variable font (KefaIII is installed on macOS): CoreText variation
    // dictionaries are keyed by NSNumber axis identifiers. Capturing,
    // applying, and validating must round-trip custom variation instances
    // and named variable instances, and must fail explicitly rather than
    // substituting Helvetica or silently returning the wrong weight.
    func testVariableFontAxisIdentifierCaptureAndValidatedRecreation() throws {
        let base = CTFontCreateWithName(
            "KefaIII-Regular" as CFString, 14, nil)
        let basePS = postScriptName(base)
        guard basePS == "KefaIII-Regular" else {
            throw XCTSkip("KefaIII variable font not installed")
        }
        let bold = CTFontCreateWithName("KefaIII-Bold" as CFString, 14, nil)
        guard postScriptName(bold) == "KefaIII-Bold" else {
            throw XCTSkip("KefaIII variable font not installed")
        }

        // Actual axis identifier from CTFontCopyVariation (numeric NSNumber).
        let boldVariation = try XCTUnwrap(
            CTFontCopyVariation(bold) as NSDictionary?)
        let axisNumber = try XCTUnwrap(
            boldVariation.allKeys.first(where: { $0 is NSNumber }) as? NSNumber)
        let axisIdentifier = axisNumber.uint32Value
        XCTAssertEqual(axisIdentifier, UInt32(0x77676874)) // "wght"
        XCTAssertEqual(
            (boldVariation[axisNumber] as? NSNumber)?.doubleValue, 700)

        // Create a custom variable instance wght=350 through CoreText.
        let attributes: [String: Any] = [
            kCTFontVariationAttribute as String: [
                NSNumber(value: axisIdentifier): NSNumber(value: 350.0)
            ]
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(
            attributes as CFDictionary)
        let custom = CTFontCreateCopyWithAttributes(
            base, 14, nil, descriptor)
        let customPS = postScriptName(custom)
        XCTAssertEqual(customPS, "KefaIII-Regular_wght15E0000")
        let customIdentity = GlyphFaceIdentity(font: custom)
        XCTAssertEqual(customIdentity.postScriptName, customPS)
        XCTAssertEqual(customIdentity.pointSize, 14)
        XCTAssertEqual(customIdentity.variations.count, 1)
        XCTAssertEqual(customIdentity.variations[0].axisIdentifier, axisIdentifier)
        XCTAssertEqual(customIdentity.variations[0].axisTag, "wght")
        XCTAssertEqual(customIdentity.variations[0].value, 350, accuracy: 1e-6)

        let customRecreated = try XCTUnwrap(customIdentity.resolvedFont())
        XCTAssertEqual(GlyphFaceIdentity(font: customRecreated), customIdentity)
        XCTAssertEqual(postScriptName(customRecreated), customPS)
        let recreatedVariation = try XCTUnwrap(
            CTFontCopyVariation(customRecreated) as NSDictionary?)
        let recreatedWeight = try XCTUnwrap(
            (recreatedVariation[NSNumber(value: axisIdentifier)] as? NSNumber)?
                .doubleValue)
        XCTAssertEqual(recreatedWeight, 350, accuracy: 1e-6)

        // Manual identities using either numeric identifier or 4-char tag
        // are equal to the captured identity and recreate faithfully.
        let numericManual = GlyphFaceIdentity(
            postScriptName: customPS, pointSize: 14,
            symbolicTraits: customIdentity.symbolicTraits,
            matrix: customIdentity.matrix,
            variations: [
                GlyphFaceIdentity.Variation(
                    axisIdentifier: axisIdentifier, value: 350)
            ])
        XCTAssertEqual(numericManual, customIdentity)
        XCTAssertNotNil(numericManual.resolvedFont())
        let tagManual = GlyphFaceIdentity(
            postScriptName: customPS, pointSize: 14,
            symbolicTraits: customIdentity.symbolicTraits,
            matrix: customIdentity.matrix,
            variations: [GlyphFaceIdentity.Variation(axis: "wght", value: 350)])
        XCTAssertEqual(tagManual, customIdentity)
        XCTAssertNotNil(tagManual.resolvedFont())

        // Named variable instance (KefaIII-Bold, wght=700) also round-trips
        // with the actual variation applied.
        let boldIdentity = GlyphFaceIdentity(font: bold)
        XCTAssertEqual(boldIdentity.variations.first?.axisIdentifier, axisIdentifier)
        XCTAssertEqual(boldIdentity.variations.first?.value, 700)
        let boldRecreated = try XCTUnwrap(boldIdentity.resolvedFont())
        XCTAssertEqual(GlyphFaceIdentity(font: boldRecreated), boldIdentity)
        let boldRecreatedVariation = try XCTUnwrap(
            CTFontCopyVariation(boldRecreated) as NSDictionary?)
        let boldRecreatedWeight = try XCTUnwrap(
            (boldRecreatedVariation[NSNumber(value: axisIdentifier)] as? NSNumber)?
                .doubleValue)
        XCTAssertEqual(boldRecreatedWeight, 700, accuracy: 1e-6)
        let boldAt700 = GlyphFaceIdentity(
            postScriptName: "KefaIII-Bold", pointSize: 14,
            symbolicTraits: boldIdentity.symbolicTraits,
            matrix: boldIdentity.matrix,
            variations: [
                GlyphFaceIdentity.Variation(
                    axisIdentifier: axisIdentifier, value: 700)
            ])
        XCTAssertEqual(boldAt700, boldIdentity)
        XCTAssertNotNil(boldAt700.resolvedFont())

        // Mismatched/inconsistent identity must fail explicitly (previously
        // it silently returned Bold at wght=700 or substituted Helvetica).
        let mismatched = GlyphFaceIdentity(
            postScriptName: "KefaIII-Bold", pointSize: 14,
            variations: [GlyphFaceIdentity.Variation(axis: "wght", value: 300)])
        XCTAssertNil(mismatched.resolvedFont())
        let unresolvable = GlyphFaceIdentity(
            postScriptName: "Kestrel Definitely Missing Variable Font",
            pointSize: 14)
        XCTAssertNil(unresolvable.resolvedFont())
    }

    // Bold/italic symbolic traits and non-identity font matrices survive
    // identity capture and validated CTFont recreation.
    func testBoldItalicTraitsAndNonIdentityMatrixRoundTrip() throws {
        let boldItalic = CTFontCreateWithName(
            "Menlo-BoldItalic" as CFString, 14, nil)
        guard postScriptName(boldItalic) == "Menlo-BoldItalic" else {
            throw XCTSkip("Menlo-BoldItalic not installed")
        }
        let traitIdentity = GlyphFaceIdentity(font: boldItalic)
        let classicMask =
            CTFontSymbolicTraits.boldTrait.rawValue
            | CTFontSymbolicTraits.italicTrait.rawValue
        XCTAssertNotEqual(traitIdentity.symbolicTraits & classicMask, 0)
        let traitRecreated = try XCTUnwrap(traitIdentity.resolvedFont())
        XCTAssertEqual(postScriptName(traitRecreated), "Menlo-BoldItalic")
        XCTAssertEqual(
            GlyphFaceIdentity(font: traitRecreated), traitIdentity)
        XCTAssertEqual(
            CTFontGetSymbolicTraits(traitRecreated).rawValue,
            traitIdentity.symbolicTraits)

        var requestedMatrix = CGAffineTransform(
            a: 2, b: 0.5, c: -0.25, d: 1.5, tx: 0, ty: 0)
        let matrixFont = CTFontCreateWithName(
            "Menlo-Regular" as CFString, 16, &requestedMatrix)
        let matrixIdentity = GlyphFaceIdentity(font: matrixFont)
        XCTAssertFalse(matrixIdentity.matrix.isIdentity)
        XCTAssertEqual(matrixIdentity.pointSize, 16)
        let actual = CTFontGetMatrix(matrixFont)
        XCTAssertEqual(matrixIdentity.matrix.a, Float(actual.a), accuracy: 1e-5)
        XCTAssertEqual(matrixIdentity.matrix.b, Float(actual.b), accuracy: 1e-5)
        XCTAssertEqual(matrixIdentity.matrix.c, Float(actual.c), accuracy: 1e-5)
        XCTAssertEqual(matrixIdentity.matrix.d, Float(actual.d), accuracy: 1e-5)
        let matrixRecreated = try XCTUnwrap(matrixIdentity.resolvedFont())
        let restored = CTFontGetMatrix(matrixRecreated)
        XCTAssertEqual(Float(restored.a), matrixIdentity.matrix.a, accuracy: 1e-5)
        XCTAssertEqual(Float(restored.b), matrixIdentity.matrix.b, accuracy: 1e-5)
        XCTAssertEqual(Float(restored.c), matrixIdentity.matrix.c, accuracy: 1e-5)
        XCTAssertEqual(Float(restored.d), matrixIdentity.matrix.d, accuracy: 1e-5)
        XCTAssertEqual(
            GlyphFaceIdentity(font: matrixRecreated), matrixIdentity)
    }
}
