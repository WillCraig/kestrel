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
        // Popup-wins precedence (shared with VimKeyPlanner): while the
        // completion popup is visible Up/Down navigate it; every other
        // binding falls through to its normal dispatch.
        if let popupKey = CompletionPopupKeyPlanner.keyCommand(
            binding.action, popupVisible: hasVisibleCompletionPopup) {
            performCompletionPopupKey(popupKey)
            return
        }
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
        case .toggleTerminal:
            onTerminalKeyCommand?()
        case .increaseFontSize, .decreaseFontSize, .resetFontSize:
            // Font size lives in the persisted settings (issue
            // #45); the view forwards the action with the size on
            // screen so ⌘+/⌘− step from what the user sees.
            onFontKeyCommand?(binding.action, currentEditorPointSize)
        case .showCompletions:
            triggerManualCompletions()
        }
    }

    // MARK: - Completion popup glue (office-appliance phase 2)

    var hasVisibleCompletionPopup: Bool {
        completionPopupView.isShowingPopup
            && completionPopupController.presentation.isVisible
    }

    /// Installs the floating popup overlay above the editor's other
    /// overlays and wires the controller's presentation/accept hooks
    /// into this view's attached document.
    func installCompletionPopupOverlay() {
        completionPopupController.onChange = { [weak self] in
            self?.refreshCompletionPopup()
        }
        completionPopupController.onReplaceText = { [weak self] range, replacement in
            guard let self, let document = self.document, !document.isPreviewOnly else {
                return false
            }
            do {
                _ = try CompletionAcceptPlanner.apply(
                    scalarRange: range, replacement: replacement, to: document)
                return true
            } catch {
                return false
            }
        }
        completionPopupView.onPick = { [weak self] index in
            guard let self else { return }
            completionPopupController.select(index: index)
            _ = completionPopupController.acceptSelected()
            refreshCompletionPopup()
        }
        completionPopupView.isHidden = true
        addSubview(completionPopupView)
    }

    /// Re-reads the controller presentation and reposition the popup
    /// from the engine caret geometry; hides when the caret rect is
    /// unavailable instead of misplacing the popup.
    func refreshCompletionPopup() {
        guard completionPopupController.presentation.isVisible else {
            completionPopupView.hide()
            return
        }
        completionPopupView.show(
            snapshot: completionPopupController.presentation,
            caretRect: caretRectInBounds(),
            editorBounds: bounds,
            theme: theme)
    }

    func performCompletionPopupKey(_ key: CompletionPopupKeyAction) {
        switch key {
        case .moveUp:
            completionPopupController.moveSelection(by: -1)
        case .moveDown:
            completionPopupController.moveSelection(by: 1)
        case .accept:
            _ = completionPopupController.acceptSelected()
        case .dismiss:
            completionPopupController.dismissByUser()
        }
        refreshCompletionPopup()
    }

    func triggerManualCompletions() {
        guard let document else { return }
        completionPopupController.manualTrigger(
            text: document.text,
            caretCharacterIndex: caretCharIndex,
            path: document.path,
            isRemote: document.isRemote,
            isPreview: document.isPreviewOnly)
        refreshCompletionPopup()
    }

    /// Moves the caret by one viewport of lines, keeping the display
    /// column. Falls back to a 20-line page before layout.
    func movePage(by delta: Int, extend: Bool) {
        let pageLines = pageLineCount
        let target = geometry.moveVertically(
            fromCharacterIndex: caretCharIndex, delta: delta * pageLines)
        applyCaretSelection(index: target, anchor: extend ? (selectionAnchor ?? caretCharIndex) : nil)
    }

    var pageLineCount: Int {
        let lineHeight = geometry.lineHeight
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
        let geometry = self.geometry
        let line = geometry.logicalLine(forCharacterIndex: caretCharIndex)
        let lineStart = geometry.lineCharacterRange(at: line)?.lowerBound ?? 0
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
