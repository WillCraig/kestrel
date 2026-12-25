import CoreText
import Foundation
import UIKit

/// Vertical/layout metrics derived from the editor font. Line height is
/// ascent + descent + leading; `charAdvance` is the monospace advance of
/// `M` (falling back to `x`, then a fraction of the point size).
public struct EditorFontMetrics: Equatable {
    public var lineHeight: CGFloat
    public var ascent: CGFloat
    public var descent: CGFloat
    public var charAdvance: CGFloat
    public var pointSize: CGFloat

    public init(lineHeight: CGFloat, ascent: CGFloat, descent: CGFloat,
                charAdvance: CGFloat, pointSize: CGFloat) {
        self.lineHeight = lineHeight
        self.ascent = ascent
        self.descent = descent
        self.charAdvance = charAdvance
        self.pointSize = pointSize
    }

    /// Metrics for a CoreText font (the editor always uses a monospace
    /// font, so a single advance describes every column).
    public static func metrics(for font: CTFont) -> EditorFontMetrics {
        let size = CTFontGetSize(font)
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let leading = CTFontGetLeading(font)
        var lineHeight = ascent + descent + leading
        if lineHeight <= 0 { lineHeight = size * 1.3 }

        var advance: CGFloat = 0
        for scalar in ["M", "x"] as [String] {
            var ch = CGGlyph(0)
            let scalars = Array(scalar.utf16)
            if CTFontGetGlyphsForCharacters(font, scalars, &ch, 1), ch != 0 {
                var adv = CGSize.zero
                CTFontGetAdvancesForGlyphs(font, .horizontal, [ch], &adv, 1)
                if adv.width > 0 {
                    advance = adv.width
                    break
                }
            }
        }
        if advance <= 0 { advance = size * 0.6 }
        return EditorFontMetrics(lineHeight: lineHeight, ascent: ascent, descent: descent,
                                 charAdvance: advance, pointSize: size)
    }
}

/// Per-Vim-mode indicator/caret colours for a theme (issue #45).
/// Vivid Dracula slots by default — NORMAL pink (keyword),
/// INSERT green (function), VISUAL purple (number/selection),
/// REPLACE red (macro), SELECT orange (constant) — so the mode
/// reads at a glance in the status bar; the light and
/// high-contrast themes carry their values' counterparts.
public struct VimModePalette: Equatable {
    public var normal: UInt32
    public var insert: UInt32
    public var visual: UInt32
    public var replace: UInt32
    public var select: UInt32

    public init(normal: UInt32, insert: UInt32, visual: UInt32,
                replace: UInt32, select: UInt32) {
        self.normal = normal
        self.insert = insert
        self.visual = visual
        self.replace = replace
        self.select = select
    }

    public func color(for mode: VimMode) -> UInt32 {
        switch mode {
        case .normal: return normal
        case .insert: return insert
        case .visual, .visualLine, .visualBlock: return visual
        case .replace: return replace
        case .select, .selectLine, .selectBlock: return select
        }
    }

    /// The vivid dark palette (Dracula Colorful / classic Dracula).
    public static let dracula = VimModePalette(
        normal: 0xFF79C6FF, insert: 0x50FA7BFF, visual: 0xBD93F9FF,
        replace: 0xFF5555FF, select: 0xFFB86CFF)

    /// Kestrel Day counterparts (same hues, darkened for `#F8F8F5`).
    public static let kestrelDay = VimModePalette(
        normal: 0xC2185BFF, insert: 0x116B35FF, visual: 0x6D28C9FF,
        replace: 0xC41F1FFF, select: 0xA34E00FF)

    /// Kestrel Night High Contrast counterparts (core HC scopes).
    public static let highContrast = VimModePalette(
        normal: 0xFF8FD6FF, insert: 0x7DFFA8FF, visual: 0xD3B8FFFF,
        replace: 0xFF8080FF, select: 0xFFC47EFF)
}

/// Builds display-list frames for the Metal editor view from the
/// document text.
///
/// This is the Swift-side producer that stands in for the
/// `kestrel_frame(viewport, scale)` C ABI call described in
/// kestrel-core's ARCHITECTURE.md: the C ABI does not export a frame
/// function yet (PR #15 linked only the buffer surface), so until it
/// lands the app shell shapes the visible lines with CoreText and
/// encodes the identical KDL1 wire format. Shaping is platform glue
/// (CoreText is iOS-only); rope/edit/selection semantics stay in
/// kestrel-core. `MetalEditorView` depends only on the encoded blob,
/// so swapping in the core call later touches only the frame source.
///
/// Coordinates are points in *viewport* space (scroll offset already
/// applied), origin top-left, y down. Glyph-run `y` is the baseline;
/// per-glyph `dx`/`dy` are offsets from the run origin.
/// One easymotion jump label to paint over the buffer at
/// `characterOffset` (core #550, issue #54): the label's
/// Characters replace the glyphs starting at that offset (clamped
/// to the line), over a selection-colour cell. Produced by
/// `EasymotionLabelPlanner` from a snapshot's scalar labels.
public struct EasymotionLabelOverlay: Equatable {
    public var characterOffset: Int
    public var label: String

    public init(characterOffset: Int, label: String) {
        self.characterOffset = characterOffset
        self.label = label
    }
}

public struct EditorFrameBuilder {
    public var tabWidth: Int
    public var contentInsetTop: CGFloat
    public var contentInsetLeft: CGFloat

    /// Last-split memo (wave-2C S3): shaped frames ask for the
    /// split several times per `build` (caret, selection, content
    /// size, damage) and the display link re-renders unchanged
    /// text at 120 Hz, so re-splitting the whole document every
    /// ask was O(n) per frame for the same answer. Reference-boxed
    /// so the value-type builder can memoize across calls on one
    /// instance (`MetalEditorView.builder`); struct copies share
    /// the box, which is transparent — the cache is keyed by the
    /// exact text and `splitLines` is pure. Main-thread use only,
    /// like the rest of the builder.
    private final class LineSplitCache {
        var text: String?
        var lines: [TextLine] = []
    }

    private let lineSplitCache = LineSplitCache()

    public init(tabWidth: Int = 4, contentInsetTop: CGFloat = 10, contentInsetLeft: CGFloat = 14) {
        self.tabWidth = max(1, tabWidth)
        self.contentInsetTop = contentInsetTop
        self.contentInsetLeft = contentInsetLeft
    }

    // MARK: - Theme

