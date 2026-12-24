// Additive engine layout/hit-test facade for architecture §4.4 / §6.1–6.4 /
// §7 and UIKit cutover plan §2.7 item 8 (Stage U0-Layout).
//
// The facade speaks Unicode scalar offsets (Buffer.char offsets), matching
// `KestrelEditor.Editor` movements/folds and `KestrelBuffer.Buffer`, and
// uses KestrelText's width model (tabs to stops, wide/emoji 2 columns,
// combining clusters 0, midpoint snapping with ties downstream). The shell's
// `EditorFrameBuilder` used Swift `Character` indices; ASCII/tab fixtures
// match it exactly, while CRLF and non-ASCII cases follow the scalar/width
// contract documented here.
//
// Coordinate system: content coordinates with origin at the top-left of the
// scrollable content, shifted by `scrollOffset` into viewport coordinates
// (the same convention as `EditorFrameBuilder`). Default `EditorLayoutOptions`
// match the shell builder's content insets (top 10, left 14) and padded
// gutter; `.frame` matches the engine frame's zero-inset `(digits + 2) *
// advance` gutter.
//
// Wrapping/display rows follow the engine frame's wrap width (viewport width
// minus `Editor.gutterWidth`, using the active frame's advance) so
// `displayRowCount`/wrap maps stay consistent with the last rendered frame.
// Shell layout insets/padding affect caret/selection/hit-test coordinates,
// not the wrap segmentation. The additive overlay frame builder
// (`EditorFrameOverlay.swift`) uses this same wrap-width formula for both
// `.shell` and `.frame` options. Note that `activeLayoutContext.gutterWidth`
// and `.textWidth` describe the last rendered frame's actual primitive
// gutter/text area (shell padded/inset values after shell overlay frames);
// `Editor.gutterWidth` remains the frame-style wrap gauge.
//
// Allocations: `Buffer.line(_:)` returns a String, so any operation that
// touches a logical line (hit-testing, caret/selection geometry, content size,
// line access) allocates one String for each touched line. No method copies
// the whole document into a String. `splitLines()`/`selectionRects()` allocate
// arrays proportional to the lines/rows they return; wrapped-row scalar
// boundary lookup is one linear pass over the line (not per-segment rescan).
// `contentSize` is cached in a single slot keyed by buffer/fold/wrap/layout
// state. No benchmark claims are made here.
//
// Selection ranges snap scalar endpoints to grapheme cluster boundaries
// (CRLF scalar halves and combining clusters are one cluster: lower snaps to
// the cluster start, exclusive upper snaps to the cluster end) before
// terminator/fold/selection math. Collapsed/empty ranges keep their empty
// `selectionRects` result by design; the shell UITextInput adapter should
// emit a caret rect for a collapsed selection (`firstRect` and `caretRect`
// already do). Selections intersecting hidden lines of a closed fold emit
// header-row coverage: shell geometry paints the full viewport-fixed row
// (EditorFrameBuilder parity), while `.frame` geometry starts mid-header
// selections at the selected header column clipped to the text area and
// extends to the right edge (engine Frame.swift parity); hidden-only coverage
// paints the full row in both.
//
// `reseed(_:)` keeps the last rendered frame's font/advance/viewport metrics
// (the view layout context is independent of the document); `bufferEpoch` and
// wrap/fold versions invalidate display and content-size caches for the new
// buffer. For shell parity in U1, map `theme.showLineNumbers` to
// `EditorLayoutOptions.showGutter` (or the `layoutGutterWidth(showGutter:)`
// argument); `nil` follows `EditorConfig.showGutter`. `showGutter` only gates
// the layout gutter/inset used by caret, selection, and hit-test coordinates:
// wrap-map width always follows the last rendered frame's gutter
// (`Editor.gutterWidth`, i.e. `viewportWidth - frameGutterWidth`) so display
// rows stay consistent with the rendered frame even when shell options hide
// the gutter. U1 should therefore pass `theme.showLineNumbers` to options and
// keep the render viewport/frame geometry aligned with the selected options.

import CoreGraphics
import CoreText
import Foundation
import KestrelBuffer
import KestrelText

/// Metrics and identity of the last rendered frame's layout, stored on
/// `Editor` by `frameWithTheme`/`frameWithCoreText`. Before any frame renders,
/// `Editor.activeLayoutContext` returns the default MonospaceShaper context
/// from the current `EditorConfig` (viewport width 0). The default
/// `frameWithTheme` path synchronizes `Editor.shaper.tabWidth` to
/// `config.tabWidth` (clearing the layout cache when it changed), so the
/// rendered default frame, active context, `expandedLine`, and hit-testing
/// agree. Changing `config.tabWidth` updates the effective tab width for
/// wrap/display queries while retaining the last frame's font advance until
/// another frame renders; rendering a default frame switches the context back
/// to Monospace, and a CoreText frame makes that `CTFont` authoritative.
public struct EditorLayoutContext: Equatable, Sendable {
    /// True when the last rendered frame used the direct CoreText path.
    public var isCoreText: Bool
    /// Face key supplied for the frame (`.monospace()` for default frames).
    public var fontKey: FontKey
    /// `CoreTextMonospaceShaper.fontIdentity(for:)` for CoreText frames; 0
    /// for default Monospace frames.
    public var fontIdentity: UInt64
    /// Sanitized point size of the frame's font.
    public var fontSize: Float
    /// Advance of one display column in points.
    public var charAdvance: Float
    /// Tab stop width in columns (minimum 1).
    public var tabWidth: Int
    /// Font ascent/descent and their sum in points.
    public var ascent: Float
    public var descent: Float
    public var lineHeight: Float
    /// Sanitized viewport width/row count of the last frame.
    public var viewportWidth: Float
    public var viewportRowCount: Int
    /// Gutter width of the last rendered frame: frame-style
    /// `(digits + 2) * charAdvance` (or 0) for legacy/default requests, or
    /// the overlay request's style (for example shell padded gutter) after
    /// `Editor.frame(EditorFrameRequest)`.
    public var gutterWidth: Float
    /// Text-area width of the last rendered frame:
    /// `max(0, viewportWidth - gutterWidth)` for legacy/default requests,
    /// or `max(0, viewportWidth - contentInsetLeft - gutterWidth)` for
    /// overlay requests with left insets.
    public var textWidth: Float

    public init(
        isCoreText: Bool, fontKey: FontKey, fontIdentity: UInt64, fontSize: Float,
        charAdvance: Float, tabWidth: Int, ascent: Float, descent: Float,
        lineHeight: Float, viewportWidth: Float, viewportRowCount: Int,
        gutterWidth: Float, textWidth: Float
    ) {
        self.isCoreText = isCoreText
        self.fontKey = fontKey
        self.fontIdentity = fontIdentity
        self.fontSize = fontSize
        self.charAdvance = charAdvance
        self.tabWidth = tabWidth
        self.ascent = ascent
        self.descent = descent
        self.lineHeight = lineHeight
        self.viewportWidth = viewportWidth
        self.viewportRowCount = viewportRowCount
        self.gutterWidth = gutterWidth
        self.textWidth = textWidth
    }
}

/// Gutter geometry policy for the layout facade.
public enum EditorGutterStyle: Equatable, Sendable {
    /// Engine frame gutter: `(digits + 2) * advance` (two advance columns of
    /// padding), matching `Editor.gutterWidth` and frame primitives.
    case frame
    /// Shell builder gutter: `digits * advance + 2 * max(minimumPadding,
    /// advance * ratio)` (defaults 6pt minimum, 0.75 advance ratio).
    case padded(minimumPadding: Float = 6, ratio: Float = 0.75)
}

/// Shell-compatible layout insets/gutter geometry. Defaults match
/// `EditorFrameBuilder()` (top 10, left 14, padded gutter); `.frame` matches
/// the engine frame's zero-inset coordinate system. `showGutter` overrides
/// `EditorConfig.showGutter` when non-nil; U1 should pass
/// `theme.showLineNumbers` here to match the shell builder's theme gate.
public struct EditorLayoutOptions: Equatable, Sendable {
    public var contentInsetTop: Float
    public var contentInsetLeft: Float
    public var gutterStyle: EditorGutterStyle
    public var showGutter: Bool?

