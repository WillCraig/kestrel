import KestrelTestSupport
import XCTest

@testable import KestrelText

final class WrapTests: XCTestCase {
    private func cols(_ width: Double) -> WrapConfig {
        WrapConfig(width: width, provider: ColumnWidth(tabWidth: 4))
    }

    private func ranges(_ map: WrapMap, _ line: Int) -> [Range<Int>] {
        map.segmentsForLine(line)!.map { $0.byteRange }
    }

    private func widths(_ map: WrapMap, _ line: Int) -> [Double] {
        map.segmentsForLine(line)!.map { $0.width }
    }

    private func substring(_ line: String, _ range: Range<Int>) -> String {
        let bytes = Array(line.utf8)
        return String(decoding: bytes[range], as: UTF8.self)
    }

    private func assertInvariants(
        _ map: WrapMap,
        _ lines: [String],
        _ widthBounded: Bool,
        file: StaticString = #filePath,
        line sourceLine: UInt = #line
    ) {
        XCTAssertEqual(map.lineCount, lines.count, file: file, line: sourceLine)
        let maxWidth = map.config.effectiveWidth()
        var expectedRow = 0
        for (li, line) in lines.enumerated() {
            let stripped = stripLineEnding(line)
            guard let segs = map.segmentsForLine(li) else {
                XCTFail("line \(li) missing", file: file, line: sourceLine)
                continue
            }
            XCTAssertFalse(segs.isEmpty, "line \(li) has no segments", file: file, line: sourceLine)
            XCTAssertEqual(segs.first!.byteRange.lowerBound, 0, file: file, line: sourceLine)
            XCTAssertEqual(
                segs.last!.byteRange.upperBound, stripped.utf8.count, file: file, line: sourceLine)
            XCTAssertEqual(segs.first!.indentWidth, 0.0, file: file, line: sourceLine)
            if segs.count > 1 {
                for idx in 0..<(segs.count - 1) {
                    XCTAssertEqual(
                        segs[segs.startIndex + idx].byteRange.upperBound,
                        segs[segs.startIndex + idx + 1].byteRange.lowerBound,
                        "segments of line \(li) must be contiguous",
                        file: file,
                        line: sourceLine
                    )
                }
            }
            let clusters = splitGraphemes(stripped)
            let boundaries = clusters.map(\.byteStart) + [stripped.utf8.count]
            for s in segs {
                XCTAssertGreaterThanOrEqual(s.width, s.indentWidth, file: file, line: sourceLine)
                XCTAssertTrue(
                    boundaries.contains(s.byteRange.lowerBound)
                        && boundaries.contains(s.byteRange.upperBound),
                    "segment \(s.byteRange) of line \(li) \(stripped) splits a grapheme cluster",
                    file: file,
                    line: sourceLine
                )
                if widthBounded && maxWidth.isFinite && s.width > maxWidth + 1e-9 {
                    let segClusters = clusters.filter { s.byteRange.contains($0.byteStart) }
                    let lastNonSep = segClusters.last { !isSeparatorCluster($0.text) }
                    let renderedEnd = lastNonSep?.byteEnd ?? s.byteRange.upperBound
                    let renderedCount = segClusters.filter { $0.byteStart < renderedEnd }.count
                    XCTAssertEqual(
                        renderedCount, 1,
                        "segment width \(s.width) exceeds wrap width \(maxWidth)",
                        file: file,
                        line: sourceLine
                    )
                }
            }
            XCTAssertEqual(
                map.rowRangeForLine(li),
                expectedRow..<(expectedRow + segs.count),
                file: file,
                line: sourceLine
            )
            for row in expectedRow..<(expectedRow + segs.count) {
                XCTAssertEqual(map.lineForRow(row), li, file: file, line: sourceLine)
                XCTAssertEqual(
                    map.segment(row),
                    segs[segs.startIndex + (row - expectedRow)],
                    file: file,
                    line: sourceLine
                )
            }
            for offset in 0...stripped.utf8.count {
                guard let located = map.locate(line: li, byteOffset: offset) else {
                    XCTFail("locate(\(li), \(offset)) returned nil", file: file, line: sourceLine)
                    continue
                }
                guard let seg = map.segment(located.row) else {
                    XCTFail("segment(\(located.row)) nil", file: file, line: sourceLine)
                    continue
                }
                XCTAssertEqual(
                    seg.byteRange.lowerBound + located.within, offset, file: file, line: sourceLine)
                XCTAssertLessThanOrEqual(located.within, seg.byteLen, file: file, line: sourceLine)
                if offset < stripped.utf8.count {
                    XCTAssertTrue(
                        seg.byteRange.contains(offset), file: file, line: sourceLine)
                }
            }
            XCTAssertNil(
                map.locate(line: li, byteOffset: stripped.utf8.count + 1),
                file: file,
                line: sourceLine
            )
            expectedRow += segs.count
        }
        XCTAssertEqual(map.rowCount, expectedRow, file: file, line: sourceLine)
        XCTAssertNil(map.lineForRow(expectedRow), file: file, line: sourceLine)
        XCTAssertNil(map.segment(expectedRow), file: file, line: sourceLine)
        XCTAssertNil(map.rowRangeForLine(lines.count), file: file, line: sourceLine)
    }

