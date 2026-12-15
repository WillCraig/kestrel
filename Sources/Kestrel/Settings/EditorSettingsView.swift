import SwiftUI

/// Settings screen for editor polish (issue #32): font size, theme,
/// Vim mode and smooth scrolling. Every control writes through
/// `EditorSettingsStore`, so changes persist immediately and every
/// open window follows.
public struct EditorSettingsView: View {
    @ObservedObject private var store: EditorSettingsStore
    /// Live Vim on/off state (issue #16). `VimUIState.isEnabled`
    /// is the source of truth (its own persistence, default ON);
    /// the settings store's `vimEnabled` only mirrors it so the
    /// persisted blob stays truthful. The window view keeps the
    /// mirror in sync on every change.
    @ObservedObject private var vimUI: VimUIState

    public init(store: EditorSettingsStore, vimUI: VimUIState) {
        self.store = store
        self.vimUI = vimUI
    }

    /// Slider proxy: nil (follow Dynamic Type) presents as the
    /// default size; touching the slider makes the size explicit.
    private var fontSizeBinding: Binding<Double> {
        Binding(
            get: { store.fontSize ?? EditorSettings.defaultFontSize },
            set: { store.setFontSize($0) }
        )
    }

    public var body: some View {
        Form {
            Section("Editor Font") {
                if store.fontSize != nil {
                    Stepper(
                        "Size: \(Int(store.fontSize ?? EditorSettings.defaultFontSize)) pt",
                        value: fontSizeBinding,
                        in: EditorSettings.minimumFontSize...EditorSettings.maximumFontSize,
                        step: 1
                    )
                    .accessibilityLabel("Editor font size")
                    .accessibilityValue(
                        "\(Int(store.fontSize ?? EditorSettings.defaultFontSize)) points")
                    Button(role: .destructive) {
                        store.resetFontSizeToDynamicType()
                    } label: {
                        Label("Follow Dynamic Type", systemImage: "textformat.size")
                    }
                    .accessibilityHint("Use the system text size instead of a fixed editor size")
                } else {
                    Text("Following Dynamic Type")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: fontSizeBinding,
                        in: EditorSettings.minimumFontSize...EditorSettings.maximumFontSize,
                        step: 1
                    )
                    .accessibilityLabel("Editor font size")
                    .accessibilityHint("Drag to set a fixed size instead of following Dynamic Type")
                    Text("Drag to set a fixed size, or increase it from the command palette.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Theme") {
                Picker("Theme", selection: $store.theme) {
                    ForEach(EditorThemeKind.allCases, id: \.self) { kind in
                        Label(kind.displayName, systemImage: kind.systemImage)
                            .tag(kind)
                    }
                }
                .pickerStyle(.inline)
                .accessibilityLabel("Editor theme")
                Text(themeFootnote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Keyboard & Motion") {
                Toggle(isOn: $vimUI.isEnabled) {
                    Label("Vim Mode", systemImage: "keyboard")
                }
                .accessibilityLabel("Vim mode")
                .accessibilityHint("Use Vim key bindings in the editor")
                Toggle(isOn: $store.smoothScrollingEnabled) {
                    Label("Smooth Scrolling", systemImage: "scroll")
                }
                .accessibilityLabel("Smooth scrolling")
                .accessibilityHint(
                    "Animate scrolling to the caret instead of jumping instantly. "
                    + "Reduce Motion still disables animation.")
            }
        }
        .navigationTitle("Settings")
        .accessibilityIdentifier("editorSettings")
    }

    private var themeFootnote: String {
        switch store.theme {
        case .automatic:
            return "Dracula normally; High Contrast follows the system Increase Contrast setting."
        case .dracula:
            return "The Dracula palette, regardless of the system contrast setting."
        case .highContrast:
            return "Black background, white text, blue selection — regardless of the system contrast setting."
        }
    }
}
