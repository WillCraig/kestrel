// Ported from core/crates/search/src/project.rs
import Foundation
import KestrelProject
import KestrelRegex

public final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    public init() {}
    public func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

public enum PatternKind: Equatable, Sendable { case literal, regex }

public enum CaseSensitivity: Equatable, Sendable {
    case sensitive, insensitive, smart
    public func isInsensitiveFor(_ pattern: String) -> Bool {
        switch self {
        case .sensitive: return false
        case .insensitive: return true
        case .smart:
            return !pattern.unicodeScalars.contains { $0.properties.isUppercase }
        }
    }
}

public struct SearchOptions: Equatable, Sendable {
    public var pattern: String
    public var kind: PatternKind
    public var caseSensitivity: CaseSensitivity
    public var wholeWord: Bool
    public var includeGlobs: [String]
    public var excludeGlobs: [String]
    public var maxResults: Int?
    public var followLinks: Bool
    public var searchHidden: Bool
    public var respectIgnore: Bool
    public var threads: Int
    /// Directory names skipped at every depth (on top of the project
    /// scanner's own ignore rules), e.g. editor-generated build folders.
    public var ignoredDirectoryNames: [String]
    /// Files larger than this byte count are skipped without being
    /// read or counted as searched. Nil means no limit.
    public var maxFileBytes: Int?

    public init(pattern: String) { self = .literal(pattern) }
    public static func literal(_ pattern: String) -> SearchOptions {
        SearchOptions(
            pattern: pattern, kind: .literal, caseSensitivity: .smart, wholeWord: false,
            includeGlobs: [], excludeGlobs: [], maxResults: nil, followLinks: false,
            searchHidden: false, respectIgnore: true, threads: 0,
            ignoredDirectoryNames: [], maxFileBytes: nil)
    }
    public static func regex(_ pattern: String) -> SearchOptions {
        var o = SearchOptions.literal(pattern)
        o.kind = .regex
        return o
    }
    private init(
        pattern: String, kind: PatternKind, caseSensitivity: CaseSensitivity, wholeWord: Bool,
        includeGlobs: [String], excludeGlobs: [String], maxResults: Int?, followLinks: Bool,
        searchHidden: Bool, respectIgnore: Bool, threads: Int,
        ignoredDirectoryNames: [String], maxFileBytes: Int?
    ) {
        self.pattern = pattern
        self.kind = kind
        self.caseSensitivity = caseSensitivity
        self.wholeWord = wholeWord
        self.includeGlobs = includeGlobs
        self.excludeGlobs = excludeGlobs
        self.maxResults = maxResults
        self.followLinks = followLinks
        self.searchHidden = searchHidden
        self.respectIgnore = respectIgnore
        self.threads = threads
        self.ignoredDirectoryNames = ignoredDirectoryNames
        self.maxFileBytes = maxFileBytes
    }
    public func withCase(_ c: CaseSensitivity) -> SearchOptions {
        var o = self
        o.caseSensitivity = c
        return o
    }
    public func withWholeWord(_ v: Bool) -> SearchOptions {
        var o = self
        o.wholeWord = v
        return o
    }
    public func withIncludeGlob(_ g: String) -> SearchOptions {
        var o = self
        o.includeGlobs.append(g)
        return o
    }
    public func withExcludeGlob(_ g: String) -> SearchOptions {
        var o = self
        o.excludeGlobs.append(g)
        return o
    }
    public func withMaxResults(_ v: Int) -> SearchOptions {
        var o = self
        o.maxResults = v
        return o
    }
    public func withThreads(_ v: Int) -> SearchOptions {
        var o = self
        o.threads = v
        return o
    }
    public func withIgnoredDirectories(_ names: [String]) -> SearchOptions {
        var o = self
        o.ignoredDirectoryNames = names
        return o
    }
    public func withMaxFileBytes(_ bytes: Int?) -> SearchOptions {
        var o = self
        o.maxFileBytes = bytes
        return o
    }
}

public struct MatchRange: Hashable, Comparable, Sendable {
    public var start: Int
    public var end: Int
    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
    public static func new(_ s: Int, _ e: Int) -> MatchRange { MatchRange(start: s, end: e) }
    public var len: Int { max(0, end - start) }
    public var isEmpty: Bool { start == end }
    public static func < (a: MatchRange, b: MatchRange) -> Bool {
        a.start != b.start ? a.start < b.start : a.end < b.end
    }
}

