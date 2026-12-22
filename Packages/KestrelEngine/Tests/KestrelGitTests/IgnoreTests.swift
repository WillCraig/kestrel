import XCTest
@testable import KestrelGit

final class IgnoreTests: XCTestCase {
    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIgnoreBasenamePatternMatchesAtAnyDepth
    func testIgnoreBasenamePatternMatchesAtAnyDepth() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "*.log\n"))])
        XCTAssertTrue(stack.isIgnored(path: "x.log", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "deep/nested/x.log", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "x.txt", isDirectory: false))
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIgnoreDirOnlyAndAnchoredPatterns
    func testIgnoreDirOnlyAndAnchoredPatterns() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "build/\n/root-only.txt\n"))])
        XCTAssertTrue(stack.isIgnored(path: "build", isDirectory: true))
        XCTAssertTrue(stack.isIgnored(path: "build/out.txt", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "build", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "root-only.txt", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "sub/root-only.txt", isDirectory: false))
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIgnoreNegationReincludes
    func testIgnoreNegationReincludes() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "*.log\n!important.log\n"))])
        XCTAssertTrue(stack.isIgnored(path: "a.log", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "important.log", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "sub/important.log", isDirectory: false))
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIgnoreNestedLayerBaseScopesPatterns
    func testIgnoreNestedLayerBaseScopesPatterns() {
        var stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "*.tmp\n"))])
        stack = stack.extended(base: "sub", gitignoreText: "local.txt\n")
        XCTAssertTrue(stack.isIgnored(path: "sub/local.txt", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "local.txt", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "sub/deep/x.tmp", isDirectory: false))
    }

    // Sources/Kestrel/SourceControl/SourceControlTests.swift::testIgnoreDoubleStarSegments
    func testIgnoreDoubleStarSegments() {
        let stack = GitIgnoreStack(layers: [GitIgnoreStack.Layer(
            base: "", patterns: GitIgnoreStack.patterns(from: "docs/**/draft.md\n"))])
        XCTAssertTrue(stack.isIgnored(path: "docs/draft.md", isDirectory: false))
        XCTAssertTrue(stack.isIgnored(path: "docs/a/b/draft.md", isDirectory: false))
        XCTAssertFalse(stack.isIgnored(path: "docs/a/final.md", isDirectory: false))
    }
}
