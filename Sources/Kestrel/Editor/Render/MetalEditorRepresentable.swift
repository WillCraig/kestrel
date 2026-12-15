import SwiftUI

/// Weak reference box for the live `MetalEditorView` (issue #16,
/// additive): lets the SwiftUI host call back into the view
/// (e.g. `markVimSaved` after a `:w` write) without the
/// representable owning the view lifecycle.
public final class MetalEditorViewRef {
    public weak var view: MetalEditorView?
    public init() {}
}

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
    /// Vim UI mirror (issue #16, additive): when present, the view
    /// routes keys through the core engine and this object drives
    /// the status bar / Which-Key popup / ex line.
    @ObservedObject public var vimUI: VimUIState
    /// Document path for the engine's `%`/comment syntax.
    public var vimFilename: String?
    /// Engine effects (writes, edits, listings) for the host to act on.
    public var onVimEffects: (([VimEffect], VimSnapshot?) -> Void)?
    /// Optional weak box receiving the live view (issue #16).
    public var viewRef: MetalEditorViewRef?
    /// Jump-to-location request (issue #25): when its token
    /// changes, the caret is placed at the 1-based line/column and
    /// scrolled into view (see `MetalEditorView+Reveal`).
    public var pendingReveal: EditorRevealRequest?

    public init(
        text: Binding<String>,
        onEdit: ((String, Int, Int, Int) -> Void)? = nil,
        vimUI: VimUIState,
        vimFilename: String? = nil,
        onVimEffects: (([VimEffect], VimSnapshot?) -> Void)? = nil,
        viewRef: MetalEditorViewRef? = nil,
        pendingReveal: EditorRevealRequest? = nil
    ) {
        _text = text
        self.onEdit = onEdit
        _vimUI = ObservedObject(wrappedValue: vimUI)
        self.vimFilename = vimFilename
        self.onVimEffects = onVimEffects
        self.viewRef = viewRef
        self.pendingReveal = pendingReveal
    }

    public func makeUIView(context: Context) -> MetalEditorView {
        let view = MetalEditorView(text: text)
        viewRef?.view = view
        view.onTextChange = { [weak view] newText, caret in
            context.coordinator.parent = self
            context.coordinator.handleEdit(newText: newText, caret: caret, view: view)
        }
        wireVimCallbacks(to: view, context: context)
        context.coordinator.parent = self
        if uiViewVimEnabled {
            view.vimEnabled = true
        }
        context.coordinator.applyPendingVimrcIfNeeded(to: view)
        return view
    }

    public func updateUIView(_ uiView: MetalEditorView, context: Context) {
        context.coordinator.parent = self
        wireVimCallbacks(to: uiView, context: context)
        uiView.vimFilename = vimFilename
        if uiView.vimEnabled != uiViewVimEnabled {
            uiView.vimEnabled = uiViewVimEnabled
        }
        context.coordinator.applyPendingVimrcIfNeeded(to: uiView)
        if uiView.text != text {
            uiView.text = text
        }
        if let pendingReveal, pendingReveal.token != context.coordinator.lastRevealToken {
            context.coordinator.lastRevealToken = pendingReveal.token
            uiView.reveal(line: pendingReveal.line, column: pendingReveal.column)
        }
    }

    private var uiViewVimEnabled: Bool { vimUI.isEnabled }

    /// Installs the snapshot/effect/feed plumbing. Re-run on every
    /// update so closures capture the current representable (the
    /// same pattern `onTextChange` above uses).
    private func wireVimCallbacks(to view: MetalEditorView, context: Context) {
        view.onVimSnapshot = { [weak vimUI] snapshot in
            context.coordinator.parent = self
            _ = context.coordinator
            vimUI?.apply(snapshot: snapshot)
        }
        view.onVimEffects = { [weak view] effects, snapshot in
            context.coordinator.parent = self
            if let handler = context.coordinator.parent?.onVimEffects {
                handler(effects, snapshot)
            }
            _ = view
        }
        vimUI.feedKeyHandler = { [weak view] key in
            view?.feedVimKey(key) ?? false
        }
    }

    public static func dismantleUIView(_ uiView: MetalEditorView, coordinator: Coordinator) {}

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public final class Coordinator {
        var parent: MetalEditorRepresentable?
        var lastAppliedVimrcID: UUID?
        /// Last reveal token acted on, so re-rendering with the
        /// same request does not keep yanking the caret back.
        var lastRevealToken: UUID?

        /// Applies a pending vimrc load/reset request from the
        /// SwiftUI chrome once per request (issue #16). Diagnostics
        /// are reported back asynchronously — publishing state
        /// during `updateUIView` would warn.
        func applyPendingVimrcIfNeeded(to view: MetalEditorView) {
            guard let parent, let request = parent.vimUI.vimrcRequest,
                  request.id != lastAppliedVimrcID
            else { return }
            lastAppliedVimrcID = request.id
            let warnings = view.loadVimrc(request.text)
            let vimUI = parent.vimUI
            DispatchQueue.main.async {
                vimUI.reportVimrcDiagnostics(warnings)
            }
        }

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
