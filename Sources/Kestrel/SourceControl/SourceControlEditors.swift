import SwiftUI
import KestrelGit

/// Editor for the configured remote's URL (origin when present). Validates
/// and saves to `.git/config`; passwords stay out of the URL and belong in
/// Credentials & SSH Keys.
struct RemoteURLView: View {
    @ObservedObject var model: SourceControlModel
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var errorText: String?
    @State private var isSaving = false

    private var liveValidation: String? {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter a remote URL." }
        return remoteURLValidationError(urlText)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Remote URL", text: $urlText)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isSaving)
                        .accessibilityLabel("Remote URL")
                        .accessibilityIdentifier("remoteURL.field")
                } header: {
                    Text("Remote \(model.remoteName ?? "origin")")
                } footer: {
                    Text("Saved to this repository's .git/config. Use HTTPS, SSH, file://, or a local path. For HTTPS authentication, save a username and token under Credentials & SSH Keys instead of putting a password in the URL.")
                }

                if let error = errorText ?? liveValidation {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                    .accessibilityIdentifier("remoteURL.error")
                }

                if let current = model.remoteURL, current != urlText {
                    Section {
                        Text("Current: \(current)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } header: {
                        Text("Current URL")
                    }
                }
            }
            .navigationTitle("Edit Remote URL")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSaving)
                        .accessibilityIdentifier("remoteURL.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(isSaving || liveValidation != nil)
                        .accessibilityIdentifier("remoteURL.save")
                }
            }
            .onAppear {
                urlText = model.remoteURL ?? ""
            }
        }
    }

    private func save() {
        errorText = nil
        isSaving = true
        Task {
            let saved = await model.updateRemoteURL(urlText)
            isSaving = false
            if saved {
                dismiss()
            } else {
                errorText = model.errorMessage ?? "Could not save the remote URL."
            }
        }
    }
}

/// One-time git identity prompt shown when Commit/Amend needs user.name and
/// user.email. Saves them to the repository config, then finishes the commit.
struct GitIdentityPromptView: View {
    @ObservedObject var model: SourceControlModel
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var email = ""
    @State private var localError: String?
    @State private var isSaving = false

    private var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter your name for git commits."
        }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedEmail.isEmpty {
            return "Enter your email for git commits."
        }
        if !trimmedEmail.contains("@") || trimmedEmail.contains(" ") {
            return "Enter a valid email address."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textContentType(.name)
                        .autocapitalization(.words)
                        .autocorrectionDisabled()
                        .disabled(isSaving)
                        .accessibilityLabel("Git author name")
                        .accessibilityIdentifier("gitIdentity.name")
                    TextField("Email", text: $email)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(isSaving)
                        .accessibilityLabel("Git author email")
                        .accessibilityIdentifier("gitIdentity.email")
                } header: {
                    Text("Set Git Identity")
                } footer: {
                    Text("Kestrel needs user.name and user.email before committing. They are saved to this repository's Git config and reused for future commits.")
                }

                if let error = localError ?? model.identityError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    }
                    .accessibilityIdentifier("gitIdentity.error")
                }
            }
            .navigationTitle(model.amend ? "Identity for Amend" : "Identity for Commit")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.cancelIdentityPrompt()
                        dismiss()
                    }
                    .disabled(isSaving)
                    .accessibilityIdentifier("gitIdentity.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save & Commit") { submit() }
                        .disabled(isSaving || validationError != nil)
                        .accessibilityIdentifier("gitIdentity.save")
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func submit() {
        if let validationError {
            localError = validationError
            return
        }
        localError = nil
        isSaving = true
        Task {
            let ok = await model.submitIdentity(name: name, email: email)
            isSaving = false
            if ok {
                dismiss()
            } else {
                localError = model.identityError ?? model.errorMessage
            }
        }
    }
}
