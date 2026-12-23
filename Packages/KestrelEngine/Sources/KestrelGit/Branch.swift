// Branch listing, creation, checkout, deletion and revision resolution.
// Ported from core/crates/git/src/branch.rs.
import Foundation
import Darwin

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
            || full.contains("@{") || full.contains("//") || full.contains(" ") {
            return false
        }
        for scalar in full.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            if " ~^:?*[\\".unicodeScalars.contains(scalar) { return false }
        }
        for component in full.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".."
                || component.hasPrefix(".") || component.hasSuffix(".lock") {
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
        let concrete = starCount == 1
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
            let short = fullName.hasPrefix("refs/heads/")
                ? String(fullName.dropFirst("refs/heads/".count))
                : fullName
            let tip = directRefTarget(fullName)
            let info = try upstreamInfo(fullName, tip: tip, cancel: cancel)
            out.append(BranchInfo(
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
            let short = fullName.hasPrefix("refs/remotes/")
                ? String(fullName.dropFirst("refs/remotes/".count))
                : fullName
            remotes.append(BranchInfo(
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
                local: tipHex, upstream: upstreamTip, cancel: cancel) {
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
        appendReflogIfExists(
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
               let ancestors = try? ancestorSet(head) {
                merged = ancestors.contains(tip)
            }
            if !merged {
                throw GitError.refEdit(
                    "branch '\(name)' is not fully merged into HEAD (use force to delete)")
            }
        }
        do {
            for dir in [gitDir, commonDir] {
                let url = dir.appendingPathComponent(fullName)
                if lstatExists(url.path) {
                    try removeFileIfExists(url.path)
                    pruneEmptyParents(
                        root: dir.appendingPathComponent("refs/heads").path,
                        dir: url.deletingLastPathComponent().path)
                }
            }
            if packedRefs()[fullName] != nil {
                try rewritePackedRefsRemoving(fullName)
            }
        } catch {
            throw GitError.refEdit("\(error)")
        }
    }

    func rewritePackedRefsRemoving(_ fullName: String) throws {
        let url = commonDir.appendingPathComponent("packed-refs")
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
            try writeAtomic(url.path, bytes: Array(content.utf8))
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
        branchUpdate: (fullName: String, expectedOldOid: String?)? = nil
    ) throws {
        guard let workDir = workDir else {
            throw GitError.object("bare repository has no worktree")
        }
        let targetTree = try peelToTree(tip)
        let newEntries = try treeEntryMap(targetTree)
        var oldEntries: [String: (oid: String, mode: UInt32)] = [:]
        if let headOid = try headCommitOid() {
            let oldTree = try peelToTree(headOid)
            oldEntries = try treeEntryMap(oldTree)
        }

        var affectedSet = Set<String>()
        for (path, new) in newEntries {
            if let old = oldEntries[path], old.oid == new.oid, old.mode == new.mode { continue }
            affectedSet.insert(path)
        }
        for path in oldEntries.keys where newEntries[path] == nil {
            affectedSet.insert(path)
        }
        let affected = affectedSet.sorted {
            lexicographicallyPrecedesBytes(Array($0.utf8), Array($1.utf8))
        }

        // Refuse symlinked parents before mutating anything.
        for path in oldEntries.keys.sorted() {
            try refuseSymlinkedParentPath(workDir: workDir, rel: path)
        }
        for path in newEntries.keys.sorted() {
            try refuseSymlinkedParentPath(workDir: workDir, rel: path)
        }

        let status = try statusWithOptions(
            StatusOptions(untracked: .files, includeIgnored: false),
            cancel: CancelToken())
        var conflicts: [String] = []
        for entry in status where entry.hasUncommittedChanges {
            let touched = affectedSet.contains(entry.path)
                || (entry.renameFrom.map { affectedSet.contains($0) } ?? false)
            if touched { conflicts.append(entry.path) }
        }
        if !conflicts.isEmpty {
            conflicts = Array(Set(conflicts)).sorted {
                lexicographicallyPrecedesBytes(Array($0.utf8), Array($1.utf8))
            }
            throw GitError.checkoutConflict(conflicts)
        }

        // Snapshot dirty worktree files on unaffected paths before any
        // mutation so they carry over (and capture failures abort).
        var snapshots: [(String, WorktreeSnapshot)] = []
        for entry in status {
            if affectedSet.contains(entry.path) { continue }
            switch entry.worktreeStatus {
            case .modified, .typeChanged, .deleted:
                try refuseSymlinkedParentPath(workDir: workDir, rel: entry.path)
                let abs = joinPath(workDir, entry.path)
                snapshots.append((entry.path, try WorktreeSnapshot.of(abs)))
            default:
                break
            }
        }

        // A pull fast-forward updates the branch ref as well as the
        // worktree/index; snapshot affected paths and the index so a late
        // ref-transaction or write failure can roll the checkout back.
        var rollbackAffected: [(String, WorktreeSnapshot)] = []
        var priorIndexData: Data?
        if branchUpdate != nil {
            priorIndexData = try? Data(contentsOf: gitDir.appendingPathComponent("index"))
            for path in affected {
                let abs = joinPath(workDir, path)
                if let st = lstatPath(abs), (st.mode & 0o170000) == 0o040000 { continue }
                rollbackAffected.append((path, try WorktreeSnapshot.of(abs)))
            }
        }

        var branchCommitted = false
        do {
            // Remove files that exist in old tree but not in new.
            for path in oldEntries.keys.sorted() where newEntries[path] == nil {
                let abs = joinPath(workDir, path)
                if let st = lstatPath(abs) {
                    let kind = st.mode & 0o170000
                    if kind == 0o100000 || kind == 0o120000 {
                        _ = try? removeFileIfExists(abs)
                    }
                }
                pruneEmptyParents(root: workDir, dir: (abs as NSString).deletingLastPathComponent)
            }

            // Remove affected final paths involving a symlink on either side.
            for path in affected {
                let oldMode = oldEntries[path]?.mode
                let newMode = newEntries[path]?.mode
                if oldMode == 0o120000 || newMode == 0o120000 {
                    let abs = joinPath(workDir, path)
                    if let st = lstatPath(abs) {
                        let kind = st.mode & 0o170000
                        if kind == 0o100000 || kind == 0o120000 {
                            _ = try? removeFileIfExists(abs)
                        }
                    }
                }
            }

            // Start from actual index, drop affected entries, add target ones.
            var index = (try? loadIndexState()) ?? GitIndex()
            for path in affected { index.removeAll(forPath: path) }
            for path in affected {
                guard let new = newEntries[path] else { continue }
                var entry = GitIndexEntry(oidHex: new.oid, path: path, mode: new.mode, stage: 0)
                entry.zeroStat()
                index.entries.append(entry)
            }
            index.sortEntries()

            // Write affected target files.
            for path in affected {
                guard let new = newEntries[path] else { continue }
                let abs = joinPath(workDir, path)
                let data: [UInt8]
                do {
                    data = try [UInt8](readBlobData(new.oid))
                } catch {
                    throw GitError.object("\(error)")
                }
                let parent = (abs as NSString).deletingLastPathComponent
                do {
                    if !parent.isEmpty { try createDirectoryAll(parent) }
                } catch {
                    throw GitError.object("\(error)")
                }
                do {
                    try writeBlobPath(abs: abs, data: data, modeBits: new.mode)
                } catch {
                    throw GitError.object("\(error)")
                }
            }

            // Restore snapshots (errors propagate before index/HEAD move).
            for (path, snapshot) in snapshots {
                try snapshot.restore(abs: joinPath(workDir, path))
            }

            try writeIndexState(index)

            if let branchUpdate {
                try applyRefUpdatesTransactionally([
                    RefUpdateRequest(
                        localRef: branchUpdate.fullName,
                        oldOid: branchUpdate.expectedOldOid,
                        newOid: tip)
                ])
                branchCommitted = true
            }

            let headBytes: [UInt8]
            switch head {
            case .symbolic(let full):
                headBytes = Array("ref: \(full)\n".utf8)
            case .direct(let id):
                headBytes = Array("\(id)\n".utf8)
            }
            do {
                try writeAtomic(gitDir.appendingPathComponent("HEAD").path, bytes: headBytes)
            } catch {
                throw GitError.refEdit("\(error)")
            }
        } catch {
            if let branchUpdate {
                if branchCommitted {
                    if let old = branchUpdate.expectedOldOid {
                        _ = try? applyRefUpdatesTransactionally([
                            RefUpdateRequest(
                                localRef: branchUpdate.fullName, oldOid: tip, newOid: old)
                        ])
                    } else {
                        _ = try? applyRefUpdatesTransactionally([
                            RefUpdateRequest(
                                localRef: branchUpdate.fullName,
                                oldOid: tip,
                                newOid: GitHash.zeroOid())
                        ])
                    }
                }
                for (path, snapshot) in snapshots {
                    _ = try? snapshot.restore(abs: joinPath(workDir, path))
                }
                for (path, snapshot) in rollbackAffected {
                    _ = try? snapshot.restore(abs: joinPath(workDir, path))
                }
                let indexPath = gitDir.appendingPathComponent("index").path
                if let priorIndexData {
                    _ = try? writeAtomic(indexPath, data: priorIndexData)
                } else {
                    _ = try? removeFileIfExists(indexPath)
                }
            }
            throw error
        }
    }

    /// Fast-forward the checked-out symbolic branch during a pull: updates
    /// worktree files, the index and the branch ref with conflict checks and
    /// rollback on failure. Callers are responsible for fetch/ancestry checks.
    func checkoutTreeForPullFastForward(
        tip: String,
        branchFullName: String,
        expectedOldOid: String?
    ) throws {
        guard Repository.isValidRefFullName(branchFullName) else {
            throw GitError.invalidRefName("invalid branch reference \"\(branchFullName)\"")
        }
        try checkoutTree(
            tip,
            head: .symbolic(branchFullName),
            branchUpdate: (branchFullName, expectedOldOid))
    }
}
