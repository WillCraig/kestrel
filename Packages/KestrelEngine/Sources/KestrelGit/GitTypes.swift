// Ported from core/crates/git/src/lib.rs, repo.rs, status.rs, branch.rs,
// commit.rs, log.rs, gutter.rs and transport.rs (pure Swift, no processes).
import Foundation

// MARK: - Errors

public enum GitError: Error, Equatable, LocalizedError, CustomStringConvertible, Sendable {
    case open(String)
    case discover(String)
    case statusPlatform(String)
    case statusIter(String)
    case statusIterItem(String)
    case index(String)
    case reference(String)
    case headId(String)
    case branchRemoteTracking(String)
    case mergeBase(String)
    case walk(String)
    case object(String)
    case cancelled
    case bareRepository
    case invalidPath(String)
    case confirmationRequired
    case invalidHunk(String)
    case binaryFile(String)
    case unmergedEntries(String)
    case indexWrite(String)
    case io(String)
    case missingIdentity(String)
    case invalidIdentity(String)
    case emptyCommitMessage
    case nothingToCommit
    case noHeadCommit
    case invalidRefName(String)
    case branchNotFound(String)
    case checkoutConflict([String])
    case refEdit(String)
    case clone(String)

    public var description: String {
        switch self {
        case .open(let m): return "failed to open repository: \(m)"
        case .discover(let m): return "failed to discover repository: \(m)"
        case .statusPlatform(let m): return "failed to create status platform: \(m)"
        case .statusIter(let m): return "status iteration failed: \(m)"
        case .statusIterItem(let m): return "status iteration failed: \(m)"
        case .index(let m): return "failed to read index: \(m)"
        case .reference(let m): return "failed to resolve reference: \(m)"
        case .headId(let m): return "failed to resolve HEAD: \(m)"
        case .branchRemoteTracking(let m): return "failed to compute upstream tracking ref: \(m)"
        case .mergeBase(let m): return "failed to compute merge base: \(m)"
        case .walk(let m): return "commit walk failed: \(m)"
        case .object(let m): return "failed to read object: \(m)"
        case .cancelled: return "operation cancelled"
        case .bareRepository: return "operation requires a working tree (bare repository)"
        case .invalidPath(let m): return "invalid path: \(m)"
        case .confirmationRequired: return "operation requires explicit confirmation"
        case .invalidHunk(let m): return "invalid hunk: \(m)"
        case .binaryFile(let m): return "binary file: \(m)"
        case .unmergedEntries(let m): return "unmerged entries for: \(m)"
        case .indexWrite(let m): return "failed to write index: \(m)"
        case .io(let m): return "io error: \(m)"
        case .missingIdentity(let m): return "missing \(m) identity (set user.name/user.email)"
        case .invalidIdentity(let m): return "invalid identity: \(m)"
        case .emptyCommitMessage: return "empty commit message"
        case .nothingToCommit: return "nothing to commit"
        case .noHeadCommit: return "no HEAD commit to amend"
        case .invalidRefName(let m): return "invalid branch or reference name: \(m)"
        case .branchNotFound(let m): return "branch or revision not found: \(m)"
        case .checkoutConflict(let paths):
            return "checkout would overwrite uncommitted changes in \(paths.count) path(s)"
        case .refEdit(let m): return "reference update failed: \(m)"
        case .clone(let m): return "clone failed: \(m)"
        }
    }

    public var errorDescription: String? { description }
}

// MARK: - Pure helpers (lib.rs)

/// Gutter marker for a diff hunk.
public enum GutterMark: String, Equatable, Hashable, Sendable {
    case added
    case modified
    case deleted
}

/// Classifies a hunk by its old and new line counts.
public func gutterForHunk(oldLines: UInt32, newLines: UInt32) -> GutterMark {
    if oldLines == 0 && newLines == 0 { return .modified }
    if oldLines == 0 { return .added }
    if newLines == 0 { return .deleted }
    return .modified
}

