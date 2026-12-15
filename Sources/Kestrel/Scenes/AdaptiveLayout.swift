import Foundation
import OSLog

private let signposter = OSSignposter(subsystem: "com.willcraig.kestrel", category: "scenes")

/// How an editor scene lays itself out for the space it was given.
///
/// The same `EditorWindowView` runs in every scene; only the layout mode
/// changes, so a window can move between Slide Over, Split View, full-screen
/// Stage Manager and an external display without losing its documents.
public enum AdaptiveLayoutMode: String, Codable, Equatable, CaseIterable {
    /// Slide Over / narrow Split View (roughly < 420pt wide): single column,
    /// file browser becomes a sheet on demand.
    case slideOver
    /// Half-width Split View or a compact size class: single column with a
    /// wider editor, file browser still a sheet.
    case compact
    /// Full iPad width (regular size class): persistent split sidebar.
    case regular
    /// External display at a large logical size: split sidebar plus an
    /// inspector column, sized for a 4K panel.
    case externalLarge

    public var showsSidebarByDefault: Bool {
        self == .regular || self == .externalLarge
    }

    public var showsInspectorByDefault: Bool {
        self == .externalLarge
    }

    public var sidebarWidth: Double {
        switch self {
        case .slideOver, .compact: return 300
        case .regular: return 300
        case .externalLarge: return 360
        }
    }

    public var inspectorWidth: Double {
        switch self {
        case .externalLarge: return 360
        case .regular: return 300
        case .slideOver, .compact: return 300
        }
    }
}

/// Inputs to `AdaptiveLayout.resolve`. Plain values (no UIKit types) so the
/// layout policy is unit-testable without a running scene.
public struct AdaptiveLayoutContext: Equatable {
    public var containerWidth: Double
    public var isHorizontalSizeClassRegular: Bool
    public var isExternalDisplay: Bool

    public init(containerWidth: Double, isHorizontalSizeClassRegular: Bool, isExternalDisplay: Bool) {
        self.containerWidth = containerWidth
        self.isHorizontalSizeClassRegular = isHorizontalSizeClassRegular
        self.isExternalDisplay = isExternalDisplay
    }
}

public enum AdaptiveLayout {
    /// Slide Over on an 11" iPad is ~320pt; the widest Slide Over is ~420pt.
    public static let slideOverMaximumWidth: Double = 420
    /// Below this a regular size class is not useful even in portrait.
    public static let compactMaximumWidth: Double = 700
    /// External displays present at large logical widths (a 4K panel in
    /// points is well above this; anything smaller still gets `regular`).
    public static let externalLargeMinimumWidth: Double = 1600

    public static func resolve(_ context: AdaptiveLayoutContext) -> AdaptiveLayoutMode {
        let signpost = signposter.beginInterval("AdaptiveLayout.resolve")
        defer { signposter.endInterval("AdaptiveLayout.resolve", signpost) }

        if context.isExternalDisplay {
            return context.containerWidth >= externalLargeMinimumWidth ? .externalLarge : .regular
        }
        if context.containerWidth < slideOverMaximumWidth {
            return .slideOver
        }
        if !context.isHorizontalSizeClassRegular || context.containerWidth < compactMaximumWidth {
            return .compact
        }
        return .regular
    }
}
