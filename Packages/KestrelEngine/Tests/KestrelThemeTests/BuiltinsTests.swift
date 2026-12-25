import XCTest
import Foundation
import KestrelTheme

final class BuiltinsTests: XCTestCase {
    private func themeResourcesDir() -> URL {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<10 {
            let candidate = url
                .appendingPathComponent("Sources")
                .appendingPathComponent("KestrelTheme")
                .appendingPathComponent("Resources")
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("kestrel-night.json").path) {
                return candidate
            }
            url = url.deletingLastPathComponent()
        }
        XCTFail("could not locate KestrelTheme Resources from \(#filePath)")
        return url
    }

    private func asset(_ name: String) throws -> String {
        let url = themeResourcesDir()
            .appendingPathComponent(name)
        let data = try Data(contentsOf: url)
        return String(decoding: data, as: UTF8.self)
    }

    // core/crates/theme/tests/builtins.rs::asset_files_load_and_match_the_embedded_constructors
    func testAssetFilesLoadAndMatchTheEmbeddedConstructors() throws {
        let nightText = try asset("kestrel-night.json")
        let night = try Theme.fromJsonString(nightText)
        XCTAssertEqual(night, Theme.kestrelNight())
        XCTAssertEqual(nightText, KESTREL_NIGHT_JSON)

        let hcText = try asset("kestrel-night-high-contrast.json")
        let hc = try Theme.fromJsonString(hcText)
        XCTAssertEqual(hc, Theme.kestrelNightHighContrast())
        XCTAssertEqual(hcText, KESTREL_NIGHT_HIGH_CONTRAST_JSON)

        let dayText = try asset("kestrel-day.json")
        let day = try Theme.fromJsonString(dayText)
        XCTAssertEqual(day, Theme.kestrelDay())
        XCTAssertEqual(dayText, KESTREL_DAY_JSON)
    }

    // core/crates/theme/tests/builtins.rs::builtin_lookup_by_name_returns_each_shipped_theme
    func testBuiltinLookupByNameReturnsEachShippedTheme() {
        let names = builtinThemes().map(\.name)
        XCTAssertEqual(
            names,
            [
                "Kestrel Night",
                "Kestrel Night High Contrast",
                "Kestrel Day",
            ]
        )
        for name in names {
            XCTAssertEqual(builtinTheme(name)?.name, name)
        }
    }

    // core/crates/theme/tests/builtins.rs::high_contrast_asset_meets_wcag_aa_4_5_for_all_text
    func testHighContrastAssetMeetsWcagAA45ForAllText() throws {
        let hc = try Theme.fromJsonString(try asset("kestrel-night-high-contrast.json"))
        XCTAssertTrue(hc.highContrast)
        let violations = hc.contrastViolations(minRatio: MIN_CONTRAST_AA)
        XCTAssertTrue(violations.isEmpty, "\(violations)")
        XCTAssertTrue(hc.meetsWcagAA())
    }

    // core/crates/theme/tests/builtins.rs::representative_code_tokens_get_distinct_vivid_styles_at_night
    func testRepresentativeCodeTokensGetDistinctVividStylesAtNight() {
        let night = Theme.kestrelNight()
        let cases: [(String, String, Bool, Bool)] = [
            // (scope, hex, bold, italic)
            ("keyword.control", "#ff79c6", false, false),
            ("entity.name.function", "#50fa7b", false, false),
            ("string.quoted.double", "#f1fa8c", false, false),
            ("constant.numeric.decimal", "#bd93f9", false, false),
            ("comment.line", "#6272a4", false, true),
        ]
        for (scope, expectedHex, bold, italic) in cases {
            let style = night.styleFor(scope)
            XCTAssertEqual(style.foreground.toHex(), expectedHex, scope)
            XCTAssertEqual(style.bold, bold, scope)
            XCTAssertEqual(style.italic, italic, scope)
        }
    }
}