    /// The editor theme currently shipped with the app shell. Colours are
    /// wire-packed `0xRRGGBBAA`. Equatable (issue #5) so tests and the
    /// contrast resolver can compare themes directly.
    public struct Theme: Equatable {
        public var background: UInt32
        public var foreground: UInt32
        public var caret: UInt32
        public var selection: UInt32
        /// Caret-line background (issue #45, core's
        /// `currentLineBackground`); nil paints no current-line
        /// rect, preserving the pre-#45 frame shape exactly.
        public var currentLine: UInt32?
        /// Gutter line-number colours + strip background (issue
        /// #45); painted only when `showLineNumbers` is set.
        public var lineNumberForeground: UInt32
        public var lineNumberActiveForeground: UInt32
        public var gutterBackground: UInt32
        public var showLineNumbers: Bool
        /// Core-colour → theme-colour remap for syntax spans
        /// (issue #45): empty passes core colours through the
        /// identity `SyntaxPalette` table (the dark themes); the
        /// light theme maps each Kestrel Night token onto its
        /// Kestrel Day counterpart.
        public var tokenRemap: [UInt32: UInt32]
        /// Vim mode indicator/caret colours (issue #45).
        public var vimPalette: VimModePalette

        /// Run-problem squiggle/gutter colours (issue #47), by
        /// severity. Defaults are the Dracula red/yellow/cyan of
        /// the shipped themes; explicit themes may override.
        public var diagnosticError: UInt32
        public var diagnosticWarning: UInt32
        public var diagnosticNote: UInt32
        /// Closed-fold header background (issue #741 shell slice S);
        /// nil falls back to `currentLine` then `gutterBackground`.
        public var foldBackground: UInt32?
        /// Closed-fold placeholder suffix colour; 0 falls back to
        /// `lineNumberForeground` then `foreground`.
        public var foldPlaceholder: UInt32
        /// Closed-fold gutter indicator colour; 0 falls back to
        /// `lineNumberActiveForeground` then `foreground`.
        public var foldIndicator: UInt32

        public init(
            background: UInt32, foreground: UInt32, caret: UInt32, selection: UInt32,
            currentLine: UInt32? = nil,
            lineNumberForeground: UInt32 = 0,
            lineNumberActiveForeground: UInt32 = 0,
            gutterBackground: UInt32 = 0,
            showLineNumbers: Bool = false,
            tokenRemap: [UInt32: UInt32] = [:],
            vimPalette: VimModePalette = .dracula,
            diagnosticError: UInt32 = 0xFF5555FF,
            diagnosticWarning: UInt32 = 0xF1FA8CFF,
            diagnosticNote: UInt32 = 0x8BE9FDFF,
            foldBackground: UInt32? = nil,
            foldPlaceholder: UInt32 = 0,
            foldIndicator: UInt32 = 0
        ) {
            self.background = background
            self.foreground = foreground
            self.caret = caret
            self.selection = selection
            self.currentLine = currentLine
            self.lineNumberForeground = lineNumberForeground
            self.lineNumberActiveForeground = lineNumberActiveForeground
            self.gutterBackground = gutterBackground
            self.showLineNumbers = showLineNumbers
            self.tokenRemap = tokenRemap
            self.vimPalette = vimPalette
            self.diagnosticError = diagnosticError
            self.diagnosticWarning = diagnosticWarning
            self.diagnosticNote = diagnosticNote
            self.foldBackground = foldBackground
            self.foldPlaceholder = foldPlaceholder
            self.foldIndicator = foldIndicator
        }

        /// Dracula-flavoured dark theme matching the window chrome in
        /// `EditorWindowView` (background `#282A36`).
        public static let kestrelNight = Theme(
            background: displayListRGBA(r: 0x28, g: 0x2A, b: 0x36, a: 0xFF),
            foreground: displayListRGBA(r: 0xF8, g: 0xF8, b: 0xF2, a: 0xFF),
            caret: displayListRGBA(r: 0xF8, g: 0xF8, b: 0xF2, a: 0xFF),
            selection: displayListRGBA(r: 0x44, g: 0x47, b: 0x5A, a: 0xD9)
        )

        /// The Dracula Colorful-style palette (issue #32): identical
        /// chrome colours to `kestrelNight` — background `#282A36`,
        /// foreground `#F8F8F2`, current-line selection — because
        /// that theme was already Dracula-derived. Kept as its own
        /// value so the settings picker's explicit Dracula choice
        /// (which opts out of the automatic contrast swap) never
        /// aliases the automatic default. The full token palette
        /// lives in `DraculaPalette` (`Settings/EditorSettings.swift`).
        public static let dracula = Theme(
            background: displayListRGBA(r: 0x28, g: 0x2A, b: 0x36, a: 0xFF),
            foreground: displayListRGBA(r: 0xF8, g: 0xF8, b: 0xF2, a: 0xFF),
            caret: displayListRGBA(r: 0xF8, g: 0xF8, b: 0xF2, a: 0xFF),
            selection: displayListRGBA(r: 0x44, g: 0x47, b: 0x5A, a: 0xD9)
        )

        /// Dracula Colorful, the shipped default (issue #45): the
        /// vivid wide-variety token set core's Kestrel Night theme
        /// already paints (parameters blue and properties teal
        /// included, so every scope category reads in its own
        /// colour), core's chrome slots (`#44475A` current line,
        /// dim-blue line numbers on the editor background), and
        /// the vivid Vim mode palette. Values live in
        /// `DraculaColorfulPalette` so tests pin palette and
        /// theme together.
        public static let draculaColorful = Theme(
            background: DraculaColorfulPalette.background,
            foreground: DraculaColorfulPalette.foreground,
            caret: DraculaColorfulPalette.caret,
            selection: DraculaColorfulPalette.selection,
            currentLine: DraculaColorfulPalette.currentLine,
            lineNumberForeground: DraculaColorfulPalette.lineNumberForeground,
            lineNumberActiveForeground: DraculaColorfulPalette.lineNumberActiveForeground,
            gutterBackground: DraculaColorfulPalette.gutterBackground,
            showLineNumbers: true,
            tokenRemap: DraculaColorfulPalette.coreTokenRemap,
            vimPalette: .dracula
        )

        /// Kestrel Day, the light theme (issue #45): core's
        /// `kestrel-day.json` UI values with syntax spans remapped
        /// token-by-token onto the Day counterparts.
        public static let kestrelDay = Theme(
            background: KestrelDayPalette.background,
            foreground: KestrelDayPalette.foreground,
            caret: KestrelDayPalette.caret,
            selection: KestrelDayPalette.selection,
            currentLine: KestrelDayPalette.currentLine,
            lineNumberForeground: KestrelDayPalette.lineNumberForeground,
            lineNumberActiveForeground: KestrelDayPalette.lineNumberActiveForeground,
            gutterBackground: KestrelDayPalette.gutterBackground,
            showLineNumbers: true,
            tokenRemap: KestrelDayPalette.coreTokenRemap,
            vimPalette: .kestrelDay
        )
    }

