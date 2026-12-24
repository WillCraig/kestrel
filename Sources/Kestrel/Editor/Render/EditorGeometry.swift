import CoreGraphics
import CoreText
import Foundation
import KestrelEditor
import KestrelText
import UIKit

/// Shared geometry/layout support for the live editor (Stage U3).
///
/// The engine's `EditorLayout` facade is the single source of metrics,
/// display rows, caret/selection geometry, hit-testing, content size and
/// line/text access. This helper keeps the live `MetalEditorView`'s
/// CoreText layout context synchronized with the font/viewport/theme the
/// direct frame source renders with, so frames and interaction geometry
/// always share the engine's active metrics/rows/baselines.
enum EditorGeometrySupport {
    static let defaultContentInsetTop: Float = 10
    static let defaultContentInsetLeft: Float = 14

    struct Configuration: Equatable {
        var contentInsetTop: Float
        var contentInsetLeft: Float
        var showGutter: Bool

        init(
            contentInsetTop: Float = EditorGeometrySupport.defaultContentInsetTop,
            contentInsetLeft: Float = EditorGeometrySupport.defaultContentInsetLeft,
            showGutter: Bool = false
        ) {
            self.contentInsetTop = contentInsetTop
            self.contentInsetLeft = contentInsetLeft
            self.showGutter = showGutter
        }
    }

    static func configuration(theme: EditorFrameBuilder.Theme) -> Configuration {
        Configuration(showGutter: theme.showLineNumbers)
    }

    static func layoutOptions(for configuration: Configuration) -> EditorLayoutOptions {
        EditorLayoutOptions(
            contentInsetTop: configuration.contentInsetTop,
            contentInsetLeft: configuration.contentInsetLeft,
            gutterStyle: .padded(),
            showGutter: configuration.showGutter)
    }

    static func sanitizedWidth(_ width: Float) -> Float {
        width.isFinite ? max(0, width) : 0
    }

    /// Ensures `editor.activeLayoutContext` matches the CoreText font,
    /// viewport width and shell layout configuration about to be used by
    /// both the direct frame source and view interaction geometry.
    /// Returns true when it primed the context.
    @discardableResult
    static func synchronize(
        editor: KestrelEditor.Editor,
        font: CTFont,
        viewportWidth rawWidth: Float,
        configuration: Configuration
    ) -> Bool {
        let width = sanitizedWidth(rawWidth)
        let options = layoutOptions(for: configuration)
        let active = editor.activeLayoutContext
        let fontMatches = active.isCoreText
            && editor.activeLayoutFont.map { CFEqual($0, font) } == true
        let widthMatches = active.viewportWidth == width
        let tabMatches = active.tabWidth == max(1, editor.config.tabWidth)
        let expectedGutter = editor.layoutGutterWidth(
            lineCount: nil,
            showGutter: configuration.showGutter,
            options: options)
        let expectedTextWidth = max(
            0, width - max(0, configuration.contentInsetLeft) - expectedGutter)
        let gutterMatches = abs(active.gutterWidth - expectedGutter) <= 0.0001
            && abs(active.textWidth - expectedTextWidth) <= 0.0001
        if fontMatches && widthMatches && tabMatches && gutterMatches {
            return false
        }
        let frameOptions = EditorFrameOptions(
            showGutter: configuration.showGutter,
            gutterStyle: .padded(),
            contentInsetTop: configuration.contentInsetTop,
            contentInsetLeft: configuration.contentInsetLeft,
            perFaceGlyphs: true)
        editor.primeCoreTextLayout(
            font: font, widthPoints: width, options: frameOptions)
        return true
    }
}

/// Grapheme-cluster offset map between the view's public `Character`
/// indices, the engine's Unicode scalar offsets (`Buffer.lenChars`) and
/// UTF-16 units (`UITextInput`). Built once per buffer identity from the
/// engine line model so CRLF is one `Character`/line break with two
/// scalars, and flag/combining/emoji/Devanagari clusters stay atomic.
struct EditorGraphemeMap: Equatable {
    static let empty = EditorGraphemeMap(scalarOffsets: [0], utf16Offsets: [0])

