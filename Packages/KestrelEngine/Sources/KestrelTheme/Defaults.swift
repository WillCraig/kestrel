// Port of `core/crates/theme/src/defaults.rs`.
//
// Built-in themes: Kestrel Night, Kestrel Night High Contrast, Kestrel Day.
// Canonical definitions are the JSON resources shipped in Resources/ (copied
// from core/assets/themes) and loaded through Bundle.module.

import Foundation

/// Named palette slots of Kestrel Night: `(name, "#rrggbb")` pairs.
///
/// Kept from the original stub (classic Dracula slots first), extended with
/// the `blue` and `teal` slots used for parameters and properties.
public let KESTREL_NIGHT: [(name: String, hex: String)] = [
    ("background", "#282a36"),
    ("current_line", "#44475a"),
    ("foreground", "#f8f8f2"),
    ("comment", "#6272a4"),
    ("cyan", "#8be9fd"),
    ("green", "#50fa7b"),
    ("orange", "#ffb86c"),
    ("pink", "#ff79c6"),
    ("purple", "#bd93f9"),
    ("red", "#ff5555"),
    ("yellow", "#f1fa8c"),
    ("blue", "#6cb6ff"),
    ("teal", "#57e6d9"),
]

private func loadBuiltinResource(_ name: String) -> String {
    let bundle = Bundle.module
    let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "Resources")
        ?? bundle.url(forResource: name, withExtension: "json")
    guard let url, let data = try? Data(contentsOf: url) else {
        preconditionFailure("missing built-in theme resource: \(name).json")
    }
    return String(decoding: data, as: UTF8.self)
}

/// Kestrel Night JSON, loaded from the bundled `kestrel-night.json`.
public let KESTREL_NIGHT_JSON: String = loadBuiltinResource("kestrel-night")

/// Kestrel Night High Contrast JSON, loaded from the bundled
/// `kestrel-night-high-contrast.json`.
public let KESTREL_NIGHT_HIGH_CONTRAST_JSON: String =
    loadBuiltinResource("kestrel-night-high-contrast")

/// Kestrel Day (light) JSON, loaded from the bundled `kestrel-day.json`.
public let KESTREL_DAY_JSON: String = loadBuiltinResource("kestrel-day")

/// Display names of the built-in themes, in battery order.
public let BUILTIN_NAMES: [String] = [
    "Kestrel Night",
    "Kestrel Night High Contrast",
    "Kestrel Day",
]

/// Looks up a built-in theme by display name or file stem
/// (`"Kestrel Night"`, `"kestrel-night"`, `"KESTREL NIGHT"`, ... all match).
/// Returns `nil` for unknown names.
public func builtinTheme(_ name: String) -> Theme? {
    let trimmed = themeTrim(name)
    var bytes = Array(trimmed.utf8)
    for i in bytes.indices {
        if bytes[i] == 0x5F { // '_'
            bytes[i] = 0x2D // '-'
        } else if bytes[i] >= 0x41 && bytes[i] <= 0x5A {
            bytes[i] += 0x20
        }
    }
    let key = String(decoding: bytes, as: UTF8.self)
    switch key {
    case "kestrel night", "kestrel-night":
        return Theme.kestrelNight()
    case "kestrel night high contrast", "kestrel-night-high-contrast":
        return Theme.kestrelNightHighContrast()
    case "kestrel day", "kestrel-day":
        return Theme.kestrelDay()
    default:
        return nil
    }
}

/// All built-in themes, in `BUILTIN_NAMES` order.
public func builtinThemes() -> [Theme] {
    [
        Theme.kestrelNight(),
        Theme.kestrelNightHighContrast(),
        Theme.kestrelDay(),
    ]
}

public extension Theme {
    /// The default dark theme: vivid Dracula-inspired colors on `#282a36`.
    static func kestrelNight() -> Theme {
        do {
            return try Theme.fromJsonString(KESTREL_NIGHT_JSON)
        } catch {
            preconditionFailure("embedded Kestrel Night theme is valid: \(error)")
        }
    }

    /// The WCAG-AA dark variant: every text color meets 4.5:1 on both the
    /// editor background and the current-line background.
    static func kestrelNightHighContrast() -> Theme {
        do {
            return try Theme.fromJsonString(KESTREL_NIGHT_HIGH_CONTRAST_JSON)
        } catch {
            preconditionFailure("embedded Kestrel Night High Contrast theme is valid: \(error)")
        }
    }

    /// The light variant: saturated dark-on-light counterparts of the
    /// Kestrel Night hues on `#f8f8f5` (also AA throughout).
    static func kestrelDay() -> Theme {
        do {
            return try Theme.fromJsonString(KESTREL_DAY_JSON)
        } catch {
            preconditionFailure("embedded Kestrel Day theme is valid: \(error)")
        }
    }
}

/// The nine scope categories the default themes must keep visually distinct,
/// as `(category, representative scope)` pairs.
public let DISTINCT_SCOPE_CATEGORIES: [(category: String, scope: String)] = [
    ("keyword", "keyword.control"),
    ("type", "entity.name.type"),
    ("function", "entity.name.function"),
    ("string", "string.quoted.double"),
    ("number", "constant.numeric"),
    ("constant", "constant.language"),
    ("macro", "entity.name.constant.macro"),
    ("parameter", "variable.parameter"),
    ("property", "property.access"),
]
