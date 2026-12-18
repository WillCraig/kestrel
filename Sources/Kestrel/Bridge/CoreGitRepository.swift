import Foundation
import KestrelCore

/// Swift bridge to kestrel-core's git C ABI (issue #105; core PR #228).
///
/// Replaces the former Swift git engine (`GitRepository` +
/// `GitObjectStore` + `GitIndex` + `GitIgnore`, ~2.7k lines) behind
/// the panel's existing types (`GitStatusReport`, `BranchInfo`,
/// `DiffHunk`, …): status, branches, file staging, commit, branch
/// lifecycle and per-file diffs are core JSON payloads decoded here;
/// fetch/pull/push run through `CoreGitRemoteTransport` below.
///
/// Threading: core handles are single-threaded and every call is
/// synchronous, so each entry point serializes on `lock` (recursive:
/// transport setup reads branches first). Callers may invoke from
/// any thread; transport operations additionally hop to a detached
/// task because they block on network I/O.
///
/// Per-hunk operations and amend call core's additive exports
/// (core #853/#854, present in pin ec8444c). Discard operations pass
/// `confirmed` only after an explicit user confirmation; core rejects
/// an unconfirmed discard.
///
/// Remote credential/SSH callbacks (issue #118) come from the
/// `GitAuthContext` installed on discovery: HTTPS credentials and SSH
/// identities from the Keychain, and a fail-closed known-hosts gate
/// for SSH host keys. Without a context the transport installs
/// give-up/no-key/trust-nothing callbacks instead — the safe default.
/// `runTransport` clears every callback when the call returns; the
/// auth box itself lives as long as the handle, and any pending
/// host-key prompt is withdrawn when the call ends.
final class CoreGitRepository: @unchecked Sendable {
    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()

    /// Worktree root as reported by core (`kestrel_git_workdir`).
    let worktreeRoot: URL
    /// Auth backing for remote transport callbacks, if configured.
    let auth: GitAuthContext?
    /// Box carrying `auth` across the C callback boundary. Retained for
    /// the handle's whole lifetime (core's callback contract: user_data
    /// pointers stay valid while the handle is alive). Core clones the
    /// SSH bridge into its worker thread, which can outlive a failed
    /// transport call (e.g. its 30 s connect timeout), so a box scoped
    /// to one call would leave that worker holding a dangling pointer.
    private let authBox: GitAuthBox?

    private init(handle: OpaquePointer, worktreeRoot: URL, auth: GitAuthContext?) {
        self.handle = handle
        self.worktreeRoot = worktreeRoot
        self.auth = auth
        self.authBox = auth.map(GitAuthBox.init(context:))
    }

    deinit {
        if let handle {
            _ = kestrel_git_close(handle)
        }
    }

    // MARK: - Discovery

    /// Discovers the repository containing `root` (walking up).
    /// Throws `GitError.notARepository` when no repository is found,
    /// mirroring the old Swift engine's contract with the model.
    static func discover(from root: URL, auth: GitAuthContext? = nil) throws -> CoreGitRepository {
        var status = KestrelStatus(rawValue: 0)
        var errorOut = KestrelString(ptr: nil, len: 0)
        let handle: OpaquePointer? = root.path.withCString { pathPtr in
            kestrel_git_discover(pathPtr, &status, &errorOut)
        }
        let message = CoreTaskRunner.takeString(&errorOut)
        if let handle, kestrelStatusIsOk(status) {
            // Report core's worktree root (discovery may have walked
            // up from `root`); fall back to the input path.
            var workdirOut = KestrelString(ptr: nil, len: 0)
            _ = kestrel_git_workdir(handle, &workdirOut)
            let workdir = CoreTaskRunner.takeString(&workdirOut)
            let resolved = workdir.isEmpty ? root : URL(fileURLWithPath: workdir, isDirectory: true)
            return CoreGitRepository(handle: handle, worktreeRoot: resolved, auth: auth)
        }
        if let handle {
            _ = kestrel_git_close(handle)
        }
        if message.hasPrefix("failed to discover repository") {
            throw GitError.notARepository(root.path)
        }
        throw GitError.io(message.isEmpty ? "Couldn't open the repository at “\(root.path)”." : message)
    }

    // MARK: - Handle plumbing

    private func requireHandle() throws -> OpaquePointer {
        guard let handle else { throw GitError.io("The repository is closed.") }
        return handle
    }

