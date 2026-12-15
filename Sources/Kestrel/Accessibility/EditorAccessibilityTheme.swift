import UIKit

/// Picks the editor theme for the system's contrast setting.
/// Increase Contrast (Settings → Accessibility → Display & Text
/// Size) maps to `Theme.kestrelNightHighContrast`; everything else
/// keeps the default night theme. Pure function of the trait, so
/// the mapping is unit-testable without flipping a system setting.
public enum EditorAccessibilityThemeResolver {
    public static func theme(
        accessibilityContrast: UIAccessibilityContrast
    ) -> EditorFrameBuilder.Theme {
        switch accessibilityContrast {
        case .high:
            return .kestrelNightHighContrast
        case .normal, .unspecified:
            return .kestrelNight
        @unknown default:
            return .kestrelNight
        }
    }
}

extension EditorFrameBuilder.Theme {
    /// High-contrast variant of `kestrelNight`, selected
    /// automatically when Increase Contrast is on. Pure black
    /// background, white text (21:1), saturated blue selection
    /// (white text on it: ~11:1) and a yellow caret that stays
    /// ~10:1 against both the background and the selection —
    /// measured by `contrastRatio`, pinned by tests, not eyeballed.
    public static let kestrelNightHighContrast = EditorFrameBuilder.Theme(
        background: displayListRGBA(r: 0x00, g: 0x00, b: 0x00, a: 0xFF),
        foreground: displayListRGBA(r: 0xFF, g: 0xFF, b: 0xFF, a: 0xFF),
        caret: displayListRGBA(r: 0xFF, g: 0xFF, b: 0x00, a: 0xFF),
        selection: displayListRGBA(r: 0x00, g: 0x00, b: 0xCC, a: 0xFF),
        // Syntax tokens (issue #45): core paints the Kestrel Night
        // scope colours; remap each onto its Kestrel Night High
        // Contrast counterpart from core's
        // `kestrel-night-high-contrast.json`, so comments and
        // parameters stay legible on black instead of inheriting
        // the dim Night blue.
        tokenRemap: [
            DraculaPalette.comment: 0xAEBADEFF,
            DraculaPalette.cyan: 0x96F2FFFF,
            DraculaPalette.green: 0x7DFFA8FF,
            DraculaPalette.orange: 0xFFC47EFF,
            DraculaPalette.pink: 0xFF8FD6FF,
            DraculaPalette.purple: 0xD3B8FFFF,
            DraculaPalette.red: 0xFF8080FF,
            DraculaPalette.yellow: 0xFDFFA8FF,
            SyntaxPalette.blue: 0x93BCFFFF,
            SyntaxPalette.teal: 0x72F2E2FF,
        ],
        vimPalette: .highContrast
    )

    /// WCAG 2.x contrast ratio between two wire-packed `0xRRGGBBAA`
    /// colours: relative luminance (sRGB channels linearised)
    /// combined as (Llight + 0.05) / (Ldark + 0.05). Alpha is
    /// ignored — theme colours are opaque except the selection,
    /// which is painted under the foreground glyphs, so the
    /// foreground-on-selection pair is what tests assert.
    public static func contrastRatio(foreground: UInt32, background: UInt32) -> Double {
        let foregroundLuminance = relativeLuminance(foreground)
        let backgroundLuminance = relativeLuminance(background)
        let lighter = max(foregroundLuminance, backgroundLuminance)
        let darker = min(foregroundLuminance, backgroundLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private static func relativeLuminance(_ rgba: UInt32) -> Double {
        func linearised(_ channel: UInt32) -> Double {
            let value = Double(channel) / 255.0
            return value <= 0.04045
                ? value / 12.92
                : pow((value + 0.055) / 1.055, 2.4)
        }
        let r = linearised((rgba >> 24) & 0xFF)
        let g = linearised((rgba >> 16) & 0xFF)
        let b = linearised((rgba >> 8) & 0xFF)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}
