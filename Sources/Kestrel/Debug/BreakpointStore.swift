import Foundation

/// Persisted breakpoint lines per host file path (issue #194).
///
/// Breakpoints are keyed by the file's path as opened in the editor (host
/// paths for remote workspaces) with 1-based line numbers. The store is a
/// pure model: it persists a sorted `[path: [line]]` JSON blob in
/// `UserDefaults` so ✓ marks survive relaunches, and exposes `toggle`/
/// `set` for the editor gutter and command. The debug session resends the
/// current lines to the adapter through DAP `setBreakpoints`; this type
/// never talks to the daemon or filesystem.
@MainActor
final class BreakpointStore: ObservableObject {
    @Published private(set) var linesByPath: [String: Set<Int>]

    private let defaults: UserDefaults?
    private let storageKey: String

    init(defaults: UserDefaults? = .standard, scopeKey: String = "default") {
        self.defaults = defaults
        self.storageKey = "kestrel.debug.breakpoints.\(scopeKey)"
        self.linesByPath = [:]
        if let data = defaults?.data(forKey: storageKey) {
            linesByPath = Self.decode(data)
        }
    }

    // MARK: - Queries

    func lines(forPath path: String) -> Set<Int> {
        linesByPath[path] ?? []
    }

    func sortedLines(forPath path: String) -> [Int] {
        (linesByPath[path] ?? []).sorted()
    }

    /// JSON-friendly snapshot (paths sorted, lines sorted).
    var snapshot: [String: [Int]] {
        var result: [String: [Int]] = [:]
        for (path, lines) in linesByPath where !lines.isEmpty {
            result[path] = lines.sorted()
        }
        return result
    }

    // MARK: - Mutations

    /// Toggles `line` (1-based) in `path`. Returns true when the line is
    /// now a breakpoint, false when it was removed.
    @discardableResult
    func toggle(path: String, line: Int) -> Bool {
        guard line > 0 else { return false }
        var lines = linesByPath[path] ?? []
        let nowSet: Bool
        if lines.contains(line) {
            lines.remove(line)
            nowSet = false
        } else {
            lines.insert(line)
            nowSet = true
        }
        if lines.isEmpty {
            linesByPath.removeValue(forKey: path)
        } else {
            linesByPath[path] = lines
        }
        persist()
        return nowSet
    }

    /// Replaces the breakpoint lines for `path` (drops the entry when
    /// empty). Invalid (non-positive) lines are ignored.
    func set(path: String, lines: Set<Int>) {
        let valid = lines.filter { $0 > 0 }
        if valid.isEmpty {
            if linesByPath.removeValue(forKey: path) != nil { persist() }
        } else if linesByPath[path] != valid {
            linesByPath[path] = valid
            persist()
        }
    }

    /// Clears every persisted breakpoint.
    func removeAll() {
        guard !linesByPath.isEmpty else { return }
        linesByPath.removeAll()
        persist()
    }

    // MARK: - Persistence

    private static func decode(_ data: Data) -> [String: Set<Int>] {
        guard let decoded = try? JSONDecoder().decode([String: [Int]].self, from: data) else {
            return [:]
        }
        var result: [String: Set<Int>] = [:]
        for (path, lines) in decoded {
            let valid = Set(lines.filter { $0 > 0 })
            if !valid.isEmpty { result[path] = valid }
        }
        return result
    }

    private func persist() {
        guard let defaults else { return }
        guard !linesByPath.isEmpty else {
            defaults.removeObject(forKey: storageKey)
            return
        }
        var encoded: [String: [Int]] = [:]
        for (path, lines) in linesByPath {
            encoded[path] = lines.sorted()
        }
        if let data = try? JSONEncoder().encode(encoded) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
