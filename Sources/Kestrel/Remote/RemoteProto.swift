import Foundation

/// Swift mirror of kestrel-core's `remote-proto` v1 wire protocol
/// (`crates/remote-proto/src/v1` in WillCraig/kestrel-core).
///
/// Framing is identical: a 4-byte big-endian length followed by that many
/// bytes of UTF-8 JSON, frames capped at 16 MiB. Messages are internally
/// tagged (`{"type": "fs_list", "id": 3, ...}`, snake_case), matching
/// serde's `#[serde(tag = "type", rename_all = "snake_case")]` output, so
/// frames produced here decode in the Rust daemon and vice versa.
///
/// The C ABI (`kestrel.h`) exposes no remote surface yet, so the app
/// speaks this protocol itself over a byte transport
/// (`RemoteByteTransport`); when the core client is exported over the
/// C ABI the transport swaps underneath the same session types.
enum RemoteProto {
    /// Current wire protocol major (mirrors `PROTOCOL_VERSION`).
    static let protocolVersion: UInt32 = 1
    /// Frames larger than this are rejected (mirrors `MAX_FRAME`).
    static let maxFrameBytes = 16 * 1024 * 1024
}

// MARK: - Errors

/// Why framing failed. Decoding never allocates unboundedly from the
/// length prefix: an over-long declared length is rejected up front,
/// and an incomplete payload simply asks for more bytes.
enum RemoteFrameError: Error, Equatable {
    case tooLarge(declared: Int)
    case malformed(String)
}

/// Why a message could not be encoded or decoded as protocol v1 JSON.
enum RemoteProtoError: Error, Equatable {
    case tooLarge(bytes: Int)
    case malformed(String)
    case unknownType(String)
}

// MARK: - Framing

/// Encodes one protocol message as a frame: `u32 BE length || JSON`.
enum RemoteFrameCodec {
    static func encode<T: Encodable>(_ message: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload: Data
        do {
            payload = try encoder.encode(message)
        } catch {
            throw RemoteProtoError.malformed("encode failed: \(error)")
        }
        guard payload.count <= RemoteProto.maxFrameBytes else {
            throw RemoteProtoError.tooLarge(bytes: payload.count)
        }
        var frame = Data(capacity: 4 + payload.count)
        let length = UInt32(payload.count)
        withUnsafeBytes(of: length.bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }
}

/// Incremental frame splitter for streaming transports: append arbitrary
/// chunk boundaries, pull complete payloads out one at a time.
struct RemoteFrameDecoder {
    private var buffer = Data()

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// Next complete JSON payload, or nil when more bytes are needed.
    mutating func nextPayload() throws -> Data? {
        guard buffer.count >= 4 else { return nil }
        let length = buffer.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length <= UInt32(RemoteProto.maxFrameBytes) else {
            throw RemoteFrameError.tooLarge(declared: Int(length))
        }
        let needed = 4 + Int(length)
        guard buffer.count >= needed else { return nil }
        // Relative slicing only: after `removeFirst` the buffer's
        // startIndex is no longer zero, so absolute-index APIs like
        // `subdata(in:)` trap on the second frame.
        let payload = Data(buffer.dropFirst(4).prefix(Int(length)))
        buffer.removeFirst(needed)
        return payload
    }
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

    enum CodingKeys: String, CodingKey {
        case exec, pty, lsp
        case fsRead = "fs_read"
        case fsWrite = "fs_write"
        case fsWatch = "fs_watch"
        case search
    }

