import Foundation
import os

/// Signposts for source-control hot paths (status scans, index
/// parse/write). View in Instruments under subsystem
/// `com.willcraig.kestrel.git`.
let gitSignposter = OSSignposter(
    subsystem: "com.willcraig.kestrel.git",
    category: "SourceControl"
)

struct TreeEntryInfo: Equatable {
    var hex: String
    var mode: UInt32
}

struct CommitInfo {
    var treeHex: String
    var parents: [String]
    var author: GitIdentity?
    var message: String
}

/// A local Git repository facade over on-disk objects, index, and
/// refs — the Swift platform-glue counterpart of kestrel-core's
/// `Repository` (the C ABI does not export kestrel-git yet, so this
/// mirrors its semantics directly: status axes, exact-rename
/// detection, hunk text transforms, commit construction, branch
/// checkout rules).
///
/// Threading: immutable configuration plus stateless reads/writes of
/// the object store and files; safe to call from a background task.
/// File mutation methods must not race each other — the panel model
/// serializes them.
final class GitRepository: @unchecked Sendable {
    let worktreeRoot: URL
    /// Per-worktree git dir (HEAD, index, MERGE_HEAD).
    let gitDir: URL
    /// Shared git dir (objects, packed-refs, refs/heads, config).
    /// Equals `gitDir` except in linked worktrees.
    let commonDir: URL
    let objectStore: GitObjectStore
    let remoteTransport: GitRemoteTransport

    private init(
        worktreeRoot: URL,
        gitDir: URL,
        commonDir: URL,
        remoteTransport: GitRemoteTransport = UnavailableRemoteTransport()
    ) {
        self.worktreeRoot = worktreeRoot
        self.gitDir = gitDir
        self.commonDir = commonDir
        self.objectStore = GitObjectStore(objectsDir: commonDir.appendingPathComponent("objects", isDirectory: true))
        self.remoteTransport = remoteTransport
    }

    /// Discovers the repository containing `start` (a file or
    /// directory), walking up to the filesystem root. Handles plain
    /// `.git` directories and `.git` files (submodules, linked
    /// worktrees) with `commondir` resolution.
    static func discover(
        from start: URL,
        remoteTransport: GitRemoteTransport = UnavailableRemoteTransport()
    ) throws -> GitRepository {
        var directory = start.standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            directory = directory.deletingLastPathComponent()
        }
        while true {
            let candidate = directory.appendingPathComponent(".git")
            var candidateIsDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &candidateIsDirectory) {
                if candidateIsDirectory.boolValue {
                    return GitRepository(
                        worktreeRoot: directory, gitDir: candidate, commonDir: candidate,
                        remoteTransport: remoteTransport)
                }
                let text = (try? String(contentsOf: candidate, encoding: .utf8)) ?? ""
                guard text.hasPrefix("gitdir:") else {
                    throw GitError.notARepository(start.path)
                }
                let rawPath = String(text.dropFirst("gitdir:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let linkedGitDir = resolvePath(rawPath, relativeTo: directory)
                var commonDir = linkedGitDir
                let commondirFile = linkedGitDir.appendingPathComponent("commondir")
                if let commonText = try? String(contentsOf: commondirFile, encoding: .utf8) {
                    commonDir = resolvePath(
                        commonText.trimmingCharacters(in: .whitespacesAndNewlines),
                        relativeTo: linkedGitDir)
                }
                return GitRepository(
                    worktreeRoot: directory, gitDir: linkedGitDir, commonDir: commonDir,
                    remoteTransport: remoteTransport)
            }
            if directory.path == "/" { break }
            directory = directory.deletingLastPathComponent()
        }
        throw GitError.notARepository(start.path)
    }

    private static func resolvePath(_ path: String, relativeTo base: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return base.appendingPathComponent(path).standardizedFileURL
    }

    // MARK: - HEAD, refs, config

    /// Short name of the checked-out branch, or nil when detached
    /// (an unborn branch still reports its name).
    var headBranchName: String? {
        guard let target = headSymbolicRef() else { return nil }
        if target.hasPrefix("refs/heads/") {
            return String(target.dropFirst("refs/heads/".count))
        }
        return target
    }

    private func headSymbolicRef() -> String? {
        guard let text = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ref:") {
            return String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    /// Full ref name `HEAD` points at, for `BranchInfo.isCurrent`.
    func headFullRefName() -> String? { headSymbolicRef() }

    var isMergeInProgress: Bool {
        FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("MERGE_HEAD").path)
    }

    func mergeHeadHex() -> String? {
        try? String(contentsOf: gitDir.appendingPathComponent("MERGE_HEAD"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves a full ref name to a hex object id, following loose
    /// symbolic refs, then `packed-refs`. Nil when unborn/missing.
    func resolveRef(_ fullName: String) -> String? {
        resolveRefInner(fullName, depth: 0)
    }

    private func resolveRefInner(_ fullName: String, depth: Int) -> String? {
        guard depth < 8 else { return nil }
        var seenDirs: Set<String> = []
        for dir in [gitDir, commonDir] where !seenDirs.contains(dir.path) {
            seenDirs.insert(dir.path)
            let url = dir.appendingPathComponent(fullName)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ref:") {
                let target = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                return resolveRefInner(target, depth: depth + 1)
            }
            if trimmed.count == 40 {
                return trimmed
            }
            // Malformed loose ref: fall through to packed-refs.
        }
        return packedRefs()[fullName]
    }

    /// Direct (non-symbolic) loose/packed target for a ref, or nil
    /// for symbolic refs — branch tips in listings.
    private func directRefTarget(_ fullName: String) -> String? {
        var seenDirs: Set<String> = []
        for dir in [gitDir, commonDir] where !seenDirs.contains(dir.path) {
            seenDirs.insert(dir.path)
            let url = dir.appendingPathComponent(fullName)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("ref:") { return nil }
                return trimmed.count == 40 ? trimmed : nil
            }
        }
        return packedRefs()[fullName]
    }

    func packedRefs() -> [String: String] {
        var result: [String: String] = [:]
        var seenDirs: Set<String> = []
        for dir in [commonDir, gitDir] where !seenDirs.contains(dir.path) {
            seenDirs.insert(dir.path)
            guard let text = try? String(contentsOf: dir.appendingPathComponent("packed-refs"), encoding: .utf8) else {
                continue
            }
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                if line.hasPrefix("#") || line.hasPrefix("^") { continue }
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2 {
                    result[String(parts[1])] = String(parts[0])
                }
            }
        }
        return result
    }

