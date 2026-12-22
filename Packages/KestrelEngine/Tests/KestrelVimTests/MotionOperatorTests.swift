// Ports of core/crates/vim/src/motion.rs and operator.rs unit tests.
import XCTest
@testable import KestrelVim

final class MotionHelperTests: XCTestCase {
    // core/crates/vim/src/motion.rs::tests::parser_table
    func testParserTable() {
        struct Expect { var motion: Motion; var count: Int? }
        let cases: [(String, Expect?)] = [
            ("h", Expect(motion: .left, count: nil)),
            ("10l", Expect(motion: .right, count: 10)),
            ("0", Expect(motion: .lineStart, count: nil)),
            ("1G", Expect(motion: .lastLine, count: 1)),
            ("G", Expect(motion: .lastLine, count: nil)),
            ("gg", Expect(motion: .firstLine, count: nil)),
            ("3gg", Expect(motion: .firstLine, count: 3)),
            ("10gg", Expect(motion: .firstLine, count: 10)),
            ("ge", Expect(motion: .wordEndBackward, count: nil)),
            ("2gE", Expect(motion: .wordEndBackwardBig, count: 2)),
            ("f.", Expect(motion: .findChar("."), count: nil)),
            ("2F ", Expect(motion: .findCharBackward(" "), count: 2)),
            ("té", Expect(motion: .tillChar("é"), count: nil)),
            ("Tg", Expect(motion: .tillCharBackward("g"), count: nil)),
            (";", Expect(motion: .repeatFind, count: nil)),
            ("3,", Expect(motion: .repeatFindReverse, count: 3)),
            ("%", Expect(motion: .percent, count: nil)),
            ("50%", Expect(motion: .percent, count: 50)),
            ("{", Expect(motion: .paragraphBackward, count: nil)),
            ("$", Expect(motion: .lineEnd, count: nil)),
            ("g_", Expect(motion: .lastNonBlank, count: nil)),
            ("2g_", Expect(motion: .lastNonBlank, count: 2)),
            ("2^", Expect(motion: .firstNonBlank, count: 2)),
        ]
        for (keys, expected) in cases {
            let parsed = parseMotion(keys).map { Expect(motion: $0.motion, count: $0.count) }
            XCTAssertEqual(parsed?.motion, expected?.motion, "keys=\(keys.debugDescription)")
            XCTAssertEqual(parsed?.count, expected?.count, "keys=\(keys.debugDescription)")
        }
        for bad in ["", "3", "x", "f", "g", "ggx", "0G", "gj", "w ", "ffx"] {
            XCTAssertNil(parseMotion(bad), "keys=\(bad.debugDescription)")
        }
        let spec = parseMotion("999999999999999999999999999w")
        XCTAssertEqual(spec?.count, Int.max)
    }

    // core/crates/vim/src/motion.rs::tests::effect_table
    func testEffectTable() {
        let noCtx = MotionContext()
        func spec(_ k: String) -> MotionSpec { parseMotion(k)! }
        XCTAssertEqual(spec("w").effect(noCtx), .exclusive)
        XCTAssertEqual(spec("e").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("ge").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("b").effect(noCtx), .exclusive)
        XCTAssertEqual(spec("$").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("g_").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("2g_").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("0").effect(noCtx), .exclusive)
        XCTAssertEqual(spec("j").effect(noCtx), .linewise)
        XCTAssertEqual(spec("gg").effect(noCtx), .linewise)
        XCTAssertEqual(spec("G").effect(noCtx), .linewise)
        XCTAssertEqual(spec("}").effect(noCtx), .exclusive)
        XCTAssertEqual(spec("fo").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("Fo").effect(noCtx), .exclusive)
        XCTAssertEqual(spec("to").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("To").effect(noCtx), .exclusive)
        XCTAssertEqual(spec("%").effect(noCtx), .inclusive)
        XCTAssertEqual(spec("50%").effect(noCtx), .linewise)
        var ctx = MotionContext()
        _ = applyMotion("hello", 0, spec("fo"), &ctx)
        XCTAssertEqual(spec(";").effect(ctx), .inclusive)
        XCTAssertEqual(spec(",").effect(ctx), .exclusive)
        _ = applyMotion("hello", 4, spec("Tl"), &ctx)
        XCTAssertEqual(spec(";").effect(ctx), .exclusive)
        XCTAssertEqual(spec(",").effect(ctx), .inclusive)
        XCTAssertEqual(spec(";").effect(noCtx), .exclusive)
    }

