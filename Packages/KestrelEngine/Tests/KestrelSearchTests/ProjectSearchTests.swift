import Foundation
import XCTest

@testable import KestrelSearch

final class ProjectSearchTests: XCTestCase {
    private var roots: [String] = []
    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(atPath: r) }
        roots.removeAll()
        super.tearDown()
    }
    private func fixture() throws -> String {
        let root = NSTemporaryDirectory() + "kestrel-search-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }
    private func write(_ root: String, _ rel: String, _ content: String) throws -> String {
        try writeBytes(root, rel, Array(content.utf8))
    }
    @discardableResult
    private func writeBytes(_ root: String, _ rel: String, _ bytes: [UInt8]) throws -> String {
        let full = root + "/" + rel
        try FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: full, contents: Data(bytes))
        return full
    }
    private func collect(_ root: String, _ options: SearchOptions) throws -> (
        [SearchMatch], SearchStats
    ) {
        try collectMatches(root: root, options: options)
    }
    private func relPaths(_ root: String, _ matches: [SearchMatch]) -> [String] {
        matches.map { m in
            m.path.hasPrefix(root + "/") ? String(m.path.dropFirst(root.count + 1)) : m.path
        }.sorted()
    }

    // core/crates/search/src/project.rs::literal_search_reports_file_line_and_ranges
    func testLiteralSearch() throws {
        let root = try fixture()
        try write(root, "a.txt", "first needle here\nsecond\nneedle again needle\n")
        try write(root, "sub/b.txt", "needle in b\n")
        let (matches, stats) = try collect(root, .literal("needle"))
        XCTAssertEqual(matches.count, 3)
        XCTAssertEqual(relPaths(root, matches), ["a.txt", "a.txt", "sub/b.txt"])
        let first = matches.first { $0.path.hasSuffix("a.txt") && $0.lineNumber == 1 }!
        XCTAssertEqual(first.line, "first needle here")
        XCTAssertEqual(first.ranges, [MatchRange(start: 6, end: 12)])
        XCTAssertEqual(first.firstRange, MatchRange(start: 6, end: 12))
        XCTAssertEqual(first.matchedText(first.ranges[0]), "needle")
        let line3 = matches.first { $0.path.hasSuffix("a.txt") && $0.lineNumber == 3 }!
        XCTAssertEqual(
            line3.ranges, [MatchRange(start: 0, end: 6), MatchRange(start: 13, end: 19)])
        XCTAssertEqual(stats.filesSearched, 2)
        XCTAssertEqual(stats.filesWithMatches, 2)
        XCTAssertEqual(stats.matchedLines, 3)
        XCTAssertEqual(stats.totalMatches, 4)
    }

    // project.rs::literal_search_treats_metacharacters_literally
    func testLiteralMetaCharacters() throws {
        let root = try fixture()
        try write(root, "a.txt", "a.c abc\na.c again\n")
        let (matches, _) = try collect(root, .literal("a.c"))
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches[0].ranges, [MatchRange(start: 0, end: 3)])
    }

    // project.rs::regex_search_supports_groups_and_anchors
    func testRegexSearch() throws {
        let root = try fixture()
        try write(root, "a.txt", "one 1\ntwo 22\nthree\n")
        let (matches, _) = try collect(root, .regex("^[a-z]+ [0-9]+$"))
        XCTAssertEqual(matches.map { $0.lineNumber }, [1, 2])
        let (nums, _) = try collect(root, .regex("[0-9]+"))
        XCTAssertEqual(nums.count, 2)
        XCTAssertEqual(nums[0].ranges, [MatchRange(start: 4, end: 5)])
        XCTAssertEqual(nums[1].ranges, [MatchRange(start: 4, end: 6)])
    }

    // project.rs::invalid_regex_and_empty_pattern_are_errors
    func testInvalidAndEmptyPattern() throws {
        let root = try fixture()
        XCTAssertThrowsError(try collect(root, .literal(""))) { e in
            XCTAssertEqual(e as? SearchError, .emptyPattern)
        }
        XCTAssertThrowsError(try collect(root, .regex(""))) { e in
            XCTAssertEqual(e as? SearchError, .emptyPattern)
        }
        XCTAssertThrowsError(try collect(root, .regex("("))) { e in
            guard case .invalidRegex = e as? SearchError else { return XCTFail("\(e)") }
        }
    }

    // project.rs::case_modes
    func testCaseModes() throws {
        let root = try fixture()
        try write(root, "a.txt", "Needle needle NEEDLE\n")
        XCTAssertEqual(
            try collect(root, .literal("Needle").withCase(.sensitive)).0[0].ranges.count, 1)
        XCTAssertEqual(
            try collect(root, .literal("Needle").withCase(.insensitive)).0[0].ranges.count, 3)
        XCTAssertEqual(try collect(root, .literal("Needle").withCase(.smart)).0[0].ranges.count, 1)
        XCTAssertEqual(try collect(root, .literal("needle").withCase(.smart)).0[0].ranges.count, 3)
    }

    // project.rs::whole_word_excludes_partial_words
    func testWholeWord() throws {
        let root = try fixture()
        try write(root, "a.txt", "cat scatter cat\n_cat cat_\n")
        let (matches, _) = try collect(root, .literal("cat").withWholeWord(true))
        XCTAssertEqual(
            matches[0].ranges, [MatchRange(start: 0, end: 3), MatchRange(start: 12, end: 15)])
        XCTAssertEqual(matches.count, 1)
    }

    // project.rs::include_globs_match_name_at_any_depth_and_paths
    func testIncludeGlobs() throws {
        let root = try fixture()
        try write(root, "a.rs", "needle\n")
        try write(root, "src/b.rs", "needle\n")
        try write(root, "src/c.txt", "needle\n")
        let byName = try collect(root, .literal("needle").withIncludeGlob("*.rs")).0
        XCTAssertEqual(relPaths(root, byName), ["a.rs", "src/b.rs"])
        let byPath = try collect(root, .literal("needle").withIncludeGlob("src/**/*.txt")).0
        XCTAssertEqual(relPaths(root, byPath), ["src/c.txt"])
    }

    // project.rs::exclude_globs_win_over_includes
    func testExcludeGlobsWin() throws {
        let root = try fixture()
        try write(root, "a.rs", "needle\n")
        try write(root, "b.rs", "needle\n")
        let opts = SearchOptions.literal("needle").withIncludeGlob("*.rs").withExcludeGlob("b.rs")
        let matches = try collect(root, opts).0
        XCTAssertEqual(relPaths(root, matches), ["a.rs"])
    }

    // project.rs::invalid_glob_is_an_error_before_search
    func testInvalidGlob() throws {
        let root = try fixture()
        XCTAssertThrowsError(try collect(root, .literal("x").withIncludeGlob("["))) { e in
            guard case .invalidGlob = e as? SearchError else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try collect(root, .literal("x").withExcludeGlob("["))) { e in
            guard case .invalidGlob = e as? SearchError else { return XCTFail("\(e)") }
        }
    }

    // project.rs::ignore_files_hidden_files_and_git_dir
    func testIgnoreHiddenAndGitDir() throws {
        let root = try fixture()
        try write(root, ".gitignore", "ignored.txt\n")
        try write(root, "ignored.txt", "needle\n")
        try write(root, ".hidden", "needle\n")
        try write(root, ".hidden_dir/file.txt", "needle\n")
        try write(root, ".git/config", "needle\n")
        try write(root, "visible.txt", "needle\n")
        let (matches, _) = try collect(root, .literal("needle"))
        XCTAssertEqual(relPaths(root, matches), ["visible.txt"])
        let hiddenOpts = SearchOptions.literal("needle")
        var o = hiddenOpts
        o.searchHidden = true
        let (hiddenMatches, _) = try collect(root, o)
        XCTAssertFalse(hiddenMatches.contains { $0.path.contains(".git/") })
        XCTAssertTrue(hiddenMatches.contains { $0.path.hasSuffix(".hidden") })
        var noIgnore = SearchOptions.literal("needle")
        noIgnore.respectIgnore = false
        noIgnore.searchHidden = true
        let (all, _) = try collect(root, noIgnore)
        XCTAssertTrue(all.contains { $0.path.hasSuffix("ignored.txt") })
    }

    // project.rs::binary_files_produce_no_matches
    func testBinaryFiles() throws {
        let root = try fixture()
        try writeBytes(root, "bin.dat", Array("needle".utf8) + [0] + Array("more needle".utf8))
        try write(root, "ok.txt", "needle\n")
        let matches = try collect(root, .literal("needle")).0
        XCTAssertEqual(relPaths(root, matches), ["ok.txt"])
    }

    // project.rs::crlf_lines_are_stripped_and_ranges_are_in_line_coordinates
    func testCRLFStripped() throws {
        let root = try fixture()
        try write(root, "a.txt", "one\r\nneedle here\r\n")
        let matches = try collect(root, .literal("needle")).0
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].line, "needle here")
        XCTAssertEqual(matches[0].lineNumber, 2)
        XCTAssertEqual(matches[0].ranges, [MatchRange(start: 0, end: 6)])
    }

    // project.rs::non_utf8_lines_do_not_panic
    func testNonUTF8Lines() throws {
        let root = try fixture()
        try writeBytes(
            root, "a.txt",
            [0xFF, 0x20, 0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0xFF, 0x20, 0xFF, 0x0A]
                + Array("plain needle\n".utf8))
        try write(root, "bom.txt", "\u{feff}needle\n")
        let (matches, _) = try collect(root, .literal("needle").withCase(.sensitive))
        XCTAssertEqual(matches.count, 3)
        XCTAssertTrue(matches[0].line.contains("needle"))
        XCTAssertTrue(matches[0].line.contains("\u{FFFD}"))
        // A UTF-8 BOM is stripped by the searcher, not part of line 1.
        let bom = try XCTUnwrap(matches.first { $0.line == "needle" })
        XCTAssertEqual(bom.lineNumber, 1)
        XCTAssertEqual(bom.ranges, [MatchRange.new(0, 6)])
    }

    // project.rs::empty_and_no_match_trees_report_zeroes
    func testEmptyAndNoMatch() throws {
        let root = try fixture()
        var (matches, stats) = try collect(root, .literal("x"))
        XCTAssertTrue(matches.isEmpty)
        XCTAssertEqual(stats, SearchStats())
        try write(root, "a.txt", "abc\n")
        (matches, stats) = try collect(root, .literal("zzz"))
        XCTAssertTrue(matches.isEmpty)
        XCTAssertEqual(stats.filesSearched, 1)
        XCTAssertEqual(stats.matchedLines, 0)
        XCTAssertEqual(stats.filesWithMatches, 0)
    }

    // project.rs::nonexistent_root_is_an_error
    func testMissingRoot() {
        let missing = NSTemporaryDirectory() + "kestrel-search-does-not-exist-\(UUID().uuidString)"
        XCTAssertThrowsError(try collect(missing, .literal("x"))) { e in
            XCTAssertEqual(e as? SearchError, .rootNotFound(missing))
        }
    }

    // project.rs::single_file_root_searches_that_file
    func testSingleFileRoot() throws {
        let root = try fixture()
        let file = try write(root, "a.txt", "x needle y\n")
        let (matches, stats) = try collect(file, .literal("needle"))
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, file)
        XCTAssertEqual(stats.filesSearched, 1)
        let (globbed, _) = try collect(file, .literal("needle").withIncludeGlob("*.rs"))
        XCTAssertTrue(globbed.isEmpty)
    }

    // project.rs::sink_false_and_max_results_stop_early
    func testSinkFalseAndMaxResults() throws {
        let root = try fixture()
        try write(root, "a.txt", "needle\nneedle\nneedle\n")
        try write(root, "b.txt", "needle\n")
        let token = CancellationToken()
        var seen = 0
        let stats = try searchWithSink(root: root, options: .literal("needle"), token: token) { _ in
            seen += 1
            return seen < 2
        }
        XCTAssertEqual(seen, 2)
        XCTAssertTrue(stats.truncated)
        XCTAssertEqual(stats.matchedLines, 2)
        let (matches, capped) = try collect(root, .literal("needle").withMaxResults(2))
        XCTAssertEqual(matches.count, 2)
        XCTAssertTrue(capped.truncated)
        let (none, zero) = try collect(root, .literal("needle").withMaxResults(0))
        XCTAssertTrue(none.isEmpty)
        XCTAssertTrue(zero.truncated)
    }

    // project.rs::pre_cancelled_token_delivers_nothing
    func testPreCancelled() throws {
        let root = try fixture()
        try write(root, "a.txt", "needle\n")
        let token = CancellationToken()
        token.cancel()
        let (matches, stats) = try collectMatches(
            root: root, options: .literal("needle"), token: token)
        XCTAssertTrue(matches.isEmpty)
        XCTAssertTrue(stats.cancelled)
    }

    // project.rs::streaming_delivers_all_matches_and_joins_stats
    func testStreaming() throws {
        let root = try fixture()
        try write(root, "a.txt", "needle\nneedle\n")
        try write(root, "b.txt", "needle needle\n")
        let stream = try searchStreaming(root: root, options: .literal("needle"))
        var got: [SearchMatch] = []
        while let m = stream.next() { got.append(m) }
        let stats = try stream.join().get()
        XCTAssertEqual(got.count, 3)
        XCTAssertEqual(stats.matchedLines, 3)
        XCTAssertEqual(stats.totalMatches, 4)
        XCTAssertEqual(stats.filesWithMatches, 2)
    }

    // project.rs::streaming_cancellation_mid_search_stops_delivery
    func testStreamingCancellation() throws {
        let root = try fixture()
        var text = ""
        for i in 0..<500 { text += "needle \(i)\n" }
        try write(root, "a.txt", text)
        let stream = try searchStreaming(root: root, options: .literal("needle"))
        _ = stream.next()
        stream.cancel()
        while stream.next() != nil {}
        let stats = try stream.join().get()
        XCTAssertTrue(stats.cancelled)
    }

    // project.rs::streaming_configuration_errors_are_synchronous
    func testStreamingConfigErrors() {
        XCTAssertThrowsError(
            try searchStreaming(root: NSTemporaryDirectory(), options: .literal(""))
        ) { e in
            XCTAssertEqual(e as? SearchError, .emptyPattern)
        }
        let missing = NSTemporaryDirectory() + UUID().uuidString
        XCTAssertThrowsError(try searchStreaming(root: missing, options: .literal("x")))
    }

    // project.rs::replace_preview_literal_groups_files_and_does_not_write
    func testReplacePreviewLiteral() throws {
        let matches = [
            SearchMatch(
                path: "a.rs", lineNumber: 2, line: "let needle = 1;",
                ranges: [MatchRange(start: 4, end: 10)]),
            SearchMatch(
                path: "b.rs", lineNumber: 5, line: "needle here",
                ranges: [MatchRange(start: 0, end: 6)]),
            SearchMatch(
                path: "a.rs", lineNumber: 1, line: "needle", ranges: [MatchRange(start: 0, end: 6)]),
        ]
        let preview = previewReplace(matches, replacement: "haystack")
        XCTAssertEqual(preview.totalFiles, 2)
        XCTAssertEqual(preview.totalMatches, 3)
        XCTAssertEqual(preview.files.map { $0.path }, ["a.rs", "b.rs"])
        XCTAssertEqual(preview.files[0].lines.map { $0.lineNumber }, [1, 2])
        XCTAssertEqual(preview.files[0].lines[1].replaced, "let haystack = 1;")
    }

    // project.rs::replace_preview_regex_expands_capture_templates
    func testReplacePreviewRegex() throws {
        let options = SearchOptions.regex("([a-z]+)([0-9]+)")
        let line = "k1 v22"
        let matches = [
            SearchMatch(
                path: "a.rs", lineNumber: 1, line: line,
                ranges: [MatchRange(start: 0, end: 2), MatchRange(start: 3, end: 6)])
        ]
        let preview = try previewReplaceWithOptions(matches, options: options, replacement: "$2$1")
        XCTAssertEqual(preview.files[0].lines[0].replaced, "1k 22v")
        let preview2 = try previewReplaceWithOptions(
            matches, options: options, replacement: "$$-$0")
        XCTAssertEqual(preview2.files[0].lines[0].replaced, "$-k1 $-v22")
    }

    // project.rs::replace_preview_empty_input_is_empty
    func testReplacePreviewEmpty() {
        let p = previewReplace([], replacement: "x")
        XCTAssertEqual(p, ReplacePreview())
        XCTAssertEqual(p.totalFiles, 0)
        XCTAssertEqual(p.totalMatches, 0)
    }

    // project.rs::replace_preview_total_counts_only_spliced_ranges
    func testReplacePreviewHostileRanges() {
        let matches = [
            SearchMatch(
                path: "a", lineNumber: 1, line: "abcd",
                ranges: [
                    MatchRange(start: 1, end: 3), MatchRange(start: 2, end: 4),
                    MatchRange(start: 9, end: 10), MatchRange(start: 3, end: 2),
                ])
        ]
        let p = previewReplace(matches, replacement: "X")
        XCTAssertEqual(p.totalMatches, 1)
        XCTAssertEqual(p.files[0].lines[0].replaced, "aXd")
    }
}
