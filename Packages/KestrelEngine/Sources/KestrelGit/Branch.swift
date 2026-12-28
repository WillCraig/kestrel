import Darwin
// Branch listing, creation, checkout, deletion and revision resolution.
// Ported from core/crates/git/src/branch.rs.
import Foundation
import KestrelSupport

private enum HeadTarget {
    case symbolic(String)
    case direct(String)
}

extension Repository {
    // MARK: - Validation

    public static func isValidBranchName(_ name: String) -> Bool {
        if name.isEmpty || name == "@" { return false }
        if name.hasPrefix("/") || name.hasSuffix("/") || name.hasSuffix(".") { return false }
        if name.hasPrefix(".") || name.contains("..") || name.contains("@{") { return false }
        if name.contains("//") { return false }
        for scalar in name.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            if " ~^:?*[\\".unicodeScalars.contains(scalar) { return false }
        }
        for component in name.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component.hasPrefix(".") || component.hasSuffix(".lock") {
                return false
            }
        }
        return true
    }

    /// Git check-ref-format-equivalent validation for a full ref name
    /// (`refs/...`). Rejects empty/dot components, `.lock` suffixes,
    /// controls, spaces and forbidden punctuation. Wildcards are rejected;
    /// use `isValidRefspecPattern` for refspec sides.
    public static func isValidRefFullName(_ full: String) -> Bool {
        if !full.hasPrefix("refs/") { return false }
        if full.hasSuffix("/") || full.hasSuffix(".") || full.contains("..")
            || full.contains("@{") || full.contains("//") || full.contains(" ")
        {
            return false
        }
        for scalar in full.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            if " ~^:?*[\\".unicodeScalars.contains(scalar) { return false }
        }
        for component in full.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".."
                || component.hasPrefix(".") || component.hasSuffix(".lock")
            {
                return false
            }
        }
        return true
    }

    /// Validates one side of a refspec: a concrete full ref name or a full
    /// ref pattern containing at most one `*` in a valid position.
    static func isValidRefspecPattern(_ pattern: String) -> Bool {
        let starCount = pattern.filter { $0 == "*" }.count
        guard starCount <= 1 else { return false }
        let concrete =
            starCount == 1
            ? pattern.replacingOccurrences(of: "*", with: "x")
            : pattern
        return isValidRefFullName(concrete)
    }

    private func refExists(_ fullName: String) -> Bool {
        for dir in [gitDir, commonDir] {
            let url = dir.appendingPathComponent(fullName)
            if lstatExists(url.path) { return true }
        }
        return packedRefs()[fullName] != nil
    }

    // MARK: - Listing

    public func branches() throws -> [BranchInfo] {
        let current = headSymbolicRefName()
        let cancel = CancelToken()
        var out: [BranchInfo] = []
        for fullName in allRefNames(prefix: "refs/heads") {
            let short =
                fullName.hasPrefix("refs/heads/")
                ? String(fullName.dropFirst("refs/heads/".count))
                : fullName
            let tip = directRefTarget(fullName)
            let info = try upstreamInfo(fullName, tip: tip, cancel: cancel)
            out.append(
                BranchInfo(
                    name: short,
                    fullName: fullName,
                    isRemote: false,
                    tipOid: tip,
                    isCurrent: current == fullName,
                    upstream: info.name,
                    upstreamRemote: info.remote,
                    aheadBehind: info.aheadBehind))
        }
        out.sort { lexicographicallyPrecedesBytes(Array($0.name.utf8), Array($1.name.utf8)) }
        var remotes: [BranchInfo] = []
        for fullName in allRefNames(prefix: "refs/remotes") {
            let short =
                fullName.hasPrefix("refs/remotes/")
                ? String(fullName.dropFirst("refs/remotes/".count))
                : fullName
            remotes.append(
                BranchInfo(
                    name: short,
                    fullName: fullName,
                    isRemote: true,
                    tipOid: directRefTarget(fullName),
                    isCurrent: false))
        }
        remotes.sort { lexicographicallyPrecedesBytes(Array($0.name.utf8), Array($1.name.utf8)) }
        out.append(contentsOf: remotes)
        return out
    }

    private func upstreamInfo(
        _ branchFullName: String,
        tip: String?,
        cancel: CancelToken
    ) throws -> (name: String?, remote: String?, aheadBehind: AheadBehind?) {
        guard let tracking = branchTrackingRefName(branchFullName) else {
            return (nil, nil, nil)
        }
        let upstream: String
        if tracking.hasPrefix("refs/remotes/") {
            upstream = String(tracking.dropFirst("refs/remotes/".count))
        } else {
            upstream = tracking
        }
        let remote = branchRemoteName(branchFullName)
        var aheadBehind: AheadBehind? = nil
        if let tipHex = tip, let upstreamTip = resolveRef(tracking) {
            if tipHex == upstreamTip {
                aheadBehind = AheadBehind(ahead: 0, behind: 0)
            } else if let counts = try? aheadBehindCounts(
                local: tipHex, upstream: upstreamTip, cancel: cancel)
            {
                aheadBehind = counts
            }
        }
        return (upstream, remote, aheadBehind)
    }

    // MARK: - Create / delete

    public func createBranch(_ name: String, at rev: String? = nil) throws -> BranchInfo {
        guard Self.isValidBranchName(name), Self.isValidRefFullName("refs/heads/\(name)") else {
            throw GitError.invalidRefName("\"\(name)\" is not a valid branch name")
        }
        let fullName = "refs/heads/\(name)"
        if refExists(fullName) {
            throw GitError.refEdit("branch '\(name)' already exists")
        }
        let tip: String
        if let rev {
            tip = try resolveCommit(rev)
        } else {
            guard let head = try headCommitOid() else {
                throw GitError.branchNotFound("HEAD does not point at a commit yet (unborn branch)")
            }
            tip = head
        }
        let message = rev.map { "branch: Created from \($0)" } ?? "branch: Created from HEAD"
        do {
            try writeRefFile(fullName, hex: tip)
        } catch {
            throw GitError.refEdit("\(error)")
        }
        _ = try appendReflogChecked(
            ref: fullName, old: GitHash.zeroOid(), new: tip, message: message)
        return BranchInfo(
            name: name,
            fullName: fullName,
            isRemote: false,
            tipOid: tip,
            isCurrent: false)
    }

    public func deleteBranch(_ name: String, force: Bool) throws {
        guard Self.isValidBranchName(name), Self.isValidRefFullName("refs/heads/\(name)") else {
            throw GitError.invalidRefName("\"\(name)\" is not a valid branch name")
        }
        let fullName = "refs/heads/\(name)"
        guard refExists(fullName) else {
            throw GitError.branchNotFound("branch '\(name)'")
        }
        if headSymbolicRefName() == fullName {
            throw GitError.refEdit("cannot delete branch '\(name)' because it is checked out")
        }
        if !force {
            let tip = directRefTarget(fullName) ?? resolveRef(fullName)
            var merged = false
            if let tip, let head = try? headCommitOid(),
                let ancestors = try? ancestorSet(head)
            {
                merged = ancestors.contains(tip)
            }
            if !merged {
                throw GitError.refEdit(
                    "branch '\(name)' is not fully merged into HEAD (use force to delete)")
            }
        }
        let previousTip = resolveRef(fullName) ?? GitHash.zeroOid()
        do {
            for dir in [gitDir, commonDir] {
                let url = dir.appendingPathComponent(fullName)
                if let st = lstatPath(url.path) {
                    let kind = st.mode & 0o170000
                    if kind == 0o120000 {
                        throw GitError.refEdit("refusing to delete symlinked ref \(fullName)")
                    }
                    if kind == 0o100000 {
                        try removeFileIfExists(url.path)
                        pruneEmptyParents(
                            root: dir.appendingPathComponent("refs/heads").path,
                            dir: url.deletingLastPathComponent().path)
                    }
                }
            }
            if packedRefs()[fullName] != nil {
                try rewritePackedRefsRemoving(fullName)
            }
        } catch {
            throw GitError.refEdit("\(error)")
        }
        _ = try appendReflogChecked(
            ref: fullName,
            old: previousTip,
            new: GitHash.zeroOid(),
            message: "branch: deleted \(name)")
    }

    func rewritePackedRefsRemoving(_ fullName: String) throws {
        let url = commonDir.appendingPathComponent("packed-refs")
        if lstatIsSymlink(url.path) {
            throw GitError.refEdit("refusing to rewrite symlinked packed-refs")
        }
        if let st = lstatPath(url.path), (st.mode & 0o170000) != 0o100000 {
            throw GitError.refEdit("refusing to rewrite non-regular packed-refs")
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var out: [String] = []
        var skipPeeled = false
        for line in lines {
            if skipPeeled && line.hasPrefix("^") {
                skipPeeled = false
                continue
            }
            skipPeeled = false
            if line.hasPrefix("#") || line.hasPrefix("^") {
                out.append(line)
                continue
            }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            if parts.count == 2, String(parts[1]) == fullName {
                skipPeeled = true
                continue
            }
            out.append(line)
        }
        let content = out.isEmpty ? "" : out.joined(separator: "\n") + "\n"
        do {
            try refuseSymlinkedParentPathBytes(
                workDir: Array(commonDir.path.utf8), rel: Array("packed-refs".utf8))
            try writeAtomicBytes(Array(url.path.utf8), bytes: Array(content.utf8))
        } catch {
            throw GitError.refEdit("\(error)")
        }
    }

    // MARK: - Revision resolution

    public func resolveCommit(_ rev: String) throws -> String {
        if rev.count == 40, GitHash.isHexOid(rev) {
            return try peelToCommit(rev.lowercased())
        }
        let candidates: [String]
        if rev.hasPrefix("refs/") {
            candidates = [rev]
        } else {
            candidates = [
                "refs/heads/\(rev)",
                "refs/remotes/\(rev)",
                "refs/tags/\(rev)",
                rev,
            ]
        }
        for candidate in candidates {
            if let id = resolveRef(candidate) {
                return try peelToCommit(id)
            }
        }
        throw GitError.branchNotFound("revision '\(rev)'")
    }

    // MARK: - Checkout

    public func checkoutBranch(_ name: String) throws {
        guard Self.isValidBranchName(name), Self.isValidRefFullName("refs/heads/\(name)") else {
            throw GitError.invalidRefName("\"\(name)\" is not a valid branch name")
        }
        let fullName = "refs/heads/\(name)"
        guard refExists(fullName) else {
            throw GitError.branchNotFound("branch '\(name)'")
        }
        guard let raw = resolveRef(fullName) else {
            throw GitError.branchNotFound("branch '\(name)' has no commit")
        }
        let tip = try peelToCommit(raw)
        try checkoutTree(tip, head: .symbolic(fullName))
    }

    public func checkoutCommit(_ rev: String) throws {
        let tip = try resolveCommit(rev)
        try checkoutTree(tip, head: .direct(tip))
    }

    private func checkoutTree(
        _ tip: String,
        head: HeadTarget,
        branchUpdate: (fullName: String, expectedOldOid: String?)? = nil,
        cancel: CancelToken = CancelToken()
    ) throws {
        try cancel.check()
        guard let workDir = workDir else {
            throw GitError.object("bare repository has no worktree")
        }
        let workDirBytes = Array(workDir.utf8)
        let targetTree = try peelToTree(tip)
        let newEntries = try treeEntryMapBytes(targetTree)
        var oldEntries: [[UInt8]: (oid: String, mode: UInt32)] = [:]
        if let headOid = try headCommitOid() {
            let oldTree = try peelToTree(headOid)
            oldEntries = try treeEntryMapBytes(oldTree)
        }

        var affectedSet = Set<[UInt8]>()
        for (path, new) in newEntries {
            try cancel.check()
            if let old = oldEntries[path], old.oid == new.oid, old.mode == new.mode { continue }
            affectedSet.insert(path)
        }
        for path in oldEntries.keys where newEntries[path] == nil {
            try cancel.check()
            affectedSet.insert(path)
        }
        let affected = affectedSet.sorted {
            lexicographicallyPrecedesBytes($0, $1)
        }

        // Refuse symlinked parents before mutating anything.
        for path in oldEntries.keys.sorted(by: {
            lexicographicallyPrecedesBytes($0, $1)
        }) {
            try cancel.check()
            try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: path)
        }
        for path in newEntries.keys.sorted(by: {
            lexicographicallyPrecedesBytes($0, $1)
        }) {
            try cancel.check()
            try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: path)
        }

        let status = try statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: cancel)
        var conflicts: [String] = []
        for entry in status where entry.hasUncommittedChanges {
            try cancel.check()
            let entrySlash = entry.pathBytes + [UInt8(ascii: "/")]
            let touched =
                affectedSet.contains(entry.pathBytes)
                || (entry.renameFromBytes.map { affectedSet.contains($0) } ?? false)
                || affectedSet.contains { affectedPath in
                    let affectedSlash = affectedPath + [UInt8(ascii: "/")]
                    return affectedPath.starts(with: entrySlash)
                        || entry.pathBytes.starts(with: affectedSlash)
                }
            if touched { conflicts.append(entry.path) }
        }
        if !conflicts.isEmpty {
            conflicts = Array(Set(conflicts)).sorted()
            throw GitError.checkoutConflict(conflicts)
        }

        // Snapshot dirty worktree files on unaffected paths before any
        // mutation so they carry over (and capture failures abort).
        var snapshots: [([UInt8], WorktreeSnapshot)] = []
        for entry in status {
            try cancel.check()
            if affectedSet.contains(entry.pathBytes) { continue }
            switch entry.worktreeStatus {
            case .modified, .typeChanged, .deleted:
                try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: entry.pathBytes)
                let abs = joinBytes(workDirBytes, entry.pathBytes)
                snapshots.append((entry.pathBytes, try WorktreeSnapshot.ofBytes(abs)))
            default:
                break
            }
        }

        // Checkout (and pull fast-forward) mutates worktree files, the
        // index and possibly the branch ref. Snapshot the index; affected
        // worktree paths are restored from the old tree objects during
        // rollback (which also handles file<->directory transitions without
        // pre-mutation reads of paths whose ancestors are currently files).
        var priorIndexData: Data?
        let indexURL = gitDir.appendingPathComponent("index")
        if let st = lstatPath(indexURL.path) {
            guard isModeType(st.mode, modeRegular) else {
                throw GitError.io("cannot snapshot symlinked or non-regular index before checkout")
            }
            do {
                priorIndexData = try Data(contentsOf: indexURL)
            } catch {
                throw GitError.io("cannot snapshot index before checkout: \(error)")
            }
        }
        var priorHeadOid = GitHash.zeroOid()
        if let head = try? headCommitOid() {
            priorHeadOid = head
        }
        var priorBranchReflogData: Data?
        var priorBranchReflogExisted = false
        if let branchUpdate {
            let logURL = reflogURL(for: branchUpdate.fullName)
            if let st = lstatPath(logURL.path) {
                let kind = st.mode & 0o170000
                if kind == 0o120000 || kind != 0o100000 {
                    throw GitError.io(
                        "refusing to snapshot non-regular reflog for \(branchUpdate.fullName)")
                }
                priorBranchReflogExisted = true
                do {
                    priorBranchReflogData = try Data(contentsOf: logURL)
                } catch {
                    throw GitError.io(
                        "cannot snapshot reflog for \(branchUpdate.fullName): \(error)")
                }
            }
        }

        var branchCommitted = false
        do {
            // Remove files that exist in old tree but not in new.
            for path in oldEntries.keys.sorted(by: {
                lexicographicallyPrecedesBytes($0, $1)
            }) where newEntries[path] == nil {
                if branchUpdate != nil { try cancel.check() }
                let abs = joinBytes(workDirBytes, path)
                if let st = lstatBytes(abs) {
                    let kind = st.mode & 0o170000
                    if kind == 0o100000 || kind == 0o120000 {
                        _ = try? removeFileIfExistsBytes(abs)
                    }
                }
                pruneEmptyParentsBytes(root: workDirBytes, dir: parentPathBytes(abs))
            }

            // Remove affected final paths involving a symlink on either side.
            for path in affected {
                if branchUpdate != nil { try cancel.check() }
                let oldMode = oldEntries[path]?.mode
                let newMode = newEntries[path]?.mode
                if oldMode == 0o120000 || newMode == 0o120000 {
                    let abs = joinBytes(workDirBytes, path)
                    if let st = lstatBytes(abs) {
                        let kind = st.mode & 0o170000
                        if kind == 0o100000 || kind == 0o120000 {
                            _ = try? removeFileIfExistsBytes(abs)
                        }
                    }
                }
            }

            // Start from actual index, drop affected entries, add target ones.
            var index = (try? loadIndexState()) ?? GitIndex()
            for path in affected { index.removeAll(forPathBytes: path) }
            for path in affected {
                guard let new = newEntries[path] else { continue }
                var entry = GitIndexEntry(
                    oidHex: new.oid, pathBytes: path, mode: new.mode, stage: 0)
                entry.zeroStat()
                index.entries.append(entry)
            }
            index.sortEntries()

            // Write affected target files.
            for path in affected {
                if branchUpdate != nil { try cancel.check() }
                guard let new = newEntries[path] else { continue }
                let abs = joinBytes(workDirBytes, path)
                let data: [UInt8]
                do {
                    data = try [UInt8](readBlobData(new.oid))
                } catch {
                    throw GitError.object("\(error)")
                }
                let parent = parentPathBytes(abs)
                do {
                    if !parent.isEmpty { try createDirectoryAllBytes(parent) }
                } catch {
                    throw GitError.object("\(error)")
                }
                do {
                    try writeBlobPathBytes(abs: abs, data: data, modeBits: new.mode)
                } catch {
                    throw GitError.object("\(error)")
                }
            }

            // Restore snapshots (errors propagate before index/HEAD move).
            for (path, snapshot) in snapshots {
                try snapshot.restoreBytes(joinBytes(workDirBytes, path))
            }

            if branchUpdate != nil { try cancel.check() }
            try writeIndexState(index)

            if let branchUpdate {
                try cancel.check()
                try applyRefUpdatesTransactionally([
                    RefUpdateRequest(
                        localRef: branchUpdate.fullName,
                        oldOid: branchUpdate.expectedOldOid,
                        newOid: tip,
                        reflogMessage: "pull: fast-forward")
                ])
                branchCommitted = true
                try cancel.check()
            }

            let headBytes: [UInt8]
            switch head {
            case .symbolic(let full):
                headBytes = Array("ref: \(full)\n".utf8)
            case .direct(let id):
                headBytes = Array("\(id)\n".utf8)
            }
            do {
                try writeHeadFile(headBytes)
            } catch {
                throw GitError.refEdit("\(error)")
            }
            if branchUpdate != nil {
                _ = try appendReflogChecked(
                    ref: "HEAD",
                    old: priorHeadOid,
                    new: tip,
                    message: "pull: fast-forward")
            }
        } catch {
            var rollbackIssues: [String] = []
            if let branchUpdate {
                // applyRefUpdatesTransactionally can throw after committing the
                // branch ref when its reflog append fails; detect that by ref
                // value so the worktree/index rollback also reverts the ref.
                let branchRefMoved =
                    branchCommitted
                    || (resolveRef(branchUpdate.fullName) == tip)
                if branchRefMoved {
                    do {
                        if let old = branchUpdate.expectedOldOid {
                            try applyRefUpdatesTransactionally(
                                [
                                    RefUpdateRequest(
                                        localRef: branchUpdate.fullName, oldOid: tip, newOid: old)
                                ], reflogMessage: nil)
                        } else {
                            try applyRefUpdatesTransactionally(
                                [
                                    RefUpdateRequest(
                                        localRef: branchUpdate.fullName,
                                        oldOid: tip,
                                        newOid: GitHash.zeroOid())
                                ], reflogMessage: nil)
                        }
                    } catch {
                        rollbackIssues.append(
                            "revert branch ref \(branchUpdate.fullName): \(error)")
                    }
                    let logURL = reflogURL(for: branchUpdate.fullName)
                    do {
                        if priorBranchReflogExisted {
                            guard let data = priorBranchReflogData else {
                                throw GitError.io("missing prior reflog snapshot")
                            }
                            try writeAtomic(logURL.path, data: data)
                        } else {
                            try removeFileIfExists(logURL.path)
                        }
                    } catch {
                        rollbackIssues.append(
                            "restore reflog \(branchUpdate.fullName): \(error)")
                    }
                }
            }
            for (path, snapshot) in snapshots {
                do {
                    try snapshot.restoreBytes(joinBytes(workDirBytes, path))
                } catch {
                    rollbackIssues.append("restore dirty \(displayPath(path)): \(error)")
                }
            }
            rollbackIssues.append(
                contentsOf: restoreAffectedWorktreeForRollback(
                    workDirBytes: workDirBytes,
                    oldEntries: oldEntries,
                    affected: affected))
            let indexPath = gitDir.appendingPathComponent("index").path
            do {
                if let priorIndexData {
                    try writeAtomic(indexPath, data: priorIndexData)
                } else {
                    try removeFileIfExists(indexPath)
                }
            } catch {
                rollbackIssues.append("restore index: \(error)")
            }
            if !rollbackIssues.isEmpty {
                throw GitError.refEdit(
                    "\(error); rollback failed: \(rollbackIssues.joined(separator: "; "))")
            }
            throw error
        }
    }

    /// Best-effort per-path rollback still aggregates failures for the caller.
    private func restoreAffectedWorktreeForRollback(
        workDirBytes: [UInt8],
        oldEntries: [[UInt8]: (oid: String, mode: UInt32)],
        affected: [[UInt8]]
    ) -> [String] {
        var issues: [String] = []
        // Remove paths introduced only by the new tree (including partial
        // writes) and prune any empty parent directories they leave behind.
        for path in affected where oldEntries[path] == nil {
            let abs = joinBytes(workDirBytes, path)
            do {
                try removeWorktreeEntryForRollbackBytes(abs)
                pruneEmptyParentsBytes(root: workDirBytes, dir: parentPathBytes(abs))
            } catch {
                issues.append("remove \(displayPath(path)): \(error)")
            }
        }
        // Reconstruct old paths from the object store; this restores
        // file<->directory, symlink and mode transitions without depending on
        // on-disk snapshots that may be blocked by the new tree shape.
        for path in affected {
            guard let old = oldEntries[path] else { continue }
            let abs = joinBytes(workDirBytes, path)
            do {
                try removeWorktreeEntryForRollbackBytes(abs)
                let parent = parentPathBytes(abs)
                if !parent.isEmpty { try createDirectoryAllBytes(parent) }
                let data = try [UInt8](readBlobData(old.oid))
                try writeBlobPathBytes(abs: abs, data: data, modeBits: old.mode)
            } catch {
                issues.append("restore \(displayPath(path)): \(error)")
            }
        }
        return issues
    }

    private func removeWorktreeEntryForRollbackBytes(_ abs: [UInt8]) throws {
        guard let st = lstatBytes(abs) else { return }
        let kind = st.mode & 0o170000
        if kind == 0o040000 {
            do {
                try removeDirectoryTreeBytes(abs)
            } catch {
                throw GitError.io("cannot remove blocking directory \(displayPath(abs)): \(error)")
            }
        } else if kind == 0o100000 || kind == 0o120000 {
            do {
                try removeFileIfExistsBytes(abs)
            } catch {
                throw GitError.io("cannot remove \(displayPath(abs)): \(error)")
            }
        } else {
            throw GitError.io(
                "cannot remove non-regular path \(displayPath(abs)) during rollback")
        }
    }

    /// Fast-forward the checked-out symbolic branch during a pull: updates
    /// worktree files, the index and the branch ref with conflict checks and
    /// rollback on failure. Callers are responsible for fetch/ancestry checks.
    func checkoutTreeForPullFastForward(
        tip: String,
        branchFullName: String,
        expectedOldOid: String?,
        cancel: CancelToken = CancelToken()
    ) throws {
        guard Repository.isValidRefFullName(branchFullName) else {
            throw GitError.invalidRefName("invalid branch reference \"\(branchFullName)\"")
        }
        try checkoutTree(
            tip,
            head: .symbolic(branchFullName),
            branchUpdate: (branchFullName, expectedOldOid),
            cancel: cancel)
    }
}
