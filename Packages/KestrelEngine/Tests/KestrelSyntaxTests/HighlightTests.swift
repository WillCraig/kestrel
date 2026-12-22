// Ports of highlight.rs tests and highlight_golden.rs.
import XCTest
@testable import KestrelSyntax

final class HighlightTests: XCTestCase {
    private func rustHighlighter() throws -> Highlighter {
        try LanguageRegistry.builtin().highlighter(.rust)
    }

    private func parse(_ source: String) throws -> (Parser, SyntaxTree) {
        let parser = try LanguageRegistry.builtin().parser(.rust)
        let tree = try parser.parseStr(source)
        return (parser, tree)
    }

    private func scopeAt(_ source: String, _ spans: [HighlightSpan], _ needle: String) -> Scope? {
        KestrelTests_scopeAt(source: source, spans: spans, needle: needle)
    }

    // origin: core/crates/syntax/src/highlight.rs::every_rust_capture_maps_to_a_scope
    func test_every_rust_capture_maps_to_a_scope() throws {
        let highlighter = try rustHighlighter()
        XCTAssertFalse(highlighter.captureNames.isEmpty)
        for name in highlighter.captureNames {
            XCTAssertNotNil(Scope.fromCaptureName(name), "capture @\(name) has no scope")
        }
    }

    // origin: core/crates/syntax/src/highlight.rs::scope_mapping_table_is_stable
    func test_scope_mapping_table_is_stable() {
        let table: [(Scope, String, String)] = [
            (.none, "none", "foreground"),
            (.comment, "comment", "comment"),
            (.string, "string", "yellow"),
            (.stringEscape, "string.escape", "orange"),
            (.number, "number", "purple"),
            (.character, "character", "yellow"),
            (.bool, "constant.builtin", "purple"),
            (.keyword, "keyword", "pink"),
            (.keywordControl, "keyword.control", "pink"),
            (.type, "type", "cyan"),
            (.typeBuiltin, "type.builtin", "cyan"),
            (.function, "function", "green"),
            (.functionCall, "function.call", "green"),
            (.variable, "variable", "foreground"),
            (.variableParameter, "variable.parameter", "orange"),
            (.property, "property", "cyan"),
            (.constant, "constant", "purple"),
            (.macro, "macro", "pink"),
            (.attribute, "attribute", "purple"),
            (.lifetime, "lifetime", "purple"),
            (.module, "module", "cyan"),
            (.operator, "operator", "foreground"),
            (.punctuation, "punctuation", "foreground"),
        ]
        XCTAssertEqual(Scope.all.count, table.count)
        for (scope, captureName, slot) in table {
            XCTAssertEqual(scope.captureName, captureName, "\(scope)")
            XCTAssertEqual(scope.paletteSlot, slot, "\(scope)")
            XCTAssertEqual(scope.description, captureName, "\(scope)")
            if !scope.isPlain {
                XCTAssertEqual(Scope.fromCaptureName(captureName), scope)
                XCTAssertEqual(Scope.fromCaptureName("@\(captureName)"), scope)
            }
        }
        XCTAssertEqual(Scope.fromCaptureName("keyword.function"), .keyword)
        XCTAssertEqual(Scope.fromCaptureName("@comment.doc"), .comment)
        XCTAssertEqual(Scope.fromCaptureName("string.special"), .string)
        XCTAssertNil(Scope.fromCaptureName("bogus"))
        XCTAssertNil(Scope.fromCaptureName(""))
    }

