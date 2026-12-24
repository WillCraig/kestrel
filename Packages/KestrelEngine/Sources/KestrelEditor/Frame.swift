// Ported from core/crates/editor/src/frame.rs
import CoreText
import Foundation
import KestrelBuffer
import KestrelRender
import KestrelText

public struct Viewport: Equatable, Sendable {
    public var firstRow: Int
    public var rowCount: Int
    public var widthPoints: Float
    public init(firstRow: Int, rowCount: Int, widthPoints: Float) {
        self.firstRow = firstRow
        self.rowCount = rowCount
        self.widthPoints = widthPoints
    }
    public init(_ firstRow: Int, _ rowCount: Int, _ widthPoints: Float) {
        self.init(firstRow: firstRow, rowCount: rowCount, widthPoints: widthPoints)
    }
}

public struct HighlightSpan: Equatable, Sendable {
    public var range: Range<Int>
    public var rgba: UInt32
    public init(range: Range<Int>, rgba: UInt32) {
        self.range = range
        self.rgba = rgba
    }
    public static func new(_ range: Range<Int>, _ rgba: UInt32) -> HighlightSpan {
        HighlightSpan(range: range, rgba: rgba)
    }
}

public struct FrameTheme: Equatable, Sendable {
    public var background: UInt32
    public var gutterBackground: UInt32
    public var currentLine: UInt32
    public var selection: UInt32
    public var foreground: UInt32
    public var gutterForeground: UInt32
    public var caret: UInt32
    public var foldBackground: UInt32
    public var foldPlaceholder: UInt32

    public init(
        background: UInt32, gutterBackground: UInt32, currentLine: UInt32,
        selection: UInt32, foreground: UInt32, gutterForeground: UInt32,
        caret: UInt32, foldBackground: UInt32, foldPlaceholder: UInt32
    ) {
        self.background = background
        self.gutterBackground = gutterBackground
        self.currentLine = currentLine
        self.selection = selection
        self.foreground = foreground
        self.gutterForeground = gutterForeground
        self.caret = caret
        self.foldBackground = foldBackground
        self.foldPlaceholder = foldPlaceholder
    }
    public static let `default` = FrameTheme(
        background: 0x282A_36FF, gutterBackground: 0x2122_2CFF, currentLine: 0x4447_5AFF,
        selection: 0xBD93_F966, foreground: 0xF8F8_F2FF, gutterForeground: 0x6272_A4FF,
        caret: 0xF8F8_F2FF, foldBackground: 0x4447_5AFF, foldPlaceholder: 0x6272_A4FF)
}

/// A viewport-visible document range whose cluster shaped through a
/// fallback CoreText face instead of the primary `CTFont`. Direct frame
/// output omits those glyphs so the primary-font atlas never rasterizes a
/// fallback font's glyph id; the app must render them through a per-face
/// atlas (production cutover follow-up).
public struct FrameFallbackSpan: Equatable, Sendable {
    public var range: Range<Int>
    public var glyphIDs: [UInt32]

    public init(range: Range<Int>, glyphIDs: [UInt32]) {
        self.range = range
        self.glyphIDs = glyphIDs
    }
}

/// Result of the direct CoreText frame path: an encodable primary-font
/// `EncodedFrame` plus any viewport-visible fallback-face spans that were
/// withheld rather than painted through the wrong font.
public struct CoreTextFrameResult: Equatable {
    public var frame: EncodedFrame
    public var unsupportedFallbackSpans: [FrameFallbackSpan]

    public init(frame: EncodedFrame, unsupportedFallbackSpans: [FrameFallbackSpan]) {
        self.frame = frame
        self.unsupportedFallbackSpans = unsupportedFallbackSpans
    }

    public var hasUnsupportedFallback: Bool { !unsupportedFallbackSpans.isEmpty }
}

private struct HighlightSweep {
    var candidates: [HighlightSpan]
    var next = 0
    var stack: [HighlightSpan] = []
    var lastOffset: Int?

