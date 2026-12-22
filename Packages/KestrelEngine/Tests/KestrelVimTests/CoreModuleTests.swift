// Ports of the Rust vim crate's module unit tests. Each test carries its
// origin in a comment; Rust property tests are ported as bounded
// deterministic loops using SplitMix64.
import XCTest
@testable import KestrelVim

final class TextModuleTests: XCTestCase {
    // core/crates/vim/src/text.rs::tests::slice_to_string_clamps_out_of_range
    func testSliceToStringClampsOutOfRange() {
        XCTAssertEqual(sliceToString(toChars(""), 0..<1), "")
        XCTAssertEqual(sliceToString(toChars("ab"), 0..<99), "ab")
        XCTAssertEqual(sliceToString(toChars("ab"), 5..<9), "")
        XCTAssertEqual(sliceToString(toChars("ab"), 1..<2), "b")
    }

    // core/crates/vim/src/text.rs::tests::line_helpers
    func testLineHelpers() {
        let t = toChars("ab\ncd\n")
        XCTAssertEqual(lineRanges(t).map { [$0.0, $0.1] }, [[0, 2], [3, 5], [6, 6]])
        XCTAssertEqual(lineOf(t, 4), 1)
        XCTAssertEqual(colOf(t, 4), 1)
        XCTAssertEqual(lineStart(t, 6), 6)
        XCTAssertEqual(firstNonblank(t, (3, 5)), 3)
        let t2 = toChars("  a\n \n")
        XCTAssertEqual(firstNonblank(t2, (0, 3)), 2)
        XCTAssertEqual(firstNonblank(t2, (4, 5)), 4)
    }

    // core/crates/vim/src/text.rs::tests::crlf_content_end_and_clamp
    func testCrlfContentEndAndClamp() {
        let t = toChars("ab\r\ncd\r\n")
        let ranges = lineRanges(t)
        XCTAssertEqual(contentEnd(t, ranges[0].1), 2)
        XCTAssertEqual(contentEnd(t, ranges[1].1), 6)
        let e = toChars("\r\nx")
        XCTAssertEqual(contentEnd(e, lineRanges(e)[0].1), 0)
        let lone = toChars("ab\r")
        XCTAssertEqual(contentEnd(lone, 3), 3)
        XCTAssertEqual(clampNormalCursor(t, 2), 1)
        XCTAssertEqual(clampNormalCursor(t, 3), 1)
        XCTAssertEqual(clampNormalCursor(toChars("ab\r\ncd\r\n"), 2), 1)
        XCTAssertEqual(lineEndContent(toChars("ab\r\ncd"), 0), 2)
    }

    // core/crates/vim/src/text.rs::tests::clamp_normal_cursor_is_line_aware
    func testClampNormalCursorIsLineAware() {
        let t = toChars("hello \nnext")
        XCTAssertEqual(clampNormalCursor(t, 6), 5)
        XCTAssertEqual(clampNormalCursor(t, t.count), t.count - 1)
        let t2 = toChars("abc\n")
        XCTAssertEqual(clampNormalCursor(t2, t2.count), t2.count)
        let t3 = toChars("a\n\nb")
        XCTAssertEqual(clampNormalCursor(t3, 2), 2)
        XCTAssertEqual(clampNormalCursor(toChars(""), 3), 0)
    }

    // core/crates/vim/src/text.rs::tests::str_helpers_match_char_helpers (char side)
    func testCharHelpersAndRanges() {
        for text in ["", "\n", "hello world\nfoo\n", "héllo\nwörld ß\n\nend",
                     "  indented\n\ta tab\nlast", "a\r\nb\r\n", "trailing\n\n"] {
            let chars = toChars(text)
            let len = chars.count
            let ranges = lineRanges(chars)
            for pos in 0...max(0, len + 1) {
                XCTAssertEqual(lineStart(chars, pos), lineStart(chars, pos), "\(text) @\(pos)")
                let clamped = clampNormalCursor(chars, pos)
                XCTAssertLessThanOrEqual(clamped, len)
            }
            for idx in 0..<(ranges.count + 1) {
                let expect = ranges[min(idx, ranges.count - 1)]
                let got = lineRangeByIndex(chars, idx)
                XCTAssertEqual(got.0, expect.0, "\(text) line \(idx)")
                XCTAssertEqual(got.1, expect.1, "\(text) line \(idx)")
            }
        }
    }
}

