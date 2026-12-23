import Darwin
// Raw-byte filesystem path helpers. Git paths are byte strings on Unix:
// non-UTF-8 names cannot round-trip through Swift String, so all
// repository-internal path handling uses `[UInt8]` and POSIX calls with
// byte paths. Swift `String` accessors remain lossy display views.
import Foundation

typealias BytePath = [UInt8]

@inline(__always)
func withByteCPath<R>(_ bytes: [UInt8], _ body: (UnsafePointer<CChar>) -> R) -> R {
    var chars = [CChar]()
    chars.reserveCapacity(bytes.count + 1)
    for byte in bytes {
        chars.append(CChar(bitPattern: byte))
    }
    chars.append(0)
    return chars.withUnsafeBufferPointer { buffer in
        body(buffer.baseAddress!)
    }
}

func joinBytes(_ base: [UInt8], _ rel: [UInt8]) -> [UInt8] {
    if base.isEmpty { return rel }
    var out = base
    if out.last != UInt8(ascii: "/") { out.append(UInt8(ascii: "/")) }
    out.append(contentsOf: rel)
    return out
}

func joinStringBytes(_ base: String, _ rel: [UInt8]) -> [UInt8] {
    joinBytes(Array(base.utf8), rel)
}

func displayPath(_ bytes: [UInt8]) -> String {
    String(decoding: bytes, as: UTF8.self)
}

func lstatBytes(_ path: [UInt8]) -> POSIXStat? {
    var info = stat()
    let result = withByteCPath(path) { lstat($0, &info) }
    guard result == 0 else { return nil }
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

func lstatExistsBytes(_ path: [UInt8]) -> Bool { lstatBytes(path) != nil }

func lstatIsSymlinkBytes(_ path: [UInt8]) -> Bool {
    guard let st = lstatBytes(path) else { return false }
    return isModeType(st.mode, modeSymlink)
}

func lstatIsDirectoryBytes(_ path: [UInt8]) -> Bool {
    guard let st = lstatBytes(path) else { return false }
    return isModeType(st.mode, modeDirectory)
}

func readFileBytesRaw(_ path: [UInt8]) throws -> [UInt8] {
    let fd = withByteCPath(path) { open($0, O_RDONLY | O_NOFOLLOW) }
    if fd < 0 { throw IOFailure("read \(displayPath(path)): \(errnoString())") }
    defer { close(fd) }
    var out = [UInt8]()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = chunk.withUnsafeMutableBytes { ptr in
            Darwin.read(fd, ptr.baseAddress!, ptr.count)
        }
        if n < 0 {
            if errno == EINTR { continue }
            throw IOFailure("read \(displayPath(path)): \(errnoString())")
        }
        if n == 0 { break }
        out.append(contentsOf: chunk[0..<n])
    }
    return out
}

func readLinkBytesRaw(_ path: [UInt8]) throws -> [UInt8] {
    var capacity = 256
    while true {
        var buf = [UInt8](repeating: 0, count: capacity)
        let n = buf.withUnsafeMutableBytes { ptr in
            withByteCPath(path) { cpath in
                Darwin.readlink(
                    cpath, ptr.baseAddress!.assumingMemoryBound(to: CChar.self), ptr.count)
            }
        }
        if n < 0 { throw IOFailure("readlink \(displayPath(path)): \(errnoString())") }
        if n < capacity { return Array(buf[0..<n]) }
        capacity *= 2
        if capacity > (1 << 20) {
            throw IOFailure("readlink \(displayPath(path)): target too long")
        }
    }
}

func createSymlinkBytesRaw(target: [UInt8], at path: [UInt8]) throws {
    var chars = target.map { CChar(bitPattern: $0) }
    chars.append(0)
    let result = withByteCPath(path) { cpath in
        chars.withUnsafeBufferPointer { tbuf in
            Darwin.symlink(tbuf.baseAddress!, cpath)
        }
    }
    if result != 0 { throw IOFailure("symlink \(displayPath(path)): \(errnoString())") }
}

func removeFileIfExistsBytes(_ path: [UInt8]) throws {
    if withByteCPath(path, { Darwin.unlink($0) }) == 0 { return }
    if errno == ENOENT { return }
    throw IOFailure("remove \(displayPath(path)): \(errnoString())")
}

func chmodPathBytes(_ path: [UInt8], _ mode: UInt32) -> Bool {
    withByteCPath(path) { Darwin.chmod($0, mode_t(mode)) } == 0
}