    init(spans: [HighlightSpan], frameStart: Int, frameEnd: Int) {
        // Spans are sorted by start; partition point for start < frameEnd.
        var lo = 0
        var hi = spans.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if spans[mid].range.lowerBound < frameEnd { lo = mid + 1 } else { hi = mid }
        }
        candidates = spans[..<lo].filter { $0.range.upperBound > frameStart }
    }

    mutating func colorAt(_ offset: Int) -> UInt32? {
        if let last = lastOffset, offset < last {
            next = 0
            stack.removeAll(keepingCapacity: true)
        }
        lastOffset = offset
        while next < candidates.count && candidates[next].range.lowerBound <= offset {
            stack.append(candidates[next])
            next += 1
        }
        while let top = stack.last, offset >= top.range.upperBound {
            stack.removeLast()
        }
        return stack.last?.rgba
    }
}

struct FoldRowInfo: Equatable {
    var hiddenLines: Int
    var level: UInt32
}

struct VisibleRow {
    var row: Int
    var logicalLine: Int
    var segment: Segment?
    var laid: LaidOutLine
    var lineStartChar: Int
    var lineCharCount: Int
    var visibleIndex: Int
    var fold: FoldRowInfo?

    func charRange() -> Range<Int> {
        if let seg = segment {
            let text = laid.text
            let b0 = min(max(0, seg.byteRange.lowerBound), text.utf8.count)
            let b1 = min(max(b0, seg.byteRange.upperBound), text.utf8.count)
            let bytes = Array(text.utf8)
            let start = String(decoding: bytes[0..<b0], as: UTF8.self).unicodeScalars.count
            let end = String(decoding: bytes[0..<b1], as: UTF8.self).unicodeScalars.count
            return start..<end
        }
        return 0..<laid.sourceCharCount
    }
    func segmentOriginX() -> Float { laid.xForColumn(charRange().lowerBound) }
    func indentX() -> Float { segment.map { Float($0.indentWidth) } ?? 0 }
    var isLineStart: Bool { segment.map { $0.byteRange.lowerBound == 0 } ?? true }
    var isLineEnd: Bool {
        guard let seg = segment else { return true }
        let _ = seg
        return charRange().upperBound == lineCharCount
    }
}

func stripTerminator(_ line: String) -> String {
    if line.hasSuffix("\r\n") { return String(line.dropLast(2)) }
    if line.hasSuffix("\n") || line.hasSuffix("\r") { return String(line.dropLast()) }
    return line
}

/// Scalar-correct terminator stripping for the additive overlay path
/// (Swift grapheme `dropLast(2)` would also drop the preceding character
/// for CRLF, since CRLF is one grapheme cluster). The legacy `stripTerminator`
/// above stays byte-identical for the old frame path.
func stripTerminatorScalars(_ line: String) -> String {
    if line.hasSuffix("\r\n") {
        return String(line.unicodeScalars.dropLast(2))
    }
    if line.hasSuffix("\n") || line.hasSuffix("\r") {
        return String(line.unicodeScalars.dropLast(1))
    }
    return line
}

func sanitizeWidth(_ w: Float) -> Float {
    w.isFinite && w > 0 ? w : 0
}

func shapePrefixChars(_ textWidth: Float, _ advance: Float) -> Int {
    if !advance.isFinite || advance <= 0 || !textWidth.isFinite || textWidth < 0 { return Int.max }
    let ratio = textWidth / advance
    // Swift's Int(Float) traps outside Int range; Rust's `as usize` cast
    // saturates. Clamp before converting so absurd finite widths (1e30)
    // behave like the Rust saturating cast.
    if !ratio.isFinite || ratio >= Float(Int.max / 8) { return Int.max }
    let cols = Int(ceil(ratio))
    let raw = cols <= Int.max / 8 ? cols * 8 : Int.max
    let plus = raw <= Int.max - 64 ? raw + 64 : Int.max
    return max(1024, plus)
}

func clipToPrefix(_ line: String, _ maxChars: Int) -> String {
    if maxChars == Int.max { return line }
    let scalars = Array(line.unicodeScalars)
    if scalars.count <= maxChars { return line }
    return String(String.UnicodeScalarView(scalars[0..<maxChars]))
}

