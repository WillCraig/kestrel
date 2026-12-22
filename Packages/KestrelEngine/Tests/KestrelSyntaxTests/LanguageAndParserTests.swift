// Ports of language registry, grammar definition and parser tests.
// Origins: core/crates/syntax/src/lib.rs, languages/*.rs, parser.rs.
import XCTest
@testable import KestrelSyntax

final class LanguageAndParserTests: XCTestCase {
    private func rustParser() throws -> Parser {
        try LanguageRegistry.builtin().parser(.rust)
    }

    private func scopeOfJava(_ source: String, _ text: String, nth: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws -> Scope {
        let definition = LanguageRegistry.builtin().get(.java)!
        let parser = try definition.parser()
        let tree = try parser.parseStr(source)
        XCTAssertFalse(tree.hasError, "sexp: \(tree.toSexp())", file: file, line: line)
        let spans = try definition.highlighter().highlightAll(tree, Array(source.utf8))
        let bytes = Array(source.utf8)
        let needle = Array(text.utf8)
        var search = 0
        var at = 0
        for i in 0...nth {
            var found: Int?
            if !needle.isEmpty, bytes.count >= needle.count, search <= bytes.count - needle.count {
                for candidate in search...(bytes.count - needle.count)
                    where Array(bytes[candidate..<(candidate + needle.count)]) == needle
                {
                    found = candidate
                    break
                }
            }
            guard let position = found else {
                XCTFail("\(text) not found; spans: \(spans)", file: file, line: line)
                return .none
            }
            at = position
            if i < nth { search = at + 1 }
        }
        guard let span = spans.first(where: { $0.startByte <= at && at + needle.count <= $0.endByte }) else {
            XCTFail("no span covering \(text) at \(at); spans: \(spans)", file: file, line: line)
            return .none
        }
        return span.scope
    }

    private func scopeOf(_ source: String, _ needle: String) throws -> Scope? {
        let spans = try LanguageRegistry.builtin().highlighter(.rust).highlightAll(
            try LanguageRegistry.builtin().parser(.rust).parseStr(source),
            Array(source.utf8)
        )
        return scopeAt(source: source, spans: spans, needle: needle)
    }

    // origin: core/crates/syntax/src/lib.rs::detects_all_languages
    func test_detects_all_languages() {
        let cases: [(String, Language)] = [
            ("a.swift", .swift), ("a.blood", .blood), ("a.rs", .rust), ("a.cpp", .cpp),
            ("a.h", .c), ("a.py", .python), ("a.ts", .typeScript), ("a.TSX", .tsx),
            ("Day01.java", .java),
            ("src/main/java/aoc/day01/Day01.JAVA", .java),
        ]
        for (path, language) in cases {
            XCTAssertEqual(Language.fromPath(path), language, path)
        }
        XCTAssertNil(Language.fromPath("README"))
        XCTAssertEqual(Language.fromExtension("java"), .java)
        XCTAssertEqual(Language.java.name, "Java")
        XCTAssertEqual(Language.all.count, 9)
    }

    // origin: core/crates/syntax/src/lib.rs::ready_languages_match_builtin_registry
    func test_ready_languages_match_builtin_registry() {
        for language in Language.all {
            if language == .blood {
                XCTAssertEqual(language.grammarStatus, .awaitingUpstream, "\(language)")
            } else {
                XCTAssertEqual(language.grammarStatus, .ready, "\(language)")
            }
        }
        let registry = LanguageRegistry.builtin()
        for definition in registry.definitions {
            XCTAssertEqual(definition.language.grammarStatus, .ready)
        }
    }

    // origin: core/crates/syntax/src/languages/mod.rs::builtin_definitions_cover_ready_grammars
    func test_builtin_definitions_cover_ready_grammars() throws {
        for definition in LanguageDefinition.builtinDefinitions() {
            XCTAssertEqual(definition.language.grammarStatus, .ready, "\(definition.name) is registered but not Ready")
            _ = definition.treeSitterLanguage()
            let highlighter = try definition.highlighter()
            XCTAssertFalse(highlighter.captureNames.isEmpty, "\(definition.name) query defines no captures")
        }
        XCTAssertEqual(Language.rust.grammarStatus, .ready)
        XCTAssertEqual(Language.blood.grammarStatus, .awaitingUpstream)
        XCTAssertEqual(Language.swift.grammarStatus, .ready)
        XCTAssertEqual(Language.python.grammarStatus, .ready)
        XCTAssertEqual(Language.tsx.grammarStatus, .ready)
        XCTAssertEqual(Language.java.grammarStatus, .ready)
    }

    private func assertCaptures(
        _ language: Language,
        _ expected: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let definition = try XCTUnwrap(LanguageRegistry.builtin().get(language))
        XCTAssertEqual(definition.language, language)
        let highlighter = try definition.highlighter()
        for capture in expected {
            XCTAssertTrue(highlighter.captureNames.contains(capture), "missing capture @\(capture)", file: file, line: line)
        }
    }

    // origin: core/crates/syntax/src/languages/swift.rs::swift_query_compiles_against_grammar
    func test_swift_query_compiles_against_grammar() throws {
        try assertCaptures(.swift, [
            "comment", "keyword", "keyword.control", "function", "function.call", "type",
            "string", "string.escape", "number", "constant.builtin", "variable.parameter",
            "constant", "attribute", "module", "operator",
        ])
    }

    // origin: core/crates/syntax/src/languages/rust.rs::rust_query_compiles_against_grammar
    func test_rust_query_compiles_against_grammar() throws {
        try assertCaptures(.rust, [
            "comment", "keyword", "keyword.control", "function", "function.call", "type",
            "type.builtin", "string", "number", "macro", "attribute", "lifetime",
            "variable.parameter", "property", "constant", "constant.builtin", "operator", "module",
        ])
    }

    // origin: core/crates/syntax/src/languages/c.rs::c_query_compiles_against_grammar
    func test_c_query_compiles_against_grammar() throws {
        try assertCaptures(.c, [
            "comment", "keyword", "keyword.control", "function", "function.call", "type",
            "type.builtin", "string", "string.escape", "character", "number",
            "constant.builtin", "variable.parameter", "property", "constant", "macro", "operator",
        ])
    }

    // origin: core/crates/syntax/src/languages/cpp.rs::cpp_query_compiles_against_grammar
    func test_cpp_query_compiles_against_grammar() throws {
        try assertCaptures(.cpp, [
            "comment", "keyword", "keyword.control", "function", "function.call", "type",
            "type.builtin", "string", "string.escape", "character", "number",
            "constant.builtin", "variable.parameter", "property", "constant", "macro",
            "module", "operator",
        ])
    }

    // origin: core/crates/syntax/src/languages/python.rs::python_query_compiles_against_grammar
    func test_python_query_compiles_against_grammar() throws {
        try assertCaptures(.python, [
            "comment", "keyword", "keyword.control", "function", "function.call", "type",
            "string", "string.escape", "number", "constant.builtin", "variable.parameter",
            "property", "macro", "module", "operator",
        ])
    }

    // origin: core/crates/syntax/src/languages/typescript.rs::typescript_queries_compile_against_grammars
    func test_typescript_queries_compile_against_grammars() throws {
        for language in [Language.typeScript, .tsx] {
            try assertCaptures(language, [
                "comment", "keyword", "keyword.control", "function", "function.call", "type",
                "type.builtin", "string", "string.escape", "number", "constant.builtin",
                "variable.parameter", "property", "constant", "macro", "operator",
            ])
        }
    }

    // origin: core/crates/syntax/src/languages/java.rs::java_query_compiles_against_grammar
    func test_java_query_compiles_against_grammar() throws {
        try assertCaptures(.java, [
            "comment", "keyword", "keyword.control", "function", "function.call", "type",
            "type.builtin", "string", "number", "constant.builtin", "variable.parameter",
            "property", "constant", "attribute", "module", "operator",
        ])
    }

    // origin: core/crates/syntax/src/languages/java.rs::java_fold_query_compiles_and_folds
    func test_java_fold_query_compiles_and_folds() throws {
        let registry = LanguageRegistry.builtin()
        let folder = try registry.folder(.java)
        let parser = try LanguageRegistry.builtin().get(.java)!.parser()
        let source = "class Day01 {\n    int solve() {\n        return 1;\n    }\n}\n"
        let tree = try parser.parseStr(source)
        XCTAssertFalse(tree.hasError)
        let folds = folder.foldRanges(tree, Array(source.utf8))
        XCTAssertTrue(folds.contains { $0.endRow > $0.startRow && $0.endByte <= source.utf8.count }, "expected a multi-line fold: \(folds)")
    }

    // origin: core/crates/syntax/src/languages/java.rs::modern_java_constructs_highlight_with_intended_scopes
    func test_modern_java_constructs_highlight_with_intended_scopes() throws {
        let record = "record Point(int x) {\n    public Point { }\n}\n"
        XCTAssertEqual(try scopeOfJava(record, "record"), .keyword)
        XCTAssertEqual(try scopeOfJava(record, "Point"), .type)
        XCTAssertEqual(try scopeOfJava(record, "Point", nth: 1), .type)

        let `switch` = "class A { int f(Object o) { return switch (o) { case String s when s.isEmpty() -> 1; default -> 0; }; } }\n"
        XCTAssertEqual(try scopeOfJava(`switch`, "when"), .keywordControl)

        let lambda = "class A { void f() { Object g = (alpha, beta) -> alpha; } }\n"
        XCTAssertEqual(try scopeOfJava(lambda, "alpha"), .variableParameter)
        XCTAssertEqual(try scopeOfJava(lambda, "beta"), .variableParameter)

        let reference = "class A { void f() { Object r = String::valueOf; Object s = this::toString; } }\n"
        XCTAssertEqual(try scopeOfJava(reference, "valueOf"), .functionCall)
        XCTAssertEqual(try scopeOfJava(reference, "toString"), .functionCall)

        let ann = "@interface Ann { String value() default \"\"; }\n"
        XCTAssertEqual(try scopeOfJava(ann, "Ann"), .type)
        XCTAssertEqual(try scopeOfJava(ann, "value"), .function)

        let wildcard = "class A { Object f(List<? extends Number> xs) { return xs; } }\n"
        XCTAssertEqual(try scopeOfJava(wildcard, "?"), .operator)
    }

    // origin: core/crates/syntax/src/languages/java.rs::parses_java_source_without_error
    func test_parses_java_source_without_error() throws {
        let parser = try LanguageRegistry.builtin().get(.java)!.parser()
        let source = "package aoc.day01;\n\npublic class Day01 {\n    public static void main(String[] args) {\n        int day = 1;\n    }\n}\n"
        let tree = try parser.parseStr(source)
        XCTAssertEqual(tree.rootNode.kind, "program")
        XCTAssertFalse(tree.hasError, "sexp: \(tree.toSexp())")
    }

    // origin: core/crates/syntax/src/parser.rs::builtin_registry_has_ready_languages
    func test_builtin_registry_has_ready_languages() throws {
        let registry = LanguageRegistry.builtin()
        for language in [Language.rust, .swift, .c, .cpp, .python, .typeScript, .tsx, .java] {
            XCTAssertTrue(registry.isRegistered(language), "\(language)")
        }
        XCTAssertFalse(registry.isRegistered(.blood))
        XCTAssertEqual(registry.count, 8)
        let definition = try XCTUnwrap(registry.get(.rust))
        XCTAssertEqual(definition.language, .rust)
        XCTAssertEqual(definition.name, "Rust")
        XCTAssertEqual(registry.definitionForPath("src/main.rs")?.language, .rust)
        XCTAssertEqual(registry.definitionForPath("main.swift")?.language, .swift)
        XCTAssertEqual(registry.definitionForPath("app.tsx")?.language, .tsx)
        XCTAssertEqual(registry.definitionForPath("src/main/java/aoc/day01/Day01.java")?.language, .java)
        XCTAssertThrowsError(try registry.parser(.blood)) { error in
            XCTAssertEqual(error as? SyntaxError, .unknownLanguage(.blood))
        }
    }

    // origin: core/crates/syntax/src/parser.rs::empty_registry_and_reregistration_replaces
    func test_empty_registry_and_reregistration_replaces() {
        var registry = LanguageRegistry()
        XCTAssertTrue(registry.isEmpty)
        let definition = LanguageRegistry.builtin().get(.rust)!
        registry.register(definition)
        registry.register(definition)
        XCTAssertEqual(registry.count, 1, "re-registering replaces, not duplicates")
    }

    // origin: core/crates/syntax/src/parser.rs::parses_rust_source_file
    func test_parses_rust_source_file() throws {
        let parser = try rustParser()
        let tree = try parser.parseStr("fn main() { let x = 1; }")
        XCTAssertEqual(tree.rootNode.kind, "source_file")
        XCTAssertFalse(tree.hasError)
        XCTAssertEqual(tree.lenBytes, "fn main() { let x = 1; }".utf8.count)
    }

    // origin: core/crates/syntax/src/parser.rs::parses_arbitrary_bytes_without_panicking
    func test_parses_arbitrary_bytes_without_panicking() throws {
        let parser = try rustParser()
        let cases: [[UInt8]] = [
            [],
            [0x00, 0xff, 0xfe, 0x20, 0x6e, 0x6f, 0x74, 0x20, 0x75, 0x74, 0x66, 0x2d, 0x38, 0x20, 0x80, 0x81],
            Array("fn broken( {".utf8),
            Array("{{{{".utf8),
        ]
        for source in cases {
            let tree = try parser.parse(source)
            XCTAssertEqual(tree.lenBytes, source.count)
        }
        XCTAssertTrue(try parser.parse([0xff]).hasError)
    }

    // origin: core/crates/syntax/src/parser.rs::incremental_reparse_matches_fresh_parse
    func test_incremental_reparse_matches_fresh_parse() throws {
        let parser = try rustParser()
        let cases: [(String, Range<Int>, String)] = [
            ("fn main() { let x = 1; }", 19..<20, "2"),
            ("let x = 1;", 0..<0, "// note\n"),
            ("fn f() {}", 9..<9, "\nfn g() {}"),
            ("fn f() {\n    let a = 1;\n}", 17..<18, "42;\n    let b = 2"),
            ("fn a() {}\nfn b() {}\n", 10..<20, ""),
            ("let x = foo(\n    1,\n);", 4..<21, "y = bar(2)"),
        ]
        let highlighter = try LanguageRegistry.builtin().highlighter(.rust)
        for (oldSource, range, inserted) in cases {
            let tree = try parser.parseStr(oldSource)
            tree.editForReplacement(oldSource: Array(oldSource.utf8), range: range, inserted: Array(inserted.utf8))
            let oldBytes = Array(oldSource.utf8)
            let newBytes = Array(oldBytes[..<range.lowerBound]) + Array(inserted.utf8) + Array(oldBytes[range.upperBound...])
            let newSource = String(decoding: newBytes, as: UTF8.self)
            let incremental = try parser.parse(newBytes, oldTree: tree)
            let fresh = try parser.parseStr(newSource)
            XCTAssertEqual(incremental.toSexp(), fresh.toSexp(), "old=\(oldSource) range=\(range) inserted=\(inserted)")
            XCTAssertEqual(incremental.hasError, fresh.hasError)
            XCTAssertEqual(
                highlighter.highlightAll(incremental, newBytes),
                highlighter.highlightAll(fresh, newBytes),
                "highlight mismatch for \(newSource)"
            )
        }
    }

    // origin: core/crates/syntax/src/parser.rs::incremental_reparse_after_error_matches_fresh_parse
    func test_incremental_reparse_after_error_matches_fresh_parse() throws {
        let parser = try rustParser()
        let highlighter = try LanguageRegistry.builtin().highlighter(.rust)
        let cases: [(String, Range<Int>, String)] = [
            ("\"\"[0[\"f]] (", 10..<11, "\""),
            ("\"\"[0[\"f]]( ", 11..<11, "\""),
            ("\"\"[0[\"f]]()", 10..<10, "\""),
            ("a[0[\"f]] (", 9..<10, "\""),
            ("fn f() { let s = \"abc; }", 17..<17, "\""),
        ]
        for (oldSource, range, inserted) in cases {
            let tree = try parser.parseStr(oldSource)
            XCTAssertTrue(tree.hasError, "fixture must start broken: \(oldSource)")
            let oldBytes = Array(oldSource.utf8)
            tree.editForReplacement(oldSource: oldBytes, range: range, inserted: Array(inserted.utf8))
            let newBytes = Array(oldBytes[..<range.lowerBound]) + Array(inserted.utf8) + Array(oldBytes[range.upperBound...])
            let newSource = String(decoding: newBytes, as: UTF8.self)
            let incremental = try parser.parse(newBytes, oldTree: tree)
            let fresh = try parser.parseStr(newSource)
            XCTAssertEqual(incremental.toSexp(), fresh.toSexp(), "old=\(oldSource) range=\(range) inserted=\(inserted) new=\(newSource)")
            XCTAssertEqual(incremental.hasError, fresh.hasError)
            XCTAssertEqual(
                highlighter.highlightAll(incremental, newBytes),
                highlighter.highlightAll(fresh, newBytes),
                "highlight mismatch for \(newSource)"
            )
        }
    }

    // origin: core/crates/syntax/src/parser.rs::parse_cancellable_matches_plain_parse_and_honours_stop
    func test_parse_cancellable_matches_plain_parse_and_honours_stop() throws {
        let parser = try rustParser()
        let source = ")f#[]le xf1}(t= =1l)"
        let cancellable = try parser.parseCancellable(Array(source.utf8), oldTree: nil, shouldContinue: { true })
        let plain = try parser.parseStr(source)
        XCTAssertEqual(cancellable.toSexp(), plain.toSexp())

        let big = String(repeating: "fn f() { let x = compute(1, 2); }\n", count: 20_000)
        XCTAssertThrowsError(
            try parser.parseCancellable(Array(big.utf8), oldTree: nil, shouldContinue: { false })
        ) { error in
            XCTAssertEqual(error as? SyntaxError, .parseFailed)
        }
    }

    // origin: core/crates/syntax/src/parser.rs::edit_for_replacement_clamps_out_of_range_ranges
    func test_edit_for_replacement_clamps_out_of_range_ranges() throws {
        let parser = try rustParser()
        let source = "fn f() {}"
        let tree = try parser.parseStr(source)
        tree.editForReplacement(oldSource: Array(source.utf8), range: 999..<1000, inserted: Array("x".utf8))
        tree.editForReplacement(oldSource: Array(source.utf8), range: 5..<999, inserted: [])
        _ = tree.lenBytes
        _ = HighlightSpan(startByte: 0, endByte: 0, scope: .none)
    }

    // origin: core/crates/syntax/src/parser.rs::point_helpers_count_rows_and_columns
    func test_point_helpers_count_rows_and_columns() {
        let source = Array("ab\ncde\n".utf8)
        XCTAssertEqual(pointAt(source, 0), TSPoint(row: 0, column: 0))
        XCTAssertEqual(pointAt(source, 2), TSPoint(row: 0, column: 2))
        XCTAssertEqual(pointAt(source, 3), TSPoint(row: 1, column: 0))
        XCTAssertEqual(pointAt(source, 7), TSPoint(row: 2, column: 0))
        XCTAssertEqual(pointAt(source, 999), TSPoint(row: 2, column: 0))
        XCTAssertEqual(advancePoint(TSPoint(row: 1, column: 2), Array("xy".utf8)), TSPoint(row: 1, column: 4))
        XCTAssertEqual(advancePoint(TSPoint(row: 1, column: 2), Array("xy\nz".utf8)), TSPoint(row: 2, column: 1))
        XCTAssertEqual(advancePoint(TSPoint(row: 1, column: 2), Array("\n".utf8)), TSPoint(row: 2, column: 0))
    }
}
