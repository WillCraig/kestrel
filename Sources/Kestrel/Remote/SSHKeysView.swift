import SwiftUI
import UIKit

/// Management for SSH identities: generate Ed25519 keys on device, import
/// existing unencrypted OpenSSH Ed25519 keys, copy `authorized_keys` lines.
///
/// Private keys are written only to the Keychain by `RemoteHostStore`;
/// this view only ever displays public metadata.
struct SSHKeysView: View {
    @EnvironmentObject private var store: RemoteHostStore
    @Environment(\.dismiss) private var dismiss

    @State private var showingImport = false
    @State private var pendingDeleteKey: SSHKeyMetadata?
    @State private var notice: String?
    @State private var alertMessage: String?
    @State private var copiedKeyID: UUID?

    var body: some View {
        NavigationStack {
            List {
                if let notice {
                    Section {
                        Label(notice, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }

                Section {
                    if store.keys.isEmpty {
                        VStack(spacing: 12) {
                            ContentUnavailableView(
                                "No SSH Keys",
                                systemImage: "key",
                                description: Text("Generate a key on this iPad or import one. Private keys are stored only in the Keychain on this device — never synced to iCloud."))
                            HStack(spacing: 16) {
                                Button("Generate Key") { generateKey() }
                                    .accessibilityIdentifier("remote.keys.emptyGenerate")
                                Button("Import Key…") { showingImport = true }
                                    .accessibilityIdentifier("remote.keys.emptyImport")
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(store.keys) { key in
                            keyRow(key)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        pendingDeleteKey = key
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .accessibilityIdentifier("remote.deleteKey.\(key.id.uuidString)")
                                }
                        }
                    }
                } header: {
                    Text("Keys on This iPad")
                }

                if !store.keys.isEmpty {
                    Section {
                        Button {
                            generateKey()
                        } label: {
                            Label("Generate Ed25519 Key", systemImage: "key.fill")
                        }
                        .accessibilityIdentifier("remote.generateKey")
                        Button {
                            showingImport = true
                        } label: {
                            Label("Import Private Key…", systemImage: "square.and.arrow.down")
                        }
                        .accessibilityIdentifier("remote.importKey")
                    } footer: {
                        Text("To use a key on a host, copy its public key into ~/.ssh/authorized_keys on that Mac or Linux machine.")
                    }
                }
            }
            .navigationTitle("SSH Keys")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showingImport) {
                ImportSSHKeyView()
                    .environmentObject(store)
            }
            .alert(
                "SSH Keys",
                isPresented: Binding(
                    get: { alertMessage != nil },
                    set: { if !$0 { alertMessage = nil } })) {
                Button("OK") { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
            .confirmationDialog(
                "Delete this key?",
                isPresented: Binding(
                    get: { pendingDeleteKey != nil },
                    set: { if !$0 { pendingDeleteKey = nil } }),
                presenting: pendingDeleteKey
            ) { key in
                Button("Delete \(key.label)", role: .destructive) {
                    deleteKey(key)
                }
                Button("Cancel", role: .cancel) {}
            } message: { key in
                Text("The private key for \(key.label) will be removed from this iPad's Keychain and cannot be recovered. Hosts using it will need a new key.")
            }
        }
    }

    @ViewBuilder
    private func keyRow(_ key: SSHKeyMetadata) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(key.label).font(.headline)
            Text(key.displayFingerprint)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(key.publicKey)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
            Button {
                UIPasteboard.general.string = key.publicKey
                copiedKeyID = key.id
            } label: {
                Label(
                    copiedKeyID == key.id ? "Copied" : "Copy Public Key",
                    systemImage: copiedKeyID == key.id ? "checkmark" : "doc.on.doc")
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
            .accessibilityLabel(copiedKeyID == key.id ? "Public key copied" : "Copy public key for \(key.label)")
            .accessibilityIdentifier("remote.copyKey.\(key.id.uuidString)")
        }
        .accessibilityElement(children: .contain)
    }

    private func generateKey() {
        do {
            let key = try store.generateKey()
            UIPasteboard.general.string = key.publicKey
            copiedKeyID = key.id
            notice = "Created “\(key.label)”. Its public key was copied — paste it into ~/.ssh/authorized_keys on your Mac or Linux host."
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func deleteKey(_ key: SSHKeyMetadata) {
        do {
            try store.deleteKey(id: key.id)
            if copiedKeyID == key.id { copiedKeyID = nil }
        } catch {
            alertMessage = error.localizedDescription
        }
    }
}

/// Sheet for importing an unencrypted OpenSSH Ed25519 private key.
///
/// Parse and format problems are shown inline (including the encrypted-key
/// case) instead of failing silently.
struct ImportSSHKeyView: View {
    @EnvironmentObject private var store: RemoteHostStore
    @Environment(\.dismiss) private var dismiss

    @State private var label = ""
    @State private var pem = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.subheadline)
                    } header: {
                        Text("Could Not Import")
                    }
                }

                Section("Label (Optional)") {
                    TextField("e.g. MacBook private key", text: $label)
                        .accessibilityIdentifier("remote.importLabel")
                }

                Section {
                    TextEditor(text: $pem)
                        .frame(minHeight: 170)
                        .font(.system(.caption, design: .monospaced))
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Private key in OpenSSH format")
                        .accessibilityIdentifier("remote.importPEM")
                } header: {
                    Text("Private Key")
                } footer: {
                    Text("Paste an unencrypted Ed25519 private key (the ~/.ssh/id_ed25519 file). It is stored only in this iPad's Keychain. Encrypted keys are not supported yet — generate a new key on this iPad instead.")
                }
            }
            .navigationTitle("Import Private Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { importKey() }
                        .disabled(pem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("remote.importConfirm")
                }
            }
        }
    }

    private func importKey() {
        do {
            _ = try store.importKey(label: label, privateKeyPEM: pem)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
