import XCTest

@testable import Kestrel

/// Startup budget, signposts and lazy init (issue #9).
///
/// The profiler is driven by a fake monotonic clock, so every
/// duration asserted here is exact. The device-facing gate is
/// `XCTApplicationLaunchMetric` in `UITests/LaunchTests.swift`
/// (not wired into a test target yet — see that file); these unit
/// tests pin the pure logic that gate and the in-app diagnostics
/// share: interval recording, the 400/150 ms budget evaluation,
/// the rolling baseline, deferred-task ordering, and the lazy
/// loads that keep work off the first-frame path.
@MainActor
final class LaunchPerformanceTests: XCTestCase {
    /// Deterministic monotonic clock (nanoseconds).
    private final class FakeClock {
        var nowNanoseconds: UInt64 = 0
        func advance(milliseconds: Double) {
            nowNanoseconds += UInt64(milliseconds * 1_000_000)
        }
    }

    private func makeProfiler(clock: FakeClock) -> LaunchProfiler {
        LaunchProfiler(nowNanoseconds: { clock.nowNanoseconds })
    }

    // MARK: - Profiler intervals

    func testBeginEndRecordsExactDuration() {
        let clock = FakeClock()
        let profiler = makeProfiler(clock: clock)

        profiler.begin(.coreInit)
        clock.advance(milliseconds: 42)
        profiler.end(.coreInit)

        XCTAssertEqual(profiler.durationMilliseconds(for: .coreInit), 42)
        XCTAssertEqual(profiler.snapshot.durationMilliseconds(for: .coreInit), 42)
    }

    func testWithIntervalRecordsAndReturnsValue() {
        let clock = FakeClock()
        let profiler = makeProfiler(clock: clock)

        let value = profiler.withInterval(.sessionRestore) { () -> Int in
            clock.advance(milliseconds: 7)
            return 99
        }

        XCTAssertEqual(value, 99)
        XCTAssertEqual(profiler.durationMilliseconds(for: .sessionRestore), 7)
    }

    func testFirstCompletedDurationWins() {
        let clock = FakeClock()
        let profiler = makeProfiler(clock: clock)

        profiler.begin(.launch)
        clock.advance(milliseconds: 100)
        profiler.end(.launch)
        // A later window must not restart or overwrite launch numbers.
        profiler.begin(.launch)
        clock.advance(milliseconds: 900)
        profiler.end(.launch)

        XCTAssertEqual(profiler.durationMilliseconds(for: .launch), 100)
    }

    func testEndWithoutBeginIsNoOp() {
        let profiler = makeProfiler(clock: FakeClock())
        profiler.end(.coreInit)
        XCTAssertNil(profiler.durationMilliseconds(for: .coreInit))
    }

    func testMarkFirstFrameEndsLaunchFromProcessStartAndFiresOnce() {
        let clock = FakeClock()
        let profiler = makeProfiler(clock: clock)
        var handlerCalls = 0
        profiler.whenFirstFrameReady { handlerCalls += 1 }

        clock.advance(milliseconds: 250)
        profiler.markFirstFrame()
        clock.advance(milliseconds: 500)
        profiler.markFirstFrame()
        profiler.whenFirstFrameReady { handlerCalls += 1 }

        XCTAssertEqual(handlerCalls, 2, "queued handler once + late handler immediately")
        XCTAssertTrue(profiler.hasMarkedFirstFrame)
        XCTAssertEqual(profiler.durationMilliseconds(for: .launch), 250)
        XCTAssertEqual(profiler.durationMilliseconds(for: .firstFrame), 250)
        XCTAssertEqual(profiler.snapshot.totalLaunchMilliseconds, 250)
    }

    func testMarkFirstFrameRespectsExplicitFirstFrameBegin() {
        let clock = FakeClock()
        let profiler = makeProfiler(clock: clock)

        clock.advance(milliseconds: 100)
        profiler.begin(.firstFrame)
        clock.advance(milliseconds: 60)
        profiler.markFirstFrame()

        XCTAssertEqual(profiler.durationMilliseconds(for: .firstFrame), 60)
        XCTAssertEqual(profiler.durationMilliseconds(for: .launch), 160)
    }

