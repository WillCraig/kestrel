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
                    Text("Drag to set a fixed size, pinch the editor, or use ⌘+ / ⌘−.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker("Family", selection: $store.fontFamily) {
                    ForEach(EditorFontFamily.allCases, id: \.self) { family in
                        Text(family.displayName)
                            .font(family.swiftUIFont(explicitSize: 17))
                            .tag(family)
                    }
                }
                .accessibilityLabel("Editor font family")
                Text("Pack my box with five dozen liquor jugs · 0123456789")
                    .font(store.fontFamily.swiftUIFont(
                        explicitSize: store.fontSize.map { CGFloat($0) }))
                    .accessibilityLabel("Font preview")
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

            Section("Search") {
                Toggle(isOn: $store.bloodFuzzyEnabled) {
                    Label("Blood Fuzzy Matcher", systemImage: "bolt")
                }
                .accessibilityLabel("Blood fuzzy matcher")
                .accessibilityHint(
                    "Use the Blood fuzzy matcher for the command palette and quick open. "
                    + "Turn off to use the original Swift matcher.")
                Toggle(isOn: $store.bloodFindEnabled) {
                    Label("Blood Find Matcher", systemImage: "bolt")
                }
                .accessibilityLabel("Blood find matcher")
                .accessibilityHint(
                    "Use the Blood find matcher for in-file literal search. "
                    + "Turn off to use the original Swift matcher.")
            }

            Section("Editing") {
                Toggle(isOn: $store.autoPairBrackets) {
                    Label("Auto-pair Brackets", systemImage: "curlybraces")
                }
                .accessibilityLabel("Auto-pair brackets")
                .accessibilityHint(
                    "Insert closing brackets and quotes automatically while typing, "
                    + "overtype an existing closer, and delete empty pairs with Backspace.")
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
                Toggle(isOn: $store.softWrapEnabled) {
                    Label("Soft Wrap", systemImage: "arrow.turn.down.right")
                }
                .accessibilityLabel("Soft wrap")
                .accessibilityHint(
                    "Wrap long lines at the editor width instead of scrolling horizontally.")
            }
        }
        .navigationTitle("Settings")
        .accessibilityIdentifier("editorSettings")
    }

    private var themeFootnote: String {
        switch store.theme {
        case .automatic:
            return "Dracula normally; High Contrast follows the system Increase Contrast setting."
        case .draculaColorful:
            return "Vivid Dracula with a colour for every token — keywords pink, types cyan, functions green — plus the cursor line and line numbers. The default."
        case .dracula:
            return "The classic Dracula palette, regardless of the system contrast setting."
        case .light:
            return "Kestrel Day: saturated dark-on-light colours for reading in bright light."
        case .highContrast:
            return "Black background, white text, blue selection — regardless of the system contrast setting."
        }
    }
}
