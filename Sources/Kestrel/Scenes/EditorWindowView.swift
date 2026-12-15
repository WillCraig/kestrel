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

    @StateObject private var remoteStore = RemoteHostStore()
    @StateObject private var remoteSession = RemoteWorkspaceSession()
    @StateObject private var workspaceSession = WorkspaceSession()
    @State private var showFolderPicker = false
    @State private var showRemotePicker = false
    @State private var showRemoteSearch = false
    @State private var showCompletions = false
    @State private var completionItems: [RemoteCompletionItem] = []
    @State private var lspChangeTask: Task<Void, Never>?
    @State private var didRestoreWorkspace = false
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
            .background(Color(red: 0x28 / 255, green: 0x2a / 255, blue: 0x36 / 255))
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
                restoreIfNeeded()
                restoreWorkspaceIfNeeded()
                lastLayoutMode = mode
                // Memory watchdog (issue #13): start the shared poller
                // so large-file tiers can degrade before jetsam.
                model.memoryWatchdog.startPolling()
                wireRemoteSession()
            }
            .onChange(of: mode) { _, newMode in
                lastLayoutMode = newMode
                persist()
            }
            .onChange(of: model.selectedFileID) { _, _ in persist() }
            .onChange(of: model.documents) { _, _ in
                persist()
                scheduleRemoteLspSync()
            }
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
        .sheet(isPresented: $showRemotePicker) {
            RemoteWorkspacePickerView(
                session: remoteSession,
                hostStore: remoteStore
            ) {
                showRemotePicker = false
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
                Button {
                    showRemotePicker = true
                } label: {
                    Label("Open Remote Folder…", systemImage: "folder.badge.plus")
                }
                .accessibilityLabel("Open a folder on a remote host")
                .accessibilityIdentifier("sidebar.openRemoteFolder")
                if remoteSession.isConnected {
                    Button {
                        showRemoteSearch = true
                    } label: {
                        Label("Search on Host…", systemImage: "magnifyingglass")
                    }
                    .accessibilityLabel("Search files on the remote host")
                    .accessibilityIdentifier("sidebar.remoteSearch")
                }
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
                .foregroundStyle(Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255))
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
        .foregroundStyle(Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255))
        .accessibilityLabel("\(document.displayName) preview, read-only. "
            + "Large files open as a bounded preview so they cannot run out of memory.")
        .accessibilityIdentifier("largeFilePreview")
    }

    private func inspector(mode: AdaptiveLayoutMode) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Inspector").font(.headline)
            if let document = model.selectedDocument {
                LabeledContent("File", value: document.path)
                LabeledContent(document.isPreviewOnly ? "Lines (preview)" : "Lines",
                               value: "\(document.text.components(separatedBy: "\n").count)")
                LabeledContent("Characters", value: "\(document.text.count)")
                LabeledContent("State", value: document.isDirty ? "Edited" : "Unchanged")
                if document.fileBytes > 0 {
                    LabeledContent("File size",
                                   value: LargeFileAssessment.formattedBytes(document.fileBytes))
                    if document.degradation != .none {
                        LabeledContent("Editor mode", value: document.degradation.displayName)
                    }
                }
            }
            LabeledContent("Layout", value: mode.rawValue)
            LabeledContent("Core", value: core.version)
            if let document = model.selectedDocument,
               document.isRemote,
               let lsp = remoteSession.lspSession {
                Divider()
                RemoteDiagnosticsSection(
                    lsp: lsp,
                    documentPath: document.path,
                    onRequestCompletions: requestCompletions)
            }
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("Inspector")
    }

    private func statusBar(mode: AdaptiveLayoutMode) -> some View {
        HStack(spacing: 14) {
            if let document = model.selectedDocument {
                Text(document.path)
                    .lineLimit(1)
                if case .remote(_, let hostName) = document.origin {
                    Label(hostName, systemImage: "server.rack")
                        .foregroundStyle(.secondary)
                }
                if document.isDirty {
                    Text("Edited").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("Ln \(model.cursorLine), Col \(model.cursorColumn)")
            Text(mode.rawValue)
                .foregroundStyle(.secondary)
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

    private func restoreWorkspaceIfNeeded() {
        guard !didRestoreWorkspace else { return }
        didRestoreWorkspace = true
        workspaceSession.restoreMostRecent()
    }

    private func openWorkspaceFile(_ url: URL) {
        workspaceSession.select(fileURL: url)
        if !model.openTextFile(at: url) {
            workspaceSession.errorMessage = "“\(url.lastPathComponent)” isn't readable UTF-8 text, so Kestrel can't edit it here."
        }
    }

    private func saveSelectedDocument() {
        Task { await saveSelectedDocumentAsync() }
    }

    /// Saves the selected document wherever it lives: remote documents
    /// write to the host through the daemon (issue #24), local ones to
    /// disk. A successful remote save resyncs the language server so
    /// diagnostics reflect what is now on the host.
    private func saveSelectedDocumentAsync() async {
        guard let selected = model.selectedDocument else { return }
        if await model.saveDocumentAsync(forPath: selected.path) {
            if selected.isRemote, let lsp = remoteSession.lspSession, lsp.isReady {
                try? await lsp.didChange(path: selected.path, text: selected.text)
            }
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

    private func openRemoteFile(_ path: String) {
        Task { await openRemoteFileAsync(path) }
    }

    /// Reads a remote file into the editor (bounded preview for
    /// preview-tier sizes, mirroring local large files) and syncs it
    /// with the workspace language server.
    private func openRemoteFileAsync(_ path: String) async {
        guard let workspace = remoteSession.openWorkspace else { return }
        let alreadyOpen = model.document(forPath: path) != nil
        do {
            let stat = try await remoteSession.stat(at: path)
            let fileBytes = stat.size ?? 0
            model.memoryWatchdog.pollOnce()
            let assessment = LargeFileAssessor.assess(
                fileBytes: fileBytes,
                availableBytes: model.memoryWatchdog.availableBytes,
                thresholds: model.memoryWatchdog.thresholds,
                limits: model.largeFileLimits)
            let text: String
            let holdsFullText: Bool
            if assessment.degradation == .previewOnly {
                text = try await remoteSession.readText(
                    at: path, maxBytes: assessment.previewByteLimit).text
                holdsFullText = false
            } else {
                text = try await remoteSession.readText(at: path)
                holdsFullText = true
            }
            model.openRemoteTextFile(
                atRemotePath: path,
                text: text,
                hostID: workspace.host.id,
                hostName: workspace.host.displayName,
                fileBytes: fileBytes,
                degradation: holdsFullText ? assessment.degradation : .previewOnly,
                largeFileAssessment: assessment,
                holdsFullText: holdsFullText)
            if !alreadyOpen, let lsp = await remoteSession.ensureLsp(forFileAt: path) {
                try? await lsp.didOpen(path: path, text: text)
            }
        } catch {
            workspaceSession.errorMessage = "Couldn't open “\(RemoteWorkspaceSession.baseName(path))” on \(workspace.host.displayName). \(error.localizedDescription)"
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
        model.updateText(newText, forPath: document.path)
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
