// Shared LSP model types ported from the shapes used by core/crates/lsp.
import Foundation
import KestrelRemoteProto

// MARK: - Decode helpers

func jsonRequireObject(_ value: LspJSON, _ context: String) throws -> LspJSON {
    guard case .object = value else {
        throw LSPModelError.message("\(context): expected object")
    }
    return value
}

func jsonRequiredString(_ value: LspJSON, _ key: String, _ context: String) throws -> String {
    guard let raw = value.value(forKey: key) else {
        throw LSPModelError.message("\(context): missing field `\(key)`")
    }
    guard let string = raw.asString else {
        throw LSPModelError.message("\(context).\(key): expected string")
    }
    return string
}

func jsonOptionalString(_ value: LspJSON, _ key: String, _ context: String) throws -> String? {
    guard let raw = value.value(forKey: key) else { return nil }
    if raw.isNull { return nil }
    guard let string = raw.asString else {
        throw LSPModelError.message("\(context).\(key): expected string")
    }
    return string
}

func jsonRequiredInt(_ value: LspJSON, _ key: String, _ context: String) throws -> Int {
    guard let raw = value.value(forKey: key) else {
        throw LSPModelError.message("\(context): missing field `\(key)`")
    }
    guard let number = raw.asInt else {
        throw LSPModelError.message("\(context).\(key): expected integer")
    }
    return number
}

func jsonOptionalInt(_ value: LspJSON, _ key: String, _ context: String) throws -> Int? {
    guard let raw = value.value(forKey: key) else { return nil }
    if raw.isNull { return nil }
    guard let number = raw.asInt else {
        throw LSPModelError.message("\(context).\(key): expected integer")
    }
    return number
}

func jsonOptionalBool(_ value: LspJSON, _ key: String, _ context: String) throws -> Bool? {
    guard let raw = value.value(forKey: key) else { return nil }
    if raw.isNull { return nil }
    guard let flag = raw.asBool else {
        throw LSPModelError.message("\(context).\(key): expected boolean")
    }
    return flag
}

func jsonRequiredArray(_ value: LspJSON, _ key: String, _ context: String) throws -> [LspJSON] {
    guard let raw = value.value(forKey: key) else {
        throw LSPModelError.message("\(context): missing field `\(key)`")
    }
    guard let items = raw.asArray else {
        throw LSPModelError.message("\(context).\(key): expected array")
    }
    return items
}

func jsonOptionalArray(_ value: LspJSON, _ key: String, _ context: String) throws -> [LspJSON]? {
    guard let raw = value.value(forKey: key) else { return nil }
    if raw.isNull { return nil }
    guard let items = raw.asArray else {
        throw LSPModelError.message("\(context).\(key): expected array")
    }
    return items
}

func jsonOptionalObject(_ value: LspJSON, _ key: String, _ context: String) throws -> LspJSON? {
    guard let raw = value.value(forKey: key) else { return nil }
    if raw.isNull { return nil }
    guard case .object = raw else {
        throw LSPModelError.message("\(context).\(key): expected object")
    }
    return raw
}

// MARK: - Positions and ranges

/// Zero-based line and UTF-16 code-unit column, as on the LSP wire.
public struct Position: Hashable, Sendable, Comparable {
    public var line: Int
    public var character: Int

    public init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }

    public static func < (lhs: Position, rhs: Position) -> Bool {
        lhs.line != rhs.line ? lhs.line < rhs.line : lhs.character < rhs.character
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "Position")
        let line = try jsonRequiredInt(json, "line", "Position")
        let character = try jsonRequiredInt(json, "character", "Position")
        guard line >= 0, character >= 0 else {
            throw LSPModelError.message("Position: negative coordinates")
        }
        self.init(line: line, character: character)
    }

    public func toJSON() -> LspJSON {
        lspObject([("line", .int(Int64(line))), ("character", .int(Int64(character)))])
    }
}

