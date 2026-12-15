import Compression
import CryptoKit
import Foundation

/// SHA-1 and git object-id helpers.
enum GitHash {
    static func sha1(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Object id for `<type> <count>\0<data>`.
    static func objectID(type: String, data: Data) -> String {
        var framed = Data("\(type) \(data.count)\0".utf8)
        framed.append(data)
        return hexString(sha1(framed))
    }

    /// Blob id a worktree file's bytes would have if staged (ignoring
    /// filters/EOL conversion, matching core staging semantics).
    static func blobID(for data: Data) -> String {
        objectID(type: "blob", data: data)
    }

    static func hexToData(_ hex: String) -> Data? {
        guard hex.count == 40 else { return nil }
        var bytes = Data(count: 20)
        var index = hex.startIndex
        for offset in 0..<20 {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes[offset] = byte
            index = next
        }
        return bytes
    }

    static func isZeroID(_ hex: String) -> Bool {
        hex.allSatisfy { $0 == "0" }
    }
}

/// zlib wrapping around Apple's raw-DEFLATE codec.
///
/// Apple's `COMPRESSION_ZLIB` is raw RFC 1951 DEFLATE — it emits no
/// zlib header or Adler-32 trailer, and its decoder expects none.
/// Git objects use RFC 1950 zlib, so decoding skips the 2-byte
/// header (the trailer is never reached once the deflate stream
/// ends) and encoding adds the header plus a big-endian Adler-32.
enum GitZlib {
    static func inflate(_ src: Data, expectedSize: Int?) -> Data? {
        guard src.count > 2 else { return nil }
        let stream = Data(src.dropFirst(2))
        if let expectedSize {
            return rawInflate(stream, capacity: expectedSize)
        }
        var capacity = max(1 << 16, stream.count * 4)
        while capacity <= (1 << 28) {
            if let out = rawInflate(stream, capacity: capacity) {
                return out
            }
            capacity *= 2
        }
        return nil
    }