func createDirectoryAllBytes(_ path: [UInt8]) throws {
    if path.isEmpty { return }
    var prefix: [UInt8] = []
    var index = 0
    if path.first == UInt8(ascii: "/") {
        prefix = [UInt8(ascii: "/")]
        index = 1
    }
    while index < path.count {
        while index < path.count && path[index] == UInt8(ascii: "/") { index += 1 }
        let start = index
        while index < path.count && path[index] != UInt8(ascii: "/") { index += 1 }
        if start == index { break }
        let component = Array(path[start..<index])
        if prefix.isEmpty {
            prefix = component
        } else if prefix.last == UInt8(ascii: "/") {
            prefix.append(contentsOf: component)
        } else {
            prefix.append(UInt8(ascii: "/"))
            prefix.append(contentsOf: component)
        }
        if let st = lstatBytes(prefix) {
            if !isModeType(st.mode, modeDirectory) && !directoryFollowsSymlinkBytes(prefix) {
                throw IOFailure(
                    "create directory \(displayPath(path)): \(displayPath(prefix)) is not a directory"
                )
            }
        } else {
            let result = withByteCPath(prefix) { mkdir($0, 0o777) }
            if result != 0 && errno != EEXIST {
                throw IOFailure("create directory \(displayPath(path)): \(errnoString())")
            }
            if let st = lstatBytes(prefix), !isModeType(st.mode, modeDirectory),
                !directoryFollowsSymlinkBytes(prefix)
            {
                throw IOFailure(
                    "create directory \(displayPath(path)): \(displayPath(prefix)) is not a directory"
                )
            }
        }
    }
}

func writeAllBytes(fd: Int32, bytes: [UInt8], path: [UInt8]) throws {
    try writeAll(fd: fd, bytes: bytes, path: displayPath(path))
}

/// Byte-path counterpart of `writeAtomicWithMode`.
func writeAtomicBytes(
    _ path: [UInt8],
    bytes: [UInt8],
    modeOverride: UInt32? = nil
) throws {
    var slash = path.count - 1
    while slash >= 0 && path[slash] != UInt8(ascii: "/") { slash -= 1 }
    guard slash > 0 else {
        throw IOFailure("path has no parent: \(displayPath(path))")
    }
    let parent = Array(path[0..<slash])
    let fileName = Array(path[(slash + 1)...])
    guard !fileName.isEmpty else {
        throw IOFailure("path has no file name: \(displayPath(path))")
    }
    let fileNameString = displayPath(fileName)

    var existingMode: UInt32?
    if let override = modeOverride {
        existingMode = override & 0o7777
    } else if let st = lstatBytes(path), isModeType(st.mode, modeRegular) {
        existingMode = st.permissions & 0o7777
    }

    var createdPath: [UInt8]?
    var fd: Int32 = -1
    for _ in 0..<4096 {
        let tempName = Array(atomicTempName(fileName: fileNameString).utf8)
        let candidate = joinBytes(parent, tempName)
        let opened = withByteCPath(candidate) {
            open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o666))
        }
        if opened >= 0 {
            fd = opened
            createdPath = candidate
            break
        }
        if errno == EEXIST { continue }
        throw IOFailure("create temp file in \(displayPath(parent)): \(errnoString())")
    }
    guard let tempPath = createdPath else {
        throw IOFailure("no free atomic temp name in \(displayPath(parent))")
    }

    do {
        if let mode = existingMode {
            if fchmod(fd, mode_t(mode)) != 0 {
                throw IOFailure("chmod \(displayPath(tempPath)): \(errnoString())")
            }
        }
        try writeAllBytes(fd: fd, bytes: bytes, path: tempPath)
        if fsync(fd) != 0 {
            throw IOFailure("fsync \(displayPath(tempPath)): \(errnoString())")
        }
        close(fd)
        fd = -1
        let renameResult = withByteCPath(tempPath) { src in
            withByteCPath(path) { dst in
                Darwin.rename(src, dst)
            }
        }
        if renameResult != 0 {
            throw IOFailure("rename \(displayPath(tempPath)): \(errnoString())")
        }
    } catch {
        if fd >= 0 { close(fd) }
        _ = withByteCPath(tempPath) { Darwin.unlink($0) }
        throw error
    }

    let dirFD = withByteCPath(parent) { open($0, O_RDONLY) }
    if dirFD >= 0 {
        _ = fsync(dirFD)
        close(dirFD)
    }
}

