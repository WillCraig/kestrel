import Foundation

/// Exponential-decay momentum for pan scrolling (issue #7).
///
/// Pure value state: the view feeds it the pan gesture's velocity
/// when the gesture ends, then calls `tick(dt:)` once per display
/// link frame (the editor's link already runs at up to 120 Hz on
/// ProMotion) and adds the returned delta to its scroll offset,
/// clamping to the content bounds. Reaching a bound mid-flight is
/// detected by the view, which zeroes that velocity axis via
/// `setVelocity(x:y:)`.
public struct MomentumScroller: Equatable {
    /// Scroll velocity in points per second (content-offset space:
    /// positive x/y scrolls towards the end of the content).
    public var velocity: CGPoint = .zero
    /// Exponential decay rate (1/s): velocity multiplies by
    /// `exp(-decayRate * dt)` each tick. 2.2 gives a ~0.45 s time
    /// constant — a confident flick glides and settles, a slow
    /// release stops almost immediately.
    public var decayRate: CGFloat = 2.2
    /// Below this speed (points per second) the scroll is finished.
    public var minimumSpeed: CGFloat = 5

    public init(decayRate: CGFloat = 2.2, minimumSpeed: CGFloat = 5) {
        self.decayRate = decayRate
        self.minimumSpeed = minimumSpeed
    }

    /// Whether a momentum scroll is in flight.
    public var isActive: Bool {
        hypot(velocity.x, velocity.y) >= minimumSpeed
    }

    /// Starts (or replaces) a momentum scroll from a scroll velocity.
    /// A velocity below `minimumSpeed` starts nothing. With
    /// Reduce Motion on (issue #5) nothing starts either: the
    /// glide is exactly the vestibular motion that setting
    /// disables, so the scroll stops where the finger lifted.
    public mutating func begin(velocity: CGPoint, reduceMotionEnabled: Bool = false) {
        guard !reduceMotionEnabled else {
            self.velocity = .zero
            return
        }
        self.velocity = velocity
        if !isActive { self.velocity = .zero }
    }

    /// Stops any in-flight momentum immediately (new touch, new pan).
    public mutating func cancel() {
        velocity = .zero
    }

    /// Overrides one or both velocity axes (e.g. zeroing x when the
    /// scroll hits the horizontal content bound).
    public mutating func setVelocity(x: CGFloat? = nil, y: CGFloat? = nil) {
        if let x { velocity.x = sanitized(x) }
        if let y { velocity.y = sanitized(y) }
        if !isActive { velocity = .zero }
    }

    /// Advances the scroll by `dt` seconds and returns the offset
    /// delta for this frame. Velocity decays exponentially; once it
    /// drops below `minimumSpeed` it is zeroed and later ticks
    /// return `.zero`. Non-positive or non-finite `dt` is a no-op so
    /// a stalled display link can never produce an unbounded jump.
    public mutating func tick(dt: CGFloat) -> CGPoint {
        guard isActive, dt > 0, dt.isFinite else {
            if !dt.isFinite { velocity = .zero }
            return .zero
        }
        let delta = CGPoint(x: velocity.x * dt, y: velocity.y * dt)
        let factor = exp(-decayRate * dt)
        velocity = CGPoint(x: velocity.x * factor, y: velocity.y * factor)
        if !isActive { velocity = .zero }
        return delta
    }

    private func sanitized(_ value: CGFloat) -> CGFloat {
        value.isFinite ? value : 0
    }
}
