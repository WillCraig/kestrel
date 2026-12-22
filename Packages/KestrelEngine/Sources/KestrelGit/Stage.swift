// Staging/unstaging files and hunks and discarding hunks/files.
// Ported from core/crates/git/src/stage.rs.
import Foundation
import Darwin

// MARK: - Pure hunk transforms

public func applyHunksTo(oldText: String, newText: String, hunks: [Hunk]) throws -> String {
    let oldLines = splitLines(oldText)
    let newLines = splitLines(newText)
    try validateHunks(hunks, oldLen: oldLines.count, newLen: newLines.count)
    var out: [String] = []
    out.reserveCapacity(oldLines.count)
    var cursor = 0
    for hunk in hunks {
        if cursor < hunk.oldRange.lowerBound {
            out.append(contentsOf: oldLines[cursor..<hunk.oldRange.lowerBound])
        }
        out.append(contentsOf: newLines[hunk.newRange.lowerBound..<hunk.newRange.upperBound])
        cursor = hunk.oldRange.upperBound
    }
    if cursor < oldLines.count {
        out.append(contentsOf: oldLines[cursor..<oldLines.count])
    }
    return out.joined()
}

public func stageHunkText(indexText: String, worktreeText: String, hunks: [Hunk]) throws -> String {
    try applyHunksTo(oldText: indexText, newText: worktreeText, hunks: hunks)
}

public func unstageHunkText(headText: String, indexText: String, hunks: [Hunk]) throws -> String {
    try applyHunksTo(oldText: indexText, newText: headText, hunks: swapHunks(hunks))
}

public func discardHunkText(indexText: String, worktreeText: String, hunks: [Hunk]) throws -> String {
    try applyHunksTo(oldText: worktreeText, newText: indexText, hunks: swapHunks(hunks))
}

func swapHunks(_ hunks: [Hunk]) -> [Hunk] {
    hunks.map { Hunk(oldRange: $0.newRange, newRange: $0.oldRange) }
}

func validateHunks(_ hunks: [Hunk], oldLen: Int, newLen: Int) throws {
    var prevOldEnd = 0
    var prevNewEnd = 0
    for (index, hunk) in hunks.enumerated() {
        let oldStart = hunk.oldRange.lowerBound
        let oldEnd = hunk.oldRange.upperBound
        let newStart = hunk.newRange.lowerBound
        let newEnd = hunk.newRange.upperBound
        let degenerate = oldStart == oldEnd && newStart == newEnd
        let outOfBounds = oldStart > oldEnd || newStart > newEnd
            || oldStart < 0 || newStart < 0
            || oldEnd > oldLen || newEnd > newLen
        let overlapping = oldStart < prevOldEnd || newStart < prevNewEnd
        if degenerate || outOfBounds || overlapping {
            throw GitError.invalidHunk(
                "hunk \(index) (\(hunk.oldRange) -> \(hunk.newRange)) is invalid "
                + "for texts of \(oldLen) and \(newLen) lines")
        }
        prevOldEnd = oldEnd
        prevNewEnd = newEnd
    }
}

func verifyHunksCurrent(oldText: String, newText: String, hunks: [Hunk]) throws {
    let current = diffTexts(oldText, newText)
    for hunk in hunks where !current.contains(hunk) {
        throw GitError.invalidHunk(
            "hunk (\(hunk.oldRange) -> \(hunk.newRange)) is stale: it is not in the current diff")
    }
}

// MARK: - Path validation

/// Validates and normalizes a repository-relative path into git's byte
/// form (`/`-joined components, `./` removed).
public func relPathBytes(_ path: String) throws -> [UInt8] {
    func invalid(_ why: String) -> GitError {
        .invalidPath("\(path) \(why)")
    }
    if path.isEmpty { throw invalid("is empty") }
    if path.hasPrefix("/") { throw invalid("is absolute") }
    if path.utf8.contains(0) { throw invalid("contains a NUL byte") }
    var parts: [[UInt8]] = []
    for component in path.split(separator: "/", omittingEmptySubsequences: true) {
        let text = String(component)
        if text == "." {
            continue
        } else if text == ".." {
            throw invalid("contains `..`")
        } else {
            parts.append(Array(component.utf8))
        }
    }
    if parts.isEmpty { throw invalid("is empty") }
    if parts[0] == Array(".git".utf8) { throw invalid("points into `.git/`") }
    var out: [UInt8] = []
    for (index, part) in parts.enumerated() {
        if index > 0 { out.append(UInt8(ascii: "/")) }
        out.append(contentsOf: part)
    }
    return out
}

