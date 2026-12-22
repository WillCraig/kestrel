// Ported from core/crates/project/src/fs.rs (Swift synchronous Fs abstraction).
import Foundation
import Darwin

public enum FsErrorKind: String, Equatable, Sendable {
    case notFound, permissionDenied, alreadyExists, invalidPath, outsideRoot
    case isDirectory, notADirectory, directoryNotEmpty, invalidData, other
}

public struct FsError: Error, Equatable, CustomStringConvertible {
    public let kind: FsErrorKind
    public let path: String?
    public let message: String
    public init(kind: FsErrorKind, path: String? = nil, message: String) {
        self.kind = kind; self.path = path; self.message = message
    }
    public var description: String {
        if let p = path { return "\(p): \(message) (\(kind))" }
        return "\(message) (\(kind))"
    }
}

public struct FsMetadata: Equatable, Sendable {
    public var len: UInt64
    public var isDir: Bool
    public var isFile: Bool
    public var modified: Date?
    public var permissions: UInt32
}

public struct FsDirEntry: Equatable, Sendable {
    public var path: String
    public var name: String
    public var isDir: Bool
}

public enum WatchEventKind: Equatable, Sendable { case created, modified, removed }

public struct WatchEvent: Equatable, Sendable {
    public var kind: WatchEventKind
    public var path: String
    public init(kind: WatchEventKind, path: String) { self.kind = kind; self.path = path }
}

public enum FsLineEnding: Equatable, Sendable { case lf, crlf, cr, mixed, none }

public func detectLineEnding(_ data: [UInt8]) -> FsLineEnding {
    var lf = 0, crlf = 0, cr = 0
    var i = 0
    while i < data.count {
        let b = data[i]
        if b == 0x0D && i + 1 < data.count && data[i + 1] == 0x0A {
            crlf += 1; i += 2
        } else if b == 0x0D {
            cr += 1; i += 1
        } else if b == 0x0A {
            lf += 1; i += 1
        } else {
            i += 1
        }
    }
    let kinds = (lf > 0 ? 1 : 0) + (crlf > 0 ? 1 : 0) + (cr > 0 ? 1 : 0)
    if kinds == 0 { return .none }
    if kinds > 1 { return .mixed }
    if crlf > 0 { return .crlf }
    if cr > 0 { return .cr }
    return .lf
}

public func convertLineEndings(_ data: [UInt8], target: FsLineEnding) -> [UInt8] {
    let replacement: [UInt8]
    switch target {
    case .lf: replacement = [0x0A]
    case .crlf: replacement = [0x0D, 0x0A]
    case .cr: replacement = [0x0D]
    case .mixed, .none: return data
    }
    var out: [UInt8] = []
    out.reserveCapacity(data.count)
    var i = 0
    while i < data.count {
        let b = data[i]
        if b == 0x0D && i + 1 < data.count && data[i + 1] == 0x0A {
            out.append(contentsOf: replacement); i += 2
        } else if b == 0x0D || b == 0x0A {
            out.append(contentsOf: replacement); i += 1
        } else {
            out.append(b); i += 1
        }
    }
    return out
}

/// Synchronous filesystem abstraction (Swift port of the async Rust Fs trait).
public protocol Fs: AnyObject {
    func read(_ path: String) throws -> [UInt8]
    func writeAtomic(_ path: String, _ data: [UInt8]) throws
    func metadata(_ path: String) throws -> FsMetadata
    func readDir(_ path: String) throws -> [FsDirEntry]
    func createDirAll(_ path: String) throws
    func rename(_ from: String, _ to: String) throws
    func remove(_ path: String) throws
    func watch(_ path: String) throws -> WatchStream
}

public extension Fs {
    func exists(_ path: String) -> Bool {
        (try? metadata(path)) != nil
    }
    func readString(_ path: String) throws -> String {
        let bytes = try read(path)
        guard let s = String(bytes: bytes, encoding: .utf8) else {
            throw FsError(kind: .invalidData, path: path, message: "invalid UTF-8")
        }
        return s
    }
}

// MARK: - WatchStream

public final class WatchStream {
    private let lock = NSLock()
    private var events: [WatchEvent] = []
    private var onClose: (() -> Void)?
    private var closed = false

    public init(onClose: (() -> Void)? = nil) { self.onClose = onClose }
    deinit { close() }

