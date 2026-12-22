import XCTest
import KestrelTestSupport
@testable import KestrelRegex

private typealias Rx = KestrelRegex.Regex

private func scalarString(_ scalars: [Unicode.Scalar], _ start: Int, _ end: Int) -> String {
    guard start < end, start >= 0, end <= scalars.count else { return "" }
    var result = String()
    result.unicodeScalars.append(contentsOf: scalars[start..<end])
    return result
}

final class RegexIteratorAndFuzzTests: XCTestCase {

    // MARK: - Iteration semantics (ported from editor/find.rs)

    func testZeroLengthIterationMatchesRustFindIter() throws {
        // Ported from editor/find.rs regex_zero_length_matches_advance_by_one_char.
        // A zero-length match immediately after a non-empty match ending at
        // the same offset is suppressed.
        XCTAssertEqual(
            (try Rx("a*")).findAll(in: "baa").map(\.range),
            [0..<0, 1..<3]
        )
        XCTAssertEqual(
            (try Rx("x*")).findAll(in: "ab").map(\.range),
            [0..<0, 1..<1, 2..<2]
        )
        // More iteration corner cases.
        XCTAssertEqual((try Rx("a*")).findAll(in: "aab").map(\.range), [0..<2, 3..<3])
        XCTAssertEqual((try Rx("a*")).findAll(in: "a").map(\.range), [0..<1])
        XCTAssertEqual((try Rx("a*?")).findAll(in: "a").map(\.range), [0..<0, 1..<1])
        XCTAssertEqual(
            (try Rx("a?")).findAll(in: "aaa").map(\.range),
            [0..<1, 1..<2, 2..<3]
        )
        XCTAssertEqual((try Rx("")).findAll(in: "ab").map(\.range), [0..<0, 1..<1, 2..<2])
        XCTAssertEqual((try Rx("")).findAll(in: "").map(\.range), [0..<0])
        XCTAssertEqual((try Rx("x*")).findAll(in: "").map(\.range), [0..<0])

        // Anchored empty matches.
        XCTAssertEqual(
            (try Rx("(?m)^")).findAll(in: "a\n").map(\.range),
            [0..<0, 2..<2]
        )
        XCTAssertEqual(
            (try Rx("(?m)$")).findAll(in: "a\n").map(\.range),
            [1..<1, 2..<2]
        )
    }

    func testNonOverlappingLeftmostIteration() throws {
        XCTAssertEqual(
            (try Rx("aa")).findAll(in: "aaaa").map(\.range),
            [0..<2, 2..<4]
        )
        XCTAssertEqual((try Rx("aa")).findAll(in: "aaa").map(\.range), [0..<2])
        XCTAssertEqual((try Rx("abab")).findAll(in: "ababab").map(\.range), [0..<4])
        // Lazy iteration still advances past the consumed scalar.
        XCTAssertEqual(
            (try Rx("a+?")).findAll(in: "aaa").map(\.range),
            [0..<1, 1..<2, 2..<3]
        )
    }

    func testIteratorIsLazyAndStartsFromOffset() throws {
        let re = try Rx("a")
        var iterator = re.findIter(in: "a a a a")
        XCTAssertEqual(iterator.next()?.range, 0..<1)
        XCTAssertEqual(iterator.next()?.range, 2..<3)
        XCTAssertEqual(iterator.next()?.range, 4..<5)
        XCTAssertEqual(iterator.next()?.range, 6..<7)
        XCTAssertNil(iterator.next())
        XCTAssertNil(iterator.next())

        XCTAssertEqual(
            re.findIter(in: "a a a a", from: 3).map { $0.range },
            [4..<5, 6..<7]
        )
        XCTAssertEqual(re.findIter(in: "a", from: 99).map { $0.range }, [])
        XCTAssertEqual(re.findIter(in: "a", from: -5).map { $0.range }, [0..<1])
    }

    func testReplaceAllZeroLengthAndUnicode() throws {
        XCTAssertEqual(try Rx("").replaceAll(in: "ab", with: "-"), "-a-b-")
        XCTAssertEqual(try Rx("x*").replaceAll(in: "ab", with: "-"), "-a-b-")
        XCTAssertEqual(try Rx("a*").replaceAll(in: "baa", with: "[$0]"), "[]b[aa]")
        XCTAssertEqual(try Rx("é").replaceAll(in: "aébéc", with: "E"), "aEbEc")
        XCTAssertEqual(
            try Rx("(\\p{L}+)").replaceAll(in: "ab 12 cd", with: "<$1>"),
            "<ab> 12 <cd>"
        )
        // Replacement with multi-scalar expansion and original text spliced
        // by scalar offsets (emoji counts as one scalar).
        XCTAssertEqual(
            try Rx("(😀)").replaceAll(in: "x😀y😀z", with: "$1!"),
            "x😀!y😀!z"
        )
    }

    // MARK: - Capture numbering

