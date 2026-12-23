// Ported from core/crates/search/src/finder.rs
import Foundation
import KestrelProject

public struct FinderConfig: Equatable, Sendable {
    public var openBoost: Int32
    public var recencyBoost: Int32
    public var recencyHalfLifeMs: UInt64
    public var historyCapacity: Int

    public init(
        openBoost: Int32 = 32, recencyBoost: Int32 = 24,
        recencyHalfLifeMs: UInt64 = 24 * 60 * 60 * 1000,
        historyCapacity: Int = 2048
    ) {
        self.openBoost = openBoost
        self.recencyBoost = recencyBoost
        self.recencyHalfLifeMs = recencyHalfLifeMs
        self.historyCapacity = historyCapacity
    }

    public static let `default` = FinderConfig()
}

public struct FinderEntry: Equatable, Sendable {
    public let path: String
    public let display: String
    fileprivate var touch: TouchState
    public var isOpen: Bool { touch.open }
    public var lastAccessMs: UInt64? { touch.lastAccessMs }
}

public struct FinderHit: Equatable, Sendable {
    public let path: String
    public let display: String
    public let score: Int32
    public let fuzzyScore: Int32
    public let boost: Int32
    public let indices: [UInt32]
    public let open: Bool
    public let lastAccessMs: UInt64?
}

public enum FinderEvent: Equatable, Sendable {
    case added(String)
    case removed(String)
    case renamed(from: String, to: String)
}

public struct SyncReport: Equatable, Sendable {
    public var added: Int
    public var removed: Int
    public init(added: Int = 0, removed: Int = 0) {
        self.added = added
        self.removed = removed
    }
}

private struct TouchState: Equatable, Sendable {
    var lastAccessMs: UInt64?
    var accessSeq: UInt64 = 0
    var open: Bool = false
    static let empty = TouchState()
    func merge(_ other: TouchState) -> TouchState {
        TouchState(
            lastAccessMs: [lastAccessMs, other.lastAccessMs].compactMap { $0 }.max(),
            accessSeq: max(accessSeq, other.accessSeq),
            open: open || other.open)
    }
}

public struct FinderIndex {
    public let config: FinderConfig
    private var entries: [FinderEntry] = []
    private var byPath: [String: Int] = [:]
    private var history: [String: TouchState] = [:]
    private var nextAccessSeq: UInt64 = 1

    public init(config: FinderConfig = .default) {
        self.config = config
    }

    public init(config: FinderConfig = .default, capacity: Int) {
        self.config = config
        entries.reserveCapacity(capacity)
        byPath.reserveCapacity(capacity)
    }

    public init(paths: [String], config: FinderConfig = .default) {
        var index = FinderIndex(config: config, capacity: paths.count)
        index.addAll(paths)
        self = index
    }

    /// Builds an index from a worktree scan: files and symlinks only.
    public init(fileTree: FileTree, config: FinderConfig = .default) {
        self.init(config: config)
        _ = syncWithFileTree(fileTree)
    }

    public var len: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var allEntries: [FinderEntry] { entries }
    public var paths: [String] { entries.map { $0.path } }

    public func contains(_ path: String) -> Bool {
        guard let norm = FinderIndex.normalize(path) else { return false }
        return byPath[norm] != nil
    }

    public func entry(_ path: String) -> FinderEntry? {
        guard let norm = FinderIndex.normalize(path), let slot = byPath[norm] else { return nil }
        return entries[slot]
    }

    @discardableResult
    public mutating func add(_ path: String) -> Bool {
        guard let norm = FinderIndex.normalize(path), byPath[norm] == nil else { return false }
        insertEntry(norm, history[norm] ?? .empty)
        return true
    }

    @discardableResult
    public mutating func addAll(_ paths: [String]) -> Int {
        var n = 0
        for p in paths where add(p) { n += 1 }
        return n
    }

    @discardableResult
    public mutating func remove(_ path: String) -> Bool {
        guard let norm = FinderIndex.normalize(path) else { return false }
        guard let touch = removeEntry(norm) else { return false }
        if touch != .empty { historyPut(norm, touch) }
        return true
    }

