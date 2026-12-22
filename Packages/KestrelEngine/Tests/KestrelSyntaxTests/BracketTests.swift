// Ports of brackets.rs tests (lexical scanner and tree-builder agreement).
import XCTest
@testable import KestrelSyntax

final class BracketTests: XCTestCase {
    private func index(_ source: String, _ language: Language) -> BracketIndex {
        BracketIndex.build(Array(source.utf8), language)
    }

    private func findOffset(_ source: String, _ needle: String, plus: Int = 0) -> Int {
        source.range(of: needle)!.lowerBound.utf8Offset(in: source) + plus
    }

    private func assertInvariants(
        _ source: [UInt8],
        _ language: Language,
        _ idx: BracketIndex,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var previousOpen: Int?
        var stack: [BracketPair] = []
        for pair in idx.pairs {
            XCTAssertLessThan(pair.openByte, pair.closeByte, "pair order \(pair)", file: file, line: line)
            if pair.openByte < source.count {
                XCTAssertEqual(source[pair.openByte], pair.kind.openByte, file: file, line: line)
            }
            if pair.closeByte < source.count {
                XCTAssertEqual(source[pair.closeByte], pair.kind.closeByte, file: file, line: line)
            }
            if let prev = previousOpen {
                XCTAssertGreaterThan(pair.openByte, prev, "pairs sorted by opener", file: file, line: line)
            }
            previousOpen = pair.openByte
            while let top = stack.last, top.closeByte < pair.openByte {
                stack.removeLast()
            }
            if let top = stack.last {
                XCTAssertTrue(top.openByte < pair.openByte && pair.closeByte < top.closeByte, "crossing pair \(pair) over \(top)", file: file, line: line)
            }
            XCTAssertGreaterThanOrEqual(pair.depth, UInt32(stack.count), "depth of \(pair) below enclosing pairs \(stack)", file: file, line: line)
            if idx.openEvents.count == idx.closeEvents.count && idx.openEvents.count == idx.pairs.count {
                XCTAssertEqual(pair.depth, UInt32(idx.depthBefore(pair.openByte)), "well-formed depth of \(pair)", file: file, line: line)
            }
            stack.append(pair)
            XCTAssertEqual(idx.matching(pair.openByte), pair.closeByte, file: file, line: line)
            XCTAssertEqual(idx.matching(pair.closeByte), pair.openByte, file: file, line: line)
            XCTAssertEqual(idx.rainbowDepth(pair.openByte), pair.depth, file: file, line: line)
            XCTAssertEqual(idx.rainbowDepth(pair.closeByte), pair.depth, file: file, line: line)
            XCTAssertNotNil(idx.pairAt(pair.openByte), file: file, line: line)
        }
        for window in idx.openEvents.enumerated().dropFirst() {
            XCTAssertLessThanOrEqual(idx.openEvents[window.offset - 1], window.element, file: file, line: line)
        }
        for window in idx.closeEvents.enumerated().dropFirst() {
            XCTAssertLessThanOrEqual(idx.closeEvents[window.offset - 1], window.element, file: file, line: line)
        }
        XCTAssertTrue(idx.openEvents.allSatisfy { $0 < source.count || source.isEmpty }, file: file, line: line)
    }

    // origin: core/crates/syntax/src/brackets.rs::matches_and_rainbows_nested_brackets
    func test_matches_and_rainbows_nested_brackets() {
        let source = "fn f(x: i32) { vec![x, (1 + 2)] }"
        let idx = index(source, .rust)
        assertInvariants(Array(source.utf8), .rust, idx)
        let depths = idx.pairs.map { $0.depth }
        XCTAssertEqual(depths, [0, 0, 1, 2])
        let brace = findOffset(source, "{")
        XCTAssertEqual(idx.matching(brace), findOffset(source, "}", plus: 0))
        let inner = findOffset(source, "(1")
        XCTAssertEqual(idx.matching(inner), findOffset(source, "(1 + 2)", plus: 6))
    }

