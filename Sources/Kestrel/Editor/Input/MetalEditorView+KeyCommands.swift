import UIKit

/// Dispatch for the data-driven editor keymap (`EditorKeyCommands`):
/// every `UIKeyCommand` the view registers carries this one selector,
/// and the fired command resolves back to its binding here, so the
/// hold-Cmd discoverability list and the behaviour are the same table.
///
/// Movement keeps delegating to the view's existing caret handlers
/// (which read Shift-extend from the fired command's flags); actions
/// #3 did not add — page movement, word/line deletion, undo/redo and
/// the clipboard commands — are implemented here on the view's
/// internal edit/selection bridges.
extension MetalEditorView {
    /// Single entry point for all editor key commands.
    @objc func handleEditorKeyCommand(_ sender: UIKeyCommand) {
        // Issue #16 (additive): with Vim on, non-Cmd bindings (and
        // the Vim-only Ctrl/Alt letter commands) go to the engine;
        // Cmd bindings fall through to the dispatch below.
        if handleVimKeyCommandIfNeeded(sender) { return }
        guard let binding = EditorKeyCommands.binding(for: sender) else { return }
        // A hardware-keyboard command ends any IME composition first
        // (committing its text as one undo step); the text itself is
        // unchanged, so the caret math below stays valid.
        commitMarkedTextIfNeeded()
        let extend = binding.keystroke.modifiers.contains(.shift)
        switch binding.action {
        case .moveLeft: moveLeft(sender)
        case .moveRight: moveRight(sender)
        case .moveUp: moveUp(sender)
        case .moveDown: moveDown(sender)
        case .moveWordLeft: moveWordLeft(sender)
        case .moveWordRight: moveWordRight(sender)
        case .moveToLineStart: moveToLineStart(sender)
        case .moveToLineEnd: moveToLineEnd(sender)
        case .moveToDocumentStart: moveToDocumentStart(sender)
        case .moveToDocumentEnd: moveToDocumentEnd(sender)
        case .movePageUp: movePage(by: -1, extend: extend)
        case .movePageDown: movePage(by: 1, extend: extend)
        case .selectAll: selectAll(sender)
        case .deleteForward: deleteForward(sender)
        case .deleteWordBackward: deleteWordBackward()
        case .deleteWordForward: deleteWordForward()
        case .deleteToLineStart: deleteToLineStart()
        case .undo: undoManager?.undo()
        case .redo: undoManager?.redo()
        case .cut: cut(sender)
        case .copy: copy(sender)
        case .paste: paste(sender)
        case .nextDiagnostic: goToNextDiagnostic()
        case .previousDiagnostic: goToPreviousDiagnostic()
        case .nextSymbol: goToNextSymbol()
        case .previousSymbol: goToPreviousSymbol()
        case .find, .findNext, .findPrevious, .projectSearch:
            // Find chrome lives in SwiftUI (issue #37); the view
            // forwards the action and the host opens/navigates.
            onFindKeyCommand?(binding.action)
        case .toggleRunPanel:
            onRunPanelKeyCommand?()
        case .increaseFontSize, .decreaseFontSize, .resetFontSize:
            // Font size lives in the persisted settings (issue
            // #45); the view forwards the action with the size on
            // screen so ⌘+/⌘− step from what the user sees.
            onFontKeyCommand?(binding.action, currentEditorPointSize)
        }
    }

    /// Moves the caret by one viewport of lines, keeping the display
    /// column. Falls back to a 20-line page before layout.
    func movePage(by delta: Int, extend: Bool) {
        let pageLines = pageLineCount
        let (line, column) = builder.lineAndDisplayColumn(forCharIndex: caretCharIndex, in: text)
        let map = foldMap
        let displayRow = map.displayRow(forLogicalLine: line) ?? line
        let targetRow = max(0, min(
            displayRow + delta * pageLines, max(0, map.displayRowCount - 1)))
        let target = builder.charIndex(
            forDisplayRow: targetRow, displayColumn: Double(column), in: text, foldMap: map)
        applyCaretSelection(index: target, anchor: extend ? (selectionAnchor ?? caretCharIndex) : nil)
    }

    var pageLineCount: Int {
        let lineHeight = currentFontMetrics.lineHeight
        guard bounds.height > 0 else { return 20 }
        guard lineHeight > 0 else { return 20 }
        return max(1, Int(bounds.height / lineHeight))
    }

    /// Deletes the selection, or the word before the caret.
    func deleteWordBackward() {
        if deleteColumnSelection() { return }
        let range = selectedRange
        if !range.isEmpty {
            performEdit(range: range, insertion: "")
        } else if caretCharIndex > 0 {
            performEdit(range: wordBoundaryBefore(caretCharIndex)..<caretCharIndex, insertion: "")
        }
    }

    /// Deletes the selection, or the word after the caret.
    func deleteWordForward() {
        if deleteColumnSelection() { return }
        let range = selectedRange
        if !range.isEmpty {
            performEdit(range: range, insertion: "")
        } else if caretCharIndex < text.count {
            performEdit(range: caretCharIndex..<wordBoundaryAfter(caretCharIndex), insertion: "")
        }
    }

    /// Deletes the selection, or everything from the line start to
    /// the caret (the Cmd+Backspace convention).
    func deleteToLineStart() {
        if deleteColumnSelection() { return }
        let range = selectedRange
        if !range.isEmpty {
            performEdit(range: range, insertion: "")
            return
        }
        let (line, _) = builder.lineAndCharacterColumn(forCharIndex: caretCharIndex, in: text)
        let lines = builder.splitLines(text)
        let lineStart = lines[max(0, min(line, lines.count - 1))].startCharIndex
        if caretCharIndex > lineStart {
            performEdit(range: lineStart..<caretCharIndex, insertion: "")
        }
    }

    /// Start of the word at or before `index` (skips whitespace, then
    /// the word).
    func wordBoundaryBefore(_ index: Int) -> Int {
        var index = max(0, min(index, text.count))
        let chars = Array(text)
        while index > 0, chars[index - 1].isWhitespace { index -= 1 }
        while index > 0, !chars[index - 1].isWhitespace { index -= 1 }
        return index
    }

    /// End of the word at or after `index` (skips whitespace, then
    /// the word).
    func wordBoundaryAfter(_ index: Int) -> Int {
        var index = max(0, min(index, text.count))
        let chars = Array(text)
        while index < chars.count, chars[index].isWhitespace { index += 1 }
        while index < chars.count, !chars[index].isWhitespace { index += 1 }
        return index
    }
}
