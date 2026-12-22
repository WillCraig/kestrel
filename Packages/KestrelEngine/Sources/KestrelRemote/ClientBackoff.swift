// Exponential backoff with jitter for reconnects.
// Ported from core/crates/remote/src/client/backoff.rs.
import Foundation

/// Reconnect policy: exponential growth from `initial`, capped at `max`,
/// with symmetric jitter of `jitter` (a fraction in 0...1).
public struct BackoffPolicy: Equatable, Sendable {
    /// Delay after the first failure.
    public var initial: Duration
    /// Hard cap on any single delay (applied after jitter).
    public var max: Duration
    /// Growth factor per attempt (e.g. `2.0` doubles each time).
    public var multiplier: Double
    /// Jitter fraction: actual delay is scaled by a factor in
    /// `[1 - jitter, 1 + jitter]`.
    public var jitter: Double

    public init(
        initial: Duration = .milliseconds(200),
        max: Duration = .seconds(30),
        multiplier: Double = 2.0,
        jitter: Double = 0.2
    ) {
        self.initial = initial
        self.max = max
        self.multiplier = multiplier
        self.jitter = jitter
    }

    public static let `default` = BackoffPolicy()

    /// Delay for `attempt` (0-based) given a random fraction in `[0, 1)`.
    ///
    /// `base = min(initial * multiplier^attempt, max)`, then scaled by
    /// `(1 - jitter) + 2 * jitter * jitterFraction`, then capped at `max`
    /// again so jitter can never exceed the ceiling.
    public func delay(attempt: UInt32, jitterFraction: Double) -> Duration {
        let maxMs = durationMilliseconds(max)
        let initialMs = durationMilliseconds(initial)
        let exponent = Double(Int32(clamping: attempt))
        let grown = initialMs * pow(multiplier, exponent)
        let baseMs = Swift.max(0.0, Swift.min(grown, maxMs))
        let clampedJitter = Swift.min(1.0, Swift.max(0.0, jitter))
        let fraction = jitterFraction.isFinite
            ? Swift.min(1.0, Swift.max(0.0, jitterFraction))
            : 0.0
        let factor = (1.0 - clampedJitter) + 2.0 * clampedJitter * fraction
        let ms = Swift.max(0.0, Swift.min(baseMs * factor, maxMs))
        return .nanoseconds(Int64((ms * 1_000_000.0).rounded()))
    }
}

private func durationMilliseconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) * 1000.0
        + Double(components.attoseconds) / 1_000_000_000_000_000.0
}

/// Stateful exponential backoff generator. Holds the attempt counter and
/// PRNG state; call `reset` after a successful connection.
public struct Backoff: Sendable {
    public let policy: BackoffPolicy
    private(set) public var attempt: UInt32
    private var state: UInt64

    /// Creates a generator with a fixed default seed.
    public init(policy: BackoffPolicy) {
        self.init(policy: policy, seed: 0x9E37_79B9_7F4A_7C15)
    }

    /// Creates a generator with an explicit PRNG seed.
    public init(policy: BackoffPolicy, seed: UInt64) {
        self.policy = policy
        self.attempt = 0
        self.state = seed == 0 ? 0x2545_F491_4F6C_DD1D : seed
    }

    /// Next delay, advancing the attempt counter and PRNG (xorshift64*).
    public mutating func nextDelay() -> Duration {
        var x = state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        let mixed = x &* 0x2545_F491_4F6C_DD1D
        let fraction = Double(mixed >> 11) / Double(UInt64(1) << 53)
        let delay = policy.delay(attempt: attempt, jitterFraction: fraction)
        if attempt < UInt32.max { attempt += 1 }
        return delay
    }

    /// Restarts the sequence (call after a successful connect).
    public mutating func reset() {
        attempt = 0
    }
}