    public func push(_ event: WatchEvent) {
        lock.lock()
        if !closed { events.append(event) }
        lock.unlock()
    }
    public func tryNext() -> WatchEvent? {
        lock.lock(); defer { lock.unlock() }
        if events.isEmpty { return nil }
        return events.removeFirst()
    }
    public func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let handler = onClose
        onClose = nil
        lock.unlock()
        handler?()
    }
}

// MARK: - FakeFs

private final class FakeNode {
    enum Kind {
        case file([UInt8])
        case dir([String: FakeNode])
    }
    var kind: Kind
    var mode: UInt32
    var mtime: UInt64
    init(kind: Kind, mode: UInt32, mtime: UInt64) {
        self.kind = kind; self.mode = mode; self.mtime = mtime
    }
}

private struct FakeWatcher {
    var comps: [String]
    var stream: WatchStream
}

/// Deterministic in-memory filesystem for tests.
public final class FakeFs: Fs {
    private let lock = NSRecursiveLock()
    private var root: FakeNode
    private var tick: UInt64 = 0
    private var nextWatcher: UInt64 = 1
    private var watchers: [UInt64: FakeWatcher] = [:]
    public init() {
        root = FakeNode(kind: .dir([:]), mode: 0o755, mtime: 0)
    }

    private func components(_ path: String, mustNotEscape: Bool = true) throws -> [String] {
        var comps: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            let c = String(raw)
            if c == "." { continue }
            if c == ".." {
                if comps.popLast() == nil {
                    throw FsError(kind: .outsideRoot, path: path, message: "path escapes the filesystem root")
                }
            } else {
                comps.append(c)
            }
        }
        return comps
    }

    private func virtualPath(_ comps: [String]) -> String {
        "/" + comps.joined(separator: "/")
    }

    private func node(at comps: [String]) -> FakeNode? {
        var node = root
        for c in comps {
            guard case let .dir(children) = node.kind, let next = children[c] else { return nil }
            node = next
        }
        return node
    }

    private func traversesFile(_ comps: [String]) -> Bool {
        var node = root
        for c in comps {
            switch node.kind {
            case let .dir(children):
                guard let next = children[c] else { return false }
                node = next
            case .file:
                return true
            }
        }
        return false
    }

    private func bump(_ node: FakeNode) {
        tick &+= 1
        node.mtime = tick
    }

    private func emit(_ kind: WatchEventKind, _ comps: [String]) {
        let event = WatchEvent(kind: kind, path: virtualPath(comps))
        for (_, w) in watchers {
            let a = w.comps, b = comps
            let related = zip(a, b).allSatisfy { $0 == $1 }
            if related { w.stream.push(event) }
        }
    }

    private func createDirs(_ comps: [String], from start: Int = 0, prefix: [String] = []) throws -> FakeNode {
        var node = root
        var current: [String] = []
        for (i, c) in comps.enumerated() {
            current.append(c)
            guard case var .dir(children) = node.kind else {
                throw FsError(kind: .notADirectory, path: virtualPath(current), message: "not a directory")
            }
            if let existing = children[c] {
                if case .file = existing.kind {
                    throw FsError(kind: .notADirectory, path: virtualPath(current), message: "not a directory")
                }
                node = existing
                continue
            }
            let child = FakeNode(kind: .dir([:]), mode: 0o755, mtime: tick)
            children[c] = child
            node.kind = .dir(children)
            bump(node)
            if i >= start { emit(.created, current) }
            node = child
        }
        return node
    }

    private func metadata(node: FakeNode) -> FsMetadata {
        switch node.kind {
        case let .file(data):
            return FsMetadata(len: UInt64(data.count), isDir: false, isFile: true,
                              modified: Date(timeIntervalSince1970: Double(node.mtime)), permissions: node.mode)
        case .dir:
            return FsMetadata(len: 0, isDir: true, isFile: false,
                              modified: Date(timeIntervalSince1970: Double(node.mtime)), permissions: node.mode)
        }
    }

    public func read(_ path: String) throws -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        if traversesFile(comps) {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        guard let n = node(at: comps) else {
            throw FsError(kind: .notFound, path: path, message: "not found")
        }
        switch n.kind {
        case let .file(data): return data
        case .dir: throw FsError(kind: .isDirectory, path: path, message: "is a directory")
        }
    }

    public func writeAtomic(_ path: String, _ data: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        if traversesFile(comps) {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        guard !comps.isEmpty else {
            throw FsError(kind: .isDirectory, path: path, message: "path is the root directory")
        }
        guard let parent = node(at: Array(comps.dropLast())) else {
            throw FsError(kind: .notFound, path: path, message: "parent not found")
        }
        guard case var .dir(children) = parent.kind else {
            throw FsError(kind: .notADirectory, path: path, message: "parent is not a directory")
        }
        let name = comps.last!
        var mode: UInt32 = 0o644
        if let existing = children[name] {
            switch existing.kind {
            case .dir:
                throw FsError(kind: .isDirectory, path: path, message: "path is a directory")
            case .file:
                if existing.mode & 0o222 == 0 {
                    throw FsError(kind: .permissionDenied, path: path, message: "path is a read-only file")
                }
                mode = existing.mode
            }
            emit(.modified, comps)
        } else {
            emit(.created, comps)
        }
        let created = FakeNode(kind: .file(data), mode: mode, mtime: 0)
        bump(created)
        children[name] = created
        parent.kind = .dir(children)
        bump(parent)
    }

    public func metadata(_ path: String) throws -> FsMetadata {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        if traversesFile(comps) {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        guard let n = node(at: comps) else {
            throw FsError(kind: .notFound, path: path, message: "not found")
        }
        return metadata(node: n)
    }

    public func readDir(_ path: String) throws -> [FsDirEntry] {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        if traversesFile(comps) {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        guard let n = node(at: comps) else {
            throw FsError(kind: .notFound, path: path, message: "not found")
        }
        guard case let .dir(children) = n.kind else {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        var out: [FsDirEntry] = []
        for name in children.keys.sorted() {
            let child = children[name]!
            var isDir = false
            if case .dir = child.kind { isDir = true }
            out.append(FsDirEntry(path: virtualPath(comps + [name]), name: name, isDir: isDir))
        }
        return out
    }

    public func createDirAll(_ path: String) throws {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        _ = try createDirs(comps)
    }

    public func rename(_ from: String, _ to: String) throws {
        lock.lock(); defer { lock.unlock() }
        let fromComps = try components(from)
        let toComps = try components(to)
        guard !fromComps.isEmpty, !toComps.isEmpty else {
            throw FsError(kind: .invalidPath, path: from, message: "cannot rename the root directory")
        }
        if traversesFile(fromComps) || traversesFile(toComps) {
            throw FsError(kind: .notADirectory, path: from, message: "not a directory")
        }
        if fromComps == toComps {
            if node(at: fromComps) == nil { throw FsError(kind: .notFound, path: from, message: "not found") }
            return
        }
        // Moving directory into own subtree.
        if toComps.count > fromComps.count && Array(toComps.prefix(fromComps.count)) == fromComps {
            throw FsError(kind: .invalidPath, path: from, message: "cannot move a directory into its own subtree")
        }
        guard let fromParent = node(at: Array(fromComps.dropLast())) else {
            throw FsError(kind: .notFound, path: from, message: "source parent not found")
        }
        guard case var .dir(fromChildren) = fromParent.kind, let moved = fromChildren[fromComps.last!] else {
            throw FsError(kind: .notFound, path: from, message: "not found")
        }
        guard let toParent = node(at: Array(toComps.dropLast())) else {
            throw FsError(kind: .notFound, path: to, message: "destination parent not found")
        }
        guard case var .dir(toChildren) = toParent.kind else {
            throw FsError(kind: .notADirectory, path: to, message: "destination parent not a directory")
        }
        fromChildren.removeValue(forKey: fromComps.last!)
        fromParent.kind = .dir(fromChildren)
        bump(fromParent)
        emit(.removed, fromComps)
        if toParent === fromParent {
            // Same parent: re-read dictionary after removal.
            if case let .dir(updated) = toParent.kind { toChildren = updated }
        }
        toChildren[toComps.last!] = moved
        toParent.kind = .dir(toChildren)
        bump(toParent)
        emit(.created, toComps)
    }

    public func remove(_ path: String) throws {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        guard !comps.isEmpty else {
            throw FsError(kind: .invalidPath, path: path, message: "cannot remove the root directory")
        }
        if traversesFile(comps) {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        guard let parent = node(at: Array(comps.dropLast())) else {
            throw FsError(kind: .notFound, path: path, message: "not found")
        }
        guard case var .dir(children) = parent.kind, let victim = children[comps.last!] else {
            throw FsError(kind: .notFound, path: path, message: "not found")
        }
        if case let .dir(sub) = victim.kind, !sub.isEmpty {
            throw FsError(kind: .directoryNotEmpty, path: path, message: "directory not empty")
        }
        children.removeValue(forKey: comps.last!)
        parent.kind = .dir(children)
        bump(parent)
        emit(.removed, comps)
    }

    public func watch(_ path: String) throws -> WatchStream {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        let id = nextWatcher
        nextWatcher += 1
        let stream = WatchStream { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.watchers.removeValue(forKey: id)
            self.lock.unlock()
        }
        watchers[id] = FakeWatcher(comps: comps, stream: stream)
        return stream
    }

    /// Test helpers mirroring Rust FakeFs mutation conveniences.
    public func setMode(_ path: String, _ mode: UInt32) throws {
        lock.lock(); defer { lock.unlock() }
        let comps = try components(path)
        guard let n = node(at: comps) else { throw FsError(kind: .notFound, path: path, message: "not found") }
        n.mode = mode
    }
    public func nodeCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        var count = 0
        func walk(_ n: FakeNode) {
            count += 1
            if case let .dir(children) = n.kind { children.values.forEach(walk) }
        }
        walk(root)
        return count
    }
}

// MARK: - LocalFs

public final class LocalFs: Fs {
    public let root: String
    private let fm = FileManager.default

    public init(root: String) throws {
        // Canonicalize root.
        let url = URL(fileURLWithPath: root)
        var resolved = url
        if fm.fileExists(atPath: root) {
            resolved = url.resolvingSymlinksInPath()
        }
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: resolved.path, isDirectory: &isDir) {
            throw FsError(kind: .notFound, path: root, message: "root not found")
        }
        if !isDir.boolValue {
            throw FsError(kind: .notADirectory, path: root, message: "root is not a directory")
        }
        self.root = resolved.path.hasSuffix("/") && resolved.path.count > 1 ? String(resolved.path.dropLast()) : resolved.path
    }

    private func mapError(_ error: Error, path: String) -> FsError {
        let ns = error as NSError
        let kind: FsErrorKind
        switch ns.code {
        case NSFileReadNoSuchFileError, NSFileNoSuchFileError: kind = .notFound
        case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: kind = .permissionDenied
        case NSFileWriteFileExistsError: kind = .alreadyExists
        case NSFileReadUnknownError where ns.code == 1: kind = .permissionDenied
        default: kind = .other
        }
        return FsError(kind: kind, path: path, message: ns.localizedDescription)
    }

    /// Resolves a path under the canonical root, canonicalizing existing prefixes
    /// and rejecting symlink/`..` escapes (issue #511).
    func resolve(_ path: String, followFinal: Bool = true) throws -> String {
        let joined: String
        if path.hasPrefix("/") { joined = path } else { joined = root + "/" + path }
        var cur = ""
        var throughDangling = false
        for raw in joined.split(separator: "/", omittingEmptySubsequences: true) {
            let comp = String(raw)
            if throughDangling {
                throw FsError(kind: .notFound, path: path, message: "path traverses a dangling symlink")
            }
            if comp == "." { continue }
            if comp == ".." {
                if !cur.isEmpty && cur != "/" {
                    let parent = (cur as NSString).deletingLastPathComponent
                    cur = parent.isEmpty ? "/" : parent
                }
                continue
            }
            let candidate = cur == "/" ? "/" + comp : cur + "/" + comp
            if fm.fileExists(atPath: candidate) {
                cur = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            } else {
                // Check dangling symlink via lstat.
                var st = stat()
                if lstat(candidate, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                    throughDangling = true
                }
                cur = candidate
            }
        }
        if cur.isEmpty { cur = "/" }
        let rootNorm = root == "/" ? "/" : root
        if rootNorm != "/" && cur != rootNorm && !cur.hasPrefix(rootNorm + "/") {
            throw FsError(kind: .outsideRoot, path: path, message: "path escapes the filesystem root")
        }
        return cur
    }

    private func resolveNoFollowFinal(_ path: String) throws -> String {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/"), slash != trimmed.startIndex else {
            return try resolve(path)
        }
        let parent = String(trimmed[..<slash])
        let name = String(trimmed[trimmed.index(after: slash)...])
        let resolvedParent = try resolve(parent.isEmpty ? "/" : parent)
        return resolvedParent == "/" ? "/" + name : resolvedParent + "/" + name
    }

    public func read(_ path: String) throws -> [UInt8] {
        let resolved = try resolve(path)
        var st = stat()
        if stat(resolved, &st) == 0 {
            let type = st.st_mode & S_IFMT
            if type != S_IFREG && type != S_IFDIR {
                throw FsError(kind: .invalidPath, path: path, message: "path is not a regular file")
            }
            if type == S_IFDIR {
                throw FsError(kind: .isDirectory, path: path, message: "is a directory")
            }
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: resolved))
            return Array(data)
        } catch {
            let mapped = mapError(error, path: path)
            if (error as NSError).code == NSFileReadNoSuchFileError {
                throw FsError(kind: .notFound, path: path, message: mapped.message)
            }
            throw mapped
        }
    }

    public func writeAtomic(_ path: String, _ data: [UInt8]) throws {
        let resolved = try resolve(path)
        if resolved == root {
            throw FsError(kind: .isDirectory, path: path, message: "path is the root directory")
        }
        let parent = (resolved as NSString).deletingLastPathComponent
        var parentIsDir: ObjCBool = false
        if !fm.fileExists(atPath: parent, isDirectory: &parentIsDir) {
            throw FsError(kind: .notFound, path: path, message: "parent not found")
        }
        if !parentIsDir.boolValue {
            throw FsError(kind: .notADirectory, path: path, message: "parent is not a directory")
        }
        var lst = stat()
        if lstat(resolved, &lst) == 0 && (lst.st_mode & S_IFMT) == S_IFLNK {
            throw FsError(kind: .invalidPath, path: path, message: "path is a dangling symlink")
        }
        var existingMode: mode_t? = nil
        var st = stat()
        if stat(resolved, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFDIR {
                throw FsError(kind: .isDirectory, path: path, message: "path is a directory")
            }
            if (st.st_mode & S_IFMT) != S_IFREG {
                throw FsError(kind: .invalidPath, path: path, message: "path is not a regular file")
            }
            let mode = st.st_mode & 0o7777
            if mode & 0o222 == 0 {
                throw FsError(kind: .permissionDenied, path: path, message: "path is a read-only file")
            }
            existingMode = mode
        } else if (errno != ENOENT) {
            throw mapError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)), path: path)
        }
        let baseName = (resolved as NSString).lastPathComponent
        var tempPath = ""
        var fd: Int32 = -1
        for attempt in 0..<64 {
            let candidate = parent + "/.kestrel-tmp-\(getpid())-\(attempt)-\(baseName)"
            fd = open(candidate, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd >= 0 { tempPath = candidate; break }
            if errno == EEXIST { continue }
            throw mapError(NSError(domain: NSPOSIXErrorDomain, code: Int(errno)), path: path)
        }
        if fd < 0 {
            throw FsError(kind: .alreadyExists, path: path, message: "no free atomic-save temp name")
        }
        var ok = true
        if let mode = existingMode {
            _ = fchmod(fd, mode)
        }
        let bytes = data
        bytes.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                if n <= 0 { ok = false; break }
                written += n
            }
        }
        if ok { ok = fsync(fd) == 0 }
        close(fd)
        if ok {
            if Darwin.rename(tempPath, resolved) != 0 { ok = false }
        }
        if !ok {
            _ = unlink(tempPath)
            throw FsError(kind: .other, path: path, message: "atomic save failed")
        }
        // Best-effort directory fsync.
        let dirfd = open(parent, O_RDONLY)
        if dirfd >= 0 { _ = fsync(dirfd); close(dirfd) }
    }

    public func metadata(_ path: String) throws -> FsMetadata {
        let resolved = try resolve(path)
        var st = stat()
        guard stat(resolved, &st) == 0 else {
            let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            let kind: FsErrorKind = errno == ENOENT ? .notFound : (errno == EACCES ? .permissionDenied : .other)
            throw FsError(kind: kind, path: path, message: err.localizedDescription)
        }
        let type = st.st_mode & S_IFMT
        let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        return FsMetadata(len: type == S_IFREG ? UInt64(st.st_size) : 0,
                          isDir: type == S_IFDIR, isFile: type == S_IFREG,
                          modified: modified, permissions: UInt32(st.st_mode & 0o7777))
    }

    public func readDir(_ path: String) throws -> [FsDirEntry] {
        let resolved = try resolve(path)
        var st = stat()
        if stat(resolved, &st) == 0 && (st.st_mode & S_IFMT) != S_IFDIR {
            throw FsError(kind: .notADirectory, path: path, message: "not a directory")
        }
        do {
            let names = try fm.contentsOfDirectory(atPath: resolved)
            return names.sorted().map { name in
                let full = resolved == "/" ? "/" + name : resolved + "/" + name
                var isDir: ObjCBool = false
                fm.fileExists(atPath: full, isDirectory: &isDir)
                var lst = stat()
                var entryIsDir = false
                if lstat(full, &lst) == 0 {
                    entryIsDir = (lst.st_mode & S_IFMT) == S_IFDIR
                } else {
                    entryIsDir = isDir.boolValue
                }
                return FsDirEntry(path: full, name: name, isDir: entryIsDir)
            }
        } catch {
            let ns = error as NSError
            if ns.code == NSFileReadNoSuchFileError {
                throw FsError(kind: .notFound, path: path, message: ns.localizedDescription)
            }
            if ns.code == NSFileReadNoPermissionError {
                throw FsError(kind: .permissionDenied, path: path, message: ns.localizedDescription)
            }
            throw mapError(error, path: path)
        }
    }

    public func createDirAll(_ path: String) throws {
        let resolved = try resolve(path)
        do {
            try fm.createDirectory(atPath: resolved, withIntermediateDirectories: true)
        } catch {
            throw mapError(error, path: path)
        }
    }

    public func rename(_ from: String, _ to: String) throws {
        let fromResolved = try resolveNoFollowFinal(from)
        let toResolved = try resolveNoFollowFinal(to)
        if fromResolved == root || toResolved == root {
            throw FsError(kind: .invalidPath, path: from, message: "cannot rename the root directory")
        }
        if fromResolved == toResolved {
            var st = stat()
            if lstat(fromResolved, &st) != 0 {
                throw FsError(kind: .notFound, path: from, message: "not found")
            }
            return
        }
        if Darwin.rename(fromResolved, toResolved) != 0 {
            let code = errno
            let kind: FsErrorKind = code == ENOENT ? .notFound : (code == EACCES ? .permissionDenied : .other)
            throw FsError(kind: kind, path: from, message: String(cString: strerror(code)))
        }
    }

    public func remove(_ path: String) throws {
        let resolved = try resolveNoFollowFinal(path)
        if resolved == root {
            throw FsError(kind: .invalidPath, path: path, message: "cannot remove the root directory")
        }
        var st = stat()
        guard lstat(resolved, &st) == 0 else {
            throw FsError(kind: .notFound, path: path, message: "not found")
        }
        let type = st.st_mode & S_IFMT
        let result: Int32 = type == S_IFDIR ? Darwin.rmdir(resolved) : Darwin.unlink(resolved)
        if result != 0 {
            let code = errno
            let kind: FsErrorKind
            switch code {
            case ENOENT: kind = .notFound
            case EACCES: kind = .permissionDenied
            case ENOTEMPTY: kind = .directoryNotEmpty
            default: kind = .other
            }
            throw FsError(kind: kind, path: path, message: String(cString: strerror(code)))
        }
    }

    public func watch(_ path: String) throws -> WatchStream {
        // Polling watcher (25 ms) matching the Rust LocalFs contract.
        let stream = WatchStream()
        let resolved = try resolve(path)
        var snapshot: [String: (isDir: Bool, len: UInt64, mtime: TimeInterval)] = [:]
        func snap(_ p: String, _ rootKey: String) -> [String: (Bool, UInt64, TimeInterval)] {
            var out: [String: (Bool, UInt64, TimeInterval)] = [:]
            var st = stat()
            if stat(p, &st) == 0 {
                let modified = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
                out[rootKey] = ((st.st_mode & S_IFMT) == S_IFDIR, UInt64(st.st_size), modified)
                if (st.st_mode & S_IFMT) == S_IFDIR {
                    if let names = try? FileManager.default.contentsOfDirectory(atPath: p) {
                        for name in names {
                            if name.hasPrefix(".kestrel-tmp-") { continue }
                            let child = p == "/" ? "/" + name : p + "/" + name
                            let key = rootKey == "" ? name : rootKey + "/" + name
                            out.merge(snap(child, key)) { a, _ in a }
                        }
                    }
                }
            }
            return out
        }
        snapshot = snap(resolved, "")
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: DispatchTime.now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(5))
        timer.setEventHandler(handler: DispatchWorkItem { [weak self] in
            guard self != nil else { return }
            let now = snap(resolved, "")
            for (k, v) in now {
                if let old = snapshot[k] {
                    if old.0 != v.0 || old.1 != v.1 || old.2 != v.2 {
                        stream.push(WatchEvent(kind: .modified, path: k))
                    }
                } else {
                    stream.push(WatchEvent(kind: .created, path: k))
                }
            }
            for (k, _) in snapshot where now[k] == nil {
                stream.push(WatchEvent(kind: .removed, path: k))
            }
            snapshot = now
        })
        timer.resume()
        timerStore.append(timer)
        return stream
    }
    private var timerStore: [DispatchSourceTimer] = []
}
