// Packfile v2 ingestion for received fetch packs: verifies the trailer,
// parses base/OFS_DELTA/REF_DELTA entries, resolves delta chains against
// the pack and the existing object store (thin packs), and stores each
// resolved object as a loose object through GitObjectStore.
// Ports the pack-receive/delta semantics Rust delegated to gix in
// core/crates/git/src/transport.rs.
import Foundation
import zlib

public struct PackIngestSummary: Equatable, Sendable {
    public var objectCount: Int
    public var resolvedCount: Int
    public var deltaCount: Int
    public var bytes: Int

    public init(objectCount: Int, resolvedCount: Int, deltaCount: Int, bytes: Int) {
        self.objectCount = objectCount
        self.resolvedCount = resolvedCount
        self.deltaCount = deltaCount
        self.bytes = bytes
    }
}

let packMaxPackBytes = 128 << 20
let packMaxResponseBytes = 160 << 20
let packMaxObjectSize = 64 << 20
let packMaxTotalEntryBytes = 128 << 20
let packMaxTotalResolvedBytes = 128 << 20
let packMaxObjectCount = 200_000
let packMaxDeltaDepth = 64
let packMaxDeltaExpansion = 128
private let inflateChunkSize = 64 << 10

/// Configurable resource bounds for pack ingestion. Defaults match the
/// fetch transport limits (object/entry/total caps, delta depth/expansion,
/// pack size and object count). `maxDeltaExpansion` is intentionally
/// configurable: the default 128x heuristic may reject unusually amplified
/// but legitimate deltas, a documented compatibility follow-up.
public struct PackIngestLimits: Equatable, Sendable {
    public var maxPackBytes: Int
    public var maxObjectSize: Int
    public var maxTotalEntryBytes: Int
    public var maxTotalResolvedBytes: Int
    public var maxObjectCount: Int
    public var maxDeltaDepth: Int
    public var maxDeltaExpansion: Int

    public init(
        maxPackBytes: Int,
        maxObjectSize: Int,
        maxTotalEntryBytes: Int,
        maxTotalResolvedBytes: Int,
        maxObjectCount: Int,
        maxDeltaDepth: Int,
        maxDeltaExpansion: Int
    ) {
        self.maxPackBytes = maxPackBytes
        self.maxObjectSize = maxObjectSize
        self.maxTotalEntryBytes = maxTotalEntryBytes
        self.maxTotalResolvedBytes = maxTotalResolvedBytes
        self.maxObjectCount = maxObjectCount
        self.maxDeltaDepth = maxDeltaDepth
        self.maxDeltaExpansion = maxDeltaExpansion
    }

    public static let `default` = PackIngestLimits(
        maxPackBytes: packMaxPackBytes,
        maxObjectSize: packMaxObjectSize,
        maxTotalEntryBytes: packMaxTotalEntryBytes,
        maxTotalResolvedBytes: packMaxTotalResolvedBytes,
        maxObjectCount: packMaxObjectCount,
        maxDeltaDepth: packMaxDeltaDepth,
        maxDeltaExpansion: packMaxDeltaExpansion)
}

private enum PackEntryKind {
    case base(type: String)
    case ofsDelta(baseOffset: UInt64)
    case refDelta(baseOid: String)
}

private struct RawPackEntry {
    var offset: UInt64
    var kind: PackEntryKind
    var data: Data
}

private struct ZlibInflateResult {
    var data: Data
    var consumed: Int
}

