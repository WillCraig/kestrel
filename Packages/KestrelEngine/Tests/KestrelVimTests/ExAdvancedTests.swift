// Ports of remaining core/crates/vim/src/ex.rs unit tests, state.rs
// global/normal feed tests, and ideavimrc.rs :echo expression tests.
import XCTest

@testable import KestrelVim

final class ExAdvancedTests: XCTestCase {
    private func run(
        _ text: String, _ cmdLine: String, cursor: Int = 0,
        marks: [(Character, Int)] = []
    ) -> ExOutcome {
        let cmd = try! parseEx(cmdLine)
        var search = SearchState()
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: marks, shiftwidth: 8)
        return executeEx(text, cursor, &search, cmd, ctx)
    }

    private func runAt(
        _ text: String, _ cmdLine: String, cursor: Int,
        shiftwidth: Int
    ) -> ExOutcome {
        let cmd = try! parseEx(cmdLine)
        var search = SearchState()
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: shiftwidth)
        return executeEx(text, cursor, &search, cmd, ctx)
    }

    private func runWithLast(
        _ text: String, _ cmdLine: String,
        _ last: String?
    ) -> ExOutcome {
        let cmd = try! parseEx(cmdLine)
        var search = SearchState()
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: last,
            marks: [], shiftwidth: 8)
        return executeEx(text, 0, &search, cmd, ctx)
    }

    private func runSearch(
        _ text: String, _ cmdLine: String, _ cursor: Int,
        _ options: SearchOptions, _ preset: String?
    )
        -> (ExOutcome, SearchState)
    {
        let cmd = try! parseEx(cmdLine)
        var search = SearchState(options: options)
        if let p = preset { try! search.setPattern(p, .forward) }
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: 8)
        let out = executeEx(text, cursor, &search, cmd, ctx)
        return (out, search)
    }

    private func runMarks(
        _ text: String, _ cmdLine: String,
        _ marks: [(Character, Int)]
    ) -> ExOutcome {
        run(text, cmdLine, marks: marks)
    }

    private func parseErrorMessage(_ cmd: String) -> String? {
        do {
            _ = try parseEx(cmd)
            return nil
        } catch {
            return (error as? VimError)?.message ?? "\(error)"
        }
    }

    private func st(_ text: String) -> VimState { VimState(text) }
    private func messages(_ fx: [VimEffect]) -> [String] {
        fx.compactMap {
            if case .message(let m) = $0 { return m }
            return nil
        }
    }

    // core/crates/vim/src/ex.rs::tests::parse_common_commands
    func testParseCommonCommands() {
        XCTAssertEqual(try! parseEx("w"), .write(path: nil, range: nil))
        if case .writeQuit(let only, _, _, _) = try! parseEx("wq") {
            XCTAssertFalse(only)
        } else {
            XCTFail()
        }
        XCTAssertEqual(try! parseEx("q!"), .quit(force: true))
        XCTAssertEqual(try! parseEx("noh"), .noHighlight)
        for abbrev in ["nohl", "nohls", "nohlse", "nohlsearch"] {
            XCTAssertEqual(try! parseEx(abbrev), .noHighlight, abbrev)
        }
        if case .unknown = try! parseEx("no") {} else { XCTFail() }
        if case .gotoLine = try! parseEx("2") {} else { XCTFail() }
        if case .gotoLine = try! parseEx("$") {} else { XCTFail() }
    }

    // core/crates/vim/src/ex.rs::tests::write_carries_explicit_range
    func testWriteCarriesExplicitRange() {
        if case .write(let path, let range) = try! parseEx("1,2w /tmp/x") {
            XCTAssertEqual(path, "/tmp/x")
            XCTAssertEqual(range?.start.base, .absolute(1))
            XCTAssertEqual(range?.end.base, .absolute(2))
        } else {
            XCTFail()
        }
        if case .write(_, let range) = try! parseEx("w") {
            XCTAssertNil(range)
        } else {
            XCTFail()
        }
    }

    // core/crates/vim/src/ex.rs::tests::ranged_write_effect_carries_resolved_lines
    func testRangedWriteEffect() {
        XCTAssertEqual(
            run("a\nb\nc", ":2,3w /tmp/x").effects,
            [.write(path: "/tmp/x", range: 1...2)])
        XCTAssertEqual(run("a\nb", ":w").effects, [.write(path: nil, range: nil)])
        XCTAssertEqual(
            run("a\nb\nc", ":1wq").effects,
            [.writeQuit(onlyIfModified: false, force: false, path: nil, range: 0...0)])
    }

    // core/crates/vim/src/ex.rs::tests::no_range_allowed_commands_reject_explicit_range
    func testNoRangeAllowedCommands() {
        for cmd in ["2noh", "1,2q", "2e foo.rs", "%noh"] {
            XCTAssertThrowsError(try parseEx(cmd), cmd)
        }
        XCTAssertNoThrow(try parseEx("noh"))
        XCTAssertNoThrow(try parseEx("q"))
        XCTAssertNoThrow(try parseEx("e foo.rs"))
    }

    // core/crates/vim/src/ex.rs::tests::confirm_flag_consults_callback
    func testConfirmFlagCallback() {
        let cmd = try! parseEx(":s/foo/bar/gc")
        var search = SearchState()
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: 8)
        var answers = [true, false]
        let out = executeEx("foo foo", 0, &search, cmd, ctx) { _, _, _ in
            answers.isEmpty ? false : answers.removeFirst()
        }
        XCTAssertEqual(out.text, "bar foo")
        XCTAssertEqual(out.substituted, 1)
    }

    // core/crates/vim/src/ex.rs::tests::substitute_empty_pattern_reuses_range_set_pattern
    func testEmptyPatternReusesRangeSetPattern() {
        let cmd = try! parseEx(":/foo/s//BAZ/")
        var search = SearchState()
        try! search.setPattern("bar", .forward)
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: 8)
        let out = executeEx("foo\nbar\nfoo", 4, &search, cmd, ctx)
        XCTAssertEqual(out.text, "foo\nbar\nBAZ")
        XCTAssertEqual(search.pattern, "foo")
    }

    // core/crates/vim/src/ex.rs::tests::failed_substitute_still_sets_search_register
    func testFailedSubstituteSetsSearchRegister() {
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: 8)
        var search = SearchState()
        let cmd = try! parseEx(":s/zzz/BAZ/")
        let out = executeEx("foo", 0, &search, cmd, ctx)
        XCTAssertTrue(out.message?.hasPrefix("E486") == true)
        XCTAssertEqual(search.pattern, "zzz")
        var search2 = SearchState()
        let cmd2 = try! parseEx(":s/zzz/BAZ/e")
        let out2 = executeEx("foo", 0, &search2, cmd2, ctx)
        XCTAssertNil(out2.message)
        XCTAssertEqual(search2.pattern, "zzz")
    }

    // core/crates/vim/src/ex.rs::tests::confirm_flag_consults_in_document_order
    func testConfirmDocumentOrder() {
        let cmd = try! parseEx(":%s/foo/bar/gc")
        var search = SearchState()
        let ctx = ExContext(
            filename: nil, modified: false, lastSubstitute: nil,
            marks: [], shiftwidth: 8)
        var answers = [true, false, false]
        var seen: [Int] = []
        let out = executeEx("foo one\nfoo two\nfoo three", 0, &search, cmd, ctx) { no, _, _ in
            seen.append(no)
            return answers.isEmpty ? false : answers.removeFirst()
        }
        XCTAssertEqual(out.text, "bar one\nfoo two\nfoo three")
        XCTAssertEqual(seen, [1, 2, 3])
    }

    // core/crates/vim/src/ex.rs::tests::mark_addresses_parse
    func testMarkAddressesParse() {
        if case .substitute(let range?, _, _, _, _) = try! parseEx(":'a,'bs/x/y/") {
            XCTAssertEqual(range.start.base, .mark("a"))
            XCTAssertEqual(range.end.base, .mark("b"))
        } else {
            XCTFail()
        }
        if case .substitute(let range?, _, _, _, _) = try! parseEx(":'<,'>s/x/y/") {
            XCTAssertEqual(range.start.base, .mark("<"))
            XCTAssertEqual(range.end.base, .mark(">"))
        } else {
            XCTFail()
        }
        if case .gotoLine(let expr) = try! parseEx(":''") {
            XCTAssertEqual(expr.base, .mark("'"))
        } else {
            XCTFail()
        }
        XCTAssertThrowsError(try parseEx(":' s/x/y/"))
    }

    // core/crates/vim/src/ex.rs::tests::substitute_over_mark_and_visual_ranges
    func testSubstituteOverMarks() {
        let text = "aa x\nbb x\ncc x"
        let out = runMarks(text, ":'a,'bs/x/y/", [("a", 1)])
        XCTAssertEqual(out.message, "E20: Mark not set")
        XCTAssertEqual(out.text, text)
        let out2 = runMarks(text, ":'a,'bs/x/y/", [("a", 1), ("b", 2)])
        XCTAssertEqual(out2.text, "aa x\nbb y\ncc y")
        let out3 = runMarks(text, ":'<,'>s/x/y/g", [("<", 0), (">", 0)])
        XCTAssertEqual(out3.text, "aa y\nbb x\ncc x")
        let out4 = runMarks(text, ":`a,$s/x/y/", [("a", 2)])
        XCTAssertEqual(out4.text, "aa x\nbb x\ncc y")
    }

    // core/crates/vim/src/ex.rs::tests::goto_mark_line_and_unset_mark_errors
    func testGotoMarkErrors() {
        let out = runMarks("one\n  two\nthree", ":'a", [("a", 1)])
        XCTAssertEqual(out.cursor, 6)
        let out2 = runMarks("one\ntwo", ":'z", [])
        XCTAssertEqual(out2.message, "E20: Mark not set")
        XCTAssertEqual(out2.cursor, 0)
    }

    // core/crates/vim/src/ex.rs::tests::pattern_addresses_parse
    func testPatternAddressesParse() {
        if case .substitute(let range?, _, _, _, _) = try! parseEx(":/bb/s/bb/XX/g") {
            XCTAssertEqual(range.start.base, .pattern(pattern: "bb", backward: false))
        } else {
            XCTFail()
        }
        if case .substitute(let range?, _, _, _, _) = try! parseEx(":?aa?,$s/x/y/") {
            if case .pattern(_, let backward) = range.start.base {
                XCTAssertTrue(backward)
            } else {
                XCTFail()
            }
        } else {
            XCTFail()
        }
        if case .gotoLine(let expr) = try! parseEx(":/bb/+1") {
            XCTAssertEqual(expr.offset, 1)
            if case .pattern = expr.base {} else { XCTFail() }
        } else {
            XCTFail()
        }
        if case .substitute(let range?, _, _, _, _) = try! parseEx(":/a\\/b/s/x/y/") {
            XCTAssertEqual(range.start.base, .pattern(pattern: "a/b", backward: false))
        } else {
            XCTFail()
        }
        XCTAssertEqual(parseErrorMessage(":/bb"), "E16: Invalid address")
    }

    // core/crates/vim/src/ex.rs::tests::pattern_substitute_searches_strictly_below_cursor_line
    func testPatternSubstituteBelow() {
        let text = "aa bb\ncc dd\nbb ee\nff gg"
        let (out, search) = runSearch(text, ":/bb/s/bb/XX/g", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "aa bb\ncc dd\nXX ee\nff gg")
        XCTAssertEqual(out.substituted, 1)
        XCTAssertEqual(search.pattern, "bb")
        XCTAssertEqual(search.direction, .forward)
    }

    // core/crates/vim/src/ex.rs::tests::pattern_goto_wraps_back_to_cursor_line
    func testPatternGotoWraps() {
        let (out, _) = runSearch("aa bb\ncc dd\nee ff", ":/bb/", 6, SearchOptions(), nil)
        XCTAssertEqual(out.cursor, 0)
    }

    // core/crates/vim/src/ex.rs::tests::pattern_backward_searches_strictly_above
    func testPatternBackward() {
        let text = "aa bb\ncc dd\nbb ee\nff gg"
        let (out, search) = runSearch(text, ":?bb?", 12, SearchOptions(), nil)
        XCTAssertEqual(out.cursor, 0)
        XCTAssertEqual(search.pattern, "bb")
        XCTAssertEqual(search.direction, .backward)
        let (out2, _) = runSearch(text, ":?bb?,$s/ff/FF/", 12, SearchOptions(), nil)
        XCTAssertEqual(out2.text, "aa bb\ncc dd\nbb ee\nFF gg")
    }

    // core/crates/vim/src/ex.rs::tests::pattern_address_offsets_apply_after_found_line
    func testPatternAddressOffsets() {
        let text = "aa bb\ncc dd\nbb ee\nff gg"
        let (out, _) = runSearch(text, ":/bb/+1", 0, SearchOptions(), nil)
        XCTAssertEqual(out.cursor, 18)
        let (out2, _) = runSearch(text, ":/bb/-1", 0, SearchOptions(), nil)
        XCTAssertEqual(out2.cursor, 6)
    }

    // core/crates/vim/src/ex.rs::tests::pattern_no_match_messages
    func testPatternNoMatchMessages() {
        let text = "aa bb\ncc dd\nee ff"
        let (out, _) = runSearch(text, ":/zz/s/a/b/", 0, SearchOptions(), nil)
        XCTAssertEqual(out.message, "E486: Pattern not found: zz")
        XCTAssertEqual(out.text, text)
        var nowrap = SearchOptions()
        nowrap.wrapscan = false
        let (out2, _) = runSearch(text, ":/bb/s/bb/XX/", 0, nowrap, nil)
        XCTAssertEqual(out2.message, "E385: Search hit BOTTOM without match for: bb")
        XCTAssertEqual(out2.text, text)
        let (out3, _) = runSearch(text, ":?zz?s/a/b/", 0, nowrap, nil)
        XCTAssertEqual(out3.message, "E384: Search hit TOP without match for: zz")
    }

    // core/crates/vim/src/ex.rs::tests::multiline_pattern_address_matches_across_lines
    func testMultilinePatternAddress() {
        let text = "l1\nfoo\nbar\nl4"
        let (out, _) = runSearch(text, ":/foo\\nbar/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "l1\nbar\nl4")
        let (out2, _) = runSearch(text, ":/foo\\nbar/", 0, SearchOptions(), nil)
        XCTAssertEqual(out2.cursor, 3)
        let (out3, _) = runSearch(text, ":?foo\\nbar?", text.utf8.count, SearchOptions(), nil)
        XCTAssertEqual(out3.cursor, 3)
    }

    // core/crates/vim/src/ex.rs::tests::multiline_global_selects_match_start_lines
    func testMultilineGlobalSelectsStartLines() {
        let text = "a foo\nbar x\nmid\nfoo\nbar y"
        let (out, _) = runSearch(text, ":g/foo\\nbar/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "bar x\nmid\nbar y")
    }

    // core/crates/vim/src/ex.rs::tests::overlapping_multiline_global_selects_every_start_line
    func testOverlappingMultilineGlobal() {
        let (out, _) = runSearch("a\na\na\n", ":g/a\\na/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "a\n")
    }

    // core/crates/vim/src/ex.rs::tests::overlapping_pattern_addresses_find_inner_starts
    func testOverlappingPatternAddresses() {
        let text = "x\na1\na2\na3\ny"
        let (out, _) = runSearch(text, ":?a.\\na?d", text.utf8.count, SearchOptions(), nil)
        XCTAssertEqual(out.text, "x\na1\na3\ny")
        let (out2, _) = runSearch(text, ":/a.\\na/", 0, SearchOptions(), nil)
        XCTAssertEqual(out2.cursor, 2)
    }

    // core/crates/vim/src/ex.rs::tests::crlf_pattern_address_dollar_anchor_matches
    func testCrlfPatternAddressDollar() {
        let text = "l1\r\nfoo x\r\nbar\r\nl4"
        let (out, _) = runSearch(text, ":/foo x$/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "l1\r\nbar\r\nl4")
        let (out2, _) = runSearch(text, ":?foo x$?", text.utf8.count, SearchOptions(), nil)
        XCTAssertEqual(out2.cursor, 4)
    }

    // core/crates/vim/src/ex.rs::tests::crlf_global_dollar_anchor_matches
    func testCrlfGlobalDollar() {
        let (out, _) = runSearch("foo1\r\nbar\r\nfoo2\r\n", ":g/foo.$/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "bar\r\n")
    }

    // core/crates/vim/src/ex.rs::tests::pattern_addresses_honour_case_options
    func testPatternAddressCaseOptions() {
        let text = "aa bb\ncc dd\nbb ee\nff gg"
        var insensitive = SearchOptions()
        insensitive.ignorecase = true
        let (out, _) = runSearch(text, ":/BB/s/bb/XX/g", 0, insensitive, nil)
        XCTAssertEqual(out.text, "aa bb\ncc dd\nXX ee\nff gg")
        var smart = SearchOptions()
        smart.ignorecase = true
        smart.smartcase = true
        let (out2, _) = runSearch(text, ":/BB/s/bb/XX/g", 0, smart, nil)
        XCTAssertEqual(out2.message, "E486: Pattern not found: BB")
        XCTAssertEqual(out2.text, text)
    }

    // core/crates/vim/src/ex.rs::tests::pattern_empty_reuses_last_search_pattern
    func testPatternEmptyReusesLastSearch() {
        let text = "aa bb\ncc dd\nbb ee\nff gg"
        let (out, _) = runSearch(text, "://s/bb/XX/g", 0, SearchOptions(), "bb")
        XCTAssertEqual(out.text, "aa bb\ncc dd\nXX ee\nff gg")
        let (out2, _) = runSearch(text, "://", 0, SearchOptions(), nil)
        XCTAssertEqual(out2.message, "E35: No previous regular expression")
    }

    // core/crates/vim/src/ex.rs::tests::pattern_substitute_pattern_overwrites_address_pattern
    func testPatternSubstituteOverwritesAddressPattern() {
        let text = "aa bb\ncc dd\nbb cc\nff gg"
        let (out, search) = runSearch(text, ":/bb/s/cc/DD/", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "aa bb\ncc dd\nbb DD\nff gg")
        XCTAssertEqual(search.pattern, "cc")
    }

    // core/crates/vim/src/ex.rs::tests::backwards_ranges_error_e493
    func testBackwardsRangesErrorE493() {
        let text = "aa\nbb\ncc\ndd\nee\nff"
        let (out, _) = runSearch(text, ":/ff/,/bb/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.message, "E493: Backwards range given")
        XCTAssertEqual(out.text, text)
        for cmd in [":6,2d", ":3,1d", ":3,1y", ":3,1s/o/O/g", ":3,1g/o/d", ":1,0d"] {
            let o = run(text, cmd)
            XCTAssertEqual(o.text, text, cmd)
            XCTAssertEqual(o.message, "E493: Backwards range given", cmd)
        }
        XCTAssertEqual(run(text, ":0,2d").text, "cc\ndd\nee\nff")
    }

    // core/crates/vim/src/ex.rs::tests::global_resolves_range_before_setting_its_pattern
    func testGlobalResolvesRangeBeforePattern() {
        let text = "aa x\nbb x\ncc x\ndd x"
        let (out, search) = runSearch(text, "://g/cc/d", 0, SearchOptions(), "bb")
        XCTAssertEqual(out.text, text)
        XCTAssertEqual(search.pattern, "cc")
        let (out2, search2) = runSearch(text, ":/aa/g//d", 0, SearchOptions(), "bb")
        XCTAssertEqual(out2.text, "bb x\ncc x\ndd x")
        XCTAssertEqual(search2.pattern, "aa")
    }

    // core/crates/vim/src/ex.rs::tests::failed_pattern_address_sets_search_pattern
    func testFailedPatternAddressSetsSearchPattern() {
        let text = "l1\nl2\nl3\nl4\nl5"
        let (out, search) = runSearch(text, ":/zz/", 0, SearchOptions(), "l2")
        XCTAssertEqual(out.message, "E486: Pattern not found: zz")
        XCTAssertEqual(search.pattern, "zz")
    }

    // core/crates/vim/src/ex.rs::tests::pattern_address_smartcase_counts_non_ascii_uppercase
    func testPatternAddressSmartcaseNonASCII() {
        let text = "éclair\nÉclair\nzz"
        var options = SearchOptions()
        options.ignorecase = true
        options.smartcase = true
        let (out, _) = runSearch(text, ":/É/", 7, options, nil)
        XCTAssertEqual(out.cursor, 7)
    }

    // core/crates/vim/src/ex.rs::tests::out_of_range_command_addresses_error_e16
    func testOutOfRangeAddressesE16() {
        let five = "l1\nl2\nl3\nl4\nl5"
        for cmd in [":1,999d", ":999d", ":$+1d", ":2m999", ":999s/l5/L5/"] {
            let out = run(five, cmd)
            XCTAssertEqual(out.text, five, cmd)
            XCTAssertEqual(out.message, "E16: Invalid range", cmd)
        }
        let (out, _) = runSearch(five, ":.+1s/l5/L5/", 12, SearchOptions(), nil)
        XCTAssertEqual(out.text, five)
        XCTAssertEqual(out.message, "E16: Invalid range")
    }

    // core/crates/vim/src/ex.rs::tests::zero_and_offset_addresses_at_the_edge_stay_legal
    func testZeroAndOffsetAddressesLegal() {
        let five = "l1\nl2\nl3\nl4\nl5"
        XCTAssertEqual(run(five, ":1-1d").text, "l2\nl3\nl4\nl5")
        XCTAssertEqual(run(five, ":0d").text, "l2\nl3\nl4\nl5")
    }

    // core/crates/vim/src/ex.rs::tests::pattern_address_offsets_still_clamp
    func testPatternAddressOffsetsClamp() {
        let text = "l1\nl2 foo\nl3\nl4\nl5"
        XCTAssertEqual(run(text, ":/foo/+999d").text, "l1\nl2 foo\nl3\nl4")
    }

    // core/crates/vim/src/ex.rs::tests::goto_overflow_and_underflow_error_e16
    func testGotoOverflowUnderflowE16() {
        let five = "l1\nl2\nl3\nl4\nl5"
        for cmd in [":999", ":1+99", ":$+1", ":1-2", ":-5"] {
            let out = run(five, cmd)
            XCTAssertEqual(out.text, five, cmd)
            XCTAssertEqual(out.cursor, 0, cmd)
            XCTAssertEqual(out.message, "E16: Invalid range", cmd)
        }
        XCTAssertEqual(run(five, ":5").cursor, 12)
        XCTAssertEqual(run(five, ":0").cursor, 0)
    }

    // core/crates/vim/src/ex.rs::tests::pattern_delete_and_regex_pattern
    func testPatternDeleteAndRegexPattern() {
        let text = "aa bb\ncc dd\nbb ee\nff gg"
        let (out, _) = runSearch(text, ":/bb/d", 0, SearchOptions(), nil)
        XCTAssertEqual(out.text, "aa bb\ncc dd\nff gg")
        let (out2, _) = runSearch(text, ":/b./s/bb/XX/g", 0, SearchOptions(), nil)
        XCTAssertEqual(out2.text, "aa bb\ncc dd\nXX ee\nff gg")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_ampersand_flag_reuses_global
    func testAmpFlagReusesGlobal() {
        let out = runWithLast("b b b", ":s/b/c/&", "/a/b/g")
        XCTAssertEqual(out.text, "c c c")
        XCTAssertEqual(out.substituted, 3)
        XCTAssertEqual(out.lastSubstitute, "/b/c/g")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_ampersand_flag_reuses_case_but_typed_wins
    func testAmpFlagCaseReuse() {
        let out = runWithLast("X", ":s/x/w/&", "/x/Q/i")
        XCTAssertEqual(out.text, "w")
        let out2 = runWithLast("X", ":s/x/w/&I", "/x/Q/i")
        XCTAssertEqual(out2.text, "X")
        XCTAssertEqual(out2.message, "E486: Pattern not found: x")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_ampersand_flag_merges_typed_flags
    func testAmpFlagMergesTypedFlags() {
        let out = runWithLast("y y", ":s/y/z/&n", "/x/y/g")
        XCTAssertEqual(out.text, "y y")
        XCTAssertEqual(out.substituted, 2)
        XCTAssertEqual(out.message, "2")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_ampersand_flag_without_previous_is_noop
    func testAmpFlagNoPrevious() {
        let out = run("a a", ":s/a/b/&")
        XCTAssertEqual(out.text, "b a")
        XCTAssertEqual(out.lastSubstitute, "/a/b/")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_ampersand_flag_must_lead
    func testAmpFlagMustLead() {
        XCTAssertThrowsError(try parseEx(":s/a/b/g&"))
        if case .substitute(_, _, _, let flags, _) = try! parseEx(":s/a/b/&g") {
            XCTAssertTrue(flags.reuseLast)
            XCTAssertTrue(flags.global)
        } else {
            XCTFail()
        }
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_uses_previous_replacement
    func testTildeUsesPreviousReplacement() {
        let first = run("foo foo", ":s/foo/bar/")
        XCTAssertEqual(first.text, "bar foo")
        let out = runWithLast(first.text, ":s/foo/~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "bar bar")
        XCTAssertEqual(out.lastSubstitute, "/foo/bar/")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_chain_stays_resolved
    func testTildeChainResolved() {
        let first = run("foo bar", ":s/foo/baz/")
        let second = runWithLast(first.text, ":s/baz/~/", first.lastSubstitute)
        XCTAssertEqual(second.text, "baz bar")
        let out = runWithLast(second.text, ":s/bar/~/", second.lastSubstitute)
        XCTAssertEqual(out.text, "baz baz")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_without_previous_is_empty
    func testTildeWithoutPrevious() {
        XCTAssertEqual(run("foo", ":s/foo/~/").text, "")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_honours_case_operators
    func testTildeCaseOperators() {
        let first = run("foo", ":s/foo/bar/")
        let out = runWithLast(first.text, ":s/bar/\\U~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "BAR")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_escaped_tilde_is_literal
    func testEscapedTildeLiteral() {
        let first = run("foo", ":s/zz/baz/")
        XCTAssertEqual(first.text, "foo")
        let out = runWithLast(first.text, ":s/foo/\\~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "~")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_reexpands_previous_template
    func testTildeReexpandsTemplate() {
        let first = run("fx", ":s/(f)oo/\\1x/")
        let out = runWithLast(first.text, ":s/fx/~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "x")
        let first2 = run("ab cd", ":s/(a)b/&-&/")
        XCTAssertEqual(first2.text, "ab cd")
        let out2 = runWithLast(first2.text, ":s/cd/~/", first2.lastSubstitute)
        XCTAssertEqual(out2.text, "ab cd-cd")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_pattern_tilde_matches_previous_replacement_literally
    func testPatternTildeLiteral() {
        let first = run("b.r bxr", ":s/foo/b.r/")
        let out = runWithLast(first.text, ":s/~/x/", first.lastSubstitute)
        XCTAssertEqual(out.text, "x bxr")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_double_backslash_then_tilde
    func testDoubleBackslashTilde() {
        let first = run("foo", ":s/zz/baz/")
        let out = runWithLast(first.text, ":s/foo/\\\\~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "\\baz")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_pattern_tilde_inside_class_is_literal
    func testPatternTildeInsideClass() {
        let first = run("a ~ b bar", ":s/foo/bar/")
        let out = runWithLast(first.text, ":s/[~]/Y/", first.lastSubstitute)
        XCTAssertEqual(out.text, "a Y b bar")
        let out2 = runWithLast("~ x", ":s/[^~]/Y/", "/foo/bar/")
        XCTAssertEqual(out2.text, "~Yx")
        let out3 = runWithLast("a ~ b", ":s/[a~]/Y/", "/foo/bar/")
        XCTAssertEqual(out3.text, "Y ~ b")
        let out4 = runWithLast("a ~ b ]", ":s/[]~]/Y/", "/foo/bar/")
        XCTAssertEqual(out4.text, "a Y b ]")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_pattern_escaped_tilde_is_literal_in_magic
    func testPatternEscapedTildeMagic() {
        let out = runWithLast("~ bar", ":s/\\~/Y/", "/foo/bar/")
        XCTAssertEqual(out.text, "Y bar")
        XCTAssertEqual(out.lastSubstitute, "/~/Y/")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_pattern_tilde_is_magic_dependent
    func testPatternTildeMagicDependent() {
        XCTAssertEqual(runWithLast("~ bar", ":s/\\M~/Y/", "/foo/bar/").text, "Y bar")
        XCTAssertEqual(runWithLast("~ bar", ":s/\\M\\~/Y/", "/foo/bar/").text, "~ Y")
        XCTAssertEqual(runWithLast("~ bar", ":s/\\V~/Y/", "/foo/bar/").text, "Y bar")
        XCTAssertEqual(runWithLast("bar ~", ":s/\\V\\~/Y/", "/foo/bar/").text, "Y ~")
        XCTAssertEqual(runWithLast("foo bar", ":s/\\v~/x/", "/foo/bar/").text, "foo x")
        XCTAssertEqual(runWithLast("a ~ b", ":s/\\v[~]/Y/", "/foo/bar/").text, "a Y b")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_pattern_tilde_escapes_previous_per_mode
    func testPatternTildeEscapesPerMode() {
        let out = runWithLast("a(b aab", ":s/\\v~/x/", "/zz/a(b/")
        XCTAssertEqual(out.text, "x aab")
        let out2 = runWithLast("a\\1 ax", ":s/~/x/", "/zz/a\\1/")
        XCTAssertEqual(out2.text, "x ax")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_previous_containing_delimiter_survives
    func testTildePreviousDelimiterSurvives() {
        let first = run("foo", ":s/zz/a\\/b/")
        let out = runWithLast(first.text, ":s/foo/~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "a/b")
        XCTAssertEqual(out.lastSubstitute, "/foo/a\\/b/")
        let first2 = run("a/b axb", ":s/zz/a\\/b/")
        let out2 = runWithLast(first2.text, ":s/~/x/", first2.lastSubstitute)
        XCTAssertEqual(out2.text, "x axb")
        XCTAssertEqual(out2.lastSubstitute, "/a\\/b/x/")
        let out3 = runWithLast("a/b", ":s", out2.lastSubstitute)
        XCTAssertEqual(out3.text, "x")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_previous_containing_tilde
    func testTildePreviousContainingTilde() {
        let first = run("foo", ":s/zz/\\~/")
        let out = runWithLast(first.text, ":s/foo/~/", first.lastSubstitute)
        XCTAssertEqual(out.text, "~")
        XCTAssertEqual(out.lastSubstitute, "/foo/\\~/")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_replacement_ignores_pattern_magic_prefix
    func testTildeReplacementIgnoresPatternMagic() {
        XCTAssertEqual(runWithLast("foo", ":s/\\Vfoo/~/", "/zz/bar/").text, "bar")
        XCTAssertEqual(runWithLast("foo", ":s/\\Mfoo/\\~/", "/zz/bar/").text, "~")
    }

    // core/crates/vim/src/ex.rs::tests::substitute_tilde_keeps_crlf_line_endings
    func testTildeKeepsCRLF() {
        let first = run("foo\r\nfoo\r\n", ":s/zz/bar/")
        let out = runWithLast(first.text, ":%s/foo/~/g", first.lastSubstitute)
        XCTAssertEqual(out.text, "bar\r\nbar\r\n")
    }

    // core/crates/vim/src/ex.rs::tests::bare_write_effects_carry_current_filename
    func testBareWriteCarriesFilename() {
        func exec(_ cmdLine: String, _ filename: String?) -> [ExEffect] {
            var search = SearchState()
            let cmd = try! parseEx(cmdLine)
            let ctx = ExContext(
                filename: filename, modified: true, lastSubstitute: nil,
                marks: [], shiftwidth: 8)
            return executeEx("code\n", 0, &search, cmd, ctx).effects
        }
        let named = "/aoc/src/main/java/Day15.java"
        XCTAssertEqual(exec(":w", named), [.write(path: named, range: nil)])
        XCTAssertEqual(
            exec(":wq", named),
            [.writeQuit(onlyIfModified: false, force: false, path: named, range: nil)])
        XCTAssertEqual(
            exec(":x", named),
            [.writeQuit(onlyIfModified: true, force: false, path: named, range: nil)])
        XCTAssertEqual(exec(":w other.java", named), [.write(path: "other.java", range: nil)])
        XCTAssertEqual(exec(":w", nil), [.write(path: nil, range: nil)])
    }

    // core/crates/vim/src/ex.rs::tests::move_copy_yank_parse_and_execute
    func testMoveCopyYank() {
        if case .move = try! parseEx(":m .+1") {} else { XCTFail() }
        if case .move = try! parseEx(":move $") {} else { XCTFail() }
        if case .copy = try! parseEx(":2t.") {} else { XCTFail() }
        if case .copy = try! parseEx(":copy 3") {} else { XCTFail() }
        if case .copy = try! parseEx(":co 3") {} else { XCTFail() }
        if case .yank(_, let reg) = try! parseEx(":1,2yank a") {
            XCTAssertEqual(reg, .named("a"))
        } else {
            XCTFail()
        }
        XCTAssertThrowsError(try parseEx(":m"))
        XCTAssertThrowsError(try parseEx(":2t"))
        XCTAssertThrowsError(try parseEx(":2t. junk"))
        let out = run("a\nb\nc\nd", ":2m4")
        XCTAssertEqual(out.text, "a\nc\nd\nb")
        XCTAssertEqual(out.cursor, 6)
        let out2 = run("a\nb\nc\nd", ":m .+1")
        XCTAssertEqual(out2.text, "b\na\nc\nd")
        XCTAssertEqual(out2.cursor, 2)
        let out3 = run("a\nb\nc\nd", ":2,3m1")
        XCTAssertEqual(out3.text, "a\nb\nc\nd")
        XCTAssertEqual(out3.cursor, 2)
        let out4 = run("a\nb\nc\nd", ":2,3m0")
        XCTAssertEqual(out4.text, "b\nc\na\nd")
        XCTAssertEqual(out4.cursor, 0)
        for cmd in [":2m0-1", ":1m0+999", ":1t0-1", ":1t0+999"] {
            let o = run("a\nb\nc\nd", cmd)
            XCTAssertEqual(o.text, "a\nb\nc\nd", cmd)
            XCTAssertEqual(o.message, "E16: Invalid range", cmd)
        }
        XCTAssertEqual(run("a\nb\nc\nd", ":3m0+1").text, "a\nc\nb\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ":1t0+4").text, "a\nb\nc\nd\na")
        let selfMove = run("a\nb\nc\nd", ":2,3m2")
        XCTAssertEqual(selfMove.text, "a\nb\nc\nd")
        XCTAssertTrue(selfMove.message?.hasPrefix("E134") == true)
        XCTAssertEqual(run("a\nb\nc", ":move $").text, "b\nc\na")
        let c1 = run("a\nb\nc\nd", ":1t3")
        XCTAssertEqual(c1.text, "a\nb\nc\na\nd")
        XCTAssertEqual(c1.cursor, 6)
        XCTAssertEqual(run("a\nb\nc\nd", ":2t2").text, "a\nb\nb\nc\nd")
        let y = run("a\nb\nc", ":2y")
        XCTAssertEqual(y.text, "a\nb\nc")
        XCTAssertEqual(y.yanked?.0, .unnamed)
        XCTAssertEqual(y.yanked?.1, "b")
        let y2 = run("a\nb\nc", ":1,2y a")
        XCTAssertEqual(y2.yanked?.1, "a\nb")
        XCTAssertNil(y2.deleted)
    }

    // core/crates/vim/src/ex.rs::tests::address_blanks_are_accepted
    func testAddressBlanks() {
        XCTAssertEqual(run("a\nb\nc\nd", ":1, 3d").text, "d")
        XCTAssertEqual(run("a\nb\nc\nd", ":1 ,3d").text, "d")
        XCTAssertEqual(run("a\nb\nc\nd", ":1 , 3d").text, "d")
        XCTAssertEqual(run("a\nb\nc\nd", ":1,\t2d").text, "c\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ": 2d").text, "a\nc\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ":2 +1d").text, "a\nb\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ":2+ 1d").text, "a\nb\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ":2 + 1d").text, "a\nb\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ":1m3 -1").text, "b\na\nc\nd")
        XCTAssertEqual(run("a\nb\nc\nd", ":1m 3").text, "b\nc\na\nd")
        if case .delete(let r?, _) = try! parseEx(":,2d") {
            XCTAssertEqual(r.start.base, .dot)
            XCTAssertEqual(r.end.base, .absolute(2))
        } else {
            XCTFail()
        }
        if case .delete(let r?, _) = try! parseEx(":2,d") {
            XCTAssertEqual(r.start.base, .absolute(2))
            XCTAssertEqual(r.end.base, .dot)
        } else {
            XCTFail()
        }
        let (out, _) = runSearch("a\nb\nc\nd", ":,2d", 4, SearchOptions(), nil)
        XCTAssertEqual(out.text, "a\nb\nc\nd")
        XCTAssertEqual(out.message, "E493: Backwards range given")
        let (out2, _) = runSearch("a\nb\nc\nd", ":1,d", 4, SearchOptions(), nil)
        XCTAssertEqual(out2.text, "d")
        XCTAssertThrowsError(try parseEx(":1,!"))
        XCTAssertThrowsError(try parseEx(":,!"))
    }

    // core/crates/vim/src/ex.rs::tests::global_empty_cmd_prints
    func testGlobalEmptyCmdPrints() {
        let out = run("foo1\nbar\nfoo2", ":g/foo/")
        XCTAssertEqual(out.text, "foo1\nbar\nfoo2")
        XCTAssertEqual(out.message, "foo1\nfoo2")
        XCTAssertEqual(out.cursor, 9)
        let out2 = run("foo1\nbar", ":g/zzz/")
        XCTAssertNil(out2.message)
        XCTAssertEqual(out2.cursor, 0)
    }

    // core/crates/vim/src/ex.rs::tests::buffer_window_tab_navigation_executes_to_shell_commands
    func testBufferNavExecutes() {
        let cases: [(String, [ExEffect])] = [
            (":bnext", [.command("buffer.nextTab")]),
            (":bprevious", [.command("buffer.previousTab")]),
            (":bfirst", [.command("buffer.firstTab")]),
            (":blast", [.command("buffer.lastTab")]),
            (":split", [.command("window.splitBelow")]),
            (":vsplit", [.command("window.splitRight")]),
            (":close", [.command("window.close")]),
            (":only", [.command("window.closeOthers")]),
            (":tabnext", [.command("buffer.nextTab")]),
            (":tablast", [.command("buffer.lastTab")]),
        ]
        for (cmd, want) in cases {
            let out = run("one\ntwo", cmd)
            XCTAssertEqual(out.effects, want, cmd)
            XCTAssertEqual(out.text, "one\ntwo", cmd)
            XCTAssertNil(out.message, cmd)
        }
        XCTAssertEqual(
            run("one\ntwo", ":vsplit foo.txt").effects,
            [.command("window.splitRight"), .edit(path: "foo.txt", force: false)])
        XCTAssertEqual(
            run("one", ":buffer foo.txt").effects,
            [.bufferSwitch(range: nil, name: "foo.txt", force: false)])
    }

    // core/crates/vim/src/state.rs global/delete/feed tests.
    // core/crates/vim/src/state.rs::global_delete_and_substitute_via_feed
    func testGlobalDeleteSubstituteFeed() {
        var s = st("foo1\nbar\nfoo2")
        s.feed(":g/foo/d<CR>")
        XCTAssertEqual(s.text, "bar")
        XCTAssertEqual(s.registers.get(.numbered(1))?.text, "foo2")
        s = st("foo1\nbar\nfoo2")
        s.feed(":v/foo/d<CR>")
        XCTAssertEqual(s.text, "foo1\nfoo2")
        s = st("foo1\nbar\nfoo2")
        s.feed(":g/foo/s/foo/FOO/g<CR>")
        XCTAssertEqual(s.text, "FOO1\nbar\nFOO2")
        s = st("foo1\nfoo2\nfoo3")
        s.feed(":1,2g/foo/d<CR>")
        XCTAssertEqual(s.text, "foo3")
        s = st("foo1\nbar\nfoo2")
        s.feed(":g/foo/d<CR>")
        s.feed("u")
        XCTAssertEqual(s.text, "foo1\nbar\nfoo2")
    }

    // core/crates/vim/src/state.rs::global_resolves_range_before_setting_its_pattern_via_feed
    func testGlobalResolvesRangeViaFeed() {
        let s = st("aa x\nbb x\ncc x\ndd x")
        s.feed("/bb<CR>")
        s.feed("gg")
        s.feed("://g/cc/d<CR>")
        XCTAssertEqual(s.text, "aa x\nbb x\ncc x\ndd x")
    }

    // core/crates/vim/src/state.rs::normal_command_ranges_via_feed
    func testNormalCommandRangesFeed() {
        var s = st("aa\n  bb\ncc")
        s.feed(":2normal ix<CR>")
        XCTAssertEqual(s.text, "aa\nx  bb\ncc")
        XCTAssertEqual(s.mode, .normal)
        s = st("aa\nbb\ncc")
        s.feed(":%normal A!<CR>")
        XCTAssertEqual(s.text, "aa!\nbb!\ncc!")
        XCTAssertEqual(s.cursor, 10)
        s = st("aa\nbb\ncc")
        s.feed(":2,3normal A!<CR>")
        XCTAssertEqual(s.text, "aa\nbb!\ncc!")
        s = st("aa\nbb")
        s.feed(":normal ix<C-V><Esc>j<CR>")
        XCTAssertEqual(s.text, "xaa\nbb")
        XCTAssertEqual(s.cursor, 4)
        s = st("aa\nbb")
        s.feed(":%normal A!<CR>")
        s.feed("u")
        XCTAssertEqual(s.text, "aa\nbb")
    }

    // core/crates/vim/src/state.rs::global_with_normal_inner_via_feed
    func testGlobalWithNormalInnerFeed() {
        let s = st("  foo a\nbar\n  foo b")
        s.feed(":g/foo/normal ix<CR>")
        XCTAssertEqual(s.search.pattern, "foo")
        XCTAssertEqual(s.text, "x  foo a\nbar\nx  foo b")
        XCTAssertEqual(s.mode, .normal)
    }

    // core/crates/vim/src/state.rs::delete_command_and_registers_via_feed
    func testDeleteCommandRegistersFeed() {
        var s = st("one\ntwo\nthree")
        s.feed(":2d<CR>")
        XCTAssertEqual(s.text, "one\nthree")
        XCTAssertEqual(s.registers.get(.numbered(1))?.text, "two")
        XCTAssertEqual(s.registers.get(.unnamed)?.text, "two")
        s = st("one\ntwo\nthree")
        s.feed(":2d a<CR>")
        XCTAssertEqual(s.registers.get(.named("a"))?.text, "two")
        XCTAssertEqual(s.registers.get(.numbered(1))?.text, "two")
        s = st("one\ntwo")
        s.feed(":1d _<CR>")
        XCTAssertEqual(s.text, "two")
        XCTAssertNil(s.registers.get(.numbered(1)))
    }

    // core/crates/vim/tests/ideavimrc.rs::ex_echo_evaluates_expressions
    func testExEchoEvaluatesExpressions() {
        let s = st("x")
        s.loadShippedIdeavimrc()
        let cases: [(String, String)] = [
            (":echo 'hi there'<CR>", "hi there"),
            (":ech \"a\" . 'b'<CR>", "ab"),
            (":echo 1 + 2<CR>", "3"),
            (":echo 1 + 2 . 3<CR>", "33"),
            (":echo (1 + 2) * 3<CR>", "9"),
            (":echo 1 2 3<CR>", "1 2 3"),
            (":echo \"12x\" + 1<CR>", "13"),
            (":echo 1 / 0<CR>", "9223372036854775807"),
            (":echo 5 % 0<CR>", "0"),
            (":echo 'it''s'<CR>", "it's"),
            (":echo g:lazyvim_which_key<CR>", "1"),
            (":echo &number<CR>", "1"),
            (":echo &scrolloff<CR>", "4"),
            (":echo &nosuchopt<CR>", "E113: Unknown option: nosuchopt"),
            (":echo g:nope<CR>", "E121: Undefined variable: g:nope"),
            (":echo hello<CR>", "E121: Undefined variable: hello"),
            (":echo 1 +<CR>", "E15: Invalid expression: \"1 +\""),
            (":echo<CR>", ""),
            (":echo 'x' . 1 + 2<CR>", "2"),
            (":echo 1 . 'x' + 2<CR>", "3"),
            (":echo 1 .. 2<CR>", "12"),
            (":echo 017<CR>", "15"),
            (":echo 019<CR>", "19"),
            (":echo 0x10<CR>", "16"),
            (":echo 0b101<CR>", "5"),
            (":echo 0o17<CR>", "15"),
            (":echo -0x10<CR>", "-16"),
            (":echo '0100' + 0<CR>", "64"),
            (":echo '0x10' + 0<CR>", "16"),
            (":echo '0b102' + 0<CR>", "2"),
            (":echo '+8' + 0<CR>", "0"),
            (":echo ' 12' + 0<CR>", "0"),
            (":echo !0<CR>", "1"),
            (":echo !'foo'<CR>", "1"),
            (":echo 0o18<CR>", "E15: Invalid expression: \"0o18\""),
            (":echo 1e3<CR>", "E15: Invalid expression: \"1e3\""),
            (":echo &nu<CR>", "1"),
            (":echo lazyvim_which_key<CR>", "1"),
            (":echo l:nope<CR>", "E121: Undefined variable: l:nope"),
        ]
        for (keys, want) in cases {
            let fx = s.feed(keys)
            XCTAssertEqual(messages(fx), [want], keys)
        }
    }
}
