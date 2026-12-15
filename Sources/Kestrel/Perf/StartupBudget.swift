import Foundation

/// Whether a launch was cold (process freshly started, caches cold)
/// or warm (process/idle caches resident). Only the total budget
/// differs; sub-interval allocations are shared.
public enum LaunchKind: String, CaseIterable {
    case cold
    case warm
}

/// The startup-time budget (issue #9): cold launch to an editable
/// editor in under 400 ms, warm in under 150 ms, measured on device.
/// Sub-budgets allocate that total: core init and session restore
/// each get 100 ms so neither can silently eat the whole launch.
/// All numbers live here so a budget change is a one-line review.
public struct StartupBudget: Equatable {
    /// Process start → first editable frame, cold launch.
    public var coldLaunchMilliseconds: Double
    /// Process start → first editable frame, warm launch.
    public var warmLaunchMilliseconds: Double
    /// `kestrel_buffer_new` on first core use.
    public var coreInitMilliseconds: Double
    /// Scene-state restore for the first window.
    public var sessionRestoreMilliseconds: Double

    public init(
        coldLaunchMilliseconds: Double = 400,
        warmLaunchMilliseconds: Double = 150,
        coreInitMilliseconds: Double = 100,
        sessionRestoreMilliseconds: Double = 100
    ) {
        self.coldLaunchMilliseconds = coldLaunchMilliseconds
        self.warmLaunchMilliseconds = warmLaunchMilliseconds
        self.coreInitMilliseconds = coreInitMilliseconds
        self.sessionRestoreMilliseconds = sessionRestoreMilliseconds
    }

    public static let `default` = StartupBudget()

    public func totalMilliseconds(for kind: LaunchKind) -> Double {
        switch kind {
        case .cold: return coldLaunchMilliseconds
        case .warm: return warmLaunchMilliseconds
        }
    }

    public func limitMilliseconds(for interval: LaunchInterval, kind: LaunchKind) -> Double {
        switch interval {
        case .launch, .firstFrame:
            return totalMilliseconds(for: kind)
        case .coreInit:
            return coreInitMilliseconds
        case .sessionRestore:
            return sessionRestoreMilliseconds
        }
    }
}

/// Per-interval verdict against a `StartupBudget`.
public enum BudgetStatus: Equatable {
    case withinBudget
    case exceeded
    /// The interval never completed, so there is nothing to gate on.
    /// A missing total is a failed launch measurement; missing
    /// sub-intervals are surfaced, not hidden.
    case noData
}

/// One interval's measured duration versus its limit.
public struct IntervalBudgetAssessment: Equatable {
    public let interval: LaunchInterval
    public let actualMilliseconds: Double?
    public let limitMilliseconds: Double

    public var status: BudgetStatus {
        guard let actualMilliseconds else { return .noData }
        return actualMilliseconds <= limitMilliseconds ? .withinBudget : .exceeded
    }

    public init(
        interval: LaunchInterval,
        actualMilliseconds: Double?,
        limitMilliseconds: Double
    ) {
        self.interval = interval
        self.actualMilliseconds = actualMilliseconds
        self.limitMilliseconds = limitMilliseconds
    }
}

/// Full budget evaluation for one launch. `isWithinBudget` requires
/// the total (launch→first-frame) to be present and within budget,
/// and no recorded sub-interval to exceed its allocation.
public struct StartupBudgetEvaluation: Equatable {
    public let kind: LaunchKind
    public let budget: StartupBudget
    public let assessments: [IntervalBudgetAssessment]

    public var totalMilliseconds: Double? {
        assessments.first { $0.interval == .launch }?.actualMilliseconds
            ?? assessments.first { $0.interval == .firstFrame }?.actualMilliseconds
    }

    public var isWithinBudget: Bool {
        guard totalMilliseconds != nil else { return false }
        return assessments.allSatisfy { $0.status != .exceeded }
    }

    public func assessment(for interval: LaunchInterval) -> IntervalBudgetAssessment? {
        assessments.first { $0.interval == interval }
    }
}

