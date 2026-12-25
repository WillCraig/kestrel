import UIKit
import XCTest

@testable import Kestrel

/// Issue #16: Vim mode in the editor UI. Pure routing/mapping
/// rules are tested without a view (`VimKeyPlanner`,
/// `VimOffsetConverter`, `VimTextDiff`, history, completion,
/// settings); the bridge tests drive the real kestrel-core engine
/// through `VimBridge` (notation feed, text/status/hints,
/// registers, `set_text` sync). No XCUITests (per round rules).
final class VimUITests: XCTestCase {

    // MARK: - Routing contexts

    private func ctx(
        _ mode: VimMode = .normal,
        vimEnabled: Bool = true,
        hasMarkedText: Bool = false,
        cmdline: VimCmdline? = nil
    ) -> VimRouteContext {
        VimRouteContext(
            vimEnabled: vimEnabled, mode: mode,
            hasMarkedText: hasMarkedText, cmdline: cmdline)
    }

    // MARK: - insertText routing

    func testInsertTextFallsThroughWhenVimOffOrComposing() {
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("a", context: ctx(vimEnabled: false)),
            .fallThrough)
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("a", context: ctx(hasMarkedText: true)),
            .fallThrough)
    }

    func testInsertTextFeedsSingleCharactersInNormalMode() {
        // The engine interprets the char (motion/operator); the
        // shell must not type it into the buffer.
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("d", context: ctx()),
            .feed([.char("d")]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("X", context: ctx(.insert)),
            .feed([.char("X")]))
    }

    func testInsertTextEscNewlineTabAndBackspaceCharacters() {
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\u{1B}", context: ctx(.insert)),
            .feed([.esc]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\n", context: ctx(.insert)),
            .feed([.enter]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\u{7F}", context: ctx(.insert)),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\t", context: ctx(.insert)),
            .feed([.tab]))
        // Tab completes in the ex cmdline instead of feeding.
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("\t", context: ctx(cmdline: .ex("wr"))),
            .completeCmdline)
    }

    func testInsertTextMultiCharDictationOnlyWhenTyping() throws {
        let message = try XCTUnwrap(
            VimKeyPlanner.routeInsertText("hello there", context: ctx(.normal))
            .ignoreMessage)
        XCTAssertTrue(message.contains("Insert mode"))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("hello", context: ctx(.insert)),
            .feed([.char("h"), .char("e"), .char("l"), .char("l"), .char("o")]))
    }

    func testDeleteBackwardFeedsEngineWhenVimOn() {
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(context: ctx()),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(context: ctx(hasMarkedText: true)),
            .fallThrough)
    }

    // MARK: - UIPress (Esc family)

    func testRoutePressEscAndCtrlBracketAreEscape() {
        // Hardware Esc and Caps Lock remapped to Esc both arrive
        // as U+001B with no modifiers.
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: false, context: ctx()),
            .feed([.esc]))
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: false, context: ctx(.insert)),
            .feed([.esc]))
        // Ctrl-[ is Escape (iPad keyboards commonly lack a path
        // for the Esc scancode).
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "[", isControl: true,
                isCommand: false, context: ctx()),
            .feed([.esc]))
    }

    func testRoutePressFallsThroughOtherwise() {
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: true, context: ctx()),
            .fallThrough, "Cmd-modified presses stay on the app keymap")
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "\u{1B}", isControl: false,
                isCommand: false, context: ctx(vimEnabled: false)),
            .fallThrough)
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "a", isControl: false,
                isCommand: false, context: ctx()),
            .fallThrough)
    }

    // MARK: - Bound key commands

    func testKeyBindingCommandShortcutsAlwaysFallThrough() {
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [.command], context: ctx()),
            .fallThrough)
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .selectAll, modifiers: [.command], context: ctx()),
            .fallThrough)
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: ctx(vimEnabled: false)),
            .fallThrough)
    }

    func testKeyBindingCmdlineHistoryAndSwallow() {
        // Since core #665 the engine owns cmdline recall: the
        // planner feeds the arrows (and <C-U>/<C-W> arrive
        // unbound) instead of rewriting the buffer Swift-side.
        let open = ctx(cmdline: .ex("w"))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveUp, modifiers: [], context: open),
            .feed([.up]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: open),
            .feed([.down]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveLeft, modifiers: [], context: open),
            .feed([.left]), "fed as a no-op in the append-at-end prompt")
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteWordBackward, modifiers: [], context: open),
            .ignore(message: nil),
            "never fed as chars — that would type into the prompt")
    }

    func testKeyBindingArrowsAndWordMotionsByMode() {
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveLeft, modifiers: [], context: ctx()),
            .feed([.left]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: ctx(.insert)),
            .feed([.down]), "the core moves the Insert caret for arrows")
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveWordRight, modifiers: [], context: ctx()),
            .feed([.char("w")]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveWordRight, modifiers: [], context: ctx(.insert)),
            .swiftEdit(.wordRight))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveWordLeft, modifiers: [], context: ctx(.select)),
            .swiftEdit(.wordLeft),
            "Select typing replaces; word keys move the head Swift-side")
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveToLineEnd, modifiers: [], context: ctx(.insert)),
            .feed([.end]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveToLineStart, modifiers: [], context: ctx(.selectLine)),
            .swiftEdit(.lineStart))
    }

    func testKeyBindingDeleteAndPagingByMode() {
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteForward, modifiers: [], context: ctx()),
            .feed([.char("x")]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteForward, modifiers: [], context: ctx(.insert)),
            .swiftEdit(.deleteForwardChar))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteForward, modifiers: [], context: ctx(.select)),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteWordForward, modifiers: [], context: ctx()),
            .feed([.char("d"), .char("w")]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteWordBackward, modifiers: [], context: ctx(.insert)),
            .swiftEdit(.deleteWordBackward))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .movePageDown, modifiers: [], context: ctx()),
            .feed([.ctrl("f")]))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .movePageDown, modifiers: [], context: ctx(.insert)),
            .swiftEdit(.pageDown))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .nextDiagnostic, modifiers: [.control], context: ctx()),
            .feed([.ctrl("g")]))
    }

    // MARK: - Unbound Ctrl/Alt commands

    func testUnboundCommandCtrlAltAndCmdlineHistory() {
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "d", modifiers: [.control], context: ctx()),
            .feed([.ctrl("d")]))
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "[", modifiers: [.control], context: ctx()),
            .feed([.esc]))
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "f", modifiers: [.alternate], context: ctx()),
            .feed([.alt("f")]))
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "p", modifiers: [.control], context: ctx(cmdline: .ex("w"))),
            .feed([.up]), "cmdline <C-P> is previous-history (core #665 recall)")
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "n", modifiers: [.control], context: ctx(cmdline: .ex("w"))),
            .feed([.down]))
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "u", modifiers: [.control], context: ctx(cmdline: .ex("w"))),
            .feed([.ctrl("u")]), "<C-U> clears the prompt engine-side")
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "d", modifiers: [.control, .command], context: ctx()),
            .fallThrough, "any Cmd chord stays on the app keymap")
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "1", modifiers: [.control], context: ctx()),
            .fallThrough)
    }

    // MARK: - Notation

    func testKeyNotation() {
        XCTAssertEqual(VimKey.char("d").notation, "d")
        XCTAssertEqual(VimKey.char("<").notation, "<")
        XCTAssertEqual(VimKey.char(" ").notation, " ")
        XCTAssertEqual(VimKey.esc.notation, "<Esc>")
        XCTAssertEqual(VimKey.enter.notation, "<CR>")
        XCTAssertEqual(VimKey.ctrl("d").notation, "<C-D>")
        XCTAssertEqual(VimKey.alt("f").notation, "<A-f>")
        XCTAssertEqual(VimKey.backspace.notation, "<BS>")
        XCTAssertEqual(VimKey.tab.notation, "<Tab>")
        XCTAssertEqual(VimKey.down.notation, "<Down>")
        XCTAssertEqual(VimKey.home.notation, "<Home>")
    }

    // MARK: - Mode mapping

    func testModeIndicatorsAndCaretShapes() {
        let expectations: [(VimMode, String, VimCaretShape)] = [
            (.normal, "-- NORMAL --", .block),
            (.insert, "-- INSERT --", .bar),
            (.visual, "-- VISUAL --", .hollowBlock),
            (.visualLine, "-- VISUAL LINE --", .hollowBlock),
            (.visualBlock, "-- VISUAL BLOCK --", .hollowBlock),
            (.select, "-- SELECT --", .underline),
            (.selectLine, "-- SELECT LINE --", .underline),
            (.selectBlock, "-- SELECT BLOCK --", .underline),
            (.replace, "-- REPLACE --", .underline),
        ]
        for (mode, indicator, shape) in expectations {
            XCTAssertEqual(mode.indicatorText, indicator, "\(mode)")
            XCTAssertEqual(mode.caretShape, shape, "\(mode)")
        }
        XCTAssertEqual(VimMode(coreString: "visual_line"), .visualLine)
        XCTAssertEqual(VimMode(coreString: "from-the-future"), .normal,
                       "unknown modes degrade to Normal, never wedge")
        XCTAssertTrue(VimMode.insert.allowsInsertTyping)
        XCTAssertTrue(VimMode.replace.allowsInsertTyping)
        XCTAssertFalse(VimMode.normal.allowsInsertTyping)
        XCTAssertTrue(VimMode.select.isSelectMode)
        XCTAssertTrue(VimMode.visualLine.isSelectionMode)
        XCTAssertFalse(VimMode.insert.isSelectionMode)
    }

    func testShowcmdComposition() {
        XCTAssertEqual(
            VimBridge.showcmdText(typedCount: nil, pendingOperator: nil, pendingMapping: ""),
            "")
        XCTAssertEqual(
            VimBridge.showcmdText(typedCount: 2, pendingOperator: "d", pendingMapping: ""),
            "2d")
        XCTAssertEqual(
            VimBridge.showcmdText(typedCount: nil, pendingOperator: nil, pendingMapping: " g"),
            " g")
        XCTAssertEqual(
            VimBridge.showcmdText(typedCount: 3, pendingOperator: "c", pendingMapping: "\"a"),
            "3c\"a")
    }

    // MARK: - History, completion, diff, offsets

    func testCmdlineHistoryNavigator() {
        var history = CmdlineHistoryNavigator()
        XCTAssertNil(history.previous(current: ""))
        history.push("w")
        history.push("w")          // consecutive duplicate dropped
        history.push("   ")        // blank dropped
        history.push("q")
        XCTAssertEqual(history.entries, ["w", "q"])
        XCTAssertEqual(history.previous(current: "wq"), "q")
        XCTAssertEqual(history.previous(current: "q"), "w")
        XCTAssertNil(history.previous(current: "w"), "stops at the oldest entry")
        XCTAssertEqual(history.next(current: "w"), "q")
        XCTAssertEqual(history.next(current: "q"), "wq",
                       "past the newest entry returns the stashed line")
        XCTAssertNil(history.next(current: "wq"))
        history.push("e fuer.md")
        XCTAssertEqual(history.previous(current: ""), "e fuer.md")
        history.reset()
        XCTAssertNil(history.next(current: "e fuer.md"), "reset leaves navigation")
    }

    func testCompleteExCommand() {
        XCTAssertEqual(VimKeyPlanner.completeExCommand("wr"), "write")
        XCTAssertEqual(VimKeyPlanner.completeExCommand("wq"), "wq")
        XCTAssertEqual(VimKeyPlanner.completeExCommand("no"), "noh",
                       "longest common prefix of noh/nohlsearch")
        XCTAssertNil(VimKeyPlanner.completeExCommand("n"),
                     "prefix does not extend past the typed word")
        XCTAssertNil(VimKeyPlanner.completeExCommand("w"))
        XCTAssertNil(VimKeyPlanner.completeExCommand("zzz"))
        XCTAssertNil(VimKeyPlanner.completeExCommand("w foo"),
                     "only the command word completes")
    }

    func testTextDiff() {
        XCTAssertNil(VimTextDiff.edit(old: "same", new: "same"))
        let insert = VimTextDiff.edit(old: "a😀b", new: "a😀Xb")
        XCTAssertEqual(insert?.range, 2..<2)
        XCTAssertEqual(insert?.insertion, "X")
        let replace = VimTextDiff.edit(old: "hello world", new: "hello there")
        XCTAssertEqual(replace?.range, 6..<11)
        XCTAssertEqual(replace?.insertion, "there")
        let delete = VimTextDiff.edit(old: "abc", new: "a")
        XCTAssertEqual(delete?.range, 1..<3)
        XCTAssertEqual(delete?.insertion, "")
    }

    func testOffsetConverterAcrossEmojiAndCombining() {
        // 😀 (U+1F600) is one Unicode scalar (two UTF-16 units —
        // the converter counts scalars, matching Rust `char`s).
        let emoji = "a\u{1F600}b"
        XCTAssertEqual(VimOffsetConverter.scalarOffset(forCharacterOffset: 2, in: emoji), 2)
        XCTAssertEqual(VimOffsetConverter.characterOffset(forScalarOffset: 2, in: emoji), 2)
        XCTAssertEqual(VimOffsetConverter.characterOffset(forScalarOffset: 1, in: emoji), 1)
        let combining = "e\u{0301}x"  // e + combining acute = 1 Character, 2 scalars
        XCTAssertEqual(combining.count, 2)
        XCTAssertEqual(VimOffsetConverter.scalarOffset(forCharacterOffset: 1, in: combining), 2)
        XCTAssertEqual(VimOffsetConverter.characterOffset(forScalarOffset: 2, in: combining), 1)
        let range = VimOffsetConverter.characterRange(forScalarRange: 1..<3, in: emoji)
        XCTAssertEqual(range, 1..<3)
    }

    // MARK: - Settings + which-key visibility

    func testVimEnabledDefaultsOnAndPersists() {
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let state = VimUIState(defaults: suite)
        XCTAssertTrue(state.isEnabled, "Vim defaults ON (issue #16)")
        state.isEnabled = false
        XCTAssertFalse(VimUIState(defaults: suite).isEnabled)
        state.isEnabled = true
        XCTAssertTrue(VimUIState(defaults: suite).isEnabled)
    }

    func testShouldShowWhichKeyRule() {
        let hint = VimWhichKeyHint(
            keysDisplay: "<leader>ff", nextKey: "f",
            description: "Find file", isGroup: false)
        XCTAssertTrue(VimUIState.shouldShowWhichKey(
            pendingKeys: " f", hints: [hint]))
        XCTAssertFalse(VimUIState.shouldShowWhichKey(
            pendingKeys: "", hints: [hint]))
        XCTAssertFalse(VimUIState.shouldShowWhichKey(
            pendingKeys: " f", hints: []))
    }

    func testApplySnapshotPublishesChromeState() {
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let state = VimUIState(defaults: suite)
        let snapshot = VimSnapshot(
            mode: .normal, text: "x", cursor: 0, modified: true,
            showMode: true, showCmd: true, showcmdText: "2d",
            pendingKeys: "2d", pendingOperator: "d", typedCount: 2,
            exInput: nil, searchInput: nil, incsearchRange: nil,
            visualSelections: [], sneakEnabled: false,
            whichKeyDelayMs: 200, whichKeyHints: [], registers: [],
            effects: [])
        state.apply(snapshot: snapshot)
        XCTAssertEqual(state.modeIndicatorText, "-- NORMAL --")
        XCTAssertEqual(state.showcmdText, "2d")
        XCTAssertTrue(state.modified)
        XCTAssertFalse(state.showWhichKeyPopup,
                       "no hints -> popup stays hidden")
    }

    // MARK: - VimrcStore

    func testVimrcStoreBookmarkRoundtripAndChangeDetection() throws {
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let store = VimrcStore(defaults: suite)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VimrcStoreTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(".ideavimrc")
        try "set number".write(to: file, atomically: true, encoding: .utf8)

        try store.saveBookmark(for: file)
        XCTAssertEqual(store.loadBookmarkedVimrc()?.text, "set number")
        XCTAssertEqual(store.vimrcTextIfChanged(), "set number",
                       "first check loads once (save records no date)")
        XCTAssertNil(store.vimrcTextIfChanged())

        try "set relativenumber".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: file.path)
        XCTAssertEqual(store.vimrcTextIfChanged(), "set relativenumber")

        store.clearBookmark()
        XCTAssertNil(store.loadBookmarkedVimrc())
    }

    // MARK: - Bridge integration (real core engine)

    private func feedChars(_ bridge: VimBridge, _ chars: String) -> VimSnapshot? {
        var snapshot: VimSnapshot?
        for char in chars {
            snapshot = bridge.feedAndSnapshot(
                .char(char), atMilliseconds: VimBridge.nowMilliseconds())
        }
        return snapshot
    }

    func testBridgeOperatorAndInsertRoundtrip() throws {
        let bridge = VimBridge(text: "hello world")
        XCTAssertTrue(bridge.isAlive)
        let afterDelete = try XCTUnwrap(feedChars(bridge, "dw"))
        XCTAssertEqual(afterDelete.text, "world")

        let insertBridge = VimBridge(text: "hello")
        _ = insertBridge.feedAndSnapshot(
            .char("i"), atMilliseconds: VimBridge.nowMilliseconds())
        _ = insertBridge.feedAndSnapshot(
            .char("X"), atMilliseconds: VimBridge.nowMilliseconds())
        let afterEsc = try XCTUnwrap(insertBridge.feedAndSnapshot(
            .esc, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(afterEsc.text, "Xhello")
        XCTAssertEqual(afterEsc.mode, .normal)
    }

    // MARK: - :jumps / :marks listings (issue #101)

    func testBridgeJumpListTracksSearchOriginAndCtrlO() throws {
        let bridge = VimBridge(text: "alpha\nbeta\ngamma\ndelta")
        XCTAssertEqual(bridge.snapshot()?.jumps, [])
        _ = feedChars(bridge, "j")  // line 2, scalar offset 6
        _ = feedChars(bridge, "/delta")
        let landed = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(landed.cursor, 17, "search lands on delta")
        XCTAssertEqual(landed.jumps, [6],
                       "the search origin is the first jump entry")
        XCTAssertNil(landed.jumpIndex, "no `>` row at the present")
        // <C-o> (fed as Ctrl-O) returns to the origin and records
        // the present as the newest entry; Tab (<C-i>) goes forth.
        let back = try XCTUnwrap(bridge.feedAndSnapshot(
            .ctrl("o"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(back.cursor, 6)
        XCTAssertEqual(back.jumps, [6, 17])
        XCTAssertEqual(back.jumpIndex, 0, "pinned core #841 carries jump_index")
        XCTAssertEqual(
            VimListingLines.jumpLines(
                offsets: back.jumps, jumpIndex: back.jumpIndex, in: back.text),
            ["> 1  2  1  beta", "  2  4  1  delta"],
            ":jumps panel marks the current entry from live status")
        let forth = try XCTUnwrap(bridge.feedAndSnapshot(
            .tab, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(forth.cursor, 17)
        XCTAssertEqual(forth.jumpIndex, 1)
    }

    func testBridgeMarksDecodeWhenCoreProvidesField() throws {
        // The pin (#99) includes kestrel-core #841, so status now
        // carries `marks`: the feed must decode the live marks and
        // the :marks panel must render a real listing, not the old
        // not-tracked fallback.
        let bridge = VimBridge(text: "alpha\nbeta\ngamma")
        _ = feedChars(bridge, "jma")
        _ = feedChars(bridge, "jmB")
        let snapshot = try XCTUnwrap(bridge.snapshot())
        let marks = try XCTUnwrap(
            snapshot.marks, "pinned core #841 must provide status.marks")
        XCTAssertEqual(marks, [
            VimMarkInfo(name: "B", line: 2, col: 0),
            VimMarkInfo(name: "a", line: 1, col: 0),
        ])
        XCTAssertEqual(
            VimListingLines.markLines(marks: marks, in: snapshot.text),
            ["B  3  1  gamma", "a  2  1  beta"],
            ":marks panel lists live engine marks 1-based")
        let fresh = VimBridge(text: "alpha")
        XCTAssertEqual(
            try XCTUnwrap(fresh.snapshot()?.marks), [],
            "empty buffer lists no marks (empty state, not fallback)")
    }

    func testJumpLinesFormatCurrentEntry() {
        let lines = VimListingLines.jumpLines(
            offsets: [6, 17], jumpIndex: 0,
            in: "alpha\nbeta\ngamma\ndelta")
        XCTAssertEqual(lines, [
            "> 1  2  1  beta",
            "  2  4  1  delta",
        ])
    }

    func testJumpLinesClampPastEndAndEmpty() {
        XCTAssertEqual(
            VimListingLines.jumpLines(offsets: [], jumpIndex: nil, in: "ab"), [])
        XCTAssertEqual(
            VimListingLines.jumpLines(offsets: [999], jumpIndex: nil, in: "ab\ncd"),
            ["  1  2  3  cd"])
    }

    func testMarkLinesFormatOneBased() {
        let lines = VimListingLines.markLines(
            marks: [
                VimMarkInfo(name: "'", line: 0, col: 2),
                VimMarkInfo(name: "a", line: 1, col: 0),
                VimMarkInfo(name: "x", line: 9, col: 0),
            ],
            in: "alpha\nbeta")
        XCTAssertEqual(lines[0], "'  1  3  alpha")
        XCTAssertEqual(lines[1], "a  2  1  beta")
        XCTAssertTrue(lines[2].hasPrefix("x  10  1"),
                      "a stale mark past the buffer end still lists: \(lines[2])")
    }

    func testListingExcerptTruncatesLongLines() {
        let long = String(repeating: "x", count: 70)
        let lines = VimListingLines.markLines(
            marks: [VimMarkInfo(name: "a", line: 0, col: 0)], in: long)
        XCTAssertEqual(lines, ["a  1  1  " + String(repeating: "x", count: 60) + "…"])
    }

    func testBridgeExCommandsEmitMarksAndJumpsListingEffects() throws {
        let bridge = VimBridge(text: "alpha\nbeta\ngamma\ndelta")
        _ = try XCTUnwrap(feedChars(bridge, ":marks"))
        let marks = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(marks.effects, [.command("vim.showMarks")],
                       ":marks asks the shell to show the Marks panel")

        _ = try XCTUnwrap(feedChars(bridge, ":jumps"))
        let jumps = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(jumps.effects, [.command("vim.showJumps")],
                       ":jumps asks the shell to show the Jumps panel")
    }

    func testBridgeMarksPanelTracksSetJumpAndEdits() throws {
        let bridge = VimBridge(text: "alpha\nbeta\ngamma\ndelta")
        _ = feedChars(bridge, "jma")
        let set = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(
            VimListingLines.markLines(
                marks: try XCTUnwrap(set.marks), in: set.text),
            ["a  2  1  beta"],
            ":marks panel lists the live mark 1-based")

        // Inserting a line above moves the mark and its panel row;
        // deleting that line moves both back.
        _ = feedChars(bridge, "Oinserted")
        _ = bridge.feed(.esc, atMilliseconds: VimBridge.nowMilliseconds())
        let inserted = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(inserted.text, "alpha\ninserted\nbeta\ngamma\ndelta")
        XCTAssertEqual(
            VimListingLines.markLines(
                marks: try XCTUnwrap(inserted.marks), in: inserted.text),
            ["a  3  1  beta"],
            "the mark follows its line when a line is inserted above")
        _ = feedChars(bridge, "dd")
        let deleted = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(deleted.text, "alpha\nbeta\ngamma\ndelta")
        XCTAssertEqual(
            VimListingLines.markLines(
                marks: try XCTUnwrap(deleted.marks), in: deleted.text),
            ["a  2  1  beta"],
            "the mark follows its line back when the line above is deleted")

        // Deleting a line above two marks moves both and keeps the
        // excerpts accurate (b is set on delta, line 4).
        _ = feedChars(bridge, "jjmb")
        _ = feedChars(bridge, "kkkdd")
        let trimmed = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(trimmed.text, "beta\ngamma\ndelta")
        XCTAssertEqual(
            VimListingLines.markLines(
                marks: try XCTUnwrap(trimmed.marks), in: trimmed.text),
            ["a  1  1  beta", "b  3  1  delta"],
            "marks and excerpts stay accurate after deleting a line")
    }

    func testBridgeMarkJumpLinewiseVsExactColumn() throws {
        let bridge = VimBridge(text: "alpha\n  beta\ngamma")
        // `jma` sets `a` on line 2 column 1 (the leading blanks).
        _ = feedChars(bridge, "jma")
        _ = feedChars(bridge, "gg")
        let linewise = try XCTUnwrap(feedChars(bridge, "'a"))
        XCTAssertEqual(linewise.cursor, 8, "'a lands on beta's first non-blank")
        _ = feedChars(bridge, "gg")
        let exact = try XCTUnwrap(feedChars(bridge, "`a"))
        XCTAssertEqual(exact.cursor, 6, "`a lands on the exact marked column")
        XCTAssertEqual(
            VimListingLines.markLines(
                marks: try XCTUnwrap(exact.marks), in: exact.text),
            ["'  1  1  alpha", "`  1  1  alpha", "a  2  1    beta"],
            ":marks panel lists the live mark 1-based with its line text")
    }

    func testBridgeJumpListPanelTracksCtrlOAndCtrlI() throws {
        let bridge = VimBridge(text: "alpha\nbeta\ngamma\ndelta")
        _ = feedChars(bridge, "/delta")
        let landed = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(landed.cursor, 17)
        XCTAssertEqual(landed.jumps, [0])
        XCTAssertNil(landed.jumpIndex)
        XCTAssertEqual(
            VimListingLines.jumpLines(
                offsets: landed.jumps, jumpIndex: landed.jumpIndex,
                in: landed.text),
            ["  1  1  1  alpha"])

        let back = try XCTUnwrap(bridge.feedAndSnapshot(
            .ctrl("o"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(back.cursor, 0)
        XCTAssertEqual(back.jumps, [0, 17])
        XCTAssertEqual(back.jumpIndex, 0)
        XCTAssertEqual(
            VimListingLines.jumpLines(
                offsets: back.jumps, jumpIndex: back.jumpIndex, in: back.text),
            ["> 1  1  1  alpha", "  2  4  1  delta"])

        let forth = try XCTUnwrap(bridge.feedAndSnapshot(
            .ctrl("i"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(forth.cursor, 17)
        XCTAssertEqual(forth.jumps, [0, 17])
        XCTAssertEqual(forth.jumpIndex, 1)
        XCTAssertEqual(
            VimListingLines.jumpLines(
                offsets: forth.jumps, jumpIndex: forth.jumpIndex, in: forth.text),
            ["  1  1  1  alpha", "> 2  4  1  delta"],
            "Ctrl-I steps forward and moves the `>` current marker")
    }

    func testVimLetterKeyCommandsTakePriorityOverSystemBehavior() {
        let commands = VimLetterKeyCommands.makeUIKeyCommands(
            actionSelector: Selector(("kestrelTestVimKeyCommand:")))
        XCTAssertEqual(commands.count, 26 * 2 + 1,
                       "Ctrl and Option A–Z plus Ctrl-[")
        XCTAssertTrue(commands.allSatisfy(\.wantsPriorityOverSystemBehavior),
                      "Ctrl-O/Ctrl-I (jump list) must outrank UIKit editing")
        let ctrlO = commands.first {
            $0.input == "o" && $0.modifierFlags == .control
        }
        let ctrlI = commands.first {
            $0.input == "i" && $0.modifierFlags == .control
        }
        XCTAssertNotNil(ctrlO)
        XCTAssertNotNil(ctrlI)
        XCTAssertTrue(ctrlO?.wantsPriorityOverSystemBehavior == true)
        XCTAssertTrue(ctrlI?.wantsPriorityOverSystemBehavior == true)
    }

    func testBridgeWriteEffectAndModifiedFlag() throws {
        let bridge = VimBridge(text: "hello")
        _ = feedChars(bridge, "x")  // delete 'h' -> modified
        let snapshot = try XCTUnwrap(feedChars(bridge, ":w"))
        let afterEnter = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertTrue(snapshot.text == "ello")
        XCTAssertTrue(afterEnter.effects.contains(.write(path: nil)),
                      ":w surfaces a write effect for the shell")
        XCTAssertFalse(afterEnter.modified,
                       "the engine clears modified when the write effect fires")
        // A failed disk write must flip it back (shell responsibility).
        bridge.markModified()
        XCTAssertEqual(bridge.snapshot()?.modified, true)
        bridge.markSaved()
        XCTAssertEqual(bridge.snapshot()?.modified, false)
    }

    func testBridgeLeaderPendingAndDelay() throws {
        let bridge = VimBridge(text: "hello")
        let snapshot = try XCTUnwrap(bridge.feedAndSnapshot(
            .char(" "), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(snapshot.pendingKeys, " ",
                       "leader Space buffers as a mapping prefix")
        XCTAssertGreaterThan(snapshot.whichKeyDelayMs, 0)
    }

    func testBridgeArrowKeysInNormalAndInsert() throws {
        let bridge = VimBridge(text: "a\nb\nc")
        _ = bridge.feedAndSnapshot(
            .down, atMilliseconds: VimBridge.nowMilliseconds())
        let landed = try XCTUnwrap(bridge.feedAndSnapshot(
            .down, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(landed.cursor, 4, "two lines down in scalar offsets")

        // Insert-mode Left at end-of-line: A enters Insert at EOL,
        // Left moves one scalar back, typing lands mid-line.
        let insertBridge = VimBridge(text: "ab")
        _ = insertBridge.feedAndSnapshot(
            .char("A"), atMilliseconds: VimBridge.nowMilliseconds())
        _ = insertBridge.feedAndSnapshot(
            .left, atMilliseconds: VimBridge.nowMilliseconds())
        let typed = try XCTUnwrap(insertBridge.feedAndSnapshot(
            .char("X"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(typed.text, "aXb")
    }

    func testBridgeSetTextKeepsRegisters() throws {
        let bridge = VimBridge(text: "one\ntwo")
        _ = feedChars(bridge, "yy")
        // Linewise register text carries no trailing newline; the
        // kind records the linewise-ness (core register model).
        XCTAssertEqual(bridge.register(named: "\"")?.text, "one")
        XCTAssertEqual(bridge.register(named: "\"")?.kind, "linewise")
        XCTAssertTrue(bridge.setText("three\nfour", cursorScalarOffset: 0))
        let pasted = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("p"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertTrue(pasted.text.hasPrefix("three\n"),
                      "registers survive the text sync (no handle recreation)")
        XCTAssertTrue(pasted.text.contains("one"))
    }

    func testBridgeSearchIncsearchAndExInput() throws {
        let bridge = VimBridge(text: "hello world")
        let searching = try XCTUnwrap(feedChars(bridge, "/wor"))
        XCTAssertEqual(searching.searchInput?.text, "wor")
        XCTAssertEqual(searching.searchInput?.isForward, true)
        XCTAssertNotNil(searching.incsearchRange)

        let exBridge = VimBridge(text: "hello")
        let inEx = try XCTUnwrap(feedChars(exBridge, ":wq"))
        XCTAssertEqual(inEx.exInput, "wq")
        XCTAssertEqual(inEx.cmdline?.displayText, ":wq")
    }

    func testBridgeExposesPendingMarkStatus() throws {
        let bridge = VimBridge(text: "one two")
        let quote = try XCTUnwrap(feedChars(bridge, "'"))
        XCTAssertEqual(quote.pendingMark, "'")
        let cancelled = try XCTUnwrap(bridge.feedAndSnapshot(
            .esc, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertNil(cancelled.pendingMark)
        let backtick = try XCTUnwrap(feedChars(bridge, "`"))
        XCTAssertEqual(backtick.pendingMark, "`")

        // Insert <C-o>' resumes Insert with core pending_mark still set.
        let insertBridge = VimBridge(text: "one two")
        _ = insertBridge.feedAndSnapshot(
            .char("i"), atMilliseconds: VimBridge.nowMilliseconds())
        _ = insertBridge.feedAndSnapshot(
            .ctrl("o"), atMilliseconds: VimBridge.nowMilliseconds())
        let pending = try XCTUnwrap(insertBridge.feedAndSnapshot(
            .char("'"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(pending.mode, .insert)
        XCTAssertEqual(pending.pendingMark, "'")
    }

    func testBridgeLoadIdeavimrcDiagnostics() {
        let bridge = VimBridge(text: "hello")
        let diagnostics = bridge.loadIdeavimrc("nmap <leader>x <Action>(NoSuchThing)\nset number")
        // Unknown actions/options surface as line-numbered
        // diagnostics; a clean file yields none on reload.
        XCTAssertTrue(diagnostics.allSatisfy { $0.line >= 1 })
        XCTAssertEqual(bridge.loadShippedIdeavimrc().isEmpty, true,
                       "Will's shipped defaults parse clean")
    }

    // MARK: - Issue #41: options, viewport setters, clipboard

    func testViewportMetricsCompute() {
        let metrics = VimViewportMetrics.compute(
            viewportWidth: 400, viewportHeight: 800,
            lineHeight: 20, charAdvance: 10)
        XCTAssertEqual(metrics, VimViewportMetrics(pageLines: 40, wrapWidthColumns: 40))
        XCTAssertNil(VimViewportMetrics.compute(
            viewportWidth: 0, viewportHeight: 800,
            lineHeight: 20, charAdvance: 10))
        XCTAssertNil(VimViewportMetrics.compute(
            viewportWidth: 400, viewportHeight: 800,
            lineHeight: 0, charAdvance: 10))
    }

    func testIndentDetector() {
        XCTAssertEqual(
            VimIndentDetector.detectedShiftwidth(
                in: "class A {\n    void f() {\n        x();\n    }\n}"),
            4)
        XCTAssertEqual(
            VimIndentDetector.detectedShiftwidth(
                in: "def f():\n  x()\n  if y:\n    z()"),
            2)
        XCTAssertNil(VimIndentDetector.detectedShiftwidth(in: "no\nindent\nhere"))
        XCTAssertNil(VimIndentDetector.detectedShiftwidth(in: "a\n\tb\n\t\tc"),
                     "tab-indented files keep the engine default")
    }

    func testCommentstringMapping() {
        XCTAssertEqual(VimCommentstring.forFilename("Day01.java"), "// %s")
        XCTAssertEqual(VimCommentstring.forFilename("sol.PY"), "# %s")
        XCTAssertEqual(VimCommentstring.forFilename("index.html"), "<!-- %s -->")
        XCTAssertNil(VimCommentstring.forFilename("notes.txt"))
    }

    func testBridgeStatusOptions() throws {
        let bridge = VimBridge(text: "hello")
        _ = bridge.loadIdeavimrc("set number\nset timeoutlen=250\nset scrolloff=3")
        let snapshot = try XCTUnwrap(bridge.snapshot())
        XCTAssertTrue(snapshot.options.number)
        XCTAssertEqual(snapshot.options.timeoutlen, 250)
        XCTAssertEqual(snapshot.options.scrolloff, 3)
    }

    private func lineIndex(ofScalarOffset offset: Int, in text: String) -> Int {
        var scalars = 0
        var line = 0
        for character in text {
            if scalars >= offset { break }
            scalars += character.unicodeScalars.count
            if character == "\n" { line += 1 }
        }
        return line
    }

    func testBridgePageLinesSetterSizesCtrlF() throws {
        let text = (0..<30).map { "line\($0)" }.joined(separator: "\n")
        let bridge = VimBridge(text: text)
        XCTAssertTrue(bridge.setPageLines(5))
        let snapshot = try XCTUnwrap(bridge.feedAndSnapshot(
            .ctrl("f"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(lineIndex(ofScalarOffset: snapshot.cursor, in: snapshot.text), 5,
                       "<C-f> pages by the shell-supplied page size, not the core default 10")
    }

    func testBridgeWrapWidthSetterSizesGj() throws {
        let bridge = VimBridge(text: String(repeating: "0123456789", count: 4))
        _ = bridge.loadIdeavimrc("set wrap")
        XCTAssertTrue(bridge.setWrapWidthColumns(10))
        _ = bridge.feedAndSnapshot(
            .char("g"), atMilliseconds: VimBridge.nowMilliseconds())
        let snapshot = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("j"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(snapshot.cursor, 10,
                       "gj moves one display line (10 columns) under wrap")
    }

    func testBridgeShiftwidthSetterSizesIndent() throws {
        let bridge = VimBridge(text: "ab\ncd")
        XCTAssertTrue(bridge.setShiftwidth(2))
        let snapshot = try XCTUnwrap(feedChars(bridge, ">>"))
        XCTAssertTrue(snapshot.text.hasPrefix("  ab"),
                      ">> indents by the shell-supplied shiftwidth, not the default 8")
    }

    func testBridgeCommentstringSetterDrivesGcc() throws {
        let bridge = VimBridge(text: "code")
        XCTAssertTrue(bridge.setCommentstring("# %s"))
        let snapshot = try XCTUnwrap(feedChars(bridge, "gcc"))
        XCTAssertEqual(snapshot.text, "# code")
    }

    func testBridgeClipboardCallbacksRoundtrip() throws {
        final class FakeClipboard { var stored: String? }
        let fake = FakeClipboard()
        let bridge = VimBridge(text: "hello world")
        XCTAssertTrue(bridge.installClipboard(
            get: { fake.stored }, set: { fake.stored = $0 }))
        _ = bridge.loadIdeavimrc("set clipboard=unnamedplus")

        _ = feedChars(bridge, "yiw")
        XCTAssertEqual(fake.stored, "hello",
                       "unnamedplus yank reaches the system clipboard backend")

        fake.stored = "Seeded"
        let put = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("p"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertTrue(put.text.contains("Seeded"),
                      "put reads text copied outside the editor")

        bridge.clearClipboardCallbacks()
        fake.stored = nil
        _ = feedChars(bridge, "yy")
        XCTAssertNil(fake.stored,
                     "clearing callbacks restores the in-memory clipboard")
    }

    func testBridgeInteriorNulInitAndSetTextRefused() throws {
        // Issue #104: `kestrel_vim_new` / `kestrel_vim_set_text` are
        // C-string exports with no length-prefixed sibling in the
        // pinned core, so NUL-containing text would seed/sync
        // truncated and the applied snapshot would overwrite the
        // view's full text. The bridge refuses instead.
        let dead = VimBridge(text: "a\u{0}b")
        XCTAssertFalse(dead.isAlive,
                       "NUL seed text gets no engine (plain Swift editing)")
        XCTAssertNil(dead.snapshot())

        let bridge = VimBridge(text: "one\ntwo")
        XCTAssertTrue(bridge.isAlive)
        XCTAssertFalse(bridge.setText("a\u{0}b", cursorScalarOffset: 0),
                       "NUL sync is refused, never truncated")
        let snapshot = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("j"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(snapshot.text, "one\ntwo",
                       "refused sync leaves the engine text untouched")
    }

    func testBridgeClipboardGetInteriorNulSurvivesPutAndRegister() throws {
        // Issue #104: the clipboard-get callback is already
        // length-prefixed (`kestrel_string_clone` with a byte
        // count), so a put of pasteboard text containing an
        // interior NUL must land whole, and the unnamed register
        // must read back whole via the length-prefixed register
        // JSON (the set callback itself is a C string the core
        // skips for NUL text — the snapshot/register path is how
        // the shell still delivers such yanks to UIPasteboard).
        final class FakeClipboard { var stored: String?; var setCalls: [String] = [] }
        let fake = FakeClipboard()
        fake.stored = "a\u{0}b"
        let bridge = VimBridge(text: "x")
        XCTAssertTrue(bridge.installClipboard(
            get: { fake.stored },
            set: { fake.setCalls.append($0); fake.stored = $0 }))
        _ = bridge.loadIdeavimrc("set clipboard=unnamedplus")

        let put = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("p"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertTrue(put.text.contains("a\u{0}b"),
                      "put of NUL-containing pasteboard text survives whole: \(put.text.debugDescription)")
        XCTAssertEqual(bridge.register(named: "\"")?.text, "a\u{0}b")

        // Yank the line holding the NUL text into a named register
        // (the unnamed read prefers the clipboard under
        // unnamedplus, so it cannot observe the yank): the
        // register reads back whole over the length-prefixed
        // register JSON.
        _ = feedChars(bridge, "\"ayy")
        XCTAssertEqual(bridge.register(named: "a")?.text, "xa\u{0}b")
        XCTAssertEqual(bridge.register(named: "a")?.kind, "linewise")

        // An unnamed yank of the same text reaches the C-string
        // set callback only as a skip, never as a truncated "xa".
        _ = feedChars(bridge, "yy")
        XCTAssertFalse(fake.setCalls.contains("xa"),
                       "core must skip, never truncate, NUL register text")
    }

    func testViewInteriorNulSyncRefusalFallsBackToPlainSwiftEditing() throws {
        // Issue #104: when the engine refuses a NUL-containing sync
        // (Cmd-V paste into a Vim-enabled editor), the view must
        // drop the stale controller and edit on the plain Swift
        // path — otherwise the next Vim key would apply the
        // pre-paste snapshot over the full text, silently losing
        // the paste.
        let view = MetalEditorView(text: "one\ntwo")
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController, "normal text gets an engine")

        view.text = "one\na\u{0}b\ntwo"
        XCTAssertEqual(view.text, "one\na\u{0}b\ntwo")
        XCTAssertNil(view.vimController,
                     "refused sync drops the stale engine")

        view.insertText("X")
        XCTAssertTrue(view.text.contains("a\u{0}b"),
                      "NUL paste survives the next key: \(view.text.debugDescription)")
        XCTAssertTrue(view.text.contains("X"),
                      "plain Swift editing accepts the key: \(view.text.debugDescription)")
    }

    func testViewInteriorNulOnReEnableStaysOnPlainSwiftPath() throws {
        // Issue #104: re-enabling Vim over text that gained an
        // interior NUL (or enabling it on a NUL document) must not
        // keep a live engine over an empty/truncated seed.
        let view = MetalEditorView(text: "one\ntwo")
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        view.vimEnabled = false
        view.text = "a\u{0}b"
        view.vimEnabled = true
        XCTAssertNil(view.vimController,
                     "NUL text on re-enable stays on the plain Swift path")
        view.insertText("X")
        XCTAssertTrue(view.text.contains("a\u{0}b"))
        XCTAssertTrue(view.text.contains("X"))

        let seeded = MetalEditorView(text: "a\u{0}b")
        seeded.vimEnabled = true
        XCTAssertNil(seeded.vimController,
                     "NUL seed gets no engine, like VimBridge.init(text:)")
        seeded.insertText("X")
        XCTAssertTrue(seeded.text.contains("a\u{0}b"))
        XCTAssertTrue(seeded.text.contains("X"))
    }

    func testApplySnapshotPublishesOptions() {
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let state = VimUIState(defaults: suite)
        let snapshot = VimSnapshot(
            mode: .normal, text: "x", cursor: 0, modified: false,
            showMode: true, showCmd: true, showcmdText: "",
            pendingKeys: "", pendingOperator: nil, typedCount: nil,
            exInput: nil, searchInput: nil, incsearchRange: nil,
            visualSelections: [], sneakEnabled: false,
            whichKeyDelayMs: 200, whichKeyHints: [], registers: [],
            effects: [],
            options: VimOptions(number: true, relativeNumber: true, scrolloff: 5))
        state.apply(snapshot: snapshot)
        XCTAssertTrue(state.vimOptions.number)
        XCTAssertTrue(state.vimOptions.relativeNumber)
        XCTAssertEqual(state.vimOptions.scrolloff, 5)
    }

    // MARK: - Issue #51: search match count + yank flash

    func testSearchCountPlannerIncsearchAndLanding() {
        let text = "hello world hello"
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "hello", text: text,
                incsearchRange: 0..<5, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "hello", text: text,
                incsearchRange: 12..<17, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 2, total: 2))
        // After submit, `n`/`N` land the caret at a match start.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "hello", text: text,
                incsearchRange: nil, cursorScalarOffset: 12),
            VimSearchMatchCount(current: 2, total: 2))
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "hello", text: text,
                incsearchRange: nil, cursorScalarOffset: 0)?.displayText,
            "1 of 2")
        // Caret mid-match or off-match hides the count.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "hello", text: text,
            incsearchRange: nil, cursorScalarOffset: 5))
        // Non-overlapping scan.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "aa", text: "aaaa",
                incsearchRange: 2..<4, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 2, total: 2))
    }

    func testSearchCountPlannerPlainPatternsOnly() {
        XCTAssertTrue(VimSearchCountPlanner.isPlainPattern("hello"))
        XCTAssertTrue(VimSearchCountPlanner.isPlainPattern("a/b"))
        XCTAssertFalse(VimSearchCountPlanner.isPlainPattern(""))
        XCTAssertFalse(VimSearchCountPlanner.isPlainPattern("h.llo"))
        XCTAssertFalse(VimSearchCountPlanner.isPlainPattern("a+b"))
        XCTAssertFalse(VimSearchCountPlanner.isPlainPattern("foo\\d"))
        XCTAssertFalse(VimSearchCountPlanner.isPlainPattern("Day01.java"))
        // A supported regex pattern counts too (issue #100);
        // the full regex matrix lives in
        // testSearchCountPlannerRegexPatterns.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "h.llo", text: "hello world hello",
                incsearchRange: 0..<5, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        // A preview that is not a literal occurrence (e.g. a
        // case-insensitive engine match) hides rather than lies.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "hello", text: "hello world hello",
            incsearchRange: 6..<11, cursorScalarOffset: 0))
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "zzz", text: "hello",
            incsearchRange: nil, cursorScalarOffset: 0))
    }

    func testSearchCountPlannerScalarConversion() {
        // 😀 is one Unicode scalar: scalars a0 😀1 b2 😀3 c4.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "\u{1F600}", text: "a\u{1F600}b\u{1F600}c",
                incsearchRange: 3..<4, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 2, total: 2))
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "\u{1F600}", text: "a\u{1F600}b\u{1F600}c",
                incsearchRange: nil, cursorScalarOffset: 3),
            VimSearchMatchCount(current: 2, total: 2))
    }

    // MARK: - Issue #100: regex search match count

    func testSearchCountPlannerRegexPatterns() {
        // `.` + incsearch preview on the second match.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "h.llo", text: "hello world hello",
                incsearchRange: 12..<17, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 2, total: 2))
        // Caret landing after submit: `abc axc aac`, caret at
        // the second `a.c` start.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "a.c", text: "abc axc aac",
                incsearchRange: nil, cursorScalarOffset: 4),
            VimSearchMatchCount(current: 2, total: 3))
        // `\d\+` runs.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "\\d\\+", text: "a1 b22 c333",
                incsearchRange: 4..<6, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 2, total: 3))
        // `^` anchors at line starts only.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "^foo", text: "foo bar\nfoo baz\nxfoo",
                incsearchRange: 0..<3, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        // `$` anchors at line ends.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "o$", text: "foo\nbaro",
                incsearchRange: 2..<3, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        // Mid-pattern `^` is a literal caret.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "a^b", text: "a^b aab",
                incsearchRange: 0..<3, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 1))
        // Character class with quantifier.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "[0-9]\\+", text: "a1 b22",
                incsearchRange: 1..<2, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        // Group + alternation.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "\\(cat\\|dog\\)", text: "cat dog bird cat",
                incsearchRange: 13..<16, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 3, total: 3))
        // Word boundaries: the `cat` inside `scatter` is no match.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "\\<cat\\>", text: "cat scatter cat",
                incsearchRange: 12..<15, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 2, total: 2))
        // `\c` makes the counted match case-insensitive.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "\\chello", text: "HELLO hello",
                incsearchRange: 0..<5, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        // `\zs` trims the counted range to the group.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "foo\\zsbar", text: "foobar foobar",
                incsearchRange: 3..<6, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 2))
        // Zero-width pattern counts every empty match.
        XCTAssertEqual(
            VimSearchCountPlanner.matchCount(
                pattern: "x*", text: "ab",
                incsearchRange: 0..<0, cursorScalarOffset: 0),
            VimSearchMatchCount(current: 1, total: 3))
        // A preview that is not a regex match hides the count.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "h.llo", text: "hello world hello",
            incsearchRange: 6..<11, cursorScalarOffset: 0))
    }

    func testSearchCountPlannerRegexUnsupportedHides() {
        // Mode switches are outside the counted subset.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "\\vh.llo", text: "hello hello",
            incsearchRange: 0..<5, cursorScalarOffset: 0))
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "\\Mh.llo", text: "hello hello",
            incsearchRange: 0..<5, cursorScalarOffset: 0))
        // `\@` lookahead atoms: the engine rejects them too.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "foo\\@=bar", text: "foobar",
            incsearchRange: 0..<6, cursorScalarOffset: 0))
        // Backreferences.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "\\(a\\)\\1", text: "aa",
            incsearchRange: 0..<2, cursorScalarOffset: 0))
        // Trailing backslash.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "foo\\", text: "foo\\",
            incsearchRange: 0..<4, cursorScalarOffset: 0))
        // Unclosed character class.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "[abc", text: "abc",
            incsearchRange: 0..<3, cursorScalarOffset: 0))
        // Reversed quantifier bounds fail ICU compilation.
        XCTAssertNil(VimSearchCountPlanner.matchCount(
            pattern: "a\\{2,1}", text: "aa",
            incsearchRange: 0..<2, cursorScalarOffset: 0))
    }

    func testSearchCountPlannerRegexTranslation() {
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("\\d\\+")?.pattern,
            "\\d+")
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("^a^b")?.pattern,
            "^a\\^b")
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("\\(a\\|b\\)")?.pattern,
            "(?:a|b)")
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("\\<cat\\>")?.pattern,
            "(?<!\\w)(?=\\w)cat(?<=\\w)(?!\\w)")
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("a\\{,2}")?.pattern,
            "a{0,2}")
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("foo\\zsbar")?.pattern,
            "foo(bar)")
        XCTAssertEqual(
            VimSearchCountPlanner.translatedRegexPattern("foo\\zsbar")?.hasTrimGroup,
            true)
        XCTAssertNil(VimSearchCountPlanner.translatedRegexPattern("\\vfoo"))
        XCTAssertNil(VimSearchCountPlanner.translatedRegexPattern("foo\\"))
        XCTAssertNil(VimSearchCountPlanner.translatedRegexPattern("[abc"))
    }

    private func feedbackSnapshot(
        text: String, cursor: Int, searchInput: VimSearchInput?,
        incsearchRange: Range<Int>?
    ) -> VimSnapshot {
        VimSnapshot(
            mode: .normal, text: text, cursor: cursor, modified: false,
            showMode: true, showCmd: true, showcmdText: "",
            pendingKeys: "", pendingOperator: nil, typedCount: nil,
            exInput: nil, searchInput: searchInput,
            incsearchRange: incsearchRange,
            visualSelections: [], sneakEnabled: false,
            whichKeyDelayMs: 200, whichKeyHints: [], registers: [],
            effects: [])
    }

    func testUIStateSearchCountRegexPattern() {
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let state = VimUIState(defaults: suite)
        state.apply(snapshot: feedbackSnapshot(
            text: "a1 b22", cursor: 0,
            searchInput: VimSearchInput(isForward: true, text: "\\d\\+"),
            incsearchRange: 1..<2))
        XCTAssertEqual(state.searchCountText, "1 of 2")
        // Cmdline closed: `n` landed at the second run's start;
        // the remembered regex pattern still reports the ordinal.
        state.apply(snapshot: feedbackSnapshot(
            text: "a1 b22", cursor: 4, searchInput: nil, incsearchRange: nil))
        XCTAssertEqual(state.searchCountText, "2 of 2")
    }

    func testUIStateSearchCountRemembersPattern() {
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let state = VimUIState(defaults: suite)
        state.apply(snapshot: feedbackSnapshot(
            text: "axbx", cursor: 0,
            searchInput: VimSearchInput(isForward: true, text: "x"),
            incsearchRange: 1..<2))
        XCTAssertEqual(state.searchCountText, "1 of 2")
        // Cmdline closed: `n` landed on the second match; the
        // remembered pattern still reports the ordinal.
        state.apply(snapshot: feedbackSnapshot(
            text: "axbx", cursor: 3, searchInput: nil, incsearchRange: nil))
        XCTAssertEqual(state.searchCountText, "2 of 2")
        // Caret moved off any match: count hides again.
        state.apply(snapshot: feedbackSnapshot(
            text: "axbx", cursor: 0, searchInput: nil, incsearchRange: nil))
        XCTAssertEqual(state.searchCountText, "")
        // A freshly opened empty cmdline wins over the remembered
        // pattern (no stale count while typing a new search).
        state.apply(snapshot: feedbackSnapshot(
            text: "axbx", cursor: 3,
            searchInput: VimSearchInput(isForward: true, text: ""),
            incsearchRange: nil))
        XCTAssertEqual(state.searchCountText, "")
    }

    func testBridgeSearchCountLive() throws {
        let bridge = VimBridge(text: "hello world hello")
        let suite = UserDefaults(suiteName: "VimUITests-\(UUID().uuidString)")!
        let state = VimUIState(defaults: suite)
        let searching = try XCTUnwrap(feedChars(bridge, "/hello"))
        state.apply(snapshot: searching)
        XCTAssertEqual(state.searchCountText, "1 of 2")
        let submitted = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        state.apply(snapshot: submitted)
        // Core #779 (in ec8444c): accepting incsearch lands like a
        // plain search with a strict step from the origin, excluding
        // the match under the caret. The caret started on match 1, so
        // submit lands on match 2 and `n` wraps back to match 1.
        XCTAssertEqual(state.searchCountText, "2 of 2")
        let next = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("n"), atMilliseconds: VimBridge.nowMilliseconds()))
        state.apply(snapshot: next)
        XCTAssertEqual(state.searchCountText, "1 of 2")
    }

    func testDecodeEffectsYankHighlightFixture() {
        // The exact core #471 wire shape (its C-API test asserts
        // `[{"kind":"yank_highlight","ranges":[[0,5]]}]` for a
        // yank of "hello"). The pinned core predates that merge,
        // so the decoder is pinned here and lights up live on the
        // next pin bump.
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"yank_highlight\",\"ranges\":[[0,5],[6,11]]}]"),
            [.yankHighlight(ranges: [0..<5, 6..<11])])
        // Malformed/reversed pairs drop; an all-invalid effect
        // vanishes instead of flashing garbage.
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"yank_highlight\",\"ranges\":[[5,2],[7]]}]"),
            [])
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"yank_highlight\",\"ranges\":[]}]"),
            [])
        // Additive alongside existing kinds, order preserved.
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"message\",\"text\":\"hi\"},"
                + "{\"kind\":\"yank_highlight\",\"ranges\":[[0,1]]},"
                + "{\"kind\":\"from-the-future\"}]"),
            [.message("hi"), .yankHighlight(ranges: [0..<1])])
    }

    func testYankFlashPlannerConversionAndClamping() {
        XCTAssertEqual(
            VimYankFlashPlanner.characterRanges(
                forScalarRanges: [0..<5, 6..<11], in: "hello world"),
            [0..<5, 6..<11])
        XCTAssertEqual(
            VimYankFlashPlanner.characterRanges(
                forScalarRanges: [8..<99, -5..<3, 3..<3],
                in: "hello world"),
            [8..<11, 0..<3])
        // Combining sequence: scalars e0 ́1 x2, Characters é,x.
        let combining = "e\u{0301}x"
        XCTAssertEqual(
            VimYankFlashPlanner.characterRanges(
                forScalarRanges: [0..<2, 2..<3], in: combining),
            [0..<1, 1..<2])
        XCTAssertGreaterThan(VimYankFlashPlanner.durationMilliseconds, 0)
    }

    // MARK: - Live yank flash + easymotion labels (issue #54 pin)

    func testBridgeYankHighlightFiresLive() throws {
        // The shipped config loads with `highlightedyank` opted in
        // by the shell (core defaults it off), so a live `ye`
        // yank emits core #471's effect through the decoder.
        let bridge = VimBridge(text: "hello world")
        let snapshot = try XCTUnwrap(feedChars(bridge, "ye"))
        XCTAssertTrue(
            snapshot.effects.contains(.yankHighlight(ranges: [0..<5])),
            "ye yanks 'hello' and flashes it live, got \(snapshot.effects)")
    }

    func testBridgeYankHighlightOffWhenUserVimrcOmitsOption() throws {
        // A user vimrc load replaces shipped options with the
        // file's own values (core default: highlightedyank off),
        // so the flash stays off — the user's config wins.
        let bridge = VimBridge(text: "hello world")
        _ = bridge.loadIdeavimrc("set number\n")
        let snapshot = try XCTUnwrap(feedChars(bridge, "ye"))
        XCTAssertFalse(
            snapshot.effects.contains(where: {
                if case .yankHighlight = $0 { return true }
                return false
            }),
            "no flash when the user config leaves the option off")
    }

    func testBridgeEasymotionBeginLabelsAndJumpLive() throws {
        // Core #550 (easymotion-s, two-char target "on"): matches
        // ahead of the cursor get labels a/s and typing the label
        // lands on that match. The offsets/labels are core's own
        // documented example shape.
        let bridge = VimBridge(text: "one two one two one")
        let offered = try XCTUnwrap(
            bridge.beginEasymotion(kind: .twoChar, target: "on"))
        XCTAssertEqual(offered, [
            VimEasymotionLabel(label: "a", scalarOffset: 8),
            VimEasymotionLabel(label: "s", scalarOffset: 16),
        ])
        // The same labels ride the status snapshot the view paints.
        let pending = try XCTUnwrap(bridge.snapshot())
        XCTAssertEqual(pending.easymotionLabels, offered)
        // Typing the "s" label jumps to the second match and
        // clears the session.
        let jumped = try XCTUnwrap(bridge.feedAndSnapshot(
            .char("s"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(jumped.cursor, 16)
        XCTAssertTrue(jumped.easymotionLabels.isEmpty)
    }

    func testDecodeEasymotionLabelsFixture() {
        XCTAssertEqual(
            VimBridge.decodeEasymotionLabels(
                "[{\"label\":\"a\",\"offset\":8},{\"label\":\"sd\",\"offset\":16}]"),
            [
                VimEasymotionLabel(label: "a", scalarOffset: 8),
                VimEasymotionLabel(label: "sd", scalarOffset: 16),
            ])
        XCTAssertEqual(VimBridge.decodeEasymotionLabels("[]"), [])
        XCTAssertEqual(VimBridge.decodeEasymotionLabels("garbage"), [])
    }

    func testEasymotionLabelPlannerConversion() {
        // "éx one": é is 1 Character / 2 scalars; "one" starts at
        // scalar 4, Character 3.
        let text = "e\u{0301}x one"
        let overlays = EasymotionLabelPlanner.overlays(
            for: [
                VimEasymotionLabel(label: "a", scalarOffset: 4),
                VimEasymotionLabel(label: "", scalarOffset: 0),
                VimEasymotionLabel(label: "z", scalarOffset: 999),
            ],
            in: text)
        XCTAssertEqual(overlays, [
            EasymotionLabelOverlay(characterOffset: 3, label: "a"),
        ])
    }

    // MARK: - gf open-file, :bd payload, ZZ/ZQ, cmdline history (issue #56 pin)

    func testDecodeEffectsOpenFileAndBufferCloseFixtures() {
        // Exact wire shapes from the core capi tests (#617/#613).
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"open_file\",\"path\":\"/aoc/src/Main.java\","
                + "\"raw\":\"Main.java\"}]"),
            [.openFile(path: "/aoc/src/Main.java", raw: "Main.java")])
        // Payload-less open_file (skew) drops instead of opening "".
        XCTAssertEqual(
            VimBridge.decodeEffects("[{\"kind\":\"open_file\"}]"), [])
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"command\",\"id\":\"buffer.close\"}]"),
            [.bufferClose(buffer: nil, range: nil, name: nil, force: false)])
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"command\",\"id\":\"buffer.close\",\"buffer\":2}]"),
            [.bufferClose(buffer: 2, range: nil, name: nil, force: false)])
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"command\",\"id\":\"buffer.close\",\"force\":true}]"),
            [.bufferClose(buffer: nil, range: nil, name: nil, force: true)])
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"command\",\"id\":\"buffer.close\",\"buffer\":2,"
                + "\"name\":\"foo.txt\",\"force\":true}]"),
            [.bufferClose(buffer: 2, range: nil, name: "foo.txt", force: true)])
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"command\",\"id\":\"buffer.close\","
                + "\"range\":{\"start\":{\"absolute\":1,\"offset\":0},"
                + "\"end\":{\"absolute\":3,\"offset\":0}}}]"),
            [.bufferClose(
                buffer: nil,
                range: VimBufferRange(startLine: 1, endLine: 3),
                name: nil, force: false)])
        // Other command ids stay plain commands.
        XCTAssertEqual(
            VimBridge.decodeEffects(
                "[{\"kind\":\"command\",\"id\":\"vim.showRegisters\"}]"),
            [.command("vim.showRegisters")])
    }

    func testBridgeGfEmitsOpenFileEffectLive() throws {
        // Core #617 example shape: `gf` on the file name under
        // the cursor resolves against the current file's folder.
        let bridge = VimBridge(
            text: "see Main.java here", filename: "/aoc/src/Day01.java")
        _ = try XCTUnwrap(feedChars(bridge, "w"))
        let snapshot = try XCTUnwrap(feedChars(bridge, "gf"))
        XCTAssertEqual(
            snapshot.effects,
            [.openFile(path: "/aoc/src/Main.java", raw: "Main.java")])
    }

    func testBridgeGfFallsBackToWorkspaceRootLive() throws {
        // No directory in the buffer filename: the workspace
        // root setter (core #617) is the resolution base.
        let bridge = VimBridge(text: "see Main.java here", filename: "Day01.java")
        XCTAssertTrue(bridge.setWorkspaceRoot("/aoc"))
        _ = try XCTUnwrap(feedChars(bridge, "w"))
        let snapshot = try XCTUnwrap(feedChars(bridge, "gf"))
        XCTAssertEqual(
            snapshot.effects,
            [.openFile(path: "/aoc/Main.java", raw: "Main.java")])
    }

    func testBridgeZZAndZQEmitWriteQuitAndQuitLive() throws {
        // Core #660: ZZ writes-if-modified then quits; ZQ quits
        // discarding (the shell must not veto it as dirty).
        let zzBridge = VimBridge(text: "hello")
        let zz = try XCTUnwrap(feedChars(zzBridge, "ZZ"))
        XCTAssertEqual(
            zz.effects,
            [.writeQuit(onlyIfModified: true, force: false, path: nil)])
        let zqBridge = VimBridge(text: "hello")
        let zq = try XCTUnwrap(feedChars(zqBridge, "ZQ"))
        XCTAssertEqual(zq.effects, [.quit])
    }

    func testBridgeBdEmitsBufferClosePayloadLive() throws {
        // Core #613: `:bd` payloads ride the buffer.close command.
        let bridge = VimBridge(text: "hello")
        _ = try XCTUnwrap(feedChars(bridge, ":2bd"))
        let numbered = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(
            numbered.effects,
            [.bufferClose(buffer: 2, range: nil, name: nil, force: false)])
        _ = try XCTUnwrap(feedChars(bridge, ":bdelete!"))
        let forced = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(
            forced.effects,
            [.bufferClose(buffer: nil, range: nil, name: nil, force: true)])
    }

    func testBridgeCmdlineHistoryRecallAndEditingLive() throws {
        // Core #665: <Up>/<Down> recall, <C-U> clears, <C-W>
        // deletes a word — all engine-side in the prompt.
        let bridge = VimBridge(text: "hello")
        _ = try XCTUnwrap(feedChars(bridge, ":wq"))
        _ = try XCTUnwrap(bridge.feedAndSnapshot(
            .enter, atMilliseconds: VimBridge.nowMilliseconds()))
        _ = try XCTUnwrap(feedChars(bridge, ":"))
        let recalled = try XCTUnwrap(bridge.feedAndSnapshot(
            .up, atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(recalled.exInput, "wq")
        let cleared = try XCTUnwrap(bridge.feedAndSnapshot(
            .ctrl("u"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(cleared.exInput, "")
        _ = try XCTUnwrap(feedChars(bridge, "wq"))
        let wordDeleted = try XCTUnwrap(bridge.feedAndSnapshot(
            .ctrl("w"), atMilliseconds: VimBridge.nowMilliseconds()))
        XCTAssertEqual(wordDeleted.exInput, "")
    }

    func testGotoFilePlannerLineSuffix() {
        // "see Main.java:42 here": caret on 'M' (scalar 4).
        let jump = VimGotoFilePlanner.lineSuffix(
            in: "see Main.java:42 here", cursorScalarOffset: 4)
        XCTAssertEqual(jump?.line, 42)
        XCTAssertNil(jump?.column)
        let jumpColumn = VimGotoFilePlanner.lineSuffix(
            in: "see Main.java:42:7 here", cursorScalarOffset: 4)
        XCTAssertEqual(jumpColumn?.line, 42)
        XCTAssertEqual(jumpColumn?.column, 7)
        // No colon suffix (plain gf), caret off a name, and :0
        // all stay plain opens.
        XCTAssertNil(VimGotoFilePlanner.lineSuffix(
            in: "see Main.java here", cursorScalarOffset: 4))
        XCTAssertNil(VimGotoFilePlanner.lineSuffix(
            in: "see Main.java:42 here", cursorScalarOffset: 3))
        XCTAssertNil(VimGotoFilePlanner.lineSuffix(
            in: "see Main.java:0 here", cursorScalarOffset: 4))
    }

    func testOpenFilePlannerCandidates() {
        let candidates = VimOpenFilePlanner.candidates(
            path: "/aoc/src/Main.java", raw: "Main.java",
            workspaceRoot: "/aoc", currentFilePath: "/aoc/src/Day01.java",
            homeDirectory: "/Users/w")
        XCTAssertEqual(candidates.first, "/aoc/src/Main.java")
        XCTAssertTrue(candidates.contains("/aoc/Main.java"))
        // Relative resolved path joins workspace root, then the
        // current folder; tilde expands against the home param.
        let relative = VimOpenFilePlanner.candidates(
            path: "inputs/day01.txt", raw: "inputs/day01.txt",
            workspaceRoot: "/aoc", currentFilePath: "/aoc/src/Day01.java",
            homeDirectory: "/Users/w")
        XCTAssertEqual(relative.first, "/aoc/inputs/day01.txt")
        XCTAssertTrue(relative.contains("/aoc/src/inputs/day01.txt"))
        let tilde = VimOpenFilePlanner.candidates(
            path: "~/aoc/Day01.java", raw: "~/aoc/Day01.java",
            workspaceRoot: nil, currentFilePath: nil,
            homeDirectory: "/Users/w")
        XCTAssertEqual(tilde.first, "/Users/w/aoc/Day01.java")
    }

    func testRemoteOpenFilePlannerCandidates() {
        // Remote `gf`: the remote document's directory wins, then
        // the remote workspace root, then the bare name.
        let candidates = RemoteVimOpenFilePlanner.gotoFileCandidates(
            path: "Util.java", raw: "Util.java",
            remoteWorkspaceRoot: "/remote/ws",
            currentFilePath: "/remote/ws/lib/Day01.java")
        XCTAssertEqual(candidates, [
            "/remote/ws/lib/Util.java",
            "/remote/ws/Util.java",
            "Util.java",
        ])
        // An absolute engine-resolved path stands alone, first.
        let absolute = RemoteVimOpenFilePlanner.gotoFileCandidates(
            path: "/remote/ws/lib/Util.java", raw: "Util.java",
            remoteWorkspaceRoot: "/remote/ws",
            currentFilePath: "/remote/ws/lib/Day01.java")
        XCTAssertEqual(absolute.first, "/remote/ws/lib/Util.java")
        // `../` resolves lexically against the document's folder.
        let dotdot = RemoteVimOpenFilePlanner.gotoFileCandidates(
            path: "../Day02.java", raw: "../Day02.java",
            remoteWorkspaceRoot: "/remote/ws",
            currentFilePath: "/remote/ws/lib/Day01.java")
        XCTAssertEqual(dotdot.first, "/remote/ws/Day02.java")
    }

    func testRemoteEditPlannerCandidatesAndNormalization() {
        let edit = RemoteVimOpenFilePlanner.editCandidates(
            path: "lib/Util.java",
            remoteWorkspaceRoot: "/remote/ws",
            currentFilePath: "/remote/ws/Day01.java")
        XCTAssertEqual(edit, ["/remote/ws/lib/Util.java", "lib/Util.java"])
        // A `~` host path is never expanded against the device home.
        let tilde = RemoteVimOpenFilePlanner.editCandidates(
            path: "~/code/Day01.java",
            remoteWorkspaceRoot: "/remote/ws",
            currentFilePath: "/remote/ws/Day01.java")
        XCTAssertEqual(tilde, ["~/code/Day01.java"])
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.normalized("/remote//ws/./lib/../Day02.java"),
            "/remote/ws/Day02.java")
        XCTAssertEqual(RemoteVimOpenFilePlanner.normalized("/../a.java"), "/a.java")
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.normalized("~/code/../x.java"), "~/x.java")
    }

    func testRemoteWritePlannerTarget() {
        // `:w <path>` on a remote document (issue #102): a
        // relative name resolves against the remote document's
        // directory — the one destination, not a candidate list.
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "copy.txt",
                remoteWorkspaceRoot: "/remote/ws",
                currentFilePath: "/remote/ws/lib/Day01.java"),
            "/remote/ws/lib/copy.txt")
        // `../` normalizes lexically against that directory.
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "../Day02.java",
                remoteWorkspaceRoot: "/remote/ws",
                currentFilePath: "/remote/ws/lib/Day01.java"),
            "/remote/ws/Day02.java")
        // Absolute and `~` host paths stand alone as written.
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "/remote/other/x.txt",
                remoteWorkspaceRoot: "/remote/ws",
                currentFilePath: "/remote/ws/Day01.java"),
            "/remote/other/x.txt")
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "~/code/x.txt",
                remoteWorkspaceRoot: "/remote/ws",
                currentFilePath: "/remote/ws/Day01.java"),
            "~/code/x.txt")
        // Without a directory anchor the workspace root wins,
        // then the bare (normalized) name; empty writes nowhere.
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "copy.txt",
                remoteWorkspaceRoot: "/remote/ws",
                currentFilePath: "Day01.java"),
            "/remote/ws/copy.txt")
        XCTAssertEqual(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "./copy.txt",
                remoteWorkspaceRoot: nil,
                currentFilePath: nil),
            "copy.txt")
        XCTAssertNil(
            RemoteVimOpenFilePlanner.writeTarget(
                path: "", remoteWorkspaceRoot: "/remote/ws",
                currentFilePath: "/remote/ws/Day01.java"))
    }

    // MARK: - Issue #183: EditorVimSession shell migration

    func testViewLanguageIndentProviderUsesSyntaxSuggestIndent() throws {
        let view = MetalEditorView(text: "class A {\n}")
        view.highlightFilename = "/tmp/Day01.java"
        view.vimFilename = "/tmp/Day01.java"
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        // `o` below the opening-brace line: Java provider indents 4 spaces.
        _ = view.feedVimKey(.char("o"))
        XCTAssertEqual(view.text, "class A {\n    \n}")
        _ = view.feedVimKey(.esc)

        // `=` reindent goes through the same language provider.
        let reindent = MetalEditorView(text: "class A {\nint x;\n}")
        reindent.highlightFilename = "/tmp/Day01.java"
        reindent.vimFilename = "/tmp/Day01.java"
        reindent.vimEnabled = true
        _ = reindent.feedVimKey(.char("j"))
        _ = reindent.feedVimKey(.char("="))
        _ = reindent.feedVimKey(.char("="))
        XCTAssertEqual(reindent.text, "class A {\n    int x;\n}")
    }

    func testViewShippedResetLeavesTextUnchangedFromPendingStates() throws {
        let source = "alpha\n{\nbeta gamma"

        let countView = MetalEditorView(text: source)
        countView.vimEnabled = true
        _ = countView.feedVimKey(.char("2"))
        _ = countView.loadVimrc(nil)
        XCTAssertEqual(countView.text, source)
        XCTAssertEqual(countView.vimController?.lastSnapshot?.typedCount, 2)

        let operatorView = MetalEditorView(text: "hello world")
        operatorView.vimEnabled = true
        _ = operatorView.loadVimrc("set number\n")
        _ = operatorView.feedVimKey(.char("d"))
        _ = operatorView.loadVimrc(nil)
        XCTAssertEqual(operatorView.text, "hello world")
        XCTAssertEqual(operatorView.vimController?.lastSnapshot?.pendingOperator, "d")
        _ = operatorView.feedVimKey(.char("w"))
        XCTAssertEqual(operatorView.text, "world")

        let markView = MetalEditorView(text: source)
        markView.vimEnabled = true
        _ = markView.feedVimKey(.char("'"))
        _ = markView.loadVimrc(nil)
        XCTAssertEqual(markView.text, source)
        XCTAssertEqual(markView.vimController?.lastSnapshot?.pendingMark, "'")

        let bracketView = MetalEditorView(text: source)
        bracketView.vimEnabled = true
        _ = bracketView.loadVimrc("set number\n")
        _ = bracketView.feedVimKey(.char("]"))
        _ = bracketView.loadVimrc(nil)
        XCTAssertEqual(bracketView.text, source)
        _ = bracketView.feedVimKey(.char("]"))
        XCTAssertEqual(bracketView.text, source)
        XCTAssertEqual(bracketView.vimController?.lastSnapshot?.cursor, 6)
    }

    func testViewYankFlashLightsAndClears() {
        let view = MetalEditorView(text: "hello world")
        view.vimEnabled = true
        XCTAssertNotNil(view.vimController)
        for key in ["y", "i", "w"] {
            _ = view.feedVimKey(.char(Character(key)))
        }
        XCTAssertEqual(view.vimYankFlashRanges, [0..<5],
                       "shipped highlightedyank lights the yanked range")
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertNil(view.vimYankFlashRanges,
                     "flash clears after its display duration")
    }

    func testBufferClosePlannerResolution() {
        typealias Doc = VimBufferClosePlanner.Descriptor
        let docs = [
            Doc(path: "/a/Day01.java", displayName: "Day01.java", isDirty: false),
            Doc(path: "/a/Day02.java", displayName: "Day02.java", isDirty: true),
            Doc(path: "/a/Day03.java", displayName: "Day03.java", isDirty: false),
        ]
        // Bare :bd closes the selected buffer; dirty refuses
        // without force (the pre-#613 shell wording).
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: nil, range: nil, name: nil, force: false,
                selectedIndex: 0, documents: docs),
            .close(["/a/Day01.java"]))
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: 2, range: nil, name: nil, force: false,
                selectedIndex: 0, documents: docs),
            .message("Buffer has unsaved changes (:bd!)."))
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: 2, range: nil, name: nil, force: true,
                selectedIndex: 0, documents: docs),
            .close(["/a/Day02.java"]))
        // Buffer numbers are 1-based tab positions (E94 past the end).
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: 9, range: nil, name: nil, force: true,
                selectedIndex: 0, documents: docs),
            .message("E94: No matching buffer for 9"))
        // Names match by display name; ranges close their span
        // but never the final remaining tab.
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: nil, range: nil, name: "Day03.java", force: false,
                selectedIndex: 0, documents: docs),
            .close(["/a/Day03.java"]))
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: nil, range: nil, name: "Nope.java", force: false,
                selectedIndex: 0, documents: docs),
            .message("E94: No matching buffer for Nope.java"))
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: nil,
                range: VimBufferRange(startLine: 1, endLine: 3),
                name: nil, force: true, selectedIndex: 0, documents: docs),
            .close(["/a/Day01.java", "/a/Day02.java"]))
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: nil, range: nil, name: nil, force: true,
                selectedIndex: nil, documents: [docs[0]]),
            .message("No current buffer."))
        XCTAssertEqual(
            VimBufferClosePlanner.resolve(
                buffer: 1, range: nil, name: nil, force: true,
                selectedIndex: 0, documents: [docs[0]]),
            .message("Cannot close the last buffer."))
    }
}

private extension VimRouteAction {
    var ignoreMessage: String? {
        if case .ignore(let message) = self { return message }
        return nil
    }
}
