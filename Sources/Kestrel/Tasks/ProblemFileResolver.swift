import Foundation

/// Resolves a problem's file — as written by the toolchain — to a
/// real file in the open workspace (issue #31).
///
/// Compiler and stack-trace locations are workspace-relative
/// (`src/main/java/aoc/Day01.java:12`), which resolves directly
/// against the root. But Java stack frames name the bare class
/// file (`Day01.java:12`) and Gradle test output does the same, so
/// a root-relative join misses every time — and "jump from a
/// failing test to the line" fails exactly where it matters most.
/// When the direct path does not exist, the resolver searches the
/// workspace by basename (bounded, skipping build/VCS output) and
/// prefers conventional source roots (`src/main/java`, then
/// `src/test/java`), then the shortest path.

/// Directory names never searched for a problem's file: VCS and
/// build output can be enormous and never hold editable sources
/// the user jumped from a diagnostic to fix.
private let skippedProblemSearchDirs: Set<String> = [
    ".git", ".gradle", ".build", "build", "node_modules",
]

/// Hard bounds on the basename search: at most this many files
/// examined, at most this deep below the workspace root.
private let maxProblemSearchFiles = 5_000
private let maxProblemSearchDepth = 12

/// Rank for competing basename matches (lower wins): sources in
/// the conventional Java roots first, then anything under `src/`,
/// then everything else.
private func problemMatchRank(_ relativePath: String) -> Int {
    if relativePath.contains("/src/main/java/") || relativePath.hasPrefix("src/main/java/") {
        return 0
    }
    if relativePath.contains("/src/test/java/") || relativePath.hasPrefix("src/test/java/") {
        return 1
    }
    if relativePath.contains("/src/") || relativePath.hasPrefix("src/") {
        return 2
    }
    return 3
}

/// Resolves `file` (as reported in a `TaskProblem`) against
/// `workspaceRoot`:
///
/// - absolute paths pass through (when they exist);
/// - root-relative paths that exist resolve directly;
/// - otherwise the workspace is searched by basename and the
///   best-ranked match wins (see the rank rules above).
///
/// Returns `nil` when nothing matches, so callers can show their
/// existing "can't open" message. A `nil` root only resolves
/// absolute paths that exist.
public func resolveProblemFile(
    _ file: String,
    workspaceRoot: URL?,
    fileManager: FileManager = .default
) -> URL? {
    if file.hasPrefix("/") {
        let url = URL(fileURLWithPath: file)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }
    guard let root = workspaceRoot else { return nil }
    // A path with directories is root-relative as written. A bare
    // file name is a stack-frame name (`Day01.java:12`): it never
    // meant "at the root", so it goes through the ranked search
    // (a root-level namesake remains a rank-3 candidate).
    if file.contains("/") {
        let direct = root.appendingPathComponent(file)
        if fileManager.fileExists(atPath: direct.path) {
            return direct
        }
    }
    let baseName = (file as NSString).lastPathComponent
    guard !baseName.isEmpty else { return nil }

    var candidates: [(rank: Int, depth: Int, path: String)] = []
    let rootPath = root.path
    var examined = 0
    guard let enumerator = fileManager.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: []
    ) else { return nil }
    for case let url as URL in enumerator {
        // The search is bounded work on a user tap; stop once the
        // budget is spent rather than walking a huge tree.
        if examined >= maxProblemSearchFiles { break }
        let relative = String(url.path.dropFirst(rootPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let depth = relative.split(separator: "/").count
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        if values?.isDirectory == true {
            if skippedProblemSearchDirs.contains(url.lastPathComponent) || depth >= maxProblemSearchDepth {
                enumerator.skipDescendants()
            }
            continue
        }
        examined += 1
        guard url.lastPathComponent == baseName else { continue }
        candidates.append((problemMatchRank(relative), depth, url.path))
    }
    candidates.sort {
        ($0.rank, $0.depth, $0.path) < ($1.rank, $1.depth, $1.path)
    }
    return candidates.first.map { URL(fileURLWithPath: $0.path) }
}
