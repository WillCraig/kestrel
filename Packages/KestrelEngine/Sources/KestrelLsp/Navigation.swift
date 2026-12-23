// Ported from core/crates/lsp/src/navigation.rs
// Navigation requests: definition, references, hover, symbols, rename.
import Foundation
import KestrelRemoteProto

/// Something that can send one LSP request and await its raw result.
public protocol LspRequester {
    func requestValue(method: String, params: LspJSON, timeout: Duration) async throws -> LspJSON
}

extension LspClient: LspRequester {
    public func requestValue(
        method: String,
        params: LspJSON,
        timeout: Duration
    ) async throws -> LspJSON {
        try await request(method: method, params: params, timeout: timeout)
    }
}

public enum NavigationFeature: CaseIterable, Equatable, Hashable, Sendable, CustomStringConvertible
{
    case definition
    case declaration
    case typeDefinition
    case implementation
    case references
    case hover
    case signatureHelp
    case documentSymbol
    case workspaceSymbol
    case rename
    case prepareRename

    public var method: String {
        switch self {
        case .definition: return "textDocument/definition"
        case .declaration: return "textDocument/declaration"
        case .typeDefinition: return "textDocument/typeDefinition"
        case .implementation: return "textDocument/implementation"
        case .references: return "textDocument/references"
        case .hover: return "textDocument/hover"
        case .signatureHelp: return "textDocument/signatureHelp"
        case .documentSymbol: return "textDocument/documentSymbol"
        case .workspaceSymbol: return "workspace/symbol"
        case .rename: return "textDocument/rename"
        case .prepareRename: return "textDocument/prepareRename"
        }
    }

    public var description: String { method }
}

public enum NavigationError: Error, Equatable, CustomStringConvertible {
    case unsupported(feature: NavigationFeature, reason: String)
    case lsp(LspError)
    case invalidUri(String)
    case invalidName(String)
    case invalidWorkspaceEdit(String)
    case deserialization(feature: NavigationFeature, message: String)
    case serialization(String)

    public var description: String {
        switch self {
        case .unsupported(let feature, let reason):
            return "\(feature) is not supported by this server: \(reason)"
        case .lsp(let error):
            return "\(error)"
        case .invalidUri(let uri):
            return "invalid URI: \(uri)"
        case .invalidName(let name):
            return "invalid new name: \"\(name)\""
        case .invalidWorkspaceEdit(let message):
            return "invalid workspace edit: \(message)"
        case .deserialization(let feature, let message):
            return "\(feature) response could not be read: \(message)"
        case .serialization(let message):
            return "serialization failed: \(message)"
        }
    }
}

private func mapLspError(feature: NavigationFeature, _ error: LspError) -> NavigationError {
    if case .rpc(let code, _, _) = error, code == ERROR_METHOD_NOT_FOUND {
        return .unsupported(feature: feature, reason: "server replied method not found")
    }
    return .lsp(error)
}

private func boolOrOptions(_ value: LspJSON?) -> Bool {
    guard let value, !value.isNull else { return false }
    switch value {
    case .bool(let flag): return flag
    case .object: return true
    default: return false
    }
}

/// Whether `capabilities` advertises `feature`.
public func providerSupported(_ capabilities: ServerCapabilities, _ feature: NavigationFeature)
    -> Bool
{
    let raw = capabilities.raw
    switch feature {
    case .hover:
        return boolOrOptions(raw.value(forKey: "hoverProvider"))
    case .signatureHelp:
        if let value = raw.value(forKey: "signatureHelpProvider"), case .object = value {
            return true
        }
        return false
    case .definition:
        return boolOrOptions(raw.value(forKey: "definitionProvider"))
    case .typeDefinition:
        return boolOrOptions(raw.value(forKey: "typeDefinitionProvider"))
    case .implementation:
        return boolOrOptions(raw.value(forKey: "implementationProvider"))
    case .declaration:
        return boolOrOptions(raw.value(forKey: "declarationProvider"))
    case .references:
        return boolOrOptions(raw.value(forKey: "referencesProvider"))
    case .documentSymbol:
        return boolOrOptions(raw.value(forKey: "documentSymbolProvider"))
    case .workspaceSymbol:
        return boolOrOptions(raw.value(forKey: "workspaceSymbolProvider"))
    case .rename, .prepareRename:
        return boolOrOptions(raw.value(forKey: "renameProvider"))
    }
}

private func parseNavUri(_ uri: String) throws -> String {
    guard isValidLspUri(uri) else { throw NavigationError.invalidUri(uri) }
    return uri
}

private func textDocumentPositionJSON(uri: String, position: Position) throws -> LspJSON {
    let parsed = try parseNavUri(uri)
    return lspObject([
        ("textDocument", lspObject([("uri", .string(parsed))])),
        ("position", position.toJSON()),
    ])
}

/// One go-to target: the merge of `Location` and `LocationLink`.
public struct NavigationTarget: Equatable, Sendable {
    public var uri: String
    public var targetRange: LspRange
    public var targetSelectionRange: LspRange
    public var originSelectionRange: LspRange?

    public init(
        uri: String,
        targetRange: LspRange,
        targetSelectionRange: LspRange,
        originSelectionRange: LspRange?
    ) {
        self.uri = uri
        self.targetRange = targetRange
        self.targetSelectionRange = targetSelectionRange
        self.originSelectionRange = originSelectionRange
    }

    public init(location: Location) {
        self.init(
            uri: location.uri,
            targetRange: location.range,
            targetSelectionRange: location.range,
            originSelectionRange: nil
        )
    }

