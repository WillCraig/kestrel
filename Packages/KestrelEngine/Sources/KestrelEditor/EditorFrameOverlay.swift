// Additive U0-FrameOverlay engine frame request/overlay/theme API
// (architecture §4.3/§4.5/§6.1–6.2/§7; UIKit cutover plan §2.7 item 4).
//
// The existing `FrameTheme` / `frameWithTheme` / `frameWithCoreText`
// APIs and their KDL1 output stay untouched and byte-identical. This
// file adds a separate, richer request surface that maps the shell
// `EditorFrameBuilder.Theme` and `build(...)` parameters onto engine
// types:
//
// | Shell `EditorFrameBuilder.Theme` | Engine `EditorFrameTheme` |
// |---|---|
// | background / foreground / caret / selection | same names |
// | currentLine (Optional) | currentLine (nil paints no line rect) |
// | gutterBackground / lineNumberForeground | gutterBackground / gutterForeground (inactive) |
// | lineNumberActiveForeground | gutterActiveForeground |
// | showLineNumbers | showLineNumbers (gated with `EditorConfig.showGutter`) |
// | tokenRemap | tokenRemap (syntax source colour -> display colour) |
// | vimPalette | vimPalette (`EditorFrameVimPalette`) |
// | diagnosticError/Warning/Note | same names |
// | foldBackground (Optional) | foldBackground (nil falls back to currentLine then gutterBackground) |
// | foldPlaceholder / foldIndicator (0 fallback) | same fallback chains |
// | (shell always paints closed-fold gutter `+`) | showFoldIndicator |
//
// Overlay parameters map shell `build(...)` inputs:
// - `additionalSelectionRanges` (column/find/yank/incsearch/visual ranges):
//   scalar `Range<Int>` segments painted in `theme.selection`.
// - `findHighlights`: ranges with `isCurrentMatch`; matches paint with
//   `theme.resolvedFindHighlight`, current matches paint after them
//   with `theme.resolvedFindCurrentHighlight` (both fall back to
//   `theme.selection` for shell parity).
// - `problemUnderlines`: 0-based logical line, tab-expanded display
//   column, display-column length (0 still paints the gutter marker),
//   severity; gutter markers are the worst severity per line.
// - `easymotionLabels`: scalar offsets + labels. Labels are shaped with
//   the active frame source (real CGGlyph ids on the CoreText path,
//   scalar ids on the default Monospace path), never hardcoded, and
//   overwrite the target scalars one-for-one (clamped to the line).
// - `caretShape`: bar (wire caret), block (selection-colour cell under
//   glyphs), hollowBlock (1.5pt caret-colour border under glyphs), or
//   underline (2pt caret-colour rect at the cell bottom).
// - `caretColor`: explicit override; otherwise `vimMode` resolves
//   through `theme.vimPalette`; otherwise `theme.caret`. The block
//   shape keeps the shell's selection-colour fill.
// - `highlightSpans`: extra syntax spans appended after `Editor.highlights`
//   (later spans win overlaps), remapped through `theme.tokenRemap`.
//
// Coordinate contract (architecture §4.3/§6.2): all ranges/offsets are
// Unicode scalar offsets (KestrelBuffer/Editor coordinates), not Swift
// `Character` grapheme or UTF-16 offsets. `EditorFrameOptions` adds
// gutter visibility/style and content insets; default `.frame` options
// (zero insets, engine gutter) plus default theme/empty overlay and no
// explicit damage call the existing legacy builder so default output is
// byte-identical. The shell adapter maps its `Character` offsets through
// the U0 layout facade / UTF-16 bridge before constructing the overlay.
//
// Paint order follows architecture §6.1 and the shell builder's visual
// layering: background, gutter strip, current-line/fold-header rects,
// selection/find rects, easymotion cells, diagnostic gutter markers and
// squiggles, block/hollow caret (under glyphs), glyph runs, fold suffix,
// gutter numbers/fold indicator, then bar/underline caret. Glyph runs
// clip to the text width plus one advance; selection/easymotion rects
// clip to the text area; folds hide body rows and paint header suffix /
// indicator; wrap composes before rows.
//
// Highlight ordering/token remap: stored `Editor.highlights` followed by
// overlay `highlightSpans` form one append-ordered list; later entries win
// overlaps everywhere (shell `coloredRuns` semantics). `tokenRemap` is
// applied only to explicit highlight span colours, never to the theme's
// default foreground. Plain text always paints `theme.foreground`.
//
// Wrapping/display rows use the same width as the layout/hit-test facade:
// `viewportWidth - Editor.gutterWidth` (engine `.frame` gutter style based
// on `EditorConfig.showGutter`, no content insets). Shell `.padded` gutter
// and content insets affect the rendered text origin/clipping and layout
// coordinates, not wrap segmentation, so `lastFrameInfo`, display-row
// queries, caret/selection rects, and hit-testing agree for `.shell` and
// `.frame` options. Multi-cursor current-line and active-gutter colour use
// the same primary-caret rule: the first selection in `SelectionSet` order.
// Newline-only/empty-line selections paint the line-end cell; like the
// shell adapter, the cell is emitted only when the selection ends exactly
// after the full terminator (LF or CRLF) and covers no text on that row.
// Legacy `frameWithTheme`/`frameWithCoreText` keep historical CRLF
// terminator handling for byte identity; scalar-correct terminator handling
// applies to non-legacy overlay requests. The active layout context records
// the last rendered frame's actual primitive gutter/text area (shell padded
// and inset values for shell overlay requests).
//
// Known gaps / non-claims (honest remaining cutover work):
// - This is an engine seam only. The app's `MetalEditorView`/renderer and
//   `EditorFrameBuilder` wiring still need to adopt it (U1/U2), convert the
//   shell's `Character`/UTF-16 offsets to scalar offsets, and pass the full
//   app theme palettes through `EditorFrameTheme` (only the shell
//   `kestrelNight` subset and engine default are provided here; the app's
//   `draculaColorful`/`kestrelDay`/high-contrast palettes are not duplicated,
//   and `EditorFrameTheme(frameTheme:)` sets `showFoldIndicator = false` to
//   preserve legacy folded-frame byte identity, so shell fold indicators
//   need an explicitly shell-shaped theme).
// - `tokenRemap` maps source colours supplied by the caller; it does not
//   duplicate the app `SyntaxPalette.coreColorMap` identity table. Not every
//   shell theme combination is byte-pinned; legacy default output is pinned
//   and shell field mapping/tests cover the overlay contract.
// - Left/top content insets are supported; there is no right/bottom frame
//   padding option. Wrapped problem underlines anchor to the logical line's
//   first visible row (unwrapped lines match shell coordinates). Diagnostic
//   squiggles deliberately start at `textLeft` (gutter + inset) rather than
//   the shell builder's `contentInsetLeft`-only formula so they align under
//   text when the gutter is visible.
// - Easymotion labels are shaped with the active source and overwrite
//   scalars one-for-one; a label crossing a soft-wrap segment boundary is
//   clamped to its starting segment (shell had no soft wrap).
// - Damage calculation is a pure row-band helper wired into the live app
//   path (`LiveEditorFrameSource` / `MetalEditorView` / `MetalEditorRenderer`).
//   Wrapped/folded layouts damage exact visual rows through
//   `Editor.frameDamageState`'s `lineDisplayRowRanges`; scroll changes and
//   variable layouts without a display-row map intentionally fall back to a
//   full redraw. `.none` damage still encodes `damage: []` when passed to
//   `frame(_:)`, which KDL1 treats as a full redraw, so a host that wants to
//   skip rendering must check `damage == .none` before building/rendering.
// - The builder still allocates per frame; no zero-allocation or device
//   frame-budget claim is made.

import CoreText
import Foundation
import KestrelRender
import KestrelText

/// Engine-side Vim mode names for caret tinting. Matches the shell
/// `VimMode` grouping (visual modes share one colour, select modes
/// another).
public enum EditorFrameVimMode: Equatable, Sendable {
    case normal
    case insert
    case visual
    case visualLine
    case visualBlock
    case replace
    case select
    case selectLine
    case selectBlock
}

