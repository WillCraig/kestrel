import Darwin
// Shared fetch side effects for all transports: FETCH_HEAD, remote-HEAD
// symbolic tracking ref, and transactional ref reflogs.
//
// Failure policy:
// - FETCH_HEAD and refs/remotes/<remote>/HEAD are staged to temp files
//   outside the refs/ tree (gitDir/commonDir root, same filesystem) with
//   symlink/non-regular refusal before the ref transaction runs. Any cancel,
//   validation or ref-transaction failure aborts the temp files, so
//   failed/cancelled fetches never replace FETCH_HEAD or remote HEAD and
//   leave no temp files behind. Final parent directories (for remote HEAD)
//   are created only at commit; failed staging/transactions leave no empty
//   refs/remotes/<remote> directories behind.
// - Ref reflog entries are appended by applyRefUpdatesTransactionally only
//   after every ref rename/delete committed, so rolled-back CAS/late-rename
//   failures leave no reflog entries.
// - After the ref transaction commits, the staged FETCH_HEAD and remote-HEAD
//   files are atomically renamed into place. Remote HEAD uses an optimistic
//   compare-and-swap against its staged snapshot (concurrent update fails
//   closed). FETCH_HEAD is last-writer-wins like Git. A rename/CAS failure
//   after refs committed is reported as an error; already-committed
//   refs/reflogs are not rolled back (preflight staging makes this a
//   same-filesystem rename-only edge).
// - Scope: FETCH_HEAD is a transient pseudo-ref and, like Git/gix, has no
//   reflog file; updated refs (including deletions, recorded as old -> zero)
//   and HEAD (pull fast-forward) get reflog entries. Local transport pushes
//   append remote reflogs; HTTP/SSH remote reflogs are owned by the server.
// - URL display (FETCH_HEAD descriptions and URL reflog labels) redacts
//   authority credentials (`scheme://user:pass@host/...` -> `scheme://host/...`)
//   while preserving scp-like `user@host:path` remotes, matching Git.
import Foundation

struct FetchFinalizationContext {
    var remote: RemoteRef
    var resolvedURL: String
    var advertisement: RefAdvertisement
    var refspecs: [FetchRefspec]

    var reflogLabel: String {
        switch remote {
        case .named(let name):
            return name
        case .url(let url):
            return displayRemoteURL(url)
        }
    }
}

/// Removes URL authority userinfo (`user[:password]@`) from scheme URLs.
/// scp-like `user@host:path` values have no `://` and are left untouched.
func redactAuthorityCredentials(_ raw: String) -> String {
    guard let schemeRange = raw.range(of: "://") else { return raw }
    let authorityStart = schemeRange.upperBound
    let authorityEnd =
        raw[authorityStart...].firstIndex(where: {
            $0 == "/" || $0 == "?" || $0 == "#"
        }) ?? raw.endIndex
    let authority = raw[authorityStart..<authorityEnd]
    guard let at = authority.lastIndex(of: "@") else { return raw }
    return String(raw[..<authorityStart])
        + String(raw[authority.index(after: at)...])
}

func displayRemoteURL(_ raw: String) -> String {
    var value = redactAuthorityCredentials(raw)
    while value.count > 1, value.hasSuffix("/") {
        value.removeLast()
    }
    if value.hasSuffix(".git") {
        value.removeLast(4)
    }
    return value
}

private let fetchTempPrefix = ".kestrel-git-fetch-tmp-"

/// Best-effort cleanup of stale fetch staging files. In old staging
/// locations under refs/ all matching files are stale; in gitDir/commonDir
/// roots only files whose embedded pid is no longer alive are removed so a
/// concurrent fetch in another process is not disturbed.
func cleanupStaleFetchTempFiles(in directoryPath: String, removeAll: Bool) {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directoryPath) else {
        return
    }
    for name in entries where name.hasPrefix(fetchTempPrefix) {
        let path = (directoryPath as NSString).appendingPathComponent(name)
        if !removeAll {
            let rest = name.dropFirst(fetchTempPrefix.count)
            let pidText = rest.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            guard let pid = Int32(pidText), pid > 0 else { continue }
            if pid == getpid() { continue }
            if kill(pid, 0) == 0 || errno == EPERM { continue }
        }
        _ = Darwin.unlink(path)
    }
}

private enum StagedPriorState {
    case unchecked
    case missing
    case content(Data)
}

private final class StagedAtomicFile {
    let label: String
    let rootPath: String
    let relPath: String
    let finalPath: String
    let parentPath: String
    let tempDirectoryPath: String
    let pruneEmptyParentRoot: String?
    private let priorState: StagedPriorState
    private var tempPath: String = ""
    private var createdParent = false
    private(set) var committed = false

