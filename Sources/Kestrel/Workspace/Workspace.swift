import Foundation
import os
import SwiftUI

/// Signposts for workspace hot paths (bookmark resolution on launch,
/// directory enumeration in the sidebar). View in Instruments under
/// subsystem `com.willcraig.kestrel.workspace`.
let workspaceSignposter = OSSignposter(
    subsystem: "com.willcraig.kestrel.workspace",
    category: "workspace"
)

/// A recently opened workspace folder, persisted across launches.
///
/// `bookmarkData` is a security-scoped bookmark, so the app can regain
/// access to the original folder (Files, iCloud Drive, On My iPad,
/// Working Copy, document providers) after relaunch without asking again.
struct RecentWorkspace: Codable, Equatable, Identifiable {
    let id: UUID
    var displayName: String
    /// Standardized absolute path. Cheap dedup/display key; the bookmark
    /// remains the source of truth for access after moves/renames.
    var path: String
    var bookmarkData: Data
    var lastOpenedAt: Date

    init(
        id: UUID = UUID(),
        displayName: String,
        path: String,
        bookmarkData: Data,
        lastOpenedAt: Date
    ) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.bookmarkData = bookmarkData
        self.lastOpenedAt = lastOpenedAt
    }
}

/// Outcome of resolving a persisted bookmark.
enum BookmarkResolution: Equatable {
    /// Bookmark resolved cleanly.
    case resolved(URL)
    /// Bookmark resolved, but the system reports it stale (the folder was
    /// moved or renamed). The caller must persist a refreshed bookmark.
    case stale(URL)
    /// Bookmark no longer resolves (folder deleted or provider gone).
    case missing
}

/// Resolves bookmark data to a URL. Injectable so stale/missing recovery
/// can be unit-tested deterministically without touching the filesystem.
typealias BookmarkResolver = (Data) -> BookmarkResolution

/// Creates security-scoped bookmark data for a URL. Injectable for tests.
typealias BookmarkMaker = (URL) throws -> Data

/// Bookmark options for persisting folder access across launches.
///
/// `.withSecurityScope` is macOS-only (unavailable in the iOS SDK). On iOS
/// a bookmark created from a document-picker URL with empty options
/// carries the access grant; resolving it with empty options and calling
/// `startAccessingSecurityScopedResource()` restores access next launch.
let workspaceBookmarkCreationOptions: URL.BookmarkCreationOptions = []
let workspaceBookmarkResolutionOptions: URL.BookmarkResolutionOptions = []

/// Default resolver backed by `URL(resolvingBookmarkData:...)`.
func resolveSecurityScopedBookmark(_ data: Data) -> BookmarkResolution {
    let signpostState = workspaceSignposter.beginInterval(
        "ResolveBookmark",
        id: workspaceSignposter.makeSignpostID()
    )
    defer {
        workspaceSignposter.endInterval("ResolveBookmark", signpostState)
    }

    var isStale = false
    guard let url = try? URL(
        resolvingBookmarkData: data,
        options: workspaceBookmarkResolutionOptions,
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
    ) else {
        return .missing
    }
    return isStale ? .stale(url) : .resolved(url)
}

/// Default bookmark maker for a picked folder URL.
func makeSecurityScopedBookmark(for url: URL) throws -> Data {
    try url.bookmarkData(
        options: workspaceBookmarkCreationOptions,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
    )
}

/// Persists the recent-workspaces list (most-recent-first, capped) and
/// owns bookmark resolution/refresh. Platform glue only — no engine logic.
final class RecentWorkspacesStore {
    static let defaultsKey = "kestrel.recentWorkspaces.v1"
    static let maxRecents = 12

    private let defaults: UserDefaults
    private let resolver: BookmarkResolver
    private let bookmarkMaker: BookmarkMaker

    /// Most-recent-first. Loaded from `defaults` at init.
    private(set) var recents: [RecentWorkspace]

    init(
        defaults: UserDefaults = .standard,
        resolver: @escaping BookmarkResolver = resolveSecurityScopedBookmark,
        bookmarkMaker: @escaping BookmarkMaker = makeSecurityScopedBookmark
    ) {
        self.defaults = defaults
        self.resolver = resolver
        self.bookmarkMaker = bookmarkMaker
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([RecentWorkspace].self, from: data) {
            recents = decoded
        } else {
            recents = []
        }
    }

    /// Records `url` as just opened: deduplicates by standardized path,
    /// moves it to the front, refreshes its display name/bookmark/date,
    /// applies the cap, and persists.
    @discardableResult
    func recordOpen(
        url: URL,
        bookmarkData: Data? = nil,
        now: Date = Date()
    ) throws -> RecentWorkspace {
        let data = try bookmarkData ?? bookmarkMaker(url)
        let standardizedPath = url.standardizedFileURL.path
        let displayName = url.lastPathComponent.isEmpty ? standardizedPath : url.lastPathComponent

        var entry: RecentWorkspace
        if let index = recents.firstIndex(where: { $0.path == standardizedPath }) {
            entry = recents.remove(at: index)
            entry.displayName = displayName
            entry.bookmarkData = data
            entry.lastOpenedAt = now
        } else {
            entry = RecentWorkspace(
                displayName: displayName,
                path: standardizedPath,
                bookmarkData: data,
                lastOpenedAt: now
            )
        }
        recents.insert(entry, at: 0)
        if recents.count > Self.maxRecents {
            recents.removeLast(recents.count - Self.maxRecents)
        }
        persist()
        return entry
    }

