// Settings: the user settings file, defaults, per-language overrides.
//
// Settings are JSONC (comments and trailing commas allowed — see `JSONC`)
// organised in layers with increasing precedence:
//
//   coded defaults  <  user settings  <  project settings
//
// Port of `core/crates/settings/src/lib.rs`.

import Foundation

/// Smallest accepted `tab_width` (top-level and per-language).
public let MIN_TAB_WIDTH: Int = 1
/// Largest accepted `tab_width` (top-level and per-language).
public let MAX_TAB_WIDTH: Int = 32
/// Smallest accepted `font_size`.
public let MIN_FONT_SIZE: Float = 4.0
/// Largest accepted `font_size`.
public let MAX_FONT_SIZE: Float = 144.0

/// Full editor settings after all layers have been merged.
public struct Settings: Equatable, Sendable {
    /// Spaces per tab stop (1–32).
    public var tabWidth: Int
    /// UI/editor font size in points (4–144).
    public var fontSize: Float
    /// Theme name, e.g. `"Kestrel Night"`.
    public var theme: String
    /// Whether Vim mode starts enabled.
    public var vimMode: Bool
    /// Whether long lines soft-wrap.
    public var softWrap: Bool
    /// Default formatter command for runs that do not override it per
    /// language, e.g. `"rustfmt"`. `nil` means no default formatter.
    public var formatter: String?
    /// Default language-server settings, refined per language.
    public var lsp: LspSettings?
    /// Per-language overrides keyed by lower-cased language name.
    public var languages: [String: LanguageOverride]

    public init(
        tabWidth: Int = 4,
        fontSize: Float = 14.0,
        theme: String = "Kestrel Night",
        vimMode: Bool = false,
        softWrap: Bool = true,
        formatter: String? = nil,
        lsp: LspSettings? = nil,
        languages: [String: LanguageOverride] = [:]
    ) {
        self.tabWidth = tabWidth
        self.fontSize = fontSize
        self.theme = theme
        self.vimMode = vimMode
        self.softWrap = softWrap
        self.formatter = formatter
        self.lsp = lsp
        self.languages = languages
    }
}

/// Language-server settings shared by all languages unless a per-language
/// `LspOverride` refines them.
public struct LspSettings: Equatable, Sendable {
    /// Whether language servers run at all. Defaults to `true`.
    public var enabled: Bool
    /// Server executable, when not discovered from the project/registry.
    public var command: String?
    /// Extra arguments passed to the server executable.
    public var args: [String]

    public init(enabled: Bool = true, command: String? = nil, args: [String] = []) {
        self.enabled = enabled
        self.command = command
        self.args = args
    }
}

/// Partial per-language overrides. Every field is optional; an absent field
/// inherits from the top level (see `Settings.forLanguage`).
public struct LanguageOverride: Equatable, Sendable {
    /// Tab width for this language only.
    public var tabWidth: Int?
    /// Formatter command for this language only.
    public var formatter: String?
    /// Language-server refinements for this language only.
    public var lsp: LspOverride?

    public init(tabWidth: Int? = nil, formatter: String? = nil, lsp: LspOverride? = nil) {
        self.tabWidth = tabWidth
        self.formatter = formatter
        self.lsp = lsp
    }
}

/// Partial language-server overrides for one language. Fields that are set
/// refine the top-level `LspSettings`; `enabled: false` turns language
/// servers off for that language alone.
public struct LspOverride: Equatable, Sendable {
    /// Overrides `LspSettings.enabled` for this language.
    public var enabled: Bool?
    /// Overrides `LspSettings.command` for this language.
    public var command: String?
    /// Replaces (does not extend) `LspSettings.args` for this language.
    public var args: [String]?

    public init(enabled: Bool? = nil, command: String? = nil, args: [String]? = nil) {
        self.enabled = enabled
        self.command = command
        self.args = args
    }
}

