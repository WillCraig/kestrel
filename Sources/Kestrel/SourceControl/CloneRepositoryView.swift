import SwiftUI
import KestrelGit

/// "Clone Repository" sheet: repository URL, destination folder + name,
/// progress, cancel and clear errors. On success hands the cloned folder
/// URL back to the window to open as the workspace.
struct CloneRepositoryView: View {
    @ObservedObject var model: RepositoryCloneModel
    var onCloned: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showFolderPicker = false
    @State private var cancelRequested = false

    var body: some View {
        NavigationStack {
            Form {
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
                                .accessibilityLabel("Dismiss clone error")
                        }
                    } header: {
                        Text("Error")
                    }
                    .accessibilityIdentifier("clone.error")
                }

                if model.isCloning {
                    Section {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(cancelRequested ? "Cancelling…" : (model.progressText ?? "Cloning…"))
                                .lineLimit(1)
                            Spacer()
                            Button("Cancel") {
                                cancelRequested = true
                                model.cancel()
                            }
                            .disabled(cancelRequested)
                            .accessibilityLabel("Cancel clone")
                            .accessibilityIdentifier("clone.cancel")
                        }
                    } header: {
                        Text("Progress")
                    }
                    .accessibilityIdentifier("clone.progress")
                }

                Section {
                    TextField("Repository URL", text: Binding(
                        get: { model.url },
                        set: { model.updateURL($0) }
                    ))
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Repository URL")
                    .accessibilityHint("An HTTPS, SSH, file, or local path to clone")
                    .accessibilityIdentifier("clone.url")
                } header: {
                    Text("Repository")
                } footer: {
                    Text("Examples: https://github.com/owner/repo.git, git@github.com:owner/repo.git, or a local folder path. Credentials are read from this iPad's Keychain.")
                }

                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Destination Folder")
                                .font(.body)
                            Text(model.parentDirectory.path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button("Choose…") { showFolderPicker = true }
                            .disabled(model.isCloning)
                            .accessibilityLabel("Choose destination folder")
                            .accessibilityIdentifier("clone.chooseFolder")
                    }
                    TextField("Folder name", text: Binding(
                        get: { model.repoName },
                        set: { model.updateRepoName($0) }
                    ))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(model.isCloning)
                    .accessibilityLabel("Clone folder name")
                    .accessibilityIdentifier("clone.repoName")
                    Button("Use Kestrel Folder") {
                        model.updateParentDirectory(RepositoryCloneModel.defaultKestrelFolder())
                    }
                    .disabled(model.isCloning)
                    .accessibilityIdentifier("clone.useKestrelFolder")
                    if !model.repoName.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text("Clones to: \(model.destinationURL.path)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("clone.destinationPreview")
                    }
                } header: {
                    Text("Destination")
                } footer: {
                    Text("The folder must not exist yet or must be empty. The Kestrel folder is visible in Files under On My iPad › Kestrel.")
                }

                if let validation = model.validationMessage, !model.url.isEmpty {
                    Section {
                        Label(validation, systemImage: "info.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Clone Repository")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(model.isCloning)
                        .accessibilityIdentifier("clone.dismiss")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clone") { startClone() }
                        .disabled(!model.canClone)
                        .accessibilityIdentifier("clone.confirm")
                }
            }
            .sheet(isPresented: $showFolderPicker) {
                WorkspaceFolderPicker(
                    onPick: { url in
                        showFolderPicker = false
                        model.updateParentDirectory(url)
                    },
                    onCancel: { showFolderPicker = false })
            }
        }
    }

    private func startClone() {
        cancelRequested = false
        Task {
            guard let destination = await model.clone() else { return }
            let parent = model.parentDirectory
            let scoped = parent.startAccessingSecurityScopedResource()
            dismiss()
            onCloned(destination)
            if scoped { parent.stopAccessingSecurityScopedResource() }
        }
    }
}