public struct SearchMatch: Equatable, Sendable {
    public var path: String
    public var lineNumber: UInt64
    public var line: String
    public var ranges: [MatchRange]
    public var firstRange: MatchRange? { ranges.first }
    public func matchedText(_ range: MatchRange) -> String? {
        guard range.start >= 0, range.end >= range.start else { return nil }
        let bytes = Array(line.utf8)
        guard range.end <= bytes.count else { return nil }
        let boundaries = scalarToUTF8Offsets(Array(line.unicodeScalars))
        guard boundaries.contains(range.start), boundaries.contains(range.end) else { return nil }
        return String(bytes: bytes[range.start..<range.end], encoding: .utf8)
    }
}

public struct SearchStats: Equatable, Sendable {
    public var filesSearched: UInt64 = 0
    public var filesWithMatches: UInt64 = 0
    public var matchedLines: UInt64 = 0
    public var totalMatches: UInt64 = 0
    public var bytesSearched: UInt64 = 0
    public var filesSkipped: UInt64 = 0
    public var cancelled = false
    public var truncated = false
    public init() {}
}

public enum SearchError: Error, Equatable, CustomStringConvertible {
    case emptyPattern
    case invalidRegex(String)
    case invalidGlob(pattern: String, message: String)
    case rootNotFound(String)
    case io(String)

    public var description: String {
        switch self {
        case .emptyPattern: return "search pattern is empty"
        case .invalidRegex(let message): return "invalid search pattern: \(message)"
        case .invalidGlob(let pattern, let message):
            return "invalid glob \"\(pattern)\": \(message)"
        case .rootNotFound(let path): return "search root does not exist: \(path)"
        case .io(let message): return "search I/O error: \(message)"
        }
    }
}

// MARK: - Glob matching

