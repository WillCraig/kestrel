import XCTest
import KestrelTheme

final class ColorTests: XCTestCase {
    // core/crates/theme/src/color.rs::parses_opaque_and_translucent_hex
    func testParsesOpaqueAndTranslucentHex() {
        XCTAssertEqual(parseHex("#ff79c6"), Rgba(0xff, 0x79, 0xc6, 255))
        XCTAssertEqual(parseHex("#FF79C6"), Rgba(0xff, 0x79, 0xc6, 255))
        XCTAssertEqual(parseHex("#ff79c680"), Rgba(0xff, 0x79, 0xc6, 0x80))
        XCTAssertEqual(Rgba.parse("#00000000"), Rgba(0, 0, 0, 0))
    }

    // core/crates/theme/src/color.rs::rejects_malformed_hex
    func testRejectsMalformedHex() {
        let badInputs = [
            "ff79c6",     // missing '#'
            "#fff",       // shorthand is not accepted
            "#ff79c",     // too short
            "#ff79c61",   // 7 digits: neither 6 nor 8
            "#ff79c6111", // 9 digits: too long
            "#gggggg",    // non-hex
            "#ff79cg",
            "",
            "#",
            "# ff79c6",
            "##ff79c6",
            "#+f79c6", // from_str_radix accepts a leading '+': must not parse
            "#f+79c6",
            "#ff79c+",
        ]
        for bad in badInputs {
            XCTAssertNil(parseHex(bad), "\(bad.debugDescription)")
        }
    }

    // core/crates/theme/src/color.rs::hex_round_trip
    func testHexRoundTrip() {
        XCTAssertEqual(Rgba.rgb(0xff, 0x79, 0xc6).toHex(), "#ff79c6")
        XCTAssertEqual(Rgba(0xff, 0x79, 0xc6, 0x80).toHex(), "#ff79c680")
        XCTAssertEqual(Rgba(0, 0, 0, 255).toHex(), "#000000")
        XCTAssertEqual(Rgba(0xab, 0xcd, 0xef, 0x12).description, "#abcdef12")
    }

    // core/crates/theme/src/color.rs::with_alpha_replaces_only_alpha
    func testWithAlphaReplacesOnlyAlpha() {
        XCTAssertEqual(Rgba.rgb(1, 2, 3).withAlpha(7), Rgba(1, 2, 3, 7))
    }

    // core/crates/theme/src/color.rs::luminance_endpoints
    func testLuminanceEndpoints() {
        XCTAssertLessThan(abs(relativeLuminance(Rgba.rgb(0, 0, 0))), 1e-12)
        XCTAssertLessThan(abs(relativeLuminance(Rgba.rgb(255, 255, 255)) - 1.0), 1e-12)
        // Alpha does not participate.
        XCTAssertEqual(
            relativeLuminance(Rgba(10, 20, 30, 0)),
            relativeLuminance(Rgba(10, 20, 30, 255))
        )
    }

    // core/crates/theme/src/color.rs::contrast_endpoints_and_known_values
    func testContrastEndpointsAndKnownValues() {
        let black = Rgba.rgb(0, 0, 0)
        let white = Rgba.rgb(255, 255, 255)
        XCTAssertLessThan(abs(contrastRatio(black, white) - 21.0), 1e-9)
        XCTAssertLessThan(abs(contrastRatio(white, black) - 21.0), 1e-9)
        XCTAssertLessThan(abs(contrastRatio(white, white) - 1.0), 1e-12)
        // Dracula foreground on Dracula background is comfortably AAA.
        let fg = hex("#f8f8f2")
        let bg = hex("#282a36")
        XCTAssertGreaterThan(contrastRatio(fg, bg), MIN_CONTRAST_AAA)
        // Dracula comment on background deliberately fails AA (dim by design);
        // the high-contrast theme exists for AA text. See defaults tests.
        let comment = hex("#6272a4")
        XCTAssertLessThan(contrastRatio(comment, bg), MIN_CONTRAST_AA)
    }

    // core/crates/theme/src/color.rs::channel_accessors_and_zero_padding
    func testChannelAccessorsAndZeroPadding() {
        let color = Rgba(1, 2, 3, 4)
        XCTAssertEqual(color.r, 1)
        XCTAssertEqual(color.g, 2)
        XCTAssertEqual(color.b, 3)
        XCTAssertEqual(color.a, 4)
        XCTAssertEqual(Rgba.rgb(1, 2, 3).a, 255)
        XCTAssertEqual(Rgba(1, 2, 3, 4).toHex(), "#01020304")
        XCTAssertEqual(Rgba(1, 2, 3, 4).description, "#01020304")
        XCTAssertEqual(Rgba.parse("#FF79C680"), Rgba(0xff, 0x79, 0xc6, 0x80))
    }

