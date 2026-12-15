import SwiftUI
import UIKit

/// Settings screen for remote build hosts and their SSH keys.
///
/// Lists configured Mac/Linux hosts running `kestrel-remote`, runs the
/// connection test (a local validation placeholder until the kestrel-core
/// SSH client is linked), copies per-host public keys, and links to key
/// management. Empty and error states are first-class surfaces.
struct RemoteHostsView: View {
    @EnvironmentObject private var store: RemoteHostStore

    @State private var showingAddHost = false
    @State private var editingHost: RemoteHost?
    @State private var showingKeys = false
    @State private var pendingDeleteHost: RemoteHost?
    @State private var testResults: [UUID: ConnectionTestResult] = [:]
    @State private var testingIDs: Set<UUID> = []
    @State private var copiedKeyID: UUID?
    @State private var copiedTokenHostID: UUID?
    @State private var pendingForgetHost: RemoteHost?
    /// First-use SSH trust prompts from the Test button present here.
    @StateObject private var hostKeyPrompts = RemoteHostKeyPromptCoordinator()

    /// The live tester, wired to each host's Keychain daemon token
    /// and SSH context (rebuilt per use so a just-entered token or a
    /// just-trusted pin is picked up). Keyed hosts test over SSH —
    /// including the trust prompt — keyless hosts over TCP.
    private var tester: LiveRemoteConnectionTester {
        let context = RemoteFrameChannelContext(
            knownHosts: store.knownHostsStore,
            promptCoordinator: hostKeyPrompts,
            pemProvider: { store.sshPrivateKeyPEM(for: $0) })
        return LiveRemoteConnectionTester(
            authTokenProvider: { store.daemonToken(for: $0) },
            channelFactory: {
                RemoteFrameChannelFactory.makeChannel(host: $0, context: context)
            })
    }

