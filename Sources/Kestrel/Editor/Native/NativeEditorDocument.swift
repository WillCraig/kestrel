import CoreText
import Foundation
import KestrelBuffer
import KestrelEditor
import KestrelSyntax
import KestrelTheme

/// U1a/U1b single-document authority facade (architecture §6.7, cutover
/// plan Stage U1 §2.3).
///
/// One `KestrelEditor.Editor` is the sole owner of a document's text,
/// selections, undo tree, saved baseline, pending async-save capture,
/// folds, syntax highlights and IME composition. This class owns exactly
/// one such editor per document and exposes projections/wrappers over it;
/// it never stores a second document string or a separate fold/undo
/// authority. U1b2 adopts it as the window model registry authority;
/// the MetalEditorView input/view cutover to it remains U1c.
///
/// Concurrency: the document facade is `@MainActor`-confined. All shell
/// metadata, change callbacks and calls into the single engine authority
/// happen on the main actor; `KestrelEditor.Editor` itself remains
/// unannotated and is not changed here. `snapshot()` and `bufferBytes()`
/// are main-actor calls too: `Buffer` is a non-Sendable value type whose
/// copy-on-write snapshots share `RopeStorage`, so keep `Buffer` snapshots
/// on the main actor or copy out a Sendable value (for example `text` or
/// `[UInt8]`) before handing work to a background actor.
///
/// `text` is computed from the live engine buffer and every mutation
/// must go through this wrapper (or the exposed engine for transitional
/// adapters such as the frame builder) so dirty tracking, folds and undo
/// stay coherent.
@MainActor
public final class NativeEditorDocument {
    /// Initial saved-baseline semantics matching the shell
    /// `EditorDocument` contract:
    /// - `currentText`: clean; the initial text is the saved baseline.
    /// - `absent`: no saved baseline (imported/restored carried text), so
    ///   the document always reads dirty until `markSaved()` or adoption.
    /// - `savedText`: an explicit baseline that may differ from the live
    ///   text (clean when equal, dirty when different).
    public enum SavedBaseline: Equatable {
        case currentText
        case absent
        case savedText(String)
    }

    /// Shell-only metadata mirroring `EditorDocument`'s non-text fields.
    /// It never stores document text; `baseline` is the reload policy
    /// consumed by `reloadFromBuffer(_:metadata:)` after the engine reseed
    /// and is not retained as a second text copy.
    public struct DocumentMetadata: Equatable {
        public var origin: DocumentOrigin
        public var fileBytes: UInt64
        public var degradation: LargeFileDegradation
        public var largeFileAssessment: LargeFileAssessment?
        public var holdsFullText: Bool
        public var diskFingerprint: DiskFingerprint?
        /// Baseline policy for `reloadFromBuffer(_:metadata:)`:
        /// - `.currentText`: loaded/disk text becomes the clean baseline
        ///   (clean open/reload/restore and recovery with readable disk when
        ///   the buffer itself is the disk text).
        /// - `.absent`: clear baseline after reseed (carried-text dirty
        ///   documents and recovery with missing/unreadable disk).
        /// - `.savedText(diskText)`: adopt the readable disk text as
        ///   baseline (recovery restoring a dirty payload against disk).
        public var baseline: SavedBaseline

        public init(
            origin: DocumentOrigin = .local,
            fileBytes: UInt64 = 0,
            degradation: LargeFileDegradation = .none,
            largeFileAssessment: LargeFileAssessment? = nil,
            holdsFullText: Bool = true,
            diskFingerprint: DiskFingerprint? = nil,
            baseline: SavedBaseline = .currentText
        ) {
            self.origin = origin
            self.fileBytes = fileBytes
            self.degradation = degradation
            self.largeFileAssessment = largeFileAssessment
            self.holdsFullText = holdsFullText
            self.diskFingerprint = diskFingerprint
            self.baseline = baseline
        }
    }

    /// Compact coalescible change projection for host/chrome. It carries
    /// identity/path, buffer epoch + version, fold version, dirty state,
    /// primary scalar selection and 1-based caret line/column only — never
    /// document text.
    ///
    /// `bufferEpoch` is the reload-safe half of the buffer identity:
    /// `bufferVersion` comes from `engine.buffer.version`, which restarts at
    /// 0 for a fresh reseeded `Buffer`, while `engine.bufferEpoch` advances
    /// on every `reloadFromBuffer`. Caches keyed on `Change` must treat
    /// `(bufferEpoch, bufferVersion)` as the buffer identity (or simply
    /// compare `Change` values); keying on `bufferVersion` alone misses an
    /// untouched-document reload whose fresh buffer starts at version 0.
    public struct Change: Equatable {
        public var id: String
        public var path: String
        public var bufferEpoch: UInt64
        public var bufferVersion: UInt64
        public var foldVersion: UInt64
        public var isDirty: Bool
        public var selectedRange: Range<Int>
        public var caretLine: Int
        public var caretColumn: Int

        public init(
            id: String,
            path: String,
            bufferEpoch: UInt64,
            bufferVersion: UInt64,
            foldVersion: UInt64,
            isDirty: Bool,
            selectedRange: Range<Int>,
            caretLine: Int,
            caretColumn: Int
        ) {
            self.id = id
            self.path = path
            self.bufferEpoch = bufferEpoch
            self.bufferVersion = bufferVersion
            self.foldVersion = foldVersion
            self.isDirty = isDirty
            self.selectedRange = selectedRange
            self.caretLine = caretLine
            self.caretColumn = caretColumn
        }
    }

    /// Stable tab/document identity. Initialized from `path`, or a generated
    /// untitled id when `path` is empty; `rename(to:)` never changes it.
    public let id: String

    /// Current path. Mutated only through the explicit `rename(to:)` API;
    /// rename preserves id, dirty state and saved baseline.
    public private(set) var path: String

    // MARK: - Shell-only metadata (mirrors EditorDocument)

