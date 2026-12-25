import Foundation

/// Shared model types for kestrel-core's `remote-proto` surface
/// (`crates/remote-proto` in WillCraig/kestrel-core; the core
/// hello asks protocol 2 since the #56 pin bump).
///
/// The wire protocol itself — framing, request encoding, response
/// routing — lives in the core and crosses to Swift through the
/// `kestrel_remote_workspace_*` C ABI (`RemoteWorkspaceFrames`); this
/// file keeps only the typed payloads the workspace, search and
/// LSP layers pass around, so those layers never change when the
/// carrier underneath the core bridge does.
enum RemoteProto {
    /// Current wire protocol major (mirrors `PROTOCOL_VERSION`).
    static let protocolVersion: UInt32 = 2
}

// MARK: - Shared payloads

/// Features a peer advertises in the handshake. Missing fields decode as
/// false, matching the daemon's additive-evolution rules.
struct RemoteCapabilities: Codable, Equatable {
    var exec = false
    var pty = false
    var lsp = false
    var fsRead = false
    var fsWrite = false
    var fsWatch = false
    var search = false
    /// Protocol-v2 host filesystem mutation (`fs_copy`/`fs_rename`/
    /// `fs_create_dir`/`fs_remove`, core #582). Requested by the
    /// workspace client (see `.workspace`) so a v2 daemon
    /// negotiates it; mutation gestures gate on it via
    /// `RemoteDaemonClient` when they land.
    var fsMutate = false
    /// Debug Adapter Protocol session channel (issue #194). Missing on
    /// old daemons decodes as false; the debugger then reports the
    /// host daemon as too old before spawning anything.
    var dap = false

    enum CodingKeys: String, CodingKey {
        case exec, pty, lsp
        case fsRead = "fs_read"
        case fsWrite = "fs_write"
        case fsWatch = "fs_watch"
        case search
        case fsMutate = "fs_mutate"
        case dap
    }

    /// Every capability this client knows how to use.
    ///
    /// `pty` (issue #192): the interactive remote terminal. Old daemons
    /// without the capability negotiate it to false, and the terminal
    /// pane shows the "host daemon too old" state instead of opening.
    /// Tasks keep their own `exec`-only connection.
    static var workspace: RemoteCapabilities {
        RemoteCapabilities(exec: false, pty: true, lsp: true,
                           fsRead: true, fsWrite: true, fsWatch: true, search: true,
                           fsMutate: true, dap: true)
    }

    /// Capabilities enabled for one feature, for gating error messages.
    func isEnabled(_ capability: RemoteCapability) -> Bool {
        switch capability {
        case .exec: return exec
        case .pty: return pty
        case .lsp: return lsp
        case .fsRead: return fsRead
        case .fsWrite: return fsWrite
        case .fsWatch: return fsWatch
        case .search: return search
        case .fsMutate: return fsMutate
        case .dap: return dap
        }
    }
}

/// One negotiable daemon feature (mirrors the core `Capability` enum).
enum RemoteCapability: String, CaseIterable {
    case exec, pty, lsp
    case fsRead = "fs_read"
    case fsWrite = "fs_write"
    case fsWatch = "fs_watch"
    case search
    case fsMutate = "fs_mutate"
    case dap

    var displayName: String {
        switch self {
        case .exec: return "Remote command execution"
        case .pty: return "Remote terminal"
        case .lsp: return "Remote language server"
        case .fsRead: return "Remote file reading"
        case .fsWrite: return "Remote file writing"
        case .fsWatch: return "Remote file watching"
        case .search: return "Remote project search"
        case .fsMutate: return "Remote file mutation (copy/move/delete)"
        case .dap: return "Remote debugging (DAP)"
        }
    }
}

/// Machine-readable daemon failure reasons (wire snake_case spellings).
enum RemoteErrorCode: String, Equatable {
    case unsupportedProtocol = "unsupported_protocol"
    case forbidden
    case notFound = "not_found"
    case invalidInput = "invalid_input"
    case cancelled
    case timeout
    case io
    case internalError = "internal"
    case notImplemented = "not_implemented"

    /// Unknown codes from a newer peer read as `internal` rather than
    /// breaking the session; the human-readable message still surfaces.
    init(wireValue: String) {
        self = RemoteErrorCode(rawValue: wireValue) ?? .internalError
    }
}

/// What a filesystem entry is on the host.
enum RemoteFsKind: String, Codable, Equatable {
    case file, directory, symlink, other

    init(wireValue: String) {
        self = RemoteFsKind(rawValue: wireValue) ?? .other
    }
}

/// One entry of an `FsList` result.
struct RemoteFsEntry: Codable, Equatable {
    var name: String
    var path: String
    var kind: RemoteFsKind
    var size: UInt64?
    var modifiedUnixSecs: Int64?

    enum CodingKeys: String, CodingKey {
        case name, path, kind, size
        case modifiedUnixSecs = "modified_unix_secs"
    }

    init(name: String, path: String, kind: RemoteFsKind,
         size: UInt64? = nil, modifiedUnixSecs: Int64? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedUnixSecs = modifiedUnixSecs
    }
}

/// Metadata answer to `FsStat`.
struct RemoteFsStat: Codable, Equatable {
    var path: String
    var kind: RemoteFsKind
    var size: UInt64?
    var modifiedUnixSecs: Int64?
    var readonly: Bool

    enum CodingKeys: String, CodingKey {
        case path, kind, size, readonly
        case modifiedUnixSecs = "modified_unix_secs"
    }

    init(path: String, kind: RemoteFsKind, size: UInt64? = nil,
         modifiedUnixSecs: Int64? = nil, readonly: Bool = false) {
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedUnixSecs = modifiedUnixSecs
        self.readonly = readonly
    }
}

/// One change reported by an `FsWatch` subscription.
enum RemoteWatchEvent: Equatable {
    case created(path: String)
    case modified(path: String)
    case removed(path: String)
    case renamed(from: String, to: String)

    /// Paths whose parent listings may now be stale.
    var affectedPaths: [String] {
        switch self {
        case .created(let path), .modified(let path), .removed(let path):
            return [path]
        case .renamed(let from, let to):
            return [from, to]
        }
    }
}

/// One line matched by a host-side `Search`.
struct RemoteSearchHit: Codable, Equatable {
    var path: String
    /// 1-based line number.
    var line: UInt64
    /// 1-based character column of the match start, when reported.
    var column: UInt64?
    var text: String

    init(path: String, line: UInt64, column: UInt64? = nil, text: String) {
        self.path = path
        self.line = line
        self.column = column
        self.text = text
    }
}
