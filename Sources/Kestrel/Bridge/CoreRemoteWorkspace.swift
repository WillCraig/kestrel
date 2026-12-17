import Foundation
import KestrelCore

/// Swift bridge to the remote-workspace C ABI in kestrel-core
/// (`kestrel_remote_workspace_*`, `crates/capi/src/remote.rs`,
/// core #202).
///
/// Like `CoreTaskRunner`, the core workspace is a pure frame state
/// machine — it performs no I/O. The builders (`hello`, `fsRead`,
/// `lspSpawn`, …) allocate a request id and hand back the daemon
/// frame bytes (4-byte big-endian length + JSON, the
/// `kestrel-remote-proto` wire format) for the shell to send over a
/// `RemoteFrameChannel`; `feed(frame:)` consumes one daemon
/// response frame and returns the typed events it queued (fs
/// results, watch/search chunks, LSP pipe data, terminal
/// exit/error). Request-id routing, pending-state cleanup and
/// capability parsing all happen in the core; this type owns only
/// handle lifetime, `KestrelString` byte copies and JSON mapping.
///
/// Not thread-safe (like every core handle): drive one workspace
/// from one thread/queue. `RemoteDaemonClient` serialises calls on
/// its actor.
///
/// Every `KestrelString` out-parameter is copied into Swift-owned
/// storage and released exactly once with `kestrel_string_free`
/// (freeing a zeroed out is a core-supported no-op).
final class CoreRemoteWorkspace {
    private var handle: OpaquePointer?

    init() {
        handle = kestrel_remote_workspace_new()
    }

    deinit {
        if let handle {
            _ = kestrel_remote_workspace_close(handle)
        }
    }

    var isValid: Bool { handle != nil }

    // MARK: - Status codes