func refuseSymlinkedParentPathBytes(workDir: [UInt8], rel: [UInt8]) throws {
    let components = rel.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    let parts = components.map { Array($0) }
    guard !parts.isEmpty else {
        throw GitError.invalidPath("refusing to follow empty path")
    }
    if parts.count > 1 {
        var current = workDir
        if current.last == UInt8(ascii: "/") && current.count > 1 { current.removeLast() }
        for component in parts.dropLast() {
            if component.isEmpty || component == [UInt8(ascii: ".")]
                || (component.count == 2 && component[0] == UInt8(ascii: ".")
                    && component[1] == UInt8(ascii: "."))
            {
                throw GitError.invalidPath(
                    "refusing to follow non-normal path component in \(displayPath(rel))")
            }
            current = joinBytes(current, component)
            if lstatIsSymlinkBytes(current) {
                throw GitError.invalidPath(
                    "refusing to follow symlinked parent directory in \(displayPath(rel))")
            }
        }
    } else if let only = parts.first {
        if only.isEmpty || only == [UInt8(ascii: ".")]
            || (only.count == 2 && only[0] == UInt8(ascii: ".") && only[1] == UInt8(ascii: "."))
        {
            throw GitError.invalidPath(
                "refusing to follow non-normal path component in \(displayPath(rel))")
        }
    }
}

func pruneEmptyParentsBytes(root: [UInt8], dir initialDir: [UInt8]?) {
    guard var current = initialDir, !current.isEmpty else { return }
    var rootNorm = root
    if rootNorm.count > 1 && rootNorm.last == UInt8(ascii: "/") { rootNorm.removeLast() }
    while true {
        if current.count > 1 && current.last == UInt8(ascii: "/") { current.removeLast() }
        if current == rootNorm { break }
        let hasRootPrefix: Bool
        if rootNorm == [UInt8(ascii: "/")] {
            hasRootPrefix = current.first == UInt8(ascii: "/")
        } else {
            let prefix = rootNorm + [UInt8(ascii: "/")]
            hasRootPrefix = current.starts(with: prefix)
        }
        if !hasRootPrefix { break }
        if withByteCPath(current, { Darwin.rmdir($0) }) != 0 { break }
        let parent = (displayPath(current) as NSString).deletingLastPathComponent
        current = Array(parent.utf8)
        if current.isEmpty || current == [UInt8(ascii: "/")] { break }
    }
}

/// Raw directory entry names (excluding `.` and `..`) using POSIX
/// `opendir`/`readdir` so non-UTF-8 names are preserved byte-for-byte.
func directoryEntryNamesBytes(_ directory: [UInt8]) -> [[UInt8]]? {
    guard let dir = withByteCPath(directory, { opendir($0) }) else { return nil }
    defer { closedir(dir) }
    var names: [[UInt8]] = []
    while let entry = readdir(dir) {
        let rawName = withUnsafeBytes(of: entry.pointee.d_name) { raw -> [UInt8] in
            let bytes = raw.bindMemory(to: UInt8.self)
            var out: [UInt8] = []
            for byte in bytes {
                if byte == 0 { break }
                out.append(byte)
            }
            return out
        }
        if rawName == [UInt8(ascii: ".")] || rawName == [UInt8(ascii: "."), UInt8(ascii: ".")] {
            continue
        }
        names.append(rawName)
    }
    return names
}

func parentPathBytes(_ path: [UInt8]) -> [UInt8] {
    var index = path.count - 1
    while index >= 0 && path[index] != UInt8(ascii: "/") { index -= 1 }
    if index <= 0 { return [] }
    return Array(path[0..<index])
}

func splitPathComponentsBytes(_ path: [UInt8]) -> [[UInt8]] {
    path.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { Array($0) }
}

private func directoryFollowsSymlinkBytes(_ path: [UInt8]) -> Bool {
    var info = stat()
    let result = withByteCPath(path) { stat($0, &info) }
    return result == 0 && isModeType(UInt32(info.st_mode), modeDirectory)
}

func removeDirectoryTreeBytes(_ path: [UInt8]) throws {
    if let names = directoryEntryNamesBytes(path) {
        for name in names {
            let child = joinBytes(path, name)
            if let st = lstatBytes(child), (st.mode & 0o170000) == 0o040000 {
                try removeDirectoryTreeBytes(child)
            } else {
                try removeFileIfExistsBytes(child)
            }
        }
    }
    if withByteCPath(path, { rmdir($0) }) != 0 && errno != ENOENT {
        throw IOFailure("remove directory \(displayPath(path)): \(errnoString())")
    }
}
