// Layered settings: coded defaults < user < project, with per-language
// overrides and atomic live reload.
//
// Merge rules, applied from the lowest layer up:
// * objects merge key by key (deep merge);
// * scalars and arrays replace wholesale (arrays never concatenate);
// * a `null` value clears the key, falling back to the layer below (or to
//   the coded default);
// * language names under `languages` are case-insensitive and stored
//   lower-cased.
//
// Every layer is validated on its own as it is loaded — unknown keys, wrong
// types and out-of-range values are errors even when a higher layer would
// have shadowed them — and errors name the layer, the dotted key path and the
// exact source span.
//
// Port of `core/crates/settings/src/layers.rs`.

import Foundation

/// Which file-backed layer `SettingsStack.reloadFile` targets.
public enum LayerKind: Equatable, Sendable {
    /// The user's settings file.
    case user
    /// The project's (per-worktree) settings file.
    case project

    /// Short name used in error messages (`"user"` / `"project"`).
    public var name: String {
        switch self {
        case .user: return "user"
        case .project: return "project"
        }
    }
}

/// The category of a `SettingsError`.
public enum SettingsErrorKind: Equatable, Sendable {
    /// The layer is not valid JSONC.
    case parse
    /// A key that does not exist at that level of the settings tree.
    case unknownKey
    /// A value of the wrong JSON type for its setting.
    case typeMismatch(expected: String, found: String)
    /// A value of the right type but outside the accepted range.
    case invalidValue
    /// Reading a layer file failed.
    case io
}

/// An error in a settings layer, with enough context to underline the
/// offending text in an editor: which layer, which key path, and the exact
/// source span (byte offsets plus 1-based line/column).
public struct SettingsError: Error, Equatable, CustomStringConvertible, LocalizedError, Sendable {
    /// The category of the failure.
    public var kind: SettingsErrorKind
    /// Layer the error came from: `"user"`, `"project"`, a file path, or
    /// `"defaults"`.
    public var layer: String
    /// Dotted key path, e.g. `"languages.rust.tab_width"`; `"$"` for the
    /// document root.
    public var path: String
    /// Where in the layer file the problem is, when it has a source location.
    public var span: Span?
    /// Human-readable explanation.
    public var message: String

    public init(
        kind: SettingsErrorKind,
        layer: String,
        path: String,
        span: Span?,
        message: String
    ) {
        self.kind = kind
        self.layer = layer
        self.path = path
        // An UNKNOWN span means "no source location".
        if let span, span.isKnown {
            self.span = span
        } else {
            self.span = nil
        }
        self.message = message
    }

    init(kind: SettingsErrorKind, layer: String, path: String, span: Span, message: String) {
        self.kind = kind
        self.layer = layer
        self.path = path
        self.span = span.isKnown ? span : nil
        self.message = message
    }

    static func parseError(layer: String, error: JsoncError) -> SettingsError {
        SettingsError(
            kind: .parse,
            layer: layer,
            path: "$",
            span: error.span(),
            message: error.message()
        )
    }

    /// 1-based line of the error in its layer file, if known.
    public func line() -> Int? {
        span.flatMap { $0.isKnown ? $0.startLine : nil }
    }

    /// 1-based column (in chars) of the error in its layer file, if known.
    public func column() -> Int? {
        span.flatMap { $0.isKnown ? $0.startCol : nil }
    }

    public var description: String {
        if let line = line(), let column = column() {
            return "\(layer): \(path) at line \(line) column \(column): \(message)"
        }
        return "\(layer): \(path): \(message)"
    }

    public var errorDescription: String? { description }
}

/// The outcome of an atomic live reload: the newly resolved settings plus the
/// effective keys whose values changed (sorted, dotted paths like
/// `"tab_width"` or `"languages.rust.formatter"`).
public struct ReloadReport: Equatable, Sendable {
    /// Effective settings after the reload.
    public var settings: Settings
    /// Sorted dotted paths whose effective values changed.
    public var changedKeys: [String]

    public init(settings: Settings, changedKeys: [String]) {
        self.settings = settings
        self.changedKeys = changedKeys
    }
}

private struct ParsedLayer: Equatable, Sendable {
    var name: String
    var text: String
    var root: Spanned<JsoncValue>
}

/// A stack of settings layers: coded defaults under an optional user layer
/// under an optional project layer. Loading a layer validates it immediately
/// and leaves the previous layer in place on error.
public struct SettingsStack: Sendable {
    private let defaultSettings: Settings
    private var user: ParsedLayer?
    private var project: ParsedLayer?