    /// Persists a refreshed bookmark (stale recovery) and the URL's
    /// current path/name, without changing recency order.
    func updateBookmark(id: UUID, bookmarkData: Data, url: URL) {
        guard let index = recents.firstIndex(where: { $0.id == id }) else { return }
        recents[index].bookmarkData = bookmarkData
        recents[index].path = url.standardizedFileURL.path
        if !url.lastPathComponent.isEmpty {
            recents[index].displayName = url.lastPathComponent
        }
        persist()
    }

    func remove(id: UUID) {
        recents.removeAll { $0.id == id }
        persist()
    }

    func clearAll() {
        recents = []
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    /// Resolves a recent workspace's bookmark (see `BookmarkResolution`).
    func resolve(_ recent: RecentWorkspace) -> BookmarkResolution {
        resolver(recent.bookmarkData)
    }

    /// Creates a fresh security-scoped bookmark for stale recovery.
    func refreshedBookmark(for url: URL) throws -> Data {
        try bookmarkMaker(url)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(recents) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Owns the currently open workspace: security-scoped access lifetime,
/// recents, launch restore with stale-bookmark recovery, and the file
/// selected in the browser. Single source of truth for workspace UI.
/// Mutated from the main actor by views (like `EditorWindowModel`),
/// hence not `@MainActor`-isolated itself.
final class WorkspaceSession: ObservableObject {
    /// The folder currently open in the editor.
    struct OpenWorkspace: Equatable {
        let url: URL
        let displayName: String
        let recentID: UUID
    }

    @Published private(set) var recents: [RecentWorkspace] = []
    @Published private(set) var openWorkspace: OpenWorkspace?
    @Published var selectedFileURL: URL?
    @Published var errorMessage: String?

    private let store: RecentWorkspacesStore
    private var holdsSecurityAccess = false

    init(store: RecentWorkspacesStore = RecentWorkspacesStore()) {
        self.store = store
        recents = store.recents
    }

    /// Reopens the most recent workspace that still resolves. Stale
    /// bookmarks are refreshed in place; missing ones are pruned and the
    /// next recent is tried. Called once at launch.
    func restoreMostRecent() {
        let signpostState = workspaceSignposter.beginInterval(
            "RestoreWorkspace",
            id: workspaceSignposter.makeSignpostID()
        )
        defer {
            workspaceSignposter.endInterval("RestoreWorkspace", signpostState)
        }

        for recent in store.recents {
            switch store.resolve(recent) {
            case .resolved(let url):
                adopt(url, recentID: recent.id)
                return
            case .stale(let url):
                refreshBookmark(for: recent, url: url)
                adopt(url, recentID: recent.id)
                return
            case .missing:
                store.remove(id: recent.id)
                syncRecents()
            }
        }
    }

    /// Opens a folder chosen in the document picker. Starts security-scoped
    /// access, persists a bookmark for next launch, and makes it current.
    func openFolder(at url: URL) {
        stopHoldingAccess()
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let recent = try store.recordOpen(url: url)
            holdsSecurityAccess = scoped
            syncRecents()
            openWorkspace = OpenWorkspace(
                url: url,
                displayName: recent.displayName,
                recentID: recent.id
            )
            selectedFileURL = nil
            errorMessage = nil
        } catch {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
            errorMessage = "Couldn't open “\(url.lastPathComponent)”. \(error.localizedDescription)"
        }
    }

    /// Opens a recent workspace, recovering a stale bookmark or pruning a
    /// missing one (with user-visible feedback).
    func open(recent: RecentWorkspace) {
        switch store.resolve(recent) {
        case .resolved(let url):
            adopt(url, recentID: recent.id)
        case .stale(let url):
            refreshBookmark(for: recent, url: url)
            adopt(url, recentID: recent.id)
        case .missing:
            store.remove(id: recent.id)
            syncRecents()
            if openWorkspace?.recentID == recent.id {
                openWorkspace = nil
                selectedFileURL = nil
            }
            errorMessage = "“\(recent.displayName)” is no longer available. It may have been deleted or moved."
        }
    }

    /// Closes the open workspace and releases security-scoped access.
    func closeWorkspace() {
        stopHoldingAccess()
        openWorkspace = nil
        selectedFileURL = nil
    }

    func removeRecent(id: UUID) {
        if openWorkspace?.recentID == id {
            closeWorkspace()
        }
        store.remove(id: id)
        syncRecents()
    }

    func clearRecents() {
        closeWorkspace()
        store.clearAll()
        syncRecents()
    }

    func select(fileURL: URL?) {
        selectedFileURL = fileURL
    }

    func clearError() {
        errorMessage = nil
    }

    // MARK: - Private

    private func adopt(_ url: URL, recentID: UUID) {
        stopHoldingAccess()
        holdsSecurityAccess = url.startAccessingSecurityScopedResource()
        openWorkspace = OpenWorkspace(
            url: url,
            displayName: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
            recentID: recentID
        )
        selectedFileURL = nil
        errorMessage = nil
    }

    private func refreshBookmark(for recent: RecentWorkspace, url: URL) {
        if let refreshed = try? store.refreshedBookmark(for: url) {
            store.updateBookmark(id: recent.id, bookmarkData: refreshed, url: url)
            syncRecents()
        }
    }

    private func stopHoldingAccess() {
        guard holdsSecurityAccess, let url = openWorkspace?.url else {
            holdsSecurityAccess = false
            return
        }
        url.stopAccessingSecurityScopedResource()
        holdsSecurityAccess = false
    }

    private func syncRecents() {
        recents = store.recents
    }
}