    public init(
        contentInsetTop: Float = 10, contentInsetLeft: Float = 14,
        gutterStyle: EditorGutterStyle = .padded(),
        showGutter: Bool? = nil
    ) {
        self.contentInsetTop = contentInsetTop
        self.contentInsetLeft = contentInsetLeft
        self.gutterStyle = gutterStyle
        self.showGutter = showGutter
    }

    public static let shell = EditorLayoutOptions()
    public static let frame = EditorLayoutOptions(
        contentInsetTop: 0, contentInsetLeft: 0, gutterStyle: .frame)
}

/// Resolved geometry for a viewport width: active context, insets, layout
/// gutter, wrap width, and total display/logical counts.
public struct EditorLayoutGeometry: Equatable, Sendable {
    public var context: EditorLayoutContext
    public var options: EditorLayoutOptions
    public var viewportWidth: Float
    public var contentInsetTop: Float
    public var contentInsetLeft: Float
    /// Gutter width used for caret/selection/hit-test coordinates.
    public var gutterWidth: Float
    /// X coordinate of column 0 in content space (`contentInsetLeft + gutterWidth`).
    public var textLeftInset: Float
    /// Frame gutter width used for wrap/display-row width.
    public var wrapGutterWidth: Float
    /// Text width used by the wrap map (`max(0, viewportWidth - wrapGutterWidth)`).
    public var wrapWidth: Float
    public var lineHeight: Float
    public var charAdvance: Float
    public var totalDisplayRows: Int
    public var totalLogicalLines: Int

    public init(
        context: EditorLayoutContext, options: EditorLayoutOptions,
        viewportWidth: Float, contentInsetTop: Float, contentInsetLeft: Float,
        gutterWidth: Float, textLeftInset: Float, wrapGutterWidth: Float,
        wrapWidth: Float, lineHeight: Float, charAdvance: Float,
        totalDisplayRows: Int, totalLogicalLines: Int
    ) {
        self.context = context
        self.options = options
        self.viewportWidth = viewportWidth
        self.contentInsetTop = contentInsetTop
        self.contentInsetLeft = contentInsetLeft
        self.gutterWidth = gutterWidth
        self.textLeftInset = textLeftInset
        self.wrapGutterWidth = wrapGutterWidth
        self.wrapWidth = wrapWidth
        self.lineHeight = lineHeight
        self.charAdvance = charAdvance
        self.totalDisplayRows = totalDisplayRows
        self.totalLogicalLines = totalLogicalLines
    }
}

/// One logical line without its line terminator, in scalar offsets.
public struct EditorTextLine: Equatable, Sendable {
    /// Line content excluding the terminator.
    public var text: String
    /// Scalar offset of the first content scalar in the buffer.
    public var startCharIndex: Int
    /// Scalar offset just past the content (terminator excluded).
    public var endCharIndex: Int
    /// Terminator scalar count: 0 (EOF), 1 (LF/CR), or 2 (CRLF).
    public var terminatorLength: Int

    public init(
        text: String, startCharIndex: Int, endCharIndex: Int,
        terminatorLength: Int
    ) {
        self.text = text
        self.startCharIndex = startCharIndex
        self.endCharIndex = endCharIndex
        self.terminatorLength = terminatorLength
    }

    public var contentRange: Range<Int> { startCharIndex..<endCharIndex }
}

/// Result of hit-testing a viewport/content point.
public struct EditorHitTest: Equatable, Sendable {
    /// Nearest caret scalar index (midpoint snapping, ties downstream).
    public var charIndex: Int
    /// Visible logical line for the hit display row.
    public var logicalLine: Int
    /// Display row (fold + wrap aware, clamped to the document).
    public var displayRow: Int
    /// Rounded display column from the row's text origin (including any
    /// continuation indent), clamped at 0 (pointer cell convention).
    public var displayColumn: Int

    public init(
        charIndex: Int, logicalLine: Int, displayRow: Int, displayColumn: Int
    ) {
        self.charIndex = charIndex
        self.logicalLine = logicalLine
        self.displayRow = displayRow
        self.displayColumn = displayColumn
    }
}

/// Selection rectangle plus whether it contains the range's start/end.
public struct EditorSelectionRect: Equatable, Sendable {
    public var rect: CGRect
    public var containsStart: Bool
    public var containsEnd: Bool

    public init(rect: CGRect, containsStart: Bool, containsEnd: Bool) {
        self.rect = rect
        self.containsStart = containsStart
        self.containsEnd = containsEnd
    }
}

struct EditorLayoutContentSizeCacheKey: Equatable {
    var bufferVersion: UInt64
    var bufferEpoch: UInt64
    var wrapGeneration: UInt64
    var foldVersion: UInt64
    var lineCount: Int
    var showGutter: Bool
    var tabWidth: Int
    var widthBits: UInt32
    var advanceBits: UInt32
    var lineHeightBits: UInt32
    var options: EditorLayoutOptions
}

// MARK: - Sanitizers / small helpers

@inline(__always)
private func layoutFinite(_ value: Float) -> Float {
    value.isFinite ? value : 0
}

@inline(__always)
private func layoutWidth(_ value: Float) -> Float {
    value.isFinite && value > 0 ? value : 0
}

@inline(__always)
private func layoutPoint(_ point: CGPoint) -> CGPoint {
    CGPoint(
        x: point.x.isFinite ? point.x : 0,
        y: point.y.isFinite ? point.y : 0)
}

private func layoutDigits(_ value: Int) -> Int {
    var digits = 1
    var n = max(0, value)
    while n >= 10 { digits += 1; n /= 10 }
    return digits
}

private func layoutClampedFloor(_ value: Double, lower: Int, upper: Int) -> Int {
    if value.isNaN { return lower }
    if value <= Double(lower) { return lower }
    if value >= Double(upper) { return upper }
    return Int(floor(value))
}

private func layoutClampedCeil(_ value: Double, lower: Int, upper: Int) -> Int {
    if value.isNaN { return lower }
    if value <= Double(lower) { return lower }
    if value >= Double(upper) { return upper }
    return Int(ceil(value))
}

private func layoutSafeRoundedInt(_ value: Double) -> Int {
    guard value.isFinite else { return 0 }
    let limit = 1_000_000_000.0
    if value >= limit { return 1_000_000_000 }
    if value <= -limit { return -1_000_000_000 }
    return Int(value.rounded())
}

private func layoutStripTerminator(_ raw: String) -> (text: String, terminatorLength: Int) {
    var text = raw
    if text.hasSuffix("\r\n") {
        text.removeLast()
        return (text, 2)
    }
    if text.hasSuffix("\n") || text.hasSuffix("\r") {
        text.removeLast()
        return (text, 1)
    }
    return (text, 0)
}

/// Scalar offset corresponding to a UTF-8 byte offset within one line.
/// Segment boundaries are grapheme boundaries; an interior byte offset clamps
/// to the start of the scalar containing it.
private func layoutScalarOffset(_ text: String, byteOffset: Int) -> Int {
    let maxBytes = text.utf8.count
    let target = max(0, min(byteOffset, maxBytes))
    if target == 0 { return 0 }
    if target == maxBytes { return text.unicodeScalars.count }
    var bytes = 0
    var scalars = 0
    for scalar in text.unicodeScalars {
        let next = bytes + scalar.utf8.count
        if target < next { return scalars }
        bytes = next
        scalars += 1
    }
    return scalars
}