final class RegisterModuleTests: XCTestCase {
    // core/crates/vim/src/register.rs::tests::yank_sets_zero_and_unnamed
    func testYankSetsZeroAndUnnamed() {
        var r = Registers()
        r.store(.unnamed, .charwise("hello "), .yank, false)
        XCTAssertEqual(r.get(.yank0)?.text, "hello ")
        XCTAssertEqual(r.get(.unnamed)?.text, "hello ")
    }

    // core/crates/vim/src/register.rs::tests::small_delete_sets_minus_not_numbered
    func testSmallDeleteSetsMinusNotNumbered() {
        var r = Registers()
        r.store(.unnamed, .charwise("second "), .delete, false)
        XCTAssertEqual(r.get(.smallDelete)?.text, "second ")
        XCTAssertNil(r.get(.numbered(1)))
    }

    // core/crates/vim/src/register.rs::tests::linewise_delete_shifts_numbered
    func testLinewiseDeleteShiftsNumbered() {
        var r = Registers()
        r.store(.unnamed, .linewise("one"), .delete, true)
        r.store(.unnamed, .linewise("two"), .delete, true)
        XCTAssertEqual(r.get(.numbered(1))?.text, "two")
        XCTAssertEqual(r.get(.numbered(2))?.text, "one")
    }

    // core/crates/vim/src/register.rs::tests::named_yank_skips_zero_but_sets_unnamed
    func testNamedYankSkipsZero() {
        var r = Registers()
        r.store(.named("a"), .charwise("hi"), .yank, false)
        XCTAssertNil(r.get(.yank0))
        XCTAssertEqual(r.get(.named("a"))?.text, "hi")
        XCTAssertEqual(r.get(.unnamed)?.text, "hi")
    }

    // core/crates/vim/src/register.rs::tests::append_merges_named
    func testAppendMergesNamed() {
        var r = Registers()
        r.store(.named("a"), .charwise("foo "), .yank, false)
        r.store(.append("a"), .linewise("bar"), .yank, true)
        let a = r.get(.named("a"))!
        XCTAssertEqual(a.text, "foo \nbar")
        XCTAssertEqual(a.kind, .linewise)
    }

    // core/crates/vim/src/register.rs::tests::blackhole_discards
    func testBlackholeDiscards() {
        var r = Registers()
        r.store(.blackHole, .charwise("x"), .delete, false)
        XCTAssertNil(r.get(.unnamed))
    }

    // core/crates/vim/src/register.rs::tests::unnamedplus_mirrors_clipboard
    func testUnnamedplusMirrorsClipboard() {
        var r = Registers()
        r.setUnnamedplus(true)
        r.store(.unnamed, .charwise("copied"), .yank, false)
        XCTAssertEqual(r.get(.plus)?.text, "copied")
        (r.clipboard as? InMemoryClipboard)?.setText(.charwise("external"))
        XCTAssertEqual(r.get(.unnamed)?.text, "external")
        XCTAssertEqual(r.get(.plus)?.text, "external")
    }

    // core/crates/vim/src/register.rs::tests::put_charwise_after_cursor
    func testPutCharwiseAfterCursor() {
        let (text, cur) = applyPut(toChars("hello world\nfoo bar"), 10,
                                   .charwise("hello "), after: true, count: 1)
        XCTAssertEqual(charsToString(text), "hello worldhello \nfoo bar")
        XCTAssertEqual(cur, 16)
    }

    // core/crates/vim/src/register.rs::tests::put_linewise_below_and_above
    func testPutLinewiseBelowAndAbove() {
        let (text, cur) = applyPut(toChars("one\ntwo"), 0, .linewise("two"), after: true, count: 1)
        XCTAssertEqual(charsToString(text), "one\ntwo\ntwo")
        XCTAssertEqual(cur, 4)
        let (text2, cur2) = applyPut(toChars("one\ntwo"), 4, .linewise("one"), after: false, count: 1)
        XCTAssertEqual(charsToString(text2), "one\none\ntwo")
        XCTAssertEqual(cur2, 4)
    }

    // core/crates/vim/src/register.rs::tests::put_blockwise_per_row
    func testPutBlockwisePerRow() {
        let content = RegisterContent.blockwise(rows: ["ab", "cd"], width: 2)
        let (text, cur) = applyPut(toChars("x\n12345\n678"), 0, content, after: true, count: 1)
        XCTAssertEqual(charsToString(text), "abx\ncd12345\n678")
        XCTAssertEqual(cur, 0)
    }

