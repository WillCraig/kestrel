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

    @StateObject private var remoteStore = RemoteHostStore()
    @StateObject private var workspaceSession = WorkspaceSession()
    @State private var showFolderPicker = false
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
        if let document = model.selectedDocument {
            TextEditor(text: Binding(
                get: { document.text },
                set: { model.updateText($0, forPath: document.path) }
            ))
            .font(.system(.body, design: .monospaced))
            .scrollContentBackground(.hidden)
            .foregroundStyle(Color(red: 0xf8 / 255, green: 0xf8 / 255, blue: 0xf2 / 255))
            .accessibilityLabel("\(document.displayName) editor")
        } else {
            ContentUnavailableView(
                "No File Open",
                systemImage: "doc",
                description: Text("Pick a file in the file browser, or drop one anywhere in this window.")
            )
        }
    }

    private func inspector(mode: AdaptiveLayoutMode) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Inspector").font(.headline)
            if let document = model.selectedDocument {
                LabeledContent("File", value: document.path)
                LabeledContent("Lines", value: "\(document.text.components(separatedBy: "\n").count)")
                LabeledContent("Characters", value: "\(document.text.count)")
                LabeledContent("State", value: document.isDirty ? "Edited" : "Unchanged")
            }
            LabeledContent("Layout", value: mode.rawValue)
            LabeledContent("Core", value: core.version)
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
        guard let selected = model.selectedDocument else { return }
        if !model.saveDocument(forPath: selected.path) {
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
