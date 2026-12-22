// Ports of core/crates/vim/src/state.rs and
// core/crates/vim/tests/replay.rs replay tests.
import XCTest
@testable import KestrelVim

final class StateReplayTests: XCTestCase {
    private func st(_ text: String) -> VimState { VimState(text) }
    private func stp(_ text: String) -> VimState {
        let s = VimState(text)
        var o = s.options
        o.commentary = true; o.surround = true; o.miniAI = true; o.argtextobj = true
        s.setOptions(o)
        return s
    }
    private func messages(_ effects: [VimEffect]) -> [String] {
        effects.compactMap { if case .message(let m) = $0 { return m }; return nil }
    }

    // core/crates/vim/tests/replay.rs::operators_and_put_roundtrips
    func testOperatorsAndPutRoundtrips() {
        let s = st("hello world\nsecond line")
        s.feed("dw")
        XCTAssertEqual(s.text, "world\nsecond line")
        XCTAssertEqual(s.registers.get(.smallDelete)?.text, "hello ")
        let s2 = st("one\ntwo\nthree")
        s2.feed("dd")
        XCTAssertEqual(s2.text, "two\nthree")
        s2.feed("p")
        XCTAssertEqual(s2.text, "two\none\nthree")
        let s3 = st("hello world\nfoo bar")
        s3.feed("ywj$p")
        XCTAssertEqual(s3.text, "hello world\nfoo barhello ")
        let s4 = st("one\ntwo")
        s4.feed("yyjP")
        XCTAssertEqual(s4.text, "one\none\ntwo")
    }

    // core/crates/vim/tests/replay.rs::counts_multiply_everywhere
    func testCountsMultiplyEverywhere() {
        let s = st("a b c d e f g h")
        s.feed("2d2w")
        XCTAssertEqual(s.text, "e f g h")
        let s2 = st("a b c d e f")
        s2.feed("3dw")
        XCTAssertEqual(s2.text, "d e f")
        let s3 = st("hi there")
        s3.feed("yw3p")
        XCTAssertEqual(s3.text, "hhi hi hi i there")
    }

    // core/crates/vim/tests/replay.rs::plus_minus_underscore_line_motions
    func testPlusMinusUnderscoreMotions() {
        let text = "aa\n  bb\ncc\ndd\n"
        let s = st(text); s.feed("+"); XCTAssertEqual(s.cursor, 5)
        let s2 = st(text); s2.feed("2+"); XCTAssertEqual(s2.cursor, 8)
        let s3 = st(text); s3.feed("j-"); XCTAssertEqual(s3.cursor, 0)
        let s4 = st(text); s4.feed("2j2-"); XCTAssertEqual(s4.cursor, 0)
        let s5 = st("  aa\nbb\ncc\n"); s5.feed("_"); XCTAssertEqual(s5.cursor, 2)
        let s6 = st(text); s6.feed("2_"); XCTAssertEqual(s6.cursor, 5)
        let s7 = st(text); s7.feed("d+"); XCTAssertEqual(s7.text, "cc\ndd\n")
        let s8 = st(text); s8.feed("jd-"); XCTAssertEqual(s8.text, "cc\ndd\n")
        let s9 = st(text); s9.feed("d_"); XCTAssertEqual(s9.text, "  bb\ncc\ndd\n"); XCTAssertEqual(s9.cursor, 2)
        let s10 = st(text); s10.feed("d2_"); XCTAssertEqual(s10.text, "cc\ndd\n")
        let s11 = st("aa\nbb\ncc\ndd\nee\n"); s11.feed("d+."); XCTAssertEqual(s11.text, "ee\n")
        let s12 = st(text); s12.feed("v+"); XCTAssertEqual(s12.visualSelections(), [0..<6])
        let s13 = st("aa\nbb"); s13.feed("G+"); XCTAssertEqual(s13.cursor, 3)
        let s14 = st(text); s14.feed("-"); XCTAssertEqual(s14.cursor, 0)
        let s15 = st(text); s15.feed("<CR>"); XCTAssertEqual(s15.cursor, 5)
        let s16 = st(text); s16.feed("\r"); XCTAssertEqual(s16.cursor, 5)
        let s17 = st(text); s17.feed("2<CR>"); XCTAssertEqual(s17.cursor, 8)
        let s18 = st(text); s18.feed("d<CR>"); XCTAssertEqual(s18.text, "cc\ndd\n")
        let s19 = st(text); s19.feed("v<CR>"); XCTAssertEqual(s19.visualSelections(), [0..<6])
        let s20 = st("aa\n\ncc\n"); s20.feed("+"); XCTAssertEqual(s20.cursor, 3)
        let s21 = st("aa\n   \ncc\n"); s21.feed("+"); XCTAssertEqual(s21.cursor, 5)
        let s22 = st("aa\n   \ncc\n"); s22.feed("j_"); XCTAssertEqual(s22.cursor, 5)
        let s23 = st("aa\nbb\ncc\ndd\nee\n"); s23.feed("2d+"); XCTAssertEqual(s23.text, "dd\nee\n")
    }

    // core/crates/vim/tests/replay.rs::dot_repeat_and_count_replacement
    func testDotRepeatAndCountReplacement() {
        let s = st("hello world\nfoo bar baz")
        s.feed("ciwbye<Esc>j.")
        XCTAssertEqual(s.text, "bye world\nbye bar baz")
        let s2 = st("hello world")
        s2.feed("cwbye<Esc>")
        XCTAssertEqual(s2.text, "bye world")
        let s3 = st("a b c d e f")
        s3.feed("dw2.")
        XCTAssertEqual(s3.text, "d e f")
        let s4 = VimState("a\nb\nc")
        s4.setShiftwidth(2)
        s4.feed(">>j.")
        XCTAssertEqual(s4.text, "  a\n  b\nc")
    }

