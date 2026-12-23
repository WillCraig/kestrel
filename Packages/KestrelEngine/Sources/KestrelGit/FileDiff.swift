import Darwin
// Per-file diff text extraction and hunk computation for the source-control
// panel: staged (HEAD -> index) and unstaged (index -> worktree) axes with
// git-style binary detection. Pure reads; no worktree mutation.
import Foundation

public struct FileDiffTexts: Equatable, Sendable {
    public var headText: String?
    public var indexText: String?
    public var worktreeText: String?
    public var binary: Bool
    public var isGitlink: Bool

    public init(
        headText: String?,
        indexText: String?,
        worktreeText: String?,
        binary: Bool,
        isGitlink: Bool = false
    ) {
        self.headText = headText
        self.indexText = indexText
        self.worktreeText = worktreeText
        self.binary = binary
        self.isGitlink = isGitlink
    }
}

/// Git's heuristic: a NUL byte in the first 8000 bytes means binary.
public func gitContentIsBinary(_ data: Data) -> Bool {
    data.prefix(8000).contains(0)
}

extension Repository {
    /// Reads the three sides of a status entry's content for diff display.
    /// Binary or non-UTF-8 content sets `binary` and returns nil texts.
    /// Gitlink (mode 160000) entries are flagged distinctly and never read
    /// as blobs or recursed into submodule worktrees.
    public func fileDiffTexts(for entry: FileStatusEntry) throws -> FileDiffTexts {
        let headPath = entry.renameFrom ?? entry.path
        let headEntry = try self.headEntry(headPath)
        let index = try loadIndexState()
        let indexEntry = index.entry(forPath: entry.path)

        if headEntry?.mode == 0o160000 || indexEntry?.mode == 0o160000 {
            return FileDiffTexts(
                headText: nil, indexText: nil, worktreeText: nil,
                binary: false, isGitlink: true)
        }

        var headData = Data()
        if let head = headEntry, !GitHash.isZeroId(head.oid) {
            headData = try readBlobData(head.oid)
        }
        var indexData = Data()
        if let staged = indexEntry, !GitHash.isZeroId(staged.oidHex) {
            indexData = try readBlobData(staged.oidHex)
        }
        let worktreeData = worktreeFileBytes(path: entry.path, indexEntry: indexEntry) ?? Data()

        if gitContentIsBinary(headData) || gitContentIsBinary(indexData)
            || gitContentIsBinary(worktreeData)
        {
            return FileDiffTexts(
                headText: nil, indexText: nil, worktreeText: nil,
                binary: true, isGitlink: false)
        }
        guard let headText = String(data: headData, encoding: .utf8),
            let indexText = String(data: indexData, encoding: .utf8),
            let worktreeText = String(data: worktreeData, encoding: .utf8)
        else {
            return FileDiffTexts(
                headText: nil, indexText: nil, worktreeText: nil,
                binary: true, isGitlink: false)
        }
        return FileDiffTexts(
            headText: headText,
            indexText: indexText,
            worktreeText: worktreeText,
            binary: false,
            isGitlink: false)
    }

    /// Display-independent hunks for both axes of one status entry.
    public func fileDiffs(
        for entry: FileStatusEntry
    ) throws -> (staged: [Hunk], unstaged: [Hunk], binary: Bool, isGitlink: Bool) {
        let texts = try fileDiffTexts(for: entry)
        if texts.isGitlink {
            return ([], [], false, true)
        }
        if texts.binary {
            return ([], [], true, false)
        }
        let head = texts.headText ?? ""
        let index = texts.indexText ?? ""
        let worktree = texts.worktreeText ?? ""
        return (
            staged: diffTexts(head, index),
            unstaged: diffTexts(index, worktree),
            binary: false,
            isGitlink: false
        )
    }

    /// Raw worktree bytes for a path, following no symlinked parents (the
    /// same refusal the mutation paths use). A missing file is nil; a
    /// symlink contributes its link target bytes; a directory (including a
    /// submodule worktree) contributes nil.
    private func worktreeFileBytes(path: String, indexEntry: GitIndexEntry?) -> Data? {
        guard let workDir = workDir else { return nil }
        let abs = joinPath(workDir, path)
        if let st = lstatPath(abs) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 {
                guard let target = try? readLinkBytes(abs) else { return nil }
                return Data(target)
            }
            if kind == 0o100000 {
                guard let bytes = try? readFileBytes(abs) else { return nil }
                return Data(bytes)
            }
            if kind == 0o040000 {
                // Gitlinks are handled above; any other directory has no
                // blob content on this axis.
                _ = indexEntry
                return nil
            }
            return nil
        }
        return nil
    }
}
