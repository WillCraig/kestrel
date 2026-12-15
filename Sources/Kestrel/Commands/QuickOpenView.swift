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

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextField("Go to File…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .padding()
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .onSubmit { openFirst() }
                    .accessibilityLabel("File search")
                    .accessibilityIdentifier("quickOpen.search")
                if results.isEmpty {
                    ContentUnavailableView(
                        "No Matching Files",
                        systemImage: "doc.magnifyingglass",
                        description: Text(
                            "Open a folder from the sidebar, or type part of a file name."))
                        .frame(maxHeight: .infinity)
                } else {
                    List(results) { item in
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
                    }
                }
            }
            .navigationTitle("Go to File")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDismiss)
                }
            }
        }
        .accessibilityIdentifier("quickOpen")
        .onAppear { searchFocused = true }
    }

    private func openFirst() {
        guard let first = results.first else { return }
        onPick(first)
        onDismiss()
    }

    private func icon(for item: QuickOpenItem) -> String {
        switch item.source {
        case .recent: return "clock.arrow.circlepath"
        case .openDocument: return "doc.on.doc"
        case .workspaceFile: return "doc"
        }
    }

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
