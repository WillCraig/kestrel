import Combine
import Foundation
import UIKit

/// The user-selectable editor theme (issue #32). The default is
/// `.automatic`, which resolves to the Dracula palette under normal
/// contrast and to the high-contrast theme under Increase Contrast —
/// so a fresh install shows Dracula without overriding the
/// accessibility behaviour locked in by issue #5.
public enum EditorThemeKind: String, CaseIterable, Codable {
    case automatic = "automatic"
    case dracula = "dracula"
    case highContrast = "highContrast"

    public var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .dracula: return "Dracula"
        case .highContrast: return "High Contrast"
        }
    }

    public var systemImage: String {
        switch self {
        case .automatic: return "circle.lefthalf.filled"
        case .dracula: return "moon.stars.fill"
        case .highContrast: return "contrast"
        }
    }

    /// Whether picking this theme opts out of the automatic
    /// Increase-Contrast swap (issue #5): only `.automatic` follows
    /// the system trait.
    public var isExplicit: Bool { self != .automatic }

    /// The concrete editor colours for this choice under the given
    /// system contrast trait. Pure, so the full mapping is
    /// unit-tested without flipping a system setting.
    public func resolvedTheme(
        accessibilityContrast: UIAccessibilityContrast
    ) -> EditorFrameBuilder.Theme {
        switch self {
        case .automatic:
            return EditorAccessibilityThemeResolver.theme(
                accessibilityContrast: accessibilityContrast)
        case .dracula:
            return .dracula
        case .highContrast:
            return .kestrelNightHighContrast
        }
    }
}

/// The full Dracula palette the default theme is built from.
///
/// The display list currently paints one foreground colour, so only
/// `background`/`foreground`/`caret`/`selection` reach the screen
/// today (through `EditorFrameBuilder.Theme.dracula`); the syntax
/// tokens below are the palette the core frame picks up when
/// per-token colours land, kept here so the values — and their
/// contrast against the background — are pinned by tests now.
public enum DraculaPalette {
    public static let background: UInt32 = 0x282A36FF
    public static let currentLine: UInt32 = 0x44475AD9
    public static let foreground: UInt32 = 0xF8F8F2FF
    public static let comment: UInt32 = 0x6272A4FF
    public static let cyan: UInt32 = 0x8BE9FDFF
    public static let green: UInt32 = 0x50FA7BFF
    public static let orange: UInt32 = 0xFFB86CFF
    public static let pink: UInt32 = 0xFF79C6FF
    public static let purple: UInt32 = 0xBD93F9FF
    public static let red: UInt32 = 0xFF5555FF
    public static let yellow: UInt32 = 0xF1FA8CFF
}

/// Persisted editor settings (issue #32): font size, theme, Vim
/// mode and smooth scrolling. One JSON blob in `UserDefaults` so a
/// settings change is a single atomic write; corrupt or partial
/// data falls back to defaults field-by-field via `Codable`
/// decoding with defaults.
public struct EditorSettings: Codable, Equatable {
    /// Explicit editor font size in points, or nil to follow
    /// Dynamic Type (the pre-#32 behaviour).
    public var fontSize: Double?
    public var theme: EditorThemeKind = .automatic
    /// Vim mode on/off mirror. The source of truth is
    /// `VimUIState.isEnabled` (issue #16: own persistence,
    /// default ON), which the settings UI and palette toggle
    /// directly; the window view mirrors every change into this
    /// field so the persisted blob stays truthful. Kept in the
    /// blob for Codable stability.
    public var vimEnabled: Bool = false
    /// Animate scroll-to-caret (problem jumps, quick-open landings)
    /// instead of jumping instantly. Reduce Motion always wins in
    /// the view regardless of this setting.
    public var smoothScrollingEnabled: Bool = true

    public static let defaultFontSize: Double = 17
    public static let minimumFontSize: Double = 11
    public static let maximumFontSize: Double = 28

