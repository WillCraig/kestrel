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
/// The editor view is attached directly to the selected
/// `NativeEditorDocument` (the window model's single text/selection/
/// undo authority). There is no `Binding<String>` edit round-trip:
/// document changes flow back through `onDocumentChange`, and document
/// switches re-attach inside `updateUIView` while preserving the
/// non-selected document's own caret/selection state.
public struct MetalEditorRepresentable: UIViewRepresentable {
    /// The live document authority to present (nil shows an inert
    /// empty editor; production selects the model's native document).
    public var document: NativeEditorDocument?
    /// Coalescible document-change projection (identity, versions,
    /// dirty, caret/selection line-column; never document text).
    public var onDocumentChange: ((NativeEditorDocument.Change) -> Void)?
    /// Vim UI mirror (issue #16, additive): when present, the view
    /// routes keys through the core engine and this object drives
    /// the status bar / Which-Key popup / ex line.
    @ObservedObject public var vimUI: VimUIState
    /// Document path for the engine's `%`/comment syntax.
    /// Absolute paths only (the rule Vim `%` needs); relative
    /// paths pass nil here and the full path via
    /// `highlightFilename` instead (wave-2C S4).
    public var vimFilename: String?
    /// Document path designator for syntax highlighting,
    /// regardless of absoluteness (wave-2C S4).
    public var highlightFilename: String?
    /// Workspace root path for the engine's `gf` resolution
    /// (core #617, issue #56).
    public var vimWorkspaceRoot: String?
    /// Engine effects (writes, edits, listings) for the host to act on.
    public var onVimEffects: (([VimEffect], VimSnapshot?) -> Void)?
    /// Optional weak box receiving the live view (issue #16).
    public var viewRef: MetalEditorViewRef?
    /// Jump-to-location request (issue #25): when its token
    /// changes, the caret is placed at the 1-based line/column and
    /// scrolled into view (see `MetalEditorView+Reveal`).
    public var pendingReveal: EditorRevealRequest?
    /// Find-match highlight ranges (issue #37): painted in the
    /// selection colour alongside the selection itself.
    public var findHighlights: [Range<Int>] = []
    /// Run-problem squiggles/gutter markers for the shown
    /// document (issue #47) and their spoken-diagnostic
    /// counterpart. The host maps the task runner's problems
    /// per document; diagnostics stay empty while a run is in
    /// flight so announcements fire once, at finish.
    public var problemUnderlines: [RunProblemUnderline] = []
    public var problemDiagnostics: [EditorDiagnostic] = []
    /// 0-based logical lines carrying breakpoint gutter dots (issue #194).
    public var breakpointLines: [Int] = []
    /// Gutter tap callback (issue #194): toggles a breakpoint at the
    /// tapped 0-based logical line.
    public var onGutterTap: ((Int) -> Void)?
    /// Find/replace edit request (issue #37): when its token
    /// changes, applied as one undoable edit.
    public var pendingFindReplace: EditorFindReplaceRequest?
    /// Find-key commands forwarded from the view (issue #37).
    public var onFindKeyCommand: ((EditorKeyAction) -> Void)?
    /// Fixed editor font size in points (issue #32); nil follows
    /// Dynamic Type. Pushed into the view when it changes.
    public var fontSize: CGFloat?
    /// Editor font family (issue #45). Pushed into the view when
    /// it changes.
    public var fontFamily: EditorFontFamily = .systemMono
    /// Two-finger pinch font sizing (issue #45): the view reports
    /// the pinched size in points; the host writes it to the
    /// persisted settings.
    public var onPinchFontSize: ((Double) -> Void)?
    /// Font-size key commands from the view (issue #45), with the
    /// size on screen as the stepping base.
    public var onFontKeyCommand: ((EditorKeyAction, CGFloat) -> Void)?
    /// Run-panel key command from the view (issue #85).
    public var onRunPanelKeyCommand: (() -> Void)?
    /// Terminal-pane key command from the view (⌘`, issue #192).
    public var onTerminalKeyCommand: (() -> Void)?
    /// Settings-resolved editor theme (issue #32). Applied through
    /// `applySettingsTheme` so `.automatic` keeps following the
    /// system contrast trait while explicit choices lock in.
    public var theme: EditorFrameBuilder.Theme = .kestrelNight
    /// Whether `theme` is an explicit user choice (see above).
    public var themeIsExplicit: Bool = false
    /// Whether reveal scrolls animate (issue #32).
    public var smoothScrollingEnabled: Bool = true