    /// Backing store for this document: local by default, or remote host.
    public var origin: DocumentOrigin
    /// Size of the backing file in bytes, or 0 when there is no backing file.
    public var fileBytes: UInt64
    /// Degradation tier from the last large-file assessment.
    public var degradation: LargeFileDegradation
    /// Assessment made when the file was loaded or last re-evaluated.
    public var largeFileAssessment: LargeFileAssessment?
    /// Whether the live buffer holds the file's complete contents.
    public var holdsFullText: Bool
    /// On-disk identity captured at load/last successful save.
    public var diskFingerprint: DiskFingerprint?

    /// Read-only preview: preview tier without the full text. A document
    /// demoted while holding unsaved edits keeps full text and stays editable.
    public var isPreviewOnly: Bool {
        degradation == .previewOnly && !holdsFullText
    }

    /// Whether this document lives on a remote host.
    public var isRemote: Bool { origin.isRemote }

    /// Compact change emitter. Invoked synchronously after mutating,
    /// selection, fold, save, baseline and reload operations that can alter
    /// the projected `Change`; hosts coalesce callbacks to display-link
    /// cadence. No full text payload is ever passed on the per-keystroke
    /// path. Emission is strictly Change-field-only: operations that mutate
    /// only unprojected state (pending save capture, undo grouping, syntax
    /// highlights, or a refused stale `markSaved`) do not emit because no
    /// `Change` field changed.
    public var onChange: ((Change) -> Void)?

    /// Additional view/observer hooks that coexist with the host's
    /// `onChange` callback (the window model owns `onChange`; the live
    /// editor view registers through addChangeObserver rather than
    /// overwriting it). Observers are invoked synchronously on the
    /// main actor after `onChange`, in registration order, with the
    /// same compact Change projection and never document text.
    public typealias ChangeObserver = @MainActor (Change) -> Void
    private var changeObservers: [(id: UUID, observer: ChangeObserver)] = []
    private var beforeChangeHandlers: [(id: UUID, handler: @MainActor () -> Void)] = []
    private var isNotifyingChange = false
    private var pendingChangeNotification = false

    @discardableResult
    public func addChangeObserver(_ observer: @escaping ChangeObserver) -> UUID {
        let id = UUID()
        changeObservers.append((id, observer))
        return id
    }

    public func removeChangeObserver(_ id: UUID) {
        changeObservers.removeAll { $0.id == id }
    }

    /// View-internal pre-notification hook run after an engine mutation
    /// and before the Change projection is built/delivered. The live
    /// editor view uses it to install syntax folds silently so every
    /// observer (including the model's `onChange`) sees the final
    /// buffer/fold state in one coalesced Change.
    @discardableResult
    func addBeforeChangeHandler(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        beforeChangeHandlers.append((id, handler))
        return id
    }

    func removeBeforeChangeHandler(_ id: UUID) {
        beforeChangeHandlers.removeAll { $0.id == id }
    }

    /// Current compact document projection (identity/path/versions/
    /// dirty/selection/1-based caret line-column, never text). Used by
    /// host/view bridges that emit a fresh projection after a local
    /// view mutation or attach/switch.
    public func currentChange() -> Change {
        makeChange()
    }

    private let engine: KestrelEditor.Editor

    /// The single engine authority owned by this document. Exposed
    /// read-only for transitional adapters and layout/frame projections.
    public var editor: KestrelEditor.Editor { engine }

    // MARK: - Initialization

    public init(
        path: String,
        text: String,
        baseline: SavedBaseline,
        config: EditorConfig = .default,
        origin: DocumentOrigin = .local,
        fileBytes: UInt64 = 0,
        degradation: LargeFileDegradation = .none,
        largeFileAssessment: LargeFileAssessment? = nil,
        holdsFullText: Bool = true,
        diskFingerprint: DiskFingerprint? = nil,
        id: String? = nil
    ) {
        self.id = id ?? (path.isEmpty ? "untitled-\(UUID().uuidString.lowercased())" : path)
        self.path = path
        self.origin = origin
        self.fileBytes = fileBytes
        self.degradation = degradation
        self.largeFileAssessment = largeFileAssessment
        self.holdsFullText = holdsFullText
        self.diskFingerprint = diskFingerprint
        let editor = KestrelEditor.Editor(buffer: Buffer.fromText(text), config: config)
        switch baseline {
        case .currentText:
            break
        case .absent:
            editor.clearSavedBaseline()
        case .savedText(let saved):
            if saved != text {
                // `adoptSavedBaseline(text:)` is total today (always true);
                // keep explicit failure handling so a future rejecting
                // implementation leaves an honest dirty/absent baseline
                // instead of silently treating the initial text as saved.
                if !editor.adoptSavedBaseline(text: saved) {
                    editor.clearSavedBaseline()
                }
            }
        }
        self.engine = editor
    }

    /// Compatibility initializer with the shell `EditorDocument` rules:
    /// an explicit `savedText` wins; otherwise `isDirty == true` maps to
    /// an absent baseline and `isDirty == false` to the initial text.
    public convenience init(
        path: String,
        text: String,
        isDirty: Bool = false,
        savedText: String? = nil,
        config: EditorConfig = .default,
        origin: DocumentOrigin = .local,
        fileBytes: UInt64 = 0,
        degradation: LargeFileDegradation = .none,
        largeFileAssessment: LargeFileAssessment? = nil,
        holdsFullText: Bool = true,
        diskFingerprint: DiskFingerprint? = nil,
        id: String? = nil
    ) {
        if let savedText {
            self.init(
                path: path, text: text, baseline: .savedText(savedText), config: config,
                origin: origin, fileBytes: fileBytes, degradation: degradation,
                largeFileAssessment: largeFileAssessment, holdsFullText: holdsFullText,
                diskFingerprint: diskFingerprint, id: id)
        } else if isDirty {
            self.init(
                path: path, text: text, baseline: .absent, config: config,
                origin: origin, fileBytes: fileBytes, degradation: degradation,
                largeFileAssessment: largeFileAssessment, holdsFullText: holdsFullText,
                diskFingerprint: diskFingerprint, id: id)
        } else {
            self.init(
                path: path, text: text, baseline: .currentText, config: config,
                origin: origin, fileBytes: fileBytes, degradation: degradation,
                largeFileAssessment: largeFileAssessment, holdsFullText: holdsFullText,
                diskFingerprint: diskFingerprint, id: id)
        }
    }

