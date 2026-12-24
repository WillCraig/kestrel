import Darwin
// Multi-ref fetch updates with Git-style `.lock` files, old-OID CAS
// verification and prepare/commit rollback semantics.
//
// Residual follow-ups (documented, not claimed as solved here):
// - Symlink parent checks are path-based, not openat/O_NOFOLLOW race-free
//   against a hostile concurrent filesystem writer (TOCTOU).
// - Rollback covers in-process late rename/write failures; a crash or power
//   loss mid-commit is not journaled and can leave partial refs/lock files.
// - Non-cooperating writers that ignore Git `.lock` files can still race
//   after CAS verification (normal Git lock protocol is cooperative).
// - Reflog entries are appended (and fsynced) immediately after refs commit;
//   Git's per-ref lock is consumed by the rename, so an external writer can
//   still interleave ordering. Reflog append failures after commit are
//   aggregated and surfaced as GitError.refEdit (refs stay committed).
import Foundation

struct RefUpdateRequest: Equatable, Sendable {
    var localRef: String
    var oldOid: String?
    var newOid: String
    /// Per-ref reflog message. When nil, the transaction's default message
    /// is used (or no reflog entry is written if that is nil too).
    var reflogMessage: String?

    init(
        localRef: String,
        oldOid: String?,
        newOid: String,
        reflogMessage: String? = nil
    ) {
        self.localRef = localRef
        self.oldOid = oldOid
        self.newOid = newOid
        self.reflogMessage = reflogMessage
    }
}

extension Repository {
    /// Reads the current direct value of a local ref without following a
    /// symbolic ref or symlink. Missing/non-file paths behave as nil so a
    /// late rename failure can be exercised/rolled back.
    private func readRefValueForUpdate(_ fullName: String) throws -> String? {
        var seen = Set<String>()
        for dir in [gitDir, commonDir] where seen.insert(dir.path).inserted {
            let url = dir.appendingPathComponent(fullName)
            if lstatIsSymlink(url.path) {
                throw GitError.refEdit("refusing to update symlinked ref \(fullName)")
            }
            guard let st = lstatPath(url.path) else { continue }
            let kind = st.mode & 0o170000
            if kind == 0o040000 {
                continue
            }
            guard kind == 0o100000 else {
                throw GitError.refEdit("refusing to update non-regular ref \(fullName)")
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw GitError.refEdit("cannot read ref \(fullName): \(error)")
            }
            let text = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("ref:") {
                throw GitError.refEdit("refusing to update symbolic ref \(fullName)")
            }
            guard text.count == 40, GitHash.isHexOid(text) else {
                throw GitError.refEdit("refusing to update malformed ref \(fullName)")
            }
            return text.lowercased()
        }
        if let packed = packedRefs()[fullName] {
            guard packed.count == 40, GitHash.isHexOid(packed) else {
                throw GitError.refEdit("refusing to update malformed packed ref \(fullName)")
            }
            return packed.lowercased()
        }
        return nil
    }

