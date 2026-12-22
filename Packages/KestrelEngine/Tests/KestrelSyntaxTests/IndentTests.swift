// Ports of indent.rs tests.
import XCTest
@testable import KestrelSyntax

final class IndentTests: XCTestCase {
    private func suggest(_ source: String, _ offset: Int, _ language: Language) -> String {
        suggestIndent(source: source, byteOffset: offset, language: language, options: .forLanguage(language))
    }

    private func atEnd(_ source: String, _ language: Language) -> String {
        suggest(source, source.utf8.count, language)
    }

    private func findOffset(_ source: String, _ needle: String, plus: Int = 0) -> Int {
        source.range(of: needle)!.lowerBound.utf8Offset(in: source) + plus
    }

    // origin: core/crates/syntax/src/indent.rs::rust_after_opener_indents_and_after_statement_keeps
    func test_rust_after_opener_indents_and_after_statement_keeps() {
        XCTAssertEqual(atEnd("fn main() {", .rust), "    ")
        XCTAssertEqual(atEnd("fn main() {\n    let x = 1;", .rust), "    ")
        XCTAssertEqual(atEnd("fn main() {\n    if x {\n        y();", .rust), "        ")
        XCTAssertEqual(atEnd("fn main() {\n    if x {", .rust), "        ")
        XCTAssertEqual(atEnd("", .rust), "")
        XCTAssertEqual(atEnd("let x = 1;", .rust), "")
    }

    // origin: core/crates/syntax/src/indent.rs::rust_before_closer_dedents
    func test_rust_before_closer_dedents() {
        let source = "fn main() {}"
        let at = findOffset(source, "{", plus: 1)
        XCTAssertEqual(suggest(source, at, .rust), "")
        let source1 = "fn main() {\n}"
        let at1 = findOffset(source1, "}")
        XCTAssertEqual(suggest(source1, at1, .rust), "")
        let source2 = "fn main() {\n    if x {\n    }"
        let at2 = findOffset(source2, "if x {", plus: 6)
        XCTAssertEqual(suggest(source2, at2, .rust), "        ")
        _ = atEnd(source2, .rust)
    }

    // origin: core/crates/syntax/src/indent.rs::brackets_of_all_kinds_open_a_level
    func test_brackets_of_all_kinds_open_a_level() {
        XCTAssertEqual(atEnd("let xs = vec![", .rust), "    ")
        XCTAssertEqual(atEnd("foo(", .rust), "    ")
        XCTAssertEqual(atEnd("fn f() {\n    let xs = vec![\n        1,\n", .rust), "        ")
    }

    // origin: core/crates/syntax/src/indent.rs::trailing_comments_do_not_hide_openers
    func test_trailing_comments_do_not_hide_openers() {
        XCTAssertEqual(atEnd("fn main() { // start", .rust), "    ")
        XCTAssertEqual(atEnd("def f(): # go", .python), "    ")
    }

    // origin: core/crates/syntax/src/indent.rs::braces_inside_strings_do_not_open
    func test_braces_inside_strings_do_not_open() {
        XCTAssertEqual(atEnd("let s = \"{\";", .rust), "")
        XCTAssertEqual(atEnd("let s = \"(\";\nlet y = 1;", .rust), "")
    }

    // origin: core/crates/syntax/src/indent.rs::python_colon_opens_and_dedent_words_dedent
    func test_python_colon_opens_and_dedent_words_dedent() {
        XCTAssertEqual(atEnd("def f():", .python), "    ")
        XCTAssertEqual(atEnd("def f():\n    if x:", .python), "        ")
        XCTAssertEqual(atEnd("def f():\n    pass", .python), "    ")
        XCTAssertEqual(atEnd("if x:\n    y()\nelif z:", .python), "    ")
    }

    // origin: core/crates/syntax/src/indent.rs::python_slice_colon_is_not_a_block_opener
    func test_python_slice_colon_is_not_a_block_opener() {
        XCTAssertEqual(atEnd("x = xs[1:", .python), "")
        XCTAssertEqual(atEnd("def f():\n    x = xs[1:", .python), "    ")
    }

    // origin: core/crates/syntax/src/indent.rs::python_backslash_continuation_indents
    func test_python_backslash_continuation_indents() {
        XCTAssertEqual(atEnd("x = 1 + \\\n", .python), "    ")
        XCTAssertEqual(atEnd("def f():\n    x = 1 + \\", .python), "        ")
    }

