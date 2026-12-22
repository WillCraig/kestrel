// Daemon project roots and the `--root` containment check.
// Ported from core/crates/remote/src/roots.rs.
import Foundation
import Darwin

/// The daemon's configured project roots: canonicalized absolute
/// directories, deduplicated, in `--root` order. The first root is the
/// base for relative paths and for a missing cwd.
public struct RootSet: Equatable, Sendable {
    public private(set) var roots: [String]

    /// The first root: base for relative paths and a missing cwd.
    public var firstRoot: String { roots[0] }

    /// Builds a root set from `--root` values: `~` is expanded, relative
    /// values resolve against the daemon's working directory, every root
    /// must exist and be a directory, and roots are canonicalized
    /// (symlinks resolved) and deduplicated in order.
    public init(roots: [String]) throws {
        var out: [String] = []
        let cwd = FileManager.default.currentDirectoryPath
        for root in roots {
            let expanded = expandTildeHome(root)
            let absolute: String
            if expanded.hasPrefix("/") {
                absolute = expanded
            } else {
                guard !cwd.isEmpty else {
                    throw RootError.io(path: ".", message: "cannot determine current directory")
                }
                absolute = pathJoin(cwd, expanded)
            }
            guard let canonical = realpathString(absolute) else {
                let code = errno
                if !lstatExists(absolute) {
                    throw RootError.missing(absolute)
                }
                throw RootError.io(
                    path: absolute, message: String(cString: strerror(code)))
            }
            if !isDirectory(canonical) {
                throw RootError.notADirectory(canonical)
            }
            if !out.contains(canonical) {
                out.append(canonical)
            }
        }
        if out.isEmpty {
            throw RootError.empty
        }
        self.roots = out
    }

    /// Resolves a client path and checks it against every root. On success
    /// returns the canonicalized/normalized absolute path to actually use.
    public func resolve(_ path: String) -> Result<String, ForbiddenPath> {
        let expanded = expandTildeHome(path)
        let joined = expanded.hasPrefix("/") ? expanded : pathJoin(firstRoot, expanded)
        let normalized = lexicalNormalize(joined)
        let resolved = resolveExistingAncestor(normalized)
        if roots.contains(where: { isPathWithin(resolved, root: $0) }) {
            return .success(resolved)
        }
        return .failure(ForbiddenPath(requested: path, resolved: resolved, roots: roots))
    }

    /// Resolves an `Exec`/`PtyOpen`/`LspSpawn` cwd: `nil` is the first
    /// root, `some` goes through `resolve`.
    public func resolveCwd(_ cwd: String?) -> Result<String, ForbiddenPath> {
        switch cwd {
        case nil:
            return .success(firstRoot)
        case .some(let path):
            return resolve(path)
        }
    }
}

/// Why a [`RootSet`] could not be built from the configured `--root`
/// values. Reported on stderr at daemon startup (exit code 2).
public enum RootError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No `--root` was given; a `RootSet` is meaningless without at least
    /// one root.
    case empty
    /// A root does not exist on this host.
    case missing(String)
    /// A root exists but is not a directory.
    case notADirectory(String)
    /// Canonicalizing a root, or locating the working directory, failed.
    case io(path: String, message: String)

    public var description: String {
        switch self {
        case .empty:
            return "no --root configured"
        case .missing(let path):
            return "--root \(path): no such directory"
        case .notADirectory(let path):
            return "--root \(path): not a directory"
        case .io(let path, let message):
            return "--root \(path): \(message)"
        }
    }
}

/// A client path that resolved outside every daemon root. The description
/// is the wire `ErrorCode::forbidden` response message.
public struct ForbiddenPath: Error, Equatable, Sendable, CustomStringConvertible {
    /// The path exactly as the client sent it.
    public let requested: String
    /// The symlink-resolved absolute path the check refused.
    public let resolved: String
    /// The roots it fell outside (canonicalized).
    public let roots: [String]

    public init(requested: String, resolved: String, roots: [String]) {
        self.requested = requested
        self.resolved = resolved
        self.roots = roots
    }

    public var description: String {
        let joined = roots.joined(separator: ", ")
        let quoted = "\"\(requested)\""
        return "path \(quoted) (resolved: \(resolved)) is outside the daemon roots [\(joined)]"
    }
}

/// Expands a leading `~` (alone or followed by `/...`) against `HOME`.
/// `~user` forms and paths without a leading `~` are returned unchanged.
func expandTildeHome(_ path: String) -> String {
    let env = ProcessInfo.processInfo.environment
    let home = !(env["HOME"] ?? "").isEmpty
        ? env["HOME"]
        : (!(env["USERPROFILE"] ?? "").isEmpty ? env["USERPROFILE"] : nil)
    return expandTilde(path, home: home)
}

/// Expands a leading `~` component against `home` (`nil` leaves the path
/// unchanged). `~user` forms are left untouched.
func expandTilde(_ path: String, home: String?) -> String {
    guard let home, !home.isEmpty else { return path }
    if path == "~" { return home }
    guard path.hasPrefix("~/") else { return path }
    let comps = splitRawComponents(path)
    guard comps.first == "~" else { return path }
    var out = home
    for component in comps.dropFirst() {
        out = pathJoin(out, component)
    }
    return out
}

/// Canonicalizes the deepest existing ancestor of `path` (symlinks
/// resolved) and appends the remaining nonexistent tail.
func resolveExistingAncestor(_ path: String) -> String {
    var ancestor = path
    while true {
        if let canonical = realpathString(ancestor) {
            let rest = relativeComponents(of: path, under: ancestor) ?? []
            var resolved = canonical
            for component in rest {
                resolved = pathJoin(resolved, component)
            }
            return resolved
        }
        let parent = pathParent(ancestor)
        if parent == ancestor || parent.isEmpty {
            return path
        }
        ancestor = parent
    }
}