private func inflateZlibStream(
    _ bytes: [UInt8],
    from start: Int,
    limit: Int,
    expectedSize: Int,
    maxObjectSize: Int,
    cancel: CancelToken?
) throws -> ZlibInflateResult {
    guard start >= 0, limit <= bytes.count, start < limit else {
        throw GitError.object("truncated pack entry: missing zlib stream")
    }
    guard expectedSize >= 0, expectedSize <= maxObjectSize else {
        throw GitError.object("pack entry size \(expectedSize) exceeds the supported limit")
    }
    let available = limit - start
    guard available <= Int(UInt32.max) else {
        throw GitError.object("pack entry input exceeds zlib's 32-bit limit")
    }

    var stream = z_stream()
    let initStatus = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard initStatus == Z_OK else {
        throw GitError.object("zlib init failed (\(initStatus))")
    }
    defer { inflateEnd(&stream) }

    // Do not preallocate the untrusted claimed size: grow in bounded chunks
    // and reject as soon as the stream exceeds the expected output.
    let chunkCapacity = min(inflateChunkSize, max(expectedSize + 1, 1))
    var output = [UInt8]()
    output.reserveCapacity(min(expectedSize, inflateChunkSize))
    var chunk = [UInt8](repeating: 0, count: chunkCapacity)
    let chunkLength = chunk.count
    var finished = false

    try bytes.withUnsafeBufferPointer { inputPtr in
        guard let base = inputPtr.baseAddress else {
            throw GitError.object("truncated pack entry: missing zlib stream")
        }
        stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base + start)
        stream.avail_in = uInt(available)
        while !finished {
            try cancel?.check()
            let beforeIn = stream.avail_in
            let status: Int32 = chunk.withUnsafeMutableBufferPointer { outPtr in
                stream.next_out = outPtr.baseAddress!
                stream.avail_out = uInt(chunkLength)
                return inflate(&stream, Z_NO_FLUSH)
            }
            let written = chunkLength - Int(stream.avail_out)
            if written > 0 {
                guard output.count <= expectedSize,
                      written <= expectedSize - output.count
                else {
                    throw GitError.object(
                        "pack entry inflates beyond expected \(expectedSize) bytes")
                }
                output.append(contentsOf: chunk[0..<written])
            }
            switch status {
            case Z_STREAM_END:
                finished = true
            case Z_OK:
                if stream.avail_in == 0 {
                    throw GitError.object("pack entry zlib stream is truncated")
                }
                if written == 0 && stream.avail_in == beforeIn {
                    throw GitError.object("pack entry zlib stream made no progress")
                }
            case Z_BUF_ERROR:
                throw GitError.object("pack entry zlib stream is truncated")
            default:
                throw GitError.object(
                    "pack entry does not inflate to \(expectedSize) bytes (zlib status \(status))")
            }
        }
    }

    guard Int(stream.total_out) == expectedSize else {
        throw GitError.object(
            "pack entry inflated to \(stream.total_out) bytes, expected \(expectedSize)")
    }
    let consumed = Int(stream.total_in)
    guard consumed > 0 else {
        throw GitError.object("pack entry zlib stream consumed no bytes")
    }
    return ZlibInflateResult(data: Data(output), consumed: consumed)
}

private func readPackTypeName(_ code: UInt8) -> String? {
    switch code {
    case 1: return "commit"
    case 2: return "tree"
    case 3: return "blob"
    case 4: return "tag"
    default: return nil
    }
}

