// Highlight queries: turning parse trees into styled spans.
import Foundation

/// Compiled highlight query for one grammar.
public final class Highlighter {
    private let query: TSQuery
    private let scopesByCapture: [Scope?]
    public let language: TSLanguage

    /// Compiles `source` against `language` (Rust `Highlighter::from_query`).
    public static func fromQuery(language: TSLanguage, source: String) throws -> Highlighter {
        try Highlighter(language: language, source: source)
    }

    /// Compiles `definition`'s highlight query.
    public convenience init(definition: LanguageDefinition) throws {
        try self.init(language: definition.treeSitterLanguage(), source: definition.highlightQuery)
    }

    /// Compiles an arbitrary highlight `source` against `language`.
    public init(language: TSLanguage, source: String) throws {
        do {
            let query = try TSQuery(language: language, source: source)
            self.query = query
            self.language = language
            self.scopesByCapture = query.captureNames.map { Scope.fromCaptureName($0) }
        } catch let error as TSQueryCompileError {
            throw SyntaxError.highlightQuery(row: error.row, column: error.column, kind: error.kind)
        }
    }

    /// Capture names defined by the query, in capture-index order.
    public var captureNames: [String] { query.captureNames }

    /// The scope `name` maps to, per `Scope.fromCaptureName`.
    public func scopeForCaptureName(_ name: String) -> Scope? {
        Scope.fromCaptureName(name)
    }

    /// Highlights `source[range]` of `tree` (the tree parse of `source`).
    public func highlight(
        _ tree: SyntaxTree,
        _ source: [UInt8],
        _ range: Range<Int>
    ) -> [HighlightSpan] {
        let start = max(0, min(range.lowerBound, source.count))
        let end = max(0, min(range.upperBound, source.count))
        if start >= end {
            return []
        }
        let cursor = TSQueryCursor()
        cursor.setByteRange(start..<end)
        let matches = cursor.matches(query: query, node: tree.rootNode)
        var raw: [(Int, Int, Scope, UInt32)] = []
        for match in matches {
            for capture in match.captures {
                guard Int(capture.index) < scopesByCapture.count,
                      let scope = scopesByCapture[Int(capture.index)] else {
                    continue
                }
                let captureStart = max(capture.node.startByte, start)
                let captureEnd = min(capture.node.endByte, end)
                if captureStart < captureEnd {
                    raw.append((captureStart, captureEnd, scope, capture.index))
                }
            }
        }
        if raw.isEmpty { return [] }
        return resolveOverlaps(raw, rangeStart: start, rangeEnd: end)
    }

    /// Highlights the whole of `source`.
    public func highlightAll(_ tree: SyntaxTree, _ source: [UInt8]) -> [HighlightSpan] {
        highlight(tree, source, 0..<source.count)
    }
}

/// Resolves overlapping `(start, end, scope, capture_index)` captures into
/// sorted, disjoint, coalesced spans clipped to `rangeStart..<rangeEnd`.
///
/// Sweep-line over capture endpoints sorted once into a single events vector
/// (ends before starts at each position). Winner key is `(length,
/// reversedCaptureIndex)` ascending: shortest wins; same-range ties go to the
/// capture defined later in the query. Adjacent same-scope segments coalesce.
func resolveOverlaps(
    _ raw: [(Int, Int, Scope, UInt32)],
    rangeStart: Int,
    rangeEnd: Int
) -> [HighlightSpan] {
    struct Key: Hashable {
        let length: Int
        let capture: UInt32
    }
    // (position, kind, length, capture, scope); kind 0 = end, 1 = start.
    var events: [(Int, UInt8, Int, UInt32, Scope)] = []
    events.reserveCapacity(raw.count * 2)
    for (spanStart, spanEnd, scope, captureIndex) in raw {
        let length = spanEnd - spanStart
        events.append((spanStart, 1, length, captureIndex, scope))
        events.append((spanEnd, 0, length, captureIndex, scope))
    }
    events.sort { lhs, rhs in
        if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
        if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
        if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
        return lhs.3 > rhs.3
    }

    var active: [Key: (Scope, Int)] = [:]

    func winnerKey() -> Key? {
        var best: Key?
        for key in active.keys {
            guard let current = best else {
                best = key
                continue
            }
            if key.length < current.length
                || (key.length == current.length && key.capture > current.capture)
            {
                best = key
            }
        }
        return best
    }

    var spans: [HighlightSpan] = []
    func emitSegment(start: Int, end: Int) {
        guard let key = winnerKey(), let (scope, _) = active[key] else { return }
        if let last = spans.last, last.scope == scope, last.endByte == start {
            spans[spans.count - 1].endByte = end
            return
        }
        spans.append(HighlightSpan(startByte: start, endByte: end, scope: scope))
    }

    var segmentStart = rangeStart
    var index = 0
    while index < events.count {
        let pos = events[index].0
        if pos > segmentStart {
            emitSegment(start: segmentStart, end: pos)
            segmentStart = pos
        }
        while index < events.count && events[index].0 == pos {
            let (_, kind, length, capture, scope) = events[index]
            let key = Key(length: length, capture: capture)
            if kind == 0 {
                if var entry = active[key] {
                    entry.1 = max(0, entry.1 - 1)
                    if entry.1 == 0 {
                        active.removeValue(forKey: key)
                    } else {
                        active[key] = entry
                    }
                }
            } else {
                if var entry = active[key] {
                    entry.1 += 1
                    active[key] = entry
                } else {
                    active[key] = (scope, 1)
                }
            }
            index += 1
        }
    }
    if segmentStart < rangeEnd {
        emitSegment(start: segmentStart, end: rangeEnd)
    }
    return spans
}