/// Vim mode indicator/caret palette (issue #45). Values match the shell
/// `VimModePalette` presets.
public struct EditorFrameVimPalette: Equatable, Sendable {
    public var normal: UInt32
    public var insert: UInt32
    public var visual: UInt32
    public var replace: UInt32
    public var select: UInt32

    public init(
        normal: UInt32, insert: UInt32, visual: UInt32, replace: UInt32, select: UInt32
    ) {
        self.normal = normal
        self.insert = insert
        self.visual = visual
        self.replace = replace
        self.select = select
    }

    public func color(for mode: EditorFrameVimMode) -> UInt32 {
        switch mode {
        case .normal: return normal
        case .insert: return insert
        case .visual, .visualLine, .visualBlock: return visual
        case .replace: return replace
        case .select, .selectLine, .selectBlock: return select
        }
    }

    public static let dracula = EditorFrameVimPalette(
        normal: 0xFF79C6FF, insert: 0x50FA7BFF, visual: 0xBD93F9FF,
        replace: 0xFF5555FF, select: 0xFFB86CFF)

    public static let kestrelDay = EditorFrameVimPalette(
        normal: 0xC2185BFF, insert: 0x116B35FF, visual: 0x6D28C9FF,
        replace: 0xC41F1FFF, select: 0xA34E00FF)

    public static let highContrast = EditorFrameVimPalette(
        normal: 0xFF8FD6FF, insert: 0x7DFFA8FF, visual: 0xD3B8FFFF,
        replace: 0xFF8080FF, select: 0xFFC47EFF)
}

/// Full engine frame theme matching the shell `EditorFrameBuilder.Theme`
/// fields. Colours are wire-packed `0xRRGGBBAA`.
public struct EditorFrameTheme: Equatable, Sendable {
    public var background: UInt32
    public var foreground: UInt32
    public var caret: UInt32
    public var selection: UInt32
    /// Current-line background; nil paints no current-line rect.
    public var currentLine: UInt32?
    /// Gutter strip background (also the fold-background fallback when
    /// non-zero and neither `foldBackground` nor `currentLine` is set).
    public var gutterBackground: UInt32
    /// Inactive gutter line-number colour.
    public var gutterForeground: UInt32
    /// Active (current-line) gutter line-number colour.
    public var gutterActiveForeground: UInt32
    /// Theme-level gutter line-number gate, combined with
    /// `EditorConfig.showGutter` and `EditorFrameOptions.showGutter`.
    public var showLineNumbers: Bool
    /// Core syntax-token colour -> display colour, applied only to
    /// explicit highlight spans (stored/overlay), never to the default
    /// `foreground` or unhighlighted text. Unknown colours pass through
    /// unchanged.
    public var tokenRemap: [UInt32: UInt32]
    public var vimPalette: EditorFrameVimPalette
    public var diagnosticError: UInt32
    public var diagnosticWarning: UInt32
    public var diagnosticNote: UInt32
    /// Closed-fold header background; nil falls back to `currentLine`
    /// then non-zero `gutterBackground`.
    public var foldBackground: UInt32?
    /// Closed-fold placeholder suffix colour; 0 falls back to
    /// non-zero `gutterForeground` then `foreground`.
    public var foldPlaceholder: UInt32
    /// Closed-fold gutter `+` indicator colour; 0 falls back to
    /// non-zero `gutterActiveForeground`, then `gutterForeground`, then
    /// `foreground`.
    public var foldIndicator: UInt32
    /// Whether closed-fold header rows paint the gutter `+` indicator.
    public var showFoldIndicator: Bool
    /// Find-match highlight colours. nil falls back to `selection`
    /// (and current-match falls back to `findHighlight`).
    public var findHighlight: UInt32?
    public var findCurrentHighlight: UInt32?
    /// Easymotion label cell colour; nil falls back to `selection`.
    public var easymotionBackground: UInt32?

    public init(
        background: UInt32,
        foreground: UInt32,
        caret: UInt32,
        selection: UInt32,
        currentLine: UInt32? = nil,
        gutterBackground: UInt32 = 0,
        gutterForeground: UInt32 = 0,
        gutterActiveForeground: UInt32 = 0,
        showLineNumbers: Bool = false,
        tokenRemap: [UInt32: UInt32] = [:],
        vimPalette: EditorFrameVimPalette = .dracula,
        diagnosticError: UInt32 = 0xFF5555FF,
        diagnosticWarning: UInt32 = 0xF1FA8CFF,
        diagnosticNote: UInt32 = 0x8BE9FDFF,
        foldBackground: UInt32? = nil,
        foldPlaceholder: UInt32 = 0,
        foldIndicator: UInt32 = 0,
        showFoldIndicator: Bool = true,
        findHighlight: UInt32? = nil,
        findCurrentHighlight: UInt32? = nil,
        easymotionBackground: UInt32? = nil
    ) {
        self.background = background
        self.foreground = foreground
        self.caret = caret
        self.selection = selection
        self.currentLine = currentLine
        self.gutterBackground = gutterBackground
        self.gutterForeground = gutterForeground
        self.gutterActiveForeground = gutterActiveForeground
        self.showLineNumbers = showLineNumbers
        self.tokenRemap = tokenRemap
        self.vimPalette = vimPalette
        self.diagnosticError = diagnosticError
        self.diagnosticWarning = diagnosticWarning
        self.diagnosticNote = diagnosticNote
        self.foldBackground = foldBackground
        self.foldPlaceholder = foldPlaceholder
        self.foldIndicator = foldIndicator
        self.showFoldIndicator = showFoldIndicator
        self.findHighlight = findHighlight
        self.findCurrentHighlight = findCurrentHighlight
        self.easymotionBackground = easymotionBackground
    }

    /// Bridges the existing engine `FrameTheme` to the richer theme while
    /// preserving its defaults and paint semantics.
    public init(frameTheme: FrameTheme) {
        self.background = frameTheme.background
        self.foreground = frameTheme.foreground
        self.caret = frameTheme.caret
        self.selection = frameTheme.selection
        self.currentLine = frameTheme.currentLine
        self.gutterBackground = frameTheme.gutterBackground
        self.gutterForeground = frameTheme.gutterForeground
        self.gutterActiveForeground = frameTheme.gutterForeground
        self.showLineNumbers = true
        self.tokenRemap = [:]
        self.vimPalette = .dracula
        self.diagnosticError = 0xFF5555FF
        self.diagnosticWarning = 0xF1FA8CFF
        self.diagnosticNote = 0x8BE9FDFF
        self.foldBackground = frameTheme.foldBackground
        self.foldPlaceholder = frameTheme.foldPlaceholder
        self.foldIndicator = 0
        self.showFoldIndicator = false
        self.findHighlight = nil
        self.findCurrentHighlight = nil
        self.easymotionBackground = nil
    }

    /// Legacy engine `FrameTheme.default` equivalent. With default
    /// options/empty overlay/no explicit damage the new request path
    /// delegates to the old builder for byte identity.
    public static let `default` = EditorFrameTheme(frameTheme: .default)

    /// Shell-style Kestrel Night / default app theme (no current line,
    /// no gutter): matches `EditorFrameBuilder.Theme.kestrelNight`.
    public static let kestrelNight = EditorFrameTheme(
        background: 0x282A36FF,
        foreground: 0xF8F8F2FF,
        caret: 0xF8F8F2FF,
        selection: 0x44475AD9)

    public var resolvedFoldBackground: UInt32? {
        foldBackground ?? currentLine ?? (gutterBackground != 0 ? gutterBackground : nil)
    }

    public var resolvedFoldPlaceholder: UInt32 {
        foldPlaceholder != 0
            ? foldPlaceholder
            : (gutterForeground != 0 ? gutterForeground : foreground)
    }