/// Concrete per-frame line source (architecture §4.4/§6.2). The frame
/// builder is generic over this closed pair, so the default scalar-id
/// MonospaceShaper path and the direct CGGlyph CoreText path both dispatch
/// statically with no `any Shaper` existential in the per-row loop.
protocol FrameLineSource {
    var charAdvance: Float { get }
    var isCoreText: Bool { get }
    var fontKey: FontKey { get }
    var fontIdentity: UInt64 { get }
    var pointSize: Float { get }
    var ctFont: CTFont? { get }
    func metrics() -> FontMetrics
    func layout(_ line: String) -> LaidOutLine
}

struct MonospaceFrameSource: FrameLineSource {
    let shaper: MonospaceShaper
    let cache: LayoutCache
    let font: FontKey
    let fontSize: Float
    let charAdvance: Float

    var isCoreText: Bool { false }
    var fontKey: FontKey { font }
    var fontIdentity: UInt64 { 0 }
    var pointSize: Float { fontSize }
    var ctFont: CTFont? { nil }

    init(shaper: MonospaceShaper, cache: LayoutCache, fontSize: Float) {
        self.shaper = shaper
        self.cache = cache
        self.font = FontKey.monospace()
        self.fontSize = fontSize
        self.charAdvance = shaper.charAdvance(size: fontSize)
    }

    func metrics() -> FontMetrics {
        shaper.fontMetrics(font, size: fontSize)
    }

    func layout(_ line: String) -> LaidOutLine {
        cache.layout(line, font: font, size: fontSize, shaper: shaper)
    }
}

struct CoreTextFontCacheEntry {
    let font: CTFont
    let advance: Float
    let fontMetrics: FontMetrics
    let fontSize: Float
}

struct CoreTextFrameSource: FrameLineSource {
    let shaper: CoreTextMonospaceShaper
    let font: CTFont
    let fontKey: FontKey
    let fontIdentity: UInt64
    let fontSize: Float
    let charAdvance: Float
    let metricsValue: FontMetrics
    let cache: LayoutCache

    var isCoreText: Bool { true }
    var pointSize: Float { fontSize }
    var ctFont: CTFont? { font }

    func metrics() -> FontMetrics {
        metricsValue
    }

    func layout(_ line: String) -> LaidOutLine {
        cache.layoutCoreText(
            line,
            font: fontKey,
            size: fontSize,
            shaper: shaper,
            ctFont: font,
            advancePerColumn: charAdvance)
    }
}

extension Editor {
    public var highlights: [HighlightSpan] {
        get { storedHighlights }
        set { storedHighlights = newValue }
    }

    public func setHighlights(_ spans: [HighlightSpan]) {
        var s = spans
        s.sort { a, b in
            if a.range.lowerBound != b.range.lowerBound {
                return a.range.lowerBound < b.range.lowerBound
            }
            return a.range.upperBound < b.range.upperBound
        }
        storedHighlights = s
    }

    public func clearHighlights() { storedHighlights.removeAll() }

    /// Default Monospace advance until a frame renders; afterwards the last
    /// rendered frame's active context advance (CoreText or Monospace).
    public var gutterWidth: Float {
        gutterWidth(charAdvance: activeLayoutContext.charAdvance)
    }

    func gutterWidth(charAdvance: Float) -> Float {
        if !config.showGutter { return 0 }
        var digits = 1
        var n = buffer.lineCount
        while n >= 10 {
            digits += 1
            n /= 10
        }
        return Float(digits + 2) * charAdvance
    }

    var charAdvance: Float { shaper.charAdvance(size: fontSize) }

    public func frame(_ viewport: Viewport) -> EncodedFrame {
        frameWithTheme(viewport, theme: .default)
    }

    public func encodeFrame(_ viewport: Viewport) throws -> [UInt8] {
        try encode(frame(viewport))
    }

    public func frameWithTheme(_ viewport: Viewport, theme: FrameTheme) -> EncodedFrame {
        // `config.tabWidth` is authoritative for the default frame source.
        // `Editor.shaper` is fixed at construction, so synchronize it here
        // (invalidating the Monospace layout cache whose key does not include
        // shaper tab width) before shaping. Unchanged tab width leaves the
        // shaper/cache untouched, keeping default frames byte-identical.
        let tabWidth = max(1, config.tabWidth)
        if shaper.tabWidth != tabWidth {
            shaper = shaper.withTabWidth(tabWidth)
            cache.clear()
            invalidateWrapGeneration()
        }
        let source = MonospaceFrameSource(
            shaper: shaper, cache: cache, fontSize: fontSize)
        return buildFrame(viewport, theme: theme, source: source).frame
    }