    // MARK: - Budget gate

    func testColdBudgetIs400WarmIs150() {
        let budget = StartupBudget.default
        XCTAssertEqual(budget.totalMilliseconds(for: .cold), 400)
        XCTAssertEqual(budget.totalMilliseconds(for: .warm), 150)
        XCTAssertEqual(budget.limitMilliseconds(for: .coreInit, kind: .cold), 100)
        XCTAssertEqual(budget.limitMilliseconds(for: .sessionRestore, kind: .warm), 100)
    }

    func testEvaluationPassesWithinColdBudgetAndFailsOver() {
        func evaluate(_ total: Double) -> StartupBudgetEvaluation {
            StartupBudgetEvaluator.evaluate(
                kind: .cold, totalLaunchMilliseconds: total,
                coreInitMilliseconds: 20, sessionRestoreMilliseconds: 30)
        }
        XCTAssertTrue(evaluate(399).isWithinBudget)
        XCTAssertTrue(evaluate(400).isWithinBudget, "boundary belongs to the budget")
        let over = evaluate(401)
        XCTAssertFalse(over.isWithinBudget)
        XCTAssertEqual(over.assessment(for: .launch)?.status, .exceeded)
        XCTAssertEqual(over.totalMilliseconds, 401)
    }

    func testEvaluationWarmLaunchUses150Limit() {
        let warm = StartupBudgetEvaluator.evaluate(
            kind: .warm, totalLaunchMilliseconds: 200,
            coreInitMilliseconds: 1, sessionRestoreMilliseconds: 1)
        XCTAssertFalse(warm.isWithinBudget)
        XCTAssertEqual(warm.assessment(for: .launch)?.limitMilliseconds, 150)
    }

    func testSubIntervalOverAllocationFailsEvaluation() {
        let evaluation = StartupBudgetEvaluator.evaluate(
            kind: .cold, totalLaunchMilliseconds: 200,
            coreInitMilliseconds: 101, sessionRestoreMilliseconds: 10)
        XCTAssertFalse(evaluation.isWithinBudget)
        XCTAssertEqual(evaluation.assessment(for: .coreInit)?.status, .exceeded)
        XCTAssertEqual(evaluation.assessment(for: .launch)?.status, .withinBudget)
    }

    func testMissingTotalIsNotWithinBudgetButMissingSubIntervalIsNoData() {
        let missing = StartupBudgetEvaluator.evaluate(
            kind: .cold,
            snapshot: LaunchSnapshot(durationsMilliseconds: [.coreInit: 5]))
        XCTAssertFalse(missing.isWithinBudget, "no launch total, no pass")
        XCTAssertEqual(missing.assessment(for: .launch)?.status, .noData)

        let totalOnly = StartupBudgetEvaluator.evaluate(
            kind: .cold, totalLaunchMilliseconds: 120)
        XCTAssertTrue(totalOnly.isWithinBudget)
        XCTAssertEqual(totalOnly.assessment(for: .sessionRestore)?.status, .noData)
    }

    // MARK: - Baseline

    func testBaselineMedianOddEvenAndEmpty() {
        XCTAssertNil(LaunchBaseline().medianMilliseconds(for: .cold))
        XCTAssertEqual(
            LaunchBaseline(coldSamplesMilliseconds: [300, 100, 200]).medianMilliseconds(for: .cold),
            200)
        XCTAssertEqual(
            LaunchBaseline(coldSamplesMilliseconds: [100, 200, 300, 400]).medianMilliseconds(for: .cold),
            250)
    }

    func testBaselineCapsSamplesAndIgnoresNegative() {
        var baseline = LaunchBaseline()
        baseline = baseline.recording(-1, for: .cold)
        XCTAssertTrue(baseline.coldSamplesMilliseconds.isEmpty)
        for sample in 0..<25 {
            baseline = baseline.recording(Double(sample), for: .cold)
        }
        XCTAssertEqual(baseline.coldSamplesMilliseconds.count, LaunchBaseline.maxSamplesPerKind)
        XCTAssertEqual(baseline.coldSamplesMilliseconds.first, 5, "oldest samples drop off")
    }