func relPathString(_ path: String) throws -> String {
    String(decoding: try relPathBytes(path), as: UTF8.self)
}

// MARK: - Staging helpers

private enum StagedWorktreeFile {
    case blob(oid: String, mode: UInt32)
    case deleted
}

private func worktreeModeOf(_ st: POSIXStat) -> UInt32 {
    (st.mode & 0o100) != 0 ? 0o100755 : 0o100644
}

private func worktreeIndexMode(_ abs: String) -> UInt32? {
    guard let st = lstatPath(abs) else { return nil }
    let kind = st.mode & 0o170000
    if kind == 0o120000 { return 0o120000 }
    if kind == 0o100000 { return worktreeModeOf(st) }
    return nil
}

private func stageOneWorktreeFile(repo: Repository, abs: String, rel: String) throws -> StagedWorktreeFile {
    var info = stat()
    if lstat(abs, &info) != 0 {
        if errno == ENOENT { return .deleted }
        throw GitError.io("stat worktree file: \(errnoString())")
    }
    let st = POSIXStat(
        mode: UInt32(info.st_mode), size: Int64(info.st_size),
        ctimeSec: 0, ctimeNsec: 0, mtimeSec: 0, mtimeNsec: 0,
        dev: 0, ino: 0, uid: 0, gid: 0, permissions: UInt32(info.st_mode) & 0o7777)
    let kind = st.mode & 0o170000
    if kind == 0o120000 {
        let target: [UInt8]
        do {
            target = try readLinkBytes(abs)
        } catch {
            throw GitError.io("read symlink target: \(error)")
        }
        let oid = try repo.writeBlob(target)
        return .blob(oid: oid, mode: 0o120000)
    }
    if kind == 0o040000 {
        throw GitError.invalidPath("\(rel) is a directory; stage its files individually")
    }
    if kind != 0o100000 {
        throw GitError.invalidPath("\(rel) is not a regular file")
    }
    let bytes: [UInt8]
    do {
        bytes = try readFileBytes(abs)
    } catch {
        throw GitError.io("read worktree file: \(error)")
    }
    let oid = try repo.writeBlob(bytes)
    return .blob(oid: oid, mode: worktreeModeOf(st))
}

/// Worktree content as UTF-8 text for hunk operations: missing file is
/// empty, symlink contributes its target, anything else must be UTF-8.
private func worktreeText(_ abs: String, rel: String) throws -> String {
    var info = stat()
    if lstat(abs, &info) != 0 {
        if errno == ENOENT { return "" }
        throw GitError.io("stat worktree file: \(errnoString())")
    }
    let kind = UInt32(info.st_mode) & 0o170000
    let bytes: [UInt8]
    if kind == 0o120000 {
        do {
            bytes = try readLinkBytes(abs)
        } catch {
            throw GitError.io("read symlink target: \(error)")
        }
    } else if kind == 0o100000 {
        do {
            bytes = try readFileBytes(abs)
        } catch {
            throw GitError.io("read worktree file: \(error)")
        }
    } else {
        throw GitError.invalidPath("\(rel) is not a regular file")
    }
    guard let text = String(data: Data(bytes), encoding: .utf8) else {
        throw GitError.binaryFile(rel)
    }
    return text
}

private func refuseReadonlyWorktreeFile(_ abs: String, display: String) throws {
    guard let st = lstatPath(abs) else { return }
    guard (st.mode & 0o170000) == 0o100000 else { return }
    if st.permissions & 0o222 == 0 {
        throw GitError.io(
            "refusing to discard hunks in read-only file \(display): Permission denied (chmod +w and retry)")
    }
}

// MARK: - Repository staging API

extension Repository {
    public func stageFile(_ path: String) throws {
        try stageFiles([path])
    }

    /// Stage several files with a single atomic index write.
    public func stageFiles(_ paths: [String]) throws {
        let workDir = try requireWorktree()
        let rels = try paths.map { String(decoding: try relPathBytes($0), as: UTF8.self) }
        if rels.isEmpty { return }
        for rel in rels {
            try refuseSymlinkedParentPath(workDir: workDir, rel: rel)
        }
        var state = try loadIndexState()
        for rel in rels {
            let abs = joinPath(workDir, rel)
            switch try stageOneWorktreeFile(repo: self, abs: abs, rel: rel) {
            case .blob(let oid, let mode):
                upsertEntry(&state, rel: rel, oid: oid, mode: mode)
            case .deleted:
                state.removeAll(forPath: rel)
            }
        }
        try sortAndWriteIndex(&state)
    }

