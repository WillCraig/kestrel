// Editor-backed single-authority Vim session bridge (Wave 2 cutover
// adapter). `KestrelEditor.Editor` owns the buffer text, selections,
// undo tree, dirty baseline and folds; `VimState` runs the Vim key
// state machine against a mirror and every text change is committed
// to the Editor as minimal scalar-offset `Edit` hunks via
// `Editor.applyReplaceHunks` (or `Editor.handle` for undo/redo).
//
// Coordinate contract: `KestrelBuffer.Buffer` "char" offsets are
// Unicode scalar offsets (validated by `Buffer.lenChars` /
// `charToUTF16` / `utf16ToChar`); `VimState` offsets are also Unicode
// scalar offsets, so buffer/selection/Vim offsets map 1:1. UTF-16
// conversions are explicit at the API boundary (`cursorUTF16`,
// `setCursorUTF16`) for AppKit/UIKit consumers. CRLF is preserved as
// the two scalars `\r\n`; Vim's line helpers treat it as one break.
import Foundation
import KestrelEditor

/// Outcome of one `EditorVimSession` feed/sync call.
public struct VimSessionResult: Equatable {
    /// Current Vim mode.
    public var mode: Mode
    /// Cursor as a Unicode scalar offset into `editor.buffer`.
    public var cursor: Int
    /// Cursor as a UTF-16 code-unit offset (explicit conversion).
    public var cursorUTF16: Int
    /// Editor selections after the call (single cursor mirrors `cursor`).
    public var selections: SelectionSet
    /// Vim visual/select ranges in Unicode scalar offsets (empty outside
    /// visual/select modes).
    public var visualSelections: [Range<Int>]
    /// Vim effects emitted by this call (messages, shell commands, ...).
    public var effects: [VimEffect]
    /// Minimal scalar-offset `Edit` patches applied to `editor.buffer`
    /// during this call, in ascending old-text offset order. Undo/redo
    /// reports the net patch the Editor transaction produced.
    public var appliedEdits: [Edit]
    /// Whether the Editor buffer text changed during this call.
    public var bufferChanged: Bool
    /// Vim mode/status line text (`-- INSERT --`, `-- d --`, ...).
    public var statusText: String
    /// Pending ex (`:cmd`) or search (`/pat`, `?pat`) input, when open.
    public var pendingCommand: String?
    /// Buffered mapping prefix keys, when any.
    public var pendingMapping: [Key]
    /// Non-nil only if the Editor rejected an edit patch (should not
    /// happen for valid Vim state transitions).
    public var error: String?
    /// `editor.buffer.version` after the call.
    public var editorVersion: UInt64
    /// `VimState` text version after the call.
    public var textVersion: UInt64

    public init(
        mode: Mode, cursor: Int, cursorUTF16: Int, selections: SelectionSet,
        visualSelections: [Range<Int>], effects: [VimEffect],
        appliedEdits: [Edit], bufferChanged: Bool, statusText: String,
        pendingCommand: String?, pendingMapping: [Key], error: String?,
        editorVersion: UInt64, textVersion: UInt64
    ) {
        self.mode = mode
        self.cursor = cursor
        self.cursorUTF16 = cursorUTF16
        self.selections = selections
        self.visualSelections = visualSelections
        self.effects = effects
        self.appliedEdits = appliedEdits
        self.bufferChanged = bufferChanged
        self.statusText = statusText
        self.pendingCommand = pendingCommand
        self.pendingMapping = pendingMapping
        self.error = error
        self.editorVersion = editorVersion
        self.textVersion = textVersion
    }
}

public final class EditorVimSession {
    public let editor: Editor
    /// Underlying Vim state. Exposed for option/config/read introspection;
    /// callers should drive input through this session so the Editor
    /// remains the single text/undo authority.
    public let vimState: VimState

    private var lastSeenEditorVersion: UInt64
    private var lastSeenEditorEpoch: UInt64
    private var externalEdits: [Edit] = []
    private var externalBufferChanged = false
    private var externalError: String?

    public init(editor: Editor, options: VimOptions = VimOptions(), filename: String? = nil) {
        self.editor = editor
        self.vimState = VimState(editor.buffer.text)
        self.vimState.setOptions(options)
        if let filename = filename { self.vimState.setFilename(filename) }
        self.vimState.modified = editor.isDirty
        // Seed the Vim cursor from the Editor's existing selection head
        // without mutating the Editor: attaching Vim to an editor with a
        // preserved selection must not collapse that selection at init.
        let initialHead = editor.buffer.clampCharOffset(
            editor.selections.asSlice.first?.head ?? 0)
        if initialHead > 0 {
            self.vimState.setCursor(initialHead)
        }
        self.lastSeenEditorVersion = editor.buffer.version
        self.lastSeenEditorEpoch = editor.bufferEpoch
        self.vimState.externalUndoHandler = { [weak self] redo in
            guard let self = self else { return false }
            return self.handleExternalUndo(redo: redo)
        }
    }

