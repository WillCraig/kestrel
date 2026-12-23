import Darwin
// Ported from core/crates/project/src/scan.rs (synchronous scan + ignore rules).
import Foundation

public let DEFAULT_IGNORED_DIRS: [String] = [
    ".git", "target", "node_modules", ".build", ".gradle", "build", "DerivedData", "__pycache__",
]

/// Whether any component of `path` is a default-ignored directory.
public func isDefaultIgnored(_ path: String) -> Bool {
    path.split(separator: "/").contains { DEFAULT_IGNORED_DIRS.contains(String($0)) }
}

public struct EntryId: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64
    public static let invalid = EntryId(rawValue: 0)
    public var get: UInt64 { rawValue }
    public var isValid: Bool { rawValue != 0 }
    public static func < (a: EntryId, b: EntryId) -> Bool { a.rawValue < b.rawValue }
    public var description: String { String(rawValue) }
}

public enum EntryKind: Int, Comparable, Sendable {
    case directory = 0
    case symlink = 1
    case file = 2
    case other = 3
    public static func < (a: EntryKind, b: EntryKind) -> Bool { a.rawValue < b.rawValue }
    public var isDir: Bool { self == .directory }
    public var isFile: Bool { self == .file }
    public var isSymlink: Bool { self == .symlink }
}

public struct FileEntry: Equatable, Sendable {
    public var id: EntryId
    public var path: String
    public var fileName: String
    public var kind: EntryKind
    public var isSymlink: Bool
    public var size: UInt64
    public var modified: Date?
    public var parent: EntryId?
    public var children: [EntryId]
    public var isDir: Bool { kind.isDir }
    public var isFile: Bool { kind.isFile }
    public var childCount: Int { children.count }
}

public struct ScanIssue: Equatable, Sendable {
    public var path: String
    public var message: String
    public init(path: String, message: String) {
        self.path = path
        self.message = message
    }
}

public enum ScanError: Error, Equatable {
    case rootNotFound(String)
    case rootNotDirectory(String)
    case invalidPath(String, String)
    case notADirectory(String)
    case parentNotInTree(String)
    case io(String, String)
}

public struct ScanOptions: Equatable, Sendable {
    public var threads: Int
    public var maxDepth: Int?
    public var followLinks: Bool
    public var includeHidden: Bool
    public var respectIgnore: Bool
    public var respectGitignore: Bool
    public var respectGlobalGitignore: Bool
    public var respectGitExclude: Bool
    public var respectParentIgnores: Bool
    public var requireGit: Bool
    public var useDefaultIgnores: Bool
    public var ignoredDirNames: [String]

    public init(
        threads: Int = 0, maxDepth: Int? = nil, followLinks: Bool = false,
        includeHidden: Bool = true, respectIgnore: Bool = true,
        respectGitignore: Bool = true, respectGlobalGitignore: Bool = true,
        respectGitExclude: Bool = true, respectParentIgnores: Bool = true,
        requireGit: Bool = false, useDefaultIgnores: Bool = true,
        ignoredDirNames: [String] = []
    ) {
        self.threads = threads
        self.maxDepth = maxDepth
        self.followLinks = followLinks
        self.includeHidden = includeHidden
        self.respectIgnore = respectIgnore
        self.respectGitignore = respectGitignore
        self.respectGlobalGitignore = respectGlobalGitignore
        self.respectGitExclude = respectGitExclude
        self.respectParentIgnores = respectParentIgnores
        self.requireGit = requireGit
        self.useDefaultIgnores = useDefaultIgnores
        self.ignoredDirNames = ignoredDirNames
    }
    public static let `default` = ScanOptions()
    func ignoredNameSet() -> Set<String> {
        var s = Set<String>()
        if useDefaultIgnores { s.formUnion(DEFAULT_IGNORED_DIRS) }
        s.formUnion(ignoredDirNames)
        return s
    }
}

public struct RescanReport: Equatable, Sendable {
    public var dirPath: String
    public var dirId: EntryId?
    public var added: Int
    public var removed: Int
    public var updated: Int
    public var unchanged: Int
    public var errors: [ScanIssue]
}

