// SSH session channels: open, request exec, data/extended-data/window
// management, exit status, EOF/close, bounded stderr tail, and close
// timeouts. The connection reader thread feeds events into each channel;
// callers wait on the channel's condition variable (no actor hops in the
// packet path).
import Foundation

/// Events delivered by an open SSH session channel.
public enum SSHChannelEvent: Equatable, Sendable {
    /// Remote stdout data.
    case data([UInt8])
    /// Remote extended data (data type 1 is stderr).
    case extendedData(type: UInt32, data: [UInt8])
    /// Exit status reported by an `exit-status` channel request.
    case exitStatus(UInt32)
    /// Exit signal reported by an `exit-signal` channel request.
    case exitSignal(name: String, coreDumped: Bool, message: String, language: String)
    /// The peer will send no more data.
    case eof
    /// The channel is closed (terminal event, delivered once).
    case closed
    /// A channel request succeeded.
    case requestSuccess
    /// A channel request failed.
    case requestFailure
}

/// One SSH session channel on an `SshConnection`.
///
/// Marked `@unchecked Sendable`: all mutable state is guarded by
/// `condition`, and packet writes are serialized by the connection core.
public final class SSHChannel: @unchecked Sendable {
    /// Client-side (local) channel number.
    public let channelID: UInt32
    weak var core: SSHConnectionCore?

    private let condition = NSCondition()
    private enum OpenState {
        case opening
        case open
        case failed(SSHError)
    }
    private var openState: OpenState = .opening
    private var remoteChannelID: UInt32?
    private var remoteWindow: UInt32 = 0
    private var remoteMaxPacket: UInt32 = SSHDefaults.channelMaxPacket
    private let initialWindow: UInt32
    private var localWindow: UInt32
    private var consumedSinceAdjust: UInt32 = 0
    private var events: [SSHChannelEvent] = []
    private var closedEventQueued = false
    private var closed = false
    private var sentEOF = false
    private var sentClose = false
    private var receivedClose = false
    private var receivedEOF = false
    private var requestWaiting = false
    private var requestReply: Bool?
    private var terminalError: SSHError?
    private var exitStatusValue: UInt32?
    private var stderrTailBytes: [UInt8] = []
    private let stderrTailLimit = SSHDefaults.stderrTailBytes

    init(localID: UInt32, core: SSHConnectionCore, initialWindow: UInt32) {
        self.channelID = localID
        self.core = core
        self.initialWindow = initialWindow
        self.localWindow = initialWindow
    }

    /// True once the channel is closed (locally or by the peer/connection).
    public var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    /// Exit status reported by the remote command, if any.
    public var exitCode: UInt32? {
        condition.lock()
        defer { condition.unlock() }
        return exitStatusValue
    }

    /// Most recent `stderrTailBytes` of extended data (bounded, 16 KiB).
    public var stderrTail: [UInt8] {
        condition.lock()
        defer { condition.unlock() }
        return stderrTailBytes
    }

    public var stderrTailText: String {
        String(decoding: stderrTail, as: UTF8.self)
    }

    /// Sends data on the channel, respecting the peer's window and max packet
    /// size. `timeout == .zero` waits unbounded.
    public func send(_ data: [UInt8], timeout: Duration = .zero) throws {
        let deadline = SSHDeadline(timeout: timeout)
        try sendData(data, deadline: deadline, operation: "SSHChannel.send")
    }

    /// Sends extended data (type 1 = stderr) on the channel.
    public func sendExtended(type: UInt32 = 1, data: [UInt8], timeout: Duration = .zero) throws {
        let deadline = SSHDeadline(timeout: timeout)
        try sendExtendedData(
            type: type, data: data, deadline: deadline, operation: "SSHChannel.sendExtended")
    }

    /// Sends CHANNEL_EOF.
    public func sendEOF(timeout: Duration = .zero) throws {
        let deadline = SSHDeadline(timeout: timeout)
        try sendEOF(deadline: deadline, operation: "SSHChannel.sendEOF")
    }

    func sendEOF(deadline: SSHDeadline?, operation: String) throws {
        condition.lock()
        guard !sentEOF, let remote = remoteChannelID, let core = self.core else {
            condition.unlock()
            return
        }
        sentEOF = true
        condition.unlock()
        do {
            try core.sendChannelEOF(remoteID: remote, deadline: deadline)
        } catch let error as SSHError {
            throw mapDeadline(error, deadline: deadline, operation: operation)
        }
    }