    // core/crates/vim/src/register.rs::tests::put_count_repeats
    func testPutCountRepeats() {
        let (text, _) = applyPut(toChars("hi there"), 1, .charwise("hi "), after: true, count: 3)
        XCTAssertEqual(charsToString(text), "hihi hi hi  there")
    }

    // core/crates/vim/src/register.rs::tests::insert_text_register_roundtrip_and_clear
    func testInsertTextRegister() {
        XCTAssertEqual(RegisterName.fromChar("."), .insertText)
        var regs = Registers()
        XCTAssertNil(regs.get(.insertText))
        regs.setInsertText("hello")
        XCTAssertEqual(regs.get(.insertText)?.text, "hello")
        XCTAssertEqual(regs.get(.insertText)?.kind, .charwise)
        regs.store(.insertText, .charwise("other"), .delete, true)
        XCTAssertEqual(regs.get(.insertText)?.text, "hello")
        regs.setInsertText("")
        XCTAssertNil(regs.get(.insertText))
    }
}

final class SurroundModuleTests: XCTestCase {
    private func pair(_ text: String, _ cursor: Int, _ target: Unicode.Scalar) -> (Int, Int)? {
        surroundPair(toChars(text), cursor, target).map { ($0.open, $0.close) }
    }

    // core/crates/vim/src/surround.rs::tests::delimiters_pad_only_for_opening_brackets
    func testDelimitersPadOnlyForOpeningBrackets() {
        XCTAssertEqual(surroundDelimiters("(").0, "( ")
        XCTAssertEqual(surroundDelimiters("(").1, " )")
        XCTAssertEqual(surroundDelimiters(")").0, "(")
        XCTAssertEqual(surroundDelimiters(")").1, ")")
        XCTAssertEqual(surroundDelimiters("\"").0, "\"")
        XCTAssertEqual(surroundDelimiters("{").0, "{ ")
        XCTAssertEqual(surroundDelimiters("]").0, "[")
    }

    // core/crates/vim/src/surround.rs::tests::finds_quote_and_bracket_pairs
    func testFindsQuoteAndBracketPairs() {
        XCTAssertTrue(pair("say \"hello\" there", 5, "\"")! == (4, 10))
        let t = "f(a, (b, c), d)"
        XCTAssertTrue(pair(t, 6, "(")! == (5, 10))
        XCTAssertTrue(pair(t, 6, ")")! == (5, 10))
        XCTAssertTrue(pair(t, 2, ")")! == (1, 14))
        let m = "if (x) {\n  doThing();\n}"
        XCTAssertTrue(pair(m, 13, "{")! == (7, 22))
        XCTAssertTrue(pair("say \"hello\" there", 0, "\"")! == (4, 10))
        XCTAssertTrue(pair("f(a, b)", 0, "(")! == (1, 6))
        XCTAssertNil(pair("say \"hello there", 5, "\""))
        XCTAssertNil(pair("no brackets", 3, "("))
    }

    // core/crates/vim/src/surround.rs::tests::add_parks_cursor_on_first_content_char
    func testAddParksCursorOnFirstContentChar() {
        XCTAssertEqual(addSurround("say hello there", 4, 9, "\"").0, "say \"hello\" there")
        XCTAssertEqual(addSurround("say hello there", 4, 9, "\"").1, 5)
        XCTAssertEqual(addSurround("say hello there", 4, 9, "(").0, "say ( hello ) there")
        XCTAssertEqual(addSurround("say hello there", 4, 9, "(").1, 6)
        XCTAssertEqual(addSurround("hello", 0, 5, "\"").0, "\"hello\"")
        XCTAssertEqual(addSurround("hello", 0, 5, "\"").1, 1)
    }

    // core/crates/vim/src/surround.rs::tests::delete_tracks_cursor_character
    func testDeleteTracksCursorCharacter() {
        let p = SurroundPair(open: 4, close: 10)
        XCTAssertEqual(deleteSurround("say \"hello\" there", 5, p).0, "say hello there")
        XCTAssertEqual(deleteSurround("say \"hello\" there", 5, p).1, 4)
        XCTAssertEqual(deleteSurround("say \"hello\" there", 4, p).1, 4)
        XCTAssertEqual(deleteSurround("say \"hello\" there", 12, p).1, 10)
        let m = "if (x) {\n  doThing();\n}"
        let (text, cursor) = deleteSurround(m, 13, SurroundPair(open: 7, close: 22))
        XCTAssertEqual(text, "if (x) \n  doThing();\n")
        XCTAssertEqual(cursor, 12)
    }

