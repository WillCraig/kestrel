import UIKit
import XCTest

@testable import Kestrel

/// Issue #4: UITextInput UTF-16 positions, IME marked text, hardware
/// keyboard commands and code input traits. (XCUITests for the live
/// keyboard are deliberately not added tonight — unit coverage here
/// exercises the same logic paths the system calls into.)
final class EditorTextInputTests: XCTestCase {
    // MARK: - UTF16OffsetMap

    func testUTF16MapASCII() {
        let map = UTF16OffsetMap("abc")
        XCTAssertEqual(map.characterCount, 3)
        XCTAssertEqual(map.utf16Count, 3)
        XCTAssertEqual(map.utf16Offset(forCharIndex: 2), 2)
        XCTAssertEqual(map.charIndex(forUTF16Offset: 3), 3)
    }

    func testUTF16MapEmojiSurrogatePair() {
        // "a😀b": 😀 is one Character spanning UTF-16 units 1..<3.
        let map = UTF16OffsetMap("a😀b")
        XCTAssertEqual(map.characterCount, 3)
        XCTAssertEqual(map.utf16Count, 4)
        XCTAssertEqual(map.utf16Offset(forCharIndex: 1), 1)
        XCTAssertEqual(map.utf16Offset(forCharIndex: 2), 3)
        XCTAssertEqual(map.charIndex(forUTF16Offset: 2), 1, "mid-surrogate offset snaps to the emoji")
        XCTAssertEqual(map.snappedUTF16Offset(2), 1)
        XCTAssertEqual(map.snappedUTF16Offset(3), 3)
        XCTAssertEqual(map.charRange(forUTF16Range: 1..<3), 1..<2)
    }

    func testUTF16MapFlagAndCombiningMarks() {
        // 🇺🇸 is one grapheme made of two regional indicator scalars
        // (4 UTF-16 units); e + combining acute is one grapheme (2).
        let flag = UTF16OffsetMap("x🇺🇸y")
        XCTAssertEqual(flag.characterCount, 3)
        XCTAssertEqual(flag.utf16Offset(forCharIndex: 2), 5)
        XCTAssertEqual(flag.charIndex(forUTF16Offset: 3), 1)

        let combining = UTF16OffsetMap("e\u{301}!")
        XCTAssertEqual(combining.characterCount, 2)
        XCTAssertEqual(combining.utf16Offset(forCharIndex: 1), 2)
        XCTAssertEqual(combining.charIndex(forUTF16Offset: 1), 0)
    }

    func testUTF16MapClampsOutOfBounds() {
        let map = UTF16OffsetMap("ab")
        XCTAssertEqual(map.utf16Offset(forCharIndex: -1), 0)
        XCTAssertEqual(map.utf16Offset(forCharIndex: 99), 2)
        XCTAssertEqual(map.charIndex(forUTF16Offset: -5), 0)
        XCTAssertEqual(map.charIndex(forUTF16Offset: 99), 2)
    }

    // MARK: - MarkedTextState (pure composition machine)

    func testMarkedUpdateReplacesPreviousSpan() {
        var state = MarkedTextState(charRange: 2..<3, replacedText: "", selectedRange16: NSRange())
        let plan = state.update(to: "にほ", selectedRange16: NSRange(location: 2, length: 0))
        XCTAssertEqual(plan.editRange, 2..<3, "second composition step replaces the first, not appends")
        XCTAssertEqual(state.charRange, 2..<4)
        XCTAssertEqual(plan.caretCharIndex, 4)
        XCTAssertNil(plan.anchorCharIndex)
    }

    func testMarkedUpdateClampsStaleSelection() {
        var state = MarkedTextState(charRange: 0..<1, replacedText: "", selectedRange16: NSRange())
        let plan = state.update(to: "ab", selectedRange16: NSRange(location: 99, length: 5))
        XCTAssertEqual(plan.caretCharIndex, 2)
        XCTAssertEqual(state.selectedRange16, NSRange(location: 2, length: 0))
    }

