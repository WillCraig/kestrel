import Foundation

/// One row in Quick Open (⌘P, issue #32): a file the user can jump
/// to — a recent file, an already-open document, or a file inside
/// the open workspace folder.
public struct QuickOpenItem: Identifiable, Equatable {
    public var path: String
    public var displayName: String
    /// Where the item surfaced from; drives grouping and the
    /// empty-query order (recents first, then open tabs, then files).
    public enum Source: Equatable {
        case recent
        case openDocument
        case workspaceFile
    }
    public var source: Source

    public init(path: String, displayName: String? = nil, source: Source) {
        self.path = path
        self.displayName = displayName
            ?? ((path as NSString).lastPathComponent.isEmpty
                ? path
                : (path as NSString).lastPathComponent)
        self.source = source
    }

    public var id: String { path }
}

/// Ranking for Quick Open (issue #32). Pure, so the ordering rules
/// are unit-tested without SwiftUI:
///
/// - Empty query: recents (most-recent-first, as recorded), then
///   open documents in tab order, then workspace files
///   alphabetically — each path once, first source wins.
/// - Typed query: fuzzy score in which a file-name match counts
///   double versus a full-path match (typing "sol" should find
///   `solution.py`, not some `…/sol/…` directory), ties broken by
///   the empty-query order above.
public enum QuickOpenRanker {
    public static func results(
        query: String,
        recents: [RecentFile],
        openDocuments: [EditorDocument],
        workspaceFiles: [URL],
        limit: Int = 50
    ) -> [QuickOpenItem] {
        let ordered = orderedItems(
            recents: recents, openDocuments: openDocuments, workspaceFiles: workspaceFiles)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return Array(ordered.prefix(limit))
        }
        return ordered.enumerated()
            .compactMap { index, item -> (index: Int, item: QuickOpenItem, score: Int)? in
                guard let score = score(query: query, item: item) else { return nil }
                return (index, item, score)
            }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.index < rhs.index
            }
            .prefix(limit)
            .map(\.item)
    }

    /// Every candidate once, in the empty-query order.
    public static func orderedItems(
        recents: [RecentFile],
        openDocuments: [EditorDocument],
        workspaceFiles: [URL]
    ) -> [QuickOpenItem] {
        var seen = Set<String>()
        var items: [QuickOpenItem] = []
        func append(_ item: QuickOpenItem) {
            guard seen.insert(item.path).inserted else { return }
            items.append(item)
        }
        for recent in recents {
            append(QuickOpenItem(
                path: recent.path, displayName: recent.displayName, source: .recent))
        }
        for document in openDocuments where document.path.hasPrefix("/") {
            append(QuickOpenItem(path: document.path, source: .openDocument))
        }
        // Alphabetical regardless of the caller's enumeration order.
        for url in workspaceFiles.sorted(by: { $0.path < $1.path }) {
            append(QuickOpenItem(path: url.path, source: .workspaceFile))
        }
        return items
    }

    /// File-name-weighted fuzzy score, or nil for no match.
    public static func score(query: String, item: QuickOpenItem) -> Int? {
        let nameScore = FuzzyMatcher.score(query: query, against: item.displayName)
        let pathScore = FuzzyMatcher.score(query: query, against: item.path)
        switch (nameScore, pathScore) {
        case let (name?, path?):
            return name * 2 + path
        case let (name?, nil):
            return name * 2
        case let (nil, path?):
            return path
        case (nil, nil):
            return nil
        }
    }
}

/// Bounded recursive listing of the open workspace folder for
/// Quick Open (issue #32). Hidden directories (`.git` and friends)
/// are skipped — they are never worth a ⌘P slot — as are the
/// contents of any dot-directory. The cap keeps a pathological
/// folder (the whole home directory, say) from making ⌘P hang;
/// enumeration stops at `cap` files.
public enum WorkspaceFileEnumerator {
    public static let defaultCap = 2_000

    public static func files(
        under root: URL,
        cap: Int = defaultCap,
        fileManager: FileManager = .default
    ) -> [URL] {
        var results: [URL] = []
        let rootProperties: [URLResourceKey] = [.isDirectoryKey]
        func walk(_ directory: URL) {
            guard results.count < cap else { return }
            guard let directoryResource = try? directory.resourceValues(
                forKeys: Set(rootProperties)),
                  directoryResource.isDirectory == true
            else { return }
            guard let children = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for child in children {
                // `skipsHiddenFiles` already drops dotfiles; the
                // explicit check keeps dot-directories out even if
                // the options change.
                if child.lastPathComponent.hasPrefix(".") { continue }
                guard results.count < cap else { return }
                let isDirectory = (try? child.resourceValues(
                    forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDirectory {
                    walk(child)
                } else {
                    results.append(child)
                }
            }
        }
        walk(root)
        return results.sorted { $0.path < $1.path }
    }
}
