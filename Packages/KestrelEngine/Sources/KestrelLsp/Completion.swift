// Ported from core/crates/lsp/src/completion.rs
// LSP completion: trigger policy, local re-filtering session, lazy resolve,
// and the total snippet parser/expander.
import Foundation
import KestrelRemoteProto
import KestrelSearch

/// Items returned by `CompletionSession.refilter` when no explicit limit is
/// chosen.
public let DEFAULT_COMPLETION_LIMIT: Int = 100

// MARK: - Snippet parser and expander

public indirect enum SnippetNode: Equatable, Sendable {
    case text(String)
    case tabStop(UInt32)
    case placeholder(index: UInt32, children: [SnippetNode])
    case choice(index: UInt32, choices: [String])
    case variable(name: String, defaultValue: [SnippetNode]?)
}

public struct Snippet: Equatable, Sendable {
    public var nodes: [SnippetNode]

    public init(nodes: [SnippetNode] = []) {
        self.nodes = nodes
    }

    public static func parse(_ input: String) -> Snippet {
        let scalars = Array(input.unicodeScalars)
        let mulResult = scalars.count.multipliedReportingOverflow(by: 8)
        let multiplied = mulResult.overflow ? Int.max : mulResult.partialValue
        let addResult = multiplied.addingReportingOverflow(1024)
        let budget = addResult.overflow ? Int.max : addResult.partialValue
        var parser = SnippetParser(scalars: scalars, pos: 0, steps: 0, budget: budget)
        let (nodes, _) = parser.parseNodes(depth: 0, stopAtClose: false)
        return Snippet(nodes: nodes)
    }

    public func expand(_ vars: @escaping (String) -> String?) -> ExpandedSnippet {
        var expander = SnippetExpander(vars: vars)
        expander.expandNodes(nodes)
        if !expander.tabstops.contains(where: { $0.index == 0 }) {
            let end = expander.textBytes.count
            expander.tabstops.append(TabStop(index: 0, start: end, end: end, choices: nil))
        }
        let indexed = expander.tabstops.enumerated().map {
            (offset: $0.offset, element: $0.element)
        }
        let sorted = indexed.sorted { lhs, rhs in
            let a = lhs.element
            let b = rhs.element
            let aZero = a.index == 0
            let bZero = b.index == 0
            if aZero != bZero { return !aZero }
            if a.index != b.index { return a.index < b.index }
            if a.start != b.start { return a.start < b.start }
            return lhs.offset < rhs.offset
        }.map { $0.element }
        return ExpandedSnippet(
            text: String(decoding: expander.textBytes, as: UTF8.self),
            tabstops: sorted
        )
    }
}

public struct ExpandedSnippet: Equatable, Sendable {
    public var text: String
    public var tabstops: [TabStop]

    public init(text: String, tabstops: [TabStop]) {
        self.text = text
        self.tabstops = tabstops
    }
}

public struct TabStop: Equatable, Sendable {
    public var index: UInt32
    public var start: Int
    public var end: Int
    public var choices: [String]?

    public init(index: UInt32, start: Int, end: Int, choices: [String]?) {
        self.index = index
        self.start = start
        self.end = end
        self.choices = choices
    }
}

public enum SnippetSyntax {
    public static let maxDepth: Int = 64
    static let workPerChar: Int = 8
    static let workSlack: Int = 1024
}

/// Parses and expands `input` with no variables defined.
public func expandSnippet(_ input: String) -> ExpandedSnippet {
    Snippet.parse(input).expand { _ in nil }
}

private let SNIPPET_DOLLAR: Unicode.Scalar = "$"
private let SNIPPET_LBRACE: Unicode.Scalar = "{"
private let SNIPPET_RBRACE: Unicode.Scalar = "}"
private let SNIPPET_COLON: Unicode.Scalar = ":"
private let SNIPPET_PIPE: Unicode.Scalar = "|"
private let SNIPPET_COMMA: Unicode.Scalar = ","
private let SNIPPET_SLASH: Unicode.Scalar = "/"
private let SNIPPET_BACKSLASH: Unicode.Scalar = "\\"
private let SNIPPET_UNDERSCORE: Unicode.Scalar = "_"

@inline(__always)
private func snippetScalarString(_ scalar: Unicode.Scalar) -> String {
    var string = String()
    string.unicodeScalars.append(scalar)
    return string
}

