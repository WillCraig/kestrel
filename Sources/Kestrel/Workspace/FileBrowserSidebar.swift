import Foundation
import SwiftUI

/// One row of the file browser: a file or folder directly inside its parent.
struct DirectoryEntry: Identifiable, Equatable {
    let url: URL
    let isDirectory: Bool
    /// Last on-disk modification, when the loader read it (issue #73):
    /// the Scratchpad root sorts loose files most-recent-first by it.
    var modificationDate: Date? = nil
    /// True when this item is an evicted iCloud file — present in the
    /// container but not downloaded to this device (issue #73). The
    /// sidebar shows a cloud badge; opening it downloads first.
    var isEvictedFromCloud: Bool = false

    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

/// Lists directory contents for the sidebar. The synchronous reader
/// stays for small, known listings (and unit tests); the tree store
/// uses the async variant so expanding a folder with thousands of
/// entries never stalls the main thread (issue #43).
enum FileBrowserLoader {
    /// Direct children of `directory`, folders first, then name.
    /// Dotfiles are included — editor users need e.g. `.gitignore` —
    /// except the `.git` repository metadata directory itself.
    /// Returns an empty array if the directory can't be read.
    static func contents(
        of directory: URL,
        fileManager: FileManager = .default
    ) -> [DirectoryEntry] {
        let signpostState = workspaceSignposter.beginInterval(
            "EnumerateDirectory",
            id: workspaceSignposter.makeSignpostID()
        )
        defer {
            workspaceSignposter.endInterval("EnumerateDirectory", signpostState)
        }

        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .contentModificationDateKey,
                .ubiquitousItemDownloadingStatusKey,
            ],
            options: []
        ) else {
            return []
        }

        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            // Dotfiles such as `.gitignore` stay visible for editing,
            // but the repository's `.git` metadata directory is not
            // project content: hiding it also keeps it from being
            // renamed or deleted from the file browser.
            guard url.lastPathComponent != ".git" else { continue }
            let values = try? url.resourceValues(forKeys: [
                .isDirectoryKey,
                .contentModificationDateKey,
                .ubiquitousItemDownloadingStatusKey,
            ])
            let isDirectory = values?.isDirectory ?? false
            let modificationDate = values?.contentModificationDate
            let cloudState = ScratchpadCloudState.state(
                downloadingStatus: values?.ubiquitousItemDownloadingStatus)
            entries.append(DirectoryEntry(
                url: url,
                isDirectory: isDirectory,
                modificationDate: modificationDate,
                isEvictedFromCloud: cloudState == .notDownloaded))
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// `contents(of:)` off the main thread: enumeration + sort of a
    /// huge folder happens on a background priority without blocking
    /// rendering or text input.
    static func contentsAsync(
        of directory: URL,
        fileManager: FileManager = .default
    ) async -> [DirectoryEntry] {
        await Task.detached(priority: .userInitiated) {
            contents(of: directory, fileManager: fileManager)
        }.value
    }
}

/// Owns the file tree's loaded state (issue #43): per-directory
/// listings loaded asynchronously and cached, expansion state,
/// loading flags, and per-directory "show more" windows for very
/// large folders. Loads are generation-guarded — a reload during an
/// in-flight load wins, and the stale result is dropped instead of
/// overwriting fresher rows.
@MainActor
final class WorkspaceTreeStore: ObservableObject {
    typealias Loader = (URL) async -> [DirectoryEntry]

    @Published private(set) var childrenByDirectory: [String: [DirectoryEntry]] = [:]
    @Published private(set) var loadingDirectories: Set<String> = []
    @Published private(set) var expandedDirectoryPaths: Set<String> = []
    @Published private(set) var visibleCounts: [String: Int] = [:]
    /// Directories whose listings sort loose files most-recently-
    /// modified first (issue #73: the Scratchpad root). Survives
    /// `reset()` — the Scratchpad folder does not move when the
    /// workspace switches away and back.
    @Published private(set) var recencySortedDirectoryPaths: Set<String> = []

    private let loader: Loader
    private var generations: [String: Int] = [:]
    private var loadTasks: [String: Task<Void, Never>] = [:]

    init(
        loader: @escaping Loader = { await FileBrowserLoader.contentsAsync(of: $0) }
    ) {
        self.loader = loader
    }

