import Foundation

/// The framed byte channel between `RemoteExecTransportBridge` and the
/// `kestrel-remote` daemon on the configured host (issue #30).
///
/// The core task runner (`RemoteTaskRunner`) is a pure state machine:
/// it turns a task spec into daemon `Exec` frame bytes and consumes
/// daemon response frames, but performs no I/O — the shell owns the
/// connection (see `crates/capi/src/tasks.rs` in kestrel-core). This
/// protocol is that connection's seam:
///
/// - outbound: `sendFrame` takes one complete protocol frame
///   (4-byte big-endian length prefix + JSON payload) and sends it
///   verbatim;
/// - inbound: `onData` delivers arbitrarily chunked bytes (SSH
///   packet and TCP boundaries never align with frame boundaries);
///   the transport re-splits them with `FrameSplitter`;
/// - `onClose` reports the channel going away (`nil` reason = clean
///   EOF).
///
/// The live carrier is `TCPRemoteFrameChannel` (issue #24) to the
/// host's daemon endpoint, shared with the remote workspace
/// client; an SSH-carried channel drops in behind this same seam
/// later. Until a provider returns a channel,
/// `RemoteExecTransportBridge` reports the run as `unavailable` instead of
/// faking output. `FakeDaemonChannel` below speaks the genuine wire
/// format for tests and previews.
public protocol RemoteFrameChannel: AnyObject {
    /// Inbound raw bytes, in arbitrary chunks.
    var onData: ((Data) -> Void)? { get set }
    /// Channel closed; `nil` means a clean EOF.
    var onClose: ((String?) -> Void)? { get set }

    /// Sends one complete framed message (prefix included) verbatim.
    func sendFrame(_ frame: Data)
    /// Tears the channel down. Inbound callbacks must stop afterwards.
    func close()
}

/// Wire limits and framing for `kestrel-remote-proto` v1: one frame
/// is `u32 BE length || JSON` (mirrors core `MAX_FRAME`).
enum RemoteProtoFrame {
    static let maxFrameBytes = 16 * 1024 * 1024

    /// Encodes a JSON object as one framed message.
    static func encode(json: [String: Any]) -> Data {
        let payload = (try? JSONSerialization.data(
            withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
        return framed(payload: payload)
    }

    /// Wraps a JSON payload in its 4-byte big-endian length prefix.
    static func framed(payload: Data) -> Data {
        var frame = Data()
        frame.reserveCapacity(4 + payload.count)
        var length = UInt32(payload.count).bigEndian
        frame.append(Data(bytes: &length, count: MemoryLayout<UInt32>.size))
        frame.append(payload)
        return frame
    }

    /// Parses a complete frame's JSON payload object (prefix stripped).
    static func decodeJSON(_ frame: Data) -> [String: Any]? {
        guard frame.count > 4 else { return nil }
        let payload = frame.dropFirst(4)
        guard let value = try? JSONSerialization.jsonObject(with: payload),
              let object = value as? [String: Any] else { return nil }
        return object
    }
}

/// Errors from `FrameSplitter`.
enum FrameSplitterError: Error, Equatable {
    /// The declared length exceeds the protocol maximum; the stream
    /// cannot resynchronise, so the run must fail.
    case frameTooLarge(declared: UInt32)
}

/// Incremental re-framing of a byte stream (mirrors the core's
/// `FrameStream`): accepts arbitrary chunks and yields whole
/// frames. A declared length over the protocol maximum is a hard
/// error — the sender is not speaking this protocol.
struct FrameSplitter {
    private var buffer = Data()

    /// Bytes currently buffered (a partial frame, usually).
    var bufferedCount: Int { buffer.count }

    /// Appends bytes and returns every complete frame now available.
    mutating func push(_ chunk: Data) throws -> [Data] {
        buffer.append(chunk)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let prefix = buffer.prefix(4)
            var rawLength: UInt32 = 0
            for byte in prefix {
                rawLength = (rawLength << 8) | UInt32(byte)
            }
            guard rawLength <= RemoteProtoFrame.maxFrameBytes else {
                throw FrameSplitterError.frameTooLarge(declared: rawLength)
            }
            let frameCount = 4 + Int(rawLength)
            guard buffer.count >= frameCount else { break }
            frames.append(Data(buffer.prefix(frameCount)))
            buffer.removeFirst(frameCount)
        }
        return frames
    }

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}

/// Builds the session-opening `Hello` frame (protocol v2,
/// mirroring `RemoteProto.protocolVersion`).
///
/// The daemon refuses requests whose capability was not negotiated
/// in the handshake, so the task channel advertises exactly what
/// task execution needs (`exec`). The hello id is 0: the core task
/// runner allocates request ids from 1 upward and skips 0 forever,
/// so the handshake can never collide with an exec/cancel id on
/// the same connection.
enum RemoteHelloFrame {
    static let helloID: UInt64 = 0
    static let protocolVersion = RemoteProto.protocolVersion

