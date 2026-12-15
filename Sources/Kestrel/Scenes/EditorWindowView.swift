import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// Root view for one editor window scene.
///
/// The same view serves every window: `GeometryReader` width plus the
/// horizontal size class pick an `AdaptiveLayoutMode` (Slide Over through
/// external-large), a tab can be dragged out of the tab bar to open the
/// file in a new Stage Manager window, and `@SceneStorage` restores the
/// window's documents/selection after the system relaunches the scene.
public struct EditorWindowView: View {
    public var initialFile: FileReference?

    @Environment(\.openWindow) private var openWindow
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    // Accessibility (issue #5): Dynamic Type drives the small
    // chrome text styles (they already scale); at accessibility
    // sizes the status bar and inspector reflow instead of
    // clipping, and Increase Contrast swaps the hard-coded dark
    // chrome colours for black/white.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @StateObject private var model: EditorWindowModel
    @SceneStorage("kestrel.editor.restoration") private var sceneRestorationJSON = ""
    @State private var sidebarOverride: Bool?
    @State private var showInspector = false
    @State private var showSidebarSheet = false
    @State private var didRestore = false
    @State private var lastLayoutMode: AdaptiveLayoutMode = .regular
    /// Large-file banners the user dismissed, keyed by file path.
    /// Dismissing only hides the banner; features stay paused.
    @State private var dismissedLargeFileBanners: Set<String> = []