    public var resolvedFoldIndicator: UInt32 {
        foldIndicator != 0
            ? foldIndicator
            : (gutterActiveForeground != 0
                ? gutterActiveForeground
                : (gutterForeground != 0 ? gutterForeground : foreground))
    }

    public var resolvedFindHighlight: UInt32 { findHighlight ?? selection }

    public var resolvedFindCurrentHighlight: UInt32 {
        findCurrentHighlight ?? findHighlight ?? selection
    }

    public var resolvedEasymotionBackground: UInt32 {
        easymotionBackground ?? selection
    }

    /// Maps a syntax span's source colour through `tokenRemap` (identity
    /// for unknown colours).
    public func remapToken(_ rgba: UInt32) -> UInt32 {
        tokenRemap[rgba] ?? rgba
    }
}

/// Caret rendering shape. Matches shell `VimCaretShape`; the KDL1 wire
/// format is unchanged (bar is a caret primitive, the other shapes are
/// rect primitives).
public enum EditorFrameCaretShape: Equatable, Sendable {
    case bar
    case block
    case underline
    case hollowBlock
}

public enum EditorFrameDiagnosticSeverity: String, Equatable, Sendable {
    case error
    case warning
    case note
}

/// One run-problem squiggle/gutter marker in logical-line/display-column
/// coordinates (same contract as shell `RunProblemUnderline`).
public struct EditorFrameProblemUnderline: Equatable, Sendable {
    /// 0-based logical line index.
    public var lineIndex: Int
    /// 0-based tab-expanded display column.
    public var columnIndex: Int
    /// Length in display columns; 0 paints only the gutter marker.
    public var length: Int
    public var severity: EditorFrameDiagnosticSeverity

    public init(
        lineIndex: Int,
        columnIndex: Int,
        length: Int,
        severity: EditorFrameDiagnosticSeverity
    ) {
        self.lineIndex = lineIndex
        self.columnIndex = columnIndex
        self.length = length
        self.severity = severity
    }
}

/// One easymotion jump label overlay. `scalarOffset` is a Unicode scalar
/// offset into the buffer (the engine's coordinate contract). Labels shape
/// with the active frame source and overwrite scalars one-for-one; a label
/// crossing a soft-wrap segment boundary clamps to its starting segment.
public struct EditorFrameEasymotionLabel: Equatable, Sendable {
    public var scalarOffset: Int
    public var label: String

    public init(scalarOffset: Int, label: String) {
        self.scalarOffset = scalarOffset
        self.label = label
    }
}

/// One find highlight range; `isCurrentMatch` selects the current-match
/// colour and paints current matches after regular matches.
public struct EditorFrameFindHighlight: Equatable, Sendable {
    public var range: Range<Int>
    public var isCurrentMatch: Bool

    public init(range: Range<Int>, isCurrentMatch: Bool = false) {
        self.range = range
        self.isCurrentMatch = isCurrentMatch
    }
}

/// Per-frame transient overlays (all ranges/offsets are Unicode scalar
/// offsets).
public struct EditorFrameOverlay: Equatable, Sendable {
    /// Extra selection segments painted in `theme.selection` (column,
    /// find, yank flash, incsearch, visual-block ranges, ...), in order.
    public var additionalSelectionRanges: [Range<Int>]
    /// Extra syntax highlight spans appended after `Editor.highlights`;
    /// later spans win overlaps. Colours pass through `theme.tokenRemap`.
    public var highlightSpans: [HighlightSpan]
    public var findHighlights: [EditorFrameFindHighlight]
    public var problemUnderlines: [EditorFrameProblemUnderline]
    /// 0-based logical lines with a breakpoint marker (issue #194): a
    /// red gutter dot painted with the same gutter geometry as the
    /// problem gutter bars.
    public var breakpointLines: [Int]
    public var easymotionLabels: [EditorFrameEasymotionLabel]
    public var caretShape: EditorFrameCaretShape
    /// Explicit caret colour override; takes precedence over `vimMode`
    /// and `theme.caret`.
    public var caretColor: UInt32?
    /// When non-nil (and `caretColor` is nil) the caret uses
    /// `theme.vimPalette.color(for:)`.
    public var vimMode: EditorFrameVimMode?

    public init(
        additionalSelectionRanges: [Range<Int>] = [],
        highlightSpans: [HighlightSpan] = [],
        findHighlights: [EditorFrameFindHighlight] = [],
        problemUnderlines: [EditorFrameProblemUnderline] = [],
        breakpointLines: [Int] = [],
        easymotionLabels: [EditorFrameEasymotionLabel] = [],
        caretShape: EditorFrameCaretShape = .bar,
        caretColor: UInt32? = nil,
        vimMode: EditorFrameVimMode? = nil
    ) {
        self.additionalSelectionRanges = additionalSelectionRanges
        self.highlightSpans = highlightSpans
        self.findHighlights = findHighlights
        self.problemUnderlines = problemUnderlines
        self.breakpointLines = breakpointLines
        self.easymotionLabels = easymotionLabels
        self.caretShape = caretShape
        self.caretColor = caretColor
        self.vimMode = vimMode
    }

    public static let empty = EditorFrameOverlay()
}

/// Frame geometry/rendering options. Defaults preserve the existing
/// legacy engine frame geometry (`showGutter` follows
/// `EditorConfig.showGutter`, engine frame gutter `(digits + 2) *
/// advance`, zero content insets, current-line/fold decoration on).
public struct EditorFrameOptions: Equatable, Sendable {
    /// Overrides `EditorConfig.showGutter && theme.showLineNumbers` when
    /// non-nil.
    public var showGutter: Bool?
    /// Gutter width policy: engine `.frame` or shell `.padded(...)`.
    public var gutterStyle: EditorGutterStyle
    /// Top content inset in points (default 0; shell builder uses 10).
    public var contentInsetTop: Float
    /// Left content inset in points before the gutter (default 0; shell
    /// builder uses 14).
    public var contentInsetLeft: Float
    /// Gates the current-line rect even when `theme.currentLine` is set.
    public var showCurrentLine: Bool
    /// Gates closed-fold header background rects.
    public var showFoldBackground: Bool
    /// Gates the closed-fold placeholder suffix.
    public var showFoldPlaceholder: Bool
    /// Opt-in per-face CoreText glyph emission (default false/legacy).
    /// When false, fallback-face glyphs are withheld and reported in
    /// `CoreTextFrameResult.unsupportedFallbackSpans` exactly as before.
    /// When true, fallback glyphs are emitted with their real CGGlyph ids
    /// and per-glyph `EncodedGlyph.faceIdentity`; glyphs whose identity is
    /// carried are not reported as unsupported.
    public var perFaceGlyphs: Bool
    /// Suppress every live `selections.asSlice` range (default keeps
    /// them). Shell column/rectangular selection hosts set this false
    /// while publishing their column ranges through the overlay; carets
    /// and all overlay selections/find/easymotion/diagnostics still
    /// paint. This is not a per-selection multi-cursor mask: it withholds
    /// the whole live selection list.
    public var showPrimarySelection: Bool
    /// Optional content-canvas render width in points when the host
    /// horizontally scrolls (default nil = `viewport.widthPoints`).
    /// Extends glyph shaping/clipping and selection/easymotion clipping
    /// without changing wrap segmentation, which still uses the viewport
    /// width. Hosts translate content primitives by `-scrollOffset.x`
    /// after building.
    public var contentWidth: Float?
    /// When true, a selection intersecting a closed fold's hidden rows
    /// paints the header row across the full viewport width (including
    /// gutter/content inset), matching the legacy shell `EditorFrameBuilder`.
    /// Default false keeps the engine text-area clipping used by `.frame`
    /// defaults and existing parity tests.
    public var fullViewportHiddenFoldSelection: Bool