    public init(link: LocationLink) {
        self.init(
            uri: link.targetUri,
            targetRange: link.targetRange,
            targetSelectionRange: link.targetSelectionRange,
            originSelectionRange: link.originSelectionRange
        )
    }

    public func selectionRange() -> LspRange { targetSelectionRange }

    public func toLocation() -> Location {
        Location(uri: uri, range: targetSelectionRange)
    }
}

public enum GotoDefinitionResponse: Equatable, Sendable {
    case scalar(Location)
    case array([Location])
    case link([LocationLink])

    public init(json: LspJSON) throws {
        if let items = json.asArray {
            if let first = items.first, first.hasKey("targetUri") {
                self = .link(try items.map { try LocationLink(json: $0) })
                return
            }
            if items.isEmpty {
                self = .array([])
                return
            }
            do {
                self = .array(try items.map { try Location(json: $0) })
            } catch {
                self = .link(try items.map { try LocationLink(json: $0) })
            }
        } else if case .object = json {
            if json.hasKey("targetUri") {
                self = .link([try LocationLink(json: json)])
            } else {
                self = .scalar(try Location(json: json))
            }
        } else {
            throw LSPModelError.message("GotoDefinitionResponse: expected object or array")
        }
    }
}

/// Normalizes any go-to response shape, preserving order.
public func normalizeGotoResponse(_ response: GotoDefinitionResponse) -> [NavigationTarget] {
    switch response {
    case .scalar(let location):
        return [NavigationTarget(location: location)]
    case .array(let locations):
        return locations.map { NavigationTarget(location: $0) }
    case .link(let links):
        return links.map { NavigationTarget(link: $0) }
    }
}

public enum MarkedString: Equatable, Sendable {
    case string(String)
    case languageString(language: String, value: String)

    public init(json: LspJSON) throws {
        if let text = json.asString {
            self = .string(text)
            return
        }
        _ = try jsonRequireObject(json, "MarkedString")
        let language = try jsonRequiredString(json, "language", "MarkedString")
        let value = try jsonRequiredString(json, "value", "MarkedString")
        self = .languageString(language: language, value: value)
    }
}

public enum HoverContents: Equatable, Sendable {
    case scalar(MarkedString)
    case array([MarkedString])
    case markup(MarkupContent)

    public init(json: LspJSON) throws {
        if let items = json.asArray {
            self = .array(try items.map { try MarkedString(json: $0) })
        } else if json.asString != nil {
            self = .scalar(try MarkedString(json: json))
        } else {
            _ = try jsonRequireObject(json, "Hover.contents")
            if json.hasKey("kind") {
                self = .markup(try MarkupContent(json: json))
            } else {
                self = .scalar(try MarkedString(json: json))
            }
        }
    }
}

public struct Hover: Equatable, Sendable {
    public var contents: HoverContents
    public var range: LspRange?

    public init(contents: HoverContents, range: LspRange? = nil) {
        self.contents = contents
        self.range = range
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "Hover")
        guard let contentsValue = json.value(forKey: "contents") else {
            throw LSPModelError.message("Hover: missing contents")
        }
        self.contents = try HoverContents(json: contentsValue)
        if let rangeValue = json.value(forKey: "range"), !rangeValue.isNull {
            self.range = try LspRange(json: rangeValue)
        } else {
            self.range = nil
        }
    }
}

/// Hover content rendered as markdown for presentation.
public struct HoverInfo: Equatable, Sendable {
    public var markdown: String
    public var range: LspRange?

    public init(markdown: String, range: LspRange? = nil) {
        self.markdown = markdown
        self.range = range
    }

    public static func fromHover(_ hover: Hover) -> HoverInfo {
        let markdown: String
        switch hover.contents {
        case .scalar(let marked):
            markdown = markedStringMarkdown(marked)
        case .array(let parts):
            markdown = parts.map(markedStringMarkdown).joined(separator: "\n\n")
        case .markup(let content):
            markdown = content.value
        }
        return HoverInfo(markdown: markdown, range: hover.range)
    }
}

private func markedStringMarkdown(_ marked: MarkedString) -> String {
    switch marked {
    case .string(let text):
        return text
    case .languageString(let language, let value):
        if value.hasSuffix("\n") {
            return "```\(language)\n\(value)```"
        }
        return "```\(language)\n\(value)\n```"
    }
}

public enum ParameterLabel: Equatable, Sendable {
    case simple(String)
    case labelOffsets([Int])

    public init(json: LspJSON) throws {
        if let text = json.asString {
            self = .simple(text)
            return
        }
        guard let items = json.asArray, items.count == 2 else {
            throw LSPModelError.message("ParameterInformation.label: invalid label")
        }
        guard let start = items[0].asInt, let end = items[1].asInt, start >= 0, end >= 0 else {
            throw LSPModelError.message("ParameterInformation.label: invalid offsets")
        }
        self = .labelOffsets([start, end])
    }
}

public struct ParameterInformation: Equatable, Sendable {
    public var label: ParameterLabel

    public init(label: ParameterLabel) {
        self.label = label
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "ParameterInformation")
        guard let labelValue = json.value(forKey: "label") else {
            throw LSPModelError.message("ParameterInformation: missing label")
        }
        self.label = try ParameterLabel(json: labelValue)
    }
}

public struct SignatureInformation: Equatable, Sendable {
    public var label: String
    public var documentation: Documentation?
    public var parameters: [ParameterInformation]?
    public var activeParameter: Int?

