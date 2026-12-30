import UIKit

/// One editor action a hardware-keyboard command can trigger. The
/// view dispatches on this enum exhaustively, so adding a binding
/// without a handler is a compile error, not a silent dead shortcut.
public enum EditorKeyAction: String, CaseIterable {
    case moveLeft, moveRight, moveUp, moveDown
    case moveWordLeft, moveWordRight
    case moveToLineStart, moveToLineEnd
    case moveToDocumentStart, moveToDocumentEnd
    case movePageUp, movePageDown
    case selectAll
    case deleteForward, deleteWordBackward, deleteWordForward, deleteToLineStart
    case undo, redo, cut, copy, paste
    /// Accessibility jumps (issue #5): the keyboard equivalents of
    /// the Diagnostics/Symbols VoiceOver rotors, so Full Keyboard
    /// Access users reach the same stops without a rotor gesture.
    case nextDiagnostic, previousDiagnostic, nextSymbol, previousSymbol
    /// Find and project search (issue #37): the view forwards
    /// these to its SwiftUI host (`onFindKeyCommand`), which owns
    /// the find bar and search panel. ⌘G/⌘⇧G follow the Xcode/VS
    /// Code next/previous-match convention (⌃G above already owns
    /// diagnostics), ⌘⇧F opens project search.
    case find, findNext, findPrevious, projectSearch
    /// Run panel toggle (issue #85): ⌘J lives here, not only on
    /// the toolbar Run menu item — a menu-item shortcut does not
    /// fire while the Metal editor (custom first responder) owns
    /// the key chain, which is exactly where ⌘J gets pressed.
    case toggleRunPanel
    /// Terminal pane toggle (issue #192): ⌘` matches the core
    /// default keymap's `workbench.toggleTerminal` binding and lives
    /// here for the same reason ⌘J does — the Metal editor owns the
    /// key chain while editing (the terminal view has its own
    /// responder, and the hidden SwiftUI shortcut covers it there).
    case toggleTerminal
    /// Editor font size (issue #45): the view forwards these to
    /// its SwiftUI host (`onFontKeyCommand`), which owns the
    /// persisted settings. ⌘+/⌘− step by a point from the size on
    /// screen; ⌘0 returns to Dynamic Type.
    case increaseFontSize, decreaseFontSize, resetFontSize
    /// Manual completion popup invoke (Ctrl+Space), office-appliance
    /// phase 2. Works in both keymaps, including Vim insert mode.
    case showCompletions
}

/// Modifier set mirroring `kestrel-commands`' `Modifiers` in
/// kestrel-core (cmd/ctrl/alt/shift), so this Swift table uses the
/// core's keystroke grammar until the C ABI grows a keymap export:
/// "cmd-shift-p" style strings, last `-`-separated component is the
/// key, preceding components must be modifiers.
public struct EditorKeyModifiers: OptionSet, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let command = EditorKeyModifiers(rawValue: 1 << 0)
    public static let control = EditorKeyModifiers(rawValue: 1 << 1)
    public static let alternate = EditorKeyModifiers(rawValue: 1 << 2)
    public static let shift = EditorKeyModifiers(rawValue: 1 << 3)

    /// The modifier subset of a UIKit flag set (the inverse of
    /// `uiKeyModifierFlags`), for normalized binding lookup
    /// (issue #45).
    init(uiKeyModifierFlags flags: UIKeyModifierFlags) {
        var modifiers: EditorKeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.alternate) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        self = modifiers
    }

    var uiKeyModifierFlags: UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.control) { flags.insert(.control) }
        if contains(.alternate) { flags.insert(.alternate) }
        if contains(.shift) { flags.insert(.shift) }
        return flags
    }
}

/// A parsed keystroke in core grammar ("cmd-shift-left"). Key names
/// use core spelling: `left right up down home end delete backspace
/// pageup pagedown`, or a single character.
public struct EditorKeystroke: Hashable {
    public let modifiers: EditorKeyModifiers
    public let key: String

    public init(modifiers: EditorKeyModifiers, key: String) {
        self.modifiers = modifiers
        self.key = key
    }

