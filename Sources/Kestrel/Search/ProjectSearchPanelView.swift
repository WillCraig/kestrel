import SwiftUI

/// Project search panel (issue #37, ⌘⇧F): query + include glob +
/// option toggles, results grouped by file with the match
/// highlighted in each line (tap jumps to the match), and —
/// once a replacement is typed — a Results/Preview segmented
/// control (per-file before/after lines) over Replace All, which
/// the window applies through the same planner the preview uses.
///
/// Dumb view over `ProjectSearchViewModel`: the window supplies
/// the search root/transport and owns jumps and writes, so the
/// local walk and the host session search surface identically.
struct ProjectSearchPanelView: View {
    @ObservedObject var model: ProjectSearchViewModel
    /// Builds the request's root + transport for the current
    /// workspace (local folder, or the selected remote host).
    var makeSearch: () -> (root: String, transport: ProjectSearchTransport)
    var onJumpToHit: (ProjectSearchHit) -> Void
    var onApplyReplacements: () -> Void
    var onClose: () -> Void

    @FocusState private var queryFocused: Bool
    @State private var mode: PanelMode = .results

    private enum PanelMode: String, CaseIterable {
        case results = "Results"
        case preview = "Preview"
    }

    init(
        model: ProjectSearchViewModel,
        makeSearch: @escaping () -> (root: String, transport: ProjectSearchTransport),
        onJumpToHit: @escaping (ProjectSearchHit) -> Void,
        onApplyReplacements: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.model = model
        self.makeSearch = makeSearch
        self.onJumpToHit = onJumpToHit
        self.onApplyReplacements = onApplyReplacements
        self.onClose = onClose
    }