    // core/crates/vim/tests/replay.rs::registers_named_blackhole_and_clipboard
    func testRegistersNamedBlackholeClipboard() {
        let s = st("hello world")
        s.feed("\"ayw")
        XCTAssertEqual(s.registers.get(.named("a"))?.text, "hello ")
        XCTAssertNil(s.registers.get(.yank0))
        XCTAssertEqual(s.registers.get(.unnamed)?.text, "hello ")
        let s2 = st("hello world")
        s2.feed("\"_dw")
        XCTAssertEqual(s2.text, "world")
        XCTAssertNil(s2.registers.get(.unnamed))
        let s3 = st("hello world\nsecond line")
        s3.registers.setUnnamedplus(true)
        s3.feed("yw")
        XCTAssertEqual(s3.registers.get(.plus)?.text, "hello ")
        (s3.registers.clipboard as? InMemoryClipboard)?.setText(.charwise("external "))
        s3.feed("j0p")
        XCTAssertEqual(s3.text, "hello world\nsexternal econd line")
    }

    // core/crates/vim/tests/replay.rs::simple_delete_and_change_commands
    func testSimpleDeleteAndChange() {
        let s = st("abcdef"); s.feed("3x"); XCTAssertEqual(s.text, "def")
        let s2 = st("abc"); s2.feed("$X"); XCTAssertEqual(s2.text, "ac")
        let s3 = st("hello world"); s3.feed("sbye<Esc>"); XCTAssertEqual(s3.text, "byeello world")
        let s4 = st("one\ntwo\nthree"); s4.feed("Snew<Esc>"); XCTAssertEqual(s4.text, "new\ntwo\nthree")
        let s5 = st("hello world"); s5.feed("D"); XCTAssertEqual(s5.text, "")
        let s6 = st("hello world"); s6.feed("fwCthere<Esc>"); XCTAssertEqual(s6.text, "hello there")
        let s7 = st("abc"); s7.feed("rx"); XCTAssertEqual(s7.text, "xbc")
        let s8 = st("abc def"); s8.feed("~~"); XCTAssertEqual(s8.text, "ABc def")
    }

    // core/crates/vim/tests/replay.rs::visual_ranges_and_operators
    func testVisualRangesAndOperators() {
        let s = st("hello world"); s.feed("vlld"); XCTAssertEqual(s.text, "lo world")
        let s2 = st("hello world"); s2.feed("vllold"); XCTAssertEqual(s2.text, "hlo world")
        let s3 = st("one\ntwo\nthree"); s3.feed("Vjd")
        XCTAssertEqual(s3.text, "three")
        XCTAssertEqual(s3.registers.get(.unnamed)?.kind, .linewise)
        let s4 = st("one\ntwo\n\nthree"); s4.feed(">ip")
        XCTAssertEqual(s4.text, "        one\n        two\n\nthree")
        let s5 = st("hello world"); s5.feed("vldgv")
        XCTAssertEqual(s5.mode, .visual)
        XCTAssertEqual(s5.visualSelections(), [0..<2])
    }

    // core/crates/vim/tests/replay.rs::visual_block_to_multi_cursor_and_insert
    func testVisualBlockToMultiCursorAndInsert() {
        let s = st("abcd\nefgh\nijkl\nmnop"); s.feed("<C-V>j2ld")
        XCTAssertEqual(s.text, "d\nh\nijkl\nmnop")
        let s2 = st("abcd\nefgh\nijkl"); s2.feed("<C-V>jl")
        XCTAssertEqual(s2.visualSelections(), [0..<2, 5..<7])
        XCTAssertEqual(s2.mode, .visualBlock)
        let s3 = st("a\nabcd\nab"); s3.feed("<C-V>jj$d"); XCTAssertEqual(s3.text, "\n\n")
        let s4 = st("abcd\nefgh\nijkl"); s4.feed("<C-V>jjIX<Esc>")
        XCTAssertEqual(s4.text, "Xabcd\nXefgh\nXijkl")
        let s5 = st("a\nabcd\nab"); s5.feed("<C-V>jjA!<Esc>")
        XCTAssertEqual(s5.text, "a   !\nabcd!\nab  !")
    }

    // core/crates/vim/tests/replay.rs::search_sequences
    func testSearchSequences() {
        let s = st("one two one two one")
        s.feed("/two<CR>"); XCTAssertEqual(s.cursor, 4)
        s.feed("n"); XCTAssertEqual(s.cursor, 12)
        s.feed("N"); XCTAssertEqual(s.cursor, 4)
        s.feed("2n"); XCTAssertEqual(s.cursor, 4)
        let s2 = st("one two one two one")
        s2.feed("?one<CR>n")
        XCTAssertEqual(s2.cursor, 8)
        XCTAssertEqual(s2.search.direction, .backward)
        let s3 = VimState("one One ONE one", searchOptions: SearchOptions(ignorecase: true, smartcase: true, wrapscan: true, hlsearch: true, incsearch: false))
        s3.feed("/One<CR>")
        XCTAssertEqual(s3.cursor, 4)
        s3.feed("n")
        XCTAssertEqual(s3.cursor, 4)
        XCTAssertTrue(s3.search.highlightActive())
        s3.feed(":noh<CR>")
        XCTAssertFalse(s3.search.highlightActive())
        XCTAssertEqual(s3.search.pattern, "One")
        let s4 = st("hello world hello world")
        s4.feed("w*"); XCTAssertEqual(s4.cursor, 18)
        s4.feed("#"); XCTAssertEqual(s4.cursor, 6)
        let s5 = VimState("one two", searchOptions: SearchOptions(ignorecase: false, smartcase: false, wrapscan: true, hlsearch: false, incsearch: true))
        s5.feed("/tw")
        XCTAssertEqual(s5.incsearchPreview()?.0, 4)
        XCTAssertEqual(s5.incsearchPreview()?.1, 6)
        s5.feed("<Esc>")
        XCTAssertEqual(s5.cursor, 0)
        XCTAssertNil(s5.searchInput())
    }