    public init(
        showGutter: Bool? = nil,
        gutterStyle: EditorGutterStyle = .frame,
        contentInsetTop: Float = 0,
        contentInsetLeft: Float = 0,
        showCurrentLine: Bool = true,
        showFoldBackground: Bool = true,
        showFoldPlaceholder: Bool = true,
        perFaceGlyphs: Bool = false,
        showPrimarySelection: Bool = true,
        contentWidth: Float? = nil,
        fullViewportHiddenFoldSelection: Bool = false
    ) {
        self.showGutter = showGutter
        self.gutterStyle = gutterStyle
        self.contentInsetTop = contentInsetTop
        self.contentInsetLeft = contentInsetLeft
        self.showCurrentLine = showCurrentLine
        self.showFoldBackground = showFoldBackground
        self.showFoldPlaceholder = showFoldPlaceholder
        self.perFaceGlyphs = perFaceGlyphs
        self.showPrimarySelection = showPrimarySelection
        self.contentWidth = contentWidth
        self.fullViewportHiddenFoldSelection =
            fullViewportHiddenFoldSelection
    }

    public static let frame = EditorFrameOptions()
    /// Shell `EditorFrameBuilder` geometry defaults.
    public static let shell = EditorFrameOptions(
        gutterStyle: .padded(), contentInsetTop: 10, contentInsetLeft: 14)
}

/// Complete additive frame request: viewport (display-row based), rich
/// theme, transient overlay, geometry options, and optional explicit
/// damage. `damage == nil` preserves the legacy full-viewport damage
/// rect; `.fullRedraw` and `.none` both encode an empty damage list (KDL1
/// `isFullRedraw`); `.rects` encodes the supplied rects after rejecting
/// non-finite/negative-size values (invalid explicit damage falls back
/// to a full redraw). Because KDL1 cannot distinguish "skip" from full
/// redraw, a host that wants to skip rendering must gate on
/// `damage == .none` before building/rendering; passing `.none` here is
/// still safe and emits a full-redraw frame.
public struct EditorFrameRequest: Equatable, Sendable {
    public var viewport: Viewport
    public var theme: EditorFrameTheme
    public var overlay: EditorFrameOverlay
    public var options: EditorFrameOptions
    public var damage: EditorFrameDamage?

    public init(
        viewport: Viewport,
        theme: EditorFrameTheme = .default,
        overlay: EditorFrameOverlay = .empty,
        options: EditorFrameOptions = .frame,
        damage: EditorFrameDamage? = nil
    ) {
        self.viewport = viewport
        self.theme = theme
        self.overlay = overlay
        self.options = options
        self.damage = damage
    }

    var isLegacyDefault: Bool {
        theme == .default && overlay == .empty && options == .frame && damage == nil
    }
}

// MARK: - Editor request methods

extension Editor {
    /// Builds a frame for the additive request API using the default
    /// Monospace shaper path. Legacy default requests delegate to
    /// `frameWithTheme` so output remains byte-identical.
    public func frame(_ request: EditorFrameRequest) -> EncodedFrame {
        if request.isLegacyDefault {
            return frameWithTheme(request.viewport, theme: .default)
        }
        // Same tab-width synchronization as `frameWithTheme` so the
        // default shaper/cache and wrap map agree.
        let tabWidth = max(1, config.tabWidth)
        if shaper.tabWidth != tabWidth {
            shaper = shaper.withTabWidth(tabWidth)
            cache.clear()
            invalidateWrapGeneration()
        }
        let source = MonospaceFrameSource(
            shaper: shaper, cache: cache, fontSize: fontSize)
        return buildOverlayFrame(request, source: source).frame
    }

    /// CoreText variant of the additive request API (real CGGlyph ids,
    /// active CTFont metrics/advances, fallback-face withholding). Labels,
    /// gutters, suffixes, and squiggles shape through this source too.
    public func frameWithCoreText(
        _ request: EditorFrameRequest,
        font: CTFont,
        fontKey: FontKey = .monospace()
    ) -> EncodedFrame {
        frameWithCoreTextResult(request, font: font, fontKey: fontKey).frame
    }

    /// Primes the active CoreText layout context (font metrics, advance,
    /// gutter/text width, and wrap map) for `font` at `widthPoints`
    /// without building a frame or touching `lastFrameInfo` / fold-anchor
    /// state. Hosts use this before the first live frame so
    /// `visibleDisplayRows` / `visibleLogicalLines` agree with the
    /// CoreText metrics about to be rendered. The subsequent frame with the
    /// same font and options records the identical context.
    ///
    /// `viewportRowCount` is intentionally 0 after priming because no
    /// frame has rendered yet; the next real frame records its sanitized
    /// row count. `options.showGutter` follows the frame-request override
    /// contract, but priming has no theme parameter: when nil it falls
    /// back to `config.showGutter` only, so shell hosts must pass their
    /// resolved `theme.showLineNumbers` explicitly to match a shell frame.
    public func primeCoreTextLayout(
        font: CTFont,
        widthPoints: Float,
        options: EditorFrameOptions = .shell
    ) {
        let shaper = ensureCoreTextShaper()
        let fontInfo = coreTextFontEntry(for: font, shaper: shaper)
        let metrics = fontInfo.fontMetrics
        let advance = fontInfo.advance
        let width = sanitizeWidth(widthPoints)
        let insetLeft = options.contentInsetLeft.isFinite
            ? max(0, options.contentInsetLeft) : 0
        let showGutter = options.showGutter ?? config.showGutter
        let gutterW = editorFrameGutterWidth(
            showGutter: showGutter,
            lineCount: buffer.lineCount,
            advance: advance,
            style: options.gutterStyle)
        let textLeft = insetLeft + gutterW
        let textWidth = max(0, width - textLeft)
        let wrapGutter = gutterWidth(charAdvance: advance)
        let wrapWidth = max(0, width - wrapGutter)
        ensureWrapMap(textWidth: wrapWidth, charAdvance: advance)
        lastFrameLayoutContextStorage = EditorLayoutContext(
            isCoreText: true,
            fontKey: .monospace(),
            fontIdentity: CoreTextMonospaceShaper.fontIdentity(for: font),
            fontSize: fontInfo.fontSize,
            charAdvance: advance,
            tabWidth: max(1, config.tabWidth),
            ascent: metrics.ascent,
            descent: metrics.descent,
            lineHeight: metrics.lineHeight,
            viewportWidth: width,
            viewportRowCount: 0,
            gutterWidth: gutterW,
            textWidth: textWidth)
        activeLayoutFontStorage = font
    }

    public func frameWithCoreTextResult(
        _ request: EditorFrameRequest,
        font: CTFont,
        fontKey: FontKey = .monospace()
    ) -> CoreTextFrameResult {
        if request.isLegacyDefault {
            return frameWithCoreTextResult(
                request.viewport, font: font, theme: .default, fontKey: fontKey)
        }
        let shaper = ensureCoreTextShaper()
        let fontInfo = coreTextFontEntry(for: font, shaper: shaper)
        let source = CoreTextFrameSource(
            shaper: shaper,
            font: font,
            fontKey: fontKey,
            fontIdentity: CoreTextMonospaceShaper.fontIdentity(for: font),
            fontSize: fontInfo.fontSize,
            charAdvance: fontInfo.advance,
            metricsValue: fontInfo.fontMetrics,
            cache: cache)
        let built = buildOverlayFrame(request, source: source)
        return CoreTextFrameResult(
            frame: built.frame, unsupportedFallbackSpans: built.fallbackSpans)
    }
}

// MARK: - Internal helpers

func editorFrameGutterWidth(
    showGutter: Bool,
    lineCount: Int,
    advance: Float,
    style: EditorGutterStyle
) -> Float {
    guard showGutter, lineCount > 0, advance.isFinite, advance > 0 else { return 0 }
    var digits = 1
    var n = lineCount
    while n >= 10 {
        digits += 1
        n /= 10
    }
    switch style {
    case .frame:
        return Float(digits + 2) * advance
    case .padded:
        return Float(digits) * advance
            + 2 * editorFrameGutterPadding(style: style, advance: advance)
    }
}

