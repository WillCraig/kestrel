// Ports of vim integration tests: select_mode, crlf, move_line,
// plugin_gates, mapping_bypass, sneak, easymotion_labels, surround_dot,
// ex module tests and fold_effects selected behaviours.
import XCTest

@testable import KestrelVim

final class SelectModeTests: XCTestCase {
    private func st(_ t: String) -> VimState { VimState(t) }

    // core/crates/vim/tests/select_mode.rs::gh_selects_char_and_typing_replaces
    func testGhSelectsCharAndTypingReplaces() {
        let s = st("hello world")
        s.feed("gh")
        XCTAssertEqual(s.mode, .select)
        XCTAssertEqual(s.visualSelections(), [0..<1])
        s.feed("l")
        XCTAssertEqual(s.text, "lello world")
        XCTAssertEqual(s.mode, .insert)
        s.feed("l<Esc>")
        XCTAssertEqual(s.text, "llello world")
        XCTAssertEqual(s.mode, .normal)
        XCTAssertEqual(s.cursor, 1)
        XCTAssertEqual(s.registers.get(.unnamed)?.text, "h")
    }

    // core/crates/vim/tests/select_mode.rs::gh_digits_and_letters_all_type
    func testGhDigitsAndLettersType() {
        let s = st("hello world")
        s.feed("gh2x<Esc>")
        XCTAssertEqual(s.text, "2xello world")
        XCTAssertEqual(s.mode, .normal)
    }

    // core/crates/vim/tests/select_mode.rs::gh_backspace_and_enter_replace
    func testGhBackspaceEnter() {
        let s = st("hello world")
        s.feed("gh<BS>")
        XCTAssertEqual(s.text, "ello world")
        XCTAssertEqual(s.mode, .insert)
        s.feed("h<Esc>")
        XCTAssertEqual(s.text, "hello world")
        let s2 = st("hello world")
        s2.feed("gh<CR>xy<Esc>")
        XCTAssertEqual(s2.text, "\nxyello world")
        XCTAssertEqual(s2.cursor, 2)
    }

    // core/crates/vim/tests/select_mode.rs::gh_linewise_and_toggle_to_visual
    func testGhLinewiseAndToggle() {
        let s = st("one two\nthree four")
        s.feed("gHall")
        XCTAssertEqual(s.text, "allthree four")
        s.feed("<Esc>")
        XCTAssertEqual(s.mode, .normal)
        let s2 = st("hello world")
        s2.feed("gh<C-G>ld")
        XCTAssertEqual(s2.text, "llo world")
        XCTAssertEqual(s2.mode, .normal)
        let s3 = st("one\ntwo\nthree")
        s3.feed("gH<C-G>jd")
        XCTAssertEqual(s3.text, "three")
    }

    // core/crates/vim/tests/select_mode.rs::visual_ctrl_g_enters_select_preserving_selection
    func testVisualCtrlGEntersSelect() {
        let s = st("hello world")
        s.feed("vll<C-G>")
        XCTAssertEqual(s.mode, .select)
        XCTAssertEqual(s.visualSelections(), [0..<3])
        s.feed("xy<Esc>")
        XCTAssertEqual(s.text, "xylo world")
        XCTAssertEqual(s.cursor, 1)
    }

    // core/crates/vim/tests/select_mode.rs::block_select_typing_replaces_each_segment
    func testBlockSelectTypingReplaces() {
        let s = st("abcd\nefgh\nijkl")
        s.feed("<C-V>jj<C-G>")
        XCTAssertEqual(s.mode, .selectBlock)
        XCTAssertEqual(s.visualSelections(), [0..<1, 5..<6, 10..<11])
        s.feed("x")
        XCTAssertEqual(s.mode, .insert)
        s.feed("<Esc>")
        XCTAssertEqual(s.text, "xbcd\nxfgh\nxjkl")
        XCTAssertEqual(s.mode, .normal)
    }

    // core/crates/vim/tests/select_mode.rs::select_typing_is_one_undo_and_dot_repeats
    func testSelectTypingUndoDot() {
        let s = st("hello world")
        s.feed("ghx<Esc>")
        XCTAssertEqual(s.text, "xello world")
        s.feed("u")
        XCTAssertEqual(s.text, "hello world")
        let s2 = st("hello\nworld")
        s2.feed("ghx<Esc>j.")
        XCTAssertEqual(s2.text, "xello\nxorld")
    }

    // core/crates/vim/tests/select_mode.rs::select_escape_returns_to_normal_and_gv_remembers
    func testSelectEscapeGv() {
        let s = st("hello world")
        s.feed("gh<Esc>")
        XCTAssertEqual(s.mode, .normal)
        XCTAssertTrue(s.visualSelections().isEmpty)
        s.feed("gv")
        XCTAssertEqual(s.mode, .visual)
        XCTAssertEqual(s.visualSelections(), [0..<1])
    }

    // core/crates/vim/tests/select_mode.rs::map_scope_tracks_mode_for_smap_dispatch
    func testMapScopeTracksMode() {
        let s = st("hello world")
        XCTAssertEqual(s.mapScope(), "n")
        s.feed("d")
        XCTAssertEqual(s.mapScope(), "o")
        s.feed("<Esc>")
        XCTAssertEqual(s.mapScope(), "n")
        s.feed("gh")
        XCTAssertEqual(s.mapScope(), "s")
        s.feed("<C-G>")
        XCTAssertEqual(s.mapScope(), "x")
        s.feed("<Esc>i")
        XCTAssertEqual(s.mapScope(), "i")
    }

    // core/crates/vim/tests/select_mode.rs::transition_toggles_select_and_visual
    func testTransitionTogglesSelectVisual() {
        XCTAssertEqual(transition(mode: .visual, key: "<C-G>"), .select)
        XCTAssertEqual(transition(mode: .selectLine, key: "<C-G>"), .visualLine)
        XCTAssertEqual(transition(mode: .selectBlock, key: "escape"), .normal)
    }
}

final class CrlfBehaviorTests: XCTestCase {
    private func run(_ text: String, _ keys: String) -> VimState {
        let s = VimState(text)
        s.feed(keys)
        return s
    }

