import Foundation
import SwiftUI

/// One row of the file browser: a file or folder directly inside its parent.
struct DirectoryEntry: Identifiable, Equatable {
    let url: URL
    let isDirectory: Bool

    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

/// Lists directory contents for the sidebar. Real `FileManager` reads
/// (not placeholder data) so folders opened from Files browse correctly
/// today; the kestrel-core project API will replace this behind the same
/// `DirectoryEntry` shape when it lands.
enum FileBrowserLoader {
    /// Direct children of `directory`, folders first, then name.
    /// Dotfiles are included — editor users need e.g. `.gitignore`.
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
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return []
        }

        var entries: [DirectoryEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            entries.append(DirectoryEntry(url: url, isDirectory: isDirectory))
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

/// Sidebar shown in the split view's leading column.
///
/// - No workspace open: empty state with an "Open Folder" action and the
///   recent-workspaces list (reopen / remove, persisted across launches).
/// - Workspace open: the folder's contents as an expandable file tree;
///   tapping a file opens it in the editor pane. Folders are re-read from
///   disk when expanded, so external changes appear on re-expand.
struct FileBrowserSidebar: View {
    @ObservedObject var session: WorkspaceSession
    var onOpenFolder: () -> Void

    @State private var expandedDirectories: Set<String> = []

    var body: some View {
        Group {
            if let workspace = session.openWorkspace {
                workspaceBrowser(workspace)
            } else {
                emptyState
            }
        }
        .navigationTitle(session.openWorkspace?.displayName ?? "Kestrel")
    }

    // MARK: - Empty state + recents

    private var emptyState: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Open a folder to get started", systemImage: "folder.badge.plus")
                        .font(.headline)
                    Text("Open any folder from Files — iCloud Drive, On My iPad, Working Copy, or a document provider. Kestrel remembers it for next launch.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Button(action: onOpenFolder) {
                        Label("Open Folder…", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("Open folder")
                    .accessibilityHint("Choose a folder from Files to open as a workspace")
                    .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
            }

            if !session.recents.isEmpty {
                Section("Recent Workspaces") {
                    ForEach(session.recents) { recent in
                        Button {
                            session.open(recent: recent)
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
    }

    // MARK: - Workspace browser

    @ViewBuilder
    private func workspaceBrowser(_ workspace: WorkspaceSession.OpenWorkspace) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(workspace.displayName)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button(action: onOpenFolder) {
                    Label("Open Other Folder…", systemImage: "folder.badge.plus")
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel("Open another folder")
                Button(role: .destructive, action: session.closeWorkspace) {
                    Label("Close Workspace", systemImage: "xmark.circle")
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel("Close workspace")
                .accessibilityHint("Returns to the start screen")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            List {
                ForEach(FileBrowserLoader.contents(of: workspace.url)) { entry in
                    DirectoryRow(
                        entry: entry,
                        depth: 0,
                        expandedIDs: $expandedDirectories,
                        selectedFileURL: session.selectedFileURL,
                        onSelectFile: { session.select(fileURL: $0) }
                    )
                }
            }
            .listStyle(.plain)
        }
    }

    private func relativeDate(_ date: Date) -> String {
        RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }
}

/// One recursive row of the file tree. Folders expand inline (re-reading
/// their children from disk); files select themselves for the editor pane.
private struct DirectoryRow: View {
    let entry: DirectoryEntry
    let depth: Int
    @Binding var expandedIDs: Set<String>
    var selectedFileURL: URL?
    var onSelectFile: (URL) -> Void

    private var isExpanded: Bool {
        expandedIDs.contains(entry.id)
    }

    var body: some View {
        Group {
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: CGFloat(depth) * 18, height: 1)
                    .accessibilityHidden(true)

                if entry.isDirectory {
                    Button {
                        toggleExpanded()
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse \(entry.name)" : "Expand \(entry.name)")
                    .accessibilityAddTraits(.isButton)
                } else {
                    Color.clear
                        .frame(width: 20, height: 20)
                        .accessibilityHidden(true)
                }

                if entry.isDirectory {
                    folderLabel
                } else {
                    Button {
                        onSelectFile(entry.url)
                    } label: {
                        Label(entry.name, systemImage: fileIconName(for: entry.url))
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open file \(entry.name)")
                    .accessibilityAddTraits(selectedFileURL == entry.url ? [.isSelected] : [])
                }
            }

            if entry.isDirectory && isExpanded {
                ForEach(FileBrowserLoader.contents(of: entry.url)) { child in
                    DirectoryRow(
                        entry: child,
                        depth: depth + 1,
                        expandedIDs: $expandedIDs,
                        selectedFileURL: selectedFileURL,
                        onSelectFile: onSelectFile
                    )
                }
            }
        }
        .listRowBackground(
            selectedFileURL == entry.url && !entry.isDirectory
                ? Color.accentColor.opacity(0.15)
                : Color.clear
        )
    }

    private var folderLabel: some View {
        Button {
            toggleExpanded()
        } label: {
            Label(entry.name, systemImage: isExpanded ? "folder.fill" : "folder")
                .font(.body)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(isExpanded ? "Collapse" : "Expand") folder \(entry.name)")
    }

    private func toggleExpanded() {
        if isExpanded {
            expandedIDs.remove(entry.id)
        } else {
            expandedIDs.insert(entry.id)
        }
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
