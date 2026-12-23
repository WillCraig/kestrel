import XCTest

@testable import KestrelTasks

final class RunOnSaveTests: XCTestCase {
    // core/crates/tasks/src/run_on_save.rs::burst_coalesces_to_one_run
    func testBurstCoalescesToOneRun() {
        var p = RunOnSave(debounceMs: 300)
        XCTAssertEqual(p.onSaved(0, relevant: true), .schedule(300))
        XCTAssertEqual(p.onSaved(100, relevant: true), .schedule(300))
        XCTAssertEqual(p.onSaved(299, relevant: true), .schedule(300))
        XCTAssertNil(p.poll(299))
        let req = p.poll(300)
        XCTAssertNotNil(req)
        XCTAssertEqual(req?.triggeredMs, 300)
        XCTAssertTrue(p.isRunning)
        XCTAssertNil(p.poll(10_000), "one run only")
        XCTAssertNil(p.onRunFinished(400))
        XCTAssertFalse(p.isRunning)
        XCTAssertEqual(p.onSaved(500, relevant: true), .schedule(800))
    }

    // core/crates/tasks/src/run_on_save.rs::save_during_run_queues_exactly_one_rerun
    func testSaveDuringRunQueuesExactlyOneRerun() {
        var p = RunOnSave(debounceMs: 100)
        _ = p.onSaved(0, relevant: true)
        XCTAssertNotNil(p.poll(100))
        XCTAssertEqual(p.onSaved(150, relevant: true), .queued)
        XCTAssertEqual(p.onSaved(180, relevant: true), .queued)
        XCTAssertTrue(p.hasPending)
        let again = p.onRunFinished(200)
        XCTAssertNotNil(again)
        XCTAssertEqual(again?.triggeredMs, 200)
        XCTAssertTrue(p.isRunning, "rerun is in flight")
        XCTAssertNil(p.onRunFinished(260))
        XCTAssertFalse(p.hasPending)
    }

    // core/crates/tasks/src/run_on_save.rs::irrelevant_and_disabled_saves_are_ignored
    func testIrrelevantAndDisabledSavesAreIgnored() {
        var p = RunOnSave(debounceMs: 100)
        XCTAssertEqual(p.onSaved(0, relevant: false), .ignored)
        XCTAssertFalse(p.hasPending)
        _ = p.onSaved(0, relevant: true)
        XCTAssertEqual(p.onSaved(50, relevant: false), .ignored)
        XCTAssertNotNil(p.poll(100))
        _ = p.onRunFinished(120)
        p.isEnabled = false
        XCTAssertEqual(p.onSaved(200, relevant: true), .ignored)
        XCTAssertNil(p.poll(1_000))
    }

    // core/crates/tasks/src/run_on_save.rs::disabling_cancels_pending_and_cancel_pending_works
    func testDisablingCancelsPendingAndCancelPendingWorks() {
        var p = RunOnSave(debounceMs: 100)
        _ = p.onSaved(0, relevant: true)
        p.isEnabled = false
        XCTAssertFalse(p.hasPending)
        p.isEnabled = true
        _ = p.onSaved(0, relevant: true)
        p.cancelPending()
        XCTAssertNil(p.poll(1_000))
        XCTAssertNil(p.onRunFinished(0), "finish without run is a no-op")
    }

    // core/crates/tasks/src/run_on_save.rs::zero_debounce_runs_immediately
    func testZeroDebounceRunsImmediately() {
        var p = RunOnSave(debounceMs: 0)
        XCTAssertEqual(p.onSaved(42, relevant: true), .schedule(42))
        XCTAssertNotNil(p.poll(42))
    }
}
