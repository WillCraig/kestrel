// Daemon filesystem pure pieces: root confinement with symlink-aware
// component walking, read-slice UTF-8 boundary handling, watch-event
// translation, error mapping and client-side lexical confinement.
// Filesystem I/O handlers (read/write/watch/search) and the RemoteFs
// transport are separate slices; the stateless request routing answers
// NotImplemented.
// Ported from core/crates/remote/src/fs.rs.
import Foundation
import KestrelProject
import KestrelRemoteProto

/// Largest single read slice a daemon will frame for one `FsRead`.
public let maxReadSlice = 8 * 1024 * 1024

/// Chunk size the remote client reads files in.
public let remoteReadChunk = 1024 * 1024

/// File-name prefix of the daemon's atomic-write temp files.
public let atomicTempPrefix = ".kestrel-tmp-"

/// Error thrown by daemon filesystem pure helpers: the wire code plus the
/// human message.
public struct DaemonFsError: Error, Equatable, Sendable, CustomStringConvertible {
    public let code: ErrorCode
    public let message: String

    public init(code: ErrorCode, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}

/// Builds a unique sibling temp file name for the daemon's atomic writes,
/// truncated so the whole name stays within 200 bytes (at a UTF-8 char
/// boundary).
public func atomicTempName(
    fileName: String, pid: Int32 = getpid(), counter: UInt64
) -> String {
    let name = "\(atomicTempPrefix)\(pid)-\(counter)-\(fileName)"
    let bytes = Array(name.utf8)
    if bytes.count <= 200 { return name }
    var end = 200
    while end > 0 && end < bytes.count && (bytes[end] & 0xC0) == 0x80 {
        end -= 1
    }
    return String(decoding: bytes[0..<end], as: UTF8.self)
}

/// Whether `path`'s final component is one of the daemon's own atomic-save
/// temp files.
public func isTempName(_ path: String) -> Bool {
    let comps = splitRawComponents(path)
    guard let last = comps.last else { return false }
    return last.hasPrefix(atomicTempPrefix)
}

/// Lexically normalises an absolute path: `.` dropped, `..` pops one
/// component (clamped at the filesystem root). No filesystem access.
public func normalizeAbsolute(_ path: String) -> String {
    var out: [String] = []
    for component in splitRawComponents(path) {
        switch component {
        case ".":
            continue
        case "..":
            if !out.isEmpty { out.removeLast() }
        default:
            out.append(component)
        }
    }
    return "/" + out.joined(separator: "/")
}

/// Canonical form of `path`: its longest existing ancestor canonicalised,
/// with the nonexistent suffix re-appended. `nil` only if no ancestor
/// canonicalises at all.
public func canonicalForm(_ path: String) -> String? {
    var ancestor = path
    var suffix: [String] = []
    while true {
        if let canonical = realpathString(ancestor) {
            var resolved = canonical
            for part in suffix.reversed() {
                resolved = pathJoin(resolved, part)
            }
            return resolved
        }
        let comps = splitRawComponents(ancestor)
        guard let last = comps.last else { return nil }
        suffix.append(last)
        let parent = pathParent(ancestor)
        if parent == ancestor || parent.isEmpty { return nil }
        ancestor = parent
    }
}

/// One component-walked resolution: the lexical spelling alongside the real
/// path (existing symlink prefixes canonicalised as walked).
struct WalkedPath {
    var lexical: String
    var real: String
    var diverged: Bool
    var throughDanglingSymlink: Bool
    var throughNonDirSymlink: Bool