/// An LSP `Range` value (named to avoid colliding with Swift's `Range`).
public struct LspRange: Hashable, Sendable {
    public var start: Position
    public var end: Position

    public init(start: Position, end: Position) {
        self.start = start
        self.end = end
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "Range")
        guard let startValue = json.value(forKey: "start"),
            let endValue = json.value(forKey: "end")
        else {
            throw LSPModelError.message("Range: missing start or end")
        }
        self.start = try Position(json: startValue)
        self.end = try Position(json: endValue)
    }

    public func toJSON() -> LspJSON {
        lspObject([("start", start.toJSON()), ("end", end.toJSON())])
    }
}

public struct Location: Equatable, Sendable {
    public var uri: String
    public var range: LspRange

    public init(uri: String, range: LspRange) {
        self.uri = uri
        self.range = range
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "Location")
        self.uri = try jsonRequiredString(json, "uri", "Location")
        guard let rangeValue = json.value(forKey: "range") else {
            throw LSPModelError.message("Location: missing range")
        }
        self.range = try LspRange(json: rangeValue)
    }

    public func toJSON() -> LspJSON {
        lspObject([("uri", .string(uri)), ("range", range.toJSON())])
    }
}

public struct LocationLink: Equatable, Sendable {
    public var originSelectionRange: LspRange?
    public var targetUri: String
    public var targetRange: LspRange
    public var targetSelectionRange: LspRange

    public init(
        originSelectionRange: LspRange?,
        targetUri: String,
        targetRange: LspRange,
        targetSelectionRange: LspRange
    ) {
        self.originSelectionRange = originSelectionRange
        self.targetUri = targetUri
        self.targetRange = targetRange
        self.targetSelectionRange = targetSelectionRange
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "LocationLink")
        if let origin = json.value(forKey: "originSelectionRange"), !origin.isNull {
            self.originSelectionRange = try LspRange(json: origin)
        } else {
            self.originSelectionRange = nil
        }
        self.targetUri = try jsonRequiredString(json, "targetUri", "LocationLink")
        guard let tr = json.value(forKey: "targetRange") else {
            throw LSPModelError.message("LocationLink: missing targetRange")
        }
        self.targetRange = try LspRange(json: tr)
        guard let sr = json.value(forKey: "targetSelectionRange") else {
            throw LSPModelError.message("LocationLink: missing targetSelectionRange")
        }
        self.targetSelectionRange = try LspRange(json: sr)
    }
}

// MARK: - Documents and edits

public struct TextDocumentIdentifier: Equatable, Sendable {
    public var uri: String
    public init(uri: String) { self.uri = uri }
    public func toJSON() -> LspJSON {
        lspObject([("uri", .string(uri))])
    }
}

public struct VersionedTextDocumentIdentifier: Equatable, Sendable {
    public var uri: String
    public var version: Int
    public init(uri: String, version: Int) {
        self.uri = uri
        self.version = version
    }
    public func toJSON() -> LspJSON {
        lspObject([("uri", .string(uri)), ("version", .int(Int64(version)))])
    }
}

public struct OptionalVersionedTextDocumentIdentifier: Equatable, Sendable {
    public var uri: String
    public var version: Int?
    public init(uri: String, version: Int?) {
        self.uri = uri
        self.version = version
    }
    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "OptionalVersionedTextDocumentIdentifier")
        self.uri = try jsonRequiredString(json, "uri", "OptionalVersionedTextDocumentIdentifier")
        self.version = try jsonOptionalInt(
            json, "version", "OptionalVersionedTextDocumentIdentifier")
    }
}

public struct TextEdit: Equatable, Sendable {
    public var range: LspRange
    public var newText: String

    public init(range: LspRange, newText: String) {
        self.range = range
        self.newText = newText
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "TextEdit")
        guard let rangeValue = json.value(forKey: "range") else {
            throw LSPModelError.message("TextEdit: missing range")
        }
        self.range = try LspRange(json: rangeValue)
        self.newText = try jsonRequiredString(json, "newText", "TextEdit")
    }

    public func toJSON() -> LspJSON {
        lspObject([("range", range.toJSON()), ("newText", .string(newText))])
    }
}