    // MARK: - Frame building

    /// Builds one viewport frame.
    ///
    /// - Parameters:
    ///   - caretCharIndex: caret position as a `Character` index into `text`.
    ///   - selection: selected character range, or nil for a collapsed caret.
    ///   - additionalSelectionRanges: extra selection segments painted
    ///     in the same selection colour (issue #7 column selection);
    ///     empty ranges paint nothing.
    ///   - damage: damage rects (viewport points) to stamp on the frame;
    ///     empty (the default) means full redraw.
    ///   - highlightSpans: syntax colours in document `Character`
    ///     offsets (issue #39, see `SyntaxHighlighting`). Glyph runs
    ///     split at span boundaries and paint in the span colour;
    ///     spans are applied in array order, so a later span wins
    ///     where spans overlap. Empty (the default) paints every
    ///     glyph in `theme.foreground`, exactly as before.
    ///   - problemUnderlines: run-problem squiggles and gutter markers
    ///     (issue #47, see `RunProblemDisplay`); empty (the default)
    ///     paints none, exactly as before.
    ///   - easymotionLabels: pending easymotion jump labels (core
    ///     #550, issue #54); each label's Characters paint over the
    ///     glyphs at its `characterOffset` on a selection-colour
    ///     cell. Empty (the default) paints the text unchanged.
    ///   - precomputedLines: the `splitLines(text)` result, when the
    ///     caller already split this frame's text (wave-2C S3);
    ///     nil (the default) splits here, memoized per instance.
    ///   - foldMap: core-derived display-row mapping (issue #741 shell
    ///     slice S); nil means the identity mapping (no closed folds).
    /// - Returns: primitives in paint order: background rect, selection
    ///   rects, problem underlines/gutter markers, visible glyph
    ///   runs, caret.
    public func build(
        text: String,
        viewportSize: CGSize,
        scrollOffset: CGPoint,
        caretCharIndex: Int,
        selection: Range<Int>?,
        additionalSelectionRanges: [Range<Int>] = [],
        font: CTFont,
        metrics: EditorFontMetrics? = nil,
        theme: Theme = .kestrelNight,
        caretShape: VimCaretShape = .bar,
        caretColor: UInt32? = nil,
        damage: [DisplayListDamageRect] = [],
        highlightSpans: [SyntaxHighlightSpan] = [],
        problemUnderlines: [RunProblemUnderline] = [],
        breakpointLines: [Int] = [],
        easymotionLabels: [EasymotionLabelOverlay] = [],
        precomputedLines: [TextLine]? = nil,
        foldMap: FoldDisplayMap? = nil
    ) -> DisplayListFrame {
        let metrics = metrics ?? EditorFontMetrics.metrics(for: font)
        let lines = precomputedLines ?? splitLines(text)
        // Ignore a stale map whose line count no longer matches the
        // text (defensive: the controller syncs before rendering).
        let activeFoldMap: FoldDisplayMap? =
            foldMap?.logicalLineCount == lines.count ? foldMap : nil
        func logicalLine(forDisplayRow row: Int) -> Int {
            activeFoldMap?.logicalLine(forDisplayRow: row) ?? row
        }
        func displayRow(forLogicalLine line: Int) -> Int {
            activeFoldMap?.displayRow(forLogicalLine: line) ?? line
        }
        let displayRowCount = activeFoldMap?.displayRowCount ?? lines.count
        let leftInset = textLeftInset(lineCount: lines.count, metrics: metrics, theme: theme)
        let gutterW = leftInset - contentInsetLeft
        let caretColor = caretColor ?? theme.caret
        let (caretLine, _) = lineAndDisplayColumn(forCharIndex: caretCharIndex, lines: lines)
        let caretDisplayRow = displayRow(forLogicalLine: caretLine)
        let resolvedFoldBackground = theme.foldBackground
            ?? theme.currentLine ?? (theme.gutterBackground != 0 ? theme.gutterBackground : nil)
        let resolvedFoldPlaceholder = theme.foldPlaceholder != 0
            ? theme.foldPlaceholder
            : (theme.lineNumberForeground != 0 ? theme.lineNumberForeground : theme.foreground)
        let resolvedFoldIndicator = theme.foldIndicator != 0
            ? theme.foldIndicator
            : (theme.lineNumberActiveForeground != 0
                ? theme.lineNumberActiveForeground
                : (theme.lineNumberForeground != 0
                    ? theme.lineNumberForeground : theme.foreground))
        var primitives: [DisplayListPrimitive] = []
        primitives.append(.rect(x: 0, y: 0, w: Float(viewportSize.width),
                                h: Float(viewportSize.height), rgba: theme.background))

        let visible = visibleLineRange(
            scrollOffsetY: scrollOffset.y, viewportHeight: viewportSize.height,
            lineCount: displayRowCount, metrics: metrics)
        let firstVisible = visible.lowerBound
        let lastVisible = visible.upperBound

        // Caret-line highlight (issue #45) under everything, the
        // gutter strip over it (its own background, fixed while
        // the text scrolls horizontally beneath).
        if let currentLine = theme.currentLine {
            let y = contentInsetTop + CGFloat(caretDisplayRow) * metrics.lineHeight - scrollOffset.y
            primitives.append(.rect(
                x: 0, y: Float(y), w: Float(viewportSize.width),
                h: Float(metrics.lineHeight), rgba: currentLine))
        }
        // Closed-fold header backgrounds (issue #741 shell slice S):
        // same visual slot as core's `fold_background` rect.
        if let activeFoldMap, activeFoldMap.hasFolds, let resolvedFoldBackground {
            for rowIndex in firstVisible..<lastVisible {
                guard let row = activeFoldMap.row(at: rowIndex), row.isClosedHeader else {
                    continue
                }
                let y = contentInsetTop + CGFloat(rowIndex) * metrics.lineHeight - scrollOffset.y
                primitives.append(.rect(
                    x: 0, y: Float(y), w: Float(viewportSize.width),
                    h: Float(metrics.lineHeight), rgba: resolvedFoldBackground))
            }
        }
        if gutterW > 0 {
            primitives.append(.rect(
                x: 0, y: 0, w: Float(gutterW), h: Float(viewportSize.height),
                rgba: theme.gutterBackground))
        }

        // Selection rects next (painted under the glyphs). A selection
        // that reaches into a closed fold also paints its header row to
        // the clip edge (core docs §1.3).
        func appendSelection(_ range: Range<Int>) {
            for rect in selectionRects(
                text: text, lines: lines, selection: range,
                scrollOffset: scrollOffset, metrics: metrics,
                leftInset: leftInset, foldMap: activeFoldMap) {
                primitives.append(.rect(x: Float(rect.minX), y: Float(rect.minY),
                                        w: Float(rect.width), h: Float(rect.height),
                                        rgba: theme.selection))
            }
            guard let activeFoldMap, activeFoldMap.hasFolds else { return }
            for row in activeFoldMap.rows where row.isClosedHeader {
                guard let endLine = row.endLine,
                      row.logicalLine + 1 < lines.count,
                      endLine < lines.count else { continue }
                let startChar = lines[row.logicalLine + 1].startCharIndex
                let endChar = endLine + 1 < lines.count
                    ? lines[endLine + 1].startCharIndex
                    : text.count
                let lo = max(range.lowerBound, startChar)
                let hi = min(range.upperBound, endChar)
                guard lo < hi else { continue }
                let y = contentInsetTop + CGFloat(row.displayRow) * metrics.lineHeight
                    - scrollOffset.y
                primitives.append(.rect(
                    x: 0, y: Float(y), w: Float(viewportSize.width),
                    h: Float(metrics.lineHeight), rgba: theme.selection))
            }
        }
        if let selection, selection.lowerBound < selection.upperBound {
            appendSelection(selection)
        }
        for range in additionalSelectionRanges where range.lowerBound < range.upperBound {
            appendSelection(range)
        }

        // Easymotion label targets grouped by line (core #550,
        // issue #54): each label paints over the match's first
        // glyphs (see the glyph loop below) on a selection-colour
        // cell. Labels outside the text or on a line break draw
        // nothing.
        let textCount = text.count
        var easymotionByLine: [Int: [(column: Int, label: String)]] = [:]
        if !easymotionLabels.isEmpty {
            for label in easymotionLabels
            where !label.label.isEmpty
                && label.characterOffset >= 0
                && label.characterOffset < textCount {
                var lineIndex = lines.count - 1
                for (index, line) in lines.enumerated()
                where label.characterOffset >= line.startCharIndex {
                    lineIndex = index
                }
                let line = lines[lineIndex]
                let column = label.characterOffset - line.startCharIndex
                guard column < line.text.count else { continue }
                easymotionByLine[lineIndex, default: []]
                    .append((column: column, label: label.label))
            }
            for (lineIndex, entries) in easymotionByLine {
                if activeFoldMap?.isHidden(lineIndex) == true { continue }
                let displayRowIndex = displayRow(forLogicalLine: lineIndex)
                guard displayRowIndex >= firstVisible, displayRowIndex < lastVisible else {
                    continue
                }
                let line = lines[lineIndex]
                for entry in entries {
                    let start = line.startCharIndex + entry.column
                    let (_, startColumn) = lineAndDisplayColumn(
                        forCharIndex: start, lines: lines)
                    let end = min(
                        line.startCharIndex + line.text.count,
                        start + entry.label.count)
                    let (_, endColumn) = lineAndDisplayColumn(
                        forCharIndex: end, lines: lines)
                    let x = leftInset + CGFloat(startColumn) * metrics.charAdvance
                        - scrollOffset.x
                    let width = max(
                        metrics.charAdvance,
                        CGFloat(endColumn - startColumn) * metrics.charAdvance)
                    primitives.append(.rect(
                        x: Float(x),
                        y: Float(contentInsetTop + CGFloat(displayRowIndex) * metrics.lineHeight
                            - scrollOffset.y),
                        w: Float(width), h: Float(metrics.lineHeight),
                        rgba: theme.selection))
                }
            }
        }

        // Run-problem markers (issue #47): a gutter bar at the
        // line's fixed left edge (independent of horizontal
        // scroll, like a real gutter) and a stepped squiggle
        // under the offending token. Painted over the selection
        // and under the glyphs; only visible lines emit.
        if !problemUnderlines.isEmpty {
            var worstByLine: [Int: ProblemSeverity] = [:]
            for underline in problemUnderlines {
                let current = worstByLine[underline.lineIndex]
                if current == nil || severityRank(underline.severity) > severityRank(current!) {
                    worstByLine[underline.lineIndex] = underline.severity
                }
            }
            for (lineIndex, severity) in worstByLine {
                if activeFoldMap?.isHidden(lineIndex) == true { continue }
                let rowIndex = displayRow(forLogicalLine: lineIndex)
                guard rowIndex >= firstVisible, rowIndex < lastVisible else { continue }
                let top = contentInsetTop + CGFloat(rowIndex) * metrics.lineHeight - scrollOffset.y
                primitives.append(.rect(
                    x: 3, y: Float(top + 3),
                    w: 4, h: Float(max(0, metrics.lineHeight - 6)),
                    rgba: diagnosticColor(severity, theme: theme)))
            }
            for underline in problemUnderlines
            where underline.length > 0
                && activeFoldMap?.isHidden(underline.lineIndex) != true {
                let rowIndex = displayRow(forLogicalLine: underline.lineIndex)
                guard rowIndex >= firstVisible, rowIndex < lastVisible else { continue }
                let baseline = contentInsetTop + CGFloat(rowIndex) * metrics.lineHeight
                    + metrics.ascent - scrollOffset.y
                let rgba = diagnosticColor(underline.severity, theme: theme)
                for step in 0..<underline.length {
                    let x = contentInsetLeft - scrollOffset.x
                        + CGFloat(underline.columnIndex + step) * metrics.charAdvance
                    // Alternate the segment drop so the row of
                    // 1.6pt rects reads as one wavy squiggle.
                    let y = baseline + 2 + (step % 2 == 0 ? 0 : 1.5)
                    primitives.append(.rect(
                        x: Float(x), y: Float(y),
                        w: Float(metrics.charAdvance) + 0.5, h: 1.6,
                        rgba: rgba))
                }
            }
        }

        // Breakpoint gutter dots (issue #194): red markers on the same
        // fixed gutter strip as the problem bars above, independent of
        // horizontal scroll. Painted with the gutter markers under glyphs.
        if !breakpointLines.isEmpty {
            let dotSize = min(max(6, metrics.lineHeight - 8), 10)
            for lineIndex in Set(breakpointLines).sorted() {
                if activeFoldMap?.isHidden(lineIndex) == true { continue }
                let rowIndex = displayRow(forLogicalLine: lineIndex)
                guard rowIndex >= firstVisible, rowIndex < lastVisible else { continue }
                let top = contentInsetTop + CGFloat(rowIndex) * metrics.lineHeight
                    - scrollOffset.y
                primitives.append(.rect(
                    x: 3, y: Float(top + max(0, (metrics.lineHeight - dotSize) / 2)),
                    w: Float(dotSize), h: Float(dotSize),
                    rgba: 0xE74C3CFF))
            }
        }

        // Caret cell, computed up front so block/hollow shapes can
        // paint under the glyphs (issue #16, Vim cursor shapes).
        let caretCell = caretRect(lines: lines, caretCharIndex: caretCharIndex,
                                  scrollOffset: scrollOffset, metrics: metrics,
                                  leftInset: leftInset, foldMap: activeFoldMap)
        switch caretShape {
        case .block:
            primitives.append(.rect(x: Float(caretCell.minX), y: Float(caretCell.minY),
                                    w: Float(caretCell.width), h: Float(caretCell.height),
                                    rgba: theme.selection))
        case .hollowBlock:
            let thickness: Float = 1.5
            let x = Float(caretCell.minX), y = Float(caretCell.minY)
            let w = Float(caretCell.width), h = Float(caretCell.height)
            primitives.append(.rect(x: x, y: y, w: w, h: thickness, rgba: caretColor))
            primitives.append(.rect(x: x, y: y + h - thickness, w: w, h: thickness,
                                    rgba: caretColor))
            primitives.append(.rect(x: x, y: y, w: thickness, h: h, rgba: caretColor))
            primitives.append(.rect(x: x + w - thickness, y: y, w: thickness, h: h,
                                    rgba: caretColor))
        case .bar, .underline:
            break
        }

        for rowIndex in firstVisible..<lastVisible {
            let lineIndex = logicalLine(forDisplayRow: rowIndex)
            guard lineIndex >= 0, lineIndex < lines.count else { continue }
            let rowInfo = activeFoldMap?.row(at: rowIndex)
            let line = lines[lineIndex]
            let baselineY = contentInsetTop + CGFloat(rowIndex) * metrics.lineHeight
                + metrics.ascent - scrollOffset.y
            // Gutter line number (issue #45): right-aligned in the
            // fixed gutter strip; the caret line uses the active
            // colour. Drawn even for empty lines. A closed fold gets
            // a `+` fold indicator at the gutter's left edge.
            if gutterW > 0 {
                let number = "\(lineIndex + 1)"
                let numberColor = lineIndex == caretLine
                    ? theme.lineNumberActiveForeground
                    : theme.lineNumberForeground
                let numberRuns = coloredRuns(
                    line: number, lineStartCharIndex: 0, spans: [],
                    foreground: numberColor, font: font)
                let numberWidth = CGFloat(number.count) * metrics.charAdvance
                let numberX = gutterW - gutterHorizontalPadding(metrics) - numberWidth
                for run in numberRuns {
                    primitives.append(.glyphRun(
                        x: Float(numberX + run.xOffset), y: Float(baselineY),
                        rgba: run.rgba, glyphs: run.glyphs))
                }
                if let rowInfo, rowInfo.isClosedHeader {
                    let indicatorRuns = coloredRuns(
                        line: "+", lineStartCharIndex: 0, spans: [],
                        foreground: resolvedFoldIndicator, font: font)
                    for run in indicatorRuns {
                        primitives.append(.glyphRun(
                            x: Float(1 + run.xOffset), y: Float(baselineY),
                            rgba: run.rgba, glyphs: run.glyphs))
                    }
                }
            }
            // Easymotion labels (issue #54) substitute their
            // Characters over the target glyphs, 1:1 and clamped
            // to the line, so highlight-span offsets (original
            // Character indices) stay aligned.
            let displayText: String
            if let entries = easymotionByLine[lineIndex] {
                var chars = Array(line.text)
                for entry in entries {
                    for (index, character) in entry.label.enumerated()
                    where entry.column + index < chars.count {
                        chars[entry.column + index] = character
                    }
                }
                displayText = String(chars)
            } else {
                displayText = line.text
            }
            if !displayText.isEmpty {
                let runs = coloredRuns(
                    line: displayText, lineStartCharIndex: line.startCharIndex,
                    spans: highlightSpans, foreground: theme.foreground, font: font)
                for run in runs {
                    primitives.append(.glyphRun(
                        x: Float(leftInset - scrollOffset.x + run.xOffset),
                        y: Float(baselineY),
                        rgba: run.rgba,
                        glyphs: run.glyphs
                    ))
                }
            }
            // Closed-fold placeholder suffix (`  ... N line(s)`), the
            // same ASCII text core emits, shaped after the header line
            // in the placeholder colour (issue #741 shell slice S).
            if let rowInfo, rowInfo.isClosedHeader {
                let suffix = rowInfo.placeholderText
                let suffixX = leftInset - scrollOffset.x
                    + CGFloat(expandedLine(line.text).count) * metrics.charAdvance
                let suffixRuns = coloredRuns(
                    line: suffix, lineStartCharIndex: 0, spans: [],
                    foreground: resolvedFoldPlaceholder, font: font)
                for run in suffixRuns {
                    primitives.append(.glyphRun(
                        x: Float(suffixX + run.xOffset),
                        y: Float(baselineY),
                        rgba: run.rgba,
                        glyphs: run.glyphs))
                }
            }
        }

        // Caret last, on top of everything. Block/hollow painted
        // their cell under the glyphs above; bar is the wire caret
        // primitive; underline is a thin rect at the cell baseline.
        switch caretShape {
        case .bar:
            primitives.append(.caret(x: Float(caretCell.minX), y: Float(caretCell.minY),
                                     h: Float(caretCell.height), rgba: caretColor))
        case .underline:
            let thickness: Float = 2
            primitives.append(.rect(
                x: Float(caretCell.minX),
                y: Float(caretCell.maxY) - thickness,
                w: Float(caretCell.width), h: thickness, rgba: caretColor))
        case .block, .hollowBlock:
            break
        }

        return DisplayListFrame(damage: damage, primitives: primitives)
    }

