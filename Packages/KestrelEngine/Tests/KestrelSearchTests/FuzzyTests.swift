import XCTest

@testable import KestrelSearch

final class FuzzyTests: XCTestCase {
    private func score(_ q: String, _ c: String) -> Int32 { fuzzyMatch(q, c)!.score }
    private func indices(_ q: String, _ c: String) -> [UInt32] { fuzzyMatch(q, c)!.indices }

    // core/crates/search/src/fuzzy.rs::subsequence_or_none
    func testSubsequenceOrNone() {
        XCTAssertNotNil(fuzzyMatch("mrs", "src/main.rs"))
        XCTAssertNil(fuzzyMatch("xyz", "src/main.rs"))
        XCTAssertNil(fuzzyMatch("main", ""))
        XCTAssertNil(fuzzyMatch("longerquery", "short"))
        XCTAssertNil(fuzzyMatch("nm", "main"))
    }

    // fuzzy.rs::empty_query_matches_everything
    func testEmptyQueryMatchesEverything() {
        let m = fuzzyMatch("", "src/main.rs")!
        XCTAssertEqual(m.score, 0)
        XCTAssertTrue(m.indices.isEmpty)
        XCTAssertEqual(fuzzyScore("", ""), 0)
    }

    // fuzzy.rs::matched_indices_are_reported
    func testMatchedIndicesAreReported() {
        XCTAssertEqual(indices("mrs", "src/main.rs"), [4, 9, 10])
        XCTAssertEqual(indices("main", "src/main.rs"), [4, 5, 6, 7])
        let m = fuzzyMatch("mrs", "src/main.rs")!
        XCTAssertEqual(m.indices.count, 3)
        XCTAssertTrue(zip(m.indices, m.indices.dropFirst()).allSatisfy { $0 < $1 })
    }

    // fuzzy.rs::smart_case_lowercase_query_is_insensitive
    // fuzzy.rs::smart_case_uppercase_query_is_sensitive
    func testSmartCase() {
        XCTAssertNotNil(fuzzyMatch("main", "src/MAIN.rs"))
        XCTAssertNotNil(fuzzyMatch("MAIN", "src/MAIN.rs"))
        XCTAssertEqual(indices("main", "src/MAIN.rs"), [4, 5, 6, 7])
        XCTAssertNotNil(fuzzyMatch("Main", "src/Main.rs"))
        XCTAssertNil(fuzzyMatch("Main", "src/main.rs"))
        XCTAssertNil(fuzzyMatch("M", "src/main.rs"))
        XCTAssertNotNil(fuzzyMatch("M", "src/Main.rs"))
        XCTAssertNil(fuzzyMatch("maiN", "src/main.rs"))
    }

    // fuzzy.rs::exact_case_preferred_when_insensitive
    func testExactCasePreferred() {
        XCTAssertGreaterThan(score("main", "src/main.rs"), score("main", "src/MAIN.rs"))
    }

    // fuzzy.rs::consecutive_beats_scattered
    func testConsecutiveBeatsScattered() {
        XCTAssertGreaterThan(score("main", "src/main.rs"), score("main", "src/my_app/init.rs"))
        XCTAssertGreaterThan(
            fuzzyScore("main", "src/main.rs")!, fuzzyScore("main", "src/my_app/init.rs")!)
    }

    // fuzzy.rs::word_boundary_bonus
    func testWordBoundaryBonus() {
        XCTAssertGreaterThan(score("tb", "test_bar.rs"), score("tb", "testbar.rs"))
        XCTAssertGreaterThan(score("tb", "test-bar.rs"), score("tb", "testbar.rs"))
        XCTAssertGreaterThan(score("tb", "test.bar.rs"), score("tb", "testbar.rs"))
    }

