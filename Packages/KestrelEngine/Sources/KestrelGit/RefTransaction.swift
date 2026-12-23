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
import Foundation
import Darwin

struct RefUpdateRequest: Equatable, Sendable {
    var localRef: String
    var oldOid: String?
    var newOid: String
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

    /// Acquires all ref locks in deterministic order, writes new values to
    /// lock files, verifies expected old OIDs, then renames locks into place.
    /// A rename failure rolls back already-committed refs and removes locks.
    func applyRefUpdatesTransactionally(_ updates: [RefUpdateRequest]) throws {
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
        }

        var prepared: [Prepared] = []
        var acquiredLocks: [String] = []

        do {
            for update in sorted {
                let refURL = commonDir.appendingPathComponent(update.localRef)
                let refPath = refURL.path
                let lockPath = refPath + ".lock"
                do {
                    try refuseSymlinkedParentPath(workDir: commonDir.path, rel: update.localRef)
                } catch {
                    throw GitError.refEdit(
                        "refusing ref \(update.localRef) through non-normal/symlinked path: \(error)")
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
                        "refusing ref \(update.localRef) through non-normal/symlinked path: \(error)")
                }
                if lstatIsSymlink(refPath) {
                    throw GitError.refEdit("refusing to update symlinked ref \(update.localRef)")
                }

                let fd = Darwin.open(lockPath, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o666))
                guard fd >= 0 else {
                    let code = errno
                    if code == EEXIST {
                        throw GitError.refEdit(
                            "reference \(update.localRef) is locked (lock file exists)")
                    }
                    throw GitError.refEdit(
                        "cannot lock reference \(update.localRef): \(String(cString: strerror(code)))")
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
                prepared.append(Prepared(
                    update: update, refURL: refURL, lockURL: URL(fileURLWithPath: lockPath)))
            }

            // Verify expected old OIDs and targets immediately before commit,
            // after all locks are held.
            for index in prepared.indices {
                let update = prepared[index].update
                if !GitHash.isZeroId(update.newOid) {
                    guard objectStore.hasObject(update.newOid) else {
                        throw GitError.object(
                            "ref update target object \(update.newOid) for \(update.localRef) is missing")
                    }
                }
                let current = try readRefValueForUpdate(update.localRef)
                guard current == update.oldOid else {
                    throw GitError.refEdit(
                        "reference \(update.localRef) changed concurrently (expected \(update.oldOid ?? "missing"), found \(current ?? "missing"))")
                }
                prepared[index].priorOid = current
            }
        } catch {
            for path in acquiredLocks {
                _ = Darwin.unlink(path)
            }
            throw error
        }

        var committed: [Int] = []
        do {
            for index in prepared.indices {
                let item = prepared[index]
                if GitHash.isZeroId(item.update.newOid) {
                    if packedRefs()[item.update.localRef] != nil {
                        try rewritePackedRefsRemoving(item.update.localRef)
                    }
                    if Darwin.unlink(item.refURL.path) != 0 && errno != ENOENT {
                        throw GitError.refEdit(
                            "cannot delete ref \(item.update.localRef): \(errnoString())")
                    }
                    _ = Darwin.unlink(item.lockURL.path)
                    let parent = (item.refURL.path as NSString).deletingLastPathComponent
                    let components = item.update.localRef.split(separator: "/")
                    if components.count >= 2 {
                        let namespaceRoot = commonDir
                            .appendingPathComponent(String(components[0]))
                            .appendingPathComponent(String(components[1]))
                            .path
                        pruneEmptyParents(root: namespaceRoot, dir: parent)
                    }
                } else if Darwin.rename(item.lockURL.path, item.refURL.path) != 0 {
                    throw GitError.refEdit(
                        "cannot commit ref \(item.update.localRef): \(errnoString())")
                }
                committed.append(index)
            }
        } catch {
            var rollbackIssues: [String] = []
            for index in committed.reversed() {
                let item = prepared[index]
                do {
                    if let prior = item.priorOid {
                        try writeAtomic(
                            item.refURL.path, bytes: Array("\(prior)\n".utf8))
                    } else {
                        try removeFileIfExists(item.refURL.path)
                    }
                } catch {
                    rollbackIssues.append("\(item.update.localRef): \(error)")
                }
            }
            let committedSet = Set(committed)
            for (index, item) in prepared.enumerated() where !committedSet.contains(index) {
                if Darwin.unlink(item.lockURL.path) != 0 && errno != ENOENT {
                    rollbackIssues.append(
                        "unlock \(item.update.localRef): \(errnoString())")
                }
            }
            if rollbackIssues.isEmpty {
                throw GitError.refEdit(
                    "ref transaction failed (\(error)); rolled back \(committed.count) ref(s)")
            }
            throw GitError.refEdit(
                "ref transaction failed (\(error)); rollback/unlock issues: \(rollbackIssues.joined(separator: "; "))")
        }

        // Best-effort directory fsync after all renames.
        var dirs = Set<String>()
        for item in prepared {
            dirs.insert((item.refURL.path as NSString).deletingLastPathComponent)
        }
        for dir in dirs {
            let fd = Darwin.open(dir, O_RDONLY)
            if fd >= 0 {
                _ = fsync(fd)
                close(fd)
            }
        }
    }
}
