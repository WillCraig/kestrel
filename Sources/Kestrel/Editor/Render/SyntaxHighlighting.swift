import Foundation

/// One run of highlighted glyphs in a document: a `Character` range
/// (the same unit the view's caret and `EditorFrameBuilder` use)
/// plus a packed `0xRRGGBBAA` colour. Produced by
/// `CoreHighlightExtractor` from a core `kestrel_frame` blob and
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
public enum CoreHighlightExtractor {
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

/// Owns the shadow kestrel-core editor that produces highlight
/// spans for the visible window (issue #39).
///
/// The shell still owns the document text; this type mirrors it
/// into a core editor handle (the `KestrelEditorHandle` bridge) seeded
/// with the same text, installs the document's language there via
/// `kestrel_editor_set_language`, and decodes the colours out of
/// `kestrel_frame` blobs for exactly the rows being painted.
/// Text edits sync incrementally into the live shadow editor
/// (one diff-scoped insert, wave-2C S3): the language stays
/// installed and core applies an incremental reparse on the next
/// frame (its `kestrel_editor_set_language` contract) instead of
/// the shell closing/reopening the editor and reinstalling the
/// language — a whole-document reseed per keystroke. A filename
/// change (document switch) still reinstalls from scratch, and
/// very large documents skip highlighting entirely (see
/// `maximumHighlightBytes`, mirroring `LargeFilePolicy`'s
/// large-file degradation). `spans(...)` runs once per rendered
/// frame, so several keystrokes between frames coalesce into the
/// one diff from the last installed text to the current text.
///
/// Results are memoized per (text, filename, first row, row count):
/// the display link asks once per rendered frame, and an unchanged
/// window reuses the last decode instead of re-requesting a frame.
///
/// Not thread-safe: main-thread use only, like the bridge.
public final class SyntaxHighlighter {
    /// Documents larger than this get no syntax colours — the
    /// wrong tool past this size even with incremental sync
    /// (see `LargeFilePolicy`); the find bar applies the same cap
    /// (`FindReplaceViewModel.maximumFindBytes`).
    public static let maximumHighlightBytes = 512 * 1024

    /// Frame width requested from core: effectively unwrapped, so
    /// display rows are logical lines and the extractor's
    /// positional zip is well-defined.
    private static let windowWidthPoints: Float = 100_000

    private var editor: KestrelEditorHandle?
    private var installedText: String?
    private var installedFilename: String?
    private var languageInstalled = false

    private struct CacheKey: Equatable {
        var firstLine: Int
        var rowCount: Int
        /// Theme identity (issue #45): spans carry remapped
        /// colours, so a theme switch must not serve the previous
        /// theme's decode from cache.
        var theme: EditorFrameBuilder.Theme
    }

    private var cachedKey: CacheKey?
    private var cachedSpans: [SyntaxHighlightSpan] = []
    /// Whether `cachedSpans` was decoded from a fetch made after
    /// the post-edit reparse-settle window (below); only settled
    /// entries may be served from cache.
    private var cachedWhileSettled = false
    /// Uptime (ns) of the last successful incremental sync; 0
    /// before the first. Core reparses edits in the background
    /// (issue #411: frames serve the edit-invalidated cache while
    /// the job is pending), so for `reparseSettleNanoseconds`
    /// after a sync every `spans` call re-requests the core frame
    /// (each request polls the job) instead of serving the cache;
    /// the first fetch after the window polls once more and only
    /// then pins. Internal for tests.
    var lastSyncUptimeNanoseconds: UInt64 = 0
    var reparseSettleNanoseconds: UInt64 = 250_000_000

    public init() {}

    deinit {
        editor?.close()
    }

    /// Drops the shadow editor and its cache (document switch).
    /// The next `spans(...)` call reinstalls from scratch.
    public func invalidate() {
        editor?.close()
        editor = nil
        installedText = nil
        installedFilename = nil
        languageInstalled = false
        cachedKey = nil
        cachedSpans = []
        cachedWhileSettled = false
        lastSyncUptimeNanoseconds = 0
    }

    /// Highlight spans for `rowCount` logical lines of `text`
    /// starting at `firstLine`, for the document at `filename`
    /// (path, extension, or display name — anything
    /// `kestrel_editor_set_language` accepts). The language call
    /// runs unconditionally on every (re)install — a missing
    /// filename installs `""`, which core #498 clears to plain
    /// text — so switching documents can never inherit the
    /// previous document's language. Empty when the language has
    /// no grammar, the document is oversized, or core reports an
    /// error: the caller paints the plain foreground, exactly as
    /// before highlighting existed.
    public func spans(
        text: String, filename: String?, firstLine: Int, rowCount: Int,
        theme: EditorFrameBuilder.Theme = .kestrelNight,
        lines: [EditorFrameBuilder.TextLine]? = nil
    ) -> [SyntaxHighlightSpan] {
        guard firstLine >= 0, rowCount > 0,
              text.utf8.count <= Self.maximumHighlightBytes
        else { return [] }

        if installedFilename != filename {
            // Document switch: install the new document's language
            // from scratch (the previous language must not leak).
            install(text: text, filename: filename)
        } else if installedText != text {
            // Same document, edited (wave-2C S3): sync the diff
            // into the live shadow editor; only a failed sync
            // falls back to a full reinstall.
            syncIncremental(text: text)
        }
        guard languageInstalled, let editor else { return [] }

        let now = DispatchTime.now().uptimeNanoseconds
        let reparsePending = lastSyncUptimeNanoseconds > 0
            && now &- lastSyncUptimeNanoseconds < reparseSettleNanoseconds
        let key = CacheKey(firstLine: firstLine, rowCount: rowCount, theme: theme)
        if !reparsePending, cachedWhileSettled, cachedKey == key {
            return cachedSpans
        }
        guard let frameBytes = editor.frame(
            firstRow: firstLine, rowCount: rowCount,
            widthPoints: Self.windowWidthPoints)
        else { return [] }
        let result = CoreHighlightExtractor.spans(
            frameBytes: frameBytes, text: text, firstLine: firstLine,
            theme: theme, lines: lines)
        cachedKey = key
        cachedSpans = result
        cachedWhileSettled = !reparsePending
        return result
    }

    /// Applies the edit from the installed text to `text` to the
    /// live shadow editor without reinstalling its language
    /// (wave-2C S3). Falls back to a full `install` when there is
    /// no live editor yet or the incremental insert fails.
    private func syncIncremental(text: String) {
        guard let editor, editor.isOpen, let old = installedText,
              editor.syncText(from: old, to: text)
        else {
            install(text: text, filename: installedFilename)
            return
        }
        installedText = text
        cachedKey = nil
        cachedSpans = []
        cachedWhileSettled = false
        lastSyncUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
    }

    /// (Re)seeds the shadow editor with `text` and installs
    /// `filename`'s language, unconditionally (issue #54): a nil
    /// or empty filename passes `""`, which core #498 clears to
    /// plain text and reports Ok; path/dotted designators with no
    /// grammar (`data.json`, `.txt`) likewise clear and report Ok.
    /// Only a bare unknown designator (`json`, `bogus`) reports
    /// false — remembered here so it is not retried per frame,
    /// with spans staying empty (plain foreground) either way.
    private func install(text: String, filename: String?) {
        editor?.close()
        let fresh = KestrelEditorHandle(text: text)
        languageInstalled = fresh.isOpen && fresh.setLanguage(filename ?? "")
        editor = fresh
        installedText = text
        installedFilename = filename
        cachedKey = nil
        cachedSpans = []
        cachedWhileSettled = false
        lastSyncUptimeNanoseconds = 0
    }
}