    // origin: core/crates/syntax/src/indent.rs::typescript_two_space_default_and_braces
    func test_typescript_two_space_default_and_braces() {
        let opts = IndentOptions.forLanguage(.typeScript)
        XCTAssertEqual(
            suggestIndent(source: "function f() {", byteOffset: 14, language: .typeScript, options: opts),
            "  "
        )
        XCTAssertEqual(
            suggestIndent(source: "function f() {\n  if (x) {", byteOffset: 26, language: .typeScript, options: opts),
            "    "
        )
    }

    // origin: core/crates/syntax/src/indent.rs::java_aoc_snippet_indents_and_outdents
    func test_java_aoc_snippet_indents_and_outdents() {
        let source = "class Day01 {\n    int solve(String input) {\n        var total = 0;\n        switch (total) {\n            case 1 -> total = 2;\n            default -> {\n            }\n        }\n        return total;\n    }\n}"
        let javaOpts = IndentOptions.forLanguage(.java)
        let at = findOffset(source, "int solve(String input) {", plus: 25)
        XCTAssertEqual(suggest(source, at, .java), "        ")
        let caseAt = findOffset(source, "case 1")
        XCTAssertEqual(
            lineIndent(source: source, lineOffset: caseAt, language: .java, options: javaOpts),
            "            "
        )
        let closeAt = findOffset(source, "            }\n        }")
        XCTAssertEqual(
            lineIndent(source: source, lineOffset: closeAt, language: .java, options: javaOpts),
            "            "
        )
        XCTAssertEqual(
            lineIndent(source: source, lineOffset: source.utf8.count - 1, language: .java, options: javaOpts),
            ""
        )
        let textBlock = "class Day01 {\n    String s = \"\"\"\n        {not code}\n        \"\"\";\n}"
        let after = findOffset(textBlock, "\"\"\";")
        XCTAssertEqual(
            lineIndent(source: textBlock, lineOffset: after, language: .java, options: javaOpts),
            "        "
        )
    }

    // origin: core/crates/syntax/src/indent.rs::java_text_block_content_never_opens_or_dedents_levels
    func test_java_text_block_content_never_opens_or_dedents_levels() {
        let src1 = "class A {\n    String s = \"\"\"\n        abc{\n"
        XCTAssertEqual(atEnd(src1, .java), "        ")
        let src2 = "class A {\n    String s = \"\"\"\n        abc{\n        "
        XCTAssertEqual(atEnd(src2, .java), "        ")
        let src3 = "class A {\n    String s = \"\"\"\n        abc }def\n"
        let at3 = findOffset(src3, "}")
        XCTAssertEqual(suggest(src3, at3, .java), "        ")
        let src4 = "class A {\n    String s = \"\"\"\n        {content}\n            \"\"\";\n}"
        XCTAssertEqual(
            lineIndent(source: src4, lineOffset: findOffset(src4, "{content}"), language: .java, options: .forLanguage(.java)),
            "        "
        )
        let close4 = findOffset(src4, "\"\"\";")
        XCTAssertEqual(
            lineIndent(source: src4, lineOffset: close4, language: .java, options: .forLanguage(.java)),
            "            "
        )
        let src5 = "class A {\n    String s = \"\"\"\n        x\n        \"\"\";\n    int y;\n}"
        XCTAssertEqual(
            lineIndent(source: src5, lineOffset: findOffset(src5, "int y"), language: .java, options: .forLanguage(.java)),
            "    "
        )
        let src6 = "class A {\n    String s = \"\\\"\\\"\\\"{\";\n    int y;\n}"
        XCTAssertEqual(
            lineIndent(source: src6, lineOffset: findOffset(src6, "int y"), language: .java, options: .forLanguage(.java)),
            "    "
        )
    }