    private func applySeq(_ text: String, _ cursorIn: Int, _ keysSeq: [String]) -> [Int?] {
        var ctx = MotionContext()
        var cursor = cursorIn
        return keysSeq.map { keys in
            let spec = parseMotion(keys)!
            let result = applyMotion(text, cursor, spec, &ctx)
            if let next = result { cursor = next }
            return result
        }
    }

    // core/crates/vim/src/motion.rs::tests::goal_column_sticks_through_short_and_empty_lines
    func testGoalColumnSticks() {
        var ctx = MotionContext(goalColumn: .column(8))
        let j = parseMotion("j")!
        let first = applyMotion("abcdefghij\nxy\nabcdefghij", 8, j, &ctx)!
        XCTAssertEqual(first, 12)
        XCTAssertEqual(ctx.goalColumn, .column(8))
        XCTAssertEqual(applyMotion("abcdefghij\nxy\nabcdefghij", first, j, &ctx), 22)
        var ctx2 = MotionContext(goalColumn: .column(3))
        let first2 = applyMotion("abcdef\n\nabcdef", 3, j, &ctx2)!
        XCTAssertEqual(first2, 7)
        XCTAssertEqual(applyMotion("abcdef\n\nabcdef", first2, j, &ctx2), 11)
    }

    // core/crates/vim/src/motion.rs::tests::dollar_sets_end_of_line_goal
    func testDollarSetsEndGoal() {
        XCTAssertEqual(applySeq("abcdefghij\nxy\nabcdefghij", 0, ["$", "j", "j"]), [9, 12, 23])
    }

    // core/crates/vim/src/motion.rs::tests::g_underscore_sets_concrete_goal_column
    func testGUnderscoreGoal() {
        XCTAssertEqual(applySeq("ab  \nlonger\nx", 0, ["g_", "j"]), [1, 6])
    }

    // core/crates/vim/src/motion.rs::tests::caret_and_zero_reset_goal_column
    func testCaretZeroGoal() {
        XCTAssertEqual(applySeq("  abcdef\nx\n  abcdef", 5, ["^", "j", "j"]), [2, 9, 13])
        XCTAssertEqual(applySeq("  abcdef\nx\n  abcdef", 5, ["0", "j", "j"]), [0, 9, 11])
    }

    // core/crates/vim/src/motion.rs::tests::gg_and_g_reset_goal_to_first_nonblank
    func testGGGoal() {
        XCTAssertEqual(applySeq("  abcdefgh\nabcdefgh\n  abcdefgh", 27, ["gg", "j"]), [2, 13])
        XCTAssertEqual(applySeq("  abcdefgh\nabcdefgh\n  abcdefgh", 7, ["G", "k"]), [22, 13])
    }

    // core/crates/vim/src/motion.rs::tests::failed_vertical_motion_keeps_goal
    func testFailedVerticalKeepsGoal() {
        var ctx = MotionContext(goalColumn: .column(1))
        XCTAssertNil(applyMotion("ab\ncd", 0, parseMotion("k")!, &ctx))
        XCTAssertEqual(ctx.goalColumn, .column(1))
    }

    // core/crates/vim/src/motion.rs::tests::repeat_find_semicolons_and_commas
    func testRepeatFindSemicolonsCommas() {
        let t = "hello world hello"
        XCTAssertEqual(applySeq(t, 0, ["fo", ";", ";"]), [4, 7, 16])
        XCTAssertEqual(applySeq(t, 0, ["fo", ";", ",", ";"]), [4, 7, 4, 7])
        XCTAssertEqual(applySeq(t, 0, ["to", ";", ";"]), [3, 6, 15])
        XCTAssertEqual(applySeq(t, 16, ["Tl", ";", ";", ";", ";"]), [16, 15, 10, 4, 3])
        XCTAssertEqual(applySeq(t, 0, ["to", "0", ";"]), [3, 0, 3])
    }

