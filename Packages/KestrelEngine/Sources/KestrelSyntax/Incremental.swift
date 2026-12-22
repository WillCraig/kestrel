// Incremental reparse and highlight maintenance while typing.
import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

/// A cloneable cancellation flag shared between foreground and background.
public final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    /// A fresh handle sharing this flag (same as assigning `self`).
    public func clone() -> CancellationToken { self }

    /// Cancels all work sharing this token. Idempotent.
    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    /// Whether `cancel()` has been called on this token or a clone of it.
    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// One buffer edit in byte coordinates: `range` of the old source was
/// replaced by `inserted` bytes.
public struct ByteEdit: Equatable {
    public var range: Range<Int>
    public var inserted: [UInt8]

    public init(range: Range<Int>, inserted: [UInt8]) {
        self.range = range
        self.inserted = inserted
    }

    /// Builds the byte edit for a char-range replacement on `oldSource`.
    public static func fromCharEdit(
        oldSource: [UInt8],
        charRange: Range<Int>,
        inserted: [UInt8]
    ) -> ByteEdit {
        let text = String(decoding: oldSource, as: UTF8.self)
        var byteOffsets: [Int] = []
        var offset = 0
        for scalar in text.unicodeScalars {
            byteOffsets.append(offset)
            offset += UTF8.width(scalar)
        }
        let total = offset
        func charToByte(_ charOffset: Int) -> Int {
            if charOffset < 0 { return 0 }
            if charOffset < byteOffsets.count { return byteOffsets[charOffset] }
            return total
        }
        let startByte = charToByte(charRange.lowerBound)
        var endByte = charToByte(charRange.upperBound)
        if endByte < startByte { endByte = startByte }
        return ByteEdit(range: startByte..<endByte, inserted: inserted)
    }

    /// Length change this edit causes, in bytes (may be negative).
    public func deltaLen(_ oldLen: Int) -> Int {
        let clamped = clampedRange(oldLen)
        return inserted.count - clamped.count
    }

    /// The replaced range clamped to an old source of `oldLen` bytes.
    public func clampedRange(_ oldLen: Int) -> Range<Int> {
        let start = max(0, min(range.lowerBound, oldLen))
        let end = max(start, min(range.upperBound, oldLen))
        return start..<end
    }

    /// The range this edit occupies in the new source.
    public func newRange(_ oldLen: Int) -> Range<Int> {
        let start = clampedRange(oldLen).lowerBound
        return start..<(start + inserted.count)
    }

    /// Applies this edit to `oldSource`, returning the new source.
    public func applyTo(_ oldSource: [UInt8]) -> [UInt8] {
        let clamped = clampedRange(oldSource.count)
        var out: [UInt8] = []
        out.reserveCapacity(oldSource.count - clamped.count + inserted.count)
        out.append(contentsOf: oldSource[..<clamped.lowerBound])
        out.append(contentsOf: inserted)
        out.append(contentsOf: oldSource[clamped.upperBound...])
        return out
    }

    /// The tree-sitter `InputEdit` for this edit against `oldSource`.
    public func inputEdit(_ oldSource: [UInt8]) -> TSInputEdit {
        let clamped = clampedRange(oldSource.count)
        let startPosition = pointAt(oldSource, clamped.lowerBound)
        let oldEndPosition = pointAt(oldSource, clamped.upperBound)
        let newEndPosition = advancePoint(startPosition, inserted)
        return TSInputEdit(
            startByte: clamped.lowerBound,
            oldEndByte: clamped.upperBound,
            newEndByte: clamped.lowerBound + inserted.count,
            startPoint: startPosition,
            oldEndPoint: oldEndPosition,
            newEndPoint: newEndPosition
        )
    }
}

/// Sorted, disjoint highlight spans plus byte ranges known highlighted.
public struct HighlightCache: Equatable {
    public private(set) var spans: [HighlightSpan] = []
    public private(set) var covered: [Range<Int>] = []

    public init() {}

    public mutating func clear() {
        spans.removeAll()
        covered.removeAll()
    }

    public var isEmpty: Bool { spans.isEmpty }
    public var count: Int { spans.count }
    public var all: [HighlightSpan] { spans }
    public var coveredRanges: [Range<Int>] { covered }