    /// Direct CoreText frame path for architecture §4.4/§6.1–6.2. The
    /// supplied CTFont is authoritative for glyph ids, advances, and
    /// metrics; `fontKey` only identifies the face for layout cache keys.
    /// Fallback-face glyphs are withheld and reported via
    /// `frameWithCoreTextResult` so they are never rendered through the
    /// primary font's atlas.
    public func frameWithCoreText(
        _ viewport: Viewport,
        font: CTFont,
        theme: FrameTheme = .default,
        fontKey: FontKey = .monospace(),
        perFaceGlyphs: Bool = false
    ) -> EncodedFrame {
        frameWithCoreTextResult(
            viewport, font: font, theme: theme, fontKey: fontKey,
            perFaceGlyphs: perFaceGlyphs
        ).frame
    }

    /// Direct CoreText frame result. With `perFaceGlyphs == false` (the
    /// default/legacy behavior) fallback-face glyphs are withheld and
    /// reported in `unsupportedFallbackSpans`. With `perFaceGlyphs == true`
    /// fallback glyphs are emitted with their real CGGlyph ids, positions,
    /// and per-glyph `EncodedGlyph.faceIdentity`; no unsupported span is
    /// reported for a glyph whose face identity is carried.
    public func frameWithCoreTextResult(
        _ viewport: Viewport,
        font: CTFont,
        theme: FrameTheme = .default,
        fontKey: FontKey = .monospace(),
        perFaceGlyphs: Bool = false
    ) -> CoreTextFrameResult {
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
        let built = buildFrame(
            viewport, theme: theme, source: source,
            perFaceGlyphs: perFaceGlyphs)
        return CoreTextFrameResult(
            frame: built.frame, unsupportedFallbackSpans: built.fallbackSpans)
    }

    /// Convenience resolving `fontKey` at `editor.fontSize` through the
    /// concrete CoreText shaper before using the direct frame path.
    public func frameWithCoreText(
        _ viewport: Viewport,
        fontKey: FontKey,
        theme: FrameTheme = .default,
        perFaceGlyphs: Bool = false
    ) -> EncodedFrame {
        let shaper = ensureCoreTextShaper()
        let font = shaper.resolvedFont(fontKey, size: fontSize)
        return frameWithCoreText(
            viewport, font: font, theme: theme, fontKey: fontKey,
            perFaceGlyphs: perFaceGlyphs)
    }

