import CoreText
import KestrelEditor
import KestrelRender
import KestrelSyntax
import Metal
import QuartzCore
import UIKit
import os

/// Cache key for the document-derived fold display map.
struct FoldMapCacheKey: Equatable {
    var buffer: DocumentBufferKey
    var foldVersion: UInt64
    var logicalLineCount: Int
}

/// Identity of one immutable buffer snapshot of the attached document.
/// View-only caches are keyed by `(epoch, version)` so reloads that
/// restart `buffer.version` at 0 still invalidate.
struct DocumentBufferKey: Equatable {
    var documentID: ObjectIdentifier
    var epoch: UInt64
    var version: UInt64
}

/// Presentation inputs whose change invalidates every retained pixel:
/// theme, font, viewport size, wrap mode, fold layout and IME composition.
/// A change forces a full redraw even when the view only queued partial
/// damage (issue #181 safety rule).
struct FrameStructureKey: Equatable {
    var theme: EditorFrameBuilder.Theme
    var fontName: String
    var fontSize: CGFloat
    var boundsSize: CGSize
    var wrapEnabled: Bool
    var foldVersion: UInt64
    var isComposing: Bool
}

/// One viewport geometry snapshot for engine damage calculation.
struct EngineDamageSnapshot {
    var state: EditorFrameDamageState
    var offsetY: Float
    var width: Float
}

/// Routes `UIView`/edit-menu undo/redo to the attached document's single
/// Editor undo tree instead of a view-local snapshot stack.
final class DocumentUndoManager: UndoManager {
    weak var view: MetalEditorView?

    override var canUndo: Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { view?.document?.canUndo ?? false }
    }

    override var canRedo: Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { view?.document?.canRedo ?? false }
    }

    override func undo() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard let document = view?.document else { return }
                _ = try? document.undo()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let document = self?.view?.document else { return }
                    _ = try? document.undo()
                }
            }
        }
    }

    override func redo() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard let document = view?.document else { return }
                _ = try? document.redo()
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let document = self?.view?.document else { return }
                    _ = try? document.redo()
                }
            }
        }
    }
}

/// Editable Metal editor surface: a `UIView` backed by `CAMetalLayer`
/// that walks the encoded display list (`DisplayListCodec`) each
/// vsync and draws rects, glyph runs and the caret with Metal.
///
/// Frame pacing uses `CADisplayLink` with a preferred frame-rate
/// range up to 120 Hz (ProMotion); the link only encodes a frame when
/// something changed (edit, scroll, selection, caret blink, resize),
/// and edits/caret moves carry damage rects so unchanged regions of
/// the retained backing texture are never redrawn.
///
/// Editing authority: the view is attached to one
/// `NativeEditorDocument` (`KestrelEditor.Editor`), which owns text,
/// selections, undo/redo, folds and IME composition. The view owns
/// only presentation state (scroll, overlays, hover, transient
/// selection decoration, font/theme caches) and forwards edits through
/// the document; a standalone `init(text:)` view creates its own
/// document for tests/fallbacks.
public final class MetalEditorView: UIView {
    /// Called after every text/caret change performed through the
    /// attached document: `(newText, caretCharacterIndex)`. Kept for
    /// existing view tests/chrome; production uses `onDocumentChange`.
    public var onTextChange: ((String, Int) -> Void)?

    /// Coalescible host callback for document changes (identity,
    /// versions, dirty, selection/caret projection — never a full-text
    /// binding round-trip).
    public var onDocumentChange: ((NativeEditorDocument.Change) -> Void)?

    /// The document authority this view presents. Standalone
    /// `init(text:)` views own a private document; production windows
    /// attach the selected `NativeEditorDocument` from the model.
    public private(set) var document: NativeEditorDocument?
    private var documentObserverToken: UUID?
    private var beforeChangeHandlerToken: UUID?
    private var handlingDocumentChange = false
    private var viewMutationDepth = 0
    private var hostCallbackSuppressionDepth = 0
    private var pendingHostDocumentChange = false
    private var isSwitchingDocument = false
    private var lastObservedBufferKey: DocumentBufferKey?
    private var lastObservedFoldVersion: UInt64 = 0
    private var lastObservedWrapEnabled = false
    private var lastObservedSelectionAnchor: Int?
    private var lastObservedSelectionHead: Int?

    private lazy var documentUndoManager: DocumentUndoManager = {
        let manager = DocumentUndoManager()
        manager.view = self
        return manager
    }()

    public override var undoManager: UndoManager? { documentUndoManager }

    /// The current document text snapshot. Computed from the attached
    /// `NativeEditorDocument` and cached only per `(epoch, version)`
    /// snapshot; never a second stored authority. Setting it replaces
    /// the document text through the single Editor transaction path
    /// (host/test compatibility).
    public var text: String {
        get { currentTextSnapshot() }
        set { setDocumentTextFromHost(newValue) }
    }

    public var caretCharIndex: Int {
        guard let selection = document?.primarySelection else { return 0 }
        return charIndex(forScalarIndex: selection.head)
    }

    /// Anchor of a selection drag / shift-extend, in view character
    /// indices; nil means a collapsed caret. Derived from the document
    /// selection.
    public var selectionAnchor: Int? {
        guard let selection = document?.primarySelection,
              selection.anchor != selection.head else { return nil }
        return charIndex(forScalarIndex: selection.anchor)
    }

    public private(set) var scrollOffset: CGPoint = .zero

    /// Column (rectangular) selection segments from an option-drag
    /// pointer drag (`Editor/Pointer/`, issue #7), in ascending line
    /// order; nil when no column selection is active. Any text
    /// change or linear caret move clears it — its character
    /// indices would be meaningless afterwards.
    public private(set) var columnSelectionRanges: [Range<Int>]?

    /// Diagnostics for the current document (issue #5), fed by the
    /// shell/LSP bridge when it sets them. Setting a new set
    /// refreshes the accessibility value/hint and announces problem
    /// count increases through `accessibilityAnnouncer`
    /// (`EditorAccessibilityPlanner.changeAnnouncement` decides
    /// what, if anything, is worth speaking). Empty by default —
    /// the shell invents no diagnostics of its own.
    public var diagnostics: [EditorDiagnostic] = [] {
        didSet { handleEditorDiagnosticsChanged(oldValue: oldValue) }
    }

    /// Run-problem squiggles/gutter markers for this document
    /// (issue #47), mapped by the host from the task runner's
    /// problems (`RunProblemDisplay.markers`). Purely visual —
    /// the spoken counterpart is `diagnostics` above, which the
    /// host updates only when a run finishes so VoiceOver is
    /// not spammed mid-stream. Empty by default; setting a new
    /// set repaints fully.
    public var problemUnderlines: [RunProblemUnderline] = [] {
        didSet {
            if oldValue != problemUnderlines {
                requestRedraw(.full)
            }
        }
    }

    /// Symbols supplied from outside (the engine/LSP bridge) for
    /// the Symbols rotor; nil (the default) derives them from the
    /// text with `TextSymbolExtractor` until the C ABI exposes a
    /// document-symbol surface.
    public var externalSymbols: [EditorSymbol]? {
        didSet {
            updateAccessibility()
            accessibilityCustomActions = makeEditorAccessibilityActions()
        }
    }

    /// Find-key commands (⌘F / ⌘G / ⌘⇧G / ⌘⇧F, issue #37)
    /// forwarded to the SwiftUI host, which owns the find bar and
    /// project search panel. Set by `MetalEditorRepresentable`;
    /// nil drops the commands (the host's toolbar shortcuts then
    /// handle them when the view is not first responder).
    public var onFindKeyCommand: ((EditorKeyAction) -> Void)?

    /// Find-match highlight ranges (issue #37): Character ranges
    /// painted in the selection colour under the glyphs, alongside
    /// any column selection. The current match is additionally
    /// the real selection, so it reads as selected text. Setting
    /// a new set repaints fully (highlights span the document).
    public var findHighlightRanges: [Range<Int>] = [] {
        didSet {
            if oldValue != findHighlightRanges {
                requestRedraw(.full)
            }
        }
    }

    /// Where spoken announcements go (issue #5). Production posts
    /// VoiceOver announcements; tests substitute a spy.
    public var accessibilityAnnouncer: AccessibilityAnnouncer = SystemAccessibilityAnnouncer()

    // MARK: - Vim mode (issue #16, additive)

    /// Whether hardware/software keys route through the core Vim
    /// engine. Off by default in the view; the SwiftUI host binds
    /// the persisted setting (default ON) into it. Toggling on
    /// lazily creates the engine controller; toggling off keeps it
    /// (resynced from the shell text on re-enable).
    public var vimEnabled: Bool = false {
        didSet { handleVimEnabledChanged(from: oldValue) }
    }

    /// Document path handed to the engine for `%`/comment syntax.
    /// The host passes only absolute paths here (the rule Vim's
    /// `%` semantics need); relative/sample paths leave it nil.
    /// A new path also drops the shadow core editor so the next
    /// frame reinstalls highlighting when this property is the
    /// effective highlight designator (see `highlightFilename`).
    public var vimFilename: String? {
        didSet {
            guard !isSwitchingDocument else { return }
            if oldValue != vimFilename {
                syntaxHighlighter.invalidate()
                if syncFoldsForCurrentText() {
                    refreshAfterSilentFoldSync()
                }
                vimController?.setFilename(vimFilename)
            }
        }
    }

    /// Path designator for syntax highlighting (wave-2C S4),
    /// decoupled from `vimFilename`: the host passes the document
    /// path regardless of absoluteness (relative and seeded
    /// sample paths included), so the highlighter can key the
    /// language off the extension/name. Falls back to
    /// `vimFilename` when nil. A new value drops the shadow core
    /// editor, exactly like a document switch.
    public var highlightFilename: String? {
        didSet {
            guard !isSwitchingDocument else { return }
            if oldValue != highlightFilename {
                syntaxHighlighter.invalidate()
                if syncFoldsForCurrentText() {
                    refreshAfterSilentFoldSync()
                }
            }
        }
    }

    /// Workspace root path for the engine's `gf` resolution
    /// (core #617, issue #56): pushed into the Vim controller
    /// on change (and at controller install). Nil clears it.
    public var vimWorkspaceRoot: String? {
        didSet {
            guard !isSwitchingDocument else { return }
            if oldValue != vimWorkspaceRoot {
                vimController?.syncWorkspaceRoot(vimWorkspaceRoot)
            }
        }
    }

    /// Called with every engine snapshot (SwiftUI chrome mirror).
    public var onVimSnapshot: ((VimSnapshot) -> Void)?

    /// Called with drained effects plus their snapshot (nil snapshot
    /// for message-only events from key routing).
    public var onVimEffects: (([VimEffect], VimSnapshot?) -> Void)?

    /// The engine bridge owner; nil until Vim is first enabled.
    var vimController: VimController?
    /// View-owned syntax-fold parsing/installation into the document's
    /// single Editor authority, plus the cached display-row projection.
    private var foldParser: Parser?
    private var foldFolder: Folder?
    private var installedFoldFilename: String?
    private var installedFoldBufferKey: DocumentBufferKey?
    private var cachedFoldMap: FoldDisplayMap?
    private var cachedFoldMapKey: FoldMapCacheKey?
    private var isSyncingFoldRanges = false
    /// True when the key sequence just fed is a class-B Vim landing
    /// (search/mark/undo style) that should reveal a fold rather than
    /// snap to its header.
    var revealNextLanding = false
    /// True after a two-key class-B prefix (`'` / `` ` ``) has been fed;
    /// the mark character on the next key arms `revealNextLanding`.
    var pendingMarkLanding = false
    /// Keys fed to the Vim controller since the last snapshot apply
    /// (lets the fold-aware landing correction tell a vertical `j`/`k`
    /// step apart from class-C motions).
    var fedKeysSinceApply: [VimKey] = []
    /// True while a touch press was consumed as a fold tap (no caret
    /// placement/tap escalation on release).
    var foldTogglePressActive = false
    /// True while applying a snapshot to this view (sync hooks off).
    var applyingVimSync = false
    /// Extra painted selection ranges from the engine (visual
    /// block segments, incsearch preview); cleared by `setCaret`.
    var vimAdditionalSelectionRanges: [Range<Int>]?
    /// Highlightedyank flash ranges (issue #51): Character ranges
    /// lit briefly after a yank, cleared by `vimYankFlashWorkItem`
    /// after `VimYankFlashPlanner.durationMilliseconds`.
    var vimYankFlashRanges: [Range<Int>]?
    var vimYankFlashWorkItem: DispatchWorkItem?
    /// Pending easymotion labels (core #550, issue #54) in view
    /// Character offsets, painted over their target glyphs by
    /// `EditorFrameBuilder`; nil unless a label session pends.
    /// Cleared by direct caret moves like the flash above; the
    /// snapshot applier re-publishes them after its own `setCaret`.
    var vimEasymotionLabels: [EasymotionLabelOverlay]?
    /// Caret shape from the latest snapshot's mode.
    var vimCaretShape: VimCaretShape = .bar
    /// Latest snapshot's mode (issue #45: tints the caret from
    /// the theme's Vim palette while Vim is on).
    var vimCurrentMode: VimMode = .normal
    /// Mapping-timeout poll timer (Insert `jj` flush).
    var vimPollTimer: Timer?
    /// Last unnamed-register text mirrored to the pasteboard.
    var vimLastSyncedClipboardText: String?
    /// Last viewport metrics pushed to the Vim engine (issue
    /// #41); layout/font changes re-push when they differ.
    var vimLastSyncedViewport: VimViewportMetrics?

