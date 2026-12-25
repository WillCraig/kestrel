import Foundation

/// Every action the editor window's navigation toolbar can offer
/// (issue #96). The sidebar file-browser toggle is separate (it
/// lives in the leading placement) and always visible.
public enum EditorToolbarAction: String, CaseIterable, Equatable {
    case save
    case openScratchpad
    case openFolder
    case newWindow
    case openInNewWindow
    case runMenu
    case terminal
    case findMenu
    case commandPalette
    case goToFile
    case settings
    case inspector
}

/// Which toolbar actions stay directly visible at a given window
/// width, and which compact into the explicit "More" menu
/// (issue #96).
///
/// The navigation bar collapses a `ToolbarItemGroup` as a unit
/// once it outgrows the bar: with all eleven actions in one group,
/// an iPad Air (820pt portrait) showed only the "…" overflow —
/// Save included. So the direct set is bounded and tiered by the
/// same width constants `AdaptiveLayout` uses:
///
/// - Save (dirty buffers only) is always visible, first.
/// - Regular widths (>= 700pt: iPad Air portrait 820pt and
///   landscape 1180pt, full-screen iPads): Scratchpad, Run, Find,
///   Command Palette and Go to File join Save directly.
/// - Compact widths (420–700pt: narrow Stage Manager / Split
///   View windows): Run, Command Palette and Go to File stay.
/// - Slide Over widths (< 420pt): only Save and the Command
///   Palette (the keyboard-first entry point to everything else)
///   stay direct.
///
/// Open Folder, New Window, Open in New Window, Settings and
/// Inspector are never direct: they live in the More menu at
/// every width (the sidebar also offers folder/scratchpad entry
/// points, and every one of these keeps its keyboard shortcut).
public enum EditorToolbarPolicy {
    /// Directly visible actions for a window `containerWidth`
    /// points wide, in left-to-right toolbar order.
    public static func alwaysVisibleActions(
        containerWidth: Double,
        hasDirtySave: Bool,
        hasSelectedDocument: Bool
    ) -> [EditorToolbarAction] {
        var actions: [EditorToolbarAction] = []
        if hasDirtySave {
            actions.append(.save)
        }
        if containerWidth >= AdaptiveLayout.compactMaximumWidth {
            actions.append(contentsOf: [.openScratchpad, .runMenu, .findMenu])
        } else if containerWidth >= AdaptiveLayout.slideOverMaximumWidth {
            actions.append(.runMenu)
        }
        actions.append(.commandPalette)
        if containerWidth >= AdaptiveLayout.slideOverMaximumWidth {
            actions.append(.goToFile)
        }
        return actions
    }

    /// Actions compacted into the "More" menu, in menu order.
    /// `hasSelectedDocument` gates Open in New Window, mirroring
    /// the conditional button it replaces.
    public static func overflowActions(
        containerWidth: Double,
        hasDirtySave: Bool,
        hasSelectedDocument: Bool
    ) -> [EditorToolbarAction] {
        let visible = Set(alwaysVisibleActions(
            containerWidth: containerWidth,
            hasDirtySave: hasDirtySave,
            hasSelectedDocument: hasSelectedDocument))
        var actions: [EditorToolbarAction] = []
        for action in EditorToolbarAction.allCases {
            guard action != .save, !visible.contains(action) else { continue }
            if action == .openInNewWindow, !hasSelectedDocument { continue }
            actions.append(action)
        }
        return actions
    }
}