@inline(__always)
private func isAsciiDigit(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value >= 0x30 && scalar.value <= 0x39
}

@inline(__always)
private func isAsciiAlpha(_ scalar: Unicode.Scalar) -> Bool {
    (scalar.value >= 0x41 && scalar.value <= 0x5A)
        || (scalar.value >= 0x61 && scalar.value <= 0x7A)
}

@inline(__always)
private func isAsciiAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
    isAsciiAlpha(scalar) || isAsciiDigit(scalar)
}

@inline(__always)
private func isVarStart(_ scalar: Unicode.Scalar) -> Bool {
    isAsciiAlpha(scalar) || scalar == SNIPPET_UNDERSCORE
}

private struct SnippetParser {
    let scalars: [Unicode.Scalar]
    var pos: Int
    var steps: Int
    let budget: Int

    mutating func charge() {
        let (next, overflow) = steps.addingReportingOverflow(1)
        steps = overflow ? Int.max : next
    }

    func exhausted() -> Bool { steps > budget }

    func peek() -> Unicode.Scalar? {
        pos < scalars.count ? scalars[pos] : nil
    }

    func peekAt(_ offset: Int) -> Unicode.Scalar? {
        let index = pos + offset
        return index >= 0 && index < scalars.count ? scalars[index] : nil
    }

    mutating func bump() -> Unicode.Scalar? {
        charge()
        let scalar = peek()
        if scalar != nil { pos += 1 }
        return scalar
    }

    mutating func flushText(_ nodes: inout [SnippetNode], _ text: inout String) {
        if !text.isEmpty {
            nodes.append(.text(text))
            text = ""
        }
    }

    mutating func parseNodes(depth: Int, stopAtClose: Bool) -> ([SnippetNode], Bool) {
        var nodes: [SnippetNode] = []
        var text = ""
        while let scalar = peek() {
            charge()
            if stopAtClose && scalar == SNIPPET_RBRACE {
                _ = bump()
                flushText(&nodes, &text)
                return (nodes, true)
            }
            switch scalar {
            case SNIPPET_BACKSLASH:
                if let escaped = peekAt(1),
                    escaped == SNIPPET_DOLLAR || escaped == SNIPPET_BACKSLASH
                        || escaped == SNIPPET_RBRACE
                {
                    text.unicodeScalars.append(escaped)
                    pos += 2
                } else {
                    text.unicodeScalars.append(SNIPPET_BACKSLASH)
                    _ = bump()
                }
            case SNIPPET_DOLLAR:
                if let node = parseDollar(depth: depth) {
                    flushText(&nodes, &text)
                    nodes.append(node)
                } else {
                    text.unicodeScalars.append(SNIPPET_DOLLAR)
                    _ = bump()
                }
            default:
                text.unicodeScalars.append(scalar)
                _ = bump()
            }
        }
        flushText(&nodes, &text)
        return (nodes, false)
    }

    mutating func parseDollar(depth: Int) -> SnippetNode? {
        if exhausted() { return nil }
        charge()
        guard let after = peekAt(1) else { return nil }
        if isAsciiDigit(after) {
            pos += 1
            guard let index = parseIndex() else { return nil }
            return .tabStop(index)
        }
        if after != SNIPPET_LBRACE && !isVarStart(after) {
            return nil
        }
        let saved = pos
        pos += 1
        if after == SNIPPET_LBRACE {
            _ = bump()
            if let current = peek(), isAsciiDigit(current) {
                guard let index = parseIndex() else {
                    pos = saved
                    return nil
                }
                if let next = peek() {
                    switch next {
                    case SNIPPET_RBRACE:
                        _ = bump()
                        return .tabStop(index)
                    case SNIPPET_COLON:
                        if depth < SnippetSyntax.maxDepth {
                            _ = bump()
                            let (children, closed) = parseNodes(depth: depth + 1, stopAtClose: true)
                            if closed {
                                return .placeholder(index: index, children: children)
                            }
                        }
                    case SNIPPET_PIPE:
                        _ = bump()
                        if let choices = parseChoice() {
                            return .choice(index: index, choices: choices)
                        }
                    case SNIPPET_SLASH:
                        if skipTransform() {
                            return .tabStop(index)
                        }
                    default:
                        break
                    }
                }
            } else if let current = peek(), isVarStart(current) {
                guard let name = parseName() else {
                    pos = saved
                    return nil
                }
                if let next = peek() {
                    switch next {
                    case SNIPPET_RBRACE:
                        _ = bump()
                        return .variable(name: name, defaultValue: nil)
                    case SNIPPET_COLON:
                        if depth < SnippetSyntax.maxDepth {
                            _ = bump()
                            let (children, closed) = parseNodes(depth: depth + 1, stopAtClose: true)
                            if closed {
                                return .variable(name: name, defaultValue: children)
                            }
                        }
                    case SNIPPET_SLASH:
                        if skipTransform() {
                            return .variable(name: name, defaultValue: nil)
                        }
                    default:
                        break
                    }
                }
            }
            pos = saved
            return nil
        }
        guard let name = parseName() else {
            return nil
        }
        return .variable(name: name, defaultValue: nil)
    }

