import XCTest

@testable import Kestrel

/// Unit tests for the KDL1 display-list codec (issue #3). The golden
/// layout and rejection cases mirror kestrel-core's
/// `crates/render/src/encode.rs` tests byte for byte, so the Swift
/// walker and the Rust decoder agree on exactly what is canonical.
final class DisplayListCodecTests: XCTestCase {
    private func sampleFrame() -> DisplayListFrame {
        DisplayListFrame(
            damage: [
                DisplayListDamageRect(x: 0, y: 0, w: 800, h: 20),
                DisplayListDamageRect(x: -4, y: 40, w: 10.5, h: 0),
            ],
            primitives: [
                .rect(x: 0, y: 0, w: 800, h: 20, rgba: 0x282A36FF),
                .glyphRun(x: 8, y: 16, rgba: 0xF8F8F2FF, glyphs: [
                    EncodedGlyph(glyphID: 68, dx: 0, dy: 0),
                    EncodedGlyph(glyphID: 69, dx: 7.5, dy: -0.5),
                ]),
                .caret(x: 15, y: 4, h: 14, rgba: 0xF8F8F2FF),
                .glyphRun(x: 0, y: 0, rgba: 0, glyphs: []),
            ])
    }

    func testRoundTripPreservesEverything() throws {
        let frame = sampleFrame()
        let blob = try DisplayListCodec.encode(frame)
        XCTAssertEqual(try DisplayListCodec.decode(blob), frame)
    }

    func testEmptyFrameIsHeaderOnlyAndFullRedraw() throws {
        let frame = DisplayListFrame()
        XCTAssertTrue(frame.isFullRedraw)
        let blob = try DisplayListCodec.encode(frame)
        XCTAssertEqual(blob.count, DisplayListCodec.headerSize)
        XCTAssertEqual(try DisplayListCodec.decode(blob), frame)
        XCTAssertFalse(sampleFrame().isFullRedraw)
    }

    func testGoldenLayoutIsPinned() throws {
        // Hand-derived from the documented table (same golden vector as
        // core's Rust test): header, one damage rect, one caret.
        let frame = DisplayListFrame(
            damage: [DisplayListDamageRect(x: 1, y: 2, w: 3, h: 4)],
            primitives: [.caret(x: 5, y: 6, h: 7, rgba: 0x11223344)])
        let blob = try DisplayListCodec.encode(frame)
        var expected: [UInt8] = []
        expected.append(contentsOf: Array("KDL1".utf8))
        expected.append(contentsOf: [1, 0]) // version
        expected.append(contentsOf: [0, 0]) // flags
        expected.append(contentsOf: [1, 0, 0, 0]) // primitives
        expected.append(contentsOf: [1, 0, 0, 0]) // damage
        expected.append(contentsOf: [0, 0, 0, 0]) // glyphs
        expected.append(contentsOf: [57, 0, 0, 0]) // total: 24+16+17
        for v in [Float(1), 2, 3, 4] {
            expected.append(contentsOf: withUnsafeBytes(of: v) { Array($0) })
        }
        expected.append(0x03)
        for v in [Float(5), 6, 7] {
            expected.append(contentsOf: withUnsafeBytes(of: v) { Array($0) })
        }
        expected.append(contentsOf: withUnsafeBytes(of: UInt32(0x11223344).littleEndian) { Array($0) })
        XCTAssertEqual(blob, expected)
    }