    /// An empty stack: only the coded `Settings()` layer.
    public init() {
        self.init(defaults: Settings())
    }

    /// A stack whose bottom layer is `defaults` instead of `Settings()`.
    public init(defaults: Settings) {
        self.defaultSettings = defaults
        self.user = nil
        self.project = nil
    }

    /// The coded bottom layer of this stack.
    public var defaults: Settings { defaultSettings }

    /// The current user-layer source text, if one is loaded.
    public var userText: String? { user?.text }

    /// The current project-layer source text, if one is loaded.
    public var projectText: String? { project?.text }

    /// Loads (or replaces) the user layer from JSONC text. The layer is parsed
    /// and validated eagerly; on error the previous user layer is kept.
    public mutating func setUserText(_ text: String) throws {
        try setLayer(kind: .user, name: "user", text: text)
    }

    /// Loads (or replaces) the project layer from JSONC text; see
    /// `setUserText`.
    public mutating func setProjectText(_ text: String) throws {
        try setLayer(kind: .project, name: "project", text: text)
    }

    private mutating func setLayer(kind: LayerKind, name: String, text: String) throws {
        let layer = try parseAndValidate(name: name, text: text, defaults: defaultSettings)
        switch kind {
        case .user:
            user = layer
        case .project:
            project = layer
        }
    }

    /// Merges all layers over the defaults and decodes the result. Layers were
    /// validated when loaded, so this fails only if the coded defaults
    /// themselves are out of range.
    public func resolve() throws -> Settings {
        var merged: MergedNode?
        for layer in [user, project] {
            guard let layer else { continue }
            let node = nodeFrom(layer: layer.name, spanned: layer.root, path: "")
            if let base = merged {
                if let combined = mergeNodes(base: base, overlay: node) {
                    merged = combined
                } else {
                    merged = nodeFrom(layer: layer.name, spanned: layer.root, path: "")
                }
            } else {
                merged = node
            }
        }
        guard let merged else {
            return defaultSettings
        }
        return try decodeRoot(node: pruneNulls(merged), defaults: defaultSettings)
    }

    /// The effective settings for `language` after resolving all layers.
    public func effectiveForLanguage(_ language: String) throws -> EffectiveLanguageSettings {
        try resolve().forLanguage(language)
    }

    /// Atomically replaces the user layer with new JSONC text (live reload):
    /// the candidate stack is fully resolved first, and the layer is swapped
    /// in only on success.
    public mutating func reloadUserText(_ text: String) throws -> ReloadReport {
        try reload(kind: .user, name: "user", text: text)
    }

    /// Atomically replaces the project layer; see `reloadUserText`.
    public mutating func reloadProjectText(_ text: String) throws -> ReloadReport {
        try reload(kind: .project, name: "project", text: text)
    }

    private mutating func reload(
        kind: LayerKind,
        name: String,
        text: String
    ) throws -> ReloadReport {
        let oldFlat: [String: String]
        if let resolved = try? resolve() {
            oldFlat = flatten(resolved)
        } else {
            oldFlat = flatten(defaultSettings)
        }
        var candidate = self
        try candidate.setLayer(kind: kind, name: name, text: text)
        let settings = try candidate.resolve()
        let newFlat = flatten(settings)
        let changedKeys = diffFlat(old: oldFlat, new: newFlat)
        self = candidate
        return ReloadReport(settings: settings, changedKeys: changedKeys)
    }

    /// Reads a layer file from disk and atomically reloads it; see
    /// `reloadUserText`. File contents are treated as untrusted syntax.
    /// Errors name the file path as the layer.
    public mutating func reloadFile(kind: LayerKind, path: String) throws -> ReloadReport {
        let name = path
        let text: String
        do {
            text = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw SettingsError(
                kind: .io,
                layer: name,
                path: "$",
                span: nil,
                message: "failed to read settings file `\(path)`: \(error.localizedDescription)"
            )
        }
        return try reload(kind: kind, name: name, text: text)
    }
}

