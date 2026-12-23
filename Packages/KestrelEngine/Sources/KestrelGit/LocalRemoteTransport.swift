// Pure-Swift local filesystem Git remote transport (paths and file:// URLs).
//
// No processes are spawned and no network APIs are used: fetch and push open
// the target repository through Repository.open, advertise its refs, build or
// ingest packs with the shared strict pack code, and update refs through the
// existing lock/CAS ref transaction. Pull reuses the shared fetch path and
// fast-forwards the checked-out branch with the conflict-aware checkout code.
//
// Choice: pushing to a non-bare repository updates objects and refs only. It
// never writes into a checked-out worktree/index and does not implement
// receive.denyCurrentBranch; the remote worktree is left for the caller/user
// to update explicitly (bare repositories are fully supported).
import Foundation

// MARK: - Local remote resolution

/// Resolves a named remote's fetch/push URL. Named push remotes prefer
/// `remote.<name>.pushurl` over `remote.<name>.url` like Git.
func resolveRemoteURL(
    repository: Repository,
    remote: RemoteRef,
    forPush: Bool
) throws -> String {
    switch remote {
    case .url(let url):
        return url
    case .named(let name):
        let values = repository.configValues()
        if forPush, let pushURL = values["remote.\(name).pushurl"], !pushURL.isEmpty {
            return pushURL
        }
        guard let url = values["remote.\(name).url"], !url.isEmpty else {
            throw GitError.object("remote \"\(name)\" has no URL configured")
        }
        return url
    }
}

/// Resolves a local path or `file://` URL to a standardized filesystem path.
/// Relative paths are resolved against the repository's worktree root (or
/// git directory for bare repositories); `~` is expanded.
func resolveLocalRemotePath(_ raw: String, repository: Repository) throws -> String {
    guard !raw.isEmpty else {
        throw GitError.object("local remote path is empty")
    }
    let lower = raw.lowercased()
    let path: String
    if lower.hasPrefix("file:") {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "file"
        else {
            throw GitError.object("invalid file:// remote URL: \(raw)")
        }
        guard components.query == nil, components.fragment == nil else {
            throw GitError.object("invalid file:// remote URL (query/fragment not allowed): \(raw)")
        }
        if let host = components.host, !host.isEmpty, host.lowercased() != "localhost" {
            throw GitError.object(
                "file:// remote URL must refer to the local host, got host \"\(host)\"")
        }
        guard components.path.hasPrefix("/"), !components.path.isEmpty else {
            throw GitError.object(
                "file:// remote URL must contain an absolute path: \(raw)")
        }
        path = components.path
    } else if raw.contains("://") {
        throw GitError.object(
            "local remote transport only supports local paths and file:// URLs, got \(raw)")
    } else {
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            path = expanded
        } else {
            path = joinPath(repository.worktreeRoot.path, expanded)
        }
    }
    return URL(fileURLWithPath: path).standardizedFileURL.path
}

private func requireLocalRemoteURL(_ url: String) throws {
    switch transportForUrl(url) {
    case .local:
        return
    case .https:
        throw GitError.object(
            "local remote transport does not support HTTP(S) remotes: \(url)")
    case .ssh:
        throw GitError.object(
            "local remote transport does not support SSH remotes: \(url)")
    }
}

private func openLocalRemote(
    path: String,
    originalURL: String,
    forPush: Bool
) throws -> Repository {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        throw GitError.object(
            "local remote \"\(originalURL)\" does not exist (resolved to \(path))")
    }
    do {
        // The local transport never forwards operations to the remote repo's
        // own transport; open it with the honest default seam.
        return try Repository.open(path, remoteTransport: UnavailableRemoteTransport())
    } catch {
        let action = forPush ? "push" : "fetch"
        throw GitError.object(
            "local remote \"\(originalURL)\" is not a git repository for \(action): \(error)")
    }
}

// MARK: - Local ref advertisement

