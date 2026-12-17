import Combine
import Foundation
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

/// One editable document in a single editor window. Each window scene owns
/// its own model instance, so two Stage Manager windows never share text.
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

    /// Whether the live text diverges from the saved baseline.
    public var isDirty: Bool { savedText != text }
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

/// Per-window editor state: the documents open in this scene, the selection,
/// and restoration. Swift owns this platform glue; buffer/engine work stays
/// in kestrel-core behind `KestrelCore` (issue #1).
public final class EditorWindowModel: ObservableObject {
    @Published public private(set) var documents: [EditorDocument]
    @Published public var selectedFileID: String?
    @Published public var sidebarVisible: Bool = true
    @Published public var cursorLine: Int = 1
    @Published public var cursorColumn: Int = 1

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
    /// `CoreRecoveryStore.defaultStore()`.
    public let recoveryStore: CoreRecoveryStore?
    /// Quiet period before an edit lands in the swap store.
    public let recoveryDebounce: TimeInterval
    private var recoveryTasks: [String: Task<Void, Never>] = [:]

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

    private var cancellables = Set<AnyCancellable>()
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "LargeFile")

    public static let userActivityType = "com.willcraig.kestrel.editorScene"
    public static let userActivityRestorationKey = "restorationState"

    public init(
        restoration: EditorSceneRestorationState? = nil,
        initialFile: FileReference? = nil,
        memoryWatchdog: MemoryWatchdog = .shared,
        largeFileLimits: LargeFileLimits = .default,
        recentFiles: RecentFilesStore = .shared,
        recoveryStore: CoreRecoveryStore? = nil,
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
        documents = SampleProject.documents(documentTexts: texts)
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
            selectedFileID = documents.first?.id
        }
        if restoration?.selectedFilePath != nil, documents.contains(where: { $0.id == restoration?.selectedFilePath }) {
            selectedFileID = restoration?.selectedFilePath
        }
        // Re-assess every backed document whenever memory headroom
        // changes, so a file that was fine at open degrades (and its
        // banner appears) before jetsam instead of after (issue #13).
        memoryWatchdog.$level
            .sink { [weak self] level in
                guard let self else { return }
                self.applyMemoryPressure(
                    level: level, availableBytes: self.memoryWatchdog.availableBytes)
            }
            .store(in: &cancellables)
    }

    public var selectedDocument: EditorDocument? {
        documents.first { $0.id == selectedFileID }
    }

    public func document(forPath path: String) -> EditorDocument? {
        documents.first { $0.path == path }
    }

    /// Opens (or focuses) a file in this window and selects it. When
    /// `reference.path` is a readable file on disk (e.g. a file handed
    /// to a new window scene), its contents load through the same
    /// bounded large-file path as `importFile(at:)`; unknown paths keep
    /// the previous empty-document behaviour.
    @discardableResult
    public func open(_ reference: FileReference) -> EditorDocument {
        if let existing = document(forPath: reference.path) {
            selectedFileID = existing.id
            recentFiles.recordOpen(path: existing.path)
            return existing
        }
        let url = URL(fileURLWithPath: reference.path)
        if reference.path.hasPrefix("/"), LargeFileLoader.fileSize(at: url) != nil {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let loaded = loadDocument(at: url) {
                documents.append(loaded)
                selectedFileID = loaded.id
                recentFiles.recordOpen(path: loaded.path)
                return loaded
            }
        }
        let document = EditorDocument(path: reference.path, text: "")
        documents.append(document)
        selectedFileID = document.id
        return document
    }

    /// The previously selected document (for Vim's buffer-alternate,
    /// issue #16). Additive: updated by `select(path:)`.
    @Published public private(set) var previousFileID: String?

    public func select(path: String) {
        guard document(forPath: path) != nil else { return }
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
        return documents.firstIndex(where: { $0.id == selectedFileID })
    }

    /// Selects the next tab, wrapping past the end (⌘]). Routes
    /// through `select(path:)` so Vim's buffer-alternate
    /// (`previousFileID`, issue #16) tracks tab switches too.
    public func selectNextDocument() {
        guard !documents.isEmpty else { return }
        guard let current = selectedDocumentIndex else {
            if let first = documents.first { select(path: first.path) }
            return
        }
        select(path: documents[(current + 1) % documents.count].path)
    }

    /// Selects the previous tab, wrapping past the start (⌘[).
    public func selectPreviousDocument() {
        guard !documents.isEmpty else { return }
        guard let current = selectedDocumentIndex else {
            if let first = documents.first { select(path: first.path) }
            return
        }
        select(path: documents[(current - 1 + documents.count) % documents.count].path)
    }

    /// Selects the tab at a 0-based `index` (⌘1…⌘9). Out-of-range
    /// indices are ignored rather than clamped, so ⌘9 in a
    /// three-tab window stays put instead of surprising the user
    /// by selecting tab 3.
    public func selectDocument(atIndex index: Int) {
        guard documents.indices.contains(index) else { return }
        select(path: documents[index].path)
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
        guard documents.count > 1,
              let index = documents.firstIndex(where: { $0.path == path }) else {
            return false
        }
        let wasSelected = selectedFileID == path
        documents.remove(at: index)
        cancelAutosave(forPath: path)
        // The buffer is gone (closing dirty confirms first, in the
        // view): its swap entry must not resurrect it (issue #50).
        discardRecovery(forPath: path)
        if previousFileID == path { previousFileID = nil }
        if wasSelected {
            let next = documents[min(index, documents.count - 1)]
            previousFileID = nil
            selectedFileID = next.id
        }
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
        guard let index = documents.firstIndex(where: { $0.path == path }) else { return }
        // Preview-only documents hold a bounded excerpt, not the file:
        // edits to them would be edits to a fiction (issue #13).
        guard !documents[index].isPreviewOnly else { return }
        if documents[index].text != text {
            documents[index].text = text
            // Dirty state derives from the saved baseline (issue
            // #50): editing back to it reads clean without any
            // flag bookkeeping here.
            scheduleRecoveryWrite(forPath: path)
            scheduleAutosave(forPath: path)
        }
    }

    /// Imports a file dropped from the Files app (or another window) into
    /// this window's document list. Returns nil for unreadable files.
    /// Large files load as bounded previews instead of whole-file
    /// strings (issue #13); small files keep the previous behaviour,
    /// including arriving dirty.
    @discardableResult
    public func importFile(at url: URL) -> EditorDocument? {
        if let existing = document(forPath: url.path) {
            selectedFileID = existing.id
            recentFiles.recordOpen(url: url)
            return existing
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard var document = loadDocument(at: url) else { return nil }
        if document.holdsFullText {
            // Arrives dirty by design (issue #50): no saved
            // baseline until the first explicit save to its path.
            document.savedText = nil
        }
        documents.append(document)
        selectedFileID = document.id
        recentFiles.recordOpen(url: url)
        return document
    }

    /// Opens a real UTF-8 file from disk clean (not dirty), or focuses it
    /// if already open (preserving unsaved edits). Returns false if the
    /// file can't be read as UTF-8 text. Used for workspace files, whose
    /// folder access is held by `WorkspaceSession` (issue #10). Large
    /// files open as bounded read-only previews (issue #13) rather
    /// than whole-file strings.
    @discardableResult
    public func openTextFile(at url: URL) -> Bool {
        if let existing = document(forPath: url.path) {
            selectedFileID = existing.id
            recentFiles.recordOpen(path: existing.path)
            return true
        }
        guard let document = loadDocument(at: url) else {
            return false
        }
        documents.append(document)
        selectedFileID = url.path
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
        if let existing = document(forPath: path) {
            selectedFileID = existing.id
            return true
        }
        let document = EditorDocument(
            path: path,
            text: text,
            isDirty: false,
            origin: .remote(hostID: hostID, hostName: hostName),
            fileBytes: fileBytes,
            degradation: degradation,
            largeFileAssessment: largeFileAssessment,
            holdsFullText: holdsFullText)
        documents.append(document)
        selectedFileID = document.id
        return true
    }

    /// Replaces a clean remote document's text with the host's current
    /// contents (live watch refresh, issue #24). Dirty documents are
    /// never clobbered — the user's unsaved edits always win. Returns
    /// whether the text was replaced.
    @discardableResult
    public func reloadRemoteText(_ text: String, forPath path: String) -> Bool {
        guard let index = documents.firstIndex(where: { $0.path == path }),
              documents[index].isRemote,
              !documents[index].isDirty,
              documents[index].holdsFullText else {
            return false
        }
        documents[index].text = text
        documents[index].savedText = text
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

    /// Re-evaluates every backed document against the current memory
    /// level (issue #13). Documents can degrade further; clean,
    /// non-selected documents that drop to the preview tier have their
    /// text trimmed to a bounded preview so the memory is actually
    /// released. Dirty documents are never trimmed — unsaved work is
    /// never destroyed to save memory. Previews are sticky: a document
    /// whose full text was released stays preview-only even if memory
    /// later recovers.
    public func applyMemoryPressure(level: MemoryPressureLevel, availableBytes: UInt64) {
        for index in documents.indices where documents[index].fileBytes > 0 {
            var assessment = LargeFileAssessor.assess(
                fileBytes: documents[index].fileBytes,
                availableBytes: availableBytes,
                thresholds: memoryWatchdog.thresholds,
                limits: largeFileLimits)
            if !documents[index].holdsFullText && assessment.degradation != .previewOnly {
                // Sticky preview: the excerpt in `text` is all we hold,
                // so recovering memory must not reclassify this as an
                // editable full-text document (issue #13).
                assessment = assessment.withDegradation(.previewOnly)
            }
            documents[index].largeFileAssessment = assessment
            documents[index].degradation = assessment.degradation
            guard assessment.degradation == .previewOnly,
                  documents[index].holdsFullText,
                  !documents[index].isDirty,
                  documents[index].id != selectedFileID,
                  documents[index].text.utf8.count > assessment.previewByteLimit
            else { continue }
            documents[index].text = LargeFileLoader.trimmedPreviewText(
                documents[index].text,
                maxBytes: assessment.previewByteLimit,
                isTruncated: true)
            // The trim is memory bookkeeping, not an edit: the
            // baseline follows the excerpt so the document stays
            // clean (issue #50's derived dirty state).
            documents[index].savedText = documents[index].text
            documents[index].holdsFullText = false
        }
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
              let index = documents.firstIndex(where: { $0.path == path }),
              !documents[index].isPreviewOnly,
              !documents[index].isRemote else {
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
           let captured = documents[index].diskFingerprint,
           let current = DiskFingerprint.current(for: url),
           current != captured {
            return false
        }
        do {
            // Scratchpad writes coordinate with iCloud (issue #73);
            // everything else keeps the plain atomic write.
            if isInScratchpad(path) {
                try ScratchpadCoordinatedWriter.write(
                    text: documents[index].text, to: url)
            } else {
                try AtomicFileWriter.write(text: documents[index].text, to: url)
            }
            documents[index].savedText = documents[index].text
            cancelAutosave(forPath: path)
            discardRecovery(forPath: path)
            if let fingerprint = DiskFingerprint.current(for: url) {
                documents[index].diskFingerprint = fingerprint
                documents[index].fileBytes = fingerprint.sizeBytes
            }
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
              let document = document(forPath: path),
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
              let index = documents.firstIndex(where: { $0.path == path }),
              !documents[index].isRemote,
              documents[index].holdsFullText,
              !documents[index].isPreviewOnly,
              let loaded = loadDocument(at: URL(fileURLWithPath: path)),
              loaded.holdsFullText
        else { return false }
        documents[index].text = loaded.text
        documents[index].savedText = loaded.text
        discardRecovery(forPath: path)
        documents[index].fileBytes = loaded.fileBytes
        documents[index].degradation = loaded.degradation
        documents[index].largeFileAssessment = loaded.largeFileAssessment
        documents[index].diskFingerprint = loaded.diskFingerprint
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
        for document in documents {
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
    public static let maximumExternalCheckBytes: UInt64 = 16 * 1024 * 1024

    /// Classifies a local document's backing file against its
    /// saved baseline and live buffer (issue #50), or nil for
    /// documents that never classify here (remote, preview,
    /// sample/relative paths). Core's `kestrel_editor_check_external`
    /// is authoritative when it can run (saved baseline present);
    /// `ExternalChangePlanner` covers the no-baseline cases and
    /// any core failure, with identical truth-table semantics.
    public func externalChangeVerdict(forPath path: String) -> ExternalChangeVerdict? {
        guard path.hasPrefix("/"),
              let document = document(forPath: path),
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
        if let savedText = document.savedText,
           let coreVerdict = CoreExternalClassifier.classify(
                savedText: savedText,
                bufferText: document.text,
                diskBytes: [UInt8](diskData)) {
            return coreVerdict
        }
        guard let diskText = String(data: diskData, encoding: .utf8) else {
            return .conflict
        }
        return ExternalChangePlanner.classify(
            savedText: document.savedText,
            bufferText: document.text,
            diskText: diskText)
    }

    /// Dirty documents whose files changed under them in ways the
    /// user must arbitrate (issue #50): both sides moved
    /// (`.conflict`) or the file vanished (`.deleted`). Clean
    /// documents in the same situation auto-reload via
    /// `refreshCleanDocumentsFromDisk` and never appear here.
    public func externalConflicts() -> [(path: String, verdict: ExternalChangeVerdict)] {
        documents.compactMap { document in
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
        guard let document = document(forPath: path) else { return }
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
        recoveryTasks[path] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            guard !Task.isCancelled else { return }
            _ = recoveryStore.save(
                key: path, targetPath: path, payload: Data(text.utf8))
            self?.recoveryTasks.removeValue(forKey: path)
        }
    }

    /// Writes every pending debounced recovery buffer now (the
    /// window calls this when the scene backgrounds, issue #50).
    public func flushRecoveryWrites() {
        guard let recoveryStore else { return }
        for path in Array(recoveryTasks.keys) {
            recoveryTasks.removeValue(forKey: path)?.cancel()
            guard let document = document(forPath: path),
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
              let document = document(forPath: path),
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
              let document = document(forPath: path),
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

    private func isAutosaveEligible(_ document: EditorDocument) -> Bool {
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
        guard let document = document(forPath: path),
              isAutosaveEligible(document) else { return }
        let textAtSchedule = document.text
        let debounce = autosaveDebounce
        autosaveTasks[path] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.autosaveTasks.removeValue(forKey: path)
            // A newer edit rescheduled us (or changed the text):
            // its own timer owns the write.
            guard self.document(forPath: path)?.text == textAtSchedule else { return }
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
        guard let document = document(forPath: path) else { return false }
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
        for document in documents where isAutosaveEligible(document) {
            cancelAutosave(forPath: document.path)
            if !saveDocument(forPath: document.path) {
                failed.append(document.path)
                if hasExternalChange(forPath: document.path)
                    || hasUnresolvedScratchpadConflict(forPath: document.path) {
                    onAutosaveConflict?(document.path)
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
        if let index = documents.firstIndex(where: { $0.path == path }) {
            guard !documents[index].isPreviewOnly,
                  !documents[index].isRemote,
                  !documents[index].isDirty
            else { return false }
            documents[index].text = text
            documents[index].savedText = diskText
        } else {
            var restored = EditorDocument(path: path, text: text)
            restored.savedText = diskText
            documents.append(restored)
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
        for document in documents where document.isDirty {
            guard !document.isRemote,
                  !document.isPreviewOnly,
                  document.path.hasPrefix("/")
            else {
                failed.append(document.path)
                continue
            }
            if !saveDocument(forPath: document.path) {
                failed.append(document.path)
            }
        }
        return failed
    }

    /// Dirty local documents the unsaved-changes policy counts
    /// under `workspaceURL` (nil = anywhere) — issue #43.
    public func dirtyDocuments(under workspaceURL: URL?) -> [EditorDocument] {
        UnsavedChangesPolicy.dirtyLocalDocuments(documents, under: workspaceURL)
    }

    // MARK: - File-browser operations on open documents (issue #43)

    /// Documents pointing at `path` or inside the folder at `path`
    /// (local documents only — a remote host path that happens to
    /// spell the same string is a different file).
    public func documents(atOrUnder path: String) -> [EditorDocument] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return documents.filter {
            !$0.isRemote && ($0.path == path || $0.path.hasPrefix(prefix))
        }
    }

    /// Re-points an open document at its renamed path, preserving
    /// buffer text and dirty state. Selection and Vim-alternate
    /// follow the rename. Returns false when the document is
    /// missing, remote, or the new path is already open.
    @discardableResult
    public func renameDocument(from oldPath: String, to newPath: String) -> Bool {
        guard let index = documents.firstIndex(where: { $0.path == oldPath }),
              !documents[index].isRemote,
              document(forPath: newPath) == nil
        else { return false }
        documents[index].path = newPath
        if selectedFileID == oldPath { selectedFileID = newPath }
        if previousFileID == oldPath { previousFileID = newPath }
        // Recovery entries are keyed by path (issue #50): the old
        // key is obsolete, a dirty buffer re-keys on next write.
        discardRecovery(forPath: oldPath)
        cancelAutosave(forPath: oldPath)
        if documents[index].isDirty {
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
        for index in documents.indices {
            let path = documents[index].path
            guard !documents[index].isRemote, path.hasPrefix(oldPrefix) else { continue }
            let newPath = newPrefix + String(path.dropFirst(oldPrefix.count))
            guard document(forPath: newPath) == nil else { continue }
            documents[index].path = newPath
            discardRecovery(forPath: path)
            cancelAutosave(forPath: path)
            if documents[index].isDirty {
                scheduleRecoveryWrite(forPath: newPath)
                scheduleAutosave(forPath: newPath)
            }
            moved += 1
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
        func isAffected(_ document: EditorDocument) -> Bool {
            !document.isRemote && (document.path == path || document.path.hasPrefix(prefix))
        }
        let removedPaths = documents.filter(isAffected).map(\.path)
        guard !removedPaths.isEmpty else { return [] }
        let selectedIndex = selectedDocumentIndex
        let selectedRemoved = selectedFileID.map(removedPaths.contains) ?? false
        documents.removeAll(where: isAffected)
        for removedPath in removedPaths {
            discardRecovery(forPath: removedPath)
            cancelAutosave(forPath: removedPath)
        }
        if let previous = previousFileID, removedPaths.contains(previous) {
            self.previousFileID = nil
        }
        if selectedRemoved {
            if documents.isEmpty {
                selectedFileID = nil
            } else if let selectedIndex {
                selectedFileID = documents[min(selectedIndex, documents.count - 1)].id
            } else {
                selectedFileID = documents.first?.id
            }
        }
        return removedPaths
    }

    /// Saves any document, routing remote ones through
    /// `remoteTextSaver` (the host) and local ones through the
    /// synchronous disk write above (issue #24). Clears the dirty flag
    /// only on success. Returns false when there is no such document,
    /// it is preview-only, or the write failed.
    @discardableResult
    public func saveDocumentAsync(forPath path: String) async -> Bool {
        guard let index = documents.firstIndex(where: { $0.path == path }) else {
            return false
        }
        guard documents[index].isRemote else {
            return saveDocument(forPath: path)
        }
        guard !documents[index].isPreviewOnly, let saver = remoteTextSaver else {
            return false
        }
        let text = documents[index].text
        guard await saver(path, text) else { return false }
        // The buffer may have changed while the write was in flight;
        // only re-baseline dirty state when what landed is still
        // what's shown.
        if let current = documents.firstIndex(where: { $0.path == path }),
           documents[current].text == text {
            documents[current].savedText = text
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
        guard let index = documents.firstIndex(where: { $0.path == path }),
              documents[index].isRemote,
              !documents[index].isPreviewOnly,
              let saver = remoteTextSaver
        else { return false }
        return await saver(targetPath, documents[index].text)
    }

    public func restorationState(layoutMode: AdaptiveLayoutMode? = nil) -> EditorSceneRestorationState {
        var dirtyTexts: [String: String] = [:]
        // Preview excerpts are never edits worth restoring (and would
        // bloat scene storage); unsaved full-text edits still restore.
        // Remote documents restore neither path nor text (issue #24):
        // their bytes live on a host, and a relaunched scene must not
        // resurrect them as empty local files.
        for document in documents where document.isDirty && document.holdsFullText && !document.isRemote {
            dirtyTexts[document.path] = document.text
        }
        return EditorSceneRestorationState(
            selectedFilePath: selectedFileID,
            openFilePaths: documents.filter { !$0.isRemote }.map(\.path),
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
        for path in restoration.openFilePaths where document(forPath: path) == nil {
            if let carriedText = restoration.documentTexts[path] {
                // Carried text is an unsaved edit (issue #50): no
                // saved baseline, so it comes back dirty even
                // though the initial text equals it.
                var restored = EditorDocument(path: path, text: carriedText)
                restored.savedText = nil
                documents.append(restored)
            } else if let loaded = restoredCleanDocument(atPath: path) {
                // Clean documents carry no text in restoration
                // state, so reload from disk (issue #106): an
                // empty placeholder would read clean with no disk
                // fingerprint, and typing + autosave would then
                // overwrite the real file.
                documents.append(loaded)
            } else {
                // Missing or unreadable since the state was saved:
                // keep the empty placeholder tab.
                documents.append(EditorDocument(path: path, text: ""))
            }
        }
        for (path, text) in restoration.documentTexts {
            if let imported = document(forPath: path) {
                updateText(text, forPath: path)
                _ = imported
            } else {
                documents.append(EditorDocument(path: path, text: text, isDirty: true))
            }
        }
        if let selected = restoration.selectedFilePath, document(forPath: selected) != nil {
            selectedFileID = selected
        }
        sidebarVisible = restoration.sidebarVisible
        cursorLine = restoration.cursorLine
        cursorColumn = restoration.cursorColumn
    }

    // MARK: - Per-scene persistence (`UserDefaults`, keyed by scene)

    public static func persistenceKey(scenePersistentIdentifier: String) -> String {
        "kestrel.editorScene.\(scenePersistentIdentifier)"
    }

    public func saveRestoration(to defaults: UserDefaults, key: String, layoutMode: AdaptiveLayoutMode? = nil) {
        guard let data = try? restorationState(layoutMode: layoutMode).encoded() else { return }
        defaults.set(data, forKey: key)
    }

    public static func loadRestoration(from defaults: UserDefaults, key: String) -> EditorSceneRestorationState? {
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

    public static func restorationState(from activity: NSUserActivity?) -> EditorSceneRestorationState? {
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
