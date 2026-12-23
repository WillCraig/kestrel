import KestrelRemoteProto
import KestrelTestSupport
import XCTest

@testable import KestrelTasks

final class RunSessionTests: XCTestCase {
    // core/crates/tasks/src/run_session.rs::lifecycle_output_exit_and_timing
    func testLifecycleOutputExitAndTiming() {
        var cap = RunCapture(id: 7, startedMs: 1_000, maxLines: 100)
        XCTAssertFalse(cap.isFinished)
        XCTAssertEqual(cap.summary(nowMs: 1_003), "running · 3ms")
        XCTAssertTrue(
            cap.apply(
                .output(id: 7, stream: .stdout, data: "Part 1: 42\nPart 2:"), nowMs: 1_100))
        XCTAssertEqual(cap.stdoutLines, ["Part 1: 42"])
        XCTAssertEqual(cap.stdoutPartial, "Part 2:")
        XCTAssertTrue(cap.apply(.exit(id: 7, code: 0), nowMs: 2_250))
        XCTAssertTrue(cap.isFinished)
        XCTAssertEqual(cap.outcome, .exited(0))
        XCTAssertFalse(
            cap.apply(.output(id: 7, stream: .stdout, data: "late\n"), nowMs: 9_999))
        XCTAssertEqual(cap.elapsedMs(9_999), 1_250)
        XCTAssertEqual(cap.summary(nowMs: 9_999), "exit 0 · 1.25s · 1 line")
    }

    // core/crates/tasks/src/run_session.rs::foreign_ids_and_error_outcome
    func testForeignIdsAndErrorOutcome() {
        var cap = RunCapture(id: 7, startedMs: 0, maxLines: 100)
        XCTAssertFalse(cap.apply(.exit(id: 8, code: 0), nowMs: 10))
        XCTAssertFalse(cap.isFinished)
        cap.onOutput(stream: .stderr, data: "error: boom\n")
        cap.onError(code: .timeout, message: "deadline exceeded", nowMs: 30_000)
        XCTAssertEqual(cap.outcome, .failed(.timeout, "deadline exceeded"))
        XCTAssertEqual(cap.summary(nowMs: 99_999), "error timeout · 30.00s")
        XCTAssertEqual(cap.lineCount, 1)
    }

    // core/crates/tasks/src/run_session.rs::elapsed_saturates_on_backwards_clock
    func testElapsedSaturatesOnBackwardsClock() {
        let cap = RunCapture(id: 1, startedMs: 500, maxLines: 10)
        XCTAssertEqual(cap.elapsedMs(100), 0)
    }

    // core/crates/tasks/src/run_session.rs::format_elapsed_table
    func testFormatElapsedTable() {
        let cases: [(UInt64, String)] = [
            (0, "0ms"),
            (3, "3ms"),
            (999, "999ms"),
            (1_000, "1.00s"),
            (1_250, "1.25s"),
            (12_349, "12.34s"),
            (59_999, "59.99s"),
            (60_000, "1m00s"),
            (65_000, "1m05s"),
            (3_599_000, "59m59s"),
            (3_600_000, "1h00m"),
            (7_380_000, "2h03m"),
        ]
        for (ms, want) in cases {
            XCTAssertEqual(formatElapsed(ms), want, "\(ms)ms")
        }
    }

    // core/crates/tasks/src/run_session.rs::capture_never_panics_and_freezes_on_finish
    func testCaptureNeverPanicsAndFreezesOnFinish() {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789 \n")
        var rng = SplitMix64(seed: 0x5E5510)
        for _ in 0..<256 {
            let chunkCount = Int(rng.nextInt(upperBound: 12))
            var chunks: [String] = []
            for _ in 0..<chunkCount {
                let len = Int(rng.nextInt(upperBound: 21))
                var s = ""
                for _ in 0..<len {
                    s.append(chars[Int(rng.nextInt(upperBound: chars.count))])
                }
                chunks.append(s)
            }
            let code = Int32(bitPattern: UInt32(truncatingIfNeeded: rng.next()))
            var cap = RunCapture(id: 3, startedMs: 100, maxLines: 4)
            for chunk in chunks {
                cap.onOutput(stream: .stdout, data: chunk)
                cap.onOutput(stream: .stderr, data: chunk)
            }
            cap.onExit(code: code, nowMs: 200)
            let frozen = (cap.lineCount, cap.summary(nowMs: 200))
            for chunk in chunks {
                cap.onOutput(stream: .stdout, data: chunk)
            }
            cap.onExit(code: code &+ 1, nowMs: 300)
            XCTAssertEqual(cap.outcome, .exited(code))
            XCTAssertEqual(cap.lineCount, frozen.0)
            XCTAssertEqual(cap.summary(nowMs: 200), frozen.1)
            XCTAssertEqual(cap.elapsedMs(9_999), 100)
        }
    }
}
