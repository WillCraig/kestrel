// Ported from core/crates/buffer/src/lib.rs and index.rs
// Persistence design: leaf chunks of valid UTF-8 bytes over copy-on-write storage.
// Every mutation copies the small chunk directory when the storage is shared by a snapshot,
// while chunk byte buffers remain shared until touched.
import Foundation
import KestrelBufferBlood

public let EDIT_LOG_PRUNE_THRESHOLD = 4096
public let EDIT_LOG_RETAINED = 1024

/// A position in the buffer: zero-based line and UTF-16 code-unit column.
public struct Point: Hashable, Sendable, Comparable {
    public var line: Int
    public var col: Int
    public init(line: Int, col: Int) {
        self.line = line
        self.col = col
    }
    public static func < (lhs: Point, rhs: Point) -> Bool {
        lhs.line != rhs.line ? lhs.line < rhs.line : lhs.col < rhs.col
    }
}

internal struct Chunk: Equatable {
    var bytes: [UInt8]
    var charCount: Int
    var utf16Count: Int

    init(bytes: [UInt8]) {
        self.bytes = bytes
        // Packed (chars | utf16 << 32) from the Blood chunk scan.
        let packed = bytes.withUnsafeBufferPointer {
            kestrel_buffer_chunk_info($0.baseAddress, $0.count)
        }
        charCount = Int(packed & 0xFFFF_FFFF)
        utf16Count = Int(packed >> 32)
    }
}

final class RopeStorage {
    var chunks: [Chunk] = []
    var totalChars: Int = 0
    var totalBytes: Int = 0
    var totalUTF16: Int = 0
    /// Cached per-chunk (bytes, chars, utf16) directory for Blood locates;
    /// rebuilt alongside the totals on every mutation.
    private(set) var metaBytes: [UInt64] = []
    private(set) var metaChars: [UInt64] = []
    private(set) var metaUTF16: [UInt64] = []
    private var lineStartsCache: [Int]?

    init() {}

    init(chunks: [Chunk], lineStarts: [Int]? = nil) {
        self.chunks = chunks
        lineStartsCache = lineStarts
        recomputeTotals()
    }

    func copy() -> RopeStorage {
        RopeStorage(chunks: chunks, lineStarts: lineStartsCache)
    }

    func recomputeTotals() {
        totalChars = 0
        totalBytes = 0
        totalUTF16 = 0
        metaBytes.removeAll(keepingCapacity: true)
        metaChars.removeAll(keepingCapacity: true)
        metaUTF16.removeAll(keepingCapacity: true)
        for c in chunks {
            totalChars += c.charCount
            totalBytes += c.bytes.count
            totalUTF16 += c.utf16Count
            metaBytes.append(UInt64(c.bytes.count))
            metaChars.append(UInt64(c.charCount))
            metaUTF16.append(UInt64(c.utf16Count))
        }
        lineStartsCache = nil
    }

    // MARK: Chunk creation / splitting

    static let maxChunkBytes = 16 * 1024

    static func makeChunks(from bytes: [UInt8]) -> [Chunk] {
        if bytes.isEmpty { return [] }
        var result: [Chunk] = []
        var start = 0
        let n = bytes.count
        while start < n {
            // Chunk end at (or backed up to) a scalar boundary, in Blood.
            let end = Int(bytes.withUnsafeBufferPointer {
                kestrel_buffer_next_chunk_end($0.baseAddress, $0.count, UInt64(start), UInt64(maxChunkBytes))
            })
            result.append(Chunk(bytes: Array(bytes[start..<end])))
            start = end
        }
        return result
    }

    /// Splits a chunk at char offset `rel` (0...charCount); returns byte split offset.
    static func byteOffset(in chunk: Chunk, charRel: Int) -> Int {
        if charRel <= 0 { return 0 }
        if charRel >= chunk.charCount { return chunk.bytes.count }
        return Int(chunk.bytes.withUnsafeBufferPointer {
            kestrel_buffer_byte_offset_in_chunk($0.baseAddress, $0.count, UInt64(charRel))
        })
    }