    mutating func parseIndex() -> UInt32? {
        var value: UInt32 = 0
        var any = false
        while let scalar = peek(), isAsciiDigit(scalar) {
            let digit = UInt32(scalar.value - 0x30)
            let mul = value.multipliedReportingOverflow(by: 10)
            if mul.overflow { return nil }
            let add = mul.partialValue.addingReportingOverflow(digit)
            if add.overflow { return nil }
            value = add.partialValue
            any = true
            _ = bump()
        }
        return any ? value : nil
    }

    mutating func parseName() -> String? {
        guard let first = peek(), isVarStart(first) else { return nil }
        var name = String()
        name.unicodeScalars.append(first)
        _ = bump()
        while let scalar = peek() {
            if !isAsciiAlphanumeric(scalar) && scalar != SNIPPET_UNDERSCORE {
                break
            }
            name.unicodeScalars.append(scalar)
            _ = bump()
        }
        return name
    }

    mutating func parseChoice() -> [String]? {
        var choices: [String] = []
        var current = String()
        while true {
            guard let scalar = bump() else { return nil }
            switch scalar {
            case SNIPPET_BACKSLASH:
                if let escaped = peek(),
                    escaped == SNIPPET_COMMA || escaped == SNIPPET_PIPE
                        || escaped == SNIPPET_BACKSLASH || escaped == SNIPPET_RBRACE
                        || escaped == SNIPPET_DOLLAR
                {
                    current.unicodeScalars.append(escaped)
                    _ = bump()
                } else {
                    current.unicodeScalars.append(SNIPPET_BACKSLASH)
                }
            case SNIPPET_COMMA:
                choices.append(current)
                current = ""
            case SNIPPET_PIPE:
                if peek() == SNIPPET_RBRACE {
                    _ = bump()
                    choices.append(current)
                    return choices
                }
                return nil
            case SNIPPET_RBRACE:
                return nil
            default:
                current.unicodeScalars.append(scalar)
            }
        }
    }

    mutating func skipTransform() -> Bool {
        var escaped = false
        while let scalar = bump() {
            if escaped {
                escaped = false
            } else if scalar == SNIPPET_BACKSLASH {
                escaped = true
            } else if scalar == SNIPPET_RBRACE {
                return true
            }
        }
        return false
    }
}

private struct SnippetExpander {
    let vars: (String) -> String?
    var textBytes: [UInt8] = []
    var tabstops: [TabStop] = []
    var definitions: [UInt32: String] = [:]

    mutating func append(_ string: String) {
        textBytes.append(contentsOf: string.utf8)
    }

    mutating func expandNodes(_ nodes: [SnippetNode]) {
        for node in nodes {
            switch node {
            case .text(let text):
                append(text)
            case .tabStop(let index):
                expandTabstop(index)
            case .placeholder(let index, let children):
                expandPlaceholder(index: index, children: children, choices: nil)
            case .choice(let index, let choices):
                let first = choices.first ?? ""
                expandPlaceholderText(index: index, text: first, choices: choices)
            case .variable(let name, let defaultValue):
                if let value = vars(name) {
                    append(value)
                } else if let children = defaultValue {
                    expandNodes(children)
                }
            }
        }
    }

    mutating func expandTabstop(_ index: UInt32) {
        if let definition = definitions[index] {
            let start = textBytes.count
            append(definition)
            tabstops.append(TabStop(index: index, start: start, end: textBytes.count, choices: nil))
        } else {
            let at = textBytes.count
            tabstops.append(TabStop(index: index, start: at, end: at, choices: nil))
        }
    }

