import SwiftUI

/// Debug tab of the bottom run panel (issue #194, phase 2): live session
/// status, thread picker, call stack (tap a frame to select it and open
/// its host file), watch expressions, scope variables with lazy expansion,
/// and a debug console fed by DAP `output` events plus adapter stderr,
/// with a REPL evaluate input.
struct DebugPanelView: View {
    @ObservedObject var model: DebugWorkspaceModel
    var onJumpToLocation: (DebugLocation) -> Void

    @State private var expandedScopes: Set<String> = []
    @State private var expandedVariables: Set<Int> = []
    @State private var watchInput = ""
    @State private var consoleInput = ""
    @State private var editingBreakpoint: BreakpointSelection?

    private struct BreakpointSelection: Identifiable, Equatable {
        var path: String
        var line: Int
        var id: String { "\(path):\(line)" }
    }

    var body: some View {
        Group {
            if let session = model.session {
                sessionContent(session)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ScrollView {
                        breakpointsSection()
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 180)
                    Divider()
                    ContentUnavailableView(
                        "Not Debugging",
                        systemImage: "ladybug",
                        description: Text(
                            "Start debugging from the Run menu (or ⌘⇧P → Start Debugging). Toggle breakpoints with ⌥⌘B or by tapping the gutter."))
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .sheet(item: $editingBreakpoint) { target in
            if let spec = model.breakpointSpec(forPath: target.path, line: target.line) {
                BreakpointEditSheet(
                    model: model, path: target.path, line: target.line, spec: spec)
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
                    .layoutPriority(1)
                    .accessibilityIdentifier("debug.panel.status")
                Spacer(minLength: 6)
                if !session.threads.isEmpty {
                    threadPicker(session)
                }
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
            if let info = session.exceptionInfo {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(exceptionSummary(info))
                        .font(.caption)
                        .lineLimit(2)
                        .accessibilityIdentifier("debug.panel.exception")
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
            }
            Divider()
            HStack(spacing: 0) {
                leftColumn(session)
                    .frame(width: 300)
                Divider()
                rightColumn(session)
            }
        }
    }

    private func exceptionSummary(_ info: DAPExceptionInfo) -> String {
        if let detail = info.detailMessage, !detail.isEmpty { return detail }
        return info.description ?? info.exceptionID
    }

    // MARK: - Left column: threads, stack, watches

    private func leftColumn(_ session: RemoteDapSession) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                breakpointsSection()
                callStackSection(session)
                watchSection(session)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Breakpoints list + edit (phase 3)

    private func breakpointsSection() -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("Breakpoints (\(model.breakpointRows.count))")
            if let notice = model.breakpointCapabilityNotice {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("debug.breakpoint.capabilityNotice")
            }
            if model.breakpointRows.isEmpty {
                Text("Tap the gutter or press ⌥⌘B to add a breakpoint.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(model.breakpointRows) { row in
                    breakpointRow(row)
                }
            }
        }
    }

    private func breakpointRow(_ row: DebugWorkspaceModel.BreakpointRow) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
                .padding(.top, 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(ShortHostPath.name(row.path)):\(row.spec.line)")
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                Text(breakpointSummary(row.spec))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(row.spec.hasDetails ? .secondary : .tertiary)
                    .lineLimit(2)
            }
            Spacer(minLength: 2)
            Button {
                editingBreakpoint = BreakpointSelection(path: row.path, line: row.spec.line)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                "Edit breakpoint \(ShortHostPath.name(row.path)) line \(row.spec.line)")
            .accessibilityIdentifier("debug.breakpoint.edit")
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(breakpointAccessibilityLabel(row))
        .accessibilityIdentifier("debug.breakpoint")
    }

    private func breakpointSummary(_ spec: BreakpointSpec) -> String {
        var parts: [String] = []
        if let condition = spec.condition { parts.append("if \(condition)") }
        if let hitCount = spec.hitCount { parts.append("hits \(hitCount)") }
        if let logMessage = spec.logMessage { parts.append("log: \(logMessage)") }
        return parts.isEmpty ? "always" : parts.joined(separator: " · ")
    }

    private func breakpointAccessibilityLabel(
        _ row: DebugWorkspaceModel.BreakpointRow
    ) -> String {
        let name = ShortHostPath.name(row.path)
        let summary = breakpointSummary(row.spec)
        if summary == "always" { return "Breakpoint \(name) line \(row.spec.line)" }
        return "Breakpoint \(name) line \(row.spec.line), \(summary)"
    }

