import Foundation

/// One persisted breakpoint: a 1-based line plus optional DAP source
/// breakpoint options (condition, hit count / `hitCondition`, log message
/// for a log point). Line-only breakpoints encode as a bare integer so the
/// stored JSON stays byte-compatible with phase 1/2 data; detailed ones
/// encode as an object. Decoding accepts both forms.
struct BreakpointSpec: Equatable, Hashable, Sendable, Codable, Identifiable {
    var line: Int
    var condition: String?
    var hitCount: String?
    var logMessage: String?

    var id: Int { line }

    var hasDetails: Bool {
        condition != nil || hitCount != nil || logMessage != nil
    }

    init(
        line: Int,
        condition: String? = nil,
        hitCount: String? = nil,
        logMessage: String? = nil
    ) {
        self.line = line
        self.condition = Self.normalized(condition)
        self.hitCount = Self.normalized(hitCount)
        self.logMessage = Self.normalized(logMessage)
    }

    enum CodingKeys: String, CodingKey {
        case line, condition, hitCount, logMessage
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let plainLine = try? single.decode(Int.self)
        {
            self.init(line: plainLine)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            line: try container.decode(Int.self, forKey: .line),
            condition: try container.decodeIfPresent(String.self, forKey: .condition),
            hitCount: try container.decodeIfPresent(String.self, forKey: .hitCount),
            logMessage: try container.decodeIfPresent(String.self, forKey: .logMessage))
    }

