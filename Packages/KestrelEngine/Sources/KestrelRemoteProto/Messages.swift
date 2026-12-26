// Protocol v1/v2 message set.
// Ported from core/crates/remote-proto/src/v1/mod.rs.
//
// Every message carries a request `id`. Streamed operations repeat the
// opening request's id and end with exactly one terminal `Response.exit` or
// `Response.error`; `Request.cancel` is the one two-id message.
import Foundation

/// One `KEY=value` environment assignment for a spawned process.
public struct EnvEntry: Equatable, Sendable, WireMessage {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }

    public func toWireJSON() -> JSONValue {
        .object([
            JSONMember(key: "key", value: .string(key)),
            JSONMember(key: "value", value: .string(value)),
        ])
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> EnvEntry {
        let object = try WireDecode.object(value, "EnvEntry")
        return EnvEntry(
            key: try object.requiredString("key"),
            value: try object.requiredString("value")
        )
    }
}

/// Which output stream a `Response.output` chunk came from.
public enum Stream: String, CaseIterable, Hashable, Sendable, WireMessage {
    case stdout
    case stderr

    public func toWireJSON() -> JSONValue { .string(rawValue) }

    public static func fromWireJSON(_ value: JSONValue) throws -> Stream {
        try WireDecode.stringEnum(value, "Stream", as: Stream.self)
    }
}

private func tagged(_ tag: String, _ fields: [JSONMember]) -> JSONValue {
    .object([JSONMember(key: "type", value: .string(tag))] + fields)
}

private func optionalString(_ value: String?) -> JSONValue {
    value.map { .string($0) } ?? .null
}

private func optionalUInt64(_ value: UInt64?) -> JSONValue {
    value.map { .uint($0) } ?? .null
}

/// Client-to-daemon messages.
public enum Request: Equatable, Sendable, WireMessage {
    /// Opens a session; must be the first message on a connection.
    case hello(
        id: UInt64,
        `protocol`: UInt32,
        version: String,
        capabilities: Capabilities,
        authToken: String?
    )
    /// Runs a command, streaming `Response.output` chunks.
    case exec(
        id: UInt64,
        program: String,
        args: [String],
        cwd: String?,
        env: [EnvEntry],
        stdin: String?,
        timeoutMs: UInt64?
    )
    /// Aborts an in-flight operation.
    case cancel(id: UInt64, target: UInt64)
    /// Opens an interactive terminal session.
    case ptyOpen(
        id: UInt64,
        command: String?,
        args: [String],
        cwd: String?,
        env: [EnvEntry],
        cols: UInt16,
        rows: UInt16
    )
    /// Writes input bytes to a PTY session.
    case ptyInput(id: UInt64, data: String)
    /// Resizes a PTY session.
    case ptyResize(id: UInt64, cols: UInt16, rows: UInt16)
    /// Asks a PTY session to terminate.
    case ptyClose(id: UInt64)
    /// Spawns a language server and pipes its stdio through the session.
    case lspSpawn(
        id: UInt64,
        program: String,
        args: [String],
        cwd: String?,
        env: [EnvEntry]
    )
    /// Writes bytes to a language server's stdin.
    case lspData(id: UInt64, data: String)
    /// Asks a language server session to terminate.
    case lspClose(id: UInt64)
    /// Spawns a debug adapter and pipes its DAP stdio through the session
    /// (issue #194).
    case dapSpawn(
        id: UInt64,
        program: String,
        args: [String],
        cwd: String?,
        env: [EnvEntry]
    )
    /// Writes bytes to a debug adapter's stdin.
    case dapData(id: UInt64, data: String)
    /// Asks a debug adapter session to terminate.
    case dapClose(id: UInt64)
    /// Reads a remote text file, optionally from an offset.
    case fsRead(id: UInt64, path: String, offset: UInt64?, maxBytes: UInt64?)
    /// Writes a remote text file, creating or truncating it.
    case fsWrite(id: UInt64, path: String, data: String, atomic: Bool)
    /// Lists one directory (not recursive).
    case fsList(id: UInt64, path: String, includeHidden: Bool)
    /// Stats one path without following symlinks.
    case fsStat(id: UInt64, path: String)
    /// Subscribes to changes under a path.
    case fsWatch(id: UInt64, path: String, recursive: Bool)
    /// Protocol v2: duplicates a regular file on the host.
    case fsCopy(id: UInt64, path: String, to: String, overwrite: Bool)
    /// Protocol v2: moves `path` to `to` on the host.
    case fsRename(id: UInt64, path: String, to: String, overwrite: Bool)
    /// Protocol v2: creates a directory on the host.
    case fsCreateDir(id: UInt64, path: String, all: Bool)
    /// Protocol v2: removes one file, symlink or empty directory on the host.
    case fsRemove(id: UInt64, path: String)
    /// Runs a host-side text search under `root`.
    case search(
        id: UInt64,
        root: String,
        pattern: String,
        regex: Bool,
        caseSensitive: Bool,
        glob: String?,
        maxResults: UInt64?
    )