    // core/crates/vim/tests/crlf.rs
    func testCrlfDollarLandsOnContent() { XCTAssertEqual(run("ab\r\ncd\r\n", "$").cursor, 1) }
    func testCrlfAppendDoesNotSplit() {
        XCTAssertEqual(run("ab\r\ncd\r\n", "A!<Esc>").text, "ab!\r\ncd\r\n")
    }
    func testCrlfDPreserves() { XCTAssertEqual(run("ab\r\ncd\r\n", "D").text, "\r\ncd\r\n") }
    func testCrlfXAtEol() { XCTAssertEqual(run("ab\r\ncd\r\n", "$x").text, "a\r\ncd\r\n") }
    func testCrlfDwOnlyWord() { XCTAssertEqual(run("ab\r\ncd\r\n", "dw").text, "\r\ncd\r\n") }
    func testCrlfDD() { XCTAssertEqual(run("ab\r\ncd\r\n", "dd").text, "cd\r\n") }
    func testCrlfXEmptyLineNoop() { XCTAssertEqual(run("\r\nab\r\n", "x").text, "\r\nab\r\n") }
    func testCrlfWLandsNextLine() { XCTAssertEqual(run("ab\r\ncd\r\n", "w").cursor, 4) }
    func testCrlfBLandsPrev() {
        let s = VimState("ab\r\ncd\r\n")
        s.setCursor(4)
        s.feed("b")
        XCTAssertEqual(s.cursor, 0)
    }
    func testCrlfELandsContent() { XCTAssertEqual(run("ab\r\ncd\r\n", "e").cursor, 1) }
    func testCrlfOOpensLine() { XCTAssertEqual(run("ab\r\ncd\r\n", "o").text, "ab\r\n\r\ncd\r\n") }
    func testCrlfOOpensAbove() { XCTAssertEqual(run("ab\r\ncd\r\n", "O").text, "\r\nab\r\ncd\r\n") }
    func testCrlfAAtEol() { XCTAssertEqual(run("ab\r\ncd\r\n", "$a!<Esc>").text, "ab!\r\ncd\r\n") }
    func testCrlfCPreserves() {
        XCTAssertEqual(run("ab cd\r\n", "wChello<Esc>").text, "ab hello\r\n")
    }
    func testCrlfJJoins() { XCTAssertEqual(run("ab\r\ncd\r\n", "J").text, "ab cd\r\n") }
    func testCrlfROnEmptyNoop() { XCTAssertEqual(run("\r\nab\r\n", "rx").text, "\r\nab\r\n") }
    func testCrlfTildeAtEol() { XCTAssertEqual(run("ab\r\ncd\r\n", "$~").text, "aB\r\ncd\r\n") }
    func testCrlfOTyping() {
        XCTAssertEqual(run("ab\r\ncd\r\n", "oX<Esc>").text, "ab\r\nX\r\ncd\r\n")
        XCTAssertEqual(run("ab\r\ncd\r\n", "OX<Esc>").text, "X\r\nab\r\ncd\r\n")
    }
    func testCrlfWordObjectEmptyLineNoop() {
        XCTAssertEqual(run("\r\nab\r\n", "diw").text, "\r\nab\r\n")
        XCTAssertEqual(run("\r\nab\r\n", "daw").text, "\r\nab\r\n")
    }
    func testCrlfVipHead() {
        let s = run("ab\r\ncd\r\n", "vip")
        XCTAssertEqual(s.cursor, 4)
        XCTAssertEqual(s.mode, .visualLine)
    }
    func testCrlfInsertCr() {
        XCTAssertEqual(run("ab\r\ncd\r\n", "li<CR>X<Esc>").text, "a\r\nXb\r\ncd\r\n")
    }
    func testCrlfInsertBs() {
        XCTAssertEqual(run("ab\r\ncd\r\n", "ji<BS>X<Esc>").text, "abXcd\r\n")
    }
    func testCrlfInsertArrows() {
        let s = VimState("ab\r\ncd\r\n")
        s.setCursor(4)
        s.feed("i<Left>X<Esc>")
        XCTAssertEqual(s.text, "abX\r\ncd\r\n")
        let s2 = VimState("ab\r\ncd\r\n")
        s2.setCursor(1)
        s2.feed("a<Right>X<Esc>")
        XCTAssertEqual(s2.text, "ab\r\nXcd\r\n")
    }
    func testCrlfDDLastLine() { XCTAssertEqual(run("ab\r\ncd\r\n", "jdd").text, "ab") }
    func testCrlfCCKeepsCrlf() {
        XCTAssertEqual(run("ab\r\ncd\r\n", "cc!<Esc>").text, "!\r\ncd\r\n")
    }
    func testCrlfExDeleteLastLine() { XCTAssertEqual(run("ab\r\ncd", ":2d<CR>").text, "ab") }
    func testLoneCrAtEof() {
        XCTAssertEqual(run("ab\r", "$").cursor, 2)
        XCTAssertEqual(run("ab\r", "A!<Esc>").text, "ab\r!")
    }
}

final class MoveLineBehaviorTests: XCTestCase {
    private func st(_ t: String) -> VimState { VimState(t) }

    // core/crates/vim/tests/move_line.rs::alt_notation_roundtrips
    func testAltNotationRoundtrips() {
        XCTAssertEqual(parseKeys("<A-j>"), [.alt("j")])
        XCTAssertEqual(parseKeys("<M-k>"), [.alt("k")])
        XCTAssertEqual(parseKeys(Key.alt("j").notation), [.alt("j")])
    }

    // core/crates/vim/tests/move_line.rs::normal_move_down_up_follows_cursor
    func testNormalMoveDownUp() {
        let s = st("one\ntwo\nthree")
        s.feed("j<A-j>")
        XCTAssertEqual(s.text, "one\nthree\ntwo")
        XCTAssertEqual(s.cursor, 10)
        s.feed("<A-k>")
        XCTAssertEqual(s.text, "one\ntwo\nthree")
        XCTAssertEqual(s.cursor, 4)
        XCTAssertEqual(s.mode, .normal)
    }

    // core/crates/vim/tests/move_line.rs::count_moves_multiple_lines_clamped
    func testCountMovesClamped() {
        let s = st("one\ntwo\nthree\nfour")
        s.feed("2<A-j>")
        XCTAssertEqual(s.text, "two\nthree\none\nfour")
        s.feed("9<A-j>")
        XCTAssertEqual(s.text, "two\nthree\nfour\none")
        let atBottom = s.text
        s.feed("<A-j>")
        XCTAssertEqual(s.text, atBottom)
    }

    // core/crates/vim/tests/move_line.rs::edge_noop_has_no_undo_entry
    func testEdgeNoopNoUndo() {
        let s = st("one\ntwo")
        s.feed("<A-k>")
        XCTAssertEqual(s.text, "one\ntwo")
        XCTAssertFalse(s.modified)
        s.feed("u")
        XCTAssertEqual(s.text, "one\ntwo")
    }

    // core/crates/vim/tests/move_line.rs::move_is_undoable_and_dot_repeatable
    func testMoveUndoDot() {
        let s = st("one\ntwo\nthree\nfour")
        s.feed("<A-j>u")
        XCTAssertEqual(s.text, "one\ntwo\nthree\nfour")
        let s2 = st("one\ntwo\nthree\nfour")
        s2.feed("<A-j>.")
        XCTAssertEqual(s2.text, "two\nthree\none\nfour")
        let s3 = st("one\ntwo\nthree\nfour")
        s3.feed("<A-j>2.")
        XCTAssertEqual(s3.text, "two\nthree\nfour\none")
    }

    // core/crates/vim/tests/move_line.rs::visual_moves_selected_lines_and_reselects
    func testVisualMovesSelectedLines() {
        let s = st("one\ntwo\nthree")
        s.feed("Vj<A-j>")
        XCTAssertEqual(s.text, "three\none\ntwo")
        XCTAssertEqual(s.mode, .visualLine)
        XCTAssertEqual(s.visualSelections(), [6..<13])
        s.feed("<A-k>")
        XCTAssertEqual(s.text, "one\ntwo\nthree")
        XCTAssertEqual(s.mode, .visualLine)
        XCTAssertEqual(s.visualSelections(), [0..<7])
    }

    // core/crates/vim/tests/move_line.rs::insert_moves_line_and_stays_in_insert
    func testInsertMovesLine() {
        let s = st("one\ntwo")
        s.feed("iX<A-j>Y<Esc>")
        XCTAssertEqual(s.text, "two\nXYone")
        XCTAssertEqual(s.mode, .normal)
    }

    // core/crates/vim/tests/move_line.rs::select_moves_line_and_stays_in_select
    func testSelectMovesLine() {
        let s = st("one\ntwo\nthree")
        s.feed("jgh<A-j>")
        XCTAssertEqual(s.text, "one\nthree\ntwo")
        XCTAssertEqual(s.mode, .select)
        s.feed("x<Esc>")
        XCTAssertEqual(s.text, "one\nthree\nxwo")
        let s2 = st("one\ntwo\nthree")
        s2.feed("<C-V>j<C-G><A-j>")
        XCTAssertEqual(s2.text, "three\none\ntwo")
        XCTAssertEqual(s2.mode, .selectBlock)
    }
}

final class PluginGateTests: XCTestCase {
    private func withPlugins(_ text: String, _ rc: String) -> VimState {
        let s = VimState(text)
        let diags = s.loadIdeavimrc(rc)
        XCTAssertTrue(diags.isEmpty, "\(diags)")
        return s
    }

    // core/crates/vim/tests/plugin_gates.rs::commentary_gate_off_by_default_and_on_with_set
    func testCommentaryGate() {
        let s = VimState("let x = 1;\nlet y = 2;")
        s.feed("gcc")
        XCTAssertEqual(s.text, "let x = 1;\nlet y = 2;")
        s.feed("gcw")
        XCTAssertEqual(s.text, "let x = 1;\nlet y = 2;")
        s.feed("Vjgc")
        XCTAssertEqual(s.text, "let x = 1;\nlet y = 2;")
        s.feed("<Esc>")
        let s2 = withPlugins("let x = 1;\nlet y = 2;", "set commentary\n")
        s2.feed("gcc")
        XCTAssertEqual(s2.text, "// let x = 1;\nlet y = 2;")
        s2.feed("gcc")
        XCTAssertEqual(s2.text, "let x = 1;\nlet y = 2;")
    }