    // MARK: - Layout queries

    /// The caret rectangle (viewport coordinates) for `caretCharIndex`.
    /// `foldMap` places the logical caret line on its display row
    /// (issue #741 shell slice S).
    public func caretRect(text: String, caretCharIndex: Int, scrollOffset: CGPoint,
                          metrics: EditorFontMetrics,
                          theme: Theme = .kestrelNight,
                          foldMap: FoldDisplayMap? = nil) -> CGRect {
        let lines = splitLines(text)
        let activeFoldMap: FoldDisplayMap? =
            foldMap?.logicalLineCount == lines.count ? foldMap : nil
        return caretRect(
            lines: lines, caretCharIndex: caretCharIndex, scrollOffset: scrollOffset,
            metrics: metrics,
            leftInset: textLeftInset(lineCount: lines.count, metrics: metrics, theme: theme),
            foldMap: activeFoldMap)
    }

    /// Gutter strip width in points (issue #45): one column per
    /// line-number digit plus padding on both sides, or 0 when
    /// the theme shows no line numbers. The gutter is fixed while
    /// text scrolls horizontally, so every layout query (paint,
    /// hit-testing, caret rects) offsets text by this width.
    public func gutterWidth(lineCount: Int, metrics: EditorFontMetrics,
                            theme: Theme) -> CGFloat {
        guard theme.showLineNumbers, lineCount > 0, metrics.charAdvance > 0 else { return 0 }
        let digits = "\(lineCount)".count
        return CGFloat(digits) * metrics.charAdvance
            + 2 * gutterHorizontalPadding(metrics)
    }