    /// Acquires all ref locks in deterministic order (plus packed-refs.lock
    /// for deletions), writes new values to lock files, verifies expected old
    /// OIDs, then renames locks into place. A late failure rolls back
    /// already-committed refs, restores loose/packed state and surfaces any
    /// rollback/unlock failures.
    func applyRefUpdatesTransactionally(
        _ updates: [RefUpdateRequest],
        reflogMessage defaultReflogMessage: String? = "update"
    ) throws {
        guard !updates.isEmpty else { return }
        let sorted = updates.sorted { $0.localRef < $1.localRef }
        var seen = Set<String>()
        for update in sorted {
            guard Repository.isValidRefFullName(update.localRef) else {
                throw GitError.invalidRefName("invalid ref update name \"\(update.localRef)\"")
            }
            guard seen.insert(update.localRef).inserted else {
                throw GitError.refEdit("duplicate ref update for \(update.localRef)")
            }
            guard update.newOid.count == 40, GitHash.isHexOid(update.newOid) else {
                throw GitError.object(
                    "invalid new object id \"\(update.newOid)\" for \(update.localRef)")
            }
            let deleting = GitHash.isZeroId(update.newOid)
            if let old = update.oldOid {
                guard old.count == 40, GitHash.isHexOid(old), !GitHash.isZeroId(old) else {
                    throw GitError.object(
                        "invalid expected old object id \"\(old)\" for \(update.localRef)")
                }
            }
            if deleting {
                guard update.oldOid != nil else {
                    throw GitError.refEdit(
                        "cannot delete reference \(update.localRef) that does not exist")
                }
            }
        }

        struct Prepared {
            let update: RefUpdateRequest
            let refURL: URL
            let lockURL: URL
            var priorOid: String?
            var priorLoose: Bool
        }

        var prepared: [Prepared] = []
        var acquiredLocks: [String] = []
        var packedLockPath: String?
        var packedRefsPath: String?
        var packedOriginalData: Data?
        var packedNeedsCommit = false

        do {
            for update in sorted {
                let refURL = commonDir.appendingPathComponent(update.localRef)
                let refPath = refURL.path
                let lockPath = refPath + ".lock"
                do {
                    try refuseSymlinkedParentPath(workDir: commonDir.path, rel: update.localRef)
                } catch {
                    throw GitError.refEdit(
                        "refusing ref \(update.localRef) through non-normal/symlinked path: \(error)"
                    )
                }
                let parent = (refPath as NSString).deletingLastPathComponent
                do {
                    try createDirectoryAll(parent)
                } catch {
                    throw GitError.refEdit(
                        "cannot create ref directory for \(update.localRef): \(error)")
                }
                do {
                    try refuseSymlinkedParentPath(workDir: commonDir.path, rel: update.localRef)
                } catch {
                    throw GitError.refEdit(
                        "refusing ref \(update.localRef) through non-normal/symlinked path: \(error)"
                    )
                }
                if lstatIsSymlink(refPath) {
                    throw GitError.refEdit("refusing to update symlinked ref \(update.localRef)")
                }

                let fd: Int32
                switch openExclusiveLock(path: lockPath) {
                case .success(let opened):
                    fd = opened
                case .failure(.exists):
                    throw GitError.refEdit(
                        "reference \(update.localRef) is locked (lock file exists)")
                case .failure(.failed(let code)):
                    throw GitError.refEdit(
                        "cannot lock reference \(update.localRef): \(String(cString: strerror(code)))"
                    )
                }
                acquiredLocks.append(lockPath)
                var closed = false
                do {
                    if !GitHash.isZeroId(update.newOid) {
                        try writeAll(
                            fd: fd,
                            bytes: Array("\(update.newOid)\n".utf8),
                            path: lockPath)
                    }
                    if fsync(fd) != 0 {
                        throw IOFailure("fsync \(lockPath): \(errnoString())")
                    }
                    close(fd)
                    closed = true
                } catch {
                    if !closed { close(fd) }
                    throw GitError.refEdit(
                        "cannot write ref lock for \(update.localRef): \(error)")
                }
                prepared.append(
                    Prepared(
                        update: update,
                        refURL: refURL,
                        lockURL: URL(fileURLWithPath: lockPath),
                        priorOid: nil,
                        priorLoose: false))
            }

            // Deletions must coordinate with pack-refs: hold packed-refs.lock
            // for the transaction, read the original file under the lock and
            // prepare the rewritten contents before mutating any ref.
            if sorted.contains(where: { GitHash.isZeroId($0.newOid) }) {
                let packedURL = commonDir.appendingPathComponent("packed-refs")
                if lstatIsSymlink(packedURL.path) {
                    throw GitError.refEdit("refusing to update symlinked packed-refs")
                }
                if let st = lstatPath(packedURL.path), !isModeType(st.mode, modeRegular) {
                    throw GitError.refEdit("refusing to update non-regular packed-refs")
                }
                let lockPath = packedURL.path + ".lock"
                let fd: Int32
                switch openExclusiveLock(path: lockPath) {
                case .success(let opened):
                    fd = opened
                case .failure(.exists):
                    throw GitError.refEdit("packed-refs is locked (lock file exists)")
                case .failure(.failed(let code)):
                    throw GitError.refEdit(
                        "cannot lock packed-refs: \(String(cString: strerror(code)))")
                }
                close(fd)
                acquiredLocks.append(lockPath)
                packedLockPath = lockPath
                packedRefsPath = packedURL.path
                if FileManager.default.fileExists(atPath: packedURL.path) {
                    do {
                        packedOriginalData = try Data(contentsOf: packedURL)
                    } catch {
                        throw GitError.refEdit("cannot read packed-refs: \(error)")
                    }
                }
            }

            // Verify expected old OIDs and targets immediately before commit,
            // after all locks are held.
            for index in prepared.indices {
                let update = prepared[index].update
                if !GitHash.isZeroId(update.newOid) {
                    guard objectStore.hasObject(update.newOid) else {
                        throw GitError.object(
                            "ref update target object \(update.newOid) for \(update.localRef) is missing"
                        )
                    }
                }
                let current = try readRefValueForUpdate(update.localRef)
                guard current == update.oldOid else {
                    throw GitError.refEdit(
                        "reference \(update.localRef) changed concurrently (expected \(update.oldOid ?? "missing"), found \(current ?? "missing"))"
                    )
                }
                prepared[index].priorOid = current
                prepared[index].priorLoose = lstatIsRegularFile(prepared[index].refURL.path)
            }

            if let packedLockPath {
                let deletingNames = Set(
                    prepared.compactMap { item -> String? in
                        GitHash.isZeroId(item.update.newOid) ? item.update.localRef : nil
                    })
                let packedNames = packedRefNames(in: packedOriginalData)
                let removals = deletingNames.intersection(packedNames)
                if !removals.isEmpty, let original = packedOriginalData {
                    let rewritten = packedRefsDataRemoving(original, names: removals)
                    let fd = Darwin.open(packedLockPath, O_WRONLY | O_TRUNC)
                    guard fd >= 0 else {
                        throw GitError.refEdit(
                            "cannot open packed-refs.lock for writing: \(errnoString())")
                    }
                    var closed = false
                    do {
                        try writeAll(
                            fd: fd, bytes: [UInt8](rewritten), path: packedLockPath)
                        if fsync(fd) != 0 {
                            throw IOFailure("fsync \(packedLockPath): \(errnoString())")
                        }
                        close(fd)
                        closed = true
                    } catch {
                        if !closed { close(fd) }
                        throw GitError.refEdit(
                            "cannot write packed-refs.lock: \(error)")
                    }
                    packedNeedsCommit = true
                }
            }
        } catch {
            for path in acquiredLocks {
                _ = Darwin.unlink(path)
            }
            pruneEmptyRefParents(for: sorted)
            throw error
        }

        var committed: [Int] = []
        var packedCommitted = false
        do {
            for index in prepared.indices {
                let item = prepared[index]
                if GitHash.isZeroId(item.update.newOid) {
                    if Darwin.unlink(item.refURL.path) != 0 && errno != ENOENT {
                        throw GitError.refEdit(
                            "cannot delete ref \(item.update.localRef): \(errnoString())")
                    }
                    _ = Darwin.unlink(item.lockURL.path)
                    let parent = (item.refURL.path as NSString).deletingLastPathComponent
                    let components = item.update.localRef.split(separator: "/")
                    if components.count >= 2 {
                        let namespaceRoot =
                            commonDir
                            .appendingPathComponent(String(components[0]))
                            .appendingPathComponent(String(components[1]))
                            .path
                        pruneEmptyParents(root: namespaceRoot, dir: parent)
                    }
                } else {
                    if lstatIsSymlink(item.refURL.path) {
                        throw GitError.refEdit(
                            "refusing to replace symlinked ref \(item.update.localRef)")
                    }
                    if Darwin.rename(item.lockURL.path, item.refURL.path) != 0 {
                        throw GitError.refEdit(
                            "cannot commit ref \(item.update.localRef): \(errnoString())")
                    }
                    clearLockOwnerPid(item.refURL.path)
                }
                committed.append(index)
            }
            if packedNeedsCommit, let packedLockPath, let packedRefsPath {
                if lstatIsSymlink(packedRefsPath) {
                    throw GitError.refEdit("refusing to replace symlinked packed-refs")
                }
                if Darwin.rename(packedLockPath, packedRefsPath) != 0 {
                    throw GitError.refEdit(
                        "cannot commit packed-refs: \(errnoString())")
                }
                clearLockOwnerPid(packedRefsPath)
                packedCommitted = true
            }
            // Release locks not consumed above (packed-refs.lock held for a
            // loose-only deletion, or already-renamed entries -> ENOENT).
            for path in acquiredLocks {
                _ = Darwin.unlink(path)
            }
        } catch {
            var rollbackIssues: [String] = []
            for index in committed.reversed() {
                let item = prepared[index]
                let deleting = GitHash.isZeroId(item.update.newOid)
                do {
                    if deleting {
                        if item.priorLoose {
                            guard let prior = item.priorOid else {
                                throw GitError.refEdit(
                                    "missing prior object id for \(item.update.localRef)")
                            }
                            let parent = (item.refURL.path as NSString).deletingLastPathComponent
                            try createDirectoryAll(parent)
                            try writeAtomic(
                                item.refURL.path, bytes: Array("\(prior)\n".utf8))
                        }
                        // Packed-only deletion: packed-refs is restored from
                        // the snapshot below (or was never rewritten).
                    } else if item.priorLoose {
                        if let prior = item.priorOid {
                            let parent = (item.refURL.path as NSString).deletingLastPathComponent
                            try createDirectoryAll(parent)
                            try writeAtomic(
                                item.refURL.path, bytes: Array("\(prior)\n".utf8))
                        } else {
                            try removeFileIfExists(item.refURL.path)
                        }
                    } else {
                        // Ref was absent or packed-only before this update:
                        // removing the newly written loose ref restores the
                        // original packed state exactly.
                        let parent = (item.refURL.path as NSString).deletingLastPathComponent
                        try removeFileIfExists(item.refURL.path)
                        let components = item.update.localRef.split(separator: "/")
                        if components.count >= 2 {
                            let namespaceRoot =
                                commonDir
                                .appendingPathComponent(String(components[0]))
                                .appendingPathComponent(String(components[1]))
                                .path
                            pruneEmptyParents(root: namespaceRoot, dir: parent)
                        }
                    }
                } catch {
                    rollbackIssues.append("\(item.update.localRef): \(error)")
                }
            }
            for path in acquiredLocks {
                if Darwin.unlink(path) != 0 && errno != ENOENT {
                    rollbackIssues.append("unlock \(path): \(errnoString())")
                }
            }
            pruneEmptyRefParents(for: sorted)
            if rollbackIssues.isEmpty {
                throw GitError.refEdit(
                    "ref transaction failed (\(error)); rolled back \(committed.count) ref(s)")
            }
            throw GitError.refEdit(
                "ref transaction failed (\(error)); rollback/unlock issues: \(rollbackIssues.joined(separator: "; "))"
            )
        }

        // Best-effort directory fsync after all renames.
        var dirs = Set<String>()
        for item in prepared {
            dirs.insert((item.refURL.path as NSString).deletingLastPathComponent)
        }
        if packedCommitted {
            dirs.insert(commonDir.path)
        }
        for dir in dirs {
            let fd = Darwin.open(dir, O_RDONLY)
            if fd >= 0 {
                _ = fsync(fd)
                close(fd)
            }
        }

        // Reflog entries are written only after every ref rename/delete and
        // packed-refs commit has succeeded. A failed prepare/CAS/late-rename
        // transaction therefore rolls back refs without appending any reflog
        // entries, keeping reflogs aligned with committed ref state. Append
        // failures are aggregated and surfaced after refs have committed.
        let zero = GitHash.zeroOid()
        var reflogFailures: [String] = []
        for item in prepared {
            let message = item.update.reflogMessage ?? defaultReflogMessage
            guard let message else { continue }
            let oldOid = item.priorOid ?? zero
            let newOid = GitHash.isZeroId(item.update.newOid) ? zero : item.update.newOid
            do {
                _ = try self.appendReflogChecked(
                    ref: item.update.localRef,
                    old: oldOid,
                    new: newOid,
                    message: message)
            } catch {
                reflogFailures.append("\(item.update.localRef): \(error)")
            }
        }
        if !reflogFailures.isEmpty {
            throw GitError.refEdit(
                "ref updates committed but reflog append failed: \(reflogFailures.joined(separator: "; "))"
            )
        }
    }

