import Foundation
import KestrelProject
import KestrelTestSupport
import XCTest

@testable import KestrelSearch

private struct FinderTouchModel: Equatable {
    var lastAccessMs: UInt64?
    var accessSeq: UInt64 = 0
    var open = false
    func merge(_ other: FinderTouchModel) -> FinderTouchModel {
        FinderTouchModel(
            lastAccessMs: [lastAccessMs, other.lastAccessMs].compactMap { $0 }.max(),
            accessSeq: max(accessSeq, other.accessSeq), open: open || other.open)
    }
}

private enum FinderModelOp {
    case add(Int)
    case remove(Int)
    case rename(Int, Int)
    case removeUnder(Int)
    case renameUnder(Int, Int)
    case access(Int, UInt64)
    case setOpen(Int, Bool, UInt64)
}

private struct FinderModel {
    static let pool = ["a.rs", "b.rs", "src/a.rs", "src/b.rs", "lib/c.rs", "x.txt"]
    var present = Set<String>()
    var touches: [String: FinderTouchModel] = [:]
    var nextSeq: UInt64 = 1
    mutating func allocSeq() -> UInt64 {
        let s = nextSeq
        nextSeq = nextSeq == .max ? .max : nextSeq + 1
        return s
    }
    mutating func apply(_ op: FinderModelOp) {
        let pool = FinderModel.pool
        switch op {
        case .add(let i):
            present.insert(pool[i])
        case .remove(let i):
            present.remove(pool[i])
        case .rename(let a, let b):
            let from = pool[a]
            let to = pool[b]
            if from == to { return }
            var merged = FinderTouchModel()
            if present.remove(from) != nil {
                if let t = touches[from] { merged = merged.merge(t) }
            }
            if let t = touches.removeValue(forKey: from) { merged = merged.merge(t) }
            if present.remove(to) != nil {
                if let t = touches[to] { merged = merged.merge(t) }
            }
            if let t = touches[to] { merged = merged.merge(t) }
            present.insert(to)
            if merged != FinderTouchModel() { touches[to] = merged }
        case .removeUnder(let i):
            let prefix = pool[i]
            present = present.filter { !($0 == prefix || $0.hasPrefix(prefix + "/")) }
        case .renameUnder(let a, let b):
            let from = pool[a]
            let to = pool[b]
            if from == to { return }
            let affected = present.filter { $0 == from || $0.hasPrefix(from + "/") }
            for old in affected {
                let suffix = old == from ? "" : String(old.dropFirst(from.count + 1))
                let newPath = suffix.isEmpty ? to : to + "/" + suffix
                present.remove(old)
                var merged = touches.removeValue(forKey: old) ?? FinderTouchModel()
                if let t = touches[newPath] { merged = merged.merge(t) }
                present.remove(newPath)
                present.insert(newPath)
                if merged != FinderTouchModel() { touches[newPath] = merged }
            }
        case .access(let i, let at):
            let seq = allocSeq()
            var touch = touches[pool[i]] ?? FinderTouchModel()
            touch.lastAccessMs = at
            touch.accessSeq = seq
            touches[pool[i]] = touch
        case .setOpen(let i, let flag, let at):
            var record = touches[pool[i]] ?? FinderTouchModel()
            if flag {
                record.lastAccessMs = at
                record.accessSeq = allocSeq()
            }
            record.open = flag
            touches[pool[i]] = record
        }
    }
}

