import Darwin
import Foundation

/// One `.git/index` entry: cached stat data, the staged blob id, and
/// flags. Written as index version 2 (version 3 when extended flags
/// are present); versions 2, 3, and 4 are read.
struct GitIndexEntry: Equatable {
    var ctimeSec: UInt32 = 0
    var ctimeNsec: UInt32 = 0
    var mtimeSec: UInt32 = 0
    var mtimeNsec: UInt32 = 0
    var dev: UInt32 = 0
    var ino: UInt32 = 0
    /// Git mode: 0o100644, 0o100755, 0o120000 (symlink), 0o160000 (gitlink).
    var mode: UInt32 = 0o100644
    var uid: UInt32 = 0
    var gid: UInt32 = 0
    /// File size at stage time, truncated to u32 like git.
    var size: UInt32 = 0
    var oidHex: String
    /// 0 = merged, 1/2/3 = conflict base/ours/theirs.
    var stage: Int = 0
    var assumeValid: Bool = false
    var skipWorktree: Bool = false
    var intentToAdd: Bool = false
    var path: String

    init(oidHex: String, path: String, mode: UInt32 = 0o100644, stage: Int = 0) {
        self.oidHex = oidHex
        self.path = path
        self.mode = mode
        self.stage = max(0, min(3, stage))
    }

    var needsExtendedFlags: Bool { skipWorktree || intentToAdd }

    /// Type kind for type-change detection, mirroring core's
    /// `mode_kind`: exec-bit flips stay `regular`.
    enum Kind: Equatable {
        case regular
        case symlink
        case gitlink
    }

    var kind: Kind {
        if mode == 0o120000 { return .symlink }
        if mode == 0o160000 { return .gitlink }
        return .regular
    }
}

/// The parsed (and serializable) git index.
struct GitIndex: Equatable {
    var entries: [GitIndexEntry] = []

    init(entries: [GitIndexEntry] = []) {
        self.entries = entries
    }

    // MARK: - Lookup / mutation

    func entry(forPath path: String) -> GitIndexEntry? {
        entries.first { $0.path == path && $0.stage == 0 }
    }

    func stages(forPath path: String) -> [GitIndexEntry] {
        entries.filter { $0.path == path }
    }

    func isConflicted(path: String) -> Bool {
        entries.contains { $0.path == path && $0.stage > 0 }
    }

    /// Inserts or replaces the stage-0 entry for `path` (dropping
    /// conflict stages), keeping entries sorted.
    mutating func upsert(_ entry: GitIndexEntry) {
        entries.removeAll { $0.path == entry.path && $0.stage == 0 }
        if entry.stage == 0 {
            entries.removeAll { $0.path == entry.path && $0.stage > 0 }
        }
        entries.append(entry)
        sortEntries()
    }

    mutating func removeAll(forPath path: String) {
        entries.removeAll { $0.path == path }
    }

    mutating func sortEntries() {
        entries.sort {
            if $0.path != $1.path { return $0.path < $1.path }
            return $0.stage < $1.stage
        }
    }

    // MARK: - Parsing