/// Horizontal gutter padding for the chosen style: engine frame uses
/// half an advance; shell padded uses the style's associated
/// `minimumPadding`/`ratio` (not hardcoded shell defaults).
func editorFrameGutterPadding(
    style: EditorGutterStyle, advance: Float
) -> Float {
    switch style {
    case .frame:
        return advance * 0.5
    case .padded(let minimumPadding, let ratio):
        let minPad = minimumPadding.isFinite ? max(0, minimumPadding) : 0
        let resolvedRatio = ratio.isFinite ? max(0, ratio) : 0.75
        return max(minPad, advance * resolvedRatio)
    }
}

private struct OverlayEasymotionPlacement {
    var rowIndex: Int
    var lineIndex: Int
    var scalarColumn: Int
    var label: String
    var x: Float
    var width: Float
}

private struct OverlayHighlightSweep {
    private struct Entry {
        var span: HighlightSpan
        var order: Int
    }

    private var candidates: [Entry]
    private var next = 0
    private var active: [Entry] = []
    private var lastOffset: Int?

    /// `spans` is in append order (stored highlights followed by overlay
    /// spans); later array entries win every overlap regardless of start or
    /// nesting, matching shell `coloredRuns` semantics.
    init(spans: [HighlightSpan], frameStart: Int, frameEnd: Int) {
        let indexed = spans.enumerated().map {
            Entry(span: $1, order: $0)
        }
        let sorted = indexed.sorted { a, b in
            if a.span.range.lowerBound != b.span.range.lowerBound {
                return a.span.range.lowerBound < b.span.range.lowerBound
            }
            return a.order < b.order
        }
        var lo = 0
        var hi = sorted.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].span.range.lowerBound < frameEnd {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        candidates = sorted[..<lo].filter {
            $0.span.range.upperBound > frameStart
        }
    }

    mutating func colorAt(_ offset: Int) -> UInt32? {
        if let last = lastOffset, offset < last {
            next = 0
            active.removeAll(keepingCapacity: true)
        }
        lastOffset = offset
        while next < candidates.count
            && candidates[next].span.range.lowerBound <= offset
        {
            active.append(candidates[next])
            next += 1
        }
        if !active.isEmpty {
            active.removeAll { offset >= $0.span.range.upperBound }
        }
        var best: Entry?
        for entry in active
        where entry.span.range.lowerBound <= offset
            && offset < entry.span.range.upperBound
        {
            if let current = best {
                if entry.order > current.order { best = entry }
            } else {
                best = entry
            }
        }
        return best?.span.rgba
    }
}

private func overlayDiagnosticRank(_ severity: EditorFrameDiagnosticSeverity) -> Int {
    switch severity {
    case .note: return 0
    case .warning: return 1
    case .error: return 2
    }
}

private func overlayDiagnosticColor(
    _ severity: EditorFrameDiagnosticSeverity, theme: EditorFrameTheme
) -> UInt32 {
    switch severity {
    case .error: return theme.diagnosticError
    case .warning: return theme.diagnosticWarning
    case .note: return theme.diagnosticNote
    }
}

private func overlayDamageRects(
    _ damage: EditorFrameDamage?,
    width: Float,
    height: Float
) -> [DamageRect] {
    guard let damage else {
        return [DamageRect(x: 0, y: 0, w: width, h: height)]
    }
    switch damage {
    case .none, .fullRedraw:
        return []
    case .rects(let rects):
        guard !rects.isEmpty else { return [] }
        var out: [DamageRect] = []
        out.reserveCapacity(rects.count)
        for rect in rects {
            guard rect.x.isFinite, rect.y.isFinite,
                  rect.w.isFinite, rect.h.isFinite,
                  rect.w >= 0, rect.h >= 0
            else { return [] }
            out.append(rect)
        }
        return out
    }
}

