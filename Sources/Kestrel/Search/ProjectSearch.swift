import Foundation

/// Project-wide search (issue #37): one hit per match, grouped by
/// file for the panel, with a replace planner that previews and
/// applies whole-file replacements consistently (per-line, so a
/// previewed line is exactly what Replace All writes).
///
/// Line-oriented by design — like VS Code's search editor, matches
/// never span lines here (in-file find supports multiline needles;
/// project hits are line rows). The transport is a protocol seam
/// (`ProjectSearchTransport`), the same shape as the run panel's
/// exec transport (issue #25): the local transport walks the open
/// workspace folder for real today; the remote transport builds
/// its `Search` frame through kestrel-capi
/// (`kestrel_remote_search`) and reports honestly that delivery
/// over SSH lands with the remote-workspace link (issue #24).

/// One project-search match: where it is (1-based line/column,
/// Character column) and the match's Character range within its
/// line, for highlighting and jumping.
public struct ProjectSearchHit: Equatable, Identifiable {
    /// Absolute path of the file on the host being searched.
    public var filePath: String
    /// Path relative to the searched root ("sub/day-01.py").
    public var relativePath: String
    public var line: Int
    public var column: Int
    public var lineText: String
    public var matchRangeInLine: Range<Int>

    public init(
        filePath: String, relativePath: String, line: Int, column: Int,
        lineText: String, matchRangeInLine: Range<Int>
    ) {
        self.filePath = filePath
        self.relativePath = relativePath
        self.line = line
        self.column = column
        self.lineText = lineText
        self.matchRangeInLine = matchRangeInLine
    }

    public var id: String { "\(filePath):\(line):\(column)" }
}

/// All hits in one file, for a panel section.
public struct ProjectSearchFileGroup: Equatable, Identifiable {
    public var filePath: String
    public var relativePath: String
    public var hits: [ProjectSearchHit]

    public init(filePath: String, relativePath: String, hits: [ProjectSearchHit]) {
        self.filePath = filePath
        self.relativePath = relativePath
        self.hits = hits
    }

    public var id: String { filePath }
    public var matchCount: Int { hits.count }
}

/// A project search as issued: query + options, the root folder
/// (a local path, or the remote workspace folder for frame
/// building), an optional include glob matched against relative
/// paths, and the hit cap after which the outcome is truncated.
public struct ProjectSearchRequest: Equatable {
    public var query: String
    public var root: String
    public var options: FindOptions
    public var glob: String?
    public var maxResults: Int

    public init(
        query: String, root: String, options: FindOptions,
        glob: String? = nil, maxResults: Int = 1_000
    ) {
        self.query = query
        self.root = root
        self.options = options
        self.glob = glob
        self.maxResults = maxResults
    }
}

/// What a finished transport run produced: hits grouped by file
/// (sorted by relative path), the totals, whether the cap cut the
/// walk short, and how many text files were actually searched.
public struct ProjectSearchOutcome: Equatable {
    public var groups: [ProjectSearchFileGroup]
    public var totalMatches: Int
    public var truncated: Bool
    public var filesSearched: Int

    public init(groups: [ProjectSearchFileGroup], totalMatches: Int, truncated: Bool, filesSearched: Int) {
        self.groups = groups
        self.totalMatches = totalMatches
        self.truncated = truncated
        self.filesSearched = filesSearched
    }
}

/// Terminal state of one transport search.
public enum ProjectSearchCompletion: Equatable {
    case finished(ProjectSearchOutcome)
    case failed(String)
    case cancelled
}

/// Cancellation handle for an in-flight search.
public protocol ProjectSearchCancellable {
    func cancel()
}

/// No-op cancellation handle.
public struct NullProjectSearchCancellable: ProjectSearchCancellable {
    public init() {}
    public func cancel() {}
}

/// The seam between the search panel and the host holding the
/// files. Hits stream through `onHit` as they are found (the
/// panel updates live); exactly one completion follows. Callbacks
/// may arrive on any thread; the view model hops to the main
/// actor and ignores completions from superseded generations.
public protocol ProjectSearchTransport {
    func search(
        _ request: ProjectSearchRequest,
        onHit: @escaping (ProjectSearchHit) -> Void,
        onCompletion: @escaping (ProjectSearchCompletion) -> Void
    ) -> ProjectSearchCancellable
}

// MARK: - Glob matching

