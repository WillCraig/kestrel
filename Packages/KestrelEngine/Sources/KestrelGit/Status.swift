// Working-tree status: staged (HEAD -> index) and worktree (index ->
// worktree) axes, untracked/ignored directory walk. Ported from
// core/crates/git/src/status.rs.
import Foundation
import Darwin

struct TreeEntryInfo: Equatable {
    var oid: String
    var mode: UInt32
}

struct IndexEntryInfo {
    var oid: String
    var mode: UInt32
    var conflicted: Bool
}

private enum ModeKind {
    case regular
    case symlink
    case gitlink
}

private func modeKind(_ mode: UInt32) -> ModeKind {
    switch mode & 0o170000 {
    case 0o120000: return .symlink
    case 0o160000: return .gitlink
    default: return .regular
    }
}

extension Repository {
    public func status() throws -> [FileStatusEntry] {
        try statusWithOptions(StatusOptions(), cancel: CancelToken())
    }

    public func statusWithOptions(
        _ options: StatusOptions = StatusOptions(),
        cancel: CancelToken = CancelToken()
    ) throws -> [FileStatusEntry] {
        try cancel.check()
        guard let workDir = workDir else {
            throw GitError.object("bare repository has no worktree")
        }

        let headMap: [String: TreeEntryInfo]
        if let treeOid = try headTreeOidIfBorn() {
            var map: [String: TreeEntryInfo] = [:]
            try flattenHeadTree(treeOid, prefix: "", into: &map, cancel: cancel)
            headMap = map
        } else {
            headMap = [:]
        }
        try cancel.check()

        let index = try loadIndexState()
        try cancel.check()
        var indexMap: [String: IndexEntryInfo] = [:]
        for entry in index.entries {
            let mode = entry.mode
            if (mode & 0o170000) == 0o040000 { continue } // sparse cone
            let conflicted = entry.stage != 0
            if var existing = indexMap[entry.path] {
                existing.conflicted = true
                indexMap[entry.path] = existing
            } else {
                indexMap[entry.path] = IndexEntryInfo(
                    oid: entry.oidHex, mode: mode, conflicted: conflicted)
            }
        }
        var entries = computeStaged(head: headMap, index: indexMap)

        // Worktree axis for indexed paths.
        var conflictedPaths = Set<String>()
        for entry in index.entries where entry.stage > 0 {
            conflictedPaths.insert(entry.path)
        }
        for path in conflictedPaths {
            setWorktreeStatus(&entries, path: path, status: .conflicted)
        }
        for entry in index.entries where entry.stage == 0 {
            if conflictedPaths.contains(entry.path) { continue }
            try cancel.check()
            let status = worktreeStatus(for: entry, workDir: workDir)
            setWorktreeStatus(&entries, path: entry.path, status: status)
        }
        try cancel.check()

        // Untracked/ignored directory walk.
        let effectiveMode = resolveUntrackedMode(options.untracked)
        if effectiveMode != .none {
            let trackedPaths = Set(indexMap.keys)
            var trackedDirs = Set<String>()
            for path in trackedPaths {
                let parts = path.split(separator: "/").map(String.init)
                if parts.count > 1 {
                    var prefix = ""
                    for part in parts.dropLast() {
                        prefix = prefix.isEmpty ? part : prefix + "/" + part
                        trackedDirs.insert(prefix)
                    }
                }
            }
            var rootLayers: [GitIgnoreStack.Layer] = []
            let configValues = configValues()
            if let excludes = configValues["core.excludesfile"] {
                let expanded = expandTilde(excludes)
                let url = expanded.hasPrefix("/")
                    ? URL(fileURLWithPath: expanded)
                    : URL(fileURLWithPath: joinPath(workDir, expanded))
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    rootLayers.append(GitIgnoreStack.Layer(
                        base: "", patterns: GitIgnoreStack.patterns(from: text)))
                }
            }
            let excludeURL = commonDir.appendingPathComponent("info/exclude")
            if let text = try? String(contentsOf: excludeURL, encoding: .utf8) {
                rootLayers.append(GitIgnoreStack.Layer(
                    base: "", patterns: GitIgnoreStack.patterns(from: text)))
            }
            let rootStack = GitIgnoreStack(layers: rootLayers)
            let walker = StatusWalker(
                workDir: workDir,
                mode: effectiveMode,
                includeIgnored: options.includeIgnored,
                trackedPaths: trackedPaths,
                trackedDirs: trackedDirs,
                cancel: cancel)
            try walker.walk(relativeDir: "", stack: rootStack) { path, isDirectory, status in
                if status == .ignored {
                    setWorktreeStatus(&entries, path: path, status: .ignored)
                } else {
                    setWorktreeStatus(&entries, path: path, status: .untracked)
                }
                _ = isDirectory
            }
        }
        try cancel.check()

