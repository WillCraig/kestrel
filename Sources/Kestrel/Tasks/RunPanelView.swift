import SwiftUI

/// Bottom run panel (issue #25): streamed task output on one tab,
/// parsed problems on the other. Tapping a located problem jumps
/// the editor caret to it via `onJumpToProblem`.
struct RunPanelView: View {
    @ObservedObject var runner: TaskRunViewModel
    /// Remote hosts available to run on (from `RemoteHostStore`).
    var hosts: [RemoteHost]
    @Binding var selectedHostID: UUID?
    /// Remote workspace folder tasks run in (`$ROOT`); bound to
    /// app storage by the window so it persists across launches.
    @Binding var remoteFolder: String
    var onJumpToProblem: (TaskProblem) -> Void
    /// Active debug session model for the Debug tab (issue #194).
    @ObservedObject var debug: DebugWorkspaceModel
    var onJumpToDebugLocation: (DebugLocation) -> Void
    var onClose: () -> Void
    /// Opens Remote Hosts settings (shown when no host exists).
    var onConfigureHosts: () -> Void

    @State private var selectedTab: PanelTab = .output
    /// Flat problem indices whose stack-trace view is expanded
    /// (issue #47).
    @State private var expandedTraces: Set<Int> = []

    private enum PanelTab: String, CaseIterable {
        case output = "Output"
        case problems = "Problems"
        case debug = "Debug"
    }

    init(
        runner: TaskRunViewModel,
        hosts: [RemoteHost],
        selectedHostID: Binding<UUID?>,
        remoteFolder: Binding<String>,
        debug: DebugWorkspaceModel,
        onJumpToProblem: @escaping (TaskProblem) -> Void,
        onJumpToDebugLocation: @escaping (DebugLocation) -> Void,
        onClose: @escaping () -> Void,
        onConfigureHosts: @escaping () -> Void
    ) {
        self.runner = runner
        self.hosts = hosts
        _selectedHostID = selectedHostID
        _remoteFolder = remoteFolder
        self.debug = debug
        self.onJumpToProblem = onJumpToProblem
        self.onJumpToDebugLocation = onJumpToDebugLocation
        self.onClose = onClose
        self.onConfigureHosts = onConfigureHosts
    }

    private var selectedHost: RemoteHost? {
        hosts.first { $0.id == selectedHostID } ?? hosts.first
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Picker("Run panel", selection: $selectedTab) {
                Text("Output").tag(PanelTab.output)
                Text("Problems (\(runner.problems.count))").tag(PanelTab.problems)
                Text("Debug").tag(PanelTab.debug)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .accessibilityLabel("Run panel tab")

            tabContent
            Divider()
            footer
        }
        .background(Color(red: 0x1e / 255, green: 0x1e / 255, blue: 0x2a / 255))
        // Contain: without it, this label/identifier overwrite
        // every child's in the AX tree (issue #82) — Clear, Hide
        // panel, and the tab picker all reported as "Run panel".
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Run panel")
        .accessibilityIdentifier("runPanel")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: runner.isRunning ? "play.circle.fill" : "terminal")
                .foregroundStyle(runner.isRunning ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(runner.currentLabel ?? "No task run yet")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let status = runner.statusText {
                    Text(status)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if runner.isRunning {
                Button {
                    runner.cancel()
                } label: {
                    Label("Cancel", systemImage: "stop.fill")
                }
                .accessibilityLabel("Cancel running task")
                .accessibilityIdentifier("runPanel.cancel")
            }
            Button {
                runner.clear()
            } label: {
                Label("Clear", systemImage: "clear.fill")
            }
            .disabled(runner.isRunning)
            .accessibilityLabel("Clear run output")
            .accessibilityIdentifier("runPanel.clear")
            Button {
                onClose()
            } label: {
                Label("Hide panel", systemImage: "xmark")
            }
            .accessibilityLabel("Hide run panel")
            .accessibilityIdentifier("runPanel.close")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .output:
            outputTab
        case .problems:
            problemsTab
        case .debug:
            DebugPanelView(model: debug, onJumpToLocation: onJumpToDebugLocation)
        }
    }

