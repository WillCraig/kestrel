import SwiftUI

/// Remote-workspace section for the window sidebar: the open folder on
/// the host as an expandable tree fed by ``RemoteWorkspaceSession``
/// listings (loaded on expand, refreshed live by the daemon watch).
/// Mirrors the local `WorkspaceTreeSection` shape so both sidebars read
/// the same way. Renders nothing when no remote folder is open.
struct RemoteTreeSection: View {
    @ObservedObject var session: RemoteWorkspaceSession
    var selectedPath: String?
    var onOpenOther: () -> Void
    var onSelectFile: (String) -> Void
    var onSearch: () -> Void

    @State private var expandedPaths: Set<String> = []

    var body: some View {
        if let workspace = session.openWorkspace {
            Section {
                // Same header shape as the local tree
                // (desktop-chrome pass): micro-label section
                // header row, not a native section header.
                SidebarSectionHeaderRow(title: workspace.displayName)
                Label("\(workspace.host.displayName) · \(workspace.rootPath)",
                      systemImage: "server.rack")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .listRowInsets(EdgeInsets(top: 1, leading: 12, bottom: 3, trailing: 8))
                    .listRowSeparator(.hidden)

                ForEach(session.entries(for: workspace.rootPath)) { entry in
                    RemoteDirectoryRow(
                        entry: entry,
                        depth: 0,
                        session: session,
                        expandedPaths: $expandedPaths,
                        selectedPath: selectedPath,
                        onSelectFile: onSelectFile)
                }

                // Issues #86/#84: match the local tree — each
                // action its own dense row, Dynamic Type font on
                // the Label, never a row wider than the sidebar.
                Button(action: onOpenOther) {
                    // Text-only: icon-in-label sidebar Button
                    // rows fail the Dynamic Type audit (#84).
                    Text("Open Other…")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("Open another remote folder")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                Button(action: onSearch) {
                    Text("Search Host…")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("Search files on the host")
                .disabled(!session.isConnected)
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                // No destructive role: see Close Workspace in
                // FileBrowserSidebar (audit font-scaling trap).
                Button {
                    session.disconnect()
                } label: {
                    Text("Disconnect")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityLabel("Disconnect from \(workspace.host.displayName)")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
            }
        }
    }
}

/// One recursive row of the remote tree. Folders load their children
/// from the host when expanded; files open in the editor on tap.
private struct RemoteDirectoryRow: View {
    let entry: RemoteDirectoryEntry
    let depth: Int
    @ObservedObject var session: RemoteWorkspaceSession
    @Binding var expandedPaths: Set<String>
    var selectedPath: String?
    var onSelectFile: (String) -> Void

    @State private var isHovered = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var rowBackground: Color {
        SidebarChrome.panelBackground(
            isLightTheme: SidebarChrome.isLightTheme,
            increasedContrast: colorSchemeContrast == .increased)
    }

    private var rowForeground: Color {
        SidebarChrome.foreground(
            isLightTheme: SidebarChrome.isLightTheme,
            increasedContrast: colorSchemeContrast == .increased)
    }

    /// Mirrors the local tree's scaled row height (28pt
    /// standard, 44pt at accessibility sizes).
    private var rowHeight: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 44 : 28
    }

    private var isExpanded: Bool { expandedPaths.contains(entry.path) }

    var body: some View {
        Group {
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: CGFloat(depth) * 14, height: 1)
                    .accessibilityHidden(true)

                if entry.isDirectory {
                    Button {
                        toggleExpanded()
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: rowHeight, minHeight: rowHeight)
                            .contentShape(Rectangle())
                            .accessibilityHidden(true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse \(entry.name)" : "Expand \(entry.name)")
                    .accessibilityAddTraits(.isButton)
                } else {
                    Color.clear
                        .frame(width: rowHeight, height: 1)
                        .accessibilityHidden(true)
                }

                if entry.isDirectory {
                    Button {
                        toggleExpanded()
                    } label: {
                        // Hidden icon + direct Text (issue #98
                        // shape, mirroring the local tree).
                        HStack(spacing: 6) {
                            Image(systemName: isExpanded ? "folder.fill" : "folder")
                                .font(.subheadline)
                                .foregroundStyle(rowForeground)
                                .accessibilityHidden(true)
                            Text(entry.name)
                                .font(.subheadline)
                                .foregroundStyle(rowForeground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: rowHeight, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(isExpanded ? "Collapse" : "Expand") folder \(entry.name)")
                } else {
                    Button {
                        onSelectFile(entry.path)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: Self.fileIconName(for: entry.path))
                                .font(.subheadline)
                                .foregroundStyle(rowForeground)
                                .accessibilityHidden(true)
                            Text(entry.name)
                                .font(.subheadline)
                                .foregroundStyle(rowForeground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: rowHeight, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open file \(entry.name) on the host")
                    .accessibilityAddTraits(selectedPath == entry.path ? [.isSelected] : [])
                }

                if entry.isDirectory && isExpanded && !session.isLoaded(entry.path) {
                    ProgressView()
                }
            }

            if entry.isDirectory && isExpanded {
                ForEach(session.entries(for: entry.path)) { child in
                    RemoteDirectoryRow(
                        entry: child,
                        depth: depth + 1,
                        session: session,
                        expandedPaths: $expandedPaths,
                        selectedPath: selectedPath,
                        onSelectFile: onSelectFile)
                }
            }
        }
        .onHover { hovering in isHovered = hovering }
        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(
            selectedPath == entry.path && !entry.isDirectory
                ? Color.primary.opacity(0.12)
                : isHovered ? Color.primary.opacity(0.06) : rowBackground)
    }

    private func toggleExpanded() {
        if isExpanded {
            expandedPaths.remove(entry.path)
        } else {
            expandedPaths.insert(entry.path)
            Task { await session.loadDirectory(entry.path) }
        }
    }

    static func fileIconName(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return "swift"
        case "py": return "terminal"
        case "java": return "cup.and.saucer"
        case "md": return "doc.richtext"
        case "txt": return "doc.plaintext"
        case "rs": return "hammer"
        case "ts", "js": return "textformat"
        case "json", "yml", "yaml", "toml", "gradle": return "list.bullet.rectangle"
        case "png", "jpg", "jpeg", "gif", "webp": return "photo"
        case "zip": return "archivebox"
        default: return "doc"
        }
    }
}