    /// Marks `directory` (the Scratchpad root) as recency-sorted:
    /// its loose files list most recently modified first, folders
    /// above them (issue #73).
    func markRecencySorted(_ directory: URL?) {
        guard let directory else { return }
        recencySortedDirectoryPaths.insert(directory.standardizedFileURL.path)
    }

    func entries(for directory: URL) -> [DirectoryEntry] {
        childrenByDirectory[directory.path] ?? []
    }

    func isLoaded(_ directory: URL) -> Bool {
        childrenByDirectory[directory.path] != nil
    }

    func isLoading(_ directory: URL) -> Bool {
        loadingDirectories.contains(directory.path)
    }

    func isExpanded(_ directory: URL) -> Bool {
        expandedDirectoryPaths.contains(directory.path)
    }

    /// Directories whose listings are currently held (root plus
    /// everything loaded so far) — the watcher's reload set.
    var loadedDirectoryURLs: [URL] {
        childrenByDirectory.keys.map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
    }

    func toggleExpanded(_ directory: URL) {
        if isExpanded(directory) {
            expandedDirectoryPaths.remove(directory.path)
        } else {
            expand(directory)
        }
    }

    func expand(_ directory: URL) {
        expandedDirectoryPaths.insert(directory.path)
        loadIfNeeded(directory)
    }

    /// Loads `directory` once; repeat calls while loaded or in
    /// flight are no-ops. `reload(_:)` is the force path.
    func loadIfNeeded(_ directory: URL) {
        let key = directory.path
        guard childrenByDirectory[key] == nil, loadTasks[key] == nil else { return }
        startLoad(directory)
    }

    /// Forces a fresh listing, superseding any in-flight load.
    func reload(_ directory: URL) {
        startLoad(directory)
    }

    /// Reloads every directory already loaded — the external-change
    /// and scene-activation refresh (issue #43). Directories never
    /// expanded stay unloaded.
    func reloadLoadedDirectories() {
        for directory in loadedDirectoryURLs {
            startLoad(directory)
        }
    }

    /// Drops all state (workspace switched): in-flight loads are
    /// cancelled and their results discarded via generation bumps.
    func reset() {
        for task in loadTasks.values {
            task.cancel()
        }
        loadTasks.removeAll()
        childrenByDirectory.removeAll()
        loadingDirectories.removeAll()
        expandedDirectoryPaths.removeAll()
        visibleCounts.removeAll()
        for key in generations.keys {
            generations[key] = (generations[key] ?? 0) + 1
        }
    }

    /// Drops cached state at and under `directory` after it was
    /// deleted or renamed on disk, so stale rows can't resurrect.
    func removeState(under directory: URL) {
        let prefix = directory.path.hasSuffix("/") ? directory.path : directory.path + "/"
        func isAffected(_ key: String) -> Bool {
            key == directory.path || key.hasPrefix(prefix)
        }
        for key in childrenByDirectory.keys.filter(isAffected) {
            childrenByDirectory.removeValue(forKey: key)
        }
        for key in visibleCounts.keys.filter(isAffected) {
            visibleCounts.removeValue(forKey: key)
        }
        expandedDirectoryPaths = expandedDirectoryPaths.filter { !isAffected($0) }
        for key in loadTasks.keys.filter(isAffected) {
            loadTasks[key]?.cancel()
            loadTasks.removeValue(forKey: key)
            loadingDirectories.remove(key)
            generations[key, default: 0] += 1
        }
    }

    /// The window of rows to render for `directory` plus totals for
    /// the "Show More" affordance (issue #43 large folders).
    func visibleEntries(
        for directory: URL
    ) -> (visible: [DirectoryEntry], total: Int, hasMore: Bool) {
        let all = entries(for: directory)
        let requested = visibleCounts[directory.path] ?? DirectoryWindowPolicy.pageSize
        let count = DirectoryWindowPolicy.visibleCount(
            requested: requested, totalCount: all.count)
        return (
            Array(all.prefix(count)),
            all.count,
            DirectoryWindowPolicy.hasMore(requested: count, totalCount: all.count)
        )
    }

    func showMore(in directory: URL) {
        let current = visibleCounts[directory.path] ?? DirectoryWindowPolicy.pageSize
        visibleCounts[directory.path] = DirectoryWindowPolicy.nextRequested(after: current)
    }

