// Ported from core/crates/tasks/src/run_on_save.rs
// Rerun-on-save policy: pure debounce/coalesce state machine with an injected
// clock (no threads, no real time).

/// Default debounce window in milliseconds.
public let DEFAULT_DEBOUNCE_MS: UInt64 = 300

/// Result of reporting a save.
public enum SaveAction: Equatable, Sendable {
    /// A run is scheduled for this monotonic-ms deadline (an earlier pending
    /// deadline is kept, not extended).
    case schedule(UInt64)
    /// A run is in flight; one rerun is queued for when it finishes.
    case queued
    /// Nothing scheduled (disabled, or the path is not watched).
    case ignored
}

/// A run the caller should start now.
public struct RunRequest: Equatable, Sendable {
    /// Monotonic-ms time at which the run became due.
    public var triggeredMs: UInt64

    public init(triggeredMs: UInt64) {
        self.triggeredMs = triggeredMs
    }
}

/// Rerun-on-save state machine.
public struct RunOnSave: Equatable, Sendable {
    public var debounceMs: UInt64
    public var enabled: Bool
    public var pendingSince: UInt64?
    public var running: Bool
    public var queued: Bool

    /// A policy with the given debounce window, enabled.
    public init(debounceMs: UInt64) {
        self.debounceMs = debounceMs
        self.enabled = true
        self.pendingSince = nil
        self.running = false
        self.queued = false
    }

    /// A policy with the default debounce window, enabled.
    public init() {
        self.init(debounceMs: DEFAULT_DEBOUNCE_MS)
    }

    /// Whether scheduling is on.
    public var isEnabled: Bool {
        get { enabled }
        set {
            enabled = newValue
            if !newValue {
                pendingSince = nil
                queued = false
            }
        }
    }

    /// Whether a run is currently in flight (per this policy).
    public var isRunning: Bool {
        running
    }

    /// Whether a (re)run is scheduled or queued.
    public var hasPending: Bool {
        pendingSince != nil || queued
    }

    private func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? UInt64.max : sum
    }

    /// Reports a save of a `relevant` file at monotonic time `nowMs`.
    public mutating func onSaved(_ nowMs: UInt64, relevant: Bool) -> SaveAction {
        if !enabled || !relevant {
            return .ignored
        }
        if running {
            queued = true
            return .queued
        }
        if pendingSince == nil {
            pendingSince = nowMs
        }
        return .schedule(saturatingAdd(pendingSince ?? nowMs, debounceMs))
    }

    /// Returns a run request once the debounce deadline has passed.
    public mutating func poll(_ nowMs: UInt64) -> RunRequest? {
        if running {
            return nil
        }
        guard let since = pendingSince else { return nil }
        if nowMs >= saturatingAdd(since, debounceMs) {
            pendingSince = nil
            running = true
            return RunRequest(triggeredMs: nowMs)
        }
        return nil
    }

    /// Reports that the in-flight run finished at `nowMs`.
    public mutating func onRunFinished(_ nowMs: UInt64) -> RunRequest? {
        if !running {
            return nil
        }
        if queued && enabled {
            queued = false
            return RunRequest(triggeredMs: nowMs)
        }
        running = false
        queued = false
        return nil
    }

    /// Drops any pending/queued run. Does not affect an in-flight run.
    public mutating func cancelPending() {
        pendingSince = nil
        queued = false
    }
}
