// Ported from core/crates/lsp/src/remote.rs
// Remote LSP transport: a byte pipe whose bytes travel inside protocol
// LspSpawn/LspData/LspClose frames, plus URI mapping and UTF-8 chunking.
import Foundation
import KestrelRemoteProto

/// Cap on outbound bytes buffered by the translating writer.
private let MAX_BUFFERED_OUT_BYTES = 4 * 1024 * 1024

/// Why a remote LSP session could not be established or operated.
public enum RemoteTransportError: Error, Equatable, CustomStringConvertible {
    case closed(String)
    case channel(String)
    case remote(code: ErrorCode, message: String)
    case exited(Int32)

    public var description: String {
        switch self {
        case .closed(let message):
            return "remote channel closed: \(message)"
        case .channel(let message):
            return "remote channel send failed: \(message)"
        case .remote(let code, let message):
            return "daemon rejected lsp session (\(code)): \(message)"
        case .exited(let code):
            return "daemon ended lsp session during spawn with exit code \(code)"
        }
    }
}

/// The framed channel one remote LSP session runs over.
public protocol RemoteLspChannel {
    func sendRequest(_ request: Request) async throws
    func nextResponse() async throws -> Response?
}

/// How to spawn the language server on the remote host.
public struct RemoteLspOptions: Equatable {
    public var program: String
    public var args: [String]
    public var cwd: String?
    public var env: [EnvEntry]
    public var uriMapping: UriMapping?

    public init(
        program: String = "",
        args: [String] = [],
        cwd: String? = nil,
        env: [EnvEntry] = [],
        uriMapping: UriMapping? = nil
    ) {
        self.program = program
        self.args = args
        self.cwd = cwd
        self.env = env
        self.uriMapping = uriMapping
    }

    public init(program: String) {
        self.init(program: program, args: [], cwd: nil, env: [], uriMapping: nil)
    }

    public func args(_ args: [String]) -> RemoteLspOptions {
        var copy = self
        copy.args = args
        return copy
    }

    public func cwd(_ cwd: String) -> RemoteLspOptions {
        var copy = self
        copy.cwd = cwd
        return copy
    }

    public func env(_ env: [EnvEntry]) -> RemoteLspOptions {
        var copy = self
        copy.env = env
        return copy
    }

    public func uriMapping(_ mapping: UriMapping) -> RemoteLspOptions {
        var copy = self
        copy.uriMapping = mapping
        return copy
    }

    public static func fromLaunchPlan(_ plan: LaunchPlan, uriMapping: UriMapping?)
        -> RemoteLspOptions
    {
        RemoteLspOptions(
            program: plan.command,
            args: plan.args,
            cwd: plan.rootPath,
            env: [],
            uriMapping: uriMapping
        )
    }
}

/// Rewrites URIs (and `rootPath` paths) between client and remote views.
public struct UriMapping: Equatable, Sendable {
    private let clientRootUriValue: String
    private let remoteRootUriValue: String
    private let clientRootPath: String
    private let remoteRootPath: String

    public init(clientRoot: String, remoteRoot: String) {
        let clientUri = normalizeRootUri(clientRoot)
        let remoteUri = normalizeRootUri(remoteRoot)
        self.clientRootUriValue = clientUri
        self.remoteRootUriValue = remoteUri
        self.clientRootPath = fileUriToPath(clientUri) ?? clientUri
        self.remoteRootPath = fileUriToPath(remoteUri) ?? remoteUri
    }

    public var clientRootUri: String { clientRootUriValue }
    public var remoteRootUri: String { remoteRootUriValue }

    public func toRemoteUri(_ uri: String) -> String {
        if let rest = stripRoot(uri, clientRootUriValue) {
            return joinRoot(remoteRootUriValue, rest)
        }
        return uri
    }

    public func toClientUri(_ uri: String) -> String {
        if let rest = stripRoot(uri, remoteRootUriValue) {
            return joinRoot(clientRootUriValue, rest)
        }
        return uri
    }

    public func mapClientToRemoteJson(_ value: LspJSON) -> LspJSON {
        walk(value, direction: .clientToRemote, key: nil)
    }

    public func mapRemoteToClientJson(_ value: LspJSON) -> LspJSON {
        walk(value, direction: .remoteToClient, key: nil)
    }