    // fuzzy.rs::camel_case_bonus
    func testCamelCaseBonus() {
        XCTAssertGreaterThan(score("fb", "fooBar.rs"), score("fb", "foobar.rs"))
        XCTAssertGreaterThan(score("mw", "myWidget.rs"), score("mw", "mywidget.rs"))
        XCTAssertGreaterThan(score("xp", "XMLParser.rs"), score("xp", "XMLparser.rs"))
    }

    // fuzzy.rs::path_separator_bonus
    func testPathSeparatorBonus() {
        XCTAssertGreaterThan(score("sr", "src/file.rs"), score("sr", "asr/file.rs"))
        XCTAssertGreaterThan(score("fb", "foo/bar.rs"), score("fb", "fobar.rs"))
    }

    // fuzzy.rs::filename_beats_directory
    func testFilenameBeatsDirectory() {
        XCTAssertGreaterThan(score("util", "src/util.rs"), score("util", "util/file.rs"))
        XCTAssertGreaterThan(score("m", "src/main.rs"), score("m", "src/xm.rs"))
    }

    // fuzzy.rs::ranking_mrs_prefers_main_rs
    func testRankingMRSPrefersMain() {
        let candidates = [
            "src/models.rs", "murus/file.txt", "src/mouse.rs", "src/main.rs", "README.md",
            "src/lib.rs",
        ]
        let hits = fuzzyTopK("mrs", candidates, 3)
        XCTAssertEqual(hits[0].candidate, "src/main.rs")
        XCTAssertEqual(hits[0].index, 3)
        XCTAssertEqual(hits[0].indices, [4, 9, 10])
        XCTAssertTrue(zip(hits, hits.dropFirst()).allSatisfy { $0.score >= $1.score })
    }

    // fuzzy.rs::ranking_orders_expected_first
    func testRankingOrdersExpectedFirst() {
        let hits = fuzzyTopK("main", ["src/my_app/init.rs", "src/main.rs", "domain.rs"], 3)
        XCTAssertEqual(hits[0].candidate, "src/main.rs")
    }

    // fuzzy.rs::unicode_indices_are_character_indices
    func testUnicodeIndicesAreCharacterIndices() {
        XCTAssertEqual(indices("mé", "src/mé.rs"), [4, 5])
        XCTAssertNil(fuzzyMatch("mé", "src/me.rs"))
        XCTAssertNil(fuzzyMatch("Mé", "src/mé.rs"))
        XCTAssertNotNil(fuzzyMatch("Mé", "src/Mé.rs"))
        XCTAssertEqual(indices("rs", "sré/main.rs"), [9, 10])
    }

    // fuzzy.rs::unicode_case_folding_is_simple_and_smart_case
    func testUnicodeCaseFolding() {
        XCTAssertNotNil(fuzzyMatch("ä", "ÄPFEL.rs"))
        XCTAssertNil(fuzzyMatch("Ä", "äpfel.rs"))
        XCTAssertNotNil(fuzzyMatch("Ä", "Äpfel.rs"))
        XCTAssertNotNil(fuzzyMatch("σ", "ΣΣ.rs"))
        XCTAssertNil(fuzzyMatch("Σ", "σωσ"))
        XCTAssertNil(fuzzyMatch("ς", "ΣΣ.rs"))
        XCTAssertNil(fuzzyMatch("i", "İ.rs"))
        XCTAssertNil(fuzzyMatch("ss", "ß.rs"))
        XCTAssertNil(fuzzyMatch("ß", "SS.rs"))
    }

    // fuzzy.rs::long_candidates_match
    func testLongCandidatesMatch() {
        let candidate = String(repeating: "a", count: 500) + "src/main.rs"
        let m = fuzzyMatch("mrs", candidate)!
        XCTAssertEqual(m.indices, [504, 509, 510])
    }