    public func covers(_ range: Range<Int>) -> Bool {
        if range.isEmpty { return true }
        return covered.contains { $0.lowerBound <= range.lowerBound && range.upperBound <= $0.upperBound }
    }

    public func uncovered(_ range: Range<Int>) -> [Range<Int>] {
        var gaps: [Range<Int>] = []
        var cursor = range.lowerBound
        for interval in covered {
            if interval.upperBound <= cursor { continue }
            if interval.lowerBound >= range.upperBound { break }
            if interval.lowerBound > cursor {
                gaps.append(cursor..<min(interval.lowerBound, range.upperBound))
            }
            cursor = max(cursor, interval.upperBound)
            if cursor >= range.upperBound { return gaps }
        }
        if cursor < range.upperBound {
            gaps.append(cursor..<range.upperBound)
        }
        return gaps
    }

    public func spansIn(_ range: Range<Int>) -> [HighlightSpan] {
        var out: [HighlightSpan] = []
        for span in spans {
            if span.endByte <= range.lowerBound { continue }
            if span.startByte >= range.upperBound { break }
            out.append(
                HighlightSpan(
                    startByte: max(span.startByte, range.lowerBound),
                    endByte: min(span.endByte, range.upperBound),
                    scope: span.scope
                )
            )
        }
        return out
    }

    public mutating func addCoverage(_ range: Range<Int>) {
        if range.isEmpty { return }
        var merged: [Range<Int>] = []
        merged.reserveCapacity(covered.count + 1)
        var start = range.lowerBound
        var end = range.upperBound
        var placed = false
        for interval in covered {
            if interval.upperBound < start {
                merged.append(interval)
            } else if end < interval.lowerBound {
                if !placed {
                    merged.append(start..<end)
                    placed = true
                }
                merged.append(interval)
            } else {
                start = min(start, interval.lowerBound)
                end = max(end, interval.upperBound)
            }
        }
        if !placed {
            merged.append(start..<end)
        }
        covered = merged
    }

    public mutating func insertSpans(_ newSpans: [HighlightSpan]) {
        if newSpans.isEmpty { return }
        var kept: [HighlightSpan] = []
        kept.reserveCapacity(spans.count)
        for span in spans {
            var pieces = [span]
            for newSpan in newSpans {
                var next: [HighlightSpan] = []
                for piece in pieces {
                    if piece.endByte <= newSpan.startByte || newSpan.endByte <= piece.startByte {
                        next.append(piece)
                        continue
                    }
                    if piece.startByte < newSpan.startByte {
                        next.append(HighlightSpan(startByte: piece.startByte, endByte: newSpan.startByte, scope: piece.scope))
                    }
                    if newSpan.endByte < piece.endByte {
                        next.append(HighlightSpan(startByte: newSpan.endByte, endByte: piece.endByte, scope: piece.scope))
                    }
                }
                pieces = next
                if pieces.isEmpty { break }
            }
            kept.append(contentsOf: pieces)
        }
        kept.append(contentsOf: newSpans)
        kept.sort { ($0.startByte, $0.endByte) < ($1.startByte, $1.endByte) }
        var merged: [HighlightSpan] = []
        merged.reserveCapacity(kept.count)
        for span in kept {
            if var last = merged.last, last.scope == span.scope, last.endByte == span.startByte {
                last.endByte = span.endByte
                merged[merged.count - 1] = last
                continue
            }
            merged.append(span)
        }
        spans = merged
    }