extension Editor {
    private func buildOverlayFrame<S: FrameLineSource>(
        _ request: EditorFrameRequest,
        source: S
    ) -> (frame: EncodedFrame, fallbackSpans: [FrameFallbackSpan]) {
        let viewport = request.viewport
        let sanitized = Viewport(
            firstRow: max(0, viewport.firstRow),
            rowCount: max(0, viewport.rowCount),
            widthPoints: sanitizeWidth(viewport.widthPoints))
        let theme = request.theme
        let overlay = request.overlay
        let options = request.options
        let metrics = source.metrics()
        let lineHeight = metrics.lineHeight
        let advance = source.charAdvance
        let width = sanitized.widthPoints
        let insetTop = options.contentInsetTop.isFinite
            ? max(0, options.contentInsetTop) : 0
        let insetLeft = options.contentInsetLeft.isFinite
            ? max(0, options.contentInsetLeft) : 0
        let showGutter =
            options.showGutter ?? (config.showGutter && theme.showLineNumbers)
        let gutterW = editorFrameGutterWidth(
            showGutter: showGutter,
            lineCount: buffer.lineCount,
            advance: advance,
            style: options.gutterStyle)
        let textLeft = insetLeft + gutterW
        let textWidth = max(0, width - textLeft)
        let contentWidth = options.contentWidth.map {
            sanitizeWidth($0)
        } ?? width
        let contentTextWidth = max(0, contentWidth - textLeft)
        let frameHeight = max(
            0, Float(sanitized.rowCount) * lineHeight + insetTop)
        // Shared wrap-width contract with the layout/hit-test facade:
        // viewport minus the engine frame-style `Editor.gutterWidth`
        // (computed from config.showGutter and the active advance), not the
        // shell padded gutter or content inset. This keeps rendered rows,
        // `lastFrameInfo`, display queries, caret/selection geometry, and
        // hit-testing on the same row mapping for `.shell` and `.frame`.
        let wrapGutter = gutterWidth(charAdvance: advance)
        let wrapWidth = max(0, width - wrapGutter)

        ensureWrapMap(textWidth: wrapWidth, charAdvance: advance)
        let prefixChars = shapePrefixChars(
            max(contentTextWidth, wrapWidth), advance)
        refreshDisplayCache()
        var rows = visibleRows(
            sanitized, source: source, prefixChars: prefixChars,
            scalarCorrectTerminators: true)
        // One primary-caret rule for current-line and active-gutter colour:
        // the first (sorted) selection's head, matching primarySelection.
        let primaryLine = primarySelection.map {
            buffer.lineOfChar(min($0.head, buffer.lenChars))
        }
        let cursorLine = primaryLine
        let info = buildFrameInfo(sanitized, rows)
        let currentFoldVersion = foldState.version
        display.lastFrameAnchorLine = info.firstLogicalLine
        display.lastFrameFoldVersion = currentFoldVersion
        display.lastFrameInfo = info
        lastFrameLayoutContextStorage = EditorLayoutContext(
            isCoreText: source.isCoreText,
            fontKey: source.fontKey,
            fontIdentity: source.fontIdentity,
            fontSize: source.pointSize,
            charAdvance: advance,
            tabWidth: max(1, config.tabWidth),
            ascent: metrics.ascent,
            descent: metrics.descent,
            lineHeight: lineHeight,
            viewportWidth: width,
            viewportRowCount: sanitized.rowCount,
            gutterWidth: gutterW,
            textWidth: textWidth)
        activeLayoutFontStorage = source.ctFont

        let easymotionPlacements = prepareEasymotion(
            overlay: overlay,
            rows: &rows,
            source: source,
            prefixChars: prefixChars,
            textLeft: textLeft)
        let caretCells = overlayCaretCells(
            rows: rows,
            textLeft: textLeft,
            insetTop: insetTop,
            lineHeight: lineHeight)
        let caretColor: UInt32 =
            overlay.caretColor
            ?? overlay.vimMode.map { theme.vimPalette.color(for: $0) }
            ?? theme.caret

        var fallbackSpans: [FrameFallbackSpan] = []
        var primitives: [EncodedPrimitive] = []
        primitives.reserveCapacity(
            8 + rows.count * 3 + overlay.additionalSelectionRanges.count * 2)
        primitives.append(
            .rect(x: 0, y: 0, w: width, h: frameHeight, rgba: theme.background))
        if gutterW > 0 {
            primitives.append(
                .rect(
                    x: 0, y: 0, w: gutterW, h: frameHeight,
                    rgba: theme.gutterBackground))
        }
        let rowContentWidth = max(0, width - gutterW)
        if options.showCurrentLine, let currentLineColor = theme.currentLine,
           let cursorLine
        {
            for (slot, row) in rows.enumerated() where row.logicalLine == cursorLine {
                primitives.append(
                    .rect(
                        x: gutterW, y: insetTop + Float(slot) * lineHeight,
                        w: rowContentWidth, h: lineHeight,
                        rgba: currentLineColor))
            }
        }
        if options.showFoldBackground, let foldColor = theme.resolvedFoldBackground {
            for (slot, row) in rows.enumerated() where row.fold != nil {
                primitives.append(
                    .rect(
                        x: gutterW, y: insetTop + Float(slot) * lineHeight,
                        w: rowContentWidth, h: lineHeight, rgba: foldColor))
            }
        }

        // MARK: Selections / find highlights
        let len = buffer.lenChars
        func appendSelection(_ range: Range<Int>, rgba: UInt32) {
            guard range.lowerBound < range.upperBound else { return }
            for (slot, row) in rows.enumerated() {
                let lineStart = row.lineStartChar
                let seg = row.charRange()
                let segGlobal =
                    (lineStart + seg.lowerBound)..<(lineStart + seg.upperBound)
                let lo = max(range.lowerBound, segGlobal.lowerBound)
                let hi = min(range.upperBound, segGlobal.upperBound)
                let coversHidden =
                    row.fold != nil && overlaySelectionCoversHidden(range: range, row: row)
                let contentEnd = lineStart + row.lineCharCount
                let terminatorLength: Int =
                    row.logicalLine + 1 < buffer.lineCount
                    ? max(0, buffer.lineStartChar(row.logicalLine + 1) - contentEnd)
                    : 0
                // Shell selectionRects paints the line-end cell only when
                // the selection ends exactly after the terminator and has
                // no text on this row (newline-only/empty-line).
                let coversTerminator =
                    terminatorLength > 0 && row.isLineEnd
                    && range.upperBound == contentEnd + terminatorLength
                    && range.lowerBound <= contentEnd
                let y = insetTop + Float(slot) * lineHeight
                if coversHidden && options.fullViewportHiddenFoldSelection,
                   width > 0
                {
                    // Legacy shell behavior: a selection intersecting a
                    // closed fold covers the whole viewport-width header
                    // row (gutter + content inset included).
                    primitives.append(
                        .rect(x: 0, y: y, w: width, h: lineHeight, rgba: rgba))
                    continue
                }
                if lo >= hi {
                    if coversHidden && contentTextWidth > 0 {
                        primitives.append(
                            .rect(
                                x: textLeft, y: y, w: contentTextWidth,
                                h: lineHeight, rgba: rgba))
                    } else if coversTerminator && contentTextWidth > 0 {
                        // Newline-only / empty-line selection paints the
                        // line-end cell like shell selectionRects.
                        let endX =
                            row.indentX()
                            + (row.laid.xForColumn(row.lineCharCount)
                                - row.segmentOriginX())
                        let vx = max(0, min(endX, contentTextWidth))
                        let cellWidth = min(
                            advance, max(0, contentTextWidth - vx))
                        if cellWidth > 0 {
                            primitives.append(
                                .rect(
                                    x: textLeft + vx, y: y, w: cellWidth,
                                    h: lineHeight, rgba: rgba))
                        }
                    }
                    continue
                }
                let x1 =
                    row.indentX()
                    + (row.laid.xForColumn(lo - lineStart) - row.segmentOriginX())
                let x2 =
                    row.indentX()
                    + (row.laid.xForColumn(hi - lineStart) - row.segmentOriginX())
                let vx1 = max(0, min(x1, contentTextWidth))
                let vx2 = coversHidden
                    ? contentTextWidth
                    : max(0, min(x2, contentTextWidth))
                if vx2 > vx1 {
                    primitives.append(
                        .rect(
                            x: textLeft + vx1, y: y, w: vx2 - vx1,
                            h: lineHeight, rgba: rgba))
                }
            }
        }
        if options.showPrimarySelection {
            for sel in selections.asSlice where sel.start < sel.end {
                appendSelection(sel.start..<sel.end, rgba: theme.selection)
            }
        }
        for rawRange in overlay.additionalSelectionRanges {
            let lo = max(0, min(rawRange.lowerBound, len))
            let hi = max(lo, min(rawRange.upperBound, len))
            if lo < hi {
                appendSelection(lo..<hi, rgba: theme.selection)
            }
        }
        for highlight in overlay.findHighlights where !highlight.isCurrentMatch {
            let lo = max(0, min(highlight.range.lowerBound, len))
            let hi = max(lo, min(highlight.range.upperBound, len))
            if lo < hi {
                appendSelection(lo..<hi, rgba: theme.resolvedFindHighlight)
            }
        }
        for highlight in overlay.findHighlights where highlight.isCurrentMatch {
            let lo = max(0, min(highlight.range.lowerBound, len))
            let hi = max(lo, min(highlight.range.upperBound, len))
            if lo < hi {
                appendSelection(lo..<hi, rgba: theme.resolvedFindCurrentHighlight)
            }
        }

        // MARK: Easymotion cells
        if contentTextWidth > 0 {
            let easymotionColor = theme.resolvedEasymotionBackground
            for placement in easymotionPlacements {
                let start = max(textLeft, placement.x)
                let end = min(
                    textLeft + contentTextWidth,
                    placement.x + placement.width)
                guard end > start else { continue }
                primitives.append(
                    .rect(
                        x: start,
                        y: insetTop + Float(placement.rowIndex) * lineHeight,
                        w: end - start,
                        h: lineHeight,
                        rgba: easymotionColor))
            }
        }

        // MARK: Diagnostic gutter markers and squiggles
        if !overlay.problemUnderlines.isEmpty {
            var worstByLine: [Int: EditorFrameDiagnosticSeverity] = [:]
            for underline in overlay.problemUnderlines {
                guard underline.lineIndex >= 0, underline.lineIndex < buffer.lineCount
                else { continue }
                if let current = worstByLine[underline.lineIndex] {
                    if overlayDiagnosticRank(underline.severity)
                        > overlayDiagnosticRank(current)
                    {
                        worstByLine[underline.lineIndex] = underline.severity
                    }
                } else {
                    worstByLine[underline.lineIndex] = underline.severity
                }
            }
            func visibleSlot(forLine line: Int) -> Int? {
                rows.firstIndex { $0.logicalLine == line }
            }
            for line in worstByLine.keys.sorted() {
                guard let slot = visibleSlot(forLine: line),
                      let severity = worstByLine[line]
                else { continue }
                let top = insetTop + Float(slot) * lineHeight
                primitives.append(
                    .rect(
                        x: 3, y: top + 3, w: 4,
                        h: max(0, lineHeight - 6),
                        rgba: overlayDiagnosticColor(severity, theme: theme)))
            }
            for underline in overlay.problemUnderlines where underline.length > 0 {
                guard underline.lineIndex >= 0, underline.lineIndex < buffer.lineCount,
                      let slot = visibleSlot(forLine: underline.lineIndex)
                else { continue }
                let baseline =
                    insetTop + Float(slot) * lineHeight + metrics.ascent
                let rgba = overlayDiagnosticColor(underline.severity, theme: theme)
                let column = max(0, underline.columnIndex)
                let length = max(0, underline.length)
                for step in 0..<length {
                    // Deliberate shell-parity fix: anchor at textLeft
                    // (contentInsetLeft + gutter) so squiggles align under
                    // the gutter-offset text; the shell builder used
                    // contentInsetLeft only.
                    let x = textLeft + Float(column + step) * advance
                    let y = baseline + 2 + (step % 2 == 0 ? 0 : 1.5)
                    primitives.append(
                        .rect(
                            x: x, y: y, w: advance + 0.5, h: 1.6,
                            rgba: rgba))
                }
            }
        }

        // MARK: Breakpoint gutter dots (issue #194)
        if !overlay.breakpointLines.isEmpty {
            func visibleSlot(forLine line: Int) -> Int? {
                rows.firstIndex { $0.logicalLine == line }
            }
            let dotSize: Float = min(max(6, lineHeight - 8), 10)
            for line in Set(overlay.breakpointLines).sorted() {
                guard line >= 0, line < buffer.lineCount,
                      let slot = visibleSlot(forLine: line) else { continue }
                let top = insetTop + Float(slot) * lineHeight
                primitives.append(
                    .rect(
                        x: 3, y: top + max(0, (lineHeight - dotSize) / 2),
                        w: dotSize, h: dotSize,
                        rgba: 0xE74C3CFF))
            }
        }

        // MARK: Pre-glyph caret shapes (block/hollow)
        switch overlay.caretShape {
        case .block:
            for cell in caretCells {
                primitives.append(
                    .rect(
                        x: cell.x, y: cell.y, w: advance, h: lineHeight,
                        rgba: theme.selection))
            }
        case .hollowBlock:
            let thickness: Float = 1.5
            for cell in caretCells {
                let x = cell.x
                let y = cell.y
                let w = advance
                let h = lineHeight
                primitives.append(
                    .rect(x: x, y: y, w: w, h: thickness, rgba: caretColor))
                primitives.append(
                    .rect(
                        x: x, y: y + h - thickness, w: w, h: thickness,
                        rgba: caretColor))
                primitives.append(
                    .rect(x: x, y: y, w: thickness, h: h, rgba: caretColor))
                primitives.append(
                    .rect(
                        x: x + w - thickness, y: y, w: thickness, h: h,
                        rgba: caretColor))
            }
        case .bar, .underline:
            break
        }

        // MARK: Glyph rows, fold suffix, gutter numbers/indicator
        let frameStart = rows.first?.lineStartChar ?? 0
        let frameEnd =
            rows.last.map { $0.lineStartChar + $0.laid.sourceCharCount } ?? 0
        var combinedSpans: [HighlightSpan] = []
        combinedSpans.reserveCapacity(
            storedHighlights.count + overlay.highlightSpans.count)
        for span in storedHighlights
        where span.range.lowerBound < span.range.upperBound {
            combinedSpans.append(span)
        }
        for span in overlay.highlightSpans
        where span.range.lowerBound < span.range.upperBound {
            combinedSpans.append(span)
        }
        var sweep = OverlayHighlightSweep(
            spans: combinedSpans, frameStart: frameStart, frameEnd: frameEnd)
        let clipX = contentTextWidth + advance
        let gutterCursorLine = primaryLine
        let cursorVisibleIndex = gutterCursorLine.map { visibleLogicalIndex($0) }
        let gutterNumberPad = editorFrameGutterPadding(
            style: options.gutterStyle, advance: advance)
        let foldSuffixColor = theme.resolvedFoldPlaceholder
        let foldIndicatorColor = theme.resolvedFoldIndicator
        let perFaceGlyphs = options.perFaceGlyphs

        for (slot, row) in rows.enumerated() {
            let y = insetTop + Float(slot) * lineHeight
            let baseline = y + metrics.ascent
            pushOverlayTextRuns(
                &primitives,
                row: row,
                sweep: &sweep,
                textLeft: textLeft,
                clipX: clipX,
                baselineY: baseline,
                fallbackSpans: &fallbackSpans,
                theme: theme,
                perFaceGlyphs: perFaceGlyphs)
            if options.showFoldPlaceholder, row.fold != nil, row.isLineEnd {
                pushOverlayFoldSuffix(
                    &primitives,
                    row: row,
                    foldSuffixColor: foldSuffixColor,
                    textLeft: textLeft,
                    textWidth: contentTextWidth,
                    clipX: clipX,
                    baselineY: baseline,
                    source: source,
                    perFaceGlyphs: perFaceGlyphs)
            }
            if gutterW > 0, row.isLineStart {
                pushOverlayGutterNumber(
                    &primitives,
                    row: row,
                    cursorVisibleIndex: cursorVisibleIndex,
                    gutterCursorLine: gutterCursorLine,
                    gutterW: gutterW,
                    pad: gutterNumberPad,
                    baselineY: baseline,
                    source: source,
                    theme: theme,
                    perFaceGlyphs: perFaceGlyphs)
                if theme.showFoldIndicator, row.fold != nil {
                    let laid = source.layout("+")
                    let glyphs = laid.glyphs.compactMap { glyph -> EncodedGlyph? in
                        frameEncodedGlyph(
                            glyph, dx: glyph.x, dy: 0,
                            perFaceGlyphs: perFaceGlyphs)
                    }
                    if !glyphs.isEmpty {
                        primitives.append(
                            .glyphRun(
                                x: 1, y: baseline, rgba: foldIndicatorColor,
                                glyphs: glyphs))
                    }
                }
            }
        }

        // MARK: Post-glyph caret shapes (bar/underline)
        switch overlay.caretShape {
        case .bar:
            for cell in caretCells {
                primitives.append(
                    .caret(
                        x: cell.x, y: cell.y, h: lineHeight, rgba: caretColor))
            }
        case .underline:
            let thickness: Float = 2
            for cell in caretCells {
                primitives.append(
                    .rect(
                        x: cell.x, y: cell.y + lineHeight - thickness,
                        w: advance, h: thickness, rgba: caretColor))
            }
        case .block, .hollowBlock:
            break
        }

        let damage = overlayDamageRects(
            request.damage, width: width, height: frameHeight)
        return (
            EncodedFrame(damage: damage, primitives: primitives),
            fallbackSpans
        )
    }

