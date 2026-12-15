import Foundation
import UIKit

/// Owns the core Vim engine for one editor view (issue #16):
/// feeds keys through `VimBridge`, caches the last snapshot, and
/// tracks cmdline history. The view applies snapshots to itself
/// (`MetalEditorView+Vim`); this type holds no UIKit state so the
/// routing/history logic stays unit-testable.
public final class VimController {
    public let bridge: VimBridge
    public private(set) var lastSnapshot: VimSnapshot?
    public private(set) var exHistory = CmdlineHistoryNavigator()
    public private(set) var searchHistory = CmdlineHistoryNavigator()

    /// The unnamed register's text as last seen (for clipboard sync:
    /// with `clipboard=unnamedplus` in Will's config, yanks/deletes
    /// land here and the shell mirrors them to `UIPasteboard`).
    public private(set) var lastUnnamedRegisterText: String?

    public init(text: String, filename: String? = nil) {
        bridge = VimBridge(text: text, filename: filename)
        // Clipboard bridge (issue #41): with
        // `clipboard=unnamedplus` (Will's shipped config) the
        // engine reads/writes UIPasteboard directly, so puts see
        // text copied anywhere on the iPad. Dormant otherwise.
        bridge.installClipboard(
            get: { UIPasteboard.general.string },
            set: { UIPasteboard.general.string = $0.isEmpty ? nil : $0 })
        lastSnapshot = bridge.snapshot()
        lastUnnamedRegisterText = unnamedRegisterText(in: lastSnapshot)
    }

    public var isAlive: Bool { bridge.isAlive }

    /// Whether a mapping prefix is buffered (the view polls the
    /// engine clock while true so timeouts fire: Insert `jj`, lone
    /// buffered keys, Which-Key pending).
    public var hasPendingMapping: Bool {
        !(lastSnapshot?.pendingKeys.isEmpty ?? true)
    }

    /// Feeds one key and returns the new snapshot (also cached).
    /// Submitting a cmdline with Enter records it in history.
    @discardableResult
    public func feed(_ key: VimKey) -> VimSnapshot? {
        let cmdlineBefore = lastSnapshot?.cmdline
        let bufferBefore = cmdlineBefore?.buffer ?? ""
        guard let snapshot = bridge.feedAndSnapshot(
            key, atMilliseconds: VimBridge.nowMilliseconds())
        else { return nil }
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
        guard bridge.poll(atMilliseconds: VimBridge.nowMilliseconds()),
              let snapshot = bridge.snapshot()
        else { return nil }
        if !Self.hasObservableChange(from: before, to: snapshot) {
            return nil
        }
        return publish(snapshot)
    }

    /// Re-fetches the snapshot without feeding (after a vimrc load
    /// changed options/mappings).
    @discardableResult
    public func refresh() -> VimSnapshot? {
        guard let snapshot = bridge.snapshot() else { return nil }
        return publish(snapshot)
    }

    /// Pushes a shell-side text edit into the engine (touch, undo,
    /// paste) and returns the refreshed snapshot.
    @discardableResult
    public func syncExternalText(_ text: String, caretCharacterIndex: Int) -> VimSnapshot? {
        let scalarCursor = VimOffsetConverter.scalarOffset(
            forCharacterOffset: caretCharacterIndex, in: text)
        guard bridge.setText(text, cursorScalarOffset: scalarCursor) else { return nil }
        return refresh()
    }

    /// Pushes a shell-side caret move into the engine (taps,
    /// Insert-mode keys routed Swift-side).
    @discardableResult
    public func syncExternalCursor(_ caretCharacterIndex: Int, in text: String) -> Bool {
        let scalarCursor = VimOffsetConverter.scalarOffset(
            forCharacterOffset: caretCharacterIndex, in: text)
        return bridge.setCursor(scalarOffset: scalarCursor)
    }

    /// Pushes shell viewport metrics into the engine
    /// (`page_lines`/`wrap_width`, issue #41). Safe to call on
    /// every layout/font change; the setters are cheap and the
    /// view de-duplicates unchanged values.
    @discardableResult
    public func syncViewport(_ metrics: VimViewportMetrics) -> Bool {
        let paged = bridge.setPageLines(metrics.pageLines)
        let wrapped = bridge.setWrapWidthColumns(metrics.wrapWidthColumns)
        return paged && wrapped
    }

    /// Pushes the `>`/`<` shift width (detected from the file or
    /// from settings, issue #41).
    @discardableResult
    public func syncShiftwidth(_ columns: Int) -> Bool {
        bridge.setShiftwidth(columns)
    }

    /// Begins an easymotion label session for `target` ahead of
    /// the cursor (core #550, issue #54) and returns the refreshed
    /// snapshot (pending labels ride `easymotionLabels`; a
    /// single-match jump has already landed in it). Nil when the
    /// engine refused (wrong-length target, dead handle).
    @discardableResult
    public func beginEasymotion(
        kind: VimEasymotionKind, target: String
    ) -> VimSnapshot? {
        guard bridge.beginEasymotion(kind: kind, target: target) != nil else {
            return nil
        }
        return refresh()
    }

    /// Pushes an explicit commentary `commentstring` (issue #41).
    @discardableResult
    public func syncCommentstring(_ value: String) -> Bool {
        bridge.setCommentstring(value)
    }

    /// Loads a user ideavimrc; returns parse diagnostics. The next
    /// `refresh()` snapshot reflects the new config.
    public func loadIdeavimrc(_ text: String) -> [VimDiagnostic] {
        bridge.loadIdeavimrc(text)
    }

    /// Reloads Will's shipped ideavimrc ("Reset to Will's defaults").
    public func loadShippedIdeavimrc() -> [VimDiagnostic] {
        bridge.loadShippedIdeavimrc()
    }

    /// All non-empty registers (for `:registers`), fetched one by
    /// one via `kestrel_vim_register`.
    public func registersListing() -> [VimRegisterInfo] {
        let names = "abcdefghijklmnopqrstuvwxyz"
            .map { String($0) }
            + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { String($0) }
            + "0123456789".map { String($0) }
            + ["-", "_", "+", "*", "\"", "%", "/"]
        return names.compactMap { bridge.register(named: $0) }
    }

    /// Marks the buffer saved after the shell wrote it (`:w`).
    public func markSaved() {
        bridge.markSaved()
        _ = refresh()
    }

    /// Marks the buffer modified again after a failed write
    /// (the engine cleared the flag when the `:w` effect fired).
    public func markModified() {
        bridge.markModified()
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

    /// Up/Down in the cmdline: navigates history and rewrites the
    /// buffer. Returns the snapshot (unchanged when at the ends).
    @discardableResult
    public func cmdlineHistory(previous: Bool) -> VimSnapshot? {
        guard let cmdline = lastSnapshot?.cmdline else { return nil }
        let target: String?
        switch cmdline {
        case .ex:
            target = previous
                ? exHistory.previous(current: cmdline.buffer)
                : exHistory.next(current: cmdline.buffer)
        case .search:
            target = previous
                ? searchHistory.previous(current: cmdline.buffer)
                : searchHistory.next(current: cmdline.buffer)
        }
        guard let target, target != cmdline.buffer else { return lastSnapshot }
        return rewriteCmdline(to: target)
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
    static func hasObservableChange(from before: VimSnapshot?, to after: VimSnapshot) -> Bool {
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