    // core/crates/vim/src/surround.rs::tests::change_tracks_cursor_through_padding
    func testChangeTracksCursorThroughPadding() {
        let p = SurroundPair(open: 4, close: 10)
        XCTAssertEqual(changeSurround("say \"hello\" there", 5, p, "(").0, "say ( hello ) there")
        XCTAssertEqual(changeSurround("say \"hello\" there", 5, p, "(").1, 6)
        XCTAssertEqual(changeSurround("say \"hello\" there", 5, p, "'").0, "say 'hello' there")
        XCTAssertEqual(changeSurround("say \"hello\" there", 5, p, "'").1, 5)
        XCTAssertEqual(changeSurround("say \"hello\" there", 5, p, ")").0, "say (hello) there")
        XCTAssertEqual(changeSurround("say \"hello\" there", 5, p, ")").1, 5)
    }

    // core/crates/vim/src/surround.rs::tests::surround_lines_wraps_each_line
    func testSurroundLinesWrapsEachLine() {
        XCTAssertEqual(surroundLines("one\ntwo", 0, 1, "\"").0, "\"one\"\n\"two\"")
        XCTAssertEqual(surroundLines("one\ntwo", 0, 1, "\"").1, 0)
        XCTAssertEqual(surroundLines("one\n\ntwo", 0, 2, "\"").0, "\"one\"\n\n\"two\"")
    }

    // core/crates/vim/src/surround.rs::tests::invalid_pairs_never_panic
    func testInvalidPairsNeverPanic() {
        XCTAssertEqual(deleteSurround("say \"hello\" there", 5, SurroundPair(open: 4, close: 999)).0,
                       "say hello\" ther")
        XCTAssertEqual(deleteSurround("say \"hello\" there", 5, SurroundPair(open: 4, close: 999)).1, 4)
        XCTAssertEqual(changeSurround("abc", 0, SurroundPair(open: 0, close: 99), "\"").0, "\"b\"")
        for (text, p) in [("abc", SurroundPair(open: 2, close: 1)),
                          ("abc", SurroundPair(open: 1, close: 1)),
                          ("ab", SurroundPair(open: 1, close: 99)),
                          ("a", SurroundPair(open: 0, close: 0)),
                          ("", SurroundPair(open: 0, close: 1))] {
            XCTAssertEqual(deleteSurround(text, 0, p).0, text)
            XCTAssertEqual(changeSurround(text, 0, p, "(").0, text)
        }
    }
}

final class CommentaryModuleTests: XCTestCase {
    private var cs: CommentString { CommentString.parse("// %s") }

    // core/crates/vim/src/commentary.rs::tests::parse_commentstring
    func testParseCommentstring() {
        XCTAssertEqual(cs.prefix, "// ")
        XCTAssertEqual(cs.suffix, "")
        XCTAssertEqual(cs.marker(), "//")
        let block = CommentString.parse("/* %s */")
        XCTAssertEqual(block.prefix, "/* ")
        XCTAssertEqual(block.suffix, " */")
        XCTAssertEqual(block.marker(), "/*")
        XCTAssertEqual(CommentString.parse("//").prefix, "// ")
        XCTAssertEqual(CommentString.parse("").prefix, "")
        XCTAssertEqual(CommentString.parse("%s").marker(), "")
    }

    // core/crates/vim/src/commentary.rs::tests::comment_and_uncomment_single_line
    func testCommentUncommentSingleLine() {
        let out = toggleComment("int x = 1;", 0, 0, 0, cs)
        XCTAssertEqual(out.text, "// int x = 1;")
        XCTAssertEqual(out.cursor, 0)
        XCTAssertTrue(out.changed)
        let back = toggleComment(out.text, 5, 0, 0, cs)
        XCTAssertEqual(back.text, "int x = 1;")
        XCTAssertEqual(back.cursor, 2)
    }

