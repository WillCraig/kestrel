// Ports of mark-adjustment and per-language indent tests from
// core/crates/vim/src/state.rs.
import XCTest

@testable import KestrelVim

final class MarkAdjustTests: XCTestCase {
    private func st(_ text: String) -> VimState { VimState(text) }
    private func messages(_ effects: [VimEffect]) -> [String] {
        effects.compactMap {
            if case .message(let m) = $0 { return m }
            return nil
        }
    }

    // core/crates/vim/src/state.rs::marks_follow_text_when_lines_above_are_deleted
    func testMarksFollowDeletedLines() {
        let s = st("l1\nl2\ntarget\nl4")
        s.feed("jjma")
        s.feed("ggdd")
        XCTAssertEqual(s.text, "l2\ntarget\nl4")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 3, "mark followed 'target' to line 2")
        s.feed("u")
        XCTAssertEqual(s.text, "l1\nl2\ntarget\nl4")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 6, "mark followed 'target' back to line 3")
    }

    // core/crates/vim/src/state.rs::marks_follow_text_when_lines_are_inserted_above
    func testMarksFollowInsertedLines() {
        let s = st("l1\ntarget\nl3")
        s.feed("jma")
        s.feed("ggOinserted<Esc>")
        XCTAssertEqual(s.text, "inserted\nl1\ntarget\nl3")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 12, "mark followed 'target' to line 3")
    }

    // core/crates/vim/src/state.rs::mark_address_after_edit_uses_adjusted_line
    func testMarkAddressAfterEdit() {
        let s = st("l1\nl2\ntarget\nl4")
        s.feed("jjma")
        s.feed("ggdd")
        s.feed("gg:'a,$d<CR>")
        XCTAssertEqual(s.text, "l2")
    }

    // core/crates/vim/src/state.rs::mark_at_replaced_char_stays_at_edit_start
    func testMarkAtReplacedChar() {
        let s = st("abcd")
        s.feed("llma")
        s.feed("rx")
        XCTAssertEqual(s.text, "abxd")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 2)
    }

    // core/crates/vim/src/state.rs::marks_survive_multi_site_substitute
    func testMarksSurviveMultiSiteSubstitute() {
        let s = st("ax\ntarget\nax")
        s.feed("jma")
        s.feed(":%s/a/b/g<CR>")
        XCTAssertEqual(s.text, "bx\ntbrget\nbx")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 3, "mark stays on 't' after :%s/a/b/g")
        s.feed("u")
        XCTAssertEqual(s.text, "ax\ntarget\nax")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 3)
    }

    // core/crates/vim/src/state.rs::marks_survive_multiline_case_operator
    func testMarksSurviveMultilineCaseOperator() {
        let s = st("abc\ndef\nghi")
        s.feed("jllma")
        s.feed("ggVGU")
        XCTAssertEqual(s.text, "ABC\nDEF\nGHI")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 6, "mark stays on 'F'")
    }

    // core/crates/vim/src/state.rs::marks_set_jump_and_context
    func testMarksSetJumpAndContext() {
        let s = st("l1\n  l2\nl3")
        s.feed("jma")
        s.feed("gg")
        s.feed("'a")
        XCTAssertEqual(s.cursor, 5)
        s.feed("gg")
        s.feed("`a")
        XCTAssertEqual(s.cursor, 3)
        let s2 = st("l1\nl2")
        let fx = s2.feed("'z")
        XCTAssertEqual(s2.cursor, 0)
        XCTAssertTrue(fx.isEmpty)
    }

    // core/crates/vim/src/state.rs::mark_operator_and_context_toggle
    func testMarkOperatorAndContextToggle() {
        let s = st("l1\nl2\nl3\nl4")
        s.feed("jjma")
        s.feed("ggd'a")
        XCTAssertEqual(s.text, "l4")
        let s2 = st("abcd\nefgh\nijkl")
        s2.feed("jllma")
        s2.feed("ggd`a")
        XCTAssertEqual(s2.text, "gh\nijkl")
        let s3 = st("l1\nl2\nl3")
        s3.feed("G")
        XCTAssertEqual(s3.cursor, 6)
        s3.feed("''")
        XCTAssertEqual(s3.cursor, 0)
        s3.feed("''")
        XCTAssertEqual(s3.cursor, 6)
    }

    // core/crates/vim/src/state.rs::visual_colon_prefills_range_and_marks
    func testVisualColonPrefillsRangeAndMarks() {
        let s = st("aa aa\nbb bb\ncc cc")
        s.feed("Vj:s/bb/XX/g<CR>")
        XCTAssertEqual(s.text, "aa aa\nXX XX\ncc cc")
        XCTAssertEqual(s.mode, .normal)
        s.feed(":'<,'>s/XX/YY/g<CR>")
        XCTAssertEqual(s.text, "aa aa\nYY YY\ncc cc")
        let s2 = st("aa\nbb")
        s2.feed("Vj:")
        XCTAssertEqual(s2.exInput(), "'<,'>")
        XCTAssertEqual(s2.mode, .visualLine)
        s2.feed("<Esc>")
        XCTAssertEqual(s2.mode, .visualLine)
        s2.feed("<Esc>")
        XCTAssertEqual(s2.mode, .normal)
    }

    // core/crates/vim/src/state.rs::mark_address_in_ex_command
    func testMarkAddressInExCommand() {
        let s = st("l1\nl2 target\nl3")
        s.feed("jma")
        s.feed("gg")
        s.feed(":'as/l2/L2/<CR>")
        XCTAssertEqual(s.text, "l1\nL2 target\nl3")
        XCTAssertEqual(s.cursor, 3)
        let s2 = st("aa\nbb")
        let fx = s2.feed(":'zs/bb/XX/<CR>")
        XCTAssertEqual(s2.text, "aa\nbb")
        XCTAssertTrue(messages(fx).contains("E20: Mark not set"))
    }
}

