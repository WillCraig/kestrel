// Ports of outline.rs, edit_config.rs and languages/blood.rs tests.
import XCTest
@testable import KestrelSyntax

final class OutlineTests: XCTestCase {
    private let aocSource = "package aoc.day01;\n\npublic sealed class Day01 permits Day01A {\n    public record Point(int x, int y) {\n        public Point {\n            if (x < 0) { throw new IllegalArgumentException(); }\n        }\n        public Point add(Point o) { return new Point(x + o.x, y + o.y); }\n    }\n\n    public enum Mode { FAST, SLOW }\n\n    @interface Tag { String value(); }\n\n    interface Solver { int solve(String input); }\n\n    Day01() {}\n\n    public int solve(String input) { return input.length(); }\n}\n\nfinal class Day01A extends Day01 {}\n"

    private func javaSymbols(_ source: String) throws -> [OutlineSymbol] {
        let registry = LanguageRegistry.builtin()
        let outliner = try registry.outliner(.java)
        let parser = try registry.parser(.java)
        let tree = try parser.parseStr(source)
        XCTAssertFalse(tree.hasError, "snippet must parse cleanly:\n\(source)\n\(tree.toSexp())")
        return outliner.symbols(tree, Array(source.utf8))
    }

    // origin: core/crates/syntax/src/outline.rs::shipped_java_query_compiles_and_declares_captures
    func test_shipped_java_query_compiles_and_declares_captures() throws {
        let registry = LanguageRegistry.builtin()
        let outliner = try registry.outliner(.java)
        XCTAssertTrue(outliner.captureNames.contains("range"))
        for kind in OutlineKind.all {
            let expected = "name.\(kind.captureSuffix)"
            XCTAssertTrue(outliner.captureNames.contains(expected), "missing @\(expected)")
        }
        XCTAssertNotNil(outlineQueryFor(.java))
        XCTAssertNil(outlineQueryFor(.rust))
        XCTAssertThrowsError(try registry.outliner(.rust)) { error in
            XCTAssertEqual(error as? SyntaxError, .noOutlineQuery(.rust))
        }
        XCTAssertThrowsError(try registry.outliner(.blood)) { error in
            XCTAssertEqual(error as? SyntaxError, .unknownLanguage(.blood))
        }
    }

    // origin: core/crates/syntax/src/outline.rs::aoc_snippet_outlines_types_methods_and_constructors
    func test_aoc_snippet_outlines_types_methods_and_constructors() throws {
        let symbols = try javaSymbols(aocSource)
        let got = symbols.map { ($0.name, $0.kind) }
        let expected: [(String, OutlineKind)] = [
            ("Day01", .class), ("Point", .record), ("Point", .constructor),
            ("add", .method), ("Mode", .enum), ("Tag", .annotation),
            ("value", .method), ("Solver", .interface), ("solve", .method),
            ("Day01", .constructor), ("solve", .method), ("Day01A", .class),
        ]
        XCTAssertEqual(got.map { $0.0 }, expected.map { $0.0 })
        XCTAssertEqual(got.map { $0.1 }, expected.map { $0.1 })
        var previous: (Int, Int)?
        let bytes = Array(aocSource.utf8)
        for symbol in symbols {
            XCTAssertEqual(symbol.nameIn(bytes), Array(symbol.name.utf8), "\(symbol)")
            XCTAssertLessThanOrEqual(symbol.startByte, symbol.nameStartByte)
            XCTAssertLessThanOrEqual(symbol.nameEndByte, symbol.endByte)
            XCTAssertLessThanOrEqual(symbol.endByte, aocSource.utf8.count)
            XCTAssertTrue(symbol.containsByte(symbol.nameStartByte))
            if let p = previous {
                XCTAssertTrue(symbol.nameStartByte > p.0 || (symbol.nameStartByte == p.0 && symbol.startByte > p.1), "sorted")
            }
            previous = (symbol.nameStartByte, symbol.startByte)
        }
    }

    // origin: core/crates/syntax/src/outline.rs::invalid_query_and_missing_range_capture_error
    func test_invalid_query_and_missing_range_capture_error() throws {
        let definition = LanguageRegistry.builtin().get(.java)!
        XCTAssertThrowsError(try Outliner.fromQuery(language: definition.treeSitterLanguage(), source: "(no_such_node) @range")) { error in
            guard case .outlineQuery(let row, _, _) = error as? SyntaxError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(row, 0)
        }
        XCTAssertThrowsError(try Outliner.fromQuery(language: definition.treeSitterLanguage(), source: "(block) @name.class")) { error in
            guard case .outlineQuery = error as? SyntaxError else {
                return XCTFail("missing @range must error: \(error)")
            }
        }
    }