    /// - Parameter authToken: the host's daemon token, when one is
    ///   configured. Sent only when non-empty, as the additive
    ///   `auth_token` field a `--require-token` daemon checks before
    ///   granting `exec`; tokenless hosts keep the byte-identical
    ///   frame they always sent.
    static func make(
        version: String = "0.1.0",
        capabilities: [String: Any] = [
            "exec": true,
            "pty": false,
            "lsp": false,
            "fs_read": false,
            "fs_write": false,
            "fs_watch": false,
            "search": false,
            "fs_mutate": false,
        ],
        authToken: String? = nil
    ) -> Data {
        var json: [String: Any] = [
            "type": "hello",
            "id": helloID,
            "protocol": protocolVersion,
            "version": version,
            "capabilities": capabilities,
        ]
        if let authToken, !authToken.isEmpty {
            json["auth_token"] = authToken
        }
        return RemoteProtoFrame.encode(json: json)
    }
}

/// In-process fake of the `kestrel-remote` daemon speaking genuine
/// protocol frames (length prefix + the fixtures' JSON shapes).
///
/// Answers `Hello` with a `Pong` (or a scripted error/silence),
/// plays a scripted list of `Output`/`Exit`/`Error` steps for each
/// `Exec`, and answers `Cancel` with `Ack` + a terminal
/// `cancelled` error for the exec — the same shapes the real daemon
/// sends, so the real `RemoteTaskRunner` state machine is exercised
/// end to end. Steps deliver synchronously unless
/// `autoDeliverSteps` is false, in which case call
/// `deliverPending()` (lets tests cancel mid-run).
/// `chunkSize` splits outbound frames into fixed-size pieces to
/// prove the transport's re-framing under arbitrary chunking.
final class FakeDaemonChannel: RemoteFrameChannel {
    /// One scripted daemon response step for an exec.
    enum Step: Equatable {
        case output(stream: TaskOutputStream, data: String)
        case exit(code: Int32)
        case error(code: String, message: String)
    }

    /// How the fake answers the session `Hello`.
    enum HelloReply: Equatable {
        case pong
        case error(code: String, message: String)
        case silent
    }

    var execSteps: [Step] = [.exit(code: 0)]
    var autoDeliverSteps = true
    var chunkSize: Int?
    var helloReply: HelloReply = .pong

    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?

    /// Every frame the transport sent, verbatim (prefix included).
    /// Reads/writes are lock-guarded: tests poll from the main
    /// thread while the transport sends from its session queue.
    private let sentLock = NSLock()
    private var sentStorage: [Data] = []
    var sentFrames: [Data] {
        sentLock.lock()
        defer { sentLock.unlock() }
        return sentStorage
    }
    private(set) var isClosed = false
    /// Whether a cancel landed while the exec was still in flight.
    private(set) var cancelReceived = false

    private var activeExecID: UInt64?
    private var pendingSteps: [Step] = []
    private var finished = false

    /// Decoded JSON objects of every sent frame, in order.
    var sentJSON: [[String: Any]] {
        sentFrames.compactMap(RemoteProtoFrame.decodeJSON)
    }

    func sendFrame(_ frame: Data) {
        sentLock.lock()
        sentStorage.append(frame)
        sentLock.unlock()
        guard let json = RemoteProtoFrame.decodeJSON(frame),
              let type = json["type"] as? String else { return }
        switch type {
        case "hello":
            handleHello(json)
        case "exec":
            activeExecID = RemoteTaskRunner.uint64(json["id"])
            pendingSteps = execSteps
            finished = false
            cancelReceived = false
            if autoDeliverSteps {
                deliverPending()
            }
        case "cancel":
            handleCancel(json)
        default:
            break
        }
    }

    func close() {
        isClosed = true
    }

    /// Simulates the remote side going away mid-run (daemon exit,
    /// network drop): fires `onClose` as a real channel would.
    func simulateRemoteClose(_ reason: String?) {
        onClose?(reason)
    }

    /// Plays any withheld exec steps (manual-delivery mode). A
    /// no-op once the exec has reached a terminal frame.
    func deliverPending() {
        guard !finished, let execID = activeExecID else { return }
        let steps = pendingSteps
        pendingSteps = []
        for step in steps {
            deliver(step, execID: execID)
            if finished { break }
        }
    }

    // MARK: - Daemon behaviour

    private func handleHello(_ json: [String: Any]) {
        let id = RemoteTaskRunner.uint64(json["id"])
        switch helloReply {
        case .pong:
            sendJSON([
                "type": "pong",
                "id": id,
                // Answer at the client's major, like the real daemon.
                "protocol": (json["protocol"] as? NSNumber)?.intValue ?? 1,
                "version": "fake-daemon",
                "capabilities": [
                    "exec": true,
                    "pty": false,
                    "lsp": false,
                    "fs_read": false,
                    "fs_write": false,
                    "fs_watch": false,
                    "search": false,
                    "fs_mutate": false,
                ],
            ])
        case .error(let code, let message):
            sendJSON([
                "type": "error",
                "id": id,
                "code": code,
                "message": message,
            ])
        case .silent:
            break
        }
    }

    private func handleCancel(_ json: [String: Any]) {
        let cancelID = RemoteTaskRunner.uint64(json["id"])
        sendJSON(["type": "ack", "id": cancelID])
        guard let execID = activeExecID, !finished else { return }
        cancelReceived = true
        finished = true
        pendingSteps = []
        sendJSON([
            "type": "error",
            "id": execID,
            "code": "cancelled",
            "message": "cancelled by client",
        ])
    }

    private func deliver(_ step: Step, execID: UInt64) {
        switch step {
        case .output(let stream, let data):
            sendJSON([
                "type": "output",
                "id": execID,
                "stream": stream == .stderr ? "stderr" : "stdout",
                "data": data,
            ])
        case .exit(let code):
            finished = true
            sendJSON(["type": "exit", "id": execID, "code": code])
        case .error(let code, let message):
            finished = true
            sendJSON([
                "type": "error",
                "id": execID,
                "code": code,
                "message": message,
            ])
        }
    }

    private func sendJSON(_ json: [String: Any]) {
        let frame = RemoteProtoFrame.encode(json: json)
        if let chunkSize, chunkSize > 0, frame.count > chunkSize {
            var offset = frame.startIndex
            while offset < frame.endIndex {
                let end = frame.index(offset, offsetBy: chunkSize, limitedBy: frame.endIndex) ?? frame.endIndex
                onData?(Data(frame[offset..<end]))
                offset = end
            }
        } else {
            onData?(frame)
        }
    }
}