public func gutterForHunk(oldLines: Int, newLines: Int) -> GutterMark {
    gutterForHunk(oldLines: UInt32(clamping: oldLines), newLines: UInt32(clamping: newLines))
}

/// Transport a remote URL needs.
public enum Transport: String, Equatable, Sendable {
    case ssh
    case https
    case local
}

private func hasSchemePrefix(_ url: String, _ prefix: String) -> Bool {
    let bytes = Array(url.utf8)
    let prefixBytes = Array(prefix.utf8)
    guard bytes.count >= prefixBytes.count else { return false }
    return asciiCaseInsensitiveEqual(bytes[..<prefixBytes.count], prefixBytes[...])
}

private func asciiCaseInsensitiveEqual(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Bool {
    guard a.count == b.count else { return false }
    var i = a.startIndex
    var j = b.startIndex
    while i < a.endIndex {
        var x = a[i]
        var y = b[j]
        if x >= 65 && x <= 90 { x += 32 }
        if y >= 65 && y <= 90 { y += 32 }
        if x != y { return false }
        i += 1
        j += 1
    }
    return true
}

private func isScpLike(_ url: String) -> Bool {
    if url.hasPrefix("/") || url.hasPrefix(".") || url.hasPrefix("~") { return false }
    let bytes = Array(url.utf8)
    if bytes.count >= 2, isASCIIAlpha(bytes[0]), bytes[1] == UInt8(ascii: ":") { return false }
    guard let colon = url.firstIndex(of: ":") else { return false }
    let hostPart = url[..<colon]
    return !hostPart.contains("/") && hostPart.contains("@")
}

private func isASCIIAlpha(_ b: UInt8) -> Bool {
    (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
}

/// Picks the transport for a remote URL, including scp-style `git@host:path`.
public func transportForUrl(_ url: String) -> Transport {
    if hasSchemePrefix(url, "https://") || hasSchemePrefix(url, "http://") {
        return .https
    }
    if hasSchemePrefix(url, "ssh://") || isScpLike(url) {
        return .ssh
    }
    return .local
}

// MARK: - Byte paths

/// A git path kept as raw bytes (git paths are byte strings, not
/// necessarily valid UTF-8). Mirrors `repo::bytes_to_path`.
public struct GitBytePath: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var bytes: [UInt8]
    public init(bytes: [UInt8]) { self.bytes = bytes }
    public init(_ string: String) { self.bytes = Array(string.utf8) }
    public var string: String { String(decoding: bytes, as: UTF8.self) }
    public var description: String { string }
}

public func bytesToPath(_ bytes: [UInt8]) -> GitBytePath {
    GitBytePath(bytes: bytes)
}

// MARK: - Cancel token

/// Cooperative cancellation token shared across clones/references.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Int32 = 0

    public init() {}

    public func cancel() {
        lock.lock()
        flag = 1
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        let value = flag != 0
        lock.unlock()
        return value
    }

    public func check() throws {
        if isCancelled { throw GitError.cancelled }
    }
}

// MARK: - Status types

public enum UntrackedFiles: String, Equatable, Sendable {
    case asConfigured
    case none
    case collapsed
    case files
}

public struct StatusOptions: Equatable, Sendable {
    public var untracked: UntrackedFiles
    public var includeIgnored: Bool

    public init(untracked: UntrackedFiles = .asConfigured, includeIgnored: Bool = false) {
        self.untracked = untracked
        self.includeIgnored = includeIgnored
    }

    public static let `default` = StatusOptions()
}

public enum FileIndexStatus: String, Equatable, Hashable, Sendable {
    case unmodified
    case added
    case modified
    case deleted
    case renamed
    case typeChanged
    case conflicted

    public var badgeLetter: String {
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
}

public enum FileWorktreeStatus: String, Equatable, Hashable, Sendable {
    case unmodified
    case modified
    case deleted
    case typeChanged
    case untracked
    case ignored
    case conflicted
    case intentToAdd

