import Darwin
// Staging/unstaging files and hunks and discarding hunks/files.
// Ported from core/crates/git/src/stage.rs. Paths are raw byte strings
// so non-UTF-8 worktree names stage/unstage/discard losslessly.
import Foundation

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

public func discardHunkText(indexText: String, worktreeText: String, hunks: [Hunk]) throws -> String
{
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
        let outOfBounds =
            oldStart > oldEnd || newStart > newEnd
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
    try normalizeRelPathBytes(Array(path.utf8))
}

/// Byte-path validation/normalization matching `stage.rs::rel_path_bytes`.
public func normalizeRelPathBytes(_ pathBytes: [UInt8]) throws -> [UInt8] {
    func invalid(_ why: String) -> GitError {
        .invalidPath("\(displayPath(pathBytes)) \(why)")
    }
    if pathBytes.isEmpty { throw invalid("is empty") }
    if pathBytes.first == UInt8(ascii: "/") { throw invalid("is absolute") }
    if pathBytes.contains(0) { throw invalid("contains a NUL byte") }
    var parts: [[UInt8]] = []
    for component in pathBytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true)
    {
        let part = Array(component)
        if part == [UInt8(ascii: ".")] {
            continue
        } else if part == [UInt8(ascii: "."), UInt8(ascii: ".")] {
            throw invalid("contains `..`")
        } else {
            parts.append(part)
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
    displayPath(try relPathBytes(path))
}

// MARK: - Staging helpers

private enum StagedWorktreeFile {
    case blob(oid: String, mode: UInt32)
    case deleted
}

private func worktreeModeOf(_ st: POSIXStat) -> UInt32 {
    (st.mode & 0o100) != 0 ? 0o100755 : 0o100644
}

private func worktreeIndexMode(_ abs: [UInt8]) -> UInt32? {
    guard let st = lstatBytes(abs) else { return nil }
    let kind = st.mode & 0o170000
    if kind == 0o120000 { return 0o120000 }
    if kind == 0o100000 { return worktreeModeOf(st) }
    return nil
}

private func stageOneWorktreeFile(
    repo: Repository,
    abs: [UInt8],
    rel: [UInt8]
) throws -> StagedWorktreeFile {
    guard let st = lstatBytes(abs) else {
        if errno == ENOENT { return .deleted }
        throw GitError.io("stat worktree file: \(errnoString())")
    }
    let kind = st.mode & 0o170000
    if kind == 0o120000 {
        let target: [UInt8]
        do {
            target = try readLinkBytesRaw(abs)
        } catch {
            throw GitError.io("read symlink target: \(error)")
        }
        let oid = try repo.writeBlob(target)
        return .blob(oid: oid, mode: 0o120000)
    }
    if kind == 0o040000 {
        throw GitError.invalidPath(
            "\(displayPath(rel)) is a directory; stage its files individually")
    }
    if kind != 0o100000 {
        throw GitError.invalidPath("\(displayPath(rel)) is not a regular file")
    }
    let bytes: [UInt8]
    do {
        bytes = try readFileBytesRaw(abs)
    } catch {
        throw GitError.io("read worktree file: \(error)")
    }
    let oid = try repo.writeBlob(bytes)
    return .blob(oid: oid, mode: worktreeModeOf(st))
}

/// Worktree content as UTF-8 text for hunk operations: missing file is
/// empty, symlink contributes its target, anything else must be UTF-8.
private func worktreeText(_ abs: [UInt8], rel: [UInt8]) throws -> String {
    guard let info = lstatBytes(abs) else {
        if errno == ENOENT { return "" }
        throw GitError.io("stat worktree file: \(errnoString())")
    }
    let kind = info.mode & 0o170000
    let bytes: [UInt8]
    if kind == 0o120000 {
        do {
            bytes = try readLinkBytesRaw(abs)
        } catch {
            throw GitError.io("read symlink target: \(error)")
        }
    } else if kind == 0o100000 {
        do {
            bytes = try readFileBytesRaw(abs)
        } catch {
            throw GitError.io("read worktree file: \(error)")
        }
    } else {
        throw GitError.invalidPath("\(displayPath(rel)) is not a regular file")
    }
    guard let text = String(data: Data(bytes), encoding: .utf8) else {
        throw GitError.binaryFile(displayPath(rel))
    }
    return text
}

private func refuseReadonlyWorktreeFile(_ abs: [UInt8], display: String) throws {
    guard let st = lstatBytes(abs) else { return }
    guard (st.mode & 0o170000) == 0o100000 else { return }
    if st.permissions & 0o222 == 0 {
        throw GitError.io(
            "refusing to discard hunks in read-only file \(display): Permission denied (chmod +w and retry)"
        )
    }
}

// MARK: - Repository staging API

extension Repository {
    public func stageFile(_ path: String) throws {
        try stageFilesBytes([Array(path.utf8)])
    }

    /// Stage one path given raw repository-relative bytes.
    public func stageFile(pathBytes: [UInt8]) throws {
        try stageFilesBytes([pathBytes])
    }

    /// Stage several files with a single atomic index write.
    public func stageFiles(_ paths: [String]) throws {
        try stageFilesBytes(paths.map { Array($0.utf8) })
    }

    public func stageFiles(pathsBytes: [[UInt8]]) throws {
        try stageFilesBytes(pathsBytes)
    }

    private func stageFilesBytes(_ rawPaths: [[UInt8]]) throws {
        let workDir = try requireWorktree()
        let workDirBytes = Array(workDir.utf8)
        let rels = try rawPaths.map { try normalizeRelPathBytes($0) }
        if rels.isEmpty { return }
        for rel in rels {
            try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: rel)
        }
        var state = try loadIndexState()
        for rel in rels {
            let abs = joinBytes(workDirBytes, rel)
            let indexEntry = state.entry(forPathBytes: rel)
            let head = try headEntryBytes(rel)
            let trackedGitlink = indexEntry?.mode == 0o160000 || head?.mode == 0o160000
            if trackedGitlink, let st = lstatBytes(abs) {
                if (st.mode & 0o170000) == 0o040000 {
                    // Gitlink (mode 160000): keep the entry's commit id,
                    // never store the submodule directory as a blob and
                    // never recurse into its worktree.
                    let oid = indexEntry?.oidHex ?? head!.oid
                    upsertEntryBytes(&state, relBytes: rel, oid: oid, mode: 0o160000)
                    continue
                }
            }
            switch try stageOneWorktreeFile(repo: self, abs: abs, rel: rel) {
            case .blob(let oid, let mode):
                upsertEntryBytes(&state, relBytes: rel, oid: oid, mode: mode)
            case .deleted:
                state.removeAll(forPathBytes: rel)
            }
        }
        try sortAndWriteIndex(&state)
    }

    public func unstageFile(_ path: String) throws {
        try unstageFilesBytes([Array(path.utf8)])
    }

    public func unstageFile(pathBytes: [UInt8]) throws {
        try unstageFilesBytes([pathBytes])
    }

    /// Unstage several files with a single atomic index write.
    public func unstageFiles(_ paths: [String]) throws {
        try unstageFilesBytes(paths.map { Array($0.utf8) })
    }

    public func unstageFiles(pathsBytes: [[UInt8]]) throws {
        try unstageFilesBytes(pathsBytes)
    }

    private func unstageFilesBytes(_ rawPaths: [[UInt8]]) throws {
        _ = try requireWorktree()
        let rels = try rawPaths.map { try normalizeRelPathBytes($0) }
        if rels.isEmpty { return }
        var state = try loadIndexState()
        for rel in rels {
            if let head = try headEntryBytes(rel) {
                upsertEntryBytes(&state, relBytes: rel, oid: head.oid, mode: head.mode)
            } else {
                state.removeAll(forPathBytes: rel)
            }
        }
        try sortAndWriteIndex(&state)
    }

    public func stageHunk(_ path: String, _ hunk: Hunk) throws {
        try stageHunks(path, [hunk])
    }

    public func stageHunk(pathBytes: [UInt8], _ hunk: Hunk) throws {
        try stageHunks(pathBytes: pathBytes, [hunk])
    }

    public func stageHunks(_ path: String, _ hunks: [Hunk]) throws {
        try stageHunks(relBytes: try normalizeRelPathBytes(Array(path.utf8)), hunks)
    }

    public func stageHunks(pathBytes: [UInt8], _ hunks: [Hunk]) throws {
        try stageHunks(relBytes: try normalizeRelPathBytes(pathBytes), hunks)
    }

    private func stageHunks(relBytes rel: [UInt8], _ hunks: [Hunk]) throws {
        let workDir = try requireWorktree()
        if hunks.isEmpty { return }
        let workDirBytes = Array(workDir.utf8)
        try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: rel)
        let abs = joinBytes(workDirBytes, rel)
        var state = try loadIndexState()
        try rejectConflicted(state, relBytes: rel)
        let indexContent = try indexText(state, relBytes: rel)
        let worktreeContent = try worktreeText(abs, rel: rel)
        try verifyHunksCurrent(oldText: indexContent, newText: worktreeContent, hunks: hunks)
        let newText = try applyHunksTo(
            oldText: indexContent, newText: worktreeContent, hunks: hunks)
        let oid = try writeBlob(Array(newText.utf8))
        let mode = indexMode(state, relBytes: rel) ?? worktreeIndexMode(abs) ?? 0o100644
        upsertEntryBytes(&state, relBytes: rel, oid: oid, mode: mode)
        try sortAndWriteIndex(&state)
    }

    public func unstageHunk(_ path: String, _ hunk: Hunk) throws {
        try unstageHunks(path, [hunk])
    }

    public func unstageHunk(pathBytes: [UInt8], _ hunk: Hunk) throws {
        try unstageHunks(pathBytes: pathBytes, [hunk])
    }

    public func unstageHunks(_ path: String, _ hunks: [Hunk]) throws {
        try unstageHunks(relBytes: try normalizeRelPathBytes(Array(path.utf8)), hunks)
    }

    public func unstageHunks(pathBytes: [UInt8], _ hunks: [Hunk]) throws {
        try unstageHunks(relBytes: try normalizeRelPathBytes(pathBytes), hunks)
    }

    private func unstageHunks(relBytes rel: [UInt8], _ hunks: [Hunk]) throws {
        _ = try requireWorktree()
        if hunks.isEmpty { return }
        var state = try loadIndexState()
        try rejectConflicted(state, relBytes: rel)
        let head = try headEntryBytes(rel)
        let headContent = try (head.map { try blobText($0.oid, relBytes: rel) } ?? "")
        let indexContent = try indexText(state, relBytes: rel)
        try verifyHunksCurrent(oldText: headContent, newText: indexContent, hunks: hunks)
        let newText = try unstageHunkText(
            headText: headContent, indexText: indexContent, hunks: hunks)
        let oid = try writeBlob(Array(newText.utf8))
        let mode = indexMode(state, relBytes: rel) ?? head?.mode ?? 0o100644
        upsertEntryBytes(&state, relBytes: rel, oid: oid, mode: mode)
        try sortAndWriteIndex(&state)
    }

    public func discardHunk(_ path: String, _ hunk: Hunk, confirmed: Bool) throws {
        try discardHunks(path, [hunk], confirmed: confirmed)
    }

    public func discardHunk(pathBytes: [UInt8], _ hunk: Hunk, confirmed: Bool) throws {
        try discardHunks(pathBytes: pathBytes, [hunk], confirmed: confirmed)
    }

    public func discardHunks(_ path: String, _ hunks: [Hunk], confirmed: Bool) throws {
        try discardHunks(
            relBytes: try normalizeRelPathBytes(Array(path.utf8)), hunks, confirmed: confirmed)
    }

    public func discardHunks(pathBytes: [UInt8], _ hunks: [Hunk], confirmed: Bool) throws {
        try discardHunks(
            relBytes: try normalizeRelPathBytes(pathBytes), hunks, confirmed: confirmed)
    }

    private func discardHunks(relBytes rel: [UInt8], _ hunks: [Hunk], confirmed: Bool) throws {
        if !confirmed { throw GitError.confirmationRequired }
        let workDir = try requireWorktree()
        if hunks.isEmpty { return }
        let workDirBytes = Array(workDir.utf8)
        try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: rel)
        let abs = joinBytes(workDirBytes, rel)
        if lstatIsSymlinkBytes(abs) {
            throw GitError.invalidPath(
                "refusing to discard hunks in symlink \(displayPath(rel))")
        }
        try refuseReadonlyWorktreeFile(abs, display: displayPath(rel))
        let state = try loadIndexState()
        try rejectConflicted(state, relBytes: rel)
        let indexContent = try indexText(state, relBytes: rel)
        let worktreeContent = try worktreeText(abs, rel: rel)
        try verifyHunksCurrent(oldText: indexContent, newText: worktreeContent, hunks: hunks)
        let newText = try discardHunkText(
            indexText: indexContent, worktreeText: worktreeContent, hunks: hunks)
        let bytes = Array(newText.utf8)
        if lstatBytes(abs) != nil {
            do {
                try writeAtomicBytes(abs, bytes: bytes)
            } catch {
                throw GitError.io("writing worktree file: \(error)")
            }
        } else if errno == ENOENT {
            if newText.isEmpty { return }
            let parent = parentPathBytes(abs)
            do {
                if !parent.isEmpty { try createDirectoryAllBytes(parent) }
                try writeAtomicBytes(abs, bytes: bytes)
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
        try discardFile(
            relBytes: try normalizeRelPathBytes(Array(path.utf8)), confirmed: confirmed)
    }

    public func discardFile(pathBytes: [UInt8], confirmed: Bool) throws {
        try discardFile(relBytes: try normalizeRelPathBytes(pathBytes), confirmed: confirmed)
    }

    private func discardFile(relBytes rel: [UInt8], confirmed: Bool) throws {
        if !confirmed { throw GitError.confirmationRequired }
        let workDir = try requireWorktree()
        let workDirBytes = Array(workDir.utf8)
        try refuseSymlinkedParentPathBytes(workDir: workDirBytes, rel: rel)
        let abs = joinBytes(workDirBytes, rel)
        if lstatIsSymlinkBytes(abs) {
            throw GitError.invalidPath("refusing to discard symlink \(displayPath(rel))")
        }
        let state = try loadIndexState()
        try rejectConflicted(state, relBytes: rel)
        if indexModeAndOid(state, relBytes: rel) != nil {
            try refuseReadonlyWorktreeFile(abs, display: displayPath(rel))
            let indexContent = try indexText(state, relBytes: rel)
            let bytes = Array(indexContent.utf8)
            if lstatBytes(abs) != nil {
                do {
                    try writeAtomicBytes(abs, bytes: bytes)
                } catch {
                    throw GitError.io("writing worktree file: \(error)")
                }
            } else if errno == ENOENT {
                if indexContent.isEmpty { return }
                let parent = parentPathBytes(abs)
                do {
                    if !parent.isEmpty { try createDirectoryAllBytes(parent) }
                    try writeAtomicBytes(abs, bytes: bytes)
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
                try removeFileIfExistsBytes(abs)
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

    func rejectConflicted(_ state: GitIndex, relBytes: [UInt8]) throws {
        if state.entries.contains(where: { $0.pathBytes == relBytes && $0.stage > 0 }) {
            throw GitError.unmergedEntries(displayPath(relBytes))
        }
    }

    func indexModeAndOid(
        _ state: GitIndex, relBytes: [UInt8]
    ) -> (oid: String, mode: UInt32)? {
        guard let entry = state.entry(forPathBytes: relBytes) else { return nil }
        return (entry.oidHex, entry.mode)
    }

    func indexMode(_ state: GitIndex, relBytes: [UInt8]) -> UInt32? {
        indexModeAndOid(state, relBytes: relBytes)?.mode
    }

    func indexText(_ state: GitIndex, relBytes: [UInt8]) throws -> String {
        guard let pair = indexModeAndOid(state, relBytes: relBytes) else { return "" }
        return try blobText(pair.oid, relBytes: relBytes)
    }

    func blobText(_ oid: String, relBytes: [UInt8]) throws -> String {
        let data: Data
        do {
            data = try readBlobData(oid)
        } catch {
            throw GitError.object("object \(oid): \(error)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitError.binaryFile(displayPath(relBytes))
        }
        return text
    }

    func upsertEntryBytes(
        _ state: inout GitIndex, relBytes: [UInt8], oid: String, mode: UInt32
    ) {
        if let index = state.entries.firstIndex(where: {
            $0.pathBytes == relBytes && $0.stage == 0
        }) {
            state.entries[index].oidHex = oid
            state.entries[index].mode = mode
            state.entries[index].zeroStat()
            state.entries[index].stage = 0
            state.entries[index].intentToAdd = false
        } else {
            state.removeAll(forPathBytes: relBytes)
            var entry = GitIndexEntry(oidHex: oid, pathBytes: relBytes, mode: mode, stage: 0)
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