    private enum Direction {
        case clientToRemote
        case remoteToClient
    }

    private func walk(_ value: LspJSON, direction: Direction, key: String?) -> LspJSON {
        switch value {
        case .string(let text):
            let mapped: String
            if key == "rootPath" {
                mapped = mapRootPath(text, direction: direction)
            } else {
                switch direction {
                case .clientToRemote: mapped = toRemoteUri(text)
                case .remoteToClient: mapped = toClientUri(text)
                }
            }
            return .string(mapped)
        case .array(let items):
            return .array(items.map { walk($0, direction: direction, key: nil) })
        case .object(let members):
            return .object(
                members.map {
                    JSONMember(
                        key: $0.key, value: walk($0.value, direction: direction, key: $0.key))
                })
        default:
            return value
        }
    }

    private func mapRootPath(_ path: String, direction: Direction) -> String {
        let from: String
        let to: String
        switch direction {
        case .clientToRemote:
            from = clientRootPath
            to = remoteRootPath
        case .remoteToClient:
            from = remoteRootPath
            to = clientRootPath
        }
        if let rest = stripRoot(path, from) {
            return joinRoot(to, rest)
        }
        return path
    }
}

private func normalizeRootUri(_ root: String) -> String {
    let uri: String
    if root.hasPrefix("/") {
        uri = pathToFileUri(root)
    } else {
        uri = root
    }
    var trimmed = uri
    while trimmed.hasSuffix("/") {
        trimmed.removeLast()
    }
    if trimmed.isEmpty || trimmed.hasSuffix(":") {
        return "file://"
    }
    return trimmed
}

/// Returns the suffix when `value` equals `root` or sits under it at a `/`
/// boundary.
private func stripRoot(_ value: String, _ root: String) -> String? {
    if value == root { return "" }
    if root == "/" && value.hasPrefix("/") { return value }
    let valueBytes = Array(value.utf8)
    let rootBytes = Array(root.utf8)
    guard valueBytes.count > rootBytes.count else { return nil }
    for index in 0..<rootBytes.count where valueBytes[index] != rootBytes[index] {
        return nil
    }
    guard valueBytes[rootBytes.count] == 0x2F else { return nil }
    return String(decoding: valueBytes[rootBytes.count...], as: UTF8.self)
}

private func joinRoot(_ root: String, _ rest: String) -> String {
    if rest.isEmpty { return root }
    if root.hasSuffix("/") {
        var stripped = root
        while stripped.hasSuffix("/") { stripped.removeLast() }
        var trimmedRest = rest
        while trimmedRest.hasPrefix("/") { trimmedRest.removeFirst() }
        return stripped + "/" + trimmedRest
    }
    return root + rest
}

/// Converts a filesystem path to a `file://` URI, percent-encoding every
/// byte outside the unreserved set and `/`.
public func pathToFileUri(_ path: String) -> String {
    let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
    var out: [UInt8] = Array("file://".utf8)
    out.reserveCapacity(path.utf8.count + 8)
    for byte in path.utf8 {
        let unreserved =
            (byte >= 0x30 && byte <= 0x39)
            || (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E
            || byte == 0x2F
        if unreserved {
            out.append(byte)
        } else {
            out.append(0x25)
            out.append(hex[Int((byte >> 4) & 0xF)])
            out.append(hex[Int(byte & 0xF)])
        }
    }
    return String(decoding: out, as: UTF8.self)
}

/// Converts a `file://` URI back to a filesystem path, percent-decoding
/// `%XX` sequences.
public func fileUriToPath(_ uri: String) -> String? {
    guard uri.hasPrefix("file://") else { return nil }
    let rest = String(uri.dropFirst("file://".count))
    let path: String
    if rest.hasPrefix("localhost/") {
        path = "/" + String(rest.dropFirst("localhost/".count))
    } else if rest.hasPrefix("/") {
        path = rest
    } else if rest.isEmpty {
        path = ""
    } else {
        path = "//" + rest
    }
    return percentDecode(path)
}

private func percentDecode(_ text: String) -> String {
    let bytes = Array(text.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
        var decoded: UInt8?
        if bytes[i] == 0x25 && i + 2 < bytes.count {
            if let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) {
                decoded = (hi << 4) | lo
            }
        }
        if let decoded {
            out.append(decoded)
            i += 3
        } else {
            out.append(bytes[i])
            i += 1
        }
    }
    return String(decoding: out, as: UTF8.self)
}