    // core/crates/vim/src/motion.rs::tests::screen_motions
    func testScreenMotions() {
        let text = Array(repeating: "xx", count: 30).joined(separator: "\n")
        func applyKeys(_ text: String, _ cur: Int, _ keys: String, _ ctx: MotionContext? = nil) -> Int? {
            var c = ctx ?? MotionContext()
            return applyMotion(text, cur, parseMotion(keys)!, &c)
        }
        XCTAssertEqual(applyKeys(text, 45, "H"), 0)
        XCTAssertEqual(applyKeys(text, 45, "M"), 15)
        XCTAssertEqual(applyKeys(text, 45, "L"), 27)
        XCTAssertEqual(applyKeys(text, 45, "2H"), 3)
        XCTAssertEqual(applyKeys(text, 45, "2L"), 24)
        var ctx = MotionContext()
        ctx.viewportTop = 10
        ctx.pageLines = 10
        XCTAssertEqual(applyKeys(text, 45, "H", ctx), 30)
        XCTAssertEqual(applyKeys(text, 45, "M", ctx), 45)
        XCTAssertEqual(applyKeys(text, 45, "L", ctx), 57)
        ctx.viewportTop = 28
        XCTAssertEqual(applyKeys(text, 0, "L", ctx), 87)
        XCTAssertEqual(applyKeys(text, 0, "M", ctx), 87)
    }

    // core/crates/vim/src/motion.rs::tests::block_motions
    func testBlockMotions() {
        let text = "{\n  a;\n  if {\n    b;\n  }\n}\n{\n  c;\n}"
        func a(_ cur: Int, _ keys: String) -> Int? {
            var ctx = MotionContext()
            return applyMotion(text, cur, parseMotion(keys)!, &ctx)
        }
        XCTAssertEqual(a(0, "]]"), 27)
        XCTAssertNil(a(27, "]]"))
        XCTAssertEqual(a(27, "[["), 0)
        XCTAssertNil(a(0, "[["))
        XCTAssertEqual(a(14, "[["), 0)
        XCTAssertEqual(a(14, "]]"), 27)
        XCTAssertEqual(a(0, "]["), 25)
        XCTAssertEqual(a(25, "]["), 34)
        XCTAssertNil(a(34, "]["))
        XCTAssertEqual(a(34, "[]"), 25)
        XCTAssertNil(a(25, "[]"))
        XCTAssertEqual(a(16, "[{"), 12)
        XCTAssertEqual(a(12, "[{"), 0)
        XCTAssertEqual(a(32, "[{"), 27)
        XCTAssertNil(a(35, "[{"))
        XCTAssertEqual(a(16, "]}"), 23)
        XCTAssertEqual(a(23, "]}"), 25)
        XCTAssertNil(a(25, "]}"))
        XCTAssertEqual(a(0, "]}"), 25)
        XCTAssertEqual(a(16, "2[{"), 0)
        XCTAssertNil(a(0, "2]]"))
    }

    // core/crates/vim/src/motion.rs::tests::sentence_motions
    func testSentenceMotions() {
        let text = "One two. Three four! Five six? Seven eight"
        func a(_ cur: Int, _ keys: String) -> Int? {
            var ctx = MotionContext()
            return applyMotion(text, cur, parseMotion(keys)!, &ctx)
        }
        XCTAssertEqual(a(0, ")"), 9)
        XCTAssertEqual(a(9, ")"), 21)
        XCTAssertNil(a(31, ")"))
        XCTAssertEqual(a(22, ")"), 31)
        XCTAssertEqual(a(21, "("), 9)
        XCTAssertEqual(a(22, "("), 21)
        XCTAssertEqual(a(9, "("), 0)
        XCTAssertNil(a(0, "("))
        XCTAssertEqual(a(0, "2)"), 21)
        XCTAssertEqual(a(31, "2("), 9)
        XCTAssertNil(a(0, "9)"))
        XCTAssertEqual(a(8, ")"), 9)
        XCTAssertEqual(a(8, "("), 0)
        func t(_ text: String, _ cur: Int, _ keys: String) -> Int? {
            var ctx = MotionContext()
            return applyMotion(text, cur, parseMotion(keys)!, &ctx)
        }
        XCTAssertEqual(t("One. Two three", 0, ")"), 5)
        XCTAssertNil(t("One. Two three", 5, ")"))
        XCTAssertEqual(t("hello world", 3, "("), 0)
        XCTAssertNil(t("hello world", 0, ")"))
        XCTAssertNil(t("a.b c", 0, ")"))
        XCTAssertEqual(t("a.b c", 2, "("), 0)
    }

