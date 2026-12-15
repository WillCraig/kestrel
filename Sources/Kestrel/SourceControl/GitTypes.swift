import Foundation

/// Pure source-control types mirroring `kestrel-git` semantics in
/// kestrel-core (`crates/git/src/status.rs`, `branch.rs`, `commit.rs`).
///
/// The C ABI does not export the git engine yet (core PR for fetch/
/// pull/push is in flight), so — like `EditorFrameBuilder` for the
/// frame pipeline — Swift carries a platform-glue implementation of
/// the same contracts against on-disk repositories. When the core
/// exports land, `GitRepository` swaps for the C calls behind the
/// same types; the panel and model do not change.
enum FileIndexStatus: Equatable {
    case unmodified
    case added
    case modified
    case deleted
    case renamed
    case typeChanged
    case conflicted

    /// Single-letter badge shown in the panel (porcelain XY column 1).
    var badgeLetter: String {
        switch self {
        case .unmodified: return " "
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .typeChanged: return "T"
        case .conflicted: return "U"
        }
    }

    /// Spoken/display name for VoiceOver and tooltips.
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

enum FileWorktreeStatus: Equatable {
    case unmodified
    case modified
    case deleted
    case typeChanged
    case untracked
    case ignored
    case conflicted
    case intentToAdd

    var badgeLetter: String {
        switch self {
        case .unmodified: return " "
        case .modified: return "M"
        case .deleted: return "D"
        case .typeChanged: return "T"
        case .untracked: return "?"
        case .ignored: return "!"
        case .conflicted: return "U"
        case .intentToAdd: return " "
        }
    }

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

/// Per-file status with separate staged and unstaged axes. Mirrors
/// `FileStatusEntry` in kestrel-core: a path shows once, with both
/// axes set, when it is dirty on both sides.
struct FileStatusEntry: Equatable, Identifiable {
    let path: String
    var indexStatus: FileIndexStatus
    var worktreeStatus: FileWorktreeStatus
    var renameFrom: String?

    var id: String { path }

    var isConflicted: Bool {
        indexStatus == .conflicted || worktreeStatus == .conflicted
    }

    var hasUncommittedChanges: Bool {
        indexStatus != .unmodified
            || (worktreeStatus != .unmodified && worktreeStatus != .ignored)
    }

    var isStaged: Bool { indexStatus != .unmodified }
    var isUntracked: Bool { worktreeStatus == .untracked }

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

/// Commits ahead/behind an upstream tip (merge-base semantics, shared
/// with kestrel-core's `Repository::ahead_behind`).
struct AheadBehind: Equatable {
    var ahead: Int
    var behind: Int
}

/// One local or remote-tracking branch. Mirrors `BranchInfo` in
/// kestrel-core.
struct BranchInfo: Equatable, Identifiable {
    var name: String
    var fullName: String
    var isRemote: Bool
    var tipOID: String?
    var isCurrent: Bool
    var upstream: String?
    var upstreamRemote: String?
    var aheadBehind: AheadBehind?

    var id: String { fullName }
}

/// A name/email pair used as author or committer for one commit.
struct GitIdentity: Equatable {
    var name: String
    var email: String
}

/// Errors surfaced by the source-control engine. Messages are
/// user-facing (the panel shows them verbatim in its error banner).
enum GitError: Error, Equatable, LocalizedError {
    case notARepository(String)
    case corruptObject(String)
    case objectNotFound(String)
    case invalidHunk(String)
    case invalidRefName(String)
    case branchNotFound(String)
    case checkoutConflict([String])
    case identityMissing
    case emptyCommitMessage
    case nothingToCommit
    case unsupportedIndexVersion(UInt32)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notARepository(let path):
            return "“\(path)” is not inside a Git repository."
        case .corruptObject(let detail):
            return "The repository data is damaged (\(detail))."
        case .objectNotFound(let oid):
            return "Object \(oid) is missing from the repository."
        case .invalidHunk(let detail):
            return "That change can no longer be applied. \(detail)"
        case .invalidRefName(let name):
            return "“\(name)” is not a valid branch name."
        case .branchNotFound(let name):
            return "Branch \(name) was not found."
        case .checkoutConflict(let paths):
            let listed = paths.prefix(5).joined(separator: ", ")
            let extra = paths.count > 5 ? " and \(paths.count - 5) more" : ""
            return "Local changes in \(listed)\(extra) would be overwritten by switching branches."
        case .identityMissing:
            return "Set your name and email (git config user.name / user.email) before committing."
        case .emptyCommitMessage:
            return "Write a commit message first."
        case .nothingToCommit:
            return "Nothing is staged to commit."
        case .unsupportedIndexVersion(let version):
            return "Unsupported Git index version \(version)."
        case .io(let detail):
            return detail
        }
    }
}

/// Detects binary content the way git does heuristically: a NUL byte
/// in the first 8000 bytes.
func gitIsBinaryContent(_ data: Data) -> Bool {
    data.prefix(8000).contains(0)
}

/// The seam push/pull will hang off. Fetch/pull/push currently live
/// in kestrel-core (PR #192) without a C export, so the default
/// transport reports unavailable and the panel disables those
/// actions with an explanation instead of faking progress. When the
/// core export lands, a core-backed transport conforms here and the
/// buttons light up unchanged.
protocol GitRemoteTransport {
    /// Whether push/pull/fetch can run at all in this build.
    var isAvailable: Bool { get }
    func fetch(repository: GitRepository, progress: @escaping (String) -> Void) async throws -> String
    func pull(repository: GitRepository, progress: @escaping (String) -> Void) async throws -> String
    func push(repository: GitRepository, progress: @escaping (String) -> Void) async throws -> String
}

/// Default transport: remote sync unavailable until kestrel-core
/// exports it through the C ABI.
struct UnavailableRemoteTransport: GitRemoteTransport {
    var isAvailable: Bool { false }

    private func unavailable() -> GitError {
        .io("Push and pull arrive with the core git transport in kestrel-core (#192). "
            + "Sync this folder from your Mac or Working Copy for now.")
    }

    func fetch(repository: GitRepository, progress: @escaping (String) -> Void) async throws -> String {
        throw unavailable()
    }

    func pull(repository: GitRepository, progress: @escaping (String) -> Void) async throws -> String {
        throw unavailable()
    }

    func push(repository: GitRepository, progress: @escaping (String) -> Void) async throws -> String {
        throw unavailable()
    }
}