    // MARK: - Public pass-through configuration

    public var options: VimOptions {
        get { vimState.options }
        set { vimState.setOptions(newValue) }
    }

    public func setOptions(_ options: VimOptions) { vimState.setOptions(options) }

    @discardableResult
    public func loadIdeavimrc(_ text: String) -> [Diagnostic] {
        vimState.loadIdeavimrc(text)
    }

    @discardableResult
    public func loadShippedIdeavimrc() -> [Diagnostic] {
        vimState.loadShippedIdeavimrc()
    }

    public func applyConfig(_ config: VimConfig) { vimState.applyConfig(config) }

    public func setIndentProvider(_ provider: VimIndentProvider?) {
        vimState.setIndentProvider(provider)
    }

    @discardableResult
    public func setFoldRows(
        _ folds: [(start: Int, end: Int)],
        closed: Bool = true
    ) -> Bool {
        let ok = vimState.setFoldRows(folds, closed: closed)
        if ok { syncEditorSelection() }
        return ok
    }

    public func setHiddenFoldLines(_ ranges: [Range<Int>], epoch: UInt64 = 0) {
        vimState.setHiddenFoldLines(ranges, epoch: epoch)
        syncEditorSelection()
    }

    public func setFoldState(_ state: FoldState) {
        vimState.setFoldState(state)
        syncEditorSelection()
    }

    public func setFilename(_ name: String) { vimState.setFilename(name) }
    public func setShiftwidth(_ n: Int) { vimState.setShiftwidth(n) }
    public func setCommentstring(_ value: String) { vimState.setCommentstring(value) }
    public func setWorkspaceRoot(_ root: String?) {
        vimState.setWorkspaceRoot(root ?? "")
    }

    @discardableResult
    public func setPageLines(_ lines: Int) -> Bool {
        guard lines > 0 else { return false }
        vimState.setPageLines(lines)
        return true
    }

    @discardableResult
    public func setWrapWidthColumns(_ columns: Int) -> Bool {
        guard columns >= 0 else { return false }
        vimState.setWrapWidth(columns)
        return true
    }

    public func setEasymotionOverlay(_ enabled: Bool) {
        vimState.setEasymotionOverlay(enabled)
    }

    public func markSaved() { vimState.markSaved() }
    public func markModified() { vimState.markModified() }

    // MARK: - Cursor / coordinate helpers

    /// Current cursor as a Unicode scalar offset (same as Editor char offset).
    public var cursor: Int {
        get { min(max(0, vimState.cursor), editor.buffer.lenChars) }
        set { _ = setCursor(newValue) }
    }

    /// Current cursor converted to UTF-16 code units.
    public func cursorUTF16() -> Int {
        editor.buffer.charToUTF16(cursor)
    }

    @discardableResult
    public func setCursor(_ scalarOffset: Int) -> VimSessionResult {
        syncFromEditorIfNeeded()
        let clamped = editor.buffer.clampCharOffset(scalarOffset)
        if vimState.mode == .insert || vimState.mode == .replace {
            vimState.setCursorExact(clamped)
        } else {
            vimState.setCursor(clamped)
        }
        syncEditorSelection()
        return currentResult()
    }

    @discardableResult
    public func setCursorUTF16(_ utf16Offset: Int) -> VimSessionResult {
        let scalar = editor.buffer.utf16ToChar(utf16Offset)
        return setCursor(scalar)
    }

    // MARK: - External sync

    /// Pulls the Editor's current text/selection into the Vim mirror when
    /// the host mutated the Editor outside this session. Never mutates the
    /// Editor buffer, its undo tree, or its dirty baseline.
    private func syncFromEditorIfNeeded() {
        let text = editor.buffer.text
        let structuralChange =
            editor.buffer.version != lastSeenEditorVersion
            || editor.bufferEpoch != lastSeenEditorEpoch
        if structuralChange || text != vimState.text {
            let head = editor.selections.asSlice.first?.head ?? 0
            let scalar = editor.buffer.clampCharOffset(head)
            vimState.replaceText(text, cursor: scalar)
            if vimState.mode != .insert && vimState.mode != .replace {
                vimState.setCursor(scalar)
            }
            lastSeenEditorVersion = editor.buffer.version
            lastSeenEditorEpoch = editor.bufferEpoch
        } else if let primary = editor.selections.asSlice.first {
            let scalar = editor.buffer.clampCharOffset(primary.head)
            if scalar != vimState.cursor {
                if vimState.mode == .insert || vimState.mode == .replace {
                    vimState.setCursorExact(scalar)
                } else {
                    vimState.setCursor(scalar)
                }
            }
        }
        vimState.modified = editor.isDirty
    }

