import CoreGraphics
import CoreText
import Foundation
import KestrelEditor
import KestrelRender

/// Result of one live direct CoreText frame build (U1c2): the
/// `KestrelRender.EncodedFrame` ready for `MetalEditorRenderer`
/// (per-face glyphs enabled), the engine's withheld fallback spans (for
/// diagnostics/tests; normally empty when a fallback face identity was
/// carried), and the display/logical row window that was shaped.
struct LiveEditorFrameResult {
    var frame: EncodedFrame
    var unsupportedFallbackSpans: [FrameFallbackSpan]
    var visibleRows: Range<Int>
    var visibleLogicalLines: Range<Int>
    /// Engine frame damage policy derived from the encoded frame's damage
    /// rects: `.rects` for partial repaint regions (already translated
    /// into viewport coordinates) or `.fullRedraw` when the engine emitted
    /// an empty damage list (KDL1 full-redraw semantics). `.none` is never
    /// produced here because KDL1 cannot encode a skipped frame; hosts
    /// gate `.none` before building a frame.
    var damage: EditorFrameDamage
}

/// Bridges the live `MetalEditorView` presentation state onto the
/// additive engine frame request (`EditorFrameRequest` /
/// `EditorFrameOverlay`, CoreText per-face glyphs) without going through
/// `EditorFrameBuilder.build` or KDL1 `DisplayListCodec` encode/decode.
///
/// Coordinate contract:
/// - The view's Character-indexed overlays/caret/syntax ranges are mapped
///   through the shared `EditorGraphemeMap` (or, for standalone/tests that
///   only provide one, the `UTF16OffsetMap` + document UTF-16→scalar
///   bridge) so the engine receives scalar offsets.
/// - The engine frame is viewport-row-local (`y = insetTop + slot *
///   lineHeight` using the engine's active CoreText metrics); the adapter
///   translates it into viewport coordinates
///   (`y = contentInsetTop + displayRow * lineHeight - scrollOffset.y`),
///   replaces the full-viewport background/gutter strip with viewport-
///   sized rects, and applies the shell's horizontal scroll shift to text-
///   area primitives only (gutter numbers/indicator stay fixed). The
///   engine receives `contentWidth = viewportWidth + scrollOffset.x` so
///   clipping/shaping canvases the scrolled content without widening the
///   wrap segmentation (which stays viewport-width based).
/// - Folds, per-face CoreText glyphs, theme/overlay colours, caret
///   shape/colour, and damage come from the single `Editor` authority.
///   `LiveEditorFrameResult.damage` exposes the engine frame's explicit
///   damage policy (`.fullRedraw` for an empty damage list, `.rects` for
///   viewport-space bands) to the view/renderer redraw decisions.
///   Stage U3 moved live view geometry/accessibility/touch/pointer onto
///   the engine layout facade (`EditorGeometryAdapter`), sharing this
///   request's synchronized CoreText layout context; `EditorFrameBuilder`
///   remains only for the legacy KDL1 fallback/parity path and tests.
///
/// Wrap: attached live views keep `EditorConfig.wrapEnabled` on, and
/// `MetalEditorView`/`EditorGeometryAdapter` resolve folds and wraps
/// through the engine layout facade (fold+wrap display rows), sharing the
/// same row model as the direct frames rendered here (pinned by
/// `EditorWrapGeometryTests`). The legacy `EditorFrameBuilder`/KDL1
/// fallback path remains fold-only and assumes one display row per
/// visible logical line.
///
/// Scalar snapping: view public indices stay Character-based for shell
/// compatibility, converting at the boundary through `EditorGraphemeMap`
/// to engine scalar offsets; engine layout clusters own hit-testing/caret
/// placement snapping (flags, combining marks, emoji ZWJ, Devanagari,
/// CRLF as one line break).
struct LiveEditorFrameRequest {
    var document: NativeEditorDocument?
    var viewportSize: CGSize
    var scrollOffset: CGPoint = .zero
    var font: CTFont
    var theme: EditorFrameBuilder.Theme
    var contentInsetTop: CGFloat = 10
    var contentInsetLeft: CGFloat = 14
    /// Cached Character-index ↔ UTF-16 map fallback for standalone
    /// callers/tests that do not supply `graphemeMap`.
    var characterMap: UTF16OffsetMap = UTF16OffsetMap("")
    /// Shared Character↔scalar/UTF-16 map from `EditorGeometryAdapter`
    /// (preferred; avoids the UTF-16 intermediate and matches engine line
    /// breaks/grapheme clusters exactly).
    var graphemeMap: EditorGraphemeMap?
    /// Extra selection ranges (column/Vim/yank/find) in Character indices.
    var additionalSelectionRanges: [Range<Int>] = []
    /// False while a rectangular/column selection owns the visible selection
    /// so the live `selections.asSlice` list is not painted alongside it
    /// (carets and overlay ranges still paint).
    var showPrimarySelection: Bool = true
    /// Syntax spans in Character indices, already theme-mapped by
    /// `SyntaxHighlighter`/`SyntaxPalette`.
    var syntaxSpans: [SyntaxHighlightSpan] = []
    /// Optional provider receiving the engine-visible logical line window
    /// (fold/wrap aware). When present it supplies the syntax spans so the
    /// highlighter shapes only the rows about to be painted.
    var syntaxSpansProvider: ((Range<Int>) -> [SyntaxHighlightSpan])?
    var problemUnderlines: [RunProblemUnderline] = []
    /// 0-based logical lines carrying breakpoint dots (issue #194).
    var breakpointLines: [Int] = []
    var easymotionLabels: [EasymotionLabelOverlay] = []
    var caretShape: VimCaretShape = .bar
    var caretColor: UInt32?
    var vimMode: VimMode?
    /// `nil` means full redraw (the live view always passes an explicit
    /// `.fullRedraw` or `.rects` from its dirty-frame bookkeeping).
    var damage: EditorFrameDamage?
}