    mutating func expandPlaceholder(index: UInt32, children: [SnippetNode], choices: [String]?) {
        if index != 0, let definition = definitions[index] {
            let start = textBytes.count
            append(definition)
            tabstops.append(
                TabStop(index: index, start: start, end: textBytes.count, choices: choices))
            return
        }
        let start = textBytes.count
        expandNodes(children)
        let end = textBytes.count
        if index != 0 && definitions[index] == nil {
            definitions[index] = String(decoding: textBytes[start..<end], as: UTF8.self)
        }
        tabstops.append(TabStop(index: index, start: start, end: end, choices: choices))
    }

    mutating func expandPlaceholderText(index: UInt32, text: String, choices: [String]?) {
        if index != 0 {
            if let definition = definitions[index] {
                let start = textBytes.count
                append(definition)
                tabstops.append(
                    TabStop(index: index, start: start, end: textBytes.count, choices: choices))
                return
            }
            definitions[index] = text
        }
        let start = textBytes.count
        append(text)
        tabstops.append(TabStop(index: index, start: start, end: textBytes.count, choices: choices))
    }
}

// MARK: - Completion item and response models

public enum InsertTextFormat: Int, Equatable, Sendable {
    case plainText = 1
    case snippet = 2
}

public enum CompletionTextEdit: Equatable, Sendable {
    case edit(TextEdit)
    case insertAndReplace(InsertReplaceEdit)

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "CompletionTextEdit")
        if json.hasKey("insert") && json.hasKey("replace") {
            self = .insertAndReplace(try InsertReplaceEdit(json: json))
        } else {
            self = .edit(try TextEdit(json: json))
        }
    }

    public func toJSON() -> LspJSON {
        switch self {
        case .edit(let edit): return edit.toJSON()
        case .insertAndReplace(let edit):
            return lspObject([
                ("newText", .string(edit.newText)),
                ("insert", edit.insert.toJSON()),
                ("replace", edit.replace.toJSON()),
            ])
        }
    }
}

public struct CompletionItem: Equatable, Sendable {
    public var label: String
    public var kind: Int?
    public var detail: String?
    public var documentation: Documentation?
    public var deprecated: Bool?
    public var preselect: Bool?
    public var sortText: String?
    public var filterText: String?
    public var insertText: String?
    public var insertTextFormat: InsertTextFormat?
    public var textEdit: CompletionTextEdit?
    public var data: LspJSON?
    public var tags: [Int]?
    public var commitCharacters: [String]?
    public var additionalTextEdits: [TextEdit]?
    var rawJSON: LspJSON?

    public init(
        label: String,
        kind: Int? = nil,
        detail: String? = nil,
        documentation: Documentation? = nil,
        deprecated: Bool? = nil,
        preselect: Bool? = nil,
        sortText: String? = nil,
        filterText: String? = nil,
        insertText: String? = nil,
        insertTextFormat: InsertTextFormat? = nil,
        textEdit: CompletionTextEdit? = nil,
        data: LspJSON? = nil,
        tags: [Int]? = nil,
        commitCharacters: [String]? = nil,
        additionalTextEdits: [TextEdit]? = nil
    ) {
        self.label = label
        self.kind = kind
        self.detail = detail
        self.documentation = documentation
        self.deprecated = deprecated
        self.preselect = preselect
        self.sortText = sortText
        self.filterText = filterText
        self.insertText = insertText
        self.insertTextFormat = insertTextFormat
        self.textEdit = textEdit
        self.data = data
        self.tags = tags
        self.commitCharacters = commitCharacters
        self.additionalTextEdits = additionalTextEdits
        self.rawJSON = nil
    }