    // origin: core/crates/syntax/src/brackets.rs::unmatched_brackets_have_no_match_but_count_for_depth
    func test_unmatched_brackets_have_no_match_but_count_for_depth() {
        let source = "fn f() { let x = (1;"
        let idx = index(source, .rust)
        assertInvariants(Array(source.utf8), .rust, idx)
        XCTAssertNil(idx.matching(findOffset(source, "{")))
        // rfind("(")
        let lastParen = source.range(of: "(", options: .backwards)!.lowerBound.utf8Offset(in: source)
        XCTAssertNil(idx.matching(lastParen))
        XCTAssertEqual(idx.depthBefore(source.utf8.count), 2, "two openers pending")
        XCTAssertEqual(idx.depthBefore(0), 0)
        let braces = index("fn f() { }", .rust)
        XCTAssertEqual(braces.depthBefore(8), 1)
        XCTAssertEqual(braces.depthBefore(10), 0)
    }

    // origin: core/crates/syntax/src/brackets.rs::strings_chars_and_comments_are_skipped
    func test_strings_chars_and_comments_are_skipped() {
        let rust = "fn f() { let s = \"}{(\"; let c = '}'; /* { */ } // }\n// tail {"
        let idx = index(rust, .rust)
        assertInvariants(Array(rust.utf8), .rust, idx)
        XCTAssertEqual(idx.pairs.count, 2, "only fn ( ) and fn {{ }}: \(idx.pairs)")
        let brace = findOffset(rust, "{")
        XCTAssertEqual(idx.matching(brace), findOffset(rust, "*/ }", plus: 3))

        let python = "def f():\n    return '{[(#}'  # }}}]\n"
        let pidx = index(python, .python)
        assertInvariants(Array(python.utf8), .python, pidx)
        XCTAssertEqual(pidx.matching(findOffset(python, "(")), findOffset(python, ")"))
    }

    // origin: core/crates/syntax/src/brackets.rs::rust_lifetimes_and_raw_strings
    func test_rust_lifetimes_and_raw_strings() {
        let source = "fn f<'a, 'b>(x: &'a str) -> &'b str { let s = r#\"{(\"#; x }"
        let idx = index(source, .rust)
        assertInvariants(Array(source.utf8), .rust, idx)
        let params = findOffset(source, "(")
        XCTAssertEqual(idx.matching(params), findOffset(source, ")"))
        let brace = findOffset(source, "{")
        XCTAssertEqual(idx.matching(brace), findOffset(source, "}", plus: 0))
        XCTAssertEqual(idx.pairs.count, 2, "params and body only: \(idx.pairs)")
    }

    // origin: core/crates/syntax/src/brackets.rs::python_triple_strings_and_prefixes
    func test_python_triple_strings_and_prefixes() {
        let source = "s = f'''{[( \n still string }])'''\nt = r\"{\"\nx = (1)\n"
        let idx = index(source, .python)
        assertInvariants(Array(source.utf8), .python, idx)
        XCTAssertEqual(idx.pairs.count, 1, "only the final parens pair: \(idx.pairs)")
        let lastOpen = source.range(of: "(", options: .backwards)!.lowerBound.utf8Offset(in: source)
        let lastClose = source.range(of: ")", options: .backwards)!.lowerBound.utf8Offset(in: source)
        XCTAssertEqual(idx.matching(lastOpen), lastClose)
    }

    // origin: core/crates/syntax/src/brackets.rs::typescript_templates_and_regexes
    func test_typescript_templates_and_regexes() {
        let source = "const s = `a ${fn({x: 1})} b }`;\nconst r = /[{(]+/g;\nconst d = a / b;\n"
        let idx = index(source, .typeScript)
        assertInvariants(Array(source.utf8), .typeScript, idx)
        let brace = findOffset(source, "{")
        if let match = idx.matching(brace) {
            XCTAssertEqual(Array(source.utf8)[match], UInt8(ascii: "}"))
        }
        let regexAt = findOffset(source, "/[")
        for pair in idx.pairs {
            XCTAssertTrue(
                pair.openByte < regexAt || pair.openByte > regexAt + 7,
                "regex brackets skipped: \(idx.pairs)"
            )
        }
        _ = index("let x = a / b / c;", .typeScript)
    }

