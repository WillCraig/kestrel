import KestrelTestSupport
import XCTest

@testable import KestrelText

final class LayoutTests: XCTestCase {
    private func mono() -> FontKey {
        FontKey.monospace()
    }

    private func shape(_ line: String, _ size: Float) -> LaidOutLine {
        MonospaceShaper().shape(line, font: mono(), size: size)
    }

    // core/crates/text/src/layout.rs::control_chars_agree_between_ascii_and_grapheme_paths
    func testControlCharsAgreeBetweenAsciiAndGraphemePaths() {
        let ascii = shape("a\u{7}b", 10.0)
        XCTAssertEqual(ascii.clusters.count, 2)
        XCTAssertEqual(ascii.clusters[0].charRange, 0..<2)
        XCTAssertEqual(ascii.width, 12.0)
        let tilde = shape("a~b", 10.0)
        XCTAssertEqual(tilde.clusters.count, 3)
        XCTAssertEqual(tilde.width, 18.0)
    }

    // core/crates/text/src/layout.rs::monospace_ascii_advances
    func testMonospaceAsciiAdvances() {
        let line = shape("abc", 10.0)
        XCTAssertEqual(line.text, "abc")
        XCTAssertEqual(line.width, 18.0)
        XCTAssertEqual(line.sourceCharCount, 3)
        XCTAssertEqual(line.clusters.count, 3)
        XCTAssertEqual(line.glyphs.count, 3)
        XCTAssertEqual(line.runs.count, 1)
        XCTAssertEqual(line.runs[0].charRange, 0..<3)
        XCTAssertEqual(line.runs[0].byteRange, 0..<3)
        XCTAssertEqual(line.clusters[1].charRange, 1..<2)
        XCTAssertEqual(line.clusters[1].byteRange, 1..<2)
        XCTAssertEqual(line.clusters[1].x, 6.0)
        XCTAssertEqual(line.glyphs[1].clusterIndex, 1)
        XCTAssertEqual(line.glyphs[1].glyphId, UInt32(Unicode.Scalar("b").value))
        XCTAssertEqual(line.glyphs[1].advance, 6.0)
    }

    // core/crates/text/src/layout.rs::empty_line
    func testEmptyLine() {
        let line = shape("", 10.0)
        XCTAssertEqual(line.width, 0.0)
        XCTAssertTrue(line.clusters.isEmpty)
        XCTAssertTrue(line.glyphs.isEmpty)
        XCTAssertTrue(line.runs.isEmpty)
        XCTAssertEqual(line.xForColumn(0), 0.0)
        XCTAssertEqual(line.columnForX(42.0), 0)
        XCTAssertEqual(line.columnForX(Float.nan), 0)
    }

    // core/crates/text/src/layout.rs::tabs_advance_to_next_stop
    func testTabsAdvanceToNextStop() {
        let line = shape("\tx", 10.0)
        XCTAssertEqual(line.clusters[0].advance, 24.0)
        XCTAssertEqual(line.clusters[1].x, 24.0)
        XCTAssertEqual(line.width, 30.0)
        XCTAssertEqual(line.xForColumn(1), 24.0)

        let line2 = shape("ab\t", 10.0)
        XCTAssertEqual(line2.width, 24.0)
        XCTAssertEqual(line2.xForColumn(2), 12.0)
        XCTAssertEqual(line2.xForColumn(3), 24.0)

        let noTab = MonospaceShaper().withTabWidth(1)
        let line3 = noTab.shape("a\tb", font: mono(), size: 10.0)
        XCTAssertEqual(line3.width, 18.0)
    }

    // core/crates/text/src/layout.rs::wide_and_emoji_graphemes_take_two_columns
    func testWideAndEmojiGraphemesTakeTwoColumns() {
        let line = shape("a\u{4e2d}b", 10.0)
        XCTAssertEqual(line.clusters.count, 3)
        XCTAssertEqual(line.clusters[1].advance, 12.0)
        XCTAssertEqual(line.width, 24.0)
        XCTAssertEqual(line.clusters[1].byteRange, 1..<4)
        XCTAssertEqual(line.clusters[1].charRange, 1..<2)
        XCTAssertEqual(line.clusters[2].byteRange, 4..<5)

        let emojiLine = shape("\u{1f600}x", 10.0)
        XCTAssertEqual(emojiLine.clusters.count, 2)
        XCTAssertEqual(emojiLine.width, 18.0)
    }