    func testMarkedCancelRestoresReplacedText() {
        let state = MarkedTextState(
            charRange: 6..<11, replacedText: "world", selectedRange16: NSRange())
        XCTAssertEqual(state.cancellationEdit.range, 6..<11)
        XCTAssertEqual(state.cancellationEdit.insertion, "world")
    }

    func testMarkedPreCompositionDocumentReconstruction() {
        // "hello わーるど" with the composition having replaced "world".
        let state = MarkedTextState(
            charRange: 6..<10, replacedText: "world", selectedRange16: NSRange())
        let before = state.preCompositionDocument(in: "hello わーるど!")
        XCTAssertEqual(before.text, "hello world!")
        XCTAssertEqual(before.caretCharIndex, 6)
        XCTAssertEqual(before.anchorCharIndex, 11)
    }

    // MARK: - Keymap table

    func testKeystrokeParserMirrorsCoreGrammar() {
        let redo = EditorKeystroke(coreString: "cmd-shift-z")
        XCTAssertNotNil(redo)
        XCTAssertEqual(redo?.key, "z")
        XCTAssertEqual(redo?.modifiers, [.command, .shift])
        XCTAssertEqual(redo?.uiInput, "Z", "shifted letter input arrives uppercase")

        XCTAssertEqual(EditorKeystroke(coreString: "opt-left")?.modifiers, [.alternate])
        XCTAssertEqual(EditorKeystroke(coreString: "pageup")?.key, "pageup")
        XCTAssertNil(EditorKeystroke(coreString: "hyper-p"))
        XCTAssertNil(EditorKeystroke(coreString: "cmd-"))
        XCTAssertNil(EditorKeystroke(coreString: ""))
    }

    func testKeymapTableIsCompleteAndUnambiguous() {
        XCTAssertEqual(EditorKeyCommands.all.count, EditorKeyCommands.rawCount,
                       "a raw binding that fails to parse silently drops a shortcut")

        var seen = Set<String>()
        for binding in EditorKeyCommands.all {
            let signature = "\(binding.keystroke.modifiers.rawValue)|\(binding.keystroke.uiInput)"
            XCTAssertTrue(seen.insert(signature).inserted, "duplicate binding for \(signature)")
            if binding.keystroke.modifiers.contains(.command) {
                XCTAssertTrue(binding.isDiscoverable, "\(binding.title) must be discoverable")
            }
        }

        let actions = Set(EditorKeyCommands.all.map(\.action))
        for required in [EditorKeyAction.undo, .redo, .cut, .copy, .paste, .selectAll,
                         .moveWordLeft, .moveWordRight, .deleteWordBackward,
                         .deleteToLineStart, .movePageDown] {
            XCTAssertTrue(actions.contains(required), "missing bindings for \(required.rawValue)")
        }
    }

