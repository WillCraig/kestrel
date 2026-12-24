// Verifies KestrelVim's Vim search/substitute path runs on KestrelRegex
// (Rust-dialect linear-time engine) rather than Foundation NSRegularExpression.
import XCTest

@testable import KestrelVim

final class KestrelRegexEngineTests: XCTestCase {
    func testSearchTranslationTargetsKestrelRegexSyntax() throws {
        let translated = try translateWithCase("\\<word\\>", .sensitive)
        XCTAssertTrue(translated.contains("\\b{start}word\\b{end}"), translated)
        let search = SearchState()
        try search.setPattern("\\<word\\>", .forward)
        XCTAssertEqual(search.next("wordy word", 0, 1)?.0, 6)
        XCTAssertEqual(search.next("wordy word", 0, 1)?.1, 10)
        // Vim magic groups and \zs trimming are compiled by KestrelRegex.
        try search.setPattern("foo\\zsbar", .forward)
        let m = search.next("xxfoobar", 0, 1)
        XCTAssertEqual(m?.0, 5)
        XCTAssertEqual(m?.1, 8)
    }

    func testAdversarialPatternStaysLineartime() throws {
        // Catastrophic-backtracking shape for a backtracking engine;
        // KestrelRegex's PikeVM handles it in linear time.
        let text = String(repeating: "a", count: 400) + "!"
        let search = SearchState()
        try search.setPattern("(a+)+$", .forward)
        let start = Date()
        let result = search.next(text, 0, 1)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, 0.5, "KestrelRegex search should be linear-time")
        // Same shape through :s planning path.
        let cmd = try parseEx(":s/\\(a\\+\\)\\+$/X/")
        var state = SearchState()
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: 4)
        let out = executeEx(String(repeating: "a", count: 200) + "!", 0, &state, cmd, ctx)
        XCTAssertEqual(out.substituted, 0)
    }
}
