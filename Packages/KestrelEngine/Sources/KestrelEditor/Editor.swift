// Ported from core/crates/editor/src/view.rs (core surface; frame/display in Frame.swift)
import CoreGraphics
import CoreText
import Foundation
import KestrelBuffer
import KestrelSyntax
import KestrelText
import KestrelTheme

public typealias EditorUndoTree = UndoTree<Transaction, SelectionSet>
public let DEFAULT_EDITOR_FONT_SIZE: Float = 14.0

public struct EditorConfig {
    public var undo: UndoConfig
    public var wrapEnabled: Bool
    public var fontSize: Float
    public var tabWidth: Int
    public var layoutCacheCapacity: Int
    public var showGutter: Bool
    public var absoluteLineNumbers: Bool
    public var relativeLineNumbers: Bool

    public init(
        undo: UndoConfig = .default, wrapEnabled: Bool = false,
        fontSize: Float = DEFAULT_EDITOR_FONT_SIZE, tabWidth: Int = DEFAULT_TAB_WIDTH,
        layoutCacheCapacity: Int = DEFAULT_LAYOUT_CACHE_CAPACITY,
        showGutter: Bool = true, absoluteLineNumbers: Bool = true,
        relativeLineNumbers: Bool = false
    ) {
        self.undo = undo
        self.wrapEnabled = wrapEnabled
        self.fontSize = fontSize
        self.tabWidth = max(1, tabWidth)
        self.layoutCacheCapacity = layoutCacheCapacity
        self.showGutter = showGutter
        self.absoluteLineNumbers = absoluteLineNumbers
        self.relativeLineNumbers = relativeLineNumbers
    }
    public static let `default` = EditorConfig()
}

public enum EditorCommand: Equatable {
    case insertText(String)
    case paste(String)
    case backspace
    case deleteForward
    case insertNewline
    case move(Motion)
    case undo
    case redo
    case setSelections(SelectionSet)
}

public struct HandleOutcome: Equatable {
    public var selections: SelectionSet
    public var transaction: Transaction?
    public var bufferChanged: Bool
}

public final class Editor {
    /// Live document text. Externally read-only: mutate through the
    /// Editor command/edit APIs so undo, folds, wrap maps, and saved
    /// baselines stay coherent. `Buffer` is a copy-on-write value type,
    /// so reading `buffer` yields an independent snapshot of the text and
    /// metadata at that point in time.
    public private(set) var buffer: Buffer
    public private(set) var selections: SelectionSet
    private var undo: EditorUndoTree
    public var config: EditorConfig
    public var shaper: MonospaceShaper
    public var cache: LayoutCache
    /// Current wrap segmentation, externally read-only so callers cannot
    /// desynchronize it from the buffer/fold/wrap generation caches.
    public private(set) var wrapMap: WrapMap?
    /// Lazily created only when the additive CoreText frame path is used;
    /// the default MonospaceShaper path never touches these fields.
    var coreTextShaper: CoreTextMonospaceShaper?
    var coreTextFontCache: CoreTextFontCacheEntry?
    private var wrapTextWidth: Float = 0
    private var wrapCharAdvanceBits: UInt32?
    private var wrapTabWidth: Int?
    public private(set) var wrapGeneration: UInt64 = 0
    /// Invalidates display/wrap cache generations after a layout-source change
    /// (for example synchronizing the default shaper's tab width).
    func invalidateWrapGeneration() { wrapGeneration &+= 1 }
    var storedHighlights: [HighlightSpan] = []
    /// Backing storage for the active saved baseline. Facade code must
    /// read `savedBaselineFingerprint` instead: this raw value is retained
    /// as stale storage when `clearSavedBaseline()` requests absence.
    /// Internal so external callers cannot bypass the optional baseline.
    private(set) var savedFingerprint: SavedFingerprint
    /// Whether `savedFingerprint` is an active saved baseline. Cleared
    /// for carried-text documents with no saved state (`EditorDocument
    /// .savedText == nil`) and re-established by `markSaved()` or
    /// `reseed(_:)`. Without a baseline the editor always reads dirty
    /// and external changes use the no-baseline truth table.
    public private(set) var savedBaselinePresent: Bool
    /// Pending async-save capture (issues #642/#723): `captureSaveBytes()`
    /// records what was serialized, and `markSaved()` adopts it only when
    /// the live buffer still matches. Retained across reseed so a stale
    /// mark after reseed+edit cannot falsely clean the buffer. A stale
    /// pending capture (for example after an interleaved edit, or on a
    /// synchronous save path that wrote the live buffer without calling
    /// `captureSaveBytes()`) blocks `markSaved()` from establishing a
    /// baseline until the caller calls `discardPendingSave()` or takes a
    /// fresh `captureSaveBytes()`.
    private var pendingSaveFingerprint: SavedFingerprint?
    private var currentFingerprintCache: SavedFingerprint?
    /// Whether `savedFingerprint.bufferVersion` identifies the saved
    /// content at the live buffer's current version (true for baselines
    /// captured from the live buffer, false after adopting an external
    /// saved snapshot that differs from the live text). When false,
    /// dirty checks fall back to content hashes instead of trusting a
    /// version match.
    private var savedBaselineTracksLiveVersion = true
    /// Active IME marked-text preview (nil when not composing). Preview
    /// edits mutate the buffer/version without recording undo; commit
    /// records one transaction for the whole composition.
    private var activeComposition: ActiveComposition?
    public private(set) var bufferEpoch: UInt64 = 0
    public private(set) var goalColumn: Int?
    private var movedSinceEdit = false
    /// Current fold presentation state, externally read-only so callers
    /// cannot bypass fold actions, selection snapping, or version bumps.
    public private(set) var foldState: FoldState
    var display = DisplayState()
    /// Last rendered frame's layout context (nil before any frame renders).
    /// `activeLayoutContext` falls back to default MonospaceShaper metrics
    /// when this is nil. See `EditorLayout.swift`.
    var lastFrameLayoutContextStorage: EditorLayoutContext?
    /// Concrete CoreText face for the last CoreText frame; nil after a
    /// default Monospace frame or before any frame renders.
    var activeLayoutFontStorage: CTFont?
    /// Single-slot content-size cache keyed by text/fold/wrap/layout state.
    var layoutContentSizeCache: (key: EditorLayoutContentSizeCacheKey, size: CGSize)?
    private var indentLanguageValue: (Language, IndentOptions)?
    private var textCache: (UInt64, String)?
    private let startTime = Date()