    /// X coordinate of column 0 in content space: the base left
    /// inset plus the gutter strip. The single source every
    /// point↔character conversion goes through (issue #45), so
    /// paint and hit-testing can never disagree about the gutter.
    public func textLeftInset(lineCount: Int, metrics: EditorFontMetrics,
                              theme: Theme) -> CGFloat {
        contentInsetLeft + gutterWidth(lineCount: lineCount, metrics: metrics, theme: theme)
    }

    private func gutterHorizontalPadding(_ metrics: EditorFontMetrics) -> CGFloat {
        max(6, metrics.charAdvance * 0.75)
    }

    /// Full content size for scrolling: longest expanded visible line ×
    /// advance plus insets (the left inset carries the gutter strip when
    /// the theme shows line numbers), and display-row count × line height
    /// plus insets (closed folds collapse hidden rows, issue #741).
    public func contentSize(text: String, metrics: EditorFontMetrics,
                            theme: Theme = .kestrelNight,
                            foldMap: FoldDisplayMap? = nil) -> CGSize {
        let lines = splitLines(text)
        let activeFoldMap: FoldDisplayMap? =
            foldMap?.logicalLineCount == lines.count ? foldMap : nil
        var widest = 0
        if let activeFoldMap, activeFoldMap.hasFolds {
            for row in activeFoldMap.rows {
                guard row.logicalLine >= 0, row.logicalLine < lines.count else { continue }
                var columns = expandedLine(lines[row.logicalLine].text).count
                if row.isClosedHeader {
                    columns += row.placeholderText.count
                }
                widest = max(widest, columns)
            }
        } else {
            for line in lines {
                widest = max(widest, expandedLine(line.text).count)
            }
        }
        let rowCount = activeFoldMap?.displayRowCount ?? lines.count
        return CGSize(
            width: textLeftInset(lineCount: lines.count, metrics: metrics, theme: theme)
                + CGFloat(widest) * metrics.charAdvance + contentInsetLeft,
            height: contentInsetTop * 2 + CGFloat(rowCount) * metrics.lineHeight
        )
    }