    func encode(to encoder: Encoder) throws {
        guard hasDetails else {
            var single = encoder.singleValueContainer()
            try single.encode(line)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(line, forKey: .line)
        try container.encodeIfPresent(condition, forKey: .condition)
        try container.encodeIfPresent(hitCount, forKey: .hitCount)
        try container.encodeIfPresent(logMessage, forKey: .logMessage)
    }

    static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Persisted breakpoints per host file path (issue #194).
///
/// Breakpoints are keyed by the file's path as opened in the editor (host
/// paths for remote workspaces) with 1-based line numbers, plus optional
/// condition / hit count / log message fields (phase 3). The store is a
/// pure model: it persists a sorted `[path: [BreakpointSpec]]` JSON blob in
/// `UserDefaults` so ✓ marks and options survive relaunches, and exposes
/// `toggle`/`set`/`update` for the editor gutter, Debug tab list and
/// command. The debug session resends the current set to the adapter
/// through DAP `setBreakpoints`; this type never talks to the daemon or
/// filesystem.
@MainActor
final class BreakpointStore: ObservableObject {
    @Published private(set) var breakpointsByPath: [String: [BreakpointSpec]]

    private let defaults: UserDefaults?
    private let storageKey: String

    /// Sorted 1-based lines per path (derived from ``breakpointsByPath``).
    var linesByPath: [String: Set<Int>] {
        var result: [String: Set<Int>] = [:]
        for (path, specs) in breakpointsByPath {
            let lines = Set(specs.map(\.line).filter { $0 > 0 })
            if !lines.isEmpty { result[path] = lines }
        }
        return result
    }

    init(defaults: UserDefaults? = .standard, scopeKey: String = "default") {
        self.defaults = defaults
        self.storageKey = "kestrel.debug.breakpoints.\(scopeKey)"
        self.breakpointsByPath = [:]
        if let data = defaults?.data(forKey: storageKey) {
            breakpointsByPath = Self.decode(data)
        }
    }

    // MARK: - Queries

    func lines(forPath path: String) -> Set<Int> {
        Set((breakpointsByPath[path] ?? []).map(\.line))
    }

    func sortedLines(forPath path: String) -> [Int] {
        (breakpointsByPath[path] ?? []).map(\.line).sorted()
    }

    func specs(forPath path: String) -> [BreakpointSpec] {
        (breakpointsByPath[path] ?? []).sorted { $0.line < $1.line }
    }

    func spec(forPath path: String, line: Int) -> BreakpointSpec? {
        breakpointsByPath[path]?.first { $0.line == line }
    }

    /// Every breakpoint sorted by path then line.
    var allSpecs: [(path: String, spec: BreakpointSpec)] {
        breakpointsByPath.keys.sorted().flatMap { path in
            specs(forPath: path).map { (path: path, spec: $0) }
        }
    }

    /// JSON-friendly snapshot (paths sorted, lines sorted).
    var snapshot: [String: [Int]] {
        var result: [String: [Int]] = [:]
        for (path, specs) in breakpointsByPath {
            let lines = specs.map(\.line).filter { $0 > 0 }.sorted()
            if !lines.isEmpty { result[path] = lines }
        }
        return result
    }

    // MARK: - Mutations

    /// Toggles `line` (1-based) in `path`, dropping any condition options
    /// when the breakpoint is removed. Returns true when the line is now a
    /// breakpoint, false when it was removed.
    @discardableResult
    func toggle(path: String, line: Int) -> Bool {
        guard line > 0 else { return false }
        var specs = breakpointsByPath[path] ?? []
        let nowSet: Bool
        if let index = specs.firstIndex(where: { $0.line == line }) {
            specs.remove(at: index)
            nowSet = false
        } else {
            specs.append(BreakpointSpec(line: line))
            nowSet = true
        }
        store(specs, forPath: path)
        return nowSet
    }

    /// Replaces the breakpoint lines for `path` (drops the entry when
    /// empty). Invalid (non-positive) lines are ignored. Options on lines
    /// that remain are preserved; new lines are plain breakpoints; removed
    /// lines lose their options.
    func set(path: String, lines: Set<Int>) {
        let existing = Dictionary(
            (breakpointsByPath[path] ?? []).map { ($0.line, $0) },
            uniquingKeysWith: { first, _ in first })
        let specs = lines.filter { $0 > 0 }.sorted().map { line in
            existing[line] ?? BreakpointSpec(line: line)
        }
        store(specs, forPath: path)
    }

    /// Replaces every breakpoint for `path` with `specs` (used by edit
    /// anchoring and undo restoration so options travel with their line).
    func set(path: String, specs: [BreakpointSpec]) {
        var byLine: [Int: BreakpointSpec] = [:]
        for spec in specs where spec.line > 0 {
            byLine[spec.line] = BreakpointSpec(
                line: spec.line, condition: spec.condition,
                hitCount: spec.hitCount, logMessage: spec.logMessage)
        }
        store(byLine.values.sorted { $0.line < $1.line }, forPath: path)
    }

    /// Updates the DAP options for an existing breakpoint line. Empty or
    /// whitespace-only strings clear that option. Returns true when the
    /// stored spec changed.
    @discardableResult
    func update(
        path: String, line: Int,
        condition: String?, hitCount: String?, logMessage: String?
    ) -> Bool {
        guard var specs = breakpointsByPath[path],
              let index = specs.firstIndex(where: { $0.line == line }) else { return false }
        let updated = BreakpointSpec(
            line: line, condition: condition, hitCount: hitCount, logMessage: logMessage)
        guard specs[index] != updated else { return false }
        specs[index] = updated
        store(specs, forPath: path)
        return true
    }

    /// Clears every persisted breakpoint.
    func removeAll() {
        guard !breakpointsByPath.isEmpty else { return }
        breakpointsByPath.removeAll()
        persist()
    }

    #if DEBUG
    /// UI-test seam: in-memory demo breakpoints (no persistence).
    func loadDemoBreakpoints() {
        breakpointsByPath = [
            "/host/workspace/src/main.c": [
                BreakpointSpec(line: 3, condition: "a > 0"),
                BreakpointSpec(line: 7),
            ],
        ]
    }
    #endif

    // MARK: - Persistence

    private func store(_ specs: [BreakpointSpec], forPath path: String) {
        let sorted = specs.filter { $0.line > 0 }.sorted { $0.line < $1.line }
        let previous = breakpointsByPath[path]
        if sorted.isEmpty {
            guard previous != nil else { return }
            breakpointsByPath.removeValue(forKey: path)
        } else {
            guard previous != sorted else { return }
            breakpointsByPath[path] = sorted
        }
        persist()
    }

    private static func decode(_ data: Data) -> [String: [BreakpointSpec]] {
        guard let decoded = try? JSONDecoder().decode(
            [String: [BreakpointSpec]].self, from: data) else { return [:] }
        var result: [String: [BreakpointSpec]] = [:]
        for (path, specs) in decoded {
            var byLine: [Int: BreakpointSpec] = [:]
            for spec in specs where spec.line > 0 {
                byLine[spec.line] = spec
            }
            if !byLine.isEmpty {
                result[path] = byLine.values.sorted { $0.line < $1.line }
            }
        }
        return result
    }

    private func persist() {
        guard let defaults else { return }
        guard !breakpointsByPath.isEmpty else {
            defaults.removeObject(forKey: storageKey)
            return
        }
        var encoded: [String: [BreakpointSpec]] = [:]
        for (path, specs) in breakpointsByPath {
            encoded[path] = specs.filter { $0.line > 0 }.sorted { $0.line < $1.line }
        }
        if let data = try? JSONEncoder().encode(encoded) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