    public mutating func invalidateForEdit(oldRange: Range<Int>, insertedLen: Int) {
        let delta = insertedLen - oldRange.count
        var dropped: [Range<Int>] = []
        var kept: [HighlightSpan] = []
        kept.reserveCapacity(spans.count)
        for var span in spans {
            if span.startByte > oldRange.upperBound || span.endByte < oldRange.lowerBound {
                if span.startByte >= oldRange.upperBound {
                    span.startByte = max(0, span.startByte + delta)
                    span.endByte = max(0, span.endByte + delta)
                }
                kept.append(span)
            } else {
                dropped.append(span.startByte..<span.endByte)
            }
        }
        spans = kept
        var newCovered: [Range<Int>] = []
        for interval in covered {
            if interval.upperBound <= oldRange.lowerBound {
                newCovered.append(interval)
                continue
            }
            if interval.lowerBound < oldRange.lowerBound {
                newCovered.append(interval.lowerBound..<oldRange.lowerBound)
            }
            if interval.upperBound > oldRange.upperBound {
                let start = max(0, oldRange.upperBound + delta)
                let end = max(0, interval.upperBound + delta)
                if start < end {
                    newCovered.append(start..<end)
                }
            }
        }
        covered = newCovered
        for extent in dropped {
            let beforeEnd = min(extent.upperBound, oldRange.lowerBound)
            if extent.lowerBound < beforeEnd {
                covered = subtractRange(covered, extent.lowerBound..<beforeEnd)
            }
            let afterStart = max(0, max(extent.lowerBound, oldRange.upperBound) + delta)
            let afterEnd = max(0, extent.upperBound + delta)
            if afterStart < afterEnd {
                covered = subtractRange(covered, afterStart..<afterEnd)
            }
        }
    }

    public mutating func invalidateRanges(_ ranges: [Range<Int>]) {
        if ranges.isEmpty { return }
        func hits(_ start: Int, _ end: Int) -> Bool {
            ranges.contains { start <= $0.upperBound && $0.lowerBound <= end }
        }
        var dropped: [Range<Int>] = []
        var kept: [HighlightSpan] = []
        for span in spans {
            if hits(span.startByte, span.endByte) {
                dropped.append(span.startByte..<span.endByte)
            } else {
                kept.append(span)
            }
        }
        spans = kept
        var newCovered: [Range<Int>] = []
        for interval in covered {
            var pieces = [interval]
            for range in ranges {
                var next: [Range<Int>] = []
                for piece in pieces {
                    if piece.upperBound <= range.lowerBound || range.upperBound <= piece.lowerBound {
                        next.append(piece)
                        continue
                    }
                    if piece.lowerBound < range.lowerBound {
                        next.append(piece.lowerBound..<range.lowerBound)
                    }
                    if range.upperBound < piece.upperBound {
                        next.append(range.upperBound..<piece.upperBound)
                    }
                }
                pieces = next
                if pieces.isEmpty { break }
            }
            newCovered.append(contentsOf: pieces)
        }
        covered = newCovered
        for extent in dropped {
            covered = subtractRange(covered, extent)
        }
    }
}

private func subtractRange(_ intervals: [Range<Int>], _ cut: Range<Int>) -> [Range<Int>] {
    var out: [Range<Int>] = []
    out.reserveCapacity(intervals.count)
    for interval in intervals {
        if cut.upperBound <= interval.lowerBound || interval.upperBound <= cut.lowerBound {
            out.append(interval)
            continue
        }
        if interval.lowerBound < cut.lowerBound {
            out.append(interval.lowerBound..<cut.lowerBound)
        }
        if cut.upperBound < interval.upperBound {
            out.append(cut.upperBound..<interval.upperBound)
        }
    }
    return out
}

/// A unit of background reparse work produced by `IncrementalSession.applyEdit`.
public struct ReparseJob {
    let oldTree: SyntaxTree?
    public let source: [UInt8]
    public let baseVersion: UInt64
    public let targetVersion: UInt64
    public let epoch: UInt64
    public let viewport: Range<Int>?
    public var timeout: Duration?
    public var exactChangedRanges: Bool

    init(
        oldTree: SyntaxTree?,
        source: [UInt8],
        baseVersion: UInt64,
        targetVersion: UInt64,
        epoch: UInt64,
        viewport: Range<Int>?,
        timeout: Duration?,
        exactChangedRanges: Bool
    ) {
        self.oldTree = oldTree
        self.source = source
        self.baseVersion = baseVersion
        self.targetVersion = targetVersion
        self.epoch = epoch
        self.viewport = viewport
        self.timeout = timeout
        self.exactChangedRanges = exactChangedRanges
    }

    public func withTimeout(_ timeout: Duration) -> ReparseJob {
        var copy = self
        copy.timeout = timeout
        return copy
    }

