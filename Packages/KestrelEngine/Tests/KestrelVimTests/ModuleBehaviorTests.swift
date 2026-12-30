// Additional module behaviour tests ported from core/crates/vim/src.
import XCTest

@testable import KestrelVim

final class OptionsModuleTests: XCTestCase {
    // core/crates/vim/src/options.rs::tests::set_forms
    func testSetForms() throws {
        var o = VimOptions()
        try o.applyToken("number")
        XCTAssertTrue(o.number)
        try o.applyToken("nonumber")
        XCTAssertFalse(o.number)
        try o.applyToken("number!")
        XCTAssertTrue(o.number)
        try o.applyToken("nowrap")
        XCTAssertFalse(o.wrap)
        try o.applyToken("wrap!")
        XCTAssertTrue(o.wrap)
        try o.applyToken("scrolloff=4")
        XCTAssertEqual(o.scrolloff, 4)
        try o.applyToken("rnu")
        XCTAssertTrue(o.relativenumber)
        try o.applyToken("timeoutlen=500")
        XCTAssertEqual(o.timeoutlen, 500)
    }

    // core/crates/vim/src/options.rs::tests::clipboard_and_ignored_idea_options
    func testClipboardAndIdeaOptions() throws {
        var o = VimOptions()
        try o.applyToken("clipboard=unnamedplus,ideaput")
        XCTAssertTrue(o.unnamedplus && o.ideaput)
        try o.applyToken("clipboard-=unnamedplus")
        XCTAssertFalse(o.unnamedplus)
        XCTAssertTrue(o.ideaput)
        try o.applyToken("ideajoin")
        try o.applyToken("idearefactormode=select")
        XCTAssertTrue(o.ideajoin)
        XCTAssertEqual(o.idearefactormode, "select")
    }

    // core/crates/vim/src/options.rs::tests::plugin_and_which_key_toggles
    func testPluginAndWhichKeyToggles() throws {
        var o = VimOptions()
        for token in ["commentary", "surround", "mini-ai", "argtextobj", "NERDTree"] {
            try o.applyToken(token)
        }
        XCTAssertTrue(o.commentary && o.surround && o.miniAI && o.argtextobj)
        try o.applyToken("which-key")
        XCTAssertTrue(o.whichKey)
        try o.applyToken("nowhich-key")
        XCTAssertFalse(o.whichKey)
        try o.applyToken("nerdtree")
        XCTAssertTrue(o.nerdtree)
    }

    // core/crates/vim/src/options.rs::tests::highlightedyank_toggle_forms
    func testHighlightedyank() throws {
        var o = VimOptions()
        XCTAssertFalse(o.highlightedyank)
        try o.applyToken("highlightedyank")
        XCTAssertTrue(o.highlightedyank)
        XCTAssertEqual(try o.queryToken("highlightedyank?"), "highlightedyank")
        try o.applyToken("highlightedyank!")
        XCTAssertFalse(o.highlightedyank)
        try o.applyToken("highlightedyank!")
        XCTAssertTrue(o.highlightedyank)
        try o.applyToken("nohighlightedyank")
        XCTAssertFalse(o.highlightedyank)
    }

    // core/crates/vim/src/options.rs::tests::unknown_and_bad_values_error
    func testUnknownAndBadValuesError() {
        var o = VimOptions()
        XCTAssertTrue((try? o.applyToken("frobnicate")) == nil)
        XCTAssertThrowsError(try o.applyToken("scrolloff"))
        XCTAssertThrowsError(try o.applyToken("scrolloff=wide"))
        XCTAssertThrowsError(try o.applyToken("number=true"))
    }