    // origin: core/crates/syntax/src/highlight.rs::highlights_rust_fixture
    func test_highlights_rust_fixture() throws {
        let source = rustFixture
        let (_, tree) = try parse(source)
        XCTAssertFalse(tree.hasError, "fixture must parse cleanly")
        let spans = try rustHighlighter().highlightAll(tree, Array(source.utf8))
        assertSpanInvariants(sourceLen: source.utf8.count, range: 0..<source.utf8.count, spans: spans)
        XCTAssertEqual(scopeAt(source, spans, "// greeting"), .comment)
        XCTAssertEqual(scopeAt(source, spans, "derive"), .attribute)
        XCTAssertEqual(scopeAt(source, spans, "pub"), .keyword)
        XCTAssertEqual(scopeAt(source, spans, "struct"), .keyword)
        XCTAssertEqual(scopeAt(source, spans, "Counter"), .type)
        XCTAssertEqual(scopeAt(source, spans, "value: i64"), .property)
        XCTAssertEqual(scopeAt(source, spans, "i64"), .typeBuiltin)
        XCTAssertEqual(scopeAt(source, spans, "const"), .keyword)
        XCTAssertEqual(scopeAt(source, spans, "LIMIT"), .constant)
        XCTAssertEqual(scopeAt(source, spans, "42"), .number)
        XCTAssertEqual(scopeAt(source, spans, "fn add"), .keyword)
        XCTAssertEqual(scopeAt(source, spans, "add("), .function)
        XCTAssertEqual(scopeAt(source, spans, "counter: &mut"), .variableParameter)
        XCTAssertEqual(scopeAt(source, spans, "delta: i64"), .variableParameter)
        XCTAssertEqual(scopeAt(source, spans, "counter.value +="), .variable)
        XCTAssertEqual(scopeAt(source, spans, "value +="), .property)
        XCTAssertEqual(scopeAt(source, spans, "+="), .operator)
        XCTAssertEqual(scopeAt(source, spans, "let label"), .keyword)
        XCTAssertEqual(scopeAt(source, spans, "format!"), .macro)
        XCTAssertEqual(scopeAt(source, spans, "\"value={}\""), .string)
        XCTAssertEqual(scopeAt(source, spans, "7);"), .number)
        XCTAssertEqual(scopeAt(source, spans, "if counter"), .keywordControl)
        XCTAssertEqual(scopeAt(source, spans, "return counter"), .keywordControl)
        XCTAssertEqual(scopeAt(source, spans, "true"), .bool)
        XCTAssertNil(scopeAt(source, spans, "HashMap"), "no HashMap in fixture")
    }

    // origin: core/crates/syntax/src/highlight.rs::highlight_snapshot_rust_fixture
    func test_highlight_snapshot_rust_fixture() throws {
        let span = HighlightSpan.init(startByte:endByte:scope:)
        let expected: [HighlightSpan] = [
            span(0, 11, .comment),
            span(14, 20, .attribute),
            span(21, 26, .variable),
            span(29, 32, .keyword),
            span(33, 39, .keyword),
            span(40, 47, .type),
            span(54, 59, .property),
            span(61, 64, .typeBuiltin),
            span(68, 73, .keyword),
            span(74, 79, .constant),
            span(81, 84, .typeBuiltin),
            span(85, 86, .operator),
            span(87, 89, .number),
            span(91, 93, .keyword),
            span(94, 97, .function),
            span(98, 105, .variableParameter),
            span(107, 108, .operator),
            span(108, 111, .keyword),
            span(112, 119, .type),
            span(121, 126, .variableParameter),
            span(128, 131, .typeBuiltin),
            span(133, 135, .operator),
            span(136, 139, .typeBuiltin),
            span(146, 153, .variable),
            span(154, 159, .property),
            span(160, 162, .operator),
            span(163, 168, .variable),
            span(174, 177, .keyword),
            span(178, 183, .variable),
            span(184, 185, .operator),
            span(186, 192, .macro),
            span(192, 193, .operator),
            span(194, 204, .string),
            span(206, 207, .number),
            span(214, 216, .keywordControl),
            span(217, 224, .variable),
            span(225, 230, .property),
            span(231, 232, .operator),
            span(233, 238, .variable),
            span(249, 255, .keywordControl),
            span(256, 263, .variable),
            span(264, 269, .property),
            span(281, 285, .bool),
        ]
        let (_, tree) = try parse(rustFixture)
        let spans = try rustHighlighter().highlightAll(tree, Array(rustFixture.utf8))
        XCTAssertEqual(spans, expected)
    }