private func parseAndValidate(
    name: String,
    text: String,
    defaults: Settings
) throws -> ParsedLayer {
    let root: Spanned<JsoncValue>
    do {
        root = try JSONC.parse(text)
    } catch let error as JsoncError {
        throw SettingsError.parseError(layer: name, error: error)
    } catch {
        throw SettingsError(
            kind: .parse,
            layer: name,
            path: "$",
            span: nil,
            message: "\(error)"
        )
    }
    let layer = ParsedLayer(name: name, text: text, root: root)
    // Validate this layer on its own (over the coded defaults) so its errors
    // surface with its own name/spans even if a higher layer would shadow the
    // offending value.
    let node = pruneNulls(nodeFrom(layer: layer.name, spanned: layer.root, path: ""))
    _ = try decodeRoot(node: node, defaults: defaults)
    return layer
}

// ---- merged tree (provenance-carrying) ------------------------------------

private enum MergedValue {
    /// `null`: clears the key during a merge and is pruned before decoding,
    /// so decoders only ever meet it inside arrays.
    case null
    case bool(Bool)
    case number(JsoncNumber)
    case text(String)
    case array([MergedNode])
    case object([MergedMember])
}

private struct MergedMember {
    var key: String
    var keyLayer: String
    var keySpan: Span
    var value: MergedNode
}

private struct MergedNode {
    var layer: String
    var span: Span
    var value: MergedValue

    var kindName: String {
        switch value {
        case .null: return "null"
        case .bool: return "boolean"
        case .number: return "number"
        case .text: return "string"
        case .array: return "array"
        case .object: return "object"
        }
    }

    func typeError(path: String, expected: String) -> SettingsError {
        SettingsError(
            kind: .typeMismatch(expected: expected, found: kindName),
            layer: layer,
            path: path,
            span: span,
            message: "expected \(expected), found \(kindName)"
        )
    }
}

private func isNullMerged(_ node: MergedNode) -> Bool {
    if case .null = node.value { return true }
    return false
}

private func joinPath(_ parent: String, _ key: String) -> String {
    parent.isEmpty ? key : "\(parent).\(key)"
}

/// Converts a parsed layer into a merged-tree node, lower-casing the keys one
/// level under `languages` (which are case-insensitive) and deep-merging any
/// duplicates that case-folding creates.
private func nodeFrom(
    layer: String,
    spanned: Spanned<JsoncValue>,
    path: String
) -> MergedNode {
    let value: MergedValue
    switch spanned.value {
    case .null:
        value = .null
    case .bool(let b):
        value = .bool(b)
    case .number(let n):
        value = .number(n)
    case .string(let s):
        value = .text(s)
    case .array(let items):
        value = .array(items.enumerated().map { index, item in
            nodeFrom(layer: layer, spanned: item, path: "\(path)[\(index)]")
        })
    case .object(let members):
        let foldCase = path == "languages"
        var mergedMembers: [MergedMember] = []
        mergedMembers.reserveCapacity(members.count)
        for member in members {
            let keyText = foldCase ? member.key.value.lowercased() : member.key.value
            let childPath = joinPath(path, keyText)
            let node = nodeFrom(layer: layer, spanned: member.value, path: childPath)
            if foldCase,
               let index = mergedMembers.firstIndex(where: { $0.key == keyText }) {
                mergedMembers[index].keySpan = member.key.span
                mergedMembers[index].keyLayer = layer
                if let merged = mergeNodes(base: mergedMembers[index].value, overlay: node) {
                    mergedMembers[index].value = merged
                } else {
                    mergedMembers[index].value = nullNode(layer: layer, span: member.value.span)
                }
                continue
            }
            mergedMembers.append(
                MergedMember(
                    key: keyText,
                    keyLayer: layer,
                    keySpan: member.key.span,
                    value: node
                )
            )
        }
        value = .object(mergedMembers)
    }
    return MergedNode(layer: layer, span: spanned.span, value: value)
}

private func nullNode(layer: String, span: Span) -> MergedNode {
    MergedNode(layer: layer, span: span, value: .null)
}

/// Deep merge: `overlay` wins, except that a `null` overlay is transparent —
/// it reveals the base value (clearing only this layer's contribution).
/// Objects merge member by member; everything else replaces.
private func mergeNodes(base: MergedNode, overlay: MergedNode) -> MergedNode? {
    if isNullMerged(overlay) {
        return base
    }
    let overlayLayer = overlay.layer
    let overlaySpan = overlay.span
    if case .object(var result) = base.value, case .object(let overlayMembers) = overlay.value {
        for member in overlayMembers {
            if isNullMerged(member.value) {
                // Transparent: keep the base member (if any) untouched.
                continue
            }
            if let index = result.firstIndex(where: { $0.key == member.key }) {
                let oldLayer = result[index].value.layer
                let oldSpan = result[index].value.span
                result[index].keyLayer = member.keyLayer
                result[index].keySpan = member.keySpan
                let old = result[index].value
                result[index].value = mergeNodes(base: old, overlay: member.value)
                    ?? nullNode(layer: oldLayer, span: oldSpan)
            } else {
                result.append(member)
            }
        }
        result.removeAll { isNullMerged($0.value) }
        return MergedNode(
            layer: overlayLayer,
            span: overlaySpan,
            value: .object(result)
        )
    }
    return MergedNode(layer: overlayLayer, span: overlaySpan, value: overlay.value)
}

