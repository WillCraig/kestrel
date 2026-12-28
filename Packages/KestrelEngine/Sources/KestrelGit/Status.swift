import Darwin
// Working-tree status: staged (HEAD -> index) and worktree (index ->
// worktree) axes, untracked/ignored directory walk. Ported from
// core/crates/git/src/status.rs. Paths are byte strings throughout so
// non-UTF-8 file names round-trip losslessly (the `path` String field on
// FileStatusEntry is a lossy display view).
import Foundation
import KestrelSupport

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
        let workDirBytes = Array(workDir.utf8)

        let headMap: [[UInt8]: TreeEntryInfo]
        if let treeOid = try headTreeOidIfBorn() {
            var map: [[UInt8]: TreeEntryInfo] = [:]
            try flattenHeadTree(treeOid, prefixBytes: [], into: &map, cancel: cancel)
            headMap = map
        } else {
            headMap = [:]
        }
        try cancel.check()

        let index = try loadIndexState()
        try cancel.check()
        var indexMap: [[UInt8]: IndexEntryInfo] = [:]
        for entry in index.entries {
            let mode = entry.mode
            if (mode & 0o170000) == 0o040000 { continue }  // sparse cone
            let conflicted = entry.stage != 0
            if var existing = indexMap[entry.pathBytes] {
                existing.conflicted = true
                indexMap[entry.pathBytes] = existing
            } else {
                indexMap[entry.pathBytes] = IndexEntryInfo(
                    oid: entry.oidHex, mode: mode, conflicted: conflicted)
            }
        }
        var entries = computeStagedBytes(head: headMap, index: indexMap)

        // Worktree axis for indexed paths.
        var conflictedPaths = Set<[UInt8]>()
        for entry in index.entries where entry.stage > 0 {
            conflictedPaths.insert(entry.pathBytes)
        }
        for path in conflictedPaths {
            setWorktreeStatus(&entries, pathBytes: path, status: .conflicted, mode: nil)
        }
        for entry in index.entries where entry.stage == 0 {
            if conflictedPaths.contains(entry.pathBytes) { continue }
            try cancel.check()
            let check = worktreeCheck(for: entry, workDirBytes: workDirBytes)
            if entries[entry.pathBytes] == nil {
                entries[entry.pathBytes] = FileStatusEntry(
                    pathBytes: entry.pathBytes,
                    indexStatus: .unmodified,
                    worktreeStatus: .unmodified,
                    renameFromBytes: nil,
                    indexMode: entry.mode,
                    worktreeMode: nil)
            }
            setWorktreeStatus(
                &entries, pathBytes: entry.pathBytes,
                status: check.status, mode: check.mode)
        }
        try cancel.check()

        // Untracked/ignored directory walk.
        let effectiveMode = resolveUntrackedMode(options.untracked)
        if effectiveMode != .none {
            let trackedPaths = Set(indexMap.keys)
            var trackedDirs = Set<[UInt8]>()
            for path in trackedPaths {
                let parts = path.split(separator: UInt8(ascii: "/")).map { Array($0) }
                if parts.count > 1 {
                    var prefix: [UInt8] = []
                    for part in parts.dropLast() {
                        if !prefix.isEmpty { prefix.append(UInt8(ascii: "/")) }
                        prefix.append(contentsOf: part)
                        trackedDirs.insert(prefix)
                    }
                }
            }
            var rootLayers: [GitIgnoreStack.Layer] = []
            let configValues = configValues()
            if let excludes = configValues["core.excludesfile"] {
                let expanded = expandTilde(excludes)
                let url =
                    expanded.hasPrefix("/")
                    ? URL(fileURLWithPath: expanded)
                    : URL(fileURLWithPath: joinPath(workDir, expanded))
                if let text = try? String(contentsOf: url, encoding: .utf8) {
                    rootLayers.append(
                        GitIgnoreStack.Layer(
                            base: "", patterns: GitIgnoreStack.patterns(from: text)))
                }
            }
            let excludeURL = commonDir.appendingPathComponent("info/exclude")
            if let text = try? String(contentsOf: excludeURL, encoding: .utf8) {
                rootLayers.append(
                    GitIgnoreStack.Layer(
                        base: "", patterns: GitIgnoreStack.patterns(from: text)))
            }
            let rootStack = GitIgnoreStack(layers: rootLayers)
            let walker = StatusWalker(
                workDirBytes: workDirBytes,
                mode: effectiveMode,
                includeIgnored: options.includeIgnored,
                trackedPaths: trackedPaths,
                trackedDirs: trackedDirs,
                cancel: cancel)
            try walker.walk(relativeDirBytes: [], stack: rootStack) {
                pathBytes, isDirectory, status in
                if status == .ignored {
                    setWorktreeStatus(&entries, pathBytes: pathBytes, status: .ignored, mode: nil)
                } else {
                    setWorktreeStatus(&entries, pathBytes: pathBytes, status: .untracked, mode: nil)
                }
                _ = isDirectory
            }
        }
        try cancel.check()

        var result = entries.values.filter {
            $0.indexStatus != .unmodified || $0.worktreeStatus != .unmodified
        }
        result.sort {
            lexicographicallyPrecedesBytes($0.pathBytes, $1.pathBytes)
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
        prefixBytes: [UInt8],
        into out: inout [[UInt8]: TreeEntryInfo],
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
            var pathBytes = prefixBytes
            if !pathBytes.isEmpty { pathBytes.append(UInt8(ascii: "/")) }
            pathBytes.append(contentsOf: entry.nameBytes)
            if (entry.mode & 0o170000) == 0o040000 {
                try flattenHeadTree(
                    entry.oidHex, prefixBytes: pathBytes, into: &out, cancel: cancel)
            } else {
                out[pathBytes] = TreeEntryInfo(oid: entry.oidHex, mode: entry.mode)
            }
        }
    }
}