public struct InsertReplaceEdit: Equatable, Sendable {
    public var newText: String
    public var insert: LspRange
    public var replace: LspRange

    public init(newText: String, insert: LspRange, replace: LspRange) {
        self.newText = newText
        self.insert = insert
        self.replace = replace
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "InsertReplaceEdit")
        self.newText = try jsonRequiredString(json, "newText", "InsertReplaceEdit")
        guard let insertValue = json.value(forKey: "insert"),
            let replaceValue = json.value(forKey: "replace")
        else {
            throw LSPModelError.message("InsertReplaceEdit: missing insert or replace")
        }
        self.insert = try LspRange(json: insertValue)
        self.replace = try LspRange(json: replaceValue)
    }
}

public struct TextDocumentContentChangeEvent: Equatable, Sendable {
    public var range: LspRange?
    public var rangeLength: Int?
    public var text: String

    public init(range: LspRange?, rangeLength: Int? = nil, text: String) {
        self.range = range
        self.rangeLength = rangeLength
        self.text = text
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = []
        if let range {
            members.append(JSONMember(key: "range", value: range.toJSON()))
        }
        if let rangeLength {
            members.append(JSONMember(key: "rangeLength", value: .int(Int64(rangeLength))))
        }
        members.append(JSONMember(key: "text", value: .string(text)))
        return .object(members)
    }
}

public struct MarkupContent: Equatable, Sendable {
    public var kind: String
    public var value: String

    public init(kind: String, value: String) {
        self.kind = kind
        self.value = value
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "MarkupContent")
        let kind = try jsonRequiredString(json, "kind", "MarkupContent")
        guard kind == "markdown" || kind == "plaintext" else {
            throw LSPModelError.message("MarkupContent.kind: unknown variant `\(kind)`")
        }
        self.kind = kind
        self.value = try jsonRequiredString(json, "value", "MarkupContent")
    }

    public func toJSON() -> LspJSON {
        lspObject([("kind", .string(kind)), ("value", .string(value))])
    }
}

public enum Documentation: Equatable, Sendable {
    case string(String)
    case markupContent(MarkupContent)

    public init(json: LspJSON) throws {
        if let text = json.asString {
            self = .string(text)
            return
        }
        self = .markupContent(try MarkupContent(json: json))
    }

    public func toJSON() -> LspJSON {
        switch self {
        case .string(let text): return .string(text)
        case .markupContent(let content): return content.toJSON()
        }
    }
}

// MARK: - Server capabilities and initialize

public struct WorkspaceFolder: Equatable, Sendable {
    public var uri: String
    public var name: String
    public init(uri: String, name: String) {
        self.uri = uri
        self.name = name
    }
    public func toJSON() -> LspJSON {
        lspObject([("uri", .string(uri)), ("name", .string(name))])
    }
}

public struct ClientInfo: Equatable, Sendable {
    public var name: String
    public var version: String?
    public init(name: String, version: String? = nil) {
        self.name = name
        self.version = version
    }
    public func toJSON() -> LspJSON {
        var members: [JSONMember] = [JSONMember(key: "name", value: .string(name))]
        if let version {
            members.append(JSONMember(key: "version", value: .string(version)))
        }
        return .object(members)
    }
}

/// Raw client capabilities document (ordered JSON), matching what
/// `defaultClientCapabilities()` advertises on the wire.
public struct ClientCapabilities: Equatable, Sendable {
    public var raw: LspJSON

    public init(raw: LspJSON) {
        self.raw = raw
    }

    public subscript(key: String) -> LspJSON { raw[key] }

    public func toJSON() -> LspJSON { raw }
}

