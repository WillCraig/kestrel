import Foundation
import KestrelBuffer
import KestrelSyntax
import KestrelTheme

/// One run of highlighted glyphs in a document: a `Character` range
/// (the same unit the view's caret and `EditorFrameBuilder` use)
/// plus a packed `0xRRGGBBAA` colour. Produced by
/// `HighlightSpanExtractor` from a core `kestrel_frame` blob and
/// consumed by `EditorFrameBuilder.build(highlightSpans:)` so the
/// Metal renderer paints those glyphs in colour instead of the
/// plain theme foreground.
public struct SyntaxHighlightSpan: Equatable {
    public var range: Range<Int>
    public var rgba: UInt32

    public init(range: Range<Int>, rgba: UInt32) {
        self.range = range
        self.rgba = rgba
    }
}

/// Maps the colours kestrel-core paints into `kestrel_frame` glyph
/// runs (its Kestrel Night scope theme, installed by
/// `kestrel_editor_set_language`) onto the app shell's own Dracula
/// palette (issue #39).
///
/// Kestrel Night is already Dracula Colorful-derived — its scope
/// colours are the classic Dracula slots plus `blue`/`teal`
/// (`crates/theme/src/defaults.rs` in kestrel-core) — so this table
/// pins the app-side token for every colour core can emit today.
/// The mapping is deliberately exact-match: a colour core invents
/// tomorrow passes through unchanged (still sane on the Dracula
/// background) instead of being snapped to a guessed token, and
/// this table failing to cover it is visible in the unit tests
/// rather than silent on screen.
public enum SyntaxPalette {
    /// Kestrel Night's `blue` slot (parameters), not in the classic
    /// Dracula set pinned by `DraculaPalette`.
    public static let blue: UInt32 = 0x6CB6FFFF
    /// Kestrel Night's `teal` slot (properties), likewise.
    public static let teal: UInt32 = 0x57E6D9FF

    /// Every token colour `kestrel_editor_set_language` can paint,
    /// mapped to the app palette token that represents it.
    public static let coreColorMap: [UInt32: UInt32] = [
        DraculaPalette.comment: DraculaPalette.comment,
        DraculaPalette.cyan: DraculaPalette.cyan,
        DraculaPalette.green: DraculaPalette.green,
        DraculaPalette.orange: DraculaPalette.orange,
        DraculaPalette.pink: DraculaPalette.pink,
        DraculaPalette.purple: DraculaPalette.purple,
        DraculaPalette.red: DraculaPalette.red,
        DraculaPalette.yellow: DraculaPalette.yellow,
        blue: blue,
        teal: teal,
    ]

    /// The app-side colour for a core-painted `0xRRGGBBAA` value:
    /// the mapped Dracula token when core's colour is a known
    /// Kestrel Night token, otherwise the colour unchanged.
    public static func color(forCoreRGBA rgba: UInt32) -> UInt32 {
        coreColorMap[rgba] ?? rgba
    }

    /// The colour for a core-painted value under an app theme
    /// (issue #45): the theme's own remap wins (the light and
    /// high-contrast themes translate each Kestrel Night token
    /// onto their counterpart), then the identity Dracula table
    /// above, then the colour unchanged.
    public static func color(forCoreRGBA rgba: UInt32,
                             theme: EditorFrameBuilder.Theme) -> UInt32 {
        if let mapped = theme.tokenRemap[rgba] { return mapped }
        return coreColorMap[rgba] ?? rgba
    }
}