/// String-keyed compatibility wrapper for unit tests and callers that
/// only handle UTF-8 paths. Repository code uses the byte overloads.
func computeStaged(
    head: [String: TreeEntryInfo],
    index: [String: IndexEntryInfo]
) -> [String: FileStatusEntry] {
    var byteHead: [[UInt8]: TreeEntryInfo] = [:]
    for (key, value) in head { byteHead[Array(key.utf8)] = value }
    var byteIndex: [[UInt8]: IndexEntryInfo] = [:]
    for (key, value) in index { byteIndex[Array(key.utf8)] = value }
    let staged = computeStagedBytes(head: byteHead, index: byteIndex)
    var out: [String: FileStatusEntry] = [:]
    for (key, value) in staged {
        out[String(decoding: key, as: UTF8.self)] = value
    }
    return out
}

func computeStagedBytes(
    head: [[UInt8]: TreeEntryInfo],
    index: [[UInt8]: IndexEntryInfo]
) -> [[UInt8]: FileStatusEntry] {
    var out: [[UInt8]: FileStatusEntry] = [:]
    var deleted: [String: [[UInt8]]] = [:]
    var added: [([UInt8], IndexEntryInfo)] = []

    let indexPaths = index.keys.sorted {
        lexicographicallyPrecedesBytes($0, $1)
    }
    for path in indexPaths {
        guard let idx = index[path] else { continue }
        let status = classifyStaged(head: head[path], index: idx)
        if status == .added {
            added.append((path, idx))
        } else if status == .unmodified {
            continue
        }
        out[path] = FileStatusEntry(
            pathBytes: path, indexStatus: status, worktreeStatus: .unmodified,
            renameFromBytes: nil, indexMode: idx.mode, worktreeMode: nil)
    }
    let headPaths = head.keys.sorted {
        lexicographicallyPrecedesBytes($0, $1)
    }
    for path in headPaths {
        guard let headEntry = head[path], index[path] == nil else { continue }
        let key = "\(headEntry.oid)|\(headEntry.mode)"
        deleted[key, default: []].append(path)
        out[path] = FileStatusEntry(
            pathBytes: path, indexStatus: .deleted, worktreeStatus: .unmodified,
            renameFromBytes: nil, indexMode: nil, worktreeMode: nil)
    }
    for (path, idx) in added {
        let key = "\(idx.oid)|\(idx.mode)"
        if var queue = deleted[key], !queue.isEmpty {
            let source = queue.removeFirst()
            deleted[key] = queue
            out.removeValue(forKey: source)
            if var entry = out[path] {
                entry.indexStatus = .renamed
                entry.renameFromBytes = source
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
    _ map: inout [[UInt8]: FileStatusEntry],
    pathBytes: [UInt8],
    status: FileWorktreeStatus,
    mode: UInt32?
) {
    if var existing = map[pathBytes] {
        existing.worktreeStatus = status
        if let mode { existing.worktreeMode = mode }
        map[pathBytes] = existing
    } else {
        map[pathBytes] = FileStatusEntry(
            pathBytes: pathBytes, indexStatus: .unmodified, worktreeStatus: status,
            renameFromBytes: nil, indexMode: nil, worktreeMode: mode)
    }
}

private struct WorktreeCheck {
    var status: FileWorktreeStatus
    var mode: UInt32?
}

private func statGitMode(_ rawMode: UInt32) -> UInt32? {
    let kind = rawMode & 0o170000
    if kind == 0o100000 {
        return (rawMode & 0o111) != 0 ? 0o100755 : 0o100644
    }
    if kind == 0o120000 { return 0o120000 }
    return nil
}

private func worktreeCheck(for entry: GitIndexEntry, workDirBytes: [UInt8]) -> WorktreeCheck {
    let abs = joinBytes(workDirBytes, entry.pathBytes)
    let info = lstatBytes(abs)
    let exists = info != nil
    let observedMode = info.flatMap { statGitMode($0.mode) }
    if entry.intentToAdd || GitHash.isZeroId(entry.oidHex) {
        return WorktreeCheck(status: exists ? .intentToAdd : .deleted, mode: observedMode)
    }
    guard let info else { return WorktreeCheck(status: .deleted, mode: nil) }
    let statMode = info.mode
    let statKindBits = statMode & 0o170000
    let entryKind = modeKind(entry.mode)

    if entryKind == .gitlink {
        if statKindBits == 0o040000 {
            return WorktreeCheck(status: .unmodified, mode: 0o160000)
        }
        return WorktreeCheck(status: .typeChanged, mode: observedMode)
    }
    let statKind: ModeKind
    switch statKindBits {
    case 0o100000: statKind = .regular
    case 0o120000: statKind = .symlink
    default: return WorktreeCheck(status: .typeChanged, mode: nil)
    }
    if statKind != entryKind { return WorktreeCheck(status: .typeChanged, mode: observedMode) }

    let statModeGit: UInt32 =
        (statKind == .symlink)
        ? 0o120000
        : ((statMode & 0o111) != 0 ? 0o100755 : 0o100644)
    if statModeGit == entry.mode, UInt32(clamping: info.size) == entry.size,
        info.mtimeSec == entry.mtimeSec, info.mtimeNsec == entry.mtimeNsec,
        info.ctimeSec == entry.ctimeSec, info.ctimeNsec == entry.ctimeNsec,
        info.ino == entry.ino, info.dev == entry.dev
    {
        return WorktreeCheck(status: .unmodified, mode: statModeGit)
    }

    let bytes: [UInt8]
    if statKind == .symlink {
        guard let target = try? readLinkBytesRaw(abs) else {
            return WorktreeCheck(status: .modified, mode: statModeGit)
        }
        bytes = target
    } else {
        guard let data = try? readFileBytesRaw(abs) else {
            return WorktreeCheck(status: .modified, mode: statModeGit)
        }
        bytes = data
    }
    if GitHash.blobID(for: bytes) != entry.oidHex.lowercased() {
        return WorktreeCheck(status: .modified, mode: statModeGit)
    }
    return WorktreeCheck(
        status: statModeGit == entry.mode ? .unmodified : .modified, mode: statModeGit)
}

// MARK: - Untracked / ignored directory walker (raw byte names)

private final class StatusWalker {
    let workDirBytes: [UInt8]
    let mode: UntrackedFiles
    let includeIgnored: Bool
    let trackedPaths: Set<[UInt8]>
    let trackedDirs: Set<[UInt8]>
    let cancel: CancelToken

    init(
        workDirBytes: [UInt8],
        mode: UntrackedFiles,
        includeIgnored: Bool,
        trackedPaths: Set<[UInt8]>,
        trackedDirs: Set<[UInt8]>,
        cancel: CancelToken
    ) {
        self.workDirBytes = workDirBytes
        self.mode = mode
        self.includeIgnored = includeIgnored
        self.trackedPaths = trackedPaths
        self.trackedDirs = trackedDirs
        self.cancel = cancel
    }

    private func directoryStack(relativeDir: [UInt8], stack: GitIgnoreStack) -> GitIgnoreStack {
        let dirBytes = relativeDir.isEmpty ? workDirBytes : joinBytes(workDirBytes, relativeDir)
        let gitignoreBytes = joinBytes(dirBytes, Array(".gitignore".utf8))
        let text = try? String(decoding: readFileBytesRaw(gitignoreBytes), as: UTF8.self)
        return stack.extended(
            base: String(decoding: relativeDir, as: UTF8.self), gitignoreText: text)
    }

    func walk(
        relativeDirBytes: [UInt8],
        stack: GitIgnoreStack,
        emit: ([UInt8], Bool, FileWorktreeStatus) -> Void
    ) throws {
        try cancel.check()
        let dirStack = directoryStack(relativeDir: relativeDirBytes, stack: stack)
        let dirBytes =
            relativeDirBytes.isEmpty
            ? workDirBytes
            : joinBytes(workDirBytes, relativeDirBytes)
        guard let children = directoryEntryNamesBytes(dirBytes) else { return }
        let sortedChildren = children.sorted {
            lexicographicallyPrecedesBytes($0, $1)
        }
        for nameBytes in sortedChildren {
            try cancel.check()
            if nameBytes == Array(".git".utf8) { continue }
            let relPathBytes: [UInt8]
            if relativeDirBytes.isEmpty {
                relPathBytes = nameBytes
            } else {
                relPathBytes = joinBytes(relativeDirBytes, nameBytes)
            }
            let abs = joinBytes(dirBytes, nameBytes)
            guard let st = lstatBytes(abs) else { continue }
            let kindBits = st.mode & 0o170000
            let isDir = kindBits == 0o040000
            // A tracked gitlink (mode 160000) is never recursed into
            // and its submodule worktree is reported through the entry
            // itself, not as untracked files.
            if isDir && trackedPaths.contains(relPathBytes) { continue }
            let relDisplay = String(decoding: relPathBytes, as: UTF8.self)
            let ignored = dirStack.isIgnored(path: relDisplay, isDirectory: isDir)

            if isDir {
                let hasTracked = trackedDirs.contains(relPathBytes)
                let nestedRepo = lstatExistsBytes(joinBytes(abs, Array(".git".utf8)))
                if ignored {
                    if dirStack.hasNegations || includeIgnored {
                        if includeIgnored && mode == .collapsed && !dirStack.hasNegations {
                            emit(relPathBytes, true, .ignored)
                        } else {
                            try walk(
                                relativeDirBytes: relPathBytes, stack: dirStack, emit: emit)
                        }
                    }
                    continue
                }
                if nestedRepo {
                    if !hasTracked {
                        emit(relPathBytes, true, .untracked)
                        continue
                    }
                }
                if !hasTracked && mode == .collapsed {
                    if try containsUntracked(
                        relativeDirBytes: relPathBytes, stack: dirStack)
                    {
                        emit(relPathBytes, true, .untracked)
                    }
                    continue
                }
                try walk(relativeDirBytes: relPathBytes, stack: dirStack, emit: emit)
            } else {
                if trackedPaths.contains(relPathBytes) { continue }
                if ignored {
                    if includeIgnored { emit(relPathBytes, false, .ignored) }
                } else {
                    emit(relPathBytes, false, .untracked)
                }
            }
        }
    }

    private func containsUntracked(
        relativeDirBytes: [UInt8],
        stack: GitIgnoreStack
    ) throws -> Bool {
        try cancel.check()
        let dirStack = directoryStack(relativeDir: relativeDirBytes, stack: stack)
        let dirBytes =
            relativeDirBytes.isEmpty
            ? workDirBytes
            : joinBytes(workDirBytes, relativeDirBytes)
        guard let children = directoryEntryNamesBytes(dirBytes) else { return false }
        for nameBytes in children {
            try cancel.check()
            if nameBytes == Array(".git".utf8) { continue }
            let relPathBytes: [UInt8]
            if relativeDirBytes.isEmpty {
                relPathBytes = nameBytes
            } else {
                relPathBytes = joinBytes(relativeDirBytes, nameBytes)
            }
            let abs = joinBytes(dirBytes, nameBytes)
            guard let st = lstatBytes(abs) else { continue }
            let kindBits = st.mode & 0o170000
            let isDir = kindBits == 0o040000
            if isDir && trackedPaths.contains(relPathBytes) { continue }
            let relDisplay = String(decoding: relPathBytes, as: UTF8.self)
            let ignored = dirStack.isIgnored(path: relDisplay, isDirectory: isDir)
            if isDir {
                if lstatExistsBytes(joinBytes(abs, Array(".git".utf8))) && !ignored {
                    if !trackedDirs.contains(relPathBytes) { return true }
                }
                if ignored && !dirStack.hasNegations { continue }
                if try containsUntracked(
                    relativeDirBytes: relPathBytes, stack: dirStack)
                {
                    return true
                }
            } else {
                if trackedPaths.contains(relPathBytes) { continue }
                if !ignored { return true }
            }
        }
        return false
    }
}