    // origin: core/crates/syntax/src/outline.rs::symbols_never_panic_on_garbage
    func test_symbols_never_panic_on_garbage() throws {
        let registry = LanguageRegistry.builtin()
        let outliner = try registry.outliner(.java)
        let parser = try registry.parser(.java)
        let sources: [[UInt8]] = [[], [0xff, 0xfe, 0x20, 0x63, 0x6c, 0x61, 0x73, 0x73, 0x20, 0x7b], Array("class Broken(\n".utf8)]
        for source in sources {
            let tree = try parser.parse(source)
            let symbols = outliner.symbols(tree, source)
            for symbol in symbols {
                XCTAssertLessThanOrEqual(symbol.endByte, source.count)
                XCTAssertLessThanOrEqual(symbol.nameEndByte, symbol.endByte)
            }
        }
    }
}

final class EditConfigTests: XCTestCase {
    // origin: core/crates/syntax/src/edit_config.rs::java_config_is_c_style_four_space
    func test_java_config_is_c_style_four_space() {
        let java = editConfigForLanguage(.java)
        XCTAssertEqual(java.lineComment, "//")
        XCTAssertEqual(java.blockComment?.0, "/*")
        XCTAssertEqual(java.blockComment?.1, "*/")
        XCTAssertEqual(java.commentString, "// %s")
        XCTAssertEqual(java.indentUnit, "    ")
        for (open, close) in [("{", "}"), ("(", ")"), ("[", "]"), ("\"", "\""), ("'", "'")] {
            XCTAssertEqual(java.autoCloseFor(Character(open)), Character(close), "\(open)")
        }
        XCTAssertNil(java.autoCloseFor("<"))
        XCTAssertNil(java.autoCloseFor("x"))
    }

    // origin: core/crates/syntax/src/edit_config.rs::every_language_has_coherent_config
    func test_every_language_has_coherent_config() {
        for language in Language.all {
            let config = editConfigForLanguage(language)
            XCTAssertFalse(config.lineComment.isEmpty, "\(language)")
            XCTAssertTrue(config.commentString.hasSuffix(" %s"), "\(language) commentstring")
            XCTAssertEqual(config.indentUnit, defaultIndentUnit(language), "\(language) indent unit drifted")
            for (open, close) in [("(", ")"), ("[", "]"), ("{", "}")] {
                XCTAssertEqual(config.autoCloseFor(Character(open)), Character(close), "\(language) \(open)")
            }
        }
        let python = editConfigForLanguage(.python)
        XCTAssertEqual(python.lineComment, "#")
        XCTAssertNil(python.blockComment)
        XCTAssertEqual(python.commentString, "# %s")
        let rust = editConfigForLanguage(.rust)
        XCTAssertNil(rust.autoCloseFor("'"))
        XCTAssertEqual(rust.autoCloseFor("\""), "\"")
    }

    // origin: core/crates/syntax/src/edit_config.rs::gradle_dsl_paths_resolve_without_a_grammar
    func test_gradle_dsl_paths_resolve_without_a_grammar() {
        let groovy = editConfigForPath("build.gradle")!
        XCTAssertEqual(groovy.lineComment, "//")
        XCTAssertEqual(groovy.commentString, "// %s")
        XCTAssertEqual(groovy.indentUnit, "    ")
        XCTAssertEqual(groovy.autoCloseFor("{"), "}")
        XCTAssertEqual(editConfigForPath("settings.gradle"), groovy)
        XCTAssertEqual(editConfigForPath("sub/build.GRADLE"), groovy)

        let kotlin = editConfigForPath("build.gradle.kts")!
        XCTAssertEqual(kotlin.lineComment, "//")
        XCTAssertEqual(kotlin.blockComment?.0, "/*")
        XCTAssertEqual(kotlin.blockComment?.1, "*/")
        XCTAssertEqual(kotlin.indentUnit, "    ")
        XCTAssertEqual(editConfigForPath("settings.gradle.kts"), kotlin)
        XCTAssertEqual(editConfigForPath("script.kts"), kotlin)
    }