    private func threadPicker(_ session: RemoteDapSession) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Picker(
                "Thread",
                selection: Binding<Int>(
                    get: {
                        session.selectedThreadID ?? session.threads.first?.id ?? 0
                    },
                    set: { threadID in
                        Task { await model.selectThread(threadID) }
                    })
            ) {
                ForEach(session.threads) { thread in
                    Text(thread.name).tag(thread.id)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .font(.caption)
            .disabled(!session.isStopped || session.threads.count < 2)
            .accessibilityLabel("Debugger thread")
            .accessibilityIdentifier("debug.threadPicker")
            if session.threads.count > 1 {
                Text("\(session.threads.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func callStackSection(_ session: RemoteDapSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("Call Stack (\(session.stackFrames.count))")
            if session.stackFrames.isEmpty {
                Text(emptyDescription(for: model.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(session.stackFrames.enumerated()), id: \.element.id) { index, frame in
                    frameRow(index: index, frame: frame, session: session)
                }
            }
        }
    }

    private func frameRow(
        index: Int, frame: DAPStackFrame, session: RemoteDapSession
    ) -> some View {
        let location = resolvedLocation(for: frame, session: session)
        let selected = session.selectedFrameID == frame.id
            || (session.selectedFrameID == nil && index == 0)
        return Button {
            Task { await model.selectFrame(frame.id) }
            if let location { onJumpToLocation(location) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selected ? "arrow.right.circle.fill" : "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(frame.name)
                        .font(.system(.caption, design: .monospaced).weight(selected ? .semibold : .regular))
                    if let location {
                        Text("\(ShortHostPath.name(location.path)):\(location.line)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Color.accentColor.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(frameAccessibilityLabel(index: index, frame: frame, location: location))
        .accessibilityValue(selected ? "selected" : "")
        .accessibilityHint(location == nil ? "Selects this frame" : "Selects this frame and opens the file on the remote host at that line")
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

    private func watchSection(_ session: RemoteDapSession) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("Watches (\(session.watches.count))")
            if session.watches.isEmpty {
                Text("Add an expression to watch it while stopped.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(session.watches) { watch in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(watch.expression)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if watch.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Text(watch.displayValue)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(
                                    watch.error == nil ? Color.secondary : Color.orange)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        Button {
                            model.removeWatch(watch.expression)
                        } label: {
                            Image(systemName: "xmark.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove watch \(watch.expression)")
                        .accessibilityIdentifier("debug.watch.remove")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(watchAccessibilityLabel(watch))
                    .accessibilityIdentifier("debug.watch")
                }
            }
            HStack(spacing: 4) {
                TextField("Add watch expression", text: $watchInput)
                    .textFieldStyle(.plain)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { submitWatch(session) }
                    .accessibilityIdentifier("debug.watch.input")
                Button {
                    submitWatch(session)
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .buttonStyle(.plain)
                .disabled(trimmed(watchInput).isEmpty)
                .accessibilityLabel("Add watch expression")
                .accessibilityIdentifier("debug.watch.add")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func watchAccessibilityLabel(_ watch: DAPWatch) -> String {
        if watch.isLoading { return "Watch \(watch.expression), evaluating" }
        return "Watch \(watch.expression) equals \(watch.displayValue)"
    }

    private func submitWatch(_ session: RemoteDapSession) {
        let expression = trimmed(watchInput)
        guard !expression.isEmpty else { return }
        model.addWatch(expression)
        watchInput = ""
    }

    // MARK: - Right column: variables + console

    private func rightColumn(_ session: RemoteDapSession) -> some View {
        HStack(spacing: 0) {
            variablesPane(session)
                .frame(width: 200)
            Divider()
            consoleSection(session)
        }
    }

    private func variablesPane(_ session: RemoteDapSession) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                sectionTitle("Variables")
                if session.scopes.isEmpty {
                    Text(emptyDescription(for: model.state))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(session.scopes) { scope in
                        scopeView(scope, session: session)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .frame(maxHeight: .infinity)
    }

    private func consoleSection(_ session: RemoteDapSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                sectionTitle("Console")
                Spacer()
                Button {
                    model.clearConsole()
                } label: {
                    Label("Clear", systemImage: "clear.fill")
                        .labelStyle(.iconOnly)
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .disabled(session.consoleLines.isEmpty)
                .accessibilityLabel("Clear debug console")
                .accessibilityIdentifier("debug.console.clear")
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
            .padding(.bottom, 1)
            HStack(spacing: 4) {
                TextField("Evaluate expression…", text: $consoleInput)
                    .textFieldStyle(.plain)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { submitConsole(session) }
                    .disabled(!session.canEvaluate)
                    .accessibilityIdentifier("debug.console.input")
                Button {
                    submitConsole(session)
                } label: {
                    Image(systemName: "return")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .disabled(trimmed(consoleInput).isEmpty || !session.canEvaluate)
                .accessibilityLabel("Evaluate console expression")
                .accessibilityIdentifier("debug.console.evaluate")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
            .padding(.horizontal, 8)
            .padding(.bottom, 2)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(session.consoleLines) { line in
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(consoleColor(line.stream))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .id(line.id)
                                .accessibilityIdentifier("debug.console.line")
                        }
                        if session.consoleLines.isEmpty {
                            Text("Adapter and debuggee output appears here.")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 1)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: session.consoleLines.count) { _, _ in
                    if let last = session.consoleLines.last {
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            .accessibilityLabel("Debug console")
            .accessibilityIdentifier("debug.console")
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func consoleColor(_ stream: DAPConsoleStream) -> Color {
        switch stream {
        case .stdout: return .primary
        case .stderr: return .orange
        case .console: return .secondary
        case .adapter: return .purple
        }
    }

    private func submitConsole(_ session: RemoteDapSession) {
        let expression = trimmed(consoleInput)
        guard !expression.isEmpty else { return }
        consoleInput = ""
        Task { _ = await model.evaluateConsole(expression) }
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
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
        .padding(.vertical, 0)
    }
}

/// Sheet for editing one breakpoint's DAP options (phase 3): condition,
/// hit count (`hitCondition`) and log message (log point). Shows which
/// options the live adapter cannot honor; values are still saved for
/// adapters that can (they are just not sent to the current one).
private struct BreakpointEditSheet: View {
    @ObservedObject var model: DebugWorkspaceModel
    let path: String
    let line: Int
    @Environment(\.dismiss) private var dismiss
    @State private var condition: String
    @State private var hitCount: String
    @State private var logMessage: String

    init(model: DebugWorkspaceModel, path: String, line: Int, spec: BreakpointSpec) {
        self.model = model
        self.path = path
        self.line = line
        _condition = State(initialValue: spec.condition ?? "")
        _hitCount = State(initialValue: spec.hitCount ?? "")
        _logMessage = State(initialValue: spec.logMessage ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Location", value: "\(ShortHostPath.name(path)):\(line)")
                        .accessibilityIdentifier("breakpoint.edit.location")
                    TextField("Condition (e.g. count > 3)", text: $condition)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("breakpoint.condition.input")
                    TextField("Hit count (e.g. 3 or >= 5)", text: $hitCount)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("breakpoint.hitCount.input")
                    TextField("Log message (log point; doesn't stop)", text: $logMessage)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityIdentifier("breakpoint.logMessage.input")
                } header: {
                    Text("Breakpoint Options")
                } footer: {
                    Text(
                        "A condition stops only when the expression is true; a hit count stops after that many hits; a log message prints instead of stopping (log point).")
                        .font(.caption2)
                }
                if let capabilities = model.session?.capabilities {
                    let missing = missingCapabilities(capabilities)
                    if !missing.isEmpty {
                        Section {
                            Label(
                                "This adapter doesn't support \(missing.joined(separator: ", ")). These values are saved but won't be sent to it.",
                                systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("breakpoint.edit.capabilityNotice")
                        }
                    }
                }
                Section {
                    Button("Remove Breakpoint", role: .destructive) {
                        model.toggleBreakpoint(path: path, line: line)
                        dismiss()
                    }
                    .accessibilityIdentifier("breakpoint.remove")
                }
            }
            .navigationTitle("Edit Breakpoint")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("breakpoint.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.updateBreakpoint(
                            path: path, line: line,
                            condition: condition, hitCount: hitCount,
                            logMessage: logMessage)
                        dismiss()
                    }
                    .accessibilityIdentifier("breakpoint.save")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("breakpoint.editSheet")
    }

    private func missingCapabilities(_ caps: DAPCapabilities) -> [String] {
        var missing: [String] = []
        if BreakpointSpec.normalized(condition) != nil, !caps.supportsConditionalBreakpoints {
            missing.append("conditional breakpoints")
        }
        if BreakpointSpec.normalized(hitCount) != nil, !caps.supportsHitConditionalBreakpoints {
            missing.append("hit-count conditions")
        }
        if BreakpointSpec.normalized(logMessage) != nil, !caps.supportsLogPoints {
            missing.append("log points")
        }
        return missing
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