/// Extracts document highlight spans from a core `kestrel_frame`
/// blob (KDL1 — see `DisplayListCodec`).
///
/// A core frame for an unwrapped window carries, per row, one or
/// more text glyph runs split wherever the highlight colour
/// changes, followed by the row's gutter line-number run (when the
/// gutter is shown). Core's monospace shaper emits one glyph per
/// grapheme cluster with `glyph_id` set to the cluster's first
/// Unicode scalar, in left-to-right order, so glyphs zip
/// positionally onto the Swift `Character`s of the same logical
/// line. The zip is verified per line (equal counts, equal first
/// scalars); a line whose two segmentations disagree — exotic
/// grapheme clusters, lone-`\r` breaks the core rope does not
/// split — yields no spans and paints in the plain foreground
/// instead of risking mis-coloured glyphs.
///
/// Glyphs painted in core's plain-text colour
/// (`DraculaPalette.foreground`, the Kestrel Night foreground —
/// core always paints with that theme, whatever app theme is
/// active) produce no span: the frame builder's fallback paints
/// them in the app theme's foreground. The skip test runs on the
/// core colour BEFORE any app-theme remap (issue #45), so under
/// the light theme those glyphs still fall back instead of
/// being remapped into visibility-breaking near-white spans.
/// Skipping also keeps the span list to actually-coloured runs.
public enum HighlightSpanExtractor {
    /// Spans for the rows of `text` starting at logical line
    /// `firstLine`, decoded from `frameBytes` (a `kestrel_frame`
    /// blob requested for exactly those rows), with core colours
    /// remapped through `theme` (issue #45). `lines` is the
    /// caller's already-computed split of `text` (wave-2C S3: the
    /// frame builder splits once per frame and shares it here);
    /// nil splits internally. Returns empty for a malformed blob
    /// or a window with no coloured glyphs; never traps on
    /// arbitrary input.
    public static func spans(
        frameBytes: [UInt8], text: String, firstLine: Int,
        theme: EditorFrameBuilder.Theme = .kestrelNight,
        lines: [EditorFrameBuilder.TextLine]? = nil
    ) -> [SyntaxHighlightSpan] {
        guard firstLine >= 0,
              var reader = try? DisplayListReader(bytes: frameBytes)
        else { return [] }

        // One walk collects the gutter width (the x == 0 rect
        // narrower than the full-frame background rect) and the
        // text glyphs per row, in paint order. With a gutter, each
        // row's line-number run (x < gutter width) closes the row;
        // without one, rows are grouped by baseline y.
        var backgroundWidth: Float = 0
        var gutterWidth: Float = 0
        var rows: [[(glyphID: UInt32, rgba: UInt32)]] = []
        var currentRow: [(glyphID: UInt32, rgba: UInt32)] = []
        var currentRowY: Float = 0
        var sawGlyphRun = false

        while let primitive = reader.nextPrimitive() {
            switch primitive {
            case let .rect(x, _, w, _, _):
                if x == 0 {
                    if backgroundWidth == 0 { backgroundWidth = w }
                    else if w > 0, w < backgroundWidth, w > gutterWidth {
                        gutterWidth = w
                    }
                }
            case let .glyphRun(x, y, rgba, glyphOffset, glyphCount):
                if gutterWidth > 0, x < gutterWidth {
                    // Gutter line-number run closes its row.
                    rows.append(currentRow)
                    currentRow = []
                    sawGlyphRun = true
                    continue
                }
                if gutterWidth == 0, sawGlyphRun, y != currentRowY {
                    rows.append(currentRow)
                    currentRow = []
                }
                sawGlyphRun = true
                currentRowY = y
                for index in 0..<glyphCount {
                    let glyph = reader.glyph(atGlyphOffset: glyphOffset, index: index)
                    currentRow.append((glyphID: glyph.glyphID, rgba: rgba))
                }
            case .caret:
                continue
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }
        guard !rows.isEmpty else { return [] }

        let lines = lines ?? EditorFrameBuilder().splitLines(text)
        var result: [SyntaxHighlightSpan] = []
        for (slot, glyphs) in rows.enumerated() {
            let lineIndex = firstLine + slot
            guard lineIndex < lines.count else { break }
            let line = lines[lineIndex]
            let characters = Array(line.text)
            // Verify the positional zip before trusting it: core
            // glyph i must be grapheme i, identified by its first
            // Unicode scalar.
            guard glyphs.count == characters.count else { continue }
            var scalarsMatch = true
            for (glyph, character) in zip(glyphs, characters) {
                let firstScalar = character.unicodeScalars.first?.value ?? 0
                if glyph.glyphID != firstScalar {
                    scalarsMatch = false
                    break
                }
            }
            guard scalarsMatch else { continue }

            // Merge consecutive same-colour glyphs into spans;
            // core-foreground glyphs stay unspanned (see type
            // docs: the test is on the unmapped core colour).
            var runStart: Int?
            var runColor: UInt32 = 0
            for (index, glyph) in glyphs.enumerated() {
                let color = SyntaxPalette.color(forCoreRGBA: glyph.rgba, theme: theme)
                if glyph.rgba == DraculaPalette.foreground {
                    if let start = runStart {
                        result.append(SyntaxHighlightSpan(
                            range: (line.startCharIndex + start)
                                ..< (line.startCharIndex + index),
                            rgba: runColor))
                        runStart = nil
                    }
                    continue
                }
                if runStart == nil {
                    runStart = index
                    runColor = color
                } else if color != runColor {
                    result.append(SyntaxHighlightSpan(
                        range: (line.startCharIndex + runStart!)
                            ..< (line.startCharIndex + index),
                        rgba: runColor))
                    runStart = index
                    runColor = color
                }
            }
            if let runStart {
                result.append(SyntaxHighlightSpan(
                    range: (line.startCharIndex + runStart)
                        ..< (line.startCharIndex + glyphs.count),
                    rgba: runColor))
            }
        }
        return result
    }
}

/// Produces syntax highlight spans for the visible window using the
/// native Swift `KestrelSyntax` tree-sitter engine and `KestrelTheme`
/// scope colors (issue #39; migration to the Swift engine).
///
/// The shell still owns the displayed document text; this highlighter
/// parses the text into a tree-sitter tree, resolves the highlight query
/// captures to `Scope`s, maps the Kestrel Night scope colors through the
/// active app theme (`SyntaxPalette.color(forCoreRGBA:theme:)`), and
/// converts UTF-8 byte spans to the shell's `Character` ranges clipped to
/// the requested logical-line window. Very large documents skip
/// highlighting entirely (see `maximumHighlightBytes`, mirroring
/// `LargeFilePolicy`'s large-file degradation).
///
/// Results are memoized per (text, filename, first line, row count,
/// theme): the display link asks once per rendered frame, and an unchanged
/// window reuses the last decode.
///
/// Not thread-safe: main-thread use only, like the Metal editor view.
public final class SyntaxHighlighter {
    /// Documents larger than this get no syntax colours — the
    /// wrong tool past this size (see `LargeFilePolicy`); the find bar
    /// applies the same cap (`FindReplaceViewModel.maximumFindBytes`).
    public static let maximumHighlightBytes = 512 * 1024