    /// Every capability this client knows how to use.
    static var workspace: RemoteCapabilities {
        RemoteCapabilities(exec: false, pty: false, lsp: true,
                           fsRead: true, fsWrite: true, fsWatch: true, search: true)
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

    var displayName: String {
        switch self {
        case .exec: return "Remote command execution"
        case .pty: return "Remote terminal"
        case .lsp: return "Remote language server"
        case .fsRead: return "Remote file reading"
        case .fsWrite: return "Remote file writing"
        case .fsWatch: return "Remote file watching"
        case .search: return "Remote project search"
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

// MARK: - Requests (client -> daemon)

/// Client-to-daemon messages. IDs correlate responses; streamed
/// operations repeat the opening request's ID on every chunk and end
/// with exactly one terminal `exit`/`error` for that ID.
enum RemoteRequest: Equatable {
    case hello(id: UInt64, protocolVersion: UInt32, version: String, capabilities: RemoteCapabilities)
    case fsRead(id: UInt64, path: String, offset: UInt64?, maxBytes: Int?)
    case fsWrite(id: UInt64, path: String, data: String, atomic: Bool)
    case fsList(id: UInt64, path: String, includeHidden: Bool)
    case fsStat(id: UInt64, path: String)
    case fsWatch(id: UInt64, path: String, recursive: Bool)
    case search(id: UInt64, root: String, pattern: String, regex: Bool,
                caseSensitive: Bool, glob: String?, maxResults: Int?)
    case cancel(id: UInt64, target: UInt64)
    case lspSpawn(id: UInt64, program: String, args: [String], cwd: String?)
    case lspData(id: UInt64, data: String)
    case lspClose(id: UInt64)

    var id: UInt64 {
        switch self {
        case .hello(let id, _, _, _), .fsRead(let id, _, _, _),
             .fsWrite(let id, _, _, _), .fsList(let id, _, _),
             .fsStat(let id, _), .fsWatch(let id, _, _),
             .search(let id, _, _, _, _, _, _), .cancel(let id, _),
             .lspSpawn(let id, _, _, _), .lspData(let id, _), .lspClose(let id):
            return id
        }
    }
}

// MARK: - Responses (daemon -> client)

/// Daemon-to-client messages. Unknown variants from a newer peer decode
/// as `unknown` so one unrecognized frame never breaks the session.
enum RemoteResponse: Equatable {
    case pong(id: UInt64, protocolVersion: UInt32, version: String, capabilities: RemoteCapabilities)
    case ack(id: UInt64)
    case exit(id: UInt64, code: Int32)
    case error(id: UInt64, code: RemoteErrorCode, message: String)
    case lspSpawned(id: UInt64)
    case lspData(id: UInt64, data: String)
    case fsReadResult(id: UInt64, path: String, data: String, eof: Bool)
    case fsListResult(id: UInt64, path: String, entries: [RemoteFsEntry])
    case fsStatResult(id: UInt64, stat: RemoteFsStat)
    case fsWatchEvent(id: UInt64, event: RemoteWatchEvent)
    case searchResult(id: UInt64, hit: RemoteSearchHit)
    case unknown(typeName: String, id: UInt64)

    var id: UInt64 {
        switch self {
        case .pong(let id, _, _, _), .ack(let id), .exit(let id, _),
             .error(let id, _, _), .lspSpawned(let id), .lspData(let id, _),
             .fsReadResult(let id, _, _, _), .fsListResult(let id, _, _),
             .fsStatResult(let id, _), .fsWatchEvent(let id, _),
             .searchResult(let id, _), .unknown(_, let id):
            return id
        }
    }

    /// Whether this message ends its request ID's stream (mirrors the
    /// daemon's `Response::is_terminal`).
    var isTerminal: Bool {
        switch self {
        case .exit, .error, .pong, .ack, .fsReadResult, .fsListResult, .fsStatResult:
            return true
        case .lspSpawned, .lspData, .fsWatchEvent, .searchResult, .unknown:
            return false
        }
    }
}

// MARK: - Codable (serde internally-tagged spellings)

extension RemoteRequest: Codable {
    private enum Field: String, CodingKey {
        case type
        case id, protocolVersion = "protocol", version, capabilities
        case path, offset, maxBytes = "max_bytes", data, atomic
        case includeHidden = "include_hidden", recursive
        case root, pattern, regex, caseSensitive = "case_sensitive"
        case glob, maxResults = "max_results", target
        case program, args, cwd, env
    }

    init(from decoder: Decoder) throws {
        let typeContainer = try decoder.container(keyedBy: Field.self)
        let type = try typeContainer.decode(String.self, forKey: .type)
        let fields = try decoder.container(keyedBy: Field.self)
        func uint64(_ key: Field) throws -> UInt64 { try fields.decode(UInt64.self, forKey: key) }
        switch type {
        case "hello":
            self = .hello(id: try uint64(.id),
                          protocolVersion: try UInt32(fields.decode(UInt32.self, forKey: .protocolVersion)),
                          version: try fields.decode(String.self, forKey: .version),
                          capabilities: try fields.decode(RemoteCapabilities.self, forKey: .capabilities))
        case "fs_read":
            self = .fsRead(id: try uint64(.id),
                           path: try fields.decode(String.self, forKey: .path),
                           offset: try fields.decodeIfPresent(UInt64.self, forKey: .offset),
                           maxBytes: try fields.decodeIfPresent(Int.self, forKey: .maxBytes))
        case "fs_write":
            self = .fsWrite(id: try uint64(.id),
                            path: try fields.decode(String.self, forKey: .path),
                            data: try fields.decode(String.self, forKey: .data),
                            atomic: try fields.decodeIfPresent(Bool.self, forKey: .atomic) ?? false)
        case "fs_list":
            self = .fsList(id: try uint64(.id),
                           path: try fields.decode(String.self, forKey: .path),
                           includeHidden: try fields.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? false)
        case "fs_stat":
            self = .fsStat(id: try uint64(.id), path: try fields.decode(String.self, forKey: .path))
        case "fs_watch":
            self = .fsWatch(id: try uint64(.id),
                            path: try fields.decode(String.self, forKey: .path),
                            recursive: try fields.decodeIfPresent(Bool.self, forKey: .recursive) ?? false)
        case "search":
            self = .search(id: try uint64(.id),
                           root: try fields.decode(String.self, forKey: .root),
                           pattern: try fields.decode(String.self, forKey: .pattern),
                           regex: try fields.decodeIfPresent(Bool.self, forKey: .regex) ?? false,
                           caseSensitive: try fields.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false,
                           glob: try fields.decodeIfPresent(String.self, forKey: .glob),
                           maxResults: try fields.decodeIfPresent(Int.self, forKey: .maxResults))
        case "cancel":
            self = .cancel(id: try uint64(.id), target: try uint64(.target))
        case "lsp_spawn":
            self = .lspSpawn(id: try uint64(.id),
                             program: try fields.decode(String.self, forKey: .program),
                             args: try fields.decodeIfPresent([String].self, forKey: .args) ?? [],
                             cwd: try fields.decodeIfPresent(String.self, forKey: .cwd))
        case "lsp_data":
            self = .lspData(id: try uint64(.id), data: try fields.decode(String.self, forKey: .data))
        case "lsp_close":
            self = .lspClose(id: try uint64(.id))
        default:
            throw RemoteProtoError.unknownType(type)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Field.self)
        switch self {
        case .hello(let id, let protocolVersion, let version, let capabilities):
            try container.encode("hello", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(protocolVersion, forKey: .protocolVersion)
            try container.encode(version, forKey: .version)
            try container.encode(capabilities, forKey: .capabilities)
        case .fsRead(let id, let path, let offset, let maxBytes):
            try container.encode("fs_read", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(path, forKey: .path)
            try container.encodeIfPresent(offset, forKey: .offset)
            try container.encodeIfPresent(maxBytes, forKey: .maxBytes)
        case .fsWrite(let id, let path, let data, let atomic):
            try container.encode("fs_write", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(path, forKey: .path)
            try container.encode(data, forKey: .data)
            try container.encode(atomic, forKey: .atomic)
        case .fsList(let id, let path, let includeHidden):
            try container.encode("fs_list", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(path, forKey: .path)
            try container.encode(includeHidden, forKey: .includeHidden)
        case .fsStat(let id, let path):
            try container.encode("fs_stat", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(path, forKey: .path)
        case .fsWatch(let id, let path, let recursive):
            try container.encode("fs_watch", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(path, forKey: .path)
            try container.encode(recursive, forKey: .recursive)
        case .search(let id, let root, let pattern, let regex, let caseSensitive, let glob, let maxResults):
            try container.encode("search", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(root, forKey: .root)
            try container.encode(pattern, forKey: .pattern)
            try container.encode(regex, forKey: .regex)
            try container.encode(caseSensitive, forKey: .caseSensitive)
            try container.encodeIfPresent(glob, forKey: .glob)
            try container.encodeIfPresent(maxResults, forKey: .maxResults)
        case .cancel(let id, let target):
            try container.encode("cancel", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(target, forKey: .target)
        case .lspSpawn(let id, let program, let args, let cwd):
            try container.encode("lsp_spawn", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(program, forKey: .program)
            try container.encode(args, forKey: .args)
            try container.encodeIfPresent(cwd, forKey: .cwd)
            // The daemon defaults `env` when absent; send it explicitly
            // so the frame matches the documented message shape.
            try container.encode([RemoteEnvEntry](), forKey: .env)
        case .lspData(let id, let data):
            try container.encode("lsp_data", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(data, forKey: .data)
        case .lspClose(let id):
            try container.encode("lsp_close", forKey: .type)
            try container.encode(id, forKey: .id)
        }
    }
}

private extension KeyedEncodingContainer where K: CodingKey {
    mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: K) throws {
        if let value { try encode(value, forKey: key) }
    }
}

// MARK: - Response decoding helpers

extension RemoteResponse {
    /// Decodes one frame payload. Unknown `type` values yield
    /// `unknown(typeName:id:)`; known types with malformed fields throw
    /// `RemoteProtoError.malformed`.
    static func decode(payload: Data) throws -> RemoteResponse {
        let object: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw RemoteProtoError.malformed("frame is not a JSON object")
            }
            object = parsed
        } catch let error as RemoteProtoError {
            throw error
        } catch {
            throw RemoteProtoError.malformed("invalid JSON: \(error.localizedDescription)")
        }
        guard let type = object["type"] as? String else {
            throw RemoteProtoError.malformed("frame has no string \"type\"")
        }
        let id = (object["id"] as? NSNumber)?.uint64Value ?? 0
        func string(_ key: String) throws -> String {
            guard let value = object[key] as? String else {
                throw RemoteProtoError.malformed("missing string field \"\(key)\"")
            }
            return value
        }
        func requiredObject(_ key: String) throws -> [String: Any] {
            guard let value = object[key] as? [String: Any] else {
                throw RemoteProtoError.malformed("missing object field \"\(key)\"")
            }
            return value
        }
        switch type {
        case "pong":
            let caps = try decodeCapabilities(object["capabilities"] as? [String: Any] ?? [:])
            return .pong(id: id,
                         protocolVersion: (object["protocol"] as? NSNumber)?.uint32Value ?? 0,
                         version: (object["version"] as? String) ?? "",
                         capabilities: caps)
        case "ack":
            return .ack(id: id)
        case "exit":
            return .exit(id: id, code: (object["code"] as? NSNumber)?.int32Value ?? 0)
        case "error":
            return .error(id: id,
                          code: RemoteErrorCode(wireValue: (object["code"] as? String) ?? "internal"),
                          message: (object["message"] as? String) ?? "")
        case "lsp_spawned":
            return .lspSpawned(id: id)
        case "lsp_data":
            return .lspData(id: id, data: try string("data"))
        case "fs_read_result":
            return .fsReadResult(id: id, path: try string("path"), data: try string("data"),
                                 eof: (object["eof"] as? NSNumber)?.boolValue ?? false)
        case "fs_list_result":
            var entries: [RemoteFsEntry] = []
            for raw in (object["entries"] as? [[String: Any]]) ?? [] {
                entries.append(decodeFsEntry(raw))
            }
            return .fsListResult(id: id, path: try string("path"), entries: entries)
        case "fs_stat_result":
            return .fsStatResult(id: id, stat: decodeFsStat(try requiredObject("stat")))
        case "fs_watch_event":
            return .fsWatchEvent(id: id, event: try decodeWatchEvent(requiredObject("event")))
        case "search_result":
            let hit = try requiredObject("hit")
            return .searchResult(id: id, hit: RemoteSearchHit(
                path: try stringFrom(hit, "path"),
                line: (hit["line"] as? NSNumber)?.uint64Value ?? 0,
                column: (hit["column"] as? NSNumber)?.uint64Value,
                text: try stringFrom(hit, "text")))
        default:
            return .unknown(typeName: type, id: id)
        }
    }

    private static func stringFrom(_ object: [String: Any], _ key: String) throws -> String {
        guard let value = object[key] as? String else {
            throw RemoteProtoError.malformed("missing string field \"\(key)\"")
        }
        return value
    }

    private static func decodeCapabilities(_ object: [String: Any]) throws -> RemoteCapabilities {
        func flag(_ key: String) -> Bool { (object[key] as? NSNumber)?.boolValue ?? false }
        return RemoteCapabilities(exec: flag("exec"), pty: flag("pty"), lsp: flag("lsp"),
                                  fsRead: flag("fs_read"), fsWrite: flag("fs_write"),
                                  fsWatch: flag("fs_watch"), search: flag("search"))
    }

    private static func decodeFsEntry(_ object: [String: Any]) -> RemoteFsEntry {
        RemoteFsEntry(name: object["name"] as? String ?? "",
                      path: object["path"] as? String ?? "",
                      kind: RemoteFsKind(wireValue: object["kind"] as? String ?? "other"),
                      size: (object["size"] as? NSNumber)?.uint64Value,
                      modifiedUnixSecs: (object["modified_unix_secs"] as? NSNumber)?.int64Value)
    }

    private static func decodeFsStat(_ object: [String: Any]) -> RemoteFsStat {
        RemoteFsStat(path: object["path"] as? String ?? "",
                     kind: RemoteFsKind(wireValue: object["kind"] as? String ?? "other"),
                     size: (object["size"] as? NSNumber)?.uint64Value,
                     modifiedUnixSecs: (object["modified_unix_secs"] as? NSNumber)?.int64Value,
                     readonly: (object["readonly"] as? NSNumber)?.boolValue ?? false)
    }

    private static func decodeWatchEvent(_ object: [String: Any]) throws -> RemoteWatchEvent {
        switch object["type"] as? String {
        case "created": return .created(path: try stringFrom(object, "path"))
        case "modified": return .modified(path: try stringFrom(object, "path"))
        case "removed": return .removed(path: try stringFrom(object, "path"))
        case "renamed":
            return .renamed(from: try stringFrom(object, "from"), to: try stringFrom(object, "to"))
        default:
            throw RemoteProtoError.malformed("unknown watch event type")
        }
    }
}

/// One `KEY=value` environment assignment for a spawned process,
/// mirroring the daemon's `EnvEntry`.
private struct RemoteEnvEntry: Codable {
    var key: String
    var value: String
}
