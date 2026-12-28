// Stateful daemon filesystem service: rooted Fs* handlers (v1 reads/writes/
// listings/stat + v2 mutations), watch subscriptions with lexical path
// translation, and host-side Search delegated to KestrelSearch.
// Ported from core/crates/remote/src/fs.rs.
import Foundation
import KestrelSupport

#if os(macOS)
    import Darwin
    import CoreServices
    import KestrelProject
    import KestrelRemoteProto
    import KestrelSearch

    /// Internal filesystem operation failure carrying the errno taxonomy used
    /// by both the v1 and v2 wire mappings.
    struct DaemonOpError: Error {
        var kind: IoErrorKind?
        var explicitCode: ErrorCode?
        var message: String

        static func posix(_ code: Int32, message: String? = nil) -> DaemonOpError {
            DaemonOpError(
                kind: ioErrorKind(errno: code),
                explicitCode: nil,
                message: message ?? posixErrorMessage(code))
        }

        static func semantic(_ code: ErrorCode, _ message: String) -> DaemonOpError {
            DaemonOpError(kind: nil, explicitCode: code, message: message)
        }

        func responseV1(id: UInt64) -> Response {
            let code = explicitCode ?? ioErrorCode(kind ?? .other)
            return .error(id: id, code: code, message: message)
        }

        func responseV2(id: UInt64) -> Response {
            if let kind {
                let parts = ioErrorPartsV2(kind: kind, message: message)
                return .error(id: id, code: parts.code, message: parts.message)
            }
            return .error(id: id, code: explicitCode ?? .internal, message: message)
        }
    }

    func ioErrorKind(errno code: Int32) -> IoErrorKind {
        switch code {
        case ENOENT, ESRCH: return .notFound
        case EACCES, EPERM: return .permissionDenied
        case EEXIST: return .alreadyExists
        case EISDIR: return .isADirectory
        case ENOTDIR: return .notADirectory
        case ENOTEMPTY: return .directoryNotEmpty
        case EINVAL, ENAMETOOLONG: return .invalidInput
        default: return .other
        }
    }

    private func modeType(_ mode: mode_t) -> Int32 {
        Int32(mode) & Int32(S_IFMT)
    }

    private func kindFromMode(_ mode: mode_t) -> FsKind {
        switch modeType(mode) {
        case Int32(S_IFLNK): return .symlink
        case Int32(S_IFDIR): return .directory
        case Int32(S_IFREG): return .file
        default: return .other
        }
    }

    private func modifiedUnixSecs(_ info: stat) -> Int64? {
        let seconds = Int64(info.st_mtimespec.tv_sec)
        return seconds < 0 ? nil : seconds
    }

    private enum FsCallResult<T> {
        case success(T)
        case failure(Int32)
    }

    private func lstatPath(_ path: String) -> FsCallResult<stat> {
        var info = stat()
        if lstat(path, &info) == 0 { return .success(info) }
        return .failure(errno)
    }

    private func statPath(_ path: String) -> FsCallResult<stat> {
        var info = stat()
        if stat(path, &info) == 0 { return .success(info) }
        return .failure(errno)
    }

    private func direntName(_ entry: UnsafeMutablePointer<dirent>) -> String {
        var name = entry.pointee.d_name
        let capacity = MemoryLayout.size(ofValue: name)
        return withUnsafePointer(to: &name) { pointer in
            pointer.withMemoryRebound(
                to: CChar.self, capacity: capacity
            ) { charPointer in
                String(cString: charPointer)
            }
        }
    }

    private func directoryNames(_ path: String) -> FsCallResult<[String]> {
        guard let dir = opendir(path) else { return .failure(errno) }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = direntName(entry)
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return .success(names)
    }

    /// Stateful service serving all `Fs*`, `Search` and watch-cancel requests
    /// for one daemon session.
    public final class DaemonFs: @unchecked Sendable {
        public let roots: [String]
        private let lock = NSLock()
        private var searches: [UInt64: CancellationToken] = [:]
        private var watches: [UInt64: DaemonWatchSession] = [:]
        private let tempCounter = NSLock()
        private var nextTempCounter: UInt64 = 0

        /// Creates the service rooted at `roots` (each must exist and is
        /// canonicalized; at least one is required).
        public init(roots: [String]) throws {
            let resolver = try DaemonFsResolver(roots: roots)
            self.roots = resolver.roots
        }

        deinit {
            lock.lock()
            let active = Array(watches.values)
            watches.removeAll()
            lock.unlock()
            let discardSink = ResponseSink { _ in false }
            for watch in active {
                watch.stop(
                    sendTerminal: false, code: .cancelled, message: "", sink: discardSink)
            }
        }

        /// Resolves a client path against the configured roots.
        public func resolve(_ rawPath: String) throws -> String {
            try resolveInRoots(roots: roots, rawPath: rawPath)
        }

        private func resolveClientPath(_ rawPath: String) throws -> String {
            do {
                return try resolve(rawPath)
            } catch let error as DaemonFsError {
                throw DaemonOpError.semantic(error.code, error.message)
            }
        }

        /// Handles one request if it is an `Fs*`/`Search`/Cancel-for-ours
        /// message. `Cancel` returns `false` after cancelling so the caller
        /// still sends the `Ack` under Cancel's own id.
        public func handle(_ req: Request, sink: ResponseSink) -> Bool {
            switch req {
            case .fsRead(let id, let path, let offset, let maxBytes):
                sink.send(readResponse(id: id, rawPath: path, offset: offset, maxBytes: maxBytes))
                return true
            case .fsWrite(let id, let path, let data, let atomic):
                sink.send(writeResponse(id: id, rawPath: path, data: data, atomic: atomic))
                return true
            case .fsList(let id, let path, let includeHidden):
                sink.send(
                    listResponse(id: id, rawPath: path, includeHidden: includeHidden))
                return true
            case .fsStat(let id, let path):
                sink.send(statResponse(id: id, rawPath: path))
                return true
            case .fsCopy(let id, let path, let to, let overwrite):
                sink.send(copyResponse(id: id, rawFrom: path, rawTo: to, overwrite: overwrite))
                return true
            case .fsRename(let id, let path, let to, let overwrite):
                sink.send(renameResponse(id: id, rawFrom: path, rawTo: to, overwrite: overwrite))
                return true
            case .fsCreateDir(let id, let path, let all):
                sink.send(createDirResponse(id: id, rawPath: path, all: all))
                return true
            case .fsRemove(let id, let path):
                sink.send(removeResponse(id: id, rawPath: path))
                return true
            case .fsWatch(let id, let path, let recursive):
                do {
                    try startWatch(id: id, rawPath: path, recursive: recursive, sink: sink)
                } catch let error as DaemonOpError {
                    sink.send(error.responseV1(id: id))
                } catch {
                    sink.send(.error(id: id, code: .io, message: "\(error)"))
                }
                return true
            case .search(
                let id, let root, let pattern, let regex, let caseSensitive, let glob,
                let maxResults):
                do {
                    try startSearch(
                        id: id, rawRoot: root, pattern: pattern, regex: regex,
                        caseSensitive: caseSensitive, glob: glob, maxResults: maxResults,
                        sink: sink)
                } catch let error as DaemonOpError {
                    sink.send(error.responseV1(id: id))
                } catch {
                    sink.send(.error(id: id, code: .io, message: "\(error)"))
                }
                return true
            case .cancel(_, let target):
                _ = cancel(target, sink: sink)
                return false
            default:
                return false
            }
        }

        /// Cancels a watch or search owned by this service.
        @discardableResult
        public func cancel(_ target: UInt64, sink: ResponseSink) -> Bool {
            lock.lock()
            let token = searches.removeValue(forKey: target)
            lock.unlock()
            if let token {
                token.cancel()
                return true
            }
            lock.lock()
            let watch = watches.removeValue(forKey: target)
            lock.unlock()
            if let watch {
                watch.stop(
                    sendTerminal: true, code: .cancelled, message: "watch cancelled", sink: sink)
                return true
            }
            return false
        }

        /// Ends every watch with `Exit { code: 0 }` and cancels every search
        /// (each search thread emits its own Cancelled terminal).
        public func shutdown(sink: ResponseSink) {
            lock.lock()
            let activeSearches = searches
            searches.removeAll()
            let activeWatches = watches
            watches.removeAll()
            lock.unlock()
            for token in activeSearches.values { token.cancel() }
            for (id, watch) in activeWatches {
                watch.stop(sendTerminal: false, code: .cancelled, message: "", sink: sink)
                sink.send(.exit(id: id, code: 0))
            }
        }

        // MARK: - Path helpers

        private func isRoot(_ resolved: String) -> Bool {
            if let canonical = canonicalForm(resolved) {
                return roots.contains(canonical)
            }
            return roots.contains(resolved)
        }

        private func nextTempName(fileName: String) -> String {
            tempCounter.lock()
            let counter = nextTempCounter
            nextTempCounter += 1
            tempCounter.unlock()
            return atomicTempName(fileName: fileName, counter: counter)
        }

        /// Effective write target for a final-component symlink: live symlinks
        /// resolve to their canonical (already root-checked) target; dangling
        /// links are refused.
        private func atomicWriteTarget(_ resolved: String, rawPath: String) -> Result<
            String, DaemonOpError
        > {
            let linkInfo: stat?
            switch lstatPath(resolved) {
            case .success(let info): linkInfo = info
            case .failure: linkInfo = nil
            }
            guard let linkInfo, kindFromMode(linkInfo.st_mode) == .symlink else {
                return .success(resolved)
            }
            switch statPath(resolved) {
            case .success(let target):
                if kindFromMode(target.st_mode) == .directory {
                    return .failure(.semantic(.invalidInput, "path is a directory: \(rawPath)"))
                }
                guard let canonical = canonicalForm(resolved) else {
                    return .failure(.posix(errno))
                }
                if roots.contains(where: { isPathWithin(canonical, root: $0) }) {
                    return .success(canonical)
                }
                return .failure(
                    .semantic(
                        .forbidden, "path escapes the configured roots via a symlink: \(rawPath)"))
            case .failure(let code):
                if code == ENOENT {
                    return .failure(
                        .semantic(.invalidInput, "path is a dangling symlink: \(rawPath)"))
                }
                return .failure(.posix(code))
            }
        }

        private func refuseIfReadonly(_ resolved: String) -> DaemonOpError? {
            guard case .success(let info) = statPath(resolved) else { return nil }
            guard kindFromMode(info.st_mode) == .file else { return nil }
            if (Int32(info.st_mode) & 0o222) == 0 {
                return DaemonOpError(
                    kind: .permissionDenied, explicitCode: nil,
                    message: "path is a read-only file")
            }
            return nil
        }

        private func parentError(_ resolved: String, rawPath: String) -> DaemonOpError? {
            let parent = pathParent(resolved)
            if parent.isEmpty { return nil }
            switch statPath(parent) {
            case .success(let info):
                if kindFromMode(info.st_mode) == .directory { return nil }
                return .semantic(.invalidInput, "parent is not a directory: \(rawPath)")
            case .failure(let code):
                return .posix(code)
            }
        }

        // MARK: - Read / Write

        private func readResponse(
            id: UInt64, rawPath: String, offset: UInt64?, maxBytes: UInt64?
        ) -> Response {
            do {
                let resolved = try resolveClientPath(rawPath)
                let info: stat
                switch statPath(resolved) {
                case .success(let value): info = value
                case .failure(let code): throw DaemonOpError.posix(code)
                }
                switch kindFromMode(info.st_mode) {
                case .directory:
                    throw DaemonOpError.semantic(.invalidInput, "path is a directory: \(rawPath)")
                case .file:
                    break
                default:
                    throw DaemonOpError.semantic(
                        .invalidInput, "path is not a regular file: \(rawPath)")
                }
                let fileLen = Int(info.st_size)
                let requestedStart = Int(
                    min(offset ?? 0, UInt64(max(0, fileLen))))
                let requestedEnd: Int
                if let maxBytes {
                    let (sum, overflow) = requestedStart.addingReportingOverflow(
                        Int(min(maxBytes, UInt64(Int.max))))
                    requestedEnd = overflow ? fileLen : min(sum, fileLen)
                } else {
                    requestedEnd = fileLen
                }
                let windowLen = max(0, requestedEnd - requestedStart)
                if windowLen > maxReadSlice {
                    throw DaemonOpError.semantic(
                        .invalidInput,
                        "read slice of \(windowLen) bytes is too large; chunk with offset/max_bytes"
                    )
                }
                let fd = open(resolved, O_RDONLY)
                guard fd >= 0 else { throw DaemonOpError.posix(errno) }
                defer { Darwin.close(fd) }
                var window = [UInt8](repeating: 0, count: windowLen)
                if windowLen > 0 {
                    guard lseek(fd, off_t(requestedStart), SEEK_SET) >= 0 else {
                        throw DaemonOpError.posix(errno)
                    }
                    var readSoFar = 0
                    while readSoFar < windowLen {
                        let n = window.withUnsafeMutableBytes { raw -> Int in
                            Darwin.read(
                                fd, raw.baseAddress!.advanced(by: readSoFar), windowLen - readSoFar)
                        }
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw DaemonOpError.posix(errno)
                        }
                        if n == 0 { break }
                        readSoFar += n
                    }
                    window.removeLast(windowLen - readSoFar)
                }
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
                    throw DaemonOpError.semantic(
                        .invalidInput,
                        "file is not valid UTF-8 (protocol v1 carries text only): \(rawPath)")
                }
                let servedEnd = requestedStart + leadingSkip + data.utf8.count
                if data.isEmpty && servedEnd < fileLen {
                    throw DaemonOpError.semantic(
                        .invalidInput,
                        "read window at offset \(requestedStart) contains no complete character; increase max_bytes: \(rawPath)"
                    )
                }
                return .fsReadResult(
                    id: id, path: rawPath, data: data, eof: servedEnd == fileLen)
            } catch let error as DaemonOpError {
                return error.responseV1(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        private func writeResponse(
            id: UInt64, rawPath: String, data: String, atomic: Bool
        ) -> Response {
            do {
                let resolved = try resolveClientPath(rawPath)
                if case .success(let info) = statPath(resolved) {
                    if kindFromMode(info.st_mode) == .directory {
                        throw DaemonOpError.semantic(
                            .invalidInput, "path is a directory: \(rawPath)")
                    }
                    if kindFromMode(info.st_mode) != .file {
                        throw DaemonOpError.semantic(
                            .invalidInput, "path is not a regular file: \(rawPath)")
                    }
                }
                if let error = parentError(resolved, rawPath: rawPath) { throw error }
                let target: String
                switch atomicWriteTarget(resolved, rawPath: rawPath) {
                case .success(let value): target = value
                case .failure(let error): throw error
                }
                let bytes = Array(data.utf8)
                if atomic {
                    try writeAtomic(target, bytes)
                } else {
                    if let error = refuseIfReadonly(target) { throw error }
                    if case .success(let info) = statPath(target),
                        kindFromMode(info.st_mode) != .file
                    {
                        throw DaemonOpError.semantic(
                            .invalidInput, "path is not a regular file: \(rawPath)")
                    }
                    let fd = open(target, O_WRONLY | O_CREAT | O_TRUNC, 0o666)
                    guard fd >= 0 else { throw DaemonOpError.posix(errno) }
                    defer { Darwin.close(fd) }
                    guard writeAllFD(fd, bytes) else { throw DaemonOpError.posix(errno) }
                }
                return .ack(id: id)
            } catch let error as DaemonOpError {
                return error.responseV1(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        private func writeAtomic(_ resolved: String, _ data: [UInt8]) throws {
            if let error = refuseIfReadonly(resolved) { throw error }
            if case .success(let info) = statPath(resolved),
                kindFromMode(info.st_mode) != .file
            {
                throw DaemonOpError.semantic(.invalidInput, "path is not a regular file")
            }
            let parent = pathParent(resolved)
            guard !parent.isEmpty else {
                throw DaemonOpError.semantic(.invalidInput, "path has no parent")
            }
            var existingMode: mode_t?
            if case .success(let info) = statPath(resolved) {
                existingMode = info.st_mode & 0o7777
            }
            let fileName = (resolved as NSString).lastPathComponent
            var tempPath = ""
            var fd: Int32 = -1
            for _ in 0..<4096 {
                let candidate = pathJoin(parent, nextTempName(fileName: fileName))
                fd = open(candidate, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                if fd >= 0 {
                    tempPath = candidate
                    break
                }
                if errno == EEXIST { continue }
                throw DaemonOpError.posix(errno)
            }
            if fd < 0 {
                throw DaemonOpError.posix(EEXIST, message: "no free atomic temp name")
            }
            var failed = false
            var failureCode: Int32 = 0
            if let mode = existingMode {
                if fchmod(fd, mode) != 0 {
                    failed = true
                    failureCode = errno
                }
            }
            if !failed && !writeAllFD(fd, data) {
                failed = true
                failureCode = errno
            }
            if !failed && fsync(fd) != 0 {
                failed = true
                failureCode = errno
            }
            Darwin.close(fd)
            if !failed && Darwin.rename(tempPath, resolved) != 0 {
                failed = true
                failureCode = errno
            }
            if failed {
                _ = unlink(tempPath)
                throw DaemonOpError.posix(failureCode)
            }
            syncDirectory(parent)
        }

        // MARK: - List / Stat

        private func listResponse(id: UInt64, rawPath: String, includeHidden: Bool) -> Response {
            do {
                let resolved = try resolveClientPath(rawPath)
                switch statPath(resolved) {
                case .success(let info):
                    if kindFromMode(info.st_mode) != .directory {
                        throw DaemonOpError.semantic(
                            .invalidInput, "path is not a directory: \(rawPath)")
                    }
                case .failure(let code):
                    throw DaemonOpError.posix(code)
                }
                let names: [String]
                switch directoryNames(resolved) {
                case .success(let value): names = value
                case .failure(let code): throw DaemonOpError.posix(code)
                }
                var entries: [FsEntry] = []
                for name in names {
                    if !includeHidden && name.hasPrefix(".") { continue }
                    let full = pathJoin(resolved, name)
                    let info: stat?
                    switch lstatPath(full) {
                    case .success(let value): info = value
                    case .failure: info = nil
                    }
                    let kind = info.map { kindFromMode($0.st_mode) } ?? .other
                    let size: UInt64?
                    switch kind {
                    case .file, .symlink:
                        size = info.map { UInt64(max(0, $0.st_size)) }
                    default:
                        size = nil
                    }
                    entries.append(
                        FsEntry(
                            name: name,
                            path: full,
                            kind: kind,
                            size: size,
                            modifiedUnixSecs: info.flatMap { modifiedUnixSecs($0) }))
                }
                entries.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
                return .fsListResult(id: id, path: rawPath, entries: entries)
            } catch let error as DaemonOpError {
                return error.responseV1(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        private func statResponse(id: UInt64, rawPath: String) -> Response {
            do {
                let resolved = try resolveClientPath(rawPath)
                let info: stat
                switch lstatPath(resolved) {
                case .success(let value): info = value
                case .failure(let code): throw DaemonOpError.posix(code)
                }
                let kind = kindFromMode(info.st_mode)
                let size: UInt64?
                switch kind {
                case .file, .symlink: size = UInt64(max(0, info.st_size))
                default: size = nil
                }
                let readonly = (Int32(info.st_mode) & 0o222) == 0
                return .fsStatResult(
                    id: id,
                    stat: FsStat(
                        path: rawPath,
                        kind: kind,
                        size: size,
                        modifiedUnixSecs: modifiedUnixSecs(info),
                        readonly: readonly))
            } catch let error as DaemonOpError {
                return error.responseV1(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        // MARK: - v2 mutations

        private func sameExistingFile(source: stat, from: String, to: String) -> Bool {
            guard case .success(let dest) = statPath(to) else { return false }
            if source.st_dev == dest.st_dev && source.st_ino == dest.st_ino { return true }
            if let a = canonicalForm(from), let b = canonicalForm(to) { return a == b }
            return false
        }

        private func copyResponse(
            id: UInt64, rawFrom: String, rawTo: String, overwrite: Bool
        ) -> Response {
            do {
                let from = try resolveClientPath(rawFrom)
                let to = try resolveClientPath(rawTo)
                if from == to {
                    throw DaemonOpError.semantic(
                        .invalidInput, "source and destination are the same path: \(rawFrom)")
                }
                let source: stat
                switch statPath(from) {
                case .success(let value): source = value
                case .failure(let code): throw DaemonOpError.posix(code)
                }
                if kindFromMode(source.st_mode) == .directory {
                    throw DaemonOpError.semantic(
                        .invalidInput, "copy source is a directory: \(rawFrom)")
                }
                if kindFromMode(source.st_mode) != .file {
                    throw DaemonOpError.semantic(
                        .invalidInput, "copy source is not a regular file: \(rawFrom)")
                }
                var destinationExists = false
                var destinationMode: mode_t?
                switch lstatPath(to) {
                case .success:
                    destinationExists = true
                    if case .success(let dest) = statPath(to),
                        kindFromMode(dest.st_mode) == .directory
                    {
                        throw DaemonOpError.semantic(
                            .invalidInput, "destination is a directory: \(rawTo)")
                    }
                    guard overwrite else {
                        throw DaemonOpError.semantic(
                            .alreadyExists, "destination already exists: \(rawTo)")
                    }
                    if sameExistingFile(source: source, from: from, to: to) {
                        throw DaemonOpError.semantic(
                            .invalidInput,
                            "source and destination are the same file: \(rawFrom)")
                    }
                    // A dangling symlink destination must not be followed.
                    if case .success(let destLstat) = lstatPath(to),
                        kindFromMode(destLstat.st_mode) == .symlink,
                        case .failure = statPath(to)
                    {
                        throw DaemonOpError.semantic(
                            .invalidInput, "destination is a dangling symlink: \(rawTo)")
                    }
                    if case .success(let dest) = statPath(to) {
                        if kindFromMode(dest.st_mode) != .file {
                            throw DaemonOpError.semantic(
                                .invalidInput, "destination is not a regular file: \(rawTo)")
                        }
                        destinationMode = dest.st_mode & 0o7777
                    }
                    if let error = refuseIfReadonly(to) { throw error }
                case .failure(let code) where code == ENOENT:
                    break
                case .failure(let code):
                    throw DaemonOpError.posix(code)
                }
                if let error = parentError(to, rawPath: rawTo) { throw error }
                let sourceFD = open(from, O_RDONLY)
                guard sourceFD >= 0 else { throw DaemonOpError.posix(errno) }
                defer { Darwin.close(sourceFD) }
                let destinationFD: Int32
                if destinationExists {
                    destinationFD = open(to, O_WRONLY | O_TRUNC)
                } else {
                    let mode = destinationMode ?? (source.st_mode & 0o7777)
                    destinationFD = open(to, O_WRONLY | O_CREAT | O_EXCL, mode)
                }
                guard destinationFD >= 0 else { throw DaemonOpError.posix(errno) }
                defer { Darwin.close(destinationFD) }
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let n = buffer.withUnsafeMutableBytes { raw -> Int in
                        Darwin.read(sourceFD, raw.baseAddress, raw.count)
                    }
                    if n == 0 { break }
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw DaemonOpError.posix(errno)
                    }
                    var written = 0
                    while written < n {
                        let w = buffer.withUnsafeBytes { raw -> Int in
                            Darwin.write(
                                destinationFD, raw.baseAddress!.advanced(by: written), n - written)
                        }
                        if w < 0 {
                            if errno == EINTR { continue }
                            throw DaemonOpError.posix(errno)
                        }
                        written += w
                    }
                }
                _ = fsync(destinationFD)
                syncDirectory(pathParent(to))
                return .ack(id: id)
            } catch let error as DaemonOpError {
                return error.responseV2(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        private func renameResponse(
            id: UInt64, rawFrom: String, rawTo: String, overwrite: Bool
        ) -> Response {
            do {
                let from = try resolveClientPath(rawFrom)
                let to = try resolveClientPath(rawTo)
                if isRoot(from) || isRoot(to) {
                    throw DaemonOpError.semantic(.invalidInput, "cannot rename the root directory")
                }
                if from == to {
                    switch lstatPath(from) {
                    case .success: return .ack(id: id)
                    case .failure(let code): throw DaemonOpError.posix(code)
                    }
                }
                let source: stat
                switch lstatPath(from) {
                case .success(let value): source = value
                case .failure(let code): throw DaemonOpError.posix(code)
                }
                let sourceIsDir = kindFromMode(source.st_mode) == .directory
                if sourceIsDir && isInside(to, directory: from) {
                    throw DaemonOpError.semantic(
                        .invalidInput, "cannot move a directory into itself: \(rawTo)")
                }
                if let error = parentError(to, rawPath: rawTo) { throw error }
                switch lstatPath(to) {
                case .success(let dest):
                    guard overwrite else {
                        throw DaemonOpError.semantic(
                            .alreadyExists, "destination already exists: \(rawTo)")
                    }
                    let destIsDir = kindFromMode(dest.st_mode) == .directory
                    if !sourceIsDir && destIsDir {
                        throw DaemonOpError.semantic(
                            .invalidInput, "destination is a directory: \(rawTo)")
                    }
                    if sourceIsDir && !destIsDir {
                        throw DaemonOpError.semantic(
                            .invalidInput, "destination is not a directory: \(rawTo)")
                    }
                    if sourceIsDir && destIsDir {
                        if case .success(let names) = directoryNames(to),
                            names.contains(where: { $0 != "." && $0 != ".." })
                        {
                            throw DaemonOpError.semantic(
                                .invalidInput, "destination directory is not empty: \(rawTo)")
                        }
                    }
                case .failure(let code) where code == ENOENT:
                    break
                case .failure(let code):
                    throw DaemonOpError.posix(code)
                }
                if Darwin.rename(from, to) != 0 {
                    throw DaemonOpError.posix(errno)
                }
                syncDirectory(pathParent(from))
                let toParent = pathParent(to)
                if toParent != pathParent(from) {
                    syncDirectory(toParent)
                }
                return .ack(id: id)
            } catch let error as DaemonOpError {
                return error.responseV2(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        private func isInside(_ path: String, directory: String) -> Bool {
            if path == directory { return true }
            let prefix = directory.hasSuffix("/") ? directory : directory + "/"
            return path.hasPrefix(prefix)
        }

        private func createDirResponse(id: UInt64, rawPath: String, all: Bool) -> Response {
            do {
                let resolved = try resolveClientPath(rawPath)
                if all {
                    if case .success(let info) = statPath(resolved) {
                        if kindFromMode(info.st_mode) == .directory { return .ack(id: id) }
                        throw DaemonOpError.semantic(
                            .invalidInput, "path is not a directory: \(rawPath)")
                    }
                    var created: [String] = []
                    var cursor = resolved
                    while true {
                        if case .success(let info) = statPath(cursor),
                            kindFromMode(info.st_mode) == .directory
                        {
                            break
                        }
                        created.append(cursor)
                        let parent = pathParent(cursor)
                        if parent == cursor || parent.isEmpty { break }
                        cursor = parent
                    }
                    for dir in created.reversed() {
                        if mkdir(dir, 0o777) != 0 && errno != EEXIST {
                            throw DaemonOpError.posix(errno)
                        }
                    }
                    if created.count > 1 || (created.first != nil && created.first != resolved) {
                        for dir in created { syncDirectory(dir) }
                        syncDirectory(cursor)
                    }
                    return .ack(id: id)
                }
                if case .success = lstatPath(resolved) {
                    throw DaemonOpError.semantic(
                        .alreadyExists, "path already exists: \(rawPath)")
                }
                if let error = parentError(resolved, rawPath: rawPath) { throw error }
                if mkdir(resolved, 0o777) != 0 {
                    throw DaemonOpError.posix(errno)
                }
                syncDirectory(pathParent(resolved))
                return .ack(id: id)
            } catch let error as DaemonOpError {
                return error.responseV2(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        private func removeResponse(id: UInt64, rawPath: String) -> Response {
            do {
                let resolved = try resolveClientPath(rawPath)
                if isRoot(resolved) {
                    throw DaemonOpError.semantic(.invalidInput, "cannot remove the root directory")
                }
                let info: stat
                switch lstatPath(resolved) {
                case .success(let value): info = value
                case .failure(let code): throw DaemonOpError.posix(code)
                }
                if kindFromMode(info.st_mode) == .directory {
                    if case .success(let names) = directoryNames(resolved),
                        names.contains(where: { $0 != "." && $0 != ".." })
                    {
                        throw DaemonOpError.semantic(
                            .invalidInput, "directory is not empty: \(rawPath)")
                    }
                    if rmdir(resolved) != 0 {
                        throw DaemonOpError.posix(errno)
                    }
                } else if unlink(resolved) != 0 {
                    throw DaemonOpError.posix(errno)
                }
                syncDirectory(pathParent(resolved))
                return .ack(id: id)
            } catch let error as DaemonOpError {
                return error.responseV2(id: id)
            } catch {
                return .error(id: id, code: .io, message: "\(error)")
            }
        }

        // MARK: - Watch

        private func startWatch(
            id: UInt64, rawPath: String, recursive: Bool, sink: ResponseSink
        ) throws {
            let resolved = try resolveClientPath(rawPath)
            switch lstatPath(resolved) {
            case .success: break
            case .failure(let code):
                throw DaemonOpError.posix(
                    code, message: "cannot watch \(rawPath): \(posixErrorMessage(code))")
            }
            guard let canonical = canonicalForm(resolved) else {
                let code = errno
                throw DaemonOpError.posix(
                    code, message: "cannot watch \(rawPath): \(posixErrorMessage(code))")
            }
            let paths = RemoteWatchPaths(lexical: resolved, canonical: canonical)
            let session = try DaemonWatchSession(
                id: id, rawPath: rawPath, paths: paths, recursive: recursive, sink: sink)
            lock.lock()
            let previous = watches.updateValue(session, forKey: id)
            lock.unlock()
            previous?.stop(sendTerminal: false, code: .cancelled, message: "", sink: sink)
            session.start()
        }

        // MARK: - Search

        private func startSearch(
            id: UInt64, rawRoot: String, pattern: String, regex: Bool, caseSensitive: Bool,
            glob: String?, maxResults: UInt64?, sink: ResponseSink
        ) throws {
            let resolved = try resolveClientPath(rawRoot)
            switch lstatPath(resolved) {
            case .success: break
            case .failure(let code):
                throw DaemonOpError.posix(
                    code, message: "search root \(rawRoot): \(posixErrorMessage(code))")
            }
            if pattern.isEmpty {
                throw DaemonOpError.semantic(.invalidInput, "search pattern is empty")
            }
            var options = regex ? SearchOptions.regex(pattern) : SearchOptions.literal(pattern)
            options.caseSensitivity = caseSensitive ? .sensitive : .insensitive
            if let glob { options.includeGlobs.append(glob) }
            options.maxResults = maxResults.map { Int(min($0, UInt64(Int.max))) }
            let token = CancellationToken()
            lock.lock()
            searches[id] = token
            lock.unlock()
            let root = resolved
            let thread = Thread { [self] in
                var result: Result<SearchStats, Error>
                do {
                    let stats = try searchWithSink(root: root, options: options, token: token) {
                        matched in
                        if token.isCancelled { return false }
                        return sink.send(.searchResult(id: id, hit: searchHit(matched)))
                    }
                    result = .success(stats)
                } catch {
                    result = .failure(error)
                }
                lock.lock()
                searches.removeValue(forKey: id)
                lock.unlock()
                let terminal: Response
                if token.isCancelled {
                    terminal = .error(id: id, code: .cancelled, message: "search cancelled")
                } else {
                    switch result {
                    case .success:
                        terminal = .exit(id: id, code: 0)
                    case .failure(let error):
                        let parts = searchErrorParts(error)
                        terminal = .error(id: id, code: parts.code, message: parts.message)
                    }
                }
                sink.send(terminal)
            }
            thread.start()
        }
    }

    private func searchHit(_ matched: SearchMatch) -> SearchHit {
        var column: UInt64?
        if let range = matched.firstRange {
            let bytes = Array(matched.line.utf8)
            var upto = min(range.start, bytes.count)
            while upto > 0 && (bytes[upto - 1] & 0xC0) == 0x80 {
                upto -= 1
            }
            let prefix = String(decoding: bytes[0..<upto], as: UTF8.self)
            column = UInt64(prefix.unicodeScalars.count) + 1
        }
        return SearchHit(
            path: matched.path, line: matched.lineNumber, column: column, text: matched.line)
    }

    private func searchErrorParts(_ error: Error) -> (code: ErrorCode, message: String) {
        guard let searchError = error as? SearchError else {
            return (.io, "\(error)")
        }
        switch searchError {
        case .emptyPattern:
            return (.invalidInput, "search pattern is empty")
        case .invalidRegex(let message):
            return (.invalidInput, message)
        case .invalidGlob(let pattern, let message):
            return (.invalidInput, "invalid glob \(pattern): \(message)")
        case .rootNotFound(let path):
            return (.notFound, "search root not found: \(path)")
        case .io(let message):
            return (.io, message)
        }
    }

    // MARK: - FSEvents watcher (with polling fallback)

    private struct WatchSnapshotEntry: Equatable {
        var kind: FsKind
        var size: Int64
        var mtimeSec: Int64
        var mtimeNsec: Int64
        var inode: UInt64
        var device: Int32
    }

    private let daemonWatchContextRetain: @convention(c) (UnsafeRawPointer?) -> UnsafeRawPointer? =
        {
            info in
            guard let info else { return nil }
            _ = Unmanaged<DaemonWatchSession>.fromOpaque(info).retain()
            return info
        }

    private let daemonWatchContextRelease: @convention(c) (UnsafeRawPointer?) -> Void = {
        info in
        guard let info else { return }
        Unmanaged<DaemonWatchSession>.fromOpaque(info).release()
    }

    private let daemonWatchFSEventCallback: FSEventStreamCallback = {
        _, clientInfo, numEvents, _, eventFlags, _ in
        guard let clientInfo else { return }
        let session = Unmanaged<DaemonWatchSession>.fromOpaque(clientInfo).takeUnretainedValue()
        var needsFullScan = false
        if numEvents > 0 {
            for index in 0..<numEvents {
                let flags = eventFlags[index]
                if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0
                    || flags & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped) != 0
                    || flags & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped) != 0
                    || flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0
                {
                    needsFullScan = true
                }
            }
        }
        session.fsEventsFired(needsFullScan: needsFullScan)
    }

    private final class DaemonWatchSession: @unchecked Sendable {
        let id: UInt64
        let paths: RemoteWatchPaths
        let recursive: Bool
        let sink: ResponseSink
        private let lock = NSLock()
        private var stopped = false
        private var stream: FSEventStreamRef?
        private var timer: DispatchSourceTimer?
        private let eventQueue: DispatchQueue
        private static let queueKey = DispatchSpecificKey<UInt8>()
        private static let queueToken: UInt8 = 0x5A
        private var snapshot: [String: WatchSnapshotEntry] = [:]

        init(
            id: UInt64, rawPath: String, paths: RemoteWatchPaths, recursive: Bool,
            sink: ResponseSink
        )
            throws
        {
            self.id = id
            self.paths = paths
            self.recursive = recursive
            self.sink = sink
            self.eventQueue = DispatchQueue(
                label: "kestrel.daemon.watch.\(id)", qos: .utility)
            self.eventQueue.setSpecific(key: Self.queueKey, value: Self.queueToken)
            if case .failure(let code) = statPath(paths.lexical) {
                throw DaemonOpError.posix(
                    code, message: "cannot watch \(rawPath): \(posixErrorMessage(code))")
            }
            self.snapshot = Self.takeSnapshot(paths.lexical, recursive: recursive)
        }

        deinit {
            lock.lock()
            stopped = true
            let activeStream = stream
            stream = nil
            let activeTimer = timer
            timer = nil
            lock.unlock()
            if let activeStream {
                disposeStreamSerialized(activeStream)
            }
            activeTimer?.cancel()
        }

        /// Stops/invalidates/releases an FSEventStream only on `eventQueue`
        /// (inline if already on it), after any already-queued callbacks have
        /// finished. The stream context retains `self` until Release.
        private func disposeStreamSerialized(_ activeStream: FSEventStreamRef) {
            if DispatchQueue.getSpecific(key: Self.queueKey) == Self.queueToken {
                Self.releaseStream(activeStream)
                return
            }
            eventQueue.sync {
                Self.releaseStream(activeStream)
            }
            // Drain any callback block that was already enqueued behind the
            // disposal block before Invalidate took effect; self is still
            // alive for the duration of this call.
            eventQueue.sync {}
        }

        private static func releaseStream(_ stream: FSEventStreamRef) {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }

        func start() {
            lock.lock()
            if stopped {
                lock.unlock()
                return
            }
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: daemonWatchContextRetain,
                release: daemonWatchContextRelease,
                copyDescription: nil)
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer
                    | kFSEventStreamCreateFlagWatchRoot
                    | kFSEventStreamCreateFlagUseCFTypes)
            let rootPath = paths.lexical
            let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                daemonWatchFSEventCallback,
                &context,
                [rootPath as NSString] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.1,
                flags)
            if let stream = created {
                FSEventStreamSetDispatchQueue(stream, eventQueue)
                if FSEventStreamStart(stream) {
                    self.stream = stream
                    lock.unlock()
                    // Safety rescan shortly after registration catches files
                    // changed before the kernel stream became live.
                    eventQueue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                        self?.tick()
                    }
                    return
                }
                // Start failed: no callbacks are active yet, release directly.
                Self.releaseStream(stream)
            }
            // Clean fallback if stream creation/start failed: bounded polling.
            let source = DispatchSource.makeTimerSource(queue: eventQueue)
            source.schedule(
                deadline: .now() + .milliseconds(100), repeating: .milliseconds(100),
                leeway: .milliseconds(10))
            source.setEventHandler { [weak self] in
                self?.tick()
            }
            timer = source
            lock.unlock()
            source.resume()
        }

        func stop(sendTerminal: Bool, code: ErrorCode, message: String, sink: ResponseSink) {
            lock.lock()
            if stopped {
                lock.unlock()
                return
            }
            stopped = true
            let activeStream = stream
            stream = nil
            let activeTimer = timer
            timer = nil
            lock.unlock()
            if let activeStream {
                disposeStreamSerialized(activeStream)
            }
            activeTimer?.cancel()
            if sendTerminal {
                sink.send(.error(id: id, code: code, message: message))
            }
        }

        func fsEventsFired(needsFullScan: Bool) {
            // Snapshot diffing inherently performs a full rescan, which is the
            // safe recovery for MustScanSubDirs/UserDropped/KernelDropped/RootChanged.
            _ = needsFullScan
            tick()
        }

        private func tick() {
            lock.lock()
            if stopped {
                lock.unlock()
                return
            }
            let current = Self.takeSnapshot(paths.lexical, recursive: recursive)
            let events = Self.diff(old: snapshot, new: current)
            snapshot = current
            var failed = false
            for raw in events {
                for response in translateWatchEvent(
                    raw, id: id, watchPaths: paths, recursive: recursive)
                {
                    if !sink.send(response) {
                        failed = true
                        break
                    }
                }
                if failed { break }
            }
            var failedStream: FSEventStreamRef?
            if failed {
                stopped = true
                failedStream = stream
                stream = nil
                timer?.cancel()
                timer = nil
            }
            lock.unlock()
            if let failedStream {
                disposeStreamSerialized(failedStream)
            }
        }

        private static func entry(for info: stat) -> WatchSnapshotEntry {
            WatchSnapshotEntry(
                kind: kindFromMode(info.st_mode),
                size: Int64(info.st_size),
                mtimeSec: Int64(info.st_mtimespec.tv_sec),
                mtimeNsec: Int64(info.st_mtimespec.tv_nsec),
                inode: UInt64(info.st_ino),
                device: info.st_dev)
        }

        private static func takeSnapshot(_ root: String, recursive: Bool) -> [String:
            WatchSnapshotEntry]
        {
            var out: [String: WatchSnapshotEntry] = [:]
            func walk(_ path: String, isRoot: Bool, depth: Int) {
                let result = isRoot ? statPath(path) : lstatPath(path)
                guard case .success(let info) = result else { return }
                out[path] = entry(for: info)
                guard kindFromMode(info.st_mode) == .directory else { return }
                guard recursive || isRoot else { return }
                guard case .success(let names) = directoryNames(path) else { return }
                for name in names {
                    if name.hasPrefix(atomicTempPrefix) { continue }
                    let child = pathJoin(path, name)
                    if recursive {
                        walk(child, isRoot: false, depth: depth + 1)
                    } else {
                        if case .success(let childInfo) = lstatPath(child) {
                            out[child] = entry(for: childInfo)
                        }
                    }
                }
            }
            walk(root, isRoot: true, depth: 0)
            return out
        }

        private static func diff(
            old: [String: WatchSnapshotEntry], new: [String: WatchSnapshotEntry]
        )
            -> [RawWatchEvent]
        {
            var events: [RawWatchEvent] = []
            var removed = old.filter { new[$0.key] == nil }
            var added = new.filter { old[$0.key] == nil }
            // Pair same-inode removals/additions into renames.
            for (from, oldEntry) in removed.sorted(by: { $0.key < $1.key }) {
                if oldEntry.inode != 0,
                    let match = added.first(where: {
                        $0.value.inode == oldEntry.inode && $0.value.device == oldEntry.device
                            && $0.value.kind == oldEntry.kind
                    })
                {
                    events.append(
                        RawWatchEvent(kind: .renameBoth, paths: [from, match.key]))
                    removed.removeValue(forKey: from)
                    added.removeValue(forKey: match.key)
                }
            }
            for (path, _) in removed.sorted(by: { $0.key < $1.key }) {
                events.append(RawWatchEvent(kind: .remove, paths: [path]))
            }
            for (path, _) in added.sorted(by: { $0.key < $1.key }) {
                events.append(RawWatchEvent(kind: .create, paths: [path]))
            }
            for (path, value) in new.sorted(by: { $0.key < $1.key }) {
                if let previous = old[path], previous != value {
                    events.append(RawWatchEvent(kind: .modify, paths: [path]))
                }
            }
            return events
        }
    }

#endif
