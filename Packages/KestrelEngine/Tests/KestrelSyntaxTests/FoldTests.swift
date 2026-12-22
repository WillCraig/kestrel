// Ports of fold.rs tests.
import XCTest
@testable import KestrelSyntax

final class FoldTests: XCTestCase {
    private func foldsFor(_ language: Language, _ source: String) throws -> [FoldRange] {
        let registry = LanguageRegistry.builtin()
        let folder = try registry.folder(language)
        let parser = try registry.parser(language)
        let tree = try parser.parseStr(source)
        XCTAssertFalse(tree.hasError, "\(language) snippet must parse cleanly:\n\(source)\n\(tree.toSexp())")
        return folder.foldRanges(tree, Array(source.utf8))
    }

    private func rows(_ folds: [FoldRange]) -> [(Int, Int)] {
        folds.map { ($0.startRow, $0.endRow) }
    }

    private func assertInvariants(_ source: String, _ folds: [FoldRange], file: StaticString = #filePath, line: UInt = #line) {
        var previous: FoldRange?
        for fold in folds {
            XCTAssertGreaterThan(fold.endRow, fold.startRow, "single-line fold: \(fold)", file: file, line: line)
            XCTAssertLessThan(fold.startByte, fold.endByte, "empty fold: \(fold)", file: file, line: line)
            XCTAssertLessThanOrEqual(fold.endByte, source.utf8.count, "fold escapes source: \(fold)", file: file, line: line)
            if let p = previous {
                let ordered = p.startByte < fold.startByte
                    || (p.startByte == fold.startByte && p.endByte >= fold.endByte)
                XCTAssertTrue(ordered, "unsorted: \(p) then \(fold)", file: file, line: line)
                XCTAssertNotEqual(p, fold, "duplicate fold: \(fold)", file: file, line: line)
            }
            previous = fold
        }
    }

    // origin: core/crates/syntax/src/fold.rs::shipped_queries_compile_for_every_grammar
    func test_shipped_queries_compile_for_every_grammar() throws {
        let registry = LanguageRegistry.builtin()
        for language in [Language.rust, .swift, .c, .cpp, .python, .typeScript, .tsx] {
            let folder = try registry.folder(language)
            XCTAssertEqual(folder.captureNames, ["fold"], "\(language)")
            let definition = registry.get(language)!
            _ = try definition.folder()
            XCTAssertNotNil(foldQueryFor(language))
        }
        XCTAssertNil(foldQueryFor(.blood))
        XCTAssertThrowsError(try registry.folder(.blood)) { error in
            XCTAssertEqual(error as? SyntaxError, .unknownLanguage(.blood))
        }
    }