    private func assertMapsEqual(
        _ a: WrapMap,
        _ b: WrapMap,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(a.lineCount, b.lineCount, file: file, line: line)
        XCTAssertEqual(a.rowCount, b.rowCount, file: file, line: line)
        for row in 0..<a.rowCount {
            XCTAssertEqual(a.segment(row), b.segment(row), "row \(row)", file: file, line: line)
        }
        for lineIdx in 0..<a.lineCount {
            XCTAssertEqual(
                a.rowRangeForLine(lineIdx), b.rowRangeForLine(lineIdx), file: file, line: line)
            XCTAssertEqual(
                a.lineByteLen(lineIdx), b.lineByteLen(lineIdx), file: file, line: line)
        }
        for row in 0..<a.rowCount {
            XCTAssertEqual(a.lineForRow(row), b.lineForRow(row), file: file, line: line)
        }
    }

    // core/crates/text/src/wrap.rs::short_and_empty_lines_do_not_wrap
    func testShortAndEmptyLinesDoNotWrap() {
        let map = WrapMap(config: cols(80.0), lines: ["hello", "", "  "])
        XCTAssertEqual(map.rowCount, 3)
        XCTAssertEqual(ranges(map, 0), [0..<5])
        XCTAssertEqual(ranges(map, 1), [0..<0])
        XCTAssertEqual(widths(map, 1), [0.0])
        XCTAssertEqual(widths(map, 2), [2.0])
        assertInvariants(map, ["hello", "", "  "], true)
    }

    // core/crates/text/src/wrap.rs::wraps_at_word_boundaries
    func testWrapsAtWordBoundaries() {
        let map = WrapMap(config: cols(7.0), lines: ["aaa bbb ccc"])
        XCTAssertEqual(ranges(map, 0), [0..<8, 8..<11])
        XCTAssertEqual(widths(map, 0), [7.0, 3.0])
        XCTAssertEqual(substring("aaa bbb ccc", ranges(map, 0)[0]), "aaa bbb ")
        assertInvariants(map, ["aaa bbb ccc"], true)
    }

    // core/crates/text/src/wrap.rs::exact_fit_stays_on_one_row
    func testExactFitStaysOnOneRow() {
        let map = WrapMap(config: cols(7.0), lines: ["aaa bbb", "aaaaaaa"])
        XCTAssertEqual(map.rowCountForLine(0), 1)
        XCTAssertEqual(map.rowCountForLine(1), 1)
    }

    // core/crates/text/src/wrap.rs::long_word_hard_breaks
    func testLongWordHardBreaks() {
        let segs = wrapLine("abcdefgh", cols(3.0))
        XCTAssertEqual(segs.map(\.byteRange), [0..<3, 3..<6, 6..<8])
        XCTAssertEqual(segs.map(\.width), [3.0, 3.0, 2.0])
    }

    // core/crates/text/src/wrap.rs::word_too_long_for_remaining_space_hard_breaks_from_row_start
    func testWordTooLongForRemainingSpaceHardBreaksFromRowStart() {
        let map = WrapMap(config: cols(4.0), lines: ["bb abcdefgh"])
        XCTAssertEqual(ranges(map, 0), [0..<3, 3..<7, 7..<11])
        assertInvariants(map, ["bb abcdefgh"], true)
    }

    // core/crates/text/src/wrap.rs::continuation_preserves_indent
    func testContinuationPreservesIndent() {
        let line = "    aaaa bbbb cccc"
        let map = WrapMap(config: cols(10.0), lines: [line])
        XCTAssertEqual(ranges(map, 0), [0..<9, 9..<14, 14..<18])
        let segs = map.segmentsForLine(0)!
        XCTAssertEqual(segs.map(\.indentWidth), [0.0, 4.0, 4.0])
        XCTAssertEqual(segs.map(\.width), [8.0, 8.0, 8.0])
        assertInvariants(map, [line], true)
    }