private struct IgnoreRule {
    let base: String
    let pattern: String
    let negated: Bool
    let dirOnly: Bool
    let anchored: Bool
    let hasSlash: Bool
    let regex: NSRegularExpression?
}

private func globToRegex(_ glob: String) -> String {
    var out = "^"
    let chars = Array(glob)
    var i = 0
    while i < chars.count {
        let c = chars[i]
        switch c {
        case "*":
            if i + 1 < chars.count && chars[i + 1] == "*" {
                out += ".*"
                i += 2
                if i < chars.count && chars[i] == "/" { i += 1 }
                continue
            }
            out += "[^/]*"
        case "?": out += "[^/]"
        case "[":
            var j = i + 1
            var cls = "["
            if j < chars.count && (chars[j] == "!" || chars[j] == "^") {
                cls += "^"
                j += 1
            }
            while j < chars.count && chars[j] != "]" {
                if chars[j] == "\\" && j + 1 < chars.count {
                    cls += "\\"
                    j += 1
                }
                cls.append(chars[j])
                j += 1
            }
            cls += "]"
            out += cls
            i = j
        case "\\":
            if i + 1 < chars.count {
                out += NSRegularExpression.escapedPattern(for: String(chars[i + 1]))
                i += 1
            }
        default:
            out += NSRegularExpression.escapedPattern(for: String(c))
        }
        i += 1
    }
    out += "$"
    return out
}

private func parseIgnoreFile(_ url: URL, base: String, issues: inout [ScanIssue]) -> [IgnoreRule] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    let fileName = url.lastPathComponent
    let displayPath = base.isEmpty ? fileName : base + "/" + fileName
    var rules: [IgnoreRule] = []
    var lineNumber = 0
    for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
        lineNumber += 1
        var line = String(rawLine)
        if line.hasSuffix("\r") { line.removeLast() }
        if line.isEmpty || line.hasPrefix("#") { continue }
        // Strip trailing unescaped spaces.
        while line.hasSuffix(" ") && !line.hasSuffix("\\ ") { line.removeLast() }
        if line.isEmpty { continue }
        var negated = false
        if line.hasPrefix("!") {
            negated = true
            line.removeFirst()
        }
        if line.hasPrefix("\\#") || line.hasPrefix("\\!") { line.removeFirst() }
        var dirOnly = false
        if line.hasSuffix("/") {
            dirOnly = true
            line.removeLast()
        }
        var anchored = false
        if line.hasPrefix("/") {
            anchored = true
            line.removeFirst()
        }
        let hasSlash = line.contains("/")
        var regex: NSRegularExpression? = nil
        if hasSlash || anchored {
            do {
                regex = try NSRegularExpression(pattern: globToRegex(line))
            } catch {
                issues.append(
                    ScanIssue(
                        path: displayPath,
                        message: "line \(lineNumber): malformed ignore pattern: \(line)"))
                continue
            }
        }
        // Reject unbalanced character classes on basename patterns too.
        if !(hasSlash || anchored), line.contains("["), !line.contains("]") {
            issues.append(
                ScanIssue(
                    path: displayPath,
                    message: "line \(lineNumber): malformed ignore pattern: \(line)"))
            continue
        }
        rules.append(
            IgnoreRule(
                base: base, pattern: line, negated: negated, dirOnly: dirOnly,
                anchored: anchored, hasSlash: hasSlash, regex: regex))
    }
    return rules
}

private func ruleMatches(_ rule: IgnoreRule, relPath: String, isDir: Bool) -> Bool {
    if rule.dirOnly && !isDir { return false }
    let path = relPath
    if rule.hasSlash || rule.anchored {
        guard let regex = rule.regex else { return false }
        let candidate: String
        if rule.base.isEmpty {
            candidate = path
        } else {
            guard path.hasPrefix(rule.base + "/") else { return false }
            candidate = String(path.dropFirst(rule.base.count + 1))
        }
        let range = NSRange(location: 0, length: candidate.utf16.count)
        return regex.firstMatch(in: candidate, options: [], range: range) != nil
    }
    if !rule.base.isEmpty && !path.hasPrefix(rule.base + "/") { return false }
    // Basename match (unanchored pattern without slash).
    let name = (path as NSString).lastPathComponent
    return fnmatch(rule.pattern, name, 0) == 0
}

