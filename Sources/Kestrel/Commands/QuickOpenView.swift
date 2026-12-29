import SwiftUI

/// Quick Open sheet (⌘P, issue #32): fuzzy file jump over recents,
/// open tabs and the open workspace folder. Ranking lives in
/// `QuickOpenRanker`; this view only renders the current results
/// and reports the pick. Return opens the top result, matching the
/// command palette's keyboard behaviour.
public struct QuickOpenView: View {
    public var recents: [RecentFile]
    public var openDocuments: [EditorDocument]
    public var workspaceFiles: [URL]
    public var onPick: (QuickOpenItem) -> Void
    public var onDismiss: () -> Void

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    public init(
        recents: [RecentFile],
        openDocuments: [EditorDocument],
        workspaceFiles: [URL],
        onPick: @escaping (QuickOpenItem) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.recents = recents
        self.openDocuments = openDocuments
        self.workspaceFiles = workspaceFiles
        self.onPick = onPick
        self.onDismiss = onDismiss
    }

    private var results: [QuickOpenItem] {
        QuickOpenRanker.results(
            query: query,
            recents: recents,
            openDocuments: openDocuments,
            workspaceFiles: workspaceFiles)
    }

    /// Floating palette (desktop-chrome pass): a borderless
    /// input row over a dense list — no navigation title, no
    /// Cancel button. ↑/↓ (and pointer hover) move the
    /// selection, Return opens the selected row, Esc or the
    /// × closes. Presented at a fixed sheet height by the
    /// window (440pt, no grabber).
    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Go to File…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .onSubmit { openSelected() }
                    .accessibilityLabel("Go to file")
                    .accessibilityIdentifier("quickOpen.search")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close quick open")
                .accessibilityIdentifier("quickOpen.close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            if results.isEmpty {
                ContentUnavailableView(
                    "No Matching Files",
                    systemImage: "doc.magnifyingglass",
                    description: Text(
                        "Open a folder from the sidebar, or type part of a file name."))
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                        Button {
                            onPick(item)
                            onDismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: icon(for: item))
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.displayName)
                                    Text(item.path)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                sourceBadge(for: item)
                            }
                        }
                        .accessibilityLabel("\(item.displayName), \(item.path)")
                        .accessibilityAddTraits(index == selectedIndex ? [.isSelected] : [])
                        .listRowBackground(
                            Color.primary.opacity(index == selectedIndex ? 0.10 : 0))
                        .onHover { hovering in
                            if hovering { selectedIndex = index }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quickOpen")
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
        .onKeyPress(.upArrow) {
            moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    private func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        let clamped = min(max(selectedIndex + delta, 0), results.count - 1)
        selectedIndex = clamped
    }

    private func openSelected() {
        guard results.indices.contains(selectedIndex) else { return }
        onPick(results[selectedIndex])
        onDismiss()
    }

    private func icon(for item: QuickOpenItem) -> String {
        switch item.source {
        case .recent: return "clock.arrow.circlepath"
        case .openDocument: return "doc.on.doc"
        case .workspaceFile: return "doc"
        }
    }

    // Xcode previews (issue #261): quick visual checks via the
    // Xcode MCP preview tool (see docs/testing.md). The snapshot
    // suite in EditorChromeSnapshotTests is the gated version.
    @ViewBuilder
    private func sourceBadge(for item: QuickOpenItem) -> some View {
        switch item.source {
        case .recent:
            Text("Recent")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .openDocument:
            Text("Open")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .workspaceFile:
            EmptyView()
        }
    }
}

// MARK: - Previews (issue #261)

private enum QuickOpenPreviewData {
    static var recents: [RecentFile] {
        [
            RecentFile(path: "/workspace/advent-of-code/day-01/solution.py",
                       lastOpenedAt: Date(timeIntervalSince1970: 0)),
            RecentFile(path: "/workspace/notes.md",
                       lastOpenedAt: Date(timeIntervalSince1970: 1)),
        ]
    }

    static var documents: [EditorDocument] {
        [EditorDocument(path: "advent-of-code/day-01/solution.py", text: "")]
    }

    static var workspaceFiles: [URL] {
        [
            URL(fileURLWithPath: "/workspace/src/EditorWindowView.swift"),
            URL(fileURLWithPath: "/workspace/README.md"),
        ]
    }

    static func make() -> QuickOpenView {
        QuickOpenView(
            recents: recents, openDocuments: documents,
            workspaceFiles: workspaceFiles, onPick: { _ in }, onDismiss: {})
    }
}

#Preview("820pt · dark", traits: .fixedLayout(width: 820, height: 440)) {
    QuickOpenPreviewData.make()
        .environment(\.colorScheme, .dark)
}

#Preview("1180pt · light · accessibility", traits: .fixedLayout(width: 1180, height: 440)) {
    QuickOpenPreviewData.make()
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .accessibility1)
}