    // core/crates/vim/tests/replay.rs::incsearch_accept_lands_like_plain_search
    func testIncsearchAcceptLandsLikePlainSearch() {
        let opts = SearchOptions(ignorecase: false, smartcase: false, wrapscan: true, hlsearch: false, incsearch: true)
        let s = VimState("x x x x x\n", searchOptions: opts)
        s.feed("/x<CR>"); XCTAssertEqual(s.cursor, 2)
        s.feed("3n"); XCTAssertEqual(s.cursor, 8)
        let s2 = VimState("x x x x x\n", searchOptions: opts)
        s2.setCursor(4)
        s2.feed("?x<CR>"); XCTAssertEqual(s2.cursor, 2)
        let s3 = VimState("x\n", searchOptions: opts)
        s3.feed("/x<CR>"); XCTAssertEqual(s3.cursor, 0)
        let nowrap = SearchOptions(ignorecase: false, smartcase: false, wrapscan: false, hlsearch: false, incsearch: true)
        let s4 = VimState("x\n", searchOptions: nowrap)
        let fx = s4.feed("/x<CR>")
        XCTAssertEqual(s4.cursor, 0)
        XCTAssertTrue(fx.contains { if case .message(let m) = $0 { return m.contains("E486") }; return false })
        let s5 = VimState("x x\n", searchOptions: nowrap)
        s5.feed("/x<CR>"); XCTAssertEqual(s5.cursor, 2)
        let s6 = VimState("x x x\n", searchOptions: opts)
        s6.setCursor(1)
        s6.feed("/x")
        XCTAssertEqual(s6.cursor, 2)
        s6.feed("<Esc>")
        XCTAssertEqual(s6.cursor, 1)
        XCTAssertNil(s6.searchInput())
        for inc in [true, false] {
            let o = SearchOptions(ignorecase: false, smartcase: false, wrapscan: true, hlsearch: false, incsearch: inc)
            let a = VimState("x\r\nx\r\nx\r\n", searchOptions: o)
            a.feed("/x$<CR>"); XCTAssertEqual(a.cursor, 3)
            a.feed("n"); XCTAssertEqual(a.cursor, 6)
            let b = VimState("x\r\nx\r\nx\r\n", searchOptions: o)
            b.setCursor(6)
            b.feed("?x$<CR>"); XCTAssertEqual(b.cursor, 3)
        }
    }

    // core/crates/vim/tests/replay.rs::operator_search_dn_wraps
    func testOperatorSearchDnWraps() {
        let s = st("start Foo middle foo FOO end foo")
        s.setCursor(29)
        s.feed("?foo<CR>")
        XCTAssertEqual(s.cursor, 17)
        s.feed("dn")
        XCTAssertEqual(s.text, "start Foo middle foo")
        XCTAssertEqual(s.cursor, 17)
        XCTAssertEqual(s.registers.get(.unnamed)?.text, "foo FOO end ")
        let s2 = st("one two one two")
        s2.setCursor(12)
        s2.feed("/two<CR>"); XCTAssertEqual(s2.cursor, 4)
        s2.feed("dn")
        XCTAssertEqual(s2.text, "one two")
        XCTAssertEqual(s2.cursor, 4)
        XCTAssertEqual(s2.registers.get(.unnamed)?.text, "two one ")
        let s3 = st("xx foo yy")
        s3.setCursor(3)
        s3.feed("/foo<CR>"); XCTAssertEqual(s3.cursor, 3)
        s3.feed("dn")
        XCTAssertEqual(s3.text, "xx foo yy")
        XCTAssertEqual(s3.cursor, 3)
    }

    // core/crates/vim/src/state.rs::replay_ex_commands
    func testExCommands() {
        let s = st("foo bar foo\nfoo baz")
        s.feed(":%s/foo/qux/g<CR>")
        XCTAssertEqual(s.text, "qux bar qux\nqux baz")
        let s2 = st("one\ntwo\nthree")
        s2.feed(":2<CR>"); XCTAssertEqual(s2.cursor, 4)
        s2.feed(":$<CR>"); XCTAssertEqual(s2.cursor, 8)
        let s3 = st("one one")
        s3.feed("/one<CR>")
        var o = s3.search.options
        o.hlsearch = true
        s3.search.setOptions(o)
        s3.feed("n")
        XCTAssertTrue(s3.search.highlightActive())
        s3.feed(":noh<CR>")
        XCTAssertFalse(s3.search.highlightActive())
        XCTAssertEqual(s3.search.pattern, "one")
    }

    // core/crates/vim/tests/replay.rs::ex_sequences_and_effects
    func testExSequencesAndEffects() {
        let s = st("foo bar foo\nfoo baz")
        let fx = s.feed(":%s/foo/qux/g<CR>")
        XCTAssertEqual(s.text, "qux bar qux\nqux baz")
        XCTAssertTrue(fx.isEmpty)
        let s2 = st("x")
        XCTAssertEqual(s2.feed(":w<CR>"), [.write(path: nil, range: nil)])
        XCTAssertFalse(s2.modified)
        let s3 = st("ab\ncd")
        s3.feed("x")
        XCTAssertTrue(s3.modified)
        XCTAssertEqual(s3.feed(":1w<CR>"), [.write(path: nil, range: 0...0)])
        XCTAssertTrue(s3.modified)
        XCTAssertEqual(s3.feed(":w<CR>"), [.write(path: nil, range: nil)])
        XCTAssertFalse(s3.modified)
        let s4 = st("x")
        s4.feed("dw")
        XCTAssertTrue(s4.modified)
        let fxq = s4.feed(":q<CR>")
        XCTAssertFalse(fxq.contains(.quit))
        XCTAssertTrue(fxq.count == 1)
        if case .message(let m) = fxq[0] { XCTAssertTrue(m.hasPrefix("E37")) } else { XCTFail() }
        XCTAssertEqual(s4.feed(":q!<CR>"), [.quit])
        let s5 = st("x")
        let fxwq = s5.feed(":wq<CR>")
        XCTAssertEqual(fxwq, [.writeQuit(onlyIfModified: false, force: false, path: nil, range: nil)])
        let s6 = st("x")
        s6.setFilename("/aoc/src/main/java/Day15.java")
        XCTAssertEqual(s6.feed(":w<CR>"), [.write(path: "/aoc/src/main/java/Day15.java", range: nil)])
        XCTAssertEqual(s6.feed(":wq<CR>"), [.writeQuit(onlyIfModified: false, force: false, path: "/aoc/src/main/java/Day15.java", range: nil)])
        XCTAssertEqual(s6.feed("ZZ"), [.writeQuit(onlyIfModified: true, force: false, path: "/aoc/src/main/java/Day15.java", range: nil)])
        let s7 = st("x")
        XCTAssertEqual(s7.feed(":e other.txt<CR>"), [.edit(path: "other.txt", force: false)])
        let s8 = st("one\ntwo\nthree")
        s8.feed(":$<CR>"); XCTAssertEqual(s8.cursor, 8)
        s8.feed(":1<CR>"); XCTAssertEqual(s8.cursor, 0)
        let s9 = st("foo foo foo")
        s9.queueSubstituteConfirmations([true, false, true])
        s9.feed(":s/foo/bar/gc<CR>")
        XCTAssertEqual(s9.text, "bar foo bar")
        let s10 = st("foo foo")
        let fxbad = s10.feed(":frobnicate<CR>")
        if case .message(let m) = fxbad[0] { XCTAssertTrue(m.hasPrefix("E492")) } else { XCTFail() }
        s10.feed(":s/foo/bar/<CR>")
        XCTAssertEqual(s10.text, "bar foo")
        s10.feed("j")
        s10.feed(":s<CR>")
        XCTAssertTrue(s10.text == "bar foo" || s10.text == "bar bar")
    }