    private func prepareEasymotion<S: FrameLineSource>(
        overlay: EditorFrameOverlay,
        rows: inout [VisibleRow],
        source: S,
        prefixChars: Int,
        textLeft: Float
    ) -> [OverlayEasymotionPlacement] {
        guard !overlay.easymotionLabels.isEmpty else { return [] }
        var byLine: [Int: [(column: Int, label: String)]] = [:]
        let len = buffer.lenChars
        for label in overlay.easymotionLabels
        where !label.label.isEmpty && label.scalarOffset >= 0 && label.scalarOffset < len {
            let lineIndex = buffer.lineOfChar(label.scalarOffset)
            guard let line = self.line(at: lineIndex) else { continue }
            let column = label.scalarOffset - line.startCharIndex
            guard column >= 0, column < line.text.unicodeScalars.count else { continue }
            byLine[lineIndex, default: []].append((column: column, label: label.label))
        }
        guard !byLine.isEmpty else { return [] }
        let advance = source.charAdvance
        var placements: [OverlayEasymotionPlacement] = []
        for slot in rows.indices {
            let row = rows[slot]
            guard let entries = byLine[row.logicalLine], !entries.isEmpty else { continue }
            let seg = row.charRange()
            let relevant = entries.filter {
                $0.column >= seg.lowerBound && $0.column < seg.upperBound
            }
            guard !relevant.isEmpty else { continue }
            let raw = buffer.line(row.logicalLine)
            let stripped = stripTerminatorScalars(raw)
            let shapeText: String
            if let segment = row.segment {
                let bytes = Array(stripped.utf8)
                let b = min(segment.byteRange.upperBound, bytes.count)
                shapeText = String(decoding: bytes[0..<b], as: UTF8.self)
            } else {
                shapeText = clipToPrefix(stripped, prefixChars)
            }
            var scalars = Array(shapeText.unicodeScalars)
            guard !scalars.isEmpty else { continue }
            for entry in relevant {
                for (offset, scalar) in entry.label.unicodeScalars.enumerated() {
                    let target = entry.column + offset
                    if target >= seg.upperBound || target >= scalars.count { break }
                    scalars[target] = scalar
                }
            }
            let displayText = String(String.UnicodeScalarView(scalars))
            var updated = row
            updated.laid = source.layout(displayText)
            rows[slot] = updated
            for entry in relevant {
                let endColumn = min(
                    seg.upperBound,
                    min(scalars.count,
                        entry.column + max(1, entry.label.unicodeScalars.count)))
                let originX = updated.segmentOriginX()
                let indent = updated.indentX()
                let x1 =
                    indent + (updated.laid.xForColumn(entry.column) - originX)
                let x2 =
                    indent
                    + (updated.laid.xForColumn(max(entry.column, endColumn)) - originX)
                let cellWidth = max(advance, x2 - x1)
                placements.append(
                    OverlayEasymotionPlacement(
                        rowIndex: slot,
                        lineIndex: row.logicalLine,
                        scalarColumn: entry.column,
                        label: entry.label,
                        x: textLeft + x1,
                        width: cellWidth))
            }
        }
        return placements
    }

