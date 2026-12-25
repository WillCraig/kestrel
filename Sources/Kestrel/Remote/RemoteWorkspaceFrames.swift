import Foundation
import KestrelRemoteProto

/// Remote-workspace frame state machine.
///
/// The workspace is a pure frame state machine — it performs no I/O. The
/// builders (`hello`, `fsRead`, `lspSpawn`, …) allocate a request id and hand
/// back the daemon frame bytes (4-byte big-endian length + JSON, encoded by
/// `KestrelRemoteProto`); `feed(frame:)` consumes one daemon response frame
/// and queues the typed events it carries (fs results, watch/search chunks,
/// LSP pipe data, terminal exit/error). Request-id routing, pending-state
/// cleanup and capability parsing all live here over the shared
/// `KestrelRemoteProto` wire types.
///
/// Not thread-safe: drive one workspace from one thread/queue.
/// `RemoteDaemonClient` serialises calls on its actor.
final class RemoteWorkspaceFrames {
    private enum PendingKind {
        case unary, watch, search, lsp, pty, dap
    }

    private var nextID: UInt64 = 1
    private var pending: [UInt64: PendingKind] = [:]
    private var queuedEvents: [RemoteWorkspaceEvent] = []
    private var lastError = ""

    init() {}

    var isValid: Bool { true }

    // MARK: - Status codes

    /// Success status code.
    static let statusOk: UInt32 = 0
    /// No-event status code (poll queue drained).
    static let statusNoEvent: UInt32 = 7

    private static let maxPendingRequests = 1024

    private func failure(_ message: String) -> RemoteWorkspaceError {
        lastError = message
        return .core(statusRaw: 1, message: message)
    }

    private func allocID() -> UInt64 {
        let id = nextID
        nextID = nextID &+ 1
        if nextID == 0 { nextID = 1 }
        return id
    }

    private func encode(_ request: Request) throws -> Data {
        do {
            return Data(try tryEncode(request))
        } catch {
            throw failure(String(describing: error))
        }
    }

    private func build(
        _ request: Request,
        kind: PendingKind = .unary,
        allowWhenFull: Bool = false
    ) throws -> (frame: Data, id: UInt64) {
        if !allowWhenFull, pending.count >= Self.maxPendingRequests {
            throw failure(
                "too many pending remote requests (\(Self.maxPendingRequests)); "
                + "feed terminal frames or cancel outstanding requests first")
        }
        let frame = try encode(request)
        pending[request.id] = kind
        lastError = ""
        return (frame, request.id)
    }

    /// Best-effort last error (empty after a successful call or when no
    /// error has occurred). Never throws.
    func lastErrorMessage() -> String { lastError }

    // MARK: - Frame builders

    private func parseCapabilities(_ text: String) throws -> Capabilities {
        let data = Data(text.utf8)
        let value: Any
        do {
            value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw failure("invalid capabilities json: \(error.localizedDescription)")
        }
        guard let object = value as? [String: Any] else {
            throw failure("capabilities must be a JSON object")
        }
        func flag(_ key: String) -> Bool {
            (object[key] as? Bool) ?? false
        }
        return Capabilities(
            exec: flag("exec"),
            pty: flag("pty"),
            lsp: flag("lsp"),
            fsRead: flag("fs_read"),
            fsWrite: flag("fs_write"),
            fsWatch: flag("fs_watch"),
            search: flag("search"),
            fsMutate: flag("fs_mutate"),
            dap: flag("dap"))
    }

    /// Builds the session-opening `Hello` frame.
    func hello(
        version: String,
        capabilitiesJSON: String?,
        authToken: String? = nil
    ) throws -> (frame: Data, id: UInt64) {
        let caps: Capabilities
        if let capabilitiesJSON {
            caps = try parseCapabilities(capabilitiesJSON)
        } else {
            caps = Capabilities(
                exec: true, pty: true, lsp: true, fsRead: true,
                fsWrite: true, fsWatch: true, search: true, fsMutate: true,
                dap: true)
        }
        let token = authToken.flatMap { $0.isEmpty ? nil : $0 }
        let id = allocID()
        return try build(Request.hello(
            id: id, protocol: 2, version: version,
            capabilities: caps, authToken: token))
    }

