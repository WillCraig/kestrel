import KestrelBuffer
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

final class FindEngineSwitchTests: XCTestCase {
    private func allRanges(
        _ engine: FindEngine, text: String, pattern: String, options: FindOptions
    ) -> [Range<Int>] {
        FindEngineSelection.current = engine
        return (try? findAll(Buffer.fromText(text), pattern, options))?.map { $0.range } ?? []
    }

    func testEngineSwitchPreservesLiteralMatchRanges() {
        let previous = FindEngineSelection.current
        defer { FindEngineSelection.current = previous }
        XCTAssertEqual(FindEngineSelection.current, .blood)

        let ci = FindOptions.default.withCaseSensitive(false)
        let ww = FindOptions.default.withWholeWord(true)
        let ciww = ci.withWholeWord(true)
        let cases: [(String, String, FindOptions)] = [
            ("xxfindxxfindxx", "find", .default),
            ("aaaaa", "aa", .default),
            ("aAaaAA", "aa", ci),
            ("cat scatter cat_cat", "cat", ww),
            ("Cat scatter CAT", "cat", ciww),
            ("ÉéÉ", "é", ci),
            ("ÉéÉ", "é", .default),
            ("ßSSß", "ss", ci),
            ("ßSSß", "ß", ci),
            ("Σςσ", "σ", ci),
            ("Σςσ", "ς", ci),
            ("İi\u{307}", "i", ci),
            ("i\u{307}", "İ", ci),
            ("\u{304}", "i\u{307}", ci),
            ("écat caté cat", "cat", ww),
            ("_cat cat1 cat_", "cat", ww),
            ("aaa", "aa", ww),
            ("", "a", .default),
            ("ab", "abc", .default),
            ("let value = compute(input, 42);\nlet x = COMPUTE\n", "compute", ci),
        ]
        for (text, pattern, options) in cases {
            let blood = allRanges(.blood, text: text, pattern: pattern, options: options)
            let swift = allRanges(.swift, text: text, pattern: pattern, options: options)
            XCTAssertEqual(blood, swift, "text=\(text) pattern=\(pattern) options=\(options)")
        }

        // Empty pattern stays an error on both engines.
        for engine in [FindEngine.blood, .swift] {
            FindEngineSelection.current = engine
            XCTAssertThrowsError(try findAll(Buffer.fromText("abc"), "", .default)) {
                XCTAssertEqual($0 as? FindError, .emptyQuery)
            }
        }

        // findNext honours the start offset identically (incl. the
        // whole-word predecessor just before `from`).
        for engine in [FindEngine.blood, .swift] {
            FindEngineSelection.current = engine
            let hit = try? findNext(
                Buffer.fromText("xcat cat"), "cat", ww, fromChar: 5, wrap: false)
            XCTAssertEqual(hit?.range, 5..<8, "engine \(engine)")
            let miss = try? findNext(
                Buffer.fromText("xcat"), "cat", ww, fromChar: 1, wrap: false)
            XCTAssertTrue(miss?.range == nil, "engine \(engine)")
        }
        FindEngineSelection.current = .blood
    }

    func testEngineSwitchMatchesOnRandomInputs() {
        let previous = FindEngineSelection.current
        defer { FindEngineSelection.current = previous }
        let pieces = ["a", "A", "b", "B", " ", "_", "é", "É", "ß", "Σ", "ς", "σ",
                      "İ", "i", "\u{307}", "\n", "1", "."]
        var rng = SplitMix64(seed: 0xB100D_218)
        for caseIndex in 0..<128 {
            var text = ""
            for _ in 0..<Int(rng.next() % 25) {
                text += pieces[Int(rng.next() % UInt64(pieces.count))]
            }
            var pattern = ""
            for _ in 0..<(1 + Int(rng.next() % 3)) {
                pattern += pieces[Int(rng.next() % UInt64(pieces.count))]
            }
            var options = FindOptions.default
            if rng.next() % 2 == 1 { options = options.withCaseSensitive(false) }
            if rng.next() % 2 == 1 { options = options.withWholeWord(true) }
            let blood = allRanges(.blood, text: text, pattern: pattern, options: options)
            let swift = allRanges(.swift, text: text, pattern: pattern, options: options)
            XCTAssertEqual(
                blood, swift,
                "case \(caseIndex) text=\(text) pattern=\(pattern) options=\(options)")
        }
    }
}