    // core/crates/vim/tests/plugin_gates.rs::surround_gate_off_by_default_and_on_with_set
    func testSurroundGate() {
        let s = VimState("say hello there friend")
        s.setCursor(4)
        s.feed("y")
        s.feed("s")
        XCTAssertEqual(s.text, "say hello there friend")
        s.feed("w")
        XCTAssertEqual(s.cursor, 10)
        let s2 = VimState("say \"hello\" there")
        s2.setCursor(5)
        s2.feed("d")
        s2.feed("s")
        XCTAssertEqual(s2.text, "say \"hello\" there")
        let s3 = VimState("say hello there")
        s3.setCursor(4)
        s3.feed("vll")
        s3.feed("S")
        XCTAssertEqual(s3.text, "say hello there")
        s3.feed("<Esc>")
        let s4 = withPlugins("say hello there friend", "set surround\n")
        s4.setCursor(4)
        s4.feed("ysiw\"")
        XCTAssertEqual(s4.text, "say \"hello\" there friend")
        let s5 = withPlugins("say hello there friend", "set surround\n")
        s5.setCursor(4)
        s5.feed("gsaiw\"")
        XCTAssertEqual(s5.text, "say \"hello\" there friend")
    }

    // core/crates/vim/tests/plugin_gates.rs::mini_ai_gate_off_by_default_and_on_with_set
    func testMiniAIGate() {
        let s = VimState("x = \"hello\" + 'world' end")
        s.setCursor(6)
        s.feed("diq")
        XCTAssertEqual(s.text, "x = \"hello\" + 'world' end")
        let s2 = withPlugins("x = \"hello\" + 'world' end", "set mini-ai\n")
        s2.setCursor(6)
        s2.feed("diq")
        XCTAssertEqual(s2.text, "x = \"\" + 'world' end")
        let s3 = withPlugins("cfg = {key: [1, 2], other: 3}", "set mini-ai\n")
        s3.setCursor(16)
        s3.feed("dib")
        XCTAssertEqual(s3.text, "cfg = {key: [], other: 3}")
    }

    // core/crates/vim/tests/plugin_gates.rs::mini_ai_off_ib_ab_fall_back_to_classic_parens
    func testMiniAIOffParenFallback() {
        let s = VimState("f(a, [b, c], d)")
        s.setCursor(6)
        s.feed("dib")
        XCTAssertEqual(s.text, "f()")
        let s2 = VimState("cfg = {key: [1, 2], other: 3}")
        s2.setCursor(16)
        s2.feed("dib")
        XCTAssertEqual(s2.text, "cfg = {key: [1, 2], other: 3}")
        let s3 = VimState("f(a, [b, c], d)")
        s3.setCursor(6)
        s3.feed("vib")
        XCTAssertEqual(s3.visualSelections(), [2..<14])
    }

    // core/crates/vim/tests/plugin_gates.rs::set_no_plugin_at_runtime_disables_gestures
    func testRuntimeSetNoPlugin() {
        let s = VimState("let x = 1;\nlet y = 2;")
        _ = s.loadShippedIdeavimrc()
        s.feed("gcc")
        XCTAssertEqual(s.text, "// let x = 1;\nlet y = 2;")
        s.feed(":set nocommentary<CR>")
        XCTAssertFalse(s.options.commentary)
        s.feed("gcc")
        XCTAssertEqual(s.text, "// let x = 1;\nlet y = 2;")
        s.feed("<Esc>")
        s.feed(":set commentary<CR>")
        s.feed("gcc")
        XCTAssertEqual(s.text, "let x = 1;\nlet y = 2;")
        let s2 = VimState("x = \"hello\" end")
        _ = s2.loadShippedIdeavimrc()
        s2.setCursor(5)
        s2.feed(":set nomini-ai<CR>")
        XCTAssertFalse(s2.options.miniAI)
        s2.feed("diq")
        XCTAssertEqual(s2.text, "x = \"hello\" end")
    }

    // core/crates/vim/tests/plugin_gates.rs::argtextobj_gate_off_by_default_and_on_with_set
    func testArgtextobjGate() {
        let s = VimState("f(a, b, c)")
        s.setCursor(4)
        s.feed("dia")
        XCTAssertEqual(s.text, "f(a, b, c)")
        s.feed("daa")
        XCTAssertEqual(s.text, "f(a, b, c)")
        s.feed("via")
        XCTAssertEqual(s.visualSelections(), [4..<5])
        s.feed("<Esc>")
        let s2 = withPlugins("f(a, b, c)", "set argtextobj\n")
        s2.setCursor(4)
        s2.feed("dia")
        XCTAssertEqual(s2.text, "f(a, , c)")
        let s3 = withPlugins("f(a, b, c) g", "set argtextobj\n")
        s3.setCursor(4)
        s3.feed("via")
        XCTAssertEqual(s3.visualSelections(), [5..<6])
        let s4 = withPlugins("f(a, b, c)", "set surround\n")
        s4.setCursor(4)
        s4.feed("ysia\"")
        XCTAssertEqual(s4.text, "f(a, b, c)")
        let s5 = VimState("f(a, b, c)")
        _ = s5.loadShippedIdeavimrc()
        s5.setCursor(4)
        s5.feed("dia")
        XCTAssertEqual(s5.text, "f(a, , c)")
        s5.feed("u")
        s5.feed(":set noargtextobj<CR>")
        XCTAssertFalse(s5.options.argtextobj)
        s5.feed("dia")
        XCTAssertEqual(s5.text, "f(a, b, c)")
        s5.feed(":set argtextobj<CR>")
        s5.feed("dia")
        XCTAssertEqual(s5.text, "f(a, , c)")
    }
}

final class MappingBypassTests: XCTestCase {
    // core/crates/vim/tests/mapping_bypass.rs::bracket_second_char_is_literal_under_mapping
    func testBracketSecondCharLiteral() {
        let text = "{\n  a;\n  if {\n    b;\n  }\n}\n{\n  c;\n}"
        let s = VimState(text)
        s.loadIdeavimrc("nmap { G\n")
        s.setCursor(16)
        s.feed("[{")
        XCTAssertEqual(s.cursor, 12)
    }

    // core/crates/vim/tests/mapping_bypass.rs::mark_set_and_jump_names_are_literal_under_mapping
    func testMarkNamesLiteral() {
        let s = VimState("one\ntwo\nthree\nfour")
        s.loadIdeavimrc("nmap c G\n")
        s.feed("jmc")
        s.feed("gg")
        XCTAssertEqual(s.cursor, 0)
        s.feed("'c")
        XCTAssertEqual(s.cursor, 4)
    }

    // core/crates/vim/tests/mapping_bypass.rs::zz_second_char_is_literal_under_mapping
    func testZQSecondCharLiteral() {
        let s = VimState("one\ntwo\nthree")
        s.loadIdeavimrc("nmap Q G\n")
        let fx = s.feed("ZQ")
        XCTAssertTrue(fx.contains(.quit))
        XCTAssertEqual(s.cursor, 0)
    }

    // core/crates/vim/tests/mapping_bypass.rs::mark_name_c_works_under_shipped_ideavimrc
    func testMarkCShipped() {
        let s = VimState("one\ntwo\nthree\nfour")
        XCTAssertTrue(s.loadShippedIdeavimrc().isEmpty)
        s.feed("jmc")
        s.feed("gg")
        s.feed("'c")
        XCTAssertEqual(s.cursor, 4)
    }
}

final class SneakStateTests: XCTestCase {
    private func sneak(_ t: String) -> VimState {
        let s = VimState(t)
        s.setSneak(true)
        return s
    }

    // core/crates/vim/tests/sneak.rs::disabled_by_default_s_and_capital_s_unchanged
    func testDisabledByDefault() {
        let s = VimState("hello world")
        XCTAssertFalse(s.sneakEnabledValue())
        s.feed("sbye<Esc>")
        XCTAssertEqual(s.text, "byeello world")
        let s2 = VimState("one\ntwo\nthree")
        s2.feed("Snew<Esc>")
        XCTAssertEqual(s2.text, "new\ntwo\nthree")
    }

