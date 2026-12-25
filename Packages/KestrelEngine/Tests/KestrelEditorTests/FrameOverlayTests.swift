import CoreText
import KestrelBuffer
import KestrelRender
import KestrelSyntax
import KestrelText
import XCTest

@testable import KestrelEditor

/// Additive U0-FrameOverlay engine request/theme/overlay/damage seam
/// (architecture §4.3/§4.5/§6.1–6.2/§7; UIKit cutover plan §2.7 item 4).
/// Ports the shell `EditorFrameBuilder` theme/overlay/damage contracts
/// onto scalar-offset engine types while pinning legacy output identity.
final class FrameOverlayTests: XCTestCase {
    private struct GlyphRun {
        var x: Float
        var y: Float
        var rgba: UInt32
        var glyphs: [EncodedGlyph]
    }

    private func monoFont(_ size: Float = 14) -> CTFont {
        CTFontCreateWithName("Menlo-Regular" as CFString, CGFloat(size), nil)
    }

    private func cgGlyphs(
        _ string: String,
        font: CTFont,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [UInt32] {
        var utf16 = Array(string.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let ok = CTFontGetGlyphsForCharacters(font, &utf16, &glyphs, utf16.count)
        XCTAssertTrue(ok, "test font must resolve \(string)", file: file, line: line)
        return glyphs.map { UInt32($0) }
    }

    private func glyphRuns(
        _ frame: EncodedFrame,
        rgba: UInt32? = nil
    ) -> [GlyphRun] {
        frame.primitives.compactMap { primitive in
            guard case .glyphRun(let x, let y, let runRGBA, let glyphs) = primitive else {
                return nil
            }
            if let rgba, runRGBA != rgba { return nil }
            return GlyphRun(x: x, y: y, rgba: runRGBA, glyphs: glyphs)
        }
    }

    private func rects(
        _ frame: EncodedFrame,
        rgba: UInt32
    ) -> [(x: Float, y: Float, w: Float, h: Float)] {
        frame.primitives.compactMap { primitive in
            guard case .rect(let x, let y, let w, let h, let runRGBA) = primitive,
                  runRGBA == rgba
            else { return nil }
            return (x, y, w, h)
        }
    }

    private func setSelections(_ editor: Editor, _ selections: [Selection]) {
        _ = try? editor.handle(.setSelections(SelectionSet(selections)))
    }

    private func fold(
        _ editor: Editor, headerLine: Int, hiddenThrough endLine: Int
    ) {
        let foldStart = editor.buffer.lineStartChar(headerLine)
        let foldEnd = editor.buffer.lineStartChar(endLine + 1) - 1
        editor.setFoldRanges([
            FoldRange(
                startByte: editor.buffer.charToByte(foldStart),
                endByte: editor.buffer.charToByte(foldEnd),
                startRow: headerLine, endRow: endLine)
        ])
        editor.applyFoldAction(.close, line: headerLine)
    }

    private func fnv1a64(_ bytes: [UInt8]) -> UInt64 {
        var hash: UInt64 = 0xCBF29CE484222325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001B3
        }
        return hash
    }

    // MARK: - Theme parity

    // architecture §4.5 / §6.2: rich theme covers every shell
    // EditorFrameBuilder.Theme field while legacy FrameTheme defaults and
    // the old 9-argument initializer stay source-compatible.
    func testFrameThemeDefaultsAndFrameThemeBridgeSourceCompatible() {
        let legacy = FrameTheme.default
        XCTAssertEqual(legacy.background, 0x282A36FF)
        XCTAssertEqual(legacy.gutterBackground, 0x21222CFF)
        XCTAssertEqual(legacy.currentLine, 0x44475AFF)
        XCTAssertEqual(legacy.selection, 0xBD93F966)
        XCTAssertEqual(legacy.foreground, 0xF8F8F2FF)
        XCTAssertEqual(legacy.gutterForeground, 0x6272A4FF)
        XCTAssertEqual(legacy.caret, 0xF8F8F2FF)
        XCTAssertEqual(legacy.foldBackground, 0x44475AFF)
        XCTAssertEqual(legacy.foldPlaceholder, 0x6272A4FF)

        // Old 9-argument initializer remains source-compatible.
        let custom = FrameTheme(
            background: 1, gutterBackground: 2, currentLine: 3, selection: 4,
            foreground: 5, gutterForeground: 6, caret: 7,
            foldBackground: 8, foldPlaceholder: 9)
        XCTAssertEqual(custom.background, 1)
        XCTAssertEqual(custom.gutterBackground, 2)
        XCTAssertEqual(custom.currentLine, 3)
        XCTAssertEqual(custom.selection, 4)
        XCTAssertEqual(custom.foreground, 5)
        XCTAssertEqual(custom.gutterForeground, 6)
        XCTAssertEqual(custom.caret, 7)
        XCTAssertEqual(custom.foldBackground, 8)
        XCTAssertEqual(custom.foldPlaceholder, 9)

        let bridged = EditorFrameTheme(frameTheme: legacy)
        XCTAssertEqual(bridged, EditorFrameTheme.default)
        XCTAssertEqual(bridged.currentLine, legacy.currentLine)
        XCTAssertEqual(bridged.gutterBackground, legacy.gutterBackground)
        XCTAssertEqual(bridged.gutterForeground, legacy.gutterForeground)
        XCTAssertEqual(bridged.gutterActiveForeground, legacy.gutterForeground)
        XCTAssertEqual(bridged.foldBackground, legacy.foldBackground)
        XCTAssertEqual(bridged.foldPlaceholder, legacy.foldPlaceholder)
        XCTAssertTrue(bridged.showLineNumbers)
        XCTAssertFalse(bridged.showFoldIndicator)
        XCTAssertEqual(bridged.tokenRemap, [:])
        XCTAssertEqual(bridged.vimPalette, .dracula)
        XCTAssertEqual(bridged.diagnosticError, 0xFF5555FF)
        XCTAssertEqual(bridged.diagnosticWarning, 0xF1FA8CFF)
        XCTAssertEqual(bridged.diagnosticNote, 0x8BE9FDFF)

        // Shell kestrelNight parity: no current line, no gutter.
        let night = EditorFrameTheme.kestrelNight
        XCTAssertEqual(night.background, 0x282A36FF)
        XCTAssertEqual(night.foreground, 0xF8F8F2FF)
        XCTAssertEqual(night.caret, 0xF8F8F2FF)
        XCTAssertEqual(night.selection, 0x44475AD9)
        XCTAssertNil(night.currentLine)
        XCTAssertFalse(night.showLineNumbers)

        XCTAssertEqual(EditorFrameVimPalette.dracula.normal, 0xFF79C6FF)
        XCTAssertEqual(EditorFrameVimPalette.dracula.insert, 0x50FA7BFF)
        XCTAssertEqual(EditorFrameVimPalette.dracula.visual, 0xBD93F9FF)
        XCTAssertEqual(EditorFrameVimPalette.dracula.replace, 0xFF5555FF)
        XCTAssertEqual(EditorFrameVimPalette.dracula.select, 0xFFB86CFF)
        XCTAssertEqual(
            EditorFrameVimPalette.dracula.color(for: .visualLine),
            EditorFrameVimPalette.dracula.visual)
        XCTAssertEqual(
            EditorFrameVimPalette.dracula.color(for: .selectBlock),
            EditorFrameVimPalette.dracula.select)
        XCTAssertEqual(EditorFrameVimPalette.kestrelDay.normal, 0xC2185BFF)
        XCTAssertEqual(EditorFrameVimPalette.highContrast.normal, 0xFF8FD6FF)
    }

    // Shell theme/options behavior: current-line, gutter visibility/style,
    // active/inactive line-number colours, and inset geometry are honored.
    func testThemeGutterCurrentLineAndOptions() throws {
        let text = "alpha\nbeta\ngamma"
        let editor = Editor.fromText(text)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        setSelections(editor, [Selection.cursor(8)]) // line 1 ("beta")
        let theme = EditorFrameTheme(
            background: 0x010101FF,
            foreground: 0x020202FF,
            caret: 0x030303FF,
            selection: 0x040404FF,
            currentLine: 0x112233FF,
            gutterBackground: 0x445566FF,
            gutterForeground: 0x778899FF,
            gutterActiveForeground: 0xAABBCCFF,
            showLineNumbers: true)

        let frame = editor.frame(
            EditorFrameRequest(viewport: Viewport(0, 3, 300), theme: theme))
        let gutterW = 3 * advance
        let lineHeight = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize).lineHeight
        XCTAssertEqual(
            try XCTUnwrap(rects(frame, rgba: theme.gutterBackground).first).w,
            gutterW, accuracy: 1e-4)
        let current = try XCTUnwrap(frame.primitives.compactMap {
            primitive -> (x: Float, y: Float, w: Float, h: Float)? in
            if case .rect(let x, let y, let w, let h, let rgba) = primitive,
               rgba == theme.currentLine
            {
                return (x: x, y: y, w: w, h: h)
            }
            return nil
        }.first)
        XCTAssertEqual(current.x, gutterW, accuracy: 1e-4)
        XCTAssertEqual(current.y, lineHeight, accuracy: 1e-4)
        XCTAssertEqual(current.w, 300 - gutterW, accuracy: 1e-4)
        XCTAssertEqual(current.h, lineHeight, accuracy: 1e-4)

        let numberRuns = glyphRuns(frame).filter { $0.x < gutterW }
        XCTAssertEqual(numberRuns.count, 3)
        XCTAssertEqual(
            numberRuns.filter { $0.rgba == theme.gutterActiveForeground }.count, 1)
        XCTAssertEqual(
            numberRuns.filter { $0.rgba == theme.gutterForeground }.count, 2)
        // Text starts after the gutter.
        let textRuns = glyphRuns(frame, rgba: theme.foreground)
        XCTAssertEqual(textRuns.count, 3)
        XCTAssertTrue(textRuns.allSatisfy { $0.x >= gutterW - 1e-4 })

        // Current-line and gutter options gate dynamic rendering.
        let noCurrent = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 3, 300), theme: theme,
                options: EditorFrameOptions(showCurrentLine: false)))
        XCTAssertTrue(rects(noCurrent, rgba: theme.currentLine ?? 0).isEmpty)

        let noGutter = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 3, 300), theme: theme,
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertTrue(rects(noGutter, rgba: theme.gutterBackground).isEmpty)
        XCTAssertEqual(glyphRuns(noGutter, rgba: theme.foreground).first?.x, 0)
        XCTAssertEqual(
            glyphRuns(noGutter, rgba: theme.gutterForeground).count, 0)

        let themeNoGutter = EditorFrameTheme(
            background: theme.background, foreground: theme.foreground,
            caret: theme.caret, selection: theme.selection,
            currentLine: nil, gutterBackground: theme.gutterBackground,
            gutterForeground: theme.gutterForeground,
            gutterActiveForeground: theme.gutterActiveForeground,
            showLineNumbers: false)
        let hiddenGutter = editor.frame(
            EditorFrameRequest(viewport: Viewport(0, 3, 300), theme: themeNoGutter))
        XCTAssertTrue(rects(hiddenGutter, rgba: theme.gutterBackground).isEmpty)
        XCTAssertTrue(rects(hiddenGutter, rgba: theme.currentLine ?? 0).isEmpty)

        // Shell padded gutter + insets: text sits at insetLeft + padded gutter.
        let shellOptions = EditorFrameOptions.shell
        let shellFrame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 3, 300), theme: theme, options: shellOptions))
        let padding = max(Float(6), advance * 0.75)
        let shellGutter = advance + 2 * padding
        let shellText = glyphRuns(shellFrame, rgba: theme.foreground)
        XCTAssertTrue(
            shellText.allSatisfy { abs($0.x - (14 + shellGutter)) < 1e-3 },
            "text left inset follows contentInsetLeft + padded gutter")
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        XCTAssertEqual(
            shellText.first?.y ?? -1,
            10 + metrics.ascent, accuracy: 1e-3)
    }

    // Shell fold theme fields: background/placeholder/indicator fallback
    // chains, gutter `+` indicator, hidden rows skipped.
    func testThemeFoldBackgroundPlaceholderAndIndicatorFallbacks() throws {
        let text = "header\nhidden1\nhidden2\ntail"
        let editor = Editor.fromText(text)
        fold(editor, headerLine: 0, hiddenThrough: 2)
        let gutterBackground: UInt32 = 0x111111FF
        let gutterForeground: UInt32 = 0x222222FF
        let gutterActive: UInt32 = 0x333333FF
        let theme = EditorFrameTheme(
            background: 0x000000FF,
            foreground: 0xEEEEEEFF,
            caret: 0xFFFFFF00,
            selection: 0x444444FF,
            currentLine: nil,
            gutterBackground: gutterBackground,
            gutterForeground: gutterForeground,
            gutterActiveForeground: gutterActive,
            showLineNumbers: true,
            foldBackground: nil,
            foldPlaceholder: 0,
            foldIndicator: 0,
            showFoldIndicator: true)
        let request = EditorFrameRequest(
            viewport: Viewport(0, 2, 300), theme: theme)
        let frame = editor.frame(request)
        XCTAssertEqual(editor.lastFrameInfo?.rows.map(\.logicalLine), [0, 3])
        XCTAssertEqual(
            theme.resolvedFoldBackground, gutterBackground,
            "nil foldBackground falls back to currentLine then gutterBackground")
        XCTAssertEqual(theme.resolvedFoldPlaceholder, gutterForeground)
        XCTAssertEqual(theme.resolvedFoldIndicator, gutterActive)

        let gutterW = 3 * editor.shaper.charAdvance(size: editor.fontSize)
        let foldBackground = rects(frame, rgba: gutterBackground).filter {
            $0.w > gutterW + 1e-3
        }
        XCTAssertFalse(foldBackground.isEmpty)
        XCTAssertEqual(
            foldBackground.first?.w ?? 0, 300 - gutterW, accuracy: 1e-3)
        let placeholder = glyphRuns(frame, rgba: gutterForeground).filter {
            $0.x >= gutterW - 1e-3
        }
        XCTAssertEqual(placeholder.count, 1)
        XCTAssertEqual(glyphRuns(frame, rgba: theme.foreground).count, 2)
        let indicator = glyphRuns(frame, rgba: gutterActive).filter { $0.x == 1 }
        XCTAssertEqual(indicator.count, 1)
        XCTAssertEqual(indicator.first?.glyphs.map(\.glyphID), [43]) // "+"

        // Explicit overrides win over fallbacks.
        var explicit = theme
        explicit.foldBackground = 0xAA0000FF
        explicit.foldPlaceholder = 0xBB0000FF
        explicit.foldIndicator = 0xCC0000FF
        let explicitFrame = editor.frame(
            EditorFrameRequest(viewport: Viewport(0, 2, 300), theme: explicit))
        XCTAssertFalse(rects(explicitFrame, rgba: 0xAA0000FF).isEmpty)
        XCTAssertEqual(glyphRuns(explicitFrame, rgba: 0xBB0000FF).count, 1)
        XCTAssertEqual(glyphRuns(explicitFrame, rgba: 0xCC0000FF).count, 1)

        // currentLine fallback when foldBackground nil and gutter bg 0.
        var noGutterBg = theme
        noGutterBg.gutterBackground = 0
        noGutterBg.currentLine = 0xDD0000FF
        XCTAssertEqual(
            EditorFrameTheme(frameTheme: FrameTheme.default).resolvedFoldBackground,
            FrameTheme.default.foldBackground)
        XCTAssertEqual(noGutterBg.resolvedFoldBackground, 0xDD0000FF)
        var zeroFallback = theme
        zeroFallback.gutterForeground = 0
        zeroFallback.gutterActiveForeground = 0
        zeroFallback.foldIndicator = 0
        XCTAssertEqual(zeroFallback.resolvedFoldPlaceholder, theme.foreground)
        XCTAssertEqual(zeroFallback.resolvedFoldIndicator, theme.foreground)

        // Option gates: indicator/background/placeholder.
        var noIndicator = theme
        noIndicator.showFoldIndicator = false
        let gated = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: noIndicator,
                options: EditorFrameOptions(
                    showFoldBackground: false, showFoldPlaceholder: false)))
        let gatedFoldRects = rects(gated, rgba: gutterBackground).filter {
            $0.w > gutterW + 1e-3
        }
        XCTAssertTrue(gatedFoldRects.isEmpty)
        XCTAssertTrue(
            glyphRuns(gated, rgba: gutterForeground).filter {
                $0.x >= gutterW - 1e-3
            }.isEmpty)
        XCTAssertTrue(
            glyphRuns(gated, rgba: gutterActive).filter { $0.x == 1 }.isEmpty)
    }

    // Shell issue #45 token remap: syntax source colours map to display
    // colours; overlay spans apply after stored spans; unknown colours pass
    // through; foreground is never remapped.
    func testTokenRemapAppliesToHighlightsWithOverlayWins() throws {
        let sourcePink: UInt32 = 0xFF79C6FF
        let mappedPink: UInt32 = 0xC2185BFF
        let sourceCyan: UInt32 = 0x8BE9FDFF
        let mappedCyan: UInt32 = 0x0A6D82FF
        let unknown: UInt32 = 0x12345678
        let text = "public class Foo {}"
        let editor = Editor.fromText(text)
        editor.setHighlights([
            HighlightSpan(range: 0..<6, rgba: sourcePink),
            HighlightSpan(range: 7..<10, rgba: unknown),
        ])
        let theme = EditorFrameTheme(
            background: 0x282A36FF, foreground: 0xF8F8F2FF,
            caret: 0xF8F8F2FF, selection: 0x44475AD9,
            tokenRemap: [sourcePink: mappedPink, sourceCyan: mappedCyan])
        let overlay = EditorFrameOverlay(
            highlightSpans: [HighlightSpan(range: 0..<3, rgba: sourceCyan)])
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme, overlay: overlay))
        XCTAssertEqual(theme.remapToken(sourcePink), mappedPink)
        XCTAssertEqual(theme.remapToken(unknown), unknown)
        let mappedPinkGlyphs = glyphRuns(frame, rgba: mappedPink)
            .flatMap { $0.glyphs }.count
        let mappedCyanGlyphs = glyphRuns(frame, rgba: mappedCyan)
            .flatMap { $0.glyphs }.count
        let unknownGlyphs = glyphRuns(frame, rgba: unknown)
            .flatMap { $0.glyphs }.count
        let foregroundGlyphs = glyphRuns(frame, rgba: theme.foreground)
            .flatMap { $0.glyphs }.count
        // "public" is 6 glyphs: overlay cyan wins 0..<3, mapped pink 3..<6.
        XCTAssertEqual(mappedCyanGlyphs, 3)
        XCTAssertEqual(mappedPinkGlyphs, 3)
        XCTAssertEqual(unknownGlyphs, 3) // "Foo"
        XCTAssertEqual(foregroundGlyphs, text.count - 6 - 3)
        XCTAssertTrue(glyphRuns(frame, rgba: sourcePink).isEmpty)
        XCTAssertTrue(glyphRuns(frame, rgba: sourceCyan).isEmpty)
    }

    // Review blocker 1: tokenRemap must never remap plain unhighlighted
    // foreground; only explicit stored/overlay spans remap.
    func testTokenRemapDoesNotRemapPlainForeground() throws {
        let foreground: UInt32 = 0xFAFAFAFF
        let remappedForeground: UInt32 = 0x112233FF
        let text = "plain text"
        let editor = Editor.fromText(text)
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: foreground,
            caret: foreground, selection: 0x44475AD9,
            tokenRemap: [foreground: remappedForeground])
        let plain = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertEqual(
            glyphRuns(plain, rgba: foreground).flatMap { $0.glyphs }.count,
            text.count)
        XCTAssertTrue(glyphRuns(plain, rgba: remappedForeground).isEmpty)

        // Explicit spans (even with the foreground source colour) remap.
        let explicit = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    highlightSpans: [HighlightSpan(range: 0..<5, rgba: foreground)]),
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertEqual(
            glyphRuns(explicit, rgba: remappedForeground).flatMap { $0.glyphs }.count,
            5)
        XCTAssertEqual(
            glyphRuns(explicit, rgba: foreground).flatMap { $0.glyphs }.count,
            text.count - 5)
    }

    // Review blocker 2: overlay highlight spans win overlaps by append order
    // (later array entry wins everywhere), not last-started/inner-wins.
    func testOverlayHighlightSpansWinOverlapsByAppendOrderBothDirections() throws {
        let text = "abcdefghij"
        let pink: UInt32 = 0xFF79C6FF
        let red: UInt32 = 0xFF5555FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xF8F8F2FF,
            caret: 0xF8F8F2FF, selection: 0x44475AD9)
        let options = EditorFrameOptions(showGutter: false)

        // Stored broad span then overlay inner span: overlay wins inside.
        let editorA = Editor.fromText(text)
        editorA.setHighlights([HighlightSpan(range: 0..<10, rgba: pink)])
        let frameA = editorA.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    highlightSpans: [HighlightSpan(range: 5..<8, rgba: red)]),
                options: options))
        XCTAssertEqual(
            glyphRuns(frameA, rgba: red).flatMap { $0.glyphs }.count, 3)
        XCTAssertEqual(
            glyphRuns(frameA, rgba: pink).flatMap { $0.glyphs }.count, 7)

        // Stored inner span then overlay broad span: overlay wins everywhere.
        let editorB = Editor.fromText(text)
        editorB.setHighlights([HighlightSpan(range: 5..<8, rgba: pink)])
        let frameB = editorB.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    highlightSpans: [HighlightSpan(range: 0..<10, rgba: red)]),
                options: options))
        XCTAssertEqual(
            glyphRuns(frameB, rgba: red).flatMap { $0.glyphs }.count, 10)
        XCTAssertTrue(glyphRuns(frameB, rgba: pink).isEmpty)

        // Overlay-vs-overlay order also respects later array entry.
        let editorC = Editor.fromText(text)
        let frameC = editorC.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    highlightSpans: [
                        HighlightSpan(range: 0..<10, rgba: red),
                        HighlightSpan(range: 2..<4, rgba: pink),
                    ]),
                options: options))
        XCTAssertEqual(
            glyphRuns(frameC, rgba: pink).flatMap { $0.glyphs }.count, 2)
        XCTAssertEqual(
            glyphRuns(frameC, rgba: red).flatMap { $0.glyphs }.count, 8)

        // Same-start tie with different ends: later array entry still wins.
        let editorD = Editor.fromText(text)
        let frameD = editorD.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    highlightSpans: [
                        HighlightSpan(range: 0..<10, rgba: red),
                        HighlightSpan(range: 0..<4, rgba: pink),
                    ]),
                options: options))
        XCTAssertEqual(
            glyphRuns(frameD, rgba: pink).flatMap { $0.glyphs }.count, 4)
        XCTAssertEqual(
            glyphRuns(frameD, rgba: red).flatMap { $0.glyphs }.count, 6)
    }

    // MARK: - Overlay primitives

    // Shell issues #7/#37/#51/#54: additional selection ranges in all
    // categories plus find highlights with current-match distinction/order.
    func testAdditionalSelectionsAndFindHighlightsOrdering() throws {
        let text = "abcdefghij"
        let editor = Editor.fromText(text)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        setSelections(editor, [Selection(anchor: 0, head: 1)])
        let selection: UInt32 = 0x111111FF
        let findMatch: UInt32 = 0x222222FF
        let findCurrent: UInt32 = 0x333333FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: selection,
            findHighlight: findMatch, findCurrentHighlight: findCurrent)
        let overlay = EditorFrameOverlay(
            additionalSelectionRanges: [
                1..<2, // column
                3..<4, // find
                5..<6, // yank flash
                7..<8, // incsearch
                9..<10, // visual
                0..<0, // empty ignored
            ],
            findHighlights: [
                EditorFrameFindHighlight(range: 4..<6, isCurrentMatch: false),
                EditorFrameFindHighlight(range: 5..<7, isCurrentMatch: true),
            ])
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 200), theme: theme, overlay: overlay,
                options: EditorFrameOptions(showGutter: false)))
        let selectionRects = rects(frame, rgba: selection)
        // Primary 0..<1 plus five additional ranges.
        XCTAssertEqual(selectionRects.count, 6)
        XCTAssertEqual(selectionRects.first?.x ?? -1, 0)
        for (index, rect) in selectionRects.enumerated() {
            XCTAssertEqual(rect.y, 0, accuracy: 1e-4)
            XCTAssertEqual(rect.h, editor.shaper.fontMetrics(
                .monospace(), size: editor.fontSize).lineHeight, accuracy: 1e-4)
            if index > 0 {
                XCTAssertEqual(
                    rect.x, advance * Float(2 * (index - 1) + 1), accuracy: 1e-3,
                    "additional ranges paint in array order")
                XCTAssertEqual(rect.w, advance, accuracy: 1e-3)
            }
        }
        let matchRects = rects(frame, rgba: findMatch)
        let currentRects = rects(frame, rgba: findCurrent)
        XCTAssertEqual(matchRects.count, 1)
        XCTAssertEqual(currentRects.count, 1)
        XCTAssertEqual(matchRects[0].x, 4 * advance, accuracy: 1e-3)
        XCTAssertEqual(currentRects[0].x, 5 * advance, accuracy: 1e-3)
        let indices = frame.primitives.enumerated().compactMap {
            index, primitive -> Int? in
            guard case .rect(_, _, _, _, let rgba) = primitive else { return nil }
            if rgba == findMatch { return index }
            if rgba == findCurrent { return index }
            return nil
        }
        XCTAssertEqual(indices.count, 2)
        XCTAssertLessThan(indices[0], indices[1], "current match paints after matches")

        // Fallback: without explicit find colours both use selection.
        var fallbackTheme = theme
        fallbackTheme.findHighlight = nil
        fallbackTheme.findCurrentHighlight = nil
        let fallbackFrame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 200), theme: fallbackTheme,
                overlay: overlay,
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertEqual(rects(fallbackFrame, rgba: selection).count, 8)
        XCTAssertEqual(fallbackTheme.resolvedFindHighlight, selection)
        XCTAssertEqual(fallbackTheme.resolvedFindCurrentHighlight, selection)
    }

    // Issue #194: breakpoint dots paint in the fixed gutter strip on the
    // same geometry as the problem gutter bars; duplicate/out-of-range
    // lines are ignored.
    func testBreakpointGutterDots() throws {
        let text = "one\ntwo\nthree"
        let editor = Editor.fromText(text)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x111111FF)
        let overlay = EditorFrameOverlay(breakpointLines: [2, 0, 2, 99, -1])
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 3, 400), theme: theme, overlay: overlay,
                options: EditorFrameOptions(
                    showGutter: false, contentInsetTop: 10, contentInsetLeft: 14)))
        let dots = rects(frame, rgba: 0xE74C3CFF)
        XCTAssertEqual(dots.count, 2)
        let dotSize = min(max(6, metrics.lineHeight - 8), 10)
        for dot in dots {
            XCTAssertEqual(dot.x, 3, accuracy: 1e-4)
            XCTAssertEqual(dot.w, dotSize, accuracy: 1e-4)
            XCTAssertEqual(dot.h, dotSize, accuracy: 1e-4)
        }
        let offset = max(0, (metrics.lineHeight - dotSize) / 2)
        XCTAssertEqual(dots[0].y, 10 + offset, accuracy: 1e-3)
        XCTAssertEqual(dots[1].y, 10 + metrics.lineHeight * 2 + offset, accuracy: 1e-3)
        // No breakpoint lines: no red dot primitives.
        let plain = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 3, 400), theme: theme,
                overlay: EditorFrameOverlay(breakpointLines: []),
                options: EditorFrameOptions(
                    showGutter: false, contentInsetTop: 10, contentInsetLeft: 14)))
        XCTAssertTrue(rects(plain, rgba: 0xE74C3CFF).isEmpty)
    }

    // Shell issue #47: diagnostic gutter markers (worst severity per line)
    // and squiggles with severity colours.
    func testProblemUnderlinesAndGutterMarkers() throws {
        let text = "one\ntwo\nthree\nfour"
        let editor = Editor.fromText(text)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        let error: UInt32 = 0xEE0000FF
        let warning: UInt32 = 0xFFAA00FF
        let note: UInt32 = 0x00AAFFFF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x111111FF,
            diagnosticError: error, diagnosticWarning: warning,
            diagnosticNote: note)
        let overlay = EditorFrameOverlay(
            problemUnderlines: [
                EditorFrameProblemUnderline(
                    lineIndex: 1, columnIndex: 1, length: 2, severity: .warning),
                EditorFrameProblemUnderline(
                    lineIndex: 1, columnIndex: 3, length: 1, severity: .error),
                EditorFrameProblemUnderline(
                    lineIndex: 2, columnIndex: 0, length: 0, severity: .note),
                EditorFrameProblemUnderline(
                    lineIndex: 0, columnIndex: 0, length: 1, severity: .warning),
                EditorFrameProblemUnderline(
                    lineIndex: 99, columnIndex: 0, length: 1, severity: .error),
            ])
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 4, 400), theme: theme, overlay: overlay,
                options: EditorFrameOptions(
                    showGutter: false, contentInsetTop: 10, contentInsetLeft: 14)))
        let errorRects = rects(frame, rgba: error)
        let warningRects = rects(frame, rgba: warning)
        let noteRects = rects(frame, rgba: note)
        // Gutter markers: line0 warning, line1 error (worst), line2 note.
        let markers = (errorRects + warningRects + noteRects).filter { $0.x == 3 }
        XCTAssertEqual(markers.count, 3)
        XCTAssertEqual(errorRects.filter { $0.x == 3 }.count, 1)
        XCTAssertEqual(warningRects.filter { $0.x == 3 }.count, 1)
        XCTAssertEqual(noteRects.filter { $0.x == 3 }.count, 1)
        for marker in markers {
            XCTAssertEqual(marker.w, 4, accuracy: 1e-4)
            XCTAssertEqual(marker.h, metrics.lineHeight - 6, accuracy: 1e-4)
        }
        // Line1 marker sits on the error severity and slot 1.
        let line1Marker = try XCTUnwrap(errorRects.first { $0.x == 3 })
        XCTAssertEqual(line1Marker.y, 10 + metrics.lineHeight + 3, accuracy: 1e-3)
        // Squiggles: line0 1, line1 warning 2 + error 1 = 3, total 4.
        let squiggles = (errorRects + warningRects + noteRects).filter { $0.x > 3 }
        XCTAssertEqual(squiggles.count, 4)
        XCTAssertEqual(errorRects.filter { $0.x > 3 }.count, 1)
        XCTAssertEqual(warningRects.filter { $0.x > 3 }.count, 3)
        XCTAssertTrue(noteRects.filter { $0.x > 3 }.isEmpty)
        for rect in squiggles {
            XCTAssertEqual(rect.w, advance + 0.5, accuracy: 1e-4)
            XCTAssertEqual(rect.h, 1.6, accuracy: 1e-4)
        }
        let firstErrorSquiggle = try XCTUnwrap(errorRects.first { $0.x > 3 })
        XCTAssertEqual(
            firstErrorSquiggle.x, 14 + 3 * advance, accuracy: 1e-3)
        XCTAssertEqual(
            firstErrorSquiggle.y,
            10 + metrics.lineHeight + metrics.ascent + 2, accuracy: 1e-3)
        let warningYs = Set(warningRects.filter { $0.x > 3 && $0.y > 10 }.map {
            Int(($0.y * 10).rounded())
        })
        XCTAssertTrue(
            warningYs.contains(
                Int(((10 + metrics.ascent + 2) * 10).rounded())),
            "even seam and odd drop form the wave: \(warningYs)")
        // Diagnostics paint after selection and before first glyph run.
        let firstDiagnostic = try XCTUnwrap(frame.primitives.firstIndex {
            if case .rect(_, _, _, _, let rgba) = $0 {
                return rgba == error || rgba == warning || rgba == note
            }
            return false
        })
        let firstGlyph = try XCTUnwrap(frame.primitives.firstIndex {
            if case .glyphRun = $0 { return true }
            return false
        })
        XCTAssertLessThan(firstDiagnostic, firstGlyph)
    }

    // Follow-up: squiggles deliberately align to textLeft (contentInsetLeft
    // + gutter) when a gutter is visible, unlike the shell builder's
    // contentInsetLeft-only formula (which misaligned under a gutter).
    func testDiagnosticSquiggleAlignsToTextLeftWithGutter() throws {
        let text = "one\ntwo"
        let editor = Editor.fromText(text)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let warning: UInt32 = 0xFFAA00FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x111111FF,
            gutterBackground: 0x222222FF, gutterForeground: 0x333333FF,
            gutterActiveForeground: 0x444444FF, showLineNumbers: true,
            diagnosticWarning: warning)
        let options = EditorFrameOptions.shell
        let overlay = EditorFrameOverlay(
            problemUnderlines: [
                EditorFrameProblemUnderline(
                    lineIndex: 0, columnIndex: 2, length: 1,
                    severity: .warning)
            ])
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme,
                overlay: overlay, options: options))
        let padding = max(Float(6), advance * 0.75)
        let gutter = advance + 2 * padding
        let expectedTextLeft: Float = 14 + gutter
        let squiggles = rects(frame, rgba: warning).filter { $0.x != 3 }
        XCTAssertEqual(squiggles.count, 1)
        XCTAssertEqual(
            squiggles[0].x, expectedTextLeft + 2 * advance, accuracy: 1e-3,
            "squiggle starts at gutter-offset text left, not contentInsetLeft")
    }

    // Follow-up: newline-only and empty-line selections paint the line-end
    // cell like the shell selectionRects adapter.
    func testNewlineAndEmptyLineSelectionPaintsCell() throws {
        let selection: UInt32 = 0x444444FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: selection)
        let options = EditorFrameOptions(showGutter: false)

        // "abcd\nxy" selecting the newline scalar only.
        let editor = Editor.fromText("abcd\nxy")
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        setSelections(editor, [Selection(anchor: 4, head: 5)])
        let newlineFrame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, options: options))
        let newlineRects = rects(newlineFrame, rgba: selection)
        XCTAssertEqual(newlineRects.count, 1)
        XCTAssertEqual(newlineRects[0].x, 4 * advance, accuracy: 1e-3)
        XCTAssertEqual(newlineRects[0].y, 0, accuracy: 1e-3)
        XCTAssertEqual(newlineRects[0].w, advance, accuracy: 1e-3)
        XCTAssertEqual(newlineRects[0].h, metrics.lineHeight, accuracy: 1e-3)

        // Empty line ("\n") selecting its terminator paints the col-0 cell.
        let emptyEditor = Editor.fromText("\n")
        setSelections(emptyEditor, [Selection(anchor: 0, head: 1)])
        let emptyFrame = emptyEditor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, options: options))
        let emptyRects = rects(emptyFrame, rgba: selection)
        XCTAssertEqual(emptyRects.count, 1)
        XCTAssertEqual(emptyRects[0].x, 0, accuracy: 1e-3)
        XCTAssertEqual(emptyRects[0].y, 0, accuracy: 1e-3)
        XCTAssertEqual(emptyRects[0].w, advance, accuracy: 1e-3)
        XCTAssertEqual(emptyRects[0].h, metrics.lineHeight, accuracy: 1e-3)

        // CRLF terminator selection (2 scalars) paints one cell.
        let crlf = Editor.fromText("ab\r\ncd")
        setSelections(crlf, [Selection(anchor: 2, head: 4)])
        let crlfFrame = crlf.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, options: options))
        let crlfRects = rects(crlfFrame, rgba: selection)
        XCTAssertEqual(crlfRects.count, 1)
        XCTAssertEqual(crlfRects[0].x, 2 * advance, accuracy: 1e-3)
        XCTAssertEqual(crlfRects[0].y, 0, accuracy: 1e-3)
        XCTAssertEqual(crlfRects[0].w, advance, accuracy: 1e-3)
        let crlfMetrics = crlf.shaper.fontMetrics(
            .monospace(), size: crlf.fontSize)
        XCTAssertEqual(crlfRects[0].h, crlfMetrics.lineHeight, accuracy: 1e-3)

        // Shell parity: a selection spanning the newline plus next-line text
        // paints only the next-line cell, not an extra line-end cell on row 0.
        let spanning = Editor.fromText("abcd\nxy")
        setSelections(spanning, [Selection(anchor: 4, head: 6)])
        let spanningFrame = spanning.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, options: options))
        let spanningRects = rects(spanningFrame, rgba: selection)
        XCTAssertEqual(spanningRects.count, 1)
        XCTAssertEqual(spanningRects[0].y, metrics.lineHeight, accuracy: 1e-3)
        XCTAssertEqual(spanningRects[0].x, 0, accuracy: 1e-3)
    }

    // Follow-up: padded gutter number alignment honors the associated
    // minimumPadding/ratio values (not hardcoded shell defaults).
    func testPaddedGutterNumberAlignmentUsesAssociatedPadding() throws {
        let editor = Editor.fromText("1\n2")
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x444444FF,
            gutterBackground: 0x111111FF, gutterForeground: 0x222222FF,
            gutterActiveForeground: 0x333333FF, showLineNumbers: true)
        for (minimumPadding, ratio) in [
            (Float(10), Float(0.25)), (Float(1), Float(0.5)),
        ] {
            let style = EditorGutterStyle.padded(
                minimumPadding: minimumPadding, ratio: ratio)
            let options = EditorFrameOptions(
                gutterStyle: style, contentInsetTop: 0, contentInsetLeft: 0)
            let frame = editor.frame(
                EditorFrameRequest(
                    viewport: Viewport(0, 2, 200), theme: theme,
                    options: options))
            let padding = max(minimumPadding, advance * ratio)
            let gutterW = advance + 2 * padding
            let numberRuns = glyphRuns(
                frame, rgba: theme.gutterForeground)
                .filter { $0.x < gutterW }
            XCTAssertEqual(numberRuns.count, 1)
            XCTAssertEqual(
                numberRuns[0].x, gutterW - padding - advance, accuracy: 1e-3,
                "pad \(minimumPadding)/\(ratio) should align number with gutterW - pad - width")
        }
    }

    // Follow-up: multi-cursor primary-caret rule. The current-line rect and
    // active gutter line number both use the first (sorted) primary selection.
    func testMultiCursorPrimaryCaretRuleForCurrentLineAndGutter() throws {
        let editor = Editor.fromText("aa\nbb")
        setSelections(editor, [Selection.cursor(1), Selection.cursor(4)])
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        let currentLine: UInt32 = 0x112233FF
        let activeGutter: UInt32 = 0xAABBCCFF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x444444FF,
            currentLine: currentLine, gutterBackground: 0x222222FF,
            gutterForeground: 0x333333FF,
            gutterActiveForeground: activeGutter, showLineNumbers: true)
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme,
                options: EditorFrameOptions(showGutter: true)))
        let gutterW = 3 * advance
        let currentRects = rects(frame, rgba: currentLine)
        XCTAssertEqual(currentRects.count, 1)
        XCTAssertEqual(currentRects[0].y, 0, accuracy: 1e-3,
                       "primary (first) selection is on line 0")
        XCTAssertEqual(currentRects[0].x, gutterW, accuracy: 1e-3)
        let activeRuns = glyphRuns(frame, rgba: activeGutter)
        XCTAssertEqual(activeRuns.count, 1)
        XCTAssertEqual(
            activeRuns[0].y, metrics.ascent, accuracy: 1e-3,
            "active gutter number follows the same primary caret line")
    }

    // Shell issue #54 / core #550: easymotion labels substitute 1:1 with
    // real shaped glyphs (scalar ids on default path, CGGlyphs on CoreText)
    // at real positions and on a selection-colour cell; invalid labels drop.
    func testEasymotionLabelsGlyphsPositionsAndValidation() throws {
        let text = "one two one"
        let editor = Editor.fromText(text)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        let cellColor: UInt32 = 0xABCDEFFF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x44475AD9,
            easymotionBackground: cellColor)
        let overlay = EditorFrameOverlay(
            easymotionLabels: [
                EditorFrameEasymotionLabel(scalarOffset: 8, label: "a")
            ])
        let request = EditorFrameRequest(
            viewport: Viewport(0, 1, 400), theme: theme, overlay: overlay,
            options: EditorFrameOptions(showGutter: false))
        let plain = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                options: EditorFrameOptions(showGutter: false)))
        let labeled = editor.frame(request)
        let plainGlyphs = glyphRuns(plain, rgba: theme.foreground)
            .flatMap { $0.glyphs.map(\.glyphID) }
        let labeledGlyphs = glyphRuns(labeled, rgba: theme.foreground)
            .flatMap { $0.glyphs.map(\.glyphID) }
        XCTAssertEqual(labeledGlyphs.count, plainGlyphs.count)
        XCTAssertEqual(plainGlyphs[8], 111) // "o"
        XCTAssertEqual(labeledGlyphs[8], 97) // "a"
        XCTAssertNotEqual(labeledGlyphs, plainGlyphs)
        let cells = rects(labeled, rgba: cellColor)
        XCTAssertEqual(cells.count, 1)
        XCTAssertEqual(cells[0].x, 8 * advance, accuracy: 1e-3)
        XCTAssertEqual(cells[0].w, advance, accuracy: 1e-3)
        XCTAssertEqual(cells[0].y, 0, accuracy: 1e-3)
        XCTAssertEqual(cells[0].h, metrics.lineHeight, accuracy: 1e-3)
        let cellIndex = try XCTUnwrap(labeled.primitives.firstIndex {
            if case .rect(_, _, _, _, let rgba) = $0 { return rgba == cellColor }
            return false
        })
        let firstGlyphIndex = try XCTUnwrap(labeled.primitives.firstIndex {
            if case .glyphRun = $0 { return true }
            return false
        })
        XCTAssertLessThan(cellIndex, firstGlyphIndex)

        // CoreText path: real CGGlyph ids and shaped positions.
        let font = monoFont(editor.fontSize)
        let coreLabeled = editor.frameWithCoreText(request, font: font)
        let coreRuns = glyphRuns(coreLabeled, rgba: theme.foreground)
        let coreGlyphIDs = coreRuns.flatMap { $0.glyphs.map(\.glyphID) }
        XCTAssertEqual(coreGlyphIDs, cgGlyphs("one two ane", font: font))
        XCTAssertNotEqual(coreGlyphIDs, cgGlyphs("one two one", font: font))
        XCTAssertEqual(
            coreGlyphIDs[8], cgGlyphs("a", font: font)[0])
        XCTAssertNotEqual(
            coreGlyphIDs[8], cgGlyphs("o", font: font)[0])
        let coreAdvance = CoreTextMonospaceShaper().charAdvance(for: font)
        let labelGlyph = try XCTUnwrap(coreRuns.first?.glyphs.dropFirst(8).first)
        XCTAssertEqual(labelGlyph.dx, 8 * coreAdvance, accuracy: 1e-3)
        let coreCells = rects(coreLabeled, rgba: cellColor)
        XCTAssertEqual(coreCells.count, 1)
        XCTAssertEqual(coreCells[0].x, 8 * coreAdvance, accuracy: 1e-3)

        // Multi-char labels overwrite consecutive scalars and clamp at line end.
        let multiEditor = Editor.fromText("abcdef")
        let multi = multiEditor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    easymotionLabels: [
                        EditorFrameEasymotionLabel(scalarOffset: 2, label: "XY")
                    ]),
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertEqual(
            glyphRuns(multi, rgba: theme.foreground).flatMap {
                $0.glyphs.map(\.glyphID)
            },
            [97, 98, 88, 89, 101, 102])
        let clamped = multiEditor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 400), theme: theme,
                overlay: EditorFrameOverlay(
                    easymotionLabels: [
                        EditorFrameEasymotionLabel(scalarOffset: 4, label: "XYZ")
                    ]),
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertEqual(
            glyphRuns(clamped, rgba: theme.foreground).flatMap {
                $0.glyphs.map(\.glyphID)
            },
            [97, 98, 99, 100, 88, 89])
        let clampedCells = rects(clamped, rgba: cellColor)
        XCTAssertEqual(clampedCells.first?.w ?? 0, 2 * advance, accuracy: 1e-3)

        // Invalid labels draw nothing.
        let invalidEditor = Editor.fromText("ab\ncd")
        let invalidOverlay = EditorFrameOverlay(
            easymotionLabels: [
                EditorFrameEasymotionLabel(scalarOffset: -1, label: "a"),
                EditorFrameEasymotionLabel(scalarOffset: 2, label: "b"), // newline
                EditorFrameEasymotionLabel(scalarOffset: 5, label: "c"), // EOF
                EditorFrameEasymotionLabel(scalarOffset: 0, label: ""),
            ])
        let invalidPlain = invalidEditor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 400), theme: theme,
                options: EditorFrameOptions(showGutter: false)))
        let invalidLabeled = invalidEditor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 400), theme: theme,
                overlay: invalidOverlay,
                options: EditorFrameOptions(showGutter: false)))
        XCTAssertEqual(invalidLabeled, invalidPlain)
        XCTAssertTrue(rects(invalidLabeled, rgba: cellColor).isEmpty)
    }

    // Shell issue #16/#45: caret shapes (bar/block/hollow/underline),
    // Vim mode palette tint, and explicit caretColor override.
    func testCaretShapesVimPaletteAndColorOverride() throws {
        let editor = Editor.fromText("abc\ndef")
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        setSelections(editor, [Selection.cursor(5)]) // line1 col1
        let selection: UInt32 = 0x112233FF
        let caret: UInt32 = 0xAABBCCFF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: caret, selection: selection)
        let options = EditorFrameOptions(showGutter: false)
        func build(
            _ shape: EditorFrameCaretShape,
            caretColor: UInt32? = nil,
            vimMode: EditorFrameVimMode? = nil
        ) -> EncodedFrame {
            editor.frame(
                EditorFrameRequest(
                    viewport: Viewport(0, 2, 200), theme: theme,
                    overlay: EditorFrameOverlay(
                        caretShape: shape, caretColor: caretColor,
                        vimMode: vimMode),
                    options: options))
        }

        // Bar: final wire caret in resolved colour.
        let bar = build(.bar)
        guard case .caret(let x, let y, let h, let rgba) = bar.primitives.last else {
            return XCTFail("bar caret must be the final caret primitive")
        }
        XCTAssertEqual(x, advance, accuracy: 1e-3)
        XCTAssertEqual(y, metrics.lineHeight, accuracy: 1e-3)
        XCTAssertEqual(h, metrics.lineHeight, accuracy: 1e-3)
        XCTAssertEqual(rgba, caret)
        XCTAssertEqual(
            bar.primitives.filter {
                if case .caret = $0 { return true }
                return false
            }.count, 1)

        // Underline: final 2pt rect at the cell bottom in resolved colour.
        let underline = build(.underline)
        guard case .rect(let ux, let uy, let uw, let uh, let ur) =
            underline.primitives.last
        else { return XCTFail("underline caret must end in a rect") }
        XCTAssertEqual(ux, advance, accuracy: 1e-3)
        XCTAssertEqual(uy, metrics.lineHeight + metrics.lineHeight - 2, accuracy: 1e-3)
        XCTAssertEqual(uw, advance, accuracy: 1e-3)
        XCTAssertEqual(uh, 2, accuracy: 1e-3)
        XCTAssertEqual(ur, caret)
        XCTAssertFalse(underline.primitives.contains {
            if case .caret = $0 { return true }
            return false
        })

        // Block: selection-colour cell painted under glyphs, no wire caret.
        let block = build(.block, caretColor: 0x01020304)
        let blockRects = rects(block, rgba: selection)
        XCTAssertEqual(blockRects.count, 1)
        XCTAssertEqual(blockRects[0].x, advance, accuracy: 1e-3)
        XCTAssertEqual(blockRects[0].y, metrics.lineHeight, accuracy: 1e-3)
        XCTAssertEqual(blockRects[0].w, advance, accuracy: 1e-3)
        let blockIndex = try XCTUnwrap(block.primitives.firstIndex {
            if case .rect(_, _, _, _, let rgba) = $0 { return rgba == selection }
            return false
        })
        let firstGlyph = try XCTUnwrap(block.primitives.firstIndex {
            if case .glyphRun = $0 { return true }
            return false
        })
        XCTAssertLessThan(blockIndex, firstGlyph)
        XCTAssertFalse(block.primitives.contains {
            if case .caret = $0 { return true }
            return false
        })

        // Hollow block: four 1.5pt border rects in caret colour under glyphs.
        let override: UInt32 = 0x01020304
        let hollow = build(.hollowBlock, caretColor: override)
        let borderRects = rects(hollow, rgba: override)
        XCTAssertEqual(borderRects.count, 4)
        XCTAssertTrue(borderRects.allSatisfy {
            ($0.w == 1.5 || $0.h == 1.5) && $0.x >= advance - 1e-3
        })
        let hollowIndex = try XCTUnwrap(hollow.primitives.firstIndex {
            if case .rect(_, _, _, _, let rgba) = $0 { return rgba == override }
            return false
        })
        let hollowGlyph = try XCTUnwrap(hollow.primitives.firstIndex {
            if case .glyphRun = $0 { return true }
            return false
        })
        XCTAssertLessThan(hollowIndex, hollowGlyph)

        // Vim palette modes tint the caret; explicit caretColor wins.
        let modeCases: [(EditorFrameVimMode, UInt32)] = [
            (.normal, EditorFrameVimPalette.dracula.normal),
            (.insert, EditorFrameVimPalette.dracula.insert),
            (.visual, EditorFrameVimPalette.dracula.visual),
            (.visualLine, EditorFrameVimPalette.dracula.visual),
            (.visualBlock, EditorFrameVimPalette.dracula.visual),
            (.replace, EditorFrameVimPalette.dracula.replace),
            (.select, EditorFrameVimPalette.dracula.select),
            (.selectLine, EditorFrameVimPalette.dracula.select),
            (.selectBlock, EditorFrameVimPalette.dracula.select),
        ]
        for (mode, expected) in modeCases {
            let frame = build(.bar, vimMode: mode)
            guard case .caret(_, _, _, let rgba)? = frame.primitives.last else {
                return XCTFail("expected bar caret for \(mode)")
            }
            XCTAssertEqual(rgba, expected, "\(mode)")
        }
        let overrideFrame = build(
            .bar, caretColor: override, vimMode: .normal)
        guard case .caret(_, _, _, let overrideRGBA)? = overrideFrame.primitives.last
        else { return XCTFail("expected bar caret") }
        XCTAssertEqual(overrideRGBA, override)

        // Multiple carets emit multiple carets.
        setSelections(editor, [Selection.cursor(0), Selection.cursor(5)])
        let multi = build(.bar)
        XCTAssertEqual(
            multi.primitives.filter {
                if case .caret = $0 { return true }
                return false
            }.count, 2)
    }

    // MARK: - Fold / wrap / clipping interactions

    // architecture §6.2 / shell fold rendering: hidden rows are never
    // shaped; fold placeholder/indicator/background render; selections
    // covering hidden lines paint the header coverage; hidden-line overlays
    // (easymotion, diagnostics) are skipped.
    func testFoldHiddenRowsSkipOverlaysAndCoverSelections() throws {
        let text = "header\nhidden1\nhidden2\ntail"
        let editor = Editor.fromText(text)
        fold(editor, headerLine: 0, hiddenThrough: 2)
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let metrics = editor.shaper.fontMetrics(.monospace(), size: editor.fontSize)
        let selection: UInt32 = 0x444444FF
        let cell: UInt32 = 0xABCDEFFF
        let error: UInt32 = 0xEE0000FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xEEEEEEFF,
            caret: 0xFFFFFFFF, selection: selection,
            currentLine: nil, gutterBackground: 0x111111FF,
            gutterForeground: 0x222222FF,
            gutterActiveForeground: 0x333333FF,
            showLineNumbers: true,
            diagnosticError: error,
            foldBackground: 0x555555FF,
            foldPlaceholder: 0x666666FF,
            foldIndicator: 0x777777FF,
            showFoldIndicator: true,
            easymotionBackground: cell)
        let hiddenLineStart = editor.buffer.lineStartChar(1)
        let hiddenLineEnd = editor.buffer.lineStartChar(3)
        setSelections(editor, [
            Selection(anchor: hiddenLineStart, head: hiddenLineEnd)
        ])
        let overlay = EditorFrameOverlay(
            problemUnderlines: [
                EditorFrameProblemUnderline(
                    lineIndex: 1, columnIndex: 0, length: 3, severity: .error)
            ],
            easymotionLabels: [
                EditorFrameEasymotionLabel(scalarOffset: hiddenLineStart, label: "z")
            ])
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, overlay: overlay))
        XCTAssertEqual(editor.lastFrameInfo?.rows.map(\.logicalLine), [0, 3])
        XCTAssertEqual(editor.lastFrameInfo?.totalDisplayRows, 2)

        // Hidden-line easymotion/diagnostic overlays do not paint.
        XCTAssertTrue(rects(frame, rgba: cell).isEmpty)
        XCTAssertTrue(rects(frame, rgba: error).isEmpty)

        // Selection covering only hidden lines paints header-row coverage.
        let selectionRects = rects(frame, rgba: selection)
        XCTAssertEqual(selectionRects.count, 1)
        let gutterW = 3 * advance
        XCTAssertEqual(selectionRects[0].x, gutterW, accuracy: 1e-3)
        XCTAssertEqual(selectionRects[0].w, 300 - gutterW, accuracy: 1e-3)
        XCTAssertEqual(selectionRects[0].y, 0, accuracy: 1e-3)

        // Only header + tail text shaped (plus suffix/numbers/indicator).
        let textRuns = glyphRuns(frame, rgba: theme.foreground)
        XCTAssertEqual(textRuns.count, 2)
        XCTAssertEqual(
            textRuns[0].glyphs.map { $0.glyphID },
            Array("header".unicodeScalars).map { UInt32($0.value) })
        XCTAssertEqual(
            textRuns[1].glyphs.map { $0.glyphID },
            Array("tail".unicodeScalars).map { UInt32($0.value) })
        XCTAssertEqual(glyphRuns(frame, rgba: theme.foldPlaceholder).count, 1)
        XCTAssertEqual(
            glyphRuns(frame, rgba: theme.foldIndicator).filter { $0.x == 1 }.count, 1)
        XCTAssertFalse(rects(frame, rgba: theme.foldBackground ?? 0).isEmpty)
        // Fold suffix baseline is row 0; tail baseline is row 1.
        XCTAssertEqual(
            textRuns[1].y - textRuns[0].y, metrics.lineHeight, accuracy: 1e-3)
    }

    // architecture §6.1–6.2: wrapped rows, selection clipping to text width,
    // glyph clipping to prefix (+ one advance), and wrapped easymotion.
    func testWrapClippingAndWrappedEasymotion() throws {
        let font = monoFont(14)
        let shaper = CoreTextMonospaceShaper()
        let advance = shaper.charAdvance(for: font)
        let lineHeight = shaper.fontMetrics(font).lineHeight
        let selection: UInt32 = 0x444444FF
        let cell: UInt32 = 0xABCDEFFF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: selection,
            easymotionBackground: cell)
        let options = EditorFrameOptions(showGutter: false)

        // Clipping: 2-column text area emits 3 prefix glyphs (+1 advance)
        // and clips the 10-column selection to the text width.
        let clipEditor = Editor.fromText("abcdefghij")
        setSelections(clipEditor, [Selection(anchor: 0, head: 10)])
        let clipFrame = clipEditor.frameWithCoreText(
            EditorFrameRequest(
                viewport: Viewport(0, 1, 2 * advance), theme: theme,
                options: options),
            font: font)
        let runs = glyphRuns(clipFrame, rgba: theme.foreground)
        XCTAssertEqual(
            runs.flatMap { $0.glyphs.map(\.glyphID) },
            cgGlyphs("abc", font: font))
        let clipSelection = try XCTUnwrap(rects(clipFrame, rgba: selection).first)
        XCTAssertEqual(clipSelection.x, 0, accuracy: 1e-3)
        XCTAssertEqual(clipSelection.w, 2 * advance, accuracy: 1e-3)
        XCTAssertNoThrow(try encode(clipFrame))

        // Wrap: "aaa bbb ccc" needs two display rows at 8.5 columns.
        // showGutter:false keeps Editor.gutterWidth 0 so the unified wrap
        // width is the full 8.5 columns.
        let config = EditorConfig(
            wrapEnabled: true, fontSize: 14, showGutter: false)
        let wrapEditor = Editor.withConfig(Buffer.fromText("aaa bbb ccc"), config)
        let width = 8.5 * advance
        setSelections(wrapEditor, [Selection(anchor: 0, head: 10)])
        let wrapRequest = EditorFrameRequest(
            viewport: Viewport(0, 2, width),
            theme: theme,
            overlay: EditorFrameOverlay(
                easymotionLabels: [
                    EditorFrameEasymotionLabel(scalarOffset: 8, label: "z")
                ]),
            options: options)
        let wrapFrame = wrapEditor.frameWithCoreText(wrapRequest, font: font)
        XCTAssertEqual(wrapEditor.lastFrameInfo?.rows.map(\.logicalLine), [0, 0])
        let wrapRuns = glyphRuns(wrapFrame, rgba: theme.foreground)
        XCTAssertEqual(wrapRuns.count, 2)
        XCTAssertEqual(wrapRuns[1].y - wrapRuns[0].y, lineHeight, accuracy: 1e-3)
        // Label glyph "z" shaped on the continuation row in its real font.
        let expectedZ = cgGlyphs("z", font: font)[0]
        let secondRowGlyphs = wrapRuns[1].glyphs.map(\.glyphID)
        XCTAssertTrue(secondRowGlyphs.contains(expectedZ))
        let secondRowGlyph = try XCTUnwrap(
            wrapRuns[1].glyphs.first { $0.glyphID == expectedZ })
        let labelAbsoluteX = wrapRuns[1].x + secondRowGlyph.dx
        let cellRects = rects(wrapFrame, rgba: cell)
        XCTAssertEqual(cellRects.count, 1)
        XCTAssertEqual(cellRects[0].y, lineHeight, accuracy: 1e-3)
        XCTAssertEqual(cellRects[0].x, labelAbsoluteX, accuracy: 1e-3)
        // Selection rects stay inside the wrapped text width.
        for rect in rects(wrapFrame, rgba: selection) {
            XCTAssertLessThanOrEqual(rect.x + rect.w, width + 1e-3)
            XCTAssertGreaterThanOrEqual(rect.x, 0)
        }
        XCTAssertNoThrow(try encode(wrapFrame))
    }

    // Review blocker 3: rendered overlay frame rows and the layout/hit-test
    // facade agree for both .shell and .frame options (shared wrap width =
    // viewport - frame-style Editor.gutterWidth).
    func testShellAndFrameWrapRowsMatchLayoutFacade() throws {
        let font = monoFont(14)
        let config = EditorConfig(wrapEnabled: true, fontSize: 14)
        let editor = Editor.withConfig(Buffer.fromText("aaa bbb ccc"), config)
        let width: Float = 100
        let lineHeight = CoreTextMonospaceShaper().fontMetrics(font).lineHeight
        let advance = CoreTextMonospaceShaper().charAdvance(for: font)
        setSelections(editor, [Selection.cursor(8)])
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x444444FF,
            currentLine: 0x222222FF, gutterBackground: 0x111111FF,
            gutterForeground: 0x333333FF,
            gutterActiveForeground: 0x444444FF, showLineNumbers: true)

        for options in [EditorFrameOptions.shell, EditorFrameOptions.frame] {
            let request = EditorFrameRequest(
                viewport: Viewport(0, 2, width), theme: theme,
                options: options)
            let frame = editor.frameWithCoreText(request, font: font)
            let info = try XCTUnwrap(editor.lastFrameInfo)
            let geometry = editor.layoutGeometry(
                widthPoints: width, options: EditorLayoutOptions(
                    contentInsetTop: options.contentInsetTop,
                    contentInsetLeft: options.contentInsetLeft,
                    gutterStyle: options.gutterStyle,
                    showGutter: options.showGutter))
            XCTAssertEqual(
                info.totalDisplayRows, geometry.totalDisplayRows,
                "rendered rows must match layout geometry for \(options.gutterStyle)")
            XCTAssertEqual(
                editor.displayRowCount(widthPoints: width),
                geometry.totalDisplayRows,
                "displayRowCount must reuse the same wrap formula")
            XCTAssertGreaterThan(geometry.totalDisplayRows, 1)
            XCTAssertEqual(info.rows.map(\.logicalLine), [0, 0])
            XCTAssertEqual(
                geometry.wrapWidth,
                max(0, width - editor.gutterWidth), accuracy: 1e-3)

            // Caret row/geometry agrees between frame primitive and facade.
            let caretCell = try XCTUnwrap(frame.primitives.last.flatMap { primitive
                -> (x: Float, y: Float)? in
                if case .caret(let x, let y, _, _) = primitive { return (x, y) }
                return nil
            })
            let layoutCaret = editor.caretRect(
                forCharIndex: 8, widthPoints: width,
                options: EditorLayoutOptions(
                    contentInsetTop: options.contentInsetTop,
                    contentInsetLeft: options.contentInsetLeft,
                    gutterStyle: options.gutterStyle,
                    showGutter: options.showGutter))
            XCTAssertEqual(caretCell.y, Float(layoutCaret.minY), accuracy: 1e-3)
            XCTAssertEqual(caretCell.x, Float(layoutCaret.minX), accuracy: 1e-3)
            XCTAssertGreaterThan(caretCell.y, Float(options.contentInsetTop + lineHeight) - 1)

            // Selection rows/geometry agree (frame vs facade).
            let layoutOptions = EditorLayoutOptions(
                contentInsetTop: options.contentInsetTop,
                contentInsetLeft: options.contentInsetLeft,
                gutterStyle: options.gutterStyle,
                showGutter: options.showGutter)
            setSelections(editor, [Selection(anchor: 1, head: 10)])
            let selectionFrame = editor.frameWithCoreText(request, font: font)
            let frameSelection = rects(selectionFrame, rgba: theme.selection)
            let layoutRects = editor.selectionRects(
                forCharRange: 1..<10, widthPoints: width,
                options: layoutOptions)
            XCTAssertEqual(
                frameSelection.count, layoutRects.count,
                "frame selection rows must match facade for \(options.gutterStyle)")
            let textLeft =
                Float(layoutOptions.contentInsetLeft)
                + editor.layoutGutterWidth(options: layoutOptions)
            let textWidth = max(0, width - textLeft)
            for (frameRect, layoutRect) in zip(frameSelection, layoutRects) {
                XCTAssertEqual(
                    frameRect.x, Float(layoutRect.rect.minX), accuracy: 0.05)
                XCTAssertEqual(
                    frameRect.y, Float(layoutRect.rect.minY), accuracy: 0.05)
                let expectedWidth = min(
                    Float(layoutRect.rect.width),
                    max(0, textWidth - (frameRect.x - textLeft)))
                XCTAssertEqual(
                    frameRect.w, expectedWidth, accuracy: 0.05,
                    "frame clips selections to the rendered text area")
                XCTAssertEqual(
                    frameRect.h, Float(layoutRect.rect.height), accuracy: 0.05)
            }
            setSelections(editor, [Selection.cursor(8)])
        }

        // Monospace default-source path uses the same row formula.
        let monoConfig = EditorConfig(wrapEnabled: true, fontSize: 14)
        let monoEditor = Editor.withConfig(
            Buffer.fromText("aaa bbb ccc"), monoConfig)
        setSelections(monoEditor, [Selection.cursor(8)])
        let monoWidth: Float = 90
        let monoAdvance = monoEditor.shaper.charAdvance(
            size: monoEditor.fontSize)
        for options in [EditorFrameOptions.shell, EditorFrameOptions.frame] {
            let layoutOptions = EditorLayoutOptions(
                contentInsetTop: options.contentInsetTop,
                contentInsetLeft: options.contentInsetLeft,
                gutterStyle: options.gutterStyle,
                showGutter: options.showGutter)
            let frame = monoEditor.frame(
                EditorFrameRequest(
                    viewport: Viewport(0, 2, monoWidth), theme: theme,
                    options: options))
            let info = try XCTUnwrap(monoEditor.lastFrameInfo)
            let geometry = monoEditor.layoutGeometry(
                widthPoints: monoWidth, options: layoutOptions)
            XCTAssertEqual(info.totalDisplayRows, geometry.totalDisplayRows)
            XCTAssertEqual(
                monoEditor.displayRowCount(widthPoints: monoWidth),
                geometry.totalDisplayRows)
            XCTAssertGreaterThan(geometry.totalDisplayRows, 1)
            let caretCell = try XCTUnwrap(frame.primitives.last.flatMap {
                primitive -> (x: Float, y: Float)? in
                if case .caret(let x, let y, _, _) = primitive {
                    return (x, y)
                }
                return nil
            })
            let layoutCaret = monoEditor.caretRect(
                forCharIndex: 8, widthPoints: monoWidth,
                options: layoutOptions)
            XCTAssertEqual(caretCell.y, Float(layoutCaret.minY), accuracy: 1e-3)
            XCTAssertEqual(caretCell.x, Float(layoutCaret.minX), accuracy: 1e-3)
            XCTAssertTrue(monoAdvance > 0)
        }
        _ = advance

        // Reviewer repro width: rendered frame, displayRowCount, and
        // layoutGeometry all agree for .shell options.
        let shellOptions = EditorFrameOptions.shell
        let shellLayout = EditorLayoutOptions(
            contentInsetTop: shellOptions.contentInsetTop,
            contentInsetLeft: shellOptions.contentInsetLeft,
            gutterStyle: shellOptions.gutterStyle,
            showGutter: shellOptions.showGutter)
        let reproWidth: Float = 125
        _ = editor.frameWithCoreText(
            EditorFrameRequest(
                viewport: Viewport(0, 2, reproWidth), theme: theme,
                options: shellOptions),
            font: font)
        XCTAssertEqual(
            editor.lastFrameInfo?.totalDisplayRows,
            editor.layoutGeometry(
                widthPoints: reproWidth, options: shellLayout).totalDisplayRows)
        XCTAssertEqual(
            editor.displayRowCount(widthPoints: reproWidth),
            editor.layoutGeometry(
                widthPoints: reproWidth, options: shellLayout).totalDisplayRows)
    }

    // MARK: - Damage metadata

    // architecture §6.1–6.2 / shell damageRects: pure old/new state damage
    // for edit bands, line-count shifts, scroll, selection, gutter/fold
    // changes, invalid geometry, and offscreen changes.
    func testDamageCalculatorEditsScrollSelectionAndInvalidInputs() {
        let baseLines = ["alpha", "beta", "gamma"]
        let base = EditorFrameDamageState(
            lines: baseLines, firstRow: 0, rowCount: 3,
            lineHeight: 10, gutterWidth: 30, selections: [0..<0])
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: base, viewportWidth: 200),
            .none)
        XCTAssertFalse(EditorFrameDamage.none.isFullRedraw)
        XCTAssertTrue(EditorFrameDamage.fullRedraw.isFullRedraw)
        XCTAssertTrue(EditorFrameDamage.rects([]).isFullRedraw)
        XCTAssertFalse(
            EditorFrameDamage.rects([
                DamageRect(x: 0, y: 0, w: 1, h: 1)
            ]).isFullRedraw)

        // Single-line edit -> one band.
        var edited = base
        edited.lines = ["alpha", "BETA", "gamma"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: edited, viewportWidth: 200),
            .rects([DamageRect(x: 0, y: 10, w: 200, h: 10)]))

        // Multi-line same-count edit -> span first..last differing rows.
        var multi = base
        multi.lines = ["ALPHA", "beta", "GAMMA"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: multi, viewportWidth: 200),
            .rects([DamageRect(x: 0, y: 0, w: 200, h: 30)]))

        // Line count change -> from first differing row to bottom.
        var inserted = base
        inserted.lines = ["alpha", "inserted", "beta", "gamma"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: inserted, viewportWidth: 200),
            .rects([DamageRect(x: 0, y: 10, w: 200, h: 20)]))

        // Offscreen insertion below the viewport -> none.
        var below = base
        below.lines = ["alpha", "beta", "gamma", "delta"]
        let twoRows = EditorFrameDamageState(
            lines: baseLines, firstRow: 0, rowCount: 2,
            lineHeight: 10, gutterWidth: 30)
        var belowTwo = twoRows
        belowTwo.lines = ["alpha", "beta", "gamma", "delta"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: twoRows, new: belowTwo, viewportWidth: 200),
            .none)

        // Insertion above the viewport shifts visible rows -> full rows.
        let scrolled = EditorFrameDamageState(
            lines: baseLines, firstRow: 1, rowCount: 2,
            lineHeight: 10, gutterWidth: 30)
        var above = scrolled
        above.lines = ["insert", "alpha", "beta", "gamma"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: scrolled, new: above, viewportWidth: 200),
            .rects([DamageRect(x: 0, y: 0, w: 200, h: 20)]))

        // Scroll change -> full redraw.
        var scrolledDown = base
        scrolledDown.firstRow = 1
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: scrolledDown, viewportWidth: 200),
            .fullRedraw)

        // Selection/caret move damages old and new lines.
        var caretMoved = base
        caretMoved.selections = [11..<11] // line 2
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: caretMoved, viewportWidth: 200),
            .rects([
                DamageRect(x: 0, y: 0, w: 200, h: 10),
                DamageRect(x: 0, y: 20, w: 200, h: 10),
            ]))
        // Adjacent lines merge into one band.
        var caretNext = base
        caretNext.selections = [6..<6] // line 1
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: caretNext, viewportWidth: 200),
            .rects([DamageRect(x: 0, y: 0, w: 200, h: 20)]))
        // Offscreen selection change -> none.
        let offscreen = EditorFrameDamageState(
            lines: baseLines, firstRow: 0, rowCount: 1,
            lineHeight: 10, gutterWidth: 30)
        var offscreenSelection = offscreen
        offscreenSelection.selections = [11..<11]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: offscreen, new: offscreenSelection, viewportWidth: 200),
            .none)

        // Gutter width change / folds or wrap -> full redraw.
        var gutterChanged = base
        gutterChanged.gutterWidth = 40
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: gutterChanged, viewportWidth: 200),
            .fullRedraw)
        var folded = base
        folded.hasVariableRowLayout = true
        folded.lines = ["alpha", "BETA", "gamma"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: folded, viewportWidth: 200),
            .fullRedraw)

        // Invalid geometry -> full redraw; non-finite viewport width -> 0.
        var badHeight = base
        badHeight.lineHeight = 0
        badHeight.lines = ["alpha", "BETA", "gamma"]
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: badHeight, viewportWidth: 200),
            .fullRedraw)
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: base, new: edited, viewportWidth: .nan),
            .rects([DamageRect(x: 0, y: 10, w: 0, h: 10)]))
    }

    // Editor.frameDamageState snapshots lines/starts/selections and feeds
    // the pure calculator across a real edit and scroll change.
    func testEditorDamageStateIntegration() {
        let editor = Editor.fromText("aaa\nbbb\nccc")
        let viewport = Viewport(0, 3, 200)
        let before = editor.frameDamageState(for: viewport)
        XCTAssertEqual(before.lines, ["aaa", "bbb", "ccc"])
        XCTAssertEqual(before.lineStarts, [0, 4, 8])
        _ = try? editor.applyReplaceRange(
            4..<7, "zzz", selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let after = editor.frameDamageState(for: viewport)
        XCTAssertEqual(after.lines, ["aaa", "zzz", "ccc"])
        let damage = EditorFrameDamageCalculator.compute(
            old: before, new: after, viewportWidth: 200)
        guard case .rects(let rects) = damage else {
            return XCTFail("expected edit damage band, got \(damage)")
        }
        XCTAssertFalse(rects.isEmpty)
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].y, before.lineHeight, accuracy: 1e-3)
        XCTAssertEqual(rects[0].h, before.lineHeight, accuracy: 1e-3)

        let scrolled = editor.frameDamageState(for: Viewport(1, 3, 200))
        // Gutter width can change with row count only at digit boundaries;
        // here the line count is unchanged so scroll alone yields full redraw.
        let scrollDamage = EditorFrameDamageCalculator.compute(
            old: before, new: scrolled, viewportWidth: 200)
        XCTAssertEqual(scrollDamage, .fullRedraw)
    }

    // Review blocker: damage snapshots use scalar-correct CRLF stripping so
    // edit "ab\r\n" -> "ac\r\n" is detected (legacy grapheme dropLast(2)
    // truncated both to "a") and unchanged CRLF snapshots stay .none.
    func testDamageStateUsesScalarCorrectCRLFLineSnapshots() throws {
        let editor = Editor.fromText("ab\r\ncd")
        let viewport = Viewport(0, 2, 200)
        let before = editor.frameDamageState(for: viewport)
        XCTAssertEqual(before.lines, ["ab", "cd"])
        let unchanged = editor.frameDamageState(for: viewport)
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: before, new: unchanged, viewportWidth: 200),
            .none)
        _ = try editor.applyReplaceRange(
            0..<2, "ac", selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let after = editor.frameDamageState(for: viewport)
        XCTAssertEqual(after.lines, ["ac", "cd"])
        let damage = EditorFrameDamageCalculator.compute(
            old: before, new: after, viewportWidth: 200)
        guard case .rects(let rects) = damage else {
            return XCTFail("expected CRLF edit damage, got \(damage)")
        }
        XCTAssertEqual(rects.count, 1)
        XCTAssertEqual(rects[0].y, 0, accuracy: 1e-3)
        XCTAssertEqual(rects[0].h, before.lineHeight, accuracy: 1e-3)
    }

    // Wrapped and folded layouts use each logical line's visible display
    // row range so edits damage exact visual rows instead of full redraw.
    func testDamageStateUsesVisualRowsForWrappedAndFoldedEdits() throws {
        let editor = Editor.fromText(
            "a\nabcdefghijkl\nshort\ntail")
        editor.setShowGutter(false)
        let advance = editor.activeLayoutContext.charAdvance
        let viewportWidth = advance * 6
        let viewport = Viewport(0, 6, viewportWidth)
        let lineHeight = editor.activeLayoutContext.lineHeight
        editor.setWrapEnabled(true)

        let baseline = editor.frameDamageState(for: viewport)
        XCTAssertTrue(baseline.hasVariableRowLayout)
        XCTAssertEqual(baseline.lineDisplayRowRanges?.count, 4)
        let wrappedRows = try XCTUnwrap(baseline.lineDisplayRowRanges?[1])
        XCTAssertGreaterThan(wrappedRows.count, 1,
                             "12 chars at 6 columns must wrap into multiple rows")
        let shortRow = try XCTUnwrap(baseline.lineDisplayRowRanges?[2].lowerBound)

        // Edit a wrapped line in place: all of its visual rows are damaged,
        // not a single logical row or the whole viewport.
        let wrappedStart = editor.buffer.lineStartChar(1)
        let beforeWrapped = baseline
        _ = try editor.applyReplaceRange(
            wrappedStart..<(wrappedStart + 12), "ABCDEFGHIJKL",
            selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let afterWrapped = editor.frameDamageState(for: viewport)
        let wrappedDamage = EditorFrameDamageCalculator.compute(
            old: beforeWrapped, new: afterWrapped, viewportWidth: viewportWidth)
        guard case .rects(let wrappedRects) = wrappedDamage else {
            return XCTFail("expected wrapped edit rects, got \(wrappedDamage)")
        }
        XCTAssertEqual(wrappedRects, [
            DamageRect(
                x: 0, y: Float(wrappedRows.lowerBound) * lineHeight,
                w: viewportWidth, h: Float(wrappedRows.count) * lineHeight)
        ])

        // Edit an unwrapped line below the wrapped one: only its own visual
        // row (not its logical row index) is damaged.
        let shortStart = editor.buffer.lineStartChar(2)
        let beforeShort = editor.frameDamageState(for: viewport)
        _ = try editor.applyReplaceRange(
            shortStart..<(shortStart + 5), "SHORT",
            selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let afterShort = editor.frameDamageState(for: viewport)
        let shortDamage = EditorFrameDamageCalculator.compute(
            old: beforeShort, new: afterShort, viewportWidth: viewportWidth)
        XCTAssertEqual(shortDamage, .rects([
            DamageRect(
                x: 0, y: Float(shortRow) * lineHeight,
                w: viewportWidth, h: lineHeight)
        ]))

        // Grow the short line so it wraps: rows below reflow, so damage
        // covers from that visual row to the viewport bottom.
        let growStart = editor.buffer.lineStartChar(2)
        let beforeGrow = editor.frameDamageState(for: viewport)
        _ = try editor.applyReplaceRange(
            growStart..<(growStart + 5), "shortxyshortxy",
            selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let afterGrow = editor.frameDamageState(for: viewport)
        let growDamage = EditorFrameDamageCalculator.compute(
            old: beforeGrow, new: afterGrow, viewportWidth: viewportWidth)
        XCTAssertEqual(growDamage, .rects([
            DamageRect(
                x: 0, y: Float(shortRow) * lineHeight,
                w: viewportWidth, h: Float(viewport.rowCount - shortRow) * lineHeight)
        ]))

        // Closed fold: hidden lines map to the fold header row, and editing
        // the header / a visible row after the fold damages the right
        // visual rows.
        let folded = Editor.fromText("h0\nh1\nh2\nh3\nh4\nh5")
        folded.setShowGutter(false)
        fold(folded, headerLine: 1, hiddenThrough: 2)
        let foldWidth: Float = 200
        let foldViewport = Viewport(0, 5, foldWidth)
        let foldHeight = folded.activeLayoutContext.lineHeight
        let beforeFold = folded.frameDamageState(for: foldViewport)
        XCTAssertTrue(beforeFold.hasVariableRowLayout)
        XCTAssertEqual(beforeFold.lineDisplayRowRanges?[2], 1..<2,
                       "hidden line maps to its closed fold header row")
        let headerStart = folded.buffer.lineStartChar(1)
        _ = try folded.applyReplaceRange(
            headerStart..<(headerStart + 2), "H1",
            selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let afterFold = folded.frameDamageState(for: foldViewport)
        let headerDamage = EditorFrameDamageCalculator.compute(
            old: beforeFold, new: afterFold, viewportWidth: foldWidth)
        XCTAssertEqual(headerDamage, .rects([
            DamageRect(x: 0, y: foldHeight, w: foldWidth, h: foldHeight)
        ]))

        // Editing a visible line after the fold uses its display row (2),
        // not its logical row (3).
        let afterFoldStart = folded.buffer.lineStartChar(3)
        let beforeAfterFold = folded.frameDamageState(for: foldViewport)
        _ = try folded.applyReplaceRange(
            afterFoldStart..<(afterFoldStart + 2), "H3",
            selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let afterAfterFold = folded.frameDamageState(for: foldViewport)
        let afterFoldDamage = EditorFrameDamageCalculator.compute(
            old: beforeAfterFold, new: afterAfterFold, viewportWidth: foldWidth)
        XCTAssertEqual(afterFoldDamage, .rects([
            DamageRect(x: 0, y: 2 * foldHeight, w: foldWidth, h: foldHeight)
        ]))

        // Editing a hidden line reveals the fold, which is a structural
        // fold change -> full redraw.
        let hiddenStart = folded.buffer.lineStartChar(2)
        let beforeHidden = folded.frameDamageState(for: foldViewport)
        _ = try folded.applyReplaceRange(
            hiddenStart..<(hiddenStart + 2), "H2",
            selectionsAfter: SelectionSet([Selection.cursor(0)]),
            groupableTyping: false)
        let afterHidden = folded.frameDamageState(for: foldViewport)
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: beforeHidden, new: afterHidden, viewportWidth: foldWidth),
            .fullRedraw)

        // Opening the fold reflows rows with identical text -> full redraw.
        folded.applyFoldAction(.close, line: 1)
        let beforeOpen = folded.frameDamageState(for: foldViewport)
        folded.applyFoldAction(.open, line: 1)
        let afterOpen = folded.frameDamageState(for: foldViewport)
        XCTAssertEqual(
            EditorFrameDamageCalculator.compute(
                old: beforeOpen, new: afterOpen, viewportWidth: foldWidth),
            .fullRedraw)
    }

    // Shell damage view wiring / KDL1 compatibility: explicit request
    // damage covers full-redraw vs rects; invalid damage falls back safely.
    func testRequestDamageExplicitFullRedrawAndInvalidInputs() throws {
        let editor = Editor.fromText("abc\ndef")
        let lineHeight = editor.shaper.fontMetrics(
            .monospace(), size: editor.fontSize).lineHeight
        let width: Float = 200
        let viewport = Viewport(0, 2, width)
        let legacy = editor.frame(EditorFrameRequest(viewport: viewport))
        XCTAssertEqual(
            legacy.damage,
            [DamageRect(x: 0, y: 0, w: width, h: 2 * lineHeight)])

        let full = editor.frame(
            EditorFrameRequest(viewport: viewport, damage: .fullRedraw))
        XCTAssertEqual(full.damage, [])
        XCTAssertTrue(full.isFullRedraw)
        XCTAssertEqual(full.primitives, legacy.primitives)

        // KDL1 cannot encode "skip": .none passed to the builder emits
        // damage: [] (full redraw); optimizing hosts must gate on .none.
        let none = editor.frame(
            EditorFrameRequest(viewport: viewport, damage: EditorFrameDamage.none))
        XCTAssertEqual(none.damage, [])
        XCTAssertTrue(none.isFullRedraw)

        let explicitRects = [DamageRect(x: 0, y: 10, w: 200, h: 10)]
        let explicit = editor.frame(
            EditorFrameRequest(
                viewport: viewport, damage: .rects(explicitRects)))
        XCTAssertEqual(explicit.damage, explicitRects)

        let emptyRects = editor.frame(
            EditorFrameRequest(viewport: viewport, damage: .rects([])))
        XCTAssertEqual(emptyRects.damage, [])
        XCTAssertTrue(emptyRects.isFullRedraw)

        for invalid in [
            DamageRect(x: .nan, y: 0, w: 10, h: 10),
            DamageRect(x: 0, y: .infinity, w: 10, h: 10),
            DamageRect(x: 0, y: 0, w: -1, h: 10),
            DamageRect(x: 0, y: 0, w: 10, h: -1),
        ] {
            let frame = editor.frame(
                EditorFrameRequest(
                    viewport: viewport, damage: .rects([invalid])))
            XCTAssertEqual(frame.damage, [])
            XCTAssertTrue(frame.isFullRedraw)
            XCTAssertNoThrow(try encode(frame))
        }
    }

    // Invalid / non-finite inputs sanitize without traps and always encode.
    func testInvalidAndNonFiniteInputsSanitize() throws {
        let editor = Editor.fromText("abc\ndef")
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: 0x444444FF,
            currentLine: 0x222222FF, gutterBackground: 0x111111FF,
            gutterForeground: 0x333333FF,
            gutterActiveForeground: 0x444444FF, showLineNumbers: true,
            easymotionBackground: 0x555555FF)
        let overlay = EditorFrameOverlay(
            additionalSelectionRanges: [-5..<2, 100..<200, 4..<4],
            highlightSpans: [HighlightSpan(range: -2..<99, rgba: 0x123456FF)],
            findHighlights: [
                EditorFrameFindHighlight(range: -1..<2, isCurrentMatch: true)
            ],
            problemUnderlines: [
                EditorFrameProblemUnderline(
                    lineIndex: -1, columnIndex: -2, length: 3, severity: .error),
                EditorFrameProblemUnderline(
                    lineIndex: 0, columnIndex: -2, length: 1, severity: .warning),
            ],
            easymotionLabels: [
                EditorFrameEasymotionLabel(scalarOffset: 0, label: "hi"),
                EditorFrameEasymotionLabel(scalarOffset: 99, label: "x"),
            ])
        let options = EditorFrameOptions(
            gutterStyle: .padded(minimumPadding: .nan, ratio: .infinity),
            contentInsetTop: .nan, contentInsetLeft: .infinity)
        for viewport in [
            Viewport(0, 0, 0),
            Viewport(-5, -2, -.infinity),
            Viewport(0, 2, .nan),
            Viewport(99, 2, 100),
            Viewport(0, 2, -10),
        ] {
            let frame = editor.frame(
                EditorFrameRequest(
                    viewport: viewport, theme: theme, overlay: overlay,
                    options: options,
                    damage: .rects([DamageRect(x: .nan, y: 0, w: 1, h: 1)])))
            XCTAssertNoThrow(try encode(frame))
            for primitive in frame.primitives {
                switch primitive {
                case .rect(let x, let y, let w, let h, _):
                    XCTAssertTrue(
                        x.isFinite && y.isFinite && w.isFinite && h.isFinite
                            && w >= 0 && h >= 0,
                        "\(primitive)")
                case .glyphRun(let x, let y, _, let glyphs):
                    XCTAssertTrue(x.isFinite && y.isFinite)
                    XCTAssertTrue(
                        glyphs.allSatisfy { $0.dx.isFinite && $0.dy.isFinite })
                case .caret(let x, let y, let h, _):
                    XCTAssertTrue(
                        x.isFinite && y.isFinite && h.isFinite && h >= 0)
                }
            }
            for rect in frame.damage {
                XCTAssertTrue(
                    rect.x.isFinite && rect.y.isFinite && rect.w.isFinite
                        && rect.h.isFinite && rect.w >= 0 && rect.h >= 0)
            }
        }
    }

    // MARK: - Legacy / KDL1 identity

    // architecture §6.2: default request == legacy frameWithTheme and
    // CoreText result, with pinned encoded bytes for the legacy output.
    func testLegacyDefaultOutputBytesAndTreeArePinned() throws {
        let text = "let x = 1;\nsecond\tline\nthird 中"
        let editor = Editor.fromText(text)
        editor.setHighlights([
            HighlightSpan(range: 4..<8, rgba: 0xFF79C6FF)
        ])
        let viewport = Viewport(0, 3, 200)
        let oldFrame = editor.frameWithTheme(viewport, theme: .default)
        let newFrame = editor.frame(EditorFrameRequest(viewport: viewport))
        XCTAssertEqual(newFrame, oldFrame)
        XCTAssertEqual(newFrame.primitives, oldFrame.primitives)
        XCTAssertEqual(newFrame.damage, oldFrame.damage)
        let oldBytes = try encode(oldFrame)
        let newBytes = try encode(newFrame)
        XCTAssertEqual(newBytes, oldBytes)
        XCTAssertEqual(fnv1a64(oldBytes), 3346148497045742581, "pinned legacy bytes")

        let font = monoFont(editor.fontSize)
        let oldCore = editor.frameWithCoreTextResult(
            viewport, font: font, theme: .default)
        let newCore = editor.frameWithCoreTextResult(
            EditorFrameRequest(viewport: viewport), font: font)
        XCTAssertEqual(newCore, oldCore)
        XCTAssertEqual(
            try encode(newCore.frame), try encode(oldCore.frame))
    }

    // architecture §6.2: KDL1 v1 encode/decode stays unchanged for the new
    // request output (including full-redraw and explicit damage frames).
    func testKDL1EncodeDecodeUnaffected() throws {
        let editor = Editor.fromText("one two\nthree")
        let theme = EditorFrameTheme(
            background: 0x282A36FF, foreground: 0xF8F8F2FF,
            caret: 0xFFFFFFFF, selection: 0x44475AD9,
            currentLine: 0x44475AFF, gutterBackground: 0x21222CFF,
            gutterForeground: 0x6272A4FF,
            gutterActiveForeground: 0xF8F8F2FF, showLineNumbers: true,
            diagnosticError: 0xFF5555FF)
        let overlay = EditorFrameOverlay(
            additionalSelectionRanges: [0..<3],
            findHighlights: [
                EditorFrameFindHighlight(range: 4..<7, isCurrentMatch: true)
            ],
            problemUnderlines: [
                EditorFrameProblemUnderline(
                    lineIndex: 0, columnIndex: 0, length: 2, severity: .warning)
            ],
            easymotionLabels: [
                EditorFrameEasymotionLabel(scalarOffset: 8, label: "a")
            ],
            caretShape: .block)
        let frame = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, overlay: overlay,
                damage: .rects([DamageRect(x: 0, y: 0, w: 300, h: 20)])))
        let blob = try encode(frame)
        XCTAssertEqual(Array(blob.prefix(4)), Array("KDL1".utf8))
        XCTAssertEqual(blob[4], 1)
        XCTAssertEqual(blob[5], 0)
        XCTAssertEqual(blob.count, try encodedLen(frame))
        XCTAssertEqual(try decode(blob), frame)

        let full = editor.frame(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme, overlay: overlay,
                damage: .fullRedraw))
        let fullBlob = try encode(full)
        XCTAssertEqual(try decode(fullBlob), full)
        XCTAssertTrue(try decode(fullBlob).isFullRedraw)

        let legacy = editor.frameWithTheme(Viewport(0, 2, 300), theme: .default)
        let legacyBlob = try encode(legacy)
        XCTAssertEqual(try decode(legacyBlob), legacy)
    }

    // U1c2 shell column-selection host contract: suppress the linear
    // primary selection while keeping overlay ranges and the caret cell.
    func testShowPrimarySelectionFalseSuppressesPrimaryButKeepsOverlayRanges() {
        let editor = Editor.fromText("hello world")
        setSelections(editor, [Selection(anchor: 0, head: 5)])
        let selection: UInt32 = 0x444444FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: selection)
        let viewport = Viewport(0, 1, 300)
        let shown = editor.frame(
            EditorFrameRequest(viewport: viewport, theme: theme))
        XCTAssertEqual(rects(shown, rgba: selection).count, 1)

        let primaryHidden = editor.frame(
            EditorFrameRequest(
                viewport: viewport, theme: theme,
                options: EditorFrameOptions(
                    showGutter: false, showPrimarySelection: false)))
        XCTAssertTrue(
            rects(primaryHidden, rgba: selection).isEmpty,
            "primary selection must be suppressed for a column selection")
        let carets = primaryHidden.primitives.compactMap {
            primitive -> (x: Float, h: Float, rgba: UInt32)? in
            guard case .caret(let x, _, let h, let rgba) = primitive
            else { return nil }
            return (x, h, rgba)
        }
        let advance = editor.shaper.charAdvance(size: editor.fontSize)
        let lineHeight = editor.shaper.fontMetrics(
            .monospace(), size: editor.fontSize).lineHeight
        XCTAssertEqual(carets.count, 1, "suppressing selection keeps the caret")
        XCTAssertEqual(carets[0].x, 5 * advance, accuracy: 1e-3)
        XCTAssertEqual(carets[0].h, lineHeight, accuracy: 1e-3)
        XCTAssertEqual(carets[0].rgba, theme.caret)

        // The flag withholds every live selection in the slice (not a
        // per-selection multi-cursor mask); all carets still paint.
        setSelections(editor, [
            Selection(anchor: 0, head: 5),
            Selection(anchor: 6, head: 11),
        ])
        let multiHidden = editor.frame(
            EditorFrameRequest(
                viewport: viewport, theme: theme,
                options: EditorFrameOptions(
                    showGutter: false, showPrimarySelection: false)))
        XCTAssertTrue(rects(multiHidden, rgba: selection).isEmpty)
        let multiCarets = multiHidden.primitives.filter {
            if case .caret = $0 { return true }
            return false
        }
        XCTAssertEqual(multiCarets.count, 2)
        setSelections(editor, [Selection(anchor: 0, head: 5)])

        let overlayShown = editor.frame(
            EditorFrameRequest(
                viewport: viewport, theme: theme,
                overlay: EditorFrameOverlay(
                    additionalSelectionRanges: [6..<11]),
                options: EditorFrameOptions(
                    showGutter: false, showPrimarySelection: false)))
        let overlayRects = rects(overlayShown, rgba: selection)
        XCTAssertEqual(overlayRects.count, 1)
        XCTAssertGreaterThan(overlayRects[0].x, 5 * editor.shaper.charAdvance(size: editor.fontSize))
        XCTAssertEqual(
            editor.frame(
                EditorFrameRequest(
                    viewport: viewport, theme: theme,
                    options: EditorFrameOptions(showGutter: false))),
            shown,
            "default keep-primary option stays equivalent to the legacy frame")
    }

    // B1: contentWidth extends the shaping/clipping canvas for a
    // horizontally scrolled host without changing wrap segmentation.
    func testContentWidthExtendsClipWithoutChangingWrap() throws {
        let font = monoFont(14)
        let shaper = CoreTextMonospaceShaper()
        let advance = shaper.charAdvance(for: font)
        let metrics = shaper.fontMetrics(font)
        let foreground: UInt32 = 0xEEEEEEFF
        let selection: UInt32 = 0x444444FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: foreground,
            caret: 0xFFFFFFFF, selection: selection)
        let editor = Editor(
            buffer: Buffer.fromText("abcdefghij"),
            config: EditorConfig(fontSize: 14, showGutter: false))
        setSelections(editor, [Selection(anchor: 0, head: 10)])
        let viewport = Viewport(0, 1, 2 * advance)
        let clipped = editor.frameWithCoreText(
            EditorFrameRequest(
                viewport: viewport, theme: theme,
                options: EditorFrameOptions(showGutter: false)),
            font: font)
        let expanded = editor.frameWithCoreText(
            EditorFrameRequest(
                viewport: viewport, theme: theme,
                options: EditorFrameOptions(
                    showGutter: false, contentWidth: 6 * advance)),
            font: font)
        let clippedGlyphs = glyphRuns(clipped, rgba: foreground)
            .flatMap { $0.glyphs.map(\.glyphID) }
        let expandedGlyphs = glyphRuns(expanded, rgba: foreground)
            .flatMap { $0.glyphs.map(\.glyphID) }
        XCTAssertEqual(
            clippedGlyphs, cgGlyphs("abc", font: font),
            "viewport-width clip keeps clipX = textWidth + advance")
        XCTAssertEqual(
            expandedGlyphs, cgGlyphs("abcdefg", font: font),
            "contentWidth widens shaping/clipping to the scrolled canvas")
        XCTAssertGreaterThan(expandedGlyphs.count, clippedGlyphs.count)

        let clippedSelection = try XCTUnwrap(
            rects(clipped, rgba: selection).first)
        let expandedSelection = try XCTUnwrap(
            rects(expanded, rgba: selection).first)
        XCTAssertEqual(clippedSelection.w, 2 * advance, accuracy: 1e-3)
        XCTAssertEqual(expandedSelection.w, 6 * advance, accuracy: 1e-3)
        XCTAssertEqual(expandedSelection.h, metrics.lineHeight, accuracy: 1e-3)

        // Wrap still segments at the viewport width (2 columns), not
        // contentWidth (6 columns); only the render clip widens.
        let wrapEditor = Editor(
            buffer: Buffer.fromText("abcdefghij"),
            config: EditorConfig(
                wrapEnabled: true, fontSize: 14, showGutter: false))
        let wrapViewport = Viewport(0, 5, 2 * advance)
        let normalWrap = wrapEditor.frameWithCoreText(
            EditorFrameRequest(
                viewport: wrapViewport, theme: theme,
                options: EditorFrameOptions(showGutter: false)),
            font: font)
        let normalRows = wrapEditor.lastFrameInfo?.totalDisplayRows
        let normalGlyphs = glyphRuns(normalWrap, rgba: foreground)
            .flatMap { $0.glyphs.map(\.glyphID) }
        let wideWrap = wrapEditor.frameWithCoreText(
            EditorFrameRequest(
                viewport: wrapViewport, theme: theme,
                options: EditorFrameOptions(
                    showGutter: false, contentWidth: 6 * advance)),
            font: font)
        let wideRows = wrapEditor.lastFrameInfo?.totalDisplayRows
        let wideGlyphs = glyphRuns(wideWrap, rgba: foreground)
            .flatMap { $0.glyphs.map(\.glyphID) }
        XCTAssertEqual(wideRows, normalRows)
        XCTAssertEqual(wideRows, 5)
        XCTAssertEqual(
            wideGlyphs, normalGlyphs,
            "contentWidth must not change wrap row segmentation")
    }

    // M3: shell option restores legacy full-viewport header coverage for
    // selections intersecting a closed fold (gutter/inset included).
    func testFullViewportHiddenFoldSelectionOption() throws {
        let font = monoFont(14)
        let editor = Editor(
            buffer: Buffer.fromText("header\nhidden1\nhidden2\ntail"),
            config: EditorConfig(fontSize: 14, showGutter: true))
        fold(editor, headerLine: 0, hiddenThrough: 2)
        let hiddenStart = editor.buffer.lineStartChar(1)
        let hiddenEnd = editor.buffer.lineStartChar(3)
        setSelections(editor, [
            Selection(anchor: hiddenStart, head: hiddenEnd)
        ])
        let selection: UInt32 = 0x444444FF
        let theme = EditorFrameTheme(
            background: 0x000000FF, foreground: 0xFFFFFFFF,
            caret: 0xFFFFFFFF, selection: selection,
            gutterBackground: 0x111111FF, gutterForeground: 0x222222FF,
            gutterActiveForeground: 0x333333FF, showLineNumbers: true)
        let options = EditorFrameOptions(
            showGutter: true, gutterStyle: .padded(),
            contentInsetTop: 10, contentInsetLeft: 14)
        let request = EditorFrameRequest(
            viewport: Viewport(0, 2, 300), theme: theme, options: options)
        let clipped = editor.frameWithCoreText(request, font: font)
        let gutter = editor.activeLayoutContext.gutterWidth
        XCTAssertGreaterThan(gutter, 0)
        let textLeft = 14 + gutter
        let clippedRect = try XCTUnwrap(rects(clipped, rgba: selection).first)
        XCTAssertEqual(clippedRect.x, textLeft, accuracy: 1e-3)
        XCTAssertEqual(clippedRect.w, 300 - textLeft, accuracy: 1e-3)
        XCTAssertEqual(clippedRect.y, 10, accuracy: 1e-3)

        var fullOptions = options
        fullOptions.fullViewportHiddenFoldSelection = true
        let full = editor.frameWithCoreText(
            EditorFrameRequest(
                viewport: Viewport(0, 2, 300), theme: theme,
                options: fullOptions),
            font: font)
        let fullRect = try XCTUnwrap(rects(full, rgba: selection).first)
        XCTAssertEqual(fullRect.x, 0, accuracy: 1e-3)
        XCTAssertEqual(fullRect.w, 300, accuracy: 1e-3)
        XCTAssertEqual(fullRect.y, 10, accuracy: 1e-3)
    }
}