    init(
        rootPath: String,
        relPath: String,
        tempDirectoryPath: String,
        bytes: [UInt8],
        label: String,
        priorState: StagedPriorState = .unchecked,
        pruneEmptyParentRoot: String? = nil
    ) throws {
        self.label = label
        self.rootPath = rootPath
        self.relPath = relPath
        self.finalPath = (rootPath as NSString).appendingPathComponent(relPath)
        self.parentPath = (finalPath as NSString).deletingLastPathComponent
        self.tempDirectoryPath = tempDirectoryPath
        self.pruneEmptyParentRoot = pruneEmptyParentRoot
        self.priorState = priorState

        do {
            try refuseSymlinkedParentPath(workDir: rootPath, rel: relPath)
        } catch {
            throw GitError.refEdit(
                "refusing to write \(label) through non-normal/symlinked path: \(error)")
        }
        var existingMode: UInt32?
        if let st = lstatPath(finalPath) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 {
                throw GitError.refEdit("refusing to write symlinked \(label)")
            }
            if kind != 0o100000 {
                throw GitError.refEdit("refusing to replace non-regular \(label)")
            }
            existingMode = st.permissions & 0o7777
        }
        guard lstatIsDirectory(tempDirectoryPath) else {
            throw GitError.io("staging directory missing for \(label)")
        }

        var created: String?
        var fd: Int32 = -1
        for _ in 0..<4096 {
            let candidate = (tempDirectoryPath as NSString)
                .appendingPathComponent(Self.tempName(for: finalPath))
            let opened = Darwin.open(
                candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o666))
            if opened >= 0 {
                fd = opened
                created = candidate
                break
            }
            if errno == EEXIST { continue }
            throw GitError.io(
                "cannot create temp file for \(label): \(errnoString())")
        }
        guard let temp = created else {
            throw GitError.io("no free temp name for \(label)")
        }
        self.tempPath = temp
        var closed = false
        do {
            if let existingMode, fchmod(fd, mode_t(existingMode)) != 0 {
                throw IOFailure("chmod \(temp): \(errnoString())")
            }
            try writeAll(fd: fd, bytes: bytes, path: temp)
            if fsync(fd) != 0 {
                throw IOFailure("fsync \(temp): \(errnoString())")
            }
            close(fd)
            closed = true
        } catch {
            if !closed { close(fd) }
            _ = Darwin.unlink(temp)
            throw GitError.io("cannot stage \(label): \(error)")
        }
    }

    deinit {
        if !committed { _ = Darwin.unlink(tempPath) }
    }

    private static let counterLock = NSLock()
    private static var counter: UInt64 = 0

    private static func tempName(for finalPath: String) -> String {
        counterLock.lock()
        let value = counter
        counter &+= 1
        counterLock.unlock()
        let base = (finalPath as NSString).lastPathComponent
        return "\(fetchTempPrefix)\(getpid())-\(value)-\(base)"
    }

    private func abortAndPrune() {
        abort()
        if createdParent, let pruneRoot = pruneEmptyParentRoot {
            pruneEmptyParents(root: pruneRoot, dir: parentPath)
        }
    }

    func commit() throws {
        guard !committed else { return }
        let parentExisted = lstatIsDirectory(parentPath)
        do {
            try refuseSymlinkedParentPath(workDir: rootPath, rel: relPath)
            if !parentExisted {
                createdParent = true
                try createDirectoryAll(parentPath)
            }
            try refuseSymlinkedParentPath(workDir: rootPath, rel: relPath)
        } catch {
            abortAndPrune()
            throw GitError.refEdit(
                "cannot prepare parent for \(label): \(error)")
        }
        switch priorState {
        case .unchecked:
            break
        case .missing:
            if lstatExists(finalPath) {
                abortAndPrune()
                throw GitError.refEdit("\(label) changed concurrently (expected missing)")
            }
        case .content(let expected):
            if lstatIsSymlink(finalPath) {
                abortAndPrune()
                throw GitError.refEdit("refusing to replace symlinked \(label)")
            }
            guard lstatIsRegularFile(finalPath),
                let current = try? Data(contentsOf: URL(fileURLWithPath: finalPath)),
                current == expected
            else {
                abortAndPrune()
                throw GitError.refEdit("\(label) changed concurrently")
            }
        }
        if lstatIsSymlink(finalPath) {
            abortAndPrune()
            throw GitError.refEdit("refusing to replace symlinked \(label)")
        }
        if let st = lstatPath(finalPath), (st.mode & 0o170000) != 0o100000 {
            abortAndPrune()
            throw GitError.refEdit("refusing to replace non-regular \(label)")
        }
        if Darwin.rename(tempPath, finalPath) != 0 {
            let message = errnoString()
            abortAndPrune()
            throw GitError.io("cannot commit \(label): \(message)")
        }
        committed = true
        let fd = Darwin.open(parentPath, O_RDONLY)
        if fd >= 0 {
            _ = fsync(fd)
            close(fd)
        }
    }

    func abort() {
        if !committed {
            _ = Darwin.unlink(tempPath)
        }
    }
}