    // core/crates/vim/src/motion.rs::tests::counted_repeat_find_nth_occurrence
    func testCountedRepeatFind() {
        let t = "hello world hello"
        XCTAssertEqual(applySeq(t, 0, ["fo", "2;"]), [4, 16])
        XCTAssertEqual(applySeq(t, 0, ["fo", "3;", ","]), [4, nil, nil])
        XCTAssertEqual(applySeq(t, 0, ["to", "2;"]), [3, 6])
        XCTAssertEqual(applySeq(t, 0, ["to", "3;"]), [3, 15])
        XCTAssertEqual(applySeq(t, 0, ["to", "1;"]), [3, 6])
        XCTAssertEqual(applySeq(t, 16, ["Fl", "2;"]), [15, 9])
    }

    // core/crates/vim/src/motion.rs::tests::failed_find_clears_remembered_find
    func testFailedFindClearsRemembered() {
        let t = "hello world hello"
        XCTAssertEqual(applySeq(t, 0, ["fo", "fz", ";"]), [4, nil, nil])
        XCTAssertEqual(applySeq(t, 0, ["fo", ";", ";", ";", ","]), [4, 7, 16, nil, nil])
        XCTAssertEqual(applySeq("zao", 2, ["fz", ","]), [nil, nil])
    }

    // core/crates/vim/src/motion.rs::tests::cursor_past_end_is_clamped_not_panicked
    func testCursorPastEndClamped() {
        func a(_ text: String, _ cur: Int, _ keys: String) -> Int? {
            var ctx = MotionContext()
            return applyMotion(text, cur, parseMotion(keys)!, &ctx)
        }
        XCTAssertEqual(a("abc", 999, "0"), 0)
        XCTAssertEqual(a("ab\ncd", 999, "k"), 0)
        XCTAssertNil(a("", 5, "w"))
    }

    // core/crates/vim/src/motion.rs::tests::mark_motions_parse_and_apply
    func testMarkMotions() {
        XCTAssertEqual(parseMotion("'a")?.motion, .markToLine("a"))
        XCTAssertEqual(parseMotion("`a")?.motion, .markToExact("a"))
        XCTAssertEqual(parseMotion("''")?.motion, .markToLine("'"))
        let text = "l1\n  l2\nl3"
        var ctx = MotionContext()
        ctx.marks["a"] = (1, 0)
        let toLine = parseMotion("'a")!
        XCTAssertEqual(toLine.effect(ctx), .linewise)
        XCTAssertEqual(applyMotion(text, 0, toLine, &ctx), 5)
        let exact = parseMotion("`a")!
        XCTAssertEqual(exact.effect(ctx), .exclusive)
        XCTAssertEqual(applyMotion(text, 0, exact, &ctx), 3)
        XCTAssertNil(applyMotion(text, 0, parseMotion("'z")!, &ctx))
        ctx.marks["b"] = (99, 3)
        XCTAssertEqual(applyMotion(text, 0, parseMotion("`b")!, &ctx), 9)
    }

    // core/crates/vim/src/motion.rs::tests::opens_folds_on_land table
    func testOpensFoldsOnLand() {
        XCTAssertTrue(opensFoldsOnLand(.markToLine("a")))
        XCTAssertTrue(opensFoldsOnLand(.markToExact("a")))
        XCTAssertTrue(opensFoldsOnLand(.percent))
        for m in [Motion.down, .up, .wordForward, .wordBackward, .firstLine, .lastLine,
                  .paragraphForward, .lineEnd] {
            XCTAssertFalse(opensFoldsOnLand(m))
        }
    }
}

final class OperatorModuleTests: XCTestCase {
    private func ctx() -> MotionContext { MotionContext() }
    private func objRange(_ text: String, _ cursor: Int, _ keys: String, _ count: Int) -> (Int, Int)? {
        let spec = TextObjectSpec.parse(keys)!.0
        return rangeForTextObject(toChars(text), cursor, spec, count).map { ($0.start, $0.end) }
    }