/// The fully resolved settings for one language: every `LanguageOverride`
/// field already folded over the top level.
public struct EffectiveLanguageSettings: Equatable, Sendable {
    /// Lower-cased language name this resolution is for.
    public var language: String
    /// Effective tab width.
    public var tabWidth: Int
    /// Effective formatter command, if any applies.
    public var formatter: String?
    /// Whether the language server is enabled for this language.
    public var lspEnabled: Bool
    /// Effective language-server executable, if configured.
    public var lspCommand: String?
    /// Effective language-server arguments (language override replaces the
    /// top-level list wholesale).
    public var lspArgs: [String]

    public init(
        language: String,
        tabWidth: Int,
        formatter: String?,
        lspEnabled: Bool,
        lspCommand: String?,
        lspArgs: [String]
    ) {
        self.language = language
        self.tabWidth = tabWidth
        self.formatter = formatter
        self.lspEnabled = lspEnabled
        self.lspCommand = lspCommand
        self.lspArgs = lspArgs
    }
}

extension Settings {
    /// Resolves the effective settings for `language` (case-insensitive;
    /// unknown languages get the top-level values).
    public func forLanguage(_ language: String) -> EffectiveLanguageSettings {
        let name = language.lowercased()
        let overrides = languages[name]
        let topLsp = lsp ?? LspSettings()
        var lspEnabled = topLsp.enabled
        var lspCommand = topLsp.command
        var lspArgs = topLsp.args
        if let lspOverride = overrides?.lsp {
            if let enabled = lspOverride.enabled {
                lspEnabled = enabled
            }
            if let command = lspOverride.command {
                lspCommand = command
            }
            if let args = lspOverride.args {
                lspArgs = args
            }
        }
        let tabWidth = overrides?.tabWidth ?? self.tabWidth
        let formatter = overrides?.formatter ?? self.formatter
        return EffectiveLanguageSettings(
            language: name,
            tabWidth: tabWidth,
            formatter: formatter,
            lspEnabled: lspEnabled,
            lspCommand: lspCommand,
            lspArgs: lspArgs
        )
    }

    /// Parses a single JSONC settings document strictly: comments and
    /// trailing commas are accepted, unknown keys and out-of-range values are
    /// errors carrying the layer name, key path and source span.
    public static func fromJSONC(_ text: String) throws -> Settings {
        var stack = SettingsStack()
        try stack.setUserText(text)
        return try stack.resolve()
    }

    /// Emits the JSON Schema (draft 2020-12) describing a settings file.
    public static func jsonSchema() -> JSONValue {
        buildJSONSchema()
    }

    /// Clamps the numeric fields a lenient parse can produce: zero tab widths
    /// become `MIN_TAB_WIDTH` and a non-positive/non-finite font size becomes
    /// the default.
    mutating func sanitizeNumericFields() {
        tabWidth = max(tabWidth, MIN_TAB_WIDTH)
        if !fontSize.isFinite || fontSize <= 0.0 {
            fontSize = Settings().fontSize
        }
        for key in languages.keys {
            if let tabWidth = languages[key]?.tabWidth {
                languages[key]?.tabWidth = max(tabWidth, MIN_TAB_WIDTH)
            }
        }
    }

