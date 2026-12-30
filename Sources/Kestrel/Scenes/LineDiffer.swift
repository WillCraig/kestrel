import Foundation

/// One rendered diff line, terminator included in `text`.
struct DiffLine: Equatable {
    var kind: DiffLineKind
    var text: String
    var oldLineNumber: Int?
    var newLineNumber: Int?
}

enum DiffLineKind: Equatable {
    case context
    case added
    case removed
}

/// A hunk expanded with unchanged context lines around the change
/// for display. Line ranges are 0-based, half-open.
struct DiffHunk: Equatable, Identifiable {
    var oldRange: Range<Int>
    var newRange: Range<Int>
    var lines: [DiffLine]

    var id: String { "\(oldRange.lowerBound)-\(newRange.lowerBound)" }

    /// Unified-diff header, e.g. `@@ -3,2 +3,3 @@` (1-based start).
    var header: String {
        func part(_ range: Range<Int>) -> String {
            let start = range.isEmpty ? range.lowerBound : range.lowerBound + 1
            return "\(start),\(range.count)"
        }
        return "@@ -\(part(oldRange)) +\(part(newRange)) @@"
    }
}

/// Pure-Swift line differ for the external-change diff sheet. The
/// change set comes from the standard library's `CollectionDifference`
/// (Myers); only display context expansion lives here.
enum LineDiffer {
    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines: [String] = []
        var start = text.startIndex
        var index = text.startIndex
        while index < text.endIndex {
            // A line ends at "\n" or the CRLF cluster "\r\n" — one
            // Character in Swift, so comparing against "\n" alone would
            // never match a CRLF file and return it as a single line
            // (P3B review blocker).
            let character = text[index]
            if character == "\n" || character == "\r\n" {
                let end = text.index(after: index)
                lines.append(String(text[start..<end]))
                start = end
            }
            index = text.index(after: index)
        }
        if start < text.endIndex {
            lines.append(String(text[start..<text.endIndex]))
        }
        return lines
    }

    private enum Op {
        case equal(old: Int, new: Int)
        case delete(old: Int)
        case insert(new: Int)
    }

    private static func isEqual(_ op: Op) -> Bool {
        if case .equal = op { return true }
        return false
    }

    private static func ops(oldLines: [String], newLines: [String]) -> [Op] {
        let difference = newLines.difference(from: oldLines)
        var removals = Set<Int>()
        var insertions = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removals.insert(offset)
            case .insert(let offset, _, _): insertions.insert(offset)
            }
        }
        var ops: [Op] = []
        ops.reserveCapacity(oldLines.count + newLines.count)
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < oldLines.count || newIndex < newLines.count {
            if oldIndex < oldLines.count, removals.contains(oldIndex) {
                ops.append(.delete(old: oldIndex))
                oldIndex += 1
            } else if newIndex < newLines.count, insertions.contains(newIndex) {
                ops.append(.insert(new: newIndex))
                newIndex += 1
            } else if oldIndex < oldLines.count, newIndex < newLines.count {
                ops.append(.equal(old: oldIndex, new: newIndex))
                oldIndex += 1
                newIndex += 1
            } else if oldIndex < oldLines.count {
                ops.append(.delete(old: oldIndex))
                oldIndex += 1
            } else {
                ops.append(.insert(new: newIndex))
                newIndex += 1
            }
        }
        return ops
    }

    /// Display hunks with `context` unchanged lines around each change;
    /// change runs whose context windows overlap or touch
    /// (`gap <= 2 * context`) merge into one hunk.
    static func displayHunks(old: String, new: String, context: Int = 3) -> [DiffHunk] {
        let context = max(0, context)
        let oldLines = splitLines(old)
        let newLines = splitLines(new)
        let ops = self.ops(oldLines: oldLines, newLines: newLines)

        var runs: [Range<Int>] = []
        var index = 0
        while index < ops.count {
            if isEqual(ops[index]) {
                index += 1
                continue
            }
            let start = index
            while index < ops.count, !isEqual(ops[index]) {
                index += 1
            }
            runs.append(start..<index)
        }
        guard !runs.isEmpty else { return [] }

        var merged: [Range<Int>] = []
        for run in runs {
            if let last = merged.last, run.lowerBound - last.upperBound <= 2 * context {
                merged[merged.count - 1] = last.lowerBound..<run.upperBound
            } else {
                merged.append(run)
            }
        }

        return merged.map { run in
            let start = max(0, run.lowerBound - context)
            let end = min(ops.count, run.upperBound + context)
            // Lines consumed before this window begins: equals and
            // removals advance the old side, equals and insertions the
            // new side. Without this cursor a context-0 hunk that
            // begins with a change would anchor its empty side at 0
            // instead of at the insertion/deletion point
            // (P3B review blocker).
            var oldBefore = 0
            var newBefore = 0
            for op in ops[..<start] {
                switch op {
                case .equal: oldBefore += 1; newBefore += 1
                case .delete: oldBefore += 1
                case .insert: newBefore += 1
                }
            }
            return makeHunk(
                ops: Array(ops[start..<end]),
                oldLines: oldLines,
                newLines: newLines,
                initialOld: oldBefore,
                initialNew: newBefore)
        }
    }

    private static func makeHunk(
        ops: [Op], oldLines: [String], newLines: [String],
        initialOld: Int, initialNew: Int
    ) -> DiffHunk {
        var lines: [DiffLine] = []
        var oldStart: Int?
        var oldEnd = 0
        var newStart: Int?
        var newEnd = 0
        var insertionOld = initialOld
        var insertionNew = initialNew
        var sawChange = false

        for op in ops {
            switch op {
            case .equal(let o, let n):
                lines.append(
                    DiffLine(
                        kind: .context, text: oldLines[o],
                        oldLineNumber: o + 1, newLineNumber: n + 1))
                if !sawChange {
                    insertionOld = o + 1
                    insertionNew = n + 1
                }
            case .delete(let o):
                sawChange = true
                if oldStart == nil { oldStart = o }
                oldEnd = o + 1
                lines.append(
                    DiffLine(
                        kind: .removed, text: oldLines[o],
                        oldLineNumber: o + 1, newLineNumber: nil))
            case .insert(let n):
                sawChange = true
                if newStart == nil { newStart = n }
                newEnd = n + 1
                lines.append(
                    DiffLine(
                        kind: .added, text: newLines[n],
                        oldLineNumber: nil, newLineNumber: n + 1))
            }
        }

        let oldRange = oldStart.map { $0..<oldEnd } ?? insertionOld..<insertionOld
        let newRange = newStart.map { $0..<newEnd } ?? insertionNew..<insertionNew
        return DiffHunk(oldRange: oldRange, newRange: newRange, lines: lines)
    }
}
