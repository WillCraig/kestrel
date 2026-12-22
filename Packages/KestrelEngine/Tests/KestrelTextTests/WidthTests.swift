import KestrelTestSupport
import XCTest

@testable import KestrelText

final class WidthTests: XCTestCase {
    // core/crates/text/src/width.rs::ascii_and_tabs
    func testAsciiAndTabs() {
        XCTAssertEqual(displayColumns("abc", 4), 3)
        XCTAssertEqual(displayColumns("", 4), 0)
        XCTAssertEqual(displayColumns("\tx", 4), 5)
        XCTAssertEqual(displayColumns("ab\tx", 4), 5)
        XCTAssertEqual(displayColumns("abcd\tx", 4), 9)
        XCTAssertEqual(displayColumns("a\tb\tc", 4), 9)
        // tab_width 0 behaves as 1 (original placeholder semantics).
        XCTAssertEqual(displayColumns("\tx", 0), 2)
        XCTAssertEqual(displayColumns("\tx", 1), 2)
    }

    // core/crates/text/src/width.rs::cjk_is_wide
    func testCjkIsWide() {
        XCTAssertEqual(displayColumns("中文", 4), 4)
        XCTAssertEqual(displayColumns("a中b", 4), 4)
        XCTAssertEqual(graphemeWidth("中"), 2)
        XCTAssertEqual(graphemeWidth("가"), 2)
        XCTAssertEqual(graphemeWidth("가"), 2)
    }

    // core/crates/text/src/width.rs::combining_marks_are_zero_width
    func testCombiningMarksAreZeroWidth() {
        XCTAssertEqual(displayColumns("e\u{301}", 4), 1)
        XCTAssertEqual(displayColumns("\u{e9}", 4), 1)
        XCTAssertEqual(displayColumns("a\u{20dd}", 4), 1)
        XCTAssertEqual(displayColumns("\u{301}", 4), 0)
        XCTAssertEqual(graphemeWidth("\u{301}"), 0)
        XCTAssertEqual(displayColumns("ب\u{064b}", 4), 1)
    }

    // core/crates/text/src/width.rs::emoji_sequences_are_one_wide_glyph
    func testEmojiSequencesAreOneWideGlyph() {
        XCTAssertEqual(displayColumns("👨‍👩‍👧‍👦", 4), 2)
        XCTAssertEqual(displayColumns("👩‍💻", 4), 2)
        XCTAssertEqual(displayColumns("🧑🏽‍💻", 4), 2)
        XCTAssertEqual(displayColumns("👋🏽", 4), 2)
        XCTAssertEqual(displayColumns("🏳️‍🌈", 4), 2)
        XCTAssertEqual(displayColumns("👁️‍🗨️", 4), 2)
        XCTAssertEqual(displayColumns("👍", 4), 2)
        XCTAssertEqual(graphemeWidth("👨‍👩‍👧‍👦"), 2)
    }

    // core/crates/text/src/width.rs::flags_and_presentation_sequences
    func testFlagsAndPresentationSequences() {
        XCTAssertEqual(displayColumns("🇺🇸", 4), 2)
        XCTAssertEqual(displayColumns("🇺🇸🇨🇦", 4), 4)
        XCTAssertEqual(displayColumns("🇺", 4), 1)
        XCTAssertEqual(displayColumns("❤️", 4), 2)
        XCTAssertEqual(displayColumns("❤", 4), 1)
        XCTAssertEqual(displayColumns("☀️", 4), 2)
        XCTAssertEqual(displayColumns("©️", 4), 2)
        XCTAssertEqual(displayColumns("1️⃣", 4), 2)
        XCTAssertEqual(displayColumns("⌚", 4), 2)
    }

    // core/crates/text/src/width.rs::zero_width_and_control_clusters
    func testZeroWidthAndControlClusters() {
        XCTAssertEqual(displayColumns("a\u{200b}b", 4), 2)
        XCTAssertEqual(displayColumns("a\u{200d}b", 8), 2)
        XCTAssertEqual(displayColumns("a\0b", 4), 2)
        XCTAssertEqual(displayColumns("é\0x", 4), 2)
        XCTAssertEqual(graphemeWidth("\t"), 0)
        XCTAssertEqual(graphemeWidth("\r\n"), 0)
        XCTAssertEqual(graphemeWidth(""), 0)
        XCTAssertEqual(displayColumns("a\r\nb", 4), 2)
    }