/// Matches an include glob against a workspace-relative path.
/// Simplified VS Code-style semantics, pinned by tests: `*` any
/// run except `/`, `**` any run including `/` (`**/` may also
/// match zero directories), `?` one non-`/` character. A pattern
/// with no `/` matches the file name only; a leading `/` is
/// stripped. Malformed patterns are treated literally (the `*`
/// tokens simply never special-case beyond the rules above).
public func globMatches(pattern: String, path: String) -> Bool {
    var pat = pattern
    if pat.hasPrefix("/") { pat.removeFirst() }
    let target = pat.contains("/")
        ? path
        : (path as NSString).lastPathComponent
    return globMatch(pattern: Array(pat), text: Array(target))
}

private func globMatch(pattern: [Character], text: [Character]) -> Bool {
    var memo: [Int: Bool] = [:]
    func match(_ p: Int, _ t: Int) -> Bool {
        let key = p * (text.count + 1) + t
        if let cached = memo[key] { return cached }
        let result = matchUncached(p, t)
        memo[key] = result
        return result
    }
    func matchUncached(_ p: Int, _ t: Int) -> Bool {
        if p >= pattern.count { return t >= text.count }
        if pattern[p] == "*" {
            let isDouble = p + 1 < pattern.count && pattern[p + 1] == "*"
            let next = p + (isDouble ? 2 : 1)
            // `**/` may match zero directories.
            if isDouble, next < pattern.count, pattern[next] == "/", match(next + 1, t) {
                return true
            }
            var k = t
            while true {
                if match(next, k) { return true }
                if k >= text.count { break }
                if !isDouble, text[k] == "/" { break }
                k += 1
            }
            return false
        }
        if pattern[p] == "?" {
            return t < text.count && text[t] != "/" && match(p + 1, t + 1)
        }
        return t < text.count && pattern[p] == text[t] && match(p + 1, t + 1)
    }
    return match(0, 0)
}

// MARK: - Replace planning

/// One line of a replacement preview: the line number and its
/// before/after text.
public struct ProjectReplacementLineChange: Equatable, Identifiable {
    public var line: Int
    public var oldLine: String
    public var newLine: String

    public init(line: Int, oldLine: String, newLine: String) {
        self.line = line
        self.oldLine = oldLine
        self.newLine = newLine
    }

    public var id: Int { line }
}

/// Per-file replacement preview: every changed line in the file.
public struct ProjectReplacementPreviewFile: Equatable, Identifiable {
    public var filePath: String
    public var relativePath: String
    public var lineChanges: [ProjectReplacementLineChange]
    public var replacementCount: Int

    public init(
        filePath: String, relativePath: String,
        lineChanges: [ProjectReplacementLineChange], replacementCount: Int
    ) {
        self.filePath = filePath
        self.relativePath = relativePath
        self.lineChanges = lineChanges
        self.replacementCount = replacementCount
    }

    public var id: String { filePath }
}

/// Plans project replacements line by line. Preview and apply
/// share `replacedLine`, so what the panel previews is what
/// Replace All writes; content application recomputes matches in
/// the file's current lines (a file edited since the search
/// replaces its current matches in the hit lines, never stale
/// column arithmetic).
public enum ProjectSearchReplacer {
    /// Replaces every match in one line; the count is the number
    /// of matches replaced in that line.
    public static func replacedLine(
        _ line: String, query: String, replacement: String, options: FindOptions
    ) throws -> (line: String, count: Int) {
        let result = try FindReplaceEngine.replaceAll(
            in: line, query: query, replacement: replacement, options: options)
        return (result.text, result.count)
    }

    /// Applies replacements to the hit lines of `original` (which
    /// may be an open document's text or freshly read disk
    /// content), preserving `\n` separators and a trailing `\r`
    /// per line. Returns the new content and replacement count.
    public static func replacedContent(
        original: String, group: ProjectSearchFileGroup,
        query: String, replacement: String, options: FindOptions
    ) throws -> (text: String, count: Int) {
        guard !query.isEmpty else { return (original, 0) }
        var segments = original.components(separatedBy: "\n")
        var count = 0
        for lineNumber in Set(group.hits.map(\.line)).sorted()
        where lineNumber >= 1 && lineNumber <= segments.count {
            var segment = segments[lineNumber - 1]
            let hadCarriageReturn = segment.hasSuffix("\r")
            if hadCarriageReturn { segment.removeLast() }
            let replaced = try replacedLine(
                segment, query: query, replacement: replacement, options: options)
            count += replaced.count
            segments[lineNumber - 1] = replaced.line + (hadCarriageReturn ? "\r" : "")
        }
        return (segments.joined(separator: "\n"), count)
    }

