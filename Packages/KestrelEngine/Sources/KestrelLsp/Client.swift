// Ported from core/crates/lsp/src/client.rs
// Async LSP client: lifecycle, request routing and document sync.
import Foundation
import KestrelBuffer
import KestrelRemoteProto

/// Default timeout for `initialize` when the caller does not pick one.
public let DEFAULT_INITIALIZE_TIMEOUT: Duration = .seconds(30)
/// Default timeout for an ordinary request.
public let DEFAULT_REQUEST_TIMEOUT: Duration = .seconds(30)
/// Default timeout for `shutdown`.
public let DEFAULT_SHUTDOWN_TIMEOUT: Duration = .seconds(10)
/// Maximum number of simultaneously pending requests.
public let MAX_PENDING_REQUESTS: Int = 1024

/// JSON-RPC error code for a cancelled request (`$/cancelRequest`).
public let ERROR_REQUEST_CANCELLED: Int64 = -32800
/// JSON-RPC error code for an unhandled method.
public let ERROR_METHOD_NOT_FOUND: Int64 = -32601
/// JSON-RPC error code for invalid parameters.
public let ERROR_INVALID_PARAMS: Int64 = -32602

/// Correlates requests with responses.
public enum RequestKey: Hashable, Sendable, CustomStringConvertible {
    case number(Int64)
    case text(String)

    public var jsonValue: LspJSON {
        switch self {
        case .number(let number): return .int(number)
        case .text(let string): return .string(string)
        }
    }

    init?(json value: LspJSON) {
        switch value {
        case .int(let number):
            self = .number(number)
        case .uint(let number):
            guard let converted = Int64(exactly: number) else { return nil }
            self = .number(converted)
        case .double(let number):
            guard number.isFinite, number.rounded() == number,
                number >= Double(Int64.min), number <= Double(Int64.max)
            else {
                return nil
            }
            self = .number(Int64(number))
        case .string(let string):
            self = .text(string)
        default:
            return nil
        }
    }

    public var description: String {
        switch self {
        case .number(let number): return "\(number)"
        case .text(let string): return "\"\(string)\""
        }
    }
}

/// Client lifecycle state, following the LSP specification.
public enum ClientState: Equatable, Sendable, CustomStringConvertible {
    case uninitialized
    case initializing
    case ready
    case shuttingDown
    case exited

    public var description: String {
        switch self {
        case .uninitialized: return "Uninitialized"
        case .initializing: return "Initializing"
        case .ready: return "Ready"
        case .shuttingDown: return "ShuttingDown"
        case .exited: return "Exited"
        }
    }
}

/// A notification received from the server.
public struct Notification: Equatable, Sendable {
    public var method: String
    public var params: LspJSON

    public init(method: String, params: LspJSON) {
        self.method = method
        self.params = params
    }
}

/// A request initiated by the server.
public struct ServerRequest: Equatable, Sendable {
    public var id: RequestKey
    public var method: String
    public var params: LspJSON

    public init(id: RequestKey, method: String, params: LspJSON) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/// Handles server-initiated traffic. Handlers run on the client's reader
/// task and must be cheap and non-blocking.
public protocol LspHandler: AnyObject {
    func onNotification(_ notification: Notification)
    func onServerRequest(_ request: ServerRequest) -> Result<LspJSON?, LspError>
    func onClose(_ error: LspError?)
}

extension LspHandler {
    public func onNotification(_ notification: Notification) {
        _ = notification
    }

    public func onServerRequest(_ request: ServerRequest) -> Result<LspJSON?, LspError> {
        .failure(rpcMethodNotFound(method: request.method))
    }

    public func onClose(_ error: LspError?) {
        _ = error
    }
}

/// Handler that drops notifications and rejects server requests.
public final class NullHandler: LspHandler {
    public init() {}
}

/// Maximum notifications retained by `SessionHandler`'s log.
public let MAX_SESSION_NOTIFICATIONS: Int = 256

/// Supplies the live buffer for a document URI (client view).
public typealias BufferProvider = (String) -> Buffer?

/// The production session handler.
public final class SessionHandler: LspHandler {
    private let configuration: LspJSON
    private let buffers: BufferProvider
    private let diagnosticsLock = NSLock()
    private var diagnosticsStore = DiagnosticsStore()
    private let notificationsLock = NSLock()
    private var notificationsLog: [Notification] = []