    /// Production cutover follow-up: this still allocates row/primitive
    /// arrays per frame; benchmark and device profile before claiming
    /// zero-allocation or frame-budget numbers.
    private func buildFrame<S: FrameLineSource>(
        _ viewport: Viewport,
        theme: FrameTheme,
        source: S,
        perFaceGlyphs: Bool = false
    ) -> (frame: EncodedFrame, fallbackSpans: [FrameFallbackSpan]) {
        let sanitized = Viewport(
            firstRow: max(0, viewport.firstRow),
            rowCount: max(0, viewport.rowCount),
            widthPoints: sanitizeWidth(viewport.widthPoints))
        let metrics = source.metrics()
        let lineHeight = metrics.lineHeight
        let advance = source.charAdvance
        let width = sanitized.widthPoints
        let gutterW = gutterWidth(charAdvance: advance)
        let textWidth = max(0, width - gutterW)
        ensureWrapMap(textWidth: textWidth, charAdvance: advance)
        let prefixChars = shapePrefixChars(textWidth, advance)
        refreshDisplayCache()
        let rows = visibleRows(sanitized, source: source, prefixChars: prefixChars)
        let cursorLine = self.currentCursorLine()
        let info = buildFrameInfo(sanitized, rows)
        let currentFoldVersion = foldState.version
        display.lastFrameAnchorLine = info.firstLogicalLine
        display.lastFrameFoldVersion = currentFoldVersion
        display.lastFrameInfo = info
        // Record the active layout context for display/hit-test/gutter
        // helpers after this frame. This is bookkeeping only: it does not
        // alter frame primitives, so the default Monospace path stays
        // byte-identical.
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

        let rowCount = sanitized.rowCount
        let frameHeight = Float(rowCount) * lineHeight
        var fallbackSpans: [FrameFallbackSpan] = []
        var primitives: [EncodedPrimitive] = []
        primitives.append(.rect(x: 0, y: 0, w: width, h: frameHeight, rgba: theme.background))
        if gutterW > 0 {
            primitives.append(
                .rect(x: 0, y: 0, w: gutterW, h: frameHeight, rgba: theme.gutterBackground))
        }
        if let cursorLine = cursorLine {
            for (slot, row) in rows.enumerated() where row.logicalLine == cursorLine {
                primitives.append(
                    .rect(
                        x: gutterW, y: Float(slot) * lineHeight, w: textWidth, h: lineHeight,
                        rgba: theme.currentLine))
            }
        }
        for (slot, row) in rows.enumerated() where row.fold != nil {
            primitives.append(
                .rect(
                    x: gutterW, y: Float(slot) * lineHeight, w: textWidth, h: lineHeight,
                    rgba: theme.foldBackground))
        }
        // selections
        for sel in selections.asSlice where sel.start < sel.end {
            for (slot, row) in rows.enumerated() {
                let lineRange = row.lineStartChar..<(row.lineStartChar + row.lineCharCount)
                let seg = row.charRange()
                let globalStart = lineRange.lowerBound + seg.lowerBound
                let globalEnd = lineRange.lowerBound + seg.upperBound
                let segGlobal = globalStart..<globalEnd
                let lo = max(sel.start, segGlobal.lowerBound)
                let hi = min(sel.end, segGlobal.upperBound)
                let coversHidden = row.fold != nil && selectionCoversHidden(sel, row)
                if lo >= hi {
                    if coversHidden && textWidth > 0 {
                        primitives.append(
                            .rect(
                                x: gutterW, y: Float(slot) * lineHeight, w: textWidth,
                                h: lineHeight, rgba: theme.selection))
                    }
                    continue
                }
                let x1 =
                    row.indentX()
                    + (row.laid.xForColumn(lo - lineRange.lowerBound) - row.segmentOriginX())
                let x2 =
                    row.indentX()
                    + (row.laid.xForColumn(hi - lineRange.lowerBound) - row.segmentOriginX())
                let vx1 = max(0, min(x1, textWidth))
                let vx2 = coversHidden ? textWidth : max(0, min(x2, textWidth))
                if vx2 > vx1 {
                    primitives.append(
                        .rect(
                            x: gutterW + vx1, y: Float(slot) * lineHeight, w: vx2 - vx1,
                            h: lineHeight, rgba: theme.selection))
                }
            }
        }
        let frameStart = rows.first?.lineStartChar ?? 0
        let frameEnd = rows.last.map { $0.lineStartChar + $0.laid.sourceCharCount } ?? 0
        var sweep = HighlightSweep(
            spans: storedHighlights, frameStart: frameStart, frameEnd: frameEnd)
        let clipX = textWidth + advance
        let gutterCursorLine = primarySelection.map {
            buffer.lineOfChar(min($0.head, buffer.lenChars))
        }
        let cursorVisibleIndex = gutterCursorLine.map { visibleLogicalIndex($0) }
        for (slot, row) in rows.enumerated() {
            let y = Float(slot) * lineHeight
            pushTextRuns(
                &primitives, row: row, sweep: &sweep,
                gutterW: gutterW, clipX: clipX, baselineY: y + metrics.ascent,
                fallbackSpans: &fallbackSpans, theme: theme,
                perFaceGlyphs: perFaceGlyphs)
            if row.fold != nil && row.isLineEnd {
                pushFoldSuffix(
                    &primitives, row: row, gutterW: gutterW, textWidth: textWidth,
                    clipX: clipX, baselineY: y + metrics.ascent, source: source,
                    theme: theme, perFaceGlyphs: perFaceGlyphs)
            }
            if gutterW > 0 && row.isLineStart {
                pushLineNumber(
                    &primitives, row: row, cursorVisibleIndex: cursorVisibleIndex,
                    gutterW: gutterW, baselineY: y + metrics.ascent, source: source,
                    theme: theme, perFaceGlyphs: perFaceGlyphs)
            }
        }
        primitives.append(
            contentsOf: caretPrimitives(
                rows, gutterW: gutterW, lineHeight: lineHeight, rgba: theme.caret))
        return (
            EncodedFrame(
                damage: [DamageRect(x: 0, y: 0, w: width, h: frameHeight)],
                primitives: primitives),
            fallbackSpans
        )
    }

