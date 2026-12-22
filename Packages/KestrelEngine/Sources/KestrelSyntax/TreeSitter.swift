// Typed Swift wrappers over the vendored tree-sitter 0.25.10 C runtime
// (`CTreeSitter`). The C target exposes only prefixed opaque handles
// (`kts.h`); everything public in KestrelSyntax speaks Swift types.
import CTreeSitter
import Foundation

/// A tree-sitter grammar language pointer.
public struct TSLanguage: Equatable {
    fileprivate let raw: UnsafeRawPointer

    fileprivate init(raw: UnsafeRawPointer) {
        self.raw = raw
    }

    public static func == (lhs: TSLanguage, rhs: TSLanguage) -> Bool {
        lhs.raw == rhs.raw
    }

    /// Grammar languages vendored into `CTreeSitter` (ABI 13–15).
    public static let swift = TSLanguage(raw: kts_language_swift()!)
    public static let rust = TSLanguage(raw: kts_language_rust()!)
    public static let c = TSLanguage(raw: kts_language_c()!)
    public static let cpp = TSLanguage(raw: kts_language_cpp()!)
    public static let python = TSLanguage(raw: kts_language_python()!)
    public static let typescript = TSLanguage(raw: kts_language_typescript()!)
    public static let tsx = TSLanguage(raw: kts_language_tsx()!)
    public static let java = TSLanguage(raw: kts_language_java()!)
}

/// Zero-based (row, byte-column) point, tree-sitter coordinate contract.
public struct TSPoint: Equatable, Hashable, Sendable {
    public var row: Int
    public var column: Int

    public init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    init(_ point: kts_point) {
        self.row = Int(point.row)
        self.column = Int(point.column)
    }
}

/// A raw tree-sitter `InputEdit` (byte offsets in old/new source + points).
public struct TSInputEdit: Equatable, Sendable {
    public var startByte: Int
    public var oldEndByte: Int
    public var newEndByte: Int
    public var startPoint: TSPoint
    public var oldEndPoint: TSPoint
    public var newEndPoint: TSPoint

    public init(
        startByte: Int,
        oldEndByte: Int,
        newEndByte: Int,
        startPoint: TSPoint,
        oldEndPoint: TSPoint,
        newEndPoint: TSPoint
    ) {
        self.startByte = startByte
        self.oldEndByte = oldEndByte
        self.newEndByte = newEndByte
        self.startPoint = startPoint
        self.oldEndPoint = oldEndPoint
        self.newEndPoint = newEndPoint
    }
}

/// Errors thrown while compiling a tree-sitter query.
public struct TSQueryCompileError: Error, Equatable, Sendable {
    public var row: Int
    public var column: Int
    /// Tree-sitter error kind name (`NodeType`, `Syntax`, `Field`, ...).
    public var kind: String
}

/// An owned tree-sitter parse tree.
public final class TSTree {
    let raw: OpaquePointer

    init(raw: OpaquePointer) {
        self.raw = raw
    }

    deinit {
        kts_tree_delete(raw)
    }

    /// An independent clone sharing immutable subtrees (tree-sitter refcount).
    public func copy() -> TSTree {
        TSTree(raw: kts_tree_copy(raw)!)
    }

    /// Applies an incremental edit in preparation for reparsing.
    public func edit(_ edit: TSInputEdit) {
        var rawEdit = kts_input_edit()
        rawEdit.start_byte = UInt32(clamping: edit.startByte)
        rawEdit.old_end_byte = UInt32(clamping: edit.oldEndByte)
        rawEdit.new_end_byte = UInt32(clamping: edit.newEndByte)
        rawEdit.start_point = kts_point(row: UInt32(clamping: edit.startPoint.row), column: UInt32(clamping: edit.startPoint.column))
        rawEdit.old_end_point = kts_point(row: UInt32(clamping: edit.oldEndPoint.row), column: UInt32(clamping: edit.oldEndPoint.column))
        rawEdit.new_end_point = kts_point(row: UInt32(clamping: edit.newEndPoint.row), column: UInt32(clamping: edit.newEndPoint.column))
        kts_tree_edit(raw, &rawEdit)
    }

    /// The root node, retaining this tree for the node's lifetime.
    public func rootNode() -> TSNode {
        TSNode(raw: kts_tree_root_node(raw), tree: self)
    }