    // core/crates/vim/src/operator.rs::tests::word_range_clamps_cursor_at_eof
    func testWordRangeClampsCursorAtEof() {
        let chars = toChars("abcd")
        XCTAssertEqual(wordRange(chars, 4, big: false, outer: false, count: 1)?.0, 0)
        XCTAssertEqual(wordRange(chars, 4, big: false, outer: false, count: 1)?.1, 4)
        XCTAssertEqual(wordRange(chars, Int.max, big: false, outer: false, count: 1)?.0, 0)
        XCTAssertNil(wordRange([], 0, big: false, outer: false, count: 1))
    }

    // core/crates/vim/src/operator.rs::tests::dw_deletes_word_and_space
    func testDwDeletesWordAndSpace() {
        var c = ctx()
        let out = applyOperatorMotion("hello world", 0, .delete, parseMotion("w")!, &c, 4)!
        XCTAssertEqual(out.text, "world")
        XCTAssertEqual(out.content?.text, "hello ")
    }

    // core/crates/vim/src/operator.rs::tests::dw_at_last_word_stops_at_eol
    func testDwAtLastWord() {
        var c = ctx()
        let out = applyOperatorMotion("hello world\nnext", 6, .delete, parseMotion("w")!, &c, 4)!
        XCTAssertEqual(out.text, "hello \nnext")
        XCTAssertEqual(out.cursor, 5)
    }

    // core/crates/vim/src/operator.rs::tests::right_motion_clamped_at_line_end_includes_last_char
    func testRightMotionClamped() {
        var c = ctx()
        let yankLast = applyOperatorMotion("ab", 1, .yank, parseMotion("l")!, &c, 4)!
        XCTAssertEqual(yankLast.content?.text, "b")
        var c2 = ctx()
        let delLast = applyOperatorMotion("ab", 1, .delete, parseMotion("l")!, &c2, 4)!
        XCTAssertEqual(delLast.text, "a")
        XCTAssertEqual(delLast.content?.text, "b")
        var c3 = ctx()
        let yank2 = applyOperatorMotion("ab", 0, .yank, parseMotion("2l")!, &c3, 4)!
        XCTAssertEqual(yank2.content?.text, "ab")
        var c4 = ctx()
        let del2 = applyOperatorMotion("abx", 0, .delete, parseMotion("2l")!, &c4, 4)!
        XCTAssertEqual(del2.text, "x")
        var c5 = ctx()
        let yankMid = applyOperatorMotion("ab", 0, .yank, parseMotion("l")!, &c5, 4)!
        XCTAssertEqual(yankMid.content?.text, "a")
        var c6 = ctx()
        XCTAssertNil(applyOperatorMotion("a\n\nb", 2, .delete, parseMotion("l")!, &c6, 4))
    }

    // core/crates/vim/src/operator.rs::tests::counted_motion_for_operator
    func testCountedMotionForOperator() {
        var c = ctx()
        let out = applyOperatorMotion("a b c d e f", 0, .delete, parseMotion("4w")!, &c, 4)
        XCTAssertEqual(out?.text, "e f")
    }

    // core/crates/vim/src/operator.rs::tests::dd_and_linewise_motion
    func testDDAndLinewiseMotion() {
        let range = linewiseRange("one\ntwo\nthree", 0, 2)
        let out = applyOperator("one\ntwo\nthree", 0, .delete, range, 4)
        XCTAssertEqual(out.text, "three")
        XCTAssertEqual(out.content?.kind, .linewise)
        XCTAssertEqual(out.content?.text, "one\ntwo")
        var c = ctx()
        let out2 = applyOperatorMotion("one\ntwo\nthree", 4, .delete, parseMotion("j")!, &c, 4)!
        XCTAssertEqual(out2.text, "one")
    }

    // core/crates/vim/src/operator.rs::tests::dd_last_line_drops_dangling_newline
    func testDDLastLine() {
        let out = applyOperator("a\nb", 2, .delete, linewiseRange("a\nb", 2, 1), 4)
        XCTAssertEqual(out.text, "a")
        XCTAssertEqual(out.cursor, 0)
    }