    // core/crates/text/src/layout.rs::combining_marks_merge_into_base_cluster
    func testCombiningMarksMergeIntoBaseCluster() {
        let line = shape("e\u{301}x", 10.0)
        XCTAssertEqual(line.clusters.count, 2)
        XCTAssertEqual(line.clusters[0].charRange, 0..<2)
        XCTAssertEqual(line.clusters[0].byteRange, 0..<3)
        XCTAssertEqual(line.width, 12.0)
        XCTAssertEqual(line.xForColumn(1), 0.0)
        XCTAssertEqual(line.xForColumn(2), 6.0)

        let zwj = shape("\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", 10.0)
        XCTAssertEqual(zwj.clusters.count, 1)
        XCTAssertEqual(zwj.clusters[0].charRange, 0..<5)
        XCTAssertEqual(zwj.width, 12.0)
    }

    // core/crates/text/src/layout.rs::leading_combining_mark_is_zero_width
    func testLeadingCombiningMarkIsZeroWidth() {
        let line = shape("\u{301}a", 10.0)
        XCTAssertEqual(line.width, 6.0)
        XCTAssertEqual(line.clusters.count, 2)
        XCTAssertEqual(line.clusters[0].advance, 0.0)
        XCTAssertEqual(line.columnForX(0.0), 0)
        XCTAssertEqual(line.xForColumn(1), 0.0)
        XCTAssertEqual(line.xForColumn(2), 6.0)
    }

    // core/crates/text/src/layout.rs::terminators_are_unshaped
    func testTerminatorsAreUnshaped() {
        let line = shape("ab\n", 10.0)
        XCTAssertEqual(line.clusters.count, 2)
        XCTAssertEqual(line.width, 12.0)
        XCTAssertEqual(line.xForColumn(2), 12.0)
        XCTAssertEqual(line.xForColumn(99), 12.0)

        let line2 = shape("ab\r\ncd", 10.0)
        XCTAssertEqual(line2.clusters.count, 4)
        XCTAssertEqual(line2.clusters[2].charRange, 4..<5)
        XCTAssertEqual(line2.width, 24.0)
    }

    // core/crates/text/src/layout.rs::invalid_sizes_sanitize_instead_of_panicking
    func testInvalidSizesSanitizeInsteadOfPanicking() {
        for bad in [Float(0.0), -3.0, Float.nan, Float.infinity] {
            let line = shape("ab", bad)
            let expected = 2.0 * DEFAULT_FONT_SIZE * DEFAULT_CHAR_WIDTH_RATIO
            XCTAssertLessThan(abs(line.width - expected), 1e-4, "size \(bad)")
            XCTAssertEqual(sanitizeFontSize(bad), DEFAULT_FONT_SIZE)
        }
        XCTAssertEqual(sanitizeFontSize(14.5), 14.5)
    }

    // core/crates/text/src/layout.rs::shaper_is_object_safe_and_reports_metrics
    func testShaperIsObjectSafeAndReportsMetrics() {
        let shaper: any Shaper = MonospaceShaper()
        let line = shaper.shape("hi", font: mono(), size: 20.0)
        XCTAssertEqual(line.width, 24.0)
        let m = shaper.fontMetrics(mono(), size: 20.0)
        XCTAssertEqual(m.ascent, 16.0)
        XCTAssertEqual(m.descent, 4.0)
        XCTAssertEqual(m.lineHeight, 20.0)
        XCTAssertEqual(
            FontMetrics(fromSize: Float.nan).lineHeight, DEFAULT_FONT_SIZE)
    }