public struct InitializeParams: Equatable, Sendable {
    public var processId: Int?
    public var rootUri: String?
    public var rootPath: String?
    public var initializationOptions: LspJSON?
    public var capabilities: ClientCapabilities
    public var trace: String?
    public var workspaceFolders: [WorkspaceFolder]?
    public var clientInfo: ClientInfo?
    public var locale: String?

    public init(
        processId: Int? = nil,
        rootUri: String? = nil,
        rootPath: String? = nil,
        initializationOptions: LspJSON? = nil,
        capabilities: ClientCapabilities,
        trace: String? = nil,
        workspaceFolders: [WorkspaceFolder]? = nil,
        clientInfo: ClientInfo? = nil,
        locale: String? = nil
    ) {
        self.processId = processId
        self.rootUri = rootUri
        self.rootPath = rootPath
        self.initializationOptions = initializationOptions
        self.capabilities = capabilities
        self.trace = trace
        self.workspaceFolders = workspaceFolders
        self.clientInfo = clientInfo
        self.locale = locale
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = []
        if let processId {
            members.append(JSONMember(key: "processId", value: .int(Int64(processId))))
        }
        if let rootPath {
            members.append(JSONMember(key: "rootPath", value: .string(rootPath)))
        }
        if let rootUri {
            members.append(JSONMember(key: "rootUri", value: .string(rootUri)))
        }
        if let initializationOptions {
            members.append(JSONMember(key: "initializationOptions", value: initializationOptions))
        }
        members.append(JSONMember(key: "capabilities", value: capabilities.toJSON()))
        if let trace {
            members.append(JSONMember(key: "trace", value: .string(trace)))
        }
        if let workspaceFolders {
            members.append(
                JSONMember(
                    key: "workspaceFolders",
                    value: .array(workspaceFolders.map { $0.toJSON() })
                ))
        }
        if let clientInfo {
            members.append(JSONMember(key: "clientInfo", value: clientInfo.toJSON()))
        }
        if let locale {
            members.append(JSONMember(key: "locale", value: .string(locale)))
        }
        return .object(members)
    }
}

public struct ServerInfo: Equatable, Sendable {
    public var name: String
    public var version: String?

    public init(name: String, version: String? = nil) {
        self.name = name
        self.version = version
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "ServerInfo")
        self.name = try jsonRequiredString(json, "name", "ServerInfo")
        self.version = try jsonOptionalString(json, "version", "ServerInfo")
    }
}

public struct ServerCapabilities: Equatable, Sendable {
    public var raw: LspJSON

    public init(raw: LspJSON = .object([])) {
        self.raw = raw
    }

    public subscript(key: String) -> LspJSON { raw[key] }
}

public struct InitializeResult: Equatable, Sendable {
    public var capabilities: ServerCapabilities
    public var serverInfo: ServerInfo?

    public init(capabilities: ServerCapabilities, serverInfo: ServerInfo? = nil) {
        self.capabilities = capabilities
        self.serverInfo = serverInfo
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "InitializeResult")
        guard let capsValue = json.value(forKey: "capabilities") else {
            throw LSPModelError.message("InitializeResult: missing capabilities")
        }
        _ = try jsonRequireObject(capsValue, "InitializeResult.capabilities")
        self.capabilities = ServerCapabilities(raw: capsValue)
        if let info = json.value(forKey: "serverInfo"), !info.isNull {
            self.serverInfo = try ServerInfo(json: info)
        } else {
            self.serverInfo = nil
        }
    }
}

public enum TextDocumentSyncKind: Int, Equatable, Sendable {
    case none = 0
    case full = 1
    case incremental = 2

    init(json: LspJSON) throws {
        guard let raw = json.asInt, let kind = TextDocumentSyncKind(rawValue: raw) else {
            throw LSPModelError.message("TextDocumentSyncKind: invalid value")
        }
        self = kind
    }
}

public struct NegotiatedCapabilities: Equatable, Sendable {
    public var capabilities: ServerCapabilities
    public var serverInfo: ServerInfo?
    public var syncKind: TextDocumentSyncKind
    public var openClose: Bool
    public var saveIncludeText: Bool
    public var positionEncoding: String

