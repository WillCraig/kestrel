import SwiftUI

/// Presents unknown-host-key trust prompts (wave 2B, design §2.5)
/// one at a time for one presenting surface (window / picker /
/// Remote Hosts each own one coordinator, with its sheet attached
/// to that surface's view hierarchy).
///
/// The carrier handshake pauses while a prompt is pending (the core
/// bounds the wait at 120 s and fails closed on expiry — this type
/// deliberately keeps no second timer: the core is the authority,
/// and on expiry it closes the connection, which cancels the
/// prompt here via `cancelPrompts(for:)`).
///
/// Simultaneous connects queue: the head prompt shows; further
/// prompts wait. Answering the head with Trust also answers any
/// queued prompt for the same host:port presenting the same
/// fingerprint (a workspace connect and a task run racing to one
/// host produce one decision, not two sheets).
@MainActor
final class RemoteHostKeyPromptCoordinator: ObservableObject {
    /// One pending trust question (the sheet's model).
    struct Prompt: Identifiable {
        let id = UUID()
        var host: String
        var port: Int
        var fingerprint: String
        var keyType: String
        var channelID: UUID

        /// `ssh-keygen -lf` display form.
        var displayFingerprint: String {
            "SHA256:\(RemoteKnownHostsStore.normalizedFingerprint(fingerprint))"
        }

        var target: String {
            port == 22 ? host : "\(host):\(port)"
        }
    }

    /// The prompt currently on screen, if any.
    @Published private(set) var pending: Prompt?

    private var queue: [Prompt] = []
    private var decideHandlers: [UUID: (Bool) -> Void] = [:]

    /// Shows (or queues) a trust prompt. `decide` runs exactly
    /// once: `true` on Trust (the shim then records the pin),
    /// `false` on Cancel, sheet dismissal, prompt timeout via
    /// channel cancellation, or channel teardown.
    func present(
        host: String,
        port: Int,
        fingerprint: String,
        keyType: String,
        channelID: UUID,
        decide: @escaping (Bool) -> Void
    ) {
        let prompt = Prompt(
            host: host,
            port: port,
            fingerprint: fingerprint,
            keyType: keyType,
            channelID: channelID)
        queue.append(prompt)
        decideHandlers[prompt.id] = decide
        refreshPending()
    }

    /// Trust button: accepts the head prompt (and same-host/same-key
    /// followers) and advances the queue.
    func trustCurrent() {
        answerCurrent(trusted: true)
    }

    /// Cancel button / sheet dismissal: rejects the head prompt.
    func cancelCurrent() {
        answerCurrent(trusted: false)
    }

    /// Rejects and drops every prompt belonging to a channel (its
    /// connection closed or timed out underneath the sheet).
    func cancelPrompts(for channelID: UUID) {
        var removed: [Prompt] = []
        queue = queue.filter { prompt in
            if prompt.channelID == channelID {
                removed.append(prompt)
                return false
            }
            return true
        }
        for prompt in removed {
            decideHandlers.removeValue(forKey: prompt.id)?(false)
        }
        refreshPending()
    }

    private func answerCurrent(trusted: Bool) {
        guard let head = queue.first else { return }
        var answered: [Prompt] = []
        queue = queue.filter { prompt in
            let sameQuestion = prompt.host == head.host
                && prompt.port == head.port
                && RemoteKnownHostsStore.normalizedFingerprint(prompt.fingerprint)
                    == RemoteKnownHostsStore.normalizedFingerprint(head.fingerprint)
            if sameQuestion || prompt.id == head.id {
                answered.append(prompt)
                return false
            }
            return true
        }
        for prompt in answered {
            decideHandlers.removeValue(forKey: prompt.id)?(trusted)
        }
        refreshPending()
    }

    private func refreshPending() {
        pending = queue.first
    }
}

/// The trust sheet: host, port, key type, and the SHA256
/// fingerprint in `ssh-keygen -lf` form for out-of-band comparison,
/// with Trust / Cancel. There is deliberately no "trust anyway"
/// affordance anywhere for a *changed* key — that path never
/// reaches a prompt (design §2.5.5).
struct HostKeyTrustPromptView: View {
    var prompt: RemoteHostKeyPromptCoordinator.Prompt
    var onTrust: () -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Host", value: prompt.target)
                    LabeledContent("Key type", value: prompt.keyType)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA256 fingerprint")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(prompt.displayFingerprint)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityLabel("SHA256 fingerprint \(prompt.displayFingerprint)")
                    }
                } header: {
                    Text("New SSH Host")
                } footer: {
                    Text("Kestrel has not connected to \(prompt.target) before. Compare the fingerprint with the host's own `ssh-keygen -lf` output, then trust it to pin this key on this iPad and connect.")
                }
            }
            .navigationTitle("Trust this host?")
            .interactiveDismissDisabled()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) {
                        onCancel()
                    }
                    .accessibilityIdentifier("remote.hostKey.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Trust") {
                        onTrust()
                    }
                    .accessibilityIdentifier("remote.hostKey.trust")
                }
            }
        }
        .presentationDetents([.medium])
    }
}

extension View {
    /// Attaches the trust sheet for a coordinator. Dismissing the
    /// sheet by any path (buttons set `pending` to nil through the
    /// coordinator; swipe is blocked, but a nil write still routes
    /// to `cancelCurrent`) answers the prompt exactly once — the
    /// coordinator's handler table is the single-decision guard.
    func remoteHostKeyPromptSheet(
        coordinator: RemoteHostKeyPromptCoordinator
    ) -> some View {
        sheet(
            isPresented: Binding(
                get: { coordinator.pending != nil },
                set: { isPresented in
                    if !isPresented {
                        coordinator.cancelCurrent()
                    }
                })
        ) {
            if let prompt = coordinator.pending {
                HostKeyTrustPromptView(
                    prompt: prompt,
                    onTrust: { coordinator.trustCurrent() },
                    onCancel: { coordinator.cancelCurrent() })
            }
        }
    }
}