    // core/crates/vim/tests/replay.rs::insert_entries_counts_and_undo
    func testInsertEntriesCountsUndo() {
        let s = st("hello")
        s.feed("oNew<Esc>"); XCTAssertEqual(s.text, "hello\nNew")
        s.feed("OAbove<Esc>"); XCTAssertEqual(s.text, "hello\nAbove\nNew")
        let s2 = st("x")
        s2.feed("3iab<Esc>"); XCTAssertEqual(s2.text, "abababx")
        s2.feed("u"); XCTAssertEqual(s2.text, "x")
        s2.feed("<C-R>"); XCTAssertEqual(s2.text, "abababx")
        let s3 = st("  indented")
        s3.feed("I#> <Esc>".replacingOccurrences(of: " ", with: ""))
        XCTAssertEqual(s3.text, "  #>indented")
    }

    // core/crates/vim/tests/replay.rs::macros_and_case_operators
    func testMacrosAndCaseOperators() {
        let s = st("a b\nc d\ne f")
        s.feed("qaxjxq")
        XCTAssertEqual(s.text, " b\n d\ne f")
        s.feed("@a")
        XCTAssertEqual(s.text, " b\nd\n f")
        s.feed("@@")
        XCTAssertEqual(s.text, " b\nd\n")
        let s2 = st("HELLO world")
        s2.feed("viwu"); XCTAssertEqual(s2.text, "hello world")
        s2.feed("guw"); XCTAssertEqual(s2.text, "hello world")
        let s3 = st("hello World"); s3.feed("gUw"); XCTAssertEqual(s3.text, "HELLO World")
    }

    // core/crates/vim/tests/replay.rs::yank_and_delete_cursor_positions
    func testYankDeleteCursorPositions() {
        let s = st("one\ntwo\nthree\nfour\nfive"); s.setCursor(10); s.feed("yy"); XCTAssertEqual(s.cursor, 10)
        let s2 = st("one\ntwo\nthree\nfour\nfive"); s2.setCursor(9); s2.feed("2yy"); XCTAssertEqual(s2.cursor, 9)
        let s3 = st("say \"hello world\" loudly please"); s3.setCursor(4); s3.feed("yi\""); XCTAssertEqual(s3.cursor, 5)
        let s4 = st("hello world\nnext line"); s4.setCursor(6); s4.feed("dw")
        XCTAssertEqual(s4.text, "hello \nnext line"); XCTAssertEqual(s4.cursor, 5)
        let s5 = st("first para line\nsecond line\n\nnext para here\nmore text"); s5.setCursor(31); s5.feed("dip")
        XCTAssertEqual(s5.text, "first para line\nsecond line\n"); XCTAssertEqual(s5.cursor, 28)
    }

    // core/crates/vim/src/state.rs::replay_change_and_dot
    func testReplayChangeAndDot() {
        let s = st("hello world\nfoo bar baz")
        s.feed("cwbye<Esc>"); XCTAssertEqual(s.text, "bye world\nfoo bar baz")
        let s2 = st("hello world\nfoo bar baz")
        s2.feed("ciwbye<Esc>"); XCTAssertEqual(s2.text, "bye world\nfoo bar baz")
        s2.feed("j."); XCTAssertEqual(s2.text, "bye world\nbye bar baz")
    }

    // core/crates/vim/src/state.rs::replay_bracket_count_clamps_to_outermost
    func testReplayBracketCountClamps() {
        for keys in ["lld2i(", "lld5i(", "ll2di("] {
            let s = st("f(a, b) g")
            s.feed(keys)
            XCTAssertEqual(s.text, "f() g", keys)
        }
        let s2 = st("f(a, b) g")
        s2.feed("llc2i(xyz")
        XCTAssertEqual(s2.mode, .insert)
        s2.feed("<Esc>")
        XCTAssertEqual(s2.text, "f(xyz) g")
        XCTAssertEqual(s2.mode, .normal)
    }

    // core/crates/vim/src/state.rs::replay_visual_put_on_empty_buffer_does_not_panic
    func testReplayVisualPutEmpty() {
        let s = st("")
        s.feed("v"); XCTAssertEqual(s.visualSelections(), [0..<0])
        s.feed("p"); XCTAssertEqual(s.text, ""); XCTAssertEqual(s.mode, .normal)
        let s2 = st("abc\n")
        s2.feed("jv"); XCTAssertEqual(s2.visualSelections(), [4..<4])
        s2.feed("p"); XCTAssertEqual(s2.text, "abc\n")
        let s3 = st("xy")
        s3.feed("yiw"); s3.feed("daw")
        XCTAssertEqual(s3.text, "")
        s3.feed("vp"); XCTAssertEqual(s3.text, "xy")
    }