    @discardableResult
    public mutating func rename(_ from: String, _ to: String) -> Bool {
        guard let fromNorm = FinderIndex.normalize(from), let toNorm = FinderIndex.normalize(to)
        else {
            return false
        }
        if fromNorm == toNorm { return byPath[fromNorm] != nil }
        let fromTouch = removeEntry(fromNorm)
        let wasIndexed = fromTouch != nil
        var merged = fromTouch ?? .empty
        if let t = history.removeValue(forKey: fromNorm) { merged = merged.merge(t) }
        if let t = removeEntry(toNorm) { merged = merged.merge(t) }
        if let t = history[toNorm] { merged = merged.merge(t) }
        insertEntry(toNorm, merged)
        if merged != .empty { historyPut(toNorm, merged) }
        return wasIndexed
    }

    @discardableResult
    public mutating func removeUnder(_ prefix: String) -> Int {
        guard let prefix = FinderIndex.normalize(prefix) else { return 0 }
        let doomed = entries.map { $0.path }.filter { $0 == prefix || $0.hasPrefix(prefix + "/") }
        return doomed.filter { remove($0) }.count
    }

    @discardableResult
    public mutating func renameUnder(_ from: String, _ to: String) -> Int {
        guard let fromNorm = FinderIndex.normalize(from), let toNorm = FinderIndex.normalize(to)
        else {
            return 0
        }
        if fromNorm == toNorm { return 0 }
        let affected = entries.map { $0.path }.filter {
            $0 == fromNorm || $0.hasPrefix(fromNorm + "/")
        }
        var moved = 0
        for old in affected {
            let suffix = old == fromNorm ? "" : String(old.dropFirst(fromNorm.count + 1))
            let newPath = suffix.isEmpty ? toNorm : toNorm + "/" + suffix
            rename(old, newPath)
            if byPath[newPath] != nil { moved += 1 }
        }
        return moved
    }

    @discardableResult
    public mutating func apply(_ event: FinderEvent) -> Bool {
        switch event {
        case .added(let p): return add(p)
        case .removed(let p): return remove(p)
        case .renamed(let from, let to): return rename(from, to)
        }
    }

    public mutating func applyAll(_ events: [FinderEvent]) {
        for e in events { apply(e) }
    }

    @discardableResult
    public mutating func syncWithPaths(_ paths: [String]) -> SyncReport {
        let incoming = Set(paths.compactMap { FinderIndex.normalize($0) })
        let current = entries.map { $0.path }
        var removed = 0
        for p in current where !incoming.contains(p) {
            if remove(p) { removed += 1 }
        }
        var added = 0
        for p in paths where add(p) { added += 1 }
        return SyncReport(added: added, removed: removed)
    }

    public mutating func syncWithFileTree(_ tree: FileTree) -> SyncReport {
        let paths = tree.allEntries
            .filter { $0.kind == .file || $0.kind == .symlink }
            .map { $0.path }
        return syncWithPaths(paths)
    }

    public mutating func clear() {
        entries.removeAll()
        byPath.removeAll()
    }

    @discardableResult
    public mutating func recordAccess(_ path: String) -> Bool {
        recordAccess(path, atMs: FinderIndex.nowMs())
    }

    @discardableResult
    public mutating func recordAccess(_ path: String, atMs: UInt64) -> Bool {
        guard let norm = FinderIndex.normalize(path) else { return false }
        let indexed = byPath[norm] != nil
        let seq = allocSeq()
        var record = history[norm] ?? .empty
        record.lastAccessMs = atMs
        record.accessSeq = seq
        history[norm] = record
        enforceHistoryCapacity()
        if let slot = byPath[norm] {
            entries[slot].touch.lastAccessMs = atMs
            entries[slot].touch.accessSeq = seq
        }
        return indexed
    }

    @discardableResult
    public mutating func setOpen(_ path: String, _ open: Bool) -> Bool {
        setOpen(path, open, atMs: FinderIndex.nowMs())
    }

    @discardableResult
    public mutating func setOpen(_ path: String, _ open: Bool, atMs: UInt64) -> Bool {
        guard let norm = FinderIndex.normalize(path) else { return false }
        let indexed = byPath[norm] != nil
        var record = history[norm] ?? .empty
        if open {
            record.lastAccessMs = atMs
            record.accessSeq = allocSeq()
        }
        record.open = open
        historyPut(norm, record)
        if let slot = byPath[norm] { entries[slot].touch = record }
        return indexed
    }

    public func query(_ query: String, limit: Int) -> [FinderHit] {
        queryAt(query, limit: limit, nowMs: FinderIndex.nowMs())
    }