    public init(
        capabilities: ServerCapabilities,
        serverInfo: ServerInfo?,
        syncKind: TextDocumentSyncKind,
        openClose: Bool,
        saveIncludeText: Bool,
        positionEncoding: String
    ) {
        self.capabilities = capabilities
        self.serverInfo = serverInfo
        self.syncKind = syncKind
        self.openClose = openClose
        self.saveIncludeText = saveIncludeText
        self.positionEncoding = positionEncoding
    }

    public static func fromResult(
        _ result: InitializeResult,
        offeredEncodings: [String]
    ) throws -> NegotiatedCapabilities {
        let caps = result.capabilities.raw
        let syncValue = caps.value(forKey: "textDocumentSync")
        let syncKind: TextDocumentSyncKind
        let openClose: Bool
        let saveIncludeText: Bool
        if let syncValue, !syncValue.isNull {
            if syncValue.asInt != nil {
                syncKind = try TextDocumentSyncKind(json: syncValue)
                openClose = true
                saveIncludeText = false
            } else if case .object = syncValue {
                if let change = syncValue.value(forKey: "change"), !change.isNull {
                    syncKind = try TextDocumentSyncKind(json: change)
                } else {
                    syncKind = .none
                }
                openClose =
                    try jsonOptionalBool(syncValue, "openClose", "TextDocumentSyncOptions") ?? false
                if let save = syncValue.value(forKey: "save"), !save.isNull {
                    if case .object = save {
                        saveIncludeText = (save["includeText"].asBool ?? false)
                    } else if save.asBool != nil {
                        saveIncludeText = false
                    } else {
                        throw LSPModelError.message("TextDocumentSyncOptions.save: invalid type")
                    }
                } else {
                    saveIncludeText = false
                }
            } else {
                throw LSPModelError.message("textDocumentSync: invalid type")
            }
        } else {
            syncKind = .none
            openClose = true
            saveIncludeText = false
        }
        let picked: String?
        if let encoding = caps.value(forKey: "positionEncoding"), !encoding.isNull {
            guard let text = encoding.asString else {
                throw LSPModelError.message("positionEncoding: expected string")
            }
            picked = text
        } else {
            picked = nil
        }
        return NegotiatedCapabilities(
            capabilities: result.capabilities,
            serverInfo: result.serverInfo,
            syncKind: syncKind,
            openClose: openClose,
            saveIncludeText: saveIncludeText,
            positionEncoding: negotiatePositionEncoding(
                offered: offeredEncodings,
                serverPick: picked
            )
        )
    }
}

/// Picks the session position encoding: UTF-16 is mandatory and the
/// fallback for anything the client did not offer.
public func negotiatePositionEncoding(
    offered: [String],
    serverPick: String?
) -> String {
    guard let pick = serverPick else { return "utf-16" }
    if pick == "utf-16" || offered.contains(pick) {
        return pick
    }
    return "utf-16"
}

/// Validates a URI the way `lsp-types::Uri::from_str` accepts one: a
/// non-empty scheme followed by `:` and no whitespace/control characters.
public func isValidLspUri(_ uri: String) -> Bool {
    guard !uri.isEmpty else { return false }
    for scalar in uri.unicodeScalars {
        if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
            return false
        }
    }
    guard let colon = uri.firstIndex(of: ":") else { return false }
    let scheme = uri[..<colon]
    guard !scheme.isEmpty else { return false }
    var first = true
    for scalar in scheme.unicodeScalars {
        let v = scalar.value
        if first {
            guard (v >= 65 && v <= 90) || (v >= 97 && v <= 122) else { return false }
            first = false
        } else {
            let ok =
                (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
                || (v >= 48 && v <= 57) || v == 43 || v == 45 || v == 46
            guard ok else { return false }
        }
    }
    return true
}
