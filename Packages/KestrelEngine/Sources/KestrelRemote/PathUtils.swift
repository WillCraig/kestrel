// POSIX path helpers shared by the daemon roots confinement and remote fs
// resolution. Pure string normalization plus small lstat/stat/realpath
// wrappers matching the Rust `std::fs`/`Path` semantics the remote crate
// relies on.
import Foundation
import Darwin

/// Splits a path into raw components, dropping empty components (so `//`
/// collapses the way `Path::components` does). `.` and `..` are preserved.
func splitRawComponents(_ path: String) -> [String] {
    path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
}

/// Joins one component onto a normalized base path.
func pathJoin(_ base: String, _ part: String) -> String {
    if base.isEmpty { return part }
    if base == "/" { return "/" + part }
    return base + "/" + part
}

/// Parent directory of a path (`"/a/b"` -> `"/a"`, `"/a"` -> `"/"`,
/// `"a"` -> `""`). Clamps at the filesystem root like `PathBuf::pop`.
func pathParent(_ path: String) -> String {
    if path.isEmpty || path == "/" { return path }
    let absolute = path.hasPrefix("/")
    var comps = splitRawComponents(path)
    if !comps.isEmpty { comps.removeLast() }
    if absolute { return "/" + comps.joined(separator: "/") }
    return comps.joined(separator: "/")
}

/// Lexical `.`/`..` normalization (no filesystem access), clamping at the
/// filesystem root.
func lexicalNormalize(_ path: String) -> String {
    let absolute = path.hasPrefix("/")
    var out: [String] = []
    for component in splitRawComponents(path) {
        switch component {
        case ".":
            continue
        case "..":
            if !out.isEmpty { out.removeLast() }
        default:
            out.append(component)
        }
    }
    if absolute {
        return "/" + out.joined(separator: "/")
    }
    return out.joined(separator: "/")
}

/// Component-wise containment: `path` equals `root` or lies under it.
func isPathWithin(_ path: String, root: String) -> Bool {
    if path == root { return true }
    if root == "/" { return path.hasPrefix("/") }
    return path.hasPrefix(root + "/")
}

/// Strips a component-wise prefix, returning the remaining components.
func relativeComponents(of path: String, under prefix: String) -> [String]? {
    let pathComps = splitRawComponents(path)
    let prefixComps = splitRawComponents(prefix)
    guard pathComps.count >= prefixComps.count else { return nil }
    for (a, b) in zip(pathComps, prefixComps) where a != b {
        return nil
    }
    return Array(pathComps.dropFirst(prefixComps.count))
}

/// `realpath(3)` wrapper: canonical absolute path with symlinks resolved,
/// or `nil` when the path does not exist / cannot be resolved. Rejects
/// embedded NUL bytes before bridging to C.
func realpathString(_ path: String) -> String? {
    guard !path.utf8.contains(0) else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
    let result: UnsafeMutablePointer<CChar>? = path.withCString { cPath in
        buffer.withUnsafeMutableBufferPointer { ptr in
            realpath(cPath, ptr.baseAddress)
        }
    }
    guard result != nil else { return nil }
    return String(cString: buffer)
}

private func statStruct(_ path: String, follow: Bool) -> stat? {
    guard !path.utf8.contains(0) else { return nil }
    var st = stat()
    let rc: Int32 = path.withCString { cPath in
        if follow {
            return stat(cPath, &st)
        }
        return lstat(cPath, &st)
    }
    return rc == 0 ? st : nil
}

/// Whether the path exists (without following a final symlink).
func lstatExists(_ path: String) -> Bool {
    statStruct(path, follow: false) != nil
}

/// Whether the path exists when symlinks are followed.
func pathExists(_ path: String) -> Bool {
    statStruct(path, follow: true) != nil
}

/// Whether the final component is a symbolic link.
func isSymlink(_ path: String) -> Bool {
    guard let st = statStruct(path, follow: false) else { return false }
    return (st.st_mode & S_IFMT) == S_IFLNK
}

/// Whether the path is a directory (following symlinks).
func isDirectory(_ path: String) -> Bool {
    guard let st = statStruct(path, follow: true) else { return false }
    return (st.st_mode & S_IFMT) == S_IFDIR
}

/// Whether the path is a regular file (following symlinks).
func isRegularFile(_ path: String) -> Bool {
    guard let st = statStruct(path, follow: true) else { return false }
    return (st.st_mode & S_IFMT) == S_IFREG
}
