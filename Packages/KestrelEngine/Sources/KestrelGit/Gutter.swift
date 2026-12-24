// Live diff gutter tied to open buffers, debounced/versioned updates and
// background worker. Ported from core/crates/git/src/gutter.rs.
import Foundation

public let defaultGutterDebounce: TimeInterval = 0.120

public enum BaseSource: String, Equatable, Sendable {
    case index
    case head
}

public struct GutterUpdate: Equatable, Sendable {
    public var version: UInt64
    public var hunks: [Hunk]

    public init(version: UInt64, hunks: [Hunk]) {
        self.version = version
        self.hunks = hunks
    }
}

public struct HunkPreview: Equatable, Sendable {
    public var mark: GutterMark
    public var oldLines: [String]
    public var newLines: [String]

    public init(mark: GutterMark, oldLines: [String], newLines: [String]) {
        self.mark = mark
        self.oldLines = oldLines
        self.newLines = newLines
    }
}

private func markPriority(_ mark: GutterMark) -> UInt8 {
    switch mark {
    case .deleted: return 1
    case .added: return 2
    case .modified: return 3
    }
}

public struct BufferGutter: Sendable {
    private var filePath: String
    private var baseSource: BaseSource
    private var differ: LineDiffer
    private var debounce: TimeInterval
    private var lastText: String?
    private var lastVersion: UInt64
    private var appliedVersionCount: UInt64
    private var pending: (text: String, version: UInt64, requestedAt: TimeInterval)?
    private var requestedVersion: UInt64
    private var hasApplied: Bool

    public init(path: String, source: BaseSource, baseText: String) {
        self.filePath = path
        self.baseSource = source
        self.differ = LineDiffer(baseText: baseText)
        self.debounce = defaultGutterDebounce
        self.lastText = nil
        self.lastVersion = 0
        self.appliedVersionCount = 0
        self.pending = nil
        self.requestedVersion = 0
        self.hasApplied = false
    }

    public func withDebounce(_ debounce: TimeInterval) -> BufferGutter {
        var copy = self
        copy.debounce = debounce
        return copy
    }

    public var path: String { filePath }
    public var source: BaseSource { baseSource }
    public var baseText: String { differ.baseText }
    public var hunks: [Hunk] { differ.hunks }
    public var appliedVersionValue: UInt64 { appliedVersionCount }
    public func appliedVersion() -> UInt64 { appliedVersionCount }

    public static var currentTime: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    public mutating func requestUpdate(_ text: String, version: UInt64, now: TimeInterval) -> Bool {
        if version <= appliedVersionCount || version < requestedVersion { return false }
        requestedVersion = version
        pending = (text, version, now)
        return true
    }

    public mutating func poll(now: TimeInterval) -> GutterUpdate? {
        guard let item = pending else { return nil }
        if now - item.requestedAt < debounce {
            pending = item
            return nil
        }
        pending = nil
        return apply(item.text, version: item.version)
    }

    public mutating func updateImmediate(_ text: String, version: UInt64) -> [Hunk] {
        if version > appliedVersionCount {
            _ = apply(text, version: version)
        }
        return differ.hunks
    }

    public mutating func reloadBase(_ baseText: String) -> GutterUpdate? {
        differ.setBase(baseText)
        guard let text = lastText else { return nil }
        let version = lastVersion
        return apply(text, version: version)
    }

    private mutating func apply(_ text: String, version: UInt64) -> GutterUpdate {
        if hasApplied {
            let previous = lastText ?? ""
            let oldLines = splitLines(previous)
            let newLines = splitLines(text)
            let window = changedSpan(old: oldLines, new: newLines)
            _ = differ.rediffLines(newLines, window: window)
        } else {
            _ = differ.diff(text)
        }
        hasApplied = true
        lastText = text
        lastVersion = version
        appliedVersionCount = version
        pending = nil
        return GutterUpdate(version: version, hunks: differ.hunks)
    }

    public func markAt(_ line: Int, newLineCount: Int) -> GutterMark? {
        var best: GutterMark?
        for hunk in differ.hunks where hunk.gutterLine(newLineCount: newLineCount) == line {
            let mark = hunk.mark()
            if best == nil || markPriority(mark) > markPriority(best!) {
                best = mark
            }
        }
        return best
    }

