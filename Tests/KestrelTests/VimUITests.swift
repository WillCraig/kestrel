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
        let open = ctx(cmdline: .ex("w"))
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveUp, modifiers: [], context: open),
            .historyPrevious)
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .moveDown, modifiers: [], context: open),
            .historyNext)
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .deleteWordBackward, modifiers: [], context: open),
            .ignore(message: nil))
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
            .historyPrevious)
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

    func testBridgeLoadIdeavimrcDiagnostics() {
        let bridge = VimBridge(text: "hello")
        let diagnostics = bridge.loadIdeavimrc("nmap <leader>x <Action>(NoSuchThing)\nset number")
        // Unknown actions/options surface as line-numbered
        // diagnostics; a clean file yields none on reload.
        XCTAssertTrue(diagnostics.allSatisfy { $0.line >= 1 })
        XCTAssertEqual(bridge.loadShippedIdeavimrc().isEmpty, true,
                       "Will's shipped defaults parse clean")
    }
}

private extension VimRouteAction {
    var ignoreMessage: String? {
        if case .ignore(let message) = self { return message }
        return nil
    }
}
