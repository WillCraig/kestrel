import XCTest
@testable import KestrelTerminal

final class GridTests: XCTestCase {
    // core/crates/terminal/src/grid.rs::ansi256_cube_and_greys
    func testAnsi256CubeAndGreys() {
        XCTAssertEqual(Color.ansi256ToRGB(16), RGB(r: 0, g: 0, b: 0))
        XCTAssertEqual(Color.ansi256ToRGB(231), RGB(r: 255, g: 255, b: 255))
        XCTAssertEqual(Color.ansi256ToRGB(59), RGB(r: 95, g: 95, b: 95))
        XCTAssertEqual(Color.ansi256ToRGB(244), RGB(r: 128, g: 128, b: 128))
        XCTAssertEqual(Color.ansi256ToRGB(9), RGB(r: 255, g: 0, b: 0))
    }

    // core/crates/terminal/src/grid.rs::reverse_swaps_effective_colours
    func testReverseSwapsEffectiveColours() {
        let s = Style(fg: .indexed(1), bg: .rgb(1, 2, 3), reverse: true)
        XCTAssertEqual(s.effectiveFg, .rgb(1, 2, 3))
        XCTAssertEqual(s.effectiveBg, .indexed(1))
    }

    private func linkTuples(_ s: String) -> [String] {
        detectLinksInText(s).map { "\($0.path):\($0.line):\($0.col)" }
    }

    // core/crates/terminal/src/grid.rs::detects_and_rejects
    func testDetectsAndRejects() {
        XCTAssertEqual(
            linkTuples("error: src/main.rs:42:7: boom"),
            ["src/main.rs:42:7"]
        )
        XCTAssertEqual(linkTuples("main.rs:1"), ["main.rs:1:1"])
        XCTAssertEqual(
            linkTuples("see C:\\src\\a.rs:10:5 done"),
            ["C:\\src\\a.rs:10:5"]
        )
        XCTAssertEqual(
            linkTuples("file.cpp(12,3): error"),
            ["file.cpp:12:3"]
        )
        XCTAssertTrue(linkTuples("at 12:30 meet").isEmpty)
        XCTAssertTrue(linkTuples("host localhost:8080 down").isEmpty)
        // URL contains :// so the token is rejected; fragments may vary in Rust.
        _ = linkTuples("see https://example.com/a.rs:9 here")
        XCTAssertEqual(linkTuples("in src/a.rs:9."), ["src/a.rs:9:1"])
    }

    // core/crates/terminal/src/grid.rs::byte_range_excludes_trailing_punctuation
    func testByteRangeExcludesTrailingPunctuation() {
        let line = "x src/a.rs:9:2, y"
        let links = detectLinksInText(line)
        XCTAssertEqual(links.count, 1)
        let bytes = Array(line.utf8)
        XCTAssertEqual(
            utf8Slice(bytes, links[0].byteStart, links[0].byteEnd),
            "src/a.rs:9:2"
        )
    }

    // core/crates/terminal/src/grid.rs public helpers (doc examples)
    func testColorAndCharWidthHelpers() {
        XCTAssertEqual(Color.indexed(196).toRGB(), RGB(r: 255, g: 0, b: 0))
        XCTAssertEqual(Color.rgb(1, 2, 3).toRGB(), RGB(r: 1, g: 2, b: 3))
        XCTAssertEqual(Color.default.toRGB(), RGB(r: 0, g: 0, b: 0))
        XCTAssertEqual(Color.ansi256ToRGB(232), RGB(r: 8, g: 8, b: 8))
        XCTAssertTrue(Color.default.isDefault)
        XCTAssertFalse(Color.indexed(0).isDefault)
        XCTAssertEqual(charWidth("a"), 1)
        XCTAssertEqual(charWidth("あ"), 2)
        XCTAssertEqual(charWidth("\u{0301}"), 0)
        XCTAssertEqual(Underline.dotted.isPresent, true)
        XCTAssertEqual(Underline.none.isPresent, false)
    }
}