    public func marksInRange(_ range: Range<Int>, newLineCount: Int) -> [(Int, GutterMark)] {
        var lines: [Int] = []
        let upper = min(range.upperBound, newLineCount)
        for hunk in differ.hunks {
            if let line = hunk.gutterLine(newLineCount: newLineCount),
                line >= range.lowerBound, line < upper
            {
                lines.append(line)
            }
        }
        lines.sort()
        var deduped: [Int] = []
        for line in lines where deduped.last != line { deduped.append(line) }
        return deduped.compactMap { line in
            markAt(line, newLineCount: newLineCount).map { (line, $0) }
        }
    }

    public func nextHunk(fromLine: Int, newLineCount: Int) -> Int? {
        let hunks = differ.hunks
        if hunks.isEmpty || newLineCount == 0 { return nil }
        for (index, hunk) in hunks.enumerated() {
            if let line = hunk.gutterLine(newLineCount: newLineCount), line > fromLine {
                return index
            }
        }
        return 0
    }

    public func prevHunk(fromLine: Int, newLineCount: Int) -> Int? {
        let hunks = differ.hunks
        if hunks.isEmpty || newLineCount == 0 { return nil }
        var index = hunks.count - 1
        while index >= 0 {
            if let line = hunks[index].gutterLine(newLineCount: newLineCount), line < fromLine {
                return index
            }
            index -= 1
        }
        return hunks.count - 1
    }

    public func hunkAtLine(_ line: Int, newLineCount: Int) -> Int? {
        differ.hunks.firstIndex { $0.gutterLine(newLineCount: newLineCount) == line }
    }

    public func hunkPreview(_ index: Int) -> HunkPreview? {
        guard index >= 0, index < differ.hunks.count else { return nil }
        guard let live = lastText else { return nil }
        let hunk = differ.hunks[index]
        let baseLines = splitLines(differ.baseText)
        let liveLines = splitLines(live)
        let oldLines = sliceLines(baseLines, hunk.oldRange)
        let newLines = sliceLines(liveLines, hunk.newRange)
        return HunkPreview(mark: hunk.mark(), oldLines: oldLines, newLines: newLines)
    }
}

private func sliceLines(_ lines: [String], _ range: Range<Int>) -> [String] {
    let start = min(max(0, range.lowerBound), lines.count)
    let end = min(max(start, range.upperBound), lines.count)
    return Array(lines[start..<end])
}

// MARK: - Background gutter worker

public final class GutterTask: @unchecked Sendable {
    private let worker: GutterWorker
    private let lock = NSLock()
    private var lastSeenVersion: UInt64 = 0

    init(repository: Repository, path: String, source: BaseSource, debounce: TimeInterval) {
        self.worker = GutterWorker(
            repository: repository, path: path, source: source, debounce: debounce)
        self.worker.start()
    }

    public func submit(_ text: String, version: UInt64) -> Bool {
        worker.submit(text, version: version)
    }

    public func requestBaseReload() -> Bool {
        worker.requestBaseReload()
    }

    public func poll() -> GutterUpdate? {
        guard let candidate = worker.takeLatestUpdate() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if candidate.version < lastSeenVersion { return nil }
        lastSeenVersion = candidate.version
        return candidate
    }

    public func join() {
        worker.join()
    }

    deinit {
        worker.cancel()
    }
}

private final class GutterWorker: @unchecked Sendable {
    private let repository: Repository
    private let path: String
    private let source: BaseSource
    private let debounce: TimeInterval
    private let condition = NSCondition()
    private var pendingUpdates: [(text: String, version: UInt64)] = []
    private var pendingReload = false
    private var readyUpdates: [GutterUpdate] = []
    private var cancelled = false
    private var requestsClosed = false
    private var finished = false
    private var thread: Thread?

    init(repository: Repository, path: String, source: BaseSource, debounce: TimeInterval) {
        self.repository = repository
        self.path = path
        self.source = source
        self.debounce = debounce
    }

    func start() {
        let t = Thread { [self] in runLoop() }
        thread = t
        t.start()
    }

    func submit(_ text: String, version: UInt64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if requestsClosed || cancelled { return false }
        pendingUpdates.append((text, version))
        condition.broadcast()
        return true
    }