    // core/crates/text/src/width.rs::char_offset_to_column_snaps_to_grapheme_start
    func testCharOffsetToColumnSnapsToGraphemeStart() {
        // "a中b": chars 0,1,2; columns 0,1,3.
        XCTAssertEqual(charOffsetToColumn("a中b", 0, 4), 0)
        XCTAssertEqual(charOffsetToColumn("a中b", 1, 4), 1)
        XCTAssertEqual(charOffsetToColumn("a中b", 2, 4), 3)
        XCTAssertEqual(charOffsetToColumn("a中b", 3, 4), 4)
        XCTAssertEqual(charOffsetToColumn("a中b", 99, 4), 4)
        // Inside a combining sequence.
        XCTAssertEqual(charOffsetToColumn("e\u{301}x", 1, 4), 0)
        XCTAssertEqual(charOffsetToColumn("e\u{301}x", 2, 4), 1)
        // Inside a ZWJ emoji: 7 chars, one grapheme, width 2.
        XCTAssertEqual(charOffsetToColumn("👨‍👩‍👧‍👦x", 1, 4), 0)
        XCTAssertEqual(charOffsetToColumn("👨‍👩‍👧‍👦x", 7, 4), 2)
        XCTAssertEqual(charOffsetToColumn("👨‍👩‍👧‍👦x", 8, 4), 3)
        // Tabs: "a\tb" -> a@0, tab@1, b@4.
        XCTAssertEqual(charOffsetToColumn("a\tb", 1, 4), 1)
        XCTAssertEqual(charOffsetToColumn("a\tb", 2, 4), 4)
        XCTAssertEqual(charOffsetToColumn("a\tb", 3, 4), 5)
        XCTAssertEqual(charOffsetToColumn("", 0, 4), 0)
        XCTAssertEqual(charOffsetToColumn("", 5, 4), 0)
    }

    // core/crates/text/src/width.rs::column_to_char_offset_snaps_left
    func testColumnToCharOffsetSnapsLeft() {
        XCTAssertEqual(columnToCharOffset("a中b", 0, 4), 0)
        XCTAssertEqual(columnToCharOffset("a中b", 1, 4), 1)
        XCTAssertEqual(columnToCharOffset("a中b", 2, 4), 1)
        XCTAssertEqual(columnToCharOffset("a中b", 3, 4), 2)
        XCTAssertEqual(columnToCharOffset("a中b", 4, 4), 3)
        XCTAssertEqual(columnToCharOffset("a中b", 99, 4), 3)
        // Inside a tab expansion snaps to the tab.
        XCTAssertEqual(columnToCharOffset("a\tb", 1, 4), 1)
        XCTAssertEqual(columnToCharOffset("a\tb", 2, 4), 1)
        XCTAssertEqual(columnToCharOffset("a\tb", 3, 4), 1)
        XCTAssertEqual(columnToCharOffset("a\tb", 4, 4), 2)
        // Inside a wide emoji snaps to the grapheme start (char 0).
        XCTAssertEqual(columnToCharOffset("👨‍👩‍👧‍👦x", 1, 4), 0)
        XCTAssertEqual(columnToCharOffset("👨‍👩‍👧‍👦x", 2, 4), 7)
        XCTAssertEqual(columnToCharOffset("", 3, 4), 0)
    }

    // core/crates/text/src/width.rs::zero_width_graphemes_are_skipped_by_column_lookup
    func testZeroWidthGraphemesAreSkippedByColumnLookup() {
        // "a\u{200b}b": ZWSP is char 1 at column 1, sharing it with 'b'.
        XCTAssertEqual(charOffsetToColumn("a\u{200b}b", 1, 4), 1)
        XCTAssertEqual(charOffsetToColumn("a\u{200b}b", 2, 4), 1)
        XCTAssertEqual(columnToCharOffset("a\u{200b}b", 1, 4), 2)
        // CRLF cluster (chars 1..3) is zero-width.
        XCTAssertEqual(charOffsetToColumn("a\r\nb", 2, 4), 1)
        XCTAssertEqual(columnToCharOffset("a\r\nb", 1, 4), 3)
        // Trailing zero-width grapheme: end column maps to char count.
        XCTAssertEqual(columnToCharOffset("ab\u{200b}", 2, 4), 3)
    }

