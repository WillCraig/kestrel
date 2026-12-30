import SwiftUI

/// Editor status bar chrome (issue #262): the single-row status line
/// (and its accessibility-size two-row form) extracted from
/// `EditorWindowView`. `vimModeColor` is resolved by the window from
/// the editor theme and the live Vim mode.
struct EditorStatusBarView: View {
    var mode: AdaptiveLayoutMode
    @ObservedObject var model: EditorWindowModel
    @ObservedObject var vimUI: VimUIState
    @ObservedObject var sourceControl: SourceControlModel
    @ObservedObject var taskRunner: TaskRunViewModel
    var panelBackground: Color
    var vimModeColor: Color
    var onShowProblems: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ViewBuilder
    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            accessibilityStatusBar(mode: mode)
        } else {
            statusLine
        }
    }

    /// Single-row status line (desktop-chrome pass): a status
    /// line, not a second toolbar — Vim mode pill leading,
    /// then the current file (name only; the full path stays
    /// the accessibility label), branch, and the problems
    /// count, with Ln/Col trailing. The debug-only layout-mode
    /// text and the wrapping full path are gone at standard
    /// sizes; accessibility sizes keep the two-row layout
    /// below (issue #84). No soft-wrap micro-indicator here:
    /// a custom-labelled text wider than its frame is what
    /// the accessibility audit flags as clipped (verified by
    /// bisection) — wrap state lives in Settings.
    private var statusLine: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if vimUI.isEnabled {
                    VimModeIndicatorView(
                        indicatorText: vimUI.modeIndicatorText,
                        showcmdText: vimUI.showcmdText,
                        searchCountText: vimUI.searchCountText,
                        modeColor: vimModeColor)
                }
                if let document = model.selectedDocument {
                    HStack(spacing: 5) {
                        if document.isDirty {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        }
                        Text(document.displayName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .accessibilityLabel("Current file path: \(document.path)")
                        if case .remote(_, let hostName) = document.origin {
                            Label(hostName, systemImage: "server.rack")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                if let branchName = sourceControl.currentBranch?.name {
                    Label(branchName, systemImage: "arrow.triangle.branch")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityLabel("Branch \(branchName)")
                }
                if !taskRunner.problems.isEmpty {
                    Button {
                        onShowProblems()
                    } label: {
                        Label("\(taskRunner.problems.count) problems",
                              systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.orange)
                    .accessibilityLabel("\(taskRunner.problems.count) problems from the last task run. Show run panel.")
                    .accessibilityIdentifier("statusBar.problems")
                }
                Spacer(minLength: 8)
                Text("Ln \(model.cursorLine), Col \(model.cursorColumn)")
                    .font(.caption.monospaced())
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 26)
            .background(panelBackground)
        }
    }

    /// Two-row status bar at accessibility Dynamic Type sizes
    /// (issue #84): the old single-row bar truncated the path
    /// and squeezed the Vim/cursor/mode items at larger sizes
    /// (the audit's clipped element). The path gets its own
    /// wrapping row; cursor and layout mode share the second
    /// row, which always fits because its items are short.
    @ViewBuilder
    private func accessibilityStatusBar(mode: AdaptiveLayoutMode) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                if vimUI.isEnabled {
                    VimModeIndicatorView(
                        indicatorText: vimUI.modeIndicatorText,
                        showcmdText: vimUI.showcmdText,
                        searchCountText: vimUI.searchCountText,
                        modeColor: vimModeColor)
                }
                if let document = model.selectedDocument {
                    Text(document.path)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Current file path: \(document.path)")
                    if case .remote(_, let hostName) = document.origin {
                        Label(hostName, systemImage: "server.rack")
                            .foregroundStyle(.secondary)
                    }
                    if document.isDirty {
                        Text("Edited").foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 14) {
                if !taskRunner.problems.isEmpty {
                    Button {
                        onShowProblems()
                    } label: {
                        Label("\(taskRunner.problems.count) problems",
                              systemImage: "exclamationmark.circle")
                    }
                    .accessibilityLabel("\(taskRunner.problems.count) problems from the last task run. Show run panel.")
                    .accessibilityIdentifier("statusBar.problems")
                }
                Spacer()
                Text("Ln \(model.cursorLine), Col \(model.cursorColumn)")
                Text(mode.rawValue)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.05))
    }
}

// MARK: - Previews (issue #261)

/// Preview host with the default models (no branch/problems
/// fixtures — the gated snapshot suite drives those). Quick
/// visual checks via the Xcode MCP preview tool; see
/// docs/testing.md.
private struct EditorStatusBarPreview: View {
    @StateObject private var model = EditorWindowModel()
    @StateObject private var vimUI = VimUIState(
        defaults: UserDefaults(suiteName: "kestrel.preview.statusbar") ?? .standard)
    @StateObject private var sourceControl = SourceControlModel()
    @StateObject private var taskRunner = TaskRunViewModel()
    var isLightTheme: Bool

    var body: some View {
        EditorStatusBarView(
            mode: .regular,
            model: model,
            vimUI: vimUI,
            sourceControl: sourceControl,
            taskRunner: taskRunner,
            panelBackground: SidebarChrome.panelBackground(
                isLightTheme: isLightTheme, increasedContrast: false),
            vimModeColor: Color(editorRGBA: EditorFrameBuilder.Theme.kestrelNight
                .vimPalette.color(for: .normal)),
            onShowProblems: {})
    }
}

#Preview("820pt · dark", traits: .fixedLayout(width: 820, height: 32)) {
    EditorStatusBarPreview(isLightTheme: false)
        .environment(\.colorScheme, .dark)
}

#Preview("1180pt · light · accessibility", traits: .fixedLayout(width: 1180, height: 96)) {
    EditorStatusBarPreview(isLightTheme: true)
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .accessibility1)
}
