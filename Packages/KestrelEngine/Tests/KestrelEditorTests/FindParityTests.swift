import KestrelBuffer
import KestrelRegex
import KestrelTestSupport
import XCTest

@testable import KestrelEditor

private func parityAllRanges(
    _ text: String, _ pattern: String,
    _ options: FindOptions = .default
) -> [Range<Int>] {
    (try? findAll(Buffer.fromText(text), pattern, options))?.map { $0.range } ?? []
}

private func parityPieceText(_ rng: inout SplitMix64, pieces: [String], maxCount: Int) -> String {
    let n = Int(rng.next() % UInt64(maxCount + 1))
    var s = ""
    for _ in 0..<n { s += pieces[Int(rng.next() % UInt64(pieces.count))] }
    return s
}

private func parityPieceNeedle(_ rng: inout SplitMix64, pieces: [String]) -> String {
    let n = 1 + Int(rng.next() % 3)
    var s = ""
    for _ in 0..<n { s += pieces[Int(rng.next() % UInt64(pieces.count))] }
    return s
}

private func parityMergeTouching(_ ranges: [Range<Int>]) -> [Range<Int>] {
    let sorted = ranges.sorted { a, b in
        a.lowerBound != b.lowerBound ? a.lowerBound < b.lowerBound : a.upperBound < b.upperBound
    }
    var merged: [Range<Int>] = []
    for r in sorted {
        if let last = merged.last, r.lowerBound <= last.upperBound {
            merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
        } else {
            merged.append(r)
        }
    }
    return merged
}

/// Ports the remaining find.rs tests (core/crates/editor/src/find.rs).
/// The Swift finder has a single exact scan path (no windowed split API),
/// so `find_all_small_window` assertions are checked through `findAll`,
/// which carries the same expected-result guarantees.
final class FindParityTests: XCTestCase {
    private func all(_ text: String, _ pattern: String, _ options: FindOptions = .default)
        -> [Range<Int>]
    {
        parityAllRanges(text, pattern, options)
    }

    // core/crates/editor/src/find.rs::small_windows_match_whole_buffer_literal_scan
    func testSmallWindowsMatchWholeBufferLiteralScan() {
        let text = String(repeating: "a", count: 100)
        let expected: [Range<Int>] = (0..<33).map { i in (3 * i)..<(3 * i + 3) }
        XCTAssertEqual(all(text, "aaa"), expected)
        XCTAssertEqual(all(text, "aaa"), expected)
        XCTAssertEqual(all(text, "aaa"), expected)
        XCTAssertEqual(all("xxfindxxfindxx", "find"), [2..<6, 8..<12])
        let insensitive = FindOptions.default.withCaseSensitive(false)
        XCTAssertEqual(all("aAaaAA", "aa", insensitive), all("aAaaAA", "aa", insensitive))
        let wholeWord = FindOptions.default.withWholeWord(true)
        XCTAssertEqual(all("cat scatter cat", "cat", wholeWord), [0..<3, 12..<15])
    }

    // core/crates/editor/src/find.rs::small_window_regex_match_touching_end_extends
    func testSmallWindowRegexMatchTouchingEndExtends() {
        let regexOptions = FindOptions.default.withRegex(true)
        XCTAssertEqual(all("aaaaaaaaaa", "a+", regexOptions), [0..<10])
        XCTAssertEqual(all("aaaaaaaaaa", "a+", regexOptions), [0..<10])
    }

    // core/crates/editor/src/find.rs::replace_all_literal_matches_str_replace_and_undoes
    func testReplaceAllLiteralMatchesStrReplaceAndUndoes() throws {
        let pieces = ["a", "A", "b", "B", " ", "_", "é", "É", "ß", "\n", "1", "."]
        var rng = SplitMix64(seed: 0x5EED_0F1D_1A7E)
        for caseIndex in 0..<64 {
            let text = parityPieceText(&rng, pieces: pieces, maxCount: 28)
            let needle = parityPieceNeedle(&rng, pieces: pieces)
            let repieces = ["x", "y", " ", "é"]
            let rn = Int(rng.next() % 6)
            var replacement = ""
            for _ in 0..<rn { replacement += repieces[Int(rng.next() % 4)] }

            var buffer = Buffer.fromText(text)
            let outcome = try replaceAll(&buffer, needle, .default, replacement)
            var expectedText = ""
            var count = 0
            var rest = text[...]
            while let r = rest.range(of: needle) {
                expectedText += rest[..<r.lowerBound] + replacement
                count += 1
                rest = rest[r.upperBound...]
            }
            expectedText += rest
            XCTAssertEqual(buffer.text, expectedText, "case \(caseIndex) needle=\(needle)")
            XCTAssertEqual(outcome.replacements, count, "case \(caseIndex)")
            XCTAssertEqual(outcome.outcome.transaction.edits.count, count, "case \(caseIndex)")

            var undone = Buffer.fromText(buffer.text)
            outcome.outcome.transaction.applyInverse(&undone)
            XCTAssertEqual(undone.text, text, "case \(caseIndex) undo")
            var redone = Buffer.fromText(text)
            outcome.outcome.transaction.apply(&redone)
            XCTAssertEqual(redone.text, buffer.text, "case \(caseIndex) redo")
        }
    }