struct PreparedFetchSideEffects {
    private let repository: Repository
    private var files: [StagedAtomicFile]
    private let remoteHeadReflog: (ref: String, old: String, new: String, message: String)?

    fileprivate init(
        repository: Repository,
        files: [StagedAtomicFile],
        remoteHeadReflog: (ref: String, old: String, new: String, message: String)?
    ) {
        self.repository = repository
        self.files = files
        self.remoteHeadReflog = remoteHeadReflog
    }

    func abort() {
        for file in files { file.abort() }
    }

    func commit() throws {
        for (index, file) in files.enumerated() {
            do {
                try file.commit()
            } catch {
                for remaining in files[(index + 1)...] { remaining.abort() }
                throw error
            }
        }
        if let reflog = remoteHeadReflog {
            _ = try repository.appendReflogChecked(
                ref: reflog.ref, old: reflog.old, new: reflog.new, message: reflog.message)
        }
    }
}

private struct RemoteTrackingHeadTarget {
    var remoteRef: String
    var localRef: String
    var oid: String
}

private func resolveRemoteTrackingHeadTarget(
    repository: Repository,
    advertisement: RefAdvertisement,
    refspecs: [FetchRefspec]
) -> RemoteTrackingHeadTarget? {
    func trackingRef(for remoteRef: String) -> String? {
        guard remoteRef.hasPrefix("refs/heads/") else { return nil }
        // Only use a destination actually mapped by the configured fetch
        // refspec(s) under refs/remotes. Never synthesize a fallback under
        // refs/remotes/<remote>/ that the fetch did not write.
        for spec in refspecs {
            if let mapped = mapFetchRefspec(spec, remoteRef: remoteRef),
                mapped.hasPrefix("refs/remotes/"),
                Repository.isValidRefFullName(mapped)
            {
                return mapped
            }
        }
        return nil
    }

    // Prefer the advertised HEAD symref, but only when its target is itself
    // an advertised branch (avoids creating a remote HEAD pointing nowhere).
    if let symref = advertisement.symrefs["HEAD"],
        symref.hasPrefix("refs/heads/"),
        let oid = advertisement.refs[symref],
        let localRef = trackingRef(for: symref)
    {
        return RemoteTrackingHeadTarget(remoteRef: symref, localRef: localRef, oid: oid)
    }

    // Fallback: resolve the advertised HEAD OID to an advertised branch; if
    // several branches share the OID, prefer the local current branch name,
    // then deterministically the first sorted branch.
    guard let headOid = advertisement.headOid else { return nil }
    let matches = advertisement.refs.keys.filter {
        $0.hasPrefix("refs/heads/") && advertisement.refs[$0] == headOid
    }.sorted()
    guard !matches.isEmpty else { return nil }
    let preferred = repository.headSymbolicRefName()
    let chosen = preferred.flatMap { matches.contains($0) ? $0 : nil } ?? matches[0]
    guard let localRef = trackingRef(for: chosen) else { return nil }
    return RemoteTrackingHeadTarget(remoteRef: chosen, localRef: localRef, oid: headOid)
}

func buildFetchHeadData(
    repository: Repository,
    advertisement: RefAdvertisement,
    resolvedURL: String,
    refspecs: [FetchRefspec]
) -> Data {
    let displayURL = displayRemoteURL(resolvedURL)
    var currentMergeRef: String?
    if let headRef = repository.headSymbolicRefName(),
        headRef.hasPrefix("refs/heads/")
    {
        let branch = String(headRef.dropFirst("refs/heads/".count))
        let configured = repository.configValues()["branch.\(branch).merge"]
        if let configured, !configured.isEmpty {
            currentMergeRef =
                configured.hasPrefix("refs/")
                ? configured
                : "refs/heads/\(configured)"
        } else {
            currentMergeRef = headRef
        }
    }

    struct Entry {
        var remoteRef: String
        var oid: String
        var merge: Bool
    }
    var entries: [Entry] = []
    var seen = Set<String>()
    for remoteRef in advertisement.refs.keys.sorted() {
        guard let oid = advertisement.refs[remoteRef] else { continue }
        guard
            refspecs.contains(where: {
                mapFetchRefspec($0, remoteRef: remoteRef) != nil
            })
        else { continue }
        guard seen.insert(remoteRef).inserted else { continue }
        let merge =
            remoteRef.hasPrefix("refs/heads/")
            && currentMergeRef == remoteRef
        entries.append(Entry(remoteRef: remoteRef, oid: oid, merge: merge))
    }
    entries.sort { a, b in
        if a.merge != b.merge { return a.merge && !b.merge }
        return lexicographicallyPrecedesBytes(Array(a.remoteRef.utf8), Array(b.remoteRef.utf8))
    }

    var out = ""
    for entry in entries {
        let description: String
        if entry.remoteRef.hasPrefix("refs/heads/") {
            let branch = String(entry.remoteRef.dropFirst("refs/heads/".count))
            description = "branch '\(branch)' of \(displayURL)"
        } else if entry.remoteRef.hasPrefix("refs/tags/") {
            let tag = String(entry.remoteRef.dropFirst("refs/tags/".count))
            description = "tag '\(tag)' of \(displayURL)"
        } else {
            description = "'\(entry.remoteRef)' of \(displayURL)"
        }
        if entry.merge {
            out += "\(entry.oid)\t\t\(description)\n"
        } else {
            out += "\(entry.oid)\tnot-for-merge\t\(description)\n"
        }
    }
    return Data(out.utf8)
}