    // core/crates/vim/src/state.rs::replay_add_subtract_decimal_not_padded
    func testReplayAddSubtract() {
        let s = st("v 008 x"); s.setCursor(2); s.feed("<C-a>"); XCTAssertEqual(s.text, "v 9 x")
        let s2 = st("v 019 x"); s2.setCursor(2); s2.feed("<C-a>"); XCTAssertEqual(s2.text, "v 20 x")
        let s3 = st("v 008 x"); s3.setCursor(2); s3.feed("<C-x>"); XCTAssertEqual(s3.text, "v 7 x")
        let s4 = st("v 100 x"); s4.setCursor(2); s4.feed("<C-x>"); XCTAssertEqual(s4.text, "v 99 x")
        let s5 = st("v 007 x"); s5.setCursor(2); s5.feed("<C-a>"); XCTAssertEqual(s5.text, "v 010 x")
        let s6 = st("v 0x1f x"); s6.setCursor(2); s6.feed("<C-a>"); XCTAssertEqual(s6.text, "v 0x20 x")
    }

    // core/crates/vim/src/state.rs::replay_gp_g_p_put_with_cursor_after_text
    func testReplayGpPut() {
        let s = st("hello world"); s.feed("ywgp")
        XCTAssertEqual(s.text, "hhello ello world"); XCTAssertEqual(s.cursor, 7)
        let s2 = st("hello world"); s2.setCursor(6); s2.feed("yiwgP")
        XCTAssertEqual(s2.text, "hello worldworld"); XCTAssertEqual(s2.cursor, 11)
        let s3 = st("hello world"); s3.feed("yw3gp")
        XCTAssertEqual(s3.text, "hhello hello hello ello world"); XCTAssertEqual(s3.cursor, 19)
        let s4 = st("hello world"); s4.feed("ywgp.")
        XCTAssertEqual(s4.text, "hhello ehello llo world")
        let s5 = st("aaa\nbbb"); s5.feed("yyGgp")
        XCTAssertEqual(s5.text, "aaa\nbbb\naaa"); XCTAssertEqual(s5.cursor, 8)
        let s6 = st("aaa\nbbb"); s6.feed("jyy"); s6.feed("gggP")
        XCTAssertEqual(s6.text, "bbb\naaa\nbbb"); XCTAssertEqual(s6.cursor, 4)
    }

    // core/crates/vim/src/state.rs::replay_g_underscore_last_nonblank
    func testReplayGUnderscore() {
        let s = st("ab  \ncd"); s.feed("g_"); XCTAssertEqual(s.cursor, 1)
        let s2 = st("ab  \ncd"); s2.feed("$"); XCTAssertEqual(s2.cursor, 3)
        let s3 = st("ab  \ncd  \nef"); s3.feed("2g_"); XCTAssertEqual(s3.cursor, 6)
        let s4 = st("ab  \ncd"); s4.feed("dg_")
        XCTAssertEqual(s4.text, "  \ncd"); XCTAssertEqual(s4.cursor, 0)
        let s5 = st("ab  \ncd"); s5.feed("yg_")
        XCTAssertEqual(s5.text, "ab  \ncd"); XCTAssertEqual(s5.registers.get(.unnamed)?.text, "ab")
        let s6 = st("ab  \ncd  \nef"); s6.feed("d2g_"); XCTAssertEqual(s6.text, "  \nef")
        let s7 = st("ab  \ncd  \nef"); s7.feed("2dg_"); XCTAssertEqual(s7.text, "  \nef")
        let s8 = st("ab\ncd  "); s8.feed("j"); s8.feed("d2g_"); XCTAssertEqual(s8.text, "ab\ncd  ")
        let s9 = st("ab  \ncd  \nef"); s9.feed("dg_"); s9.feed("j."); XCTAssertEqual(s9.text, "  \n  \nef")
        let s10 = st("ab  \ncd"); s10.feed("vg_")
        XCTAssertEqual(s10.cursor, 1); XCTAssertEqual(s10.visualSelections(), [0..<2])
        s10.feed("d"); XCTAssertEqual(s10.text, "  \ncd")
        let s11 = st("ab  \ncd  "); s11.feed("v2g_"); XCTAssertEqual(s11.cursor, 6)
        let s12 = st("ab  \ncd  \nef"); s12.feed("cg_X<Esc>j."); XCTAssertEqual(s12.text, "X  \nX  \nef")
        let s13 = st("ab  \nlonger  \nx"); s13.feed("<C-V>g_y")
        XCTAssertEqual(s13.registers.get(.unnamed)?.text, "ab")
        let s14 = st("ab  \r\ncd"); s14.feed("g_"); XCTAssertEqual(s14.cursor, 1)
        let s15 = st("ab  \r\ncd"); s15.feed("dg_"); XCTAssertEqual(s15.text, "  \r\ncd")
    }

    // core/crates/vim/src/state.rs::replay_visual_put_replaces_selection_in_place
    func testReplayVisualPutReplace() {
        let s = st("one two"); s.feed("yiw"); s.feed("vllp")
        XCTAssertEqual(s.text, "one two"); XCTAssertEqual(s.cursor, 2)
        XCTAssertEqual(s.registers.get(.unnamed)?.text, "one")
        let s2 = st("one two"); s2.feed("yiw"); s2.feed("wvllp")
        XCTAssertEqual(s2.text, "one one"); XCTAssertEqual(s2.cursor, 6)
        let s3 = st("aaa\nbbb"); s3.feed("yyVjp")
        XCTAssertEqual(s3.text, "aaa"); XCTAssertEqual(s3.cursor, 0)
        let s4 = st("aaa\nbbb\nccc"); s4.feed("yyjVp")
        XCTAssertEqual(s4.text, "aaa\naaa\nccc")
    }