    /// Normalises language keys to lower case, merging keys that differ only
    /// by case (later entry in sorted key order wins per field).
    mutating func normalizeLanguages(_ raw: [(String, LanguageOverride)]) {
        // `languages` was a BTreeMap in Rust, so iteration is in UTF-8 byte
        // order of the original keys.
        var taken = raw
        taken.sort { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        var merged: [String: LanguageOverride] = [:]
        for (name, overrides) in taken {
            let key = name.lowercased()
            if var existing = merged[key] {
                if overrides.tabWidth != nil {
                    existing.tabWidth = overrides.tabWidth
                }
                if overrides.formatter != nil {
                    existing.formatter = overrides.formatter
                }
                if overrides.lsp != nil {
                    existing.lsp = overrides.lsp
                }
                merged[key] = existing
            } else {
                merged[key] = overrides
            }
        }
        languages = merged
    }

    /// Parses a settings file leniently (legacy entry point). The input may
    /// be JSONC, but unknown keys are ignored and numeric fields are
    /// sanitised so they can never be zero or negative. New code should use
    /// `Settings.fromJSONC` or `SettingsStack` for precise span-carrying
    /// errors.
    public static func parseLegacy(_ json: String) throws -> Settings {
        let parsed: Spanned<JsoncValue>
        do {
            parsed = try JSONC.parse(json)
        } catch let error as JsoncError {
            throw LegacySettingsParseError(message: error.description)
        }
        guard case .object(let members) = parsed.value else {
            throw LegacySettingsParseError(
                message: "expected a settings object, found \(parsed.value.kindName)"
            )
        }
        var settings = Settings()
        var rawLanguages: [(String, LanguageOverride)] = []
        for member in members {
            switch member.key.value {
            case "tab_width":
                settings.tabWidth = try decodeLegacyU32(member.value, path: "tab_width")
            case "font_size":
                settings.fontSize = try decodeLegacyFloat(member.value, path: "font_size")
            case "theme":
                settings.theme = try decodeLegacyString(member.value, path: "theme")
            case "vim_mode":
                settings.vimMode = try decodeLegacyBool(member.value, path: "vim_mode")
            case "soft_wrap":
                settings.softWrap = try decodeLegacyBool(member.value, path: "soft_wrap")
            case "formatter":
                settings.formatter = try decodeLegacyOptionalString(member.value, path: "formatter")
            case "lsp":
                settings.lsp = try decodeLegacyLspSettings(member.value, path: "lsp")
            case "languages":
                rawLanguages = try decodeLegacyLanguages(member.value)
            default:
                // Unknown keys are ignored by the legacy decoder.
                break
            }
        }
        settings.normalizeLanguages(rawLanguages)
        settings.sanitizeNumericFields()
        return settings
    }

    /// Serialises the settings using the same field-skipping rules as the
    /// Rust serde model (absent optional fields and empty collections are
    /// omitted).
    public func toJSONValue() -> JSONValue {
        var object: [String: JSONValue] = [
            "tab_width": .int(Int64(tabWidth)),
            "font_size": .double(Double(fontSize)),
            "theme": .string(theme),
            "vim_mode": .bool(vimMode),
            "soft_wrap": .bool(softWrap),
        ]
        if let formatter {
            object["formatter"] = .string(formatter)
        }
        if let lsp {
            object["lsp"] = lsp.toJSONValue()
        }
        if !languages.isEmpty {
            var languageObject: [String: JSONValue] = [:]
            for (name, value) in languages {
                languageObject[name] = value.toJSONValue()
            }
            object["languages"] = .object(languageObject)
        }
        return .object(object)
    }

    /// Compact JSON text matching `toJSONValue`.
    public func jsonString() -> String {
        toJSONValue().jsonString()
    }
}

extension LspSettings {
    public func toJSONValue() -> JSONValue {
        var object: [String: JSONValue] = ["enabled": .bool(enabled)]
        if let command {
            object["command"] = .string(command)
        }
        if !args.isEmpty {
            object["args"] = .array(args.map { .string($0) })
        }
        return .object(object)
    }
}

extension LanguageOverride {
    public func toJSONValue() -> JSONValue {
        var object: [String: JSONValue] = [:]
        if let tabWidth {
            object["tab_width"] = .int(Int64(tabWidth))
        }
        if let formatter {
            object["formatter"] = .string(formatter)
        }
        if let lsp {
            object["lsp"] = lsp.toJSONValue()
        }
        return .object(object)
    }
}

extension LspOverride {
    public func toJSONValue() -> JSONValue {
        var object: [String: JSONValue] = [:]
        if let enabled {
            object["enabled"] = .bool(enabled)
        }
        if let command {
            object["command"] = .string(command)
        }
        if let args {
            object["args"] = .array(args.map { .string($0) })
        }
        return .object(object)
    }
}

/// Error thrown by the lenient `Settings.parseLegacy` decoder.
public struct LegacySettingsParseError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

// ---- lenient legacy decoding helpers --------------------------------------

private func legacyTypeError(_ path: String, _ expected: String, found value: JsoncValue) -> LegacySettingsParseError {
    LegacySettingsParseError(
        message: "invalid type for `\(path)`: expected \(expected), found \(value.kindName)"
    )
}

private func decodeLegacyBool(_ spanned: Spanned<JsoncValue>, path: String) throws -> Bool {
    guard let value = spanned.value.asBool else {
        throw legacyTypeError(path, "boolean", found: spanned.value)
    }
    return value
}

private func decodeLegacyString(_ spanned: Spanned<JsoncValue>, path: String) throws -> String {
    guard let value = spanned.value.asString else {
        throw legacyTypeError(path, "string", found: spanned.value)
    }
    return value
}

private func decodeLegacyOptionalString(
    _ spanned: Spanned<JsoncValue>,
    path: String
) throws -> String? {
    if case .null = spanned.value {
        return nil
    }
    return try decodeLegacyString(spanned, path: path)
}

private func decodeLegacyU32(_ spanned: Spanned<JsoncValue>, path: String) throws -> Int {
    guard let number = spanned.value.asNumber else {
        throw legacyTypeError(path, "u32", found: spanned.value)
    }
    // serde deserialises a JSON integer token into u32; fractional and
    // exponent forms are floating point values and are rejected.
    guard let value = Int64(number.raw) else {
        throw legacyTypeError(path, "u32", found: spanned.value)
    }
    guard value >= 0, value <= Int64(UInt32.max) else {
        throw LegacySettingsParseError(message: "invalid value for `\(path)`: \(number.raw)")
    }
    return Int(value)
}

private func decodeLegacyFloat(_ spanned: Spanned<JsoncValue>, path: String) throws -> Float {
    guard let number = spanned.value.asNumber else {
        throw legacyTypeError(path, "f32", found: spanned.value)
    }
    // `to_serde_value` degrades non-finite numbers to null, which then fails
    // to deserialise as f32.
    let rawIsInteger = Int64(number.raw) != nil || UInt64(number.raw) != nil
    if !rawIsInteger && !number.asF64().isFinite {
        throw legacyTypeError(path, "f32", found: .null)
    }
    return Float(number.asF64())
}

private func decodeLegacyStringArray(_ spanned: Spanned<JsoncValue>, path: String) throws -> [String] {
    guard let items = spanned.value.asArray else {
        throw legacyTypeError(path, "array of strings", found: spanned.value)
    }
    var out: [String] = []
    out.reserveCapacity(items.count)
    for (index, item) in items.enumerated() {
        guard let text = item.value.asString else {
            throw legacyTypeError("\(path)[\(index)]", "string", found: item.value)
        }
        out.append(text)
    }
    return out
}

private func decodeLegacyLspSettings(
    _ spanned: Spanned<JsoncValue>,
    path: String
) throws -> LspSettings? {
    if case .null = spanned.value {
        return nil
    }
    guard case .object(let members) = spanned.value else {
        throw legacyTypeError(path, "object", found: spanned.value)
    }
    var out = LspSettings()
    for member in members {
        let memberPath = path.isEmpty ? member.key.value : "\(path).\(member.key.value)"
        switch member.key.value {
        case "enabled":
            out.enabled = try decodeLegacyBool(member.value, path: memberPath)
        case "command":
            out.command = try decodeLegacyOptionalString(member.value, path: memberPath)
        case "args":
            out.args = try decodeLegacyStringArray(member.value, path: memberPath)
        default:
            break
        }
    }
    return out
}

private func decodeLegacyLspOverride(
    _ spanned: Spanned<JsoncValue>,
    path: String
) throws -> LspOverride? {
    if case .null = spanned.value {
        return nil
    }
    guard case .object(let members) = spanned.value else {
        throw legacyTypeError(path, "object", found: spanned.value)
    }
    var out = LspOverride()
    for member in members {
        let memberPath = "\(path).\(member.key.value)"
        switch member.key.value {
        case "enabled":
            if case .null = member.value.value {
                out.enabled = nil
            } else {
                out.enabled = try decodeLegacyBool(member.value, path: memberPath)
            }
        case "command":
            out.command = try decodeLegacyOptionalString(member.value, path: memberPath)
        case "args":
            if case .null = member.value.value {
                out.args = nil
            } else {
                out.args = try decodeLegacyStringArray(member.value, path: memberPath)
            }
        default:
            break
        }
    }
    return out
}

private func decodeLegacyLanguageOverride(
    _ spanned: Spanned<JsoncValue>,
    path: String
) throws -> LanguageOverride {
    guard case .object(let members) = spanned.value else {
        throw legacyTypeError(path, "object", found: spanned.value)
    }
    var out = LanguageOverride()
    for member in members {
        let memberPath = "\(path).\(member.key.value)"
        switch member.key.value {
        case "tab_width":
            if case .null = member.value.value {
                out.tabWidth = nil
            } else {
                out.tabWidth = try decodeLegacyU32(member.value, path: memberPath)
            }
        case "formatter":
            out.formatter = try decodeLegacyOptionalString(member.value, path: memberPath)
        case "lsp":
            out.lsp = try decodeLegacyLspOverride(member.value, path: memberPath)
        default:
            break
        }
    }
    return out
}

private func decodeLegacyLanguages(
    _ spanned: Spanned<JsoncValue>
) throws -> [(String, LanguageOverride)] {
    guard case .object(let members) = spanned.value else {
        throw legacyTypeError("languages", "map", found: spanned.value)
    }
    var out: [(String, LanguageOverride)] = []
    out.reserveCapacity(members.count)
    for member in members {
        let override = try decodeLegacyLanguageOverride(
            member.value,
            path: "languages.\(member.key.value)"
        )
        out.append((member.key.value, override))
    }
    return out
}

// ---- JSON Schema ----------------------------------------------------------

/// Emits the JSON Schema for a Kestrel settings file; see
/// `Settings.jsonSchema`.
public func jsonSchema() -> JSONValue {
    buildJSONSchema()
}

private func buildJSONSchema() -> JSONValue {
    let defaults = Settings()
    func object(_ pairs: [(String, JSONValue)]) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: pairs))
    }
    let nullableStrings: JSONValue = .array([.string("string"), .string("null")])
    let nullableIntegers: JSONValue = .array([.string("integer"), .string("null")])
    let nullableNumbers: JSONValue = .array([.string("number"), .string("null")])
    let nullableBooleans: JSONValue = .array([.string("boolean"), .string("null")])
    let nullableArrays: JSONValue = .array([.string("array"), .string("null")])
    let nullableObjects: JSONValue = .array([.string("object"), .string("null")])

    return object([
        ("$schema", .string("https://json-schema.org/draft/2020-12/schema")),
        ("$id", .string("https://kestrel.dev/schemas/settings.json")),
        ("title", .string("Kestrel Settings")),
        ("description", .string("Kestrel editor settings (JSONC: comments and trailing commas allowed). Layers merge defaults < user < project; null clears a lower layer's value.")),
        ("type", .string("object")),
        ("additionalProperties", .bool(false)),
        ("properties", object([
            ("tab_width", object([
                ("type", nullableIntegers),
                ("minimum", .int(Int64(MIN_TAB_WIDTH))),
                ("maximum", .int(Int64(MAX_TAB_WIDTH))),
                ("default", .int(Int64(defaults.tabWidth))),
                ("description", .string("Spaces per tab stop.")),
            ])),
            ("font_size", object([
                ("type", nullableNumbers),
                ("minimum", .double(Double(MIN_FONT_SIZE))),
                ("maximum", .double(Double(MAX_FONT_SIZE))),
                ("default", .double(Double(defaults.fontSize))),
                ("description", .string("Font size in points.")),
            ])),
            ("theme", object([
                ("type", nullableStrings),
                ("minLength", .int(1)),
                ("default", .string(defaults.theme)),
                ("description", .string("Theme name.")),
            ])),
            ("vim_mode", object([
                ("type", nullableBooleans),
                ("default", .bool(defaults.vimMode)),
                ("description", .string("Start in Vim mode.")),
            ])),
            ("soft_wrap", object([
                ("type", nullableBooleans),
                ("default", .bool(defaults.softWrap)),
                ("description", .string("Soft-wrap long lines.")),
            ])),
            ("formatter", object([
                ("type", nullableStrings),
                ("minLength", .int(1)),
                ("description", .string("Default formatter command, e.g. \"rustfmt\".")),
            ])),
            ("lsp", object([
                ("$ref", .string("#/$defs/lspSettingsOrNull")),
            ])),
            ("languages", object([
                ("type", nullableObjects),
                ("description", .string("Per-language overrides keyed by language name.")),
                ("additionalProperties", object([
                    ("$ref", .string("#/$defs/languageOverride")),
                ])),
            ])),
        ])),
        ("$defs", object([
            ("languageOverride", object([
                ("type", .string("object")),
                ("additionalProperties", .bool(false)),
                ("properties", object([
                    ("tab_width", object([
                        ("type", nullableIntegers),
                        ("minimum", .int(Int64(MIN_TAB_WIDTH))),
                        ("maximum", .int(Int64(MAX_TAB_WIDTH))),
                        ("description", .string("Tab width for this language.")),
                    ])),
                    ("formatter", object([
                        ("type", nullableStrings),
                        ("minLength", .int(1)),
                        ("description", .string("Formatter command for this language.")),
                    ])),
                    ("lsp", object([
                        ("$ref", .string("#/$defs/lspOverrideOrNull")),
                    ])),
                ])),
            ])),
            ("lspSettings", object([
                ("type", .string("object")),
                ("additionalProperties", .bool(false)),
                ("properties", object([
                    ("enabled", object([
                        ("type", nullableBooleans),
                        ("default", .bool(true)),
                        ("description", .string("Whether language servers run.")),
                    ])),
                    ("command", object([
                        ("type", nullableStrings),
                        ("minLength", .int(1)),
                        ("description", .string("Language server executable.")),
                    ])),
                    ("args", object([
                        ("type", nullableArrays),
                        ("items", object([("type", .string("string"))])),
                        ("description", .string("Arguments for the language server.")),
                    ])),
                ])),
            ])),
            ("lspSettingsOrNull", object([
                ("anyOf", .array([
                    object([("$ref", .string("#/$defs/lspSettings"))]),
                    object([("type", .string("null"))]),
                ])),
            ])),
            ("lspOverride", object([
                ("type", .string("object")),
                ("additionalProperties", .bool(false)),
                ("properties", object([
                    ("enabled", object([
                        ("type", nullableBooleans),
                        ("description", .string("Enable language servers for this language.")),
                    ])),
                    ("command", object([
                        ("type", nullableStrings),
                        ("minLength", .int(1)),
                        ("description", .string("Language server executable for this language.")),
                    ])),
                    ("args", object([
                        ("type", nullableArrays),
                        ("items", object([("type", .string("string"))])),
                        ("description", .string("Arguments replacing the top-level list for this language.")),
                    ])),
                ])),
            ])),
            ("lspOverrideOrNull", object([
                ("anyOf", .array([
                    object([("$ref", .string("#/$defs/lspOverride"))]),
                    object([("type", .string("null"))]),
                ])),
            ])),
        ])),
    ])
}


