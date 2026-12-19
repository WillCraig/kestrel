import SwiftUI

/// Unified diff for one changed file (issue #12): staged hunks can be
/// unstaged, unstaged hunks staged or discarded, one at a time, on
/// core's per-hunk C ABI exports (#117). Discarding a hunk or the
/// whole file is destructive and always asks for confirmation first.
/// Binary files get an explanation instead of garbage lines.
struct SourceControlDiffView: View {
    @ObservedObject var model: SourceControlModel
    let entry: FileStatusEntry

    @State private var diffs: SourceControlModel.DiffData?
    @State private var isLoading = true
    @State private var pendingDiscard: PendingDiscard?

    var body: some View {
        List {
            if isLoading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Loading diff…")
                    }
                    .accessibilityLabel("Loading diff")
                }
            } else if let diffs, diffs.binary {
                Section {
                    ContentUnavailableView(
                        "Binary File",
                        systemImage: "doc.badge.gearshape",
                        description: Text("Kestrel can't diff binary content. Open the file to view it.")
                    )
                    .accessibilityIdentifier("diff.binary")
                }
            } else if let diffs {
                fileActions(diffs: diffs)
                if !diffs.staged.isEmpty {
                    hunkSection(title: "Staged Changes", hunks: diffs.staged, mode: .staged)
                }
                if !diffs.unstaged.isEmpty {
                    hunkSection(
                        title: entry.isUntracked ? "Contents" : "Changes",
                        hunks: diffs.unstaged,
                        mode: entry.isUntracked ? .untracked : .unstaged)
                }
                if diffs.staged.isEmpty && diffs.unstaged.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "No Differences",
                            systemImage: "equal.circle",
                            description: Text("This file matches both HEAD and the index.")
                        )
                    }
                }
            }
        }
        .navigationTitle(entry.fileName)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("diff.view")
        .task { await reload() }
        .refreshable { await reload() }
        .alert(item: $pendingDiscard) { pending in
            discardAlert(for: pending)
        }
    }

    // MARK: - Destructive confirmation

    private enum PendingDiscard: Identifiable {
        case hunk(GitHunk, header: String)
        case file

        var id: String {
            switch self {
            case .hunk(let hunk, _):
                return "hunk-\(hunk.oldRange.lowerBound)-\(hunk.newRange.lowerBound)"
            case .file:
                return "file"
            }
        }
    }

    private func discardAlert(for pending: PendingDiscard) -> Alert {
        switch pending {
        case .hunk(let hunk, let header):
            return Alert(
                title: Text("Discard hunk?"),
                message: Text("Reverts the lines in \(header) to the staged content. Discarded edits cannot be recovered."),
                primaryButton: .destructive(Text("Discard Hunk")) {
                    Task {
                        await model.discardHunk(path: entry.path, hunk: hunk)
                        await reload()
                    }
                },
                secondaryButton: .cancel())
        case .file:
            return Alert(
                title: Text("Discard changes to \(entry.fileName)?"),
                message: Text("Reverts the file to its staged content. Discarded edits cannot be recovered."),
                primaryButton: .destructive(Text("Discard Changes")) {
                    Task {
                        await model.discardFile(path: entry.path)
                        await reload()
                    }
                },
                secondaryButton: .cancel())
        }
    }

    private func reload() async {
        isLoading = true
        diffs = await model.diffs(for: entry)
        isLoading = false
    }

    @ViewBuilder
    private func fileActions(diffs: SourceControlModel.DiffData) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    if entry.isStaged || !diffs.staged.isEmpty {
                        Button {
                            Task {
                                await model.unstage(path: entry.path)
                                await reload()
                            }
                        } label: {
                            Label("Unstage File", systemImage: "arrow.uturn.backward")
                        }
                        .accessibilityLabel("Unstage \(entry.fileName)")
                    }
                    if !diffs.unstaged.isEmpty {
                        Button {
                            Task {
                                await model.stage(path: entry.path)
                                await reload()
                            }
                        } label: {
                            Label(entry.isUntracked ? "Stage File" : "Stage Changes", systemImage: "arrow.down.doc")
                        }
                        .accessibilityLabel("Stage \(entry.fileName)")
                    }
                }
                if !entry.isUntracked && !diffs.unstaged.isEmpty {
                    Button(role: .destructive) {
                        pendingDiscard = .file
                    } label: {
                        Label("Discard Changes", systemImage: "trash")
                    }
                    .accessibilityLabel("Discard all unstaged changes to \(entry.fileName)")
                    .accessibilityHint("Asks for confirmation before reverting the file")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.isWorking)
        } header: {
            if let renameFrom = entry.renameFrom {
                Text("Renamed from \(renameFrom)")
            }
        }
    }

    private enum HunkSectionMode {
        case staged
        case unstaged
        case untracked
    }

    private func hunkSection(
        title: String,
        hunks: [DiffHunk],
        mode: HunkSectionMode
    ) -> some View {
        Section {
            ForEach(hunks) { hunk in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(hunk.header)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        hunkButtons(hunk: hunk, mode: mode)
                    }
                    diffLines(hunk)
                }
                .listRowSeparator(.hidden)
                .padding(.vertical, 2)
                .accessibilityElement(children: .contain)
            }
        } header: {
            Text(title)
        }
    }

    @ViewBuilder
    private func hunkButtons(hunk: DiffHunk, mode: HunkSectionMode) -> some View {
        switch mode {
        case .staged:
            Button {
                Task {
                    await model.unstageHunk(path: entry.path, hunk: hunk.core)
                    await reload()
                }
            } label: {
                Label("Unstage Hunk", systemImage: "arrow.uturn.backward")
            }
            .disabled(model.isWorking)
            .accessibilityLabel("Unstage hunk \(hunk.header)")
            .accessibilityHint("Removes only these lines from the index")
        case .unstaged:
            HStack(spacing: 14) {
                Button(role: .destructive) {
                    pendingDiscard = .hunk(hunk.core, header: hunk.header)
                } label: {
                    Label("Discard Hunk", systemImage: "trash")
                }
                .disabled(model.isWorking)
                .accessibilityLabel("Discard hunk \(hunk.header)")
                .accessibilityHint("Asks for confirmation before reverting only these lines in the working copy")

                Button {
                    Task {
                        await model.stageHunk(path: entry.path, hunk: hunk.core)
                        await reload()
                    }
                } label: {
                    Label("Stage Hunk", systemImage: "arrow.down.doc")
                }
                .disabled(model.isWorking)
                .accessibilityLabel("Stage hunk \(hunk.header)")
                .accessibilityHint("Stages only these lines")
            }
        case .untracked:
            EmptyView()
        }
    }

    @ViewBuilder
    private func diffLines(_ hunk: DiffHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(line.oldLineNumber.map(String.init) ?? " ")
                        .frame(width: 30, alignment: .trailing)
                    Text(line.newLineNumber.map(String.init) ?? " ")
                        .frame(width: 30, alignment: .trailing)
                    Text(sign(for: line.kind))
                        .frame(width: 10)
                    Text(line.text.replacingOccurrences(of: "\n", with: ""))
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(backgroundColor(for: line.kind))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityText(for: line))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.white.opacity(0.12), lineWidth: 1))
    }

    private func sign(for kind: DiffLineKind) -> String {
        switch kind {
        case .context: return " "
        case .added: return "+"
        case .removed: return "−"
        }
    }

    private func backgroundColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .context: return Color.white.opacity(0.03)
        case .added: return Color.green.opacity(0.20)
        case .removed: return Color.red.opacity(0.20)
        }
    }

    private func accessibilityText(for line: DiffLine) -> String {
        let content = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch line.kind {
        case .context:
            return "Unchanged line \(line.newLineNumber ?? 0): \(content)"
        case .added:
            return "Added line \(line.newLineNumber ?? 0): \(content)"
        case .removed:
            return "Removed line \(line.oldLineNumber ?? 0): \(content)"
        }
    }
}