    // core/crates/vim/src/state.rs::replay_counts_multiply_and_dot_count
    func testReplayCountsDotCount() {
        let s = st("a b c d e f g h"); s.feed("2d2w"); XCTAssertEqual(s.text, "e f g h")
        let s2 = st("a b c d e f"); s2.feed("dw"); XCTAssertEqual(s2.text, "b c d e f")
        s2.feed("2."); XCTAssertEqual(s2.text, "d e f")
    }

    // core/crates/vim/src/state.rs::replay_visual_block_delete_and_yank_put
    func testReplayVisualBlockDeleteYankPut() {
        let s = st("abcd\nefgh\nijkl"); s.feed("<C-V>jld")
        XCTAssertEqual(s.text, "cd\ngh\nijkl")
        XCTAssertEqual(s.registers.get(.unnamed)?.text, "ab\nef")
        let s2 = st("abcd\nefgh\nijkl"); s2.feed("<C-V>jly"); s2.feed("j0p")
        XCTAssertEqual(s2.text, "abcd\nabefgh\nefijkl")
    }

    // core/crates/vim/src/state.rs::visual_block_dollar_stretches_every_covered_line
    func testVisualBlockDollarStretches() {
        let s = st("abc\ndefgh\nij"); s.feed("l<C-V>jj$")
        XCTAssertEqual(s.visualSelections(), [1..<3, 5..<9, 11..<12])
        s.feed("y")
        let reg = s.registers.get(.unnamed)!
        XCTAssertEqual(reg.text, "bc\nefgh\nj")
        XCTAssertEqual(reg.kind, .blockwise(width: 4))
        XCTAssertEqual(s.text, "abc\ndefgh\nij")
        let s2 = st("abc\ndefgh\nij"); s2.feed("l<C-V>$jj")
        XCTAssertEqual(s2.visualSelections(), [1..<3, 5..<9, 11..<12])
        s2.feed("d"); XCTAssertEqual(s2.text, "a\nd\ni")
        let s3 = st("abc\ndefgh\nij"); s3.setWrapWidth(80); s3.feed("l<C-V>$gjgj")
        XCTAssertEqual(s3.visualSelections(), [1..<3, 5..<9, 11..<12])
        s3.feed("d"); XCTAssertEqual(s3.text, "a\nd\ni")
        let s4 = st("abc\ndefgh\nij"); s4.feed("l<C-V>$G")
        XCTAssertEqual(s4.visualSelections(), [1..<3, 5..<9, 11..<12])
        s4.feed("d"); XCTAssertEqual(s4.text, "a\nd\ni")
        let s5 = st("abc\r\ndefgh\r\nij"); s5.feed("l<C-V>$jj")
        XCTAssertEqual(s5.visualSelections(), [1..<3, 6..<10, 13..<14])
        s5.feed("y")
        XCTAssertEqual(s5.registers.get(.unnamed)?.text, "bc\nefgh\nj")
        let s6 = st("abc\r\ndefgh\r\nij"); s6.feed("l<C-V>jj$d")
        XCTAssertEqual(s6.text, "a\r\nd\r\ni")
        XCTAssertEqual(s6.registers.get(.unnamed)?.text, "bc\nefgh\nj")
    }

    // core/crates/vim/src/state.rs::replay_visual_line_indent_and_reselect
    func testReplayVisualLineIndentReselect() {
        let s = VimState("a\nb\nc"); s.setShiftwidth(4)
        s.feed("Vj>")
        XCTAssertEqual(s.text, "    a\n    b\nc")
        XCTAssertEqual(s.mode, .normal)
        s.feed("gv")
        XCTAssertEqual(s.mode, .visualLine)
        XCTAssertEqual(s.visualSelections().count, 1)
        s.feed("<")
        XCTAssertEqual(s.text, "a\nb\nc")
    }

    // core/crates/vim/src/state.rs::replay_registers_and_unnamedplus
    func testReplayRegistersUnnamedplus() {
        let s = st("hello world\nsecond line")
        s.registers.setUnnamedplus(true)
        s.feed("yw")
        XCTAssertEqual(s.registers.get(.plus)?.text, "hello ")
        XCTAssertEqual(s.registers.get(.yank0)?.text, "hello ")
        s.feed("j"); s.feed("dw")
        XCTAssertEqual(s.registers.get(.plus)?.text, "second ")
        let s2 = st("one\ntwo\nthree")
        s2.feed("dd")
        XCTAssertEqual(s2.registers.get(.numbered(1))?.text, "one")
        XCTAssertEqual(s2.text, "two\nthree")
        s2.feed("\"_dd")
        XCTAssertEqual(s2.registers.get(.numbered(1))?.text, "one")
    }

    // core/crates/vim/src/state.rs::dot_register_holds_last_insert
    func testDotRegister() {
        let s = st("ab\ncd")
        s.feed("ihello<Esc>")
        XCTAssertEqual(s.text, "helloab\ncd")
        XCTAssertEqual(s.registers.get(.insertText)?.text, "hello")
        s.feed("\".p")
        XCTAssertEqual(s.text, "hellohelloab\ncd")
        s.feed("dw")
        XCTAssertEqual(s.registers.get(.insertText)?.text, "hello")
        s.feed("i<Esc>")
        XCTAssertNil(s.registers.get(.insertText))
    }

    // core/crates/vim/src/state.rs::dot_register_counted_insert_stores_segment_once
    func testDotRegisterCountedInsert() {
        let s = st("ab")
        s.feed("2ihello<Esc>")
        XCTAssertEqual(s.text, "hellohelloab")
        XCTAssertEqual(s.registers.get(.insertText)?.text, "hello")
    }

    // core/crates/vim/src/state.rs::dot_register_replace_and_block_insert
    func testDotRegisterReplaceBlock() {
        let s = st("abc"); s.feed("Rxy<Esc>")
        XCTAssertEqual(s.text, "xyc")
        XCTAssertEqual(s.registers.get(.insertText)?.text, "xy")
        let s2 = st("abcd\nefgh"); s2.feed("<C-V>jIX<Esc>")
        XCTAssertEqual(s2.text, "Xabcd\nXefgh")
        XCTAssertEqual(s2.registers.get(.insertText)?.text, "X")
    }

