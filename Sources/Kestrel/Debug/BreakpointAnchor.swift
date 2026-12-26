import Foundation

/// Maps persisted 1-based breakpoint lines through document text edits
/// (issue #194 phase 2): inserting/removing lines above a breakpoint
/// shifts it, editing a line's contents keeps it on that line, and
/// deleting the breakpoint's line drops it (undo of that deletion is
/// restored from the edit history in ``DebugWorkspaceModel``).
///
/// Pure and filesystem-free so it is unit-testable without an editor:
/// the line diff is the longest common prefix/suffix of whole lines,
/// with the changed block mapped proportionally (clamped) to the new
/// lines. This mirrors how VSCode-style line breakpoints track edits.
enum BreakpointLineAnchor {
    /// Remaps `lines` (1-based) from `oldText` into `newText`.
    static func remap(lines: Set<Int>, oldText: String, newText: String) -> Set<Int> {
        let valid = lines.filter { $0 > 0 }
        guard !valid.isEmpty, !newText.isEmpty else { return [] }
        guard oldText != newText else { return valid }
        let oldLines = oldText.components(separatedBy: "\n")
        let newLines = newText.components(separatedBy: "\n")
        var prefix = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefix < minCount, oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < minCount - prefix,
              oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix]
        {
            suffix += 1
        }
        let oldChangedStart = prefix
        let oldChangedEnd = oldLines.count - suffix
        let newChangedStart = prefix
        let newChangedEnd = newLines.count - suffix
        let oldChangedCount = max(0, oldChangedEnd - oldChangedStart)
        let newChangedCount = max(0, newChangedEnd - newChangedStart)
        let delta = newChangedCount - oldChangedCount
        var result = Set<Int>()
        for line in valid {
            let index = line - 1
            if index >= oldLines.count {
                // Breakpoint past EOF: clamp into the new document.
                result.insert(min(max(1, line + delta), max(1, newLines.count)))
                continue
            }
            if index < oldChangedStart {
                result.insert(line)
            } else if index >= oldChangedEnd {
                let mapped = line + delta
                result.insert(min(max(1, mapped), max(1, newLines.count)))
            } else {
                // Inside the replaced/deleted block.
                if newChangedCount == 0 {
                    // The line (including its breakpoint) was deleted.
                    continue
                }
                let offset = index - oldChangedStart
                let mappedIndex = newChangedStart + min(offset, newChangedCount - 1)
                result.insert(min(max(1, mappedIndex + 1), newLines.count))
            }
        }
        return result
    }

    /// Fast 64-bit FNV-1a fingerprint of document text for matching exact
    /// undo/redo transitions in the breakpoint edit history.
    static func fingerprint(_ text: String) -> Fingerprint {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return Fingerprint(count: text.utf8.count, hash: hash)
    }

    struct Fingerprint: Equatable, Sendable {
        var count: Int
        var hash: UInt64
    }
}
