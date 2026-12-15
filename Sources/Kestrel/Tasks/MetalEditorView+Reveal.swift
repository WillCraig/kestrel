import UIKit

/// A request to place the caret at a 1-based line/column and scroll
/// it into view (issue #25: tapping a Problems row jumps to the
/// diagnostic). `token` distinguishes repeated requests for the
/// same location — the representable acts only when it changes.
public struct EditorRevealRequest: Equatable {
    public var line: Int
    public var column: Int
    public var token: UUID

    public init(line: Int, column: Int, token: UUID = UUID()) {
        self.line = max(1, line)
        self.column = max(1, column)
        self.token = token
    }
}

extension MetalEditorView {
    /// Places the caret at the 1-based `line`/`column` (column is a
    /// character column, clamped to the line) and scrolls it into
    /// the viewport. The text-change callback fires as usual, so
    /// the window model's status-bar caret follows.
    public func reveal(line: Int, column: Int) {
        let target = builder.charIndex(
            forLine: max(0, line - 1),
            displayColumn: Double(max(1, column) - 1),
            in: text)
        applyCaretSelection(index: target, anchor: nil)

        guard bounds.width > 0, bounds.height > 0 else { return }
        // Caret rect in content coordinates (zero scroll offset),
        // then nudge the scroll offset to bring it into view.
        let rect = builder.caretRect(
            text: text, caretCharIndex: caretCharIndex,
            scrollOffset: .zero, metrics: currentFontMetrics)
        let margin = currentFontMetrics.lineHeight
        var offset = scrollOffset
        if rect.minY < offset.y + margin {
            offset.y = max(0, rect.minY - margin)
        } else if rect.maxY > offset.y + bounds.height - margin {
            offset.y = max(0, rect.maxY - bounds.height + margin)
        }
        if rect.minX < offset.x + margin {
            offset.x = max(0, rect.minX - margin)
        } else if rect.maxX > offset.x + bounds.width - margin {
            offset.x = max(0, rect.maxX - bounds.width + margin)
        }
        if offset != scrollOffset {
            // Smooth-scrolls when enabled (issue #32), jumps
            // instantly under Reduce Motion or when disabled.
            beginSmoothScroll(to: offset)
        }
        becomeFirstResponder()
    }
}