    func requestBaseReload() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if requestsClosed || cancelled { return false }
        pendingReload = true
        condition.broadcast()
        return true
    }

    func takeLatestUpdate() -> GutterUpdate? {
        condition.lock()
        defer { condition.unlock() }
        guard !readyUpdates.isEmpty else { return nil }
        var latest: GutterUpdate?
        while !readyUpdates.isEmpty {
            let update = readyUpdates.removeFirst()
            if latest == nil || update.version >= latest!.version {
                latest = update
            }
        }
        return latest
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    func join() {
        condition.lock()
        cancelled = true
        requestsClosed = true
        condition.broadcast()
        while !finished {
            condition.wait(until: Date().addingTimeInterval(0.005))
        }
        condition.unlock()
    }

    private func runLoop() {
        var gutter: BufferGutter?
        do {
            let base = try repository.loadBaseText(path, source) ?? ""
            gutter = BufferGutter(
                path: path, source: source, baseText: base
            ).withDebounce(debounce)
        } catch {
            gutter = nil
        }
        if gutter == nil {
            condition.lock()
            requestsClosed = true
            finished = true
            condition.broadcast()
            condition.unlock()
            return
        }
        while true {
            condition.lock()
            if cancelled || requestsClosed {
                finished = true
                condition.broadcast()
                condition.unlock()
                return
            }
            let updates = pendingUpdates
            pendingUpdates.removeAll()
            let reload = pendingReload
            pendingReload = false
            condition.unlock()

            if reload {
                do {
                    let base = try repository.loadBaseText(path, source) ?? ""
                    if let update = gutter?.reloadBase(base) {
                        condition.lock()
                        readyUpdates.append(update)
                        condition.broadcast()
                        condition.unlock()
                    }
                } catch {}
            }
            for item in updates {
                _ = gutter?.requestUpdate(
                    item.text, version: item.version, now: BufferGutter.currentTime)
            }
            if let update = gutter?.poll(now: BufferGutter.currentTime) {
                condition.lock()
                readyUpdates.append(update)
                condition.broadcast()
                condition.unlock()
            }

            condition.lock()
            if !cancelled && !requestsClosed && pendingUpdates.isEmpty && !pendingReload {
                _ = condition.wait(until: Date().addingTimeInterval(0.002))
            }
            condition.unlock()
        }
    }
}

// MARK: - Repository gutter entry points (gutter.rs)

extension Repository {
    /// Load the base text for `path` from the index or HEAD. Returns nil
    /// when the path has no base blob (untracked, deleted, gitlink).
    public func loadBaseText(_ path: String, _ source: BaseSource = .index) throws -> String? {
        let oid: String?
        switch source {
        case .index:
            let index = try loadIndexState()
            let wanted = Array(path.utf8)
            var found: String? = nil
            for entry in index.entries where entry.pathBytes == wanted {
                if entry.mode == 0o160000 { return nil }
                found = entry.oidHex
                break
            }
            oid = found
        case .head:
            guard let head = try headCommitOid() else {
                throw GitError.headId("HEAD does not point at a commit")
            }
            _ = head
            guard let entry = try headEntry(path) else { return nil }
            oid = entry.oid
        }
        guard let oid else { return nil }
        let object: GitObject
        do {
            object = try objectStore.readObject(oid)
        } catch {
            throw GitError.object("\(error)")
        }
        if object.type != "blob" { return nil }
        return String(decoding: object.data, as: UTF8.self)
    }

    public func loadBaseText(path: String, source: BaseSource) throws -> String? {
        try loadBaseText(path, source)
    }

    /// Open a BufferGutter for `path`, loading its base text once.
    public func gutterFor(_ path: String, _ source: BaseSource = .index) throws -> BufferGutter {
        let base = try loadBaseText(path, source) ?? ""
        return BufferGutter(path: path, source: source, baseText: base)
    }

    public func gutterFor(path: String, source: BaseSource) throws -> BufferGutter {
        try gutterFor(path, source)
    }

    /// Spawn a background gutter worker for `path`.
    public func spawnGutter(
        _ path: String,
        _ source: BaseSource = .index,
        debounce: TimeInterval = defaultGutterDebounce
    ) throws -> GutterTask {
        GutterTask(repository: self, path: path, source: source, debounce: debounce)
    }

    public func spawnGutter(
        path: String,
        source: BaseSource,
        debounce: TimeInterval = defaultGutterDebounce
    ) throws -> GutterTask {
        try spawnGutter(path, source, debounce: debounce)
    }
}