    private func selectionCoversHidden(_ sel: Selection, _ row: VisibleRow) -> Bool {
        guard let fold = row.fold else { return false }
        let lineCount = buffer.lineCount
        let startLine = row.logicalLine + 1
        if startLine >= lineCount || fold.hiddenLines == 0 { return false }
        let endLine = min(row.logicalLine + fold.hiddenLines, lineCount - 1)
        let hiddenStart = buffer.lineStartChar(startLine)
        let hiddenEnd =
            endLine + 1 < lineCount ? buffer.lineStartChar(endLine + 1) : buffer.lenChars
        return sel.start < hiddenEnd && sel.end > hiddenStart
    }

    func buildFrameInfo(_ viewport: Viewport, _ rows: [VisibleRow]) -> FrameInfo {
        let map = displayMap()
        let total = map.totalDisplayRows()
        let totalLogical = buffer.lineCount
        let firstRow = min(viewport.firstRow, total)
        let currentFoldVersion = foldState.version
        let anchored: Int
        if let prevVersion = display.lastFrameFoldVersion, prevVersion != currentFoldVersion,
            let line = display.lastFrameAnchorLine
        {
            let a: Int
            if line < totalLogical {
                a = map.displayRowForLine(line) ?? max(0, total - 1)
            } else {
                a = max(0, total - 1)
            }
            anchored = min(a, max(0, total - 1))
        } else {
            anchored = firstRow
        }
        let rowInfo: [FrameRowInfo] = rows.map { row in
            FrameRowInfo(
                displayRow: row.row, logicalLine: row.logicalLine,
                fold: row.fold.map {
                    FrameFoldInfo(
                        hiddenLines: $0.hiddenLines, level: $0.level,
                        endLine: row.logicalLine + $0.hiddenLines)
                })
        }
        var info = FrameInfo()
        info.firstRow = firstRow
        info.rowCount = rows.count
        info.totalDisplayRows = total
        info.totalLogicalLines = totalLogical
        info.firstLogicalLine = rows.first?.logicalLine
        info.lastLogicalLine = rows.last?.logicalLine
        info.anchoredFirstRow = anchored
        info.rows = rowInfo
        return info
    }