private func isIgnored(_ rules: [IgnoreRule], relPath: String, name: String, isDir: Bool) -> Bool {
    var ignored = false
    for rule in rules {
        if ruleMatches(rule, relPath: relPath, isDir: isDir) {
            ignored = !rule.negated
        }
    }
    return ignored
}

public struct FileTree: Equatable {
    public private(set) var rootPath: String
    public private(set) var rootId: EntryId
    private var entries: [FileEntry?] = []
    private var byPath: [String: EntryId] = [:]
    private var nextId: UInt64 = 1
    public private(set) var errors: [ScanIssue] = []

    public init(empty root: String) {
        rootPath = root
        let rootName = (root as NSString).lastPathComponent
        let entry = FileEntry(
            id: EntryId(rawValue: 1), path: "", fileName: rootName,
            kind: .directory, isSymlink: false, size: 0, modified: nil,
            parent: nil, children: [])
        entries = [entry]
        rootId = EntryId(rawValue: 1)
        byPath[""] = rootId
        nextId = 2
    }

    public static func scan(root: String, options: ScanOptions = .default) throws -> FileTree {
        var st = stat()
        guard lstat(root, &st) == 0 else {
            throw ScanError.rootNotFound(root)
        }
        var isDir = (st.st_mode & S_IFMT) == S_IFDIR
        let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
        if isSymlink {
            if stat(root, &st) == 0 {
                isDir = (st.st_mode & S_IFMT) == S_IFDIR
            }
        }
        if !isDir { throw ScanError.rootNotDirectory(root) }
        var tree = FileTree(empty: root)
        let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        var errs: [ScanIssue] = []
        let rawEntries = try collectWalk(root: root, rel: "", options: options, errors: &errs)
        _ = tree.replaceSubtree(
            relDir: "",
            rootRaw: RawEntry(
                path: "", kind: .directory, isSymlink: isSymlink,
                size: 0, modified: modified), raw: rawEntries,
            walkErrors: errs)
        return tree
    }

    public static func empty(_ root: String) -> FileTree { FileTree(empty: root) }

    public var rootPathValue: String { rootPath }
    public var rootEntry: FileEntry? { self.get(rootId) }
    public func get(_ id: EntryId) -> FileEntry? {
        guard id.rawValue >= 1, id.rawValue <= UInt64(entries.count) else { return nil }
        return entries[Int(id.rawValue - 1)]
    }
    public func entryByPath(_ path: String) -> FileEntry? {
        guard let id = idByPath(path) else { return nil }
        return get(id)
    }
    public func idByPath(_ path: String) -> EntryId? {
        guard let norm = normalizeLookup(path) else { return nil }
        return byPath[norm]
    }
    public func containsPath(_ path: String) -> Bool { idByPath(path) != nil }
    public func children(_ id: EntryId) -> [EntryId] { get(id)?.children ?? [] }
    public func parent(_ id: EntryId) -> EntryId? { get(id)?.parent }
    public func path(_ id: EntryId) -> String? { get(id)?.path }
    public var allEntries: [FileEntry] { entries.compactMap { $0 } }
    public var len: Int { byPath.count }
    public var fileCount: Int { allEntries.filter { $0.isFile }.count }
    public var directoryCount: Int { allEntries.filter { $0.isDir }.count }
    public func descendants(_ id: EntryId) -> [EntryId] {
        guard get(id) != nil else { return [] }
        var out: [EntryId] = []
        var stack: [EntryId] = Array(children(id).reversed())
        while let cur = stack.popLast() {
            out.append(cur)
            stack.append(contentsOf: children(cur).reversed())
        }
        return out
    }

    @discardableResult
    public mutating func rescan(options: ScanOptions = .default) throws -> RescanReport {
        try rescanDir("", options: options)
    }

