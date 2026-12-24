import KestrelBuffer
import KestrelRender
import KestrelSyntax
import KestrelTestSupport
import KestrelText
import KestrelTheme
import XCTest

@testable import KestrelEditor

private func frameParityFoldLines(_ text: String, _ startRow: Int, _ endRow: Int) -> FoldRange {
    let buffer = Buffer.fromText(text)
    let startChar = buffer.lineStartChar(startRow)
    let endChar = buffer.lineStartChar(endRow)
    return FoldRange(
        startByte: buffer.charToByte(startChar),
        endByte: buffer.charToByte(endChar),
        startRow: startRow, endRow: endRow)
}

private func frameParityTheme() -> FrameTheme {
    var t = FrameTheme.default
    t.foldBackground = 0x1122_33FF
    t.foldPlaceholder = 0x4455_66FF
    return t
}

private func frameParityGlyphText(_ glyphs: [EncodedGlyph]) -> String {
    var s = ""
    for g in glyphs {
        if let scalar = UnicodeScalar(g.glyphID) { s.unicodeScalars.append(scalar) }
    }
    return s
}

private func frameParityGlyphRuns(_ frame: EncodedFrame, rgba: UInt32? = nil)
    -> [(x: Float, y: Float, rgba: UInt32, glyphs: [EncodedGlyph])]
{
    frame.primitives.compactMap { p in
        guard case .glyphRun(let x, let y, let r, let glyphs) = p else { return nil }
        if let rgba = rgba, r != rgba { return nil }
        return (x, y, r, glyphs)
    }
}

private func frameParityPlaceholderRuns(_ frame: EncodedFrame, _ theme: FrameTheme) -> [String] {
    frameParityGlyphRuns(frame, rgba: theme.foldPlaceholder).map {
        frameParityGlyphText($0.glyphs)
    }
}

private func frameParityGutterRuns(_ frame: EncodedFrame, _ theme: FrameTheme) -> [String] {
    frameParityGlyphRuns(frame, rgba: theme.gutterForeground).map {
        frameParityGlyphText($0.glyphs)
    }
}

private func frameParityRects(_ frame: EncodedFrame, rgba: UInt32) -> [(Float, Float, Float, Float)]
{
    frame.primitives.compactMap { p in
        guard case .rect(let x, let y, let w, let h, let r) = p, r == rgba else { return nil }
        return (x, y, w, h)
    }
}

private func frameParityFoldBackgroundRects(_ frame: EncodedFrame, _ theme: FrameTheme)
    -> [(Float, Float, Float, Float)]
{
    frameParityRects(frame, rgba: theme.foldBackground)
}

private func frameParitySelectionRects(_ frame: EncodedFrame, _ theme: FrameTheme)
    -> [(Float, Float, Float, Float)]
{
    frameParityRects(frame, rgba: theme.selection)
}

private func frameParityCarets(_ frame: EncodedFrame) -> [(
    x: Float, y: Float, h: Float, rgba: UInt32
)] {
    frame.primitives.compactMap { p in
        guard case .caret(let x, let y, let h, let rgba) = p else { return nil }
        return (x, y, h, rgba)
    }
}

private func frameParityCountGlyphs(_ frame: EncodedFrame, _ rgba: UInt32) -> Int {
    frameParityGlyphRuns(frame, rgba: rgba).reduce(0) { $0 + $1.glyphs.count }
}

private func frameParityPack(_ color: Rgba) -> UInt32 {
    (UInt32(color.r) << 24) | (UInt32(color.g) << 16) | (UInt32(color.b) << 8) | UInt32(color.a)
}

private func frameParityFnv(_ bytes: [UInt8]) -> UInt64 {
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for b in bytes {
        hash ^= UInt64(b)
        hash = hash &* 0x0000_0100_0000_01B3
    }
    return hash
}

private let frameParityTokens: [String] = [
    "a", "let x = 1;", "\t", "中", "e\u{301}", "👍", " ", "word",
]

private func frameParityDoc(_ rng: inout SplitMix64) -> String {
    let lineCount = Int(rng.next() % 6)
    var lines: [String] = []
    for _ in 0..<lineCount {
        let tokenCount = Int(rng.next() % 25)
        var line = ""
        for _ in 0..<tokenCount {
            line += frameParityTokens[Int(rng.next() % UInt64(frameParityTokens.count))]
        }
        lines.append(line)
    }
    return lines.joined(separator: "\n")
}