    public var badgeLetter: String {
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
}

public struct FileStatusEntry: Equatable, Hashable, Sendable, Identifiable {
    /// Raw repository-relative path bytes (lossless for non-UTF-8 names).
    public var pathBytes: [UInt8]
    public var indexStatus: FileIndexStatus
    public var worktreeStatus: FileWorktreeStatus
    /// Raw rename source bytes when `indexStatus == .renamed`.
    public var renameFromBytes: [UInt8]?
    /// Git mode observed on the index/HEAD axis (e.g. 0o160000 gitlink).
    public var indexMode: UInt32?
    /// Git mode observed on the worktree axis (0o160000 for a present
    /// gitlink directory; nil when absent/untracked).
    public var worktreeMode: UInt32?

    /// Lossy display view of `pathBytes`; use `pathBytes` for lossless
    /// round-trips of non-UTF-8 names.
    public var path: String {
        get { String(decoding: pathBytes, as: UTF8.self) }
        set { pathBytes = Array(newValue.utf8) }
    }

    public var renameFrom: String? {
        get { renameFromBytes.map { String(decoding: $0, as: UTF8.self) } }
        set { renameFromBytes = newValue.map { Array($0.utf8) } }
    }

    public var id: String { path }

    public init(
        path: String, indexStatus: FileIndexStatus, worktreeStatus: FileWorktreeStatus,
        renameFrom: String? = nil
    ) {
        self.pathBytes = Array(path.utf8)
        self.indexStatus = indexStatus
        self.worktreeStatus = worktreeStatus
        self.renameFromBytes = renameFrom.map { Array($0.utf8) }
        self.indexMode = nil
        self.worktreeMode = nil
    }

    public init(
        pathBytes: [UInt8],
        indexStatus: FileIndexStatus,
        worktreeStatus: FileWorktreeStatus,
        renameFromBytes: [UInt8]? = nil,
        indexMode: UInt32? = nil,
        worktreeMode: UInt32? = nil
    ) {
        self.pathBytes = pathBytes
        self.indexStatus = indexStatus
        self.worktreeStatus = worktreeStatus
        self.renameFromBytes = renameFromBytes
        self.indexMode = indexMode
        self.worktreeMode = worktreeMode
    }

    public var isGitlink: Bool {
        indexMode == 0o160000 || worktreeMode == 0o160000
    }

    public var isConflicted: Bool {
        indexStatus == .conflicted || worktreeStatus == .conflicted
    }

    public var hasUncommittedChanges: Bool {
        indexStatus != .unmodified
            || (worktreeStatus != .unmodified && worktreeStatus != .ignored)
    }
}

public struct StatusTask: @unchecked Sendable {
    public let token: CancelToken
    private let handle: Thread
    private let state: ResultBox

    init(token: CancelToken, handle: Thread, state: ResultBox) {
        self.token = token
        self.handle = handle
        self.state = state
    }

    public func cancel() { token.cancel() }

    public func join() throws -> [FileStatusEntry] {
        while !state.finished {
            Thread.sleep(forTimeInterval: 0.001)
        }
        switch state.result {
        case .success(let entries): return entries
        case .failure(let error): throw error
        case .none: return []
        }
    }
}

final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var stored: Result<[FileStatusEntry], GitError>?

    var finished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    var result: Result<[FileStatusEntry], GitError>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func finish(_ result: Result<[FileStatusEntry], GitError>) {
        lock.lock()
        stored = result
        done = true
        lock.unlock()
    }
}

// MARK: - Identity / commit / log / branch types

public struct Identity: Equatable, Hashable, Sendable {
    public var name: String
    public var email: String

    public init(name: String, email: String) {
        self.name = name
        self.email = email
    }

    public init(_ name: String, _ email: String) {
        self.name = name
        self.email = email
    }
}

public struct CommitOptions: Equatable, Sendable {
    public var message: String?
    public var template: String?
    public var author: Identity?
    public var committer: Identity?
    public var allowEmpty: Bool

