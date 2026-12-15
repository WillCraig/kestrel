import SwiftUI

/// "Open Remote Folder" sheet: pick a host configured in Remote Hosts,
/// choose a folder inside one of its workspace roots, and connect.
///
/// The connection itself is real: SSH (with a first-use host-key
/// trust prompt owned by this sheet) for hosts with a key, plaintext
/// TCP to the host's `kestrel-remote` endpoint for hosts configured
/// without one (issue #24, wave 2B). The sheet only collects the
/// host, path, and optional daemon port, then hands off to
/// ``RemoteWorkspaceSession``.
struct RemoteWorkspacePickerView: View {
    @ObservedObject var session: RemoteWorkspaceSession
    @ObservedObject var hostStore: RemoteHostStore
    /// Called after a folder opened successfully (usually dismisses).
    var onOpened: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedHostID: UUID?
    @State private var pathText = ""
    @State private var daemonPortText = ""
    @State private var isConnecting = false
    @State private var didSeedDefaults = false
    /// Trust prompts for SSH connects started from this sheet must
    /// present here, above the picker.
    @StateObject private var hostKeyPrompts = RemoteHostKeyPromptCoordinator()

    private var selectedHost: RemoteHost? {
        if let selectedHostID, let host = hostStore.hosts.first(where: { $0.id == selectedHostID }) {
            return host
        }
        return hostStore.hosts.first
    }

    private var daemonPortOverride: Int? {
        let trimmed = daemonPortText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return Int(trimmed).flatMap { (1...65_535).contains($0) ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            Form {
                if hostStore.hosts.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "No Remote Hosts",
                            systemImage: "server.rack",
                            description: Text("Add a Mac or Linux host in Remote Hosts (sidebar → Development) first, then open one of its folders here."))
                    }
                } else {
                    hostSection
                    folderSection
                    if let errorMessage = session.errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.subheadline)
                        } header: {
                            Text("Connection Problem")
                        }
                    }
                }
            }
            .navigationTitle("Open Remote Folder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await openSelected() }
                    } label: {
                        if isConnecting {
                            ProgressView()
                        } else {
                            Text("Open")
                        }
                    }
                    .disabled(selectedHost == nil || cleanedPath.isEmpty || isConnecting)
                    .accessibilityIdentifier("remote.openFolder.confirm")
                }
            }
            .onAppear(perform: seedDefaults)
        }
        .remoteHostKeyPromptSheet(coordinator: hostKeyPrompts)
    }

    private var cleanedPath: String {
        pathText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder
    private var hostSection: some View {
        Section {
            Picker("Host", selection: Binding(
                get: { selectedHost?.id },
                set: { newID in
                    selectedHostID = newID
                    if let host = selectedHost {
                        pathText = host.roots.first ?? pathText
                        daemonPortText = ""
                    }
                })) {
                ForEach(hostStore.hosts) { host in
                    Text(host.displayName).tag(Optional(host.id))
                }
            }
            .accessibilityIdentifier("remote.openFolder.host")

            if let host = selectedHost {
                if RemoteFrameChannelFactory.usesSSH(host) {
                    LabeledContent("Connection", value: "SSH · \(host.sshTarget)")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    LabeledContent("Daemon", value: "\(host.host):\(daemonPortOverride ?? host.effectiveDaemonPort)")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if selectedHost.map(RemoteFrameChannelFactory.usesSSH) != true {
                HStack {
                    Text("Daemon Port")
                    Spacer()
                    TextField("\(RemoteDaemonClient.defaultPort)", text: $daemonPortText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("Daemon port (blank for the host's saved port)")
                        .accessibilityIdentifier("remote.openFolder.daemonPort")
                }
            }
        } header: {
            Text("Host")
        } footer: {
            if selectedHost.map(RemoteFrameChannelFactory.usesSSH) == true {
                Text("This host connects over SSH (encrypted, key-authenticated); you may be asked to trust its host key on first connection. The TCP daemon port does not apply to SSH connections.")
            } else {
                Text("This host has no SSH key configured, so it connects over plaintext TCP to its daemon endpoint: anyone who can reach the endpoint and knows the daemon token can run commands on the host. Prefer adding an SSH key in Remote Hosts, or the loopback + SSH-forward setup — the token comes from the host's settings there.")
            }
        }
    }

    @ViewBuilder
    private var folderSection: some View {
        Section {
            if let host = selectedHost, !host.roots.isEmpty {
                ForEach(host.roots, id: \.self) { root in
                    Button {
                        pathText = root
                    } label: {
                        Label(root, systemImage: "folder")
                    }
                    .accessibilityLabel("Folder \(root)")
                }
            }
            TextField("/Users/you/advent-of-code-2026", text: $pathText)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                .accessibilityLabel("Remote folder path")
                .accessibilityIdentifier("remote.openFolder.path")
        } header: {
            Text("Folder on the Host")
        } footer: {
            Text("Must sit inside one of the host's workspace roots. Files open, edit, and save on the host; the sidebar refreshes live as files change there.")
        }
    }

    private func seedDefaults() {
        // The window store defers its JSON load until needed
        // (issue #9); reading `hosts` alone would stay empty.
        hostStore.ensureLoaded()
        guard !didSeedDefaults else { return }
        didSeedDefaults = true
        if let host = selectedHost {
            selectedHostID = host.id
            pathText = host.roots.first ?? ""
            daemonPortText = ""
        }
    }

    private func openSelected() async {
        guard let host = selectedHost else { return }
        isConnecting = true
        defer { isConnecting = false }
        await session.connect(
            host: host,
            daemonPort: daemonPortOverride,
            authToken: hostStore.daemonToken(for: host),
            channelContext: RemoteFrameChannelContext(
                knownHosts: hostStore.knownHostsStore,
                promptCoordinator: hostKeyPrompts,
                pemProvider: { hostStore.sshPrivateKeyPEM(for: $0) }))
        guard session.isConnected else { return }
        await session.openFolder(at: cleanedPath)
        guard session.openWorkspace != nil else { return }
        onOpened()
    }
}