private func hexValue(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: return byte - 0x30
    case 0x61...0x66: return byte - 0x61 + 10
    case 0x41...0x46: return byte - 0x41 + 10
    default: return nil
    }
}

/// Stateful UTF-8 chunker for outbound bytes.
public struct Utf8ChunkEncoder {
    private var pending: [UInt8] = []

    public init() {}

    public var bufferedLen: Int { pending.count }

    /// Length of a trailing sequence that is a valid prefix of a multi-byte
    /// UTF-8 scalar and could be completed by later bytes.
    private static func incompleteTailLength(_ bytes: [UInt8]) -> Int {
        var i = 0
        let n = bytes.count
        while i < n {
            let lead = bytes[i]
            if lead < 0x80 {
                i += 1
                continue
            }
            let expected: Int
            let secondLow: UInt8
            let secondHigh: UInt8
            switch lead {
            case 0xC2...0xDF:
                expected = 2
                secondLow = 0x80
                secondHigh = 0xBF
            case 0xE0:
                expected = 3
                secondLow = 0xA0
                secondHigh = 0xBF
            case 0xE1...0xEC:
                expected = 3
                secondLow = 0x80
                secondHigh = 0xBF
            case 0xED:
                expected = 3
                secondLow = 0x80
                secondHigh = 0x9F
            case 0xEE...0xEF:
                expected = 3
                secondLow = 0x80
                secondHigh = 0xBF
            case 0xF0:
                expected = 4
                secondLow = 0x90
                secondHigh = 0xBF
            case 0xF1...0xF3:
                expected = 4
                secondLow = 0x80
                secondHigh = 0xBF
            case 0xF4:
                expected = 4
                secondLow = 0x80
                secondHigh = 0x8F
            default:
                i += 1
                continue
            }
            let available = n - i
            if available < 2 {
                return available
            }
            let second = bytes[i + 1]
            if second < secondLow || second > secondHigh {
                i += 1
                continue
            }
            if available < expected {
                var allContinuation = true
                var k = 2
                while k < available {
                    let b = bytes[i + k]
                    if b < 0x80 || b > 0xBF {
                        allContinuation = false
                        break
                    }
                    k += 1
                }
                if allContinuation {
                    return available
                }
                i += 1
                continue
            }
            var valid = true
            var k = 2
            while k < expected {
                let b = bytes[i + k]
                if b < 0x80 || b > 0xBF {
                    valid = false
                    break
                }
                k += 1
            }
            i += valid ? expected : 1
        }
        return 0
    }

    public mutating func push(_ chunk: [UInt8]) -> String {
        var combined = pending
        pending.removeAll(keepingCapacity: true)
        combined.append(contentsOf: chunk)
        let tail = Self.incompleteTailLength(combined)
        if tail == 0 {
            return String(decoding: combined, as: UTF8.self)
        }
        let emitCount = combined.count - tail
        pending = Array(combined[emitCount...])
        if emitCount == 0 { return "" }
        return String(decoding: combined[0..<emitCount], as: UTF8.self)
    }