    // core/crates/vim/src/state.rs::replay_insert_ctrl_t_d_shift_line
    func testReplayInsertCtrlTD() {
        let s = st("int x;"); s.setShiftwidth(4)
        s.feed("I<C-t>")
        XCTAssertEqual(s.text, "    int x;")
        XCTAssertEqual(s.cursor, 4)
        XCTAssertEqual(s.mode, .insert)
        s.feed("<C-d>")
        XCTAssertEqual(s.text, "int x;")
        XCTAssertEqual(s.cursor, 0)
        let s2 = st("    int x;"); s2.setShiftwidth(4); s2.setCursor(8); s2.feed("a")
        let fx = s2.feed("<C-d>")
        XCTAssertEqual(s2.text, "int x;")
        XCTAssertEqual(s2.cursor, 5)
        XCTAssertFalse(fx.contains { if case .unconsumedKey = $0 { return true }; return false })
        let s3 = st("int x;\nint y;"); s3.setShiftwidth(4)
        s3.feed("I<C-t>X<Esc>")
        XCTAssertEqual(s3.text, "    Xint x;\nint y;")
        s3.feed("j.")
        XCTAssertEqual(s3.text, "    Xint x;\n    Xint y;")
        s3.feed("u")
        XCTAssertEqual(s3.text, "    Xint x;\nint y;")
    }

    // core/crates/vim/src/state.rs::replay_insert_entries_and_counts
    func testReplayInsertEntries() {
        let s = st("hello"); s.feed("aX<Esc>")
        XCTAssertEqual(s.text, "hXello"); XCTAssertEqual(s.cursor, 1)
        let s2 = st("hello"); s2.feed("A!<Esc>"); XCTAssertEqual(s2.text, "hello!")
        let s3 = st("one\ntwo"); s3.feed("oNew<Esc>"); XCTAssertEqual(s3.text, "one\nNew\ntwo")
        let s4 = st("x"); s4.feed("3iab<Esc>"); XCTAssertEqual(s4.text, "abababx")
    }

    // core/crates/vim/src/state.rs::replay_block_insert_replicates
    func testReplayBlockInsertReplicates() {
        let s = st("abcd\nefgh\nijkl"); s.feed("<C-V>jjIX<Esc>")
        XCTAssertEqual(s.text, "Xabcd\nXefgh\nXijkl")
    }

    // core/crates/vim/src/state.rs::replay_simple_commands
    func testReplaySimpleCommands() {
        let s = st("abcdef"); s.feed("3x")
        XCTAssertEqual(s.text, "def")
        XCTAssertEqual(s.registers.get(.smallDelete)?.text, "abc")
        let s2 = st("hello world"); s2.feed("viwU"); XCTAssertEqual(s2.text, "HELLO world")
        let s3 = st("HELLO world"); s3.feed("viwu"); XCTAssertEqual(s3.text, "hello world")
        let s4 = st("hello World"); s4.feed("gUU"); XCTAssertEqual(s4.text, "HELLO WORLD")
        let s5 = st("one two\nthree four"); s5.feed("J"); XCTAssertEqual(s5.text, "one two three four")
    }

    // core/crates/vim/src/state.rs::replay_undo_redo
    func testReplayUndoRedo() {
        let s = st("hello world"); s.feed("dw"); XCTAssertEqual(s.text, "world")
        s.feed("u"); XCTAssertEqual(s.text, "hello world")
        s.feed("<C-R>"); XCTAssertEqual(s.text, "world")
    }

    // core/crates/vim/src/state.rs::replay_macro_record_play
    func testReplayMacroRecordPlay() {
        let s = st("a b\nc d")
        s.feed("qaxjq"); s.feed("@a")
        XCTAssertEqual(s.text, " b\n d")
    }

    // core/crates/vim/src/state.rs::replay_text_objects
    func testReplayTextObjects() {
        let s = st("hello world"); s.feed("diw"); XCTAssertEqual(s.text, " world")
        let s2 = st("say \"hi there\" ok"); s2.feed("f\"ci\"bye<Esc>")
        XCTAssertEqual(s2.text, "say \"bye\" ok")
        let s3 = st("f(a, b) g"); s3.feed("f(da("); XCTAssertEqual(s3.text, "f g")
    }

    // core/crates/vim/src/state.rs::replay_star_search
    func testReplayStarSearch() {
        let s = st("hello world hello world")
        s.feed("w*")
        XCTAssertEqual(s.cursor, 18)
        XCTAssertEqual(s.search.pattern, "\\<world\\>")
        s.feed("#"); XCTAssertEqual(s.cursor, 6)
    }

    // core/crates/vim/src/state.rs::dot_replays_literal_angle_bracket_insert_text
    func testDotReplaysLiteralAngleBracket() {
        let s = st("hello world\nfoo bar baz")
        s.feed("ciw"); s.feed("<lt>Esc>xx"); s.feed("<Esc>")
        XCTAssertEqual(s.text, "<Esc>xx world\nfoo bar baz")
        s.feed("j.")
        XCTAssertEqual(s.text, "<Esc>xx world\nfoo <Esc>xx baz")
    }

