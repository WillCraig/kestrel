// Incremental tree-sitter parsing and tree helpers.
import Foundation

/// An owned parse tree (wraps a tree-sitter tree).
public final class SyntaxTree {
    private let tree: TSTree

    init(tree: TSTree) {
        self.tree = tree
    }

    /// Independent clone sharing immutable subtrees (Rust `SyntaxTree::clone`).
    public func clone() -> SyntaxTree {
        SyntaxTree(tree: tree.copy())
    }

    /// The root node of the tree.
    public var rootNode: TSNode { tree.rootNode() }

    /// Raw tree-sitter tree access.
    public var rawTree: TSTree { tree }

    /// S-expression rendering of the tree.
    public func toSexp() -> String {
        rootNode.toSexp()
    }

    /// Whether the tree contains any `ERROR` nodes.
    public var hasError: Bool { rootNode.hasError }

    /// Byte length of the parsed source (root node's end byte).
    public var lenBytes: Int { rootNode.endByte }

    /// Whether any node in the tree is `MISSING` (used by incremental fallback).
    public var hasMissing: Bool {
        var stack: [TSNode] = [rootNode]
        while let node = stack.popLast() {
            if node.isMissing { return true }
            let count = node.childCount
            for i in 0..<count {
                if let child = node.child(i) {
                    stack.append(child)
                }
            }
        }
        return false
    }

    /// Tells this tree that `oldSource[range]` was replaced by `inserted`,
    /// in preparation for an incremental reparse of the new source.
    ///
    /// Ranges past the end of `oldSource` are clamped; an inverted range is
    /// treated as empty at its clamped start. Never crashes.
    public func editForReplacement(
        oldSource: [UInt8],
        range: Range<Int>,
        inserted: [UInt8]
    ) {
        let startByte = min(max(0, range.lowerBound), oldSource.count)
        let oldEndByte = max(min(max(0, range.upperBound), oldSource.count), startByte)
        let startPosition = pointAt(oldSource, startByte)
        let oldEndPosition: TSPoint
        if oldEndByte == startByte {
            oldEndPosition = startPosition
        } else {
            oldEndPosition = pointAt(oldSource, oldEndByte)
        }
        let newEndPosition = advancePoint(startPosition, inserted)
        tree.edit(
            TSInputEdit(
                startByte: startByte,
                oldEndByte: oldEndByte,
                newEndByte: startByte + inserted.count,
                startPoint: startPosition,
                oldEndPoint: oldEndPosition,
                newEndPoint: newEndPosition
            )
        )
    }

    /// Applies a raw tree-sitter `InputEdit`.
    public func edit(_ edit: TSInputEdit) {
        tree.edit(edit)
    }

    /// Byte ranges of `other` (newer tree) whose nodes differ from this tree.
    public func changedRanges(_ other: SyntaxTree) -> [Range<Int>] {
        tree.changedRanges(to: other.tree)
    }

    /// Underlying tree-sitter tree for wrappers.
    func tsTree() -> TSTree { tree }
}

/// A tree-sitter parser bound to one grammar.
public final class Parser {
    private let inner: TSParser
    public let definition: LanguageDefinition

    /// Creates a parser for `definition`'s grammar.
    public init(definition: LanguageDefinition) throws {
        let parser = TSParser()
        guard parser.setLanguage(definition.treeSitterLanguage()) else {
            throw SyntaxError.language("incompatible language version or parser")
        }
        self.inner = parser
        self.definition = definition
    }

    public var language: Language { definition.language }

    /// Parses `source`, reusing `oldTree` for an incremental reparse when
    /// given, unless it contains `ERROR`/`MISSING` nodes (issue #128).
    public func parse(_ source: [UInt8], oldTree: SyntaxTree? = nil) throws -> SyntaxTree {
        let reusable = reusableTree(oldTree)
        guard let tree = inner.parse(source: source, oldTree: reusable?.tsTree()) else {
            throw SyntaxError.parseFailed
        }
        return SyntaxTree(tree: tree)
    }

    /// Like `parse`, but polls `shouldContinue` from tree-sitter's parse
    /// progress callback and abandons the parse when it returns false.
    public func parseCancellable(
        _ source: [UInt8],
        oldTree: SyntaxTree? = nil,
        shouldContinue: @escaping () -> Bool
    ) throws -> SyntaxTree {
        let reusable = reusableTree(oldTree)
        guard let tree = inner.parseCancellable(
            source: source,
            oldTree: reusable?.tsTree(),
            shouldContinue: shouldContinue
        ) else {
            throw SyntaxError.parseFailed
        }
        return SyntaxTree(tree: tree)
    }

    /// Parses UTF-8 `source`.
    public func parseStr(_ source: String, oldTree: SyntaxTree? = nil) throws -> SyntaxTree {
        try parse(Array(source.utf8), oldTree: oldTree)
    }
}

/// The old tree to reuse for an incremental parse, if any. An old tree with
/// `ERROR` or `MISSING` nodes is not reused (issue #128).
func reusableTree(_ oldTree: SyntaxTree?) -> SyntaxTree? {
    guard let oldTree else { return nil }
    if oldTree.hasError || oldTree.hasMissing { return nil }
    return oldTree
}

/// Zero-based (row, byte-column) point at `byte` in `source`.
func pointAt(_ source: [UInt8], _ byte: Int) -> TSPoint {
    let clamped = max(0, min(byte, source.count))
    var row = 0
    var lastNewline = -1
    if clamped > 0 {
        for index in 0..<clamped where source[index] == 0x0A {
            row += 1
            lastNewline = index
        }
    }
    let column = clamped - lastNewline - 1
    return TSPoint(row: row, column: column)
}

/// Advances `start` by the span of `inserted` (rows count `\n` bytes,
/// columns are byte counts).
func advancePoint(_ start: TSPoint, _ inserted: [UInt8]) -> TSPoint {
    let newlines = inserted.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
    if newlines == 0 {
        return TSPoint(row: start.row, column: start.column + inserted.count)
    }
    let lastNewline = inserted.lastIndex(of: 0x0A).map { inserted.distance(from: inserted.startIndex, to: $0) } ?? 0
    return TSPoint(row: start.row + newlines, column: inserted.count - lastNewline - 1)
}