final class SearchParityTests: XCTestCase {
    private var roots: [String] = []
    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(atPath: r) }
        roots.removeAll()
        super.tearDown()
    }
    private func fixture(_ tag: String = "fixture") throws -> String {
        let root = NSTemporaryDirectory() + "kestrel-search-parity-\(tag)-\(UUID().uuidString)"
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
            atPath: (full as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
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
    private func scanOptions() -> ScanOptions {
        var o = ScanOptions()
        o.respectGlobalGitignore = false
        o.respectParentIgnores = false
        return o
    }

    // MARK: - Finder

    // core/crates/search/src/finder.rs::from_file_tree_indexes_files_only
    func testFromFileTreeIndexesFilesOnly() throws {
        let root = try fixture("from-tree")
        try write(root, "src/main.rs", "x")
        try write(root, "src/lib.rs", "x")
        try write(root, "README.md", "x")
        try write(root, ".gitignore", "*.log\n")
        try write(root, "ignored.log", "x")
        try write(root, "target/blob.bin", "x")
        let tree = try FileTree.scan(root: root, options: scanOptions())
        let index = FinderIndex(fileTree: tree, config: .default)
        XCTAssertTrue(index.contains("src/main.rs"))
        XCTAssertTrue(index.contains("README.md"))
        XCTAssertTrue(index.contains(".gitignore"))
        XCTAssertFalse(index.contains("src"))
        XCTAssertFalse(index.contains("ignored.log"))
        XCTAssertFalse(index.contains("target/blob.bin"))
        XCTAssertEqual(index.len, 4)
        XCTAssertEqual(index.queryAt("mrs", limit: 1, nowMs: 0)[0].display, "src/main.rs")
    }

    // core/crates/search/src/finder.rs::sync_with_file_tree_tracks_rescans
    func testSyncWithFileTreeTracksRescans() throws {
        let root = try fixture("sync-tree")
        try write(root, "src/a.rs", "x")
        try write(root, "src/b.rs", "x")
        let options = scanOptions()
        var tree = try FileTree.scan(root: root, options: options)
        var index = FinderIndex(fileTree: tree, config: .default)
        index.recordAccess("src/a.rs", atMs: 9_000)
        try write(root, "src/c.rs", "x")
        try FileManager.default.removeItem(atPath: root + "/src/b.rs")
        _ = try tree.rescanDir("src", options: options)
        let report = index.syncWithFileTree(tree)
        XCTAssertEqual(report, SyncReport(added: 1, removed: 1))
        XCTAssertTrue(index.contains("src/c.rs"))
        XCTAssertFalse(index.contains("src/b.rs"))
        XCTAssertEqual(index.entry("src/a.rs")?.lastAccessMs, 9_000)
    }

    // core/crates/search/src/finder.rs::non_utf8_paths_index_and_match_lossily
    func testNonUTF8PathsIndexAndMatchLossily() {
        // Swift strings are UTF-8 only, so the OS-level invalid-byte path is
        // represented by its replacement-character form (the same lossy
        // display Rust produces); indexing and matching behave identically.
        let weird = "src/f\u{FFFD}.rs"
        var index = FinderIndex()
        XCTAssertTrue(index.add(weird))
        let entry = index.entry(weird)
        XCTAssertEqual(entry?.path, weird)
        XCTAssertEqual(entry?.display, weird)
        let hits = index.queryAt("rs", limit: 1, nowMs: 0)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].path, weird)
    }

    // core/crates/search/src/finder.rs::ops_match_model
    func testOpsMatchModelProperty() {
        let pool = FinderModel.pool
        let harness = PropertyHarness(seed: 0x0F0F, runs: 32)
        harness.check(
            { (rng: inout SplitMix64) -> [FinderModelOp] in
                let count = rng.nextInt(upperBound: 25)
                return (0..<count).map { _ in
                    let kind = rng.nextInt(upperBound: 7)
                    let a = rng.nextInt(upperBound: pool.count)
                    let b = rng.nextInt(upperBound: pool.count)
                    let at = 1_000 + UInt64(rng.nextInt(upperBound: 4)) * 1_000
                    let flag = rng.bool()
                    switch kind {
                    case 0: return .add(a)
                    case 1: return .remove(a)
                    case 2: return .rename(a, b)
                    case 3: return .removeUnder(a)
                    case 4: return .access(a, at)
                    case 5: return .setOpen(a, flag, at)
                    default: return .renameUnder(a, b)
                    }
                }
            },
            { (ops: [FinderModelOp]) in
                var index = FinderIndex(paths: pool, config: .default)
                var model = FinderModel()
                model.present = Set(pool)
                for op in ops {
                    switch op {
                    case .add(let i): index.add(pool[i])
                    case .remove(let i): index.remove(pool[i])
                    case .rename(let a, let b): index.rename(pool[a], pool[b])
                    case .removeUnder(let i): index.removeUnder(pool[i])
                    case .renameUnder(let a, let b): index.renameUnder(pool[a], pool[b])
                    case .access(let i, let at): index.recordAccess(pool[i], atMs: at)
                    case .setOpen(let i, let flag, let at): index.setOpen(pool[i], flag, atMs: at)
                    }
                    model.apply(op)
                }
                XCTAssertEqual(Set(index.paths), model.present)
                XCTAssertEqual(index.len, model.present.count)
                for path in model.present {
                    let entry = index.entry(path)
                    XCTAssertNotNil(entry)
                    let touch = model.touches[path] ?? FinderTouchModel()
                    XCTAssertEqual(entry?.lastAccessMs, touch.lastAccessMs, "lastAccess \(path)")
                    XCTAssertEqual(entry?.isOpen, touch.open, "open \(path)")
                    XCTAssertTrue(index.contains(path))
                }
            })
    }

    // core/crates/search/src/finder.rs::query_invariants
    func testQueryInvariantsProperty() {
        let pool = ["a.rs", "b.rs", "src/a.rs", "src/b.rs", "lib/c.rs", "x.txt"]
        let queryChars = Array("abmrsxAB/_\\.")
        let harness = PropertyHarness(seed: 0x9A11, runs: 64)
        harness.check(
            { rng in
                let seedPathCount = rng.nextInt(upperBound: pool.count + 1)
                let seedPaths = (0..<seedPathCount).map { _ in rng.nextInt(upperBound: pool.count) }
                let qlen = rng.nextInt(upperBound: 5)
                let query = String(
                    (0..<qlen).map { _ in queryChars[rng.nextInt(upperBound: queryChars.count)] })
                let limit = rng.nextInt(upperBound: 7)
                let touchCount = rng.nextInt(upperBound: 6)
                let touches = (0..<touchCount).map { _ -> (Int, UInt64, Bool) in
                    (
                        rng.nextInt(upperBound: pool.count), UInt64(rng.nextInt(upperBound: 4)),
                        rng.bool()
                    )
                }
                return (seedPaths, query, limit, touches)
            },
            { (seedPaths, query, limit, touches) in
                var index = FinderIndex()
                var seen = Set<Int>()
                for i in seedPaths where seen.insert(i).inserted { index.add(pool[i]) }
                for (i, t, open) in touches {
                    index.recordAccess(pool[i], atMs: 1_000 + t * 7_000)
                    if open { index.setOpen(pool[i], true, atMs: 1_000 + t * 7_000 + 1) }
                }
                let now: UInt64 = 50_000
                let hits = index.queryAt(query, limit: limit, nowMs: now)
                let matching = index.allEntries.filter { fuzzyMatch(query, $0.display) != nil }
                XCTAssertEqual(hits.count, min(limit, matching.count))
                var prev: FinderHit?
                for hit in hits {
                    let entry = index.entry(hit.path)
                    XCTAssertNotNil(entry)
                    XCTAssertEqual(hit.indices, fuzzyMatch(query, hit.display)?.indices ?? [])
                    XCTAssertEqual(hit.fuzzyScore, fuzzyMatch(query, hit.display)?.score)
                    XCTAssertEqual(hit.score, hit.fuzzyScore + hit.boost)
                    if let p = prev {
                        XCTAssertGreaterThanOrEqual(p.score, hit.score)
                    }
                    prev = hit
                }
                if hits.count == matching.count {
                    let hitPaths = Set(hits.map(\.path))
                    let matchPaths = Set(matching.map(\.path))
                    XCTAssertEqual(hitPaths, matchPaths)
                }
            })
    }

    // MARK: - Fuzzy

    // core/crates/search/src/fuzzy.rs::top_k_invariants
    func testTopKInvariantsProperty() {
        let alphabet = Array("abmrsAB/_.\\ ")
        let harness = PropertyHarness(seed: 0xF022, runs: 96)
        harness.check(
            { rng in
                func randString(_ maxLen: Int) -> String {
                    let n = rng.nextInt(upperBound: maxLen + 1)
                    return String(
                        (0..<n).map { _ in alphabet[rng.nextInt(upperBound: alphabet.count)] })
                }
                let query = randString(4)
                let count = rng.nextInt(upperBound: 9)
                let candidates = (0..<count).map { _ in randString(5) }
                let k = rng.nextInt(upperBound: 5)
                return (query, candidates, k)
            },
            { (query, candidates, k) in
                let hits = fuzzyTopK(query, candidates, k)
                XCTAssertLessThanOrEqual(hits.count, k)
                for i in 0..<max(0, hits.count - 1) {
                    let a = hits[i]
                    let b = hits[i + 1]
                    XCTAssertTrue(a.score > b.score || (a.score == b.score && a.index < b.index))
                }
                for hit in hits {
                    XCTAssertEqual(hit.candidate, candidates[hit.index])
                    XCTAssertEqual(hit.score, fuzzyMatch(query, hit.candidate)?.score)
                    XCTAssertEqual(hit.indices.count, query.count)
                }
                if hits.count == k && k > 0 {
                    let worst = hits.last!.score
                    let worstIndex = hits.last!.index
                    let returned = Set(hits.map(\.index))
                    for (i, cand) in candidates.enumerated() where !returned.contains(i) {
                        if let m = fuzzyMatch(query, cand) {
                            XCTAssertTrue(
                                m.score < worst || (m.score == worst && i > worstIndex),
                                "non-returned \(cand) beats worst hit")
                        }
                    }
                }
            })
    }

    // MARK: - Project search

    // core/crates/search/src/project.rs::empty_regex_matches_never_split_a_char
    func testEmptyRegexNeverSplitsChar() throws {
        let root = try fixture("empty-regex")
        try write(root, "a.txt", "\u{e9}\u{1F600}x\n")
        let (matches, _) = try collect(root, .regex("\\n?"))
        XCTAssertFalse(matches.isEmpty)
        for matched in matches {
            for range in matched.ranges {
                XCTAssertNotNil(matched.matchedText(range), "boundary \(range)")
            }
        }
    }

    // core/crates/search/src/project.rs::streaming_single_thread_matches_sequential_order
    func testStreamingSingleThreadMatchesSequentialOrder() throws {
        let root = try fixture("stream-seq")
        try write(root, "b.txt", "needle\n")
        try write(root, "a.txt", "needle\nneedle\n")
        let stream = try searchStreaming(root: root, options: .literal("needle").withThreads(1))
        var streamed: [SearchMatch] = []
        while let m = stream.next() { streamed.append(m) }
        _ = try stream.join().get()
        let (sequential, _) = try collect(root, .literal("needle"))
        XCTAssertEqual(streamed, sequential)
    }

    // core/crates/search/src/project.rs::collect_matches_parallel_equals_sequential
    func testCollectMatchesParallelEqualsSequential() throws {
        let root = try fixture("parallel-seq")
        for dir in 0..<6 {
            for file in 0..<10 {
                try write(root, "dir\(dir)/sub/file\(file).txt", "needle\nnope\nx needle y\n")
            }
        }
        try write(root, "top.txt", "needle needle\n")
        let parallel = try collect(root, .literal("needle").withCase(.sensitive))
        let sequential = try collect(root, .literal("needle").withCase(.sensitive).withThreads(1))
        XCTAssertEqual(parallel.0, sequential.0)
        XCTAssertEqual(parallel.1, sequential.1)
        XCTAssertEqual(parallel.1.filesWithMatches, 61)
    }

    // core/crates/search/src/project.rs::symlinked_directories_follow_follow_links
    func testSymlinkedDirectoriesFollowLinks() throws {
        let root = try fixture("symlink-root")
        let outside = try fixture("symlink-outside")
        try write(outside, "outside.txt", "needle\n")
        try FileManager.default.createSymbolicLink(
            atPath: root + "/linked", withDestinationPath: outside)
        try write(root, "real.txt", "needle\n")
        let (matches, _) = try collect(root, .literal("needle"))
        XCTAssertEqual(relPaths(root, matches), ["real.txt"])
        var options = SearchOptions.literal("needle")
        options.followLinks = true
        let (followed, _) = try collect(root, options)
        XCTAssertTrue(relPaths(root, followed).contains("linked/outside.txt"))
    }

    // core/crates/search/src/project.rs::matched_text_rejects_non_boundary_out_of_bounds_and_reversed_ranges
    func testMatchedTextRejectsHostileRanges() {
        let matched = SearchMatch(path: "f.txt", lineNumber: 1, line: "\u{e9}xy", ranges: [])
        XCTAssertNil(matched.firstRange)
        XCTAssertEqual(matched.matchedText(MatchRange.new(0, 2)), "\u{e9}")
        XCTAssertNil(matched.matchedText(MatchRange.new(0, 1)))
        XCTAssertNil(matched.matchedText(MatchRange.new(1, 2)))
        XCTAssertNil(matched.matchedText(MatchRange.new(2, 1)))
        XCTAssertNil(matched.matchedText(MatchRange.new(0, 99)))
        XCTAssertEqual(matched.matchedText(MatchRange.new(3, 3)), "")
        XCTAssertNil(matched.matchedText(MatchRange.new(5, 5)))
        XCTAssertEqual(MatchRange.new(5, 2).len, 0)
        XCTAssertTrue(MatchRange.new(4, 4).isEmpty)
    }

    // core/crates/search/src/project.rs::cancellation_token_clones_share_one_flag
    func testCancellationTokenSharesFlag() {
        let token = CancellationToken()
        let shared = token
        XCTAssertFalse(token.isCancelled)
        shared.cancel()
        XCTAssertTrue(token.isCancelled)
        XCTAssertTrue(shared.isCancelled)
        token.cancel()
        XCTAssertTrue(token.isCancelled)
        XCTAssertFalse(CancellationToken().isCancelled)
    }

    // core/crates/search/src/project.rs::search_options_defaults_and_builder_accumulation
    func testSearchOptionsDefaultsAndBuilderAccumulation() {
        let options = SearchOptions.literal("needle")
        XCTAssertEqual(options.kind, .literal)
        XCTAssertEqual(options.caseSensitivity, .smart)
        XCTAssertFalse(options.wholeWord)
        XCTAssertTrue(options.includeGlobs.isEmpty)
        XCTAssertTrue(options.excludeGlobs.isEmpty)
        XCTAssertNil(options.maxResults)
        XCTAssertFalse(options.followLinks)
        XCTAssertFalse(options.searchHidden)
        XCTAssertTrue(options.respectIgnore)
        XCTAssertEqual(options.threads, 0)
        XCTAssertEqual(SearchOptions.regex("x").kind, .regex)
        let built = SearchOptions.literal("x")
            .withCase(.sensitive)
            .withWholeWord(true)
            .withIncludeGlob("*.rs")
            .withIncludeGlob("*.txt")
            .withExcludeGlob("target/**")
            .withMaxResults(7)
            .withThreads(3)
        XCTAssertEqual(built.caseSensitivity, .sensitive)
        XCTAssertTrue(built.wholeWord)
        XCTAssertEqual(built.includeGlobs, ["*.rs", "*.txt"])
        XCTAssertEqual(built.excludeGlobs, ["target/**"])
        XCTAssertEqual(built.maxResults, 7)
        XCTAssertEqual(built.threads, 3)
    }

    // core/crates/search/src/project.rs::search_error_display_and_source
    func testSearchErrorDisplay() {
        XCTAssertEqual(SearchError.emptyPattern.description, "search pattern is empty")
        XCTAssertEqual(SearchError.invalidRegex("boom").description, "invalid search pattern: boom")
        XCTAssertEqual(
            SearchError.invalidGlob(pattern: "[", message: "bad").description,
            "invalid glob \"[\": bad")
        XCTAssertEqual(
            SearchError.rootNotFound("/nope").description,
            "search root does not exist: /nope")
        XCTAssertEqual(SearchError.io("missing").description, "search I/O error: missing")
        // Swift Error has no std::error::Error::source equivalent; these
        // leaf errors carry no underlying error by construction.
        XCTAssertEqual(SearchError.emptyPattern, .emptyPattern)
        XCTAssertEqual(SearchError.rootNotFound("/nope"), .rootNotFound("/nope"))
    }

    // core/crates/search/src/project.rs::replace_preview_template_edges_and_fallback
    func testReplacePreviewTemplateEdgesAndFallback() throws {
        let matches = [
            SearchMatch(
                path: "a.txt", lineNumber: 1, line: "user@example.com",
                ranges: [MatchRange.new(0, 16)])
        ]
        let options = SearchOptions.regex("(\\w+)@example\\.com")
        func replaced(_ template: String) throws -> String {
            try previewReplaceWithOptions(matches, options: options, replacement: template)
                .files[0].lines[0].replaced
        }
        XCTAssertEqual(try replaced("$nope|X"), "|X")
        XCTAssertEqual(try replaced("${nope}|X"), "|X")
        XCTAssertEqual(try replaced("$2|X"), "|X")
        XCTAssertEqual(try replaced("${1}x"), "userx")
        XCTAssertEqual(try replaced("$1x"), "")
        XCTAssertEqual(try replaced(""), "")
        XCTAssertEqual(
            try previewReplaceWithOptions(matches, options: options, replacement: "").totalMatches,
            1)

        let named = SearchOptions.regex("(?P<user>\\w+)@example\\.com")
        for template in ["$user@x", "${user}@x"] {
            let preview = try previewReplaceWithOptions(
                matches, options: named, replacement: template)
            XCTAssertEqual(preview.files[0].lines[0].replaced, "user@x", template)
        }
        let partial = [
            SearchMatch(
                path: "a.txt", lineNumber: 1, line: "user@example.com",
                ranges: [MatchRange.new(0, 4)])
        ]
        let preview = try previewReplaceWithOptions(
            partial, options: options, replacement: "$1@kestrel.dev")
        XCTAssertEqual(preview.files[0].lines[0].replaced, "$1@kestrel.dev@example.com")
        XCTAssertThrowsError(
            try previewReplaceWithOptions(matches, options: .regex("("), replacement: "x")
        ) { e in
            guard case .invalidRegex = (e as? SearchError) else { return XCTFail("\(e)") }
        }
    }

    // core/crates/search/src/project.rs::replace_preview_interleaved_input_keeps_first_seen_file_order
    func testReplacePreviewInterleavedFirstSeenOrder() {
        func mk(_ path: String, _ lineNumber: UInt64, _ line: String) -> SearchMatch {
            SearchMatch(
                path: path, lineNumber: lineNumber, line: line,
                ranges: [MatchRange.new(0, 6)])
        }
        let matches = [
            mk("b.txt", 2, "needle2"), mk("a.txt", 1, "needle1"), mk("b.txt", 1, "needle1"),
        ]
        let preview = previewReplace(matches, replacement: "hay")
        XCTAssertEqual(preview.totalFiles, 2)
        XCTAssertEqual(preview.totalMatches, 3)
        XCTAssertEqual(preview.files.map(\.path), ["b.txt", "a.txt"])
        XCTAssertEqual(preview.files[0].lines.map(\.lineNumber), [1, 2])
        XCTAssertEqual(preview.files[0].lines[0].replaced, "hay1")
        XCTAssertEqual(preview.files[0].lines[1].replaced, "hay2")
    }

    // core/crates/search/src/project.rs::max_results_zero_delivers_nothing_and_truncates
    func testMaxResultsZeroDeliversNothingAndTruncates() throws {
        let root = try fixture("max-zero")
        try write(root, "a.txt", "needle\nneedle\n")
        let (matches, stats) = try collect(root, .literal("needle").withMaxResults(0))
        XCTAssertTrue(matches.isEmpty)
        XCTAssertEqual(stats.matchedLines, 0)
        XCTAssertEqual(stats.totalMatches, 0)
        XCTAssertTrue(stats.truncated)
    }

    // core/crates/search/src/project.rs::whole_word_is_unicode_aware
    func testWholeWordIsUnicodeAware() throws {
        let root = try fixture("unicode-word")
        try write(root, "a.txt", "caf\u{e9}x caf\u{e9} xcaf\u{e9} caf\u{e9}.\n")
        let (matches, _) = try collect(
            root, .literal("caf\u{e9}").withCase(.sensitive).withWholeWord(true))
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].ranges, [MatchRange.new(7, 12), MatchRange.new(20, 25)])
        for range in matches[0].ranges {
            XCTAssertEqual(matches[0].matchedText(range), "caf\u{e9}")
        }
    }

    // core/crates/search/src/project.rs::last_line_without_newline_is_searched
    func testLastLineWithoutNewlineIsSearched() throws {
        let root = try fixture("last-line")
        try write(root, "a.txt", "first\nlast needle")
        let (matches, _) = try collect(root, .literal("needle").withCase(.sensitive))
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].lineNumber, 2)
        XCTAssertEqual(matches[0].line, "last needle")
        XCTAssertEqual(matches[0].ranges, [MatchRange.new(5, 11)])
    }

    // core/crates/search/src/project.rs::smart_case_property
    func testSmartCaseProperty() {
        let harness = PropertyHarness(seed: 0xC45E, runs: 128)
        harness.check(
            { rng in
                let scalars: [Unicode.Scalar] =
                    Array("abcXYZ09 _".unicodeScalars) + [
                        Unicode.Scalar(0xE9)!, Unicode.Scalar(0xC4)!,
                    ]
                let len = rng.nextInt(upperBound: 33)
                var out = String.UnicodeScalarView()
                for _ in 0..<len { out.append(scalars[rng.nextInt(upperBound: scalars.count)]) }
                return String(out)
            },
            { pattern in
                let smart = CaseSensitivity.smart.isInsensitiveFor(pattern)
                XCTAssertEqual(
                    smart, !pattern.unicodeScalars.contains { $0.properties.isUppercase })
                XCTAssertFalse(CaseSensitivity.sensitive.isInsensitiveFor(pattern))
                XCTAssertTrue(CaseSensitivity.insensitive.isInsensitiveFor(pattern))
            })
    }

    // core/crates/search/src/project.rs::match_range_len_property
    func testMatchRangeLenProperty() {
        let harness = PropertyHarness(seed: 0x1E4, runs: 128)
        harness.check(
            { rng in
                (rng.nextInt(upperBound: 1000), rng.nextInt(upperBound: 1000))
            },
            { (start, len) in
                let range = MatchRange.new(start, start + len)
                XCTAssertEqual(range.len, len)
                XCTAssertEqual(range.isEmpty, len == 0)
            })
    }

    // core/crates/search/src/project.rs::preview_replace_splices_ranges_property
    func testPreviewReplaceSplicesRangesProperty() {
        let segChars = Array("abcdefghijklmnopqrstuvwxyz ")
        let harness = PropertyHarness(seed: 0x5A11, runs: 96)
        harness.check(
            { rng in
                let segCount = rng.nextInt(upperBound: 9)
                let segments = (0..<segCount).map { _ -> (String, Bool) in
                    let len = rng.nextInt(upperBound: 6)
                    let s = String(
                        (0..<len).map { _ in segChars[rng.nextInt(upperBound: segChars.count)] })
                    return (s, rng.bool())
                }
                let rlen = rng.nextInt(upperBound: 5)
                let replacement = String((0..<rlen).map { _ in rng.bool() ? "x" : "$" })
                return (segments, replacement)
            },
            { (segments, replacement) in
                let line = segments.map(\.0).joined()
                var ranges: [MatchRange] = []
                var offset = 0
                for (segment, take) in segments {
                    if take { ranges.append(MatchRange.new(offset, offset + segment.count)) }
                    offset += segment.count
                }
                let matches = [
                    SearchMatch(path: "f.txt", lineNumber: 1, line: line, ranges: ranges)
                ]
                let preview = previewReplace(matches, replacement: replacement)
                var expected = ""
                var cursor = 0
                let chars = Array(line)
                for range in ranges {
                    expected += String(chars[cursor..<range.start])
                    expected += replacement
                    cursor = range.end
                }
                expected += String(chars[cursor...])
                XCTAssertEqual(preview.files[0].lines[0].replaced, expected)
                XCTAssertEqual(preview.totalMatches, ranges.count)
            })
    }

    // core/crates/search/src/project.rs::search_ranges_always_slice_to_the_pattern_property
    func testSearchRangesAlwaysSliceToPatternProperty() throws {
        let words = ["alpha", "beta", "needle", "x"]
        let root = try fixture("range-slice")
        let harness = PropertyHarness(seed: 0x5E4C, runs: 48)
        try harness.check(
            { rng in
                let count = 1 + rng.nextInt(upperBound: 12)
                return (0..<count).map { _ in words[rng.nextInt(upperBound: words.count)] }
            },
            { ws in
                let line = ws.joined(separator: " ")
                _ = try write(root, "f.txt", "\(line)\n")
                let (matches, _) = try collect(root, .literal("needle").withCase(.sensitive))
                for m in matches {
                    XCTAssertEqual(m.lineNumber, 1)
                    var prevEnd = 0
                    for range in m.ranges {
                        XCTAssertGreaterThanOrEqual(range.start, prevEnd)
                        XCTAssertEqual(m.matchedText(range), "needle")
                        prevEnd = range.end
                    }
                }
                let expected = ws.filter { $0 == "needle" }.count
                XCTAssertEqual(matches.reduce(0) { $0 + $1.ranges.count }, expected)
            })
    }
}
