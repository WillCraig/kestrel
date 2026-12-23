// Shared fetch side effects for all transports: FETCH_HEAD, remote-HEAD
// symbolic tracking ref, and transactional ref reflogs.
//
// Failure policy:
// - FETCH_HEAD and refs/remotes/<remote>/HEAD are staged to sibling temp
//   files (with symlink/non-regular refusal) before the ref transaction
//   runs. Any cancel, validation or ref-transaction failure aborts the temp
//   files, so failed/cancelled fetches never replace FETCH_HEAD or remote
//   HEAD and leave no temp files behind.
// - Ref reflog entries are appended by applyRefUpdatesTransactionally only
//   after every ref rename/delete committed, so rolled-back CAS/late-rename
//   failures leave no reflog entries.
// - After the ref transaction commits, the staged FETCH_HEAD and remote-HEAD
//   files are atomically renamed into place. A rename failure at that point
//   is reported as an error; already-committed refs/reflogs are not rolled
//   back (preflight staging makes this a same-directory rename-only edge).
// - Scope: FETCH_HEAD is a transient pseudo-ref and, like Git/gix, has no
//   reflog file; updated refs (including deletions, recorded as old -> zero)
//   and HEAD (pull fast-forward) get reflog entries. Local transport pushes
//   append remote reflogs; HTTP/SSH remote reflogs are owned by the server.
import Foundation
import Darwin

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

func displayRemoteURL(_ raw: String) -> String {
    var value = raw
    while value.count > 1, value.hasSuffix("/") {
        value.removeLast()
    }
    if value.hasSuffix(".git") {
        value.removeLast(4)
    }
    return value
}

fileprivate final class StagedAtomicFile {
    let label: String
    let finalPath: String
    let parentPath: String
    private var tempPath: String = ""
    private(set) var committed = false

    init(rootPath: String, relPath: String, bytes: [UInt8], label: String) throws {
        self.label = label
        self.finalPath = (rootPath as NSString).appendingPathComponent(relPath)
        self.parentPath = (finalPath as NSString).deletingLastPathComponent

        do {
            try refuseSymlinkedParentPath(workDir: rootPath, rel: relPath)
        } catch {
            throw GitError.refEdit(
                "refusing to write \(label) through non-normal/symlinked path: \(error)")
        }
        if let st = lstatPath(finalPath) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 {
                throw GitError.refEdit("refusing to write symlinked \(label)")
            }
            if kind != 0o100000 {
                throw GitError.refEdit("refusing to replace non-regular \(label)")
            }
        }
        do {
            try createDirectoryAll(parentPath)
            try refuseSymlinkedParentPath(workDir: rootPath, rel: relPath)
        } catch let error as GitError {
            throw error
        } catch {
            throw GitError.refEdit("cannot prepare parent for \(label): \(error)")
        }

        var created: String?
        var fd: Int32 = -1
        for _ in 0..<4096 {
            let candidate = parentPath + "/" + Self.tempName(for: finalPath)
            let opened = Darwin.open(
                candidate, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o666))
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
        return ".kestrel-git-fetch-tmp-\(getpid())-\(value)-\(base)"
    }

    func commit() throws {
        guard !committed else { return }
        if lstatIsSymlink(finalPath) {
            abort()
            throw GitError.refEdit("refusing to replace symlinked \(label)")
        }
        if let st = lstatPath(finalPath), (st.mode & 0o170000) != 0o100000 {
            abort()
            throw GitError.refEdit("refusing to replace non-regular \(label)")
        }
        if Darwin.rename(tempPath, finalPath) != 0 {
            let message = errnoString()
            abort()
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
            _ = repository.appendReflog(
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
    refspecs: [FetchRefspec],
    remoteName: String
) -> RemoteTrackingHeadTarget? {
    let prefix = "refs/remotes/\(remoteName)/"
    func trackingRef(for remoteRef: String) -> String? {
        guard remoteRef.hasPrefix("refs/heads/") else { return nil }
        for spec in refspecs {
            if let mapped = mapFetchRefspec(spec, remoteRef: remoteRef),
               mapped.hasPrefix("refs/remotes/"),
               Repository.isValidRefFullName(mapped)
            {
                return mapped
            }
        }
        let branch = String(remoteRef.dropFirst("refs/heads/".count))
        let fallback = prefix + branch
        return Repository.isValidRefFullName(fallback) ? fallback : nil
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

    // Fallback: resolve the advertised HEAD OID to a unique advertised
    // branch; if several branches share the OID, prefer the local current
    // branch name, then deterministically the first sorted branch.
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
            currentMergeRef = configured.hasPrefix("refs/")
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
        guard refspecs.contains(where: {
            mapFetchRefspec($0, remoteRef: remoteRef) != nil
        }) else { continue }
        guard seen.insert(remoteRef).inserted else { continue }
        let merge = remoteRef.hasPrefix("refs/heads/")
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
    var files: [StagedAtomicFile] = []
    var remoteHeadReflog: (String, String, String, String)?
    do {
        let fetchHead = buildFetchHeadData(
            repository: repository,
            advertisement: context.advertisement,
            resolvedURL: context.resolvedURL,
            refspecs: context.refspecs)
        files.append(try StagedAtomicFile(
            rootPath: repository.gitDir.path,
            relPath: "FETCH_HEAD",
            bytes: [UInt8](fetchHead),
            label: "FETCH_HEAD"))

        if case .named(let remoteName) = context.remote {
            let remoteHeadRef = "refs/remotes/\(remoteName)/HEAD"
            if Repository.isValidRefFullName(remoteHeadRef),
               let target = resolveRemoteTrackingHeadTarget(
                   repository: repository,
                   advertisement: context.advertisement,
                   refspecs: context.refspecs,
                   remoteName: remoteName)
            {
                if repository.readSymbolicRefTarget(remoteHeadRef) != target.localRef {
                    let content = Array("ref: \(target.localRef)\n".utf8)
                    files.append(try StagedAtomicFile(
                        rootPath: repository.commonDir.path,
                        relPath: remoteHeadRef,
                        bytes: content,
                        label: remoteHeadRef))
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
