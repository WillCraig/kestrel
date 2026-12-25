import Combine
import Foundation
import KestrelBuffer
import KestrelEditor
import os

/// Where a document's bytes live. Local documents are plain files on
/// this device; remote documents are text files on a configured build
/// host, read and written through the `kestrel-remote` daemon
/// (issue #24). The `path` is the host path for remote documents and
/// the device path otherwise.
public enum DocumentOrigin: Equatable {
    case local
    case remote(hostID: UUID, hostName: String)

    public var isRemote: Bool {
        if case .remote = self { return true }
        return false
    }
}

/// One editable document projection in a single editor window. The live
/// document state is owned by the window model's `NativeEditorDocument`
/// registry; this value struct is a snapshot for SwiftUI chrome/tests/
/// QuickOpen, never the authority. Each window scene owns its own model
/// instance, so two Stage Manager windows never share text.
public struct EditorDocument: Identifiable, Equatable {
    public var path: String
    public var text: String
    /// Content at load/last successful save — the baseline dirty
    /// state compares against (issue #50). Nil means the buffer has
    /// no saved baseline (imported, restored, or recovered edits),
    /// so it reads dirty until a save establishes one. Editing
    /// back to the exact saved content reads clean again, mirroring
    /// kestrel-core's `kestrel_editor_is_dirty` contract (#450).
    public var savedText: String?

    /// Whether the live text diverges from the saved baseline. Large-file
    /// dirty state is version-only in the engine, so a model projection can
    /// be dirty even when `savedText == text`; any divergent text always
    /// reads dirty too so mutating a projected copy cannot freeze clean.
    public var isDirty: Bool {
        if savedText != text { return true }
        return projectedIsDirty ?? false
    }
    /// Backing store for this document (issue #24). Local by default;
    /// remote documents save through the host, never the local disk.
    public var origin: DocumentOrigin = .local
    /// Size of the backing file in bytes, or 0 for documents with no
    /// backing file (starter samples). Set when a real file is loaded.
    public var fileBytes: UInt64 = 0
    /// Degradation tier from the last large-file assessment (issue #13).
    public var degradation: LargeFileDegradation = .none
    /// Assessment made when the file was loaded (or last re-evaluated
    /// under memory pressure); drives the large-file banner.
    public var largeFileAssessment: LargeFileAssessment?
    /// Whether `text` holds the file's complete contents. False only
    /// for preview-only documents, whose `text` is a bounded head
    /// preview: those are read-only, unsavable, and excluded from
    /// restoration, so a preview can never overwrite a large file.
    public var holdsFullText: Bool = true
    /// On-disk identity (mtime + size) captured when this document
    /// was loaded or last saved (issue #43). A mismatch at save time
    /// means the file changed outside Kestrel, so the save pauses
    /// for an explicit overwrite/reload choice instead of silently
    /// clobbering the external edit. Nil for documents with no
    /// known on-disk base (samples, restored buffers, remote).
    public var diskFingerprint: DiskFingerprint?

    /// Native-authority dirty snapshot for projections produced by
    /// `EditorWindowModel`. Nil means this is a standalone value and
    /// `isDirty` derives from `savedText != text`. Model projections set
    /// this explicitly because large-file dirty state is version/history
    /// based in the engine and cannot be reconstructed from text equality.
    var projectedIsDirty: Bool? = nil

    public var id: String { path }

    public init(
        path: String,
        text: String,
        isDirty: Bool = false,
        savedText: String? = nil,
        origin: DocumentOrigin = .local,
        fileBytes: UInt64 = 0,
        degradation: LargeFileDegradation = .none,
        largeFileAssessment: LargeFileAssessment? = nil,
        holdsFullText: Bool = true,
        diskFingerprint: DiskFingerprint? = nil
    ) {
        self.path = path
        self.text = text
        // An explicit baseline wins; otherwise the legacy `isDirty`
        // flag maps onto it (dirty = no baseline, clean = the
        // initial text is the baseline).
        self.savedText = savedText ?? (isDirty ? nil : text)
        self.origin = origin
        self.fileBytes = fileBytes
        self.degradation = degradation
        self.largeFileAssessment = largeFileAssessment
        self.holdsFullText = holdsFullText
        self.diskFingerprint = diskFingerprint
    }

    public var reference: FileReference { FileReference(path: path) }
    public var displayName: String { reference.displayName }

    /// Whether this document renders as a read-only preview instead of
    /// an editable text editor: preview tier without the full text.
    /// A document demoted to the preview tier by memory pressure while
    /// holding unsaved edits keeps its full text and stays editable.
    public var isPreviewOnly: Bool {
        degradation == .previewOnly && !holdsFullText
    }

    /// Whether this document lives on a remote host (issue #24).
    public var isRemote: Bool { origin.isRemote }

    /// Compare public projection fields plus computed dirty state; the
    /// internal native-dirty storage is an implementation detail and must
    /// not make otherwise-equivalent clean values unequal.
    public static func == (lhs: EditorDocument, rhs: EditorDocument) -> Bool {
        lhs.path == rhs.path
            && lhs.text == rhs.text
            && lhs.savedText == rhs.savedText
            && lhs.isDirty == rhs.isDirty
            && lhs.origin == rhs.origin
            && lhs.fileBytes == rhs.fileBytes
            && lhs.degradation == rhs.degradation
            && lhs.largeFileAssessment == rhs.largeFileAssessment
            && lhs.holdsFullText == rhs.holdsFullText
            && lhs.diskFingerprint == rhs.diskFingerprint
    }
}

/// Everything needed to restore one editor scene after it is relaunched by
/// the system (scene-state restoration). Serialized with JSON so it can ride
/// in `@SceneStorage`, `NSUserActivity.userInfo`, or `UserDefaults`.
public struct EditorSceneRestorationState: Codable, Equatable {
    public var selectedFilePath: String?
    public var openFilePaths: [String]
    /// Text of documents the user edited (dirty documents only, so restoring
    /// an untouched window stays tiny).
    public var documentTexts: [String: String]
    public var cursorLine: Int
    public var cursorColumn: Int
    public var sidebarVisible: Bool
    public var layoutModeRawValue: String?

    public init(
        selectedFilePath: String? = nil,
        openFilePaths: [String] = [],
        documentTexts: [String: String] = [:],
        cursorLine: Int = 1,
        cursorColumn: Int = 1,
        sidebarVisible: Bool = true,
        layoutModeRawValue: String? = nil
    ) {
        self.selectedFilePath = selectedFilePath
        self.openFilePaths = openFilePaths
        self.documentTexts = documentTexts
        self.cursorLine = max(1, cursorLine)
        self.cursorColumn = max(1, cursorColumn)
        self.sidebarVisible = sidebarVisible
        self.layoutModeRawValue = layoutModeRawValue
    }

    public static let empty = EditorSceneRestorationState()

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public var encodedJSONString: String {
        guard let data = try? encoded() else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    public static func decoded(from data: Data) -> EditorSceneRestorationState? {
        try? JSONDecoder().decode(EditorSceneRestorationState.self, from: data)
    }

    public static func decoded(fromJSONString json: String) -> EditorSceneRestorationState? {
        guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        return decoded(from: data)
    }
}

/// Per-window editor state: the NativeEditorDocument registry (the single
/// text/selection/undo/baseline authority for each open document), the
/// selected path, shell metadata and restoration. `documents` is a
/// reconciled @Published value projection for the existing SwiftUI chrome,
/// tests and QuickOpen; internal lifecycle logic reads the native documents.
@MainActor
public final class EditorWindowModel: ObservableObject {
    /// Reconciled value projection of `nativeDocuments`, kept for the
    /// existing SwiftUI/Metal editor chrome and tests. Never authoritative.
    @Published public private(set) var documents: [EditorDocument] = []
    @Published public var selectedFileID: String? = nil
    @Published public var sidebarVisible: Bool = true
    @Published public var cursorLine: Int = 1
    @Published public var cursorColumn: Int = 1

    /// Persisted soft-wrap preference (issue #182). Normal editable
    /// documents wrap by default; large-file/preview degradation keeps the
    /// feature paused (`LargeFilePolicy`). Toggling updates every open
    /// document's engine config so attached live views follow immediately.
    public var softWrapEnabled: Bool = true {
        didSet {
            guard oldValue != softWrapEnabled else { return }
            mutateNative {
                for document in nativeDocuments {
                    _ = document.setWrapEnabled(
                        softWrapEnabled && document.degradation == .none)
                }
            }
            refreshProjection()
        }
    }

    /// Memory watchdog feeding large-file assessments (issue #13).
    /// Shared by default; injectable so tests control available memory.
    public let memoryWatchdog: MemoryWatchdog
    /// Shell-side full-text/preview limits for this window's loads.
    public let largeFileLimits: LargeFileLimits
    /// App-wide recent-files list (issue #32), fed on every
    /// successful open. Injectable so tests stay isolated.
    public let recentFiles: RecentFilesStore

