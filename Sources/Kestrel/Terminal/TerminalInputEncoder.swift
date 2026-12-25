import UIKit

/// Maps hardware-keyboard input onto the byte strings a POSIX shell on
/// the far end of a remote PTY expects (issue #192). Pure and unit-tested
/// (`TerminalTests`): the UIKit view only decides *which* key fired and
/// hands that decision here.
enum TerminalInputEncoder {
    static let esc = "\u{1b}"

    /// Control-character byte for a Ctrl-modified key, following the
    /// classic ASCII control mapping (Ctrl-A = 0x01 … Ctrl-Z = 0x1a,
    /// Ctrl-[ = ESC, Ctrl-Space = NUL, Ctrl-? = DEL). Returns nil for
    /// keys with no control encoding.
    static func controlByte(for input: String) -> String? {
        guard input.count == 1, let character = input.lowercased().first else {
            return nil
        }
        if let ascii = character.asciiValue {
            switch ascii {
            case UInt8(ascii: "a")...UInt8(ascii: "z"):
                let value = Int(ascii - UInt8(ascii: "a") + 1)
                return String(UnicodeScalar(value)!)
            case UInt8(ascii: " "), UInt8(ascii: "@"):
                return "\u{00}"
            case UInt8(ascii: "["):
                return "\u{1b}"
            case UInt8(ascii: "\\"):
                return "\u{1c}"
            case UInt8(ascii: "]"):
                return "\u{1d}"
            case UInt8(ascii: "^"):
                return "\u{1e}"
            case UInt8(ascii: "_"):
                return "\u{1f}"
            case UInt8(ascii: "?"):
                return "\u{7f}"
            default:
                return nil
            }
        }
        return nil
    }

    /// Escape sequence for a non-printing special key, or nil when
    /// `input` is not one of the terminal special keys.
    ///
    /// Arrows/Home/End/PageUp/PageDown/Delete use xterm's CSI forms with
    /// the modifier parameter (`1 + Shift + Alt + Ctrl`) when any
    /// modifier other than none is held; plain keys send the classic
    /// shortest sequence.
    static func specialKey(input: String, modifiers: UIKeyModifierFlags) -> String? {
        let modifier = modifierParameter(modifiers)
        switch input {
        case UIKeyCommand.inputUpArrow:
            return csiLetter("A", modifier: modifier)
        case UIKeyCommand.inputDownArrow:
            return csiLetter("B", modifier: modifier)
        case UIKeyCommand.inputRightArrow:
            return csiLetter("C", modifier: modifier)
        case UIKeyCommand.inputLeftArrow:
            return csiLetter("D", modifier: modifier)
        case UIKeyCommand.inputHome:
            return csiLetter("H", modifier: modifier)
        case UIKeyCommand.inputEnd:
            return csiLetter("F", modifier: modifier)
        case UIKeyCommand.inputPageUp:
            return csiTilde(5, modifier: modifier)
        case UIKeyCommand.inputPageDown:
            return csiTilde(6, modifier: modifier)
        case UIKeyCommand.inputDelete:
            return csiTilde(3, modifier: modifier)
        case UIKeyCommand.inputEscape:
            return esc
        case "\t":
            if modifiers.contains(.shift) { return esc + "[Z" }
            return "\t"
        default:
            return nil
        }
    }

    /// Normalizes keyboard/paste text for a PTY: returns are CR, and
    /// CRLF pairs collapse to one CR. A bare "\n" from the software
    /// keyboard's Return key becomes "\r".
    static func normalizedText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
    }

    private static func modifierParameter(_ modifiers: UIKeyModifierFlags) -> Int {
        var value = 1
        if modifiers.contains(.shift) { value += 1 }
        if modifiers.contains(.alternate) { value += 2 }
        if modifiers.contains(.control) { value += 4 }
        return value
    }

    private static func csiLetter(_ letter: String, modifier: Int) -> String {
        if modifier == 1 { return esc + "[" + letter }
        return esc + "[1;\(modifier)" + letter
    }

    private static func csiTilde(_ number: Int, modifier: Int) -> String {
        if modifier == 1 { return esc + "[\(number)~" }
        return esc + "[\(number);\(modifier)~"
    }
}
