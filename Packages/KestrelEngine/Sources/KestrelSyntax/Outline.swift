// Document outline symbols (issue #194).
import Foundation

/// What kind of declaration an `OutlineSymbol` is.
public enum OutlineKind: String, CaseIterable, Hashable, Sendable {
    case `class`
    case interface
    case `enum`
    case record
    case annotation
    case method
    case constructor

    public static let all: [OutlineKind] = [
        .class, .interface, .enum, .record, .annotation, .method, .constructor,
    ]

    /// The query-capture suffix naming this kind (`"class"`, ...).
    public var captureSuffix: String { rawValue }

    /// The kind named by a capture suffix, if known.
    public static func fromCaptureSuffix(_ suffix: String) -> OutlineKind? {
        OutlineKind(rawValue: suffix)
    }
}

/// One declaration in a document outline.
public struct OutlineSymbol: Equatable, Hashable, Sendable {
    /// The declared name, decoded lossily from the source slice.
    public var name: String
    /// What kind of declaration this is.
    public var kind: OutlineKind
    /// Byte offset of the start of the name identifier.
    public var nameStartByte: Int
    /// Exclusive end byte of the name identifier.
    public var nameEndByte: Int
    /// Byte offset of the whole declaration node.
    public var startByte: Int
    /// Exclusive end byte of the whole declaration node.
    public var endByte: Int

    public init(
        name: String,
        kind: OutlineKind,
        nameStartByte: Int,
        nameEndByte: Int,
        startByte: Int,
        endByte: Int
    ) {
        self.name = name
        self.kind = kind
        self.nameStartByte = nameStartByte
        self.nameEndByte = nameEndByte
        self.startByte = startByte
        self.endByte = endByte
    }

    public func containsByte(_ byte: Int) -> Bool {
        startByte <= byte && byte < endByte
    }

    public func nameIn(_ source: [UInt8]) -> [UInt8]? {
        guard nameStartByte >= 0, nameEndByte <= source.count, nameStartByte <= nameEndByte else {
            return nil
        }
        return Array(source[nameStartByte..<nameEndByte])
    }
}

/// The outline query source shipped for `language`, if one exists.
public func outlineQueryFor(_ language: Language) -> String? {
    switch language {
    case .java: return QuerySources.outlineJava
    case .swift, .blood, .rust, .cpp, .c, .python, .typeScript, .tsx: return nil
    }
}

extension LanguageDefinition {
    /// Compiles this language's shipped outline query into an `Outliner`.
    public func outliner() throws -> Outliner {
        guard let source = outlineQueryFor(language) else {
            throw SyntaxError.noOutlineQuery(language)
        }
        return try Outliner.fromQuery(language: treeSitterLanguage(), source: source)
    }
}

/// A compiled outline query for one grammar.
public final class Outliner {
    private let query: TSQuery

    public convenience init(definition: LanguageDefinition) throws {
        guard let source = outlineQueryFor(definition.language) else {
            throw SyntaxError.noOutlineQuery(definition.language)
        }
        try self.init(language: definition.treeSitterLanguage(), source: source)
    }

    private init(language: TSLanguage, source: String) throws {
        do {
            let query = try TSQuery(language: language, source: source)
            guard query.captureNames.contains("range") else {
                throw SyntaxError.outlineQuery(row: 0, column: 0, kind: "MissingCapture(@range)")
            }
            self.query = query
        } catch let error as TSQueryCompileError {
            throw SyntaxError.outlineQuery(row: error.row, column: error.column, kind: error.kind)
        }
    }

    /// Compiles an arbitrary outline query `source` against `language`.
    public static func fromQuery(language: TSLanguage, source: String) throws -> Outliner {
        do {
            let query = try TSQuery(language: language, source: source)
            guard query.captureNames.contains("range") else {
                throw SyntaxError.outlineQuery(row: 0, column: 0, kind: "MissingCapture(@range)")
            }
            return Outliner(query: query)
        } catch let error as TSQueryCompileError {
            throw SyntaxError.outlineQuery(row: error.row, column: error.column, kind: error.kind)
        }
    }

    private init(query: TSQuery) {
        self.query = query
    }

    public var captureNames: [String] { query.captureNames }

    /// All outline symbols in `tree` (the parse of `source`), sorted by name
    /// position with exact duplicates removed.
    public func symbols(_ tree: SyntaxTree, _ source: [UInt8]) -> [OutlineSymbol] {
        let cursor = TSQueryCursor()
        let matches = cursor.matches(query: query, node: tree.rootNode)
        var symbols: [OutlineSymbol] = []
        for match in matches {
            var range: (Int, Int)?
            var nameInfo: (OutlineKind, Int, Int)?
            for capture in match.captures {
                guard let captureName = query.captureName(for: capture.index) else { continue }
                if captureName == "range" {
                    range = (capture.node.startByte, capture.node.endByte)
                } else if captureName.hasPrefix("name.") {
                    let suffix = String(captureName.dropFirst("name.".count))
                    if let kind = OutlineKind.fromCaptureSuffix(suffix) {
                        nameInfo = (kind, capture.node.startByte, capture.node.endByte)
                    }
                }
            }
            guard let (startByte, endByte) = range, let (kind, nameStart, nameEnd) = nameInfo else {
                continue
            }
            let nameStartByte = min(max(0, nameStart), source.count)
            let nameEndByte = max(nameStartByte, min(max(0, nameEnd), source.count))
            let symbolName = String(decoding: source[nameStartByte..<nameEndByte], as: UTF8.self)
            symbols.append(
                OutlineSymbol(
                    name: symbolName,
                    kind: kind,
                    nameStartByte: nameStartByte,
                    nameEndByte: nameEndByte,
                    startByte: min(max(0, startByte), source.count),
                    endByte: min(max(0, endByte), source.count)
                )
            )
        }
        symbols.sort { a, b in
            if a.nameStartByte != b.nameStartByte { return a.nameStartByte < b.nameStartByte }
            if a.startByte != b.startByte { return a.startByte < b.startByte }
            return a.endByte < b.endByte
        }
        var deduped: [OutlineSymbol] = []
        deduped.reserveCapacity(symbols.count)
        for symbol in symbols where deduped.last != symbol {
            deduped.append(symbol)
        }
        return deduped
    }
}