    /// Builds the preview from searched hits: one entry per file
    /// with matches, each changed line's before/after text taken
    /// from the hits' stored line text. Throws on invalid regex
    /// (the panel surfaces the engine's error).
    public static func previewFiles(
        groups: [ProjectSearchFileGroup],
        query: String, replacement: String, options: FindOptions
    ) throws -> [ProjectReplacementPreviewFile] {
        var previews: [ProjectReplacementPreviewFile] = []
        for group in groups {
            var lineTexts: [Int: String] = [:]
            for hit in group.hits where lineTexts[hit.line] == nil {
                lineTexts[hit.line] = hit.lineText
            }
            var changes: [ProjectReplacementLineChange] = []
            var count = 0
            for lineNumber in lineTexts.keys.sorted() {
                guard let oldLine = lineTexts[lineNumber] else { continue }
                let replaced = try replacedLine(
                    oldLine, query: query, replacement: replacement, options: options)
                count += replaced.count
                if replaced.line != oldLine {
                    changes.append(ProjectReplacementLineChange(
                        line: lineNumber, oldLine: oldLine, newLine: replaced.line))
                }
            }
            previews.append(ProjectReplacementPreviewFile(
                filePath: group.filePath, relativePath: group.relativePath,
                lineChanges: changes, replacementCount: count))
        }
        return previews
    }
}

/// Writes `text` to `path` atomically (UTF-8). Only absolute
/// paths — the same guard the document save uses. Returns false
/// on any failure; callers surface per-file errors in the summary
/// instead of trapping mid-Replace-All. Goes through
/// `AtomicFileWriter` (temp + fsync + rename, issue #43) like
/// every other editor write, so a failed replace can never leave
/// a half-written file behind.
@discardableResult
public func writeProjectFileText(_ text: String, toPath path: String) -> Bool {
    guard path.hasPrefix("/") else { return false }
    do {
        try AtomicFileWriter.write(text: text, to: URL(fileURLWithPath: path))
        return true
    } catch {
        return false
    }
}

// MARK: - Local transport

/// Cancellation flag shared between the panel and the walk.
private final class LocalSearchHandle: ProjectSearchCancellable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// Real project search over a local folder: walks the workspace
/// tree (hidden files/dirs skipped, plus the usual generated-dir
/// names), reads each candidate file whole when it is small,
/// UTF-8 and NUL-free, and streams one hit per line match.
/// Runs on a background queue; cancellation is checked between
/// files and lines and ends the walk with `.cancelled`.
public final class LocalProjectSearchTransport: ProjectSearchTransport {
    /// Files larger than this are skipped (searching a 200 MB log
    /// whole-file would jetsam the app; the editor's own
    /// large-file policy opens such files as previews).
    public var maxFileBytes: Int

    public init(maxFileBytes: Int = 5_000_000) {
        self.maxFileBytes = maxFileBytes
    }

    private static let skippedDirectoryNames: Set<String> = [
        "node_modules", ".build", "DerivedData", ".venv", "__pypackages__",
    ]

    public func search(
        _ request: ProjectSearchRequest,
        onHit: @escaping (ProjectSearchHit) -> Void,
        onCompletion: @escaping (ProjectSearchCompletion) -> Void
    ) -> ProjectSearchCancellable {
        let handle = LocalSearchHandle()
        // Fail fast on an invalid regex instead of after a walk.
        do {
            try FindReplaceEngine.validate(query: request.query, options: request.options)
        } catch FindError.invalidRegex(let message) {
            onCompletion(.failed("Invalid regular expression: \(message)"))
            return handle
        } catch {
            onCompletion(.failed("Invalid search pattern"))
            return handle
        }
        guard !request.query.isEmpty else {
            onCompletion(.finished(ProjectSearchOutcome(
                groups: [], totalMatches: 0, truncated: false, filesSearched: 0)))
            return handle
        }
        // No folder open (and no host): an empty finish, never a
        // walk from a relative/empty root.
        guard request.root.hasPrefix("/") else {
            onCompletion(.finished(ProjectSearchOutcome(
                groups: [], totalMatches: 0, truncated: false, filesSearched: 0)))
            return handle
        }
        let maxFileBytes = self.maxFileBytes
        DispatchQueue.global(qos: .userInitiated).async { [handle] in
            let outcome = Self.walk(
                request: request, maxFileBytes: maxFileBytes, handle: handle, onHit: onHit)
            if handle.isCancelled {
                onCompletion(.cancelled)
            } else if let outcome {
                onCompletion(.finished(outcome))
            } else {
                onCompletion(.cancelled)
            }
        }
        return handle
    }

