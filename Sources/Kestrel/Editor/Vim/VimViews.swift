import SwiftUI

extension Color {
    /// A wire-packed `0xRRGGBBAA` editor colour (issue #45).
    init(editorRGBA rgba: UInt32) {
        self.init(
            red: Double((rgba >> 24) & 0xFF) / 255,
            green: Double((rgba >> 16) & 0xFF) / 255,
            blue: Double((rgba >> 8) & 0xFF) / 255,
            opacity: Double(rgba & 0xFF) / 255)
    }
}

/// Which-Key popup (issue #16): the next-key choices for the
/// pending leader prefix, groups first (core-kit sorted), shown
/// after the core's delay. Tapping a row feeds that key to the
/// engine; Esc (or any resolving key) dismisses it via the
/// snapshot, so the popup cannot outlive the prefix.
public struct VimWhichKeyPopupView: View {
    public var hints: [VimWhichKeyHint]
    public var onChoice: (VimWhichKeyHint) -> Void
    /// Surface colours (issue #45): the shipped dark values by
    /// default; the window passes the light theme's under the
    /// light editor theme.
    public var backgroundColor: Color
    public var borderColor: Color

    public init(
        hints: [VimWhichKeyHint],
        backgroundColor: Color = Color(red: 0x1e / 255, green: 0x1f / 255, blue: 0x29 / 255),
        borderColor: Color = Color.white.opacity(0.14),
        onChoice: @escaping (VimWhichKeyHint) -> Void
    ) {
        self.hints = hints
        self.backgroundColor = backgroundColor
        self.borderColor = borderColor
        self.onChoice = onChoice
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Which-Key")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 2)
            ForEach(Array(hints.enumerated()), id: \.offset) { _, hint in
                Button {
                    onChoice(hint)
                } label: {
                    HStack(spacing: 10) {
                        Text(hint.nextKey.isEmpty ? "·" : hint.nextKey)
                            .font(.system(.body, design: .monospaced).weight(.semibold))
                            .frame(minWidth: 44, alignment: .leading)
                        Text(hint.description)
                            .font(.body)
                            .foregroundStyle(.primary)
                        if hint.isGroup {
                            Text("group")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .accessibilityLabel("\(hint.nextKey) — \(hint.description)")
                .accessibilityHint(
                    hint.isGroup ? "Shows the next keys in this group" : "Runs \(hint.keysDisplay)")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(backgroundColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(borderColor, lineWidth: 1)))
        .frame(maxWidth: 340, alignment: .leading)
        .shadow(color: .black.opacity(0.4), radius: 12, x: 0, y: 4)
        .accessibilityLabel("Which-Key hints. Press a key or tap a choice.")
    }
}

/// The ex/search command line at the bottom of the editor
/// (`:wq`, `/pattern`): display only — the core owns the buffer
/// and keys keep flowing to the editor view, which feeds them to
/// the engine (Up/Down history and Tab completion included).
public struct VimExLineView: View {
    public var displayText: String
    /// Bar surface (issue #45); the shipped translucent white by
    /// default, translucent black under the light theme.
    public var backgroundColor: Color

    public init(
        displayText: String,
        backgroundColor: Color = Color.white.opacity(0.07)
    ) {
        self.displayText = displayText
        self.backgroundColor = backgroundColor
    }

    public var body: some View {
        HStack(spacing: 8) {
            Text(displayText)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Enter ↵ · Esc cancels")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(backgroundColor)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Command line: \(displayText)")
        .accessibilityHint("Type to edit the command. Return runs it, Escape cancels.")
    }
}

/// Small output list for engine messages and listings
/// (`:registers`, `:history`, `E486: Pattern not found`, …).
public struct VimOutputPanelView: View {
    public var title: String
    public var lines: [String]
    public var onDismiss: () -> Void
    /// Panel surface (issue #45), as in `VimExLineView`.
    public var backgroundColor: Color

    public init(
        title: String, lines: [String],
        backgroundColor: Color = Color.white.opacity(0.07),
        onDismiss: @escaping () -> Void
    ) {
        self.title = title
        self.lines = lines
        self.backgroundColor = backgroundColor
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("vimOutputPanel.title")
                Spacer()
                Button(role: .cancel, action: onDismiss) {
                    Image(systemName: "xmark")
                }
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("Dismiss \(title) output")
                .accessibilityIdentifier("vimOutputPanel.close")
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line.isEmpty ? " " : line)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("vimOutputPanel.line.\(index)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 180)
        }
        .background(backgroundColor)
        // Keep the panel label from shadowing its children's
        // identities (issue #82) so the title, rows and dismiss
        // button stay individually addressable for assistive tech
        // and UI tests.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title): \(lines.joined(separator: ", "))")
        .accessibilityIdentifier("vimOutputPanel")
    }
}

/// Status-bar mode indicator + `showcmd` (issue #16), plus the
/// search match count (issue #51). Renders nothing when
/// Vim/`showmode` is off.
public struct VimModeIndicatorView: View {
    public var indicatorText: String
    public var showcmdText: String
    /// Search match position (`1 of 12`); empty hides it.
    public var searchCountText: String
    /// Mode colour (issue #45): the theme palette colour for the
    /// current mode; nil keeps the default primary colour.
    public var modeColor: Color?

    public init(
        indicatorText: String, showcmdText: String,
        searchCountText: String = "", modeColor: Color? = nil
    ) {
        self.indicatorText = indicatorText
        self.showcmdText = showcmdText
        self.searchCountText = searchCountText
        self.modeColor = modeColor
    }

    public var body: some View {
        HStack(spacing: 10) {
            if !indicatorText.isEmpty {
                // Mode pill (desktop-chrome pass): the lualine/
                // Zed-style filled chip — theme mode colour as
                // the fill, dark text on top. Without a colour
                // (callers that pass none) it degrades to a
                // neutral translucent chip with primary text.
                Text(indicatorText)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(modeColor ?? Color.secondary.opacity(0.35)))
                    .foregroundStyle(modeColor == nil ? Color.primary : Color.black.opacity(0.75))
                    .accessibilityLabel(indicatorText)
            }
            if !showcmdText.isEmpty {
                Text(showcmdText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Pending keys: \(showcmdText)")
            }
            if !searchCountText.isEmpty {
                Text(searchCountText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Search match \(searchCountText)")
            }
        }
        // Issue #84: keep the indicator at its intrinsic size in
        // the status bar — at larger Dynamic Type sizes the
        // neighbouring path used to squeeze (clip) this text.
        .fixedSize(horizontal: true, vertical: true)
    }
}