    public init(
        label: String,
        documentation: Documentation? = nil,
        parameters: [ParameterInformation]? = nil,
        activeParameter: Int? = nil
    ) {
        self.label = label
        self.documentation = documentation
        self.parameters = parameters
        self.activeParameter = activeParameter
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "SignatureInformation")
        self.label = try jsonRequiredString(json, "label", "SignatureInformation")
        if let doc = json.value(forKey: "documentation"), !doc.isNull {
            self.documentation = try Documentation(json: doc)
        } else {
            self.documentation = nil
        }
        if let paramsValue = json.value(forKey: "parameters"), !paramsValue.isNull {
            guard let items = paramsValue.asArray else {
                throw LSPModelError.message("SignatureInformation.parameters: expected array")
            }
            self.parameters = try items.map { try ParameterInformation(json: $0) }
        } else {
            self.parameters = nil
        }
        self.activeParameter = try jsonOptionalInt(json, "activeParameter", "SignatureInformation")
    }
}

public struct SignatureHelp: Equatable, Sendable {
    public var signatures: [SignatureInformation]
    public var activeSignature: Int?
    public var activeParameter: Int?

    public init(
        signatures: [SignatureInformation],
        activeSignature: Int? = nil,
        activeParameter: Int? = nil
    ) {
        self.signatures = signatures
        self.activeSignature = activeSignature
        self.activeParameter = activeParameter
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "SignatureHelp")
        let rawSignatures = try jsonRequiredArray(json, "signatures", "SignatureHelp")
        self.signatures = try rawSignatures.map { try SignatureInformation(json: $0) }
        self.activeSignature = try jsonOptionalInt(json, "activeSignature", "SignatureHelp")
        self.activeParameter = try jsonOptionalInt(json, "activeParameter", "SignatureHelp")
    }
}

/// The signature the UI should highlight, if any.
public func activeSignature(_ help: SignatureHelp) -> SignatureInformation? {
    let index = help.activeSignature ?? 0
    guard help.signatures.indices.contains(index) else { return nil }
    return help.signatures[index]
}

/// The active parameter of the active signature, if any.
public func activeParameter(_ help: SignatureHelp) -> ParameterInformation? {
    guard let signature = activeSignature(help) else { return nil }
    let index = signature.activeParameter ?? help.activeParameter ?? 0
    guard let parameters = signature.parameters, parameters.indices.contains(index) else {
        return nil
    }
    return parameters[index]
}

/// The display text of a parameter label.
public func parameterLabelText(_ parameter: ParameterInformation, signatureLabel: String) -> String
{
    switch parameter.label {
    case .simple(let text):
        return text
    case .labelOffsets(let offsets):
        guard offsets.count == 2 else { return signatureLabel }
        let start = offsets[0]
        let end = offsets[1]
        let scalars = Array(signatureLabel.unicodeScalars)
        guard start >= 0, start <= end, end <= scalars.count else { return signatureLabel }
        var result = String()
        result.unicodeScalars.append(contentsOf: scalars[start..<end])
        return result
    }
}

/// One document-outline symbol, in a single tree shape.
public struct DocumentSymbolNode: Equatable, Sendable {
    public var name: String
    public var detail: String?
    public var kind: Int
    public var tags: [Int]
    public var range: LspRange
    public var selectionRange: LspRange
    public var containerName: String?
    public var children: [DocumentSymbolNode]

    public init(
        name: String,
        detail: String? = nil,
        kind: Int,
        tags: [Int] = [],
        range: LspRange,
        selectionRange: LspRange,
        containerName: String? = nil,
        children: [DocumentSymbolNode] = []
    ) {
        self.name = name
        self.detail = detail
        self.kind = kind
        self.tags = tags
        self.range = range
        self.selectionRange = selectionRange
        self.containerName = containerName
        self.children = children
    }

    public static func fromDocumentSymbol(_ symbol: DocumentSymbol) -> DocumentSymbolNode {
        DocumentSymbolNode(
            name: symbol.name,
            detail: symbol.detail,
            kind: symbol.kind,
            tags: symbol.tags ?? [],
            range: symbol.range,
            selectionRange: symbol.selectionRange,
            containerName: nil,
            children: (symbol.children ?? []).map { fromDocumentSymbol($0) }
        )
    }

    public static func fromSymbolInformation(_ info: SymbolInformation) -> DocumentSymbolNode {
        DocumentSymbolNode(
            name: info.name,
            detail: nil,
            kind: info.kind,
            tags: info.tags ?? [],
            range: info.location.range,
            selectionRange: info.location.range,
            containerName: info.containerName,
            children: []
        )
    }

    public func flatten() -> [DocumentSymbolNode] {
        var out: [DocumentSymbolNode] = [self]
        for child in children {
            out.append(contentsOf: child.flatten())
        }
        return out
    }
}