        var result = entries.values.filter {
            $0.indexStatus != .unmodified || $0.worktreeStatus != .unmodified
        }
        result.sort {
            lexicographicallyPrecedesBytes(Array($0.path.utf8), Array($1.path.utf8))
        }
        return result
    }

    public func spawnStatus(_ options: StatusOptions = StatusOptions()) throws -> StatusTask {
        let token = CancelToken()
        let box = ResultBox()
        let thread = Thread { [self] in
            do {
                let entries = try statusWithOptions(options, cancel: token)
                box.finish(.success(entries))
            } catch let error as GitError {
                box.finish(.failure(error))
            } catch {
                box.finish(.failure(.object("\(error)")))
            }
        }
        thread.start()
        return StatusTask(token: token, handle: thread, state: box)
    }

    private func resolveUntrackedMode(_ option: UntrackedFiles) -> UntrackedFiles {
        switch option {
        case .asConfigured:
            let value = configValues()["status.showuntrackedfiles"]?.lowercased()
            switch value {
            case "no": return .none
            case "all": return .files
            default: return .collapsed
            }
        case .none: return .none
        case .collapsed: return .collapsed
        case .files: return .files
        }
    }

    private func flattenHeadTree(
        _ treeOid: String,
        prefix: String,
        into out: inout [String: TreeEntryInfo],
        cancel: CancelToken
    ) throws {
        try cancel.check()
        let treeEntries: [GitTreeEntry]
        do {
            treeEntries = try objectStore.readTree(treeOid)
        } catch {
            throw GitError.object("tree \(treeOid): \(error)")
        }
        for entry in treeEntries {
            try cancel.check()
            let path = prefix.isEmpty ? entry.name : prefix + "/" + entry.name
            if (entry.mode & 0o170000) == 0o040000 {
                try flattenHeadTree(entry.oidHex, prefix: path, into: &out, cancel: cancel)
            } else {
                out[path] = TreeEntryInfo(oid: entry.oidHex, mode: entry.mode)
            }
        }
    }
}

func computeStaged(
    head: [String: TreeEntryInfo],
    index: [String: IndexEntryInfo]
) -> [String: FileStatusEntry] {
    var out: [String: FileStatusEntry] = [:]
    var deleted: [String: [String]] = [:]
    var added: [(String, String, UInt32)] = []

    let indexPaths = index.keys.sorted {
        lexicographicallyPrecedesBytes(Array($0.utf8), Array($1.utf8))
    }
    for path in indexPaths {
        guard let idx = index[path] else { continue }
        let status = classifyStaged(head: head[path], index: idx)
        if status == .added {
            added.append((path, idx.oid, idx.mode))
        } else if status == .unmodified {
            continue
        }
        out[path] = FileStatusEntry(
            path: path, indexStatus: status, worktreeStatus: .unmodified, renameFrom: nil)
    }
    let headPaths = head.keys.sorted {
        lexicographicallyPrecedesBytes(Array($0.utf8), Array($1.utf8))
    }
    for path in headPaths {
        guard let headEntry = head[path], index[path] == nil else { continue }
        let key = "\(headEntry.oid)|\(headEntry.mode)"
        deleted[key, default: []].append(path)
        out[path] = FileStatusEntry(
            path: path, indexStatus: .deleted, worktreeStatus: .unmodified, renameFrom: nil)
    }
    for (path, oid, mode) in added {
        let key = "\(oid)|\(mode)"
        if var queue = deleted[key], !queue.isEmpty {
            let source = queue.removeFirst()
            deleted[key] = queue
            out.removeValue(forKey: source)
            if var entry = out[path] {
                entry.indexStatus = .renamed
                entry.renameFrom = source
                out[path] = entry
            }
        }
    }
    return out
}