    public init(configuration: LspJSON, buffers: @escaping BufferProvider) {
        self.configuration = configuration
        self.buffers = buffers
    }

    public convenience init(fromPlan plan: LaunchPlan, buffers: @escaping BufferProvider) {
        self.init(configuration: plan.configuration, buffers: buffers)
    }

    public func diagnostics() -> DiagnosticsStore {
        diagnosticsLock.lock()
        defer { diagnosticsLock.unlock() }
        return diagnosticsStore
    }

    public func applyDiagnostics(_ params: LspJSON) -> Bool {
        guard let uri = params.value(forKey: "uri")?.asString else { return false }
        guard let buffer = buffers(uri) else { return false }
        diagnosticsLock.lock()
        defer { diagnosticsLock.unlock() }
        do {
            _ = try diagnosticsStore.applyPublishNotification(params, buffer: buffer)
            return true
        } catch {
            return false
        }
    }

    public func notifications() -> [Notification] {
        notificationsLock.lock()
        defer { notificationsLock.unlock() }
        return notificationsLog
    }

    public func onNotification(_ notification: Notification) {
        if notification.method == PUBLISH_DIAGNOSTICS_METHOD {
            _ = applyDiagnostics(notification.params)
        }
        notificationsLock.lock()
        if notificationsLog.count >= MAX_SESSION_NOTIFICATIONS {
            notificationsLog.removeFirst()
        }
        notificationsLog.append(notification)
        notificationsLock.unlock()
    }

    public func onServerRequest(_ request: ServerRequest) -> Result<LspJSON?, LspError> {
        switch request.method {
        case "workspace/configuration":
            do {
                let value = try workspaceConfigurationResponse(
                    params: request.params,
                    config: configuration
                )
                return .success(value)
            } catch let error as LspError {
                return .failure(error)
            } catch {
                return .failure(.serialization(String(describing: error)))
            }
        case "window/workDoneProgress/create", "client/registerCapability":
            return .success(.null)
        default:
            return .failure(rpcMethodNotFound(method: request.method))
        }
    }
}

/// Builds an `LspError` carrying JSON-RPC code -32601 (method not found).
public func rpcMethodNotFound(method: String) -> LspError {
    .rpc(code: ERROR_METHOD_NOT_FOUND, message: "method not found: \(method)", data: nil)
}

/// Classifies one JSON-RPC message. Pure and total.
enum Inbound {
    case response(id: RequestKey, result: Result<LspJSON, LspError>)
    case notification(Notification)
    case serverRequest(ServerRequest)
}

func classify(_ value: LspJSON) -> Result<Inbound, LSPModelError> {
    guard case .object = value else {
        return .failure(.message("message is not a JSON object"))
    }
    let method: String?
    if let methodValue = value.value(forKey: "method") {
        method = methodValue.asString
    } else {
        method = nil
    }
    let idValue = value.value(forKey: "id")
    if let method {
        let params = value.value(forKey: "params") ?? .null
        if let idValue {
            guard let key = RequestKey(json: idValue) else {
                return .failure(.message("request id is neither number nor string"))
            }
            return .success(.serverRequest(ServerRequest(id: key, method: method, params: params)))
        }
        return .success(.notification(Notification(method: method, params: params)))
    }
    guard let idValue else {
        return .failure(.message("message has neither method nor id"))
    }
    guard let key = RequestKey(json: idValue) else {
        return .failure(.message("response id is neither number nor string"))
    }
    if let result = value.value(forKey: "result") {
        return .success(.response(id: key, result: .success(result)))
    }
    if let error = value.value(forKey: "error") {
        let code = error["code"].asInt64 ?? -32700
        let message = error["message"].asString ?? "unknown error"
        let data = error.value(forKey: "data")
        return .success(
            .response(
                id: key,
                result: .failure(.rpc(code: code, message: message, data: data))
            ))
    }
    return .failure(.message("response has neither result nor error"))
}

/// Answers a `workspace/configuration` request from a config value.
public func workspaceConfigurationResponse(
    params: LspJSON,
    config: LspJSON
) throws -> LspJSON {
    guard let items = params.value(forKey: "items")?.asArray else {
        throw LspError.rpc(
            code: ERROR_INVALID_PARAMS,
            message: "workspace/configuration requires params.items to be an array",
            data: nil
        )
    }
    var out: [LspJSON] = []
    out.reserveCapacity(items.count)
    for item in items {
        let section = item.value(forKey: "section")?.asString
        let value: LspJSON
        switch section {
        case .none:
            value = config
        case .some(""):
            value = config
        case .some(let path):
            var current = config
            var found = true
            for part in path.split(separator: ".", omittingEmptySubsequences: false) {
                if let next = current.value(forKey: String(part)) {
                    current = next
                } else {
                    found = false
                    break
                }
            }
            value = found ? current : .null
        }
        out.append(value)
    }
    return .array(out)
}

/// Errors surfaced by `LspClient`.
public enum LspError: Error, Equatable, CustomStringConvertible {
    case rpc(code: Int64, message: String, data: LspJSON?)
    case timeout(method: String, id: RequestKey)
    case cancelled(id: RequestKey)
    case connectionClosed(String)
    case closed
    case notReady(state: ClientState)
    case invalidState(String)
    case tooManyPending
    case documentNotOpen(String)
    case documentAlreadyOpen(String)
    case versionOverflow(String)
    case invalidChange(String)
    case invalidUri(String)
    case serialization(String)
    case deserialization(String)
    case transport(String)