    private let scalarOffsets: [Int]
    private let utf16Offsets: [Int]

    var characterCount: Int { max(0, scalarOffsets.count - 1) }
    var scalarCount: Int { scalarOffsets.last ?? 0 }
    var utf16Count: Int { utf16Offsets.last ?? 0 }

    init(scalarOffsets: [Int], utf16Offsets: [Int]) {
        self.scalarOffsets = scalarOffsets
        self.utf16Offsets = utf16Offsets
    }

    static func build(from lines: [EditorTextLine]) -> EditorGraphemeMap {
        var scalars: [Int] = [0]
        var utf16s: [Int] = [0]
        var scalar = 0
        var utf16 = 0
        for line in lines {
            for character in line.text {
                scalar += character.unicodeScalars.count
                utf16 += character.utf16.count
                scalars.append(scalar)
                utf16s.append(utf16)
            }
            if line.terminatorLength > 0 {
                // A CRLF terminator is one Swift Character/one layout line
                // break spanning two scalars/UTF-16 units; LF/CR span one.
                scalar += line.terminatorLength
                utf16 += line.terminatorLength
                scalars.append(scalar)
                utf16s.append(utf16)
            }
        }
        return EditorGraphemeMap(scalarOffsets: scalars, utf16Offsets: utf16s)
    }

    func clampCharacterIndex(_ index: Int) -> Int {
        max(0, min(index, characterCount))
    }

    func scalarIndex(forCharacter index: Int) -> Int {
        scalarOffsets[clampCharacterIndex(index)]
    }