    // core/crates/vim/src/operator.rs::tests::inclusive_end_and_find
    func testInclusiveEndAndFind() {
        var c = ctx()
        let out = applyOperatorMotion("hello world", 0, .delete, parseMotion("e")!, &c, 4)!
        XCTAssertEqual(out.text, " world")
        XCTAssertNil(parseMotion("f"))
        var c2 = ctx()
        let out2 = applyOperatorMotion("hello world", 0, .delete, parseMotion("fo")!, &c2, 4)!
        XCTAssertEqual(out2.text, " world")
    }

    // core/crates/vim/src/operator.rs::tests::text_objects_word
    func testTextObjectsWord() {
        let inner = TextObjectSpec(kind: .word, outer: false)
        let out = applyOperatorTextObject("hello world", 1, .delete, inner, 1, 4)!
        XCTAssertEqual(out.text, " world")
        let outer = TextObjectSpec(kind: .word, outer: true)
        XCTAssertEqual(applyOperatorTextObject("hello world", 1, .delete, outer, 1, 4)?.text, "world")
        let big = TextObjectSpec(kind: .bigWord, outer: true)
        XCTAssertEqual(applyOperatorTextObject("hello world", 1, .delete, big, 1, 4)?.text, "world")
    }

    // core/crates/vim/src/operator.rs::tests::text_objects_quote_and_bracket
    func testQuoteAndBracketObjects() {
        let q = TextObjectSpec(kind: .quote("\""), outer: false)
        XCTAssertEqual(applyOperatorTextObject("say \"hi there\" ok", 6, .delete, q, 1, 4)?.text, "say \"\" ok")
        let inner = TextObjectSpec(kind: .bracket("("), outer: false)
        XCTAssertEqual(applyOperatorTextObject("f(a, b) g", 3, .delete, inner, 1, 4)?.text, "f() g")
        let outer = TextObjectSpec(kind: .bracket("("), outer: true)
        XCTAssertEqual(applyOperatorTextObject("f(a, b) g", 3, .delete, outer, 1, 4)?.text, "f g")
        XCTAssertEqual(applyOperatorTextObject("f(g(a))", 4, .delete, inner, 2, 4)?.text, "f()")
    }

    // core/crates/vim/src/operator.rs::tests::quote_text_objects_skip_escaped_quotes
    func testEscapedQuotes() {
        let text = "\"a\\\"b\" rest"
        let inner = TextObjectSpec(kind: .quote("\""), outer: false)
        XCTAssertEqual(applyOperatorTextObject(text, 4, .delete, inner, 1, 4)?.text, "\"\" rest")
        XCTAssertEqual(applyOperatorTextObject(text, 1, .delete, inner, 1, 4)?.text, "\"\" rest")
        XCTAssertEqual(applyOperatorTextObject(text, 5, .delete, inner, 1, 4)?.text, "\"\" rest")
        let text2 = "\"a\\\\\" b"
        XCTAssertEqual(applyOperatorTextObject(text2, 1, .delete, inner, 1, 4)?.text, "\"\" b")
    }

    // core/crates/vim/src/operator.rs::tests::bracket_text_object_count_clamps_to_outermost_pair
    func testBracketCountClamps() {
        for count in [1, 2, 5] {
            XCTAssertTrue(objRange("f(a, b) g", 3, "i(", count)! == (2, 6))
            XCTAssertTrue(objRange("f(a, b) g", 3, "a(", count)! == (1, 7))
        }
        let inner = TextObjectSpec(kind: .bracket("("), outer: false)
        XCTAssertEqual(applyOperatorTextObject("f(a, b) g", 3, .delete, inner, 5, 4)?.text, "f() g")
        XCTAssertTrue(objRange("f(g(a))", 4, "i(", 5)! == (2, 6))
        XCTAssertTrue(objRange("f(g(a))", 4, "a(", 5)! == (1, 7))
        XCTAssertTrue(objRange("x = [1, 2];", 5, "i[", 4)! == (5, 9))
        XCTAssertTrue(objRange("(a) b", 1, "i(", 3)! == (1, 2))
        XCTAssertNil(objRange("plain text", 2, "i(", 3))
    }

    // core/crates/vim/src/operator.rs::tests::text_object_paragraph
    func testTextObjectParagraph() {
        let spec = TextObjectSpec(kind: .paragraph, outer: false)
        XCTAssertEqual(applyOperatorTextObject("one\ntwo\n\nthree", 1, .delete, spec, 1, 4)?.text, "\nthree")
    }

