import SwiftUI

/// Launch-configuration picker sheet (issue #194): lists configurations
/// discovered from the remote workspace's `.kestrel/launch.json` plus the
/// built-in lldb-dap default. Tapping a row starts a debug session.
struct DebugConfigPickerView: View {
    var configurations: [LaunchConfiguration]
    var errorMessage: String?
    var explanation: String
    var onStart: (LaunchConfiguration) -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if configurations.isEmpty {
                    ContentUnavailableView(
                        "No Debug Configurations",
                        systemImage: "ladybug",
                        description: Text(
                            "Add a `.kestrel/launch.json` to the remote workspace folder."))
                } else {
                    List {
                        if let errorMessage {
                            Section {
                                Label(errorMessage, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .accessibilityIdentifier("debugConfigPicker.error")
                            }
                        }
                        Section {
                            ForEach(configurations) { configuration in
                                Button {
                                    onStart(configuration)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(configuration.name)
                                            .font(.body.weight(.medium))
                                        Text(
                                            "\(configuration.type) · \(configuration.request) · \(configuration.program)")
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Debug \(configuration.name)")
                                .accessibilityHint(
                                    "Starts \(configuration.request) for \(configuration.program) on the remote host")
                            }
                        } header: {
                            Text("Launch Configurations")
                        } footer: {
                            Text(explanation)
                                .font(.caption2)
                        }
                    }
                }
            }
            .navigationTitle("Debug")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("debugConfigPicker")
    }
}
