import Foundation

/// Errors surfaced by ``RemoteDaemonClient`` to the workspace UI.
enum RemoteClientError: Error, Equatable, LocalizedError {
    case notConnected
    case alreadyConnected
    case capabilityNotNegotiated(RemoteCapability)
    case daemon(code: RemoteErrorCode, message: String)
    case closed(String?)
    case transport(String)
    case protocolViolation(String)
    case unexpectedResponse(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a remote host."
        case .alreadyConnected:
            return "Already connected to a remote host."
        case .capabilityNotNegotiated(let capability):
            return "\(capability.displayName) isn't available on this host. Update kestrel-remote on the host, or pick another host."
        case .daemon(_, let message):
            return message.isEmpty ? "The remote host reported an error." : message
        case .closed(let detail):
            return detail ?? "The remote connection closed."
        case .transport(let detail):
            return detail
        case .protocolViolation(let detail):
            return "Remote protocol error: \(detail)"
        case .unexpectedResponse(let detail):
            return "Unexpected response from the remote host (\(detail))."
        }
    }

    /// Builds the client error for a daemon `error` response.
    static func daemonError(code: RemoteErrorCode, message: String) -> RemoteClientError {
        .daemon(code: code, message: message)
    }
}

/// Events from a spawned remote language server session.
enum RemoteLspEvent: Equatable {
    case spawned
    case data(String)
    case exited(code: Int32)
}

