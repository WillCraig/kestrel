import Foundation
import SwiftUI
import KestrelGit

/// Observable model for the source-control panel (issue #12, S9
/// cutover). All repository work runs on the pure-Swift KestrelGit
/// engine (`Repository`, index, diff, object store, transports) — the
/// former in-app mirror engine is gone. Status scans and mutations run
/// off the main actor; results publish back on it. Fetch/pull/push
/// select a real transport by remote URL (smart HTTP(S), SSH or local)
/// and run with cancellation and honest error/outcome surfacing.
@MainActor
final class SourceControlModel: ObservableObject {
    enum LoadState: Equatable {
        case noWorkspace
        case notARepository(path: String)
        case ready
        case failed(String)
    }

    enum RemoteOperation {
        case fetch
        case pull
        case push
    }

    @Published private(set) var loadState: LoadState = .noWorkspace
    @Published private(set) var report: GitStatusReport?
    @Published private(set) var branches: [BranchInfo] = []
    @Published private(set) var currentBranch: BranchInfo?
    @Published private(set) var worktreeRoot: URL?
    @Published private(set) var remoteName: String?
    /// Redacted URL for display/editing; never shows a password.
    @Published private(set) var remoteURL: String?
    @Published private(set) var isSyncing = false
    @Published var isWorking = false
    @Published var progressText: String?
    @Published var errorMessage: String?
    @Published var commitMessage = ""
    @Published var amend = false
    /// Presented when commit/amend needs user.name/user.email.
    @Published var identityPrompt = false
    @Published var identityError: String?

    let remoteTransport: GitRemoteTransport

    private let remoteEnvironment: SourceControlRemoteEnvironment
    private var repository: Repository?
    private var loadedRoot: URL?
    private var rawRemoteURL: String?
    private var unsupportedRemoteReason: String?
    private var activeCancelToken: CancelToken?
    private var activeRemoteTask: Task<RemoteResult?, Never>?
    private var pendingCommitAfterIdentity = false

    private enum RemoteResult {
        case fetch(FetchOutcome)
        case pull(PullOutcome)
        case push(PushOutcome)
    }

    init(remoteEnvironment: SourceControlRemoteEnvironment = .live()) {
        self.remoteEnvironment = remoteEnvironment
        self.remoteTransport = RoutingRemoteTransport(
            http: remoteEnvironment.httpTransport,
            ssh: remoteEnvironment.sshTransport,
            local: remoteEnvironment.localTransport)
    }

    /// Wires live app stores (Keychain identities, known-hosts pins and
    /// the host-key trust prompt) into the SSH auth provider.
    func attach(
        remoteStore: RemoteHostStore,
        promptCoordinator: RemoteHostKeyPromptCoordinator,
        preferredKeyID: UUID? = nil
    ) {
        (remoteEnvironment.ssh as? SourceControlSSHAuthProvider)?
            .attach(
                remoteStore: remoteStore,
                promptCoordinator: promptCoordinator,
                preferredKeyID: preferredKeyID)
    }

    var repositoryForTesting: Repository? { repository }

    var changeCount: Int { report?.changeCount ?? 0 }
    var stagedCount: Int { report?.stagedEntries.count ?? 0 }
    var hasConflicts: Bool { report?.entries.contains(where: \.isConflicted) ?? false }