    // origin: core/crates/syntax/src/fold.rs::rust_folds_blocks_and_lists
    func test_rust_folds_blocks_and_lists() throws {
        let source = "struct Counter {\n    value: i64,\n}\n\nfn main() {\n    let xs = vec![\n        1,\n        2,\n    ];\n    match xs.len() {\n        0 => {\n            println!(\"empty\");\n        }\n        _ => {}\n    }\n}\n"
        let folds = try foldsFor(.rust, source)
        assertInvariants(source, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (0, 2) }, "struct body: \(r)")
        XCTAssertTrue(r.contains { $0 == (4, 15) }, "fn body: \(r)")
        XCTAssertTrue(r.contains { $0 == (9, 14) }, "match block: \(r)")
        XCTAssertTrue(r.contains { $0 == (10, 12) }, "match arm block: \(r)")
    }

    // origin: core/crates/syntax/src/fold.rs::swift_folds_bodies_and_control_flow
    func test_swift_folds_bodies_and_control_flow() throws {
        let source = "struct Counter {\n    var value: Int = 0\n    func add() {\n        if value > 0 {\n            value += 1\n        }\n    }\n}\n"
        let folds = try foldsFor(.swift, source)
        assertInvariants(source, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (0, 7) }, "class body: \(r)")
        XCTAssertTrue(r.contains { $0 == (2, 6) }, "function body: \(r)")
        XCTAssertTrue(r.contains { $0 == (3, 5) }, "if statement: \(r)")
    }

    // origin: core/crates/syntax/src/fold.rs::c_and_cpp_fold_compound_and_lists
    func test_c_and_cpp_fold_compound_and_lists() throws {
        let cSource = "struct Counter {\n    int value;\n};\n\nint tally(void) {\n    int xs[] = {\n        1,\n        2,\n    };\n    if (xs[0] > 0) {\n        return 1;\n    }\n    return 0;\n}\n"
        let folds = try foldsFor(.c, cSource)
        assertInvariants(cSource, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (0, 2) }, "field list: \(r)")
        XCTAssertTrue(r.contains { $0 == (4, 13) }, "function body: \(r)")
        XCTAssertTrue(r.contains { $0 == (5, 8) }, "initializer list: \(r)")
        XCTAssertTrue(r.contains { $0 == (9, 11) }, "if body: \(r)")

        let cppSource = "namespace demo {\nint tally() {\n    return 1;\n}\n}\n"
        let cppFolds = try foldsFor(.cpp, cppSource)
        assertInvariants(cppSource, cppFolds)
        XCTAssertTrue(rows(cppFolds).contains { $0 == (0, 4) }, "namespace body: \(rows(cppFolds))")
    }

    // origin: core/crates/syntax/src/fold.rs::python_folds_suites_and_brackets
    func test_python_folds_suites_and_brackets() throws {
        let source = "def tally(xs):\n    total = 0\n    for x in xs:\n        total += x\n    data = [\n        1,\n        2,\n    ]\n    return total\n"
        let folds = try foldsFor(.python, source)
        assertInvariants(source, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (1, 8) }, "function suite: \(r)")
        XCTAssertTrue(r.contains { $0 == (4, 7) }, "list: \(r)")
    }

    // origin: core/crates/syntax/src/fold.rs::typescript_folds_blocks_arrays_and_objects
    func test_typescript_folds_blocks_arrays_and_objects() throws {
        let source = "function tally(xs: number[]): number {\n  let total = 0;\n  const opts = {\n    fast: true,\n  };\n  if (xs.length > 0) {\n    total += 1;\n  }\n  return total;\n}\n\nclass Solver {\n  run(): number {\n    return 1;\n  }\n}\n"
        let folds = try foldsFor(.typeScript, source)
        assertInvariants(source, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (0, 9) }, "function block: \(r)")
        XCTAssertTrue(r.contains { $0 == (2, 4) }, "object: \(r)")
        XCTAssertTrue(r.contains { $0 == (5, 7) }, "if block: \(r)")
        XCTAssertTrue(r.contains { $0 == (11, 15) }, "class body: \(r)")
    }

    // origin: core/crates/syntax/src/fold.rs::tsx_folds_jsx_elements
    func test_tsx_folds_jsx_elements() throws {
        let source = "function App(): number {\n  const el = (\n    <div>\n      <p>hello</p>\n    </div>\n  );\n  return 1;\n}\n"
        let folds = try foldsFor(.tsx, source)
        assertInvariants(source, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (0, 7) }, "function block: \(r)")
        XCTAssertTrue(r.contains { $0 == (2, 4) }, "jsx element: \(r)")
    }

    // origin: core/crates/syntax/src/fold.rs::java_folds_bodies_params_and_arguments
    func test_java_folds_bodies_params_and_arguments() throws {
        let source = "@interface Tag {\n    String value();\n}\n\nclass Day01 {\n    Day01(\n        String name\n    ) {\n        this.name = name;\n    }\n\n    int solve(\n        String input\n    ) {\n        return compute(\n            input,\n            2);\n    }\n}\n"
        let folds = try foldsFor(.java, source)
        assertInvariants(source, folds)
        let r = rows(folds)
        XCTAssertTrue(r.contains { $0 == (0, 2) }, "annotation body: \(r)")
        XCTAssertTrue(r.contains { $0 == (4, 18) }, "class body: \(r)")
        XCTAssertTrue(r.contains { $0 == (5, 7) }, "constructor parameters: \(r)")
        XCTAssertTrue(r.contains { $0 == (7, 9) }, "constructor body: \(r)")
        XCTAssertTrue(r.contains { $0 == (11, 13) }, "method parameters: \(r)")
        XCTAssertTrue(r.contains { $0 == (14, 16) }, "argument list: \(r)")
    }

    // origin: core/crates/syntax/src/fold.rs::single_line_constructs_do_not_fold
    func test_single_line_constructs_do_not_fold() throws {
        let source = "fn f() { let x = 1; }\nfn g() {}\n"
        let folds = try foldsFor(.rust, source)
        XCTAssertTrue(folds.isEmpty, "no multi-line nodes: \(folds)")
        let python = "def f():\n    return 1\n"
        let pythonFolds = try foldsFor(.python, python)
        assertInvariants(python, pythonFolds)
    }

    // origin: core/crates/syntax/src/fold.rs::fixtures_produce_folds_per_language
    func test_fixtures_produce_folds_per_language() throws {
        let cases: [(Language, String, String)] = [
            (.rust, "rust", Fixtures.text("rust")),
            (.swift, "swift", Fixtures.text("swift")),
            (.c, "c", Fixtures.text("c")),
            (.cpp, "cpp", Fixtures.text("cpp")),
            (.python, "python", Fixtures.text("python")),
            (.typeScript, "typescript", Fixtures.text("typescript")),
            (.tsx, "tsx", Fixtures.text("tsx")),
        ]
        for (language, _, fixture) in cases {
            let folds = try foldsFor(language, fixture)
            assertInvariants(fixture, folds)
            XCTAssertFalse(folds.isEmpty, "\(language) fixture must fold")
            let registry = LanguageRegistry.builtin()
            let parser = try registry.parser(language)
            let tree = try parser.parseStr(fixture)
            XCTAssertEqual(
                foldRangesBestEffort(language, tree: tree, source: Array(fixture.utf8)),
                folds
            )
        }
        let blood = Fixtures.text("blood")
        let folds = foldRangesBestEffort(.blood, tree: nil, source: Array(blood.utf8))
        assertInvariants(blood, folds)
        XCTAssertFalse(folds.isEmpty, "blood fixture folds lexically")
        XCTAssertEqual(folds, lexicalFolds(Array(blood.utf8), .blood))
    }

    // origin: core/crates/syntax/src/fold.rs::invalid_fold_query_reports_error
    func test_invalid_fold_query_reports_error() throws {
        let definition = LanguageRegistry.builtin().get(.rust)!
        do {
            _ = try Folder.fromQuery(language: definition.treeSitterLanguage(), source: "(no_such_node) @fold")
            XCTFail("expected FoldQuery error")
        } catch let SyntaxError.foldQuery(row, _, kind) {
            XCTAssertEqual(row, 0)
            XCTAssertTrue(kind.contains("NodeType"), "kind=\(kind)")
        } catch {
            XCTFail("expected FoldQuery, got \(error)")
        }
        XCTAssertThrowsError(try Folder.fromQuery(language: definition.treeSitterLanguage(), source: "(block) @nope")) { error in
            guard case .foldQuery = error as? SyntaxError else {
                return XCTFail("missing @fold must error: \(error)")
            }
        }
    }

    // origin: core/crates/syntax/src/fold.rs::folds_never_panic_on_garbage
    func test_folds_never_panic_on_garbage() throws {
        let registry = LanguageRegistry.builtin()
        let parser = try registry.parser(.rust)
        let folder = try registry.folder(.rust)
        let sources: [[UInt8]] = [[], [0xff, 0xfe, 0x20, 0x67, 0x61, 0x72, 0x62, 0x61, 0x67, 0x65, 0x20, 0x7b], Array("fn ( {\n".utf8)]
        for source in sources {
            let tree = try parser.parse(source)
            let folds = folder.foldRanges(tree, source)
            XCTAssertTrue(folds.allSatisfy { $0.endByte <= source.count })
        }
        for language in Language.all {
            let folds = foldRangesBestEffort(language, tree: nil, source: Array("{\n(\n".utf8))
            XCTAssertTrue(folds.allSatisfy { $0.endRow > $0.startRow })
        }
    }
}
