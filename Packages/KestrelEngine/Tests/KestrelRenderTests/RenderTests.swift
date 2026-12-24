import XCTest
@testable import KestrelRender

private struct FnMapper: GlyphMapper {
    var fn: (Unicode.Scalar) -> (UInt32, Float)
    mutating func map(_ ch: Unicode.Scalar) -> (glyphID: UInt32, advance: Float) { fn(ch) }
}

final class RenderTests: XCTestCase {
    private func sampleFrame() -> EncodedFrame {
        EncodedFrame(
            damage: [
                DamageRect(x: 0, y: 0, w: 800, h: 20),
                DamageRect(x: -4, y: 40, w: 10.5, h: 0),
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

    // core/crates/render/src/lib.rs::keeps_paint_order
    func testKeepsPaintOrder() {
        var dl = DisplayList()
        dl.push(.rect(x: 0, y: 0, w: 10, h: 10, rgba: 0x282A36FF))
        dl.push(.caret(x: 1, y: 0, h: 10, rgba: 0xF8F8F2FF))
        XCTAssertEqual(dl.len, 2)
        if case .rect = dl.primitives.first! {} else { XCTFail("expected rect first") }
        dl.clear()
        XCTAssertTrue(dl.isEmpty)
    }

    // encode.rs::round_trip_preserves_everything
    func testRoundTripPreservesEverything() throws {
        let frame = sampleFrame()
        let blob = try encode(frame)
        XCTAssertEqual(blob.count, try encodedLen(frame))
        XCTAssertEqual(try decode(blob), frame)
    }

    // encode.rs::empty_frame_is_header_only_and_full_redraw
    func testEmptyFrameIsHeaderOnlyAndFullRedraw() throws {
        let frame = EncodedFrame()
        XCTAssertTrue(frame.isFullRedraw)
        let blob = try encode(frame)
        XCTAssertEqual(blob.count, HEADER_SIZE)
        XCTAssertEqual(try decode(blob), frame)
        XCTAssertFalse(sampleFrame().isFullRedraw)
    }

    // encode.rs::golden_layout_is_pinned
    func testGoldenLayoutIsPinned() throws {
        let frame = EncodedFrame(
            damage: [DamageRect(x: 1, y: 2, w: 3, h: 4)],
            primitives: [.caret(x: 5, y: 6, h: 7, rgba: 0x11223344)])
        let blob = try encode(frame)
        var expected: [UInt8] = Array("KDL1".utf8)
        func u16(_ v: UInt16) { expected += [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func u32(_ v: UInt32) { expected += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)] }
        func f32(_ v: Float) { u32(v.bitPattern) }
        u16(1); u16(0); u32(1); u32(1); u32(0); u32(57)
        for v: Float in [1, 2, 3, 4] { f32(v) }
        expected.append(0x03)
        for v: Float in [5, 6, 7] { f32(v) }
        u32(0x11223344)
        XCTAssertEqual(blob, expected)
    }

    // encode.rs::display_list_adapter_maps_glyphs_with_advances
    func testDisplayListAdapterMapsGlyphsWithAdvances() throws {
        var list = DisplayList()
        list.push(.rect(x: 0, y: 0, w: 9, h: 9, rgba: 1))
        list.push(.glyphRun(x: 8, y: 16, text: "ab", rgba: 2))
        list.push(.caret(x: 1, y: 2, h: 3, rgba: 4))
        var mapper: any GlyphMapper = FnMapper { ch in (ch.value, 7.5) }
        let frame = frameFromDisplayList(list, damage: [], mapper: &mapper)
        XCTAssertTrue(frame.isFullRedraw)
        guard case let .glyphRun(x, y, _, glyphs) = frame.primitives[1] else {
            return XCTFail("expected glyph run")
        }
        XCTAssertEqual(x, 8); XCTAssertEqual(y, 16)
        XCTAssertEqual(glyphs[0], EncodedGlyph(glyphID: UInt32(UInt8(ascii: "a")), dx: 0, dy: 0))
        XCTAssertEqual(glyphs[1].dx, 7.5)
        let blob = try encodeDisplayList(list, damage: [], mapper: &mapper)
        XCTAssertEqual(try decode(blob), frame)
    }

    // encode.rs::encode_rejects_non_finite_and_negative_sizes
    func testEncodeRejectsNonFiniteAndNegativeSizes() throws {
        var f = sampleFrame()
        f.primitives[0] = .rect(x: .nan, y: 0, w: 1, h: 1, rgba: 0)
        XCTAssertThrowsError(try encode(f)) { error in
            guard case .nonFinite = error as? EncodeError else { return XCTFail("\(error)") }
        }
        f.primitives[0] = .rect(x: 0, y: 0, w: -1, h: 1, rgba: 0)
        XCTAssertEqual(try? encode(f), nil)
        do { _ = try encode(f); XCTFail("expected error") } catch {
            XCTAssertEqual(error as? EncodeError, .negativeSize)
        }
        f.damage[0].h = .infinity
        do { _ = try encode(f); XCTFail("expected error") } catch {
            guard case .nonFinite = error as? EncodeError else { return XCTFail("\(error)") }
        }
    }

    // encode.rs::decode_rejects_corruption_without_panicking
    func testDecodeRejectsCorruptionWithoutPanicking() throws {
        let blob = try encode(sampleFrame())
        XCTAssertEqual(try? decode([]), nil)
        do { _ = try decode([]) } catch {
            XCTAssertEqual(error as? DecodeError, .truncated(offset: 0, needed: 4))
        }
        var b = blob; b[0] = UInt8(ascii: "X")
        XCTAssertEqual(try? decode(b), nil)
        b = blob; b[4] = 9
        do { _ = try decode(b) } catch {
            XCTAssertEqual(error as? DecodeError, .unsupportedVersion(9))
        }
        b = blob; b[6] = 1
        do { _ = try decode(b) } catch {
            XCTAssertEqual(error as? DecodeError, .unsupportedFlags(1))
        }
        b = blob; b[20] = 1
        do { _ = try decode(b); XCTFail() } catch {
            guard case .lengthMismatch = error as? DecodeError else { return XCTFail("\(error)") }
        }
        for n in 0..<blob.count {
            XCTAssertThrowsError(try decode(Array(blob[..<n])), "prefix \(n)")
        }
        b = blob; b.append(0)
        let newLen = UInt32(b.count)
        b[20] = UInt8(newLen & 0xFF); b[21] = UInt8((newLen >> 8) & 0xFF)
        b[22] = UInt8((newLen >> 16) & 0xFF); b[23] = UInt8(newLen >> 24)
        do { _ = try decode(b) } catch {
            XCTAssertEqual(error as? DecodeError, .trailingBytes(offset: blob.count))
        }
        b = blob; b[HEADER_SIZE + 32] = 0x7F
        do { _ = try decode(b) } catch {
            XCTAssertEqual(error as? DecodeError, .invalidTag(offset: HEADER_SIZE + 32, tag: 0x7F))
        }
        b = blob
        let countAt = HEADER_SIZE + 32 + 21 + 1 + 12
        for i in 0..<4 { b[countAt + i] = [0xFF, 0xFF, 0xFF, 0xFF][i] }
        do { _ = try decode(b); XCTFail() } catch {
            guard case .truncated = error as? DecodeError else { return XCTFail("\(error)") }
        }
        b = blob; b[16] = 9
        do { _ = try decode(b); XCTFail() } catch {
            XCTAssertEqual(error as? DecodeError, .invalidValue(offset: 16))
        }
    }

    // encode.rs::arbitrary_bytes_never_panic and ::mutated_blobs_never_panic
    func testArbitraryAndMutatedBytesNeverTrap() throws {
        var rng = SplitMix64Lite(seed: 12345)
        for _ in 0..<256 {
            let n = Int(rng.next() % 300)
            var bytes: [UInt8] = []
            for _ in 0..<n { bytes.append(UInt8(rng.next() & 0xFF)) }
            _ = try? decode(bytes)
        }
        let blob = try encode(sampleFrame())
        for _ in 0..<512 {
            var b = blob
            let i = Int(rng.next() % UInt64(b.count))
            b[i] = UInt8(rng.next() & 0xFF)
            let cut = Int(rng.next() % UInt64(b.count + 1))
            _ = try? decode(Array(b[..<cut]))
        }
    }

    // U0-FrameOverlay (architecture §6.2): additive engine overlay/damage
    // metadata rides the existing KDL1 v1 wire format with no new tags.
    func testOverlayCompatibleFrameRoundTripsUnderUnchangedKDL1() throws {
        let frame = EncodedFrame(
            damage: [DamageRect(x: 0, y: 20, w: 300, h: 40)],
            primitives: [
                .rect(x: 0, y: 0, w: 300, h: 120, rgba: 0x282A36FF),
                .rect(x: 0, y: 20, w: 300, h: 20, rgba: 0x44475AD9),
                .rect(x: 3, y: 43, w: 4, h: 14, rgba: 0xFF5555FF),
                .glyphRun(x: 24, y: 34, rgba: 0xF8F8F2FF, glyphs: [
                    EncodedGlyph(glyphID: 65, dx: 0, dy: 0),
                    EncodedGlyph(glyphID: 66, dx: 8.4, dy: 0),
                ]),
                .caret(x: 24, y: 20, h: 20, rgba: 0xF8F8F2FF),
            ])
        let blob = try encode(frame)
        XCTAssertEqual(Array(blob.prefix(4)), Array("KDL1".utf8))
        XCTAssertEqual(blob[4], 1)
        XCTAssertEqual(blob[5], 0)
        XCTAssertEqual(blob.count, try encodedLen(frame))
        XCTAssertEqual(try decode(blob), frame)
        XCTAssertFalse(frame.isFullRedraw)
        let full = EncodedFrame(damage: [], primitives: frame.primitives)
        let fullBlob = try encode(full)
        XCTAssertEqual(try decode(fullBlob), full)
        XCTAssertTrue(try decode(fullBlob).isFullRedraw)
    }

    // encode.rs::arbitrary_frames_round_trip
    func testArbitraryFramesRoundTrip() throws {
        var rng = SplitMix64Lite(seed: 999)
        func finite() -> Float {
            let raw = UInt32(rng.next() & 0xFFFFFFFF)
            var f = Float(bitPattern: raw)
            if !f.isFinite || abs(f) > 1e6 { f = Float(Int(rng.next() % 1000) - 500) / 4 }
            return f
        }
        func size() -> Float { abs(finite()) }
        for _ in 0..<200 {
            var damage: [DamageRect] = []
            for _ in 0..<Int(rng.next() % 6) {
                damage.append(DamageRect(x: finite(), y: finite(), w: size(), h: size()))
            }
            var prims: [EncodedPrimitive] = []
            for _ in 0..<Int(rng.next() % 10) {
                let kind = rng.next() % 3
                if kind == 0 {
                    prims.append(.rect(x: finite(), y: finite(), w: size(), h: size(), rgba: UInt32(rng.next() & 0xFFFFFFFF)))
                } else if kind == 1 {
                    var glyphs: [EncodedGlyph] = []
                    for _ in 0..<Int(rng.next() % 12) {
                        glyphs.append(EncodedGlyph(glyphID: UInt32(rng.next() & 0xFFFFFFFF), dx: finite(), dy: finite()))
                    }
                    prims.append(.glyphRun(x: finite(), y: finite(), rgba: UInt32(rng.next() & 0xFFFFFFFF), glyphs: glyphs))
                } else {
                    prims.append(.caret(x: finite(), y: finite(), h: size(), rgba: UInt32(rng.next() & 0xFFFFFFFF)))
                }
            }
            let frame = EncodedFrame(damage: damage, primitives: prims)
            let blob = try encode(frame)
            XCTAssertEqual(blob.count, try encodedLen(frame))
            XCTAssertEqual(try decode(blob), frame)
        }
    }
}

private struct SplitMix64Lite {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