/// Batch scalar boundary lookup for sorted byte offsets in one line. One
/// linear pass over the line's scalars; interior byte offsets clamp to the
/// containing scalar's start, matching `layoutScalarOffset`.
private func layoutScalarOffsets(_ text: String, byteOffsets: [Int]) -> [Int] {
    guard !byteOffsets.isEmpty else { return [] }
    let maxBytes = text.utf8.count
    let targets = byteOffsets.map { max(0, min($0, maxBytes)) }
    var result = [Int](repeating: 0, count: targets.count)
    var targetIndex = 0
    while targetIndex < targets.count && targets[targetIndex] == 0 {
        result[targetIndex] = 0
        targetIndex += 1
    }
    if targetIndex >= targets.count { return result }
    var bytes = 0
    var scalars = 0
    for scalar in text.unicodeScalars {
        let next = bytes + scalar.utf8.count
        while targetIndex < targets.count && targets[targetIndex] < next {
            result[targetIndex] = scalars
            targetIndex += 1
        }
        bytes = next
        scalars += 1
        while targetIndex < targets.count && targets[targetIndex] == bytes {
            result[targetIndex] = scalars
            targetIndex += 1
        }
        if targetIndex >= targets.count { break }
    }
    while targetIndex < targets.count {
        result[targetIndex] = scalars
        targetIndex += 1
    }
    return result
}

/// Batch display-column lookup for sorted scalar offsets in one line,
/// matching `charOffsetToColumn` (cluster start columns; tabs to stops; wide
/// clusters 2; combining 0). One linear pass over the line.
private func layoutColumns(
    _ text: String, scalarOffsets: [Int], tabWidth: Int
) -> [Int] {
    guard !scalarOffsets.isEmpty else { return [] }
    let total = text.unicodeScalars.count
    let targets = scalarOffsets.map { max(0, min($0, total)) }
    var result = [Int](repeating: 0, count: targets.count)
    var targetIndex = 0
    while targetIndex < targets.count && targets[targetIndex] == 0 {
        result[targetIndex] = 0
        targetIndex += 1
    }
    if targetIndex >= targets.count { return result }
    if text.utf8.allSatisfy({ $0 < 0x80 }) {
        var scalar = 0
        var column = 0
        for byte in text.utf8 {
            if byte == 0x09 {
                column += tabWidth - (column % tabWidth)
            } else if byte > 0x1F && byte != 0x7F {
                column += 1
            }
            scalar += 1
            while targetIndex < targets.count && targets[targetIndex] <= scalar {
                result[targetIndex] = column
                targetIndex += 1
            }
            if targetIndex >= targets.count { break }
        }
        while targetIndex < targets.count {
            result[targetIndex] = column
            targetIndex += 1
        }
        return result
    }
    var scalar = 0
    var column = 0
    for character in text {
        let cluster = String(character)
        let count = cluster.unicodeScalars.count
        let next = scalar + count
        while targetIndex < targets.count && targets[targetIndex] < next {
            result[targetIndex] = column
            targetIndex += 1
        }
        if character == "\t" {
            column += tabWidth - (column % tabWidth)
        } else {
            column += graphemeWidth(cluster)
        }
        scalar = next
        while targetIndex < targets.count && targets[targetIndex] == scalar {
            result[targetIndex] = column
            targetIndex += 1
        }
        if targetIndex >= targets.count { break }
    }
    while targetIndex < targets.count {
        result[targetIndex] = column
        targetIndex += 1
    }
    return result
}

/// Scalar offset of the start of the grapheme cluster containing `offset`,
/// or `offset` itself when it is already on a cluster boundary. ASCII has
/// one scalar per cluster so the fast path is the identity.
private func layoutSnapScalarToClusterStart(_ text: String, _ offset: Int) -> Int {
    let total = text.unicodeScalars.count
    let target = max(0, min(offset, total))
    if target <= 0 || target >= total { return target }
    if text.utf8.allSatisfy({ $0 < 0x80 }) { return target }
    var scalar = 0
    for character in text {
        let cluster = String(character)
        let count = cluster.unicodeScalars.count
        if target > scalar && target < scalar + count { return scalar }
        scalar += count
        if scalar >= target { break }
    }
    return target
}

/// UTF-8 byte offset for a scalar offset within one line.
private func layoutByteOffset(_ text: String, scalarOffset: Int) -> Int {
    let total = text.unicodeScalars.count
    let target = max(0, min(scalarOffset, total))
    if target == 0 { return 0 }
    if target == total { return text.utf8.count }
    var bytes = 0
    var scalars = 0
    for scalar in text.unicodeScalars {
        if scalars >= target { break }
        bytes += scalar.utf8.count
        scalars += 1
    }
    return bytes
}

private func layoutIndentColumns(_ indentWidth: Double, advance: Float) -> Int {
    guard advance.isFinite, advance > 0, indentWidth.isFinite, indentWidth > 0 else { return 0 }
    return max(0, Int((indentWidth / Double(advance)).rounded()))
}

/// Midpoint-snapped scalar offset within a grapheme range of one line.
/// `targetColumn` is in line display columns; ties advance downstream
/// (`target < column + width / 2` breaks), matching `EditorFrameBuilder` and
/// `LaidOutLine.columnForX`.
private func layoutCharOffsetInLine(
    _ text: String,
    targetColumn: Double,
    tabWidth: Int,
    startScalar: Int = 0,
    endScalar: Int? = nil
) -> Int {
    let total = text.unicodeScalars.count
    let start = max(0, min(startScalar, total))
    let end = max(start, min(endScalar ?? total, total))
    var scalar = 0
    var column = 0.0
    // ASCII fast path: scalar offsets equal byte offsets, no per-character
    // String allocation (control chars are zero-width per the width model).
    if text.utf8.allSatisfy({ $0 < 0x80 }) {
        for byte in text.utf8 {
            let width: Double
            if byte == 0x09 {
                width = Double(tabWidth - (Int(column) % tabWidth))
            } else if byte <= 0x1F || byte == 0x7F {
                width = 0
            } else {
                width = 1
            }
            let nextScalar = scalar + 1
            if nextScalar <= start {
                scalar = nextScalar
                column += width
                continue
            }
            if scalar >= end { break }
            if targetColumn < column + width / 2 {
                return max(start, min(scalar, end))
            }
            column += width
            scalar = nextScalar
            if scalar >= end { return end }
        }
        return max(start, min(scalar, end))
    }
    for character in text {
        let cluster = String(character)
        let clusterScalars = cluster.unicodeScalars.count
        let nextScalar = scalar + clusterScalars
        let width: Double
        if character == "\t" {
            width = Double(tabWidth - (Int(column) % tabWidth))
        } else {
            width = Double(graphemeWidth(cluster))
        }
        if nextScalar <= start {
            scalar = nextScalar
            column += width
            continue
        }
        if scalar >= end { break }
        if targetColumn < column + width / 2 {
            return max(start, min(scalar, end))
        }
        column += width
        scalar = nextScalar
        if scalar >= end { return end }
    }
    return max(start, min(scalar, end))
}

private struct LayoutRow {
    var displayRow: Int
    var startScalar: Int
    var endScalar: Int
    var startColumn: Int
    var endColumn: Int
    var indentColumns: Int
}

private struct LayoutPosition {
    var displayRow: Int
    var column: Double
}

private func layoutPlaceholderColumns(hiddenLines: Int) -> Int {
    // "  ... N line(s)": 6 + digits + 5 + optional plural "s".
    let hidden = max(0, hiddenLines)
    return 6 + layoutDigits(hidden) + 5 + (hidden == 1 ? 0 : 1)
}

// MARK: - Editor layout facade

extension Editor {
    // MARK: Active layout context

    /// Last rendered frame's context, or default MonospaceShaper metrics from
    /// the current config before any frame renders. Tab width always follows
    /// the current config so wrap maps rebuild when it changes.
    public var activeLayoutContext: EditorLayoutContext {
        if var context = lastFrameLayoutContextStorage {
            context.tabWidth = max(1, config.tabWidth)
            return context
        }
        let size = fontSize
        let advance = shaper.charAdvance(size: size)
        let metrics = shaper.fontMetrics(.monospace(), size: size)
        let tabWidth = max(1, config.tabWidth)
        let digits = layoutDigits(buffer.lineCount)
        let gutter: Float
        if config.showGutter && advance.isFinite && advance > 0 {
            gutter = Float(digits + 2) * advance
        } else {
            gutter = 0
        }
        return EditorLayoutContext(
            isCoreText: false, fontKey: .monospace(), fontIdentity: 0,
            fontSize: size, charAdvance: advance, tabWidth: tabWidth,
            ascent: metrics.ascent, descent: metrics.descent,
            lineHeight: metrics.lineHeight, viewportWidth: 0,
            viewportRowCount: 0, gutterWidth: gutter, textWidth: 0)
    }