    /// Best-effort EOF + CLOSE handshake bounded by `timeout` (default 5 s).
    /// `timeout == .zero` waits unbounded. Always marks the channel closed on
    /// return.
    public func close(timeout: Duration = SSHDefaults.closeTimeout) {
        let deadline = SSHDeadline(timeout: timeout)
        condition.lock()
        let remote = remoteChannelID
        let core = self.core
        var shouldSendEOF = false
        var shouldSendClose = false
        if remote != nil {
            if !sentEOF {
                sentEOF = true
                shouldSendEOF = true
            }
            if !sentClose {
                sentClose = true
                shouldSendClose = true
            }
        }
        condition.unlock()
        if let remote, let core {
            if shouldSendEOF {
                _ = try? core.sendChannelEOF(remoteID: remote, deadline: deadline)
            }
            if shouldSendClose {
                _ = try? core.sendChannelClose(remoteID: remote, deadline: deadline)
            }
        }
        condition.lock()
        while !closed && !receivedClose {
            if let deadline {
                if deadline.expired { break }
                let wait = deadline.waitSeconds
                if wait <= 0 { break }
                if !condition.wait(until: Date(timeIntervalSinceNow: wait)) {
                    break
                }
            } else {
                condition.wait()
            }
        }
        if !closed {
            closed = true
            if !closedEventQueued {
                events.append(.closed)
                closedEventQueued = true
            }
        }
        condition.broadcast()
        condition.unlock()
        core?.removeChannel(channelID)
    }

    /// Non-blocking teardown used when a caller aborts a channel (e.g.
    /// output-limit exceeded): best-effort EOF/CLOSE with a short deadline,
    /// marks closed immediately, removes from the connection.
    func abort() {
        condition.lock()
        let remote = remoteChannelID
        let core = self.core
        var shouldSendEOF = false
        var shouldSendClose = false
        if remote != nil {
            if !sentEOF {
                sentEOF = true
                shouldSendEOF = true
            }
            if !sentClose {
                sentClose = true
                shouldSendClose = true
            }
        }
        closed = true
        if !closedEventQueued {
            events.append(.closed)
            closedEventQueued = true
        }
        condition.broadcast()
        condition.unlock()
        if let remote, let core {
            let deadline = SSHDeadline(timeout: .milliseconds(250))
            if shouldSendEOF {
                _ = try? core.sendChannelEOF(remoteID: remote, deadline: deadline)
            }
            if shouldSendClose {
                _ = try? core.sendChannelClose(remoteID: remote, deadline: deadline)
            }
        }
        core?.removeChannel(channelID)
    }

    /// Awaits the next channel event. Returns `nil` after the terminal
    /// `.closed` event has been consumed. `timeout == .zero` waits unbounded;
    /// expiry throws `SSHError.deadlineExceeded`.
    public func nextEvent(timeout: Duration = .zero) throws -> SSHChannelEvent? {
        let deadline = SSHDeadline(timeout: timeout)
        return try nextEvent(deadline: deadline, operation: "SSHChannel.nextEvent")
    }

