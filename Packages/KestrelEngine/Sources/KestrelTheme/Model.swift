// Port of `core/crates/theme/src/model.rs`.
//
// The theme model: UI colors, scope rules, JSON loading, scope resolution
// (`scope -> style`), and WCAG contrast auditing.

import Foundation

/// The only theme JSON format version this build understands.
public let SUPPORTED_FORMAT_VERSION: UInt32 = 1
/// Theme files larger than this are rejected before parsing.
public let MAX_THEME_BYTES: Int = 1024 * 1024
/// Maximum number of scope rules after comma expansion.
public let MAX_RULES: Int = 4096
/// Maximum theme-name length in chars.
public let MAX_NAME_LEN: Int = 128
/// Maximum length of one scope selector in bytes.
public let MAX_SCOPE_LEN: Int = 256

// MARK: - Text helpers matching Rust's ASCII/Unicode semantics

/// Trims Unicode White_Space scalars from both ends (Rust `str::trim`).
func themeTrim(_ s: String) -> String {
    let scalars = Array(s.unicodeScalars)
    var start = 0
    var end = scalars.count
    while start < end && scalars[start].properties.isWhitespace {
        start += 1
    }
    while end > start && scalars[end - 1].properties.isWhitespace {
        end -= 1
    }
    if start == 0 && end == scalars.count {
        return s
    }
    return String(String.UnicodeScalarView(scalars[start..<end]))
}

@inline(__always)
private func asciiLowerByte(_ byte: UInt8) -> UInt8 {
    if byte >= 0x41 && byte <= 0x5A {
        return byte + 0x20
    }
    return byte
}