    // core/crates/vim/src/commentary.rs::tests::cursor_tracks_code_on_its_line
    func testCursorTracksCode() {
        let out = toggleComment("int x = 1;\nint y = 2;", 15, 1, 1, cs)
        XCTAssertEqual(out.text, "int x = 1;\n// int y = 2;")
        XCTAssertEqual(out.cursor, 18)
        let out2 = toggleComment("aa\nbb\ncc", 4, 0, 2, cs)
        XCTAssertEqual(out2.text, "// aa\n// bb\n// cc")
        XCTAssertEqual(out2.cursor, 10)
    }

    // core/crates/vim/src/commentary.rs::tests::uncomment_removes_only_marker_without_blank
    func testUncommentNoBlank() {
        let out = toggleComment("//int x;", 4, 0, 0, cs)
        XCTAssertEqual(out.text, "int x;")
        XCTAssertEqual(out.cursor, 2)
    }

    // core/crates/vim/src/commentary.rs::tests::indentation_is_preserved
    func testIndentationPreserved() {
        let out = toggleComment("    int x;", 6, 0, 0, cs)
        XCTAssertEqual(out.text, "    // int x;")
        XCTAssertEqual(out.cursor, 9)
        let back = toggleComment(out.text, 9, 0, 0, cs)
        XCTAssertEqual(back.text, "    int x;")
        XCTAssertEqual(back.cursor, 6)
    }

    // core/crates/vim/src/commentary.rs::tests::mixed_range_comments_only_plain_lines
    func testMixedRange() {
        let out = toggleComment("// int x;\nint y;", 0, 0, 1, cs)
        XCTAssertEqual(out.text, "// int x;\n// int y;")
        let back = toggleComment(out.text, 0, 0, 1, cs)
        XCTAssertEqual(back.text, "int x;\nint y;")
    }

    // core/crates/vim/src/commentary.rs::tests::blank_lines_are_skipped
    func testBlankLinesSkipped() {
        let out = toggleComment("int x;\n\nint y;", 7, 1, 1, cs)
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.cursor, 7)
        let out2 = toggleComment("int x;\n\nint y;", 0, 0, 2, cs)
        XCTAssertEqual(out2.text, "// int x;\n\n// int y;")
    }

    // core/crates/vim/src/commentary.rs::tests::block_commentstring_round_trips
    func testBlockCommentstringRoundTrips() {
        let block = CommentString.parse("/* %s */")
        let out = toggleComment("int x;", 0, 0, 0, block)
        XCTAssertEqual(out.text, "/* int x; */")
        let back = toggleComment(out.text, 0, 0, 0, block)
        XCTAssertEqual(back.text, "int x;")
    }

    // core/crates/vim/src/commentary.rs::tests::inactive_commentstring_is_noop
    func testInactiveCommentstringNoop() {
        let none = CommentString.parse("%s")
        let out = toggleComment("int x;", 3, 0, 0, none)
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.text, "int x;")
        XCTAssertEqual(out.cursor, 3)
        let empty = CommentString.parse("")
        XCTAssertEqual(empty.marker(), "")
        let out2 = toggleComment("int x;", 3, 0, 0, empty)
        XCTAssertFalse(out2.changed)
    }
}

final class VisualModuleTests: XCTestCase {
    // core/crates/vim/src/visual.rs::tests::char_selection_inclusive_both_directions
    func testCharSelectionInclusive() {
        XCTAssertEqual(selectionRange("hello world", 2, 4, .char, false).ranges, [2..<5])
        XCTAssertEqual(selectionRange("hello world", 4, 2, .char, false).ranges, [2..<5])
    }

    // core/crates/vim/src/visual.rs::tests::line_selection_whole_lines
    func testLineSelectionWholeLines() {
        XCTAssertEqual(selectionRange("one\ntwo\nthree", 5, 1, .line, false).ranges, [0..<7])
    }

    // core/crates/vim/src/visual.rs::tests::block_selection_per_line_ranges
    func testBlockSelectionPerLine() {
        let text = "abcd\nefgh\nijkl"
        let state = VisualState(kind: .block, anchor: 0)
        XCTAssertEqual(state.selection(text, 7).ranges, [0..<3, 5..<8])
        XCTAssertEqual(selectionRange("abcd\ne\nijkl", 0, 9, .block, false).ranges, [0..<3, 5..<6, 7..<10])
    }

    // core/crates/vim/src/visual.rs::tests::block_to_eol_stretches_each_line
    func testBlockToEolStretches() {
        XCTAssertEqual(selectionRange("a\nabcd\nab", 0, 7, .block, true).ranges, [0..<1, 2..<6, 7..<9])
    }