    func testCaptureNumberingOrder() throws {
        let re = try Rx("((a)(b))(?P<n>c)")
        XCTAssertEqual(re.captureCount, 4)
        XCTAssertEqual(re.captureNames, ["n": 4])
        let match = try XCTUnwrap(re.find(in: "abc"))
        XCTAssertEqual(match[0]?.text, "abc")
        XCTAssertEqual(match[1]?.text, "ab")
        XCTAssertEqual(match[2]?.text, "a")
        XCTAssertEqual(match[3]?.text, "b")
        XCTAssertEqual(match[4]?.text, "c")
        XCTAssertEqual(match["n"]?.text, "c")
    }

    // MARK: - Deterministic property/fuzz sweeps

    private let patternTokens: [String] = [
        "a", "b", "c", "A", "B", "1", "2", "é", "É", "α", "Σ", "ς", "😀",
        " ", "\n", "\t", "\\", "\\d", "\\D", "\\w", "\\W", "\\s", "\\S",
        "\\b", "\\B", "\\p{L}", "\\p{Nd}", "\\p{Greek}", "\\P{L}", "\\n",
        "\\x41", "[", "]", "(", ")", "{", "}", "*", "+", "?", "|", "^", "$",
        ".", "-", ",", ":", "<", ">", "=", "!", "P", "i", "m", "s", "x", "U",
        "#", "&", "~", "0", "3", "9", "\\-", "\\]", "\\(",
    ]

    private let textScalars: [Unicode.Scalar] = [
        "a", "b", "c", "A", "1", "é", "É", "α", "Σ", "ς", "😀", "\n", "\t",
        " ", "_", "-", ".", "٣", "\0", "\u{10FFFF}", "]", "(",
    ].compactMap { $0.unicodeScalars.first }

    func testFuzzArbitraryPatternsAndInputsNeverTrap() {
        var rng = SplitMix64(seed: 0x5EED_C0DE_2026)
        let optionChoices: [RegexOptions] = [
            .defaultOptions,
            [.caseInsensitive, .multiLine],
            [.dotMatchesNewline, .multiLine],
            [.ignoreWhitespace, .caseInsensitive, .multiLine],
            [],
        ]
        let templates = ["$0", "$1", "${1}", "$$", "$name", "${x}", "$", "${", "-", "$99", "<$0>"]
        var compiledCount = 0

        for iteration in 0..<500 {
            var pattern = ""
            let tokenCount = rng.nextInt(upperBound: 14)
            for _ in 0..<tokenCount {
                pattern += patternTokens[rng.nextInt(upperBound: patternTokens.count)]
            }
            let options = optionChoices[rng.nextInt(upperBound: optionChoices.count)]
            let regex: Rx
            do {
                regex = try Rx(pattern, options: options)
            } catch let error as RegexError {
                _ = error.description
                continue
            } catch {
                XCTFail("unexpected error type \(error)")
                continue
            }
            compiledCount += 1

            var text = ""
            let scalarCount = rng.nextInt(upperBound: 20)
            for _ in 0..<scalarCount {
                text.unicodeScalars.append(textScalars[rng.nextInt(upperBound: textScalars.count)])
            }
            let scalars = Array(text.unicodeScalars)

            let matches = regex.findAll(in: text)
            var previousEnd = 0
            for match in matches {
                XCTAssertGreaterThanOrEqual(match.start, 0, "iteration \(iteration) pattern \(pattern)")
                XCTAssertLessThanOrEqual(match.start, match.end, "iteration \(iteration) pattern \(pattern)")
                XCTAssertLessThanOrEqual(match.end, scalars.count, "iteration \(iteration) pattern \(pattern)")
                XCTAssertGreaterThanOrEqual(match.start, previousEnd, "iteration \(iteration) pattern \(pattern)")
                XCTAssertEqual(match.text, scalarString(scalars, match.start, match.end))
                XCTAssertEqual(match.captures.count, regex.captureCount + 1)
                XCTAssertEqual(match.captures[0]?.range, match.range)
                for capture in match.captures.compactMap({ $0 }) {
                    XCTAssertGreaterThanOrEqual(capture.start, 0)
                    XCTAssertLessThanOrEqual(capture.start, capture.end)
                    XCTAssertLessThanOrEqual(capture.end, scalars.count)
                    XCTAssertEqual(capture.text, scalarString(scalars, capture.start, capture.end))
                }
                for (name, capture) in match.named {
                    guard let group = regex.captureNames[name] else {
                        XCTFail("named capture \(name) not registered")
                        continue
                    }
                    XCTAssertEqual(match[group]?.text, capture.text)
                    XCTAssertLessThanOrEqual(capture.end, scalars.count)
                }
                previousEnd = match.end
            }
            XCTAssertLessThanOrEqual(matches.count, 2 * scalars.count + 2)

            var iterator = regex.findIter(in: text)
            var iterRanges: [Range<Int>] = []
            while let match = iterator.next() {
                iterRanges.append(match.range)
            }
            XCTAssertEqual(iterRanges, matches.map(\.range), "iteration \(iteration) pattern \(pattern)")

            let template = templates[rng.nextInt(upperBound: templates.count)]
            let replaced = regex.replaceAll(in: text, with: template)
            XCTAssertEqual(replaced, regex.replaceAll(in: text, with: template))

            // Single find agrees with the first iterated match and clamps from.
            let first = regex.find(in: text)
            XCTAssertEqual(first?.range, matches.first?.range)
            XCTAssertEqual(regex.isMatch(in: text), first != nil)
            let from = rng.nextInt(upperBound: max(scalars.count + 3, 1)) - 1
            _ = regex.find(in: text, from: from)
            _ = regex.find(in: text, from: -500)
            _ = regex.find(in: text, from: 10_000)
        }
        XCTAssertGreaterThan(compiledCount, 20, "fuzz sweep should compile a healthy share of patterns")
    }