/// Removes object members whose value is `null` (recursively), which is how a
/// lone layer expresses "fall back to the layer below".
private func pruneNulls(_ node: MergedNode) -> MergedNode {
    switch node.value {
    case .object(let members):
        let pruned = members
            .filter { !isNullMerged($0.value) }
            .map { member in
                MergedMember(
                    key: member.key,
                    keyLayer: member.keyLayer,
                    keySpan: member.keySpan,
                    value: pruneNulls(member.value)
                )
            }
        return MergedNode(layer: node.layer, span: node.span, value: .object(pruned))
    case .array(let items):
        return MergedNode(
            layer: node.layer,
            span: node.span,
            value: .array(items.map { pruneNulls($0) })
        )
    default:
        return node
    }
}

// ---- decoding the merged tree into Settings -------------------------------

private let TOP_LEVEL_KEYS: [String] = [
    "tab_width",
    "font_size",
    "theme",
    "vim_mode",
    "soft_wrap",
    "formatter",
    "lsp",
    "languages",
]
private let LANGUAGE_KEYS: [String] = ["tab_width", "formatter", "lsp"]
private let LSP_KEYS: [String] = ["enabled", "command", "args"]

/// Defence-in-depth for the decode matches below: `checkUnknown` has already
/// rejected unknown keys, but if the allow-lists and the match arms ever
/// diverge, user config must surface as an error naming the key.
private func unknownKeyError(member: MergedMember, path: String) -> SettingsError {
    SettingsError(
        kind: .unknownKey,
        layer: member.keyLayer,
        path: path,
        span: member.keySpan,
        message: "unknown setting `\(member.key)`"
    )
}

private func decodeRoot(node root: MergedNode, defaults: Settings) throws -> Settings {
    let members = try expectObject(root, path: "$")
    try checkUnknown(members: members, allowed: TOP_LEVEL_KEYS, parentPath: "")
    var out = defaults
    for member in members {
        let path = member.key
        switch member.key {
        case "tab_width":
            out.tabWidth = try decodeTabWidth(member.value, path: path)
        case "font_size":
            out.fontSize = try decodeFontSize(member.value, path: path)
        case "theme":
            out.theme = try decodeNonEmptyString(member.value, path: path, what: "theme")
        case "vim_mode":
            out.vimMode = try decodeBool(member.value, path: path)
        case "soft_wrap":
            out.softWrap = try decodeBool(member.value, path: path)
        case "formatter":
            out.formatter = try decodeNonEmptyString(member.value, path: path, what: "formatter")
        case "lsp":
            out.lsp = try decodeLspSettings(
                member.value,
                path: path,
                base: out.lsp ?? LspSettings()
            )
        case "languages":
            try decodeLanguages(member.value, path: path, out: &out)
        default:
            throw unknownKeyError(member: member, path: path)
        }
    }
    return out
}

private func expectObject(_ node: MergedNode, path: String) throws -> [MergedMember] {
    if case .object(let members) = node.value {
        return members
    }
    throw node.typeError(path: path, expected: "object")
}

private func checkUnknown(
    members: [MergedMember],
    allowed: [String],
    parentPath: String
) throws {
    for member in members {
        if !allowed.contains(member.key) {
            let path = joinPath(parentPath, member.key)
            let suggestion = suggest(key: member.key, allowed: allowed)
            let message: String
            if let suggestion {
                message = "unknown setting `\(member.key)`; did you mean `\(suggestion)`?"
            } else {
                message = "unknown setting `\(member.key)`"
            }
            throw SettingsError(
                kind: .unknownKey,
                layer: member.keyLayer,
                path: path,
                span: member.keySpan,
                message: message
            )
        }
    }
}