    /// Whether a Metal device is available (the SwiftUI host falls
    /// back to `TextEditor` when it is not).
    public static var isMetalAvailable: Bool {
        MTLCreateSystemDefaultDevice() != nil
    }

    /// Legacy display-list frame builder kept for the KDL1 fallback/parity
    /// path and existing view tests; live geometry/frames no longer read
    /// its layout helpers.
    public let builder = EditorFrameBuilder()

    /// Shared engine layout/geometry adapter (Stage U3): metrics, rows,
    /// caret/selection rects, hit-testing, content size, line access and
    /// grapheme/UTF-16 conversions all come from the attached document's
    /// `KestrelEditor.Editor` layout facade.
    let geometryAdapter = EditorGeometryAdapter()

    /// Adapter synchronized with the view's current document, font,
    /// viewport width and theme gutter policy.
    var geometry: EditorGeometryAdapter {
        geometryAdapter.synchronize(
            document: document,
            font: ctFont,
            viewportWidth: bounds.width,
            configuration: EditorGeometrySupport.configuration(theme: theme))
        return geometryAdapter
    }

    /// Backing storage for `accessibilityValue` (see the override
    /// below). `updateAccessibility()` is the only writer.
    private var storedAccessibilityValue: String?

    /// The editor's spoken value ("Line 2, column 3. 1 warning on
    /// this line", from `EditorAccessibilityPlanner`).
    ///
    /// Overridden because UIKit derives `accessibilityValue` from
    /// the document text for `UITextInput` views: the stored value
    /// `updateAccessibility()` sets is shadowed on read-back, so
    /// VoiceOver would speak the whole document instead of the
    /// caret position (and the Vim-mode suffix appended in
    /// `updateAccessibility()` would never be spoken either).
    public override var accessibilityValue: String? {
        get { storedAccessibilityValue }
        set { storedAccessibilityValue = newValue }
    }

    /// Syntax-highlighting oracle (issue #39): mirrors the document
    /// into a shadow kestrel-core editor, installs its language,
    /// and vends per-glyph colours for the visible window. Empty
    /// results (no filename, unsupported language, oversized
    /// document) paint the plain theme foreground as before.
    let syntaxHighlighter = SyntaxHighlighter()
    public var theme: EditorFrameBuilder.Theme = .kestrelNight {
        didSet {
            // A theme set from outside wins over the automatic
            // Increase-Contrast theme (issue #5); the system-theme
            // path sets `applyingSystemTheme` so it does not lock
            // itself out.
            if !applyingSystemTheme { themeSetExplicitly = true }
            // A gutter-showing theme changes the text inset, so
            // the cached content size (scroll range) must be
            // recomputed under the new theme (issue #45).
            geometryAdapter.invalidateLayoutCaches()
            requestRedraw(.full)
            refreshCompletionPopup()
        }
    }

    /// Fixed editor font size in points (issue #32: persisted
    /// settings). Nil follows Dynamic Type, the pre-#32 behaviour.
    /// Setting it rebuilds the font and metrics immediately.
    public var preferredPointSize: CGFloat? {
        didSet {
            guard oldValue != preferredPointSize else { return }
            rebuildEditorFont()
        }
    }

    /// Editor font family (issue #45: persisted settings).
    /// Setting it rebuilds the font and metrics immediately, like
    /// `preferredPointSize`.
    public var preferredFontFamily: EditorFontFamily = .systemMono {
        didSet {
            guard oldValue != preferredFontFamily else { return }
            rebuildEditorFont()
        }
    }

    /// The font size actually on screen (the explicit setting, or
    /// the Dynamic Type size when following it). The host uses it
    /// as the ⌘+/⌘− base so the first adjustment starts from the
    /// size the user sees (issue #45).
    public var currentEditorPointSize: CGFloat { uiFont.pointSize }

    /// Two-finger pinch font sizing (issue #45): called with the
    /// new size in points while the user pinches. Set by
    /// `MetalEditorRepresentable`; nil disables pinch sizing (the
    /// gesture still suppresses scroll-pan while pinching).
    public var onPinchFontSize: ((Double) -> Void)?

    /// Font-size key commands (⌘+ / ⌘− / ⌘0, issue #45) forwarded
    /// to the SwiftUI host with the size on screen, mirroring
    /// `onFindKeyCommand`. Set by `MetalEditorRepresentable`.
    public var onFontKeyCommand: ((EditorKeyAction, CGFloat) -> Void)?

    /// Run-panel key command (⌘J, issue #85) forwarded to the
    /// SwiftUI host, which owns the panel. Set by
    /// `MetalEditorRepresentable`.
    public var onRunPanelKeyCommand: (() -> Void)?

    /// Terminal-pane key command (⌘`, issue #192) forwarded to the
    /// SwiftUI host, which owns the pane. Set by
    /// `MetalEditorRepresentable`.
    public var onTerminalKeyCommand: (() -> Void)?

    /// Gutter tap callback (issue #194): called with the 0-based logical
    /// line when the user taps the gutter strip (where breakpoint dots
    /// paint). Fold-indicator taps still toggle folds first.
    public var onGutterTap: ((Int) -> Void)?

    /// 0-based logical lines with breakpoint gutter dots (issue #194).
    /// Purely visual; setting a new set repaints fully.
    public var breakpointLines: [Int] = [] {
        didSet {
            if oldValue != breakpointLines {
                requestRedraw(.full)
            }
        }
    }

    /// Whether reveal/page scrolls animate (issue #32). The
    /// planner still forces instant jumps under Reduce Motion.
    public var smoothScrollingEnabled: Bool = true

    /// Applies a settings-chosen theme (issue #32). An explicit
    /// choice locks out the automatic Increase-Contrast swap; a
    /// non-explicit (`.automatic`) choice re-arms it so the trait
    /// resolver in `applySystemContrastTheme()` stays in charge.
    func applySettingsTheme(_ newTheme: EditorFrameBuilder.Theme, explicitly: Bool) {
        if explicitly {
            themeSetExplicitly = true
            theme = newTheme
        } else {
            themeSetExplicitly = false
            applyingSystemTheme = true
            theme = newTheme
            applyingSystemTheme = false
        }
    }

    /// Rebuilds the editor font from `preferredPointSize` (or
    /// Dynamic Type when nil) and refreshes everything derived
    /// from it: metrics, glyph atlas, content size, overlays.
    private func rebuildEditorFont() {
        if let preferredPointSize {
            uiFont = preferredFontFamily.uiFont(size: preferredPointSize)
        } else {
            uiFont = preferredFontFamily.scaledUIFont()
        }
        cachedCTFont = nil
        fontMetrics = EditorFontMetrics.metrics(for: ctFont)
        directRenderer?.atlas.reset()
        legacyRenderer?.atlas.reset()
        geometryAdapter.invalidateLayoutCaches()
        clampScrollOffset()
        refreshTouchOverlays()
        refreshCompletionPopup()
        // Issue #41: char advance/line height just changed, so
        // the Vim page/wrap sizes must be recomputed now (the
        // bounds may be unchanged, so layoutSubviews may not
        // fire for this).
        syncVimViewportIfNeeded(force: true)
        requestRedraw(.full)
    }

    // MARK: - Private state