    public init(
        document: NativeEditorDocument?,
        onDocumentChange: ((NativeEditorDocument.Change) -> Void)? = nil,
        vimUI: VimUIState,
        vimFilename: String? = nil,
        highlightFilename: String? = nil,
        vimWorkspaceRoot: String? = nil,
        onVimEffects: (([VimEffect], VimSnapshot?) -> Void)? = nil,
        viewRef: MetalEditorViewRef? = nil,
        pendingReveal: EditorRevealRequest? = nil,
        findHighlights: [Range<Int>] = [],
        problemUnderlines: [RunProblemUnderline] = [],
        problemDiagnostics: [EditorDiagnostic] = [],
        breakpointLines: [Int] = [],
        onGutterTap: ((Int) -> Void)? = nil,
        pendingFindReplace: EditorFindReplaceRequest? = nil,
        onFindKeyCommand: ((EditorKeyAction) -> Void)? = nil,
        fontSize: CGFloat? = nil,
        fontFamily: EditorFontFamily = .systemMono,
        onPinchFontSize: ((Double) -> Void)? = nil,
        onFontKeyCommand: ((EditorKeyAction, CGFloat) -> Void)? = nil,
        onRunPanelKeyCommand: (() -> Void)? = nil,
        onTerminalKeyCommand: (() -> Void)? = nil,
        theme: EditorFrameBuilder.Theme = .kestrelNight,
        themeIsExplicit: Bool = false,
        smoothScrollingEnabled: Bool = true
    ) {
        self.document = document
        self.onDocumentChange = onDocumentChange
        _vimUI = ObservedObject(wrappedValue: vimUI)
        self.vimFilename = vimFilename
        self.highlightFilename = highlightFilename
        self.vimWorkspaceRoot = vimWorkspaceRoot
        self.onVimEffects = onVimEffects
        self.viewRef = viewRef
        self.pendingReveal = pendingReveal
        self.findHighlights = findHighlights
        self.problemUnderlines = problemUnderlines
        self.problemDiagnostics = problemDiagnostics
        self.breakpointLines = breakpointLines
        self.onGutterTap = onGutterTap
        self.pendingFindReplace = pendingFindReplace
        self.onFindKeyCommand = onFindKeyCommand
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.onPinchFontSize = onPinchFontSize
        self.onFontKeyCommand = onFontKeyCommand
        self.onRunPanelKeyCommand = onRunPanelKeyCommand
        self.onTerminalKeyCommand = onTerminalKeyCommand
        self.theme = theme
        self.themeIsExplicit = themeIsExplicit
        self.smoothScrollingEnabled = smoothScrollingEnabled
    }

    public func makeUIView(context: Context) -> MetalEditorView {
        let view: MetalEditorView
        if let document {
            view = MetalEditorView(document: document)
        } else {
            view = MetalEditorView(text: "")
        }
        viewRef?.view = view
        wireDocumentCallbacks(to: view, context: context)
        view.onFindKeyCommand = { action in
            context.coordinator.parent?.onFindKeyCommand?(action)
        }
        view.onPinchFontSize = { size in
            context.coordinator.parent?.onPinchFontSize?(size)
        }
        view.onFontKeyCommand = { action, currentSize in
            context.coordinator.parent?.onFontKeyCommand?(action, currentSize)
        }
        view.onRunPanelKeyCommand = {
            context.coordinator.parent?.onRunPanelKeyCommand?()
        }
        view.onTerminalKeyCommand = {
            context.coordinator.parent?.onTerminalKeyCommand?()
        }
        view.onGutterTap = { line in
            context.coordinator.parent?.onGutterTap?(line)
        }
        wireVimCallbacks(to: view, context: context)
        context.coordinator.parent = self
        view.vimFilename = vimFilename
        view.highlightFilename = highlightFilename
        view.vimWorkspaceRoot = vimWorkspaceRoot
        if uiViewVimEnabled {
            context.coordinator.scheduleVimEnable(on: view)
        }
        context.coordinator.applyPendingVimrcIfNeeded(to: view)
        view.preferredPointSize = fontSize
        view.preferredFontFamily = fontFamily
        view.applySettingsTheme(theme, explicitly: themeIsExplicit)
        context.coordinator.lastAppliedTheme = theme
        context.coordinator.lastThemeExplicit = themeIsExplicit
        view.smoothScrollingEnabled = smoothScrollingEnabled
        view.problemUnderlines = problemUnderlines
        view.diagnostics = problemDiagnostics
        view.breakpointLines = breakpointLines
        view.syncFoldsForCurrentText()
        return view
    }