    /// Explicit external-sync entry point for hosts that need a result
    /// snapshot without feeding a key.
    @discardableResult
    public func syncFromEditor() -> VimSessionResult {
        syncFromEditorIfNeeded()
        syncEditorSelection()
        return currentResult()
    }

    // MARK: - Feeding

    @discardableResult
    public func feed(_ key: Key) -> VimSessionResult {
        syncFromEditorIfNeeded()
        let preText = editor.buffer.text
        let preInsert =
            vimState.mode == .insert || vimState.mode == .replace
            || vimState.insertSession != nil
        let effects = vimState.feedKey(key)
        return finishFeed(preText: preText, wasInsert: preInsert, effects: effects)
    }

    @discardableResult
    public func feed(_ keys: [Key]) -> VimSessionResult {
        var effects: [VimEffect] = []
        var edits: [Edit] = []
        var changed = false
        var error: String?
        for key in keys {
            let r = feed(key)
            effects.append(contentsOf: r.effects)
            edits.append(contentsOf: r.appliedEdits)
            changed = changed || r.bufferChanged
            if error == nil { error = r.error }
        }
        var out = currentResult()
        out.effects = effects
        out.appliedEdits = edits
        out.bufferChanged = changed
        out.error = error
        return out
    }

    @discardableResult
    public func feed(_ notation: String) -> VimSessionResult {
        feed(parseKeys(notation))
    }

    @discardableResult
    public func feedAt(_ key: Key, _ atMs: UInt64) -> VimSessionResult {
        syncFromEditorIfNeeded()
        let preText = editor.buffer.text
        let preInsert =
            vimState.mode == .insert || vimState.mode == .replace
            || vimState.insertSession != nil
        let effects = vimState.feedKeyAt(key, atMs)
        return finishFeed(preText: preText, wasInsert: preInsert, effects: effects)
    }

    @discardableResult
    public func poll(atMs: UInt64) -> VimSessionResult {
        syncFromEditorIfNeeded()
        let preText = editor.buffer.text
        let preInsert =
            vimState.mode == .insert || vimState.mode == .replace
            || vimState.insertSession != nil
        let effects = vimState.pollAt(atMs)
        return finishFeed(preText: preText, wasInsert: preInsert, effects: effects)
    }

    /// Convenience: run one ex command line (`"s/a/b/g"` or `":s/a/b/g"`).
    @discardableResult
    public func runEx(_ command: String) -> VimSessionResult {
        let trimmed = command.hasPrefix(":") ? command : ":" + command
        return feed(trimmed + "<CR>")
    }

    // MARK: - Undo / redo (Editor single authority)

    @discardableResult
    public func undo() -> VimSessionResult {
        syncFromEditorIfNeeded()
        let effects = vimState.feedKey(.char("u"))
        return finishFeed(preText: editor.buffer.text, wasInsert: false, effects: effects)
    }

    @discardableResult
    public func redo() -> VimSessionResult {
        syncFromEditorIfNeeded()
        let effects = vimState.feedKey(.ctrl("r"))
        return finishFeed(preText: editor.buffer.text, wasInsert: false, effects: effects)
    }

    private func handleExternalUndo(redo: Bool) -> Bool {
        let oldText = editor.buffer.text
        do {
            let outcome = try editor.handle(redo ? .redo : .undo)
            lastSeenEditorVersion = editor.buffer.version
            lastSeenEditorEpoch = editor.bufferEpoch
            let newText = editor.buffer.text
            let head = editor.buffer.clampCharOffset(
                outcome.selections.asSlice.first?.head ?? 0)
            vimState.replaceText(newText, cursor: head)
            if vimState.mode != .insert && vimState.mode != .replace {
                vimState.setCursor(head)
            }
            let edits = scalarDiffEdits(old: oldText, new: newText)
            externalEdits.append(contentsOf: edits)
            externalBufferChanged = externalBufferChanged || outcome.bufferChanged
            vimState.modified = editor.isDirty
            return true
        } catch {
            externalError = "\(error)"
            return false
        }
    }

    // MARK: - Applying Vim text changes to the Editor

