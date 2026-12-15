import SwiftUI

/// Add/edit form for one remote host: name, host, port, username,
/// workspace roots, and the SSH identity used to connect.
///
/// Validation mirrors kestrel-core's client requirements and is shown
/// inline (and listed again on save) rather than silently blocking.
struct AddRemoteHostView: View {
    @EnvironmentObject private var store: RemoteHostStore
    @Environment(\.dismiss) private var dismiss

    private let existing: RemoteHost?

    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var daemonPortText: String
    @State private var username: String
    @State private var rootsText: String
    @State private var selectedKeyID: UUID?
    @State private var attemptedSave = false
    @State private var saveError: String?
    @State private var showingKeys = false

    init(existing: RemoteHost? = nil) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _host = State(initialValue: existing?.host ?? "")
        _portText = State(initialValue: String(existing?.port ?? RemoteHostValidation.defaultPort))
        _daemonPortText = State(initialValue: existing?.daemonPort.map(String.init) ?? "")
        _username = State(initialValue: existing?.username ?? "")
        _rootsText = State(initialValue: existing.map { RemoteHostValidation.rootsText($0.roots) } ?? "")
        _selectedKeyID = State(initialValue: existing?.keyID)
    }

    private var port: Int { Int(portText.trimmingCharacters(in: .whitespaces)) ?? -1 }
    private var roots: [String] { RemoteHostValidation.parseRoots(rootsText) }

    /// Parsed daemon port, or nil when blank (meaning the default).
    /// An out-of-range entry parses to nil here and is reported by
    /// `validationMessages` instead.
    private var daemonPort: Int? {
        let trimmed = daemonPortText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return Int(trimmed).flatMap { (1...65_535).contains($0) ? $0 : nil }
    }

    private var daemonPortIsValid: Bool {
        let trimmed = daemonPortText.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || daemonPort != nil
    }

    private var validationMessages: [String] {
        var messages = RemoteHostValidation.errors(
            host: host, port: port, username: username, roots: roots)
        if !daemonPortIsValid {
            messages.append("Daemon port must be between 1 and 65535, or blank for the default (\(RemoteDaemonClient.defaultPort)).")
        }
        if let selectedKeyID {
            if store.key(id: selectedKeyID) == nil {
                messages.append("The selected SSH key no longer exists. Choose another key.")
            }
        } else {
            messages.append("Choose an SSH key for this host.")
        }
        return messages
    }

    var body: some View {
        NavigationStack {
            Form {
                if !validationMessages.isEmpty && (attemptedSave || saveError != nil) {
                    Section {
                        ForEach(validationMessages, id: \.self) { message in
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.subheadline)
                        }
                        if let saveError {
                            Label(saveError, systemImage: "xmark.octagon.fill")
                                .foregroundStyle(.red)
                                .font(.subheadline)
                        }
                    } header: {
                        Text("Check These Fields")
                    }
                }

                Section("Host") {
                    TextField("Name (optional)", text: $name)
                        .accessibilityIdentifier("remote.hostName")
                    TextField("Host", text: $host)
                        .textContentType(.URL)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Host name or IP address")
                        .accessibilityIdentifier("remote.host")
                    HStack {
                        Text("Port")
                        Spacer()
                        TextField("22", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("SSH port")
                            .accessibilityIdentifier("remote.port")
                    }
                    HStack {
                        Text("Daemon Port")
                        Spacer()
                        TextField("\(RemoteDaemonClient.defaultPort)", text: $daemonPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("kestrel-remote daemon port, blank for default")
                            .accessibilityIdentifier("remote.daemonPort")
                    }
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("remote.username")
                }

                Section {
                    TextField("/Users/you/projects", text: $rootsText, axis: .vertical)
                        .lineLimit(2 ... 5)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Workspace roots on the host, one per line or comma separated")
                        .accessibilityIdentifier("remote.roots")
                } header: {
                    Text("Workspace Roots")
                } footer: {
                    Text("Absolute folders on the remote host that Kestrel may open. One per line or separated by commas, for example /Users/willy/advent-of-code-2026.")
                }

                Section {
                    if store.keys.isEmpty {
                        Label("No SSH keys yet. Add one first — its public key goes into the host's authorized_keys file.", systemImage: "key.slash")
                            .foregroundStyle(.secondary)
                            .font(.subheadline)
                        Button("Add an SSH Key…") { showingKeys = true }
                            .accessibilityIdentifier("remote.addKeyFromHostForm")
                    } else {
                        Picker("SSH Key", selection: $selectedKeyID) {
                            Text("Choose a key").tag(Optional<UUID>.none)
                            ForEach(store.keys) { key in
                                Text(key.label).tag(Optional(key.id))
                            }
                        }
                        .accessibilityIdentifier("remote.keyPicker")
                        if let key = store.key(id: selectedKeyID) {
                            Text(key.publicKey)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .textSelection(.enabled)
                                .accessibilityLabel("Public key to add to the host")
                        }
                    }
                } header: {
                    Text("SSH Key")
                }
            }
            .navigationTitle(existing == nil ? "Add Host" : "Edit Host")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Add" : "Save") { save() }
                        .accessibilityIdentifier("remote.saveHost")
                }
            }
            .onAppear {
                if selectedKeyID == nil, store.keys.count == 1 {
                    selectedKeyID = store.keys.first?.id
                }
            }
            .sheet(isPresented: $showingKeys, onDismiss: {
                if selectedKeyID == nil {
                    selectedKeyID = store.keys.first?.id
                }
            }) {
                SSHKeysView()
                    .environmentObject(store)
            }
        }
    }

    private func save() {
        attemptedSave = true
        guard validationMessages.isEmpty else { return }
        let host = RemoteHost(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            roots: roots,
            daemonPort: daemonPort,
            keyID: selectedKeyID,
            createdAt: existing?.createdAt ?? Date())
        do {
            try store.saveHost(host)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