    // origin: core/crates/syntax/src/indent.rs::java_arrow_continuation_indents_one_level
    func test_java_arrow_continuation_indents_one_level() {
        let src = "class A {\n    int f(int x) {\n        switch (x) {\n            case 1 ->\n"
        XCTAssertEqual(atEnd(src, .java), "                ")
        let body = "class A {\n    int f(int x) {\n        switch (x) {\n            case 1 ->\n                return 1;\n            default -> 0;\n        }\n    }\n}"
        XCTAssertEqual(
            lineIndent(source: body, lineOffset: findOffset(body, "return"), language: .java, options: .forLanguage(.java)),
            "                "
        )
        let lambda = "class A {\n    void f() {\n        Runnable r = () ->\n"
        XCTAssertEqual(atEnd(lambda, .java), "            ")
        let braced = "class A {\n    int f(int x) {\n        switch (x) {\n            case 1 -> {\n"
        XCTAssertEqual(atEnd(braced, .java), "                ")
        XCTAssertEqual(atEnd("fn f() ->", .rust), "")
        let commented = "class A {\n    int f(int x) {\n        switch (x) {\n            case 1 -> // one\n"
        XCTAssertEqual(atEnd(commented, .java), "                ")
    }

    // origin: core/crates/syntax/src/indent.rs::custom_units_are_honoured
    func test_custom_units_are_honoured() {
        let tabs = IndentOptions.tabs()
        XCTAssertEqual(suggestIndent(source: "fn main() {", byteOffset: 11, language: .rust, options: tabs), "\t")
        let src = "fn main() {\n\tlet x = 1;"
        XCTAssertEqual(suggestIndent(source: src, byteOffset: src.utf8.count, language: .rust, options: tabs), "\t")
        let two = IndentOptions.spaces(2)
        XCTAssertEqual(suggestIndent(source: "fn main() {", byteOffset: 11, language: .rust, options: two), "  ")
    }

    // origin: core/crates/syntax/src/indent.rs::tab_indented_files_stay_tabs_with_space_options
    func test_tab_indented_files_stay_tabs_with_space_options() {
        let src = "\tclass Day01 {\n\t\tint solve() {"
        XCTAssertEqual(atEnd(src, .java), "\t\t\t")
        let src1 = "\tclass Day01 {\n\t\tint x = 1;"
        XCTAssertEqual(atEnd(src1, .java), "\t\t")
        let src2 = "\tclass Day01 {\n\t\tint solve() {\n\t\t}\n\t}"
        let at = findOffset(src2, "}", plus: 0)
        // rfind: last brace
        let lastBrace = src2.utf8.count - 1
        _ = at
        XCTAssertEqual(suggest(src2, lastBrace, .java), "\t")
        XCTAssertEqual(
            lineIndent(source: src2, lineOffset: findOffset(src2, "int solve"), language: .java, options: .forLanguage(.java)),
            "\t"
        )
        XCTAssertEqual(atEnd("def f():\n\tif x:", .python), "\t\t")
    }

    // origin: core/crates/syntax/src/indent.rs::space_indented_files_stay_spaces_with_tab_options
    func test_space_indented_files_stay_spaces_with_tab_options() {
        let tabs = IndentOptions.tabs()
        let src = "    class Day01 {\n        int solve() {"
        XCTAssertEqual(suggestIndent(source: src, byteOffset: src.utf8.count, language: .java, options: tabs), "            ")
        XCTAssertEqual(
            suggestIndent(source: "    if (x) {", byteOffset: 14, language: .typeScript, options: tabs),
            "      "
        )
        let src2 = "class Day01 {\n    int solve() {\n    }\n}"
        let lastBrace = src2.utf8.count - 1
        XCTAssertEqual(suggestIndent(source: src2, byteOffset: lastBrace, language: .java, options: tabs), "")
        let src3 = "class Day01 {\n    int solve() {\n    int x;\n    }\n}"
        XCTAssertEqual(
            lineIndent(source: src3, lineOffset: findOffset(src3, "int x"), language: .java, options: tabs),
            "        "
        )
    }

    // origin: core/crates/syntax/src/indent.rs::line_indent_dedents_closers_and_python_keywords
    func test_line_indent_dedents_closers_and_python_keywords() {
        let rust = "fn main() {\n    if x {\n        y();\n    }\n}"
        let opts = IndentOptions.forLanguage(.rust)
        let innerClose = rust.range(of: "    }", options: .backwards)!.lowerBound.utf8Offset(in: rust)
        XCTAssertEqual(lineIndent(source: rust, lineOffset: innerClose, language: .rust, options: opts), "    ")
        let outerClose = rust.utf8.count - 1
        XCTAssertEqual(lineIndent(source: rust, lineOffset: outerClose, language: .rust, options: opts), "")
        XCTAssertEqual(lineIndent(source: rust, lineOffset: findOffset(rust, "y();"), language: .rust, options: opts), "        ")

        let python = "if x:\n    y()\nelse:\n    z()\n"
        let popts = IndentOptions.forLanguage(.python)
        XCTAssertEqual(lineIndent(source: python, lineOffset: findOffset(python, "else"), language: .python, options: popts), "")
        XCTAssertEqual(lineIndent(source: python, lineOffset: findOffset(python, "z()"), language: .python, options: popts), "    ")
    }