    /// Floor char count for a byte offset inside one chunk (Blood scan).
    static func charsUpToByte(in chunk: Chunk, byteRel: Int) -> Int {
        Int(chunk.bytes.withUnsafeBufferPointer {
            kestrel_buffer_chars_up_to_byte($0.baseAddress, $0.count, UInt64(max(0, byteRel)))
        })
    }

    /// UTF-16 units consumed by the first `charRel` scalars of one chunk.
    static func utf16UpToChar(in chunk: Chunk, charRel: Int) -> Int {
        Int(chunk.bytes.withUnsafeBufferPointer {
            kestrel_buffer_utf16_up_to_char($0.baseAddress, $0.count, UInt64(max(0, charRel)))
        })
    }

    /// Floor char count for a UTF-16 offset inside one chunk (Blood scan).
    static func charUpToUTF16(in chunk: Chunk, utf16Rel: Int) -> Int {
        Int(chunk.bytes.withUnsafeBufferPointer {
            kestrel_buffer_char_up_to_utf16($0.baseAddress, $0.count, UInt64(max(0, utf16Rel)))
        })
    }

    static func slice(_ bytes: [UInt8], from: Int, to: Int) -> [UInt8] {
        if from >= to { return [] }
        return Array(bytes[from..<to])
    }

    // MARK: Line index

    var lineStarts: [Int] {
        if let cached = lineStartsCache { return cached }
        let starts = computeLineStarts()
        lineStartsCache = starts
        return starts
    }

    private func computeLineStarts() -> [Int] {
        var starts: [Int] = [0]
        var charIndex: UInt64 = 0
        var pendingCR = false
        var out = [UInt64](repeating: 0, count: 64)
        var outCount = [UInt32](repeating: 0, count: 1)
        for chunk in chunks {
            // Starts appended per chunk <= charCount + 1; retry once if the
            // needed-count report exceeds the scratch capacity.
            var cap = max(64, chunk.charCount + 2)
            var pending: UInt32 = 0
            while true {
                if out.count < cap { out = [UInt64](repeating: 0, count: cap) }
                pending = chunk.bytes.withUnsafeBufferPointer { bp in
                    out.withUnsafeMutableBufferPointer { op in
                        outCount.withUnsafeMutableBufferPointer { cp in
                            kestrel_buffer_line_starts_chunk(
                                bp.baseAddress, bp.count,
                                op.baseAddress, op.count,
                                cp.baseAddress, cp.count,
                                charIndex, pendingCR ? 1 : 0
                            )
                        }
                    }
                }
                let needed = Int(outCount[0])
                if needed <= cap {
                    starts.append(contentsOf: out[0..<needed].map { Int($0) })
                    break
                }
                cap = needed
            }
            pendingCR = pending != 0
            charIndex += UInt64(chunk.charCount)
        }
        if pendingCR { starts.append(Int(charIndex)) }
        return starts
    }

    // MARK: Index conversions (all total / clamping)

    @inline(__always)
    func clampChar(_ c: Int) -> Int { max(0, min(c, totalChars)) }
    @inline(__always)
    func clampByte(_ b: Int) -> Int { max(0, min(b, totalBytes)) }
    @inline(__always)
    func clampUTF16(_ u: Int) -> Int { max(0, min(u, totalUTF16)) }

