import Foundation
import KestrelEditor
import KestrelVim
import UIKit

/// Owns the Vim session for one editor view (issue #16, migrated onto
/// `EditorVimSession` in issue #183): feeds keys through the
/// `EditorVimSession` bound to the document's single `Editor`
/// authority, caches the last shell snapshot, and mirrors cmdline
/// submissions for the `:history` listing (the engine owns recall).
/// The view applies snapshots to itself (`MetalEditorView+Vim`); this
/// type holds no UIKit state so the routing/history logic stays
/// unit-testable. There is no shell-side copy of the document text.
public final class VimController {
    /// The Editor-backed single-authority Vim session.
    public let session: EditorVimSession
    public private(set) var lastSnapshot: VimSnapshot?
    public private(set) var exHistory = CmdlineHistoryNavigator()
    public private(set) var searchHistory = CmdlineHistoryNavigator()

    /// The unnamed register's text as last seen (for clipboard sync:
    /// with `clipboard=unnamedplus` in Will's config, yanks/deletes
    /// land here and the shell mirrors them to `UIPasteboard`).
    public private(set) var lastUnnamedRegisterText: String?

    /// Effects produced by the last feed/poll, drained by the next
    /// snapshot build.
    private var pendingEffects: [VimEffect] = []
    /// True when a session feed/poll changed the Editor buffer since
    /// the view last applied a snapshot (the view must notify the
    /// document observers because `EditorVimSession` writes the
    /// `Editor` directly).
    private var engineBufferChanged = false
    private var lastSyncedFoldVersion: UInt64?

    public init(editor: Editor, filename: String? = nil) {
        let session = EditorVimSession(editor: editor, filename: filename)
        self.session = session
        // The engine is created with Will's shipped ideavimrc by default
        // (the shipped config enables highlightedyank and the easymotion
        // overlay).
        _ = session.loadShippedIdeavimrc()
        session.setEasymotionOverlay(true)
        // Clipboard bridge (issue #41): with
        // `clipboard=unnamedplus` (Will's shipped config) the engine
        // reads/writes UIPasteboard directly, so puts see text copied
        // anywhere on the iPad. Dormant otherwise.
        VimSessionSupport.installClipboard(
            session: session,
            get: { UIPasteboard.general.string },
            set: { UIPasteboard.general.string = $0.isEmpty ? nil : $0 })
        lastSnapshot = VimSessionSupport.snapshot(session: session)
        lastUnnamedRegisterText = unnamedRegisterText(in: lastSnapshot)
    }

    public var isAlive: Bool { true }

    /// Monotonic millisecond clock for the engine's fake clock.
    public static func nowMilliseconds() -> UInt64 {
        VimSessionSupport.nowMilliseconds()
    }

    /// Whether a mapping prefix is buffered (the view polls the
    /// engine clock while true so timeouts fire: Insert `jj`, lone
    /// buffered keys, Which-Key pending).
    public var hasPendingMapping: Bool {
        !(lastSnapshot?.pendingKeys.isEmpty ?? true)
    }

    /// Whether the session changed the Editor buffer since the last
    /// call. The view uses this to notify `NativeEditorDocument`
    /// observers after direct Editor-session mutations.
    public func consumeEngineBufferChanged() -> Bool {
        let changed = engineBufferChanged
        engineBufferChanged = false
        return changed
    }

    /// Feeds one key and returns the new snapshot (also cached).
    /// Submitting a cmdline with Enter records it in history.
    @discardableResult
    public func feed(_ key: VimKey) -> VimSnapshot? {
        let cmdlineBefore = lastSnapshot?.cmdline
        let bufferBefore = cmdlineBefore?.buffer ?? ""
        let atMs = VimSessionSupport.nowMilliseconds()
        let engineKeys = VimSessionSupport.engineKeys(for: key)
        guard !engineKeys.isEmpty else { return refresh() }
        var effects: [VimEffect] = []
        var changed = false
        for engineKey in engineKeys {
            let result = session.feedAt(engineKey, atMs)
            effects.append(contentsOf: VimSessionSupport.mapEffects(result.effects))
            changed = changed || result.bufferChanged
        }
        if changed { engineBufferChanged = true }
        pendingEffects.append(contentsOf: effects)
        let snapshot = snapshotDrainingEffects()
        if key == .enter, let cmdlineBefore, snapshot.cmdline == nil {
            switch cmdlineBefore {
            case .ex: exHistory.push(bufferBefore)
            case .search: searchHistory.push(bufferBefore)
            }
        }
        if key == .esc {
            exHistory.reset()
            searchHistory.reset()
        }
        return publish(snapshot)
    }