final class IndentModuleTests: XCTestCase {
    private func st(_ text: String) -> VimState { VimState(text) }

    // core/crates/vim/src/state.rs::filename_derives_shiftwidth_from_language
    func testFilenameDerivesShiftwidth() {
        let s = st("int x;")
        s.setFilename("src/main/java/Day01.java")
        XCTAssertEqual(s.shiftwidthValue(), 4)
        s.feed(">>")
        XCTAssertEqual(s.text, "    int x;")
        s.feed("<<")
        XCTAssertEqual(s.text, "int x;")
        let s2 = st("plugins {}")
        s2.setFilename("build.gradle")
        XCTAssertEqual(s2.shiftwidthValue(), 4)
        let s3 = st("x")
        s3.setFilename("Component.tsx")
        XCTAssertEqual(s3.shiftwidthValue(), 2)
        let s4 = st("x")
        s4.setFilename("notes.txt")
        XCTAssertEqual(s4.shiftwidthValue(), 8)
        s4.feed(">>")
        XCTAssertEqual(s4.text, "        x")
    }

    // core/crates/vim/src/state.rs::explicit_shiftwidth_wins_over_filename_derivation
    func testExplicitShiftwidthWins() {
        let s = st("int x;")
        s.setShiftwidth(2)
        s.setFilename("Day01.java")
        XCTAssertEqual(s.shiftwidthValue(), 2)
        let s2 = st("int x;")
        s2.loadIdeavimrc("set shiftwidth=3\n")
        s2.setFilename("Day01.java")
        XCTAssertEqual(s2.shiftwidthValue(), 3)
        s2.feed(">>")
        XCTAssertEqual(s2.text, "   int x;")
        let s3 = st("int x;")
        s3.setFilename("Day01.java")
        s3.feed(":set shiftwidth=6<CR>")
        XCTAssertEqual(s3.shiftwidthValue(), 6)
        s3.feed(":set number<CR>")
        XCTAssertEqual(s3.shiftwidthValue(), 6)
        s3.feed(">>")
        XCTAssertEqual(s3.text, "      int x;")
    }

    // core/crates/vim/src/state.rs::derived_shiftwidth_survives_unrelated_set
    func testDerivedShiftwidthSurvivesUnrelatedSet() {
        let s = st("int x;")
        s.setFilename("Day01.java")
        s.feed(":set number<CR>")
        XCTAssertEqual(s.shiftwidthValue(), 4)
        s.feed(">>")
        XCTAssertEqual(s.text, "    int x;")
    }

    // core/crates/vim/src/state.rs::newline_below_after_opener_gains_one_shiftwidth_595
    func testNewlineBelowAfterOpener() {
        let s = st(
            "class Day15 {\n\n    static long solve(String data) {\n        return 0;\n    }\n}")
        s.setFilename("Day15.java")
        XCTAssertEqual(s.shiftwidthValue(), 4)
        s.feed("3GoX<Esc>")
        XCTAssertEqual(
            s.text,
            "class Day15 {\n\n    static long solve(String data) {\n        X\n        return 0;\n    }\n}"
        )
        XCTAssertEqual(
            s.cursor, s.text.range(of: "        X")!.lowerBound.utf16Offset(in: s.text) + 8)
        let s2 = st("let xs = vec![")
        s2.setFilename("main.rs")
        s2.feed("oX<Esc>")
        XCTAssertEqual(s2.text, "let xs = vec![\n    X")
        let s3 = st("    static long solve(String data) {")
        s3.setShiftwidth(2)
        s3.setFilename("Day15.java")
        s3.feed("oX<Esc>")
        XCTAssertEqual(s3.text, "    static long solve(String data) {\n      X")
        let s4 = st("\tclass Day15 {\n\t\tstatic long solve(String data) {")
        s4.setFilename("Day15.java")
        s4.feed("joX<Esc>")
        XCTAssertEqual(
            s4.text,
            "\tclass Day15 {\n\t\tstatic long solve(String data) {\n\t\t\tX")
    }

