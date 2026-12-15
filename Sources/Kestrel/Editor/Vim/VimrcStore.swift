import Foundation

/// Persists the user's vimrc picked from the Files app
/// (security-scoped bookmark + last-seen modification date) so it
/// reloads on launch and whenever the file changes on disk
/// (issue #16). Pure Foundation glue — tests drive it with a temp
/// file and a throwaway `UserDefaults` suite.
public struct VimrcStore {
    public static let bookmarkDefaultsKey = "kestrel.vimrc.bookmark"
    public static let modifiedDefaultsKey = "kestrel.vimrc.modified"

    public var defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Saves a security-scoped bookmark for a just-picked file.
    public func saveBookmark(for url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(
            options: .minimalBookmark, includingResourceValuesForKeys: nil,
            relativeTo: nil)
        defaults.set(data, forKey: Self.bookmarkDefaultsKey)
        // Deliberately no modification date recorded here: the
        // caller's immediate load covers this pick, and the first
        // `vimrcTextIfChanged()` afterwards records the date (so a
        // relaunch still loads the file once).
    }

    /// The bookmarked file's current text and modification date, or
    /// nil when no bookmark exists, it is stale/unresolvable, or the
    /// file is not readable UTF-8.
    public func loadBookmarkedVimrc() -> (text: String, modified: Date)? {
        guard let data = defaults.data(forKey: Self.bookmarkDefaultsKey) else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data, options: .withoutUI,
            relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))
            .flatMap(\.contentModificationDate) ?? .distantPast
        return (text, modified)
    }

    /// Returns the bookmarked text when the file changed since it
    /// was last recorded (recording the new date); nil otherwise.
    /// Call on window appear / foreground to reload on change.
    public func vimrcTextIfChanged() -> String? {
        guard let loaded = loadBookmarkedVimrc() else { return nil }
        let recorded = defaults.object(forKey: Self.modifiedDefaultsKey) as? Date
        guard recorded != loaded.modified else { return nil }
        defaults.set(loaded.modified, forKey: Self.modifiedDefaultsKey)
        return loaded.text
    }

    /// Forgets the bookmark ("Reset to Will's defaults" clears the
    /// user file association).
    public func clearBookmark() {
        defaults.removeObject(forKey: Self.bookmarkDefaultsKey)
        defaults.removeObject(forKey: Self.modifiedDefaultsKey)
    }

    private func recordModificationDate(of url: URL) {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))
            .flatMap(\.contentModificationDate)
        if let modified {
            defaults.set(modified, forKey: Self.modifiedDefaultsKey)
        }
    }
}
