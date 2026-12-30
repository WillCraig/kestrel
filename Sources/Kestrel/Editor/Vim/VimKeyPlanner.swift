import Foundation
import UIKit

/// A Swift-side edit/caret action the view performs with its
/// existing handlers (issue #16): used where the core engine has no
/// key for the hardware key (Insert-mode word deletes, Delete key,
/// paging in Select), after which the view syncs its text/cursor
/// back into the core. Engine semantics stay in kestrel-core; this
/// is platform glue for keys the engine's `Key` grammar lacks.
public enum VimSwiftEdit: Equatable {
    case deleteWordBackward
    case deleteWordForward
    case deleteToLineStart
    case deleteForwardChar
    case wordLeft
    case wordRight
    case lineStart
    case lineEnd
    case pageUp
    case pageDown
    /// Auto-pair: insert `open` + `close` with the caret between them
    /// (one standalone undo step), then sync the mirror.
    case insertPair(open: Character, close: Character)
    /// Auto-pair: delete both characters of an empty pair as one step.
    case deletePair
    /// Auto-pair: move the caret past an existing closer (no edit).
    case overtypeClose
}

/// The routing decision for one hardware/software key event while
/// Vim mode may be on. Pure value tested in `VimUITests` without a
/// view: the UIKit glue (`MetalEditorView+Vim`) only executes it.
public enum VimRouteAction: Equatable {
    /// Not Vim's business: run the pre-existing app path (Cmd
    /// shortcuts, IME marked text, Vim switched off).
    case fallThrough
    /// Feed these keys to the core Vim engine.
    case feed([VimKey])
    /// Perform this existing Swift edit, then sync back to the core.
    case swiftEdit(VimSwiftEdit)
    /// Tab completion of the ex command word (core ignores Tab in
    /// the cmdline; the shell completes against the core's ex
    /// command names).
    case completeCmdline
    /// Swallow the event, optionally explaining why in the output.
    case ignore(message: String?)
    /// The completion popup wins this key: navigate, accept, or
    /// dismiss only the popup (never feed the Vim engine).
    case completionPopup(CompletionPopupKeyAction)
}

/// Routing inputs snapshot at event time.
public struct VimRouteContext: Equatable {
    public var vimEnabled: Bool
    public var mode: VimMode
    public var hasMarkedText: Bool
    public var cmdline: VimCmdline?
    /// Auto-pair planner inputs, nil when the setting is off or the
    /// view has no pair table.
    public var autoPair: AutoPairContext?
    /// Buffered mapping-prefix keys (Insert `jj`): while a mapping is
    /// pending the key must reach the engine so it can resolve it.
    public var pendingKeys: String
    /// The caret completion popup is visible and owns its keys first.
    public var popupVisible: Bool

    public init(
        vimEnabled: Bool,
        mode: VimMode,
        hasMarkedText: Bool,
        cmdline: VimCmdline?,
        autoPair: AutoPairContext? = nil,
        pendingKeys: String = "",
        popupVisible: Bool = false
    ) {
        self.vimEnabled = vimEnabled
        self.mode = mode
        self.hasMarkedText = hasMarkedText
        self.cmdline = cmdline
        self.autoPair = autoPair
        self.pendingKeys = pendingKeys
        self.popupVisible = popupVisible
    }

    public init(
        vimEnabled: Bool,
        snapshot: VimSnapshot?,
        hasMarkedText: Bool,
        autoPair: AutoPairContext? = nil,
        popupVisible: Bool = false
    ) {
        self.vimEnabled = vimEnabled
        self.mode = snapshot?.mode ?? .normal
        self.hasMarkedText = hasMarkedText
        self.cmdline = snapshot?.cmdline
        self.autoPair = autoPair
        self.pendingKeys = snapshot?.pendingKeys ?? ""
        self.popupVisible = popupVisible
    }
}

/// Pure key-routing decisions for Vim mode (issue #16): hardware
/// keys reach the core engine (plain, Shift, Ctrl, Alt, Esc,
/// multi-key sequences) while Cmd shortcuts stay on the app keymap.
/// iPadOS delivers plain characters through `UITextInput`
/// (`insertText`), modified/navigation keys through `UIKeyCommand`s,
/// and Esc/Ctrl-[ through `UIPress` — all three entry points decide
/// here so the behaviour cannot drift between them.
public enum VimKeyPlanner {