    /// Writes a remote document's text back to its host (issue #24).
    /// Installed by the window view from `RemoteWorkspaceSession`;
    /// receives `(remotePath, text)` and reports success. Nil while no
    /// remote workspace is connected, which makes remote saves fail
    /// cleanly instead of touching the local disk.
    public var remoteTextSaver: ((String, String) async -> Bool)?

    /// Crash-recovery swap store (issue #50): debounced writes of
    /// dirty buffers so a kill/crash loses nothing. Nil in tests
    /// and previews (no files touched); the window view installs
    /// `EditorRecoveryStore.defaultStore()`.
    public let recoveryStore: EditorRecoveryStore?
    /// Quiet period before an edit lands in the swap store.
    public let recoveryDebounce: TimeInterval
    private var recoveryTasks: [String: Task<Void, Never>] = [:]
    private var recoveryTaskIDs: [String: UUID] = [:]

    /// Root of the Scratchpad folder when this window has resolved
    /// it (issue #73), installed by the window view. Documents at or
    /// under this path autosave; nil disables autosave entirely, so
    /// other workspaces keep explicit save.
    public var scratchpadRoot: URL?
    /// Quiet period before a Scratchpad edit lands on disk.
    public let autosaveDebounce: TimeInterval
    private var autosaveTasks: [String: Task<Void, Never>] = [:]
    /// Called when an autosave is refused because the file changed
    /// on disk or has an unresolved iCloud conflict version
    /// (issue #73): the window surfaces the conflict prompt instead of
    /// silently overwriting either version.
    public var onAutosaveConflict: ((String) -> Void)?
    /// Detects an unresolved iCloud conflict version for a Scratchpad
    /// file. Saving refuses (fails closed) while one exists unless the
    /// caller passes `forceOverwrite` after the user's explicit Keep
    /// Mine choice. Injectable so tests can exercise the refusal
    /// without a real ubiquity container.
    public var hasUnresolvedICloudConflict: (URL) -> Bool = { url in
        ScratchpadConflictResolver.hasUnresolvedConflict(at: url)
    }

    /// Ordered registry of the single live authority for each open
    /// document. Keyed additionally by stable `NativeEditorDocument.id`.
    private var nativeDocuments: [NativeEditorDocument] = []
    private var nativeDocumentsByID: [String: NativeEditorDocument] = [:]
    private var nativeChangeSuppressionDepth = 0
    /// Last projected path per native stable id (rename bookkeeping for
    /// preserving the value projection's informational `savedText`).
    private var lastProjectedPathByID: [String: String] = [:]
    private struct ProjectedBufferKey: Equatable {
        var path: String
        var epoch: UInt64
        var version: UInt64
    }
    /// Buffer identity per native id last materialized into the projection,
    /// so unchanged documents reuse their projected text instead of copying
    /// another full String on every edit to a different document/tab.
    private var lastProjectedBufferKeyByID: [String: ProjectedBufferKey] = [:]

    private var cancellables = Set<AnyCancellable>()
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "LargeFile")

    public nonisolated static let userActivityType = "com.willcraig.kestrel.editorScene"
    public nonisolated static let userActivityRestorationKey = "restorationState"