    func testDecodeRejectsCorruptionWithoutTrapping() throws {
        let blob = try DisplayListCodec.encode(sampleFrame())
        XCTAssertThrowsError(try DisplayListCodec.decode([])) { error in
            XCTAssertEqual(error as? DisplayListDecodeError, .truncated(offset: 0, needed: 4))
        }
        var b = blob
        b[0] = 88 // 'X'
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            XCTAssertEqual($0 as? DisplayListDecodeError, .badMagic)
        }
        b = blob
        b[4] = 9
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            XCTAssertEqual($0 as? DisplayListDecodeError, .unsupportedVersion(9))
        }
        b = blob
        b[6] = 1
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            XCTAssertEqual($0 as? DisplayListDecodeError, .unsupportedFlags(1))
        }
        b = blob
        b[20] = 1
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            guard case .lengthMismatch = $0 as? DisplayListDecodeError else {
                return XCTFail("expected lengthMismatch, got \($0)")
            }
        }
        // Every proper prefix must be an error, never a trap.
        for n in 0..<blob.count {
            XCTAssertThrowsError(try DisplayListCodec.decode(Array(blob.prefix(n))),
                                 "prefix \(n) must throw")
        }
        // Trailing byte with the declared length fixed up.
        b = blob
        b.append(0)
        let newLength = UInt32(b.count)
        b[20] = UInt8(newLength & 0xFF)
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            XCTAssertEqual($0 as? DisplayListDecodeError, .trailingBytes(offset: blob.count))
        }
        // Unknown tag: first primitive after header + 2 damage rects.
        b = blob
        b[DisplayListCodec.headerSize + 32] = 0x7F
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            XCTAssertEqual($0 as? DisplayListDecodeError,
                           .invalidTag(offset: DisplayListCodec.headerSize + 32, tag: 0x7F))
        }
        // Forged huge glyph count in a tiny blob.
        b = blob
        let countAt = DisplayListCodec.headerSize + 32 + 21 + 1 + 12
        b[countAt] = 0xFF
        b[countAt + 1] = 0xFF
        b[countAt + 2] = 0xFF
        b[countAt + 3] = 0xFF
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            guard case .truncated = $0 as? DisplayListDecodeError else {
                return XCTFail("expected truncated, got \($0)")
            }
        }
        // Lying glyph-total header field.
        b = blob
        b[16] = 9
        XCTAssertThrowsError(try DisplayListCodec.decode(b)) {
            XCTAssertEqual($0 as? DisplayListDecodeError, .invalidValue(offset: 16))
        }
        // Negative width must be rejected.
        var negative = sampleFrame()
        negative.primitives[0] = .rect(x: 0, y: 0, w: -1, h: 10, rgba: 0)
        XCTAssertThrowsError(try DisplayListCodec.encode(negative))
    }

    func testEncodeRejectsNonFiniteAndNegativeSizes() {
        var frame = sampleFrame()
        frame.primitives[0] = .rect(x: .nan, y: 0, w: 1, h: 1, rgba: 0)
        XCTAssertThrowsError(try DisplayListCodec.encode(frame))
        frame = sampleFrame()
        frame.damage[0].h = .infinity
        XCTAssertThrowsError(try DisplayListCodec.encode(frame))
    }

    func testReaderWalksZeroAllocationViews() throws {
        let blob = try DisplayListCodec.encode(sampleFrame())
        var reader = try DisplayListReader(bytes: blob)
        XCTAssertEqual(reader.damageCount, 2)
        XCTAssertEqual(reader.primitiveCount, 4)
        XCTAssertEqual(reader.glyphTotal, 2)
        XCTAssertEqual(reader.nextDamageRect(), DisplayListDamageRect(x: 0, y: 0, w: 800, h: 20))
        XCTAssertEqual(reader.nextDamageRect(), DisplayListDamageRect(x: -4, y: 40, w: 10.5, h: 0))
        XCTAssertNil(reader.nextDamageRect())

        guard case .rect(let x, let y, let w, let h, let rgba) = reader.nextPrimitive() else {
            return XCTFail("first primitive must be a rect")
        }
        XCTAssertEqual([x, y, w, h, Float(rgba)], [0, 0, 800, 20, Float(0x282A36FF)])

        guard case .glyphRun(let gx, let gy, _, let glyphOffset, let glyphCount) = reader.nextPrimitive() else {
            return XCTFail("second primitive must be a glyph run")
        }
        XCTAssertEqual(gx, 8)
        XCTAssertEqual(gy, 16)
        XCTAssertEqual(glyphCount, 2)
        XCTAssertEqual(reader.glyph(atGlyphOffset: glyphOffset, index: 0),
                       EncodedGlyph(glyphID: 68, dx: 0, dy: 0))
        XCTAssertEqual(reader.glyph(atGlyphOffset: glyphOffset, index: 1),
                       EncodedGlyph(glyphID: 69, dx: 7.5, dy: -0.5))

        guard case .caret = reader.nextPrimitive() else {
            return XCTFail("third primitive must be a caret")
        }
        guard case .glyphRun(_, _, _, _, 0) = reader.nextPrimitive() else {
            return XCTFail("fourth primitive must be an empty glyph run")
        }
        XCTAssertNil(reader.nextPrimitive())
    }

    func testColorPackingRoundTrips() {
        let packed = displayListRGBA(r: 0x11, g: 0x22, b: 0x33, a: 0x44)
        XCTAssertEqual(packed, 0x11223344)
        let c = displayListColorComponents(packed)
        XCTAssertEqual(c.r, Float(0x11) / 255, accuracy: 0.001)
        XCTAssertEqual(c.g, Float(0x22) / 255, accuracy: 0.001)
        XCTAssertEqual(c.b, Float(0x33) / 255, accuracy: 0.001)
        XCTAssertEqual(c.a, Float(0x44) / 255, accuracy: 0.001)
    }
}
