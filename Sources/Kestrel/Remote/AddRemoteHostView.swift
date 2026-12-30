import SwiftUI

/// Add/edit form for one remote host: name, TCP daemon endpoint,
/// display metadata, workspace roots, and the daemon token.
///
/// Validation mirrors the client requirements and is shown inline
/// (and listed again on save) rather than silently blocking.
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
    /// Daemon token text (the shared secret for a `--require-token`
    /// host). Held only for the form; persisted solely to the
    /// Keychain keyed by host id — never into `RemoteHost` JSON.
    @State private var tokenText: String
    @State private var attemptedSave = false
    @State private var saveError: String?

    init(existing: RemoteHost? = nil) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _host = State(initialValue: existing?.host ?? "")
        _portText = State(initialValue: String(existing?.port ?? RemoteHostValidation.defaultPort))
        _daemonPortText = State(initialValue: existing?.daemonPort.map(String.init) ?? "")
        _username = State(initialValue: existing?.username ?? "")
        _rootsText = State(
            initialValue: existing.map { RemoteHostValidation.rootsText($0.roots) } ?? "")
        _tokenText = State(initialValue: "")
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
            messages.append(
                "Daemon port must be between 1 and 65535, or blank for the default (\(RemoteDaemonClient.defaultPort))."
            )
        }
        let token = RemoteDaemonToken.normalized(tokenText)
        if !token.isEmpty && !RemoteDaemonToken.isAcceptable(token) {
            messages.append(
                "Daemon token is too short: use at least \(RemoteDaemonToken.minimumLength) characters (32 or more recommended), matching the host's KESTREL_REMOTE_TOKEN."
            )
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

                Section {
                    TextField("Name (optional)", text: $name)
                        .accessibilityIdentifier("remote.hostName")
                    TextField("Host", text: $host)
                        .textContentType(.URL)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Host name or IP address")
                        .accessibilityIdentifier("remote.host")
                    HStack {
                        Text("Daemon Port")
                        Spacer()
                        TextField("\(RemoteDaemonClient.defaultPort)", text: $daemonPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("kestrel-remote daemon port, blank for default")
                            .accessibilityIdentifier("remote.daemonPort")
                    }
                } header: {
                    Text("Daemon Endpoint (TCP)")
                } footer: {
                    Text(
                        "Kestrel dials this TCP endpoint to reach the host's kestrel-remote daemon. Bind the daemon to the host's tailnet address (or a loopback port forwarded from another machine you control) and run it with --require-token and the daemon token below."
                    )
                }

                Section {
                    HStack {
                        Text("Port")
                        Spacer()
                        TextField("22", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Port (display metadata)")
                            .accessibilityIdentifier("remote.port")
                    }
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Username (display metadata)")
                        .accessibilityIdentifier("remote.username")
                } header: {
                    Text("Host Metadata")
                } footer: {
                    Text(
                        "Display metadata only — Kestrel connects to the daemon at the host and daemon port above over TCP."
                    )
                }

                Section {
                    TextField("/Users/you/projects", text: $rootsText, axis: .vertical)
                        .lineLimit(2...5)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel(
                            "Workspace roots on the host, one per line or comma separated"
                        )
                        .accessibilityIdentifier("remote.roots")
                } header: {
                    Text("Workspace Roots")
                } footer: {
                    Text(
                        "Absolute folders on the remote host that Kestrel may open. One per line or separated by commas, for example /Users/willy/advent-of-code-2026."
                    )
                }

                Section {
                    SecureField("Daemon token (optional)", text: $tokenText)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel(
                            "Daemon token — shared secret for --require-token hosts"
                        )
                        .accessibilityIdentifier("remote.daemonToken")
                    Button("Generate Token…") {
                        if let generated = try? RemoteDaemonToken.generate() {
                            tokenText = generated
                        }
                    }
                    .accessibilityIdentifier("remote.generateTokenField")
                    if existing != nil {
                        Text(
                            "Leave a saved token in place to keep it; clear the field to remove it."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Daemon Token (shared secret)")
                } footer: {
                    Text(
                        "A shared secret Kestrel sends in the daemon handshake when the host daemon runs with --require-token: it does not encrypt the connection — over plaintext TCP it stops unauthenticated access but can be read and replayed by anyone on the path, so use it over the tailnet. Stored only in this iPad's Keychain. Set the same value on the host as KESTREL_REMOTE_TOKEN in the daemon's environment. Leave blank for daemons that do not require a token."
                    )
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
                if tokenText.isEmpty, let existing {
                    tokenText = store.daemonToken(for: existing) ?? ""
                }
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
            createdAt: existing?.createdAt ?? Date())
        do {
            try store.saveHost(host)
        } catch {
            saveError = error.localizedDescription
            return
        }
        // The token is saved only after the host exists (it is keyed
        // by host id in the Keychain); a failure here leaves the
        // form open so the entry can be corrected and re-saved.
        do {
            try store.setDaemonToken(tokenText, for: host)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