    // core/crates/text/src/layout.rs::hit_testing_boundaries_and_midpoints
    func testHitTestingBoundariesAndMidpoints() {
        let line = shape("ab", 10.0)
        XCTAssertEqual(line.xForColumn(0), 0.0)
        XCTAssertEqual(line.xForColumn(1), 6.0)
        XCTAssertEqual(line.xForColumn(2), 12.0)
        XCTAssertEqual(line.columnForX(-100.0), 0)
        XCTAssertEqual(line.columnForX(0.0), 0)
        XCTAssertEqual(line.columnForX(2.9), 0)
        XCTAssertEqual(line.columnForX(3.0), 1)
        XCTAssertEqual(line.columnForX(6.0), 1)
        XCTAssertEqual(line.columnForX(9.1), 2)
        XCTAssertEqual(line.columnForX(12.0), 2)
        XCTAssertEqual(line.columnForX(1_000.0), 2)
        XCTAssertEqual(line.columnForX(Float.nan), 0)
        let tabLine = shape("\tx", 10.0)
        XCTAssertEqual(tabLine.columnForX(11.0), 0)
        XCTAssertEqual(tabLine.columnForX(13.0), 1)
    }

    // core/crates/text/src/layout.rs::hit_testing_roundtrips_at_every_caret_boundary
    func testHitTestingRoundtripsAtEveryCaretBoundary() {
        for text in ["", "a", "hello world", "a\tbb\ncc", "  indented();"] {
            let line = shape(text, 13.0)
            for cluster in line.clusters {
                let x = line.xForColumn(cluster.charRange.lowerBound)
                XCTAssertEqual(
                    line.columnForX(x), cluster.charRange.lowerBound, "\(text)")
            }
            let end = line.xForColumn(line.sourceCharCount)
            XCTAssertEqual(end, line.width, "\(text)")
            XCTAssertEqual(
                line.columnForX(end),
                line.clusters.last?.charRange.upperBound ?? 0,
                "\(text)"
            )
        }
    }

    // core/crates/text/src/layout.rs::cache_hit_miss_and_key_dimensions
    func testCacheHitMissAndKeyDimensions() {
        let shaper = MonospaceShaper()
        let cache = LayoutCache(capacity: 16)
        let a1 = cache.layout("hello", font: mono(), size: 12.0, shaper: shaper)
        let a2 = cache.layout("hello", font: mono(), size: 12.0, shaper: shaper)
        XCTAssertTrue(a1 === a2)
        XCTAssertEqual(cache.stats.misses, 1)
        XCTAssertEqual(cache.stats.hits, 1)

        cache.layout("hello", font: mono(), size: 13.0, shaper: shaper)
        cache.layout("hello", font: mono().withWeight(700), size: 12.0, shaper: shaper)
        cache.layout("hello", font: mono().withItalic(true), size: 12.0, shaper: shaper)
        let other = FontKey("Menlo")
        cache.layout("hello", font: other, size: 12.0, shaper: shaper)
        cache.layout("hellp", font: mono(), size: 12.0, shaper: shaper)
        XCTAssertEqual(cache.stats.misses, 6)
        XCTAssertEqual(cache.len, 6)
        XCTAssertLessThan(abs(cache.stats.hitRate - 1.0 / 7.0), 1e-12)

        cache.layout("hello", font: mono(), size: Float.nan, shaper: shaper)
        XCTAssertEqual(cache.stats.misses, 6)
        XCTAssertEqual(cache.stats.hits, 2)
        cache.layout("hello", font: mono(), size: DEFAULT_FONT_SIZE, shaper: shaper)
        XCTAssertEqual(cache.stats.hits, 3)
    }

    // core/crates/text/src/layout.rs::cache_lru_evicts_least_recently_used
    func testCacheLruEvictsLeastRecentlyUsed() {
        let shaper = MonospaceShaper()
        let cache = LayoutCache(capacity: 2)
        cache.layout("a", font: mono(), size: 12.0, shaper: shaper)
        cache.layout("b", font: mono(), size: 12.0, shaper: shaper)
        cache.layout("a", font: mono(), size: 12.0, shaper: shaper)
        cache.layout("c", font: mono(), size: 12.0, shaper: shaper)
        XCTAssertEqual(cache.len, 2)
        XCTAssertEqual(cache.stats.evictions, 1)
        cache.layout("a", font: mono(), size: 12.0, shaper: shaper)
        cache.layout("b", font: mono(), size: 12.0, shaper: shaper)
        XCTAssertEqual(cache.stats.hits, 2)
        XCTAssertEqual(cache.stats.misses, 4)
    }