    // fuzzy.rs::top_k_edge_cases
    // fuzzy.rs::top_k_ties_keep_input_order
    func testTopKEdgeCases() {
        let candidates = ["src/main.rs", "src/lib.rs"]
        XCTAssertTrue(fuzzyTopK("mrs", candidates, 0).isEmpty)
        XCTAssertTrue(fuzzyTopK("mrs", [], 5).isEmpty)
        let hits = fuzzyTopK("mrs", candidates, 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].candidate, "src/main.rs")
        let empty = fuzzyTopK("", candidates, 2)
        XCTAssertEqual(empty.count, 2)
        XCTAssertEqual(empty[0].index, 0)
        XCTAssertTrue(empty.allSatisfy { $0.score == 0 && $0.indices.isEmpty })
        let ties = fuzzyTopK("main", ["a/main.rs", "b/main.rs", "c/main.rs"], 3)
        XCTAssertEqual(ties.map { $0.index }, [0, 1, 2])
        XCTAssertTrue(zip(ties, ties.dropFirst()).allSatisfy { $0.score == $1.score })
    }

    // fuzzy.rs::top_k_over_many_candidates_finds_expected
    func testTopKOverManyCandidates() {
        var candidates = (0..<20_000).map { "src/module_\($0)/file_\($0).rs" }
        candidates.append("src/main.rs")
        let hits = fuzzyTopK("mrs", candidates, 5)
        XCTAssertEqual(hits[0].candidate, "src/main.rs")
        XCTAssertTrue(zip(hits, hits.dropFirst()).allSatisfy { $0.score >= $1.score })
    }

    // fuzzy.rs::score_and_match_agree
    // fuzzy.rs::batch_scores_agree_with_match
    func testScoreAndMatchAgree() {
        let pairs = [
            ("mrs", "src/main.rs"), ("main", "src/my_app/init.rs"), ("fb", "fooBar.rs"),
            ("util", "util/file.rs"), ("Mé", "src/Mé.rs"), ("xyz", "src/main.rs"),
        ]
        for (q, c) in pairs {
            // The score-only path (bulk ranking) agrees with fuzzyMatch.
            XCTAssertEqual(fuzzyBatchScores(q, [c])[0], fuzzyMatch(q, c)?.score, "\(q) vs \(c)")
            XCTAssertEqual(fuzzyScore(q, c), fuzzyMatch(q, c).map { UInt32(max(0, $0.score)) })
        }
        let long = String(repeating: "a", count: 64)
        let candidates = ["src/main.rs", "src/models.rs", "README.md", "src/Mé.rs", "", long]
        for query in ["", "mrs", "Mé", "xyz", "a"] {
            let batch = fuzzyBatchScores(query, candidates)
            XCTAssertEqual(batch.count, candidates.count)
            for (i, c) in candidates.enumerated() {
                XCTAssertEqual(batch[i], fuzzyMatch(query, c)?.score, "\(query) vs \(c)")
            }
        }
        XCTAssertTrue(fuzzyBatchScores("mrs", []).isEmpty)
    }

    // fuzzy.rs::fuzzy_score_clamps_negative_alignment_to_zero
    func testFuzzyScoreClampsNegative() {
        let candidate = String(repeating: "a", count: 200) + "z"
        let m = fuzzyMatch("z", candidate)!
        XCTAssertEqual(m.indices, [200])
        XCTAssertLessThan(m.score, 0)
        XCTAssertEqual(fuzzyScore("z", candidate), 0)
        XCTAssertEqual(fuzzyBatchScores("z", [candidate]), [m.score])
    }

    // fuzzy.rs::combining_query_uses_char_indices_not_graphemes
    func testCombiningQuery() {
        XCTAssertEqual(indices("e\u{301}", "e\u{301}"), [0, 1])
        XCTAssertNil(fuzzyMatch("e\u{301}", "\u{e9}"))
        XCTAssertNil(fuzzyMatch("\u{e9}", "e\u{301}"))
        XCTAssertEqual(indices("\u{e9}", "x\u{e9}y"), [1])
    }

    // fuzzy.rs::top_k_with_max_k_returns_all_matches
    func testTopKWithMaxK() {
        let hits = fuzzyTopK(
            "mrs", ["src/main.rs", "src/lib.rs", "src/models.rs", "README.md"], .max)
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[0].candidate, "src/main.rs")
        XCTAssertTrue(hits.allSatisfy { $0.candidate != "README.md" })
    }

    // fuzzy.rs::match_is_optimal
    // fuzzy.rs::match_indices_form_subsequence
    // fuzzy.rs::match_iff_subsequence
    func testPropertyAlignmentOptimalAndSubsequence() {
        var rng = SplitMixLite(seed: 0xABCDE)
        let alphabet: [Character] = ["a", "b", "m", "r", "s", "A", "M", "/", "_", ".", " "]
        func randString(_ max: Int) -> String {
            let n = Int(rng.next() % UInt64(max + 1))
            var s = ""
            for _ in 0..<n { s.append(alphabet[Int(rng.next() % UInt64(alphabet.count))]) }
            return s
        }
        for _ in 0..<300 {
            let q = randString(5)
            let c = randString(9)
            let m = fuzzyMatch(q, c)
            if let m = m {
                XCTAssertEqual(m.indices.count, q.unicodeScalars.count)
                let cchars = Array(c.unicodeScalars)
                let qchars = Array(q.unicodeScalars)
                XCTAssertTrue(zip(m.indices, m.indices.dropFirst()).allSatisfy { $0 < $1 })
                for (qi, ci) in zip(qchars, m.indices) {
                    XCTAssertEqual(String(cchars[Int(ci)]).lowercased(), String(qi).lowercased())
                }
            }
            // Brute force best for small strings
            let qc = Array(q)
            let cc = Array(c)
            if qc.isEmpty {
                XCTAssertEqual(fuzzyMatch(q, c)?.score, 0)
            } else if !qc.isEmpty && qc.count <= 3 {
                let cs = q.unicodeScalars.contains { $0.properties.isUppercase }
                let qs = Array(q.unicodeScalars)
                let csArr = Array(c.unicodeScalars)
                let start = csArr.lastIndex(where: { $0 == "/" || $0 == "\\" }).map { $0 + 1 } ?? 0
                func alignScore(_ positions: [Int]) -> Int32 {
                    var total: Int32 = 0
                    var prev: Int?
                    for (i, pos) in positions.enumerated() {
                        let exact = csArr[pos] == qs[i] ? Int32(1) : 0
                        total += SCORE_MATCH + exact
                        let bonus = positionBonus(csArr, pos, start)
                        if let p = prev {
                            if p + 1 == pos {
                                total += max(bonus, BONUS_CONSECUTIVE)
                            } else {
                                total += bonus + gapPenalty(pos - p - 1)
                            }
                        } else {
                            total += bonus + PENALTY_LEADING_PER_CHAR * Int32(pos)
                        }
                        prev = pos
                    }
                    if let last = prev {
                        total += PENALTY_TRAILING_PER_CHAR * Int32(csArr.count - 1 - last)
                    }
                    return total
                }
                var best: Int32?
                func enumerate(_ qi: Int, _ from: Int, _ chosen: inout [Int]) {
                    if qi == qs.count {
                        let s = alignScore(chosen)
                        best = best.map { max($0, s) } ?? s
                        return
                    }
                    for pos in from..<csArr.count {
                        let eq =
                            cs
                            ? csArr[pos] == qs[qi]
                            : String(csArr[pos]).lowercased() == String(qs[qi]).lowercased()
                        if eq {
                            chosen.append(pos)
                            enumerate(qi + 1, pos + 1, &chosen)
                            chosen.removeLast()
                        }
                    }
                }
                var chosen: [Int] = []
                enumerate(0, 0, &chosen)
                XCTAssertEqual(m?.score, best, "q=\(q) c=\(c)")
            }
        }
    }
}

private struct SplitMixLite {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
