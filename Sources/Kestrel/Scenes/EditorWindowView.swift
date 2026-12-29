import CoreTransferable
import KestrelLsp
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Snapshot of the caret symbol when the rename prompt opens, so the
/// sheet's async callback always renames the position the user asked
/// about even if the editor selection changes behind it.
private struct RemoteRenameContext: Identifiable {
    let id = UUID()
    var path: String
    var line: Int
    var column: Int
    var symbol: String
    var initialName: String
}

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
    /// Resolved Scratchpad root, so session capture knows when this
    /// window is rooted there (issue #71).
    @State private var scratchpadRoot: URL?
    /// Set by the hot action until the workspace switch lands on the
    /// Scratchpad root (or the unsaved-changes prompt is cancelled).
    @State private var pendingScratchpadRestore = false
    /// Whether the resolved Scratchpad is the local-only fallback
    /// (issue #73): the sidebar pin shows the stored-only banner.
    @State private var scratchpadIsLocalOnly = false
    /// Set by New Scratch File until the workspace switch lands on
    /// the Scratchpad root, then the timestamped file is created.
    @State private var pendingNewScratchFile = false
    /// The file an App Intent already created for a pending New
    /// Scratch File request, opened once the switch lands instead of
    /// creating a second file.
    @State private var pendingNewScratchFileURL: URL?
    /// Evicted iCloud files whose download was kicked off on open
    /// (issue #73); their rows show the downloading state until the
    /// metadata monitor reports them downloaded and they open.
    @State private var downloadingScratchpadPaths: Set<String> = []
    /// An iCloud-version conflict waiting on Keep mine / Use other /
    /// Keep both (issue #73).
    @State private var pendingICloudConflictPath: String?
    @State private var showICloudConflictConfirmation = false
    private let scratchpadStore = ScratchpadStore()
    private let scratchpadSessions = ScratchpadSessionStore()
    private let scratchpadMetadataMonitor = ScratchpadMetadataMonitor()
    /// Large-file banners the user dismissed, keyed by file path.
    /// Dismissing only hides the banner; features stay paused.
    @State private var dismissedLargeFileBanners: Set<String> = []

    /// Whether the explicit light theme is showing (issue #45).
    /// An explicit choice wins over the system contrast trait
    /// (the settings contract), so chrome follows it here too.
    private var isLightEditorTheme: Bool {
        editorSettings.theme == .light
    }

    /// Window chrome background (issue #5, light value issue
    /// #45): the hard-coded night colour normally, pure black
    /// under Increase Contrast, Kestrel Day under the explicit
    /// light theme — the same swap the Metal editor makes via
    /// `EditorAccessibilityThemeResolver`, so chrome and canvas
    /// change together.
    private var chromeBackground: Color {
        if isLightEditorTheme {
            return Color(editorRGBA: KestrelDayPalette.background)
        }
        return colorSchemeContrast == .increased
            ? .black
            : Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255)
    }

    /// Dock/panel chrome surface (desktop-chrome pass): a step
    /// darker than the editor canvas so the title bar, tab bar,
    /// sidebar, inspector and status line read as one Zed-style
    /// frame around the text instead of the same flat fill.
    /// Follows the explicit light theme (the day gutter colour),
    /// Increase Contrast (black), and the custom panel colour
    /// the run/terminal/search panels already hard-code.
    private var panelBackground: Color {
        SidebarChrome.panelBackground(
            isLightTheme: isLightEditorTheme,
            increasedContrast: colorSchemeContrast == .increased)
    }

    /// Vim chrome surfaces (issue #45): translucent white over
    /// dark chrome, translucent black over the light theme.
    private var vimChromeSurface: Color {
        isLightEditorTheme ? Color.black.opacity(0.07) : Color.white.opacity(0.07)
    }

    /// Which-Key popup surface + border for the active theme
    /// (issue #45).
    private var vimPopupBackground: Color {
        isLightEditorTheme
            ? Color(editorRGBA: KestrelDayPalette.gutterBackground)
            : Color(red: 0x1e / 255, green: 0x1f / 255, blue: 0x29 / 255)
    }

    private var vimPopupBorder: Color {
        isLightEditorTheme ? Color.black.opacity(0.14) : Color.white.opacity(0.14)
    }

    /// The current Vim mode's colour from the resolved theme's
    /// palette (issue #45), for the status-bar indicator.
    private var vimModeColor: Color {
        Color(editorRGBA: resolvedEditorTheme.vimPalette.color(for: vimUI.mode))
    }

    /// System contrast trait for the theme resolver (issue #32):
    /// SwiftUI's `colorSchemeContrast` mapped onto UIKit's enum so
    /// `EditorThemeKind.resolvedTheme` stays a pure UIKit-level
    /// function shared with the editor view's trait registration.
    private var accessibilityContrast: UIAccessibilityContrast {
        colorSchemeContrast == .increased ? .high : .normal
    }

    /// The concrete editor theme for the persisted choice
    /// (issue #32): Dracula by default via `.automatic`.
    private var resolvedEditorTheme: EditorFrameBuilder.Theme {
        editorSettings.theme.resolvedTheme(accessibilityContrast: accessibilityContrast)
    }

    /// Foreground for the plain-text fallbacks/preview (issue
    /// #5; light value issue #45).
    private var editorForeground: Color {
        if isLightEditorTheme {
            return Color(editorRGBA: KestrelDayPalette.foreground)
        }
        return colorSchemeContrast == .increased
            ? .white
            : Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255)
    }

    @StateObject private var remoteStore = RemoteHostStore(deferLoadUntilNeeded: true)
    // Additive change for issue #12: the source-control model lives
    // with the window so the sidebar badge and panel share state.
    @StateObject private var sourceControl = SourceControlModel()
    @StateObject private var cloneModel = RepositoryCloneModel()
    @StateObject private var remoteSession = RemoteWorkspaceSession()
    @State private var showCloneRepository = false
    @State private var showGitCredentials = false
    /// First-use SSH host-key trust prompts for task runs started
    /// from this window (workspace connects present from the picker,
    /// which owns its own coordinator).
    @StateObject private var hostKeyPrompts = RemoteHostKeyPromptCoordinator()
    @StateObject private var workspaceSession = WorkspaceSession()
    /// Run/build/test state for this window (issue #25): output
    /// streaming, problems, rerun-last.
    @StateObject private var taskRunner = TaskRunViewModel()
    @State private var showRunPanel = false
    /// Debugger state (issue #194): persisted breakpoints, live DAP
    /// session, launch configurations from the remote workspace.
    @StateObject private var debug = DebugWorkspaceModel()
    @State private var showDebugConfigPicker = false
    @State private var debugBreakpointSyncTask: Task<Void, Never>?
    /// Interactive remote terminal pane (issue #192): hosted by the
    /// window, wired to the connected remote workspace's daemon client.
    @StateObject private var terminalModel = RemoteTerminalModel()
    @State private var showTerminalPane = false
    @State private var showTaskPicker = false
    @State private var showCommandPalette = false
    // Editor polish (issue #32): persisted settings (app-wide, so
    // the shared store), Quick Open and Settings sheets, the
    // dirty-tab close confirmation, and the workspace file cache
    // Quick Open searches (refreshed each time it opens).
    @StateObject private var editorSettings = EditorSettingsStore.shared
    @State private var showQuickOpen = false
    @State private var showSettings = false
    @State private var showCloseConfirmation = false
    @State private var pendingClosePath: String?
    @State private var workspaceFileCache: [URL] = []
    // File browser robustness (issue #43): the tree store owns
    // async directory listings; the watcher reloads visible folders
    // and clean documents when files change outside Kestrel. The
    // pending-* state drives the switch-folder, delete and
    // save-conflict confirmations below.
    @StateObject private var treeStore = WorkspaceTreeStore()
    @State private var directoryWatcher = DirectoryWatcher()
    @State private var pendingCreation: FileCreationRequest?
    @State private var pendingWorkspaceOpen: PendingWorkspaceOpen?
    @State private var showWorkspaceSwitchConfirmation = false
    @State private var pendingDeleteURL: URL?
    @State private var showDeleteConfirmation = false
    @State private var pendingSaveConflictPath: String?
    @State private var showSaveConflictConfirmation = false
    // Unsaved changes + crash recovery (issue #50): the
    // external-change prompt (reload / keep mine / view diff) for
    // dirty buffers whose files changed on disk, the disk-state
    // tokens already prompted for (so a watcher burst asks once),
    // and the launch restore/discard sheet's state.
    @State private var pendingExternalConflictPath: String?
    @State private var pendingExternalVerdict: ExternalChangeVerdict = .conflict
    @State private var showExternalConflictConfirmation = false
    @State private var promptedExternalTokens: [String: String] = [:]
    @State private var externalDiffPath: String?
    @State private var showRecoverySheet = false
    @State private var recoverySheetEntries: [RecoveryEntry] = []
    @State private var didPresentRecovery = false

    /// A workspace switch waiting on the unsaved-changes decision.
    private enum PendingWorkspaceOpen {
        case folder(URL)
        case recent(RecentWorkspace)
        case closeWorkspace
    }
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
    /// The one bottom dock (desktop-chrome pass): run panel,
    /// terminal and project search used to stack as three
    /// fixed-height panes that ate the editor between them.
    /// They now share a single dock region with a tab strip —
    /// Zed/LazyVim style — and only one is visible at a time.
    /// The three `show*` bools stay the source of truth for
    /// visibility (shortcuts, palettes and run actions flip
    /// them); this only records which tab is frontmost.
    private enum BottomPanel: CaseIterable {
        case run, terminal, search
    }
    @State private var activeBottomPanel: BottomPanel?

    /// Frontmost dock panel: the recorded tab when its bool is
    /// still on, else the first visible panel (covers direct
    /// bool flips that bypass `showBottomPanel`).
    private var dockPanel: BottomPanel? {
        if let active = activeBottomPanel, isBottomPanelShown(active) {
            return active
        }
        if showRunPanel { return .run }
        if showTerminalPane { return .terminal }
        if showProjectSearch { return .search }
        return nil
    }

    private func isBottomPanelShown(_ panel: BottomPanel) -> Bool {
        switch panel {
        case .run: return showRunPanel
        case .terminal: return showTerminalPane
        case .search: return showProjectSearch
        }
    }

    /// Opens `panel` as the dock's frontmost (and only visible)
    /// panel, closing the other two.
    private func showBottomPanel(_ panel: BottomPanel) {
        activeBottomPanel = panel
        showRunPanel = panel == .run
        showTerminalPane = panel == .terminal
        showProjectSearch = panel == .search
    }

    /// ⌘J / ⌘` semantics for the dock: toggling the frontmost
    /// panel closes the dock; toggling another switches to it.
    private func toggleBottomPanel(_ panel: BottomPanel) {
        if dockPanel == panel {
            activeBottomPanel = nil
            showRunPanel = false
            showTerminalPane = false
            showProjectSearch = false
        } else {
            showBottomPanel(panel)
        }
    }
    @State private var findReplaceRequest: EditorFindReplaceRequest?
    @State private var caretCharIndex = 0
    /// Remote folder tasks run in; empty means "the selected
    /// host's first workspace root" (see `resolvedRemoteRoot`).
    @AppStorage("kestrel.run.remoteFolder") private var remoteFolder: String = ""
    @AppStorage("kestrel.run.hostID") private var selectedHostIDString: String = ""
    @State private var showFolderPicker = false
    @State private var showRemotePicker = false
    @State private var showRemoteSearch = false
    @State private var showCompletions = false
    @State private var completionItems: [RemoteCompletionItem] = []
    @State private var hoverCard: RemoteHoverInfo?
    @State private var hoverCardAnchor: CGPoint = .zero
    @State private var referenceItems: [RemoteReferenceItem] = []
    @State private var referenceSymbol = "References"
    @State private var showReferences = false
    @State private var renameContext: RemoteRenameContext?
    @State private var lspNotice: String?
    @State private var lspChangeTask: Task<Void, Never>?
    @State private var didScheduleDeferredStartup = false

    // Vim mode (issue #16): UI mirror + settings, the live Metal
    // view, and the picked-vimrc store.
    @StateObject private var vimUI = VimUIState()
    @State private var metalEditorRef = MetalEditorViewRef()
    @State private var showVimrcPicker = false
    private let vimrcStore = VimrcStore()
    @Environment(\.dismiss) private var dismissWindow

    public init(initialFile: FileReference? = nil) {
        self.initialFile = initialFile
        // Production windows get the real swap store (issue #50);
        // tests/previews construct the model directly without one.
        _model = StateObject(wrappedValue: EditorWindowModel(
            initialFile: initialFile,
            recoveryStore: EditorRecoveryStore.defaultStore()))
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
            // Issue #96: tier the toolbar by window width so Save
            // and the key actions never collapse into the overflow
            // at iPad Air widths (820pt portrait / 1180pt landscape)
            // or in narrower Stage Manager windows.
            let toolbarHasDirtySave = model.selectedDocument?.isDirty == true
                && model.selectedDocument?.path.hasPrefix("/") == true
            let toolbarVisibleActions = EditorToolbarPolicy.alwaysVisibleActions(
                containerWidth: Double(geometry.size.width),
                hasDirtySave: toolbarHasDirtySave,
                hasSelectedDocument: model.selectedDocument != nil)
            let toolbarOverflowActions = EditorToolbarPolicy.overflowActions(
                containerWidth: Double(geometry.size.width),
                hasDirtySave: toolbarHasDirtySave,
                hasSelectedDocument: model.selectedDocument != nil)

            VStack(spacing: 0) {
                titleBar(
                    mode: mode,
                    sidebarVisible: sidebarVisible,
                    visibleActions: toolbarVisibleActions,
                    overflowActions: toolbarOverflowActions)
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
                        // Issue #16: Which-Key popup floats over
                        // the editor's bottom-leading corner while
                        // a leader prefix is pending.
                        .overlay(alignment: .bottomLeading) {
                            whichKeyPopup
                        }
                    if inspectorVisible, mode == .regular || mode == .externalLarge {
                        Divider()
                        inspector(mode: mode)
                            .frame(width: mode.inspectorWidth)
                    }
                }
                // Issue #16: engine output list, then the ex/search
                // cmdline, above the status bar (Vim layout).
                if vimUI.isEnabled, !vimUI.outputLines.isEmpty,
                   let outputTitle = vimUI.outputTitle {
                    VimOutputPanelView(
                        title: outputTitle, lines: vimUI.outputLines,
                        backgroundColor: vimChromeSurface) {
                        vimUI.dismissOutput()
                    }
                    Divider()
                }
                if vimUI.isEnabled, let cmdline = vimUI.cmdlineDisplayText {
                    VimExLineView(
                        displayText: cmdline, backgroundColor: vimChromeSurface)
                    Divider()
                }
                // One bottom dock (desktop-chrome pass): a tab
                // strip over the frontmost panel at a single
                // height, instead of up to three stacked panes.
                // Vim output/ex line above stay transient
                // message-area residents, as in Neovim.
                if let dockPanel {
                    Divider()
                    VStack(spacing: 0) {
                        bottomDockTabStrip(active: dockPanel)
                        switch dockPanel {
                        case .run:
                            RunPanelView(
                                runner: taskRunner,
                                hosts: remoteStore.hosts,
                                selectedHostID: selectedRemoteHostID,
                                remoteFolder: $remoteFolder,
                                debug: debug,
                                onJumpToProblem: jumpToProblem,
                                onJumpToDebugLocation: revealDebugLocation,
                                onClose: { showRunPanel = false },
                                onConfigureHosts: { showRemoteHosts = true }
                            )
                        case .terminal:
                            TerminalPaneView(
                                model: terminalModel,
                                theme: resolvedEditorTheme,
                                isLight: isLightEditorTheme,
                                fontFamily: editorSettings.fontFamily,
                                fontSize: editorSettings.fontSize,
                                onRestart: { restartTerminal() },
                                onClose: { showTerminalPane = false }
                            )
                        case .search:
                            ProjectSearchPanelView(
                                model: projectSearchModel,
                                makeSearch: makeProjectSearchContext,
                                onJumpToHit: jumpToProjectHit,
                                onApplyReplacements: applyProjectReplacements,
                                onClose: { showProjectSearch = false }
                            )
                        }
                    }
                    .frame(height: 328)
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
            // Desktop-chrome pass: the system navigation bar is
            // gone — `titleBar` (in the VStack above) owns the
            // leading sidebar toggle, the centered search pill
            // and the tiered primary actions (issue #96 policy
            // unchanged), Zed-style. The NavigationStack stays
            // for sidebar pushes (Source Control, Remote Hosts),
            // which show their own bar with a back button.
            // Tab keyboard shortcuts (issue #32) still live in
            // `tabShortcutButtons` (background, below), never in
            // chrome: as visible items they filled the old bar
            // and pushed Save into the system overflow (#96).
            .toolbar(.hidden, for: .navigationBar)
            .background { tabShortcutButtons }
            .onAppear {
                // Session restore is on the first-frame path (it
                // picks the document the user sees), so it is
                // signposted as such (issue #9).
                LaunchProfiler.shared.withInterval(.sessionRestore) {
                    restoreIfNeeded()
                }
                model.softWrapEnabled = editorSettings.softWrapEnabled
                refreshAvailableTasks()
                lastLayoutMode = mode
                scheduleDeferredStartupIfNeeded()
                wireRemoteSession()
                wireDirectoryWatcher()
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--kestrel-uitest-debug-demo") {
                    debug.installUITestDemoSession()
                }
                #endif
                // Issue #73: resolve the Scratchpad once so the pin,
                // autosave, and recency ordering know its root; an
                // autosave refused over an external edit surfaces
                // the conflict prompt instead of overwriting.
                resolveScratchpadRoot()
                model.onAutosaveConflict = { _ in
                    presentExternalConflictsIfNeeded()
                    presentICloudConflictsIfNeeded()
                }
                // Issue #50: offer crash-recovered buffers left by
                // a previous run (after session restore, so a
                // restored dirty buffer wins the refusal guard).
                presentRecoveriesIfNeeded()
                if let pending = ScratchpadQuickActionCenter.shared.takePendingRequest() {
                    handleScratchpadQuickAction(
                        pending.action, createdFileURL: pending.createdFileURL)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .kestrelScratchpadQuickAction)) { note in
                guard ScratchpadQuickActionCenter.action(from: note) != nil else { return }
                // Claim the pending action so it is consumed exactly
                // once: when several windows receive this broadcast,
                // only the first one jumps. A cold launch misses the
                // notification entirely and takes the pending action
                // in `onAppear` above instead (issue #72).
                guard let pending = ScratchpadQuickActionCenter.shared.takePendingRequest() else {
                    return
                }
                // Prefer the claimed request's own handoff URL so two
                // queued actions can never pair one request's URL with
                // the other's action.
                let createdFileURL = pending.createdFileURL
                    ?? ScratchpadQuickActionCenter.createdFileURL(from: note)
                handleScratchpadQuickAction(pending.action, createdFileURL: createdFileURL)
            }
            .onChange(of: editorSettings.softWrapEnabled) { _, enabled in
                model.softWrapEnabled = enabled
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
                if showFindBar { bindFindModelToSelectedDocument() }
                if let path = model.selectedDocument?.path {
                    debug.resendBreakpoints(forPath: path)
                }
            }
            .onChange(of: model.selectedDocument?.text) { oldText, newText in
                // Attached document observers refresh matches and
                // highlights synchronously on every edit/replace/undo
                // (issue #182); only the snapshot fallback needs the
                // debounced path.
                if showFindBar, !findModel.isAttached { scheduleFindModelRefresh() }
                if let oldText, let newText, let path = model.selectedDocument?.path {
                    debug.documentTextDidChange(
                        path: path, oldText: oldText, newText: newText)
                }
                scheduleDebugBreakpointResync()
            }
            .onChange(of: model.documents) { _, documents in
                persist()
                scheduleRemoteLspSync()
                debug.syncDocumentTexts(documents)
            }
            .onChange(of: showTerminalPane) { _, visible in
                if visible { syncTerminal() }
            }
            .onChange(of: remoteSession.connectionState) { _, newState in
                syncTerminal()
                if case .connected = newState {} else { debug.connectionLost() }
            }
            .onChange(of: debug.stoppedLocation) { _, location in
                if let location { revealDebugLocation(location) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background || phase == .inactive {
                    persist()
                    // Issue #50: pending debounced swap writes land
                    // before the scene can be killed in background.
                    model.flushRecoveryWrites()
                    // Issue #73: Scratchpad autosaves flush on
                    // backgrounding too, so no edit rides the
                    // debounce deadline into a killed scene.
                    _ = model.flushAutosave()
                }
                // Issue #16: reload the vimrc when its file changed
                // while the app was away.
                if phase == .active, let text = vimrcStore.vimrcTextIfChanged() {
                    vimUI.requestVimrcLoad(text: text)
                }
                // Issue #43: files may have changed in other apps
                // (or a sync provider) while away — refresh the
                // visible tree and clean open documents. Dirty
                // buffers are never clobbered by this.
                if phase == .active {
                    treeStore.reloadLoadedDirectories()
                    _ = model.refreshCleanDocumentsFromDisk(
                        under: workspaceSession.openWorkspace?.url)
                    // Issue #50: dirty buffers whose files changed
                    // while away get the reload/keep/diff prompt.
                    presentExternalConflictsIfNeeded()
                    presentICloudConflictsIfNeeded()
                }
            }
        }
        }
        .sheet(isPresented: $showFolderPicker) {
            WorkspaceFolderPicker(
                onPick: { url in
                    showFolderPicker = false
                    requestOpenFolder(url)
                },
                onCancel: { showFolderPicker = false }
            )
        }
        .sheet(isPresented: $showCloneRepository) {
            CloneRepositoryView(model: cloneModel) { destination in
                requestOpenFolder(destination)
            }
        }
        .sheet(isPresented: $showGitCredentials, onDismiss: {
            attachSourceControlRemote()
        }) {
            NavigationStack {
                GitCredentialsView()
                    .environmentObject(remoteStore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showGitCredentials = false }
                                .accessibilityIdentifier("gitCredentials.done")
                        }
                    }
            }
        }
        .sheet(isPresented: $showRemotePicker) {
            RemoteWorkspacePickerView(
                session: remoteSession,
                hostStore: remoteStore
            ) {
                showRemotePicker = false
                if let workspace = remoteSession.openWorkspace {
                    // Keep the run panel's host/folder in step with the
                    // workspace that just opened (remote random tasks).
                    selectedHostIDString = workspace.host.id.uuidString
                    remoteFolder = workspace.rootPath
                }
                refreshAvailableTasks()
            }
        }
        .sheet(isPresented: $showRemoteSearch) {
            RemoteSearchView(session: remoteSession) { hit in
                openRemoteFile(hit.path)
            }
        }
        .sheet(isPresented: $showCompletions) {
            RemoteCompletionSheet(items: completionItems) { item in
                insertCompletion(item)
            }
        }
        .sheet(isPresented: $showReferences) {
            RemoteReferencesView(symbol: referenceSymbol, items: referenceItems) { item in
                jumpToRemoteReference(item)
            }
        }
        .sheet(item: $renameContext) { context in
            RemoteRenameSheet(symbol: context.symbol, initialName: context.initialName) { newName in
                await performRename(context: context, newName: newName)
            }
        }
        .fileImporter(
            isPresented: $showVimrcPicker,
            allowedContentTypes: [.plainText],
            allowsMultipleSelection: false
        ) { result in
            handleVimrcPick(result)
        }
        .sheet(isPresented: $showDebugConfigPicker) {
            DebugConfigPickerView(
                configurations: debug.launchConfigurations,
                errorMessage: debug.launchConfigError,
                explanation: LaunchConfiguration.builtInExplanation,
                onStart: { configuration in
                    startDebug(with: configuration)
                },
                onCancel: { showDebugConfigPicker = false }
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
            // Floating-palette sizing (desktop-chrome pass):
            // a fixed-height card, no grabber — the content's
            // own × and Esc dismiss it.
            .presentationDetents([.height(440)])
            .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showQuickOpen) {
            QuickOpenView(
                recents: model.recentFiles.recents,
                openDocuments: model.documents,
                workspaceFiles: workspaceFileCache,
                onPick: openQuickOpenItem,
                onDismiss: { showQuickOpen = false }
            )
            .presentationDetents([.height(440)])
            .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                EditorSettingsView(store: editorSettings, vimUI: vimUI)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showSettings = false }
                        }
                    }
            }
        }
        .alert(
            "Close Without Saving?",
            isPresented: $showCloseConfirmation
        ) {
            Button("Close Without Saving", role: .destructive) {
                confirmClosePendingTab()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let path = pendingClosePath,
               let document = model.document(forPath: path) {
                Text("“\(document.displayName)” has unsaved changes. "
                    + "Closing the tab will discard them.")
            }
        }
        // Issue #43: switching/closing the workspace with unsaved
        // edits in the current folder asks first — save everything,
        // switch anyway (tabs stay open), or stay put.
        .alert(
            "Unsaved Changes",
            isPresented: $showWorkspaceSwitchConfirmation
        ) {
            Button(pendingWorkspaceOpenIsClose ? "Save & Close" : "Save & Switch") {
                Task {
                    if await saveAllDirtyDocuments() {
                        performPendingWorkspaceOpen()
                    } else {
                        pendingWorkspaceOpen = nil
                        pendingScratchpadRestore = false
                        pendingNewScratchFile = false
                        pendingNewScratchFileURL = nil
                        workspaceSession.errorMessage =
                            "Couldn't save all unsaved changes. "
                            + "Resolve the flagged tabs (a file may have changed on disk), then try again."
                    }
                }
            }
            Button(
                pendingWorkspaceOpenIsClose ? "Close Without Saving" : "Switch Without Saving",
                role: .destructive
            ) {
                performPendingWorkspaceOpen()
            }
            Button("Cancel", role: .cancel) {
                pendingWorkspaceOpen = nil
                pendingScratchpadRestore = false
                pendingNewScratchFile = false
                pendingNewScratchFileURL = nil
            }
        } message: {
            Text(workspaceSwitchMessage)
        }
        // Issue #43: deleting from the file browser confirms first,
        // calling out any unsaved buffer edits that would be lost.
        .alert(
            "Delete Item?",
            isPresented: $showDeleteConfirmation
        ) {
            Button("Delete", role: .destructive) {
                performPendingDelete()
            }
            Button("Cancel", role: .cancel) { pendingDeleteURL = nil }
        } message: {
            if let url = pendingDeleteURL {
                Text(deleteConfirmationText(for: url))
            }
        }
        // Issue #43: the file changed on disk under a dirty buffer.
        // Saving never silently overwrites it — the user picks
        // overwrite (buffer wins) or reload (disk wins).
        .alert(
            "File Changed on Disk",
            isPresented: $showSaveConflictConfirmation
        ) {
            Button("Overwrite Disk Version", role: .destructive) {
                if let path = pendingSaveConflictPath {
                    _ = model.saveDocument(forPath: path, forceOverwrite: true)
                }
                pendingSaveConflictPath = nil
            }
            Button("Reload Disk Version") {
                if let path = pendingSaveConflictPath {
                    _ = model.reloadDocumentFromDisk(forPath: path)
                }
                pendingSaveConflictPath = nil
            }
            Button("Cancel", role: .cancel) { pendingSaveConflictPath = nil }
        } message: {
            if let path = pendingSaveConflictPath {
                Text("“\((path as NSString).lastPathComponent)” changed on disk "
                    + "since you opened it. Saving now would overwrite those changes.")
            }
        }
        // Issue #50: a dirty buffer's file changed on disk outside
        // a save (watcher/foreground detection). The user picks
        // reload (disk wins, edits discarded), keep mine (buffer
        // wins; the save-time guard above still arbitrates), or
        // view diff first. Deleted files offer discard instead of
        // reload — there is nothing to reload.
        .alert(
            "File Changed on Disk",
            isPresented: $showExternalConflictConfirmation
        ) {
            if pendingExternalVerdict != .deleted {
                Button("Reload Disk Version") {
                    if let path = pendingExternalConflictPath {
                        _ = model.reloadDocumentFromDisk(forPath: path)
                    }
                    pendingExternalConflictPath = nil
                }
            }
            if pendingExternalVerdict != .deleted,
               let path = pendingExternalConflictPath,
               model.isInScratchpad(path) {
                // Issue #73: Scratchpad conflicts never lose a
                // version — the disk copy is kept beside the file.
                Button("Keep Both") {
                    performKeepBoth(forPath: path)
                    pendingExternalConflictPath = nil
                }
                .accessibilityHint(
                    "Saves your version as the file and keeps the other version beside it")
            }
            Button("View Diff") {
                externalDiffPath = pendingExternalConflictPath
                pendingExternalConflictPath = nil
            }
            if pendingExternalVerdict == .deleted {
                if let path = pendingExternalConflictPath,
                   model.isInScratchpad(path) {
                    // Issue #69 §7: a vanished scratch file keeps its
                    // buffer and offers to write it back to the pad.
                    Button("Save Again to Scratchpad") {
                        if let path = pendingExternalConflictPath {
                            _ = model.saveDocument(forPath: path)
                        }
                        pendingExternalConflictPath = nil
                    }
                }
                Button("Discard & Close Tab", role: .destructive) {
                    if let path = pendingExternalConflictPath,
                       !model.closeDocument(forPath: path) {
                        workspaceSession.errorMessage =
                            "Couldn't close “\((path as NSString).lastPathComponent)”."
                    }
                    pendingExternalConflictPath = nil
                }
            }
            Button("Keep Mine", role: .cancel) {
                pendingExternalConflictPath = nil
            }
        } message: {
            if let path = pendingExternalConflictPath {
                let name = (path as NSString).lastPathComponent
                if pendingExternalVerdict == .deleted {
                    Text("“\(name)” was deleted on disk. Your unsaved "
                        + "edits are safe in the buffer — saving recreates the file.")
                } else {
                    Text("“\(name)” changed on disk since you saved, "
                        + "and your buffer has unsaved edits too. Reloading "
                        + "discards your edits; keeping yours asks again "
                        + "before overwriting on save.")
                }
            }
        }
        // Issue #73: iCloud reports an unresolved conflicting
        // version of a Scratchpad file. Never auto-picked: Keep
        // mine saves the buffer, Use other reloads the disk copy,
        // Keep both preserves the disk copy beside the file.
        .alert(
            "Conflicting Version in iCloud",
            isPresented: $showICloudConflictConfirmation
        ) {
            Button("Keep Mine") {
                if let path = pendingICloudConflictPath {
                    // Only mark resolved after the winning text is
                    // actually on disk; a failed write keeps every
                    // version so nothing is lost.
                    if model.saveDocument(forPath: path, forceOverwrite: true) {
                        ScratchpadConflictResolver.removeOtherVersions(
                            at: URL(fileURLWithPath: path))
                    } else {
                        workspaceSession.errorMessage =
                            "Couldn't save “\((path as NSString).lastPathComponent)”. "
                            + "The conflicting version was kept."
                    }
                }
                pendingICloudConflictPath = nil
            }
            Button("Use Other") {
                if let path = pendingICloudConflictPath {
                    let url = URL(fileURLWithPath: path)
                    if let otherText = ScratchpadConflictResolver.otherVersionText(at: url),
                       model.useOtherConflictVersion(forPath: path, text: otherText) {
                        ScratchpadConflictResolver.removeOtherVersions(at: url)
                    } else {
                        workspaceSession.errorMessage =
                            "Couldn't read the other version of "
                            + "“\((path as NSString).lastPathComponent)”. "
                            + "Both versions were kept."
                    }
                }
                pendingICloudConflictPath = nil
            }
            Button("Keep Both") {
                if let path = pendingICloudConflictPath {
                    let url = URL(fileURLWithPath: path)
                    if let otherText = ScratchpadConflictResolver.otherVersionText(at: url) {
                        if performKeepBoth(forPath: path, otherText: otherText) {
                            ScratchpadConflictResolver.removeOtherVersions(at: url)
                        }
                    } else {
                        workspaceSession.errorMessage =
                            "Couldn't read the other version of "
                            + "“\((path as NSString).lastPathComponent)”. "
                            + "Both versions were kept."
                    }
                }
                pendingICloudConflictPath = nil
            }
            Button("Later", role: .cancel) { pendingICloudConflictPath = nil }
        } message: {
            if let path = pendingICloudConflictPath {
                Text("“\((path as NSString).lastPathComponent)” has a conflicting "
                    + "version from another device. Keeping both saves yours "
                    + "as the file and keeps the other version beside it.")
            }
        }
        .sheet(item: externalDiffItem) { item in
            ExternalChangeDiffView(
                path: item.path,
                bufferText: model.document(forPath: item.path)?.text ?? "",
                onReload: {
                    _ = model.reloadDocumentFromDisk(forPath: item.path)
                    externalDiffPath = nil
                },
                onClose: { externalDiffPath = nil }
            )
        }
        .sheet(isPresented: $showRecoverySheet) {
            RecoveryRestoreView(
                entries: recoverySheetEntries,
                onRestore: { entry in
                    restoreRecoveryEntry(entry)
                },
                onDiscard: { entry in
                    _ = model.recoveryStore?.discard(id: entry.id)
                    recoverySheetEntries.removeAll { $0.id == entry.id }
                    if recoverySheetEntries.isEmpty { showRecoverySheet = false }
                },
                onDiscardAll: {
                    for entry in recoverySheetEntries {
                        _ = model.recoveryStore?.discard(id: entry.id)
                    }
                    recoverySheetEntries = []
                    showRecoverySheet = false
                },
                onClose: { showRecoverySheet = false }
            )
        }
        .sheet(item: $pendingCreation) { request in
            FileNamePromptView(
                title: request.title,
                subtitle: "In “\(request.directory.lastPathComponent)”",
                initialName: "",
                submitTitle: "Create",
                directory: request.directory
            ) { name in
                performCreateEntry(in: request.directory, isFolder: request.isFolder, name: name)
            }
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
        .remoteHostKeyPromptSheet(coordinator: hostKeyPrompts)
        .onAppear {
            // S9 source-control cutover: wire the app's Keychain SSH
            // identities, known-hosts pins and host-key prompt into the
            // pure-Swift git transport.
            attachSourceControlRemote()
        }
        // Load the repository status as soon as a workspace opens so
        // the sidebar's Source Control badge is truthful before the
        // panel is ever visited (it used to read 0 until refreshed).
        .task(id: workspaceSession.openWorkspace?.url) {
            await sourceControl.load(root: workspaceSession.openWorkspace?.url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gitCredentialsChanged)) { _ in
            attachSourceControlRemote()
        }
        .onChange(of: workspaceSession.openWorkspace?.url) { _, newURL in
            refreshAvailableTasks()
            // Issue #43: a new folder starts with an empty tree and
            // a fresh watch set.
            treeStore.reset()
            // Issue #98: the sidebar's WorkspaceTreeSection `.task`
            // can begin loading the new root before this handler
            // runs; reset() then cancels that load and clears its
            // state, leaving the tree blank until an unrelated
            // re-render restarts the task (the accessibility audit's
            // Dynamic Type pass did that mid-audit, inserting rows
            // while it queried the tree). Start the new root's load
            // after the reset so ordering cannot drop it; the task's
            // loadIfNeeded is then a no-op.
            if let newURL {
                treeStore.reload(newURL)
            }
            updateDirectoryWatch()
            restoreScratchpadSessionIfRequested(opened: newURL)
            // Issue #73: a New Scratch File requested from another
            // workspace creates its timestamped file once the
            // Scratchpad root has landed.
            if pendingNewScratchFile, let newURL, let root = scratchpadRoot,
               ScratchpadHotAction.relationship(
                   currentWorkspace: newURL, scratchpadRoot: root) == .root {
                pendingNewScratchFile = false
                openPendingOrNewScratchFile(at: root)
            }
        }
        .onChange(of: treeStore.expandedDirectoryPaths) { _, _ in
            updateDirectoryWatch()
        }
        // Keep the settings blob's vimEnabled mirror truthful
        // (issue #32): VimUIState.isEnabled (issue #16) is the
        // source of truth, toggled from the inspector, palette,
        // or settings sheet — all paths converge here.
        .onChange(of: vimUI.isEnabled) { _, newValue in
            if editorSettings.vimEnabled != newValue {
                editorSettings.vimEnabled = newValue
            }
        }
        .onAppear {
            editorSettings.vimEnabled = vimUI.isEnabled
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
        // The window follows the editor theme's appearance
        // (issue #45): light only under the explicit light theme;
        // every dark choice (including `.automatic`, whose
        // resolved themes are the dark set) stays dark as before.
        .preferredColorScheme(isLightEditorTheme ? .light : .dark)
    }

    /// Tab keyboard shortcuts (issue #32): ⌘1–⌘9 select by
    /// position, ⌘]/⌘[ step through tabs (wrapping, in the
    /// model), ⌘W closes (confirming when dirty), plus ⌘J for
    /// the Run panel when the editor is not first responder
    /// (issue #85; the editor keymap handles it while editing —
    /// whichever sees the chord first handles it exactly once).
    ///
    /// These buttons exist only for the hardware keyboard and
    /// the hold-⌘ discoverability overlay. They used to be
    /// hidden toolbar items, but each still reserved a ~40pt
    /// navigation-bar slot, and thirteen of them filled the
    /// bar at iPad Air width and pushed Save into the system
    /// overflow (issue #96). In the background they take no
    /// bar space; SwiftUI still collects their shortcuts
    /// scene-wide.
    private var tabShortcutButtons: some View {
        HStack(spacing: 0) {
            ForEach(1...9, id: \.self) { tabNumber in
                Button {
                    model.selectDocument(atIndex: tabNumber - 1)
                } label: {
                    Label("Tab \(tabNumber)", systemImage: "\(tabNumber).circle")
                }
                .keyboardShortcut(
                    KeyEquivalent(Character("\(tabNumber)")), modifiers: .command)
                .hidden()
                .accessibilityHidden(true)
            }
            Button {
                model.selectNextDocument()
            } label: {
                Label("Next Tab", systemImage: "chevron.right")
            }
            .keyboardShortcut("]", modifiers: .command)
            .hidden()
            .accessibilityHidden(true)
            Button {
                model.selectPreviousDocument()
            } label: {
                Label("Previous Tab", systemImage: "chevron.left")
            }
            .keyboardShortcut("[", modifiers: .command)
            .hidden()
            .accessibilityHidden(true)
            Button {
                requestCloseSelectedTab()
            } label: {
                Label("Close Tab", systemImage: "xmark")
            }
            .keyboardShortcut("w", modifiers: .command)
            .hidden()
            .accessibilityHidden(true)
            Button {
                toggleBottomPanel(.run)
            } label: {
                Label("Toggle Run Panel", systemImage: "terminal")
            }
            .keyboardShortcut("j", modifiers: .command)
            .hidden()
            .accessibilityHidden(true)
            Button {
                toggleBottomPanel(.terminal)
            } label: {
                Label("Toggle Terminal", systemImage: "apple.terminal")
            }
            .keyboardShortcut("`", modifiers: .command)
            .hidden()
            .accessibilityHidden(true)
            Button {
                toggleBottomPanel(.terminal)
            } label: {
                Label("Toggle Terminal", systemImage: "apple.terminal")
            }
            .keyboardShortcut("\\", modifiers: .command)
            .hidden()
            .accessibilityHidden(true)
            Button {
                toggleBreakpointAtCaret()
            } label: {
                Label("Toggle Breakpoint", systemImage: "smallcircle.filled.circle")
            }
            .keyboardShortcut("b", modifiers: [.command, .option])
            .hidden()
            .accessibilityHidden(true)
            Button {
                requestHover()
            } label: {
                Label("Show Hover", systemImage: "text.bubble")
            }
            .keyboardShortcut("h", modifiers: [.control, .command])
            .hidden()
            .accessibilityHidden(true)
            Button {
                goToDefinition()
            } label: {
                Label("Go to Definition", systemImage: "arrow.turn.down.right")
            }
            .keyboardShortcut("d", modifiers: [.control, .command])
            .hidden()
            .accessibilityHidden(true)
            Button {
                requestReferences()
            } label: {
                Label("Find References", systemImage: "link")
            }
            .keyboardShortcut("r", modifiers: [.control, .command])
            .hidden()
            .accessibilityHidden(true)
            Button {
                requestRename()
            } label: {
                Label("Rename Symbol", systemImage: "pencil")
            }
            .keyboardShortcut("n", modifiers: [.control, .command])
            .hidden()
            .accessibilityHidden(true)
            if ProcessInfo.processInfo.arguments.contains("--kestrel-uitest-wrap-toggle") {
                // UI-test seam (issue #181): toggle the selected document's
                // engine soft-wrap flag so the live wrap-toggle full-redraw
                // path can be driven through the real app.
                Button {
                    guard let path = model.selectedFileID,
                          let document = model.nativeDocument(forPath: path)
                    else { return }
                    document.editor.setWrapEnabled(
                        !document.editor.config.wrapEnabled)
                } label: {
                    Label("Toggle Wrap", systemImage: "arrow.triangle.swap")
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .hidden()
                .accessibilityHidden(true)
            }
        }
        .frame(width: 0, height: 0)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: - Toolbar actions (issue #96)
    //
    // Each action is one helper so the tiered toolbar
    // (EditorToolbarPolicy) renders it either directly in the
    // primary group or inside the More menu — never both.
    // Shortcuts and accessibility identifiers are unchanged from
    // the pre-tiering inline buttons.

    private func saveToolbarButton(for selected: EditorDocument, iconOnly: Bool = false) -> some View {
        Button {
            saveSelectedDocument()
        } label: {
            menuTriggerLabel(title: "Save", systemImage: "square.and.arrow.down", iconOnly: iconOnly)
        }
        .keyboardShortcut("s", modifiers: .command)
        .accessibilityLabel("Save file")
        .accessibilityHint("Writes changes back to \(selected.displayName)")
        .accessibilityIdentifier("toolbar.save")
    }

    private func openScratchpadToolbarButton(iconOnly: Bool = false) -> some View {
        Button {
            openScratchpad()
        } label: {
            menuTriggerLabel(title: "Open Scratchpad", systemImage: "square.and.pencil", iconOnly: iconOnly)
        }
        .keyboardShortcut("j", modifiers: [.command, .shift])
        .accessibilityLabel("Open Scratchpad")
        .accessibilityHint("Opens the Scratchpad folder and restores its tabs")
        .accessibilityIdentifier("toolbar.openScratchpad")
    }

    private var openFolderToolbarButton: some View {
        Button {
            showFolderPicker = true
        } label: {
            Label("Open Folder", systemImage: "folder.badge.plus")
        }
        .accessibilityLabel("Open folder")
        .accessibilityHint("Choose a folder from Files to open as a workspace")
        .accessibilityIdentifier("toolbar.openFolder")
    }

    private var newWindowToolbarButton: some View {
        Button {
            openWindow(id: SceneID.editor.rawValue)
        } label: {
            Label("New Window", systemImage: "macwindow.badge.plus")
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
        .accessibilityLabel("Open a new editor window")
    }

    private func openInNewWindowToolbarButton(for selected: EditorDocument) -> some View {
        Button {
            openFileInNewWindow(FileReference(path: selected.path))
        } label: {
            Label("Open in New Window", systemImage: "arrow.up.forward.square")
        }
        .accessibilityLabel("Open \(selected.displayName) in a new window")
    }

    // Run / build / test (issue #25). Shortcuts follow the Xcode
    // convention: ⌘R run, ⌘B build, ⌘U test, ⌘⇧R rerun last,
    // ⌘J toggle panel (lives in the editor keymap, issue #85 —
    // a menu-item shortcut does not fire while the Metal editor
    // owns the key chain), ⌘⇧P palette.
    /// Menu trigger label: a real `Label` in menus (where its
    /// text belongs), a bare image in the title bar. An
    /// icon-only `Label` still carries a hidden text node that
    /// the accessibility audit flags as clipped (null element);
    /// a bare image has no text node to flag.
    @ViewBuilder
    private func menuTriggerLabel(
        title: String, systemImage: String, iconOnly: Bool
    ) -> some View {
        if iconOnly {
            Image(systemName: systemImage)
        } else {
            Label(title, systemImage: systemImage)
        }
    }

    private func runMenuToolbarButton(iconOnly: Bool = false) -> some View {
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
                startDebuggingFlow()
            } label: {
                Label("Start Debugging…", systemImage: "ladybug")
            }
            Button {
                Task { await debug.stopDebugging() }
            } label: {
                Label("Stop Debugging", systemImage: "stop.fill")
            }
            .disabled(!debug.isActive)
            Button {
                toggleBreakpointAtCaret()
            } label: {
                Label("Toggle Breakpoint", systemImage: "smallcircle.filled.circle")
            }
            Divider()
            Button {
                refreshAvailableTasks()
                showTaskPicker = true
            } label: {
                Label("All Tasks…", systemImage: "list.bullet")
            }
            Button {
                toggleBottomPanel(.run)
            } label: {
                Label(dockPanel == .run ? "Hide Run Panel" : "Show Run Panel",
                      systemImage: "terminal")
            }
        } label: {
            menuTriggerLabel(title: "Run", systemImage: "play.fill", iconOnly: iconOnly)
        }
        .accessibilityLabel("Run, build, or test a task")
        .accessibilityIdentifier("toolbar.runMenu")
    }

    // Interactive remote terminal (issue #192): overflow toolbar
    // item (More menu) plus the scene-wide ⌘` shortcut button and
    // editor keymap binding; all three toggle the same pane.
    private var terminalToolbarButton: some View {
        Button {
            toggleBottomPanel(.terminal)
        } label: {
            Label(dockPanel == .terminal ? "Hide Terminal" : "Show Terminal",
                  systemImage: "terminal")
        }
        .accessibilityLabel(dockPanel == .terminal ? "Hide terminal" : "Show terminal")
        .accessibilityIdentifier("toolbar.terminal")
    }

    // Find / project search (issue #37). The menu shortcuts
    // mirror the Metal view's keymap (⌘F, ⌘G, ⌘⇧G, ⌘⇧F):
    // whichever responder sees the chord first handles it
    // exactly once, so the editor, the find fields and this
    // menu all drive the same actions.
    private func findMenuToolbarButton(iconOnly: Bool = false) -> some View {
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
                showBottomPanel(.search)
            } label: {
                Label("Search in Files…", systemImage: "folder.badge.magnifyingglass")
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
        } label: {
            menuTriggerLabel(title: "Find", systemImage: "magnifyingglass", iconOnly: iconOnly)
        }
        .accessibilityLabel("Find and search")
        .accessibilityIdentifier("toolbar.findMenu")
    }

    private func commandPaletteToolbarButton(iconOnly: Bool = false) -> some View {
        Button {
            refreshAvailableTasks()
            showCommandPalette = true
        } label: {
            menuTriggerLabel(title: "Command Palette", systemImage: "command", iconOnly: iconOnly)
        }
        .keyboardShortcut("p", modifiers: [.command, .shift])
        .accessibilityLabel("Open command palette")
        .accessibilityIdentifier("toolbar.commandPalette")
    }

    // Quick Open (issue #32): ⌘P jumps to any recent file, open
    // tab, or workspace file.
    private func goToFileToolbarButton(iconOnly: Bool = false) -> some View {
        Button {
            openQuickOpen()
        } label: {
            menuTriggerLabel(title: "Go to File", systemImage: "doc.magnifyingglass", iconOnly: iconOnly)
        }
        .keyboardShortcut("p", modifiers: .command)
        .accessibilityLabel("Go to file")
        .accessibilityHint("Search recent files, open tabs, and workspace files")
        .accessibilityIdentifier("toolbar.goToFile")
    }

    private var settingsToolbarButton: some View {
        Button {
            showSettings = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .keyboardShortcut(",", modifiers: .command)
        .accessibilityLabel("Editor settings")
    }

    private var inspectorToolbarButton: some View {
        Button {
            showInspector.toggle()
        } label: {
            Label("Inspector", systemImage: "sidebar.right")
        }
        .accessibilityLabel("Toggle inspector")
    }

    // MARK: - Panes

    private var sidebar: some View {
        List(selection: Binding(
            get: { model.selectedFileID },
            set: { if let id = $0 { model.select(path: id) } }
        )) {
            // Pinned Scratchpad (issue #73): above everything else in
            // the sidebar, with its "+" for a promptless new file.
            ScratchpadPinSection(
                isCurrentWorkspace: isScratchpadWorkspaceCurrent,
                isLocalOnly: scratchpadIsLocalOnly,
                onOpenScratchpad: openScratchpad,
                onNewScratchFile: { newScratchFile() }
            )
            if remoteSession.openWorkspace != nil {
                RemoteTreeSection(
                    session: remoteSession,
                    selectedPath: model.selectedFileID,
                    onOpenOther: { showRemotePicker = true },
                    onSelectFile: openRemoteFile,
                    onSearch: { showRemoteSearch = true }
                )
            } else if workspaceSession.openWorkspace != nil {
                WorkspaceTreeSection(
                    session: workspaceSession,
                    store: treeStore,
                    onOpenFolder: { showFolderPicker = true },
                    onRequestCloseWorkspace: requestCloseWorkspace,
                    onSelectFile: openWorkspaceFile,
                    onNewFile: { directory in
                        pendingCreation = FileCreationRequest(directory: directory, isFolder: false)
                    },
                    onNewFolder: { directory in
                        pendingCreation = FileCreationRequest(directory: directory, isFolder: true)
                    },
                    onRename: performRenameEntry,
                    onRequestDelete: requestDeleteEntry,
                    scratchpadRoot: scratchpadRoot,
                    onNewScratchFile: { newScratchFile() },
                    onOpenAsWorkspace: { url in requestOpenFolder(url) }
                )
            } else {
                WorkspaceEmptySection(
                    session: workspaceSession,
                    onOpenFolder: { showFolderPicker = true },
                    onClone: { showCloneRepository = true }
                )
                RecentWorkspacesSection(session: workspaceSession, onOpenRecent: requestOpenRecent)
            }
            // Every open document, starter samples included —
            // the title must not claim they're all Advent of Code
            // (issue #83).
            // Issue #116: sidebar section headers are ordinary header
            // rows (native List section headers fail the strict
            // Dynamic Type audit at iPad Air width).
            Section {
                SidebarSectionHeaderRow(title: "Open Documents")
                ForEach(model.documents) { document in
                    let title = model.tabDisplayName(forPath: document.path)
                    let isSelected = document.id == model.selectedFileID
                    // Hidden icon + direct Text (issue #98 shape),
                    // single-line middle truncation: a wrapped
                    // disambiguated path at the list's bottom edge
                    // audits as contrast-clipped in full-plan runs.
                    HStack(spacing: 6) {
                        Image(systemName: document.reference.symbolName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(title)
                            .font(.subheadline)
                            .foregroundStyle(SidebarChrome.foreground(
                                isLightTheme: isLightEditorTheme,
                                increasedContrast: colorSchemeContrast == .increased))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                            // Issue #84: a bare filename is not a
                            // human-readable label ("solution.py"
                            // fails the audit); spell the action
                            // out like the file-tree rows do.
                            .accessibilityLabel(
                                document.isDirty
                                    ? "Open file \(title), unsaved changes"
                                    : "Open file \(title)")
                    }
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
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                    .listRowSeparator(.hidden)
                    .listRowBackground(
                        isSelected ? Color.primary.opacity(0.12) : panelBackground)
                }
            }
            Section {
                SidebarSectionHeaderRow(title: "Development")
                // Additive change for issue #12: source-control panel
                // (Sources/Kestrel/SourceControl/) driven by the open
                // workspace folder.
                NavigationLink {
                    SourceControlPanel(
                        model: sourceControl,
                        workspaceRoot: workspaceSession.openWorkspace?.url,
                        onOpenFolder: { showFolderPicker = true },
                        onClone: { showCloneRepository = true },
                        onShowCredentials: { showGitCredentials = true }
                    )
                } label: {
                    // Issue #98: a `Label` inside a sidebar List
                    // NavigationLink left the StaticText partially
                    // unsupported in the strict Dynamic Type audit
                    // ("Source Control" when the row is on screen);
                    // the hidden icon + directly-styled Text with an
                    // explicit label is the passing sidebar-row shape
                    // (see DirectoryRow).
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Source Control")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Source Control")
                    }
                }
                .badge(sourceControl.changeCount)
                .accessibilityIdentifier("sidebar.sourceControl")
                .accessibilityLabel("Source Control, \(sourceControl.changeCount) changes")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                Button {
                    showGitCredentials = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "key")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Credentials & SSH Keys")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Credentials and SSH keys")
                    }
                }
                .accessibilityIdentifier("sidebar.gitCredentials")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
            }
            // Issue #84: Remote Hosts gets its own section — as the
            // second NavigationLink in one section its text stayed
            // on a non-scaling font in the accessibility audit
            // (whichever link sits second fails), so each link is
            // now first in its section.
            Section {
                NavigationLink {
                    RemoteHostsView()
                        .environmentObject(remoteStore)
                } label: {
                    // Issue #98: direct scalable text (not Label), same
                    // sidebar-row shape as Source Control above.
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Remote Hosts")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Remote Hosts")
                    }
                }
                .accessibilityIdentifier("sidebar.remoteHosts")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                // Issue #98/#259: direct scalable Text (not Label),
                // same sidebar-row shape as Source Control above —
                // Label rows here fail the strict Dynamic Type audit
                // ("Open Remote Folder…" was flagged on the direct-
                // launch audit screen, issue #259).
                Button {
                    showRemotePicker = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("Open Remote Folder…")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Open Remote Folder…")
                    }
                }
                .accessibilityLabel("Open a folder on a remote host")
                .accessibilityIdentifier("sidebar.openRemoteFolder")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                Button {
                    openWindow(id: SceneID.editor.rawValue)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "macwindow.badge.plus")
                            .font(.subheadline)
                            .accessibilityHidden(true)
                        Text("New Editor Window")
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("New Editor Window")
                    }
                }
                .accessibilityLabel("Open a new editor window")
                .accessibilityIdentifier("sidebar.newEditorWindow")
                .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                .listRowSeparator(.hidden)
                if remoteSession.isConnected {
                    Button {
                        showRemoteSearch = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.subheadline)
                                .accessibilityHidden(true)
                            Text("Search on Host…")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("Search on Host…")
                        }
                    }
                    .accessibilityLabel("Search files on the remote host")
                    .accessibilityIdentifier("sidebar.remoteSearch")
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 8))
                    .listRowSeparator(.hidden)
                }
            }
        }
        // Plain, not .sidebar (desktop-chrome pass): the sidebar
        // style renders sections as rounded inset cards with
        // tall rows — the "pilled" iPad look. Plain list rows are
        // flush full-width with per-row insets/separators below,
        // like a Zed project panel.
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(panelBackground)
        .accessibilityLabel("Files")
    }

    /// Hit size for title-bar icon buttons: desktop-dense
    /// (32pt) normally, the full 44pt at accessibility Dynamic
    /// Type sizes, matching the tab bar's contract.
    private var titleBarButtonSize: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 44 : 32
    }

    /// Integrated title bar (desktop-chrome pass), replacing
    /// the system navigation bar: sidebar toggle and workspace
    /// name leading, a centered search pill (Zed's title-bar
    /// search; opens Quick Open, ⌘P), and the issue-#96 tiered
    /// primary actions trailing as icon buttons plus the
    /// explicit More menu for the overflow set. Each helper
    /// renders in exactly one place per pass, as before, and
    /// keeps its shortcut and accessibility identifier.
    private func titleBar(
        mode: AdaptiveLayoutMode,
        sidebarVisible: Bool,
        visibleActions: [EditorToolbarAction],
        overflowActions: [EditorToolbarAction]
    ) -> some View {
        let workspaceName = workspaceSession.openWorkspace?.displayName
            ?? remoteSession.openWorkspace?.displayName
            ?? "Kestrel"
        return HStack(spacing: 4) {
            Button {
                if mode == .regular || mode == .externalLarge {
                    sidebarOverride = !sidebarVisible
                    model.sidebarVisible = sidebarOverride ?? mode.showsSidebarByDefault
                } else {
                    showSidebarSheet = true
                }
            } label: {
                // Bare image (no Label text node — see
                // `menuTriggerLabel` on the accessibility audit).
                Image(systemName: "sidebar.left")
            }
            .buttonStyle(.plain)
            .font(.callout)
            .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
            .contentShape(Rectangle())
            .accessibilityLabel("Toggle file browser")
            .accessibilityIdentifier("toolbar.sidebarToggle")

            Text(workspaceName)
                .font(.callout.weight(.semibold))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 99 : 1)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Workspace \(workspaceName)")

            Spacer(minLength: 8)

            // Centered search pill: the one obvious home for
            // ⌘P, at a capped width so it reads as a search
            // field, not a button among buttons.
            Button {
                openQuickOpen()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    // Inner texts hidden from accessibility: the
                    // pill button's own label speaks for it.
                    Text("Search files…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 99 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                    Spacer(minLength: 4)
                    Text("⌘P")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .frame(
                    maxWidth: 420,
                    minHeight: dynamicTypeSize.isAccessibilitySize ? 48 : 30)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Go to file. Search recent files, open tabs, and workspace files")
            .accessibilityIdentifier("titlebar.search")

            Spacer(minLength: 8)

            if visibleActions.contains(.save),
               let selected = model.selectedDocument {
                saveToolbarButton(for: selected, iconOnly: true)
                    .font(.callout)
                    .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
                    .contentShape(Rectangle())
                    .overlay(alignment: .topTrailing) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                    }
            }
            if visibleActions.contains(.openScratchpad) {
                openScratchpadToolbarButton(iconOnly: true)
                    .font(.callout)
                    .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
                    .contentShape(Rectangle())
            }
            if visibleActions.contains(.runMenu) {
                runMenuToolbarButton(iconOnly: true)
                    .font(.callout)
                    .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
                    .contentShape(Rectangle())
            }
            if visibleActions.contains(.findMenu) {
                findMenuToolbarButton(iconOnly: true)
                    .font(.callout)
                    .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
                    .contentShape(Rectangle())
            }
            if visibleActions.contains(.commandPalette) {
                commandPaletteToolbarButton(iconOnly: true)
                    .font(.callout)
                    .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
                    .contentShape(Rectangle())
            }
            if visibleActions.contains(.goToFile) {
                goToFileToolbarButton(iconOnly: true)
                    .font(.callout)
                    .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
                    .contentShape(Rectangle())
            }
            Menu {
                if overflowActions.contains(.openScratchpad) {
                    openScratchpadToolbarButton()
                }
                if overflowActions.contains(.openFolder) {
                    openFolderToolbarButton
                }
                if overflowActions.contains(.newWindow) {
                    newWindowToolbarButton
                }
                if overflowActions.contains(.openInNewWindow),
                   let selected = model.selectedDocument {
                    openInNewWindowToolbarButton(for: selected)
                }
                if overflowActions.contains(.runMenu) {
                    runMenuToolbarButton()
                }
                if overflowActions.contains(.terminal) {
                    terminalToolbarButton
                }
                if overflowActions.contains(.findMenu) {
                    findMenuToolbarButton()
                }
                if overflowActions.contains(.goToFile) {
                    goToFileToolbarButton()
                }
                if overflowActions.contains(.settings) {
                    settingsToolbarButton
                }
                if overflowActions.contains(.inspector) {
                    inspectorToolbarButton
                }
            } label: {
                // Bare image, not an icon-only Label: no hidden
                // text node for the audit to flag (see
                // `menuTriggerLabel`).
                Image(systemName: "ellipsis.circle")
            }
            .font(.callout)
            .frame(minWidth: titleBarButtonSize, minHeight: titleBarButtonSize)
            .contentShape(Rectangle())
            .accessibilityLabel("More actions")
            .accessibilityIdentifier("toolbar.moreMenu")
        }
        .padding(.horizontal, 8)
        // minHeight: the bar grows with accessibility-size
        // text instead of clipping it (accessibility audit).
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 52 : 40)
        .background(panelBackground)
        // Neutral icons (Zed-style), not the iOS accent tint.
        .foregroundStyle(.primary)
    }

    /// Bottom-dock tab strip (desktop-chrome pass): one row of
    /// panel tabs over the dock content — Run (with the live
    /// problem count), Terminal, Search — switching the
    /// frontmost panel, plus a close affordance for the dock.
    /// The panels keep their own headers (Cancel/Clear, status,
    /// close), so this strip only switches and closes.
    private func bottomDockTabStrip(active: BottomPanel) -> some View {
        HStack(spacing: 2) {
            dockTab(.run, title: "Run", systemImage: "terminal", active: active)
            dockTab(.terminal, title: "Terminal", systemImage: "apple.terminal", active: active)
            dockTab(.search, title: "Search", systemImage: "magnifyingglass", active: active)
            Spacer(minLength: 8)
            Button {
                toggleBottomPanel(active)
            } label: {
                Label("Hide Panel", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(minWidth: 28, minHeight: 28)
            .contentShape(Rectangle())
            .accessibilityLabel("Hide bottom panel")
            .accessibilityIdentifier("bottomDock.close")
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 28)
        .background(panelBackground)
    }

    private func dockTab(
        _ panel: BottomPanel, title: String, systemImage: String, active: BottomPanel
    ) -> some View {
        let isActive = panel == active
        return Button {
            showBottomPanel(panel)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption2)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.callout)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 99 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                if panel == .run, !taskRunner.problems.isEmpty {
                    Text("\(taskRunner.problems.count)")
                        .font(.caption2.weight(.bold).monospaced())
                        .foregroundStyle(Color.orange)
                        .accessibilityLabel("\(taskRunner.problems.count) problems")
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 22)
            .background(
                isActive ? Color.primary.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .foregroundStyle(isActive ? Color.primary : Color.secondary)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
        .accessibilityIdentifier("bottomDock.tab.\(title.lowercased())")
    }

    /// Flush rectangular tabs (desktop-chrome pass), Zed-style:
    /// square tabs attached to the editor — the active tab takes
    /// the editor canvas colour and merges into it, inactive
    /// tabs sit on the panel surface. Dense (36pt) at standard
    /// Dynamic Type sizes, full 44pt at accessibility sizes
    /// (the issue-#5 hit-target contract, scaled like the
    /// inspector rows). The close × lives on the active tab
    /// (dirty budgets ask first); inactive dirty tabs show the
    /// unsaved-changes dot (issue #50). Shrink-to-fit, no
    /// horizontal scroll (sidebar pass): tabs compress and
    /// truncate instead of sliding off-edge — a tab half-clipped
    /// at a scroll edge audits as contrast-failed, and every
    /// tab stays reachable at any count.
    private var tabBar: some View {
        let tabHeight: CGFloat = dynamicTypeSize.isAccessibilitySize ? 44 : 36
        let editorBackground = Color(editorRGBA: resolvedEditorTheme.background)
        return HStack(spacing: 0) {
                    ForEach(model.documents) { document in
                        let isSelected = document.id == model.selectedFileID
                        let title = model.tabDisplayName(forPath: document.path)
                        HStack(spacing: 6) {
                            Button {
                                model.select(path: document.path)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: document.reference.symbolName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    // Middle-truncate at standard
                                    // sizes so compressed tabs stay
                                    // one line; wrap at accessibility
                                    // sizes (the tab grows, never clips).
                                    Text(title)
                                        .font(.callout)
                                        .foregroundStyle(SidebarChrome.foreground(
                                            isLightTheme: isLightEditorTheme,
                                            increasedContrast: colorSchemeContrast == .increased))
                                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 99 : 1)
                                        .truncationMode(.middle)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                // minHeight (not fixed height): the
                                // tap target fills the tab at
                                // standard sizes and grows with
                                // wrapped accessibility-size titles.
                                .frame(minHeight: tabHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            // Label on the button itself, not the
                            // tab HStack: a container-level label
                            // over the two tab buttons emits a
                            // zero-frame null element the audit
                            // flags (issue #98 pattern).
                            .accessibilityLabel(
                                document.isDirty
                                    ? "\(title) tab, unsaved changes"
                                    : "\(title) tab")
                            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                            if isSelected {
                                Button {
                                    requestCloseTab(path: document.path)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.semibold))
                                        .frame(
                                            width: dynamicTypeSize.isAccessibilitySize ? 28 : 20,
                                            height: dynamicTypeSize.isAccessibilitySize ? 28 : 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Close \(title)")
                                .accessibilityIdentifier("tab.close")
                            } else if document.isDirty {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 7, height: 7)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 10)
                        // minHeight, not height: at accessibility
                        // sizes the title wraps/grows and the tab
                        // (and bar) must grow with it, never clip
                        // (the smoke test's accessibility audit).
                        .frame(minHeight: tabHeight)
                        .frame(maxWidth: 220)
                        .foregroundStyle(.primary)
                        .background(isSelected ? editorBackground : panelBackground)
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(isSelected ? Color.accentColor : Color.clear)
                                .frame(height: 2)
                                .accessibilityHidden(true)
                        }
                        .overlay(alignment: .trailing) {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 1)
                                .accessibilityHidden(true)
                        }
                        .draggable(document.reference)
                        .id(document.id)
                        .contextMenu {
                            Button {
                                openFileInNewWindow(document.reference)
                            } label: {
                                Label("Open in New Window", systemImage: "macwindow.badge.plus")
                            }
                            Button(role: .destructive) {
                                requestCloseTab(path: document.path)
                            } label: {
                                Label("Close Tab", systemImage: "xmark")
                            }
                        }
                    }
                    Button {
                        newScratchFile()
                    } label: {
                        Image(systemName: "plus")
                            .font(.callout)
                            .frame(width: 32, height: tabHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("New scratch file")
                    .accessibilityIdentifier("tabBar.newScratchFile")
                }
        .background(panelBackground)
        .onDrop(of: [.data, .plainText], delegate: TabBarDropDelegate(model: model))
        .accessibilityLabel("Open files. Drag a tab out of the bar to open it in a new window.")
    }

    @ViewBuilder
    private var editorPane: some View {
        VStack(spacing: 0) {
            // Issue #73: an evicted iCloud file tapped in the sidebar
            // downloads instead of opening as an empty buffer.
            if let selectedPath = workspaceSession.selectedFileURL?.path,
               downloadingScratchpadPaths.contains(selectedPath) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Downloading from iCloud…")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    "Downloading \((selectedPath as NSString).lastPathComponent) from iCloud")
                Divider()
            }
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
            if let notice = lspNotice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        lspNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss language server message")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .accessibilityIdentifier("remote.lsp.notice")
                Divider()
            }
            if debug.isActive {
                DebugToolbarView(model: debug)
                Divider()
            }
            if let notice = debug.notice {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        debug.clearNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss debugger message")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .accessibilityIdentifier("debug.notice")
                Divider()
            }
            editorContent
                .overlay(alignment: .topLeading) {
                    if let hoverCard {
                        RemoteHoverCardView(info: hoverCard) {
                            self.hoverCard = nil
                        }
                        .padding(.leading, hoverCardOffset.width)
                        .padding(.top, hoverCardOffset.height)
                        .transition(.opacity)
                    }
                }
        }
    }

    /// Positions the hover card just below the caret, clamped into the
    /// window so long documentation never lands off-screen.
    private var hoverCardOffset: CGSize {
        let screen = UIScreen.main.bounds.size
        let x = max(8, min(hoverCardAnchor.x, max(8, screen.width - 360)))
        let y = max(8, min(hoverCardAnchor.y + 10, max(8, screen.height - 240)))
        return CGSize(width: x, height: y)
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
                // Issue #47: run problems for this document as
                // squiggles/gutter markers (live) and spoken
                // diagnostics (only once the run has finished).
                let problemMarkers = runProblemMarkers(for: document)
                let nativeDocument = model.nativeDocument(forPath: document.path)
                MetalEditorRepresentable(
                    document: nativeDocument,
                    onDocumentChange: { change in
                        if let editorView = metalEditorRef.view {
                            caretCharIndex = editorView.caretCharIndex
                        } else if let nativeDocument {
                            let map = UTF16OffsetMap(nativeDocument.text)
                            let scalarHead = nativeDocument.primarySelection?.head
                                ?? change.selectedRange.upperBound
                            caretCharIndex = map.charIndex(forUTF16Offset:
                                nativeDocument.utf16Offset(forCharIndex: scalarHead))
                        } else {
                            caretCharIndex = 0
                        }
                        model.cursorLine = change.caretLine
                        model.cursorColumn = change.caretColumn
                    },
                    vimUI: vimUI,
                    // Vim `%` keeps the absolute-path rule; syntax
                    // highlighting gets the path designator
                    // regardless (wave-2C S4), so relative/sample
                    // documents (solution.py) render with colours.
                    vimFilename: document.path.hasPrefix("/") ? document.path : nil,
                    highlightFilename: document.path,
                    // Wave 2d: a remote document's `gf` resolves
                    // against the remote workspace root on the
                    // host; local documents keep the local folder.
                    vimWorkspaceRoot: document.isRemote
                        ? remoteSession.openWorkspace?.rootPath
                        : workspaceSession.openWorkspace?.url.path,
                    onVimEffects: { effects, snapshot in
                        handleVimEffects(effects, snapshot: snapshot)
                    },
                    viewRef: metalEditorRef,
                    pendingReveal: revealRequest,
                    findHighlights: showFindBar ? findModel.highlightRanges : [],
                    problemUnderlines: problemMarkers.underlines,
                    problemDiagnostics: taskRunner.isRunning ? [] : problemMarkers.diagnostics,
                    breakpointLines: debugBreakpointLines(for: document),
                    onGutterTap: { line in
                        toggleBreakpointAtZeroBasedLine(line)
                    },
                    pendingFindReplace: findReplaceRequest,
                    onFindKeyCommand: handleFindKeyCommand,
                    fontSize: editorSettings.fontSize.map { CGFloat($0) },
                    fontFamily: editorSettings.fontFamily,
                    onPinchFontSize: { editorSettings.setFontSize($0) },
                    onFontKeyCommand: { action, currentSize in
                        handleFontSizeKeyCommand(action, currentSize: currentSize)
                    },
                    onRunPanelKeyCommand: { toggleBottomPanel(.run) },
                    onTerminalKeyCommand: { toggleBottomPanel(.terminal) },
                    theme: resolvedEditorTheme,
                    themeIsExplicit: editorSettings.theme.isExplicit,
                    smoothScrollingEnabled: editorSettings.smoothScrollingEnabled
                )
                .accessibilityLabel("\(document.displayName) editor")
                .accessibilityIdentifier("editor")
            } else {
                let nativeDocument = model.nativeDocument(forPath: document.path)
                TextEditor(text: Binding(
                    get: { nativeDocument?.text ?? document.text },
                    set: { newText in
                        guard let nativeDocument, !nativeDocument.isPreviewOnly else { return }
                        _ = try? nativeDocument.setText(newText)
                    }
                ))
                .font(editorSettings.fontFamily.swiftUIFont(
                    explicitSize: editorSettings.fontSize.map { CGFloat($0) }))
                .scrollContentBackground(.hidden)
                .foregroundStyle(editorForeground)
                .accessibilityLabel("\(document.displayName) editor")
                .accessibilityIdentifier("editor")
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
    /// #13). Deliberately a non-editable TextKit view, not a
    /// `TextEditor`: no editing state is created for a file whose text
    /// mostly stays on disk, and the bounded string actually lays out
    /// (SwiftUI `Text` drew blank for the 512 KB preview bound, #189).
    private func previewPane(document: EditorDocument) -> some View {
        let previewFont = editorSettings.fontSize.map {
            editorSettings.fontFamily.uiFont(size: CGFloat($0))
        } ?? editorSettings.fontFamily.scaledUIFont()
        return VStack(alignment: .leading, spacing: 0) {
            LargeFilePreviewView(
                text: document.text,
                font: previewFont,
                textColor: UIColor(editorForeground))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("\(document.displayName) preview, read-only. "
                    + "Large files open as a bounded preview so they cannot run out of memory.")
                .accessibilityIdentifier("largeFilePreview")
            Divider()
            Text("Preview only — showing the first "
                + "\(LargeFileAssessment.formattedBytes(UInt64(document.text.utf8.count))) "
                + "of \(LargeFileAssessment.formattedBytes(document.fileBytes)). "
                + "The rest of the file stays on disk.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func inspector(mode: AdaptiveLayoutMode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Inspector")
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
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
            if let branchName = sourceControl.currentBranch?.name {
                inspectorRow("Branch", branchName)
            }
            if let document = model.selectedDocument,
               document.isRemote,
               let lsp = remoteSession.lspSession {
                Divider()
                RemoteDiagnosticsSection(
                    lsp: lsp,
                    documentPath: document.path,
                    onRequestCompletions: requestCompletions,
                    onRequestHover: requestHover,
                    onGoToDefinition: goToDefinition,
                    onRequestReferences: requestReferences,
                    onRequestRename: requestRename,
                    onSelectDiagnostic: jumpToRemoteDiagnostic)
            }
            Divider()
            // Vim settings (issue #16): the toggle persists through
            // `VimUIState` (default ON); the vimrc actions load a
            // user file from Files (security-scoped bookmark) or
            // reset to Will's shipped ideavimrc.
            Text("Vim")
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            Toggle("Vim Mode", isOn: $vimUI.isEnabled)
                .accessibilityLabel("Vim mode")
                .accessibilityHint("Routes keyboard input through the Vim engine")
            if vimUI.isEnabled {
                if !vimUI.modeIndicatorText.isEmpty {
                    inspectorRow("Mode", vimUI.modeIndicatorText)
                }
                Button {
                    showVimrcPicker = true
                } label: {
                    Label("Load vimrc from Files…", systemImage: "doc.badge.plus")
                }
                .accessibilityHint("Choose your ideavimrc; it reloads on change")
                Button {
                    vimrcStore.clearBookmark()
                    vimUI.requestVimrcReset()
                } label: {
                    Label("Reset to Will's defaults", systemImage: "arrow.counterclockwise")
                }
                .accessibilityHint("Reloads the shipped ideavimrc and forgets your file")
                if !vimUI.vimrcWarnings.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("vimrc parsed with warnings", systemImage: "exclamationmark.triangle")
                            .font(.caption.weight(.semibold))
                        ForEach(Array(vimUI.vimrcWarnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning.displayText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "vimrc warnings: \(vimUI.vimrcWarnings.map(\.displayText).joined(separator: ", "))")
                }
            }
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(panelBackground)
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
                        showBottomPanel(.run)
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
                        showBottomPanel(.run)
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
        if let wanted = UUID(uuidString: selectedHostIDString),
           let host = remoteStore.hosts.first(where: { $0.id == wanted }) {
            return host
        }
        // No stored selection yet: prefer the host of the open
        // remote workspace over whichever host happens to be first.
        if let workspace = remoteSession.openWorkspace {
            return workspace.host
        }
        return remoteStore.hosts.first
    }

    /// The remote folder tasks run in: the panel's folder field
    /// when set, else the open remote workspace root, else the
    /// selected host's first workspace root, else `~`. This is
    /// `$ROOT` for variable expansion and the cwd tasks resolve
    /// against.
    private func resolvedRemoteRoot() -> String {
        let typed = remoteFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        if let workspace = remoteSession.openWorkspace {
            return workspace.rootPath
        }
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
        if let workspace = remoteSession.openWorkspace {
            let root = workspace.rootPath
            Task { @MainActor in
                let discovered = await remoteSession.discoverTasks()
                guard remoteSession.openWorkspace?.rootPath == root else { return }
                availableTasksError = discovered.error
                availableTasks = discovered.tasks
                if availableTasks.isEmpty, availableTasksError == nil,
                   model.documents.contains(where: { $0.path.hasSuffix(".py") }) {
                    availableTasks = defaultTasks(for: .python)
                }
            }
            return
        }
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
            let workspaceRoot = remoteSession.openWorkspace?.rootPath
                ?? workspaceSession.openWorkspace?.url.path
            if let root = workspaceRoot, path.hasPrefix(root + "/") {
                file = String(path.dropFirst(root.count + 1))
            } else {
                file = path
            }
        }
        return TaskContext(file: file, root: resolvedRemoteRoot(), line: model.cursorLine)
    }

    private func runTask(_ spec: TaskSpec) {
        refreshAvailableTasks()
        showBottomPanel(.run)
        guard let host = selectedHost else {
            taskRunner.failToStart(
                message: "No remote host configured. Add one under Sidebar → Development → Remote Hosts, then run again.")
            return
        }
        taskRunner.run(
            spec: spec, context: makeTaskContext(),
            root: resolvedRemoteRoot(), transport: makeExecTransport(host: host))
    }

    /// The run plan for the selected document (issue #31): the
    /// compatible project plan (Gradle `run -Pday=N` for a Java day
    /// file) when one exists at the workspace root, else the
    /// single-file plan — mirroring kestrel-core's `run_plan`. The
    /// root is the open workspace folder; without one, an absolute
    /// file's own directory is the best available root (project
    /// markers then simply do not match, and the single-file plan
    /// applies). Starter-sample documents have relative paths and
    /// no root, so only single-file plans with bare paths result.
    private func currentRunPlan() -> (plan: RunPlanConfig, root: String, file: String)? {
        guard let selected = model.selectedDocument else { return nil }
        if remoteSession.openWorkspace != nil {
            // Palette preview only; the actual run probes the host
            // asynchronously via `currentRunPlanAsync()`.
            return currentRemoteRunPlanPreview(for: selected)
        }
        let root: String
        if let workspaceRoot = workspaceSession.openWorkspace?.url.path {
            root = workspaceRoot
        } else if selected.path.hasPrefix("/") {
            root = (selected.path as NSString).deletingLastPathComponent
        } else {
            root = ""
        }
        let context = DayRunContext(
            root: root, file: selected.path, line: model.cursorLine)
        guard let plan = runPlan(
            context: context,
            exists: { FileManager.default.fileExists(atPath: $0) })
        else { return nil }
        return (plan, root, selected.path)
    }

    /// ⌘R plan resolution for the selected document, probing the
    /// host's markers and puzzle inputs when a remote workspace is
    /// open (instead of the iPad's local filesystem).
    private func currentRunPlanAsync() async -> (plan: RunPlanConfig, root: String, file: String)? {
        guard let selected = model.selectedDocument else { return nil }
        if remoteSession.openWorkspace != nil {
            return await remoteSession.resolveRunPlan(
                forFile: selected.path, line: model.cursorLine)
        }
        return currentRunPlan()
    }

    /// Synchronous palette preview of the remote run plan: only
    /// already-cached directory listings are consulted, so Gradle /
    /// Cargo / SwiftPM markers at the host root show the right
    /// command immediately. The actual run resolves existence
    /// through the daemon.
    private func currentRemoteRunPlanPreview(
        for selected: EditorDocument
    ) -> (plan: RunPlanConfig, root: String, file: String)? {
        guard let workspace = remoteSession.openWorkspace else { return nil }
        let root = workspace.rootPath
        let rootEntries = remoteSession.entries(for: root)
        let rootNames = Set(rootEntries.map(\.name))
        var existing = Set<String>()
        func join(_ relative: String) -> String {
            root.hasSuffix("/") ? root + relative : root + "/" + relative
        }
        for marker in ["gradlew", "build.gradle.kts", "build.gradle",
                       "Cargo.toml", "Package.swift"]
        where rootNames.contains(marker) {
            existing.insert(join(marker))
        }
        for path in inputCandidates(root: root, file: selected.path) {
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            if remoteSession.entries(for: parent).contains(where: { $0.name == name }) {
                existing.insert(path)
            }
        }
        let context = DayRunContext(
            root: root, file: selected.path, line: model.cursorLine)
        guard let plan = runPlan(context: context, exists: { existing.contains($0) })
        else { return nil }
        return (plan, root, selected.path)
    }

    /// Runs a run plan (compile → run) over the selected remote
    /// host, converting local paths to the remote workspace root
    /// and inlining the puzzle input from the local folder. Remote
    /// workspaces read the input and probe the plan on the host.
    private func executePlan(_ planned: (plan: RunPlanConfig, root: String, file: String)) {
        if remoteSession.openWorkspace != nil {
            Task { @MainActor in
                await executeRemotePlan(planned)
            }
            return
        }
        showBottomPanel(.run)
        guard let host = selectedHost else {
            taskRunner.failToStart(
                message: "No remote host configured. Add one under Sidebar → Development → Remote Hosts, then run again.")
            return
        }
        let steps = expandedTasks(
            for: planned.plan,
            root: planned.root,
            file: planned.file,
            readStdinFile: { path in
                try? String(contentsOfFile: path, encoding: .utf8)
            })
        // Same live transport as named tasks (issue #30): each
        // pre-expanded step starts through the core's
        // `start_plan` export (stdin + deadline on the wire),
        // streams output and core-matched problems back, and
        // the view model sequences compile → run. Until the SSH
        // channel (#24) vends a channel, the transport's
        // unavailable message names the exact step command that
        // would run.
        let context = makeTaskContext()
        taskRunner.run(
            steps: steps, root: resolvedRemoteRoot(),
            file: context.file, line: context.line,
            transport: makeExecTransport(host: host))
    }

    /// Remote-workspace run plan: re-resolves the plan with host
    /// probes, reads any puzzle input from the host, expands paths
    /// relative to the remote root and starts the live transport.
    private func executeRemotePlan(
        _ planned: (plan: RunPlanConfig, root: String, file: String)
    ) async {
        showBottomPanel(.run)
        guard let host = selectedHost else {
            taskRunner.failToStart(
                message: "No remote host configured. Add one under Sidebar → Development → Remote Hosts, then run again.")
            return
        }
        let resolved: (plan: RunPlanConfig, root: String, file: String)
        if let fresh = await remoteSession.resolveRunPlan(
            forFile: planned.file, line: model.cursorLine) {
            resolved = fresh
        } else {
            resolved = planned
        }
        var stdinText: String?
        if let stdinFile = resolved.plan.run.stdinFile {
            stdinText = await remoteSession.readTextForRunPlan(stdinFile)
        }
        let steps = expandedTasks(
            for: resolved.plan,
            root: resolved.root,
            file: resolved.file,
            readStdinFile: { path in
                path == resolved.plan.run.stdinFile ? stdinText : nil
            })
        let context = makeTaskContext()
        taskRunner.run(
            steps: steps, root: resolved.root,
            file: context.file, line: context.line,
            transport: makeExecTransport(host: host))
    }

    /// Runs the first available task in `group` (menu order); with
    /// none available, opens the picker so the empty state explains
    /// why. ⌘R is plan-first (issue #31): "run what I'm looking
    /// at" — the day's Gradle task for the open Java file — and
    /// only falls back to the first `.run` group task when no plan
    /// applies to the selected document.
    private func runDefaultTask(group: TaskGroup) {
        if remoteSession.openWorkspace != nil {
            Task { @MainActor in
                await runDefaultRemoteTask(group: group)
            }
            return
        }
        if group == .run, let planned = currentRunPlan() {
            executePlan(planned)
            return
        }
        refreshAvailableTasks()
        if let task = availableTasks.first(where: { $0.group == group }) {
            runTask(task)
        } else {
            showBottomPanel(.run)
            showTaskPicker = true
        }
    }

    /// Remote-workspace ⌘R / ⌘B / ⌘U: plan-first for run (probed
    /// on the host), else the first discovered host task in `group`.
    private func runDefaultRemoteTask(group: TaskGroup) async {
        if group == .run, let planned = await currentRunPlanAsync() {
            await executeRemotePlan(planned)
            return
        }
        let discovered = await remoteSession.discoverTasks()
        availableTasksError = discovered.error
        availableTasks = discovered.tasks
        if availableTasks.isEmpty, availableTasksError == nil,
           model.documents.contains(where: { $0.path.hasSuffix(".py") }) {
            availableTasks = defaultTasks(for: .python)
        }
        if let task = availableTasks.first(where: { $0.group == group }) {
            runTask(task)
        } else {
            showBottomPanel(.run)
            showTaskPicker = true
        }
    }

    private func rerunLastTask() {
        showBottomPanel(.run)
        guard let host = selectedHost else {
            taskRunner.failToStart(
                message: "No remote host configured. Add one under Sidebar → Development → Remote Hosts, then run again.")
            return
        }
        _ = taskRunner.rerunLast(transport: makeExecTransport(host: host))
    }

    /// Live task transport for `host` (issue #30): drives the core
    /// task runner over a `RemoteFrameChannel` to the host's
    /// `kestrel-remote` daemon. `remoteFrameChannel(for:)` vends
    /// the derived carrier (issue #24; wave 2B: SSH for keyed
    /// hosts); a host whose daemon endpoint
    /// is unreachable finishes runs with an honest `unavailable`
    /// naming the exact command.
    private func makeExecTransport(host: RemoteHost) -> RemoteExecTransport {
        RemoteExecTransportBridge(
            host: host,
            authTokenProvider: { remoteStore.daemonToken(for: $0) },
            channelProvider: remoteFrameChannel(for:))
    }

    /// Frame channel factory for task runs: one channel per run,
    /// transport derived from the host (wave 2B — SSH when the host
    /// has a key, plaintext TCP when explicitly configured without
    /// one). The transport treats a channel that never connects as
    /// `unavailable` with the reason attached; an SSH failure reads
    /// as an SSH failure, never a TCP retry.
    private func remoteFrameChannel(for host: RemoteHost) -> RemoteFrameChannel? {
        RemoteFrameChannelFactory.makeChannel(
            host: host,
            context: RemoteFrameChannelContext(
                knownHosts: remoteStore.knownHostsStore,
                promptCoordinator: hostKeyPrompts,
                pemProvider: { remoteStore.sshPrivateKeyPEM(for: $0) }))
    }

    /// Editor markers for the runner's current problems in
    /// `document` (issue #47): squiggles/gutter bars plus the
    /// diagnostics the editor's rotor and announcements speak.
    /// Recomputed from the published problems/text each render;
    /// matching is by path suffix/basename (see
    /// `RunProblemDisplay`).
    private func runProblemMarkers(for document: EditorDocument) -> RunProblemMarkers {
        RunProblemDisplay.markers(
            problems: taskRunner.problems,
            documentPath: document.path,
            text: document.text)
    }

    /// Jumps to a problem's location: opens (or focuses) the file
    /// in this window and asks the Metal editor to reveal the
    /// line/column. Relative paths resolve against the open
    /// workspace folder — the same root tasks ran in; bare Java
    /// stack-frame files (`Day01.java`) additionally resolve by
    /// basename search under the root (issue #31,
    /// `resolveProblemFile`). In a remote workspace resolution and
    /// opens go through the host session, never local disk.
    private func jumpToProblem(_ problem: TaskProblem) {
        guard let file = problem.file, let line = problem.line else { return }
        let column = problem.column ?? 1
        // An already-open document wins even before resolution —
        // its path is definitionally the file the user is editing.
        let isBareFileName = !file.contains("/")
        if let open = model.documents.first(where: { document in
            document.path == file
                || document.path.hasSuffix("/" + file)
                || (isBareFileName && document.displayName == file)
        }) {
            model.select(path: open.path)
            model.cursorLine = line
            model.cursorColumn = column
            revealRequest = EditorRevealRequest(line: line, column: column)
            return
        }
        if remoteSession.openWorkspace != nil {
            Task { @MainActor in
                guard let resolved = await remoteSession.resolveProblemPath(file) else {
                    workspaceSession.errorMessage =
                        "Can't open “\(file)” from the problem location. It may be outside the open workspace folder."
                    return
                }
                guard await openRemoteDocument(resolved) else {
                    workspaceSession.errorMessage =
                        "Can't open “\(file)” from the problem location. It may be outside the open workspace folder."
                    return
                }
                model.select(path: resolved)
                model.cursorLine = line
                model.cursorColumn = column
                revealRequest = EditorRevealRequest(line: line, column: column)
            }
            return
        }
        let url: URL
        if let resolved = resolveProblemFile(
            file, workspaceRoot: workspaceSession.openWorkspace?.url) {
            url = resolved
        } else {
            workspaceSession.errorMessage =
                "Can't open “\(file)” from the problem location. It may be outside the open workspace folder."
            return
        }
        if model.document(forPath: url.path) != nil {
            model.select(path: url.path)
        } else if !model.openTextFile(at: url) {
            workspaceSession.errorMessage =
                "Can't open “\(file)” from the problem location. It may be outside the open workspace folder."
            return
        }
        model.cursorLine = line
        model.cursorColumn = column
        revealRequest = EditorRevealRequest(line: line, column: column)
    }

    // MARK: - Debugger (issue #194)

    /// 0-based logical lines with breakpoints for the shown document
    /// (the frame builder/overlay speaks 0-based lines; the store keeps
    /// 1-based editor lines).
    private func debugBreakpointLines(for document: EditorDocument) -> [Int] {
        debug.breakpointLines(forPath: document.path)
            .map { $0 - 1 }
            .filter { $0 >= 0 }
            .sorted()
    }

    private func toggleBreakpointAtZeroBasedLine(_ line: Int) {
        guard let document = model.selectedDocument else { return }
        toggleBreakpoint(path: document.path, line: line + 1)
    }

    private func toggleBreakpointAtCaret() {
        guard let document = model.selectedDocument else { return }
        toggleBreakpoint(path: document.path, line: max(1, model.cursorLine))
    }

    private func toggleBreakpoint(path: String, line: Int) {
        let nowSet = debug.toggleBreakpoint(path: path, line: line)
        UIAccessibility.post(
            notification: .announcement,
            argument: nowSet
                ? "Breakpoint set at line \(line)" : "Breakpoint removed at line \(line)")
    }

    /// Opens the launch-configuration picker. Configurations come from the
    /// remote workspace's `.kestrel/launch.json` (read via the daemon)
    /// plus the built-in lldb-dap default; nothing is read from local disk.
    private func startDebuggingFlow() {
        guard remoteSession.openWorkspace != nil else {
            debug.report(
                "Connect to a remote host and open a workspace folder to debug. "
                + "Debug adapters run on the remote host.")
            return
        }
        Task { @MainActor in
            await debug.refreshLaunchConfigurations(using: remoteSession)
            showDebugConfigPicker = true
        }
    }

    private func startDebug(with configuration: LaunchConfiguration) {
        showDebugConfigPicker = false
        let activeFile: String? = {
            guard let document = model.selectedDocument, document.isRemote,
                  !document.isPreviewOnly else { return nil }
            return document.path
        }()
        Task { @MainActor in
            await debug.startDebugging(
                configuration: configuration,
                remoteSession: remoteSession,
                activeFile: activeFile)
        }
    }

    /// Debounced breakpoint resync after edits (issue #194): line moves
    /// are anchored synchronously via `DebugWorkspaceModel.documentTextDidChange`
    /// (phase 2) and resent there; this also re-syncs the settled lines for
    /// the adapter once typing pauses.
    private func scheduleDebugBreakpointResync() {
        guard debug.isActive, let path = model.selectedDocument?.path else { return }
        debugBreakpointSyncTask?.cancel()
        debugBreakpointSyncTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            debug.resendBreakpoints(forPath: path)
        }
    }

    /// Reveals a stopped/stack location: opens the host file through the
    /// remote workspace session (never local disk) and moves the caret so
    /// the current-line highlight lands on the stopped line.
    private func revealDebugLocation(_ location: DebugLocation) {
        Task { @MainActor in
            guard await openRemoteDocument(location.path) else {
                workspaceSession.errorMessage =
                    "Can't open “\(ShortHostPath.name(location.path))” from the debugger. "
                    + "It may be outside the open remote workspace."
                return
            }
            model.select(path: location.path)
            model.cursorLine = location.line
            model.cursorColumn = location.column ?? 1
            revealRequest = EditorRevealRequest(
                line: location.line, column: location.column ?? 1)
        }
    }

    /// Opens a host path in the remote workspace (if not already    /// Opens a host path in the remote workspace (if not already
    /// open) and reports whether it now has a document. Used by
    /// problem and diagnostic jumps.
    private func openRemoteDocument(_ path: String) async -> Bool {
        if model.document(forPath: path) != nil { return true }
        await openRemoteFileAsync(path)
        return model.document(forPath: path) != nil
    }

    /// Jumps to a remote LSP diagnostic: opens/focuses the host file
    /// and reveals its 1-based line/column.
    private func jumpToRemoteDiagnostic(_ diagnostic: RemoteDiagnostic) {
        let path = diagnostic.path
        Task { @MainActor in
            guard await openRemoteDocument(path) else { return }
            model.select(path: path)
            model.cursorLine = diagnostic.line
            model.cursorColumn = diagnostic.column
            revealRequest = EditorRevealRequest(
                line: diagnostic.line, column: diagnostic.column)
        }
    }

    /// Builds the ⌘⇧P palette from the window's `CommandRegistry`
    /// (issue #32): discovered run tasks first (the order the
    /// palette had before the registry), then the built-in editor
    /// commands — Quick Open, settings, font size, tabs, Vim and
    /// smooth-scrolling toggles — each carrying its shortcut hint.
    private func paletteCommands() -> [PaletteCommand] {
        var registry = CommandRegistry()
        // "Run what I'm looking at" first (issue #31): the current
        // file's plan (Gradle day task / single-file run), ahead of
        // the named project tasks — same priority as ⌘R.
        if let planned = currentRunPlan() {
            let runStep = planned.plan.run
            registry.register(EditorCommand(
                id: "run-current-file",
                title: runStep.label,
                subtitle: ([runStep.program] + runStep.args).joined(separator: " "),
                systemImage: "play.fill",
                shortcutDisplay: "⌘R",
                category: "Tasks",
                action: {
                    if remoteSession.openWorkspace != nil {
                        runDefaultTask(group: .run)
                    } else {
                        executePlan(planned)
                    }
                }))
        }
        for task in availableTasks {
            registry.register(EditorCommand(
                id: "task:\(task.label)",
                title: task.label,
                subtitle: task.commandLinePreview,
                systemImage: "play.fill",
                category: "Tasks",
                action: { runTask(task) }))
        }
        if taskRunner.canRerunLast, let label = taskRunner.currentLabel {
            registry.register(EditorCommand(
                id: "rerun-last",
                title: "Rerun Last Task",
                subtitle: label,
                systemImage: "repeat",
                shortcutDisplay: "⌘⇧R",
                category: "Tasks",
                action: { rerunLastTask() }))
        }
        registry.register(EditorCommand(
            id: ScratchpadCommand.openID,
            title: ScratchpadCommand.openTitle,
            systemImage: "square.and.pencil",
            shortcutDisplay: ScratchpadCommand.openShortcut,
            category: "Scratchpad",
            action: { openScratchpad() }))
        registry.register(EditorCommand(
            id: ScratchpadCommand.newFileID,
            title: ScratchpadCommand.newFileTitle,
            systemImage: "plus.circle",
            category: "Scratchpad",
            action: { newScratchFile() }))
        registry.register(EditorCommand(
            id: "go-to-file",
            title: "Go to File…",
            systemImage: "doc.magnifyingglass",
            shortcutDisplay: "⌘P",
            category: "Editor",
            action: { openQuickOpen() }))
        registry.register(EditorCommand(
            id: "settings",
            title: "Settings…",
            systemImage: "gearshape",
            shortcutDisplay: "⌘,",
            category: "Editor",
            action: { showSettings = true }))
        registry.register(EditorCommand(
            id: "toggle-terminal",
            title: dockPanel == .terminal ? "Hide Terminal" : "Show Terminal",
            subtitle: "Interactive shell on the connected remote host",
            systemImage: "terminal",
            shortcutDisplay: "⌘` / ⌘\\",
            category: "Terminal",
            action: { toggleBottomPanel(.terminal) }))
        registry.register(EditorCommand(
            id: "font-increase",
            title: "Increase Font Size",
            subtitle: (editorSettings.fontSize ?? EditorSettings.defaultFontSize).rounded()
                .formatted() + " pt",
            systemImage: "textformat.size.larger",
            category: "Editor",
            action: {
                editorSettings.adjustFontSize(
                    by: 1,
                    fallback: Double(metalEditorRef.view?.currentEditorPointSize
                        ?? CGFloat(EditorSettings.defaultFontSize)))
            }))
        registry.register(EditorCommand(
            id: "font-decrease",
            title: "Decrease Font Size",
            subtitle: (editorSettings.fontSize ?? EditorSettings.defaultFontSize).rounded()
                .formatted() + " pt",
            systemImage: "textformat.size.smaller",
            category: "Editor",
            action: {
                editorSettings.adjustFontSize(
                    by: -1,
                    fallback: Double(metalEditorRef.view?.currentEditorPointSize
                        ?? CGFloat(EditorSettings.defaultFontSize)))
            }))
        if editorSettings.fontSize != nil {
            registry.register(EditorCommand(
                id: "font-reset",
                title: "Reset Font Size to Dynamic Type",
                systemImage: "textformat",
                category: "Editor",
                action: { editorSettings.resetFontSizeToDynamicType() }))
        }
        // VimUIState is the live source of truth for Vim on/off
        // (issue #16, own persistence, default ON); the settings
        // store's vimEnabled only mirrors it for the blob.
        registry.register(EditorCommand(
            id: "toggle-vim",
            title: vimUI.isEnabled ? "Disable Vim Mode" : "Enable Vim Mode",
            subtitle: vimUI.isEnabled ? "On" : "Off",
            systemImage: "keyboard",
            category: "Editor",
            action: {
                vimUI.isEnabled.toggle()
                editorSettings.vimEnabled = vimUI.isEnabled
            }))
        registry.register(EditorCommand(
            id: "toggle-smooth-scroll",
            title: editorSettings.smoothScrollingEnabled
                ? "Disable Smooth Scrolling" : "Enable Smooth Scrolling",
            subtitle: editorSettings.smoothScrollingEnabled ? "On" : "Off",
            systemImage: "scroll",
            category: "Editor",
            action: { editorSettings.smoothScrollingEnabled.toggle() }))
        registry.register(EditorCommand(
            id: "next-tab",
            title: "Next Tab",
            systemImage: "chevron.right",
            shortcutDisplay: "⌘]",
            category: "Tabs",
            action: { model.selectNextDocument() }))
        registry.register(EditorCommand(
            id: "previous-tab",
            title: "Previous Tab",
            systemImage: "chevron.left",
            shortcutDisplay: "⌘[",
            category: "Tabs",
            action: { model.selectPreviousDocument() }))
        registry.register(EditorCommand(
            id: "close-tab",
            title: "Close Tab",
            subtitle: model.selectedDocument?.displayName,
            systemImage: "xmark",
            shortcutDisplay: "⌘W",
            category: "Tabs",
            action: { requestCloseSelectedTab() }))
        if let selected = model.selectedDocument,
           selected.isDirty,
           selected.path.hasPrefix("/") {
            registry.register(EditorCommand(
                id: "save-file",
                title: "Save \(selected.displayName)",
                systemImage: "square.and.arrow.down",
                shortcutDisplay: "⌘S",
                category: "Editor",
                action: { saveSelectedDocument() }))
        }
        // Issue #43: create entries from the palette too, in the
        // workspace root (per-folder creation lives in the tree's
        // context menus).
        if let root = workspaceSession.openWorkspace?.url {
            registry.register(EditorCommand(
                id: "new-file",
                title: "New File…",
                systemImage: "doc.badge.plus",
                category: "Files",
                action: {
                    pendingCreation = FileCreationRequest(directory: root, isFolder: false)
                }))
            registry.register(EditorCommand(
                id: "new-folder",
                title: "New Folder…",
                systemImage: "folder.badge.plus",
                category: "Files",
                action: {
                    pendingCreation = FileCreationRequest(directory: root, isFolder: true)
                }))
        }
        registry.register(EditorCommand(
            id: "toggle-panel",
            title: dockPanel == .run ? "Hide Run Panel" : "Show Run Panel",
            systemImage: "terminal",
            shortcutDisplay: "⌘J",
            category: "Run",
            action: { toggleBottomPanel(.run) }))
        registry.register(EditorCommand(
            id: "all-tasks",
            title: "All Tasks…",
            systemImage: "list.bullet",
            category: "Run",
            action: {
                refreshAvailableTasks()
                showTaskPicker = true
            }))
        registry.register(EditorCommand(
            id: "remote-hosts",
            title: "Remote Hosts…",
            systemImage: "server.rack",
            category: "Run",
            action: { showRemoteHosts = true }))
        registry.register(EditorCommand(
            id: "find",
            title: "Find in File…",
            subtitle: "⌘F",
            systemImage: "magnifyingglass",
            shortcutDisplay: "⌘F",
            category: "Editor",
            action: { openFindBar() }))
        registry.register(EditorCommand(
            id: "search-in-files",
            title: "Search in Files…",
            subtitle: "⌘⇧F",
            systemImage: "folder.badge.magnifyingglass",
            shortcutDisplay: "⌘⇧F",
            category: "Editor",
            action: { showBottomPanel(.search) }))
        registry.register(EditorCommand(
            id: "lsp-hover",
            title: "Show Hover",
            subtitle: "Language server documentation at the cursor",
            systemImage: "text.bubble",
            shortcutDisplay: "⌃⌘H",
            category: "Language Server",
            action: { requestHover() }))
        registry.register(EditorCommand(
            id: "lsp-definition",
            title: "Go to Definition",
            subtitle: "Jump to the symbol declaration",
            systemImage: "arrow.turn.down.right",
            shortcutDisplay: "⌃⌘D",
            category: "Language Server",
            action: { goToDefinition() }))
        registry.register(EditorCommand(
            id: "lsp-type-definition",
            title: "Go to Type Definition",
            subtitle: "Jump to the symbol's type declaration",
            systemImage: "arrow.turn.down.right",
            category: "Language Server",
            action: { goToTypeDefinition() }))
        registry.register(EditorCommand(
            id: "lsp-references",
            title: "Find References",
            subtitle: "List every use of the symbol on the host",
            systemImage: "link",
            shortcutDisplay: "⌃⌘R",
            category: "Language Server",
            action: { requestReferences() }))
        registry.register(EditorCommand(
            id: "lsp-rename",
            title: "Rename Symbol…",
            subtitle: "Apply the language server's workspace edit",
            systemImage: "pencil",
            shortcutDisplay: "⌃⌘N",
            category: "Language Server",
            action: { requestRename() }))
        registry.register(EditorCommand(
            id: "toggle-breakpoint",
            title: "Toggle Breakpoint",
            subtitle: model.selectedDocument.map {
                "\(($0.path as NSString).lastPathComponent):\(max(1, model.cursorLine))"
            },
            systemImage: "smallcircle.filled.circle",
            shortcutDisplay: "⌥⌘B",
            category: "Debug",
            action: { toggleBreakpointAtCaret() }))
        registry.register(EditorCommand(
            id: "start-debugging",
            title: "Start Debugging…",
            subtitle: "Run a launch configuration on the remote host",
            systemImage: "ladybug",
            category: "Debug",
            action: { startDebuggingFlow() }))
        if debug.isActive {
            registry.register(EditorCommand(
                id: "debug-continue",
                title: "Debug: Continue",
                subtitle: debug.statusText,
                systemImage: "play.fill",
                category: "Debug",
                action: { Task { await debug.perform(.continueExecution) } }))
            registry.register(EditorCommand(
                id: "debug-step-over",
                title: "Debug: Step Over",
                systemImage: "arrow.right",
                category: "Debug",
                action: { Task { await debug.perform(.stepOver) } }))
            registry.register(EditorCommand(
                id: "debug-step-in",
                title: "Debug: Step In",
                systemImage: "arrow.down.right",
                category: "Debug",
                action: { Task { await debug.perform(.stepIn) } }))
            registry.register(EditorCommand(
                id: "debug-step-out",
                title: "Debug: Step Out",
                systemImage: "arrow.up.left",
                category: "Debug",
                action: { Task { await debug.perform(.stepOut) } }))
            registry.register(EditorCommand(
                id: "debug-pause",
                title: "Debug: Pause",
                systemImage: "pause.fill",
                category: "Debug",
                action: { Task { await debug.perform(.pause) } }))
            if debug.session?.canRestart == true {
                registry.register(EditorCommand(
                    id: "debug-restart",
                    title: "Debug: Restart",
                    subtitle: "Ask the adapter to restart the debuggee",
                    systemImage: "arrow.clockwise",
                    category: "Debug",
                    action: { Task { await debug.restart() } }))
            }
            if debug.session?.canRestartFrame == true {
                registry.register(EditorCommand(
                    id: "debug-restart-frame",
                    title: "Debug: Restart Frame",
                    subtitle: "Restart the selected stack frame",
                    systemImage: "arrow.uturn.backward",
                    category: "Debug",
                    action: { Task { await debug.restartFrame() } }))
            }
            registry.register(EditorCommand(
                id: "stop-debugging",
                title: "Stop Debugging",
                systemImage: "stop.fill",
                category: "Debug",
                action: { Task { await debug.stopDebugging() } }))
        }
        return registry.search("").map { command in
            PaletteCommand(
                id: command.id,
                title: command.title,
                subtitle: command.subtitle,
                systemImage: command.systemImage,
                action: command.action)
        }
    }

    // MARK: - Quick Open & tab closing (issue #32)

    /// Opens Quick Open, first refreshing the workspace file list
    /// so ⌘P searches the folder as it is now.
    private func openQuickOpen() {
        refreshWorkspaceFileCache()
        showQuickOpen = true
    }

    /// Rebuilds the bounded Quick Open file list for the open
    /// workspace (issue #43: also called after create/rename/delete
    /// so ⌘P never offers paths that no longer exist).
    private func refreshWorkspaceFileCache() {
        if let root = workspaceSession.openWorkspace?.url {
            workspaceFileCache = WorkspaceFileEnumerator.files(under: root)
        } else {
            workspaceFileCache = []
        }
    }

    /// Opens (or focuses) the Quick Open pick in this window.
    /// Successful opens record the file in recents via the model.
    private func openQuickOpenItem(_ item: QuickOpenItem) {
        if model.document(forPath: item.path) != nil {
            model.select(path: item.path)
            return
        }
        if !model.openTextFile(at: URL(fileURLWithPath: item.path)) {
            workspaceSession.errorMessage =
                "“\(item.displayName)” isn't readable UTF-8 text, so Kestrel can't edit it here."
        }
    }

    /// Closes the selected tab (⌘W), confirming first when it has
    /// unsaved changes.
    private func requestCloseSelectedTab() {
        guard let path = model.selectedDocument?.path else { return }
        requestCloseTab(path: path)
    }

    /// Closes a tab by path, confirming first when dirty. The
    /// confirmation alert acts on `pendingClosePath`.
    private func requestCloseTab(path: String) {
        guard let document = model.document(forPath: path) else { return }
        if document.isDirty {
            pendingClosePath = path
            showCloseConfirmation = true
        } else {
            model.closeDocument(forPath: path)
        }
    }

    private func confirmClosePendingTab() {
        guard let path = pendingClosePath else { return }
        pendingClosePath = nil
        model.closeDocument(forPath: path)
    }

    // MARK: - File browser operations (issue #43)

    /// Points the directory watcher at the workspace root plus
    /// every expanded folder — everything the sidebar shows.
    private func updateDirectoryWatch() {
        var directories: [URL] = []
        if let root = workspaceSession.openWorkspace?.url {
            directories.append(root)
        }
        directories.append(contentsOf: treeStore.expandedDirectoryPaths.map {
            URL(fileURLWithPath: $0, isDirectory: true)
        })
        directoryWatcher.watch(directories)
    }

    /// Installs the watcher's refresh: visible folders reload, and
    /// clean open documents pick up external edits. Dirty buffers
    /// are left alone (their save will surface the conflict).
    private func wireDirectoryWatcher() {
        let store = treeStore
        let windowModel = model
        let session = workspaceSession
        directoryWatcher.onChange = { [self] in
            store.reloadLoadedDirectories()
            _ = windowModel.refreshCleanDocumentsFromDisk(
                under: session.openWorkspace?.url)
            // Issue #50: a dirty buffer whose file just changed on
            // disk prompts reload / keep mine / view diff instead
            // of waiting silently for the next save attempt.
            presentExternalConflictsIfNeeded()
            refreshSourceControlIfReady()
        }
        updateDirectoryWatch()
    }

    /// Re-scans git status after a file-system mutation so the
    /// sidebar badge keeps up with saves and external changes. Only
    /// refreshes an already-loaded repository; the workspace-change
    /// `.task(id:)` owns the initial load.
    private func refreshSourceControlIfReady() {
        guard sourceControl.loadState == .ready, !sourceControl.isWorking else { return }
        Task { @MainActor in
            await sourceControl.refresh()
        }
    }

    /// Creates the named file/folder, refreshes the parent listing,
    /// and opens new files in the editor. Errors surface through
    /// the workspace alert instead of failing silently.
    private func performCreateEntry(in directory: URL, isFolder: Bool, name: String) {
        do {
            let operations = FileOperations()
            let url = isFolder
                ? try operations.createFolder(named: name, in: directory)
                : try operations.createFile(named: name, in: directory)
            treeStore.expand(directory)
            treeStore.reload(directory)
            refreshWorkspaceFileCache()
            refreshSourceControlIfReady()
            if isFolder {
                EditorAccessibilityAnnouncer.announce("Created folder \(url.lastPathComponent).")
            } else {
                openWorkspaceFile(url)
            }
        } catch {
            workspaceSession.errorMessage = error.localizedDescription
        }
    }

    /// Renames on disk and re-points open documents, the sidebar
    /// selection and the tree at the new path, preserving buffers.
    private func performRenameEntry(_ url: URL, to name: String) {
        let wasExpanded = treeStore.isExpanded(url)
        do {
            let newURL = try FileOperations().rename(url, to: name)
            guard newURL.path != url.path else { return }
            let isDirectory = (try? newURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                _ = model.renameDocumentsUnder(url.path, to: newURL.path)
                treeStore.removeState(under: url)
                if wasExpanded {
                    treeStore.expand(newURL)
                }
                if let selected = workspaceSession.selectedFileURL,
                   selected.path.hasPrefix(url.path + "/") {
                    workspaceSession.select(fileURL: URL(
                        fileURLWithPath: newURL.path + selected.path.dropFirst(url.path.count)))
                }
            } else {
                _ = model.renameDocument(from: url.path, to: newURL.path)
                if workspaceSession.selectedFileURL == url {
                    workspaceSession.select(fileURL: newURL)
                }
            }
            treeStore.reload(url.deletingLastPathComponent())
            refreshWorkspaceFileCache()
            refreshSourceControlIfReady()
            EditorAccessibilityAnnouncer.announce("Renamed to \(newURL.lastPathComponent).")
        } catch {
            workspaceSession.errorMessage = error.localizedDescription
        }
    }

    private func requestDeleteEntry(_ url: URL) {
        pendingDeleteURL = url
        showDeleteConfirmation = true
    }

    private func deleteConfirmationText(for url: URL) -> String {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        var text = isDirectory
            ? "Delete “\(url.lastPathComponent)” and everything inside it? This can't be undone."
            : "Delete “\(url.lastPathComponent)”? This can't be undone."
        let dirty = model.documents(atOrUnder: url.path).filter { $0.isDirty }
        if !dirty.isEmpty {
            text += " "
                + UnsavedChangesPolicy.summary(dirtyDocuments: dirty)
                + " Deleting will discard them."
        }
        return text
    }

    /// Deletes after confirmation, closes tabs pointing at the
    /// deleted item (dirty ones included — the alert said so),
    /// clears a dangling sidebar selection, and refreshes listings.
    private func performPendingDelete() {
        guard let url = pendingDeleteURL else { return }
        pendingDeleteURL = nil
        do {
            try FileOperations().delete(url)
            _ = model.closeDocuments(atOrUnder: url.path)
            if let selected = workspaceSession.selectedFileURL,
               selected.path == url.path || selected.path.hasPrefix(url.path + "/") {
                workspaceSession.select(fileURL: nil)
            }
            treeStore.removeState(under: url)
            treeStore.reload(url.deletingLastPathComponent())
            refreshWorkspaceFileCache()
            refreshSourceControlIfReady()
            EditorAccessibilityAnnouncer.announce("Deleted \(url.lastPathComponent).")
        } catch {
            workspaceSession.errorMessage = error.localizedDescription
            treeStore.reload(url.deletingLastPathComponent())
        }
    }

    // MARK: - Workspace switching with unsaved changes (issue #43)

    private var pendingWorkspaceOpenIsClose: Bool {
        if case .closeWorkspace = pendingWorkspaceOpen { return true }
        return false
    }

    private var workspaceSwitchMessage: String {
        let dirty = model.dirtyDocuments(under: workspaceSession.openWorkspace?.url)
        let folderName = workspaceSession.openWorkspace?.displayName ?? "the workspace"
        let verb = pendingWorkspaceOpenIsClose ? "closing" : "switching from"
        return "\(UnsavedChangesPolicy.summary(dirtyDocuments: dirty)) "
            + "Save before \(verb) “\(folderName)”? "
            + "Open tabs stay open either way."
    }

    /// Whether the open workspace is the Scratchpad root itself.
    private var isScratchpadWorkspaceCurrent: Bool {
        guard let scratchpadRoot else { return false }
        return ScratchpadHotAction.relationship(
            currentWorkspace: workspaceSession.openWorkspace?.url,
            scratchpadRoot: scratchpadRoot) == .root
    }

    /// Records a resolved Scratchpad location everywhere the flows
    /// need it (issue #73): session capture, autosave eligibility,
    /// recency ordering, the local-only pin banner, and — when the
    /// files live in iCloud — the metadata monitor that refreshes
    /// evicted badges and opens finished downloads.
    private func noteScratchpadLocation(_ resolution: ScratchpadResolution) {
        let root = resolution.location.url
        scratchpadRoot = root
        scratchpadIsLocalOnly = resolution.location.isLocalOnly
        model.scratchpadRoot = root
        treeStore.markRecencySorted(root)
        if !resolution.location.isLocalOnly {
            scratchpadMetadataMonitor.start(
                root: root,
                onUpdate: { [self] in
                    handleScratchpadMetadataUpdate()
                })
        }
    }

    /// Resolves the Scratchpad off the main thread (#70) and records
    /// the result. Returns nil (with the error surfaced) on failure.
    private func resolvedScratchpadURL() async -> URL? {
        do {
            let resolution = try await scratchpadStore.resolve()
            noteScratchpadLocation(resolution)
            return resolution.location.url
        } catch {
            workspaceSession.errorMessage = error.localizedDescription
            return nil
        }
    }

    private func resolveScratchpadRoot() {
        Task { @MainActor in
            _ = await resolvedScratchpadURL()
        }
    }

    /// ⌘⇧J, the palette command, the Home Screen quick action, and
    /// the sidebar pin. A subfolder of the Scratchpad opened as its
    /// own workspace returns to the Scratchpad root. Already being
    /// there is a no-op.
    private func openScratchpad() {
        Task { @MainActor in
            guard let root = await resolvedScratchpadURL() else { return }
            switch ScratchpadHotAction.effect(
                currentWorkspace: workspaceSession.openWorkspace?.url,
                scratchpadRoot: root
            ) {
            case .none:
                captureScratchpadSession()
            case .openAndRestore:
                pendingScratchpadRestore = true
                requestOpenFolder(root)
                let landed = ScratchpadHotAction.relationship(
                    currentWorkspace: workspaceSession.openWorkspace?.url,
                    scratchpadRoot: root) == .root
                if pendingWorkspaceOpen == nil, !landed {
                    pendingScratchpadRestore = false
                }
            }
        }
    }

    /// "New Scratch File" (issue #73): a timestamped file at the
    /// Scratchpad top level, no name prompt, opened focused, never
    /// overwriting. From another workspace it first lands on the
    /// Scratchpad root (the workspace-switch onChange creates the
    /// file once the switch lands). When an App Intent already created
    /// the file, `createdFileURL` carries it and the window opens that
    /// file instead of creating a second one.
    private func newScratchFile(createdFileURL: URL? = nil) {
        Task { @MainActor in
            guard let root = await resolvedScratchpadURL() else { return }
            if ScratchpadHotAction.relationship(
                currentWorkspace: workspaceSession.openWorkspace?.url,
                scratchpadRoot: root) == .root {
                pendingNewScratchFileURL = nil
                if let createdFileURL,
                   ScratchpadNewFileCreator.isUsableCreatedFile(createdFileURL, in: root) {
                    openCreatedScratchFile(createdFileURL, at: root)
                } else {
                    createAndOpenScratchFile(at: root)
                }
            } else {
                pendingNewScratchFile = true
                pendingNewScratchFileURL = createdFileURL
                openScratchpadAfterResolving(root)
            }
        }
    }

    /// `openScratchpad()` with the root already resolved, so a new
    /// scratch file requested elsewhere does not resolve twice.
    private func openScratchpadAfterResolving(_ root: URL) {
        switch ScratchpadHotAction.effect(
            currentWorkspace: workspaceSession.openWorkspace?.url,
            scratchpadRoot: root
        ) {
        case .none:
            captureScratchpadSession()
            if pendingNewScratchFile,
               ScratchpadHotAction.relationship(
                   currentWorkspace: workspaceSession.openWorkspace?.url,
                   scratchpadRoot: root) == .root {
                pendingNewScratchFile = false
                openPendingOrNewScratchFile(at: root)
            }
        case .openAndRestore:
            pendingScratchpadRestore = true
            requestOpenFolder(root)
            let landed = ScratchpadHotAction.relationship(
                currentWorkspace: workspaceSession.openWorkspace?.url,
                scratchpadRoot: root) == .root
            if pendingWorkspaceOpen == nil, !landed {
                pendingScratchpadRestore = false
                pendingNewScratchFile = false
                pendingNewScratchFileURL = nil
            }
        }
    }

    /// Opens the intent-created file when it is still a real file
    /// directly inside `root`; otherwise creates a fresh timestamped
    /// file. The handoff URL is consumed exactly once either way.
    private func openPendingOrNewScratchFile(at root: URL) {
        let created = pendingNewScratchFileURL
        pendingNewScratchFileURL = nil
        if let created,
           ScratchpadNewFileCreator.isUsableCreatedFile(created, in: root) {
            openCreatedScratchFile(created, at: root)
        } else {
            createAndOpenScratchFile(at: root)
        }
    }

    /// Creates the timestamped file and opens it selected, so the
    /// editor takes focus with the cursor in it.
    private func createAndOpenScratchFile(at root: URL) {
        do {
            let url = try ScratchpadNewFileCreator().create(in: root)
            openCreatedScratchFile(url, at: root)
        } catch {
            workspaceSession.errorMessage = error.localizedDescription
        }
    }

    /// Opens an existing scratch file (fresh from the creator or
    /// handed off by an App Intent) selected in the editor.
    private func openCreatedScratchFile(_ url: URL, at root: URL) {
        model.scratchpadRoot = root
        treeStore.reload(root)
        refreshWorkspaceFileCache()
        if model.openTextFile(at: url) {
            workspaceSession.select(fileURL: url)
            EditorAccessibilityAnnouncer.announce(
                "Created \(url.lastPathComponent) and opened it.")
        }
    }

    /// Home Screen quick actions (issue #71/#73) and App Intents.
    private func handleScratchpadQuickAction(
        _ action: ScratchpadQuickAction,
        createdFileURL: URL? = nil
    ) {
        switch action {
        case .open:
            openScratchpad()
        case .newFile:
            newScratchFile(createdFileURL: createdFileURL)
        }
    }

    /// Flushes pending Scratchpad autosaves before a workspace
    /// switch (issue #73), so a switch away from the Scratchpad
    /// never prompts for edits that are about to land on disk —
    /// and never leaves them only in the buffer either.
    private func flushScratchpadAutosaveBeforeSwitch() {
        guard let root = scratchpadRoot,
              ScratchpadHotAction.relationship(
                  currentWorkspace: workspaceSession.openWorkspace?.url,
                  scratchpadRoot: root) != .outside else { return }
        _ = model.flushAutosave()
    }

    /// Keep Both (issue #73): the other (disk) version is written
    /// beside the file first, then the buffer becomes the file, so
    /// neither version is lost. The buffer reloads clean from the
    /// text just saved and the tree refreshes to show both files.
    /// Returns false on any failure so callers never mark conflict
    /// versions resolved over an incomplete Keep Both. An iCloud
    /// conflict passes the conflicting version's text explicitly;
    /// external-change conflicts default to the disk copy.
    @discardableResult
    private func performKeepBoth(forPath path: String, otherText: String? = nil) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let document = model.document(forPath: path),
              let siblingText = otherText
                  ?? (try? String(contentsOf: url, encoding: .utf8)) else {
            workspaceSession.errorMessage =
                "Couldn't keep both versions of “\(url.lastPathComponent)”."
            return false
        }
        do {
            let sibling = try ScratchpadConflictResolver.keepBoth(
                bufferText: document.text,
                otherText: siblingText,
                originalURL: url)
            _ = model.reloadDocumentFromDisk(forPath: path)
            treeStore.reload(url.deletingLastPathComponent())
            refreshWorkspaceFileCache()
            EditorAccessibilityAnnouncer.announce(
                "Kept both versions. The other version is \(sibling.lastPathComponent).")
            return true
        } catch {
            workspaceSession.errorMessage =
                "Couldn't keep both versions of “\(url.lastPathComponent)”: "
                + error.localizedDescription
            return false
        }
    }

    /// Prompts once for an open Scratchpad document that iCloud
    /// reports an unresolved conflicting version for *and* whose
    /// buffer/disk/saved texts actually diverge (issue #73) — a
    /// clean identical copy never prompts over metadata alone.
    private func presentICloudConflictsIfNeeded() {
        guard !showICloudConflictConfirmation,
              pendingICloudConflictPath == nil,
              externalDiffPath == nil,
              scratchpadRoot != nil else { return }
        for document in model.documents
        where model.isInScratchpad(document.path) && !document.isRemote {
            let url = URL(fileURLWithPath: document.path)
            guard ScratchpadConflictResolver.hasUnresolvedConflict(at: url) else { continue }
            let diskText = try? String(contentsOf: url, encoding: .utf8)
            let decision = ScratchpadConflictDecision.decide(
                savedText: document.savedText,
                bufferText: document.text,
                diskText: diskText)
            guard decision == .needsUserChoice || document.isDirty else { continue }
            pendingICloudConflictPath = document.path
            showICloudConflictConfirmation = true
            EditorAccessibilityAnnouncer.announce(
                "\(document.displayName) has a conflicting version from another device.")
            return
        }
    }

    /// iCloud metadata changed under the Scratchpad (issue #73):
    /// refresh badges/listings, and open any file whose download
    /// just finished while the user was waiting on it.
    private func handleScratchpadMetadataUpdate() {
        treeStore.reloadLoadedDirectories()
        presentICloudConflictsIfNeeded()
        guard !downloadingScratchpadPaths.isEmpty else { return }
        for path in Array(downloadingScratchpadPaths) {
            let url = URL(fileURLWithPath: path)
            let status = (try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]))?
                .ubiquitousItemDownloadingStatus
            if ScratchpadCloudState.state(downloadingStatus: status) != .notDownloaded {
                downloadingScratchpadPaths.remove(path)
                if workspaceSession.selectedFileURL == url {
                    openWorkspaceFile(url)
                }
            }
        }
    }

    /// Writes the Scratchpad session when this window is rooted at it,
    /// so a later hot action can restore those tabs and the cursor.
    private func captureScratchpadSession() {
        guard let root = scratchpadRoot,
              ScratchpadHotAction.relationship(
                currentWorkspace: workspaceSession.openWorkspace?.url,
                scratchpadRoot: root) == .root
        else { return }
        scratchpadSessions.save(model.restorationState(layoutMode: lastLayoutMode))
    }

    private func restoreScratchpadSessionIfRequested(opened: URL?) {
        guard pendingScratchpadRestore, let opened, let root = scratchpadRoot else { return }
        guard ScratchpadHotAction.relationship(
            currentWorkspace: opened, scratchpadRoot: root) == .root
        else { return }
        pendingScratchpadRestore = false
        if let session = scratchpadSessions.load() {
            model.apply(session)
            // Place the real editor caret at the restored position
            // (the model cursor alone only moves the status bar).
            caretCharIndex = 0
            revealRequest = EditorRevealRequest(
                line: model.cursorLine, column: model.cursorColumn)
        }
    }

    /// Wires the window's remote/Keychain stores into source control and the
    /// clone model, honoring the user's chosen SSH key for git (if any).
    private func attachSourceControlRemote() {
        remoteStore.ensureLoaded()
        let preferred = UserDefaults.standard
            .string(forKey: SourceControlSSHAuthProvider.gitSSHKeyDefaultsKey)
            .flatMap { $0.isEmpty ? nil : UUID(uuidString: $0) }
        sourceControl.attach(
            remoteStore: remoteStore,
            promptCoordinator: hostKeyPrompts,
            preferredKeyID: preferred)
        cloneModel.attach(
            remoteStore: remoteStore,
            promptCoordinator: hostKeyPrompts,
            preferredKeyID: preferred)
    }

    /// Opens a picked folder, prompting first when the current
    /// folder holds unsaved edits.
    private func requestOpenFolder(_ url: URL) {
        flushScratchpadAutosaveBeforeSwitch()
        captureScratchpadSession()
        let current = workspaceSession.openWorkspace?.url.standardizedFileURL
        guard current != url.standardizedFileURL,
              !model.dirtyDocuments(under: workspaceSession.openWorkspace?.url).isEmpty
        else {
            workspaceSession.openFolder(at: url)
            return
        }
        pendingWorkspaceOpen = .folder(url)
        showWorkspaceSwitchConfirmation = true
    }

    /// Opens a recent workspace, prompting first when needed.
    /// Re-opening the folder already open never prompts.
    private func requestOpenRecent(_ recent: RecentWorkspace) {
        flushScratchpadAutosaveBeforeSwitch()
        captureScratchpadSession()
        guard workspaceSession.openWorkspace?.recentID != recent.id,
              !model.dirtyDocuments(under: workspaceSession.openWorkspace?.url).isEmpty
        else {
            workspaceSession.open(recent: recent)
            return
        }
        pendingWorkspaceOpen = .recent(recent)
        showWorkspaceSwitchConfirmation = true
    }

    /// Closes the workspace, prompting first when it holds unsaved edits.
    private func requestCloseWorkspace() {
        flushScratchpadAutosaveBeforeSwitch()
        captureScratchpadSession()
        guard !model.dirtyDocuments(under: workspaceSession.openWorkspace?.url).isEmpty
        else {
            workspaceSession.closeWorkspace()
            return
        }
        pendingWorkspaceOpen = .closeWorkspace
        showWorkspaceSwitchConfirmation = true
    }

    private func performPendingWorkspaceOpen() {
        switch pendingWorkspaceOpen {
        case .folder(let url):
            workspaceSession.openFolder(at: url)
        case .recent(let recent):
            workspaceSession.open(recent: recent)
        case .closeWorkspace:
            workspaceSession.closeWorkspace()
        case nil:
            break
        }
        pendingWorkspaceOpen = nil
    }

    /// Saves every dirty local document that has a backing file
    /// (samples and previews can't be saved and don't block).
    /// Returns false when any save failed — conflicts included.
    private func saveAllDirtyDocuments() async -> Bool {
        var allSaved = true
        let targets = model.documents.filter {
            $0.isDirty && !$0.isRemote && !$0.isPreviewOnly && $0.path.hasPrefix("/")
        }
        for document in targets {
            if !(await model.saveDocumentAsync(forPath: document.path)) {
                allSaved = false
            }
        }
        if allSaved { refreshSourceControlIfReady() }
        return allSaved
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
        case .projectSearch: showBottomPanel(.search)
        default: break
        }
    }

    /// Entry point for font-size chords (⌘+ / ⌘− / ⌘0, issue
    /// #45) arriving from the Metal view's keymap. Steps from the
    /// size on screen (`currentSize`), exactly like a pinch
    /// starting point; reset returns to Dynamic Type.
    private func handleFontSizeKeyCommand(
        _ action: EditorKeyAction, currentSize: CGFloat
    ) {
        switch action {
        case .increaseFontSize:
            editorSettings.adjustFontSize(by: 1, fallback: Double(currentSize))
        case .decreaseFontSize:
            editorSettings.adjustFontSize(by: -1, fallback: Double(currentSize))
        case .resetFontSize:
            editorSettings.resetFontSizeToDynamicType()
        default:
            break
        }
    }

    private func openFindBar() {
        showFindBar = true
        bindFindModelToSelectedDocument()
    }

    private func closeFindBar() {
        findModel.cancelPendingRefresh()
        findModel.detach()
        showFindBar = false
        // Return keyboard focus to the editor (a reveal makes
        // the Metal view first responder), keeping the current
        // match selected when there is one.
        if let match = findModel.currentMatch {
            revealFindMatch(match)
        }
    }

    private func refreshFindModel() {
        if let native = selectedNativeDocument {
            findModel.refresh(
                document: native,
                caretCharIndex: metalEditorRef.view?.caretCharIndex ?? caretCharIndex)
        } else {
            findModel.refresh(
                text: model.selectedDocument?.text ?? "",
                caretCharIndex: caretCharIndex)
        }
    }

    private var selectedNativeDocument: NativeEditorDocument? {
        guard let selected = model.selectedDocument else { return nil }
        return model.nativeDocument(forPath: selected.path)
    }

    /// Binds the find model to the selected document's live engine buffer
    /// (issue #182) so edits, replace-all and undo refresh matches and
    /// highlight ranges synchronously without a stale text snapshot.
    private func bindFindModelToSelectedDocument() {
        guard let native = selectedNativeDocument else {
            findModel.detach()
            return
        }
        let editorView = metalEditorRef.view
        findModel.attach(document: native) {
            editorView?.caretCharIndex ?? 0
        }
    }

    /// Debounced variant for the per-keystroke document-edit
    /// path (wave-2C S3); see `FindReplaceViewModel.scheduleRefresh`.
    private func scheduleFindModelRefresh() {
        if let native = selectedNativeDocument {
            findModel.scheduleRefresh(
                document: native,
                caretCharIndex: metalEditorRef.view?.caretCharIndex ?? caretCharIndex)
        } else {
            findModel.scheduleRefresh(
                text: model.selectedDocument?.text ?? "",
                caretCharIndex: caretCharIndex)
        }
    }

    private func findNextOccurrence() {
        if !showFindBar {
            // ⌘G with the bar closed opens it and reveals the
            // match at/after the caret; the next press advances.
            showFindBar = true
            bindFindModelToSelectedDocument()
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
            bindFindModelToSelectedDocument()
        }
        if let match = findModel.previous() {
            revealFindMatch(match)
        }
    }

    /// Reveals a find match: caret at its end, match selected,
    /// scrolled into view (the reveal path does all three). The
    /// document-backed find engine already reports the 0-based
    /// logical line and Character column, so no text snapshot is
    /// needed here and offsets stay current after edits.
    private func revealFindMatch(_ match: FindMatch) {
        revealRequest = EditorRevealRequest(
            line: match.line + 1, column: match.column + 1,
            selectionRange: match.range)
    }

    private func replaceCurrentFindMatch() {
        guard let document = model.selectedDocument, !document.isPreviewOnly else { return }
        let edit: (range: Range<Int>, insertion: String)?
        if let native = model.nativeDocument(forPath: document.path) {
            edit = findModel.replacementEdit(in: native)
        } else {
            edit = findModel.replacementEdit(in: document.text)
        }
        guard let edit else { return }
        applyFindReplaceEdit(range: edit.range, insertion: edit.insertion, in: document)
    }

    private func replaceAllFindMatches() {
        guard let document = model.selectedDocument, !document.isPreviewOnly else { return }
        let result: (text: String, count: Int)?
        let fullRange: Range<Int>
        if let native = model.nativeDocument(forPath: document.path) {
            result = findModel.replaceAllResult(in: native)
            fullRange = 0..<native.text.count
        } else {
            result = findModel.replaceAllResult(in: document.text)
            fullRange = 0..<document.text.count
        }
        guard let result, result.count > 0 else { return }
        applyFindReplaceEdit(
            range: fullRange, insertion: result.text, in: document)
    }

    /// Applies one replace edit: through the Metal view (one undo
    /// step, caret after the insertion) when available, else directly
    /// through the selected document's single Editor authority for the
    /// plain `TextEditor` fallback.
    private func applyFindReplaceEdit(range: Range<Int>, insertion: String, in document: EditorDocument) {
        if MetalEditorAvailability.isAvailable {
            findReplaceRequest = EditorFindReplaceRequest(
                range: range, insertion: insertion, targetPath: document.path)
        } else if let native = model.nativeDocument(forPath: document.path),
                  !native.isPreviewOnly {
            let text = native.text
            let lower = max(0, min(range.lowerBound, text.count))
            let upper = max(lower, min(range.upperBound, text.count))
            let map = UTF16OffsetMap(text)
            let scalarLower = native.charIndex(
                forUTF16Offset: map.utf16Offset(forCharIndex: lower))
            let scalarUpper = native.charIndex(
                forUTF16Offset: map.utf16Offset(forCharIndex: upper))
            _ = try? native.replaceRange(scalarLower..<scalarUpper, with: insertion)
        }
    }

    /// The search root + transport for the panel: the open
    /// local workspace folder, else the remote workspace session
    /// (the search runs on the host under its open folder; with
    /// no folder open the transport fails with connect/open
    /// guidance), else an empty local search that finds nothing
    /// — the panel's empty state explains what to open instead.
    private func makeProjectSearchContext() -> (root: String, transport: ProjectSearchTransport) {
        if let url = workspaceSession.openWorkspace?.url {
            return (url.path, LocalProjectSearchTransport())
        }
        if let workspace = remoteSession.openWorkspace {
            return (workspace.rootPath, RemoteWorkspaceSearchTransport(
                session: remoteSession, hostDisplayName: workspace.host.displayName))
        }
        if let host = selectedHost {
            return (resolvedRemoteRoot(), RemoteWorkspaceSearchTransport(
                session: remoteSession, hostDisplayName: host.displayName))
        }
        return ("", LocalProjectSearchTransport())
    }

    /// Jumps to a project-search hit: opens (or focuses) its file
    /// and reveals the match selected. Also seeds the find bar
    /// with the search query/options, so ⌘F continues in-file
    /// with the same pattern. Hits under the open remote
    /// workspace root name host paths, so they open through the
    /// remote session and reveal once loaded.
    private func jumpToProjectHit(_ hit: ProjectSearchHit) {
        if model.document(forPath: hit.filePath) != nil {
            model.select(path: hit.filePath)
        } else if isRemoteSearchHit(hit) {
            Task {
                await openRemoteFileAsync(hit.filePath)
                revealProjectHit(hit)
            }
            return
        } else if !model.openTextFile(at: URL(fileURLWithPath: hit.filePath)) {
            workspaceSession.errorMessage =
                "Can't open “\(hit.relativePath)” from the search result."
            return
        }
        revealProjectHit(hit)
    }

    /// Whether a panel hit lives under the connected remote
    /// workspace's root (session searches return host paths).
    private func isRemoteSearchHit(_ hit: ProjectSearchHit) -> Bool {
        guard let root = remoteSession.openWorkspace?.rootPath else { return false }
        return hit.filePath == root || hit.filePath.hasPrefix(root + "/")
    }

    /// Reveals an opened hit's match and seeds the find bar
    /// (see `jumpToProjectHit`). No-ops when the file never
    /// opened (the opener already reported why).
    private func revealProjectHit(_ hit: ProjectSearchHit) {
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
                            range: 0..<currentText.count, insertion: planned.text,
                            targetPath: openDocument.path)
                    } else if let native = model.nativeDocument(forPath: group.filePath),
                              !native.isPreviewOnly {
                        _ = try? native.setText(planned.text)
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
        // Issue #2: UI tests pass --kestrel-uitest-workspace to get a
        // deterministic folder (Documents/UITestWorkspace/hello.txt)
        // without driving the Files document picker, which XCUITest
        // cannot do portably in CI. Production launches never pass
        // the argument, so this is inert outside UI tests.
        deferred.register(name: "UITestWorkspace", priority: 5) { [workspaceSession, model] in
            Self.seedUITestWorkspaceIfRequested(session: workspaceSession, model: model)
        }
        deferred.register(name: "RestoreWorkspace", priority: 10) { [workspaceSession] in
            workspaceSession.restoreMostRecent()
        }
        deferred.register(name: "StartMemoryWatchdog", priority: 20) { [model] in
            model.memoryWatchdog.startPolling()
        }
        // Issue #16: a previously picked vimrc loads after the
        // first frame (bookmark resolution can stall on a slow
        // provider; it has no place near launch).
        deferred.register(name: "LoadVimrc", priority: 30) { [vimUI, vimrcStore] in
            if let text = vimrcStore.vimrcTextIfChanged() {
                vimUI.requestVimrcLoad(text: text)
            }
        }
        #if DEBUG
        // Issue #259: with --kestrel-uitest-open-scratchpad, land on
        // the Scratchpad once startup seeding/restore has run (last
        // priority) by driving the same openScratchpad() path ⌘⇧J
        // takes, so the settled screen matches the smoke journey's
        // final screen. DEBUG-only launch seam: compiled out of
        // release builds, which ignore the argument.
        if Self.uiTestDirectScratchpadRequested {
            deferred.register(name: "UITestDirectScratchpad", priority: 40) {
                self.openScratchpad()
            }
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            LaunchProfiler.shared.markFirstFrame()
            DeferredStartupTasks.shared.runDeferredTasks()
        }
    }

    private func openWorkspaceFile(_ url: URL) {
        workspaceSession.select(fileURL: url)
        // Issue #73: an evicted iCloud file downloads on open (with
        // the downloading banner) instead of opening empty; the
        // metadata monitor reopens it when the download lands.
        if ScratchpadCloudDownloader.startDownloadingIfNeeded(at: url) {
            downloadingScratchpadPaths.insert(url.path)
            EditorAccessibilityAnnouncer.announce(
                "Downloading \(url.lastPathComponent) from iCloud.")
            return
        }
        downloadingScratchpadPaths.remove(url.path)
        if !model.openTextFile(at: url) {
            workspaceSession.errorMessage = "“\(url.lastPathComponent)” isn't readable UTF-8 text, so Kestrel can't edit it here."
            return
        }
        presentICloudConflictsIfNeeded()
    }

    /// `--kestrel-uitest-reset-state` (issue #96): UI tests pass
    /// this so a run starts from a deterministic state — every
    /// crash-recovery entry discarded (see
    /// `presentRecoveriesIfNeeded`, which runs before the deferred
    /// seeding below and therefore owns the discard) and the
    /// seeded workspace file rewritten to its canonical contents
    /// (a saved smoke edit otherwise keeps appending across
    /// reruns). Inert without the launch argument.
    private static var uiTestResetRequested: Bool {
        ProcessInfo.processInfo.arguments.contains("--kestrel-uitest-reset-state")
    }

    /// `--kestrel-uitest-open-scratchpad` (issue #259): DEBUG-only
    /// direct-launch seam so UI tests can reach the settled
    /// Scratchpad screen without driving the whole smoke journey
    /// first. Compiled out of release builds — the argument string
    /// does not ship and the check is always false there, so release
    /// builds ignore the argument entirely.
    private static var uiTestDirectScratchpadRequested: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--kestrel-uitest-open-scratchpad")
        #else
        false
        #endif
    }

    /// Deterministic Java fixture seeded into the UI-test workspace
    /// (issue #741 folds UI test). Twelve lines; the `alpha` method
    /// body (lines 2–6, 1-based) is a five-line syntax fold.
    static let foldsUITestFixture = """
    class FoldDemo {
        static int alpha(int x) {
            int a = x + 1;
            int b = a * 2;
            int c = b - 3;
            return c;
        }

        static int beta(int y) {
            return y + 1;
        }
    }

    """

    /// Deterministic four-line fixture for the `:marks` / `:jumps`
    /// panel UI tests (issue #187): short, distinct line text so
    /// 1-based line/column assertions and excerpts are unambiguous.
    static let marksUITestFixture = "alpha\nbeta\ngamma\ndelta"

    /// Issue #2 UI-test seam: with `--kestrel-uitest-workspace`,
    /// create (once) Documents/UITestWorkspace/hello.txt in the app
    /// container, open it as the workspace, and open the file — the
    /// state a user reaches through the Files picker, without the
    /// picker. Inert without the launch argument.
    private static func seedUITestWorkspaceIfRequested(
        session: WorkspaceSession,
        model: EditorWindowModel
    ) {
        guard ProcessInfo.processInfo.arguments.contains("--kestrel-uitest-workspace") else {
            return
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let workspace = documents.appendingPathComponent("UITestWorkspace", isDirectory: true)
        let file = workspace.appendingPathComponent("hello.txt")
        do {
            try FileManager.default.createDirectory(
                at: workspace, withIntermediateDirectories: true)
            if uiTestResetRequested
                || !FileManager.default.fileExists(atPath: file.path) {
                // Issue #96: with the reset argument, rewrite the
                // canonical contents every run; without it, keep
                // the original create-once behaviour.
                try "hello from the smoke test\n".write(
                    to: file, atomically: true, encoding: .utf8)
            }
            // Issue #741 UI-test fixture: a deterministic Java source
            // with a multi-line method body (a syntax fold) so the
            // FoldsUITests can close/open folds on a real document.
            let folds = workspace.appendingPathComponent("folds.java")
            try Self.foldsUITestFixture.write(
                to: folds, atomically: true, encoding: .utf8)
            // Issue #187 UI-test fixture: deterministic four-line
            // `marks.txt` for the `:marks` / `:jumps` panel tests.
            let marks = workspace.appendingPathComponent("marks.txt")
            try Self.marksUITestFixture.write(
                to: marks, atomically: true, encoding: .utf8)
        } catch {
            session.errorMessage = "Couldn't seed the UI test workspace. \(error.localizedDescription)"
            return
        }
        session.openFolder(at: workspace)
        session.select(fileURL: file)
        _ = model.openTextFile(at: file)
    }

    // MARK: - Unsaved changes + crash recovery (issue #50)

    /// Sheet item wrapping the diff sheet's file path.
    private struct ExternalDiffItem: Identifiable {
        let path: String
        var id: String { path }
    }

    private var externalDiffItem: Binding<ExternalDiffItem?> {
        Binding(
            get: { externalDiffPath.map { ExternalDiffItem(path: $0) } },
            set: { externalDiffPath = $0?.path })
    }

    /// Disk-state token for prompt de-duplication: the same token
    /// asked once stays asked until the file changes again (or is
    /// deleted/recreated). `DiskFingerprint` itself is the token
    /// source; this renders its absence (deleted) distinctly.
    private func externalStateToken(forPath path: String) -> String {
        guard let fingerprint = DiskFingerprint.current(
            for: URL(fileURLWithPath: path))
        else { return "deleted" }
        return "\(fingerprint.modificationDate.timeIntervalSince1970)-\(fingerprint.sizeBytes)"
    }

    /// Prompts once per distinct disk state for the first dirty
    /// document whose file changed under it (issue #50). Clean
    /// documents auto-reloaded already; conflicts and deletions
    /// wait here for reload / keep mine / view diff.
    private func presentExternalConflictsIfNeeded() {
        guard !showExternalConflictConfirmation,
              pendingExternalConflictPath == nil,
              externalDiffPath == nil
        else { return }
        for conflict in model.externalConflicts() {
            let token = externalStateToken(forPath: conflict.path)
            if promptedExternalTokens[conflict.path] == token { continue }
            promptedExternalTokens[conflict.path] = token
            pendingExternalConflictPath = conflict.path
            pendingExternalVerdict = conflict.verdict
            showExternalConflictConfirmation = true
            let name = (conflict.path as NSString).lastPathComponent
            EditorAccessibilityAnnouncer.announce(
                conflict.verdict == .deleted
                    ? "\(name) was deleted on disk. Your unsaved edits are in the buffer."
                    : "\(name) changed on disk and has unsaved edits.")
            return
        }
    }

    /// Offers crash-recovered buffers from a previous run
    /// (issue #50): prunes entries whose payload already equals
    /// the file (save landed, app died before cleanup), then
    /// presents the restore/discard sheet once per window.
    private func presentRecoveriesIfNeeded() {
        guard !didPresentRecovery else { return }
        didPresentRecovery = true
        // Issue #96: UI tests pass --kestrel-uitest-reset-state so
        // a recovery entry left by a failed run (dirty buffer,
        // app terminated) cannot block the next run behind the
        // non-dismissable recovery sheet. Discard every entry
        // instead of presenting; production launches never pass
        // the argument.
        if Self.uiTestResetRequested {
            if let recoveryStore = model.recoveryStore {
                for entry in recoveryStore.entries() {
                    recoveryStore.discard(id: entry.id)
                }
            }
            return
        }
        _ = model.pruneObsoleteRecoveryEntries()
        let entries = model.recoveryEntries()
        guard !entries.isEmpty else { return }
        recoverySheetEntries = entries
        showRecoverySheet = true
    }

    /// Restores one entry from the recovery sheet; on refusal
    /// (the document is already open with different unsaved
    /// edits) the entry stays listed with the reason.
    private func restoreRecoveryEntry(_ entry: RecoveryEntry) {
        if model.restoreRecoveredEntry(entry) {
            recoverySheetEntries.removeAll { $0.id == entry.id }
            EditorAccessibilityAnnouncer.announce(
                "Recovered \(entry.displayName).")
            if recoverySheetEntries.isEmpty { showRecoverySheet = false }
        } else {
            workspaceSession.errorMessage =
                "“\(entry.displayName)” is already open with unsaved changes, "
                + "so the recovered copy can't replace it. Discard it, or close that tab first."
        }
    }

    @discardableResult
    private func saveSelectedDocument() -> Bool {
        guard let selected = model.selectedDocument else { return false }
        if selected.isRemote {
            // Remote saves round-trip to the daemon (issue #24);
            // the async path clears the dirty marker on success
            // and reports failures through `errorMessage`.
            Task { await saveSelectedDocumentAsync() }
            return true
        }
        if model.saveDocument(forPath: selected.path) {
            // Issue #5: a successful save has no visual trace
            // beyond the dirty marker clearing — announce it so
            // VoiceOver users get the same confirmation.
            EditorAccessibilityAnnouncer.announce("Saved \(selected.displayName).")
            refreshSourceControlIfReady()
            debugBreakpointSyncTask?.cancel()
            debug.resendBreakpoints(forPath: selected.path)
            return true
        }
        // Issue #73: a refused save over an unresolved iCloud
        // conflict surfaces Keep Mine / Use Other / Keep Both.
        if model.hasUnresolvedScratchpadConflict(forPath: selected.path) {
            pendingICloudConflictPath = selected.path
            showICloudConflictConfirmation = true
            return false
        }
        // Issue #43: a refusal because the file changed on disk
        // gets the overwrite/reload choice, not a bare error.
        if model.hasExternalChange(forPath: selected.path) {
            pendingSaveConflictPath = selected.path
            showSaveConflictConfirmation = true
            return false
        }
        workspaceSession.errorMessage = "Couldn't save “\(selected.displayName)”."
        return false
    }

    /// Saves a remote document to the host through the daemon and
    /// resyncs the language server so diagnostics reflect what is
    /// now on the host.
    private func saveSelectedDocumentAsync() async {
        guard let selected = model.selectedDocument else { return }
        if await model.saveDocumentAsync(forPath: selected.path) {
            EditorAccessibilityAnnouncer.announce("Saved \(selected.displayName).")
            if !selected.isRemote { refreshSourceControlIfReady() }
            debugBreakpointSyncTask?.cancel()
            debug.resendBreakpoints(forPath: selected.path)
            if selected.isRemote, let lsp = remoteSession.lspSession, lsp.isReady,
               let freshText = model.document(forPath: selected.path)?.text {
                try? await lsp.didChange(path: selected.path, text: freshText)
            }
        } else if model.hasUnresolvedScratchpadConflict(forPath: selected.path) {
            pendingICloudConflictPath = selected.path
            showICloudConflictConfirmation = true
        } else if model.hasExternalChange(forPath: selected.path) {
            // Local save refused over an external edit (issue #43):
            // offer overwrite/reload instead of a bare error.
            pendingSaveConflictPath = selected.path
            showSaveConflictConfirmation = true
        } else {
            workspaceSession.errorMessage = "Couldn't save “\(selected.displayName)”."
        }
    }

    // MARK: - Remote workspace wiring (issue #24)

    /// Connects the window model to the remote session: saves route to
    /// the host, and live-watch changes reload clean remote buffers.
    /// Installed on appear; both closures capture the stable
    /// `@StateObject`/`@State` model instances for this scene.
    private func wireRemoteSession() {
        let session = remoteSession
        let windowModel = model
        model.remoteTextSaver = { path, text in
            do {
                try await session.writeText(text, at: path)
                return true
            } catch {
                return false
            }
        }
        remoteSession.onRemoteFileChanged = { path in
            Task { @MainActor in
                guard let document = windowModel.document(forPath: path),
                      document.isRemote, !document.isDirty, document.holdsFullText,
                      let text = try? await session.readText(at: path) else { return }
                _ = windowModel.reloadRemoteText(text, forPath: path)
            }
        }
    }

    // MARK: - Remote terminal (issue #192)

    /// Keeps the terminal pane's session in step with the remote
    /// workspace connection. Called when the pane becomes visible or
    /// the connection state changes: connected → open a shell on the
    /// host (cwd = the open remote folder when there is one, else the
    /// daemon's first root); disconnected → return to the idle state.
    private func syncTerminal() {
        guard showTerminalPane else { return }
        guard remoteSession.isConnected, let client = remoteSession.client else {
            terminalModel.connectionLost()
            return
        }
        let hostName: String
        if case .connected(let name) = remoteSession.connectionState {
            hostName = name
        } else {
            hostName = "remote host"
        }
        let cwd = remoteSession.openWorkspace?.rootPath
        Task {
            await terminalModel.openIfNeeded(client: client, hostName: hostName, cwd: cwd)
        }
    }

    /// Restarts the shell (fresh PTY session) on the connected host, or
    /// reports the disconnected state when there is no host.
    private func restartTerminal() {
        guard remoteSession.isConnected, let client = remoteSession.client else {
            terminalModel.connectionLost()
            return
        }
        let hostName: String
        if case .connected(let name) = remoteSession.connectionState {
            hostName = name
        } else {
            hostName = "remote host"
        }
        let cwd = remoteSession.openWorkspace?.rootPath
        Task {
            await terminalModel.open(client: client, hostName: hostName, cwd: cwd)
        }
    }

    private func openRemoteFile(_ path: String) {
        Task { await openRemoteFileAsync(path) }
    }

    /// Reads a remote file into the editor (bounded preview for
    /// preview-tier sizes, mirroring local large files) and syncs it
    /// with the workspace language server. The session owns the
    /// host-only read path (#186/#193): no local FileManager access.
    private func openRemoteFileAsync(_ path: String) async {
        guard let workspace = remoteSession.openWorkspace else { return }
        if await remoteSession.openRemoteFile(at: path, into: model) { return }
        if let message = remoteSession.errorMessage {
            workspaceSession.errorMessage = message
        } else {
            workspaceSession.errorMessage = "Couldn't open “\(RemoteWorkspaceSession.baseName(path))” on \(workspace.host.displayName)."
        }
    }

    /// Debounced `textDocument/didChange` for the selected remote
    /// document, so diagnostics track typing without a round-trip per
    /// keystroke.
    private func scheduleRemoteLspSync() {
        guard let document = model.selectedDocument,
              document.isRemote, !document.isPreviewOnly,
              let lsp = remoteSession.lspSession, lsp.isReady else { return }
        let path = document.path
        let text = document.text
        lspChangeTask?.cancel()
        lspChangeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            try? await lsp.didChange(path: path, text: text)
        }
    }

    private func requestCompletions() {
        guard let document = model.selectedDocument, document.isRemote,
              let lsp = remoteSession.lspSession else { return }
        let path = document.path
        // Editor coordinates are 1-based characters; LSP wants
        // 0-based line/character. (UTF-16 vs character units differ
        // only outside the BMP; code at the caret is fine.)
        let line = max(0, model.cursorLine - 1)
        let character = max(0, model.cursorColumn - 1)
        Task {
            do {
                completionItems = try await lsp.completion(
                    path: path, line: line, character: character)
            } catch {
                completionItems = []
                workspaceSession.errorMessage = "Couldn't get completions. \(error.localizedDescription)"
            }
            showCompletions = true
        }
    }

    private func insertCompletion(_ item: RemoteCompletionItem) {
        guard let document = model.selectedDocument,
              document.isRemote, !document.isPreviewOnly else { return }
        let newText = RemoteCompletionInserter.inserting(
            item.insertionText, into: document.text,
            atLine: model.cursorLine, column: model.cursorColumn)
        if let native = model.nativeDocument(forPath: document.path),
           !native.isPreviewOnly {
            _ = try? native.setText(newText)
        }
    }

    // MARK: - Remote LSP navigation (issue #193)

    private func remoteLspContext() -> (document: EditorDocument, lsp: RemoteLspSession)? {
        guard let document = model.selectedDocument,
              document.isRemote, !document.isPreviewOnly else {
            lspNotice = "Open a remote file to use language-server navigation."
            return nil
        }
        guard let lsp = remoteSession.lspSession, lsp.isReady else {
            lspNotice = "No language server is running for this file."
            return nil
        }
        return (document, lsp)
    }

    private func requireLspCapability(
        _ lsp: RemoteLspSession, _ feature: NavigationFeature, label: String
    ) -> Bool {
        guard lsp.supports(feature) else {
            lspNotice = "The language server doesn't support \(label)."
            return false
        }
        return true
    }

    /// Shows the hover card anchored at the editor caret.
    private func requestHover() {
        guard let (document, lsp) = remoteLspContext(),
              requireLspCapability(lsp, .hover, label: "hover") else { return }
        let path = document.path
        let line = model.cursorLine
        let column = model.cursorColumn
        let caret = metalEditorRef.view?.caretRectInBounds()
        hoverCardAnchor = caret.map { CGPoint(x: $0.minX, y: $0.maxY) }
            ?? CGPoint(x: 24, y: 24)
        Task { @MainActor in
            do {
                let info = try await remoteSession.hover(
                    atPath: path, line: line, column: column)
                if let info {
                    hoverCard = info
                    lspNotice = nil
                } else {
                    hoverCard = nil
                    lspNotice = "No hover information at the cursor."
                }
            } catch {
                hoverCard = nil
                workspaceSession.errorMessage = "Hover failed. \(error.localizedDescription)"
            }
        }
    }

    /// Go-to-definition: jumps through the same host-only open path
    /// as problem taps, never touching local FileManager.
    private func goToDefinition() {
        guard let (document, lsp) = remoteLspContext(),
              requireLspCapability(lsp, .definition, label: "go-to-definition") else { return }
        let path = document.path
        let line = model.cursorLine
        let column = model.cursorColumn
        Task { @MainActor in
            do {
                let targets = try await remoteSession.definition(
                    atPath: path, line: line, column: column)
                guard let first = targets.first else {
                    lspNotice = "No definition found at the cursor."
                    return
                }
                await jumpToRemoteTarget(first)
            } catch {
                workspaceSession.errorMessage = "Go to Definition failed. \(error.localizedDescription)"
            }
        }
    }

    private func goToTypeDefinition() {
        guard let (document, lsp) = remoteLspContext(),
              requireLspCapability(lsp, .typeDefinition, label: "go-to-type-definition") else { return }
        let path = document.path
        let line = model.cursorLine
        let column = model.cursorColumn
        Task { @MainActor in
            do {
                let targets = try await remoteSession.typeDefinition(
                    atPath: path, line: line, column: column)
                guard let first = targets.first else {
                    lspNotice = "No type definition found at the cursor."
                    return
                }
                await jumpToRemoteTarget(first)
            } catch {
                workspaceSession.errorMessage = "Go to Type Definition failed. \(error.localizedDescription)"
            }
        }
    }

    private func requestReferences() {
        guard let (document, lsp) = remoteLspContext(),
              requireLspCapability(lsp, .references, label: "find references") else { return }
        let path = document.path
        let line = model.cursorLine
        let column = model.cursorColumn
        let symbol = currentWord(in: document.text, line: line, column: column)
        Task { @MainActor in
            do {
                let items = try await remoteSession.references(
                    atPath: path, line: line, column: column)
                referenceSymbol = symbol.isEmpty ? "References" : symbol
                referenceItems = items
                showReferences = true
                if items.isEmpty {
                    lspNotice = "No references found for \(symbol.isEmpty ? "this symbol" : symbol)."
                } else {
                    lspNotice = nil
                }
            } catch {
                workspaceSession.errorMessage = "Find References failed. \(error.localizedDescription)"
            }
        }
    }

    private func requestRename() {
        guard let (document, lsp) = remoteLspContext(),
              requireLspCapability(lsp, .rename, label: "rename") else { return }
        let path = document.path
        let line = model.cursorLine
        let column = model.cursorColumn
        let fallback = currentWord(in: document.text, line: line, column: column)
        Task { @MainActor in
            var placeholder: String?
            if let prepared = try? await remoteSession.prepareRename(
                atPath: path, line: line, column: column) {
                placeholder = prepared.placeholder
            }
            let initial = (placeholder?.isEmpty == false ? placeholder : nil) ?? fallback
            let symbol = initial.isEmpty ? "Symbol" : initial
            renameContext = RemoteRenameContext(
                path: path, line: line, column: column,
                symbol: symbol, initialName: initial)
        }
    }

    @MainActor
    private func performRename(context: RemoteRenameContext, newName: String) async -> String? {
        do {
            guard let edit = try await remoteSession.renameSymbol(
                atPath: context.path, line: context.line, column: context.column,
                newName: newName) else {
                lspNotice = "The language server doesn't support rename."
                return nil
            }
            guard !edit.isEmpty else {
                lspNotice = "The language server returned no rename edits."
                return nil
            }
            let outcome = try await remoteSession.applyWorkspaceEdit(edit, updating: model)
            let files = outcome.changedPaths.count
            let edits = outcome.editCount
            lspNotice = "Renamed to \(newName): \(edits) edit\(edits == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")."
            hoverCard = nil
            return nil
        } catch {
            return "Rename failed. \(error.localizedDescription)"
        }
    }

    private func jumpToRemoteReference(_ item: RemoteReferenceItem) {
        let target = item.target
        Task { @MainActor in
            await jumpToRemoteTarget(target)
        }
    }

    /// Opens/focuses the target host file through the remote session
    /// and reveals its 1-based line/column.
    @MainActor
    private func jumpToRemoteTarget(_ target: RemoteNavigationTarget) async {
        guard await openRemoteDocument(target.path) else {
            let name = RemoteWorkspaceSession.baseName(target.path)
            lspNotice = "Couldn't open \(name) on the host."
            return
        }
        model.select(path: target.path)
        model.cursorLine = target.line
        model.cursorColumn = target.column
        revealRequest = EditorRevealRequest(line: target.line, column: target.column)
        hoverCard = nil
    }

    /// Identifier around a 1-based editor position, used for rename
    /// prefill and panel headings when the server offers no placeholder.
    private func currentWord(in text: String, line: Int, column: Int) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.indices.contains(line - 1) else { return "" }
        let characters = Array(lines[line - 1])
        guard !characters.isEmpty else { return "" }
        func isWordCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "_" || character == "$"
        }
        var index = min(max(0, column - 1), characters.count - 1)
        if !isWordCharacter(characters[index]), index > 0,
           isWordCharacter(characters[index - 1]) {
            index -= 1
        }
        guard isWordCharacter(characters[index]) else { return "" }
        var lower = index
        var upper = index
        while lower > 0, isWordCharacter(characters[lower - 1]) { lower -= 1 }
        while upper + 1 < characters.count, isWordCharacter(characters[upper + 1]) { upper += 1 }
        return String(characters[lower...upper])
    }

    private func restoreIfNeeded() {
        guard !didRestore else { return }
        didRestore = true
        if !sceneRestorationJSON.isEmpty,
           let restored = EditorSceneRestorationState.decoded(fromJSONString: sceneRestorationJSON) {
            model.apply(restored)
            if let initialFile, !initialFile.path.isEmpty,
               model.document(forPath: initialFile.path) != nil {
                model.select(path: initialFile.path)
            } else {
                // Restore the actual editor caret, not just the
                // status-bar cursor.
                revealRequest = EditorRevealRequest(
                    line: model.cursorLine, column: model.cursorColumn)
            }
        } else if let initialFile, !initialFile.path.isEmpty,
                  model.document(forPath: initialFile.path) != nil {
            model.select(path: initialFile.path)
        }
    }

    private func persist() {
        sceneRestorationJSON = model.restorationState(layoutMode: lastLayoutMode).encodedJSONString
        captureScratchpadSession()
    }

    // MARK: - Vim (issue #16)

    /// The Which-Key popup content, overlaid on the editor while a
    /// leader prefix is pending (after the core delay).
    @ViewBuilder
    private var whichKeyPopup: some View {
        if vimUI.isEnabled, vimUI.showWhichKeyPopup, !vimUI.whichKeyHints.isEmpty {
            VimWhichKeyPopupView(
                hints: vimUI.whichKeyHints,
                backgroundColor: vimPopupBackground,
                borderColor: vimPopupBorder) { hint in
                vimUI.dismissWhichKeyPopup()
                if let key = Self.vimKey(forWhichKeyHint: hint) {
                    vimUI.feed(key)
                }
            }
            .padding(12)
            .transition(.opacity)
        }
    }

    /// Maps a hint's next-key notation to the key to feed. Hints in
    /// Will's config are single characters after the leader; the
    /// named specials cover the rest.
    static func vimKey(forWhichKeyHint hint: VimWhichKeyHint) -> VimKey? {
        switch hint.nextKey {
        case "<Esc>": return .esc
        case "<CR>": return .enter
        case "<Space>": return .char(" ")
        case "<Tab>": return .tab
        case "<BS>": return .backspace
        default:
            guard hint.nextKey.count == 1, let character = hint.nextKey.first else { return nil }
            return .char(character)
        }
    }

    /// Executes engine effects: file/window effects act on the
    /// model, listings/messages fill the output panel.
    private func handleVimEffects(_ effects: [VimEffect], snapshot: VimSnapshot?) {
        for effect in effects {
            switch effect {
            case .message(let message):
                vimUI.showMessage(message)
            case .write(let path):
                if saveDocumentForVimWrite(path: path) {
                    metalEditorRef.view?.markVimSaved()
                } else {
                    metalEditorRef.view?.markVimModified()
                    vimUI.showMessage("Couldn't write the file.")
                }
            case .writeQuit(let onlyIfModified, let force, let path):
                _ = force
                let needsWrite = !onlyIfModified || (model.selectedDocument?.isDirty ?? false)
                if needsWrite, !saveDocumentForVimWrite(path: path) {
                    metalEditorRef.view?.markVimModified()
                    vimUI.showMessage("Couldn't write the file — not quitting.")
                    continue
                }
                metalEditorRef.view?.markVimSaved()
                dismissWindow()
            case .quit:
                // The engine already vetted the quit: plain
                // `:q` on a modified buffer stops at E37 in
                // the core, so a `quit` effect means `:q!`
                // or `ZQ` — discard and close (issue #56).
                // The old shell-side dirty refusal would
                // wrongly veto ZQ's discard semantics.
                dismissWindow()
            case .edit(let path, _):
                openDocumentForVimEdit(path: path)
            case .openFile(let path, let raw):
                openDocumentForVimGotoFile(path: path, raw: raw, snapshot: snapshot)
            case .bufferClose(let buffer, let range, let name, let force):
                closeBuffersForVimBufferDelete(
                    buffer: buffer, range: range, name: name, force: force)
            case .command(let identifier):
                handleVimCommand(identifier, snapshot: snapshot)
            case .yankHighlight:
                // Painted by the editor view itself (issue #51
                // flash); nothing for the window model to do.
                break
            case .fold:
                // Applied by the editor view against the editor-owned
                // core fold authority (issue #741 shell slice S);
                // the window model has no fold state of its own.
                break
            }
        }
    }

    /// `:w [path]` — saves the selected document (to `path` when
    /// one is given and resolves elsewhere). Returns success.
    private func saveDocumentForVimWrite(path: String?) -> Bool {
        guard let document = model.selectedDocument else { return false }
        guard let path, !path.isEmpty else {
            return saveSelectedDocument()
        }
        if document.isRemote {
            return saveRemoteDocumentForVimWrite(path: path, document: document)
        }
        guard let url = resolveVimPath(path) else { return false }
        if url.path == document.path {
            return saveSelectedDocument()
        }
        do {
            // Temp + fsync + rename like every editor save (issue #43).
            try AtomicFileWriter.write(text: document.text, to: url)
            EditorAccessibilityAnnouncer.announce("Written to \(url.lastPathComponent).")
            return true
        } catch {
            return false
        }
    }

    /// `:w <path>` with a remote document selected (issue
    /// #102): the explicit path names a file on the host,
    /// resolved against the remote document's directory
    /// (`RemoteVimOpenFilePlanner.writeTarget`), and the
    /// buffer text round-trips through the daemon via
    /// `EditorWindowModel.saveDocumentAsync(forPath:toRemotePath:)`
    /// — never the device file system, where the host path
    /// would name an unrelated local file. A target naming
    /// the document's own file is an ordinary remote save.
    /// Like the bare remote `:w`, the write itself is async:
    /// this returns true once it is launched, and the Task
    /// announces success or restores the modified marker and
    /// surfaces the failure when the write lands.
    private func saveRemoteDocumentForVimWrite(
        path: String, document: EditorDocument
    ) -> Bool {
        guard !document.isPreviewOnly,
              let target = RemoteVimOpenFilePlanner.writeTarget(
                  path: path,
                  remoteWorkspaceRoot: remoteSession.openWorkspace?.rootPath,
                  currentFilePath: document.path)
        else { return false }
        if target == document.path {
            return saveSelectedDocument()
        }
        let sourcePath = document.path
        Task { @MainActor in
            if await model.saveDocumentAsync(
                forPath: sourcePath, toRemotePath: target) {
                EditorAccessibilityAnnouncer.announce(
                    "Written to \((target as NSString).lastPathComponent).")
            } else {
                workspaceSession.errorMessage =
                    "Couldn't write “\((target as NSString).lastPathComponent)”."
                metalEditorRef.view?.markVimModified()
            }
        }
        return true
    }

    /// `:e [path]` — opens the resolved file (focusing it if open).
    private func openDocumentForVimEdit(path: String?) {
        guard let path, !path.isEmpty else {
            // Bare `:e` reloads the current file; our document is
            // already its in-memory twin, so re-selecting is the
            // faithful no-op — except preview-only/sample docs,
            // which have nothing to reload from.
            vimUI.showMessage("Nothing to reload for this buffer.")
            return
        }
        if model.selectedDocument?.isRemote == true {
            openRemoteDocumentForVimEdit(path: path)
            return
        }
        guard let url = resolveVimPath(path), model.openTextFile(at: url) else {
            vimUI.showMessage("Cannot open “\(path)” — not a readable UTF-8 file here.")
            return
        }
        EditorAccessibilityAnnouncer.announce("Opened \(url.lastPathComponent).")
    }

    /// `gf`/`gF` (core #617, issue #56): opens the file named
    /// under the cursor. Tries the engine-resolved path first,
    /// then the raw name against the workspace root and the
    /// current file's folder (`VimOpenFilePlanner`); a `:line`
    /// suffix after the name in the source line jumps there
    /// (`VimGotoFilePlanner`, the `gF` half).
    private func openDocumentForVimGotoFile(
        path: String, raw: String, snapshot: VimSnapshot?
    ) {
        if model.selectedDocument?.isRemote == true {
            openRemoteDocumentForVimGotoFile(path: path, raw: raw, snapshot: snapshot)
            return
        }
        let candidates = VimOpenFilePlanner.candidates(
            path: path,
            raw: raw,
            workspaceRoot: workspaceSession.openWorkspace?.url.path,
            currentFilePath: model.selectedDocument?.path,
            homeDirectory: NSHomeDirectory())
        for candidate in candidates {
            guard candidate.hasPrefix("/"),
                  model.openTextFile(at: URL(fileURLWithPath: candidate))
            else { continue }
            EditorAccessibilityAnnouncer.announce(
                "Opened \(URL(fileURLWithPath: candidate).lastPathComponent).")
            if let snapshot,
               let jump = VimGotoFilePlanner.lineSuffix(
                   in: snapshot.text, cursorScalarOffset: snapshot.cursor) {
                let column = jump.column ?? 1
                model.cursorLine = jump.line
                model.cursorColumn = column
                revealRequest = EditorRevealRequest(line: jump.line, column: column)
            }
            return
        }
        vimUI.showMessage("Cannot open “\(raw)” — not a readable UTF-8 file here.")
    }

    /// `gf`/`gF` inside a remote workspace (wave 2d): the target
    /// resolves against the remote document's directory (then the
    /// remote workspace root, `RemoteVimOpenFilePlanner`), reads
    /// through the daemon, and opens as a remote document whose
    /// saves go back to the host. No local fallback — opening the
    /// same-looking path on this device would silently detach the
    /// buffer from the host file. Failure surfaces the same
    /// message as the local path.
    private func openRemoteDocumentForVimGotoFile(
        path: String, raw: String, snapshot: VimSnapshot?
    ) {
        let candidates = RemoteVimOpenFilePlanner.gotoFileCandidates(
            path: path,
            raw: raw,
            remoteWorkspaceRoot: remoteSession.openWorkspace?.rootPath,
            currentFilePath: model.selectedDocument?.path)
        Task { @MainActor in
            guard let opened = await remoteSession.openFirstReadableRemoteFile(
                candidates: candidates, into: model) else {
                vimUI.showMessage("Cannot open “\(raw)” — not a readable UTF-8 file here.")
                return
            }
            EditorAccessibilityAnnouncer.announce(
                "Opened \((opened as NSString).lastPathComponent).")
            if let snapshot,
               let jump = VimGotoFilePlanner.lineSuffix(
                   in: snapshot.text, cursorScalarOffset: snapshot.cursor) {
                let column = jump.column ?? 1
                model.cursorLine = jump.line
                model.cursorColumn = column
                revealRequest = EditorRevealRequest(line: jump.line, column: column)
            }
        }
    }

    /// `:e <path>` inside a remote workspace (wave 2d): same
    /// routing as remote `gf` — relative paths resolve against
    /// the remote document's directory, then the remote root.
    private func openRemoteDocumentForVimEdit(path: String) {
        let candidates = RemoteVimOpenFilePlanner.editCandidates(
            path: path,
            remoteWorkspaceRoot: remoteSession.openWorkspace?.rootPath,
            currentFilePath: model.selectedDocument?.path)
        Task { @MainActor in
            guard let opened = await remoteSession.openFirstReadableRemoteFile(
                candidates: candidates, into: model) else {
                vimUI.showMessage("Cannot open “\(path)” — not a readable UTF-8 file here.")
                return
            }
            EditorAccessibilityAnnouncer.announce(
                "Opened \((opened as NSString).lastPathComponent).")
        }
    }

    /// `:bd[elete]` (core #613, issue #56): closes the targeted
    /// tab(s) — buffer number, absolute range, name, or the
    /// current buffer — refusing dirty buffers unless forced.
    /// Target resolution is `VimBufferClosePlanner`'s.
    private func closeBuffersForVimBufferDelete(
        buffer: Int?, range: VimBufferRange?, name: String?, force: Bool
    ) {
        let descriptors = model.documents.map {
            VimBufferClosePlanner.Descriptor(
                path: $0.path, displayName: $0.displayName, isDirty: $0.isDirty)
        }
        switch VimBufferClosePlanner.resolve(
            buffer: buffer, range: range, name: name, force: force,
            selectedIndex: model.selectedDocumentIndex, documents: descriptors) {
        case .close(let paths):
            for path in paths {
                model.closeDocument(forPath: path)
            }
        case .message(let message):
            vimUI.showMessage(message)
        }
    }

    /// Resolves an ex-command path: absolute as-is, relative to the
    /// selected file's folder, else the workspace root.
    private func resolveVimPath(_ path: String) -> URL? {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path)
        }
        if let selected = model.selectedDocument, selected.path.hasPrefix("/") {
            let directory = URL(fileURLWithPath: selected.path).deletingLastPathComponent()
            return directory.appendingPathComponent(path)
        }
        if let root = workspaceSession.openWorkspace?.url {
            return root.appendingPathComponent(path)
        }
        return nil
    }

    /// Registry/listing command ids from the core (`:registers`,
    /// `<Action>` translations, …). Ids the shell cannot serve yet
    /// say so honestly instead of failing silently.
    private func handleVimCommand(_ identifier: String, snapshot: VimSnapshot?) {
        switch identifier {
        case "vim.showRegisters":
            let registers = metalEditorRef.view?.vimController?.registersListing()
                ?? snapshot?.registers ?? []
            let lines = registers.map { register in
                let excerpt = register.text.replacingOccurrences(of: "\n", with: " ")
                let trimmed = excerpt.count > 60
                    ? String(excerpt.prefix(60)) + "…"
                    : excerpt
                return "\(register.name)  \(register.kind)  \(trimmed)"
            }
            vimUI.showOutput(
                title: "Registers",
                lines: lines.isEmpty ? ["No registers have content yet."] : lines)
        case "vim.showMarks":
            // Marks ride the status JSON (core #841, pinned since
            // #99); nil only if the linked core predates the field,
            // keeping the honest not-tracked message there.
            let marksSnapshot = snapshot
                ?? metalEditorRef.view?.vimController?.lastSnapshot
            if let marks = marksSnapshot?.marks {
                let lines = VimListingLines.markLines(
                    marks: marks, in: marksSnapshot?.text ?? "")
                vimUI.showOutput(
                    title: "Marks",
                    lines: lines.isEmpty ? ["No marks are set yet."] : lines)
            } else {
                vimUI.showOutput(
                    title: "Marks",
                    lines: ["Marks are not tracked by the engine yet."])
            }
        case "vim.showJumps":
            let jumpsSnapshot = snapshot
                ?? metalEditorRef.view?.vimController?.lastSnapshot
            let lines = VimListingLines.jumpLines(
                offsets: jumpsSnapshot?.jumps ?? [],
                jumpIndex: jumpsSnapshot?.jumpIndex,
                in: jumpsSnapshot?.text ?? "")
            vimUI.showOutput(
                title: "Jumps",
                lines: lines.isEmpty ? ["The jump list is empty."] : lines)
        case "vim.listMappings", "vim.listLeaderMappings":
            let hints = snapshot?.whichKeyHints ?? []
            let lines = hints.map { "\($0.nextKey)  \($0.description)" }
            vimUI.showOutput(
                title: "Mappings",
                lines: lines.isEmpty ? ["No mappings are pending."] : lines)
        case "vim.commandHistory":
            vimUI.showOutput(
                title: "Command History",
                lines: historyLines(metalEditorRef.view?.vimController?.exHistory.entries ?? []))
        case "vim.searchHistory":
            vimUI.showOutput(
                title: "Search History",
                lines: historyLines(metalEditorRef.view?.vimController?.searchHistory.entries ?? []))
        case "vim.clearSearchHighlight":
            break
        // `buffer.close` never reaches here: the bridge decodes
        // it (with its :bd payload, core #613) to `.bufferClose`.
        case "buffer.alternate":
            if let previous = model.previousFileID, model.document(forPath: previous) != nil {
                model.select(path: previous)
            } else {
                vimUI.showMessage("No alternate buffer.")
            }
        case "editor.saveAll":
            // Issue #43: save every dirty backing file, not just
            // the selected buffer the old handler settled for.
            Task {
                let saved = await saveAllDirtyDocuments()
                vimUI.showMessage(saved ? "All files saved." : "Some files couldn't be saved.")
            }
        case "explorer.toggle":
            let shown = sidebarOverride ?? model.sidebarVisible
            sidebarOverride = !shown
            model.sidebarVisible = !shown
        default:
            vimUI.showMessage("Command \(identifier) is not available in the iPad shell yet.")
        }
    }

    private func historyLines(_ entries: [String]) -> [String] {
        guard !entries.isEmpty else { return ["History is empty this session."] }
        return Array(entries.reversed().enumerated()).map { index, entry in
            "  \(index + 1)  \(entry)"
        }
    }

    /// Handles the Files pick for a user vimrc: bookmarks it
    /// (security-scoped) and loads it into the engine now.
    private func handleVimrcPick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try vimrcStore.saveBookmark(for: url)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let text = try String(contentsOf: url, encoding: .utf8)
                vimUI.requestVimrcLoad(text: text)
            } catch {
                workspaceSession.errorMessage = "Couldn't load that vimrc file."
            }
        case .failure:
            break
        }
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