    /// Best-effort engine message for the last failed call. Caller
    /// must hold `lock`.
    private func lastErrorMessage() -> String {
        guard let handle else { return "" }
        var out = KestrelString(ptr: nil, len: 0)
        _ = kestrel_git_last_error(handle, &out)
        return CoreTaskRunner.takeString(&out)
    }

    private func check(_ status: KestrelStatus) throws {
        guard kestrelStatusIsOk(status) else {
            let message = lastErrorMessage()
            throw GitError.io(message.isEmpty
                ? "Git operation failed (core status \(status.rawValue))."
                : message)
        }
    }

    /// Runs `body` against the live handle under `lock`, mapping a
    /// non-Ok status to the engine's last-error message.
    private func call<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(try requireHandle())
    }

    private func stringCall(_ body: (OpaquePointer, UnsafeMutablePointer<KestrelString>) -> KestrelStatus) throws -> String {
        try call { handle in
            var out = KestrelString(ptr: nil, len: 0)
            let status = body(handle, &out)
            let text = CoreTaskRunner.takeString(&out)
            try check(status)
            return text
        }
    }

    private func jsonCall<T: Decodable>(
        _ body: (OpaquePointer, UnsafeMutablePointer<KestrelString>) -> KestrelStatus
    ) throws -> T {
        let data = try call { handle -> Data in
            var out = KestrelString(ptr: nil, len: 0)
            let status = body(handle, &out)
            let bytes = CoreTaskRunner.takeData(&out)
            try check(status)
            return bytes
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GitError.io("Couldn't read the repository data (core returned invalid JSON).")
        }
    }

    // MARK: - Identity of the checkout

    var headBranchName: String? {
        let name = (try? stringCall { kestrel_git_branch_name($0, $1) }) ?? ""
        return name.isEmpty ? nil : name
    }

    func headOID() -> String? {
        let oid = (try? stringCall { kestrel_git_head_oid($0, $1) }) ?? ""
        return oid.isEmpty ? nil : oid
    }

    // MARK: - Status and branches

    /// Status with untracked files listed individually (core mode
    /// `Files` = 3), matching the old Swift engine's listing.
    func status() throws -> GitStatusReport {
        let payload: StatusPayload = try jsonCall { handle, out in
            kestrel_git_status(handle, 3, out)
        }
        var entries: [FileStatusEntry] = []
        entries.reserveCapacity(payload.entries.count)
        for entry in payload.entries {
            guard let indexStatus = FileIndexStatus(jsonName: entry.index),
                  let worktreeStatus = FileWorktreeStatus(jsonName: entry.worktree) else {
                throw GitError.io("Couldn't read the repository status (unknown core status).")
            }
            entries.append(FileStatusEntry(
                path: entry.path,
                indexStatus: indexStatus,
                worktreeStatus: worktreeStatus,
                renameFrom: entry.renameFrom))
        }
        return GitStatusReport(entries: entries)
    }

    func branches() throws -> [BranchInfo] {
        let payload: [BranchPayload] = try jsonCall { handle, out in
            kestrel_git_branches(handle, out)
        }
        return payload.map { branch in
            BranchInfo(
                name: branch.name,
                fullName: branch.fullName,
                isRemote: branch.isRemote,
                tipOID: branch.tipOID,
                isCurrent: branch.isCurrent,
                upstream: branch.upstream,
                upstreamRemote: branch.upstreamRemote,
                aheadBehind: branch.aheadBehind.map { AheadBehind(ahead: $0.ahead, behind: $0.behind) })
        }
    }

    // MARK: - Staging and commit (file + hunk; core #853/#854 exports)

    func stageFile(path: String) throws {
        try call { handle in
            let status = path.withCString { kestrel_git_stage_file(handle, $0) }
            try check(status)
        }
    }

    func unstageFile(path: String) throws {
        try call { handle in
            let status = path.withCString { kestrel_git_unstage_file(handle, $0) }
            try check(status)
        }
    }

    /// Stages one worktree hunk (index→worktree change-only range).
    /// Core rejects a stale hunk (the file changed since the diff
    /// was shown) instead of splicing the wrong lines.
    func stageHunk(path: String, hunk: GitHunk) throws {
        try call { handle in
            let status = path.withCString { pathPtr in
                kestrel_git_stage_hunk(
                    handle, pathPtr,
                    hunk.oldRange.lowerBound, hunk.oldRange.count,
                    hunk.newRange.lowerBound, hunk.newRange.count)
            }
            try check(status)
        }
    }

    /// Unstages one staged hunk (HEAD→index change-only range).
    func unstageHunk(path: String, hunk: GitHunk) throws {
        try call { handle in
            let status = path.withCString { pathPtr in
                kestrel_git_unstage_hunk(
                    handle, pathPtr,
                    hunk.oldRange.lowerBound, hunk.oldRange.count,
                    hunk.newRange.lowerBound, hunk.newRange.count)
            }
            try check(status)
        }
    }

    /// Reverts one worktree hunk to its index content. Destructive:
    /// `confirmed` must only be true after an explicit user
    /// confirmation; core rejects `confirmed: false` and changes nothing.
    func discardHunk(path: String, hunk: GitHunk, confirmed: Bool) throws {
        try call { handle in
            let status = path.withCString { pathPtr in
                kestrel_git_discard_hunk(
                    handle, pathPtr,
                    hunk.oldRange.lowerBound, hunk.oldRange.count,
                    hunk.newRange.lowerBound, hunk.newRange.count,
                    confirmed ? 1 : 0)
            }
            try check(status)
        }
    }

    /// Discards all worktree changes to one path (tracked files revert
    /// to index content; untracked files and staged deletions are
    /// removed). Destructive: `confirmed` must only be true after an
    /// explicit user confirmation.
    func discardFile(path: String, confirmed: Bool) throws {
        try call { handle in
            let status = path.withCString { pathPtr in
                kestrel_git_discard_file(handle, pathPtr, confirmed ? 1 : 0)
            }
            try check(status)
        }
    }

    /// Commits the index with `message` (`git commit -m` semantics
    /// in core). Identity comes from the repository config; returns
    /// the new commit OID.
    @discardableResult
    func commit(message: String) throws -> String {
        try call { handle in
            var out = KestrelString(ptr: nil, len: 0)
            let status = message.withCString { messagePtr in
                kestrel_git_commit(handle, messagePtr, nil, nil, nil, nil, 0, &out)
            }
            let oid = CoreTaskRunner.takeString(&out)
            try check(status)
            return oid
        }
    }

    /// Amends HEAD (`git commit --amend` semantics in core): staged
    /// changes are included, author identity/timestamp are preserved
    /// from HEAD, committer comes from config. A `nil` message keeps
    /// HEAD's message (reword-only amend is allowed with no staged
    /// changes); a non-empty message replaces it.
    @discardableResult
    func amend(message: String?) throws -> String {
        try call { handle in
            var out = KestrelString(ptr: nil, len: 0)
            let status: KestrelStatus
            if let message {
                status = message.withCString { messagePtr in
                    kestrel_git_amend(handle, messagePtr, nil, nil, nil, nil, &out)
                }
            } else {
                status = kestrel_git_amend(handle, nil, nil, nil, nil, nil, &out)
            }
            let oid = CoreTaskRunner.takeString(&out)
            try check(status)
            return oid
        }
    }

    // MARK: - Branch lifecycle

    func createBranch(name: String) throws {
        try call { handle in
            let status = name.withCString { kestrel_git_create_branch(handle, $0, nil) }
            try check(status)
        }
    }

    func checkoutBranch(name: String) throws {
        try call { handle in
            let status = name.withCString { kestrel_git_checkout_branch(handle, $0) }
            try check(status)
        }
    }

    func deleteBranch(name: String, force: Bool) throws {
        try call { handle in
            let status = name.withCString { kestrel_git_delete_branch(handle, $0, force ? 1 : 0) }
            try check(status)
        }
    }

    // MARK: - Diffs

    /// Staged (HEAD→index) and unstaged (index→worktree) display
    /// hunks for one status entry, from core. Binary worktree
    /// content short-circuits like the old engine. Renamed staged
    /// diffs key off the new path only (core `diff_file` has no
    /// rename-source parameter) — the panel header still names the
    /// source path.
    func diffs(for entry: FileStatusEntry) throws -> (staged: [DiffHunk], unstaged: [DiffHunk], binary: Bool) {
        let worktreeURL = worktreeRoot.appendingPathComponent(entry.path)
        if let data = try? Data(contentsOf: worktreeURL), gitIsBinaryContent(data) {
            return ([], [], true)
        }
        let staged: DiffPayload = try diffPayload(path: entry.path, staged: true)
        let unstaged: DiffPayload = try diffPayload(path: entry.path, staged: false)
        return (staged.hunks.map(DiffHunk.init(core:)), unstaged.hunks.map(DiffHunk.init(core:)), false)
    }

    private func diffPayload(path: String, staged: Bool) throws -> DiffPayload {
        try call { handle -> DiffPayload in
            var out = KestrelString(ptr: nil, len: 0)
            let status = path.withCString { pathPtr in
                kestrel_git_diff_file(handle, pathPtr, staged ? 1 : 0, nil, 3, &out)
            }
            let data = CoreTaskRunner.takeData(&out)
            try check(status)
            do {
                return try JSONDecoder().decode(DiffPayload.self, from: data)
            } catch {
                throw GitError.io("Couldn't read the diff for “\(path)” (core returned invalid JSON).")
            }
        }
    }
}