    func testBaselinePersistsToUserDefaults() {
        let suiteName = "com.willcraig.kestrel.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        LaunchBaseline.record(310, for: .cold, defaults: defaults)
        LaunchBaseline.record(290, for: .cold, defaults: defaults)
        LaunchBaseline.record(120, for: .warm, defaults: defaults)

        let loaded = LaunchBaseline.load(from: defaults)
        XCTAssertEqual(loaded.coldSamplesMilliseconds, [310, 290])
        XCTAssertEqual(loaded.medianMilliseconds(for: .cold), 300)
        XCTAssertEqual(loaded.medianMilliseconds(for: .warm), 120)
    }

    // MARK: - Deferred tasks

    func testDeferredTasksRunInPriorityOrderAfterTriggerOnlyOnce() {
        let scheduler = DeferredStartupTasks()
        var ran: [String] = []
        scheduler.register(name: "second", priority: 20) { ran.append("second") }
        scheduler.register(name: "first", priority: 10) { ran.append("first") }
        scheduler.register(name: "also-first", priority: 10) { ran.append("also-first") }

        XCTAssertEqual(ran, [], "nothing runs before the first frame")
        XCTAssertEqual(scheduler.pendingNames, ["first", "also-first", "second"])

        scheduler.runDeferredTasks()
        scheduler.runDeferredTasks()
        XCTAssertEqual(ran, ["first", "also-first", "second"])
        XCTAssertTrue(scheduler.hasRun)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testRegisterAfterRunExecutesImmediately() {
        let scheduler = DeferredStartupTasks()
        scheduler.runDeferredTasks()
        var ran = false
        scheduler.register(name: "late") { ran = true }
        XCTAssertTrue(ran)
    }

    func testSchedulerRunsWhenFirstFrameMarked() {
        let clock = FakeClock()
        let profiler = makeProfiler(clock: clock)
        let scheduler = DeferredStartupTasks()
        scheduler.runWhenFirstFrameReady(profiler: profiler)
        var ran = false
        scheduler.register(name: "task") { ran = true }

        XCTAssertFalse(ran)
        profiler.markFirstFrame()
        XCTAssertTrue(ran)
    }

    // MARK: - Lazy init

    func testKestrelCoreBufferIsCreatedOnFirstUseNotAtInit() {
        let core = KestrelCore()
        XCTAssertFalse(core.hasCreatedBuffer, "init must not pay kestrel_buffer_new")
        _ = core.version
        XCTAssertFalse(core.hasCreatedBuffer, "version needs no buffer")
        XCTAssertEqual(core.characterCount, 0)
        XCTAssertTrue(core.hasCreatedBuffer, "first buffer use creates it")
    }

    func testRemoteHostStoreDeferredLoad() throws {
        let suiteName = "com.willcraig.kestrel.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fakeKeys = InMemorySSHKeyStore()

        let seeding = RemoteHostStore(defaults: defaults, keyStore: fakeKeys)
        let key = try seeding.generateKey(label: "lazy-test")
        try seeding.saveHost(RemoteHost(
            name: "AoC Mac", host: "macbook.local", username: "will",
            roots: ["/tmp/aoc"], keyID: key.id))

        let deferred = RemoteHostStore(
            defaults: defaults, keyStore: fakeKeys, deferLoadUntilNeeded: true)
        XCTAssertFalse(deferred.isLoaded)
        XCTAssertTrue(deferred.hosts.isEmpty, "persisted JSON not decoded before first frame path")
        XCTAssertTrue(deferred.keys.isEmpty)

        deferred.ensureLoaded()
        XCTAssertTrue(deferred.isLoaded)
        XCTAssertEqual(deferred.hosts.map(\.name), ["AoC Mac"])
        XCTAssertEqual(deferred.keys.map(\.id), [key.id])

        deferred.ensureLoaded()
        XCTAssertEqual(deferred.hosts.count, 1, "ensureLoaded is idempotent")
    }
}