    public init(
        restoration: EditorSceneRestorationState? = nil,
        initialFile: FileReference? = nil,
        memoryWatchdog: MemoryWatchdog = .shared,
        largeFileLimits: LargeFileLimits = .default,
        recentFiles: RecentFilesStore = .shared,
        recoveryStore: EditorRecoveryStore? = nil,
        recoveryDebounce: TimeInterval = 1.5,
        autosaveDebounce: TimeInterval = ScratchpadAutosave.debounceInterval
    ) {
        self.memoryWatchdog = memoryWatchdog
        self.largeFileLimits = largeFileLimits
        self.recentFiles = recentFiles
        self.recoveryStore = recoveryStore
        self.recoveryDebounce = recoveryDebounce
        self.autosaveDebounce = autosaveDebounce
        let texts = restoration?.documentTexts ?? [:]
        let sampleDocuments = SampleProject.documents(documentTexts: texts)
        mutateNative {
            for document in sampleDocuments {
                registerNativeDocument(makeNativeDocument(from: document))
            }
            refreshProjection()
        }
        sidebarVisible = restoration?.sidebarVisible ?? true
        cursorLine = restoration?.cursorLine ?? 1
        cursorColumn = restoration?.cursorColumn ?? 1

        if let restoration, !restoration.openFilePaths.isEmpty {
            apply(restoration)
        }
        if let initialFile, !initialFile.path.isEmpty {
            _ = open(initialFile)
        }
        if selectedFileID == nil {
            selectedFileID = nativeDocuments.first?.path
        }
        if restoration?.selectedFilePath != nil,
           nativeDocuments.contains(where: { $0.path == restoration?.selectedFilePath }) {
            selectedFileID = restoration?.selectedFilePath
        }
        // Re-assess every backed document whenever memory headroom
        // changes, so a file that was fine at open degrades (and its
        // banner appears) before jetsam instead of after (issue #13).
        memoryWatchdog.$level
            .sink { [weak self] level in
                // Tests and the app publish level on the main thread and
                // expect synchronous memory-pressure application. If a
                // future caller publishes off-main, hop explicitly rather
                // than trapping in `assumeIsolated`.
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.applyMemoryPressure(
                            level: level, availableBytes: self.memoryWatchdog.availableBytes)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.applyMemoryPressure(
                            level: level, availableBytes: self.memoryWatchdog.availableBytes)
                    }
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Native document registry

    /// The live authority for the document at `path`, if open.
    ///
    /// U1c wiring gate: NativeEditorDocument is main-actor confined and its
    /// Change-emitting mutations refresh the model projection, but direct
    /// shell-metadata assignments or direct `editor` mutations do not emit
    /// Change and will not reconcile `@Published documents`. Until U1c wires
    /// the document-backed view/controllers, hosts should mutate through the
    /// model APIs (or explicitly reconcile) and treat direct access as
    /// read/test/transitional-adapter access.
    public func nativeDocument(forPath path: String) -> NativeEditorDocument? {
        nativeDocuments.first { $0.path == path }
    }

    /// The live authority with stable `id`, if open. See the U1c gate on
    /// `nativeDocument(forPath:)` regarding direct metadata/editor mutations
    /// and projection reconciliation.
    public func nativeDocument(withID id: String) -> NativeEditorDocument? {
        nativeDocumentsByID[id]
    }

    private func uniqueNativeID(forPath path: String) -> String? {
        guard !path.isEmpty, nativeDocumentsByID[path] != nil else { return nil }
        var candidate = "\(path)#\(UUID().uuidString.lowercased())"
        while nativeDocumentsByID[candidate] != nil {
            candidate = "\(path)#\(UUID().uuidString.lowercased())"
        }
        return candidate
    }

    private func makeNativeDocument(
        from document: EditorDocument,
        baseline: NativeEditorDocument.SavedBaseline? = nil
    ) -> NativeEditorDocument {
        let policy: NativeEditorDocument.SavedBaseline
        if let baseline {
            policy = baseline
        } else if let savedText = document.savedText {
            policy = .savedText(savedText)
        } else {
            policy = .absent
        }
        return NativeEditorDocument(
            path: document.path,
            text: document.text,
            baseline: policy,
            config: makeEditorConfig(for: document.degradation),
            origin: document.origin,
            fileBytes: document.fileBytes,
            degradation: document.degradation,
            largeFileAssessment: document.largeFileAssessment,
            holdsFullText: document.holdsFullText,
            diskFingerprint: document.diskFingerprint,
            id: uniqueNativeID(forPath: document.path))
    }

    private func makeEditorConfig(for degradation: LargeFileDegradation) -> EditorConfig {
        var config = EditorConfig.default
        config.wrapEnabled = softWrapEnabled && degradation == .none
        return config
    }

    private func registerNativeDocument(_ document: NativeEditorDocument) {
        nativeDocuments.append(document)
        nativeDocumentsByID[document.id] = document
        document.onChange = { [weak self, weak document] _ in
            guard let self, let document else { return }
            self.nativeDocumentDidChange(document)
        }
    }

    @discardableResult
    private func removeNativeDocument(at index: Int) -> NativeEditorDocument {
        let document = nativeDocuments.remove(at: index)
        nativeDocumentsByID.removeValue(forKey: document.id)
        document.onChange = nil
        return document
    }

    private func nativeDocumentDidChange(_ document: NativeEditorDocument) {
        guard nativeChangeSuppressionDepth == 0,
              nativeDocuments.contains(where: { $0 === document }) else { return }
        let previousKey = lastProjectedBufferKeyByID[document.id]
        refreshProjection()
        let newKey = lastProjectedBufferKeyByID[document.id]
        // Production editor edits now flow through the document's
        // single Editor authority (no updateText full-text bridge);
        // schedule recovery/autosave only when the buffer actually
        // changed, not on selection/fold/save transitions.
        if previousKey?.epoch != newKey?.epoch
            || previousKey?.version != newKey?.version {
            scheduleRecoveryWrite(forPath: document.path)
            scheduleAutosave(forPath: document.path)
        }
    }

    /// Runs a model-initiated native mutation with change callbacks
    /// suppressed so the model can reconcile the value projection once
    /// with explicit display metadata (such as restored disk baselines).
    private func mutateNative<T>(_ body: () throws -> T) rethrows -> T {
        nativeChangeSuppressionDepth += 1
        defer { nativeChangeSuppressionDepth -= 1 }
        return try body()
    }

    /// Reconciles the public value projection from the native authority.
    /// `savedTextOverrides` carries informational baseline text known to a
    /// lifecycle operation (for example recovered readable disk text) for
    /// dirty documents whose engine baseline stores a fingerprint only.
    /// Direct `adoptSavedBaseline(text:)` on a native document changes the
    /// engine baseline while dirty without carrying baseline text in
    /// `Change`, so the informational `savedText` field is best-effort
    /// until U1c routes baseline updates through model-owned APIs.
    private func refreshProjection(savedTextOverrides: [String: String] = [:]) {
        let previousByPath = Dictionary(
            documents.map { ($0.path, $0) },
            uniquingKeysWith: { first, _ in first })
        var projected: [EditorDocument] = []
        projected.reserveCapacity(nativeDocuments.count)
        var pathByID: [String: String] = [:]
        var bufferKeyByID: [String: ProjectedBufferKey] = [:]
        for document in nativeDocuments {
            let previousPath = lastProjectedPathByID[document.id] ?? document.path
            let previous = previousByPath[previousPath] ?? previousByPath[document.path]
            let bufferKey = ProjectedBufferKey(
                path: document.path,
                epoch: document.editor.bufferEpoch,
                version: document.editor.buffer.version)
            let text: String
            if let previous, lastProjectedBufferKeyByID[document.id] == bufferKey {
                // Text is unchanged (selection/fold/metadata/save/baseline
                // transitions do not create a new Rope copy).
                text = previous.text
            } else {
                text = document.text
            }
            let savedText: String?
            if !document.hasSavedBaseline {
                savedText = nil
            } else if !document.isDirty {
                savedText = text
            } else if let override = savedTextOverrides[document.id] {
                savedText = override
            } else {
                savedText = previous?.savedText
            }
            var value = EditorDocument(
                path: document.path,
                text: text,
                savedText: savedText,
                origin: document.origin,
                fileBytes: document.fileBytes,
                degradation: document.degradation,
                largeFileAssessment: document.largeFileAssessment,
                holdsFullText: document.holdsFullText,
                diskFingerprint: document.diskFingerprint)
            // Preserve absence exactly; the convenience initializer maps a
            // nil savedText to the clean initial-text baseline.
            value.savedText = savedText
            // Authoritative dirty state can differ from savedText != text for
            // large files (engine version-only rule) and absent baselines.
            value.projectedIsDirty = document.isDirty
            projected.append(value)
            pathByID[document.id] = document.path
            bufferKeyByID[document.id] = bufferKey
        }
        lastProjectedPathByID = pathByID
        lastProjectedBufferKeyByID = bufferKeyByID
        documents = projected
    }

    private func projection(of document: NativeEditorDocument) -> EditorDocument {
        let text = document.text
        let savedText: String?
        if !document.hasSavedBaseline {
            savedText = nil
        } else if !document.isDirty {
            savedText = text
        } else {
            let previousPath = lastProjectedPathByID[document.id] ?? document.path
            savedText = (documents.first { $0.path == previousPath }
                ?? documents.first { $0.path == document.path })?.savedText
        }
        var value = EditorDocument(
            path: document.path,
            text: text,
            savedText: savedText,
            origin: document.origin,
            fileBytes: document.fileBytes,
            degradation: document.degradation,
            largeFileAssessment: document.largeFileAssessment,
            holdsFullText: document.holdsFullText,
            diskFingerprint: document.diskFingerprint)
        value.savedText = savedText
        value.projectedIsDirty = document.isDirty
        return value
    }

    public var selectedDocument: EditorDocument? {
        guard let selectedFileID else { return nil }
        return documents.first { $0.id == selectedFileID }
    }

    public func document(forPath path: String) -> EditorDocument? {
        documents.first { $0.path == path }
    }

    /// Label for a tab (and the Open Documents sidebar row): the file
    /// name normally, qualified with the shortest distinguishing
    /// directory suffix when another open document has the same file
    /// name — e.g. the starter sample `solution.py` and a workspace
    /// `solution.py` must not look like duplicate tabs.
    public func tabDisplayName(forPath path: String) -> String {
        let base = FileReference(path: path).displayName
        let sameName = nativeDocuments
            .map(\.path)
            .filter { FileReference(path: $0).displayName == base }
        guard sameName.count > 1 else { return base }
        let components = path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard components.count > 1 else { return path }
        for depth in 2...components.count {
            let suffix = Array(components.suffix(depth))
            let matching = sameName.filter { candidate in
                let candidateComponents = candidate
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                return Array(candidateComponents.suffix(depth)) == suffix
            }
            if matching.count == 1 {
                return suffix.joined(separator: "/")
            }
        }
        return path
    }

    /// Opens (or focuses) a file in this window and selects it. When
    /// `reference.path` is a readable file on disk (e.g. a file handed
    /// to a new window scene), its contents load through the same
    /// bounded large-file path as `importFile(at:)`; unknown paths keep
    /// the previous empty-document behaviour.
    @discardableResult
    public func open(_ reference: FileReference) -> EditorDocument {
        if let existing = nativeDocument(forPath: reference.path) {
            selectedFileID = existing.path
            recentFiles.recordOpen(path: existing.path)
            return projection(of: existing)
        }
        let url = URL(fileURLWithPath: reference.path)
        if reference.path.hasPrefix("/"), LargeFileLoader.fileSize(at: url) != nil {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let loaded = loadNativeDocument(at: url) {
                registerNativeDocument(loaded)
                refreshProjection()
                selectedFileID = loaded.path
                recentFiles.recordOpen(path: loaded.path)
                return projection(of: loaded)
            }
        }
        let document = makeNativeDocument(
            from: EditorDocument(path: reference.path, text: ""))
        registerNativeDocument(document)
        refreshProjection()
        selectedFileID = document.path
        return projection(of: document)
    }

    /// The previously selected document (for Vim's buffer-alternate,
    /// issue #16). Additive: updated by `select(path:)`.
    @Published public private(set) var previousFileID: String?

    public func select(path: String) {
        guard nativeDocument(forPath: path) != nil else { return }
        if let current = selectedFileID, current != path {
            previousFileID = current
            // Tab switch flushes a pending Scratchpad autosave
            // (issue #73): the edit lands now, not at the deadline.
            _ = flushAutosave(forPath: current)
        }
        selectedFileID = path
    }

    // MARK: - Tab switching & closing (issues #16/#32)

    /// Index of the selected document, or nil when nothing is
    /// selected (no documents open).
    public var selectedDocumentIndex: Int? {
        guard let selectedFileID else { return nil }
        return nativeDocuments.firstIndex(where: { $0.path == selectedFileID })
    }

    /// Selects the next tab, wrapping past the end (⌘]). Routes
    /// through `select(path:)` so Vim's buffer-alternate
    /// (`previousFileID`, issue #16) tracks tab switches too.
    public func selectNextDocument() {
        guard !nativeDocuments.isEmpty else { return }
        guard let current = selectedDocumentIndex else {
            if let first = nativeDocuments.first { select(path: first.path) }
            return
        }
        select(path: nativeDocuments[(current + 1) % nativeDocuments.count].path)
    }

    /// Selects the previous tab, wrapping past the start (⌘[).
    public func selectPreviousDocument() {
        guard !nativeDocuments.isEmpty else { return }
        guard let current = selectedDocumentIndex else {
            if let first = nativeDocuments.first { select(path: first.path) }
            return
        }
        select(path: nativeDocuments[(current - 1 + nativeDocuments.count) % nativeDocuments.count].path)
    }

    /// Selects the tab at a 0-based `index` (⌘1…⌘9). Out-of-range
    /// indices are ignored rather than clamped, so ⌘9 in a
    /// three-tab window stays put instead of surprising the user
    /// by selecting tab 3.
    public func selectDocument(atIndex index: Int) {
        guard nativeDocuments.indices.contains(index) else { return }
        select(path: nativeDocuments[index].path)
    }

    /// Closes a document (Vim `:bd`, issue #16; ⌘W via
    /// `closeSelectedDocument`, issue #32). The last remaining
    /// document cannot be closed (the window always shows
    /// something — main's rule, kept over #32's close-to-empty);
    /// closing the selected document selects its neighbour.
    /// Unsaved-edit confirmation is the view's job. Returns
    /// false when nothing was closed.
    @discardableResult
    public func closeDocument(forPath path: String) -> Bool {
        guard nativeDocuments.count > 1,
              let index = nativeDocuments.firstIndex(where: { $0.path == path }) else {
            return false
        }
        let wasSelected = selectedFileID == path
        removeNativeDocument(at: index)
        cancelAutosave(forPath: path)
        // The buffer is gone (closing dirty confirms first, in the
        // view): its swap entry must not resurrect it (issue #50).
        discardRecovery(forPath: path)
        if previousFileID == path { previousFileID = nil }
        if wasSelected {
            let next = nativeDocuments[min(index, nativeDocuments.count - 1)]
            previousFileID = nil
            selectedFileID = next.path
        }
        refreshProjection()
        return true
    }

    /// Closes the selected tab (⌘W). Returns false when nothing
    /// is selected or only one tab remains.
    @discardableResult
    public func closeSelectedDocument() -> Bool {
        guard let path = selectedDocument?.path else { return false }
        return closeDocument(forPath: path)
    }

    public func updateText(_ text: String, forPath path: String) {
        guard let document = nativeDocument(forPath: path) else { return }
        // Preview-only documents hold a bounded excerpt, not the file:
        // edits to them would be edits to a fiction (issue #13).
        guard !document.isPreviewOnly else { return }
        guard document.text != text else { return }
        // The existing SwiftUI host still reports whole-text edits here;
        // route the replacement through the single engine authority (and
        // grouped undo/dirty semantics) rather than storing a second copy.
        do {
            try mutateNative { _ = try document.setText(text) }
        } catch {
            return
        }
        refreshProjection()
        // Dirty state derives from the engine's saved baseline (issue
        // #50): editing back to it reads clean without any flag
        // bookkeeping here.
        scheduleRecoveryWrite(forPath: path)
        scheduleAutosave(forPath: path)
    }

    /// Imports a file dropped from the Files app (or another window) into
    /// this window's document list. Returns nil for unreadable files.
    /// Large files load as bounded previews instead of whole-file
    /// strings (issue #13); small files keep the previous behaviour,
    /// including arriving dirty.
    @discardableResult
    public func importFile(at url: URL) -> EditorDocument? {
        if let existing = nativeDocument(forPath: url.path) {
            selectedFileID = existing.path
            recentFiles.recordOpen(url: url)
            return projection(of: existing)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let loaded = loadDocument(at: url) else { return nil }
        // Small imports arrive dirty by design (issue #50): no saved
        // baseline until the first explicit save to their path. Large
        // previews remain read-only clean excerpts.
        let document = makeNativeDocument(
            from: loaded,
            baseline: loaded.holdsFullText ? .absent : nil)
        registerNativeDocument(document)
        refreshProjection()
        selectedFileID = document.path
        recentFiles.recordOpen(url: url)
        return projection(of: document)
    }

    /// Opens a real UTF-8 file from disk clean (not dirty), or focuses it
    /// if already open (preserving unsaved edits). Returns false if the
    /// file can't be read as UTF-8 text. Used for workspace files, whose
    /// folder access is held by `WorkspaceSession` (issue #10). Large
    /// files open as bounded read-only previews (issue #13) rather
    /// than whole-file strings.
    @discardableResult
    public func openTextFile(at url: URL) -> Bool {
        if let existing = nativeDocument(forPath: url.path) {
            selectedFileID = existing.path
            recentFiles.recordOpen(path: existing.path)
            return true
        }
        guard let document = loadNativeDocument(at: url) else {
            return false
        }
        registerNativeDocument(document)
        refreshProjection()
        selectedFileID = document.path
        recentFiles.recordOpen(url: url)
        return true
    }

    /// Opens (or focuses) a remote text file whose contents the caller
    /// already read from the host (issue #24). Existing documents keep
    /// their unsaved edits; new ones arrive clean with a remote origin.
    /// Preview-shaped loads (bounded text, `holdsFullText == false`)
    /// stay read-only, exactly like local large files.
    @discardableResult
    public func openRemoteTextFile(
        atRemotePath path: String,
        text: String,
        hostID: UUID,
        hostName: String,
        fileBytes: UInt64 = 0,
        degradation: LargeFileDegradation = .none,
        largeFileAssessment: LargeFileAssessment? = nil,
        holdsFullText: Bool = true
    ) -> Bool {
        if let existing = nativeDocument(forPath: path) {
            selectedFileID = existing.path
            return true
        }
        let document = NativeEditorDocument(
            path: path,
            text: text,
            baseline: .currentText,
            config: makeEditorConfig(for: degradation),
            origin: .remote(hostID: hostID, hostName: hostName),
            fileBytes: fileBytes,
            degradation: degradation,
            largeFileAssessment: largeFileAssessment,
            holdsFullText: holdsFullText,
            id: uniqueNativeID(forPath: path))
        registerNativeDocument(document)
        refreshProjection()
        selectedFileID = document.path
        return true
    }

    /// Replaces a clean remote document's text with the host's current
    /// contents (live watch refresh, issue #24). Dirty documents are
    /// never clobbered — the user's unsaved edits always win. Returns
    /// whether the text was replaced.
    @discardableResult
    public func reloadRemoteText(_ text: String, forPath path: String) -> Bool {
        guard let document = nativeDocument(forPath: path),
              document.isRemote,
              !document.isDirty,
              document.holdsFullText else {
            return false
        }
        let metadata = NativeEditorDocument.DocumentMetadata(
            origin: document.origin,
            fileBytes: document.fileBytes,
            degradation: document.degradation,
            largeFileAssessment: document.largeFileAssessment,
            holdsFullText: document.holdsFullText,
            diskFingerprint: document.diskFingerprint,
            baseline: .currentText)
        mutateNative {
            _ = document.reloadFromBuffer(Buffer.fromText(text), metadata: metadata)
        }
        refreshProjection()
        return true
    }

    /// Replaces an open full-text remote document with host truth after
    /// a host-side edit (rename workspace edit) and re-baselines it as
    /// clean. Local, preview-only, or unopened paths are untouched.
    @discardableResult
    public func applyRemoteHostText(_ text: String, forPath path: String) -> Bool {
        guard let document = nativeDocument(forPath: path),
              document.isRemote,
              !document.isPreviewOnly,
              document.holdsFullText else {
            return false
        }
        if document.text != text {
            do {
                try mutateNative { _ = try document.setText(text) }
            } catch {
                return false
            }
        }
        mutateNative { document.markSaved() }
        refreshProjection()
        return true
    }

    /// Loads a file through the large-file assessment (issue #13): the
    /// size is stat'ed first, then the file is read fully only when
    /// the assessment allows it, else a bounded preview is read.
    /// Returns nil for unreadable files. Full-text loads remain
    /// strict UTF-8; previews decode lossily like the core loader.
    private func loadDocument(at url: URL) -> EditorDocument? {
        guard let fileBytes = LargeFileLoader.fileSize(at: url) else { return nil }
        // Fresh sample: the classification is only as good as the
        // headroom number behind it, and the poller may be idle
        // between windows.
        memoryWatchdog.pollOnce()
        let assessment = LargeFileAssessor.assess(
            fileBytes: fileBytes,
            availableBytes: memoryWatchdog.availableBytes,
            thresholds: memoryWatchdog.thresholds,
            limits: largeFileLimits)
        return signposter.withIntervalSignpost("OpenFile") {
            let document: EditorDocument
            if assessment.degradation == .previewOnly {
                guard let preview = LargeFileLoader.preview(
                    at: url, maxBytes: assessment.previewByteLimit)
                else { return nil }
                document = EditorDocument(
                    path: url.path,
                    text: preview.text,
                    isDirty: false,
                    fileBytes: fileBytes,
                    degradation: assessment.degradation,
                    largeFileAssessment: assessment,
                    holdsFullText: false)
            } else {
                guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
                    return nil
                }
                document = EditorDocument(
                    path: url.path,
                    text: contents,
                    isDirty: false,
                    fileBytes: fileBytes,
                    degradation: assessment.degradation,
                    largeFileAssessment: assessment,
                    holdsFullText: true)
            }
            // Stamp the on-disk identity this buffer was read from
            // (issue #43) so later saves can detect external edits.
            var stamped = document
            stamped.diskFingerprint = DiskFingerprint.current(for: url)
            return stamped
        }
    }

    private func loadNativeDocument(at url: URL) -> NativeEditorDocument? {
        guard let loaded = loadDocument(at: url) else { return nil }
        return makeNativeDocument(from: loaded)
    }

    /// Re-evaluates every backed document against the current memory
    /// level (issue #13). Documents can degrade further; clean,
    /// non-selected documents that drop to the preview tier have their
    /// text trimmed to a bounded preview so the memory is actually
    /// released. Dirty documents are never trimmed — unsaved work is
    /// never destroyed to save memory. Previews are sticky: a document
    /// whose full text was released stays preview-only even if memory
    /// later recovers.
    public func applyMemoryPressure(level: MemoryPressureLevel, availableBytes: UInt64) {
        for document in nativeDocuments where document.fileBytes > 0 {
            var assessment = LargeFileAssessor.assess(
                fileBytes: document.fileBytes,
                availableBytes: availableBytes,
                thresholds: memoryWatchdog.thresholds,
                limits: largeFileLimits)
            if !document.holdsFullText && assessment.degradation != .previewOnly {
                // Sticky preview: the excerpt in the buffer is all we hold,
                // so recovering memory must not reclassify this as an
                // editable full-text document (issue #13).
                assessment = assessment.withDegradation(.previewOnly)
            }
            document.largeFileAssessment = assessment
            document.degradation = assessment.degradation
            mutateNative {
                _ = document.setWrapEnabled(
                    softWrapEnabled && assessment.degradation == .none)
            }
            guard assessment.degradation == .previewOnly,
                  document.holdsFullText,
                  !document.isDirty,
                  document.path != selectedFileID,
                  document.text.utf8.count > assessment.previewByteLimit
            else { continue }
            let trimmed = LargeFileLoader.trimmedPreviewText(
                document.text,
                maxBytes: assessment.previewByteLimit,
                isTruncated: true)
            let metadata = NativeEditorDocument.DocumentMetadata(
                origin: document.origin,
                fileBytes: document.fileBytes,
                degradation: assessment.degradation,
                largeFileAssessment: assessment,
                holdsFullText: false,
                diskFingerprint: document.diskFingerprint,
                baseline: .currentText)
            // The trim is memory bookkeeping, not an edit: reseeding with
            // the excerpt as the current-text baseline keeps the document
            // clean and releases the full-text buffer (issue #50/#13).
            mutateNative {
                _ = document.reloadFromBuffer(Buffer.fromText(trimmed), metadata: metadata)
            }
        }
        refreshProjection()
    }

    /// Writes a document's text back to its path atomically and clears its
    /// dirty flag. Only absolute paths (real workspace files) are saved —
    /// starter-sample documents use relative paths with no backing file.
    /// Returns false if there is no such document or the write fails.
    /// Preview-only documents are refused: saving a bounded preview
    /// over a large file would destroy everything past the preview.
    ///
    /// The write itself is temp-file + fsync + rename
    /// (`AtomicFileWriter`, issue #43), so the on-disk file is never
    /// observed half-written. Before writing, the document's
    /// captured `diskFingerprint` is compared with the file now on
    /// disk: if the file changed outside Kestrel since the buffer
    /// was read, the save is refused (returns false, buffer and
    /// disk both untouched) unless `forceOverwrite` is set after an
    /// explicit user choice. A file deleted externally is not a
    /// conflict — saving recreates it from the buffer.
    @discardableResult
    public func saveDocument(forPath path: String, forceOverwrite: Bool = false) -> Bool {
        guard path.hasPrefix("/"),
              let document = nativeDocument(forPath: path),
              !document.isPreviewOnly,
              !document.isRemote else {
            // Remote documents must never be written to the local path
            // their host path happens to spell (issue #24); they save
            // through `saveDocumentAsync` and `remoteTextSaver`.
            return false
        }
        let url = URL(fileURLWithPath: path)
        // Fail closed on iCloud conflict ambiguity (issue #69 §7): a
        // Scratchpad file with an unresolved conflict version is never
        // overwritten by a normal save or autosave. Only Keep Mine's
        // explicit `forceOverwrite` after the user's choice may write.
        if !forceOverwrite, hasUnresolvedScratchpadConflict(forPath: path) {
            return false
        }
        if !forceOverwrite,
           let captured = document.diskFingerprint,
           let current = DiskFingerprint.current(for: url),
           current != captured {
            return false
        }
        do {
            let text = document.text
            // Scratchpad writes coordinate with iCloud (issue #73);
            // everything else keeps the plain atomic write.
            if isInScratchpad(path) {
                try ScratchpadCoordinatedWriter.write(text: text, to: url)
            } else {
                try AtomicFileWriter.write(text: text, to: url)
            }
            mutateNative {
                // The synchronous path wrote the live text directly, so
                // any stale async capture is discarded at this explicit
                // save boundary (#642/#723) before markSaved re-baselines.
                document.discardPendingSave()
                if let fingerprint = DiskFingerprint.current(for: url) {
                    _ = document.markSaved(diskFingerprint: fingerprint)
                } else {
                    document.markSaved()
                }
            }
            refreshProjection()
            cancelAutosave(forPath: path)
            discardRecovery(forPath: path)
            return true
        } catch {
            return false
        }
    }

    /// Whether the document's backing file changed on disk since
    /// the buffer was loaded or last saved (issue #43). Deleted
    /// files report false: recreating them from the buffer on save
    /// loses nothing. Remote, preview and sample documents never
    /// report an external change here.
    public func hasExternalChange(forPath path: String) -> Bool {
        guard path.hasPrefix("/"),
              let document = nativeDocument(forPath: path),
              !document.isRemote,
              document.holdsFullText,
              let captured = document.diskFingerprint,
              let current = DiskFingerprint.current(for: URL(fileURLWithPath: path))
        else { return false }
        return current != captured
    }

    /// Reloads a local document from disk, discarding buffer edits
    /// and clearing the dirty flag (issue #43). Used for clean
    /// documents after an external change and for the "Reload Disk
    /// Version" half of a save conflict. Refuses remote, preview
    /// and preview-bound loads so a huge file can't clobber an
    /// editable buffer with a bounded excerpt.
    @discardableResult
    public func reloadDocumentFromDisk(forPath path: String) -> Bool {
        guard path.hasPrefix("/"),
              let document = nativeDocument(forPath: path),
              !document.isRemote,
              document.holdsFullText,
              !document.isPreviewOnly,
              let loaded = loadDocument(at: URL(fileURLWithPath: path)),
              loaded.holdsFullText
        else { return false }
        let metadata = NativeEditorDocument.DocumentMetadata(
            origin: loaded.origin,
            fileBytes: loaded.fileBytes,
            degradation: loaded.degradation,
            largeFileAssessment: loaded.largeFileAssessment,
            holdsFullText: loaded.holdsFullText,
            diskFingerprint: loaded.diskFingerprint,
            baseline: .currentText)
        mutateNative {
            _ = document.reloadFromBuffer(Buffer.fromText(loaded.text), metadata: metadata)
        }
        discardRecovery(forPath: path)
        refreshProjection()
        return true
    }

    /// Reloads every clean local document whose file changed on
    /// disk (issue #43 external-change refresh). Dirty documents
    /// are never touched — their buffers win, and saving them
    /// surfaces the conflict instead. Returns the reloaded paths.
    @discardableResult
    public func refreshCleanDocumentsFromDisk(under directory: URL? = nil) -> [String] {
        let rootPath = directory?.standardizedFileURL.path
        var reloaded: [String] = []
        for document in nativeDocuments {
            guard !document.isDirty,
                  !document.isRemote,
                  document.holdsFullText,
                  document.path.hasPrefix("/")
            else { continue }
            if let rootPath,
               document.path != rootPath,
               !document.path.hasPrefix(rootPath + "/") {
                continue
            }
            if hasExternalChange(forPath: document.path),
               reloadDocumentFromDisk(forPath: document.path) {
                reloaded.append(document.path)
            }
        }
        return reloaded
    }

    // MARK: - Unsaved changes, external changes, crash recovery (issue #50)

    /// Largest on-disk file an external-change check will read
    /// whole. Open full-text documents were loaded under the
    /// large-file limits (8 MiB soft cap); a file that grew past
    /// this since load classifies as `.conflict` (prompt) rather
    /// than being read into memory whole.
    public nonisolated static let maximumExternalCheckBytes: UInt64 = 16 * 1024 * 1024

    /// Classifies a local document's backing file against its
    /// saved baseline and live buffer (issue #50), or nil for
    /// documents that never classify here (remote, preview,
    /// sample/relative paths). Delegates directly to the native
    /// document's engine-backed classification (strict-UTF-8 no-baseline
    /// parity and saved-baseline BOM/encoding semantics).
    public func externalChangeVerdict(forPath path: String) -> ExternalChangeVerdict? {
        guard path.hasPrefix("/"),
              let document = nativeDocument(forPath: path),
              !document.isRemote,
              document.holdsFullText,
              !document.isPreviewOnly
        else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let size = LargeFileLoader.fileSize(at: url) else {
            return .deleted
        }
        guard size <= Self.maximumExternalCheckBytes else { return .conflict }
        guard let diskData = try? Data(contentsOf: url) else {
            return .deleted
        }
        return document.checkExternalChange(diskBytes: [UInt8](diskData))
    }

    /// Dirty documents whose files changed under them in ways the
    /// user must arbitrate (issue #50): both sides moved
    /// (`.conflict`) or the file vanished (`.deleted`). Clean
    /// documents in the same situation auto-reload via
    /// `refreshCleanDocumentsFromDisk` and never appear here.
    public func externalConflicts() -> [(path: String, verdict: ExternalChangeVerdict)] {
        nativeDocuments.compactMap { document in
            guard document.isDirty,
                  let verdict = externalChangeVerdict(forPath: document.path),
                  verdict == .conflict || verdict == .deleted
            else { return nil }
            return (path: document.path, verdict: verdict)
        }
    }

    /// Debounces a crash-recovery write for a just-edited buffer
    /// (issue #50). Dirty buffers land in the swap store after a
    /// quiet interval; a buffer edited back to its saved content
    /// cancels the write and drops any stored entry instead.
    /// Remote and preview buffers never enter the local swap
    /// store (remote bytes live on the host; previews are
    /// excerpts, not edits).
    private func scheduleRecoveryWrite(forPath path: String) {
        guard let recoveryStore else { return }
        recoveryTasks[path]?.cancel()
        recoveryTasks.removeValue(forKey: path)
        recoveryTaskIDs.removeValue(forKey: path)
        guard let document = nativeDocument(forPath: path) else { return }
        guard document.isDirty,
              !document.isRemote,
              document.holdsFullText,
              !document.isPreviewOnly
        else {
            recoveryStore.discard(key: path)
            return
        }
        let text = document.text
        let debounce = recoveryDebounce
        let taskID = UUID()
        recoveryTaskIDs[path] = taskID
        // Detached so UTF-8 payload preparation does not run on the main
        // actor. The swap store itself is main-thread-only/not thread-safe,
        // so the save and generation re-check hop back to the main actor.
        recoveryTasks[path] = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            guard !Task.isCancelled else { return }
            let payload = Data(text.utf8)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      self.recoveryTaskIDs[path] == taskID
                else { return }
                // Main-actor serial execution: cancellation/flush/save/new
                // schedule already removed or replaced this generation ID
                // before we reached this check, so no stale write can land.
                _ = recoveryStore.save(key: path, targetPath: path, payload: payload)
                self.recoveryTasks.removeValue(forKey: path)
                self.recoveryTaskIDs.removeValue(forKey: path)
            }
        }
    }

    /// Writes every pending debounced recovery buffer now (the
    /// window calls this when the scene backgrounds, issue #50).
    public func flushRecoveryWrites() {
        guard let recoveryStore else { return }
        for path in Array(recoveryTasks.keys) {
            recoveryTasks.removeValue(forKey: path)?.cancel()
            recoveryTaskIDs.removeValue(forKey: path)
            guard let document = nativeDocument(forPath: path),
                  document.isDirty,
                  !document.isRemote,
                  document.holdsFullText,
                  !document.isPreviewOnly
            else { continue }
            _ = recoveryStore.save(
                key: path, targetPath: path,
                payload: Data(document.text.utf8))
        }
    }

    /// Cancels any pending recovery write for `path` and discards
    /// its swap entry (after a successful save/reload, or when the
    /// buffer closes or re-keys — issue #50).
    public func discardRecovery(forPath path: String) {
        recoveryTasks.removeValue(forKey: path)?.cancel()
        recoveryTaskIDs.removeValue(forKey: path)
        _ = recoveryStore?.discard(key: path)
    }

    // MARK: - Scratchpad autosave (issue #73)

    /// Whether `path` lives under the resolved Scratchpad root.
    public func isInScratchpad(_ path: String) -> Bool {
        guard let root = scratchpadRoot else { return false }
        let rootPath = root.standardizedFileURL.path
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    /// Whether an open Scratchpad document at `path` has an unresolved
    /// iCloud conflict version. Local-only files, remote documents, and
    /// paths outside the Scratchpad always report false.
    public func hasUnresolvedScratchpadConflict(forPath path: String) -> Bool {
        guard path.hasPrefix("/"),
              isInScratchpad(path),
              let document = nativeDocument(forPath: path),
              !document.isRemote
        else { return false }
        return hasUnresolvedICloudConflict(URL(fileURLWithPath: path))
    }

    /// Use Other for an iCloud conflict: writes the other device's
    /// version through the coordinated writer, then reloads the buffer
    /// clean from disk. Returns false without touching disk when the
    /// document is not an editable Scratchpad file or the write fails,
    /// so the caller keeps the conflict version in place.
    @discardableResult
    public func useOtherConflictVersion(forPath path: String, text: String) -> Bool {
        guard path.hasPrefix("/"),
              isInScratchpad(path),
              let document = nativeDocument(forPath: path),
              !document.isRemote,
              document.holdsFullText,
              !document.isPreviewOnly
        else { return false }
        let url = URL(fileURLWithPath: path)
        do {
            try ScratchpadCoordinatedWriter.write(text: text, to: url)
        } catch {
            return false
        }
        return reloadDocumentFromDisk(forPath: path)
    }

    private func isAutosaveEligible(_ document: NativeEditorDocument) -> Bool {
        document.isDirty
            && !document.isRemote
            && document.holdsFullText
            && !document.isPreviewOnly
            && isInScratchpad(document.path)
    }

    private func cancelAutosave(forPath path: String) {
        autosaveTasks.removeValue(forKey: path)?.cancel()
    }

    /// Debounces an autosave for a just-edited Scratchpad buffer
    /// (issue #73). Rescheduling on every edit coalesces a typing
    /// burst into one write after the quiet period; editing back
    /// to the saved content cancels the pending write.
    private func scheduleAutosave(forPath path: String) {
        cancelAutosave(forPath: path)
        guard let document = nativeDocument(forPath: path),
              isAutosaveEligible(document) else { return }
        let textAtSchedule = document.text
        let debounce = autosaveDebounce
        autosaveTasks[path] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.autosaveTasks.removeValue(forKey: path)
            // A newer edit rescheduled us (or changed the text):
            // its own timer owns the write.
            guard let current = self.nativeDocument(forPath: path),
                  current.text == textAtSchedule else { return }
            if !self.saveDocument(forPath: path),
               self.hasExternalChange(forPath: path)
                    || self.hasUnresolvedScratchpadConflict(forPath: path) {
                self.onAutosaveConflict?(path)
            }
        }
    }

    /// Writes one Scratchpad buffer now, cancelling its debounce
    /// timer. Returns false only when an eligible dirty buffer
    /// could not be saved (an external change included — the
    /// conflict prompt arbitrates, nothing is overwritten).
    @discardableResult
    public func flushAutosave(forPath path: String) -> Bool {
        guard let document = nativeDocument(forPath: path) else { return false }
        cancelAutosave(forPath: path)
        guard document.isDirty else { return true }
        guard isAutosaveEligible(document) else { return false }
        let saved = saveDocument(forPath: path)
        if !saved,
           hasExternalChange(forPath: path) || hasUnresolvedScratchpadConflict(forPath: path) {
            onAutosaveConflict?(path)
        }
        return saved
    }

    /// Writes every pending Scratchpad buffer now (issues #73:
    /// scene backgrounding and workspace switches call this).
    /// Returns the paths that still could not be saved.
    @discardableResult
    public func flushAutosave() -> [String] {
        var failed: [String] = []
        for document in nativeDocuments where isAutosaveEligible(document) {
            let path = document.path
            cancelAutosave(forPath: path)
            if !saveDocument(forPath: path) {
                failed.append(path)
                if hasExternalChange(forPath: path)
                    || hasUnresolvedScratchpadConflict(forPath: path) {
                    onAutosaveConflict?(path)
                }
            }
        }
        return failed
    }

    /// Recovery entries waiting for a restore/discard decision
    /// (issue #50), oldest first; empty without a store.
    public func recoveryEntries() -> [RecoveryEntry] {
        recoveryStore?.entries() ?? []
    }

    /// Discards entries whose payload already equals the target
    /// file byte-for-byte (issue #50): the save landed, then the
    /// app died before the entry cleanup ran — nothing to
    /// restore. Returns how many were pruned. Unreadable targets
    /// keep their entries (the safe side, as in core).
    @discardableResult
    public func pruneObsoleteRecoveryEntries() -> Int {
        guard let recoveryStore else { return 0 }
        var pruned = 0
        for entry in recoveryStore.entries() {
            let target = entry.targetPath.isEmpty ? entry.key : entry.targetPath
            guard target.hasPrefix("/"),
                  let onDisk = try? Data(contentsOf: URL(fileURLWithPath: target)),
                  ContentHash.hexDigest(of: onDisk) == entry.payloadHash
            else { continue }
            if recoveryStore.discard(id: entry.id) { pruned += 1 }
        }
        return pruned
    }

    /// Restores one recovered buffer into this window (issue #50):
    /// opens it dirty against the file's current on-disk content
    /// (or with no baseline when the file is gone/unreadable), or
    /// replaces a clean open document's text. Refuses to clobber
    /// a document that already holds different unsaved edits, and
    /// preview-only documents entirely. The swap entry survives
    /// until the restored buffer saves cleanly (or the user
    /// discards it), per core's recovery flow.
    @discardableResult
    public func restoreRecoveredEntry(_ entry: RecoveryEntry) -> Bool {
        guard let recoveryStore,
              let payload = recoveryStore.restore(id: entry.id),
              let text = String(data: payload, encoding: .utf8)
        else { return false }
        let path = entry.targetPath.isEmpty ? entry.key : entry.targetPath
        guard !path.isEmpty else { return false }
        let diskText: String? = path.hasPrefix("/")
            ? try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)
            : nil
        let baseline: NativeEditorDocument.SavedBaseline =
            diskText.map { .savedText($0) } ?? .absent
        if let document = nativeDocument(forPath: path) {
            guard !document.isPreviewOnly,
                  !document.isRemote,
                  !document.isDirty
            else { return false }
            let metadata = NativeEditorDocument.DocumentMetadata(
                origin: document.origin,
                fileBytes: document.fileBytes,
                degradation: document.degradation,
                largeFileAssessment: document.largeFileAssessment,
                holdsFullText: document.holdsFullText,
                diskFingerprint: document.diskFingerprint,
                baseline: baseline)
            mutateNative {
                _ = document.reloadFromBuffer(Buffer.fromText(text), metadata: metadata)
            }
            refreshProjection(savedTextOverrides: diskText.map { [document.id: $0] } ?? [:])
        } else {
            let restored = NativeEditorDocument(
                path: path,
                text: text,
                baseline: baseline,
                config: makeEditorConfig(for: .none),
                id: uniqueNativeID(forPath: path))
            registerNativeDocument(restored)
            refreshProjection(savedTextOverrides: diskText.map { [restored.id: $0] } ?? [:])
        }
        selectedFileID = path
        scheduleRecoveryWrite(forPath: path)
        return true
    }

    /// Saves every savable dirty local document. Returns the paths
    /// that could not be saved (conflicts included) so callers can
    /// tell a clean sweep from a partial one (issue #43).
    @discardableResult
    public func saveAllLocalDocuments() -> [String] {
        var failed: [String] = []
        for document in nativeDocuments where document.isDirty {
            let path = document.path
            guard !document.isRemote,
                  !document.isPreviewOnly,
                  path.hasPrefix("/")
            else {
                failed.append(path)
                continue
            }
            if !saveDocument(forPath: path) {
                failed.append(path)
            }
        }
        return failed
    }

    /// Dirty local documents the unsaved-changes policy counts
    /// under `workspaceURL` (nil = anywhere) — issue #43. Filters the
    /// native documents directly so large-file version-only dirty state
    /// is never lost in the value projection.
    public func dirtyDocuments(under workspaceURL: URL?) -> [EditorDocument] {
        let rootPath = workspaceURL?.standardizedFileURL.path
        return nativeDocuments.filter { document in
            guard document.isDirty,
                  !document.isRemote,
                  document.path.hasPrefix("/")
            else { return false }
            guard let rootPath else { return true }
            return document.path == rootPath || document.path.hasPrefix(rootPath + "/")
        }.map(projection(of:))
    }

    // MARK: - File-browser operations on open documents (issue #43)

    /// Documents pointing at `path` or inside the folder at `path`
    /// (local documents only — a remote host path that happens to
    /// spell the same string is a different file).
    public func documents(atOrUnder path: String) -> [EditorDocument] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return nativeDocuments.filter {
            !$0.isRemote && ($0.path == path || $0.path.hasPrefix(prefix))
        }.map(projection(of:))
    }

    /// Re-points an open document at its renamed path, preserving
    /// buffer text and dirty state. Selection and Vim-alternate
    /// follow the rename. Returns false when the document is
    /// missing, remote, or the new path is already open.
    @discardableResult
    public func renameDocument(from oldPath: String, to newPath: String) -> Bool {
        guard let index = nativeDocuments.firstIndex(where: { $0.path == oldPath }),
              !nativeDocuments[index].isRemote,
              nativeDocument(forPath: newPath) == nil
        else { return false }
        let document = nativeDocuments[index]
        let previousSavedText = projection(of: document).savedText
        mutateNative {
            document.rename(to: newPath)
        }
        if selectedFileID == oldPath { selectedFileID = newPath }
        if previousFileID == oldPath { previousFileID = newPath }
        refreshProjection(
            savedTextOverrides: previousSavedText.map { [document.id: $0] } ?? [:])
        // Recovery entries are keyed by path (issue #50): the old
        // key is obsolete, a dirty buffer re-keys on next write.
        discardRecovery(forPath: oldPath)
        cancelAutosave(forPath: oldPath)
        if document.isDirty {
            scheduleRecoveryWrite(forPath: newPath)
            scheduleAutosave(forPath: newPath)
        }
        return true
    }

    /// Re-points every open document under a renamed folder at the
    /// folder's new path, preserving buffers and dirty state.
    /// Returns how many documents moved.
    @discardableResult
    public func renameDocumentsUnder(
        _ oldDirectoryPath: String,
        to newDirectoryPath: String
    ) -> Int {
        let oldPrefix = oldDirectoryPath.hasSuffix("/") ? oldDirectoryPath : oldDirectoryPath + "/"
        let newPrefix = newDirectoryPath.hasSuffix("/") ? newDirectoryPath : newDirectoryPath + "/"
        var moved = 0
        var savedOverrides: [String: String] = [:]
        for document in nativeDocuments {
            let path = document.path
            guard !document.isRemote, path.hasPrefix(oldPrefix) else { continue }
            let newPath = newPrefix + String(path.dropFirst(oldPrefix.count))
            guard nativeDocument(forPath: newPath) == nil else { continue }
            if let savedText = projection(of: document).savedText {
                savedOverrides[document.id] = savedText
            }
            mutateNative {
                document.rename(to: newPath)
            }
            discardRecovery(forPath: path)
            cancelAutosave(forPath: path)
            if document.isDirty {
                scheduleRecoveryWrite(forPath: newPath)
                scheduleAutosave(forPath: newPath)
            }
            moved += 1
        }
        if moved > 0 {
            refreshProjection(savedTextOverrides: savedOverrides)
        }
        if let selectedFileID, selectedFileID.hasPrefix(oldPrefix) {
            self.selectedFileID = newPrefix + String(selectedFileID.dropFirst(oldPrefix.count))
        }
        if let previousFileID, previousFileID.hasPrefix(oldPrefix) {
            self.previousFileID = newPrefix + String(previousFileID.dropFirst(oldPrefix.count))
        }
        return moved
    }

    /// Closes every local document at or under `path` after the
    /// file-browser deleted it from disk (issue #43). Unlike
    /// `closeDocument(forPath:)` this may empty the window — the
    /// file is gone, so its tab must not linger as a phantom —
    /// and it selects the deleted tab's neighbour when possible.
    /// Returns the closed paths.
    @discardableResult
    public func closeDocuments(atOrUnder path: String) -> [String] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        func isAffected(_ document: NativeEditorDocument) -> Bool {
            !document.isRemote && (document.path == path || document.path.hasPrefix(prefix))
        }
        let removedPaths = nativeDocuments.filter(isAffected).map(\.path)
        guard !removedPaths.isEmpty else { return [] }
        let selectedIndex = selectedDocumentIndex
        let selectedRemoved = selectedFileID.map(removedPaths.contains) ?? false
        var index = 0
        while index < nativeDocuments.count {
            let document = nativeDocuments[index]
            if isAffected(document) {
                removeNativeDocument(at: index)
            } else {
                index += 1
            }
        }
        for removedPath in removedPaths {
            discardRecovery(forPath: removedPath)
            cancelAutosave(forPath: removedPath)
        }
        if let previous = previousFileID, removedPaths.contains(previous) {
            self.previousFileID = nil
        }
        if selectedRemoved {
            if nativeDocuments.isEmpty {
                selectedFileID = nil
            } else if let selectedIndex {
                selectedFileID = nativeDocuments[min(selectedIndex, nativeDocuments.count - 1)].path
            } else {
                selectedFileID = nativeDocuments.first?.path
            }
        }
        refreshProjection()
        return removedPaths
    }

    /// Saves any document, routing remote ones through
    /// `remoteTextSaver` (the host) and local ones through the
    /// synchronous disk write above (issue #24). Clears the dirty flag
    /// only on success. Returns false when there is no such document,
    /// it is preview-only, or the write failed.
    @discardableResult
    public func saveDocumentAsync(forPath path: String) async -> Bool {
        guard let document = nativeDocument(forPath: path) else {
            return false
        }
        guard document.isRemote else {
            return saveDocument(forPath: path)
        }
        guard !document.isPreviewOnly, let saver = remoteTextSaver else {
            return false
        }
        // Capture the exact text sent to the host and record a pending
        // save capture (#642/#723) so edits while the write is in flight
        // cannot be marked saved on resume.
        let text: String = mutateNative {
            _ = document.captureSaveBytes()
            return document.text
        }
        guard await saver(path, text) else {
            mutateNative { document.discardPendingSave() }
            return false
        }
        // The buffer may have changed while the write was in flight;
        // markSaved refuses the stale capture and keeps the document
        // dirty (and the pending capture intact) until a fresh save.
        if let current = nativeDocument(forPath: path), current === document {
            mutateNative {
                _ = document.markSaved()
            }
            refreshProjection()
        }
        return true
    }

    /// Writes a remote document's current text to a different
    /// host path (`:w <path>` with a remote document selected,
    /// issue #102). The text round-trips through
    /// `remoteTextSaver` to the named host file; the document
    /// itself is untouched — its path, selection and saved
    /// baseline stay with its own file, mirroring the local
    /// explicit-path write. A target naming the document's own
    /// file delegates to `saveDocumentAsync(forPath:)` so
    /// dirty state re-baselines as usual. Returns false for an
    /// empty target, a missing/local/preview-only source, a
    /// missing saver, or a failed write.
    @discardableResult
    public func saveDocumentAsync(
        forPath path: String, toRemotePath targetPath: String
    ) async -> Bool {
        guard !targetPath.isEmpty else { return false }
        if targetPath == path {
            return await saveDocumentAsync(forPath: path)
        }
        guard let document = nativeDocument(forPath: path),
              document.isRemote,
              !document.isPreviewOnly,
              let saver = remoteTextSaver
        else { return false }
        return await saver(targetPath, document.text)
    }

    public func restorationState(layoutMode: AdaptiveLayoutMode? = nil) -> EditorSceneRestorationState {
        var dirtyTexts: [String: String] = [:]
        // Preview excerpts are never edits worth restoring (and would
        // bloat scene storage); unsaved full-text edits still restore.
        // Remote documents restore neither path nor text (issue #24):
        // their bytes live on a host, and a relaunched scene must not
        // resurrect them as empty local files.
        for document in nativeDocuments
        where document.isDirty && document.holdsFullText && !document.isRemote {
            dirtyTexts[document.path] = document.text
        }
        return EditorSceneRestorationState(
            selectedFilePath: selectedFileID,
            openFilePaths: nativeDocuments.filter { !$0.isRemote }.map(\.path),
            documentTexts: dirtyTexts,
            cursorLine: cursorLine,
            cursorColumn: cursorColumn,
            sidebarVisible: sidebarVisible,
            layoutModeRawValue: layoutMode?.rawValue
        )
    }

    /// Loads a restored clean document through the bounded
    /// large-file path (issue #106), mirroring `open(_:)`'s scoped
    /// handling. Returns nil for relative sample paths, missing
    /// files, and unreadable/non-UTF-8 contents.
    private func restoredCleanDocument(atPath path: String) -> EditorDocument? {
        guard path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return loadDocument(at: url)
    }

    public func apply(_ restoration: EditorSceneRestorationState) {
        for path in restoration.openFilePaths where nativeDocument(forPath: path) == nil {
            if let carriedText = restoration.documentTexts[path] {
                // Carried text is an unsaved edit (issue #50): no
                // saved baseline, so it comes back dirty even
                // though the initial text equals it.
                let restored = makeNativeDocument(
                    from: EditorDocument(path: path, text: carriedText),
                    baseline: .absent)
                registerNativeDocument(restored)
            } else if let loaded = restoredCleanDocument(atPath: path) {
                // Clean documents carry no text in restoration
                // state, so reload from disk (issue #106): an
                // empty placeholder would read clean with no disk
                // fingerprint, and typing + autosave would then
                // overwrite the real file.
                registerNativeDocument(makeNativeDocument(from: loaded))
            } else {
                // Missing or unreadable since the state was saved:
                // keep the empty placeholder tab.
                let placeholder = makeNativeDocument(
                    from: EditorDocument(path: path, text: ""))
                registerNativeDocument(placeholder)
            }
        }
        var scheduledPaths: [String] = []
        for (path, text) in restoration.documentTexts {
            if let existing = nativeDocument(forPath: path) {
                guard !existing.isPreviewOnly else { continue }
                // A genuinely pre-existing dirty buffer wins over carried
                // restoration text (data safety); the default production
                // model only has clean sample/initialFile documents here.
                guard !existing.isDirty else { continue }
                let metadata = NativeEditorDocument.DocumentMetadata(
                    origin: existing.origin,
                    fileBytes: existing.fileBytes,
                    degradation: existing.degradation,
                    largeFileAssessment: existing.largeFileAssessment,
                    holdsFullText: existing.holdsFullText,
                    diskFingerprint: existing.diskFingerprint,
                    baseline: .absent)
                // Carried text is an unsaved edit with no saved baseline
                // (issue #50; plan §2.3): reseed clears undo/folds and
                // deliberately leaves the document dirty even if edited
                // back to its previous clean text.
                mutateNative {
                    _ = existing.reloadFromBuffer(Buffer.fromText(text), metadata: metadata)
                }
                // Schedule recovery/autosave for every reseeded dirty
                // document, including carried text equal to the prior clean
                // text (which is still dirty without a baseline).
                scheduledPaths.append(path)
            } else {
                let restored = makeNativeDocument(
                    from: EditorDocument(path: path, text: text, isDirty: true),
                    baseline: .absent)
                registerNativeDocument(restored)
            }
        }
        refreshProjection()
        for path in scheduledPaths {
            scheduleRecoveryWrite(forPath: path)
            scheduleAutosave(forPath: path)
        }
        if let selected = restoration.selectedFilePath, nativeDocument(forPath: selected) != nil {
            selectedFileID = selected
        }
        sidebarVisible = restoration.sidebarVisible
        cursorLine = restoration.cursorLine
        cursorColumn = restoration.cursorColumn
    }

    // MARK: - Per-scene persistence (`UserDefaults`, keyed by scene)

    public nonisolated static func persistenceKey(scenePersistentIdentifier: String) -> String {
        "kestrel.editorScene.\(scenePersistentIdentifier)"
    }

    public func saveRestoration(to defaults: UserDefaults, key: String, layoutMode: AdaptiveLayoutMode? = nil) {
        guard let data = try? restorationState(layoutMode: layoutMode).encoded() else { return }
        defaults.set(data, forKey: key)
    }

    public nonisolated static func loadRestoration(from defaults: UserDefaults, key: String) -> EditorSceneRestorationState? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return EditorSceneRestorationState.decoded(from: data)
    }

    // MARK: - `NSUserActivity` restoration

    public func makeUserActivity(layoutMode: AdaptiveLayoutMode? = nil) -> NSUserActivity {
        let activity = NSUserActivity(activityType: Self.userActivityType)
        if let data = try? restorationState(layoutMode: layoutMode).encoded() {
            activity.userInfo = [Self.userActivityRestorationKey: data]
        }
        return activity
    }

    public nonisolated static func restorationState(from activity: NSUserActivity?) -> EditorSceneRestorationState? {
        guard let activity,
              activity.activityType == userActivityType,
              let data = activity.userInfo?[userActivityRestorationKey] as? Data
        else { return nil }
        return EditorSceneRestorationState.decoded(from: data)
    }
}