    // MARK: - Identity and metadata updates

    /// Re-points this document at a renamed path. `id` stays stable, and
    /// dirty/baseline state and shell metadata are preserved. Emits a
    /// `Change` carrying the new `path`.
    public func rename(to newPath: String) {
        guard newPath != path else { return }
        path = newPath
        notifyChange()
    }

    /// Replaces the editor buffer via the engine's single reseed path
    /// (clearing undo, folds, highlights, wrap state and active composition),
    /// updates shell metadata, then applies the reload baseline policy:
    /// - `.currentText`: the loaded buffer is the clean saved baseline;
    /// - `.absent`: baseline is cleared after reseed (carried-text dirty /
    ///   recovery with missing disk stays dirty against disk);
    /// - `.savedText(diskText)`: readable disk text is adopted as baseline
    ///   (recovered dirty payload against disk).
    ///
    /// Returns false only when `.savedText` baseline adoption fails; in that
    /// case the baseline is explicitly cleared (so the document stays dirty)
    /// and metadata is still applied. `.currentText` and `.absent` return
    /// true once their policy is applied. `engine.reseed`'s Bool is a
    /// text-changed signal, not success/failure; reseed itself is total.
    ///
    /// Pending async-save captures survive reseed per the engine #723
    /// contract; callers use `discardPendingSave()` on synchronous save
    /// paths. Identity, path and pending capture are not otherwise altered.
    @discardableResult
    public func reloadFromBuffer(_ buffer: Buffer, metadata: DocumentMetadata) -> Bool {
        _ = engine.reseed(buffer)
        applyShellMetadata(metadata)
        let baselineApplied: Bool
        switch metadata.baseline {
        case .currentText:
            baselineApplied = engine.savedBaselinePresent
        case .absent:
            engine.clearSavedBaseline()
            baselineApplied = !engine.savedBaselinePresent
        case .savedText(let saved):
            if engine.adoptSavedBaseline(text: saved) {
                baselineApplied = true
            } else {
                engine.clearSavedBaseline()
                baselineApplied = false
            }
        }
        notifyChange()
        return baselineApplied
    }

    private func applyShellMetadata(_ metadata: DocumentMetadata) {
        origin = metadata.origin
        fileBytes = metadata.fileBytes
        degradation = metadata.degradation
        largeFileAssessment = metadata.largeFileAssessment
        holdsFullText = metadata.holdsFullText
        diskFingerprint = metadata.diskFingerprint
    }

    // MARK: - Change projection

    private func makeChange() -> Change {
        let head = primarySelection?.head ?? 0
        let position = caretLineAndColumn(forCharIndex: head)
        return Change(
            id: id,
            path: path,
            bufferEpoch: engine.bufferEpoch,
            bufferVersion: engine.buffer.version,
            foldVersion: engine.foldState.version,
            isDirty: isDirty,
            selectedRange: primarySelectionRange ?? 0..<0,
            caretLine: position.line,
            caretColumn: position.column)
    }

    /// 1-based logical line and unexpanded **Character** (grapheme
    /// cluster) column for the status/Change projection, matching the live
    /// view/accessibility column contract. Scalar offsets on a CRLF
    /// terminator clamp to the line's content end rather than counting the
    /// terminator as columns; offsets inside a multi-scalar cluster snap to
    /// the cluster start. Computes the content bound from the line's scalar
    /// range and materializes only the caret's line (never the full
    /// document String).
    private func caretLineAndColumn(forCharIndex charIndex: Int) -> (line: Int, column: Int) {
        let buffer = engine.buffer
        let clamped = max(0, min(charIndex, buffer.lenChars))
        let lineIndex = buffer.lineOfChar(clamped)
        let lineRange = buffer.lineRangeChar(lineIndex)
        var contentEnd = lineRange.upperBound
        if contentEnd > lineRange.lowerBound {
            let last = buffer.slice((contentEnd - 1)..<contentEnd)
            if last == "\n" {
                contentEnd -= 1
                if contentEnd > lineRange.lowerBound,
                   buffer.slice((contentEnd - 1)..<contentEnd) == "\r" {
                    contentEnd -= 1
                }
            } else if last == "\r" {
                contentEnd -= 1
            }
        }
        let contentScalars = max(0, contentEnd - lineRange.lowerBound)
        let offsetScalar = max(0, min(clamped - lineRange.lowerBound, contentScalars))
        guard offsetScalar > 0, let line = engine.line(at: lineIndex) else {
            return (lineIndex + 1, 1)
        }
        var consumed = 0
        var column = 0
        for character in line.text {
            let scalarCount = character.unicodeScalars.count
            if consumed + scalarCount > offsetScalar { break }
            consumed += scalarCount
            column += 1
            if consumed == offsetScalar { break }
        }
        return (lineIndex + 1, column + 1)
    }

    /// Notifies observers after a bridge (`EditorVimSession`) mutates
    /// the exposed `Editor` directly instead of going through a document
    /// wrapper method. The Editor remains the single text/selection/undo
    /// authority; this only runs fold sync, cache invalidation and the
    /// coalesced `Change` projection.
    func notifyDirectEngineMutation() {
        notifyChange()
    }

    private func notifyChange() {
        if isNotifyingChange {
            pendingChangeNotification = true
            return
        }
        isNotifyingChange = true
        defer { isNotifyingChange = false }
        repeat {
            pendingChangeNotification = false
            let handlers = beforeChangeHandlers
            for entry in handlers
            where beforeChangeHandlers.contains(where: { $0.id == entry.id }) {
                entry.handler()
            }
            // Recompute per delivery: an earlier callback may have
            // mutated the document reentrantly; later observers must
            // receive the current projection, not a stale snapshot.
            onChange?(makeChange())
            let observers = changeObservers
            for entry in observers
            where changeObservers.contains(where: { $0.id == entry.id }) {
                entry.observer(makeChange())
            }
        } while pendingChangeNotification
    }