    public static func == (lhs: CompletionItem, rhs: CompletionItem) -> Bool {
        lhs.label == rhs.label && lhs.kind == rhs.kind && lhs.detail == rhs.detail
            && lhs.documentation == rhs.documentation && lhs.deprecated == rhs.deprecated
            && lhs.preselect == rhs.preselect && lhs.sortText == rhs.sortText
            && lhs.filterText == rhs.filterText && lhs.insertText == rhs.insertText
            && lhs.insertTextFormat == rhs.insertTextFormat && lhs.textEdit == rhs.textEdit
            && lhs.data == rhs.data && lhs.tags == rhs.tags
            && lhs.commitCharacters == rhs.commitCharacters
            && lhs.additionalTextEdits == rhs.additionalTextEdits
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "CompletionItem")
        self.label = try jsonRequiredString(json, "label", "CompletionItem")
        self.kind = try jsonOptionalInt(json, "kind", "CompletionItem")
        self.detail = try jsonOptionalString(json, "detail", "CompletionItem")
        if let doc = json.value(forKey: "documentation"), !doc.isNull {
            self.documentation = try Documentation(json: doc)
        } else {
            self.documentation = nil
        }
        self.deprecated = try jsonOptionalBool(json, "deprecated", "CompletionItem")
        self.preselect = try jsonOptionalBool(json, "preselect", "CompletionItem")
        self.sortText = try jsonOptionalString(json, "sortText", "CompletionItem")
        self.filterText = try jsonOptionalString(json, "filterText", "CompletionItem")
        self.insertText = try jsonOptionalString(json, "insertText", "CompletionItem")
        if let formatValue = json.value(forKey: "insertTextFormat"), !formatValue.isNull {
            guard let raw = formatValue.asInt, let format = InsertTextFormat(rawValue: raw) else {
                throw LSPModelError.message("CompletionItem.insertTextFormat: invalid value")
            }
            self.insertTextFormat = format
        } else {
            self.insertTextFormat = nil
        }
        if let editValue = json.value(forKey: "textEdit"), !editValue.isNull {
            self.textEdit = try CompletionTextEdit(json: editValue)
        } else {
            self.textEdit = nil
        }
        if let dataValue = json.value(forKey: "data"), !dataValue.isNull {
            self.data = dataValue
        } else {
            self.data = nil
        }
        if let tagsValue = json.value(forKey: "tags"), !tagsValue.isNull {
            guard let items = tagsValue.asArray else {
                throw LSPModelError.message("CompletionItem.tags: expected array")
            }
            self.tags = try items.map {
                guard let number = $0.asInt else {
                    throw LSPModelError.message("CompletionItem.tags: expected integers")
                }
                return number
            }
        } else {
            self.tags = nil
        }
        if let commitValue = json.value(forKey: "commitCharacters"), !commitValue.isNull {
            guard let items = commitValue.asArray else {
                throw LSPModelError.message("CompletionItem.commitCharacters: expected array")
            }
            self.commitCharacters = try items.map {
                guard let text = $0.asString else {
                    throw LSPModelError.message("CompletionItem.commitCharacters: expected strings")
                }
                return text
            }
        } else {
            self.commitCharacters = nil
        }
        if let extraValue = json.value(forKey: "additionalTextEdits"), !extraValue.isNull {
            guard let items = extraValue.asArray else {
                throw LSPModelError.message("CompletionItem.additionalTextEdits: expected array")
            }
            self.additionalTextEdits = try items.map { try TextEdit(json: $0) }
        } else {
            self.additionalTextEdits = nil
        }
        self.rawJSON = json
    }

    public func toJSON() -> LspJSON {
        if let rawJSON { return rawJSON }
        var members: [JSONMember] = [JSONMember(key: "label", value: .string(label))]
        if let kind { members.append(JSONMember(key: "kind", value: .int(Int64(kind)))) }
        if let detail { members.append(JSONMember(key: "detail", value: .string(detail))) }
        if let documentation {
            members.append(JSONMember(key: "documentation", value: documentation.toJSON()))
        }
        if let deprecated {
            members.append(JSONMember(key: "deprecated", value: .bool(deprecated)))
        }
        if let preselect { members.append(JSONMember(key: "preselect", value: .bool(preselect))) }
        if let sortText { members.append(JSONMember(key: "sortText", value: .string(sortText))) }
        if let filterText {
            members.append(JSONMember(key: "filterText", value: .string(filterText)))
        }
        if let insertText {
            members.append(JSONMember(key: "insertText", value: .string(insertText)))
        }
        if let insertTextFormat {
            members.append(
                JSONMember(key: "insertTextFormat", value: .int(Int64(insertTextFormat.rawValue))))
        }
        if let textEdit {
            members.append(JSONMember(key: "textEdit", value: textEdit.toJSON()))
        }
        if let data { members.append(JSONMember(key: "data", value: data)) }
        if let tags {
            members.append(JSONMember(key: "tags", value: .array(tags.map { .int(Int64($0)) })))
        }
        if let commitCharacters {
            members.append(
                JSONMember(
                    key: "commitCharacters",
                    value: .array(commitCharacters.map { .string($0) })
                ))
        }
        if let additionalTextEdits {
            members.append(
                JSONMember(
                    key: "additionalTextEdits",
                    value: .array(additionalTextEdits.map { $0.toJSON() })
                ))
        }
        return .object(members)
    }
}

