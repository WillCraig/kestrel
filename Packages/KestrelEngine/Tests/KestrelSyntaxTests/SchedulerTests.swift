// Extra contract tests for the background scheduler (one in-flight + one
// coalesced stash, cancellation/deadline) and viewport ± 100 lines laziness.
import XCTest
@testable import KestrelSyntax

final class SchedulerTests: XCTestCase {
    private func rustDefinition() -> LanguageDefinition {
        LanguageRegistry.builtin().get(.rust)!
    }

    // origin: core/crates/capi/src/editor.rs::dispatch_syntax_job / poll_syntax_job
    func test_scheduler_coalesces_one_inflight_and_one_stashed_job() throws {
        let definition = rustDefinition()
        let session = try IncrementalSession(definition: definition)
        let parser = try definition.parser()
        let source = "fn f() { let x = 1; }"
        try session.parseInitial(parser: parser, source: Array(source.utf8), version: 0)
        let scheduler = ReparseScheduler(definition: definition, timeout: .seconds(5))

        let edit1 = ByteEdit(range: 17..<18, inserted: Array("2".utf8))
        let src1 = edit1.applyTo(Array(source.utf8))
        let job1 = session.applyEdit(edit: edit1, newSource: src1, newVersion: 1, viewport: 0..<src1.count)
        XCTAssertTrue(scheduler.submit(job1))
        XCTAssertTrue(scheduler.hasInflight)
        XCTAssertFalse(scheduler.hasStashed)

        let edit2 = ByteEdit(range: 17..<18, inserted: Array("3".utf8))
        let src2 = edit2.applyTo(src1)
        let job2 = session.applyEdit(edit: edit2, newSource: src2, newVersion: 2, viewport: nil)
        XCTAssertFalse(scheduler.submit(job2))
        XCTAssertEqual(scheduler.stashedTargetVersion, 2)

        let edit3 = ByteEdit(range: 17..<18, inserted: Array("4".utf8))
        let src3 = edit3.applyTo(src2)
        let job3 = session.applyEdit(edit: edit3, newSource: src3, newVersion: 3, viewport: nil)
        XCTAssertFalse(scheduler.submit(job3))
        XCTAssertEqual(scheduler.stashedTargetVersion, 3, "newer submission replaces the stash")

        var committedVersions: [UInt64] = []
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            switch scheduler.poll(commit: { session.commit($0) }) {
            case .idle:
                usleep(500)
            case .committed(let result):
                committedVersions.append(result.targetVersion)
                if result.targetVersion == 3 { break }
            case .failed:
                XCTFail("scheduler job failed")
                return
            }
            if committedVersions.last == 3 { break }
        }
        XCTAssertEqual(committedVersions, [1, 3], "version 2 was coalesced into the stashed cumulative chain")
        XCTAssertEqual(session.committedVersion, 3)
        XCTAssertEqual(session.committedSource, src3)
        let fresh = try parser.parse(src3)
        XCTAssertEqual(session.committedTree!.toSexp(), fresh.toSexp())
        XCTAssertFalse(scheduler.hasInflight)
        XCTAssertFalse(scheduler.hasStashed)
    }

    func test_scheduler_cancel_drops_work() throws {
        let definition = rustDefinition()
        let session = try IncrementalSession(definition: definition)
        let parser = try definition.parser()
        let source = "fn f() { let x = 1; }"
        try session.parseInitial(parser: parser, source: Array(source.utf8), version: 0)
        let scheduler = ReparseScheduler(definition: definition)
        let edit = ByteEdit(range: 17..<18, inserted: Array("2".utf8))
        let newSource = edit.applyTo(Array(source.utf8))
        let job = session.applyEdit(edit: edit, newSource: newSource, newVersion: 1, viewport: nil)
        XCTAssertTrue(scheduler.submit(job))
        scheduler.cancel()
        XCTAssertFalse(scheduler.hasInflight)
        XCTAssertFalse(scheduler.hasStashed)
        XCTAssertEqual(session.committedVersion, 0)
    }

    func test_job_deadline_aborts_parse() throws {
        let definition = rustDefinition()
        let session = try IncrementalSession(definition: definition)
        let parser = try definition.parser()
        let big = String(repeating: "fn f() { let x = compute(1, 2); }\n", count: 50_000)
        let source = Array(big.utf8)
        let job = session.initialJob(source: source, version: 0).withTimeout(.zero)
        let result = job.run(parser: parser, highlighter: session.highlighter, token: CancellationToken())
        XCTAssertNil(result, "zero deadline must abort before producing a result")
    }

    func test_viewport_byte_range_includes_100_line_margins() {
        let lines = (0..<1000).map { "line\($0)" }.joined(separator: "\n")
        let source = Array(lines.utf8)
        let lineStarts: [Int] = {
            var starts = [0]
            for (i, b) in source.enumerated() where b == 0x0A { starts.append(i + 1) }
            return starts
        }()
        XCTAssertEqual(lineStarts.count, 1000)
        let middle = viewportByteRange(source: source, visibleLines: 500..<520)
        XCTAssertEqual(middle, lineStarts[400]..<lineStarts[620])
        let top = viewportByteRange(source: source, visibleLines: 0..<5)
        XCTAssertEqual(top, 0..<lineStarts[105])
        let bottom = viewportByteRange(source: source, visibleLines: 990..<1000)
        XCTAssertEqual(bottom, lineStarts[890]..<source.count)
        let custom = viewportByteRange(source: source, visibleLines: 500..<510, marginLines: 2)
        XCTAssertEqual(custom, lineStarts[498]..<lineStarts[512])
        XCTAssertEqual(viewportByteRange(source: [], visibleLines: 0..<0), 0..<0)
    }

    func test_highlight_viewport_fills_gaps_lazily_only_for_requested_band() throws {
        let definition = rustDefinition()
        let session = try IncrementalSession(definition: definition)
        let parser = try definition.parser()
        let lines = (0..<300).map { i in "fn f\(i)() { let x = \(i); }" }.joined(separator: "\n")
        let source = Array(lines.utf8)
        try session.parseInitial(parser: parser, source: source, version: 0)
        let band = viewportByteRange(source: source, visibleLines: 150..<160)
        let spans = session.highlightViewport(band)
        XCTAssertFalse(spans.isEmpty)
        XCTAssertEqual(session.cache.coveredRanges, [band])
        XCTAssertTrue(spans.allSatisfy { $0.startByte >= band.lowerBound && $0.endByte <= band.upperBound })
        let expected = session.highlighter.highlightAll(session.committedTree!, source)
        XCTAssertEqual(spans, expected.filter { $0.startByte >= band.lowerBound && $0.endByte <= band.upperBound })

        let wider = viewportByteRange(source: source, visibleLines: 100..<200)
        let widerSpans = session.highlightViewport(wider)
        XCTAssertEqual(session.cache.coveredRanges, [wider])
        XCTAssertEqual(widerSpans, expected.filter { $0.startByte >= wider.lowerBound && $0.endByte <= wider.upperBound })
    }
}