    public var description: String {
        switch self {
        case .rpc(let code, let message, _):
            return "JSON-RPC error \(code): \(message)"
        case .timeout(let method, let id):
            return "request \(method) (\(id)) timed out"
        case .cancelled(let id):
            return "request \(id) cancelled"
        case .connectionClosed(let message):
            return "connection closed: \(message)"
        case .closed:
            return "client is closed"
        case .notReady(let state):
            return "client not ready (state: \(state))"
        case .invalidState(let message):
            return "invalid state: \(message)"
        case .tooManyPending:
            return "too many pending requests"
        case .documentNotOpen(let uri):
            return "document not open: \(uri)"
        case .documentAlreadyOpen(let uri):
            return "document already open: \(uri)"
        case .versionOverflow(let uri):
            return "document version overflow: \(uri)"
        case .invalidChange(let message):
            return "invalid change: \(message)"
        case .invalidUri(let uri):
            return "invalid URI: \(uri)"
        case .serialization(let message):
            return "serialization failed: \(message)"
        case .deserialization(let message):
            return "deserialization failed: \(message)"
        case .transport(let message):
            return "transport failed: \(message)"
        }
    }
}

private final class PendingRequest {
    private let lock = NSLock()
    private var result: Result<LspJSON, LspError>?
    private var continuation: CheckedContinuation<Result<LspJSON, LspError>, Never>?

    func resume(_ value: Result<LspJSON, LspError>) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = value
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }

    func wait() async -> Result<LspJSON, LspError> {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<LspJSON, LspError>, Never>) in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

/// Handle for a request sent with `sendRequest`.
public final class RequestHandle {
    private let pending: PendingRequest

    fileprivate init(pending: PendingRequest) {
        self.pending = pending
    }

    public func result() async -> Result<LspJSON, LspError> {
        await pending.wait()
    }

    public func value() async throws -> LspJSON {
        try await result().get()
    }
}

private final class OneShot {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func signal() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(returning: true)
    }

    private func timeout() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(returning: false)
    }

    func wait(timeout: Duration) async -> Bool {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.timeout()
        }
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(returning: true)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
        timer.cancel()
        return result
    }
}

private struct Outgoing {
    let value: LspJSON
    let flushed: OneShot?
}

private struct ErasedByteReader: LspByteReader {
    let inner: any LspByteReader
    func readChunk() async throws -> [UInt8]? {
        try await inner.readChunk()
    }
}

private struct ErasedByteWriter: LspByteWriter {
    let inner: any LspByteWriter
    func writeChunk(_ bytes: [UInt8]) async throws {
        try await inner.writeChunk(bytes)
    }
    func flushChunk() async throws {
        try await inner.flushChunk()
    }
}