// MARK: - Core JSON payloads

private struct StatusPayload: Decodable {
    struct Entry: Decodable {
        var path: String
        var renameFrom: String?
        var index: String
        var worktree: String

        enum CodingKeys: String, CodingKey {
            case path, index, worktree
            case renameFrom = "rename_from"
        }
    }

    var branch: String?
    var headOID: String?
    var entries: [Entry]

    enum CodingKeys: String, CodingKey {
        case branch, entries
        case headOID = "head_oid"
    }
}

private struct BranchPayload: Decodable {
    struct AheadBehindPayload: Decodable {
        var ahead: Int
        var behind: Int
    }

    var name: String
    var fullName: String
    var isRemote: Bool
    var tipOID: String?
    var isCurrent: Bool
    var upstream: String?
    var upstreamRemote: String?
    var aheadBehind: AheadBehindPayload?

    enum CodingKeys: String, CodingKey {
        case name, upstream
        case fullName = "full_name"
        case isRemote = "is_remote"
        case tipOID = "tip_oid"
        case isCurrent = "is_current"
        case upstreamRemote = "upstream_remote"
        case aheadBehind = "ahead_behind"
    }
}

struct DiffPayload: Decodable {
    struct Line: Decodable {
        var kind: String
        var oldLine: Int?
        var newLine: Int?
        var text: String