    private static let registry = LanguageRegistry.builtin()

    /// Packed `0xRRGGBBAA` Kestrel Night color for each scope, resolved
    /// once from the built-in theme JSON.
    private static let scopeColors: [Scope: UInt32] = {
        let theme = KestrelTheme.Theme.kestrelNight()
        var map: [Scope: UInt32] = [:]
        for scope in Scope.all {
            let fg = theme.foregroundFor(scope.captureName)
            map[scope] = (UInt32(fg.r) << 24) | (UInt32(fg.g) << 16)
                | (UInt32(fg.b) << 8) | UInt32(fg.a)
        }
        return map
    }()

    private static let plainForegroundRGBA: UInt32 = {
        let fg = KestrelTheme.Theme.kestrelNight().ui.foreground
        return (UInt32(fg.r) << 24) | (UInt32(fg.g) << 16)
            | (UInt32(fg.b) << 8) | UInt32(fg.a)
    }()

    private struct CacheKey: Equatable {
        var firstLine: Int
        var rowCount: Int
        /// Theme identity (issue #45): spans carry remapped
        /// colours, so a theme switch must not serve the previous
        /// theme's decode from cache.
        var theme: EditorFrameBuilder.Theme
    }

    private var installedText: String?
    private var installedFilename: String?
    private var language: Language?
    private var parser: Parser?
    private var highlighter: Highlighter?
    private var tree: SyntaxTree?
    private var sourceBytes: [UInt8] = []
    private var fallbackSpans: [KestrelSyntax.HighlightSpan]?
    private var cachedKey: CacheKey?
    private var cachedSpans: [SyntaxHighlightSpan] = []
    private var cachedWhileSettled = false