    /// Parses index bytes (versions 2/3/4), verifying the trailing
    /// SHA-1. Extensions between the last entry and the checksum are
    /// skipped — they are caches (TREE, REUC, …) git rebuilds, and
    /// dropping them on the next write is safe.
    static func parse(_ data: Data) throws -> GitIndex {
        guard data.count >= 12 + 20 else {
            throw GitError.corruptObject("index is too short")
        }
        let body = Data(data.dropLast(20))
        let expectedChecksum = Data(data.suffix(20))
        guard GitHash.sha1(body) == expectedChecksum else {
            throw GitError.corruptObject("index checksum mismatch")
        }
        guard body[0] == 0x44, body[1] == 0x49, body[2] == 0x52, body[3] == 0x43 else {
            throw GitError.corruptObject("index does not start with DIRC")
        }
        func be32(_ offset: Int) -> Int {
            (Int(body[offset]) << 24) | (Int(body[offset + 1]) << 16)
                | (Int(body[offset + 2]) << 8) | Int(body[offset + 3])
        }
        func be32u(_ offset: Int) -> UInt32 { UInt32(be32(offset)) }
        let version = be32(4)
        guard (2...4).contains(version) else {
            throw GitError.unsupportedIndexVersion(UInt32(version))
        }
        let count = be32(8)

        var entries: [GitIndexEntry] = []
        entries.reserveCapacity(count)
        var offset = 12
        var previousPath = ""

        for _ in 0..<count {
            guard offset + 62 <= body.count else {
                throw GitError.corruptObject("index entry is truncated")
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
            entry.oidHex = GitHash.hexString(Data(body[(offset + 40)..<(offset + 60)]))
            let flags = (Int(body[offset + 60]) << 8) | Int(body[offset + 61])
            entry.assumeValid = flags & 0x8000 != 0
            entry.stage = (flags >> 12) & 0x3
            let nameLength = flags & 0x0FFF
            offset += 62

            if flags & 0x4000 != 0 {
                // Extended flags (v3+): bit 14 skip-worktree, bit 13 intent-to-add.
                guard offset + 2 <= body.count else {
                    throw GitError.corruptObject("index extended flags are truncated")
                }
                let extended = (Int(body[offset]) << 8) | Int(body[offset + 1])
                entry.skipWorktree = extended & 0x4000 != 0
                entry.intentToAdd = extended & 0x2000 != 0
                if entry.intentToAdd || GitHash.isZeroID(entry.oidHex) {
                    entry.intentToAdd = entry.intentToAdd || GitHash.isZeroID(entry.oidHex)
                }
                offset += 2
            } else if GitHash.isZeroID(entry.oidHex) {
                entry.intentToAdd = true
            }

            let path: String
            if version == 4 {
                // Prefix compression: varint chars to strip from the
                // previous path, then a NUL-terminated suffix.
                var strip = 0
                var byte = body[offset]
                strip = Int(byte & 0x7F)
                while byte & 0x80 != 0 {
                    offset += 1
                    guard offset < body.count else {
                        throw GitError.corruptObject("index v4 path is truncated")
                    }
                    byte = body[offset]
                    strip = ((strip + 1) << 7) | Int(byte & 0x7F)
                }
                offset += 1
                let suffixEnd = try nulTerminatedEnd(body, from: offset)
                let suffix = String(decoding: body[offset..<suffixEnd], as: UTF8.self)
                let keepCount = max(0, previousPath.utf8.count - strip)
                let prefix = String(decoding: Array(previousPath.utf8).prefix(keepCount), as: UTF8.self)
                path = prefix + suffix
                offset = suffixEnd + 1
            } else {
                let pathEnd: Int
                if nameLength < 0xFFF {
                    pathEnd = offset + nameLength
                    guard pathEnd <= body.count else {
                        throw GitError.corruptObject("index path is truncated")
                    }
                } else {
                    pathEnd = try nulTerminatedEnd(body, from: offset)
                }
                path = String(decoding: body[offset..<pathEnd], as: UTF8.self)
                let consumed = pathEnd - offset
                // v2/v3 entries are NUL-padded to a multiple of 8
                // bytes from the entry start, with at least one NUL.
                var entryLength = (offset - entryStart) + consumed
                entryLength += 8 - (entryLength % 8)
                offset = entryStart + entryLength
            }
            entry.path = path
            previousPath = path
            entries.append(entry)
        }

        return GitIndex(entries: entries)
    }

    private static func nulTerminatedEnd(_ data: Data, from offset: Int) throws -> Int {
        var index = offset
        while index < data.count {
            if data[index] == 0 { return index }
            index += 1
        }
        throw GitError.corruptObject("index path is not NUL-terminated")
    }

    // MARK: - Serializing

    /// Serializes as version 2 (or 3 when extended flags are needed),
    /// sorted, with the trailing SHA-1. Extensions are dropped.
    func serialized() -> Data {
        var sorted = self
        sorted.sortEntries()
        let needsExtended = sorted.entries.contains(where: \.needsExtendedFlags)
        let version = needsExtended ? 3 : 2

        var out = Data()
        out.append(contentsOf: [0x44, 0x49, 0x52, 0x43]) // DIRC
        out.append(bigEndian: UInt32(version))
        out.append(bigEndian: UInt32(sorted.entries.count))

        for entry in sorted.entries {
            var fixed = Data()
            fixed.append(bigEndian: entry.ctimeSec)
            fixed.append(bigEndian: entry.ctimeNsec)
            fixed.append(bigEndian: entry.mtimeSec)
            fixed.append(bigEndian: entry.mtimeNsec)
            fixed.append(bigEndian: entry.dev)
            fixed.append(bigEndian: entry.ino)
            fixed.append(bigEndian: entry.mode)
            fixed.append(bigEndian: entry.uid)
            fixed.append(bigEndian: entry.gid)
            fixed.append(bigEndian: entry.size)
            fixed.append(GitHash.hexToData(entry.oidHex) ?? Data(count: 20))

            let pathBytes = Array(entry.path.utf8)
            var flags = entry.stage << 12
            if entry.assumeValid { flags |= 0x8000 }
            if needsExtended { flags |= 0x4000 }
            flags |= min(pathBytes.count, 0xFFF)
            fixed.append(bigEndian: UInt16(flags))
            if needsExtended {
                var extended = 0
                if entry.skipWorktree { extended |= 0x4000 }
                if entry.intentToAdd { extended |= 0x2000 }
                fixed.append(bigEndian: UInt16(extended))
            }
            fixed.append(contentsOf: pathBytes)

            // Pad with NULs to a multiple of 8 from the entry start,
            // always at least one terminator byte.
            var padding = 8 - (fixed.count % 8)
            if padding == 0 { padding = 8 }
            fixed.append(contentsOf: repeatElement(UInt8(0), count: padding))
            out.append(fixed)
        }

        out.append(GitHash.sha1(out))
        return out
    }
}

private extension Data {
    mutating func append(bigEndian value: UInt32) {
        append(contentsOf: [
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
        ])
    }