public struct CompletionList: Equatable, Sendable {
    public var isIncomplete: Bool
    public var items: [CompletionItem]

    public init(isIncomplete: Bool, items: [CompletionItem]) {
        self.isIncomplete = isIncomplete
        self.items = items
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "CompletionList")
        guard let incompleteValue = json.value(forKey: "isIncomplete"),
            let incomplete = incompleteValue.asBool
        else {
            throw LSPModelError.message("CompletionList.isIncomplete: expected boolean")
        }
        self.isIncomplete = incomplete
        let rawItems = try jsonRequiredArray(json, "items", "CompletionList")
        self.items = try rawItems.map { try CompletionItem(json: $0) }
    }
}

public enum CompletionResponse: Equatable, Sendable {
    case array([CompletionItem])
    case list(CompletionList)

    public init(json: LspJSON) throws {
        if let items = json.asArray {
            self = .array(try items.map { try CompletionItem(json: $0) })
        } else {
            self = .list(try CompletionList(json: json))
        }
    }
}

// MARK: - Trigger policy

public struct CompletionOptions: Equatable, Sendable {
    public var triggerCharacters: [String]?
    public var resolveProvider: Bool?

    public init(triggerCharacters: [String]? = nil, resolveProvider: Bool? = nil) {
        self.triggerCharacters = triggerCharacters
        self.resolveProvider = resolveProvider
    }

    public init(json: LspJSON) throws {
        _ = try jsonRequireObject(json, "CompletionOptions")
        if let triggerValue = json.value(forKey: "triggerCharacters"), !triggerValue.isNull {
            guard let items = triggerValue.asArray else {
                throw LSPModelError.message("CompletionOptions.triggerCharacters: expected array")
            }
            self.triggerCharacters = try items.map {
                guard let text = $0.asString else {
                    throw LSPModelError.message(
                        "CompletionOptions.triggerCharacters: expected strings")
                }
                return text
            }
        } else {
            self.triggerCharacters = nil
        }
        self.resolveProvider = try jsonOptionalBool(json, "resolveProvider", "CompletionOptions")
    }
}

public enum CompletionTrigger: Equatable, Sendable {
    case manual
    case triggerCharacter(String)
    case incompleteRefresh

    public var kind: Int {
        switch self {
        case .manual: return 1
        case .triggerCharacter: return 2
        case .incompleteRefresh: return 3
        }
    }

    public var triggerCharacter: String? {
        switch self {
        case .manual, .incompleteRefresh: return nil
        case .triggerCharacter(let character): return character
        }
    }

    public func toContext() -> CompletionContext {
        CompletionContext(triggerKind: kind, triggerCharacter: triggerCharacter)
    }
}

public struct CompletionContext: Equatable, Sendable {
    public var triggerKind: Int
    public var triggerCharacter: String?

    public init(triggerKind: Int, triggerCharacter: String? = nil) {
        self.triggerKind = triggerKind
        self.triggerCharacter = triggerCharacter
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = [
            JSONMember(key: "triggerKind", value: .int(Int64(triggerKind)))
        ]
        if let triggerCharacter {
            members.append(JSONMember(key: "triggerCharacter", value: .string(triggerCharacter)))
        }
        return .object(members)
    }
}

public struct CompletionParams: Equatable, Sendable {
    public var uri: String
    public var position: Position
    public var context: CompletionContext?

    public init(uri: String, position: Position, context: CompletionContext?) {
        self.uri = uri
        self.position = position
        self.context = context
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = [
            JSONMember(key: "textDocument", value: TextDocumentIdentifier(uri: uri).toJSON()),
            JSONMember(key: "position", value: position.toJSON()),
        ]
        if let context {
            members.append(JSONMember(key: "context", value: context.toJSON()))
        }
        return .object(members)
    }
}