    /// Parses core grammar. Returns nil for an empty key or an
    /// unknown modifier token, mirroring `Keystroke::parse`.
    public init?(coreString: String) {
        let parts = coreString.split(separator: "-", omittingEmptySubsequences: false)
        guard let key = parts.last, !key.isEmpty else { return nil }
        var modifiers: EditorKeyModifiers = []
        for token in parts.dropLast() {
            switch token {
            case "cmd": modifiers.insert(.command)
            case "ctrl": modifiers.insert(.control)
            case "alt", "opt": modifiers.insert(.alternate)
            case "shift": modifiers.insert(.shift)
            default: return nil
            }
        }
        self.modifiers = modifiers
        self.key = String(key)
    }

    /// The `UIKeyCommand.input` string for this keystroke. Shifted
    /// single letters arrive uppercase from the hardware keyboard.
    public var uiInput: String {
        switch key {
        case "left": return UIKeyCommand.inputLeftArrow
        case "right": return UIKeyCommand.inputRightArrow
        case "up": return UIKeyCommand.inputUpArrow
        case "down": return UIKeyCommand.inputDownArrow
        case "home": return "\u{F729}"
        case "end": return "\u{F72B}"
        case "delete": return "\u{F728}"
        case "backspace": return "\u{7F}"
        case "pageup": return "\u{F72C}"
        case "pagedown": return "\u{F72D}"
        case "space": return " "
        // "-" cannot be written as a keystroke token ("cmd--"
        // splits into empty components), so the table spells it
        // "minus" (issue #45).
        case "minus": return "-"
        default:
            if modifiers.contains(.shift), key.count == 1 {
                return key.uppercased()
            }
            return key
        }
    }
}

/// One row of the editor keymap: a core-grammar keystroke, the action
/// it triggers, and its discoverability title (shown by the system
/// hold-Cmd overlay for Command bindings).
public struct EditorKeyBinding: Hashable {
    public let keystroke: EditorKeystroke
    public let action: EditorKeyAction
    public let title: String

    public init(keystroke: EditorKeystroke, action: EditorKeyAction, title: String) {
        self.keystroke = keystroke
        self.action = action
        self.title = title
    }

    /// Whether this binding appears in the hold-Cmd discoverability
    /// overlay (Command-modified, with a title).
    public var isDiscoverable: Bool {
        keystroke.modifiers.contains(.command) && !title.isEmpty
    }
}

/// The editor keymap as data — the single source for both the
/// `UIKeyCommand`s the view registers and the dispatch that handles
/// them, so discoverability can never drift from behaviour.
///
/// Plain Backspace is deliberately unbound: it stays on the
/// `UIKeyInput.deleteBackward` path the software keyboard and IME
/// already drive. Bindings are written in kestrel-core's keystroke
/// grammar; when the C ABI exports the core keymap this table is
/// generated from it instead of mirrored here.
public enum EditorKeyCommands {
    private struct RawBinding {
        let keystroke: String
        let action: EditorKeyAction
        let title: String
    }