    /// Builds an `FsRead` frame. `offset < 0` reads from the start;
    /// `maxBytes < 0` reads to the end.
    func fsRead(
        path: String, offset: Int64, maxBytes: Int64
    ) throws -> (frame: Data, id: UInt64) {
        guard offset >= -1, maxBytes >= -1 else {
            throw failure("offset/max_bytes must be -1 (none) or >= 0")
        }
        let id = allocID()
        return try build(Request.fsRead(
            id: id, path: path,
            offset: offset >= 0 ? UInt64(offset) : nil,
            maxBytes: maxBytes >= 0 ? UInt64(maxBytes) : nil))
    }

    /// Builds an `FsWrite` frame replacing `path`'s contents with `data`.
    func fsWrite(
        path: String, data: String, atomic: Bool
    ) throws -> (frame: Data, id: UInt64) {
        let id = allocID()
        return try build(Request.fsWrite(
            id: id, path: path, data: data, atomic: atomic))
    }

    /// Builds an `FsList` frame for directory `path`.
    func fsList(
        path: String, includeHidden: Bool
    ) throws -> (frame: Data, id: UInt64) {
        let id = allocID()
        return try build(Request.fsList(
            id: id, path: path, includeHidden: includeHidden))
    }

    /// Builds an `FsStat` frame for `path` (symlinks not followed).
    func fsStat(path: String) throws -> (frame: Data, id: UInt64) {
        let id = allocID()
        return try build(Request.fsStat(id: id, path: path))
    }

    /// Builds an `FsWatch` subscription frame.
    func fsWatch(
        path: String, recursive: Bool
    ) throws -> (frame: Data, id: UInt64) {
        let id = allocID()
        return try build(
            Request.fsWatch(id: id, path: path, recursive: recursive),
            kind: .watch)
    }

    /// Builds a host-side `Search` frame.
    func search(
        root: String, pattern: String, regex: Bool, caseSensitive: Bool,
        glob: String?, maxResults: Int64
    ) throws -> (frame: Data, id: UInt64) {
        guard maxResults >= -1 else {
            throw failure("max_results must be -1 (unbounded) or >= 0")
        }
        let id = allocID()
        return try build(
            Request.search(
                id: id, root: root, pattern: pattern, regex: regex,
                caseSensitive: caseSensitive, glob: glob,
                maxResults: maxResults >= 0 ? UInt64(maxResults) : nil),
            kind: .search)
    }

    /// Builds a `Cancel` frame targeting `targetID`.
    func cancel(targetID: UInt64) throws -> (frame: Data, id: UInt64) {
        let id = allocID()
        return try build(
            Request.cancel(id: id, target: targetID), allowWhenFull: true)
    }