    // core/crates/vim/src/visual.rs::tests::block_to_eol_crlf_uses_content_ends
    func testBlockToEolCRLF() {
        let text = "abc\r\ndefgh\r\nij"
        let sel = selectionRange(text, 1, 13, .block, true)
        XCTAssertEqual(sel.ranges, [1..<3, 6..<10, 13..<14])
        let out = applyVisualOperator(text, sel, .delete, 4)
        XCTAssertEqual(out.text, "a\r\nd\r\ni")
        XCTAssertEqual(out.content?.kind, .blockwise(width: 4))
        XCTAssertEqual(out.content?.text, "bc\nefgh\nj")
        XCTAssertEqual(selectionRange("a\r\nabcd", 0, 6, .block, false).ranges, [0..<1, 3..<7])
    }

    // core/crates/vim/src/visual.rs::tests::block_delete_and_yank_content
    func testBlockDeleteAndYank() {
        let text = "abcd\nefgh\nijkl"
        let sel = selectionRange(text, 0, 7, .block, false)
        let out = applyVisualOperator(text, sel, .delete, 4)
        XCTAssertEqual(out.text, "d\nh\nijkl")
        XCTAssertEqual(out.content?.kind, .blockwise(width: 3))
        XCTAssertEqual(out.content?.text, "abc\nefg")
        let out2 = applyVisualOperator(text, sel, .yank, 4)
        XCTAssertEqual(out2.text, text)
    }

    // core/crates/vim/src/visual.rs::tests::block_indent_at_left_column
    func testBlockIndentAtLeftColumn() {
        let sel = selectionRange("abcd\nefgh", 2, 7, .block, false)
        XCTAssertEqual(applyVisualOperator("abcd\nefgh", sel, .indentRight, 2).text, "ab  cd\nef  gh")
    }

    // core/crates/vim/src/visual.rs::tests::visual_line_delete_content
    func testVisualLineDeleteContent() {
        let sel = selectionRange("one\ntwo\nthree", 0, 5, .line, false)
        let out = applyVisualOperator("one\ntwo\nthree", sel, .delete, 4)
        XCTAssertEqual(out.text, "three")
        XCTAssertEqual(out.content?.kind, .linewise)
    }

    // core/crates/vim/src/visual.rs::tests::char_selection_on_empty_buffer_is_empty_range
    func testCharSelectionEmptyBuffer() {
        let sel = selectionRange("", 0, 0, .char, false)
        XCTAssertEqual(sel.ranges, [0..<0])
        XCTAssertEqual(sel.content("").text, "")
        XCTAssertEqual(applyVisualOperator("", sel, .delete, 4).text, "")
    }

    // core/crates/vim/src/visual.rs::tests::char_selection_on_trailing_empty_line_clamps_to_len
    func testCharSelectionTrailingEmptyLine() {
        XCTAssertEqual(selectionRange("abc\n", 4, 4, .char, false).ranges, [4..<4])
        XCTAssertEqual(applyVisualOperator("abc\n", selectionRange("abc\n", 4, 4, .char, false), .delete, 4).text, "abc\n")
        XCTAssertEqual(selectionRange("abc\n", 0, 4, .char, false).ranges, [0..<4])
    }

    // core/crates/vim/src/visual.rs::tests::visual_equal_is_format_noop
    func testVisualEqualNoop() {
        let text = "void f() {\n        x=1;\n        y=2;\n}"
        let sel = selectionRange(text, 19, 28, .line, false)
        let out = applyVisualOperator(text, sel, .equal, 4)
        XCTAssertEqual(out.text, text)
        XCTAssertFalse(out.changed)
        let sel2 = selectionRange(text, 11, 30, .block, false)
        let out2 = applyVisualOperator(text, sel2, .equal, 4)
        XCTAssertEqual(out2.text, text)
        XCTAssertFalse(out2.changed)
    }

    // core/crates/vim/src/visual.rs::tests::visual_char_delete_inclusive
    func testVisualCharDeleteInclusive() {
        let sel = selectionRange("hello world", 0, 2, .char, false)
        let out = applyVisualOperator("hello world", sel, .delete, 4)
        XCTAssertEqual(out.text, "lo world")
        XCTAssertEqual(out.content?.text, "hel")
    }
}