    // core/crates/text/src/layout.rs::cache_capacity_zero_disables_and_resize_evicts
    func testCacheCapacityZeroDisablesAndResizeEvicts() {
        let shaper = MonospaceShaper()
        let cache = LayoutCache(capacity: 0)
        let one = cache.layout("a", font: mono(), size: 12.0, shaper: shaper)
        let two = cache.layout("a", font: mono(), size: 12.0, shaper: shaper)
        XCTAssertFalse(one === two)
        XCTAssertEqual(cache.stats.misses, 2)
        XCTAssertTrue(cache.isEmpty)

        let cache2 = LayoutCache(capacity: 4)
        for s in ["a", "b", "c", "d"] {
            cache2.layout(s, font: mono(), size: 12.0, shaper: shaper)
        }
        cache2.layout("a", font: mono(), size: 12.0, shaper: shaper)
        cache2.resize(2)
        XCTAssertEqual(cache2.len, 2)
        XCTAssertEqual(cache2.stats.evictions, 2)
        cache2.layout("a", font: mono(), size: 12.0, shaper: shaper)
        cache2.layout("b", font: mono(), size: 12.0, shaper: shaper)
        cache2.resize(0)
        XCTAssertTrue(cache2.isEmpty)
    }

    // core/crates/text/src/layout.rs::cache_clear_keeps_stats_and_reset_stats_zeroes
    func testCacheClearKeepsStatsAndResetStatsZeroes() {
        let shaper = MonospaceShaper()
        let cache = LayoutCache(capacity: 8)
        cache.layout("x", font: mono(), size: 12.0, shaper: shaper)
        cache.layout("x", font: mono(), size: 12.0, shaper: shaper)
        cache.clear()
        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(cache.stats.hits, 1)
        cache.layout("x", font: mono(), size: 12.0, shaper: shaper)
        XCTAssertEqual(cache.stats.misses, 2)
        cache.resetStats()
        XCTAssertEqual(cache.stats, CacheStats())
        XCTAssertEqual(cache.stats.hitRate, 0.0)
    }

    // core/crates/text/src/layout.rs::layout_lines_viewport_cold_then_warm
    func testLayoutLinesViewportColdThenWarm() {
        let shaper = MonospaceShaper()
        let owned = (0..<60).map { i in "    let value_\(i) = compute(input, 42);" }
        let cache = LayoutCache(capacity: 512)
        let cold = cache.layoutLines(owned, font: mono(), size: 14.0, shaper: shaper)
        XCTAssertEqual(cold.count, 60)
        XCTAssertEqual(cache.stats.misses, 60)
        XCTAssertEqual(cache.stats.hits, 0)
        let misses = cache.stats.misses
        let warm = cache.layoutLines(owned, font: mono(), size: 14.0, shaper: shaper)
        XCTAssertEqual(cache.stats.misses, misses)
        XCTAssertEqual(cache.stats.hits, 60)
        for (a, b) in zip(cold, warm) {
            XCTAssertTrue(a === b)
        }
    }

    // core/crates/text/src/layout.rs::font_key_fields_and_clamping
    func testFontKeyFieldsAndClamping() {
        let f = FontKey("Menlo").withWeight(20).withItalic(true)
        XCTAssertEqual(f.family, "Menlo")
        XCTAssertEqual(f.weight, 100)
        XCTAssertTrue(f.isItalic)
        XCTAssertEqual(FontKey(), FontKey.monospace())
        XCTAssertNotEqual(FontKey.monospace(), FontKey.monospace().withWeight(700))
        XCTAssertEqual(MonospaceShaper().withTabWidth(0).tabWidth, 1)
        XCTAssertEqual(
            MonospaceShaper().withCharWidthRatio(0.0).charWidthRatio,
            DEFAULT_CHAR_WIDTH_RATIO
        )
    }

    // core/crates/text/src/layout.rs::from_parts_rejects_out_of_bounds_glyph_cluster
    func testFromPartsRejectsOutOfBoundsGlyphCluster() {
        let glyphs = [
            Glyph(clusterIndex: 9, glyphId: 65, x: 0.0, advance: 6.0)
        ]
        XCTAssertEqual(
            LaidOutLine.invariantViolation(runs: [], glyphs: glyphs, clusters: []),
            "glyph cluster_index out of bounds"
        )
    }