    /// Best-effort cleanup of empty ref namespace directories created while
    /// acquiring locks for a failed transaction (keeps failed fetches from
    /// leaving empty refs/remotes/<remote> directories behind).
    private func pruneEmptyRefParents(for updates: [RefUpdateRequest]) {
        for update in updates {
            let components = update.localRef.split(separator: "/")
            guard components.count >= 3 else { continue }
            let namespaceRoot =
                commonDir
                .appendingPathComponent(String(components[0]))
                .appendingPathComponent(String(components[1]))
                .path
            let parent = (commonDir.appendingPathComponent(update.localRef).path as NSString)
                .deletingLastPathComponent
            pruneEmptyParents(root: namespaceRoot, dir: parent)
        }
    }

    private func packedRefNames(in data: Data?) -> Set<String> {
        guard let data else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        var names = Set<String>()
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)
            if line.hasSuffix("\r") { line.removeLast() }
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("^") { continue }
            let parts = line.split(
                maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count == 2 {
                names.insert(String(parts[1]))
            }
        }
        return names
    }

    /// Rewrites packed-refs content preserving comments, other refs and their
    /// peeled `^` lines while removing `names` and any peeled line directly
    /// attached to a removed ref.
    private func packedRefsDataRemoving(_ data: Data, names: Set<String>) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var out: [String] = []
        var skipPeeled = false
        for rawLine in lines {
            var trimmed = rawLine
            if trimmed.hasSuffix("\r") { trimmed.removeLast() }
            if skipPeeled && trimmed.hasPrefix("^") {
                skipPeeled = false
                continue
            }
            skipPeeled = false
            if trimmed.hasPrefix("#") || trimmed.hasPrefix("^") {
                out.append(rawLine)
                continue
            }
            let parts = trimmed.split(
                maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count == 2, names.contains(String(parts[1])) {
                skipPeeled = true
                continue
            }
            out.append(rawLine)
        }
        if out.isEmpty { return Data() }
        return Data((out.joined(separator: "\n") + "\n").utf8)
    }
}