    /// Feeds several keys (cmdline buffer rewrites for history
    /// recall/completion) and returns the final snapshot.
    @discardableResult
    public func feedAll(_ keys: [VimKey]) -> VimSnapshot? {
        var snapshot: VimSnapshot?
        for key in keys {
            snapshot = feed(key)
        }
        return snapshot
    }

    /// Polls the engine clock (mapping-timeout expiry). Returns the
    /// snapshot when anything observable changed so the view can
    /// re-apply; nil when the poll was a no-op.
    @discardableResult
    public func poll() -> VimSnapshot? {
        let before = lastSnapshot
        let result = session.poll(atMs: VimSessionSupport.nowMilliseconds())
        if result.bufferChanged { engineBufferChanged = true }
        pendingEffects.append(contentsOf: VimSessionSupport.mapEffects(result.effects))
        let snapshot = snapshotDrainingEffects()
        if !Self.hasObservableChange(from: before, to: snapshot) {
            return nil
        }
        return publish(snapshot)
    }

    /// Re-fetches the snapshot without feeding (after a vimrc load
    /// changed options/mappings). Never mutates the Editor buffer or
    /// selection, so a preserved selection survives config reloads.
    @discardableResult
    public func refresh() -> VimSnapshot? {
        let snapshot = snapshotDrainingEffects()
        return publish(snapshot)
    }

    /// Pushes a shell-side text edit into the engine (touch, undo,
    /// paste) and returns the refreshed snapshot. Nil when the text
    /// contains an interior NUL (issue #104: refuse rather than risk
    /// truncation; the view falls back to plain Swift editing).
    @discardableResult
    public func syncExternalText(
        _ text: String, caretCharacterIndex: Int
    ) -> VimSnapshot? {
        guard !text.contains("\0") else { return nil }
        _ = session.syncFromEditor()
        let snapshot = snapshotDrainingEffects()
        return publish(snapshot)
    }

    /// Pushes a shell-side caret move into the engine (taps,
    /// Insert-mode keys routed Swift-side).
    @discardableResult
    public func syncExternalCursor(_ caretCharacterIndex: Int, in text: String) -> Bool {
        guard !text.contains("\0") else { return false }
        let scalarCursor = VimOffsetConverter.scalarOffset(
            forCharacterOffset: caretCharacterIndex, in: text)
        _ = session.setCursor(scalarCursor)
        return true
    }

    /// Pushes shell viewport metrics into the engine
    /// (`page_lines`/`wrap_width`, issue #41). Safe to call on
    /// every layout/font change; the setters are cheap and the
    /// view de-duplicates unchanged values.
    @discardableResult
    public func syncViewport(_ metrics: VimViewportMetrics) -> Bool {
        let paged = session.setPageLines(metrics.pageLines)
        let wrapped = session.setWrapWidthColumns(metrics.wrapWidthColumns)
        return paged && wrapped
    }

    /// Pushes the `>`/`<` shift width (detected from the file or
    /// from settings, issue #41).
    @discardableResult
    public func syncShiftwidth(_ columns: Int) -> Bool {
        session.setShiftwidth(columns)
        return true
    }

    /// Pushes the document filename (`%`, `:e %`, `gf` resolution and
    /// filename-derived shiftwidth).
    public func setFilename(_ name: String?) {
        session.setFilename(name ?? "")
    }

    /// Installs the language-aware indent provider (issue #183).
    public func setIndentProvider(_ provider: VimIndentProvider?) {
        session.setIndentProvider(provider)
    }

    /// Pushes the document's Editor-owned fold state into the engine
    /// (when its version changed) so motions/operators see hidden
    /// lines through the single authority.
    public func syncFoldStateIfNeeded(_ state: FoldState) {
        guard lastSyncedFoldVersion != state.version else { return }
        lastSyncedFoldVersion = state.version
        session.setFoldState(state)
    }

    /// Begins an easymotion label session for `target` ahead of
    /// the cursor (issue #54) and returns the refreshed snapshot
    /// (pending labels ride `easymotionLabels`; a single-match jump
    /// has already landed in it). Nil when the engine refused
    /// (wrong-length target, dead handle).
    @discardableResult
    public func beginEasymotion(
        kind: VimEasymotionKind, target: String
    ) -> VimSnapshot? {
        let easymotionKind: EasymotionKind = kind == .twoChar ? .twoChar : .oneChar
        guard easymotionValidTarget(easymotionKind, target) else { return nil }
        _ = session.vimState.beginEasymotion(easymotionKind, target)
        return refresh()
    }