    public mutating func finish() -> String {
        let bytes = pending
        pending.removeAll()
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - Transport internals

private final class RemoteSharedState: @unchecked Sendable {
    private let lock = NSLock()
    private var inbound: [UInt8] = []
    private var eof = false
    private var error: String?
    private var readWaiters: [CheckedContinuation<[UInt8]?, Error>] = []
    private var flushWaiters: [CheckedContinuation<Void, Error>] = []
    private var inflightBytes = 0

    func pushInbound(_ bytes: [UInt8]) {
        if bytes.isEmpty { return }
        var wake: (CheckedContinuation<[UInt8]?, Error>, [UInt8])?
        lock.lock()
        inbound.append(contentsOf: bytes)
        if !readWaiters.isEmpty && !inbound.isEmpty {
            let waiter = readWaiters.removeFirst()
            let data = inbound
            inbound = []
            wake = (waiter, data)
        }
        lock.unlock()
        if let wake {
            wake.0.resume(returning: wake.1)
        }
    }

    func setEof() {
        lock.lock()
        eof = true
        let readers = readWaiters
        readWaiters = []
        let flushers = flushWaiters
        flushWaiters = []
        lock.unlock()
        for reader in readers { reader.resume(returning: nil) }
        for flusher in flushers { flusher.resume() }
    }

    func setError(_ message: String) {
        lock.lock()
        error = message
        let readers = readWaiters
        readWaiters = []
        let flushers = flushWaiters
        flushWaiters = []
        lock.unlock()
        for reader in readers { reader.resume(throwing: LspStreamError(message)) }
        for flusher in flushers { flusher.resume(throwing: LspStreamError(message)) }
    }

    func addInflight(_ count: Int) {
        lock.lock()
        inflightBytes += count
        lock.unlock()
    }

    func subInflight(_ count: Int) {
        var wake: [CheckedContinuation<Void, Error>] = []
        lock.lock()
        inflightBytes = count >= inflightBytes ? 0 : inflightBytes - count
        if inflightBytes == 0 {
            wake = flushWaiters
            flushWaiters = []
        }
        lock.unlock()
        for waiter in wake { waiter.resume() }
    }

    func inflight() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return inflightBytes
    }

    func isTerminal() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return eof || error != nil
    }

    func readChunk() async throws -> [UInt8]? {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[UInt8]?, Error>) in
            lock.lock()
            if !inbound.isEmpty {
                let data = inbound
                inbound = []
                lock.unlock()
                continuation.resume(returning: data)
                return
            }
            if let error {
                lock.unlock()
                continuation.resume(throwing: LspStreamError(error))
                return
            }
            if eof {
                lock.unlock()
                continuation.resume(returning: nil)
                return
            }
            readWaiters.append(continuation)
            lock.unlock()
        }
    }

    func waitFlush() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let error {
                lock.unlock()
                continuation.resume(throwing: LspStreamError(error))
                return
            }
            if inflightBytes == 0 || eof {
                lock.unlock()
                continuation.resume()
                return
            }
            flushWaiters.append(continuation)
            lock.unlock()
        }
    }
}

private enum RemotePumpEvent {
    case outgoing(String)
    case response(Response?)
    case responseError(RemoteTransportError)
    case shutdown
}

private final class RemotePumpControl: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<RemotePumpEvent>.Continuation
    private var shutdownRequested = false
    private var finished = false

    init(continuation: AsyncStream<RemotePumpEvent>.Continuation) {
        self.continuation = continuation
    }

    func yield(_ event: RemotePumpEvent) {
        lock.lock()
        let active = !finished
        if active { continuation.yield(event) }
        lock.unlock()
    }

    func requestShutdown() {
        lock.lock()
        if !shutdownRequested && !finished {
            shutdownRequested = true
            continuation.yield(.shutdown)
        }
        lock.unlock()
    }

    func markFinished() {
        lock.lock()
        if !finished {
            finished = true
            continuation.finish()
        }
        lock.unlock()
    }
}

/// A byte pipe to a language server running on the remote host.
public final class RemoteLspTransport: LspByteStream, @unchecked Sendable {
    private let shared: RemoteSharedState
    private let control: RemotePumpControl
    private let mapper: UriMapping?
    private let stateLock = NSLock()
    private var encoder = Utf8ChunkEncoder()
    private var passthroughOut: Bool
    private var inFrame: [UInt8] = []
    private var outFrames: [UInt8] = []
    private var writeClosed = false
    private var pumpTask: Task<Void, Never>?
    private var responseTask: Task<Void, Never>?

    private init(
        shared: RemoteSharedState,
        control: RemotePumpControl,
        mapper: UriMapping?
    ) {
        self.shared = shared
        self.control = control
        self.mapper = mapper
        self.passthroughOut = mapper == nil
    }

    deinit {
        control.requestShutdown()
    }

