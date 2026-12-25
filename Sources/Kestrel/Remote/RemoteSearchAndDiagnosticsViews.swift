import SwiftUI

/// Host-side project search sheet: runs the query on the remote host
/// (the daemon streams hits back) and opens the chosen file in the
/// editor. Search executes where the files are, so a repo-wide query
/// never pulls the tree onto the iPad first.
struct RemoteSearchView: View {
    @ObservedObject var session: RemoteWorkspaceSession
    /// Called with the hit's path when a result is tapped.
    var onOpenHit: (RemoteSearchHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var useRegex = false
    @State private var caseSensitive = false
    @State private var results: [RemoteSearchHit] = []
    @State private var hasSearched = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Search text or pattern", text: $query)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Search pattern")
                        .accessibilityIdentifier("remote.search.query")
                    Toggle("Regular expression", isOn: $useRegex)
                    Toggle("Case sensitive", isOn: $caseSensitive)
                    Button {
                        Task { await runSearch() }
                    } label: {
                        if session.isSearching {
                            HStack { ProgressView(); Text("Searching host…") }
                        } else {
                            Label("Search on Host", systemImage: "magnifyingglass")
                        }
                    }
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || session.isSearching || !session.isConnected)
                    .accessibilityIdentifier("remote.search.run")
                } header: {
                    Text("Search")
                } footer: {
                    if let root = session.openWorkspace?.rootPath {
                        Text("Runs on \(session.openWorkspace?.host.displayName ?? "the host") under \(root).")
                    }
                }

                Section("Results") {
                    if !hasSearched {
                        Text("Results appear here. Tap one to open its file.")
                            .foregroundStyle(.secondary)
                    } else if results.isEmpty && !session.isSearching {
                        Label("No matches on the host.", systemImage: "magnifyingglass")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(results.enumerated()), id: \.offset) { _, hit in
                            Button {
                                onOpenHit(hit)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\((hit.path as NSString).lastPathComponent):\(hit.line)")
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    if let column = hit.column {
                                        Text("Column \(column)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(hit.text.trimmingCharacters(in: .whitespaces))
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .accessibilityLabel("\(hit.path) line \(hit.line)")
                            .accessibilityIdentifier("remote.search.result")
                        }
                    }
                }
            }
            .navigationTitle("Search on Host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func runSearch() async {
        let pattern = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return }
        results = await session.search(pattern: pattern, regex: useRegex,
                                       caseSensitive: caseSensitive)
        hasSearched = true
    }
}

/// Inspector section for remote documents: the language server's
/// published diagnostics for the selected file, plus the completion
/// entry point. Renders only for remote documents with a session.
struct RemoteDiagnosticsSection: View {
    @ObservedObject var lsp: RemoteLspSession
    var documentPath: String
    var onRequestCompletions: () -> Void
    /// Tapping a diagnostic opens/focuses its file and jumps to the
    /// reported line/column when provided.
    var onSelectDiagnostic: ((RemoteDiagnostic) -> Void)? = nil

    private var diagnostics: [RemoteDiagnostic] {
        lsp.diagnostics(forPath: documentPath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Language Server").font(.headline)
                Spacer()
                if let name = lsp.serverName {
                    Text(name).font(.caption).foregroundStyle(.secondary)
                }
            }
            if lsp.failureMessage != nil {
                Label(lsp.failureMessage ?? "", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.subheadline)
            } else if diagnostics.isEmpty {
                Label("No problems reported", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.subheadline)
            } else {
                ForEach(diagnostics) { diagnostic in
                    let row = HStack(alignment: .top, spacing: 8) {
                        Image(systemName: diagnostic.symbolName)
                            .foregroundStyle(color(for: diagnostic.severity))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(diagnostic.message)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Text("Ln \(diagnostic.line), Col \(diagnostic.column)"
                                 + (diagnostic.source.map { " · \($0)" } ?? ""))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(diagnostic.severityName) at line \(diagnostic.line), column \(diagnostic.column): \(diagnostic.message)")
                    if let onSelectDiagnostic {
                        Button {
                            onSelectDiagnostic(diagnostic)
                        } label: {
                            row
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("remote.diagnostic")
                    } else {
                        row
                    }
                }
            }
            Button(action: onRequestCompletions) {
                Label("Insert Completion…", systemImage: "textformat")
            }
            .disabled(!lsp.isReady)
            .accessibilityLabel("Request completions from the language server at the cursor")
            .accessibilityIdentifier("remote.diagnostics.completions")
        }
        .accessibilityElement(children: .contain)
    }

    private func color(for severity: Int) -> Color {
        switch severity {
        case 1: return .red
        case 2: return .orange
        default: return .secondary
        }
    }
}

/// Completion candidates returned by the host language server; picking
/// one inserts its (snippet-expanded) text at the editor caret.
struct RemoteCompletionSheet: View {
    var items: [RemoteCompletionItem]
    var onPick: (RemoteCompletionItem) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    ContentUnavailableView(
                        "No Completions",
                        systemImage: "textformat",
                        description: Text("The language server returned no suggestions at the cursor."))
                } else {
                    ForEach(items) { item in
                        Button {
                            onPick(item)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.label)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                if let detail = item.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .accessibilityLabel("Insert \(item.label)")
                        .accessibilityIdentifier("remote.completion.item")
                    }
                }
            }
            .navigationTitle("Completions")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
