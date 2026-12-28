import Darwin
// Repository access: opening/discovering, refs, config, trees, blob
// reads, index read/write, ahead/behind and the remote transport seam.
// Ported from core/crates/git/src/repo.rs (and shared helpers used by
// the other modules).
import Foundation
import KestrelSupport

public final class Repository: @unchecked Sendable {
    public let gitDir: URL
    public let commonDir: URL
    public let workDirURL: URL?
    public let isBare: Bool
    public let objectStore: GitObjectStore
    public let remoteTransport: GitRemoteTransport

    public var path: String { gitDir.path }
    public var workDir: String? { workDirURL?.path }
    public var worktreeRoot: URL { workDirURL ?? gitDir }

    private init(
        gitDir: URL,
        commonDir: URL,
        workDir: URL?,
        isBare: Bool,
        remoteTransport: GitRemoteTransport
    ) {
        self.gitDir = gitDir
        self.commonDir = commonDir
        self.workDirURL = workDir
        self.isBare = isBare
        self.objectStore = GitObjectStore(
            objectsDir: commonDir.appendingPathComponent("objects", isDirectory: true))
        self.remoteTransport = remoteTransport
    }

    // MARK: - Opening / discovery

    public static func open(_ path: String) throws -> Repository {
        try open(path, remoteTransport: UnavailableRemoteTransport())
    }

    public static func open(_ path: String, remoteTransport: GitRemoteTransport) throws
        -> Repository
    {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if let resolved = try resolveAt(url) {
            return Repository(
                gitDir: resolved.gitDir,
                commonDir: resolved.commonDir,
                workDir: resolved.workDir,
                isBare: resolved.isBare,
                remoteTransport: remoteTransport)
        }
        throw GitError.open("\(path) is not a git repository")
    }

    public static func discover(_ path: String) throws -> Repository {
        try discover(path, remoteTransport: UnavailableRemoteTransport())
    }

    public static func discover(_ path: String, remoteTransport: GitRemoteTransport) throws
        -> Repository
    {
        var directory = URL(fileURLWithPath: path).standardizedFileURL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir),
            !isDir.boolValue
        {
            directory = directory.deletingLastPathComponent()
        }
        while true {
            if let resolved = try resolveAt(directory) {
                return Repository(
                    gitDir: resolved.gitDir,
                    commonDir: resolved.commonDir,
                    workDir: resolved.workDir,
                    isBare: resolved.isBare,
                    remoteTransport: remoteTransport)
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        throw GitError.discover("could not discover a repository from \(path)")
    }

    private struct ResolvedLocation {
        var gitDir: URL
        var commonDir: URL
        var workDir: URL?
        var isBare: Bool
    }

    private static func resolveAt(_ directory: URL) throws -> ResolvedLocation? {
        let candidate = directory.appendingPathComponent(".git")
        var info = stat()
        if lstat(candidate.path, &info) == 0 {
            let kind = UInt32(info.st_mode) & 0o170000
            if kind == 0o040000 {
                let gitDir = candidate
                let commonDir = resolveCommonDir(gitDir)
                return ResolvedLocation(
                    gitDir: gitDir, commonDir: commonDir,
                    workDir: directory, isBare: false)
            }
            if kind == 0o100000 {
                guard let text = try? String(contentsOf: candidate, encoding: .utf8),
                    text.hasPrefix("gitdir:")
                else {
                    throw GitError.open("\(candidate.path) is not a valid gitdir file")
                }
                let raw = String(text.dropFirst("gitdir:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let linked = resolveRelative(raw, base: directory)
                let common = resolveCommonDir(linked)
                return ResolvedLocation(
                    gitDir: linked, commonDir: common,
                    workDir: directory, isBare: false)
            }
        }
        // Maybe `directory` itself is a git directory (bare repo or `.git`).
        let headPath = directory.appendingPathComponent("HEAD").path
        let objectsPath = directory.appendingPathComponent("objects").path
        if FileManager.default.fileExists(atPath: headPath),
            FileManager.default.fileExists(atPath: objectsPath),
            lstatIsDirectory(objectsPath)
        {
            let commonDir = resolveCommonDir(directory)
            let configValues = configAt(commonDir: commonDir, gitDir: directory)
            let configBare = configValues["core.bare"] == "true"
            if configBare {
                return ResolvedLocation(
                    gitDir: directory, commonDir: commonDir,
                    workDir: nil, isBare: true)
            }
            if directory.lastPathComponent == ".git" {
                return ResolvedLocation(
                    gitDir: directory, commonDir: commonDir,
                    workDir: directory.deletingLastPathComponent(), isBare: false)
            }
            // A non-bare git dir opened directly still exposes the
            // directory as its worktree in gix; keep a usable workdir.
            return ResolvedLocation(
                gitDir: directory, commonDir: commonDir,
                workDir: directory, isBare: false)
        }
        return nil
    }

    private static func resolveRelative(_ raw: String, base: URL) -> URL {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        return base.appendingPathComponent(raw).standardizedFileURL
    }

    private static func resolveCommonDir(_ gitDir: URL) -> URL {
        let commondirFile = gitDir.appendingPathComponent("commondir")
        if let text = try? String(contentsOf: commondirFile, encoding: .utf8) {
            let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                return resolveRelative(raw, base: gitDir)
            }
        }
        return gitDir
    }

    // MARK: - Config

    public func configValues() -> [String: String] {
        Self.configAt(commonDir: commonDir, gitDir: gitDir)
    }

    public func config() -> [String: String] { configValues() }

    private static func configAt(commonDir: URL, gitDir: URL) -> [String: String] {
        var values: [String: String] = [:]
        let configURL = commonDir.appendingPathComponent("config")
        if let text = try? String(contentsOf: configURL, encoding: .utf8) {
            for (key, value) in parseConfig(text) { values[key] = value }
        }
        let worktreeURL = gitDir.appendingPathComponent("config.worktree")
        if let text = try? String(contentsOf: worktreeURL, encoding: .utf8) {
            for (key, value) in parseConfig(text) { values[key] = value }
        }
        if let inclusive = values["include.path"] {
            let expanded = (inclusive as NSString).expandingTildeInPath
            let url =
                expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded)
                : configURL.deletingLastPathComponent().appendingPathComponent(expanded)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                for (key, value) in parseConfig(text) { values[key] = value }
            }
        }
        return values
    }