    // MARK: - UITextInput entry points

    /// Routes `insertText(_:)` (hardware typing, software keyboard,
    /// dictation). IME compositions never reach the engine.
    public static func routeInsertText(_ text: String, context: VimRouteContext) -> VimRouteAction {
        if let popupKey = CompletionPopupKeyPlanner.insertText(
            text, popupVisible: context.popupVisible && !context.hasMarkedText) {
            return .completionPopup(popupKey)
        }
        guard context.vimEnabled, !context.hasMarkedText else { return .fallThrough }
        if text == "\u{1B}" { return .feed([.esc]) }
        if text == "\n" || text == "\r" || text == "\r\n" { return .feed([.enter]) }
        if text == "\t" {
            if case .ex = context.cmdline { return .completeCmdline }
            return .feed([.tab])
        }
        if text.count == 1, let character = text.first {
            if character.unicodeScalars.allSatisfy({ $0.value < 0x20 || $0.value == 0x7F }) {
                if character == "\u{7F}" { return .feed([.backspace]) }
                return .ignore(message: nil)
            }
            if context.mode == .insert, context.cmdline == nil,
               context.pendingKeys.isEmpty, let autoPair = context.autoPair {
                switch AutoPairPlanner.planInsertion(text, context: autoPair) {
                case .insertPair(let open, let close):
                    return .swiftEdit(.insertPair(open: open, close: close))
                case .overtypeClose:
                    return .swiftEdit(.overtypeClose)
                case .deletePair, .plain:
                    break
                }
            }
            return .feed([.char(character)])
        }
        // Multi-character insertion (dictation, IME commit): feed
        // key-by-key where typing is expected, but never let a
        // dictated sentence run as Normal-mode motions/operators
        // (it could delete text). Cmd-V paste is a separate app
        // path and is unaffected.
        if context.mode.allowsInsertTyping || context.cmdline != nil {
            return .feed(text.flatMap { character -> [VimKey] in
                if character == "\n" || character == "\r" { return [.enter] }
                if character == "\t" { return [.tab] }
                return [.char(character)]
            })
        }
        return .ignore(message: "Dictation needs Insert mode — press i to type, or paste with Cmd-V.")
    }

    /// Routes `deleteBackward()` (software + hardware Backspace).
    public static func routeDeleteBackward(context: VimRouteContext) -> VimRouteAction {
        guard context.vimEnabled, !context.hasMarkedText else { return .fallThrough }
        if context.mode == .insert, context.cmdline == nil,
           context.pendingKeys.isEmpty, let autoPair = context.autoPair,
           AutoPairPlanner.planBackspace(context: autoPair) == .deletePair {
            return .swiftEdit(.deletePair)
        }
        return .feed([.backspace])
    }

    // MARK: - UIPress entry point (Esc family)

    /// Routes a hardware-key press for the keys `UIKeyCommand` and
    /// `UITextInput` do not deliver on iPadOS: Escape (including a
    /// Caps Lock key remapped to Escape in iPadOS Settings →
    /// General → Keyboard → Hardware Keyboard, whose presses arrive
    /// as `\u{1B}` with no mode glitch or delay) and Ctrl-[, which
    /// acts as Esc. All other presses fall through untouched.
    public static func routePress(
        charactersIgnoringModifiers: String,
        isControl: Bool,
        isCommand: Bool,
        context: VimRouteContext
    ) -> VimRouteAction {
        if !isCommand, !context.hasMarkedText,
           let popupKey = CompletionPopupKeyPlanner.escapePress(
               charactersIgnoringModifiers: charactersIgnoringModifiers,
               isControl: isControl,
               popupVisible: context.popupVisible) {
            return .completionPopup(popupKey)
        }
        guard context.vimEnabled, !isCommand, !context.hasMarkedText else {
            return .fallThrough
        }
        if charactersIgnoringModifiers == "\u{1B}" { return .feed([.esc]) }
        if isControl && charactersIgnoringModifiers == "[" { return .feed([.esc]) }
        return .fallThrough
    }

    // MARK: - UIKeyCommand entry points