    // core/crates/text/src/width.rs::byte_offset_mapping
    func testByteOffsetMapping() {
        // "a中b": bytes a=0, 中=1..4, b=4.
        XCTAssertEqual(byteOffsetToColumn("a中b", 0, 4), 0)
        XCTAssertEqual(byteOffsetToColumn("a中b", 1, 4), 1)
        XCTAssertEqual(byteOffsetToColumn("a中b", 2, 4), 1)
        XCTAssertEqual(byteOffsetToColumn("a中b", 3, 4), 1)
        XCTAssertEqual(byteOffsetToColumn("a中b", 4, 4), 3)
        XCTAssertEqual(byteOffsetToColumn("a中b", 5, 4), 4)
        XCTAssertEqual(byteOffsetToColumn("a中b", 99, 4), 4)
        XCTAssertEqual(columnToByteOffset("a中b", 0, 4), 0)
        XCTAssertEqual(columnToByteOffset("a中b", 2, 4), 1)
        XCTAssertEqual(columnToByteOffset("a中b", 3, 4), 4)
        XCTAssertEqual(columnToByteOffset("a中b", 4, 4), 5)
        XCTAssertEqual(columnToByteOffset("a中b", 99, 4), 5)
        // Tab: "a\tb" columns: a@0, tab@1..4, b@4.
        XCTAssertEqual(columnToByteOffset("a\tb", 2, 4), 1)
        XCTAssertEqual(byteOffsetToColumn("a\tb", 2, 4), 4)
    }

    // core/crates/text/src/width.rs::grapheme_boundary_round_trip_on_mixed_line
    func testGraphemeBoundaryRoundTripOnMixedLine() {
        let line = "a\t中e\u{301}👨‍👩‍👧‍👦🇺🇸b"
        let tab = 4
        var col = 0
        var ch = 0
        for grapheme in splitGraphemes(line) {
            XCTAssertEqual(charOffsetToColumn(line, ch, tab), col, "char \(ch)")
            if graphemeWidth(grapheme.text) > 0 || grapheme.text == "\t" {
                XCTAssertEqual(columnToCharOffset(line, col, tab), ch, "col \(col)")
            }
            col += clusterWidth(grapheme.text, column: col, tabWidth: tab)
            ch += grapheme.scalarCount
        }
        XCTAssertEqual(col, displayColumns(line, tab))
        XCTAssertEqual(columnToCharOffset(line, col, tab), ch)
        XCTAssertEqual(charOffsetToColumn(line, ch, tab), col)
    }

    // core/crates/text/src/width.rs::ascii_fast_path_matches_grapheme_semantics_on_tricky_line
    func testAsciiFastPathMatchesGraphemeSemanticsOnTrickyLine() {
        // "a \t b \r\n c \x07 d": clusters a(1) tab(1->4) b(4->5)
        // CRLF(0) c(5->6) BEL(0) d(6->7). Char indices: a0 tab1 b2
        // \r3 \n4 c5 BEL6 d7.
        let line = "a\tb\r\nc\u{7}d"
        let expectedAtChar = [0, 1, 4, 5, 5, 5, 6, 6, 7]
        for (ch, col) in expectedAtChar.enumerated() {
            XCTAssertEqual(charOffsetToColumn(line, ch, 4), col, "char \(ch)")
            XCTAssertEqual(byteOffsetToColumn(line, ch, 4), col, "byte \(ch)")
        }
        let expectedAtCol = [0, 1, 1, 1, 2, 5, 7, 8]
        for (col, ch) in expectedAtCol.enumerated() {
            XCTAssertEqual(columnToCharOffset(line, col, 4), ch, "col \(col)")
            XCTAssertEqual(columnToByteOffset(line, col, 4), ch, "col \(col)")
        }
        XCTAssertEqual(displayColumns(line, 4), 7)
    }

    // core/crates/text/src/width.rs::huge_tab_width_saturates_instead_of_overflowing
    func testHugeTabWidthSaturatesInsteadOfOverflowing() {
        XCTAssertEqual(displayColumns("\tx", Int.max), Int.max)
        XCTAssertEqual(charOffsetToColumn("\tx", 2, Int.max), Int.max)
        XCTAssertEqual(columnToCharOffset("\tx", 3, Int.max), 0)
    }