    // core/crates/vim/src/state.rs::huge_counts_saturate_instead_of_overflowing
    func testHugeCountsSaturate() {
        let huge = "99999999999999999999999"
        let s = st("hello world"); s.setCursor(5); s.feed("\(huge)x")
        XCTAssertEqual(s.text, "hello")
        let a = st("one\ntwo\nthree\nfour"); a.setCursor(8); a.feed("\(huge)dd")
        let b = st("one\ntwo\nthree\nfour"); b.setCursor(8); b.feed("2dd")
        XCTAssertEqual(a.text, b.text)
        let s2 = st("one\ntwo\nthree"); s2.feed("\(huge)J"); XCTAssertEqual(s2.text, "one two three")
        let s3 = st("abc"); s3.feed("\(huge)rx"); XCTAssertEqual(s3.text, "abc")
        let s4 = st("abc"); s4.feed("\(huge)~"); XCTAssertEqual(s4.text, "ABC")
        let s5 = st("say \"hi\" there"); s5.setCursor(5); s5.feed("\(huge)di\""); XCTAssertEqual(s5.text, "say \"\" there")
        let s6 = st("l1\nl2\nl3"); s6.feed("\(huge)<C-D>"); XCTAssertLessThanOrEqual(s6.cursor, s6.text.count)
        let s7 = st(""); s7.feed("\(huge)iab<Esc>"); XCTAssertLessThanOrEqual(s7.text.utf8.count, 4 * 1024 * 1024 + 2); XCTAssertTrue(s7.text.hasPrefix("ab"))
        let s8 = st("one\ntwo\nthree"); s8.feed(":.+9223372036854775807+1<CR>"); XCTAssertEqual(s8.text, "one\ntwo\nthree")
        let s9 = st(""); s9.feed("5gg"); XCTAssertEqual(s9.cursor, 0)
    }

    // core/crates/vim/src/state.rs::shiftwidth_is_clamped
    func testShiftwidthClamped() {
        let s = st("x"); s.setShiftwidth(Int.max); s.feed(">>")
        XCTAssertEqual(s.text.count, 1025)
        XCTAssertTrue(s.text.hasSuffix("x"))
    }

    // core/crates/vim/src/state.rs::gf_opens_file_under_cursor
    func testGfOpensFile() {
        let s = st("see Main.java here")
        s.feed("w")
        XCTAssertEqual(s.feed("gf"), [.openFile(path: "Main.java", raw: "Main.java")])
        XCTAssertEqual(s.text, "see Main.java here")
        XCTAssertEqual(s.mode, .normal)
        let s2 = st("open Helper.java now"); s2.setFilename("/aoc/src/Day01.java"); s2.feed("w")
        XCTAssertEqual(s2.feed("gf"), [.openFile(path: "/aoc/src/Helper.java", raw: "Helper.java")])
        let s3 = st("../shared/Input.java is input"); s3.setFilename("/aoc/src/Day01.java")
        XCTAssertEqual(s3.feed("gf"), [.openFile(path: "/aoc/shared/Input.java", raw: "../shared/Input.java")])
        let s4 = st("read inputs/day15.txt"); s4.setWorkspaceRoot("/aoc"); s4.feed("w")
        XCTAssertEqual(s4.feed("gf"), [.openFile(path: "/aoc/inputs/day15.txt", raw: "inputs/day15.txt")])
        s4.setWorkspaceRoot("")
        let s5 = st("./inputs/day15.txt")
        XCTAssertEqual(s5.feed("gf"), [.openFile(path: "inputs/day15.txt", raw: "./inputs/day15.txt")])
        let s6 = st("src/Day01.java is main"); s6.setFilename("build.gradle"); s6.setWorkspaceRoot("/aoc")
        XCTAssertEqual(s6.feed("gf"), [.openFile(path: "/aoc/src/Day01.java", raw: "src/Day01.java")])
        let s7 = st("/aoc/src/../Day.java")
        XCTAssertEqual(s7.feed("gf"), [.openFile(path: "/aoc/Day.java", raw: "/aoc/src/../Day.java")])
        let s8 = st("~/notes.txt"); s8.setFilename("/aoc/Day01.java")
        XCTAssertEqual(s8.feed("gf"), [.openFile(path: "~/notes.txt", raw: "~/notes.txt")])
        let s9 = st("hello (world)"); s9.feed("f(")
        XCTAssertEqual(s9.feed("gf"), [.message("E447: Can't find file under cursor")])
        let s10 = st("")
        XCTAssertEqual(s10.feed("gf"), [.message("E447: Can't find file under cursor")])
        let s11 = st("see Main.java here"); s11.feed("w")
        let fx = s11.feed("dgf")
        XCTAssertEqual(s11.text, "see Main.java here")
        XCTAssertTrue(fx.isEmpty)
        XCTAssertEqual(s11.feed("2gF"), [.openFile(path: "Main.java", raw: "Main.java")])
        let s12 = st("see Main.java here"); s12.feed("w"); s12.feed("v")
        XCTAssertEqual(s12.mode, .visual)
        XCTAssertEqual(s12.feed("gf"), [.openFile(path: "Main.java", raw: "Main.java")])
        XCTAssertEqual(s12.mode, .normal)
    }

    // core/crates/vim/src/state.rs::gx_opens_https_url_mid_span
    func testGxOpensUrlAndFile() {
        let s = st("go https://example.com/day1 end"); s.feed("w"); s.feed("10l")
        XCTAssertEqual(s.feed("gx"), [.openUrl(url: "https://example.com/day1")])
        XCTAssertEqual(s.text, "go https://example.com/day1 end")
        let s2 = st("(https://example.com/day1)"); s2.feed("l")
        XCTAssertEqual(s2.feed("gx"), [.openUrl(url: "https://example.com/day1")])
        let s3 = st("see https://example.com/day1."); s3.feed("w")
        XCTAssertEqual(s3.feed("gx"), [.openUrl(url: "https://example.com/day1")])
        let s4 = st("file:///tmp/Day1.java")
        XCTAssertEqual(s4.feed("gx"), [.openUrl(url: "file:///tmp/Day1.java")])
        let s5 = st("see Day1.java here"); s5.setFilename("/aoc/src/Main.java"); s5.feed("w")
        XCTAssertEqual(s5.feed("gx"), [.openFile(path: "/aoc/src/Day1.java", raw: "Day1.java")])
        let s6 = st("hello world")
        XCTAssertEqual(s6.feed("gx"), [.message("No URL or file under cursor")])
        let s7 = st("hello (world)"); s7.feed("f(")
        XCTAssertEqual(s7.feed("gx"), [.message("No URL or file under cursor")])
        let s8 = st("")
        XCTAssertEqual(s8.feed("gx"), [.message("No URL or file under cursor")])
    }
}