    public func queryAt(_ query: String, limit: Int, nowMs: UInt64) -> [FinderHit] {
        if limit == 0 || entries.isEmpty { return [] }
        let displays = entries.map { $0.display }
        let scores = fuzzyBatchScores(query, displays)
        struct Ranking {
            var combined: Int32
            var fuzzy: Int32
            var boost: Int32
            var seq: UInt64
            var display: String
            var slot: Int
        }
        var survivors: [Ranking] = []
        survivors.reserveCapacity(limit)
        for (slot, entry) in entries.enumerated() {
            guard let fuzzy = scores[slot] else { continue }
            let boost = FinderIndex.boost(for: entry.touch, config: config, nowMs: nowMs)
            let combined = fuzzy.addingReportingOverflow(boost).overflow ? Int32.max : fuzzy + boost
            let cand = Ranking(
                combined: combined, fuzzy: fuzzy, boost: boost, seq: entry.touch.accessSeq,
                display: entry.display, slot: slot)
            survivors.append(cand)
        }
        survivors.sort { a, b in
            if a.combined != b.combined { return a.combined > b.combined }
            if a.seq != b.seq { return a.seq > b.seq }
            if a.display != b.display { return a.display < b.display }
            return a.slot < b.slot
        }
        return survivors.prefix(limit).map { hit in
            let e = entries[hit.slot]
            let indices = fuzzyMatch(query, e.display)?.indices ?? []
            return FinderHit(
                path: e.path, display: e.display, score: hit.combined,
                fuzzyScore: hit.fuzzy, boost: hit.boost, indices: indices,
                open: e.touch.open, lastAccessMs: e.touch.lastAccessMs)
        }
    }

    private mutating func allocSeq() -> UInt64 {
        let s = nextAccessSeq
        nextAccessSeq = nextAccessSeq == .max ? .max : nextAccessSeq + 1
        return s
    }

    private mutating func insertEntry(_ path: String, _ touch: TouchState) {
        let slot = entries.count
        byPath[path] = slot
        entries.append(FinderEntry(path: path, display: path, touch: touch))
    }

    private mutating func removeEntry(_ norm: String) -> TouchState? {
        guard let slot = byPath.removeValue(forKey: norm) else { return nil }
        let removed = entries.swapRemove(slot)
        if slot < entries.count { byPath[entries[slot].path] = slot }
        return removed.touch
    }

    private mutating func historyPut(_ path: String, _ touch: TouchState) {
        if config.historyCapacity == 0 { return }
        history[path] = touch
        enforceHistoryCapacity()
    }

    private mutating func enforceHistoryCapacity() {
        while history.count > config.historyCapacity {
            guard let oldest = history.min(by: { $0.value.accessSeq < $1.value.accessSeq })?.key
            else { break }
            history.removeValue(forKey: oldest)
        }
    }

    private static func boost(for touch: TouchState, config: FinderConfig, nowMs: UInt64) -> Int32 {
        var boost: Int64 = 0
        if touch.open { boost += Int64(config.openBoost) }
        if config.recencyBoost != 0, let at = touch.lastAccessMs {
            let halfLife = max(config.recencyHalfLifeMs, 1)
            let age = nowMs > at ? nowMs - at : 0
            if age < halfLife.multipliedReportingOverflow(by: 64).partialValue
                || halfLife > UInt64.max / 64
            {
                let decay = pow(0.5, Double(age) / Double(halfLife))
                boost += Int64(Double(config.recencyBoost) * decay)
            }
        }
        return Int32(max(Int64(Int32.min), min(Int64(Int32.max), boost)))
    }

    /// Lexically normalized path, or nil for root/escaping paths.
    static func normalize(_ path: String) -> String? {
        if path.isEmpty { return nil }
        var absolute = false
        var parts: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            let comp = String(raw)
            if comp == "." { continue }
            if comp == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if absolute {
                    continue
                } else {
                    return nil
                }
            } else {
                parts.append(comp)
            }
        }
        if path.hasPrefix("/") { absolute = true }
        if absolute {
            if parts.isEmpty { return nil }
            return "/" + parts.joined(separator: "/")
        }
        if parts.isEmpty { return nil }
        return parts.joined(separator: "/")
    }

    static func nowMs() -> UInt64 {
        let t = Date().timeIntervalSince1970
        return t <= 0 ? 0 : UInt64(t * 1000)
    }
}

extension Array {
    fileprivate mutating func swapRemove(_ index: Int) -> Element {
        if index == count - 1 { return removeLast() }
        let last = removeLast()
        let removed = self[index]
        self[index] = last
        return removed
    }
}