    @discardableResult
    public mutating func rescanDir(_ relativeDir: String, options: ScanOptions = .default) throws
        -> RescanReport
    {
        let relDir: String
        do { relDir = try normalizeRelative(relativeDir) } catch let e as ScanError {
            throw e
        } catch { throw ScanError.invalidPath(relativeDir, "invalid") }
        let absolute = relDir.isEmpty ? rootPath : rootPath + "/" + relDir
        let existingId = byPath[relDir]
        if let id = existingId, let e = get(id), !e.isDir && !e.isSymlink {
            throw ScanError.notADirectory(relDir)
        }
        var st = stat()
        guard lstat(absolute, &st) == 0 else {
            if relDir.isEmpty { throw ScanError.rootNotFound(absolute) }
            if existingId != nil { return removeSubtree(relDir) }
            throw ScanError.rootNotFound(absolute)
        }
        let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
        var isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if isSymlink {
            if stat(absolute, &st) == 0 { isDir = (st.st_mode & S_IFMT) == S_IFDIR }
        }
        if !isDir { throw ScanError.notADirectory(relDir) }
        if !relDir.isEmpty && existingId == nil {
            let parent = parentPath(relDir)
            if byPath[parent] == nil { throw ScanError.parentNotInTree(parent) }
        }
        var errs: [ScanIssue] = []
        let raw = try collectWalk(root: absolute, rel: relDir, options: options, errors: &errs)
        let meta = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        return replaceSubtree(
            relDir: relDir,
            rootRaw: RawEntry(
                path: relDir, kind: .directory, isSymlink: isSymlink,
                size: 0, modified: meta),
            raw: raw, walkErrors: errs)
    }

    private mutating func ensureSlot(_ id: EntryId) {
        let idx = Int(id.rawValue - 1)
        if idx >= entries.count {
            entries.append(contentsOf: Array(repeating: nil, count: idx - entries.count + 1))
        }
    }
    private mutating func allocateId() -> EntryId {
        let id = EntryId(rawValue: nextId)
        nextId &+= 1
        return id
    }
    private mutating func sortChildren(_ id: EntryId) {
        guard let idx = Int(exactly: id.rawValue - 1), idx < entries.count, var e = entries[idx]
        else { return }
        e.children.sort { a, b in
            let ea = get(a)
            let eb = get(b)
            let ra = ea?.kind.rawValue ?? 99
            let rb = eb?.kind.rawValue ?? 99
            if ra != rb { return ra < rb }
            return (ea?.fileName ?? "") < (eb?.fileName ?? "")
        }
        entries[idx] = e
    }

    private mutating func snapshotAndRemove(relDir: String) -> (
        ids: [EntryId], oldMap: [String: EntryId], oldEntries: [String: FileEntry],
        parentId: EntryId?
    ) {
        guard let rootId = byPath[relDir] else { return ([], [:], [:], nil) }
        let parentId = get(rootId)?.parent
        var subtree = [rootId]
        var stack = children(rootId)
        while let id = stack.popLast() {
            subtree.append(id)
            stack.append(contentsOf: children(id))
        }
        var oldMap: [String: EntryId] = [:]
        var oldEntries: [String: FileEntry] = [:]
        for id in subtree {
            if let e = get(id) {
                oldMap[e.path] = id
                oldEntries[e.path] = e
            }
        }
        for id in subtree { entries[Int(id.rawValue - 1)] = nil }
        for p in oldMap.keys { byPath.removeValue(forKey: p) }
        if let pid = parentId, let idx = Int(exactly: pid.rawValue - 1), var p = entries[idx] {
            p.children.removeAll { $0 == rootId }
            entries[idx] = p
        }
        return (subtree, oldMap, oldEntries, parentId)
    }

    private mutating func removeSubtree(_ relDir: String) -> RescanReport {
        let removed = snapshotAndRemove(relDir: relDir)
        if let pid = removed.parentId { sortChildren(pid) }
        errors.removeAll { isUnder($0.path, relDir) }
        return RescanReport(
            dirPath: relDir, dirId: nil, added: 0, removed: removed.ids.count,
            updated: 0, unchanged: 0, errors: [])
    }

