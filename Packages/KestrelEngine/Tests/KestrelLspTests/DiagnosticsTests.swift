import KestrelTestSupport
// Ported from core/crates/lsp/src/diagnostics.rs
import XCTest

@testable import KestrelLsp

final class DiagnosticsTests: XCTestCase {
    private func diag(
        _ sl: Int, _ sc: Int, _ el: Int, _ ec: Int,
        _ severity: DiagnosticSeverity? = nil,
        _ message: String
    ) -> Diagnostic {
        Diagnostic(range: range(sl, sc, el, ec), severity: severity, message: message)
    }

    private func messages(_ resolved: [ResolvedDiagnostic]) -> [String] {
        resolved.map { $0.diagnostic.message }
    }

    // core/crates/lsp/src/diagnostics.rs::utf16_ranges_convert_to_char_offsets
    func testUtf16RangesConvertToCharOffsets() {
        let buffer = Buffer(text: "a😀b\ncd")
        var store = DiagnosticsStore()
        let outcome = store.publish(
            "file:///a.txt",
            version: 1,
            diagnostics: [
                diag(0, 1, 0, 3, .error, "emoji"),
                diag(1, 1, 1, 2, nil, "second line"),
                diag(0, 2, 0, 2, nil, "mid-surrogate"),
                diag(9, 99, 9, 100, nil, "past-eof"),
                diag(1, 99, 1, 100, nil, "past-line"),
            ],
            buffer: buffer
        )
        XCTAssertEqual(outcome, .applied(count: 5))
        let resolved = store.document("file:///a.txt", buffer: buffer)
        var byMessage: [String: Range<Int>] = [:]
        for item in resolved { byMessage[item.diagnostic.message] = item.range }
        XCTAssertEqual(byMessage["emoji"], 1..<2)
        XCTAssertEqual(byMessage["mid-surrogate"], 1..<1)
        XCTAssertEqual(byMessage["second line"], 5..<6)
        XCTAssertEqual(byMessage["past-eof"], 6..<6)
        XCTAssertEqual(byMessage["past-line"], 6..<6)
        XCTAssertEqual(buffer.slice(1..<2), "😀")
    }

    // core/crates/lsp/src/diagnostics.rs::crlf_lines_are_addressed_by_lsp_lines
    func testCrlfLinesAreAddressedByLspLines() {
        let buffer = Buffer(text: "ab\r\ncd\re\nf")
        var store = DiagnosticsStore()
        _ = store.publish(
            "file:///a.txt",
            version: nil,
            diagnostics: [
                diag(1, 0, 1, 2, nil, "cd"),
                diag(2, 1, 2, 1, nil, "empty"),
            ],
            buffer: buffer
        )
        let resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(resolved[0].range, 4..<6)
        XCTAssertEqual(buffer.slice(resolved[0].range), "cd")
        XCTAssertEqual(resolved[1].range, 8..<8)
    }

    // core/crates/lsp/src/diagnostics.rs::diagnostics_survive_edits_after_publish
    func testDiagnosticsSurviveEditsAfterPublish() {
        var buffer = Buffer(text: "hello world, hello kestrel")
        var store = DiagnosticsStore()
        _ = store.publish(
            "file:///a.txt",
            version: 1,
            diagnostics: [diag(0, 13, 0, 18, .warning, "second")],
            buffer: buffer
        )
        var resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(buffer.slice(resolved[0].range), "hello")

        buffer.insert(at: 0, "say: ")
        resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(resolved[0].range, 18..<23)
        XCTAssertEqual(buffer.slice(resolved[0].range), "hello")

        buffer.insert(at: 18, "big ")
        resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(resolved[0].range, 22..<27)
        XCTAssertEqual(buffer.slice(resolved[0].range), "hello")

        let end = resolved[0].range.upperBound
        buffer.insert(at: end, "!")
        resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(buffer.slice(resolved[0].range), "hello")

        let inside = resolved[0].range.lowerBound + 2
        buffer.insert(at: inside, "??")
        resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(buffer.slice(resolved[0].range), "he??llo")

        let range = resolved[0].range
        buffer.delete(range)
        resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(resolved[0].range, range.lowerBound..<range.lowerBound)
    }