    private static func rawInflate(_ src: Data, capacity: Int) -> Data? {
        let srcCount = src.count
        guard capacity > 0 else { return Data() }
        var dst = Data(count: capacity)
        var written = 0
        dst.withUnsafeMutableBytes { dstPtr in
            src.withUnsafeBytes { srcPtr in
                written = compression_decode_buffer(
                    dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity,
                    srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self), srcCount,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return Data(dst.prefix(written))
    }

    static func deflate(_ plain: Data) -> Data {
        var capacity = plain.count + plain.count / 10 + 65_536
        var raw = Data()
        while true {
            var dst = Data(count: capacity)
            let plainCount = plain.count
            var written = 0
            dst.withUnsafeMutableBytes { dstPtr in
                plain.withUnsafeBytes { srcPtr in
                    written = compression_encode_buffer(
                        dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity,
                        srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self), plainCount,
                        nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0 {
                raw = Data(dst.prefix(written))
                break
            }
            capacity *= 2
        }
        var out = Data([0x78, 0x9C])
        out.append(raw)
        let adler = adler32(plain)
        out.append(Data([
            UInt8((adler >> 24) & 0xFF), UInt8((adler >> 16) & 0xFF),
            UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF),
        ]))
        return out
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        data.withUnsafeBytes { ptr in
            let base = ptr.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var index = 0
            // 5552 is the largest run that cannot overflow u32 (RFC 1950).
            while index < data.count {
                let run = min(5552, data.count - index)
                for offset in 0..<run {
                    a += UInt32(base[index + offset])
                    b += a
                }
                index += run
                a %= 65521
                b %= 65521
            }
        }
        return (b << 16) | a
    }
}

/// One decoded git object ("commit", "tree", "blob", or "tag").
struct GitObject: Equatable {
    var type: String
    var data: Data
}

/// Reads loose and packed objects, writes new loose objects.
///
/// Pack support is read-only (git handles mixed loose/packed object
/// stores fine): idx v2 lookup, ofs- and ref-delta chains.
/// `objects/info/alternates` directories are followed one level.
final class GitObjectStore: @unchecked Sendable {
    let objectsDir: URL
    private let extraObjectDirs: [URL]
    private let packs: [PackIndex]

    init(objectsDir: URL, fileManager: FileManager = .default) {
        self.objectsDir = objectsDir
        var dirs: [URL] = []
        let alternates = objectsDir.appendingPathComponent("info/alternates")
        if let text = try? String(contentsOf: alternates, encoding: .utf8) {
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                let path = line.trimmingCharacters(in: .whitespaces)
                if path.hasPrefix("/") {
                    dirs.append(URL(fileURLWithPath: path))
                } else {
                    dirs.append(objectsDir.appendingPathComponent(path))
                }
            }
        }
        self.extraObjectDirs = dirs
        var found: [PackIndex] = []
        for dir in [objectsDir] + dirs {
            let packDir = dir.appendingPathComponent("pack", isDirectory: true)
            let names = (try? fileManager.contentsOfDirectory(atPath: packDir.path)) ?? []
            for name in names.sorted() where name.hasSuffix(".idx") {
                let base = String(name.dropLast(4))
                if let pack = try? PackIndex(
                    idxURL: packDir.appendingPathComponent(name),
                    packURL: packDir.appendingPathComponent(base + ".pack"))
                {
                    found.append(pack)
                }
            }
        }
        self.packs = found
    }

    var objectDirs: [URL] { [objectsDir] + extraObjectDirs }

    func hasObject(_ hex: String) -> Bool {
        if loosePath(for: hex) != nil { return true }
        return packs.contains { $0.offset(forHex: hex) != nil }
    }

    func readObject(_ hex: String) throws -> GitObject {
        if let loose = loosePath(for: hex),
           let object = try readLoose(path: loose, expectedHex: hex) {
            return object
        }
        for pack in packs {
            if let offset = pack.offset(forHex: hex) {
                return try readPacked(pack: pack, offset: offset, depth: 0)
            }
        }
        throw GitError.objectNotFound(hex)
    }

    /// Writes a loose object (no-op if it already exists) and returns
    /// its hex id.
    @discardableResult
    func writeObject(type: String, data: Data) throws -> String {
        let hex = GitHash.objectID(type: type, data: data)
        let dir = objectsDir.appendingPathComponent(String(hex.prefix(2)), isDirectory: true)
        let destination = dir.appendingPathComponent(String(hex.dropFirst(2)))
        if FileManager.default.fileExists(atPath: destination.path) {
            return hex
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var framed = Data("\(type) \(data.count)\0".utf8)
        framed.append(data)
        let compressed = GitZlib.deflate(framed)
        let temp = dir.appendingPathComponent("tmp-\(UUID().uuidString)")
        try compressed.write(to: temp, options: [])
        // Loose objects are read-only 0444 in git; 0644 is accepted
        // everywhere and keeps cleanup simple on iOS.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o444], ofItemAtPath: temp.path)
        do {
            try FileManager.default.moveItem(at: temp, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            if FileManager.default.fileExists(atPath: destination.path) {
                return hex // a concurrent writer won; same content by id
            }
            throw GitError.io("Couldn't write the Git object database: \(error.localizedDescription)")
        }
        return hex
    }

    // MARK: - Loose objects

    private func loosePath(for hex: String) -> URL? {
        guard hex.count == 40 else { return nil }
        for dir in objectDirs {
            let url = dir.appendingPathComponent(String(hex.prefix(2)))
                .appendingPathComponent(String(hex.dropFirst(2)))
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private func readLoose(path: URL, expectedHex: String) throws -> GitObject? {
        let raw: Data
        do {
            raw = try Data(contentsOf: path)
        } catch {
            throw GitError.io(error.localizedDescription)
        }
        guard let framed = GitZlib.inflate(raw, expectedSize: nil) else {
            throw GitError.corruptObject("loose object \(expectedHex) does not inflate")
        }
        guard GitHash.hexString(GitHash.sha1(framed)) == expectedHex else {
            throw GitError.corruptObject("loose object \(expectedHex) fails its checksum")
        }
        return try parseFramed(framed, hex: expectedHex)
    }

    private func parseFramed(_ framed: Data, hex: String) throws -> GitObject {
        guard let separator = framed.firstIndex(of: 0) else {
            throw GitError.corruptObject("object \(hex) has no header")
        }
        let header = String(data: framed[..<separator], encoding: .ascii) ?? ""
        let parts = header.split(separator: " ")
        guard parts.count == 2, let size = Int(parts[1]),
              size == framed.count - separator - 1 else {
            throw GitError.corruptObject("object \(hex) has a malformed header")
        }
        return GitObject(type: String(parts[0]), data: Data(framed[(separator + 1)...]))
    }

    // MARK: - Pack objects

    private func readPacked(pack: PackIndex, offset: UInt64, depth: Int) throws -> GitObject {
        guard depth <= 64 else {
            throw GitError.corruptObject("delta chain too deep in \(pack.packURL.lastPathComponent)")
        }
        let bytes = try pack.readBytes(at: offset, count: 8192)
        guard !bytes.isEmpty else {
            throw GitError.corruptObject("truncated pack entry at \(offset)")
        }
        var position = 0
        var byte = bytes[position]
        let typeCode = Int((byte >> 4) & 0x07)
        var size = Int(byte & 0x0F)
        var shift = 4
        while byte & 0x80 != 0 {
            position += 1
            guard position < bytes.count else {
                throw GitError.corruptObject("truncated pack entry header at \(offset)")
            }
            byte = bytes[position]
            size |= Int(byte & 0x7F) << shift
            shift += 7
        }
        position += 1

        switch typeCode {
        case 1, 2, 3, 4: // commit, tree, blob, tag
            let type = Self.typeNames[typeCode]!
            let inflated = try inflatePackEntry(pack: pack, dataStart: offset + UInt64(position), size: size)
            guard inflated.count == size else {
                throw GitError.corruptObject("pack entry at \(offset) inflated to \(inflated.count), expected \(size)")
            }
            return GitObject(type: type, data: inflated)
        case 6: // ofs-delta
            var baseByte = bytes[position]
            var back = Int(baseByte & 0x7F)
            while baseByte & 0x80 != 0 {
                position += 1
                guard position < bytes.count else {
                    throw GitError.corruptObject("truncated ofs-delta at \(offset)")
                }
                baseByte = bytes[position]
                back = ((back + 1) << 7) | Int(baseByte & 0x7F)
            }
            let baseOffset = offset - UInt64(back)
            let base = try readPacked(pack: pack, offset: baseOffset, depth: depth + 1)
            let delta = try inflatePackEntry(pack: pack, dataStart: offset + UInt64(position + 1), size: size)
            return GitObject(type: base.type, data: try Self.applyDelta(base: base.data, delta: delta))
        case 7: // ref-delta
            guard position + 20 <= bytes.count else {
                throw GitError.corruptObject("truncated ref-delta at \(offset)")
            }
            let baseHex = GitHash.hexString(Data(bytes[position..<(position + 20)]))
            let base = try readObject(baseHex)
            let delta = try inflatePackEntry(pack: pack, dataStart: offset + UInt64(position + 20), size: size)
            return GitObject(type: base.type, data: try Self.applyDelta(base: base.data, delta: delta))
        default:
            throw GitError.corruptObject("pack entry at \(offset) has unknown type \(typeCode)")
        }
    }

    private static let typeNames = [0: "", 1: "commit", 2: "tree", 3: "blob", 4: "tag"]

    /// Inflates one pack entry stream starting at `dataStart`. The
    /// compressed length is not recorded, so read a chunk and double
    /// it until the deflate stream terminates inside the chunk.
    private func inflatePackEntry(pack: PackIndex, dataStart: UInt64, size: Int) throws -> Data {
        var chunk = max(8192, size * 2)
        while true {
            let bytes = try pack.readBytes(at: dataStart, count: chunk)
            if let inflated = GitZlib.inflate(bytes, expectedSize: size), inflated.count == size {
                return inflated
            }
            if bytes.count < chunk {
                // EOF reached without a full inflate: surface what we
                // have so the caller's size check reports corruption.
                return GitZlib.inflate(bytes, expectedSize: size) ?? Data()
            }
            chunk *= 2
            if chunk > (1 << 28) {
                throw GitError.corruptObject("pack entry at \(dataStart) does not inflate")
            }
        }
    }

    /// Applies a git delta (copy/insert program) to `base`.
    static func applyDelta(base: Data, delta: Data) throws -> Data {
        var position = 0
        func readVarint() throws -> Int {
            var value = 0
            var shift = 0
            while true {
                guard position < delta.count else {
                    throw GitError.corruptObject("truncated delta header")
                }
                let byte = delta[position]
                position += 1
                value |= Int(byte & 0x7F) << shift
                shift += 7
                if byte & 0x80 == 0 { break }
            }
            return value
        }
        let sourceSize = try readVarint()
        let targetSize = try readVarint()
        guard sourceSize == base.count else {
            throw GitError.corruptObject("delta base is \(base.count) bytes, delta expects \(sourceSize)")
        }
        var out = Data()
        out.reserveCapacity(targetSize)
        while position < delta.count {
            let command = delta[position]
            position += 1
            if command & 0x80 != 0 {
                var copyOffset = 0
                var copySize = 0
                for bit in 0..<4 where command & UInt8(1 << bit) != 0 {
                    guard position < delta.count else {
                        throw GitError.corruptObject("truncated delta copy")
                    }
                    copyOffset |= Int(delta[position]) << (bit * 8)
                    position += 1
                }
                for bit in 0..<3 where command & UInt8(1 << (4 + bit)) != 0 {
                    guard position < delta.count else {
                        throw GitError.corruptObject("truncated delta copy")
                    }
                    copySize |= Int(delta[position]) << (bit * 8)
                    position += 1
                }
                if copySize == 0 { copySize = 0x10000 }
                guard copyOffset + copySize <= base.count else {
                    throw GitError.corruptObject("delta copy out of bounds")
                }
                out.append(base[copyOffset..<(copyOffset + copySize)])
            } else if command != 0 {
                guard position + Int(command) <= delta.count else {
                    throw GitError.corruptObject("truncated delta insert")
                }
                out.append(delta[position..<(position + Int(command))])
                position += Int(command)
            } else {
                throw GitError.corruptObject("delta command 0 is reserved")
            }
        }
        guard out.count == targetSize else {
            throw GitError.corruptObject("delta produced \(out.count) bytes, expected \(targetSize)")
        }
        return out
    }
}

/// A parsed pack `.idx` (version 2): hex object id → pack offset.
private struct PackIndex {
    let packURL: URL
    private let offsetsByHex: [String: UInt64]

    init(idxURL: URL, packURL: URL) throws {
        let data = try Data(contentsOf: idxURL)
        guard data.count >= 8 + 256 * 4 + 40,
              data[0] == 0xFF, data[1] == 0x74, data[2] == 0x4F, data[3] == 0x63 else {
            throw GitError.corruptObject("pack index \(idxURL.lastPathComponent) is not v2")
        }
        func be32(_ offset: Int) -> Int {
            (Int(data[offset]) << 24) | (Int(data[offset + 1]) << 16)
                | (Int(data[offset + 2]) << 8) | Int(data[offset + 3])
        }
        let version = be32(4)
        guard version == 2 else {
            throw GitError.corruptObject("pack index version \(version) is unsupported")
        }
        let count = be32(8 + 255 * 4)
        let shaStart = 8 + 256 * 4
        let crcStart = shaStart + count * 20
        let offsetStart = crcStart + count * 4
        let largeStart = offsetStart + count * 4
        guard data.count >= largeStart + 40 else {
            throw GitError.corruptObject("pack index \(idxURL.lastPathComponent) is truncated")
        }
        var map: [String: UInt64] = [:]
        map.reserveCapacity(count)
        for i in 0..<count {
            let hex = GitHash.hexString(Data(data[(shaStart + i * 20)..<(shaStart + i * 20 + 20)]))
            var offset = UInt64(be32(offsetStart + i * 4))
            if offset & 0x8000_0000 != 0 {
                let largeIndex = Int(offset & 0x7FFF_FFFF)
                let largeOffset = largeStart + largeIndex * 8
                guard largeOffset + 8 <= data.count else {
                    throw GitError.corruptObject("pack index large-offset table is truncated")
                }
                offset = 0
                for byteIndex in 0..<8 {
                    offset = (offset << 8) | UInt64(data[largeOffset + byteIndex])
                }
            }
            map[hex] = offset
        }
        self.packURL = packURL
        self.offsetsByHex = map
    }

    func offset(forHex hex: String) -> UInt64? {
        offsetsByHex[hex]
    }

    func readBytes(at offset: UInt64, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: packURL)
        defer { try? handle.close() }
        handle.seek(toFileOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
}