public struct DocumentSymbol: Equatable, Sendable {
    public var name: String
    public var detail: String?
    public var kind: Int
    public var tags: [Int]?
    public var range: LspRange
    public var selectionRange: LspRange
    public var children: [DocumentSymbol]?

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "DocumentSymbol")
        self.name = try jsonRequiredString(json, "name", "DocumentSymbol")
        self.detail = try jsonOptionalString(json, "detail", "DocumentSymbol")
        self.kind = try jsonRequiredInt(json, "kind", "DocumentSymbol")
        if let tagsValue = json.value(forKey: "tags"), !tagsValue.isNull {
            guard let items = tagsValue.asArray else {
                throw LSPModelError.message("DocumentSymbol.tags: expected array")
            }
            self.tags = try items.map {
                guard let number = $0.asInt else {
                    throw LSPModelError.message("DocumentSymbol.tags: expected integers")
                }
                return number
            }
        } else {
            self.tags = nil
        }
        guard let rangeValue = json.value(forKey: "range") else {
            throw LSPModelError.message("DocumentSymbol: missing range")
        }
        self.range = try LspRange(json: rangeValue)
        guard let selectionValue = json.value(forKey: "selectionRange") else {
            throw LSPModelError.message("DocumentSymbol: missing selectionRange")
        }
        self.selectionRange = try LspRange(json: selectionValue)
        if let childrenValue = json.value(forKey: "children"), !childrenValue.isNull {
            guard let items = childrenValue.asArray else {
                throw LSPModelError.message("DocumentSymbol.children: expected array")
            }
            self.children = try items.map { try DocumentSymbol(json: $0) }
        } else {
            self.children = nil
        }
    }
}

public struct SymbolInformation: Equatable, Sendable {
    public var name: String
    public var kind: Int
    public var tags: [Int]?
    public var location: Location
    public var containerName: String?

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "SymbolInformation")
        self.name = try jsonRequiredString(json, "name", "SymbolInformation")
        self.kind = try jsonRequiredInt(json, "kind", "SymbolInformation")
        if let tagsValue = json.value(forKey: "tags"), !tagsValue.isNull {
            guard let items = tagsValue.asArray else {
                throw LSPModelError.message("SymbolInformation.tags: expected array")
            }
            self.tags = try items.map {
                guard let number = $0.asInt else {
                    throw LSPModelError.message("SymbolInformation.tags: expected integers")
                }
                return number
            }
        } else {
            self.tags = nil
        }
        guard let locationValue = json.value(forKey: "location") else {
            throw LSPModelError.message("SymbolInformation: missing location")
        }
        self.location = try Location(json: locationValue)
        self.containerName = try jsonOptionalString(json, "containerName", "SymbolInformation")
    }
}

public enum DocumentSymbolResponse: Equatable, Sendable {
    case flat([SymbolInformation])
    case nested([DocumentSymbol])

    public init(json: LspJSON) throws {
        guard let items = json.asArray else {
            throw LSPModelError.message("DocumentSymbolResponse: expected array")
        }
        do {
            let flat = try items.map { try SymbolInformation(json: $0) }
            self = .flat(flat)
            return
        } catch {
            let nested = try items.map { try DocumentSymbol(json: $0) }
            self = .nested(nested)
        }
    }
}

/// Normalizes either document-symbol wire shape into a tree list.
public func normalizeDocumentSymbols(_ response: DocumentSymbolResponse) -> [DocumentSymbolNode] {
    switch response {
    case .flat(let infos):
        return infos.map { DocumentSymbolNode.fromSymbolInformation($0) }
    case .nested(let symbols):
        return symbols.map { DocumentSymbolNode.fromDocumentSymbol($0) }
    }
}

public struct WorkspaceSymbolInfo: Equatable, Sendable {
    public var name: String
    public var kind: Int
    public var tags: [Int]
    public var containerName: String?
    public var uri: String
    public var range: LspRange?

    public static func fromSymbolInformation(_ info: SymbolInformation) -> WorkspaceSymbolInfo {
        WorkspaceSymbolInfo(
            name: info.name,
            kind: info.kind,
            tags: info.tags ?? [],
            containerName: info.containerName,
            uri: info.location.uri,
            range: info.location.range
        )
    }
}

public enum WorkspaceSymbolResponse: Equatable, Sendable {
    case flat([SymbolInformation])
    case nested([WorkspaceSymbolInfo])

    public init(json: LspJSON) throws {
        guard let items = json.asArray else {
            throw LSPModelError.message("WorkspaceSymbolResponse: expected array")
        }
        do {
            let flat = try items.map { try SymbolInformation(json: $0) }
            self = .flat(flat)
            return
        } catch {
            var nested: [WorkspaceSymbolInfo] = []
            for item in items {
                _ = try jsonRequireObject(item, "WorkspaceSymbol")
                let name = try jsonRequiredString(item, "name", "WorkspaceSymbol")
                let kind = try jsonRequiredInt(item, "kind", "WorkspaceSymbol")
                var tags: [Int] = []
                if let tagsValue = item.value(forKey: "tags"), !tagsValue.isNull {
                    guard let tagItems = tagsValue.asArray else {
                        throw LSPModelError.message("WorkspaceSymbol.tags: expected array")
                    }
                    tags = try tagItems.map {
                        guard let number = $0.asInt else {
                            throw LSPModelError.message("WorkspaceSymbol.tags: expected integers")
                        }
                        return number
                    }
                }
                let containerName = try jsonOptionalString(item, "containerName", "WorkspaceSymbol")
                guard let locationValue = item.value(forKey: "location") else {
                    throw LSPModelError.message("WorkspaceSymbol: missing location")
                }
                _ = try jsonRequireObject(locationValue, "WorkspaceSymbol.location")
                let uri = try jsonRequiredString(locationValue, "uri", "WorkspaceSymbol.location")
                var range: LspRange?
                if let rangeValue = locationValue.value(forKey: "range"), !rangeValue.isNull {
                    range = try LspRange(json: rangeValue)
                }
                nested.append(
                    WorkspaceSymbolInfo(
                        name: name,
                        kind: kind,
                        tags: tags,
                        containerName: containerName,
                        uri: uri,
                        range: range
                    ))
            }
            self = .nested(nested)
        }
    }
}