    // core/crates/vim/tests/sneak.rs::forward_backward_and_repeat
    func testForwardBackwardRepeat() {
        let s = sneak("hello world hello")
        s.feed("slo")
        XCTAssertEqual(s.cursor, 3)
        s.feed(";")
        XCTAssertEqual(s.cursor, 15)
        s.feed(",")
        XCTAssertEqual(s.cursor, 3)
        s.feed(";")
        XCTAssertEqual(s.cursor, 15)
        let s2 = sneak("hello world hello")
        s2.setCursor(16)
        s2.feed("Slo")
        XCTAssertEqual(s2.cursor, 15)
        s2.feed(";")
        XCTAssertEqual(s2.cursor, 3)
        s2.feed(",")
        XCTAssertEqual(s2.cursor, 15)
    }

    // core/crates/vim/tests/sneak.rs::counts_jump_to_nth_match
    func testCountsJumpNth() {
        let s = sneak("hello world hello")
        s.feed("2slo")
        XCTAssertEqual(s.cursor, 15)
        let s2 = sneak("hello world hello")
        s2.setCursor(16)
        s2.feed("2Slo")
        XCTAssertEqual(s2.cursor, 3)
    }

    // core/crates/vim/tests/sneak.rs::no_match_keeps_cursor_and_clears_pending
    func testNoMatchKeepsCursor() {
        let s = sneak("hello world")
        s.feed("szz")
        XCTAssertEqual(s.cursor, 0)
        XCTAssertEqual(s.text, "hello world")
        s.feed("slo")
        XCTAssertEqual(s.cursor, 3)
        s.feed("s<Esc>l")
        XCTAssertEqual(s.cursor, 4)
    }

    // core/crates/vim/tests/sneak.rs::operators_forward_inclusive_backward_exclusive
    func testOperatorsForwardBackward() {
        let s = sneak("hello world")
        s.feed("dslo")
        XCTAssertEqual(s.text, " world")
        XCTAssertEqual(s.cursor, 0)
        let s2 = sneak("aa bb aa bb aa")
        s2.setCursor(12)
        s2.feed("dSaa")
        XCTAssertEqual(s2.text, "aa bb aa")
        XCTAssertEqual(s2.cursor, 6)
        let s3 = sneak("hello world")
        s3.feed("csloX<Esc>")
        XCTAssertEqual(s3.text, "X world")
        XCTAssertEqual(s3.cursor, 0)
    }

    // core/crates/vim/tests/sneak.rs::operator_sneak_dot_repeats
    func testOperatorSneakDot() {
        let s = sneak("hello world\nfoo lox")
        s.feed("dslo")
        XCTAssertEqual(s.text, " world\nfoo lox")
        s.feed("j.")
        XCTAssertEqual(s.text, " world\nx")
    }

    // core/crates/vim/tests/sneak.rs::visual_extends_to_match
    func testVisualExtends() {
        let s = sneak("hello world hello")
        s.feed("vslo")
        XCTAssertEqual(s.visualSelections(), [0..<4])
        s.feed("d")
        XCTAssertEqual(s.text, "o world hello")
    }

    // core/crates/vim/tests/sneak.rs::find_motion_supersedes_sneak_repeat
    func testFindSupersedesSneakRepeat() {
        let s = sneak("ab.ab.ab.")
        s.feed("sab")
        XCTAssertEqual(s.cursor, 3)
        s.feed("fb;")
        XCTAssertEqual(s.cursor, 7)
    }

    // core/crates/vim/tests/sneak.rs::set_sneak_option_gates_engine
    func testOptionGatesSneak() {
        let s = VimState("hello hello")
        XCTAssertTrue(s.loadIdeavimrc("set sneak\n").isEmpty)
        XCTAssertTrue(s.sneakEnabledValue())
        s.feed("slo")
        XCTAssertEqual(s.cursor, 3)
        let s2 = VimState("hello hello")
        _ = s2.loadIdeavimrc("\n")
        XCTAssertFalse(s2.sneakEnabledValue())
    }

    // core/crates/vim/tests/sneak.rs::sneak_jumps_under_shipped_ideavimrc_mappings
    func testSneakUnderShippedMappings() {
        let s = VimState("aXbXcXdXe\n")
        XCTAssertTrue(s.loadShippedIdeavimrc().isEmpty)
        s.setSneak(true)
        s.feed("sXc")
        XCTAssertEqual(s.cursor, 3)
        let s2 = VimState("aXbXcXdXc\n")
        XCTAssertTrue(s2.loadShippedIdeavimrc().isEmpty)
        s2.feed(":set sneak<CR>")
        XCTAssertTrue(s2.sneakEnabledValue())
        s2.feed("sXc")
        XCTAssertEqual(s2.cursor, 3)
        s2.feed(";")
        XCTAssertEqual(s2.cursor, 7)
    }

    // core/crates/vim/tests/sneak.rs::disabling_sneak_restores_substitute
    func testDisablingSneakRestoresSubstitute() {
        let s = sneak("hello world")
        s.feed("slo")
        XCTAssertEqual(s.cursor, 3)
        s.setSneak(false)
        s.feed("sbye<Esc>")
        XCTAssertEqual(s.text, "helbyeo world")
    }
}

final class EasymotionLabelStateTests: XCTestCase {
    private func em(_ t: String) -> VimState {
        let s = VimState(t)
        s.setSneak(true)
        s.setEasymotionOverlay(true)
        return s
    }

    // core/crates/vim/tests/easymotion_labels.rs
    func testOverlayOffLandsFirst() {
        let s = VimState("hello world hello world hello")
        s.setSneak(true)
        XCTAssertFalse(s.easymotionOverlayEnabled())
        s.feed("slo")
        XCTAssertEqual(s.cursor, 3)
        XCTAssertFalse(s.easymotionPending())
        XCTAssertTrue(s.easymotionLabels().isEmpty)
    }
    func testTypedSneakLabelsAndLands() {
        let s = em("hello world hello world hello")
        s.feed("slo")
        XCTAssertTrue(s.easymotionPending())
        XCTAssertEqual(s.cursor, 0)
        XCTAssertEqual(
            s.easymotionLabels().map { [$0.label, "\($0.offset)"] },
            [["a", "3"], ["s", "15"], ["d", "27"]])
        s.feed("s")
        XCTAssertEqual(s.cursor, 15)
        XCTAssertFalse(s.easymotionPending())
        let s2 = em("hello world hello world hello")
        s2.feed("sloa")
        XCTAssertEqual(s2.cursor, 3)
    }
    func testEscCancels() {
        let s = em("hello world hello")
        s.feed("slo<Esc>")
        XCTAssertFalse(s.easymotionPending())
        XCTAssertEqual(s.cursor, 0)
        s.feed("l")
        XCTAssertEqual(s.cursor, 1)
    }
    func testUnknownLabelCancels() {
        let s = em("hello world hello")
        s.feed("sloz")
        XCTAssertFalse(s.easymotionPending())
        XCTAssertEqual(s.cursor, 0)
    }
    func testSingleMatchImmediate() {
        let s = em("hello world")
        s.feed("slo")
        XCTAssertEqual(s.cursor, 3)
        XCTAssertFalse(s.easymotionPending())
    }
    func testNoMatchNeverPends() {
        let s = em("hello world")
        s.feed("szz")
        XCTAssertEqual(s.cursor, 0)
        XCTAssertFalse(s.easymotionPending())
    }
    func testBackwardAndCountsFirstMatch() {
        let s = em("hello world hello")
        s.setCursor(16)
        s.feed("Slo")
        XCTAssertEqual(s.cursor, 15)
        XCTAssertFalse(s.easymotionPending())
        let s2 = em("hello world hello world hello")
        s2.feed("2slo")
        XCTAssertTrue(s2.easymotionPending())
        XCTAssertEqual(s2.cursor, 0)
        s2.feed("a")
        XCTAssertEqual(s2.cursor, 3)
    }
    func testOperatorDeletesToLabel() {
        let s = em("aa bb aa bb aa cc")
        s.feed("dsaa")
        XCTAssertTrue(s.easymotionPending())
        s.feed("a")
        XCTAssertEqual(s.text, " bb aa cc")
        XCTAssertEqual(s.cursor, 0)
        let s2 = em("aa bb aa bb aa cc")
        s2.feed("dsaas")
        XCTAssertEqual(s2.text, " cc")
    }
    func testVisualExtendsEscStaysVisual() {
        let s = em("hello world hello")
        s.feed("vslo")
        XCTAssertTrue(s.easymotionPending())
        s.feed("s")
        XCTAssertEqual(s.cursor, 15)
        XCTAssertEqual(s.visualSelections(), [0..<16])
        let s2 = em("hello world hello")
        s2.feed("vslo<Esc>")
        XCTAssertFalse(s2.easymotionPending())
        XCTAssertEqual(s2.mode, .visual)
        XCTAssertEqual(s2.cursor, 0)
    }
    func testTurningOffDropsPending() {
        let s = em("hello world hello")
        s.feed("slo")
        XCTAssertTrue(s.easymotionPending())
        s.setEasymotionOverlay(false)
        XCTAssertFalse(s.easymotionPending())
    }
    func testBeginEasymotionEntry() {
        let s = VimState("one two one two one")
        let r = s.beginEasymotion(.twoChar, "on")
        XCTAssertEqual(r, .pending)
        XCTAssertEqual(s.cursor, 0)
        s.feed("s")
        XCTAssertEqual(s.cursor, 16)
        let s2 = VimState("hello world")
        s2.setSneak(true)
        s2.setEasymotionOverlay(true)
        s2.feed("vslo")
        s2.feed("s")
        XCTAssertEqual(s2.mode, .visual)
    }
}

