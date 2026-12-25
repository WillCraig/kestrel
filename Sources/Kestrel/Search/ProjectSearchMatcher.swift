import Foundation
import KestrelSearch

/// Bridges the shell's `FindOptions` onto the single `KestrelSearch`
/// search model (linear-time `KestrelRegex` dialect), so in-file find
/// and local/remote project search share one set of matching rules.
enum ProjectSearchMatcher {
    static func searchOptions(query: String, options: FindOptions) -> KestrelSearch.SearchOptions {
        var search = options.useRegex
            ? KestrelSearch.SearchOptions.regex(query)
            : KestrelSearch.SearchOptions.literal(query)
        search.caseSensitivity = options.caseSensitive ? .sensitive : .insensitive
        search.wholeWord = options.wholeWord
        return search
    }
}

/// Maps `KestrelSearch`'s UTF-8 byte ranges on one line back to the
/// editor's Character (grapheme) coordinates, snapping scalars inside a
/// cluster to the cluster start exactly like `EditorGraphemeMap`.
struct ProjectLineMap {
    /// Character index -> scalar offset (with a final scalar-count
    /// sentinel), plus scalar index -> UTF-8 byte offset.
    private let scalarOffsets: [Int]
    private let byteOffsets: [Int]

    init(_ line: String) {
        var scalars: [Int] = [0]
        var bytes: [Int] = [0]
        var scalar = 0
        var byte = 0
        for character in line {
            for scalarPart in character.unicodeScalars {
                scalar += 1
                byte += scalarPart.utf8.count
                bytes.append(byte)
            }
            scalars.append(scalar)
        }
        scalarOffsets = scalars
        byteOffsets = bytes
    }

    private var scalarCount: Int { max(0, byteOffsets.count - 1) }
    private var characterCount: Int { max(0, scalarOffsets.count - 1) }

    private func scalarIndex(forUTF8 offset: Int) -> Int {
        let clamped = max(0, min(offset, byteOffsets[byteOffsets.count - 1]))
        var low = 0
        var high = scalarCount
        while low < high {
            let mid = (low + high + 1) / 2
            if byteOffsets[mid] <= clamped {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    private func characterIndex(forScalar scalar: Int) -> Int {
        let clamped = max(0, min(scalar, scalarCount))
        var low = 0
        var high = characterCount
        while low < high {
            let mid = (low + high + 1) / 2
            if scalarOffsets[mid] <= clamped {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    func characterRange(for range: MatchRange) -> Range<Int> {
        let lower = characterIndex(forScalar: scalarIndex(forUTF8: range.start))
        let upper = characterIndex(forScalar: scalarIndex(forUTF8: range.end))
        return min(lower, upper)..<max(lower, upper)
    }
}
