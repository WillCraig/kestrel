import Darwin
// Git index v2/v3/v4 parse and serialize (DIRC format).
import Foundation

public struct GitIndexEntry: Equatable, Sendable {
    public var ctimeSec: UInt32 = 0
    public var ctimeNsec: UInt32 = 0
    public var mtimeSec: UInt32 = 0
    public var mtimeNsec: UInt32 = 0
    public var dev: UInt32 = 0
    public var ino: UInt32 = 0
    /// Git mode: 0o100644, 0o100755, 0o120000 (symlink), 0o160000 (gitlink).
    public var mode: UInt32 = 0o100644
    public var uid: UInt32 = 0
    public var gid: UInt32 = 0
    public var size: UInt32 = 0
    public var oidHex: String
    /// 0 = merged, 1/2/3 = conflict base/ours/theirs.
    public var stage: Int = 0
    public var assumeValid: Bool = false
    public var skipWorktree: Bool = false
    public var intentToAdd: Bool = false
    /// Raw path bytes (lossless for non-UTF-8 file names).
    public var pathBytes: [UInt8]

    /// Lossy display view; use `pathBytes` for lossless non-UTF-8 names.
    public var path: String {
        get { String(decoding: pathBytes, as: UTF8.self) }
        set { pathBytes = Array(newValue.utf8) }
    }

    public init(
        oidHex: String,
        path: String,
        mode: UInt32 = 0o100644,
        stage: Int = 0
    ) {
        self.oidHex = oidHex
        self.pathBytes = Array(path.utf8)
        self.mode = mode
        self.stage = max(0, min(3, stage))
    }

    public init(
        oidHex: String,
        pathBytes: [UInt8],
        mode: UInt32 = 0o100644,
        stage: Int = 0
    ) {
        self.oidHex = oidHex
        self.pathBytes = pathBytes
        self.mode = mode
        self.stage = max(0, min(3, stage))
    }

    public var needsExtendedFlags: Bool { skipWorktree || intentToAdd }

    public enum Kind: Equatable, Sendable {
        case regular
        case symlink
        case gitlink
    }

    public var kind: Kind {
        if mode == 0o120000 { return .symlink }
        if mode == 0o160000 { return .gitlink }
        return .regular
    }

    public mutating func zeroStat() {
        ctimeSec = 0
        ctimeNsec = 0
        mtimeSec = 0
        mtimeNsec = 0
        dev = 0
        ino = 0
        uid = 0
        gid = 0
        size = 0
    }

    /// Captures lstat data for a worktree file; nil for directories and
    /// special files.
    public static func stat(for url: URL) -> (
        mode: UInt32, size: UInt32, ctimeSec: UInt32, ctimeNsec: UInt32,
        mtimeSec: UInt32, mtimeNsec: UInt32, dev: UInt32, ino: UInt32,
        uid: UInt32, gid: UInt32
    )? {
        stat(forPath: url.path)
    }

    public static func stat(forPath path: String) -> (
        mode: UInt32, size: UInt32, ctimeSec: UInt32, ctimeNsec: UInt32,
        mtimeSec: UInt32, mtimeNsec: UInt32, dev: UInt32, ino: UInt32,
        uid: UInt32, gid: UInt32
    )? {
        guard let st = lstatPath(path) else { return nil }
        let kind = st.mode & 0o170000
        let mode: UInt32
        if kind == 0o100000 {
            mode = (st.mode & 0o111) != 0 ? 0o100755 : 0o100644
        } else if kind == 0o120000 {
            mode = 0o120000
        } else {
            return nil
        }
        return (
            mode: mode,
            size: UInt32(clamping: st.size),
            ctimeSec: st.ctimeSec,
            ctimeNsec: st.ctimeNsec,
            mtimeSec: st.mtimeSec,
            mtimeNsec: st.mtimeNsec,
            dev: st.dev,
            ino: st.ino,
            uid: st.uid,
            gid: st.gid
        )
    }

    /// Builds an entry carrying the file's current stat data (used where
    /// the shell wants the stat fast-path; Rust staging zeroes stat).
    public static func stagedEntry(for url: URL, path: String, oidHex: String) -> GitIndexEntry {
        var entry = GitIndexEntry(oidHex: oidHex, path: path)
        if let stat = stat(for: url) {
            entry.mode = stat.mode
            entry.size = stat.size
            entry.ctimeSec = stat.ctimeSec
            entry.ctimeNsec = stat.ctimeNsec
            entry.mtimeSec = stat.mtimeSec
            entry.mtimeNsec = stat.mtimeNsec
            entry.dev = stat.dev
            entry.ino = stat.ino
            entry.uid = stat.uid
            entry.gid = stat.gid
        }
        return entry
    }
}

public struct GitIndex: Equatable, Sendable {
    public var entries: [GitIndexEntry]

    public init(entries: [GitIndexEntry] = []) {
        self.entries = entries
    }

    public func entry(forPath path: String) -> GitIndexEntry? {
        entry(forPathBytes: Array(path.utf8))
    }

