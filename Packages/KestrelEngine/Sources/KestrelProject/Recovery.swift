// Ported from core/crates/project/src/recovery.rs
import Foundation

public let ENTRY_SUFFIX = ".kestrel-recovery"
public let RECOVERY_FORMAT_VERSION: UInt32 = 3
private let FORMAT_VERSION_2: UInt32 = 2
private let LEGACY_FORMAT_VERSION: UInt32 = 1
private let SEQ_FILE = ".kestrel-seq"
public let DEFAULT_MAX_ENTRIES = 64
public let DEFAULT_MAX_TOTAL_BYTES: UInt64 = 256 * 1024 * 1024

public func contentHash(_ bytes: [UInt8]) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in bytes {
        hash ^= UInt64(b)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    return String(format: "%016llx", hash)
}

public func idForKey(_ key: String) -> String { contentHash(Array(key.utf8)) }

private func isValidId(_ id: String) -> Bool {
    guard id.utf8.count == 16 else { return false }
    return id.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
}

public enum RecoveryError: Error, Equatable {
    case io(FsError)
    case notFound(String)
    case invalidId(String)
    case invalidInput(String)
    case corrupt(path: String, detail: String)
}

public struct RecoveryConfig: Equatable, Sendable {
    public var maxEntries: Int
    public var maxTotalBytes: UInt64
    public init(
        maxEntries: Int = DEFAULT_MAX_ENTRIES, maxTotalBytes: UInt64 = DEFAULT_MAX_TOTAL_BYTES
    ) {
        self.maxEntries = maxEntries
        self.maxTotalBytes = maxTotalBytes
    }
    public static let `default` = RecoveryConfig()
}

public struct RecoveryEntry: Equatable, Sendable {
    public var id: String
    public var key: String
    public var targetPath: String
    public var savedAtMs: UInt64
    public var payloadLen: UInt64
    public var payloadHash: String
    public var savedFingerprint: String?
    public var differsFromTarget: Bool
}

struct EntryHeader: Equatable {
    var version: UInt32
    var id: String
    var key: String
    var targetPath: String
    var savedAtMs: UInt64
    var payloadLen: UInt64
    var payloadHash: String
    var savedFingerprint: String?
    var seq: UInt64 = 0
    var headerHash: String?
}

struct ParsedEntry {
    var header: EntryHeader
    var payload: [UInt8]
}

private func headerDigest(_ header: EntryHeader, includeSeq: Bool) -> String {
    var buf: [UInt8] = []
    func putLen(_ n: Int) {
        var v = UInt64(n)
        for _ in 0..<8 {
            buf.append(UInt8(v & 0xFF))
            v >>= 8
        }
    }
    func put(_ bytes: [UInt8]) {
        putLen(bytes.count)
        buf.append(contentsOf: bytes)
    }
    func putU64(_ v: UInt64) {
        var x = v
        for _ in 0..<8 {
            buf.append(UInt8(x & 0xFF))
            x >>= 8
        }
    }
    putU64(UInt64(header.version))
    put(Array(header.id.utf8))
    put(Array(header.key.utf8))
    put(Array(header.targetPath.utf8))
    putU64(header.savedAtMs)
    putU64(header.payloadLen)
    put(Array(header.payloadHash.utf8))
    if includeSeq { putU64(header.seq) }
    if let fp = header.savedFingerprint {
        buf.append(1)
        put(Array(fp.utf8))
    } else {
        buf.append(0)
    }
    return contentHash(buf)
}

private func jsonEscape(_ s: String) -> String {
    var out = "\""
    for sc in s.unicodeScalars {
        switch sc.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0..<0x20:
            out += String(format: "\\u%04x", sc.value)
        default:
            out.unicodeScalars.append(sc)
        }
    }
    return out + "\""
}