    /// Sends `LspSpawn` for `options` under `sessionID` and waits for the
    /// daemon's `LspSpawned` acknowledgement, then starts the byte pump.
    public static func connect(
        channel: any RemoteLspChannel,
        sessionID: UInt64,
        options: RemoteLspOptions
    ) async throws -> RemoteLspTransport {
        do {
            try await channel.sendRequest(
                .lspSpawn(
                    id: sessionID,
                    program: options.program,
                    args: options.args,
                    cwd: options.cwd,
                    env: options.env
                ))
        } catch let error as RemoteTransportError {
            throw error
        } catch {
            throw RemoteTransportError.channel(String(describing: error))
        }
        handshake: while true {
            let response: Response?
            do {
                response = try await channel.nextResponse()
            } catch let error as RemoteTransportError {
                throw error
            } catch {
                throw RemoteTransportError.channel(String(describing: error))
            }
            guard let response else {
                throw RemoteTransportError.closed("channel closed during lsp spawn")
            }
            switch response {
            case .lspSpawned(let id) where id == sessionID:
                break handshake
            case .error(let id, let code, let message) where id == sessionID:
                throw RemoteTransportError.remote(code: code, message: message)
            case .exit(let id, let code) where id == sessionID:
                throw RemoteTransportError.exited(code)
            default:
                continue
            }
        }
        let shared = RemoteSharedState()
        let (events, continuation) = AsyncStream<RemotePumpEvent>.makeStream()
        let control = RemotePumpControl(continuation: continuation)
        let mapper = options.uriMapping
        let transport = RemoteLspTransport(shared: shared, control: control, mapper: mapper)
        let responseTask = Task {
            while !Task.isCancelled {
                do {
                    let response = try await channel.nextResponse()
                    control.yield(.response(response))
                    if response == nil { break }
                } catch let error as RemoteTransportError {
                    control.yield(.responseError(error))
                    break
                } catch {
                    control.yield(.responseError(.channel(String(describing: error))))
                    break
                }
            }
        }
        let pumpTask = Task {
            await runPump(
                events: events,
                channel: channel,
                sessionID: sessionID,
                shared: shared,
                control: control,
                mapper: mapper,
                responseTask: responseTask
            )
        }
        transport.setTasks(pumpTask: pumpTask, responseTask: responseTask)
        return transport
    }

    private func setTasks(pumpTask: Task<Void, Never>, responseTask: Task<Void, Never>) {
        stateLock.lock()
        self.pumpTask = pumpTask
        self.responseTask = responseTask
        stateLock.unlock()
    }

    private func queueText(_ text: String) {
        if text.isEmpty { return }
        shared.addInflight(text.utf8.count)
        control.yield(.outgoing(text))
    }

    private func drainOutFramesLocked() -> String {
        if outFrames.isEmpty { return "" }
        let bytes = outFrames
        outFrames.removeAll(keepingCapacity: false)
        return encoder.push(bytes)
    }

    private func bufferedOutBytes() -> Int {
        stateLock.lock()
        let local = inFrame.count + outFrames.count
        stateLock.unlock()
        return local + shared.inflight()
    }

    public func readChunk() async throws -> [UInt8]? {
        try await shared.readChunk()
    }

    private func encodeLocked(_ bytes: [UInt8]) -> [String] {
        var texts: [String] = []
        if let mapper, !passthroughOut {
            inFrame.append(contentsOf: bytes)
            frameLoop: while true {
                do {
                    guard let (body, used) = try decodeMessage(inFrame) else { break frameLoop }
                    let raw = Array(inFrame[0..<used])
                    inFrame.removeFirst(used)
                    if let value = parseLSPJSON(body) {
                        let mapped = mapper.mapClientToRemoteJson(value)
                        outFrames.append(
                            contentsOf: encodeBytes(Array(serializeLSPJSON(mapped).utf8)))
                    } else {
                        outFrames.append(contentsOf: raw)
                    }
                } catch {
                    passthroughOut = true
                    outFrames.append(contentsOf: inFrame)
                    inFrame.removeAll()
                    break frameLoop
                }
            }
            let text = drainOutFramesLocked()
            if !text.isEmpty { texts.append(text) }
        } else {
            let text = encoder.push(bytes)
            if !text.isEmpty { texts.append(text) }
        }
        return texts
    }

    private func flushLocked() -> [String] {
        var texts: [String] = []
        if mapper != nil && !passthroughOut {
            let mapped = drainOutFramesLocked()
            if !mapped.isEmpty { texts.append(mapped) }
        }
        let tail = encoder.finish()
        if !tail.isEmpty { texts.append(tail) }
        return texts
    }