/// Parses a packfile, resolves all deltas (including thin-pack REF_DELTA
/// bases already present in `store`), verifies the SHA-1 trailer, and
/// writes the resolved objects into `store`.
public func ingestPack(
    _ pack: [UInt8],
    into store: GitObjectStore,
    cancel: CancelToken? = nil,
    limits: PackIngestLimits = .default,
    progress: ((ProgressEvent) -> Void)? = nil
) throws -> PackIngestSummary {
    try cancel?.check()
    guard pack.count <= limits.maxPackBytes else {
        throw GitError.object(
            "packfile size \(pack.count) exceeds the supported limit of \(limits.maxPackBytes) bytes")
    }
    guard pack.count >= 32 else {
        throw GitError.object("packfile is too short")
    }
    guard pack[0] == 0x50, pack[1] == 0x41, pack[2] == 0x43, pack[3] == 0x4b else {
        throw GitError.object("packfile has a bad signature")
    }
    let version = (UInt32(pack[4]) << 24) | (UInt32(pack[5]) << 16)
        | (UInt32(pack[6]) << 8) | UInt32(pack[7])
    guard version == 2 || version == 3 else {
        throw GitError.object("unsupported packfile version \(version)")
    }
    let count = Int(
        (UInt32(pack[8]) << 24) | (UInt32(pack[9]) << 16)
            | (UInt32(pack[10]) << 8) | UInt32(pack[11]))
    guard count <= limits.maxObjectCount else {
        throw GitError.object(
            "packfile object count \(count) exceeds the supported limit of \(limits.maxObjectCount)")
    }
    let trailerStart = pack.count - 20
    let expectedTrailer = Array(pack[trailerStart...])
    let actualTrailer = GitHash.sha1(Array(pack[0..<trailerStart]))
    guard expectedTrailer == actualTrailer else {
        throw GitError.object("packfile checksum mismatch")
    }
    guard count <= trailerStart - 12 else {
        throw GitError.object("packfile object count \(count) exceeds its size")
    }

    var entries: [RawPackEntry] = []
    entries.reserveCapacity(count)
    var offset = 12
    let maximum = UInt64(count)
    var totalEntryBytes = 0
    progress?(ProgressEvent(phase: "receiving pack", current: 0, maximum: maximum))

    for index in 0..<count {
        try cancel?.check()
        guard offset < trailerStart else {
            throw GitError.object("truncated packfile: missing entry \(index)")
        }
        let entryOffset = UInt64(offset)
        var byte = pack[offset]
        offset += 1
        let typeCode = (byte >> 4) & 0x07
        var size = Int(byte & 0x0f)
        var shift = 4
        while byte & 0x80 != 0 {
            guard offset < trailerStart else {
                throw GitError.object("truncated pack entry header at \(entryOffset)")
            }
            byte = pack[offset]
            offset += 1
            guard shift <= 56 else {
                throw GitError.object("pack entry size overflow at \(entryOffset)")
            }
            size |= Int(byte & 0x7f) << shift
            shift += 7
        }
        guard size >= 0, size <= limits.maxObjectSize else {
            throw GitError.object("pack entry size \(size) exceeds the supported limit")
        }

        let kind: PackEntryKind
        if let typeName = readPackTypeName(typeCode) {
            kind = .base(type: typeName)
        } else if typeCode == 6 {
            guard offset < trailerStart else {
                throw GitError.object("truncated ofs-delta at \(entryOffset)")
            }
            var baseByte = pack[offset]
            offset += 1
            var distance = UInt64(baseByte & 0x7f)
            var continuationCount = 0
            while baseByte & 0x80 != 0 {
                guard offset < trailerStart else {
                    throw GitError.object("truncated ofs-delta at \(entryOffset)")
                }
                baseByte = pack[offset]
                offset += 1
                guard distance <= (UInt64.max >> 7) - 1 else {
                    throw GitError.object("ofs-delta distance overflow at \(entryOffset)")
                }
                distance = ((distance + 1) << 7) | UInt64(baseByte & 0x7f)
                continuationCount += 1
                guard continuationCount <= 9 else {
                    throw GitError.object("ofs-delta distance overflow at \(entryOffset)")
                }
            }
            guard distance > 0, distance <= entryOffset else {
                throw GitError.object("ofs-delta points before pack start at \(entryOffset)")
            }
            kind = .ofsDelta(baseOffset: entryOffset - distance)
        } else if typeCode == 7 {
            guard trailerStart - offset >= 20 else {
                throw GitError.object("truncated ref-delta at \(entryOffset)")
            }
            let baseOid = GitHash.hexString(Data(pack[offset..<(offset + 20)]))
            offset += 20
            kind = .refDelta(baseOid: baseOid)
        } else {
            throw GitError.object("pack entry at \(entryOffset) has unknown type \(typeCode)")
        }

        let inflated = try inflateZlibStream(
            pack,
            from: offset,
            limit: trailerStart,
            expectedSize: size,
            maxObjectSize: limits.maxObjectSize,
            cancel: cancel)
        guard totalEntryBytes <= limits.maxTotalEntryBytes,
              inflated.data.count <= limits.maxTotalEntryBytes - totalEntryBytes else {
            throw GitError.object(
                "packfile total inflated entry size exceeds the supported limit of \(limits.maxTotalEntryBytes) bytes")
        }
        totalEntryBytes += inflated.data.count
        offset += inflated.consumed
        entries.append(RawPackEntry(offset: entryOffset, kind: kind, data: inflated.data))
        progress?(ProgressEvent(phase: "receiving pack", current: UInt64(index + 1), maximum: maximum))
    }
    guard offset == trailerStart else {
        throw GitError.object("packfile has \(trailerStart - offset) trailing bytes before its checksum")
    }

    var offsetToIndex: [UInt64: Int] = [:]
    var resolved: [GitObject?] = [GitObject?](repeating: nil, count: entries.count)
    var oidByIndex: [String?] = [String?](repeating: nil, count: entries.count)
    var resolvedByOid: [String: GitObject] = [:]
    var depthByIndex = [Int](repeating: 0, count: entries.count)
    var depthByOid: [String: Int] = [:]
    var externalBasesByOid: [String: GitObject] = [:]
    var deltaCount = 0
    var resolvedCount = 0
    // Accounting policy:
    // - maxTotalEntryBytes bounds raw inflated pack-entry payloads.
    // - maxTotalResolvedBytes bounds materialized object payloads (in-pack
    //   bases, delta outputs, and thin-pack external bases loaded from the
    //   local store). External bases are cached and charged once per OID so
    //   repeated deltas against the same base are not double-counted.
    // - In-pack bases are intentionally charged to both budgets even though
    //   Data is copy-on-write shared; each budget independently bounds its
    //   respective retained view.
    var totalResolvedBytes = 0

    for (index, entry) in entries.enumerated() {
        offsetToIndex[entry.offset] = index
        if case .base(let type) = entry.kind {
            guard totalResolvedBytes <= limits.maxTotalResolvedBytes,
                  entry.data.count <= limits.maxTotalResolvedBytes - totalResolvedBytes else {
                throw GitError.object(
                    "packfile total resolved object size exceeds the supported limit of \(limits.maxTotalResolvedBytes) bytes")
            }
            totalResolvedBytes += entry.data.count
            let object = GitObject(type: type, data: entry.data)
            let oid = GitHash.objectID(type: type, data: entry.data)
            resolved[index] = object
            oidByIndex[index] = oid
            resolvedByOid[oid] = object
            depthByIndex[index] = 0
            depthByOid[oid] = 0
            resolvedCount += 1
        } else {
            deltaCount += 1
        }
    }

    if deltaCount > 0 {
        let deltaMaximum = UInt64(deltaCount)
        var resolvedDeltas = 0
        progress?(ProgressEvent(phase: "resolving deltas", current: 0, maximum: deltaMaximum))
        var madeProgress = true
        while madeProgress {
            madeProgress = false
            for index in 0..<entries.count where resolved[index] == nil {
                try cancel?.check()
                let entry = entries[index]
                let base: GitObject
                let baseDepth: Int
                switch entry.kind {
                case .base:
                    continue
                case .ofsDelta(let baseOffset):
                    guard let baseIndex = offsetToIndex[baseOffset], let candidate = resolved[baseIndex] else {
                        continue
                    }
                    base = candidate
                    baseDepth = depthByIndex[baseIndex]
                case .refDelta(let baseOid):
                    if let candidate = resolvedByOid[baseOid] {
                        base = candidate
                        baseDepth = depthByOid[baseOid] ?? 0
                    } else if let cached = externalBasesByOid[baseOid] {
                        base = cached
                        baseDepth = 0
                    } else if store.hasObject(baseOid) {
                        let baseSize: Int
                        do {
                            baseSize = try store.objectSize(baseOid)
                        } catch {
                            throw GitError.object(
                                "ref-delta external base \(baseOid) size check failed: \(error)")
                        }
                        guard baseSize <= limits.maxObjectSize else {
                            throw GitError.object(
                                "ref-delta external base \(baseOid) size \(baseSize) exceeds the supported object limit of \(limits.maxObjectSize) bytes")
                        }
                        guard totalResolvedBytes <= limits.maxTotalResolvedBytes,
                              baseSize <= limits.maxTotalResolvedBytes - totalResolvedBytes else {
                            throw GitError.object(
                                "packfile total resolved object size including external base \(baseOid) exceeds the supported limit of \(limits.maxTotalResolvedBytes) bytes")
                        }
                        let loaded: GitObject
                        do {
                            loaded = try store.readObject(baseOid)
                        } catch {
                            throw GitError.object("ref-delta base \(baseOid) unreadable: \(error)")
                        }
                        guard loaded.data.count == baseSize else {
                            throw GitError.object(
                                "ref-delta external base \(baseOid) size mismatch (header \(baseSize), loaded \(loaded.data.count))")
                        }
                        totalResolvedBytes += baseSize
                        externalBasesByOid[baseOid] = loaded
                        base = loaded
                        baseDepth = 0
                    } else {
                        continue
                    }
                }
                let depth = baseDepth + 1
                guard depth <= limits.maxDeltaDepth else {
                    throw GitError.object(
                        "delta at offset \(entry.offset) exceeds the maximum depth of \(limits.maxDeltaDepth)")
                }
                let remainingResolvedBudget = limits.maxTotalResolvedBytes - totalResolvedBytes
                let outputCap = min(limits.maxObjectSize, remainingResolvedBudget)
                let deltaData: Data
                do {
                    deltaData = try GitObjectStore.applyDelta(
                        base: base.data,
                        delta: entry.data,
                        maxTargetSize: outputCap,
                        maxExpansion: limits.maxDeltaExpansion,
                        cancel: cancel)
                } catch {
                    if remainingResolvedBudget < limits.maxObjectSize {
                        throw GitError.object(
                            "packfile total resolved object size exceeds the supported limit of \(limits.maxTotalResolvedBytes) bytes: delta at offset \(entry.offset): \(error)")
                    }
                    throw GitError.object("delta at offset \(entry.offset): \(error)")
                }
                guard totalResolvedBytes <= limits.maxTotalResolvedBytes,
                      deltaData.count <= limits.maxTotalResolvedBytes - totalResolvedBytes else {
                    throw GitError.object(
                        "packfile total resolved object size exceeds the supported limit of \(limits.maxTotalResolvedBytes) bytes")
                }
                totalResolvedBytes += deltaData.count
                let object = GitObject(type: base.type, data: deltaData)
                let oid = GitHash.objectID(type: base.type, data: deltaData)
                resolved[index] = object
                oidByIndex[index] = oid
                resolvedByOid[oid] = object
                depthByIndex[index] = depth
                depthByOid[oid] = depth
                resolvedCount += 1
                resolvedDeltas += 1
                madeProgress = true
                progress?(
                    ProgressEvent(
                        phase: "resolving deltas",
                        current: UInt64(resolvedDeltas),
                        maximum: deltaMaximum))
            }
        }
    }

    guard resolvedCount == entries.count else {
        throw GitError.object("packfile has unresolved delta entries (missing base or delta cycle)")
    }

    var objectsToStore: [GitObject] = []
    objectsToStore.reserveCapacity(entries.count)
    var expectedOids: [String] = []
    expectedOids.reserveCapacity(entries.count)
    for index in 0..<entries.count {
        try cancel?.check()
        guard let object = resolved[index], let oid = oidByIndex[index] else {
            throw GitError.object("packfile entry \(index) was not resolved")
        }
        objectsToStore.append(object)
        expectedOids.append(oid)
    }
    let storedOids = try store.writeObjectsBatch(objectsToStore, cancel: cancel)
    for (index, storedOid) in storedOids.enumerated() {
        let oid = expectedOids[index]
        guard storedOid == oid else {
            throw GitError.object("stored object \(storedOid) does not match resolved \(oid)")
        }
    }

    return PackIngestSummary(
        objectCount: entries.count,
        resolvedCount: resolvedCount,
        deltaCount: deltaCount,
        bytes: pack.count)
}