/// Ports the remaining frame.rs tests (core/crates/editor/src/frame.rs).
final class FrameParityTests: XCTestCase {
    // core/crates/editor/src/frame.rs::highlight_sweep_resolves_nested_overlaps_last_wins
    func testHighlightSweepResolvesNestedOverlapsLastWins() {
        let editor = Editor.fromText(String(repeating: "x", count: 120))
        editor.setHighlights([
            KestrelEditor.HighlightSpan.new(0..<100, 0xFF00_00FF),
            KestrelEditor.HighlightSpan.new(10..<20, 0x00FF_00FF),
            KestrelEditor.HighlightSpan.new(30..<40, 0x0000_FFFF),
        ])
        let frame = editor.frame(Viewport(0, 1, 1_400))
        XCTAssertEqual(frameParityCountGlyphs(frame, 0x00FF_00FF), 10, "B glyphs")
        XCTAssertEqual(frameParityCountGlyphs(frame, 0x0000_FFFF), 10, "C glyphs")
        XCTAssertEqual(
            frameParityCountGlyphs(frame, 0xFF00_00FF), 80,
            "A glyphs outside B/C (incl. after expiry)")
        XCTAssertEqual(
            frameParityCountGlyphs(frame, FrameTheme.default.foreground), 20,
            "uncovered tail paints foreground")
    }

    // core/crates/editor/src/frame.rs::highlight_sweep_filters_spans_before_the_viewport
    func testHighlightSweepFiltersSpansBeforeTheViewport() {
        let text = (0..<300).map { _ in "abcdefghij" }.joined(separator: "\n")
        let editor = Editor.fromText(text)
        editor.setHighlights([
            KestrelEditor.HighlightSpan.new(0..<5, 0xFF00_00FF),
            KestrelEditor.HighlightSpan.new((250 * 11)..<(250 * 11 + 5), 0x00FF_00FF),
        ])
        let frame = editor.frame(Viewport(240, 20, 400))
        XCTAssertEqual(frameParityCountGlyphs(frame, 0xFF00_00FF), 0, "line-0 span filtered out")
        XCTAssertEqual(
            frameParityCountGlyphs(frame, 0x00FF_00FF), 5, "line-250 span paints its glyphs")
        XCTAssertGreaterThan(frameParityCountGlyphs(frame, FrameTheme.default.foreground), 0)
        XCTAssertNoThrow(try encode(frame))
    }

    // core/crates/editor/src/frame.rs::stale_and_out_of_range_highlights_are_ignored_safely
    func testStaleAndOutOfRangeHighlightsAreIgnoredSafely() throws {
        let editor = Editor.fromText("abc")
        editor.setHighlights([
            KestrelEditor.HighlightSpan.new(100..<200, 0xFF00_00FF),
            KestrelEditor.HighlightSpan.new(2..<2, 0x00FF_00FF),
            KestrelEditor.HighlightSpan.new(0..<Int.max, 0x0000_FFFF),
        ])
        let frame = editor.frame(Viewport(0, 1, 300))
        XCTAssertNoThrow(try encode(frame))
        XCTAssertEqual(frameParityCountGlyphs(frame, 0x0000_FFFF), 3)
    }

    // core/crates/editor/src/frame.rs::syntax_spans_convert_bytes_scopes_and_stale_ranges
    func testSyntaxSpansConvertBytesScopesAndStaleRanges() throws {
        let editor = Editor.fromText("héllo fn x")
        let theme = Theme.kestrelNight()
        editor.setSyntaxHighlights(
            [
                KestrelSyntax.HighlightSpan(startByte: 7, endByte: 9, scope: .keyword),
                KestrelSyntax.HighlightSpan(startByte: 0, endByte: 6, scope: .none),
                KestrelSyntax.HighlightSpan(startByte: 3, endByte: 3, scope: .string),
                KestrelSyntax.HighlightSpan(startByte: 9_000, endByte: 9_100, scope: .string),
            ], theme: theme)
        let expected = frameParityPack(theme.styleFor("keyword").foreground)
        XCTAssertEqual(editor.highlights, [KestrelEditor.HighlightSpan.new(6..<8, expected)])
        let frame = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(
            frameParityCountGlyphs(frame, expected), 2,
            "\"fn\" paints in the keyword colour")
        XCTAssertNoThrow(try encode(frame))
    }

