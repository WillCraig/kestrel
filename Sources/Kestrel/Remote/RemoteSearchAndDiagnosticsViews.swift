import SwiftUI
import KestrelLsp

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
    /// Issue #193 navigation entry points: hover, go-to-definition,
    /// references, and rename. Each button disables itself when the
    /// server didn't advertise the provider.
    var onRequestHover: (() -> Void)? = nil
    var onGoToDefinition: (() -> Void)? = nil
    var onRequestReferences: (() -> Void)? = nil
    var onRequestRename: (() -> Void)? = nil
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
            if lsp.isReady {
                Text(navigationSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote.lsp.capabilities")
            }
            Button(action: onRequestCompletions) {
                Label("Insert Completion…", systemImage: "textformat")
            }
            .disabled(!lsp.isReady)
            .accessibilityLabel("Request completions from the language server at the cursor")
            .accessibilityIdentifier("remote.diagnostics.completions")
            if let onRequestHover {
                Button(action: onRequestHover) {
                    Label("Hover at Cursor", systemImage: "text.bubble")
                }
                .disabled(!lsp.isReady || !lsp.supports(.hover))
                .accessibilityIdentifier("remote.diagnostics.hover")
            }
            if let onGoToDefinition {
                Button(action: onGoToDefinition) {
                    Label("Go to Definition", systemImage: "arrow.turn.down.right")
                }
                .disabled(!lsp.isReady || !lsp.supports(.definition))
                .accessibilityIdentifier("remote.diagnostics.definition")
            }
            if let onRequestReferences {
                Button(action: onRequestReferences) {
                    Label("Find References", systemImage: "link")
                }
                .disabled(!lsp.isReady || !lsp.supports(.references))
                .accessibilityIdentifier("remote.diagnostics.references")
            }
            if let onRequestRename {
                Button(action: onRequestRename) {
                    Label("Rename Symbol…", systemImage: "pencil")
                }
                .disabled(!lsp.isReady || !lsp.supports(.rename))
                .accessibilityIdentifier("remote.diagnostics.rename")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var navigationSummary: String {
        let names: [(NavigationFeature, String)] = [
            (.hover, "hover"),
            (.definition, "definition"),
            (.references, "references"),
            (.rename, "rename"),
        ]
        let available = names.filter { lsp.supports($0.0) }.map(\.1)
        if available.isEmpty { return "Navigation: none advertised" }
        return "Navigation: " + available.joined(separator: ", ")
    }

    private func color(for severity: Int) -> Color {
        switch severity {
        case 1: return .red
        case 2: return .orange
        default: return .secondary
        }
    }
}

/// Floating hover card shown at the caret with the host language
/// server's markdown documentation.
struct RemoteHoverCardView: View {
    var info: RemoteHoverInfo
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label("Hover", systemImage: "text.bubble")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss hover")
                .accessibilityIdentifier("remote.hover.dismiss")
            }
            ScrollView {
                Text(info.markdown)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.3), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        .frame(maxWidth: 340)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Hover documentation: \(info.markdown)")
        .accessibilityIdentifier("remote.hover.card")
    }
}

/// References panel: the same row shape as project search results
/// (file:line, optional column/preview) fed by `textDocument/references`.
struct RemoteReferencesView: View {
    var symbol: String
    var items: [RemoteReferenceItem]
    var onOpen: (RemoteReferenceItem) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if items.isEmpty {
                        Label("No references found.", systemImage: "link.badge.plus")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("remote.references.empty")
                    } else {
                        ForEach(items) { item in
                            Button {
                                onOpen(item)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\((item.path as NSString).lastPathComponent):\(item.line)")
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Text(item.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let preview = item.preview, !preview.isEmpty {
                                        Text(preview)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .accessibilityLabel("\(item.path) line \(item.line)")
                            .accessibilityIdentifier("remote.references.result")
                        }
                    }
                } header: {
                    Text(symbol)
                } footer: {
                    if !items.isEmpty {
                        Text("\(items.count) reference\(items.count == 1 ? "" : "s")")
                    }
                }
            }
            .navigationTitle("References")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .accessibilityIdentifier("remote.references.panel")
    }
}

/// Rename prompt: asks for a new symbol name and reports the outcome
/// of applying the server's workspace edit through the host write path.
struct RemoteRenameSheet: View {
    var symbol: String
    var initialName: String
    var onRename: (String) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var newName: String
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    init(symbol: String, initialName: String, onRename: @escaping (String) async -> String?) {
        self.symbol = symbol
        self.initialName = initialName
        self.onRename = onRename
        _newName = State(initialValue: initialName)
    }

    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("New name", text: $newName)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("New symbol name")
                        .accessibilityIdentifier("remote.rename.field")
                } header: {
                    Text("Rename \(symbol)")
                } footer: {
                    Text("Applies the language server's workspace edit to every affected file on the host.")
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("remote.rename.error")
                    }
                }
            }
            .navigationTitle("Rename Symbol")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("remote.rename.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text("Rename")
                        }
                    }
                    .disabled(trimmedName.isEmpty || isSubmitting)
                    .accessibilityIdentifier("remote.rename.confirm")
                }
            }
        }
    }

    private func submit() async {
        let name = trimmedName
        guard !name.isEmpty else { return }
        isSubmitting = true
        errorMessage = await onRename(name)
        isSubmitting = false
        if errorMessage == nil { dismiss() }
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