    public init(buffer: Buffer) {
        self.buffer = buffer
        self.config = .default
        var sels = SelectionSet()
        sels.add(.cursor(0))
        self.selections = sels
        self.undo = UndoTree(initialSelection: sels, config: .default)
        self.shaper = MonospaceShaper().withTabWidth(DEFAULT_TAB_WIDTH)
        self.cache = LayoutCache(capacity: DEFAULT_LAYOUT_CACHE_CAPACITY)
        let (h, len) = fingerprintBuffer(buffer)
        self.savedFingerprint = SavedFingerprint(
            hash: h, byteLen: len, bufferVersion: buffer.version)
        self.savedBaselinePresent = true
        self.foldState = FoldState()
    }

    public static func fromText(_ text: String) -> Editor { Editor(buffer: Buffer.fromText(text)) }

    public convenience init(buffer: Buffer, config: EditorConfig) {
        self.init(buffer: buffer)
        self.config = config
        self.shaper = MonospaceShaper().withTabWidth(config.tabWidth)
        self.cache = LayoutCache(capacity: config.layoutCacheCapacity)
        self.undo = UndoTree(initialSelection: selections, config: config.undo)
    }

    public static func withConfig(_ buffer: Buffer, _ config: EditorConfig) -> Editor {
        Editor(buffer: buffer, config: config)
    }

    // MARK: Folds

    public var foldRanges: [InstalledFold] { foldState.ranges }

    public func applyFoldAction(_ action: FoldAction, line: Int, count: Int? = nil) {
        commitMarkedCompositionIfNeeded()
        let l = min(max(0, line), max(0, buffer.lineCount - 1))
        let target = hiddenHeaderForLine(l) ?? l
        foldState.apply(action, line: target, count: count)
        snapSelections()
    }

    /// Installs normalized syntax fold ranges. If the effective installed
    /// folds are semantically unchanged from `foldState.ranges`, returns
    /// without committing an active composition, snapping selections, or
    /// bumping the fold version. Changed ranges keep commit-first behavior.
    public func setFoldRanges(_ ranges: [FoldRange]) {
        let normalized: [FoldRange] = ranges.map { r in
            let startChar = buffer.byteToChar(r.startByte)
            let endChar = buffer.byteToChar(r.endByte)
            return FoldRange(
                startByte: buffer.charToByte(startChar),
                endByte: buffer.charToByte(endChar),
                startRow: buffer.lineOfChar(startChar),
                endRow: buffer.lineOfChar(endChar))
        }
        // Syntax fold refreshes arrive during IME composition for the live
        // preview text. If the effective installed folds are unchanged,
        // this is a no-op: do not commit the composition, snap selections,
        // or bump the fold version/caches.
        if FoldState.installedFolds(from: normalized) == foldState.ranges { return }
        commitMarkedCompositionIfNeeded()
        foldState.install(normalized)
        snapSelections()
    }

    public func clearFoldRanges() {
        commitMarkedCompositionIfNeeded()
        foldState.clearRanges()
        snapSelections()
    }

    public func setFoldEnabled(_ enabled: Bool) {
        commitMarkedCompositionIfNeeded()
        foldState.setEnabled(enabled)
        snapSelections()
    }

    public func setFoldlevel(_ level: Int32) {
        commitMarkedCompositionIfNeeded()
        foldState.setFoldlevelClearManual(level)
        snapSelections()
    }

    public func revealLine(_ line: Int) {
        commitMarkedCompositionIfNeeded()
        let l = min(max(0, line), max(0, buffer.lineCount - 1))
        foldState.revealLine(l)
        snapSelections()
    }

    public func adoptFoldClosedState(manual: [FoldKey: Bool], foldlevel: Int32, enabled: Bool) {
        commitMarkedCompositionIfNeeded()
        foldState.adoptFoldClosedState(manual: manual, foldlevel: foldlevel, enabled: enabled)
        snapSelections()
    }

    // MARK: Undo / snapshot / dirty

    public var undoTree: EditorUndoTree { undo }
    public var canUndo: Bool { undo.canUndo }
    public var canRedo: Bool { undo.canRedo }

    @discardableResult
    public func flushUndoGroup() -> NodeId? { undo.flushPending() }

    /// Returns an independent value snapshot of the current buffer.
    /// `Buffer` is a value type, so later editor edits do not affect it.
    public func snapshot() -> Buffer { buffer.snapshot() }

    @discardableResult
    public func reseed(_ newBuffer: Buffer) -> Bool {
        // A reseed replaces the document wholesale; any active IME
        // composition belongs to the old text and is dropped without
        // recording undo (the undo tree is reset below).
        // The active layout context (font/advance/viewport metrics) is view
        // state and intentionally survives reseed until another frame renders;
        // bufferEpoch invalidates display/wrap/content-size caches.
        activeComposition = nil
        let changed = buffer.text != newBuffer.text
        buffer = newBuffer
        bufferEpoch &+= 1
        textCache = nil
        captureSavedFingerprint()
        let existing = selections
        foldState.clear()
        selections = clamped(existing)
        undo = UndoTree(initialSelection: selections, config: config.undo)
        storedHighlights.removeAll()
        wrapMap = nil
        wrapGeneration &+= 1
        goalColumn = nil
        movedSinceEdit = true
        return changed
    }

    /// Clears the saved baseline while keeping the live buffer. Used by
    /// carried-text dirty documents restored/imported without a disk
    /// baseline (`EditorDocument.savedText == nil`). While absent,
    /// `isDirty` is always true and external classification follows the
    /// no-baseline planner truth table (equal buffer/disk `unchanged`,
    /// differing disk `conflict`, missing disk `deleted`).
    public func clearSavedBaseline() {
        savedBaselinePresent = false
    }

    /// The active saved baseline fingerprint, or nil when baseline
    /// absence was requested with `clearSavedBaseline()`. Facade code
    /// must use this optional value instead of raw `savedFingerprint`,
    /// which keeps stale backing storage while baseline absence holds.
    public var savedBaselineFingerprint: SavedFingerprint? {
        savedBaselinePresent ? savedFingerprint : nil
    }

