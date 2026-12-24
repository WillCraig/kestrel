import Compression
import Darwin
// Loose + packed git object store with delta chains (read-only packs,
// loose writes). Ported from the Shell GitObjectStore and the behavioral
// contract used by core/crates/git (gix ODB semantics).
import Foundation
import zlib

public struct GitObject: Equatable, Sendable {
    public var type: String
    public var data: Data

    public init(type: String, data: Data) {
        self.type = type
        self.data = data
    }
}

public struct GitTreeEntry: Equatable, Sendable {
    public var mode: UInt32
    public var name: String
    public var nameBytes: [UInt8]
    public var oidHex: String

    public init(mode: UInt32, name: String, nameBytes: [UInt8], oidHex: String) {
        self.mode = mode
        self.name = name
        self.nameBytes = nameBytes
        self.oidHex = oidHex
    }
}

public final class GitObjectStore: @unchecked Sendable {
    public let objectsDir: URL
    private let extraObjectDirs: [URL]
    private let packs: [PackIndex]

    public convenience init(objectsDir: String) {
        self.init(objectsDir: URL(fileURLWithPath: objectsDir, isDirectory: true))
    }

    public init(objectsDir: URL) {
        self.objectsDir = objectsDir
        var dirs: [URL] = []
        let alternates = objectsDir.appendingPathComponent("info/alternates")
        if let text = try? String(contentsOf: alternates, encoding: .utf8) {
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let path = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if path.isEmpty || path.hasPrefix("#") { continue }
                if path.hasPrefix("/") {
                    dirs.append(URL(fileURLWithPath: path, isDirectory: true))
                } else {
                    dirs.append(objectsDir.appendingPathComponent(path))
                }
            }
        }
        self.extraObjectDirs = dirs
        var found: [PackIndex] = []
        let fm = FileManager.default
        for dir in [objectsDir] + dirs {
            let packDir = dir.appendingPathComponent("pack", isDirectory: true)
            let names = (try? fm.contentsOfDirectory(atPath: packDir.path)) ?? []
            for name in names.sorted() where name.hasSuffix(".idx") {
                let base = String(name.dropLast(4))
                let idxURL = packDir.appendingPathComponent(name)
                let packURL = packDir.appendingPathComponent(base + ".pack")
                if let pack = try? PackIndex(idxURL: idxURL, packURL: packURL) {
                    found.append(pack)
                }
            }
        }
        self.packs = found
    }

    public var objectDirs: [URL] { [objectsDir] + extraObjectDirs }

    public func hasObject(_ hex: String) -> Bool {
        let key = hex.lowercased()
        guard GitHash.isHexOid(key) else { return false }
        if loosePath(for: key) != nil { return true }
        return packs.contains { $0.offset(forHex: key) != nil }
    }

    public func readObject(_ hex: String) throws -> GitObject {
        let key = hex.lowercased()
        guard GitHash.isHexOid(key) else { throw GitError.objectNotFoundLike(key) }
        if let loose = loosePath(for: key) {
            return try readLoose(path: loose, expectedHex: key)
        }
        for pack in packs {
            if let offset = pack.offset(forHex: key) {
                return try readPacked(pack, offset: offset, depth: 0)
            }
        }
        throw GitError.object("object not found: \(hex)")
    }

    /// Reads only the object header/declared size without hydrating the
    /// object payload. Used to enforce pack-ingest limits before loading a
    /// thin-pack external base from the local object store.
    public func objectSize(_ hex: String) throws -> Int {
        let key = hex.lowercased()
        guard GitHash.isHexOid(key) else { throw GitError.objectNotFoundLike(key) }
        if let loose = loosePath(for: key) {
            return try readLooseHeader(path: loose, expectedHex: key).size
        }
        for pack in packs {
            if let offset = pack.offset(forHex: key) {
                return try readPackedHeaderSize(pack, offset: offset)
            }
        }
        throw GitError.object("object not found: \(hex)")
    }

    public func readBlob(_ hex: String) throws -> Data {
        let object = try readObject(hex)
        guard object.type == "blob" else {
            throw GitError.object("object \(hex) is a \(object.type), not a blob")
        }
        return object.data
    }

    /// Writes a loose object (no-op if it already exists) and returns its
    /// hex id. Refuses symlinked objects roots/shards and non-regular
    /// destination files; temp files are O_NOFOLLOW and fsynced.
    @discardableResult
    public func writeObject(type: String, data: Data) throws -> String {
        let hex = GitHash.objectID(type: type, data: data)
        let existing = try looseDestinationBytes(for: hex, createShard: false)
        if let st = lstatBytes(existing) {
            guard isModeType(st.mode, modeRegular) else {
                throw GitError.io("refusing non-regular object path \(hex)")
            }
            return hex
        }
        let destination = try looseDestinationBytes(for: hex, createShard: true)
        var framed = Data("\(type) \(data.count)\0".utf8)
        framed.append(data)
        let compressed = GitZlib.deflate(framed)
        do {
            try writeAtomicBytes(destination, bytes: [UInt8](compressed), modeOverride: 0o444)
        } catch {
            if let st = lstatBytes(destination), isModeType(st.mode, modeRegular) {
                return hex
            }
            throw GitError.io("Couldn't write the Git object database: \(error)")
        }
        return hex
    }

    @discardableResult
    public func writeObject(type: String, bytes: [UInt8]) throws -> String {
        try writeObject(type: type, data: Data(bytes))
    }

    private func validatedObjectsDirBytes() throws -> [UInt8] {
        let rootBytes = Array(objectsDir.path.utf8)
        if lstatBytes(rootBytes) == nil {
            do {
                try createDirectoryAllBytes(rootBytes)
            } catch {
                throw GitError.io("Couldn't write the Git object database: \(error)")
            }
        }
        guard let st = lstatBytes(rootBytes), isModeType(st.mode, modeDirectory) else {
            throw GitError.io("refusing symlinked or non-directory Git objects directory")
        }
        return rootBytes
    }

    private func looseDestinationBytes(
        for hex: String,
        rootBytes: [UInt8],
        createShard: Bool
    ) throws -> [UInt8] {
        let key = hex.lowercased()
        let shard = joinBytes(rootBytes, Array(key.prefix(2).utf8))
        if let st = lstatBytes(shard) {
            guard isModeType(st.mode, modeDirectory) else {
                throw GitError.io("refusing non-directory objects shard \(key.prefix(2))")
            }
        } else if createShard {
            do {
                try createDirectoryAllBytes(shard)
            } catch {
                throw GitError.io("Couldn't write the Git object database: \(error)")
            }
            guard let st = lstatBytes(shard), isModeType(st.mode, modeDirectory) else {
                throw GitError.io("refusing non-directory objects shard \(key.prefix(2))")
            }
        }
        return joinBytes(shard, Array(key.dropFirst(2).utf8))
    }

    private func looseDestinationBytes(for hex: String, createShard: Bool) throws -> [UInt8] {
        let rootBytes = try validatedObjectsDirBytes()
        return try looseDestinationBytes(for: hex, rootBytes: rootBytes, createShard: createShard)
    }

    /// Writes a batch of resolved pack objects as loose objects.
    ///
    /// Objects are first encoded and staged into a hidden quarantine
    /// directory under the object database without touching live object
    /// paths. Only after every object is staged (and cancellation has been
    /// rechecked) are they renamed into `objects/xx/yyyy`. If staging or
    /// publishing fails or is cancelled, the quarantine directory and any
    /// objects published by this batch are removed, so failed pack ingestion
    /// does not leave newly-created dangling loose objects behind. Objects
    /// that already existed before this batch are never overwritten or
    /// deleted. Returns one OID per input object in input order.
    @discardableResult
    func writeObjectsBatch(
        _ objects: [GitObject],
        cancel: CancelToken? = nil
    ) throws -> [String] {
        try cancel?.check()
        guard !objects.isEmpty else { return [] }
        let rootBytes = try validatedObjectsDirBytes()

        var oids: [String] = []
        oids.reserveCapacity(objects.count)
        var pending: [(oid: String, compressed: [UInt8])] = []
        var seen = Set<String>()
        for object in objects {
            let hex = GitHash.objectID(type: object.type, data: object.data)
            oids.append(hex)
            guard seen.insert(hex).inserted else { continue }
            let destination = try looseDestinationBytes(
                for: hex, rootBytes: rootBytes, createShard: false)
            if let st = lstatBytes(destination) {
                guard isModeType(st.mode, modeRegular) else {
                    throw GitError.io(
                        "refusing to replace non-regular object path \(hex)")
                }
                continue
            }
            var framed = Data("\(object.type) \(object.data.count)\0".utf8)
            framed.append(object.data)
            pending.append((hex, [UInt8](GitZlib.deflate(framed))))
        }
        try cancel?.check()
        guard !pending.isEmpty else { return oids }
        cleanupStaleObjectQuarantines()

        let quarantine = objectsDir.appendingPathComponent(
            ".kestrel-quarantine-\(getpid())-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: quarantine, withIntermediateDirectories: false)
        } catch {
            throw GitError.io(
                "Couldn't create Git object quarantine: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: quarantine) }

        var staged: [(oid: String, tempURL: URL, destinationBytes: [UInt8])] = []
        staged.reserveCapacity(pending.count)
        for item in pending {
            try cancel?.check()
            let tempURL = looseDestination(for: item.oid, root: quarantine)
            do {
                try FileManager.default.createDirectory(
                    at: tempURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try writeAtomicWithMode(
                    tempURL.path, bytes: item.compressed, modeOverride: 0o444)
            } catch {
                throw GitError.io(
                    "Couldn't stage loose object \(item.oid): \(error)")
            }
            let destination = try looseDestinationBytes(
                for: item.oid, rootBytes: rootBytes, createShard: false)
            staged.append((item.oid, tempURL, destination))
        }
        try cancel?.check()

        var published: [[UInt8]] = []
        do {
            for item in staged {
                try cancel?.check()
                if let st = lstatBytes(item.destinationBytes) {
                    guard isModeType(st.mode, modeRegular) else {
                        throw GitError.io(
                            "refusing to replace non-regular object path \(item.oid)")
                    }
                    // Another writer published this object concurrently.
                    continue
                }
                let destination = try looseDestinationBytes(
                    for: item.oid, rootBytes: rootBytes, createShard: true)
                if let st = lstatBytes(destination), !isModeType(st.mode, modeRegular) {
                    throw GitError.io(
                        "refusing to replace non-regular object path \(item.oid)")
                }
                let renameResult = withByteCPath(Array(item.tempURL.path.utf8)) { src in
                    withByteCPath(destination) { dst in
                        Darwin.rename(src, dst)
                    }
                }
                if renameResult != 0 {
                    throw GitError.io(
                        "Couldn't publish loose object \(item.oid): \(errnoString())")
                }
                published.append(destination)
            }
        } catch {
            for path in published.reversed() {
                _ = withByteCPath(path) { Darwin.unlink($0) }
            }
            throw error
        }
        return oids
    }

    private func looseDestination(for hex: String, root: URL? = nil) -> URL {
        let key = hex.lowercased()
        let base = root ?? objectsDir
        return base.appendingPathComponent(String(key.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(key.dropFirst(2)))
    }

    /// Best-effort cleanup of quarantine directories left by crashed writers.
    /// Quarantine names embed the owner pid; live processes are left alone.
    private func cleanupStaleObjectQuarantines() {
        let prefix = ".kestrel-quarantine-"
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: objectsDir.path) else {
            return
        }
        for name in entries where name.hasPrefix(prefix) {
            let rest = name.dropFirst(prefix.count)
            let pidText = rest.split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
            guard let pid = Int32(pidText), pid > 0, pid != getpid() else { continue }
            if kill(pid, 0) == 0 || errno == EPERM { continue }
            try? fm.removeItem(atPath: objectsDir.appendingPathComponent(name).path)
        }
    }

    public func writeBlob(_ data: Data) throws -> String {
        try writeObject(type: "blob", data: data)
    }

    public func writeBlob(_ bytes: [UInt8]) throws -> String {
        try writeObject(type: "blob", data: Data(bytes))
    }

    public func writeTree(_ data: Data) throws -> String {
        try writeObject(type: "tree", data: data)
    }

    public func writeCommit(_ data: Data) throws -> String {
        try writeObject(type: "commit", data: data)
    }

    // MARK: - Loose objects

    private func loosePath(for hex: String) -> URL? {
        let key = hex.lowercased()
        guard GitHash.isHexOid(key) else { return nil }
        for dir in objectDirs {
            let url = dir.appendingPathComponent(String(key.prefix(2)))
                .appendingPathComponent(String(key.dropFirst(2)))
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func readLooseHeader(
        path: URL,
        expectedHex: String
    ) throws -> (type: String, size: Int) {
        guard let st = lstatPath(path.path), isModeType(st.mode, modeRegular) else {
            throw GitError.object("loose object \(expectedHex) is not a regular file")
        }
        let data: Data
        do {
            data = try Data(contentsOf: path, options: .mappedIfSafe)
        } catch {
            throw GitError.io("read loose object \(expectedHex): \(error.localizedDescription)")
        }
        guard !data.isEmpty, data.count <= Int(UInt32.max) else {
            throw GitError.object("loose object \(expectedHex) has an invalid compressed size")
        }
        var stream = z_stream()
        let initStatus = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw GitError.object("zlib init failed (\(initStatus))")
        }
        defer { inflateEnd(&stream) }
        let headerCapacity = 64
        var output = [UInt8](repeating: 0, count: headerCapacity)
        let status: Int32 = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                return Int32(Z_DATA_ERROR)
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            stream.avail_in = uInt(data.count)
            return output.withUnsafeMutableBufferPointer { out in
                stream.next_out = out.baseAddress!
                stream.avail_out = uInt(headerCapacity)
                return inflate(&stream, Z_NO_FLUSH)
            }
        }
        guard status == Z_OK || status == Z_STREAM_END else {
            throw GitError.object("loose object \(expectedHex) has a malformed header")
        }
        let written = headerCapacity - Int(stream.avail_out)
        guard written > 0 else {
            throw GitError.object("loose object \(expectedHex) has an empty header")
        }
        guard let separator = output[0..<written].firstIndex(of: 0) else {
            throw GitError.object("loose object \(expectedHex) header is malformed or too long")
        }
        let headerBytes = Array(output[0..<separator])
        guard let header = String(bytes: headerBytes, encoding: .ascii) else {
            throw GitError.object("loose object \(expectedHex) has a non-ASCII header")
        }
        let parts = header.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw GitError.object("loose object \(expectedHex) has a malformed header")
        }
        let type = String(parts[0])
        let sizeText = String(parts[1])
        guard ["blob", "tree", "commit", "tag"].contains(type),
            !sizeText.isEmpty,
            sizeText.allSatisfy({ $0.isASCII && $0.isNumber }),
            let size = Int(sizeText), size >= 0
        else {
            throw GitError.object("loose object \(expectedHex) has a malformed header")
        }
        return (type, size)
    }

    private func readPackedHeaderSize(_ pack: PackIndex, offset: UInt64) throws -> Int {
        let bytes = try pack.readBytes(at: offset, count: 64)
        guard !bytes.isEmpty else {
            throw GitError.object("truncated pack entry at \(offset)")
        }
        var position = 0
        var byte = bytes[position]
        let typeCode = Int((byte >> 4) & 0x07)
        var size = Int(byte & 0x0F)
        var shift = 4
        while byte & 0x80 != 0 {
            position += 1
            guard position < bytes.count else {
                throw GitError.object("truncated pack entry header at \(offset)")
            }
            byte = bytes[position]
            guard shift <= 56 else {
                throw GitError.object("pack entry size overflow at \(offset)")
            }
            size |= Int(byte & 0x7F) << shift
            shift += 7
        }
        position += 1
        switch typeCode {
        case 1, 2, 3, 4:
            return size
        case 6:
            guard position < bytes.count else {
                throw GitError.object("truncated ofs-delta at \(offset)")
            }
            var baseByte = bytes[position]
            while baseByte & 0x80 != 0 {
                position += 1
                guard position < bytes.count else {
                    throw GitError.object("truncated ofs-delta at \(offset)")
                }
                baseByte = bytes[position]
            }
            return try readPackedDeltaTargetSize(
                pack, dataStart: offset + UInt64(position + 1))
        case 7:
            guard position + 20 <= bytes.count else {
                throw GitError.object("truncated ref-delta at \(offset)")
            }
            return try readPackedDeltaTargetSize(
                pack, dataStart: offset + UInt64(position + 20))
        default:
            throw GitError.object("pack entry at \(offset) has unknown type \(typeCode)")
        }
    }

    /// Streams only enough of a packed delta zlib stream to read the two
    /// delta-header varints. Never copies the pack tail, never allocates the
    /// entry's declared inflated size, and never hydrates the full delta.
    private func readPackedDeltaTargetSize(
        _ pack: PackIndex,
        dataStart: UInt64
    ) throws -> Int {
        let inputLimit = 4_096
        let headerLimit = 20
        return try pack.withBytes(at: dataStart, maxCount: inputLimit) { input, count in
            guard count > 0 else {
                throw GitError.object("truncated delta header at \(dataStart)")
            }
            var stream = z_stream()
            let initStatus = inflateInit_(
                &stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard initStatus == Z_OK else {
                throw GitError.object("zlib init failed (\(initStatus))")
            }
            defer { inflateEnd(&stream) }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input)
            stream.avail_in = uInt(count)
            var header: [UInt8] = []
            header.reserveCapacity(headerLimit)
            var output = [UInt8](repeating: 0, count: headerLimit)
            while true {
                let beforeIn = stream.avail_in
                let status: Int32 = output.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress!
                    stream.avail_out = uInt(headerLimit)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let written = headerLimit - Int(stream.avail_out)
                if written > 0 {
                    let remaining = headerLimit - header.count
                    if remaining > 0 {
                        header.append(contentsOf: output[0..<min(written, remaining)])
                    }
                    if let target = try Self.parseDeltaHeaderTargetSize(header) {
                        return target
                    }
                    if header.count >= headerLimit {
                        throw GitError.object(
                            "packed delta header at \(dataStart) exceeds varint limits")
                    }
                }
                switch status {
                case Z_STREAM_END:
                    throw GitError.object(
                        "truncated packed delta header at \(dataStart)")
                case Z_OK, Z_BUF_ERROR:
                    if stream.avail_in == 0 {
                        throw GitError.object(
                            "truncated packed delta header at \(dataStart)")
                    }
                    if written == 0 && stream.avail_in == beforeIn {
                        throw GitError.object(
                            "packed delta header zlib stream made no progress at \(dataStart)")
                    }
                default:
                    throw GitError.object(
                        "packed delta header at \(dataStart) has invalid zlib status \(status)")
                }
            }
        }
    }

    private static func parseDeltaHeaderTargetSize(_ bytes: [UInt8]) throws -> Int? {
        var position = 0
        func readVarint() throws -> Int? {
            var value: UInt64 = 0
            var shift = 0
            while true {
                if position >= bytes.count { return nil }
                let byte = bytes[position]
                position += 1
                let payload = UInt64(byte & 0x7F)
                guard shift < 64, payload <= (UInt64.max >> shift) else {
                    throw GitError.object("delta varint overflow")
                }
                value |= payload << shift
                if byte & 0x80 == 0 { break }
                guard shift <= 56 else {
                    throw GitError.object("delta varint overflow")
                }
                shift += 7
            }
            guard value <= UInt64(Int.max) else {
                throw GitError.object("delta varint overflow")
            }
            return Int(value)
        }
        guard (try readVarint()) != nil else { return nil }
        return try readVarint()
    }

    private func readLoose(path: URL, expectedHex: String) throws -> GitObject {
        guard let st = lstatPath(path.path), isModeType(st.mode, modeRegular) else {
            throw GitError.object("loose object \(expectedHex) is not a regular file")
        }
        let raw: Data
        do {
            raw = try Data(contentsOf: path)
        } catch {
            throw GitError.io("read loose object \(expectedHex): \(error.localizedDescription)")
        }
        guard let framed = GitZlib.inflate(raw, expectedSize: nil) else {
            throw GitError.object("loose object \(expectedHex) does not inflate")
        }
        guard GitHash.hexString(GitHash.sha1(framed)) == expectedHex else {
            throw GitError.object("loose object \(expectedHex) fails its checksum")
        }
        return try parseFramed(framed, hex: expectedHex)
    }

    private func parseFramed(_ framed: Data, hex: String) throws -> GitObject {
        guard let separator = framed.firstIndex(of: 0) else {
            throw GitError.object("object \(hex) has no header")
        }
        let headerData = framed[..<separator]
        guard let header = String(data: Data(headerData), encoding: .ascii) else {
            throw GitError.object("object \(hex) has a non-ASCII header")
        }
        let parts = header.split(separator: " ")
        guard parts.count == 2, let size = Int(parts[1]),
            size == framed.count - separator - 1
        else {
            throw GitError.object("object \(hex) has a malformed header")
        }
        let type = String(parts[0])
        guard ["blob", "tree", "commit", "tag"].contains(type) else {
            throw GitError.object("object \(hex) has unknown type \(type)")
        }
        return GitObject(type: type, data: Data(framed[(separator + 1)...]))
    }

    // MARK: - Trees

    public func parseTree(_ data: Data) throws -> [GitTreeEntry] {
        let bytes = [UInt8](data)
        var entries: [GitTreeEntry] = []
        var position = 0
        while position < bytes.count {
            var space = position
            while space < bytes.count && bytes[space] != 0x20 { space += 1 }
            guard space < bytes.count,
                let modeText = String(bytes: bytes[position..<space], encoding: .ascii),
                let mode = UInt32(modeText, radix: 8)
            else {
                throw GitError.object("malformed tree entry")
            }
            var nul = space + 1
            while nul < bytes.count && bytes[nul] != 0 { nul += 1 }
            guard nul < bytes.count, nul + 21 <= bytes.count else {
                throw GitError.object("truncated tree entry")
            }
            let nameBytes = Array(bytes[(space + 1)..<nul])
            let oidHex = GitHash.hexString(Data(bytes[(nul + 1)..<(nul + 21)]))
            entries.append(
                GitTreeEntry(
                    mode: mode,
                    name: String(decoding: nameBytes, as: UTF8.self),
                    nameBytes: nameBytes,
                    oidHex: oidHex))
            position = nul + 21
        }
        return entries
    }

    public func readTree(_ hex: String) throws -> [GitTreeEntry] {
        let object = try readObject(hex)
        guard object.type == "tree" else {
            throw GitError.object("object \(hex) is a \(object.type), not a tree")
        }
        return try parseTree(object.data)
    }

    // MARK: - Packed objects

    private func readPacked(_ pack: PackIndex, offset: UInt64, depth: Int) throws -> GitObject {
        guard depth <= 64 else {
            throw GitError.object("delta chain too deep in \(pack.packURL.lastPathComponent)")
        }
        let bytes = try pack.readBytes(at: offset, count: 64)
        guard !bytes.isEmpty else {
            throw GitError.object("truncated pack entry at \(offset)")
        }
        var position = 0
        var byte = bytes[position]
        let typeCode = Int((byte >> 4) & 0x07)
        var size = Int(byte & 0x0F)
        var shift = 4
        while byte & 0x80 != 0 {
            position += 1
            guard position < bytes.count else {
                throw GitError.object("truncated pack entry header at \(offset)")
            }
            byte = bytes[position]
            size |= Int(byte & 0x7F) << shift
            shift += 7
            if shift > 62 { throw GitError.object("pack entry size overflow at \(offset)") }
        }
        position += 1

        switch typeCode {
        case 1, 2, 3, 4:
            let type = Self.typeNames[typeCode]!
            let inflated = try inflatePackEntry(
                pack: pack, dataStart: offset + UInt64(position), expectedSize: size)
            guard inflated.count == size else {
                throw GitError.object(
                    "pack entry at \(offset) inflated to \(inflated.count), expected \(size)")
            }
            return GitObject(type: type, data: inflated)
        case 6:
            guard position < bytes.count else {
                throw GitError.object("truncated ofs-delta at \(offset)")
            }
            var baseByte = bytes[position]
            var back = Int(baseByte & 0x7F)
            while baseByte & 0x80 != 0 {
                position += 1
                guard position < bytes.count else {
                    throw GitError.object("truncated ofs-delta at \(offset)")
                }
                baseByte = bytes[position]
                back = ((back + 1) << 7) | Int(baseByte & 0x7F)
            }
            guard UInt64(back) <= offset else {
                throw GitError.object("ofs-delta points before pack start at \(offset)")
            }
            let baseOffset = offset - UInt64(back)
            let base = try readPacked(pack, offset: baseOffset, depth: depth + 1)
            let delta = try inflatePackEntry(
                pack: pack, dataStart: offset + UInt64(position + 1), expectedSize: size)
            return GitObject(
                type: base.type, data: try Self.applyDelta(base: base.data, delta: delta))
        case 7:
            guard position + 20 <= bytes.count else {
                throw GitError.object("truncated ref-delta at \(offset)")
            }
            let baseHex = GitHash.hexString(Data(bytes[position..<(position + 20)]))
            let base = try readObject(baseHex)
            let delta = try inflatePackEntry(
                pack: pack, dataStart: offset + UInt64(position + 20), expectedSize: size)
            return GitObject(
                type: base.type, data: try Self.applyDelta(base: base.data, delta: delta))
        default:
            throw GitError.object("pack entry at \(offset) has unknown type \(typeCode)")
        }
    }

    private static let typeNames = [0: "", 1: "commit", 2: "tree", 3: "blob", 4: "tag"]

    private func inflatePackEntry(pack: PackIndex, dataStart: UInt64, expectedSize: Int) throws
        -> Data
    {
        if expectedSize == 0 { return Data() }
        let available = pack.count > dataStart ? Int(pack.count - dataStart) : 0
        guard available > 0 else { throw GitError.object("truncated pack entry at \(dataStart)") }
        let bytes = try pack.readBytes(at: dataStart, count: available)
        if let inflated = GitZlib.inflate(Data(bytes), expectedSize: expectedSize),
            inflated.count == expectedSize
        {
            return inflated
        }
        // Retry with growing capacities for larger outputs / trailing bytes.
        var capacity = max(expectedSize, 256)
        let stream = bytes.count > 2 ? Array(bytes.dropFirst(2)) : []
        while capacity <= (1 << 28) {
            var dst = Data(count: capacity)
            let written: Int = stream.withUnsafeBufferPointer { src in
                dst.withUnsafeMutableBytes { dstPtr in
                    compression_decode_buffer(
                        dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        capacity,
                        src.baseAddress!,
                        src.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if written == expectedSize {
                return Data(dst.prefix(written))
            }
            capacity *= 2
        }
        throw GitError.object(
            "pack entry at \(dataStart) does not inflate to \(expectedSize) bytes")
    }

    /// Applies a git delta (copy/insert program) to `base`.
    public static func applyDelta(base: Data, delta: Data) throws -> Data {
        try applyDelta(
            base: base,
            delta: delta,
            maxTargetSize: packMaxObjectSize,
            maxExpansion: packMaxDeltaExpansion,
            cancel: nil)
    }

    static func applyDelta(
        base: Data,
        delta: Data,
        maxTargetSize: Int,
        maxExpansion: Int,
        cancel: CancelToken? = nil
    ) throws -> Data {
        try cancel?.check()
        let baseCount = base.count
        let deltaCount = delta.count
        var out = Data()
        try base.withUnsafeBytes { baseRaw in
            try delta.withUnsafeBytes { deltaRaw in
                let basePtr = baseRaw.bindMemory(to: UInt8.self)
                let deltaPtr = deltaRaw.bindMemory(to: UInt8.self)
                var position = 0
                func readVarint() throws -> Int {
                    var value: UInt64 = 0
                    var shift = 0
                    while true {
                        guard position < deltaCount else {
                            throw GitError.object("truncated delta header")
                        }
                        let byte = deltaPtr[position]
                        position += 1
                        let payload = UInt64(byte & 0x7F)
                        guard shift < 64, payload <= (UInt64.max >> shift) else {
                            throw GitError.object("delta varint overflow")
                        }
                        value |= payload << shift
                        if byte & 0x80 == 0 { break }
                        guard shift <= 56 else {
                            throw GitError.object("delta varint overflow")
                        }
                        shift += 7
                    }
                    guard value <= UInt64(Int.max) else {
                        throw GitError.object("delta varint overflow")
                    }
                    return Int(value)
                }
                let sourceSize = try readVarint()
                let targetSize = try readVarint()
                guard sourceSize == baseCount else {
                    throw GitError.object(
                        "delta base is \(baseCount) bytes, delta expects \(sourceSize)")
                }
                guard targetSize <= maxTargetSize else {
                    throw GitError.object(
                        "delta target size \(targetSize) exceeds the supported limit of \(maxTargetSize) bytes"
                    )
                }
                let expansionFactor = UInt64(max(maxExpansion, 1))
                let unit = UInt64(baseCount) &+ UInt64(deltaCount)
                let (budget, overflow) = unit.multipliedReportingOverflow(by: expansionFactor)
                if overflow || UInt64(targetSize) > budget {
                    throw GitError.object(
                        "delta target size \(targetSize) exceeds the allowed expansion limit (\(maxExpansion)x of base plus delta bytes)"
                    )
                }
                out.reserveCapacity(targetSize)
                while position < deltaCount {
                    try cancel?.check()
                    let command = deltaPtr[position]
                    position += 1
                    if command & 0x80 != 0 {
                        var copyOffset = 0
                        var copySize = 0
                        for bit in 0..<4 where command & UInt8(1 << bit) != 0 {
                            guard position < deltaCount else {
                                throw GitError.object("truncated delta copy")
                            }
                            copyOffset |= Int(deltaPtr[position]) << (bit * 8)
                            position += 1
                        }
                        for bit in 0..<3 where command & UInt8(1 << (4 + bit)) != 0 {
                            guard position < deltaCount else {
                                throw GitError.object("truncated delta copy")
                            }
                            copySize |= Int(deltaPtr[position]) << (bit * 8)
                            position += 1
                        }
                        if copySize == 0 { copySize = 0x10000 }
                        guard copyOffset >= 0, copySize >= 0,
                            copyOffset <= baseCount,
                            copySize <= baseCount - copyOffset
                        else {
                            throw GitError.object("delta copy out of bounds")
                        }
                        guard out.count <= targetSize, copySize <= targetSize - out.count else {
                            throw GitError.object(
                                "delta copy exceeds declared target size \(targetSize) at output \(out.count)"
                            )
                        }
                        out.append(contentsOf: basePtr[copyOffset..<(copyOffset + copySize)])
                    } else if command != 0 {
                        let count = Int(command)
                        guard position <= deltaCount,
                            count <= deltaCount - position
                        else {
                            throw GitError.object("truncated delta insert")
                        }
                        guard out.count <= targetSize, count <= targetSize - out.count else {
                            throw GitError.object(
                                "delta insert exceeds declared target size \(targetSize) at output \(out.count)"
                            )
                        }
                        out.append(contentsOf: deltaPtr[position..<(position + count)])
                        position += count
                    } else {
                        throw GitError.object("delta command 0 is reserved")
                    }
                }
                guard out.count == targetSize else {
                    throw GitError.object(
                        "delta produced \(out.count) bytes, expected \(targetSize)")
                }
            }
        }
        return out
    }
}

extension GitError {
    fileprivate static func objectNotFoundLike(_ hex: String) -> GitError {
        .object("object not found: \(hex)")
    }
}

/// A parsed pack `.idx` (v1 or v2) plus mapped pack data.
private final class PackIndex {
    let packURL: URL
    private let packData: Data
    private let offsetsByHex: [String: UInt64]
    var count: UInt64 { UInt64(packData.count) }

    init(idxURL: URL, packURL: URL) throws {
        let data = try Data(contentsOf: idxURL)
        guard data.count >= 1024 + 40 else {
            throw GitError.object("pack index \(idxURL.lastPathComponent) is too short")
        }
        func be32(_ offset: Int) -> Int {
            (Int(data[offset]) << 24) | (Int(data[offset + 1]) << 16)
                | (Int(data[offset + 2]) << 8) | Int(data[offset + 3])
        }
        var map: [String: UInt64] = [:]
        if data.count >= 8 && data[0] == 0xFF && data[1] == 0x74 && data[2] == 0x4F
            && data[3] == 0x63
        {
            let version = be32(4)
            guard version == 2 else {
                throw GitError.object("pack index version \(version) is unsupported")
            }
            let count = be32(8 + 255 * 4)
            let shaStart = 8 + 256 * 4
            let crcStart = shaStart + count * 20
            let offsetStart = crcStart + count * 4
            let largeStart = offsetStart + count * 4
            guard data.count >= largeStart + 40 else {
                throw GitError.object("pack index \(idxURL.lastPathComponent) is truncated")
            }
            map.reserveCapacity(count)
            for i in 0..<count {
                let hex = GitHash.hexString(
                    Data(data[(shaStart + i * 20)..<(shaStart + i * 20 + 20)]))
                var offset = UInt64(be32(offsetStart + i * 4))
                if offset & 0x8000_0000 != 0 {
                    let largeIndex = Int(offset & 0x7FFF_FFFF)
                    let largeOffset = largeStart + largeIndex * 8
                    guard largeOffset + 8 <= data.count else {
                        throw GitError.object("pack index large-offset table is truncated")
                    }
                    offset = 0
                    for byteIndex in 0..<8 {
                        offset = (offset << 8) | UInt64(data[largeOffset + byteIndex])
                    }
                }
                map[hex] = offset
            }
        } else {
            // Version 1: fanout table, then (4-byte offset, 20-byte sha) entries.
            let count = be32(255 * 4)
            let entryStart = 1024
            guard data.count >= entryStart + count * 24 + 40 else {
                throw GitError.object("pack index v1 \(idxURL.lastPathComponent) is truncated")
            }
            for i in 0..<count {
                let base = entryStart + i * 24
                let offset = UInt64(be32(base))
                let hex = GitHash.hexString(Data(data[(base + 4)..<(base + 24)]))
                map[hex] = offset
            }
        }
        self.packURL = packURL
        self.offsetsByHex = map
        self.packData = try Data(contentsOf: packURL, options: .mappedIfSafe)
    }

    func offset(forHex hex: String) -> UInt64? {
        offsetsByHex[hex]
    }

    func readBytes(at offset: UInt64, count: Int) throws -> [UInt8] {
        guard offset <= UInt64(packData.count) else { return [] }
        let start = Int(offset)
        let end = min(packData.count, start + count)
        if end <= start { return [] }
        return [UInt8](packData[start..<end])
    }

    /// Borrows a bounded slice of mapped pack bytes without copying the pack
    /// tail or allocating based on an attacker-declared entry size.
    func withBytes<R>(
        at offset: UInt64,
        maxCount: Int,
        _ body: (UnsafePointer<UInt8>, Int) throws -> R
    ) throws -> R {
        guard offset <= UInt64(packData.count), maxCount > 0 else {
            throw GitError.object("pack offset \(offset) is out of range")
        }
        let start = Int(offset)
        guard start < packData.count else {
            throw GitError.object("pack offset \(offset) is out of range")
        }
        let length = min(maxCount, packData.count - start)
        return try packData.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                throw GitError.object("pack bytes at \(offset) are unavailable")
            }
            return try body(base.advanced(by: start), length)
        }
    }
}