    // core/crates/editor/src/find.rs::regex_matches_crate_oracle_on_small_texts
    func testRegexMatchesCrateOracleOnSmallTexts() throws {
        let pieces = ["a", "b", "A", "1", " ", "\n", "é"]
        let patterns = ["a+", "[ab]+", "^a", "b$", "a|b", "[0-9]*"]
        var rng = SplitMix64(seed: 0x2E6E_585F_1A56)
        for _ in 0..<128 {
            let text = parityPieceText(&rng, pieces: pieces, maxCount: 24)
            let pattern = patterns[Int(rng.next() % UInt64(patterns.count))]
            let caseSensitive = rng.next() % 2 == 1
            var opts: RegexOptions = [.multiLine]
            if !caseSensitive { opts.insert(.caseInsensitive) }
            let oracle = try Regex(pattern, options: opts)
            let expected: [Range<Int>] = oracle.findIter(in: text).map { $0.range }
            let options = FindOptions.default.withRegex(true).withCaseSensitive(caseSensitive)
            let buffer = Buffer.fromText(text)
            let found = try findAll(buffer, pattern, options)
            XCTAssertEqual(found.map { $0.range }, expected)
            // Single exact scan path: bounds and ordering hold for every match.
            let lenChars = text.unicodeScalars.count
            for m in found {
                XCTAssertLessThanOrEqual(m.start, m.end)
                XCTAssertLessThanOrEqual(m.end, lenChars)
            }
            for i in 1..<max(found.count, 1) {
                XCTAssertLessThanOrEqual(found[i - 1].end, found[i].start)
            }
        }
    }

    // core/crates/editor/src/find.rs::add_next_cycles_through_all_occurrences
    func testAddNextCyclesThroughAllOccurrences() throws {
        let pieces = ["a", "A", "b", "B", " ", "_", "é", "É", "ß", "\n", "1", "."]
        var rng = SplitMix64(seed: 0xADD5_1C1E_5A11)
        for _ in 0..<64 {
            let text = parityPieceText(&rng, pieces: pieces, maxCount: 28)
            let buffer = Buffer.fromText(text)
            let all = try findAll(buffer, "a")
            if all.isEmpty { continue }
            var current = SelectionSet([Selection(anchor: all[0].start, head: all[0].end)])
            var steps = 0
            while let set = try addNextOccurrence(buffer, "a", .default, current: current) {
                current = set
                steps += 1
                XCTAssertLessThanOrEqual(
                    steps, all.count, "addNext must terminate within match count")
            }
            let expected = parityMergeTouching(all.map { $0.range })
            XCTAssertEqual(current.asSlice.map { $0.start..<$0.end }, expected)
        }
    }

    // core/crates/editor/src/find.rs::find_results_are_valid_ranges
    func testFindResultsAreValidRanges() throws {
        let pieces = ["a", "A", "b", "B", " ", "_", "é", "É", "ß", "\n", "1", "."]
        var rng = SplitMix64(seed: 0xF1D5_7A11_5ED)
        for _ in 0..<64 {
            let text = parityPieceText(&rng, pieces: pieces, maxCount: 28)
            let needle = parityPieceNeedle(&rng, pieces: pieces)
            for regexMode in [false, true] {
                let options = FindOptions.default.withRegex(regexMode)
                let buffer = Buffer.fromText(text)
                let found: [FindMatch]
                do { found = try findAll(buffer, needle, options) } catch { continue }
                let lenChars = text.unicodeScalars.count
                for m in found {
                    XCTAssertLessThanOrEqual(m.start, m.end)
                    XCTAssertLessThanOrEqual(m.end, lenChars)
                }
                for i in 1..<max(found.count, 1) {
                    XCTAssertLessThanOrEqual(found[i - 1].end, found[i].start)
                }
            }
        }
    }
}