final class SurroundDotTests: XCTestCase {
    private func st(_ t: String) -> VimState {
        let s = VimState(t)
        s.loadIdeavimrc("set surround\n")
        return s
    }
    // core/crates/vim/tests/surround_dot.rs
    func testPlainYsDot() {
        let s = st("hello world\nfoo bar")
        s.feed("ysw\"")
        XCTAssertEqual(s.text, "\"hello\" world\nfoo bar")
        s.feed("j0.")
        XCTAssertEqual(s.text, "\"hello\" world\n\"foo\" bar")
    }
    func testGsaMotionDot() {
        let s = st("hello world\nfoo bar")
        s.feed("gsaw\"")
        XCTAssertEqual(s.text, "\"hello\" world\nfoo bar")
        s.feed("j0.")
        XCTAssertEqual(s.text, "\"hello\" world\n\"foo\" bar")
    }
    func testGsaTextObjectDot() {
        let s = st("hello world\nfoo bar")
        s.feed("gsaiw\"")
        XCTAssertEqual(s.text, "\"hello\" world\nfoo bar")
        s.feed("j0.")
        XCTAssertEqual(s.text, "\"hello\" world\n\"foo\" bar")
    }
    func testGsaCountDot() {
        let s = st("aa bb cc\ndd ee ff")
        s.feed("2gsaw\"")
        XCTAssertEqual(s.text, "\"aa bb\" cc\ndd ee ff")
        s.feed("j0.")
        XCTAssertEqual(s.text, "\"aa bb\" cc\n\"dd ee\" ff")
    }
    func testGsaTrimsTrailingBlank() {
        let s = st("say hello there friend")
        s.feed("wgsa2w\"")
        XCTAssertEqual(s.text, "say \"hello there\" friend")
    }
    func testGsaDisplayMotionDot() {
        let s = VimState("abcdefghij\nklmnopqrst")
        s.loadIdeavimrc("set wrap\nset surround\n")
        s.setWrapWidth(4)
        s.feed("gsagj\"")
        let after = s.text
        XCTAssertTrue(after.hasPrefix("\""), "\(after)")
        s.feed("j0.")
        let dotted = s.text
        XCTAssertNotEqual(dotted, after)
        XCTAssertTrue(dotted.contains("\"klmn"), "\(dotted)")
    }
}