    // core/crates/lsp/src/diagnostics.rs::stale_versions_are_discarded
    func testStaleVersionsAreDiscarded() {
        let buffer = Buffer(text: "abcd")
        var store = DiagnosticsStore()
        let uri = "file:///a.txt"
        var outcome = store.publish(
            uri, version: 5, diagnostics: [diag(0, 0, 0, 1, nil, "v5")], buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(store.versionOf(uri), 5)

        outcome = store.publish(
            uri, version: 3, diagnostics: [diag(0, 1, 0, 2, nil, "v3")], buffer: buffer)
        XCTAssertEqual(outcome, .stale(publishedVersion: 3, currentVersion: 5))
        XCTAssertEqual(messages(store.document(uri, buffer: buffer)), ["v5"])

        outcome = store.publish(
            uri, version: 5, diagnostics: [diag(0, 2, 0, 3, nil, "v5b")], buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(messages(store.document(uri, buffer: buffer)), ["v5b"])

        outcome = store.publish(uri, version: 6, diagnostics: [], buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 0))
        XCTAssertEqual(store.versionOf(uri), 6)
        XCTAssertTrue(store.document(uri, buffer: buffer).isEmpty)

        outcome = store.publish(
            uri, version: nil, diagnostics: [diag(0, 0, 0, 1, nil, "unv")], buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(store.versionOf(uri), 6)
        outcome = store.publish(
            uri, version: 4, diagnostics: [diag(0, 0, 0, 1, nil, "v4")], buffer: buffer)
        if case .stale = outcome {} else { XCTFail("expected stale, got \(outcome)") }
        XCTAssertEqual(messages(store.document(uri, buffer: buffer)), ["unv"])

        var freshStore = DiagnosticsStore()
        _ = freshStore.publish(
            uri, version: nil, diagnostics: [diag(0, 0, 0, 1, nil, "u")], buffer: buffer)
        XCTAssertNil(freshStore.versionOf(uri))
        outcome = freshStore.publish(
            uri, version: 1, diagnostics: [diag(0, 0, 0, 1, nil, "v1")], buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(freshStore.versionOf(uri), 1)
    }

    // core/crates/lsp/src/diagnostics.rs::severity_counts_per_file_and_project
    func testSeverityCountsPerFileAndProject() {
        let buffer = Buffer(text: "abcd\nabcd")
        var store = DiagnosticsStore()
        _ = store.publish(
            "file:///a.rs",
            version: 1,
            diagnostics: [
                diag(0, 0, 0, 1, .error, "e1"),
                diag(0, 1, 0, 2, .error, "e2"),
                diag(0, 2, 0, 3, .warning, "w1"),
                diag(0, 3, 0, 4, nil, "unlabelled-is-error"),
                diag(1, 0, 1, 1, .hint, "h1"),
            ],
            buffer: buffer
        )
        _ = store.publish(
            "file:///b.rs",
            version: 1,
            diagnostics: [diag(0, 0, 0, 1, .information, "i1")],
            buffer: buffer
        )
        let a = store.countsFor("file:///a.rs")
        XCTAssertEqual(a, SeverityCounts(errors: 3, warnings: 1, informations: 0, hints: 1))
        XCTAssertEqual(a.total(), 5)
        let project = store.projectCounts()
        XCTAssertEqual(project.total(), 6)
        XCTAssertEqual(project.informations, 1)
        XCTAssertEqual(store.countsFor("file:///missing"), SeverityCounts())
        XCTAssertTrue(store.clear("file:///a.rs"))
        XCTAssertFalse(store.clear("file:///a.rs"))
        XCTAssertEqual(store.projectCounts().total(), 1)
        store.clearAll()
        XCTAssertEqual(store.projectCounts(), SeverityCounts())
        XCTAssertEqual(store.documentCount, 0)
    }

    // core/crates/lsp/src/diagnostics.rs::unknown_severity_values_count_as_information
    func testUnknownSeverityValuesCountAsInformation() {
        let weird = DiagnosticSeverity(rawValue: 9)
        XCTAssertEqual(Severity.fromLsp(weird), .information)
        XCTAssertEqual(Severity.fromLsp(nil), .error)
        XCTAssertEqual(Severity.fromLsp(.error), .error)
        XCTAssertEqual(Severity.fromLsp(.hint), .hint)
        for severity in [Severity.error, .warning, .information, .hint] {
            XCTAssertEqual(Severity.fromLsp(severity.toLsp()), severity)
        }
        XCTAssertLessThan(Severity.error, .warning)
        XCTAssertLessThan(Severity.warning, .information)
        XCTAssertLessThan(Severity.information, .hint)
    }

    // core/crates/lsp/src/diagnostics.rs::queries_in_range_at_point_next_previous
    func testQueriesInRangeAtPointNextPrevious() {
        let buffer = Buffer(text: "The quick brown fox jumps")
        var store = DiagnosticsStore()
        let uri = "file:///a.txt"
        _ = store.publish(
            uri,
            version: 1,
            diagnostics: [
                diag(0, 4, 0, 9, .warning, "quick"),
                diag(0, 10, 0, 15, .error, "brown"),
                diag(0, 20, 0, 20, .hint, "point"),
            ],
            buffer: buffer
        )
        XCTAssertEqual(messages(store.inRange(uri, buffer: buffer, range: 0..<4)), [])
        XCTAssertEqual(messages(store.inRange(uri, buffer: buffer, range: 0..<5)), ["quick"])
        XCTAssertEqual(messages(store.inRange(uri, buffer: buffer, range: 9..<10)), [])
        XCTAssertEqual(
            messages(store.inRange(uri, buffer: buffer, range: 8..<11)), ["quick", "brown"])
        XCTAssertEqual(messages(store.inRange(uri, buffer: buffer, range: 19..<21)), ["point"])
        XCTAssertEqual(messages(store.inRange(uri, buffer: buffer, range: 20..<20)), ["point"])
        XCTAssertEqual(messages(store.inRange(uri, buffer: buffer, range: 21..<22)), [])

        XCTAssertEqual(messages(store.atPoint(uri, buffer: buffer, offset: 4)), ["quick"])
        XCTAssertEqual(messages(store.atPoint(uri, buffer: buffer, offset: 9)), [])
        XCTAssertEqual(messages(store.atPoint(uri, buffer: buffer, offset: 20)), ["point"])

        XCTAssertEqual(store.next(uri, buffer: buffer, after: 0)?.diagnostic.message, "quick")
        XCTAssertEqual(store.next(uri, buffer: buffer, after: 4)?.diagnostic.message, "brown")
        XCTAssertEqual(store.next(uri, buffer: buffer, after: 19)?.diagnostic.message, "point")
        XCTAssertNil(store.next(uri, buffer: buffer, after: 20))
        XCTAssertEqual(store.previous(uri, buffer: buffer, before: 20)?.diagnostic.message, "brown")
        XCTAssertEqual(store.previous(uri, buffer: buffer, before: 10)?.diagnostic.message, "quick")
        XCTAssertNil(store.previous(uri, buffer: buffer, before: 4))

        XCTAssertTrue(store.document("file:///nope", buffer: buffer).isEmpty)
        XCTAssertNil(store.next("file:///nope", buffer: buffer, after: 0))
        XCTAssertNil(store.previous("file:///nope", buffer: buffer, before: 100))
    }

    // core/crates/lsp/src/diagnostics.rs::navigation_tracks_edits
    func testNavigationTracksEdits() {
        var buffer = Buffer(text: "aa bb cc")
        var store = DiagnosticsStore()
        let uri = "file:///a.txt"
        _ = store.publish(
            uri,
            version: 1,
            diagnostics: [diag(0, 3, 0, 5, nil, "bb"), diag(0, 6, 0, 8, nil, "cc")],
            buffer: buffer
        )
        buffer.insert(at: 0, "xx ")
        XCTAssertEqual(store.next(uri, buffer: buffer, after: 0)?.diagnostic.message, "bb")
        let next = store.next(uri, buffer: buffer, after: 6)
        XCTAssertEqual(next?.diagnostic.message, "cc")
        XCTAssertEqual(buffer.slice(next!.range), "cc")
        XCTAssertEqual(store.previous(uri, buffer: buffer, before: 100)?.diagnostic.message, "cc")
    }

    // core/crates/lsp/src/diagnostics.rs::inverted_ranges_normalise_and_order_is_document_order
    func testInvertedRangesNormaliseAndOrderIsDocumentOrder() {
        let buffer = Buffer(text: "abcdefgh")
        var store = DiagnosticsStore()
        _ = store.publish(
            "file:///a.txt",
            version: nil,
            diagnostics: [
                diag(0, 6, 0, 8, nil, "last"),
                diag(0, 5, 0, 2, nil, "inverted"),
                diag(0, 0, 0, 1, nil, "first"),
            ],
            buffer: buffer
        )
        let resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(messages(resolved), ["first", "inverted", "last"])
        XCTAssertEqual(resolved[1].range, 2..<5)
    }

    // core/crates/lsp/src/diagnostics.rs::publish_params_and_notification_glue
    func testPublishParamsAndNotificationGlue() throws {
        let buffer = Buffer(text: "abcd")
        var store = DiagnosticsStore()
        let params = parseLSPJSON(
            """
            {
              "uri": "file:///a.txt",
              "version": 7,
              "diagnostics": [
                { "range": { "start": { "line": 0, "character": 1 },
                             "end": { "line": 0, "character": 3 } },
                  "severity": 2, "code": "W1", "source": "fake",
                  "message": "careful" }
              ]
            }
            """)!
        let outcome = try store.applyPublishNotification(params, buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(store.versionOf("file:///a.txt"), 7)
        let resolved = store.document("file:///a.txt", buffer: buffer)
        XCTAssertEqual(resolved[0].range, 1..<3)
        XCTAssertEqual(resolved[0].severity, .warning)
        XCTAssertEqual(resolved[0].diagnostic.code, .string("W1"))

        XCTAssertThrowsError(
            try store.applyPublishNotification(
                parseLSPJSON("{\"nope\":1}")!,
                buffer: buffer
            )
        ) { error in
            if case DiagnosticsError.invalidParams = error {
            } else {
                XCTFail("expected invalidParams, got \(error)")
            }
        }
        XCTAssertEqual(store.diagnosticCount("file:///a.txt"), 1)

        let typed = try PublishDiagnosticsParams(json: params)
        var other = DiagnosticsStore()
        XCTAssertEqual(other.applyPublishParams(typed, buffer: buffer), .applied(count: 1))
    }

    // core/crates/lsp/src/diagnostics.rs::pull_full_unchanged_and_stale
    func testPullFullUnchangedAndStale() {
        let buffer = Buffer(text: "abcd")
        var store = DiagnosticsStore()
        let uri = "file:///a.txt"
        let full = DocumentDiagnosticReportKind.full(
            FullDocumentDiagnosticReport(
                resultId: "r1",
                items: [diag(0, 0, 0, 2, .error, "pulled")]
            ))
        var outcome = store.applyPullReport(uri, report: full, version: 2, buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(store.resultIdOf(uri), "r1")
        XCTAssertEqual(store.versionOf(uri), 2)

        let unchanged = DocumentDiagnosticReportKind.unchanged(
            UnchangedDocumentDiagnosticReport(resultId: "r2")
        )
        outcome = store.applyPullReport(uri, report: unchanged, version: 2, buffer: buffer)
        XCTAssertEqual(outcome, .unchanged(count: 1))
        XCTAssertEqual(messages(store.document(uri, buffer: buffer)), ["pulled"])
        XCTAssertEqual(store.resultIdOf(uri), "r2")

        outcome = store.applyPullReport(uri, report: unchanged, version: 1, buffer: buffer)
        XCTAssertEqual(outcome, .stale(publishedVersion: 1, currentVersion: 2))
        XCTAssertEqual(store.resultIdOf(uri), "r2")

        let emptyFull = DocumentDiagnosticReportKind.full(
            FullDocumentDiagnosticReport(
                resultId: nil,
                items: []
            ))
        XCTAssertEqual(
            store.applyPullReport(uri, report: emptyFull, version: nil, buffer: buffer),
            .applied(count: 0))
        XCTAssertNil(store.resultIdOf(uri))
        XCTAssertEqual(store.versionOf(uri), 2)
    }

    // core/crates/lsp/src/diagnostics.rs::pull_response_applies_related_documents
    func testPullResponseAppliesRelatedDocuments() throws {
        let main = Buffer(text: "main")
        let other = Buffer(text: "other text")
        var store = DiagnosticsStore()
        let reportJSON = parseLSPJSON(
            """
            {
              "kind": "full",
              "resultId": "rm",
              "items": [
                { "range": { "start": { "line": 0, "character": 0 },
                             "end": { "line": 0, "character": 4 } },
                  "message": "in-main" }
              ],
              "relatedDocuments": {
                "file:///other.txt": {
                  "kind": "full", "resultId": "ro",
                  "items": [
                    { "range": { "start": { "line": 0, "character": 0 },
                                 "end": { "line": 0, "character": 5 } },
                      "message": "in-other" }
                  ]
                },
                "file:///missing.txt": {
                  "kind": "full",
                  "items": [
                    { "range": { "start": { "line": 0, "character": 0 },
                                 "end": { "line": 0, "character": 1 } },
                      "message": "in-missing" }
                  ]
                }
              }
            }
            """)!
        let report = try DocumentDiagnosticReport(json: reportJSON)
        let outcome = store.applyPullResponse(
            "file:///main.txt",
            report: report,
            version: 1,
            buffer: main,
            bufferFor: { uri in uri == "file:///other.txt" ? other : nil }
        )
        XCTAssertEqual(outcome, .applied(count: 1))
        XCTAssertEqual(messages(store.document("file:///main.txt", buffer: main)), ["in-main"])
        XCTAssertEqual(messages(store.document("file:///other.txt", buffer: other)), ["in-other"])
        XCTAssertEqual(store.resultIdOf("file:///other.txt"), "ro")
        XCTAssertFalse(store.contains("file:///missing.txt"))
        XCTAssertEqual(store.projectCounts().total(), 2)
    }

    // core/crates/lsp/src/diagnostics.rs::pull_response_related_documents_ignore_primary_version
    func testPullResponseRelatedDocumentsIgnorePrimaryVersion() throws {
        let main = Buffer(text: "main")
        let other = Buffer(text: "other text")
        var store = DiagnosticsStore()
        XCTAssertEqual(
            store.publish(
                "file:///other.txt", version: 10, diagnostics: [diag(0, 0, 0, 5, nil, "old")],
                buffer: other),
            .applied(count: 1)
        )
        let reportJSON = parseLSPJSON(
            """
            {
              "kind": "full",
              "items": [],
              "relatedDocuments": {
                "file:///other.txt": {
                  "kind": "full",
                  "items": [
                    { "range": { "start": { "line": 0, "character": 0 },
                                 "end": { "line": 0, "character": 5 } },
                      "message": "new" }
                  ]
                }
              }
            }
            """)!
        let report = try DocumentDiagnosticReport(json: reportJSON)
        _ = store.applyPullResponse(
            "file:///main.txt",
            report: report,
            version: 5,
            buffer: main,
            bufferFor: { uri in uri == "file:///other.txt" ? other : nil }
        )
        XCTAssertEqual(messages(store.document("file:///other.txt", buffer: other)), ["new"])
        XCTAssertEqual(store.versionOf("file:///other.txt"), 10)
    }

    // core/crates/lsp/src/diagnostics.rs::oversized_publishes_are_truncated
    func testOversizedPublishesAreTruncated() {
        let buffer = Buffer(text: "abcd")
        var store = DiagnosticsStore()
        let many = (0..<(MAX_DIAGNOSTICS_PER_DOCUMENT + 5)).map { _ in
            diag(0, 0, 0, 1, nil, "x")
        }
        let outcome = store.publish(
            "file:///a.txt", version: nil, diagnostics: many, buffer: buffer)
        XCTAssertEqual(outcome, .applied(count: MAX_DIAGNOSTICS_PER_DOCUMENT))
        XCTAssertEqual(store.diagnosticCount("file:///a.txt"), MAX_DIAGNOSTICS_PER_DOCUMENT)
    }

    // core/crates/lsp/src/diagnostics.rs::stored_anchors_resolve_directly
    func testStoredAnchorsResolveDirectly() {
        var buffer = Buffer(text: "hello world")
        var store = DiagnosticsStore()
        _ = store.publish(
            "file:///a.txt",
            version: nil,
            diagnostics: [diag(0, 6, 0, 11, nil, "world")],
            buffer: buffer
        )
        let stored = store.stored("file:///a.txt")
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0].start.bias, .right)
        XCTAssertEqual(stored[0].end.bias, .left)
        let points = stored[0].pointsIn(buffer)
        XCTAssertEqual(points.0, Point(line: 0, col: 6))
        XCTAssertEqual(points.1, Point(line: 0, col: 11))
        buffer.insert(at: 0, "say: ")
        XCTAssertEqual(stored[0].rangeIn(buffer), 11..<16)
        let shifted = stored[0].pointsIn(buffer)
        XCTAssertEqual(shifted.0, Point(line: 0, col: 11))
        XCTAssertEqual(shifted.1, Point(line: 0, col: 16))
        XCTAssertTrue(store.stored("file:///missing").isEmpty)
    }

    // core/crates/lsp/src/diagnostics.rs::uris_are_sorted
    func testUrisAreSorted() {
        let buffer = Buffer(text: "x")
        var store = DiagnosticsStore()
        _ = store.publish("file:///b", version: nil, diagnostics: [], buffer: buffer)
        _ = store.publish("file:///a", version: nil, diagnostics: [], buffer: buffer)
        XCTAssertEqual(store.uris(), ["file:///a", "file:///b"])
    }

    // core/crates/lsp/src/diagnostics.rs::proptests::overlap_is_symmetric_and_reflexive
    func testOverlapIsSymmetricAndReflexive() {
        var rng = SplitMix64(seed: 0x3001)
        for _ in 0..<256 {
            let aStart = rng.nextInt(upperBound: 50)
            let aLen = rng.nextInt(upperBound: 50)
            let bStart = rng.nextInt(upperBound: 50)
            let bLen = rng.nextInt(upperBound: 50)
            let aEnd = aStart + aLen
            let bEnd = bStart + bLen
            XCTAssertEqual(
                rangesOverlap(aStart, aEnd, bStart, bEnd),
                rangesOverlap(bStart, bEnd, aStart, aEnd)
            )
            XCTAssertTrue(rangesOverlap(aStart, aEnd, aStart, aEnd))
        }
    }

    // core/crates/lsp/src/diagnostics.rs::proptests::stored_version_is_the_max_accepted
    func testStoredVersionIsTheMaxAccepted() {
        var rng = SplitMix64(seed: 0x3002)
        for _ in 0..<256 {
            let versionCount = rng.nextInt(upperBound: 13)
            let versions = (0..<versionCount).map { _ in rng.nextInt(upperBound: 5) }
            let unversionedCount = rng.nextInt(upperBound: 13)
            let unversioned = (0..<unversionedCount).map { _ in rng.bool() }
            let buffer = Buffer(text: "abcd")
            var store = DiagnosticsStore()
            let uri = "file:///a.txt"
            var oracleVersion: Int?
            var oracleMessage: String?
            let steps = max(versions.count, unversioned.count)
            for i in 0..<steps {
                let useUnversioned = i < unversioned.count ? unversioned[i] : false
                let version: Int? = useUnversioned ? nil : (i < versions.count ? versions[i] : nil)
                let message = "step\(i)"
                let stale = {
                    guard let v = version, let current = oracleVersion else { return false }
                    return v < current
                }()
                let outcome = store.publish(
                    uri,
                    version: version,
                    diagnostics: [diag(0, 0, 0, 1, nil, message)],
                    buffer: buffer
                )
                if stale {
                    if case .stale = outcome {} else { XCTFail("expected stale") }
                    XCTAssertEqual(store.diagnosticCount(uri), 1)
                } else {
                    XCTAssertEqual(outcome, .applied(count: 1))
                    if let version { oracleVersion = version }
                    oracleMessage = message
                }
                XCTAssertEqual(store.versionOf(uri), oracleVersion)
                if let expected = oracleMessage {
                    let resolved = store.document(uri, buffer: buffer)
                    XCTAssertEqual(resolved.count, 1)
                    XCTAssertEqual(resolved[0].diagnostic.message, expected)
                }
            }
        }
    }

    // core/crates/lsp/src/diagnostics.rs::proptests::counts_sum_to_stored_total
    func testCountsSumToStoredTotal() {
        var rng = SplitMix64(seed: 0x3003)
        for _ in 0..<256 {
            let count = rng.nextInt(upperBound: 21)
            let severities = (0..<count).map { _ in UInt8(rng.nextInt(upperBound: 6)) }
            let buffer = Buffer(text: "abcdefghijklmnopqrst")
            var store = DiagnosticsStore()
            let diagnostics = severities.enumerated().map { index, value -> Diagnostic in
                let severity: DiagnosticSeverity?
                switch value {
                case 0: severity = nil
                case 1: severity = .error
                case 2: severity = .warning
                case 3: severity = .information
                case 4: severity = .hint
                default: severity = DiagnosticSeverity(rawValue: 42)
                }
                return diag(0, index, 0, index + 1, severity, "m")
            }
            let expected = diagnostics.count
            _ = store.publish(
                "file:///a.txt", version: nil, diagnostics: diagnostics, buffer: buffer)
            XCTAssertEqual(store.diagnosticCount("file:///a.txt"), expected)
            XCTAssertEqual(Int(store.countsFor("file:///a.txt").total()), expected)
            XCTAssertEqual(Int(store.projectCounts().total()), expected)
            for item in store.document("file:///a.txt", buffer: buffer) {
                XCTAssertLessThanOrEqual(item.range.lowerBound, item.range.upperBound)
                XCTAssertLessThanOrEqual(item.range.upperBound, buffer.lenChars)
            }
        }
    }

    // core/crates/lsp/src/diagnostics.rs::proptests::diagnostics_survive_random_edits
    func testDiagnosticsSurviveRandomEdits() {
        var rng = SplitMix64(seed: 0x3004)
        let alphabet: [Character] = ["a", "b", "c", "d"]
        for _ in 0..<256 {
            let textCount = 1 + rng.nextInt(upperBound: 24)
            let text = (0..<textCount).map { _ in alphabet[rng.nextInt(upperBound: 4)] }
            let editCount = rng.nextInt(upperBound: 17)
            var edits: [(Int, Int, Bool)] = []
            for _ in 0..<editCount {
                edits.append((rng.nextInt(upperBound: 24), rng.nextInt(upperBound: 4), rng.bool()))
            }
            let initial = String(text)
            let len = initial.unicodeScalars.count
            var buffer = Buffer(text: initial)
            var store = DiagnosticsStore()
            let mid = len / 2
            _ = store.publish(
                "file:///a.txt",
                version: 1,
                diagnostics: [diag(0, mid / 2, 0, len, nil, "span")],
                buffer: buffer
            )
            for (atRaw, deleteLen, insert) in edits {
                let at = min(atRaw, buffer.lenChars)
                if insert {
                    buffer.insert(at: at, "xy")
                } else {
                    let end = min(at + deleteLen, buffer.lenChars)
                    buffer.delete(at..<end)
                }
                let resolved = store.document("file:///a.txt", buffer: buffer)
                XCTAssertEqual(resolved.count, 1)
                XCTAssertLessThanOrEqual(resolved[0].range.lowerBound, resolved[0].range.upperBound)
                XCTAssertLessThanOrEqual(resolved[0].range.upperBound, buffer.lenChars)
                _ = store.inRange("file:///a.txt", buffer: buffer, range: 0..<buffer.lenChars)
                _ = store.next("file:///a.txt", buffer: buffer, after: 0)
                _ = store.previous("file:///a.txt", buffer: buffer, before: Int.max)
            }
        }
    }
}