@MainActor
enum LiveEditorFrameSource {
    static func makeFrame(_ request: LiveEditorFrameRequest) -> LiveEditorFrameResult {
        let viewportWidth = max(0, Float(request.viewportSize.width))
        let viewportHeight = max(0, Float(request.viewportSize.height))
        let background = request.theme.background

        guard viewportWidth > 0, viewportHeight > 0 else {
            return LiveEditorFrameResult(
                frame: EncodedFrame(
                    damage: [],
                    primitives: [
                        .rect(x: 0, y: 0, w: viewportWidth, h: viewportHeight,
                              rgba: background),
                    ]),
                unsupportedFallbackSpans: [],
                visibleRows: 0..<0,
                visibleLogicalLines: 0..<0,
                damage: .fullRedraw)
        }

        guard let document = request.document else {
            // Detached/nil document safety: render a truthful empty
            // background instead of stale glyphs or a crash. Full redraw.
            return LiveEditorFrameResult(
                frame: EncodedFrame(
                    damage: [],
                    primitives: [
                        .rect(x: 0, y: 0, w: viewportWidth, h: viewportHeight,
                              rgba: background),
                    ]),
                unsupportedFallbackSpans: [],
                visibleRows: 0..<0,
                visibleLogicalLines: 0..<0,
                damage: .fullRedraw)
        }

        let editor = document.editor
        let insetTop = Float(request.contentInsetTop)
        let insetLeft = Float(request.contentInsetLeft)
        let layoutOptions = EditorLayoutOptions(
            contentInsetTop: insetTop,
            contentInsetLeft: insetLeft,
            gutterStyle: .padded(),
            showGutter: request.theme.showLineNumbers)
        let scrollX = request.scrollOffset.x.isFinite
            ? max(0, Float(request.scrollOffset.x)) : 0
        let expandedContentWidth = viewportWidth + scrollX
        let contentWidth = expandedContentWidth.isFinite
            ? expandedContentWidth : viewportWidth
        let frameOptions = EditorFrameOptions(
            showGutter: request.theme.showLineNumbers,
            gutterStyle: .padded(),
            contentInsetTop: insetTop,
            contentInsetLeft: insetLeft,
            showCurrentLine: true,
            showFoldBackground: true,
            showFoldPlaceholder: true,
            perFaceGlyphs: true,
            showPrimarySelection: request.showPrimarySelection,
            contentWidth: contentWidth,
            fullViewportHiddenFoldSelection: true)

        // Prime the engine's CoreText layout context before the first
        // frame (or after a font/size/viewport change) so fold/wrap-aware
        // row queries below use the exact font about to be rendered without
        // touching lastFrameInfo/fold-anchor state.
        let configuration = EditorGeometrySupport.Configuration(
            contentInsetTop: insetTop,
            contentInsetLeft: insetLeft,
            showGutter: request.theme.showLineNumbers)
        EditorGeometrySupport.synchronize(
            editor: editor, font: request.font,
            viewportWidth: viewportWidth, configuration: configuration)

        let rows = editor.visibleDisplayRows(
            scrollOffsetY: Float(request.scrollOffset.y),
            viewportHeight: viewportHeight,
            widthPoints: viewportWidth,
            options: layoutOptions)
        let logicalLines = editor.visibleLogicalLines(
            scrollOffsetY: Float(request.scrollOffset.y),
            viewportHeight: viewportHeight,
            widthPoints: viewportWidth,
            options: layoutOptions)

        let characterMap = request.characterMap
        let graphemeMap = request.graphemeMap
        func scalarIndex(_ charIndex: Int) -> Int {
            if let graphemeMap {
                return graphemeMap.scalarIndex(forCharacter: charIndex)
            }
            let utf16 = characterMap.utf16Offset(forCharIndex: charIndex)
            return document.charIndex(forUTF16Offset: utf16)
        }
        func scalarRange(_ range: Range<Int>) -> Range<Int> {
            if let graphemeMap {
                return graphemeMap.scalarRange(forCharacterRange: range)
            }
            let lower = scalarIndex(range.lowerBound)
            let upper = scalarIndex(range.upperBound)
            return min(lower, upper)..<max(lower, upper)
        }

        let syntaxSpans = request.syntaxSpansProvider?(logicalLines)
            ?? request.syntaxSpans
        let overlaySpans: [HighlightSpan] = syntaxSpans.map { span in
            HighlightSpan(range: scalarRange(span.range), rgba: span.rgba)
        }
        let overlaySelections: [Range<Int>] = request.additionalSelectionRanges.map {
            scalarRange($0)
        }
        let overlayProblems: [EditorFrameProblemUnderline] =
            request.problemUnderlines.map { underline in
                EditorFrameProblemUnderline(
                    lineIndex: underline.lineIndex,
                    columnIndex: underline.columnIndex,
                    length: underline.length,
                    severity: diagnosticSeverity(underline.severity))
            }
        let overlayEasymotion: [EditorFrameEasymotionLabel] =
            request.easymotionLabels.map { label in
                EditorFrameEasymotionLabel(
                    scalarOffset: scalarIndex(label.characterOffset),
                    label: label.label)
            }
        let overlay = EditorFrameOverlay(
            additionalSelectionRanges: overlaySelections,
            highlightSpans: overlaySpans,
            findHighlights: [],
            problemUnderlines: overlayProblems,
            breakpointLines: request.breakpointLines,
            easymotionLabels: overlayEasymotion,
            caretShape: frameCaretShape(request.caretShape),
            caretColor: request.caretColor,
            vimMode: request.vimMode.map(frameVimMode))

        let viewport = Viewport(
            firstRow: rows.lowerBound, rowCount: rows.count,
            widthPoints: viewportWidth)
        let frameRequest = EditorFrameRequest(
            viewport: viewport,
            theme: frameTheme(request.theme),
            overlay: overlay,
            options: frameOptions,
            damage: request.damage ?? .fullRedraw)
        let result = document.frameWithCoreTextResult(frameRequest, font: request.font)
        // Translation metrics come from the engine's active CoreText
        // context (ascent+descent line height, CoreText advance), never
        // the shell `EditorFontMetrics` (which includes leading and uses
        // an M/x advance). This keeps translated rows aligned with the
        // engine row pitch and the wrap/query context used above.
        let context = editor.activeLayoutContext
        let frame = translate(
            frame: result.frame,
            viewportSize: request.viewportSize,
            scrollOffset: request.scrollOffset,
            firstRow: rows.lowerBound,
            lineHeight: context.lineHeight,
            gutterWidth: context.gutterWidth,
            contentInsetLeft: insetLeft)
        let frameDamage: EditorFrameDamage =
            frame.damage.isEmpty ? .fullRedraw : .rects(frame.damage)
        return LiveEditorFrameResult(
            frame: frame,
            unsupportedFallbackSpans: result.unsupportedFallbackSpans,
            visibleRows: rows,
            visibleLogicalLines: logicalLines,
            damage: frameDamage)
    }