    // core/crates/vim/src/options.rs::tests::query_token_reports_current_values
    func testQueryToken() throws {
        var o = VimOptions()
        XCTAssertEqual(try o.queryToken("number?"), "nonumber")
        XCTAssertEqual(try o.queryToken("nu?"), "nonumber")
        XCTAssertEqual(try o.queryToken("nonumber?"), "nonumber")
        try o.applyToken("number")
        XCTAssertEqual(try o.queryToken("number?"), "number")
        XCTAssertTrue(o.number)
        XCTAssertEqual(try o.queryToken("scrolloff?"), "scrolloff=0")
        try o.applyToken("scrolloff=4")
        XCTAssertEqual(try o.queryToken("so?"), "scrolloff=4")
        XCTAssertEqual(try o.queryToken("clipboard?"), "clipboard=")
        try o.applyToken("clipboard=unnamedplus,ideaput")
        XCTAssertEqual(try o.queryToken("clipboard?"), "clipboard=unnamedplus,ideaput")
        XCTAssertEqual(try o.queryToken("idearefactormode?"), "idearefactormode=")
        XCTAssertThrowsError(try o.queryToken("frobnicate?"))
    }

    // core/crates/vim/src/options.rs::tests::describe_all_lists_every_option_sorted
    func testDescribeAll() throws {
        var o = VimOptions()
        try o.applyToken("number")
        try o.applyToken("scrolloff=3")
        let lines = o.describeAll().split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 29)
        XCTAssertTrue(lines.contains("nohighlightedyank"))
        XCTAssertTrue(lines.contains("number"))
        XCTAssertTrue(lines.contains("wrap"))
        XCTAssertTrue(lines.contains("scrolloff=3"))
        XCTAssertTrue(lines.contains("clipboard="))
        XCTAssertEqual(lines[0], "noargtextobj")
    }

    // core/crates/vim/src/options.rs::tests::search_options_follow_flags
    func testSearchOptionsFollowFlags() throws {
        var o = VimOptions()
        for t in ["ignorecase", "smartcase", "hlsearch", "incsearch"] { try o.applyToken(t) }
        let s = o.searchOptions()
        XCTAssertTrue(s.ignorecase && s.smartcase && s.hlsearch && s.incsearch && s.wrapscan)
    }

    // core/crates/vim/src/options.rs::tests::fold_options_parse_query_describe_and_clamp
    func testFoldOptions() throws {
        var o = VimOptions()
        XCTAssertTrue(o.foldenable)
        XCTAssertEqual(o.foldlevel, 99)
        XCTAssertEqual(try o.queryToken("foldenable?"), "foldenable")
        XCTAssertEqual(try o.queryToken("fen?"), "foldenable")
        XCTAssertEqual(try o.queryToken("foldlevel?"), "foldlevel=99")
        XCTAssertEqual(try o.queryToken("fdl?"), "foldlevel=99")
        XCTAssertTrue(isKnownOption("foldenable"))
        XCTAssertTrue(isKnownOption("fdl"))
        try o.applyToken("nofoldenable")
        XCTAssertFalse(o.foldenable)
        XCTAssertEqual(try o.queryToken("foldenable?"), "nofoldenable")
        try o.applyToken("foldenable!")
        XCTAssertTrue(o.foldenable)
        try o.applyToken("fen")
        XCTAssertTrue(o.foldenable)
        try o.applyToken("foldlevel=0")
        XCTAssertEqual(o.foldlevel, 0)
        try o.applyToken("fdl=12")
        XCTAssertEqual(o.foldlevel, 12)
        try o.applyToken("foldlevel=200")
        XCTAssertEqual(o.foldlevel, 99)
        try o.applyToken("foldlevel=-3")
        XCTAssertEqual(o.foldlevel, 0)
        XCTAssertThrowsError(try o.applyToken("foldlevel=loud"))
        XCTAssertThrowsError(try o.applyToken("foldenable=true"))
        XCTAssertThrowsError(try o.applyToken("frobnicate"))
    }
}

final class KeymapModuleTests: XCTestCase {
    // core/crates/vim/src/keymap_vim.rs::tests::lhs_leader_and_angles
    func testLhsLeaderAndAngles() throws {
        XCTAssertEqual(
            try tokenizeLhs("<leader>ff", " ", "\\"), [.char(" "), .char("f"), .char("f")])
        XCTAssertEqual(try tokenizeLhs("<leader><Bar>", " ", "\\"), [.char(" "), .char("|")])
        XCTAssertEqual(try tokenizeLhs("<C-h>", " ", "\\"), [.ctrl("h")])
        XCTAssertEqual(
            try tokenizeLhs("<leader>s\"", " ", "\\"), [.char(" "), .char("s"), .char("\"")])
        XCTAssertEqual(try tokenizeLhs("[b", " ", "\\"), [.char("["), .char("b")])
        XCTAssertEqual(try tokenizeLhs("<A-j>", " ", "\\"), [.alt("j")])
        XCTAssertThrowsError(try tokenizeLhs("<leader", " ", "\\"))
    }