    public func unstageFile(_ path: String) throws {
        try unstageFiles([path])
    }

    /// Unstage several files with a single atomic index write.
    public func unstageFiles(_ paths: [String]) throws {
        _ = try requireWorktree()
        let rels = try paths.map { String(decoding: try relPathBytes($0), as: UTF8.self) }
        if rels.isEmpty { return }
        var state = try loadIndexState()
        for rel in rels {
            if let head = try headEntry(rel) {
                upsertEntry(&state, rel: rel, oid: head.oid, mode: head.mode)
            } else {
                state.removeAll(forPath: rel)
            }
        }
        try sortAndWriteIndex(&state)
    }

    public func stageHunk(_ path: String, _ hunk: Hunk) throws {
        try stageHunks(path, [hunk])
    }

    public func stageHunks(_ path: String, _ hunks: [Hunk]) throws {
        let workDir = try requireWorktree()
        let rel = try relPathString(path)
        if hunks.isEmpty { return }
        try refuseSymlinkedParentPath(workDir: workDir, rel: rel)
        let abs = joinPath(workDir, rel)
        var state = try loadIndexState()
        try rejectConflicted(state, rel: rel)
        let indexContent = try indexText(state, rel: rel)
        let worktreeContent = try worktreeText(abs, rel: rel)
        try verifyHunksCurrent(oldText: indexContent, newText: worktreeContent, hunks: hunks)
        let newText = try applyHunksTo(oldText: indexContent, newText: worktreeContent, hunks: hunks)
        let oid = try writeBlob(Array(newText.utf8))
        let mode = indexMode(state, rel: rel) ?? worktreeIndexMode(abs) ?? 0o100644
        upsertEntry(&state, rel: rel, oid: oid, mode: mode)
        try sortAndWriteIndex(&state)
    }

    public func unstageHunk(_ path: String, _ hunk: Hunk) throws {
        try unstageHunks(path, [hunk])
    }

    public func unstageHunks(_ path: String, _ hunks: [Hunk]) throws {
        _ = try requireWorktree()
        let rel = try relPathString(path)
        if hunks.isEmpty { return }
        var state = try loadIndexState()
        try rejectConflicted(state, rel: rel)
        let head = try headEntry(rel)
        let headContent = try (head.map { try blobText($0.oid, rel: rel) } ?? "")
        let indexContent = try indexText(state, rel: rel)
        try verifyHunksCurrent(oldText: headContent, newText: indexContent, hunks: hunks)
        let newText = try unstageHunkText(
            headText: headContent, indexText: indexContent, hunks: hunks)
        let oid = try writeBlob(Array(newText.utf8))
        let mode = indexMode(state, rel: rel) ?? head?.mode ?? 0o100644
        upsertEntry(&state, rel: rel, oid: oid, mode: mode)
        try sortAndWriteIndex(&state)
    }

    public func discardHunk(_ path: String, _ hunk: Hunk, confirmed: Bool) throws {
        try discardHunks(path, [hunk], confirmed: confirmed)
    }

    public func discardHunks(_ path: String, _ hunks: [Hunk], confirmed: Bool) throws {
        if !confirmed { throw GitError.confirmationRequired }
        let workDir = try requireWorktree()
        let rel = try relPathString(path)
        if hunks.isEmpty { return }
        try refuseSymlinkedParentPath(workDir: workDir, rel: rel)
        let abs = joinPath(workDir, rel)
        if lstatIsSymlink(abs) {
            throw GitError.invalidPath("refusing to discard hunks in symlink \(path)")
        }
        try refuseReadonlyWorktreeFile(abs, display: path)
        let state = try loadIndexState()
        try rejectConflicted(state, rel: rel)
        let indexContent = try indexText(state, rel: rel)
        let worktreeContent = try worktreeText(abs, rel: rel)
        try verifyHunksCurrent(oldText: indexContent, newText: worktreeContent, hunks: hunks)
        let newText = try discardHunkText(
            indexText: indexContent, worktreeText: worktreeContent, hunks: hunks)
        let bytes = Array(newText.utf8)
        var info = stat()
        if lstat(abs, &info) == 0 {
            do {
                try writeAtomic(abs, bytes: bytes)
            } catch {
                throw GitError.io("writing worktree file: \(error)")
            }
        } else if errno == ENOENT {
            if newText.isEmpty { return }
            let parent = (abs as NSString).deletingLastPathComponent
            do {
                if !parent.isEmpty { try createDirectoryAll(parent) }
                try writeAtomic(abs, bytes: bytes)
            } catch let error as IOFailure where error.message.hasPrefix("create directory") {
                throw GitError.io("creating parent directories: \(error)")
            } catch {
                throw GitError.io("writing worktree file: \(error)")
            }
        } else {
            throw GitError.io("stat worktree file: \(errnoString())")
        }
    }