    // MARK: - Theme / overlay mapping

    /// Maps the shell theme onto the engine's additive frame theme. The
    /// shell's syntax spans arrive already theme-mapped, so `tokenRemap` is
    /// intentionally empty to avoid double-remapping their display colours.
    static func frameTheme(_ theme: EditorFrameBuilder.Theme) -> EditorFrameTheme {
        EditorFrameTheme(
            background: theme.background,
            foreground: theme.foreground,
            caret: theme.caret,
            selection: theme.selection,
            currentLine: theme.currentLine,
            gutterBackground: theme.gutterBackground,
            gutterForeground: theme.lineNumberForeground,
            gutterActiveForeground: theme.lineNumberActiveForeground,
            showLineNumbers: theme.showLineNumbers,
            tokenRemap: [:],
            vimPalette: EditorFrameVimPalette(
                normal: theme.vimPalette.normal,
                insert: theme.vimPalette.insert,
                visual: theme.vimPalette.visual,
                replace: theme.vimPalette.replace,
                select: theme.vimPalette.select),
            diagnosticError: theme.diagnosticError,
            diagnosticWarning: theme.diagnosticWarning,
            diagnosticNote: theme.diagnosticNote,
            foldBackground: theme.foldBackground,
            foldPlaceholder: theme.foldPlaceholder,
            foldIndicator: theme.foldIndicator,
            showFoldIndicator: true,
            findHighlight: nil,
            findCurrentHighlight: nil,
            easymotionBackground: nil)
    }