    public func updateUIView(_ uiView: MetalEditorView, context: Context) {
        context.coordinator.parent = self
        wireDocumentCallbacks(to: uiView, context: context)
        wireVimCallbacks(to: uiView, context: context)
        // Batch the whole SwiftUI update so attach/reveal/find-replace
        // observer callbacks never mutate host @State synchronously
        // inside a view update; coalesced updates run on the next main
        // turn.
        uiView.withDeferredHostDocumentChange {
            var switchedDocument = false
            if let document {
                if uiView.document !== document {
                    context.coordinator.resetForDocumentSwitch()
                    uiView.attach(
                        document: document,
                        vimFilename: vimFilename,
                        highlightFilename: highlightFilename,
                        vimWorkspaceRoot: vimWorkspaceRoot,
                        deferVimInstall: true)
                    switchedDocument = true
                }
            } else if uiView.document != nil {
                context.coordinator.resetForDocumentSwitch()
                uiView.detach()
                switchedDocument = true
            }
            uiView.vimFilename = vimFilename
            uiView.highlightFilename = highlightFilename
            uiView.vimWorkspaceRoot = vimWorkspaceRoot
            if uiViewVimEnabled {
                if switchedDocument {
                    context.coordinator.scheduleVimAfterDocumentSwitch(on: uiView)
                } else if !uiView.vimEnabled {
                    context.coordinator.scheduleVimEnable(on: uiView)
                }
            } else if uiView.vimEnabled {
                // Disabling Vim stops its timer only and mutates no
                // document state, so it is safe synchronously.
                uiView.vimEnabled = false
            }
            context.coordinator.applyPendingVimrcIfNeeded(to: uiView)
            if switchedDocument {
                _ = uiView.syncFoldsForCurrentText()
            }
            if uiView.findHighlightRanges != findHighlights {
                uiView.findHighlightRanges = findHighlights
            }
            if uiView.problemUnderlines != problemUnderlines {
                uiView.problemUnderlines = problemUnderlines
            }
            if uiView.diagnostics != problemDiagnostics {
                uiView.diagnostics = problemDiagnostics
            }
            if uiView.breakpointLines != breakpointLines {
                uiView.breakpointLines = breakpointLines
            }
            uiView.onGutterTap = { line in
                context.coordinator.parent?.onGutterTap?(line)
            }
            if uiView.preferredPointSize != fontSize {
                uiView.preferredPointSize = fontSize
            }
            if uiView.preferredFontFamily != fontFamily {
                uiView.preferredFontFamily = fontFamily
            }
            // Re-applying the theme on every SwiftUI update would mark
            // `.automatic` explicit (or fight the trait resolver), so
            // only a real settings change goes through.
            if theme != context.coordinator.lastAppliedTheme
                || themeIsExplicit != context.coordinator.lastThemeExplicit {
                uiView.applySettingsTheme(theme, explicitly: themeIsExplicit)
                context.coordinator.lastAppliedTheme = theme
                context.coordinator.lastThemeExplicit = themeIsExplicit
            }
            if uiView.smoothScrollingEnabled != smoothScrollingEnabled {
                uiView.smoothScrollingEnabled = smoothScrollingEnabled
            }
            if let pendingReveal, pendingReveal.token != context.coordinator.lastRevealToken {
                context.coordinator.lastRevealToken = pendingReveal.token
                let request = pendingReveal
                DispatchQueue.main.async { [weak uiView] in
                    uiView?.reveal(
                        line: request.line, column: request.column,
                        selectionRange: request.selectionRange)
                }
            }
            if let pendingFindReplace, pendingFindReplace.token != context.coordinator.lastFindReplaceToken {
                context.coordinator.lastFindReplaceToken = pendingFindReplace.token
                let request = pendingFindReplace
                DispatchQueue.main.async { [weak uiView] in
                    uiView?.applyFindReplace(request)
                }
            }
        }
    }