func classifyStaged(head: TreeEntryInfo?, index: IndexEntryInfo) -> FileIndexStatus {
    if index.conflicted { return .conflicted }
    guard let head else { return .added }
    if head.oid == index.oid && head.mode == index.mode { return .unmodified }
    if modeKind(head.mode) != modeKind(index.mode) { return .typeChanged }
    return .modified
}

private func setWorktreeStatus(
    _ map: inout [String: FileStatusEntry],
    path: String,
    status: FileWorktreeStatus
) {
    if var existing = map[path] {
        existing.worktreeStatus = status
        map[path] = existing
    } else {
        map[path] = FileStatusEntry(
            path: path, indexStatus: .unmodified, worktreeStatus: status, renameFrom: nil)
    }
}

private func worktreeStatus(for entry: GitIndexEntry, workDir: String) -> FileWorktreeStatus {
    let abs = joinPath(workDir, entry.path)
    var info = stat()
    let exists = lstat(abs, &info) == 0
    if entry.intentToAdd || GitHash.isZeroId(entry.oidHex) {
        return exists ? .intentToAdd : .deleted
    }
    guard exists else { return .deleted }
    let statMode = UInt32(info.st_mode)
    let statKindBits = statMode & 0o170000
    let entryKind = modeKind(entry.mode)

    if entryKind == .gitlink {
        return statKindBits == 0o040000 ? .unmodified : .typeChanged
    }
    let statKind: ModeKind
    switch statKindBits {
    case 0o100000: statKind = .regular
    case 0o120000: statKind = .symlink
    default: return .typeChanged
    }
    if statKind != entryKind { return .typeChanged }

    let st = POSIXStat(
        mode: statMode, size: Int64(info.st_size),
        ctimeSec: UInt32(clamping: info.st_ctimespec.tv_sec),
        ctimeNsec: UInt32(clamping: info.st_ctimespec.tv_nsec),
        mtimeSec: UInt32(clamping: info.st_mtimespec.tv_sec),
        mtimeNsec: UInt32(clamping: info.st_mtimespec.tv_nsec),
        dev: UInt32(clamping: info.st_dev),
        ino: UInt32(clamping: info.st_ino),
        uid: info.st_uid, gid: info.st_gid,
        permissions: statMode & 0o7777)
    let statModeGit: UInt32 = (statKind == .symlink)
        ? 0o120000
        : ((statMode & 0o111) != 0 ? 0o100755 : 0o100644)
    if statModeGit == entry.mode, st.size == Int64(entry.size),
       st.mtimeSec == entry.mtimeSec, st.mtimeNsec == entry.mtimeNsec,
       st.ctimeSec == entry.ctimeSec, st.ctimeNsec == entry.ctimeNsec,
       st.ino == entry.ino, st.dev == entry.dev {
        return .unmodified
    }

    let bytes: [UInt8]
    if statKind == .symlink {
        guard let target = try? readLinkBytes(abs) else { return .modified }
        bytes = target
    } else {
        guard let data = try? readFileBytes(abs) else { return .modified }
        bytes = data
    }
    if GitHash.blobID(for: bytes) != entry.oidHex.lowercased() {
        return .modified
    }
    return statModeGit == entry.mode ? .unmodified : .modified
}

// MARK: - Untracked / ignored directory walker

private final class StatusWalker {
    let workDir: String
    let mode: UntrackedFiles
    let includeIgnored: Bool
    let trackedPaths: Set<String>
    let trackedDirs: Set<String>
    let cancel: CancelToken