    public init(
        message: String? = nil,
        template: String? = nil,
        author: Identity? = nil,
        committer: Identity? = nil,
        allowEmpty: Bool = false
    ) {
        self.message = message
        self.template = template
        self.author = author
        self.committer = committer
        self.allowEmpty = allowEmpty
    }
}

public struct CommitDetails: Equatable, Sendable {
    public var oid: String
    public var treeOid: String
    public var parents: [String]
    public var author: Identity
    public var authorTime: String
    public var committer: Identity
    public var committerTime: String
    public var message: String

    public init(
        oid: String,
        treeOid: String,
        parents: [String],
        author: Identity,
        authorTime: String,
        committer: Identity,
        committerTime: String,
        message: String
    ) {
        self.oid = oid
        self.treeOid = treeOid
        self.parents = parents
        self.author = author
        self.authorTime = authorTime
        self.committer = committer
        self.committerTime = committerTime
        self.message = message
    }
}

public struct LogOptions: Equatable, Sendable {
    public var limit: Int
    public var skip: Int

    public init(limit: Int = 50, skip: Int = 0) {
        self.limit = limit
        self.skip = skip
    }

    public static let `default` = LogOptions()
}

public struct CommitInfo: Equatable, Hashable, Sendable {
    public var id: String
    public var shortId: String
    public var summary: String
    public var body: String
    public var authorName: String
    public var authorEmail: String
    public var authorTime: Int64
    public var parents: [String]

    public init(
        id: String,
        shortId: String,
        summary: String,
        body: String,
        authorName: String,
        authorEmail: String,
        authorTime: Int64,
        parents: [String]
    ) {
        self.id = id
        self.shortId = shortId
        self.summary = summary
        self.body = body
        self.authorName = authorName
        self.authorEmail = authorEmail
        self.authorTime = authorTime
        self.parents = parents
    }
}

public struct AheadBehind: Equatable, Hashable, Sendable {
    public var ahead: UInt64
    public var behind: UInt64

    public init(ahead: UInt64, behind: UInt64) {
        self.ahead = ahead
        self.behind = behind
    }
}

public struct BranchInfo: Equatable, Hashable, Sendable, Identifiable {
    public var name: String
    public var fullName: String
    public var isRemote: Bool
    public var tipOid: String?
    public var isCurrent: Bool
    public var upstream: String?
    public var upstreamRemote: String?
    public var aheadBehind: AheadBehind?

    public var id: String { fullName }

    public init(
        name: String,
        fullName: String,
        isRemote: Bool,
        tipOid: String?,
        isCurrent: Bool,
        upstream: String? = nil,
        upstreamRemote: String? = nil,
        aheadBehind: AheadBehind? = nil
    ) {
        self.name = name
        self.fullName = fullName
        self.isRemote = isRemote
        self.tipOid = tipOid
        self.isCurrent = isCurrent
        self.upstream = upstream
        self.upstreamRemote = upstreamRemote
        self.aheadBehind = aheadBehind
    }
}

// MARK: - Transport types (pure planning; network I/O lands in S9)

public enum RemoteRef: Equatable, Sendable {
    case named(String)
    case url(String)
}

public struct CredentialRequest: Equatable, Sendable {
    public var url: String
    public var username: String?

    public init(url: String, username: String? = nil) {
        self.url = url
        self.username = username
    }
}

public struct Credential: Equatable, Sendable {
    public var username: String
    public var password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public protocol CredentialProvider: AnyObject {
    func getCredentials(_ request: CredentialRequest) -> Credential?
    func storeCredentials(_ url: String, _ credential: Credential)
}

extension CredentialProvider {
    public func storeCredentials(_ url: String, _ credential: Credential) {}
}

public protocol SshAuthProvider: AnyObject {
    func privateKey(user: String, host: String) -> Data?
    func checkHostKey(host: String, port: UInt16, fingerprintSha256B64: String) -> Bool
}

public struct ProgressEvent: Equatable, Sendable {
    public var phase: String
    public var current: UInt64?
    public var maximum: UInt64?