    /// Routes a bound editor key command (`EditorKeyCommands`).
    /// Cmd-modified bindings always fall through to the app keymap;
    /// everything else goes to the engine while Vim is on.
    public static func routeKeyBinding(
        action: EditorKeyAction,
        modifiers: EditorKeyModifiers,
        context: VimRouteContext
    ) -> VimRouteAction {
        if !context.hasMarkedText, !modifiers.contains(.command),
           let popupKey = CompletionPopupKeyPlanner.keyCommand(
               action, popupVisible: context.popupVisible) {
            return .completionPopup(popupKey)
        }
        guard context.vimEnabled, !context.hasMarkedText else { return .fallThrough }
        guard !modifiers.contains(.command) else { return .fallThrough }

        if context.cmdline != nil {
            // Cmdline editing/history is engine-owned since
            // core #665: Up/Down recall, <C-U>/<C-W> arrive
            // unbound below, and the engine ignores
            // Left/Right/Home/End in its append-at-end prompt
            // model (fed so they stay no-ops if it grows a
            // cursor). Motions with no cmdline meaning are
            // swallowed — never fed as chars, which would
            // insert `b`/`w`/… into the prompt.
            switch action {
            case .moveUp: return .feed([.up])
            case .moveDown: return .feed([.down])
            case .moveLeft: return .feed([.left])
            case .moveRight: return .feed([.right])
            case .moveToLineStart: return .feed([.home])
            case .moveToLineEnd: return .feed([.end])
            default: return .ignore(message: nil)
            }
        }

        let typing = context.mode.allowsInsertTyping
        let selecting = context.mode.isSelectionMode
        switch action {
        case .moveLeft: return .feed([.left])
        case .moveRight: return .feed([.right])
        case .moveUp: return .feed([.up])
        case .moveDown: return .feed([.down])
        case .moveWordLeft:
            // In Select, printable motions type over the selection,
            // so the shell moves the head and syncs the cursor.
            return context.mode.isSelectMode
                ? .swiftEdit(.wordLeft)
                : typing ? .swiftEdit(.wordLeft) : .feed([.char("b")])
        case .moveWordRight:
            return context.mode.isSelectMode
                ? .swiftEdit(.wordRight)
                : typing ? .swiftEdit(.wordRight) : .feed([.char("w")])
        case .moveToLineStart:
            return context.mode.isSelectMode
                ? .swiftEdit(.lineStart) : .feed([.home])
        case .moveToLineEnd:
            return context.mode.isSelectMode
                ? .swiftEdit(.lineEnd) : .feed([.end])
        case .moveToDocumentStart:
            return typing ? .swiftEdit(.pageUp) : .feed([.char("g"), .char("g")])
        case .moveToDocumentEnd:
            return typing ? .swiftEdit(.pageDown) : .feed([.char("G")])
        case .movePageUp:
            return typing || selecting ? .swiftEdit(.pageUp) : .feed([.ctrl("b")])
        case .movePageDown:
            return typing || selecting ? .swiftEdit(.pageDown) : .feed([.ctrl("f")])
        case .deleteForward:
            if typing { return .swiftEdit(.deleteForwardChar) }
            if context.mode.isSelectMode { return .feed([.backspace]) }
            return .feed([.char("x")])
        case .deleteWordBackward:
            return typing ? .swiftEdit(.deleteWordBackward) : .feed([.backspace])
        case .deleteWordForward:
            if typing { return .swiftEdit(.deleteWordForward) }
            if selecting { return .feed([.char("x")]) }
            return .feed([.char("d"), .char("w")])
        case .deleteToLineStart:
            if typing { return .swiftEdit(.deleteToLineStart) }
            if selecting { return .feed([.char("x")]) }
            return .feed([.char("d"), .char("0")])
        case .nextDiagnostic, .previousDiagnostic:
            // While Vim is on, Ctrl-G is the engine's (Select-mode
            // toggle); the core Key grammar cannot separate
            // Ctrl-Shift-G, so both diagnostic jumps feed Ctrl-G.
            // The rotors/custom actions still reach diagnostics.
            return .feed([.ctrl("g")])
        case .nextSymbol: return .feed([.down])
        case .previousSymbol: return .feed([.up])
        case .selectAll, .undo, .redo, .cut, .copy, .paste:
            // Bound only with Cmd (handled by the guard above).
            return .fallThrough
        case .find, .findNext, .findPrevious, .projectSearch:
            // Find chords (issue #37) are Cmd-modified too, so the
            // guard above already falls them through to the host;
            // listed here so the switch stays exhaustive if their
            // bindings ever lose the Cmd modifier.
            return .fallThrough
        case .increaseFontSize, .decreaseFontSize, .resetFontSize:
            // Font chords (issue #45) are Cmd-modified too — same
            // reasoning as find above: the host owns the settings.
            return .fallThrough
        case .toggleRunPanel:
            // ⌘J (issue #85) is Cmd-modified too — same reasoning
            // as find above: the host owns the run panel.
            return .fallThrough
        case .toggleTerminal:
            // ⌘` (issue #192) is Cmd-modified too: the host owns
            // the terminal pane toggle.
            return .fallThrough
        case .showCompletions:
            // Ctrl+Space is the app's manual completion invoke and
            // works in every Vim mode (Insert included): hand it to
            // the plain dispatch, which calls the popup controller.
            return .fallThrough
        }
    }

