import Foundation

/// Errors surfaced by ``RemoteDaemonClient`` to the workspace UI.
enum RemoteClientError: Error, Equatable, LocalizedError {
    case notConnected
    case alreadyConnected
    case capabilityNotNegotiated(RemoteCapability)
    case daemon(code: RemoteErrorCode, message: String)
    /// The daemon refused the session's token during the handshake
    /// (`Forbidden` + an authentication message): no token was
    /// presented, or it did not match the daemon's
    /// `KESTREL_REMOTE_TOKEN`. Kept distinct from a generic daemon
    /// error so connection failures can say exactly what is wrong.
    case authenticationFailed(String)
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
        case .authenticationFailed:
            return "Authentication failed: the daemon token was missing or incorrect. Set the same shared-secret token on this host (KESTREL_REMOTE_TOKEN, with --require-token) and in this host's settings in Remote Hosts."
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

/// Events from a spawned remote debug adapter session (issue #194).
enum RemoteDapEvent: Equatable {
    case spawned
    case data(String)
    case stderr(String)
    case exited(code: Int32)
}

/// Events from an interactive remote PTY session (issue #192). The
/// session is opened by ``openPty`` (which awaits the daemon's
/// `pty_opened` acknowledgement); the stream then yields output chunks
/// until the terminal `exited` event.
enum RemotePtyEvent: Equatable {
    case output(String)
    case exited(code: Int32)
}

/// One inbound event from a `RemoteFrameChannel`, queued in arrival
/// order onto a single serial drain.
enum RemoteChannelEvent: Sendable {
    case data(Data)
    case closed(String?)
}

/// Delivers channel callbacks to an async consumer strictly in arrival
/// order. `RemoteFrameChannel` callbacks may arrive on any thread and
/// must return quickly, while the daemon client is an actor: spawning
/// one unstructured `Task` per callback lets a later `exit` frame run
/// before an earlier `search_result`, finishing the stream early.
/// Events are buffered under a lock and drained by one sequential task
/// per burst (`scheduler` is injectable for deterministic ordering
/// tests).
final class RemoteChannelEventPump: @unchecked Sendable {
    typealias Scheduler = @Sendable (@escaping @Sendable () async -> Void) -> Void
    static let defaultScheduler: Scheduler = { operation in
        Task { await operation() }
    }

    private let lock = NSLock()
    private var pending: [RemoteChannelEvent] = []
    private var isDraining = false
    private var isFinished = false
    private let scheduler: Scheduler
    private let handler: @Sendable (RemoteChannelEvent) async -> Void

    init(
        scheduler: @escaping Scheduler = RemoteChannelEventPump.defaultScheduler,
        handler: @escaping @Sendable (RemoteChannelEvent) async -> Void
    ) {
        self.scheduler = scheduler
        self.handler = handler
    }

    /// Queue one event; starts the single drain task if idle.
    func enqueue(_ event: RemoteChannelEvent) {
        var shouldStart = false
        lock.lock()
        if !isFinished {
            pending.append(event)
            if !isDraining {
                isDraining = true
                shouldStart = true
            }
        }
        lock.unlock()
        if shouldStart {
            scheduler { [weak self] in
                await self?.drain()
            }
        }
    }

