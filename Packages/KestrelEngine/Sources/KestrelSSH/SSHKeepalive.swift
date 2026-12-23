// Pure keepalive idle/count state machine. The live connection drives this
// with a monotonic clock; tests drive it with an injectable fake clock.
import Foundation

struct SSHKeepaliveTracker {
    enum Action: Equatable {
        case none
        case send
        case timeout
    }

    let intervalNanos: UInt64
    let countMax: Int
    private var nextDeadline: UInt64?
    private(set) var missed: Int = 0

    init(interval: Duration, countMax: Int, now: UInt64) {
        let nanos = sshDurationNanoseconds(interval)
        self.intervalNanos = nanos
        self.countMax = max(1, countMax)
        if nanos > 0 {
            self.nextDeadline = sshSaturatingAdd(now, nanos)
        }
    }

    var isEnabled: Bool { intervalNanos > 0 }

    var nextWakeNanos: UInt64? { nextDeadline }

    /// Any inbound packet resets the idle interval and missed counter.
    mutating func noteInbound(now: UInt64) {
        missed = 0
        if intervalNanos > 0 {
            nextDeadline = sshSaturatingAdd(now, intervalNanos)
        }
    }

    /// Advances the state machine to `now`. Returns `.send` when a keepalive
    /// request should be sent, or `.timeout` once `countMax` consecutive
    /// keepalives have gone unanswered across full intervals.
    mutating func tick(now: UInt64) -> Action {
        guard intervalNanos > 0, let deadline = nextDeadline else { return .none }
        guard now >= deadline else { return .none }
        if missed >= countMax {
            return .timeout
        }
        missed += 1
        nextDeadline = sshSaturatingAdd(now, intervalNanos)
        return .send
    }
}

func sshSaturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? UInt64.max : sum
}

/// SSH_MSG_GLOBAL_REQUEST "keepalive@openssh.com" with want_reply = true.
func sshKeepaliveRequestPayload() -> [UInt8] {
    var writer = SSHWriter()
    writer.writeByte(SSHMessage.globalRequest)
    writer.writeString("keepalive@openssh.com")
    writer.writeBoolean(true)
    return writer.bytes
}