    func returnPath() -> String {
        diverged ? real : lexical
    }
}

/// Walks `raw`'s components from `start` (a root, or `/` for absolute
/// paths), tracking lexical and real paths in parallel with OS symlink
/// traversal semantics.
func walkComponents(start: String, raw: String) -> WalkedPath {
    var walked = WalkedPath(
        lexical: start,
        real: realpathString(start) ?? start,
        diverged: false,
        throughDanglingSymlink: false,
        throughNonDirSymlink: false)
    var lastWasDirSymlink = false
    var lastWasFileSymlink = false
    var throughDanglingSymlink = false

    for component in splitRawComponents(raw) {
        if throughDanglingSymlink {
            walked.throughDanglingSymlink = true
            break
        }
        if lastWasFileSymlink {
            walked.throughNonDirSymlink = true
            break
        }
        switch component {
        case ".":
            // A `.` component pops nothing on the OS, so it must not clear
            // the symlink flags (#831).
            continue
        case "..":
            if lastWasDirSymlink { walked.diverged = true }
            lastWasDirSymlink = false
            lastWasFileSymlink = false
            walked.lexical = pathParent(walked.lexical)
            walked.real = pathParent(walked.real)
        default:
            walked.lexical = pathJoin(walked.lexical, component)
            walked.real = pathJoin(walked.real, component)
            lastWasDirSymlink = false
            lastWasFileSymlink = false
            if isSymlink(walked.real) {
                if let canonical = realpathString(walked.real) {
                    if isDirectory(canonical) {
                        walked.real = canonical
                        lastWasDirSymlink = true
                    } else {
                        lastWasFileSymlink = true
                    }
                } else {
                    throughDanglingSymlink = true
                }
            }
        }
    }
    return walked
}

/// Resolves `rawPath` against canonical `roots` (see `DaemonFs::resolve`):
/// lexical candidate returned when it still denotes the same file, real
/// walked path once a `..` pops a symlink, and NotFound for traversal
/// through a dangling or non-directory symlink.
public func resolveInRoots(roots: [String], rawPath: String) throws -> String {
    if rawPath.isEmpty {
        throw DaemonFsError(code: .invalidInput, message: "path is empty")
    }
    let absolute = rawPath.hasPrefix("/")
    let danglingError = DaemonFsError(
        code: .notFound, message: "path traverses a dangling symlink: \(rawPath)")
    let nonDirError = DaemonFsError(
        code: .notFound, message: "path traverses a symlinked file: \(rawPath)")

    var candidates: [String] = []
    var lexicallyInside = false

    if absolute {
        let walked = walkComponents(start: "/", raw: rawPath)
        if walked.throughDanglingSymlink { throw danglingError }
        if walked.throughNonDirSymlink { throw nonDirError }
        lexicallyInside = roots.contains(where: { isPathWithin(walked.lexical, root: $0) })
        candidates.append(walked.returnPath())
    } else {
        var traversedDangling = false
        var traversedNonDir = false
        for root in roots {
            let walked = walkComponents(start: root, raw: rawPath)
            if walked.throughDanglingSymlink {
                traversedDangling = true
                continue
            }
            if walked.throughNonDirSymlink {
                traversedNonDir = true
                continue
            }
            if isPathWithin(walked.lexical, root: root) {
                lexicallyInside = true
            }
            let candidate = walked.returnPath()
            if isPathWithin(candidate, root: root)
                || isPathWithin(walked.lexical, root: root)
            {
                candidates.append(candidate)
            }
        }
        if candidates.isEmpty {
            if traversedDangling { throw danglingError }
            if traversedNonDir { throw nonDirError }
            throw DaemonFsError(
                code: .forbidden,
                message: "path is outside the configured roots: \(rawPath)")
        }
    }

    var fallback: String?
    for candidate in candidates {
        let inside = canonicalForm(candidate).map { canonical in
            roots.contains(where: { isPathWithin(canonical, root: $0) })
        } ?? false
        if !inside { continue }
        if lstatExists(candidate) {
            return candidate
        }
        if fallback == nil { fallback = candidate }
    }
    if let fallback { return fallback }
    if lexicallyInside {
        throw DaemonFsError(
            code: .forbidden,
            message: "path escapes the configured roots via a symlink: \(rawPath)")
    }
    throw DaemonFsError(
        code: .forbidden,
        message: "path is outside the configured roots: \(rawPath)")
}

/// Daemon-side filesystem path resolver rooted at canonical directories.
public struct DaemonFsResolver: Sendable {
    public let roots: [String]

