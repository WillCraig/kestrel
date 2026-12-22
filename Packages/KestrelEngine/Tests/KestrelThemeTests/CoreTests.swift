import XCTest
import KestrelTheme

final class CoreTests: XCTestCase {
    // core/crates/theme/src/lib.rs::original_stub_api_still_works
    func testOriginalStubApiStillWorks() {
        // Pre-existing public API from the stub crate: Rgba tuple fields,
        // parse_hex semantics, and the KESTREL_NIGHT palette constant.
        XCTAssertEqual(parseHex("#ff79c6"), Rgba(0xff, 0x79, 0xc6, 255))
        XCTAssertEqual(parseHex("#ff79c680"), Rgba(0xff, 0x79, 0xc6, 0x80))
        XCTAssertNil(parseHex("ff79c6"))
        for (name, colorHex) in KESTREL_NIGHT {
            XCTAssertNotNil(parseHex(colorHex), name)
        }
        XCTAssertEqual(KESTREL_NIGHT[0].name, "background")
        XCTAssertEqual(KESTREL_NIGHT[0].hex, "#282a36")
    }

    // core/crates/theme/src/lib.rs::reexports_match_module_paths
    func testReexportsMatchModulePaths() {
        // In the Swift port the color/model/defaults APIs live in one
        // module; pin that the public constants agree with each other.
        XCTAssertEqual(parseHex("#ff79c6"), parseHex("#FF79C6"))
        XCTAssertEqual(KESTREL_NIGHT[7].name, "pink")
        XCTAssertEqual(KESTREL_NIGHT[7].hex, "#ff79c6")
        XCTAssertEqual(SUPPORTED_FORMAT_VERSION, 1)
        XCTAssertEqual(Theme.kestrelNight().name, "Kestrel Night")
    }
}