    // origin: core/crates/syntax/src/brackets.rs::java_text_blocks_skip_brackets_and_quotes
    func test_java_text_blocks_skip_brackets_and_quotes() {
        let source = "class Day01 {\n    String grid() {\n        return \"\"\"\n            {[(\")}\n            say \"hi\" {\n            \"\"\";\n    }\n}\n"
        let idx = index(source, .java)
        assertInvariants(Array(source.utf8), .java, idx)
        XCTAssertEqual(idx.pairs.count, 3, "class body, method params, method body: \(idx.pairs)")
        let klass = findOffset(source, "{")
        XCTAssertEqual(idx.matching(klass), source.utf8.count - 2)
        XCTAssertEqual(idx.depthBefore(findOffset(source, "say")), 2, "inside class + method, text-block braces ignored")
    }

    // origin: core/crates/syntax/src/brackets.rs::ts_single_quoted_strings_skip_brackets
    func test_ts_single_quoted_strings_skip_brackets() {
        let source = "const s = '}(((';\nconst t = (1);\nfunction f() { return 'x'; }"
        for language in [Language.typeScript, .tsx] {
            let idx = index(source, language)
            assertInvariants(Array(source.utf8), language, idx)
            XCTAssertEqual(idx.depthBefore(findOffset(source, "const t")), 0, "\(language): string brackets must not leak depth")
            let paren = findOffset(source, "(1)")
            XCTAssertEqual(idx.matching(paren), paren + 2, "\(language)")
            XCTAssertEqual(idx.pairs.count, 3, "\(language): \(idx.pairs)")
        }
    }

    // origin: core/crates/syntax/src/brackets.rs::java_text_block_escaped_quote_and_brackets
    func test_java_text_block_escaped_quote_and_brackets() {
        let source = "class A { String s = \"\"\"x\\\"}((y\"\"\"; void m() {} }"
        let idx = index(source, .java)
        assertInvariants(Array(source.utf8), .java, idx)
        XCTAssertEqual(idx.pairs.count, 3, "\(idx.pairs)")
        XCTAssertEqual(idx.depthBefore(findOffset(source, "void m")), 1, "inside class only; text-block braces ignored")
    }

    // origin: core/crates/syntax/src/brackets.rs::enclosing_pair_finds_innermost
    func test_enclosing_pair_finds_innermost() {
        let source = "fn f() { if x { y() } }"
        let idx = index(source, .rust)
        assertInvariants(Array(source.utf8), .rust, idx)
        let y = findOffset(source, "y")
        let inner = idx.enclosingPair(y)
        XCTAssertNotNil(inner)
        XCTAssertEqual(inner?.kind, .brace)
        XCTAssertEqual(inner?.openByte, findOffset(source, "{ y"))
        let x = findOffset(source, "x {")
        XCTAssertEqual(idx.enclosingPair(x)?.openByte, findOffset(source, "{"))
        XCTAssertNil(idx.enclosingPair(0))
        XCTAssertNil(idx.enclosingPair(source.utf8.count))
        let flat = index("() () ()", .rust)
        XCTAssertNil(flat.enclosingPair(3))
        XCTAssertNil(flat.enclosingPair(1), "on closer of first is not strictly inside")
        let nested = index("((()))", .rust)
        let mid = nested.enclosingPair(2)
        XCTAssertNotNil(mid)
        XCTAssertEqual(mid?.openByte, 1)
    }