private func encodeHeader(_ header: EntryHeader) -> String {
    var parts: [String] = []
    parts.append("\"version\":\(header.version)")
    parts.append("\"id\":\(jsonEscape(header.id))")
    parts.append("\"key\":\(jsonEscape(header.key))")
    parts.append("\"target_path\":\(jsonEscape(header.targetPath))")
    parts.append("\"saved_at_ms\":\(header.savedAtMs)")
    parts.append("\"payload_len\":\(header.payloadLen)")
    parts.append("\"payload_hash\":\(jsonEscape(header.payloadHash))")
    parts.append(
        "\"saved_fingerprint\":\(header.savedFingerprint.map { jsonEscape($0) } ?? "null")")
    parts.append("\"seq\":\(header.seq)")
    if let hh = header.headerHash {
        parts.append("\"header_hash\":\(jsonEscape(hh))")
    }
    return "{" + parts.joined(separator: ",") + "}"
}

private func encodeEntry(_ headerIn: EntryHeader, payload: [UInt8]) -> [UInt8] {
    var header = headerIn
    header.headerHash = headerDigest(header, includeSeq: true)
    var out = Array(encodeHeader(header).utf8)
    out.append(0x0A)
    out.append(contentsOf: payload)
    return out
}

private func parseEntry(_ bytes: [UInt8], source: String) -> Result<ParsedEntry, RecoveryError> {
    guard let nl = bytes.firstIndex(of: 0x0A) else {
        return .failure(.corrupt(path: source, detail: "missing header newline"))
    }
    let headerBytes = Array(bytes[..<nl])
    guard let obj = try? JSONSerialization.jsonObject(with: Data(headerBytes), options: []),
        let dict = obj as? [String: Any]
    else {
        return .failure(.corrupt(path: source, detail: "invalid header JSON"))
    }
    func u64(_ key: String) -> UInt64? {
        if let n = dict[key] as? NSNumber {
            // Reject booleans and non-integers.
            return n.uint64Value
        }
        return nil
    }
    guard let versionNum = dict["version"] as? NSNumber,
        let id = dict["id"] as? String,
        let key = dict["key"] as? String,
        let targetPath = dict["target_path"] as? String,
        let savedAt = u64("saved_at_ms"),
        let payloadLen = u64("payload_len"),
        let payloadHash = dict["payload_hash"] as? String
    else {
        return .failure(.corrupt(path: source, detail: "invalid header JSON"))
    }
    if versionNum.doubleValue != Double(versionNum.uint64Value) {
        return .failure(.corrupt(path: source, detail: "invalid header JSON"))
    }
    let version = versionNum.uint32Value
    let savedFingerprint: String?
    if let raw = dict["saved_fingerprint"], !(raw is NSNull) {
        if let s = raw as? String {
            savedFingerprint = s
        } else {
            return .failure(.corrupt(path: source, detail: "invalid header JSON"))
        }
    } else {
        savedFingerprint = nil
    }
    let seq = u64("seq") ?? 0
    let headerHash = dict["header_hash"] as? String
    if let raw = dict["header_hash"], !(raw is NSNull), headerHash == nil {
        return .failure(.corrupt(path: source, detail: "invalid header JSON"))
    }
    let header = EntryHeader(
        version: version, id: id, key: key, targetPath: targetPath,
        savedAtMs: savedAt, payloadLen: payloadLen, payloadHash: payloadHash,
        savedFingerprint: savedFingerprint, seq: seq, headerHash: headerHash)
    if version != RECOVERY_FORMAT_VERSION && version != FORMAT_VERSION_2
        && version != LEGACY_FORMAT_VERSION
    {
        return .failure(.corrupt(path: source, detail: "unsupported format version \(version)"))
    }
    if !isValidId(header.id) {
        return .failure(.corrupt(path: source, detail: "header id is not a valid entry id"))
    }
    if idForKey(header.key) != header.id {
        return .failure(.corrupt(path: source, detail: "header id does not match header key"))
    }
    if version == RECOVERY_FORMAT_VERSION || version == FORMAT_VERSION_2 {
        let expected = headerDigest(header, includeSeq: version == RECOVERY_FORMAT_VERSION)
        if let hh = header.headerHash {
            if hh != expected {
                return .failure(.corrupt(path: source, detail: "header hash mismatch"))
            }
        } else {
            return .failure(.corrupt(path: source, detail: "missing header hash"))
        }
    }
    let payload = Array(bytes[(nl + 1)...])
    if UInt64(payload.count) != header.payloadLen {
        return .failure(
            .corrupt(
                path: source,
                detail: "payload length \(payload.count) does not match header \(header.payloadLen)"
            ))
    }
    if contentHash(payload) != header.payloadHash {
        return .failure(.corrupt(path: source, detail: "payload hash mismatch"))
    }
    return .success(ParsedEntry(header: header, payload: payload))
}