/// The starter project every new window opens with — an Advent of Code
/// workspace the user can immediately edit in. Kept in Swift (platform
/// glue) until kestrel-core owns real file IO (issue #1).
public enum SampleProject {
    public static let solutionPath = "advent-of-code/day-01/solution.py"
    public static let inputPath = "advent-of-code/day-01/input.txt"
    public static let notesPath = "advent-of-code/day-01/notes.md"

    public static func documents(documentTexts: [String: String]) -> [EditorDocument] {
        var documents: [EditorDocument] = [
            EditorDocument(path: solutionPath, text: documentTexts[solutionPath] ?? """
            # Advent of Code — Day 1
            # Paste your real input into input.txt (sidebar), then run solve()
            # on your Mac / remote host. The sample input checks the template.

            import pathlib


            def solve(text: str) -> int:
                numbers = [int(line) for line in text.split() if line.strip()]
                return sum(numbers)


            if __name__ == "__main__":
                here = pathlib.Path(__file__).parent
                data = (here / "input.txt").read_text(encoding="utf-8")
                print(solve(data))
            """),
            EditorDocument(path: inputPath, text: documentTexts[inputPath] ?? """
            1000
            2000
            3000
            """),
            EditorDocument(path: notesPath, text: documentTexts[notesPath] ?? """
            # Day 1 notes

            - [ ] Read the puzzle twice
            - [ ] Replace the sample input with today's input
            - [ ] solve() returns the part 1 answer
            - [ ] Double-check against the sample in the puzzle text
            """),
        ]
        // Texts carried in a restoration state are edits the user made
        // before the scene was relaunched, so they come back dirty.
        for index in documents.indices where documentTexts[documents[index].path] != nil {
            documents[index].savedText = nil
        }
        return documents
    }
}
