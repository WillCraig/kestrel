// Ports of incremental.rs tests (foreground edits, background jobs, cache).
import XCTest
@testable import KestrelSyntax

final class IncrementalTests: XCTestCase {
    private func rustDefinition() -> LanguageDefinition {
        LanguageRegistry.builtin().get(.rust)!
    }

    private func freshParser() throws -> Parser {
        try rustDefinition().parser()
    }

    private func sessionWith(_ source: String) throws -> (IncrementalSession, Parser) {
        let session = try IncrementalSession(definition: rustDefinition())
        let parser = try freshParser()
        try session.parseInitial(parser: parser, source: Array(source.utf8), version: 0)
        return (session, parser)
    }

    private func invariants(_ cache: HighlightCache, file: StaticString = #filePath, line: UInt = #line) {
        var previousEnd = 0
        for span in cache.all {
            XCTAssertGreaterThanOrEqual(span.startByte, previousEnd, "overlap/unsorted: \(span)", file: file, line: line)
            XCTAssertLessThan(span.startByte, span.endByte, "empty span: \(span)", file: file, line: line)
            previousEnd = span.endByte
        }
        previousEnd = 0
        for interval in cache.coveredRanges {
            XCTAssertGreaterThanOrEqual(interval.lowerBound, previousEnd, "coverage overlap: \(interval)", file: file, line: line)
            XCTAssertLessThan(interval.lowerBound, interval.upperBound, "empty coverage: \(interval)", file: file, line: line)
            previousEnd = interval.upperBound
        }
    }

    // origin: core/crates/syntax/src/incremental.rs::byte_edit_applies_and_builds_input_edit
    func test_byte_edit_applies_and_builds_input_edit() {
        let old = Array("fn main() { let x = 1; }".utf8)
        let edit = ByteEdit(range: 20..<21, inserted: Array("2".utf8))
        XCTAssertEqual(edit.applyTo(old), Array("fn main() { let x = 2; }".utf8))
        let input = edit.inputEdit(old)
        XCTAssertEqual(input.startByte, 20)
        XCTAssertEqual(input.oldEndByte, 21)
        XCTAssertEqual(input.newEndByte, 21)
        XCTAssertEqual(input.startPoint, TSPoint(row: 0, column: 20))
        XCTAssertEqual(input.oldEndPoint, TSPoint(row: 0, column: 21))
        XCTAssertEqual(input.newEndPoint, TSPoint(row: 0, column: 21))

        let old2 = Array("a\nb".utf8)
        let edit2 = ByteEdit(range: 2..<2, inserted: Array("x\ny".utf8))
        let input2 = edit2.inputEdit(old2)
        XCTAssertEqual(input2.startPoint, TSPoint(row: 1, column: 0))
        XCTAssertEqual(input2.oldEndPoint, TSPoint(row: 1, column: 0))
        XCTAssertEqual(input2.newEndPoint, TSPoint(row: 2, column: 1))
        XCTAssertEqual(edit2.newRange(old2.count), 2..<5)
        XCTAssertEqual(edit2.deltaLen(old2.count), 3)

        let edit3 = ByteEdit(range: 1..<999, inserted: [])
        XCTAssertEqual(edit3.applyTo(Array("abc".utf8)), Array("a".utf8))
        XCTAssertEqual(edit3.clampedRange(3), 1..<3)
        XCTAssertEqual(edit3.deltaLen(3), -2)
    }

    // origin: core/crates/syntax/src/incremental.rs::byte_edit_from_char_edit_matches_buffer_edits
    func test_byte_edit_from_char_edit_matches_buffer_edits() {
        let source = "let café = 1;\nlet x = 2;"
        let scalars = Array(source.unicodeScalars)
        var expectedByteStart = 0
        for scalar in scalars[..<9] {
            expectedByteStart += String(scalar).utf8.count
        }
        let edit = ByteEdit.fromCharEdit(oldSource: Array(source.utf8), charRange: 9..<10, inserted: Array("42".utf8))
        var replacedScalars = Array(scalars[..<9])
        replacedScalars.append(contentsOf: "42".unicodeScalars)
        replacedScalars.append(contentsOf: scalars[10...])
        let expected = String(String.UnicodeScalarView(replacedScalars))
        XCTAssertEqual(edit.range.lowerBound, expectedByteStart)
        XCTAssertEqual(edit.applyTo(Array(source.utf8)), Array(expected.utf8))
    }