    /// Lines intersecting the viewport, padded by one line on each side
    /// so partially scrolled lines still shape (and are clipped by the
    /// renderer, not by layout).
    public func visibleLineRange(scrollOffsetY: CGFloat, viewportHeight: CGFloat,
                                 lineCount: Int, metrics: EditorFontMetrics) -> Range<Int> {
        guard lineCount > 0, metrics.lineHeight > 0 else { return 0..<0 }
        let first = Int(floor((scrollOffsetY - contentInsetTop) / metrics.lineHeight)) - 1
        let last = Int(ceil((scrollOffsetY + viewportHeight - contentInsetTop) / metrics.lineHeight)) + 1
        let lower = max(0, min(first, lineCount))
        let upper = max(lower, min(lineCount, max(0, last)))
        return lower..<upper
    }

    /// Damage rects covering the lines that differ between `oldText` and
    /// `newText`, in viewport coordinates. If the line count changed,
    /// everything from the first differing line to the bottom of the
    /// viewport is damaged (lines below shift). Pure function of the two
    /// texts plus scroll/metrics, so it is unit-testable without a view.
    public func damageRects(oldText: String, newText: String, viewportSize: CGSize,
                            scrollOffset: CGPoint, metrics: EditorFontMetrics,
                            theme: Theme = .kestrelNight,
                            foldMap: FoldDisplayMap? = nil) -> [DisplayListDamageRect] {
        // While folds are closed the logical-line band no longer maps
        // 1:1 to display rows; a full repaint is the honest damage.
        if let foldMap, !foldMap.isIdentity {
            return [DisplayListDamageRect(
                x: 0, y: 0, w: Float(viewportSize.width), h: Float(viewportSize.height))]
        }
        // A gutter width change (line count crossing a digit
        // boundary, issue #45) shifts every glyph horizontally;
        // no partial band is truthful then, so damage everything.
        let oldGutter = gutterWidth(
            lineCount: splitLines(oldText).count, metrics: metrics, theme: theme)
        let newGutter = gutterWidth(
            lineCount: splitLines(newText).count, metrics: metrics, theme: theme)
        if oldGutter != newGutter {
            return [DisplayListDamageRect(
                x: 0, y: 0, w: Float(viewportSize.width), h: Float(viewportSize.height))]
        }
        let oldLines = splitLines(oldText).map(\.text)
        let newLines = splitLines(newText).map(\.text)
        guard oldLines != newLines else { return [] }
        let shared = min(oldLines.count, newLines.count)
        var firstDiff = shared
        for i in 0..<shared where oldLines[i] != newLines[i] {
            firstDiff = i
            break
        }
        if firstDiff == shared {
            // One text is a prefix of the other: damage starts at the
            // first line that only exists on one side.
            firstDiff = shared
        }
        let topY = contentInsetTop + CGFloat(firstDiff) * metrics.lineHeight - scrollOffset.y
        let height: CGFloat
        if oldLines.count != newLines.count {
            height = viewportSize.height - topY
        } else {
            var lastDiff = firstDiff
            for i in stride(from: oldLines.count - 1, through: firstDiff, by: -1) where oldLines[i] != newLines[i] {
                lastDiff = i
                break
            }
            height = CGFloat(lastDiff - firstDiff + 1) * metrics.lineHeight
        }
        let rectY = max(0, topY)
        let rectH = max(0, height)
        guard rectH > 0, rectY < viewportSize.height else { return [] }
        return [DisplayListDamageRect(x: 0, y: Float(rectY), w: Float(viewportSize.width), h: Float(rectH))]
    }

    // MARK: - Line / column math (pure)

    /// A line of text plus the `Character` index where it starts.
    public struct TextLine: Equatable {
        public var text: String
        public var startCharIndex: Int

