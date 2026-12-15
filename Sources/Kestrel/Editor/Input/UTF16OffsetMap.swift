import Foundation

/// Bidirectional map between `Character` (grapheme cluster) indices —
/// the unit the editor caret and the kestrel-core buffer speak — and
/// UTF-16 offsets, the unit `UITextInput` speaks.
///
/// Building the map is O(n) in the text length; the view caches one
/// map per text version so the many position queries UIKit makes per
/// keystroke stay O(log n) (binary search) instead of re-scanning the
/// string for every conversion.
///
/// Offsets that land inside a multi-unit character (e.g. between the
/// two surrogates of an emoji, or inside a combined grapheme) snap to
/// the start of that character, so a `UITextPosition` produced from
/// any offset arithmetic — ours or the system's — always sits on a
/// character boundary. This type is pure logic (Foundation only) so
/// the snapping rules are testable without a view or a window.
public struct UTF16OffsetMap: Equatable {
    /// UTF-16 offset of each `Character` index, plus a final sentinel
    /// holding the total UTF-16 count. `offsets16[i]` is the start of
    /// character `i`; `offsets16[characterCount]` is the end of text.
    private let offsets16: [Int]

    /// Number of `Character`s (grapheme clusters) in the mapped text.
    public let characterCount: Int

    /// Total number of UTF-16 code units in the mapped text.
    public var utf16Count: Int { offsets16[offsets16.count - 1] }

    /// Builds the map for `text`.
    public init(_ text: String) {
        var offsets: [Int] = [0]
        offsets.reserveCapacity(text.count + 1)
        var total = 0
        for character in text {
            total += character.utf16.count
            offsets.append(total)
        }
        offsets16 = offsets
        characterCount = offsets.count - 1
    }

    /// UTF-16 offset of the start of the character at `charIndex`
    /// (clamped to the text bounds).
    public func utf16Offset(forCharIndex charIndex: Int) -> Int {
        offsets16[max(0, min(charIndex, characterCount))]
    }

    /// Character index for a UTF-16 offset. An offset inside a
    /// multi-unit character snaps to that character's index; offsets
    /// outside the text clamp to the nearest end.
    public func charIndex(forUTF16Offset offset: Int) -> Int {
        let clamped = max(0, min(offset, utf16Count))
        // Largest character index whose start offset is <= clamped.
        var low = 0
        var high = characterCount
        while low < high {
            let mid = (low + high + 1) / 2
            if offsets16[mid] <= clamped {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    /// The character-boundary UTF-16 offset at or before `offset16`
    /// (an offset already on a boundary snaps to itself).
    public func snappedUTF16Offset(_ offset16: Int) -> Int {
        utf16Offset(forCharIndex: charIndex(forUTF16Offset: offset16))
    }

    /// Character range for a UTF-16 range; both ends snap as in
    /// `charIndex(forUTF16Offset:)`.
    public func charRange(forUTF16Range range: Range<Int>) -> Range<Int> {
        charIndex(forUTF16Offset: range.lowerBound)..<charIndex(forUTF16Offset: range.upperBound)
    }
}
