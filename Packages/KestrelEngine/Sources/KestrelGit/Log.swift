// Paged commit log and per-file history. Ported from
// core/crates/git/src/log.rs.
import Foundation
import KestrelSupport

public func firstSeven(_ id: String) -> String {
    String(id.prefix(7))
}

private func rustLines(_ message: String) -> [String] {
    if message.isEmpty { return [] }
    var parts = message.components(separatedBy: "\n")
    if message.hasSuffix("\n") {
        parts.removeLast()
    }
    return parts.map { line in
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }
}

private func shortIdFor(_ oid: String, repository: Repository) -> String {
    let config = repository.configValues()
    if let raw = config["core.abbrev"], let value = Int(raw), value >= 4 {
        return String(oid.prefix(value))
    }
    return firstSeven(oid)
}

private struct LogHeapEntry {
    var id: String
    var time: Int64
    var seq: Int
}

private struct LogMinHeapless {
    // Comparator: newer time first, then earlier insertion order.
    static func before(_ a: LogHeapEntry, _ b: LogHeapEntry) -> Bool {
        if a.time != b.time { return a.time > b.time }
        return a.seq < b.seq
    }
}

private struct LogHeap {
    private var items: [LogHeapEntry] = []

    var isEmpty: Bool { items.isEmpty }

    mutating func push(_ entry: LogHeapEntry) {
        items.append(entry)
        var i = items.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            if LogMinHeapless.before(items[i], items[parent]) {
                items.swapAt(i, parent)
                i = parent
            } else {
                break
            }
        }
    }

    mutating func pop() -> LogHeapEntry? {
        guard !items.isEmpty else { return nil }
        if items.count == 1 { return items.removeLast() }
        let top = items[0]
        items[0] = items.removeLast()
        var i = 0
        while true {
            let left = 2 * i + 1
            let right = left + 1
            var best = i
            if left < items.count && LogMinHeapless.before(items[left], items[best]) { best = left }
            if right < items.count && LogMinHeapless.before(items[right], items[best]) { best = right }
            if best == i { break }
            items.swapAt(i, best)
            i = best
        }
        return top
    }
}

extension Repository {
    public func log(_ options: LogOptions = LogOptions()) throws -> [CommitInfo] {
        try logCancellable(options, cancel: CancelToken())
    }

    public func logCancellable(
        _ options: LogOptions = LogOptions(),
        cancel: CancelToken
    ) throws -> [CommitInfo] {
        let head: String?
        do {
            head = try headCommitOid()
        } catch {
            head = nil
        }
        guard let head else { return [] }
        return try collectLog(tip: head, options: options, cancel: cancel, pathFilter: nil)
    }

    public func logFrom(
        _ rev: String,
        options: LogOptions = LogOptions()
    ) throws -> [CommitInfo] {
        try logFromCancellable(rev, options: options, cancel: CancelToken())
    }

    public func logFromCancellable(
        _ rev: String,
        options: LogOptions = LogOptions(),
        cancel: CancelToken
    ) throws -> [CommitInfo] {
        let tip = try resolveCommit(rev)
        return try collectLog(tip: tip, options: options, cancel: cancel, pathFilter: nil)
    }

    public func fileHistory(
        _ path: String,
        rev: String = "HEAD",
        options: LogOptions = LogOptions()
    ) throws -> [CommitInfo] {
        try fileHistoryCancellable(path, rev: rev, options: options, cancel: CancelToken())
    }

    public func fileHistoryCancellable(
        _ path: String,
        rev: String = "HEAD",
        options: LogOptions = LogOptions(),
        cancel: CancelToken
    ) throws -> [CommitInfo] {
        let tip = try resolveCommit(rev)
        return try collectLog(tip: tip, options: options, cancel: cancel, pathFilter: path)
    }

    private func loadCommitForLog(
        _ oid: String,
        cache: inout [String: DecodedCommit]
    ) throws -> DecodedCommit {
        if let cached = cache[oid] { return cached }
        let object: GitObject
        do {
            object = try objectStore.readObject(oid)
        } catch {
            throw GitError.walk("commit \(oid): \(error)")
        }
        guard object.type == "commit" else {
            throw GitError.walk("object \(oid) is a \(object.type), not a commit")
        }
        let decoded = try decodeCommit(oid: oid, data: object.data)
        cache[oid] = decoded
        return decoded
    }

    private func blobOidAt(
        commit: String,
        path: String,
        commitCache: inout [String: DecodedCommit]
    ) throws -> String? {
        let decoded = try loadCommitForLog(commit, cache: &commitCache)
        var currentTree = decoded.treeOid
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if parts.isEmpty { return nil }
        for (index, part) in parts.enumerated() {
            let entries: [GitTreeEntry]
            do {
                entries = try objectStore.readTree(currentTree)
            } catch {
                throw GitError.object("tree \(currentTree): \(error)")
            }
            let partBytes = Array(part.utf8)
            guard let entry = entries.first(where: { $0.nameBytes == partBytes }) else {
                return nil
            }
            if index == parts.count - 1 { return entry.oidHex }
            if (entry.mode & 0o170000) != 0o040000 { return nil }
            currentTree = entry.oidHex
        }
        return nil
    }

    private func collectLog(
        tip: String,
        options: LogOptions,
        cancel: CancelToken,
        pathFilter: String?
    ) throws -> [CommitInfo] {
        var cache: [String: DecodedCommit] = [:]
        let tipCommit = try loadCommitForLog(tip, cache: &cache)
        var heap = LogHeap()
        var queued = Set<String>([tip])
        var seq = 0
        heap.push(LogHeapEntry(id: tip, time: tipCommit.committerTimeSeconds, seq: seq))
        seq += 1

        var out: [CommitInfo] = []
        var skipped = 0
        while let item = heap.pop() {
            try cancel.check()
            let decoded = try loadCommitForLog(item.id, cache: &cache)

            for parent in decoded.parents where !queued.contains(parent) {
                queued.insert(parent)
                let parentCommit = try loadCommitForLog(parent, cache: &cache)
                heap.push(LogHeapEntry(
                    id: parent, time: parentCommit.committerTimeSeconds, seq: seq))
                seq += 1
            }

            if let path = pathFilter {
                let current = try blobOidAt(commit: item.id, path: path, commitCache: &cache)
                let parentOid: String?
                if let firstParent = decoded.parents.first {
                    parentOid = try blobOidAt(
                        commit: firstParent, path: path, commitCache: &cache)
                } else {
                    parentOid = nil
                }
                if current == parentOid { continue }
            }

            if skipped < options.skip {
                skipped += 1
                continue
            }
            if out.count >= options.limit { break }

            let lines = rustLines(decoded.message)
            let summary = trimEndWhitespace(lines.first ?? "")
            let body = trimWhitespace(lines.dropFirst().joined(separator: "\n"))
            let authorTime = Int64(decoded.authorTime
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .first ?? "") ?? 0
            out.append(CommitInfo(
                id: item.id,
                shortId: shortIdFor(item.id, repository: self),
                summary: summary,
                body: body,
                authorName: decoded.author.name,
                authorEmail: decoded.author.email,
                authorTime: authorTime,
                parents: decoded.parents))
        }
        return out
    }
}