    public func entry(forPathBytes pathBytes: [UInt8]) -> GitIndexEntry? {
        entries.first { $0.pathBytes == pathBytes && $0.stage == 0 }
    }

    public func stages(forPath path: String) -> [GitIndexEntry] {
        stages(forPathBytes: Array(path.utf8))
    }

    public func stages(forPathBytes pathBytes: [UInt8]) -> [GitIndexEntry] {
        entries.filter { $0.pathBytes == pathBytes }
    }

    public func isConflicted(path: String) -> Bool {
        isConflicted(pathBytes: Array(path.utf8))
    }

    public func isConflicted(pathBytes: [UInt8]) -> Bool {
        entries.contains { $0.pathBytes == pathBytes && $0.stage > 0 }
    }

    public mutating func upsert(_ entry: GitIndexEntry) {
        entries.removeAll { $0.pathBytes == entry.pathBytes }
        entries.append(entry)
        sortEntries()
    }

    public mutating func removeAll(forPath path: String) {
        removeAll(forPathBytes: Array(path.utf8))
    }

    public mutating func removeAll(forPathBytes pathBytes: [UInt8]) {
        entries.removeAll { $0.pathBytes == pathBytes }
    }

    public mutating func sortEntries() {
        entries.sort { a, b in
            if a.pathBytes != b.pathBytes {
                return lexicographicallyPrecedesBytes(a.pathBytes, b.pathBytes)
            }
            return a.stage < b.stage
        }
    }

    // MARK: - Parsing