/// Client for one `kestrel-remote` daemon session over protocol v1.
///
/// Owns request-ID correlation: unary calls (`FsRead`, `FsList`, …)
/// resolve on their terminal response, while streamed operations
/// (watch, search, LSP pipe) forward every chunk until their terminal
/// `exit`/`error`. Cancelling a returned stream sends `Cancel` to the
/// daemon. All mutable state is actor-isolated; transport callbacks hop
/// onto the actor before touching it.
actor RemoteDaemonClient {
    /// Port a directly reachable daemon endpoint listens on by default
    /// (the host-side forwarder the picker documents; SSH-carried
    /// sessions ignore it).
    static let defaultPort = 7899

    private var transport: RemoteByteTransport?
    private var decoder = RemoteFrameDecoder()
    private var nextID: UInt64 = 1
    private var waiters: [UInt64: CheckedContinuation<RemoteResponse, Error>] = [:]
    private var streams: [UInt64: AsyncStream<RemoteResponse>.Continuation] = [:]
    private var spawnWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private var sessionClosed = true

    /// Capabilities the daemon enabled for this session (post-intersection).
    private(set) var negotiatedCapabilities: RemoteCapabilities?
    /// Daemon implementation version from the handshake `pong`.
    private(set) var daemonVersion: String?
    /// Negotiated protocol major from the handshake.
    private(set) var negotiatedProtocolVersion: UInt32?

    var isConnected: Bool { transport != nil && !sessionClosed }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    // MARK: - Session lifecycle

    /// Connects the transport and runs the `Hello`/`Pong` handshake.
    /// Throws without leaving half-open state behind on any failure.
    func connect(transport: RemoteByteTransport,
                 capabilities: RemoteCapabilities = .workspace) async throws {
        guard !isConnected else { throw RemoteClientError.alreadyConnected }
        self.transport = transport
        sessionClosed = false
        decoder = RemoteFrameDecoder()
        transport.onData = { [weak self] data in
            Task { await self?.handleIncoming(data) }
        }
        transport.onClose = { [weak self] error in
            Task { await self?.handleClose(error) }
        }
        do {
            try await transport.connect()
            let helloID = allocateID()
            let response = try await callUnary(
                id: helloID,
                request: .hello(id: helloID, protocolVersion: RemoteProto.protocolVersion,
                                version: Self.appVersion, capabilities: capabilities))
            guard case .pong(_, let protocolVersion, let version, let negotiated) = response else {
                throw RemoteClientError.unexpectedResponse("handshake")
            }
            negotiatedProtocolVersion = protocolVersion
            daemonVersion = version
            negotiatedCapabilities = negotiated
        } catch {
            failAllSessions(with: error)
            self.transport?.close()
            self.transport = nil
            sessionClosed = true
            throw error
        }
    }

    /// Ends the session: pending calls fail, streams finish, transport closes.
    func disconnect() {
        guard transport != nil else { return }
        sessionClosed = true
        failAllSessions(with: RemoteClientError.closed(nil))
        let closing = transport
        transport = nil
        closing?.close()
    }

    // MARK: - Unary operations

    func listDirectory(path: String) async throws -> [RemoteFsEntry] {
        try requireCapability(.fsRead)
        let response = try await unaryRequest { id in .fsList(id: id, path: path, includeHidden: true) }
        guard case .fsListResult(_, _, let entries) = response else {
            throw RemoteClientError.unexpectedResponse("fs_list_result")
        }
        return entries
    }

    func readFile(path: String, offset: UInt64? = nil, maxBytes: Int? = nil) async throws
        -> (path: String, data: String, eof: Bool) {
        try requireCapability(.fsRead)
        let response = try await unaryRequest { id in
            .fsRead(id: id, path: path, offset: offset, maxBytes: maxBytes)
        }
        guard case .fsReadResult(_, let readPath, let data, let eof) = response else {
            throw RemoteClientError.unexpectedResponse("fs_read_result")
        }
        return (readPath, data, eof)
    }

    func writeFile(path: String, data: String, atomic: Bool = true) async throws {
        try requireCapability(.fsWrite)
        _ = try await unaryRequest { id in .fsWrite(id: id, path: path, data: data, atomic: atomic) }
    }

    func stat(path: String) async throws -> RemoteFsStat {
        try requireCapability(.fsRead)
        let response = try await unaryRequest { id in .fsStat(id: id, path: path) }
        guard case .fsStatResult(_, let stat) = response else {
            throw RemoteClientError.unexpectedResponse("fs_stat_result")
        }
        return stat
    }

    // MARK: - Streamed operations

    /// Subscribes to changes under `path`. Cancelling iteration sends
    /// `Cancel` for the subscription (clean end); a daemon error ends
    /// the stream throwing ``RemoteClientError/daemon(code:message:)``.
    func watch(path: String, recursive: Bool = true) throws -> AsyncThrowingStream<RemoteWatchEvent, Error> {
        try requireCapability(.fsWatch)
        let id = allocateID()
        let raw = registerStream(id: id)
        sendIgnoringResult(.fsWatch(id: id, path: path, recursive: recursive))
        return makeTypedStream(id: id, raw: raw) { response, yield, finish in
            switch response {
            case .fsWatchEvent(_, let event):
                yield(event)
            case .exit:
                finish(nil)
            case .error(_, let code, let message):
                if code == .cancelled { finish(nil) }
                else { finish(RemoteClientError.daemon(code: code, message: message)) }
            default:
                break
            }
        }
    }

    /// Runs a host-side text search, streaming hits. Cancelling
    /// iteration sends `Cancel`.
    func search(root: String, pattern: String, regex: Bool, caseSensitive: Bool,
                glob: String? = nil, maxResults: Int? = nil)
        throws -> AsyncThrowingStream<RemoteSearchHit, Error> {
        try requireCapability(.search)
        let id = allocateID()
        let raw = registerStream(id: id)
        sendIgnoringResult(.search(id: id, root: root, pattern: pattern, regex: regex,
                                    caseSensitive: caseSensitive, glob: glob, maxResults: maxResults))
        return makeTypedStream(id: id, raw: raw) { response, yield, finish in
            switch response {
            case .searchResult(_, let hit):
                yield(hit)
            case .exit:
                finish(nil)
            case .error(_, let code, let message):
                if code == .cancelled { finish(nil) }
                else { finish(RemoteClientError.daemon(code: code, message: message)) }
            default:
                break
            }
        }
    }

    /// Spawns a language server on the host and returns its session ID
    /// plus the typed event stream (`spawned`, then `data` chunks).
    /// Awaiting this call includes waiting for `lsp_spawned`.
    func spawnLsp(program: String, args: [String], cwd: String?)
        async throws -> (id: UInt64, events: AsyncThrowingStream<RemoteLspEvent, Error>) {
        try requireCapability(.lsp)
        let id = allocateID()
        let raw = registerStream(id: id)
        let events: AsyncThrowingStream<RemoteLspEvent, Error> = makeTypedStream(id: id, raw: raw) { response, yield, finish in
            switch response {
            case .lspSpawned:
                yield(.spawned)
            case .lspData(_, let data):
                yield(.data(data))
            case .exit(_, let code):
                yield(.exited(code: code))
                finish(nil)
            case .error(_, let code, let message):
                if code == .cancelled { finish(nil) }
                else { finish(RemoteClientError.daemon(code: code, message: message)) }
            default:
                break
            }
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                spawnWaiters[id] = continuation
                sendIgnoringResult(.lspSpawn(id: id, program: program, args: args, cwd: cwd))
            }
        } catch {
            spawnWaiters.removeValue(forKey: id)
            if let continuation = streams.removeValue(forKey: id) { continuation.finish() }
            throw error
        }
        return (id, events)
    }

    /// Writes raw LSP bytes (a complete or partial stdio chunk) to a
    /// spawned server's stdin. No direct reply.
    func sendLspData(id: UInt64, data: String) async throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        try await send(.lspData(id: id, data: data))
    }

    /// Asks a language server session to terminate; its event stream
    /// ends with `exited` (or an error) from the daemon.
    func closeLsp(id: UInt64) async throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        try await send(.lspClose(id: id))
    }

    // MARK: - Capability gating

    private func requireCapability(_ capability: RemoteCapability) throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        guard let negotiatedCapabilities, negotiatedCapabilities.isEnabled(capability) else {
            throw RemoteClientError.capabilityNotNegotiated(capability)
        }
    }

    // MARK: - Request plumbing

    private func allocateID() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    private func unaryRequest(_ makeRequest: (UInt64) -> RemoteRequest) async throws -> RemoteResponse {
        guard isConnected else { throw RemoteClientError.notConnected }
        let id = allocateID()
        return try await callUnary(id: id, request: makeRequest(id))
    }

    private func callUnary(id: UInt64, request: RemoteRequest) async throws -> RemoteResponse {
        guard isConnected else { throw RemoteClientError.notConnected }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteResponse, Error>) in
            waiters[id] = continuation
            Task { [weak self] in
                do {
                    guard let self else { return }
                    try await self.send(request)
                } catch {
                    await self?.resumeWaiter(id: id, throwing: error)
                }
            }
        }
    }

    private func resumeWaiter(id: UInt64, throwing error: Error) {
        waiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func send(_ request: RemoteRequest) async throws {
        guard let transport, isConnected else { throw RemoteClientError.notConnected }
        let frame: Data
        do {
            frame = try RemoteFrameCodec.encode(request)
        } catch let error as RemoteProtoError {
            throw RemoteClientError.protocolViolation(frameErrorDescription(error))
        }
        do {
            try await transport.send(frame)
        } catch let error as RemoteTransportError {
            throw RemoteClientError.transport(error.localizedDescription)
        } catch {
            throw RemoteClientError.transport(error.localizedDescription)
        }
    }

    private func sendIgnoringResult(_ request: RemoteRequest) {
        Task { [weak self] in _ = try? await self?.send(request) }
    }

    private func frameErrorDescription(_ error: RemoteProtoError) -> String {
        switch error {
        case .tooLarge(let bytes): return "message of \(bytes) bytes exceeds the frame limit"
        case .malformed(let detail): return detail
        case .unknownType(let type): return "unknown message type \(type)"
        }
    }

    // MARK: - Incoming routing

    private func handleIncoming(_ data: Data) {
        decoder.append(data)
        do {
            while let payload = try decoder.nextPayload() {
                let response = try RemoteResponse.decode(payload: payload)
                route(response)
            }
        } catch {
            // A framing/protocol failure poisons the session: fail every
            // pending operation loudly instead of desyncing silently.
            let error = RemoteClientError.protocolViolation("\(error)")
            failAllSessions(with: error)
            transport?.close()
            transport = nil
            sessionClosed = true
        }
    }

    private func route(_ response: RemoteResponse) {
        let id = response.id
        if response.isTerminal, let waiter = waiters.removeValue(forKey: id) {
            switch response {
            case .error(_, let code, let message):
                waiter.resume(throwing: RemoteClientError.daemon(code: code, message: message))
            default:
                waiter.resume(returning: response)
            }
            return
        }
        if let continuation = streams[id] {
            continuation.yield(response)
            if response.isTerminal {
                continuation.finish()
                streams.removeValue(forKey: id)
            }
            return
        }
        // Spawn handshakes also surface as stream events (handled by the
        // LSP pump); late or unmatched frames are dropped by design.
    }

    private func handleClose(_ error: Error?) {
        guard !sessionClosed else { return }
        sessionClosed = true
        let detail = error.map { RemoteClientError.closed($0.localizedDescription) }
            ?? RemoteClientError.closed(nil)
        failAllSessions(with: detail)
        transport = nil
    }

    private func failAllSessions(with error: Error) {
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters.values { waiter.resume(throwing: error) }
        let pendingSpawns = spawnWaiters
        spawnWaiters.removeAll()
        for waiter in pendingSpawns.values { waiter.resume(throwing: error) }
        let pendingStreams = streams
        streams.removeAll()
        for continuation in pendingStreams.values { continuation.finish() }
    }

    // MARK: - Stream registration and typed forwarding

    private func registerStream(id: UInt64) -> AsyncStream<RemoteResponse> {
        final class Box { var continuation: AsyncStream<RemoteResponse>.Continuation? }
        let box = Box()
        let raw = AsyncStream<RemoteResponse> { continuation in
            box.continuation = continuation
        }
        if let continuation = box.continuation {
            streams[id] = continuation
        }
        return raw
    }

    func cancelStream(id: UInt64) async {
        if let continuation = streams.removeValue(forKey: id) {
            continuation.finish()
        }
        guard isConnected else { return }
        let cancelID = allocateID()
        try? await send(.cancel(id: cancelID, target: id))
    }

    /// Bridges a raw response stream into a typed throwing stream. The
    /// `handle` closure yields values or finishes (throwing on daemon
    /// errors); if the raw stream ends without a terminal frame the
    /// typed stream finishes throwing `closed`, so a dropped connection
    /// never looks like a clean end.
    private func makeTypedStream<Output>(
        id: UInt64,
        raw: AsyncStream<RemoteResponse>,
        handle: @escaping (RemoteResponse,
                           (Output) -> Void,
                           (Error?) -> Void) -> Void
    ) -> AsyncThrowingStream<Output, Error> {
        AsyncThrowingStream { continuation in
            var sawTerminal = false
            let task = Task { [weak self] in
                for await response in raw {
                    if response.isTerminal { sawTerminal = true }
                    if case .lspSpawned = response {
                        await self?.resumeSpawnWaiter(id: id, success: true)
                    }
                    handle(response, { continuation.yield($0) }, { error in
                        if let error {
                            continuation.finish(throwing: error)
                        } else {
                            continuation.finish()
                        }
                    })
                    if response.isTerminal {
                        // Terminal errors/exits already finished the
                        // typed stream via `handle`; a spawn failure
                        // before `spawned` must also unblock spawnLsp.
                        if case .error(_, let code, let message) = response {
                            await self?.resumeSpawnWaiter(
                                id: id, success: false,
                                error: RemoteClientError.daemon(code: code, message: message))
                        } else if case .exit = response {
                            await self?.resumeSpawnWaiter(
                                id: id, success: false,
                                error: RemoteClientError.closed("language server exited during spawn"))
                        }
                        break
                    }
                }
                if !sawTerminal {
                    continuation.finish(throwing: RemoteClientError.closed(nil))
                    await self?.resumeSpawnWaiter(
                        id: id, success: false,
                        error: RemoteClientError.closed(nil))
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task { [weak self] in await self?.cancelStream(id: id) }
            }
        }
    }

    private func resumeSpawnWaiter(id: UInt64, success: Bool, error: Error? = nil) {
        guard let waiter = spawnWaiters.removeValue(forKey: id) else { return }
        if success {
            waiter.resume()
        } else {
            waiter.resume(throwing: error ?? RemoteClientError.closed(nil))
        }
    }
}
