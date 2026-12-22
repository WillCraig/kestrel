// Port of `core/crates/commands/src/lib.rs` (keystrokes and modifiers).
//
// The modifier keys held during a keystroke and the keystroke model:
// parsing `"cmd-shift-p"` style spellings, canonical display order and
// ASCII-only case folding matching Rust's `to_ascii_lowercase`.

import Foundation

/// Lowercases only ASCII `A...Z` (Rust `str::to_ascii_lowercase`).
func asciiLowercased(_ s: String) -> String {
    var bytes = Array(s.utf8)
    for i in bytes.indices {
        let b = bytes[i]
        if b >= 0x41 && b <= 0x5A {
            bytes[i] = b + 0x20
        }
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// Trims Unicode whitespace scalars from both ends (Rust `str::trim`).
func commandsTrim(_ s: String) -> String {
    let scalars = Array(s.unicodeScalars)
    var start = 0
    var end = scalars.count
    while start < end && scalars[start].properties.isWhitespace { start += 1 }
    while end > start && scalars[end - 1].properties.isWhitespace { end -= 1 }
    if start == 0 && end == scalars.count { return s }
    return String(String.UnicodeScalarView(scalars[start..<end]))
}

/// The modifier keys held during a keystroke.
public struct Modifiers: Equatable, Hashable, Sendable {
    public var cmd: Bool
    public var ctrl: Bool
    public var alt: Bool
    public var shift: Bool

    /// No modifiers held.
    public static let NONE = Modifiers()
    /// Swift-style alias for [`NONE`](Self/NONE).
    public static let none = Modifiers()

    public init(cmd: Bool = false, ctrl: Bool = false, alt: Bool = false, shift: Bool = false) {
        self.cmd = cmd
        self.ctrl = ctrl
        self.alt = alt
        self.shift = shift
    }

    /// Whether no modifiers are held.
    public var isNone: Bool {
        !cmd && !ctrl && !alt && !shift
    }
}

/// One key press: modifiers plus a key name.
///
/// The key is a canonical lowercase name: a single character (`"p"`, `"["`),
/// a function key (`"f5"`), or a named key (`"enter"`, `"escape"`, `"space"`,
/// `"arrowup"`). Named keys are carried as strings so new keys need no core
/// change; the shell maps hardware keys onto canonical names. Note that `"-"`
/// itself cannot be written in the parsed `mod-key` syntax (it is the
/// separator) — construct such a keystroke directly.
public struct Keystroke: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var modifiers: Modifiers
    public var key: String

    /// Creates a keystroke from modifiers and a key name, normalising the key
    /// to lowercase (no validation — see `Keystroke.parse` for the validating
    /// constructor).
    public init(modifiers: Modifiers = Modifiers(), key: String) {
        self.modifiers = modifiers
        self.key = asciiLowercased(key)
    }

    /// Creates a keystroke from modifiers and a key name, normalising
    /// the key to lowercase.
    public static func new(_ modifiers: Modifiers, _ key: String) -> Keystroke {
        Keystroke(modifiers: modifiers, key: key)
    }

    /// Parses `"cmd-shift-p"` style keystrokes.
    ///
    /// Modifier names are case-insensitive and accept the aliases
    /// `command`/`meta` (cmd), `control` (ctrl) and `opt`/`option` (alt). The
    /// key name is normalised to lowercase, so `"CMD-P"`, `"cmd-p"` and
    /// `"Cmd-P"` are the same keystroke. Whitespace around `-` separators is
    /// ignored. Duplicate modifiers and an empty key are errors.
    public static func parse(_ s: String) throws -> Keystroke {
        let rawParts = s.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        let parts = rawParts.map(commandsTrim)
        guard let keyPart = parts.last else {
            throw ParseError(s)
        }
        if keyPart.isEmpty {
            throw ParseError(s)
        }
        var modifiers = Modifiers()
        for m in parts.dropLast() {
            let lowered = asciiLowercased(m)
            let flag: WritableKeyPath<Modifiers, Bool>
            switch lowered {
            case "cmd", "command", "meta":
                flag = \.cmd
            case "ctrl", "control":
                flag = \.ctrl
            case "alt", "opt", "option":
                flag = \.alt
            case "shift":
                flag = \.shift
            default:
                throw ParseError(s)
            }
            if modifiers[keyPath: flag] {
                throw ParseError(s)
            }
            modifiers[keyPath: flag] = true
        }
        return Keystroke(modifiers: modifiers, key: asciiLowercased(keyPart))
    }

    /// Canonical form: modifiers in `cmd-ctrl-alt-shift` order followed
    /// by the key, e.g. `cmd-shift-p`. `Keystroke.parse` of this output
    /// yields an equal keystroke for any key not containing `-`.
    public var description: String {
        var out = ""
        var wrote = false
        for (name, on) in [
            ("cmd", modifiers.cmd),
            ("ctrl", modifiers.ctrl),
            ("alt", modifiers.alt),
            ("shift", modifiers.shift),
        ] {
            if on {
                if wrote { out += "-" }
                out += name
                wrote = true
            }
        }
        if wrote { out += "-" }
        out += key
        return out
    }
}

/// Why keystroke parsing failed.
public struct ParseError: Error, Equatable, Hashable, CustomStringConvertible, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "invalid keystroke: \(message)"
    }

    public var errorDescription: String? { description }
}