    private var outputTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(runner.outputLines) { line in
                        Text(line.text.isEmpty ? " " : line.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(line.stream == .stderr ? Color.orange : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .id(line.id)
                    }
                    ForEach(Array(runner.partialLines.enumerated()), id: \.offset) { _, partial in
                        Text(partial.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(partial.stream == .stderr ? Color.orange : Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if runner.outputLines.isEmpty && runner.partialLines.isEmpty {
                        Text("Output appears here when a task runs. Use the Run menu (⌘R) or the command palette (⌘⇧P).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .onChange(of: runner.outputLines.count) { _, _ in
                if let last = runner.outputLines.last {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
        .accessibilityLabel("Task output")
        .accessibilityIdentifier("runPanel.output")
    }

    private var problemsTab: some View {
        Group {
            if runner.problems.isEmpty {
                ContentUnavailableView(
                    "No Problems",
                    systemImage: "checkmark.circle",
                    description: Text("Compiler and test errors from task runs appear here."))
                    .frame(maxHeight: .infinity)
            } else {
                // Grouped by file (issue #47): javac/Gradle output
                // interleaves files, so sections keep one file's
                // errors together; location-less problems last.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(RunProblemDisplay.sections(problems: runner.problems)) { section in
                            HStack(spacing: 6) {
                                Text(section.file ?? "No location")
                                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Text("\(section.problems.count)")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 6)
                            .padding(.bottom, 2)
                            .accessibilityLabel("\(section.file ?? "No location"), \(section.problems.count) problems")
                            ForEach(section.problems, id: \.index) { entry in
                                problemRow(index: entry.index, problem: entry.problem)
                            }
                        }
                    }
                }
            }
        }
        .accessibilityLabel("Problems")
        .accessibilityIdentifier("runPanel.problems")
        // A new run's problems reuse flat indices; never carry
        // expansions (or their absence) across runs (issue #47).
        .onChange(of: runner.problems.count) { _, _ in
            expandedTraces.removeAll()
        }
    }

    private func problemRow(index: Int, problem: TaskProblem) -> some View {
        let expanded = expandedTraces.contains(index)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: severitySymbol(problem.severity))
                    .foregroundStyle(severityColor(problem.severity))
                Button {
                    onJumpToProblem(problem)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(problem.message)
                            .font(.caption)
                            .multilineTextAlignment(.leading)
                        if let location = problem.locationText {
                            Text(location)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        } else if let code = problem.code {
                            Text(code)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!problem.hasLocation)
                .accessibilityLabel(problemAccessibilityLabel(problem))
                .accessibilityHint(problem.hasLocation ? "Opens the file at that location" : "")
                if !problem.stackFrames.isEmpty {
                    Button {
                        if expanded {
                            expandedTraces.remove(index)
                        } else {
                            expandedTraces.insert(index)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption2)
                            Text("Stack trace (\(problem.stackFrames.count))")
                                .font(.caption2)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded
                        ? "Hide stack trace, \(problem.stackFrames.count) frames"
                        : "Show stack trace, \(problem.stackFrames.count) frames")
                    .accessibilityIdentifier("runPanel.problems.traceToggle")
                } else if problem.hasLocation {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            if expanded {
                stackTraceView(frames: problem.stackFrames)
            }
            contextLinesView(context: problem.context)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    /// Tappable stack-trace frames (issue #47): each row jumps
    /// to its frame's file/line; framework frames are dimmed so
    /// the user's own frames stand out.
    private func stackTraceView(frames: [ProblemStackFrame]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(frames.enumerated()), id: \.offset) { position, frame in
                Button {
                    onJumpToProblem(RunProblemDisplay.problem(forFrame: frame))
                } label: {
                    HStack(spacing: 5) {
                        Text(frame.name.isEmpty ? frame.file : frame.name)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(frame.isFramework ? Color.secondary : Color.primary)
                            .lineLimit(1)
                        if !frame.name.isEmpty {
                            Text("(\(frame.file):\(frame.line))")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if frame.isFramework {
                            Text("framework")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(stackFrameAccessibilityLabel(frame, position: position))
                .accessibilityHint("Opens the file at that frame")
                .accessibilityIdentifier("runPanel.problems.stackFrame")
            }
        }
        .padding(.leading, 32)
        .accessibilityLabel("Stack trace, \(frames.count) frames")
    }

    private func stackFrameAccessibilityLabel(
        _ frame: ProblemStackFrame, position: Int
    ) -> String {
        var label = "Frame \(position + 1): "
        label += frame.name.isEmpty ? frame.file : "\(frame.name) in \(frame.file)"
        label += ", line \(frame.line)"
        if frame.isFramework { label += ", framework frame" }
        return label
    }

    /// The problem's captured context lines (rustc snippets,
    /// Python traceback source, …), capped for display.
    private func contextLinesView(context: [String]) -> some View {
        Group {
            if !context.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(context.prefix(6).enumerated()), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : line)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if context.count > 6 {
                        Text("… \(context.count - 6) more lines")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.leading, 32)
            }
        }
    }

    private func severitySymbol(_ severity: ProblemSeverity) -> String {
        switch severity {
        case .error: return "exclamationmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .note: return "info.circle.fill"
        }
    }

    private func severityColor(_ severity: ProblemSeverity) -> Color {
        switch severity {
        case .error: return .red
        case .warning: return .orange
        case .note: return .blue
        }
    }

    private func problemAccessibilityLabel(_ problem: TaskProblem) -> String {
        var label = "\(problem.severity.rawValue) — \(problem.message)"
        if let location = problem.locationText {
            label += ". At \(location)"
        }
        return label
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if hosts.isEmpty {
                Button {
                    onConfigureHosts()
                } label: {
                    Label("Configure a remote host", systemImage: "server.rack")
                }
                .font(.caption)
                .accessibilityIdentifier("runPanel.configureHosts")
            } else {
                Menu {
                    ForEach(hosts) { host in
                        Button {
                            selectedHostID = host.id
                        } label: {
                            Label(host.displayName, systemImage: host.id == selectedHost?.id ? "checkmark" : "server.rack")
                        }
                    }
                } label: {
                    Label(selectedHost?.displayName ?? "No host", systemImage: "server.rack")
                        .font(.caption)
                }
                .accessibilityLabel("Remote host: \(selectedHost?.displayName ?? "none")")
                .accessibilityIdentifier("runPanel.hostPicker")

                TextField("Remote folder", text: $remoteFolder)
                    .font(.system(.caption, design: .monospaced))
                    .disableAutocorrection(true)
                    .autocapitalization(.none)
                    .accessibilityLabel("Remote workspace folder")
                    .accessibilityIdentifier("runPanel.remoteFolder")
                    .accessibilityHint("Folder on the host that tasks run in, for example ~/advent-of-code-2026. Defaults to the host's first workspace root.")
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

/// Task picker sheet (issue #25): every available task grouped by
/// lifecycle group, tap to run. `errorMessage` explains a present
/// but invalid `.kestrel/tasks.json`.
struct TaskPickerView: View {
    var tasks: [TaskSpec]
    var errorMessage: String?
    var onPick: (TaskSpec) -> Void
    var onCancel: () -> Void

    init(
        tasks: [TaskSpec],
        errorMessage: String? = nil,
        onPick: @escaping (TaskSpec) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.tasks = tasks
        self.errorMessage = errorMessage
        self.onPick = onPick
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStack {
            Group {
                if let errorMessage {
                    ContentUnavailableView(
                        "Tasks File Problem",
                        systemImage: "doc.badge.gearshape",
                        description: Text(errorMessage))
                } else if tasks.isEmpty {
                    ContentUnavailableView(
                        "No Tasks",
                        systemImage: "play.slash",
                        description: Text("Add a `.kestrel/tasks.json` to the workspace folder, or open a folder with a recognised project marker (for example gradlew, Package.swift, pyproject.toml)."))
                } else {
                    List {
                        ForEach(TaskGroup.allCases, id: \.self) { group in
                            let groupTasks = tasks.filter { $0.group == group }
                            if !groupTasks.isEmpty {
                                Section(group.sectionTitle) {
                                    ForEach(Array(groupTasks.enumerated()), id: \.offset) { _, task in
                                        taskRow(task)
                                    }
                                }
                            }
                        }
                        let ungrouped = tasks.filter { $0.group == nil }
                        if !ungrouped.isEmpty {
                            Section("Other") {
                                ForEach(Array(ungrouped.enumerated()), id: \.offset) { _, task in
                                    taskRow(task)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Run Task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("taskPicker")
    }

    private func taskRow(_ task: TaskSpec) -> some View {
        Button {
            onPick(task)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.label)
                Text(task.commandLinePreview)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityLabel("Run \(task.label)")
    }
}

/// One command-palette entry (issue #25).
public struct PaletteCommand: Identifiable {
    public let id: String
    public var title: String
    public var subtitle: String?
    public var systemImage: String
    public var action: () -> Void

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        action: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.action = action
    }
}

/// Command palette sheet (⌘⇧P, issue #25): searchable list of run
/// commands — every discovered task plus panel actions — tap (or
/// press Return on the first match) to run.
struct CommandPaletteView: View {
    var commands: [PaletteCommand]
    var onDismiss: () -> Void

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    init(commands: [PaletteCommand], onDismiss: @escaping () -> Void) {
        self.commands = commands
        self.onDismiss = onDismiss
    }

    private var filtered: [PaletteCommand] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return commands }
        return commands.filter {
            $0.title.lowercased().contains(needle)
                || ($0.subtitle?.lowercased().contains(needle) ?? false)
        }
    }

    /// Floating palette (desktop-chrome pass), matching Quick
    /// Open: borderless input row, dense list, ↑/↓ selection,
    /// Return runs the selected row, Esc/× dismisses.
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Type a command or task name", text: $query)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .onSubmit { runSelected() }
                    .accessibilityLabel("Command search")
                    .accessibilityIdentifier("commandPalette.search")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.callout.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close command palette")
                .accessibilityIdentifier("commandPalette.close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            if filtered.isEmpty {
                ContentUnavailableView(
                    "No Matching Commands",
                    systemImage: "magnifyingglass",
                    description: Text("Try a task label like “Test”, or open the workspace folder settings."))
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                List {
                    ForEach(Array(filtered.enumerated()), id: \.element.id) { index, command in
                        Button {
                            command.action()
                            onDismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: command.systemImage)
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(command.title)
                                    if let subtitle = command.subtitle {
                                        Text(subtitle)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                        .accessibilityLabel(command.title)
                        .accessibilityAddTraits(index == selectedIndex ? [.isSelected] : [])
                        .listRowBackground(
                            Color.primary.opacity(index == selectedIndex ? 0.10 : 0))
                        .onHover { hovering in
                            if hovering { selectedIndex = index }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("commandPalette")
        // Match Quick Open: the sheet opens ready for typing, so the
        // first keystrokes land in search instead of being dropped.
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
        .onKeyPress(.upArrow) {
            moveSelection(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(by: 1)
            return .handled
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    private func moveSelection(by delta: Int) {
        guard !filtered.isEmpty else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), filtered.count - 1)
    }

    private func runSelected() {
        guard filtered.indices.contains(selectedIndex) else { return }
        filtered[selectedIndex].action()
        onDismiss()
    }
}

// MARK: - Previews (issue #261)

private enum CommandPalettePreviewData {
    static var commands: [PaletteCommand] {
        [
            PaletteCommand(id: "build", title: "Java: Build (Gradle)",
                           subtitle: "./gradlew build", systemImage: "hammer.fill",
                           action: {}),
            PaletteCommand(id: "run-file", title: "Run Current File",
                           subtitle: "python3 day-01/solution.py",
                           systemImage: "play.fill", action: {}),
            PaletteCommand(id: "settings", title: "Open Settings",
                           systemImage: "gearshape", action: {}),
        ]
    }
}

#Preview("820pt · light", traits: .fixedLayout(width: 820, height: 440)) {
    CommandPaletteView(
        commands: CommandPalettePreviewData.commands, onDismiss: {})
        .environment(\.colorScheme, .light)
}

#Preview("1180pt · dark · accessibility", traits: .fixedLayout(width: 1180, height: 440)) {
    CommandPaletteView(
        commands: CommandPalettePreviewData.commands, onDismiss: {})
        .environment(\.colorScheme, .dark)
        .environment(\.dynamicTypeSize, .accessibility1)
}