    // Document-backed live path state (U2): source bytes/line tables are
    // cached per buffer identity (document, epoch, version) so a steady-state
    // frame only runs the visible-window highlight query; a buffer edit
    // rebuilds the cached source/tree once, never per frame.
    private var documentIdentity: ObjectIdentifier?
    private var documentEpoch: UInt64 = 0
    private var documentVersion: UInt64 = 0
    private var documentLineStartsByte: [Int] = []
    private var documentLineStartsChar: [Int] = []
    private var documentLineCount = 0
    private var documentSourceBytes: [UInt8] = []
    /// Telemetry for focused tests: number of document source/tree rebuilds,
    /// number of visible-window span requests, and the last requested logical
    /// line window and UTF-8 byte window highlighted.
    private(set) var documentStateRebuildCount = 0
    private(set) var documentSpanRequestCount = 0
    private(set) var lastRequestedLineRange: Range<Int>?
    private(set) var lastHighlightedByteRange: Range<Int>?

    /// Kept for test/source compatibility with the previous background
    /// reparse model; the native highlighter parses synchronously.
    var lastSyncUptimeNanoseconds: UInt64 = 0
    var reparseSettleNanoseconds: UInt64 = 0

    public init() {}

    /// Drops the parsed tree and cache (document switch / reset).
    public func invalidate() {
        installedText = nil
        installedFilename = nil
        language = nil
        parser = nil
        highlighter = nil
        tree = nil
        sourceBytes = []
        fallbackSpans = nil
        cachedKey = nil
        cachedSpans = []
        cachedWhileSettled = false
        lastSyncUptimeNanoseconds = 0
        documentIdentity = nil
        documentEpoch = 0
        documentVersion = 0
        documentLineStartsByte = []
        documentLineStartsChar = []
        documentLineCount = 0
        documentSourceBytes = []
        lastRequestedLineRange = nil
        lastHighlightedByteRange = nil
    }

    /// Highlight spans for `rowCount` logical lines of `text` starting at
    /// `firstLine`, for the document at `filename` (path, extension, or
    /// language designator). Empty when the language has no grammar, the
    /// document is oversized, or parsing fails: the caller paints the
    /// plain foreground.
    public func spans(
        text: String, filename: String?, firstLine: Int, rowCount: Int,
        theme: EditorFrameBuilder.Theme = .kestrelNight,
        lines: [EditorFrameBuilder.TextLine]? = nil
    ) -> [SyntaxHighlightSpan] {
        guard firstLine >= 0, rowCount > 0,
              text.utf8.count <= Self.maximumHighlightBytes
        else { return [] }

        if installedFilename != filename {
            installState(filename: filename)
            guard language != nil else { return [] }
        }
        guard let language else { return [] }

        if installedText != text {
            installedText = text
            sourceBytes = Array(text.utf8)
            fallbackSpans = nil
            tree = nil
            if language == .blood {
                fallbackSpans = Self.registry.fallbackHighlight(language, sourceBytes)
            } else if let parser {
                tree = try? parser.parse(sourceBytes)
            }
            cachedKey = nil
            cachedSpans = []
            cachedWhileSettled = false
            lastSyncUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        }
        let key = CacheKey(firstLine: firstLine, rowCount: rowCount, theme: theme)
        if cachedWhileSettled, cachedKey == key {
            return cachedSpans
        }

        let lines = lines ?? EditorFrameBuilder().splitLines(text)
        guard !lines.isEmpty else {
            cachedKey = key; cachedSpans = []; cachedWhileSettled = true
            return []
        }
        let clampedFirst = min(max(firstLine, 0), lines.count - 1)
        let clampedLast = min(clampedFirst + rowCount, lines.count) - 1
        let raw: [KestrelSyntax.HighlightSpan]
        if let fallbackSpans {
            raw = fallbackSpans
        } else if let tree, let highlighter {
            let starts = Self.lineStartByteOffsets(text)
            let startByte = clampedFirst < starts.count ? starts[clampedFirst] : sourceBytes.count
            let lastLineLength = lines[clampedLast].text.utf8.count
            let endByte = min(
                (clampedLast < starts.count ? starts[clampedLast] : sourceBytes.count)
                    + lastLineLength, sourceBytes.count)
            raw = startByte < endByte
                ? highlighter.highlight(tree, sourceBytes, startByte..<endByte)
                : []
        } else {
            raw = []
        }
        let result = Self.convertSpans(
            raw, text: text, lines: lines, firstLine: clampedFirst,
            lastLine: clampedLast, theme: theme)
        cachedKey = key
        cachedSpans = result
        cachedWhileSettled = true
        return result
    }