    /// Routes a hardware key command with no `EditorKeyCommands`
    /// binding: Ctrl/Alt+letter combinations the shell registers
    /// for Vim (Ctrl-D/U/F/B/R/W…, Alt-J/K move-line, Ctrl-[ as
    /// Esc, Ctrl-P/N cmdline history). Input is the command's
    /// `UIKeyCommand.input` (already the unmodified letter).
    public static func routeUnboundCommand(
        input: String,
        modifiers: EditorKeyModifiers,
        context: VimRouteContext
    ) -> VimRouteAction {
        guard context.vimEnabled, !context.hasMarkedText else { return .fallThrough }
        guard !modifiers.contains(.command) else { return .fallThrough }
        guard input.count == 1, let character = input.lowercased().first else {
            return .fallThrough
        }
        if modifiers.contains(.control) {
            if character == "[" { return .feed([.esc]) }
            if context.cmdline != nil {
                // Vim's cmdline <C-P>/<C-N> history keys: the
                // engine recalls on Up/Down only (core #665),
                // so translate here.
                if character == "p" { return .feed([.up]) }
                if character == "n" { return .feed([.down]) }
            }
            if character.isLetter {
                return .feed([.ctrl(character)])
            }
            return .fallThrough
        }
        if modifiers.contains(.alternate), character.isLetter {
            return .feed([.alt(character)])
        }
        return .fallThrough
    }

    // MARK: - Ex command completion

    /// Ex command names the core understands (`crates/vim/src/ex.rs`
    /// plus the `:set`/listing commands in `state.rs`), for Tab
    /// completion of the command word. The core cmdline ignores Tab
    /// itself, so completion lives in the shell.
    public static let exCommandCandidates: [String] = [
        "w", "write", "q", "quit", "wq", "x", "e", "edit", "s", "substitute",
        "noh", "nohlsearch", "set", "registers", "marks", "jumps", "history",
        "nmap", "bd", "bdelete",
    ]

    /// Completes the ex command word in `buffer`: the unique match,
    /// or the longest common prefix when several match. Only the
    /// first word completes (arguments are paths/patterns the shell
    /// cannot enumerate); nil when nothing extends.
    public static func completeExCommand(
        _ buffer: String,
        candidates: [String] = exCommandCandidates
    ) -> String? {
        let word = String(buffer.prefix(while: { !$0.isWhitespace }))
        guard !word.isEmpty, word.count == buffer.count else { return nil }
        let matches = candidates.filter { $0.hasPrefix(word) }
        guard !matches.isEmpty else { return nil }
        if matches.count == 1 { return matches[0] }
        var prefix = matches[0]
        for match in matches.dropFirst() {
            while !prefix.isEmpty && !match.hasPrefix(prefix) {
                prefix.removeLast()
            }
            if prefix.isEmpty { return nil }
        }
        return prefix.count > word.count ? prefix : nil
    }
}

/// Shell-side mirror of submitted cmdlines for the `:history`
/// listing. Recall itself is engine-owned since core #665
/// (<Up>/<Down> walk the engine's ex/search history); the
/// navigator's index state is retained for the listing order
/// only.
public struct CmdlineHistoryNavigator: Equatable {
    public private(set) var entries: [String] = []
    private var index: Int?
    private var stash: String = ""