    /// Establishes a saved baseline from text without changing the live
    /// buffer, undo history, selections, folds, wrap state, or pending
    /// async-save capture. The supplied text is fingerprinted verbatim
    /// (including any leading BOM scalar); it does not run encoding/BOM
    /// sniffing. For serialized bytes use `adoptSavedBaseline(bytes:)`,
    /// which decodes like `Buffer.load`/`checkExternalChange(diskBytes:)`.
    @discardableResult
    public func adoptSavedBaseline(text: String) -> Bool {
        adoptSavedBaseline(decodedContent: Buffer.fromText(text))
    }

    /// Establishes a saved baseline from serialized bytes without
    /// changing the live buffer, undo history, selections, folds, wrap
    /// state, or pending async-save capture. Bytes are decoded with the
    /// same BOM/encoding/line-ending handling as
    /// `checkExternalChange(diskBytes:)` (UTF-8/UTF-16/UTF-32 detection,
    /// BOM stripping, lossy UTF-8 replacement), so baseline fingerprints
    /// are comparable across disk and restored-text paths. `Buffer.load` is
    /// total/infallible in the current implementation (its `throws` signature
    /// has no error path, and `SavedFingerprint.fromDiskBytes` relies on that
    /// with `try!`), so this always returns true for every byte array today.
    /// The Bool result is retained for API compatibility; if the loader ever
    /// gains a real rejection path, revisit both this method and
    /// `SavedFingerprint.fromDiskBytes` together.
    @discardableResult
    public func adoptSavedBaseline(bytes: [UInt8]) -> Bool {
        guard let decoded = try? Buffer.load(bytes: bytes) else { return false }
        return adoptSavedBaseline(decodedContent: decoded)
    }

    private func adoptSavedBaseline(decodedContent: Buffer) -> Bool {
        let (h, len) = fingerprintBuffer(decodedContent)
        let baseline = SavedFingerprint(hash: h, byteLen: len, bufferVersion: buffer.version)
        let matchesLive = currentFingerprint().matchesContent(baseline)
        savedFingerprint = baseline
        savedBaselinePresent = true
        savedBaselineTracksLiveVersion = matchesLive
        return true
    }

    /// Serializes the live buffer and captures a pending save identity
    /// (issues #642/#723). An active IME composition is committed first
    /// (keeping its marked text), consistent with explicit non-IME
    /// commands, so serialized bytes cannot be reverted by a later
    /// composition cancel. Any pending typing undo group is flushed so
    /// later typing cannot coalesce across the save boundary. The shell
    /// writes the returned bytes and calls `markSaved()` after the write
    /// completes; an edit interleaved between capture and mark keeps the
    /// editor dirty instead of adopting content the disk does not hold.
    @discardableResult
    public func captureSaveBytes() -> [UInt8] {
        commitMarkedCompositionIfNeeded()
        // The captured bytes are a save boundary: close any pending
        // typing group so later typing cannot coalesce across the save.
        _ = undo.flushPending()
        pendingSaveFingerprint = currentFingerprint()
        return buffer.toBytes()
    }

    /// Drops a pending async-save capture. Synchronous save paths that
    /// write the live buffer directly must call this (or take a fresh
    /// `captureSaveBytes()`) before `markSaved()`: a stale pending capture
    /// makes `markSaved()` refuse to adopt the live buffer, leaving the
    /// editor dirty with the capture still pending.
    public func discardPendingSave() {
        pendingSaveFingerprint = nil
    }

    public var hasPendingSaveCapture: Bool { pendingSaveFingerprint != nil }

    /// Marks the live content as saved. An active IME composition is
    /// committed first (keeping its marked text), consistent with
    /// explicit non-IME commands, and any pending typing undo group is
    /// flushed at this save boundary (including on a stale capture). A
    /// pending `captureSaveBytes()` is adopted only if the live buffer
    /// still matches it; a mismatch (including a stale capture that a
    /// synchronous save path failed to discard or refresh) keeps the
    /// editor dirty and leaves the capture pending until a fresh capture
    /// or `discardPendingSave()`. Issue #642.
    public func markSaved() {
        commitMarkedCompositionIfNeeded()
        // Marking saved is a save boundary even on a stale async capture;
        // close the pending typing group without changing capture/dirty
        // adoption semantics.
        _ = undo.flushPending()
        if let pending = pendingSaveFingerprint {
            if !currentFingerprint().matchesContent(pending) { return }
            pendingSaveFingerprint = nil
        }
        captureSavedFingerprint()
    }

    public func currentFingerprint() -> SavedFingerprint {
        let v = buffer.version
        if savedBaselinePresent, savedBaselineTracksLiveVersion,
            v == savedFingerprint.bufferVersion
        {
            return savedFingerprint
        }
        if let cached = currentFingerprintCache, cached.bufferVersion == v { return cached }
        let (h, len) = fingerprintBuffer(buffer)
        let fp = SavedFingerprint(hash: h, byteLen: len, bufferVersion: v)
        currentFingerprintCache = fp
        return fp
    }

    public var isDirty: Bool {
        // No saved baseline (imported/restored carried text) always reads
        // dirty until an explicit save establishes one.
        if !savedBaselinePresent { return true }
        if savedBaselineTracksLiveVersion,
            buffer.version == savedFingerprint.bufferVersion
        {
            return false
        }
        if buffer.isLargeFile { return true }
        return !currentFingerprint().matchesContent(savedFingerprint)
    }

    public func checkExternalChange(diskBytes: [UInt8]?) -> ExternalChange {
        guard let diskBytes = diskBytes else { return .deleted }
        let disk = SavedFingerprint.fromDiskBytes(diskBytes)
        let current = currentFingerprint()
        if disk.matchesContent(current) { return .unchanged }
        guard savedBaselinePresent else {
            // No saved baseline: identical buffer/disk was handled above;
            // any differing disk might be someone else's edit -> conflict.
            return .conflict
        }
        let localDirty = !current.matchesContent(savedFingerprint)
        let diskDirty = !disk.matchesContent(savedFingerprint)
        switch (diskDirty, localDirty) {
        case (false, true): return .localOnly
        case (true, false): return .externalOnly
        case (true, true): return .conflict
        case (false, false): return .unchanged
        }
    }