        public init(text: String, startCharIndex: Int) {
            self.text = text
            self.startCharIndex = startCharIndex
        }
    }

    /// Splits on line breaks (`\n`, `\r\n`, or lone `\r` — matching
    /// core's `cr_lines` rope behaviour). Indices count `Character`s
    /// (grapheme clusters), the same unit the view's caret uses; note
    /// Swift treats `"\r\n"` as a single `Character`, so it is matched
    /// as one break here. A trailing newline yields a final empty
    /// line, like `TextEditor`. Memoized per instance by exact text
    /// (wave-2C S3 — see `LineSplitCache`); an edited text re-splits.
    public func splitLines(_ text: String) -> [TextLine] {
        if lineSplitCache.text == text {
            return lineSplitCache.lines
        }
        let lines = splitLinesUncached(text)
        lineSplitCache.text = text
        lineSplitCache.lines = lines
        return lines
    }

    private func splitLinesUncached(_ text: String) -> [TextLine] {
        var lines: [TextLine] = []
        var lineStart = 0
        var offset = 0
        var current = ""
        for ch in text {
            if ch == "\n" || ch == "\r\n" || ch == "\r" {
                lines.append(TextLine(text: current, startCharIndex: lineStart))
                current = ""
                offset += 1
                lineStart = offset
            } else {
                current.append(ch)
                offset += 1
            }
        }
        lines.append(TextLine(text: current, startCharIndex: lineStart))
        return lines
    }

    /// Expands tabs to spaces up to the next tab stop.
    public func expandedLine(_ line: String) -> String {
        var result = ""
        var column = 0
        for ch in line {
            if ch == "\t" {
                let count = tabWidth - (column % tabWidth)
                result += String(repeating: " ", count: count)
                column += count
            } else {
                result.append(ch)
                column += 1
            }
        }
        return result
    }

    /// Display column (tab-expanded) of the caret/character at
    /// `charIndex`, plus its 0-based line.
    public func lineAndDisplayColumn(forCharIndex charIndex: Int, in text: String) -> (line: Int, column: Int) {
        let lines = splitLines(text)
        return lineAndDisplayColumn(forCharIndex: charIndex, lines: lines)
    }

    func lineAndDisplayColumn(forCharIndex charIndex: Int, lines: [TextLine]) -> (line: Int, column: Int) {
        let clamped = max(0, min(charIndex, lines.last.map { $0.startCharIndex + $0.text.count } ?? 0))
        var lineIndex = lines.count - 1
        for (i, line) in lines.enumerated() where clamped >= line.startCharIndex {
            lineIndex = i
        }
        let line = lines[lineIndex]
        var column = 0
        for ch in line.text.prefix(max(0, clamped - line.startCharIndex)) {
            if ch == "\t" {
                column += tabWidth - (column % tabWidth)
            } else {
                column += 1
            }
        }
        return (lineIndex, column)
    }

    /// 0-based line and 0-based character column (unexpanded) for the
    /// status bar / VoiceOver announcements.
    public func lineAndCharacterColumn(forCharIndex charIndex: Int, in text: String) -> (line: Int, column: Int) {
        let lines = splitLines(text)
        let clamped = max(0, charIndex)
        var lineIndex = lines.count - 1
        for (i, line) in lines.enumerated() where clamped >= line.startCharIndex {
            lineIndex = i
        }
        let line = lines[lineIndex]
        return (lineIndex, max(0, clamped - line.startCharIndex))
    }

    /// Character index for a tap at (`displayLine`, `displayColumn`).
    /// A column inside a tab's span snaps to the nearer edge, mirroring
    /// core's `column_for_x` cluster-midpoint rule. `displayLine` is a
    /// logical line index here; use `charIndex(forDisplayRow:...)` for
    /// fold-aware display-row hit-testing.
    public func charIndex(forLine displayLine: Int, displayColumn: Double, in text: String) -> Int {
        let lines = splitLines(text)
        let lineIndex = max(0, min(displayLine, lines.count - 1))
        return charIndex(
            inLogicalLine: lineIndex, displayColumn: displayColumn, lines: lines)
    }

    /// Character index for a tap/jump at (`displayLine`, `characterColumn`)
    /// where the column counts unexpanded `Character`s (the unit compiler
    /// diagnostics, status bars, and `EditorRevealRequest` use). Tabs are
    /// expanded to the equivalent display column before hit-testing.
    public func charIndex(forLine displayLine: Int, characterColumn: Int,
                          in text: String) -> Int {
        let lines = splitLines(text)
        let lineIndex = max(0, min(displayLine, lines.count - 1))
        var displayColumn = 0
        for ch in lines[lineIndex].text.prefix(max(0, characterColumn)) {
            if ch == "\t" {
                displayColumn += tabWidth - (displayColumn % tabWidth)
            } else {
                displayColumn += 1
            }
        }
        return charIndex(
            inLogicalLine: lineIndex, displayColumn: Double(displayColumn), lines: lines)
    }

    /// Character index for a tap at (`displayRow`, `displayColumn`) in
    /// the fold-aware display space (issue #741 shell slice S). A
    /// display row resolves to its visible logical line through `foldMap`
    /// (identity when nil); hidden lines have no display row.
    public func charIndex(forDisplayRow displayRow: Int, displayColumn: Double,
                          in text: String, foldMap: FoldDisplayMap? = nil) -> Int {
        let lines = splitLines(text)
        let activeFoldMap: FoldDisplayMap? =
            foldMap?.logicalLineCount == lines.count ? foldMap : nil
        let rowCount = activeFoldMap?.displayRowCount ?? lines.count
        let clampedRow = max(0, min(displayRow, max(0, rowCount - 1)))
        let logicalLine = activeFoldMap?.logicalLine(forDisplayRow: clampedRow) ?? clampedRow
        let lineIndex = max(0, min(logicalLine, lines.count - 1))
        return charIndex(
            inLogicalLine: lineIndex, displayColumn: displayColumn, lines: lines)
    }

    private func charIndex(inLogicalLine lineIndex: Int, displayColumn: Double,
                           lines: [TextLine]) -> Int {
        let line = lines[lineIndex]
        var column = 0.0
        var charOffset = 0
        for ch in line.text {
            let width: Double = ch == "\t" ? Double(tabWidth - (Int(column) % tabWidth)) : 1
            if displayColumn < column + width / 2 {
                break
            }
            column += width
            charOffset += 1
        }
        return line.startCharIndex + charOffset
    }

    // MARK: - Internals