    init(
        workDir: String,
        mode: UntrackedFiles,
        includeIgnored: Bool,
        trackedPaths: Set<String>,
        trackedDirs: Set<String>,
        cancel: CancelToken
    ) {
        self.workDir = workDir
        self.mode = mode
        self.includeIgnored = includeIgnored
        self.trackedPaths = trackedPaths
        self.trackedDirs = trackedDirs
        self.cancel = cancel
    }

    private func directoryStack(relativeDir: String, stack: GitIgnoreStack) -> GitIgnoreStack {
        let dirURL = relativeDir.isEmpty ? workDir : joinPath(workDir, relativeDir)
        let gitignoreURL = joinPath(dirURL, ".gitignore")
        let text = try? String(contentsOfFile: gitignoreURL, encoding: .utf8)
        return stack.extended(base: relativeDir, gitignoreText: text)
    }

    func walk(
        relativeDir: String,
        stack: GitIgnoreStack,
        emit: (String, Bool, FileWorktreeStatus) -> Void
    ) throws {
        try cancel.check()
        let dirStack = directoryStack(relativeDir: relativeDir, stack: stack)
        let dirURL = relativeDir.isEmpty ? workDir : joinPath(workDir, relativeDir)
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: dirURL) else {
            return
        }
        let sortedChildren = children.sorted {
            lexicographicallyPrecedesBytes(Array($0.utf8), Array($1.utf8))
        }
        for name in sortedChildren {
            try cancel.check()
            if name == ".git" { continue }
            let relPath = relativeDir.isEmpty ? name : relativeDir + "/" + name
            let abs = joinPath(dirURL, name)
            guard let st = lstatPath(abs) else { continue }
            let kindBits = st.mode & 0o170000
            let isDir = kindBits == 0o040000
            let ignored = dirStack.isIgnored(path: relPath, isDirectory: isDir)

            if isDir {
                let hasTracked = trackedDirs.contains(relPath)
                let nestedRepo = lstatExists(joinPath(abs, ".git"))
                if ignored {
                    if dirStack.hasNegations || includeIgnored {
                        if includeIgnored && mode == .collapsed && !dirStack.hasNegations {
                            emit(relPath, true, .ignored)
                        } else {
                            try walk(relativeDir: relPath, stack: dirStack, emit: emit)
                        }
                    }
                    continue
                }
                if nestedRepo {
                    if !hasTracked {
                        emit(relPath, true, .untracked)
                        continue
                    }
                }
                if !hasTracked && mode == .collapsed {
                    if try containsUntracked(relativeDir: relPath, stack: dirStack) {
                        emit(relPath, true, .untracked)
                    }
                    continue
                }
                try walk(relativeDir: relPath, stack: dirStack, emit: emit)
            } else {
                if trackedPaths.contains(relPath) { continue }
                if ignored {
                    if includeIgnored { emit(relPath, false, .ignored) }
                } else {
                    emit(relPath, false, .untracked)
                }
            }
        }
    }

    private func containsUntracked(relativeDir: String, stack: GitIgnoreStack) throws -> Bool {
        try cancel.check()
        let dirStack = directoryStack(relativeDir: relativeDir, stack: stack)
        let dirURL = relativeDir.isEmpty ? workDir : joinPath(workDir, relativeDir)
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: dirURL) else {
            return false
        }
        for name in children {
            try cancel.check()
            if name == ".git" { continue }
            let relPath = relativeDir.isEmpty ? name : relativeDir + "/" + name
            let abs = joinPath(dirURL, name)
            guard let st = lstatPath(abs) else { continue }
            let kindBits = st.mode & 0o170000
            let isDir = kindBits == 0o040000
            let ignored = dirStack.isIgnored(path: relPath, isDirectory: isDir)
            if isDir {
                if lstatExists(joinPath(abs, ".git")) && !ignored {
                    if !trackedDirs.contains(relPath) { return true }
                }
                if ignored && !dirStack.hasNegations { continue }
                if try containsUntracked(relativeDir: relPath, stack: dirStack) { return true }
            } else {
                if trackedPaths.contains(relPath) { continue }
                if !ignored { return true }
            }
        }
        return false
    }
}
