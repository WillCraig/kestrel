// Highlighting scopes and spans.
import Foundation

/// A stable highlighting scope: the vocabulary capture names map onto and
/// `kestrel-theme` styles.
///
/// Stability contract: variants are append-only raw values. Never rename,
/// remove, or reorder existing variants, and never change what
/// `captureName` or `paletteSlot` returns for one.
public enum Scope: UInt8, CaseIterable, Hashable, Sendable, CustomStringConvertible {
    /// Unstyled/default text. Never emitted in spans.
    case none = 0
    /// Comments, including doc comments.
    case comment = 1
    /// String literals (the quotes and contents).
    case string = 2
    /// Escape sequences inside strings and characters.
    case stringEscape = 3
    /// Integer and floating-point literals.
    case number = 4
    /// Character literals.
    case character = 5
    /// Boolean literals (`true` / `false`).
    case bool = 6
    /// Keywords (`fn`, `let`, `pub`, ...).
    case keyword = 7
    /// Control-flow keywords (`if`, `match`, `return`, ...).
    case keywordControl = 8
    /// User-defined types.
    case type = 9
    /// Built-in types (`i64`, `String`, ...).
    case typeBuiltin = 10
    /// Function definitions.
    case function = 11
    /// Function calls.
    case functionCall = 12
    /// Plain variables and pattern bindings.
    case variable = 13
    /// Function parameters (including `self`).
    case variableParameter = 14
    /// Fields and properties.
    case property = 15
    /// Constants (const/static items, enum variants).
    case constant = 16
    /// Macro names.
    case macro = 17
    /// Attributes (`#[derive]`).
    case attribute = 18
    /// Lifetimes (`'a`).
    case lifetime = 19
    /// Modules and namespaces.
    case module = 20
    /// Operators.
    case `operator` = 21
    /// Punctuation. Reserved for grammars that style it.
    case punctuation = 22

    /// Every scope, in declaration order.
    public static let all: [Scope] = [
        .none, .comment, .string, .stringEscape, .number, .character, .bool,
        .keyword, .keywordControl, .type, .typeBuiltin, .function, .functionCall,
        .variable, .variableParameter, .property, .constant, .macro, .attribute,
        .lifetime, .module, .operator, .punctuation,
    ]

    /// Maps a query capture name to a scope.
    ///
    /// Accepts the name with or without its leading `@`. Exact (possibly
    /// dotted) names match first; otherwise the component before the first `.`
    /// decides. Unknown names return nil.
    public static func fromCaptureName(_ name: String) -> Scope? {
        let stripped = name.hasPrefix("@") ? String(name.dropFirst()) : name
        switch stripped {
        case "comment": return .comment
        case "string": return .string
        case "string.escape": return .stringEscape
        case "number": return .number
        case "character": return .character
        case "constant.builtin": return .bool
        case "keyword": return .keyword
        case "keyword.control": return .keywordControl
        case "type": return .type
        case "type.builtin": return .typeBuiltin
        case "function": return .function
        case "function.call": return .functionCall
        case "variable": return .variable
        case "variable.parameter": return .variableParameter
        case "property": return .property
        case "constant": return .constant
        case "macro": return .macro
        case "attribute": return .attribute
        case "lifetime": return .lifetime
        case "module": return .module
        case "operator": return .operator
        case "punctuation": return .punctuation
        default:
            let head = stripped.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            switch head {
            case "comment": return .comment
            case "string": return .string
            case "keyword": return .keyword
            case "type": return .type
            case "function": return .function
            case "variable": return .variable
            case "constant": return .constant
            case "number": return .number
            case "character": return .character
            case "property": return .property
            case "macro": return .macro
            case "attribute": return .attribute
            case "lifetime": return .lifetime
            case "module": return .module
            case "operator": return .operator
            case "punctuation": return .punctuation
            default: return nil
            }
        }
    }

    /// The primary capture name for this scope (without `@`).
    public var captureName: String {
        switch self {
        case .none: return "none"
        case .comment: return "comment"
        case .string: return "string"
        case .stringEscape: return "string.escape"
        case .number: return "number"
        case .character: return "character"
        case .bool: return "constant.builtin"
        case .keyword: return "keyword"
        case .keywordControl: return "keyword.control"
        case .type: return "type"
        case .typeBuiltin: return "type.builtin"
        case .function: return "function"
        case .functionCall: return "function.call"
        case .variable: return "variable"
        case .variableParameter: return "variable.parameter"
        case .property: return "property"
        case .constant: return "constant"
        case .macro: return "macro"
        case .attribute: return "attribute"
        case .lifetime: return "lifetime"
        case .module: return "module"
        case .operator: return "operator"
        case .punctuation: return "punctuation"
        }
    }

    /// The `kestrel-theme` palette slot this scope uses today.
    public var paletteSlot: String {
        switch self {
        case .none, .variable, .operator, .punctuation:
            return "foreground"
        case .comment:
            return "comment"
        case .string, .character:
            return "yellow"
        case .stringEscape:
            return "orange"
        case .number, .bool, .constant:
            return "purple"
        case .keyword, .keywordControl, .macro:
            return "pink"
        case .type, .typeBuiltin, .property, .module:
            return "cyan"
        case .function, .functionCall:
            return "green"
        case .variableParameter:
            return "orange"
        case .attribute, .lifetime:
            return "purple"
        }
    }

    /// Whether this is the plain-text scope (`.none`).
    public var isPlain: Bool { self == .none }

    public var description: String { captureName }
}

/// One styled byte range of a source text.
public struct HighlightSpan: Equatable, Hashable, Sendable {
    /// Inclusive start byte offset in the source.
    public var startByte: Int
    /// Exclusive end byte offset in the source.
    public var endByte: Int
    /// Scope styling this range.
    public var scope: Scope

    public init(startByte: Int, endByte: Int, scope: Scope) {
        self.startByte = startByte
        self.endByte = endByte
        self.scope = scope
    }

    /// Length in bytes (`endByte - startByte`, saturating).
    public var len: Int { max(0, endByte - startByte) }

    /// Whether the span covers no bytes.
    public var isEmpty: Bool { endByte <= startByte }

    /// Whether `byte` falls in `startByte..<endByte`.
    public func containsByte(_ byte: Int) -> Bool {
        startByte <= byte && byte < endByte
    }

    /// The covered source slice, or nil if the span falls outside `source`.
    public func text(_ source: [UInt8]) -> [UInt8]? {
        guard startByte >= 0, endByte <= source.count, startByte <= endByte else { return nil }
        return Array(source[startByte..<endByte])
    }
}
