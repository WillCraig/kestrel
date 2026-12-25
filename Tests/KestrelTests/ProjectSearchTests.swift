import XCTest

@testable import Kestrel

/// Issue #37: project-wide search — the local walk transport,
/// glob filtering, the replace planner (preview == apply), the
/// panel view model, and the remote session transport.
/// Fixtures are real temp files because the local transport is a
/// filesystem walk; no XCUITests tonight per the task rules.
final class ProjectSearchTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-project-search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        try write("solve = None\n\ndef solve():\n    return 1\n\nsolve()\n", to: "a.py")
        try write("Solve = 1\nsolve()\n", to: "sub/b.py")
        try write("solve solve solved\n", to: "notes.md")
        // Binary: contains a NUL before the query text — skipped.
        var binary = Data([0x00, 0x01, 0x02])
        binary.append(Data("solve".utf8))
        try binary.write(to: root.appendingPathComponent("blob.bin"))
        // Hidden and generated trees the walk must skip.
        try write("solve\n", to: ".git/config")
        try write("solve\n", to: "node_modules/pkg/index.js")
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        root = nil
        try super.tearDownWithError()
    }

    private func write(_ text: String, to relative: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func search(
        _ query: String, options: FindOptions = FindOptions(caseSensitive: false),
        glob: String? = nil, maxResults: Int = 1_000, root: URL? = nil
    ) -> ProjectSearchOutcome {
        let request = ProjectSearchRequest(
            query: query, root: (root ?? self.root).path, options: options,
            glob: glob, maxResults: maxResults)
        let outcomeBox = OutcomeBox()
        let finished = expectation(description: "search finished for \(query)")
        _ = LocalProjectSearchTransport().search(
            request,
            onHit: { _ in },
            onCompletion: { completion in
                outcomeBox.set(completion)
                finished.fulfill()
            })
        wait(for: [finished], timeout: 10)
        guard case .finished(let outcome) = outcomeBox.value else {
            XCTFail("expected finished, got \(String(describing: outcomeBox.value))")
            return ProjectSearchOutcome(groups: [], totalMatches: 0, truncated: false, filesSearched: 0)
        }
        return outcome
    }

    /// Thread-safe completion capture for the async transport.
    private final class OutcomeBox {
        private let lock = NSLock()
        private var stored: ProjectSearchCompletion?
        var value: ProjectSearchCompletion? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func set(_ completion: ProjectSearchCompletion) {
            lock.lock()
            stored = completion
            lock.unlock()
        }
    }

    /// Thread-safe streamed-hit capture for the async transport.
    private final class HitsBox {
        private let lock = NSLock()
        private var stored: [ProjectSearchHit] = []
        var value: [ProjectSearchHit] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func append(_ hit: ProjectSearchHit) {
            lock.lock()
            stored.append(hit)
            lock.unlock()
        }
    }

    // MARK: - Local transport

    func testLocalSearchFindsAcrossFilesGroupedAndSorted() {
        let outcome = search("solve")
        // a.py: lines 1, 3, 5 → 3. sub/b.py: Solve + solve → 2.
        // notes.md: "solve solve solved" → 3 (not whole-word).
        XCTAssertEqual(outcome.totalMatches, 8)
        XCTAssertEqual(outcome.groups.map(\.relativePath), ["a.py", "notes.md", "sub/b.py"])
        XCTAssertEqual(outcome.groups.map(\.matchCount), [3, 3, 2])
        XCTAssertFalse(outcome.truncated)
        // blob.bin (binary), .git and node_modules are not searched.
        XCTAssertEqual(outcome.filesSearched, 3)

        let aHit = outcome.groups[0].hits[0]
        XCTAssertEqual(aHit.line, 1)
        XCTAssertEqual(aHit.column, 1)
        XCTAssertEqual(aHit.lineText, "solve = None")
        XCTAssertEqual(aHit.matchRangeInLine, 0..<5)
        let bCapital = outcome.groups[2].hits[0]
        XCTAssertEqual(bCapital.lineText, "Solve = 1")
        XCTAssertEqual(bCapital.matchRangeInLine, 0..<5)
    }

    func testLocalSearchCaseSensitiveAndWholeWord() {
        let sensitive = search("solve", options: FindOptions(caseSensitive: true))
        XCTAssertEqual(sensitive.totalMatches, 7, "Solve (capital) drops out")

        let whole = search(
            "solve", options: FindOptions(caseSensitive: false, wholeWord: true))
        // a.py 3 ("solve" ×2 lines + def line... "def solve():" is a
        // word match, "solve()" twice → 3), b.py 2, notes.md 2
        // ("solved" excluded by whole-word).
        XCTAssertEqual(whole.totalMatches, 7)
        let notes = whole.groups.first { $0.relativePath == "notes.md" }
        XCTAssertEqual(notes?.matchCount, 2)
    }

    func testLocalSearchRegex() {
        let outcome = search(
            "\\bsolve\\(\\)", options: FindOptions(caseSensitive: true, useRegex: true))
        // a.py: "def solve():" + "solve()" → 2; b.py "solve()" → 1.
        XCTAssertEqual(outcome.totalMatches, 3)
    }

    func testLocalSearchInvalidRegexFails() {
        for query in ["[", "(?=a)", "(?<=a)b", "(a)\\1"] {
            let request = ProjectSearchRequest(
                query: query, root: root.path, options: FindOptions(useRegex: true))
            let box = OutcomeBox()
            let done = expectation(description: "invalid regex completion \(query)")
            _ = LocalProjectSearchTransport().search(
                request, onHit: { _ in },
                onCompletion: { box.set($0); done.fulfill() })
            wait(for: [done], timeout: 5)
            guard case .failed(let message) = box.value else {
                return XCTFail("expected failed for \(query), got \(String(describing: box.value))")
            }
            XCTAssertTrue(message.contains("Invalid regular expression"), "\(query): \(message)")
            XCTAssertThrowsError(try ProjectSearchReplacer.replacedLine(
                "ab", query: query, replacement: "x",
                options: FindOptions(useRegex: true)), query) { error in
                guard case FindError.invalidRegex = error else {
                    return XCTFail("expected invalidRegex for \(query), got \(error)")
                }
            }
        }
    }

    func testLocalSearchGlobFilter() {
        let pyOnly = search("solve", glob: "*.py")
        XCTAssertEqual(pyOnly.groups.map(\.relativePath), ["a.py", "sub/b.py"])

        let subOnly = search("solve", glob: "sub/**")
        XCTAssertEqual(subOnly.groups.map(\.relativePath), ["sub/b.py"])
        XCTAssertEqual(subOnly.totalMatches, 2)
    }

    func testLocalSearchTruncatesAtMaxResults() {
        let outcome = search("solve", maxResults: 2)
        XCTAssertTrue(outcome.truncated)
        XCTAssertEqual(outcome.totalMatches, 2)
    }

    func testLocalSearchEmptyRootFinishesEmpty() {
        let request = ProjectSearchRequest(
            query: "solve", root: "", options: FindOptions())
        let box = OutcomeBox()
        let done = expectation(description: "empty root completion")
        _ = LocalProjectSearchTransport().search(
            request, onHit: { _ in },
            onCompletion: { box.set($0); done.fulfill() })
        wait(for: [done], timeout: 5)
        guard case .finished(let outcome) = box.value else {
            return XCTFail("expected finished, got \(String(describing: box.value))")
        }
        XCTAssertEqual(outcome.totalMatches, 0)
    }

    // MARK: - Include globs (KestrelSearch)

    /// Creates an isolated file tree for include-glob / parity tests.
    private func makeTree(
        _ files: [(String, String)]
    ) throws -> URL {
        let tree = FileManager.default.temporaryDirectory
            .appendingPathComponent("kestrel-search-tree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        for (relative, text) in files {
            let url = tree.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return tree
    }

    func testIncludeGlobPatternsLimitSearchedFiles() throws {
        let tree = try makeTree([
            ("day-01.py", "needle\n"),
            ("day-1.py", "needle\n"),
            ("notes.md", "needle\n"),
            ("sub/day-01.py", "needle\n"),
            ("src/a/b.py", "needle\n"),
            ("src/b.py", "needle\n"),
            ("src/x.py", "needle\n"),
            ("lib/b.py", "needle\n"),
            ("a/b/c.txt", "needle\n"),
            ("a/b/d/c.txt", "needle\n"),
            ("exact.txt", "needle\n"),
            ("exact.txt.bak", "needle\n"),
        ])
        defer { try? FileManager.default.removeItem(at: tree) }
        let cases: [(pattern: String, expected: [String])] = [
            ("day-??.py", ["day-01.py", "sub/day-01.py"]),
            ("src/**/*.py", ["src/a/b.py", "src/b.py", "src/x.py"]),
            ("sub/**", ["sub/day-01.py"]),
            ("a/*/c.txt", ["a/b/c.txt"]),
            ("/src/*.py", ["src/b.py", "src/x.py"]),
            ("**/*.py", [
                "day-01.py", "day-1.py", "lib/b.py", "src/a/b.py", "src/b.py",
                "src/x.py", "sub/day-01.py",
            ]),
            ("*.py", [
                "day-01.py", "day-1.py", "lib/b.py", "src/a/b.py", "src/b.py",
                "src/x.py", "sub/day-01.py",
            ]),
            ("exact.txt", ["exact.txt"]),
        ]
        for testCase in cases {
            let outcome = search("needle", glob: testCase.pattern, root: tree)
            XCTAssertEqual(
                outcome.groups.map(\.relativePath), testCase.expected.sorted(),
                "include glob \(testCase.pattern)")
            XCTAssertEqual(
                outcome.totalMatches, testCase.expected.count, testCase.pattern)
            XCTAssertEqual(
                outcome.filesSearched, testCase.expected.count,
                "include glob \(testCase.pattern) limits files searched")
        }
    }

    @MainActor
    func testInFileFindAndProjectSearchAgreeAcrossModes() throws {
        let content = "Café cafe CAFE\nfoo_bar foo\nx=1 y=22\nabc12 def345\nide café\n"
        let tree = try makeTree([("parity.txt", content)])
        defer { try? FileManager.default.removeItem(at: tree) }
        let document = NativeEditorDocument(path: "parity.txt", text: content, baseline: .currentText)
        let lines = EditorFrameBuilder().splitLines(content)
        let cases: [(query: String, options: FindOptions)] = [
            ("foo", FindOptions(caseSensitive: false)),
            ("foo", FindOptions(caseSensitive: true)),
            ("foo", FindOptions(caseSensitive: false, wholeWord: true)),
            ("café", FindOptions(caseSensitive: false)),
            ("[a-z]+\\d+", FindOptions(caseSensitive: true, useRegex: true)),
            ("\\w+", FindOptions(caseSensitive: false, useRegex: true)),
            ("foo", FindOptions(caseSensitive: false, wholeWord: true, useRegex: true)),
        ]
        for testCase in cases {
            let inFile = try document.findMatches(
                query: testCase.query, options: testCase.options)
            let outcome = search(
                testCase.query, options: testCase.options, root: tree)
            let hits = outcome.groups.first?.hits ?? []
            XCTAssertEqual(hits.count, inFile.count, "\(testCase)")
            XCTAssertEqual(outcome.groups.map(\.relativePath), ["parity.txt"], "\(testCase)")
            for (hit, match) in zip(hits, inFile) {
                XCTAssertEqual(hit.line, match.line + 1, "\(testCase)")
                XCTAssertEqual(hit.column, match.column + 1, "\(testCase)")
                let lineInfo = lines[match.line]
                let localRange = (match.range.lowerBound - lineInfo.startCharIndex)..<(match.range.upperBound - lineInfo.startCharIndex)
                XCTAssertEqual(hit.lineText, lineInfo.text, "\(testCase)")
                XCTAssertEqual(hit.matchRangeInLine, localRange, "\(testCase)")
                XCTAssertEqual(
                    String(hit.lineText.dropFirst(localRange.lowerBound).prefix(localRange.count)),
                    match.matchedText, "\(testCase)")
            }
        }
    }

    // MARK: - Replace planner

    func testReplacedLineAndContentAgreeWithPreview() throws {
        let outcome = search("solve")
        let group = outcome.groups.first { $0.relativePath == "a.py" }
        XCTAssertNotNil(group)
        let original = "solve = None\n\ndef solve():\n    return 1\n\nsolve()\n"
        let planned = try ProjectSearchReplacer.replacedContent(
            original: original, group: group!,
            query: "solve", replacement: "answer", options: FindOptions(caseSensitive: false))
        XCTAssertEqual(planned.count, 3)
        XCTAssertEqual(
            planned.text,
            "answer = None\n\ndef answer():\n    return 1\n\nanswer()\n")

        let previews = try ProjectSearchReplacer.previewFiles(
            groups: outcome.groups, query: "solve", replacement: "answer",
            options: FindOptions(caseSensitive: false))
        let aPreview = previews.first { $0.relativePath == "a.py" }
        XCTAssertEqual(aPreview?.replacementCount, 3)
        XCTAssertEqual(aPreview?.lineChanges.count, 3)
        XCTAssertEqual(aPreview?.lineChanges.first?.oldLine, "solve = None")
        XCTAssertEqual(aPreview?.lineChanges.first?.newLine, "answer = None")
        // notes.md whole line is one change with 3 replacements.
        let notesPreview = previews.first { $0.relativePath == "notes.md" }
        XCTAssertEqual(notesPreview?.lineChanges.first?.newLine, "answer answer answerd")
    }

    func testReplacedContentRegexCapturesAndCRLF() throws {
        let outcome = search("\\w+\\(\\)", options: FindOptions(caseSensitive: true, useRegex: true))
        let group = outcome.groups.first { $0.relativePath == "a.py" }
        XCTAssertNotNil(group)
        // Same six lines as the a.py fixture, with CRLF endings.
        let original = "solve = None\r\n\r\ndef solve():\r\n    return 1\r\n\r\nsolve()\r\n"
        let planned = try ProjectSearchReplacer.replacedContent(
            original: original, group: group!,
            query: "(\\w+)\\(\\)", replacement: "$1()!", options: FindOptions(caseSensitive: true, useRegex: true))
        XCTAssertEqual(planned.count, 2)
        XCTAssertTrue(planned.text.contains("def solve()!:"), planned.text)
        XCTAssertTrue(planned.text.contains("solve()!\r\n"), planned.text)
        XCTAssertTrue(planned.text.contains("\r\n"), "CRLF line endings preserved")
    }

    func testProjectReplacePreviewMatchesActualWrites() throws {
        let files = [
            ("replace.py", "def solve(a):\n    return solve(a)\n# solve solve\n"),
            ("notes.md", "solve = 1\nsolved\nsolve\n"),
        ]
        let cases: [(query: String, replacement: String, options: FindOptions)] = [
            ("(\\w+)\\(([^)]*)\\)", "$1($2) /*$0*/",
             FindOptions(caseSensitive: true, useRegex: true)),
            ("solve", "answer", FindOptions(caseSensitive: false, wholeWord: true)),
            ("solve", "SOLVE", FindOptions(caseSensitive: true)),
        ]
        for testCase in cases {
            let tree = try makeTree(files)
            defer { try? FileManager.default.removeItem(at: tree) }
            let outcome = search(
                testCase.query, options: testCase.options, root: tree)
            XCTAssertFalse(outcome.groups.isEmpty, testCase.query)
            let previews = try ProjectSearchReplacer.previewFiles(
                groups: outcome.groups, query: testCase.query,
                replacement: testCase.replacement, options: testCase.options)
            var previewedCount = 0
            for group in outcome.groups {
                let preview = previews.first { $0.filePath == group.filePath }
                XCTAssertNotNil(preview, group.relativePath)
                let original = try String(contentsOfFile: group.filePath, encoding: .utf8)
                let planned = try ProjectSearchReplacer.replacedContent(
                    original: original, group: group, query: testCase.query,
                    replacement: testCase.replacement, options: testCase.options)
                XCTAssertEqual(planned.count, preview?.replacementCount, group.relativePath)
                previewedCount += preview?.replacementCount ?? 0
                XCTAssertTrue(
                    writeProjectFileText(planned.text, toPath: group.filePath),
                    group.relativePath)
                let written = try String(contentsOfFile: group.filePath, encoding: .utf8)
                XCTAssertEqual(written, planned.text, group.relativePath)
                // Every previewed line change is exactly what was written.
                let writtenLines = written.components(separatedBy: "\n")
                for change in preview?.lineChanges ?? [] {
                    XCTAssertLessThanOrEqual(change.line, writtenLines.count)
                    XCTAssertEqual(
                        writtenLines[change.line - 1], change.newLine,
                        "\(group.relativePath):\(change.line) preview != actual write")
                }
            }
            let totalPreviewed = previews.reduce(0) { $0 + $1.replacementCount }
            XCTAssertEqual(previewedCount, totalPreviewed)
            XCTAssertEqual(totalPreviewed, outcome.groups.reduce(0) { $0 + $1.matchCount },
                           "hit count equals preview/replace count")
        }
    }

    func testWriteProjectFileTextRoundTrip() throws {
        let url = root.appendingPathComponent("written.txt")
        XCTAssertTrue(writeProjectFileText("héllo\n", toPath: url.path))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "héllo\n")
        XCTAssertFalse(writeProjectFileText("x", toPath: "relative/path.txt"))
    }

    // MARK: - View model

    @MainActor
    func testViewModelStreamsGroupsPreviewsAndSupersedes() {
        let model = ProjectSearchViewModel()
        model.query = "solve"
        let transport = ScriptedSearchTransport()
        model.search(root: "/ws", transport: transport)
        // Scripted transport completes synchronously; the view
        // model hops completions to the main actor asynchronously.
        let drained = expectation(description: "model settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { drained.fulfill() }
        wait(for: [drained], timeout: 5)

        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.hits.count, 2)
        XCTAssertEqual(model.groups.map(\.relativePath), ["a.py", "b.py"])
        XCTAssertTrue(model.statusText.contains("2 matches in 2 files"), model.statusText)

        model.replacement = "answer"
        let preview = model.preview()
        XCTAssertNil(preview.error)
        XCTAssertEqual(preview.files.first?.lineChanges.first?.newLine, "answer()")

        // A second search supersedes the first generation.
        model.query = "other"
        model.search(root: "/ws", transport: transport)
        let drained2 = expectation(description: "model settled 2")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { drained2.fulfill() }
        wait(for: [drained2], timeout: 5)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests.last?.query, "other")
    }

    @MainActor
    func testViewModelDisconnectedRemoteSurfacesGuidance() async throws {
        // No session connected (no remote folder open): the panel
        // must fail with connect/open guidance, never fake hits.
        let session = RemoteWorkspaceSession()
        let model = ProjectSearchViewModel()
        model.query = "solve"
        let transport = RemoteWorkspaceSearchTransport(
            session: session, hostDisplayName: "devbox")
        model.search(root: "/remote/ws", transport: transport)
        // Transport and view-model completions hop through
        // MainActor tasks; poll until the failure lands.
        for _ in 0..<250 where model.errorMessage == nil && model.isSearching {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(model.isSearching)
        XCTAssertTrue(
            model.errorMessage?.contains("needs a remote workspace") == true,
            model.errorMessage ?? "nil")
        XCTAssertTrue(model.hits.isEmpty)
    }

    // MARK: - Remote session transport (scripted daemon)

    @MainActor
    func testRemoteSearchTransportStreamsDaemonHits() async throws {
        // Real session path: the scripted daemon answers the core
        // workspace protocol and its hits map onto the panel model
        // (host paths, workspace-relative display, local columns).
        let fake = ScriptedDaemonChannel(
            root: "/remote/ws",
            files: [
                "/remote/ws/Day01.java": "class Day01 {\n  // TODO parse input\n}\n",
                "/remote/ws/lib/Util.java": "final class Util {}\n// TODO helper\n",
            ],
            dirs: ["/remote/ws", "/remote/ws/lib"])
        let session = RemoteWorkspaceSession()
        let host = RemoteHost(name: "AoC Mac", host: "macbook.local",
                              username: "will", roots: ["/remote/ws"])
        await session.connect(host: host) { _, _ in fake }
        await session.openFolder(at: "/remote/ws")
        XCTAssertEqual(session.openWorkspace?.rootPath, "/remote/ws")

        let transport = RemoteWorkspaceSearchTransport(
            session: session, hostDisplayName: "AoC Mac")
        let request = ProjectSearchRequest(
            query: "TODO", root: "/remote/ws",
            options: FindOptions(caseSensitive: true), glob: nil, maxResults: 200)
        let box = OutcomeBox()
        let hitsBox = HitsBox()
        let done = expectation(description: "remote search finished")
        _ = transport.search(request,
                             onHit: { hitsBox.append($0) },
                             onCompletion: { box.set($0); done.fulfill() })
        await fulfillment(of: [done], timeout: 10)

        guard case .finished(let outcome) = box.value else {
            XCTFail("expected finished, got \(String(describing: box.value))")
            return
        }
        XCTAssertEqual(outcome.totalMatches, 2)
        XCTAssertEqual(hitsBox.value.count, 2)
        XCTAssertEqual(outcome.groups.map(\.relativePath), ["Day01.java", "lib/Util.java"])
        XCTAssertFalse(outcome.truncated)
        let day01 = outcome.groups.first { $0.relativePath == "Day01.java" }?.hits.first
        XCTAssertEqual(day01?.filePath, "/remote/ws/Day01.java")
        XCTAssertEqual(day01?.line, 2)
        // "  // TODO…" — TODO starts at Character 5 (column 6).
        XCTAssertEqual(day01?.column, 6)
        XCTAssertEqual(day01?.matchRangeInLine, 5..<9)
        XCTAssertEqual(day01?.lineText, "  // TODO parse input")
        session.disconnect()
    }
}

/// Synchronous transport replaying fixed hits, for view-model
/// tests (the local transport's async walk is covered directly).
private final class ScriptedSearchTransport: ProjectSearchTransport {
    private(set) var requests: [ProjectSearchRequest] = []

    func search(
        _ request: ProjectSearchRequest,
        onHit: @escaping (ProjectSearchHit) -> Void,
        onCompletion: @escaping (ProjectSearchCompletion) -> Void
    ) -> ProjectSearchCancellable {
        requests.append(request)
        let hits = [
            ProjectSearchHit(
                filePath: "/ws/a.py", relativePath: "a.py", line: 1, column: 1,
                lineText: "solve()", matchRangeInLine: 0..<5),
            ProjectSearchHit(
                filePath: "/ws/b.py", relativePath: "b.py", line: 2, column: 1,
                lineText: "solve()", matchRangeInLine: 0..<5),
        ]
        for hit in hits { onHit(hit) }
        onCompletion(.finished(ProjectSearchOutcome(
            groups: [], totalMatches: hits.count, truncated: false, filesSearched: 2)))
        return NullProjectSearchCancellable()
    }
}