    public init(
        fontSize: Double? = nil,
        theme: EditorThemeKind = .automatic,
        vimEnabled: Bool = false,
        smoothScrollingEnabled: Bool = true
    ) {
        self.fontSize = fontSize.map(Self.clampedFontSize)
        self.theme = theme
        self.vimEnabled = vimEnabled
        self.smoothScrollingEnabled = smoothScrollingEnabled
    }

    /// Clamps a font size into the supported range; non-finite
    /// values (a corrupt defaults blob) fall back to the default.
    public static func clampedFontSize(_ size: Double) -> Double {
        guard size.isFinite else { return defaultFontSize }
        return min(maximumFontSize, max(minimumFontSize, size))
    }

    /// The size to render at when one is set, else the Dynamic
    /// Type size the view was already using.
    public func effectiveFontSize(dynamicTypeSize: Double) -> Double {
        fontSize ?? dynamicTypeSize
    }

    private enum CodingKeys: String, CodingKey {
        case fontSize, theme, vimEnabled, smoothScrollingEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSize = try container.decodeIfPresent(Double.self, forKey: .fontSize)
        fontSize = decodedSize.map(Self.clampedFontSize)
        theme = try container.decodeIfPresent(EditorThemeKind.self, forKey: .theme) ?? .automatic
        vimEnabled = try container.decodeIfPresent(Bool.self, forKey: .vimEnabled) ?? false
        smoothScrollingEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .smoothScrollingEnabled) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(fontSize, forKey: .fontSize)
        try container.encode(theme, forKey: .theme)
        try container.encode(vimEnabled, forKey: .vimEnabled)
        try container.encode(smoothScrollingEnabled, forKey: .smoothScrollingEnabled)
    }
}

/// Owns the persisted `EditorSettings` and publishes changes so
/// every window's editor chrome follows immediately. Settings are
/// app-wide (one store), unlike per-window documents.
public final class EditorSettingsStore: ObservableObject {
    public static let shared = EditorSettingsStore()

    public static let defaultsKey = "kestrel.editorSettings.v1"

    private let defaults: UserDefaults

    @Published public var fontSize: Double? {
        didSet { persist() }
    }

    @Published public var theme: EditorThemeKind {
        didSet { persist() }
    }

    @Published public var vimEnabled: Bool {
        didSet { persist() }
    }

    @Published public var smoothScrollingEnabled: Bool {
        didSet { persist() }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loaded = Self.load(from: defaults)
        fontSize = loaded.fontSize
        theme = loaded.theme
        vimEnabled = loaded.vimEnabled
        smoothScrollingEnabled = loaded.smoothScrollingEnabled
    }

    /// The current settings as one value (for passing into views
    /// that want a snapshot rather than a binding).
    public var settings: EditorSettings {
        EditorSettings(
            fontSize: fontSize,
            theme: theme,
            vimEnabled: vimEnabled,
            smoothScrollingEnabled: smoothScrollingEnabled)
    }

    /// Sets an explicit font size (clamped). Used by the stepper,
    /// slider and the palette's increase/decrease commands.
    public func setFontSize(_ size: Double) {
        fontSize = EditorSettings.clampedFontSize(size)
    }

    /// Nudges the explicit size by `delta` from the effective size
    /// (the current explicit size, or `fallback` when following
    /// Dynamic Type), so ⌘+/⌘- from Dynamic Type starts at the
    /// size on screen instead of jumping to the default.
    public func adjustFontSize(by delta: Double, fallback: Double) {
        let base = fontSize ?? EditorSettings.clampedFontSize(fallback)
        setFontSize(base + delta)
    }

    /// Returns to following Dynamic Type.
    public func resetFontSizeToDynamicType() {
        fontSize = nil
    }

    public func toggleVim() {
        vimEnabled.toggle()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    private static func load(from defaults: UserDefaults) -> EditorSettings {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(EditorSettings.self, from: data)
        else { return EditorSettings() }
        return decoded
    }
}