    private func startLoad(_ directory: URL) {
        let key = directory.path
        generations[key, default: 0] += 1
        let generation = generations[key] ?? 0
        loadTasks[key]?.cancel()
        loadingDirectories.insert(key)
        let loader = self.loader
        loadTasks[key] = Task { [weak self] in
            let loaded = await loader(directory)
            guard let self, !Task.isCancelled, self.generations[key] == generation else {
                return
            }
            let ordered = self.recencySortedDirectoryPaths
                .contains(directory.standardizedFileURL.path)
                ? ScratchpadOrdering.sorted(loaded)
                : loaded
            self.childrenByDirectory[key] = ordered
            self.loadingDirectories.remove(key)
            self.loadTasks[key] = nil
        }
    }
}

/// A request to prompt for a new file/folder name in `directory`.
/// Owned by the window view so both the sidebar buttons and the
/// command palette ("New File…") present the same sheet.
struct FileCreationRequest: Identifiable {
    let directory: URL
    let isFolder: Bool

    var id: String { directory.path + (isFolder ? "/[folder]" : "/[file]") }
    var title: String { isFolder ? "New Folder" : "New File" }
}

/// Name prompt for create/rename (issue #43): validates with the
/// same rules as `FileOperations` and warns inline on duplicates
/// instead of failing after dismissal. The submit stays disabled
/// until the name is acceptable.
struct FileNamePromptView: View {
    let title: String
    var subtitle: String?
    let initialName: String
    let submitTitle: String
    /// Folder the name must be unique in.
    let directory: URL
    /// Path being renamed, excluded from the duplicate check.
    var excludingPath: String?
    var onSubmit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String

    init(
        title: String,
        subtitle: String? = nil,
        initialName: String,
        submitTitle: String,
        directory: URL,
        excludingPath: String? = nil,
        onSubmit: @escaping (String) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.initialName = initialName
        self.submitTitle = submitTitle
        self.directory = directory
        self.excludingPath = excludingPath
        self.onSubmit = onSubmit
        _name = State(initialValue: initialName)
    }

    /// The validated name, or the reason it isn't acceptable yet.
    private var validation: Result<String, FileOperationError> {
        do {
            let validated = try FileOperations.validatedName(name)
            let candidate = directory.appendingPathComponent(validated)
            if candidate.path != excludingPath,
               FileOperations().destinationExists(named: validated, in: directory) {
                return .failure(.alreadyExists(candidate.path))
            }
            return .success(validated)
        } catch let error as FileOperationError {
            return .failure(error)
        } catch {
            return .failure(.ioFailure(error.localizedDescription))
        }
    }

    private var canSubmit: Bool {
        if case .success = validation { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .accessibilityLabel("Name")
                        .accessibilityIdentifier("file.nameField")
                } header: {
                    if let subtitle {
                        Text(subtitle)
                    }
                } footer: {
                    if case .failure(let error) = validation,
                       !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(error.localizedDescription ?? "")
                            .foregroundStyle(.red)
                    }
                }
                .accessibilityElement(children: .contain)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(submitTitle) {
                        if case .success(let validated) = validation {
                            onSubmit(validated)
                            dismiss()
                        }
                    }
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("file.nameSubmit")
                }
            }
        }
        .presentationDetents([.height(260)])
    }
}

/// Pinned Scratchpad row at the top of the sidebar (issue #73):
/// one tap back to the Scratchpad from anywhere, plus a "+" for a
/// new timestamped scratch file with no name prompt. Shows the
/// local-only banner copy while iCloud is unavailable (#70).
struct ScratchpadPinSection: View {
    var isCurrentWorkspace: Bool
    var isLocalOnly: Bool
    var onOpenScratchpad: () -> Void
    var onNewScratchFile: () -> Void

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Button(action: onOpenScratchpad) {
                    HStack(spacing: 10) {
                        Image(systemName: "square.and.pencil")
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        Text("Scratchpad")
                            .font(.body)
                            .foregroundStyle(.primary)
                        if isCurrentWorkspace {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Scratchpad")
                .accessibilityHint("Opens the Scratchpad folder and restores its tabs")
                .accessibilityIdentifier("sidebar.scratchpad")
                .accessibilityAddTraits(isCurrentWorkspace ? [.isSelected] : [])

                Spacer()

                Button(action: onNewScratchFile) {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New scratch file")
                .accessibilityHint("Creates a timestamped file in the Scratchpad and opens it")
                .accessibilityIdentifier("sidebar.scratchpadNew")
            }
            if isLocalOnly {
                // Issue #116: caption-sized text in a sidebar row
                // fails the strict Dynamic Type audit at iPad Air
                // width; body-sized text with wrapping and an explicit
                // accessibility label passes.
                Text(ScratchpadStore.localOnlyBanner)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(ScratchpadStore.localOnlyBanner)
            }
        }
    }
}

/// "Workspace" section for the window sidebar when no folder is open:
/// the empty state with an "Open Folder" action. Embeds in the existing
/// sidebar `List` (see `EditorWindowView`); recents render separately
/// via `RecentWorkspacesSection`.
struct WorkspaceEmptySection: View {
    @ObservedObject var session: WorkspaceSession
    var onOpenFolder: () -> Void
    var onClone: (() -> Void)? = nil