    public static func parse(_ data: Data) throws -> GitIndex {
        guard data.count >= 12 + 20 else {
            throw GitError.index("index is too short")
        }
        let body = data.prefix(data.count - 20)
        let expectedChecksum = data.suffix(20)
        guard Data(GitHash.sha1(Data(body))) == Data(expectedChecksum) else {
            throw GitError.index("index checksum mismatch")
        }
        let bytes = [UInt8](body)
        guard bytes.count >= 12,
            bytes[0] == 0x44, bytes[1] == 0x49, bytes[2] == 0x52, bytes[3] == 0x43
        else {
            throw GitError.index("index does not start with DIRC")
        }
        func be32(_ offset: Int) -> Int {
            (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
        }
        func be32u(_ offset: Int) -> UInt32 { UInt32(be32(offset)) }
        let version = be32(4)
        guard (2...4).contains(version) else {
            throw GitError.index("unsupported index version \(version)")
        }
        let count = be32(8)
        guard count >= 0, count <= (bytes.count - 12) / 62 + 1 else {
            throw GitError.index("index entry count is invalid")
        }

        var entries: [GitIndexEntry] = []
        entries.reserveCapacity(count)
        var offset = 12
        var previousPathBytes: [UInt8] = []

        for _ in 0..<count {
            guard offset + 62 <= bytes.count else {
                throw GitError.index("index entry is truncated")
            }
            let entryStart = offset
            var entry = GitIndexEntry(oidHex: "", path: "")
            entry.ctimeSec = be32u(offset)
            entry.ctimeNsec = be32u(offset + 4)
            entry.mtimeSec = be32u(offset + 8)
            entry.mtimeNsec = be32u(offset + 12)
            entry.dev = be32u(offset + 16)
            entry.ino = be32u(offset + 20)
            entry.mode = be32u(offset + 24)
            entry.uid = be32u(offset + 28)
            entry.gid = be32u(offset + 32)
            entry.size = be32u(offset + 36)
            entry.oidHex = GitHash.hexString(Array(bytes[(offset + 40)..<(offset + 60)]))
            let flags = (Int(bytes[offset + 60]) << 8) | Int(bytes[offset + 61])
            entry.assumeValid = flags & 0x8000 != 0
            let extendedFlag = flags & 0x4000 != 0
            entry.stage = (flags >> 12) & 0x3
            let nameLength = flags & 0x0FFF
            offset += 62

            if extendedFlag {
                guard offset + 2 <= bytes.count else {
                    throw GitError.index("index extended flags are truncated")
                }
                let extended = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
                entry.skipWorktree = extended & 0x4000 != 0
                entry.intentToAdd = extended & 0x2000 != 0
                offset += 2
            }
            if GitHash.isZeroId(entry.oidHex) {
                entry.intentToAdd = true
            }

            let pathBytes: [UInt8]
            if version == 4 {
                guard offset < bytes.count else {
                    throw GitError.index("index v4 path is truncated")
                }
                var byte = bytes[offset]
                var strip = Int(byte & 0x7F)
                while byte & 0x80 != 0 {
                    offset += 1
                    guard offset < bytes.count else {
                        throw GitError.index("index v4 path is truncated")
                    }
                    byte = bytes[offset]
                    strip = ((strip + 1) << 7) | Int(byte & 0x7F)
                }
                offset += 1
                let suffixEnd = try nulTerminatedEnd(bytes, from: offset)
                let suffix = Array(bytes[offset..<suffixEnd])
                let keepCount = max(0, previousPathBytes.count - strip)
                var full = Array(previousPathBytes.prefix(keepCount))
                full.append(contentsOf: suffix)
                pathBytes = full
                entry.pathBytes = full
                previousPathBytes = full
                offset = suffixEnd + 1
            } else {
                let pathEnd: Int
                if nameLength < 0xFFF {
                    pathEnd = offset + nameLength
                    guard pathEnd <= bytes.count else {
                        throw GitError.index("index path is truncated")
                    }
                } else {
                    pathEnd = try nulTerminatedEnd(bytes, from: offset)
                }
                pathBytes = Array(bytes[offset..<pathEnd])
                entry.pathBytes = pathBytes
                previousPathBytes = pathBytes
                var consumed = pathEnd - entryStart
                var padding = 8 - (consumed % 8)
                if padding == 0 { padding = 8 }
                consumed += padding
                guard entryStart + consumed <= bytes.count else {
                    throw GitError.index("index entry padding is truncated")
                }
                offset = entryStart + consumed
            }
            entries.append(entry)
        }
        return GitIndex(entries: entries)
    }

    private static func nulTerminatedEnd(_ bytes: [UInt8], from offset: Int) throws -> Int {
        var index = offset
        while index < bytes.count {
            if bytes[index] == 0 { return index }
            index += 1
        }
        throw GitError.index("index path is not NUL-terminated")
    }

    // MARK: - Serializing

    /// Serializes sorted entries with the trailing SHA-1. Defaults to
    /// version 2 (version 3 when extended flags are needed); pass
    /// `version: 4` for prefix-compressed v4.
    public func serialized(version requestedVersion: Int? = nil) -> Data {
        var sorted = self
        sorted.sortEntries()
        let needsExtended = sorted.entries.contains(where: \.needsExtendedFlags)
        var version = requestedVersion ?? (needsExtended ? 3 : 2)
        if version < 3 && needsExtended { version = 3 }
        if !(2...4).contains(version) { version = 2 }

        var out = Data()
        out.append(contentsOf: [0x44, 0x49, 0x52, 0x43])  // DIRC
        out.appendBigEndian(UInt32(version))
        out.appendBigEndian(UInt32(sorted.entries.count))
        var previousPathBytes: [UInt8] = []

        for entry in sorted.entries {
            var fixed = Data()
            fixed.appendBigEndian(entry.ctimeSec)
            fixed.appendBigEndian(entry.ctimeNsec)
            fixed.appendBigEndian(entry.mtimeSec)
            fixed.appendBigEndian(entry.mtimeNsec)
            fixed.appendBigEndian(entry.dev)
            fixed.appendBigEndian(entry.ino)
            fixed.appendBigEndian(entry.mode)
            fixed.appendBigEndian(entry.uid)
            fixed.appendBigEndian(entry.gid)
            fixed.appendBigEndian(entry.size)
            fixed.append(GitHash.hexToData(entry.oidHex) ?? Data(count: 20))

            let pathBytes = entry.pathBytes
            let hasExtended = version >= 3 && entry.needsExtendedFlags
            var flags = entry.stage << 12
            if entry.assumeValid { flags |= 0x8000 }
            if hasExtended { flags |= 0x4000 }
            flags |= min(pathBytes.count, 0xFFF)
            fixed.appendBigEndian(UInt16(flags))
            if hasExtended {
                var extended = 0
                if entry.skipWorktree { extended |= 0x4000 }
                if entry.intentToAdd { extended |= 0x2000 }
                fixed.appendBigEndian(UInt16(extended))
            }

            if version == 4 {
                var common = 0
                let limit = min(previousPathBytes.count, pathBytes.count)
                while common < limit && previousPathBytes[common] == pathBytes[common] {
                    common += 1
                }
                let strip = previousPathBytes.count - common
                fixed.append(contentsOf: Self.encodeVarint(strip))
                fixed.append(contentsOf: pathBytes[common...])
                fixed.append(0)
                previousPathBytes = pathBytes
                out.append(fixed)
            } else {
                fixed.append(contentsOf: pathBytes)
                var padding = 8 - (fixed.count % 8)
                if padding == 0 { padding = 8 }
                fixed.append(contentsOf: repeatElement(UInt8(0), count: padding))
                previousPathBytes = pathBytes
                out.append(fixed)
            }
        }
        out.append(Data(GitHash.sha1(out)))
        return out
    }

    private static func encodeVarint(_ value: Int) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        while v >= 0x80 {
            out.append(UInt8(v & 0x7F) | 0x80)
            v = (v >> 7) - 1
        }
        out.append(UInt8(v))
        return out
    }
}

func lexicographicallyPrecedesBytes(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    let n = min(a.count, b.count)
    var i = 0
    while i < n {
        if a[i] != b[i] { return a[i] < b[i] }
        i += 1
    }
    return a.count < b.count
}

extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        append(contentsOf: [
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ])
    }

    mutating func appendBigEndian(_ value: UInt16) {
        append(contentsOf: [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }
}