    /// Creates a resolver rooted at `roots`. Every root must exist and is
    /// canonicalised; at least one root is required.
    public init(roots: [String]) throws {
        var canonicalRoots: [String] = []
        for root in roots {
            guard let canonical = realpathString(root) else {
                throw DaemonFsError(
                    code: .invalidInput, message: "root does not exist: \(root)")
            }
            if !canonicalRoots.contains(canonical) {
                canonicalRoots.append(canonical)
            }
        }
        if canonicalRoots.isEmpty {
            throw DaemonFsError(
                code: .invalidInput, message: "at least one filesystem root is required")
        }
        self.roots = canonicalRoots
    }

    /// Resolves a client-supplied path against the configured roots.
    public func resolve(_ rawPath: String) throws -> String {
        try resolveInRoots(roots: roots, rawPath: rawPath)
    }
}

/// Coarse I/O error kinds for the protocol-v2 mutation mapping.
public enum IoErrorKind: String, Equatable, Sendable {
    case notFound
    case permissionDenied
    case alreadyExists
    case isADirectory
    case notADirectory
    case directoryNotEmpty
    case invalidInput
    case other
}

/// Maps an I/O error kind onto the closest protocol-v1 error code.
public func ioErrorCode(_ kind: IoErrorKind) -> ErrorCode {
    switch kind {
    case .notFound: return .notFound
    case .permissionDenied: return .forbidden
    case .invalidInput: return .invalidInput
    default: return .io
    }
}

/// Maps an I/O error from a protocol-v2 mutation onto its `(code, message)`
/// pair: permission failures keep precise `PermissionDenied`, and
/// directory-shaped kinds become `InvalidInput` with canonical phrasing.
public func ioErrorPartsV2(
    kind: IoErrorKind, message: String
) -> (code: ErrorCode, message: String) {
    switch kind {
    case .notFound:
        return (.notFound, message)
    case .permissionDenied:
        return (.permissionDenied, "permission denied: \(message)")
    case .alreadyExists:
        return (.alreadyExists, "already exists: \(message)")
    case .isADirectory:
        return (.invalidInput, "path is a directory")
    case .notADirectory:
        return (.invalidInput, "path is not a directory")
    case .directoryNotEmpty:
        return (.invalidInput, "directory is not empty")
    case .invalidInput:
        return (.invalidInput, message)
    case .other:
        return (.io, message)
    }
}

/// Maps a daemon `Error` response onto the `KestrelProject.FsError`
/// taxonomy.
public func mapDaemonError(code: ErrorCode, message: String, path: String) -> FsError {
    let kind: FsErrorKind
    switch code {
    case .notFound:
        kind = .notFound
    case .forbidden where message.contains("read-only"):
        kind = .permissionDenied
    case .forbidden:
        kind = .outsideRoot
    case .alreadyExists:
        kind = .alreadyExists
    case .permissionDenied:
        kind = .permissionDenied
    case .invalidInput:
        if message.contains("not empty") {
            kind = .directoryNotEmpty
        } else if message.contains("is a directory") {
            kind = .isDirectory
        } else if message.contains("not a directory") {
            kind = .notADirectory
        } else if message.contains("UTF-8") {
            kind = .invalidData
        } else {
            kind = .invalidPath
        }
    default:
        kind = .other
    }
    return FsError(kind: kind, path: path, message: message)
}

/// Translates one protocol watch event into the project Fs event
/// vocabulary. A rename surfaces as removed + created.
public func projectWatchEvents(event: KestrelRemoteProto.WatchEvent) -> [KestrelProject.WatchEvent] {
    switch event {
    case .created(let path):
        return [KestrelProject.WatchEvent(kind: .created, path: path)]
    case .modified(let path):
        return [KestrelProject.WatchEvent(kind: .modified, path: path)]
    case .removed(let path):
        return [KestrelProject.WatchEvent(kind: .removed, path: path)]
    case .renamed(let from, let to):
        return [
            KestrelProject.WatchEvent(kind: .removed, path: from),
            KestrelProject.WatchEvent(kind: .created, path: to),
        ]
    }
}

/// Client-side lexical confinement of a caller path under the daemon root.
/// The path is sent to the daemon **unnormalised** (a `..` after a symlink
/// must reach the daemon intact); the daemon re-checks real containment.
public func remoteWirePath(root: String, path: String) throws -> String {
    if path.isEmpty {
        throw FsError(kind: .invalidPath, path: path, message: "path is empty")
    }
    let joined = path.hasPrefix("/") ? path : pathJoin(root, path)
    let normalized = normalizeAbsolute(joined)
    let rootComps = splitRawComponents(root)
    let normalizedComps = splitRawComponents(normalized)
    let within = normalizedComps.count >= rootComps.count
        && zip(normalizedComps, rootComps).allSatisfy { $0 == $1 }
    if !within {
        throw FsError(kind: .outsideRoot, path: path, message: "path escapes the remote root")
    }
    return joined
}

/// Scans UTF-8 bytes, returning the prefix length of valid text and either
/// the length of the invalid sequence at that point or `nil` when the input
/// ends inside a still-valid multi-byte prefix.
private func scanUTF8Prefix(_ bytes: [UInt8]) -> (validUpTo: Int, errorLen: Int?) {
    var i = 0
    let n = bytes.count
    while i < n {
        let b = bytes[i]
        if b < 0x80 {
            i += 1
            continue
        }
        var needed = 0
        var secondMin: UInt8 = 0x80
        var secondMax: UInt8 = 0xBF
        switch b {
        case 0xC2...0xDF:
            needed = 1
        case 0xE0:
            needed = 2
            secondMin = 0xA0
        case 0xE1...0xEC, 0xEE...0xEF:
            needed = 2
        case 0xED:
            needed = 2
            secondMax = 0x9F
        case 0xF0:
            needed = 3
            secondMin = 0x90
        case 0xF1...0xF3:
            needed = 3
        case 0xF4:
            needed = 3
            secondMax = 0x8F
        default:
            return (i, 1)
        }
        var consumed = 1
        while consumed <= needed && i + consumed < n {
            let next = bytes[i + consumed]
            if consumed == 1 {
                if next < secondMin || next > secondMax {
                    return (i, consumed)
                }
            } else if next < 0x80 || next > 0xBF {
                return (i, consumed)
            }
            consumed += 1
        }
        if consumed <= needed {
            return (i, nil)
        }
        i += needed + 1
    }
    return (n, nil)
}

/// Serves one `FsRead` slice from in-memory file bytes with the daemon's
/// UTF-8 boundary rules: skips a leading partial character, shrinks a
/// trailing partial character, rejects invalid UTF-8, and errors when a
/// non-EOF window contains no complete character.
public func daemonReadSlice(
    fileBytes: [UInt8],
    rawPath: String,
    offset: UInt64,
    maxBytes: UInt64?
) throws -> (data: String, eof: Bool) {
    let fileLen = fileBytes.count
    let requestedStart: Int
    if offset >= UInt64(fileLen) {
        requestedStart = fileLen
    } else {
        requestedStart = Int(offset)
    }
    let requestedEnd: Int
    if let maxBytes {
        let (sum, overflow) = requestedStart.addingReportingOverflow(
            Int(min(maxBytes, UInt64(Int.max))))
        requestedEnd = overflow ? fileLen : min(sum, fileLen)
    } else {
        requestedEnd = fileLen
    }
    let windowLen = requestedEnd - requestedStart
    if windowLen > maxReadSlice {
        throw DaemonFsError(
            code: .invalidInput,
            message: "read slice of \(windowLen) bytes is too large; chunk with offset/max_bytes")
    }
    let window = Array(fileBytes[requestedStart..<requestedEnd])
    var leadingSkip = 0
    while leadingSkip < window.count && (window[leadingSkip] & 0xC0) == 0x80 {
        leadingSkip += 1
    }
    let slice = Array(window[leadingSkip...])
    let (validUpTo, errorLen) = scanUTF8Prefix(slice)
    let data: String
    if errorLen == nil {
        data = String(decoding: slice[0..<validUpTo], as: UTF8.self)
    } else if validUpTo == slice.count {
        data = String(decoding: slice, as: UTF8.self)
    } else {
        throw DaemonFsError(
            code: .invalidInput,
            message: "file is not valid UTF-8 (protocol v1 carries text only): \(rawPath)")
    }
    let servedEnd = requestedStart + leadingSkip + data.utf8.count
    if data.isEmpty && servedEnd < fileLen {
        throw DaemonFsError(
            code: .invalidInput,
            message: "read window at offset \(requestedStart) contains no complete character; increase max_bytes: \(rawPath)")
    }
    return (data, servedEnd == fileLen)
}

// MARK: - Watch translation

/// Raw host watch-event kind, decoupled from the OS watcher.
public enum RawWatchEventKind: Equatable, Sendable {
    case create
    case modify
    case remove
    case renameBoth
    case renameTo
    case renameFrom
    case access
    case any
}

/// Raw host watch event with absolute paths as reported by the OS watcher.
public struct RawWatchEvent: Equatable, Sendable {
    public var kind: RawWatchEventKind
    public var paths: [String]