    private static func diagnosticSeverity(
        _ severity: ProblemSeverity
    ) -> EditorFrameDiagnosticSeverity {
        switch severity {
        case .error: return .error
        case .warning: return .warning
        case .note: return .note
        }
    }

    private static func frameCaretShape(
        _ shape: VimCaretShape
    ) -> EditorFrameCaretShape {
        switch shape {
        case .block: return .block
        case .bar: return .bar
        case .underline: return .underline
        case .hollowBlock: return .hollowBlock
        }
    }

    private static func frameVimMode(_ mode: VimMode) -> EditorFrameVimMode {
        switch mode {
        case .normal: return .normal
        case .insert: return .insert
        case .visual, .visualLine, .visualBlock: return .visual
        case .replace: return .replace
        case .select, .selectLine, .selectBlock: return .select
        }
    }

    // MARK: - Coordinate translation

    /// Translates the engine's row-local viewport frame into the shell's
    /// scrolled viewport coordinates. Background/gutter rects cover the
    /// whole viewport like the shell builder; every other primitive shifts
    /// vertically by the row window's scroll offset, and text-area
    /// primitives shift horizontally by `-scrollOffset.x` while the gutter
    /// strip/numbers stay fixed.
    static func translate(
        frame: EncodedFrame,
        viewportSize: CGSize,
        scrollOffset: CGPoint,
        firstRow: Int,
        lineHeight: Float,
        gutterWidth: Float,
        contentInsetLeft: Float
    ) -> EncodedFrame {
        let width = max(0, Float(viewportSize.width))
        let height = max(0, Float(viewportSize.height))
        let dy = Float(firstRow) * lineHeight - Float(scrollOffset.y)
        let dx = Float(scrollOffset.x)
        let textLeft = contentInsetLeft + gutterWidth
        var primitives = frame.primitives
        guard !primitives.isEmpty else {
            return EncodedFrame(damage: frame.damage, primitives: primitives)
        }

        // First primitive is the engine background rect: stretch it to
        // the full viewport instead of the padded row-window height.
        if case .rect(_, _, _, _, let rgba) = primitives[0] {
            primitives[0] = .rect(x: 0, y: 0, w: width, h: height, rgba: rgba)
        }
        var firstTranslated = 1
        if gutterWidth > 0, primitives.count > 1,
           case .rect(_, _, let w, _, let rgba) = primitives[1],
           abs(w - gutterWidth) < 0.001
        {
            primitives[1] = .rect(x: 0, y: 0, w: w, h: height, rgba: rgba)
            firstTranslated = 2
        }

        for index in firstTranslated..<primitives.count {
            switch primitives[index] {
            case .rect(let x, let y, let w, let h, let rgba):
                let shiftedX = x >= textLeft - 0.001 ? x - dx : x
                primitives[index] = .rect(
                    x: shiftedX, y: y + dy, w: w, h: h, rgba: rgba)
            case .caret(let x, let y, let h, let rgba):
                let shiftedX = x >= textLeft - 0.001 ? x - dx : x
                primitives[index] = .caret(
                    x: shiftedX, y: y + dy, h: h, rgba: rgba)
            case .glyphRun(let x, let y, let rgba, let glyphs):
                let shiftedX = x >= textLeft - 0.001 ? x - dx : x
                primitives[index] = .glyphRun(
                    x: shiftedX, y: y + dy, rgba: rgba, glyphs: glyphs)
            }
        }
        return EncodedFrame(damage: frame.damage, primitives: primitives)
    }
}
