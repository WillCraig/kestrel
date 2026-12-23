import KestrelText
import XCTest

@testable import KestrelRender

/// U0-FaceIdentity KDL1 v1 contract (UIKit cutover plan §2.7 item 3 /
/// §7 blocker 1): legacy/primary frames round-trip byte-identically with
/// unchanged wire format; face-tagged non-primary frames are refused loudly
/// instead of silently losing face metadata; decode yields primary faces.
final class FaceIdentityEncodeTests: XCTestCase {
    private func primaryFrame(faceIdentity: GlyphFaceIdentity? = nil) -> EncodedFrame {
        EncodedFrame(
            damage: [DamageRect(x: 0, y: 0, w: 100, h: 20)],
            primitives: [
                .rect(x: 0, y: 0, w: 100, h: 20, rgba: 0x282A36FF),
                .glyphRun(x: 8, y: 15, rgba: 0xF8F8F2FF, glyphs: [
                    EncodedGlyph(glyphID: 65, dx: 0, dy: 0, faceIdentity: faceIdentity),
                    EncodedGlyph(glyphID: 66, dx: 8, dy: 0, faceIdentity: faceIdentity),
                ]),
            ])
    }

    func testLegacyPrimaryFramesRoundTripByteIdenticallyWithUnchangedWire() throws {
        func requireSendable<T: Sendable>(_: T.Type) {}
        requireSendable(EncodedGlyph.self)

        let legacy = EncodedFrame(
            damage: [DamageRect(x: 0, y: 0, w: 100, h: 20)],
            primitives: [
                .rect(x: 0, y: 0, w: 100, h: 20, rgba: 0x282A36FF),
                .glyphRun(x: 8, y: 15, rgba: 0xF8F8F2FF, glyphs: [
                    EncodedGlyph(glyphID: 65, dx: 0, dy: 0),
                    EncodedGlyph(glyphID: 66, dx: 8, dy: 0),
                ]),
            ])
        XCTAssertNil(legacy.primitives[1].glyphFaceAt(0))
        let explicitNil = primaryFrame(faceIdentity: nil)
        XCTAssertEqual(legacy, explicitNil)
        let legacyBlob = try encode(legacy)
        let explicitBlob = try encode(explicitNil)
        XCTAssertEqual(legacyBlob, explicitBlob)
        XCTAssertEqual(Array(legacyBlob.prefix(4)), Array("KDL1".utf8))
        XCTAssertEqual(legacyBlob[4], 1)
        XCTAssertEqual(legacyBlob[5], 0)
        XCTAssertEqual(legacyBlob.count, try encodedLen(legacy))

        let decoded = try decode(legacyBlob)
        XCTAssertEqual(decoded, legacy)
        XCTAssertTrue(
            decoded.primitives.contains { primitive in
                guard case .glyphRun(_, _, _, let glyphs) = primitive else {
                    return true
                }
                return glyphs.allSatisfy {
                    $0.faceIdentity == nil && $0.isPrimaryFace
                }
            })
        XCTAssertEqual(try encode(decoded), legacyBlob)
    }

    func testNonPrimaryFaceTaggedGlyphIsRejectedExplicitlyByEncodeAndEncodedLen() throws {
        let face = GlyphFaceIdentity(
            postScriptName: "PingFangSC-Regular", pointSize: 14)
        let mixed = primaryFrame(faceIdentity: nil)
        var primitives = mixed.primitives
        guard case .glyphRun(let x, let y, let rgba, var glyphs) = primitives[1] else {
            return XCTFail("expected glyph run")
        }
        glyphs[1].faceIdentity = face
        primitives[1] = .glyphRun(x: x, y: y, rgba: rgba, glyphs: glyphs)
        let tagged = EncodedFrame(damage: mixed.damage, primitives: primitives)

        XCTAssertThrowsError(try encode(tagged)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }
        XCTAssertThrowsError(try encodedLen(tagged)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }
        var out: [UInt8] = [1, 2, 3]
        XCTAssertThrowsError(try encodeInto(tagged, &out)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }
        XCTAssertEqual(out, [1, 2, 3], "failed encodeInto must not mutate output")

        // A fully fallback-tagged run is likewise refused, not silently
        // encoded as primary glyph ids.
        let allFallback = primaryFrame(faceIdentity: face)
        XCTAssertThrowsError(try encode(allFallback)) { error in
            XCTAssertEqual(error as? EncodeError, .unsupportedNonPrimaryFace)
        }

        // The same frame with primary faces encodes/decodes byte-identically
        // and decode yields primary faces only.
        let primary = primaryFrame(faceIdentity: nil)
        let blob = try encode(primary)
        let decoded = try decode(blob)
        XCTAssertEqual(decoded, primary)
        guard case .glyphRun(_, _, _, let decodedGlyphs) = decoded.primitives[1]
        else {
            return XCTFail("expected glyph run")
        }
        XCTAssertTrue(decodedGlyphs.allSatisfy { $0.faceIdentity == nil })
    }

    func testEncodedGlyphFaceIdentityEqualityAndDefaultInitializer() {
        let face = GlyphFaceIdentity(
            postScriptName: "PingFangSC-Regular", pointSize: 14)
        let primary = EncodedGlyph(glyphID: 1, dx: 0, dy: 0)
        let explicitNil = EncodedGlyph(glyphID: 1, dx: 0, dy: 0, faceIdentity: nil)
        let fallback = EncodedGlyph(glyphID: 1, dx: 0, dy: 0, faceIdentity: face)
        XCTAssertEqual(primary, explicitNil)
        XCTAssertNotEqual(primary, fallback)
        XCTAssertTrue(primary.isPrimaryFace)
        XCTAssertFalse(fallback.isPrimaryFace)
        XCTAssertEqual(fallback.faceIdentity, face)
        XCTAssertEqual(
            GlyphFaceIdentity(postScriptName: "PingFangSC-Regular", pointSize: 14),
            face)
    }
}

private extension EncodedPrimitive {
    func glyphFaceAt(_ index: Int) -> GlyphFaceIdentity? {
        guard case .glyphRun(_, _, _, let glyphs) = self,
              glyphs.indices.contains(index)
        else { return nil }
        return glyphs[index].faceIdentity
    }
}