    var body: some View {
        Section {
            SidebarSectionHeaderRow(title: "Workspace")
            VStack(alignment: .leading, spacing: 12) {
                Label("Open a folder to get started", systemImage: "folder.badge.plus")
                    .font(.headline)
                Text("Open any folder from Files — iCloud Drive, On My iPad, Working Copy, or a document provider — or clone a Git repository. Kestrel remembers it for next launch.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                Button(action: onOpenFolder) {
                    Label("Open Folder…", systemImage: "folder.badge.plus")
                }
                .accessibilityLabel("Open folder")
                .accessibilityHint("Choose a folder from Files to open as a workspace")
                .buttonStyle(.borderedProminent)
                if let onClone {
                    Button(action: onClone) {
                        Label("Clone Repository…", systemImage: "square.and.arrow.down.on.square")
                    }
                    .accessibilityLabel("Clone repository")
                    .accessibilityHint("Clone a Git repository into Kestrel or a folder you choose")
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("workspace.cloneRepository")
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)
        }
    }
}

/// "Recent Workspaces" section for the window sidebar: reopen a recent
/// folder or remove it from recents. Persisted across launches by
/// `RecentWorkspacesStore`. Renders nothing when there are no recents.
/// `onOpenRecent` lets the window prompt about unsaved changes before
/// switching (issue #43).
struct RecentWorkspacesSection: View {
    @ObservedObject var session: WorkspaceSession
    var onOpenRecent: (RecentWorkspace) -> Void

    var body: some View {
        if !session.recents.isEmpty {
            Section {
                SidebarSectionHeaderRow(title: "Recent Workspaces")
                ForEach(session.recents) { recent in
                    Button {
                        onOpenRecent(recent)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder")
                                .foregroundStyle(Color.accentColor)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(recent.displayName)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(relativeDate(recent.lastOpenedAt))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityLabel("Open \(recent.displayName)")
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            session.removeRecent(id: recent.id)
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                        .accessibilityLabel("Remove \(recent.displayName) from recents")
                    }
                }
            }
        }
    }

    private func relativeDate(_ date: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }
}

/// Sidebar section header rendered as an ordinary first list row
/// (issue #116). SwiftUI's native sidebar `Section` header text
/// (`workspace.displayName`, "Open Documents", "Development") fails the
/// strict Dynamic Type accessibility audit at iPad Air width ("font
/// sizes are partially unsupported") even with an explicit scalable
/// font in the header slot. An ordinary row passes that audit when the
/// text-style font and an explicit accessibility label sit directly on
/// the text. Styled like the old header (semibold, secondary) and
/// marked as a non-selectable header so it reads as a title, not a file.
struct SidebarSectionHeaderRow: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.body)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .selectionDisabled(true)
            .listRowSeparator(.hidden)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel(title)
    }
}

/// Section showing the open workspace folder's contents as an expandable
/// file tree, plus new-file/folder actions and Close / Open-other
/// actions. Listings come from `WorkspaceTreeStore` (async, cached,
/// windowed — issue #43); rows offer create/rename/delete via their
/// context menus, with the actual mutations and confirmations owned
/// by the window view through the callbacks below.
struct WorkspaceTreeSection: View {
    @ObservedObject var session: WorkspaceSession
    @ObservedObject var store: WorkspaceTreeStore
    var onOpenFolder: () -> Void
    var onRequestCloseWorkspace: () -> Void
    var onSelectFile: (URL) -> Void
    var onNewFile: (URL) -> Void
    var onNewFolder: (URL) -> Void
    var onRename: (URL, String) -> Void
    var onRequestDelete: (URL) -> Void
    /// Scratchpad root when resolved (issue #73): at the root the
    /// new-folder action becomes "New Project Folder", a promptless
    /// "New Scratch File" button appears, and direct subfolders
    /// offer "Open as Workspace".
    var scratchpadRoot: URL? = nil
    var onNewScratchFile: () -> Void = {}
    var onOpenAsWorkspace: (URL) -> Void = { _ in }