    /// The correlation id responses to this message will carry.
    /// For `cancel` this is its own id (the `ack` id), not `target`.
    public var id: UInt64 {
        switch self {
        case .hello(let id, _, _, _, _),
            .exec(let id, _, _, _, _, _, _),
            .cancel(let id, _),
            .ptyOpen(let id, _, _, _, _, _, _),
            .ptyInput(let id, _),
            .ptyResize(let id, _, _),
            .ptyClose(let id),
            .lspSpawn(let id, _, _, _, _),
            .lspData(let id, _),
            .lspClose(let id),
            .dapSpawn(let id, _, _, _, _),
            .dapData(let id, _),
            .dapClose(let id),
            .fsRead(let id, _, _, _),
            .fsWrite(let id, _, _, _),
            .fsList(let id, _, _),
            .fsStat(let id, _),
            .fsWatch(let id, _, _),
            .fsCopy(let id, _, _, _),
            .fsRename(let id, _, _, _),
            .fsCreateDir(let id, _, _),
            .fsRemove(let id, _),
            .search(let id, _, _, _, _, _, _):
            return id
        }
    }

    /// The lowest negotiated protocol major that may carry this request.
    /// Protocol v2 filesystem mutations return 2; everything else returns 1.
    public var minimumProtocol: UInt32 {
        switch self {
        case .fsCopy, .fsRename, .fsCreateDir, .fsRemove:
            return 2
        default:
            return 1
        }
    }

    /// The capability a daemon must have negotiated to accept this request,
    /// or `nil` for `hello`/`cancel`, which are always available.
    public var requiredCapability: Capability? {
        switch self {
        case .hello, .cancel:
            return nil
        case .exec:
            return .exec
        case .ptyOpen, .ptyInput, .ptyResize, .ptyClose:
            return .pty
        case .lspSpawn, .lspData, .lspClose:
            return .lsp
        case .dapSpawn, .dapData, .dapClose:
            return .dap
        case .fsRead, .fsList, .fsStat:
            return .fsRead
        case .fsWrite:
            return .fsWrite
        case .fsWatch:
            return .fsWatch
        case .fsCopy, .fsRename, .fsCreateDir, .fsRemove:
            return .fsMutate
        case .search:
            return .search
        }
    }

