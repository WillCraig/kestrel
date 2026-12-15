import XCTest

@testable import Kestrel

/// Issue #37: the in-file find/replace engine and view model.
/// Expected values pin the core contract (`FindOptions` in
/// kestrel-core's find module, core PR #92) that the Swift mirror
/// implements until the C ABI exports the surface: non-overlapping
/// leftmost matches with exact Character ranges, whole-word
/// alphanumeric+`_` boundaries, line-anchor regexes, capture
/// expansion, and wrapping navigation. (XCUITests for the live
/// bar are deliberately not added tonight — unit coverage here
/// exercises the same logic paths the UI drives.)
final class FindReplaceTests: XCTestCase {

    // MARK: - Literal finding

    func testLiteralFindsAllWithExactRanges() throws {
        let matches = try FindReplaceEngine.findAll(
            query: "foo", options: FindOptions(), in: "foo bar foo")
        XCTAssertEqual(matches.map(\.range), [0..<3, 8..<11])
        XCTAssertEqual(matches.map(\.matchedText), ["foo", "foo"])
        XCTAssertEqual(matches.first?.line, 0)
        XCTAssertEqual(matches.first?.column, 0)
        XCTAssertEqual(matches.last?.column, 8)
    }

    func testCaseSensitivityToggle() throws {
        let text = "Foo FOO foo"
        let sensitive = try FindReplaceEngine.findAll(
            query: "foo", options: FindOptions(caseSensitive: true), in: text)
        XCTAssertEqual(sensitive.count, 1)
        let insensitive = try FindReplaceEngine.findAll(
            query: "foo", options: FindOptions(caseSensitive: false), in: text)
        XCTAssertEqual(insensitive.count, 3)
        XCTAssertEqual(insensitive.map(\.matchedText), ["Foo", "FOO", "foo"])
    }

    func testCaseInsensitiveUnicode() throws {
        let matches = try FindReplaceEngine.findAll(
            query: "éclair", options: FindOptions(caseSensitive: false),
            in: "Éclair éclair")
        XCTAssertEqual(matches.count, 2)
    }

    func testWholeWordBoundaries() throws {
        let text = "cat scatter cat _cat cat_"
        let whole = try FindReplaceEngine.findAll(
            query: "cat", options: FindOptions(caseSensitive: true, wholeWord: true), in: text)
        XCTAssertEqual(whole.map(\.range), [0..<3, 12..<15])
        let partial = try FindReplaceEngine.findAll(
            query: "cat", options: FindOptions(caseSensitive: true), in: text)
        XCTAssertEqual(partial.count, 5)
    }

