import Combine
import Foundation
import KestrelEditor
import KestrelSearch
import UIKit

/// The user-selectable editor theme (issue #32, palette extended
/// by issue #45). Fresh installs default to `.draculaColorful`
/// (issue #45: Will's favourite, vivid with a wide variety of
/// colours, now the shipped default). `.automatic` keeps the
/// issue #5 behaviour — Dracula under normal contrast, the
/// high-contrast theme under Increase Contrast — for installs
/// whose stored blob already chose it, and the light theme is the
/// explicit light option (core's Kestrel Day values).
public enum EditorThemeKind: String, CaseIterable, Codable {
    case automatic = "automatic"
    case draculaColorful = "draculaColorful"
    case dracula = "dracula"
    case light = "light"
    case highContrast = "highContrast"

    public var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .draculaColorful: return "Dracula Colorful"
        case .dracula: return "Dracula"
        case .light: return "Light"
        case .highContrast: return "High Contrast"
        }
    }

    public var systemImage: String {
        switch self {
        case .automatic: return "circle.lefthalf.filled"
        case .draculaColorful: return "paintpalette.fill"
        case .dracula: return "moon.stars.fill"
        case .light: return "sun.max.fill"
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
        case .draculaColorful:
            return .draculaColorful
        case .dracula:
            return .dracula
        case .light:
            return .kestrelDay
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

/// Dracula Colorful (issue #45): the vivid, wide-variety palette
/// Will uses everywhere, shipped as the default theme. The token
/// set is exactly the scope colours kestrel-core's Kestrel Night
/// theme paints into `kestrel_frame` glyph runs (classic Dracula
/// slots plus the `blue`/`teal` extensions for parameters and
/// properties — see `SyntaxPalette`), so under this theme core
/// colours pass through unchanged: keyword pink, type cyan,
/// function green, string yellow, number purple, constant orange,
/// macro red, parameter blue, property teal, comment dim blue.
/// Chrome slots mirror core's `kestrel-night.json` UI values
/// (`background`/`currentLineBackground`/`lineNumberForeground`/
/// `gutterBackground`); the selection keeps the shipped Dracula
/// alpha compositing (`0x44,0x47,0x5A @ 0xD9`) so existing chrome
/// contrast is unchanged.
public enum DraculaColorfulPalette {
    public static let background: UInt32 = 0x282A36FF
    public static let currentLine: UInt32 = 0x44475AFF
    public static let foreground: UInt32 = 0xF8F8F2FF
    public static let caret: UInt32 = 0xF8F8F2FF
    public static let selection: UInt32 = 0x44475AD9
    public static let selectionForeground: UInt32 = 0xF8F8F2FF
    public static let lineNumberForeground: UInt32 = 0x6272A4FF
    public static let lineNumberActiveForeground: UInt32 = 0xF8F8F2FF
    public static let gutterBackground: UInt32 = 0x282A36FF
    public static let comment: UInt32 = 0x6272A4FF
    public static let cyan: UInt32 = 0x8BE9FDFF
    public static let green: UInt32 = 0x50FA7BFF
    public static let orange: UInt32 = 0xFFB86CFF
    public static let pink: UInt32 = 0xFF79C6FF
    public static let purple: UInt32 = 0xBD93F9FF
    public static let red: UInt32 = 0xFF5555FF
    public static let yellow: UInt32 = 0xF1FA8CFF
    public static let blue: UInt32 = 0x6CB6FFFF
    public static let teal: UInt32 = 0x57E6D9FF

    /// Core-colour → this theme's colour. Identity for every token
    /// core emits today (the palettes coincide by construction);
    /// spelled out so the mapping the issue asks for is pinned by
    /// tests instead of implied.
    public static let coreTokenRemap: [UInt32: UInt32] = [
        comment: comment,
        cyan: cyan,
        green: green,
        orange: orange,
        pink: pink,
        purple: purple,
        red: red,
        yellow: yellow,
        blue: blue,
        teal: teal,
    ]
}

/// The light theme (issue #45): core's Kestrel Day values
/// (`kestrel-day.json` in kestrel-core — saturated dark-on-light
/// counterparts of the Kestrel Night hues on `#F8F8F5`, AA
/// throughout core-side). `coreTokenRemap` translates each colour
/// core paints with the (always dark) Kestrel Night theme into
/// its Kestrel Day counterpart, so syntax stays vivid and legible
/// on the light background: keyword `#C2185B`, type `#0A6D82`,
/// function `#116B35`, string `#7D6200`, number `#6D28C9`,
/// constant `#A34E00`, macro `#C41F1F`, parameter `#1D5FD6`,
/// property `#40691A`, comment `#5A6376`.
public enum KestrelDayPalette {
    public static let background: UInt32 = 0xF8F8F5FF
    public static let currentLine: UInt32 = 0xEEEE_E8FF
    public static let foreground: UInt32 = 0x21252FFF
    public static let caret: UInt32 = 0x21252FFF
    public static let selection: UInt32 = 0xC9D4F2FF
    public static let selectionForeground: UInt32 = 0x21252FFF
    public static let lineNumberForeground: UInt32 = 0x5A6376FF
    public static let lineNumberActiveForeground: UInt32 = 0x21252FFF
    public static let gutterBackground: UInt32 = 0xF8F8F5FF
    public static let comment: UInt32 = 0x5A6376FF
    public static let cyan: UInt32 = 0x0A6D82FF
    public static let green: UInt32 = 0x116B35FF
    public static let orange: UInt32 = 0xA34E00FF
    public static let pink: UInt32 = 0xC2185BFF
    public static let purple: UInt32 = 0x6D28C9FF
    public static let red: UInt32 = 0xC41F1FFF
    public static let yellow: UInt32 = 0x7D6200FF
    public static let blue: UInt32 = 0x1D5FD6FF
    public static let teal: UInt32 = 0x40691AFF

    /// Core Kestrel Night token → Kestrel Day token, by scope
    /// category (the keys are core's emitted colours; see
    /// `SyntaxPalette.coreColorMap`).
    public static let coreTokenRemap: [UInt32: UInt32] = [
        DraculaPalette.comment: comment,
        DraculaPalette.cyan: cyan,
        DraculaPalette.green: green,
        DraculaPalette.orange: orange,
        DraculaPalette.pink: pink,
        DraculaPalette.purple: purple,
        DraculaPalette.red: red,
        DraculaPalette.yellow: yellow,
        SyntaxPalette.blue: blue,
        SyntaxPalette.teal: teal,
    ]
}

/// Persisted editor settings (issue #32; font family added by
/// issue #45): font family/size, theme, Vim mode and smooth
/// scrolling. One JSON blob in `UserDefaults` so a settings
/// change is a single atomic write; corrupt or partial data
/// falls back to defaults field-by-field via `Codable` decoding
/// with defaults.
public struct EditorSettings: Codable, Equatable {
    /// Explicit editor font size in points, or nil to follow
    /// Dynamic Type (the pre-#32 behaviour).
    public var fontSize: Double?
    /// Editor font family (issue #45); `.systemMono` is the
    /// shipped SF Mono behaviour (Dynamic Type still applies).
    public var fontFamily: EditorFontFamily = .systemMono
    /// Fresh installs default to Dracula Colorful (issue #45);
    /// blobs stored by older builds keep their chosen value.
    public var theme: EditorThemeKind = .draculaColorful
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
    /// Soft-wrap long lines at the viewport width (issue #182).
    /// Normal documents wrap by default; large-file degradation
    /// keeps soft wrap paused regardless of this preference.
    public var softWrapEnabled: Bool = true
    /// Auto-pair brackets and quotes while typing (office-appliance P1).
    /// On by default; the pair table is the per-language
    /// `KestrelSyntax.LanguageEditConfig.autoCloseFor`.
    public var autoPairBrackets: Bool = true
    /// Use the Blood-backed fuzzy matcher for the command palette and
    /// quick open. Off selects the original Swift fuzzy implementation.
    public var bloodFuzzyEnabled: Bool = true
    /// Use the Blood-backed literal find kernel for in-file search.
    /// Off selects the original Swift scalar matcher.
    public var bloodFindEnabled: Bool = true

    public static let defaultFontSize: Double = 17
    public static let minimumFontSize: Double = 11
    public static let maximumFontSize: Double = 28

    public init(
        fontSize: Double? = nil,
        fontFamily: EditorFontFamily = .systemMono,
        theme: EditorThemeKind = .draculaColorful,
        vimEnabled: Bool = false,
        smoothScrollingEnabled: Bool = true,
        softWrapEnabled: Bool = true,
        autoPairBrackets: Bool = true,
        bloodFuzzyEnabled: Bool = true,
        bloodFindEnabled: Bool = true
    ) {
        self.fontSize = fontSize.map(Self.clampedFontSize)
        self.fontFamily = fontFamily
        self.theme = theme
        self.vimEnabled = vimEnabled
        self.smoothScrollingEnabled = smoothScrollingEnabled
        self.softWrapEnabled = softWrapEnabled
        self.autoPairBrackets = autoPairBrackets
        self.bloodFuzzyEnabled = bloodFuzzyEnabled
        self.bloodFindEnabled = bloodFindEnabled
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
        case fontSize, fontFamily, theme, vimEnabled, smoothScrollingEnabled, softWrapEnabled
        case autoPairBrackets
        case bloodFuzzyEnabled
        case bloodFindEnabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedSize = try container.decodeIfPresent(Double.self, forKey: .fontSize)
        fontSize = decodedSize.map(Self.clampedFontSize)
        // Lossy by design (issue #45): an unknown family name in a
        // newer blob falls back to the system mono instead of
        // discarding every other setting with it.
        let familyName = try container.decodeIfPresent(String.self, forKey: .fontFamily)
        fontFamily = familyName.flatMap(EditorFontFamily.init(rawValue:)) ?? .systemMono
        theme = try container.decodeIfPresent(EditorThemeKind.self, forKey: .theme)
            ?? .draculaColorful
        vimEnabled = try container.decodeIfPresent(Bool.self, forKey: .vimEnabled) ?? false
        smoothScrollingEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .smoothScrollingEnabled) ?? true
        softWrapEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .softWrapEnabled) ?? true
        autoPairBrackets =
            try container.decodeIfPresent(Bool.self, forKey: .autoPairBrackets) ?? true
        bloodFuzzyEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .bloodFuzzyEnabled) ?? true
        bloodFindEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .bloodFindEnabled) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(fontSize, forKey: .fontSize)
        try container.encode(fontFamily.rawValue, forKey: .fontFamily)
        try container.encode(theme, forKey: .theme)
        try container.encode(vimEnabled, forKey: .vimEnabled)
        try container.encode(smoothScrollingEnabled, forKey: .smoothScrollingEnabled)
        try container.encode(softWrapEnabled, forKey: .softWrapEnabled)
        try container.encode(autoPairBrackets, forKey: .autoPairBrackets)
        try container.encode(bloodFuzzyEnabled, forKey: .bloodFuzzyEnabled)
        try container.encode(bloodFindEnabled, forKey: .bloodFindEnabled)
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

    @Published public var fontFamily: EditorFontFamily {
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

    @Published public var softWrapEnabled: Bool {
        didSet { persist() }
    }

    @Published public var autoPairBrackets: Bool {
        didSet { persist() }
    }

    @Published public var bloodFuzzyEnabled: Bool {
        didSet {
            persist()
            applyFuzzyEngine()
        }
    }

    @Published public var bloodFindEnabled: Bool {
        didSet {
            persist()
            applyFindEngine()
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let loaded = Self.load(from: defaults)
        fontSize = loaded.fontSize
        fontFamily = loaded.fontFamily
        theme = loaded.theme
        vimEnabled = loaded.vimEnabled
        smoothScrollingEnabled = loaded.smoothScrollingEnabled
        softWrapEnabled = loaded.softWrapEnabled
        autoPairBrackets = loaded.autoPairBrackets
        bloodFuzzyEnabled = loaded.bloodFuzzyEnabled
        bloodFindEnabled = loaded.bloodFindEnabled
        applyFuzzyEngine()
        applyFindEngine()
    }

    /// The current settings as one value (for passing into views
    /// that want a snapshot rather than a binding).
    public var settings: EditorSettings {
        EditorSettings(
            fontSize: fontSize,
            fontFamily: fontFamily,
            theme: theme,
            vimEnabled: vimEnabled,
            smoothScrollingEnabled: smoothScrollingEnabled,
            softWrapEnabled: softWrapEnabled,
            autoPairBrackets: autoPairBrackets,
            bloodFuzzyEnabled: bloodFuzzyEnabled,
            bloodFindEnabled: bloodFindEnabled)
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

    private func applyFuzzyEngine() {
        FuzzyEngineSelection.current = bloodFuzzyEnabled ? .blood : .swift
    }

    private func applyFindEngine() {
        FindEngineSelection.current = bloodFindEnabled ? .blood : .swift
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