    // MARK: - Text projection

    /// Live document text, computed from the engine buffer. Never a
    /// stored second copy; callers must treat the returned `String` as
    /// an immutable value snapshot.
    public var text: String { engine.buffer.text }

    public var charCount: Int { engine.buffer.lenChars }
    public var utf16Count: Int { engine.buffer.lenUTF16 }
    public var lineCount: Int { engine.buffer.lineCount }

    /// Independent value snapshot of the engine buffer. Main-actor-isolated
    /// and non-Sendable (copy-on-write `RopeStorage`): keep consumption on
    /// the main actor or copy out a Sendable value before crossing actors.
    public func snapshot() -> Buffer { engine.snapshot() }

    /// Serialized buffer bytes in the buffer's loaded encoding/BOM, copied
    /// out on the main actor.
    public func bufferBytes() -> [UInt8] { engine.buffer.toBytes() }

    // MARK: - Selection and UTF-16 mapping

    public var selections: SelectionSet { engine.selections }
    public var primarySelection: Selection? { engine.selections.asSlice.first }

    public var primarySelectionRange: Range<Int>? {
        guard let selection = primarySelection else { return nil }
        return selection.start..<selection.end
    }

    /// UTF-16 offset for an engine scalar/char offset (clamped).
    public func utf16Offset(forCharIndex charIndex: Int) -> Int {
        engine.buffer.charToUTF16(charIndex)
    }

    /// Engine scalar/char offset for a UTF-16 offset (clamped; offsets
    /// inside a surrogate pair snap to the scalar's start).
    public func charIndex(forUTF16Offset offset: Int) -> Int {
        engine.buffer.utf16ToChar(offset)
    }

    public func charRange(forUTF16Range range: Range<Int>) -> Range<Int> {
        charIndex(forUTF16Offset: range.lowerBound)..<charIndex(forUTF16Offset: range.upperBound)
    }

    public func utf16Range(forCharRange range: Range<Int>) -> Range<Int> {
        utf16Offset(forCharIndex: range.lowerBound)..<utf16Offset(forCharIndex: range.upperBound)
    }

    /// Selection range of the primary selection in UTF-16 units.
    public var primarySelectionUTF16Range: Range<Int>? {
        guard let range = primarySelectionRange else { return nil }
        return utf16Range(forCharRange: range)
    }

    @discardableResult
    public func setSelections(_ selections: SelectionSet) throws -> HandleOutcome {
        let outcome = try engine.handle(.setSelections(selections))
        notifyChange()
        return outcome
    }

    @discardableResult
    public func setSelection(anchor: Int, head: Int) throws -> HandleOutcome {
        try setSelections(SelectionSet([Selection(anchor: anchor, head: head)]))
    }

    @discardableResult
    public func setCursor(at charIndex: Int) throws -> HandleOutcome {
        try setSelection(anchor: charIndex, head: charIndex)
    }

    @discardableResult
    public func setSelections(utf16Ranges: [Range<Int>]) throws -> HandleOutcome {
        let selections = utf16Ranges.map { range in
            Selection(
                anchor: charIndex(forUTF16Offset: range.lowerBound),
                head: charIndex(forUTF16Offset: range.upperBound))
        }
        return try setSelections(SelectionSet(selections))
    }

    @discardableResult
    public func move(_ motion: Motion) throws -> HandleOutcome {
        let outcome = try engine.handle(.move(motion))
        notifyChange()
        return outcome
    }

    // MARK: - Editing and undo