    private func collectMacroRanges(_ node: TSNode, _ out: inout [(Int, Int)]) {
        if node.kind == "preproc_arg" {
            out.append((node.startByte, node.endByte))
            return
        }
        for child in node.children {
            collectMacroRanges(child, &out)
        }
    }

    // origin: core/crates/syntax/src/brackets.rs::tree_and_lexical_agree_on_fixtures
    func test_tree_and_lexical_agree_on_fixtures() throws {
        let registry = LanguageRegistry.builtin()
        let cases: [(Language, String)] = [
            (.rust, Fixtures.text("rust")),
            (.swift, Fixtures.text("swift")),
            (.c, Fixtures.text("c")),
            (.cpp, Fixtures.text("cpp")),
            (.python, Fixtures.text("python")),
            (.typeScript, Fixtures.text("typescript")),
            (.tsx, Fixtures.text("tsx")),
        ]
        for (language, fixture) in cases {
            let parser = try registry.parser(language)
            let tree = try parser.parseStr(fixture)
            let bytes = Array(fixture.utf8)
            let lexical = BracketIndex.build(bytes, language)
            let fromTree = BracketIndex.fromTree(tree, bytes)
            assertInvariants(bytes, language, lexical)
            var macroRanges: [(Int, Int)] = []
            collectMacroRanges(tree.rootNode, &macroRanges)
            let filtered = lexical.pairs.filter { pair in
                !macroRanges.contains { $0.0 <= pair.openByte && pair.openByte < $0.1 }
            }
            XCTAssertEqual(filtered, fromTree.pairs, "\(language) lexical vs tree pairs differ on fixture")
        }
        let blood = Fixtures.text("blood")
        let bbytes = Array(blood.utf8)
        let bidx = BracketIndex.build(bbytes, .blood)
        assertInvariants(bbytes, .blood, bidx)
        XCTAssertFalse(bidx.isEmpty)
        XCTAssertEqual(bidx.openEvents.count, bidx.closeEvents.count, "blood fixture balanced")
        XCTAssertEqual(bidx.openEvents.count, bidx.pairs.count)
    }

    // origin: core/crates/syntax/src/brackets.rs::clean_fixtures_are_fully_matched
    func test_clean_fixtures_are_fully_matched() {
        let cases: [(Language, String)] = [
            (.rust, Fixtures.text("rust")),
            (.swift, Fixtures.text("swift")),
            (.c, Fixtures.text("c")),
            (.cpp, Fixtures.text("cpp")),
            (.python, Fixtures.text("python")),
            (.typeScript, Fixtures.text("typescript")),
            (.tsx, Fixtures.text("tsx")),
        ]
        for (language, fixture) in cases {
            let idx = BracketIndex.build(Array(fixture.utf8), language)
            XCTAssertEqual(idx.openEvents.count, idx.pairs.count, "\(language) fixture has unmatched openers: \(idx.openEvents)")
            XCTAssertEqual(idx.openEvents.count, idx.closeEvents.count, "\(language)")
        }
    }

    // origin: core/crates/syntax/src/brackets.rs::garbage_never_panics
    func test_garbage_never_panics() {
        let sources: [[UInt8]] = [
            [],
            [0xff, 0xfe, 0x28, 0x28, 0x28, 0x00, 0x29, 0x29, 0x29, 0x7b],
            Array("\"unterminated {".utf8),
            Array("/* unterminated (".utf8),
            Array("'a 'static '\\".utf8),
            Array("((((((((".utf8),
            Array("))))))))".utf8),
            Array("}}{})".utf8),
        ]
        for source in sources {
            for language in Language.all {
                let idx = BracketIndex.build(source, language)
                XCTAssertTrue(idx.pairs.allSatisfy { $0.openByte < source.count && $0.closeByte < source.count })
                _ = idx.matching(source.count)
                _ = idx.depthBefore(Int.max)
                _ = idx.enclosingPair(Int.max)
            }
        }
    }
}