    func testKeymapCommandsRoundTripThroughBindingLookup() {
        let commands = EditorKeyCommands.makeUIKeyCommands(actionSelector: #selector(
            MetalEditorView.handleEditorKeyCommand(_:)))
        XCTAssertEqual(commands.count, EditorKeyCommands.all.count)
        for command in commands {
            XCTAssertNotNil(EditorKeyCommands.binding(for: command),
                            "command \(command.title) must resolve back to a binding")
        }
        XCTAssertTrue(commands.contains { command in
            command.input == "z"
                && command.modifierFlags.contains(.command)
                && command.discoverabilityTitle == "Undo"
        })
    }

    /// Issue #85: ⌘J toggles the run panel from the editor keymap
    /// (a toolbar-menu shortcut does not fire while the Metal
    /// view is first responder), and Vim falls through on it.
    func testCmdJToggleRunPanelBindingAndVimFallthrough() {
        let command = UIKeyCommand(
            title: "", image: nil, action: #selector(UIView.resignFirstResponder),
            input: "j", modifierFlags: .command, propertyList: nil,
            alternates: [], discoverabilityTitle: nil, attributes: [], state: .off)
        XCTAssertEqual(EditorKeyCommands.binding(for: command)?.action, .toggleRunPanel)
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .toggleRunPanel, modifiers: [.command],
                context: VimRouteContext(
                    vimEnabled: true, mode: .normal, hasMarkedText: false, cmdline: nil)),
            .fallThrough)
    }

    /// Issue #192: ⌘` (the core keymap's Toggle Terminal binding) and
    /// its ⌘\ alias both resolve to `.toggleTerminal` from the editor
    /// keymap, and Vim falls through so the host toggles the pane.
    func testCmdBacktickAndBackslashToggleTerminalBindings() {
        for input in ["`", "\\"] {
            let command = UIKeyCommand(
                title: "", image: nil, action: #selector(UIView.resignFirstResponder),
                input: input, modifierFlags: .command, propertyList: nil,
                alternates: [], discoverabilityTitle: nil, attributes: [], state: .off)
            XCTAssertEqual(
                EditorKeyCommands.binding(for: command)?.action, .toggleTerminal,
                "input \(input)")
        }
        XCTAssertEqual(
            VimKeyPlanner.routeKeyBinding(
                action: .toggleTerminal, modifiers: [.command],
                context: VimRouteContext(
                    vimEnabled: true, mode: .normal, hasMarkedText: false, cmdline: nil)),
            .fallThrough)
    }

    // MARK: - View: traits, marked text, positions, dispatch

    func testViewTraitsDisableProseFeaturesForCode() {
        let view = MetalEditorView(text: "")
        XCTAssertEqual(view.autocorrectionType, .no)
        XCTAssertEqual(view.spellCheckingType, .no)
        XCTAssertEqual(view.smartQuotesType, .no)
        XCTAssertEqual(view.smartDashesType, .no)
        XCTAssertEqual(view.smartInsertDeleteType, .no)
        XCTAssertEqual(view.autocapitalizationType, .none)
        XCTAssertNil(view.textContentType)
    }

    func testViewMarkedTextUpdatesReplaceInsteadOfAppend() {
        let view = MetalEditorView(text: "ab")
        placeCaret(in: view, charIndex: 2)

        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(view.text, "abに")
        let marked = view.markedTextRange as? EditorTextRange
        XCTAssertEqual(marked?.startOffset16 ?? -1, 2)
        XCTAssertEqual(marked?.endOffset16 ?? -1, 3)

        view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(view.text, "abにほ", "composition update must replace the marked span")

        view.unmarkText()
        XCTAssertEqual(view.text, "abにほ")
        XCTAssertNil(view.markedTextRange)
        XCTAssertEqual(view.caretCharIndex, 4)
    }

    func testViewMarkedCancelRestoresReplacedSelection() {
        let view = MetalEditorView(text: "hello world")
        selectCharRange(in: view, range: 6..<11)

        view.setMarkedText("わーるど", selectedRange: NSRange(location: 4, length: 0))
        XCTAssertEqual(view.text, "hello わーるど")

        view.setMarkedText(nil, selectedRange: NSRange())
        XCTAssertEqual(view.text, "hello world", "cancel restores the replaced selection")
        XCTAssertNil(view.markedTextRange)
    }

    func testViewInsertTextDuringCompositionCommitsFirst() {
        let view = MetalEditorView(text: "ab")
        placeCaret(in: view, charIndex: 2)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))

        // Dictation arrives as plain insertion; it must land after
        // the committed composition, not inside the marked span.
        view.insertText("!")
        XCTAssertEqual(view.text, "abに!")
        XCTAssertNil(view.markedTextRange)
    }

    func testViewPositionsSnapOffSurrogateBoundaries() {
        let view = MetalEditorView(text: "a😀b")
        let position = view.position(from: view.beginningOfDocument, offset: 2)
        let offset16 = (position as? EditorTextPosition)?.offset16
        XCTAssertEqual(offset16, 1, "offset 2 is mid-emoji and must snap to its start")
    }

    func testViewStoresInputDelegateAndForwardsChanges() {
        let spy = InputDelegateSpy()
        let view = MetalEditorView(text: "ab")
        view.inputDelegate = spy
        XCTAssertTrue(view.inputDelegate === spy)

        view.insertText("x")
        XCTAssertGreaterThanOrEqual(spy.textChangeCount, 1)
    }

    func testViewKeyCommandsIncludeDiscoverableUndo() {
        let view = MetalEditorView(text: "ab")
        let commands = view.keyCommands ?? []
        XCTAssertTrue(commands.contains { command in
            command.input == "z"
                && command.modifierFlags == .command
                && command.discoverabilityTitle == "Undo"
        })
    }

    func testViewDispatchDeletesWordBackward() {
        let view = MetalEditorView(text: "hello world")
        placeCaret(in: view, charIndex: 11)
        dispatch(view, keystroke: "alt-backspace")
        XCTAssertEqual(view.text, "hello ")
    }

    func testViewPositionDownWithTabsUsesDisplayColumn() throws {
        let view = MetalEditorView(text: "\tfoo\nabcde")
        placeCaret(in: view, charIndex: 4)
        let start = EditorTextPosition(offset16: 4)
        let down = try XCTUnwrap(
            view.position(from: start, in: .down, offset: 1) as? EditorTextPosition)
        XCTAssertEqual(
            view.charIndex(forUTF16Offset: down.offset16), 10,
            "down from tab-expanded column 7 lands at the end of abcde")
    }

    func testViewDispatchPagesDownByViewport() {
        let text = (0..<31).map { "line\($0)" }.joined(separator: "\n")
        let view = MetalEditorView(text: text)
        placeCaret(in: view, charIndex: 0)
        dispatch(view, keystroke: "pagedown")
        let (line, _) = view.builder.lineAndCharacterColumn(
            forCharIndex: view.caretCharIndex, in: view.text)
        XCTAssertEqual(line, 20, "unlaid-out view falls back to a 20-line page")
    }

    // MARK: - Helpers

    private func placeCaret(in view: MetalEditorView, charIndex: Int) {
        let offset16 = view.utf16Offset(forCharIndex: charIndex)
        view.setSelectedTextRange(EditorTextRange(startOffset16: offset16, endOffset16: offset16))
    }

    private func selectCharRange(in view: MetalEditorView, range: Range<Int>) {
        view.setSelectedTextRange(EditorTextRange(
            startOffset16: view.utf16Offset(forCharIndex: range.lowerBound),
            endOffset16: view.utf16Offset(forCharIndex: range.upperBound)))
    }

    private func dispatch(_ view: MetalEditorView, keystroke: String) {
        let commands = EditorKeyCommands.makeUIKeyCommands(actionSelector: #selector(
            MetalEditorView.handleEditorKeyCommand(_:)))
        let binding = EditorKeyCommands.all.first {
            $0.keystroke == EditorKeystroke(coreString: keystroke)
        }
        XCTAssertNotNil(binding)
        guard let binding else { return }
        let command = commands.first {
            $0.input == binding.keystroke.uiInput
                && $0.modifierFlags == binding.keystroke.modifiers.uiKeyModifierFlags
        }
        XCTAssertNotNil(command)
        guard let command else { return }
        view.handleEditorKeyCommand(command)
    }
}

/// Counts `UITextInputDelegate` callbacks to prove the view stores
/// the delegate the system installs and forwards changes to it.
private final class InputDelegateSpy: NSObject, UITextInputDelegate {
    private(set) var textChangeCount = 0
    private(set) var selectionChangeCount = 0

    func textWillChange(_ textInput: UITextInput?) {}

    func selectionWillChange(_ textInput: UITextInput?) {}

    func textDidChange(_ textInput: UITextInput?) {
        textChangeCount += 1
    }

    func selectionDidChange(_ textInput: UITextInput?) {
        selectionChangeCount += 1
    }

    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: UITextInput?) {}
}