    // origin: core/crates/syntax/src/highlight.rs::lifetimes_macros_and_calls_highlight
    func test_lifetimes_macros_and_calls_highlight() throws {
        let source = "fn longest<'a>(x: &'a str) -> &'a str { x }\nfn main() { let v = vec![1, 2]; let _ = compute(3); }"
        let (_, tree) = try parse(source)
        XCTAssertFalse(tree.hasError)
        let spans = try rustHighlighter().highlightAll(tree, Array(source.utf8))
        XCTAssertEqual(scopeAt(source, spans, "'a"), .lifetime)
        XCTAssertEqual(scopeAt(source, spans, "vec!"), .macro)
        XCTAssertEqual(scopeAt(source, spans, "compute("), .functionCall)
        XCTAssertEqual(scopeAt(source, spans, "longest"), .function)
    }

    // origin: core/crates/syntax/src/highlight.rs::escape_sequences_win_inside_strings
    func test_escape_sequences_win_inside_strings() throws {
        let source = #"let s = "a\nb"; let c = '\t';"#
        let (_, tree) = try parse(source)
        let spans = try rustHighlighter().highlightAll(tree, Array(source.utf8))
        let backslash = source.range(of: #"\n"#)!.lowerBound.utf8Offset(in: source)
        let escape = spans.first { $0.containsByte(backslash) }!
        XCTAssertEqual(escape.scope, .stringEscape)
        XCTAssertEqual(escape.text(Array(source.utf8)), Array(#"\n"#.utf8))
        let quote = spans.first { $0.containsByte(0) }!
        XCTAssertEqual(quote.scope, .keyword, "let at 0")
        let stringStart = source.firstIndex(of: "\"")!.utf8Offset(in: source)
        let stringSpan = spans.first { $0.containsByte(stringStart) }!
        XCTAssertEqual(stringSpan.scope, .string)
    }

    // origin: core/crates/syntax/src/highlight.rs::viewport_range_clips_and_excludes_outside_spans
    func test_viewport_range_clips_and_excludes_outside_spans() throws {
        let highlighter = try rustHighlighter()
        let source = rustFixture
        let bytes = Array(source.utf8)
        let (_, tree) = try parse(source)
        let firstLineEnd = bytes.firstIndex(of: 0x0A)! + 1
        let spans = highlighter.highlight(tree, bytes, 0..<firstLineEnd)
        XCTAssertEqual(spans, [HighlightSpan(startByte: 0, endByte: firstLineEnd - 1, scope: .comment)])

        let limitAt = source.range(of: "LIMIT")!.lowerBound.utf8Offset(in: source)
        let clipped = highlighter.highlight(tree, bytes, (limitAt + 2)..<(limitAt + 4))
        XCTAssertEqual(clipped, [HighlightSpan(startByte: limitAt + 2, endByte: limitAt + 4, scope: .constant)])

        let full = highlighter.highlightAll(tree, bytes)
        XCTAssertEqual(highlighter.highlight(tree, bytes, 0..<Int.max), full)
        XCTAssertTrue(highlighter.highlight(tree, bytes, 5..<5).isEmpty)
        XCTAssertTrue(highlighter.highlight(tree, bytes, (bytes.count + 5)..<(bytes.count + 10)).isEmpty)
        assertSpanInvariants(sourceLen: bytes.count, range: 0..<bytes.count, spans: full)
    }

    // origin: core/crates/syntax/src/highlight.rs::unknown_captures_are_dropped
    func test_unknown_captures_are_dropped() throws {
        let definition = LanguageRegistry.builtin().get(.rust)!
        let highlighter = try Highlighter.fromQuery(
            language: definition.treeSitterLanguage(),
            source: "(line_comment) @bogus.name"
        )
        let source = "// hello\n"
        let (_, tree) = try parse(source)
        XCTAssertTrue(highlighter.highlightAll(tree, Array(source.utf8)).isEmpty)
    }

    // origin: core/crates/syntax/src/highlight.rs::invalid_query_reports_position_and_kind
    func test_invalid_query_reports_position_and_kind() throws {
        let definition = LanguageRegistry.builtin().get(.rust)!
        do {
            _ = try Highlighter.fromQuery(
                language: definition.treeSitterLanguage(),
                source: "(no_such_node_kind) @comment"
            )
            XCTFail("expected HighlightQuery error")
        } catch let SyntaxError.highlightQuery(row, _, kind) {
            XCTAssertEqual(row, 0)
            XCTAssertTrue(kind.contains("NodeType"), "kind=\(kind)")
        } catch {
            XCTFail("expected HighlightQuery, got \(error)")
        }
    }

    // origin: core/crates/syntax/src/highlight.rs::highlight_never_panics_on_garbage
    func test_highlight_never_panics_on_garbage() throws {
        let highlighter = try rustHighlighter()
        let parser = try LanguageRegistry.builtin().parser(.rust)
        let sources: [[UInt8]] = [[], [0xff, 0x00, 0x67, 0x61, 0x72, 0x62, 0x61, 0x67, 0x65, 0x80], Array("fn (".utf8)]
        for source in sources {
            let tree = try parser.parse(source)
            let spans = highlighter.highlightAll(tree, source)
            assertSpanInvariants(sourceLen: source.count, range: 0..<source.count, spans: spans)
            let clipped = highlighter.highlight(tree, source, 1..<Int.max)
            assertSpanInvariants(sourceLen: source.count, range: 1..<Int.max, spans: clipped)
        }
    }
}

private func KestrelTests_scopeAt(source: String, spans: [HighlightSpan], needle: String) -> Scope? {
    scopeAt(source: source, spans: spans, needle: needle)
}

final class HighlightGoldenTests: XCTestCase {
    private func render(_ source: String, _ spans: [HighlightSpan]) -> String {
        let bytes = Array(source.utf8)
        var out = ""
        for span in spans {
            let text = String(decoding: bytes[span.startByte..<span.endByte], as: UTF8.self)
            out += "\(span.startByte) \(span.endByte) \(scopeDebugName(span.scope)) \(rustDebugString(text))\n"
        }
        return out
    }

    private func highlightFixture(_ language: Language, _ source: String) throws -> [HighlightSpan] {
        let registry = LanguageRegistry.builtin()
        if language == .blood {
            return registry.fallbackHighlight(language, Array(source.utf8))!
        }
        let definition = try XCTUnwrap(registry.get(language))
        let parser = try definition.parser()
        let tree = try parser.parseStr(source)
        XCTAssertFalse(tree.hasError, "fixture for \(language) must parse cleanly; sexp: \(tree.toSexp())")
        return try definition.highlighter().highlightAll(tree, Array(source.utf8))
    }

    // origin: core/crates/syntax/tests/highlight_golden.rs::golden_highlights_match
    func test_golden_highlights_match() throws {
        let cases: [(String, Language)] = [
            ("rust", .rust), ("swift", .swift), ("c", .c), ("cpp", .cpp),
            ("python", .python), ("typescript", .typeScript), ("tsx", .tsx),
            ("java", .java), ("blood", .blood),
        ]
        for (name, language) in cases {
            let source = Fixtures.text(name)
            let spans = try highlightFixture(language, source)
            assertSpanInvariants(sourceLen: source.utf8.count, range: 0..<source.utf8.count, spans: spans)
            let rendered = render(source, spans)
            XCTAssertFalse(rendered.isEmpty, "\(name): no spans highlighted at all")
            XCTAssertEqual(rendered, Fixtures.expected(name), "\(name): highlight drift")
        }
    }
}