    /// Stop accepting events and drop anything still queued (session
    /// torn down). An event already being handled finishes normally.
    func finish() {
        lock.lock()
        isFinished = true
        pending.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private func nextEvent() -> RemoteChannelEvent? {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinished, !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }

    private func drain() async {
        while let event = nextEvent() {
            await handler(event)
        }
        var shouldRestart = false
        lock.lock()
        if isFinished || pending.isEmpty {
            isDraining = false
        } else {
            shouldRestart = true
        }
        lock.unlock()
        if shouldRestart {
            scheduler { [weak self] in
                await self?.drain()
            }
        }
    }
}

/// Client for one `kestrel-remote` daemon session.
///
/// The wire protocol itself lives in kestrel-core: this actor
/// drives the core remote workspace (`RemoteWorkspaceFrames`, the
/// `kestrel_remote_workspace_*` C ABI) — the core builds every
/// request frame, routes daemon responses by id, and streams
/// typed events back — while this type owns the session around it:
/// the `RemoteFrameChannel` byte seam (#34), capability gating
/// against the negotiated handshake, unary waiters, and the typed
/// async streams the workspace/LSP layers consume. All mutable
/// state is actor-isolated, which also serialises every call into
/// the (not thread-safe) core handle.
actor RemoteDaemonClient {
    /// Port a directly reachable daemon endpoint listens on by default.
    /// Interim carrier only: today that endpoint is a host-side socat
    /// forwarder (see the loopback-by-default guidance in Remote Hosts /
    /// the README — never bind it on all interfaces without
    /// `--require-token`); SSH-carried sessions ignore it.
    static let defaultPort = 7899

    private var channel: RemoteFrameChannel?
    private var workspace: RemoteWorkspaceFrames?
    private var splitter = FrameSplitter()
    private var waiters: [UInt64: CheckedContinuation<RemoteWorkspaceEvent, Error>] = [:]
    private var streams: [UInt64: AsyncStream<RemoteWorkspaceEvent>.Continuation] = [:]
    private var spawnWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    /// Waiters for the non-terminal `dap_spawned` acknowledgement.
    private var dapSpawnWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    /// Waiters for the non-terminal `pty_opened` acknowledgement (the
    /// PTY stream itself keeps running after that).
    private var ptyOpenWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private var sessionClosed = true
    private var sessionCounter: UInt64 = 0
    private var activeSession: UInt64 = 0
    private var channelPump: RemoteChannelEventPump?
    private let frameScheduler: RemoteChannelEventPump.Scheduler

    init(
        frameScheduler: @escaping RemoteChannelEventPump.Scheduler
            = RemoteChannelEventPump.defaultScheduler
    ) {
        self.frameScheduler = frameScheduler
    }

    /// Capabilities the daemon enabled for this session (post-intersection).
    private(set) var negotiatedCapabilities: RemoteCapabilities?
    /// Daemon implementation version from the handshake `pong`.
    private(set) var daemonVersion: String?
    /// Negotiated protocol major from the handshake.
    private(set) var negotiatedProtocolVersion: UInt32?

    var isConnected: Bool { channel != nil && workspace != nil && !sessionClosed }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    // MARK: - Session lifecycle

    /// Connects the channel and runs the `Hello`/`Pong` handshake
    /// through the core workspace. Throws without leaving
    /// half-open state behind on any failure.
    func connect(channel: RemoteFrameChannel,
                 capabilities: RemoteCapabilities = .workspace,
                 authToken: String? = nil) async throws {
        guard !isConnected else { throw RemoteClientError.alreadyConnected }
        let workspace = RemoteWorkspaceFrames()
        guard workspace.isValid else {
            throw RemoteClientError.transport("The core remote workspace could not be created.")
        }
        self.channel = channel
        self.workspace = workspace
        sessionClosed = false
        sessionCounter &+= 1
        let sessionID = sessionCounter
        activeSession = sessionID
        splitter.reset()
        let pump = RemoteChannelEventPump(scheduler: frameScheduler) { [weak self] event in
            await self?.handleChannelEvent(event, sessionID: sessionID)
        }
        channelPump = pump
        channel.onData = { data in pump.enqueue(.data(data)) }
        channel.onClose = { reason in pump.enqueue(.closed(reason)) }
        do {
            let hello = try build {
                try workspace.hello(
                    version: Self.appVersion,
                    capabilitiesJSON: Self.capabilitiesJSON(capabilities),
                    authToken: authToken)
            }
            let event = try await callUnary(id: hello.id) { [channel] in
                channel.sendFrame(hello.frame)
            }
            guard case .pong(_, let protocolVersion, let version, let negotiated) = event else {
                throw RemoteClientError.unexpectedResponse("handshake")
            }
            negotiatedProtocolVersion = protocolVersion
            daemonVersion = version
            negotiatedCapabilities = negotiated
        } catch {
            // A token refusal at the handshake is its own failure
            // kind, distinct from every other daemon error: the
            // session was closed before any capability was granted.
            let error = Self.authenticationError(from: error) ?? error
            failAllSessions(with: error)
            tearDownConnection()
            throw error
        }
    }

    /// Ends the session: pending calls fail, streams finish, channel closes.
    func disconnect() {
        guard channel != nil else { return }
        sessionClosed = true
        failAllSessions(with: RemoteClientError.closed(nil))
        tearDownConnection()
    }

    private func tearDownConnection() {
        let closing = channel
        channel = nil
        workspace = nil
        channelPump?.finish()
        channelPump = nil
        closing?.close()
    }

    // MARK: - Unary operations

    func listDirectory(path: String) async throws -> [RemoteFsEntry] {
        try requireCapability(.fsRead)
        let built = try build { try requireWorkspace().fsList(path: path, includeHidden: true) }
        let event = try await sendAndWait(built)
        guard case .fsList(_, _, let entries) = event else {
            throw RemoteClientError.unexpectedResponse("fs_list_result")
        }
        return entries
    }

    func readFile(path: String, offset: UInt64? = nil, maxBytes: Int? = nil) async throws
        -> (path: String, data: String, eof: Bool) {
        try requireCapability(.fsRead)
        let built = try build {
            try requireWorkspace().fsRead(
                path: path,
                offset: offset.map { Int64(clamping: $0) } ?? -1,
                maxBytes: maxBytes.map { Int64($0) } ?? -1)
        }
        let event = try await sendAndWait(built)
        guard case .fsRead(_, let readPath, let data, let eof) = event else {
            throw RemoteClientError.unexpectedResponse("fs_read_result")
        }
        return (readPath, data, eof)
    }

    func writeFile(path: String, data: String, atomic: Bool = true) async throws {
        try requireCapability(.fsWrite)
        let built = try build {
            try requireWorkspace().fsWrite(path: path, data: data, atomic: atomic)
        }
        _ = try await sendAndWait(built)
    }

    func stat(path: String) async throws -> RemoteFsStat {
        try requireCapability(.fsRead)
        let built = try build { try requireWorkspace().fsStat(path: path) }
        let event = try await sendAndWait(built)
        guard case .fsStat(_, let stat) = event else {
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
        let built = try build { try requireWorkspace().fsWatch(path: path, recursive: recursive) }
        let raw = registerStream(id: built.id)
        sendFrame(built.frame)
        return makeTypedStream(id: built.id, raw: raw) { event, yield, finish in
            switch event {
            case .fsWatch(_, let watchEvent):
                yield(watchEvent)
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
        let built = try build {
            try requireWorkspace().search(
                root: root, pattern: pattern, regex: regex,
                caseSensitive: caseSensitive, glob: glob,
                maxResults: maxResults.map { Int64($0) } ?? -1)
        }
        let raw = registerStream(id: built.id)
        sendFrame(built.frame)
        return makeTypedStream(id: built.id, raw: raw) { event, yield, finish in
            switch event {
            case .searchHit(_, let hit):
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
        let built = try build {
            try requireWorkspace().lspSpawn(program: program, args: args, cwd: cwd, env: nil)
        }
        let raw = registerStream(id: built.id)
        let events: AsyncThrowingStream<RemoteLspEvent, Error> = makeTypedStream(id: built.id, raw: raw) { event, yield, finish in
            switch event {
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
                spawnWaiters[built.id] = continuation
                sendFrame(built.frame)
            }
        } catch {
            spawnWaiters.removeValue(forKey: built.id)
            if let continuation = streams.removeValue(forKey: built.id) { continuation.finish() }
            throw error
        }
        return (built.id, events)
    }

    /// Writes raw LSP bytes (a complete or partial stdio chunk) to a
    /// spawned server's stdin. No direct reply.
    func sendLspData(id: UInt64, data: String) async throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        let frame = try build { try requireWorkspace().lspData(sessionID: id, data: data) }
        sendFrame(frame)
    }

    /// Asks a language server session to terminate; its event stream
    /// ends with `exited` (or an error) from the daemon.
    func closeLsp(id: UInt64) async throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        let frame = try build { try requireWorkspace().lspClose(sessionID: id) }
        sendFrame(frame)
    }

    // MARK: - Debug Adapter Protocol (issue #194)

    /// Spawns a debug adapter on the host and returns its session id plus
    /// the typed event stream (`spawned`, then `data` chunks). Awaiting
    /// this call includes waiting for `dap_spawned`. A daemon without the
    /// negotiated `dap` capability fails with
    /// ``RemoteClientError/capabilityNotNegotiated(_:)``.
    func spawnDap(program: String, args: [String], cwd: String?, env: [String: String]? = nil)
        async throws -> (id: UInt64, events: AsyncThrowingStream<RemoteDapEvent, Error>) {
        try requireCapability(.dap)
        let built = try build {
            try requireWorkspace().dapSpawn(program: program, args: args, cwd: cwd, env: env)
        }
        let raw = registerStream(id: built.id)
        let events: AsyncThrowingStream<RemoteDapEvent, Error> = makeTypedStream(
            id: built.id, raw: raw
        ) { event, yield, finish in
            switch event {
            case .dapSpawned:
                yield(.spawned)
            case .dapData(_, let data):
                yield(.data(data))
            case .dapStderr(_, let data):
                yield(.stderr(data))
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
                dapSpawnWaiters[built.id] = continuation
                sendFrame(built.frame)
            }
        } catch {
            dapSpawnWaiters.removeValue(forKey: built.id)
            if let continuation = streams.removeValue(forKey: built.id) { continuation.finish() }
            throw error
        }
        return (built.id, events)
    }

    /// Writes raw DAP bytes to a spawned adapter's stdin. Ordering is
    /// preserved by the actor; no direct reply.
    func sendDapData(id: UInt64, data: String) async throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        let frame = try build { try requireWorkspace().dapData(sessionID: id, data: data) }
        sendFrame(frame)
    }

    /// Asks a debug adapter session to terminate; its event stream ends
    /// with `exited` (or an error) from the daemon.
    func closeDap(id: UInt64) async throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        let frame = try build { try requireWorkspace().dapClose(sessionID: id) }
        sendFrame(frame)
    }

    // MARK: - Interactive PTY (issue #192)

    /// Opens an interactive shell session on the host and returns its
    /// session id plus the output/exit event stream. Awaiting this call
    /// includes waiting for the daemon's `pty_opened` frame. A daemon
    /// that did not negotiate the `pty` capability (an older
    /// `kestrel-remote`) fails here with
    /// ``RemoteClientError/capabilityNotNegotiated(_:)`` before any
    /// request bytes are sent.
    func openPty(
        command: String? = nil,
        args: [String] = [],
        cwd: String? = nil,
        env: [String: String]? = nil,
        cols: UInt16,
        rows: UInt16
    ) async throws -> (id: UInt64, events: AsyncThrowingStream<RemotePtyEvent, Error>) {
        try requireCapability(.pty)
        let built = try build {
            try requireWorkspace().ptyOpen(
                command: command, args: args, cwd: cwd, env: env, cols: cols, rows: rows)
        }
        let raw = registerStream(id: built.id)
        let events: AsyncThrowingStream<RemotePtyEvent, Error> = makeTypedStream(
            id: built.id, raw: raw
        ) { event, yield, finish in
            switch event {
            case .ptyOutput(_, let data):
                yield(.output(data))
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
                ptyOpenWaiters[built.id] = continuation
                sendFrame(built.frame)
            }
        } catch {
            ptyOpenWaiters.removeValue(forKey: built.id)
            if let continuation = streams.removeValue(forKey: built.id) { continuation.finish() }
            throw error
        }
        return (built.id, events)
    }

    /// Writes input bytes (as text; control bytes are ordinary Unicode
    /// scalars) to a PTY session's shell. Ordering is preserved by the
    /// actor; no direct reply.
    func sendPtyInput(id: UInt64, data: String) async throws {
        try requireCapability(.pty)
        let frame = try build { try requireWorkspace().ptyInput(sessionID: id, data: data) }
        sendFrame(frame)
    }

    /// Propagates a terminal viewport size change to the host PTY
    /// (daemon applies `TIOCSWINSZ`). No direct reply.
    func resizePty(id: UInt64, cols: UInt16, rows: UInt16) async throws {
        try requireCapability(.pty)
        let frame = try build { try requireWorkspace().ptyResize(sessionID: id, cols: cols, rows: rows) }
        sendFrame(frame)
    }

    /// Asks a PTY session to terminate; its stream ends with the
    /// daemon's terminal `exited` (or error) event.
    func closePty(id: UInt64) async throws {
        try requireCapability(.pty)
        let frame = try build { try requireWorkspace().ptyClose(sessionID: id) }
        sendFrame(frame)
    }

    // MARK: - Capability gating

    private func requireCapability(_ capability: RemoteCapability) throws {
        guard isConnected else { throw RemoteClientError.notConnected }
        guard let negotiatedCapabilities, negotiatedCapabilities.isEnabled(capability) else {
            throw RemoteClientError.capabilityNotNegotiated(capability)
        }
    }

    private func requireWorkspace() throws -> RemoteWorkspaceFrames {
        guard isConnected, let workspace else { throw RemoteClientError.notConnected }
        return workspace
    }

    // MARK: - Request plumbing

    /// Runs a core frame builder, mapping core failures onto client
    /// errors (the core's message is the human-readable part).
    private func build<T>(_ make: () throws -> T) throws -> T {
        do {
            return try make()
        } catch let error as RemoteWorkspaceError {
            throw Self.clientError(from: error)
        } catch {
            throw RemoteClientError.transport(error.localizedDescription)
        }
    }

    /// Maps a handshake refusal to ``RemoteClientError/authenticationFailed``
    /// when the daemon said so (`Forbidden` + an authentication
    /// message — the `--require-token` gate's exact wording); any
    /// other error passes through unchanged (returns `nil`).
    private static func authenticationError(from error: Error) -> Error? {
        guard let clientError = error as? RemoteClientError,
              case .daemon(let code, let message) = clientError,
              code == .forbidden,
              message.range(of: "authentication", options: .caseInsensitive) != nil
        else { return nil }
        return RemoteClientError.authenticationFailed(message)
    }

    private static func clientError(from error: RemoteWorkspaceError) -> RemoteClientError {
        switch error {
        case .nullHandle:
            return .transport("The core remote workspace could not be created.")
        case .core(_, let message):
            return .protocolViolation(message)
        }
    }

    private func sendFrame(_ frame: Data) {
        channel?.sendFrame(frame)
    }

    /// Registers the waiter for `id`, sends the built frame, and
    /// awaits the terminal event. Registration precedes the send,
    /// and both happen before the first suspension point, so a
    /// fast reply can never race the waiter.
    private func callUnary(id: UInt64, send: @escaping () -> Void) async throws -> RemoteWorkspaceEvent {
        guard isConnected else { throw RemoteClientError.notConnected }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RemoteWorkspaceEvent, Error>) in
            waiters[id] = continuation
            send()
        }
    }