    // core/crates/vim/src/keymap_vim.rs::tests::rhs_action_plug_nop
    func testRhsActionPlugNop() throws {
        XCTAssertEqual(try tokenizeRhs("<Action>(SaveAll)", " ", "\\"), [.action("SaveAll")])
        XCTAssertEqual(try tokenizeRhs("<Plug>YSurround", " ", "\\"), [.plug("YSurround")])
        XCTAssertEqual(try tokenizeRhs("<Nop>", " ", "\\"), [.nop])
        XCTAssertEqual(try tokenizeRhs("<C-w>h", " ", "\\"), [.key(.ctrl("w")), .key(.char("h"))])
        XCTAssertEqual(try tokenizeRhs("<C-^>", " ", "\\"), [.key(.ctrl("^"))])
        XCTAssertThrowsError(try tokenizeRhs("<Action>(SaveAll", " ", "\\"))
    }

    // core/crates/vim/src/keymap_vim.rs::tests::expr_parsing_and_eval
    func testExprParsingAndEval() throws {
        let e = try ExprSpec.parse("v:count == 0 ? 'gj' : 'j'", " ", "\\")
        XCTAssertEqual(e.evaluate(0, true), e.thenTokens)
        XCTAssertEqual(e.evaluate(5, true), e.elseTokens)
        let e2 = try ExprSpec.parse("v:searchforward ? 'nzv' : 'Nzv'", " ", "\\")
        XCTAssertEqual(e2.thenTokens, try tokenizeRhs("nzv", " ", "\\"))
        XCTAssertEqual(e2.evaluate(0, false), e2.elseTokens)
        XCTAssertThrowsError(try ExprSpec.parse("v:count == 0 ? gj : j", " ", "\\"))
        XCTAssertThrowsError(try ExprSpec.parse("mode() == 'n' ? 'x' : 'y'", " ", "\\"))
    }

    // core/crates/vim/src/keymap_vim.rs::tests::table_insert_replace_and_prefix
    func testTableInsertReplaceAndPrefix() {
        var table = MappingTable()
        table.setLeader([.char(" ")])
        let m = Mapping(
            scopes: SCOPE_NORMAL, lhs: [.char(" "), .char("f")],
            lhsDisplay: "<leader>f", rhs: [.nop], expr: nil, recursive: false, line: 1)
        table.insert(m)
        XCTAssertTrue(table.hasLonger(SCOPE_NORMAL, []))
        XCTAssertNotNil(table.exact(SCOPE_NORMAL, m.lhs))
        var m2 = m
        m2.line = 2
        table.insert(m2)
        XCTAssertEqual(table.count, 1)
        XCTAssertEqual(table.mappings[0].line, 2)
    }

    // core/crates/vim/src/keymap_vim.rs::tests::action_table_and_specs
    func testActionTableAndSpecs() {
        XCTAssertEqual(actionToCommand("SaveAll")?.commandID, "editor.saveAll")
        XCTAssertTrue(actionToCommand("Annotate")?.stub == true)
        XCTAssertTrue(actionToCommand("copilot.chat.show")?.stub == true)
        XCTAssertNil(actionToCommand("Resume"), "debugger actions are gone (office-appliance P3A)")
        XCTAssertFalse(actionToCommand("Stop")?.stub == true)
        XCTAssertNil(actionToCommand("NoSuchAction"))
        let ids = ideavimCommandSpecs().map { $0.id }
        for expected in [
            "editor.saveAll", "finder.show", "buffer.close", "git.toggleBlame",
            "ai.chat", "completion.accept", "window.splitBelow",
            "vim.listMappings",
        ] {
            XCTAssertTrue(ids.contains(expected), "\(expected) missing")
        }
        XCTAssertEqual(Set(ids).count, ids.count)
    }
}