    @discardableResult
    public func handle(_ command: KestrelEditor.EditorCommand) throws -> HandleOutcome {
        let outcome = try engine.handle(command)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func insertText(_ text: String) throws -> HandleOutcome {
        let outcome = try engine.handle(.insertText(text))
        notifyChange()
        return outcome
    }

    @discardableResult
    public func paste(_ text: String) throws -> HandleOutcome {
        let outcome = try engine.handle(.paste(text))
        notifyChange()
        return outcome
    }

    @discardableResult
    public func backspace() throws -> HandleOutcome {
        let outcome = try engine.handle(.backspace)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func deleteForward() throws -> HandleOutcome {
        let outcome = try engine.handle(.deleteForward)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func insertNewline() throws -> HandleOutcome {
        let outcome = try engine.handle(.insertNewline)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func replaceRange(
        _ range: Range<Int>,
        with text: String,
        selectionsAfter: SelectionSet,
        groupableTyping: Bool = false
    ) throws -> HandleOutcome {
        let outcome = try engine.applyReplaceRange(
            range, text, selectionsAfter: selectionsAfter, groupableTyping: groupableTyping)
        notifyChange()
        return outcome
    }

    /// Replaces a scalar range with `text` and places a collapsed caret
    /// after the insertion (additive convenience for host call sites).
    @discardableResult
    public func replaceRange(
        _ range: Range<Int>, with text: String, groupableTyping: Bool = false
    ) throws -> HandleOutcome {
        let len = engine.buffer.lenChars
        let rawLower = max(0, min(min(range.lowerBound, range.upperBound), len))
        let rawUpper = max(rawLower, min(max(range.lowerBound, range.upperBound), len))
        let caret = rawLower + text.unicodeScalars.count
        let selection = SelectionSet([Selection(anchor: caret, head: caret)])
        return try replaceRange(
            rawLower..<rawUpper, with: text,
            selectionsAfter: selection, groupableTyping: groupableTyping)
    }

    @discardableResult
    public func replaceHunks(
        _ hunks: [Edit],
        selectionsAfter: SelectionSet,
        groupableTyping: Bool = false
    ) throws -> HandleOutcome {
        let outcome = try engine.applyReplaceHunks(
            hunks, selectionsAfter: selectionsAfter, groupableTyping: groupableTyping)
        notifyChange()
        return outcome
    }

    /// Transitional full-text replacement for the current SwiftUI host:
    /// `MetalEditorView` (via `MetalEditorRepresentable`) still reports
    /// whole-text edits through `EditorWindowModel.updateText`. This routes
    /// the replacement through the single engine authority as one replace
    /// transaction so undo/dirty/baseline state stay coherent without a
    /// second stored string. Existing selections are clamped into the new
    /// text unless the caller supplies explicit selections. Per-keystroke
    /// command routing replaces this path in U1c.
    ///
    /// U1c cost gate: each non-no-op call records a full old/new replace
    /// transaction in the undo tree, so a whole-text typing burst retains
    /// full-buffer undo payloads (and large-file callers should not treat
    /// this bridge as memory-efficient). The window model additionally
    /// reuses unchanged projected text per document so a typed edit only
    /// materializes the edited document's text.
    ///
    /// No-op text (`newText == text`) still applies explicit
    /// `selectionsAfter` and commits an active composition, emitting a
    /// `Change` whenever either alters projected state.
    @discardableResult
    public func setText(
        _ newText: String,
        selectionsAfter: SelectionSet? = nil
    ) throws -> HandleOutcome {
        guard newText != text else {
            let beforeSelections = engine.selections
            let wasComposing = engine.isComposingMarkedText
            // An empty replace commits any active composition (same edit
            // boundary as a real replacement) and applies/clamps the
            // requested selection without recording an undo transaction.
            let outcome = try engine.applyReplaceRange(
                0..<0, "",
                selectionsAfter: selectionsAfter ?? engine.selections,
                groupableTyping: false)
            if engine.selections != beforeSelections || wasComposing {
                notifyChange()
            }
            return outcome
        }
        let after: SelectionSet
        if let selectionsAfter {
            after = selectionsAfter
        } else {
            let count = newText.unicodeScalars.count
            let clamped = engine.selections.asSlice.map { selection in
                Selection(
                    anchor: min(max(0, selection.anchor), count),
                    head: min(max(0, selection.head), count))
            }
            after = SelectionSet(clamped.isEmpty ? [.cursor(count)] : clamped)
        }
        let outcome = try engine.applyReplaceRange(
            0..<engine.buffer.lenChars, newText,
            selectionsAfter: after, groupableTyping: false)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func undo() throws -> HandleOutcome {
        let outcome = try engine.handle(.undo)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func redo() throws -> HandleOutcome {
        let outcome = try engine.handle(.redo)
        notifyChange()
        return outcome
    }

    public var canUndo: Bool { engine.canUndo }
    public var canRedo: Bool { engine.canRedo }
    public var undoTree: EditorUndoTree { engine.undoTree }

    @discardableResult
    public func flushUndoGroup() -> NodeId? {
        engine.flushUndoGroup()
    }

    // MARK: - Save, dirty, baseline and external-change state

    public var isDirty: Bool { engine.isDirty }
    public var hasSavedBaseline: Bool { engine.savedBaselinePresent }
    public var savedBaselineFingerprint: SavedFingerprint? { engine.savedBaselineFingerprint }
    public var hasPendingSaveCapture: Bool { engine.hasPendingSaveCapture }

    public func currentFingerprint() -> SavedFingerprint {
        engine.currentFingerprint()
    }

    @discardableResult
    public func captureSaveBytes() -> [UInt8] {
        engine.captureSaveBytes()
    }

    /// Marks the live content saved and updates `diskFingerprint` (and
    /// `fileBytes` from its size) only when the engine actually adopted the
    /// live buffer. A stale async-save capture (#642/#723) leaves the engine
    /// dirty and the pending capture intact; in that case this returns false
    /// without touching metadata. The engine may still have committed an
    /// active composition or flushed a typing group, but none of the
    /// projected `Change` fields change, so `onChange` does not fire on a
    /// refused stale mark (emission is strictly Change-field-only).
    @discardableResult
    public func markSaved(diskFingerprint: DiskFingerprint?) -> Bool {
        let pendingBefore = engine.hasPendingSaveCapture
        engine.markSaved()
        let adopted = !(pendingBefore && engine.hasPendingSaveCapture)
        guard adopted else { return false }
        self.diskFingerprint = diskFingerprint
        if let diskFingerprint {
            fileBytes = diskFingerprint.sizeBytes
        }
        notifyChange()
        return true
    }

    /// Preserves the existing `diskFingerprint` metadata while re-baselining.
    public func markSaved() {
        _ = markSaved(diskFingerprint: diskFingerprint)
    }

    public func discardPendingSave() {
        engine.discardPendingSave()
    }

    public func clearSavedBaseline() {
        engine.clearSavedBaseline()
        notifyChange()
    }

    @discardableResult
    public func adoptSavedBaseline(text: String) -> Bool {
        let adopted = engine.adoptSavedBaseline(text: text)
        if adopted { notifyChange() }
        return adopted
    }

    @discardableResult
    public func adoptSavedBaseline(bytes: [UInt8]) -> Bool {
        let adopted = engine.adoptSavedBaseline(bytes: bytes)
        if adopted { notifyChange() }
        return adopted
    }

    /// Classifies the document's backing bytes against its saved baseline
    /// and live buffer (replacing the shell `ExternalChangeClassifier`/
    /// `ExternalChangePlanner` split for U1b).
    ///
    /// Parity decision: the shell's no-baseline full-text path decodes disk
    /// bytes as strict UTF-8 and maps decode failure to `.conflict`
    /// (`EditorWindowModel.externalChangeVerdict`), whereas the engine's
    /// `Editor.checkExternalChange` decodes with BOM-aware, lossy
    /// `Buffer.load`. With a saved baseline this facade delegates to the
    /// engine exactly as `ExternalChangeClassifier` does (identical truth
    /// table, including BOM/encoding sniffing). With no baseline it mirrors
    /// the shell strict UTF-8 truth table: disk missing -> `.deleted`,
    /// strict decode failure -> `.conflict`, decoded text equal to live ->
    /// `.unchanged`, otherwise `.conflict`. The residual difference is
    /// direct engine calls without a baseline, which remain lossy/BOM-aware.
    public func checkExternalChange(diskBytes: [UInt8]?) -> ExternalChangeVerdict {
        guard let diskBytes else { return .deleted }
        if !engine.savedBaselinePresent {
            guard let diskText = String(data: Data(diskBytes), encoding: .utf8) else {
                return .conflict
            }
            return diskText == text ? .unchanged : .conflict
        }
        switch engine.checkExternalChange(diskBytes: diskBytes) {
        case .unchanged: return .unchanged
        case .externalOnly: return .externalOnly
        case .localOnly: return .localOnly
        case .conflict: return .conflict
        case .deleted: return .deleted
        }
    }

    // MARK: - Folds and display rows

    public var foldState: FoldState { engine.foldState }
    public var foldRanges: [InstalledFold] { engine.foldRanges }
    public var foldVersion: UInt64 { engine.foldState.version }

    /// Applies a typed fold action; returns whether the fold state/version
    /// changed (mirrors `EditorFoldController.applyFoldAction`).
    @discardableResult
    public func applyFoldAction(
        _ action: FoldAction, line: Int, count: Int? = nil
    ) -> Bool {
        let before = foldVersion
        engine.applyFoldAction(action, line: line, count: count)
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    /// String-spelling convenience for shell/Vim fold actions.
    @discardableResult
    public func applyFoldAction(
        _ action: String, line: Int, count: Int? = nil
    ) -> Bool {
        guard let parsed = FoldAction(rawValue: action) else { return false }
        return applyFoldAction(parsed, line: line, count: count)
    }

    @discardableResult
    public func setFoldRanges(_ ranges: [FoldRange]) -> Bool {
        let before = foldVersion
        engine.setFoldRanges(ranges)
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    /// Installs syntax-derived fold ranges from the live view's fold
    /// coordinator without emitting a separate Change. The view's
    /// document observer runs inside an in-flight edit notification;
    /// installing folds silently keeps one coalesced host Change per
    /// edit and avoids recursive observer/model refreshes. The fold
    /// version still advances and is reflected by `currentChange()`.
    @discardableResult
    func installSyntaxFoldRangesForView(_ ranges: [FoldRange]) -> Bool {
        let before = foldVersion
        engine.setFoldRanges(ranges)
        return foldVersion != before
    }

    @discardableResult
    public func clearFoldRanges() -> Bool {
        let before = foldVersion
        engine.clearFoldRanges()
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    @discardableResult
    public func setFoldEnabled(_ enabled: Bool) -> Bool {
        let before = foldVersion
        engine.setFoldEnabled(enabled)
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    @discardableResult
    public func setFoldlevel(_ level: Int32) -> Bool {
        let before = foldVersion
        engine.setFoldlevel(level)
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    @discardableResult
    public func revealLine(_ line: Int) -> Bool {
        let before = foldVersion
        engine.revealLine(line)
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    @discardableResult
    public func adoptFoldClosedState(
        manual: [FoldKey: Bool], foldlevel: Int32, enabled: Bool
    ) -> Bool {
        let before = foldVersion
        engine.adoptFoldClosedState(manual: manual, foldlevel: foldlevel, enabled: enabled)
        let changed = foldVersion != before
        if changed { notifyChange() }
        return changed
    }

    /// Display-row projections backed by the engine's fold/wrap display
    /// map; no duplicate app-side `FoldDisplayMap` authority.
    public func displayRowCount(widthPoints: Float) -> Int {
        engine.displayRowCount(widthPoints: widthPoints)
    }

    /// Enables/disables soft wrap on the live engine buffer and emits the
    /// coalesced `Change` so attached views invalidate their layout caches
    /// and re-clamp scroll. Returns whether the setting changed.
    @discardableResult
    public func setWrapEnabled(_ enabled: Bool) -> Bool {
        guard engine.config.wrapEnabled != enabled else { return false }
        engine.setWrapEnabled(enabled)
        notifyChange()
        return true
    }

    public func logicalLineForDisplayRow(_ row: Int, widthPoints: Float) -> Int? {
        engine.logicalLineForDisplayRow(row, widthPoints: widthPoints)
    }

    public func displayRowForLogicalLine(_ line: Int, widthPoints: Float) -> Int? {
        engine.displayRowForLogicalLine(line, widthPoints: widthPoints)
    }

    // MARK: - Engine layout / geometry facade (Stage U3)

    /// Last rendered frame's engine layout context (font metrics, advance,
    /// tab width, viewport/gutter geometry). Shared by live direct frames
    /// and view interaction geometry.
    public var activeLayoutContext: EditorLayoutContext { engine.activeLayoutContext }

    public func layoutGeometry(
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> EditorLayoutGeometry {
        engine.layoutGeometry(widthPoints: widthPoints, options: options)
    }

    public func layoutGutterWidth(
        lineCount: Int? = nil,
        showGutter: Bool? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Float {
        engine.layoutGutterWidth(
            lineCount: lineCount, showGutter: showGutter, options: options)
    }

    public func textLeftInset(options: EditorLayoutOptions = .init()) -> Float {
        engine.textLeftInset(options: options)
    }

    public func line(at index: Int) -> EditorTextLine? {
        engine.line(at: index)
    }

    public func splitLines() -> [EditorTextLine] {
        engine.splitLines()
    }

    public func splitLines(in range: Range<Int>) -> [EditorTextLine] {
        engine.splitLines(in: range)
    }

    public func expandedLine(_ line: String) -> String {
        engine.expandedLine(line)
    }

    public func expandedLine(atLogicalLine line: Int) -> String? {
        engine.expandedLine(atLogicalLine: line)
    }

    public func displayColumnCount(of line: String) -> Int {
        engine.displayColumnCount(of: line)
    }

    public func lineAndDisplayColumn(forCharIndex charIndex: Int) -> (line: Int, column: Int) {
        engine.lineAndDisplayColumn(forCharIndex: charIndex)
    }

    public func lineAndCharacterColumn(forCharIndex charIndex: Int) -> (line: Int, column: Int) {
        engine.lineAndCharacterColumn(forCharIndex: charIndex)
    }

    public func charIndex(forLine displayLine: Int, displayColumn: Double) -> Int {
        engine.charIndex(forLine: displayLine, displayColumn: displayColumn)
    }

    public func charIndex(forLine displayLine: Int, characterColumn: Int) -> Int {
        engine.charIndex(forLine: displayLine, characterColumn: characterColumn)
    }

    public func charIndex(
        forDisplayRow displayRow: Int,
        displayColumn: Double,
        widthPoints: Float? = nil
    ) -> Int {
        engine.charIndex(
            forDisplayRow: displayRow, displayColumn: displayColumn,
            widthPoints: widthPoints)
    }

    public func caretRect(
        forCharIndex charIndex: Int,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> CGRect {
        engine.caretRect(
            forCharIndex: charIndex, scrollOffset: scrollOffset,
            widthPoints: widthPoints, options: options)
    }

    public func selectionRects(
        forCharRange range: Range<Int>,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> [KestrelEditor.EditorSelectionRect] {
        engine.selectionRects(
            forCharRange: range, scrollOffset: scrollOffset,
            widthPoints: widthPoints, options: options)
    }

    public func firstRect(
        forCharRange range: Range<Int>,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> CGRect {
        engine.firstRect(
            forCharRange: range, scrollOffset: scrollOffset,
            widthPoints: widthPoints, options: options)
    }

    public func contentSize(
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> CGSize {
        engine.contentSize(widthPoints: widthPoints, options: options)
    }

    public func visibleDisplayRows(
        scrollOffsetY: Float,
        viewportHeight: Float,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Range<Int> {
        engine.visibleDisplayRows(
            scrollOffsetY: scrollOffsetY, viewportHeight: viewportHeight,
            widthPoints: widthPoints, options: options)
    }

    public func visibleLogicalLines(
        scrollOffsetY: Float,
        viewportHeight: Float,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Range<Int> {
        engine.visibleLogicalLines(
            scrollOffsetY: scrollOffsetY, viewportHeight: viewportHeight,
            widthPoints: widthPoints, options: options)
    }

    public func logicalLines(
        inDisplayRows range: Range<Int>,
        widthPoints: Float? = nil
    ) -> [Int] {
        engine.logicalLines(inDisplayRows: range, widthPoints: widthPoints)
    }

    public func hitTest(
        _ point: CGPoint,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> EditorHitTest {
        engine.hitTest(
            point, scrollOffset: scrollOffset,
            widthPoints: widthPoints, options: options)
    }

    public func charIndex(
        forPoint point: CGPoint,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> Int {
        engine.charIndex(
            forPoint: point, scrollOffset: scrollOffset,
            widthPoints: widthPoints, options: options)
    }

    public func lineAndDisplayColumn(
        forPoint point: CGPoint,
        scrollOffset: CGPoint = .zero,
        widthPoints: Float? = nil,
        options: EditorLayoutOptions = .init()
    ) -> (line: Int, column: Int) {
        engine.lineAndDisplayColumn(
            forPoint: point, scrollOffset: scrollOffset,
            widthPoints: widthPoints, options: options)
    }

    // MARK: - Live frame source (U1c2)

    /// Builds one direct CoreText frame for the attached single Editor
    /// authority (per-face glyphs via `EditorFrameOptions.perFaceGlyphs`,
    /// overlay/theme/damage as requested). This is the live view path's
    /// only frame source: no `EditorFrameBuilder.build` full-string layout
    /// and no KDL1 encode/decode runs here.
    public func frameWithCoreTextResult(
        _ request: EditorFrameRequest,
        font: CTFont
    ) -> CoreTextFrameResult {
        engine.frameWithCoreTextResult(request, font: font)
    }

    // MARK: - Syntax highlights (thin pass-through)

    public func setSyntaxHighlights(
        _ spans: [KestrelSyntax.HighlightSpan],
        theme: KestrelTheme.Theme
    ) {
        engine.setSyntaxHighlights(spans, theme: theme)
    }

    // MARK: - Find/replace (thin pass-through)

    public func findMatchCount(
        _ pattern: String, _ options: KestrelEditor.FindOptions = .default
    ) throws -> Int {
        try engine.findMatchCount(pattern, options)
    }

    @discardableResult
    public func findNextMatch(
        _ pattern: String, _ options: KestrelEditor.FindOptions = .default, wrap: Bool
    ) throws -> KestrelEditor.FindMatch? {
        let found = try engine.findNextMatch(pattern, options, wrap: wrap)
        if found != nil { notifyChange() }
        return found
    }

    @discardableResult
    public func findPrevMatch(
        _ pattern: String, _ options: KestrelEditor.FindOptions = .default, wrap: Bool
    ) throws -> KestrelEditor.FindMatch? {
        let found = try engine.findPrevMatch(pattern, options, wrap: wrap)
        if found != nil { notifyChange() }
        return found
    }

    @discardableResult
    public func replaceNextMatch(
        _ pattern: String,
        _ options: KestrelEditor.FindOptions = .default,
        _ replacement: String,
        wrap: Bool
    ) throws -> Int {
        let count = try engine.replaceNextMatch(pattern, options, replacement, wrap: wrap)
        if count > 0 { notifyChange() }
        return count
    }

    @discardableResult
    public func replaceAllMatches(
        _ pattern: String,
        _ options: KestrelEditor.FindOptions = .default,
        _ replacement: String
    ) throws -> Int {
        let count = try engine.replaceAllMatches(pattern, options, replacement)
        if count > 0 { notifyChange() }
        return count
    }

    // MARK: - Document-backed shell find/replace projection (U2)

    /// All non-overlapping matches of `query` found directly on this
    /// document's live engine buffer (no full-text copy, no stale snapshot).
    /// Ranges are shell `Character` indices (matched text/line/column match
    /// `FindReplaceEngine` and `EditorFindEngine`), capped at `limit`
    /// (default `FindReplaceEngine.maxMatches`). Throws
    /// `KestrelEditor.FindError` for an invalid regex.
    public func findMatches(
        query: String,
        options: FindOptions,
        limit: Int = FindReplaceEngine.maxMatches
    ) throws -> [FindMatch] {
        guard !query.isEmpty, limit > 0 else { return [] }
        let buffer = engine.snapshot()
        let engineOptions = KestrelEditor.FindOptions(
            caseSensitive: options.caseSensitive,
            wholeWord: options.wholeWord,
            regex: options.useRegex)
        var iterator = try KestrelEditor.findIter(buffer, query, engineOptions)
        let lines = engine.splitLines()
        let map = EditorGraphemeMap.build(from: lines)
        var matches: [FindMatch] = []
        while matches.count < limit, let found = iterator.nextMatch() {
            let charRange = map.characterRange(forScalarRange: found.range)
            let line = buffer.lineOfChar(found.range.lowerBound)
            let lineStartScalar = buffer.lineStartChar(line)
            let column = max(
                0,
                map.characterIndex(forScalar: found.range.lowerBound)
                    - map.characterIndex(forScalar: lineStartScalar))
            matches.append(
                FindMatch(
                    range: charRange,
                    matchedText: found.range.isEmpty ? "" : buffer.slice(found.range),
                    line: line,
                    column: column))
        }
        return matches
    }

    /// Single-match replacement edit against the live buffer, expanded by
    /// the engine's regex capture rules and diffed to one `Character` range
    /// edit (same contract as `EditorFindEngine.replacementEdit`). Returns nil
    /// for a stale match (offset past the buffer or no longer resolving).
    public func findReplacementEdit(
        for match: FindMatch,
        query: String,
        replacement: String,
        options: FindOptions
    ) throws -> (range: Range<Int>, insertion: String)? {
        let length = engine.buffer.lenChars
        let lines = engine.splitLines()
        let map = EditorGraphemeMap.build(from: lines)
        let totalChars = map.characterCount
        guard match.range.lowerBound >= 0, match.range.upperBound <= totalChars
        else { return nil }
        let scalarStart = map.scalarIndex(forCharacter: match.range.lowerBound)
        guard scalarStart <= length else { return nil }
        let oldBuffer = engine.snapshot()
        var buffer = oldBuffer
        let engineOptions = KestrelEditor.FindOptions(
            caseSensitive: options.caseSensitive,
            wholeWord: options.wholeWord,
            regex: options.useRegex)
        let outcome: ReplaceOutcome?
        do {
            outcome = try KestrelEditor.replaceNext(
                &buffer, query, engineOptions, replacement,
                fromChar: scalarStart, wrap: false)
        } catch let error as KestrelEditor.FindError {
            throw error
        }
        guard let outcome, outcome.replacements > 0 else { return nil }
        let oldText = oldBuffer.slice(0..<oldBuffer.lenChars)
        let newText = buffer.slice(0..<buffer.lenChars)
        guard let edit = EditorFindEngine.textEdit(from: oldText, to: newText) else {
            return nil
        }
        return edit
    }

    /// Whole-document replace-all result against the live buffer without
    /// mutating this document: returns the would-be new text and replacement
    /// count using the engine's one-pass replace rules (caller applies it as
    /// one undoable edit).
    public func replaceAllFindResult(
        query: String,
        options: FindOptions,
        replacement: String
    ) throws -> (text: String, count: Int) {
        guard !query.isEmpty else { return (text, 0) }
        var buffer = engine.snapshot()
        let engineOptions = KestrelEditor.FindOptions(
            caseSensitive: options.caseSensitive,
            wholeWord: options.wholeWord,
            regex: options.useRegex)
        let outcome = try KestrelEditor.replaceAll(
            &buffer, query, engineOptions, replacement)
        return (buffer.slice(0..<buffer.lenChars), outcome.replacements)
    }

    // MARK: - IME marked-text composition

    public var isComposingMarkedText: Bool { engine.isComposingMarkedText }
    public var markedCompositionRange: Range<Int>? { engine.markedCompositionRange }
    public var markedCompositionText: String? { engine.markedCompositionText }

    public var markedCompositionUTF16Range: Range<Int>? {
        guard let range = engine.markedCompositionRange else { return nil }
        return utf16Range(forCharRange: range)
    }

    @discardableResult
    public func updateMarkedComposition(
        replacing range: Range<Int>,
        with text: String,
        selectionsAfter: SelectionSet
    ) throws -> HandleOutcome {
        let outcome = try engine.updateMarkedComposition(
            replacing: range, with: text, selectionsAfter: selectionsAfter)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func updateMarkedComposition(
        replacing range: Range<Int>,
        with text: String,
        selectedRange16: NSRange
    ) throws -> HandleOutcome {
        let outcome = try engine.updateMarkedComposition(
            replacing: range, with: text, selectedRange16: selectedRange16)
        notifyChange()
        return outcome
    }

    /// UIKit-style composition update: replaces the active marked span,
    /// or the current primary selection when composition has not begun.
    @discardableResult
    public func updateMarkedComposition(
        with text: String,
        selectedRange16: NSRange
    ) throws -> HandleOutcome {
        let range = engine.markedCompositionRange ?? primarySelectionRange ?? 0..<0
        let outcome = try engine.updateMarkedComposition(
            replacing: range, with: text, selectedRange16: selectedRange16)
        notifyChange()
        return outcome
    }

    @discardableResult
    public func commitMarkedComposition() -> HandleOutcome {
        let outcome = engine.commitMarkedComposition()
        notifyChange()
        return outcome
    }

    public func commitMarkedCompositionIfNeeded() {
        guard engine.isComposingMarkedText else { return }
        engine.commitMarkedCompositionIfNeeded()
        notifyChange()
    }

    @discardableResult
    public func cancelMarkedComposition() -> HandleOutcome {
        let outcome = engine.cancelMarkedComposition()
        notifyChange()
        return outcome
    }
}
