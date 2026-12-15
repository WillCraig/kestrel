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
///   workspace (`CoreRemoteWorkspace`) over it;
/// - `CapiExecTransport` (issue #34) drives the core task runner
///   over a fresh channel per run.
///
/// Frames sent before the connection reports ready are buffered
/// in order and flushed on ready, so callers can send the opening
/// `Hello` immediately after creation. Inbound bytes arrive in
/// arbitrary chunks; consumers re-split them with `FrameSplitter`.
/// All mutable state is confined to `queue`.
final class TCPRemoteFrameChannel: RemoteFrameChannel {
    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?

    /// How long the initial connect may take before the channel
    /// reports itself closed (mirrors the core client's default
    /// connect timeout).
    static let connectTimeout: TimeInterval = 15

    private let host: String
    private let port: Int
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "com.willcraig.kestrel.tcpRemoteFrameChannel")

    private var connection: NWConnection?
    private var isReady = false
    /// Set by `close()` so the resulting `.cancelled` state is not
    /// reported as a failure.
    private var isClosed = false
    private var didReportClose = false
    private var pendingFrames: [Data] = []

    init(host: String, port: Int, timeout: TimeInterval = TCPRemoteFrameChannel.connectTimeout) {
        self.host = host
        self.port = port
        self.timeout = timeout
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
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            queue.async { [weak self] in
                self?.reportClose("Port \(self?.port ?? 0) is out of range.")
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
        guard !didReportClose else { return }
        didReportClose = true
        onClose?(reason)
    }
}
