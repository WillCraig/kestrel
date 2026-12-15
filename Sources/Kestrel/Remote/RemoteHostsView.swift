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

    private let tester: RemoteConnectionTesting = PlaceholderRemoteConnectionTester()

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
                    Text("Hosts run builds, tests, and language servers for Kestrel. The live connection test arrives with the kestrel-core SSH client.")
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
                Text("This removes \(host.sshTarget) from Kestrel on this iPad. Its SSH key is not deleted.")
            }
        }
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

                Button {
                    editingHost = host
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .accessibilityIdentifier("remote.edit.\(host.id.uuidString)")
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
}

#Preview {
    RemoteHostsView()
        .environmentObject(
            RemoteHostStore(
                defaults: UserDefaults(suiteName: "kestrel.preview") ?? .standard,
                keyStore: KeychainSSHKeyStore(service: "com.willcraig.kestrel.preview")))
}
