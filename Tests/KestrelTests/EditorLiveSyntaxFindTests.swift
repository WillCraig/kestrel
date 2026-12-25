import CoreText
import KestrelEditor
import KestrelRender
import KestrelSyntax
import UIKit
import XCTest

@testable import Kestrel

private typealias AppFindOptions = Kestrel.FindOptions

/// Wave 2 item 2 focused tests: live document-backed syntax spans (visible
/// window only, cached per buffer identity) and document-backed find/replace
/// projections (no stale text snapshot, exact UTF-16/scalar/Character mapping).
@MainActor
final class EditorLiveSyntaxFindTests: XCTestCase {
    private let javaNonASCII = """
    // 中文 😀 e\u{301}
    public class A {
        String s = "中😀";
    }
    """

    private func makeView(
        text: String, path: String = "A.java", size: CGSize = CGSize(width: 400, height: 300)
    ) -> MetalEditorView {
        let document = NativeEditorDocument(
            path: path, text: text, baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        view.highlightFilename = path
        return view
    }

    private func glyphRunColors(_ frame: EncodedFrame) -> Set<UInt32> {
        Set(frame.primitives.compactMap { primitive -> UInt32? in
            guard case .glyphRun(_, _, let rgba, _) = primitive else { return nil }
            return rgba
        })
    }

    // MARK: - Document-backed syntax spans

    func testDocumentBackedHighlighterMatchesTextPathOnNonASCII() {
        let document = NativeEditorDocument(
            path: "A.java", text: javaNonASCII, baseline: .currentText)
        let theme = EditorFrameBuilder.Theme.kestrelNight
        let textSpans = SyntaxHighlighter().spans(
            text: javaNonASCII, filename: "A.java", firstLine: 0,
            rowCount: 4, theme: theme)
        let docHighlighter = SyntaxHighlighter()
        let docSpans = docHighlighter.spans(
            in: document, filename: "A.java", firstLine: 0, rowCount: 4,
            theme: theme)
        XCTAssertFalse(docSpans.isEmpty)
        XCTAssertEqual(docSpans, textSpans)
        XCTAssertEqual(docHighlighter.lastRequestedLineRange, 0..<4)

        // CRLF text: Character ranges must match the legacy builder split
        // exactly (CRLF is one Character spanning two scalars).
        let crlf = "// 中\r\npublic class A {\r\n}\r\n"
        let crlfDoc = NativeEditorDocument(
            path: "A.java", text: crlf, baseline: .currentText)
        let crlfText = SyntaxHighlighter().spans(
            text: crlf, filename: "A.java", firstLine: 0, rowCount: 4, theme: theme)
        let crlfDocSpans = SyntaxHighlighter().spans(
            in: crlfDoc, filename: "A.java", firstLine: 0, rowCount: 4, theme: theme)
        XCTAssertEqual(crlfDocSpans, crlfText)

        // Windowed spans equal the legacy windowed path (combined emoji in
        // comments + strings).
        let windowText = SyntaxHighlighter().spans(
            text: javaNonASCII, filename: "A.java", firstLine: 2, rowCount: 1,
            theme: theme)
        let windowDoc = SyntaxHighlighter().spans(
            in: document, filename: "A.java", firstLine: 2, rowCount: 1,
            theme: theme)
        XCTAssertEqual(windowDoc, windowText)
        XCTAssertFalse(windowDoc.isEmpty)
        for span in windowDoc {
            XCTAssertGreaterThanOrEqual(span.range.lowerBound, javaNonASCII.distance(
                from: javaNonASCII.startIndex,
                to: javaNonASCII.range(of: "    String")!.lowerBound))
        }
    }

    func testDocumentBackedHighlighterPreservesThemeTokenRemap() {
        let document = NativeEditorDocument(
            path: "A.java", text: javaNonASCII, baseline: .currentText)
        for theme in [
            EditorFrameBuilder.Theme.draculaColorful,
            EditorFrameBuilder.Theme.kestrelDay,
            EditorFrameBuilder.Theme.kestrelNightHighContrast,
        ] {
            let textSpans = SyntaxHighlighter().spans(
                text: javaNonASCII, filename: "A.java", firstLine: 0,
                rowCount: 4, theme: theme)
            let docSpans = SyntaxHighlighter().spans(
                in: document, filename: "A.java", firstLine: 0, rowCount: 4,
                theme: theme)
            XCTAssertFalse(textSpans.isEmpty)
            XCTAssertEqual(docSpans, textSpans)
            // The theme remap actually changes at least one colour on the
            // light theme (no accidental identity fallback).
            if theme == .kestrelDay {
                XCTAssertNotEqual(
                    Set(docSpans.map(\.rgba)),
                    Set(SyntaxHighlighter().spans(
                        in: document, filename: "A.java", firstLine: 0,
                        rowCount: 4, theme: .draculaColorful).map(\.rgba)))
            }
        }
    }

    func testLiveFrameProviderUsesVisibleLineWindowNotWholeBuffer() throws {
        let line = "public class A {}\n"
        let text = String(repeating: line, count: 10_000)
        XCTAssertLessThan(text.utf8.count, SyntaxHighlighter.maximumHighlightBytes)
        let view = makeView(text: text, path: "A.java", size: CGSize(width: 400, height: 240))
        let result = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertFalse(result.frame.primitives.isEmpty)
        let requested = try XCTUnwrap(view.syntaxHighlighter.lastRequestedLineRange)
        XCTAssertGreaterThan(requested.count, 0)
        XCTAssertLessThan(requested.count, 80)
        XCTAssertLessThan(requested.upperBound, 10_000)
        let byteRange = try XCTUnwrap(view.syntaxHighlighter.lastHighlightedByteRange)
        XCTAssertLessThan(byteRange.count, 8_000)
        XCTAssertEqual(view.syntaxHighlighter.documentStateRebuildCount, 1)
        let requestsAfterFirst = view.syntaxHighlighter.documentSpanRequestCount

        // Steady-state frame reuses cached bytes/tree; provider still only
        // asked for the visible line window.
        _ = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertEqual(view.syntaxHighlighter.documentStateRebuildCount, 1)
        XCTAssertGreaterThan(view.syntaxHighlighter.documentSpanRequestCount, requestsAfterFirst)
        XCTAssertEqual(view.syntaxHighlighter.lastRequestedLineRange, requested)

        // One edit rebuilds once; next frame is cached again.
        let document = try XCTUnwrap(view.document)
        try document.setCursor(at: 0)
        try document.insertText("// header\n")
        _ = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertEqual(view.syntaxHighlighter.documentStateRebuildCount, 2)
        _ = view.makeDirectFrame(fullRedraw: true, damage: [])
        XCTAssertEqual(view.syntaxHighlighter.documentStateRebuildCount, 2)
    }

    func testDocumentHighlighterCapsFallbackAndLanguageResolution() {
        let theme = EditorFrameBuilder.Theme.kestrelNight
        // 512 KiB cap.
        let huge = String(repeating: "public class A {}\n",
            count: SyntaxHighlighter.maximumHighlightBytes / 16 + 1)
        let hugeDoc = NativeEditorDocument(
            path: "A.java", text: huge, baseline: .currentText)
        XCTAssertEqual(
            SyntaxHighlighter().spans(
                in: hugeDoc, filename: "A.java", firstLine: 0, rowCount: 4,
                theme: theme), [])
        // Blood lexical fallback.
        let bloodText = "fn main() { let x = 1 }"
        let bloodDoc = NativeEditorDocument(
            path: "main.blood", text: bloodText, baseline: .currentText)
        let bloodSpans = SyntaxHighlighter().spans(
            in: bloodDoc, filename: "main.blood", firstLine: 0, rowCount: 1,
            theme: theme)
        XCTAssertFalse(bloodSpans.isEmpty)
        XCTAssertEqual(
            bloodSpans,
            SyntaxHighlighter().spans(
                text: bloodText, filename: "main.blood", firstLine: 0,
                rowCount: 1, theme: theme))
        // Unknown bare json / plain designators paint plain text.
        let jsonDoc = NativeEditorDocument(
            path: "data.json", text: "{\"a\": 1}", baseline: .currentText)
        XCTAssertEqual(
            SyntaxHighlighter().spans(
                in: jsonDoc, filename: "json", firstLine: 0, rowCount: 1,
                theme: theme), [])
        XCTAssertEqual(
            SyntaxHighlighter().spans(
                in: jsonDoc, filename: "data.json", firstLine: 0, rowCount: 1,
                theme: theme), [])
    }

    func testLiveFrameColorsSyntaxAndUpdatesAfterDocumentEdit() {
        let view = makeView(text: "public class A {}", path: "A.java")
        let first = view.makeDirectFrame(fullRedraw: true, damage: []).frame
        XCTAssertTrue(glyphRunColors(first).contains(DraculaPalette.pink))
        let firstSpans = view.highlightSpans(
            in: view.document!, firstLine: 0, rowCount: 1)
        XCTAssertFalse(firstSpans.isEmpty)

        // Inserting a comment at the start changes the cached spans and the
        // next direct frame paints the comment colour immediately.
        let document = view.document!
        try? document.setCursor(at: 0)
        try? document.insertText("// note\n")
        let second = view.makeDirectFrame(fullRedraw: true, damage: []).frame
        XCTAssertTrue(glyphRunColors(second).contains(DraculaPalette.comment))
        let secondSpans = view.highlightSpans(
            in: document, firstLine: 0, rowCount: 1)
        XCTAssertNotEqual(secondSpans, firstSpans)
        XCTAssertEqual(secondSpans.first?.rgba, DraculaPalette.comment)
    }

    // MARK: - Document-backed find/replace

    func testDocumentFindMatchesNonASCIIMatchesCoreEngine() throws {
        let text = "😀a中a e\u{301}a\r\n🇺🇸a"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let options = AppFindOptions(caseSensitive: true)
        let docMatches = try document.findMatches(query: "a", options: options)
        let coreMatches = try EditorFindEngine.findAll(
            query: "a", options: options, in: text)
        let mirrorMatches = try FindReplaceEngine.findAll(
            query: "a", options: options, in: text)
        XCTAssertEqual(docMatches.count, 4)
        XCTAssertEqual(docMatches, coreMatches)
        XCTAssertEqual(docMatches, mirrorMatches)
        XCTAssertEqual(docMatches.map(\.range), [1..<2, 3..<4, 6..<7, 9..<10])

        // Regex + case-insensitive + whole-word parity.
        let regexOptions = AppFindOptions(caseSensitive: false, wholeWord: true, useRegex: true)
        for query in ["a+", "\\p{L}", "a"] {
            let doc = try document.findMatches(query: query, options: regexOptions)
            let core = try EditorFindEngine.findAll(
                query: query, options: regexOptions, in: text)
            XCTAssertEqual(doc.map(\.range), core.map(\.range), query)
        }

        // Replacement edit and replace-all result match the text-based path.
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = AppFindOptions(caseSensitive: true)
        model.replacement = "Z"
        model.refresh(document: document, caretCharIndex: 0)
        XCTAssertEqual(model.matches, docMatches)
        let docAll = model.replaceAllResult(in: document)
        let textAll = model.replaceAllResult(in: text)
        XCTAssertEqual(docAll?.text, textAll?.text)
        XCTAssertEqual(docAll?.count, textAll?.count)
        XCTAssertEqual(docAll?.count, 4)
        // Replace-all result is non-mutating.
        XCTAssertEqual(document.text, text)
        let docEdit = model.replacementEdit(in: document)
        let textEdit = model.replacementEdit(in: text)
        XCTAssertEqual(docEdit?.range, textEdit?.range)
        XCTAssertEqual(docEdit?.insertion, textEdit?.insertion)
    }

    func testDocumentBackedReplacementEditMatchesTextPathOnUnicode() throws {
        let text = "😀a中a e\u{301}a\r\na"
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        for options in [
            AppFindOptions(caseSensitive: true),
            AppFindOptions(caseSensitive: true, useRegex: true),
        ] {
            let query = options.useRegex ? "(a)" : "a"
            let replacement = options.useRegex ? "[$1]" : "Z"
            let documentModel = FindReplaceViewModel()
            documentModel.query = query
            documentModel.options = options
            documentModel.replacement = replacement
            let textModel = FindReplaceViewModel()
            textModel.query = query
            textModel.options = options
            textModel.replacement = replacement

            documentModel.refresh(document: document, caretCharIndex: 0)
            textModel.refresh(text: text, caretCharIndex: 0)
            XCTAssertEqual(documentModel.matches, textModel.matches)
            XCTAssertEqual(documentModel.matches.count, 4)

            for _ in 0..<documentModel.matches.count {
                let docEdit = try XCTUnwrap(
                    documentModel.replacementEdit(in: document))
                let textEdit = try XCTUnwrap(
                    textModel.replacementEdit(in: text))
                XCTAssertEqual(docEdit.range, textEdit.range)
                XCTAssertEqual(docEdit.insertion, textEdit.insertion)
                documentModel.next()
                textModel.next()
            }
            let docAll = try XCTUnwrap(documentModel.replaceAllResult(in: document))
            let textAll = try XCTUnwrap(textModel.replaceAllResult(in: text))
            XCTAssertEqual(docAll.text, textAll.text)
            XCTAssertEqual(docAll.count, textAll.count)
            XCTAssertEqual(docAll.count, 4)
            // Result computation is non-mutating.
            XCTAssertEqual(document.text, text)
        }
    }

    func testViewModelDocumentRefreshAndAttachUpdatesAfterEditReplaceUndo() throws {
        let document = NativeEditorDocument(
            path: "", text: "😀a中a", baseline: .currentText)
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = AppFindOptions(caseSensitive: true)
        model.replacement = "XY"
        model.attach(document: document)
        XCTAssertEqual(model.matches.map(\.range), [1..<2, 3..<4])
        XCTAssertEqual(model.highlightRanges, [1..<2, 3..<4])

        // Editing before the matches shifts their Character offsets
        // immediately via the document change observer.
        try document.replaceRange(0..<0, with: "🚀")
        XCTAssertEqual(model.matches.map(\.range), [2..<3, 4..<5])
        XCTAssertEqual(model.matches.map(\.matchedText), ["a", "a"])

        // Replace all on the document updates matches synchronously; undo
        // restores them without stale offsets.
        let replaced = try document.replaceAllMatches(
            "a", KestrelEditor.FindOptions(caseSensitive: true), "xy")
        XCTAssertEqual(replaced, 2)
        XCTAssertTrue(model.matches.isEmpty)
        let undone = try document.undo()
        _ = undone
        XCTAssertEqual(model.matches.map(\.range), [2..<3, 4..<5])
        XCTAssertEqual(model.matches.count, 2)
        model.detach()
    }

    func testDocumentFindCapSizeAndHighlightCap() throws {
        let text = String(repeating: "a ", count: 100_005)
        XCTAssertLessThan(text.utf8.count, FindReplaceViewModel.maximumFindBytes)
        let document = NativeEditorDocument(
            path: "", text: text, baseline: .currentText)
        let model = FindReplaceViewModel()
        model.query = "a"
        model.options = AppFindOptions(caseSensitive: true)
        model.refresh(document: document, caretCharIndex: 0)
        XCTAssertEqual(model.matches.count, FindReplaceEngine.maxMatches)
        XCTAssertEqual(model.highlightRanges.count, FindReplaceViewModel.maxHighlightRanges)
        XCTAssertNil(model.errorMessage)

        let huge = String(repeating: "a", count: FindReplaceViewModel.maximumFindBytes + 1)
        let hugeDoc = NativeEditorDocument(
            path: "", text: huge, baseline: .currentText)
        model.refresh(document: hugeDoc, caretCharIndex: 0)
        XCTAssertTrue(model.matches.isEmpty)
        XCTAssertEqual(model.errorMessage, FindReplaceViewModel.documentTooLargeMessage)
    }

    func testFindHighlightsRenderImmediatelyAfterDocumentEdit() throws {
        let document = NativeEditorDocument(
            path: "", text: "😀foo bar foo", baseline: .currentText)
        let view = MetalEditorView(document: document)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let model = FindReplaceViewModel()
        model.query = "foo"
        model.options = AppFindOptions(caseSensitive: true)
        model.attach(document: document)
        XCTAssertEqual(model.matches.map(\.range), [1..<4, 9..<12])
        view.findHighlightRanges = model.highlightRanges
        let theme = EditorFrameBuilder.Theme.kestrelNight
        let edge = Float(EditorGeometrySupport.defaultContentInsetLeft)
        let advance = Float(view.geometry.charAdvance)
        func selectionRects() -> [(x: Float, w: Float)] {
            view.makeDirectFrame(fullRedraw: true, damage: []).frame.primitives.compactMap {
                primitive -> (x: Float, w: Float)? in
                guard case .rect(let x, let y, let w, let h, let rgba) = primitive,
                      rgba == theme.selection, abs(y - 10) < 0.01, abs(h - Float(view.geometry.lineHeight)) < 0.5
                else { return nil }
                return (x, w)
            }.sorted { $0.x < $1.x }
        }
        let initialRects = selectionRects()
        XCTAssertEqual(initialRects.count, 2)
        // The emoji occupies 2 display columns: first match starts at column 2.
        XCTAssertEqual(initialRects[0].x, edge + 2 * advance, accuracy: 0.5)
        XCTAssertEqual(initialRects[0].w, 3 * advance, accuracy: 0.5)

        try document.replaceAllMatches(
            "foo", KestrelEditor.FindOptions(caseSensitive: true), "baz")
        XCTAssertTrue(model.matches.isEmpty)
        view.findHighlightRanges = model.highlightRanges
        XCTAssertTrue(selectionRects().isEmpty)

        try document.undo()
        XCTAssertEqual(model.matches.map(\.range), [1..<4, 9..<12])
        view.findHighlightRanges = model.highlightRanges
        XCTAssertEqual(selectionRects().count, 2)
        model.detach()
        XCTAssertFalse(model.isAttached)
        // Detached models stop tracking document changes.
        try document.replaceRange(0..<0, with: "x")
        XCTAssertEqual(model.matches.map(\.range), [1..<4, 9..<12])
    }

    func testViewModelDetachesOnDocumentSwitchAndCancelsPendingRefresh() throws {
        let first = NativeEditorDocument(
            path: "", text: "alpha alpha", baseline: .currentText)
        let second = NativeEditorDocument(
            path: "", text: "beta beta", baseline: .currentText)
        let model = FindReplaceViewModel()
        model.query = "alpha"
        model.options = AppFindOptions(caseSensitive: true)
        model.attach(document: first)
        XCTAssertEqual(model.matches.count, 2)
        model.scheduleRefresh(document: first, caretCharIndex: 0)
        model.detach()
        XCTAssertFalse(model.isAttached)
        // Re-attaching to another document refreshes against its live buffer.
        model.attach(document: second)
        model.query = "beta"
        model.refresh(document: second, caretCharIndex: 0)
        XCTAssertEqual(model.matches.count, 2)
        XCTAssertTrue(model.matches.allSatisfy { $0.matchedText == "beta" })
        model.detach()
    }
}