    /// Concrete CoreText face for the last CoreText frame, or nil before any
    /// frame or after a default Monospace frame.
    public var activeLayoutFont: CTFont? { activeLayoutFontStorage }

    private var layoutTabWidth: Int { max(1, activeLayoutContext.tabWidth) }

    private var layoutAdvance: Float { activeLayoutContext.charAdvance }

    private var layoutLineHeight: Float { activeLayoutContext.lineHeight }

    private func layoutViewportWidth(_ widthPoints: Float?) -> Float {
        layoutWidth(widthPoints ?? activeLayoutContext.viewportWidth)
    }

    // MARK: Lines / tabs

    public var logicalLineCount: Int { buffer.lineCount }

    /// Returns one logical line (terminator excluded) with scalar offsets.
    /// Allocates one String for the line.
    public func line(at index: Int) -> EditorTextLine? {
        guard index >= 0, index < buffer.lineCount else { return nil }
        let start = buffer.lineStartChar(index)
        let (text, terminator) = layoutStripTerminator(buffer.line(index))
        let end = start + text.unicodeScalars.count
        return EditorTextLine(
            text: text, startCharIndex: start, endCharIndex: end,
            terminatorLength: terminator)
    }

    /// Line content without its terminator, or nil when out of bounds.
    public func lineText(at index: Int) -> String? {
        line(at: index)?.text
    }

    /// Splits the buffer into logical lines in scalar offsets. Allocates one
    /// String per line plus the returned array; not for per-frame hot paths.
    public func splitLines() -> [EditorTextLine] {
        splitLines(in: 0..<buffer.lineCount)
    }

    /// Splits a clamped logical-line range without touching lines outside it.
    public func splitLines(in range: Range<Int>) -> [EditorTextLine] {
        let count = buffer.lineCount
        let lower = max(0, min(range.lowerBound, count))
        let upper = max(lower, min(range.upperBound, count))
        var out: [EditorTextLine] = []
        out.reserveCapacity(upper - lower)
        for index in lower..<upper {
            if let line = line(at: index) { out.append(line) }
        }
        return out
    }

    /// Expands tabs to spaces at the active tab stops (KestrelText width
    /// model for non-ASCII clusters). Allocates a new String.
    public func expandedLine(_ line: String) -> String {
        let tabWidth = layoutTabWidth
        var result = ""
        result.reserveCapacity(line.utf8.count)
        var column = 0
        for character in line {
            if character == "\t" {
                let count = tabWidth - (column % tabWidth)
                result += String(repeating: " ", count: count)
                column += count
            } else {
                let cluster = String(character)
                result += cluster
                column += graphemeWidth(cluster)
            }
        }
        return result
    }

    /// Expands the logical line at `line` (terminator excluded).
    public func expandedLine(atLogicalLine line: Int) -> String? {
        self.line(at: line).map { expandedLine($0.text) }
    }

    /// Display-column count of a line (tabs to active stops).
    public func displayColumnCount(of line: String) -> Int {
        displayColumns(line, layoutTabWidth)
    }

    // MARK: Line / column / scalar conversions

    /// 0-based logical line and tab-expanded display column at a scalar
    /// index. Clamps to `0...buffer.lenChars`; an index on a terminator
    /// stays on the line it ends and clamps to that line's end column.
    public func lineAndDisplayColumn(forCharIndex charIndex: Int) -> (line: Int, column: Int) {
        let len = buffer.lenChars
        let clamped = max(0, min(charIndex, len))
        let lineIndex = buffer.lineOfChar(clamped)
        guard let line = line(at: lineIndex) else { return (0, 0) }
        let contentCount = line.text.unicodeScalars.count
        let offset = max(0, min(clamped - line.startCharIndex, contentCount))
        let column = charOffsetToColumn(line.text, offset, layoutTabWidth)
        return (lineIndex, column)
    }

    /// 0-based logical line and unexpanded scalar column for status/reveal.
    /// Matches `EditorFrameBuilder`: negative indices clamp to 0; indices past
    /// the document keep the last line and their raw scalar column.
    public func lineAndCharacterColumn(forCharIndex charIndex: Int) -> (line: Int, column: Int) {
        let clamped = max(0, charIndex)
        let lineIndex = buffer.lineOfChar(clamped)
        guard let line = line(at: lineIndex) else { return (0, 0) }
        return (lineIndex, max(0, clamped - line.startCharIndex))
    }

    /// Scalar index for a tap at (`displayLine`, `displayColumn`) on a
    /// logical line. Column is tab-expanded; midpoint ties advance downstream
    /// and NaN falls through to the line end.
    public func charIndex(forLine displayLine: Int, displayColumn: Double) -> Int {
        let lineIndex = max(0, min(displayLine, max(0, buffer.lineCount - 1)))
        guard let line = line(at: lineIndex) else { return 0 }
        let offset = layoutCharOffsetInLine(
            line.text, targetColumn: displayColumn, tabWidth: layoutTabWidth)
        return line.startCharIndex + offset
    }

    /// Scalar index for a tap at (`displayLine`, `characterColumn`) where the
    /// column counts unexpanded scalars (reveal/status convention). Tabs and
    /// wide clusters are expanded before midpoint hit-testing.
    public func charIndex(forLine displayLine: Int, characterColumn: Int) -> Int {
        let lineIndex = max(0, min(displayLine, max(0, buffer.lineCount - 1)))
        guard let line = line(at: lineIndex) else { return 0 }
        let totalScalars = line.text.unicodeScalars.count
        let clampedColumn = max(0, min(characterColumn, totalScalars))
        let displayColumn = charOffsetToColumn(
            line.text, clampedColumn, layoutTabWidth)
        let offset = layoutCharOffsetInLine(
            line.text, targetColumn: Double(displayColumn),
            tabWidth: layoutTabWidth)
        return line.startCharIndex + offset
    }

    /// Scalar index for a tap at (`displayRow`, `displayColumn`) in fold and
    /// wrap aware display space. `displayColumn` is measured from the row's
    /// text origin (including continuation indent); columns inside the indent
    /// clamp to the segment start. Hidden lines have no display row and fold
    /// rows map through the engine display map.
    public func charIndex(
        forDisplayRow displayRow: Int,
        displayColumn: Double,
        widthPoints: Float? = nil
    ) -> Int {
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let map = displayMap()
        let total = max(0, map.totalDisplayRows())
        let clampedRow = total <= 0 ? 0 : max(0, min(displayRow, total - 1))
        let logicalLine = map.logicalLineForDisplayRow(clampedRow) ?? 0
        guard let line = line(at: logicalLine) else { return 0 }
        let tabWidth = layoutTabWidth
        if let wrap = wrapMap,
           let raw = map.rawWrapRowForDisplayRow(clampedRow),
           let segment = wrap.segment(raw)
        {
            let startScalar = layoutScalarOffset(
                line.text, byteOffset: segment.byteRange.lowerBound)
            let endScalar = layoutScalarOffset(
                line.text, byteOffset: segment.byteRange.upperBound)
            let indentCols = layoutIndentColumns(
                segment.indentWidth, advance: layoutAdvance)
            let segStartColumn = charOffsetToColumn(
                line.text, startScalar, tabWidth)
            let targetLineColumn =
                displayColumn - Double(indentCols) + Double(segStartColumn)
            let offset = layoutCharOffsetInLine(
                line.text, targetColumn: targetLineColumn, tabWidth: tabWidth,
                startScalar: startScalar, endScalar: endScalar)
            return line.startCharIndex + offset
        }
        let offset = layoutCharOffsetInLine(
            line.text, targetColumn: displayColumn, tabWidth: tabWidth)
        return line.startCharIndex + offset
    }

