import Foundation
import KestrelGit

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
/// for display, carrying the core `oldRange`/`newRange` of the change
/// itself so stage/unstage apply it verbatim.
struct DiffHunk: Equatable, Identifiable {
    var core: GitHunk
    var lines: [DiffLine]

    var id: String { "\(core.oldRange.lowerBound)-\(core.newRange.lowerBound)" }
    var oldRange: Range<Int> { core.oldRange }
    var newRange: Range<Int> { core.newRange }

    /// Unified-diff header, e.g. `@@ -3,2 +3,3 @@` (1-based start).
    var header: String {
        func part(_ range: Range<Int>) -> String {
            let start = range.isEmpty ? range.lowerBound : range.lowerBound + 1
            return "\(start),\(range.count)"
        }
        return "@@ -\(part(core.oldRange)) +\(part(core.newRange)) @@"
    }
}

/// Thin display/hunk wrapper over KestrelGit's line engine
/// (`core/crates/git/src/diff.rs` port). Line splitting, core hunk
/// attribution, hunk transforms and commit-message cleanup all come
/// from KestrelGit; only the view-layer context expansion remains here.
enum LineDiffer {
    static func splitLines(_ text: String) -> [String] {
        KestrelGit.splitLines(text)
    }

    static func diffLines(old: String, new: String) -> [GitHunk] {
        KestrelGit.diffTexts(old, new)
    }

    private enum Op {
        case equal(old: Int, new: Int)
        case delete(old: Int)
        case insert(new: Int)

        var isChange: Bool {
            switch self {
            case .equal: return false
            case .delete, .insert: return true
            }
        }
    }

    private static func ops(oldLines: [String], newLines: [String], core: [GitHunk]) -> [Op] {
        var ops: [Op] = []
        var oldCursor = 0
        var newCursor = 0
        for hunk in core {
            while oldCursor < hunk.oldRange.lowerBound, newCursor < hunk.newRange.lowerBound {
                ops.append(.equal(old: oldCursor, new: newCursor))
                oldCursor += 1
                newCursor += 1
            }
            for oldIndex in hunk.oldRange {
                ops.append(.delete(old: oldIndex))
            }
            for newIndex in hunk.newRange {
                ops.append(.insert(new: newIndex))
            }
            oldCursor = hunk.oldRange.upperBound
            newCursor = hunk.newRange.upperBound
        }
        while oldCursor < oldLines.count, newCursor < newLines.count {
            ops.append(.equal(old: oldCursor, new: newCursor))
            oldCursor += 1
            newCursor += 1
        }
        return ops
    }

    /// Display hunks with `context` unchanged lines around each change;
    /// overlapping context windows merge into one display hunk.
    static func displayHunks(old: String, new: String, context: Int = 3) -> [DiffHunk] {
        let oldLines = splitLines(old)
        let newLines = splitLines(new)
        let core = KestrelGit.diffTexts(old, new)
        guard !core.isEmpty else { return [] }
        let ops = self.ops(oldLines: oldLines, newLines: newLines, core: core)
        var result: [DiffHunk] = []

        var index = 0
        while index < ops.count {
            guard let firstChange = ops[index...].firstIndex(where: \.isChange) else { break }
            let groupStart = max(index, firstChange - context)

            // Extend to `context` equals past the last change, unless
            // another change starts within that window (merge).
            var lastChange = firstChange
            var scan = firstChange
            while scan < ops.count {
                if ops[scan].isChange {
                    lastChange = scan
                    scan += 1
                } else if scan - lastChange - 1 >= context {
                    break
                } else {
                    scan += 1
                }
            }
            let groupEnd = min(ops.count, lastChange + 1 + context)
            result.append(makeDiffHunk(
                ops: Array(ops[groupStart..<groupEnd]),
                oldLines: oldLines, newLines: newLines))
            index = groupEnd
        }
        return result
    }

    private static func makeDiffHunk(ops: [Op], oldLines: [String], newLines: [String]) -> DiffHunk {
        var lines: [DiffLine] = []
        var oldCursor = 0
        var newCursor = 0
        var coreOldStart: Int?
        var coreOldEnd = 0
        var coreNewStart: Int?
        var coreNewEnd = 0
        var insertionOld = 0
        var insertionNew = 0
        var sawChange = false

        for op in ops {
            switch op {
            case .equal(let o, let n):
                lines.append(DiffLine(kind: .context, text: oldLines[o],
                                      oldLineNumber: o + 1, newLineNumber: n + 1))
                oldCursor = o + 1
                newCursor = n + 1
            case .delete(let o):
                if !sawChange {
                    sawChange = true
                    insertionOld = oldCursor
                    insertionNew = newCursor
                }
                if coreOldStart == nil { coreOldStart = o }
                coreOldEnd = o + 1
                lines.append(DiffLine(kind: .removed, text: oldLines[o],
                                      oldLineNumber: o + 1, newLineNumber: nil))
                oldCursor = o + 1
            case .insert(let n):
                if !sawChange {
                    sawChange = true
                    insertionOld = oldCursor
                    insertionNew = newCursor
                }
                if coreNewStart == nil { coreNewStart = n }
                coreNewEnd = n + 1
                lines.append(DiffLine(kind: .added, text: newLines[n],
                                      oldLineNumber: nil, newLineNumber: n + 1))
                newCursor = n + 1
            }
        }

        let core = GitHunk(
            oldRange: (coreOldStart ?? insertionOld)..<(coreOldStart == nil ? insertionOld : coreOldEnd),
            newRange: (coreNewStart ?? insertionNew)..<(coreNewStart == nil ? insertionNew : coreNewEnd))
        return DiffHunk(core: core, lines: lines)
    }

    static func applyHunksTo(oldText: String, newText: String, hunks: [GitHunk]) throws -> String {
        try KestrelGit.applyHunksTo(oldText: oldText, newText: newText, hunks: hunks)
    }

    static func stageHunkText(indexText: String, worktreeText: String, hunks: [GitHunk]) throws -> String {
        try KestrelGit.stageHunkText(indexText: indexText, worktreeText: worktreeText, hunks: hunks)
    }

    static func unstageHunkText(headText: String, indexText: String, hunks: [GitHunk]) throws -> String {
        try KestrelGit.unstageHunkText(headText: headText, indexText: indexText, hunks: hunks)
    }

    static func discardHunkText(indexText: String, worktreeText: String, hunks: [GitHunk]) throws -> String {
        try KestrelGit.discardHunkText(indexText: indexText, worktreeText: worktreeText, hunks: hunks)
    }
}