    /// Builds an `LspSpawn` frame.
    func lspSpawn(
        program: String, args: [String], cwd: String?, env: [String: String]?
    ) throws -> (frame: Data, id: UInt64) {
        guard !program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw failure("program is empty")
        }
        let entries: [EnvEntry] = (env ?? [:]).keys.sorted().map { key in
            EnvEntry(key: key, value: env?[key] ?? "")
        }
        let id = allocID()
        return try build(
            Request.lspSpawn(
                id: id, program: program, args: args, cwd: cwd, env: entries),
            kind: .lsp)
    }

    /// Builds an `LspData` frame writing `data` to the server session's stdin.
    func lspData(sessionID: UInt64, data: String) throws -> Data {
        guard pending[sessionID] == .lsp else {
            throw failure("no pending LSP session \(sessionID)")
        }
        let frame = try encode(Request.lspData(id: sessionID, data: data))
        lastError = ""
        return frame
    }

    /// Builds an `LspClose` frame ending the session.
    func lspClose(sessionID: UInt64) throws -> Data {
        guard pending[sessionID] == .lsp else {
            throw failure("no pending LSP session \(sessionID)")
        }
        let frame = try encode(Request.lspClose(id: sessionID))
        lastError = ""
        return frame
    }

    /// Builds a `PtyOpen` frame opening an interactive shell session on
    /// the host (issue #192). The allocated id is also the session id
    /// that `ptyInput`/`ptyResize`/`ptyClose` target, and its event
    /// stream continues until the daemon's terminal `exit`/`error`.
    func ptyOpen(
        command: String?,
        args: [String],
        cwd: String?,
        env: [String: String]?,
        cols: UInt16,
        rows: UInt16
    ) throws -> (frame: Data, id: UInt64) {
        guard cols > 0, rows > 0 else {
            throw failure("terminal size must be at least 1x1")
        }
        let entries: [EnvEntry] = (env ?? [:]).keys.sorted().map { key in
            EnvEntry(key: key, value: env?[key] ?? "")
        }
        let id = allocID()
        return try build(
            Request.ptyOpen(
                id: id, command: command, args: args, cwd: cwd, env: entries,
                cols: cols, rows: rows),
            kind: .pty)
    }

    /// Builds a `PtyInput` frame writing `data` to the session's shell.
    func ptyInput(sessionID: UInt64, data: String) throws -> Data {
        guard pending[sessionID] == .pty else {
            throw failure("no pending PTY session \(sessionID)")
        }
        let frame = try encode(Request.ptyInput(id: sessionID, data: data))
        lastError = ""
        return frame
    }

    /// Builds a `PtyResize` frame updating the host PTY window size.
    func ptyResize(sessionID: UInt64, cols: UInt16, rows: UInt16) throws -> Data {
        guard pending[sessionID] == .pty else {
            throw failure("no pending PTY session \(sessionID)")
        }
        guard cols > 0, rows > 0 else {
            throw failure("terminal size must be at least 1x1")
        }
        let frame = try encode(Request.ptyResize(id: sessionID, cols: cols, rows: rows))
        lastError = ""
        return frame
    }

    /// Builds a `PtyClose` frame asking the session to terminate; the
    /// daemon answers with its terminal `exit`/`error` frame.
    func ptyClose(sessionID: UInt64) throws -> Data {
        guard pending[sessionID] == .pty else {
            throw failure("no pending PTY session \(sessionID)")
        }
        let frame = try encode(Request.ptyClose(id: sessionID))
        lastError = ""
        return frame
    }

    /// Builds a `DapSpawn` frame spawning a debug adapter (issue #194).
    func dapSpawn(
        program: String, args: [String], cwd: String?, env: [String: String]?
    ) throws -> (frame: Data, id: UInt64) {
        guard !program.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw failure("program is empty")
        }
        let entries: [EnvEntry] = (env ?? [:]).keys.sorted().map { key in
            EnvEntry(key: key, value: env?[key] ?? "")
        }
        let id = allocID()
        return try build(
            Request.dapSpawn(
                id: id, program: program, args: args, cwd: cwd, env: entries),
            kind: .dap)
    }

    /// Builds a `DapData` frame writing `data` to the adapter's stdin.
    func dapData(sessionID: UInt64, data: String) throws -> Data {
        guard pending[sessionID] == .dap else {
            throw failure("no pending DAP session \(sessionID)")
        }
        let frame = try encode(Request.dapData(id: sessionID, data: data))
        lastError = ""
        return frame
    }

    /// Builds a `DapClose` frame ending the debug adapter session.
    func dapClose(sessionID: UInt64) throws -> Data {
        guard pending[sessionID] == .dap else {
            throw failure("no pending DAP session \(sessionID)")
        }
        let frame = try encode(Request.dapClose(id: sessionID))
        lastError = ""
        return frame
    }

    // MARK: - Feeding daemon frames

    /// Feeds exactly one daemon frame (prefix included) and drains
    /// the events it queued. Frames for unknown ids are ignored.
    /// Malformed input throws (the workspace is untouched).
    func feed(frame: Data) throws -> [RemoteWorkspaceEvent] {
        guard !frame.isEmpty else {
            throw failure("frame bytes are empty")
        }
        var decoder = FrameDecoder<Response>()
        decoder.append(frame)
        let response: Response
        do {
            guard let decoded = try decoder.nextFrame() else {
                throw failure("incomplete frame")
            }
            response = decoded
        } catch let error as RemoteWorkspaceError {
            throw error
        } catch {
            throw failure("\(error)")
        }
        guard decoder.bufferedByteCount == 0 else {
            throw failure("frame has trailing bytes; pass exactly one frame")
        }

        let id = response.id
        guard pending[id] != nil else {
            lastError = ""
            return []
        }
        let event = map(response)
        queuedEvents.append(event)
        if response.isTerminal {
            pending.removeValue(forKey: id)
        }
        lastError = ""
        var events: [RemoteWorkspaceEvent] = []
        while let next = try nextEvent() {
            events.append(next)
        }
        return events
    }

    /// Pops the oldest queued event, or `nil` when drained.
    func nextEvent() throws -> RemoteWorkspaceEvent? {
        guard !queuedEvents.isEmpty else { return nil }
        return queuedEvents.removeFirst()
    }

    /// Pending-request snapshot (counts and id lists by kind).
    func status() throws -> RemoteWorkspaceStatus {
        func ids(_ kind: PendingKind) -> [UInt64] {
            pending.filter { $0.value == kind }.map(\.key).sorted()
        }
        return RemoteWorkspaceStatus(
            pendingCount: pending.count,
            nextID: nextID,
            watchIDs: ids(.watch),
            searchIDs: ids(.search),
            lspIDs: ids(.lsp),
            ptyIDs: ids(.pty),
            dapIDs: ids(.dap),
            queuedEvents: queuedEvents.count)
    }

    // MARK: - Event mapping

    private func map(_ response: Response) -> RemoteWorkspaceEvent {
        switch response {
        case .pong(let id, let `protocol`, let version, let capabilities):
            return .pong(
                id: id, protocolVersion: `protocol`, version: version,
                capabilities: RemoteCapabilities(
                    exec: capabilities.exec, pty: capabilities.pty,
                    lsp: capabilities.lsp, fsRead: capabilities.fsRead,
                    fsWrite: capabilities.fsWrite, fsWatch: capabilities.fsWatch,
                    search: capabilities.search, fsMutate: capabilities.fsMutate,
                    dap: capabilities.dap))
        case .ack(let id):
            return .ack(id: id)
        case .output(let id, let stream, let data):
            return .output(
                id: id, stream: stream == .stderr ? .stderr : .stdout, data: data)
        case .exit(let id, let code):
            return .exit(id: id, code: code)
        case .error(let id, let code, let message):
            return .error(
                id: id, code: RemoteErrorCode(wireValue: code.rawValue), message: message)
        case .ptyOpened(let id):
            return .ptyOpened(id: id)
        case .ptyOutput(let id, let data):
            return .ptyOutput(id: id, data: data)
        case .lspSpawned(let id):
            return .lspSpawned(id: id)
        case .lspData(let id, let data):
            return .lspData(id: id, data: data)
        case .dapSpawned(let id):
            return .dapSpawned(id: id)
        case .dapData(let id, let data):
            return .dapData(id: id, data: data)
        case .dapStderr(let id, let data):
            return .dapStderr(id: id, data: data)
        case .fsReadResult(let id, let path, let data, let eof):
            return .fsRead(id: id, path: path, data: data, eof: eof)
        case .fsListResult(let id, let path, let entries):
            return .fsList(id: id, path: path, entries: entries.map { entry in
                RemoteFsEntry(
                    name: entry.name, path: entry.path,
                    kind: RemoteFsKind(wireValue: entry.kind.rawValue),
                    size: entry.size,
                    modifiedUnixSecs: entry.modifiedUnixSecs)
            })
        case .fsStatResult(let id, let stat):
            return .fsStat(id: id, stat: RemoteFsStat(
                path: stat.path,
                kind: RemoteFsKind(wireValue: stat.kind.rawValue),
                size: stat.size,
                modifiedUnixSecs: stat.modifiedUnixSecs,
                readonly: stat.readonly))
        case .fsWatchEvent(let id, let event):
            return .fsWatch(id: id, event: Self.watchEvent(event))
        case .searchResult(let id, let hit):
            return .searchHit(id: id, hit: RemoteSearchHit(
                path: hit.path, line: hit.line, column: hit.column, text: hit.text))
        }
    }

    private static func watchEvent(_ event: KestrelRemoteProto.WatchEvent) -> RemoteWatchEvent {
        switch event {
        case .created(let path): return .created(path: path)
        case .modified(let path): return .modified(path: path)
        case .removed(let path): return .removed(path: path)
        case .renamed(let from, let to): return .renamed(from: from, to: to)
        }
    }
}

