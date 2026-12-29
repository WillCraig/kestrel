import SwiftUI

/// Editor inspector chrome (issue #262): the selected-file / branch /
/// diagnostics / Vim panel extracted from `EditorWindowView`. The old
/// `inspector(mode:)` never read its mode, so it is not an input here.
struct EditorInspectorView: View {
    @ObservedObject var model: EditorWindowModel
    @ObservedObject var sourceControl: SourceControlModel
    @ObservedObject var remoteSession: RemoteWorkspaceSession
    @ObservedObject var vimUI: VimUIState
    var panelBackground: Color
    var onRequestCompletions: () -> Void
    var onRequestHover: () -> Void
    var onGoToDefinition: () -> Void
    var onRequestReferences: () -> Void
    var onRequestRename: () -> Void
    var onSelectDiagnostic: (RemoteDiagnostic) -> Void
    var onLoadVimrc: () -> Void
    var onResetVimrc: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Inspector")
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            if let document = model.selectedDocument {
                inspectorRow("File", document.path)
                inspectorRow(document.isPreviewOnly ? "Lines (preview)" : "Lines",
                               "\(document.text.components(separatedBy: "\n").count)")
                inspectorRow("Characters", "\(document.text.count)")
                inspectorRow("State", document.isDirty ? "Edited" : "Unchanged")
                if document.fileBytes > 0 {
                    inspectorRow("File size",
                                   LargeFileAssessment.formattedBytes(document.fileBytes))
                    if document.degradation != .none {
                        inspectorRow("Editor mode", document.degradation.displayName)
                    }
                }
            }
            if let branchName = sourceControl.currentBranch?.name {
                inspectorRow("Branch", branchName)
            }
            if let document = model.selectedDocument,
               document.isRemote,
               let lsp = remoteSession.lspSession {
                Divider()
                RemoteDiagnosticsSection(
                    lsp: lsp,
                    documentPath: document.path,
                    onRequestCompletions: onRequestCompletions,
                    onRequestHover: onRequestHover,
                    onGoToDefinition: onGoToDefinition,
                    onRequestReferences: onRequestReferences,
                    onRequestRename: onRequestRename,
                    onSelectDiagnostic: onSelectDiagnostic)
            }
            Divider()
            // Vim settings (issue #16): the toggle persists through
            // `VimUIState` (default ON); the vimrc actions load a
            // user file from Files (security-scoped bookmark) or
            // reset to Will's shipped ideavimrc.
            Text("Vim")
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            Toggle("Vim Mode", isOn: $vimUI.isEnabled)
                .accessibilityLabel("Vim mode")
                .accessibilityHint("Routes keyboard input through the Vim engine")
            if vimUI.isEnabled {
                if !vimUI.modeIndicatorText.isEmpty {
                    inspectorRow("Mode", vimUI.modeIndicatorText)
                }
                Button {
                    onLoadVimrc()
                } label: {
                    Label("Load vimrc from Files…", systemImage: "doc.badge.plus")
                }
                .accessibilityHint("Choose your ideavimrc; it reloads on change")
                Button {
                    onResetVimrc()
                } label: {
                    Label("Reset to Will's defaults", systemImage: "arrow.counterclockwise")
                }
                .accessibilityHint("Reloads the shipped ideavimrc and forgets your file")
                if !vimUI.vimrcWarnings.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("vimrc parsed with warnings", systemImage: "exclamationmark.triangle")
                            .font(.caption.weight(.semibold))
                        ForEach(Array(vimUI.vimrcWarnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning.displayText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "vimrc warnings: \(vimUI.vimrcWarnings.map(\.displayText).joined(separator: ", "))")
                }
            }
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(panelBackground)
        .accessibilityLabel("Inspector")
    }

    /// One inspector label/value row (issue #5). At accessibility
    /// Dynamic Type sizes a side-by-side `LabeledContent` in the
    /// fixed-width inspector clips its value, so the row reflows
    /// to title-over-value and the value wraps freely — scaling
    /// the type must never mean truncating the text it labels.
    @ViewBuilder
    private func inspectorRow(_ title: String, _ value: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.secondary)
                Text(value)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            LabeledContent(title, value: value)
        }
    }
}