    /// out = [chunk index, char rel, byte prefix, char prefix, utf16 prefix]
    private func locateChar(_ target: Int) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: 5)
        metaChars.withUnsafeBufferPointer { cp in
            metaBytes.withUnsafeBufferPointer { bp in
                metaUTF16.withUnsafeBufferPointer { up in
                    out.withUnsafeMutableBufferPointer { op in
                        _ = kestrel_buffer_locate_char(
                            cp.baseAddress, cp.count,
                            bp.baseAddress, bp.count,
                            up.baseAddress, up.count,
                            UInt64(target),
                            op.baseAddress, op.count
                        )
                    }
                }
            }
        }
        return out
    }

    /// out = [chunk index, byte rel, char prefix]
    private func locateByte(_ target: Int) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: 3)
        metaBytes.withUnsafeBufferPointer { bp in
            metaChars.withUnsafeBufferPointer { cp in
                out.withUnsafeMutableBufferPointer { op in
                    _ = kestrel_buffer_locate_byte(
                        bp.baseAddress, bp.count,
                        cp.baseAddress, cp.count,
                        UInt64(target),
                        op.baseAddress, op.count
                    )
                }
            }
        }
        return out
    }

    /// out = [chunk index, utf16 rel, char prefix]
    private func locateUTF16(_ target: Int) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: 3)
        metaUTF16.withUnsafeBufferPointer { up in
            metaChars.withUnsafeBufferPointer { cp in
                out.withUnsafeMutableBufferPointer { op in
                    _ = kestrel_buffer_locate_utf16(
                        up.baseAddress, up.count,
                        cp.baseAddress, cp.count,
                        UInt64(target),
                        op.baseAddress, op.count
                    )
                }
            }
        }
        return out
    }

    func charToByte(_ charOffset: Int) -> Int {
        let target = clampChar(charOffset)
        if target == 0 { return 0 }
        if target == totalChars { return totalBytes }
        let located = locateChar(target)
        let chunk = chunks[Int(located[0])]
        let rel = Int(located[1])
        if rel == chunk.charCount { return Int(located[2]) + chunk.bytes.count }
        return Int(located[2]) + RopeStorage.byteOffset(in: chunk, charRel: rel)
    }

    func byteToChar(_ byteOffset: Int) -> Int {
        let target = clampByte(byteOffset)
        if target == 0 { return 0 }
        let located = locateByte(target)
        let idx = Int(located[0])
        if idx >= chunks.count { return totalChars }
        let chunk = chunks[idx]
        let rel = Int(located[1])
        if rel == chunk.bytes.count { return Int(located[2]) + chunk.charCount }
        return Int(located[2]) + RopeStorage.charsUpToByte(in: chunk, byteRel: rel)
    }

    func charToUTF16(_ charOffset: Int) -> Int {
        let target = clampChar(charOffset)
        if target == 0 { return 0 }
        if target == totalChars { return totalUTF16 }
        let located = locateChar(target)
        let chunk = chunks[Int(located[0])]
        let rel = Int(located[1])
        if rel == chunk.charCount { return Int(located[4]) + chunk.utf16Count }
        return Int(located[4]) + RopeStorage.utf16UpToChar(in: chunk, charRel: rel)
    }

    func utf16ToChar(_ utf16Offset: Int) -> Int {
        let target = clampUTF16(utf16Offset)
        if target == 0 { return 0 }
        let located = locateUTF16(target)
        let idx = Int(located[0])
        if idx >= chunks.count { return totalChars }
        let chunk = chunks[idx]
        let rel = Int(located[1])
        if rel == chunk.utf16Count { return Int(located[2]) + chunk.charCount }
        return Int(located[2]) + RopeStorage.charUpToUTF16(in: chunk, utf16Rel: rel)
    }

    // MARK: Slicing

    func sliceCharRange(_ range: Range<Int>) -> [UInt8] {
        let lo = clampChar(range.lowerBound)
        let hi = clampChar(range.upperBound)
        if lo >= hi { return [] }
        var result: [UInt8] = []
        var chars = 0
        for chunk in chunks {
            let next = chars + chunk.charCount
            if next <= lo { chars = next; continue }
            if chars >= hi { break }
            let localStart = max(0, lo - chars)
            let localEnd = min(chunk.charCount, hi - chars)
            let b0 = RopeStorage.byteOffset(in: chunk, charRel: localStart)
            let b1 = RopeStorage.byteOffset(in: chunk, charRel: localEnd)
            if b1 > b0 { result.append(contentsOf: chunk.bytes[b0..<b1]) }
            chars = next
        }
        return result
    }

    // MARK: Mutation primitives (on unique storage)

    func insert(at charIndex: Int, bytes newBytes: [UInt8]) {
        if newBytes.isEmpty { return }
        let at = clampChar(charIndex)
        let newChunks = RopeStorage.makeChunks(from: newBytes)
        var insertIndex = chunks.count
        var chars = 0
        var inserted = false
        for (idx, chunk) in chunks.enumerated() {
            let next = chars + chunk.charCount
            if at < next || (at == next && idx == chunks.count - 1) || at == chars && at == 0 {
                let rel = at - chars
                if rel == 0 {
                    insertIndex = idx
                } else if rel == chunk.charCount {
                    insertIndex = idx + 1
                } else {
                    let b = RopeStorage.byteOffset(in: chunk, charRel: rel)
                    let left = Chunk(bytes: Array(chunk.bytes[0..<b]))
                    let right = Chunk(bytes: Array(chunk.bytes[b...]))
                    chunks.replaceSubrange(idx...idx, with: [left] + newChunks + [right])
                    inserted = true
                    break
                }
                break
            }
            chars = next
        }
        if !inserted {
            if chunks.isEmpty || at == totalChars {
                insertIndex = chunks.count
            }
            chunks.insert(contentsOf: newChunks, at: min(max(insertIndex, 0), chunks.count))
        }
        coalesceChunks()
        recomputeTotals()
    }

    /// Merges adjacent chunks while their combined size stays within the chunk target.
    private func coalesceChunks() {
        guard chunks.count > 1 else { return }
        var merged: [Chunk] = []
        merged.reserveCapacity(chunks.count)
        for chunk in chunks {
            if let last = merged.last, last.bytes.count + chunk.bytes.count <= RopeStorage.maxChunkBytes {
                var combined = last.bytes
                combined.append(contentsOf: chunk.bytes)
                merged[merged.count - 1] = Chunk(bytes: combined)
            } else {
                merged.append(chunk)
            }
        }
        chunks = merged
    }

    func delete(range: Range<Int>) {
        let lo = clampChar(range.lowerBound)
        let hi = clampChar(range.upperBound)
        if lo >= hi { return }
        var newChunks: [Chunk] = []
        newChunks.reserveCapacity(chunks.count + 1)
        var chars = 0
        for chunk in chunks {
            let next = chars + chunk.charCount
            if next <= lo || chars >= hi {
                newChunks.append(chunk)
                chars = next
                continue
            }
            let localStart = max(0, lo - chars)
            let localEnd = min(chunk.charCount, hi - chars)
            let b0 = RopeStorage.byteOffset(in: chunk, charRel: localStart)
            let b1 = RopeStorage.byteOffset(in: chunk, charRel: localEnd)
            if b0 > 0 {
                newChunks.append(Chunk(bytes: Array(chunk.bytes[0..<b0])))
            }
            if b1 < chunk.bytes.count {
                newChunks.append(Chunk(bytes: Array(chunk.bytes[b1...])))
            }
            chars = next
        }
        chunks = newChunks
        coalesceChunks()
        recomputeTotals()
    }

    // MARK: Line operations

    func lineCount() -> Int { lineStarts.count }

    func lineStartChar(_ line: Int) -> Int {
        let starts = lineStarts
        let idx = max(0, min(line, starts.count - 1))
        return starts[idx]
    }

    func lineRangeChar(_ line: Int) -> Range<Int> {
        let starts = lineStarts
        let idx = max(0, min(line, starts.count - 1))
        let start = starts[idx]
        let end = idx + 1 < starts.count ? starts[idx + 1] : totalChars
        return start..<end
    }

    func lineOfChar(_ charIndex: Int) -> Int {
        let c = clampChar(charIndex)
        let starts = lineStarts
        // Greatest index with starts[idx] <= c.
        var lo = 0
        var hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= c { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}

/// A mutable text buffer (port of kestrel-buffer's `Buffer`).
public struct Buffer {
    internal var storage: RopeStorage
    public internal(set) var version: UInt64 = 0
    public internal(set) var meta: LoadMetadata
    internal var editLog: EditLog = EditLog()

    public init() {
        storage = RopeStorage()
        meta = LoadMetadata()
    }

    public init(text: String) {
        storage = RopeStorage(chunks: RopeStorage.makeChunks(from: Array(text.utf8)))
        meta = LoadMetadata.forText(text)
    }

    public static func fromText(_ text: String) -> Buffer { Buffer(text: text) }

    internal mutating func ensureUnique() {
        if !isKnownUniquelyReferenced(&storage) {
            storage = storage.copy()
        }
    }

    // MARK: Lengths / text

    public var lenChars: Int { storage.totalChars }
    public var lenBytes: Int { storage.totalBytes }
    public var lenUTF16: Int { storage.totalUTF16 }
    public var isEmpty: Bool { storage.totalChars == 0 }
    public var lineCount: Int { storage.lineCount() }

    public var text: String {
        let bytes = storage.chunks.flatMap { $0.bytes }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func slice(_ range: Range<Int>) -> String {
        String(decoding: storage.sliceCharRange(range), as: UTF8.self)
    }

    public func line(_ idx: Int) -> String {
        let r = storage.lineRangeChar(idx)
        return String(decoding: storage.sliceCharRange(r), as: UTF8.self)
    }

    public func lineOfChar(_ charIndex: Int) -> Int {
        storage.lineOfChar(charIndex)
    }

    /// Streams lines in `lines` (including terminators) in order.
    public func forEachLine(in lines: Range<Int>, _ body: (String) -> Void) {
        let count = lineCount
        let end = min(lines.upperBound, count)
        let start = min(lines.lowerBound, end)
        if start >= end { return }
        for l in start..<end {
            body(line(l))
        }
    }

    // MARK: Index conversions

    public func clampCharOffset(_ offset: Int) -> Int { storage.clampChar(offset) }
    public func clampByteOffset(_ offset: Int) -> Int { storage.clampByte(offset) }
    public func clampUTF16Offset(_ offset: Int) -> Int { storage.clampUTF16(offset) }

    public func clampPoint(_ point: Point) -> Point {
        let line = max(0, min(point.line, lineCount - 1))
        let range = lineRangeChar(line)
        let maxCol = charToUTF16(range.upperBound) - charToUTF16(range.lowerBound)
        return Point(line: line, col: max(0, min(point.col, maxCol)))
    }

    public func lineStartChar(_ line: Int) -> Int { storage.lineStartChar(line) }
    public func lineStartByte(_ line: Int) -> Int { charToByte(lineStartChar(line)) }
    public func lineStartUTF16(_ line: Int) -> Int { charToUTF16(lineStartChar(line)) }
    public func lineRangeChar(_ line: Int) -> Range<Int> { storage.lineRangeChar(line) }

    public func charToByte(_ charOffset: Int) -> Int { storage.charToByte(charOffset) }
    public func byteToChar(_ byteOffset: Int) -> Int { storage.byteToChar(byteOffset) }
    public func charToUTF16(_ charOffset: Int) -> Int { storage.charToUTF16(charOffset) }
    public func utf16ToChar(_ utf16Offset: Int) -> Int { storage.utf16ToChar(utf16Offset) }

    public func charToPoint(_ charOffset: Int) -> Point {
        let c = storage.clampChar(charOffset)
        let line = storage.lineOfChar(c)
        let start = lineStartChar(line)
        let col = charToUTF16(c) - charToUTF16(start)
        return Point(line: line, col: col)
    }

    public func pointToChar(_ point: Point) -> Int {
        let line = max(0, min(point.line, lineCount - 1))
        let range = lineRangeChar(line)
        let startUTF16 = charToUTF16(range.lowerBound)
        let (sum, overflow) = startUTF16.addingReportingOverflow(max(0, point.col))
        let target = utf16ToChar(overflow ? Int.max : sum)
        return min(max(target, range.lowerBound), range.upperBound)
    }

    public func byteToUTF16(_ b: Int) -> Int { charToUTF16(byteToChar(b)) }
    public func utf16ToByte(_ u: Int) -> Int { charToByte(utf16ToChar(u)) }
    public func byteToPoint(_ b: Int) -> Point { charToPoint(byteToChar(b)) }
    public func utf16ToPoint(_ u: Int) -> Point { charToPoint(utf16ToChar(u)) }
    public func pointToByte(_ p: Point) -> Int { charToByte(pointToChar(p)) }
    public func pointToUTF16(_ p: Point) -> Int { charToUTF16(pointToChar(p)) }

    // MARK: Edits

    public mutating func insert(at charIndex: Int, _ text: String) {
        precondition(charIndex >= 0 && charIndex <= lenChars, "insert index out of bounds")
        let bytes = Array(text.utf8)
        let delta = lineEndingDelta(range: charIndex..<charIndex, newText: text)
        ensureUnique()
        storage.insert(at: charIndex, bytes: bytes)
        applyLineEndingDelta(delta)
        let len = text.unicodeScalars.count
        editLog.record(.insert(at: charIndex, len: len))
        version += 1
        maybePruneEditLog()
    }

    public mutating func insert(_ charIndex: Int, _ text: String) {
        insert(at: charIndex, text)
    }

    public mutating func delete(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= lenChars && range.lowerBound <= range.upperBound,
                     "delete range out of bounds")
        let delta = lineEndingDelta(range: range, newText: "")
        ensureUnique()
        storage.delete(range: range)
        applyLineEndingDelta(delta)
        editLog.record(.delete(start: range.lowerBound, end: range.upperBound))
        version += 1
        maybePruneEditLog()
    }

    public mutating func delete(from start: Int, to end: Int) {
        delete(start..<end)
    }

    public mutating func replace(_ range: Range<Int>, with text: String) {
        precondition(range.lowerBound >= 0 && range.upperBound <= lenChars && range.lowerBound <= range.upperBound,
                     "replace range out of bounds")
        if !range.isEmpty { delete(range) }
        if !text.isEmpty { insert(at: range.lowerBound, text) }
    }

    private func lineEndingDelta(range: Range<Int>, newText: String) -> (Int, Int, Int) {
        let len = lenChars
        let prev = range.lowerBound > 0 ? slice((range.lowerBound - 1)..<range.lowerBound) : ""
        let next = range.upperBound < len ? slice(range.upperBound..<(range.upperBound + 1)) : ""
        var oldWindow = prev
        if !range.isEmpty { oldWindow += slice(range) }
        oldWindow += next
        let newWindow = prev + newText + next
        let old = countLineEndings(oldWindow)
        let new = countLineEndings(newWindow)
        return (Int(new.lf) - Int(old.lf), Int(new.crlf) - Int(old.crlf), Int(new.cr) - Int(old.cr))
    }

    private mutating func applyLineEndingDelta(_ delta: (Int, Int, Int)) {
        func apply(_ value: UInt64, _ d: Int) -> UInt64 {
            let n = Int64(value) + Int64(d)
            return UInt64(max(0, n))
        }
        meta.lineEndingCounts.lf = apply(meta.lineEndingCounts.lf, delta.0)
        meta.lineEndingCounts.crlf = apply(meta.lineEndingCounts.crlf, delta.1)
        meta.lineEndingCounts.cr = apply(meta.lineEndingCounts.cr, delta.2)
    }

    // MARK: Snapshots / edit log / anchors

    public func snapshot() -> Buffer {
        var s = self
        s.editLog = EditLog(emptyAt: version)
        return s
    }

    public var editLogLen: Int { editLog.len }
    public var editLogBaseVersion: UInt64 { editLog.baseVersion }

    public mutating func pruneEditLog(beforeVersion: UInt64) {
        editLog.prune(beforeVersion: beforeVersion, currentVersion: version)
    }

    private mutating func maybePruneEditLog() {
        if editLog.len > EDIT_LOG_PRUNE_THRESHOLD {
            let keepFrom = version >= UInt64(EDIT_LOG_RETAINED) ? version - UInt64(EDIT_LOG_RETAINED) : 0
            editLog.prune(beforeVersion: keepFrom, currentVersion: version)
        }
    }

    // MARK: Load metadata accessors

    public var encoding: Encoding { meta.encoding }
    public var lineEnding: LineEnding { meta.lineEnding }
    public var isLargeFile: Bool { meta.isLargeFile }
    public var largeFileMode: LargeFileMode { meta.largeFileMode() }
    public var featurePolicy: FeaturePolicy { meta.featurePolicy() }
}