    @State private var renamingEntry: DirectoryEntry?

    private func isScratchpadRoot(_ workspaceURL: URL) -> Bool {
        guard let scratchpadRoot else { return false }
        return workspaceURL.standardizedFileURL.path
            == scratchpadRoot.standardizedFileURL.path
    }

    var body: some View {
        if let workspace = session.openWorkspace {
            Section {
                SidebarSectionHeaderRow(title: workspace.displayName)
                let window = store.visibleEntries(for: workspace.url)
                ForEach(window.visible) { entry in
                    DirectoryRow(
                        entry: entry,
                        depth: 0,
                        store: store,
                        selectedFileURL: session.selectedFileURL,
                        onSelectFile: onSelectFile,
                        onNewFile: onNewFile,
                        onNewFolder: onNewFolder,
                        onRenameRequest: { renamingEntry = $0 },
                        onDeleteRequest: onRequestDelete,
                        scratchpadRoot: scratchpadRoot,
                        onOpenAsWorkspace: onOpenAsWorkspace
                    )
                }
                if store.isLoading(workspace.url), !store.isLoaded(workspace.url) {
                    loadingRow(depth: 0)
                } else if store.isLoaded(workspace.url), window.total == 0 {
                    emptyRow(depth: 0)
                }
                if window.hasMore {
                    showMoreRow(directory: workspace.url, depth: 0, total: window.total)
                }

                // Issue #86: these actions used to sit side-by-side in
                // HStacks whose combined width exceeds the ~220pt
                // sidebar, so labels wrapped mid-word ("Close Work-
                // space", "New" / "Folder"). Stacked full-width rows
                // reflow by word at any sidebar width / Dynamic Type.
                // Issue #84: the Dynamic Type font goes directly on
                // each Label — a container-level `.font(.body)` does
                // not reach Button labels in sidebar list rows (the
                // audit flagged exactly these as "partially
                // unsupported"), and `.foregroundStyle(.primary)`
                // keeps the accent-blue button tint off body text
                // (the "Open Other Folder…" contrast failure).
                if isScratchpadRoot(workspace.url) {
                    Button(action: onNewScratchFile) {
                        // Text-only (issue #84): an icon in this
                        // row's label keeps the audit's Dynamic
                        // Type check failing ("partially
                        // unsupported") even with scalable fonts on
                        // both parts, in every arrangement tried;
                        // the text-only row passes.
                        Text("New Scratch File")
                            .font(.body)
                            .foregroundStyle(.primary)
                            .padding(.leading, 24)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityLabel("Create a new scratch file in the Scratchpad")
                }
                Button {
                    onNewFile(workspace.url)
                } label: {
                    Label("New File", systemImage: "doc.badge.plus")
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("New file in \(workspace.displayName)")
                Button {
                    onNewFolder(workspace.url)
                } label: {
                    Label(
                        isScratchpadRoot(workspace.url)
                            ? "New Project Folder" : "New Folder",
                        systemImage: "folder.badge.plus")
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel(
                    isScratchpadRoot(workspace.url)
                        ? "New project folder in Scratchpad"
                        : "New folder in \(workspace.displayName)")

                Button(action: onOpenFolder) {
                    Label("Open Other Folder…", systemImage: "folder.badge.plus")
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("Open another folder")
                Button(role: .destructive, action: onRequestCloseWorkspace) {
                    Label("Close Workspace", systemImage: "xmark.circle")
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("Close workspace")
                .accessibilityHint("Returns to the start screen")
            }
            .task(id: workspace.url.path) {
                store.loadIfNeeded(workspace.url)
            }
            .sheet(item: $renamingEntry) { entry in
                FileNamePromptView(
                    title: "Rename",
                    subtitle: "Renaming “\(entry.name)”",
                    initialName: entry.name,
                    submitTitle: "Rename",
                    directory: entry.url.deletingLastPathComponent(),
                    excludingPath: entry.url.path
                ) { newName in
                    onRename(entry.url, newName)
                }
            }
        }
    }

    private func indent(depth: Int) -> some View {
        Color.clear
            .frame(width: CGFloat(depth) * 18, height: 1)
            .accessibilityHidden(true)
    }

    private func loadingRow(depth: Int) -> some View {
        HStack(spacing: 8) {
            indent(depth: depth)
            ProgressView()
            Text("Loading…")
                .font(.body)
                .foregroundStyle(.secondary)
                // Issue #98: label the text, not the HStack container.
                // A container-level `.accessibilityLabel` on these
                // HStack rows emitted a second zero-frame `Other`
                // accessibility element with no font; the Dynamic Type
                // audit reported that element as unsupported with
                // Element:(null).
                .accessibilityLabel("Loading folder contents")
        }
    }

    private func emptyRow(depth: Int) -> some View {
        // Issue #98: a bare Text with the label directly on it. The
        // old HStack (hidden indent spacer + Text + container-level
        // accessibilityLabel) left an extra zero-frame accessibility
        // element and failed the strict Dynamic Type audit on the
        // Scratchpad's empty listing ("Empty folder", Element:(null)).
        Text("Empty folder")
            .font(.body)
            .foregroundStyle(.secondary)
            // Match the old HStack's indent column plus 6pt spacing.
            .padding(.leading, CGFloat(depth) * 18 + 6)
            .accessibilityLabel("Empty folder")
    }

    private func showMoreRow(directory: URL, depth: Int, total: Int) -> some View {
        HStack(spacing: 6) {
            indent(depth: depth)
            Button {
                store.showMore(in: directory)
            } label: {
                Label(
                    "Show More (\(total) items)",
                    systemImage: "chevron.down.circle"
                )
                .font(.body)
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show more items, \(total) total")
        }
    }
}

/// One recursive row of the file tree. Folders expand inline
/// (children stream in from `WorkspaceTreeStore`); files select
/// themselves for the editor. Long-press offers New File/Folder
/// (folders), Rename, and Delete (issue #43).
private struct DirectoryRow: View {
    let entry: DirectoryEntry
    let depth: Int
    @ObservedObject var store: WorkspaceTreeStore
    var selectedFileURL: URL?
    var onSelectFile: (URL) -> Void
    var onNewFile: (URL) -> Void
    var onNewFolder: (URL) -> Void
    var onRenameRequest: (DirectoryEntry) -> Void
    var onDeleteRequest: (URL) -> Void
    var scratchpadRoot: URL? = nil
    var onOpenAsWorkspace: (URL) -> Void = { _ in }

    /// A project subfolder directly inside the Scratchpad root
    /// (issue #73): its context menu opens it as a workspace.
    private var isScratchpadProjectFolder: Bool {
        guard entry.isDirectory, let scratchpadRoot else { return false }
        return entry.url.deletingLastPathComponent().standardizedFileURL.path
            == scratchpadRoot.standardizedFileURL.path
    }

    /// Trackpad/mouse hover over this row (issue #7). Pointer-only:
    /// touch selection still keys off `selectedFileURL`, and hover
    /// changes nothing for VoiceOver.
    @State private var isHovered = false

    private var isExpanded: Bool {
        store.isExpanded(entry.url)
    }

    var body: some View {
        Group {
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: CGFloat(depth) * 18, height: 1)
                    .accessibilityHidden(true)

                if entry.isDirectory {
                    Button {
                        store.toggleExpanded(entry.url)
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            // 44pt hit target (issue #5): a 20pt
                            // chevron is untappable for switch/motor
                            // users and fails the hit-region audit.
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse \(entry.name)" : "Expand \(entry.name)")
                    .accessibilityAddTraits(.isButton)
                } else {
                    // Matches the 44pt chevron column beside it.
                    Color.clear
                        .frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                }

                if entry.isDirectory {
                    folderLabel
                } else {
                    Button {
                        onSelectFile(entry.url)
                    } label: {
                        HStack(spacing: 6) {
                            // No lineLimit (issue #5): at accessibility
                            // Dynamic Type sizes a one-line cap truncates
                            // file names; the row wraps and grows instead.
                            // Issue #98: keep the icon out of the text
                            // label and put the text-style font directly
                            // on the Text — Label(icon+title) inside these
                            // plain sidebar rows failed the strict Dynamic
                            // Type audit ("partially unsupported") once
                            // the workspace tree actually had entries.
                            Image(systemName: fileIconName(for: entry.url))
                                .font(.body)
                                .foregroundStyle(.primary)
                                .accessibilityHidden(true)
                            Text(entry.name)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(entry.name)
                            if entry.isEvictedFromCloud {
                                // Cloud badge (issue #73): an evicted
                                // iCloud file, downloaded on open.
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        entry.isEvictedFromCloud
                            ? "Open file \(entry.name), not downloaded, in iCloud"
                            : "Open file \(entry.name)")
                    .accessibilityIdentifier("sidebar.workspace.entry")
                    .accessibilityAddTraits(selectedFileURL == entry.url ? [.isSelected] : [])
                }
            }

            if entry.isDirectory && isExpanded {
                expandedChildren
            }
        }
        .contextMenu {
            if entry.isDirectory {
                Button {
                    onNewFile(entry.url)
                } label: {
                    Label("New File…", systemImage: "doc.badge.plus")
                }
                .accessibilityLabel("New file in \(entry.name)")
                Button {
                    onNewFolder(entry.url)
                } label: {
                    Label("New Folder…", systemImage: "folder.badge.plus")
                }
                .accessibilityLabel("New folder in \(entry.name)")
                if isScratchpadProjectFolder {
                    Button {
                        onOpenAsWorkspace(entry.url)
                    } label: {
                        Label("Open as Workspace", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("Open \(entry.name) as workspace")
                }
            }
            Button {
                onRenameRequest(entry)
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            .accessibilityLabel("Rename \(entry.name)")
            Button(role: .destructive) {
                onDeleteRequest(entry.url)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityLabel("Delete \(entry.name)")
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .listRowBackground(
            selectedFileURL == entry.url && !entry.isDirectory
                ? Color.accentColor.opacity(0.15)
                : isHovered
                    ? Color.white.opacity(0.08)
                    : Color.clear
        )
    }

    @ViewBuilder
    private var expandedChildren: some View {
        let window = store.visibleEntries(for: entry.url)
        if store.isLoading(entry.url), !store.isLoaded(entry.url) {
            HStack(spacing: 8) {
                Color.clear
                    .frame(width: CGFloat(depth + 1) * 18, height: 1)
                    .accessibilityHidden(true)
                ProgressView()
                Text("Loading…")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Loading \(entry.name)")
            }
        } else if store.isLoaded(entry.url), window.total == 0 {
            // Issue #98: bare Text (label directly on it) rather than
            // an HStack whose hidden indent + container-level label
            // produced an unattributed extra accessibility element.
            Text("Empty folder")
                .font(.body)
                .foregroundStyle(.secondary)
                .padding(.leading, CGFloat(depth + 1) * 18 + 6)
                .accessibilityLabel("Empty folder \(entry.name)")
        } else {
            ForEach(window.visible) { child in
                DirectoryRow(
                    entry: child,
                    depth: depth + 1,
                    store: store,
                    selectedFileURL: selectedFileURL,
                    onSelectFile: onSelectFile,
                    onNewFile: onNewFile,
                    onNewFolder: onNewFolder,
                    onRenameRequest: onRenameRequest,
                    onDeleteRequest: onDeleteRequest,
                    scratchpadRoot: scratchpadRoot,
                    onOpenAsWorkspace: onOpenAsWorkspace
                )
            }
            if window.hasMore {
                HStack(spacing: 6) {
                    Color.clear
                        .frame(width: CGFloat(depth + 1) * 18, height: 1)
                        .accessibilityHidden(true)
                    Button {
                        store.showMore(in: entry.url)
                    } label: {
                        Label(
                            "Show More (\(window.total) items)",
                            systemImage: "chevron.down.circle"
                        )
                        .font(.body)
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show more items in \(entry.name), \(window.total) total")
                }
            }
        }
    }

    private var folderLabel: some View {
        Button {
            store.toggleExpanded(entry.url)
        } label: {
            HStack(spacing: 6) {
                // Issue #98: direct font on the Text (see file row).
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .accessibilityHidden(true)
                Text(entry.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(entry.name)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(isExpanded ? "Collapse" : "Expand") folder \(entry.name)")
        .accessibilityIdentifier("sidebar.workspace.entry")
    }

    private func fileIconName(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "swift":
            return "swift"
        case "py":
            return "terminal"
        case "md", "txt":
            return "doc.text"
        case "rs":
            return "hammer"
        case "json", "yml", "yaml", "toml":
            return "list.bullet.rectangle"
        case "png", "jpg", "jpeg", "gif", "webp":
            return "photo"
        case "zip":
            return "archivebox"
        default:
            return "doc"
        }
    }
}
