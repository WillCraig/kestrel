import SwiftUI

/// SwiftUI host for `MetalEditorView`.
///
/// The binding flows one way per change: edits made in the view call
/// `onEdit(text, caretCharIndex)` (the host writes the binding and
/// updates the window model's cursor), while binding writes that
/// originate outside the view (document switch, restoration) are
/// pushed into the view with `setTextFromBinding` semantics — the
/// view's own `text` setter, which preserves caret/scroll where
/// possible. The equality guard in `updateUIView` breaks the update
/// loop when the host echoes the view's own edit back.
///
/// Additive integration note (issue #3 PR): `EditorWindowView` swaps
/// its `TextEditor` for this representable when Metal is available
/// and keeps the `TextEditor` as the no-Metal fallback.
public struct MetalEditorRepresentable: UIViewRepresentable {
    @Binding public var text: String
    /// `(newText, caretCharacterIndex, line, column)` — line/column
    /// are 0-based character coordinates for the status bar.
    public var onEdit: ((String, Int, Int, Int) -> Void)?
    /// Jump-to-location request (issue #25): when its token
    /// changes, the caret is placed at the 1-based line/column and
    /// scrolled into view (see `MetalEditorView+Reveal`).
    public var pendingReveal: EditorRevealRequest?
    /// Find-match highlight ranges (issue #37): painted in the
    /// selection colour alongside the selection itself.
    public var findHighlights: [Range<Int>] = []
    /// Find/replace edit request (issue #37): when its token
    /// changes, applied as one undoable edit.
    public var pendingFindReplace: EditorFindReplaceRequest?
    /// Find-key commands forwarded from the view (issue #37).
    public var onFindKeyCommand: ((EditorKeyAction) -> Void)?

    public init(
        text: Binding<String>,
        onEdit: ((String, Int, Int, Int) -> Void)? = nil,
        pendingReveal: EditorRevealRequest? = nil,
        findHighlights: [Range<Int>] = [],
        pendingFindReplace: EditorFindReplaceRequest? = nil,
        onFindKeyCommand: ((EditorKeyAction) -> Void)? = nil
    ) {
        _text = text
        self.onEdit = onEdit
        self.pendingReveal = pendingReveal
        self.findHighlights = findHighlights
        self.pendingFindReplace = pendingFindReplace
        self.onFindKeyCommand = onFindKeyCommand
    }

    public func makeUIView(context: Context) -> MetalEditorView {
        let view = MetalEditorView(text: text)
        view.onTextChange = { [weak view] newText, caret in
            context.coordinator.parent = self
            context.coordinator.handleEdit(newText: newText, caret: caret, view: view)
        }
        view.onFindKeyCommand = { action in
            context.coordinator.parent?.onFindKeyCommand?(action)
        }
        context.coordinator.parent = self
        return view
    }

    public func updateUIView(_ uiView: MetalEditorView, context: Context) {
        context.coordinator.parent = self
        if uiView.text != text {
            uiView.text = text
        }
        if uiView.findHighlightRanges != findHighlights {
            uiView.findHighlightRanges = findHighlights
        }
        if let pendingReveal, pendingReveal.token != context.coordinator.lastRevealToken {
            context.coordinator.lastRevealToken = pendingReveal.token
            uiView.reveal(
                line: pendingReveal.line, column: pendingReveal.column,
                selectionRange: pendingReveal.selectionRange)
        }
        if let pendingFindReplace, pendingFindReplace.token != context.coordinator.lastFindReplaceToken {
            context.coordinator.lastFindReplaceToken = pendingFindReplace.token
            uiView.applyFindReplace(pendingFindReplace)
        }
    }

    public static func dismantleUIView(_ uiView: MetalEditorView, coordinator: Coordinator) {}

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public final class Coordinator {
        var parent: MetalEditorRepresentable?
        /// Last reveal token acted on, so re-rendering with the
        /// same request does not keep yanking the caret back.
        var lastRevealToken: UUID?
        /// Last find/replace token applied (issue #37), same
        /// one-shot rule as reveals.
        var lastFindReplaceToken: UUID?

        func handleEdit(newText: String, caret: Int, view: MetalEditorView?) {
            guard let parent else { return }
            if parent.text != newText {
                parent.text = newText
            }
            if let onEdit = parent.onEdit {
                let location = EditorFrameBuilder().lineAndCharacterColumn(
                    forCharIndex: caret, in: newText)
                onEdit(newText, caret, location.line, location.column)
            }
        }
    }
}

/// Whether the Metal editor can be used on this device; the host
/// view falls back to `TextEditor` when it cannot.
public enum MetalEditorAvailability {
    public static var isAvailable: Bool { MetalEditorView.isMetalAvailable }
}