    /// Character index whose cluster contains `scalar`. Scalars inside a
    /// cluster (including the second scalar of CRLF or a combining mark)
    /// snap to the cluster start; a scalar at a cluster boundary maps to
    /// that boundary's character, and document end maps to `characterCount`.
    func characterIndex(forScalar scalar: Int) -> Int {
        let total = scalarCount
        let clamped = max(0, min(scalar, total))
        var low = 0
        var high = characterCount
        while low < high {
            let mid = (low + high + 1) / 2
            if scalarOffsets[mid] <= clamped {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    func utf16Offset(forCharacter index: Int) -> Int {
        utf16Offsets[clampCharacterIndex(index)]
    }

    func characterIndex(forUTF16 offset: Int) -> Int {
        let clamped = max(0, min(offset, utf16Count))
        var low = 0
        var high = characterCount
        while low < high {
            let mid = (low + high + 1) / 2
            if utf16Offsets[mid] <= clamped {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }

    func snappedUTF16Offset(_ offset: Int) -> Int {
        utf16Offset(forCharacter: characterIndex(forUTF16: offset))
    }

    func characterRange(forUTF16Range range: Range<Int>) -> Range<Int> {
        let lower = characterIndex(forUTF16: range.lowerBound)
        let upper = characterIndex(forUTF16: range.upperBound)
        return min(lower, upper)..<max(lower, upper)
    }

    func scalarRange(forCharacterRange range: Range<Int>) -> Range<Int> {
        let lower = scalarIndex(forCharacter: range.lowerBound)
        let upper = scalarIndex(forCharacter: range.upperBound)
        return min(lower, upper)..<max(lower, upper)
    }

    func utf16Range(forCharacterRange range: Range<Int>) -> Range<Int> {
        let lower = utf16Offset(forCharacter: range.lowerBound)
        let upper = utf16Offset(forCharacter: range.upperBound)
        return min(lower, upper)..<max(lower, upper)
    }

    func characterRange(forScalarRange range: Range<Int>) -> Range<Int> {
        let lower = characterIndex(forScalar: range.lowerBound)
        let upper = characterIndex(forScalar: range.upperBound)
        return min(lower, upper)..<max(lower, upper)
    }
}

/// View-facing geometry facade over the attached `NativeEditorDocument`
/// and its single `KestrelEditor.Editor`. Public view APIs stay
/// `Character`-indexed for shell compatibility; every query converts at
/// this boundary to engine scalar offsets and uses the engine layout
/// facade for metrics, display rows, caret/selection rects, hit-testing,
/// content size, visible ranges and line text.
@MainActor
final class EditorGeometryAdapter {
    private struct ContentSizeKey: Equatable {
        var documentID: ObjectIdentifier
        var epoch: UInt64
        var version: UInt64
        var foldVersion: UInt64
        var wrapGeneration: UInt64
        var configuration: EditorGeometrySupport.Configuration
        var widthBits: UInt32
        var fontIdentity: UInt64
        var fontSizeBits: UInt32
        var advanceBits: UInt32
        var lineHeightBits: UInt32
        var tabWidth: Int
        var lineCount: Int
    }

    private weak var document: NativeEditorDocument?
    private var lastDocumentIdentity: ObjectIdentifier?
    private var font: CTFont?
    private var viewportWidth: Float = 0
    private var configuration = EditorGeometrySupport.Configuration()

    // Cache diagnostics (internal for focused tests).
    private(set) var layoutPrimeCount = 0
    private(set) var graphemeMapBuildCount = 0
    private(set) var lineCacheBuildCount = 0
    private(set) var contentSizeComputationCount = 0

    private var graphemeMapCache: (key: DocumentBufferKey, map: EditorGraphemeMap)?
    private var lineCache: (key: DocumentBufferKey, lines: [EditorTextLine])?
    private var contentSizeCache: (key: ContentSizeKey, size: CGSize)?

    /// Synchronizes the engine's active CoreText layout context and the
    /// adapter's viewport/theme/font inputs. Called on every geometry
    /// access from `MetalEditorView` so interaction and direct frames
    /// share one context. Wrap is a live-view configuration guard owned by
    /// `MetalEditorView.attach` (this getter never mutates document
    /// config); caches are cleared when the document identity changes so
    /// object-address reuse cannot reuse stale entries.
    func synchronize(
        document: NativeEditorDocument?,
        font: CTFont,
        viewportWidth: CGFloat,
        configuration: EditorGeometrySupport.Configuration
    ) {
        let identity = document.map { ObjectIdentifier($0) }
        if lastDocumentIdentity != identity {
            lastDocumentIdentity = identity
            graphemeMapCache = nil
            lineCache = nil
            contentSizeCache = nil
        }
        self.document = document
        self.font = font
        self.configuration = configuration
        let width = viewportWidth.isFinite
            ? max(0, Float(viewportWidth)) : 0
        self.viewportWidth = width
        guard let document else { return }
        if EditorGeometrySupport.synchronize(
            editor: document.editor,
            font: font,
            viewportWidth: width,
            configuration: configuration)
        {
            layoutPrimeCount += 1
        }
    }

    /// Clears caches that depend on buffer text (grapheme boundaries,
    /// logical line text, content size). Used on document attach/detach
    /// and buffer mutation notifications.
    func invalidateBufferCaches() {
        graphemeMapCache = nil
        lineCache = nil
        contentSizeCache = nil
    }

    /// Clears layout-derived caches (content size); safety net for fold,
    /// font, theme, width and display-cycle changes. Geometry queries use
    /// keys as well, so stale answers cannot survive even if a caller
    /// skips this explicit invalidation.
    func invalidateLayoutCaches() {
        contentSizeCache = nil
    }

    func invalidateContentSizeCache() {
        contentSizeCache = nil
    }

    // MARK: - Document/context access

    private var editor: KestrelEditor.Editor? { document?.editor }

    private func bufferKey(_ document: NativeEditorDocument) -> DocumentBufferKey {
        DocumentBufferKey(
            documentID: ObjectIdentifier(document),
            epoch: document.editor.bufferEpoch,
            version: document.editor.buffer.version)
    }

    var context: EditorLayoutContext {
        if let editor { return editor.activeLayoutContext }
        return fallbackContext
    }

    private var fallbackContext: EditorLayoutContext {
        let resolved = font ?? MetalEditorView.ctFont(
            from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
        let shaper = CoreTextMonospaceShaper()
        let metrics = shaper.fontMetrics(resolved)
        let advance = shaper.charAdvance(for: resolved)
        let gutter: Float = configuration.showGutter
            ? advance + 2 * max(6, advance * 0.75) : 0
        return EditorLayoutContext(
            isCoreText: true,
            fontKey: .monospace(),
            fontIdentity: CoreTextMonospaceShaper.fontIdentity(for: resolved),
            fontSize: Float(CTFontGetSize(resolved)),
            charAdvance: advance,
            tabWidth: 4,
            ascent: metrics.ascent,
            descent: metrics.descent,
            lineHeight: metrics.lineHeight,
            viewportWidth: viewportWidth,
            viewportRowCount: 0,
            gutterWidth: gutter,
            textWidth: max(0, viewportWidth
                - max(0, configuration.contentInsetLeft) - gutter))
    }

    var lineHeight: CGFloat { CGFloat(context.lineHeight) }
    var ascent: CGFloat { CGFloat(context.ascent) }
    var descent: CGFloat { CGFloat(context.descent) }
    var charAdvance: CGFloat { CGFloat(context.charAdvance) }
    var tabWidth: Int { max(1, context.tabWidth) }
    var pointSize: CGFloat { CGFloat(context.fontSize) }
    var contentInsetTop: CGFloat { CGFloat(configuration.contentInsetTop) }
    var contentInsetLeft: CGFloat { CGFloat(configuration.contentInsetLeft) }
    var layoutOptions: EditorLayoutOptions {
        EditorGeometrySupport.layoutOptions(for: configuration)
    }

    var logicalLineCount: Int {
        editor?.logicalLineCount ?? 1
    }

    var displayRowCount: Int {
        guard let editor else { return 1 }
        return max(0, editor.displayRowCount(widthPoints: viewportWidth))
    }

    var textLeftInset: CGFloat {
        if let editor {
            return CGFloat(editor.textLeftInset(options: layoutOptions))
        }
        return contentInsetLeft + CGFloat(fallbackContext.gutterWidth)
    }

    func textLeftInset(options: EditorLayoutOptions) -> CGFloat {
        if let editor {
            return CGFloat(editor.textLeftInset(options: options))
        }
        return CGFloat(options.contentInsetLeft)
    }

    func expandedLine(_ line: String) -> String {
        editor?.expandedLine(line) ?? line
    }

    func expandedLine(atLogicalLine line: Int) -> String? {
        editor?.expandedLine(atLogicalLine: line)
    }

    /// Display-column width of a line's content (tabs expanded to engine
    /// stops, wide/emoji clusters counted by the KestrelText width model).
    func displayColumnCount(of line: String) -> Int {
        editor?.displayColumnCount(of: line) ?? line.count
    }

    func displayColumnCount(atLogicalLine line: Int) -> Int {
        guard let editor, let textLine = editor.line(at: line) else { return 0 }
        return editor.displayColumnCount(of: textLine.text)
    }

    // MARK: - Grapheme / scalar / UTF-16 conversions

    func graphemeMap() -> EditorGraphemeMap {
        guard let document else { return .empty }
        let key = bufferKey(document)
        if let cached = graphemeMapCache, cached.key == key {
            return cached.map
        }
        let map = EditorGraphemeMap.build(from: lines())
        graphemeMapCache = (key, map)
        graphemeMapBuildCount += 1
        return map
    }

    var characterCount: Int { graphemeMap().characterCount }

    func clampCharacterIndex(_ index: Int) -> Int {
        graphemeMap().clampCharacterIndex(index)
    }

    func characterIndex(forScalarIndex scalarIndex: Int) -> Int {
        graphemeMap().characterIndex(forScalar: scalarIndex)
    }

    func scalarIndex(forCharacterIndex charIndex: Int) -> Int {
        graphemeMap().scalarIndex(forCharacter: charIndex)
    }

    func scalarRange(forCharacterRange range: Range<Int>) -> Range<Int> {
        graphemeMap().scalarRange(forCharacterRange: range)
    }

    func characterRange(forScalarRange range: Range<Int>) -> Range<Int> {
        graphemeMap().characterRange(forScalarRange: range)
    }

    func utf16Offset(forCharacterIndex charIndex: Int) -> Int {
        graphemeMap().utf16Offset(forCharacter: charIndex)
    }

    func characterIndex(forUTF16Offset offset: Int) -> Int {
        graphemeMap().characterIndex(forUTF16: offset)
    }

    func snappedUTF16Offset(_ offset: Int) -> Int {
        graphemeMap().snappedUTF16Offset(offset)
    }

    func characterRange(forUTF16Range range: Range<Int>) -> Range<Int> {
        graphemeMap().characterRange(forUTF16Range: range)
    }

    func utf16Range(forCharacterRange range: Range<Int>) -> Range<Int> {
        graphemeMap().utf16Range(forCharacterRange: range)
    }

    // MARK: - Lines

    func line(at logicalLine: Int) -> EditorTextLine? {
        editor?.line(at: logicalLine)
    }

    /// Cached logical-line snapshot (engine line model: CRLF is one line
    /// break, terminator excluded from `text`). Cached per buffer identity.
    func lines() -> [EditorTextLine] {
        guard let document else { return [] }
        let key = bufferKey(document)
        if let cached = lineCache, cached.key == key {
            return cached.lines
        }
        let lines = document.editor.splitLines()
        lineCache = (key, lines)
        lineCacheBuildCount += 1
        return lines
    }

    func logicalLine(forCharacterIndex charIndex: Int) -> Int {
        guard let editor else { return 0 }
        let scalar = scalarIndex(forCharacterIndex: charIndex)
        let buffer = editor.buffer
        return buffer.lineOfChar(max(0, min(scalar, buffer.lenChars)))
    }

    func lineCharacterRange(at logicalLine: Int) -> Range<Int>? {
        guard let line = line(at: logicalLine) else { return nil }
        let map = graphemeMap()
        let lower = map.characterIndex(forScalar: line.startCharIndex)
        let upper = map.characterIndex(forScalar: line.endCharIndex)
        return lower..<max(lower, upper)
    }

    /// Character range of a logical line including its trailing line
    /// terminator (one CRLF `Character` when present). Used by pointer
    /// triple-click line selection.
    func lineCharacterRangeIncludingTerminator(at logicalLine: Int) -> Range<Int>? {
        guard let document, let line = line(at: logicalLine) else { return nil }
        let map = graphemeMap()
        let lower = map.characterIndex(forScalar: line.startCharIndex)
        let upperScalar: Int
        if logicalLine + 1 < document.editor.logicalLineCount {
            upperScalar = document.editor.buffer.lineStartChar(logicalLine + 1)
        } else {
            upperScalar = line.endCharIndex
        }
        let upper = map.characterIndex(forScalar: upperScalar)
        return lower..<max(lower, upper)
    }

    func lineRangeIncludingTerminator(at characterIndex: Int) -> Range<Int> {
        let total = characterCount
        guard total > 0 else { return 0..<0 }
        let clamped = max(0, min(characterIndex, total))
        let line = logicalLine(forCharacterIndex: clamped)
        return lineCharacterRangeIncludingTerminator(at: line) ?? 0..<0
    }

    /// 0-based logical line and unexpanded **Character** column (the
    /// shell-facing UI/accessibility contract) at a Character index. The
    /// engine's `lineAndCharacterColumn` counts scalar offsets; flags,
    /// combining clusters, ZWJ emoji and Devanagari conjuncts span more
    /// than one scalar, so this boundary converts back to the Character
    /// offset within the line (matching the pre-U3 shell column).
    func lineAndCharacterColumn(forCharacterIndex charIndex: Int) -> (line: Int, column: Int) {
        guard editor != nil else { return (0, 0) }
        let map = graphemeMap()
        let clamped = map.clampCharacterIndex(charIndex)
        let scalar = map.scalarIndex(forCharacter: clamped)
        let line = logicalLine(forScalarIndex: scalar)
        let lineStart = lineCharacterRange(at: line)?.lowerBound ?? 0
        return (line, max(0, clamped - lineStart))
    }

    private func logicalLine(forScalarIndex scalar: Int) -> Int {
        guard let editor else { return 0 }
        let buffer = editor.buffer
        return buffer.lineOfChar(max(0, min(scalar, buffer.lenChars)))
    }

    /// Character-based line/column at an engine scalar offset without
    /// building the document-wide grapheme map: only the caret's own line
    /// is materialized. Used by the per-keystroke accessibility value so
    /// typing does not force a full-document line/grapheme rebuild when no
    /// diagnostics need Character-range mapping.
    func lineAndCharacterColumn(forScalarIndex scalar: Int) -> (line: Int, column: Int) {
        guard let editor else { return (0, 0) }
        let buffer = editor.buffer
        let clamped = max(0, min(scalar, buffer.lenChars))
        let line = buffer.lineOfChar(clamped)
        let lineStart = buffer.lineStartChar(line)
        let lineRange = buffer.lineRangeChar(line)
        var contentEnd = lineRange.upperBound
        if contentEnd > lineStart {
            let last = buffer.slice((contentEnd - 1)..<contentEnd)
            if last == "\n" {
                contentEnd -= 1
                if contentEnd > lineStart,
                   buffer.slice((contentEnd - 1)..<contentEnd) == "\r"
                {
                    contentEnd -= 1
                }
            } else if last == "\r" {
                contentEnd -= 1
            }
        }
        let contentScalars = max(0, contentEnd - lineStart)
        let offsetScalar = max(0, min(clamped - lineStart, contentScalars))
        guard offsetScalar > 0, let textLine = editor.line(at: line) else {
            return (line, 0)
        }
        var consumed = 0
        var column = 0
        for character in textLine.text {
            let scalarCount = character.unicodeScalars.count
            if consumed + scalarCount > offsetScalar { break }
            consumed += scalarCount
            column += 1
            if consumed == offsetScalar { break }
        }
        return (line, column)
    }

    func lineAndDisplayColumn(forCharacterIndex charIndex: Int) -> (line: Int, column: Int) {
        guard let editor else { return (0, 0) }
        let scalar = scalarIndex(forCharacterIndex: charIndex)
        return editor.lineAndDisplayColumn(forCharIndex: scalar)
    }

    var isWrapEnabled: Bool {
        editor?.config.wrapEnabled ?? false
    }

    /// Display row of a Character index using the engine's fold+wrap layout
    /// position (the same mapping `caretRect` paints at). Derived from the
    /// engine caret rect so a caret on a soft-wrap continuation row reports
    /// that visual row rather than the logical line's first row.
    func displayRow(forCharacterIndex charIndex: Int) -> Int {
        displayPosition(forCharacterIndex: charIndex).displayRow
    }

    func displayPosition(
        forCharacterIndex charIndex: Int
    ) -> (displayRow: Int, logicalLine: Int, displayColumn: Int) {
        guard let editor else { return (0, 0, 0) }
        let scalar = scalarIndex(forCharacterIndex: charIndex)
        let (line, column) = editor.lineAndDisplayColumn(forCharIndex: scalar)
        let rect = editor.caretRect(
            forCharIndex: scalar, scrollOffset: .zero,
            widthPoints: viewportWidth, options: layoutOptions)
        let lineHeight = CGFloat(editor.activeLayoutContext.lineHeight)
        let row: Int
        if lineHeight > 0 {
            row = max(0, Int(floor((rect.minY - contentInsetTop) / lineHeight)))
        } else {
            row = editor.displayRowForLogicalLine(line, widthPoints: viewportWidth) ?? line
        }
        let advance = CGFloat(editor.activeLayoutContext.charAdvance)
        // The caret rect's x is content-space relative to textLeftInset, so
        // its offset divided by advance is the wrapped display column
        // (including any continuation indent).
        let columnFromRect: Int
        if advance > 0 {
            columnFromRect = max(0, Int(((rect.minX - textLeftInset) / advance).rounded()))
        } else {
            columnFromRect = column
        }
        return (row, line, columnFromRect)
    }

    func displayRow(forLogicalLine line: Int) -> Int? {
        editor?.displayRowForLogicalLine(line, widthPoints: viewportWidth)
    }

    func logicalLine(forDisplayRow row: Int) -> Int? {
        editor?.logicalLineForDisplayRow(row, widthPoints: viewportWidth)
    }

    func charIndex(forLine displayLine: Int, displayColumn: Double) -> Int {
        guard let editor else { return 0 }
        let scalar = editor.charIndex(forLine: displayLine, displayColumn: displayColumn)
        return graphemeMap().characterIndex(forScalar: scalar)
    }

    /// Character index for a tap/reveal at (`displayLine`,
    /// `characterColumn`) where the column counts unexpanded `Character`s
    /// (the reveal/status convention). The engine helper speaks scalar
    /// columns, so resolve the Character prefix on the engine line model
    /// directly; combining/flag/ZWJ/Devanagari clusters count as one
    /// Character, matching the pre-U3 reveal contract.
    func charIndex(forLine displayLine: Int, characterColumn: Int) -> Int {
        guard let editor else { return 0 }
        let lineCount = max(1, editor.logicalLineCount)
        let line = max(0, min(displayLine, lineCount - 1))
        guard let range = lineCharacterRange(at: line) else { return 0 }
        let offset = max(0, min(characterColumn, range.count))
        return range.lowerBound + offset
    }

    func charIndex(forDisplayRow displayRow: Int, displayColumn: Double) -> Int {
        guard let editor else { return 0 }
        let scalar = editor.charIndex(
            forDisplayRow: displayRow, displayColumn: displayColumn,
            widthPoints: viewportWidth)
        return graphemeMap().characterIndex(forScalar: scalar)
    }

    func moveVertically(fromCharacterIndex charIndex: Int, delta: Int) -> Int {
        guard let editor else { return clampCharacterIndex(charIndex) }
        let position = displayPosition(forCharacterIndex: charIndex)
        let rows = max(1, displayRowCount)
        let targetRow = max(0, min(position.displayRow + delta, rows - 1))
        let scalar = editor.charIndex(
            forDisplayRow: targetRow,
            displayColumn: Double(position.displayColumn),
            widthPoints: viewportWidth)
        return graphemeMap().characterIndex(forScalar: scalar)
    }

    // MARK: - Point hit testing

    func characterIndex(forPoint point: CGPoint, scrollOffset: CGPoint) -> Int {
        guard let editor else { return 0 }
        let scalar = editor.charIndex(
            forPoint: point, scrollOffset: scrollOffset,
            widthPoints: viewportWidth, options: layoutOptions)
        return graphemeMap().characterIndex(forScalar: scalar)
    }

    func hitTest(forPoint point: CGPoint, scrollOffset: CGPoint) -> EditorHitTest {
        guard let editor else {
            return EditorHitTest(
                charIndex: 0, logicalLine: 0, displayRow: 0, displayColumn: 0)
        }
        return editor.hitTest(
            point, scrollOffset: scrollOffset,
            widthPoints: viewportWidth, options: layoutOptions)
    }

    func lineAndDisplayColumn(
        forPoint point: CGPoint, scrollOffset: CGPoint
    ) -> (line: Int, column: Int) {
        let hit = hitTest(forPoint: point, scrollOffset: scrollOffset)
        return (hit.logicalLine, hit.displayColumn)
    }

    func displayRow(forPoint point: CGPoint, scrollOffset: CGPoint) -> Int {
        let rows = displayRowCount
        guard rows > 0, lineHeight > 0 else { return 0 }
        let y = point.y + scrollOffset.y - contentInsetTop
        guard y.isFinite else { return 0 }
        let raw = floor(y / lineHeight)
        if raw.isNaN { return 0 }
        if raw <= 0 { return 0 }
        if raw >= CGFloat(rows - 1) { return rows - 1 }
        return Int(raw)
    }

    // MARK: - Geometry

    func caretRect(
        forCharacterIndex charIndex: Int,
        scrollOffset: CGPoint
    ) -> CGRect {
        guard let editor else {
            let x = textLeftInset - scrollOffset.x
            let y = contentInsetTop - scrollOffset.y
            return CGRect(x: x, y: y, width: charAdvance, height: lineHeight)
        }
        let scalar = scalarIndex(forCharacterIndex: charIndex)
        return editor.caretRect(
            forCharIndex: scalar, scrollOffset: scrollOffset,
            widthPoints: viewportWidth, options: layoutOptions)
    }

    func selectionRects(
        forCharacterRange range: Range<Int>,
        scrollOffset: CGPoint
    ) -> [KestrelEditor.EditorSelectionRect] {
        guard let editor else { return [] }
        let scalarRange = scalarRange(forCharacterRange: range)
        guard scalarRange.lowerBound < scalarRange.upperBound else { return [] }
        return editor.selectionRects(
            forCharRange: scalarRange, scrollOffset: scrollOffset,
            widthPoints: viewportWidth, options: layoutOptions)
    }

    func firstRect(
        forCharacterRange range: Range<Int>,
        scrollOffset: CGPoint
    ) -> CGRect {
        guard let editor else {
            return caretRect(
                forCharacterIndex: clampCharacterIndex(range.lowerBound),
                scrollOffset: scrollOffset)
        }
        let scalarRange = scalarRange(forCharacterRange: range)
        return editor.firstRect(
            forCharRange: scalarRange, scrollOffset: scrollOffset,
            widthPoints: viewportWidth, options: layoutOptions)
    }

    func contentSize() -> CGSize {
        guard let document else {
            return CGSize(
                width: textLeftInset + contentInsetLeft,
                height: contentInsetTop * 2 + lineHeight)
        }
        let editor = document.editor
        let key = ContentSizeKey(
            documentID: ObjectIdentifier(document),
            epoch: editor.bufferEpoch,
            version: editor.buffer.version,
            foldVersion: editor.foldState.version,
            wrapGeneration: editor.wrapGeneration,
            configuration: configuration,
            widthBits: viewportWidth.bitPattern,
            fontIdentity: context.fontIdentity,
            fontSizeBits: context.fontSize.bitPattern,
            advanceBits: context.charAdvance.bitPattern,
            lineHeightBits: context.lineHeight.bitPattern,
            tabWidth: tabWidth,
            lineCount: editor.logicalLineCount)
        if let cached = contentSizeCache, cached.key == key {
            return cached.size
        }
        let size = editor.contentSize(
            widthPoints: viewportWidth, options: layoutOptions)
        contentSizeCache = (key, size)
        contentSizeComputationCount += 1
        return size
    }

    func visibleDisplayRows(
        scrollOffsetY: CGFloat, viewportHeight: CGFloat
    ) -> Range<Int> {
        guard let editor else { return 0..<0 }
        return editor.visibleDisplayRows(
            scrollOffsetY: Float(scrollOffsetY),
            viewportHeight: Float(viewportHeight),
            widthPoints: viewportWidth,
            options: layoutOptions)
    }

    func visibleLogicalLines(
        scrollOffsetY: CGFloat, viewportHeight: CGFloat
    ) -> Range<Int> {
        guard let editor else { return 0..<0 }
        return editor.visibleLogicalLines(
            scrollOffsetY: Float(scrollOffsetY),
            viewportHeight: Float(viewportHeight),
            widthPoints: viewportWidth,
            options: layoutOptions)
    }

    func logicalLines(inDisplayRows range: Range<Int>) -> [Int] {
        guard let editor else { return [] }
        return editor.logicalLines(
            inDisplayRows: range, widthPoints: viewportWidth)
    }

    /// Visible logical lines in display order (one per visible display
    /// row), excluding fold-hidden lines. Used by VoiceOver page content.
    func visibleLogicalLineSequence(
        scrollOffsetY: CGFloat, viewportHeight: CGFloat
    ) -> [Int] {
        let rows = visibleDisplayRows(
            scrollOffsetY: scrollOffsetY, viewportHeight: viewportHeight)
        return logicalLines(inDisplayRows: rows)
    }
}
