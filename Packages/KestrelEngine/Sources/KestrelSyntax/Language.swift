// Language registry, grammar definitions, and query resource loading.
import Foundation

/// Languages Kestrel supports at launch.
public enum Language: String, CaseIterable, Hashable, Sendable {
    case swift
    /// Kit Langton's Blood (blood-lang.org). Compiler not public yet; the
    /// grammar and LSP slots are reserved.
    case blood
    case rust
    case cpp
    case c
    case python
    case typeScript
    /// TypeScript with JSX (`.tsx`). Separate grammar from TypeScript.
    case tsx
    /// Java (`.java`). Appended after the launch languages so existing
    /// `all` indices stay stable.
    case java

    /// Every language in stable registry order.
    public static let all: [Language] = [
        .swift, .blood, .rust, .cpp, .c, .python, .typeScript, .tsx, .java,
    ]

    /// Detects a language from a file extension (case-insensitive).
    public static func fromExtension(_ ext: String) -> Language? {
        switch ext.lowercased() {
        case "swift": return .swift
        // TODO: confirm Blood's file extension once the compiler ships.
        case "blood": return .blood
        case "rs": return .rust
        case "cc", "cpp", "cxx", "c++", "hpp", "hh", "hxx": return .cpp
        case "c", "h": return .c
        case "py", "pyi": return .python
        case "ts", "mts", "cts": return .typeScript
        case "tsx": return .tsx
        case "java": return .java
        default: return nil
        }
    }

    /// Detects a language from a path's extension.
    public static func fromPath(_ path: String) -> Language? {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension
        guard !ext.isEmpty else { return nil }
        return fromExtension(ext)
    }

    public var name: String {
        switch self {
        case .swift: return "Swift"
        case .blood: return "Blood"
        case .rust: return "Rust"
        case .cpp: return "C++"
        case .c: return "C"
        case .python: return "Python"
        case .typeScript: return "TypeScript"
        case .tsx: return "TSX"
        case .java: return "Java"
        }
    }

    public var grammarStatus: GrammarStatus {
        switch self {
        case .blood: return .awaitingUpstream
        default: return .ready
        }
    }
}

/// Whether a grammar is wired up.
public enum GrammarStatus: Equatable, Sendable {
    /// Grammar crate/status chosen, integration pending.
    case planned
    /// Grammar integrated: parsing and highlighting work end to end.
    case ready
    /// No upstream grammar exists yet.
    case awaitingUpstream
}

/// Errors from parsing, query compilation and registry lookups.
public enum SyntaxError: Error, Equatable, CustomStringConvertible {
    case unknownLanguage(Language)
    case language(String)
    case highlightQuery(row: Int, column: Int, kind: String)
    case parseFailed
    case foldQuery(row: Int, column: Int, kind: String)
    case noFoldQuery(Language)
    case outlineQuery(row: Int, column: Int, kind: String)
    case noOutlineQuery(Language)

    public var description: String {
        switch self {
        case .unknownLanguage(let language):
            return "no grammar registered for \(language.name)"
        case .language(let message):
            return "could not load tree-sitter language: \(message)"
        case .highlightQuery(let row, let column, let kind):
            return "highlight query error (\(kind)) at \(row):\(column)"
        case .parseFailed:
            return "tree-sitter produced no tree"
        case .foldQuery(let row, let column, let kind):
            return "fold query error (\(kind)) at \(row):\(column)"
        case .noFoldQuery(let language):
            return "no fold query for \(language.name)"
        case .outlineQuery(let row, let column, let kind):
            return "outline query error (\(kind)) at \(row):\(column)"
        case .noOutlineQuery(let language):
            return "no outline query for \(language.name)"
        }
    }
}

/// Loads vendored `.scm` query files from the SwiftPM resource bundle.
enum QuerySources {
    private static func load(_ components: [String]) -> String {
        let relative = components.joined(separator: "/")
        let url = Bundle.module.url(forResource: relative, withExtension: nil)
            ?? Bundle.module.url(
                forResource: relative.replacingOccurrences(of: "Resources/", with: ""),
                withExtension: nil
            )
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("missing bundled KestrelSyntax query resource: \(relative)")
        }
        return text
    }

    static let highlightSwift = load(["Resources", "queries", "swift", "highlights.scm"])
    static let highlightRust = load(["Resources", "queries", "rust", "highlights.scm"])
    static let highlightC = load(["Resources", "queries", "c", "highlights.scm"])
    static let highlightCpp = load(["Resources", "queries", "cpp", "highlights.scm"])
    static let highlightPython = load(["Resources", "queries", "python", "highlights.scm"])
    static let highlightTypeScript = load(["Resources", "queries", "typescript", "highlights.scm"])
    static let highlightTsx = load(["Resources", "queries", "tsx", "highlights.scm"])
    static let highlightJava = load(["Resources", "queries", "java", "highlights.scm"])

    static let foldSwift = load(["Resources", "queries", "swift", "folds.scm"])
    static let foldRust = load(["Resources", "queries", "rust", "folds.scm"])
    static let foldC = load(["Resources", "queries", "c", "folds.scm"])
    static let foldCpp = load(["Resources", "queries", "cpp", "folds.scm"])
    static let foldPython = load(["Resources", "queries", "python", "folds.scm"])
    static let foldTypeScript = load(["Resources", "queries", "typescript", "folds.scm"])
    static let foldTsx = load(["Resources", "queries", "tsx", "folds.scm"])
    static let foldJava = load(["Resources", "queries", "java", "folds.scm"])

    static let outlineJava = load(["Resources", "queries", "java", "outline.scm"])

    static func highlight(for language: Language) -> String {
        switch language {
        case .swift: return highlightSwift
        case .rust: return highlightRust
        case .c: return highlightC
        case .cpp: return highlightCpp
        case .python: return highlightPython
        case .typeScript: return highlightTypeScript
        case .tsx: return highlightTsx
        case .java: return highlightJava
        case .blood: fatalError("Blood has no tree-sitter highlight query")
        }
    }

    static func definitionFile(for language: Language) -> TSLanguage? {
        switch language {
        case .swift: return .swift
        case .rust: return .rust
        case .c: return .c
        case .cpp: return .cpp
        case .python: return .python
        case .typeScript: return .typescript
        case .tsx: return .tsx
        case .java: return .java
        case .blood: return nil
        }
    }
}