/// Best-effort peel of an annotated tag chain to its first non-tag object.
/// Returns nil for lightweight refs and malformed tags.
private func peelLocalTag(repository: Repository, oid: String) -> String? {
    var current = oid
    var sawTag = false
    for _ in 0..<16 {
        guard let object = try? repository.objectStore.readObject(current) else { return nil }
        if object.type != "tag" {
            return sawTag ? current : nil
        }
        guard let next = try? parseTagTargetOid(tagOid: current, data: object.data) else {
            return nil
        }
        current = next
        sawTag = true
    }
    return nil
}

/// Builds the v0/v1-style advertisement for a local remote repository from
/// its actual refs, HEAD and annotated-tag peeled targets.
func buildLocalAdvertisement(remote: Repository) throws -> RefAdvertisement {
    var refs: [String: String] = [:]
    var peeledRefs: [String: String] = [:]
    for name in remote.allRefNames(prefix: "refs") {
        guard Repository.isValidRefFullName(name) else {
            throw GitError.invalidRefName(
                "local remote advertised invalid ref name \"\(name)\"")
        }
        guard let oid = remote.resolveRef(name) else { continue }
        guard oid.count == 40, GitHash.isHexOid(oid), !GitHash.isZeroId(oid) else {
            throw GitError.object(
                "local remote ref \(name) has invalid object id \"\(oid)\"")
        }
        refs[name] = oid
        if let peeled = peelLocalTag(repository: remote, oid: oid) {
            peeledRefs[name] = peeled
        }
    }
    var symrefs: [String: String] = [:]
    if let headRef = remote.headSymbolicRefName(), Repository.isValidRefFullName(headRef) {
        symrefs["HEAD"] = headRef
    }
    var headOid: String? = nil
    if let head = remote.resolveRef("HEAD"),
       head.count == 40, GitHash.isHexOid(head), !GitHash.isZeroId(head)
    {
        headOid = head
    }
    return RefAdvertisement(
        service: "git-upload-pack",
        refs: refs,
        headOid: headOid,
        capabilities: [],
        symrefs: symrefs,
        peeledRefs: peeledRefs)
}

// MARK: - Local fetch object transfer

private func collectTargetFetchObject(
    remote: Repository,
    id: String,
    type: String,
    haves: [String],
    seen: inout Set<String>,
    ordered: inout [String],
    cancel: CancelToken
) throws {
    try cancel.check()
    switch type {
    case "commit":
        do {
            let ids = try collectPushObjects(repo: remote, tips: [id], hide: haves)
            for item in ids where seen.insert(item).inserted {
                ordered.append(item)
            }
        } catch {
            // A malformed commit object is still transferable for a forced
            // refspec (non-force validation happens before ref updates). A
            // valid commit whose reachable history is missing/malformed must
            // fail rather than silently drop objects.
            if (try? remote.commitInfo(id)) == nil {
                if seen.insert(id).inserted { ordered.append(id) }
            } else {
                throw error
            }
        }
    case "tree":
        if !seen.contains(id) {
            try collectTree(repo: remote, treeId: id, seen: &seen, ordered: &ordered)
        }
    case "blob":
        if seen.insert(id).inserted { ordered.append(id) }
    default:
        throw GitError.object("local remote object \(id) has unknown type \(type)")
    }
}

/// Collects every object reachable from `wants` in the remote repository,
/// hiding commits reachable from the local side's haves where possible.
func collectLocalFetchObjects(
    remote: Repository,
    wants: [String],
    haves: [String],
    cancel: CancelToken
) throws -> [String] {
    var ordered: [String] = []
    var seen = Set<String>()
    for want in wants {
        try cancel.check()
        let object: GitObject
        do {
            object = try remote.objectStore.readObject(want)
        } catch {
            throw GitError.object(
                "local remote is missing wanted object \(want): \(error)")
        }
        if object.type != "tag" {
            try collectTargetFetchObject(
                remote: remote,
                id: want,
                type: object.type,
                haves: haves,
                seen: &seen,
                ordered: &ordered,
                cancel: cancel)
            continue
        }
        var current = want
        var depth = 0
        while depth < 16 {
            try cancel.check()
            let currentObject: GitObject
            do {
                currentObject = try remote.objectStore.readObject(current)
            } catch {
                throw GitError.object(
                    "local remote is missing tag object \(current): \(error)")
            }
            if currentObject.type != "tag" {
                try collectTargetFetchObject(
                    remote: remote,
                    id: current,
                    type: currentObject.type,
                    haves: haves,
                    seen: &seen,
                    ordered: &ordered,
                    cancel: cancel)
                break
            }
            if seen.insert(current).inserted { ordered.append(current) }
            let next: String
            do {
                next = try parseTagTargetOid(tagOid: current, data: currentObject.data)
            } catch {
                throw GitError.object("local remote has malformed tag \(current): \(error)")
            }
            current = next
            depth += 1
        }
        if depth >= 16 {
            throw GitError.object("local remote tag chain too deep at \(want)")
        }
    }
    // plan wants only objects missing locally, so keep every wanted tip in
    // the pack even in pathological hide-set cases.
    for want in wants where seen.insert(want).inserted {
        ordered.append(want)
    }
    return ordered
}