    private func captureSavedFingerprint() {
        let (h, len) = fingerprintBuffer(buffer)
        savedFingerprint = SavedFingerprint(hash: h, byteLen: len, bufferVersion: buffer.version)
        savedBaselinePresent = true
        savedBaselineTracksLiveVersion = true
        currentFingerprintCache = nil
    }

    // MARK: Commands

    public func handle(_ command: EditorCommand) throws -> HandleOutcome {
        commitMarkedCompositionIfNeeded()
        switch command {
        case .insertText(let text):
            let groupable = text.unicodeScalars.count == 1
            return try applyEdit(
                { buf, sels in try EditEngine.insertText(&buf, selections: sels, text: text) },
                groupable: groupable, span: plannedSpan(.replace))
        case .paste(let text):
            return try applyEdit(
                { buf, sels in try EditEngine.paste(&buf, selections: sels, clipboard: text) },
                groupable: false, span: plannedSpan(.replace))
        case .backspace:
            return try applyEdit(
                { buf, sels in try EditEngine.backspace(&buf, selections: sels) },
                groupable: true, span: plannedSpan(.backspace))
        case .deleteForward:
            return try applyEdit(
                { buf, sels in try EditEngine.deleteForward(&buf, selections: sels) },
                groupable: true, span: plannedSpan(.deleteForward))
        case .insertNewline:
            if let (language, options) = indentLanguageValue {
                let snapshot = buffer.text
                let byteOfChar = byteOffsets(of: snapshot)
                return try applyEdit(
                    { buf, sels in
                        try EditEngine.insertNewline(buffer: &buf, selections: sels) { ctx in
                            let byte =
                                ctx.offset < byteOfChar.count
                                ? byteOfChar[ctx.offset] : snapshot.utf8.count
                            return suggestIndent(
                                source: snapshot, byteOffset: byte, language: language,
                                options: options)
                        }
                    }, groupable: false, span: plannedSpan(.replace))
            }
            return try applyEdit(
                { buf, sels in try EditEngine.insertNewline(&buf, selections: sels) },
                groupable: false, span: plannedSpan(.replace))
        case .move(let motion):
            return applyMove(motion)
        case .undo:
            if let step = undo.undo() {
                applyStep(step)
                return HandleOutcome(selections: selections, transaction: nil, bufferChanged: true)
            }
            return HandleOutcome(selections: selections, transaction: nil, bufferChanged: false)
        case .redo:
            if let step = undo.redo() {
                applyStep(step)
                return HandleOutcome(selections: selections, transaction: nil, bufferChanged: true)
            }
            return HandleOutcome(selections: selections, transaction: nil, bufferChanged: false)
        case .setSelections(let set):
            selections = clamped(set)
            movedSinceEdit = true
            goalColumn = nil
            return HandleOutcome(selections: selections, transaction: nil, bufferChanged: false)
        }
    }

    public func applyReplaceRange(
        _ range: Range<Int>, _ text: String, selectionsAfter: SelectionSet,
        groupableTyping: Bool
    ) throws -> HandleOutcome {
        commitMarkedCompositionIfNeeded()
        let len = buffer.lenChars
        let start = min(range.lowerBound, len)
        let end = min(range.upperBound, len)
        let span = (min(start, end), max(start, end))
        return try applyEdit(
            { buf, sels in
                try EditEngine.replaceRange(
                    &buf, range: range, text: text, before: sels, after: selectionsAfter)
            }, groupable: groupableTyping, span: span)
    }

    public func applyReplaceHunks(
        _ hunks: [Edit], selectionsAfter: SelectionSet,
        groupableTyping: Bool
    ) throws -> HandleOutcome {
        commitMarkedCompositionIfNeeded()
        let len = buffer.lenChars
        var lo = len
        var hi = 0
        for h in hunks {
            let s = min(h.range.lowerBound, len)
            let e = min(h.range.upperBound, len)
            lo = min(lo, min(s, e))
            hi = max(hi, max(s, e))
        }
        if hunks.isEmpty {
            lo = 0
            hi = 0
        }
        return try applyEdit(
            { buf, sels in
                try EditEngine.replaceHunks(
                    &buf, hunks: hunks, before: sels, after: selectionsAfter)
            }, groupable: groupableTyping, span: (lo, hi))
    }

    public func setIndentLanguage(_ language: Language?) {
        indentLanguageValue = language.map { ($0, IndentOptions.forLanguage($0)) }
    }

    public func setIndentOptions(_ language: Language, _ options: IndentOptions) {
        indentLanguageValue = (language, options)
    }

    public var indentLanguage: Language? { indentLanguageValue?.0 }

    private func byteOffsets(of text: String) -> [Int] {
        var out: [Int] = [0]
        out.reserveCapacity(text.unicodeScalars.count + 1)
        var off = 0
        for sc in text.unicodeScalars {
            off += sc.utf8.count
            out.append(off)
        }
        return out
    }

    /// Installs syntax highlight byte spans mapped to char offsets + theme colours.
    public func setSyntaxHighlights(_ spans: [KestrelSyntax.HighlightSpan], theme: Theme) {
        let paint: [HighlightSpan] = spans.compactMap { s in
            guard s.scope != .none, !s.isEmpty else { return nil }
            let range = buffer.byteToChar(s.startByte)..<buffer.byteToChar(s.endByte)
            guard range.lowerBound < range.upperBound else { return nil }
            let fg = theme.styleFor(s.scope.captureName).foreground
            let rgba =
                (UInt32(fg.r) << 24) | (UInt32(fg.g) << 16) | (UInt32(fg.b) << 8) | UInt32(fg.a)
            return HighlightSpan(range: range, rgba: rgba)
        }
        updateHighlights(paint)
    }

    private func updateHighlights(_ spans: [HighlightSpan]) {
        var s = spans
        s.sort { a, b in
            if a.range.lowerBound != b.range.lowerBound {
                return a.range.lowerBound < b.range.lowerBound
            }
            return a.range.upperBound < b.range.upperBound
        }
        storedHighlights = s
    }

    // MARK: Find/replace on the editor

    var primarySelection: Selection? { selections.asSlice.first }