    private mutating func replaceSubtree(
        relDir: String, rootRaw: RawEntry, raw: [RawEntry],
        walkErrors: [ScanIssue]
    ) -> RescanReport {
        var allRaw = raw
        allRaw.append(rootRaw)
        allRaw.sort { $0.path < $1.path }
        let removed = snapshotAndRemove(relDir: relDir)
        let oldMap = removed.oldMap
        let oldEntries = removed.oldEntries
        var added = 0
        var updated = 0
        var unchanged = 0
        var newPaths = Set<String>()
        var newIds: [EntryId] = []
        var orphanIssues: [ScanIssue] = []
        for entry in allRaw {
            let parentPath = parentOf(entry.path)
            let pid: EntryId?
            if entry.path.isEmpty {
                pid = nil
            } else if let p = byPath[parentPath] {
                pid = p
            } else {
                orphanIssues.append(
                    ScanIssue(
                        path: entry.path,
                        message: "parent directory is not in the tree; entry skipped"))
                continue
            }
            let id = oldMap[entry.path] ?? allocateId()
            if let old = oldEntries[entry.path] {
                let same =
                    old.kind == entry.kind && old.isSymlink == entry.isSymlink
                    && old.size == entry.size && old.modified == entry.modified
                if same { unchanged += 1 } else { updated += 1 }
            } else {
                added += 1
            }
            let fileName =
                entry.path.isEmpty
                ? (rootPath as NSString).lastPathComponent
                : (entry.path as NSString).lastPathComponent
            let node = FileEntry(
                id: id, path: entry.path, fileName: fileName, kind: entry.kind,
                isSymlink: entry.isSymlink, size: entry.size, modified: entry.modified,
                parent: pid, children: [])
            ensureSlot(id)
            entries[Int(id.rawValue - 1)] = node
            byPath[entry.path] = id
            newPaths.insert(entry.path)
            newIds.append(id)
            if let pid = pid, let idx = Int(exactly: pid.rawValue - 1), var p = entries[idx] {
                if !p.children.contains(id) { p.children.append(id) }
                entries[idx] = p
            }
        }
        for id in newIds { sortChildren(id) }
        if let pid = removed.parentId { sortChildren(pid) }
        var allIssues = walkErrors
        allIssues.append(contentsOf: orphanIssues)
        errors.removeAll { isUnder($0.path, relDir) }
        errors.append(contentsOf: allIssues)
        let survived = Set(oldMap.keys).intersection(newPaths).count
        return RescanReport(
            dirPath: relDir, dirId: byPath[relDir], added: added,
            removed: removed.ids.count - survived, updated: updated,
            unchanged: unchanged, errors: allIssues)
    }
}

private struct RawEntry {
    var path: String
    var kind: EntryKind
    var isSymlink: Bool
    var size: UInt64
    var modified: Date?
}