// MARK: - Push object collection helpers

/// Adds non-commit tip targets (annotated tag chains, blobs, trees) that the
/// commit-only helper does not include. Commit targets are already covered
/// by collectPushObjects.
private func augmentPushObjectsWithNonCommitTips(
    repository: Repository,
    tips: [String],
    objects: inout [String]
) throws {
    var seen = Set(objects)
    for tip in tips {
        var current = tip
        for _ in 0..<16 {
            guard let object = try? repository.objectStore.readObject(current) else { break }
            if object.type == "tag" {
                if let next = try? parseTagTargetOid(tagOid: current, data: object.data) {
                    current = next
                    continue
                }
                break
            }
            if object.type == "tree" {
                if !seen.contains(current) {
                    try collectTree(
                        repo: repository, treeId: current, seen: &seen, ordered: &objects)
                }
            } else if object.type == "blob" {
                if seen.insert(current).inserted { objects.append(current) }
            }
            break
        }
    }
}

// MARK: - Pull finishing helper

/// Finishes a fetch with fast-forward-only semantics identical to the Rust
/// pull path: detached/no-upstream/up-to-date/diverged/fast-forwarded, with
/// worktree/index/ref updates through the conflict-aware checkout path.
func finishLocalPull(
    repository: Repository,
    options: RemoteOptions
) throws -> PullOutcome {
    guard let headName = repository.headSymbolicRefName() else {
        return .detachedHead
    }
    let branch = headName.hasPrefix("refs/heads/")
        ? String(headName.dropFirst("refs/heads/".count))
        : headName
    guard let tracking = repository.branchTrackingRefName(headName) else {
        return .noUpstream
    }
    guard let upstreamRaw = repository.resolveRef(tracking) else {
        return .noUpstream
    }
    try options.cancel.check()
    let upstreamTip: String
    do {
        upstreamTip = try repository.peelToCommit(upstreamRaw)
    } catch {
        throw GitError.object(
            "pull: upstream \(tracking) does not point at a commit: \(error)")
    }
    if let headRaw = repository.resolveRef(headName) {
        let headTip: String
        do {
            headTip = try repository.peelToCommit(headRaw)
        } catch {
            throw GitError.object(
                "pull: HEAD \(headName) does not point at a commit: \(error)")
        }
        if headTip == upstreamTip {
            return .upToDate
        }
        try options.cancel.check()
        let upstreamAncestors = try repository.ancestorSet(
            upstreamTip, cancel: options.cancel)
        if upstreamAncestors.contains(headTip) {
            options.emit("pull: fast-forward")
            try options.cancel.check()
            try repository.checkoutTreeForPullFastForward(
                tip: upstreamTip,
                branchFullName: headName,
                expectedOldOid: headRaw)
            return .fastForwarded(branch: branch, from: headTip, to: upstreamTip)
        }
        let localAncestors = try repository.ancestorSet(headTip, cancel: options.cancel)
        return .diverged(
            ahead: UInt64(localAncestors.subtracting(upstreamAncestors).count),
            behind: UInt64(upstreamAncestors.subtracting(localAncestors).count))
    }
    // Unborn branch: adopt the upstream tip wholesale.
    options.emit("pull: fast-forward")
    try options.cancel.check()
    try repository.checkoutTreeForPullFastForward(
        tip: upstreamTip,
        branchFullName: headName,
        expectedOldOid: nil)
    return .fastForwarded(branch: branch, from: "", to: upstreamTip)
}