    private var uiViewVimEnabled: Bool { vimUI.isEnabled }

    /// Installs the document-change forwarder (no text binding/echo)
    /// and Vim snapshot/effect/clipboard plumbing. Re-run on every
    /// update so closures capture the current representable.
    private func wireDocumentCallbacks(to view: MetalEditorView, context: Context) {
        view.onDocumentChange = { change in
            context.coordinator.parent = self
            context.coordinator.parent?.onDocumentChange?(change)
        }
    }

    /// Installs the snapshot/effect/feed plumbing. Re-run on every
    /// update so closures capture the current representable (the
    /// same pattern `onDocumentChange` above uses).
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

    public static func dismantleUIView(_ uiView: MetalEditorView, coordinator: Coordinator) {
        uiView.onDocumentChange = nil
        uiView.detach()
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public final class Coordinator {
        var parent: MetalEditorRepresentable?
        var lastAppliedVimrcID: UUID?
        /// Last reveal token acted on, so re-rendering with the
        /// same request does not keep yanking the caret back.
        var lastRevealToken: UUID?
        /// Last find/replace token applied (issue #37), same
        /// one-shot rule as reveals.
        var lastFindReplaceToken: UUID?
        /// Last settings theme pushed into the view (issue #32).
        var lastAppliedTheme: EditorFrameBuilder.Theme?
        var lastThemeExplicit = false
        private var vimEnableScheduled = false
        private var vimSwitchInstallScheduled = false

        /// A document switch behaves like the former per-document view
        /// recreation: per-document one-shot tokens and vimrc install
        /// state reset, while view-level theme/font/Vim settings stay.
        func resetForDocumentSwitch() {
            lastAppliedVimrcID = nil
            // Keep the reveal/find-replace tokens: those one-shot
            // requests are stale once the document changes, and
            // clearing the tokens would make the representable replay
            // them against the newly attached document (a whole-document
            // Replace All from the old buffer would overwrite the new
            // one — issue #188). A fresh request carries a fresh UUID.
            vimSwitchInstallScheduled = false
        }

        /// Enables Vim on the next main turn so engine snapshot
        /// application never mutates the document/publishes during a
        /// SwiftUI view update.
        func scheduleVimEnable(on view: MetalEditorView) {
            guard !view.vimEnabled, !vimEnableScheduled else { return }
            vimEnableScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                self.vimEnableScheduled = false
                guard self.parent?.vimUI.isEnabled == true else { return }
                view.vimEnabled = true
            }
        }

        /// Completes deferred Vim installation after a document switch.
        func scheduleVimAfterDocumentSwitch(on view: MetalEditorView) {
            guard !vimSwitchInstallScheduled else { return }
            vimSwitchInstallScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                self.vimSwitchInstallScheduled = false
                guard self.parent?.vimUI.isEnabled == true else { return }
                if view.vimEnabled {
                    view.installDeferredVimAfterAttach()
                } else {
                    view.vimEnabled = true
                }
            }
        }

        /// Applies a pending vimrc load/reset request from the
        /// SwiftUI chrome once per request (issue #16), on the next
        /// main turn so Vim snapshot application preserves selection
        /// without mutating/publishing inside `updateUIView`.
        func applyPendingVimrcIfNeeded(to view: MetalEditorView) {
            guard let parent, let request = parent.vimUI.vimrcRequest,
                  request.id != lastAppliedVimrcID
            else { return }
            lastAppliedVimrcID = request.id
            let vimUI = parent.vimUI
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                if let current = self.parent?.vimUI.vimrcRequest,
                   current.id != request.id {
                    return
                }
                self.lastAppliedVimrcID = request.id
                let warnings = view.loadVimrc(request.text)
                DispatchQueue.main.async {
                    vimUI.reportVimrcDiagnostics(warnings)
                }
            }
        }
    }
}

/// Whether the Metal editor can be used on this device; the host
/// view falls back to `TextEditor` when it cannot.
public enum MetalEditorAvailability {
    public static var isAvailable: Bool { MetalEditorView.isMetalAvailable }
}