    var body: some View {
        NavigationStack {
            List {
                if let loadError = store.loadError {
                    Section {
                        Label(loadError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    } header: {
                        Text("Settings Problem")
                    }
                }

                Section {
                    if store.hosts.isEmpty {
                        VStack(spacing: 12) {
                            ContentUnavailableView(
                                "No Remote Hosts",
                                systemImage: "server.rack",
                                description: Text("Add a Mac or Linux host running kestrel-remote to build, run, and test code on it from this iPad."))
                            Button("Add Host") { showingAddHost = true }
                                .accessibilityIdentifier("remote.addHost.emptyState")
                        }
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(store.hosts) { host in
                            hostRow(host)
                        }
                        .onDelete { offsets in
                            if let first = offsets.first {
                                pendingDeleteHost = store.hosts[first]
                            }
                        }
                    }
                } header: {
                    Text("Hosts")
                } footer: {
                    Text("Hosts run builds, tests, and language servers for Kestrel. Test connects over SSH for hosts with a key (you may be asked to trust the host key on first connection; a changed key is refused until you Forget it below) and over plaintext TCP for hosts without one. If the host daemon runs with --require-token, Test sends this host's daemon token and reports an authentication failure distinctly when the daemon refuses it.")
                }

                Section {
                    if store.keys.isEmpty {
                        Text("No SSH keys yet. Create one on this iPad or import an existing Ed25519 key — add its public key to the host's `~/.ssh/authorized_keys`.")
                            .foregroundStyle(.secondary)
                        Button("Add an SSH Key…") { showingKeys = true }
                    } else {
                        ForEach(store.keys) { key in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(key.label).font(.headline)
                                Text(key.displayFingerprint)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        Button("Manage SSH Keys…") { showingKeys = true }
                            .accessibilityIdentifier("remote.manageKeys")
                    }
                } header: {
                    Text("SSH Keys")
                } footer: {
                    Text("Private keys live only in this iPad's Keychain and are never synced to iCloud.")
                }
            }
            .navigationTitle("Remote Hosts")
            .onAppear { store.ensureLoaded() }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingAddHost = true
                    } label: {
                        Label("Add Host", systemImage: "plus")
                    }
                    .accessibilityLabel("Add remote host")
                    .accessibilityIdentifier("remote.addHost")
                }
            }
            .sheet(isPresented: $showingAddHost) {
                AddRemoteHostView()
                    .environmentObject(store)
            }
            .sheet(item: $editingHost) { host in
                AddRemoteHostView(existing: host)
                    .environmentObject(store)
            }
            .sheet(isPresented: $showingKeys) {
                SSHKeysView()
                    .environmentObject(store)
            }
            .confirmationDialog(
                "Delete this host?",
                isPresented: Binding(
                    get: { pendingDeleteHost != nil },
                    set: { if !$0 { pendingDeleteHost = nil } }),
                presenting: pendingDeleteHost
            ) { host in
                Button("Delete \(host.displayName)", role: .destructive) {
                    store.deleteHost(id: host.id)
                    testResults.removeValue(forKey: host.id)
                }
                Button("Cancel", role: .cancel) {}
            } message: { host in
                Text("This removes \(host.sshTarget) from Kestrel on this iPad. Its SSH key is not deleted; its daemon token is removed from the Keychain.")
            }
            .confirmationDialog(
                "Forget this host's pinned key?",
                isPresented: Binding(
                    get: { pendingForgetHost != nil },
                    set: { if !$0 { pendingForgetHost = nil } }),
                presenting: pendingForgetHost
            ) { host in
                Button("Forget Host Key", role: .destructive) {
                    store.knownHostsStore.forget(host: host.host, port: host.port)
                    if case .hostKeyChanged = testResults[host.id] {
                        testResults.removeValue(forKey: host.id)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { host in
                if let pin = store.knownHostsStore.pin(host: host.host, port: host.port) {
                    Text("This removes the pinned host key (SHA256:\(pin.fingerprint)) for \(host.sshTarget). The next SSH connection will ask you to trust the host's key again. Do this only if the host was reinstalled or its key rotated — or if its key changed unexpectedly, check with the host's owner first. Your SSH identity key is not affected.")
                }
            }
        }
        .remoteHostKeyPromptSheet(coordinator: hostKeyPrompts)
    }

    @ViewBuilder
    private func hostRow(_ host: RemoteHost) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.displayName).font(.headline)
                    Text(host.sshTarget)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if !host.roots.isEmpty {
                        Text(host.roots.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let key = store.key(id: host.keyID) {
                        Text(key.displayFingerprint)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    if store.hasDaemonToken(for: host) {
                        Text("Daemon token set")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    if RemoteFrameChannelFactory.usesSSH(host) {
                        Text("Connects over SSH")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("Plaintext TCP (no SSH key configured)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let pin = store.knownHostsStore.pin(host: host.host, port: host.port) {
                        Text("Host key SHA256:\(pin.fingerprint)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
            }

            HStack(spacing: 16) {
                if testingIDs.contains(host.id) {
                    ProgressView()
                    Text("Testing…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        Task { await runTest(host) }
                    } label: {
                        Label("Test", systemImage: "network")
                    }
                    .accessibilityIdentifier("remote.test.\(host.id.uuidString)")
                }

                if let key = store.key(id: host.keyID) {
                    Button {
                        copyPublicKey(key)
                    } label: {
                        Label(
                            copiedKeyID == key.id ? "Copied" : "Copy Key",
                            systemImage: copiedKeyID == key.id ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copiedKeyID == key.id ? "Public key copied" : "Copy public key")
                    .accessibilityIdentifier("remote.copyKey.\(host.id.uuidString)")
                }

                // Daemon token: a shared secret for --require-token
                // daemons, not an SSH credential. Copying puts it on
                // the pasteboard to paste into the host daemon's
                // KESTREL_REMOTE_TOKEN environment.
                if store.hasDaemonToken(for: host) {
                    Button {
                        copyDaemonToken(host)
                    } label: {
                        Label(
                            copiedTokenHostID == host.id ? "Copied" : "Copy Token",
                            systemImage: copiedTokenHostID == host.id ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copiedTokenHostID == host.id ? "Daemon token copied" : "Copy daemon token")
                    .accessibilityIdentifier("remote.copyToken.\(host.id.uuidString)")

                    Button {
                        regenerateDaemonToken(host)
                    } label: {
                        Label("Regenerate Token", systemImage: "arrow.clockwise")
                    }
                    .accessibilityLabel("Regenerate daemon token")
                    .accessibilityIdentifier("remote.regenerateToken.\(host.id.uuidString)")
                } else {
                    Button {
                        regenerateDaemonToken(host)
                    } label: {
                        Label(
                            copiedTokenHostID == host.id ? "Copied" : "Generate Token",
                            systemImage: copiedTokenHostID == host.id ? "checkmark" : "key")
                    }
                    .accessibilityLabel(copiedTokenHostID == host.id ? "Daemon token generated and copied" : "Generate daemon token")
                    .accessibilityIdentifier("remote.generateToken.\(host.id.uuidString)")
                }

                Button {
                    editingHost = host
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .accessibilityIdentifier("remote.edit.\(host.id.uuidString)")

                if store.knownHostsStore.pin(host: host.host, port: host.port) != nil {
                    Button(role: .destructive) {
                        pendingForgetHost = host
                    } label: {
                        Label("Forget Host Key", systemImage: "key.slash")
                    }
                    .accessibilityLabel("Forget pinned host key for \(host.displayName)")
                    .accessibilityIdentifier("remote.forgetHostKey.\(host.id.uuidString)")
                }
            }
            .font(.subheadline)
            .buttonStyle(.borderless)

            if let result = testResults[host.id] {
                VStack(alignment: .leading, spacing: 2) {
                    Label(
                        result.headline,
                        systemImage: result.isValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(result.isValid ? .green : .red)
                    if let detail = result.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func runTest(_ host: RemoteHost) async {
        testingIDs.insert(host.id)
        defer { testingIDs.remove(host.id) }
        let key = store.key(id: host.keyID)
        testResults[host.id] = await tester.test(host: host, key: key)
    }

    private func copyPublicKey(_ key: SSHKeyMetadata) {
        UIPasteboard.general.string = key.publicKey
        copiedKeyID = key.id
    }

    private func copyDaemonToken(_ host: RemoteHost) {
        guard let token = store.daemonToken(for: host) else { return }
        UIPasteboard.general.string = token
        copiedTokenHostID = host.id
    }

    /// Generates and stores a fresh token for the host, then copies
    /// it (the host setup needs it in `KESTREL_REMOTE_TOKEN`). The
    /// transient copied label mirrors Copy Key.
    private func regenerateDaemonToken(_ host: RemoteHost) {
        guard let token = try? store.generateDaemonToken(for: host) else { return }
        UIPasteboard.general.string = token
        copiedTokenHostID = host.id
    }
}

#Preview {
    RemoteHostsView()
        .environmentObject(
            RemoteHostStore(
                defaults: UserDefaults(suiteName: "kestrel.preview") ?? .standard,
                keyStore: KeychainSSHKeyStore(service: "com.willcraig.kestrel.preview"),
                tokenStore: KeychainRemoteTokenStore(service: "com.willcraig.kestrel.preview")))
}