    /// The walk itself; returns nil when cancelled (the caller
    /// maps that to `.cancelled` — a partial outcome is never
    /// reported as finished).
    private static func walk(
        request: ProjectSearchRequest, maxFileBytes: Int,
        handle: LocalSearchHandle, onHit: (ProjectSearchHit) -> Void
    ) -> ProjectSearchOutcome? {
        let rootURL = URL(fileURLWithPath: request.root)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles])
        else {
            return ProjectSearchOutcome(groups: [], totalMatches: 0, truncated: false, filesSearched: 0)
        }
        let builder = EditorFrameBuilder()
        var hitsByPath: [String: (relative: String, hits: [ProjectSearchHit])] = [:]
        var total = 0
        var truncated = false
        var filesSearched = 0

        walkLoop: while let anyURL = enumerator.nextObject() as? URL {
            if handle.isCancelled { return nil }
            if anyURL.hasDirectoryPath {
                if skippedDirectoryNames.contains(anyURL.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            let relative = relativePath(of: anyURL.path, root: request.root)
            if let glob = request.glob, !glob.isEmpty,
               !globMatches(pattern: glob, path: relative) {
                continue
            }
            guard let values = try? anyURL.resourceValues(forKeys: [.fileSizeKey]),
                  let size = values.fileSize, size <= maxFileBytes,
                  let data = try? Data(contentsOf: anyURL),
                  !data.contains(0),
                  let text = String(data: data, encoding: .utf8)
            else { continue }
            filesSearched += 1
            let lines = builder.splitLines(text)
            for (index, line) in lines.enumerated() {
                if handle.isCancelled { return nil }
                guard let matches = try? FindReplaceEngine.findAll(
                    query: request.query, options: request.options, in: line.text)
                else { continue }
                for match in matches {
                    let hit = ProjectSearchHit(
                        filePath: anyURL.path, relativePath: relative,
                        line: index + 1, column: match.column + 1,
                        lineText: line.text, matchRangeInLine: match.range)
                    onHit(hit)
                    hitsByPath[anyURL.path, default: (relative, [])].hits.append(hit)
                    total += 1
                    if total >= request.maxResults {
                        truncated = true
                        break walkLoop
                    }
                }
            }
        }
        if handle.isCancelled { return nil }
        let groups = hitsByPath
            .sorted { $0.value.relative < $1.value.relative }
            .map { ProjectSearchFileGroup(filePath: $0.key, relativePath: $0.value.relative, hits: $0.value.hits) }
        return ProjectSearchOutcome(
            groups: groups, totalMatches: total,
            truncated: truncated, filesSearched: filesSearched)
    }

    private static func relativePath(of path: String, root: String) -> String {
        var trimmedRoot = root
        while trimmedRoot.hasSuffix("/"), trimmedRoot.count > 1 {
            trimmedRoot.removeLast()
        }
        if path.hasPrefix(trimmedRoot + "/") {
            return String(path.dropFirst(trimmedRoot.count + 1))
        }
        return (path as NSString).lastPathComponent
    }
}

// MARK: - Remote transport (pending wire)

/// Remote project search until the kestrel-core SSH client is
/// linked (the same honest seam as `PendingWireExecTransport`,
/// issue #25): builds the host-side `Search` frame through
/// kestrel-capi (`buildRemoteSearchFrame`) so the request is real
/// and inspectable, then reports that delivery lands with the
/// remote-workspace SSH channel (issue #24) instead of faking
/// hits. Never touches the network.
public struct PendingWireSearchTransport: ProjectSearchTransport {
    /// Display name of the selected host, for the message.
    public var hostDisplayName: String
    /// Remote workspace folder the frame would search under.
    public var workspaceRoot: String

    public init(hostDisplayName: String, workspaceRoot: String) {
        self.hostDisplayName = hostDisplayName
        self.workspaceRoot = workspaceRoot
    }

    public func search(
        _ request: ProjectSearchRequest,
        onHit: @escaping (ProjectSearchHit) -> Void,
        onCompletion: @escaping (ProjectSearchCompletion) -> Void
    ) -> ProjectSearchCancellable {
        _ = onHit
        let frameNote: String
        switch buildRemoteSearchFrame(
            root: workspaceRoot, pattern: request.query, options: request.options,
            glob: request.glob, maxResults: request.maxResults)
        {
        case .success(let frame):
            frameNote = "Built the core Search frame #\(frame.id) "
                + "(\(frame.bytes.count) bytes) for \u{201C}\(request.query)\u{201D} "
                + "under \(workspaceRoot); sending it over SSH lands when the "
                + "remote workspace channel is linked."
        case .failure(let error):
            frameNote = "Couldn't build the core Search frame: \(error.message)"
        }
        onCompletion(.failed(
            "Project search on \(hostDisplayName) isn't available yet: "
            + "remote search arrives when the kestrel-core SSH client is "
            + "linked into the app. \(frameNote)"))
        return NullProjectSearchCancellable()
    }
}