    /// Gutter/squiggle colour for a problem severity (issue #47).
    private func diagnosticColor(_ severity: ProblemSeverity, theme: Theme) -> UInt32 {
        switch severity {
        case .error: return theme.diagnosticError
        case .warning: return theme.diagnosticWarning
        case .note: return theme.diagnosticNote
        }
    }

    private func severityRank(_ severity: ProblemSeverity) -> Int {
        switch severity {
        case .note: return 0
        case .warning: return 1
        case .error: return 2
        }
    }

    private func caretRect(lines: [TextLine], caretCharIndex: Int,
                           scrollOffset: CGPoint, metrics: EditorFontMetrics,
                           leftInset: CGFloat,
                           foldMap: FoldDisplayMap? = nil) -> CGRect {
        let (line, column) = lineAndDisplayColumn(forCharIndex: caretCharIndex, lines: lines)
        let displayRow = foldMap?.displayRow(forLogicalLine: line) ?? line
        return CGRect(
            x: leftInset + CGFloat(column) * metrics.charAdvance - scrollOffset.x,
            y: contentInsetTop + CGFloat(displayRow) * metrics.lineHeight - scrollOffset.y,
            width: metrics.charAdvance,
            height: metrics.lineHeight
        )
    }

    private func selectionRects(text: String, lines: [TextLine], selection: Range<Int>,
                                scrollOffset: CGPoint, metrics: EditorFontMetrics,
                                leftInset: CGFloat,
                                foldMap: FoldDisplayMap? = nil) -> [CGRect] {
        var rects: [CGRect] = []
        for (i, line) in lines.enumerated() {
            if let foldMap, foldMap.hasFolds, foldMap.isHidden(i) { continue }
            let lineStart = line.startCharIndex
            // Lines are ascending: past the selection's end no
            // later line can intersect it. Find highlights pass
            // thousands of ranges through here (issue #37), so
            // this keeps each range's cost at its own lines.
            if lineStart > selection.upperBound { break }
            let lineEnd = lineStart + line.text.count
            // Selections covering the newline itself highlight to line end.
            let lo = max(selection.lowerBound, lineStart)
            let hi = min(selection.upperBound, lineEnd)
            guard lo < hi || (selection.upperBound == lineEnd + 1 && lo == lineEnd && hi == lineEnd) else { continue }
            let (_, startCol) = lineAndDisplayColumn(forCharIndex: lo, lines: lines)
            let (_, endCol) = lineAndDisplayColumn(forCharIndex: hi, lines: lines)
            let startX = leftInset + CGFloat(startCol) * metrics.charAdvance - scrollOffset.x
            let width = max(metrics.charAdvance, CGFloat(endCol - startCol) * metrics.charAdvance)
            let displayRow = foldMap?.displayRow(forLogicalLine: i) ?? i
            rects.append(CGRect(
                x: startX,
                y: contentInsetTop + CGFloat(displayRow) * metrics.lineHeight - scrollOffset.y,
                width: width,
                height: metrics.lineHeight
            ))
        }
        return rects
    }

    /// Shapes one expanded line with CoreText; returns one glyph array
    /// per `CTRun` with positions relative to the line origin (run x is
    /// applied by the caller, `dy` flips CoreText's y-up offsets to the
    /// display list's y-down convention).
    private func shapedRuns(expandedText: String, font: CTFont) -> [[EncodedGlyph]]? {
        guard !expandedText.isEmpty else { return [] }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]
        let attributed = NSAttributedString(string: expandedText, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { return nil }
        var result: [[EncodedGlyph]] = []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            if count == 0 { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            result.append(positions.enumerated().map { index, pos in
                EncodedGlyph(glyphID: UInt32(glyphs[index]),
                             dx: Float(pos.x), dy: Float(-pos.y))
            })
            _ = result
        }
        return result
    }

    /// Shapes one line as colour runs: the tab-expanded line is
    /// split at highlight-span boundaries (spans apply in array
    /// order, later wins on overlap) and each maximal same-colour
    /// segment is shaped separately, so glyphs paint in their
    /// span colour through the renderer's per-run `rgba`. With no
    /// spans covering the line this is the single-foreground-run
    /// shaping the builder has always done. `xOffset` is the
    /// segment's x within the line (points from the line origin);
    /// glyph `dx`s stay relative to their segment.
    private func coloredRuns(
        line: String, lineStartCharIndex: Int, spans: [SyntaxHighlightSpan],
        foreground: UInt32, font: CTFont
    ) -> [(xOffset: CGFloat, rgba: UInt32, glyphs: [EncodedGlyph])] {
        let expanded = Array(expandedLine(line))
        guard !expanded.isEmpty else { return [] }

        // Expanded position where each original character starts:
        // a tab's span-derived colour covers its whole expansion.
        var expandedStart: [Int] = []
        expandedStart.reserveCapacity(line.count + 1)
        var column = 0
        for ch in line {
            expandedStart.append(column)
            column += ch == "\t" ? tabWidth - (column % tabWidth) : 1
        }
        expandedStart.append(column)

        var colorByExpanded: [UInt32?] = Array(
            repeating: nil, count: expanded.count)
        let lineEnd = lineStartCharIndex + line.count
        for span in spans {
            let lo = max(span.range.lowerBound, lineStartCharIndex)
            let hi = min(span.range.upperBound, lineEnd)
            guard lo < hi else { continue }
            let from = expandedStart[lo - lineStartCharIndex]
            let to = expandedStart[hi - lineStartCharIndex]
            for index in from..<to {
                colorByExpanded[index] = span.rgba
            }
        }

        var result: [(xOffset: CGFloat, rgba: UInt32, glyphs: [EncodedGlyph])] = []
        var segmentStart = 0
        while segmentStart < expanded.count {
            let color = colorByExpanded[segmentStart] ?? foreground
            var segmentEnd = segmentStart + 1
            while segmentEnd < expanded.count,
                  (colorByExpanded[segmentEnd] ?? foreground) == color {
                segmentEnd += 1
            }
            let segment = String(expanded[segmentStart..<segmentEnd])
            if let shaped = shapedRuns(expandedText: segment, font: font) {
                let offset: CGFloat = segmentStart == 0
                    ? 0
                    : textWidth(String(expanded[0..<segmentStart]), font: font)
                for glyphs in shaped where !glyphs.isEmpty {
                    result.append((xOffset: offset, rgba: color, glyphs: glyphs))
                }
            }
            segmentStart = segmentEnd
        }
        return result
    }

    /// Advance width of `text` shaped in `font`, for placing a
    /// colour segment after its predecessors on the line.
    private func textWidth(_ text: String, font: CTFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        return CTLineGetTypographicBounds(line, &ascent, &descent, nil)
    }
}