    /// Ranges (new-tree coordinates) whose structure changed versus `newer`.
    public func changedRanges(to newer: TSTree) -> [Range<Int>] {
        var ranges: UnsafeMutablePointer<kts_range>?
        let count = kts_tree_changed_ranges(raw, newer.raw, &ranges)
        guard count > 0, let ranges else { return [] }
        defer { kts_ranges_free(ranges) }
        var out: [Range<Int>] = []
        out.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            let range = ranges[i]
            out.append(Int(range.start_byte)..<Int(range.end_byte))
        }
        return out
    }
}

/// A node in a tree-sitter tree (value type; retains its owning tree).
public struct TSNode: Equatable {
    let raw: kts_node
    let tree: TSTree

    init(raw: kts_node, tree: TSTree) {
        self.raw = raw
        self.tree = tree
    }

    public static func == (lhs: TSNode, rhs: TSNode) -> Bool {
        kts_node_eq(lhs.raw, rhs.raw)
    }

    public var isNull: Bool { kts_node_is_null(raw) }
    public var kind: String { String(cString: kts_node_type(raw)) }
    public var startByte: Int { Int(kts_node_start_byte(raw)) }
    public var endByte: Int { Int(kts_node_end_byte(raw)) }
    public var startPoint: TSPoint { TSPoint(kts_node_start_point(raw)) }
    public var endPoint: TSPoint { TSPoint(kts_node_end_point(raw)) }
    public var isNamed: Bool { kts_node_is_named(raw) }
    public var isMissing: Bool { kts_node_is_missing(raw) }
    public var hasError: Bool { kts_node_has_error(raw) }
    public var childCount: Int { Int(kts_node_child_count(raw)) }

    public func parent() -> TSNode? {
        let node = kts_node_parent(raw)
        return kts_node_is_null(node) ? nil : TSNode(raw: node, tree: tree)
    }

    public func child(_ index: Int) -> TSNode? {
        guard index >= 0, index < childCount else { return nil }
        let node = kts_node_child(raw, UInt32(index))
        return kts_node_is_null(node) ? nil : TSNode(raw: node, tree: tree)
    }

    public var children: [TSNode] {
        (0..<childCount).compactMap { child($0) }
    }

    /// S-expression rendering of the subtree (tests/debugging).
    public func toSexp() -> String {
        guard let pointer = kts_node_string(raw) else { return "" }
        defer { kts_string_free(pointer) }
        return String(cString: pointer)
    }
}

/// A compiled tree-sitter query.
public final class TSQuery {
    let raw: OpaquePointer
    public let captureNames: [String]

    public init(language: TSLanguage, source: String) throws {
        let bytes = Array(source.utf8)
        var errorOffset: UInt32 = 0
        var errorKind: Int32 = 0
        let raw: OpaquePointer? = bytes.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress?.withMemoryRebound(to: CChar.self, capacity: bytes.count) { $0 }
            return kts_query_new(language.raw, base, UInt32(clamping: bytes.count), &errorOffset, &errorKind)
        }
        guard let raw else {
            let offset = Int(errorOffset)
            let (row, column) = Self.rowAndColumn(in: bytes, at: offset)
            throw TSQueryCompileError(row: row, column: column, kind: Self.kindName(errorKind))
        }
        self.raw = raw
        var names: [String] = []
        let count = Int(kts_query_capture_count(raw))
        names.reserveCapacity(count)
        for index in 0..<count {
            var length: UInt32 = 0
            if let pointer = kts_query_capture_name(raw, UInt32(index), &length) {
                let bytes = UnsafeBufferPointer(start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self), count: Int(length))
                names.append(String(decoding: bytes, as: UTF8.self))
            }
        }
        self.captureNames = names
    }

    deinit {
        kts_query_delete(raw)
    }

    private static func rowAndColumn(in bytes: [UInt8], at offset: Int) -> (Int, Int) {
        let clamped = max(0, min(offset, bytes.count))
        var row = 0
        var lastNewline = -1
        for index in 0..<clamped where bytes[index] == 0x0A {
            row += 1
            lastNewline = index
        }
        return (row, clamped - lastNewline - 1)
    }

    private static func kindName(_ kind: Int32) -> String {
        switch kind {
        case 1: return "Syntax"
        case 2: return "NodeType"
        case 3: return "Field"
        case 4: return "Capture"
        case 5: return "Structure"
        case 6: return "Language"
        default: return "None"
        }
    }

    /// Capture index → name lookup (query-order).
    public func captureName(for index: UInt32) -> String? {
        Int(index) < captureNames.count ? captureNames[Int(index)] : nil
    }
}

