// Code-folding ranges (port of kestrel-syntax fold.rs).
import Foundation

extension FoldRange {
    /// The lines hidden when this fold is collapsed:
    /// `startRow + 1 ... endRow` as a half-open range.
    public var hiddenLineRange: Range<Int> {
        (startRow + 1)..<(endRow + 1)
    }

    /// Number of hidden lines when collapsed (always ≥ 1 for tree ranges).
    public var hiddenLineCount: Int {
        max(0, endRow - startRow)
    }

    /// Whether `byte` lies within the folded node's byte span.
    public func containsByte(_ byte: Int) -> Bool {
        startByte <= byte && byte < endByte
    }
}

/// The fold query source shipped for `language`, if one exists.
public func foldQueryFor(_ language: Language) -> String? {
    switch language {
    case .rust: return QuerySources.foldRust
    case .swift: return QuerySources.foldSwift
    case .c: return QuerySources.foldC
    case .cpp: return QuerySources.foldCpp
    case .python: return QuerySources.foldPython
    case .typeScript: return QuerySources.foldTypeScript
    case .tsx: return QuerySources.foldTsx
    case .java: return QuerySources.foldJava
    case .blood: return nil
    }
}

extension LanguageDefinition {
    /// Compiles this language's shipped fold query into a `Folder`.
    public func folder() throws -> Folder {
        guard let source = foldQueryFor(language) else {
            throw SyntaxError.noFoldQuery(language)
        }
        return try Folder.fromQuery(language: treeSitterLanguage(), source: source)
    }
}

/// A compiled fold query for one grammar.
public final class Folder {
    private let query: TSQuery

    public convenience init(definition: LanguageDefinition) throws {
        guard let source = foldQueryFor(definition.language) else {
            throw SyntaxError.noFoldQuery(definition.language)
        }
        try self.init(language: definition.treeSitterLanguage(), source: source)
    }

    /// Compiles `source` against `language` (Rust `Folder::from_query`).
    public static func fromQuery(language: TSLanguage, source: String) throws -> Folder {
        try Folder(language: language, source: source)
    }

    /// Compiles an arbitrary fold query `source` against `language`.
    public init(language: TSLanguage, source: String) throws {
        do {
            let query = try TSQuery(language: language, source: source)
            guard query.captureNames.contains("fold") else {
                throw SyntaxError.foldQuery(row: 0, column: 0, kind: "MissingCapture(@fold)")
            }
            self.query = query
        } catch let error as TSQueryCompileError {
            throw SyntaxError.foldQuery(row: error.row, column: error.column, kind: error.kind)
        }
    }

    /// Capture names defined by the query, in capture-index order.
    public var captureNames: [String] { query.captureNames }

    /// All fold ranges in `tree` (the parse of `source`).
    public func foldRanges(_ tree: SyntaxTree, _ source: [UInt8]) -> [FoldRange] {
        let cursor = TSQueryCursor()
        let matches = cursor.matches(query: query, node: tree.rootNode)
        var folds: [FoldRange] = []
        for queryMatch in matches {
            for capture in queryMatch.captures {
                guard query.captureName(for: capture.index) == "fold" else { continue }
                let node = capture.node
                let start = node.startPoint
                let end = node.endPoint
                if end.row <= start.row { continue }
                folds.append(
                    FoldRange(
                        startByte: min(node.startByte, source.count),
                        endByte: min(node.endByte, source.count),
                        startRow: start.row,
                        endRow: end.row
                    )
                )
            }
        }
        return sortAndDedupFolds(folds)
    }
}

/// Sorts outermost-first and removes exact duplicate ranges.
func sortAndDedupFolds(_ folds: [FoldRange]) -> [FoldRange] {
    let sorted = folds.sorted { a, b in
        if a.startByte != b.startByte { return a.startByte < b.startByte }
        if a.endByte != b.endByte { return a.endByte > b.endByte }
        return a.endRow < b.endRow
    }
    var out: [FoldRange] = []
    out.reserveCapacity(sorted.count)
    for fold in sorted where out.last != fold {
        out.append(fold)
    }
    return out
}

/// Fold ranges for `language` without a caller-managed `Folder`: the
/// tree-sitter query path when a grammar + tree are available, lexical
/// bracket folds otherwise (Blood, missing tree).
public func foldRangesBestEffort(
    _ language: Language,
    tree: SyntaxTree?,
    source: [UInt8]
) -> [FoldRange] {
    if let tree {
        if let folder = try? LanguageRegistry.builtin().folder(language) {
            return folder.foldRanges(tree, source)
        }
    }
    return lexicalFolds(source, language)
}

/// Lexical folds: every bracket pair whose endpoints lie on different lines
/// folds the lines between them. Rows are counted by `\n`.
public func lexicalFolds(_ source: [UInt8], _ language: Language) -> [FoldRange] {
    let index = BracketIndex.build(source, language)
    var folds: [FoldRange] = []
    func rowOf(_ byte: Int) -> Int {
        let limit = max(0, min(byte, source.count))
        var row = 0
        if limit > 0 {
            for i in 0..<limit where source[i] == 0x0A {
                row += 1
            }
        }
        return row
    }
    for pair in index.pairs {
        let startRow = rowOf(pair.openByte)
        let endRow = rowOf(pair.closeByte)
        if endRow > startRow {
            folds.append(
                FoldRange(
                    startByte: pair.openByte,
                    endByte: pair.closeByte + 1,
                    startRow: startRow,
                    endRow: endRow
                )
            )
        }
    }
    return sortAndDedupFolds(folds)
}