    private var showsPreviewToggle: Bool {
        !model.replacement.isEmpty && !model.hits.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            controls
            if showsPreviewToggle {
                Picker("Project search mode", selection: $mode) {
                    Text("Results").tag(PanelMode.results)
                    Text("Preview").tag(PanelMode.preview)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .accessibilityLabel("Project search results mode")
            }
            content
            Divider()
            footer
        }
        .background(Color(red: 0x1e / 255, green: 0x1e / 255, blue: 0x2a / 255))
        .onAppear { queryFocused = true }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
        // Issue #82/#184: contain so the panel identifier does not
        // overwrite every control's identifier in the AX tree (query,
        // glob, replacement, results, preview, footer all need to stay
        // addressable).
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Project search panel")
        .accessibilityIdentifier("projectSearchPanel")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.secondary)
            Text("Search in Files")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Spacer()
            if model.isSearching {
                Button {
                    model.cancel()
                } label: {
                    Label("Cancel Search", systemImage: "stop.fill")
                }
                .accessibilityLabel("Cancel project search")
                .accessibilityIdentifier("projectSearch.cancel")
            }
            Button {
                onClose()
            } label: {
                Label("Hide panel", systemImage: "xmark")
            }
            .accessibilityLabel("Hide project search panel")
            .accessibilityIdentifier("projectSearch.close")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                optionToggle(
                    active: model.options.caseSensitive,
                    label: "Match Case", identifier: "projectSearch.caseSensitive") {
                        model.options.caseSensitive.toggle()
                    } content: {
                        Text("Aa").font(.system(.caption, design: .serif).bold())
                    }
                optionToggle(
                    active: model.options.wholeWord,
                    label: "Whole Word", identifier: "projectSearch.wholeWord") {
                        model.options.wholeWord.toggle()
                    } content: {
                        Text("ab").font(.system(.caption, design: .serif).bold())
                            .underline()
                    }
                optionToggle(
                    active: model.options.useRegex,
                    label: "Regular Expression", identifier: "projectSearch.regex") {
                        model.options.useRegex.toggle()
                    } content: {
                        Text(".*").font(.caption.bold())
                    }
                TextField("Search", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160, idealWidth: 300)
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .submitLabel(.search)
                    .focused($queryFocused)
                    .onSubmit { runSearch() }
                    .accessibilityLabel("Project search query")
                    .accessibilityIdentifier("projectSearch.query")
                TextField("Include pattern (optional)", text: $model.glob)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 210)
                    .font(.caption.monospaced())
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .accessibilityLabel("Include pattern")
                    .accessibilityIdentifier("projectSearch.glob")
                Button {
                    runSearch()
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                }
                .disabled(model.query.isEmpty || model.isSearching)
                .accessibilityLabel("Run project search")
                .accessibilityIdentifier("projectSearch.run")
            }
            HStack(spacing: 6) {
                Spacer().frame(width: 132)
                TextField("Replace", text: $model.replacement)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160, idealWidth: 300)
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .accessibilityLabel("Project replace text")
                    .accessibilityIdentifier("projectSearch.replacement")
                Button("Replace All") { onApplyReplacements() }
                    .disabled(model.replacement.isEmpty || model.hits.isEmpty || model.isSearching)
                    .accessibilityLabel("Replace all matches")
                    .accessibilityIdentifier("projectSearch.replaceAll")
                if model.errorMessage == nil, let summary = model.lastApplySummary {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var content: some View {
        if showsPreviewToggle, mode == .preview {
            previewContent
        } else if !model.hasSearched {
            ContentUnavailableView(
                "Search the Workspace",
                systemImage: "magnifyingglass",
                description: Text("Type a query and press Return to search every text file in the open folder."))
                .frame(maxHeight: .infinity)
        } else if model.hits.isEmpty, !model.isSearching {
            ContentUnavailableView(
                model.errorMessage == nil ? "No Results" : "Search Failed",
                systemImage: model.errorMessage == nil ? "magnifyingglass" : "exclamationmark.triangle",
                description: Text(model.errorMessage ?? "No matches for \u{201C}\(model.query)\u{201D} in the searched files."))
                .frame(maxHeight: .infinity)
        } else {
            resultsList
        }
    }

    private var resultsList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.groups) { group in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(group.relativePath)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Text("\(group.matchCount)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 6)
                        ForEach(group.hits) { hit in
                            hitRow(hit)
                        }
                    }
                }
                if model.hits.isEmpty {
                    Text("Searching…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .padding(10)
                }
            }
            .padding(.bottom, 6)
        }
        .accessibilityLabel("Project search results")
        .accessibilityIdentifier("projectSearch.results")
    }

    private func hitRow(_ hit: ProjectSearchHit) -> some View {
        Button {
            onJumpToHit(hit)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Text("\(hit.line):\(hit.column)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 64, alignment: .leading)
                Text(attributedLine(hit))
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Match at \(hit.relativePath) line \(hit.line), column \(hit.column): \(hit.lineText)")
        .accessibilityHint("Opens the file at that location")
    }

    private var previewContent: some View {
        let preview = model.preview()
        return Group {
            if let error = preview.error {
                ContentUnavailableView(
                    "Preview Unavailable",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error))
                    .frame(maxHeight: .infinity)
            } else if preview.files.isEmpty {
                ContentUnavailableView(
                    "Nothing to Replace",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("The replacement text makes no changes to the current matches."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(preview.files) { file in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(file.relativePath)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(file.replacementCount) replacements")
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.top, 6)
                                ForEach(file.lineChanges) { change in
                                    VStack(alignment: .leading, spacing: 1) {
                                        previewLine(symbol: "−", text: change.oldLine, color: .red)
                                        previewLine(symbol: "+", text: change.newLine, color: .green)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 6)
                }
            }
        }
        .accessibilityLabel("Replacement preview")
        .accessibilityIdentifier("projectSearch.preview")
    }

    private func previewLine(symbol: String, text: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(symbol)
                .font(.system(.caption, design: .monospaced).bold())
                .foregroundStyle(color)
                .frame(width: 12)
            Text(text.isEmpty ? " " : text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.primary.opacity(0.85))
                .lineLimit(1)
            Spacer()
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(model.statusText)
                .font(.caption)
                .foregroundStyle(model.errorMessage != nil ? Color.red : Color.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .accessibilityIdentifier("projectSearch.footer")
    }

    private func runSearch() {
        let context = makeSearch()
        model.search(root: context.root, transport: context.transport)
    }

    /// The match substring highlighted, like an editor find
    /// occurrence. Ranges are Character offsets into the line.
    private func attributedLine(_ hit: ProjectSearchHit) -> AttributedString {
        let count = hit.lineText.count
        let lower = max(0, min(hit.matchRangeInLine.lowerBound, count))
        let upper = max(lower, min(hit.matchRangeInLine.upperBound, count))
        guard lower < upper else { return AttributedString(hit.lineText) }
        var result = AttributedString(hit.lineText.prefix(lower))
        var matched = AttributedString(
            hit.lineText.dropFirst(lower).prefix(upper - lower))
        matched.backgroundColor = .yellow
        matched.foregroundColor = .black
        result.append(matched)
        result.append(AttributedString(hit.lineText.suffix(count - upper)))
        return result
    }

    /// One option toggle (same chrome as the find bar's).
    @ViewBuilder
    private func optionToggle<Content: View>(
        active: Bool, label: String, identifier: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .frame(minWidth: 28, minHeight: 28)
        }
        .buttonStyle(.bordered)
        .tint(active ? .blue : .secondary)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .accessibilityIdentifier(identifier)
    }
}