    /// Pushes the workspace root for `gf` resolution (issue #56).
    @discardableResult
    public func syncWorkspaceRoot(_ root: String?) -> Bool {
        session.setWorkspaceRoot(root)
        return true
    }

    /// Pushes an explicit commentary `commentstring` (issue #41).
    @discardableResult
    public func syncCommentstring(_ value: String) -> Bool {
        session.setCommentstring(value)
        return true
    }

    /// Loads a user ideavimrc; returns parse diagnostics. The next
    /// `refresh()` snapshot reflects the new config.
    public func loadIdeavimrc(_ text: String) -> [VimDiagnostic] {
        let diagnostics = session.loadIdeavimrc(text).map {
            VimDiagnostic(line: $0.line, message: $0.message)
        }
        // The easymotion overlay opt-in is shell state, not a vimrc
        // option; re-assert it in case the config load reset engine state.
        session.setEasymotionOverlay(true)
        return diagnostics
    }

    /// Reloads Will's shipped ideavimrc ("Reset to Will's defaults").
    public func loadShippedIdeavimrc() -> [VimDiagnostic] {
        let diagnostics = session.loadShippedIdeavimrc().map {
            VimDiagnostic(line: $0.line, message: $0.message)
        }
        session.setEasymotionOverlay(true)
        return diagnostics
    }

    /// All non-empty registers (for `:registers`).
    public func registersListing() -> [VimRegisterInfo] {
        let names = "abcdefghijklmnopqrstuvwxyz"
            .map { String($0) }
            + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { String($0) }
            + "0123456789".map { String($0) }
            + ["-", "_", "+", "*", "\"", "%", "/"]
        return names.compactMap {
            VimSessionSupport.registerInfo(session: session, named: $0)
        }
    }

    /// Marks the buffer saved after the shell wrote it (`:w`).
    public func markSaved() {
        session.markSaved()
        _ = refresh()
    }

    /// Marks the buffer modified again after a failed write
    /// (the engine cleared the flag when the `:w` effect fired).
    public func markModified() {
        session.markModified()
        _ = refresh()
    }

    // MARK: - Cmdline history rewrite

    /// Rewrites the open cmdline buffer to `newText` by feeding
    /// Backspaces + characters (the core cmdline is append/pop).
    /// Returns the resulting snapshot.
    @discardableResult
    public func rewriteCmdline(to newText: String) -> VimSnapshot? {
        guard let current = lastSnapshot?.cmdline?.buffer else { return nil }
        var keys: [VimKey] = []
        keys.reserveCapacity(current.count + newText.count)
        for _ in current { keys.append(.backspace) }
        for character in newText { keys.append(.char(character)) }
        return feedAll(keys)
    }

    /// Tab in the ex cmdline: completes the command word.
    @discardableResult
    public func completeCmdline() -> VimSnapshot? {
        guard case .ex(let buffer) = lastSnapshot?.cmdline,
              let completed = VimKeyPlanner.completeExCommand(buffer),
              completed != buffer
        else { return lastSnapshot }
        return rewriteCmdline(to: completed)
    }

    // MARK: - Internals

    private func snapshotDrainingEffects() -> VimSnapshot {
        let effects = pendingEffects
        pendingEffects = []
        return VimSessionSupport.snapshot(session: session, effects: effects)
    }

    private func publish(_ snapshot: VimSnapshot) -> VimSnapshot {
        lastSnapshot = snapshot
        lastUnnamedRegisterText = unnamedRegisterText(in: snapshot)
        return snapshot
    }

    private func unnamedRegisterText(in snapshot: VimSnapshot?) -> String? {
        snapshot?.registers.first { $0.name == "\"" }?.text
    }

    /// Whether two snapshots differ in anything the view renders
    /// (text, cursor, mode, pendings, cmdline, effects). Register
    /// churn alone does not repaint.
    static func hasObservableChange(
        from before: VimSnapshot?, to after: VimSnapshot
    ) -> Bool {
        guard let before else { return true }
        return before.text != after.text
            || before.cursor != after.cursor
            || before.mode != after.mode
            || before.pendingKeys != after.pendingKeys
            || before.showcmdText != after.showcmdText
            || before.cmdline != after.cmdline
            || before.visualSelections != after.visualSelections
            || before.incsearchRange != after.incsearchRange
            || before.easymotionLabels != after.easymotionLabels
            || !after.effects.isEmpty
    }
}