    // core/crates/text/src/wrap.rs::continuation_indent_can_be_disabled
    func testContinuationIndentCanBeDisabled() {
        let config = cols(10.0).withPreserveIndent(false)
        let map = WrapMap(config: config, lines: ["    aaaa bbbb cccc"])
        let segs = map.segmentsForLine(0)!
        XCTAssertTrue(segs.allSatisfy { $0.indentWidth == 0.0 })
    }

    // core/crates/text/src/wrap.rs::tab_indent_and_midline_tab_count_as_stops
    func testTabIndentAndMidlineTabCountAsStops() {
        let map = WrapMap(config: cols(8.0), lines: ["\taaaa bbbb"])
        XCTAssertEqual(ranges(map, 0), [0..<6, 6..<10])
        XCTAssertEqual(widths(map, 0), [8.0, 8.0])
        XCTAssertEqual(map.segmentsForLine(0)![1].indentWidth, 4.0)
        assertInvariants(map, ["\taaaa bbbb"], true)

        let map2 = WrapMap(config: cols(5.0), lines: ["a\tb c"])
        XCTAssertEqual(ranges(map2, 0), [0..<4, 4..<5])
        XCTAssertEqual(widths(map2, 0), [5.0, 1.0])
    }

    // core/crates/text/src/wrap.rs::whitespace_only_line_hard_breaks_without_continuation_indent
    func testWhitespaceOnlyLineHardBreaksWithoutContinuationIndent() {
        let line = String(repeating: " ", count: 10)
        let map = WrapMap(config: cols(4.0), lines: [line])
        XCTAssertEqual(ranges(map, 0), [0..<4, 4..<8, 8..<10])
        XCTAssertTrue(map.segmentsForLine(0)!.allSatisfy { $0.indentWidth == 0.0 })
        assertInvariants(map, [line], true)
    }

    // core/crates/text/src/wrap.rs::indent_wider_than_width_falls_back_to_zero_continuation
    func testIndentWiderThanWidthFallsBackToZeroContinuation() {
        let line = "        aaaa bbbb"
        let map = WrapMap(config: cols(6.0), lines: [line])
        let segs = map.segmentsForLine(0)!
        XCTAssertTrue(segs.dropFirst().allSatisfy { $0.indentWidth == 0.0 })
        assertInvariants(map, [line], true)
    }

    // core/crates/text/src/wrap.rs::unbounded_or_invalid_width_never_wraps
    func testUnboundedOrInvalidWidthNeverWraps() {
        for width in [Double.infinity, 0.0, -3.0, Double.nan] {
            let segs = wrapLine("aaa bbb ccc ddd", cols(width))
            XCTAssertEqual(segs.count, 1, "width \(width)")
            XCTAssertEqual(segs[0].width, 15.0)
        }
    }