    /// Live direct-frame Metal renderer (U1c2): consumes the CoreText
    /// per-face frame straight from the single Editor authority.
    let directRenderer: MetalEditorRenderer?
    /// Legacy KDL1 display-list renderer kept only as a fallback when
    /// direct init fails (and as the parity/golden path until U3 retires
    /// `EditorFrameBuilder`). The live path never touches it while
    /// `directRenderer` is available.
    var legacyRenderer: MetalDisplayListRenderer?
    /// Last display scale the atlases were built for; a change resets them.
    private var lastRenderScale: CGFloat?
    /// Telemetry/test seams: direct frames built vs legacy KDL1 encodes on
    /// the live path.
    private(set) var liveDirectFrameBuilds = 0
    private(set) var legacyFrameEncodes = 0
    /// Test seam: force the legacy fallback branch.
    var disableDirectFramePathForTesting = false
    /// Test seam: intercept legacy `DisplayListCodec.encode` to prove the
    /// live direct path never calls it.
    var legacyFrameEncoderForTesting: ((DisplayListFrame) throws -> [UInt8])?
    /// True when live frames use the direct CoreText/Metal pipeline.
    var usesDirectFramePath: Bool {
        directRenderer != nil && !disableDirectFramePathForTesting
    }
    private var displayLink: CADisplayLink?
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "EditorRender")
    private var uiFont: UIFont
    /// Cached CoreText face for `uiFont`, reused by geometry/frame paths
    /// instead of recreating a `CTFont` on every `geometry` access.
    private var cachedCTFont: CTFont?
    private var fontMetrics: EditorFontMetrics
    private(set) var needsFrame = true
    private(set) var didRenderFirstFrame = false
    private(set) var pendingDamage: [DisplayListDamageRect] = []
    private(set) var fullRedrawPending = true
    /// Structural presentation key of the last built frame; a change
    /// forces `.fullRedraw` regardless of queued partial damage.
    private var lastFrameStructure: FrameStructureKey?
    private var caretBlinkVisible = true
    /// Text snapshot cache keyed by buffer identity (never authority;
    /// dropped on every buffer mutation).
    private var cachedTextSnapshot: String?
    private var cachedTextKey: DocumentBufferKey?
    /// Current IME marked span in UTF-16 offsets, derived from the
    /// document's active composition.
    var markedTextRange16: Range<Int>? { document?.markedCompositionUTF16Range }
    var isMarkedTextComposing: Bool { document?.isComposingMarkedText ?? false }
    /// The `UITextInputDelegate` the system installs (issue #4).
    /// #3 discarded it in the `inputDelegate` stub, which breaks IME
    /// coordination; the view now stores it and forwards change
    /// notifications.
    var storedInputDelegate: UITextInputDelegate?
    /// Cached UTF-16 offset map for the attached document's current
    /// buffer identity (issue #4), so `UITextInput` position queries
    /// stay off the O(n) rescan path.
    var cachedUTF16Map: UTF16OffsetMap?
    var cachedUTF16Key: DocumentBufferKey?
    /// Derived-symbol cache (issue #5), keyed by buffer identity.
    var cachedAccessibilitySymbols: [EditorSymbol]?
    var cachedAccessibilitySymbolKey: DocumentBufferKey?
    /// Whether `theme` was set explicitly by the host (issue #5);
    /// while true, Increase Contrast does not override it.
    var themeSetExplicitly = false
    var applyingSystemTheme = false
    /// Test seam for Reduce Motion (issue #5): when set, momentum
    /// scrolling consults this instead of the system setting,
    /// which unit tests cannot flip.
    var accessibilityReduceMotionOverride: Bool?
    /// Retention for the contrast trait-change registration
    /// (issue #5); the registration lives as long as the view.
    var accessibilityTraitRegistration: UITraitChangeRegistration?
    /// Touch/Pencil selection chrome and state (issue #6, see
    /// `Editor/Touch/`): loupe, handles, hover preview, and the
    /// press/tap-sequence planners. Internal like the #4 input
    /// state so the sibling touch extension can drive them.
    let touchLoupeView = TouchLoupeView()
    let selectionStartHandleView = SelectionHandleView(kind: .start)
    let selectionEndHandleView = SelectionHandleView(kind: .end)
    let pencilHoverPreviewView = PencilHoverPreviewView()
    /// Caret completion popup overlay + coordination logic
    /// (office-appliance phase 2).
    let completionPopupView = CompletionPopupView()
    let completionPopupController = CompletionPopupController()
    var touchPressState = TouchPressState()
    var tapSequenceTracker = TapSequenceTracker()
    var loupeTimer: Timer?
    /// Set once a three-finger pinch-out has pasted, so one pinch
    /// pastes exactly once (see `handleMultiFingerPinch`).
    var pinchGestureFired = false
    /// Two-finger font pinch state (issue #45, driven from
    /// `MetalEditorView+Touch`): the size on screen when the
    /// pinch began, the last size emitted to the host, and
    /// whether scroll-pan must stand down while pinching.
    var fontPinchBaseSize: Double?
    var lastPinchEmittedSize: Double?
    var isFontPinching = false
    let touchSignposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "EditorTouch")

    /// Internal (not private) so same-module extensions in other
    /// files (`MetalEditorView+Vim`, issue #51 flash) can ask for
    /// repaints.
    enum RedrawRequest {
        case full
        case damage([DisplayListDamageRect])
    }

    /// Payload chosen by `prepareDisplayFrame` for one display-link tick.
    enum PreparedDisplayFrame {
        case direct(LiveEditorFrameResult)
        case legacy([UInt8])
        case unavailable
    }

    // MARK: - Init / layer

    public init(document: NativeEditorDocument) {
        let device = MTLCreateSystemDefaultDevice()
        let direct = device.flatMap { MetalEditorRenderer(device: $0) }
        directRenderer = direct
        legacyRenderer = direct == nil
            ? device.flatMap { MetalDisplayListRenderer(device: $0) } : nil
        uiFont = MetalEditorView.makeEditorFont()
        fontMetrics = EditorFontMetrics.metrics(for: MetalEditorView.ctFont(from: uiFont))
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = [.staticText]
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        addGestureRecognizer(pan)
        if #available(iOS 16.0, *) {
            addInteraction(UIEditMenuInteraction(delegate: self))
        }
        installTouchSupport()
        installPointerSupport()
        installCompletionPopupOverlay()
        NotificationCenter.default.addObserver(
            self, selector: #selector(contentSizeCategoryChanged),
            name: UIContentSizeCategory.didChangeNotification, object: nil)
        attach(document: document)
        installAccessibilitySupport()
        updateAccessibility()
    }

    /// Standalone/test initializer: the view owns a private
    /// `NativeEditorDocument` for the supplied text (there is still no
    /// view-local text/undo authority). Production views attach the
    /// window model's document through `attach(document:)`.
    public convenience init(text: String = "") {
        self.init(document: NativeEditorDocument(
            path: "", text: text, baseline: .currentText))
    }

    // MARK: - Document attachment

    /// Attaches the single document authority this view presents.
    /// Detaches any previous document first (committing its active IME
    /// composition), resets view-only presentation state (scroll,
    /// overlays, transient selections, Vim mirror, fold/syntax caches)
    /// and reads the new document's selection. Safe to call from
    /// `updateUIView` on every tab/document switch; calling with the
    /// already-attached document is a no-op.
    public func attach(document newDocument: NativeEditorDocument) {
        attach(
            document: newDocument,
            vimFilename: vimFilename,
            highlightFilename: highlightFilename,
            vimWorkspaceRoot: vimWorkspaceRoot)
    }

    /// Metadata-aware attach used by `MetalEditorRepresentable` so a
    /// document switch applies the new document's filename/language
    /// before parsing folds or creating the Vim controller (no stale
    /// old-document parse/controller and no extra reparse). All host
    /// updates are coalesced through the deferred callback wrapper.
    func attach(
        document newDocument: NativeEditorDocument,
        vimFilename newVimFilename: String?,
        highlightFilename newHighlightFilename: String?,
        vimWorkspaceRoot newWorkspaceRoot: String?,
        deferVimInstall: Bool = false
    ) {
        if self.document === newDocument {
            return
        }
        let preservedSelection = newDocument.primarySelection
        tearDownAttachedDocument(commitComposition: true, resetPresentation: true)
        withSuppressedHostUpdates {
            isSwitchingDocument = true
            vimFilename = newVimFilename
            highlightFilename = newHighlightFilename
            vimWorkspaceRoot = newWorkspaceRoot
            isSwitchingDocument = false
            document = newDocument
            documentObserverToken = newDocument.addChangeObserver { [weak self] change in
                self?.documentDidChange(change)
            }
            beforeChangeHandlerToken = newDocument.addBeforeChangeHandler { [weak self] in
                guard let self, self.document === newDocument else { return }
                _ = self.syncFoldsForCurrentText()
            }
            resetViewOnlyStateForDocument()
            resetFoldCoordinator()
            invalidateBufferCaches()
            syntaxHighlighter.invalidate()
            scrollOffset = .zero
            performViewDocumentMutation {
                _ = syncFoldsForCurrentText()
            }
            if !deferVimInstall {
                installVimForAttachedDocument()
            }
            restoreVimPreservedSelection(preservedSelection)
            seedObservedDocumentState()
            completionPopupController.seedDocument(
                text: text, caretCharacterIndex: caretCharIndex,
                path: newDocument.path, isRemote: newDocument.isRemote,
                isPreview: newDocument.isPreviewOnly)
            updateAccessibility()
            accessibilityCustomActions = makeEditorAccessibilityActions()
            refreshTouchOverlays()
            requestRedraw(.full)
        }
        emitHostDocumentChange()
    }

    /// Completes a deferred Vim install scheduled after a SwiftUI
    /// update (production representable path) without mutating the
    /// document/publishing during `updateUIView`.
    func installDeferredVimAfterAttach() {
        guard vimEnabled, vimController == nil else { return }
        let preservedSelection = document?.primarySelection
        withSuppressedHostUpdates {
            installVimForAttachedDocument()
            restoreVimPreservedSelection(preservedSelection)
            seedObservedDocumentState()
            updateAccessibility()
            refreshTouchOverlays()
            requestRedraw(.full)
        }
        emitHostDocumentChange()
    }

    /// Detaches the current document authority, restoring this view to
    /// an inert empty presentation. Active IME composition on the old
    /// document is committed so no marked text is left dangling.
    public func detach() {
        tearDownAttachedDocument(commitComposition: true, resetPresentation: true)
        updateAccessibility()
        refreshTouchOverlays()
        requestRedraw(.full)
    }

    private func tearDownAttachedDocument(
        commitComposition: Bool, resetPresentation: Bool
    ) {
        if let token = documentObserverToken {
            document?.removeChangeObserver(token)
            documentObserverToken = nil
        }
        if let token = beforeChangeHandlerToken {
            document?.removeBeforeChangeHandler(token)
            beforeChangeHandlerToken = nil
        }
        if commitComposition, let old = document, old.isComposingMarkedText {
            _ = old.commitMarkedComposition()
        }
        if let controller = vimController {
            stopVimPollTimer()
            _ = controller
        }
        vimController = nil
        document = nil
        lastObservedBufferKey = nil
        lastObservedFoldVersion = 0
        lastObservedWrapEnabled = false
        lastObservedSelectionAnchor = nil
        lastObservedSelectionHead = nil
        resetFoldCoordinator()
        invalidateBufferCaches()
        syntaxHighlighter.invalidate()
        if resetPresentation {
            resetViewOnlyStateForDocument()
        }
    }

    private func resetViewOnlyStateForDocument() {
        cancelLoupeTimer()
        touchPressState.cancel()
        touchLoupeView.hide()
        pencilHoverPreviewView.hide()
        foldTogglePressActive = false
        tapSequenceTracker.reset()
        columnSelectionRanges = nil
        clearVimTransientState()
        pendingMarkLanding = false
        revealNextLanding = false
        fedKeysSinceApply = []
        vimLastSyncedClipboardText = nil
        vimLastSyncedViewport = nil
        smoothScrollAnimation = nil
        cancelMomentum()
        scrollOffset = .zero
        completionPopupController.reset()
        completionPopupView.hide()
    }

    func clearVimTransientState() {
        vimYankFlashWorkItem?.cancel()
        vimYankFlashWorkItem = nil
        vimYankFlashRanges = nil
        vimEasymotionLabels = nil
        vimAdditionalSelectionRanges = nil
        vimCaretShape = .bar
        vimCurrentMode = .normal
    }

    private func installVimForAttachedDocument() {
        guard vimEnabled else { return }
        let preservedSelection = document?.primarySelection
        installVimControllerIfNeeded()
        guard let controller = vimController else { return }
        if let snapshot = controller.refresh() {
            applyVimSnapshot(snapshot)
        }
        restoreVimPreservedSelection(preservedSelection)
        syncVimViewportIfNeeded(force: true)
    }

    /// Vim normal-mode snapshots are collapsed; preserve an existing
    /// document selection anchor across Vim installation/re-attach so a
    /// document switch or enabling Vim never drops a saved selection.
    /// Restores view presentation (overlays/handles/accessibility/
    /// repaint) and notifies the host.
    @discardableResult
    func restoreVimPreservedSelection(_ saved: Selection?) -> Bool {
        guard let saved, saved.anchor != saved.head, let document else { return false }
        guard let current = document.primarySelection,
              current.anchor == current.head else { return false }
        performViewDocumentMutation {
            _ = try? document.setSelection(anchor: saved.anchor, head: saved.head)
        }
        columnSelectionRanges = nil
        requestRedraw(.full)
        updateAccessibility()
        refreshTouchOverlays()
        notifyTextInputDelegateSelectionDidChange()
        seedObservedDocumentState()
        emitHostDocumentChange()
        return true
    }

    private func resetFoldCoordinator() {
        foldParser = nil
        foldFolder = nil
        installedFoldFilename = nil
        installedFoldBufferKey = nil
        cachedFoldMap = nil
        cachedFoldMapKey = nil
        isSyncingFoldRanges = false
    }

    func seedObservedDocumentState() {
        guard let document else {
            lastObservedBufferKey = nil
            lastObservedFoldVersion = 0
            lastObservedWrapEnabled = false
            lastObservedSelectionAnchor = nil
            lastObservedSelectionHead = nil
            return
        }
        lastObservedBufferKey = documentBufferKey()
        lastObservedFoldVersion = document.foldVersion
        lastObservedWrapEnabled = document.editor.config.wrapEnabled
        let selection = document.primarySelection
        lastObservedSelectionAnchor = selection?.anchor
        lastObservedSelectionHead = selection?.head
    }

    // MARK: - Document access / caches

    func documentBufferKey() -> DocumentBufferKey? {
        guard let document else { return nil }
        return DocumentBufferKey(
            documentID: ObjectIdentifier(document),
            epoch: document.editor.bufferEpoch,
            version: document.editor.buffer.version)
    }

    private func currentTextSnapshot() -> String {
        guard let document else { return "" }
        guard let key = documentBufferKey() else { return document.text }
        if cachedTextKey == key, let snapshot = cachedTextSnapshot {
            return snapshot
        }
        let snapshot = document.text
        cachedTextSnapshot = snapshot
        cachedTextKey = key
        return snapshot
    }

    private func invalidateBufferCaches() {
        cachedTextSnapshot = nil
        cachedTextKey = nil
        cachedUTF16Map = nil
        cachedUTF16Key = nil
        cachedAccessibilitySymbols = nil
        cachedAccessibilitySymbolKey = nil
        cachedFoldMap = nil
        cachedFoldMapKey = nil
        geometryAdapter.invalidateBufferCaches()
    }

    /// Replaces the whole document text through the attached
    /// document's transaction path (host/tests compatibility setter).
    /// Preview-only documents fail closed and keep their bounded
    /// excerpt immutable.
    private func setDocumentTextFromHost(_ newValue: String) {
        guard let document, !document.isPreviewOnly else { return }
        guard newValue != text else { return }
        let oldCaret = caretCharIndex
        let oldAnchor = selectionAnchor
        let charCount = newValue.count
        let clampedCaret = max(0, min(oldCaret, charCount))
        let clampedAnchor = oldAnchor.map { max(0, min($0, charCount)) }
        let newMap = UTF16OffsetMap(newValue)
        let scalarCaret = Self.scalarIndex(
            forUTF16Offset: newMap.utf16Offset(forCharIndex: clampedCaret), in: newValue)
        let scalarAnchor = clampedAnchor.map {
            Self.scalarIndex(
                forUTF16Offset: newMap.utf16Offset(forCharIndex: $0), in: newValue)
        }
        let selection = SelectionSet([Selection(
            anchor: scalarAnchor ?? scalarCaret, head: scalarCaret)])
        let oldText = text
        performViewDocumentMutation {
            if let diff = VimTextDiff.edit(old: oldText, new: newValue) {
                let scalarRange = scalarRange(forCharRange: diff.range)
                _ = try? document.replaceRange(
                    scalarRange, with: diff.insertion,
                    selectionsAfter: selection,
                    groupableTyping: false)
            } else {
                _ = try? document.setText(newValue, selectionsAfter: selection)
            }
        }
        _ = syncFoldsForCurrentText()
        clampScrollOffset()
        requestRedraw(.full)
        updateAccessibility()
        refreshTouchOverlays()
        notifyTextInputDelegateTextDidChange()
        syncTextToVimIfNeeded()
        onTextChange?(text, caretCharIndex)
        emitHostDocumentChange()
    }

    static func scalarIndex(forUTF16Offset offset: Int, in text: String) -> Int {
        var utf16 = 0
        var scalarIndex = 0
        for scalar in text.unicodeScalars {
            if utf16 >= offset { break }
            utf16 += String(scalar).utf16.count
            scalarIndex += 1
        }
        return scalarIndex
    }

    func scalarIndex(forCharIndex charIndex: Int) -> Int {
        guard document != nil else { return charIndex }
        return geometry.scalarIndex(forCharacterIndex: charIndex)
    }

    func scalarRange(forCharRange range: Range<Int>) -> Range<Int> {
        guard document != nil else { return range }
        return geometry.scalarRange(forCharacterRange: range)
    }

    func charIndex(forScalarIndex scalarIndex: Int) -> Int {
        guard document != nil else { return scalarIndex }
        return geometry.characterIndex(forScalarIndex: scalarIndex)
    }

    /// Runs a view-initiated document mutation. The document observer
    /// only invalidates caches while nested; the initiating view method
    /// keeps ownership of redraw/damage, accessibility, overlays,
    /// delegate notifications and Vim sync (preserving pre-cutover
    /// behavior).
    @discardableResult
    func performViewDocumentMutation<T>(_ body: () throws -> T) rethrows -> T {
        viewMutationDepth += 1
        defer { viewMutationDepth -= 1 }
        return try body()
    }

    /// Emits the latest compact document projection to the host.
    /// Suppressed/coalesced during SwiftUI `updateUIView` batches so
    /// host @State/@Published mutations never happen synchronously
    /// inside a SwiftUI view update.
    func emitHostDocumentChange() {
        guard let document, onDocumentChange != nil else { return }
        if hostCallbackSuppressionDepth > 0 {
            pendingHostDocumentChange = true
            return
        }
        onDocumentChange?(document.currentChange())
    }

    func withDeferredHostDocumentChange<T>(_ body: () -> T) -> T {
        hostCallbackSuppressionDepth += 1
        defer {
            hostCallbackSuppressionDepth -= 1
            if hostCallbackSuppressionDepth == 0, pendingHostDocumentChange {
                pendingHostDocumentChange = false
                scheduleDeferredHostDocumentChange()
            }
        }
        return body()
    }

    /// Suppresses intermediate host emissions while a view operation
    /// performs several document updates (attach/Vim install/restore),
    /// then lets the caller emit one final current projection. When
    /// nested inside `withDeferredHostDocumentChange`, leaves the
    /// deferred flush to the outer SwiftUI update batch.
    func withSuppressedHostUpdates<T>(_ body: () -> T) -> T {
        let outerDepth = hostCallbackSuppressionDepth
        hostCallbackSuppressionDepth += 1
        defer {
            hostCallbackSuppressionDepth = outerDepth
            if outerDepth == 0 {
                pendingHostDocumentChange = false
            }
        }
        return body()
    }

    /// Refreshes presentation after a silent fold install that happened
    /// outside a document notification (filename/language change or
    /// display-link catch-up): cache/scroll/a11y/overlays/repaint plus
    /// observed-state sync and a current host projection.
    func refreshAfterSilentFoldSync() {
        guard document != nil else { return }
        geometryAdapter.invalidateContentSizeCache()
        clampScrollOffset()
        updateAccessibility()
        refreshTouchOverlays()
        requestRedraw(.full)
        seedObservedDocumentState()
        emitHostDocumentChange()
    }

    private func scheduleDeferredHostDocumentChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hostCallbackSuppressionDepth == 0,
                  let document = self.document, let handler = self.onDocumentChange
            else { return }
            handler(document.currentChange())
        }
    }

    /// Handles document change events (both local view mutations and
    /// external reload/restore/direct-document updates). Local
    /// mutations only refresh caches; external mutations refresh the
    /// full presentation from the document without re-pushing text or
    /// resetting the caret.
    private func documentDidChange(_ change: NativeEditorDocument.Change) {
        guard !handlingDocumentChange, let document else { return }
        handlingDocumentChange = true
        defer { handlingDocumentChange = false }

        let previousBuffer = lastObservedBufferKey
        let newBuffer = documentBufferKey()
        let bufferChanged = previousBuffer != newBuffer
        let previousFold = lastObservedFoldVersion
        var foldChanged = change.foldVersion != previousFold
        let previousWrap = lastObservedWrapEnabled
        let wrapChanged = document.editor.config.wrapEnabled != previousWrap

        if bufferChanged {
            invalidateBufferCaches()
            columnSelectionRanges = nil
            smoothScrollAnimation = nil
            if document.foldVersion != previousFold {
                foldChanged = true
            }
        }
        if foldChanged || wrapChanged {
            cachedFoldMapKey = nil
            cachedFoldMap = nil
            geometryAdapter.invalidateContentSizeCache()
        }
        let selection = document.primarySelection
        let selectionChanged = selection?.anchor != lastObservedSelectionAnchor
            || selection?.head != lastObservedSelectionHead
        lastObservedBufferKey = documentBufferKey()
        lastObservedFoldVersion = document.foldVersion
        lastObservedWrapEnabled = document.editor.config.wrapEnabled
        lastObservedSelectionAnchor = selection?.anchor
        lastObservedSelectionHead = selection?.head

        if bufferChanged || selectionChanged {
            completionPopupController.documentDidChange(
                text: text, caretCharacterIndex: caretCharIndex,
                path: document.path, isRemote: document.isRemote,
                isPreview: document.isPreviewOnly)
            refreshCompletionPopup()
        }

        guard viewMutationDepth == 0 else { return }

        if bufferChanged || foldChanged || wrapChanged {
            clampScrollOffset()
            refreshTouchOverlays()
            requestRedraw(.full)
            updateAccessibility()
        } else if selectionChanged {
            refreshTouchOverlays()
            requestRedraw(.full)
            updateAccessibility()
        }
        if !document.isComposingMarkedText {
            if bufferChanged {
                syncTextToVimIfNeeded()
            } else if selectionChanged {
                syncCursorToVimIfNeeded()
            }
        }
        if bufferChanged {
            notifyTextInputDelegateTextDidChange()
        }
        if selectionChanged {
            notifyTextInputDelegateSelectionDidChange()
        }
        if bufferChanged || selectionChanged || foldChanged {
            onTextChange?(text, caretCharIndex)
            emitHostDocumentChange()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MetalEditorView is created programmatically")
    }

    deinit {
        if let token = documentObserverToken {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    document?.removeChangeObserver(token)
                }
            } else {
                let ownedDocument = document
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        ownedDocument?.removeChangeObserver(token)
                    }
                }
            }
        }
        if let token = beforeChangeHandlerToken {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    document?.removeBeforeChangeHandler(token)
                }
            } else {
                let ownedDocument = document
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        ownedDocument?.removeBeforeChangeHandler(token)
                    }
                }
            }
        }
        NotificationCenter.default.removeObserver(self)
        displayLink?.invalidate()
        vimYankFlashWorkItem?.cancel()
    }

    public override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    public override var canBecomeFirstResponder: Bool { true }

    /// Full Keyboard Access (issue #5): the editor is a focus
    /// stop, not just a responder — Tab/Shift-Tab (with FKA on)
    /// lands here so every editor function is reachable without a
    /// pointer, and the key commands/rotors below do the rest.
    public override var canBecomeFocused: Bool { true }

    // Increase Contrast changes arrive via the trait-change
    // registration in `installAccessibilitySupport()` (issue #5,
    // iOS 17 API replacing the deprecated traitCollectionDidChange
    // override): no animation is involved — the next frame simply
    // paints the new colours — so this is Reduce-Motion safe.

    static func makeEditorFont() -> UIFont {
        EditorFontFamily.systemMono.scaledUIFont()
    }

    static func ctFont(from font: UIFont) -> CTFont {
        CTFontCreateWithFontDescriptor(
            font.fontDescriptor as CTFontDescriptor, font.pointSize, nil)
    }

    private var ctFont: CTFont {
        if let cachedCTFont { return cachedCTFont }
        let created = Self.ctFont(from: uiFont)
        cachedCTFont = created
        return created
    }

    var displayScale: CGFloat {
        contentScaleFactor > 0 ? contentScaleFactor : window?.screen.scale ?? 2
    }

    // MARK: - Layout & display link

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let metalLayer, let device = directRenderer?.device ?? legacyRenderer?.device {
            metalLayer.device = device
            metalLayer.pixelFormat = .bgra8Unorm
            metalLayer.framebufferOnly = false
            metalLayer.drawableSize = CGSize(
                width: max(1, bounds.width * displayScale),
                height: max(1, bounds.height * displayScale))
        }
        let scale = displayScale
        if lastRenderScale != scale {
            lastRenderScale = scale
            directRenderer?.atlas.reset()
            legacyRenderer?.atlas.reset()
        }
        clampScrollOffset()
        refreshTouchOverlays()
        refreshCompletionPopup()
        // Issue #41: keep the Vim engine's page/wrap sizes
        // matched to the viewport (no-op when Vim is off).
        syncVimViewportIfNeeded()
        requestRedraw(.full)
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            displayLink?.invalidate()
            displayLink = nil
        } else if displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(displayLinkFired(_:)))
            // ProMotion: ask for up to 120 Hz, preferring it; the OS
            // still drops to lower rates when nothing is animating.
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: 30, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        // Caret blink at ~1.9 Hz: toggle damage for this tick only.
        let blinkPhase = Int(link.timestamp / 0.53) % 2 == 0
        if blinkPhase != caretBlinkVisible {
            caretBlinkVisible = blinkPhase
            requestRedraw(.damage([caretDamageRect()]))
        }
        if momentumScroller.isActive {
            advanceMomentum(at: link.timestamp)
        }
        advanceSmoothScroll(at: link.timestamp)
        // Issue #741: poll a pending incremental syntax parse for fold
        // ranges on every display-link tick, even when no frame is due
        // (the next render would otherwise be the ~0.53s caret blink,
        // after the settle deadline). A changed mapping schedules a
        // full redraw and fresh scroll clamp.
        if syncFoldsForCurrentText() {
            refreshAfterSilentFoldSync()
            fullRedrawPending = true
            pendingDamage.removeAll()
            needsFrame = true
        }
        // Structural changes that bypass view setters (e.g. an editor wrap
        // toggle) still must repaint the whole viewport on the next tick.
        if lastFrameStructure != nil,
           currentFrameStructure() != lastFrameStructure
        {
            fullRedrawPending = true
            pendingDamage.removeAll()
            needsFrame = true
        }
        guard needsFrame,
              directRenderer != nil || legacyRenderer != nil,
              let metalLayer,
              bounds.width > 0, bounds.height > 0,
              let drawable = metalLayer.nextDrawable()
        else { return }
        renderDisplayFrame(drawable: drawable)
    }

    /// Runs one display-link frame into `drawable` (test seam for the
    /// exact production path). Returns whether a frame was presented.
    @discardableResult
    func renderNextFrameForTesting(drawable: CAMetalDrawable) -> Bool {
        guard needsFrame,
              directRenderer != nil || legacyRenderer != nil,
              bounds.width > 0, bounds.height > 0
        else { return false }
        return renderDisplayFrame(drawable: drawable)
    }

    /// Encodes/renders one pending frame. If the renderer drops or fails
    /// the frame (ring backpressure, backing/blit failure), no pixels were
    /// presented or retained: the view keeps `needsFrame` set and escalates
    /// the retry to a full redraw so the next display-link tick cannot skip
    /// a redraw or reuse stale scissored damage.
    @discardableResult
    private func renderDisplayFrame(drawable: CAMetalDrawable) -> Bool {
        var shouldConsume = false
        var droppedFrame = false
        let interval = signposter.beginInterval("EditorFrame")
        defer {
            signposter.endInterval("EditorFrame", interval)
            if shouldConsume {
                needsFrame = false
                pendingDamage.removeAll()
                fullRedrawPending = false
            } else if droppedFrame {
                // Never skip a redraw after a dropped/backpressured frame;
                // escalate the retry to a full redraw.
                fullRedrawPending = true
                pendingDamage.removeAll()
                needsFrame = true
            }
        }

        let prepared = prepareDisplayFrame(
            fullRedraw: fullRedrawPending, damage: pendingDamage)
        let c = displayListColorComponents(theme.background)
        let clearColor = MTLClearColor(
            red: Double(c.r), green: Double(c.g),
            blue: Double(c.b), alpha: Double(c.a))
        var presented = false
        switch prepared {
        case .direct(let result):
            if let directRenderer {
                presented = directRenderer.render(
                    frame: result.frame, damage: result.damage, to: drawable,
                    font: ctFont, scale: displayScale, clearColor: clearColor)
                shouldConsume = presented
                droppedFrame = !presented
            } else {
                shouldConsume = true
            }
        case .legacy(let blob):
            if let legacyRenderer {
                presented = legacyRenderer.renderToDrawable(
                    frameBytes: blob, drawable: drawable, font: ctFont,
                    scale: displayScale, clearColor: clearColor)
                shouldConsume = presented
                droppedFrame = !presented
            } else {
                shouldConsume = true
            }
        case .unavailable:
            // Frame preparation/encoding could not produce a payload
            // (malformed/unencodable state); consume to avoid spinning.
            shouldConsume = true
        }
        if presented && !didRenderFirstFrame {
            // First editable frame presented (issue #9): end the
            // launch clock and release work deferred until now.
            didRenderFirstFrame = true
            LaunchProfiler.shared.markFirstFrame()
            DeferredStartupTasks.shared.runDeferredTasks()
        }
        return presented
    }

    /// Current structural presentation inputs that must trigger a full
    /// redraw when they change (theme/font/viewport/wrap/fold/composition).
    private func currentFrameStructure() -> FrameStructureKey {
        FrameStructureKey(
            theme: theme,
            fontName: uiFont.fontName,
            fontSize: uiFont.pointSize,
            boundsSize: bounds.size,
            wrapEnabled: document?.editor.config.wrapEnabled ?? false,
            foldVersion: document?.foldVersion ?? 0,
            isComposing: document?.isComposingMarkedText ?? false)
    }

    /// Returns true exactly once when the structural key differs from the
    /// last built frame, and records the new key.
    private func consumeFrameStructureChange() -> Bool {
        let current = currentFrameStructure()
        defer { lastFrameStructure = current }
        guard let lastFrameStructure else { return false }
        return lastFrameStructure != current
    }

    /// Builds one live direct CoreText/per-face frame through the attached
    /// document's single Editor authority. No `EditorFrameBuilder.build`
    /// layout and no KDL1 encode happen here; the result is consumed
    /// directly by `MetalEditorRenderer`.
    func makeDirectFrame(
        fullRedraw: Bool,
        damage: [DisplayListDamageRect]
    ) -> LiveEditorFrameResult {
        let structureChanged = consumeFrameStructureChange()
        let forceFullRedraw = fullRedraw || structureChanged
        let additional = (columnSelectionRanges ?? vimAdditionalSelectionRanges ?? [])
            + findHighlightRanges + (vimYankFlashRanges ?? [])
        let explicitDamage: EditorFrameDamage = forceFullRedraw
            ? .fullRedraw
            : .rects(damage.map {
                DamageRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h)
            })
        let attachedDocument = document
        let request = LiveEditorFrameRequest(
            document: attachedDocument,
            viewportSize: bounds.size,
            scrollOffset: scrollOffset,
            font: ctFont,
            theme: theme,
            contentInsetTop: CGFloat(EditorGeometrySupport.defaultContentInsetTop),
            contentInsetLeft: CGFloat(EditorGeometrySupport.defaultContentInsetLeft),
            graphemeMap: attachedDocument == nil ? nil : geometry.graphemeMap(),
            additionalSelectionRanges: additional,
            showPrimarySelection: columnSelectionRanges == nil,
            syntaxSpans: [],
            syntaxSpansProvider: { [self] range in
                guard !range.isEmpty, let attachedDocument else { return [] }
                // Document-backed visible-window highlighting: no full text
                // snapshot materialization per frame (U2).
                return highlightSpans(
                    in: attachedDocument,
                    firstLine: range.lowerBound, rowCount: range.count)
            },
            problemUnderlines: problemUnderlines,
            breakpointLines: breakpointLines,
            easymotionLabels: vimEasymotionLabels ?? [],
            caretShape: vimCaretShape,
            caretColor: nil,
            vimMode: vimEnabled ? vimCurrentMode : nil,
            damage: explicitDamage)
        liveDirectFrameBuilds += 1
        return LiveEditorFrameSource.makeFrame(request)
    }

    /// Selects the live direct frame pipeline, falling back to the legacy
    /// builder + KDL1 renderer only when direct Metal init failed (or a
    /// test forces the fallback branch).
    func prepareDisplayFrame(
        fullRedraw: Bool,
        damage: [DisplayListDamageRect]
    ) -> PreparedDisplayFrame {
        let structureChanged = consumeFrameStructureChange()
        let effectiveFullRedraw = fullRedraw || structureChanged
        if usesDirectFramePath, directRenderer != nil {
            return .direct(
                makeDirectFrame(fullRedraw: effectiveFullRedraw, damage: damage))
        }
        guard legacyRenderer != nil else { return .unavailable }

        let snapshotText = text
        let frameDamage = effectiveFullRedraw ? [] : damage
        let frameLines = builder.splitLines(snapshotText)
        let currentFoldMap = foldMap
        let visibleRows = builder.visibleLineRange(
            scrollOffsetY: scrollOffset.y, viewportHeight: bounds.height,
            lineCount: currentFoldMap.displayRowCount, metrics: fontMetrics)
        let firstVisibleRow = visibleRows.lowerBound
        let lastVisibleRow = max(firstVisibleRow, visibleRows.upperBound - 1)
        let firstLogicalLine = currentFoldMap.logicalLine(forDisplayRow: firstVisibleRow)
            ?? firstVisibleRow
        let lastLogicalLine = currentFoldMap.logicalLine(forDisplayRow: lastVisibleRow)
            ?? firstLogicalLine
        let visibleLogicalRowCount = max(
            1, min(frameLines.count - 1, lastLogicalLine) - firstLogicalLine + 1)
        let spans = highlightSpans(
            forText: snapshotText,
            firstLine: firstLogicalLine, rowCount: visibleLogicalRowCount,
            lines: frameLines)
        let frame = builder.build(
            text: snapshotText,
            viewportSize: bounds.size,
            scrollOffset: scrollOffset,
            caretCharIndex: caretCharIndex,
            selection: columnSelectionRanges == nil ? selectedRange : nil,
            additionalSelectionRanges: (columnSelectionRanges ?? vimAdditionalSelectionRanges ?? []) + findHighlightRanges + (vimYankFlashRanges ?? []),
            font: ctFont,
            metrics: fontMetrics,
            theme: theme,
            caretShape: vimCaretShape,
            // Vim mode tint (issue #45): the caret takes the
            // current mode's palette colour while Vim is on.
            caretColor: vimEnabled
                ? theme.vimPalette.color(for: vimCurrentMode) : nil,
            damage: frameDamage,
            highlightSpans: spans,
            problemUnderlines: problemUnderlines,
            breakpointLines: breakpointLines,
            easymotionLabels: vimEasymotionLabels ?? [],
            precomputedLines: frameLines,
            foldMap: currentFoldMap)
        let encode = legacyFrameEncoderForTesting
            ?? { try DisplayListCodec.encode($0) }
        guard let blob = try? encode(frame) else { return .unavailable }
        legacyFrameEncodes += 1
        return .legacy(blob)
    }

    /// Highlight spans for one window of `text` (issue #39,
    /// wave-2C S4): the designator is `highlightFilename` (the
    /// document path regardless of absoluteness) falling back to
    /// `vimFilename`, so relative/sample-path documents colour
    /// while Vim `%` keeps its absolute-path rule. Internal so
    /// unit tests can pin the wiring without a display link.
    func highlightSpans(
        forText text: String, firstLine: Int, rowCount: Int,
        lines: [EditorFrameBuilder.TextLine]? = nil
    ) -> [SyntaxHighlightSpan] {
        syntaxHighlighter.spans(
            text: text, filename: highlightFilename ?? vimFilename,
            firstLine: firstLine, rowCount: rowCount,
            theme: theme, lines: lines)
    }

    /// Document-backed visible-window syntax spans for the live direct path
    /// (U2): the highlighter reads the attached document's current buffer,
    /// caches bytes/tree per buffer identity, and queries only the visible
    /// line window. Legacy path tests keep using `highlightSpans(forText:...)`.
    func highlightSpans(
        in document: NativeEditorDocument, firstLine: Int, rowCount: Int
    ) -> [SyntaxHighlightSpan] {
        syntaxHighlighter.spans(
            in: document, filename: highlightFilename ?? vimFilename,
            firstLine: firstLine, rowCount: rowCount, theme: theme)
    }

    func requestRedraw(_ request: RedrawRequest) {
        switch request {
        case .full:
            fullRedrawPending = true
            needsFrame = true
        case .damage(let rects):
            if !fullRedrawPending {
                pendingDamage.append(contentsOf: rects)
            }
            needsFrame = true
        }
    }

    // MARK: - Scrolling & content size

    /// Fold-aware display map for the current document, derived from
    /// the document's single Editor fold state and cached by
    /// (buffer identity, fold version, logical line count).
    var foldMap: FoldDisplayMap {
        guard let document, let bufferKey = documentBufferKey() else {
            return FoldDisplayMap(logicalLineCount: 1)
        }
        let lineCount = currentLineCount()
        let key = FoldMapCacheKey(
            buffer: bufferKey,
            foldVersion: document.foldVersion,
            logicalLineCount: lineCount)
        if let cachedFoldMapKey, cachedFoldMapKey == key, let cachedFoldMap {
            return cachedFoldMap
        }
        let map = Self.buildFoldMap(
            document: document, logicalLineCount: lineCount)
        cachedFoldMap = map
        cachedFoldMapKey = key
        return map
    }

    private static func buildFoldMap(
        document: NativeEditorDocument, logicalLineCount: Int
    ) -> FoldDisplayMap {
        guard !document.foldRanges.isEmpty else {
            return FoldDisplayMap(logicalLineCount: logicalLineCount)
        }
        let width: Float = 100_000
        let displayCount = document.displayRowCount(widthPoints: width)
        guard displayCount > 0, displayCount != logicalLineCount else {
            return FoldDisplayMap(logicalLineCount: logicalLineCount)
        }
        var logicalLines: [Int] = []
        logicalLines.reserveCapacity(displayCount)
        for row in 0..<displayCount {
            guard let line = document.logicalLineForDisplayRow(
                row, widthPoints: width),
                line >= 0, line < logicalLineCount
            else {
                return FoldDisplayMap(logicalLineCount: logicalLineCount)
            }
            if let last = logicalLines.last, line <= last {
                return FoldDisplayMap(logicalLineCount: logicalLineCount)
            }
            logicalLines.append(line)
        }
        return FoldDisplayMap(
            logicalLines: logicalLines, logicalLineCount: logicalLineCount)
    }

    /// Installs the current text's syntax folds into the document's
    /// single Editor fold authority. Parsing runs once per committed
    /// buffer identity (and when the language designator changes);
    /// fold actions/selection updates never reparse, active IME
    /// composition is never interrupted (synced once on commit/cancel),
    /// and the display-link tick is a no-op while the buffer identity is
    /// unchanged. Syntax fold installs do not emit a separate document
    /// Change, so one edit produces one coalesced host change carrying
    /// the final fold version via `currentChange()`. Returns true when
    /// the resulting display mapping changed.
    @discardableResult
    func syncFoldsForCurrentText() -> Bool {
        guard let document, !isSyncingFoldRanges,
              !document.isComposingMarkedText,
              let bufferKey = documentBufferKey()
        else { return false }
        let filename = highlightFilename ?? vimFilename
        guard installedFoldBufferKey != bufferKey || installedFoldFilename != filename else {
            return false
        }
        let oldMap = foldMap
        let previousFoldVersion = document.foldVersion
        isSyncingFoldRanges = true
        defer { isSyncingFoldRanges = false }
        if installedFoldFilename != filename {
            installFoldLanguage(filename: filename)
            installedFoldFilename = filename
        }
        let snapshot = text
        if snapshot.utf8.count > SyntaxHighlighter.maximumHighlightBytes {
            _ = document.installSyntaxFoldRangesForView([])
        } else if let foldParser, let foldFolder {
            let bytes = Array(snapshot.utf8)
            let ranges: [FoldRange] = (try? foldParser.parse(bytes))
                .map { foldFolder.foldRanges($0, bytes) } ?? []
            _ = document.installSyntaxFoldRangesForView(ranges)
        } else {
            _ = document.installSyntaxFoldRangesForView([])
        }
        installedFoldBufferKey = bufferKey
        let foldStateChanged = document.foldVersion != previousFoldVersion
        cachedFoldMap = nil
        cachedFoldMapKey = nil
        // foldMap query clears the content cache when the map changes.
        let newMap = foldMap
        guard foldStateChanged || newMap != oldMap else { return false }
        requestRedraw(.full)
        return true
    }

    private func installFoldLanguage(filename: String?) {
        foldParser = nil
        foldFolder = nil
        guard let language = Self.foldLanguage(for: filename),
              let definition = Self.foldRegistry.get(language)
        else { return }
        foldParser = try? definition.parser()
        foldFolder = try? definition.folder()
    }

    private static let foldRegistry = LanguageRegistry.builtin()

    private static func foldLanguage(for filename: String?) -> Language? {
        guard let raw = filename, !raw.isEmpty else { return nil }
        if let language = Language.fromPath(raw) { return language }
        let ext = (raw as NSString).pathExtension
        if !ext.isEmpty, let language = Language.fromExtension(ext) { return language }
        if raw.hasPrefix("."), let language = Language.fromExtension(String(raw.dropFirst())) {
            return language
        }
        if let language = Language.fromExtension(raw) { return language }
        let lowered = raw.lowercased()
        for language in Language.all where language.name.lowercased() == lowered {
            return language
        }
        return nil
    }

    private func currentContentSize() -> CGSize {
        geometry.contentSize()
    }

    /// Logical line count of the current document text (highlight
    /// window computation, issue #39), cached by buffer identity.
    /// Internal (not private) since the Pointer extension's
    /// gutter-aware hit-testing shares the cache (issue #45).
    func currentLineCount() -> Int {
        max(1, document?.editor.logicalLineCount ?? 1)
    }

    func clampScrollOffset() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let content = currentContentSize()
        let maxX = (document?.editor.config.wrapEnabled ?? false)
            ? 0 : max(0, content.width - bounds.width)
        let maxY = max(0, content.height - bounds.height)
        scrollOffset = CGPoint(x: min(max(scrollOffset.x, 0), maxX),
                               y: min(max(scrollOffset.y, 0), maxY))
        refreshCompletionPopup()
    }

    @objc private func handleScrollPan(_ gesture: UIPanGestureRecognizer) {
        // A two-finger font pinch owns the touches (issue #45):
        // the pan recognizer still fires (simultaneous recognition
        // is on for the productivity gestures), but scrolling
        // under a pinch would fight the resize.
        if isFontPinching {
            gesture.setTranslation(.zero, in: self)
            return
        }
        if gesture.state == .ended || gesture.state == .cancelled {
            // Flick left momentum behind (issue #7): the display
            // link advances it at up to 120 Hz until it settles.
            let velocity = gesture.velocity(in: self)
            beginMomentum(velocity: CGPoint(x: -velocity.x, y: -velocity.y))
            return
        }
        cancelMomentum()
        let translation = gesture.translation(in: self)
        scrollOffset = CGPoint(x: scrollOffset.x - translation.x,
                               y: scrollOffset.y - translation.y)
        clampScrollOffset()
        gesture.setTranslation(.zero, in: self)
        refreshTouchOverlays()
        requestRedraw(.full)
    }

    // MARK: - Touch: tap-to-place, drag-to-select, loupe

    /// Touches currently down (issue #6: internal so the touch
    /// extension can drive the press state machine).
    var touchSequence: [UITouch: Void] = [:]
    // Pointer-drag and momentum state (issue #7), written by the
    // Pointer extension in Editor/Pointer/.
    var columnDragAnchorLine = 0
    var columnDragAnchorColumn = 0
    var isColumnPointerDrag = false
    var pointerDragAnchorCharIndex: Int?
    var momentumScroller = MomentumScroller()
    /// In-flight smooth scroll (issue #32); see
    /// `Editor/SmoothScroll.swift`. Cancelled wherever momentum
    /// is cancelled, so a grab always wins over an animation.
    var smoothScrollAnimation: SmoothScrollAnimation?
    var momentumLastTimestamp: TimeInterval = 0

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if touches.first?.type == .indirectPointer {
            for touch in touches { touchSequence[touch] = () }
            becomeFirstResponder()
            if touchSequence.count == 1, let touch = touches.first {
                handlePointerTouchBegan(touch, modifiers: event?.modifierFlags ?? [])
            }
            return
        }
        handleTouchBegan(touches)
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let touch = touches.first, touch.type == .indirectPointer {
            handlePointerTouchMoved(to: touch.location(in: self))
            return
        }
        handleTouchMoved(touches)
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if touches.contains(where: { $0.type == .indirectPointer }) {
            for touch in touches { touchSequence.removeValue(forKey: touch) }
            handlePointerTouchEnded()
            return
        }
        handleTouchEnded(touches)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        if touches.contains(where: { $0.type == .indirectPointer }) {
            for touch in touches { touchSequence.removeValue(forKey: touch) }
            handlePointerTouchEnded()
            return
        }
        handleTouchCancelled(touches)
    }

    /// Issue #16 (additive): Esc-family hardware presses (Esc key,
    /// Caps Lock remapped to Esc, Ctrl-[) reach the Vim engine.
    /// All other presses keep the default handling.
    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if let press = presses.first, handleVimPress(press) {
            return
        }
        super.pressesBegan(presses, with: event)
    }

    func charIndex(forPoint point: CGPoint) -> Int {
        TouchSelectionPlanner.charIndex(
            forPoint: point, geometry: geometry, scrollOffset: scrollOffset)
    }

    /// Logical line under a tap in the fixed gutter strip (issue #194),
    /// or nil for taps outside the gutter / vertical document bounds.
    /// Shares the gutter geometry used by `foldToggleTarget` and the
    /// frame builder's breakpoint/problem gutter markers.
    func gutterLine(forPoint point: CGPoint) -> Int? {
        guard onGutterTap != nil else { return nil }
        let geometry = self.geometry
        guard geometry.lineHeight > 0 else { return nil }
        let rawRow = (point.y + scrollOffset.y - geometry.contentInsetTop)
            / geometry.lineHeight
        guard rawRow.isFinite, rawRow >= 0,
              rawRow < Double(geometry.displayRowCount)
        else { return nil }
        let leftInset = geometry.textLeftInset
        let gutterW = leftInset - geometry.contentInsetLeft
        guard gutterW > 0, point.x >= 0, point.x < gutterW else { return nil }
        let displayRow = Int(floor(rawRow))
        return geometry.logicalLine(forDisplayRow: displayRow)
    }

    /// Logical header line of a closed fold when `point` lands on its
    /// gutter indicator or placeholder suffix (issue #741 shell slice S).
    /// Nil everywhere else, so ordinary taps still place the caret.
    func foldToggleTarget(forPoint point: CGPoint) -> Int? {
        let map = foldMap
        let geometry = self.geometry
        guard map.hasFolds, geometry.lineHeight > 0, geometry.charAdvance > 0 else {
            return nil
        }
        // Top/bottom insets and points outside the document's rows must
        // not clamp into row 0 (a gutter tap in the top inset places the
        // caret instead of toggling the first fold).
        let rawRow = (point.y + scrollOffset.y - geometry.contentInsetTop)
            / geometry.lineHeight
        guard rawRow.isFinite, rawRow >= 0,
              rawRow < Double(geometry.displayRowCount)
        else { return nil }
        let displayRow = Int(floor(rawRow))
        // The engine display map is fold+wrap aware: resolve the display row
        // to its visible logical line first, then map that line through the
        // unwrapped fold-only map. Wrapped continuation rows are never fold
        // headers.
        guard let logicalLine = geometry.logicalLine(forDisplayRow: displayRow),
              let foldRowIndex = map.displayRow(forLogicalLine: logicalLine),
              let row = map.row(at: foldRowIndex), row.isClosedHeader,
              row.logicalLine == logicalLine,
              let line = geometry.line(at: row.logicalLine)
        else { return nil }
        let leftInset = geometry.textLeftInset
        let gutterW = leftInset - geometry.contentInsetLeft
        let firstHeaderRow = geometry.displayRow(forLogicalLine: row.logicalLine)
            ?? displayRow
        // Gutter indicator target: the gutter's fold cell is painted on the
        // header logical line's FIRST display row (wrapped continuation
        // rows and the placeholder suffix live on the last row).
        if gutterW > 0, point.x < gutterW {
            return displayRow == firstHeaderRow ? row.logicalLine : nil
        }
        // Placeholder suffix target (`  ... N line(s)`), painted on the
        // logical line's last display row when the header itself wraps.
        let lastHeaderRow: Int
        if geometry.isWrapEnabled,
           let headerRange = geometry.lineCharacterRange(at: row.logicalLine),
           !headerRange.isEmpty
        {
            let endRect = geometry.caretRect(
                forCharacterIndex: headerRange.upperBound, scrollOffset: .zero)
            lastHeaderRow = max(
                0, Int(floor((endRect.minY - geometry.contentInsetTop)
                    / geometry.lineHeight)))
        } else {
            lastHeaderRow = firstHeaderRow
        }
        guard displayRow == lastHeaderRow else { return nil }
        let suffixStartX = leftInset
            + CGFloat(geometry.displayColumnCount(of: line.text)) * geometry.charAdvance
            - scrollOffset.x
        let suffixWidth = CGFloat(row.placeholderText.count) * geometry.charAdvance
        if point.x >= suffixStartX, point.x <= suffixStartX + suffixWidth {
            return row.logicalLine
        }
        return nil
    }

    /// Applies a fold action to the core authority, keeps the view
    /// anchored on its top logical line across the mapping change
    /// (core's `anchored_first_row` rule), preserves the no-hidden-
    /// cursor invariant, and repaints.
    @discardableResult
    func applyFoldActionInView(_ action: String, line: Int, count: Int? = nil) -> Bool {
        _ = syncFoldsForCurrentText()
        let oldTopRow = anchoredTopDisplayRow()
        let oldTopLogical = oldTopRow.flatMap {
            geometry.logicalLine(forDisplayRow: $0)
        }
        var changed = false
        withSuppressedHostUpdates {
            changed = performViewDocumentMutation {
                document?.applyFoldAction(action, line: line, count: count) ?? false
            }
            guard changed else { return }
            let geometry = self.geometry
            if let oldTopLogical, let oldTopRow {
                let newTopRow = geometry.displayRow(forLogicalLine: oldTopLogical)
                    ?? min(oldTopRow, max(0, geometry.displayRowCount - 1))
                scrollOffset.y += CGFloat(newTopRow - oldTopRow) * geometry.lineHeight
            }
            geometryAdapter.invalidateContentSizeCache()
            clampScrollOffset()
            snapCaretIfHidden()
            requestRedraw(.full)
            updateAccessibility()
            refreshTouchOverlays()
        }
        guard changed else { return false }
        emitHostDocumentChange()
        return true
    }

    /// Performs a tap on a closed fold's gutter indicator/placeholder:
    /// toggles that core fold open.
    @discardableResult
    func toggleFoldAtTap(headerLine: Int) -> Bool {
        applyFoldActionInView("toggle", line: headerLine)
    }

    /// Reveals closed folds covering `line` (core `zv` /
    /// `reveal_line`, which encloses the fold's header line too)
    /// before a programmatic jump/find/reveal lands on it. Returns
    /// true when the mapping changed.
    @discardableResult
    func revealFoldForLine(_ line: Int) -> Bool {
        let oldMap = foldMap
        guard oldMap.hasFolds, oldMap.closedHeader(covering: line) != nil,
              performViewDocumentMutation({ document?.revealLine(line) ?? false })
        else { return false }
        geometryAdapter.invalidateContentSizeCache()
        clampScrollOffset()
        requestRedraw(.full)
        updateAccessibility()
        refreshTouchOverlays()
        emitHostDocumentChange()
        return true
    }

    private func anchoredTopDisplayRow() -> Int? {
        let geometry = self.geometry
        guard geometry.lineHeight > 0, geometry.displayRowCount > 0 else {
            return nil
        }
        let row = Int(floor(
            (scrollOffset.y - geometry.contentInsetTop) / geometry.lineHeight))
        return max(0, min(row, geometry.displayRowCount - 1))
    }

    /// Snaps a caret that somehow rests on a hidden logical line to its
    /// closed fold's header line start (core's §3.4 cursor invariant).
    /// Returns true when it moved the caret.
    @discardableResult
    func snapCaretIfHidden() -> Bool {
        let map = foldMap
        let geometry = self.geometry
        guard map.hasFolds else { return false }
        func visibleIndex(_ index: Int) -> Int? {
            let line = geometry.logicalLine(forCharacterIndex: index)
            guard map.isHidden(line),
                  let row = map.displayRow(forLogicalLine: line),
                  let header = map.logicalLine(forDisplayRow: row),
                  header >= 0, header < geometry.logicalLineCount,
                  let headerRange = geometry.lineCharacterRange(at: header)
            else { return nil }
            return headerRange.lowerBound
        }
        var target = caretCharIndex
        var changed = false
        if let snapped = visibleIndex(target), snapped != target {
            target = snapped
            changed = true
        }
        var snappedAnchor = selectionAnchor
        if let anchor = selectionAnchor, let snapped = visibleIndex(anchor), snapped != anchor {
            snappedAnchor = snapped
            changed = true
        }
        guard changed else { return false }
        let targetIndex = max(0, min(target, text.count))
        let clampedAnchor = snappedAnchor.map { max(0, min($0, text.count)) }
        setCaret(targetIndex, anchor: clampedAnchor)
        columnSelectionRanges = nil
        clampScrollOffset()
        requestRedraw(.full)
        refreshTouchOverlays()
        return true
    }

    // MARK: - Caret / selection mutation

    /// Caret rectangle in this view's bounds, for host overlays such as
    /// the remote LSP hover card. Nil when the caret is scrolled out of
    /// view or layout has no line metrics yet.
    public func caretRectInBounds() -> CGRect? {
        let geometry = self.geometry
        guard geometry.lineHeight > 0 else { return nil }
        let rect = geometry.caretRect(
            forCharacterIndex: caretCharIndex, scrollOffset: scrollOffset)
        return rect.intersection(bounds).isNull ? nil : rect
    }

    /// The selected character range (collapsed at the caret when there
    /// is no anchor).
    public var selectedRange: Range<Int> {
        guard let anchor = selectionAnchor else { return caretCharIndex..<caretCharIndex }
        return min(anchor, caretCharIndex)..<max(anchor, caretCharIndex)
    }

    /// Captures engine damage state and viewport mapping for the next
    /// frame geometry (same font/width/gutter/scroll inputs as
    /// `LiveEditorFrameSource`). Returns nil when the viewport is empty.
    private func engineDamageSnapshot(
        for document: NativeEditorDocument
    ) -> EngineDamageSnapshot? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let width = Float(bounds.width)
        let height = Float(bounds.height)
        let configuration = EditorGeometrySupport.configuration(theme: theme)
        EditorGeometrySupport.synchronize(
            editor: document.editor, font: ctFont,
            viewportWidth: width, configuration: configuration)
        let options = EditorGeometrySupport.layoutOptions(for: configuration)
        let rows = document.editor.visibleDisplayRows(
            scrollOffsetY: Float(scrollOffset.y),
            viewportHeight: height,
            widthPoints: width,
            options: options)
        let viewport = Viewport(
            firstRow: rows.lowerBound, rowCount: rows.count,
            widthPoints: width)
        let frameOptions = EditorFrameOptions(
            showGutter: theme.showLineNumbers,
            gutterStyle: .padded(),
            contentInsetTop: Float(EditorGeometrySupport.defaultContentInsetTop),
            contentInsetLeft: Float(EditorGeometrySupport.defaultContentInsetLeft))
        let state = document.editor.frameDamageState(
            for: viewport,
            theme: LiveEditorFrameSource.frameTheme(theme),
            options: frameOptions)
        let lineHeight = document.editor.activeLayoutContext.lineHeight
        let offsetY = Float(EditorGeometrySupport.defaultContentInsetTop)
            + Float(rows.lowerBound) * lineHeight
            - Float(scrollOffset.y)
        return EngineDamageSnapshot(state: state, offsetY: offsetY, width: width)
    }

    /// Turns engine row-local damage into viewport-space redraw requests.
    /// Engine `.fullRedraw`/`.none`/empty bands request a full repaint so a
    /// committed edit can never leave stale pixels.
    private func requestEngineDamage(
        old: EngineDamageSnapshot?, new: EngineDamageSnapshot?
    ) {
        guard let old, let new else {
            requestRedraw(.full)
            return
        }
        let damage = EditorFrameDamageCalculator.compute(
            old: old.state, new: new.state, viewportWidth: new.width)
        switch damage {
        case .fullRedraw, .none:
            requestRedraw(.full)
        case .rects(let rects):
            guard !rects.isEmpty else {
                requestRedraw(.full)
                return
            }
            let offsetY = new.offsetY
            requestRedraw(.damage(rects.map {
                DisplayListDamageRect(
                    x: $0.x, y: $0.y + offsetY, w: $0.w, h: $0.h)
            }))
        }
    }

    private func caretDamageRect() -> DisplayListDamageRect {
        let geometry = self.geometry
        let rect = geometry.caretRect(
            forCharacterIndex: caretCharIndex, scrollOffset: scrollOffset)
        // Pad horizontally so the previous caret pixels are repainted.
        let padded = rect.insetBy(dx: -2, dy: 0)
        return DisplayListDamageRect(x: Float(padded.minX), y: Float(padded.minY),
                                     w: Float(padded.width), h: Float(padded.height))
    }

    /// Full-width damage for every visual row occupied by the logical line
    /// containing `charIndex`. The current-line background and the active
    /// gutter line-number colour span the whole row (and all wrapped rows
    /// of the logical line), so a caret move that changes lines must repaint
    /// both the old and new rows completely, not just the caret cell.
    func logicalLineDamageRects(forCharacterIndex charIndex: Int) -> [DisplayListDamageRect] {
        let geometry = self.geometry
        let height = geometry.lineHeight
        guard height > 0 else { return [caretDamageRect()] }
        let count = geometry.characterCount
        let clamped = max(0, min(charIndex, count))
        let line = geometry.logicalLine(forCharacterIndex: clamped)
        guard let range = geometry.lineCharacterRange(at: line) else {
            return [caretDamageRect()]
        }
        let firstRow = geometry.displayRow(forCharacterIndex: range.lowerBound)
        let lastRow = geometry.displayRow(forCharacterIndex: range.upperBound)
        let startRow = min(firstRow, lastRow)
        let rowCount = max(firstRow, lastRow) - startRow + 1
        let top = geometry.contentInsetTop
            + CGFloat(startRow) * height - scrollOffset.y
        return [DisplayListDamageRect(
            x: 0, y: Float(top), w: Float(max(0, bounds.width)),
            h: Float(CGFloat(rowCount) * height))]
    }

    /// Full-width row damage for each Character range painted with the
    /// selection colour (primary selection, Vim visual/block ranges, yank
    /// flash, column selection). Rows are deduplicated by their top edge.
    func damageRects(forCharacterRanges ranges: [Range<Int>]) -> [DisplayListDamageRect] {
        guard !ranges.isEmpty else { return [] }
        let geometry = self.geometry
        let count = geometry.characterCount
        var rects: [DisplayListDamageRect] = []
        var seenY = Set<Int>()
        func appendRow(y: CGFloat, height: CGFloat) {
            let key = Int((y * 100).rounded())
            guard seenY.insert(key).inserted else { return }
            rects.append(DisplayListDamageRect(
                x: 0, y: Float(y), w: Float(max(0, bounds.width)), h: Float(height)))
        }
        for range in ranges {
            let lower = max(0, min(min(range.lowerBound, range.upperBound), count))
            let upper = max(lower, min(max(range.lowerBound, range.upperBound), count))
            guard lower < upper else { continue }
            let rowRects = geometry.selectionRects(
                forCharacterRange: lower..<upper, scrollOffset: scrollOffset)
            if rowRects.isEmpty {
                let row = geometry.displayRow(forCharacterIndex: lower)
                let y = geometry.contentInsetTop
                    + CGFloat(row) * geometry.lineHeight - scrollOffset.y
                appendRow(y: y, height: geometry.lineHeight)
                continue
            }
            for selection in rowRects {
                appendRow(y: selection.rect.minY, height: selection.rect.height)
            }
        }
        return rects
    }

    private func selectionDamageRects() -> [DisplayListDamageRect] {
        damageRects(forCharacterRanges: [selectedRange])
    }

    /// Damage for the caret's row and the primary selection currently on
    /// screen. Captured before a Vim feed/poll mutates the shared Editor
    /// selection directly, because the post-feed `setCaret` can only see
    /// the new selection.
    func presentationDamageRectsForVimTransition() -> [DisplayListDamageRect] {
        logicalLineDamageRects(forCharacterIndex: caretCharIndex)
            + selectionDamageRects()
    }

    private func setCaret(_ index: Int, anchor: Int?, alreadyReported: Bool = false) {
        guard let document else { return }
        let oldCaretDamage = logicalLineDamageRects(forCharacterIndex: caretCharIndex)
        let oldSelectionDamage = selectionDamageRects()
        let oldOverlayDamage = damageRects(forCharacterRanges:
            (columnSelectionRanges ?? [])
                + (vimAdditionalSelectionRanges ?? [])
                + (vimYankFlashRanges ?? []))
        let hadEasymotionLabels = vimEasymotionLabels != nil
        notifyTextInputDelegateSelectionWillChange()
        let count = geometry.characterCount
        let targetIndex = max(0, min(index, count))
        let targetAnchor = anchor.map { max(0, min($0, count)) }
        let scalarHead = scalarIndex(forCharIndex: targetIndex)
        let scalarAnchor = targetAnchor.map { scalarIndex(forCharIndex: $0) } ?? scalarHead
        performViewDocumentMutation {
            _ = try? document.setSelections(SelectionSet([
                Selection(anchor: scalarAnchor, head: scalarHead)]))
        }
        // A linear caret move ends any column selection (issue #7);
        // the column-drag path re-publishes its ranges after this.
        columnSelectionRanges = nil
        // Issue #16 (additive): engine-painted ranges are likewise
        // superseded by a direct caret move; the Vim snapshot
        // applier re-publishes them after its own `setCaret`.
        vimAdditionalSelectionRanges = nil
        // Issue #51: a direct caret move also ends any yank flash
        // (the snapshot applier re-lights it after its `setCaret`
        // when the same snapshot carries a fresh yank effect).
        vimYankFlashWorkItem?.cancel()
        vimYankFlashWorkItem = nil
        vimYankFlashRanges = nil
        // Issue #54: likewise a direct caret move hides any
        // easymotion labels; the snapshot applier re-publishes
        // them after its own `setCaret` while a session pends.
        vimEasymotionLabels = nil
        let newCaretDamage = logicalLineDamageRects(forCharacterIndex: targetIndex)
        requestRedraw(.damage(
            oldCaretDamage + newCaretDamage
                + oldSelectionDamage + selectionDamageRects()
                + oldOverlayDamage))
        if hadEasymotionLabels {
            // Labels substitute glyphs, so clearing them needs a full
            // repaint rather than selection-row damage.
            requestRedraw(.full)
        }
        updateAccessibility()
        refreshTouchOverlays()
        // Issue #16 (additive): shell caret moves (taps, routed
        // arrows) sync into the engine; guarded off while applying
        // a snapshot.
        syncCursorToVimIfNeeded()
        if !alreadyReported {
            onTextChange?(text, caretCharIndex)
        }
        notifyTextInputDelegateSelectionDidChange()
        emitHostDocumentChange()
    }

    /// Applies one edit transaction through the attached document
    /// (`applyReplaceRange`), damages only the changed lines, and
    /// notifies. Undo is the document Editor's single undo tree; the
    /// view never keeps a local snapshot stack.
    func applyEdit(
        range: Range<Int>, insertion: String, groupableTyping: Bool = false,
        caretScalarOffset: Int? = nil
    ) {
        guard let document, !document.isPreviewOnly else { return }
        let oldText = text
        let oldDamage = engineDamageSnapshot(for: document)
        let oldColumnDamage = damageRects(forCharacterRanges: columnSelectionRanges ?? [])
        let lower = max(0, min(range.lowerBound, oldText.count))
        let upper = max(lower, min(range.upperBound, oldText.count))
        let scalarRange = scalarRange(forCharRange: lower..<upper)
        let insertedScalars = insertion.unicodeScalars.count
        let scalarCaret = scalarRange.lowerBound
            + max(0, min(caretScalarOffset ?? insertedScalars, insertedScalars))
        let selectionAfter = SelectionSet([
            Selection(anchor: scalarCaret, head: scalarCaret)])
        notifyTextInputDelegateTextWillChange()
        performViewDocumentMutation {
            _ = try? document.replaceRange(
                scalarRange, with: insertion,
                selectionsAfter: selectionAfter,
                groupableTyping: groupableTyping)
        }
        let newText = text
        let newCaret = caretCharIndex
        columnSelectionRanges = nil
        clampScrollOffset()

        // Damage comes from the engine's display-row calculator, so wrapped
        // and folded layouts get exact visual-row bands instead of the
        // legacy builder's full-redraw fallback.
        requestEngineDamage(
            old: oldDamage, new: engineDamageSnapshot(for: document))
        if !oldColumnDamage.isEmpty {
            // The edit cleared the column-selection overlay; repaint its
            // rows so no stale selection highlight remains outside the
            // engine's text/selection damage.
            requestRedraw(.damage(oldColumnDamage))
        }
        updateAccessibility()
        refreshTouchOverlays()
        onTextChange?(newText, newCaret)
        notifyTextInputDelegateTextDidChange()
        // Issue #16 (additive): edits that bypassed the Vim mirror
        // sync back here (documented interim single-writer adapter).
        syncTextToVimIfNeeded()
        emitHostDocumentChange()
    }

    // MARK: - Dynamic Type

    @objc private func contentSizeCategoryChanged() {
        // A persisted fixed size (issue #32) wins over Dynamic
        // Type; `preferredPointSize` nil keeps the #5 behaviour.
        if preferredPointSize == nil {
            rebuildEditorFont()
        }
    }

    /// Refreshes the single accessibility element's label/value/
    /// hint. Internal (issue #5) so the accessibility extension in
    /// `Accessibility/` can refresh it when diagnostics change
    /// without a caret/text edit.
    func updateAccessibility() {
        accessibilityLabel = "Editor"
        // Issue #5/U3: caret line/column comes from the engine layout
        // facade. Read the document's scalar caret head directly so the
        // common no-diagnostics path materializes only the caret's line
        // (no document-wide grapheme-map rebuild per keystroke).
        let geometry = self.geometry
        let caretLineColumn: (line: Int, column: Int)
        if let scalarHead = document?.primarySelection?.head {
            caretLineColumn = geometry.lineAndCharacterColumn(forScalarIndex: scalarHead)
        } else {
            caretLineColumn = geometry.lineAndCharacterColumn(
                forCharacterIndex: caretCharIndex)
        }
        var value = "Line \(caretLineColumn.line + 1), column \(caretLineColumn.column + 1)"
        let editorOnLine = geometry.diagnosticIndices(
            onLogicalLine: caretLineColumn.line, diagnostics: diagnostics)
        if !editorOnLine.isEmpty {
            value += ". " + EditorAccessibilityPlanner.summary(editorOnLine)
                + " on this line"
        }
        accessibilityValue = value
        // Issue #16 (additive): VoiceOver announces the Vim mode
        // with the caret position when Vim is on.
        if vimEnabled, let snapshot = vimController?.lastSnapshot, snapshot.showMode {
            accessibilityValue = (accessibilityValue ?? "")
                + ". \(snapshot.mode.indicatorText) mode."
        }
        // Issue #741 shell slice S: when the caret sits on a closed
        // fold's header, announce the hidden-line count (also the
        // observable state the UI test asserts).
        let map = foldMap
        if map.hasFolds {
            if let fold = map.closedHeader(covering: caretLineColumn.line), fold.isClosedHeader {
                accessibilityValue = (accessibilityValue ?? "")
                    + ". Fold, \(fold.hiddenLines) line\(fold.hiddenLines == 1 ? "" : "s") hidden."
            }
        }
        accessibilityHint = "Tap to place cursor. Double-tap to select word. Drag to select text. Trackpad: click, double-click a word, triple-click a line; Shift-click extends; Option-drag selects columns. Use the Diagnostics and Symbols rotors, or swipe up and down, to jump between problems and declarations."
        // Note (issue #5): the stored custom-actions array is
        // refreshed in `installAccessibilitySupport` and when
        // diagnostics/external symbols change — deliberately not
        // here, on every keystroke, where rebuilding it would
        // re-extract symbols from the text per edit. The actions
        // block (primary) always reads current state.
    }

    // MARK: - UIKeyInput

    public var hasText: Bool { !selectedRange.isEmpty || caretCharIndex > 0 }

    public func insertText(_ textToInsert: String) {
        // Issue #16 (additive): with Vim on (and no IME composition
        // active), typed text goes to the core engine instead.
        if handleVimInsertTextIfNeeded(textToInsert) { return }
        let insertion = textToInsert.replacingOccurrences(of: "\r\n", with: "\n")
        // Auto-pair decision is taken before any composition commit so a
        // character arriving mid-composition never pairs (office-appliance P1).
        let autoPair = autoPairInsertionDecision(insertion)
        // Dictation/typed text arriving mid-composition commits the
        // composition first, so the insertion never lands inside the
        // marked span (issue #4).
        commitMarkedTextIfNeeded()
        if insertTextIntoColumnSelection(insertion) { return }
        if performAutoPairDecision(autoPair) { return }
        applyEdit(
            range: selectedRange, insertion: insertion,
            groupableTyping: insertion.unicodeScalars.count == 1)
    }

    public func deleteBackward() {
        // Issue #16 (additive): Backspace is an engine key in Vim.
        if handleVimDeleteBackwardIfNeeded() { return }
        let autoPair = autoPairBackspaceDecision()
        commitMarkedTextIfNeeded()
        if deleteColumnSelection() { return }
        if performAutoPairDecision(autoPair) { return }
        let range = selectedRange
        if !range.isEmpty {
            applyEdit(range: range, insertion: "", groupableTyping: range.count == 1)
        } else if caretCharIndex > 0 {
            applyEdit(
                range: (caretCharIndex - 1)..<caretCharIndex,
                insertion: "", groupableTyping: true)
        }
    }

    // MARK: - Hardware keyboard commands

    /// The hardware-keyboard keymap is data in
    /// `EditorKeyCommands` (issue #4): one table drives both the
    /// commands registered here and their dispatch, so the hold-Cmd
    /// discoverability list cannot drift from behaviour.
    public override var keyCommands: [UIKeyCommand]? {
        var commands = EditorKeyCommands.makeUIKeyCommands(
            actionSelector: #selector(handleEditorKeyCommand(_:)))
        // Issue #16 (additive): Ctrl/Alt+letter commands exist only
        // while Vim is on, so the plain app keymap is unchanged
        // when it is off.
        if vimEnabled {
            commands.append(contentsOf: VimLetterKeyCommands.makeUIKeyCommands(
                actionSelector: #selector(handleEditorKeyCommand(_:))))
        }
        return commands
    }

    func extendAnchorIfNeeded(from sender: UIKeyCommand?) -> Int? {
        if sender?.modifierFlags.contains(.shift) == true {
            return selectionAnchor ?? caretCharIndex
        }
        return nil
    }

    @objc func moveLeft(_ sender: UIKeyCommand?) {
        let anchor = extendAnchorIfNeeded(from: sender)
        if anchor == nil, !selectedRange.isEmpty, sender?.modifierFlags.contains(.shift) != true {
            setCaret(selectedRange.lowerBound, anchor: nil)
        } else {
            setCaret(max(0, caretCharIndex - 1), anchor: anchor)
        }
    }

    @objc func moveRight(_ sender: UIKeyCommand?) {
        let anchor = extendAnchorIfNeeded(from: sender)
        if anchor == nil, !selectedRange.isEmpty, sender?.modifierFlags.contains(.shift) != true {
            setCaret(selectedRange.upperBound, anchor: nil)
        } else {
            setCaret(min(text.count, caretCharIndex + 1), anchor: anchor)
        }
    }

    @objc func moveUp(_ sender: UIKeyCommand?) {
        moveVertically(by: -1, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func moveDown(_ sender: UIKeyCommand?) {
        moveVertically(by: 1, anchor: extendAnchorIfNeeded(from: sender))
    }

    func moveVertically(by delta: Int, anchor: Int?) {
        let target = geometry.moveVertically(
            fromCharacterIndex: caretCharIndex, delta: delta)
        setCaret(target, anchor: anchor)
    }

    @objc func moveToDocumentStart(_ sender: UIKeyCommand?) {
        setCaret(0, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func moveToDocumentEnd(_ sender: UIKeyCommand?) {
        setCaret(text.count, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func moveToLineStart(_ sender: UIKeyCommand?) {
        let geometry = self.geometry
        let line = geometry.logicalLine(forCharacterIndex: caretCharIndex)
        let range = geometry.lineCharacterRange(at: line) ?? 0..<0
        setCaret(range.lowerBound, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func moveToLineEnd(_ sender: UIKeyCommand?) {
        let geometry = self.geometry
        let line = geometry.logicalLine(forCharacterIndex: caretCharIndex)
        let range = geometry.lineCharacterRange(at: line) ?? 0..<0
        setCaret(range.upperBound, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func moveWordLeft(_ sender: UIKeyCommand?) {
        var index = caretCharIndex
        let chars = Array(text)
        while index > 0, chars[index - 1].isWhitespace { index -= 1 }
        while index > 0, !chars[index - 1].isWhitespace { index -= 1 }
        setCaret(index, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func moveWordRight(_ sender: UIKeyCommand?) {
        var index = caretCharIndex
        let chars = Array(text)
        while index < chars.count, chars[index].isWhitespace { index += 1 }
        while index < chars.count, !chars[index].isWhitespace { index += 1 }
        setCaret(index, anchor: extendAnchorIfNeeded(from: sender))
    }

    @objc func deleteForward(_ sender: UIKeyCommand?) {
        if deleteColumnSelection() { return }
        let range = selectedRange
        if !range.isEmpty {
            applyEdit(range: range, insertion: "", groupableTyping: range.count == 1)
        } else if caretCharIndex < text.count {
            applyEdit(
                range: caretCharIndex..<(caretCharIndex + 1),
                insertion: "", groupableTyping: true)
        }
    }

    @objc public override func selectAll(_ sender: Any?) {
        setCaret(text.count, anchor: 0)
    }

    // MARK: - Clipboard (edit menu actions)

    @objc public override func copy(_ sender: Any?) {
        if copyColumnSelection() { return }
        let range = selectedRange
        guard range.lowerBound < range.upperBound else { return }
        UIPasteboard.general.string = String(text.prefix(range.upperBound).suffix(range.count))
    }

    @objc public override func cut(_ sender: Any?) {
        if columnSelectionRanges != nil {
            copy(sender)
            _ = deleteColumnSelection()
            return
        }
        copy(sender)
        applyEdit(range: selectedRange, insertion: "")
    }

    @objc public override func paste(_ sender: Any?) {
        if pasteIntoColumnSelection() { return }
        guard let pasted = UIPasteboard.general.string else { return }
        applyEdit(range: selectedRange, insertion: pasted)
    }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(copy(_:)): return !selectedRange.isEmpty || columnSelectionRanges != nil
        case #selector(cut(_:)): return !selectedRange.isEmpty
            || (columnSelectionRanges?.contains { !$0.isEmpty } ?? false)
        case #selector(paste(_:)): return UIPasteboard.general.hasStrings
        case #selector(selectAll(_:)): return true
        case #selector(touchUndo(_:)): return undoManager?.canUndo == true
        case #selector(touchRedo(_:)): return undoManager?.canRedo == true
        case #selector(deleteForward(_:)): return true
        default: return super.canPerformAction(action, withSender: sender)
        }
    }
}

// MARK: - UTF-16 ↔ character-index conversion

extension MetalEditorView {
    /// UTF-16 offset map for the current text, rebuilt (and
    /// signposted) only when the text version changes; UIKit asks
    /// for many position conversions per keystroke, and #3's
    /// per-call rescans made each one O(n) (issue #4).
    var utf16Map: UTF16OffsetMap {
        let key = documentBufferKey()
        if let cachedUTF16Map, let key, cachedUTF16Key == key {
            return cachedUTF16Map
        }
        let interval = signposter.beginInterval("UTF16MapBuild")
        let map = UTF16OffsetMap(text)
        signposter.endInterval("UTF16MapBuild", interval)
        cachedUTF16Map = map
        cachedUTF16Key = key
        return map
    }

    func utf16Offset(forCharIndex charIndex: Int) -> Int {
        guard document != nil else { return charIndex }
        return geometry.utf16Offset(forCharacterIndex: charIndex)
    }

    func charIndex(forUTF16Offset offset: Int) -> Int {
        guard document != nil else { return offset }
        return geometry.characterIndex(forUTF16Offset: offset)
    }

    func substring(utf16Range range: Range<Int>) -> String {
        let charRange = charRange(forUTF16Range: range)
        return substring(charRange: charRange)
    }

    func substring(charRange range: Range<Int>) -> String {
        let lower = max(0, min(range.lowerBound, text.count))
        let upper = max(lower, min(range.upperBound, text.count))
        guard lower < upper else { return "" }
        return String(text.prefix(upper).suffix(upper - lower))
    }

    func charRange(forUTF16Range range: Range<Int>) -> Range<Int> {
        guard document != nil else { return range }
        return geometry.characterRange(forUTF16Range: range)
    }

    /// Engine layout metrics (CoreText active context when available) for
    /// the `UITextInput`/touch/pointer/accessibility bridges and tests.
    /// The legacy KDL1 builder still keeps its shell `fontMetrics` field
    /// privately for the fallback path.
    var currentFontMetrics: EditorFontMetrics {
        let context = geometry.context
        return EditorFontMetrics(
            lineHeight: CGFloat(context.lineHeight),
            ascent: CGFloat(context.ascent),
            descent: CGFloat(context.descent),
            charAdvance: CGFloat(context.charAdvance),
            pointSize: CGFloat(context.fontSize))
    }

    func applyCaretSelection(index: Int, anchor: Int?) {
        setCaret(index, anchor: anchor)
    }

    func performEdit(range: Range<Int>, insertion: String) {
        applyEdit(range: range, insertion: insertion)
    }

    // MARK: - Pointer bridges (issue #7)

    /// Publishes column-selection ranges and damages the viewport.
    /// The accessibility hint gains a column-selection note on top
    /// of the caret line/column the drag already tracks. (The hint,
    /// not the value: the value is reserved for the planner's
    /// line/column string — see the `accessibilityValue` override.)
    func setColumnSelectionRanges(_ ranges: [Range<Int>]?) {
        columnSelectionRanges = ranges
        if ranges != nil {
            updateAccessibility()
            accessibilityHint = (accessibilityHint ?? "") + " Column selection active."
        }
        requestRedraw(.full)
    }

    /// Replaces every column segment with its insertion in one edit
    /// transaction (one undo step, caret after the last insertion).
    /// `ranges` must be ascending and non-overlapping — the shape
    /// `PointerSelectionPlanner.columnRanges` produces.
    func performColumnEdit(ranges: [Range<Int>], insertions: [String]) {
        guard let document, !document.isPreviewOnly else { return }
        guard !ranges.isEmpty, insertions.count == ranges.count else { return }
        // Core semantics for visual-block over folds: reveal covering
        // closed folds before materializing column segments so an edit
        // never touches hidden text.
        if foldMap.hasFolds {
            for range in ranges {
                let line = geometry.logicalLine(forCharacterIndex: range.lowerBound)
                // Only hidden lines require opening here: editing a
                // closed fold's visible header may keep it closed.
                if foldMap.isHidden(line) {
                    _ = revealFoldForLine(line)
                }
            }
        }
        let oldText = text
        let oldCount = oldText.count
        var scalarRanges: [Range<Int>] = []
        scalarRanges.reserveCapacity(ranges.count)
        var hunks: [Edit] = []
        hunks.reserveCapacity(ranges.count)
        for (range, insertion) in zip(ranges, insertions) {
            let lower = max(0, min(range.lowerBound, oldCount))
            let upper = max(lower, min(range.upperBound, oldCount))
            let scalar = scalarRange(forCharRange: lower..<upper)
            scalarRanges.append(scalar)
            hunks.append(Edit(range: scalar, text: insertion))
        }
        var delta = 0
        var newCaretScalar = 0
        for (range, insertion) in zip(scalarRanges, insertions) {
            let lower = range.lowerBound + delta
            let upper = range.upperBound + delta
            let inserted = insertion.unicodeScalars.count
            newCaretScalar = lower + inserted
            delta += inserted - (upper - lower)
        }
        let selectionAfter = SelectionSet([
            Selection(anchor: newCaretScalar, head: newCaretScalar)])
        let oldDamage = engineDamageSnapshot(for: document)
        notifyTextInputDelegateTextWillChange()
        performViewDocumentMutation {
            _ = try? document.replaceHunks(
                hunks, selectionsAfter: selectionAfter, groupableTyping: false)
        }
        let newText = text
        let newCaret = caretCharIndex
        columnSelectionRanges = nil
        clampScrollOffset()

        requestEngineDamage(
            old: oldDamage, new: engineDamageSnapshot(for: document))
        updateAccessibility()
        refreshTouchOverlays()
        onTextChange?(newText, newCaret)
        notifyTextInputDelegateTextDidChange()
        // Issue #16 (additive): column edits sync to the engine.
        syncTextToVimIfNeeded()
        emitHostDocumentChange()
    }

    /// `offset` clamped to the scrollable content bounds, without
    /// mutating the view (momentum stops an axis that clamps).
    func pointerClampedScrollOffset(_ offset: CGPoint) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return offset }
        let content = currentContentSize()
        let wrapped = document?.editor.config.wrapEnabled ?? false
        return CGPoint(
            x: wrapped ? 0 : min(max(offset.x, 0), max(0, content.width - bounds.width)),
            y: min(max(offset.y, 0), max(0, content.height - bounds.height)))
    }

    /// Applies a pointer/momentum scroll offset and redraws.
    func applyPointerScrollOffset(_ offset: CGPoint) {
        scrollOffset = pointerClampedScrollOffset(offset)
        // The completion popup is caret-anchored on screen: reposition
        // (or hide, when the caret left the viewport) on every scroll
        // mutation, not just the clamp/pan paths (review blocker,
        // office-appliance P2).
        refreshCompletionPopup()
        requestRedraw(.full)
    }

    /// Scrolls (instantly — no animation, so this is Reduce-Motion
    /// safe) until the line containing `index` is in the viewport.
    /// The bridge the accessibility rotor/action jumps use
    /// (issue #5); the caret move itself goes through
    /// `applyCaretSelection`.
    func revealCharIndexInViewport(_ index: Int) {
        let geometry = self.geometry
        guard bounds.height > 0, geometry.lineHeight > 0 else { return }
        let rect = geometry.caretRect(
            forCharacterIndex: index, scrollOffset: .zero)
        let top = rect.minY - scrollOffset.y
        let bottom = top + geometry.lineHeight
        if top < 0 {
            scrollOffset.y += top
        } else if bottom > bounds.height {
            scrollOffset.y += bottom - bounds.height
        }
        clampScrollOffset()
        refreshTouchOverlays()
        requestRedraw(.full)
    }
}

// MARK: - Edit menu

extension MetalEditorView: UIEditMenuInteractionDelegate {
    public func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        let copy = UICommand(title: "Copy", image: nil, action: #selector(copy(_:)), propertyList: nil)
        let cut = UICommand(title: "Cut", image: nil, action: #selector(cut(_:)), propertyList: nil)
        let paste = UICommand(title: "Paste", image: nil, action: #selector(paste(_:)), propertyList: nil)
        let selectAllItem = UICommand(title: "Select All", image: nil, action: #selector(selectAll(_:)), propertyList: nil)
        let undoItem = UICommand(
            title: "Undo", image: nil, action: #selector(touchUndo(_:)), propertyList: nil,
            alternates: [], attributes: undoManager?.canUndo == true ? [] : .disabled,
            state: .off)
        let redoItem = UICommand(
            title: "Redo", image: nil, action: #selector(touchRedo(_:)), propertyList: nil,
            alternates: [], attributes: undoManager?.canRedo == true ? [] : .disabled,
            state: .off)
        return UIMenu(children: [undoItem, redoItem, copy, cut, paste, selectAllItem])
    }
}