    public init(kind: RawWatchEventKind, paths: [String]) {
        self.kind = kind
        self.paths = paths
    }
}

/// Lexical and canonical spellings of one watched path.
public struct RemoteWatchPaths: Equatable, Sendable {
    public var lexical: String
    public var canonical: String

    public init(lexical: String, canonical: String) {
        self.lexical = lexical
        self.canonical = canonical
    }

    public static func same(_ path: String) -> RemoteWatchPaths {
        RemoteWatchPaths(lexical: path, canonical: path)
    }

    /// Maps an OS-reported path onto the client's lexical spelling, or
    /// `nil` if it is outside the watched tree or an atomic-save temp file.
    public func map(_ path: String) -> String? {
        if isTempName(path) { return nil }
        if isPathWithin(path, root: lexical) { return path }
        guard let rest = relativeComponents(of: path, under: canonical) else { return nil }
        var out = lexical
        for component in rest { out = pathJoin(out, component) }
        return out
    }

    /// Client-visible lexical path when `path` lies inside the watched tree
    /// (respecting `recursive`).
    public func eventPath(_ path: String, recursive: Bool) -> String? {
        guard let mapped = map(path) else { return nil }
        if recursive { return mapped }
        if mapped == lexical || pathParent(mapped) == lexical { return mapped }
        return nil
    }
}

/// Translates one raw watcher event into zero or more protocol frames.
public func translateWatchEvent(
    _ event: RawWatchEvent,
    id: UInt64,
    watchPaths: RemoteWatchPaths,
    recursive: Bool
) -> [Response] {
    func inside(_ path: String) -> String? {
        watchPaths.eventPath(path, recursive: recursive)
    }
    func frame(_ event: KestrelRemoteProto.WatchEvent) -> Response {
        .fsWatchEvent(id: id, event: event)
    }

    if event.kind == .renameBoth, event.paths.count >= 2 {
        let from = inside(event.paths[0])
        let to = inside(event.paths[1])
        switch (from, to) {
        case (let from?, let to?):
            return [frame(.renamed(from: from, to: to))]
        case (let from?, nil):
            return [frame(.removed(path: from))]
        case (nil, let to?):
            return [frame(.created(path: to))]
        case (nil, nil):
            return []
        }
    }

    switch event.kind {
    case .create, .renameTo:
        return event.paths.compactMap(inside).map { frame(.created(path: $0)) }
    case .remove, .renameFrom:
        return event.paths.compactMap(inside).map { frame(.removed(path: $0)) }
    case .modify, .any:
        return event.paths.compactMap(inside).map { frame(.modified(path: $0)) }
    case .renameBoth, .access:
        return []
    }
}