private func validateGlob(_ pattern: String) throws {
    var escaped = false
    var depth = 0
    for ch in pattern {
        if escaped {
            escaped = false
            continue
        }
        if ch == "\\" {
            escaped = true
            continue
        }
        if ch == "[" { depth += 1 }
        if ch == "]" {
            if depth == 0 {
                throw SearchError.invalidGlob(pattern: pattern, message: "unmatched ]")
            }
            depth -= 1
        }
    }
    if depth != 0 {
        throw SearchError.invalidGlob(pattern: pattern, message: "unclosed character class")
    }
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
        case "?":
            out += "[^/]"
        case "[":
            var j = i + 1
            var cls = "["
            if j < chars.count && (chars[j] == "!" || chars[j] == "^") {
                cls += "^"
                j += 1
            }
            var first = true
            while j < chars.count && (chars[j] != "]" || first) {
                if chars[j] == "\\" && j + 1 < chars.count {
                    cls += "\\"
                    j += 1
                }
                cls.append(chars[j])
                j += 1
                first = false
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

private struct CompiledGlob {
    var pattern: String
    var regex: NSRegularExpression
}

private func compileGlobs(_ patterns: [String]) throws -> [CompiledGlob] {
    var out: [CompiledGlob] = []
    for p in patterns {
        try validateGlob(p)
        let rx = try NSRegularExpression(pattern: globToRegex(p))
        out.append(CompiledGlob(pattern: p, regex: rx))
    }
    return out
}

private func globMatches(_ globs: [CompiledGlob], root: String, path: String) -> Bool {
    let rel: String
    if path.hasPrefix(root + "/") {
        rel = String(path.dropFirst(root.count + 1))
    } else if path == root {
        rel = ""
    } else {
        rel = path
    }
    let name = (rel as NSString).lastPathComponent
    for g in globs {
        let candidates: [String]
        if g.pattern.contains("/") {
            candidates = [rel, name]
        } else {
            candidates = [name, rel]
        }
        for cand in candidates {
            let range = NSRange(location: 0, length: cand.utf16.count)
            if g.regex.firstMatch(in: cand, options: [], range: range) != nil { return true }
        }
    }
    return false
}

// MARK: - Compiled matcher

private enum Matcher {
    case literal(folded: [Unicode.Scalar], caseInsensitive: Bool)
    case regex(Regex, caseInsensitive: Bool)

    static func compile(_ options: SearchOptions) throws -> Matcher {
        if options.pattern.isEmpty { throw SearchError.emptyPattern }
        let insensitive = options.caseSensitivity.isInsensitiveFor(options.pattern)
        if options.kind == .literal {
            let needle = Array(options.pattern.unicodeScalars)
            if !insensitive { return .literal(folded: needle, caseInsensitive: false) }
            var folded: [Unicode.Scalar] = []
            for sc in needle { folded.append(contentsOf: String(sc).lowercased().unicodeScalars) }
            return .literal(folded: folded, caseInsensitive: true)
        }
        var ropts: RegexOptions = [.multiLine]
        if insensitive { ropts.insert(.caseInsensitive) }
        do {
            return .regex(try Regex(options.pattern, options: ropts), caseInsensitive: insensitive)
        } catch { throw SearchError.invalidRegex(String(describing: error)) }
    }
}

private func isWordScalar(_ c: Unicode.Scalar) -> Bool {
    c == "_" || c.properties.isAlphabetic || c.properties.numericType != nil
}

private func scalarToUTF8Offsets(_ scalars: [Unicode.Scalar]) -> [Int] {
    var out = [0]
    var off = 0
    for sc in scalars {
        off += sc.utf8.count
        out.append(off)
    }
    return out
}

private func matchLine(_ line: String, matcher: Matcher, wholeWord: Bool) -> [MatchRange] {
    let scalars = Array(line.unicodeScalars)
    let utf8Offsets = scalarToUTF8Offsets(scalars)
    var ranges: [MatchRange] = []
    func wordOK(_ s: Int, _ e: Int) -> Bool {
        if !wholeWord { return true }
        let beforeOK = s == 0 || !isWordScalar(scalars[s - 1])
        let afterOK = e >= scalars.count || !isWordScalar(scalars[e])
        return beforeOK && afterOK
    }
    switch matcher {
    case .literal(let folded, let caseInsensitive):
        let hay: [Unicode.Scalar]
        var map: [Int] = []
        if caseInsensitive {
            var f: [Unicode.Scalar] = []
            for (i, sc) in scalars.enumerated() {
                let lower = String(sc).lowercased().unicodeScalars
                if lower.isEmpty {
                    f.append(sc)
                    map.append(i)
                } else {
                    for l in lower {
                        f.append(l)
                        map.append(i)
                    }
                }
            }
            hay = f
        } else {
            hay = scalars
            map = Array(0..<scalars.count)
        }
        if folded.isEmpty { return [] }
        var i = 0
        while i + folded.count <= hay.count {
            var ok = true
            for k in 0..<folded.count where hay[i + k] != folded[k] {
                ok = false
                break
            }
            if ok {
                let endNorm = i + folded.count
                let sIdx = map[i]
                let eIdx = map[endNorm - 1] + 1
                if wordOK(sIdx, eIdx) {
                    ranges.append(MatchRange(start: utf8Offsets[sIdx], end: utf8Offsets[eIdx]))
                }
                i = endNorm
            } else {
                i += 1
            }
        }
    case .regex(let regex, _):
        // Use the engine's find_iter semantics directly over the whole
        // line so line anchors see their real context (slicing off a
        // prefix would turn every suffix start into a false `^`).
        for m in regex.findIter(in: line) {
            if wordOK(m.start, m.end) {
                let start = min(max(m.start, 0), scalars.count)
                let end = min(max(m.end, start), scalars.count)
                ranges.append(MatchRange(start: utf8Offsets[start], end: utf8Offsets[end]))
            }
        }
    }
    return ranges
}

private func stripTerminator(_ bytes: [UInt8]) -> [UInt8] {
    guard let last = bytes.last else { return bytes }
    if last == 0x0A {
        if bytes.count >= 2 && bytes[bytes.count - 2] == 0x0D { return Array(bytes.dropLast(2)) }
        return Array(bytes.dropLast())
    }
    if last == 0x0D { return Array(bytes.dropLast()) }
    return bytes
}

private func splitLines(_ bytes: [UInt8]) -> [[UInt8]] {
    var lines: [[UInt8]] = []
    var start = 0
    var i = 0
    while i < bytes.count {
        if bytes[i] == 0x0A {
            lines.append(Array(bytes[start..<i]))
            i += 1
            start = i
        } else if bytes[i] == 0x0D {
            lines.append(Array(bytes[start..<i]))
            if i + 1 < bytes.count && bytes[i + 1] == 0x0A { i += 2 } else { i += 1 }
            start = i
        } else {
            i += 1
        }
    }
    if start < bytes.count { lines.append(Array(bytes[start...])) }
    return lines
}

private struct PreparedSearch {
    var root: String
    var rootIsFile: Bool
    var matcher: Matcher
    var include: [CompiledGlob]
    var exclude: [CompiledGlob]
}

private func statPath(_ path: String) -> (exists: Bool, isFile: Bool, isDir: Bool) {
    var st = stat()
    guard lstat(path, &st) == 0 else { return (false, false, false) }
    let type = st.st_mode & S_IFMT
    if type == S_IFLNK {
        var followed = stat()
        if stat(path, &followed) == 0 {
            let ft = followed.st_mode & S_IFMT
            return (true, ft == S_IFREG, ft == S_IFDIR)
        }
        return (true, false, false)
    }
    return (true, type == S_IFREG, type == S_IFDIR)
}

private func prepareSearch(root: String, options: SearchOptions) throws -> PreparedSearch {
    let meta = statPath(root)
    if !meta.exists { throw SearchError.rootNotFound(root) }
    let matcher = try Matcher.compile(options)
    let include = try compileGlobs(options.includeGlobs)
    let exclude = try compileGlobs(options.excludeGlobs)
    return PreparedSearch(
        root: root, rootIsFile: meta.isFile, matcher: matcher, include: include, exclude: exclude)
}

private func collectSearchFiles(
    prepared: PreparedSearch, options: SearchOptions, token: CancellationToken
) -> (files: [String], skipped: UInt64) {
    if prepared.rootIsFile {
        if !prepared.exclude.isEmpty
            && globMatches(prepared.exclude, root: prepared.root, path: prepared.root)
        {
            return ([], 0)
        }
        if !prepared.include.isEmpty
            && !globMatches(prepared.include, root: prepared.root, path: prepared.root)
        {
            return ([], 0)
        }
        return ([prepared.root], 0)
    }
    var scanOpts = ScanOptions()
    scanOpts.followLinks = options.followLinks
    scanOpts.includeHidden = options.searchHidden
    scanOpts.respectIgnore = options.respectIgnore
    scanOpts.respectGitignore = options.respectIgnore
    scanOpts.respectGlobalGitignore = options.respectIgnore
    scanOpts.respectGitExclude = options.respectIgnore
    scanOpts.respectParentIgnores = options.respectIgnore
    scanOpts.useDefaultIgnores = false
    scanOpts.ignoredDirNames = options.ignoredDirectoryNames
    var files: [String] = []
    var skipped: UInt64 = 0
    if let tree = try? FileTree.scan(root: prepared.root, options: scanOpts) {
        skipped += UInt64(tree.errors.count)
        for entry in tree.allEntries where entry.kind == .file || entry.kind == .symlink {
            if token.isCancelled { break }
            if entry.fileName == ".git" || entry.path == ".git" || entry.path.hasPrefix(".git/")
                || entry.path.contains("/.git/")
            {
                continue
            }
            let full = entry.path.isEmpty ? prepared.root : prepared.root + "/" + entry.path
            if !prepared.exclude.isEmpty
                && globMatches(prepared.exclude, root: prepared.root, path: full)
            {
                continue
            }
            if !prepared.include.isEmpty
                && !globMatches(prepared.include, root: prepared.root, path: full)
            {
                continue
            }
            files.append(full)
        }
    } else {
        skipped += 1
    }
    files.sort()
    return (files, skipped)
}

private func searchFile(
    _ path: String, prepared: PreparedSearch, options: SearchOptions, emit: (SearchMatch) -> Bool
) -> (matches: Int, bytes: UInt64, searched: Bool) {
    if let maxBytes = options.maxFileBytes {
        let size =
            (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?
            .intValue ?? Int.max
        if size > maxBytes { return (0, 0, false) }
    }
    guard let data = FileManager.default.contents(atPath: path) else { return (0, 0, false) }
    var bytes = Array(data)
    if let maxBytes = options.maxFileBytes, bytes.count > maxBytes {
        return (0, UInt64(bytes.count), false)
    }
    // Binary skip (NUL byte anywhere).
    if bytes.contains(0) { return (0, UInt64(bytes.count), false) }
    // Strip a leading UTF-8 BOM so line 1 coordinates begin after it.
    if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
        bytes.removeFirst(3)
    }
    let lines = splitLines(bytes)
    for (idx, rawLine) in lines.enumerated() {
        let lineBytes = stripTerminator(rawLine)
        let line = String(decoding: lineBytes, as: UTF8.self)
        let ranges = matchLine(line, matcher: prepared.matcher, wholeWord: options.wholeWord)
        if ranges.isEmpty { continue }
        let match = SearchMatch(path: path, lineNumber: UInt64(idx + 1), line: line, ranges: ranges)
        if !emit(match) { break }
    }
    return (lines.count, UInt64(bytes.count), true)
}

private final class SearchShared {
    var stats = SearchStats()
    var truncated = false
    var token: CancellationToken
    var options: SearchOptions
    var sink: (SearchMatch) -> Bool
    var matchedLines: UInt64 = 0
    var totalMatches: UInt64 = 0
    init(token: CancellationToken, options: SearchOptions, sink: @escaping (SearchMatch) -> Bool) {
        self.token = token
        self.options = options
        self.sink = sink
        if options.maxResults == 0 { truncated = true }
    }
    func stopped() -> Bool {
        if token.isCancelled { return true }
        if truncated { return true }
        if let max = options.maxResults, matchedLines >= UInt64(max) { return true }
        return false
    }
    func emit(_ match: SearchMatch, firstInFile: inout Bool) -> Bool {
        if token.isCancelled { return false }
        if let max = options.maxResults, matchedLines >= UInt64(max) {
            truncated = true
            return false
        }
        matchedLines += 1
        totalMatches += UInt64(match.ranges.count)
        stats.matchedLines = matchedLines
        stats.totalMatches = totalMatches
        if firstInFile {
            stats.filesWithMatches += 1
            firstInFile = false
        }
        let overLimit = options.maxResults.map { matchedLines >= UInt64($0) } ?? false
        let keepGoing = sink(match)
        if overLimit || !keepGoing { truncated = true }
        return keepGoing && !overLimit
    }
}

private func runSearch(
    root: String, options: SearchOptions, token: CancellationToken,
    sink: @escaping (SearchMatch) -> Bool
) throws -> SearchStats {
    let prepared = try prepareSearch(root: root, options: options)
    let shared = SearchShared(token: token, options: options, sink: sink)
    let (files, skipped) = collectSearchFiles(prepared: prepared, options: options, token: token)
    shared.stats.filesSkipped = skipped
    if token.isCancelled {
        shared.stats.cancelled = true
        return shared.stats
    }
    for path in files {
        if shared.stopped() { break }
        var first = true
        let outcome = searchFile(path, prepared: prepared, options: options) { match in
            shared.emit(match, firstInFile: &first)
        }
        if outcome.searched { shared.stats.filesSearched += 1 }
        let size =
            (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?
            .uint64Value ?? 0
        shared.stats.bytesSearched += size
        if token.isCancelled {
            shared.stats.cancelled = true
            break
        }
    }
    shared.stats.cancelled = token.isCancelled
    shared.stats.truncated = shared.truncated || shared.stats.truncated
    return shared.stats
}

public func searchWithSink(
    root: String, options: SearchOptions, token: CancellationToken = CancellationToken(),
    sink: @escaping (SearchMatch) -> Bool
) throws -> SearchStats {
    try runSearch(root: root, options: options, token: token, sink: sink)
}

public func collectMatches(
    root: String, options: SearchOptions,
    token: CancellationToken = CancellationToken()
) throws -> (matches: [SearchMatch], stats: SearchStats) {
    var collected: [SearchMatch] = []
    let stats = try runSearch(root: root, options: options, token: token) { m in
        collected.append(m)
        return true
    }
    return (collected, stats)
}

// MARK: - Streaming

public final class SearchStream {
    private let condition = NSCondition()
    private var queue: [SearchMatch] = []
    private var finished = false
    private var finalStats: SearchStats?
    private var error: SearchError?
    private let token: CancellationToken
    private let capacity: Int
    private var thread: Thread?
    private var cancelledByConsumer = false

    init(root: String, options: SearchOptions, token: CancellationToken, capacity: Int) throws {
        _ = try prepareSearch(root: root, options: options)
        self.token = token
        self.capacity = max(1, capacity)
        let t = Thread { [weak self] in
            guard let self else { return }
            do {
                let stats = try runSearch(root: root, options: options, token: token) {
                    [weak self] match in
                    guard let self else { return false }
                    self.condition.lock()
                    while self.queue.count >= self.capacity && !self.token.isCancelled
                        && !self.cancelledByConsumer
                    {
                        self.condition.wait()
                    }
                    if self.token.isCancelled || self.cancelledByConsumer {
                        self.condition.unlock()
                        return false
                    }
                    self.queue.append(match)
                    self.condition.broadcast()
                    self.condition.unlock()
                    return !self.token.isCancelled && !self.cancelledByConsumer
                }
                self.condition.lock()
                self.finalStats = stats
                self.finished = true
                self.condition.broadcast()
                self.condition.unlock()
            } catch let e as SearchError {
                self.condition.lock()
                self.error = e
                self.finished = true
                self.condition.broadcast()
                self.condition.unlock()
            } catch {
                self.condition.lock()
                self.error = .io(String(describing: error))
                self.finished = true
                self.condition.broadcast()
                self.condition.unlock()
            }
        }
        self.thread = t
        t.start()
    }

    public func cancel() { token.cancel() }

    /// Receives the next match, blocking until one arrives or the search ends.
    public func next() -> SearchMatch? {
        condition.lock()
        while queue.isEmpty && !finished {
            condition.wait()
        }
        if !queue.isEmpty {
            let m = queue.removeFirst()
            condition.broadcast()
            condition.unlock()
            return m
        }
        condition.unlock()
        return nil
    }

    public var isFinished: Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    public func join() -> Result<SearchStats, SearchError> {
        condition.lock()
        finished = true
        cancelledByConsumer = true
        condition.broadcast()
        condition.unlock()
        thread?.cancel()
        while true {
            condition.lock()
            if let err = error {
                condition.unlock()
                return .failure(err)
            }
            if let stats = finalStats {
                condition.unlock()
                return .success(stats)
            }
            condition.unlock()
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
}

public func searchStreaming(
    root: String, options: SearchOptions,
    token: CancellationToken = CancellationToken()
) throws -> SearchStream {
    try searchStreaming(root: root, options: options, token: token, capacity: 256)
}

public func searchStreaming(
    root: String, options: SearchOptions, token: CancellationToken,
    capacity: Int
) throws -> SearchStream {
    try SearchStream(root: root, options: options, token: token, capacity: capacity)
}

// MARK: - Replace preview

public struct LineReplacePreview: Equatable, Sendable {
    public var lineNumber: UInt64
    public var original: String
    public var replaced: String
    public var ranges: [MatchRange]
}

public struct FileReplacePreview: Equatable, Sendable {
    public var path: String
    public var lines: [LineReplacePreview]
}

public struct ReplacePreview: Equatable, Sendable {
    public var files: [FileReplacePreview] = []
    public var totalFiles: Int = 0
    public var totalMatches: Int = 0
    public init() {}
    public init(files: [FileReplacePreview], totalFiles: Int, totalMatches: Int) {
        self.files = files
        self.totalFiles = totalFiles
        self.totalMatches = totalMatches
    }
}

private func spliceLine(
    _ line: String, ranges: [MatchRange],
    replacement: (MatchRange) -> [UInt8]
) -> (String, Int) {
    let bytes = Array(line.utf8)
    var out: [UInt8] = []
    var cursor = 0
    var spliced = 0
    for r in ranges {
        if r.end < r.start || r.start < cursor || r.start > bytes.count { continue }
        let end = min(r.end, bytes.count)
        out.append(contentsOf: bytes[cursor..<r.start])
        out.append(contentsOf: replacement(r))
        cursor = end
        spliced += 1
    }
    out.append(contentsOf: bytes[cursor...])
    return (String(decoding: out, as: UTF8.self), spliced)
}

private func buildPreview(
    _ matches: [SearchMatch], options: SearchOptions?,
    replacement: String
) -> ReplacePreview {
    var files: [FileReplacePreview] = []
    var total = 0
    let regex: Regex? = options.flatMap { o in
        guard o.kind == .regex else { return nil }
        let insensitive = o.caseSensitivity.isInsensitiveFor(o.pattern)
        var ropts: RegexOptions = [.multiLine]
        if insensitive { ropts.insert(.caseInsensitive) }
        return try? Regex(o.pattern, options: ropts)
    }
    for match in matches {
        let idx: Int
        if let existing = files.firstIndex(where: { $0.path == match.path }) {
            idx = existing
        } else {
            files.append(FileReplacePreview(path: match.path, lines: []))
            idx = files.count - 1
        }
        let (replaced, spliced) = spliceLine(match.line, ranges: match.ranges) { range in
            if let regex = regex {
                let scalars = Array(match.line.unicodeScalars)
                let offsets = scalarToUTF8Offsets(scalars)
                let scalarStart = offsets.firstIndex(of: range.start) ?? 0
                let scalarEnd =
                    offsets.firstIndex(of: min(range.end, match.line.utf8.count)) ?? scalars.count
                var it = regex.findIter(in: match.line)
                while let m = it.next() {
                    if m.start == scalarStart && m.end == scalarEnd {
                        return Array(regex.expandReplacement(template: replacement, match: m).utf8)
                    }
                }
                return Array(replacement.utf8)
            }
            return Array(replacement.utf8)
        }
        total += spliced
        files[idx].lines.append(
            LineReplacePreview(
                lineNumber: match.lineNumber, original: match.line,
                replaced: replaced, ranges: match.ranges))
    }
    for i in files.indices {
        files[i].lines.sort { $0.lineNumber < $1.lineNumber }
    }
    return ReplacePreview(files: files, totalFiles: files.count, totalMatches: total)
}

public func previewReplace(_ matches: [SearchMatch], replacement: String) -> ReplacePreview {
    buildPreview(matches, options: nil, replacement: replacement)
}

public func previewReplaceWithOptions(
    _ matches: [SearchMatch], options: SearchOptions,
    replacement: String
) throws -> ReplacePreview {
    _ = try Matcher.compile(options)
    return buildPreview(matches, options: options, replacement: replacement)
}

// MARK: - Single-line matching and replacement

/// Validates a search pattern/globs without touching the filesystem.
/// Used by transports that hand the walk to a remote host but still
/// want to reject unsupported pattern constructs up front with the
/// same linear-time dialect as local search.
public func validateSearchOptions(_ options: SearchOptions) throws {
    _ = try Matcher.compile(options)
    _ = try compileGlobs(options.includeGlobs)
    _ = try compileGlobs(options.excludeGlobs)
}

/// All non-overlapping matches of `options` in one line (no line
/// terminator), as UTF-8 byte ranges into `line` — the same matcher
/// and ranges file search emits. Throws `SearchError` for an empty
/// pattern or an invalid regex.
public func lineMatchRanges(_ line: String, options: SearchOptions) throws -> [MatchRange] {
    let matcher = try Matcher.compile(options)
    return matchLine(line, matcher: matcher, wholeWord: options.wholeWord)
}

/// Replaces every match in one line using the same matcher and capture
/// template expansion as `previewReplaceWithOptions`; returns the new
/// line and replacement count. Preview and apply share this function
/// so a previewed line is exactly what a replace writes.
public func replaceLine(
    _ line: String, options: SearchOptions, replacement: String
) throws -> (line: String, count: Int) {
    let ranges = try lineMatchRanges(line, options: options)
    guard !ranges.isEmpty else { return (line, 0) }
    let match = SearchMatch(
        path: "", lineNumber: 1, line: line, ranges: ranges)
    let preview = try previewReplaceWithOptions(
        [match], options: options, replacement: replacement)
    guard let first = preview.files.first?.lines.first else { return (line, 0) }
    return (first.replaced, preview.totalMatches)
}
