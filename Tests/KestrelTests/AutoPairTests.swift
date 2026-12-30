import KestrelSyntax
import UIKit
import XCTest

@testable import Kestrel

/// Office-appliance Phase 1: auto-pair brackets and quotes. Covers the pure
/// `AutoPairPlanner` table, the Vim route-level consult, the plain and Vim
/// view insertion paths (with the Vim mirror checked explicitly), and the
/// persisted `autoPairBrackets` setting.
@MainActor
final class AutoPairTests: XCTestCase {
    private var previousAutoPairSetting = true
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        previousAutoPairSetting = EditorSettingsStore.shared.autoPairBrackets
        EditorSettingsStore.shared.autoPairBrackets = true
        suiteName = "KestrelTests.AutoPair.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        EditorSettingsStore.shared.autoPairBrackets = previousAutoPairSetting
        if let suiteName {
            defaults.removePersistentDomain(forName: suiteName)
        }
        try super.tearDownWithError()
    }

    // MARK: - Planner table

    private func config(_ path: String = "main.swift") -> LanguageEditConfig {
        editConfigForPath(path)!
    }

    private func context(
        selectionIsEmpty: Bool = true,
        caretOnly: Bool = true,
        before: Character? = nil,
        after: Character? = nil,
        composing: Bool = false,
        config: LanguageEditConfig? = nil
    ) -> AutoPairContext {
        AutoPairContext(
            selectionIsEmpty: selectionIsEmpty,
            caretOnly: caretOnly,
            characterBefore: before,
            characterAfter: after,
            isComposing: composing,
            config: config)
    }

    func testPairInsertForEachOpenCharacter() {
        let pairs: [(Character, Character)] = [
            ("(", ")"), ("[", "]"), ("{", "}"), ("\"", "\""), ("'", "'"),
        ]
        for (open, close) in pairs {
            XCTAssertEqual(
                AutoPairPlanner.planInsertion(
                    String(open), context: context(config: config())),
                .insertPair(open: open, close: close),
                "typing \(open)")
        }
        // The table is config-driven per path: Java and Gradle DSL scripts
        // share the same five pairs.
        for path in ["Main.java", "build.gradle", "build.gradle.kts"] {
            let table = config(path)
            for (open, close) in pairs {
                XCTAssertEqual(
                    AutoPairPlanner.planInsertion(
                        String(open), context: context(config: table)),
                    .insertPair(open: open, close: close),
                    "\(path) typing \(open)")
            }
        }
    }

    func testOvertypeForEachCloser() {
        for closer in [")", "]", "}", "\"", "'"] as [Character] {
            XCTAssertEqual(
                AutoPairPlanner.planInsertion(
                    String(closer),
                    context: context(after: closer, config: config())),
                .overtypeClose,
                "typing \(closer) before \(closer)")
        }
    }

    func testQuoteGuardBeforeAlphanumericInsertsSingleQuote() {
        for quote in ["\"", "'"] {
            for next in ["a", "Z", "1"] as [Character] {
                XCTAssertEqual(
                    AutoPairPlanner.planInsertion(
                        quote,
                        context: context(after: next, config: config())),
                    .plain,
                    "\(quote) before \(next)")
            }
            for next in [" ", "\n", ".", "("] as [Character] {
                XCTAssertEqual(
                    AutoPairPlanner.planInsertion(
                        quote,
                        context: context(after: next, config: config())),
                    .insertPair(open: Character(quote), close: Character(quote)),
                    "\(quote) before \(next)")
            }
            XCTAssertEqual(
                AutoPairPlanner.planInsertion(quote, context: context(config: config())),
                .insertPair(open: Character(quote), close: Character(quote)),
                "\(quote) at end of line")
        }
    }

    func testNoPairWhenNextCharacterIsNotTheSameCloser() {
        for closer in [")", "]", "}"] as [Character] {
            for next in [nil, "a", "[", "}"] as [Character?] where next != Optional(closer) {
                XCTAssertEqual(
                    AutoPairPlanner.planInsertion(
                        String(closer),
                        context: context(after: next, config: config())),
                    .plain,
                    "typing \(closer) before \(String(describing: next))")
            }
        }
        // An opening char still pairs even when a closer already follows.
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(
                "(", context: context(after: ")", config: config())),
            .insertPair(open: "(", close: ")"))
    }

    func testDeletePairOnEmptyPairs() {
        let pairs: [(Character, Character)] = [
            ("(", ")"), ("[", "]"), ("{", "}"), ("'", "'"), ("\"", "\""),
        ]
        for (open, close) in pairs {
            XCTAssertEqual(
                AutoPairPlanner.planBackspace(
                    context: context(before: open, after: close, config: config())),
                .deletePair,
                "backspace between \(open)\(close)")
        }
    }

    func testDeletePairNotOnNonEmptyPair() {
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "(", after: "x", config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "x", after: ")", config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "(", after: "]", config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: nil, after: ")", config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "(", after: nil, config: config())),
            .plain)
    }

    func testPlainWhenComposing() {
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(
                "(", context: context(composing: true, config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "(", after: ")", composing: true, config: config())),
            .plain)
    }

    func testPlainWhenSelectionIsNotEmptyOrNotCaretOnly() {
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(
                "(", context: context(selectionIsEmpty: false, config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(
                "(", context: context(caretOnly: false, config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(
                ")", context: context(selectionIsEmpty: false, after: ")", config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(
                    selectionIsEmpty: false, before: "(", after: ")", config: config())),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(caretOnly: false, before: "(", after: ")", config: config())),
            .plain)
    }

    func testPlainWhenTypedTextIsMultiScalar() {
        for text in ["", "ab", "()", "e\u{301}"] {
            XCTAssertEqual(
                AutoPairPlanner.planInsertion(text, context: context(config: config())),
                .plain,
                text.debugDescription)
        }
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(
                "e\u{301}", context: context(after: nil, config: config())),
            .plain,
            "a combining sequence is one Character but two scalars")
    }

    func testPlainWhenNoPairTable() {
        XCTAssertEqual(
            AutoPairPlanner.planInsertion("(", context: context(config: nil)),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planInsertion(")", context: context(after: ")", config: nil)),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "(", after: ")", config: nil)),
            .plain)
        XCTAssertNil(editConfigForPath("README.md"))
        XCTAssertNil(editConfigForPath(""))
    }

    func testRustConfigDropsSingleQuotePairing() {
        let rust = config("main.rs")
        XCTAssertEqual(
            AutoPairPlanner.planInsertion("'", context: context(config: rust)),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planInsertion("'", context: context(after: "'", config: rust)),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "'", after: "'", config: rust)),
            .plain)
        XCTAssertEqual(
            AutoPairPlanner.planInsertion("\"", context: context(config: rust)),
            .insertPair(open: "\"", close: "\""))
        XCTAssertEqual(
            AutoPairPlanner.planInsertion("\"", context: context(after: "\"", config: rust)),
            .overtypeClose)
        XCTAssertEqual(
            AutoPairPlanner.planBackspace(
                context: context(before: "\"", after: "\"", config: rust)),
            .deletePair)
        XCTAssertEqual(
            AutoPairPlanner.planInsertion("(", context: context(config: rust)),
            .insertPair(open: "(", close: ")"))
    }

    // MARK: - Vim route-level consult

    private func vimContext(
        mode: VimMode = .insert,
        config: LanguageEditConfig? = editConfigForPath("main.swift"),
        before: Character? = nil,
        after: Character? = nil,
        selectionIsEmpty: Bool = true,
        caretOnly: Bool = true,
        composing: Bool = false,
        pendingKeys: String = "",
        autoPairEnabled: Bool = true
    ) -> VimRouteContext {
        VimRouteContext(
            vimEnabled: true, mode: mode, hasMarkedText: composing, cmdline: nil,
            autoPair: autoPairEnabled
                ? AutoPairContext(
                    selectionIsEmpty: selectionIsEmpty,
                    caretOnly: caretOnly,
                    characterBefore: before,
                    characterAfter: after,
                    isComposing: composing,
                    config: config)
                : nil,
            pendingKeys: pendingKeys)
    }

    func testVimRouteInsertConsultsPlannerOnlyInInsertMode() {
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("(", context: vimContext()),
            .swiftEdit(.insertPair(open: "(", close: ")")))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("{", context: vimContext()),
            .swiftEdit(.insertPair(open: "{", close: "}")))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText(")", context: vimContext(after: ")")),
            .swiftEdit(.overtypeClose))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("'", context: vimContext(after: "a")),
            .feed([.char("'")]),
            "quote guard passes through to the engine")
        // Normal and Replace modes keep the engine's own semantics.
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("(", context: vimContext(mode: .normal)),
            .feed([.char("(")]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("(", context: vimContext(mode: .replace)),
            .feed([.char("(")]))
        // A pending mapping prefix (Insert `jj`) must reach the engine.
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("(", context: vimContext(pendingKeys: "j")),
            .feed([.char("(")]))
        // Setting off / unknown path: no consult.
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("(", context: vimContext(autoPairEnabled: false)),
            .feed([.char("(")]))
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("(", context: vimContext(config: nil)),
            .feed([.char("(")]))
        // Multi-character insertion never pairs.
        XCTAssertEqual(
            VimKeyPlanner.routeInsertText("()", context: vimContext()),
            .feed([.char("("), .char(")")]))
    }

    func testVimRouteDeleteBackwardConsultsPlannerOnlyInInsertMode() {
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(
                context: vimContext(before: "(", after: ")")),
            .swiftEdit(.deletePair))
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(
                context: vimContext(before: "(", after: "x")),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(
                context: vimContext(mode: .normal, before: "(", after: ")")),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(
                context: vimContext(before: "(", after: ")", pendingKeys: "j")),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(
                context: vimContext(before: "(", after: ")", autoPairEnabled: false)),
            .feed([.backspace]))
        XCTAssertEqual(
            VimKeyPlanner.routeDeleteBackward(
                context: vimContext(config: nil, before: "(", after: ")")),
            .feed([.backspace]))
    }

    // MARK: - Settings persistence

    func testAutoPairSettingDefaultsOnPersistsAndDecodesLegacyBlobs() throws {
        XCTAssertTrue(
            EditorSettings().autoPairBrackets,
            "auto-pair is on by default")
        let store = EditorSettingsStore(defaults: defaults)
        XCTAssertTrue(store.autoPairBrackets)
        store.autoPairBrackets = false
        let reloaded = EditorSettingsStore(defaults: defaults)
        XCTAssertFalse(reloaded.autoPairBrackets)
        XCTAssertFalse(reloaded.settings.autoPairBrackets)
        // Older blobs without the key adopt the on-by-default behaviour.
        let legacy = try JSONDecoder().decode(
            EditorSettings.self, from: Data(#"{"theme":"light","fontSize":19}"#.utf8))
        XCTAssertTrue(legacy.autoPairBrackets)
        let encoded = try JSONEncoder().encode(EditorSettings(autoPairBrackets: false))
        let decoded = try JSONDecoder().decode(EditorSettings.self, from: encoded)
        XCTAssertFalse(decoded.autoPairBrackets)
    }

    // MARK: - View integration helpers

    private func makeView(_ text: String = "", path: String = "/tmp/main.swift") -> MetalEditorView
    {
        let view = MetalEditorView(text: text)
        view.highlightFilename = path
        return view
    }

    private func makeVimView(
        _ text: String = "", path: String = "/tmp/main.swift"
    ) -> MetalEditorView {
        let view = makeView(text, path: path)
        view.vimEnabled = true
        return view
    }

    private func placeCaret(_ view: MetalEditorView, _ charIndex: Int) {
        let offset16 = view.utf16Offset(forCharIndex: charIndex)
        view.setSelectedTextRange(EditorTextRange(startOffset16: offset16, endOffset16: offset16))
    }

    private func selectRange(_ view: MetalEditorView, _ range: Range<Int>) {
        view.setSelectedTextRange(
            EditorTextRange(
                startOffset16: view.utf16Offset(forCharIndex: range.lowerBound),
                endOffset16: view.utf16Offset(forCharIndex: range.upperBound)))
    }

    // MARK: - Plain view integration

    func testViewTypingBraceInsertsPairWithCaretBetweenAndOneUndoStep() throws {
        let view = makeView()
        placeCaret(view, 0)
        view.insertText("{")
        XCTAssertEqual(view.text, "{}")
        XCTAssertEqual(view.caretCharIndex, 1)
        let document = try XCTUnwrap(view.document)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        try document.undo()
        XCTAssertEqual(view.text, "")
        XCTAssertFalse(document.canUndo, "pair insert undoes in one step")
    }

    func testViewTypingCloserOvertypesWithNoEditOrUndoEntry() throws {
        let view = makeView("()")
        placeCaret(view, 1)
        let document = try XCTUnwrap(view.document)
        let before = document.undoTree.transactionCount
        view.insertText(")")
        XCTAssertEqual(view.text, "()")
        XCTAssertEqual(view.caretCharIndex, 2)
        XCTAssertEqual(document.undoTree.transactionCount, before)
        XCTAssertFalse(document.canUndo, "overtype is not an edit")
    }

    func testViewBackspaceDeletesEmptyPairAsOneUndoStep() throws {
        let view = makeView("()")
        placeCaret(view, 1)
        view.deleteBackward()
        XCTAssertEqual(view.text, "")
        let document = try XCTUnwrap(view.document)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        try document.undo()
        XCTAssertEqual(view.text, "()")
        XCTAssertEqual(view.caretCharIndex, 1, "undo restores both chars and the caret between")
    }

    func testViewMultiCharAndPasteDoNotPair() {
        let view = makeView()
        view.insertText("((")
        XCTAssertEqual(view.text, "((")
        XCTAssertEqual(view.caretCharIndex, 2, "multi-char insertion stays one plain edit")

        let previousPasteboard = UIPasteboard.general.string
        defer { UIPasteboard.general.string = previousPasteboard }
        UIPasteboard.general.string = "()"
        let pasted = makeView()
        pasted.paste(nil)
        XCTAssertEqual(pasted.text, "()")
        XCTAssertEqual(pasted.caretCharIndex, 2, "paste lands after the inserted text")
    }

    func testViewSelectionAndEnterAndUnknownPathStayUnchanged() {
        let selectionView = makeView("abc")
        selectRange(selectionView, 1..<2)
        selectionView.insertText("(")
        XCTAssertEqual(selectionView.text, "a(c")
        XCTAssertEqual(selectionView.caretCharIndex, 2)

        let enterView = makeView("()")
        placeCaret(enterView, 1)
        enterView.insertText("\n")
        XCTAssertEqual(enterView.text, "(\n)")
        XCTAssertEqual(enterView.caretCharIndex, 2, "no triple-line expansion")

        let unknownPath = makeView("", path: "/tmp/README.md")
        unknownPath.insertText("(")
        XCTAssertEqual(unknownPath.text, "(")

        let untitled = MetalEditorView(text: "")
        untitled.insertText("{")
        XCTAssertEqual(untitled.text, "{")
    }

    func testViewSettingOffDisablesPairing() {
        EditorSettingsStore.shared.autoPairBrackets = false
        let view = makeView()
        view.insertText("{")
        XCTAssertEqual(view.text, "{")
        XCTAssertEqual(view.caretCharIndex, 1)
    }

    func testViewRustConfigDropsSingleQuotePairing() {
        let view = makeView("", path: "/tmp/main.rs")
        view.insertText("'")
        XCTAssertEqual(view.text, "'")
        XCTAssertEqual(view.caretCharIndex, 1)

        let backspaceView = makeView("''", path: "/tmp/main.rs")
        placeCaret(backspaceView, 1)
        backspaceView.deleteBackward()
        XCTAssertEqual(
            backspaceView.text, "'", "Rust drops ' pairing, so Backspace deletes one char")

        let doubleQuoteView = makeView("", path: "/tmp/main.rs")
        doubleQuoteView.insertText("\"")
        XCTAssertEqual(doubleQuoteView.text, "\"\"")
        XCTAssertEqual(doubleQuoteView.caretCharIndex, 1)
    }

    func testViewComposingBypassesPairing() {
        let view = makeView()
        placeCaret(view, 0)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(view.text, "に")
        view.insertText("(")
        XCTAssertEqual(view.text, "に(")
        XCTAssertEqual(view.caretCharIndex, 2)
    }

    // MARK: - Review pins (office-appliance P1 review, S4)

    func testViewTypingAfterPairInsertIsSeparateUndoStep() throws {
        let view = makeView()
        placeCaret(view, 0)
        view.insertText("{")
        XCTAssertEqual(view.text, "{}")
        XCTAssertEqual(view.caretCharIndex, 1)
        view.insertText("x")
        XCTAssertEqual(view.text, "{x}", "typed chars land between the pair")
        XCTAssertEqual(view.caretCharIndex, 2)
        let document = try XCTUnwrap(view.document)
        document.flushUndoGroup()
        try document.undo()
        XCTAssertEqual(view.text, "{}", "the char typed after a pair undoes alone")
        try document.undo()
        XCTAssertEqual(view.text, "", "the pair insert is its own earlier step")
    }

    func testViewMidBufferPairInsertKeepsTrailingText() throws {
        let view = makeView("ab")
        placeCaret(view, 1)
        view.insertText("(")
        XCTAssertEqual(view.text, "a()b")
        XCTAssertEqual(view.caretCharIndex, 2)
        let document = try XCTUnwrap(view.document)
        try document.undo()
        XCTAssertEqual(view.text, "ab")
    }

    func testViewOvertypeBeforeTrailingTextMovesCaretOnly() throws {
        let view = makeView("()x")
        placeCaret(view, 1)
        let document = try XCTUnwrap(view.document)
        let before = document.undoTree.transactionCount
        view.insertText(")")
        XCTAssertEqual(view.text, "()x")
        XCTAssertEqual(view.caretCharIndex, 2, "caret skips the existing closer, lands before x")
        XCTAssertEqual(document.undoTree.transactionCount, before)
    }

    func testViewRustQuoteOvertypeStaysPlain() {
        let view = makeView("''", path: "/tmp/main.rs")
        placeCaret(view, 1)
        view.insertText("'")
        XCTAssertEqual(view.text, "'''", "Rust has no ' pair: the quote inserts plainly, no pair and no overtype")
        XCTAssertEqual(view.caretCharIndex, 2)
    }

    // MARK: - Vim ON integration (mirror text + cursor checked)

    func testVimInsertPairLandsInDocumentAndMirrorWithOneUndoStep() throws {
        let view = makeVimView()
        _ = view.feedVimKey(.char("i"))
        XCTAssertEqual(view.vimController?.lastSnapshot?.mode, .insert)

        view.insertText("(")
        XCTAssertEqual(view.text, "()")
        XCTAssertEqual(view.caretCharIndex, 1)
        let snapshot = try XCTUnwrap(view.vimController?.lastSnapshot)
        XCTAssertEqual(snapshot.text, "()")
        XCTAssertEqual(snapshot.cursor, 1, "Vim mirror caret sits between the pair")
        XCTAssertEqual(snapshot.mode, .insert)
        let document = try XCTUnwrap(view.document)
        XCTAssertEqual(document.undoTree.transactionCount, 1)
        try document.undo()
        XCTAssertEqual(view.text, "")
        XCTAssertEqual(view.vimController?.lastSnapshot?.text, "")
    }

    func testVimInsertOvertypeMovesCaretWithoutEdit() throws {
        let view = makeVimView()
        _ = view.feedVimKey(.char("i"))
        view.insertText("(")
        XCTAssertEqual(view.text, "()")
        let document = try XCTUnwrap(view.document)
        let countAfterPair = document.undoTree.transactionCount

        view.insertText(")")
        XCTAssertEqual(view.text, "()")
        XCTAssertEqual(view.caretCharIndex, 2)
        let snapshot = try XCTUnwrap(view.vimController?.lastSnapshot)
        XCTAssertEqual(snapshot.text, "()")
        XCTAssertEqual(snapshot.cursor, 2)
        XCTAssertEqual(document.undoTree.transactionCount, countAfterPair)
    }

    func testVimInsertBackspaceDeletesEmptyPairAsOneUndoStep() throws {
        let view = makeVimView()
        _ = view.feedVimKey(.char("i"))
        view.insertText("(")
        XCTAssertEqual(view.text, "()")
        let document = try XCTUnwrap(view.document)
        let afterInsert = document.undoTree.transactionCount

        view.deleteBackward()
        XCTAssertEqual(view.text, "")
        XCTAssertEqual(view.caretCharIndex, 0)
        let deleted = try XCTUnwrap(view.vimController?.lastSnapshot)
        XCTAssertEqual(deleted.text, "")
        XCTAssertEqual(deleted.cursor, 0)
        XCTAssertEqual(document.undoTree.transactionCount, afterInsert + 1)

        try document.undo()
        XCTAssertEqual(view.text, "()")
        XCTAssertEqual(view.caretCharIndex, 1)
        let restored = try XCTUnwrap(view.vimController?.lastSnapshot)
        XCTAssertEqual(restored.text, "()")
        XCTAssertEqual(restored.cursor, 1)
    }

    func testVimInsertQuoteGuardAndMultiCharStayUnpaired() throws {
        let guarded = makeVimView("b")
        _ = guarded.feedVimKey(.char("i"))
        guarded.insertText("'")
        XCTAssertEqual(guarded.text, "'b")
        XCTAssertEqual(guarded.caretCharIndex, 1)
        let guardedSnapshot = try XCTUnwrap(guarded.vimController?.lastSnapshot)
        XCTAssertEqual(guardedSnapshot.text, "'b")
        XCTAssertEqual(guardedSnapshot.cursor, 1)

        let multi = makeVimView()
        _ = multi.feedVimKey(.char("i"))
        multi.insertText("((")
        XCTAssertEqual(multi.text, "((")
        XCTAssertEqual(multi.caretCharIndex, 2)
        let multiSnapshot = try XCTUnwrap(multi.vimController?.lastSnapshot)
        XCTAssertEqual(multiSnapshot.text, "((")
        XCTAssertEqual(multiSnapshot.cursor, 2)
    }

    func testVimNormalModeTypingOpenCharDoesNotPair() throws {
        let view = makeVimView()
        view.insertText("(")
        XCTAssertEqual(view.text, "")
        let snapshot = try XCTUnwrap(view.vimController?.lastSnapshot)
        XCTAssertEqual(snapshot.text, "")
        XCTAssertEqual(snapshot.mode, .normal)
    }
}