final class ConfigModuleTests: XCTestCase {
    // core/crates/vim/src/config.rs::tests::shipped_file_loads_clean_and_complete
    func testShippedFileLoadsCleanAndComplete() {
        let cfg = VimConfig.shipped()
        XCTAssertTrue(cfg.diagnostics.isEmpty, "\(cfg.diagnostics)")
        XCTAssertTrue(cfg.options.number && cfg.options.relativenumber)
        XCTAssertEqual(cfg.options.scrolloff, 4)
        XCTAssertEqual(cfg.options.sidescrolloff, 8)
        XCTAssertFalse(cfg.options.wrap)
        XCTAssertTrue(cfg.options.incsearch && cfg.options.hlsearch)
        XCTAssertTrue(cfg.options.ignorecase && cfg.options.smartcase)
        XCTAssertTrue(cfg.options.showmode && cfg.options.showcmd)
        XCTAssertTrue(cfg.options.highlightedyank)
        XCTAssertEqual(cfg.options.timeoutlen, 500)
        XCTAssertTrue(cfg.options.unnamedplus)
        XCTAssertTrue(cfg.options.commentary && cfg.options.surround)
        XCTAssertTrue(cfg.options.miniAI && cfg.options.argtextobj)
        XCTAssertTrue(cfg.options.whichKey)
        XCTAssertFalse(cfg.options.timeout)
        XCTAssertEqual(cfg.insertTimeout, true)
        XCTAssertEqual(cfg.normalTimeout, false)
        XCTAssertEqual(cfg.handlers.count, 10)
        let descCount = cfg.globals.keys.filter { $0.hasPrefix("WhichKeyDesc_") }.count
        XCTAssertEqual(descCount, 91)
    }

    // core/crates/vim/src/config.rs::tests::shipped_mappings_cover_leader_table
    func testShippedMappingsCoverLeaderTable() {
        let cfg = VimConfig.shipped()
        let seqs = cfg.mappings.leaderSequences()
        XCTAssertEqual(seqs.count, 78, "leader sequences: \(seqs.count)")
        for seq in seqs {
            XCTAssertTrue(
                cfg.whichKey.hasDescription(seq),
                "no WhichKeyDesc for \(MappingTable.notation(seq))")
        }
        XCTAssertGreaterThan(cfg.mappings.count, 120)
        XCTAssertEqual(cfg.mappings.leader, [.char(" ")])
    }

