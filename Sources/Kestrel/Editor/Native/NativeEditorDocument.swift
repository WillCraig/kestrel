import Foundation
import KestrelBuffer
import KestrelEditor
import KestrelSyntax
import KestrelTheme

/// U1a single-document authority foundation (architecture §6.7, cutover
/// plan Stage U1).
///
/// One `KestrelEditor.Editor` is the sole owner of a document's text,
/// selections, undo tree, saved baseline, pending async-save capture,
/// folds, syntax highlights and IME composition. This class owns exactly
/// one such editor per document and exposes projections/wrappers over it;
/// it never stores a second document string or a separate fold/undo
/// authority. The SwiftUI view/model cutover to this type is U1b/U1c.
///
/// `text` is computed from the live engine buffer and every mutation
/// must go through this wrapper (or the exposed engine for transitional
/// adapters such as the frame builder) so dirty tracking, folds and undo
/// stay coherent.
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

    /// Shell metadata identity. Mirrors `EditorDocument.id` (path-keyed)
    /// and can be re-pointed on rename by the future model.
    public var path: String

    public var id: String { path }

    private let engine: KestrelEditor.Editor

    /// The single engine authority owned by this document. Exposed
    /// read-only for transitional adapters and layout/frame projections.
    public var editor: KestrelEditor.Editor { engine }

    // MARK: - Initialization

    public init(
        path: String,
        text: String,
        baseline: SavedBaseline,
        config: EditorConfig = .default
    ) {
        self.path = path
        let editor = KestrelEditor.Editor(buffer: Buffer.fromText(text), config: config)
        switch baseline {
        case .currentText:
            break
        case .absent:
            editor.clearSavedBaseline()
        case .savedText(let saved):
            if saved != text {
                _ = editor.adoptSavedBaseline(text: saved)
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
        config: EditorConfig = .default
    ) {
        if let savedText {
            self.init(path: path, text: text, baseline: .savedText(savedText), config: config)
        } else if isDirty {
            self.init(path: path, text: text, baseline: .absent, config: config)
        } else {
            self.init(path: path, text: text, baseline: .currentText, config: config)
        }
    }

    // MARK: - Text projection

    /// Live document text, computed from the engine buffer. Never a
    /// stored second copy; callers must treat the returned `String` as
    /// an immutable value snapshot.
    public var text: String { engine.buffer.text }

    public var charCount: Int { engine.buffer.lenChars }
    public var utf16Count: Int { engine.buffer.lenUTF16 }
    public var lineCount: Int { engine.buffer.lineCount }

    /// Independent value snapshot of the engine buffer.
    public func snapshot() -> Buffer { engine.snapshot() }

    /// Serialized buffer bytes in the buffer's loaded encoding/BOM.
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
        try engine.handle(.setSelections(selections))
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
        try engine.handle(.move(motion))
    }

    // MARK: - Editing and undo

    @discardableResult
    public func handle(_ command: KestrelEditor.EditorCommand) throws -> HandleOutcome {
        try engine.handle(command)
    }

    @discardableResult
    public func insertText(_ text: String) throws -> HandleOutcome {
        try engine.handle(.insertText(text))
    }

    @discardableResult
    public func paste(_ text: String) throws -> HandleOutcome {
        try engine.handle(.paste(text))
    }

    @discardableResult
    public func backspace() throws -> HandleOutcome {
        try engine.handle(.backspace)
    }

    @discardableResult
    public func deleteForward() throws -> HandleOutcome {
        try engine.handle(.deleteForward)
    }

    @discardableResult
    public func insertNewline() throws -> HandleOutcome {
        try engine.handle(.insertNewline)
    }

    @discardableResult
    public func replaceRange(
        _ range: Range<Int>,
        with text: String,
        selectionsAfter: SelectionSet,
        groupableTyping: Bool = false
    ) throws -> HandleOutcome {
        try engine.applyReplaceRange(
            range, text, selectionsAfter: selectionsAfter, groupableTyping: groupableTyping)
    }

    @discardableResult
    public func replaceHunks(
        _ hunks: [Edit],
        selectionsAfter: SelectionSet,
        groupableTyping: Bool = false
    ) throws -> HandleOutcome {
        try engine.applyReplaceHunks(
            hunks, selectionsAfter: selectionsAfter, groupableTyping: groupableTyping)
    }

    @discardableResult
    public func undo() throws -> HandleOutcome {
        try engine.handle(.undo)
    }

    @discardableResult
    public func redo() throws -> HandleOutcome {
        try engine.handle(.redo)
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

    public func markSaved() {
        engine.markSaved()
    }

    public func discardPendingSave() {
        engine.discardPendingSave()
    }

    public func clearSavedBaseline() {
        engine.clearSavedBaseline()
    }

    @discardableResult
    public func adoptSavedBaseline(text: String) -> Bool {
        engine.adoptSavedBaseline(text: text)
    }

    @discardableResult
    public func adoptSavedBaseline(bytes: [UInt8]) -> Bool {
        engine.adoptSavedBaseline(bytes: bytes)
    }

    /// Classifies the document's backing bytes against its saved
    /// baseline and live buffer using the engine's content fingerprint
    /// (replacing the shell `CoreExternalClassifier`/`ExternalChangePlanner`
    /// split for U1b).
    public func checkExternalChange(diskBytes: [UInt8]?) -> ExternalChangeVerdict {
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
        return foldVersion != before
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
        return foldVersion != before
    }

    @discardableResult
    public func clearFoldRanges() -> Bool {
        let before = foldVersion
        engine.clearFoldRanges()
        return foldVersion != before
    }

    @discardableResult
    public func setFoldEnabled(_ enabled: Bool) -> Bool {
        let before = foldVersion
        engine.setFoldEnabled(enabled)
        return foldVersion != before
    }

    @discardableResult
    public func setFoldlevel(_ level: Int32) -> Bool {
        let before = foldVersion
        engine.setFoldlevel(level)
        return foldVersion != before
    }

    @discardableResult
    public func revealLine(_ line: Int) -> Bool {
        let before = foldVersion
        engine.revealLine(line)
        return foldVersion != before
    }

    @discardableResult
    public func adoptFoldClosedState(
        manual: [FoldKey: Bool], foldlevel: Int32, enabled: Bool
    ) -> Bool {
        let before = foldVersion
        engine.adoptFoldClosedState(manual: manual, foldlevel: foldlevel, enabled: enabled)
        return foldVersion != before
    }

    /// Display-row projections backed by the engine's fold/wrap display
    /// map; no duplicate app-side `FoldDisplayMap` authority.
    public func displayRowCount(widthPoints: Float) -> Int {
        engine.displayRowCount(widthPoints: widthPoints)
    }

    public func logicalLineForDisplayRow(_ row: Int, widthPoints: Float) -> Int? {
        engine.logicalLineForDisplayRow(row, widthPoints: widthPoints)
    }

    public func displayRowForLogicalLine(_ line: Int, widthPoints: Float) -> Int? {
        engine.displayRowForLogicalLine(line, widthPoints: widthPoints)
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
        try engine.findNextMatch(pattern, options, wrap: wrap)
    }

    @discardableResult
    public func findPrevMatch(
        _ pattern: String, _ options: KestrelEditor.FindOptions = .default, wrap: Bool
    ) throws -> KestrelEditor.FindMatch? {
        try engine.findPrevMatch(pattern, options, wrap: wrap)
    }

    @discardableResult
    public func replaceNextMatch(
        _ pattern: String,
        _ options: KestrelEditor.FindOptions = .default,
        _ replacement: String,
        wrap: Bool
    ) throws -> Int {
        try engine.replaceNextMatch(pattern, options, replacement, wrap: wrap)
    }

    @discardableResult
    public func replaceAllMatches(
        _ pattern: String,
        _ options: KestrelEditor.FindOptions = .default,
        _ replacement: String
    ) throws -> Int {
        try engine.replaceAllMatches(pattern, options, replacement)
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
        try engine.updateMarkedComposition(
            replacing: range, with: text, selectionsAfter: selectionsAfter)
    }

    @discardableResult
    public func updateMarkedComposition(
        replacing range: Range<Int>,
        with text: String,
        selectedRange16: NSRange
    ) throws -> HandleOutcome {
        try engine.updateMarkedComposition(
            replacing: range, with: text, selectedRange16: selectedRange16)
    }

    /// UIKit-style composition update: replaces the active marked span,
    /// or the current primary selection when composition has not begun.
    @discardableResult
    public func updateMarkedComposition(
        with text: String,
        selectedRange16: NSRange
    ) throws -> HandleOutcome {
        let range = engine.markedCompositionRange ?? primarySelectionRange ?? 0..<0
        return try engine.updateMarkedComposition(
            replacing: range, with: text, selectedRange16: selectedRange16)
    }

    @discardableResult
    public func commitMarkedComposition() -> HandleOutcome {
        engine.commitMarkedComposition()
    }

    public func commitMarkedCompositionIfNeeded() {
        engine.commitMarkedCompositionIfNeeded()
    }

    @discardableResult
    public func cancelMarkedComposition() -> HandleOutcome {
        engine.cancelMarkedComposition()
    }
}
