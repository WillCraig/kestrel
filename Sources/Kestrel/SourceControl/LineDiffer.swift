import Foundation

/// A change to a contiguous block of lines, mirroring kestrel-core's
/// `Hunk`: half-open line ranges in the base (`oldRange`) and live
/// (`newRange`) texts. Applying a hunk sequence to the old lines and
/// substituting each `newRange` yields the new lines exactly.
struct GitHunk: Equatable {
    var oldRange: Range<Int>
    var newRange: Range<Int>

    var oldLength: Int { oldRange.count }
    var newLength: Int { newRange.count }
}

enum DiffLineKind: Equatable {
    case context
    case added
    case removed
}

/// One rendered diff line, terminator included in `text`.
struct DiffLine: Equatable {
    var kind: DiffLineKind
    var text: String
    var oldLineNumber: Int?
    var newLineNumber: Int?
}

/// A hunk expanded with unchanged context lines around the change
/// for display, carrying the change-only `oldRange`/`newRange` the
/// header is computed from.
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

/// Line splitting and display-hunk computation for arbitrary text
/// pairs (the unsaved-changes prompt, issue #50).
///
/// Git-panel diffs come from core (`kestrel_git_diff_file`, issue
/// #105) — core exports no generic text-diff for non-repository
/// buffer-vs-disk pairs, so this small LCS differ remains for that
/// one caller. Semantics mirror kestrel-core's
/// `crates/git/src/diff.rs`: a line includes its terminator (`\n`
/// or `\r\n`) when present, the empty text has zero lines, and
/// there is no phantom final empty line after a trailing newline.
enum LineDiffer {
    /// Splits `text` into lines including terminators. Iterates
    /// unicode scalars: `\r\n` is a single Swift `Character`, so a
    /// Character-level scan would miss CRLF terminators entirely.
    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines: [String] = []
        var start = text.unicodeScalars.startIndex
        var cursor = text.unicodeScalars.startIndex
        while cursor < text.unicodeScalars.endIndex {
            if text.unicodeScalars[cursor] == "\n" {
                let end = text.unicodeScalars.index(after: cursor)
                lines.append(String(text[start..<end]))
                start = end
                cursor = end
            } else {
                cursor = text.unicodeScalars.index(after: cursor)
            }
        }
        if start < text.unicodeScalars.endIndex {
            lines.append(String(text[start..<text.unicodeScalars.endIndex]))
        }
        return lines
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

    /// Full alignment of `oldLines` to `newLines` as ops.
    private static func lineOps(old oldLines: [String], new newLines: [String]) -> [Op] {
        var prefix = 0
        while prefix < oldLines.count, prefix < newLines.count,
              oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < oldLines.count - prefix, suffix < newLines.count - prefix,
              oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }

        var ops: [Op] = (0..<prefix).map { .equal(old: $0, new: $0) }

        let oldMidStart = prefix
        let oldMidEnd = oldLines.count - suffix
        let newMidStart = prefix
        let newMidEnd = newLines.count - suffix
        if oldMidEnd > oldMidStart || newMidEnd > newMidStart {
            let oldMidCount = oldMidEnd - oldMidStart
            let newMidCount = newMidEnd - newMidStart
            if oldMidCount * newMidCount > 4_000_000 {
                // Oversized middle: one replace covers it exactly,
                // just with coarser attribution.
                ops += (oldMidStart..<oldMidEnd).map { .delete(old: $0) }
                ops += (newMidStart..<newMidEnd).map { .insert(new: $0) }
            } else {
                ops += lcsOps(
                    oldMid: Array(oldLines[oldMidStart..<oldMidEnd]),
                    newMid: Array(newLines[newMidStart..<newMidEnd]),
                    offset: prefix)
            }
        }

        ops += (0..<suffix).map {
            .equal(old: oldMidEnd + $0, new: newMidEnd + $0)
        }
        return ops
    }

    private static func lcsOps(oldMid: [String], newMid: [String], offset: Int) -> [Op] {
        let n = oldMid.count
        let m = newMid.count
        // Suffix LCS lengths: dp[i][j] = LCS of oldMid[i...], newMid[j...].
        var dp = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if oldMid[i] == newMid[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }
        var ops: [Op] = []
        var i = 0
        var j = 0
        while i < n, j < m {
            if oldMid[i] == newMid[j] {
                ops.append(.equal(old: offset + i, new: offset + j))
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                ops.append(.delete(old: offset + i))
                i += 1
            } else {
                ops.append(.insert(new: offset + j))
                j += 1
            }
        }
        while i < n {
            ops.append(.delete(old: offset + i))
            i += 1
        }
        while j < m {
            ops.append(.insert(new: offset + j))
            j += 1
        }
        return ops
    }

    /// Core hunks turning `old` into `new`, sorted and separated by
    /// at least one unchanged line. Identical texts produce `[]`.
    static func diffLines(old: String, new: String) -> [GitHunk] {
        let ops = lineOps(old: splitLines(old), new: splitLines(new))
        var hunks: [GitHunk] = []
        var oldCursor = 0
        var newCursor = 0
        var runStart: (old: Int, new: Int)?

        for op in ops {
            switch op {
            case .equal:
                if let start = runStart {
                    hunks.append(GitHunk(
                        oldRange: start.old..<oldCursor,
                        newRange: start.new..<newCursor))
                    runStart = nil
                }
                oldCursor += 1
                newCursor += 1
            case .delete:
                if runStart == nil { runStart = (oldCursor, newCursor) }
                oldCursor += 1
            case .insert:
                if runStart == nil { runStart = (oldCursor, newCursor) }
                newCursor += 1
            }
        }
        if let runStart {
            hunks.append(GitHunk(
                oldRange: runStart.old..<oldCursor,
                newRange: runStart.new..<newCursor))
        }
        return hunks
    }

    /// Display hunks with `context` unchanged lines around each change;
    /// overlapping context windows merge into one display hunk.
    static func displayHunks(old: String, new: String, context: Int = 3) -> [DiffHunk] {
        let oldLines = splitLines(old)
        let newLines = splitLines(new)
        let ops = lineOps(old: oldLines, new: newLines)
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
}