    private static let rawBindings: [RawBinding] = [
        // Caret movement (Shift extends the selection).
        RawBinding(keystroke: "left", action: .moveLeft, title: "Move Left"),
        RawBinding(keystroke: "shift-left", action: .moveLeft, title: "Extend Selection Left"),
        RawBinding(keystroke: "right", action: .moveRight, title: "Move Right"),
        RawBinding(keystroke: "shift-right", action: .moveRight, title: "Extend Selection Right"),
        RawBinding(keystroke: "up", action: .moveUp, title: "Move Up"),
        RawBinding(keystroke: "shift-up", action: .moveUp, title: "Extend Selection Up"),
        RawBinding(keystroke: "down", action: .moveDown, title: "Move Down"),
        RawBinding(keystroke: "shift-down", action: .moveDown, title: "Extend Selection Down"),
        RawBinding(keystroke: "alt-left", action: .moveWordLeft, title: "Move Word Left"),
        RawBinding(keystroke: "alt-shift-left", action: .moveWordLeft, title: "Select to Word Left"),
        RawBinding(keystroke: "alt-right", action: .moveWordRight, title: "Move Word Right"),
        RawBinding(keystroke: "alt-shift-right", action: .moveWordRight, title: "Select to Word Right"),
        RawBinding(keystroke: "cmd-left", action: .moveToLineStart, title: "Move to Start of Line"),
        RawBinding(keystroke: "cmd-shift-left", action: .moveToLineStart, title: "Select to Start of Line"),
        RawBinding(keystroke: "cmd-right", action: .moveToLineEnd, title: "Move to End of Line"),
        RawBinding(keystroke: "cmd-shift-right", action: .moveToLineEnd, title: "Select to End of Line"),
        RawBinding(keystroke: "home", action: .moveToLineStart, title: "Start of Line"),
        RawBinding(keystroke: "shift-home", action: .moveToLineStart, title: "Select to Start of Line"),
        RawBinding(keystroke: "end", action: .moveToLineEnd, title: "End of Line"),
        RawBinding(keystroke: "shift-end", action: .moveToLineEnd, title: "Select to End of Line"),
        RawBinding(keystroke: "cmd-up", action: .moveToDocumentStart, title: "Start of Document"),
        RawBinding(keystroke: "cmd-shift-up", action: .moveToDocumentStart, title: "Select to Start of Document"),
        RawBinding(keystroke: "cmd-down", action: .moveToDocumentEnd, title: "End of Document"),
        RawBinding(keystroke: "cmd-shift-down", action: .moveToDocumentEnd, title: "Select to End of Document"),
        RawBinding(keystroke: "pageup", action: .movePageUp, title: "Page Up"),
        RawBinding(keystroke: "shift-pageup", action: .movePageUp, title: "Select Page Up"),
        RawBinding(keystroke: "pagedown", action: .movePageDown, title: "Page Down"),
        RawBinding(keystroke: "shift-pagedown", action: .movePageDown, title: "Select Page Down"),
        RawBinding(keystroke: "cmd-a", action: .selectAll, title: "Select All"),
        // Editing.
        RawBinding(keystroke: "delete", action: .deleteForward, title: "Delete Forward"),
        RawBinding(keystroke: "alt-backspace", action: .deleteWordBackward, title: "Delete Word Backward"),
        RawBinding(keystroke: "alt-delete", action: .deleteWordForward, title: "Delete Word Forward"),
        RawBinding(keystroke: "cmd-backspace", action: .deleteToLineStart, title: "Delete to Start of Line"),
        RawBinding(keystroke: "cmd-z", action: .undo, title: "Undo"),
        RawBinding(keystroke: "cmd-shift-z", action: .redo, title: "Redo"),
        RawBinding(keystroke: "cmd-y", action: .redo, title: "Redo"),
        RawBinding(keystroke: "cmd-x", action: .cut, title: "Cut"),
        RawBinding(keystroke: "cmd-c", action: .copy, title: "Copy"),
        RawBinding(keystroke: "cmd-v", action: .paste, title: "Paste"),
        // Accessibility jumps (issue #5). Ctrl+G/Shift is the
        // "go to problem" convention; Ctrl+arrows jump declarations
        // (Cmd+arrows already own line/document edges above).
        RawBinding(keystroke: "ctrl-g", action: .nextDiagnostic, title: "Next Diagnostic"),
        RawBinding(keystroke: "ctrl-shift-g", action: .previousDiagnostic, title: "Previous Diagnostic"),
        RawBinding(keystroke: "ctrl-down", action: .nextSymbol, title: "Next Symbol"),
        RawBinding(keystroke: "ctrl-up", action: .previousSymbol, title: "Previous Symbol"),
        // Manual completion popup (office-appliance phase 2).
        RawBinding(keystroke: "ctrl-space", action: .showCompletions, title: "Show Completions"),
        // Find and project search (issue #37).
        RawBinding(keystroke: "cmd-f", action: .find, title: "Find"),
        RawBinding(keystroke: "cmd-g", action: .findNext, title: "Find Next"),
        RawBinding(keystroke: "cmd-shift-g", action: .findPrevious, title: "Find Previous"),
        RawBinding(keystroke: "cmd-shift-f", action: .projectSearch, title: "Search in Files"),
        // Editor font size (issue #45). Two spellings for
        // increase: hardware reports ⌘+ either as "=" or as the
        // shifted "+", so both register (same title — every ⌘
        // binding stays discoverable, the keymap test's rule) and
        // `binding(for:)` normalizes the pair as well.
        RawBinding(keystroke: "cmd-=", action: .increaseFontSize, title: "Increase Font Size"),
        RawBinding(keystroke: "cmd-+", action: .increaseFontSize, title: "Increase Font Size"),
        RawBinding(keystroke: "cmd-minus", action: .decreaseFontSize, title: "Decrease Font Size"),
        RawBinding(keystroke: "cmd-0", action: .resetFontSize, title: "Reset Font Size"),
        // Run panel (issue #85).
        RawBinding(keystroke: "cmd-j", action: .toggleRunPanel, title: "Toggle Run Panel"),
        // Remote terminal pane (issue #192): matches default.json's
        // `cmd-\`` → `workbench.toggleTerminal`, plus ⌘\ as a
        // hardware-keyboard alias (some iPadOS keyboards/system
        // shortcuts swallow ⌘` first; ⌘\ is otherwise unbound).
        RawBinding(keystroke: "cmd-`", action: .toggleTerminal, title: "Toggle Terminal"),
        RawBinding(keystroke: "cmd-\\", action: .toggleTerminal, title: "Toggle Terminal"),
    ]