    func testRandomUnicodePatternsAndInputsNeverTrap() {
        var rng = SplitMix64(seed: 0xF00D_BEEF)
        // Random scalar values, including controls and astral planes (skipping surrogates).
        func randomScalar(_ rng: inout SplitMix64) -> Unicode.Scalar {
            while true {
                let value = UInt32(rng.nextInt(upperBound: 0x110000))
                if let scalar = Unicode.Scalar(value) { return scalar }
            }
        }
        for _ in 0..<150 {
            var pattern = ""
            for _ in 0..<rng.nextInt(upperBound: 10) {
                pattern.unicodeScalars.append(randomScalar(&rng))
            }
            var text = ""
            for _ in 0..<rng.nextInt(upperBound: 16) {
                text.unicodeScalars.append(randomScalar(&rng))
            }
            guard let regex = try? Rx(pattern) else { continue }
            let matches = regex.findAll(in: text)
            var previousEnd = 0
            for match in matches {
                XCTAssertGreaterThanOrEqual(match.start, previousEnd)
                XCTAssertLessThanOrEqual(match.end, text.unicodeScalars.count)
                previousEnd = match.end
            }
            _ = regex.replaceAll(in: text, with: "$$")
        }
    }

    func testRandomStructuredValidPatternsOnText() {
        // Patterns built only from valid, commonly used constructs; every
        // match must be well-formed and ordered even if it never matches.
        var rng = SplitMix64(seed: 0xA11CE)
        let atoms = ["a", "b", ".", "[a-c]", "[^b]", "\\d", "\\w", "\\s", "[[:alpha:]]" /* rejected */, "(a)", "(?:b|c)", "\\b", "^", "$"]
        let validAtoms = atoms.filter { $0 != "[[:alpha:]]" }
        let quantifiers = ["", "*", "+", "?", "*?", "+?", "??", "{1,2}", "{0,3}?", "{2}"]
        let texts = ["", "a", "ab", "abc", "a1b2", "a\nb", "  a  ", "éα1", "aaa", "xyz"]
        for _ in 0..<120 {
            var pattern = ""
            for _ in 0..<(1 + rng.nextInt(upperBound: 4)) {
                pattern += validAtoms[rng.nextInt(upperBound: validAtoms.count)]
                pattern += quantifiers[rng.nextInt(upperBound: quantifiers.count)]
            }
            guard let regex = try? Rx(pattern, options: [.multiLine]) else { continue }
            for text in texts {
                let matches = regex.findAll(in: text)
                let n = text.unicodeScalars.count
                var previousEnd = 0
                for match in matches {
                    XCTAssertGreaterThanOrEqual(match.start, previousEnd, "pattern \(pattern) text \(text)")
                    XCTAssertLessThanOrEqual(match.end, n)
                    previousEnd = match.end
                }
                // replaceAll twice is deterministic and never traps.
                XCTAssertEqual(
                    regex.replaceAll(in: text, with: "<$0>"),
                    regex.replaceAll(in: text, with: "<$0>")
                )
            }
        }
    }

    func testNoCatastrophicBacktrackingOnAdversarialInputs() throws {
        // A backtracking engine would explode on these; the PikeVM is linear.
        let a = String(repeating: "a", count: 3000)
        XCTAssertNil(try Rx("(a+)+b").find(in: a + "c"))
        XCTAssertNil(try Rx("(a|aa)+c").find(in: a + "b"))
        XCTAssertNil(try Rx("(x+x+)+y").find(in: "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"))
        // Long input with greedy quantifiers still returns the full match.
        let full = try XCTUnwrap(try Rx("a+").find(in: a))
        XCTAssertEqual(full.range, 0..<3000)
        XCTAssertEqual(try Rx("a*b").find(in: a + "b")?.range, 0..<3001)
        // Bounded repetitions expand to a linear program, not recursion.
        let bounded = try Rx("(?:a|b){200}")
        XCTAssertEqual(bounded.find(in: String(repeating: "ab", count: 100))?.range, 0..<200)
    }
}