/// Normalizes either workspace-symbol wire shape, preserving order.
public func normalizeWorkspaceSymbols(_ response: WorkspaceSymbolResponse) -> [WorkspaceSymbolInfo]
{
    switch response {
    case .flat(let infos):
        return infos.map { WorkspaceSymbolInfo.fromSymbolInformation($0) }
    case .nested(let symbols):
        return symbols
    }
}

public enum PrepareRenameResponse: Equatable, Sendable {
    case range(LspRange)
    case rangeWithPlaceholder(range: LspRange, placeholder: String)
    case defaultBehavior(Bool)

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "PrepareRenameResponse")
        if let behaviorValue = json.value(forKey: "defaultBehavior") {
            guard let flag = behaviorValue.asBool else {
                throw LSPModelError.message(
                    "PrepareRenameResponse.defaultBehavior: expected boolean")
            }
            self = .defaultBehavior(flag)
            return
        }
        if let rangeValue = json.value(forKey: "range") {
            let range = try LspRange(json: rangeValue)
            if let placeholder = try jsonOptionalString(
                json, "placeholder", "PrepareRenameResponse")
            {
                self = .rangeWithPlaceholder(range: range, placeholder: placeholder)
            } else {
                self = .range(range)
            }
            return
        }
        self = .range(try LspRange(json: json))
    }
}

public enum PrepareRenameInfo: Equatable, Sendable {
    case range(range: LspRange, placeholder: String?)
    case defaultBehavior
    case notAvailable

    public static func fromResponse(_ response: PrepareRenameResponse?) -> PrepareRenameInfo {
        guard let response else { return .notAvailable }
        switch response {
        case .range(let range):
            return .range(range: range, placeholder: nil)
        case .rangeWithPlaceholder(let range, let placeholder):
            return .range(range: range, placeholder: placeholder)
        case .defaultBehavior(let behavior):
            return behavior ? .defaultBehavior : .notAvailable
        }
    }

    public var isRenameable: Bool {
        if case .notAvailable = self { return false }
        return true
    }
}

public struct ChangeAnnotation: Equatable, Sendable {
    public var label: String
    public var needsConfirmation: Bool?
    public var description: String?

    public init(label: String, needsConfirmation: Bool? = nil, description: String? = nil) {
        self.label = label
        self.needsConfirmation = needsConfirmation
        self.description = description
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "ChangeAnnotation")
        self.label = try jsonRequiredString(json, "label", "ChangeAnnotation")
        self.needsConfirmation = try jsonOptionalBool(json, "needsConfirmation", "ChangeAnnotation")
        self.description = try jsonOptionalString(json, "description", "ChangeAnnotation")
    }
}

public struct PlannedTextEdit: Equatable, Sendable {
    public var range: LspRange
    public var newText: String
    public var annotationId: String?

    public init(range: LspRange, newText: String, annotationId: String? = nil) {
        self.range = range
        self.newText = newText
        self.annotationId = annotationId
    }
}

public struct DocumentEditPlan: Equatable, Sendable {
    public var uri: String
    public var expectedVersion: Int?
    public var edits: [PlannedTextEdit]

    public init(uri: String, expectedVersion: Int?, edits: [PlannedTextEdit]) {
        self.uri = uri
        self.expectedVersion = expectedVersion
        self.edits = edits
    }
}

public enum PlannedOperation: Equatable, Sendable {
    case edit(DocumentEditPlan)
    case createFile(uri: String, overwrite: Bool, ignoreIfExists: Bool, annotationId: String?)
    case renameFile(
        oldUri: String, newUri: String, overwrite: Bool, ignoreIfExists: Bool, annotationId: String?
    )
    case deleteFile(uri: String, recursive: Bool, ignoreIfNotExists: Bool, annotationId: String?)
}

public struct WorkspaceEditPlan: Equatable, Sendable {
    public var operations: [PlannedOperation]
    public var annotations: [String: ChangeAnnotation]

    public init(
        operations: [PlannedOperation] = [],
        annotations: [String: ChangeAnnotation] = [:]
    ) {
        self.operations = operations
        self.annotations = annotations
    }

    private static func checkAnnotation(
        _ id: String?,
        _ annotations: [String: ChangeAnnotation]
    ) throws {
        if let id, annotations[id] == nil {
            throw NavigationError.invalidWorkspaceEdit(
                "annotation id \"\(id)\" is not defined by the workspace edit"
            )
        }
    }