    public init() {}

    /// Records a submitted cmdline (empty and consecutive-duplicate
    /// entries are dropped, like Vim).
    public mutating func push(_ entry: String) {
        guard !entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if entries.last != entry { entries.append(entry) }
        index = nil
        stash = ""
    }

    /// Leaves history navigation (after submitting or cancelling).
    public mutating func reset() {
        index = nil
        stash = ""
    }

    /// The previous entry (Up), or nil at the oldest entry.
    public mutating func previous(current: String) -> String? {
        guard !entries.isEmpty else { return nil }
        if let index {
            guard index > 0 else { return nil }
            self.index = index - 1
        } else {
            stash = current
            index = entries.count - 1
        }
        return entries[index!]
    }

    /// The next entry (Down), or the stashed in-progress line at the
    /// newest end.
    public mutating func next(current: String) -> String? {
        guard let index else { return nil }
        if index + 1 < entries.count {
            self.index = index + 1
            return entries[index + 1]
        }
        self.index = nil
        return stash
    }
}

/// Minimal single-range edit turning `old` into `new` (common
/// prefix/suffix over `Character`s — the view's caret unit), used to
/// apply a core snapshot's text with one undo group per key.
public enum VimTextDiff {
    public static func edit(old: String, new: String) -> (range: Range<Int>, insertion: String)? {
        guard old != new else { return nil }
        let oldCharacters = Array(old)
        let newCharacters = Array(new)
        let sharedLimit = min(oldCharacters.count, newCharacters.count)
        var prefix = 0
        while prefix < sharedLimit, oldCharacters[prefix] == newCharacters[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < sharedLimit - prefix,
              oldCharacters[oldCharacters.count - 1 - suffix]
                == newCharacters[newCharacters.count - 1 - suffix] {
            suffix += 1
        }
        let range = prefix..<(oldCharacters.count - suffix)
        let insertion = String(newCharacters[prefix..<(newCharacters.count - suffix)])
        return (range, insertion)
    }
}

/// Extra `UIKeyCommand`s registered while Vim is on for the
/// Ctrl/Alt+letter keys `EditorKeyCommands` does not bind. They
/// dispatch through the same `handleEditorKeyCommand` selector and
/// are routed by `VimKeyPlanner.routeUnboundCommand`, so one table
/// still drives behaviour.
public enum VimLetterKeyCommands {
    public static func makeUIKeyCommands(actionSelector: Selector) -> [UIKeyCommand] {
        var commands: [UIKeyCommand] = []
        for letter in "abcdefghijklmnopqrstuvwxyz" {
            let input = String(letter)
            let ctrl = UIKeyCommand(
                title: "Ctrl-\(input.uppercased())",
                image: nil, action: actionSelector, input: input,
                modifierFlags: .control, propertyList: nil, alternates: [],
                discoverabilityTitle: nil, attributes: [], state: .off)
            let alt = UIKeyCommand(
                title: "Option-\(input.uppercased())",
                image: nil, action: actionSelector, input: input,
                modifierFlags: .alternate, propertyList: nil, alternates: [],
                discoverabilityTitle: nil, attributes: [], state: .off)
            // Ctrl-O / Ctrl-I (jump list) and the other Ctrl/Option
            // letter keys collide with UIKit text-editing system
            // commands; without priority iPadOS consumes them before
            // they reach the Vim engine (issue #187).
            ctrl.wantsPriorityOverSystemBehavior = true
            alt.wantsPriorityOverSystemBehavior = true
            commands.append(ctrl)
            commands.append(alt)
        }
        // Ctrl-[ is Escape on iPad hardware keyboards (the [ key
        // with Control sends no Esc scancode on many keyboards).
        let escape = UIKeyCommand(
            title: "Ctrl-[ (Escape)",
            image: nil, action: actionSelector, input: "[",
            modifierFlags: .control, propertyList: nil, alternates: [],
            discoverabilityTitle: nil, attributes: [], state: .off)
        escape.wantsPriorityOverSystemBehavior = true
        commands.append(escape)
        return commands
    }
}