public struct TriggerPolicy: Equatable, Sendable {
    public var triggerCharacters: [String]
    public var resolveProvider: Bool

    public init(triggerCharacters: [String] = [], resolveProvider: Bool = false) {
        self.triggerCharacters = triggerCharacters
        self.resolveProvider = resolveProvider
    }

    public init(options: CompletionOptions) {
        self.triggerCharacters = options.triggerCharacters ?? []
        self.resolveProvider = options.resolveProvider ?? false
    }

    public static func fromOptions(_ options: CompletionOptions) -> TriggerPolicy {
        TriggerPolicy(options: options)
    }

    public static func fromCapabilities(_ capabilities: ServerCapabilities) -> TriggerPolicy? {
        guard let options = capabilities.completionOptions() else { return nil }
        return TriggerPolicy(options: options)
    }

    public static func fromProvider(_ provider: any CompletionOptionsProvider) -> TriggerPolicy? {
        guard let options = provider.completionOptions() else { return nil }
        return TriggerPolicy(options: options)
    }

    public func isTriggerCharacter(_ typed: String) -> Bool {
        !typed.isEmpty && triggerCharacters.contains(typed)
    }

    public func triggerForCharacter(_ typed: String) -> CompletionTrigger? {
        isTriggerCharacter(typed) ? .triggerCharacter(typed) : nil
    }
}

public protocol CompletionOptionsProvider {
    func completionOptions() -> CompletionOptions?
}

extension ServerCapabilities: CompletionOptionsProvider {
    public func completionOptions() -> CompletionOptions? {
        guard let provider = raw.value(forKey: "completionProvider"), !provider.isNull else {
            return nil
        }
        return try? CompletionOptions(json: provider)
    }
}

extension NegotiatedCapabilities: CompletionOptionsProvider {
    public func completionOptions() -> CompletionOptions? {
        capabilities.completionOptions()
    }
}

// MARK: - Session, filtering and expansion of items

public func filterText(_ item: CompletionItem) -> String {
    if let text = item.filterText, !text.isEmpty { return text }
    return item.label
}

public struct CompletionMatch: Equatable {
    public var item: CompletionItem
    public var index: Int
    public var score: Int
    public var matchedIndices: [UInt32]
}

public enum QueryOutcome {
    case inactive
    case local([CompletionMatch])
    case refreshed([CompletionMatch])
}

public struct CompletionInsertion: Equatable, Sendable {
    public var text: String
    public var tabstops: [TabStop]

    public init(text: String, tabstops: [TabStop]) {
        self.text = text
        self.tabstops = tabstops
    }
}

public func expandItem(_ item: CompletionItem) -> CompletionInsertion {
    let raw: String
    switch item.textEdit {
    case .edit(let edit): raw = edit.newText
    case .insertAndReplace(let edit): raw = edit.newText
    case .none: raw = item.insertText ?? item.label
    }
    if item.insertTextFormat == .snippet {
        let expanded = expandSnippet(raw)
        return CompletionInsertion(text: expanded.text, tabstops: expanded.tabstops)
    }
    return CompletionInsertion(text: raw, tabstops: [])
}

public func completionParams(
    uri: String,
    position: Position,
    trigger: CompletionTrigger
) throws -> CompletionParams {
    guard isValidLspUri(uri) else {
        throw LspError.invalidUri(uri)
    }
    return CompletionParams(uri: uri, position: position, context: trigger.toContext())
}

public func fetchCompletion(
    client: LspClient,
    uri: String,
    position: Position,
    trigger: CompletionTrigger,
    timeout: Duration
) async throws -> CompletionResponse? {
    let params = try completionParams(uri: uri, position: position, trigger: trigger)
    let value = try await client.request(
        method: "textDocument/completion",
        params: params.toJSON(),
        timeout: timeout
    )
    if value.isNull { return nil }
    do {
        return try CompletionResponse(json: value)
    } catch {
        throw LspError.deserialization("textDocument/completion response: \(error)")
    }
}

public final class CompletionSession {
    public let policy: TriggerPolicy
    public private(set) var items: [CompletionItem]
    public private(set) var isIncomplete: Bool
    public private(set) var isActive: Bool
    private var generation: UInt64 = 0