/// Everything the engine needs to parse and highlight one language.
public struct LanguageDefinition: Equatable {
    public let language: Language
    private let treeSitterLanguageLoader: () -> TSLanguage
    public let highlightQuery: String

    public init(
        language: Language,
        treeSitterLanguage: @escaping () -> TSLanguage,
        highlightQuery: String
    ) {
        self.language = language
        self.treeSitterLanguageLoader = treeSitterLanguage
        self.highlightQuery = highlightQuery
    }

    public static func == (lhs: LanguageDefinition, rhs: LanguageDefinition) -> Bool {
        lhs.language == rhs.language && lhs.highlightQuery == rhs.highlightQuery
    }

    public var name: String { language.name }

    /// The tree-sitter language for this definition.
    public func treeSitterLanguage() -> TSLanguage {
        treeSitterLanguageLoader()
    }

    /// Compiles this definition's highlight query into a `Highlighter`.
    public func highlighter() throws -> Highlighter {
        try Highlighter.fromQuery(language: treeSitterLanguage(), source: highlightQuery)
    }

    /// Creates a `Parser` bound to this definition's grammar.
    public func parser() throws -> Parser {
        try Parser(definition: self)
    }
}

/// A collection of `LanguageDefinition`s grammars plug into.
public struct LanguageRegistry {
    private var _definitions: [LanguageDefinition] = []

    public init() {}

    /// The registry shipped with the Swift engine: every Ready grammar.
    public static func builtin() -> LanguageRegistry {
        var registry = LanguageRegistry()
        for definition in LanguageDefinition.builtinDefinitions() {
            registry.register(definition)
        }
        return registry
    }

    /// Adds (or replaces) the definition for `definition.language`.
    public mutating func register(_ definition: LanguageDefinition) {
        if let index = _definitions.firstIndex(where: { $0.language == definition.language }) {
            _definitions[index] = definition
        } else {
            _definitions.append(definition)
        }
    }

    /// The definition for `language`, if one is registered.
    public func get(_ language: Language) -> LanguageDefinition? {
        _definitions.first { $0.language == language }
    }

    /// All registered definitions, in registration order.
    public var definitions: [LanguageDefinition] { _definitions }

    public func isRegistered(_ language: Language) -> Bool {
        get(language) != nil
    }

    public var count: Int { _definitions.count }
    public var isEmpty: Bool { definitions.isEmpty }

    /// The definition for the language detected from `path`'s extension.
    public func definitionForPath(_ path: String) -> LanguageDefinition? {
        guard let language = Language.fromPath(path) else { return nil }
        return get(language)
    }

    public func parser(_ language: Language) throws -> Parser {
        guard let definition = get(language) else {
            throw SyntaxError.unknownLanguage(language)
        }
        return try definition.parser()
    }

    public func highlighter(_ language: Language) throws -> Highlighter {
        guard let definition = get(language) else {
            throw SyntaxError.unknownLanguage(language)
        }
        return try definition.highlighter()
    }

    public func folder(_ language: Language) throws -> Folder {
        guard let definition = get(language) else {
            throw SyntaxError.unknownLanguage(language)
        }
        return try definition.folder()
    }

    public func outliner(_ language: Language) throws -> Outliner {
        guard let definition = get(language) else {
            throw SyntaxError.unknownLanguage(language)
        }
        return try definition.outliner()
    }

    /// Highlights `source` for `language` with a non-tree-sitter fallback
    /// highlighter, if one exists (Blood only today).
    public func fallbackHighlight(_ language: Language, _ source: [UInt8]) -> [HighlightSpan]? {
        switch language {
        case .blood: return Blood.highlight(source)
        default: return nil
        }
    }
}

extension LanguageDefinition {
    /// Every grammar definition shipped in the builtin registry.
    public static func builtinDefinitions() -> [LanguageDefinition] {
        [
            LanguageDefinition(language: .rust, treeSitterLanguage: { .rust }, highlightQuery: QuerySources.highlightRust),
            LanguageDefinition(language: .swift, treeSitterLanguage: { .swift }, highlightQuery: QuerySources.highlightSwift),
            LanguageDefinition(language: .c, treeSitterLanguage: { .c }, highlightQuery: QuerySources.highlightC),
            LanguageDefinition(language: .cpp, treeSitterLanguage: { .cpp }, highlightQuery: QuerySources.highlightCpp),
            LanguageDefinition(language: .python, treeSitterLanguage: { .python }, highlightQuery: QuerySources.highlightPython),
            LanguageDefinition(language: .typeScript, treeSitterLanguage: { .typescript }, highlightQuery: QuerySources.highlightTypeScript),
            LanguageDefinition(language: .tsx, treeSitterLanguage: { .tsx }, highlightQuery: QuerySources.highlightTsx),
            LanguageDefinition(language: .java, treeSitterLanguage: { .java }, highlightQuery: QuerySources.highlightJava),
        ]
    }
}