// MARK: - Local transport

private func sanitizedPushReportMessage(_ raw: String) -> String {
    let collapsed = raw
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return collapsed.isEmpty ? "rejected" : collapsed
}

public final class LocalRemoteTransport: GitRemoteTransport, @unchecked Sendable {
    public init() {}

    public var isAvailable: Bool { true }

    public func fetch(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> FetchOutcome {
        try options.cancel.check()
        let resolved = try resolveFetchRemote(repository: repository, remote: remote)
        try requireLocalRemoteURL(resolved.url)
        let refspecs = try parseFetchRefspecs(resolved.refspecStrings)
        let remotePath = try resolveLocalRemotePath(resolved.url, repository: repository)
        let remoteRepository = try openLocalRemote(
            path: remotePath, originalURL: resolved.url, forPush: false)

        options.emit("handshake")
        try options.cancel.check()
        let advertisement = try buildLocalAdvertisement(remote: remoteRepository)
        try options.cancel.check()
        let plan = try planFetchUpdates(
            repository: repository, advertisement: advertisement, refspecs: refspecs)

        var receivedPack = false
        if !plan.wants.isEmpty {
            options.emit("receiving pack")
            try options.cancel.check()
            let haves = collectFetchHaves(repository: repository)
            let objects = try collectLocalFetchObjects(
                remote: remoteRepository,
                wants: plan.wants,
                haves: haves,
                cancel: options.cancel)
            try options.cancel.check()
            let pack = try buildPack(repo: remoteRepository, objects: objects)
            try options.cancel.check()
            _ = try ingestPack(
                pack,
                into: repository.objectStore,
                cancel: options.cancel
            ) { event in
                options.progress?.progress(event)
            }
            receivedPack = true
        }

        try options.cancel.check()
        let updates = try applyFetchUpdates(
            repository: repository, planned: plan.updates, cancel: options.cancel)
        options.emit("done")
        return FetchOutcome(refs: updates, receivedPack: receivedPack)
    }

    public func pull(
        repository: Repository,
        remote: RemoteRef,
        options: RemoteOptions
    ) throws -> PullOutcome {
        try options.cancel.check()
        if repository.isBare {
            throw GitError.object("cannot pull into a bare repository")
        }
        _ = try fetch(repository: repository, remote: remote, options: options)
        try options.cancel.check()
        return try finishLocalPull(repository: repository, options: options)
    }

    public func push(
        repository: Repository,
        remote: RemoteRef,
        refspecs: [String],
        options: RemoteOptions
    ) throws -> PushOutcome {
        try options.cancel.check()
        let url = try resolveRemoteURL(repository: repository, remote: remote, forPush: true)
        try requireLocalRemoteURL(url)
        let remotePath = try resolveLocalRemotePath(url, repository: repository)
        let specs: [PushSpec]
        if refspecs.isEmpty {
            specs = [try defaultPushSpec(repo: repository)]
        } else {
            specs = try parsePushRefspecs(repo: repository, refspecs: refspecs)
        }
        for spec in specs {
            guard Repository.isValidRefFullName(spec.dst) else {
                throw GitError.invalidRefName(
                    "push destination \"\(spec.dst)\" is not a valid ref name")
            }
        }
        let remoteRepository = try openLocalRemote(
            path: remotePath, originalURL: url, forPush: true)

        options.emit("handshake")
        try options.cancel.check()
        let advertisement = try buildLocalAdvertisement(remote: remoteRepository)
        let advertised = advertisement.refs

        let zero = GitHash.zeroOid()
        var updates: [PushUpdate] = []
        var newTips: [String] = []
        var hide = Array(advertised.values)
        for spec in specs {
            let old = advertised[spec.dst] ?? zero
            if let new = spec.srcOid {
                newTips.append(new)
                if old != zero { hide.append(old) }
            }
            updates.append(PushUpdate(
                dst: spec.dst, old: old, new: spec.srcOid, force: spec.force))
        }

        // Client-side non-fast-forward rejection, mirroring git send-pack and
        // the Rust push path: unforced updates whose advertised old tip is
        // not an ancestor of the new tip are rejected locally and not sent.
        var localRejects: [PushRefOutcome] = []
        var keptUpdates: [PushUpdate] = []
        for update in updates {
            var nonFastForward = false
            if !update.force, update.old != zero, let new = update.new, new != update.old {
                nonFastForward = !isAncestorOf(
                    repo: repository, ancestor: update.old, descendant: new)
            }
            if nonFastForward {
                localRejects.append(PushRefOutcome(
                    refName: update.dst, accepted: false, message: "non-fast-forward"))
            } else {
                keptUpdates.append(update)
            }
        }
        let effectiveUpdates = keptUpdates
        if effectiveUpdates.isEmpty && !localRejects.isEmpty {
            return PushOutcome(unpackOk: true, refs: localRejects, packBytes: 0)
        }

        try options.cancel.check()
        options.emit("counting objects")
        try options.cancel.check()
        var objects = try collectPushObjects(
            repo: repository, tips: newTips, hide: hide)
        for tip in newTips {
            try collectTagChain(repo: repository, id: tip, ordered: &objects)
        }
        try augmentPushObjectsWithNonCommitTips(
            repository: repository, tips: newTips, objects: &objects)
        try options.cancel.check()

        let pack: [UInt8]
        if effectiveUpdates.contains(where: { $0.new != nil }) && !objects.isEmpty {
            options.emit("building pack")
            try options.cancel.check()
            pack = try buildPack(repo: repository, objects: objects)
        } else {
            pack = []
        }
        try options.cancel.check()
        options.emit("sending pack")
        try options.cancel.check()

        // Simulate receive-pack unpack + transactional ref update, then parse
        // the generated report-status through the shared parser.
        var reportLines: [String] = []
        var unpackOk = true
        if !pack.isEmpty {
            do {
                _ = try ingestPack(
                    pack,
                    into: remoteRepository.objectStore,
                    cancel: options.cancel)
            } catch let error as GitError where error == .cancelled {
                throw error
            } catch {
                unpackOk = false
                reportLines.append(
                    "unpack \(sanitizedPushReportMessage(String(describing: error)))")
                for update in effectiveUpdates {
                    reportLines.append("ng \(update.dst) unpacker error")
                }
            }
        }
        if unpackOk {
            reportLines.append("unpack ok")
            if !effectiveUpdates.isEmpty {
                let requests = effectiveUpdates.map { update in
                    RefUpdateRequest(
                        localRef: update.dst,
                        oldOid: update.old == zero ? nil : update.old,
                        newOid: update.new ?? zero)
                }
                do {
                    try options.cancel.check()
                    try remoteRepository.applyRefUpdatesTransactionally(requests)
                    for update in effectiveUpdates {
                        reportLines.append("ok \(update.dst)")
                    }
                } catch let error as GitError where error == .cancelled {
                    throw error
                } catch {
                    let message = sanitizedPushReportMessage(String(describing: error))
                    for update in effectiveUpdates {
                        reportLines.append("ng \(update.dst) \(message)")
                    }
                }
            }
        }
        options.emit("done")
        let report = reportLines.joined(separator: "\n") + "\n"
        let (parsedUnpackOk, messages) = parsePushReport(report)
        let serverRefs = effectiveUpdates.map { update -> PushRefOutcome in
            let accepted: Bool
            if let message = messages[update.dst] {
                accepted = message.isEmpty
            } else {
                accepted = parsedUnpackOk || pack.isEmpty
            }
            let message: String? = messages[update.dst]
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? messages["*unpack*"]
            return PushRefOutcome(
                refName: update.dst, accepted: accepted, message: message)
        }
        return PushOutcome(
            unpackOk: parsedUnpackOk || pack.isEmpty,
            refs: localRejects + serverRefs,
            packBytes: UInt64(pack.count))
    }
}