    // core/crates/vim/src/state.rs::newline_above_indents_from_line_above_595
    func testNewlineAboveIndent() {
        let java =
            "class Day15 {\n    static long solve(String data) {\n        return 0;\n    }\n}"
        let s = st(java)
        s.setFilename("Day15.java")
        s.feed("2GOX<Esc>")
        XCTAssertEqual(
            s.text,
            "class Day15 {\n    X\n    static long solve(String data) {\n        return 0;\n    }\n}"
        )
        let s2 = st(java)
        s2.setFilename("Day15.java")
        s2.feed("4GOX<Esc>")
        XCTAssertEqual(
            s2.text,
            "class Day15 {\n    static long solve(String data) {\n        return 0;\n        X\n    }\n}"
        )
        let s3 = st("    static long solve(String data) {\n        return 0;\n    }")
        s3.setFilename("Day15.java")
        s3.feed("OX<Esc>")
        XCTAssertEqual(
            s3.text,
            "    X\n    static long solve(String data) {\n        return 0;\n    }")
    }

    // core/crates/vim/src/state.rs::insert_enter_splits_and_indents_like_editor_595
    func testInsertEnterSplitsAndIndents() {
        let s = st("    static long solve(String data) {")
        s.setFilename("Day15.java")
        s.feed("A<CR>X<Esc>")
        XCTAssertEqual(s.text, "    static long solve(String data) {\n        X")
        let text = "    static long solve(String data) {}"
        let s2 = st(text)
        s2.setFilename("Day15.java")
        s2.setCursor(text.distance(from: text.startIndex, to: text.firstIndex(of: "}")!))
        s2.feed("i<CR>")
        XCTAssertEqual(s2.text, "    static long solve(String data) {\n    }")
        let anchor = s2.text.range(of: "\n    }")!.lowerBound.utf16Offset(in: s2.text) + 5
        XCTAssertEqual(s2.cursor, anchor)
        let text2 = "    hello world"
        let s3 = st(text2)
        s3.setFilename("Day15.java")
        s3.setCursor(text2.distance(from: text2.startIndex, to: text2.firstIndex(of: "w")!))
        s3.feed("i<CR>")
        XCTAssertEqual(s3.text, "    hello \n    world")
        let s4 = st("def f():")
        s4.setFilename("main.py")
        s4.feed("A<CR>X<Esc>")
        XCTAssertEqual(s4.text, "def f():\n    X")
        let s5 = st("    static long solve(String data) {\r\n        return 0;\r\n    }\r\n")
        s5.setFilename("Day15.java")
        s5.feed("A<CR>X<Esc>")
        XCTAssertEqual(
            s5.text,
            "    static long solve(String data) {\r\n        X\r\n        return 0;\r\n    }\r\n")
    }

    // core/crates/vim/src/state.rs::newline_indent_plain_line_copies_and_plain_file_unchanged_595
    func testNewlineIndentPlainLine() {
        let s = st("    static long x;\n    static long y;")
        s.setFilename("Day15.java")
        s.feed("oX<Esc>")
        XCTAssertEqual(s.text, "    static long x;\n    X\n    static long y;")
        let s2 = st("    if (x) {")
        s2.setFilename("notes.txt")
        s2.feed("oX<Esc>")
        XCTAssertEqual(s2.text, "    if (x) {\n    X")
        let s3 = st("    if (x) {")
        s3.feed("oX<Esc>")
        XCTAssertEqual(s3.text, "    if (x) {\n    X")
        let text = "foo {bar}"
        let s4 = st(text)
        s4.setFilename("notes.txt")
        s4.setCursor(text.distance(from: text.startIndex, to: text.firstIndex(of: "{")!) + 1)
        s4.feed("i<CR>")
        XCTAssertEqual(s4.text, "foo {\nbar}")

        // Additive indent-provider hook (Wave 2 work item 5): when set, both
        // newline entry and `=` consult the language provider.
        let s5 = st("x\ny")
        s5.setIndentProvider { ctx in ctx.isEqualReindent ? "  " : "    " }
        s5.feed("oZ<Esc>")
        XCTAssertEqual(s5.text, "x\n    Z\ny")
        let s6 = st("a\n  b\nc")
        s6.setIndentProvider { ctx in ctx.isEqualReindent ? "    " : nil }
        s6.feed("gg=G")
        XCTAssertEqual(s6.text, "    a\n    b\n    c")
    }
}