/// Failures from `RemoteWorkspaceFrames` calls. `message` is the
/// workspace's sticky last error (for example "unknown lsp session id"),
/// suitable for showing verbatim.
enum RemoteWorkspaceError: Error, Equatable {
    case nullHandle
    case core(statusRaw: UInt32, message: String)
}

extension RemoteWorkspaceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .nullHandle:
            return "The core remote workspace could not be created."
        case .core(_, let message):
            return message.isEmpty ? "The core remote workspace reported an error." : message
        }
    }
}

/// One typed event from the remote workspace frame state machine.
enum RemoteWorkspaceEvent: Equatable {
    case pong(id: UInt64, protocolVersion: UInt32, version: String, capabilities: RemoteCapabilities)
    case ack(id: UInt64)
    case fsRead(id: UInt64, path: String, data: String, eof: Bool)
    case fsList(id: UInt64, path: String, entries: [RemoteFsEntry])
    case fsStat(id: UInt64, stat: RemoteFsStat)
    case fsWatch(id: UInt64, event: RemoteWatchEvent)
    case searchHit(id: UInt64, hit: RemoteSearchHit)
    case lspSpawned(id: UInt64)
    case lspData(id: UInt64, data: String)
    case dapSpawned(id: UInt64)
    case dapData(id: UInt64, data: String)
    case dapStderr(id: UInt64, data: String)
    case exit(id: UInt64, code: Int32)
    case error(id: UInt64, code: RemoteErrorCode, message: String)
    /// Pass-throughs for ids another surface tracks (exec/pty on a
    /// shared connection); the workspace client ignores them.
    case output(id: UInt64, stream: TaskOutputStream, data: String)
    case ptyOpened(id: UInt64)
    case ptyOutput(id: UInt64, data: String)

