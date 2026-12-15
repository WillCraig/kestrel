import Foundation
import Network

/// A bidirectional byte stream carrying remote-protocol frames.
///
/// The daemon speaks framed protocol v1 over whatever carries the bytes:
/// an SSH channel in production (the kestrel-core russh client), a socket
/// to a forwarded daemon endpoint today, and an in-memory pipe in unit
/// tests. `RemoteDaemonClient` only ever sees this seam, so swapping the
/// carrier never touches the workspace, search or LSP layers.
protocol RemoteByteTransport: AnyObject {
    /// Called with each received chunk (arbitrary boundaries).
    var onData: ((Data) -> Void)? { get set }
    /// Called once when the stream ends or fails. `nil` means a clean close.
    var onClose: ((Error?) -> Void)? { get set }

    /// Establishes the stream. Throws when the endpoint is unreachable.
    func connect() async throws
    /// Sends bytes, preserving order. Throws when the stream is closed.
    func send(_ data: Data) async throws
    /// Tears the stream down; the peer observes a close.
    func close()
}

/// Errors thrown by concrete transports.
enum RemoteTransportError: Error, Equatable, LocalizedError {
    case connectionFailed(String)
    case closed
    case timeout(host: String, port: Int)

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let detail): return detail
        case .closed: return "The remote connection is closed."
        case .timeout(let host, let port):
            return "Timed out connecting to \(host):\(port)."
        }
    }
}

// MARK: - In-memory pipe pair

/// One end of an in-memory pipe pair. Delivery runs on a serial queue so
/// the receiving side can process frames without reentrancy surprises;
/// ordering is preserved end to end.
final class PipeRemoteTransport: RemoteByteTransport {
    var onData: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    private let queue = DispatchQueue(label: "com.willcraig.kestrel.pipeRemoteTransport")
    private var peer: PipeRemoteTransport?
    private var isClosed = false

    private init() {}

    /// Creates two connected ends: bytes sent on one arrive on the other.
    static func pair() -> (PipeRemoteTransport, PipeRemoteTransport) {
        let first = PipeRemoteTransport()
        let second = PipeRemoteTransport()
        first.peer = second
        second.peer = first
        return (first, second)
    }

    func connect() async throws {
        // In-memory: always ready.
    }

    func send(_ data: Data) async throws {
        try sendSynchronously(data)
    }

    /// Synchronous variant for test doubles that must answer frames in
    /// a deterministic order from a serial queue. Delivery to the peer
    /// is still asynchronous (its serial queue), preserving ordering.
    func sendSynchronously(_ data: Data) throws {
        let target: PipeRemoteTransport? = queue.sync {
            guard !isClosed, let peer else { return nil }
            return peer
        }
        guard let target else { throw RemoteTransportError.closed }
        target.deliver(data)
    }

    func close() {
        let peerToNotify: PipeRemoteTransport? = queue.sync {
            guard !isClosed else { return nil }
            isClosed = true
            return peer
        }
        peerToNotify?.notifyClosed(nil)
    }

    private func deliver(_ data: Data) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.onData?(data)
        }
    }

    private func notifyClosed(_ error: Error?) {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.isClosed = true
            self.onClose?(error)
        }
    }
}

// MARK: - TCP transport

/// TCP carrier for a `kestrel-remote` daemon endpoint reachable over the
/// network (on the LAN directly, or forwarded by an SSH tunnel that the
/// host side terminates). This is the transport Will uses tonight; the
/// in-core russh channel replaces it behind the same seam once the C ABI
/// exports the remote client.
final class TCPRemoteTransport: RemoteByteTransport {
    var onData: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    /// How long `connect()` waits for the TCP+ready handshake (mirrors
    /// the core client's default connect timeout).
    static let connectTimeout: TimeInterval = 15

    private let host: String
    private let port: Int
    private let timeout: TimeInterval
    private var connection: NWConnection?
    private var didReportClose = false

    init(host: String, port: Int, timeout: TimeInterval = TCPRemoteTransport.connectTimeout) {
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    func connect() async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw RemoteTransportError.connectionFailed("Port \(port) is out of range.")
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        self.connection = connection
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // The state handler can fire several times; resume once.
                let lock = NSLock()
                var resumed = false
                let resumeOnce: (Result<Void, Error>) -> Void = { result in
                    lock.lock()
                    if resumed { lock.unlock(); return }
                    resumed = true
                    lock.unlock()
                    continuation.resume(with: result)
                }
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        resumeOnce(.success(()))
                        self?.startReceiving()
                    case .failed(let error):
                        resumeOnce(.failure(RemoteTransportError.connectionFailed(
                            "Couldn't connect to \(self?.host ?? "?"):\(self?.port ?? 0): \(error.localizedDescription)")))
                    case .cancelled:
                        resumeOnce(.failure(RemoteTransportError.closed))
                    default:
                        break
                    }
                }
                connection.start(queue: DispatchQueue(label: "com.willcraig.kestrel.tcpRemoteTransport"))
                DispatchQueue.global().asyncAfter(deadline: .now() + self.timeout) {
                    resumeOnce(.failure(RemoteTransportError.timeout(host: self.host, port: self.port)))
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    func send(_ data: Data) async throws {
        guard let connection else { throw RemoteTransportError.closed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: RemoteTransportError.connectionFailed(
                        error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func close() {
        connection?.cancel()
        connection = nil
    }

    private func startReceiving() {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.onData?(data)
            }
            if let error {
                self.reportClose(error)
                return
            }
            if isComplete {
                self.reportClose(nil)
                return
            }
            self.startReceiving()
        }
    }

    private func reportClose(_ error: Error?) {
        guard !didReportClose else { return }
        didReportClose = true
        onClose?(error)
    }
}