    func testMultilineLiteralNeedleAndLineColumn() throws {
        let matches = try FindReplaceEngine.findAll(
            query: "b\nc", options: FindOptions(caseSensitive: true), in: "ab\ncd\nb\nc")
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches[0].range, 1..<4)
        XCTAssertEqual(matches[0].matchedText, "b\nc")
        XCTAssertEqual(matches[0].line, 0)
        XCTAssertEqual(matches[0].column, 1)
        XCTAssertEqual(matches[1].line, 2)
        XCTAssertEqual(matches[1].column, 0)
    }

    func testEmptyQueryMatchesNothing() throws {
        XCTAssertTrue(try FindReplaceEngine.findAll(
            query: "", options: FindOptions(), in: "abc").isEmpty)
        let replaced = try FindReplaceEngine.replaceAll(
            in: "abc", query: "", replacement: "x", options: FindOptions())
        XCTAssertEqual(replaced.text, "abc")
        XCTAssertEqual(replaced.count, 0)
    }

    func testNoOverlapLeftmost() throws {
        // "aa" in "aaaaa": three non-overlapping from the left,
        // one trailing "a" left over — never the overlapping ones.
        let matches = try FindReplaceEngine.findAll(
            query: "aa", options: FindOptions(caseSensitive: true), in: "aaaaa")
        XCTAssertEqual(matches.map(\.range), [0..<2, 2..<4])
    }

    // MARK: - Regex finding

    func testRegexBasicsAndAnchors() throws {
        let digits = try FindReplaceEngine.findAll(
            query: "\\d+", options: FindOptions(useRegex: true), in: "a12 b3")
        XCTAssertEqual(digits.map(\.matchedText), ["12", "3"])

        let anchored = try FindReplaceEngine.findAll(
            query: "^b", options: FindOptions(useRegex: true), in: "a\nb\nb")
        XCTAssertEqual(anchored.count, 2)
        XCTAssertEqual(anchored.map(\.line), [1, 2])
    }

    func testRegexCaseAndWholeWordFilters() throws {
        let text = "Solve solve solved"
        let insensitive = try FindReplaceEngine.findAll(
            query: "solve", options: FindOptions(caseSensitive: false, useRegex: true), in: text)
        XCTAssertEqual(insensitive.count, 3)
        let whole = try FindReplaceEngine.findAll(
            query: "solve", options: FindOptions(caseSensitive: false, wholeWord: true, useRegex: true), in: text)
        XCTAssertEqual(whole.count, 2)
    }

    func testZeroLengthRegexMatchesTerminateAndCover() throws {
        let matches = try FindReplaceEngine.findAll(
            query: "x*", options: FindOptions(useRegex: true), in: "abx")
        XCTAssertTrue(matches.contains { $0.matchedText == "x" && $0.range == 2..<3 })
        // Ranges ascend and stay in bounds (the engine must never
        // spin on an empty match).
        let lowers = matches.map(\.range.lowerBound)
        XCTAssertEqual(lowers, lowers.sorted())
        for match in matches {
            XCTAssertTrue(match.range.lowerBound >= 0 && match.range.upperBound <= 3)
        }
        let replaced = try FindReplaceEngine.replaceAll(
            in: "abx", query: "x*", replacement: "-", options: FindOptions(useRegex: true))
        XCTAssertEqual(replaced.count, matches.count)
        XCTAssertFalse(replaced.text.contains("x"), "the x match is replaced like any other")
    }

    func testInvalidRegexThrows() {
        XCTAssertThrowsError(try FindReplaceEngine.findAll(
            query: "[", options: FindOptions(useRegex: true), in: "abc")) { error in
            guard case FindError.invalidRegex = error else {
                return XCTFail("expected invalidRegex, got \(error)")
            }
        }
        XCTAssertThrowsError(try FindReplaceEngine.replaceAll(
            in: "abc", query: "(", replacement: "x", options: FindOptions(useRegex: true)))
        XCTAssertThrowsError(try FindReplaceEngine.validate(
            query: "[", options: FindOptions(useRegex: true)))
        // The same text is a perfectly good literal.
        XCTAssertNoThrow(try FindReplaceEngine.validate(
            query: "[", options: FindOptions(useRegex: false)))
    }

    // MARK: - Replacing

    func testReplaceAllLiteralVerbatim() throws {
        let result = try FindReplaceEngine.replaceAll(
            in: "foo foo", query: "foo", replacement: "bar $1 $$", options: FindOptions())
        XCTAssertEqual(result.text, "bar $1 $$ bar $1 $$")
        XCTAssertEqual(result.count, 2)
    }

    func testReplaceAllRegexCaptures() throws {
        let swapped = try FindReplaceEngine.replaceAll(
            in: "a@b c@d", query: "(\\w+)@(\\w+)", replacement: "$2@$1",
            options: FindOptions(useRegex: true))
        XCTAssertEqual(swapped.text, "b@a d@c")
        XCTAssertEqual(swapped.count, 2)

        let whole = try FindReplaceEngine.replaceAll(
            in: "x1y", query: "\\d", replacement: "<$0>", options: FindOptions(useRegex: true))
        XCTAssertEqual(whole.text, "x<1>y")

        let escapedDollar = try FindReplaceEngine.replaceAll(
            in: "a1b2", query: "\\d", replacement: "$$", options: FindOptions(useRegex: true))
        XCTAssertEqual(escapedDollar.text, "a$b$")

        let named = try FindReplaceEngine.replaceAll(
            in: "key=value", query: "(?<k>\\w+)=(?<v>\\w+)", replacement: "${v}=${k}",
            options: FindOptions(useRegex: true))
        XCTAssertEqual(named.text, "value=key")
    }

    func testExpandedReplacementForSingleMatch() throws {
        let text = "abc@def"
        let matches = try FindReplaceEngine.findAll(
            query: "(\\w+)@(\\w+)", options: FindOptions(useRegex: true), in: text)
        let expanded = try FindReplaceEngine.expandedReplacement(
            for: matches[0], in: text, query: "(\\w+)@(\\w+)",
            replacement: "$2/$1", options: FindOptions(useRegex: true))
        XCTAssertEqual(expanded, "def/abc")

        let literalMatch = FindMatch(range: 0..<3, matchedText: "abc", line: 0, column: 0)
        let verbatim = try FindReplaceEngine.expandedReplacement(
            for: literalMatch, in: text, query: "abc", replacement: "$1",
            options: FindOptions())
        XCTAssertEqual(verbatim, "$1", "literal mode inserts the replacement verbatim")
    }

    // MARK: - Navigation indices

    private func threeMatches() throws -> [FindMatch] {
        try FindReplaceEngine.findAll(
            query: "a", options: FindOptions(caseSensitive: true), in: "a a a")
    }

    func testContainingOrAfter() throws {
        let matches = try threeMatches()
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(containingOrAfter: 0, in: matches), 0)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(containingOrAfter: 1, in: matches), 0,
                       "caret at a match's end still belongs to it (the just-revealed state)")
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(containingOrAfter: 2, in: matches), 1)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(containingOrAfter: 3, in: matches), 1)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(containingOrAfter: 4, in: matches), 2)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(containingOrAfter: 99, in: matches), 0,
                       "past the end wraps to the first match")
        XCTAssertNil(FindReplaceEngine.indexOfMatch(containingOrAfter: 0, in: []))
    }

    func testAfterBeforeWrap() throws {
        let matches = try threeMatches()
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(after: nil, in: matches), 0)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(after: 0, in: matches), 1)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(after: 2, in: matches), 0)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(before: nil, in: matches), 2)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(before: 2, in: matches), 1)
        XCTAssertEqual(FindReplaceEngine.indexOfMatch(before: 0, in: matches), 2)
        XCTAssertNil(FindReplaceEngine.indexOfMatch(after: 0, in: []))
        XCTAssertNil(FindReplaceEngine.indexOfMatch(before: 0, in: []))
    }

    // MARK: - View model

    @MainActor
    func testViewModelRefreshNextPreviousAndStatus() {
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = FindOptions(caseSensitive: true)
        model.refresh(text: "a a a", caretCharIndex: 0)
        XCTAssertEqual(model.matches.count, 3)
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertEqual(model.statusText, "1 of 3")

        XCTAssertEqual(model.next()?.range, 2..<3)
        XCTAssertEqual(model.statusText, "2 of 3")
        XCTAssertEqual(model.next()?.range, 4..<5)
        XCTAssertEqual(model.next()?.range, 0..<1, "next wraps to the first match")
        XCTAssertEqual(model.previous()?.range, 4..<5, "previous wraps to the last match")
    }

    @MainActor
    func testViewModelEmptyAndInvalidStates() {
        let model = FindReplaceViewModel()
        model.refresh(text: "abc", caretCharIndex: 0)
        XCTAssertEqual(model.statusText, "", "blank field shows no status")
        XCTAssertNil(model.next())

        model.query = "z"
        model.refresh(text: "abc", caretCharIndex: 0)
        XCTAssertEqual(model.statusText, "No results")
        XCTAssertNil(model.currentMatch)

        model.query = "["
        model.options = FindOptions(useRegex: true)
        model.refresh(text: "abc", caretCharIndex: 0)
        XCTAssertEqual(model.errorMessage, "Invalid regular expression")
        XCTAssertEqual(model.statusText, "Invalid regular expression")
        XCTAssertTrue(model.matches.isEmpty)
    }

    @MainActor
    func testViewModelReplacementEdits() {
        let model = FindReplaceViewModel()
        model.query = "foo"
        model.options = FindOptions(caseSensitive: true)
        model.replacement = "bar"
        model.refresh(text: "foo foo", caretCharIndex: 0)
        let edit = model.replacementEdit(in: "foo foo")
        XCTAssertEqual(edit?.range, 0..<3)
        XCTAssertEqual(edit?.insertion, "bar")

        let all = model.replaceAllResult(in: "foo foo")
        XCTAssertEqual(all?.text, "bar bar")
        XCTAssertEqual(all?.count, 2)

        // Stale range (text shrank since refresh) refuses.
        model.refresh(text: "foo foo foo", caretCharIndex: 8)
        XCTAssertEqual(model.currentIndex, 2)
        XCTAssertNil(model.replacementEdit(in: "fo"))
    }

    /// Spins the main run loop (which services `DispatchQueue.main`)
    /// until `condition` holds or the deadline passes.
    @MainActor
    private func spinUntil(_ condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    @MainActor
    func testViewModelDebouncedRefreshCoalescesToLatestText() {
        // Wave-2C S3: per-keystroke document edits debounce into
        // one trailing search over the latest text.
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = FindOptions(caseSensitive: true)
        model.debounceInterval = 0.05
        model.scheduleRefresh(text: "a a", caretCharIndex: 0)
        XCTAssertTrue(model.matches.isEmpty, "nothing runs synchronously")
        model.scheduleRefresh(text: "a a a a", caretCharIndex: 0)
        spinUntil { model.matches.count == 4 }
        XCTAssertEqual(model.matches.map(\.range),
                       [0..<1, 2..<3, 4..<5, 6..<7],
                       "the latest scheduled text wins")
        XCTAssertEqual(model.currentIndex, 0)
    }

    @MainActor
    func testViewModelDebouncedRefreshCancelAndSyncSupersede() {
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = FindOptions(caseSensitive: true)
        model.debounceInterval = 0.05

        model.scheduleRefresh(text: "a a a", caretCharIndex: 0)
        model.cancelPendingRefresh()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(model.matches.isEmpty, "cancelled refresh never lands")

        model.scheduleRefresh(text: "a a a", caretCharIndex: 0)
        model.refresh(text: "a", caretCharIndex: 0)
        XCTAssertEqual(model.matches.count, 1, "synchronous refresh applies now")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.matches.count, 1,
                       "the superseded pending refresh must not overwrite")
    }

    @MainActor
    func testViewModelOversizedDocumentSkipsSearch() {
        // Wave-2C S3: find caps at the highlight cap; beyond it the
        // bar reports the cap instead of scanning (or matching).
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = FindOptions(caseSensitive: true)
        let huge = String(repeating: "a", count: FindReplaceViewModel.maximumFindBytes + 1)
        XCTAssertGreaterThan(huge.utf8.count, FindReplaceViewModel.maximumFindBytes)
        XCTAssertEqual(FindReplaceViewModel.maximumFindBytes,
                       SyntaxHighlighter.maximumHighlightBytes,
                       "find cap matches the highlight cap")
        model.refresh(text: huge, caretCharIndex: 0)
        XCTAssertTrue(model.matches.isEmpty)
        XCTAssertNil(model.currentIndex)
        XCTAssertEqual(model.errorMessage, FindReplaceViewModel.documentTooLargeMessage)
        XCTAssertEqual(model.statusText, FindReplaceViewModel.documentTooLargeMessage)

        // A small document still searches afterwards (no sticky state).
        model.refresh(text: "a a", caretCharIndex: 0)
        XCTAssertEqual(model.matches.count, 2)
        XCTAssertNil(model.errorMessage)
    }

    @MainActor
    func testViewModelHighlightCap() {
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = FindOptions(caseSensitive: true)
        let text = String(repeating: "a ", count: 3_000)
        model.refresh(text: text, caretCharIndex: 0)
        XCTAssertEqual(model.matches.count, 3_000)
        XCTAssertEqual(model.highlightRanges.count, FindReplaceViewModel.maxHighlightRanges)
    }

    // MARK: - Core find engine (core #530, live core, issue #54)

    func testCoreFindAllLiteralCaseAndWholeWord() throws {
        let text = "Foo foo FOO food"
        let sensitive = try CoreFindEngine.findAll(
            query: "foo", options: FindOptions(caseSensitive: true), in: text)
        XCTAssertEqual(sensitive.map(\.range), [4..<7, 12..<15],
                       "the foo inside food matches case-sensitively")
        let insensitive = try CoreFindEngine.findAll(
            query: "foo", options: FindOptions(caseSensitive: false), in: text)
        XCTAssertEqual(insensitive.map(\.range), [0..<3, 4..<7, 8..<11, 12..<15])
        let whole = try CoreFindEngine.findAll(
            query: "foo",
            options: FindOptions(caseSensitive: false, wholeWord: true),
            in: text)
        XCTAssertEqual(whole.map(\.range), [0..<3, 4..<7, 8..<11],
                       "the foo inside food is not a whole-word match")
    }

    func testCoreFindAllLinesColumnsAndRegex() throws {
        let text = "ab\ncd ab\nab"
        let matches = try CoreFindEngine.findAll(
            query: "ab", options: FindOptions(caseSensitive: true), in: text)
        XCTAssertEqual(matches.map(\.range), [0..<2, 6..<8, 9..<11])
        XCTAssertEqual(matches.map(\.line), [0, 1, 2])
        XCTAssertEqual(matches.map(\.column), [0, 3, 0])
        XCTAssertEqual(matches.map(\.matchedText), ["ab", "ab", "ab"])

        let regex = try CoreFindEngine.findAll(
            query: "a.",
            options: FindOptions(caseSensitive: true, useRegex: true),
            in: text)
        XCTAssertEqual(regex.map(\.range), [0..<2, 6..<8, 9..<11])
    }

    func testCoreFindAllReusedHandleAcrossEditsMatchesMirror() throws {
        // Wave-2C S3: `findAll` reuses/incrementally syncs its
        // cached shadow editor across calls; results must match
        // the Swift mirror on every text version, including after
        // insertions and deletions synced by diff.
        let options = FindOptions(caseSensitive: true)
        for text in ["foo foo", "xfoo foo", "foo", "foo bar foo foo", ""] {
            let core = try CoreFindEngine.findAll(query: "foo", options: options, in: text)
            let mirror = try FindReplaceEngine.findAll(query: "foo", options: options, in: text)
            XCTAssertEqual(core.map(\.range), mirror.map(\.range), "text: \(text)")
            XCTAssertEqual(core.map(\.matchedText), mirror.map(\.matchedText), "text: \(text)")
        }
        // Repeat the first text: cache hit across the sequence.
        let again = try CoreFindEngine.findAll(query: "foo", options: options, in: "foo foo")
        XCTAssertEqual(again.map(\.range), [0..<3, 4..<7])
    }

    func testCoreFindZeroLengthRegexMatchesTerminate() throws {
        // `x*` matches empty at every position; enumeration must
        // advance past each empty match instead of looping.
        let matches = try CoreFindEngine.findAll(
            query: "x*",
            options: FindOptions(caseSensitive: true, useRegex: true),
            in: "ab")
        XCTAssertEqual(matches.map(\.range), [0..<0, 1..<1, 2..<2])
    }

    func testCoreFindInvalidRegexThrowsInvalidPattern() {
        XCTAssertThrowsError(
            try CoreFindEngine.findAll(
                query: "[",
                options: FindOptions(useRegex: true), in: "abc")
        ) { error in
            XCTAssertEqual(error as? CoreFindError, .invalidPattern)
        }
    }

    func testCoreReplaceAllCaptureExpansionAndNoMatch() throws {
        let literal = try CoreFindEngine.replaceAll(
            in: "foo foo", query: "foo", replacement: "bar",
            options: FindOptions(caseSensitive: true))
        XCTAssertEqual(literal.text, "bar bar")
        XCTAssertEqual(literal.count, 2)

        let none = try CoreFindEngine.replaceAll(
            in: "foo", query: "z", replacement: "bar",
            options: FindOptions(caseSensitive: true))
        XCTAssertEqual(none.text, "foo")
        XCTAssertEqual(none.count, 0)

        let swapped = try CoreFindEngine.replaceAll(
            in: "a1 b2", query: "([a-z])([0-9])", replacement: "$2$1",
            options: FindOptions(useRegex: true))
        XCTAssertEqual(swapped.text, "1a 2b")
        XCTAssertEqual(swapped.count, 2)
    }

    func testCoreReplacementEditDiffsToSingleEdit() throws {
        let match = FindMatch(
            range: 4..<7, matchedText: "foo", line: 0, column: 4)
        let edit = try CoreFindEngine.replacementEdit(
            for: match, in: "foo foo", query: "foo", replacement: "barbar",
            options: FindOptions(caseSensitive: true))
        XCTAssertEqual(edit?.range, 4..<7)
        XCTAssertEqual(edit?.insertion, "barbar")
    }

    func testCoreBridgeFindCountAndStepping() {
        let handle = KestrelEditorHandle(text: "a a a")
        let options = FindOptions(caseSensitive: true)
        XCTAssertEqual(
            handle.findCount(pattern: "a", options: options), 3)
        XCTAssertTrue(handle.setSelectionUTF16(0..<0))
        XCTAssertEqual(
            handle.findNext(pattern: "a", options: options, wrap: false),
            .match(utf16Range: 0..<1))
        XCTAssertEqual(
            handle.findNext(pattern: "a", options: options, wrap: false),
            .match(utf16Range: 2..<3))
        XCTAssertEqual(
            handle.findNext(pattern: "a", options: options, wrap: false),
            .match(utf16Range: 4..<5))
        XCTAssertEqual(
            handle.findNext(pattern: "a", options: options, wrap: false),
            .noMatch)
        XCTAssertEqual(
            handle.findNext(pattern: "a", options: options, wrap: true),
            .match(utf16Range: 0..<1), "wrap restarts from the top")
        XCTAssertEqual(
            handle.findPrev(pattern: "a", options: options, wrap: false),
            .noMatch, "already at the first match")
        XCTAssertTrue(handle.setSelectionUTF16(5..<5))
        XCTAssertEqual(
            handle.findPrev(pattern: "a", options: options, wrap: false),
            .match(utf16Range: 4..<5))
        XCTAssertEqual(
            handle.findNext(
                pattern: "[", options: FindOptions(useRegex: true),
                wrap: false),
            .invalidPattern)
    }

    // MARK: - Keymap

    func testFindKeyBindingsExistAndAreUnique() {
        let byAction = Dictionary(
            EditorKeyCommands.all.map { ($0.action, $0) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(byAction[.find]?.keystroke, EditorKeystroke(coreString: "cmd-f"))
        XCTAssertEqual(byAction[.findNext]?.keystroke, EditorKeystroke(coreString: "cmd-g"))
        XCTAssertEqual(byAction[.findPrevious]?.keystroke, EditorKeystroke(coreString: "cmd-shift-g"))
        XCTAssertEqual(byAction[.projectSearch]?.keystroke, EditorKeystroke(coreString: "cmd-shift-f"))
        // The duplicate-signature guard in EditorTextInputTests
        // covers cmd-f/cmd-g against the whole table; here just
        // pin that no find chord collides with diagnostics (⌃G).
        XCTAssertEqual(byAction[.nextDiagnostic]?.keystroke, EditorKeystroke(coreString: "ctrl-g"))
    }

    @MainActor
    func testMetalViewForwardsFindKeyCommands() {
        let view = MetalEditorView(text: "ab")
        var received: [EditorKeyAction] = []
        view.onFindKeyCommand = { received.append($0) }
        let commands = EditorKeyCommands.makeUIKeyCommands(actionSelector: #selector(
            MetalEditorView.handleEditorKeyCommand(_:)))
        for (keystroke, action) in [("cmd-f", EditorKeyAction.find),
                                     ("cmd-g", EditorKeyAction.findNext),
                                     ("cmd-shift-g", EditorKeyAction.findPrevious),
                                     ("cmd-shift-f", EditorKeyAction.projectSearch)] {
            guard let binding = EditorKeyCommands.all.first(where: { $0.action == action }),
                  let command = commands.first(where: {
                      $0.input == binding.keystroke.uiInput
                          && $0.modifierFlags == binding.keystroke.modifiers.uiKeyModifierFlags
                  })
            else {
                XCTFail("no command for \(keystroke)")
                continue
            }
            _ = keystroke
            view.handleEditorKeyCommand(command)
        }
        XCTAssertEqual(received, [.find, .findNext, .findPrevious, .projectSearch])
    }

    // MARK: - Editor integration (highlights, reveal, replace)

    func testFindHighlightsPaintThroughFrameBuilder() {
        let view = MetalEditorView(text: "foo bar foo")
        view.findHighlightRanges = [0..<3, 8..<11]
        let frame = view.builder.build(
            text: view.text, viewportSize: CGSize(width: 400, height: 200),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            additionalSelectionRanges: view.findHighlightRanges,
            font: MetalEditorView.ctFont(from: MetalEditorView.makeEditorFont()))
        let selectionColor = EditorFrameBuilder.Theme.kestrelNight.selection
        let selectionRects = frame.primitives.filter {
            if case .rect(x: _, y: _, w: _, h: _, rgba: let rgba) = $0 { return rgba == selectionColor }
            return false
        }
        XCTAssertEqual(selectionRects.count, 2, "one highlight rect per match on its line")
    }

    func testRevealSelectsMatchAndReplaceIsOneUndoStep() {
        let view = MetalEditorView(text: "foo bar foo")
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 400)
        // A windowed view gets a real undo manager (a standalone
        // view's is nil — see TouchSelectionTests), which the
        // one-undo-step assertions below need.
        let window = UIWindow(frame: view.frame)
        window.addSubview(view)
        window.makeKeyAndVisible()
        // Reveal with a selection selects the match range.
        view.reveal(line: 1, column: 9, selectionRange: 8..<11)
        XCTAssertEqual(view.selectedRange, 8..<11)
        XCTAssertEqual(view.caretCharIndex, 11)

        // Replace-current through the find-replace path.
        view.applyFindReplace(EditorFindReplaceRequest(range: 8..<11, insertion: "baz"))
        XCTAssertEqual(view.text, "foo bar baz")
        XCTAssertEqual(view.caretCharIndex, 11)

        // One undo returns the whole replacement.
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "foo bar foo")
        view.undoManager?.redo()
        XCTAssertEqual(view.text, "foo bar baz")

        // Replace-all as a whole-document token edit: one undo.
        view.applyFindReplace(EditorFindReplaceRequest(
            range: 0..<view.text.count, insertion: "qux qux qux"))
        XCTAssertEqual(view.text, "qux qux qux")
        view.undoManager?.undo()
        XCTAssertEqual(view.text, "foo bar baz")
    }
}