    func visibleRows<S: FrameLineSource>(
        _ viewport: Viewport,
        source: S,
        prefixChars: Int,
        scalarCorrectTerminators: Bool = false
    ) -> [VisibleRow] {
        let first = viewport.firstRow
        let want = viewport.rowCount
        if want <= 0 { return [] }
        let hasHidden = !foldState.hiddenLines.isEmpty
        var specs:
            [(row: Int, line: Int, segment: Segment?, visibleIndex: Int, fold: FoldRowInfo?)] = []
        if let map = wrapMap {
            let display = displayMap()
            let total = display.totalDisplayRows()
            let firstClamped = min(first, total)
            let end = min(firstClamped + want, total)
            if firstClamped >= end { return [] }
            var displayRow = firstClamped
            var line = 0
            // Find starting raw row / logical line.
            if let raw = display.rawWrapRowForDisplayRow(firstClamped), let l = map.lineForRow(raw)
            {
                line = l
            } else {
                line = display.logicalLineForDisplayRow(firstClamped) ?? 0
            }
            var rawBegin = display.rawWrapRowForDisplayRow(firstClamped) ?? 0
            while line < buffer.lineCount && displayRow < end {
                if let idx = display.hiddenRangeIndex(line) {
                    line = min(display.hidden[idx].upperBound, buffer.lineCount)
                    rawBegin = wrapRowStartLocal(map, line, buffer.lineCount)
                    continue
                }
                guard let range = map.rowRangeForLine(line) else { break }
                let from = max(rawBegin, range.lowerBound)
                let fold = foldState.isClosedHeader(line).map {
                    FoldRowInfo(hiddenLines: $0.endRow - $0.startRow, level: $0.level)
                }
                let vis = display.visibleLineIndex(line)
                var raw = from
                while raw < range.upperBound && displayRow < end {
                    specs.append((displayRow, line, map.segment(raw), vis, fold))
                    raw += 1
                    displayRow += 1
                }
                rawBegin = 0
                line += 1
            }
        } else if hasHidden {
            let display = displayMap()
            let total = display.totalDisplayRows()
            let firstClamped = min(first, total)
            let end = min(firstClamped + want, total)
            if firstClamped >= end { return [] }
            var drow = firstClamped
            while drow < end {
                guard let line = display.logicalLineForDisplayRow(drow) else { break }
                let fold = foldState.isClosedHeader(line).map {
                    FoldRowInfo(hiddenLines: $0.endRow - $0.startRow, level: $0.level)
                }
                specs.append((drow, line, nil, drow, fold))
                drow += 1
            }
        } else {
            let end = min(first + want, buffer.lineCount)
            if first < end {
                for line in first..<end {
                    specs.append((line, line, nil, line, nil))
                }
            }
        }
        var rows: [VisibleRow] = []
        rows.reserveCapacity(specs.count)
        for spec in specs {
            let raw = buffer.line(spec.line)
            let stripped =
                scalarCorrectTerminators
                ? stripTerminatorScalars(raw) : stripTerminator(raw)
            let shapeText: String
            if let seg = spec.segment {
                let bytes = Array(stripped.utf8)
                let b = min(seg.byteRange.upperBound, bytes.count)
                shapeText = String(decoding: bytes[0..<b], as: UTF8.self)
            } else {
                shapeText = clipToPrefix(stripped, prefixChars)
            }
            let laid = source.layout(shapeText)
            rows.append(
                VisibleRow(
                    row: spec.row, logicalLine: spec.line, segment: spec.segment,
                    laid: laid, lineStartChar: buffer.lineStartChar(spec.line),
                    lineCharCount: stripped.unicodeScalars.count,
                    visibleIndex: spec.visibleIndex, fold: spec.fold))
        }
        return rows
    }