    // origin: core/crates/syntax/src/indent.rs::fixtures_suggest_sane_indents
    func test_fixtures_suggest_sane_indents() {
        let cases: [(Language, String)] = [
            (.rust, Fixtures.text("rust")),
            (.swift, Fixtures.text("swift")),
            (.c, Fixtures.text("c")),
            (.cpp, Fixtures.text("cpp")),
            (.python, Fixtures.text("python")),
            (.typeScript, Fixtures.text("typescript")),
            (.blood, Fixtures.text("blood")),
            (.java, Fixtures.text("java")),
        ]
        for (language, fixture) in cases {
            let opts = IndentOptions.forLanguage(language)
            let lines = fixture.components(separatedBy: "\n")
            var offsetSoFar = 0
            for (lineNo, line) in lines.enumerated() {
                let lineBytes = Array(line.utf8)
                var trimEnd = lineBytes.count
                while trimEnd > 0 && (lineBytes[trimEnd - 1] == 0x20 || lineBytes[trimEnd - 1] == 0x09 || lineBytes[trimEnd - 1] == 0x0D) {
                    trimEnd -= 1
                }
                let trimmed = String(decoding: lineBytes[..<trimEnd], as: UTF8.self)
                let last = trimmed.last
                let opens = last == "{" || last == "(" || last == "[" || (language == .python && last == ":")
                if opens {
                    let offset = offsetSoFar + trimmed.utf8.count
                    let got = suggestIndent(source: fixture, byteOffset: offset, language: language, options: opts)
                    let baseLen = lineBytes.count - lineBytes.drop { $0 == 0x20 || $0 == 0x09 }.count
                    XCTAssertEqual(
                        got.utf8.count,
                        baseLen + opts.unit.utf8.count,
                        "\(language) line \(lineNo + 1): \(line) -> \(got)"
                    )
                }
                offsetSoFar += line.utf8.count + 1
            }
        }
    }

    // origin: core/crates/syntax/src/indent.rs::tree_suggest_indents_inside_folds
    func test_tree_suggest_indents_inside_folds() throws {
        let registry = LanguageRegistry.builtin()
        let folder = try registry.folder(.rust)
        let opts = IndentOptions.forLanguage(.rust)
        let source = "fn main() {\n    let x = 1;\n}\n"
        let parser = try registry.parser(.rust)
        let tree = try parser.parseStr(source)
        let at = findOffset(source, "let x")
        XCTAssertEqual(
            suggestIndentWithTree(folder: folder, tree: tree, source: Array(source.utf8), offset: at, language: .rust, options: opts),
            "    "
        )
        XCTAssertEqual(
            suggestIndentWithTree(folder: folder, tree: tree, source: Array(source.utf8), offset: 0, language: .rust, options: opts),
            ""
        )
        XCTAssertEqual(
            suggestIndentWithTree(folder: folder, tree: tree, source: [0xff, 0xfe], offset: 99, language: .rust, options: opts),
            ""
        )
    }

    // origin: core/crates/syntax/src/indent.rs::never_panics_on_bad_offsets
    func test_never_panics_on_bad_offsets() {
        XCTAssertEqual(
            suggestIndent(source: "héllo {", byteOffset: Int.max, language: .rust, options: .default),
            "    "
        )
        XCTAssertEqual(
            suggestIndent(source: "héllo {", byteOffset: 3, language: .rust, options: .default),
            ""
        )
        XCTAssertEqual(
            lineIndent(source: "héllo {", lineOffset: Int.max, language: .rust, options: .default),
            ""
        )
        XCTAssertEqual(
            suggestIndent(source: "", byteOffset: 10, language: .python, options: .default),
            ""
        )
    }
}