    // origin: core/crates/syntax/src/edit_config.rs::java_paths_and_unknown_paths
    func test_java_paths_and_unknown_paths() {
        let java = editConfigForLanguage(.java)
        XCTAssertEqual(editConfigForPath("src/main/java/aoc/day01/Day01.java"), java)
        XCTAssertEqual(editConfigForPath("Day01.JAVA"), java)
        let extensions: [(Language, String)] = [
            (.swift, "swift"), (.blood, "blood"), (.rust, "rs"), (.cpp, "cpp"),
            (.c, "c"), (.python, "py"), (.typeScript, "ts"), (.tsx, "tsx"), (.java, "java"),
        ]
        for (language, ext) in extensions {
            XCTAssertEqual(editConfigForPath("main.\(ext)"), editConfigForLanguage(language), ext)
        }
        XCTAssertNil(editConfigForPath("README.md"))
        XCTAssertNil(editConfigForPath("Makefile"))
        XCTAssertNil(editConfigForPath("gradlew"))
    }

    // origin: core/crates/syntax/src/edit_config.rs::aoc_gradle_files_get_their_gcc_tokens
    func test_aoc_gradle_files_get_their_gcc_tokens() {
        for path in [
            "src/main/java/aoc/Day01.java", "build.gradle", "build.gradle.kts", "settings.gradle.kts",
        ] {
            let config = editConfigForPath(path)!
            XCTAssertEqual(config.commentString, "// %s", path)
            XCTAssertEqual(config.indentUnit, "    ", path)
        }
    }
}

final class BloodTests: XCTestCase {
    private func spans(_ source: [UInt8]) -> [HighlightSpan] {
        Blood.highlight(source)
    }

    private func scopeOf(_ source: [UInt8], _ needle: [UInt8]) -> Scope? {
        var at: Int?
        if needle.isEmpty {
            at = 0
        } else if source.count >= needle.count {
            for i in 0...(source.count - needle.count) where Array(source[i..<(i + needle.count)]) == needle {
                at = i
                break
            }
        }
        guard let at else {
            XCTFail("\(String(decoding: needle, as: UTF8.self)) not in source")
            return nil
        }
        return spans(source).first { $0.containsByte(at) }?.scope
    }

    private func assertInvariants(_ source: [UInt8], file: StaticString = #filePath, line: UInt = #line) {
        let result = spans(source)
        var previousEnd = 0
        for span in result {
            XCTAssertGreaterThanOrEqual(span.startByte, previousEnd, "overlap/unsorted: \(result)", file: file, line: line)
            XCTAssertLessThan(span.startByte, span.endByte, "empty: \(span)", file: file, line: line)
            XCTAssertLessThanOrEqual(span.endByte, source.count, "escapes: \(span)", file: file, line: line)
            previousEnd = span.endByte
        }
        if let text = String(bytes: source, encoding: .utf8) {
            var boundaries = Set<Int>()
            var offset = 0
            for scalar in text.unicodeScalars {
                boundaries.insert(offset)
                offset += String(scalar).utf8.count
            }
            boundaries.insert(offset)
            for span in result {
                XCTAssertTrue(boundaries.contains(span.startByte), "start not on char boundary: \(span)", file: file, line: line)
                XCTAssertTrue(boundaries.contains(span.endByte), "end not on char boundary: \(span)", file: file, line: line)
            }
        }
    }

    // origin: core/crates/syntax/src/languages/blood.rs::highlights_keywords_literals_and_names
    func test_highlights_keywords_literals_and_names() {
        let source = Array("fn main() { let mut total: i64 = 42; total += 1; } // done\n".utf8)
        XCTAssertEqual(scopeOf(source, Array("fn".utf8)), .keyword)
        XCTAssertEqual(scopeOf(source, Array("main".utf8)), .function)
        XCTAssertEqual(scopeOf(source, Array("let".utf8)), .keyword)
        XCTAssertEqual(scopeOf(source, Array("mut".utf8)), .keyword)
        XCTAssertEqual(scopeOf(source, Array("42".utf8)), .number)
        XCTAssertEqual(scopeOf(source, Array("+=".utf8)), .operator)
        XCTAssertEqual(scopeOf(source, Array("done".utf8)), .comment)
        XCTAssertEqual(scopeOf(source, Array("total".utf8)), .variable)
        assertInvariants(source)
    }

