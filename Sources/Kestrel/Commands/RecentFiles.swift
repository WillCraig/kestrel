import Combine
import Foundation

/// One recently opened file (issue #32), persisted across launches
/// so Quick Open can offer it before the workspace is even open.
public struct RecentFile: Codable, Equatable, Identifiable {
    /// Standardized absolute path; also the identity.
    public var path: String
    public var displayName: String
    public var lastOpenedAt: Date

    public init(path: String, displayName: String? = nil, lastOpenedAt: Date) {
        self.path = path
        self.displayName = displayName
            ?? ((path as NSString).lastPathComponent.isEmpty
                ? path
                : (path as NSString).lastPathComponent)
        self.lastOpenedAt = lastOpenedAt
    }

    public var id: String { path }

    public init(url: URL, lastOpenedAt: Date) {
        self.init(
            path: url.standardizedFileURL.path,
            displayName: url.lastPathComponent,
            lastOpenedAt: lastOpenedAt)
    }
}

/// Most-recently-used file list (issue #32), persisted in
/// `UserDefaults` like `RecentWorkspacesStore`. Only absolute paths
/// are recorded — the starter samples use relative paths with no
/// backing file, and a recent entry must be reopenable next launch.
public final class RecentFilesStore: ObservableObject {
    public static let shared = RecentFilesStore()

    public static let defaultsKey = "kestrel.recentFiles.v1"
    public static let maxRecents = 20

    private let defaults: UserDefaults

    /// Most-recent-first.
    @Published public private(set) var recents: [RecentFile] = []

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([RecentFile].self, from: data) {
            recents = Array(decoded.prefix(Self.maxRecents))
        } else {
            recents = []
        }
    }

    /// Records `path` as just opened: deduplicates, moves it to the
    /// front, applies the cap and persists. Relative paths (starter
    /// samples) and empty paths are ignored.
    public func recordOpen(path: String, now: Date = Date()) {
        guard path.hasPrefix("/") else { return }
        let standardized = (path as NSString).standardizingPath
        var entry = RecentFile(path: standardized, lastOpenedAt: now)
        if let index = recents.firstIndex(where: { $0.path == standardized }) {
            entry = recents.remove(at: index)
            entry.lastOpenedAt = now
            // The display name follows the path, which did not change.
        }
        recents.insert(entry, at: 0)
        if recents.count > Self.maxRecents {
            recents.removeLast(recents.count - Self.maxRecents)
        }
        persist()
    }

    public func recordOpen(url: URL, now: Date = Date()) {
        recordOpen(path: url.standardizedFileURL.path, now: now)
    }

    public func remove(path: String) {
        recents.removeAll { $0.path == path }
        persist()
    }

    public func clearAll() {
        recents = []
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(recents) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