    public static func parseConfig(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        var section: String?
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            if trimmed.hasPrefix("[") {
                guard let close = trimmed.firstIndex(of: "]") else { continue }
                let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                if let quote = inside.firstIndex(of: "\"") {
                    let name = String(inside[..<quote])
                        .trimmingCharacters(in: .whitespaces).lowercased()
                    var subsection = ""
                    var escaped = false
                    var idx = inside.index(after: quote)
                    while idx < inside.endIndex {
                        let ch = inside[idx]
                        if escaped {
                            switch ch {
                            case "n": subsection += "\n"
                            case "t": subsection += "\t"
                            case "b": subsection += "\u{08}"
                            default: subsection.append(ch)
                            }
                            escaped = false
                        } else if ch == "\\" {
                            escaped = true
                        } else if ch == "\"" {
                            break
                        } else {
                            subsection.append(ch)
                        }
                        idx = inside.index(after: idx)
                    }
                    section = "\(name).\(subsection)"
                } else {
                    section = inside.lowercased()
                }
                continue
            }
            guard let section else { continue }
            let keyRaw: String
            let valueRaw: String?
            if let equal = trimmed.firstIndex(of: "=") {
                keyRaw = String(trimmed[..<equal]).trimmingCharacters(in: .whitespaces)
                valueRaw = String(trimmed[trimmed.index(after: equal)...])
            } else {
                keyRaw = trimmed
                valueRaw = nil
            }
            guard !keyRaw.isEmpty else { continue }
            let key = "\(section).\(keyRaw.lowercased())"
            if let valueRaw {
                values[key] = parseConfigValue(valueRaw)
            } else {
                values[key] = "true"
            }
        }
        return values
    }

    private static func parseConfigValue(_ raw: String) -> String {
        var out = ""
        var inQuotes = false
        var pendingSpace = ""
        var index = raw.startIndex
        while index < raw.endIndex {
            let ch = raw[index]
            if ch == "\\" {
                let next = raw.index(after: index)
                if next < raw.endIndex {
                    let esc = raw[next]
                    if !inQuotes && (esc == "\n") {
                        index = raw.index(after: next)
                        continue
                    }
                    if !out.isEmpty || inQuotes {
                        out += pendingSpace
                        pendingSpace = ""
                    }
                    switch esc {
                    case "n": out += "\n"
                    case "t": out += "\t"
                    case "b": out += "\u{08}"
                    case "\"": out += "\""
                    case "\\": out += "\\"
                    default: out.append(esc)
                    }
                    index = raw.index(after: next)
                    continue
                }
            }
            if ch == "\"" {
                if !out.isEmpty || inQuotes {
                    out += pendingSpace
                }
                pendingSpace = ""
                inQuotes.toggle()
                index = raw.index(after: index)
                continue
            }
            if !inQuotes && (ch == " " || ch == "\t") {
                pendingSpace.append(ch)
                index = raw.index(after: index)
                continue
            }
            if !inQuotes && (ch == "#" || ch == ";") {
                if out.isEmpty || pendingSpace.isEmpty {
                    break
                }
                break
            }
            if !pendingSpace.isEmpty && (!out.isEmpty || inQuotes) {
                out += pendingSpace
            }
            pendingSpace = ""
            out.append(ch)
            index = raw.index(after: index)
        }
        return out
    }

    func expandTilde(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    public func identity() -> Identity? {
        let values = configValues()
        guard let name = values["user.name"], !name.isEmpty,
            let email = values["user.email"], !email.isEmpty
        else { return nil }
        return Identity(name: name, email: email)
    }

    // MARK: - HEAD and refs

    /// Full ref name HEAD points at (`refs/heads/main`), or nil detached.
    func headSymbolicRefName() -> String? {
        let headURL = gitDir.appendingPathComponent("HEAD")
        guard lstatIsRegularFile(headURL.path),
            let text = try? String(contentsOf: headURL, encoding: .utf8)
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ref:") {
            return String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    public var branchName: String? {
        guard let target = headSymbolicRefName() else { return nil }
        if target.hasPrefix("refs/heads/") {
            return String(target.dropFirst("refs/heads/".count))
        }
        return target
    }

    public var headOid: String? {
        guard let raw = resolveRef("HEAD") else { return nil }
        return (try? peelToCommit(raw)) ?? raw
    }

    func headCommitOid() throws -> String? {
        if headSymbolicRefName() != nil {
            guard let raw = resolveRef("HEAD") else { return nil }
            return try peelToCommit(raw)
        }
        guard let raw = resolveRef("HEAD") else { return nil }
        return try peelToCommit(raw)
    }

    func headTreeOidIfBorn() throws -> String? {
        guard let head = try headCommitOid() else { return nil }
        return try commitInfo(head).treeOid
    }

    /// Resolves a full ref name to a hex object id, following symbolic
    /// refs, then `packed-refs`. Nil when unborn/missing.
    public func resolveRef(_ fullName: String) -> String? {
        resolveRefInner(fullName, depth: 0)
    }

    private func resolveRefInner(_ fullName: String, depth: Int) -> String? {
        guard depth < 8 else { return nil }
        var seen: Set<String> = []
        for dir in [gitDir, commonDir] where !seen.contains(dir.path) {
            seen.insert(dir.path)
            let url = dir.appendingPathComponent(fullName)
            guard lstatIsRegularFile(url.path),
                let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ref:") {
                let target = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                if let resolved = resolveRefInner(target, depth: depth + 1) { return resolved }
                return nil
            }
            if trimmed.count == 40, GitHash.isHexOid(trimmed) {
                return trimmed.lowercased()
            }
            return nil
        }
        return packedRefs()[fullName]
    }

    /// Direct (non-symbolic) target for a ref, or nil for symbolic refs.
    func directRefTarget(_ fullName: String) -> String? {
        var seen: Set<String> = []
        for dir in [gitDir, commonDir] where !seen.contains(dir.path) {
            seen.insert(dir.path)
            let url = dir.appendingPathComponent(fullName)
            if lstatIsRegularFile(url.path),
                let text = try? String(contentsOf: url, encoding: .utf8)
            {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("ref:") { return nil }
                return trimmed.count == 40 && GitHash.isHexOid(trimmed) ? trimmed.lowercased() : nil
            }
        }
        return packedRefs()[fullName]
    }

    public func packedRefs() -> [String: String] {
        var result: [String: String] = [:]
        var seen: Set<String> = []
        for dir in [commonDir, gitDir] where !seen.contains(dir.path) {
            seen.insert(dir.path)
            let url = dir.appendingPathComponent("packed-refs")
            guard lstatIsRegularFile(url.path),
                let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                if line.hasPrefix("#") || line.hasPrefix("^") { continue }
                let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count == 2 {
                    result[String(parts[1])] = String(parts[0]).lowercased()
                }
            }
        }
        return result
    }

    public func allRefNames(prefix: String) -> [String] {
        var names = Set<String>()
        var seen: Set<String> = []
        for dir in [gitDir, commonDir] where !seen.contains(dir.path) {
            seen.insert(dir.path)
            collectLooseRefs(
                directory: dir.appendingPathComponent(prefix, isDirectory: true),
                prefix: prefix, into: &names)
        }
        for name in packedRefs().keys where name.hasPrefix(prefix + "/") {
            names.insert(name)
        }
        return names.sorted { lexicographicallyPrecedesBytes(Array($0.utf8), Array($1.utf8)) }
    }

    private func collectLooseRefs(directory: URL, prefix: String, into names: inout Set<String>) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else {
            return
        }
        for name in entries {
            if Self.isTransientRefEntryName(name) { continue }
            let fullPath = directory.appendingPathComponent(name)
            let fullName = prefix + "/" + name
            if lstatIsDirectory(fullPath.path) {
                collectLooseRefs(directory: fullPath, prefix: fullName, into: &names)
            } else if lstatIsRegularFile(fullPath.path) {
                names.insert(fullName)
            }
        }
    }

    // MARK: - Objects / trees / commits

    func peelToCommit(_ oid: String) throws -> String {
        var current = oid
        // Up to 16 tag objects may wrap the target commit.
        for _ in 0..<17 {
            let object: GitObject
            do {
                object = try objectStore.readObject(current)
            } catch {
                throw GitError.object("\(error)")
            }
            if object.type == "commit" { return current }
            if object.type == "tag" {
                current = try parseTagTargetOid(tagOid: current, data: object.data)
                continue
            }
            throw GitError.object("object \(current) is a \(object.type), not a commit")
        }
        throw GitError.object("tag chain too deep at \(oid)")
    }

    func peelToTree(_ oid: String) throws -> String {
        var current = oid
        // Up to 16 tag objects may wrap the target object.
        for _ in 0..<17 {
            let object: GitObject
            do {
                object = try objectStore.readObject(current)
            } catch {
                throw GitError.object("\(error)")
            }
            if object.type == "tree" { return current }
            if object.type == "commit" {
                return try decodeCommit(oid: current, data: object.data).treeOid
            }
            if object.type == "tag" {
                current = try parseTagTargetOid(tagOid: current, data: object.data)
                continue
            }
            throw GitError.object("object \(current) is a \(object.type), not a tree")
        }
        throw GitError.object("peel chain too deep at \(oid)")
    }

    func readBlobData(_ oid: String) throws -> Data {
        do {
            return try objectStore.readBlob(oid)
        } catch {
            throw GitError.object("\(error)")
        }
    }

    func writeBlob(_ bytes: [UInt8]) throws -> String {
        do {
            return try objectStore.writeBlob(bytes)
        } catch {
            throw GitError.object("writing blob: \(error)")
        }
    }

    func treeEntryMap(_ treeOid: String) throws -> [String: (oid: String, mode: UInt32)] {
        let byteMap = try treeEntryMapBytes(treeOid)
        var result: [String: (oid: String, mode: UInt32)] = [:]
        for (key, value) in byteMap {
            result[String(decoding: key, as: UTF8.self)] = value
        }
        return result
    }

    /// Byte-keyed flattened tree entries excluding gitlinks (mode 160000),
    /// matching `branch.rs::tree_entries` (submodules are never treated as
    /// plain files by checkout).
    func treeEntryMapBytes(
        _ treeOid: String
    ) throws -> [[UInt8]: (oid: String, mode: UInt32)] {
        var result: [[UInt8]: (oid: String, mode: UInt32)] = [:]
        try flattenTreeEntriesBytes(treeOid, prefixBytes: [], into: &result)
        return result
    }

    private func flattenTreeEntriesBytes(
        _ treeOid: String,
        prefixBytes: [UInt8],
        into result: inout [[UInt8]: (oid: String, mode: UInt32)]
    ) throws {
        let entries: [GitTreeEntry]
        do {
            entries = try objectStore.readTree(treeOid)
        } catch {
            throw GitError.object("tree \(treeOid): \(error)")
        }
        for entry in entries {
            var pathBytes = prefixBytes
            if !pathBytes.isEmpty { pathBytes.append(UInt8(ascii: "/")) }
            pathBytes.append(contentsOf: entry.nameBytes)
            let kind = entry.mode & 0o170000
            if kind == 0o040000 {
                try flattenTreeEntriesBytes(entry.oidHex, prefixBytes: pathBytes, into: &result)
            } else if kind == 0o160000 {
                // gitlink: skipped in tree_entry_map / tree_entries.
                continue
            } else {
                result[pathBytes] = (entry.oidHex, entry.mode)
            }
        }
    }

    func headEntry(_ rel: String) throws -> (oid: String, mode: UInt32)? {
        try headEntryBytes(Array(rel.utf8))
    }

    func headEntryBytes(_ relBytes: [UInt8]) throws -> (oid: String, mode: UInt32)? {
        guard let treeOid = try headTreeOidIfBorn() else { return nil }
        var currentTree = treeOid
        let parts = splitPathComponentsBytes(relBytes)
        guard !parts.isEmpty else { return nil }
        for (index, partBytes) in parts.enumerated() {
            let entries: [GitTreeEntry]
            do {
                entries = try objectStore.readTree(currentTree)
            } catch {
                throw GitError.object("tree \(currentTree): \(error)")
            }
            guard let entry = entries.first(where: { $0.nameBytes == partBytes }) else {
                return nil
            }
            if index == parts.count - 1 {
                return (entry.oidHex, entry.mode)
            }
            if (entry.mode & 0o170000) != 0o040000 { return nil }
            currentTree = entry.oidHex
        }
        return nil
    }

    // MARK: - Index persistence

    func loadIndexState() throws -> GitIndex {
        let indexURL = gitDir.appendingPathComponent("index")
        guard let st = lstatPath(indexURL.path) else {
            return GitIndex()
        }
        guard isModeType(st.mode, modeRegular) else {
            throw GitError.index("refusing to read symlinked or non-regular index")
        }
        do {
            let data = try Data(contentsOf: indexURL)
            return try GitIndex.parse(data)
        } catch let error as GitError {
            throw error
        } catch {
            throw GitError.index("\(error)")
        }
    }

    func writeIndexState(_ index: GitIndex) throws {
        let bytes = [UInt8](index.serialized())
        let indexPath = gitDir.appendingPathComponent("index").path
        if let st = lstatPath(indexPath) {
            guard isModeType(st.mode, modeRegular) else {
                throw GitError.indexWrite("refusing to replace symlinked or non-regular index")
            }
        }
        let lockPath = indexPath + ".lock"
        let fd: Int32
        switch openExclusiveLock(path: lockPath) {
        case .success(let opened):
            fd = opened
        case .failure(.exists):
            throw GitError.indexWrite(
                "cannot lock index: index.lock is held by another live or unknown owner")
        case .failure(.failed(let code)):
            throw GitError.indexWrite("cannot lock index: \(errnoString(code))")
        }
        do {
            try writeAll(fd: fd, bytes: bytes, path: lockPath)
            if fsync(fd) != 0 {
                throw IOFailure("fsync \(lockPath): \(errnoString())")
            }
            close(fd)
            if rename(lockPath, indexPath) != 0 {
                throw IOFailure("rename \(lockPath): \(errnoString())")
            }
            clearLockOwnerPid(indexPath)
        } catch {
            _ = Darwin.unlink(lockPath)
            throw GitError.indexWrite("\(error)")
        }
        let dirFD = Darwin.open(gitDir.path, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            close(dirFD)
        }
    }

    // MARK: - Refs writing

    func writeRefFile(_ fullName: String, hex: String) throws {
        guard Self.isValidRefFullName(fullName) else {
            throw GitError.invalidRefName("refusing to write invalid ref \"\(fullName)\"")
        }
        let rootBytes = Array(commonDir.standardizedFileURL.path.utf8)
        let relBytes = Array(fullName.utf8)
        let refBytes = joinBytes(rootBytes, relBytes)
        do {
            try refuseSymlinkedParentPathBytes(workDir: rootBytes, rel: relBytes)
        } catch {
            throw GitError.invalidRefName(
                "refusing to write ref \(fullName) through non-normal/symlinked path: \(error)")
        }
        if lstatIsSymlinkBytes(refBytes) {
            throw GitError.invalidRefName("refusing to write symlinked ref \(fullName)")
        }
        if let st = lstatBytes(refBytes), !isModeType(st.mode, modeRegular) {
            throw GitError.invalidRefName("refusing to write non-regular ref \(fullName)")
        }
        do {
            let parent = parentPathBytes(refBytes)
            if !parent.isEmpty { try createDirectoryAllBytes(parent) }
            try refuseSymlinkedParentPathBytes(workDir: rootBytes, rel: relBytes)
            if lstatIsSymlinkBytes(refBytes) {
                throw GitError.invalidRefName("refusing to write symlinked ref \(fullName)")
            }
            try writeAtomicBytes(refBytes, bytes: Array("\(hex)\n".utf8))
        } catch let error as GitError {
            throw error
        } catch {
            throw GitError.io("Couldn't update \(fullName): \(error)")
        }
    }

    /// Atomically replaces `.git/HEAD`, refusing symlinked/non-regular HEAD.
    func writeHeadFile(_ bytes: [UInt8]) throws {
        let headBytes = Array(gitDir.appendingPathComponent("HEAD").path.utf8)
        if lstatIsSymlinkBytes(headBytes) {
            throw GitError.refEdit("refusing to write symlinked HEAD")
        }
        if let st = lstatBytes(headBytes), !isModeType(st.mode, modeRegular) {
            throw GitError.refEdit("refusing to replace non-regular HEAD")
        }
        do {
            try writeAtomicBytes(headBytes, bytes: bytes)
        } catch {
            throw GitError.refEdit("cannot write HEAD: \(error)")
        }
    }

    func updateHeadRef(to hex: String, reflogMessage: String) throws {
        if let symbolic = headSymbolicRefName() {
            let old = resolveRef(symbolic) ?? GitHash.zeroOid()
            try writeRefFile(symbolic, hex: hex)
            _ = try appendReflogChecked(
                ref: symbolic, old: old, new: hex, message: reflogMessage)
            _ = try appendReflogChecked(
                ref: "HEAD", old: old, new: hex, message: reflogMessage)
        } else {
            let old = resolveRef("HEAD") ?? GitHash.zeroOid()
            do {
                try writeHeadFile(Array("\(hex)\n".utf8))
            } catch {
                throw GitError.object("moving HEAD: \(error)")
            }
            _ = try appendReflogChecked(
                ref: "HEAD", old: old, new: hex, message: reflogMessage)
        }
    }

    /// Transient files that may appear in ref directories but are never refs:
    /// Git lock files and atomic staging temporaries.
    static func isTransientRefEntryName(_ name: String) -> Bool {
        name.hasSuffix(".lock")
            || name.hasPrefix(".kestrel-git-tmp-")
            || name.hasPrefix(".kestrel-git-fetch-tmp-")
    }

    /// Reflog file location for `ref` (HEAD lives in the per-worktree gitDir;
    /// refs live in the common git directory like Git).
    func reflogURL(for ref: String) -> URL {
        let base = ref == "HEAD" ? gitDir : commonDir
        return base.appendingPathComponent("logs").appendingPathComponent(ref)
    }

    /// Whether an update to `ref` should append a reflog entry. Mirrors
    /// Git's core.logAllRefUpdates rules with one compatibility extension:
    /// an already-existing reflog is always appended to (Git also keeps
    /// writing an existing log when logAllRefUpdates is false), and
    /// `always` enables logging for every ref including tags. Default is
    /// enabled for non-bare repositories and disabled for bare ones.
    func shouldWriteReflog(ref: String) -> Bool {
        if lstatExists(reflogURL(for: ref).path) { return true }
        let raw = configValues()["core.logallrefupdates"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let enabled: Bool
        var always = false
        switch raw {
        case "always":
            enabled = true
            always = true
        case "true", "yes", "on", "1":
            enabled = true
        case "false", "no", "off", "0":
            enabled = false
        default:
            enabled = !isBare
        }
        guard enabled else { return false }
        if always { return ref == "HEAD" || ref.hasPrefix("refs/") }
        return ref == "HEAD"
            || ref.hasPrefix("refs/heads/")
            || ref.hasPrefix("refs/remotes/")
            || ref.hasPrefix("refs/notes/")
    }

    /// Reflog identity/message fields must be single-line; replace control
    /// characters/line breaks (and angle brackets in identity fields) so a
    /// crafted config value cannot inject extra reflog records.
    func sanitizedReflogField(
        _ raw: String,
        fallback: String,
        rejectAngles: Bool = false
    ) -> String {
        var out = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7f
                || (rejectAngles && (scalar == "<" || scalar == ">"))
            {
                out.append(" ")
            } else {
                out.append(scalar)
            }
        }
        let trimmed = String(out).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? fallback : trimmed
    }

    /// Appends one reflog entry, fsyncing the log file. Returns false when
    /// logging is disabled for this ref (no-op), throws on IO/symlink errors.
    @discardableResult
    func appendReflogChecked(
        ref: String,
        old: String,
        new: String,
        message: String
    ) throws -> Bool {
        guard shouldWriteReflog(ref: ref) else { return false }
        let base = ref == "HEAD" ? gitDir : commonDir
        let rel = "logs/\(ref)"
        let logURL = base.appendingPathComponent(rel)
        do {
            try refuseSymlinkedParentPath(workDir: base.path, rel: rel)
        } catch {
            throw GitError.refEdit(
                "refusing to append reflog \(ref) through non-normal/symlinked path: \(error)")
        }
        if let st = lstatPath(logURL.path) {
            let kind = st.mode & 0o170000
            if kind == 0o120000 || kind == 0o040000 {
                throw GitError.refEdit("refusing to append symlinked/non-regular reflog \(ref)")
            }
            if kind != 0o100000 {
                throw GitError.refEdit("refusing to append non-regular reflog \(ref)")
            }
        }
        do {
            try createDirectoryAll(logURL.deletingLastPathComponent().path)
            try refuseSymlinkedParentPath(workDir: base.path, rel: rel)
        } catch {
            throw GitError.io("cannot prepare reflog directory for \(ref): \(error)")
        }
        let values = configValues()
        let name = sanitizedReflogField(
            values["user.name"] ?? "Kestrel", fallback: "Kestrel", rejectAngles: true)
        let email = sanitizedReflogField(
            values["user.email"] ?? "kestrel@localhost",
            fallback: "kestrel@localhost",
            rejectAngles: true)
        let safeMessage = sanitizedReflogField(message, fallback: "update")
        let line = "\(old) \(new) \(name) <\(email)> \(nowGitTimestamp())\t\(safeMessage)\n"
        let flags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW
        let fd = Darwin.open(logURL.path, flags, mode_t(0o666))
        guard fd >= 0 else {
            throw GitError.io("cannot open reflog \(ref): \(errnoString())")
        }
        var closed = false
        do {
            try writeAll(fd: fd, bytes: Array(line.utf8), path: logURL.path)
            if fsync(fd) != 0 {
                throw IOFailure("fsync \(logURL.path): \(errnoString())")
            }
            close(fd)
            closed = true
        } catch {
            if !closed { close(fd) }
            throw GitError.io("cannot append reflog \(ref): \(error)")
        }
        return true
    }

    @discardableResult
    func appendReflog(ref: String, old: String, new: String, message: String) -> Bool {
        (try? appendReflogChecked(ref: ref, old: old, new: new, message: message)) ?? false
    }

    func appendReflogIfExists(ref: String, old: String, new: String, message: String) {
        _ = appendReflog(ref: ref, old: old, new: new, message: message)
    }

    /// Raw symbolic target (`refs/...`) of a symbolic ref file, without
    /// resolving it to an object id. Nil for missing/malformed/direct refs.
    func readSymbolicRefTarget(_ fullName: String) -> String? {
        var seen = Set<String>()
        for dir in [gitDir, commonDir] where seen.insert(dir.path).inserted {
            let url = dir.appendingPathComponent(fullName)
            guard lstatIsRegularFile(url.path),
                let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ref:") {
                return String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            return nil
        }
        return nil
    }

    // MARK: - Commit graph walks / ahead-behind

    func ancestorSet(_ tip: String, cancel: CancelToken? = nil) throws -> Set<String> {
        var visited: Set<String> = []
        var stack: [String] = [tip]
        while let current = stack.popLast() {
            try cancel?.check()
            if visited.contains(current) { continue }
            visited.insert(current)
            let details: CommitDetails
            do {
                details = try commitInfo(current)
            } catch {
                throw GitError.walk("\(error)")
            }
            for parent in details.parents where !visited.contains(parent) {
                stack.append(parent)
            }
        }
        return visited
    }

    func branchTrackingRefName(_ branchFullName: String) -> String? {
        let short =
            branchFullName.hasPrefix("refs/heads/")
            ? String(branchFullName.dropFirst("refs/heads/".count))
            : branchFullName
        let values = configValues()
        guard let remote = values["branch.\(short).remote"],
            let merge = values["branch.\(short).merge"]
        else { return nil }
        if remote == "." {
            return merge
        }
        let branchPart =
            merge.hasPrefix("refs/heads/")
            ? String(merge.dropFirst("refs/heads/".count))
            : merge
        return "refs/remotes/\(remote)/\(branchPart)"
    }

    func branchRemoteName(_ branchFullName: String) -> String? {
        let short =
            branchFullName.hasPrefix("refs/heads/")
            ? String(branchFullName.dropFirst("refs/heads/".count))
            : branchFullName
        return configValues()["branch.\(short).remote"]
    }

    func aheadBehindCounts(local: String, upstream: String, cancel: CancelToken? = nil) throws
        -> AheadBehind
    {
        let localSet = try ancestorSet(local, cancel: cancel)
        let upstreamSet = try ancestorSet(upstream, cancel: cancel)
        return AheadBehind(
            ahead: UInt64(localSet.subtracting(upstreamSet).count),
            behind: UInt64(upstreamSet.subtracting(localSet).count))
    }

    public func aheadBehind() throws -> AheadBehind? {
        try aheadBehind(cancellable: CancelToken())
    }

    public func aheadBehind(cancellable cancel: CancelToken) throws -> AheadBehind? {
        try cancel.check()
        guard let headName = headSymbolicRefName() else { return nil }
        guard let tracking = branchTrackingRefName(headName) else { return nil }
        guard let upstream = resolveRef(tracking) else { return nil }
        guard let head = try headCommitOid() else { return nil }
        if head == upstream { return AheadBehind(ahead: 0, behind: 0) }
        try cancel.check()
        let counts = try aheadBehindCounts(local: head, upstream: upstream, cancel: cancel)
        try cancel.check()
        return counts
    }

    // MARK: - Remote transport seam

    public func fetch(remote: RemoteRef, options: RemoteOptions) throws -> FetchOutcome {
        try options.cancel.check()
        options.emit("fetch")
        return try remoteTransport.fetch(repository: self, remote: remote, options: options)
    }

    public func pull(remote: RemoteRef, options: RemoteOptions) throws -> PullOutcome {
        try options.cancel.check()
        options.emit("pull: fetch")
        return try remoteTransport.pull(repository: self, remote: remote, options: options)
    }

    public func push(remote: RemoteRef, refspecs: [String], options: RemoteOptions) throws
        -> PushOutcome
    {
        try options.cancel.check()
        options.emit("push")
        return try remoteTransport.push(
            repository: self, remote: remote, refspecs: refspecs, options: options)
    }
}