    // core/crates/vim/src/config.rs::tests::every_action_in_shipped_file_is_known
    func testEveryActionInShippedFileIsKnown() {
        let cfg = VimConfig.shipped()
        var found = 0
        for m in cfg.mappings.mappings {
            for t in m.rhs {
                if case .action(let id) = t {
                    found += 1
                    XCTAssertNotNil(actionToCommand(id), "unknown action \(id) line \(m.line)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(found, 80)
    }

    // core/crates/vim/src/config.rs::tests::unsupported_lines_diagnose_but_load_continues
    func testUnsupportedLinesDiagnoseButLoadContinues() {
        let cfg = VimConfig.load(
            "set number\nfrobnicate this\nset notanumber=3\nlet mapleader = \",\"\nnnoremap <leader>x <Nop>\n"
        )
        XCTAssertEqual(cfg.diagnostics.count, 2)
        XCTAssertEqual(cfg.diagnostics[0].line, 2)
        XCTAssertTrue(cfg.options.number)
        XCTAssertEqual(cfg.mappings.leader, [.char(",")])
        XCTAssertNotNil(cfg.mappings.exact(SCOPE_NORMAL, [.char(","), .char("x")]))
    }

    // core/crates/vim/src/config.rs::tests::try_catch_and_if_else
    func testTryCatchAndIfElse() {
        let cfg = VimConfig.load(
            "let g:flag = 1\ntry\n  if g:flag\n    set number\n  else\n    set relativenumber\n  endif\ncatch /E518/\n  set nonumber\nendtry\n"
        )
        XCTAssertTrue(cfg.diagnostics.isEmpty)
        XCTAssertTrue(cfg.options.number && !cfg.options.relativenumber)
        let cfg2 = VimConfig.load(
            "try\n  set which-key\ncatch /E518/\n  let g:lazyvim_which_key = 0\nendtry\n")
        XCTAssertTrue(cfg2.options.whichKey)
        XCTAssertNil(cfg2.globals["lazyvim_which_key"])
        let cfg3 = VimConfig.load(
            "try\n  set nosuchoption\ncatch /E518/\n  let g:caught = 1\nendtry\n")
        XCTAssertTrue(cfg3.diagnostics.isEmpty)
        XCTAssertEqual(cfg3.globals["caught"], .int(1))
    }

    // core/crates/vim/src/config.rs::tests::action_with_noremap_warns
    func testActionWithNoremapWarns() {
        let cfg = VimConfig.load("nnoremap <leader>x <Action>(SaveAll)\n")
        XCTAssertEqual(cfg.diagnostics.count, 1)
        XCTAssertTrue(cfg.diagnostics[0].message.contains("<Action>"))
    }

    // core/crates/vim/src/config.rs::tests::augroup_autocmd_timeout_derivation
    func testAugroupAutocmdTimeoutDerivation() {
        let cfg = VimConfig.load(
            "augroup T\n  autocmd!\naugroup END\nset notimeout\naugroup T\n  autocmd InsertEnter * set timeout\n  autocmd InsertLeave * set notimeout\naugroup END\n"
        )
        XCTAssertEqual(cfg.insertTimeout, true)
        XCTAssertEqual(cfg.normalTimeout, false)
        XCTAssertEqual(cfg.autocmds.count, 2)
    }

    // core/crates/vim/src/config.rs::tests::unmap_removes_mapping
    func testUnmapRemovesMapping() {
        let cfg = VimConfig.load("nnoremap zz:w<CR>\nnunmap zz\n")
        XCTAssertTrue(cfg.mappings.isEmpty)
    }

    // core/crates/vim/src/config.rs::tests::never_panics_on_garbage
    func testNeverPanicsOnGarbage() {
        for text in [
            "", "\" just a comment", "let", "let mapleader =", "nnoremap <leader",
            "<Action>(\nnmap ", "if\nelse\nendif\nendif\ntry\ncatch\nendtry\nendtry\n",
            "set =\nset !\nlet g:x = \"unterminated\n", "\u{0}\u{fffd} set number",
        ] {
            _ = VimConfig.load(text)
        }
    }
}

final class WhichKeyModuleTests: XCTestCase {
    private func globals(_ pairs: [String: VimValue]) -> [String: VimValue] { pairs }

    // core/crates/vim/src/whichkey.rs::tests::parses_descriptions_groups_and_hidden
    func testParsesDescriptionsGroupsAndHidden() {
        var g: [String: VimValue] = [
            "WhichKeyDesc_f": .string("<leader>f Files"),
            "WhichKeyDesc_ff": .string("<leader>ff Find file"),
            "WhichKeyDesc_insert_escape": .string("jj"),
            "WhichKey_DefaultDelay": .string("200"),
            "WhichKey_ProcessUnknownMappings": .string("false"),
            "WhichKey_SortOrder": .string("by_key_prefix_first"),
        ]
        g["lazyvim_which_key"] = .int(1)
        let model = WhichKeyModel.fromGlobals(g, [.char(" ")])
        XCTAssertEqual(model.defaultDelayMs, 200)
        XCTAssertFalse(model.processUnknownMappings)
        let f = model.describe([.char(" "), .char("f")])!
        XCTAssertTrue(f.isGroup)
        XCTAssertEqual(f.description, "Files")
        XCTAssertEqual(model.hiddenKeys(), [[.char("j"), .char("j")]])
        let pending = model.pending([.char(" ")])
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].description, "Files")
        XCTAssertTrue(model.hasDescription([.char(" "), .char("f"), .char("f")]))
    }

    // core/crates/vim/src/whichkey.rs::tests::groups_sort_first
    func testGroupsSortFirst() {
        let g: [String: VimValue] = [
            "WhichKeyDesc_ff": .string("<leader>ff Find file"),
            "WhichKeyDesc_f": .string("<leader>f Files"),
            "WhichKeyDesc_b": .string("<leader>b Buffers"),
            "WhichKeyDesc_bb": .string("<leader>bb Alternate file"),
        ]
        let model = WhichKeyModel.fromGlobals(g, [.char(" ")])
        let pending = model.pending([.char(" ")])
        XCTAssertTrue(pending[0].isGroup && pending[1].isGroup)
        XCTAssertEqual(pending[0].description, "Buffers")
    }
}

final class SneakEasymotionTests: XCTestCase {
    // core/crates/vim/src/sneak.rs::tests::forward_and_backward_counts
    func testSneakForwardBackwardCounts() {
        let text = "hello world hello"
        XCTAssertEqual(sneakTarget(text, 0, "lo", false, 1), 3)
        XCTAssertEqual(sneakTarget(text, 0, "lo", false, 2), 15)
        XCTAssertNil(sneakTarget(text, 0, "lo", false, 3))
        XCTAssertEqual(sneakTarget(text, 16, "lo", true, 1), 15)
        XCTAssertEqual(sneakTarget(text, 16, "lo", true, 2), 3)
        XCTAssertNil(sneakTarget(text, 16, "zz", true, 1))
    }

    // core/crates/vim/src/sneak.rs::tests::overlapping_and_cursor_edges
    func testSneakOverlappingAndEdges() {
        XCTAssertEqual(sneakTarget("aaaa", 0, "aa", false, 2), 2)
        XCTAssertEqual(sneakTarget("aaaa", 4, "aa", true, 2), 1)
        XCTAssertEqual(sneakTarget("lo lo", 0, "lo", false, 1), 3)
        XCTAssertEqual(sneakTarget("lo lo", 3, "lo", true, 1), 0)
        XCTAssertNil(sneakTarget("", 0, "aa", false, 1))
        XCTAssertNil(sneakTarget("aa", 0, "", false, 1))
        XCTAssertNil(sneakTarget("aa", 0, "aa", false, 0))
        XCTAssertEqual(sneakTarget("aa", 99, "aa", true, 1), 0)
    }

    // core/crates/vim/src/easymotion.rs::tests::two_char_matches_are_labelled_nearest_first
    func testTwoCharMatchesLabelledNearestFirst() {
        let hits = easymotionCandidates("one two one two one", 0, "on", .twoChar)
        XCTAssertEqual(
            hits,
            [
                EasymotionCandidate(offset: 8, label: "a"),
                EasymotionCandidate(offset: 16, label: "s"),
            ])
    }

    // core/crates/vim/src/easymotion.rs::tests::one_char_matches_skip_the_cursor_char
    func testOneCharMatchesSkipCursorChar() {
        let hits = easymotionCandidates("one two one two one", 0, "o", .oneChar)
        XCTAssertEqual(hits.map { $0.offset }, [6, 8, 14, 16])
    }
}

final class SearchModuleTests: XCTestCase {
    private func opts() -> SearchOptions {
        SearchOptions(
            ignorecase: true, smartcase: true, wrapscan: true, hlsearch: true, incsearch: true)
    }

    // core/crates/vim/src/search.rs::tests::forward_and_backward_repeat_property
    func testForwardAndBackwardRepeat() throws {
        let s = SearchState(options: opts())
        try s.setPattern("one", .forward)
        XCTAssertEqual(s.next("one two one two one", 0, 1)?.0, 8)
        XCTAssertEqual(s.next("one two one two one", 8, 1)?.0, 16)
        XCTAssertEqual(s.next("one two one two one", 16, 1)?.0, 0)
        try s.setPattern("one", .backward)
        XCTAssertEqual(s.next("one two one two one", 16, 1)?.0, 8)
        XCTAssertEqual(s.nextDir("one two one two one", 8, .forward, 1)?.0, 16)
        try s.setPattern("one", .forward)
        XCTAssertEqual(s.next("one two one two one", 0, 2)?.0, 16)
    }

    // core/crates/vim/src/search.rs::tests::dollar_anchor_matches_before_crlf
    func testDollarAnchorBeforeCrlf() throws {
        let s = SearchState(options: opts())
        let text = "x\nfoo\r\nbar\r\n"
        try s.setPattern("foo$", .forward)
        XCTAssertEqual(s.next(text, 0, 1)?.0, 2)
        XCTAssertEqual(s.next(text, 0, 1)?.1, 5)
        try s.setPattern("foo$", .backward)
        XCTAssertEqual(s.next(text, 12, 1)?.0, 2)
        XCTAssertEqual(s.incsearchMatch(text, 2, "foo$", .forward)?.0, 2)
        try s.setPattern("o$", .forward)
        XCTAssertEqual(s.next(text, 0, 1)?.0, 4)
        XCTAssertEqual(s.next(text, 0, 1)?.1, 5)
    }

    // core/crates/vim/src/search.rs::tests::smartcase_rules
    func testSmartcaseRules() {
        XCTAssertEqual(caseSensitivity("one", opts()), .insensitive)
        XCTAssertEqual(caseSensitivity("One", opts()), .sensitive)
        var o = opts()
        o.smartcase = false
        XCTAssertEqual(caseSensitivity("One", o), .insensitive)
        o.ignorecase = false
        XCTAssertEqual(caseSensitivity("one", o), .sensitive)
    }

    // core/crates/vim/src/search.rs::tests::smartcase_matching
    func testSmartcaseMatching() throws {
        let s = SearchState(options: opts())
        try s.setPattern("One", .forward)
        XCTAssertEqual(s.next("one One ONE one", 0, 1)?.0, 4)
        try s.setPattern("one", .forward)
        XCTAssertEqual(s.next("ONE one", 0, 1)?.0, 4)
        try s.setPattern("\\cOne", .forward)
        XCTAssertEqual(s.next("one One", 0, 1)?.0, 4)
    }

    // core/crates/vim/src/search.rs::tests::vim_regex_translation
    func testVimRegexTranslation() throws {
        let s = SearchState(options: SearchOptions())
        try s.setPattern("\\(foo\\|bar\\)\\+", .forward)
        XCTAssertNotNil(s.next("xfoobarx", 0, 1))
        try s.setPattern("\\<bar\\>", .forward)
        XCTAssertEqual(s.next("foobar bar", 0, 1)?.0, 7)
        try s.setPattern("\\v(foo|bar)+", .forward)
        XCTAssertNotNil(s.next("xfoobarx", 0, 1))
        try s.setPattern("foo\\zsbar", .forward)
        XCTAssertEqual(s.next("xxfoobar", 0, 1)?.0, 5)
        XCTAssertEqual(s.next("xxfoobar", 0, 1)?.1, 8)
        try s.setPattern("[0-9]\\+", .forward)
        XCTAssertEqual(s.next("ab123cd", 0, 1)?.0, 2)
        XCTAssertEqual(s.next("ab123cd", 0, 1)?.1, 5)
        try s.setPattern("^two", .forward)
        XCTAssertEqual(s.next("one\ntwo", 0, 1)?.0, 4)
        try s.setPattern("one$", .forward)
        XCTAssertEqual(s.next("one\ntwo", 0, 1)?.0, 0)
    }

    // core/crates/vim/src/search.rs::tests::wrapscan_off_stops_at_end
    func testWrapscanOff() throws {
        var o = opts()
        o.wrapscan = false
        let s = SearchState(options: o)
        try s.setPattern("one", .forward)
        XCTAssertNil(s.next("one", 0, 1))
        let s2 = SearchState(options: opts())
        try s2.setPattern("one", .forward)
        XCTAssertEqual(s2.next("one", 0, 1)?.0, 0)
        var o2 = opts()
        o2.wrapscan = false
        s2.setOptions(o2)
        XCTAssertNil(s2.next("one", 0, 1))
    }

    // core/crates/vim/src/search.rs::tests::cursor_inside_match_semantics_preserved
    func testCursorInsideMatch() throws {
        var o = opts()
        o.wrapscan = false
        let s = SearchState(options: o)
        try s.setPattern("foobar", .forward)
        XCTAssertNil(s.next("foobar", 2, 1))
        XCTAssertEqual(s.next("foobarfoobar", 2, 1)?.0, 6)
        try s.setPattern("foo\\zsbar", .forward)
        XCTAssertEqual(s.next("xxfoobar", 3, 1)?.0, 5)
        XCTAssertEqual(s.allMatches("foobar foobar").map { [$0.0, $0.1] }, [[3, 6], [10, 13]])
        XCTAssertEqual(s.incsearchMatch("one two", 4, "two", .backward)?.0, 4)
    }

    // core/crates/vim/src/search.rs::tests::word_at_edges_without_whole_text_copy
    func testWordAtEdges() {
        XCTAssertEqual(wordAt("hello world", 999)?.2, "world")
        XCTAssertNil(wordAt("hello world", 5))
        XCTAssertNil(wordAt("", 0))
        XCTAssertEqual(wordAt("héllo wörld", 7)?.2, "wörld")
    }

    // core/crates/vim/src/search.rs::tests::star_word_pattern
    func testStarWordPattern() throws {
        let (_, _, w) = wordAt("hello world hello", 7)!
        XCTAssertEqual(w, "world")
        XCTAssertEqual(wordSearchPattern("world", true), "\\<world\\>")
        let s = SearchState(options: SearchOptions())
        s.setWordPattern(wordSearchPattern("world", true), .forward)
        XCTAssertEqual(s.next("worlds world", 0, 1)?.0, 7)
    }

    // core/crates/vim/src/search.rs::tests::highlight_and_history
    func testHighlightAndHistory() throws {
        let s = SearchState(options: opts())
        XCTAssertFalse(s.highlightActive())
        try s.setPattern("one", .forward)
        XCTAssertTrue(s.highlightActive())
        s.clearHighlight()
        XCTAssertFalse(s.highlightActive())
        XCTAssertEqual(s.pattern, "one")
        try s.setPattern("two", .forward)
        XCTAssertTrue(s.highlightActive())
        XCTAssertEqual(s.history, ["one", "two"])
    }

    // core/crates/vim/src/search.rs::tests::incsearch_preview_inclusive
    func testIncsearchPreview() {
        let s = SearchState(options: opts())
        XCTAssertEqual(s.incsearchMatch("one two", 0, "one", .forward)?.0, 0)
        XCTAssertNil(s.incsearchMatch("one two", 0, "(", .forward))
    }

    // core/crates/vim/src/search.rs::tests::compiled_cache_respects_case_option_changes
    func testCaseOptionChangesRecompile() throws {
        let s = SearchState(
            options: SearchOptions(
                ignorecase: false, smartcase: false, wrapscan: true, hlsearch: true, incsearch: true
            ))
        XCTAssertNil(s.incsearchMatch("one two", 0, "ONE", .forward))
        s.setOptions(
            SearchOptions(
                ignorecase: true, smartcase: false, wrapscan: true, hlsearch: true, incsearch: true)
        )
        XCTAssertEqual(s.incsearchMatch("one two", 0, "ONE", .forward)?.0, 0)
        XCTAssertEqual(s.incsearchMatch("one two", 0, "ONE", .forward)?.0, 0)
        try s.setPattern("two", .forward)
        XCTAssertEqual(s.next("one two one two", 0, 1)?.0, 4)
        XCTAssertEqual(s.next("one two one two", 0, 1)?.0, 4)
    }

    // core/crates/vim/src/search.rs::tests::invalid_patterns_error
    func testInvalidPatternsError() {
        XCTAssertNil(try? compileVimRegex("[a-", SearchOptions()))
        XCTAssertNil(try? compileVimRegex("foo\\@=", SearchOptions()))
        XCTAssertNil(try? compileVimRegex("\\(a\\)\\1", SearchOptions()))
    }

    // core/crates/vim/src/search.rs::tests::translation_anchors_and_literals
    func testTranslationAnchorsAndLiterals() throws {
        let re = try compileVimRegex("a^b", SearchOptions())
        XCTAssertNotNil(re.find(in: "a^b"))
        XCTAssertNil(re.find(in: "ab"))
        let re2 = try compileVimRegex("f(bar)", SearchOptions())
        XCTAssertNotNil(re2.find(in: "f(bar)"))
    }
}
