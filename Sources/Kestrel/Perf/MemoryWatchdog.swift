import Combine
import Darwin
import Foundation
import UIKit
import os

/// Available-memory thresholds (bytes) at which the watchdog escalates.
/// Sanitized on init: `criticalAvailableBytes` always ends up strictly
/// below `elevatedAvailableBytes`, both at least 1, so classification
/// can never be inverted or stuck.
public struct MemoryPressureThresholds: Equatable {
    /// Below this many available bytes the level is at least `.elevated`.
    public var elevatedAvailableBytes: UInt64
    /// Below this many available bytes the level is `.critical`.
    public var criticalAvailableBytes: UInt64

    public init(
        elevatedAvailableBytes: UInt64 = 1024 * 1024 * 1024,
        criticalAvailableBytes: UInt64 = 512 * 1024 * 1024
    ) {
        let elevated = max(elevatedAvailableBytes, 2)
        self.elevatedAvailableBytes = elevated
        self.criticalAvailableBytes = min(max(criticalAvailableBytes, 1), elevated - 1)
    }

    public static let `default` = MemoryPressureThresholds()
}

/// How much memory headroom the process currently has, cheapest first.
/// Ordered so `max` picks the worse of two levels.
public enum MemoryPressureLevel: Int, Comparable, CaseIterable {
    case normal = 0
    case elevated = 1
    case critical = 2

    public static func < (lhs: MemoryPressureLevel, rhs: MemoryPressureLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Classifies `availableBytes`. Boundary values belong to the better
    /// level: exactly `elevatedAvailableBytes` free is still `.normal`.
    public static func level(
        availableBytes: UInt64,
        thresholds: MemoryPressureThresholds = .default
    ) -> MemoryPressureLevel {
        if availableBytes < thresholds.criticalAvailableBytes {
            return .critical
        }
        if availableBytes < thresholds.elevatedAvailableBytes {
            return .elevated
        }
        return .normal
    }

    /// Short user-facing label (inspector, diagnostics).
    public var displayName: String {
        switch self {
        case .normal: return "Normal"
        case .elevated: return "Low"
        case .critical: return "Critical"
        }
    }
}

/// Watches process memory headroom so large files degrade *before*
/// jetsam kills the app (issue #13).
///
/// Sources, both feeding the pure `MemoryPressureLevel.level`
/// classification:
/// - polling `os_proc_available_memory()` (iOS 13+, deployment target is
///   iOS 17) on a 2 s timer, started explicitly via `startPolling()`;
/// - `UIApplication.didReceiveMemoryWarningNotification`, which samples
///   immediately and guarantees at least `.elevated` until the next poll
///   proves there is headroom again.
///
/// The sampler is injectable so unit tests drive thresholds
/// deterministically without depending on the host Mac's memory.
/// Not thread-safe: poll and read from the main thread, matching the
/// single-threaded contract of `EngineBuffer`.
public final class MemoryWatchdog: ObservableObject {
    /// App-wide watchdog. Windows share it: every window polls the same
    /// process-wide `os_proc_available_memory()` value, so one timer and
    /// one level serve all scenes.
    public static let shared = MemoryWatchdog()

    /// Default poll cadence. Cheap enough (one syscall + one signpost)
    /// to run forever while any editor window is on screen.
    public static let defaultPollInterval: TimeInterval = 2.0

    @Published public private(set) var level: MemoryPressureLevel
    @Published public private(set) var availableBytes: UInt64

    public let thresholds: MemoryPressureThresholds

    private let availableMemoryProvider: () -> UInt64
    private let notificationCenter: NotificationCenter
    private var memoryWarningObserver: NSObjectProtocol?
    private var timer: Timer?
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "Memory")

    public init(
        thresholds: MemoryPressureThresholds = .default,
        availableMemoryProvider: @escaping () -> UInt64 = {
            UInt64(os_proc_available_memory())
        },
        notificationCenter: NotificationCenter = .default,
        observeMemoryWarnings: Bool = true
    ) {
        self.thresholds = thresholds
        self.availableMemoryProvider = availableMemoryProvider
        self.notificationCenter = notificationCenter
        let sampled = availableMemoryProvider()
        self.availableBytes = sampled
        self.level = MemoryPressureLevel.level(
            availableBytes: sampled, thresholds: thresholds)
        if observeMemoryWarnings {
            memoryWarningObserver = notificationCenter.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleMemoryWarning()
            }
        }
    }

    deinit {
        timer?.invalidate()
        if let memoryWarningObserver {
            notificationCenter.removeObserver(memoryWarningObserver)
        }
    }

    /// Whether the polling timer is running.
    public var isPolling: Bool { timer != nil }

    /// Samples available memory now and republishes `level`.
    public func pollOnce() {
        let sampled: UInt64 = signposter.withIntervalSignpost("MemoryPoll") {
            availableMemoryProvider()
        }
        availableBytes = sampled
        level = MemoryPressureLevel.level(
            availableBytes: sampled, thresholds: thresholds)
    }

    /// Reacts to a system memory warning: sample immediately, and never
    /// report `.normal` on the strength of that sample alone — the
    /// system just told us memory is scarce.
    public func handleMemoryWarning() {
        pollOnce()
        if level == .normal {
            level = .elevated
        }
    }

    /// Starts the polling timer (no-op if already running) and samples
    /// once immediately so `level` is never stale on first read.
    public func startPolling(interval: TimeInterval = MemoryWatchdog.defaultPollInterval) {
        guard timer == nil else { return }
        pollOnce()
        let timer = Timer(fire: Date(timeIntervalSinceNow: interval),
                          interval: interval,
                          repeats: true) { [weak self] _ in
            self?.pollOnce()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Stops the polling timer. The last sampled `level` is retained.
    public func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
}