    public init(phase: String, current: UInt64? = nil, maximum: UInt64? = nil) {
        self.phase = phase
        self.current = current
        self.maximum = maximum
    }
}

public protocol ProgressSink: AnyObject {
    func progress(_ event: ProgressEvent)
}

public final class RemoteOptions: @unchecked Sendable {
    public var credentials: CredentialProvider?
    public var ssh: SshAuthProvider?
    public var progress: ProgressSink?
    public var cancel: CancelToken

    public init(cancel: CancelToken) {
        self.cancel = cancel
    }

    public init(
        credentials: CredentialProvider? = nil,
        ssh: SshAuthProvider? = nil,
        progress: ProgressSink? = nil,
        cancel: CancelToken
    ) {
        self.credentials = credentials
        self.ssh = ssh
        self.progress = progress
        self.cancel = cancel
    }

    func emit(_ phase: String) {
        progress?.progress(ProgressEvent(phase: phase))
    }
}

public struct FetchedRefUpdate: Equatable, Sendable {
    public var localRef: String
    public var oldOid: String?
    public var newOid: String

    public init(localRef: String, oldOid: String?, newOid: String) {
        self.localRef = localRef
        self.oldOid = oldOid
        self.newOid = newOid
    }
}

public struct FetchOutcome: Equatable, Sendable {
    public var refs: [FetchedRefUpdate]
    public var receivedPack: Bool

    public init(refs: [FetchedRefUpdate] = [], receivedPack: Bool = false) {
        self.refs = refs
        self.receivedPack = receivedPack
    }
}

public enum PullOutcome: Equatable, Sendable {
    case upToDate
    case fastForwarded(branch: String, from: String, to: String)
    case diverged(ahead: UInt64, behind: UInt64)
    case noUpstream
    case detachedHead
}

public struct PushRefOutcome: Equatable, Sendable {
    public var refName: String
    public var accepted: Bool
    public var message: String?

    public init(refName: String, accepted: Bool, message: String? = nil) {
        self.refName = refName
        self.accepted = accepted
        self.message = message
    }
}

public struct PushOutcome: Equatable, Sendable {
    public var unpackOk: Bool
    public var refs: [PushRefOutcome]
    public var packBytes: UInt64

    public init(unpackOk: Bool, refs: [PushRefOutcome], packBytes: UInt64) {
        self.unpackOk = unpackOk
        self.refs = refs
        self.packBytes = packBytes
    }
}

public struct SshTarget: Equatable, Sendable {
    public var user: String
    public var host: String
    public var port: UInt16
    public var path: String

    public init(user: String, host: String, port: UInt16, path: String) {
        self.user = user
        self.host = host
        self.port = port
        self.path = path
    }
}

/// Honest remote transport seam. Network/local fetch/pull/push land in
/// S9 (D5); until then the default implementation reports unavailable
/// rather than faking progress.
public protocol GitRemoteTransport: AnyObject {
    var isAvailable: Bool { get }
    func fetch(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
        -> FetchOutcome
    func pull(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
        -> PullOutcome
    func push(repository: Repository, remote: RemoteRef, refspecs: [String], options: RemoteOptions)
        throws -> PushOutcome
}

public final class UnavailableRemoteTransport: GitRemoteTransport, @unchecked Sendable {
    public init() {}
    public var isAvailable: Bool { false }

    private func unavailable() -> GitError {
        .object(
            "remote transport is unavailable: push/pull/fetch arrive with the pure-Swift git transport (S9)"
        )
    }

    public func fetch(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
        -> FetchOutcome
    {
        throw unavailable()
    }

    public func pull(repository: Repository, remote: RemoteRef, options: RemoteOptions) throws
        -> PullOutcome
    {
        throw unavailable()
    }

    public func push(
        repository: Repository, remote: RemoteRef, refspecs: [String], options: RemoteOptions
    ) throws -> PushOutcome {
        throw unavailable()
    }
}