        enum CodingKeys: String, CodingKey {
            case kind, text
            case oldLine = "old_line"
            case newLine = "new_line"
        }
    }

    struct Hunk: Decodable {
        var oldStart: Int
        var oldCount: Int
        var newStart: Int
        var newCount: Int
        var lines: [Line]

        enum CodingKeys: String, CodingKey {
            case lines
            case oldStart = "old_start"
            case oldCount = "old_count"
            case newStart = "new_start"
            case newCount = "new_count"
        }
    }

    var path: String
    var staged: Bool
    var hunks: [Hunk]
}

extension FileIndexStatus {
    /// Core status JSON spelling → Swift case.
    init?(jsonName: String) {
        switch jsonName {
        case "unmodified": self = .unmodified
        case "added": self = .added
        case "modified": self = .modified
        case "deleted": self = .deleted
        case "renamed": self = .renamed
        case "type_changed": self = .typeChanged
        case "conflicted": self = .conflicted
        default: return nil
        }
    }
}

extension FileWorktreeStatus {
    /// Core status JSON spelling → Swift case.
    init?(jsonName: String) {
        switch jsonName {
        case "unmodified": self = .unmodified
        case "modified": self = .modified
        case "deleted": self = .deleted
        case "type_changed": self = .typeChanged
        case "untracked": self = .untracked
        case "ignored": self = .ignored
        case "intent_to_add": self = .intentToAdd
        case "conflicted": self = .conflicted
        default: return nil
        }
    }
}

extension DiffHunk {
    /// Display hunk from one core diff hunk. Core's `old_start` /
    /// `new_start` / `old_count` / `new_count` already describe the
    /// change-only range (0-based), and the hunk's `lines` carry the
    /// context-expanded rows around it; line text has no terminator
    /// (`LineDiffer`-sourced hunks keep theirs).
    init(core hunk: DiffPayload.Hunk) {
        let coreRange = GitHunk(
            oldRange: hunk.oldStart..<(hunk.oldStart + hunk.oldCount),
            newRange: hunk.newStart..<(hunk.newStart + hunk.newCount))
        let lines = hunk.lines.map { line -> DiffLine in
            let kind: DiffLineKind
            switch line.kind {
            case "delete":
                kind = .removed
            case "insert":
                kind = .added
            default:
                kind = .context
            }
            return DiffLine(
                kind: kind,
                text: line.text,
                oldLineNumber: line.oldLine,
                newLineNumber: line.newLine)
        }
        self.init(core: coreRange, lines: lines)
    }
}