    private static func finalizeDocument(
        uri: String,
        expectedVersion: Int?,
        edits: [PlannedTextEdit]
    ) throws -> DocumentEditPlan {
        for edit in edits {
            if edit.range.start > edit.range.end {
                throw NavigationError.invalidWorkspaceEdit(
                    "edit range start \(edit.range.start) is after its end \(edit.range.end)"
                )
            }
        }
        let indexed = edits.enumerated().map { (offset: $0.offset, element: $0.element) }
        let sorted = indexed.sorted { lhs, rhs in
            let a = lhs.element.range
            let b = rhs.element.range
            if a.start != b.start { return a.start < b.start }
            if a.end != b.end { return a.end < b.end }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        var index = 0
        while index + 1 < sorted.count {
            let prev = sorted[index]
            let next = sorted[index + 1]
            if next.range.start < prev.range.end || next.range.start == prev.range.start {
                throw NavigationError.invalidWorkspaceEdit(
                    "overlapping edits at \(prev.range) and \(next.range)"
                )
            }
            index += 1
        }
        return DocumentEditPlan(
            uri: uri,
            expectedVersion: expectedVersion,
            edits: Array(sorted.reversed())
        )
    }

    private static func plannedEditFromValue(
        _ value: LspJSON,
        annotations: [String: ChangeAnnotation]
    ) throws -> PlannedTextEdit {
        guard case .object = value else {
            throw NavigationError.invalidWorkspaceEdit("text edit is not an object")
        }
        guard let rangeValue = value.value(forKey: "range") else {
            throw NavigationError.invalidWorkspaceEdit("text edit missing range")
        }
        let range: LspRange
        do {
            range = try LspRange(json: rangeValue)
        } catch {
            throw NavigationError.invalidWorkspaceEdit("text edit range: \(error)")
        }
        guard let newText = value.value(forKey: "newText")?.asString else {
            throw NavigationError.invalidWorkspaceEdit("text edit missing newText")
        }
        var annotationId: String?
        if let annotationValue = value.value(forKey: "annotationId") {
            guard let string = annotationValue.asString else {
                throw NavigationError.invalidWorkspaceEdit("text edit annotationId is not a string")
            }
            annotationId = string
        }
        try checkAnnotation(annotationId, annotations)
        return PlannedTextEdit(range: range, newText: newText, annotationId: annotationId)
    }

    private static func parseOptionsBool(
        _ options: LspJSON?,
        _ key: String
    ) throws -> Bool {
        guard let options, !options.isNull else { return false }
        guard case .object = options else {
            throw NavigationError.invalidWorkspaceEdit("resource options is not an object")
        }
        guard let raw = options.value(forKey: key), !raw.isNull else { return false }
        guard let flag = raw.asBool else {
            throw NavigationError.invalidWorkspaceEdit("resource options \(key) is not a boolean")
        }
        return flag
    }

    private static func planResourceOperation(
        _ item: LspJSON,
        annotations: [String: ChangeAnnotation]
    ) throws -> PlannedOperation {
        guard case .object = item else {
            throw NavigationError.invalidWorkspaceEdit("document change is not an object")
        }
        guard let kind = item.value(forKey: "kind")?.asString else {
            throw NavigationError.invalidWorkspaceEdit(
                "document change could not be read: missing kind")
        }
        switch kind {
        case "create":
            guard let uri = item.value(forKey: "uri")?.asString else {
                throw NavigationError.invalidWorkspaceEdit(
                    "document change could not be read: create missing uri")
            }
            let annotationId = try optionalAnnotationId(item)
            try checkAnnotation(annotationId, annotations)
            let options = item.value(forKey: "options")
            return .createFile(
                uri: uri,
                overwrite: try parseOptionsBool(options, "overwrite"),
                ignoreIfExists: try parseOptionsBool(options, "ignoreIfExists"),
                annotationId: annotationId
            )
        case "rename":
            guard let oldUri = item.value(forKey: "oldUri")?.asString,
                let newUri = item.value(forKey: "newUri")?.asString
            else {
                throw NavigationError.invalidWorkspaceEdit(
                    "document change could not be read: rename uris")
            }
            let annotationId = try optionalAnnotationId(item)
            try checkAnnotation(annotationId, annotations)
            let options = item.value(forKey: "options")
            return .renameFile(
                oldUri: oldUri,
                newUri: newUri,
                overwrite: try parseOptionsBool(options, "overwrite"),
                ignoreIfExists: try parseOptionsBool(options, "ignoreIfExists"),
                annotationId: annotationId
            )
        case "delete":
            guard let uri = item.value(forKey: "uri")?.asString else {
                throw NavigationError.invalidWorkspaceEdit(
                    "document change could not be read: delete missing uri")
            }
            let options = item.value(forKey: "options")
            return .deleteFile(
                uri: uri,
                recursive: try parseOptionsBool(options, "recursive"),
                ignoreIfNotExists: try parseOptionsBool(options, "ignoreIfNotExists"),
                annotationId: nil
            )
        default:
            throw NavigationError.invalidWorkspaceEdit(
                "document change could not be read: unknown kind `\(kind)`"
            )
        }
    }

    private static func optionalAnnotationId(_ item: LspJSON) throws -> String? {
        guard let value = item.value(forKey: "annotationId") else { return nil }
        if value.isNull { return nil }
        guard let string = value.asString else {
            throw NavigationError.invalidWorkspaceEdit("annotationId is not a string")
        }
        return string
    }

    /// Validates and normalizes a wire `WorkspaceEdit` JSON value.
    public static func fromWorkspaceEditValue(_ value: LspJSON) throws -> WorkspaceEditPlan {
        if value.isNull { return WorkspaceEditPlan() }
        guard case .object = value else {
            throw NavigationError.invalidWorkspaceEdit("workspace edit is not an object")
        }
        var annotations: [String: ChangeAnnotation] = [:]
        if let rawAnnotations = value.value(forKey: "changeAnnotations") {
            guard let map = rawAnnotations.asObject else {
                throw NavigationError.invalidWorkspaceEdit(
                    "changeAnnotations could not be read: expected object"
                )
            }
            for (key, raw) in map {
                do {
                    annotations[key] = try ChangeAnnotation(json: raw)
                } catch {
                    throw NavigationError.invalidWorkspaceEdit(
                        "changeAnnotations could not be read: \(error)"
                    )
                }
            }
        }
        var operations: [PlannedOperation] = []
        if let documentChanges = value.value(forKey: "documentChanges") {
            guard let items = documentChanges.asArray else {
                throw NavigationError.invalidWorkspaceEdit("documentChanges is not an array")
            }
            for item in items {
                if item.hasKey("kind") {
                    operations.append(try planResourceOperation(item, annotations: annotations))
                } else {
                    guard let identifierValue = item.value(forKey: "textDocument") else {
                        throw NavigationError.invalidWorkspaceEdit(
                            "document change missing textDocument")
                    }
                    let identifier: OptionalVersionedTextDocumentIdentifier
                    do {
                        identifier = try OptionalVersionedTextDocumentIdentifier(
                            json: identifierValue)
                    } catch {
                        throw NavigationError.invalidWorkspaceEdit(
                            "textDocument could not be read: \(error)"
                        )
                    }
                    guard let editValues = item.value(forKey: "edits")?.asArray else {
                        throw NavigationError.invalidWorkspaceEdit("document change missing edits")
                    }
                    var planned: [PlannedTextEdit] = []
                    for editValue in editValues {
                        planned.append(
                            try plannedEditFromValue(editValue, annotations: annotations))
                    }
                    operations.append(
                        .edit(
                            try finalizeDocument(
                                uri: identifier.uri,
                                expectedVersion: identifier.version,
                                edits: planned
                            )))
                }
            }
        } else if let changes = value.value(forKey: "changes") {
            guard let map = changes.asObject else {
                throw NavigationError.invalidWorkspaceEdit("changes is not an object")
            }
            let uris = map.keys.sorted { $0.utf8.lexicographicallyPrecedes(Array($1.utf8)) }
            for uriString in uris {
                let uri = try parseNavUri(uriString)
                guard let editValues = map[uriString]?.asArray else {
                    throw NavigationError.invalidWorkspaceEdit("changes entry is not an array")
                }
                var planned: [PlannedTextEdit] = []
                for editValue in editValues {
                    planned.append(try plannedEditFromValue(editValue, annotations: annotations))
                }
                operations.append(
                    .edit(
                        try finalizeDocument(
                            uri: uri,
                            expectedVersion: nil,
                            edits: planned
                        )))
            }
        }
        return WorkspaceEditPlan(operations: operations, annotations: annotations)
    }

    /// Validates and normalizes a parsed `WorkspaceEdit`.
    public static func fromWorkspaceEdit(_ edit: WorkspaceEdit) throws -> WorkspaceEditPlan {
        try fromWorkspaceEditValue(edit.raw)
    }

    public var isEmpty: Bool { operations.isEmpty }

    public var editCount: Int {
        operations.reduce(into: 0) { count, operation in
            if case .edit(let document) = operation {
                count += document.edits.count
            }
        }
    }
}

public struct WorkspaceEdit: Equatable, Sendable {
    public var raw: LspJSON

