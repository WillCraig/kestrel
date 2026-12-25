import UIKit

/// A request to place the caret at a 1-based line/column and scroll
/// it into view (issue #25: tapping a Problems row jumps to the
/// diagnostic). `token` distinguishes repeated requests for the
/// same location — the representable acts only when it changes.
/// `selectionRange` (issue #37) additionally selects a Character
/// range — a find match or a project-search hit — so the jump
/// lands with the match selected, not just the caret inside it.
public struct EditorRevealRequest: Equatable {
    public var line: Int
    public var column: Int
    public var token: UUID
    public var selectionRange: Range<Int>?

    public init(line: Int, column: Int, token: UUID = UUID(), selectionRange: Range<Int>? = nil) {
        self.line = max(1, line)
        self.column = max(1, column)
        self.token = token
        self.selectionRange = selectionRange
    }
}

/// A request to apply one find/replace edit (issue #37): replace
/// `range` with `insertion` as a single undoable edit through the
/// view's edit path. `token` distinguishes repeated requests —
/// the representable acts only when it changes, like reveals.
public struct EditorFindReplaceRequest: Equatable {
    public var range: Range<Int>
    public var insertion: String
    public var token: UUID
    /// Path of the document this edit was computed against. A pending
    /// request can outlive a tab/document switch (the representable
    /// defers application to the next main turn), so the view refuses
    /// to apply it once a different document is attached — a whole-
    /// document Replace All range from the previous document must
    /// never land in the new one (issue #188). Nil keeps the legacy
    /// unrestricted behavior for direct view tests/callers.
    public var targetPath: String?

    public init(
        range: Range<Int>,
        insertion: String,
        token: UUID = UUID(),
        targetPath: String? = nil
    ) {
        self.range = range
        self.insertion = insertion
        self.token = token
        self.targetPath = targetPath
    }
}

extension MetalEditorView {
    /// Places the caret at the 1-based `line`/`column` (column is a
    /// character column, clamped to the line) and scrolls it into
    /// the viewport. The text-change callback fires as usual, so
    /// the window model's status-bar caret follows.
    public func reveal(line: Int, column: Int, selectionRange: Range<Int>? = nil) {
        // Core semantics §3.4/§4.6: a programmatic jump reveals any
        // closed folds covering its target before landing there.
        let geometry = self.geometry
        let characterCount = geometry.characterCount
        let targetLogicalLine = max(0, line - 1)
        if foldMap.hasFolds {
            _ = revealFoldForLine(targetLogicalLine)
            if let selectionRange {
                let lower = max(0, min(selectionRange.lowerBound, characterCount))
                let upper = max(lower, min(selectionRange.upperBound, characterCount))
                if lower < characterCount {
                    let selLine = geometry.logicalLine(forCharacterIndex: lower)
                    _ = revealFoldForLine(selLine)
                }
                if upper > lower {
                    let selLine = geometry.logicalLine(forCharacterIndex: upper - 1)
                    _ = revealFoldForLine(selLine)
                }
            }
        }
        let target = geometry.charIndex(
            forLine: targetLogicalLine,
            characterColumn: max(0, max(1, column) - 1))
        if let selectionRange,
           selectionRange.lowerBound >= 0,
           selectionRange.upperBound <= characterCount,
           selectionRange.lowerBound <= selectionRange.upperBound {
            applyCaretSelection(
                index: selectionRange.upperBound, anchor: selectionRange.lowerBound)
        } else {
            applyCaretSelection(index: target, anchor: nil)
        }

        guard bounds.width > 0, bounds.height > 0 else { return }
        // Caret rect in content coordinates (zero scroll offset),
        // then nudge the scroll offset to bring it into view.
        let rect = geometry.caretRect(
            forCharacterIndex: caretCharIndex, scrollOffset: .zero)
        let margin = geometry.lineHeight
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

    /// Applies one find/replace edit (issue #37) through the same
    /// transaction path as typing: one undo step, caret after the
    /// insertion, damage limited to the changed lines. Replace
    /// All passes the whole document range, so it is exactly one
    /// undo step like the core's one-transaction `replace_all`.
    public func applyFindReplace(_ request: EditorFindReplaceRequest) {
        guard let document, !document.isPreviewOnly else { return }
        if let targetPath = request.targetPath, document.path != targetPath {
            return
        }
        performEdit(range: request.range, insertion: request.insertion)
    }
}