// MARK: - Remote transport (fetch / pull / push)

/// Box carrying the caller's progress handler across the C
/// callback boundary for one synchronous transport operation.
private final class GitProgressBox: @unchecked Sendable {
    var handler: (@Sendable (String) -> Void)?
}

private struct FetchPayload: Decodable {
    struct RefUpdate: Decodable {
        var localRef: String

        enum CodingKeys: String, CodingKey {
            case localRef = "local_ref"
        }
    }

    var receivedPack: Bool
    var refs: [RefUpdate]

    enum CodingKeys: String, CodingKey {
        case refs
        case receivedPack = "received_pack"
    }
}

private struct PullPayload: Decodable {
    var outcome: String
    var branch: String?
    var from: String?
    var to: String?
    var ahead: Int?
    var behind: Int?
}

private struct PushPayload: Decodable {
    struct RefResult: Decodable {
        var refName: String
        var accepted: Bool
        var message: String?

        enum CodingKeys: String, CodingKey {
            case accepted, message
            case refName = "ref_name"
        }
    }

    var unpackOK: Bool
    var refs: [RefResult]

    enum CodingKeys: String, CodingKey {
        case refs
        case unpackOK = "unpack_ok"
    }
}

/// Core-backed `GitRemoteTransport` (issue #105): lights up the
/// panel's fetch/pull/push buttons. The remote is the current
/// branch's upstream remote, falling back to `origin`.
struct CoreGitRemoteTransport: GitRemoteTransport {
    var isAvailable: Bool { true }

    func fetch(repository: CoreGitRepository, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await repository.fetch(progress: progress)
    }

    func pull(repository: CoreGitRepository, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await repository.pull(progress: progress)
    }

    func push(repository: CoreGitRepository, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await repository.push(progress: progress)
    }
}

extension CoreGitRepository {
    func fetch(progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let remote = currentRemoteName()
        let payload: FetchPayload = try await runTransport(remote: remote, progress: progress) { handle, remotePtr, out in
            kestrel_git_fetch(handle, remotePtr, 0, out)
        }
        if payload.refs.isEmpty {
            return "Fetched from \(remote): already up to date."
        }
        return "Fetched from \(remote): \(payload.refs.count) ref(s) updated."
    }

    func pull(progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let remote = currentRemoteName()
        let payload: PullPayload = try await runTransport(remote: remote, progress: progress) { handle, remotePtr, out in
            kestrel_git_pull(handle, remotePtr, 0, out)
        }
        switch payload.outcome {
        case "up_to_date":
            return "Pull: already up to date."
        case "fast_forwarded":
            let branch = payload.branch ?? "branch"
            if let from = payload.from, let to = payload.to {
                return "Fast-forwarded \(branch) (\(String(from.prefix(7))) → \(String(to.prefix(7))))."
            }
            return "Fast-forwarded \(branch)."
        case "diverged":
            return "Pull stopped: local and remote diverged "
                + "(\(payload.ahead ?? 0) ahead, \(payload.behind ?? 0) behind). "
                + "Merge or rebase on your Mac, then pull again."
        case "no_upstream":
            return "Pull: this branch has no upstream. "
                + "Set one up on your Mac (git branch --set-upstream-to), then pull again."
        case "detached_head":
            return "Pull: HEAD is detached. Check out a branch first."
        default:
            return "Pulled from \(remote)."
        }
    }

    func push(progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let current = (try? branches())?.first(where: \.isCurrent)
        let remote = current?.upstreamRemote ?? "origin"
        let refspec = pushRefspec(for: current, remote: remote)
        let payload: PushPayload = try await runTransport(remote: remote, progress: progress) { handle, remotePtr, out in
            guard let refspec else {
                return kestrel_git_push(handle, remotePtr, 0, nil, out)
            }
            return refspec.withCString { specPtr in
                kestrel_git_push(handle, remotePtr, 0, specPtr, out)
            }
        }
        let rejected = payload.refs.filter { !$0.accepted }
        if rejected.isEmpty, payload.unpackOK {
            return "Pushed to \(remote)."
        }
        let names = rejected.map(\.refName).joined(separator: ", ")
        return "Push to \(remote) was rejected for: \(names.isEmpty ? "unknown refs" : names). "
            + "Pull first or resolve on your Mac, then push again."
    }