    public func writeChunk(_ bytes: [UInt8]) async throws {
        let closed = withLocked(stateLock) { writeClosed }
        if closed {
            throw LspStreamError("remote lsp transport is shut down")
        }
        if shared.isTerminal() {
            throw LspStreamError("remote lsp session has ended")
        }
        if bytes.isEmpty { return }
        if bufferedOutBytes() >= MAX_BUFFERED_OUT_BYTES {
            try await shared.waitFlush()
        }
        let texts = withLocked(stateLock) { encodeLocked(bytes) }
        for text in texts { queueText(text) }
    }

    public func flushChunk() async throws {
        let texts = withLocked(stateLock) { flushLocked() }
        for text in texts { queueText(text) }
        try await shared.waitFlush()
    }

    public func shutdownStream() async {
        let alreadyClosed = withLocked(stateLock) {
            let previous = writeClosed
            writeClosed = true
            return previous
        }
        if !alreadyClosed {
            try? await flushChunk()
        }
        control.requestShutdown()
    }

    private static func errorDescription(_ error: Error) -> String {
        if let remote = error as? RemoteTransportError {
            return remote.description
        }
        return String(describing: error)
    }

    private static func runPump(
        events: AsyncStream<RemotePumpEvent>,
        channel: any RemoteLspChannel,
        sessionID: UInt64,
        shared: RemoteSharedState,
        control: RemotePumpControl,
        mapper: UriMapping?,
        responseTask: Task<Void, Never>
    ) async {
        var frameBuf: [UInt8] = []
        var passthrough = mapper == nil

        func flushRaw() {
            if !frameBuf.isEmpty {
                let raw = frameBuf
                frameBuf.removeAll()
                shared.pushInbound(raw)
            }
        }

        func finish() {
            responseTask.cancel()
            control.markFinished()
        }

        pumpLoop: for await event in events {
            switch event {
            case .shutdown:
                _ = try? await channel.sendRequest(.lspClose(id: sessionID))
                shared.setEof()
                finish()
                break pumpLoop
            case .outgoing(let data):
                do {
                    try await channel.sendRequest(.lspData(id: sessionID, data: data))
                    shared.subInflight(data.utf8.count)
                } catch {
                    flushRaw()
                    shared.setError(errorDescription(error))
                    finish()
                    break pumpLoop
                }
            case .responseError(let error):
                flushRaw()
                shared.setError(error.description)
                finish()
                break pumpLoop
            case .response(let response):
                guard let response else {
                    flushRaw()
                    shared.setEof()
                    finish()
                    break pumpLoop
                }
                switch response {
                case .lspData(let id, let data) where id == sessionID:
                    if passthrough {
                        shared.pushInbound(Array(data.utf8))
                    } else {
                        frameBuf.append(contentsOf: Array(data.utf8))
                        let mapperRef = mapper!
                        var emit: [UInt8] = []
                        emitLoop: while true {
                            do {
                                guard let (body, used) = try decodeMessage(frameBuf) else {
                                    break emitLoop
                                }
                                let raw = Array(frameBuf[0..<used])
                                frameBuf.removeFirst(used)
                                if let value = parseLSPJSON(body) {
                                    let mapped = mapperRef.mapRemoteToClientJson(value)
                                    emit.append(
                                        contentsOf: encodeBytes(
                                            Array(serializeLSPJSON(mapped).utf8)
                                        ))
                                } else {
                                    emit.append(contentsOf: raw)
                                }
                            } catch {
                                passthrough = true
                                emit.append(contentsOf: frameBuf)
                                frameBuf.removeAll()
                                break emitLoop
                            }
                        }
                        if !emit.isEmpty {
                            shared.pushInbound(emit)
                        }
                    }
                case .exit(let id, _) where id == sessionID:
                    flushRaw()
                    shared.setEof()
                    finish()
                    break pumpLoop
                case .error(let id, let code, let message) where id == sessionID:
                    flushRaw()
                    shared.setError("\(code): \(message)")
                    finish()
                    break pumpLoop
                default:
                    continue
                }
            }
        }
        finish()
    }
}