    // core/crates/editor/src/frame.rs::wrap_span_at_line_boundaries_stays_in_sync
    func testWrapSpanAtLineBoundariesStaysInSync() throws {
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText("ab\ncd\nef"), config)
        let viewport = Viewport(0, 6, 120)
        _ = editor.frame(viewport)
        let at: (Int) -> EditorCommand = { pos in
            .setSelections(SelectionSet([.cursor(pos)]))
        }
        let commands: [EditorCommand] = [
            at(2), .insertText("x"), at(3), .deleteForward, at(0), .insertText("y"), at(7),
            .backspace, .undo, .undo,
        ]
        for command in commands {
            _ = try editor.handle(command)
            let frame = editor.frame(viewport)
            let fresh = Editor.withConfig(Buffer.fromText(editor.buffer.text), config)
            _ = try fresh.handle(.setSelections(editor.selections))
            XCTAssertEqual(frame, fresh.frame(viewport), "boundary edit desynced wrap")
        }
        XCTAssertEqual(editor.buffer.text, "abxcd\nef")
    }

    // core/crates/editor/src/frame.rs::long_lines_clip_glyphs_to_the_viewport
    func testLongLinesClipGlyphsToTheViewport() throws {
        let text = String(repeating: "x", count: 5_000) + "\nshort"
        let editor = Editor.fromText(text)
        let frame = editor.frame(Viewport(0, 2, 400))
        let fg = FrameTheme.default.foreground
        let textGlyphs = frameParityCountGlyphs(frame, fg)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let textWidth = 400 - editor.gutterWidth
        let maxLineGlyphs = Int(textWidth / advance) + 2
        XCTAssertLessThanOrEqual(
            textGlyphs, maxLineGlyphs + 5,
            "clipped line + short: \(textGlyphs) glyphs, fit ~= \(maxLineGlyphs)")
        let firstIDs = frameParityGlyphRuns(frame, rgba: fg).compactMap { $0.glyphs.first?.glyphID }
        XCTAssertEqual(firstIDs.first, UInt32(UInt8(ascii: "x")))
        let blob = try encode(frame)
        XCTAssertLessThan(blob.count, 4_000, "blob must be O(viewport), got \(blob.count) bytes")
        XCTAssertEqual(try decode(blob), frame)
    }

    // core/crates/editor/src/frame.rs::selection_rects_clip_to_the_viewport
    func testSelectionRectsClipToTheViewport() throws {
        let text = String(repeating: "x", count: 5_000)
        let editor = Editor.fromText(text)
        _ = try editor.handle(.setSelections(SelectionSet([Selection(anchor: 0, head: 5_000)])))
        let frame = editor.frame(Viewport(0, 1, 400))
        let theme = FrameTheme.default
        let textWidth = 400 - editor.gutterWidth
        let rects = frameParitySelectionRects(frame, theme)
        XCTAssertEqual(rects.count, 1, "\(rects)")
        XCTAssertEqual(rects[0].0, editor.gutterWidth, accuracy: 1e-4)
        XCTAssertLessThanOrEqual(
            rects[0].2, textWidth + 1e-4,
            "selection width \(rects[0].2) clipped to text width \(textWidth)")
    }

    // core/crates/editor/src/frame.rs::caret_past_the_clip_edge_is_still_emitted
    func testCaretPastTheClipEdgeIsStillEmitted() throws {
        let text = String(repeating: "x", count: 5_000)
        let editor = Editor.fromText(text)
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(4_999)])))
        let frame = editor.frame(Viewport(0, 1, 400))
        let carets = frameParityCarets(frame)
        XCTAssertEqual(carets.count, 1)
        XCTAssertGreaterThan(carets[0].x, 400.0, "caret x stays off-screen: \(carets[0].x)")
    }

    // core/crates/editor/src/frame.rs::giant_single_line_shapes_only_a_prefix
    func testGiantSingleLineShapesOnlyAPrefix() throws {
        let text = String(repeating: "x", count: 1024 * 1024)
        let editor = Editor.fromText(text)
        let frame = editor.frame(Viewport(0, 1, 400))
        let fg = FrameTheme.default.foreground
        let textGlyphs = frameParityCountGlyphs(frame, fg)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let fit = Int((400 - editor.gutterWidth) / advance) + 2
        XCTAssertLessThanOrEqual(
            textGlyphs, fit + 5,
            "visible glyphs bounded by viewport: \(textGlyphs) vs fit \(fit)")
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(text.utf8.count)])))
        let frame2 = editor.frame(Viewport(0, 1, 400))
        XCTAssertEqual(frameParityCarets(frame2).count, 1)
    }

    // core/crates/editor/src/frame.rs::giant_single_line_wrapped_shapes_segments_only
    func testGiantSingleLineWrappedShapesSegmentsOnly() throws {
        let text = String(repeating: "x", count: 200_000)
        let editor = Editor.fromText(text)
        editor.setWrapEnabled(true)
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(0)])))
        let frame = editor.frame(Viewport(0, 5, 400))
        XCTAssertEqual(frameParityCarets(frame).count, 1)
        XCTAssertNoThrow(try encode(frame))
    }

    // core/crates/editor/src/frame.rs::shape_prefix_helpers_bound_the_work
    func testShapePrefixHelpersBoundTheWork() {
        XCTAssertEqual(shapePrefixChars(800, 8), 1024)
        XCTAssertEqual(shapePrefixChars(800, 0), Int.max)
        XCTAssertEqual(shapePrefixChars(800, Float.nan), Int.max)
        XCTAssertEqual(shapePrefixChars(Float.infinity, 8), Int.max)
        XCTAssertEqual(clipToPrefix("abcdef", 3), "abc")
        XCTAssertEqual(clipToPrefix("abc", 3), "abc")
        XCTAssertEqual(clipToPrefix("abc", Int.max), "abc")
        XCTAssertEqual(clipToPrefix("éééé", 2), "éé")
        XCTAssertEqual(clipToPrefix("éééé", 0), "")
        XCTAssertEqual(clipToPrefix("aébc", 2), "aé")
    }

    // core/crates/editor/src/frame.rs::wrapped_fold_frame_marks_every_header_segment_and_suffixes_last
    func testWrappedFoldFrameMarksEveryHeaderSegmentAndSuffixesLast() throws {
        let text =
            "let value = compute(alpha, beta, gamma, delta);\nQQQQ hidden one\nQQQQ hidden two\nend();"
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText(text), config)
        editor.setFoldRanges([frameParityFoldLines(text, 0, 2)])
        editor.applyFoldAction(.close, line: 0)
        let theme = frameParityTheme()
        let width: Float = 400
        let frame = editor.frameWithTheme(Viewport(0, 6, width), theme: theme)
        XCTAssertNoThrow(try encode(frame))

        let info = editor.lastFrameInfo!
        let headerRows = info.rows.filter { $0.logicalLine == 0 }
        XCTAssertGreaterThanOrEqual(
            headerRows.count, 2,
            "long header wraps across segments: \(info.rows)")
        XCTAssertTrue(headerRows.allSatisfy { $0.fold != nil })
        XCTAssertTrue(info.rows.allSatisfy { $0.logicalLine != 1 && $0.logicalLine != 2 })

        let rects = frameParityFoldBackgroundRects(frame, theme)
        XCTAssertEqual(rects.count, headerRows.count)

        XCTAssertEqual(frameParityPlaceholderRuns(frame, theme), ["  ... 2 lines"])
        let lineHeight = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize).lineHeight
        let suffixY = frameParityGlyphRuns(frame, rgba: theme.foldPlaceholder).first?.y
        XCTAssertNotNil(suffixY)
        let firstSlot = info.rows.firstIndex { $0.logicalLine == 0 }!
        let lastHeaderSlot = firstSlot + headerRows.count - 1
        XCTAssertGreaterThan(
            suffixY!, Float(lastHeaderSlot) * lineHeight,
            "suffix baseline sits on the last header row")
        XCTAssertLessThan(
            suffixY!, Float(lastHeaderSlot + 1) * lineHeight,
            "suffix baseline within the last header row")

        let total = editor.displayRowCount(widthPoints: width)
        XCTAssertEqual(total, info.totalDisplayRows)
        for row in info.rows {
            XCTAssertEqual(
                editor.logicalLineForDisplayRow(row.displayRow, widthPoints: width),
                row.logicalLine)
        }
        XCTAssertNil(editor.logicalLineForDisplayRow(total, widthPoints: width))
        XCTAssertNil(editor.displayRowForLogicalLine(4, widthPoints: width))
        XCTAssertEqual(editor.displayRowForLogicalLine(0, widthPoints: width), 0)
        XCTAssertEqual(editor.displayRowForLogicalLine(1, widthPoints: width), 0)
        XCTAssertEqual(editor.displayRowForLogicalLine(2, widthPoints: width), 0)
    }

    // core/crates/editor/src/frame.rs::long_header_clips_or_omits_the_fold_suffix
    func testLongHeaderClipsOrOmitsTheFoldSuffix() throws {
        let longHeader = String(repeating: "x", count: 240)
        let text = longHeader + "\nhidden\ntail\n"
        let editor = Editor.fromText(text)
        editor.setFoldRanges([frameParityFoldLines(text, 0, 1)])
        editor.applyFoldAction(.close, line: 0)
        let theme = frameParityTheme()
        let frame = editor.frameWithTheme(Viewport(0, 3, 160), theme: theme)
        XCTAssertNoThrow(try encode(frame))
        XCTAssertTrue(
            frameParityPlaceholderRuns(frame, theme).isEmpty,
            "a header wider than the viewport shows no suffix")
        XCTAssertEqual(frameParityFoldBackgroundRects(frame, theme).count, 1)
    }

    // core/crates/editor/src/frame.rs::relative_line_numbers_count_folded_visible_lines_not_wrap_rows
    func testRelativeLineNumbersCountFoldedVisibleLinesNotWrapRows() {
        let plain = "L0\nL1\nL2 hidden\nL3 hidden\nL4\nL5 cursor\nL6\nL7"
        let wrapped =
            "L0000000000000000000000000000000000\nL1111111111111111111111111111111111\nL2 hidden\nL3 hidden\nL4444444444444444444444444444444444\nL5555555555555555555555555555555555 cursor\nL6666666666666666666666666666666666\nL7777777777777777777777777777777777"
        for wrap in [false, true] {
            let text = wrap ? wrapped : plain
            let config = EditorConfig(wrapEnabled: wrap)
            let editor = Editor.withConfig(Buffer.fromText(text), config)
            _ = try? editor.handle(
                .setSelections(
                    SelectionSet([.cursor(editor.buffer.lineStartChar(5))])))
            editor.setRelativeLineNumbers(true)
            editor.setFoldRanges([frameParityFoldLines(text, 1, 3)])
            editor.applyFoldAction(.close, line: 1)
            let theme = frameParityTheme()
            let width: Float = wrap ? 180 : 420
            let frame = editor.frameWithTheme(Viewport(0, 20, width), theme: theme)
            XCTAssertEqual(
                frameParityGutterRuns(frame, theme),
                ["3", "2", "1", "6", "1", "2"], "wrap=\(wrap)")
            let info = editor.lastFrameInfo!
            let distinct = Array(Set(info.rows.map { $0.logicalLine })).sorted()
            XCTAssertEqual(distinct, [0, 1, 4, 5, 6, 7])
            if wrap {
                XCTAssertGreaterThan(info.rows.count, 6, "wrapped lines produce continuation rows")
            }
        }
    }

    // core/crates/editor/src/frame.rs::selection_over_hidden_span_extends_header_rect_to_clip_edge
    func testSelectionOverHiddenSpanExtendsHeaderRectToClipEdge() throws {
        let text = "head\nfold header\nQQQQ1\nQQQQ2\ntail\n"
        let editor = Editor.fromText(text)
        editor.setFoldRanges([frameParityFoldLines(text, 1, 3)])
        editor.applyFoldAction(.close, line: 1)
        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: 0, head: editor.buffer.lineStartChar(4))
                ])))
        let theme = frameParityTheme()
        let width: Float = 420
        let frame = editor.frameWithTheme(Viewport(0, 4, width), theme: theme)
        let info = editor.lastFrameInfo!
        let headerSlot = info.rows.firstIndex { $0.logicalLine == 1 }!
        let lineHeight = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize).lineHeight
        let gutter = editor.gutterWidth
        let rects = frameParitySelectionRects(frame, theme)
        let headerRect = rects.first {
            abs($0.1 - Float(headerSlot) * lineHeight) < 1e-3
        }
        XCTAssertNotNil(headerRect, "selection rect on fold header row")
        let right = headerRect!.0 + headerRect!.2
        XCTAssertEqual(
            right, gutter + width - gutter, accuracy: 1e-3,
            "header selection extends to clip edge: \(headerRect!)")

        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    Selection(anchor: 0, head: 2)
                ])))
        let frame2 = editor.frameWithTheme(Viewport(0, 4, width), theme: theme)
        let rects2 = frameParitySelectionRects(frame2, theme)
        XCTAssertTrue(rects2.allSatisfy { $0.0 + $0.2 < gutter + width - gutter - 1.0 })
    }

    // core/crates/editor/src/frame.rs::carets_never_target_hidden_lines_and_multicursor_survives_folds
    func testCaretsNeverTargetHiddenLinesAndMulticursorSurvivesFolds() throws {
        let text = "head\nfold header\nQQQQ1\nQQQQ2\ntail\n"
        let editor = Editor.fromText(text)
        _ = try editor.handle(
            .setSelections(
                SelectionSet([
                    .cursor(editor.buffer.lineStartChar(2) + 1),
                    .cursor(editor.buffer.lineStartChar(4)),
                ])))
        editor.setFoldRanges([frameParityFoldLines(text, 1, 3)])
        editor.applyFoldAction(.close, line: 1)
        let theme = frameParityTheme()
        let frame = editor.frameWithTheme(Viewport(0, 4, 420), theme: theme)
        let carets = frameParityCarets(frame)
        XCTAssertEqual(carets.count, 2)
        let info = editor.lastFrameInfo!
        let headerSlot = info.rows.firstIndex { $0.logicalLine == 1 }!
        let lineHeight = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize).lineHeight
        XCTAssertTrue(
            carets.contains {
                abs($0.y - Float(headerSlot) * lineHeight) < 1e-3
            })
        for caret in carets {
            let slot = Int((caret.y / lineHeight).rounded())
            XCTAssertLessThan(slot, info.rows.count)
            XCTAssertTrue(info.rows[slot].fold != nil || info.rows[slot].logicalLine == 4)
        }
        let hidden = editor.foldState.hiddenLines
        XCTAssertTrue(
            info.rows.allSatisfy { row in
                !hidden.contains {
                    $0.lowerBound <= row.logicalLine && row.logicalLine < $0.upperBound
                }
            })
    }

    // core/crates/editor/src/frame.rs::display_cache_invalidation_rules_and_no_per_keystroke_rebuild
    func testDisplayCacheInvalidationRulesAndNoPerKeystrokeRebuild() throws {
        let text =
            "fold header line that is long enough to wrap sometimes\nQQQQ hidden one\nQQQQ hidden two\ntail line one\nvisible line two\nvisible line three\nvisible line four\n"
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText(text), config)
        editor.setFoldRanges([frameParityFoldLines(text, 0, 2)])
        editor.applyFoldAction(.close, line: 0)
        let width: Float = 220
        _ = editor.frame(Viewport(0, 8, width))
        let rebuilds = editor.display.cache.rebuilds
        let generation = editor.wrapGeneration
        _ = try editor.handle(
            .setSelections(
                SelectionSet([.cursor(editor.buffer.lineStartChar(4))])))
        _ = try editor.handle(.insertText("x"))
        _ = editor.frame(Viewport(0, 8, width))
        XCTAssertEqual(editor.wrapGeneration, generation)
        XCTAssertEqual(editor.display.cache.rebuilds, rebuilds)
        _ = editor.frame(Viewport(0, 8, width))
        XCTAssertEqual(editor.display.cache.rebuilds, rebuilds)

        editor.applyFoldAction(.open, line: 0)
        _ = editor.frame(Viewport(0, 8, width))
        XCTAssertEqual(editor.display.cache.rebuilds, rebuilds + 1)

        editor.setFoldRanges([frameParityFoldLines(text, 0, 2)])
        editor.applyFoldAction(.close, line: 0)
        _ = editor.frame(Viewport(0, 8, width))
        let beforeRewrap = editor.display.cache.rebuilds
        let genBefore = editor.wrapGeneration
        _ = editor.frame(Viewport(0, 8, 140))
        XCTAssertGreaterThan(editor.wrapGeneration, genBefore)
        XCTAssertGreaterThan(editor.display.cache.rebuilds, beforeRewrap)

        var gen = editor.wrapGeneration
        editor.setWrapEnabled(false)
        XCTAssertGreaterThan(editor.wrapGeneration, gen)
        gen = editor.wrapGeneration
        editor.setWrapEnabled(true)
        XCTAssertGreaterThan(editor.wrapGeneration, gen)
        gen = editor.wrapGeneration
        editor.setFontSize(18.0)
        XCTAssertGreaterThan(editor.wrapGeneration, gen)
        gen = editor.wrapGeneration
        editor.reseed(Buffer.fromText(text))
        XCTAssertGreaterThan(editor.wrapGeneration, gen)
    }

    // core/crates/editor/src/frame.rs::folded_wrapped_display_queries_round_trip_all_segments
    func testFoldedWrappedDisplayQueriesRoundTripAllSegments() throws {
        let text =
            "alpha beta gamma delta epsilon zeta eta theta iota kappa\nQQQQ hidden\nQQQQ hidden\nwrap me please wrap me please\nlast\n"
        let config = EditorConfig(wrapEnabled: true)
        let editor = Editor.withConfig(Buffer.fromText(text), config)
        editor.setFoldRanges([frameParityFoldLines(text, 0, 2)])
        editor.applyFoldAction(.close, line: 0)
        let width: Float = 140
        let frame = editor.frame(Viewport(0, 20, width))
        let info = editor.lastFrameInfo!
        let total = editor.displayRowCount(widthPoints: width)
        XCTAssertEqual(total, info.totalDisplayRows)
        XCTAssertGreaterThan(total, 3, "visible lines wrap into multiple rows")
        let hidden = editor.foldState.hiddenLines
        var headerRows = 0
        for row in 0..<total {
            let line = editor.logicalLineForDisplayRow(row, widthPoints: width)!
            XCTAssertFalse(hidden.contains { $0.contains(line) })
            let rowInfo = info.rows.first { $0.displayRow == row }
            XCTAssertNotNil(rowInfo, "every display row produced")
            XCTAssertEqual(rowInfo?.logicalLine, line)
            if line == 0 {
                headerRows += 1
                XCTAssertNotNil(rowInfo?.fold)
            }
        }
        XCTAssertGreaterThanOrEqual(headerRows, 2, "header wraps across segments")
        XCTAssertEqual(editor.displayRowForLogicalLine(0, widthPoints: width), 0)
        XCTAssertNil(editor.logicalLineForDisplayRow(total, widthPoints: width))
        let narrowTotal = editor.displayRowCount(widthPoints: 80)
        XCTAssertGreaterThanOrEqual(narrowTotal, total)
        XCTAssertNoThrow(try encode(frame))
    }

    // core/crates/editor/src/frame.rs::no_fold_frame_bytes_match_main_baseline
    func testNoFoldFrameBytesMatchMainBaseline() throws {
        func fixture(wrap: Bool, relative: Bool) -> [UInt8] {
            let text =
                "fn main() {\r\n    let café = \"héllo\";\n    if x {\n        y();\n    }\n    println!(\"👍\");\n}\nlast line"
            let config = EditorConfig(wrapEnabled: wrap)
            let editor = Editor.withConfig(Buffer.fromText(text), config)
            _ = try? editor.handle(
                .setSelections(
                    SelectionSet([
                        .cursor(20),
                        Selection(anchor: 4, head: 12),
                    ])))
            editor.setRelativeLineNumbers(relative)
            let frame = editor.frame(Viewport(1, 5, wrap ? 160 : 420))
            return (try? encode(frame)) ?? []
        }
        let cases: [(String, Bool, Bool, Int, UInt64)] = [
            ("unwrapped", false, false, 1166, 0x525D_F2E9_18C6_DF74),
            ("unwrapped_rel", false, true, 1166, 0xA1A5_EFDB_9BE3_8589),
            ("wrapped", true, false, 942, 0x2F3B_1FFC_E5B7_F05A),
            ("wrapped_rel", true, true, 942, 0xB27B_E9E4_BBF4_46A4),
        ]
        for (name, wrap, relative, len, hash) in cases {
            let blob = fixture(wrap: wrap, relative: relative)
            XCTAssertEqual(blob.count, len, "\(name) length drifted from main baseline")
            XCTAssertEqual(
                frameParityFnv(blob), hash, "\(name) frame bytes drifted from main baseline")
        }

        let text = "abc\ndef\nghi\n"
        let plain = Editor.fromText(text)
        let folded = Editor.fromText(text)
        folded.setFoldRanges([frameParityFoldLines(text, 0, 1)])
        let vp = Viewport(0, 3, 400)
        XCTAssertEqual(try encode(plain.frame(vp)), try encode(folded.frame(vp)))
    }

    // core/crates/editor/src/frame.rs::arbitrary_docs_and_viewports_round_trip
    func testArbitraryDocsAndViewportsRoundTrip() throws {
        var rng = SplitMix64(seed: 0xA2B1_7A41_7D0C)
        for _ in 0..<48 {
            let doc = frameParityDoc(&rng)
            let firstRow = Int(rng.next() % 8)
            let rowCount = Int(rng.next() % 8)
            let widthBits = UInt32(truncatingIfNeeded: rng.next())
            let wrap = rng.next() % 2 == 1
            let config = EditorConfig(wrapEnabled: wrap)
            let editor = Editor.withConfig(Buffer.fromText(doc), config)
            let width = Float(bitPattern: widthBits)
            let viewport = Viewport(firstRow, rowCount, width)
            let frame = editor.frame(viewport)
            let blob = try encode(frame)
            XCTAssertEqual(try decode(blob), frame)
            for p in frame.primitives {
                if case .glyphRun(let x, let y, _, let glyphs) = p {
                    XCTAssertTrue(x.isFinite && y.isFinite)
                    for g in glyphs {
                        XCTAssertTrue(g.dx.isFinite && g.dy.isFinite)
                    }
                }
            }
        }
    }

    // core/crates/editor/src/frame.rs::handle_insert_undo_round_trip
    func testHandleInsertUndoRoundTrip() throws {
        var rng = SplitMix64(seed: 0xA2B1_7A41_7D0D)
        for _ in 0..<48 {
            let doc = frameParityDoc(&rng)
            let rawPos = Int(rng.next() % 40)
            let len = doc.unicodeScalars.count
            let pos = len == 0 ? 0 : rawPos % (len + 1)
            let editor = Editor.fromText(doc)
            _ = try editor.handle(.setSelections(SelectionSet([.cursor(pos)])))
            _ = try editor.handle(.insertText("z"))
            XCTAssertEqual(editor.buffer.lenChars, len + 1)
            _ = try editor.handle(.undo)
            XCTAssertEqual(editor.buffer.text, doc)
            XCTAssertEqual(editor.selections.asSlice.first?.head, pos)
        }
    }

    // core/crates/editor/src/frame.rs::arbitrary_fold_ranges_and_viewports_never_emit_hidden_rows
    func testArbitraryFoldRangesAndViewportsNeverEmitHiddenRows() throws {
        var rng = SplitMix64(seed: 0xA2B1_7A41_7D0E)
        for _ in 0..<48 {
            let doc = frameParityDoc(&rng)
            let rangeCount = Int(rng.next() % 4)
            var rawRanges: [(Int, Int)] = []
            for _ in 0..<rangeCount {
                rawRanges.append((Int(rng.next() % 8), Int(rng.next() % 8)))
            }
            let firstRow = Int(rng.next() % 10)
            let rowCount = Int(rng.next() % 10)
            let widthBits = UInt32(truncatingIfNeeded: rng.next())
            let wrap = rng.next() % 2 == 1
            let closeAll = rng.next() % 2 == 1
            let config = EditorConfig(wrapEnabled: wrap)
            let editor = Editor.withConfig(Buffer.fromText(doc), config)
            let lineCount = editor.buffer.lineCount
            var folds: [FoldRange] = []
            for (start, end) in rawRanges where start < lineCount && end < lineCount && start < end
            {
                folds.append(frameParityFoldLines(doc, start, end))
            }
            editor.setFoldRanges(folds)
            if closeAll { editor.setFoldlevel(0) }
            let width = Float(bitPattern: widthBits)
            let viewport = Viewport(firstRow, rowCount, width)
            let frame = editor.frame(viewport)
            let blob = try encode(frame)
            XCTAssertEqual(try decode(blob), frame)
            let info = editor.lastFrameInfo!
            let hidden = editor.foldState.hiddenLines
            XCTAssertEqual(info.rows.count, info.rowCount)
            XCTAssertLessThanOrEqual(info.rowCount, rowCount)
            XCTAssertGreaterThanOrEqual(info.totalDisplayRows, info.rowCount)
            var previousRow: Int? = nil
            for row in info.rows {
                XCTAssertFalse(
                    hidden.contains {
                        $0.lowerBound <= row.logicalLine && row.logicalLine < $0.upperBound
                    })
                if let previous = previousRow {
                    XCTAssertGreaterThan(row.displayRow, previous)
                }
                previousRow = row.displayRow
            }
            let total = editor.displayRowCount(widthPoints: width)
            XCTAssertEqual(total, info.totalDisplayRows)
            for row in info.rows {
                XCTAssertEqual(
                    editor.logicalLineForDisplayRow(row.displayRow, widthPoints: width),
                    row.logicalLine)
            }
            for range in hidden {
                for hiddenLine in range.prefix(3) where hiddenLine < editor.buffer.lineCount {
                    let displayRow = editor.displayRowForLogicalLine(
                        hiddenLine, widthPoints: width)
                    XCTAssertNotNil(displayRow)
                    if let displayRow = displayRow,
                        let shown = editor.logicalLineForDisplayRow(
                            displayRow, widthPoints: width)
                    {
                        XCTAssertFalse(
                            hidden.contains {
                                $0.lowerBound <= shown && shown < $0.upperBound
                            })
                    } else {
                        XCTFail("hidden line must map to a visible header row")
                    }
                }
            }
            let logicalRange = editor.viewportLogicalLines(viewport)
            if let first = info.firstLogicalLine, let last = info.lastLogicalLine {
                XCTAssertEqual(logicalRange, first..<(last + 1))
            } else {
                XCTAssertEqual(logicalRange, 0..<0)
            }
        }
    }
}
