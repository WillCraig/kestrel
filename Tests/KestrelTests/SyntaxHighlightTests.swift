import CoreText
import Metal
import UIKit
import XCTest
import KestrelEditor
import struct KestrelRender.EncodedFrame
import enum KestrelRender.EncodedPrimitive

@testable import Kestrel

/// Unit tests for syntax highlighting (issue #39): the native
/// `KestrelEditor.Editor` highlight-install + frame paths migrated
/// from the `KestrelEditorHandle` C ABI oracle (#329), the pure
/// `CoreHighlightExtractor` / `SyntaxPalette` mapping, `SyntaxHighlighter`
/// (document-open install path), and `EditorFrameBuilder` glyph-run
/// colouring. No XCUITests.
final class SyntaxHighlightTests: XCTestCase {
    private let builder = EditorFrameBuilder()
    private lazy var font: CTFont = MetalEditorView.ctFont(
        from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
    private lazy var metrics = EditorFontMetrics.metrics(for: font)

    private let javaSource = """
    public class Day01 {
        // read the input
        String label = "day one";
        public static void main(String[] args) {
            int total = 0;
            if (total == 0) total += 42;
        }
    }
    """

    // MARK: - Editor highlight/install surface (native replacement for
    //           the kestrel_editor_set_language / set_highlights C ABI)

    /// Counts glyphs painted in `rgba` in a native `KestrelEditor.Editor` frame.
    private func glyphCount(
        _ frame: EncodedFrame, rgba: UInt32
    ) -> Int {
        frame.primitives.reduce(0) { count, primitive in
            if case let .glyphRun(_, _, runRGBA, glyphs) = primitive,
               runRGBA == rgba
            {
                return count + glyphs.count
            }
            return count
        }
    }

    private func install(
        _ spans: [SyntaxHighlightSpan], in editor: KestrelEditor.Editor
    ) {
        editor.setHighlights(spans.map {
            KestrelEditor.HighlightSpan(range: $0.range, rgba: $0.rgba)
        })
    }

    private func keywordGlyphs(
        in editor: KestrelEditor.Editor, rows: Int, width: Float = 100_000
    ) -> Int {
        let frame = editor.frame(KestrelEditor.Viewport(
            firstRow: 0, rowCount: rows, widthPoints: width))
        return glyphCount(frame, rgba: 0xFF79C6FF)
    }

    func testBridgeOpensEditorSeededWithText() {
        // S4-T: KestrelEditorHandle(text:) -> native Editor.fromText /
        // KestrelBuffer.Buffer seed. The handle's isOpen flag has no native
        // equivalent (an Editor value is always open); the seeded text and
        // length assertions are unchanged.
        let editor = KestrelEditor.Editor.fromText("héllo\nworld")
        XCTAssertEqual(editor.buffer.text, "héllo\nworld")
        XCTAssertEqual(editor.buffer.lenChars, 11)
    }

    func testBridgeSetLanguageAcceptsNamesExtensionsAndPaths() {
        // S4-T: setLanguage(designator) -> native SyntaxHighlighter filename
        // designator resolution (path, bare/dotted extension, display name).
        for designator in ["java", ".java", "Java", "src/Day01.java",
                           "rs", "C++", "TypeScript", "swift", "python"] {
            let spans = SyntaxHighlighter().spans(
                text: javaSource, filename: designator,
                firstLine: 0, rowCount: 8)
            XCTAssertFalse(spans.isEmpty, designator)
        }
    }

    func testBridgeSetLanguageRejectsUnsupportedDesignators() {
        // S4-T: bare unsupported designators resolve to no grammar in the
        // native SyntaxHighlighter and paint plain text (empty spans), the
        // native counterpart of the old setLanguage failure.
        for designator in ["json", "markdown", "md",
                           "javascript", "bogus"] {
            let spans = SyntaxHighlighter().spans(
                text: javaSource, filename: designator,
                firstLine: 0, rowCount: 8)
            XCTAssertTrue(spans.isEmpty, designator)
        }
        // MIGRATION NOTE (production API/behavior difference): native
        // KestrelSyntax ships the lexical Blood fallback (Language.blood,
        // awaiting a tree-sitter grammar), so "blood" is accepted by
        // SyntaxHighlighter rather than rejected as it was by the old
        // kestrel_editor_set_language ABI.
        let bloodSpans = SyntaxHighlighter().spans(
            text: javaSource, filename: "blood",
            firstLine: 0, rowCount: 8)
        XCTAssertFalse(
            bloodSpans.isEmpty,
            "native SyntaxHighlighter routes 'blood' to the Blood fallback lexer")
    }

    func testBridgeSetLanguageClearsHighlightsForPlainText() throws {
        // Core #498 / issue #54 pin, ported to the native
        // SyntaxHighlighter + KestrelEditor.Editor highlight path: an
        // explicit no-language designator — "", "none", "text",
        // "plain-text", "txt" — or a path/dotted designator with no grammar
        // ("data.json", ".txt", "inputs/day15.txt") clears highlighting to
        // plain text.
        let highlighter = SyntaxHighlighter()
        let editor = KestrelEditor.Editor.fromText(javaSource)
        func installDesignator(_ designator: String) {
            install(
                highlighter.spans(
                    text: javaSource, filename: designator,
                    firstLine: 0, rowCount: 8),
                in: editor)
        }
        installDesignator("java")
        XCTAssertGreaterThan(
            keywordGlyphs(in: editor, rows: 8), 0,
            "Java keywords are coloured before the clear")

        for designator in ["", "none", "text", "plain-text", "txt",
                           "data.json", ".txt", "inputs/day15.txt"] {
            installDesignator("java")
            XCTAssertGreaterThan(
                keywordGlyphs(in: editor, rows: 8), 0, designator)
            installDesignator(designator)
            XCTAssertEqual(
                keywordGlyphs(in: editor, rows: 8), 0,
                "\(designator) clears highlighting to plain text")
        }

        // MIGRATION NOTE (production API gap): the old stateful
        // KestrelEditorHandle.setLanguage("json") returned false and left
        // the previously installed Java highlighting in place. The native
        // SyntaxHighlighter is stateless per (text, filename); an unknown
        // bare designator resolves to no language and paints plain text.
        // Pin the native behavior until/unless a stateful setLanguage API
        // is reintroduced.
        installDesignator("java")
        XCTAssertGreaterThan(keywordGlyphs(in: editor, rows: 8), 0)
        let rejected = highlighter.spans(
            text: javaSource, filename: "json", firstLine: 0, rowCount: 8)
        XCTAssertTrue(
            rejected.isEmpty,
            "native highlighter resolves unknown bare designators to plain text")
        installDesignator("json")
        XCTAssertEqual(
            keywordGlyphs(in: editor, rows: 8), 0,
            "native highlighter clears prior colours for an unknown bare designator")
    }

    func testBridgeLanguageInstallColorsFrameGlyphs() throws {
        // S4-T: install Java via native SyntaxHighlighter and paint through
        // KestrelEditor.Editor's highlight spans instead of the old C-ABI
        // kestrel_editor_set_language + kestrel_frame handle.
        let editor = KestrelEditor.Editor.fromText(javaSource)
        let viewport = KestrelEditor.Viewport(
            firstRow: 0, rowCount: 8, widthPoints: 100_000)
        let plain = editor.frame(viewport)
        XCTAssertEqual(
            glyphCount(plain, rgba: 0xFF79C6FF), 0,
            "no keyword-coloured glyphs before install")

        let spans = SyntaxHighlighter().spans(
            text: javaSource, filename: "java",
            firstLine: 0, rowCount: 8)
        XCTAssertFalse(spans.isEmpty)
        install(spans, in: editor)
        let colored = editor.frame(viewport)
        let keywordGlyphs = glyphCount(colored, rgba: 0xFF79C6FF)
        XCTAssertGreaterThanOrEqual(
            keywordGlyphs, 16,
            "public/class/static/void/if keywords are pink after install")
        // Plain-behind-colour: foreground glyphs still exist.
        XCTAssertGreaterThan(
            glyphCount(colored, rgba: 0xF8F8F2FF), 0)
    }

    func testBridgeSetHighlightsInstallsManualSpansAndClears() throws {
        // S4-T: the old C-ABI setHighlights(byteSpans:) took UTF-8 byte
        // ranges; the native KestrelEditor.Editor.setHighlights takes
        // `KestrelEditor.HighlightSpan(range:rgba:)` char ranges (callers
        // convert bytes with Buffer.byteToChar). For the ASCII fixture the
        // range and glyph counts are identical.
        let editor = KestrelEditor.Editor.fromText("hello world")
        let viewport = KestrelEditor.Viewport(
            firstRow: 0, rowCount: 1, widthPoints: 100_000)
        editor.setHighlights([
            KestrelEditor.HighlightSpan(range: 0..<5, rgba: 0xFF0000FF),
        ])
        XCTAssertEqual(
            glyphCount(editor.frame(viewport), rgba: 0xFF0000FF), 5)

        editor.setHighlights([])
        XCTAssertTrue(editor.highlights.isEmpty)
        XCTAssertEqual(
            glyphCount(editor.frame(viewport), rgba: 0xFF0000FF), 0,
            "empty spans clear manual highlighting")
    }

    // MARK: - Palette mapping

    func testPaletteMapsEveryCoreNightTokenToDracula() {
        // kestrel-night.json scope colours (core theme), as packed
        // 0xRRGGBBAA by kestrel_frame after set_language("java").
        let nightTokens: [UInt32] = [
            0x6272A4FF, // comment
            0xF8F8F2FF, // punctuation / foreground
            0xFF79C6FF, // keyword, operator, storage, tag
            0x8BE9FDFF, // type, escape
            0x50FA7BFF, // function
            0xF1FA8CFF, // string, attribute
            0xFFB86CFF, // regexp, constant
            0xBD93F9FF, // numeric
            0xFF5555FF, // macro, invalid
            0x6CB6FFFF, // parameter (Night blue)
            0x57E6D9FF, // property (Night teal)
        ]
        for token in nightTokens {
            let mapped = SyntaxPalette.color(forCoreRGBA: token)
            XCTAssertEqual(mapped, token, "token \(token) maps onto its Dracula twin")
            XCTAssertEqual(mapped & 0xFF, 0xFF, "mapped token stays opaque")
            XCTAssertNotEqual(mapped, DraculaPalette.background)
        }
        XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0xFF79C6FF), DraculaPalette.pink)
        XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0x6272A4FF), DraculaPalette.comment)
        XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0x6CB6FFFF), SyntaxPalette.blue)
        XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0x57E6D9FF), SyntaxPalette.teal)
    }

    func testPalettePassesUnknownColorsThroughUnchanged() {
        XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0x12345678), 0x12345678)
        XCTAssertEqual(SyntaxPalette.color(forCoreRGBA: 0x00000000), 0)
    }

    // MARK: - Extractor (pure, synthetic frames)

    private func glyph(_ scalar: UInt32, dx: Float = 0) -> EncodedGlyph {
        EncodedGlyph(glyphID: scalar, dx: dx, dy: 0)
    }

    /// A KDL1 blob shaped like a core frame: background, gutter,
    /// then per row text runs followed by a gutter run at x < 30.
    private func syntheticFrame(rows: [[(UInt32, [EncodedGlyph])]]) throws -> [UInt8] {
        var primitives: [DisplayListPrimitive] = [
            .rect(x: 0, y: 0, w: 200, h: 100, rgba: DraculaPalette.background),
            .rect(x: 0, y: 0, w: 30, h: 100, rgba: 0x21222CFF),
        ]
        for (rowIndex, row) in rows.enumerated() {
            let y = Float(10 + rowIndex * 20)
            var x: Float = 30
            for (rgba, glyphs) in row {
                primitives.append(.glyphRun(x: x, y: y, rgba: rgba, glyphs: glyphs))
                x += 10 * Float(glyphs.count)
            }
            // Gutter line number run: digits, left of the gutter edge.
            primitives.append(.glyphRun(
                x: 5, y: y, rgba: DraculaPalette.comment,
                glyphs: [glyph(49, dx: 0)]))
        }
        return try DisplayListCodec.encode(DisplayListFrame(primitives: primitives))
    }

    func testExtractorMapsGlyphColorsToDocumentSpans() throws {
        // "abc": pink a+b, foreground c (no span), gutter ignored.
        let bytes = try syntheticFrame(rows: [[
            (DraculaPalette.pink, [glyph(97), glyph(98, dx: 10)]),
            (DraculaPalette.foreground, [glyph(99, dx: 20)])
        ]])
        let spans = CoreHighlightExtractor.spans(
            frameBytes: bytes, text: "abc", firstLine: 0)
        XCTAssertEqual(spans, [
            SyntaxHighlightSpan(range: 0..<2, rgba: DraculaPalette.pink),
        ])
    }

    func testExtractorExcludesGutterRunsAndCountsEmptyLines() throws {
        let pink = DraculaPalette.pink
        let bytes = try syntheticFrame(rows: [
            [(pink, [glyph(97)])], // "a"
            [],                     // empty line: gutter run only
            [(pink, [glyph(98)])], // "b"
        ])
        let spans = CoreHighlightExtractor.spans(
            frameBytes: bytes, text: "a\n\nb", firstLine: 0)
        XCTAssertEqual(spans, [
            SyntaxHighlightSpan(range: 0..<1, rgba: pink),
            SyntaxHighlightSpan(range: 3..<4, rgba: pink),
        ])
    }

    func testExtractorSkipsLinesWhoseGlyphsDoNotZip() throws {
        // Glyph scalars disagree with the text ("xy" vs "ab").
        let bytes = try syntheticFrame(rows: [[
            (DraculaPalette.pink, [glyph(120), glyph(121)])
        ]])
        XCTAssertEqual(CoreHighlightExtractor.spans(
            frameBytes: bytes, text: "ab", firstLine: 0), [])
        // Count disagrees (one glyph for two characters).
        let short = try syntheticFrame(rows: [[
            (DraculaPalette.pink, [glyph(97)])
        ]])
        XCTAssertEqual(CoreHighlightExtractor.spans(
            frameBytes: short, text: "ab", firstLine: 0), [])
        // Garbage bytes never trap.
        XCTAssertEqual(CoreHighlightExtractor.spans(
            frameBytes: [1, 2, 3], text: "ab", firstLine: 0), [])
    }

    func testExtractorRespectsFirstLineOffset() throws {
        let bytes = try syntheticFrame(rows: [[
            (DraculaPalette.pink, [glyph(98)]) // "b" on line 1
        ]])
        let spans = CoreHighlightExtractor.spans(
            frameBytes: bytes, text: "a\nb", firstLine: 1)
        XCTAssertEqual(spans, [
            SyntaxHighlightSpan(range: 2..<3, rgba: DraculaPalette.pink),
        ])
    }

    // MARK: - Highlighter (document-open install path, real core)

    private func slice(_ text: String, _ range: Range<Int>) -> String {
        let start = text.index(text.startIndex, offsetBy: range.lowerBound)
        let end = text.index(text.startIndex, offsetBy: range.upperBound)
        return String(text[start..<end])
    }

    private func spanCovering(_ text: String, _ needle: String,
                              in spans: [SyntaxHighlightSpan]) -> SyntaxHighlightSpan? {
        guard let needleRange = text.range(of: needle) else { return nil }
        let range = text.distance(from: text.startIndex, to: needleRange.lowerBound)
            ..< text.distance(from: text.startIndex, to: needleRange.upperBound)
        return spans.first { $0.range == range }
    }

    func testHighlighterColorsJavaKeywordsCommentsStringsNumbers() {
        let highlighter = SyntaxHighlighter()
        let spans = highlighter.spans(
            text: javaSource, filename: "Day01.java", firstLine: 0, rowCount: 8)
        XCTAssertFalse(spans.isEmpty)
        XCTAssertEqual(spanCovering(javaSource, "public", in: spans)?.rgba,
                       DraculaPalette.pink, "keyword colour")
        XCTAssertEqual(spanCovering(javaSource, "class", in: spans)?.rgba,
                       DraculaPalette.pink, "keyword colour")
        XCTAssertEqual(spanCovering(javaSource, "// read the input", in: spans)?.rgba,
                       DraculaPalette.comment, "comment colour")
        XCTAssertEqual(spanCovering(javaSource, "\"day one\"", in: spans)?.rgba,
                       DraculaPalette.yellow, "string colour")
        XCTAssertEqual(spanCovering(javaSource, "String", in: spans)?.rgba,
                       DraculaPalette.cyan, "type colour")
        // Note: Java number literals capture as @number in core,
        // and the Kestrel Night theme has no `number` rule yet
        // (its numeric rule is constant.numeric), so core paints
        // them foreground today — a kestrel-core theme follow-up,
        // not something the shell palette can distinguish.
        // Every span slices real source text and stays in bounds.
        for span in spans {
            XCTAssertLessThanOrEqual(span.range.upperBound, javaSource.count)
            _ = slice(javaSource, span.range)
        }
    }

    func testHighlighterAcceptsFullPathAndExtensionDesignators() {
        let byPath = SyntaxHighlighter().spans(
            text: javaSource, filename: "/Users/willy/aoc/Day01.java",
            firstLine: 0, rowCount: 8)
        XCTAssertFalse(byPath.isEmpty, "absolute path installs Java")
        let byExtension = SyntaxHighlighter().spans(
            text: "fn main() {}", filename: ".rs", firstLine: 0, rowCount: 1)
        XCTAssertFalse(byExtension.isEmpty, "bare extension installs Rust")
    }

    func testHighlighterReturnsPlainForUnsupportedOrMissingFilename() {
        let highlighter = SyntaxHighlighter()
        XCTAssertEqual(highlighter.spans(
            text: javaSource, filename: "notes.md",
            firstLine: 0, rowCount: 8), [])
        XCTAssertEqual(highlighter.spans(
            text: javaSource, filename: nil, firstLine: 0, rowCount: 8), [])
        XCTAssertEqual(highlighter.spans(
            text: javaSource, filename: "data.json",
            firstLine: 0, rowCount: 8), [])
    }

    func testHighlighterRefreshesAfterEdit() {
        let highlighter = SyntaxHighlighter()
        let before = highlighter.spans(
            text: "class A {}", filename: "A.java", firstLine: 0, rowCount: 1)
        XCTAssertEqual(spanCovering("class A {}", "class", in: before)?.rgba,
                       DraculaPalette.pink)
        let edited = "class A { String s = \"x\"; }"
        // Wave-2C S3: edits now sync incrementally into the live
        // shadow editor, and core reparses those in the background
        // (issue #411 — frames serve the invalidated cache while
        // the job is pending), so poll like the display loop does
        // until the inserted string colours. Each poll re-requests
        // the core frame during the highlighter's settle window.
        var after: [SyntaxHighlightSpan] = []
        for _ in 0..<400 {
            after = highlighter.spans(
                text: edited, filename: "A.java", firstLine: 0, rowCount: 1)
            if spanCovering(edited, "\"x\"", in: after)?.rgba == DraculaPalette.yellow {
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(spanCovering(edited, "\"x\"", in: after)?.rgba,
                       DraculaPalette.yellow,
                       "edited text re-highlights after incremental sync")
    }

    /// Polls `spans` until it equals `expected` (the background
    /// reparse settle, see `testHighlighterRefreshesAfterEdit`).
    private func pollSpans(
        _ highlighter: SyntaxHighlighter, text: String, filename: String?,
        firstLine: Int, rowCount: Int, until expected: [SyntaxHighlightSpan]
    ) -> [SyntaxHighlightSpan] {
        var result: [SyntaxHighlightSpan] = []
        for _ in 0..<400 {
            result = highlighter.spans(
                text: text, filename: filename,
                firstLine: firstLine, rowCount: rowCount)
            if result == expected { break }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return result
    }

    func testHighlighterIncrementalEditMatchesFreshInstall() {
        // Wave-2C S3: a keystroke synced into the live shadow
        // editor must end up coloured exactly like a fresh
        // install of the edited text (no reseed regression).
        let edited = "class A { String s = \"x\"; }"
        let fresh = SyntaxHighlighter().spans(
            text: edited, filename: "A.java", firstLine: 0, rowCount: 1)
        XCTAssertFalse(fresh.isEmpty)

        let highlighter = SyntaxHighlighter()
        _ = highlighter.spans(
            text: "class A {}", filename: "A.java", firstLine: 0, rowCount: 1)
        let synced = pollSpans(
            highlighter, text: edited, filename: "A.java",
            firstLine: 0, rowCount: 1, until: fresh)
        XCTAssertEqual(synced, fresh,
                       "incrementally synced edit colours identically to a fresh install")

        // A second incremental edit (deletion) on the same
        // long-lived shadow editor converges the same way.
        let trimmed = "class A { String s = \"y\"; }"
        let freshTrimmed = SyntaxHighlighter().spans(
            text: trimmed, filename: "A.java", firstLine: 0, rowCount: 1)
        let syncedTrimmed = pollSpans(
            highlighter, text: trimmed, filename: "A.java",
            firstLine: 0, rowCount: 1, until: freshTrimmed)
        XCTAssertEqual(syncedTrimmed, freshTrimmed)
    }

    // MARK: - Wave-2C S4 (relative/sample highlight designator)

    func testHighlighterColorsSeededPythonSampleViaRelativePath() {
        // The seeded sample's path is relative
        // ("advent-of-code/day-01/solution.py"); passed as the
        // highlight designator it must install Python colours.
        let sample = SampleProject.documents(documentTexts: [:])
            .first { $0.path == SampleProject.solutionPath }?.text ?? ""
        XCTAssertFalse(sample.isEmpty)
        XCTAssertFalse(SampleProject.solutionPath.hasPrefix("/"),
                       "the seeded sample really is a relative path")
        let spans = SyntaxHighlighter().spans(
            text: sample, filename: SampleProject.solutionPath,
            firstLine: 0, rowCount: 20)
        XCTAssertFalse(spans.isEmpty, "relative sample path installs Python")
        XCTAssertEqual(
            spanCovering(sample, "# Advent of Code — Day 1", in: spans)?.rgba,
            DraculaPalette.comment, "sample comment is coloured")
        XCTAssertEqual(
            spanCovering(sample, "\"__main__\"", in: spans)?.rgba,
            DraculaPalette.yellow, "sample string is coloured")
    }

    func testMetalViewHighlightFilenameColorsRelativePathWhileVimFilenameNil() {
        // S4 regression at the seam the display link uses: the
        // host passes vimFilename=nil for relative paths (Vim `%`
        // rule) but highlightFilename=<path>; colours must flow.
        let sample = SampleProject.documents(documentTexts: [:])
            .first { $0.path == SampleProject.solutionPath }?.text ?? ""
        let view = MetalEditorView(text: sample)
        view.vimFilename = nil
        view.highlightFilename = SampleProject.solutionPath
        let spans = view.highlightSpans(forText: sample, firstLine: 0, rowCount: 20)
        XCTAssertFalse(spans.isEmpty,
                       "relative path colours via highlightFilename")
        XCTAssertEqual(
            spanCovering(sample, "# Advent of Code — Day 1", in: spans)?.rgba,
            DraculaPalette.comment)

        // Fallback: with no highlightFilename, an absolute
        // vimFilename still drives highlighting (pre-S4 callers).
        let fallback = MetalEditorView(text: sample)
        fallback.highlightFilename = nil
        fallback.vimFilename = "/tmp/solution.py"
        XCTAssertFalse(
            fallback.highlightSpans(forText: sample, firstLine: 0, rowCount: 20).isEmpty,
            "absolute vimFilename remains the highlight fallback")

        // highlightFilename wins over vimFilename when both set.
        let precedence = MetalEditorView(text: "class A {}")
        precedence.vimFilename = "/tmp/A.java"
        precedence.highlightFilename = "notes.txt"
        XCTAssertEqual(
            precedence.highlightSpans(
                forText: "class A {}", firstLine: 0, rowCount: 1),
            [],
            "highlightFilename (no grammar) wins over vimFilename")
    }

    func testHighlighterWindowLimitsSpansToVisibleRows() {
        let text = "// title\n\npublic class B {}"
        let spans = SyntaxHighlighter().spans(
            text: text, filename: "B.java", firstLine: 2, rowCount: 1)
        XCTAssertFalse(spans.isEmpty)
        for span in spans {
            XCTAssertGreaterThanOrEqual(span.range.lowerBound, 10,
                                        "only line 3 (offset 10) is in the window")
        }
        XCTAssertEqual(spanCovering(text, "public", in: spans)?.rgba,
                       DraculaPalette.pink)
    }

    func testHighlighterSkipsOversizedDocuments() {
        let huge = String(repeating: "public class A {}\n",
                          count: SyntaxHighlighter.maximumHighlightBytes / 16 + 1)
        XCTAssertGreaterThan(huge.utf8.count, SyntaxHighlighter.maximumHighlightBytes)
        XCTAssertEqual(SyntaxHighlighter().spans(
            text: huge, filename: "A.java", firstLine: 0, rowCount: 4), [])
    }

    // MARK: - Frame builder glyph colouring

    private func glyphRuns(
        _ frame: DisplayListFrame
    ) -> [(x: Float, y: Float, rgba: UInt32, glyphs: [EncodedGlyph])] {
        frame.primitives.compactMap { primitive in
            guard case let .glyphRun(x, y, rgba, glyphs) = primitive else { return nil }
            return (x, y, rgba, glyphs)
        }
    }

    func testFrameBuilderColorsSpannedGlyphsAndLeavesRestForeground() {
        let text = "public class Foo {}"
        let frame = builder.build(
            text: text, viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics,
            highlightSpans: [SyntaxHighlightSpan(
                range: 0..<6, rgba: DraculaPalette.pink)])
        let runs = glyphRuns(frame)
        let pinkGlyphs = runs.filter { $0.rgba == DraculaPalette.pink }
            .map { $0.glyphs.count }.reduce(0, +)
        XCTAssertEqual(pinkGlyphs, 6, "exactly 'public' is pink")
        XCTAssertEqual(runs.map { $0.glyphs.count }.reduce(0, +), text.count,
                       "every character still shapes exactly one glyph")
        XCTAssertTrue(runs.contains {
            $0.rgba == EditorFrameBuilder.Theme.kestrelNight.foreground
        })
    }

    func testFrameBuilderWithoutSpansPaintsAllForeground() {
        let frame = builder.build(
            text: "public class Foo {}", viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics)
        XCTAssertTrue(glyphRuns(frame).allSatisfy {
            $0.rgba == EditorFrameBuilder.Theme.kestrelNight.foreground
        })
    }

    func testFrameBuilderSpanAfterTabStartsPastTheTab() {
        let frame = builder.build(
            text: "\tpublic", viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics,
            highlightSpans: [SyntaxHighlightSpan(
                range: 1..<7, rgba: DraculaPalette.pink)])
        let pink = glyphRuns(frame).filter { $0.rgba == DraculaPalette.pink }
        XCTAssertEqual(pink.map { $0.glyphs.count }.reduce(0, +), 6)
        let firstX = pink.first.map { $0.x + ($0.glyphs.first?.dx ?? 0) } ?? 0
        XCTAssertGreaterThan(firstX, Float(3 * metrics.charAdvance),
                             "pink glyphs start one tab stop (4 cols) in")
    }

    func testFrameBuilderLaterSpanWinsOnOverlap() {
        let frame = builder.build(
            text: "public", viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics,
            highlightSpans: [
                SyntaxHighlightSpan(range: 0..<6, rgba: DraculaPalette.pink),
                SyntaxHighlightSpan(range: 0..<6, rgba: DraculaPalette.red),
            ])
        let runs = glyphRuns(frame)
        XCTAssertFalse(runs.contains { $0.rgba == DraculaPalette.pink })
        XCTAssertEqual(runs.map { $0.glyphs.count }.reduce(0, +), 6)
        XCTAssertTrue(runs.allSatisfy { $0.rgba == DraculaPalette.red })
    }

    func testFrameBuilderSplitLinesMemoizedByExactText() {
        // Wave-2C S3: the shared builder instance memoizes its
        // split by exact text; edits must never serve stale lines.
        let text = "a\nb\n\nc"
        let first = builder.splitLines(text)
        let second = builder.splitLines(text)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.map(\.text), ["a", "b", "", "c"])
        XCTAssertEqual(builder.splitLines("a\nx").map(\.text), ["a", "x"],
                       "edited text re-splits instead of serving the memo")
        XCTAssertEqual(builder.splitLines(text), first,
                       "switching back re-splits to the same answer")
    }

    func testFrameBuilderPrecomputedLinesMatchSplitPath() {
        // A frame built from caller-supplied lines (the display
        // link's one-split-per-frame path) paints identically to
        // the split-inside path.
        let text = "public class Foo {}"
        let plain = builder.build(
            text: text, viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics)
        let precomputed = builder.build(
            text: text, viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics,
            precomputedLines: builder.splitLines(text))
        XCTAssertEqual(precomputed.primitives, plain.primitives)
    }

    func testFrameBuilderPaintsEasymotionLabelsOverGlyphs() {
        // Core #550 labels (issue #54): the label character
        // replaces the target glyph 1:1 over a selection-colour
        // cell, so glyph counts and highlight offsets stay aligned.
        let text = "one two one"
        let plain = builder.build(
            text: text, viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics)
        let labeled = builder.build(
            text: text, viewportSize: CGSize(width: 400, height: 100),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil,
            font: font, metrics: metrics,
            easymotionLabels: [
                EasymotionLabelOverlay(characterOffset: 8, label: "a"),
            ])
        let plainGlyphs = glyphRuns(plain)
        let labeledRuns = glyphRuns(labeled)
        XCTAssertEqual(
            plainGlyphs.map { $0.glyphs.count }.reduce(0, +),
            labeledRuns.map { $0.glyphs.count }.reduce(0, +),
            "label substitution preserves glyph count")
        XCTAssertNotEqual(
            plainGlyphs.flatMap { $0.glyphs.map { $0.glyphID } },
            labeledRuns.flatMap { $0.glyphs.map { $0.glyphID } },
            "the label character replaces the target glyph")
        let selectionRects = labeled.primitives.filter { primitive in
            if case let .rect(_, _, _, _, rgba) = primitive {
                return rgba == EditorFrameBuilder.Theme.kestrelNight.selection
            }
            return false
        }
        XCTAssertEqual(selectionRects.count, 1,
                       "one selection-colour cell backs the label")
    }
}

/// End-to-end pixel check (issue #39): a span-coloured run must
/// rasterize in its span colour, not the theme foreground.
final class SyntaxHighlightRenderTests: XCTestCase {
    func testSpannedGlyphsRenderInSpanColor() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let renderer = try XCTUnwrap(MetalDisplayListRenderer(device: device))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 200, height: 64, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))

        let font = MetalEditorView.ctFont(
            from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
        let metrics = EditorFontMetrics.metrics(for: font)
        let frame = EditorFrameBuilder().build(
            text: "public", viewportSize: CGSize(width: 200, height: 64),
            scrollOffset: .zero, caretCharIndex: 6, selection: nil,
            font: font, metrics: metrics,
            highlightSpans: [SyntaxHighlightSpan(
                range: 0..<6, rgba: DraculaPalette.pink)])
        XCTAssertTrue(renderer.renderOffscreen(
            frameBytes: try DisplayListCodec.encode(frame), into: target,
            font: font, scale: 2,
            clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)))

        var bytes = [UInt8](repeating: 0, count: 200 * 64 * 4)
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            target.getBytes(base, bytesPerRow: 200 * 4,
                            from: MTLRegionMake2D(0, 0, 200, 64), mipmapLevel: 0)
        }
        // Dracula pink is (255, 121, 198); blended over the dark
        // background #(40,42,54), well-covered ink pixels stay
        // bright in R and B with G well below R.
        var pinkPixels = 0
        var foregroundPixels = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = Int(bytes[i + 2]), g = Int(bytes[i + 1]), b = Int(bytes[i])
            if r > 180, b > 140, g < 200 { pinkPixels += 1 }
            // Foreground-white ink is counted only left of the
            // caret (painted theme.caret white at the end of
            // "public"); the spanned glyphs themselves must not
            // rasterize in the plain foreground.
            let column = (i / 4) % 200
            if column < 110, r > 200, g > 200, b > 200 { foregroundPixels += 1 }
        }
        XCTAssertGreaterThan(pinkPixels, 20, "pink keyword ink must reach the texture")
        XCTAssertEqual(foregroundPixels, 0,
                       "no plain-foreground ink: the run took its span colour")
    }
}
