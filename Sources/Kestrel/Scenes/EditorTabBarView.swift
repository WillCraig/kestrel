import SwiftUI
import UniformTypeIdentifiers

/// Editor tab bar chrome (issue #262): the open-document tabs row
/// extracted from `EditorWindowView`. `editorBackground` is the
/// active tab's canvas colour, resolved by the window.
struct EditorTabBarView: View {
    @ObservedObject var model: EditorWindowModel
    var panelBackground: Color
    var isLightTheme: Bool
    var editorBackground: Color
    var onCloseTab: (String) -> Void
    var onOpenInNewWindow: (FileReference) -> Void
    var onNewScratchFile: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    /// Flush rectangular tabs (desktop-chrome pass), Zed-style:
    /// square tabs attached to the editor — the active tab takes
    /// the editor canvas colour and merges into it, inactive
    /// tabs sit on the panel surface. Dense (36pt) at standard
    /// Dynamic Type sizes, full 44pt at accessibility sizes
    /// (the issue-#5 hit-target contract, scaled like the
    /// inspector rows). The close × lives on the active tab
    /// (dirty budgets ask first); inactive dirty tabs show the
    /// unsaved-changes dot (issue #50). Shrink-to-fit, no
    /// horizontal scroll (sidebar pass): tabs compress and
    /// truncate instead of sliding off-edge — a tab half-clipped
    /// at a scroll edge audits as contrast-failed, and every
    /// tab stays reachable at any count.
    var body: some View {
        let tabHeight: CGFloat = dynamicTypeSize.isAccessibilitySize ? 44 : 36
        return HStack(spacing: 0) {
                    ForEach(model.documents) { document in
                        let isSelected = document.id == model.selectedFileID
                        let title = model.tabDisplayName(forPath: document.path)
                        HStack(spacing: 6) {
                            Button {
                                model.select(path: document.path)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: document.reference.symbolName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    // Middle-truncate at standard
                                    // sizes so compressed tabs stay
                                    // one line; wrap at accessibility
                                    // sizes (the tab grows, never clips).
                                    Text(title)
                                        .font(.callout)
                                        .foregroundStyle(SidebarChrome.foreground(
                                            isLightTheme: isLightTheme,
                                            increasedContrast: colorSchemeContrast == .increased))
                                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 99 : 1)
                                        .truncationMode(.middle)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                // minHeight (not fixed height): the
                                // tap target fills the tab at
                                // standard sizes and grows with
                                // wrapped accessibility-size titles.
                                .frame(minHeight: tabHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            // Label on the button itself, not the
                            // tab HStack: a container-level label
                            // over the two tab buttons emits a
                            // zero-frame null element the audit
                            // flags (issue #98 pattern).
                            .accessibilityLabel(
                                document.isDirty
                                    ? "\(title) tab, unsaved changes"
                                    : "\(title) tab")
                            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                            if isSelected {
                                Button {
                                    onCloseTab(document.path)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.semibold))
                                        .frame(
                                            width: dynamicTypeSize.isAccessibilitySize ? 28 : 20,
                                            height: dynamicTypeSize.isAccessibilitySize ? 28 : 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Close \(title)")
                                .accessibilityIdentifier("tab.close")
                            } else if document.isDirty {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 7, height: 7)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 10)
                        // minHeight, not height: at accessibility
                        // sizes the title wraps/grows and the tab
                        // (and bar) must grow with it, never clip
                        // (the smoke test's accessibility audit).
                        .frame(minHeight: tabHeight)
                        .frame(maxWidth: 220)
                        .foregroundStyle(.primary)
                        .background(isSelected ? editorBackground : panelBackground)
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(isSelected ? Color.accentColor : Color.clear)
                                .frame(height: 2)
                                .accessibilityHidden(true)
                        }
                        .overlay(alignment: .trailing) {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 1)
                                .accessibilityHidden(true)
                        }
                        .draggable(document.reference)
                        .id(document.id)
                        .contextMenu {
                            Button {
                                onOpenInNewWindow(document.reference)
                            } label: {
                                Label("Open in New Window", systemImage: "macwindow.badge.plus")
                            }
                            Button(role: .destructive) {
                                onCloseTab(document.path)
                            } label: {
                                Label("Close Tab", systemImage: "xmark")
                            }
                        }
                    }
                    Button {
                        onNewScratchFile()
                    } label: {
                        Image(systemName: "plus")
                            .font(.callout)
                            .frame(width: 32, height: tabHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("New scratch file")
                    .accessibilityIdentifier("tabBar.newScratchFile")
                }
        .background(panelBackground)
        .onDrop(of: [.data, .plainText], delegate: TabBarDropDelegate(model: model))
        .accessibilityLabel("Open files. Drag a tab out of the bar to open it in a new window.")
    }
}

/// Drop handling for the tab bar: a drop that lands *inside* the bar just
/// selects the file in the current window.
private struct TabBarDropDelegate: DropDelegate {
    let model: EditorWindowModel

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [UTType.data.identifier, UTType.plainText.identifier]).first else {
            return false
        }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.data.identifier) { data, _ in
            guard let data, let file = FileDropPolicy.fileReference(fromDraggedData: data) else { return }
            DispatchQueue.main.async { model.open(file) }
        }
        return true
    }

    func dropEntered(info: DropInfo) {}
    func dropExited(info: DropInfo) {}
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
}

// MARK: - Previews (issue #261)

/// Preview host: the sample-project model gives three real tabs
/// ("solution.py" selected, with its close ×) at both gate widths.
/// Quick visual checks via the Xcode MCP preview tool — see
/// docs/testing.md; the gated version is EditorChromeSnapshotTests.
private struct EditorTabBarPreview: View {
    @StateObject private var model = EditorWindowModel()
    var isLightTheme: Bool

    var body: some View {
        EditorTabBarView(
            model: model,
            panelBackground: SidebarChrome.panelBackground(
                isLightTheme: isLightTheme, increasedContrast: false),
            isLightTheme: isLightTheme,
            editorBackground: Color(editorRGBA: isLightTheme
                ? EditorFrameBuilder.Theme.kestrelDay.background
                : EditorFrameBuilder.Theme.kestrelNight.background),
            onCloseTab: { _ in },
            onOpenInNewWindow: { _ in },
            onNewScratchFile: {})
    }
}

#Preview("820pt · dark · accessibility", traits: .fixedLayout(width: 820, height: 160)) {
    EditorTabBarPreview(isLightTheme: false)
        .environment(\.colorScheme, .dark)
        .environment(\.dynamicTypeSize, .accessibility1)
}

#Preview("1180pt · light", traits: .fixedLayout(width: 1180, height: 48)) {
    EditorTabBarPreview(isLightTheme: true)
        .environment(\.colorScheme, .light)
}
