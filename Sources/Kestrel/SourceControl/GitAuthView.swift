import SwiftUI

/// Git remote authentication settings (issue #118): save/remove
/// HTTPS credentials in the Keychain, pick which Remote Hosts SSH
/// identity git SSH remotes use, and review/forget pinned SSH host
/// keys. Secrets are write-only here — the stored password/key is
/// never displayed.
struct GitAuthView: View {
    @ObservedObject var model: SourceControlModel

    @State private var url = ""
    @State private var username = ""
    @State private var password = ""
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    @State private var identities: [SSHKeyMetadata] = []
    @State private var selectedKeyTag = ""

    @State private var pins: [PinnedKey] = []

    private struct PinnedKey: Identifiable {
        var endpoint: String
        var host: String
        var port: Int
        var fingerprint: String
        var id: String { endpoint }
    }

    var body: some View {
        List {
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("gitAuth.status")
                }
            }
            if let errorMessage {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                        Spacer()
                        Button("Dismiss") { self.errorMessage = nil }
                            .accessibilityLabel("Dismiss error")
                    }
                } header: {
                    Text("Error")
                }
                .accessibilityIdentifier("gitAuth.error")
            }

            httpsSection
            sshKeySection
            knownHostsSection
        }
        .navigationTitle("Git Authentication")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("gitAuth.view")
        .onAppear { reload() }
    }

    // MARK: - HTTPS credentials

    private var httpsSection: some View {
        Section {
            TextField("Remote URL (https://…)", text: $url)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .accessibilityLabel("HTTPS remote URL")
                .accessibilityIdentifier("gitAuth.url")
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("HTTPS username")
                .accessibilityIdentifier("gitAuth.username")
            SecureField("Password or access token", text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("HTTPS password or access token")
                .accessibilityIdentifier("gitAuth.password")
            Button {
                saveCredential()
            } label: {
                Label("Save to Keychain", systemImage: "key.fill")
            }
            .disabled(
                GitRemoteURL.normalizedKey(url).isEmpty
                    || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || password.isEmpty)
            .accessibilityLabel("Save HTTPS credential to Keychain")
            .accessibilityIdentifier("gitAuth.save")
            Button(role: .destructive) {
                removeCredential()
            } label: {
                Label("Remove Saved Credential", systemImage: "trash")
            }
            .disabled(GitRemoteURL.normalizedKey(url).isEmpty)
            .accessibilityLabel("Remove saved HTTPS credential for this URL")
            .accessibilityIdentifier("gitAuth.remove")
        } header: {
            Text("HTTPS Credentials")
        } footer: {
            Text("Stored only in this iPad's Keychain (never synced to iCloud, never logged). Used when a fetch, pull, or push asks for HTTPS authentication. Use a personal access token as the password when the host requires one.")
        }
    }

    private func saveCredential() {
        statusMessage = nil
        errorMessage = nil
        let key = GitRemoteURL.normalizedKey(url)
        do {
            try model.authContext.credentials.saveCredential(
                url: url,
                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password)
            password = ""
            statusMessage = "Saved the HTTPS credential for \(key) in the Keychain."
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func removeCredential() {
        statusMessage = nil
        errorMessage = nil
        let key = GitRemoteURL.normalizedKey(url)
        do {
            try model.authContext.credentials.deleteCredential(url: url)
            statusMessage = "Removed the HTTPS credential for \(key)."
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - SSH identity selection

    private var sshKeySection: some View {
        Section {
            if identities.isEmpty {
                Text("No SSH keys yet. Create or import one in Remote Hosts → SSH Keys, then pick it here.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("gitAuth.noSSHKeys")
            } else {
                Picker("SSH key for git remotes", selection: $selectedKeyTag) {
                    Text("None").tag("")
                    ForEach(identities) { key in
                        Text(key.label).tag(key.id.uuidString)
                    }
                }
                .accessibilityLabel("SSH key for git remotes")
                .accessibilityIdentifier("gitAuth.sshKeyPicker")
                .onChange(of: selectedKeyTag) { _, newValue in
                    let id = UUID(uuidString: newValue)
                    model.authContext.sshBindings?.setDefaultKey(id)
                    reloadPins()
                }
            }
        } header: {
            Text("SSH Key for Git")
        } footer: {
            Text("The selected key's private half stays in the Keychain; only its identity is referenced here. It is offered to SSH remotes as user@host when core asks for a key.")
        }
    }

    // MARK: - Known hosts

    private var knownHostsSection: some View {
        Section {
            if pins.isEmpty {
                Text("No SSH host keys pinned yet. The first time you fetch or push over SSH, Kestrel shows the host's SHA-256 fingerprint and asks you to trust it.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("gitAuth.noPinnedHosts")
            } else {
                ForEach(pins) { pin in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(pin.endpoint)
                                .font(.body.weight(.semibold))
                            Spacer()
                            Button(role: .destructive) {
                                model.authContext.knownHosts?.forget(host: pin.host, port: pin.port)
                                reloadPins()
                                statusMessage = "Forgot the pinned host key for \(pin.endpoint). The next connection asks again."
                            } label: {
                                Text("Forget")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel("Forget pinned host key for \(pin.endpoint)")
                            .accessibilityIdentifier("gitAuth.forget.\(pin.endpoint)")
                        }
                        Text("SHA256:\(RemoteKnownHostsStore.normalizedFingerprint(pin.fingerprint))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        } header: {
            Text("Pinned SSH Host Keys")
        } footer: {
            Text("A changed host key is always refused and never auto-trusted. If a host was reinstalled or rotated its key, verify the new fingerprint out of band, then Forget the old pin here and reconnect.")
        }
    }

    private func reload() {
        identities = GitSSHKeyBindingStore.availableIdentities(defaults: .standard)
        let current = model.authContext.sshBindings?.defaultKeyID
        if let current, identities.contains(where: { $0.id == current }) {
            selectedKeyTag = current.uuidString
        } else {
            selectedKeyTag = ""
        }
        reloadPins()
    }

    private func reloadPins() {
        let all = model.authContext.knownHosts?.allPins ?? [:]
        pins = all.compactMap { endpoint, pin -> PinnedKey? in
            guard let separator = endpoint.lastIndex(of: ":"),
                  let port = Int(endpoint[endpoint.index(after: separator)...]) else {
                return nil
            }
            let host = String(endpoint[..<separator])
            return PinnedKey(endpoint: endpoint, host: host, port: port, fingerprint: pin.fingerprint)
        }
        .sorted { $0.endpoint < $1.endpoint }
    }
}

/// Trust sheet for an unknown git SSH host key (first use only).
/// Changed keys never reach this sheet — core refuses them before
/// any prompt (fail-closed).
struct GitHostKeyTrustPromptView: View {
    var prompt: GitHostKeyPromptCoordinator.Prompt
    var onTrust: () -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Host", value: prompt.target)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA-256 fingerprint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(prompt.displayFingerprint)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityIdentifier("gitAuth.hostKey.fingerprint")
                    }
                } footer: {
                    Text("Kestrel has not connected to \(prompt.target) over SSH before. Compare this fingerprint with the host's own `ssh-keygen -lf` output, then trust it to pin the key on this iPad. If the host key later changes, Kestrel refuses the connection.")
                }
            }
            .navigationTitle("Trust this host?")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        onCancel()
                    }
                    .accessibilityIdentifier("gitAuth.hostKey.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Trust") {
                        onTrust()
                    }
                    .accessibilityIdentifier("gitAuth.hostKey.trust")
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// Observes the coordinator so a queued prompt actually presents:
/// `pending` is published from the transport's main-actor task, not
/// by the presenting window, so a plain reference would only update
/// the sheet when some unrelated view state happened to re-render.
private struct GitHostKeyPromptSheetModifier: ViewModifier {
    @ObservedObject var coordinator: GitHostKeyPromptCoordinator

    func body(content: Content) -> some View {
        content
            .onAppear { coordinator.setAttached(true) }
            .onDisappear { coordinator.setAttached(false) }
            .sheet(
                isPresented: Binding(
                    get: { coordinator.pending != nil },
                    set: { isPresented in
                        if !isPresented {
                            coordinator.cancelCurrent()
                        }
                    })
            ) {
                if let prompt = coordinator.pending {
                    GitHostKeyTrustPromptView(
                        prompt: prompt,
                        onTrust: { coordinator.trustCurrent() },
                        onCancel: { coordinator.cancelCurrent() })
                }
            }
    }
}

extension View {
    /// Attaches the git SSH host-key trust sheet to a presenting
    /// surface. While the surface is off screen the coordinator is
    /// detached and every unknown host is rejected immediately.
    func gitHostKeyPromptSheet(
        coordinator: GitHostKeyPromptCoordinator
    ) -> some View {
        modifier(GitHostKeyPromptSheetModifier(coordinator: coordinator))
    }
}