    // core/crates/vim/src/operator.rs::tests::indent_shift
    func testIndentShift() {
        let out = applyOperator("a\nb", 0, .indentRight, linewiseRange("a\nb", 0, 2), 4)
        XCTAssertEqual(out.text, "    a\n    b")
        let out2 = applyOperator("    a\n  b", 0, .indentLeft, linewiseRange("    a\n  b", 0, 2), 4)
        XCTAssertEqual(out2.text, "a\nb")
    }

    // core/crates/vim/src/operator.rs::tests::equal_operator_is_format_noop
    func testEqualOperatorNoop() {
        let text = "void f() {\n        x=1;\n        y=2;\n}"
        XCTAssertFalse(Operator.equal.modifiesText)
        let out = applyOperator(text, 19, .equal, linewiseRange(text, 19, 2), 4)
        XCTAssertEqual(out.text, text)
        XCTAssertFalse(out.changed)
        XCTAssertNil(out.content)
        XCTAssertFalse(out.enterInsert)
        var c = ctx()
        let out2 = applyOperatorMotion("one two three", 4, .equal, parseMotion("w")!, &c, 4)!
        XCTAssertEqual(out2.text, "one two three")
        XCTAssertEqual(out2.cursor, 4)
        XCTAssertFalse(out2.changed)
        let spec = TextObjectSpec(kind: .paragraph, outer: false)
        let out3 = applyOperatorTextObject(text, 19, .equal, spec, 1, 4)!
        XCTAssertEqual(out3.text, text)
        XCTAssertFalse(out3.changed)
    }

    // core/crates/vim/src/operator.rs::tests::case_operators
    func testCaseOperators() {
        var c = ctx()
        let out = applyOperatorMotion("hello WORLD", 0, .uppercase, parseMotion("w")!, &c, 4)!
        XCTAssertEqual(out.text, "HELLO WORLD")
        let spec = TextObjectSpec(kind: .word, outer: false)
        XCTAssertEqual(applyOperatorTextObject("HELLO world", 1, .lowercase, spec, 1, 4)?.text, "hello world")
    }

    // core/crates/vim/src/operator.rs::tests::yank_cursor_rules
    func testYankCursorRules() {
        let spec = TextObjectSpec(kind: .quote("\""), outer: false)
        let out = applyOperatorTextObject("say \"hello world\" loudly", 4, .yank, spec, 1, 4)!
        XCTAssertEqual(out.cursor, 5)
        let out2 = applyOperator("one\ntwo\nthree", 6, .yank, linewiseRange("one\ntwo\nthree", 6, 1), 4)
        XCTAssertEqual(out2.cursor, 6)
        let pspec = TextObjectSpec(kind: .paragraph, outer: false)
        let out3 = applyOperatorTextObject("first para\nsecond\n\nnext para", 14, .yank, pspec, 1, 4)!
        XCTAssertEqual(out3.cursor, 0)
    }

    // core/crates/vim/src/operator.rs::tests::yank_does_not_change_text
    func testYankDoesNotChange() {
        var c = ctx()
        let out = applyOperatorMotion("hello world", 0, .yank, parseMotion("w")!, &c, 4)!
        XCTAssertEqual(out.text, "hello world")
        XCTAssertFalse(out.changed)
        XCTAssertEqual(out.content?.text, "hello ")
    }

    // core/crates/vim/src/operator.rs::tests::mini_ai_parse
    func testMiniAIParse() {
        XCTAssertEqual(TextObjectSpec.parse("iq")?.0.kind, .anyQuote)
        XCTAssertEqual(TextObjectSpec.parse("ab")?.0.kind, .anyBracket)
        XCTAssertEqual(TextObjectSpec.parse("ib")?.0.kind, .anyBracket)
        XCTAssertEqual(TextObjectSpec.parse("i(")?.0.kind, .bracket("("))
    }

