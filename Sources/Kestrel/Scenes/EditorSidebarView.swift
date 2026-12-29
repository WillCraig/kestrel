import SwiftUI

/// Editor sidebar chrome (issue #262): the file-tree / open-documents
/// list extracted from `EditorWindowView`. State stays with the window
/// (models are observed, actions arrive as callbacks); layout,
/// identifiers and accessibility behavior are unchanged.
struct EditorSidebarView: View {
    @ObservedObject var model: EditorWindowModel
    @ObservedObject var remoteSession: RemoteWorkspaceSession
    @ObservedObject var workspaceSession: WorkspaceSession
    @ObservedObject var treeStore: WorkspaceTreeStore
    @ObservedObject var sourceControl: SourceControlModel
    @ObservedObject var remoteStore: RemoteHostStore
    var isScratchpadWorkspaceCurrent: Bool
    var isLocalOnly: Bool
    var scratchpadRoot: URL?
    var panelBackground: Color
    var isLightTheme: Bool
    var onOpenScratchpad: () -> Void
    var onNewScratchFile: () -> Void
    var onOpenRemotePicker: () -> Void
    var onOpenRemoteFile: (String) -> Void
    var onOpenRemoteSearch: () -> Void
    var onOpenFolder: () -> Void
    var onRequestCloseWorkspace: () -> Void
    var onSelectFile: (URL) -> Void
    var onNewFile: (URL) -> Void
    var onNewFolder: (URL) -> Void
    var onRename: (URL, String) -> Void
    var onRequestDelete: (URL) -> Void
    var onCloneRepository: () -> Void
    var onOpenRecent: (RecentWorkspace) -> Void
    var onOpenAsWorkspace: (URL) -> Void
    var onShowGitCredentials: () -> Void
    var onOpenInNewWindow: (FileReference) -> Void

    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        List(selection: Binding(
            get: { model.selectedFileID },
            set: { if let id = $0 { model.select(path: id) } }
        )) {
            // Pinned Scratchpad (issue #73): above everything else in
            // the sidebar, with its "+" for a promptless new file.
            ScratchpadPinSection(
                isCurrentWorkspace: isScratchpadWorkspaceCurrent,
                isLocalOnly: isLocalOnly,
                onOpenScratchpad: onOpenScratchpad,
                onNewScratchFile: { onNewScratchFile() }
            )
            if remoteSession.openWorkspace != nil {
                RemoteTreeSection(
                    session: remoteSession,
                    selectedPath: model.selectedFileID,
                    onOpenOther: onOpenRemotePicker,
                    onSelectFile: onOpenRemoteFile,
                    onSearch: onOpenRemoteSearch
                )
            } else if workspaceSession.openWorkspace != nil {
                WorkspaceTreeSection(
                    session: workspaceSession,
                    store: treeStore,
                    onOpenFolder: onOpenFolder,
                    onRequestCloseWorkspace: onRequestCloseWorkspace,
                    onSelectFile: onSelectFile,
                    onNewFile: { directory in
                        onNewFile(directory)
                    },
                    onNewFolder: { directory in
                        onNewFolder(directory)
                    },
                    onRename: onRename,
                    onRequestDelete: onRequestDelete,
                    scratchpadRoot: scratchpadRoot,
                    onNewScratchFile: { onNewScratchFile() },
                    onOpenAsWorkspace: onOpenAsWorkspace
                )
            } else {
                WorkspaceEmptySection(
                    session: workspaceSession,
                    onOpenFolder: onOpenFolder,
                    onClone: onCloneRepository
                )
                RecentWorkspacesSection(session: workspaceSession, onOpenRecent: onOpenRecent)
            }
            // Every open document, starter samples included —
            // the title must not claim they're all Advent of Code
            // (issue #83).
            // Issue #116: sidebar section headers are ordinary header
            // rows (native List section headers fail the strict
            // Dynamic Type audit at iPad Air width).
            Section {
                SidebarSectionHeaderRow(title: "Open Documents")
                ForEach(model.documents) { document in
                    let title = model.tabDisplayName(forPath: document.path)
                    let isSelected = document.id == model.selectedFileID
                    // Hidden icon + direct Text (issue #98 shape),
                    // single-line middle truncation: a wrapped
                    // disambiguated path at the list's bottom edge
                    // audits as contrast-clipped in full-plan runs.
                    HStack(spacing: 6) {
                        Image(systemName: document.reference.symbolName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(title)
                            .font(.subheadline)
                            .foregroundStyle(SidebarChrome.foreground(
                                isLightTheme: isLightTheme,
                                increasedContrast: colorSchemeContrast == .increased))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                            // Issue #84: a bare filename is not a
                            // human-readable label ("solution.py"
                            // fails the audit); spell the action
                            // out like the file-tree rows do.
                            .accessibilityLabel(
                                document.isDirty
                                    ? "Open file \(title), unsaved changes"
                                    : "Open file \(title)")
                    }
                    .tag(document.id)
                    .draggable(document.reference)
                    .contextMenu {
                        Button {
                            onOpenInNewWindow(document.reference)
                        } label: {
                            Label("Open in New Window", systemImage: "macwindow.badge.plus")
                        }
                        Button {
                            model.select(path: document.path)
                        } label: {
                            Label("Open Here", systemImage: "doc")
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                    .listRowSeparator(.hidden)
                    .listRowBackground(
                        isSelected ? Color.primary.opacity(0.12) : panelBackground)
                }
            }
            Section {
                SidebarSectionHeaderRow(title: "Development")
                // Additive change for issue #12: source-control panel
                // (Sources/Kestrel/SourceControl/) driven by the open
                // workspace folder.
                NavigationLink {
                    SourceControlPanel(
                        model: sourceControl,
                        workspaceRoot: workspaceSession.openWorkspace?.url,
                        onOpenFolder: onOpenFolder,
                        onClone: onCloneRepository,
                        onShowCredentials: onShowGitCredentials
                    )
                } label: {
                    // Issue #98: a `Label` inside a sidebar List
                    // NavigationLink left the StaticText partially
                    // unsupported in the strict Dynamic Type audit
                    // ("Source Control" when the row is on screen);
                    // the hidden icon + directly-styled Text with an
                    // explicit label is the passing sidebar-row shape
                    // (see DirectoryRow).
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Source Control")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Source Control")
                    }
                }
                .badge(sourceControl.changeCount)
                .accessibilityIdentifier("sidebar.sourceControl")
                .accessibilityLabel("Source Control, \(sourceControl.changeCount) changes")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                Button {
                    onShowGitCredentials()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "key")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Credentials & SSH Keys")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Credentials and SSH keys")
                    }
                }
                .accessibilityIdentifier("sidebar.gitCredentials")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
            }
            // Issue #84: Remote Hosts gets its own section — as the
            // second NavigationLink in one section its text stayed
            // on a non-scaling font in the accessibility audit
            // (whichever link sits second fails), so each link is
            // now first in its section.
            Section {
                NavigationLink {
                    RemoteHostsView()
                        .environmentObject(remoteStore)
                } label: {
                    // Issue #98: direct scalable text (not Label), same
                    // sidebar-row shape as Source Control above.
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Remote Hosts")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Remote Hosts")
                    }
                }
                .accessibilityIdentifier("sidebar.remoteHosts")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                // Issue #98/#259: direct scalable Text (not Label),
                // same sidebar-row shape as Source Control above —
                // Label rows here fail the strict Dynamic Type audit
                // ("Open Remote Folder…" was flagged on the direct-
                // launch audit screen, issue #259).
                Button {
                    onOpenRemotePicker()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Open Remote Folder…")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Open Remote Folder…")
                    }
                }
                .accessibilityLabel("Open a folder on a remote host")
                .accessibilityIdentifier("sidebar.openRemoteFolder")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                Button {
                    openWindow(id: SceneID.editor.rawValue)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "macwindow.badge.plus")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("New Editor Window")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("New Editor Window")
                    }
                }
                .accessibilityLabel("Open a new editor window")
                .accessibilityIdentifier("sidebar.newEditorWindow")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                if remoteSession.isConnected {
                    Button {
                        onOpenRemoteSearch()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.subheadline)
                                .accessibilityHidden(true)
                            Text("Search on Host…")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("Search on Host…")
                        }
                    }
                    .accessibilityLabel("Search files on the remote host")
                    .accessibilityIdentifier("sidebar.remoteSearch")
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                    .listRowSeparator(.hidden)
                }
            }
        }
        // Plain, not .sidebar (desktop-chrome pass): the sidebar
        // style renders sections as rounded inset cards with
        // tall rows — the "pilled" iPad look. Plain list rows are
        // flush full-width with per-row insets/separators below,
        // like a Zed project panel.
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(panelBackground)
        .accessibilityLabel("Files")
    }
}