final class ExModuleTests: XCTestCase {
    private func run(_ text: String, _ cmd: String, cursor: Int = 0, marks: [(Character, Int)] = [])
        -> ExOutcome
    {
        var search = SearchState(options: SearchOptions())
        let parsed = try! parseEx(cmd)
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil, marks: marks, shiftwidth: 4)
        return executeEx(text, cursor, &search, parsed, ctx)
    }

    private func runAt(_ text: String, _ cmd: String, cursor: Int, shiftwidth: Int) -> ExOutcome {
        var search = SearchState(options: SearchOptions())
        let parsed = try! parseEx(cmd)
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: shiftwidth)
        return executeEx(text, cursor, &search, parsed, ctx)
    }

    private func parseErrorMessage(_ cmd: String) -> String? {
        do {
            _ = try parseEx(cmd)
            return nil
        } catch {
            return (error as? VimError)?.message ?? "\(error)"
        }
    }

    // core/crates/vim/src/ex.rs::tests::substitute_global_and_single
    func testSubstituteGlobalAndSingle() {
        XCTAssertEqual(run("foo bar foo", ":s/foo/x/").text, "x bar foo")
        XCTAssertEqual(run("foo bar foo", ":s/foo/x/g").text, "x bar x")
        XCTAssertEqual(run("foo bar foo", ":%s/foo/x/").text, "x bar foo")
        let out = run("foo bar foo\nfoo baz", ":%s/foo/qux/g")
        XCTAssertEqual(out.text, "qux bar qux\nqux baz")
        XCTAssertEqual(out.substituted, 3)
        let out1 = run("foo bar foo", ":s/foo/qux/")
        XCTAssertEqual(out1.text, "qux bar foo")
        let out2 = run("foo bar foo\nfoo baz", ":2s/foo/qux/")
        XCTAssertEqual(out2.text, "foo bar foo\nqux baz")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_cursor_lands_on_last_changed_line
    func testSubstituteCursorLandsLastChangedLine() {
        let out = run("foo bar\nfoo baz foo", ":%s/foo/x/")
        XCTAssertEqual(out.text, "x bar\nx baz foo")
        XCTAssertEqual(out.cursor, 6)
        let out2 = run("  foo bar\n  foo baz foo", ":%s/foo/x/")
        XCTAssertEqual(out2.text, "  x bar\n  x baz foo")
        XCTAssertEqual(out2.cursor, 10)
        let out3 = run("foo\nx\nfoo\nfoo", ":2,3s/foo/Y/")
        XCTAssertEqual(out3.text, "foo\nx\nY\nfoo")
        XCTAssertEqual(out3.cursor, 6)
    }

    // core/crates/vim/src/ex.rs::tests::substitute_single_with_multibyte_after_second_match
    func testSubstituteMultibyte() {
        XCTAssertEqual(run("éé x x", ":s/x/y/").text, "éé y x")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_flags
    func testSubstituteFlags() {
        let out = run("FOO foo", ":s/foo/bar/gi")
        XCTAssertEqual(out.text, "bar bar")
        let out2 = run("foo foo", ":s/foo/bar/gn")
        XCTAssertEqual(out2.text, "foo foo")
        XCTAssertEqual(out2.substituted, 2)
        XCTAssertEqual(out2.message, "2")
        let out3 = run("foo foo", ":s/zzz/bar/")
        XCTAssertEqual(out3.message, "E486: Pattern not found: zzz")
        let out4 = run("foo foo", ":s/zzz/bar/e")
        XCTAssertNil(out4.message)
    }

    // core/crates/vim/src/ex.rs::tests::substitute_dollar_matches_before_crlf
    func testSubstituteDollarCrlf() {
        let out = run("foo\r\nbar\r\n", ":%s/foo$/BAZ/")
        XCTAssertEqual(out.text, "BAZ\r\nbar\r\n")
        XCTAssertEqual(out.substituted, 1)
        let out2 = run("foo\r\nfoo\r\n", ":%s/^foo$/x/g")
        XCTAssertEqual(out2.text, "x\r\nx\r\n")
        XCTAssertEqual(out2.substituted, 2)
        let out3 = run("foo\r\n", ":%s/\\r//g")
        XCTAssertEqual(out3.text, "foo\r\n")
        XCTAssertEqual(out3.message, "E486: Pattern not found: \\r")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_groups_and_ampersand
    func testSubstituteGroupsAmpersand() {
        XCTAssertEqual(run("abc", #":s/\(a\)\(b\)/\2\1/"#).text, "bac")
        XCTAssertEqual(run("abc", ":s/b/[&]/").text, "a[b]c")
        XCTAssertEqual(run("abc", #":s/b/\&/"#).text, "a&c")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_empty_pattern_reuses_search
    func testSubstituteEmptyPattern() {
        var search = SearchState(options: SearchOptions())
        try! search.setPattern("foo", .forward)
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil, marks: [], shiftwidth: 4)
        let cmd = try! parseEx(":s//bar/")
        let out = executeEx("foo foo", 0, &search, cmd, ctx)
        XCTAssertEqual(out.text, "bar foo")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_sets_search_register
    func testSubstituteSetsSearchRegister() {
        var search = SearchState(options: SearchOptions())
        let cmd = try! parseEx(":s/foo/bar/")
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil, marks: [], shiftwidth: 4)
        _ = executeEx("foo", 0, &search, cmd, ctx)
        XCTAssertEqual(search.pattern, "foo")
    }

    // core/crates/vim/src/ex.rs::tests::goto_lines
    func testGotoLines() {
        XCTAssertEqual(run("one\ntwo\nthree", ":2").cursor, 4)
        XCTAssertEqual(run("one\ntwo\nthree", ":$").cursor, 8)
        XCTAssertEqual(run("  one\ntwo", ":1").cursor, 2)
        XCTAssertEqual(run("one\ntwo", ":99").message, "E16: Invalid range")
    }

    // core/crates/vim/src/ex.rs::tests::quit_guards_modified
    func testQuitGuardsModified() {
        var search = SearchState(options: SearchOptions())
        let cmd = try! parseEx(":q")
        let ctx = ExContext(
            filename: nil, modified: true, lastSubstitute: nil, marks: [], shiftwidth: 4)
        let out = executeEx("x", 0, &search, cmd, ctx)
        XCTAssertEqual(out.message, "E37: No write since last change (add ! to override)")
        let cmd2 = try! parseEx(":q!")
        let out2 = executeEx("x", 0, &search, cmd2, ctx)
        XCTAssertEqual(out2.effects, [.quit])
    }

    // core/crates/vim/src/ex.rs::tests::noh_clears_highlight_keeps_pattern
    func testNoh() {
        var search = SearchState(options: SearchOptions(hlsearch: true))
        try! search.setPattern("foo", .forward)
        let cmd = try! parseEx(":noh")
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil, marks: [], shiftwidth: 4)
        let out = executeEx("foo", 0, &search, cmd, ctx)
        XCTAssertFalse(search.highlightActive())
        XCTAssertEqual(search.pattern, "foo")
        XCTAssertEqual(out.effects, [.clearHighlight])
    }

    // core/crates/vim/src/ex.rs::tests::delete_parses_and_executes
    func testDeleteParsesExecutes() {
        let out = run("one\ntwo\nthree", ":2d")
        XCTAssertEqual(out.text, "one\nthree")
        XCTAssertEqual(out.cursor, 4)
        XCTAssertEqual(out.deleted?.0, .unnamed)
        XCTAssertEqual(out.deleted?.1, "two")
        let out2 = run("one\ntwo\nthree", ":3d")
        XCTAssertEqual(out2.text, "one\ntwo")
        XCTAssertEqual(out2.deleted?.1, "three")
        let out3 = run("one\ntwo", ":%d")
        XCTAssertEqual(out3.text, "")
        XCTAssertEqual(out3.deleted?.1, "one\ntwo")
        let out4 = run("a\nb\nc\nd", ":2,3d")
        XCTAssertEqual(out4.text, "a\nd")
        XCTAssertEqual(out4.deleted?.1, "b\nc")
        let parsed = try! parseEx(":d a")
        if case .delete(_, let reg) = parsed { XCTAssertEqual(reg, .named("a")) } else { XCTFail() }
    }

    // core/crates/vim/src/ex.rs::tests::join_parses_and_executes
    func testJoinParsesExecutes() {
        XCTAssertEqual(run("one\ntwo\nthree", ":1,2j").text, "one two\nthree")
        XCTAssertEqual(run("one\ntwo", ":1,2j!").text, "onetwo")
        for name in ["j", "jo", "joi", "join"] {
            if case .join = try! parseEx(":1,3\(name)") {} else { XCTFail(name) }
        }
        if case .join(let range?, true) = try! parseEx(":1,3join!") {
            XCTAssertEqual(range.start.base, .absolute(1))
            XCTAssertEqual(range.end.base, .absolute(3))
        } else {
            XCTFail()
        }
        let text = "one two\n  three\nfour\n  five six."
        let out = run(text, ":1,3j")
        XCTAssertEqual(out.text, "one two three four\n  five six.")
        XCTAssertEqual(out.cursor, 0)
        XCTAssertNil(out.message)
        XCTAssertEqual(run(text, ":join").text, "one two three\nfour\n  five six.")
        let out2 = run(text, ":2join")
        XCTAssertEqual(out2.text, "one two\n  three four\n  five six.")
        XCTAssertEqual(out2.cursor, 10)
        XCTAssertEqual(run(text, ":%join").text, "one two three four five six.")
        let rev = run(text, ":3,1join")
        XCTAssertEqual(rev.text, text)
        XCTAssertEqual(rev.message, "E493: Backwards range given")
        let out3 = runAt("  aaa\nbbb\nccc", ":1,3join", cursor: 5, shiftwidth: 8)
        XCTAssertEqual(out3.text, "  aaa bbb ccc")
        XCTAssertEqual(out3.cursor, 2)
        XCTAssertEqual(run(text, ":1,3join!").text, "one two  threefour\n  five six.")
        XCTAssertEqual(run(text, ":join!").text, "one two  three\nfour\n  five six.")
        XCTAssertEqual(run("foo \nbar", ":1,2join").text, "foo bar")
        XCTAssertEqual(run("foo  \nbar", ":1,2join").text, "foo  bar")
        XCTAssertEqual(run("foo\t\nbar", ":1,2join").text, "foo\tbar")
        XCTAssertEqual(run("foo\n\nbar", ":1,3join").text, "foo bar")
        XCTAssertEqual(run("foo\n   \nbar", ":1,3join").text, "foo bar")
        XCTAssertEqual(run("\nbar\nbaz", ":1,3join").text, "bar baz")
        XCTAssertEqual(run("foo\n\tbar", ":1,2join").text, "foo bar")
        XCTAssertEqual(run("end.\nnext line", ":1,2join").text, "end.  next line")
        XCTAssertEqual(run("end!\nnext", ":1,2join").text, "end!  next")
        XCTAssertEqual(run("end?\nnext", ":1,2join").text, "end?  next")
        XCTAssertEqual(run("end:\nnext", ":1,2join").text, "end: next")
        XCTAssertEqual(run("end. \nnext", ":1,2join").text, "end.  next")
        XCTAssertEqual(run("end.  \nnext", ":1,2join").text, "end.  next")
        XCTAssertEqual(run("end.\n\nnext", ":1,3join").text, "end. next")
        XCTAssertEqual(run("end.\"\nnext", ":1,2join").text, "end.\" next")
        let lastLine = run("a\nb\nc", ":$join")
        XCTAssertEqual(lastLine.text, "a\nb\nc")
        XCTAssertEqual(lastLine.cursor, 4)
        let mid = runAt("aaa\n  bbb", ":join", cursor: 7, shiftwidth: 8)
        XCTAssertEqual(mid.text, "aaa\n  bbb")
        XCTAssertEqual(mid.cursor, 7)
        let oob = run("a\nb", ":1,999join")
        XCTAssertEqual(oob.text, "a\nb")
        XCTAssertEqual(oob.message, "E16: Invalid range")
    }

    // core/crates/vim/src/ex.rs::tests::shift_parses_and_executes
    func testShiftParsesExecutes() {
        XCTAssertEqual(run("one\ntwo", ":1,2>", cursor: 0).text, "    one\n    two")
        XCTAssertEqual(run("    one\n    two", ":1,2<", cursor: 0).text, "one\ntwo")
        XCTAssertEqual(try! parseEx(":>"), .shift(range: nil, right: true, times: 1))
        if case .shift(_, let right, let times) = try! parseEx(":1,2>>") {
            XCTAssertTrue(right)
            XCTAssertEqual(times, 2)
        } else {
            XCTFail()
        }
        if case .shift(_, let right, let times) = try! parseEx(":<<") {
            XCTAssertFalse(right)
            XCTAssertEqual(times, 2)
        } else {
            XCTFail()
        }
        if case .shift(_, _, let times) = try! parseEx(":> >") {
            XCTAssertEqual(times, 2)
        } else {
            XCTFail()
        }
        if case .unknown = try! parseEx(":1,2>") { XCTFail() } else {}
        XCTAssertEqual(parseErrorMessage(":1,2>foo"), "E488: Trailing characters: foo")
        XCTAssertEqual(parseErrorMessage(":1,2>!"), "E477: No ! allowed")
        XCTAssertEqual(parseErrorMessage(":><"), "E488: Trailing characters: <")
        let out = runAt("foo\n\nbar", ":%>", cursor: 0, shiftwidth: 4)
        XCTAssertEqual(out.text, "    foo\n\n    bar")
        XCTAssertEqual(out.cursor, 13)
        XCTAssertEqual(
            runAt("foo\n   \nbar", ":%>", cursor: 0, shiftwidth: 4).text,
            "    foo\n       \n    bar")
        let out2 = runAt("a\nb", ":>", cursor: 2, shiftwidth: 4)
        XCTAssertEqual(out2.text, "a\n    b")
        XCTAssertEqual(out2.cursor, 6)
        XCTAssertEqual(runAt("foo", ":>>", cursor: 0, shiftwidth: 4).text, "        foo")
        XCTAssertEqual(runAt("a\nb\nc", ":2>", cursor: 0, shiftwidth: 4).text, "a\n    b\nc")
        XCTAssertEqual(
            runAt("foo\nbar", ":1,2>", cursor: 0, shiftwidth: 8).text, "        foo\n        bar")
        let left = runAt("    foo\n  bar\nbaz", ":1,2<", cursor: 0, shiftwidth: 4)
        XCTAssertEqual(left.text, "foo\nbar\nbaz")
        XCTAssertEqual(left.cursor, 4)
        XCTAssertEqual(runAt("  foo", ":<", cursor: 0, shiftwidth: 4).text, "foo")
        XCTAssertEqual(runAt("\tfoo", ":<", cursor: 0, shiftwidth: 4).text, "foo")
        XCTAssertEqual(runAt("        foo", ":<<", cursor: 0, shiftwidth: 4).text, "foo")
        XCTAssertEqual(runAt("   \n  x", ":%<", cursor: 0, shiftwidth: 4).text, "\nx")
        XCTAssertEqual(runAt("foo", ":<", cursor: 0, shiftwidth: 4).text, "foo")
        let rev = runAt("a\nb\nc", ":3,1>", cursor: 0, shiftwidth: 4)
        XCTAssertEqual(rev.text, "a\nb\nc")
        XCTAssertEqual(rev.message, "E493: Backwards range given")
        let oob = runAt("a\nb", ":1,999>", cursor: 0, shiftwidth: 4)
        XCTAssertEqual(oob.text, "a\nb")
        XCTAssertEqual(oob.message, "E16: Invalid range")
        if case .shift(let range?, _, _) = try! parseEx(":1,>") {
            XCTAssertNotNil(range)
        } else {
            XCTFail()
        }
    }

    // core/crates/vim/src/ex.rs::tests::print_parses_and_executes
    func testPrint() {
        let out = run("one\ntwo\nthree", ":2p")
        XCTAssertEqual(out.message, "two")
        XCTAssertEqual(out.cursor, 4)
        for name in ["p", "pr", "pri", "prin", "print"] {
            if case .print = try! parseEx(":2\(name)") {} else { XCTFail(name) }
        }
        XCTAssertEqual(try! parseEx(":printf"), .unknown(name: "printf"))
        if case .print(_, let count?) = try! parseEx(":1,2print 3") {
            XCTAssertEqual(count, 3)
        } else {
            XCTFail()
        }
        XCTAssertThrowsError(try parseEx(":print 0"))
        XCTAssertThrowsError(try parseEx(":1print!"))
        XCTAssertThrowsError(try parseEx(":print 2x"))
        XCTAssertThrowsError(try parseEx(":print foo"))
        let text = "one two\n  three\nfour\n  five six."
        let o1 = run(text, ":1p")
        XCTAssertEqual(o1.text, text)
        XCTAssertEqual(o1.message, "one two")
        XCTAssertEqual(o1.cursor, 0)
        let o2 = run(text, ":print", cursor: 10)
        XCTAssertEqual(o2.message, "  three")
        XCTAssertEqual(o2.cursor, 8)
        let o3 = run(text, ":1,3print")
        XCTAssertEqual(o3.message, "one two\n  three\nfour")
        XCTAssertEqual(o3.cursor, 16)
        let o4 = run(text, ":%print")
        XCTAssertEqual(o4.message, "one two\n  three\nfour\n  five six.")
        XCTAssertEqual(o4.cursor, 21)
        let rev = run(text, ":3,1print")
        XCTAssertEqual(rev.message, "E493: Backwards range given")
        let c1 = run(text, ":print 2", cursor: 0)
        XCTAssertEqual(c1.message, "one two\n  three")
        XCTAssertEqual(c1.cursor, 8)
        let c2 = run(text, ":1,2print 2")
        XCTAssertEqual(c2.message, "  three\nfour")
        XCTAssertEqual(c2.cursor, 16)
        let c3 = run(text, ":3print 99")
        XCTAssertEqual(c3.message, "four\n  five six.")
        XCTAssertEqual(c3.cursor, 21)
        let empty = run("\nx", ":1print")
        XCTAssertEqual(empty.message, "")
        XCTAssertEqual(empty.cursor, 0)
        let oob = run(text, ":999print")
        XCTAssertEqual(oob.text, text)
        XCTAssertEqual(oob.message, "E16: Invalid range")
    }

    // core/crates/vim/src/ex.rs::tests::buffer_delete_parses_count_name_force_and_abbreviations
    // State status accessors mirror the C status JSON fields.
    func testPendingMarkAndTypedCountAccessors() {
        let s = VimState("one two")
        XCTAssertNil(s.pendingMarkValue())
        s.feed("'")
        XCTAssertEqual(s.pendingMarkValue(), "'")
        s.feed("<Esc>")
        XCTAssertNil(s.pendingMarkValue())
        s.feed("`")
        XCTAssertEqual(s.pendingMarkValue(), "`")
        let s2 = VimState("a b c")
        s2.feed("2")
        XCTAssertEqual(s2.typedCount(), 2)
        s2.feed("d")
        XCTAssertNil(s2.typedCount(), "pre-operator count moved into the op context")
        XCTAssertEqual(s2.pendingOperatorValue(), .delete)
        s2.feed("<Esc>")
        XCTAssertNil(s2.pendingOperatorValue())
    }

    func testBufferDeleteParse() {
        XCTAssertEqual(try! parseEx(":bd"), .bufferDelete(range: nil, name: nil, force: false))
        XCTAssertEqual(
            try! parseEx(":2bd"),
            .bufferDelete(
                range: AddressRange(
                    start: LineExpr(base: .absolute(2)), end: LineExpr(base: .absolute(2))),
                name: nil, force: false))
        XCTAssertEqual(
            try! parseEx(":bdelete! foo.txt"),
            .bufferDelete(range: nil, name: "foo.txt", force: true))
        XCTAssertEqual(
            try! parseEx(":%bd"),
            .bufferDelete(
                range: AddressRange(
                    start: LineExpr(base: .absolute(1)), end: LineExpr(base: .dollar)), name: nil,
                force: false))
    }

    // core/crates/vim/src/ex.rs::tests::buffer_window_tab_navigation_parses
    func testBufferNavParses() {
        XCTAssertEqual(try! parseEx(":bn"), .bufferNext)
        XCTAssertEqual(try! parseEx(":bnext"), .bufferNext)
        XCTAssertEqual(try! parseEx(":bp"), .bufferPrevious)
        XCTAssertEqual(try! parseEx(":bfirst"), .bufferFirst)
        XCTAssertEqual(try! parseEx(":blast"), .bufferLast)
        XCTAssertEqual(
            try! parseEx(":buffer foo"), .bufferSwitch(range: nil, name: "foo", force: false))
        XCTAssertEqual(try! parseEx(":split"), .split(vertical: false, path: nil))
        XCTAssertEqual(try! parseEx(":vsplit file"), .split(vertical: true, path: "file"))
        XCTAssertEqual(try! parseEx(":close"), .windowClose)
        XCTAssertEqual(try! parseEx(":only"), .windowOnly)
        XCTAssertEqual(try! parseEx(":tabnext"), .tabNext)
        XCTAssertEqual(try! parseEx(":tabprevious"), .tabPrevious)
        XCTAssertEqual(try! parseEx(":tabfirst"), .tabFirst)
        XCTAssertEqual(try! parseEx(":tablast"), .tabLast)
        for name in ["b", "bu", "buf", "buff", "buffer"] {
            if case .bufferSwitch(_, let n, _) = try! parseEx("\(name) foo.txt") {
                XCTAssertEqual(n, "foo.txt", name)
            } else {
                XCTFail(name)
            }
        }
        if case .bufferSwitch(let range?, _, _) = try! parseEx("2buffer") {
            XCTAssertEqual(range.start.base, .absolute(2))
            XCTAssertEqual(range.start.offset, 0)
        } else {
            XCTFail()
        }
        for name in ["sp", "spl", "split"] {
            XCTAssertEqual(try! parseEx(name), .split(vertical: false, path: nil), name)
        }
        for name in ["vs", "vsp", "vsplit"] {
            XCTAssertEqual(try! parseEx(name), .split(vertical: true, path: nil), name)
        }
        XCTAssertEqual(try! parseEx("split foo.txt"), .split(vertical: false, path: "foo.txt"))
        for name in ["cl", "clo", "close"] {
            XCTAssertEqual(try! parseEx(name), .windowClose, name)
        }
        for name in ["on", "onl", "only"] { XCTAssertEqual(try! parseEx(name), .windowOnly, name) }
        for name in ["tabn", "tabnext"] { XCTAssertEqual(try! parseEx(name), .tabNext, name) }
        for name in ["tabp", "tabprev", "tabprevious"] {
            XCTAssertEqual(try! parseEx(name), .tabPrevious, name)
        }
        for name in ["tabf", "tabfirst"] { XCTAssertEqual(try! parseEx(name), .tabFirst, name) }
        for name in ["tabl", "tablast"] { XCTAssertEqual(try! parseEx(name), .tabLast, name) }
        for cmd in ["2split", "1,2close", "2only", "2tabnext"] {
            XCTAssertThrowsError(try parseEx(cmd), cmd)
        }
        XCTAssertEqual(try! parseEx("2bnext"), .bufferNext)
    }

    // core/crates/vim/src/ex.rs::tests::global_parses
    func testGlobalParse() {
        XCTAssertEqual(
            try! parseEx(":g/foo/d"), .global(range: nil, pattern: "foo", invert: false, cmd: "d"))
        XCTAssertEqual(
            try! parseEx(":v/foo/d"), .global(range: nil, pattern: "foo", invert: true, cmd: "d"))
        if case .global(_, _, let inv, _) = try! parseEx(":g!/foo/d") {
            XCTAssertTrue(inv)
        } else {
            XCTFail()
        }
        if case .global(_, _, _, let c) = try! parseEx(":g/foo/s/a/b/g") {
            XCTAssertEqual(c, "s/a/b/g")
        } else {
            XCTFail()
        }
        if case .global(_, let p, _, _) = try! parseEx(":g/foo\\/x/d") {
            XCTAssertEqual(p, "foo/x")
        } else {
            XCTFail()
        }
        XCTAssertEqual(
            parseErrorMessage(":g foo d"),
            "E146: Regular expressions can't be delimited by letters")
        if case .global(let range?, _, _, _) = try! parseEx(":1,2g/foo/d") {
            XCTAssertNotNil(range)
        } else {
            XCTFail()
        }
    }

    // core/crates/vim/src/ex.rs::tests::global_executes_pure_inner
    func testGlobalExecutes() {
        let out = run("foo\nbar\nfoo", ":g/foo/d")
        XCTAssertEqual(out.text, "bar")
        let o1 = run("foo1\nbar\nfoo2", ":g/foo/s/foo/FOO/g")
        XCTAssertEqual(o1.text, "FOO1\nbar\nFOO2")
        XCTAssertEqual(o1.cursor, 9)
        let o2 = run("foo1\nbar\nfoo2", ":v/foo/d")
        XCTAssertEqual(o2.text, "foo1\nfoo2")
        XCTAssertEqual(o2.deleted?.0, .unnamed)
        XCTAssertEqual(o2.deleted?.1, "bar")
        XCTAssertEqual(run("foo1\nbar\nfoo2", ":g!/foo/d").text, "foo1\nfoo2")
        XCTAssertEqual(run("foo1\nfoo2\nfoo3", ":1,2g/foo/d").text, "foo3")
        XCTAssertEqual(run("foo1\nfoo2\nfoo3", ":2,3g/foo/d").text, "foo1")
        let o3 = run("foobar\nfoo\nbarfoo", ":g/foo/s/bar/XX/")
        XCTAssertEqual(o3.text, "fooXX\nfoo\nXXfoo")
        XCTAssertNil(o3.message)
    }

    // core/crates/vim/src/ex.rs::tests::normal_parses_and_execute_ex_declines
    func testNormalParse() {
        XCTAssertEqual(try! parseEx(":normal dw"), .normal(range: nil, keys: "dw"))
        let out = run("abc", ":normal dw")
        XCTAssertEqual(out.message, "E492: Not an editor command: normal")
        if case .normal(_, let keys) = try! parseEx(":2normal A!") {
            XCTAssertEqual(keys, "A!")
        } else {
            XCTFail()
        }
        if case .normal(_, let keys) = try! parseEx(":normal  ix") {
            XCTAssertEqual(keys, "ix")
        } else {
            XCTFail()
        }
        XCTAssertThrowsError(try parseEx(":normal"))
        let o = run("aa", ":normal A!")
        XCTAssertEqual(o.text, "aa")
        XCTAssertEqual(o.message, "E492: Not an editor command: normal")
    }

    // core/crates/vim/src/ex.rs::tests::unknown_and_bad_flags_error
    func testBadFlagsError() {
        XCTAssertThrowsError(try parseEx(":s/foo/bar/x"))
        XCTAssertEqual(run("foo", ":frobnicate").message, "E492: Not an editor command: frobnicate")
    }
}

final class FoldEffectTests: XCTestCase {
    // core/crates/vim/tests/fold_effects.rs::each_z_fold_command_emits_fold_effect_at_cursor_line
    func testZFoldCommandsEmitEffects() {
        let s = VimState("a\nb\nc")
        let cmds: [(String, String)] = [
            ("zc", "close"), ("zo", "open"), ("za", "toggle"), ("zC", "close_recursive"),
            ("zO", "open_recursive"), ("zA", "toggle_recursive"), ("zv", "open_at_cursor"),
            ("zx", "update"), ("zX", "reset"), ("zm", "fold_more"), ("zr", "fold_less"),
            ("zM", "close_all"), ("zR", "open_all"),
        ]
        for (keys, action) in cmds {
            let fx = s.feed(keys)
            XCTAssertTrue(
                fx.contains {
                    if case .fold(let a, let line, _) = $0 {
                        return a.rawValue == action && line == s.cursorLineForTest()
                    } else {
                        return false
                    }
                }, "\(keys): \(fx)")
        }
    }

    // core/crates/vim/tests/fold_effects.rs::counted_z_fold_consumes_its_count
    func testCountedZFold() {
        let s = VimState("a\nb\nc")
        let fx = s.feed("3zc")
        XCTAssertTrue(
            fx.contains {
                if case .fold(let a, let line, let count) = $0 {
                    return a.rawValue == "close" && line == 0 && count == 3
                }
                return false
            }, "\(fx)")
        XCTAssertNil(s.typedCount())
    }

    // core/crates/vim/tests/fold_effects.rs::unknown_z_command_stays_a_consumed_no_op
    func testUnknownZNoop() {
        let s = VimState("a\nb")
        let fx = s.feed("zq")
        XCTAssertTrue(fx.isEmpty)
        XCTAssertEqual(s.mode, .normal)
    }

    // core/crates/vim/tests/fold_effects.rs::zt_zz_zb_scroll_unchanged_and_emit_no_fold
    func testZScroll() {
        let s = VimState(Array(repeating: "x", count: 30).joined(separator: "\n"))
        s.setPageLines(10)
        s.setCursor(45)
        let fx = s.feed("zt")
        XCTAssertTrue(fx.isEmpty)
        XCTAssertEqual(s.viewportTopValue(), s.cursorLineForTest())
    }
}

extension VimState {
    func cursorLineForTest() -> Int {
        lineOf(toChars(text), cursor)
    }
}