    var canCommit: Bool {
        if amend { return true }
        return stagedCount > 0
            && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canReword: Bool {
        amend && currentBranch != nil
    }

    /// True when the configured remote can be reached through a
    /// supported pure-Swift transport and no operation is running.
    var canSyncRemote: Bool {
        loadState == .ready && repository != nil && remoteName != nil
            && unsupportedRemoteReason == nil && !isWorking && !isSyncing
    }

    /// Honest explanation shown when remote sync is unavailable, or nil
    /// when fetch/pull/push can be used.
    var remoteUnavailableMessage: String? {
        if loadState != .ready || repository == nil {
            return "Open a Git repository to fetch, pull, or push."
        }
        if remoteName == nil {
            return "No remote is configured for this repository. Add a remote (for example origin) in its Git config to sync."
        }
        return unsupportedRemoteReason
    }

    // MARK: - Loading

    /// Discovers (or drops) the repository for `root` and loads its
    /// first status. No-ops when the root is unchanged.
    func load(root: URL?) async {
        if root == loadedRoot, loadState == .ready || loadState == .notARepository(path: root?.path ?? "") {
            return
        }
        activeCancelToken?.cancel()
        loadedRoot = root
        worktreeRoot = root
        guard let root else {
            repository = nil
            report = nil
            branches = []
            currentBranch = nil
            remoteName = nil
            remoteURL = nil
            rawRemoteURL = nil
            unsupportedRemoteReason = nil
            loadState = .noWorkspace
            return
        }
        do {
            let transport = remoteTransport
            let discovered = try await Task.detached(priority: .userInitiated) {
                try Repository.discover(root.path, remoteTransport: transport)
            }.value
            repository = discovered
            loadState = .ready
            await refresh()
        } catch let error as GitError {
            switch error {
            case .discover, .open:
                repository = nil
                report = nil
                remoteName = nil
                remoteURL = nil
                rawRemoteURL = nil
                unsupportedRemoteReason = nil
                loadState = .notARepository(path: root.lastPathComponent)
            default:
                repository = nil
                loadState = .failed(error.localizedDescription)
            }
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

    private func reload(repository: Repository) async {
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                (
                    try repository.statusWithOptions(StatusOptions(untracked: .files)),
                    try repository.branches(),
                    repository.configValues()
                )
            }.value
            report = GitStatusReport(entries: loaded.0, untrackedTruncated: false)
            branches = loaded.1
            currentBranch = loaded.1.first(where: \.isCurrent)
            updateRemoteInfo(repository: repository, config: loaded.2)
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    private func updateRemoteInfo(repository: Repository, config: [String: String]) {
        var remoteNames = Set<String>()
        for key in config.keys where key.hasPrefix("remote.") && key.hasSuffix(".url") {
            let name = String(key.dropFirst("remote.".count).dropLast(".url".count))
            if !name.isEmpty { remoteNames.insert(name) }
        }
        let branchRemote = repository.branchName
            .flatMap { config["branch.\($0).remote"] }
            .flatMap { $0 == "." ? nil : $0 }
        let preferred: String?
        if let branchRemote, config["remote.\(branchRemote).url"] != nil {
            preferred = branchRemote
        } else if config["remote.origin.url"] != nil {
            preferred = "origin"
        } else {
            preferred = remoteNames.sorted().first
        }
        guard let preferred, let rawURL = config["remote.\(preferred).url"], !rawURL.isEmpty else {
            remoteName = nil
            remoteURL = nil
            rawRemoteURL = nil
            unsupportedRemoteReason = nil
            return
        }
        remoteName = preferred
        rawRemoteURL = rawURL
        remoteURL = Self.redactedURLString(rawURL)
        unsupportedRemoteReason = Self.unsupportedRemoteReason(for: rawURL)
    }

    private static func unsupportedRemoteReason(for url: String) -> String? {
        guard let schemeRange = url.range(of: "://") else {
            // Local path or scp-like `user@host:path` (SSH).
            return nil
        }
        let scheme = url[..<schemeRange.lowerBound].lowercased()
        if ["http", "https", "ssh", "file"].contains(scheme) { return nil }
        return "Remote URL scheme “\(scheme)://” is not supported. Use HTTPS, SSH, or a local repository path."
    }

    /// Strips userinfo password from a remote URL for display; never
    /// shows credentials in the panel or error text.
    static func redactedURLString(_ url: String) -> String {
        guard var components = URLComponents(string: url) else { return url }
        if components.password != nil {
            components.password = "***"
        }
        return components.string ?? url
    }

    // MARK: - File and hunk operations

    func stage(path: String) async {
        await perform("Staging \(path)…") { try $0.stageFile(path) }
    }

    func unstage(path: String) async {
        await perform("Unstaging \(path)…") { try $0.unstageFile(path) }
    }

    func stageHunk(path: String, hunk: GitHunk) async {
        await perform("Staging hunk in \(path)…") { try $0.stageHunk(path, hunk) }
    }

    func unstageHunk(path: String, hunk: GitHunk) async {
        await perform("Unstaging hunk in \(path)…") { try $0.unstageHunk(path, hunk) }
    }

    func discardHunk(path: String, hunk: GitHunk) async {
        await perform("Discarding hunk in \(path)…") {
            try $0.discardHunk(path, hunk, confirmed: true)
        }
    }

    func discardFile(path: String) async {
        await perform("Discarding changes to \(path)…") {
            try $0.discardFile(path, confirmed: true)
        }
    }

    // MARK: - Commit

    func commit() async {
        guard let repository else { return }
        // Ask for git identity once when user.name/user.email are missing,
        // instead of failing the commit with an engine error.
        let hasIdentity =
            (try? await Task.detached(priority: .userInitiated) {
                repository.identity() != nil
            }.value) ?? false
        if !hasIdentity {
            pendingCommitAfterIdentity = true
            identityError = nil
            identityPrompt = true
            return
        }
        let message = commitMessage
        let shouldAmend = amend
        await perform(shouldAmend ? "Amending commit…" : "Committing…") { repository in
            if shouldAmend {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    _ = try repository.amend()
                } else {
                    _ = try repository.amend(CommitOptions(message: message))
                }
            } else {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw GitError.emptyCommitMessage }
                _ = try repository.commit(CommitOptions(message: message))
            }
        }
        if errorMessage == nil {
            commitMessage = ""
            amend = false
        }
    }

    /// Saves the git identity to the repository config, then completes the
    /// pending commit if the prompt was opened by Commit/Amend.
    @discardableResult
    func submitIdentity(name: String, email: String) async -> Bool {
        guard let repository else { return false }
        identityError = nil
        do {
            try await Task.detached(priority: .userInitiated) {
                try repository.setIdentity(name: name, email: email)
            }.value
        } catch {
            let message = Self.message(for: error)
            identityError = message
            errorMessage = message
            return false
        }
        identityPrompt = false
        if pendingCommitAfterIdentity {
            pendingCommitAfterIdentity = false
            await commit()
            return errorMessage == nil
        }
        return true
    }

    func cancelIdentityPrompt() {
        pendingCommitAfterIdentity = false
        identityPrompt = false
        identityError = nil
    }

    // MARK: - Remote URL editor

    /// Validates and saves a new remote URL to `.git/config`. Uses the
    /// current remote name, or adds `origin` when none is configured.
    @discardableResult
    func updateRemoteURL(_ newURL: String) async -> Bool {
        guard let repository else { return false }
        guard loadState == .ready else { return false }
        if let raw = rawRemoteURL, newURL == Self.redactedURLString(raw) {
            // The editor was showing the redacted form of a URL that already
            // contains a password; saving it unchanged is a no-op.
            errorMessage = nil
            return true
        }
        let candidate = newURL
        if let validationError = remoteURLValidationError(candidate) {
            errorMessage = validationError
            return false
        }
        let target = remoteName ?? "origin"
        let addingOrigin = remoteName == nil
        do {
            try await Task.detached(priority: .userInitiated) {
                try repository.setRemoteURL(target, url: candidate)
                if addingOrigin, repository.configValues()["remote.\(target).fetch"] == nil {
                    try repository.setConfigValue(
                        section: "remote",
                        subsection: target,
                        key: "fetch",
                        value: "+refs/heads/*:refs/remotes/\(target)/*")
                }
            }.value
            errorMessage = nil
            await reload(repository: repository)
            return true
        } catch {
            errorMessage = Self.message(for: error)
            return false
        }
    }

    // MARK: - Branches and log

    func checkout(branch: BranchInfo) async {
        await perform("Switching to \(branch.name)…") { try $0.checkoutBranch(branch.name) }
    }

    func createBranch(name: String) async {
        await perform("Creating branch \(name)…") { _ = try $0.createBranch(name) }
    }

    func deleteBranch(_ branch: BranchInfo, force: Bool) async {
        await perform("Deleting \(branch.name)…") {
            try $0.deleteBranch(branch.name, force: force)
        }
    }

    /// Recent commits from HEAD (newest first).
    func log(limit: Int = 50) async -> [GitCommitInfo] {
        guard let repository else { return [] }
        do {
            return try await Task.detached(priority: .userInitiated) {
                try repository.log(LogOptions(limit: limit))
            }.value
        } catch {
            errorMessage = Self.message(for: error)
            return []
        }
    }

    // MARK: - Remote sync

    func fetch() async {
        await runRemote(.fetch)
    }

    func pull() async {
        await runRemote(.pull)
    }

    func push() async {
        await runRemote(.push)
    }

    /// Requests cancellation of the in-flight fetch/pull/push; the
    /// transport's `CancelToken` aborts at its next checkpoint and the
    /// operation finishes with a cancellation message.
    func cancelRemoteSync() {
        activeCancelToken?.cancel()
    }

    private func runRemote(_ operation: RemoteOperation) async {
        guard let repository else { return }
        guard loadState == .ready else { return }
        guard let name = remoteName, unsupportedRemoteReason == nil else {
            errorMessage = remoteUnavailableMessage
            return
        }
        guard !isWorking, !isSyncing else { return }

        let label: String
        switch operation {
        case .fetch: label = "Fetching…"
        case .pull: label = "Pulling…"
        case .push: label = "Pushing…"
        }

        let token = CancelToken()
        activeCancelToken = token
        isWorking = true
        isSyncing = true
        progressText = label
        errorMessage = nil

        let environment = remoteEnvironment
        let progress = RemoteProgressForwarder { [weak self] text in
            Task { @MainActor in
                self?.progressText = text
            }
        }
        let task = Task.detached(priority: .userInitiated) { () -> RemoteResult? in
            do {
                let options = RemoteOptions(
                    credentials: environment.credentials,
                    ssh: environment.ssh,
                    progress: progress,
                    cancel: token)
                switch operation {
                case .fetch:
                    let outcome = try repository.fetch(remote: .named(name), options: options)
                    return .fetch(outcome)
                case .pull:
                    let outcome = try repository.pull(remote: .named(name), options: options)
                    return .pull(outcome)
                case .push:
                    let outcome = try repository.push(
                        remote: .named(name), refspecs: [], options: options)
                    return .push(outcome)
                }
            } catch {
                progress.error = error
                return nil
            }
        }
        activeRemoteTask = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            token.cancel()
        }
        activeCancelToken = nil
        activeRemoteTask = nil
        isWorking = false
        isSyncing = false
        progressText = nil

        if let result {
            handleRemoteOutcome(result)
        } else if let error = progress.error {
            if let gitError = error as? GitError, gitError == .cancelled {
                errorMessage = "Operation cancelled."
            } else {
                errorMessage = Self.message(for: error)
            }
        }
        await reload(repository: repository)
    }