    /// Live document-backed highlight spans for `rowCount` logical lines
    /// starting at `firstLine` (Stage U2). Reads the attached
    /// `NativeEditorDocument`'s current buffer directly — no per-frame
    /// `document.text` materialization and no full-document line scan — and
    /// caches source bytes/line tables/tree per `(document, bufferEpoch,
    /// bufferVersion)`. The tree-sitter highlighter is queried only for the
    /// visible lines' UTF-8 byte window (plus whatever context the engine
    /// highlight query needs); results are converted to the shell's
    /// `Character` ranges from the cached line tables and only the visible
    /// line texts are materialized.
    ///
    /// Preserves the 512 KiB cap, the Blood lexical-fallback behavior, and
    /// the same theme/plain-foreground filtering as `spans(text:...)`.
    @MainActor
    public func spans(
        in document: NativeEditorDocument,
        filename: String?,
        firstLine: Int,
        rowCount: Int,
        theme: EditorFrameBuilder.Theme = .kestrelNight
    ) -> [SyntaxHighlightSpan] {
        guard firstLine >= 0, rowCount > 0 else { return [] }
        let buffer = document.editor.buffer
        guard buffer.lenBytes <= Self.maximumHighlightBytes else { return [] }
        if installedFilename != filename {
            installState(filename: filename)
            guard language != nil else { return [] }
        }
        guard let language else { return [] }
        let identity = ObjectIdentifier(document)
        let epoch = document.editor.bufferEpoch
        let version = buffer.version
        if documentIdentity != identity || documentEpoch != epoch
            || documentVersion != version
        {
            documentIdentity = identity
            documentEpoch = epoch
            documentVersion = version
            rebuildDocumentState(buffer: buffer, document: document, language: language)
        }
        let lineCount = documentLineCount
        guard lineCount > 0 else { return [] }
        let clampedFirst = min(max(firstLine, 0), lineCount - 1)
        let clampedLast = min(clampedFirst + rowCount, lineCount) - 1
        let lineRange = clampedFirst..<(clampedLast + 1)
        let key = CacheKey(
            firstLine: clampedFirst, rowCount: lineRange.count, theme: theme)
        documentSpanRequestCount += 1
        lastRequestedLineRange = lineRange
        if cachedWhileSettled, cachedKey == key {
            return cachedSpans
        }
        let startByte = documentLineStartsByte[clampedFirst]
        let lastLine = document.editor.line(at: clampedLast)?.text ?? ""
        let endByte = min(
            documentLineStartsByte[clampedLast] + lastLine.utf8.count,
            documentSourceBytes.count)
        lastHighlightedByteRange = startByte..<endByte
        let raw: [KestrelSyntax.HighlightSpan]
        if let fallbackSpans {
            raw = fallbackSpans
        } else if let tree, let highlighter {
            raw = startByte < endByte
                ? highlighter.highlight(tree, documentSourceBytes, startByte..<endByte)
                : []
        } else {
            raw = []
        }
        var lineTexts: [String] = []
        lineTexts.reserveCapacity(lineRange.count)
        for line in clampedFirst...clampedLast {
            lineTexts.append(document.editor.line(at: line)?.text ?? "")
        }
        let result = Self.convertDocumentSpans(
            raw, lineTexts: lineTexts, firstLine: clampedFirst,
            lastLine: clampedLast,
            lineStartsByte: documentLineStartsByte,
            lineStartsChar: documentLineStartsChar,
            theme: theme)
        cachedKey = key
        cachedSpans = result
        cachedWhileSettled = true
        return result
    }