private func nowMs() -> UInt64 {
    let t = Date().timeIntervalSince1970
    return t <= 0 ? 0 : UInt64(t * 1000)
}

private let claimCounter = NSLock()
private var claimCounterValue: UInt64 = 0

public final class RecoveryStore {
    public let fs: Fs
    public let dir: String
    public let config: RecoveryConfig

    public init(fs: Fs, dir: String, config: RecoveryConfig = .default) {
        self.fs = fs
        self.dir = dir
        self.config = config
    }

    private func entryPath(_ id: String) -> String {
        dir.hasSuffix("/") ? dir + id + ENTRY_SUFFIX : dir + "/" + id + ENTRY_SUFFIX
    }
    private func seqPath() -> String {
        dir.hasSuffix("/") ? dir + SEQ_FILE : dir + "/" + SEQ_FILE
    }

    private func wrapIo<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let e as FsError { throw RecoveryError.io(e) }
    }

    @discardableResult
    public func save(
        key: String, targetPath: String, payload: [UInt8], savedFingerprint: String?,
        atMs: UInt64? = nil
    ) throws -> String {
        if key.isEmpty { throw RecoveryError.invalidInput("key must not be empty") }
        let id = idForKey(key)
        try wrapIo { try fs.createDirAll(dir) }
        let seq = try nextSeq()
        let header = EntryHeader(
            version: RECOVERY_FORMAT_VERSION, id: id, key: key,
            targetPath: targetPath, savedAtMs: atMs ?? nowMs(),
            payloadLen: UInt64(payload.count),
            payloadHash: contentHash(payload),
            savedFingerprint: savedFingerprint, seq: seq, headerHash: nil)
        let path = entryPath(id)
        let bytes = encodeEntry(header, payload: payload)
        try wrapIo { try fs.writeAtomic(path, bytes) }
        _ = try? fs.writeAtomic(seqPath(), Array(String(seq).utf8))
        _ = try pruneExcluding(id)
        return id
    }

    private func nextSeq() throws -> UInt64 {
        let p = seqPath()
        do {
            let bytes = try fs.read(p)
            if let s = String(bytes: bytes, encoding: .utf8),
                let last = UInt64(s.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return max(last &+ 1, 1)
            }
            return try seqAfterScan()
        } catch let e as FsError where e.kind == .notFound {
            return try seqAfterScan()
        } catch let e as FsError {
            throw RecoveryError.io(e)
        }
    }

    private func seqAfterScan() throws -> UInt64 {
        let entries = try scan()
        let maxSeq = entries.map { $0.header.seq }.max() ?? 0
        return max(maxSeq &+ 1, 1)
    }

    public func list() throws -> [RecoveryEntry] {
        try scan().map { try entryMeta($0) }
    }

    public func restore(_ id: String) throws -> [UInt8] {
        try restoreEntry(id).payload
    }

    public func restoreEntry(_ id: String) throws -> (meta: RecoveryEntry, payload: [UInt8]) {
        guard isValidId(id) else { throw RecoveryError.invalidId(id) }
        let path = entryPath(id)
        let bytes: [UInt8]
        do { bytes = try fs.read(path) } catch let e as FsError {
            if e.kind == .notFound { throw RecoveryError.notFound(id) }
            throw RecoveryError.io(e)
        }
        let parsed: ParsedEntry
        switch parseEntry(bytes, source: path) {
        case .success(let p): parsed = p
        case .failure(let e): throw e
        }
        if parsed.header.id != id {
            throw RecoveryError.corrupt(
                path: path, detail: "header id \(parsed.header.id) does not match file name \(id)")
        }
        return (try entryMeta(parsed), parsed.payload)
    }

    public func discard(_ id: String) throws {
        guard isValidId(id) else { throw RecoveryError.invalidId(id) }
        do { try fs.remove(entryPath(id)) } catch let e as FsError {
            if e.kind == .notFound { return }
            throw RecoveryError.io(e)
        }
    }

    @discardableResult
    public func prune() throws -> Int {
        try pruneExcluding(nil)
    }

    private func pruneExcluding(_ keep: String?) throws -> Int {
        var removed = 0
        while true {
            let entries = try scan()
            let total = entries.reduce(UInt64(0)) { $0 + $1.header.payloadLen }
            let overCount = entries.count > config.maxEntries
            let overBytes = total > config.maxTotalBytes
            if !overCount && !overBytes { break }
            guard let victim = entries.first(where: { $0.header.id != keep }) else { break }
            if try discardIfUnchanged(victim) {
                removed += 1
            } else {
                break
            }
        }
        return removed
    }

    func discardIfUnchanged(_ expected: ParsedEntry) throws -> Bool {
        let id = expected.header.id
        let path = entryPath(id)
        let trash = pruneTrashPath(id)
        do { try fs.rename(path, trash) } catch let e as FsError {
            if e.kind == .notFound { return false }
            throw RecoveryError.io(e)
        }
        let claimed: ParsedEntry? = {
            guard let bytes = try? fs.read(trash) else { return nil }
            if case .success(let p) = parseEntry(bytes, source: trash) { return p }
            return nil
        }()
        let unchanged =
            claimed.map { $0.header == expected.header && $0.payload == expected.payload } ?? false
        if !unchanged {
            do {
                _ = try fs.metadata(path)
                _ = try? fs.remove(trash)
            } catch let e as FsError where e.kind == .notFound {
                do { try fs.rename(trash, path) } catch let e2 as FsError {
                    throw RecoveryError.io(e2)
                }
            } catch let e as FsError {
                throw RecoveryError.io(e)
            }
            return false
        }
        do { try fs.remove(trash) } catch let e as FsError {
            if e.kind == .notFound { return true }
            throw RecoveryError.io(e)
        }
        return true
    }

    private func pruneTrashPath(_ id: String) -> String {
        claimCounter.lock()
        claimCounterValue &+= 1
        let n = claimCounterValue
        claimCounter.unlock()
        let name = ".kestrel-prune-\(getpid())-\(n)-\(id)"
        return dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    @discardableResult
    public func pruneClean(targetPath: String, targetBytes: [UInt8]) throws -> Int {
        let entries = try scan()
        var removed = 0
        for parsed in entries
        where parsed.header.targetPath == targetPath && parsed.payload == targetBytes {
            if try discardIfUnchanged(parsed) { removed += 1 }
        }
        return removed
    }

    func scan() throws -> [ParsedEntry] {
        let dirEntries: [FsDirEntry]
        do { dirEntries = try fs.readDir(dir) } catch let e as FsError {
            if e.kind == .notFound { return [] }
            throw RecoveryError.io(e)
        } catch { throw error }
        var parsed: [ParsedEntry] = []
        for entry in dirEntries {
            if entry.isDir { continue }
            guard entry.name.hasSuffix(ENTRY_SUFFIX) else { continue }
            let id = String(entry.name.dropLast(ENTRY_SUFFIX.count))
            guard isValidId(id) else { continue }
            guard let bytes = try? fs.read(entry.path) else { continue }
            if case .success(let p) = parseEntry(bytes, source: entry.path), p.header.id == id {
                parsed.append(p)
            }
        }
        parsed.sort { a, b in
            if a.header.seq != b.header.seq { return a.header.seq < b.header.seq }
            if a.header.savedAtMs != b.header.savedAtMs {
                return a.header.savedAtMs < b.header.savedAtMs
            }
            return a.header.id < b.header.id
        }
        return parsed
    }

    private func entryMeta(_ parsed: ParsedEntry) throws -> RecoveryEntry {
        let h = parsed.header
        let differs: Bool
        if h.targetPath.isEmpty {
            differs = !parsed.payload.isEmpty
        } else {
            do {
                let target = try fs.read(h.targetPath)
                differs = target != parsed.payload
            } catch let e as FsError where e.kind == .notFound {
                differs = !parsed.payload.isEmpty
            } catch {
                differs = true
            }
        }
        return RecoveryEntry(
            id: h.id, key: h.key, targetPath: h.targetPath,
            savedAtMs: h.savedAtMs, payloadLen: h.payloadLen,
            payloadHash: h.payloadHash, savedFingerprint: h.savedFingerprint,
            differsFromTarget: differs)
    }
}