/// Pure budget gate (issue #9): snapshot in, verdict out. Unit-tested
/// without a device; this is the in-process gate used for
/// diagnostics (`LaunchProfiler`/`LaunchBaseline` below). There is
/// deliberately no `XCTApplicationLaunchMetric` UI test: a
/// baseline-less measure test enforces nothing on a fresh CI
/// checkout, and its 400/150 ms budgets are device numbers, not
/// simulator ones.
public enum StartupBudgetEvaluator {
    public static func evaluate(
        kind: LaunchKind,
        snapshot: LaunchSnapshot,
        budget: StartupBudget = .default
    ) -> StartupBudgetEvaluation {
        let intervals: [LaunchInterval] = [.launch, .coreInit, .sessionRestore, .firstFrame]
        let assessments = intervals.map { interval in
            IntervalBudgetAssessment(
                interval: interval,
                actualMilliseconds: snapshot.durationMilliseconds(for: interval)
                    ?? (interval == .launch ? snapshot.durationsMilliseconds[.firstFrame] : nil),
                limitMilliseconds: budget.limitMilliseconds(for: interval, kind: kind))
        }
        return StartupBudgetEvaluation(kind: kind, budget: budget, assessments: assessments)
    }

    public static func evaluate(
        kind: LaunchKind,
        totalLaunchMilliseconds: Double?,
        coreInitMilliseconds: Double? = nil,
        sessionRestoreMilliseconds: Double? = nil,
        budget: StartupBudget = .default
    ) -> StartupBudgetEvaluation {
        evaluate(
            kind: kind,
            snapshot: LaunchSnapshot(durationsMilliseconds: [
                .launch: totalLaunchMilliseconds,
                .coreInit: coreInitMilliseconds,
                .sessionRestore: sessionRestoreMilliseconds,
            ].compactMapValues { $0 }),
            budget: budget)
    }
}

/// Rolling on-device baseline of launch totals (issue #9). The
/// `XCTApplicationLaunchMetric` baseline lives in the test plan;
/// this is the lighter in-app record (last 20 samples per kind,
/// median reported) persisted in `UserDefaults` so a diagnostics
/// read, or a human with Instruments, can see drift without a
/// test run. Samples are only ever appended by a completed launch.
public struct LaunchBaseline: Codable, Equatable {
    public static let defaultsKey = "kestrel.launchBaseline.v1"
    /// Samples retained per kind; older ones drop off (FIFO).
    public static let maxSamplesPerKind = 20

    public var coldSamplesMilliseconds: [Double] = []
    public var warmSamplesMilliseconds: [Double] = []

    public init(coldSamplesMilliseconds: [Double] = [], warmSamplesMilliseconds: [Double] = []) {
        self.coldSamplesMilliseconds = coldSamplesMilliseconds
        self.warmSamplesMilliseconds = warmSamplesMilliseconds
    }

    public func samples(for kind: LaunchKind) -> [Double] {
        switch kind {
        case .cold: return coldSamplesMilliseconds
        case .warm: return warmSamplesMilliseconds
        }
    }

    /// Median launch total for a kind, or nil with no samples.
    /// Median (not mean) so one slow, loaded launch cannot move it.
    public func medianMilliseconds(for kind: LaunchKind) -> Double? {
        let sorted = samples(for: kind).sorted()
        guard !sorted.isEmpty else { return nil }
        let mid = sorted.count / 2
        if sorted.count.isOdd { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// Returns a copy with one completed launch appended (capped).
    public func recording(_ milliseconds: Double, for kind: LaunchKind) -> LaunchBaseline {
        var copy = self
        guard milliseconds >= 0 else { return copy }
        switch kind {
        case .cold:
            copy.coldSamplesMilliseconds.append(milliseconds)
            if copy.coldSamplesMilliseconds.count > Self.maxSamplesPerKind {
                copy.coldSamplesMilliseconds.removeFirst(
                    copy.coldSamplesMilliseconds.count - Self.maxSamplesPerKind)
            }
        case .warm:
            copy.warmSamplesMilliseconds.append(milliseconds)
            if copy.warmSamplesMilliseconds.count > Self.maxSamplesPerKind {
                copy.warmSamplesMilliseconds.removeFirst(
                    copy.warmSamplesMilliseconds.count - Self.maxSamplesPerKind)
            }
        }
        return copy
    }

    public static func load(from defaults: UserDefaults = .standard) -> LaunchBaseline {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(LaunchBaseline.self, from: data)
        else { return LaunchBaseline() }
        return decoded
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Records a completed launch total into persisted baseline.
    public static func record(
        _ milliseconds: Double,
        for kind: LaunchKind,
        defaults: UserDefaults = .standard
    ) {
        load(from: defaults)
            .recording(milliseconds, for: kind)
            .save(to: defaults)
    }
}

private extension Int {
    var isOdd: Bool { self % 2 == 1 }
}