    /// Every binding in the keymap, parsed from core grammar. A raw
    /// entry that fails to parse drops out here — the count test in
    /// `EditorTextInputTests` pins `all.count` to the raw table size
    /// so a typo cannot silently unbind a shortcut.
    public static let all: [EditorKeyBinding] = rawBindings.compactMap { raw in
        guard let keystroke = EditorKeystroke(coreString: raw.keystroke) else { return nil }
        return EditorKeyBinding(keystroke: keystroke, action: raw.action, title: raw.title)
    }

    /// Number of raw table rows (see `all`).
    public static var rawCount: Int { rawBindings.count }

    /// Builds the `UIKeyCommand`s for a view's `keyCommands`, all
    /// dispatching to one selector that receives the fired command;
    /// `binding(for:)` resolves it back to an action.
    public static func makeUIKeyCommands(actionSelector: Selector) -> [UIKeyCommand] {
        all.map { binding in
            UIKeyCommand(
                title: binding.title, image: nil, action: actionSelector,
                input: binding.keystroke.uiInput,
                modifierFlags: binding.keystroke.modifiers.uiKeyModifierFlags,
                propertyList: nil, alternates: [],
                discoverabilityTitle: binding.isDiscoverable ? binding.title : nil,
                attributes: [], state: .off)
        }
    }

    /// Resolves a fired `UIKeyCommand` to its binding by input and
    /// modifier flags.
    public static func binding(for command: UIKeyCommand) -> EditorKeyBinding? {
        let flags = command.modifierFlags
        if let exact = all.first(where: { binding in
            binding.keystroke.uiInput == command.input
                && binding.keystroke.modifiers.uiKeyModifierFlags == flags
        }) {
            return exact
        }
        // Normalized fallback (issue #45): hardware reports ⌘+
        // either as "=" + ⌘ or "+" + ⌘⇧ depending on keyboard and
        // layout, and the table registers both spellings — accept
        // either input with the binding's modifiers as a subset
        // of the fired flags, so the shortcut works either way.
        let fired = EditorKeyModifiers(uiKeyModifierFlags: flags)
        let input = command.input ?? ""
        return all.first { binding in
            let bindingInput = binding.keystroke.uiInput
            let plusPair = (bindingInput == "=" || bindingInput == "+")
                && (input == "=" || input == "+")
            let minusPair = bindingInput == "-" && input == "-"
            guard plusPair || minusPair else { return false }
            return binding.keystroke.modifiers.isSubset(of: fired)
        }
    }
}
