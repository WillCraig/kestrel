import SwiftUI

/// Debug tab of the bottom run panel (issue #194): live session status,
/// call stack (tap a frame to open its host file), and scope variables
/// with lazy expansion through `variablesReference`.
struct DebugPanelView: View {
    @ObservedObject var model: DebugWorkspaceModel
    var onJumpToLocation: (DebugLocation) -> Void

    @State private var expandedScopes: Set<String> = []
    @State private var expandedVariables: Set<Int> = []

    var body: some View {
        Group {
            if let session = model.session {
                sessionContent(session)
            } else {
                ContentUnavailableView(
                    "Not Debugging",
                    systemImage: "ladybug",
                    description: Text(
                        "Start debugging from the Run menu (or ⌘⇧P → Start Debugging). Toggle breakpoints with ⌥⌘B or by tapping the gutter."))
                    .frame(maxHeight: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("debug.panel")
    }

    private func sessionContent(_ session: RemoteDapSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "ladybug.fill")
                    .foregroundStyle(Color.red)
                    .accessibilityHidden(true)
                Text(model.statusText)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .accessibilityIdentifier("debug.panel.status")
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            if let notice = model.notice {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        model.clearNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss debugger message")
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
                .accessibilityIdentifier("debug.panel.notice")
            }
            Divider()
            if session.stackFrames.isEmpty && session.scopes.isEmpty {
                ContentUnavailableView(
                    "No Stopped Thread",
                    systemImage: "pause.circle",
                    description: Text(emptyDescription(for: model.state)))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !session.stackFrames.isEmpty {
                            sectionTitle("Call Stack (\(session.stackFrames.count))")
                            ForEach(Array(session.stackFrames.enumerated()), id: \.element.id) { index, frame in
                                frameRow(index: index, frame: frame, session: session)
                            }
                        }
                        if !session.scopes.isEmpty {
                            sectionTitle("Variables")
                            ForEach(session.scopes) { scope in
                                scopeView(scope, session: session)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private func emptyDescription(for state: DAPSessionState) -> String {
        switch state {
        case .launching:
            return "Starting the debug adapter on the remote host…"
        case .running:
            return "The program is running. Pause or hit a breakpoint to inspect state."
        case .terminated:
            return "The debug session ended."
        case .failed(let message):
            return message
        default:
            return "Stopped with no stack frames reported."
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
    }

    private func frameRow(
        index: Int, frame: DAPStackFrame, session: RemoteDapSession
    ) -> some View {
        let location = resolvedLocation(for: frame, session: session)
        return Button {
            if let location { onJumpToLocation(location) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(index == 0 ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(frame.name)
                        .font(.system(.caption, design: .monospaced).weight(index == 0 ? .semibold : .regular))
                    if let location {
                        Text("\(ShortHostPath.name(location.path)):\(location.line)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(location == nil)
        .accessibilityLabel(frameAccessibilityLabel(index: index, frame: frame, location: location))
        .accessibilityHint(location == nil ? "" : "Opens the file on the remote host at that line")
        .accessibilityIdentifier("debug.frame")
    }

    private func frameAccessibilityLabel(
        index: Int, frame: DAPStackFrame, location: DebugLocation?
    ) -> String {
        var label = "Frame \(index + 1): \(frame.name)"
        if let location {
            label += ", \(ShortHostPath.name(location.path)) line \(location.line)"
        }
        return label
    }

    private func resolvedLocation(
        for frame: DAPStackFrame, session: RemoteDapSession
    ) -> DebugLocation? {
        let candidate = frame.source?.path ?? frame.source?.name
        guard let candidate,
              let path = DebugHostPathResolver.resolve(
                  path: candidate, workspaceRoot: session.workspaceRoot) else { return nil }
        return DebugLocation(path: path, line: frame.line, column: frame.column)
    }

    private func scopeView(_ scope: DAPScope, session: RemoteDapSession) -> some View {
        let binding = Binding<Bool>(
            get: { expandedScopes.contains(scope.id) },
            set: { expanded in
                if expanded {
                    expandedScopes.insert(scope.id)
                    if session.variablesByReference[scope.variablesReference] == nil {
                        Task { await model.expandVariables(reference: scope.variablesReference) }
                    }
                } else {
                    expandedScopes.remove(scope.id)
                }
            })
        return DisclosureGroup(isExpanded: binding) {
            if let variables = session.variablesByReference[scope.variablesReference] {
                if variables.isEmpty {
                    Text("No variables")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 8)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(variables.enumerated()), id: \.offset) { _, variable in
                            DebugVariableRow(
                                model: model,
                                variable: variable,
                                depth: 1,
                                expanded: $expandedVariables)
                        }
                    }
                    .padding(.leading, 8)
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView()
                    Text("Loading…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 8)
                .task { await model.expandVariables(reference: scope.variablesReference) }
            }
        } label: {
            HStack(spacing: 6) {
                Text(scope.name)
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                if scope.expensive {
                    Text("expensive")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .accessibilityLabel("Scope \(scope.name)")
            .accessibilityIdentifier("debug.scope")
        }
        .padding(.vertical, 2)
    }
}

/// One variable row, expandable through its `variablesReference` (loaded
/// lazily by the model). Recursion is capped so a cyclic/malicious
/// reference chain cannot build an unbounded view tree.
private struct DebugVariableRow: View {
    @ObservedObject var model: DebugWorkspaceModel
    var variable: DAPVariable
    var depth: Int
    @Binding var expanded: Set<Int>

    private static let maxDepth = 4

    var body: some View {
        if variable.hasChildren, depth <= Self.maxDepth {
            DisclosureGroup(isExpanded: expansionBinding) {
                children
            } label: {
                label
            }
        } else {
            label
        }
    }

    private var expansionBinding: Binding<Bool> {
        Binding(
            get: { expanded.contains(variable.variablesReference) },
            set: { isExpanded in
                let reference = variable.variablesReference
                if isExpanded {
                    expanded.insert(reference)
                    if model.session?.variablesByReference[reference] == nil {
                        Task { await model.expandVariables(reference: reference) }
                    }
                } else {
                    expanded.remove(reference)
                }
            })
    }

    @ViewBuilder
    private var children: some View {
        if let values = model.session?.variablesByReference[variable.variablesReference] {
            if values.isEmpty {
                Text("No nested variables")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(values.enumerated()), id: \.offset) { _, child in
                        DebugVariableRow(
                            model: model,
                            variable: child,
                            depth: depth + 1,
                            expanded: $expanded)
                    }
                }
                .padding(.leading, 8)
            }
        } else {
            HStack(spacing: 6) {
                ProgressView()
                Text("Loading…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 8)
            .task { await model.expandVariables(reference: variable.variablesReference) }
        }
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(variable.name)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
            Text("=")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(variable.value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if let type = variable.type, !type.isEmpty {
                Text(type)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, CGFloat(max(0, depth - 1) * 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(variable.name) equals \(variable.value)")
        .accessibilityIdentifier("debug.variable")
    }
}

/// Short display name for a host path in debugger rows.
enum ShortHostPath {
    static func name(_ path: String) -> String {
        let base = (path as NSString).lastPathComponent
        return base.isEmpty ? path : base
    }
}
