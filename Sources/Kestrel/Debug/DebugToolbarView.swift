import SwiftUI

/// Debug toolbar shown above the editor while a debug session is active
/// (issue #194): continue, step over, step in, step out, pause, stop plus
/// the current session status. Icons + short titles keep every control
/// visible at iPad Air width; VoiceOver labels state what each does.
struct DebugToolbarView: View {
    @ObservedObject var model: DebugWorkspaceModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "ladybug.fill")
                .foregroundStyle(Color.red)
                .accessibilityHidden(true)
            Text(model.statusText)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityLabel("Debug status: \(model.statusText)")
                .accessibilityIdentifier("debug.status")
            Spacer(minLength: 8)
            let stopped = isStopped
            debugButton(
                "Continue", systemImage: "play.fill", id: "debug.continue",
                disabled: !stopped
            ) {
                Task { await model.perform(.continueExecution) }
            }
            debugButton(
                "Step Over", systemImage: "arrow.right", id: "debug.stepOver",
                disabled: !stopped
            ) {
                Task { await model.perform(.stepOver) }
            }
            debugButton(
                "Step In", systemImage: "arrow.down.right", id: "debug.stepIn",
                disabled: !stopped
            ) {
                Task { await model.perform(.stepIn) }
            }
            debugButton(
                "Step Out", systemImage: "arrow.up.left", id: "debug.stepOut",
                disabled: !stopped
            ) {
                Task { await model.perform(.stepOut) }
            }
            debugButton(
                "Pause", systemImage: "pause.fill", id: "debug.pause",
                disabled: stopped
            ) {
                Task { await model.perform(.pause) }
            }
            if let session = model.session, session.canRestart {
                debugButton(
                    "Restart", systemImage: "arrow.clockwise", id: "debug.restart",
                    disabled: false
                ) {
                    Task { await model.restart() }
                }
            }
            if let session = model.session, session.canRestartFrame {
                debugButton(
                    "Restart Frame", systemImage: "arrow.uturn.backward",
                    id: "debug.restartFrame", disabled: false
                ) {
                    Task { await model.restartFrame() }
                }
            }
            debugButton(
                "Stop", systemImage: "stop.fill", id: "debug.stop",
                disabled: false
            ) {
                Task { await model.stopDebugging() }
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.05))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("debug.toolbar")
    }

    private var isStopped: Bool {
        if case .stopped = model.state { return true }
        return false
    }

    private func debugButton(
        _ title: String,
        systemImage: String,
        id: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .accessibilityLabel("\(title), debugger")
        .accessibilityIdentifier(id)
    }
}