    /// Upstream remote of the current branch, else `origin`.
    private func currentRemoteName() -> String {
        let current = (try? branches())?.first(where: \.isCurrent)
        return current?.upstreamRemote ?? "origin"
    }

    /// Explicit `branch:branch` refspec matching core's default push
    /// (upstream branch when configured, else same-named). Core's C
    /// ABI tests exercise explicit refspecs; nil would rely on the
    /// engine's default-refspec path (known flaky over local file
    /// transport in core PR #228). Nil only for detached HEAD.
    private func pushRefspec(for current: BranchInfo?, remote: String) -> String? {
        guard let current else { return nil }
        let destination: String
        if let upstream = current.upstream, upstream.hasPrefix(remote + "/") {
            destination = String(upstream.dropFirst(remote.count + 1))
        } else {
            destination = current.name
        }
        return "\(current.name):\(destination)"
    }

    /// Runs one blocking transport call off the calling thread with
    /// progress and give-up credential/SSH callbacks installed.
    private func runTransport<T: Decodable>(
        remote: String,
        progress: @escaping @Sendable (String) -> Void,
        operation: @escaping (OpaquePointer, UnsafePointer<CChar>, UnsafeMutablePointer<KestrelString>) -> KestrelStatus
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated) { [self] in
            try lock.withLock {
                let handle = try requireHandle()
                let box = GitProgressBox()
                box.handler = progress
                let boxPtr = Unmanaged.passUnretained(box).toOpaque()
                _ = kestrel_git_set_progress_callback(handle, { userData, message, current, maximum in
                    guard let userData, let message else { return }
                    let box = Unmanaged<GitProgressBox>.fromOpaque(userData).takeUnretainedValue()
                    let text = String(cString: message)
                    let label = maximum > 0 && current >= 0 ? "\(text) (\(current)/\(maximum))" : text
                    box.handler?(label)
                }, boxPtr)
                // Install auth callbacks backed by the configured
                // context (Keychain HTTPS credentials, Keychain SSH
                // identity, fail-closed known-hosts gate). Without a
                // context, give up / supply no key / trust nothing so
                // authenticated remotes fail visibly instead of
                // trusting anything. `authBox` is owned by the
                // repository for the handle's lifetime (see the
                // property docs); every callback is cleared when the
                // call returns.
                if let authBox {
                    let authPtr = Unmanaged.passUnretained(authBox).toOpaque()
                    _ = kestrel_git_set_credential_callback(
                        handle, gitCredentialGetCallback, authPtr, gitCredentialStoreCallback, authPtr)
                    _ = kestrel_git_set_ssh_callback(
                        handle, gitSSHKeyCallback, authPtr, gitSSHHostKeyCallback, authPtr)
                } else {
                    _ = kestrel_git_set_credential_callback(handle, { _, _, _, _, _ in 0 }, nil, { _, _, _, _ in }, nil)
                    _ = kestrel_git_set_ssh_callback(handle, { _, _, _, _ in 0 }, nil, { _, _, _, _, _ in 0 }, nil)
                }
                defer {
                    // The operation is over: withdraw any host-key
                    // trust sheet still waiting on it, then clear all
                    // callbacks before returning.
                    auth?.hostKeys.cancelPending()
                    _ = kestrel_git_set_progress_callback(handle, nil, nil)
                    _ = kestrel_git_set_credential_callback(handle, nil, nil, nil, nil)
                    _ = kestrel_git_set_ssh_callback(handle, nil, nil, nil, nil)
                    withExtendedLifetime(box) {}
                }
                var out = KestrelString(ptr: nil, len: 0)
                let status = remote.withCString { operation(handle, $0, &out) }
                let data = CoreTaskRunner.takeData(&out)
                try check(status)
                do {
                    return try JSONDecoder().decode(T.self, from: data)
                } catch {
                    throw GitError.io("Couldn't read the remote result (core returned invalid JSON).")
                }
            }
        }.value
    }
}