/// An async LSP client.
public final class LspClient: @unchecked Sendable {
    private let stateLock = NSLock()
    private var _state: ClientState = .uninitialized
    private var _negotiated: NegotiatedCapabilities?
    private var documents: [String: Int] = [:]
    private var nextID: Int64 = 1

    private let pendingLock = NSLock()
    private var pending: [RequestKey: PendingRequest] = [:]

    private let outboundLock = NSLock()
    private var outboundContinuation: AsyncStream<Outgoing>.Continuation?
    private var outboundClosed = false

    private var readerTask: Task<Void, Never>?
    private var writerTask: Task<Void, Never>?

    private let handler: any LspHandler
    private let readerSource: any LspByteReader
    private let writerSink: any LspByteWriter

    public init(
        reader: any LspByteReader,
        writer: any LspByteWriter,
        handler: any LspHandler
    ) {
        self.handler = handler
        self.readerSource = reader
        self.writerSink = writer
        let (stream, continuation) = AsyncStream<Outgoing>.makeStream()
        self.outboundContinuation = continuation
        self.writerTask = Task { [weak self] in
            guard let self else { return }
            await self.runWriter(stream: stream)
        }
        self.readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReader()
        }
    }

    public func state() -> ClientState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    private func setState(_ state: ClientState) {
        stateLock.lock()
        _state = state
        stateLock.unlock()
    }

    public func negotiated() -> NegotiatedCapabilities? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _negotiated
    }

    public func initialize(
        params: InitializeParams,
        timeout: Duration
    ) async throws -> InitializeResult {
        let initializeError: LspError? = withLocked(stateLock) {
            if _state != .uninitialized {
                return .invalidState("initialize called while \(_state)")
            }
            _state = .initializing
            return nil
        }
        if let initializeError { throw initializeError }

        var offered: [String] = []
        if let encodingsValue = params.capabilities.raw["general"].value(
            forKey: "positionEncodings"),
            let items = encodingsValue.asArray
        {
            offered = items.compactMap { $0.asString }
        }
        let resultValue: LspJSON
        do {
            resultValue = try await callInner(
                method: "initialize",
                params: params.toJSON(),
                timeout: timeout
            )
        } catch {
            await failInitialize()
            throw error
        }
        let parsed: InitializeResult
        do {
            parsed = try InitializeResult(json: resultValue)
        } catch {
            await failInitialize()
            throw LspError.deserialization("initialize result: \(error)")
        }
        let negotiated: NegotiatedCapabilities
        do {
            negotiated = try NegotiatedCapabilities.fromResult(parsed, offeredEncodings: offered)
        } catch {
            await failInitialize()
            throw LspError.deserialization("initialize result: \(error)")
        }
        withLocked(stateLock) {
            _negotiated = negotiated
            _state = .ready
        }
        try notifyUnchecked(method: "initialized", params: .object([]))
        return parsed
    }

    private func failInitialize() async {
        setState(.exited)
        _ = sendRaw(
            lspObject([
                ("jsonrpc", .string("2.0")),
                ("method", .string("exit")),
                ("params", .null),
            ]))
    }

    public func request(
        method: String,
        params: LspJSON,
        timeout: Duration = DEFAULT_REQUEST_TIMEOUT
    ) async throws -> LspJSON {
        try requireReady()
        return try await callInner(method: method, params: params, timeout: timeout)
    }

    public func sendRequest(
        method: String,
        params: LspJSON
    ) async throws -> (RequestKey, RequestHandle) {
        try requireReady()
        return try sendRequestInner(method: method, params: params)
    }

    private func sendRequestInner(
        method: String,
        params: LspJSON
    ) throws -> (RequestKey, RequestHandle) {
        stateLock.lock()
        let idNumber = nextID
        nextID = nextID &+ 1
        stateLock.unlock()
        let id = RequestKey.number(idNumber)
        let pendingRequest = PendingRequest()
        pendingLock.lock()
        if pending.count >= MAX_PENDING_REQUESTS {
            pendingLock.unlock()
            throw LspError.tooManyPending
        }
        pending[id] = pendingRequest
        pendingLock.unlock()
        let wire = lspObject([
            ("jsonrpc", .string("2.0")),
            ("id", id.jsonValue),
            ("method", .string(method)),
            ("params", params),
        ])
        if !enqueueOutgoing(Outgoing(value: wire, flushed: nil)) {
            pendingLock.lock()
            pending.removeValue(forKey: id)
            pendingLock.unlock()
            throw LspError.closed
        }
        return (id, RequestHandle(pending: pendingRequest))
    }

    private func callInner(
        method: String,
        params: LspJSON,
        timeout: Duration
    ) async throws -> LspJSON {
        let (id, handle) = try sendRequestInner(method: method, params: params)
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            if Task.isCancelled { return }
            self?.timeoutPending(id: id, method: method)
        }
        let result = await handle.result()
        timeoutTask.cancel()
        return try result.get()
    }

    private func timeoutPending(id: RequestKey, method: String) {
        pendingLock.lock()
        let removed = pending.removeValue(forKey: id)
        pendingLock.unlock()
        guard let removed else { return }
        _ = try? notifyUnchecked(
            method: "$/cancelRequest",
            params: lspObject([("id", id.jsonValue)])
        )
        removed.resume(.failure(.timeout(method: method, id: id)))
    }

    public func cancel(_ id: RequestKey) async throws {
        let removed = withLocked(pendingLock) { pending.removeValue(forKey: id) }
        if let removed {
            removed.resume(.failure(.cancelled(id: id)))
        }
        try await notify(method: "$/cancelRequest", params: lspObject([("id", id.jsonValue)]))
    }

    public func notify(method: String, params: LspJSON) async throws {
        try requireReady()
        try notifyUnchecked(method: method, params: params)
    }

    private func notifyUnchecked(method: String, params: LspJSON) throws {
        let wire = lspObject([
            ("jsonrpc", .string("2.0")),
            ("method", .string(method)),
            ("params", params),
        ])
        let result = sendRaw(wire)
        if case .failure(let error) = result {
            throw error
        }
    }

    private func sendRaw(_ value: LspJSON) -> Result<Void, LspError> {
        if enqueueOutgoing(Outgoing(value: value, flushed: nil)) {
            return .success(())
        }
        return .failure(.closed)
    }

    private func enqueueOutgoing(_ outgoing: Outgoing) -> Bool {
        outboundLock.lock()
        defer { outboundLock.unlock() }
        if outboundClosed { return false }
        outboundContinuation?.yield(outgoing)
        return true
    }

    private func closeOutbound() {
        outboundLock.lock()
        if !outboundClosed {
            outboundClosed = true
            outboundContinuation?.finish()
        }
        outboundLock.unlock()
    }

    public func shutdown(timeout: Duration = DEFAULT_SHUTDOWN_TIMEOUT) async throws -> LspJSON {
        let shutdownError: LspError? = withLocked(stateLock) {
            if _state != .ready {
                return .invalidState("shutdown called while \(_state)")
            }
            _state = .shuttingDown
            return nil
        }
        if let shutdownError { throw shutdownError }

        let result: Result<LspJSON, LspError>
        do {
            result = .success(
                try await callInner(method: "shutdown", params: .null, timeout: timeout))
        } catch let error as LspError {
            result = .failure(error)
        } catch {
            result = .failure(.transport(String(describing: error)))
        }
        _ = try? await exit()
        return try result.get()
    }

    public func exit() async throws {
        let exitError: LspError? = withLocked(stateLock) {
            if _state != .shuttingDown {
                return .invalidState("exit called while \(_state)")
            }
            _state = .exited
            return nil
        }
        if let exitError { throw exitError }
        let flushed = OneShot()
        let outgoing = Outgoing(
            value: lspObject([
                ("jsonrpc", .string("2.0")),
                ("method", .string("exit")),
                ("params", .null),
            ]),
            flushed: flushed
        )
        if !enqueueOutgoing(outgoing) {
            throw LspError.closed
        }
        _ = await flushed.wait(timeout: .seconds(1))
    }

    public func close() async {
        setState(.exited)
        failAllPending { .closed }
        readerTask?.cancel()
        writerTask?.cancel()
        readerTask = nil
        writerTask = nil
        closeOutbound()
        if let stream = readerSource as? LspByteStream {
            await stream.shutdownStream()
        }
        if let stream = writerSink as? LspByteStream {
            await stream.shutdownStream()
        }
        handler.onClose(.closed)
    }

    private func requireReady() throws {
        let current = state()
        if current == .ready { return }
        if current == .exited { throw LspError.closed }
        throw LspError.notReady(state: current)
    }

    private func removePending(_ id: RequestKey) -> PendingRequest? {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pending.removeValue(forKey: id)
    }

    private func failAllPending(_ make: () -> LspError) {
        pendingLock.lock()
        let entries = pending
        pending.removeAll()
        pendingLock.unlock()
        for (_, request) in entries {
            request.resume(.failure(make()))
        }
    }

    private func runWriter(stream: AsyncStream<Outgoing>) async {
        let writer = MessageWriter(inner: ErasedByteWriter(inner: writerSink))
        for await outgoing in stream {
            do {
                try await writer.send(outgoing.value)
                outgoing.flushed?.signal()
            } catch {
                outgoing.flushed?.signal()
                setState(.exited)
                let message = String(describing: error)
                failAllPending { .connectionClosed("writer failed: \(message)") }
                return
            }
        }
    }

    private func runReader() async {
        let messages = MessageReader(inner: ErasedByteReader(inner: readerSource))
        var outcome: Result<Void, LspError> = .success(())
        loop: while !Task.isCancelled {
            let value: LspJSON?
            do {
                value = try await messages.recv()
            } catch let error as TransportError {
                outcome = .failure(.connectionClosed(error.description))
                break
            } catch {
                outcome = .failure(.connectionClosed(String(describing: error)))
                break
            }
            guard let value else {
                outcome = .success(())
                break
            }
            switch classify(value) {
            case .success(.response(let id, let result)):
                if let request = removePending(id) {
                    request.resume(result)
                }
            case .success(.notification(let notification)):
                handler.onNotification(notification)
            case .success(.serverRequest(let request)):
                let reply: LspJSON
                switch handler.onServerRequest(request) {
                case .success(let result):
                    reply = lspObject([
                        ("jsonrpc", .string("2.0")),
                        ("id", request.id.jsonValue),
                        ("result", result ?? .null),
                    ])
                case .failure(let error):
                    if case .rpc(let code, let message, let data) = error {
                        reply = lspObject([
                            ("jsonrpc", .string("2.0")),
                            ("id", request.id.jsonValue),
                            (
                                "error",
                                lspObject([
                                    ("code", .int(code)),
                                    ("message", .string(message)),
                                    ("data", data ?? .null),
                                ])
                            ),
                        ])
                    } else {
                        reply = lspObject([
                            ("jsonrpc", .string("2.0")),
                            ("id", request.id.jsonValue),
                            (
                                "error",
                                lspObject([
                                    ("code", .int(-32603)),
                                    ("message", .string(error.description)),
                                    ("data", .null),
                                ])
                            ),
                        ])
                    }
                }
                if !enqueueOutgoing(Outgoing(value: reply, flushed: nil)) {
                    outcome = .success(())
                    break loop
                }
            case .failure:
                break
            }
        }
        if Task.isCancelled { return }
        setState(.exited)
        switch outcome {
        case .success:
            failAllPending { .connectionClosed("server closed the stream") }
            handler.onClose(nil)
        case .failure(let error):
            failAllPending { error }
            handler.onClose(error)
        }
    }

    // MARK: - Document synchronization

    private func parseURI(_ uri: String) throws -> String {
        guard isValidLspUri(uri) else { throw LspError.invalidUri(uri) }
        return uri
    }

    public func didOpen(
        uri: String,
        languageId: String,
        version: Int,
        text: String
    ) async throws {
        try requireReady()
        _ = try parseURI(uri)
        let alreadyOpen: Bool = withLocked(stateLock) {
            if documents[uri] != nil { return true }
            documents[uri] = version
            return false
        }
        if alreadyOpen { throw LspError.documentAlreadyOpen(uri) }
        if negotiated()?.openClose == true {
            try notifyUnchecked(
                method: "textDocument/didOpen",
                params: lspObject([
                    (
                        "textDocument",
                        lspObject([
                            ("uri", .string(uri)),
                            ("languageId", .string(languageId)),
                            ("version", .int(Int64(version))),
                            ("text", .string(text)),
                        ])
                    )
                ])
            )
        }
    }

    public func didChange(
        uri: String,
        changes: [TextDocumentContentChangeEvent]
    ) async throws {
        try requireReady()
        if changes.isEmpty { return }
        guard let negotiated = negotiated() else {
            throw LspError.notReady(state: state())
        }
        if negotiated.syncKind == .none { return }
        let wireChanges: [TextDocumentContentChangeEvent]
        if negotiated.syncKind == .full {
            guard let lastFull = changes.last(where: { $0.range == nil }) else {
                throw LspError.invalidChange("full-sync server requires a range-less change")
            }
            wireChanges = [lastFull]
        } else {
            wireChanges = changes
        }
        _ = try parseURI(uri)
        enum ChangeVersionResult {
            case ok(Int)
            case notOpen
            case overflow
        }
        let versionResult: ChangeVersionResult = withLocked(stateLock) {
            guard let current = documents[uri] else { return .notOpen }
            let (next, overflow) = current.addingReportingOverflow(1)
            if overflow || next > Int(Int32.max) { return .overflow }
            documents[uri] = next
            return .ok(next)
        }
        let next: Int
        switch versionResult {
        case .ok(let value): next = value
        case .notOpen: throw LspError.documentNotOpen(uri)
        case .overflow: throw LspError.versionOverflow(uri)
        }
        try notifyUnchecked(
            method: "textDocument/didChange",
            params: lspObject([
                (
                    "textDocument",
                    lspObject([
                        ("uri", .string(uri)),
                        ("version", .int(Int64(next))),
                    ])
                ),
                ("contentChanges", .array(wireChanges.map { $0.toJSON() })),
            ])
        )
    }

    public func didChangeFull(uri: String, text: String) async throws {
        try await didChange(
            uri: uri,
            changes: [TextDocumentContentChangeEvent(range: nil, text: text)]
        )
    }

    public func didSave(uri: String, includeText: String?) async throws {
        try requireReady()
        let isOpen = withLocked(stateLock) { documents[uri] != nil }
        if !isOpen {
            throw LspError.documentNotOpen(uri)
        }
        let include = negotiated()?.saveIncludeText ?? false
        _ = try parseURI(uri)
        var members: [JSONMember] = [
            JSONMember(key: "textDocument", value: lspObject([("uri", .string(uri))]))
        ]
        if include, let includeText {
            members.append(JSONMember(key: "text", value: .string(includeText)))
        }
        try notifyUnchecked(method: "textDocument/didSave", params: .object(members))
    }

    public func didClose(uri: String) async throws {
        try requireReady()
        let removed = withLocked(stateLock) { documents.removeValue(forKey: uri) != nil }
        if !removed {
            throw LspError.documentNotOpen(uri)
        }
        if negotiated()?.openClose == true {
            let parsed = try parseURI(uri)
            try notifyUnchecked(
                method: "textDocument/didClose",
                params: lspObject([
                    ("textDocument", lspObject([("uri", .string(parsed))]))
                ])
            )
        }
    }

    public func documentVersion(_ uri: String) -> Int? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return documents[uri]
    }

    public func isOpen(_ uri: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return documents[uri] != nil
    }
}