func prepareFetchSideEffects(
    repository: Repository,
    context: FetchFinalizationContext,
    cancel: CancelToken
) throws -> PreparedFetchSideEffects {
    try cancel.check()
    let tempDirs = [repository.gitDir.path, repository.commonDir.path]
    for dir in tempDirs {
        cleanupStaleFetchTempFiles(in: dir, removeAll: false)
    }
    var files: [StagedAtomicFile] = []
    var remoteHeadReflog: (String, String, String, String)?
    do {
        let fetchHead = buildFetchHeadData(
            repository: repository,
            advertisement: context.advertisement,
            resolvedURL: context.resolvedURL,
            refspecs: context.refspecs)
        files.append(
            try StagedAtomicFile(
                rootPath: repository.gitDir.path,
                relPath: "FETCH_HEAD",
                tempDirectoryPath: repository.gitDir.path,
                bytes: [UInt8](fetchHead),
                label: "FETCH_HEAD"))

        if case .named(let remoteName) = context.remote {
            let remoteHeadRef = "refs/remotes/\(remoteName)/HEAD"
            let remoteHeadParent = repository.commonDir
                .appendingPathComponent(remoteHeadRef)
                .deletingLastPathComponent().path
            // Any matching temp file in the old refs-relative staging
            // location is stale; clean it opportunistically.
            cleanupStaleFetchTempFiles(in: remoteHeadParent, removeAll: true)
            if Repository.isValidRefFullName(remoteHeadRef),
                let target = resolveRemoteTrackingHeadTarget(
                    repository: repository,
                    advertisement: context.advertisement,
                    refspecs: context.refspecs)
            {
                let existing = repository.readSymbolicRefTarget(remoteHeadRef)
                if existing != target.localRef {
                    let finalPath = repository.commonDir
                        .appendingPathComponent(remoteHeadRef).path
                    let prior: StagedPriorState
                    if let st = lstatPath(finalPath) {
                        let kind = st.mode & 0o170000
                        if kind == 0o120000 {
                            throw GitError.refEdit("refusing to write symlinked \(remoteHeadRef)")
                        }
                        if kind != 0o100000 {
                            throw GitError.refEdit(
                                "refusing to replace non-regular \(remoteHeadRef)")
                        }
                        let data = try Data(contentsOf: URL(fileURLWithPath: finalPath))
                        prior = .content(data)
                    } else {
                        prior = .missing
                    }
                    let content = Array("ref: \(target.localRef)\n".utf8)
                    let pruneRoot = repository.commonDir
                        .appendingPathComponent("refs/remotes").path
                    files.append(
                        try StagedAtomicFile(
                            rootPath: repository.commonDir.path,
                            relPath: remoteHeadRef,
                            tempDirectoryPath: repository.commonDir.path,
                            bytes: content,
                            label: remoteHeadRef,
                            priorState: prior,
                            pruneEmptyParentRoot: pruneRoot))
                    let oldOid = repository.resolveRef(remoteHeadRef) ?? GitHash.zeroOid()
                    remoteHeadReflog = (
                        remoteHeadRef,
                        oldOid,
                        target.oid,
                        "fetch \(remoteName): updating HEAD"
                    )
                }
            }
        }
    } catch {
        for file in files { file.abort() }
        throw error
    }
    return PreparedFetchSideEffects(
        repository: repository,
        files: files,
        remoteHeadReflog: remoteHeadReflog.map {
            (ref: $0.0, old: $0.1, new: $0.2, message: $0.3)
        })
}