/// One capture of a query match.
public struct TSQueryCapture {
    public let node: TSNode
    public let index: UInt32
}

/// One query match, with captures copied out of the cursor.
public struct TSQueryMatch {
    public let id: UInt32
    public let patternIndex: Int
    public let captures: [TSQueryCapture]
}

/// A cursor executing a compiled query over a tree range.
public final class TSQueryCursor {
    let raw: OpaquePointer

    public init() {
        self.raw = kts_query_cursor_new()!
    }

    deinit {
        kts_query_cursor_delete(raw)
    }

    /// Restricts matching to nodes intersecting `range` (clamped bytes).
    @discardableResult
    public func setByteRange(_ range: Range<Int>) -> Bool {
        let start = UInt32(clamping: max(0, range.lowerBound))
        let end = UInt32(clamping: max(0, range.upperBound))
        return kts_query_cursor_set_byte_range(raw, start, end)
    }

    /// Runs `query` from `node` and returns all matches, copying captures.
    public func matches(query: TSQuery, node: TSNode) -> [TSQueryMatch] {
        kts_query_cursor_exec(raw, query.raw, node.raw)
        var result: [TSQueryMatch] = []
        var match = kts_match()
        while kts_query_cursor_next_match(raw, &match) {
            var captures: [TSQueryCapture] = []
            captures.reserveCapacity(Int(match.capture_count))
            if let pointer = match.captures {
                for i in 0..<Int(match.capture_count) {
                    let capture = pointer[i]
                    captures.append(
                        TSQueryCapture(
                            node: TSNode(raw: capture.node, tree: node.tree),
                            index: capture.index
                        )
                    )
                }
            }
            result.append(
                TSQueryMatch(
                    id: match.id,
                    patternIndex: Int(match.pattern_index),
                    captures: captures
                )
            )
        }
        return result
    }
}

/// A parser bound to one grammar.
public final class TSParser {
    let raw: OpaquePointer

    public init() {
        self.raw = kts_parser_new()!
    }

    deinit {
        kts_parser_delete(raw)
    }

    /// Sets the grammar; false when the language ABI is incompatible.
    public func setLanguage(_ language: TSLanguage) -> Bool {
        kts_parser_set_language(raw, language.raw)
    }

    public var language: TSLanguage? {
        guard let pointer = kts_parser_language(raw) else { return nil }
        return TSLanguage(raw: pointer)
    }

    /// Parses `source`, optionally reusing `oldTree`.
    public func parse(source: [UInt8], oldTree: TSTree? = nil) -> TSTree? {
        let rawTree: OpaquePointer? = source.withUnsafeBufferPointer { buffer in
            kts_parser_parse(
                raw,
                oldTree?.raw,
                buffer.baseAddress,
                UInt32(clamping: buffer.count),
                nil,
                nil
            )
        }
        return rawTree.map(TSTree.init(raw:))
    }

    /// Parses `source`, polling `shouldContinue` via tree-sitter's progress
    /// callback; returns nil when the callback asks to abandon the parse.
    public func parseCancellable(
        source: [UInt8],
        oldTree: TSTree? = nil,
        shouldContinue: @escaping () -> Bool
    ) -> TSTree? {
        let box = ProgressBox(shouldContinue: shouldContinue)
        let context = Unmanaged.passUnretained(box).toOpaque()
        let rawTree: OpaquePointer? = source.withUnsafeBufferPointer { buffer in
            kts_parser_parse(
                raw,
                oldTree?.raw,
                buffer.baseAddress,
                UInt32(clamping: buffer.count),
                ktsProgressTrampoline,
                context
            )
        }
        withExtendedLifetime(box) {}
        return rawTree.map(TSTree.init(raw:))
    }
}

private final class ProgressBox {
    let shouldContinue: () -> Bool
    init(shouldContinue: @escaping () -> Bool) {
        self.shouldContinue = shouldContinue
    }
}

private func ktsProgressTrampoline(_ context: UnsafeMutableRawPointer?) -> Bool {
    guard let context else { return true }
    let box = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue()
    // The C shim returns true to stop the parse.
    return !box.shouldContinue()
}