    /// Window chrome background (issue #5): the hard-coded night
    /// colour normally, pure black under Increase Contrast — the
    /// same swap the Metal editor makes via
    /// `EditorAccessibilityThemeResolver`, so chrome and canvas
    /// change contrast together.
    private var chromeBackground: Color {
        colorSchemeContrast == .increased
            ? .black
            : Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255)
    }

    /// Foreground for the plain-text fallbacks/preview (issue #5).
    private var editorForeground: Color {
        colorSchemeContrast == .increased
            ? .white
            : Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255)
    }

    @StateObject private var remoteStore = RemoteHostStore(deferLoadUntilNeeded: true)
    // Additive change for issue #12: the source-control model lives
    // with the window so the sidebar badge and panel share state.
    @StateObject private var sourceControl = SourceControlModel()
    @StateObject private var workspaceSession = WorkspaceSession()
    /// Run/build/test state for this window (issue #25): output
    /// streaming, problems, rerun-last.
    @StateObject private var taskRunner = TaskRunViewModel()
    @State private var showRunPanel = false
    @State private var showTaskPicker = false
    @State private var showCommandPalette = false
    @State private var showRemoteHosts = false
    @State private var availableTasks: [TaskSpec] = []
    @State private var availableTasksError: String?
    @State private var revealRequest: EditorRevealRequest?
    // Find and project search (issue #37): the in-file find model,
    // the project search model, and the bars/panels they drive.
    // `caretCharIndex` mirrors the Metal view's caret (the onEdit
    // callback carries it) so find refreshes can reselect the
    // current match around the caret.
    @StateObject private var findModel = FindReplaceViewModel()
    @StateObject private var projectSearchModel = ProjectSearchViewModel()
    @State private var showFindBar = false
    @State private var showProjectSearch = false
    @State private var findReplaceRequest: EditorFindReplaceRequest?
    @State private var caretCharIndex = 0
    /// Remote folder tasks run in; empty means "the selected
    /// host's first workspace root" (see `resolvedRemoteRoot`).
    @AppStorage("kestrel.run.remoteFolder") private var remoteFolder: String = ""
    @AppStorage("kestrel.run.hostID") private var selectedHostIDString: String = ""
    @State private var showFolderPicker = false
    @State private var didScheduleDeferredStartup = false
    private let core = KestrelCore()

    public init(initialFile: FileReference? = nil) {
        self.initialFile = initialFile
        _model = StateObject(wrappedValue: EditorWindowModel(initialFile: initialFile))
    }

    public var body: some View {
        NavigationStack {
        GeometryReader { geometry in
            let mode = AdaptiveLayout.resolve(AdaptiveLayoutContext(
                containerWidth: Double(geometry.size.width),
                isHorizontalSizeClassRegular: horizontalSizeClass == .regular,
                isExternalDisplay: false
            ))
            let sidebarVisible = sidebarOverride ?? mode.showsSidebarByDefault
            let inspectorVisible = showInspector || mode.showsInspectorByDefault

            VStack(spacing: 0) {
                tabBar
                Divider()
                HStack(spacing: 0) {
                    if sidebarVisible, mode == .regular || mode == .externalLarge {
                        sidebar
                            .frame(width: mode.sidebarWidth)
                        Divider()
                    }
                    editorPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if inspectorVisible, mode == .regular || mode == .externalLarge {
                        Divider()
                        inspector(mode: mode)
                            .frame(width: mode.inspectorWidth)
                    }
                }
                if showRunPanel {
                    Divider()
                    RunPanelView(
                        runner: taskRunner,
                        hosts: remoteStore.hosts,
                        selectedHostID: selectedRemoteHostID,
                        remoteFolder: $remoteFolder,
                        onJumpToProblem: jumpToProblem,
                        onClose: { showRunPanel = false },
                        onConfigureHosts: { showRemoteHosts = true }
                    )
                    .frame(height: 280)
                }
                if showProjectSearch {
                    Divider()
                    ProjectSearchPanelView(
                        model: projectSearchModel,
                        makeSearch: makeProjectSearchContext,
                        onJumpToHit: jumpToProjectHit,
                        onApplyReplacements: applyProjectReplacements,
                        onClose: { showProjectSearch = false }
                    )
                    .frame(height: 320)
                }
                statusBar(mode: mode)
            }
            .background(chromeBackground)
            .onDrop(
                of: [.data, .plainText, .fileURL],
                delegate: WindowDropDelegate(model: model, openInNewWindow: openFileInNewWindow)
            )
            .sheet(isPresented: $showSidebarSheet) {
                NavigationStack {
                    sidebar
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showSidebarSheet = false }
                            }
                        }
                }
                .presentationDetents([.medium, .large])
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        if mode == .regular || mode == .externalLarge {
                            sidebarOverride = !sidebarVisible
                            model.sidebarVisible = sidebarOverride ?? mode.showsSidebarByDefault
                        } else {
                            showSidebarSheet = true
                        }
                    } label: {
                        Label("File Browser", systemImage: "sidebar.left")
                    }
                    .accessibilityLabel("Toggle file browser")
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showFolderPicker = true
                    } label: {
                        Label("Open Folder", systemImage: "folder.badge.plus")
                    }
                    .accessibilityLabel("Open folder")
                    .accessibilityHint("Choose a folder from Files to open as a workspace")

                    if let selected = model.selectedDocument,
                       selected.isDirty,
                       selected.path.hasPrefix("/") {
                        Button {
                            saveSelectedDocument()
                        } label: {
                            Label("Save", systemImage: "square.and.arrow.down")
                        }
                        .keyboardShortcut("s", modifiers: .command)
                        .accessibilityLabel("Save file")
                        .accessibilityHint("Writes changes back to \(selected.displayName)")
                    }

                    Button {
                        openWindow(id: SceneID.editor.rawValue)
                    } label: {
                        Label("New Window", systemImage: "macwindow.badge.plus")
                    }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .accessibilityLabel("Open a new editor window")

                    if let selected = model.selectedDocument {
                        Button {
                            openFileInNewWindow(FileReference(path: selected.path))
                        } label: {
                            Label("Open in New Window", systemImage: "arrow.up.forward.square")
                        }
                        .accessibilityLabel("Open \(selected.displayName) in a new window")
                    }

                    // Run / build / test (issue #25). Shortcuts follow
                    // the Xcode convention: ⌘R run, ⌘B build, ⌘U test,
                    // ⌘⇧R rerun last, ⌘J toggle panel, ⌘⇧P palette.
                    Menu {
                        Button {
                            runDefaultTask(group: .run)
                        } label: {
                            Label("Run", systemImage: "play.fill")
                        }
                        .keyboardShortcut("r", modifiers: .command)
                        Button {
                            runDefaultTask(group: .build)
                        } label: {
                            Label("Build", systemImage: "hammer.fill")
                        }
                        .keyboardShortcut("b", modifiers: .command)
                        Button {
                            runDefaultTask(group: .test)
                        } label: {
                            Label("Test", systemImage: "testtube.2")
                        }
                        .keyboardShortcut("u", modifiers: .command)
                        Button {
                            rerunLastTask()
                        } label: {
                            Label("Rerun Last Task", systemImage: "repeat")
                        }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                        .disabled(!taskRunner.canRerunLast)
                        Divider()
                        Button {
                            refreshAvailableTasks()
                            showTaskPicker = true
                        } label: {
                            Label("All Tasks…", systemImage: "list.bullet")
                        }
                        Button {
                            showRunPanel.toggle()
                        } label: {
                            Label(showRunPanel ? "Hide Run Panel" : "Show Run Panel",
                                  systemImage: "terminal")
                        }
                        .keyboardShortcut("j", modifiers: .command)
                    } label: {
                        Label("Run", systemImage: "play.fill")
                    }
                    .accessibilityLabel("Run, build, or test a task")
                    .accessibilityIdentifier("toolbar.runMenu")

                    // Find / project search (issue #37). The menu
                    // shortcuts mirror the Metal view's keymap
                    // (⌘F, ⌘G, ⌘⇧G, ⌘⇧F): whichever responder
                    // sees the chord first handles it exactly
                    // once, so the editor, the find fields and
                    // this menu all drive the same actions.
                    Menu {
                        Button {
                            openFindBar()
                        } label: {
                            Label("Find", systemImage: "magnifyingglass")
                        }
                        .keyboardShortcut("f", modifiers: .command)
                        Button {
                            findNextOccurrence()
                        } label: {
                            Label("Find Next", systemImage: "chevron.down")
                        }
                        .keyboardShortcut("g", modifiers: .command)
                        Button {
                            findPreviousOccurrence()
                        } label: {
                            Label("Find Previous", systemImage: "chevron.up")
                        }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                        Divider()
                        Button {
                            showProjectSearch = true
                        } label: {
                            Label("Search in Files…", systemImage: "folder.badge.magnifyingglass")
                        }
                        .keyboardShortcut("f", modifiers: [.command, .shift])
                    } label: {
                        Label("Find", systemImage: "magnifyingglass")
                    }
                    .accessibilityLabel("Find and search")
                    .accessibilityIdentifier("toolbar.findMenu")

                    Button {
                        refreshAvailableTasks()
                        showCommandPalette = true
                    } label: {
                        Label("Command Palette", systemImage: "command")
                    }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .accessibilityLabel("Open command palette")

                    Button {
                        showInspector.toggle()
                    } label: {
                        Label("Inspector", systemImage: "sidebar.right")
                    }
                    .accessibilityLabel("Toggle inspector")
                }
            }
            .onAppear {
                // Session restore is on the first-frame path (it
                // picks the document the user sees), so it is
                // signposted as such (issue #9).
                LaunchProfiler.shared.withInterval(.sessionRestore) {
                    restoreIfNeeded()
                }
                refreshAvailableTasks()
                lastLayoutMode = mode
                scheduleDeferredStartupIfNeeded()
            }
            .onChange(of: mode) { _, newMode in
                lastLayoutMode = newMode
                persist()
            }
            .onChange(of: model.selectedFileID) { _, _ in persist() }
            .onChange(of: model.selectedFileID) { _, _ in
                // A pending find-replace token must never land in
                // the newly selected document (the representable
                // is recreated per document, issue #37).
                caretCharIndex = 0
                findReplaceRequest = nil
                if showFindBar { refreshFindModel() }
            }
            .onChange(of: model.selectedDocument?.text) { _, _ in
                // Typing/replacing moves matches; keep the bar's
                // matches, highlights and current match current.
                if showFindBar { refreshFindModel() }
            }
            .onChange(of: model.documents) { _, _ in persist() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background || phase == .inactive {
                    persist()
                }
            }
        }
        }
        .sheet(isPresented: $showFolderPicker) {
            WorkspaceFolderPicker(
                onPick: { url in
                    showFolderPicker = false
                    workspaceSession.openFolder(at: url)
                },
                onCancel: { showFolderPicker = false }
            )
        }
        .sheet(isPresented: $showTaskPicker) {
            TaskPickerView(
                tasks: availableTasks,
                errorMessage: availableTasksError,
                onPick: { task in
                    showTaskPicker = false
                    runTask(task)
                },
                onCancel: { showTaskPicker = false }
            )
        }
        .sheet(isPresented: $showCommandPalette) {
            CommandPaletteView(
                commands: paletteCommands(),
                onDismiss: { showCommandPalette = false }
            )
        }
        .sheet(isPresented: $showRemoteHosts) {
            NavigationStack {
                RemoteHostsView()
                    .environmentObject(remoteStore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showRemoteHosts = false }
                        }
                    }
            }
        }
        .onChange(of: workspaceSession.openWorkspace?.url) { _, _ in
            refreshAvailableTasks()
        }
        .alert(
            "Workspace",
            isPresented: Binding(
                get: { workspaceSession.errorMessage != nil },
                set: { if !$0 { workspaceSession.clearError() } }
            ),
            presenting: workspaceSession.errorMessage
        ) { _ in
            Button("OK", role: .cancel) { workspaceSession.clearError() }
        } message: { message in
            Text(message)
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Panes

    private var sidebar: some View {
        List(selection: Binding(
            get: { model.selectedFileID },
            set: { if let id = $0 { model.select(path: id) } }
        )) {
            if workspaceSession.openWorkspace != nil {
                WorkspaceTreeSection(
                    session: workspaceSession,
                    onOpenFolder: { showFolderPicker = true },
                    onSelectFile: openWorkspaceFile
                )
            } else {
                WorkspaceEmptySection(session: workspaceSession) {
                    showFolderPicker = true
                }
                RecentWorkspacesSection(session: workspaceSession)
            }
            Section("Advent of Code") {
                ForEach(model.documents) { document in
                    Label(document.displayName, systemImage: document.reference.symbolName)
                        .tag(document.id)
                        .draggable(document.reference)
                        .contextMenu {
                            Button {
                                openFileInNewWindow(document.reference)
                            } label: {
                                Label("Open in New Window", systemImage: "macwindow.badge.plus")
                            }
                            Button {
                                model.select(path: document.path)
                            } label: {
                                Label("Open Here", systemImage: "doc")
                            }
                        }
                        .accessibilityLabel(document.displayName)
                }
            }
            Section("Development") {
                // Additive change for issue #12: source-control panel
                // (Sources/Kestrel/SourceControl/) driven by the open
                // workspace folder.
                NavigationLink {
                    SourceControlPanel(
                        model: sourceControl,
                        workspaceRoot: workspaceSession.openWorkspace?.url
                    ) {
                        showFolderPicker = true
                    }
                } label: {
                    Label("Source Control", systemImage: "arrow.triangle.branch")
                }
                .badge(sourceControl.changeCount)
                .accessibilityIdentifier("sidebar.sourceControl")
                .accessibilityLabel("Source Control, \(sourceControl.changeCount) changes")
                NavigationLink {
                    RemoteHostsView()
                        .environmentObject(remoteStore)
                } label: {
                    Label("Remote Hosts", systemImage: "server.rack")
                }
                .accessibilityIdentifier("sidebar.remoteHosts")
            }
            Section("Window") {
                Button {
                    openWindow(id: SceneID.editor.rawValue)
                } label: {
                    Label("New Editor Window", systemImage: "macwindow.badge.plus")
                }
                .accessibilityLabel("Open a new editor window")
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Files")
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.documents) { document in
                    let isSelected = document.id == model.selectedFileID
                    Button {
                        model.select(path: document.path)
                    } label: {
                        Label(document.displayName, systemImage: document.reference.symbolName)
                            .labelStyle(.titleAndIcon)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            // 44pt hit target (issue #5): the capsule
                            // was text-height (~27pt), under the HIG
                            // minimum the accessibility audit flags.
                            .frame(minHeight: 44)
                            .background(isSelected ? Color.white.opacity(0.18) : Color.white.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.primary)
                    .draggable(document.reference)
                    .contextMenu {
                        Button {
                            openFileInNewWindow(document.reference)
                        } label: {
                            Label("Open in New Window", systemImage: "macwindow.badge.plus")
                        }
                    }
                    .accessibilityLabel("\(document.displayName) tab")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .onDrop(of: [.data, .plainText], delegate: TabBarDropDelegate(model: model))
        .accessibilityLabel("Open files. Drag a tab out of the bar to open it in a new window.")
    }

    @ViewBuilder
    private var editorPane: some View {
        VStack(spacing: 0) {
            if let document = model.selectedDocument,
               document.degradation != .none,
               let assessment = document.largeFileAssessment,
               !dismissedLargeFileBanners.contains(document.path) {
                LargeFileBannerView(assessment: assessment) {
                    dismissedLargeFileBanners.insert(document.path)
                }
                // Issue #5: the banner appearing is a mode change
                // (features paused); VoiceOver focus does not move
                // to it on its own, so speak it when it appears.
                .onAppear {
                    EditorAccessibilityAnnouncer.announce(assessment.accessibilityLabel)
                }
                Divider()
            }
            if showFindBar {
                FindBarView(
                    model: findModel,
                    onClose: closeFindBar,
                    onNext: findNextOccurrence,
                    onPrevious: findPreviousOccurrence,
                    onReplace: replaceCurrentFindMatch,
                    onReplaceAll: replaceAllFindMatches,
                    onParametersChanged: refreshFindModel
                )
                Divider()
            }
            editorContent
        }
    }

    @ViewBuilder
    private var editorContent: some View {
        if let document = model.selectedDocument {
            if document.isPreviewOnly {
                previewPane(document: document)
            } else if MetalEditorAvailability.isAvailable {
                // Additive change for issue #3: the Metal editor
                // (Sources/Kestrel/Editor/Render/) replaces TextEditor
                // when Metal is available; TextEditor remains the
                // no-Metal fallback below. Preview-only documents
                // (issue #13) keep their bounded preview above.
                MetalEditorRepresentable(
                    text: Binding(
                        get: { document.text },
                        set: { model.updateText($0, forPath: document.path) }
                    ),
                    onEdit: { _, caret, line, column in
                        caretCharIndex = caret
                        model.cursorLine = line + 1
                        model.cursorColumn = column + 1
                    },
                    pendingReveal: revealRequest,
                    findHighlights: showFindBar ? findModel.highlightRanges : [],
                    pendingFindReplace: findReplaceRequest,
                    onFindKeyCommand: handleFindKeyCommand
                )
                .id(document.path)
                .accessibilityLabel("\(document.displayName) editor")
            } else {
                TextEditor(text: Binding(
                    get: { document.text },
                    set: { model.updateText($0, forPath: document.path) }
                ))
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .foregroundStyle(editorForeground)
                .accessibilityLabel("\(document.displayName) editor")
            }
        } else {
            ContentUnavailableView(
                "No File Open",
                systemImage: "doc",
                description: Text("Pick a file in the file browser, or drop one anywhere in this window.")
            )
        }
    }

    /// Read-only bounded preview for preview-only documents (issue
    /// #13). Deliberately a plain `Text` in a scroll view, not a
    /// `TextEditor`: no full-text layout or editing state is created
    /// for a file whose text mostly stays on disk.
    private func previewPane(document: EditorDocument) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(document.text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Preview only — showing the first "
                    + "\(LargeFileAssessment.formattedBytes(UInt64(document.text.utf8.count))) "
                    + "of \(LargeFileAssessment.formattedBytes(document.fileBytes)). "
                    + "The rest of the file stays on disk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(editorForeground)
        .accessibilityLabel("\(document.displayName) preview, read-only. "
            + "Large files open as a bounded preview so they cannot run out of memory.")
        .accessibilityIdentifier("largeFilePreview")
    }

    private func inspector(mode: AdaptiveLayoutMode) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Inspector").font(.headline)
            if let document = model.selectedDocument {
                inspectorRow("File", document.path)
                inspectorRow(document.isPreviewOnly ? "Lines (preview)" : "Lines",
                               "\(document.text.components(separatedBy: "\n").count)")
                inspectorRow("Characters", "\(document.text.count)")
                inspectorRow("State", document.isDirty ? "Edited" : "Unchanged")
                if document.fileBytes > 0 {
                    inspectorRow("File size",
                                   LargeFileAssessment.formattedBytes(document.fileBytes))
                    if document.degradation != .none {
                        inspectorRow("Editor mode", document.degradation.displayName)
                    }
                }
            }
            inspectorRow("Layout", mode.rawValue)
            inspectorRow("Core", core.version)
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("Inspector")
    }

    /// One inspector label/value row (issue #5). At accessibility
    /// Dynamic Type sizes a side-by-side `LabeledContent` in the
    /// fixed-width inspector clips its value, so the row reflows
    /// to title-over-value and the value wraps freely — scaling
    /// the type must never mean truncating the text it labels.
    @ViewBuilder
    private func inspectorRow(_ title: String, _ value: String) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.secondary)
                Text(value)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            LabeledContent(title, value: value)
        }
    }

    @ViewBuilder
    private func statusBar(mode: AdaptiveLayoutMode) -> some View {
        Group {
        if dynamicTypeSize.isAccessibilitySize {
            // Issue #5: at accessibility sizes the single-row
            // status bar (path + cursor + layout) cannot fit, and
            // capping the type size would defeat the user's
            // setting — so it stacks, and the path wraps instead
            // of truncating to one line.
            VStack(alignment: .leading, spacing: 2) {
                if let document = model.selectedDocument {
                    Text(document.path)
                        .fixedSize(horizontal: false, vertical: true)
                    if document.isDirty {
                        Text("Edited").foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 14) {
                    Text("Ln \(model.cursorLine), Col \(model.cursorColumn)")
                    Text(mode.rawValue).foregroundStyle(.secondary)
                }
                if !taskRunner.problems.isEmpty {
                    Button {
                        showRunPanel = true
                    } label: {
                        Label("\(taskRunner.problems.count) problems",
                              systemImage: "exclamationmark.circle")
                    }
                    .accessibilityLabel("\(taskRunner.problems.count) problems from the last task run. Show run panel.")
                    .accessibilityIdentifier("statusBar.problems")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: 14) {
                if let document = model.selectedDocument {
                    Text(document.path)
                        .lineLimit(1)
                    if document.isDirty {
                        Text("Edited").foregroundStyle(.secondary)
                    }
                }
                if !taskRunner.problems.isEmpty {
                    Button {
                        showRunPanel = true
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
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.05))
    }

    // MARK: - Run actions (issue #25)

    /// Persisted remote-host selection as a binding (the store
    /// owns the hosts; the panel and toolbar share this choice).
    private var selectedRemoteHostID: Binding<UUID?> {
        Binding(
            get: { UUID(uuidString: selectedHostIDString) },
            set: { selectedHostIDString = $0?.uuidString ?? "" }
        )
    }

    private var selectedHost: RemoteHost? {
        let wanted = UUID(uuidString: selectedHostIDString)
        return remoteStore.hosts.first { $0.id == wanted } ?? remoteStore.hosts.first
    }

    /// The remote folder tasks run in: the panel's folder field
    /// when set, else the selected host's first workspace root,
    /// else `~`. This is `$ROOT` for variable expansion and the
    /// cwd tasks resolve against.
    private func resolvedRemoteRoot() -> String {
        let typed = remoteFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        return selectedHost?.roots.first ?? "~"
    }

    /// (Re)discovers available tasks: `.kestrel/tasks.json` in the
    /// open workspace folder when present, else built-in defaults
    /// for the kinds detected from the folder root. With neither
    /// (including the no-folder starter sample), Python defaults
    /// are offered when a Python document is open — the
    /// Advent-of-Code sample is Python, and `./gradlew`-style
    /// Gradle defaults take over automatically once a real Gradle
    /// workspace folder is opened.
    private func refreshAvailableTasks() {
        if let url = workspaceSession.openWorkspace?.url {
            let discovered = discoveredTasks(in: url)
            availableTasksError = discovered.error
            availableTasks = discovered.tasks
        } else {
            availableTasks = []
            availableTasksError = nil
        }
        if availableTasks.isEmpty, availableTasksError == nil,
           model.documents.contains(where: { $0.path.hasSuffix(".py") }) {
            availableTasks = defaultTasks(for: .python)
        }
    }

    /// Expansion context from the current editor state: `$FILE` is
    /// the selected document's path relative to the workspace
    /// folder when it lives under it (an absolute path reads
    /// better in remote output otherwise), `$LINE` the caret line.
    private func makeTaskContext() -> TaskContext {
        var file: String?
        if let path = model.selectedDocument?.path {
            if let root = workspaceSession.openWorkspace?.url.path,
               path.hasPrefix(root + "/") {
                file = String(path.dropFirst(root.count + 1))
            } else {
                file = path
            }
        }
        return TaskContext(file: file, root: resolvedRemoteRoot(), line: model.cursorLine)
    }

    private func runTask(_ spec: TaskSpec) {
        refreshAvailableTasks()
        showRunPanel = true
        guard let host = selectedHost else {
            taskRunner.failToStart(
                message: "No remote host configured. Add one under Sidebar → Development → Remote Hosts, then run again.")
            return
        }
        let transport = PendingWireExecTransport(hostDisplayName: host.displayName, workspaceRoot: resolvedRemoteRoot())
        taskRunner.run(
            spec: spec, context: makeTaskContext(),
            root: resolvedRemoteRoot(), transport: transport)
    }

    /// Runs the first available task in `group` (menu order); with
    /// none available, opens the picker so the empty state explains
    /// why.
    private func runDefaultTask(group: TaskGroup) {
        refreshAvailableTasks()
        if let task = availableTasks.first(where: { $0.group == group }) {
            runTask(task)
        } else {
            showRunPanel = true
            showTaskPicker = true
        }
    }

    private func rerunLastTask() {
        showRunPanel = true
        guard let host = selectedHost else {
            taskRunner.failToStart(
                message: "No remote host configured. Add one under Sidebar → Development → Remote Hosts, then run again.")
            return
        }
        _ = taskRunner.rerunLast(
            transport: PendingWireExecTransport(hostDisplayName: host.displayName, workspaceRoot: resolvedRemoteRoot()))
    }

    /// Jumps to a problem's location: opens (or focuses) the file
    /// in this window and asks the Metal editor to reveal the
    /// line/column. Relative paths resolve against the open
    /// workspace folder — the same root tasks ran in.
    private func jumpToProblem(_ problem: TaskProblem) {
        guard let file = problem.file, let line = problem.line else { return }
        let url: URL
        if file.hasPrefix("/") {
            url = URL(fileURLWithPath: file)
        } else if let root = workspaceSession.openWorkspace?.url {
            url = root.appendingPathComponent(file)
        } else {
            url = URL(fileURLWithPath: file)
        }
        if model.document(forPath: url.path) != nil {
            model.select(path: url.path)
        } else if !model.openTextFile(at: url) {
            workspaceSession.errorMessage =
                "Can't open “\(file)” from the problem location. It may be outside the open workspace folder."
            return
        }
        let column = problem.column ?? 1
        model.cursorLine = line
        model.cursorColumn = column
        revealRequest = EditorRevealRequest(line: line, column: column)
    }

    private func paletteCommands() -> [PaletteCommand] {
        var commands: [PaletteCommand] = []
        for task in availableTasks {
            commands.append(PaletteCommand(
                id: "task:\(task.label)",
                title: task.label,
                subtitle: task.commandLinePreview,
                systemImage: "play.fill",
                action: { runTask(task) }))
        }
        if taskRunner.canRerunLast, let label = taskRunner.currentLabel {
            commands.append(PaletteCommand(
                id: "rerun-last",
                title: "Rerun Last Task",
                subtitle: label,
                systemImage: "repeat",
                action: { rerunLastTask() }))
        }
        commands.append(PaletteCommand(
            id: "toggle-panel",
            title: showRunPanel ? "Hide Run Panel" : "Show Run Panel",
            systemImage: "terminal",
            action: { showRunPanel.toggle() }))
        commands.append(PaletteCommand(
            id: "all-tasks",
            title: "All Tasks…",
            systemImage: "list.bullet",
            action: {
                refreshAvailableTasks()
                showTaskPicker = true
            }))
        commands.append(PaletteCommand(
            id: "remote-hosts",
            title: "Remote Hosts…",
            systemImage: "server.rack",
            action: { showRemoteHosts = true }))
        commands.append(PaletteCommand(
            id: "find",
            title: "Find in File…",
            subtitle: "⌘F",
            systemImage: "magnifyingglass",
            action: { openFindBar() }))
        commands.append(PaletteCommand(
            id: "search-in-files",
            title: "Search in Files…",
            subtitle: "⌘⇧F",
            systemImage: "folder.badge.magnifyingglass",
            action: { showProjectSearch = true }))
        return commands
    }

    // MARK: - Find and project search (issue #37)

    /// Entry point for find chords arriving from the Metal view's
    /// keymap while it is first responder (the toolbar menu's
    /// shortcuts cover every other focus state).
    private func handleFindKeyCommand(_ action: EditorKeyAction) {
        switch action {
        case .find: openFindBar()
        case .findNext: findNextOccurrence()
        case .findPrevious: findPreviousOccurrence()
        case .projectSearch: showProjectSearch = true
        default: break
        }
    }

    private func openFindBar() {
        showFindBar = true
        refreshFindModel()
    }

    private func closeFindBar() {
        showFindBar = false
        // Return keyboard focus to the editor (a reveal makes
        // the Metal view first responder), keeping the current
        // match selected when there is one.
        if let match = findModel.currentMatch {
            revealFindMatch(match)
        }
    }

    private func refreshFindModel() {
        findModel.refresh(
            text: model.selectedDocument?.text ?? "",
            caretCharIndex: caretCharIndex)
    }

    private func findNextOccurrence() {
        if !showFindBar {
            // ⌘G with the bar closed opens it and reveals the
            // match at/after the caret; the next press advances.
            showFindBar = true
            refreshFindModel()
            if let match = findModel.currentMatch {
                revealFindMatch(match)
            }
            return
        }
        if let match = findModel.next() {
            revealFindMatch(match)
        }
    }

    private func findPreviousOccurrence() {
        if !showFindBar {
            showFindBar = true
            refreshFindModel()
        }
        if let match = findModel.previous() {
            revealFindMatch(match)
        }
    }

    /// Reveals a find match: caret at its end, match selected,
    /// scrolled into view (the reveal path does all three).
    private func revealFindMatch(_ match: FindMatch) {
        guard let text = model.selectedDocument?.text else { return }
        let (line, column) = EditorFrameBuilder().lineAndCharacterColumn(
            forCharIndex: match.range.lowerBound, in: text)
        revealRequest = EditorRevealRequest(
            line: line + 1, column: column + 1, selectionRange: match.range)
    }

    private func replaceCurrentFindMatch() {
        guard let document = model.selectedDocument, !document.isPreviewOnly else { return }
        guard let edit = findModel.replacementEdit(in: document.text) else { return }
        applyFindReplaceEdit(range: edit.range, insertion: edit.insertion, in: document)
    }

    private func replaceAllFindMatches() {
        guard let document = model.selectedDocument, !document.isPreviewOnly else { return }
        guard let result = findModel.replaceAllResult(in: document.text),
              result.count > 0 else { return }
        applyFindReplaceEdit(
            range: 0..<document.text.count, insertion: result.text, in: document)
    }

    /// Applies one replace edit: through the Metal view (one undo
    /// step, caret after the insertion) when available, else by
    /// splicing the document text directly for the `TextEditor`
    /// fallback.
    private func applyFindReplaceEdit(range: Range<Int>, insertion: String, in document: EditorDocument) {
        if MetalEditorAvailability.isAvailable {
            findReplaceRequest = EditorFindReplaceRequest(range: range, insertion: insertion)
        } else {
            let text = document.text
            guard range.lowerBound >= 0, range.upperBound <= text.count else { return }
            var newText = String(text.prefix(range.lowerBound))
            newText += insertion
            newText += String(text.suffix(text.count - range.upperBound))
            model.updateText(newText, forPath: document.path)
        }
    }

    /// The search root + transport for the panel: the open
    /// workspace folder locally, else the selected remote host
    /// (pending wire transport with the panel's remote folder as
    /// root), else an empty local search that finds nothing —
    /// the panel's empty state explains what to open instead.
    private func makeProjectSearchContext() -> (root: String, transport: ProjectSearchTransport) {
        if let url = workspaceSession.openWorkspace?.url {
            return (url.path, LocalProjectSearchTransport())
        }
        if let host = selectedHost {
            let root = resolvedRemoteRoot()
            return (root, PendingWireSearchTransport(
                hostDisplayName: host.displayName, workspaceRoot: root))
        }
        return ("", LocalProjectSearchTransport())
    }

    /// Jumps to a project-search hit: opens (or focuses) its file
    /// and reveals the match selected. Also seeds the find bar
    /// with the search query/options, so ⌘F continues in-file
    /// with the same pattern.
    private func jumpToProjectHit(_ hit: ProjectSearchHit) {
        if model.document(forPath: hit.filePath) != nil {
            model.select(path: hit.filePath)
        } else if !model.openTextFile(at: URL(fileURLWithPath: hit.filePath)) {
            workspaceSession.errorMessage =
                "Can't open “\(hit.relativePath)” from the search result."
            return
        }
        guard let document = model.document(forPath: hit.filePath) else { return }
        let lines = EditorFrameBuilder().splitLines(document.text)
        guard hit.line >= 1, hit.line <= lines.count else { return }
        let lineStart = lines[hit.line - 1].startCharIndex
        let range = (lineStart + hit.matchRangeInLine.lowerBound)..<(lineStart + hit.matchRangeInLine.upperBound)
        revealRequest = EditorRevealRequest(
            line: hit.line, column: hit.column, selectionRange: range)
        findModel.query = projectSearchModel.query
        findModel.options = projectSearchModel.options
    }

    /// Replace All across every searched file, through the same
    /// planner the panel previewed. Open documents take the
    /// document text (selected + Metal: one undoable token edit;
    /// other open tabs: dirty via the model); unopened files are
    /// written atomically. Summarizes per-file failures instead
    /// of stopping at the first.
    private func applyProjectReplacements() {
        let query = projectSearchModel.query
        let replacement = projectSearchModel.replacement
        let options = projectSearchModel.options
        guard !query.isEmpty else { return }
        var replacedFiles = 0
        var replacedMatches = 0
        var failedFiles: [String] = []
        for group in projectSearchModel.groups {
            let openDocument = model.document(forPath: group.filePath)
            let currentText: String
            if let openDocument {
                currentText = openDocument.text
            } else if let diskText = try? String(contentsOfFile: group.filePath, encoding: .utf8) {
                currentText = diskText
            } else {
                failedFiles.append(group.relativePath)
                continue
            }
            do {
                let planned = try ProjectSearchReplacer.replacedContent(
                    original: currentText, group: group,
                    query: query, replacement: replacement, options: options)
                guard planned.count > 0, planned.text != currentText else { continue }
                if let openDocument {
                    if openDocument.id == model.selectedFileID,
                       MetalEditorAvailability.isAvailable,
                       !openDocument.isPreviewOnly {
                        findReplaceRequest = EditorFindReplaceRequest(
                            range: 0..<currentText.count, insertion: planned.text)
                    } else {
                        model.updateText(planned.text, forPath: group.filePath)
                    }
                } else if !writeProjectFileText(planned.text, toPath: group.filePath) {
                    failedFiles.append(group.relativePath)
                    continue
                }
                replacedFiles += 1
                replacedMatches += planned.count
            } catch FindError.invalidRegex {
                projectSearchModel.noteApplied(
                    summary: "Invalid regular expression — nothing was replaced.")
                return
            } catch {
                failedFiles.append(group.relativePath)
            }
        }
        var summary: String
        if replacedFiles == 0, failedFiles.isEmpty {
            summary = "No matches changed."
        } else {
            summary = "Replaced \(replacedMatches) matches in \(replacedFiles) files."
        }
        if !failedFiles.isEmpty {
            summary += " Failed: " + failedFiles.joined(separator: ", ")
        }
        if replacedFiles > 0 {
            // Refresh hits against the new contents; the summary
            // is noted after, so it survives the search reset.
            let context = makeProjectSearchContext()
            projectSearchModel.search(root: context.root, transport: context.transport)
        }
        projectSearchModel.noteApplied(summary: summary)
    }

    // MARK: - Actions

    private func openFileInNewWindow(_ file: FileReference) {
        openWindow(id: SceneID.editor.rawValue, value: file)
    }

    /// Defers work the first frame does not need until after it
    /// (issue #9): resolving the workspace bookmark (security-scoped
    /// access can stall on a slow provider) and starting the memory
    /// watchdog's poll timer (issue #13). The Metal view runs these
    /// the moment its first frame lands; the timed safety call
    /// covers windows that never present a Metal frame (no document
    /// open, TextEditor fallback), marking first appear as the
    /// first frame in that case.
    private func scheduleDeferredStartupIfNeeded() {
        guard !didScheduleDeferredStartup else { return }
        didScheduleDeferredStartup = true
        let deferred = DeferredStartupTasks.shared
        deferred.register(name: "RestoreWorkspace", priority: 10) { [workspaceSession] in
            workspaceSession.restoreMostRecent()
        }
        deferred.register(name: "StartMemoryWatchdog", priority: 20) { [model] in
            model.memoryWatchdog.startPolling()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            LaunchProfiler.shared.markFirstFrame()
            DeferredStartupTasks.shared.runDeferredTasks()
        }
    }

    private func openWorkspaceFile(_ url: URL) {
        workspaceSession.select(fileURL: url)
        if !model.openTextFile(at: url) {
            workspaceSession.errorMessage = "“\(url.lastPathComponent)” isn't readable UTF-8 text, so Kestrel can't edit it here."
        }
    }

    private func saveSelectedDocument() {
        guard let selected = model.selectedDocument else { return }
        if model.saveDocument(forPath: selected.path) {
            // Issue #5: a successful save has no visual trace
            // beyond the dirty marker clearing — announce it so
            // VoiceOver users get the same confirmation.
            EditorAccessibilityAnnouncer.announce("Saved \(selected.displayName).")
        } else {
            workspaceSession.errorMessage = "Couldn't save “\(selected.displayName)”."
        }
    }

    private func restoreIfNeeded() {
        guard !didRestore else { return }
        didRestore = true
        if !sceneRestorationJSON.isEmpty,
           let restored = EditorSceneRestorationState.decoded(fromJSONString: sceneRestorationJSON) {
            model.apply(restored)
        }
        if let initialFile, !initialFile.path.isEmpty, model.document(forPath: initialFile.path) != nil {
            model.select(path: initialFile.path)
        }
    }

    private func persist() {
        sceneRestorationJSON = model.restorationState(layoutMode: lastLayoutMode).encodedJSONString
    }
}

/// Drop handling for the tab bar: a drop that lands *inside* the bar just
/// selects the file in the current window.
private struct TabBarDropDelegate: DropDelegate {
    let model: EditorWindowModel

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [UTType.data.identifier, UTType.plainText.identifier]).first else {
            return false
        }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.data.identifier) { data, _ in
            guard let data, let file = FileDropPolicy.fileReference(fromDraggedData: data) else { return }
            DispatchQueue.main.async { model.open(file) }
        }
        return true
    }

    func dropEntered(info: DropInfo) {}
    func dropExited(info: DropInfo) {}
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
}

/// Drop handling for the rest of the window: a dragged tab released outside
/// the tab bar opens in a new window; files dropped from the Files app are
/// imported into this window.
private struct WindowDropDelegate: DropDelegate {
    let model: EditorWindowModel
    let openInNewWindow: (FileReference) -> Void

    func performDrop(info: DropInfo) -> Bool {
        // Files dropped from another app: import here.
        for provider in info.itemProviders(for: [UTType.fileURL.identifier]) {
            provider.loadObject(ofClass: NSURL.self) { object, _ in
                guard let url = object as? URL else { return }
                DispatchQueue.main.async { _ = model.importFile(at: url) }
            }
            return true
        }
        // Our own dragged tabs/files: "drag a tab out" -> new window.
        guard let provider = info.itemProviders(for: [UTType.data.identifier, UTType.plainText.identifier]).first else {
            return false
        }
        provider.loadDataRepresentation(forTypeIdentifier: UTType.data.identifier) { data, _ in
            guard let data, let file = FileDropPolicy.fileReference(fromDraggedData: data) else { return }
            DispatchQueue.main.async {
                switch FileDropPolicy.action(for: file, isDropInsideTabBar: false) {
                case .openInNewWindow(let file):
                    openInNewWindow(file)
                case .selectInCurrentWindow(let file):
                    model.open(file)
                case .ignored:
                    break
                }
            }
        }
        return true
    }

    func dropEntered(info: DropInfo) {}
    func dropExited(info: DropInfo) {}
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
}