    // origin: core/crates/syntax/src/incremental.rs::cancellation_token_is_shared_and_idempotent
    func test_cancellation_token_is_shared_and_idempotent() {
        let token = CancellationToken()
        let clone = token.clone()
        XCTAssertFalse(token.isCancelled)
        clone.cancel()
        clone.cancel()
        XCTAssertTrue(token.isCancelled)
    }

    // origin: core/crates/syntax/src/incremental.rs::apply_edit_then_run_matches_fresh_parse_and_highlight
    func test_apply_edit_then_run_matches_fresh_parse_and_highlight() throws {
        let source = "fn main() { let x = 1; }"
        let (session, parser) = try sessionWith(source)
        let edit = ByteEdit(range: 20..<21, inserted: Array("2".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: 0..<newSource.count)
        let token = CancellationToken()
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertFalse(result.fellBackFullParse, "clean old tree must stay incremental")
        let fresh = try parser.parse(newSource)
        XCTAssertEqual(result.tree.toSexp(), fresh.toSexp())
        XCTAssertEqual(session.commit(result), .applied)
        XCTAssertEqual(session.committedVersion, 1)
        invariants(session.cache)
        let expected = session.highlighter.highlightAll(session.committedTree!, session.committedSource!)
        XCTAssertEqual(session.cache.spansIn(0..<newSource.count), expected)
    }

    // origin: core/crates/syntax/src/incremental.rs::commit_behind_head_clears_cache_instead_of_mixing_coordinates
    func test_commit_behind_head_clears_cache_instead_of_mixing_coordinates() throws {
        let source = "fn alpha() {} fn beta() {}"
        let (session, parser) = try sessionWith(source)
        let filled = session.highlightViewport(0..<source.utf8.count)
        XCTAssertFalse(filled.isEmpty)

        let srcA = "x" + source
        let jobA = session.applyEdit(
            edit: ByteEdit(range: 0..<0, inserted: Array("x".utf8)),
            newSource: Array(srcA.utf8),
            newVersion: 1,
            viewport: 0..<srcA.utf8.count
        )
        let token = CancellationToken()
        let resultA = try XCTUnwrap(jobA.run(parser: parser, highlighter: session.highlighter, token: token))

        let srcB = "yy" + srcA
        _ = session.applyEdit(
            edit: ByteEdit(range: 0..<0, inserted: Array("yy".utf8)),
            newSource: Array(srcB.utf8),
            newVersion: 2,
            viewport: nil
        )

        XCTAssertEqual(session.commit(resultA), .applied)
        XCTAssertEqual(session.committedVersion, 1)
        XCTAssertTrue(
            session.cache.all.isEmpty && session.cache.coveredRanges.isEmpty,
            "commit behind head must clear the cache, got spans \(session.cache.all) covered \(session.cache.coveredRanges)"
        )

        let srcC = "zzz" + srcB
        _ = session.applyEdit(
            edit: ByteEdit(range: 0..<0, inserted: Array("zzz".utf8)),
            newSource: Array(srcC.utf8),
            newVersion: 3,
            viewport: nil
        )
        XCTAssertTrue(session.cache.all.isEmpty)
        invariants(session.cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::broken_old_tree_falls_back_but_matches_fresh
    func test_broken_old_tree_falls_back_but_matches_fresh() throws {
        let source = "\"\"[0[\"f]] ("
        let (session, parser) = try sessionWith(source)
        XCTAssertTrue(session.committedTree!.hasError)
        let edit = ByteEdit(range: 10..<11, inserted: Array("\"".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        let token = CancellationToken()
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertTrue(result.fellBackFullParse)
        let fresh = try parser.parse(newSource)
        XCTAssertEqual(result.tree.toSexp(), fresh.toSexp())
        XCTAssertEqual(session.commit(result), .applied)
        XCTAssertEqual(session.committedSource!, newSource)
    }

    // origin: core/crates/syntax/src/incremental.rs::stale_results_are_dropped_newer_ones_applied
    func test_stale_results_are_dropped_newer_ones_applied() throws {
        let source = "let a = 1;"
        let (session, parser) = try sessionWith(source)
        let edit1 = ByteEdit(range: 8..<9, inserted: Array("2".utf8))
        let src1 = edit1.applyTo(Array(source.utf8))
        let job1 = session.applyEdit(edit: edit1, newSource: src1, newVersion: 1, viewport: nil)
        let edit2 = ByteEdit(range: 8..<9, inserted: Array("3".utf8))
        let src2 = edit2.applyTo(src1)
        let job2 = session.applyEdit(edit: edit2, newSource: src2, newVersion: 2, viewport: nil)
        let token = CancellationToken()
        let result2 = try XCTUnwrap(job2.run(parser: parser, highlighter: session.highlighter, token: token))
        let result1 = try XCTUnwrap(job1.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(session.commit(result2), .applied)
        XCTAssertEqual(session.commit(result1), .staleDropped)
        XCTAssertEqual(session.committedVersion, 2)
        XCTAssertEqual(session.committedSource!, src2)
        let fresh = try parser.parse(src2)
        XCTAssertEqual(session.committedTree!.toSexp(), fresh.toSexp())
    }

    // origin: core/crates/syntax/src/incremental.rs::reused_session_initial_job_does_not_chain_onto_foreign_tree
    func test_reused_session_initial_job_does_not_chain_onto_foreign_tree() throws {
        let (session, parser) = try sessionWith("fn a() { let x = 1; }")
        let docB = "fn bbbbb() { let yyyyy = \"hello\"; let z = 2; }"
        _ = session.initialJob(source: Array(docB.utf8), version: 0)
        let at = docB.range(of: "hello")!.lowerBound.utf8Offset(in: docB)
        let edit = ByteEdit(range: at..<(at + 5), inserted: Array("world".utf8))
        let newSource = edit.applyTo(Array(docB.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        let token = CancellationToken()
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(session.commit(result), .applied)
        XCTAssertEqual(session.committedVersion, 1)
        let fresh = try parser.parse(newSource)
        XCTAssertEqual(session.committedTree!.toSexp(), fresh.toSexp())
    }

    // origin: core/crates/syntax/src/incremental.rs::held_result_from_previous_document_cannot_commit_over_new_one
    func test_held_result_from_previous_document_cannot_commit_over_new_one() throws {
        let docA = "fn a() { let x = 1; }"
        let (session, parser) = try sessionWith(docA)
        let edit = ByteEdit(range: 17..<18, inserted: Array("2".utf8))
        let srcA = edit.applyTo(Array(docA.utf8))
        let job = session.applyEdit(edit: edit, newSource: srcA, newVersion: 1, viewport: nil)
        let token = CancellationToken()
        let heldA = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))

        let docB = "fn bbbbb() { let yyyyy = \"hello\"; }"
        try session.parseInitial(parser: parser, source: Array(docB.utf8), version: 0)
        XCTAssertEqual(session.commit(heldA), .staleDropped)
        XCTAssertEqual(session.committedVersion, 0)
        XCTAssertEqual(session.committedSource!, Array(docB.utf8))
        let freshB = try parser.parseStr(docB)
        XCTAssertEqual(session.committedTree!.toSexp(), freshB.toSexp())

        let (session2, parser2) = try sessionWith(docA)
        let edit2 = ByteEdit(range: 17..<18, inserted: Array("2".utf8))
        let srcA2 = edit2.applyTo(Array(docA.utf8))
        let job2 = session2.applyEdit(edit: edit2, newSource: srcA2, newVersion: 1, viewport: nil)
        let heldA2 = try XCTUnwrap(job2.run(parser: parser2, highlighter: session2.highlighter, token: token))
        _ = session2.initialJob(source: Array(docB.utf8), version: 0)
        XCTAssertEqual(session2.commit(heldA2), .staleDropped)
        XCTAssertNil(session2.committedVersion)
        XCTAssertNil(session2.committedTree)
    }

    // origin: core/crates/syntax/src/incremental.rs::initial_job_drops_previous_committed_tree_and_source
    func test_initial_job_drops_previous_committed_tree_and_source() throws {
        let docA = "fn a() { let x = 1; }"
        let (session, _) = try sessionWith(docA)
        let filled = session.highlightViewport(0..<docA.utf8.count)
        XCTAssertFalse(filled.isEmpty, "fixture: doc A highlights")

        let docB = "fn bbbbb() { let yyyyy = \"hello\"; let z = 2; }"
        _ = session.initialJob(source: Array(docB.utf8), version: 0)
        XCTAssertNil(session.committedVersion)
        XCTAssertNil(session.committedTree, "doc A's tree must not survive initial_job for doc B")
        XCTAssertNil(session.committedSource, "doc A's source must not survive initial_job for doc B")
        XCTAssertTrue(session.highlightViewport(0..<docB.utf8.count).isEmpty, "nothing committed for doc B yet")
        XCTAssertTrue(session.cache.all.isEmpty)
    }

    // origin: core/crates/syntax/src/incremental.rs::exact_changed_ranges_are_opt_in_and_cover_the_edit
    func test_exact_changed_ranges_are_opt_in_and_cover_the_edit() throws {
        let source = "fn main() { let x = 1; }"
        let (session, parser) = try sessionWith(source)
        let edit = ByteEdit(range: 20..<21, inserted: Array("foo(2)".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let token = CancellationToken()
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(result.changedRanges.count, 1)
        XCTAssertEqual(result.changedRanges[0], 0..<newSource.count)

        let (session2, parser2) = try sessionWith(source)
        let job2 = session2
            .applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
            .withExactChangedRanges(true)
        let result2 = try XCTUnwrap(job2.run(parser: parser2, highlighter: session2.highlighter, token: token))
        XCTAssertFalse(result2.changedRanges.isEmpty)
        XCTAssertTrue(result2.changedRanges.contains { $0.lowerBound <= 20 && 26 <= $0.upperBound })
        XCTAssertFalse(result2.changedRanges.count == 1 && result2.changedRanges[0] == 0..<newSource.count)
    }

    // origin: core/crates/syntax/src/incremental.rs::cancelled_job_produces_no_result
    func test_cancelled_job_produces_no_result() throws {
        let source = "let a = 1;"
        let (session, parser) = try sessionWith(source)
        let edit = ByteEdit(range: 8..<9, inserted: Array("2".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        let token = CancellationToken()
        token.cancel()
        XCTAssertNil(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(session.committedVersion, 0, "nothing committed")
    }

    // origin: core/crates/syntax/src/incremental.rs::spawn_runs_the_job_on_a_background_thread
    func test_spawn_runs_the_job_on_a_background_thread() throws {
        let source = "fn f() { let x = 1; }"
        let (session, parser) = try sessionWith(source)
        let edit = ByteEdit(range: 17..<18, inserted: Array("2".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: 0..<5)
        let handle = job.spawn(definition: rustDefinition(), token: CancellationToken())
        let result = try XCTUnwrap(handle.join(), "background reparse must succeed")
        let fresh = try parser.parse(newSource)
        XCTAssertEqual(result.tree.toSexp(), fresh.toSexp())
        XCTAssertEqual(session.commit(result), .applied)
    }

    // origin: core/crates/syntax/src/incremental.rs::highlight_viewport_while_edit_pending_serves_committed_without_poisoning_cache
    func test_highlight_viewport_while_edit_pending_serves_committed_without_poisoning_cache() throws {
        let source = "fn main() { let x = 1; }"
        let (session, parser) = try sessionWith(source)
        let committedSpans = session.highlightViewport(0..<source.utf8.count)
        XCTAssertFalse(committedSpans.isEmpty)

        let edit = ByteEdit(range: 0..<0, inserted: Array("zz".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        _ = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        let cacheAfterEdit = session.cache.all
        let coverageAfterEdit = session.cache.coveredRanges

        let served = session.highlightViewport(0..<source.utf8.count)
        let expected = session.highlighter.highlightAll(session.committedTree!, Array(source.utf8))
        XCTAssertEqual(served, expected)
        XCTAssertEqual(served, committedSpans)
        XCTAssertEqual(session.cache.all, cacheAfterEdit)
        XCTAssertEqual(session.cache.coveredRanges, coverageAfterEdit)
        invariants(session.cache)

        let edit2 = ByteEdit(range: 0..<0, inserted: Array("q".utf8))
        let src2 = edit2.applyTo(newSource)
        let job = session.applyEdit(edit: edit2, newSource: src2, newVersion: 2, viewport: nil)
        let token = CancellationToken()
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(session.commit(result), .applied)
        let committedNow = session.committedSource!
        let servedNow = session.highlightViewport(0..<committedNow.count)
        let expectedNow = session.highlighter.highlightAll(session.committedTree!, committedNow)
        XCTAssertEqual(servedNow, expectedNow)
        invariants(session.cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::highlight_viewport_after_behind_head_commit_does_not_refill_cache
    func test_highlight_viewport_after_behind_head_commit_does_not_refill_cache() throws {
        let source = "fn alpha() {} fn beta() {}"
        let (session, parser) = try sessionWith(source)
        XCTAssertFalse(session.highlightViewport(0..<source.utf8.count).isEmpty)

        let srcA = "x" + source
        let jobA = session.applyEdit(
            edit: ByteEdit(range: 0..<0, inserted: Array("x".utf8)),
            newSource: Array(srcA.utf8),
            newVersion: 1,
            viewport: 0..<srcA.utf8.count
        )
        let token = CancellationToken()
        let resultA = try XCTUnwrap(jobA.run(parser: parser, highlighter: session.highlighter, token: token))
        let srcB = "yy" + srcA
        _ = session.applyEdit(
            edit: ByteEdit(range: 0..<0, inserted: Array("yy".utf8)),
            newSource: Array(srcB.utf8),
            newVersion: 2,
            viewport: nil
        )
        XCTAssertEqual(session.commit(resultA), .applied)
        XCTAssertEqual(session.committedVersion, 1)
        XCTAssertTrue(session.cache.all.isEmpty)

        let served = session.highlightViewport(0..<srcA.utf8.count)
        let expected = session.highlighter.highlightAll(session.committedTree!, Array(srcA.utf8))
        XCTAssertEqual(served, expected)
        XCTAssertTrue(session.cache.all.isEmpty && session.cache.coveredRanges.isEmpty, "committed spans must not refill the head-coordinate cache")
        invariants(session.cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::highlight_viewport_fills_gaps_and_survives_edits
    func test_highlight_viewport_fills_gaps_and_survives_edits() throws {
        let source = "fn main() { let x = 1; let y = \"s\"; }"
        let (session, parser) = try sessionWith(source)
        let spans = session.highlightViewport(0..<source.utf8.count)
        XCTAssertFalse(spans.isEmpty)
        XCTAssertTrue(session.cache.covers(0..<source.utf8.count))
        invariants(session.cache)

        let at = source.range(of: "= 1")!.lowerBound.utf8Offset(in: source) + 2
        let edit = ByteEdit(range: at..<(at + 1), inserted: Array("42".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        let token = CancellationToken()
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(session.commit(result), .applied)
        let newSpans = session.highlightViewport(0..<newSource.count)
        let freshTree = try parser.parse(newSource)
        let expected = session.highlighter.highlightAll(freshTree, newSource)
        XCTAssertEqual(newSpans, expected)
        var numberAt: Int?
        if newSource.count >= 2 {
            for i in 0...(newSource.count - 2) where newSource[i] == UInt8(ascii: "4") && newSource[i + 1] == UInt8(ascii: "2") {
                numberAt = i
                break
            }
        }
        let atNumber = try XCTUnwrap(numberAt)
        let number = newSpans.first { $0.containsByte(atNumber) }
        XCTAssertEqual(number?.scope, .number, "edited number must be highlighted")
        invariants(session.cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::cache_edit_invalidation_shifts_and_drops
    func test_cache_edit_invalidation_shifts_and_drops() {
        var cache = HighlightCache()
        cache.insertSpans([
            HighlightSpan(startByte: 0, endByte: 3, scope: .keyword),
            HighlightSpan(startByte: 4, endByte: 5, scope: .number),
            HighlightSpan(startByte: 10, endByte: 14, scope: .string),
        ])
        cache.addCoverage(0..<20)
        cache.invalidateForEdit(oldRange: 4..<5, insertedLen: 2)
        let spans: [(Int, Int, Scope)] = cache.all.map { ($0.startByte, $0.endByte, $0.scope) }
        XCTAssertEqual(spans.map { $0.0 }, [0, 11])
        XCTAssertEqual(spans.map { $0.1 }, [3, 15])
        XCTAssertEqual(spans.map { $0.2 }, [.keyword, .string])
        XCTAssertEqual(cache.coveredRanges, [0..<4, 6..<21])
        XCTAssertTrue(cache.covers(0..<4))
        XCTAssertFalse(cache.covers(0..<20))
        XCTAssertEqual(cache.uncovered(0..<20), [4..<6])
        invariants(cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::cache_changed_range_invalidation_cuts_spans_and_coverage
    func test_cache_changed_range_invalidation_cuts_spans_and_coverage() {
        var cache = HighlightCache()
        cache.insertSpans([
            HighlightSpan(startByte: 0, endByte: 3, scope: .keyword),
            HighlightSpan(startByte: 4, endByte: 5, scope: .number),
            HighlightSpan(startByte: 10, endByte: 14, scope: .string),
        ])
        cache.addCoverage(0..<20)
        cache.invalidateRanges([3..<10])
        XCTAssertTrue(cache.isEmpty)
        XCTAssertEqual(cache.coveredRanges.count, 1)
        if let first = cache.coveredRanges.first {
            XCTAssertEqual(first, 14..<20)
        }
        invariants(cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::cache_edit_invalidation_touching_span_loses_coverage
    func test_cache_edit_invalidation_touching_span_loses_coverage() {
        var cache = HighlightCache()
        cache.insertSpans([
            HighlightSpan(startByte: 0, endByte: 3, scope: .keyword),
            HighlightSpan(startByte: 18, endByte: 19, scope: .operator),
        ])
        cache.addCoverage(0..<20)
        cache.invalidateForEdit(oldRange: 17..<18, insertedLen: 1)
        let spans: [(Int, Int, Scope)] = cache.all.map { ($0.startByte, $0.endByte, $0.scope) }
        XCTAssertEqual(spans.map { $0.0 }, [0])
        XCTAssertEqual(spans.map { $0.1 }, [3])
        XCTAssertEqual(spans.map { $0.2 }, [.keyword])
        XCTAssertEqual(cache.coveredRanges, [0..<17, 19..<20])
        XCTAssertEqual(cache.uncovered(0..<20), [17..<19])
        invariants(cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::exact_ranges_edit_keeps_adjacent_token_highlighted
    func test_exact_ranges_edit_keeps_adjacent_token_highlighted() throws {
        let source = "fn f() { let x = 1+2; }"
        let (session, parser) = try sessionWith(source)
        let before = session.highlightViewport(0..<source.utf8.count)
        XCTAssertTrue(before.contains { $0.scope == .operator })
        let at = source.range(of: "1+2")!.lowerBound.utf8Offset(in: source)
        let edit = ByteEdit(range: at..<(at + 1), inserted: Array("9".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session
            .applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
            .withExactChangedRanges(true)
        let token = CancellationToken()
        let result = try XCTUnwrap(job.run(parser: parser, highlighter: session.highlighter, token: token))
        XCTAssertEqual(session.commit(result), .applied)
        let spans = session.highlightViewport(0..<newSource.count)
        let freshTree = try parser.parse(newSource)
        let expected = session.highlighter.highlightAll(freshTree, newSource)
        XCTAssertEqual(spans, expected)
        invariants(session.cache)
    }

    // origin: core/crates/syntax/src/incremental.rs::cache_insert_replaces_overlaps_and_coalesces
    func test_cache_insert_replaces_overlaps_and_coalesces() {
        var cache = HighlightCache()
        cache.insertSpans([HighlightSpan(startByte: 0, endByte: 10, scope: .string)])
        cache.insertSpans([HighlightSpan(startByte: 3, endByte: 5, scope: .stringEscape)])
        let spans: [(Int, Int, Scope)] = cache.all.map { ($0.startByte, $0.endByte, $0.scope) }
        XCTAssertEqual(spans.map { $0.0 }, [0, 3, 5])
        XCTAssertEqual(spans.map { $0.1 }, [3, 5, 10])
        XCTAssertEqual(spans.map { $0.2 }, [.string, .stringEscape, .string])
        cache.insertSpans([HighlightSpan(startByte: 10, endByte: 12, scope: .string)])
        XCTAssertEqual(cache.all.last?.endByte, 12)
        invariants(cache)
    }
}