    private func sendAndWait(_ built: (frame: Data, id: UInt64)) async throws -> RemoteWorkspaceEvent {
        let channel = self.channel
        return try await callUnary(id: built.id) { [channel] in
            channel?.sendFrame(built.frame)
        }
    }

    private static func capabilitiesJSON(_ capabilities: RemoteCapabilities) -> String {
        guard let data = try? JSONEncoder().encode(capabilities),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    // MARK: - Incoming routing

    /// Single serial entry point for channel events: data frames and
    /// close arrive in the order the channel emitted them and are
    /// handled one at a time, never reordered by unstructured tasks.
    private func handleChannelEvent(_ event: RemoteChannelEvent, sessionID: UInt64) async {
        guard !sessionClosed, sessionID == activeSession else { return }
        switch event {
        case .data(let data):
            handleIncoming(data)
        case .closed(let reason):
            handleClose(reason)
        }
    }

    private func handleIncoming(_ data: Data) {
        guard let workspace else { return }
        let frames: [Data]
        do {
            frames = try splitter.push(data)
        } catch {
            failSession(with: RemoteClientError.protocolViolation(
                "the host sent data that isn't a Kestrel frame stream"))
            return
        }
        for frame in frames {
            let events: [RemoteWorkspaceEvent]
            do {
                events = try workspace.feed(frame: frame)
            } catch let error as RemoteWorkspaceError {
                failSession(with: Self.clientError(from: error))
                return
            } catch {
                failSession(with: RemoteClientError.transport(error.localizedDescription))
                return
            }
            for event in events {
                route(event)
            }
        }
    }

    private func route(_ event: RemoteWorkspaceEvent) {
        let id = event.id
        if event.isTerminal, let waiter = waiters.removeValue(forKey: id) {
            switch event {
            case .error(_, let code, let message):
                waiter.resume(throwing: RemoteClientError.daemon(code: code, message: message))
            default:
                waiter.resume(returning: event)
            }
            return
        }
        if let continuation = streams[id] {
            continuation.yield(event)
            if event.isTerminal {
                continuation.finish()
                streams.removeValue(forKey: id)
            }
            return
        }
        // Spawn handshakes also surface as stream events (handled by
        // the LSP pump); late or unmatched frames (cancel acks,
        // foreign ids the core ignored) are dropped by design.
    }

    private func handleClose(_ reason: String?) {
        guard !sessionClosed else { return }
        sessionClosed = true
        failAllSessions(with: RemoteClientError.closed(reason))
        channel = nil
        workspace = nil
        channelPump?.finish()
        channelPump = nil
    }

    /// Protocol failures poison the session: fail every pending
    /// operation loudly instead of desyncing silently.
    private func failSession(with error: Error) {
        sessionClosed = true
        failAllSessions(with: error)
        tearDownConnection()
    }

    private func failAllSessions(with error: Error) {
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters.values { waiter.resume(throwing: error) }
        let pendingSpawns = spawnWaiters
        spawnWaiters.removeAll()
        for waiter in pendingSpawns.values { waiter.resume(throwing: error) }
        let pendingPtyOpens = ptyOpenWaiters
        ptyOpenWaiters.removeAll()
        for waiter in pendingPtyOpens.values { waiter.resume(throwing: error) }
        let pendingDapSpawns = dapSpawnWaiters
        dapSpawnWaiters.removeAll()
        for waiter in pendingDapSpawns.values { waiter.resume(throwing: error) }
        let pendingStreams = streams
        streams.removeAll()
        for continuation in pendingStreams.values { continuation.finish() }
    }

    // MARK: - Stream registration and typed forwarding

    private func registerStream(id: UInt64) -> AsyncStream<RemoteWorkspaceEvent> {
        final class Box { var continuation: AsyncStream<RemoteWorkspaceEvent>.Continuation? }
        let box = Box()
        let raw = AsyncStream<RemoteWorkspaceEvent> { continuation in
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
        guard isConnected, let workspace else { return }
        if let built = try? workspace.cancel(targetID: id) {
            sendFrame(built.frame)
        }
    }

    /// Bridges a raw event stream into a typed throwing stream. The
    /// `handle` closure yields values or finishes (throwing on daemon
    /// errors); if the raw stream ends without a terminal event the
    /// typed stream finishes throwing `closed`, so a dropped connection
    /// never looks like a clean end.
    private func makeTypedStream<Output>(
        id: UInt64,
        raw: AsyncStream<RemoteWorkspaceEvent>,
        handle: @escaping (RemoteWorkspaceEvent,
                           (Output) -> Void,
                           (Error?) -> Void) -> Void
    ) -> AsyncThrowingStream<Output, Error> {
        AsyncThrowingStream { continuation in
            var sawTerminal = false
            let task = Task { [weak self] in
                for await event in raw {
                    if event.isTerminal { sawTerminal = true }
                    if case .lspSpawned = event {
                        await self?.resumeSpawnWaiter(id: id, success: true)
                    }
                    if case .ptyOpened = event {
                        await self?.resumePtyOpenWaiter(id: id, success: true)
                    }
                    if case .dapSpawned = event {
                        await self?.resumeDapSpawnWaiter(id: id, success: true)
                    }
                    handle(event, { continuation.yield($0) }, { error in
                        if let error {
                            continuation.finish(throwing: error)
                        } else {
                            continuation.finish()
                        }
                    })
                    if event.isTerminal {
                        // Terminal errors/exits already finished the
                        // typed stream via `handle`; a spawn failure
                        // before `spawned`/`pty_opened` must also
                        // unblock spawnLsp/openPty.
                        if case .error(_, let code, let message) = event {
                            let error = RemoteClientError.daemon(code: code, message: message)
                            await self?.resumeSpawnWaiter(id: id, success: false, error: error)
                            await self?.resumePtyOpenWaiter(id: id, success: false, error: error)
                            await self?.resumeDapSpawnWaiter(id: id, success: false, error: error)
                        } else if case .exit = event {
                            await self?.resumeSpawnWaiter(
                                id: id, success: false,
                                error: RemoteClientError.closed("language server exited during spawn"))
                            await self?.resumePtyOpenWaiter(
                                id: id, success: false,
                                error: RemoteClientError.closed("terminal exited during open"))
                            await self?.resumeDapSpawnWaiter(
                                id: id, success: false,
                                error: RemoteClientError.closed("debug adapter exited during spawn"))
                        }
                        break
                    }
                }
                if !sawTerminal {
                    let closed = RemoteClientError.closed(nil)
                    continuation.finish(throwing: closed)
                    await self?.resumeSpawnWaiter(id: id, success: false, error: closed)
                    await self?.resumePtyOpenWaiter(id: id, success: false, error: closed)
                    await self?.resumeDapSpawnWaiter(id: id, success: false, error: closed)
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

    private func resumeDapSpawnWaiter(id: UInt64, success: Bool, error: Error? = nil) {
        guard let waiter = dapSpawnWaiters.removeValue(forKey: id) else { return }
        if success {
            waiter.resume()
        } else {
            waiter.resume(throwing: error ?? RemoteClientError.closed(nil))
        }
    }

    private func resumePtyOpenWaiter(id: UInt64, success: Bool, error: Error? = nil) {
        guard let waiter = ptyOpenWaiters.removeValue(forKey: id) else { return }
        if success {
            waiter.resume()
        } else {
            waiter.resume(throwing: error ?? RemoteClientError.closed(nil))
        }
    }
}