// MARK: - Defaults and params

/// A document selector entry (all fields optional).
public struct DocumentFilter: Equatable, Sendable {
    public var language: String?
    public var scheme: String?
    public var pattern: String?

    public init(language: String? = nil, scheme: String? = nil, pattern: String? = nil) {
        self.language = language
        self.scheme = scheme
        self.pattern = pattern
    }

    public func toJSON() -> LspJSON {
        var members: [JSONMember] = []
        if let language { members.append(JSONMember(key: "language", value: .string(language))) }
        if let scheme { members.append(JSONMember(key: "scheme", value: .string(scheme))) }
        if let pattern { members.append(JSONMember(key: "pattern", value: .string(pattern))) }
        return .object(members)
    }
}

/// The editor's default client capabilities.
public func defaultClientCapabilities() -> ClientCapabilities {
    let markup = LspJSON.array([.string("markdown"), .string("plaintext")])
    let goto = lspObject([
        ("dynamicRegistration", .bool(false)),
        ("linkSupport", .bool(true)),
    ])
    let valueKindSet: [LspJSON] = (1...25).map { .int(Int64($0)) }
    let raw = lspObject([
        (
            "workspace",
            lspObject([
                ("configuration", .bool(true)),
                (
                    "workspaceEdit",
                    lspObject([
                        ("documentChanges", .bool(true)),
                        (
                            "resourceOperations",
                            .array([
                                .string("create"), .string("rename"), .string("delete"),
                            ])
                        ),
                        (
                            "changeAnnotationSupport",
                            lspObject([
                                ("groupsOnLabel", .bool(true))
                            ])
                        ),
                    ])
                ),
                (
                    "symbol",
                    lspObject([
                        ("dynamicRegistration", .bool(false))
                    ])
                ),
            ])
        ),
        (
            "textDocument",
            lspObject([
                (
                    "synchronization",
                    lspObject([
                        ("dynamicRegistration", .bool(false)),
                        ("willSave", .bool(false)),
                        ("willSaveWaitUntil", .bool(false)),
                        ("didSave", .bool(true)),
                    ])
                ),
                (
                    "hover",
                    lspObject([
                        ("dynamicRegistration", .bool(false)),
                        ("contentFormat", markup),
                    ])
                ),
                (
                    "signatureHelp",
                    lspObject([
                        ("dynamicRegistration", .bool(false)),
                        ("contextSupport", .bool(true)),
                        (
                            "signatureInformation",
                            lspObject([
                                ("documentationFormat", markup),
                                (
                                    "parameterInformation",
                                    lspObject([
                                        ("labelOffsetSupport", .bool(true))
                                    ])
                                ),
                                ("activeParameterSupport", .bool(true)),
                            ])
                        ),
                    ])
                ),
                (
                    "references",
                    lspObject([
                        ("dynamicRegistration", .bool(false))
                    ])
                ),
                (
                    "documentSymbol",
                    lspObject([
                        ("dynamicRegistration", .bool(false)),
                        ("hierarchicalDocumentSymbolSupport", .bool(true)),
                    ])
                ),
                ("declaration", goto),
                ("definition", goto),
                ("typeDefinition", goto),
                ("implementation", goto),
                (
                    "rename",
                    lspObject([
                        ("dynamicRegistration", .bool(false)),
                        ("prepareSupport", .bool(true)),
                        ("prepareSupportDefaultBehavior", .int(1)),
                        ("honorsChangeAnnotations", .bool(true)),
                    ])
                ),
                (
                    "publishDiagnostics",
                    lspObject([
                        ("relatedInformation", .bool(true))
                    ])
                ),
                (
                    "completion",
                    lspObject([
                        ("contextSupport", .bool(true)),
                        (
                            "completionItem",
                            lspObject([
                                ("snippetSupport", .bool(true)),
                                ("commitCharactersSupport", .bool(true)),
                                ("documentationFormat", markup),
                                ("deprecatedSupport", .bool(true)),
                                ("preselectSupport", .bool(true)),
                                ("insertReplaceSupport", .bool(true)),
                                ("labelDetailsSupport", .bool(true)),
                                (
                                    "resolveSupport",
                                    lspObject([
                                        (
                                            "properties",
                                            .array([.string("documentation"), .string("detail")])
                                        )
                                    ])
                                ),
                            ])
                        ),
                        (
                            "completionItemKind",
                            lspObject([
                                ("valueSet", .array(valueKindSet))
                            ])
                        ),
                    ])
                ),
            ])
        ),
        (
            "window",
            lspObject([
                ("workDoneProgress", .bool(true))
            ])
        ),
        (
            "general",
            lspObject([
                ("positionEncodings", .array([.string("utf-16")]))
            ])
        ),
    ])
    return ClientCapabilities(raw: raw)
}

/// Builds `InitializeParams` for Kestrel.
public func initializeParams(
    workspaceFolders: [WorkspaceFolder]? = nil,
    capabilities: ClientCapabilities
) -> InitializeParams {
    InitializeParams(
        processId: nil,
        rootUri: nil,
        rootPath: nil,
        initializationOptions: nil,
        capabilities: capabilities,
        trace: nil,
        workspaceFolders: workspaceFolders,
        clientInfo: ClientInfo(name: "kestrel", version: "0.1.0"),
        locale: nil
    )
}

/// A document selector matching any document.
public func anyDocumentSelector() -> [DocumentFilter] {
    [DocumentFilter()]
}
