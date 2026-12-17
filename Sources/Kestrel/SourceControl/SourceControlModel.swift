import Foundation
import SwiftUI

/// Observable model for the source-control panel (issue #12).
///
/// Owns the discovered `CoreGitRepository`, the latest status report and
/// branch list, commit-box state, and serialized async operations
/// (status scans and mutations run off the main actor; results land
/// back on it). Push/pull/fetch go through the `GitRemoteTransport`
/// seam, backed by the core git C ABI (issue #105).
@MainActor
final class SourceControlModel: ObservableObject {
    enum LoadState: Equatable {
        case noWorkspace
        case notARepository(path: String)
        case ready
        case failed(String)
    }

    @Published private(set) var loadState: LoadState = .noWorkspace
    @Published private(set) var report: GitStatusReport?
    @Published private(set) var branches: [BranchInfo] = []
    @Published private(set) var currentBranch: BranchInfo?
    @Published private(set) var worktreeRoot: URL?
    @Published var isWorking = false
    @Published var progressText: String?
    @Published var errorMessage: String?
    @Published var commitMessage = ""

    let remoteTransport: GitRemoteTransport

    private var repository: CoreGitRepository?
    private var loadedRoot: URL?

    init(remoteTransport: GitRemoteTransport = CoreGitRemoteTransport()) {
        self.remoteTransport = remoteTransport
    }

    var repositoryForTesting: CoreGitRepository? { repository }

    var changeCount: Int { report?.changeCount ?? 0 }
    var stagedCount: Int { report?.stagedEntries.count ?? 0 }
    var hasConflicts: Bool { report?.entries.contains(where: \.isConflicted) ?? false }

    var canCommit: Bool {
        stagedCount > 0
            && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Loading

    /// Discovers (or drops) the repository for `root` and loads its
    /// first status. No-ops when the root is unchanged.
    func load(root: URL?) async {
        if root == loadedRoot, loadState == .ready || loadState == .notARepository(path: root?.path ?? "") {
            return
        }
        loadedRoot = root
        worktreeRoot = root
        guard let root else {
            repository = nil
            report = nil
            branches = []
            currentBranch = nil
            loadState = .noWorkspace
            return
        }
        do {
            let discovered = try await Task.detached(priority: .userInitiated) {
                try CoreGitRepository.discover(from: root)
            }.value
            repository = discovered
            loadState = .ready
            await refresh()
        } catch GitError.notARepository {
            repository = nil
            report = nil
            loadState = .notARepository(path: root.lastPathComponent)
        } catch {
            repository = nil
            loadState = .failed(error.localizedDescription)
        }
    }

    func refresh() async {
        guard let repository else { return }
        isWorking = true
        defer { isWorking = false }
        await reload(repository: repository)
    }

    private func reload(repository: CoreGitRepository) async {
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                (try repository.status(), try repository.branches())
            }.value
            report = loaded.0
            branches = loaded.1
            currentBranch = loaded.1.first(where: \.isCurrent)
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    // MARK: - File operations
    //
    // File-level only: the core C ABI has no per-hunk staging or
    // discard exports yet (engine APIs exist; additive exports are
    // the follow-up — see the #105 PR notes).

    func stage(path: String) async {
        await perform("Staging \(path)…") { try $0.stageFile(path: path) }
    }

    func unstage(path: String) async {
        await perform("Unstaging \(path)…") { try $0.unstageFile(path: path) }
    }

    // MARK: - Commit

    func commit() async {
        let message = commitMessage
        await perform("Committing…") { repository in
            _ = try repository.commit(message: message)
        }
        if errorMessage == nil {
            commitMessage = ""
        }
    }

    // MARK: - Branches

    func checkout(branch: BranchInfo) async {
        await perform("Switching to \(branch.name)…") { try $0.checkoutBranch(name: branch.name) }
    }

    func createBranch(name: String) async {
        await perform("Creating branch \(name)…") { try $0.createBranch(name: name) }
    }

    func deleteBranch(_ branch: BranchInfo, force: Bool) async {
        await perform("Deleting \(branch.name)…") { try $0.deleteBranch(name: branch.name, force: force) }
    }

    // MARK: - Remote sync (core transport, issue #105)

    func fetch() async {
        await performRemote("Fetching…", action: { try await $0.fetch(progress: $1) })
    }

    func pull() async {
        await performRemote("Pulling…", action: { try await $0.pull(progress: $1) })
    }

    func push() async {
        await performRemote("Pushing…", action: { try await $0.push(progress: $1) })
    }

    private func performRemote(
        _ label: String,
        action: (CoreGitRepository, @escaping @Sendable (String) -> Void) async throws -> String
    ) async {
        guard let repository else { return }
        isWorking = true
        progressText = label
        errorMessage = nil
        defer {
            isWorking = false
            progressText = nil
        }
        do {
            let message = try await action(repository) { [weak self] text in
                Task { @MainActor in self?.progressText = text }
            }
            progressText = message
            await reload(repository: repository)
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    // MARK: - Diffs

    struct DiffData: Equatable {
        var staged: [DiffHunk]
        var unstaged: [DiffHunk]
        var binary: Bool
    }

    func diffs(for entry: FileStatusEntry) async -> DiffData {
        guard let repository else { return DiffData(staged: [], unstaged: [], binary: false) }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try repository.diffs(for: entry)
            }.value
            return DiffData(staged: result.staged, unstaged: result.unstaged, binary: result.binary)
        } catch {
            errorMessage = Self.message(for: error)
            return DiffData(staged: [], unstaged: [], binary: false)
        }
    }

    // MARK: - Helpers

    func clearError() {
        errorMessage = nil
    }

    private func perform(
        _ label: String,
        work: @escaping (CoreGitRepository) throws -> Void
    ) async {
        guard let repository else { return }
        isWorking = true
        progressText = label
        errorMessage = nil
        defer {
            isWorking = false
            progressText = nil
        }
        do {
            try await Task.detached(priority: .userInitiated) { try work(repository) }.value
            await reload(repository: repository)
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    private static func message(for error: Error) -> String {
        if let gitError = error as? GitError, let description = gitError.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