    public func toWireJSON() -> JSONValue {
        switch self {
        case .hello(let id, let `protocol`, let version, let capabilities, let authToken):
            var fields: [JSONMember] = [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "protocol", value: .uint(UInt64(`protocol`))),
                JSONMember(key: "version", value: .string(version)),
                JSONMember(key: "capabilities", value: capabilities.toWireJSON()),
            ]
            if let authToken {
                fields.append(JSONMember(key: "auth_token", value: .string(authToken)))
            }
            return tagged("hello", fields)
        case .exec(
            let id, let program, let args, let cwd, let env, let stdin, let timeoutMs
        ):
            var fields: [JSONMember] = [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "program", value: .string(program)),
                JSONMember(key: "args", value: .array(args.map { .string($0) })),
                JSONMember(key: "cwd", value: optionalString(cwd)),
                JSONMember(key: "env", value: .array(env.map { $0.toWireJSON() })),
            ]
            if let stdin {
                fields.append(JSONMember(key: "stdin", value: .string(stdin)))
            }
            if let timeoutMs {
                fields.append(JSONMember(key: "timeout_ms", value: .uint(timeoutMs)))
            }
            return tagged("exec", fields)
        case .cancel(let id, let target):
            return tagged("cancel", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "target", value: .uint(target)),
            ])
        case .ptyOpen(
            let id, let command, let args, let cwd, let env, let cols, let rows
        ):
            return tagged("pty_open", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "command", value: optionalString(command)),
                JSONMember(key: "args", value: .array(args.map { .string($0) })),
                JSONMember(key: "cwd", value: optionalString(cwd)),
                JSONMember(key: "env", value: .array(env.map { $0.toWireJSON() })),
                JSONMember(key: "cols", value: .uint(UInt64(cols))),
                JSONMember(key: "rows", value: .uint(UInt64(rows))),
            ])
        case .ptyInput(let id, let data):
            return tagged("pty_input", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .ptyResize(let id, let cols, let rows):
            return tagged("pty_resize", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "cols", value: .uint(UInt64(cols))),
                JSONMember(key: "rows", value: .uint(UInt64(rows))),
            ])
        case .ptyClose(let id):
            return tagged("pty_close", [JSONMember(key: "id", value: .uint(id))])
        case .lspSpawn(let id, let program, let args, let cwd, let env):
            return tagged("lsp_spawn", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "program", value: .string(program)),
                JSONMember(key: "args", value: .array(args.map { .string($0) })),
                JSONMember(key: "cwd", value: optionalString(cwd)),
                JSONMember(key: "env", value: .array(env.map { $0.toWireJSON() })),
            ])
        case .lspData(let id, let data):
            return tagged("lsp_data", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .lspClose(let id):
            return tagged("lsp_close", [JSONMember(key: "id", value: .uint(id))])
        case .dapSpawn(let id, let program, let args, let cwd, let env):
            return tagged("dap_spawn", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "program", value: .string(program)),
                JSONMember(key: "args", value: .array(args.map { .string($0) })),
                JSONMember(key: "cwd", value: optionalString(cwd)),
                JSONMember(key: "env", value: .array(env.map { $0.toWireJSON() })),
            ])
        case .dapData(let id, let data):
            return tagged("dap_data", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .dapClose(let id):
            return tagged("dap_close", [JSONMember(key: "id", value: .uint(id))])
        case .fsRead(let id, let path, let offset, let maxBytes):
            return tagged("fs_read", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "offset", value: optionalUInt64(offset)),
                JSONMember(key: "max_bytes", value: optionalUInt64(maxBytes)),
            ])
        case .fsWrite(let id, let path, let data, let atomic):
            return tagged("fs_write", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "data", value: .string(data)),
                JSONMember(key: "atomic", value: .bool(atomic)),
            ])
        case .fsList(let id, let path, let includeHidden):
            return tagged("fs_list", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "include_hidden", value: .bool(includeHidden)),
            ])
        case .fsStat(let id, let path):
            return tagged("fs_stat", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
            ])
        case .fsWatch(let id, let path, let recursive):
            return tagged("fs_watch", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "recursive", value: .bool(recursive)),
            ])
        case .fsCopy(let id, let path, let to, let overwrite):
            return tagged("fs_copy", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "to", value: .string(to)),
                JSONMember(key: "overwrite", value: .bool(overwrite)),
            ])
        case .fsRename(let id, let path, let to, let overwrite):
            return tagged("fs_rename", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "to", value: .string(to)),
                JSONMember(key: "overwrite", value: .bool(overwrite)),
            ])
        case .fsCreateDir(let id, let path, let all):
            return tagged("fs_create_dir", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "all", value: .bool(all)),
            ])
        case .fsRemove(let id, let path):
            return tagged("fs_remove", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
            ])
        case .search(
            let id, let root, let pattern, let regex, let caseSensitive, let glob,
            let maxResults
        ):
            return tagged("search", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "root", value: .string(root)),
                JSONMember(key: "pattern", value: .string(pattern)),
                JSONMember(key: "regex", value: .bool(regex)),
                JSONMember(key: "case_sensitive", value: .bool(caseSensitive)),
                JSONMember(key: "glob", value: optionalString(glob)),
                JSONMember(key: "max_results", value: optionalUInt64(maxResults)),
            ])
        }
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> Request {
        let object = try WireDecode.object(value, "Request")
        let tag = try object.requiredString("type")
        switch tag {
        case "hello":
            return .hello(
                id: try object.requiredUInt64("id"),
                protocol: try object.requiredUInt32("protocol"),
                version: try object.requiredString("version"),
                capabilities: try object.requiredObject(
                    "capabilities", Capabilities.fromWireJSON),
                authToken: try object.optionalString("auth_token")
            )
        case "exec":
            return .exec(
                id: try object.requiredUInt64("id"),
                program: try object.requiredString("program"),
                args: try object.requiredArray("args", { try WireDecode.string($0, "Exec.args") }),
                cwd: try object.optionalString("cwd"),
                env: try object.array("env", missing: []) { try EnvEntry.fromWireJSON($0) },
                stdin: try object.optionalString("stdin"),
                timeoutMs: try object.optionalUInt64("timeout_ms")
            )
        case "cancel":
            return .cancel(
                id: try object.requiredUInt64("id"),
                target: try object.requiredUInt64("target")
            )
        case "pty_open":
            return .ptyOpen(
                id: try object.requiredUInt64("id"),
                command: try object.optionalString("command"),
                args: try object.requiredArray("args", { try WireDecode.string($0, "PtyOpen.args") }),
                cwd: try object.optionalString("cwd"),
                env: try object.array("env", missing: []) { try EnvEntry.fromWireJSON($0) },
                cols: try object.requiredUInt16("cols"),
                rows: try object.requiredUInt16("rows")
            )
        case "pty_input":
            return .ptyInput(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "pty_resize":
            return .ptyResize(
                id: try object.requiredUInt64("id"),
                cols: try object.requiredUInt16("cols"),
                rows: try object.requiredUInt16("rows")
            )
        case "pty_close":
            return .ptyClose(id: try object.requiredUInt64("id"))
        case "lsp_spawn":
            return .lspSpawn(
                id: try object.requiredUInt64("id"),
                program: try object.requiredString("program"),
                args: try object.requiredArray("args", { try WireDecode.string($0, "LspSpawn.args") }),
                cwd: try object.optionalString("cwd"),
                env: try object.array("env", missing: []) { try EnvEntry.fromWireJSON($0) }
            )
        case "lsp_data":
            return .lspData(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "lsp_close":
            return .lspClose(id: try object.requiredUInt64("id"))
        case "dap_spawn":
            return .dapSpawn(
                id: try object.requiredUInt64("id"),
                program: try object.requiredString("program"),
                args: try object.requiredArray("args", { try WireDecode.string($0, "DapSpawn.args") }),
                cwd: try object.optionalString("cwd"),
                env: try object.array("env", missing: []) { try EnvEntry.fromWireJSON($0) }
            )
        case "dap_data":
            return .dapData(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "dap_close":
            return .dapClose(id: try object.requiredUInt64("id"))
        case "fs_read":
            return .fsRead(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                offset: try object.optionalUInt64("offset"),
                maxBytes: try object.optionalUInt64("max_bytes")
            )
        case "fs_write":
            return .fsWrite(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                data: try object.requiredString("data"),
                atomic: try object.bool("atomic", missing: false)
            )
        case "fs_list":
            return .fsList(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                includeHidden: try object.bool("include_hidden", missing: false)
            )
        case "fs_stat":
            return .fsStat(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path")
            )
        case "fs_watch":
            return .fsWatch(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                recursive: try object.bool("recursive", missing: false)
            )
        case "fs_copy":
            return .fsCopy(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                to: try object.string("to", missing: ""),
                overwrite: try object.bool("overwrite", missing: false)
            )
        case "fs_rename":
            return .fsRename(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                to: try object.string("to", missing: ""),
                overwrite: try object.bool("overwrite", missing: false)
            )
        case "fs_create_dir":
            return .fsCreateDir(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                all: try object.bool("all", missing: false)
            )
        case "fs_remove":
            return .fsRemove(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path")
            )
        case "search":
            return .search(
                id: try object.requiredUInt64("id"),
                root: try object.requiredString("root"),
                pattern: try object.requiredString("pattern"),
                regex: try object.bool("regex", missing: false),
                caseSensitive: try object.bool("case_sensitive", missing: false),
                glob: try object.optionalString("glob"),
                maxResults: try object.optionalUInt64("max_results")
            )
        default:
            throw WireDecodeFailure(message: "Request: unknown variant `\(tag)`")
        }
    }
}

/// Daemon-to-client messages.
public enum Response: Equatable, Sendable, WireMessage {
    /// Handshake accepted.
    case pong(
        id: UInt64,
        `protocol`: UInt32,
        version: String,
        capabilities: Capabilities
    )
    /// Terminal success for `fsWrite`, v2 filesystem mutations and `cancel`.
    case ack(id: UInt64)
    /// One chunk of an `Exec` process's output.
    case output(id: UInt64, stream: Stream, data: String)
    /// Terminal message for streamed operations.
    case exit(id: UInt64, code: Int32)
    /// Terminal failure for any request.
    case error(id: UInt64, code: ErrorCode, message: String)
    /// A PTY session has started; output follows.
    case ptyOpened(id: UInt64)
    /// One chunk of PTY output.
    case ptyOutput(id: UInt64, data: String)
    /// A language server process has started.
    case lspSpawned(id: UInt64)
    /// Bytes from a language server's stdout.
    case lspData(id: UInt64, data: String)
    /// A debug adapter process has started.
    case dapSpawned(id: UInt64)
    /// Bytes from a debug adapter's stdout.
    case dapData(id: UInt64, data: String)
    /// Bytes from a debug adapter's stderr (diagnostics, adapter logs).
    case dapStderr(id: UInt64, data: String)
    /// Terminal answer to `fsRead`.
    case fsReadResult(id: UInt64, path: String, data: String, eof: Bool)
    /// Terminal answer to `fsList`.
    case fsListResult(id: UInt64, path: String, entries: [FsEntry])
    /// Terminal answer to `fsStat`.
    case fsStatResult(id: UInt64, stat: FsStat)
    /// One change from an `fsWatch` subscription.
    case fsWatchEvent(id: UInt64, event: WatchEvent)
    /// One hit from a `Search` request.
    case searchResult(id: UInt64, hit: SearchHit)

    /// The id of the request/session this message belongs to.
    public var id: UInt64 {
        switch self {
        case .pong(let id, _, _, _),
            .ack(let id),
            .output(let id, _, _),
            .exit(let id, _),
            .error(let id, _, _),
            .ptyOpened(let id),
            .ptyOutput(let id, _),
            .lspSpawned(let id),
            .lspData(let id, _),
            .dapSpawned(let id),
            .dapData(let id, _),
            .dapStderr(let id, _),
            .fsReadResult(let id, _, _, _),
            .fsListResult(let id, _, _),
            .fsStatResult(let id, _),
            .fsWatchEvent(let id, _),
            .searchResult(let id, _):
            return id
        }
    }

    /// Whether this message is the last one for its request id.
    public var isTerminal: Bool {
        switch self {
        case .exit, .error, .pong, .ack, .fsReadResult, .fsListResult, .fsStatResult:
            return true
        case .output, .ptyOpened, .ptyOutput, .lspSpawned, .lspData,
            .dapSpawned, .dapData, .dapStderr, .fsWatchEvent, .searchResult:
            return false
        }
    }

    public func toWireJSON() -> JSONValue {
        switch self {
        case .pong(let id, let `protocol`, let version, let capabilities):
            return tagged("pong", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "protocol", value: .uint(UInt64(`protocol`))),
                JSONMember(key: "version", value: .string(version)),
                JSONMember(key: "capabilities", value: capabilities.toWireJSON()),
            ])
        case .ack(let id):
            return tagged("ack", [JSONMember(key: "id", value: .uint(id))])
        case .output(let id, let stream, let data):
            return tagged("output", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "stream", value: stream.toWireJSON()),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .exit(let id, let code):
            return tagged("exit", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "code", value: .int(Int64(code))),
            ])
        case .error(let id, let code, let message):
            return tagged("error", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "code", value: code.toWireJSON()),
                JSONMember(key: "message", value: .string(message)),
            ])
        case .ptyOpened(let id):
            return tagged("pty_opened", [JSONMember(key: "id", value: .uint(id))])
        case .ptyOutput(let id, let data):
            return tagged("pty_output", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .lspSpawned(let id):
            return tagged("lsp_spawned", [JSONMember(key: "id", value: .uint(id))])
        case .lspData(let id, let data):
            return tagged("lsp_data", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .dapSpawned(let id):
            return tagged("dap_spawned", [JSONMember(key: "id", value: .uint(id))])
        case .dapData(let id, let data):
            return tagged("dap_data", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .dapStderr(let id, let data):
            return tagged("dap_stderr", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "data", value: .string(data)),
            ])
        case .fsReadResult(let id, let path, let data, let eof):
            return tagged("fs_read_result", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "data", value: .string(data)),
                JSONMember(key: "eof", value: .bool(eof)),
            ])
        case .fsListResult(let id, let path, let entries):
            return tagged("fs_list_result", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "path", value: .string(path)),
                JSONMember(key: "entries", value: .array(entries.map { $0.toWireJSON() })),
            ])
        case .fsStatResult(let id, let stat):
            return tagged("fs_stat_result", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "stat", value: stat.toWireJSON()),
            ])
        case .fsWatchEvent(let id, let event):
            return tagged("fs_watch_event", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "event", value: event.toWireJSON()),
            ])
        case .searchResult(let id, let hit):
            return tagged("search_result", [
                JSONMember(key: "id", value: .uint(id)),
                JSONMember(key: "hit", value: hit.toWireJSON()),
            ])
        }
    }

    public static func fromWireJSON(_ value: JSONValue) throws -> Response {
        let object = try WireDecode.object(value, "Response")
        let tag = try object.requiredString("type")
        switch tag {
        case "pong":
            return .pong(
                id: try object.requiredUInt64("id"),
                protocol: try object.requiredUInt32("protocol"),
                version: try object.requiredString("version"),
                capabilities: try object.object(
                    "capabilities", missing: Capabilities(),
                    Capabilities.fromWireJSON)
            )
        case "ack":
            return .ack(id: try object.requiredUInt64("id"))
        case "output":
            return .output(
                id: try object.requiredUInt64("id"),
                stream: try object.requiredStringEnum("stream", as: Stream.self),
                data: try object.requiredString("data")
            )
        case "exit":
            return .exit(
                id: try object.requiredUInt64("id"),
                code: try object.requiredInt32("code")
            )
        case "error":
            let code: ErrorCode
            if let raw = try object.lookup("code") {
                code = try ErrorCode.fromWireJSON(raw)
            } else {
                code = .defaultCode
            }
            return .error(
                id: try object.requiredUInt64("id"),
                code: code,
                message: try object.requiredString("message")
            )
        case "pty_opened":
            return .ptyOpened(id: try object.requiredUInt64("id"))
        case "pty_output":
            return .ptyOutput(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "lsp_spawned":
            return .lspSpawned(id: try object.requiredUInt64("id"))
        case "lsp_data":
            return .lspData(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "dap_spawned":
            return .dapSpawned(id: try object.requiredUInt64("id"))
        case "dap_data":
            return .dapData(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "dap_stderr":
            return .dapStderr(
                id: try object.requiredUInt64("id"),
                data: try object.requiredString("data")
            )
        case "fs_read_result":
            return .fsReadResult(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                data: try object.requiredString("data"),
                eof: try object.requiredBool("eof")
            )
        case "fs_list_result":
            return .fsListResult(
                id: try object.requiredUInt64("id"),
                path: try object.requiredString("path"),
                entries: try object.requiredArray("entries") { try FsEntry.fromWireJSON($0) }
            )
        case "fs_stat_result":
            return .fsStatResult(
                id: try object.requiredUInt64("id"),
                stat: try object.requiredObject("stat", FsStat.fromWireJSON)
            )
        case "fs_watch_event":
            return .fsWatchEvent(
                id: try object.requiredUInt64("id"),
                event: try object.requiredObject("event", WatchEvent.fromWireJSON)
            )
        case "search_result":
            return .searchResult(
                id: try object.requiredUInt64("id"),
                hit: try object.requiredObject("hit", SearchHit.fromWireJSON)
            )
        default:
            throw WireDecodeFailure(message: "Response: unknown variant `\(tag)`")
        }
    }
}