    // core/crates/theme/src/color.rs::method_forms_agree_with_free_functions
    func testMethodFormsAgreeWithFreeFunctions() {
        let a = Rgba.rgb(10, 20, 30)
        let b = Rgba(200, 210, 220, 7)
        XCTAssertEqual(a.luminance(), relativeLuminance(a))
        XCTAssertEqual(a.contrastRatio(b), contrastRatio(a, b))
        XCTAssertEqual(b.contrastRatio(a), contrastRatio(a, b))
        // Alpha is ignored by both contrast entry points.
        XCTAssertEqual(
            a.contrastRatio(Rgba(200, 210, 220, 255)),
            a.contrastRatio(b)
        )
    }

    // core/crates/theme/src/color.rs::serde_round_trip_and_rejection
    func testCodableRoundTripAndRejection() throws {
        let color = Rgba(0xff, 0x79, 0xc6, 0x80)
        let data = try JSONEncoder().encode(color)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text, "\"#ff79c680\"")
        let back = try JSONDecoder().decode(Rgba.self, from: data)
        XCTAssertEqual(back, color)

        XCTAssertThrowsError(try JSONDecoder().decode(Rgba.self, from: Data("\"red\"".utf8))) { error in
            XCTAssertTrue(String(describing: error).contains("invalid color"), "\(error)")
        }
        XCTAssertThrowsError(try JSONDecoder().decode(Rgba.self, from: Data("42".utf8)),
                             "non-string color")
        XCTAssertEqual(
            try JSONDecoder().decode(Rgba.self, from: Data("\"#FF79C6\"".utf8)),
            Rgba.rgb(0xff, 0x79, 0xc6)
        )
    }

    // core/crates/theme/src/color.rs::luminance_uses_linear_segment_for_dark_channels
    func testLuminanceUsesLinearSegmentForDarkChannels() {
        // Channel 10/255 = 0.0392 <= 0.03928 takes the linear (s/12.92)
        // segment; with equal channels the weights sum to 1.
        let expected = (10.0 / 255.0) / 12.92
        let actual = relativeLuminance(Rgba.rgb(10, 10, 10))
        XCTAssertLessThan(abs(actual - expected), 1e-12, "\(actual) vs \(expected)")
        XCTAssertLessThan(abs(actual - 0.003_035_269_835_488_375), 1e-12)
    }

    // core/crates/theme/src/color.rs::rejects_unicode_and_trailing_junk_hex
    func testRejectsUnicodeAndTrailingJunkHex() {
        for bad in ["#ééé", "#ff79c6 ", "#ff79c6\n", "#ﬀ79c6"] {
            XCTAssertNil(parseHex(bad), "\(bad.debugDescription)")
        }
        XCTAssertEqual(
            parseHex("#FF79C6FF"),
            Rgba(0xff, 0x79, 0xc6, 255),
            "uppercase translucent hex parses"
        )
    }

    // core/crates/theme/src/color.rs::hex_round_trips_for_any_color
    func testHexRoundTripsForAnyColor() {
        var rng = DeterministicRng(seed: 0xC010_0001)
        for _ in 0..<256 {
            let value = rng.next()
            let color = Rgba(
                UInt8(truncatingIfNeeded: value),
                UInt8(truncatingIfNeeded: value >> 8),
                UInt8(truncatingIfNeeded: value >> 16),
                UInt8(truncatingIfNeeded: value >> 24)
            )
            XCTAssertEqual(parseHex(color.toHex()), color)
        }
    }

    // core/crates/theme/src/color.rs::contrast_is_symmetric_bounded_and_self_is_one
    func testContrastIsSymmetricBoundedAndSelfIsOne() {
        var rng = DeterministicRng(seed: 0xC010_0002)
        for _ in 0..<256 {
            let c1 = rng.next()
            let c2 = rng.next()
            let x = Rgba(
                UInt8(truncatingIfNeeded: c1),
                UInt8(truncatingIfNeeded: c1 >> 8),
                UInt8(truncatingIfNeeded: c1 >> 16),
                255
            )
            let y = Rgba(
                UInt8(truncatingIfNeeded: c2),
                UInt8(truncatingIfNeeded: c2 >> 8),
                UInt8(truncatingIfNeeded: c2 >> 16),
                255
            )
            let ratio = contrastRatio(x, y)
            XCTAssertLessThan(abs(ratio - contrastRatio(y, x)), 1e-9)
            XCTAssertGreaterThanOrEqual(ratio, 1.0)
            XCTAssertLessThanOrEqual(ratio, 21.0 + 1e-9)
            XCTAssertLessThan(abs(contrastRatio(x, x) - 1.0), 1e-9)
            XCTAssertLessThan(abs(relativeLuminance(x) - x.luminance()), 1e-12)
        }
    }

    // core/crates/theme/src/color.rs::parse_hex_never_panics
    func testParseHexNeverPanics() {
        var rng = DeterministicRng(seed: 0xC010_0003)
        for _ in 0..<256 {
            let s = rng.string(maxLength: 128)
            let first = parseHex(s)
            let second = Rgba.parse(s)
            XCTAssertEqual(first, second)
        }
    }
}