    // core/crates/text/src/layout.rs::from_parts_rejects_empty_cluster_range
    func testFromPartsRejectsEmptyClusterRange() {
        let clusters = [
            Cluster(charRange: 0..<0, byteRange: 0..<0, x: 0.0, advance: 6.0)
        ]
        XCTAssertEqual(
            LaidOutLine.invariantViolation(runs: [], glyphs: [], clusters: clusters),
            "cluster ranges must be non-empty"
        )
    }

    // core/crates/text/src/layout.rs::from_parts_rejects_out_of_bounds_run_range
    func testFromPartsRejectsOutOfBoundsRunRange() {
        let runs = [
            GlyphRun(
                charRange: 0..<1,
                byteRange: 0..<1,
                glyphRange: 0..<1,
                clusterRange: 0..<0,
                direction: .ltr
            )
        ]
        XCTAssertEqual(
            LaidOutLine.invariantViolation(runs: runs, glyphs: [], clusters: []),
            "run ranges out of bounds"
        )
    }

    // core/crates/text/src/layout.rs::hit_test_aliases_match_primary_apis
    func testHitTestAliasesMatchPrimaryApis() {
        for text in ["", "a\u{4e2d}b"] {
            let line = shape(text, 10.0)
            for col in [0, 1, 2, 3, 99] {
                XCTAssertEqual(
                    line.caretXForColumn(col), line.xForColumn(col), "\(text) col \(col)")
            }
            for x in [
                Float(-5.0), 0.0, 3.0, 6.0, 100.0, Float.nan, Float.infinity, -Float.infinity,
            ] {
                XCTAssertEqual(line.columnAtX(x), line.columnForX(x), "\(text) x \(x)")
            }
        }
    }

    // core/crates/text/src/layout.rs::sanitize_and_ratio_fall_back_for_negative_infinity_and_signed_zero
    func testSanitizeAndRatioFallBackForNegativeInfinityAndSignedZero() {
        XCTAssertEqual(sanitizeFontSize(-Float.infinity), DEFAULT_FONT_SIZE)
        XCTAssertEqual(sanitizeFontSize(-0.0), DEFAULT_FONT_SIZE)
        XCTAssertEqual(sanitizeFontSize(Float.leastNonzeroMagnitude), Float.leastNonzeroMagnitude)
        for bad in [Float.nan, Float.infinity, -Float.infinity, -2.0] {
            XCTAssertEqual(
                MonospaceShaper().withCharWidthRatio(bad).charWidthRatio,
                DEFAULT_CHAR_WIDTH_RATIO,
                "ratio \(bad)"
            )
        }
        XCTAssertEqual(
            MonospaceShaper().withCharWidthRatio(2.0).charWidthRatio, 2.0)
        XCTAssertEqual(FontKey("x").withWeight(901).weight, 900)
        XCTAssertEqual(FontKey("x").withWeight(Int(UInt16.max)).weight, 900)
        XCTAssertEqual(FontKey("").family, "")
    }

    // core/crates/text/src/layout.rs::lone_terminator_shapes_to_no_clusters
    func testLoneTerminatorShapesToNoClusters() {
        for (text, chars) in [("\r\n", 2), ("\n", 1), ("\r", 1)] {
            let line = shape(text, 10.0)
            XCTAssertEqual(line.width, 0.0, "\(text)")
            XCTAssertTrue(line.clusters.isEmpty, "\(text)")
            XCTAssertTrue(line.glyphs.isEmpty, "\(text)")
            XCTAssertTrue(line.runs.isEmpty, "\(text)")
            XCTAssertEqual(line.text, text)
            XCTAssertEqual(line.sourceCharCount, chars)
            XCTAssertEqual(line.xForColumn(0), 0.0)
            XCTAssertEqual(line.columnForX(10.0), 0)
        }
    }

    // -- property tests (core/crates/text/src/layout.rs::prop_tests) --

    private static let tokens: [String] = [
        "a", "bb", " ", "\t", "\u{4e2d}", "\u{e9}", "e\u{301}", "\u{1f680}",
    ]

