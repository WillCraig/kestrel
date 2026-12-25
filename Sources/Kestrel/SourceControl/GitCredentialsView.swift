import SwiftUI

extension Notification.Name {
    /// Posted when the git SSH key selection or SSH key list changes so the
    /// window can re-attach its SSH auth provider.
    static let gitCredentialsChanged = Notification.Name("kestrel.gitCredentialsChanged")
}

/// "Credentials & SSH Keys" screen: save/remove HTTPS username + token for
/// a remote URL (Keychain only; secrets are never shown or logged) and pick
/// the SSH key used for git. Host-key checking stays fail-closed in
/// `SourceControlSSHAuthProvider`.
struct GitCredentialsView: View {
    @EnvironmentObject private var remoteStore: RemoteHostStore
    @StateObject private var model: GitCredentialsModel
    @AppStorage(SourceControlSSHAuthProvider.gitSSHKeyDefaultsKey)
    private var gitSSHKeyID: String = ""

    @State private var token = ""
    @State private var showSSHKeys = false

    init(store: GitCredentialStoring = KeychainGitCredentialProvider()) {
        _model = StateObject(wrappedValue: GitCredentialsModel(store: store))
    }

    private var selectedGitKeyExists: Bool {
        guard !gitSSHKeyID.isEmpty, let id = UUID(uuidString: gitSSHKeyID) else { return false }
        return remoteStore.key(id: id) != nil
    }

    var body: some View {
        List {
            if let error = model.errorMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        Text(error)
                            .font(.body)
                        Spacer()
                        Button("Dismiss") { model.clearMessages() }
                            .accessibilityLabel("Dismiss credentials error")
                    }
                } header: {
                    Text("Error")
                }
                .accessibilityIdentifier("gitCredentials.error")
            }
            if let status = model.statusMessage {
                Section {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                .accessibilityIdentifier("gitCredentials.status")
            }

            Section {
                TextField("Remote URL", text: $model.url)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("HTTPS remote URL")
                    .accessibilityHint("Credentials are saved for this URL's scheme, host and port")
                    .accessibilityIdentifier("gitCredentials.url")
                TextField("Username", text: $model.username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Username")
                    .accessibilityIdentifier("gitCredentials.username")
                SecureField("Token or password", text: $token)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Token or password")
                    .accessibilityHint("Stored in the Keychain and never shown again")
                    .accessibilityIdentifier("gitCredentials.token")
                Button("Save Credential") {
                    if model.save(token: token) {
                        token = ""
                    }
                }
                .disabled(model.url.trimmingCharacters(in: .whitespaces).isEmpty
                    || model.username.trimmingCharacters(in: .whitespaces).isEmpty
                    || token.isEmpty)
                .accessibilityLabel("Save HTTPS credential")
                .accessibilityIdentifier("gitCredentials.save")
            } header: {
                Text("HTTPS Credentials")
            } footer: {
                Text("Saved only in this iPad's Keychain, keyed by the remote URL's scheme/host/port. Tokens are never shown again or written to Git config. For GitHub use your username with a personal access token as the password, or x-access-token.")
            }

            Section {
                if model.saved.isEmpty {
                    Text("No HTTPS credentials saved yet.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("gitCredentials.savedEmpty")
                } else {
                    ForEach(model.saved) { summary in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(summary.account)
                                    .font(.system(.subheadline, design: .monospaced))
                                Text(summary.username.isEmpty ? "Username not recorded" : "Username: \(summary.username)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                _ = model.remove(summary)
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove saved credentials for \(summary.account)")
                            .accessibilityIdentifier("gitCredentials.remove.\(summary.account)")
                        }
                    }
                }
            } header: {
                Text("Saved HTTPS Credentials")
            } footer: {
                Text("Only origins and usernames are listed here; saved tokens stay in the Keychain.")
            }

            Section {
                if remoteStore.keys.isEmpty {
                    Text("No SSH keys yet. Create or import one to use SSH remotes.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("SSH Key for Git", selection: $gitSSHKeyID) {
                        Text("Automatic (match host, else first key)").tag("")
                        ForEach(remoteStore.keys) { key in
                            Text("\(key.label) · \(key.displayFingerprint)")
                                .tag(key.id.uuidString)
                        }
                    }
                    .accessibilityLabel("SSH key used for git")
                    .accessibilityHint("Used when fetching, pulling or pushing over SSH")
                    .accessibilityIdentifier("gitCredentials.sshKeyPicker")
                    if let id = UUID(uuidString: gitSSHKeyID), let key = remoteStore.key(id: id) {
                        Text(key.publicKey)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
                Button("Manage SSH Keys…") { showSSHKeys = true }
                    .accessibilityIdentifier("gitCredentials.manageSSHKeys")
            } header: {
                Text("SSH Key for Git")
            } footer: {
                Text("Host-key checks stay fail-closed: an unknown host asks you to trust its SHA-256 fingerprint before connecting; a changed key is refused; cancelling or timing out the prompt refuses the connection.")
            }
        }
        .navigationTitle("Credentials & SSH Keys")
        .onAppear {
            remoteStore.ensureLoaded()
            normalizeKeySelection()
        }
        .onChange(of: gitSSHKeyID) { _, _ in
            NotificationCenter.default.post(name: .gitCredentialsChanged, object: nil)
        }
        .onChange(of: remoteStore.keys) { _, _ in
            normalizeKeySelection()
        }
        .sheet(isPresented: $showSSHKeys, onDismiss: {
            normalizeKeySelection()
            NotificationCenter.default.post(name: .gitCredentialsChanged, object: nil)
        }) {
            SSHKeysView()
                .environmentObject(remoteStore)
        }
    }

    private func normalizeKeySelection() {
        if !gitSSHKeyID.isEmpty && !selectedGitKeyExists {
            gitSSHKeyID = ""
        }
    }
}