    public func withExactChangedRanges(_ exact: Bool) -> ReparseJob {
        var copy = self
        copy.exactChangedRanges = exact
        return copy
    }

    /// Runs the reparse, honoruing token cancellation and optional deadline.
    public func run(
        parser: Parser,
        highlighter: Highlighter,
        token: CancellationToken
    ) -> ReparseResult? {
        if token.isCancelled { return nil }
        let deadline: Double?
        if let timeout {
            let seconds = Double(timeout.components.seconds)
                + Double(timeout.components.attoseconds) / 1_000_000_000_000_000_000
            deadline = ProcessInfo.processInfo.systemUptime + seconds
        } else {
            deadline = nil
        }
        let shouldContinue: () -> Bool = {
            if token.isCancelled { return false }
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { return false }
            return true
        }
        let fellBackFullParse: Bool
        if let oldTree {
            fellBackFullParse = oldTree.hasError || oldTree.hasMissing
        } else {
            fellBackFullParse = true
        }
        guard let tree = try? parser.parseCancellable(
            source,
            oldTree: oldTree,
            shouldContinue: shouldContinue
        ) else {
            return nil
        }
        let changedRanges: [Range<Int>]
        if let oldTree, exactChangedRanges {
            changedRanges = oldTree.changedRanges(tree)
        } else {
            changedRanges = [0..<source.count]
        }
        let viewportSpans = viewport.map { highlighter.highlight(tree, source, $0) }
        return ReparseResult(
            tree: tree,
            source: source,
            baseVersion: baseVersion,
            targetVersion: targetVersion,
            epoch: epoch,
            changedRanges: changedRanges,
            fellBackFullParse: fellBackFullParse,
            viewport: viewport,
            viewportSpans: viewportSpans
        )
    }

    /// Runs the job on a background queue with its own parser and highlighter.
    public func spawn(
        definition: LanguageDefinition,
        token: CancellationToken
    ) -> ReparseHandle {
        ReparseHandle(job: self, definition: definition, token: token)
    }
}