    public init(policy: TriggerPolicy) {
        self.policy = policy
        self.items = []
        self.isIncomplete = false
        self.isActive = false
    }

    public init(policy: TriggerPolicy, items: [CompletionItem], isIncomplete: Bool) {
        self.policy = policy
        self.items = items
        self.isIncomplete = isIncomplete
        self.isActive = true
    }

    public static func fromItems(
        _ policy: TriggerPolicy,
        _ items: [CompletionItem],
        _ isIncomplete: Bool
    ) -> CompletionSession {
        CompletionSession(policy: policy, items: items, isIncomplete: isIncomplete)
    }

    public var len: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }

    public func beginRequest() -> UInt64 {
        generation &+= 1
        return generation
    }

    public func applyResponse(_ generation: UInt64, _ response: CompletionResponse?) -> Bool {
        if generation != self.generation { return false }
        switch response {
        case .none:
            items = []
            isIncomplete = false
            isActive = false
        case .array(let newItems):
            items = newItems
            isIncomplete = false
            isActive = true
        case .list(let list):
            items = list.items
            isIncomplete = list.isIncomplete
            isActive = true
        }
        return true
    }

    public func dismiss() {
        items = []
        isIncomplete = false
        isActive = false
        generation &+= 1
    }

    public func request(
        client: LspClient,
        uri: String,
        position: Position,
        trigger: CompletionTrigger,
        timeout: Duration
    ) async throws {
        let generation = beginRequest()
        let response = try await fetchCompletion(
            client: client,
            uri: uri,
            position: position,
            trigger: trigger,
            timeout: timeout
        )
        _ = applyResponse(generation, response)
    }

    public func refresh(
        client: LspClient,
        uri: String,
        position: Position,
        timeout: Duration
    ) async throws -> Bool {
        if !isActive || !isIncomplete { return false }
        try await request(
            client: client,
            uri: uri,
            position: position,
            trigger: .incompleteRefresh,
            timeout: timeout
        )
        return true
    }

    public func handleQueryChange(
        client: LspClient,
        uri: String,
        position: Position,
        query: String,
        limit: Int,
        timeout: Duration
    ) async throws -> QueryOutcome {
        if !isActive { return .inactive }
        if try await refresh(client: client, uri: uri, position: position, timeout: timeout) {
            return .refreshed(refilter(query: query, limit: limit))
        }
        return .local(refilter(query: query, limit: limit))
    }

    public func refilter(query: String, limit: Int) -> [CompletionMatch] {
        if limit == 0 { return [] }
        var scored: [(index: Int, score: Int)] = []
        for (index, item) in items.enumerated() {
            if let raw = fuzzyScore(query, filterText(item)) {
                let score = raw > UInt32(Int32.max) ? Int(Int32.max) : Int(raw)
                scored.append((index, score))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let leftPreselect = items[lhs.index].preselect == true
            let rightPreselect = items[rhs.index].preselect == true
            if leftPreselect != rightPreselect { return leftPreselect }
            return lhs.index < rhs.index
        }
        if scored.count > limit {
            scored.removeLast(scored.count - limit)
        }
        return scored.map { entry in
            let item = items[entry.index]
            let indices = fuzzyMatch(query, filterText(item))?.indices ?? []
            return CompletionMatch(
                item: item,
                index: entry.index,
                score: entry.score,
                matchedIndices: indices
            )
        }
    }

    public func resolve(
        client: LspClient,
        item: CompletionItem,
        timeout: Duration
    ) async throws -> CompletionItem {
        if !policy.resolveProvider { return item }
        let value = item.toJSON()
        let result = try await client.request(
            method: "completionItem/resolve",
            params: value,
            timeout: timeout
        )
        if result.isNull { return item }
        do {
            return try CompletionItem(json: result)
        } catch {
            throw LspError.deserialization("completionItem/resolve: \(error)")
        }
    }

    public func resolveIndex(
        client: LspClient,
        index: Int,
        timeout: Duration
    ) async throws -> CompletionItem {
        guard items.indices.contains(index) else {
            throw LspError.invalidState(
                "completion index \(index) out of range (\(items.count) items held)"
            )
        }
        let item = items[index]
        let resolved = try await resolve(client: client, item: item, timeout: timeout)
        items[index] = resolved
        return resolved
    }
}