/// Lowercases only ASCII `A...Z` (Rust `str::to_ascii_lowercase`).
func asciiLowercased(_ s: String) -> String {
    var bytes = Array(s.utf8)
    for i in bytes.indices {
        bytes[i] = asciiLowerByte(bytes[i])
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// Splits on every ASCII comma, preserving empty parts (Rust `str::split(',')`).
func commaParts(_ s: String) -> [String] {
    s.components(separatedBy: ",")
}

// MARK: - Appearance

/// Whether a theme is meant for dark or light surroundings.
public enum Appearance: String, Codable, Hashable, Sendable {
    /// Dark editor chrome/background.
    case dark
    /// Light editor chrome/background.
    case light

    /// The JSON spelling: `"dark"` or `"light"`.
    public var asString: String {
        rawValue
    }

    /// True for `Appearance.dark`.
    public var isDark: Bool {
        self == .dark
    }
}

// MARK: - UiColors

/// Editor chrome colors. Every field is a text/UI color the shell needs to
/// paint a frame; syntax colors live in the scope rules instead.
public struct UiColors: Equatable, Codable, Sendable {
    /// Editor background.
    public var background: Rgba
    /// Default text color; also the fallback for scope styles without a color.
    public var foreground: Rgba
    /// Text caret.
    public var caret: Rgba
    /// Selection background.
    public var selectionBackground: Rgba
    /// Selection foreground, if the theme wants one distinct from `foreground`.
    public var selectionForeground: Rgba?
    /// Background of the line containing the caret.
    public var currentLineBackground: Rgba
    /// Inactive line-number color.
    public var lineNumberForeground: Rgba
    /// Current-line number color.
    public var lineNumberActiveForeground: Rgba
    /// Gutter (line-number column) background.
    public var gutterBackground: Rgba
    /// Diff-gutter "added" marker.
    public var diffAdded: Rgba
    /// Diff-gutter "modified" marker.
    public var diffModified: Rgba
    /// Diff-gutter "deleted" marker.
    public var diffDeleted: Rgba

    /// Kestrel Night values, so a partial `ui` object still renders sensibly.
    public init(
        background: Rgba = Rgba(0x28, 0x2a, 0x36),
        foreground: Rgba = Rgba(0xf8, 0xf8, 0xf2),
        caret: Rgba = Rgba(0xf8, 0xf8, 0xf2),
        selectionBackground: Rgba = Rgba(0x44, 0x47, 0x5a),
        selectionForeground: Rgba? = Rgba(0xf8, 0xf8, 0xf2),
        currentLineBackground: Rgba = Rgba(0x44, 0x47, 0x5a),
        lineNumberForeground: Rgba = Rgba(0x62, 0x72, 0xa4),
        lineNumberActiveForeground: Rgba = Rgba(0xf8, 0xf8, 0xf2),
        gutterBackground: Rgba = Rgba(0x28, 0x2a, 0x36),
        diffAdded: Rgba = Rgba(0x50, 0xfa, 0x7b),
        diffModified: Rgba = Rgba(0xff, 0xb8, 0x6c),
        diffDeleted: Rgba = Rgba(0xff, 0x55, 0x55)
    ) {
        self.background = background
        self.foreground = foreground
        self.caret = caret
        self.selectionBackground = selectionBackground
        self.selectionForeground = selectionForeground
        self.currentLineBackground = currentLineBackground
        self.lineNumberForeground = lineNumberForeground
        self.lineNumberActiveForeground = lineNumberActiveForeground
        self.gutterBackground = gutterBackground
        self.diffAdded = diffAdded
        self.diffModified = diffModified
        self.diffDeleted = diffDeleted
    }

    private enum CodingKeys: String, CodingKey {
        case background
        case foreground
        case caret
        case selectionBackground
        case selectionForeground
        case currentLineBackground
        case lineNumberForeground
        case lineNumberActiveForeground
        case gutterBackground
        case diffAdded
        case diffModified
        case diffDeleted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = UiColors()
        // Struct-level `#[serde(default)]` in Rust: a missing field takes its
        // default value; a present `null` is a type error for non-Option
        // fields and `None` for `selectionForeground`.
        background = container.contains(.background)
            ? try container.decode(Rgba.self, forKey: .background) : fallback.background
        foreground = container.contains(.foreground)
            ? try container.decode(Rgba.self, forKey: .foreground) : fallback.foreground
        caret = container.contains(.caret)
            ? try container.decode(Rgba.self, forKey: .caret) : fallback.caret
        selectionBackground = container.contains(.selectionBackground)
            ? try container.decode(Rgba.self, forKey: .selectionBackground) : fallback.selectionBackground
        selectionForeground = container.contains(.selectionForeground)
            ? try container.decodeIfPresent(Rgba.self, forKey: .selectionForeground) : fallback.selectionForeground
        currentLineBackground = container.contains(.currentLineBackground)
            ? try container.decode(Rgba.self, forKey: .currentLineBackground) : fallback.currentLineBackground
        lineNumberForeground = container.contains(.lineNumberForeground)
            ? try container.decode(Rgba.self, forKey: .lineNumberForeground) : fallback.lineNumberForeground
        lineNumberActiveForeground = container.contains(.lineNumberActiveForeground)
            ? try container.decode(Rgba.self, forKey: .lineNumberActiveForeground) : fallback.lineNumberActiveForeground
        gutterBackground = container.contains(.gutterBackground)
            ? try container.decode(Rgba.self, forKey: .gutterBackground) : fallback.gutterBackground
        diffAdded = container.contains(.diffAdded)
            ? try container.decode(Rgba.self, forKey: .diffAdded) : fallback.diffAdded
        diffModified = container.contains(.diffModified)
            ? try container.decode(Rgba.self, forKey: .diffModified) : fallback.diffModified
        diffDeleted = container.contains(.diffDeleted)
            ? try container.decode(Rgba.self, forKey: .diffDeleted) : fallback.diffDeleted
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(background, forKey: .background)
        try container.encode(foreground, forKey: .foreground)
        try container.encode(caret, forKey: .caret)
        try container.encode(selectionBackground, forKey: .selectionBackground)
        // Rust serializes `selectionForeground: null` when absent.
        if let selectionForeground {
            try container.encode(selectionForeground, forKey: .selectionForeground)
        } else {
            try container.encodeNil(forKey: .selectionForeground)
        }
        try container.encode(currentLineBackground, forKey: .currentLineBackground)
        try container.encode(lineNumberForeground, forKey: .lineNumberForeground)
        try container.encode(lineNumberActiveForeground, forKey: .lineNumberActiveForeground)
        try container.encode(gutterBackground, forKey: .gutterBackground)
        try container.encode(diffAdded, forKey: .diffAdded)
        try container.encode(diffModified, forKey: .diffModified)
        try container.encode(diffDeleted, forKey: .diffDeleted)
    }
}

// MARK: - ScopeRule / ResolvedStyle / ContrastViolation

/// One scope rule: the style to apply to tokens whose scope matches `scope`.
///
/// `scope` may list several comma-separated selectors sharing this style.
/// Matching is by dot-segment prefix; all style fields are optional and
/// cascade per-field.
public struct ScopeRule: Equatable, Codable, Sendable {
    /// Dot-separated scope selector(s), e.g. `"keyword.control"` or
    /// `"entity.name.type, support.type"`. `"*"` matches every scope.
    public var scope: String
    /// Token color, or `nil` to inherit from a less specific rule / the
    /// editor foreground.
    public var foreground: Rgba?
    /// Bold, when specified.
    public var bold: Bool?
    /// Italic, when specified.
    public var italic: Bool?
    /// Underline, when specified.
    public var underline: Bool?

    public init(
        scope: String,
        foreground: Rgba? = nil,
        bold: Bool? = nil,
        italic: Bool? = nil,
        underline: Bool? = nil
    ) {
        self.scope = scope
        self.foreground = foreground
        self.bold = bold
        self.italic = italic
        self.underline = underline
    }

    /// A rule that only sets a foreground color.
    public static func colored(_ scope: String, _ foreground: Rgba) -> ScopeRule {
        ScopeRule(scope: scope, foreground: foreground)
    }

    private enum CodingKeys: String, CodingKey {
        case scope
        case foreground
        case bold
        case italic
        case underline
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scope = try container.decode(String.self, forKey: .scope)
        foreground = try container.decodeIfPresent(Rgba.self, forKey: .foreground)
        bold = try container.decodeIfPresent(Bool.self, forKey: .bold)
        italic = try container.decodeIfPresent(Bool.self, forKey: .italic)
        underline = try container.decodeIfPresent(Bool.self, forKey: .underline)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(scope, forKey: .scope)
        try container.encodeIfPresent(foreground, forKey: .foreground)
        try container.encodeIfPresent(bold, forKey: .bold)
        try container.encodeIfPresent(italic, forKey: .italic)
        try container.encodeIfPresent(underline, forKey: .underline)
    }
}

/// A fully resolved style for one scope: what the renderer actually paints.
public struct ResolvedStyle: Equatable, Sendable {
    /// Token color (never optional: falls back to the editor foreground).
    public var foreground: Rgba
    /// Whether to synthesize/embolden the glyphs.
    public var bold: Bool
    /// Whether to slant the glyphs.
    public var italic: Bool
    /// Whether to underline the token.
    public var underline: Bool

    public init(foreground: Rgba, bold: Bool = false, italic: Bool = false, underline: Bool = false) {
        self.foreground = foreground
        self.bold = bold
        self.italic = italic
        self.underline = underline
    }

    /// The style every scope gets when no rule matches.
    public static func plain(_ foreground: Rgba) -> ResolvedStyle {
        ResolvedStyle(foreground: foreground)
    }
}

/// One failing `(foreground, background)` pair from a contrast audit.
public struct ContrastViolation: Equatable, CustomStringConvertible, Sendable {
    /// What was being checked: a scope selector (`"comment"`), a scope on the
    /// current line (`"comment (current line)"`), or a UI slot
    /// (`"ui.foreground"`, `"ui.lineNumber"`, `"ui.selection"`, ...).
    public var scope: String
    /// The text color that was too close to its background.
    public var foreground: Rgba
    /// The background it was measured against.
    public var background: Rgba
    /// Measured WCAG contrast ratio.
    public var ratio: Double
    /// Minimum ratio that was required.
    public var required: Double

    public init(scope: String, foreground: Rgba, background: Rgba, ratio: Double, required: Double) {
        self.scope = scope
        self.foreground = foreground
        self.background = background
        self.ratio = ratio
        self.required = required
    }

    public var description: String {
        let ratioText = String(format: "%.2f", ratio)
        let requiredText = String(format: "%.1f", required)
        return "\(scope): \(foreground) on \(background) is \(ratioText):1 (needs \(requiredText):1)"
    }
}

// MARK: - ThemeError

/// Why a theme failed to load or validate. Parsing never traps: arbitrary
/// bytes produce an error here.
public enum ThemeError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    /// The input was not valid theme JSON (bad syntax, bad hex color, wrong types).
    case json(String)
    /// The JSON root was not an object.
    case notAnObject
    /// The input exceeded `MAX_THEME_BYTES`.
    case tooLarge(size: Int, max: Int)
    /// `formatVersion` is not understood by this build.
    case unsupportedVersion(UInt32)
    /// The theme name is empty or all whitespace.
    case emptyName
    /// The theme name exceeds `MAX_NAME_LEN`.
    case nameTooLong(len: Int, max: Int)
    /// Too many scope rules (after comma expansion).
    case tooManyRules(count: Int, max: Int)
    /// A rule has an empty scope selector (or an empty comma-separated part).
    case emptyScope(index: Int)
    /// A scope selector exceeds `MAX_SCOPE_LEN`.
    case scopeTooLong(index: Int, len: Int, max: Int)

    public var description: String {
        switch self {
        case .json(let message):
            return "invalid theme JSON: \(message)"
        case .notAnObject:
            return "theme JSON root must be an object"
        case .tooLarge(let size, let max):
            return "theme is \(size) bytes, exceeding the \(max)-byte limit"
        case .unsupportedVersion(let version):
            return "unsupported theme formatVersion \(version) (this build supports \(SUPPORTED_FORMAT_VERSION))"
        case .emptyName:
            return "theme name is empty"
        case .nameTooLong(let len, let max):
            return "theme name is \(len) chars, exceeding the \(max)-char limit"
        case .tooManyRules(let count, let max):
            return "\(count) scope rules exceeds the limit of \(max)"
        case .emptyScope(let index):
            return "scope rule \(index) has an empty scope"
        case .scopeTooLong(let index, let len, let max):
            return "scope rule \(index) selector is \(len) bytes, exceeding the \(max)-byte limit"
        }
    }

    public var errorDescription: String? {
        description
    }
}

private func describeDecodingError(_ error: Error) -> String {
    if let decoding = error as? DecodingError {
        switch decoding {
        case .dataCorrupted(let context):
            return context.debugDescription
        case .keyNotFound(let key, let context):
            return "missing field `\(key.stringValue)`: \(context.debugDescription)"
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return context.debugDescription
        @unknown default:
            return String(describing: error)
        }
    }
    return String(describing: error)
}

// MARK: - Theme

/// A complete editor theme: metadata, UI colors, and scope rules.
public struct Theme: Equatable, Codable, Sendable {
    /// Display name, e.g. `"Kestrel Night"`.
    public var name: String
    /// JSON format version; only `SUPPORTED_FORMAT_VERSION` is accepted
    /// when loading, but the field always round-trips.
    public var formatVersion: UInt32
    /// Dark or light appearance.
    public var appearance: Appearance
    /// Whether this theme was designed as a high-contrast variant.
    public var highContrast: Bool
    /// Editor chrome colors.
    public var ui: UiColors
    /// Scope rules, in file order. On equal specificity the later rule wins,
    /// so user rules appended after the built-ins override them.
    public var rules: [ScopeRule]

    public init(
        name: String = "Untitled Theme",
        formatVersion: UInt32 = SUPPORTED_FORMAT_VERSION,
        appearance: Appearance = .dark,
        highContrast: Bool = false,
        ui: UiColors = UiColors(),
        rules: [ScopeRule] = []
    ) {
        self.name = name
        self.formatVersion = formatVersion
        self.appearance = appearance
        self.highContrast = highContrast
        self.ui = ui
        self.rules = rules
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case formatVersion
        case appearance
        case highContrast
        case ui
        case scopes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = Theme()
        // Struct-level `#[serde(default)]` in Rust: missing fields take their
        // defaults; present `null` is a type error.
        name = container.contains(.name)
            ? try container.decode(String.self, forKey: .name) : fallback.name
        formatVersion = container.contains(.formatVersion)
            ? try container.decode(UInt32.self, forKey: .formatVersion) : fallback.formatVersion
        appearance = container.contains(.appearance)
            ? try container.decode(Appearance.self, forKey: .appearance) : fallback.appearance
        highContrast = container.contains(.highContrast)
            ? try container.decode(Bool.self, forKey: .highContrast) : fallback.highContrast
        ui = container.contains(.ui)
            ? try container.decode(UiColors.self, forKey: .ui) : fallback.ui
        rules = container.contains(.scopes)
            ? try container.decode([ScopeRule].self, forKey: .scopes) : fallback.rules
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(formatVersion, forKey: .formatVersion)
        try container.encode(appearance, forKey: .appearance)
        try container.encode(highContrast, forKey: .highContrast)
        try container.encode(ui, forKey: .ui)
        try container.encode(rules, forKey: .scopes)
    }

    // MARK: Loading

    /// Rejects non-object JSON roots before decoding can accept other shapes.
    private static func ensureObjectRoot(_ bytes: [UInt8]) -> Bool {
        func isAsciiWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d || byte == 0x0c
        }
        for byte in bytes where !isAsciiWhitespace(byte) {
            return byte == 0x7b // '{'
        }
        return false
    }

    /// Parses a theme from JSON text, expanding comma-separated scope
    /// selectors and validating the result.
    ///
    /// Inputs larger than `MAX_THEME_BYTES` are rejected before parsing.
    public static func fromJsonString(_ input: String) throws -> Theme {
        try fromJsonBytes(Array(input.utf8))
    }

    /// Parses a theme from JSON UTF-8 bytes. Invalid UTF-8 is a JSON error,
    /// not a trap.
    public static func fromJsonBytes(_ input: [UInt8]) throws -> Theme {
        if input.count > MAX_THEME_BYTES {
            throw ThemeError.tooLarge(size: input.count, max: MAX_THEME_BYTES)
        }
        guard ensureObjectRoot(input) else {
            throw ThemeError.notAnObject
        }
        var theme: Theme
        do {
            theme = try JSONDecoder().decode(Theme.self, from: Data(input))
        } catch {
            throw ThemeError.json(describeDecodingError(error))
        }
        try theme.normalizeAndValidate()
        return theme
    }

    /// Parses a theme from JSON UTF-8 data.
    public static func fromJsonBytes(_ input: Data) throws -> Theme {
        try fromJsonBytes([UInt8](input))
    }

    /// Serializes to pretty JSON. Round-trips for any normalized theme.
    public func toJsonString() -> String {
        var out = "{\n"
        out += "  \"name\": \(jsonQuote(name)),\n"
        out += "  \"formatVersion\": \(formatVersion),\n"
        out += "  \"appearance\": \(jsonQuote(appearance.asString)),\n"
        out += "  \"highContrast\": \(highContrast ? "true" : "false"),\n"
        out += "  \"ui\": {\n"
        out += "    \"background\": \(jsonQuote(ui.background.toHex())),\n"
        out += "    \"foreground\": \(jsonQuote(ui.foreground.toHex())),\n"
        out += "    \"caret\": \(jsonQuote(ui.caret.toHex())),\n"
        out += "    \"selectionBackground\": \(jsonQuote(ui.selectionBackground.toHex())),\n"
        if let selection = ui.selectionForeground {
            out += "    \"selectionForeground\": \(jsonQuote(selection.toHex())),\n"
        } else {
            out += "    \"selectionForeground\": null,\n"
        }
        out += "    \"currentLineBackground\": \(jsonQuote(ui.currentLineBackground.toHex())),\n"
        out += "    \"lineNumberForeground\": \(jsonQuote(ui.lineNumberForeground.toHex())),\n"
        out += "    \"lineNumberActiveForeground\": \(jsonQuote(ui.lineNumberActiveForeground.toHex())),\n"
        out += "    \"gutterBackground\": \(jsonQuote(ui.gutterBackground.toHex())),\n"
        out += "    \"diffAdded\": \(jsonQuote(ui.diffAdded.toHex())),\n"
        out += "    \"diffModified\": \(jsonQuote(ui.diffModified.toHex())),\n"
        out += "    \"diffDeleted\": \(jsonQuote(ui.diffDeleted.toHex()))\n"
        out += "  },\n"
        if rules.isEmpty {
            out += "  \"scopes\": []\n"
        } else {
            out += "  \"scopes\": [\n"
            for (index, rule) in rules.enumerated() {
                out += "    {\n"
                var fields: [String] = []
                fields.append("      \"scope\": \(jsonQuote(rule.scope))")
                if let foreground = rule.foreground {
                    fields.append("      \"foreground\": \(jsonQuote(foreground.toHex()))")
                }
                if let bold = rule.bold {
                    fields.append("      \"bold\": \(bold ? "true" : "false")")
                }
                if let italic = rule.italic {
                    fields.append("      \"italic\": \(italic ? "true" : "false")")
                }
                if let underline = rule.underline {
                    fields.append("      \"underline\": \(underline ? "true" : "false")")
                }
                out += fields.joined(separator: ",\n") + "\n"
                out += index + 1 == rules.count ? "    }\n" : "    },\n"
            }
            out += "  ]\n"
        }
        out += "}"
        return out
    }

    /// Expands comma-separated selectors into one rule per selector
    /// (trimmed, lowercased, order preserved), then validates.
    private mutating func normalizeAndValidate() throws {
        var expanded: [ScopeRule] = []
        expanded.reserveCapacity(rules.count)
        for rule in rules {
            for part in commaParts(rule.scope) {
                let selector = asciiLowercased(themeTrim(part))
                expanded.append(ScopeRule(
                    scope: selector,
                    foreground: rule.foreground,
                    bold: rule.bold,
                    italic: rule.italic,
                    underline: rule.underline
                ))
            }
        }
        rules = expanded
        try validate()
    }

    /// Checks the invariants the renderer relies on. The loader calls this
    /// automatically; call it after hand-building a `Theme`.
    public func validate() throws {
        if formatVersion != SUPPORTED_FORMAT_VERSION {
            throw ThemeError.unsupportedVersion(formatVersion)
        }
        if themeTrim(name).isEmpty {
            throw ThemeError.emptyName
        }
        let nameLen = name.unicodeScalars.count
        if nameLen > MAX_NAME_LEN {
            throw ThemeError.nameTooLong(len: nameLen, max: MAX_NAME_LEN)
        }
        if rules.count > MAX_RULES {
            throw ThemeError.tooManyRules(count: rules.count, max: MAX_RULES)
        }
        for (index, rule) in rules.enumerated() {
            for part in commaParts(rule.scope) {
                let selector = themeTrim(part)
                if selector.isEmpty {
                    throw ThemeError.emptyScope(index: index)
                }
                let selectorBytes = selector.utf8.count
                if selectorBytes > MAX_SCOPE_LEN {
                    throw ThemeError.scopeTooLong(index: index, len: selectorBytes, max: MAX_SCOPE_LEN)
                }
            }
        }
    }

    // MARK: Resolution

    /// Specificity of `selector` against `query`: the segment count when the
    /// selector matches (exact or dot-prefix, ASCII case-insensitive), else
    /// `nil`. `"*"` matches with specificity 0.
    private func matchingSpecificity(selector: String, queryBytes: [UInt8]) -> Int? {
        let sel = themeTrim(selector)
        if sel == "*" {
            return 0
        }
        let selBytes = Array(sel.utf8)
        if selBytes.isEmpty || selBytes.count > queryBytes.count {
            return nil
        }
        for index in selBytes.indices {
            if asciiLowerByte(selBytes[index]) != asciiLowerByte(queryBytes[index]) {
                return nil
            }
        }
        if queryBytes.count == selBytes.count || queryBytes[selBytes.count] == 0x2e {
            var segments = 0
            for byte in selBytes where byte == 0x2e {
                segments += 1
            }
            return segments + 1
        }
        return nil
    }

    /// Resolves the style for a syntax scope such as `"keyword.control"`.
    ///
    /// Resolution is per field: for each of foreground/bold/italic/underline,
    /// the matching rule with the most dot-segments wins, and ties go to the
    /// later rule. A selector matches when it equals the scope or is a
    /// dot-boundary prefix; `"*"` matches everything at specificity 0.
    public func styleFor(_ scope: String) -> ResolvedStyle {
        let queryBytes = Array(themeTrim(scope).utf8)
        var foreground: (spec: Int, index: Int, value: Rgba)?
        var bold: (spec: Int, index: Int, value: Bool)?
        var italic: (spec: Int, index: Int, value: Bool)?
        var underline: (spec: Int, index: Int, value: Bool)?

        func beats(_ newSpec: Int, _ newIndex: Int, _ oldSpec: Int, _ oldIndex: Int) -> Bool {
            newSpec > oldSpec || (newSpec == oldSpec && newIndex >= oldIndex)
        }

        for (index, rule) in rules.enumerated() {
            // A rule may carry several comma-separated selectors (manually
            // built themes are not normalized by the loader); best counts.
            var best: Int?
            for part in commaParts(rule.scope) {
                if let spec = matchingSpecificity(selector: part, queryBytes: queryBytes) {
                    if best == nil || spec > best! {
                        best = spec
                    }
                }
            }
            guard let spec = best else { continue }
            if let value = rule.foreground {
                if foreground == nil || beats(spec, index, foreground!.spec, foreground!.index) {
                    foreground = (spec, index, value)
                }
            }
            if let value = rule.bold {
                if bold == nil || beats(spec, index, bold!.spec, bold!.index) {
                    bold = (spec, index, value)
                }
            }
            if let value = rule.italic {
                if italic == nil || beats(spec, index, italic!.spec, italic!.index) {
                    italic = (spec, index, value)
                }
            }
            if let value = rule.underline {
                if underline == nil || beats(spec, index, underline!.spec, underline!.index) {
                    underline = (spec, index, value)
                }
            }
        }

        return ResolvedStyle(
            foreground: foreground?.value ?? ui.foreground,
            bold: bold?.value ?? false,
            italic: italic?.value ?? false,
            underline: underline?.value ?? false
        )
    }

    /// Convenience: just the resolved foreground color for `scope`.
    public func foregroundFor(_ scope: String) -> Rgba {
        styleFor(scope).foreground
    }

    // MARK: Contrast audit

    /// Audits every text color in the theme against the backgrounds it can
    /// be painted on, returning each pair below `minRatio`.
    public func contrastViolations(minRatio: Double) -> [ContrastViolation] {
        var violations: [ContrastViolation] = []
        func check(_ scope: String, _ foreground: Rgba, _ background: Rgba, _ required: Double) {
            let ratio = contrastRatio(foreground, background)
            if ratio + 1e-9 < required {
                violations.append(ContrastViolation(
                    scope: scope,
                    foreground: foreground,
                    background: background,
                    ratio: ratio,
                    required: required
                ))
            }
        }

        let ui = self.ui
        check("ui.foreground", ui.foreground, ui.background, minRatio)
        check("ui.foreground (current line)", ui.foreground, ui.currentLineBackground, minRatio)
        check("ui.lineNumber", ui.lineNumberForeground, ui.gutterBackground, minRatio)
        check("ui.lineNumber", ui.lineNumberForeground, ui.background, minRatio)
        check("ui.lineNumberActive", ui.lineNumberActiveForeground, ui.background, minRatio)
        check("ui.selection", ui.selectionForeground ?? ui.foreground, ui.selectionBackground, minRatio)
        check("ui.caret", ui.caret, ui.background, MIN_NON_TEXT_CONTRAST)

        for rule in rules {
            guard let foreground = rule.foreground else { continue }
            let scope = themeTrim(rule.scope)
            if scope.isEmpty { continue }
            check(scope, foreground, ui.background, minRatio)
            check("\(scope) (current line)", foreground, ui.currentLineBackground, minRatio)
        }
        return violations
    }

    /// True when `contrastViolations(minRatio:)` finds nothing.
    public func meetsContrast(_ minRatio: Double) -> Bool {
        contrastViolations(minRatio: minRatio).isEmpty
    }

    /// True when every text color meets WCAG AA (4.5:1).
    public func meetsWcagAA() -> Bool {
        meetsContrast(MIN_CONTRAST_AA)
    }
}

private func jsonQuote(_ s: String) -> String {
    var result = "\""
    for scalar in s.unicodeScalars {
        switch scalar.value {
        case 0x22:
            result += "\\\""
        case 0x5C:
            result += "\\\\"
        case 0x08:
            result += "\\b"
        case 0x0C:
            result += "\\f"
        case 0x0A:
            result += "\\n"
        case 0x0D:
            result += "\\r"
        case 0x09:
            result += "\\t"
        case 0x00...0x1F:
            result += String(format: "\\u%04x", scalar.value)
        default:
            result.unicodeScalars.append(scalar)
        }
    }
    result += "\""
    return result
}