    public func findMatchCount(_ pattern: String, _ options: FindOptions = .default) throws -> Int {
        try findAll(buffer, pattern, options).count
    }

    @discardableResult
    public func findNextMatch(_ pattern: String, _ options: FindOptions = .default, wrap: Bool)
        throws -> FindMatch?
    {
        commitMarkedCompositionIfNeeded()
        let from = primarySelection?.head ?? 0
        guard let found = try findNext(buffer, pattern, options, fromChar: from, wrap: wrap) else {
            return nil
        }
        try selectFoundMatch(found)
        return found
    }

    @discardableResult
    public func findPrevMatch(_ pattern: String, _ options: FindOptions = .default, wrap: Bool)
        throws -> FindMatch?
    {
        commitMarkedCompositionIfNeeded()
        let from = primarySelection?.start ?? 0
        guard let found = try findPrev(buffer, pattern, options, fromChar: from, wrap: wrap) else {
            return nil
        }
        try selectFoundMatch(found)
        return found
    }

    private func selectFoundMatch(_ found: FindMatch) throws {
        let line = buffer.lineOfChar(found.start)
        revealLine(line)
        var set = SelectionSet()
        set.add(Selection(anchor: found.start, head: found.end))
        _ = try handle(.setSelections(set))
    }

    @discardableResult
    public func replaceNextMatch(
        _ pattern: String, _ options: FindOptions = .default,
        _ replacement: String, wrap: Bool
    ) throws -> Int {
        commitMarkedCompositionIfNeeded()
        let from = primarySelection?.start ?? 0
        guard let found = try findNext(buffer, pattern, options, fromChar: from, wrap: wrap) else {
            return 0
        }
        let matchLine = buffer.lineOfChar(found.start)
        revealLine(matchLine)
        let span = (found.start, found.end)
        let patternCopy = pattern
        let replacementCopy = replacement
        let optionsCopy = options
        _ = try applyEdit(
            { buf, sels in
                let before = sels
                let outcome = try replaceAllInternal(
                    &buf, [found], patternCopy, optionsCopy, replacementCopy)
                var tx = outcome.outcome.transaction
                tx.selectionsBefore = before
                var out = outcome.outcome
                out.transaction = tx
                return out
            }, groupable: false, span: span)
        return 1
    }

    @discardableResult
    public func replaceAllMatches(
        _ pattern: String, _ options: FindOptions = .default,
        _ replacement: String
    ) throws -> Int {
        commitMarkedCompositionIfNeeded()
        let matches = try findAll(buffer, pattern, options)
        guard let first = matches.first, let last = matches.last else { return 0 }
        let span = (first.start, last.end)
        let count = matches.count
        let patternCopy = pattern
        let replacementCopy = replacement
        let optionsCopy = options
        _ = try applyEdit(
            { buf, sels in
                let before = sels
                let outcome = try replaceAllInternal(
                    &buf, matches, patternCopy, optionsCopy, replacementCopy)
                var tx = outcome.outcome.transaction
                tx.selectionsBefore = before
                var out = outcome.outcome
                out.transaction = tx
                return out
            }, groupable: false, span: span)
        return count
    }

    // MARK: Editing internals

    private enum SpanKind { case replace, backspace, deleteForward }

    private func plannedSpan(_ kind: SpanKind) -> (Int, Int) {
        let len = buffer.lenChars
        var lo = len
        var hi = 0
        for sel in selections.asSlice {
            let range: Range<Int>
            switch kind {
            case .replace: range = sel.start..<sel.end
            case .backspace:
                if sel.start < sel.end {
                    range = sel.start..<sel.end
                } else if sel.start > 0 {
                    range = (sel.start - 1)..<sel.start
                } else {
                    range = sel.start..<sel.start
                }
            case .deleteForward:
                if sel.start < sel.end {
                    range = sel.start..<sel.end
                } else if sel.start < len {
                    range = sel.start..<(sel.start + 1)
                } else {
                    range = sel.start..<sel.start
                }
            }
            lo = min(lo, min(range.lowerBound, len))
            hi = max(hi, min(range.upperBound, len))
        }
        return selections.isEmpty ? (0, 0) : (lo, hi)
    }

    private func applyEdit(
        _ op: (inout Buffer, SelectionSet) throws -> EditOutcome,
        groupable: Bool, span: (Int, Int)
    ) throws -> HandleOutcome {
        let (lo, hi) = span
        let firstLinePre = buffer.lineOfChar(min(lo, buffer.lenChars))
        let lastLinePre = buffer.lineOfChar(min(hi, buffer.lenChars))
        let removedLinesPre = lastLinePre + 1 - firstLinePre
        var outcome: EditOutcome
        if foldState.ranges.isEmpty {
            outcome = try op(&buffer, selections)
        } else {
            var preview = buffer.snapshot()
            outcome = try op(&preview, selections)
            openFoldsForEdits(outcome.transaction.edits)
            afterTransaction(outcome.transaction)
        }
        let snapped = clamped(outcome.selections)
        if snapped != outcome.selections {
            outcome.selections = snapped
            outcome.transaction.selectionsAfter = snapped
        }
        selections = snapped
        let transaction = outcome.transaction
        let changed = !transaction.isEmpty
        if changed {
            let now = nowMs()
            let options: RecordOptions
            if groupable {
                options = movedSinceEdit ? .typingAfterJump : .typing
            } else {
                options = .standalone
            }
            _ = try? undo.record(
                transaction, selectionBefore: transaction.selectionsBefore,
                selectionAfter: transaction.selectionsAfter, atMs: now, options: options)
            movedSinceEdit = false
            goalColumn = nil
            let postEnd = transaction.inverseEdits.last?.range.upperBound ?? hi
            resyncWrap(
                firstLinePre: firstLinePre, removedLinesPre: removedLinesPre, postEndChar: postEnd)
        }
        return HandleOutcome(
            selections: selections, transaction: changed ? transaction : nil,
            bufferChanged: changed)
    }

    private func openFoldsForEdits(_ edits: [Edit]) {
        revealFoldsForRanges(edits.map { $0.range })
    }

    /// Explicit fold-edit API: commits any active composition first, then
    /// reveals folds intersecting the edit ranges.
    public func openFoldsForEditRanges(_ ranges: [Range<Int>]) {
        commitMarkedCompositionIfNeeded()
        revealFoldsForRanges(ranges)
    }