    public func discardFile(_ path: String, confirmed: Bool) throws {
        if !confirmed { throw GitError.confirmationRequired }
        let workDir = try requireWorktree()
        let rel = try relPathString(path)
        try refuseSymlinkedParentPath(workDir: workDir, rel: rel)
        let abs = joinPath(workDir, rel)
        if lstatIsSymlink(abs) {
            throw GitError.invalidPath("refusing to discard symlink \(path)")
        }
        let state = try loadIndexState()
        try rejectConflicted(state, rel: rel)
        if indexModeAndOid(state, rel: rel) != nil {
            try refuseReadonlyWorktreeFile(abs, display: path)
            let indexContent = try indexText(state, rel: rel)
            let bytes = Array(indexContent.utf8)
            var info = stat()
            if lstat(abs, &info) == 0 {
                do {
                    try writeAtomic(abs, bytes: bytes)
                } catch {
                    throw GitError.io("writing worktree file: \(error)")
                }
            } else if errno == ENOENT {
                if indexContent.isEmpty { return }
                let parent = (abs as NSString).deletingLastPathComponent
                do {
                    if !parent.isEmpty { try createDirectoryAll(parent) }
                    try writeAtomic(abs, bytes: bytes)
                } catch let error as IOFailure where error.message.hasPrefix("create directory") {
                    throw GitError.io("creating parent directories: \(error)")
                } catch {
                    throw GitError.io("writing worktree file: \(error)")
                }
            } else {
                throw GitError.io("stat worktree file: \(errnoString())")
            }
        } else {
            do {
                try removeFileIfExists(abs)
            } catch {
                throw GitError.io("removing untracked file: \(error)")
            }
        }
    }
}

// MARK: - Shared index helpers (internal)

extension Repository {
    func requireWorktree() throws -> String {
        guard let workDir = workDir else { throw GitError.bareRepository }
        return workDir
    }

    func rejectConflicted(_ state: GitIndex, rel: String) throws {
        if state.entries.contains(where: { $0.path == rel && $0.stage > 0 }) {
            throw GitError.unmergedEntries(rel)
        }
    }

    func indexModeAndOid(_ state: GitIndex, rel: String) -> (oid: String, mode: UInt32)? {
        guard let entry = state.entry(forPath: rel) else { return nil }
        return (entry.oidHex, entry.mode)
    }

    func indexMode(_ state: GitIndex, rel: String) -> UInt32? {
        indexModeAndOid(state, rel: rel)?.mode
    }

    func indexText(_ state: GitIndex, rel: String) throws -> String {
        guard let pair = indexModeAndOid(state, rel: rel) else { return "" }
        return try blobText(pair.oid, rel: rel)
    }

    func blobText(_ oid: String, rel: String) throws -> String {
        let data: Data
        do {
            data = try readBlobData(oid)
        } catch {
            throw GitError.object("object \(oid): \(error)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitError.binaryFile(rel)
        }
        return text
    }

    func upsertEntry(_ state: inout GitIndex, rel: String, oid: String, mode: UInt32) {
        if let index = state.entries.firstIndex(where: { $0.path == rel && $0.stage == 0 }) {
            state.entries[index].oidHex = oid
            state.entries[index].mode = mode
            state.entries[index].zeroStat()
            state.entries[index].stage = 0
            state.entries[index].intentToAdd = false
            state.entries[index].assumeValid = state.entries[index].assumeValid
        } else {
            state.removeAll(forPath: rel)
            var entry = GitIndexEntry(oidHex: oid, path: rel, mode: mode, stage: 0)
            entry.zeroStat()
            entry.intentToAdd = false
            state.entries.append(entry)
        }
    }

    func sortAndWriteIndex(_ state: inout GitIndex) throws {
        state.sortEntries()
        try writeIndexState(state)
    }
}