    // MARK: Display-row helpers using the active viewport

    /// Display row count at the last rendered viewport width.
    public func displayRowCount() -> Int {
        displayRowCount(widthPoints: activeLayoutContext.viewportWidth)
    }

    /// Logical line for a display row at the last rendered viewport width.
    public func logicalLineForDisplayRow(_ row: Int) -> Int? {
        logicalLineForDisplayRow(row, widthPoints: activeLayoutContext.viewportWidth)
    }

    /// Display row for a logical line at the last rendered viewport width.
    public func displayRowForLogicalLine(_ line: Int) -> Int? {
        displayRowForLogicalLine(line, widthPoints: activeLayoutContext.viewportWidth)
    }

    // MARK: Geometry

    /// Gutter width for the shell layout geometry (default padded style) or
    /// the engine frame style. Returns 0 when the gutter is hidden or the
    /// advance/line count is non-positive.
    public func layoutGutterWidth(
        lineCount: Int? = nil,
        showGutter: Bool? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Float {
        let count = max(0, lineCount ?? buffer.lineCount)
        let show = showGutter ?? options.showGutter ?? config.showGutter
        let advance = layoutAdvance
        guard show, count > 0, advance.isFinite, advance > 0 else { return 0 }
        let digits = layoutDigits(count)
        switch options.gutterStyle {
        case .frame:
            return Float(digits + 2) * advance
        case .padded(let minimumPadding, let ratio):
            let minPad = minimumPadding.isFinite ? max(0, minimumPadding) : 0
            let resolvedRatio = ratio.isFinite ? max(0, ratio) : 0.75
            let padding = max(minPad, advance * resolvedRatio)
            return Float(digits) * advance + 2 * padding
        }
    }

    /// X coordinate of column 0 in content space for the given options.
    public func textLeftInset(options: EditorLayoutOptions = .init()) -> Float {
        layoutFinite(options.contentInsetLeft) + layoutGutterWidth(options: options)
    }

    /// Resolves geometry and ensures the display/wrap map for `widthPoints`
    /// (nil uses the last rendered viewport width).
    public func layoutGeometry(
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> EditorLayoutGeometry {
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let context = activeLayoutContext
        let map = displayMap()
        let gutter = layoutGutterWidth(options: options)
        let insetLeft = layoutFinite(options.contentInsetLeft)
        let insetTop = layoutFinite(options.contentInsetTop)
        let wrapGutter = gutterWidth
        let wrapWidth = max(0, width - wrapGutter)
        return EditorLayoutGeometry(
            context: context, options: options, viewportWidth: width,
            contentInsetTop: insetTop, contentInsetLeft: insetLeft,
            gutterWidth: gutter, textLeftInset: insetLeft + gutter,
            wrapGutterWidth: wrapGutter, wrapWidth: wrapWidth,
            lineHeight: context.lineHeight, charAdvance: context.charAdvance,
            totalDisplayRows: map.totalDisplayRows(),
            totalLogicalLines: buffer.lineCount)
    }

    private func layoutPosition(
        forCharIndex charIndex: Int,
        map: DisplayMap,
        wrap: WrapMap?,
        advance: Float,
        tabWidth: Int
    ) -> LayoutPosition {
        let len = buffer.lenChars
        let clamped = max(0, min(charIndex, len))
        let lineIndex = buffer.lineOfChar(clamped)
        guard let line = line(at: lineIndex) else {
            return LayoutPosition(displayRow: 0, column: 0)
        }
        let contentCount = line.text.unicodeScalars.count
        let offsetInLine = clamped - line.startCharIndex
        let rawContentOffset = max(0, min(offsetInLine, contentCount))
        let contentOffset = layoutSnapScalarToClusterStart(
            line.text, rawContentOffset)

        // Hidden lines have no display row; mirror the shell builder by
        // mapping the caret to the closed fold header row.
        if map.hiddenRangeIndex(lineIndex) != nil {
            let row = map.displayRowForLine(lineIndex) ?? 0
            let column = Double(charOffsetToColumn(
                line.text, contentOffset, tabWidth))
            return LayoutPosition(displayRow: row, column: column)
        }

        let firstRow = map.displayRowForLine(lineIndex) ?? 0
        if let wrap, let range = wrap.rowRangeForLine(lineIndex),
           range.lowerBound < range.upperBound
        {
            let byteOffset = layoutByteOffset(line.text, scalarOffset: contentOffset)
            if let located = wrap.locate(line: lineIndex, byteOffset: byteOffset),
               let segment = wrap.segment(located.row)
            {
                let displayRow = firstRow + (located.row - range.lowerBound)
                let segStart = layoutScalarOffset(
                    line.text, byteOffset: segment.byteRange.lowerBound)
                let indentCols = layoutIndentColumns(
                    segment.indentWidth, advance: advance)
                let lineColumn = charOffsetToColumn(
                    line.text, contentOffset, tabWidth)
                let segStartColumn = charOffsetToColumn(
                    line.text, segStart, tabWidth)
                let column = Double(indentCols + lineColumn - segStartColumn)
                return LayoutPosition(displayRow: displayRow, column: column)
            }
        }
        let column = Double(charOffsetToColumn(
            line.text, contentOffset, tabWidth))
        return LayoutPosition(displayRow: firstRow, column: column)
    }

    /// Grapheme cluster span containing `offset` when it is strictly inside a
    /// cluster (including the second scalar of a CRLF terminator); otherwise
    /// `(offset, offset)` for an existing boundary.
    private func layoutClusterSpan(atScalar offset: Int) -> (start: Int, end: Int) {
        let len = buffer.lenChars
        let clamped = max(0, min(offset, len))
        guard clamped > 0, clamped < len else { return (clamped, clamped) }
        let lineIndex = buffer.lineOfChar(clamped)
        guard let line = line(at: lineIndex) else { return (clamped, clamped) }
        let lineStart = line.startCharIndex
        let contentCount = line.text.unicodeScalars.count
        let offsetInLine = clamped - lineStart
        if offsetInLine < contentCount {
            if offsetInLine <= 0 { return (clamped, clamped) }
            if line.text.utf8.allSatisfy({ $0 < 0x80 }) {
                return (clamped, clamped)
            }
            var scalar = 0
            for character in line.text {
                let count = String(character).unicodeScalars.count
                let next = scalar + count
                if offsetInLine > scalar && offsetInLine < next {
                    return (lineStart + scalar, lineStart + next)
                }
                scalar = next
                if scalar >= offsetInLine { break }
            }
            return (clamped, clamped)
        }
        if line.terminatorLength == 2 && offsetInLine == contentCount + 1 {
            let start = lineStart + contentCount
            return (start, start + 2)
        }
        return (clamped, clamped)
    }

    /// Normalizes a non-empty selection range to grapheme cluster boundaries:
    /// lower snaps to the containing cluster start, exclusive upper snaps to
    /// the containing cluster end (CRLF halves and combining clusters expand
    /// to the whole cluster). Collapsed/empty ranges stay empty.
    private func layoutSelectionBounds(_ range: Range<Int>) -> (lo: Int, hi: Int) {
        let len = buffer.lenChars
        let lo = max(0, min(range.lowerBound, len))
        let hi = max(lo, min(range.upperBound, len))
        guard lo < hi else { return (lo, hi) }
        let lowerSpan = layoutClusterSpan(atScalar: lo)
        let upperSpan = layoutClusterSpan(atScalar: hi)
        var normalizedLo = lo
        if lo > lowerSpan.start && lo < lowerSpan.end {
            normalizedLo = lowerSpan.start
        }
        var normalizedHi = hi
        if hi > upperSpan.start && hi < upperSpan.end {
            normalizedHi = upperSpan.end
        }
        return (normalizedLo, normalizedHi)
    }

    /// Hidden logical-line scalar range covered by a closed fold whose header
    /// is `lineIndex`, when the selection intersects that hidden range.
    private func layoutHiddenCoverage(
        for lineIndex: Int, lo: Int, hi: Int
    ) -> (start: Int, end: Int)? {
        guard let fold = foldState.isClosedHeader(lineIndex) else { return nil }
        let hiddenLines = fold.endRow - fold.startRow
        let lineCount = buffer.lineCount
        let startLine = lineIndex + 1
        guard startLine < lineCount, hiddenLines > 0 else { return nil }
        let endLine = min(lineIndex + hiddenLines, lineCount - 1)
        let hiddenStart = buffer.lineStartChar(startLine)
        let hiddenEnd = endLine + 1 < lineCount
            ? buffer.lineStartChar(endLine + 1)
            : buffer.lenChars
        guard lo < hiddenEnd && hi > hiddenStart else { return nil }
        return (hiddenStart, hiddenEnd)
    }

    /// Caret rectangle in viewport coordinates for a scalar index, including
    /// fold/wrap row mapping, active font advance/line height, shell content
    /// insets, gutter padding, and scroll offset. Clamps invalid indices and
    /// sanitizes non-finite scroll values.
    public func caretRect(
        forCharIndex charIndex: Int,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> CGRect {
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let context = activeLayoutContext
        let advance = context.charAdvance
        let lineHeight = context.lineHeight
        guard advance.isFinite, advance > 0,
              lineHeight.isFinite, lineHeight > 0
        else { return .zero }
        let position = layoutPosition(
            forCharIndex: charIndex, map: displayMap(), wrap: wrapMap,
            advance: advance, tabWidth: max(1, context.tabWidth))
        let scroll = layoutPoint(scrollOffset)
        let left = CGFloat(textLeftInset(options: options))
        let top = CGFloat(layoutFinite(options.contentInsetTop))
        let x = left + CGFloat(position.column) * CGFloat(advance) - scroll.x
        let y = top + CGFloat(position.displayRow) * CGFloat(lineHeight) - scroll.y
        return CGRect(
            x: x, y: y, width: CGFloat(advance), height: CGFloat(lineHeight))
    }

    private func layoutRows(
        forLine lineIndex: Int,
        line: EditorTextLine,
        map: DisplayMap,
        wrap: WrapMap?,
        advance: Float,
        tabWidth: Int
    ) -> [LayoutRow] {
        let contentCount = line.text.unicodeScalars.count
        let firstRow = map.displayRowForLine(lineIndex) ?? 0
        if let wrap, let range = wrap.rowRangeForLine(lineIndex),
           range.lowerBound < range.upperBound
        {
            var segments: [Segment] = []
            segments.reserveCapacity(range.count)
            var byteOffsets: [Int] = []
            byteOffsets.reserveCapacity(range.count + 1)
            for raw in range.lowerBound..<range.upperBound {
                if let segment = wrap.segment(raw) {
                    segments.append(segment)
                    byteOffsets.append(segment.byteRange.lowerBound)
                }
            }
            if segments.count == range.count, let last = segments.last {
                byteOffsets.append(last.byteRange.upperBound)
                let scalarOffsets = layoutScalarOffsets(
                    line.text, byteOffsets: byteOffsets)
                let columnOffsets = layoutColumns(
                    line.text, scalarOffsets: scalarOffsets, tabWidth: tabWidth)
                var rows: [LayoutRow] = []
                rows.reserveCapacity(segments.count)
                for (offset, segment) in segments.enumerated() {
                    rows.append(LayoutRow(
                        displayRow: firstRow + offset,
                        startScalar: scalarOffsets[offset],
                        endScalar: scalarOffsets[offset + 1],
                        startColumn: columnOffsets[offset],
                        endColumn: columnOffsets[offset + 1],
                        indentColumns: layoutIndentColumns(
                            segment.indentWidth, advance: advance)))
                }
                return rows
            }
        }
        return [
            LayoutRow(
                displayRow: firstRow, startScalar: 0, endScalar: contentCount,
                startColumn: 0,
                endColumn: displayColumns(line.text, tabWidth),
                indentColumns: 0)
        ]
    }

    /// Selection rectangles in viewport coordinates, one per visible display
    /// row segment intersecting the range. Selection endpoints snap to
    /// grapheme cluster boundaries (CRLF halves/combining clusters expand to
    /// the whole cluster); selections intersecting hidden lines of a closed
    /// fold emit header-row coverage:
    /// - Shell geometry (`EditorLayoutOptions.shell` / padded gutter): full
    ///   viewport-fixed row, matching `EditorFrameBuilder.appendSelection`.
    /// - Frame geometry (`EditorLayoutOptions.frame`): engine `Frame.swift`
    ///   parity — a mid-header selection starts at the selected header column
    ///   (clipped to the text area) and extends to the right edge; hidden-only
    ///   or non-intersecting header rows paint the full text row.
    /// Selections covering only a line terminator highlight the line-end caret
    /// cell. Hidden lines are skipped. Empty/collapsed ranges return `[]`
    /// intentionally: the shell UITextInput adapter should emit a caret rect
    /// for a collapsed selection (`firstRect`/`caretRect` do).
    public func selectionRects(
        forCharRange range: Range<Int>,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> [EditorSelectionRect] {
        let bounds = layoutSelectionBounds(range)
        let lo = bounds.lo
        let hi = bounds.hi
        guard lo < hi else { return [] }
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let context = activeLayoutContext
        let advance = context.charAdvance
        let lineHeight = context.lineHeight
        guard advance.isFinite, advance > 0,
              lineHeight.isFinite, lineHeight > 0
        else { return [] }
        let tabWidth = max(1, context.tabWidth)
        let map = displayMap()
        let wrap = wrapMap
        let scroll = layoutPoint(scrollOffset)
        let left = CGFloat(textLeftInset(options: options))
        let top = CGFloat(layoutFinite(options.contentInsetTop))
        let viewportRight = CGFloat(width)
        let startLine = buffer.lineOfChar(lo)
        let endLine = buffer.lineOfChar(max(lo, hi - 1))
        var out: [EditorSelectionRect] = []
        guard startLine <= endLine else { return out }
        // Shell geometry highlights the full viewport row (EditorFrameBuilder
        // appendSelection x: 0, w: viewportSize.width, horizontally
        // viewport-fixed); .frame geometry highlights the engine frame's
        // text row from gutter to right edge (content coordinates shifted by
        // scroll), starting at the selected header column for content spans.
        let isFrameGeometry =
            options.gutterStyle == .frame
            && layoutFinite(options.contentInsetLeft) == 0
        let hiddenRowX = isFrameGeometry ? left - scroll.x : 0
        let hiddenRowWidth = isFrameGeometry
            ? max(0, viewportRight - left)
            : viewportRight
        func appendRects(forLine lineIndex: Int) {
            guard let line = line(at: lineIndex) else { return }
            if map.hiddenRangeIndex(lineIndex) != nil { return }
            let lineStart = line.startCharIndex
            let contentCount = line.text.unicodeScalars.count
            let lineEnd = lineStart + contentCount
            let selStart = max(0, min(lo - lineStart, contentCount))
            let selEnd = max(selStart, min(hi - lineStart, contentCount))
            let coversTerminator =
                hi > lineEnd && lo <= lineEnd && line.terminatorLength > 0
            let rows = layoutRows(
                forLine: lineIndex, line: line, map: map, wrap: wrap,
                advance: advance, tabWidth: tabWidth)
            let hidden = layoutHiddenCoverage(
                for: lineIndex, lo: lo, hi: hi)
            func column(forScalar scalar: Int, in row: LayoutRow) -> Int {
                if scalar <= row.startScalar { return row.startColumn }
                if scalar >= row.endScalar { return row.endColumn }
                return charOffsetToColumn(line.text, scalar, tabWidth)
            }
            if selStart < selEnd {
                for row in rows {
                    let rowLo = max(selStart, row.startScalar)
                    let rowHi = min(selEnd, row.endScalar)
                    let y = top
                        + CGFloat(row.displayRow) * CGFloat(lineHeight) - scroll.y
                    if hidden != nil {
                        let intersects = rowLo < rowHi
                        let containsStart = intersects
                            ? (lineStart + rowLo == lo)
                            : (lo == lineEnd)
                        if isFrameGeometry {
                            if intersects {
                                let startCol = row.indentColumns
                                    + column(forScalar: rowLo, in: row)
                                    - row.startColumn
                                let startX =
                                    left + CGFloat(startCol) * CGFloat(advance)
                                    - scroll.x
                                let clippedStart = min(
                                    max(startX, left - scroll.x),
                                    viewportRight - scroll.x)
                                let rectWidth =
                                    viewportRight - scroll.x - clippedStart
                                if rectWidth > 0 {
                                    out.append(EditorSelectionRect(
                                        rect: CGRect(
                                            x: clippedStart, y: y,
                                            width: rectWidth,
                                            height: CGFloat(lineHeight)),
                                        containsStart: containsStart,
                                        containsEnd: false))
                                }
                            } else if hiddenRowWidth > 0 {
                                out.append(EditorSelectionRect(
                                    rect: CGRect(
                                        x: hiddenRowX, y: y,
                                        width: hiddenRowWidth,
                                        height: CGFloat(lineHeight)),
                                    containsStart: containsStart,
                                    containsEnd: false))
                            }
                        } else if hiddenRowWidth > 0 {
                            out.append(EditorSelectionRect(
                                rect: CGRect(
                                    x: hiddenRowX, y: y,
                                    width: hiddenRowWidth,
                                    height: CGFloat(lineHeight)),
                                containsStart: containsStart,
                                containsEnd: false))
                        }
                    } else if rowLo < rowHi {
                        let startCol = row.indentColumns
                            + column(forScalar: rowLo, in: row)
                            - row.startColumn
                        let endCol = row.indentColumns
                            + column(forScalar: rowHi, in: row)
                            - row.startColumn
                        let x = left
                            + CGFloat(startCol) * CGFloat(advance) - scroll.x
                        let rectWidth = max(
                            CGFloat(advance),
                            CGFloat(endCol - startCol) * CGFloat(advance))
                        out.append(EditorSelectionRect(
                            rect: CGRect(
                                x: x, y: y, width: rectWidth,
                                height: CGFloat(lineHeight)),
                            containsStart: lineStart + rowLo == lo,
                            containsEnd: lineStart + rowHi == hi))
                    }
                }
            } else if hidden != nil {
                for row in rows where hiddenRowWidth > 0 {
                    let y = top
                        + CGFloat(row.displayRow) * CGFloat(lineHeight) - scroll.y
                    out.append(EditorSelectionRect(
                        rect: CGRect(
                            x: hiddenRowX, y: y, width: hiddenRowWidth,
                            height: CGFloat(lineHeight)),
                        containsStart: lo == lineEnd,
                        containsEnd: false))
                }
            } else if coversTerminator, let lastRow = rows.last {
                let endCol = lastRow.indentColumns
                    + column(forScalar: contentCount, in: lastRow)
                    - lastRow.startColumn
                let x = left + CGFloat(endCol) * CGFloat(advance) - scroll.x
                let y = top
                    + CGFloat(lastRow.displayRow) * CGFloat(lineHeight) - scroll.y
                out.append(EditorSelectionRect(
                    rect: CGRect(
                        x: x, y: y, width: CGFloat(advance),
                        height: CGFloat(lineHeight)),
                    containsStart: lineStart + contentCount == lo,
                    containsEnd: lineStart + contentCount == hi))
            }
        }
        // A selection wholly inside hidden fold lines starts after the fold
        // header, so also process closed-fold headers whose hidden line range
        // overlaps the selection (engine Frame.swift walks all visible rows;
        // the shell builder walks every closed header row). Emit in display
        // row order: leading headers before the selected line range, trailing
        // headers after it.
        let hiddenRanges = foldState.hiddenLines
        var leadingHeaders: [Int] = []
        var trailingHeaders: [Int] = []
        if !hiddenRanges.isEmpty {
            var low = 0
            var high = hiddenRanges.count
            while low < high {
                let mid = (low + high) / 2
                if hiddenRanges[mid].upperBound <= startLine {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            var index = low
            while index < hiddenRanges.count,
                  hiddenRanges[index].lowerBound <= endLine
            {
                let header = hiddenRanges[index].lowerBound - 1
                if header >= 0, header < buffer.lineCount {
                    if header < startLine {
                        leadingHeaders.append(header)
                    } else if header > endLine {
                        trailingHeaders.append(header)
                    }
                }
                index += 1
            }
        }
        for header in leadingHeaders {
            appendRects(forLine: header)
        }
        for lineIndex in startLine...endLine {
            appendRects(forLine: lineIndex)
        }
        for header in trailingHeaders {
            appendRects(forLine: header)
        }
        return out
    }

    /// First rectangle for a scalar range (UITextInput `firstRect`): the
    /// caret rect when empty/collapsed (including ranges clamped to empty),
    /// the same-row range rect when the endpoints share a display row, or
    /// the multi-row bounding rect used by the shell's current text-input
    /// bridge. Endpoints snap to grapheme cluster boundaries; a range ending
    /// exactly at the next line's start after covering the previous line's
    /// terminator ends on the previous line's row rather than spanning rows.
    /// Limitation: `firstRect` does not emit closed-fold hidden-line coverage
    /// (use `selectionRects` for fold header highlighting); endpoints inside
    /// hidden lines map to the fold header display row via `layoutPosition`.
    public func firstRect(
        forCharRange range: Range<Int>,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> CGRect {
        let bounds = layoutSelectionBounds(range)
        let lo = bounds.lo
        let hi = bounds.hi
        if lo >= hi {
            return caretRect(
                forCharIndex: lo, scrollOffset: scrollOffset,
                widthPoints: widthPoints, options: options)
        }
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let context = activeLayoutContext
        let advance = context.charAdvance
        let lineHeight = context.lineHeight
        guard advance.isFinite, advance > 0,
              lineHeight.isFinite, lineHeight > 0
        else { return .zero }
        let map = displayMap()
        let wrap = wrapMap
        let tabWidth = max(1, context.tabWidth)
        let start = layoutPosition(
            forCharIndex: lo, map: map, wrap: wrap, advance: advance,
            tabWidth: tabWidth)
        var end = layoutPosition(
            forCharIndex: hi, map: map, wrap: wrap, advance: advance,
            tabWidth: tabWidth)
        if hi > 0, hi <= buffer.lenChars {
            let endLineIndex = buffer.lineOfChar(hi)
            if endLineIndex > 0, buffer.lineStartChar(endLineIndex) == hi,
               let previousLine = line(at: endLineIndex - 1)
            {
                end = layoutPosition(
                    forCharIndex: previousLine.endCharIndex, map: map,
                    wrap: wrap, advance: advance, tabWidth: tabWidth)
            }
        }
        let scroll = layoutPoint(scrollOffset)
        let left = CGFloat(textLeftInset(options: options))
        let top = CGFloat(layoutFinite(options.contentInsetTop))
        if start.displayRow == end.displayRow {
            let x = left + CGFloat(start.column) * CGFloat(advance) - scroll.x
            let rectWidth = max(
                CGFloat(advance),
                CGFloat(end.column - start.column) * CGFloat(advance))
            let y = top
                + CGFloat(start.displayRow) * CGFloat(lineHeight) - scroll.y
            return CGRect(
                x: x, y: y, width: rectWidth, height: CGFloat(lineHeight))
        }
        let lastLine = line(at: max(0, buffer.lineCount - 1))
        let lastLineEndCol = lastLine.map {
            charOffsetToColumn($0.text, $0.text.unicodeScalars.count, tabWidth)
        } ?? 0
        let spanRows = max(1, end.displayRow - start.displayRow + 1)
        return CGRect(
            x: left - scroll.x,
            y: top + CGFloat(start.displayRow) * CGFloat(lineHeight) - scroll.y,
            width: max(1, CGFloat(lastLineEndCol) * CGFloat(advance)),
            height: CGFloat(spanRows) * CGFloat(lineHeight))
    }

    /// Full content size for scrolling: widest visible display row (tabs
    /// expanded, closed-fold placeholder suffix included) plus insets, and
    /// display-row count times line height plus top/bottom insets. Cached in
    /// a single slot keyed by buffer/fold/wrap/layout state.
    public func contentSize(
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> CGSize {
        let width = layoutViewportWidth(widthPoints)
        let context = activeLayoutContext
        let advance = context.charAdvance
        let lineHeight = context.lineHeight
        let tabWidth = max(1, context.tabWidth)
        guard advance.isFinite, advance > 0,
              lineHeight.isFinite, lineHeight > 0
        else { return .zero }
        ensureDisplayAt(width)
        let key = EditorLayoutContentSizeCacheKey(
            bufferVersion: buffer.version, bufferEpoch: bufferEpoch,
            wrapGeneration: wrapGeneration, foldVersion: foldState.version,
            lineCount: buffer.lineCount, showGutter: config.showGutter,
            tabWidth: tabWidth, widthBits: width.bitPattern,
            advanceBits: advance.bitPattern,
            lineHeightBits: lineHeight.bitPattern, options: options)
        if let cached = layoutContentSizeCache, cached.key == key {
            return cached.size
        }
        let map = displayMap()
        let wrap = wrapMap
        var widest = 0
        for lineIndex in 0..<buffer.lineCount {
            if map.hiddenRangeIndex(lineIndex) != nil { continue }
            guard let line = line(at: lineIndex) else { continue }
            let placeholderColumns: Int
            if let fold = foldState.isClosedHeader(lineIndex) {
                placeholderColumns = layoutPlaceholderColumns(
                    hiddenLines: fold.endRow - fold.startRow)
            } else {
                placeholderColumns = 0
            }
            if let wrap, let segments = wrap.segmentsForLine(lineIndex),
               !segments.isEmpty
            {
                var index = 0
                for segment in segments {
                    var columns = max(
                        0, Int((segment.width / Double(advance)).rounded()))
                    if index == segments.count - 1 {
                        columns += placeholderColumns
                    }
                    widest = max(widest, columns)
                    index += 1
                }
            } else {
                let columns = displayColumns(line.text, tabWidth)
                    + placeholderColumns
                widest = max(widest, columns)
            }
        }
        let leftInset = CGFloat(textLeftInset(options: options))
        let insetLeft = CGFloat(layoutFinite(options.contentInsetLeft))
        let insetTop = CGFloat(layoutFinite(options.contentInsetTop))
        let size = CGSize(
            width: leftInset + CGFloat(widest) * CGFloat(advance) + insetLeft,
            height: insetTop * 2
                + CGFloat(map.totalDisplayRows()) * CGFloat(lineHeight))
        layoutContentSizeCache = (key, size)
        return size
    }

    // MARK: Visible ranges

    /// Display rows intersecting the viewport, padded one row on each side
    /// and clamped to the document, matching `EditorFrameBuilder.visibleLineRange`.
    /// Invalid/non-finite scroll/height/line-height inputs sanitize to 0.
    public func visibleDisplayRows(
        scrollOffsetY: Float,
        viewportHeight: Float,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Range<Int> {
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let lineHeight = layoutLineHeight
        let total = displayMap().totalDisplayRows()
        guard total > 0, lineHeight.isFinite, lineHeight > 0 else { return 0..<0 }
        let scroll = scrollOffsetY.isFinite ? scrollOffsetY : 0
        let height = viewportHeight.isFinite ? max(0, viewportHeight) : 0
        let insetTop = layoutFinite(options.contentInsetTop)
        let limit = total > Int.max - 4 ? Int.max / 2 : total + 2
        let firstValue =
            floor((Double(scroll) - Double(insetTop)) / Double(lineHeight)) - 1
        let lastValue =
            ceil((Double(scroll) + Double(height) - Double(insetTop))
                / Double(lineHeight)) + 1
        let first = layoutClampedFloor(firstValue, lower: -limit, upper: limit)
        let last = layoutClampedCeil(lastValue, lower: -limit, upper: limit)
        let lower = max(0, min(first, total))
        let upper = max(lower, min(total, max(0, last)))
        return lower..<upper
    }

    /// Logical lines intersecting the padded visible display rows (first
    /// visible logical line ..< last visible logical line + 1), or 0..<0
    /// when no display row is visible.
    public func visibleLogicalLines(
        scrollOffsetY: Float,
        viewportHeight: Float,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Range<Int> {
        let rows = visibleDisplayRows(
            scrollOffsetY: scrollOffsetY, viewportHeight: viewportHeight,
            widthPoints: widthPoints, options: options)
        guard !rows.isEmpty else { return 0..<0 }
        let map = displayMap()
        guard let first = map.logicalLineForDisplayRow(rows.lowerBound),
              let last = map.logicalLineForDisplayRow(rows.upperBound - 1)
        else { return 0..<0 }
        return first..<(last + 1)
    }

    /// Logical lines for a display-row range (clamped), for accessibility
    /// page content and fold-aware reading.
    public func logicalLines(
        inDisplayRows range: Range<Int>,
        widthPoints: Float? = nil
    ) -> [Int] {
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let map = displayMap()
        let total = map.totalDisplayRows()
        let lower = max(0, min(range.lowerBound, total))
        let upper = max(lower, min(range.upperBound, total))
        guard lower < upper else { return [] }
        var out: [Int] = []
        out.reserveCapacity(upper - lower)
        for row in lower..<upper {
            if let line = map.logicalLineForDisplayRow(row) { out.append(line) }
        }
        return out
    }

    // MARK: Hit-testing

    /// Hit-tests a viewport/content point: display row is floored and clamped,
    /// the column is measured from the shell text-left inset (and wrap
    /// continuation indent), and the nearest scalar boundary snaps at cluster
    /// midpoints with ties downstream. Non-finite coordinates sanitize to 0.
    public func hitTest(
        _ point: CGPoint,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> EditorHitTest {
        let width = layoutViewportWidth(widthPoints)
        ensureDisplayAt(width)
        let context = activeLayoutContext
        let advance = context.charAdvance
        let lineHeight = context.lineHeight
        guard advance.isFinite, advance > 0,
              lineHeight.isFinite, lineHeight > 0
        else { return EditorHitTest(charIndex: 0, logicalLine: 0, displayRow: 0, displayColumn: 0) }
        let map = displayMap()
        let total = max(0, map.totalDisplayRows())
        let p = layoutPoint(point)
        let scroll = layoutPoint(scrollOffset)
        let insetTop = layoutFinite(options.contentInsetTop)
        let rawRow = (Double(p.y) + Double(scroll.y) - Double(insetTop))
            / Double(lineHeight)
        let displayRow = total <= 0
            ? 0
            : layoutClampedFloor(rawRow, lower: 0, upper: total - 1)
        let logicalLine = map.logicalLineForDisplayRow(displayRow) ?? 0
        let left = Double(textLeftInset(options: options))
        let rawColumn = (Double(p.x) + Double(scroll.x) - left)
            / Double(advance)
        let charIndex = charIndex(
            forDisplayRow: displayRow, displayColumn: rawColumn,
            widthPoints: width)
        return EditorHitTest(
            charIndex: charIndex, logicalLine: logicalLine,
            displayRow: displayRow,
            displayColumn: max(0, layoutSafeRoundedInt(rawColumn)))
    }

    /// Nearest caret scalar index for a point (see `hitTest`).
    public func charIndex(
        forPoint point: CGPoint,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Int {
        hitTest(
            point, scrollOffset: scrollOffset, widthPoints: widthPoints,
            options: options
        ).charIndex
    }

    /// Logical line and rounded display column for a point (pointer
    /// I-beam/column-selection cell convention).
    public func lineAndDisplayColumn(
        forPoint point: CGPoint,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> (line: Int, column: Int) {
        let hit = hitTest(
            point, scrollOffset: scrollOffset, widthPoints: widthPoints,
            options: options)
        return (hit.logicalLine, hit.displayColumn)
    }
}