    /// Internal fold reveal used by preview/edit bookkeeping and
    /// `openFoldsForEditRanges`; never commits an active composition
    /// (preview edits must stay preview until explicit commit/cancel).
    private func revealFoldsForRanges(_ ranges: [Range<Int>]) {
        if foldState.hiddenLines.isEmpty || ranges.isEmpty { return }
        let len = buffer.lenChars
        var targets: [Int] = []
        for range in ranges {
            let start = max(0, min(range.lowerBound, len))
            let end = max(start, min(range.upperBound, len))
            let firstLine = buffer.lineOfChar(start)
            let lastLine = start == end ? firstLine : buffer.lineOfChar(end)
            for fold in foldState.ranges
            where fold.endRow > fold.startRow && foldState.isEffectiveClosed(fold) {
                let hiddenFirst = fold.startRow + 1
                let hiddenLast = fold.endRow
                if max(firstLine, hiddenFirst) <= min(lastLine, hiddenLast) {
                    targets.append(max(firstLine, hiddenFirst))
                }
            }
        }
        for line in targets { foldState.revealLine(line) }
    }

    private func afterTransaction(_ transaction: Transaction) {
        if foldState.ranges.isEmpty {
            transaction.apply(&buffer)
            return
        }
        for edit in transaction.edits.reversed() {
            let range = edit.range
            let replacedBytes =
                buffer.charToByte(range.lowerBound)..<buffer.charToByte(range.upperBound)
            let oldLineCount = buffer.lineCount
            buffer.replace(range, with: edit.text)
            let lineDelta = buffer.lineCount - oldLineCount
            let newByteLen = edit.text.utf8.count
            let buf = buffer
            foldState.remapEdit(
                replacedBytes: replacedBytes, newByteLen: newByteLen, lineDelta: lineDelta
            ) { byte in
                buf.lineOfChar(buf.byteToChar(byte))
            }
        }
    }

    private func hiddenHeaderForLine(_ line: Int) -> Int? {
        for r in foldState.hiddenLines {
            if r.lowerBound <= line && line < r.upperBound { return max(0, r.lowerBound - 1) }
            if r.lowerBound > line { break }
        }
        return nil
    }

    private func snapOffset(_ offsetIn: Int) -> Int {
        let offset = min(max(0, offsetIn), buffer.lenChars)
        let line = buffer.lineOfChar(offset)
        if let header = hiddenHeaderForLine(line) { return buffer.lineStartChar(header) }
        return offset
    }

    private func snapSelections() {
        if foldState.hiddenLines.isEmpty { return }
        selections = clamped(selections)
    }

    private func clamped(_ set: SelectionSet) -> SelectionSet {
        let len = buffer.lenChars
        let hasHidden = !foldState.hiddenLines.isEmpty
        var out = SelectionSet()
        for sel in set.asSlice {
            let anchor = min(max(0, sel.anchor), len)
            let head = min(max(0, sel.head), len)
            out.add(
                Selection(
                    anchor: hasHidden ? snapOffset(anchor) : anchor,
                    head: hasHidden ? snapOffset(head) : head))
        }
        return out
    }

    private func applyMove(_ motion: Motion) -> HandleOutcome {
        let version = buffer.version
        let text: String
        if let cached = textCache, cached.0 == version {
            text = cached.1
        } else {
            text = buffer.text
            textCache = (version, text)
        }
        let len = buffer.lenChars
        let incomingGoal = goalColumn
        let hidden = foldState.hiddenLines
        let hasHidden = !hidden.isEmpty
        var set = SelectionSet()
        var goal = incomingGoal
        for sel in selections.asSlice {
            let (pos, newGoal) =
                hasHidden
                ? applyMotionFolded(
                    text, sel.head, motion, goalColumn: incomingGoal, hidden: hidden)
                : applyMotion(text, sel.head, motion, goalColumn: incomingGoal)
            goal = newGoal
            set.add(.cursor(min(pos, len)))
        }
        if set.isEmpty { set.add(.cursor(0)) }
        goalColumn = goal
        selections = hasHidden ? clamped(set) : set
        movedSinceEdit = true
        return HandleOutcome(selections: selections, transaction: nil, bufferChanged: false)
    }

    private func applyStep(_ step: UndoStep<Transaction, SelectionSet>) {
        for tx in step.edits {
            openFoldsForEdits(tx.edits)
            afterTransaction(tx)
        }
        selections = clamped(step.selection)
        movedSinceEdit = true
        goalColumn = nil
        if wrapMap != nil {
            let firstLine = buffer.lineOfChar(
                min(step.edits.first?.edits.first?.range.lowerBound ?? 0, buffer.lenChars))
            let removed = max(0, (wrapMap?.lineCount ?? 0) - firstLine)
            if var map = wrapMap {
                let lines = collectLines(firstLine, buffer.lineCount)
                let f = min(firstLine, map.lineCount)
                let rem = min(removed, map.lineCount - f)
                map.applyEdit(firstLine: f, removedLines: rem, newLines: lines)
                wrapMap = map
            }
        }
    }

