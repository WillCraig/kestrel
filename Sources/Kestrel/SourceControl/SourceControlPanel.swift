import SwiftUI

/// Source-control panel (issue #12): changes grouped into Staged /
/// Changes / Untracked with status badges, tap-through to the diff
/// view, commit + amend, a branch picker with checkout, and
/// pull/push/fetch wired to the remote-transport seam (enabled when
/// kestrel-core's transport export lands).
struct SourceControlPanel: View {
    @ObservedObject var model: SourceControlModel
    var workspaceRoot: URL?
    var onOpenFolder: () -> Void
    var onClone: () -> Void = {}
    var onShowCredentials: () -> Void = {}

    @State private var showBranchPicker = false
    @State private var showRemoteEditor = false

    var body: some View {
        List {
            if model.isWorking {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(model.progressText ?? "Working…")
                            .lineLimit(1)
                        Spacer()
                        if model.isSyncing {
                            Button("Cancel") { model.cancelRemoteSync() }
                                .accessibilityLabel("Cancel remote operation")
                                .accessibilityIdentifier("sourceControl.cancel")
                        }
                    }
                    .accessibilityLabel(model.progressText ?? "Working")
                }
            }
            if let message = model.errorMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(message)
                            .font(.body)
                        Spacer()
                        Button("Dismiss") { model.clearError() }
                            .accessibilityLabel("Dismiss error")
                    }
                } header: {
                    Text("Error")
                }
                .accessibilityIdentifier("sourceControl.error")
            }
            content
        }
        .navigationTitle("Source Control")
        .accessibilityIdentifier("sourceControl.panel")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.isWorking || model.loadState != .ready)
                .accessibilityLabel("Refresh source control")
                .accessibilityIdentifier("sourceControl.refresh")
            }
        }
        .task(id: workspaceRoot) {
            await model.load(root: workspaceRoot)
        }
        .onChange(of: workspaceRoot) { _, newRoot in
            Task { await model.load(root: newRoot) }
        }
        .sheet(isPresented: $showBranchPicker) {
            BranchPickerView(model: model)
        }
        .sheet(isPresented: $showRemoteEditor) {
            RemoteURLView(model: model)
        }
        .sheet(isPresented: $model.identityPrompt, onDismiss: {
            if !model.isWorking { model.cancelIdentityPrompt() }
        }) {
            GitIdentityPromptView(model: model)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.loadState {
        case .noWorkspace:
            Section {
                ContentUnavailableView {
                    Label("No Folder Open", systemImage: "folder.badge.plus")
                } description: {
                    Text("Open a folder or clone a repository to see Git status, diffs, and branches.")
                } actions: {
                    Button("Open Folder…") { onOpenFolder() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Open folder")
                        .accessibilityIdentifier("sourceControl.openFolder.empty")
                    Button("Clone Repository…") { onClone() }
                        .accessibilityLabel("Clone repository")
                        .accessibilityIdentifier("sourceControl.cloneRepository.empty")
                }
                .accessibilityIdentifier("sourceControl.noWorkspace")
            }
        case .notARepository(let name):
            Section {
                ContentUnavailableView {
                    Label("Not a Git Repository", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("“\(name)” is not inside a Git repository. Open a folder containing .git, or clone a repository.")
                } actions: {
                    Button("Clone Repository…") { onClone() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Clone repository")
                        .accessibilityIdentifier("sourceControl.cloneRepository.notRepo")
                    Button("Open Folder…") { onOpenFolder() }
                        .accessibilityLabel("Open folder")
                }
                .accessibilityIdentifier("sourceControl.notARepository")
            }
        case .failed(let message):
            Section {
                ContentUnavailableView(
                    "Couldn't Read Repository",
                    systemImage: "internaldrive",
                    description: Text(message)
                )
            }
        case .ready:
            readyContent
        }
    }

    @ViewBuilder
    private var readyContent: some View {
        branchSection
        remoteSection
        repositoryActionsSection
        commitSection
        if model.hasConflicts {
            Section {
                Label("Merge conflicts need resolving in the editor before staging or committing.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.body)
            } header: {
                Text("Conflicts")
            }
            .accessibilityIdentifier("sourceControl.conflicts")
        }
        if let report = model.report {
            if !report.stagedEntries.isEmpty {
                fileSection(title: "Staged Changes", entries: report.stagedEntries, worktreeAxis: false)
            }
            if !report.unstagedEntries.isEmpty {
                fileSection(title: "Changes", entries: report.unstagedEntries, worktreeAxis: true)
            }
            let untracked = report.entries.filter(\.isUntracked)
            if !untracked.isEmpty {
                fileSection(title: "Untracked", entries: untracked, worktreeAxis: true)
            }
            if report.changeCount == 0 {
                Section {
                    ContentUnavailableView(
                        "Working Tree Clean",
                        systemImage: "checkmark.circle",
                        description: Text("No staged or unstaged changes. You're up to date with yourself.")
                    )
                    .accessibilityIdentifier("sourceControl.clean")
                }
            }
            if report.untrackedTruncated {
                Section {
                    Text("Showing the first 5,000 untracked files; the rest are hidden. Stage some files or refresh to continue.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Truncated")
                }
            }
        }
    }

    // MARK: - Sections

    private var branchSection: some View {
        Section {
            Button {
                showBranchPicker = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.branch")
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.currentBranch?.name ?? "Detached HEAD")
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        Text(branchSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Switch…")
                        .font(.body)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .accessibilityLabel("Branch \(model.currentBranch?.name ?? "detached"), \(branchSubtitle). Switch branch")
            .accessibilityIdentifier("sourceControl.branchButton")
        } header: {
            Text("Branch")
        }
    }

    private var branchSubtitle: String {
        guard let branch = model.currentBranch else { return "No branch checked out" }
        var parts: [String] = []
        if let upstream = branch.upstream {
            parts.append("tracking \(upstream)")
        }
        if let aheadBehind = branch.aheadBehind {
            if aheadBehind.ahead > 0 { parts.append("\(aheadBehind.ahead) ahead") }
            if aheadBehind.behind > 0 { parts.append("\(aheadBehind.behind) behind") }
            if aheadBehind.ahead == 0 && aheadBehind.behind == 0 { parts.append("up to date") }
        }
        return parts.isEmpty ? "No upstream" : parts.joined(separator: " · ")
    }

    private var remoteSection: some View {
        Section {
            if let url = model.remoteURL {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.remoteName ?? "origin")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(url)
                            .font(.system(.subheadline, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(3)
                            .accessibilityLabel("Remote URL \(url)")
                            .accessibilityIdentifier("sourceControl.remoteURL")
                    }
                    Spacer()
                    Button("Edit…") { showRemoteEditor = true }
                        .disabled(model.isWorking || model.isSyncing)
                        .accessibilityLabel("Edit remote URL")
                        .accessibilityIdentifier("sourceControl.editRemoteURL")
                }
            } else {
                HStack {
                    Text("No remote configured")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Remote…") { showRemoteEditor = true }
                        .disabled(model.isWorking || model.isSyncing)
                        .accessibilityLabel("Add remote URL")
                        .accessibilityIdentifier("sourceControl.addRemoteURL")
                }
            }
            HStack(spacing: 12) {
                Button {
                    Task { await model.pull() }
                } label: {
                    Label("Pull", systemImage: "arrow.down.circle")
                }
                .disabled(model.isWorking || !model.canSyncRemote)
                .accessibilityLabel("Pull")
                .accessibilityIdentifier("sourceControl.pull")

                Button {
                    Task { await model.push() }
                } label: {
                    Label("Push", systemImage: "arrow.up.circle")
                }
                .disabled(model.isWorking || !model.canSyncRemote)
                .accessibilityLabel("Push")
                .accessibilityIdentifier("sourceControl.push")

                Button {
                    Task { await model.fetch() }
                } label: {
                    Label("Fetch", systemImage: "arrow.triangle.2.circlepath.circle")
                }
                .disabled(model.isWorking || !model.canSyncRemote)
                .accessibilityLabel("Fetch")
                .accessibilityIdentifier("sourceControl.fetch")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            if let reason = model.remoteUnavailableMessage, !model.isWorking {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("sourceControl.remoteUnavailable")
            }
        } header: {
            Text("Remote")
        }
    }

    private var repositoryActionsSection: some View {
        Section {
            Button {
                onClone()
            } label: {
                Label("Clone Repository…", systemImage: "square.and.arrow.down.on.square")
            }
            .accessibilityLabel("Clone repository")
            .accessibilityIdentifier("sourceControl.cloneRepository")
            Button {
                onShowCredentials()
            } label: {
                Label("Credentials & SSH Keys…", systemImage: "key")
            }
            .accessibilityLabel("Credentials and SSH keys")
            .accessibilityIdentifier("sourceControl.credentials")
        } header: {
            Text("Repository")
        } footer: {
            Text("Clone another repository or manage HTTPS tokens and the SSH key used for git.")
        }
    }

    private var commitSection: some View {
        Section {
            TextField("Commit message", text: $model.commitMessage, axis: .vertical)
                .lineLimit(2...5)
                .accessibilityLabel("Commit message")
                .accessibilityIdentifier("sourceControl.commitMessage")
            Toggle("Amend previous commit", isOn: $model.amend)
                .accessibilityLabel("Amend previous commit")
                .accessibilityHint("Rewrites the last commit with the staged changes and the message above")
                .accessibilityIdentifier("sourceControl.amendToggle")
            Button {
                Task { await model.commit() }
            } label: {
                Text(model.amend ? "Amend Commit" : "Commit")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isWorking || !model.canCommit)
            .accessibilityLabel(model.amend ? "Amend commit" : "Commit staged changes")
            .accessibilityHint(model.amend ? "Rewrites the previous commit" : "Creates a commit from the staged changes")
            .accessibilityIdentifier("sourceControl.commitButton")
        } header: {
            Text("Commit")
        } footer: {
            Text(model.amend
                ? "Leave the message empty to keep the previous one."
                : "\(model.stagedCount) staged file\(model.stagedCount == 1 ? "" : "s") will be committed.")
        }
    }

    private func fileSection(
        title: String,
        entries: [FileStatusEntry],
        worktreeAxis: Bool
    ) -> some View {
        Section {
            ForEach(entries) { entry in
                NavigationLink {
                    SourceControlDiffView(model: model, entry: entry)
                } label: {
                    FileStatusRow(entry: entry, worktreeAxis: worktreeAxis)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if entry.isStaged {
                        Button {
                            Task { await model.unstage(path: entry.path) }
                        } label: {
                            Label("Unstage", systemImage: "arrow.uturn.backward")
                        }
                        .accessibilityLabel("Unstage \(entry.fileName)")
                    } else {
                        Button {
                            Task { await model.stage(path: entry.path) }
                        } label: {
                            Label("Stage", systemImage: "arrow.down.doc")
                        }
                        .accessibilityLabel("Stage \(entry.fileName)")
                    }
                }
                .accessibilityIdentifier("sourceControl.file.\(entry.path)")
            }
        } header: {
            Text("\(title) (\(entries.count))")
        }
    }
}

/// One changes-list row: filename, parent path, and status badge(s).
private struct FileStatusRow: View {
    let entry: FileStatusEntry
    let worktreeAxis: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.fileName)
                    .font(.body)
                    .lineLimit(1)
                if entry.path != entry.fileName {
                    Text(directoryPart)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let renameFrom = entry.renameFrom {
                    Text("from \(renameFrom)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            badges
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens the diff")
    }

    private var directoryPart: String {
        let path = entry.path
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 4) {
            if worktreeAxis {
                badge(worktreeStatus.badgeLetter, color: worktreeColor)
            } else {
                badge(entry.indexStatus.badgeLetter, color: indexColor)
            }
            if entry.isStaged && entry.worktreeStatus != .unmodified && entry.worktreeStatus != .untracked {
                badge(entry.worktreeStatus.badgeLetter, color: worktreeColor)
            }
        }
        .accessibilityHidden(true)
    }

    private func badge(_ letter: String, color: Color) -> some View {
        Text(letter)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(color, in: RoundedRectangle(cornerRadius: 5))
    }

    private var worktreeStatus: FileWorktreeStatus { entry.worktreeStatus }

    private var indexColor: Color {
        switch entry.indexStatus {
        case .added: return .green
        case .modified: return .orange
        case .deleted: return .red
        case .renamed: return .purple
        case .typeChanged: return .teal
        case .conflicted: return .red
        case .unmodified: return .gray
        }
    }

    private var worktreeColor: Color {
        switch entry.worktreeStatus {
        case .modified: return .orange
        case .deleted: return .red
        case .typeChanged: return .teal
        case .untracked: return .gray
        case .conflicted: return .red
        case .intentToAdd: return .gray
        case .ignored: return .gray
        case .unmodified: return .gray
        }
    }

    private var accessibilityText: String {
        var text = "\(entry.fileName), \(directoryPart), "
        if entry.isConflicted {
            text += "merge conflict"
        } else if entry.isUntracked {
            text += "untracked"
        } else {
            var parts: [String] = []
            if entry.indexStatus != .unmodified {
                parts.append("\(entry.indexStatus.displayName) (staged)")
            }
            if entry.worktreeStatus != .unmodified {
                parts.append(entry.worktreeStatus.displayName)
            }
            text += parts.joined(separator: ", ")
        }
        return text
    }
}

/// Branch picker sheet: local branches (tap to check out, swipe to
/// delete), remote-tracking branches (tap to check out as a new local
/// branch is a core follow-up — remote rows are informational), and
/// a new-branch field.
private struct BranchPickerView: View {
    @ObservedObject var model: SourceControlModel
    @Environment(\.dismiss) private var dismiss
    @State private var newBranchName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("New branch name", text: $newBranchName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("New branch name")
                        Button("Create") {
                            Task {
                                await model.createBranch(name: newBranchName)
                                newBranchName = ""
                            }
                        }
                        .disabled(newBranchName.trimmingCharacters(in: .whitespaces).isEmpty || model.isWorking)
                        .accessibilityLabel("Create new branch")
                    }
                } header: {
                    Text("New Branch")
                }

                let locals = model.branches.filter { !$0.isRemote }
                if !locals.isEmpty {
                    Section("Local Branches") {
                        ForEach(locals) { branch in
                            Button {
                                Task {
                                    await model.checkout(branch: branch)
                                    if model.errorMessage == nil {
                                        dismiss()
                                    }
                                }
                            } label: {
                                branchRow(branch)
                            }
                            .disabled(model.isWorking || branch.isCurrent)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if !branch.isCurrent {
                                    Button(role: .destructive) {
                                        Task { await model.deleteBranch(branch, force: false) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .accessibilityLabel("Delete branch \(branch.name)")
                                    Button(role: .destructive) {
                                        Task { await model.deleteBranch(branch, force: true) }
                                    } label: {
                                        Label("Force Delete", systemImage: "trash.fill")
                                    }
                                    .accessibilityLabel("Force delete branch \(branch.name)")
                                }
                            }
                            .accessibilityIdentifier("branch.\(branch.name)")
                        }
                    }
                }

                let remotes = model.branches.filter(\.isRemote)
                if !remotes.isEmpty {
                    Section("Remote Branches") {
                        ForEach(remotes) { branch in
                            branchRow(branch)
                                .opacity(0.7)
                                .accessibilityLabel("\(branch.name), remote branch")
                        }
                    }
                }

                if model.branches.isEmpty {
                    Section {
                        Text("No branches yet. Create the first commit, then branches appear here.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Branches")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityLabel("Close branch picker")
                }
            }
        }
        .accessibilityIdentifier("sourceControl.branchPicker")
    }

    private func branchRow(_ branch: BranchInfo) -> some View {
        HStack(spacing: 10) {
            if branch.isCurrent {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(branch.name)
                    .font(.body)
                    .lineLimit(1)
                if let upstream = branch.upstream {
                    Text("tracks \(upstream)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let aheadBehind = branch.aheadBehind,
               aheadBehind.ahead > 0 || aheadBehind.behind > 0 {
                Text(aheadBehindText(aheadBehind))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(branchAccessibilityText(branch))
    }

    private func aheadBehindText(_ value: AheadBehind) -> String {
        var parts: [String] = []
        if value.ahead > 0 { parts.append("↑\(value.ahead)") }
        if value.behind > 0 { parts.append("↓\(value.behind)") }
        return parts.joined(separator: " ")
    }

    private func branchAccessibilityText(_ branch: BranchInfo) -> String {
        var text = branch.name
        if branch.isCurrent { text += ", current branch" }
        if let aheadBehind = branch.aheadBehind {
            if aheadBehind.ahead > 0 { text += ", \(aheadBehind.ahead) commits ahead" }
            if aheadBehind.behind > 0 { text += ", \(aheadBehind.behind) commits behind" }
        }
        return text
    }
}