    // core/crates/text/src/width.rs::char_grapheme_width_matches_grapheme_width_for_boundary_scalars
    func testCharGraphemeWidthMatchesGraphemeWidthForBoundaryScalars() {
        let zeroes: [Unicode.Scalar] = [
            Unicode.Scalar(0)!, Unicode.Scalar(0x09)!, Unicode.Scalar(0x7f)!,
            Unicode.Scalar(0x85)!, Unicode.Scalar(0x300)!, Unicode.Scalar(0x200d)!,
            Unicode.Scalar(0x202e)!, Unicode.Scalar(0x2060)!, Unicode.Scalar(0xfe0f)!,
            Unicode.Scalar(0xad)!,
        ]
        for ch in zeroes {
            XCTAssertEqual(charGraphemeWidth(ch), 0, "\(ch)")
            XCTAssertEqual(charGraphemeWidth(ch), graphemeWidth(String(ch)), "\(ch)")
        }
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0x20)!), 1)
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0xfffd)!), 1)
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0x1f1fa)!), 1)  // lone regional indicator
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0x4e2d)!), 2)
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0x1f44d)!), 2)
        let nonzero: [Unicode.Scalar] = [
            Unicode.Scalar(0x61)!, Unicode.Scalar(0x20)!, Unicode.Scalar(0xfffd)!,
            Unicode.Scalar(0x4e2d)!, Unicode.Scalar(0x1f44d)!, Unicode.Scalar(0x1f3fd)!,
        ]
        for ch in nonzero {
            XCTAssertEqual(charGraphemeWidth(ch), graphemeWidth(String(ch)), "\(ch)")
        }
    }

    // core/crates/text/src/width.rs::tab_width_zero_behaves_as_one_in_every_mapping
    func testTabWidthZeroBehavesAsOneInEveryMapping() {
        for line in ["\tx", "a\tb"] {
            for off in 0...line.unicodeScalars.count {
                XCTAssertEqual(
                    charOffsetToColumn(line, off, 0),
                    charOffsetToColumn(line, off, 1),
                    "char \(off) in \(line)"
                )
            }
            for off in 0...line.utf8.count {
                XCTAssertEqual(
                    byteOffsetToColumn(line, off, 0),
                    byteOffsetToColumn(line, off, 1),
                    "byte \(off) in \(line)"
                )
            }
            for col in 0...displayColumns(line, 1) {
                XCTAssertEqual(
                    columnToCharOffset(line, col, 0),
                    columnToCharOffset(line, col, 1)
                )
                XCTAssertEqual(
                    columnToByteOffset(line, col, 0),
                    columnToByteOffset(line, col, 1)
                )
            }
            XCTAssertEqual(displayColumns(line, 0), displayColumns(line, 1))
        }
        XCTAssertEqual(byteOffsetToColumn("", 99, 4), 0)
        XCTAssertEqual(columnToByteOffset("", 99, 4), 0)
    }

    // core/crates/text/src/width.rs::huge_tab_width_saturates_across_tabs_and_column_lookups
    func testHugeTabWidthSaturatesAcrossTabsAndColumnLookups() {
        XCTAssertEqual(displayColumns("\t\t", Int.max), Int.max)
        XCTAssertEqual(charOffsetToColumn("\t\t", 2, Int.max), Int.max)
        XCTAssertEqual(byteOffsetToColumn("\t\t", 2, Int.max), Int.max)
        XCTAssertEqual(columnToCharOffset("\tx", Int.max, 4), 2)
        XCTAssertEqual(columnToByteOffset("\tx", Int.max, 4), 2)
    }

    // core/crates/text/src/width.rs::char_grapheme_width_of_controls_and_scalars
    func testCharGraphemeWidthOfControlsAndScalars() {
        let controls: [Unicode.Scalar] = [
            Unicode.Scalar(0x09)!, Unicode.Scalar(0x0a)!, Unicode.Scalar(0x0d)!,
            Unicode.Scalar(0)!, Unicode.Scalar(0x7f)!, Unicode.Scalar(0x85)!,
            Unicode.Scalar(0x301)!, Unicode.Scalar(0x200b)!, Unicode.Scalar(0x200d)!,
            Unicode.Scalar(0xfe0f)!,
        ]
        for ch in controls {
            XCTAssertEqual(charGraphemeWidth(ch), 0, "\(ch)")
        }
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0x1f1fa)!), 1, "lone regional indicator")
        XCTAssertEqual(charGraphemeWidth(Unicode.Scalar(0x1f3fd)!), 2, "lone skin-tone modifier")
        XCTAssertEqual(graphemeWidth("\0\u{1}\u{7f}"), 0)
        XCTAssertEqual(graphemeWidth("\u{85}"), 0)
    }

    // core/crates/text/src/width.rs::empty_and_zero_width_only_lines_map_both_ways
    func testEmptyAndZeroWidthOnlyLinesMapBothWays() {
        for line in ["", "\r\n", "\u{200b}", "\u{301}"] {
            let chars = line.unicodeScalars.count
            XCTAssertEqual(displayColumns(line, 4), 0, "\(line)")
            XCTAssertEqual(charOffsetToColumn(line, chars, 4), 0, "\(line)")
            XCTAssertEqual(byteOffsetToColumn(line, line.utf8.count, 4), 0, "\(line)")
            // Column 0 skips zero-width graphemes, landing at the end.
            XCTAssertEqual(columnToCharOffset(line, 0, 4), chars, "\(line)")
            XCTAssertEqual(columnToByteOffset(line, 0, 4), line.utf8.count, "\(line)")
        }
        XCTAssertEqual(displayColumns("\r\n", 4), 0)
        XCTAssertEqual(columnToCharOffset("\r\n", 0, 4), 2)
    }

    // core/crates/text/src/width.rs::leading_zero_width_grapheme_is_skipped_by_column_lookups
    func testLeadingZeroWidthGraphemeIsSkippedByColumnLookups() {
        let line = "\u{200b}a"
        XCTAssertEqual(charOffsetToColumn(line, 0, 4), 0)
        XCTAssertEqual(charOffsetToColumn(line, 1, 4), 0)
        XCTAssertEqual(byteOffsetToColumn(line, 0, 4), 0)
        XCTAssertEqual(byteOffsetToColumn(line, 3, 4), 0)
        XCTAssertEqual(columnToCharOffset(line, 0, 4), 1)
        XCTAssertEqual(columnToByteOffset(line, 0, 4), 3)
    }

    // core/crates/text/src/width.rs::tab_after_wide_grapheme_pads_from_wide_column
    func testTabAfterWideGraphemePadsFromWideColumn() {
        let line = "中\tb"
        XCTAssertEqual(displayColumns(line, 4), 5)
        XCTAssertEqual(charOffsetToColumn(line, 1, 4), 2)
        XCTAssertEqual(charOffsetToColumn(line, 2, 4), 4)
        XCTAssertEqual(columnToCharOffset(line, 1, 4), 0, "inside 中 snaps left")
        XCTAssertEqual(columnToCharOffset(line, 3, 4), 1, "inside tab snaps to tab")
        XCTAssertEqual(columnToCharOffset(line, 4, 4), 2)
        XCTAssertEqual(columnToByteOffset(line, 3, 4), 3)
        XCTAssertEqual(byteOffsetToColumn(line, 3, 4), 2)
        XCTAssertEqual(byteOffsetToColumn(line, 4, 4), 4)
    }

    // core/crates/text/src/width.rs::non_ascii_crlf_and_del_mappings
    func testNonAsciiCrlfAndDelMappings() {
        let line = "é\r\nx"
        XCTAssertEqual(displayColumns(line, 4), 2)
        XCTAssertEqual(charOffsetToColumn(line, 1, 4), 1)
        XCTAssertEqual(charOffsetToColumn(line, 2, 4), 1, "inside CRLF")
        XCTAssertEqual(charOffsetToColumn(line, 3, 4), 1)
        XCTAssertEqual(byteOffsetToColumn(line, 2, 4), 1)
        XCTAssertEqual(byteOffsetToColumn(line, 3, 4), 1, "the LF byte of CRLF")
        XCTAssertEqual(byteOffsetToColumn(line, 4, 4), 1)
        XCTAssertEqual(columnToCharOffset(line, 1, 4), 3, "column lookup skips CRLF")
        XCTAssertEqual(columnToByteOffset(line, 1, 4), 4)
        // DEL in a non-ASCII line is zero width, on both code paths.
        let lineWithDel = "é\u{7f}b"
        XCTAssertEqual(displayColumns(lineWithDel, 4), 2)
        XCTAssertEqual(charOffsetToColumn(lineWithDel, 1, 4), 1)
        XCTAssertEqual(charOffsetToColumn(lineWithDel, 2, 4), 1)
        XCTAssertEqual(columnToCharOffset(lineWithDel, 1, 4), 2)
    }

    // -- property tests (core/crates/text/src/width.rs::props) --

    private static let tokens: [String] = [
        "a", " ", "let ", "中", "文", "e\u{301}", "\u{e9}", "\t", "👍", "👨‍👩‍👧‍👦", "🇺🇸",
        "👋🏽", "❤️", "\u{200b}", "1️⃣", "\r\n", "\0",
    ]

    private func lineString(_ rng: inout SplitMix64) -> String {
        let count = rng.nextInt(upperBound: 16)
        var out = ""
        for _ in 0..<count {
            out += WidthTests.tokens[rng.nextInt(upperBound: WidthTests.tokens.count)]
        }
        return out
    }

    private func lineAndTab(_ rng: inout SplitMix64) -> (String, Int) {
        let line = lineString(&rng)
        let tab = 1 + rng.nextInt(upperBound: 8)
        return (line, tab)
    }

    // core/crates/text/src/width.rs::props::end_of_line_maps_both_ways
    func testEndOfLineMapsBothWays() throws {
        let harness = PropertyHarness(seed: 0xE01, runs: 256)
        try harness.check({ rng in self.lineAndTab(&rng) }) { pair in
            let (line, tab) = pair
            let width = displayColumns(line, tab)
            XCTAssertEqual(charOffsetToColumn(line, Int.max, tab), width)
            XCTAssertEqual(columnToCharOffset(line, width, tab), line.unicodeScalars.count)
            XCTAssertEqual(byteOffsetToColumn(line, Int.max, tab), width)
            XCTAssertEqual(columnToByteOffset(line, width, tab), line.utf8.count)
        }
    }

    // core/crates/text/src/width.rs::props::char_to_column_is_monotonic
    func testCharToColumnIsMonotonic() throws {
        let harness = PropertyHarness(seed: 0xE02, runs: 256)
        try harness.check({ rng in self.lineAndTab(&rng) }) { pair in
            let (line, tab) = pair
            let n = line.unicodeScalars.count
            let cols = (0...n).map { charOffsetToColumn(line, $0, tab) }
            for i in 0..<(cols.count - 1) {
                XCTAssertLessThanOrEqual(cols[i], cols[i + 1])
            }
            XCTAssertEqual(cols.last ?? 0, displayColumns(line, tab))
        }
    }

    // core/crates/text/src/width.rs::props::column_to_char_is_monotonic_and_floors
    func testColumnToCharIsMonotonicAndFloors() throws {
        let harness = PropertyHarness(seed: 0xE03, runs: 256)
        try harness.check({ rng in self.lineAndTab(&rng) }) { pair in
            let (line, tab) = pair
            let total = displayColumns(line, tab)
            let chars = (0...(total + 2)).map { columnToCharOffset(line, $0, tab) }
            for i in 0..<(chars.count - 1) {
                XCTAssertLessThanOrEqual(chars[i], chars[i + 1])
            }
            for (col, ch) in chars.enumerated() {
                XCTAssertLessThanOrEqual(charOffsetToColumn(line, ch, tab), col)
            }
        }
    }

    // core/crates/text/src/width.rs::props::grapheme_boundaries_round_trip
    func testGraphemeBoundariesRoundTrip() throws {
        let harness = PropertyHarness(seed: 0xE04, runs: 256)
        try harness.check({ rng in self.lineAndTab(&rng) }) { pair in
            let (line, tab) = pair
            var col = 0
            var ch = 0
            for grapheme in splitGraphemes(line) {
                let w = clusterWidth(grapheme.text, column: col, tabWidth: tab)
                if w > 0 {
                    XCTAssertEqual(charOffsetToColumn(line, ch, tab), col)
                    XCTAssertEqual(columnToCharOffset(line, col, tab), ch)
                    XCTAssertEqual(byteOffsetToColumn(line, grapheme.byteStart, tab), col)
                    XCTAssertEqual(columnToByteOffset(line, col, tab), grapheme.byteStart)
                }
                col = saturatingAdd(col, w)
                ch += grapheme.scalarCount
            }
        }
    }

    // core/crates/text/src/width.rs::props::byte_view_floors_to_grapheme_start
    func testByteViewFloorsToGraphemeStart() throws {
        let harness = PropertyHarness(seed: 0xE05, runs: 256)
        try harness.check({ rng in self.lineAndTab(&rng) }) { pair in
            let (line, tab) = pair
            let totalCols = displayColumns(line, tab)
            let bytes = Array(line.utf8)
            for col in 0...totalCols {
                let byte = columnToByteOffset(line, col, tab)
                XCTAssertLessThanOrEqual(byte, bytes.count)
                if byte < bytes.count {
                    XCTAssertNotEqual(bytes[byte] & 0xC0, 0x80, "not a scalar boundary at \(byte)")
                }
                let floored = byteOffsetToColumn(line, byte, tab)
                XCTAssertLessThanOrEqual(floored, col)
                XCTAssertEqual(columnToByteOffset(line, floored, tab), byte)
            }
        }
    }
}
