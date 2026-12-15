import Foundation

/// Fuzzy subsequence scoring shared by the command palette and
/// Quick Open (issue #32). A candidate matches when every query
/// character appears in order (case-insensitive); the score rewards
/// prefix matches, substring matches and tight matches so typing
/// "go file" surfaces "Go to File…" first. Pure and deterministic —
/// ties break on the caller's original order.
public enum FuzzyMatcher {
    /// Score for `query` against `candidate`, or nil when the query
    /// is not a subsequence of the candidate. An empty (or
    /// whitespace-only) query scores 0 for every candidate, meaning
    /// "match everything, keep the caller's order".
    public static func score(query: String, against candidate: String) -> Int? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return 0 }
        let queryChars = Array(needle.lowercased())
        let candidateChars = Array(candidate.lowercased())

        var matchedIndices: [Int] = []
        var searchFrom = 0
        for character in queryChars {
            guard let found = (searchFrom..<candidateChars.count)
                .first(where: { candidateChars[$0] == character })
            else { return nil }
            matchedIndices.append(found)
            searchFrom = found + 1
        }

        guard let firstMatch = matchedIndices.first, let lastMatch = matchedIndices.last else {
            return nil
        }
        var score = 0
        // Prefix matches are what a user typing from the start means.
        if firstMatch == 0 { score += 300 }
        // Substring matches (every query character consecutive, which
        // the greedy matcher finds at `firstMatch` exactly when the
        // match is contiguous) beat scattered subsequences — enough
        // to outweigh a scattered match that merely starts at a
        // prefix position ("s…o…l" must not beat "…sol…").
        if lastMatch - firstMatch + 1 == matchedIndices.count {
            score += 800 - firstMatch
        }
        // Tight matches beat spread-out ones even when not contiguous.
        if matchedIndices.count > 1 {
            let span = lastMatch - firstMatch + 1
            score += max(0, 200 - (span - matchedIndices.count) * 10)
        }
        // Shorter candidates win ties: fewer unrelated letters.
        score -= candidateChars.count
        return score
    }

    /// Ranks `items` by score against `query` (descending), keeping
    /// the original relative order for equal scores. Every item is
    /// returned for an empty query.
    public static func ranked<T>(
        _ items: [T],
        query: String,
        text: (T) -> String
    ) -> [T] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return items }
        return items.enumerated()
            .compactMap { index, item -> (index: Int, item: T, score: Int)? in
                guard let score = score(query: query, against: text(item)) else { return nil }
                return (index, item, score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .map(\.item)
    }
}

/// One command in the palette: metadata the list renders plus the
/// action to run. Actions capture window state, so a registry is
/// built per window (per palette open) rather than shared — the
/// metadata alone is what `search` ranks.
public struct EditorCommand: Identifiable {
    public let id: String
    public var title: String
    public var subtitle: String?
    public var systemImage: String
    /// Human-readable shortcut (e.g. "⌘P"), shown as a trailing hint.
    public var shortcutDisplay: String?
    public var category: String?
    public var action: () -> Void

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        shortcutDisplay: String? = nil,
        category: String? = nil,
        action: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.shortcutDisplay = shortcutDisplay
        self.category = category
        self.action = action
    }
}

/// The window's commands, in registration order (issue #32).
/// `EditorWindowView.paletteCommands()` builds one from the current
/// window state — built-in editor commands plus the discovered run
/// tasks — and the ⌘⇧P palette searches it through `search`.
public struct CommandRegistry {
    public private(set) var commands: [EditorCommand] = []

    public init() {}

    public init(_ commands: [EditorCommand]) {
        self.commands = commands
    }

    /// Appends a command. Re-registering an existing id replaces it
    /// in place, so dynamic entries (task labels, toggles showing
    /// their current state) never duplicate.
    public mutating func register(_ command: EditorCommand) {
        if let index = commands.firstIndex(where: { $0.id == command.id }) {
            commands[index] = command
        } else {
            commands.append(command)
        }
    }

    public func command(id: String) -> EditorCommand? {
        commands.first { $0.id == id }
    }

    /// Commands matching `query`, best first. Title matches outrank
    /// subtitle-only matches; an empty query returns every command
    /// in registration order. At most `limit` results.
    public func search(_ query: String, limit: Int = 50) -> [EditorCommand] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return Array(commands.prefix(limit))
        }
        return commands.enumerated()
            .compactMap { index, command -> (index: Int, command: EditorCommand, score: Int)? in
                let titleScore = FuzzyMatcher.score(query: query, against: command.title)
                let subtitleScore = command.subtitle.flatMap {
                    FuzzyMatcher.score(query: query, against: $0)
                }
                // A subtitle-only hit ranks below any title hit.
                let score = titleScore ?? subtitleScore.map { $0 - 10_000 }
                guard let score else { return nil }
                return (index, command, score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .prefix(limit)
            .map(\.command)
    }
}
