import Foundation
import UIKit

/// Pure planning for animated scroll-to-caret (issue #32): how
/// long an animation from one offset to another should take, and
/// where the offset is at each moment. The view (`MetalEditorView`)
/// feeds these from its display link; the decisions stay pure so
/// they are unit-tested without a display.
public enum SmoothScrollPlanner {
    /// Animation duration for an offset change, in seconds. Zero
    /// (jump instantly) when smooth scrolling is off, Reduce Motion
    /// is on, the offsets already match, or either offset is
    /// non-finite. Otherwise the duration grows with distance and
    /// clamps to a range that feels like a glide without lagging
    /// behind the caret: 0.12 s for a nudge, 0.45 s across a file.
    public static func duration(
        from start: CGPoint,
        to target: CGPoint,
        smoothScrollingEnabled: Bool,
        reduceMotionEnabled: Bool
    ) -> TimeInterval {
        guard smoothScrollingEnabled, !reduceMotionEnabled else { return 0 }
        guard start.isFinite, target.isFinite, start != target else { return 0 }
        let distance = hypot(target.x - start.x, target.y - start.y)
        return min(0.45, max(0.12, distance / 2500.0))
    }

    /// Ease-out cubic progress: fast start, gentle landing. Inputs
    /// outside 0...1 clamp to the endpoints, and the endpoints are
    /// exact (0 at 0, 1 at 1 and beyond) so an animation always
    /// lands precisely on its target offset.
    public static func easedProgress(_ progress: Double) -> Double {
        let clamped = min(1, max(0, progress))
        if clamped == 0 || clamped == 1 { return clamped }
        let inverted = 1 - clamped
        return 1 - inverted * inverted * inverted
    }

    /// The offset at `progress` (0...1 raw, unclamped input is
    /// clamped by `easedProgress`) along start → target.
    public static func offset(
        from start: CGPoint,
        to target: CGPoint,
        progress: Double
    ) -> CGPoint {
        let eased = easedProgress(progress)
        if eased == 0 { return start }
        if eased == 1 { return target }
        return CGPoint(
            x: start.x + (target.x - start.x) * CGFloat(eased),
            y: start.y + (target.y - start.y) * CGFloat(eased))
    }
}

extension CGPoint {
    var isFinite: Bool {
        x.isFinite && y.isFinite
    }
}

/// One in-flight smooth scroll on a `MetalEditorView`. The view
/// stamps `startTimestamp` on its first display-link tick (the
/// link's timestamp epoch is arbitrary, so a wall-clock start
/// taken at request time would skew the first frame).
public struct SmoothScrollAnimation: Equatable {
    public var startOffset: CGPoint
    public var targetOffset: CGPoint
    public var duration: TimeInterval
    public var startTimestamp: TimeInterval?

    public init(startOffset: CGPoint, targetOffset: CGPoint, duration: TimeInterval) {
        self.startOffset = startOffset
        self.targetOffset = targetOffset
        self.duration = duration
        self.startTimestamp = nil
    }

    /// Offset for a display-link tick at `timestamp`, or the exact
    /// target once the duration has elapsed. The completion check
    /// carries a nanosecond epsilon: display-link timestamps are
    /// accumulated doubles, so `start + duration` can land a hair
    /// under the nominal end and would otherwise strand the last
    /// frame short of the target.
    public func offset(at timestamp: TimeInterval) -> CGPoint {
        guard let startTimestamp, duration > 0 else { return targetOffset }
        let progress = (timestamp - startTimestamp) / duration
        if progress >= 1 - 1e-9 { return targetOffset }
        return SmoothScrollPlanner.offset(
            from: startOffset, to: targetOffset, progress: progress)
    }

    public func isComplete(at timestamp: TimeInterval) -> Bool {
        guard let startTimestamp else { return false }
        return duration <= 0 || timestamp - startTimestamp >= duration - 1e-9
    }
}

/// Display-link-driven smooth scrolling (issue #32). Storage
/// (`smoothScrollingEnabled`, `smoothScrollAnimation`) lives in
/// `MetalEditorView.swift` next to the momentum state; this
/// extension owns the begin/advance/cancel behaviour.
extension MetalEditorView {
    /// Scrolls to `offset` (clamped to the content bounds),
    /// animating when the planner allows it and jumping instantly
    /// otherwise (setting off, Reduce Motion on, or no distance).
    /// A new request replaces any animation in flight.
    func beginSmoothScroll(to offset: CGPoint) {
        let target = pointerClampedScrollOffset(offset)
        let duration = SmoothScrollPlanner.duration(
            from: scrollOffset,
            to: target,
            smoothScrollingEnabled: smoothScrollingEnabled,
            reduceMotionEnabled: reduceMotionEnabled)
        guard duration > 0 else {
            smoothScrollAnimation = nil
            applyPointerScrollOffset(target)
            return
        }
        smoothScrollAnimation = SmoothScrollAnimation(
            startOffset: scrollOffset, targetOffset: target, duration: duration)
    }

    /// Stops any in-flight smooth scroll where it is (new pan,
    /// pointer press, document switch). Called from
    /// `cancelMomentum()` so every existing grab path cancels both.
    func cancelSmoothScroll() {
        smoothScrollAnimation = nil
    }

    /// Advances the animation for one display-link frame. Called
    /// from `displayLinkFired` alongside momentum; the first tick
    /// stamps the animation's start time.
    func advanceSmoothScroll(at timestamp: TimeInterval) {
        guard var animation = smoothScrollAnimation else { return }
        if animation.startTimestamp == nil {
            animation.startTimestamp = timestamp
            smoothScrollAnimation = animation
        }
        let offset = animation.offset(at: timestamp)
        applyPointerScrollOffset(offset)
        if animation.isComplete(at: timestamp) {
            smoothScrollAnimation = nil
        }
    }
}