/// Nearest allowed key by Levenshtein distance (≤ 2), for "did you mean".
private func suggest(key: String, allowed: [String]) -> String? {
    var best: (candidate: String, distance: Int)?
    for candidate in allowed {
        let distance = levenshtein(key, candidate)
        let keyLength = key.utf8.count
        let candidateLength = candidate.utf8.count
        let qualifies = distance <= 2
            || (keyLength >= 3 && candidate.hasPrefix(key))
            || (candidateLength >= 3 && key.hasPrefix(candidate))
        if qualifies && (best == nil || distance < best!.distance) {
            best = (candidate, distance)
        }
    }
    return best?.candidate
}

private func levenshtein(_ a: String, _ b: String) -> Int {
    let aChars = Array(a.unicodeScalars)
    let bChars = Array(b.unicodeScalars)
    var prev = Array(0...bChars.count)
    var cur = Array(repeating: 0, count: bChars.count + 1)
    for (i, ca) in aChars.enumerated() {
        cur[0] = i + 1
        for (j, cb) in bChars.enumerated() {
            let cost = ca == cb ? 0 : 1
            cur[j + 1] = min(prev[j + 1] + 1, min(cur[j] + 1, prev[j] + cost))
        }
        swap(&prev, &cur)
    }
    return prev[bChars.count]
}

private func decodeBool(_ node: MergedNode, path: String) throws -> Bool {
    if case .bool(let b) = node.value {
        return b
    }
    throw node.typeError(path: path, expected: "boolean")
}

private func decodeNonEmptyString(
    _ node: MergedNode,
    path: String,
    what: String
) throws -> String {
    if case .text(let s) = node.value {
        if s.isEmpty {
            throw SettingsError(
                kind: .invalidValue,
                layer: node.layer,
                path: path,
                span: node.span,
                message: "\(what) must not be empty"
            )
        }
        return s
    }
    throw node.typeError(path: path, expected: "string")
}

private func decodeNumber(_ node: MergedNode, path: String) throws -> JsoncNumber {
    if case .number(let n) = node.value {
        return n
    }
    throw node.typeError(path: path, expected: "number")
}

private func decodeTabWidth(_ node: MergedNode, path: String) throws -> Int {
    let number = try decodeNumber(node, path: path)
    if let value = number.asI64() {
        if value >= Int64(MIN_TAB_WIDTH) && value <= Int64(MAX_TAB_WIDTH) {
            return Int(value)
        }
        throw SettingsError(
            kind: .invalidValue,
            layer: node.layer,
            path: path,
            span: node.span,
            message: "tab_width must be between \(MIN_TAB_WIDTH) and \(MAX_TAB_WIDTH), found \(value)"
        )
    }
    throw SettingsError(
        kind: .invalidValue,
        layer: node.layer,
        path: path,
        span: node.span,
        message: "tab_width must be an integer, found \(number.raw)"
    )
}

private func rustFloat(_ value: Float) -> String {
    if value.isFinite && value == value.rounded() {
        return String(Int(value))
    }
    return String(value)
}

private func decodeFontSize(_ node: MergedNode, path: String) throws -> Float {
    let number = try decodeNumber(node, path: path)
    let value = Float(number.asF64())
    if value.isFinite && value >= MIN_FONT_SIZE && value <= MAX_FONT_SIZE {
        return value
    }
    throw SettingsError(
        kind: .invalidValue,
        layer: node.layer,
        path: path,
        span: node.span,
        message: "font_size must be between \(rustFloat(MIN_FONT_SIZE)) and \(rustFloat(MAX_FONT_SIZE)), found \(number.raw)"
    )
}

private func decodeStringList(_ node: MergedNode, path: String) throws -> [String] {
    guard case .array(let items) = node.value else {
        throw node.typeError(path: path, expected: "array of strings")
    }
    var out: [String] = []
    out.reserveCapacity(items.count)
    for (index, item) in items.enumerated() {
        let itemPath = "\(path)[\(index)]"
        if case .text(let s) = item.value {
            out.append(s)
        } else {
            throw item.typeError(path: itemPath, expected: "string")
        }
    }
    return out
}

private func decodeLspSettings(
    _ node: MergedNode,
    path: String,
    base: LspSettings
) throws -> LspSettings {
    let members = try expectObject(node, path: path)
    try checkUnknown(members: members, allowed: LSP_KEYS, parentPath: path)
    var out = base
    for member in members {
        let memberPath = joinPath(path, member.key)
        switch member.key {
        case "enabled":
            out.enabled = try decodeBool(member.value, path: memberPath)
        case "command":
            out.command = try decodeNonEmptyString(
                member.value,
                path: memberPath,
                what: "lsp.command"
            )
        case "args":
            out.args = try decodeStringList(member.value, path: memberPath)
        default:
            throw unknownKeyError(member: member, path: memberPath)
        }
    }
    return out
}