    private func finishFeed(
        preText: String, wasInsert: Bool,
        effects: [VimEffect]
    ) -> VimSessionResult {
        let postInsert =
            vimState.mode == .insert || vimState.mode == .replace
            || vimState.insertSession != nil
        var applied: [Edit] = externalEdits
        var changed = externalBufferChanged
        externalEdits = []
        externalBufferChanged = false
        let error = externalError
        externalError = nil
        if editor.buffer.text != vimState.text {
            let oldText = editor.buffer.text
            let newText = vimState.text
            let edits = scalarDiffEdits(old: oldText, new: newText)
            if !edits.isEmpty {
                let groupable = wasInsert || postInsert
                let selectionsAfter = selectionSetForState(newLength: newText.unicodeScalars.count)
                do {
                    let outcome = try editor.applyReplaceHunks(
                        edits, selectionsAfter: selectionsAfter, groupableTyping: groupable)
                    if outcome.bufferChanged {
                        changed = true
                        applied.append(contentsOf: edits)
                    }
                    lastSeenEditorVersion = editor.buffer.version
                    lastSeenEditorEpoch = editor.bufferEpoch
                } catch {
                    // Roll the Vim mirror back to the Editor to avoid drift.
                    let head = editor.selections.asSlice.first?.head ?? 0
                    vimState.replaceText(editor.buffer.text, cursor: head)
                    var r = currentResult()
                    r.effects = effects
                    r.appliedEdits = applied
                    r.bufferChanged = changed
                    r.error = "\(error)"
                    return r
                }
            } else {
                syncEditorSelection()
            }
        } else {
            syncEditorSelection()
        }
        if (wasInsert || postInsert) && !postInsert {
            editor.flushUndoGroup()
        }
        lastSeenEditorVersion = editor.buffer.version
        lastSeenEditorEpoch = editor.bufferEpoch
        var result = currentResult()
        result.effects = effects
        result.appliedEdits = applied
        result.bufferChanged = changed
        result.error = error
        _ = preText
        return result
    }

    private func selectionSetForState(newLength: Int) -> SelectionSet {
        let clamped = min(max(0, vimState.cursor), max(0, newLength))
        return SelectionSet([.cursor(clamped)])
    }

    private func syncEditorSelection() {
        let desired = selectionSetForState(newLength: editor.buffer.lenChars)
        if editor.selections != desired {
            _ = try? editor.handle(.setSelections(desired))
        }
    }

    private func currentResult() -> VimSessionResult {
        let cursor = min(max(0, vimState.cursor), editor.buffer.lenChars)
        let pendingCommand: String? = {
            if let ex = vimState.exInput() { return ":" + ex }
            if let (dir, buf) = vimState.searchInput() {
                return (dir == .forward ? "/" : "?") + buf
            }
            return nil
        }()
        return VimSessionResult(
            mode: vimState.mode, cursor: cursor,
            cursorUTF16: editor.buffer.charToUTF16(cursor),
            selections: editor.selections,
            visualSelections: vimState.visualSelections(),
            effects: [], appliedEdits: [], bufferChanged: false,
            statusText: vimState.statusText,
            pendingCommand: pendingCommand,
            pendingMapping: vimState.pendingMapping(),
            error: nil,
            editorVersion: editor.buffer.version,
            textVersion: vimState.textVersionValue())
    }
}

/// Converts a scalar-level diff into `KestrelEditor.Edit` patches with
/// Unicode scalar offsets (Editor's char offsets). `KestrelEditor.diffHunks`
/// reports hunk ranges in UTF-8 byte offsets, which are mapped to scalar
/// indices at scalar boundaries here.
func scalarDiffEdits(old: String, new: String) -> [Edit] {
    if old == new { return [] }
    let hunks = diffHunks(old, new)
    if hunks.isEmpty { return [] }
    let oldScalars = Array(old.unicodeScalars)
    let newScalars = Array(new.unicodeScalars)
    func byteToScalarMap(_ scalars: [Unicode.Scalar]) -> [Int: Int] {
        var map: [Int: Int] = [0: 0]
        var byte = 0
        for (i, sc) in scalars.enumerated() {
            byte += sc.utf8.count
            map[byte] = i + 1
        }
        return map
    }
    let oldMap = byteToScalarMap(oldScalars)
    let newMap = byteToScalarMap(newScalars)
    func scalarIndex(_ map: [Int: Int], _ byte: Int, _ count: Int) -> Int {
        if let exact = map[byte] { return exact }
        var best = 0
        var bestByte = -1
        for (b, idx) in map where b <= byte && b > bestByte {
            bestByte = b
            best = idx
        }
        return min(best, count)
    }
    var edits: [Edit] = []
    for h in hunks {
        let oldLo = scalarIndex(oldMap, h.old.lowerBound, oldScalars.count)
        let oldHi = scalarIndex(oldMap, h.old.upperBound, oldScalars.count)
        let newLo = scalarIndex(newMap, h.new.lowerBound, newScalars.count)
        let newHi = scalarIndex(newMap, h.new.upperBound, newScalars.count)
        let text = String(String.UnicodeScalarView(newScalars[newLo..<newHi]))
        edits.append(Edit(range: oldLo..<max(oldLo, oldHi), text: text))
    }
    return edits
}