    private func nowMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince(startTime) * 1000))
    }

    // MARK: Wrap

    public private(set) var wrapEnabledFlag = false
    public var wrapEnabled: Bool { config.wrapEnabled }

    public func setWrapEnabled(_ enabled: Bool) {
        var changed = false
        if config.wrapEnabled != enabled {
            config.wrapEnabled = enabled
            changed = true
        }
        if !enabled && wrapMap != nil {
            wrapMap = nil
            changed = true
        }
        if changed { wrapGeneration &+= 1 }
    }

    public func setShowGutter(_ show: Bool) { config.showGutter = show }
    public func setAbsoluteLineNumbers(_ absolute: Bool) { config.absoluteLineNumbers = absolute }
    public func setRelativeLineNumbers(_ relative: Bool) { config.relativeLineNumbers = relative }

    public var fontSize: Float { sanitizeFontSize(config.fontSize) }
    public func setFontSize(_ size: Float) {
        let s = sanitizeFontSize(size)
        let changed = config.fontSize.bitPattern != s.bitPattern
        config.fontSize = s
        if wrapMap != nil || changed {
            wrapMap = nil
            wrapGeneration &+= 1
        }
    }

    public var layoutCacheStats: CacheStats { cache.stats }

    public func collectLines(_ first: Int, _ end: Int) -> [String] {
        let e = min(end, buffer.lineCount)
        let f = min(first, e)
        var out: [String] = []
        for l in f..<e { out.append(buffer.line(l)) }
        return out
    }

    public func ensureWrapMap(textWidth: Float) {
        let context = activeLayoutContext
        ensureWrapMap(
            textWidth: textWidth,
            charAdvance: context.charAdvance,
            tabWidth: context.tabWidth)
    }

    /// Shared wrap-map builder for the default and direct CoreText frame
    /// paths. The map records the column advance and tab width it was built
    /// with so a CoreText font's advance, a shaper change, or a tab-width
    /// change cannot reuse a stale wrap segmentation. Display/hit-test
    /// helpers pass the active layout context's advance and tab width so
    /// they reuse the last rendered frame's wrap map instead of rebuilding
    /// it with the default Monospace advance.
    func ensureWrapMap(textWidth: Float, charAdvance: Float, tabWidth: Int? = nil) {
        if !config.wrapEnabled {
            if wrapMap != nil {
                wrapMap = nil
                wrapGeneration &+= 1
            }
            return
        }
        let advance: Float = charAdvance.isFinite && charAdvance > 0 ? charAdvance : 0
        let tabWidth = max(1, tabWidth ?? config.tabWidth)
        if let map = wrapMap, wrapTextWidth.bitPattern == textWidth.bitPattern,
            wrapCharAdvanceBits == advance.bitPattern,
            wrapTabWidth == tabWidth,
            map.lineCount == buffer.lineCount
        {
            return
        }
        let provider = MonospaceWidth(Double(advance), Double(Float(tabWidth) * advance))
        let lines = collectLines(0, buffer.lineCount)
        wrapMap = WrapMap(
            config: WrapConfig(width: Double(max(0, textWidth)), provider: provider), lines: lines)
        wrapTextWidth = textWidth
        wrapCharAdvanceBits = advance.bitPattern
        wrapTabWidth = tabWidth
        wrapGeneration &+= 1
    }

    func ensureCoreTextShaper() -> CoreTextMonospaceShaper {
        let tabWidth = max(1, config.tabWidth)
        if let shaper = coreTextShaper, shaper.tabWidth == tabWidth {
            return shaper
        }
        let created = CoreTextMonospaceShaper(tabWidth: tabWidth)
        coreTextShaper = created
        return created
    }

    func coreTextFontEntry(
        for font: CTFont,
        shaper: CoreTextMonospaceShaper
    ) -> CoreTextFontCacheEntry {
        if let cached = coreTextFontCache, CFEqual(cached.font, font) {
            return cached
        }
        let entry = CoreTextFontCacheEntry(
            font: font,
            advance: shaper.charAdvance(for: font),
            fontMetrics: shaper.fontMetrics(font),
            fontSize: sanitizeFontSize(Float(CTFontGetSize(font))))
        coreTextFontCache = entry
        return entry
    }

    private func resyncWrap(firstLinePre: Int, removedLinesPre: Int, postEndChar: Int) {
        guard var map = wrapMap else { return }
        let endChar = min(postEndChar, buffer.lenChars)
        let lastLinePost = buffer.lineOfChar(endChar)
        let newLines = collectLines(firstLinePre, lastLinePost + 1)
        let f = min(firstLinePre, map.lineCount)
        let rem = min(removedLinesPre, map.lineCount - f)
        map.applyEdit(firstLine: f, removedLines: rem, newLines: newLines)
        wrapMap = map
    }
}

// MARK: - IME marked-text composition (preview / cancel / one-undo commit)

extension Editor {
    /// Whether an IME marked-text composition is active.
    public var isComposingMarkedText: Bool { activeComposition != nil }

    /// Current char range occupied by the active composition, if any.
    public var markedCompositionRange: Range<Int>? { activeComposition?.currentRange }

    /// Current marked text, if any.
    public var markedCompositionText: String? { activeComposition?.currentText }

    /// Previews one IME composition replacement without recording undo.
    /// The first call replaces `range`, captures the pre-composition
    /// selection/content, and opens the composition; repeated/nested
    /// calls replace the active composition span (the active span is
    /// authoritative, so a stale `range` or a nested start cannot create
    /// a second composition or a second undo branch). Buffer versions
    /// advance on each step so input delegates observe the change, while
    /// `transaction` stays nil and the undo tree is untouched.
    @discardableResult
    public func updateMarkedComposition(
        replacing range: Range<Int>, with text: String,
        selectionsAfter: SelectionSet
    ) throws -> HandleOutcome {
        if let active = activeComposition {
            let editRange = active.currentRange
            let changed = try applyCompositionPreview(
                replacing: editRange, with: text, selectionsAfter: selectionsAfter)
            let newUpper = editRange.lowerBound + text.unicodeScalars.count
            activeComposition = ActiveComposition(
                originalRange: active.originalRange,
                replacedText: active.replacedText,
                selectionsBefore: active.selectionsBefore,
                foldStateBefore: active.foldStateBefore,
                currentRange: editRange.lowerBound..<newUpper,
                currentText: text)
            return HandleOutcome(
                selections: selections, transaction: nil, bufferChanged: changed)
        }
        try validateCompositionRange(range)
        let before = selections
        let foldsBefore = foldState
        let replaced = buffer.slice(range)
        let changed = try applyCompositionPreview(
            replacing: range, with: text, selectionsAfter: selectionsAfter)
        let newUpper = range.lowerBound + text.unicodeScalars.count
        activeComposition = ActiveComposition(
            originalRange: range,
            replacedText: replaced,
            selectionsBefore: before,
            foldStateBefore: foldsBefore,
            currentRange: range.lowerBound..<newUpper,
            currentText: text)
        return HandleOutcome(
            selections: selections, transaction: nil, bufferChanged: changed)
    }

