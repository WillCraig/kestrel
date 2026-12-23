import Foundation

/// State carried across preview edits of one IME marked-text
/// composition. Preview steps mutate the live buffer without touching
/// the undo tree; commit folds the whole span into one transaction and
/// cancel restores the pre-composition content, selection, and folds.
struct ActiveComposition {
    /// Range in the pre-composition buffer that the composition replaced.
    var originalRange: Range<Int>
    /// Text that occupied `originalRange` before composition started.
    var replacedText: String
    /// Selection immediately before the composition began.
    var selectionsBefore: SelectionSet
    /// Fold state immediately before the composition began. Preview edits
    /// may open or remap folds; cancel restores this snapshot's semantic
    /// state while keeping `FoldState.version` monotonic so a net-zero
    /// cancel leaves presentation state unchanged without rewinding
    /// fold-version-keyed caches.
    var foldStateBefore: FoldState
    /// Current span of the marked text in the live buffer.
    var currentRange: Range<Int>
    /// Current marked text (mirrors `buffer.slice(currentRange)`).
    var currentText: String
}

/// Scalar-offset mapping for UTF-16 selections inside IME marked text.
/// `KestrelEditor` char offsets count Unicode scalars; platform text
/// input reports UTF-16 units. Offsets inside a surrogate pair snap to
/// the start of that scalar (matching `Buffer.utf16ToChar`), while
/// offsets on scalar boundaries map exactly. Grapheme-cluster snapping
/// remains a facade/layout concern (architecture §7, coordinate units).
struct ScalarUTF16Map {
    private let offsets: [Int]
    let scalarCount: Int
    let utf16Count: Int

    init(_ text: String) {
        var positions: [Int] = [0]
        positions.reserveCapacity(text.unicodeScalars.count + 1)
        var total = 0
        for scalar in text.unicodeScalars {
            total += scalar.value > 0xFFFF ? 2 : 1
            positions.append(total)
        }
        offsets = positions
        scalarCount = positions.count - 1
        utf16Count = total
    }

    /// Scalar index for a UTF-16 offset; mid-surrogate offsets snap to
    /// the scalar's start and out-of-bounds offsets clamp to the ends.
    func charIndex(forUTF16Offset offset: Int) -> Int {
        let target = max(0, min(offset, utf16Count))
        var low = 0
        var high = scalarCount
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets[mid] <= target {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    /// Clamps an IME-reported UTF-16 selection into the marked string,
    /// mirroring `MarkedTextState.clampedSelection` (stale selections
    /// from a previous composition step cannot point outside the new
    /// marked text).
    func clampedSelection(_ range: NSRange) -> NSRange {
        let location = max(0, min(range.location, utf16Count))
        let length = max(0, min(range.length, utf16Count - location))
        return NSRange(location: location, length: length)
    }
}