    private func tokenLine(_ rng: inout SplitMix64) -> String {
        let count = rng.nextInt(upperBound: 24)
        var out = ""
        for _ in 0..<count {
            let idx = rng.nextInt(upperBound: 8)
            out += LayoutTests.tokens[idx % LayoutTests.tokens.count]
        }
        return out
    }

    // core/crates/text/src/layout.rs::prop_tests::clusters_partition_and_advances_sum_to_width
    func testClustersPartitionAndAdvancesSumToWidth() throws {
        let harness = PropertyHarness(seed: 0xA01, runs: 128)
        try harness.check({ rng in self.tokenLine(&rng) }) { line in
            let laid = self.shape(line, 11.0)
            XCTAssertEqual(laid.text, line)
            var expectChar = 0
            var expectX: Float = 0.0
            let textBytes = Array(line.utf8)
            for (i, c) in laid.clusters.enumerated() {
                XCTAssertEqual(c.charRange.lowerBound, expectChar)
                XCTAssertLessThan(abs(c.x - expectX), 1e-3)
                XCTAssertGreaterThan(c.charRange.upperBound, c.charRange.lowerBound)
                let slice = String(decoding: textBytes[c.byteRange], as: UTF8.self)
                XCTAssertEqual(
                    slice.unicodeScalars.count,
                    c.charRange.upperBound - c.charRange.lowerBound
                )
                expectChar = c.charRange.upperBound
                expectX += c.advance
                XCTAssertTrue(laid.glyphs.contains { Int($0.clusterIndex) == i })
            }
            XCTAssertEqual(expectChar, line.unicodeScalars.count)
            XCTAssertLessThan(abs(laid.width - expectX), 1e-3)
            XCTAssertEqual(laid.glyphs.count, laid.clusters.count)
        }
    }

    // core/crates/text/src/layout.rs::prop_tests::caret_boundaries_roundtrip
    func testCaretBoundariesRoundtrip() throws {
        let harness = PropertyHarness(seed: 0xA02, runs: 128)
        try harness.check({ rng in self.tokenLine(&rng) }) { line in
            let laid = self.shape(line, 13.0)
            for c in laid.clusters {
                let x = laid.xForColumn(c.charRange.lowerBound)
                XCTAssertEqual(laid.columnForX(x), c.charRange.lowerBound)
            }
        }
    }

    // core/crates/text/src/layout.rs::prop_tests::cache_second_pass_is_all_hits
    func testCacheSecondPassIsAllHits() throws {
        let harness = PropertyHarness(seed: 0xA03, runs: 128)
        try harness.check({ rng -> (String, String) in
            let line = self.tokenLine(&rng)
            let other = self.tokenLine(&rng)
            return (line, other)
        }) { value in
            let (line, other) = value
            let shaper = MonospaceShaper()
            let cache = LayoutCache(capacity: 64)
            cache.layout(line, font: self.mono(), size: 12.0, shaper: shaper)
            cache.layout(other, font: self.mono(), size: 12.0, shaper: shaper)
            let misses = cache.stats.misses
            let hits = cache.stats.hits
            cache.layout(line, font: self.mono(), size: 12.0, shaper: shaper)
            cache.layout(other, font: self.mono(), size: 12.0, shaper: shaper)
            XCTAssertEqual(cache.stats.misses, misses)
            XCTAssertEqual(cache.stats.hits, hits + 2)
        }
    }

    // core/crates/text/src/layout.rs::prop_tests::cache_never_exceeds_capacity
    func testCacheNeverExceedsCapacity() throws {
        let harness = PropertyHarness(seed: 0xA04, runs: 128)
        try harness.check({ rng -> [String] in
            let count = rng.nextInt(upperBound: 40)
            var lines: [String] = []
            lines.reserveCapacity(count)
            for _ in 0..<count {
                lines.append(self.tokenLine(&rng))
            }
            return lines
        }) { lines in
            let shaper = MonospaceShaper()
            let cache = LayoutCache(capacity: 4)
            for line in lines {
                cache.layout(line, font: self.mono(), size: 12.0, shaper: shaper)
                XCTAssertLessThanOrEqual(cache.len, 4)
            }
        }
    }
}