    private func overlaySelectionCoversHidden(
        range: Range<Int>, row: VisibleRow
    ) -> Bool {
        guard let fold = row.fold else { return false }
        let lineCount = buffer.lineCount
        let startLine = row.logicalLine + 1
        if startLine >= lineCount || fold.hiddenLines == 0 { return false }
        let endLine = min(row.logicalLine + fold.hiddenLines, lineCount - 1)
        let hiddenStart = buffer.lineStartChar(startLine)
        let hiddenEnd =
            endLine + 1 < lineCount
            ? buffer.lineStartChar(endLine + 1) : buffer.lenChars
        return range.lowerBound < hiddenEnd && range.upperBound > hiddenStart
    }

    private func overlayCaretCells(
        rows: [VisibleRow],
        textLeft: Float,
        insetTop: Float,
        lineHeight: Float
    ) -> [(x: Float, y: Float)] {
        var out: [(x: Float, y: Float)] = []
        let len = buffer.lenChars
        for sel in selections.asSlice {
            let head = min(max(0, sel.head), len)
            guard
                let row = rows.first(where: { r in
                    let start = r.lineStartChar
                    let end = start + r.lineCharCount
                    if head < start || head > end { return false }
                    let seg = r.charRange()
                    let col = head - start
                    return (col >= seg.lowerBound && col < seg.upperBound)
                        || (col == seg.upperBound && col == r.lineCharCount)
                        || (r.segment == nil && col <= r.lineCharCount)
                })
            else { continue }
            let slot = rows.firstIndex(where: { $0.row == row.row }) ?? 0
            let start = row.lineStartChar
            let seg = row.charRange()
            let colInLine = head - start
            let originX = row.laid.xForColumn(seg.lowerBound)
            let localX =
                row.indentX() + (row.laid.xForColumn(colInLine) - originX)
            out.append(
                (textLeft + localX, insetTop + Float(slot) * lineHeight))
        }
        return out
    }

    private func pushOverlayTextRuns(
        _ primitives: inout [EncodedPrimitive],
        row: VisibleRow,
        sweep: inout OverlayHighlightSweep,
        textLeft: Float,
        clipX: Float,
        baselineY: Float,
        fallbackSpans: inout [FrameFallbackSpan],
        theme: EditorFrameTheme,
        perFaceGlyphs: Bool
    ) {
        let segChars = row.charRange()
        let originX = row.segmentOriginX()
        let indent = row.indentX()
        var runs: [(rgba: UInt32, origin: Float, glyphs: [EncodedGlyph])] = []
        for glyph in row.laid.glyphs {
            let dxAbs = indent + (glyph.x - originX)
            if dxAbs >= clipX { continue }
            let ci = Int(glyph.clusterIndex)
            guard ci < row.laid.clusters.count else { continue }
            let cluster = row.laid.clusters[ci]
            if cluster.charRange.upperBound <= segChars.lowerBound
                || cluster.charRange.lowerBound >= segChars.upperBound
            {
                continue
            }
            let carriedIdentity: GlyphFaceIdentity?
            if glyph.face != .primary {
                if perFaceGlyphs, let identity = glyph.faceIdentity {
                    carriedIdentity = identity
                } else {
                    let globalRange = Range(
                        uncheckedBounds: (
                            lower: row.lineStartChar + cluster.charRange.lowerBound,
                            upper: row.lineStartChar + cluster.charRange.upperBound
                        ))
                    if var last = fallbackSpans.last, last.range == globalRange {
                        last.glyphIDs.append(glyph.glyphId)
                        fallbackSpans[fallbackSpans.count - 1] = last
                    } else {
                        fallbackSpans.append(
                            FrameFallbackSpan(
                                range: globalRange, glyphIDs: [glyph.glyphId]))
                    }
                    continue
                }
            } else {
                carriedIdentity = nil
            }
            if glyph.glyphId == 0 || glyph.glyphId == 0xFFFF { continue }
            let global = row.lineStartChar + cluster.charRange.lowerBound
            // Only explicit syntax/sweep spans remap; plain text keeps the
            // theme foreground even if tokenRemap contains foreground.
            let rgba = sweep.colorAt(global).map(theme.remapToken) ?? theme.foreground
            if var last = runs.last, last.rgba == rgba {
                last.glyphs.append(
                    EncodedGlyph(
                        glyphID: glyph.glyphId, dx: dxAbs - last.origin, dy: 0,
                        faceIdentity: carriedIdentity))
                runs[runs.count - 1] = last
            } else {
                runs.append(
                    (rgba, dxAbs, [
                        EncodedGlyph(
                            glyphID: glyph.glyphId, dx: 0, dy: 0,
                            faceIdentity: carriedIdentity)
                    ]))
            }
        }
        for run in runs where !run.glyphs.isEmpty {
            primitives.append(
                .glyphRun(
                    x: textLeft + run.origin, y: baselineY,
                    rgba: run.rgba, glyphs: run.glyphs))
        }
    }

    private func pushOverlayFoldSuffix<S: FrameLineSource>(
        _ primitives: inout [EncodedPrimitive],
        row: VisibleRow,
        foldSuffixColor: UInt32,
        textLeft: Float,
        textWidth: Float,
        clipX: Float,
        baselineY: Float,
        source: S,
        perFaceGlyphs: Bool
    ) {
        guard let fold = row.fold else { return }
        if textWidth <= 0 && clipX <= 0 { return }
        let suffix =
            "  ... \(fold.hiddenLines) line\(fold.hiddenLines == 1 ? "" : "s")"
        let laid = source.layout(suffix)
        let textEndX = row.indentX() + (row.laid.width - row.segmentOriginX())
        let glyphs = laid.glyphs.prefix { textEndX + $0.x < clipX }
            .compactMap { glyph -> EncodedGlyph? in
                frameEncodedGlyph(
                    glyph, dx: glyph.x, dy: 0,
                    perFaceGlyphs: perFaceGlyphs)
            }
        if !glyphs.isEmpty {
            primitives.append(
                .glyphRun(
                    x: textLeft + textEndX, y: baselineY,
                    rgba: foldSuffixColor, glyphs: Array(glyphs)))
        }
    }

    private func pushOverlayGutterNumber<S: FrameLineSource>(
        _ primitives: inout [EncodedPrimitive],
        row: VisibleRow,
        cursorVisibleIndex: Int?,
        gutterCursorLine: Int?,
        gutterW: Float,
        pad: Float,
        baselineY: Float,
        source: S,
        theme: EditorFrameTheme,
        perFaceGlyphs: Bool
    ) {
        let number = gutterNumberText(
            row.logicalLine, row.visibleIndex, cursorVisibleIndex)
        let laid = source.layout(number)
        let x = max(0, gutterW - pad - laid.width)
        let glyphs = laid.glyphs.compactMap { glyph -> EncodedGlyph? in
            frameEncodedGlyph(
                glyph, dx: glyph.x, dy: 0,
                perFaceGlyphs: perFaceGlyphs)
        }
        if !glyphs.isEmpty {
            let rgba =
                row.logicalLine == gutterCursorLine
                ? theme.gutterActiveForeground : theme.gutterForeground
            primitives.append(
                .glyphRun(
                    x: x, y: baselineY, rgba: rgba, glyphs: glyphs))
        }
    }
}
