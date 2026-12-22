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

private let packMaxObjectSize = 1 << 30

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
    expectedSize: Int
) throws -> ZlibInflateResult {
    guard start >= 0, start < bytes.count else {
        throw GitError.object("truncated pack entry: missing zlib stream")
    }
    guard expectedSize >= 0, expectedSize <= packMaxObjectSize else {
        throw GitError.object("pack entry size \(expectedSize) exceeds the supported limit")
    }
    let available = bytes.count - start
    guard available <= Int(UInt32.max) else {
        throw GitError.object("pack entry input exceeds zlib's 32-bit limit")
    }

    var stream = z_stream()
    let initStatus = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard initStatus == Z_OK else {
        throw GitError.object("zlib init failed (\(initStatus))")
    }
    defer { inflateEnd(&stream) }

    let capacity = expectedSize + 1
    var output = [UInt8](repeating: 0, count: capacity)
    let status: Int32 = bytes.withUnsafeBufferPointer { inputPtr in
        output.withUnsafeMutableBufferPointer { outputPtr in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inputPtr.baseAddress! + start)
            stream.avail_in = uInt(available)
            stream.next_out = outputPtr.baseAddress!
            stream.avail_out = uInt(capacity)
            return inflate(&stream, Z_FINISH)
        }
    }
    guard status == Z_STREAM_END else {
        throw GitError.object("pack entry does not inflate to \(expectedSize) bytes (zlib status \(status))")
    }
    guard Int(stream.total_out) == expectedSize else {
        throw GitError.object(
            "pack entry inflated to \(stream.total_out) bytes, expected \(expectedSize)")
    }
    let consumed = Int(stream.total_in)
    guard consumed > 0 else {
        throw GitError.object("pack entry zlib stream consumed no bytes")
    }
    return ZlibInflateResult(data: Data(output[0..<expectedSize]), consumed: consumed)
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
    progress: ((ProgressEvent) -> Void)? = nil
) throws -> PackIngestSummary {
    try cancel?.check()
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
        guard size >= 0, size <= packMaxObjectSize else {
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

        let inflated = try inflateZlibStream(pack, from: offset, expectedSize: size)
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
    var deltaCount = 0
    var resolvedCount = 0

    for (index, entry) in entries.enumerated() {
        offsetToIndex[entry.offset] = index
        if case .base(let type) = entry.kind {
            let object = GitObject(type: type, data: entry.data)
            let oid = GitHash.objectID(type: type, data: entry.data)
            resolved[index] = object
            oidByIndex[index] = oid
            resolvedByOid[oid] = object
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
                switch entry.kind {
                case .base:
                    continue
                case .ofsDelta(let baseOffset):
                    guard let baseIndex = offsetToIndex[baseOffset], let candidate = resolved[baseIndex] else {
                        continue
                    }
                    base = candidate
                case .refDelta(let baseOid):
                    if let candidate = resolvedByOid[baseOid] {
                        base = candidate
                    } else if store.hasObject(baseOid) {
                        do {
                            base = try store.readObject(baseOid)
                        } catch {
                            throw GitError.object("ref-delta base \(baseOid) unreadable: \(error)")
                        }
                    } else {
                        continue
                    }
                }
                let deltaData: Data
                do {
                    deltaData = try GitObjectStore.applyDelta(base: base.data, delta: entry.data)
                } catch {
                    throw GitError.object("delta at offset \(entry.offset): \(error)")
                }
                let object = GitObject(type: base.type, data: deltaData)
                let oid = GitHash.objectID(type: base.type, data: deltaData)
                resolved[index] = object
                oidByIndex[index] = oid
                resolvedByOid[oid] = object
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

    for index in 0..<entries.count {
        try cancel?.check()
        guard let object = resolved[index], let oid = oidByIndex[index] else {
            throw GitError.object("packfile entry \(index) was not resolved")
        }
        let storedOid = try store.writeObject(type: object.type, data: object.data)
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