/// Validates a tag object's header structure and returns its lowercased
/// target object id. Tag headers must be a non-empty `object <40-hex>`
/// first line, a `type <commit|tree|blob|tag>` line, a `tag <name>` line,
/// single-line optional headers (e.g. tagger), and a blank line before the
/// message body.
func parseTagTargetOid(tagOid: String, data: Data) throws -> String {
    let text = String(decoding: data, as: UTF8.self)
    guard let separator = text.range(of: "\n\n") else {
        throw GitError.object("tag \(tagOid) has malformed header: missing blank line")
    }
    let headerText = String(text[..<separator.lowerBound])
    guard !headerText.isEmpty else {
        throw GitError.object("tag \(tagOid) has an empty header")
    }
    let lines = headerText.components(separatedBy: "\n")
    guard let first = lines.first, first.hasPrefix("object ") else {
        throw GitError.object("tag \(tagOid) has no object header")
    }
    let target = String(first.dropFirst("object ".count))
    guard target.count == 40, GitHash.isHexOid(target), !GitHash.isZeroId(target) else {
        throw GitError.object(
            "tag \(tagOid) has an invalid object id \"\(target)\"")
    }
    var sawType = false
    var sawTag = false
    var sawTagger = false
    for line in lines.dropFirst() {
        if line.hasPrefix(" ") || line.hasPrefix("\t") {
            throw GitError.object("tag \(tagOid) has an unexpected continuation header")
        }
        guard let space = line.firstIndex(of: " "), space > line.startIndex else {
            throw GitError.object("tag \(tagOid) has a malformed header line")
        }
        let key = String(line[..<space])
        let value = String(line[line.index(after: space)...])
        guard isValidGitHeaderKey(key), !value.isEmpty,
            !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            throw GitError.object("tag \(tagOid) has a malformed header field \(key)")
        }
        switch key {
        case "object":
            throw GitError.object("tag \(tagOid) has duplicate object headers")
        case "type":
            guard !sawType else {
                throw GitError.object("tag \(tagOid) has duplicate type headers")
            }
            guard ["commit", "tree", "blob", "tag"].contains(value) else {
                throw GitError.object("tag \(tagOid) has invalid type \"\(value)\"")
            }
            sawType = true
        case "tag":
            guard !sawTag else {
                throw GitError.object("tag \(tagOid) has duplicate tag headers")
            }
            sawTag = true
        case "tagger":
            guard !sawTagger else {
                throw GitError.object("tag \(tagOid) has duplicate tagger headers")
            }
            guard parseGitSignature(value) != nil else {
                throw GitError.object("tag \(tagOid) has a malformed tagger identity")
            }
            sawTagger = true
        default:
            break
        }
    }
    guard sawType else {
        throw GitError.object("tag \(tagOid) is missing a type header")
    }
    guard sawTag else {
        throw GitError.object("tag \(tagOid) is missing a tag header")
    }
    return target.lowercased()
}
