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
    @StateObject private var workspaceSession = WorkspaceSession()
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
                lastLayoutMode = mode
                scheduleDeferredStartupIfNeeded()
            }
            .onChange(of: mode) { _, newMode in
                lastLayoutMode = newMode
                persist()
            }
            .onChange(of: model.selectedFileID) { _, _ in persist() }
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
                    onEdit: { _, _, line, column in
                        model.cursorLine = line + 1
                        model.cursorColumn = column + 1
                    }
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