    func nextEvent(deadline: SSHDeadline?, operation: String) throws -> SSHChannelEvent? {
        condition.lock()
        while true {
            if !events.isEmpty {
                let event = events.removeFirst()
                var adjust: (remoteID: UInt32, bytes: UInt32)?
                if case .data(let data) = event {
                    adjust = accountConsumedLocked(UInt32(min(data.count, Int(UInt32.max))))
                } else if case .extendedData(_, let data) = event {
                    adjust = accountConsumedLocked(UInt32(min(data.count, Int(UInt32.max))))
                }
                let core = self.core
                condition.unlock()
                if let adjust, let core {
                    core.sendWindowAdjust(remoteID: adjust.remoteID, bytes: adjust.bytes)
                }
                return event
            }
            if closed {
                if let terminalError {
                    condition.unlock()
                    throw terminalError
                }
                condition.unlock()
                return nil
            }
            if let deadline {
                if deadline.expired {
                    condition.unlock()
                    throw SSHError.deadlineExceeded(operation: operation, timeout: deadline.timeout)
                }
                let wait = deadline.waitSeconds
                if wait <= 0 {
                    condition.unlock()
                    throw SSHError.deadlineExceeded(operation: operation, timeout: deadline.timeout)
                }
                if !condition.wait(until: Date(timeIntervalSinceNow: wait)) {
                    if deadline.expired {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                }
            } else {
                condition.wait()
            }
        }
    }

    private func accountConsumedLocked(_ count: UInt32) -> (remoteID: UInt32, bytes: UInt32)? {
        guard count > 0, !closed, let remote = remoteChannelID else { return nil }
        if UInt32.max - consumedSinceAdjust < count {
            consumedSinceAdjust = UInt32.max
        } else {
            consumedSinceAdjust += count
        }
        // Replenish the peer's send window once half the window has been
        // consumed by the caller, bounding in-flight buffered data.
        guard consumedSinceAdjust >= initialWindow / 2 else { return nil }
        let amount = consumedSinceAdjust
        consumedSinceAdjust = 0
        localWindow = localWindow &+ amount
        return (remote, amount)
    }

    // MARK: - Channel lifecycle (called by connection reader/handshake)

    func remoteIDForReplies() -> UInt32? {
        condition.lock()
        defer { condition.unlock() }
        return remoteChannelID
    }

    func confirmOpen(remoteID: UInt32, initialWindow: UInt32, maxPacket: UInt32) {
        condition.lock()
        remoteChannelID = remoteID
        remoteWindow = initialWindow
        remoteMaxPacket = max(1, maxPacket)
        if case .opening = openState {
            openState = .open
        }
        condition.broadcast()
        condition.unlock()
    }

    func failOpen(_ error: SSHError) {
        condition.lock()
        if case .opening = openState {
            openState = .failed(error)
        }
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilOpen(deadline: SSHDeadline?, operation: String) throws {
        condition.lock()
        while true {
            switch openState {
            case .open:
                condition.unlock()
                return
            case .failed(let error):
                condition.unlock()
                throw error
            case .opening:
                if closed {
                    let error = terminalError ?? SSHError.closed
                    condition.unlock()
                    throw error
                }
                if let deadline {
                    if deadline.expired {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                    let wait = deadline.waitSeconds
                    if wait <= 0 {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                    if !condition.wait(until: Date(timeIntervalSinceNow: wait)),
                        deadline.expired
                    {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                } else {
                    condition.wait()
                }
            }
        }
    }

    func requestExec(command: String, deadline: SSHDeadline?, operation: String) throws {
        condition.lock()
        guard case .open = openState, let remote = remoteChannelID, let core else {
            let error = terminalError ?? SSHError.closed
            condition.unlock()
            throw error
        }
        requestWaiting = true
        requestReply = nil
        condition.unlock()
        var writer = SSHWriter()
        writer.writeByte(SSHMessage.channelRequest)
        writer.writeUInt32(remote)
        writer.writeString("exec")
        writer.writeBoolean(true)
        writer.writeString(command)
        do {
            try core.sendPacket(writer.bytes, deadline: deadline)
        } catch let error as SSHError {
            condition.lock()
            requestWaiting = false
            condition.unlock()
            throw mapDeadline(error, deadline: deadline, operation: operation)
        }
        condition.lock()
        while requestReply == nil {
            if closed {
                let error = terminalError ?? SSHError.closed
                requestWaiting = false
                condition.unlock()
                throw error
            }
            if let deadline {
                if deadline.expired {
                    requestWaiting = false
                    condition.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: operation, timeout: deadline.timeout)
                }
                let wait = deadline.waitSeconds
                if wait <= 0 {
                    requestWaiting = false
                    condition.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: operation, timeout: deadline.timeout)
                }
                if !condition.wait(until: Date(timeIntervalSinceNow: wait)),
                    deadline.expired, requestReply == nil
                {
                    requestWaiting = false
                    condition.unlock()
                    throw SSHError.deadlineExceeded(
                        operation: operation, timeout: deadline.timeout)
                }
            } else {
                condition.wait()
            }
        }
        let succeeded = requestReply ?? false
        requestWaiting = false
        requestReply = nil
        condition.unlock()
        if !succeeded {
            throw SSHError.channelRequestFailed(request: "exec")
        }
    }

    func handleData(_ data: [UInt8]) throws {
        condition.lock()
        guard !closed else {
            condition.unlock()
            return
        }
        let count = UInt32(min(data.count, Int(UInt32.max)))
        guard count <= localWindow else {
            condition.unlock()
            throw SSHError.protocolError("channel data exceeds local window")
        }
        localWindow -= count
        events.append(.data(data))
        condition.broadcast()
        condition.unlock()
    }

    func handleExtendedData(type: UInt32, data: [UInt8]) throws {
        condition.lock()
        guard !closed else {
            condition.unlock()
            return
        }
        let count = UInt32(min(data.count, Int(UInt32.max)))
        guard count <= localWindow else {
            condition.unlock()
            throw SSHError.protocolError("channel extended data exceeds local window")
        }
        localWindow -= count
        appendStderrTailLocked(data)
        events.append(.extendedData(type: type, data: data))
        condition.broadcast()
        condition.unlock()
    }

    private func appendStderrTailLocked(_ data: [UInt8]) {
        if data.count >= stderrTailLimit {
            stderrTailBytes = Array(data.suffix(stderrTailLimit))
            return
        }
        stderrTailBytes.append(contentsOf: data)
        if stderrTailBytes.count > stderrTailLimit {
            stderrTailBytes.removeFirst(stderrTailBytes.count - stderrTailLimit)
        }
    }

    func handleWindowAdjust(_ amount: UInt32) {
        condition.lock()
        remoteWindow = remoteWindow &+ amount
        condition.broadcast()
        condition.unlock()
    }

    func handleEOF() {
        condition.lock()
        if !receivedEOF {
            receivedEOF = true
            events.append(.eof)
            condition.broadcast()
        }
        condition.unlock()
    }

    func handleExitStatus(_ status: UInt32) {
        condition.lock()
        exitStatusValue = status
        events.append(.exitStatus(status))
        condition.broadcast()
        condition.unlock()
    }

    func handleExitSignal(name: String, coreDumped: Bool, message: String, language: String) {
        condition.lock()
        events.append(
            .exitSignal(
                name: name, coreDumped: coreDumped, message: message, language: language))
        condition.broadcast()
        condition.unlock()
    }

    func handleRequestReply(success: Bool) {
        condition.lock()
        if requestWaiting {
            requestReply = success
        } else {
            events.append(success ? .requestSuccess : .requestFailure)
        }
        condition.broadcast()
        condition.unlock()
    }

    /// Marks the channel closed by the peer. Returns the remote channel id to
    /// reply with CHANNEL_CLOSE if we have not already sent it.
    func handleCloseReceived() -> UInt32? {
        condition.lock()
        receivedClose = true
        closed = true
        var replyTo: UInt32?
        if !sentClose, let remote = remoteChannelID {
            sentClose = true
            replyTo = remote
        }
        if !closedEventQueued {
            events.append(.closed)
            closedEventQueued = true
        }
        condition.broadcast()
        condition.unlock()
        return replyTo
    }

    func fail(_ error: SSHError) {
        condition.lock()
        terminalError = error
        if case .opening = openState {
            openState = .failed(error)
        }
        closed = true
        if !closedEventQueued {
            events.append(.closed)
            closedEventQueued = true
        }
        condition.broadcast()
        condition.unlock()
    }

    // MARK: - Data sending

    func sendData(_ data: [UInt8], deadline: SSHDeadline?, operation: String) throws {
        try sendChunks(data: data, deadline: deadline, operation: operation, extendedType: nil)
    }

    private func sendExtendedData(
        type: UInt32, data: [UInt8], deadline: SSHDeadline?, operation: String
    ) throws {
        try sendChunks(data: data, deadline: deadline, operation: operation, extendedType: type)
    }

    private func sendChunks(
        data: [UInt8], deadline: SSHDeadline?, operation: String, extendedType: UInt32?
    ) throws {
        if data.isEmpty { return }
        var offset = 0
        while offset < data.count {
            condition.lock()
            while remoteWindow == 0 && !closed {
                if let deadline {
                    if deadline.expired {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                    let wait = deadline.waitSeconds
                    if wait <= 0 {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                    if !condition.wait(until: Date(timeIntervalSinceNow: wait)),
                        deadline.expired, remoteWindow == 0
                    {
                        condition.unlock()
                        throw SSHError.deadlineExceeded(
                            operation: operation, timeout: deadline.timeout)
                    }
                } else {
                    condition.wait()
                }
            }
            if closed {
                let error = terminalError ?? SSHError.closed
                condition.unlock()
                throw error
            }
            guard let remote = remoteChannelID, let core else {
                condition.unlock()
                throw SSHError.closed
            }
            let remaining = UInt32(min(data.count - offset, Int(UInt32.max)))
            var allowed = min(remaining, remoteWindow)
            allowed = min(allowed, max(1, remoteMaxPacket))
            allowed = min(allowed, SSHDefaults.channelMaxPacket)
            guard allowed > 0 else {
                condition.unlock()
                continue
            }
            remoteWindow -= allowed
            condition.unlock()
            let end = offset + Int(allowed)
            let chunk = Array(data[offset..<end])
            var writer = SSHWriter()
            if let extendedType {
                writer.writeByte(SSHMessage.channelExtendedData)
                writer.writeUInt32(remote)
                writer.writeUInt32(extendedType)
                writer.writeString(chunk)
            } else {
                writer.writeByte(SSHMessage.channelData)
                writer.writeUInt32(remote)
                writer.writeString(chunk)
            }
            do {
                try core.sendPacket(writer.bytes, deadline: deadline)
            } catch let error as SSHError {
                throw mapDeadline(error, deadline: deadline, operation: operation)
            }
            offset = end
        }
    }
}

/// Maps a stream-level `.timeout` into the caller-facing deadline error.
func mapDeadline(_ error: SSHError, deadline: SSHDeadline?, operation: String) -> SSHError {
    if error == .timeout, let deadline {
        return .deadlineExceeded(operation: operation, timeout: deadline.timeout)
    }
    return error
}