    // core/crates/vim/src/operator.rs::tests::mini_ai_any_quote
    func testMiniAIAnyQuote() {
        let t = "x = \"hello\" + 'world' end"
        XCTAssertTrue(objRange(t, 6, "iq", 1)! == (5, 10))
        XCTAssertTrue(objRange(t, 6, "aq", 1)! == (4, 11))
        XCTAssertTrue(objRange(t, 16, "aq", 1)! == (14, 21))
        XCTAssertTrue(objRange(t, 12, "iq", 1)! == (15, 20))
        XCTAssertTrue(objRange(t, 4, "iq", 1)! == (5, 10))
        XCTAssertTrue(objRange("run `make build` now", 6, "iq", 1)! == (5, 15))
        XCTAssertNil(objRange("plain text", 2, "iq", 1))
        XCTAssertNil(objRange(t, 24, "iq", 1))
        XCTAssertTrue(objRange(t, 12, "iq", 2)! == (15, 20))
    }

    // core/crates/vim/src/operator.rs::tests::mini_ai_any_bracket
    func testMiniAIAnyBracket() {
        let t = "f(a, (b, c), d)"
        XCTAssertTrue(objRange(t, 6, "ib", 1)! == (6, 10))
        XCTAssertTrue(objRange(t, 6, "ab", 1)! == (5, 11))
        XCTAssertTrue(objRange(t, 6, "ib", 2)! == (2, 14))
        XCTAssertTrue(objRange(t, 2, "ib", 1)! == (2, 14))
        let d = "cfg = {key: [1, 2], other: 3}"
        XCTAssertTrue(objRange(d, 16, "ib", 1)! == (13, 17))
        XCTAssertTrue(objRange(d, 8, "ab", 1)! == (6, 29))
        XCTAssertNil(objRange(t, 0, "ib", 1))
    }

    // core/crates/vim/src/operator.rs::tests::argtextobj_ranges
    func testArgTextobjRanges() {
        XCTAssertEqual(TextObjectSpec.parse("ia")?.0.kind, .argument)
        XCTAssertTrue(TextObjectSpec.parse("aa")?.0.outer == true)
        let t = "result = compute(alpha, beta, gamma)"
        XCTAssertTrue(objRange(t, 25, "ia", 1)! == (24, 28))
        XCTAssertTrue(objRange(t, 18, "ia", 1)! == (17, 22))
        XCTAssertTrue(objRange(t, 25, "aa", 1)! == (24, 30))
        XCTAssertTrue(objRange(t, 18, "aa", 1)! == (17, 24))
        XCTAssertTrue(objRange(t, 31, "aa", 1)! == (29, 35))
        XCTAssertTrue(objRange(t, 22, "ia", 1)! == (17, 22))
        XCTAssertTrue(objRange("outer(inner(x, y), z)", 15, "ia", 1)! == (15, 16))
        let q = "log(\"value, with comma\", other)"
        XCTAssertTrue(objRange(q, 26, "ia", 1)! == (25, 30))
        XCTAssertTrue(objRange(q, 6, "ia", 1)! == (4, 23))
        XCTAssertTrue(objRange("point = {x: 10, y: 20}", 11, "ia", 1)! == (9, 14))
        XCTAssertTrue(objRange("f(alpha)", 3, "aa", 1)! == (2, 7))
        XCTAssertNil(objRange("alpha beta", 2, "ia", 1))
        XCTAssertNil(objRange(t, 0, "ia", 1))
    }

    // core/crates/vim/src/operator.rs::tests::reversed_op_range_operates_on_ordered_bounds
    func testReversedRange() {
        let text = "start Foo middle foo FOO end foo"
        let chars = toChars(text)
        let range = OpRange(start: 29, end: 17, kind: .charwise)
        XCTAssertEqual(range.normalized().start, 17)
        XCTAssertEqual(range.normalized().end, 29)
        XCTAssertEqual(range.content(chars).text, "foo FOO end ")
        XCTAssertFalse(range.isLarge(chars))
        XCTAssertEqual(range.lines(chars).0, 0)
        XCTAssertEqual(range.lines(chars).1, 0)
        let out = applyOperator(text, 17, .delete, range, 4)
        XCTAssertEqual(out.text, "start Foo middle foo")
        XCTAssertEqual(out.cursor, 17)
        XCTAssertEqual(out.content?.text, "foo FOO end ")
        let out2 = applyOperator("hello world", 0, .uppercase, range, 4)
        XCTAssertEqual(out2.text, "hello world")
    }
}