    private func handleRemoteOutcome(_ result: RemoteResult) {
        switch result {
        case .fetch:
            break
        case .pull(let outcome):
            switch outcome {
            case .upToDate, .fastForwarded:
                break
            case .diverged(let ahead, let behind):
                errorMessage = "Pull stopped: the local branch and its upstream have diverged"
                    + " (\(ahead) ahead, \(behind) behind). Kestrel only fast-forwards;"
                    + " merge or rebase in another Git client first."
            case .noUpstream:
                errorMessage = "Pull requires the current branch to have an upstream tracking branch."
            case .detachedHead:
                errorMessage = "Pull requires a checked-out branch (HEAD is detached)."
            }
        case .push(let outcome):
            if !outcome.unpackOk {
                errorMessage = "Push failed: the remote rejected the pack."
                return
            }
            let rejected = outcome.refs.filter { !$0.accepted }
            if !rejected.isEmpty {
                let details = rejected.map { ref -> String in
                    if let message = ref.message, !message.isEmpty {
                        return "\(ref.refName) (\(message))"
                    }
                    return ref.refName
                }.joined(separator: "; ")
                errorMessage = "Push rejected: \(details)"
            }
        }
    }

    private final class RemoteProgressForwarder: ProgressSink, @unchecked Sendable {
        private let sink: @Sendable (String) -> Void
        private let lock = NSLock()
        private var storedError: Error?

        var error: Error? {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storedError
            }
            set {
                lock.lock()
                storedError = newValue
                lock.unlock()
            }
        }

        init(_ sink: @escaping @Sendable (String) -> Void) {
            self.sink = sink
        }

        func progress(_ event: ProgressEvent) {
            sink(event.phase)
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
            let texts = try await Task.detached(priority: .userInitiated) {
                try repository.fileDiffTexts(for: entry)
            }.value
            if texts.isGitlink {
                return DiffData(staged: [], unstaged: [], binary: false)
            }
            if texts.binary {
                return DiffData(staged: [], unstaged: [], binary: true)
            }
            let head = texts.headText ?? ""
            let index = texts.indexText ?? ""
            let worktree = texts.worktreeText ?? ""
            return DiffData(
                staged: LineDiffer.displayHunks(old: head, new: index),
                unstaged: LineDiffer.displayHunks(old: index, new: worktree),
                binary: false)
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
        work: @escaping @Sendable (Repository) throws -> Void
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

    static func message(for error: Error) -> String {
        if let gitError = error as? GitError, gitError == .cancelled {
            return "Operation cancelled."
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}
