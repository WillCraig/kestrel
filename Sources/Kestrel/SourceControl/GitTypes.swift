import Foundation

/// Pure source-control types mirroring `kestrel-git` semantics in
/// kestrel-core (`crates/git/src/status.rs`, `branch.rs`, `commit.rs`).
///
/// The git engine itself lives in kestrel-core behind the
/// `kestrel_git_*` C ABI (core PR #228); `CoreGitRepository` (Bridge)
/// decodes its JSON payloads into these types, so the panel and
/// model never see the wire format. The duplicate Swift engine this
/// file used to front was deleted in issue #105.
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

/// Errors surfaced by the source-control engine. Messages are
/// user-facing (the panel shows them verbatim in its error banner).
/// Engine failures arrive as `.io` carrying core's message; only
/// repository discovery gets its own case (the model maps it to the
/// "not a repository" load state).
enum GitError: Error, Equatable, LocalizedError {
    case notARepository(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notARepository(let path):
            return "“\(path)” is not inside a Git repository."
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

/// The seam fetch/pull/push hang off. The default conformance is
/// `CoreGitRemoteTransport` (Bridge), backed by the core git C ABI;
/// the panel buttons light up from `isAvailable`.
protocol GitRemoteTransport {
    /// Whether push/pull/fetch can run at all in this build.
    var isAvailable: Bool { get }
    func fetch(repository: CoreGitRepository, progress: @escaping @Sendable (String) -> Void) async throws -> String
    func pull(repository: CoreGitRepository, progress: @escaping @Sendable (String) -> Void) async throws -> String
    func push(repository: CoreGitRepository, progress: @escaping @Sendable (String) -> Void) async throws -> String
}