private func decodeLspOverride(_ node: MergedNode, path: String) throws -> LspOverride {
    let members = try expectObject(node, path: path)
    try checkUnknown(members: members, allowed: LSP_KEYS, parentPath: path)
    var out = LspOverride()
    for member in members {
        let memberPath = joinPath(path, member.key)
        switch member.key {
        case "enabled":
            out.enabled = try decodeBool(member.value, path: memberPath)
        case "command":
            out.command = try decodeNonEmptyString(
                member.value,
                path: memberPath,
                what: "lsp.command"
            )
        case "args":
            out.args = try decodeStringList(member.value, path: memberPath)
        default:
            throw unknownKeyError(member: member, path: memberPath)
        }
    }
    return out
}

private func decodeLanguages(
    _ node: MergedNode,
    path: String,
    out: inout Settings
) throws {
    let members = try expectObject(node, path: path)
    for member in members {
        let name = member.key
        let invalidName = name.isEmpty || name.unicodeScalars.contains { scalar in
            scalar.properties.isWhitespace || scalar.properties.generalCategory == .control
        }
        if invalidName {
            throw SettingsError(
                kind: .invalidValue,
                layer: member.keyLayer,
                path: path,
                span: member.keySpan,
                message: "invalid language name `\(name)`: names must be non-empty and contain no whitespace"
            )
        }
        let langPath = joinPath(path, name)
        let langMembers = try expectObject(member.value, path: langPath)
        try checkUnknown(members: langMembers, allowed: LANGUAGE_KEYS, parentPath: langPath)
        // Start from any coded-default override for this language.
        var language = out.languages[name] ?? LanguageOverride()
        for lm in langMembers {
            let memberPath = joinPath(langPath, lm.key)
            switch lm.key {
            case "tab_width":
                language.tabWidth = try decodeTabWidth(lm.value, path: memberPath)
            case "formatter":
                language.formatter = try decodeNonEmptyString(
                    lm.value,
                    path: memberPath,
                    what: "formatter"
                )
            case "lsp":
                language.lsp = try decodeLspOverride(lm.value, path: memberPath)
            default:
                throw unknownKeyError(member: lm, path: memberPath)
            }
        }
        out.languages[name] = language
    }
}

// ---- live-reload diffing ---------------------------------------------------

/// Flattens effective settings to dotted-path → rendered value. Optional
/// fields appear only when set, so gaining/losing them shows up as a key
/// appearing/disappearing in the diff.
private func flatten(_ settings: Settings) -> [String: String] {
    var flat: [String: String] = [:]
    flat["tab_width"] = String(settings.tabWidth)
    flat["font_size"] = String(settings.fontSize)
    flat["theme"] = settings.theme
    flat["vim_mode"] = settings.vimMode ? "true" : "false"
    flat["soft_wrap"] = settings.softWrap ? "true" : "false"
    if let formatter = settings.formatter {
        flat["formatter"] = formatter
    }
    if let lsp = settings.lsp {
        flat["lsp.enabled"] = lsp.enabled ? "true" : "false"
        if let command = lsp.command {
            flat["lsp.command"] = command
        }
        flat["lsp.args"] = debugString(lsp.args)
    }
    for (name, language) in settings.languages {
        let base = "languages.\(name)"
        if let tabWidth = language.tabWidth {
            flat["\(base).tab_width"] = String(tabWidth)
        }
        if let formatter = language.formatter {
            flat["\(base).formatter"] = formatter
        }
        if let lsp = language.lsp {
            if let enabled = lsp.enabled {
                flat["\(base).lsp.enabled"] = enabled ? "true" : "false"
            }
            if let command = lsp.command {
                flat["\(base).lsp.command"] = command
            }
            if let args = lsp.args {
                flat["\(base).lsp.args"] = debugString(args)
            }
        }
    }
    return flat
}

/// Deterministic debug rendering of a string array, mirroring Rust's
/// `format!("{:?}", Vec<String>)`.
private func debugString(_ items: [String]) -> String {
    "[" + items.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
}

private func diffFlat(old: [String: String], new: [String: String]) -> [String] {
    var keys = Set(old.keys)
    keys.formUnion(new.keys)
    return keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        .filter { old[$0] != new[$0] }
}