    public init(raw: LspJSON) {
        self.raw = raw
    }

    public init(json: LspJSON) throws {
        self.raw = json
    }
}

public struct SignatureHelpContext: Equatable, Sendable {
    public var triggerKind: Int
    public var triggerCharacter: String?
    public var isRetrigger: Bool
    public var activeSignatureHelp: LspJSON?

    public init(
        triggerKind: Int,
        triggerCharacter: String? = nil,
        isRetrigger: Bool,
        activeSignatureHelp: LspJSON? = nil
    ) {
        self.triggerKind = triggerKind
        self.triggerCharacter = triggerCharacter
        self.isRetrigger = isRetrigger
        self.activeSignatureHelp = activeSignatureHelp
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = [
            JSONMember(key: "triggerKind", value: .int(Int64(triggerKind)))
        ]
        if let triggerCharacter {
            members.append(JSONMember(key: "triggerCharacter", value: .string(triggerCharacter)))
        }
        members.append(JSONMember(key: "isRetrigger", value: .bool(isRetrigger)))
        if let activeSignatureHelp {
            members.append(JSONMember(key: "activeSignatureHelp", value: activeSignatureHelp))
        }
        return .object(members)
    }
}

/// Navigation over one LSP session.
public struct NavigationService<Transport: LspRequester> {
    private let innerTransport: Transport
    private var capabilities: ServerCapabilities?
    private var timeout: Duration

    public init(transport: Transport, capabilities: ServerCapabilities?) {
        self.innerTransport = transport
        self.capabilities = capabilities
        self.timeout = DEFAULT_REQUEST_TIMEOUT
    }

    public func withTimeout(_ timeout: Duration) -> NavigationService {
        var copy = self
        copy.timeout = timeout
        return copy
    }

    public var transport: Transport { innerTransport }

    public mutating func setCapabilities(_ capabilities: ServerCapabilities?) {
        self.capabilities = capabilities
    }

    private func callRaw(feature: NavigationFeature, params: LspJSON) async throws -> LspJSON {
        if let capabilities, !providerSupported(capabilities, feature) {
            throw NavigationError.unsupported(
                feature: feature,
                reason: "server did not advertise \(feature.method)"
            )
        }
        do {
            return try await innerTransport.requestValue(
                method: feature.method,
                params: params,
                timeout: timeout
            )
        } catch let error as LspError {
            throw mapLspError(feature: feature, error)
        } catch let error as NavigationError {
            throw error
        } catch {
            throw NavigationError.lsp(.transport(String(describing: error)))
        }
    }

    private func goto(
        feature: NavigationFeature,
        uri: String,
        position: Position
    ) async throws -> [NavigationTarget] {
        let params = try textDocumentPositionJSON(uri: uri, position: position)
        let value = try await callRaw(feature: feature, params: params)
        if value.isNull { return [] }
        let response: GotoDefinitionResponse
        do {
            response = try GotoDefinitionResponse(json: value)
        } catch {
            throw NavigationError.deserialization(feature: feature, message: "\(error)")
        }
        return normalizeGotoResponse(response)
    }

