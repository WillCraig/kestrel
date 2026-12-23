import Foundation
import KestrelGit

/// Thin app-facing compatibility layer over the pure-Swift KestrelGit
/// engine (S9 cutover, D5). The view layer keeps its existing names and
/// accessibility identifiers; all repository reads and writes now go
/// through `KestrelGit.Repository` — the shell mirror engine is gone.
typealias GitHunk = KestrelGit.Hunk
typealias FileIndexStatus = KestrelGit.FileIndexStatus
typealias FileWorktreeStatus = KestrelGit.FileWorktreeStatus
typealias FileStatusEntry = KestrelGit.FileStatusEntry
typealias GitIdentity = KestrelGit.Identity
typealias BranchInfo = KestrelGit.BranchInfo
typealias AheadBehind = KestrelGit.AheadBehind
typealias GitError = KestrelGit.GitError
typealias GitIgnoreStack = KestrelGit.GitIgnoreStack
typealias GitIgnorePattern = KestrelGit.GitIgnorePattern
typealias GitIndex = KestrelGit.GitIndex
typealias GitIndexEntry = KestrelGit.GitIndexEntry
typealias GitCommitInfo = KestrelGit.CommitInfo

extension FileIndexStatus {
    /// Display name for VoiceOver and tooltips.
    var displayName: String {
        switch self {
        case .unmodified: return "Unchanged"
        case .added: return "Added"
        case .modified: return "Modified"
        case .deleted: return "Deleted"
        case .renamed: return "Renamed"
        case .typeChanged: return "Type changed"
        case .conflicted: return "Conflicted"
        }
    }
}

extension FileWorktreeStatus {
    var displayName: String {
        switch self {
        case .unmodified: return "Unchanged"
        case .modified: return "Modified"
        case .deleted: return "Deleted"
        case .typeChanged: return "Type changed"
        case .untracked: return "Untracked"
        case .ignored: return "Ignored"
        case .conflicted: return "Conflicted"
        case .intentToAdd: return "Intent to add"
        }
    }
}

extension FileStatusEntry {
    var isStaged: Bool { indexStatus != .unmodified }
    var isUntracked: Bool { worktreeStatus == .untracked || worktreeStatus == .intentToAdd }

    /// Last path component, for compact row labels.
    var fileName: String {
        (path as NSString).lastPathComponent
    }
}

/// Result of a status scan.
struct GitStatusReport: Equatable {
    var entries: [FileStatusEntry]
    /// True when the untracked walk stopped at its safety cap, so the
    /// list may be incomplete.
    var untrackedTruncated: Bool = false

    var stagedEntries: [FileStatusEntry] { entries.filter(\.isStaged) }
    var unstagedEntries: [FileStatusEntry] {
        entries.filter { !$0.isStaged && $0.hasUncommittedChanges }
    }
    var changeCount: Int { entries.filter(\.hasUncommittedChanges).count }
}

/// Binary content heuristic matching git (NUL byte in the first 8000
/// bytes); retained for callers in the view layer.
func gitIsBinaryContent(_ data: Data) -> Bool {
    gitContentIsBinary(data)
}