/// Handle to a job spawned on a background queue.
public final class ReparseHandle: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var stored: ReparseResult?
    private var finished = false

    init(job: ReparseJob, definition: LanguageDefinition, token: CancellationToken) {
        DispatchQueue.global(qos: .userInitiated).async {
            var result: ReparseResult?
            if let parser = try? definition.parser(),
                let highlighter = try? definition.highlighter()
            {
                result = job.run(parser: parser, highlighter: highlighter, token: token)
            }
            self.lock.lock()
            self.stored = result
            self.finished = true
            self.lock.unlock()
            self.semaphore.signal()
        }
    }

    /// Whether the background worker finished (poll without blocking).
    public var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    public func join() -> ReparseResult? {
        semaphore.wait()
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// The outcome of a completed `ReparseJob.run`, ready to commit or drop.
public struct ReparseResult {
    public let tree: SyntaxTree
    public let source: [UInt8]
    public let baseVersion: UInt64
    public let targetVersion: UInt64
    public let epoch: UInt64
    public let changedRanges: [Range<Int>]
    public let fellBackFullParse: Bool
    public let viewport: Range<Int>?
    public let viewportSpans: [HighlightSpan]?

    init(
        tree: SyntaxTree,
        source: [UInt8],
        baseVersion: UInt64,
        targetVersion: UInt64,
        epoch: UInt64,
        changedRanges: [Range<Int>],
        fellBackFullParse: Bool,
        viewport: Range<Int>?,
        viewportSpans: [HighlightSpan]?
    ) {
        self.tree = tree
        self.source = source
        self.baseVersion = baseVersion
        self.targetVersion = targetVersion
        self.epoch = epoch
        self.changedRanges = changedRanges
        self.fellBackFullParse = fellBackFullParse
        self.viewport = viewport
        self.viewportSpans = viewportSpans
    }
}

/// Whether `IncrementalSession.commit` accepted a result.
public enum CommitOutcome: Equatable, Sendable {
    case applied
    case staleDropped
}

/// Per-document syntax state: committed tree + edited head tree + highlight
/// cache, with version-tagged background reparses.
public final class IncrementalSession {
    public let highlighter: Highlighter
    public private(set) var committedTree: SyntaxTree?
    public private(set) var committedSource: [UInt8]?
    public private(set) var committedVersion: UInt64?
    private var headTree: SyntaxTree?
    private var headSource: [UInt8]?
    private var headVersion: UInt64?
    private var highlightCache = HighlightCache()
    public private(set) var epoch: UInt64 = 0

    public init(definition: LanguageDefinition) throws {
        self.highlighter = try definition.highlighter()
    }

    public var latestVersion: UInt64? { headVersion }
    public var cache: HighlightCache { highlightCache }

    /// Parses `source` in full on the caller's thread and commits it.
    public func parseInitial(
        parser: Parser,
        source: [UInt8],
        version: UInt64
    ) throws {
        let job = initialJob(source: source, version: version)
        let token = CancellationToken()
        guard let result = job.run(parser: parser, highlighter: highlighter, token: token) else {
            throw SyntaxError.parseFailed
        }
        committedVersion = nil
        highlightCache.clear()
        _ = commit(result)
    }

    /// A full-parse job for opening a document (no old tree to reuse).
    public func initialJob(source: [UInt8], version: UInt64) -> ReparseJob {
        headTree = nil
        committedTree = nil
        committedSource = nil
        committedVersion = nil
        highlightCache.clear()
        headSource = source
        headVersion = version
        epoch = epoch &+ 1
        return ReparseJob(
            oldTree: nil,
            source: source,
            baseVersion: version,
            targetVersion: version,
            epoch: epoch,
            viewport: nil,
            timeout: nil,
            exactChangedRanges: false
        )
    }

    /// Records one buffer edit and returns its background reparse job.
    public func applyEdit(
        edit: ByteEdit,
        newSource: [UInt8],
        newVersion: UInt64,
        viewport: Range<Int>?
    ) -> ReparseJob {
        let oldTree = headTree?.clone()
        let oldSource = headSource ?? []
        let baseVersion = headVersion ?? newVersion
        let oldLen = oldSource.count
        let editedTree = oldTree.map { tree -> SyntaxTree in
            tree.edit(edit.inputEdit(oldSource))
            return tree
        }
        highlightCache.invalidateForEdit(
            oldRange: edit.clampedRange(oldLen),
            insertedLen: edit.inserted.count
        )
        headTree = editedTree?.clone()
        headSource = newSource
        headVersion = newVersion
        return ReparseJob(
            oldTree: editedTree,
            source: newSource,
            baseVersion: baseVersion,
            targetVersion: newVersion,
            epoch: epoch,
            viewport: viewport,
            timeout: nil,
            exactChangedRanges: false
        )
    }

    /// Commits a finished reparse if it is newer than the committed tree.
    @discardableResult
    public func commit(_ result: ReparseResult) -> CommitOutcome {
        if result.epoch != epoch {
            return .staleDropped
        }
        if let committed = committedVersion, result.targetVersion <= committed {
            return .staleDropped
        }
        if let head = headVersion, head != result.targetVersion {
            highlightCache.clear()
        } else {
            highlightCache.invalidateRanges(result.changedRanges)
            if let viewport = result.viewport, let spans = result.viewportSpans {
                highlightCache.insertSpans(spans)
                highlightCache.addCoverage(viewport)
            }
        }
        if headVersion == result.targetVersion {
            headTree = result.tree.clone()
            headSource = result.source
        }
        committedTree = result.tree
        committedSource = result.source
        committedVersion = result.targetVersion
        return .applied
    }

    /// Highlights `range` of the committed source, filling cache gaps lazily.
    public func highlightViewport(_ range: Range<Int>) -> [HighlightSpan] {
        guard let tree = committedTree, let source = committedSource else {
            return []
        }
        let start = max(0, min(range.lowerBound, source.count))
        let end = max(0, min(range.upperBound, source.count))
        if start >= end { return [] }
        if headVersion != committedVersion {
            return highlighter.highlight(tree, source, start..<end)
        }
        let gaps = highlightCache.uncovered(start..<end)
        for gap in gaps {
            let spans = highlighter.highlight(tree, source, gap)
            highlightCache.insertSpans(spans)
            highlightCache.addCoverage(gap)
        }
        return highlightCache.spansIn(start..<end)
    }
}

/// The scheduler poll outcome for one in-flight background job.
public enum ReparsePollOutcome {
    /// No finished job was ready to commit.
    case idle
    /// A finished job committed successfully.
    case committed(ReparseResult)
    /// The in-flight job was cancelled, timed out or committed stale.
    case failed
}

/// Foreground-side executor for background reparse jobs: at most one job is
/// in flight and one newer job is stashed behind it (coalescing: a newer
/// submission replaces the stash; the cumulative head edit chain makes the
/// stashed job subsume the skipped one). Cancellation tokens are polled via
/// tree-sitter's parse progress callback; an optional `timeout` caps each
/// parse from when it starts on the worker.
public final class ReparseScheduler {
    public let definition: LanguageDefinition
    /// Optional deadline applied to submitted jobs that do not carry their own.
    public var timeout: Duration?
    private var inflightHandle: ReparseHandle?
    private var inflightToken: CancellationToken?
    private var stashed: ReparseJob?

    public init(definition: LanguageDefinition, timeout: Duration? = nil) {
        self.definition = definition
        self.timeout = timeout
    }

    public var hasInflight: Bool { inflightHandle != nil }
    public var hasStashed: Bool { stashed != nil }
    public var stashedTargetVersion: UInt64? { stashed?.targetVersion }

    /// Submits a job. Returns true when it was dispatched immediately (no
    /// in-flight job); false when it was coalesced into the single stash.
    @discardableResult
    public func submit(_ job: ReparseJob) -> Bool {
        var job = job
        if job.timeout == nil, let timeout {
            job = job.withTimeout(timeout)
        }
        if inflightHandle == nil {
            let token = CancellationToken()
            inflightToken = token
            inflightHandle = job.spawn(definition: definition, token: token)
            return true
        }
        stashed = job
        return false
    }

    /// Polls the in-flight job without blocking. A finished result commits
    /// through `commit`; stale/failed results clear the stash (the caller
    /// resets its session) and return `.failed`. Once the slot frees, a
    /// stashed job is dispatched.
    public func poll(commit: (ReparseResult) -> CommitOutcome) -> ReparsePollOutcome {
        var committed: ReparseResult?
        if let handle = inflightHandle, handle.isFinished {
            let result = handle.join()
            inflightHandle = nil
            inflightToken = nil
            guard let result else {
                stashed = nil
                return .failed
            }
            guard commit(result) == .applied else {
                stashed = nil
                return .failed
            }
            committed = result
        }
        if inflightHandle == nil, let job = stashed {
            stashed = nil
            _ = submit(job)
        }
        if let committed {
            return .committed(committed)
        }
        return .idle
    }

    /// Cancels the in-flight job and drops any stashed job.
    public func cancel() {
        inflightToken?.cancel()
        inflightToken = nil
        inflightHandle = nil
        stashed = nil
    }
}

/// The byte range covering `visibleLines` expanded by `marginLines` lines on
/// each side (the shell's viewport ± 100 lines lazy highlight window),
/// clamped to the source's lines.
public func viewportByteRange(
    source: [UInt8],
    visibleLines: Range<Int>,
    marginLines: Int = 100
) -> Range<Int> {
    var lineStarts: [Int] = [0]
    for (index, byte) in source.enumerated() where byte == 0x0A {
        lineStarts.append(index + 1)
    }
    let lineCount = lineStarts.count
    let visibleStart = max(0, min(visibleLines.lowerBound, lineCount))
    let visibleEnd = max(visibleStart, min(visibleLines.upperBound, lineCount))
    let coveredStart = max(0, visibleStart - marginLines)
    let coveredEnd = max(visibleEnd, min(lineCount, visibleEnd + marginLines))
    let startByte = coveredStart < lineStarts.count ? lineStarts[coveredStart] : source.count
    let endByte = coveredEnd < lineStarts.count ? lineStarts[coveredEnd] : source.count
    return startByte..<max(startByte, endByte)
}