    public func definition(_ uri: String, _ position: Position) async throws -> [NavigationTarget] {
        try await goto(feature: .definition, uri: uri, position: position)
    }

    public func declaration(_ uri: String, _ position: Position) async throws -> [NavigationTarget]
    {
        try await goto(feature: .declaration, uri: uri, position: position)
    }

    public func typeDefinition(_ uri: String, _ position: Position) async throws
        -> [NavigationTarget]
    {
        try await goto(feature: .typeDefinition, uri: uri, position: position)
    }

    public func implementation(_ uri: String, _ position: Position) async throws
        -> [NavigationTarget]
    {
        try await goto(feature: .implementation, uri: uri, position: position)
    }

    public func references(
        _ uri: String,
        _ position: Position,
        includeDeclaration: Bool
    ) async throws -> [Location] {
        var params = try textDocumentPositionJSON(uri: uri, position: position)
        params = addingMember(
            params,
            key: "context",
            value: lspObject([("includeDeclaration", .bool(includeDeclaration))])
        )
        let value = try await callRaw(feature: .references, params: params)
        if value.isNull { return [] }
        guard let items = value.asArray else {
            throw NavigationError.deserialization(
                feature: .references,
                message: "expected array or null"
            )
        }
        do {
            return try items.map { try Location(json: $0) }
        } catch {
            throw NavigationError.deserialization(feature: .references, message: "\(error)")
        }
    }

    public func hover(_ uri: String, _ position: Position) async throws -> HoverInfo? {
        let params = try textDocumentPositionJSON(uri: uri, position: position)
        let value = try await callRaw(feature: .hover, params: params)
        if value.isNull { return nil }
        do {
            return HoverInfo.fromHover(try Hover(json: value))
        } catch {
            throw NavigationError.deserialization(feature: .hover, message: "\(error)")
        }
    }

    public func signatureHelp(_ uri: String, _ position: Position) async throws -> SignatureHelp? {
        try await signatureHelpWithContext(uri, position, context: nil)
    }

    public func signatureHelpWithContext(
        _ uri: String,
        _ position: Position,
        context: SignatureHelpContext?
    ) async throws -> SignatureHelp? {
        var params = try textDocumentPositionJSON(uri: uri, position: position)
        if let context {
            params = addingMember(params, key: "context", value: context.toJSON())
        }
        let value = try await callRaw(feature: .signatureHelp, params: params)
        if value.isNull { return nil }
        do {
            return try SignatureHelp(json: value)
        } catch {
            throw NavigationError.deserialization(feature: .signatureHelp, message: "\(error)")
        }
    }

    public func documentSymbols(_ uri: String) async throws -> [DocumentSymbolNode] {
        let parsed = try parseNavUri(uri)
        let params = lspObject([
            ("textDocument", lspObject([("uri", .string(parsed))]))
        ])
        let value = try await callRaw(feature: .documentSymbol, params: params)
        if value.isNull { return [] }
        do {
            return normalizeDocumentSymbols(try DocumentSymbolResponse(json: value))
        } catch {
            throw NavigationError.deserialization(feature: .documentSymbol, message: "\(error)")
        }
    }

    public func workspaceSymbols(_ query: String) async throws -> [WorkspaceSymbolInfo] {
        let params = lspObject([("query", .string(query))])
        let value = try await callRaw(feature: .workspaceSymbol, params: params)
        if value.isNull { return [] }
        do {
            return normalizeWorkspaceSymbols(try WorkspaceSymbolResponse(json: value))
        } catch {
            throw NavigationError.deserialization(feature: .workspaceSymbol, message: "\(error)")
        }
    }

    public func prepareRename(_ uri: String, _ position: Position) async throws -> PrepareRenameInfo
    {
        let params = try textDocumentPositionJSON(uri: uri, position: position)
        let value = try await callRaw(feature: .prepareRename, params: params)
        if value.isNull { return .notAvailable }
        do {
            return PrepareRenameInfo.fromResponse(try PrepareRenameResponse(json: value))
        } catch {
            throw NavigationError.deserialization(feature: .prepareRename, message: "\(error)")
        }
    }

    public func rename(
        _ uri: String,
        _ position: Position,
        _ newName: String
    ) async throws -> WorkspaceEditPlan {
        if newName.isEmpty
            || newName.unicodeScalars.contains(where: {
                $0.properties.isWhitespace || $0.properties.generalCategory == .control
            })
        {
            throw NavigationError.invalidName(newName)
        }
        var params = try textDocumentPositionJSON(uri: uri, position: position)
        params = addingMember(params, key: "newName", value: .string(newName))
        let value = try await callRaw(feature: .rename, params: params)
        return try WorkspaceEditPlan.fromWorkspaceEditValue(value)
    }
}

private func addingMember(_ value: LspJSON, key: String, value newValue: LspJSON) -> LspJSON {
    if case .object(var members) = value {
        members.append(JSONMember(key: key, value: newValue))
        return .object(members)
    }
    return value
}

extension NavigationService where Transport == LspClient {
    public static func fromClient(_ client: LspClient) -> NavigationService<LspClient> {
        NavigationService(transport: client, capabilities: nil)
    }

    public static func fromInitializedClient(_ client: LspClient) async -> NavigationService<
        LspClient
    > {
        let capabilities = client.negotiated()?.capabilities
        return NavigationService(transport: client, capabilities: capabilities)
    }
}

/// The production navigation service type.
public typealias ClientNavigationService = NavigationService<LspClient>