    var id: UInt64 {
        switch self {
        case .pong(let id, _, _, _), .ack(let id), .fsRead(let id, _, _, _),
             .fsList(let id, _, _), .fsStat(let id, _), .fsWatch(let id, _),
             .searchHit(let id, _), .lspSpawned(let id), .lspData(let id, _),
             .dapSpawned(let id), .dapData(let id, _), .dapStderr(let id, _),
             .exit(let id, _), .error(let id, _, _), .output(let id, _, _),
             .ptyOpened(let id), .ptyOutput(let id, _):
            return id
        }
    }

    /// Whether this event ends its request id (mirrors the proto
    /// `Response::is_terminal` routing).
    var isTerminal: Bool {
        switch self {
        case .exit, .error, .pong, .ack, .fsRead, .fsList, .fsStat:
            return true
        case .lspSpawned, .lspData, .dapSpawned, .dapData, .dapStderr, .fsWatch, .searchHit,
             .output, .ptyOpened, .ptyOutput:
            return false
        }
    }
}

/// Pending-request snapshot for `status()`.
struct RemoteWorkspaceStatus: Equatable {
    var pendingCount: Int
    var nextID: UInt64
    var watchIDs: [UInt64]
    var searchIDs: [UInt64]
    var lspIDs: [UInt64]
    var ptyIDs: [UInt64]
    var dapIDs: [UInt64]
    var queuedEvents: Int
}