    @MainActor
    private func rebuildDocumentState(
        buffer: KestrelBuffer.Buffer,
        document: NativeEditorDocument,
        language: Language
    ) {
        documentStateRebuildCount += 1
        let lines = document.editor.splitLines()
        documentLineCount = lines.count
        let graphemeMap = EditorGraphemeMap.build(from: lines)
        var byteStarts: [Int] = []
        var charStarts: [Int] = []
        byteStarts.reserveCapacity(lines.count)
        charStarts.reserveCapacity(lines.count)
        var byteOffset = 0
        for (index, line) in lines.enumerated() {
            byteStarts.append(byteOffset)
            charStarts.append(
                graphemeMap.characterIndex(forScalar: line.startCharIndex))
            byteOffset += line.text.utf8.count + line.terminatorLength
            _ = index
        }
        documentLineStartsByte = byteStarts
        documentLineStartsChar = charStarts
        // One source byte rebuild per buffer identity; frames reuse it.
        documentSourceBytes = Array(buffer.text.utf8)
        fallbackSpans = nil
        tree = nil
        if language == .blood {
            fallbackSpans = Self.registry.fallbackHighlight(language, documentSourceBytes)
        } else if let parser {
            tree = try? parser.parse(documentSourceBytes)
        }
        cachedKey = nil
        cachedSpans = []
        cachedWhileSettled = false
        lastSyncUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
    }