    private func pushTextRuns(
        _ primitives: inout [EncodedPrimitive],
        row: VisibleRow,
        sweep: inout HighlightSweep,
        gutterW: Float,
        clipX: Float,
        baselineY: Float,
        fallbackSpans: inout [FrameFallbackSpan],
        theme: FrameTheme,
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
                    let globalStart = row.lineStartChar + cluster.charRange.lowerBound
                    let globalEnd = row.lineStartChar + cluster.charRange.upperBound
                    let globalRange = globalStart..<globalEnd
                    if var last = fallbackSpans.last, last.range == globalRange {
                        last.glyphIDs.append(glyph.glyphId)
                        fallbackSpans[fallbackSpans.count - 1] = last
                    } else {
                        fallbackSpans.append(
                            FrameFallbackSpan(range: globalRange, glyphIDs: [glyph.glyphId]))
                    }
                    continue
                }
            } else {
                carriedIdentity = nil
            }
            if glyph.glyphId == 0 || glyph.glyphId == 0xFFFF { continue }
            let global = row.lineStartChar + cluster.charRange.lowerBound
            let rgba = sweep.colorAt(global) ?? theme.foreground
            if var last = runs.last, last.rgba == rgba {
                last.glyphs.append(
                    EncodedGlyph(
                        glyphID: glyph.glyphId, dx: dxAbs - last.origin, dy: 0,
                        faceIdentity: carriedIdentity))
                runs[runs.count - 1] = last
            } else {
                runs.append(
                    (
                        rgba, dxAbs,
                        [
                            EncodedGlyph(
                                glyphID: glyph.glyphId, dx: 0, dy: 0,
                                faceIdentity: carriedIdentity)
                        ]
                    ))
            }
        }
        for run in runs where !run.glyphs.isEmpty {
            primitives.append(
                .glyphRun(
                    x: gutterW + run.origin, y: baselineY,
                    rgba: run.rgba, glyphs: run.glyphs))
        }
    }

    private func pushFoldSuffix<S: FrameLineSource>(
        _ primitives: inout [EncodedPrimitive],
        row: VisibleRow,
        gutterW: Float,
        textWidth: Float,
        clipX: Float,
        baselineY: Float,
        source: S,
        theme: FrameTheme,
        perFaceGlyphs: Bool
    ) {
        guard let fold = row.fold else { return }
        if textWidth <= 0 && clipX <= 0 { return }
        let suffix = "  ... \(fold.hiddenLines) line\(fold.hiddenLines == 1 ? "" : "s")"
        let laid = source.layout(suffix)
        let textEndX = row.indentX() + (row.laid.width - row.segmentOriginX())
        let glyphs = laid.glyphs.prefix { textEndX + $0.x < clipX }
            .compactMap { glyph -> EncodedGlyph? in
                frameEncodedGlyph(
                    glyph, dx: glyph.x, dy: 0, perFaceGlyphs: perFaceGlyphs)
            }
        if !glyphs.isEmpty {
            primitives.append(
                .glyphRun(
                    x: gutterW + textEndX, y: baselineY,
                    rgba: theme.foldPlaceholder, glyphs: Array(glyphs)))
        }
    }

    func gutterNumberText(_ line: Int, _ visibleIndex: Int, _ cursorVisibleIndex: Int?) -> String {
        if !config.relativeLineNumbers { return String(line + 1) }
        let cursorLine =
            primarySelection.map { buffer.lineOfChar(min($0.head, buffer.lenChars)) } ?? line
        if line == cursorLine {
            return config.absoluteLineNumbers ? String(line + 1) : "0"
        }
        let cv = cursorVisibleIndex ?? visibleIndex
        return String(abs(visibleIndex - cv))
    }

    private func pushLineNumber<S: FrameLineSource>(
        _ primitives: inout [EncodedPrimitive],
        row: VisibleRow,
        cursorVisibleIndex: Int?,
        gutterW: Float,
        baselineY: Float,
        source: S,
        theme: FrameTheme,
        perFaceGlyphs: Bool
    ) {
        let number = gutterNumberText(row.logicalLine, row.visibleIndex, cursorVisibleIndex)
        let laid = source.layout(number)
        let pad = source.charAdvance * 0.5
        let x = max(0, gutterW - pad - laid.width)
        let glyphs = laid.glyphs.compactMap { glyph -> EncodedGlyph? in
            frameEncodedGlyph(
                glyph, dx: glyph.x, dy: 0, perFaceGlyphs: perFaceGlyphs)
        }
        if !glyphs.isEmpty {
            primitives.append(
                .glyphRun(x: x, y: baselineY, rgba: theme.gutterForeground, glyphs: glyphs))
        }
    }

    private func caretPrimitives(
        _ rows: [VisibleRow], gutterW: Float, lineHeight: Float, rgba: UInt32
    ) -> [EncodedPrimitive] {
        var out: [EncodedPrimitive] = []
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
            let x = gutterW + row.indentX() + (row.laid.xForColumn(colInLine) - originX)
            out.append(.caret(x: x, y: Float(slot) * lineHeight, h: lineHeight, rgba: rgba))
        }
        return out
    }

    func currentCursorLine() -> Int? {
        guard let sel = selections.asSlice.last else { return nil }
        return buffer.lineOfChar(min(sel.head, buffer.lenChars))
    }
}

private func wrapRowStartLocal(_ map: WrapMap, _ line: Int, _ lineCount: Int) -> Int {
    if line >= lineCount { return map.rowCount }
    return map.rowRangeForLine(line)?.lowerBound ?? map.rowCount
}

/// Converts a shaped glyph to a frame glyph for auxiliary text (gutter
/// numbers, fold suffix/indicator). Legacy/primary-only mode emits only
/// primary glyphs; opt-in per-face mode also carries fallback glyphs whose
/// resolved face identity is available.
func frameEncodedGlyph(
    _ glyph: Glyph,
    dx: Float,
    dy: Float,
    perFaceGlyphs: Bool
) -> EncodedGlyph? {
    if glyph.glyphId == 0 || glyph.glyphId == 0xFFFF { return nil }
    if glyph.face != .primary {
        guard perFaceGlyphs, let identity = glyph.faceIdentity else {
            return nil
        }
        return EncodedGlyph(
            glyphID: glyph.glyphId, dx: dx, dy: dy, faceIdentity: identity)
    }
    return EncodedGlyph(glyphID: glyph.glyphId, dx: dx, dy: dy)
}