    /// UTF-16 selection convenience for `updateMarkedComposition`: maps
    /// the platform's `selectedRange16` inside the newly marked text to
    /// scalar offsets, clamps stale ranges, and snaps mid-surrogate
    /// offsets to the scalar start. The caret (`head`) lands at the
    /// selection end, matching UITextInput's selection orientation.
    @discardableResult
    public func updateMarkedComposition(
        replacing range: Range<Int>, with text: String,
        selectedRange16: NSRange
    ) throws -> HandleOutcome {
        let start = activeComposition?.currentRange.lowerBound ?? range.lowerBound
        let map = ScalarUTF16Map(text)
        let clamped = map.clampedSelection(selectedRange16)
        let lower = map.charIndex(forUTF16Offset: clamped.location)
        let upper = map.charIndex(forUTF16Offset: clamped.location + clamped.length)
        let selection = SelectionSet([Selection(anchor: start + lower, head: start + upper)])
        return try updateMarkedComposition(
            replacing: range, with: text, selectionsAfter: selection)
    }

    /// Commits the active composition as exactly one standalone undo
    /// transaction covering the whole composition. `selectionsBefore`
    /// is the pre-composition selection and `selectionsAfter` is the
    /// live composition selection; no preview step enters the undo tree.
    /// Fold state revealed or remapped by preview stays coherent with
    /// the committed text (unlike cancel, commit keeps it). No-op when
    /// not composing, and an empty composition (no chars replaced or
    /// inserted) records no branch.
    @discardableResult
    public func commitMarkedComposition() -> HandleOutcome {
        guard let active = activeComposition else {
            return HandleOutcome(
                selections: selections, transaction: nil, bufferChanged: false)
        }
        activeComposition = nil
        let forwardIsEmpty =
            active.originalRange.isEmpty && active.currentText.isEmpty
        guard !forwardIsEmpty else {
            return HandleOutcome(
                selections: selections, transaction: nil, bufferChanged: false)
        }
        let currentStart = active.originalRange.lowerBound
        let tx = Transaction(
            edits: [Edit(range: active.originalRange, text: active.currentText)],
            inverseEdits: [
                Edit(
                    range: currentStart..<active.currentRange.upperBound,
                    text: active.replacedText)
            ],
            selectionsBefore: active.selectionsBefore,
            selectionsAfter: selections)
        do {
            _ = try undo.record(
                tx, selectionBefore: tx.selectionsBefore,
                selectionAfter: tx.selectionsAfter,
                atMs: nowMs(), options: .standalone)
        } catch {
            assertionFailure("standalone composition transaction must record: \(error)")
            return HandleOutcome(
                selections: selections, transaction: nil, bufferChanged: false)
        }
        movedSinceEdit = false
        goalColumn = nil
        return HandleOutcome(
            selections: selections, transaction: tx, bufferChanged: false)
    }

    /// Ends an active composition (if any) keeping its marked text and
    /// registering the single commit undo step. Explicit non-IME
    /// commands call this before running so their edits/selections never
    /// land inside or merge with the composition step.
    public func commitMarkedCompositionIfNeeded() {
        if activeComposition != nil { _ = commitMarkedComposition() }
    }

    /// Cancels an active composition: removes the marked span, restores
    /// replaced text, the pre-composition selection, and the fold state
    /// snapshot taken when composition began while keeping the fold
    /// version monotonic, and records no undo branch or preview
    /// transaction. No-op when not composing.
    @discardableResult
    public func cancelMarkedComposition() -> HandleOutcome {
        guard let active = activeComposition else {
            return HandleOutcome(
                selections: selections, transaction: nil, bufferChanged: false)
        }
        activeComposition = nil
        var changed = false
        do {
            changed = try applyCompositionPreview(
                replacing: active.currentRange, with: active.replacedText,
                selectionsAfter: active.selectionsBefore)
        } catch {
            assertionFailure("composition cancel edit must stay in bounds: \(error)")
        }
        // Preview edits may have revealed or remapped folds; cancel
        // restores the pre-composition fold snapshot semantically while
        // keeping foldState.version monotonic for version-keyed caches.
        foldState.restoreSnapshot(active.foldStateBefore)
        selections = clamped(active.selectionsBefore)
        return HandleOutcome(
            selections: selections, transaction: nil, bufferChanged: changed)
    }

    private func validateCompositionRange(_ range: Range<Int>) throws {
        let len = buffer.lenChars
        if range.lowerBound < 0 || range.upperBound > len
            || range.lowerBound > range.upperBound
        {
            let offset =
                range.lowerBound < 0
                ? range.lowerBound
                : (range.upperBound > len ? range.upperBound : range.lowerBound)
            throw EditError.selectionOutOfBounds(offset: offset, lenChars: len)
        }
    }

    /// Applies one composition preview replacement to the live buffer
    /// without recording undo, mirroring `applyEdit`'s fold/wrap/
    /// selection-clamp bookkeeping so presentation state stays coherent.
    private func applyCompositionPreview(
        replacing range: Range<Int>, with text: String,
        selectionsAfter: SelectionSet
    ) throws -> Bool {
        try validateCompositionRange(range)
        let len = buffer.lenChars
        let firstLinePre = buffer.lineOfChar(min(range.lowerBound, len))
        let lastLinePre = buffer.lineOfChar(min(range.upperBound, len))
        let removedLinesPre = lastLinePre + 1 - firstLinePre
        let outcome: EditOutcome
        if foldState.ranges.isEmpty {
            outcome = try EditEngine.replaceRange(
                &buffer, range: range, text: text,
                before: selections, after: selectionsAfter)
        } else {
            var preview = buffer.snapshot()
            outcome = try EditEngine.replaceRange(
                &preview, range: range, text: text,
                before: selections, after: selectionsAfter)
            openFoldsForEdits(outcome.transaction.edits)
            afterTransaction(outcome.transaction)
        }
        selections = clamped(selectionsAfter)
        let changed = !outcome.transaction.isEmpty
        if changed {
            let postEnd = range.lowerBound + text.unicodeScalars.count
            resyncWrap(
                firstLinePre: firstLinePre,
                removedLinesPre: removedLinesPre,
                postEndChar: postEnd)
        }
        return changed
    }
}

/// Internal find replacement helper shared with Editor.
func replaceAllInternal(
    _ buffer: inout Buffer, _ matches: [FindMatch], _ pattern: String,
    _ options: FindOptions, _ replacement: String
) throws -> ReplaceOutcome {
    try replaceMatches(&buffer, matches, pattern, options, replacement)
}