private func collectWalk(
    root: String, rel: String, options: ScanOptions,
    errors: inout [ScanIssue]
) throws -> [RawEntry] {
    var out: [RawEntry] = []
    let ignoredNames = options.ignoredNameSet()
    var rules: [IgnoreRule] = []
    // Parent ignores (walk up to nearest root? scan all ancestors if requested).
    if options.respectParentIgnores {
        var ancestors: [String] = []
        var cur = (root as NSString).deletingLastPathComponent
        while !cur.isEmpty && cur != "/" {
            ancestors.append(cur)
            let parent = (cur as NSString).deletingLastPathComponent
            if parent == cur { break }
            cur = parent
        }
        for a in ancestors.reversed() {
            let gitignore = URL(fileURLWithPath: a + "/.gitignore")
            if options.respectGitignore {
                rules.append(contentsOf: parseIgnoreFile(gitignore, base: "", issues: &errors))
            }
        }
    }
    func addIgnores(at absoluteDir: String, relDir: String) {
        if options.respectGitignore {
            rules.append(
                contentsOf: parseIgnoreFile(
                    URL(fileURLWithPath: absoluteDir + "/.gitignore"),
                    base: relDir, issues: &errors))
        }
        if options.respectIgnore {
            rules.append(
                contentsOf: parseIgnoreFile(
                    URL(fileURLWithPath: absoluteDir + "/.ignore"),
                    base: relDir, issues: &errors))
        }
        if options.respectGitExclude {
            rules.append(
                contentsOf: parseIgnoreFile(
                    URL(fileURLWithPath: absoluteDir + "/.git/info/exclude"),
                    base: relDir, issues: &errors))
        }
    }
    addIgnores(at: root, relDir: rel)
    func walk(_ absoluteDir: String, _ relDir: String, depth: Int) {
        if let maxDepth = options.maxDepth, depth >= maxDepth { return }
        let beforeRules = rules.count
        if !relDir.isEmpty || absoluteDir != root {
            addIgnores(at: absoluteDir, relDir: relDir)
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: absoluteDir).sorted()
        } catch {
            errors.append(ScanIssue(path: relDir, message: error.localizedDescription))
            return
        }
        for name in names {
            if !options.includeHidden && name.hasPrefix(".") { continue }
            let full = absoluteDir + "/" + name
            let relPath = relDir.isEmpty ? name : relDir + "/" + name
            var lst = stat()
            guard lstat(full, &lst) == 0 else {
                errors.append(ScanIssue(path: relPath, message: "metadata failed"))
                continue
            }
            let type = lst.st_mode & S_IFMT
            let isSymlink = type == S_IFLNK
            var kind: EntryKind
            var followed = lst
            if isSymlink {
                if options.followLinks, stat(full, &followed) == 0 {
                    let t = followed.st_mode & S_IFMT
                    kind = t == S_IFDIR ? .directory : (t == S_IFREG ? .file : .other)
                } else {
                    kind = .symlink
                }
            } else if type == S_IFDIR {
                kind = .directory
            } else if type == S_IFREG {
                kind = .file
            } else {
                kind = .other
            }
            if kind == .directory && ignoredNames.contains(name) {
                continue
            }
            if isIgnored(rules, relPath: relPath, name: name, isDir: kind == .directory) {
                continue
            }
            let isDir = kind == .directory
            let use = isSymlink && options.followLinks ? followed : lst
            let modified = Date(timeIntervalSince1970: TimeInterval(use.st_mtimespec.tv_sec))
            out.append(
                RawEntry(
                    path: relPath, kind: kind, isSymlink: isSymlink,
                    size: use.st_mode & S_IFMT == S_IFREG ? UInt64(use.st_size) : 0,
                    modified: modified))
            if isDir {
                walk(full, relPath, depth: depth + 1)
            }
        }
        if rules.count > beforeRules { rules.removeLast(rules.count - beforeRules) }
    }
    walk(root, rel, depth: 0)
    return out
}

private func parentOf(_ path: String) -> String {
    guard let idx = path.lastIndex(of: "/") else { return "" }
    return String(path[..<idx])
}
private func parentPath(_ path: String) -> String { parentOf(path) }

private func normalizeRelative(_ path: String) throws -> String {
    if path.hasPrefix("/") {
        throw ScanError.invalidPath(path, "absolute paths are not tree-relative")
    }
    var parts: [String] = []
    for comp in path.split(separator: "/", omittingEmptySubsequences: false) {
        let c = String(comp)
        if c.isEmpty || c == "." { continue }
        if c == ".." { throw ScanError.invalidPath(path, "\"..\" would escape the tree root") }
        parts.append(c)
    }
    return parts.joined(separator: "/")
}

private func normalizeLookup(_ path: String) -> String? {
    if path.hasPrefix("/") { return nil }
    var parts: [String] = []
    for comp in path.split(separator: "/", omittingEmptySubsequences: false) {
        let c = String(comp)
        if c.isEmpty || c == "." { continue }
        if c == ".." { return nil }
        parts.append(c)
    }
    return parts.joined(separator: "/")
}

private func isUnder(_ path: String, _ base: String) -> Bool {
    if base.isEmpty { return true }
    return path == base || path.hasPrefix(base + "/")
}
