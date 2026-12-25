import Foundation
import Network

/// Live `RemoteFrameChannel` (the #34 seam) over a TCP connection
/// to a `kestrel-remote` daemon endpoint: on the LAN directly, or —
/// the intended setup — an SSH-forwarded stdio endpoint. Note the
/// forward must be run by *another machine you control* (`ssh -L …
/// <host>` from that machine, with the host-side socat bound to
/// loopback): this iPad cannot run `ssh` and cannot forward to
/// itself. Both frame consumers in the app share this one carrier:
///
/// - `RemoteDaemonClient` (issue #24) drives the core remote
///   workspace (`RemoteWorkspaceFrames`) over it;
/// - `RemoteExecTransportBridge` (issue #34) drives the core task runner
///   over a fresh channel per run.
///
/// Frames sent before the connection reports ready are buffered
/// in order and flushed on ready, so callers can send the opening
/// `Hello` immediately after creation. Inbound bytes arrive in
/// arbitrary chunks; consumers re-split them with `FrameSplitter`.
/// Connection/buffer state is confined to `queue`; callback handlers
/// and the pending-close state are lock-guarded so installing a
/// handler late never misses an early close.
final class TCPRemoteFrameChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return dataHandler
        }
        set {
            handlerLock.lock()
            dataHandler = newValue
            handlerLock.unlock()
        }
    }
    var onClose: ((String?) -> Void)? {
        get {
            handlerLock.lock()
            defer { handlerLock.unlock() }
            return closeHandler
        }
        set {
            handlerLock.lock()
            closeHandler = newValue
            handlerLock.unlock()
            queue.async { [weak self] in
                self?.deliverPendingCloseIfNeeded()
            }
        }
    }

    /// How long the initial connect may take before the channel
    /// reports itself closed (mirrors the core client's default
    /// connect timeout).
    static let connectTimeout: TimeInterval = 15

    private let host: String
    private let port: Int
    private let timeout: TimeInterval
    private let queue: DispatchQueue

    private var connection: NWConnection?
    private var isReady = false
    /// Set by `close()` so the resulting `.cancelled` state is not
    /// reported as a failure.
    private var isClosed = false
    /// Guards the callback handlers and pending-close state: handlers
    /// are installed from the caller's thread while the channel queue
    /// can be failing/closing concurrently (an early connect failure
    /// must not be dropped before `onClose` is installed).
    private let handlerLock = NSLock()
    private var dataHandler: ((Data) -> Void)?
    private var closeHandler: ((String?) -> Void)?
    private var didReportClose = false
    private var didDeliverClose = false
    private var storedCloseReason: String?
    private var pendingFrames: [Data] = []

    init(host: String, port: Int, timeout: TimeInterval = TCPRemoteFrameChannel.connectTimeout,
         queue: DispatchQueue? = nil) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.queue = queue ?? DispatchQueue(label: "com.willcraig.kestrel.tcpRemoteFrameChannel")
        start()
    }

    func sendFrame(_ frame: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            if self.isReady {
                self.connection?.send(content: frame, completion: .contentProcessed { _ in })
            } else {
                self.pendingFrames.append(frame)
            }
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.isClosed = true
            self.pendingFrames.removeAll(keepingCapacity: false)
            self.connection?.cancel()
            self.connection = nil
        }
    }

    // MARK: - Connection lifecycle (all on `queue`)

    private func start() {
        guard (1 ... 65_535).contains(port),
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            queue.async { [weak self] in
                guard let self else { return }
                self.reportClose("Port \(self.port) is out of range.")
            }
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.handleReady()
            case .failed(let error):
                self.reportClose("Couldn't connect to \(self.host):\(self.port): \(error.localizedDescription)")
                self.connection?.cancel()
                self.connection = nil
            case .cancelled:
                if !self.isClosed {
                    self.reportClose("The connection to \(self.host):\(self.port) was cancelled.")
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, !self.isReady, !self.isClosed else { return }
            self.reportClose("Timed out connecting to \(self.host):\(self.port).")
            self.connection?.cancel()
            self.connection = nil
        }
    }

    private func handleReady() {
        guard !isReady, !isClosed else { return }
        isReady = true
        let queued = pendingFrames
        pendingFrames.removeAll(keepingCapacity: false)
        for frame in queued {
            connection?.send(content: frame, completion: .contentProcessed { _ in })
        }
        startReceiving()
    }

    private func startReceiving() {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.onData?(data)
            }
            if let error {
                self.reportClose(error.localizedDescription)
                return
            }
            if isComplete {
                self.reportClose(nil)
                return
            }
            self.startReceiving()
        }
    }

    private func reportClose(_ reason: String?) {
        handlerLock.lock()
        guard !didReportClose else {
            handlerLock.unlock()
            return
        }
        didReportClose = true
        storedCloseReason = reason
        handlerLock.unlock()
        deliverPendingCloseIfNeeded()
    }

    /// Delivers the terminal close once a handler is present, so a
    /// connect failure that lands between channel creation and the
    /// consumer installing `onClose` is never lost. Called on the
    /// channel queue (from `reportClose` or `onClose`'s setter).
    private func deliverPendingCloseIfNeeded() {
        handlerLock.lock()
        guard didReportClose, !didDeliverClose, let handler = closeHandler else {
            handlerLock.unlock()
            return
        }
        didDeliverClose = true
        let reason = storedCloseReason
        handlerLock.unlock()
        handler(reason)
    }
}