    /// Byte-offset → Character-index conversion for the visible line window.
    private static func documentCharacterIndex(
        forByte byte: Int,
        lineTexts: [String],
        firstLine: Int,
        lastLine: Int,
        lineStartsByte: [Int],
        lineStartsChar: [Int]
    ) -> Int {
        guard !lineTexts.isEmpty else { return 0 }
        let lineEnd = lineStartsByte[lastLine] + lineTexts[lineTexts.count - 1].utf8.count
        if byte >= lineEnd {
            return lineStartsChar[lastLine] + lineTexts[lineTexts.count - 1].count
        }
        var lo = 0
        var hi = lineTexts.count - 1
        var chosen = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lineStartsByte[firstLine + mid] <= byte {
                chosen = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        let lineIndex = firstLine + chosen
        let lineText = lineTexts[chosen]
        let lineStart = lineStartsByte[lineIndex]
        let relative = max(0, min(byte - lineStart, lineText.utf8.count))
        if relative == 0 { return lineStartsChar[lineIndex] }
        if relative >= lineText.utf8.count {
            return lineStartsChar[lineIndex] + lineText.count
        }
        var consumed = 0
        var chars = 0
        for character in lineText {
            let width = character.utf8.count
            if consumed + width > relative { break }
            consumed += width
            chars += 1
        }
        return lineStartsChar[lineIndex] + chars
    }

    private static func convertDocumentSpans(
        _ raw: [KestrelSyntax.HighlightSpan],
        lineTexts: [String],
        firstLine: Int,
        lastLine: Int,
        lineStartsByte: [Int],
        lineStartsChar: [Int],
        theme: EditorFrameBuilder.Theme
    ) -> [SyntaxHighlightSpan] {
        guard !raw.isEmpty, firstLine <= lastLine else { return [] }
        let windowStart = lineStartsByte[firstLine]
        let windowEnd = lineStartsByte[lastLine] + lineTexts[lineTexts.count - 1].utf8.count
        var result: [SyntaxHighlightSpan] = []
        for span in raw {
            if span.scope == .none { continue }
            guard let rawColor = scopeColors[span.scope] else { continue }
            if rawColor == plainForegroundRGBA { continue }
            let color = SyntaxPalette.color(forCoreRGBA: rawColor, theme: theme)
            let startByte = max(span.startByte, windowStart)
            let endByte = min(span.endByte, windowEnd)
            guard startByte < endByte else { continue }
            let startChar = documentCharacterIndex(
                forByte: startByte, lineTexts: lineTexts,
                firstLine: firstLine, lastLine: lastLine,
                lineStartsByte: lineStartsByte, lineStartsChar: lineStartsChar)
            let endChar = documentCharacterIndex(
                forByte: endByte, lineTexts: lineTexts,
                firstLine: firstLine, lastLine: lastLine,
                lineStartsByte: lineStartsByte, lineStartsChar: lineStartsChar)
            guard startChar < endChar else { continue }
            if let last = result.last, last.rgba == color,
               last.range.upperBound == startChar
            {
                result[result.count - 1].range = last.range.lowerBound..<endChar
            } else {
                result.append(SyntaxHighlightSpan(range: startChar..<endChar, rgba: color))
            }
        }
        return result
    }

    private func installState(filename: String?) {
        installedFilename = filename
        installedText = nil
        tree = nil
        sourceBytes = []
        fallbackSpans = nil
        cachedKey = nil
        cachedSpans = []
        cachedWhileSettled = false
        documentIdentity = nil
        documentEpoch = 0
        documentVersion = 0
        documentLineStartsByte = []
        documentLineStartsChar = []
        documentLineCount = 0
        documentSourceBytes = []
        language = Self.languageForDesignator(filename)
        parser = nil
        highlighter = nil
        guard let lang = language else { return }
        if lang == .blood {
            // Blood uses the lexical fallback highlighter; no tree-sitter
            // grammar ships while its compiler is not public.
            if Self.registry.fallbackHighlight(lang, []) == nil {
                language = nil
            }
            return
        }
        guard let definition = Self.registry.get(lang),
              let parser = try? definition.parser(),
              let highlighter = try? definition.highlighter()
        else {
            language = nil
            return
        }
        self.parser = parser
        self.highlighter = highlighter
    }

    private static func languageForDesignator(_ filename: String?) -> Language? {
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

    /// UTF-8 byte offset of each logical line start, matching
    /// `EditorFrameBuilder.splitLines` line breaks (`\n`, `\r\n`, `\r`).
    private static func lineStartByteOffsets(_ text: String) -> [Int] {
        var offsets: [Int] = [0]
        var byteOffset = 0
        for character in text {
            byteOffset += character.utf8.count
            if character == "\n" || character == "\r" || character == "\r\n" {
                offsets.append(byteOffset)
            }
        }
        return offsets
    }

    private static func characterIndex(
        forByte byte: Int, lines: [EditorFrameBuilder.TextLine], lineStarts: [Int],
        firstLine: Int, lastLine: Int
    ) -> Int {
        var lo = firstLine
        var hi = lastLine
        var chosen = firstLine
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= byte {
                chosen = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        let line = lines[chosen]
        let lineByteStart = lineStarts[chosen]
        let limit = lineByteStart + line.text.utf8.count
        let clamped = max(lineByteStart, min(byte, limit))
        if clamped >= limit {
            return line.startCharIndex + line.text.count
        }
        let relative = clamped - lineByteStart
        var consumed = 0
        var chars = 0
        for character in line.text {
            if consumed + character.utf8.count > relative { break }
            consumed += character.utf8.count
            chars += 1
        }
        return line.startCharIndex + chars
    }

    private static func convertSpans(
        _ raw: [KestrelSyntax.HighlightSpan], text: String,
        lines: [EditorFrameBuilder.TextLine], firstLine: Int, lastLine: Int,
        theme: EditorFrameBuilder.Theme
    ) -> [SyntaxHighlightSpan] {
        guard !raw.isEmpty else { return [] }
        let lineStarts = lineStartByteOffsets(text)
        guard lineStarts.count > lastLine else { return [] }
        var result: [SyntaxHighlightSpan] = []
        for span in raw {
            if span.scope == .none { continue }
            guard let rawColor = scopeColors[span.scope] else { continue }
            if rawColor == plainForegroundRGBA { continue }
            let color = SyntaxPalette.color(forCoreRGBA: rawColor, theme: theme)
            let startByte = max(span.startByte, lineStarts[firstLine])
            let lastLineEnd = lineStarts[lastLine] + lines[lastLine].text.utf8.count
            let endByte = min(span.endByte, lastLineEnd)
            guard startByte < endByte else { continue }
            let startChar = characterIndex(
                forByte: startByte, lines: lines, lineStarts: lineStarts,
                firstLine: firstLine, lastLine: lastLine)
            let endChar = characterIndex(
                forByte: endByte, lines: lines, lineStarts: lineStarts,
                firstLine: firstLine, lastLine: lastLine)
            guard startChar < endChar else { continue }
            if let last = result.last, last.rgba == color,
               last.range.upperBound == startChar {
                result[result.count - 1].range = last.range.lowerBound..<endChar
            } else {
                result.append(SyntaxHighlightSpan(range: startChar..<endChar, rgba: color))
            }
        }
        return result
    }
}
