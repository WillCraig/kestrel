import Foundation

/// Pure state machine for IME marked text (CJK composition, dictation
/// preview, predictive insertions) — the platform-glue half of the
/// composition contract, with no UIKit types that need a window.
///
/// The view applies the edits this type plans but registers no undo
/// until the composition commits, so one composed word is one undo
/// step instead of one per keystroke. While composing, each
/// `setMarkedText` update *replaces* the previously marked span (the
/// earlier #3 implementation appended, which scrambled CJK input);
/// cancelling restores the text the composition replaced.
///
/// All ranges are `Character` indices into the *current* (composed)
/// text, matching the view's caret model.
public struct MarkedTextState: Equatable {
    /// Span of the current text occupied by the composition.
    public private(set) var charRange: Range<Int>
    /// Text the composition replaced when it began (the selection, or
    /// "" for a collapsed caret); restored verbatim on cancel and as
    /// the "before" side of the undo step on commit.
    public let replacedText: String
    /// Selection inside the composed string, in UTF-16 units, as last
    /// reported by the IME (clamped to the composed string).
    public private(set) var selectedRange16: NSRange

    public init(charRange: Range<Int>, replacedText: String, selectedRange16: NSRange) {
        self.charRange = charRange
        self.replacedText = replacedText
        self.selectedRange16 = selectedRange16
    }

    /// Plans a composition update: the returned range is what to
    /// replace with `markedText`, and the caret/selection to place
    /// afterwards derives from `selectedRange16` inside the new
    /// marked string.
    public mutating func update(
        to markedText: String, selectedRange16: NSRange
    ) -> (editRange: Range<Int>, caretCharIndex: Int, anchorCharIndex: Int?) {
        let editRange = charRange
        let map = UTF16OffsetMap(markedText)
        let clamped = MarkedTextState.clampedSelection(selectedRange16, utf16Count: map.utf16Count)
        self.selectedRange16 = clamped
        charRange = editRange.lowerBound..<(editRange.lowerBound + map.characterCount)
        let selectionStart = editRange.lowerBound + map.charIndex(forUTF16Offset: clamped.location)
        let selectionEnd = editRange.lowerBound
            + map.charIndex(forUTF16Offset: clamped.location + clamped.length)
        let anchor: Int? = selectionEnd > selectionStart ? selectionStart : nil
        return (editRange, selectionEnd, anchor)
    }

    /// The edit that cancels the composition: remove the marked span
    /// and put back the text it replaced.
    public var cancellationEdit: (range: Range<Int>, insertion: String) {
        (charRange, replacedText)
    }

    /// Reconstructs the pre-composition document from the composed
    /// text, for the undo step registered when the composition
    /// commits. The caret returns to the start of the replaced span,
    /// anchored past the restored text when there was a selection.
    public func preCompositionDocument(
        in composedText: String
    ) -> (text: String, caretCharIndex: Int, anchorCharIndex: Int?) {
        let lower = max(0, min(charRange.lowerBound, composedText.count))
        let upper = max(lower, min(charRange.upperBound, composedText.count))
        var text = ""
        text.reserveCapacity(composedText.count - (upper - lower) + replacedText.count)
        text += composedText.prefix(lower)
        text += replacedText
        text += composedText.suffix(composedText.count - upper)
        let anchor: Int? = replacedText.isEmpty ? nil : lower + replacedText.count
        return (text, lower, anchor)
    }

    /// Clamps an IME-reported selection into `0...utf16Count` so a
    /// stale selection from a previous composition step cannot point
    /// outside the new marked string.
    public static func clampedSelection(_ range: NSRange, utf16Count: Int) -> NSRange {
        let location = max(0, min(range.location, utf16Count))
        let length = max(0, min(range.length, utf16Count - location))
        return NSRange(location: location, length: length)
    }
}
