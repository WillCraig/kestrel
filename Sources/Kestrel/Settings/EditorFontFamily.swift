import SwiftUI
import UIKit

/// The user-selectable editor font family (issue #45). Raw values
/// are the persisted names (and, for the named families, the
/// UIKit family names); `.systemMono` is the shipped behaviour —
/// `UIFont.monospacedSystemFont` (SF Mono) at the chosen size, or
/// Dynamic Type scaled when no size is set. Named families fall
/// back to the system mono when the device lacks them, so a
/// persisted choice never leaves the editor without a font.
///
/// `.openMono` (issue #68) ships in the app bundle: the regular,
/// bold, italic and bold-italic faces live in
/// `Resources/Fonts/OpenMono` with their SIL OFL 1.1 license text
/// (`OFL.txt`), registered through `UIAppFonts` in the generated
/// Info.plist. It is selectable only — the default stays `.systemMono`.
public enum EditorFontFamily: String, CaseIterable {
    case systemMono = "systemMono"
    case menlo = "Menlo"
    case courierNew = "Courier New"
    case courier = "Courier"
    case ptMono = "PT Mono"
    case openMono = "OpenMono"

    public var displayName: String {
        switch self {
        case .systemMono: return "SF Mono (System)"
        case .menlo: return "Menlo"
        case .courierNew: return "Courier New"
        case .courier: return "Courier"
        case .ptMono: return "PT Mono"
        case .openMono: return "OpenMono"
        }
    }

    /// UIKit family name for the named cases; nil for the system
    /// mono, which is resolved through `monospacedSystemFont` so
    /// it keeps following the system monospace design.
    public var familyName: String? {
        switch self {
        case .systemMono: return nil
        case .menlo, .courierNew, .courier, .ptMono, .openMono: return rawValue
        }
    }

    /// The regular-weight font at an explicit point size. Named
    /// families resolve by family name; anything unresolvable
    /// falls back to the system monospaced font at that size.
    public func uiFont(size: CGFloat) -> UIFont {
        Self.font(familyName: familyName, size: size)
    }

    /// Shared named-family resolution with the mono fallback. Kept
    /// as a static seam so tests can pin the fallback for a
    /// missing family without removing a system font.
    static func font(familyName: String?, size: CGFloat) -> UIFont {
        if let familyName, let font = UIFont(name: familyName, size: size) {
            return font
        }
        return UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The Dynamic Type-scaled font (the pre-#45 default path):
    /// the family at the body base size, scaled by
    /// `UIFontMetrics` for the current content size category.
    public func scaledUIFont() -> UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: uiFont(size: 17))
    }

    /// SwiftUI font for this family: at `explicitSize` when set,
    /// otherwise the Dynamic Type behaviour (system text style for
    /// `.systemMono`; the metrics-scaled named font otherwise).
    /// Used by the `TextEditor` fallback and the large-file
    /// preview so they follow the same settings as the Metal view.
    public func swiftUIFont(explicitSize: CGFloat?) -> Font {
        if let explicitSize {
            return Font.custom(uiFont(size: explicitSize).fontName, size: explicitSize)
        }
        guard familyName != nil else {
            return .system(.body, design: .monospaced)
        }
        let scaled = scaledUIFont()
        return Font.custom(scaled.fontName, size: scaled.pointSize)
    }
}