    // origin: core/crates/syntax/src/languages/blood.rs::types_calls_properties_and_attributes
    func test_types_calls_properties_and_attributes() {
        let source = Array("struct Counter { value: i64 }\nlet c = Counter { value: 0 };\nc.value += compute(1);\nstd.text.push_byte(65);\n@derive(Debug)\n".utf8)
        XCTAssertEqual(scopeOf(source, Array("struct".utf8)), .keyword)
        XCTAssertEqual(scopeOf(source, Array("Counter".utf8)), .type)
        XCTAssertEqual(scopeOf(source, Array("compute".utf8)), .functionCall)
        XCTAssertEqual(scopeOf(source, Array("push_byte".utf8)), .functionCall)
        XCTAssertEqual(scopeOf(source, Array("derive".utf8)), .attribute)
        let dotValue = source.count >= 6
            ? (0...(source.count - 6)).first { Array(source[$0..<($0 + 6)]) == Array(".value".utf8) }.map { $0 + 1 }
            : nil
        let spansResult = spans(source)
        XCTAssertEqual(spansResult.first { $0.containsByte(dotValue!) }?.scope, .property)
        assertInvariants(source)
    }

    // origin: core/crates/syntax/src/languages/blood.rs::strings_split_escapes_and_chars
    func test_strings_split_escapes_and_chars() {
        let source = Array("let s = \"a\\nb\"; let c = 'x'; let t = '\\t';\n".utf8)
        let result = spans(source)
        let esc = result.first { $0.scope == .stringEscape }
        XCTAssertNotNil(esc)
        XCTAssertEqual(esc?.text(source), Array("\\n".utf8))
        XCTAssertEqual(scopeOf(source, Array("'x'".utf8)), .character)
        XCTAssertEqual(scopeOf(source, Array("'\\t'".utf8)), .character)
        assertInvariants(source)
    }

    // origin: core/crates/syntax/src/languages/blood.rs::unterminated_and_garbage_never_panic
    func test_unterminated_and_garbage_never_panic() {
        let sources: [[UInt8]] = [
            [],
            Array("\"unterminated".utf8),
            Array("/* unterminated comment".utf8),
            Array("'a".utf8),
            [0xff, 0xfe, 0x80, 0x20, 0x67, 0x61, 0x72, 0x62, 0x61, 0x67, 0x65, 0x20, 0x00],
            Array("fn ((( let = ;;;".utf8),
            Array("let café = \"héllo\"; let π = 3.14;\n".utf8),
        ]
        for source in sources {
            assertInvariants(source)
        }
        let source = Array("fn f<'a>(x: &'a str) {}".utf8)
        XCTAssertFalse(spans(source).contains { $0.scope == .character }, "'a must not become a char literal")
        assertInvariants(Array("let café = \"héllo\";".utf8))
    }

    // origin: core/crates/syntax/src/languages/blood.rs::numbers_cover_bases_fractions_exponents_suffixes
    func test_numbers_cover_bases_fractions_exponents_suffixes() {
        let source = Array("let a = 0xFF; let b = 0b1010; let c = 1_000; let d = 1.5e-3f32; let e = 42i64;\n".utf8)
        let result = spans(source)
        for needle in ["0xFF", "0b1010", "1_000", "1.5e-3f32", "42i64"] {
            let needleBytes = Array(needle.utf8)
            let at = (0...(source.count - needleBytes.count)).first {
                Array(source[$0..<($0 + needleBytes.count)]) == needleBytes
            }!
            XCTAssertEqual(result.first { $0.containsByte(at) }?.scope, .number, needle)
        }
        assertInvariants(source)
    }

    // origin: core/crates/syntax/src/languages/blood.rs::registry_fallback_only_covers_blood
    func test_registry_fallback_only_covers_blood() {
        let registry = LanguageRegistry.builtin()
        XCTAssertNotNil(registry.fallbackHighlight(.blood, Array("fn main() {}".utf8)))
        XCTAssertNil(registry.fallbackHighlight(.rust, Array("fn main() {}".utf8)))
        XCTAssertNil(registry.fallbackHighlight(.swift, Array("func main() {}".utf8)))
        XCTAssertFalse(registry.isRegistered(.blood))
    }
}
