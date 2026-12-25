import SwiftUI

/// Bottom terminal pane (issue #192): a remote-host interactive shell
/// rendered from `KestrelTerminal`'s styled grid. The pane owns no
/// connection state — `RemoteTerminalModel` does — and only computes
/// the grid size from its geometry (resize propagates to the host PTY
/// through `pty_resize`) and presents the honest status/error states
/// (including "host daemon too old" for an older `kestrel-remote`).
struct TerminalPaneView: View {
    @ObservedObject var model: RemoteTerminalModel
    var theme: EditorFrameBuilder.Theme
    var isLight: Bool
    var fontFamily: EditorFontFamily
    var fontSize: Double?
    var onRestart: () -> Void
    var onClose: () -> Void

    private var font: UIFont {
        if let fontSize {
            return fontFamily.uiFont(size: CGFloat(fontSize))
        }
        return fontFamily.scaledUIFont()
    }

    private var palette: TerminalPalette {
        TerminalPalette(theme: theme, isLight: isLight)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            GeometryReader { geometry in
                let metrics = TerminalMetrics(font: font)
                let cols = metrics.columns(forWidth: geometry.size.width)
                let rows = metrics.rows(forHeight: geometry.size.height)
                ZStack {
                    TerminalCanvas(
                        model: model,
                        palette: palette,
                        font: font,
                        revision: model.revision)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Terminal output")
                        .accessibilityIdentifier("terminal.output")
                    placeholder
                }
                .onAppear {
                    model.resize(cols: cols, rows: rows)
                }
                .onChange(of: cols) { _, newCols in
                    model.resize(cols: newCols, rows: rows)
                }
                .onChange(of: rows) { _, newRows in
                    model.resize(cols: cols, rows: newRows)
                }
            }
        }
        .background(Color(editorRGBA: theme.background))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Terminal")
        .accessibilityIdentifier("terminalPane")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Terminal")
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .accessibilityIdentifier("terminal.status")
            }
            Spacer()
            Button {
                onRestart()
            } label: {
                Label("Restart Shell", systemImage: "arrow.clockwise")
            }
            .accessibilityLabel("Restart remote shell")
            .accessibilityIdentifier("terminal.restart")
            Button {
                onClose()
            } label: {
                Label("Hide terminal", systemImage: "xmark")
            }
            .accessibilityLabel("Hide terminal")
            .accessibilityIdentifier("terminal.close")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(red: 0x1e / 255, green: 0x1e / 255, blue: 0x2a / 255))
        .foregroundStyle(.white)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    private var iconColor: Color {
        switch model.state {
        case .running:
            return .green
        case .unavailable:
            return .red
        default:
            return .secondary
        }
    }

    private var subtitle: String {
        switch model.state {
        case .idle:
            return "No remote host connected"
        case .connecting(let host):
            return "Opening shell on \(host)…"
        case .running(let host, let cwd):
            if let cwd, !cwd.isEmpty { return "\(host) · \(cwd)" }
            return host
        case .exited(let code):
            return "Shell exited with status \(code)"
        case .unavailable(let host, _):
            return "Unavailable on \(host)"
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        switch model.state {
        case .idle:
            message(
                title: "Terminal runs on a remote host",
                systemImage: "network",
                detail: "Connect to a host in Remote Hosts (or open a remote workspace), then return here to open an interactive shell over the daemon.")
        case .connecting(let host):
            VStack(spacing: 8) {
                ProgressView()
                Text("Opening shell on \(host)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .accessibilityIdentifier("terminal.statusMessage")
        case .unavailable(_, let messageText):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text(messageText)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("terminal.statusMessage")
                Button("Retry") { onRestart() }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("terminal.retry")
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.black.opacity(0.35)))
            .padding(20)
        case .running, .exited:
            EmptyView()
        }
    }

    private func message(title: String, systemImage: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
        }
        .padding(24)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("terminal.statusMessage")
    }
}