    // core/crates/text/src/wrap.rs::locate_maps_boundary_and_end_offsets
    func testLocateMapsBoundaryAndEndOffsets() {
        let map = WrapMap(config: cols(7.0), lines: ["aaa bbb ccc"])
        XCTAssertEqual(map.locate(line: 0, byteOffset: 0)?.row, 0)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 0)?.within, 0)
        // The dropped separator (byte 7) belongs to row 0; byte 8 (the
        // next word) starts row 1.
        XCTAssertEqual(map.locate(line: 0, byteOffset: 7)?.row, 0)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 7)?.within, 7)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 8)?.row, 1)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 8)?.within, 0)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 11)?.row, 1)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 11)?.within, 3)
        XCTAssertNil(map.locate(line: 0, byteOffset: 12))
        XCTAssertNil(map.locate(line: 9, byteOffset: 0))
    }

    // core/crates/text/src/wrap.rs::edit_to_one_line_shifts_following_rows
    func testEditToLineShiftsFollowingRows() {
        var map = WrapMap(config: cols(7.0), lines: ["aaa bbb ccc", "dd"])
        XCTAssertEqual(map.lineForRow(2), 1)
        // Shortening line 0 to one row pulls line 1 up.
        map.applyEdit(firstLine: 0, removedLines: 1, newLines: ["aaa"])
        XCTAssertEqual(map.rowCount, 2)
        XCTAssertEqual(map.lineForRow(1), 1)
        XCTAssertEqual(map.rowRangeForLine(1), 1..<2)
        // Lengthening it again pushes line 1 back down, segments intact.
        map.applyEdit(firstLine: 0, removedLines: 1, newLines: ["aaa bbb ccc"])
        XCTAssertEqual(map.rowCount, 3)
        XCTAssertEqual(map.rowRangeForLine(1), 2..<3)
        XCTAssertEqual(ranges(map, 1), [0..<2])
        assertInvariants(map, ["aaa bbb ccc", "dd"], true)
    }

    // core/crates/text/src/wrap.rs::edit_merging_and_splitting_lines_rewraps_neighbours
    func testEditMergingAndSplittingLinesRewrapsNeighbours() {
        var lines = ["aaa bbb", "ccc ddd", "ee"]
        var map = WrapMap(config: cols(7.0), lines: lines)
        XCTAssertEqual(map.rowCount, 3)
        map.applyEdit(firstLine: 0, removedLines: 2, newLines: ["aaa bbbccc ddd"])
        lines.replaceSubrange(0..<2, with: ["aaa bbbccc ddd"])
        XCTAssertEqual(map.rowCount, 4)
        XCTAssertEqual(ranges(map, 0), [0..<4, 4..<11, 11..<14])
        XCTAssertEqual(map.lineForRow(3), 1)
        XCTAssertEqual(ranges(map, 1), [0..<2])
        assertMapsEqual(map, WrapMap(config: cols(7.0), lines: lines))

        // Splitting line 0 at the space gives two one-line neighbours.
        map.applyEdit(firstLine: 0, removedLines: 1, newLines: ["aaa", "bbbccc ddd"])
        XCTAssertEqual(map.rowCountForLine(0), 1)
        XCTAssertEqual(map.rowCountForLine(1), 2)
        XCTAssertEqual(map.lineForRow(3), 2)
    }

    // core/crates/text/src/wrap.rs::edit_insert_delete_append_and_clear
    func testEditInsertDeleteAppendAndClear() {
        var map = WrapMap(config: cols(7.0), lines: ["one", "two"])
        map.applyEdit(firstLine: 1, removedLines: 0, newLines: ["inserted line here"])
        XCTAssertEqual(map.lineCount, 3)
        XCTAssertEqual(map.lineForRow(map.rowCount - 1), 2)
        map.applyEdit(firstLine: 0, removedLines: 1, newLines: [])
        XCTAssertEqual(map.lineCount, 2)
        map.applyEdit(firstLine: 2, removedLines: 0, newLines: ["tail"])
        XCTAssertEqual(map.lineByteLen(2), 4)
        map.applyEdit(firstLine: 0, removedLines: 3, newLines: [])
        XCTAssertEqual(map.lineCount, 0)
        XCTAssertEqual(map.rowCount, 0)
        map.applyEdit(firstLine: 0, removedLines: 0, newLines: ["back"])
        XCTAssertEqual(map.rowCount, 1)
    }

    // core/crates/text/src/wrap.rs::edit_out_of_bounds_panics
    func testEditOutOfBoundsRejects() {
        let map = WrapMap(config: cols(7.0), lines: ["one"])
        let violation = WrapMap.applyEditBoundsViolation(
            firstLine: 1, removedLines: 1, lineCount: map.lineCount)
        XCTAssertNotNil(violation)
        XCTAssertTrue(violation?.contains("out of bounds") == true)
    }

    // core/crates/text/src/wrap.rs::sequential_edits_match_fresh_build
    func testSequentialEditsMatchFreshBuild() {
        var lines = ["aaa bbb ccc", "dd ee", "fffffffff", ""]
        var map = WrapMap(config: cols(5.0), lines: lines)
        let edits: [(Int, Int, [String])] = [
            (1, 1, ["dd ee ff gg"]),
            (0, 0, ["\tnew first line"]),
            (3, 2, ["joined neighbour line"]),
            (0, 1, []),
            (2, 0, ["", "  indented wrapped neighbour words"]),
        ]
        for (first, removed, new) in edits {
            lines.replaceSubrange(first..<(first + removed), with: new)
            map.applyEdit(firstLine: first, removedLines: removed, newLines: new)
            let fresh = WrapMap(config: cols(5.0), lines: lines)
            assertMapsEqual(map, fresh)
            assertInvariants(map, lines, true)
        }
    }

    // core/crates/text/src/wrap.rs::edit_with_same_total_rows_but_new_distribution_matches_fresh_build
    func testEditWithSameTotalRowsButNewDistributionMatchesFreshBuild() {
        let lines = ["aaa bbb", "aaa bbb ccc", "tail line here"]
        var map = WrapMap(config: cols(7.0), lines: lines)
        XCTAssertEqual(map.rowRangeForLine(2), 3..<6)
        let rowsBefore = map.rowCount
        map.applyEdit(firstLine: 0, removedLines: 2, newLines: ["aaa bbb ccc", "aaa bbb"])
        XCTAssertEqual(map.rowCount, rowsBefore)
        XCTAssertEqual(map.rowRangeForLine(2), 3..<6)
        assertMapsEqual(
            map,
            WrapMap(config: cols(7.0), lines: ["aaa bbb ccc", "aaa bbb", "tail line here"])
        )
        assertInvariants(map, ["aaa bbb ccc", "aaa bbb", "tail line here"], true)
    }

    // core/crates/text/src/wrap.rs::resize_and_rebuild_match_fresh_build
    func testResizeAndRebuildMatchFreshBuild() {
        let lines = ["aaa bbb ccc", "    dddd eeee ffff"]
        var map = WrapMap(config: cols(20.0), lines: lines)
        XCTAssertEqual(map.rowCount, 2)
        map.resize(7.0, lines: lines)
        assertMapsEqual(map, WrapMap(config: cols(7.0), lines: lines))
        map.rebuildWith(
            WrapConfig(width: 7.0, provider: ColumnWidth(tabWidth: 2)), lines: lines)
        assertMapsEqual(
            map,
            WrapMap(
                config: WrapConfig(width: 7.0, provider: ColumnWidth(tabWidth: 2)), lines: lines)
        )
    }

    // core/crates/text/src/wrap.rs::line_terminators_are_stripped
    func testLineTerminatorsAreStripped() {
        let map = WrapMap(config: cols(80.0), lines: ["abc\n", "de\r\n", "fg\r"])
        XCTAssertEqual(map.lineByteLen(0), 3)
        XCTAssertEqual(map.lineByteLen(1), 2)
        XCTAssertEqual(ranges(map, 2), [0..<2])
        assertInvariants(map, ["abc\n", "de\r\n", "fg\r"], true)
    }

    // core/crates/text/src/wrap.rs::monospace_pixel_widths_wrap_by_measure
    func testMonospacePixelWidthsWrapByMeasure() {
        let config = WrapConfig(
            width: 100.0, provider: MonospaceWidth(charWidth: 10.0, tabWidth: 40.0))
        let segs = wrapLine("aaaa bbbb cccc", config)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].byteRange, 0..<10)
        XCTAssertEqual(segs[0].width, 90.0)
        XCTAssertEqual(segs[1].width, 40.0)
    }

    // core/crates/text/src/wrap.rs::monospace_and_column_widths_use_grapheme_widths
    func testMonospaceAndColumnWidthsUseGraphemeWidths() {
        let mono = MonospaceWidth(charWidth: 10.0, tabWidth: 40.0)
        XCTAssertEqual(mono.advance(Unicode.Scalar("a"), atX: 0.0), 10.0)
        XCTAssertEqual(mono.advance(Unicode.Scalar("中"), atX: 0.0), 20.0)
        XCTAssertEqual(mono.advance(Unicode.Scalar(0x301)!, atX: 0.0), 0.0)
        XCTAssertEqual(mono.advance(Unicode.Scalar(0)!, atX: 0.0), 0.0)
        XCTAssertEqual(mono.width(of: "a中e\u{301}", atX: 0.0), 40.0)

        let col = ColumnWidth(tabWidth: 4)
        XCTAssertEqual(col.advance(Unicode.Scalar("a"), atX: 0.0), 1.0)
        XCTAssertEqual(col.advance(Unicode.Scalar("中"), atX: 0.0), 2.0)
        XCTAssertEqual(col.advance(Unicode.Scalar(0x301)!, atX: 0.0), 0.0)
        XCTAssertEqual(col.width(of: "a中b", atX: 0.0), 4.0)
        XCTAssertEqual(
            col.width(of: "中a中", atX: 0.0),
            Double(displayColumns("中a中", 4))
        )
    }

    // core/crates/text/src/wrap.rs::built_in_providers_measure_whole_clusters
    func testBuiltInProvidersMeasureWholeClusters() {
        let col = ColumnWidth(tabWidth: 4)
        XCTAssertEqual(col.clusterWidth(of: "e\u{301}", atX: 0.0), 1.0)
        XCTAssertEqual(col.clusterWidth(of: "\u{301}", atX: 0.0), 0.0)
        XCTAssertEqual(col.width(of: "e\u{301}x", atX: 0.0), 2.0)
        XCTAssertEqual(col.width(of: "👨‍👩‍👧‍👦", atX: 0.0), 2.0)
        XCTAssertEqual(col.width(of: "🇺🇸", atX: 0.0), 2.0)
        XCTAssertEqual(col.width(of: "👋🏽", atX: 0.0), 2.0)
        let line = "a中e\u{301}👨‍👩‍👧‍👦🇺🇸b"
        XCTAssertEqual(col.width(of: line, atX: 0.0), Double(displayColumns(line, 4)))

        let mono = MonospaceWidth(charWidth: 10.0, tabWidth: 40.0)
        XCTAssertEqual(mono.clusterWidth(of: "e\u{301}", atX: 0.0), 10.0)
        XCTAssertEqual(mono.width(of: "👨‍👩‍👧‍👦x", atX: 0.0), 30.0)

        // Existential wrappers forward the cluster measurement instead of per-scalar sums.
        let boxed: any WidthProvider = ColumnWidth(tabWidth: 4)
        XCTAssertEqual(boxed.width(of: "👨‍👩‍👧‍👦", atX: 0.0), 2.0)
        let shared: any WidthProvider = ColumnWidth(tabWidth: 4)
        XCTAssertEqual(shared.width(of: "🇺🇸", atX: 0.0), 2.0)
        let colsRef: any WidthProvider = col
        XCTAssertEqual(colsRef.width(of: "e\u{301}", atX: 0.0), 1.0)
    }

    // core/crates/text/src/wrap.rs::wrap_never_splits_grapheme_clusters
    func testWrapNeverSplitsGraphemeClusters() {
        func rangesOf(_ line: String, _ width: Double) -> [(Range<Int>, Double)] {
            wrapLine(line, cols(width)).map { ($0.byteRange, $0.width) }
        }
        func assertRangesOf(
            _ actual: [(Range<Int>, Double)],
            _ expected: [(Range<Int>, Double)],
            _ message: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            XCTAssertEqual(actual.count, expected.count, message, file: file, line: line)
            for (a, e) in zip(actual, expected) {
                XCTAssertEqual(a.0, e.0, message, file: file, line: line)
                XCTAssertEqual(a.1, e.1, message, file: file, line: line)
            }
        }

        // Base + combining mark stay together on one row at width 1.
        assertRangesOf(rangesOf("e\u{301}x", 1.0), [(0..<3, 1.0), (3..<4, 1.0)], "combining")

        let family = "👨‍👩‍👧‍👦"
        let line = family + "x"
        let famLen = family.utf8.count
        let lineLen = line.utf8.count
        assertRangesOf(rangesOf(line, 3.0), [(0..<lineLen, 3.0)], "family fits")
        assertRangesOf(
            rangesOf(line, 2.0),
            [(0..<famLen, 2.0), (famLen..<lineLen, 1.0)],
            "family width 2"
        )
        assertRangesOf(
            rangesOf(line, 1.0),
            [(0..<famLen, 2.0), (famLen..<lineLen, 1.0)],
            "family overflow"
        )

        let flag = "🇺🇸"
        let flagLine = flag + "x"
        let flagLen = flag.utf8.count
        assertRangesOf(
            rangesOf(flagLine, 1.0),
            [(0..<flagLen, 2.0), (flagLen..<flagLine.utf8.count, 1.0)],
            "flag"
        )

        let longLine = String(repeating: family, count: 3)
        let segs = wrapLine(longLine, cols(3.0))
        XCTAssertEqual(segs.count, 3)
        XCTAssertEqual(segs[0].byteRange, 0..<famLen)
        XCTAssertEqual(segs[2].byteRange.upperBound, longLine.utf8.count)
        XCTAssertTrue(segs.allSatisfy { $0.width == 2.0 })
    }

    // core/crates/text/src/wrap.rs::custom_provider_supplies_measured_advances
    func testCustomProviderSuppliesMeasuredAdvances() {
        let provider = CharWidth(
            { ch in
                switch ch.value {
                case 0x57: return 3.0
                case 0x4E2D: return 2.0
                default: return 1.0
                }
            },
            tabWidth: 4.0
        )
        let map = WrapMap(
            config: WrapConfig(width: 6.0, provider: provider),
            lines: ["W中 aaaa bb"]
        )
        XCTAssertEqual(map.rowCount, 3)
        let segs = map.segmentsForLine(0)!
        XCTAssertEqual(segs[segs.startIndex].width, 5.0)
        XCTAssertEqual(segs[segs.startIndex + 1].width, 4.0)
        XCTAssertEqual(segs[segs.startIndex + 2].width, 2.0)

        let boxed: any WidthProvider = ColumnWidth(tabWidth: 4)
        let map2 = WrapMap(config: WrapConfig(width: 3.0, provider: boxed), lines: ["abcdef"])
        XCTAssertEqual(map2.rowCount, 2)
    }

    // core/crates/text/src/wrap.rs::single_wider_than_row_char_overflows_but_progresses
    func testSingleWiderThanRowCharOverflowsButProgresses() {
        struct Wide: WidthProvider {
            func advance(_ ch: Unicode.Scalar, atX _: Double) -> Double {
                if ch.value == 0x4E2D { return 2.0 }
                return 1.0
            }
        }
        let map = WrapMap(
            config: WrapConfig(width: 5.0, provider: Wide()),
            lines: ["    中中"]
        )
        let segs = map.segmentsForLine(0)!
        XCTAssertEqual(segs.count, 3)
        XCTAssertEqual(segs[segs.startIndex].byteRange, 0..<4)
        XCTAssertEqual(segs[segs.startIndex].width, 4.0)
        XCTAssertEqual(segs[segs.startIndex + 1].width, 6.0)
        XCTAssertEqual(segs[segs.startIndex + 2].width, 6.0)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 10)?.row, 2)
        XCTAssertEqual(map.locate(line: 0, byteOffset: 10)?.within, 3)
    }

    // core/crates/text/src/wrap.rs::degenerate_provider_advances_do_not_hang
    func testDegenerateProviderAdvancesDoNotHang() {
        struct Degenerate: WidthProvider {
            func advance(_ ch: Unicode.Scalar, atX _: Double) -> Double {
                switch ch.value {
                case 0x78: return Double.nan
                case 0x79: return -1.0
                case 0x7A: return Double.infinity
                default: return 1.0
                }
            }
        }
        let segs = wrapLine("xyz abc", WrapConfig(width: 3.0, provider: Degenerate()))
        XCTAssertEqual(segs.count, 2)
    }

    // core/crates/text/src/wrap.rs::provider_width_of_accounts_for_tabs
    func testProviderWidthOfAccountsForTabs() {
        let p = ColumnWidth(tabWidth: 4)
        XCTAssertEqual(p.width(of: "a\tb", atX: 0.0), 5.0)
        XCTAssertEqual(p.width(of: "\t", atX: 3.0), 1.0)
        XCTAssertEqual(p.spaceWidth(), 1.0)
    }

    // core/crates/text/src/wrap.rs::wrap_line_direct_empty_and_terminator_only_lines
    func testWrapLineDirectEmptyAndTerminatorOnlyLines() {
        for text in ["", "\n", "\r\n", "\r"] {
            let segs = wrapLine(text, cols(3.0))
            XCTAssertEqual(segs.count, 1, "\(text)")
            XCTAssertEqual(segs[0].byteRange, 0..<0, "\(text)")
            XCTAssertEqual(segs[0].width, 0.0, "\(text)")
            XCTAssertEqual(segs[0].byteLen, 0, "\(text)")
        }
        for text in ["abc\n", "abc\r\n", "abc\r"] {
            let segs = wrapLine(text, cols(3.0))
            XCTAssertEqual(segs.count, 1, "\(text)")
            XCTAssertEqual(segs[0].byteRange, 0..<3, "\(text)")
            XCTAssertEqual(segs[0].byteLen, 3, "\(text)")
        }
    }

    // core/crates/text/src/wrap.rs::effective_width_and_provider_sanitizing_edges
    func testEffectiveWidthAndProviderSanitizingEdges() {
        for bad in [0.0, -1.0, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertEqual(
                WrapConfig(width: bad, provider: ColumnWidth(tabWidth: 4)).effectiveWidth(),
                Double.infinity,
                "width \(bad)"
            )
        }
        XCTAssertEqual(
            WrapConfig(width: 2.5, provider: ColumnWidth(tabWidth: 4)).effectiveWidth(), 2.5)
        XCTAssertEqual(ColumnWidth(tabWidth: 0).tabWidth, 1)
        for bad in [
            MonospaceWidth(charWidth: Double.nan, tabWidth: Double.nan),
            MonospaceWidth(charWidth: -5.0, tabWidth: -1.0),
        ] {
            XCTAssertEqual(bad.advance(Unicode.Scalar("a"), atX: 0.0), 0.0)
            XCTAssertEqual(bad.advance(Unicode.Scalar(0x09), atX: 0.0), 0.0)
            XCTAssertEqual(bad.clusterWidth(of: "\u{4e2d}", atX: 0.0), 0.0)
            XCTAssertEqual(bad.spaceWidth(), 0.0)
        }
        for tabWidth in [Double.nan, -2.0, 0.0, Double.infinity] {
            let provider = CharWidth(
                { ch in ch.value == 0x09 ? 7.0 : 1.0 }, tabWidth: tabWidth)
            XCTAssertEqual(
                provider.advance(Unicode.Scalar(0x09), atX: 0.0), 7.0, "tab_width \(tabWidth)")
            XCTAssertEqual(provider.advance(Unicode.Scalar("a"), atX: 0.0), 1.0)
        }
    }

    // core/crates/text/src/wrap.rs::empty_wrap_map_answers_none_everywhere
    func testEmptyWrapMapAnswersNoneEverywhere() {
        let map = WrapMap(config: cols(8.0), lines: [])
        XCTAssertEqual(map.lineCount, 0)
        XCTAssertEqual(map.rowCount, 0)
        XCTAssertNil(map.locate(line: 0, byteOffset: 0))
        XCTAssertNil(map.segment(0))
        XCTAssertNil(map.lineForRow(0))
        XCTAssertNil(map.rowRangeForLine(0))
        XCTAssertNil(map.rowCountForLine(0))
        XCTAssertNil(map.lineByteLen(0))
        XCTAssertNil(map.segmentsForLine(0))
    }

    // -- property tests (core/crates/text/src/wrap.rs::prop_*) --

    private static let lineTokens: [String] = [
        " ", "  ", "\t", "a", "bb", "hello", "x_foo", "compute(input, 42);", "é", "中",
        "e\u{301}", "👨‍👩‍👧‍👦", "🇺🇸", "aaaaaaaa",
    ]

    private func lineString(_ rng: inout SplitMix64) -> String {
        let count = rng.nextInt(upperBound: 14)
        var out = ""
        for _ in 0..<count {
            out += WrapTests.lineTokens[rng.nextInt(upperBound: WrapTests.lineTokens.count)]
        }
        return out
    }

    private func linesString(_ rng: inout SplitMix64) -> [String] {
        let count = rng.nextInt(upperBound: 12)
        var out: [String] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(lineString(&rng))
        }
        return out
    }

    // core/crates/text/src/wrap.rs::prop_partition_and_mapping
    func testPropPartitionAndMapping() throws {
        let harness = PropertyHarness(seed: 0xF01, runs: 256)
        try harness.check({ rng -> ([String], Int, Int, Bool) in
            let lines = self.linesString(&rng)
            let width = 1 + rng.nextInt(upperBound: 20)
            let tab = 2 + rng.nextInt(upperBound: 7)
            let preserve = rng.bool()
            return (lines, width, tab, preserve)
        }) { value in
            let (lines, width, tab, preserve) = value
            let config = WrapConfig(
                width: Double(width), provider: ColumnWidth(tabWidth: tab)
            ).withPreserveIndent(preserve)
            let map = WrapMap(config: config, lines: lines)
            self.assertInvariants(map, lines, true)
        }
    }

    // core/crates/text/src/wrap.rs::prop_incremental_edit_matches_rebuild
    func testPropIncrementalEditMatchesRebuild() throws {
        let harness = PropertyHarness(seed: 0xF02, runs: 256)
        try harness.check({ rng -> ([String], [String], Int, Int, Int, Int) in
            let lines = self.linesString(&rng)
            let replacement = self.linesString(&rng)
            let first = rng.nextInt(upperBound: 8)
            let removed = rng.nextInt(upperBound: 4)
            let width = 2 + rng.nextInt(upperBound: 19)
            let tab = 2 + rng.nextInt(upperBound: 7)
            return (lines, replacement, first, removed, width, tab)
        }) { value in
            let (lines, replacement, rawFirst, rawRemoved, width, tab) = value
            let first = min(rawFirst, lines.count)
            let removed = min(rawRemoved, lines.count - first)
            var mutated = lines
            mutated.replaceSubrange(first..<(first + removed), with: replacement)

            let config = WrapConfig(width: Double(width), provider: ColumnWidth(tabWidth: tab))
            var map = WrapMap(config: config, lines: lines)
            map.applyEdit(firstLine: first, removedLines: removed, newLines: replacement)

            let fresh = WrapMap(config: config, lines: mutated)
            self.assertMapsEqual(map, fresh)
            self.assertInvariants(map, mutated, true)
        }
    }
}