    mutating func append(bigEndian value: UInt16) {
        append(contentsOf: [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }
}

extension GitIndexEntry {
    /// Captures stat data for a worktree file (lstat semantics: a
    /// symlink records the link itself). Returns nil for directories
    /// and special files.
    static func stat(for url: URL) -> (mode: UInt32, size: UInt32, ctimeSec: UInt32, ctimeNsec: UInt32, mtimeSec: UInt32, mtimeNsec: UInt32, dev: UInt32, ino: UInt32, uid: UInt32, gid: UInt32)? {
        var info = Darwin.stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return nil }
        let kind = info.st_mode & Darwin.S_IFMT
        let mode: UInt32
        if kind == Darwin.S_IFREG {
            mode = (info.st_mode & 0o111) != 0 ? 0o100755 : 0o100644
        } else if kind == Darwin.S_IFLNK {
            mode = 0o120000
        } else {
            return nil
        }
        return (
            mode: mode,
            size: UInt32(clamping: info.st_size),
            ctimeSec: UInt32(clamping: info.st_ctimespec.tv_sec),
            ctimeNsec: UInt32(clamping: info.st_ctimespec.tv_nsec),
            mtimeSec: UInt32(clamping: info.st_mtimespec.tv_sec),
            mtimeNsec: UInt32(clamping: info.st_mtimespec.tv_nsec),
            dev: UInt32(clamping: info.st_dev),
            ino: UInt32(clamping: info.st_ino),
            uid: info.st_uid,
            gid: info.st_gid
        )
    }

    /// Builds an entry for `url` staged with blob `oidHex`, carrying
    /// the file's current stat data (so later status scans can take
    /// the stat fast-path).
    static func stagedEntry(for url: URL, path: String, oidHex: String) -> GitIndexEntry {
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