    /// `KestrelStatus::Ok` as a raw value.
    static let statusOk: UInt32 = 0
    /// `KestrelStatus::NoEvent` as a raw value (poll queue drained).
    static let statusNoEvent: UInt32 = 7

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw CoreRemoteWorkspaceError.nullHandle }
        return handle
    }

    private func check(_ status: KestrelStatus) throws {
        if status.rawValue == Self.statusOk { return }
        throw CoreRemoteWorkspaceError.core(
            statusRaw: status.rawValue, message: lastErrorMessage())
    }

    /// Best-effort last core error for this handle (empty when the
    /// handle is gone or the getter itself fails). Never throws.
    func lastErrorMessage() -> String {
        guard let handle else { return "" }
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_remote_workspace_last_error(handle, &out)
        guard status.rawValue == Self.statusOk else { return "" }
        return CoreTaskRunner.takeString(&out)
    }

    // MARK: - Frame builders

    /// Builds the session-opening `Hello` frame. `capabilitiesJSON`
    /// is a capabilities object (`exec`, `pty`, `lsp`, `fs_read`,
    /// `fs_write`, `fs_watch`, `search`, `fs_mutate`), or `nil` for
    /// the core's workspace surface set (everything except `pty`).
    /// A non-empty `authToken` (the host's daemon token, when one is
    /// configured) rides in the Hello's additive `auth_token` field
    /// via `kestrel_remote_hello_with_options`; absent/empty keeps
    /// the plain `kestrel_remote_hello` frame byte-identical.
    func hello(version: String, capabilitiesJSON: String?, authToken: String? = nil) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let token = authToken.flatMap { $0.isEmpty ? nil : $0 }
        let status: KestrelStatus = version.withCString { versionPtr in
            if let token {
                return token.withCString { tokenPtr in
                    if let capabilitiesJSON {
                        return capabilitiesJSON.withCString { capsPtr in
                            kestrel_remote_hello_with_options(
                                ws, versionPtr, capsPtr, tokenPtr, &frame, &requestID)
                        }
                    }
                    return kestrel_remote_hello_with_options(
                        ws, versionPtr, nil, tokenPtr, &frame, &requestID)
                }
            }
            if let capabilitiesJSON {
                return capabilitiesJSON.withCString { capsPtr in
                    kestrel_remote_hello(ws, versionPtr, capsPtr, &frame, &requestID)
                }
            }
            return kestrel_remote_hello(ws, versionPtr, nil, &frame, &requestID)
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `FsRead` frame. `offset < 0` reads from the start;
    /// `maxBytes < 0` reads to the end.
    func fsRead(path: String, offset: Int64, maxBytes: Int64) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = path.withCString { pathPtr in
            kestrel_remote_fs_read(ws, pathPtr, offset, maxBytes, &frame, &requestID)
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `FsWrite` frame replacing `path`'s contents with
    /// `data`; `atomic` asks the daemon for temp-file + rename.
    ///
    /// Length-prefixed (issue #104, core #738 at 5edf9ab):
    /// `kestrel_remote_fs_write_bytes` carries the full UTF-8, so
    /// file content containing an interior NUL (e.g. pasted into a
    /// remote document, then saved) survives instead of truncating
    /// at the first NUL as the C-string `kestrel_remote_fs_write`
    /// did. Requires the #99 pin bump (5edf9ab) — this symbol does
    /// not exist in the c258500 header.
    func fsWrite(path: String, data: String, atomic: Bool) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let bytes = [UInt8](data.utf8)
        let status: KestrelStatus = path.withCString { pathPtr in
            bytes.withUnsafeBufferPointer { buffer in
                kestrel_remote_fs_write_bytes(
                    ws, pathPtr, buffer.baseAddress, bytes.count,
                    atomic ? 1 : 0, &frame, &requestID)
            }
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `FsList` frame for directory `path`.
    func fsList(path: String, includeHidden: Bool) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = path.withCString { pathPtr in
            kestrel_remote_fs_list(ws, pathPtr, includeHidden ? 1 : 0, &frame, &requestID)
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `FsStat` frame for `path` (symlinks not followed).
    func fsStat(path: String) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = path.withCString { pathPtr in
            kestrel_remote_fs_stat(ws, pathPtr, &frame, &requestID)
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `FsWatch` subscription frame; the returned id is
    /// echoed by every `fs_watch` event until cancelled or the
    /// daemon ends it with `exit`/`error`.
    func fsWatch(path: String, recursive: Bool) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = path.withCString { pathPtr in
            kestrel_remote_fs_watch(ws, pathPtr, recursive ? 1 : 0, &frame, &requestID)
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds a host-side `Search` frame. `maxResults < 0` is
    /// unbounded; hits stream as `searchHit` events until
    /// `exit`/`error`.
    func search(
        root: String, pattern: String, regex: Bool, caseSensitive: Bool,
        glob: String?, maxResults: Int64
    ) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status: KestrelStatus = root.withCString { rootPtr in
            pattern.withCString { patternPtr in
                if let glob {
                    return glob.withCString { globPtr in
                        kestrel_remote_search(
                            ws, rootPtr, patternPtr, regex ? 1 : 0,
                            caseSensitive ? 1 : 0, globPtr, maxResults,
                            &frame, &requestID)
                    }
                }
                return kestrel_remote_search(
                    ws, rootPtr, patternPtr, regex ? 1 : 0,
                    caseSensitive ? 1 : 0, nil, maxResults,
                    &frame, &requestID)
            }
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds a `Cancel` frame targeting `targetID` (a watch,
    /// search, LSP session, or any in-flight op). The cancel
    /// carries its own fresh id, answered by an `ack` event.
    func cancel(targetID: UInt64) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let status = kestrel_remote_cancel(ws, targetID, &frame, &requestID)
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `LspSpawn` frame. The allocated id (returned) is
    /// the session id for `lspData`/`lspClose` and the `lspData`
    /// events.
    func lspSpawn(
        program: String, args: [String], cwd: String?, env: [String: String]?
    ) throws -> (frame: Data, id: UInt64) {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        var requestID: UInt64 = 0
        let argsJSON = Self.jsonString(args)
        let envJSON = env.map { Self.jsonString($0) }
        let status: KestrelStatus = program.withCString { programPtr in
            argsJSON.withCString { argsPtr in
                if let envJSON {
                    return envJSON.withCString { envPtr in
                        if let cwd {
                            return cwd.withCString { cwdPtr in
                                kestrel_remote_lsp_spawn(
                                    ws, programPtr, argsPtr, cwdPtr, envPtr,
                                    &frame, &requestID)
                            }
                        }
                        return kestrel_remote_lsp_spawn(
                            ws, programPtr, argsPtr, nil, envPtr,
                            &frame, &requestID)
                    }
                }
                if let cwd {
                    return cwd.withCString { cwdPtr in
                        kestrel_remote_lsp_spawn(
                            ws, programPtr, argsPtr, cwdPtr, nil,
                            &frame, &requestID)
                    }
                }
                return kestrel_remote_lsp_spawn(
                    ws, programPtr, argsPtr, nil, nil,
                    &frame, &requestID)
            }
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return (frameData, requestID)
    }

    /// Builds an `LspData` frame writing `data` to the server
    /// session's stdin. Throws when `sessionID` is not pending.
    func lspData(sessionID: UInt64, data: String) throws -> Data {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        let status = data.withCString { dataPtr in
            kestrel_remote_lsp_data(ws, sessionID, dataPtr, &frame)
        }
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return frameData
    }

    /// Builds an `LspClose` frame ending the session.
    func lspClose(sessionID: UInt64) throws -> Data {
        let ws = try requireHandle()
        var frame = KestrelString(ptr: nil, len: 0)
        let status = kestrel_remote_lsp_close(ws, sessionID, &frame)
        let frameData = CoreTaskRunner.takeData(&frame)
        try check(status)
        return frameData
    }

    // MARK: - Feeding daemon frames

    /// Feeds exactly one daemon frame (prefix included) and drains
    /// the events it queued. Frames for unknown ids are ignored by
    /// the core and yield no events. Malformed input throws (the
    /// workspace is untouched).
    func feed(frame: Data) throws -> [CoreRemoteEvent] {
        let ws = try requireHandle()
        var effectsOut = KestrelString(ptr: nil, len: 0)
        let status: KestrelStatus = frame.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self).baseAddress
            return kestrel_remote_feed_frame(ws, bytes, frame.count, &effectsOut)
        }
        _ = CoreTaskRunner.takeData(&effectsOut)
        try check(status)

        var events: [CoreRemoteEvent] = []
        while let event = try nextEvent() {
            events.append(event)
        }
        return events
    }

    /// Pops the oldest queued event, or `nil` when drained.
    /// Undecodable events (unknown kinds from a newer core) are
    /// skipped so one odd event cannot wedge the queue.
    func nextEvent() throws -> CoreRemoteEvent? {
        let ws = try requireHandle()
        while true {
            var out = KestrelString(ptr: nil, len: 0)
            let status = kestrel_remote_next_event(ws, &out)
            if status.rawValue == Self.statusNoEvent {
                _ = CoreTaskRunner.takeData(&out)
                return nil
            }
            let data = CoreTaskRunner.takeData(&out)
            try check(status)
            guard let json = CoreTaskRunner.jsonObject(data),
                  let kind = json["kind"] as? String,
                  let event = Self.event(kind: kind, json: json) else {
                continue
            }
            return event
        }
    }

    /// Pending-request snapshot (counts and id lists by kind).
    func status() throws -> CoreRemoteStatus {
        let ws = try requireHandle()
        var out = KestrelString(ptr: nil, len: 0)
        let status = kestrel_remote_status(ws, &out)
        let data = CoreTaskRunner.takeData(&out)
        try check(status)
        let json = CoreTaskRunner.jsonObject(data) ?? [:]
        func ids(_ key: String) -> [UInt64] {
            ((json[key] as? [Any]) ?? []).map { CoreTaskRunner.uint64($0) }
        }
        return CoreRemoteStatus(
            pendingCount: CoreTaskRunner.int(json["pending_count"]),
            nextID: CoreTaskRunner.uint64(json["next_id"]),
            watchIDs: ids("watch_ids"),
            searchIDs: ids("search_ids"),
            lspIDs: ids("lsp_ids"),
            queuedEvents: CoreTaskRunner.int(json["queued_events"]))
    }

    // MARK: - Event mapping

    private static func event(kind: String, json: [String: Any]) -> CoreRemoteEvent? {
        let id = CoreTaskRunner.uint64(json["id"])
        switch kind {
        case "pong":
            return .pong(
                id: id,
                protocolVersion: UInt32(CoreTaskRunner.int(json["protocol"])),
                version: json["version"] as? String ?? "",
                capabilities: remoteCapabilities(json["capabilities"] as? [String: Any] ?? [:]))
        case "ack":
            return .ack(id: id)
        case "fs_read":
            return .fsRead(
                id: id,
                path: json["path"] as? String ?? "",
                data: json["data"] as? String ?? "",
                eof: json["eof"] as? Bool ?? false)
        case "fs_list":
            let entries = ((json["entries"] as? [Any]) ?? []).compactMap { raw -> RemoteFsEntry? in
                guard let object = raw as? [String: Any] else { return nil }
                return RemoteFsEntry(
                    name: object["name"] as? String ?? "",
                    path: object["path"] as? String ?? "",
                    kind: RemoteFsKind(wireValue: object["kind"] as? String ?? "other"),
                    size: optionalUInt64(object["size"]),
                    modifiedUnixSecs: optionalInt64(object["modified_unix_secs"]))
            }
            return .fsList(id: id, path: json["path"] as? String ?? "", entries: entries)
        case "fs_stat":
            guard let stat = json["stat"] as? [String: Any] else { return nil }
            return .fsStat(id: id, stat: RemoteFsStat(
                path: stat["path"] as? String ?? "",
                kind: RemoteFsKind(wireValue: stat["kind"] as? String ?? "other"),
                size: optionalUInt64(stat["size"]),
                modifiedUnixSecs: optionalInt64(stat["modified_unix_secs"]),
                readonly: stat["readonly"] as? Bool ?? false))
        case "fs_watch":
            guard let watch = json["event"] as? [String: Any],
                  let mapped = watchEvent(watch) else { return nil }
            return .fsWatch(id: id, event: mapped)
        case "search_hit":
            guard let hit = json["hit"] as? [String: Any] else { return nil }
            return .searchHit(id: id, hit: RemoteSearchHit(
                path: hit["path"] as? String ?? "",
                line: CoreTaskRunner.uint64(hit["line"]),
                column: optionalUInt64(hit["column"]),
                text: hit["text"] as? String ?? ""))
        case "lsp_spawned":
            return .lspSpawned(id: id)
        case "lsp_data":
            return .lspData(id: id, data: json["data"] as? String ?? "")
        case "exit":
            return .exit(id: id, code: Int32(CoreTaskRunner.int(json["code"])))
        case "error":
            return .error(
                id: id,
                code: RemoteErrorCode(wireValue: json["code"] as? String ?? "internal"),
                message: json["message"] as? String ?? "")
        case "output":
            return .output(
                id: id,
                stream: (json["stream"] as? String) == "stderr" ? .stderr : .stdout,
                data: json["data"] as? String ?? "")
        case "pty_opened":
            return .ptyOpened(id: id)
        case "pty_output":
            return .ptyOutput(id: id, data: json["data"] as? String ?? "")
        default:
            return nil
        }
    }

    private static func watchEvent(_ json: [String: Any]) -> RemoteWatchEvent? {
        switch json["type"] as? String {
        case "created":
            return .created(path: json["path"] as? String ?? "")
        case "modified":
            return .modified(path: json["path"] as? String ?? "")
        case "removed":
            return .removed(path: json["path"] as? String ?? "")
        case "renamed":
            return .renamed(
                from: json["from"] as? String ?? "",
                to: json["to"] as? String ?? "")
        default:
            return nil
        }
    }

    private static func remoteCapabilities(_ json: [String: Any]) -> RemoteCapabilities {
        func flag(_ key: String) -> Bool { json[key] as? Bool ?? false }
        return RemoteCapabilities(
            exec: flag("exec"), pty: flag("pty"), lsp: flag("lsp"),
            fsRead: flag("fs_read"), fsWrite: flag("fs_write"),
            fsWatch: flag("fs_watch"), search: flag("search"),
            fsMutate: flag("fs_mutate"))
    }

    private static func optionalUInt64(_ value: Any?) -> UInt64? {
        guard let value, !(value is NSNull) else { return nil }
        return CoreTaskRunner.uint64(value)
    }

    private static func optionalInt64(_ value: Any?) -> Int64? {
        guard let value, !(value is NSNull) else { return nil }
        return Int64(CoreTaskRunner.int(value))
    }

    private static func jsonString<T: Encodable>(_ value: T) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }
}

/// Failures from `CoreRemoteWorkspace` calls. `message` is the
/// core's sticky `last_error` for the handle (for example
/// "unknown lsp session id"), suitable for showing verbatim.
enum CoreRemoteWorkspaceError: Error, Equatable {
    case nullHandle
    case core(statusRaw: UInt32, message: String)
}

extension CoreRemoteWorkspaceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .nullHandle:
            return "The core remote workspace could not be created."
        case .core(_, let message):
            return message.isEmpty ? "The core remote workspace reported an error." : message
        }
    }
}

/// One typed event from the core remote workspace.
enum CoreRemoteEvent: Equatable {
    case pong(id: UInt64, protocolVersion: UInt32, version: String, capabilities: RemoteCapabilities)
    case ack(id: UInt64)
    case fsRead(id: UInt64, path: String, data: String, eof: Bool)
    case fsList(id: UInt64, path: String, entries: [RemoteFsEntry])
    case fsStat(id: UInt64, stat: RemoteFsStat)
    case fsWatch(id: UInt64, event: RemoteWatchEvent)
    case searchHit(id: UInt64, hit: RemoteSearchHit)
    case lspSpawned(id: UInt64)
    case lspData(id: UInt64, data: String)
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
             .exit(let id, _), .error(let id, _, _), .output(let id, _, _),
             .ptyOpened(let id), .ptyOutput(let id, _):
            return id
        }
    }

    /// Whether this event ends its request id (mirrors the proto
    /// `Response::is_terminal` routing in the core).
    var isTerminal: Bool {
        switch self {
        case .exit, .error, .pong, .ack, .fsRead, .fsList, .fsStat:
            return true
        case .lspSpawned, .lspData, .fsWatch, .searchHit,
             .output, .ptyOpened, .ptyOutput:
            return false
        }
    }
}

/// Pending-request snapshot (mirrors `kestrel_remote_status`).
struct CoreRemoteStatus: Equatable {
    var pendingCount: Int
    var nextID: UInt64
    var watchIDs: [UInt64]
    var searchIDs: [UInt64]
    var lspIDs: [UInt64]
    var queuedEvents: Int
}