    /// All ref names under `prefix` from loose files and packed-refs.
    func allRefNames(prefix: String) -> [String] {
        var names = Set<String>()
        var seenDirs: Set<String> = []
        for dir in [gitDir, commonDir] where !seenDirs.contains(dir.path) {
            seenDirs.insert(dir.path)
            collectLooseRefs(in: dir.appendingPathComponent(prefix), prefix: prefix, into: &names)
        }
        for name in packedRefs().keys where name.hasPrefix(prefix) {
            names.insert(name)
        }
        return names.sorted()
    }

    private func collectLooseRefs(in directory: URL, prefix: String, into names: inout Set<String>) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        else { return }
        for url in entries {
            if url.pathExtension == "lock" { continue }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let fullName = prefix + "/" + url.lastPathComponent
            if isDirectory {
                collectLooseRefs(in: url, prefix: fullName, into: &names)
            } else {
                names.insert(fullName)
            }
        }
    }

    /// Parsed git config across `config` and `config.worktree`
    /// (worktree file wins). Keys are `section.subsection.key` with
    /// section/key lowercased and subsection case preserved.
    func config() -> [String: String] {
        var values: [String: String] = [:]
        for name in ["config", "config.worktree"] {
            let url = (name == "config" ? commonDir : gitDir).appendingPathComponent(name)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (key, value) in Self.parseConfig(text) {
                values[key] = value
            }
        }
        return values
    }

    static func parseConfig(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        var section: String?
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") {
                guard let close = line.firstIndex(of: "]") else { continue }
                let inside = String(line[line.index(after: line.firstIndex(of: "[")!)..<close])
                if let quote = inside.firstIndex(of: "\"") {
                    let name = String(inside[..<quote]).trimmingCharacters(in: .whitespaces).lowercased()
                    var subsection = ""
                    var escaped = false
                    for char in inside[inside.index(after: quote)...] {
                        if escaped {
                            subsection.append(char)
                            escaped = false
                        } else if char == "\\" {
                            escaped = true
                        } else if char == "\"" {
                            break
                        } else {
                            subsection.append(char)
                        }
                    }
                    section = "\(name).\(subsection)"
                } else {
                    section = inside.lowercased()
                }
                continue
            }
            guard let section else { continue }
            if let equals = line.firstIndex(of: "=") {
                let key = String(line[..<equals]).trimmingCharacters(in: .whitespaces).lowercased()
                var value = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                values["\(section).\(key)"] = value
            } else {
                values["\(section).\(line.lowercased())"] = "true"
            }
        }
        return values
    }

    func identity() -> GitIdentity? {
        let values = config()
        guard let name = values["user.name"], !name.isEmpty,
              let email = values["user.email"], !email.isEmpty else {
            return nil
        }
        return GitIdentity(name: name, email: email)
    }

    // MARK: - Objects: commits and trees

    func peelToCommitHex(_ hex: String) throws -> String {
        var current = hex
        for _ in 0..<8 {
            let object = try objectStore.readObject(current)
            switch object.type {
            case "commit":
                return current
            case "tag":
                guard let text = String(data: object.data, encoding: .utf8),
                      let line = text.split(separator: "\n").first(where: { $0.hasPrefix("object ") })
                else {
                    throw GitError.corruptObject("tag \(current) has no object line")
                }
                current = String(line.dropFirst(7))
            default:
                throw GitError.corruptObject("object \(current) is a \(object.type), not a commit")
            }
        }
        throw GitError.corruptObject("tag chain too deep at \(hex)")
    }

    func commitInfo(_ hex: String) throws -> CommitInfo {
        let object = try objectStore.readObject(try peelToCommitHex(hex))
        guard object.type == "commit",
              let text = String(data: object.data, encoding: .utf8) else {
            throw GitError.corruptObject("object \(hex) is not a readable commit")
        }
        var treeHex = ""
        var parents: [String] = []
        var author: GitIdentity?
        // The first blank line separates headers from the message
        // (continuation lines of gpgsig etc. start with a space and
        // never form a blank line).
        let headerText: String
        let message: String
        if let separator = text.range(of: "\n\n") {
            headerText = String(text[..<separator.lowerBound])
            message = String(text[separator.upperBound...])
        } else {
            headerText = text
            message = ""
        }
        for rawLine in headerText.components(separatedBy: "\n") {
            if rawLine.hasPrefix(" ") { continue } // folded continuation
            if rawLine.hasPrefix("tree ") {
                treeHex = String(rawLine.dropFirst(5))
            } else if rawLine.hasPrefix("parent ") {
                parents.append(String(rawLine.dropFirst(7)))
            } else if rawLine.hasPrefix("author ") {
                author = Self.parseIdentityLine(String(rawLine.dropFirst(7)))
            }
        }
        return CommitInfo(treeHex: treeHex, parents: parents, author: author, message: message)
    }

    private static func parseIdentityLine(_ value: String) -> GitIdentity? {
        // "Name <email> 1700000000 +0000"
        guard let open = value.firstIndex(of: "<"), let close = value.firstIndex(of: ">"),
              open < close else { return nil }
        let name = String(value[..<open]).trimmingCharacters(in: .whitespaces)
        let email = String(value[value.index(after: open)..<close])
        return GitIdentity(name: name, email: email)
    }

    /// HEAD commit hex (peeled), or nil for an unborn branch.
    func headCommitHex() throws -> String? {
        guard let resolved = resolveRef("HEAD") else {
            return nil
        }
        return try peelToCommitHex(resolved)
    }

    func headTreeHex() throws -> String? {
        guard let head = try headCommitHex() else { return nil }
        return try commitInfo(head).treeHex
    }

    func flattenTree(_ treeHex: String) throws -> [String: TreeEntryInfo] {
        var result: [String: TreeEntryInfo] = [:]
        try flattenTree(treeHex, prefix: "", into: &result)
        return result
    }

    private func flattenTree(_ treeHex: String, prefix: String, into result: inout [String: TreeEntryInfo]) throws {
        let object = try objectStore.readObject(treeHex)
        guard object.type == "tree" else {
            throw GitError.corruptObject("object \(treeHex) is a \(object.type), not a tree")
        }
        let bytes = [UInt8](object.data)
        var position = 0
        while position < bytes.count {
            var space = position
            while space < bytes.count && bytes[space] != 0x20 { space += 1 }
            guard space < bytes.count,
                  let modeText = String(bytes: bytes[position..<space], encoding: .ascii),
                  let mode = UInt32(modeText, radix: 8) else {
                throw GitError.corruptObject("malformed entry in tree \(treeHex)")
            }
            var nul = space
            while nul < bytes.count && bytes[nul] != 0 { nul += 1 }
            guard nul < bytes.count, nul + 21 <= bytes.count else {
                throw GitError.corruptObject("truncated entry in tree \(treeHex)")
            }
            let name = String(decoding: bytes[(space + 1)..<nul], as: UTF8.self)
            let oid = GitHash.hexString(Data(bytes[(nul + 1)..<(nul + 21)]))
            let path = prefix.isEmpty ? name : prefix + "/" + name
            if mode == 0o40000 {
                try flattenTree(oid, prefix: path, into: &result)
            } else {
                result[path] = TreeEntryInfo(hex: oid, mode: mode)
            }
            position = nul + 21
        }
    }

    func blobData(_ hex: String) throws -> Data {
        let object = try objectStore.readObject(hex)
        guard object.type == "blob" else {
            throw GitError.corruptObject("object \(hex) is a \(object.type), not a blob")
        }
        return object.data
    }

    // MARK: - Index

    var indexURL: URL { gitDir.appendingPathComponent("index") }

    func loadIndex() throws -> GitIndex {
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return GitIndex()
        }
        let signpostState = gitSignposter.beginInterval(
            "ParseIndex", id: gitSignposter.makeSignpostID())
        defer { gitSignposter.endInterval("ParseIndex", signpostState) }
        return try GitIndex.parse(Data(contentsOf: indexURL))
    }

    func saveIndex(_ index: GitIndex) throws {
        let signpostState = gitSignposter.beginInterval(
            "WriteIndex", id: gitSignposter.makeSignpostID())
        defer { gitSignposter.endInterval("WriteIndex", signpostState) }
        do {
            try index.serialized().write(to: indexURL, options: [.atomic])
        } catch {
            throw GitError.io("Couldn't write the Git index: \(error.localizedDescription)")
        }
    }

    // MARK: - Status

    /// Working-tree status mirroring kestrel-core: staged axis from
    /// HEAD↔index (exact-rename detection included), worktree axis
    /// from index↔files, untracked files listed individually.
    func status() throws -> GitStatusReport {
        let signpostState = gitSignposter.beginInterval(
            "Status", id: gitSignposter.makeSignpostID())
        defer { gitSignposter.endInterval("Status", signpostState) }

        let headMap: [String: TreeEntryInfo]
        if let treeHex = try headTreeHex() {
            headMap = try flattenTree(treeHex)
        } else {
            headMap = [:]
        }
        let index = try loadIndex()

        var stage0: [String: GitIndexEntry] = [:]
        var conflictedPaths: Set<String> = []
        for entry in index.entries {
            if entry.stage > 0 {
                conflictedPaths.insert(entry.path)
            } else {
                stage0[entry.path] = entry
            }
        }

        var entriesByPath: [String: FileStatusEntry] = [:]
        for path in conflictedPaths.sorted() {
            entriesByPath[path] = FileStatusEntry(
                path: path, indexStatus: .conflicted, worktreeStatus: .conflicted, renameFrom: nil)
        }

        // Staged axis, mirroring core's compute_staged.
        var deletedQueues: [String: [String]] = [:]
        var added: [(path: String, hex: String, mode: UInt32)] = []

        func queueKey(hex: String, mode: UInt32) -> String { "\(hex)|\(mode)" }

        for (path, entry) in stage0.sorted(by: { $0.key < $1.key }) where !conflictedPaths.contains(path) {
            guard let head = headMap[path] else {
                added.append((path, entry.oidHex, entry.mode))
                entriesByPath[path] = FileStatusEntry(
                    path: path, indexStatus: .added, worktreeStatus: .unmodified, renameFrom: nil)
                continue
            }
            if head.hex == entry.oidHex && head.mode == entry.mode {
                continue // unmodified
            }
            let statusKind: FileIndexStatus = kind(of: head.mode) != kind(of: entry.mode) ? .typeChanged : .modified
            entriesByPath[path] = FileStatusEntry(
                path: path, indexStatus: statusKind, worktreeStatus: .unmodified, renameFrom: nil)
        }
        for (path, head) in headMap.sorted(by: { $0.key < $1.key })
        where stage0[path] == nil && !conflictedPaths.contains(path) {
            deletedQueues[queueKey(hex: head.hex, mode: head.mode), default: []].append(path)
            entriesByPath[path] = FileStatusEntry(
                path: path, indexStatus: .deleted, worktreeStatus: .unmodified, renameFrom: nil)
        }
        // Exact renames only (documented core limitation).
        for item in added {
            let key = queueKey(hex: item.hex, mode: item.mode)
            if var queue = deletedQueues[key], !queue.isEmpty {
                let source = queue.removeFirst()
                deletedQueues[key] = queue
                entriesByPath.removeValue(forKey: source)
                entriesByPath[item.path]?.indexStatus = .renamed
                entriesByPath[item.path]?.renameFrom = source
            }
        }

        // Worktree axis for indexed paths. Paths clean on the staged
        // axis have no entry yet — create the placeholder first.
        for (path, entry) in stage0 where !conflictedPaths.contains(path) {
            if entriesByPath[path] == nil {
                entriesByPath[path] = FileStatusEntry(
                    path: path, indexStatus: .unmodified,
                    worktreeStatus: .unmodified, renameFrom: nil)
            }
            entriesByPath[path]?.worktreeStatus = try worktreeStatus(path: path, indexEntry: entry)
        }
        // Staged-deletion paths still present in the worktree are
        // untracked from the user's point of view.
        for path in headMap.keys where stage0[path] == nil && !conflictedPaths.contains(path) {
            let url = worktreeRoot.appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: url.path) {
                entriesByPath[path]?.worktreeStatus = .untracked
            }
        }

        // Untracked files (individually listed).
        let trackedPaths = Set(stage0.keys).union(conflictedPaths)
        let (untracked, truncated) = collectUntracked(indexedPaths: trackedPaths, alreadyListed: Set(entriesByPath.keys))
        for path in untracked {
            entriesByPath[path] = FileStatusEntry(
                path: path, indexStatus: .unmodified, worktreeStatus: .untracked, renameFrom: nil)
        }

        let entries = entriesByPath.values
            .filter { !($0.indexStatus == .unmodified && $0.worktreeStatus == .unmodified) }
            .sorted { $0.path < $1.path }
        return GitStatusReport(entries: entries, untrackedTruncated: truncated)
    }

    private func kind(of mode: UInt32) -> GitIndexEntry.Kind {
        if mode == 0o120000 { return .symlink }
        if mode == 0o160000 { return .gitlink }
        return .regular
    }

    private func worktreeStatus(path: String, indexEntry entry: GitIndexEntry) throws -> FileWorktreeStatus {
        let url = worktreeRoot.appendingPathComponent(path)

        if entry.intentToAdd || GitHash.isZeroID(entry.oidHex) {
            return FileManager.default.fileExists(atPath: url.path) ? .intentToAdd : .deleted
        }

        guard let stat = GitIndexEntry.stat(for: url) else {
            // Missing, or no longer a regular file/symlink.
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if exists && isDirectory.boolValue {
                return .typeChanged
            }
            return .deleted
        }

        let statKind = kind(of: stat.mode)
        if statKind != kind(of: entry.mode) {
            return .typeChanged
        }
        if entry.mode == 0o160000 {
            return .unmodified // gitlink: directory presence is all we model
        }

        // Stat fast-path: exact match means clean (same racily-clean
        // limitation as core's gix FastEq — see status.rs docs).
        if stat.mode == entry.mode, stat.size == entry.size,
           stat.mtimeSec == entry.mtimeSec, stat.mtimeNsec == entry.mtimeNsec,
           stat.ctimeSec == entry.ctimeSec, stat.ctimeNsec == entry.ctimeNsec,
           stat.ino == entry.ino, stat.dev == entry.dev {
            return .unmodified
        }

        guard let data = worktreeFileData(url: url, mode: stat.mode) else {
            return .deleted
        }
        if GitHash.blobID(for: data) != entry.oidHex {
            return .modified
        }
        // Same content: an exec-bit flip is still a modification.
        return stat.mode == entry.mode ? .unmodified : .modified
    }

    private func worktreeFileData(url: URL, mode: UInt32) -> Data? {
        if mode == 0o120000 {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else {
                return nil
            }
            return Data(target.utf8)
        }
        return try? Data(contentsOf: url)
    }

    private func worktreeFileData(path: String) -> Data? {
        let url = worktreeRoot.appendingPathComponent(path)
        guard let stat = GitIndexEntry.stat(for: url) else { return nil }
        return worktreeFileData(url: url, mode: stat.mode)
    }

    /// Untracked-file walk with per-directory `.gitignore` layers.
    /// `cap` bounds the result; `truncated` reports hitting it.
    private func collectUntracked(
        indexedPaths: Set<String>,
        alreadyListed: Set<String>,
        cap: Int = 5000
    ) -> (paths: [String], truncated: Bool) {
        let configValues = config()
        var rootLayers: [GitIgnoreStack.Layer] = []
        if let excludesPath = configValues["core.excludesfile"] {
            let expanded = (excludesPath as NSString).expandingTildeInPath
            let url = expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded)
                : worktreeRoot.appendingPathComponent(expanded)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                rootLayers.append(GitIgnoreStack.Layer(
                    base: "", patterns: GitIgnoreStack.patterns(from: text)))
            }
        }
        if let text = try? String(contentsOf: commonDir.appendingPathComponent("info/exclude"), encoding: .utf8) {
            rootLayers.append(GitIgnoreStack.Layer(
                base: "", patterns: GitIgnoreStack.patterns(from: text)))
        }
        let rootStack = GitIgnoreStack(layers: rootLayers)

        var results: [String] = []
        var truncated = false

        func walk(relativeDir: String, stack: GitIgnoreStack) {
            if truncated { return }
            let dirURL = relativeDir.isEmpty
                ? worktreeRoot
                : worktreeRoot.appendingPathComponent(relativeDir)
            let gitignoreText = try? String(
                contentsOf: dirURL.appendingPathComponent(".gitignore"), encoding: .utf8)
            let dirStack = stack.extended(base: relativeDir, gitignoreText: gitignoreText)
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: dirURL, includingPropertiesForKeys: nil, options: [])
            else { return }

            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if truncated { return }
                let name = child.lastPathComponent
                if name == ".git" { continue }
                let relPath = relativeDir.isEmpty ? name : relativeDir + "/" + name
                var isDirectory = false
                if let attributes = try? FileManager.default.attributesOfItem(atPath: child.path),
                   let type = attributes[.type] as? FileAttributeType {
                    isDirectory = type == .typeDirectory
                }

                if isDirectory {
                    // A nested repository shows as one untracked entry.
                    let nestedGit = child.appendingPathComponent(".git")
                    if FileManager.default.fileExists(atPath: nestedGit.path) {
                        if !indexedPaths.contains(relPath), !alreadyListed.contains(relPath),
                           !dirStack.isIgnored(path: relPath, isDirectory: true) {
                            results.append(relPath)
                            if results.count >= cap { truncated = true }
                        }
                        continue
                    }
                    if dirStack.isIgnored(path: relPath, isDirectory: true) && !dirStack.hasNegations {
                        continue
                    }
                    walk(relativeDir: relPath, stack: dirStack)
                } else {
                    if indexedPaths.contains(relPath) || alreadyListed.contains(relPath) { continue }
                    if dirStack.isIgnored(path: relPath, isDirectory: false) { continue }
                    results.append(relPath)
                    if results.count >= cap { truncated = true }
                }
            }
        }

        walk(relativeDir: "", stack: rootStack)
        return (results, truncated)
    }

    // MARK: - Staging

    /// Stage one path: hash worktree bytes into the object store and
    /// point the index entry at the new blob. A missing file stages
    /// its deletion.
    func stageFile(path: String) throws {
        var index = try loadIndex()
        guard !index.isConflicted(path: path) else {
            throw GitError.io("“\(path)” has merge conflicts. Resolve them in the editor, then stage the result.")
        }
        let url = worktreeRoot.appendingPathComponent(path)
        if let stat = GitIndexEntry.stat(for: url),
           let data = worktreeFileData(url: url, mode: stat.mode) {
            let hex = try writeBlob(data)
            index.upsert(GitIndexEntry.stagedEntry(for: url, path: path, oidHex: hex))
        } else {
            index.removeAll(forPath: path)
        }
        try saveIndex(index)
    }

    /// Unstage one path: restore its index entry from HEAD (or drop
    /// it when HEAD has no such path).
    func unstageFile(path: String) throws {
        var index = try loadIndex()
        if index.isConflicted(path: path) {
            throw GitError.io("“\(path)” has merge conflicts. Resolve them in the editor first.")
        }
        let headMap = try headTreeMap()
        if let head = headMap[path] {
            index.upsert(headIndexEntry(path: path, head: head))
        } else {
            index.removeAll(forPath: path)
        }
        try saveIndex(index)
    }

    func stageFiles(paths: [String]) throws {
        for path in paths { try stageFile(path: path) }
    }

    func unstageFiles(paths: [String]) throws {
        for path in paths { try unstageFile(path: path) }
    }

    /// Stage selected hunks (index→worktree diff) into the index.
    func stageHunks(path: String, hunks: [GitHunk]) throws {
        var index = try loadIndex()
        guard !index.isConflicted(path: path) else {
            throw GitError.io("“\(path)” has merge conflicts. Resolve them in the editor first.")
        }
        let indexText = try stagedText(path: path, index: index)
        guard let worktreeText = worktreeText(path: path) else {
            throw GitError.io("“\(path)” is no longer in the working tree.")
        }
        let newText = try LineDiffer.stageHunkText(
            indexText: indexText, worktreeText: worktreeText, hunks: hunks)
        let hex = try writeBlob(Data(newText.utf8))
        // Zeroed stat (mirroring core hunk staging): the blob is a
        // partial version, so the worktree file's stat must never
        // satisfy the fast-path for it.
        var entry = GitIndexEntry(oidHex: hex, path: path)
        if let existing = index.entry(forPath: path) {
            entry.mode = existing.mode
        }
        index.upsert(entry)
        try saveIndex(index)
    }

    /// Unstage selected hunks (HEAD→index diff) back to HEAD content.
    func unstageHunks(path: String, hunks: [GitHunk]) throws {
        var index = try loadIndex()
        guard !index.isConflicted(path: path) else {
            throw GitError.io("“\(path)” has merge conflicts. Resolve them in the editor first.")
        }
        let headMap = try headTreeMap()
        let headText = try text(forHeadPath: path, headMap: headMap)
        let indexText = try stagedText(path: path, index: index)
        let newText = try LineDiffer.unstageHunkText(
            headText: headText, indexText: indexText, hunks: hunks)
        if headMap[path] != nil {
            let hex = try writeBlob(Data(newText.utf8))
            // Zeroed stat for the same reason as stageHunks.
            let entry = GitIndexEntry(oidHex: hex, path: path, mode: headMap[path]!.mode)
            index.upsert(entry)
        } else if newText.isEmpty {
            index.removeAll(forPath: path)
        } else {
            let hex = try writeBlob(Data(newText.utf8))
            var entry = GitIndexEntry(oidHex: hex, path: path)
            entry.mode = index.entry(forPath: path)?.mode ?? 0o100644
            index.upsert(entry)
        }
        try saveIndex(index)
    }

    /// Restores a tracked file's worktree content from the index
    /// (discards all unstaged changes to it, recreating a deleted file).
    func restoreFile(path: String) throws {
        let index = try loadIndex()
        guard !index.isConflicted(path: path) else {
            throw GitError.io("“\(path)” has merge conflicts. Resolve them in the editor first.")
        }
        guard let entry = index.entry(forPath: path) else {
            throw GitError.io("“\(path)” is not tracked, so there is nothing to restore.")
        }
        let url = worktreeRoot.appendingPathComponent(path)
        let data = try blobData(entry.oidHex)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if entry.mode == 0o120000 {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            let target = String(data: data, encoding: .utf8) ?? ""
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        } else {
            try data.write(to: url, options: [.atomic])
            if entry.mode == 0o100755 {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
    }

    /// Discard selected hunks (index→worktree diff) from the worktree file.
    func discardHunks(path: String, hunks: [GitHunk]) throws {
        let index = try loadIndex()
        guard !index.isConflicted(path: path) else {
            throw GitError.io("“\(path)” has merge conflicts. Resolve them in the editor first.")
        }
        let indexText = try stagedText(path: path, index: index)
        guard let worktreeText = worktreeText(path: path) else {
            throw GitError.io("“\(path)” is no longer in the working tree.")
        }
        let newText = try LineDiffer.discardHunkText(
            indexText: indexText, worktreeText: worktreeText, hunks: hunks)
        let url = worktreeRoot.appendingPathComponent(path)
        try writeTextFile(newText, to: url)
    }

    // MARK: - Text helpers for diffs and hunk ops

    func headTreeMap() throws -> [String: TreeEntryInfo] {
        if let treeHex = try headTreeHex() {
            return try flattenTree(treeHex)
        }
        return [:]
    }

    private func text(forHeadPath path: String, headMap: [String: TreeEntryInfo]) throws -> String {
        guard let head = headMap[path] else { return "" }
        let data = try blobData(head.hex)
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitError.io("“\(path)” contains binary content.")
        }
        return text
    }

    private func stagedText(path: String, index: GitIndex) throws -> String {
        guard let entry = index.entry(forPath: path) else { return "" }
        if GitHash.isZeroID(entry.oidHex) { return "" }
        let data = try blobData(entry.oidHex)
        guard let text = String(data: data, encoding: .utf8) else {
            throw GitError.io("“\(path)” contains binary content.")
        }
        return text
    }

    private func worktreeText(path: String) -> String? {
        guard let data = worktreeFileData(path: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Full diffs for one status entry: staged (HEAD→index) and
    /// unstaged (index→worktree), with binary detection.
    func diffs(for entry: FileStatusEntry) throws -> (staged: [DiffHunk], unstaged: [DiffHunk], binary: Bool) {
        let headMap = try headTreeMap()
        let index = try loadIndex()
        let headPath = entry.renameFrom ?? entry.path

        var headData = Data()
        if let head = headMap[headPath] {
            headData = (try? blobData(head.hex)) ?? Data()
        }
        let indexData: Data
        if let staged = index.entry(forPath: entry.path), !GitHash.isZeroID(staged.oidHex) {
            indexData = (try? blobData(staged.oidHex)) ?? Data()
        } else {
            indexData = Data()
        }
        let worktreeData = worktreeFileData(path: entry.path) ?? Data()

        let binary = [headData, indexData, worktreeData].contains { !$0.isEmpty && gitIsBinaryContent($0) }
        guard !binary,
              let headText = String(data: headData, encoding: .utf8),
              let indexText = String(data: indexData, encoding: .utf8),
              let worktreeText = String(data: worktreeData, encoding: .utf8)
        else {
            return ([], [], true)
        }
        return (
            LineDiffer.displayHunks(old: headText, new: indexText),
            LineDiffer.displayHunks(old: indexText, new: worktreeText),
            false
        )
    }

    @discardableResult
    private func writeBlob(_ data: Data) throws -> String {
        let hex = GitHash.blobID(for: data)
        if !objectStore.hasObject(hex) {
            _ = try objectStore.writeObject(type: "blob", data: data)
        }
        return hex
    }

    private func headIndexEntry(path: String, head: TreeEntryInfo) -> GitIndexEntry {
        let url = worktreeRoot.appendingPathComponent(path)
        // Reuse the file's stat when its content already matches HEAD,
        // so the next status scan can take the fast-path.
        if let data = worktreeFileData(path: path), GitHash.blobID(for: data) == head.hex {
            var entry = GitIndexEntry.stagedEntry(for: url, path: path, oidHex: head.hex)
            entry.mode = head.mode
            return entry
        }
        return GitIndexEntry(oidHex: head.hex, path: path, mode: head.mode)
    }

    private func writeTextFile(_ text: String, to url: URL) throws {
        let data = Data(text.utf8)
        do {
            try data.write(to: url, options: [.atomic])
        } catch {
            throw GitError.io("Couldn't write “\(url.lastPathComponent)”: \(error.localizedDescription)")
        }
    }

    // MARK: - Commit

    /// Commit the index. `message: nil` with `amend: true` rewords
    /// nothing (keeps the previous message). Returns the new commit hex.
    @discardableResult
    func commit(message: String?, amend: Bool, allowEmpty: Bool = false) throws -> String {
        let index = try loadIndex()
        guard !index.entries.contains(where: { $0.stage > 0 }) else {
            throw GitError.io("Resolve merge conflicts before committing.")
        }
        guard let identity = identity() else {
            throw GitError.identityMissing
        }

        var parents: [String] = []
        var previousMessage = ""
        var headHex: String?
        if let head = try headCommitHex() {
            headHex = head
            let info = try commitInfo(head)
            previousMessage = info.message
            parents = amend ? info.parents : [head]
        }

        let finalMessage: String
        if let message {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw GitError.emptyCommitMessage }
            finalMessage = trimmed.hasSuffix("\n") ? trimmed : trimmed + "\n"
        } else if amend {
            guard !previousMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw GitError.emptyCommitMessage
            }
            finalMessage = previousMessage.hasSuffix("\n") ? previousMessage : previousMessage + "\n"
        } else {
            throw GitError.emptyCommitMessage
        }

        if let mergeHead = mergeHeadHex(), !parents.contains(mergeHead) {
            parents.append(mergeHead)
        }

        let treeHex = try buildTree(from: index)
        if !amend, !allowEmpty, let headHex,
           (try commitInfo(headHex).treeHex) == treeHex {
            throw GitError.nothingToCommit
        }

        let now = Date()
        let timestamp = Self.gitTimestamp(now)
        var body = "tree \(treeHex)\n"
        for parent in parents {
            body += "parent \(parent)\n"
        }
        body += "author \(identity.name) <\(identity.email)> \(timestamp)\n"
        body += "committer \(identity.name) <\(identity.email)> \(timestamp)\n"
        body += "\n"
        body += finalMessage

        let newHex = try objectStore.writeObject(type: "commit", data: Data(body.utf8))
        try updateHeadRef(to: newHex, reflogMessage: amend ? "commit (amend): \(firstLine(finalMessage))" : "commit: \(firstLine(finalMessage))")

        if isMergeInProgress {
            try? FileManager.default.removeItem(at: gitDir.appendingPathComponent("MERGE_HEAD"))
        }
        return newHex
    }

    private func firstLine(_ message: String) -> String {
        String(message.split(separator: "\n", omittingEmptySubsequences: true).first ?? "")
    }

    static func gitTimestamp(_ date: Date) -> String {
        let offset = TimeZone.current.secondsFromGMT(for: date)
        let sign = offset >= 0 ? "+" : "-"
        let magnitude = abs(offset)
        let hours = magnitude / 3600
        let minutes = (magnitude % 3600) / 60
        return "\(Int(date.timeIntervalSince1970)) \(sign)\(String(format: "%02d%02d", hours, minutes))"
    }

    /// Builds (and writes) the tree objects for the current index.
    private func buildTree(from index: GitIndex) throws -> String {
        struct Node {
            var files: [(name: String, hex: String, mode: UInt32)] = []
            var dirs: [String: Node] = [:]
        }
        var root = Node()
        for entry in index.entries where entry.stage == 0 {
            let parts = entry.path.split(separator: "/").map(String.init)
            guard parts.count >= 1 else { continue }
            func insert(into node: inout Node, remaining: ArraySlice<String>) {
                guard let first = remaining.first else { return }
                if remaining.count == 1 {
                    node.files.append((first, entry.oidHex, entry.mode))
                } else {
                    var child = node.dirs[first] ?? Node()
                    insert(into: &child, remaining: remaining.dropFirst())
                    node.dirs[first] = child
                }
            }
            insert(into: &root, remaining: parts[...])
        }

        func writeTree(_ node: Node) throws -> String {
            var entries: [(sortKey: String, mode: UInt32, name: String, hex: String)] = []
            for file in node.files {
                entries.append((file.name, file.mode, file.name, file.hex))
            }
            for (name, child) in node.dirs {
                let hex = try writeTree(child)
                entries.append((name + "/", 0o40000, name, hex))
            }
            entries.sort { $0.sortKey < $1.sortKey }
            var data = Data()
            for entry in entries {
                data.append(Data("\(String(entry.mode, radix: 8)) \(entry.name)\0".utf8))
                data.append(GitHash.hexToData(entry.hex) ?? Data(count: 20))
            }
            return try objectStore.writeObject(type: "tree", data: data)
        }
        return try writeTree(root)
    }

    /// Moves HEAD (via its symref target, or detached) to `hex`,
    /// writing the loose ref that shadows any packed entry.
    private func updateHeadRef(to hex: String, reflogMessage: String) throws {
        let identity = self.identity()
        let timestamp = Self.gitTimestamp(Date())
        if let symbolic = headSymbolicRef() {
            let oldValue = resolveRef(symbolic) ?? String(repeating: "0", count: 40)
            try writeRefFile(symbolic, hex: hex)
            appendReflog(ref: symbolic, old: oldValue, new: hex, identity: identity, timestamp: timestamp, message: reflogMessage)
            appendReflog(ref: "HEAD", old: oldValue, new: hex, identity: identity, timestamp: timestamp, message: reflogMessage)
        } else {
            let oldValue = ((try? headCommitHex()) ?? nil) ?? String(repeating: "0", count: 40)
            try Data("\(hex)\n".utf8).write(to: gitDir.appendingPathComponent("HEAD"), options: [.atomic])
            appendReflog(ref: "HEAD", old: oldValue, new: hex, identity: identity, timestamp: timestamp, message: reflogMessage)
        }
    }

    private func writeRefFile(_ fullName: String, hex: String) throws {
        let url = commonDir.appendingPathComponent(fullName)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("\(hex)\n".utf8).write(to: url, options: [.atomic])
        } catch {
            throw GitError.io("Couldn't update \(fullName): \(error.localizedDescription)")
        }
    }

    private func appendReflog(ref: String, old: String, new: String, identity: GitIdentity?, timestamp: String, message: String) {
        guard let identity else { return }
        let baseDir = ref == "HEAD" ? gitDir : commonDir
        let logURL = baseDir.appendingPathComponent("logs").appendingPathComponent(ref)
        guard FileManager.default.fileExists(atPath: logURL.path) else { return }
        let line = "\(old) \(new) \(identity.name) <\(identity.email)> \(timestamp)\t\(message)\n"
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    // MARK: - Branches

    func branches() throws -> [BranchInfo] {
        let values = config()
        let currentFull = headSymbolicRef()
        var locals: [BranchInfo] = []
        for fullName in allRefNames(prefix: "refs/heads") {
            let short = String(fullName.dropFirst("refs/heads/".count))
            let tip = directRefTarget(fullName)
            var upstream: String?
            var upstreamRemote: String?
            var aheadBehind: AheadBehind?
            if let remote = values["branch.\(short).remote"],
               let merge = values["branch.\(short).merge"] {
                upstreamRemote = remote
                let upstreamFull: String
                if remote == "." {
                    upstreamFull = merge
                } else {
                    let branchPart = merge.hasPrefix("refs/heads/")
                        ? String(merge.dropFirst("refs/heads/".count))
                        : merge
                    upstreamFull = "refs/remotes/\(remote)/\(branchPart)"
                }
                upstream = upstreamFull.hasPrefix("refs/remotes/")
                    ? String(upstreamFull.dropFirst("refs/remotes/".count))
                    : upstreamFull
                if let tip, let upstreamTip = resolveRef(upstreamFull), tip != upstreamTip {
                    aheadBehind = self.aheadBehind(local: tip, upstream: upstreamTip)
                } else if tip != nil, resolveRef(upstreamFull) != nil {
                    aheadBehind = AheadBehind(ahead: 0, behind: 0)
                }
            }
            locals.append(BranchInfo(
                name: short, fullName: fullName, isRemote: false, tipOID: tip,
                isCurrent: currentFull == fullName, upstream: upstream,
                upstreamRemote: upstreamRemote, aheadBehind: aheadBehind))
        }
        locals.sort { $0.name < $1.name }

        var remotes: [BranchInfo] = []
        for fullName in allRefNames(prefix: "refs/remotes") {
            let short = String(fullName.dropFirst("refs/remotes/".count))
            remotes.append(BranchInfo(
                name: short, fullName: fullName, isRemote: true,
                tipOID: directRefTarget(fullName), isCurrent: false,
                upstream: nil, upstreamRemote: nil, aheadBehind: nil))
        }
        remotes.sort { $0.name < $1.name }
        return locals + remotes
    }

    func currentBranch() throws -> BranchInfo? {
        let all = try branches()
        return all.first(where: \.isCurrent)
    }

    func aheadBehind(local: String, upstream: String) -> AheadBehind? {
        guard let localSet = ancestorSet(from: local, cap: 10_000),
              let upstreamSet = ancestorSet(from: upstream, cap: 10_000) else {
            return nil
        }
        return AheadBehind(
            ahead: localSet.subtracting(upstreamSet).count,
            behind: upstreamSet.subtracting(localSet).count)
    }

    private func ancestorSet(from hex: String, cap: Int) -> Set<String>? {
        var visited: Set<String> = []
        var queue = [hex]
        var index = 0
        while index < queue.count {
            let current = queue[index]
            index += 1
            if visited.contains(current) { continue }
            visited.insert(current)
            if visited.count > cap { return nil }
            guard let info = try? commitInfo(current) else { continue }
            queue.append(contentsOf: info.parents)
        }
        return visited
    }

    static func isValidBranchName(_ name: String) -> Bool {
        guard !name.isEmpty, name != "@", !name.hasPrefix("/"), !name.hasSuffix("/"),
              !name.hasSuffix("."), !name.contains(".."), !name.contains("@{") else {
            return false
        }
        for scalar in name.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return false }
            if " ~^:?*[\\".unicodeScalars.contains(scalar) { return false }
        }
        for component in name.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component.hasPrefix(".") || component.hasSuffix(".lock") {
                return false
            }
        }
        return true
    }

    func createBranch(name: String) throws -> BranchInfo {
        guard Self.isValidBranchName(name) else {
            throw GitError.invalidRefName(name)
        }
        let fullName = "refs/heads/\(name)"
        guard resolveRef(fullName) == nil, directRefTarget(fullName) == nil else {
            throw GitError.io("Branch “\(name)” already exists.")
        }
        guard let head = try headCommitHex() else {
            throw GitError.io("HEAD does not point at a commit yet (unborn branch).")
        }
        try writeRefFile(fullName, hex: head)
        return BranchInfo(
            name: name, fullName: fullName, isRemote: false, tipOID: head,
            isCurrent: false, upstream: nil, upstreamRemote: nil, aheadBehind: nil)
    }

    func deleteBranch(name: String, force: Bool) throws {
        guard Self.isValidBranchName(name) else {
            throw GitError.invalidRefName(name)
        }
        let fullName = "refs/heads/\(name)"
        guard headSymbolicRef() != fullName else {
            throw GitError.io("Branch “\(name)” is checked out; switch branches before deleting it.")
        }
        guard let tip = resolveRef(fullName) else {
            throw GitError.branchNotFound(name)
        }
        if !force {
            var merged = false
            if let head = (try? headCommitHex()) ?? nil,
               let ancestors = ancestorSet(from: head, cap: 10_000),
               let tipCommit = try? peelToCommitHex(tip) {
                merged = ancestors.contains(tipCommit)
            }
            guard merged else {
                throw GitError.io("Branch “\(name)” is not fully merged into HEAD (use Force Delete).")
            }
        }
        var removedLoose = false
        for dir in [commonDir, gitDir] {
            let url = dir.appendingPathComponent(fullName)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
                removedLoose = true
                pruneEmptyParents(from: url.deletingLastPathComponent(), stopAt: dir.appendingPathComponent("refs/heads"))
            }
        }
        // Rewrite packed-refs without the entry when needed.
        if packedRefs()[fullName] != nil {
            try rewritePackedRefsRemoving(fullName)
        }
        _ = removedLoose
    }

    private func rewritePackedRefsRemoving(_ fullName: String) throws {
        let packed = packedRefs()
        var lines = ["# pack-refs with: peeled fully-peeled sorted "]
        for (name, hex) in packed.sorted(by: { $0.key < $1.key }) where name != fullName {
            lines.append("\(hex) \(name)")
            if let target = try? peelToCommitHex(hex), target != hex, let object = try? objectStore.readObject(hex), object.type == "tag" {
                lines.append("^\(target)")
            }
        }
        let url = commonDir.appendingPathComponent("packed-refs")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: [.atomic])
    }

    private func pruneEmptyParents(from directory: URL, stopAt: URL) {
        var current = directory
        while current.path.hasPrefix(stopAt.path), current.path != stopAt.path {
            if (try? FileManager.default.removeItem(at: current)) == nil { break }
            current = current.deletingLastPathComponent()
        }
    }

    /// Switches to a local branch. Refuses when uncommitted changes
    /// overlap paths that differ between HEAD and the target (same
    /// guarantee as `git checkout`); dirty files on unaffected paths
    /// carry over untouched.
    func checkoutBranch(name: String) throws {
        guard Self.isValidBranchName(name) else {
            throw GitError.invalidRefName(name)
        }
        let fullName = "refs/heads/\(name)"
        guard let tip = resolveRef(fullName) else {
            throw GitError.branchNotFound(name)
        }
        if headSymbolicRef() == fullName { return }
        let targetCommit = try peelToCommitHex(tip)
        let targetTree = try commitInfo(targetCommit).treeHex
        let targetMap = try flattenTree(targetTree)
        let headMap = try headTreeMap()

        var affected: Set<String> = []
        for (path, entry) in targetMap where headMap[path] != entry {
            affected.insert(path)
        }
        for path in headMap.keys where targetMap[path] == nil {
            affected.insert(path)
        }

        if !affected.isEmpty {
            let report = try status()
            var conflicts: [String] = []
            for entry in report.entries where entry.hasUncommittedChanges {
                let touched = affected.contains(entry.path)
                    || (entry.renameFrom.map { affected.contains($0) } ?? false)
                guard touched else { continue }
                // An untracked file identical to the target version is adopted.
                if entry.worktreeStatus == .untracked, entry.indexStatus == .unmodified,
                   let target = targetMap[entry.path],
                   let data = worktreeFileData(path: entry.path),
                   GitHash.blobID(for: data) == target.hex {
                    continue
                }
                conflicts.append(entry.path)
            }
            if !conflicts.isEmpty {
                throw GitError.checkoutConflict(conflicts.sorted())
            }

            var index = try loadIndex()
            for path in affected.sorted() {
                index.removeAll(forPath: path)
                let url = worktreeRoot.appendingPathComponent(path)
                if let target = targetMap[path] {
                    if target.mode == 0o160000 {
                        try FileManager.default.createDirectory(
                            at: url, withIntermediateDirectories: true)
                    } else {
                        let data = try blobData(target.hex)
                        try FileManager.default.createDirectory(
                            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if target.mode == 0o120000 {
                            if FileManager.default.fileExists(atPath: url.path) {
                                try FileManager.default.removeItem(at: url)
                            }
                            let targetPath = String(data: data, encoding: .utf8) ?? ""
                            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: targetPath)
                        } else {
                            try data.write(to: url, options: [.atomic])
                            if target.mode == 0o100755 {
                                try? FileManager.default.setAttributes(
                                    [.posixPermissions: 0o755], ofItemAtPath: url.path)
                            }
                        }
                    }
                    var entry = GitIndexEntry.stagedEntry(for: url, path: path, oidHex: target.hex)
                    entry.mode = target.mode
                    index.upsert(entry)
                } else {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try? FileManager.default.removeItem(at: url)
                    }
                    pruneEmptyParents(
                        from: url.deletingLastPathComponent(), stopAt: worktreeRoot)
                }
            }
            try saveIndex(index)
        }

        try Data("ref: \(fullName)\n".utf8)
            .write(to: gitDir.appendingPathComponent("HEAD"), options: [.atomic])
    }

    // MARK: - Remote sync (seam for core #192)

    func fetch(progress: @escaping (String) -> Void) async throws -> String {
        try await remoteTransport.fetch(repository: self, progress: progress)
    }

    func pull(progress: @escaping (String) -> Void) async throws -> String {
        try await remoteTransport.pull(repository: self, progress: progress)
    }

    func push(progress: @escaping (String) -> Void) async throws -> String {
        try await remoteTransport.push(repository: self, progress: progress)
    }
}
