import Compression
import CryptoKit
import Darwin
// SHA-1 / zlib helpers and low-level filesystem support for KestrelGit.
import Foundation

// MARK: - Hashing

public enum GitHash {
    public static func sha1(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    public static func sha1(_ bytes: [UInt8]) -> [UInt8] {
        Array(sha1(Data(bytes)))
    }

    public static func hexString(_ data: Data) -> String {
        hexString([UInt8](data))
    }

    public static func hexString(_ bytes: [UInt8]) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Object id for `<type> <count>\0<data>`.
    public static func objectID(type: String, data: Data) -> String {
        var framed = Data("\(type) \(data.count)\0".utf8)
        framed.append(data)
        return hexString(sha1(framed))
    }

    public static func objectID(type: String, bytes: [UInt8]) -> String {
        objectID(type: type, data: Data(bytes))
    }

    /// Blob id a worktree file's bytes would have if staged (no filters).
    public static func blobID(for data: Data) -> String {
        objectID(type: "blob", data: data)
    }

    public static func blobID(for bytes: [UInt8]) -> String {
        blobID(for: Data(bytes))
    }

    public static func hexToData(_ hex: String) -> Data? {
        guard hex.count == 40, let bytes = hexToBytes(hex) else { return nil }
        return Data(bytes)
    }

    public static func hexToBytes(_ hex: String) -> [UInt8]? {
        let bytes = Array(hex.utf8)
        guard bytes.count == 40 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(20)
        var i = 0
        while i < 40 {
            guard let hi = hexNibble(bytes[i]), let lo = hexNibble(bytes[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexNibble(_ c: UInt8) -> UInt8? {
        if c >= 48 && c <= 57 { return c - 48 }
        if c >= 97 && c <= 102 { return c - 87 }
        if c >= 65 && c <= 70 { return c - 55 }
        return nil
    }

    public static func isHexOid(_ hex: String) -> Bool {
        hexToBytes(hex) != nil
    }

    public static func isZeroId(_ hex: String) -> Bool {
        !hex.isEmpty && hex.allSatisfy { $0 == "0" }
    }

    public static func zeroOid() -> String { String(repeating: "0", count: 40) }
    public static let emptyTreeHex = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
}

// MARK: - zlib

/// zlib wrapping around Apple's raw-DEFLATE codec (RFC 1950 framing).
public enum GitZlib {
    public static func inflate(_ src: Data, expectedSize: Int?) -> Data? {
        if let expectedSize {
            if expectedSize == 0 { return Data() }
            return inflateRaw(src, capacity: expectedSize)
        }
        guard src.count > 2 else { return nil }
        var capacity = max(1 << 16, src.count * 4)
        while capacity <= (1 << 28) {
            if let out = inflateRaw(src, capacity: capacity) {
                return out
            }
            capacity *= 2
        }
        return nil
    }

    public static func inflate(_ src: [UInt8], expectedSize: Int?) -> [UInt8]? {
        guard let data = inflate(Data(src), expectedSize: expectedSize) else { return nil }
        return [UInt8](data)
    }

    private static func inflateRaw(_ src: Data, capacity: Int) -> Data? {
        guard src.count > 2, capacity > 0 else { return nil }
        let stream = Data(src.dropFirst(2))
        var dst = Data(count: capacity)
        let written = dst.withUnsafeMutableBytes { dstPtr -> Int in
            stream.withUnsafeBytes { srcPtr in
                compression_decode_buffer(
                    dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    capacity,
                    srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    stream.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { return nil }
        return Data(dst.prefix(written))
    }

    public static func deflate(_ plain: Data) -> Data {
        if plain.isEmpty {
            // zlib header + raw empty stored block + Adler-32(empty = 1).
            return Data([0x78, 0x9c, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
        }
        var capacity = plain.count + plain.count / 10 + 65_536
        var raw = Data()
        while true {
            var dst = Data(count: capacity)
            let written = dst.withUnsafeMutableBytes { dstPtr -> Int in
                plain.withUnsafeBytes { srcPtr in
                    compression_encode_buffer(
                        dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        capacity,
                        srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        plain.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0 {
                raw = Data(dst.prefix(written))
                break
            }
            capacity *= 2
            if capacity > (1 << 28) { break }
        }
        var out = Data([0x78, 0x9C])
        out.append(raw)
        let adler = adler32(plain)
        out.append(contentsOf: [
            UInt8((adler >> 24) & 0xFF), UInt8((adler >> 16) & 0xFF),
            UInt8((adler >> 8) & 0xFF), UInt8(adler & 0xFF),
        ])
        return out
    }

    public static func deflate(_ bytes: [UInt8]) -> [UInt8] {
        [UInt8](deflate(Data(bytes)))
    }

    public static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        data.withUnsafeBytes { ptr in
            let base = ptr.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var index = 0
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

// MARK: - Low-level POSIX filesystem helpers

struct IOFailure: Error, CustomStringConvertible {
    var message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

func errnoString(_ code: Int32 = errno) -> String {
    String(cString: strerror(code))
}

struct POSIXStat {
    var mode: UInt32
    var size: Int64
    var ctimeSec: UInt32
    var ctimeNsec: UInt32
    var mtimeSec: UInt32
    var mtimeNsec: UInt32
    var dev: UInt32
    var ino: UInt32
    var uid: UInt32
    var gid: UInt32
    var permissions: UInt32
}

func lstatPath(_ path: String) -> POSIXStat? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return POSIXStat(
        mode: UInt32(info.st_mode),
        size: Int64(info.st_size),
        ctimeSec: UInt32(clamping: info.st_ctimespec.tv_sec),
        ctimeNsec: UInt32(clamping: info.st_ctimespec.tv_nsec),
        mtimeSec: UInt32(clamping: info.st_mtimespec.tv_sec),
        mtimeNsec: UInt32(clamping: info.st_mtimespec.tv_nsec),
        dev: UInt32(clamping: info.st_dev),
        ino: UInt32(clamping: info.st_ino),
        uid: info.st_uid,
        gid: info.st_gid,
        permissions: UInt32(info.st_mode) & 0o7777
    )
}

func isModeType(_ mode: UInt32, _ type: UInt32) -> Bool {
    (mode & 0o170000) == type
}
let modeTypeMask: UInt32 = 0o170000
let modeDirectory: UInt32 = 0o040000
let modeSymlink: UInt32 = 0o120000
let modeRegular: UInt32 = 0o100000

func lstatExists(_ path: String) -> Bool { lstatPath(path) != nil }
func lstatIsSymlink(_ path: String) -> Bool {
    guard let st = lstatPath(path) else { return false }
    return isModeType(st.mode, modeSymlink)
}
func lstatIsDirectory(_ path: String) -> Bool {
    guard let st = lstatPath(path) else { return false }
    return isModeType(st.mode, modeDirectory)
}
func lstatIsRegularFile(_ path: String) -> Bool {
    guard let st = lstatPath(path) else { return false }
    return isModeType(st.mode, modeRegular)
}

func readFileBytes(_ path: String) throws -> [UInt8] {
    let fd = open(path, O_RDONLY)
    if fd < 0 { throw IOFailure("read \(path): \(errnoString())") }
    defer { close(fd) }
    var out = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = chunk.withUnsafeMutableBytes { ptr in
            Darwin.read(fd, ptr.baseAddress!, ptr.count)
        }
        if n < 0 {
            if errno == EINTR { continue }
            throw IOFailure("read \(path): \(errnoString())")
        }
        if n == 0 { break }
        out.append(contentsOf: chunk[0..<n])
    }
    return out
}

func writeAll(fd: Int32, bytes: [UInt8], path: String) throws {
    var offset = 0
    while offset < bytes.count {
        let n = bytes.withUnsafeBytes { ptr in
            Darwin.write(fd, ptr.baseAddress!.advanced(by: offset), bytes.count - offset)
        }
        if n < 0 {
            if errno == EINTR { continue }
            throw IOFailure("write \(path): \(errnoString())")
        }
        offset += n
    }
}

func readLinkBytes(_ path: String) throws -> [UInt8] {
    var capacity = 256
    while true {
        var buf = [UInt8](repeating: 0, count: capacity)
        let n = buf.withUnsafeMutableBytes { ptr in
            path.withCString { cpath in
                Darwin.readlink(
                    cpath, ptr.baseAddress!.assumingMemoryBound(to: CChar.self), ptr.count)
            }
        }
        if n < 0 { throw IOFailure("readlink \(path): \(errnoString())") }
        if n < capacity { return Array(buf[0..<n]) }
        capacity *= 2
        if capacity > (1 << 20) { throw IOFailure("readlink \(path): target too long") }
    }
}

func createSymlinkBytes(target: [UInt8], at path: String) throws {
    var chars = target.map { CChar(bitPattern: $0) }
    chars.append(0)
    let result = path.withCString { cpath in
        chars.withUnsafeBufferPointer { tbuf in
            Darwin.symlink(tbuf.baseAddress!, cpath)
        }
    }
    if result != 0 { throw IOFailure("symlink \(path): \(errnoString())") }
}

func removeFileIfExists(_ path: String) throws {
    if Darwin.unlink(path) == 0 { return }
    if errno == ENOENT { return }
    throw IOFailure("remove \(path): \(errnoString())")
}

func createDirectoryAll(_ path: String) throws {
    do {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path), withIntermediateDirectories: true)
    } catch {
        throw IOFailure("create directory \(path): \(error.localizedDescription)")
    }
}

func chmodPath(_ path: String, _ mode: UInt32) -> Bool {
    Darwin.chmod(path, mode_t(mode)) == 0
}

func rmdirIfEmpty(_ path: String) -> Bool {
    Darwin.rmdir(path) == 0
}

// MARK: - Atomic file writes (repo.rs::write_atomic)

private let atomicCounterLock = NSLock()
private var atomicCounter: UInt64 = 0

func nextAtomicCounter() -> UInt64 {
    atomicCounterLock.lock()
    let value = atomicCounter
    atomicCounter &+= 1
    atomicCounterLock.unlock()
    return value
}

func atomicTempName(fileName: String) -> String {
    var name = ".kestrel-git-tmp-\(getpid())-\(nextAtomicCounter())-\(fileName)"
    let bytes = Array(name.utf8)
    if bytes.count > 200 {
        var end = 200
        while end > 0 && (bytes[end] & 0xC0) == 0x80 { end -= 1 }
        name = String(decoding: bytes[0..<end], as: UTF8.self)
    }
    return name
}

public func writeAtomic(_ path: String, data: Data) throws {
    try writeAtomicWithMode(path, bytes: [UInt8](data), modeOverride: nil)
}

public func writeAtomic(_ path: String, bytes: [UInt8]) throws {
    try writeAtomicWithMode(path, bytes: bytes, modeOverride: nil)
}

/// Atomically replaces `path` with `bytes`: sibling temp file, fsync,
/// optional permission override, rename, parent fsync. On failure the
/// temp is removed and the destination is untouched.
public func writeAtomicWithMode(_ path: String, data: Data, modeOverride: UInt32?) throws {
    try writeAtomicWithMode(path, bytes: [UInt8](data), modeOverride: modeOverride)
}

public func writeAtomicWithMode(_ path: String, bytes: [UInt8], modeOverride: UInt32?) throws {
    let nsPath = path as NSString
    let parent = nsPath.deletingLastPathComponent
    let fileName = nsPath.lastPathComponent
    guard !parent.isEmpty, !fileName.isEmpty else {
        throw IOFailure("path has no parent: \(path)")
    }

    var existingMode: UInt32? = nil
    if let override = modeOverride {
        existingMode = override & 0o7777
    } else if let st = lstatPath(path), isModeType(st.mode, modeRegular) {
        existingMode = st.permissions & 0o7777
    }

    var createdPath: String?
    var fd: Int32 = -1
    for _ in 0..<4096 {
        let candidate = parent + "/" + atomicTempName(fileName: fileName)
        let opened = open(candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o666))
        if opened >= 0 {
            fd = opened
            createdPath = candidate
            break
        }
        if errno == EEXIST { continue }
        throw IOFailure("create temp file in \(parent): \(errnoString())")
    }
    guard let tempPath = createdPath else {
        throw IOFailure("no free atomic temp name in \(parent)")
    }

    func cleanup() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        _ = Darwin.unlink(tempPath)
    }

    do {
        if let mode = existingMode {
            if fchmod(fd, mode_t(mode)) != 0 {
                throw IOFailure("chmod \(tempPath): \(errnoString())")
            }
        }
        try writeAll(fd: fd, bytes: bytes, path: tempPath)
        if fsync(fd) != 0 {
            throw IOFailure("fsync \(tempPath): \(errnoString())")
        }
        close(fd)
        fd = -1
        if Darwin.rename(tempPath, path) != 0 {
            throw IOFailure("rename \(tempPath): \(errnoString())")
        }
    } catch {
        cleanup()
        throw error
    }

    // Best-effort parent directory fsync.
    let dirFD = open(parent, O_RDONLY)
    if dirFD >= 0 {
        _ = fsync(dirFD)
        close(dirFD)
    }
}

// MARK: - Path helpers (repo.rs / stage.rs)

/// Refuses when any ancestor of `workDir/rel` strictly between the
/// worktree root and the final component is a symlink.
func refuseSymlinkedParentPath(workDir: String, rel: String) throws {
    let components = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard components.count > 1 else {
        // A single component must still be normal.
        if let only = components.first, only.isEmpty || only == "." || only == ".." {
            throw GitError.invalidPath("refusing to follow non-normal path component in \(rel)")
        }
        return
    }
    var current = workDir
    if current.hasSuffix("/") && current.count > 1 { current.removeLast() }
    for component in components.dropLast() {
        if component.isEmpty || component == "." || component == ".." {
            throw GitError.invalidPath("refusing to follow non-normal path component in \(rel)")
        }
        current += "/" + component
        if lstatIsSymlink(current) {
            throw GitError.invalidPath("refusing to follow symlinked parent directory in \(rel)")
        }
    }
}

func joinPath(_ base: String, _ rel: String) -> String {
    if base.hasSuffix("/") { return base + rel }
    return base + "/" + rel
}

func pruneEmptyParents(root: String, dir: String?) {
    guard var current = dir else { return }
    let rootNorm = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
    while true {
        let currentNorm =
            current.count > 1 && current.hasSuffix("/") ? String(current.dropLast()) : current
        if currentNorm == rootNorm { break }
        let prefix = rootNorm == "/" ? "/" : rootNorm + "/"
        if !currentNorm.hasPrefix(prefix) { break }
        if !rmdirIfEmpty(currentNorm) { break }
        current = (currentNorm as NSString).deletingLastPathComponent
        if current.isEmpty || current == "/" { break }
    }
}

// MARK: - Symlink-aware blob writes (transport.rs::write_blob_path)

func writeBlobPath(abs: String, data: [UInt8], modeBits: UInt32) throws {
    if modeBits == 0o120000 {
        _ = try? removeFileIfExists(abs)
        try createSymlinkBytes(target: data, at: abs)
        return
    }
    try writeAtomic(abs, bytes: data)
    guard let st = lstatPath(abs), isModeType(st.mode, modeRegular) else { return }
    let mode = st.permissions & 0o7777
    let wantExec = modeBits == 0o100755
    let hasExec = (mode & 0o111) != 0
    if wantExec != hasExec {
        let adjusted = wantExec ? (mode | 0o111) : (mode & ~0o111)
        _ = chmodPath(abs, adjusted)
    }
}

/// Byte-path counterpart of `write_blob_path` in transport.rs.
func writeBlobPathBytes(abs: [UInt8], data: [UInt8], modeBits: UInt32) throws {
    if modeBits == 0o120000 {
        _ = try? removeFileIfExistsBytes(abs)
        try createSymlinkBytesRaw(target: data, at: abs)
        return
    }
    try writeAtomicBytes(abs, bytes: data)
    guard let st = lstatBytes(abs), isModeType(st.mode, modeRegular) else { return }
    let mode = st.permissions & 0o7777
    let wantExec = modeBits == 0o100755
    let hasExec = (mode & 0o111) != 0
    if wantExec != hasExec {
        let adjusted = wantExec ? (mode | 0o111) : (mode & ~0o111)
        _ = chmodPathBytes(abs, adjusted)
    }
}

// MARK: - Lock ownership / stale-lock policy

/// Extended attribute recording the PID that created a Kestrel lock file.
/// Locks without this attribute are treated as foreign/unknown and are
/// never deleted. Locks carrying it are reclaimed only when that PID is
/// no longer alive (ESRCH). A lock owned by a live PID (including our own)
/// is always preserved and surfaced as locked.
let lockOwnerXattrName = "com.willcraig.kestrel.lock.pid"

enum LockOpenFailure: Error, Equatable {
    case exists
    case failed(Int32)
}

func setLockOwnerPid(_ path: String, pid: Int32 = getpid()) {
    let value = String(pid)
    _ = path.withCString { cpath in
        value.withCString { cvalue in
            setxattr(cpath, lockOwnerXattrName, cvalue, strlen(cvalue), 0, 0)
        }
    }
}

func lockOwnerPid(_ path: String) -> Int32? {
    let size = path.withCString { cpath in
        getxattr(cpath, lockOwnerXattrName, nil, 0, 0, 0)
    }
    guard size > 0, size < 64 else { return nil }
    var buffer = [CChar](repeating: 0, count: size + 1)
    let read = path.withCString { cpath in
        buffer.withUnsafeMutableBufferPointer { pointer in
            getxattr(cpath, lockOwnerXattrName, pointer.baseAddress, size, 0, 0)
        }
    }
    guard read == size else { return nil }
    let text = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
    return Int32(text)
}

func clearLockOwnerPid(_ path: String) {
    _ = path.withCString { cpath in
        removexattr(cpath, lockOwnerXattrName, 0)
    }
}

func isProcessAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

/// Reclaims `path` only when it is our lock file (regular file carrying
/// the Kestrel owner xattr) whose recorded PID is dead. Returns true when
/// the stale lock was removed. Never touches symlinks, directories,
/// foreign lock files, or locks owned by a live process.
func reclaimStaleLock(_ path: String) -> Bool {
    guard let first = lstatPath(path), isModeType(first.mode, modeRegular) else {
        return false
    }
    guard let pid = lockOwnerPid(path), pid > 0, !isProcessAlive(pid) else {
        return false
    }
    // Re-check the inode before unlinking so a lock file that was already
    // reclaimed and re-created by a live process is left alone.
    guard let second = lstatPath(path), isModeType(second.mode, modeRegular),
        second.ino == first.ino, second.dev == first.dev
    else {
        return false
    }
    if Darwin.unlink(path) == 0 { return true }
    return errno == ENOENT
}

/// Opens `path` as an exclusive `.lock` file (`O_CREAT|O_EXCL|O_NOFOLLOW`),
/// reclaims a proven-stale Kestrel lock once, and tags ownership with the
/// current PID. Existing symlinks/foreign locks/live-PID locks fail with
/// `.exists` and are left untouched.
func openExclusiveLock(path: String, mode: mode_t = 0o666) -> Result<Int32, LockOpenFailure> {
    for attempt in 0..<2 {
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode)
        if fd >= 0 {
            setLockOwnerPid(path)
            return .success(fd)
        }
        let code = errno
        if code == EEXIST {
            if attempt == 0, reclaimStaleLock(path) { continue }
            return .failure(.exists)
        }
        return .failure(.failed(code))
    }
    return .failure(.exists)
}
