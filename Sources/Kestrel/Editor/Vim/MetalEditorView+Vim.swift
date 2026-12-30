import KestrelEditor
import KestrelSyntax
import KestrelVim
import UIKit
import os

/// Signposts for the Vim hot paths (issue #16 perf bar), kept at
/// file scope because extensions cannot store properties.
private let vimSignposter = OSSignposter(
    subsystem: "com.willcraig.kestrel", category: "Vim")

/// Vim-mode glue on `MetalEditorView` (issue #16): key routing
/// execution, snapshot application (text diff, caret/selection,
/// cursor shape, clipboard sync), shell→core sync for edits that
/// bypass the engine, and the mapping-timeout poll timer. All
/// decisions come from the pure `VimKeyPlanner`; all engine
/// semantics live in kestrel-core.
extension MetalEditorView {

    // MARK: - Lifecycle

    /// Installs (or, on re-enable, resyncs) the engine controller
    /// after `vimEnabled` changed. The engine is created lazily so
    /// windows that never enable Vim pay nothing at launch (#9).
    func handleVimEnabledChanged(from oldValue: Bool) {
        guard vimEnabled != oldValue else { return }
        let preservedSelection = document?.primarySelection
        pendingMarkLanding = false
        revealNextLanding = false
        if vimEnabled {
            // Never install/apply the Vim mirror while an IME
            // composition is active; the controller installs after
            // commit/cancel so marked preview text never reaches Vim.
            guard !isMarkedTextComposing else {
                setNeedsLayout()
                return
            }
            withSuppressedHostUpdates {
                installVimControllerIfNeeded()
                if let controller = vimController {
                    // Resync after a disabled period: the shell text is
                    // authoritative again. A refused sync (interior NUL,
                    // issue #104) drops the engine instead of letting a
                    // later key apply the stale snapshot over the text.
                    if let snapshot = controller.syncExternalText(
                        text, caretCharacterIndex: caretCharIndex) {
                        applyVimSnapshot(snapshot)
                    } else {
                        fallBackToPlainSwiftEditing()
                    }
                    // Bounds/font may have changed while disabled.
                    syncVimViewportIfNeeded(force: true)
                    if let document {
                        controller.syncFoldStateIfNeeded(document.foldState)
                    }
                }
                restoreVimPreservedSelection(preservedSelection)
            }
            emitHostDocumentChange()
        } else {
            stopVimPollTimer()
            clearVimTransientState()
            requestRedraw(.full)
        }
        // `keyCommands` gains/loses the Vim letter commands with the
        // toggle; UIKit re-queries on the next press, but ask for a
        // refresh anyway so discoverability stays current.
        setNeedsLayout()
    }

    func installVimControllerIfNeeded() {
        guard vimController == nil else { return }
        guard !isMarkedTextComposing else { return }
        guard let document else { return }
        // Issue #104: interior NULs stay on the plain Swift editing path
        // rather than risking truncation in an engine seed/sync.
        guard !text.contains("\0") else { return }
        let preservedSelection = document.primarySelection
        // One EditorVimSession bound to the document's single Editor
        // authority (issue #183). No shell-side copy of the text.
        let controller = VimController(editor: document.editor, filename: vimFilename)
        vimController = controller
        guard controller.isAlive, let snapshot = controller.lastSnapshot else {
            vimController = nil
            return
        }
        // Seed the engine cursor from the document's authoritative
        // selection before applying the snapshot so attaching/re-enabling
        // Vim never resets a preserved caret or selection anchor to
        // offset 0 / collapsed.
        _ = controller.syncExternalCursor(caretCharIndex, in: text)
        let seeded = controller.refresh() ?? snapshot
        applyVimSnapshot(seeded)
        restoreVimPreservedSelection(preservedSelection)
        // Issue #56: seed the workspace root for `gf` resolution;
        // later changes arrive via the `vimWorkspaceRoot` didSet.
        controller.syncWorkspaceRoot(vimWorkspaceRoot)
        // Language-aware Vim indent provider (issue #183) through
        // KestrelSyntax.suggestIndent.
        controller.setIndentProvider { [weak self] ctx in
            self?.vimSuggestedIndent(for: ctx)
        }
        // Issue #41 viewport sync: page/wrap sizes from the current
        // bounds (layout re-syncs once sized), the file's detected
        // indent step for `>>`, and an explicit commentstring for
        // `gcc`. A later vimrc load re-syncs shiftwidth from its own
        // option (see `loadVimrc`).
        syncVimViewportIfNeeded(force: true)
        if let detected = VimIndentDetector.detectedShiftwidth(in: text) {
            controller.syncShiftwidth(detected)
        }
        if let filename = vimFilename,
           let commentstring = VimCommentstring.forFilename(filename) {
            controller.syncCommentstring(commentstring)
        }
        controller.syncFoldStateIfNeeded(document.foldState)
    }

    /// Language-aware indent provider for Vim's newline/`=` paths
    /// (issue #183): maps the engine's scalar offset context into
    /// `KestrelSyntax.suggestIndent` (newlines) or `lineIndent` (`=`).
    private func vimSuggestedIndent(for ctx: VimIndentContext) -> String? {
        let filename = highlightFilename ?? vimFilename
        guard let language = SyntaxHighlighter.languageForDesignator(filename) else {
            return nil
        }
        let options = IndentOptions.spaces(
            ctx.shiftwidth > 0 ? ctx.shiftwidth : IndentOptions.forLanguage(language).unit.count)
        var byteOffset = 0
        var remaining = max(0, ctx.offset)
        for scalar in ctx.text.unicodeScalars {
            if remaining == 0 { break }
            byteOffset += scalar.utf8.count
            remaining -= 1
        }
        if ctx.isEqualReindent {
            return lineIndent(
                source: ctx.text, lineOffset: byteOffset,
                language: language, options: options)
        }
        return suggestIndent(
            source: ctx.text, byteOffset: byteOffset,
            language: language, options: options)
    }

    /// Pushes the current viewport metrics (`page_lines` /
    /// `wrap_width`) into the engine when they changed (issue
    /// #41). Called from layout and font rebuilds; `force`
    /// re-pushes unconditionally (install, re-enable, vimrc
    /// load). No-op while Vim is off or pre-layout.
    func syncVimViewportIfNeeded(force: Bool = false) {
        guard vimEnabled, let controller = vimController,
              let metrics = VimViewportMetrics.compute(
                viewportWidth: bounds.width,
                viewportHeight: bounds.height,
                lineHeight: currentFontMetrics.lineHeight,
                charAdvance: currentFontMetrics.charAdvance)
        else { return }
        guard force || metrics != vimLastSyncedViewport else { return }
        vimLastSyncedViewport = metrics
        controller.syncViewport(metrics)
    }

    /// Loads a user vimrc (nil text = reset to Will's shipped
    /// defaults) and returns its parse diagnostics.
    @discardableResult
    public func loadVimrc(_ text: String?) -> [VimDiagnostic] {
        let preservedSelection = document?.primarySelection
        let composing = isMarkedTextComposing
        if !composing {
            installVimControllerIfNeeded()
        }
        guard let controller = vimController else { return [] }
        // Core's shipped config loads cleanly in every mode (the
        // #131 raw-feed corruption is gone), and core's status JSON
        // exposes `pending_mark` so the shell mirror resyncs from
        // it after any config reload — including Insert `<C-o>'`,
        // which resumes Insert with core's pending mark still set.
        // `revealNextLanding` is #130-only shell state; clear it on
        // a shipped reset.
        let diagnostics = text.map { controller.loadIdeavimrc($0) }
            ?? controller.loadShippedIdeavimrc()
        if !composing, let snapshot = controller.refresh() {
            withSuppressedHostUpdates {
                pendingMarkLanding = snapshot.pendingMark != nil
                applyVimSnapshot(snapshot)
                restoreVimPreservedSelection(preservedSelection)
                updateAccessibility()
                refreshTouchOverlays()
                requestRedraw(.full)
            }
            emitHostDocumentChange()
        } else if composing {
            // Keep engine config options but never apply a Vim
            // snapshot over an active composition; commit/cancel syncs.
            _ = controller.refresh()
        }
        if text == nil {
            revealNextLanding = false
        }
        // A config load re-syncs the engine shiftwidth from its
        // `shiftwidth` option and may reseed the bridge; re-push
        // the shell viewport/commentstring (each survives
        // reseeds, so this is cheap insurance, issue #41).
        syncVimViewportIfNeeded(force: true)
        if let filename = vimFilename,
           let commentstring = VimCommentstring.forFilename(filename) {
            controller.syncCommentstring(commentstring)
        }
        return diagnostics
    }

    /// Marks the buffer saved after a `:w` write completed.
    public func markVimSaved() {
        guard let controller = vimController else { return }
        controller.markSaved()
        if let snapshot = controller.refresh() {
            applyVimSnapshot(snapshot)
        }
    }

    /// The shell's `:w` file write failed: tell the engine the
    /// buffer is still modified so the status bar stays honest.
    public func markVimModified() {
        guard let controller = vimController else { return }
        controller.markModified()
        if let snapshot = controller.refresh() {
            applyVimSnapshot(snapshot)
        }
    }

    // MARK: - External feed entry (Which-Key choices)

    /// Feeds one key from the SwiftUI chrome (Which-Key popup
    /// choices). Returns whether Vim handled it.
    @discardableResult
    public func feedVimKey(_ key: VimKey) -> Bool {
        guard vimEnabled, vimController != nil, !isMarkedTextComposing else {
            return false
        }
        feedKeysToVim([key])
        return true
    }

    // MARK: - Routing entry points (called from the main class)

    /// Shared route inputs. Deliberately excludes the auto-pair context:
    /// building it costs a text scan, so only the insert/delete routes
    /// (which actually consult it) attach it (review S1, office-appliance P1).
    func vimRouteContext() -> VimRouteContext {
        VimRouteContext(
            vimEnabled: vimEnabled,
            snapshot: vimController?.lastSnapshot,
            hasMarkedText: isMarkedTextComposing,
            popupVisible: hasVisibleCompletionPopup)
    }

    // MARK: - Auto-pair (office-appliance P1)

    /// Language edit config for the current document path. `highlightFilename`
    /// carries the document path (host path for remote docs) regardless of
    /// absoluteness; `vimFilename` is the absolute-path fallback and the
    /// document's own path covers standalone views. The first non-empty
    /// path wins (an empty non-nil value must not shadow later candidates;
    /// review S3). Unknown/untitled paths yield nil, which disables pairing.
    func autoPairEditConfig() -> LanguageEditConfig? {
        let path = [highlightFilename, vimFilename, document?.path]
            .compactMap { $0 }
            .first { !$0.isEmpty } ?? ""
        guard !path.isEmpty else { return nil }
        return editConfigForPath(path)
    }

    /// Planner inputs for the current caret, or nil while the setting is off.
    func autoPairContextIfEnabled() -> AutoPairContext? {
        guard EditorSettingsStore.shared.autoPairBrackets else { return nil }
        let chars = Array(text)
        let caret = max(0, min(caretCharIndex, chars.count))
        let before = caret > 0 ? chars[caret - 1] : nil
        let after = caret < chars.count ? chars[caret] : nil
        let selection = selectedRange
        let singleSelection = (document?.selections.asSlice.count ?? 1) <= 1
        let caretOnly = selection.isEmpty && columnSelectionRanges == nil && singleSelection
        return AutoPairContext(
            selectionIsEmpty: selection.isEmpty,
            caretOnly: caretOnly,
            characterBefore: before,
            characterAfter: after,
            isComposing: isMarkedTextComposing,
            config: autoPairEditConfig())
    }

    func autoPairInsertionDecision(_ text: String) -> AutoPairDecision {
        guard let context = autoPairContextIfEnabled() else { return .plain }
        return AutoPairPlanner.planInsertion(text, context: context)
    }

    func autoPairBackspaceDecision() -> AutoPairDecision {
        guard let context = autoPairContextIfEnabled() else { return .plain }
        return AutoPairPlanner.planBackspace(context: context)
    }

    /// Executes one planner decision on the view's shared edit/caret
    /// machinery. Returns true when handled, so the caller skips its
    /// normal insertion/backspace path.
    @discardableResult
    func performAutoPairDecision(_ decision: AutoPairDecision) -> Bool {
        switch decision {
        case .insertPair(let open, let close):
            applyAutoPairInsertion(open: open, close: close)
            return true
        case .overtypeClose:
            applyAutoPairOvertype()
            return true
        case .deletePair:
            applyAutoPairDeletePair()
            return true
        case .plain:
            return false
        }
    }

    func applyAutoPairInsertion(open: Character, close: Character) {
        let caret = caretCharIndex
        applyEdit(
            range: caret..<caret, insertion: "\(open)\(close)",
            groupableTyping: false, caretScalarOffset: 1)
    }

    func applyAutoPairDeletePair() {
        let caret = caretCharIndex
        guard caret > 0, caret < text.count else { return }
        applyEdit(
            range: (caret - 1)..<(caret + 1), insertion: "",
            groupableTyping: false, caretScalarOffset: 0)
    }

    func applyAutoPairOvertype() {
        applyCaretSelection(index: min(text.count, caretCharIndex + 1), anchor: nil)
    }

    /// `insertText` interception. True when Vim consumed the event.
    /// The completion popup wins Enter/Tab/Esc even when Vim is off;
    /// printable characters fall through to the normal typing path
    /// (Vim insert or plain) and the popup refilters on document change.
    /// Auto-pair inputs are attached only while Vim is on: the plain
    /// path consults the same planner separately after this returns
    /// false, so Vim-off keystrokes must not pay the text scan twice.
    func handleVimInsertTextIfNeeded(_ textToInsert: String) -> Bool {
        guard !isMarkedTextComposing else { return false }
        var context = vimRouteContext()
        if vimEnabled {
            context.autoPair = autoPairContextIfEnabled()
        }
        let action = VimKeyPlanner.routeInsertText(textToInsert, context: context)
        if case .completionPopup = action {
            return executeVimRoute(action)
        }
        guard vimEnabled, vimController != nil else { return false }
        return executeVimRoute(action)
    }

    /// `deleteBackward` interception.
    func handleVimDeleteBackwardIfNeeded() -> Bool {
        guard vimEnabled, vimController != nil, !isMarkedTextComposing else {
            return false
        }
        var context = vimRouteContext()
        context.autoPair = autoPairContextIfEnabled()
        return executeVimRoute(VimKeyPlanner.routeDeleteBackward(context: context))
    }

    /// Hardware-key press interception (Esc family only; see
    /// `VimKeyPlanner.routePress`). Esc dismisses a visible completion
    /// popup first — in Vim insert mode too, leaving the mode unchanged
    /// — even when Vim is off.
    func handleVimPress(_ press: UIPress) -> Bool {
        let characters = press.key?.charactersIgnoringModifiers ?? ""
        let isControl = press.key?.modifierFlags.contains(.control) ?? false
        if isMarkedTextComposing {
            guard vimEnabled, vimController != nil else { return false }
            // Swallow Esc-family presses while composing so the IME
            // keeps its marked span; never feed Vim mid-composition.
            return characters == "\u{1B}" || (isControl && characters == "[")
        }
        let action = VimKeyPlanner.routePress(
            charactersIgnoringModifiers: characters,
            isControl: isControl,
            isCommand: press.key?.modifierFlags.contains(.command) ?? false,
            context: vimRouteContext())
        if case .completionPopup = action {
            return executeVimRoute(action)
        }
        guard vimEnabled, vimController != nil else { return false }
        return executeVimRoute(action)
    }

    /// `handleEditorKeyCommand` interception. True when Vim
    /// consumed the command (Cmd bindings and Vim-off fall through
    /// to the existing dispatch untouched).
    func handleVimKeyCommandIfNeeded(_ sender: UIKeyCommand) -> Bool {
        guard vimEnabled, vimController != nil else { return false }
        if isMarkedTextComposing {
            // Swallow non-Cmd hardware keys while the IME composes:
            // no Vim route, no snapshot apply, and no pre-dispatch
            // composition commit in `handleEditorKeyCommand`.
            return !sender.modifierFlags.contains(.command)
        }
        let context = vimRouteContext()
        let modifiers = Self.vimModifiers(from: sender.modifierFlags)
        if let binding = EditorKeyCommands.binding(for: sender) {
            return executeVimRoute(VimKeyPlanner.routeKeyBinding(
                action: binding.action, modifiers: modifiers, context: context))
        }
        return executeVimRoute(VimKeyPlanner.routeUnboundCommand(
            input: sender.input ?? "", modifiers: modifiers, context: context))
    }

    static func vimModifiers(from flags: UIKeyModifierFlags) -> EditorKeyModifiers {
        var modifiers: EditorKeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.alternate) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }

    // MARK: - Route execution

    private func executeVimRoute(_ action: VimRouteAction) -> Bool {
        switch action {
        case .fallThrough:
            return false
        case .feed(let keys):
            feedKeysToVim(keys)
            return true
        case .swiftEdit(let edit):
            performVimSwiftEdit(edit)
            return true
        case .completeCmdline:
            let previousDamage = presentationDamageRectsForVimTransition()
            if let snapshot = vimController?.completeCmdline() {
                applyVimSnapshot(snapshot, previousDamage: previousDamage)
            }
            return true
        case .ignore(let message):
            if let message {
                onVimEffects?([.message(message)], vimController?.lastSnapshot)
            }
            return true
        case .completionPopup(let key):
            performCompletionPopupKey(key)
            return true
        }
    }

    /// The view's pre-existing handlers for keys the engine grammar
    /// lacks (Insert-mode word deletes, Delete key, paging). Each
    /// ends in the sync hook, pushing the result back to the core.
    private func performVimSwiftEdit(_ edit: VimSwiftEdit) {
        commitMarkedTextIfNeeded()
        switch edit {
        case .deleteWordBackward: deleteWordBackward()
        case .deleteWordForward: deleteWordForward()
        case .deleteToLineStart: deleteToLineStart()
        case .deleteForwardChar: deleteForward(nil)
        case .wordLeft: moveWordLeft(nil)
        case .wordRight: moveWordRight(nil)
        case .lineStart: moveToLineStart(nil)
        case .lineEnd: moveToLineEnd(nil)
        case .pageUp: movePage(by: -1, extend: false)
        case .pageDown: movePage(by: 1, extend: false)
        case .insertPair(let open, let close):
            applyAutoPairInsertion(open: open, close: close)
        case .deletePair:
            applyAutoPairDeletePair()
        case .overtypeClose:
            applyAutoPairOvertype()
        }
    }

    private func feedKeysToVim(_ keys: [VimKey]) {
        guard !isMarkedTextComposing, let controller = vimController else { return }
        if let document {
            controller.syncFoldStateIfNeeded(document.foldState)
        }
        // The session writes the document's Editor directly, so capture
        // the pre-feed caret geometry before feeding for fold-aware
        // vertical-step correction below.
        let previousCaret = geometry.lineAndDisplayColumn(
            forCharacterIndex: caretCharIndex)
        // The engine mutates the shared Editor selection directly while
        // feeding, so capture what is on screen before it moves.
        let previousDamage = presentationDamageRectsForVimTransition()
        var effects: [VimEffect] = []
        var last: VimSnapshot?
        for key in keys {
            if pendingMarkLanding {
                pendingMarkLanding = false
                if case .char = key {
                    revealNextLanding = true
                }
            } else if Self.isFoldRevealPrefixKey(key, snapshot: controller.lastSnapshot) {
                pendingMarkLanding = true
            } else if Self.isFoldRevealLandingKey(key, snapshot: controller.lastSnapshot) {
                revealNextLanding = true
            }
            fedKeysSinceApply.append(key)
            guard let snapshot = controller.feed(key) else { return }
            effects.append(contentsOf: snapshot.effects)
            last = snapshot
        }
        if let last {
            applyVimSnapshot(
                last, accumulatedEffects: effects, previousCaret: previousCaret,
                previousDamage: previousDamage)
        }
    }

    /// Class-B Vim landings (docs/vim-folds.md §4.1: search, percent,
    /// marks, undo/redo) reveal covering folds in core; the standalone
    /// Vim handle has no fold snapshot, so the shell classifies the key
    /// it fed and lets core's `open_at_cursor` do the reveal.
    static func isFoldRevealLandingKey(_ key: VimKey, snapshot: VimSnapshot?) -> Bool {
        guard let snapshot, snapshot.mode == .normal else { return false }
        if key == .enter, case .search = snapshot.cmdline { return true }
        switch key {
        case .char(let c):
            if snapshot.pendingOperator != nil { return false }
            switch c {
            case "n", "N", "*", "#", "%", "u":
                return snapshot.cmdline == nil
            default:
                return false
            }
        case .ctrl(let c):
            return c == "r" && snapshot.cmdline == nil
        default:
            return false
        }
    }

    /// Two-key mark-jump prefixes (`'a`, `` `a ``): the prefix itself does
    /// not move the cursor, so arming reveal here and consuming it on the
    /// prefix snapshot would leave the actual mark landing snapping to a
    /// closed fold's header instead of revealing it.
    static func isFoldRevealPrefixKey(_ key: VimKey, snapshot: VimSnapshot?) -> Bool {
        guard let snapshot, snapshot.mode == .normal,
              snapshot.cmdline == nil, snapshot.pendingOperator == nil
        else { return false }
        switch key {
        case .char("'"), .char("`"):
            return true
        default:
            return false
        }
    }

    /// Direction of a vertical visible-line stepping key (`j`/`k`/
    /// arrows) when it was the key just fed; nil for other motions.
    static func verticalStepDirection(for keys: [VimKey]) -> Int? {
        guard let last = keys.last else { return nil }
        switch last {
        case .char("j"), .down: return 1
        case .char("k"), .up: return -1
        default: return nil
        }
    }

    // MARK: - Snapshot application

    /// Applies one engine snapshot: notifies the document of the
    /// Editor-session's already-applied text edit, routes fold
    /// effects, applies caret + visual/incsearch selections, cursor
    /// shape, clipboard sync, poll-timer upkeep, and publishes to
    /// the SwiftUI chrome and effect handler.
    func applyVimSnapshot(
        _ snapshot: VimSnapshot,
        accumulatedEffects: [VimEffect] = [],
        previousCaret: (line: Int, column: Int)? = nil,
        previousDamage: [DisplayListDamageRect] = []
    ) {
        // Never apply a Vim snapshot while IME marked text is active:
        // the mirror is deliberately stale during composition, and
        // both text replacement and selection sync would commit/overwrite
        // the composition.
        guard !isMarkedTextComposing else { return }
        let interval = vimSignposter.beginInterval("VimApply")
        defer { vimSignposter.endInterval("VimApply", interval) }
        applyingVimSync = true
        defer { applyingVimSync = false }

        let fedKeys = fedKeysSinceApply
        fedKeysSinceApply = []
        let stepDirection = snapshot.cmdline == nil
            ? Self.verticalStepDirection(for: fedKeys) : nil
        let revealLanding = revealNextLanding
        revealNextLanding = false
        let previousEasymotionLabels = vimEasymotionLabels

        // The session already applied text changes directly to the
        // document's Editor. Notify document observers here (fold sync,
        // cache invalidation, delegate/host text-change callbacks) while
        // the Vim sync hooks are suppressed.
        let appliedTextEdit = vimController?.consumeEngineBufferChanged() ?? false
        if appliedTextEdit, let document {
            notifyTextInputDelegateTextWillChange()
            document.notifyDirectEngineMutation()
        }

        _ = syncFoldsForCurrentText()
        let oldGeometry = previousCaret ?? geometry.lineAndDisplayColumn(
            forCharacterIndex: caretCharIndex)
        let oldLogicalLine = oldGeometry.line
        let oldDisplayColumn = oldGeometry.column

        // Issue #741 shell slice S: route core Vim `fold` effects to the
        // editor-owned fold authority instead of dropping them. Use the
        // accumulated feed effects when present (a single feed's last
        // snapshot repeats its own effects in `snapshot.effects`).
        let foldEffectSource = accumulatedEffects.isEmpty
            ? snapshot.effects : accumulatedEffects
        for effect in foldEffectSource {
            guard case .fold(let action, let line, let count) = effect else { continue }
            _ = applyFoldActionInView(action, line: line, count: count)
        }
        // Keep the session's fold view in lockstep after fold effects.
        if let document {
            vimController?.syncFoldStateIfNeeded(document.foldState)
        }

        var caret = VimOffsetConverter.characterOffset(
            forScalarOffset: snapshot.cursor, in: snapshot.text)
        // Core cursor invariant (§3.4) + fold-aware landing semantics:
        // never rest on a hidden line. A class-B landing (search/mark/
        // undo) reveals the covering closed fold (including a landing
        // on its header line); a vertical `j`/`k` step crosses the
        // closed fold to the next visible display row; any other
        // motion snaps to the closed fold's header line start.
        let currentMap = foldMap
        let currentGeometry = self.geometry
        let (rawLogicalLine, _) = currentGeometry.lineAndDisplayColumn(
            forCharacterIndex: caret)
        if currentMap.hasFolds {
            if revealLanding, currentMap.closedHeader(covering: rawLogicalLine) != nil {
                // Core's class-B reveal (`reveal_line`) opens every
                // closed fold enclosing the target, including when
                // the target is the fold's header line itself.
                _ = revealFoldForLine(rawLogicalLine)
            } else if currentMap.isHidden(rawLogicalLine) {
                if let direction = stepDirection {
                    let rawDelta = rawLogicalLine - oldLogicalLine
                    let oldDisplayRow = currentMap.displayRow(
                        forLogicalLine: oldLogicalLine) ?? oldLogicalLine
                    if rawDelta * direction > 0 {
                        let targetRow = max(0, min(
                            oldDisplayRow + rawDelta,
                            max(0, currentMap.displayRowCount - 1)))
                        if let targetLogical = currentMap.logicalLine(
                            forDisplayRow: targetRow) {
                            // Keep the pre-motion goal column: the
                            // hidden line core landed on may be
                            // shorter or tabbed differently than the
                            // visible target row. Display column and
                            // Character conversion stay on the shared
                            // engine geometry (wide clusters/tabs).
                            caret = currentGeometry.charIndex(
                                forLine: targetLogical,
                                displayColumn: Double(oldDisplayColumn))
                        }
                    } else if let headerRow = currentMap.displayRow(
                        forLogicalLine: rawLogicalLine),
                        let header = currentMap.logicalLine(forDisplayRow: headerRow) {
                        caret = currentGeometry.lineCharacterRange(at: header)?.lowerBound ?? 0
                    }
                } else if let headerRow = currentMap.displayRow(
                    forLogicalLine: rawLogicalLine),
                    let header = currentMap.logicalLine(forDisplayRow: headerRow) {
                    caret = currentGeometry.lineCharacterRange(at: header)?.lowerBound ?? 0
                }
            }
        }

        let convertedSelections = snapshot.visualSelections.map {
            VimOffsetConverter.characterRange(forScalarRange: $0, in: snapshot.text)
        }
        var additional: [Range<Int>]
        if convertedSelections.count == 1, let only = convertedSelections.first,
           only.lowerBound != caret {
            // Single charwise range with the head away from the
            // anchor: the view's own anchor/caret selection paints
            // it exactly.
            applyCaretSelection(index: caret, anchor: only.lowerBound)
            additional = []
        } else {
            // Collapsed caret; every segment (blockwise rows, or a
            // range whose head sits at its anchor) paints as an
            // additional selection range.
            applyCaretSelection(index: caret, anchor: nil)
            additional = convertedSelections
        }
        if let incsearch = snapshot.incsearchRange {
            let converted = VimOffsetConverter.characterRange(
                forScalarRange: incsearch, in: snapshot.text)
            if !converted.isEmpty { additional.append(converted) }
        }
        vimAdditionalSelectionRanges = additional.isEmpty ? nil : additional
        vimCaretShape = snapshot.mode.caretShape
        vimCurrentMode = snapshot.mode
        // The old caret/selection rows were captured before the feed
        // mutated the shared Editor; include them so partial redraws
        // erase the previous caret cell/current-line band/selection.
        if !previousDamage.isEmpty {
            requestRedraw(.damage(previousDamage))
        }
        // Newly published visual/incsearch ranges may cover rows outside
        // the caret's line; damage them so the selection actually paints.
        let newRangeDamage = damageRects(forCharacterRanges: additional)
        if !newRangeDamage.isEmpty {
            requestRedraw(.damage(newRangeDamage))
        }

        // Issue #54: publish the pending easymotion labels
        // (core #550 status field) in view offsets — after the
        // `setCaret` calls above, which clear them. A session
        // beginning/ending repaints fully (labels substitute
        // glyphs); an unchanged set leaves the frame alone.
        let labelOverlays = EasymotionLabelPlanner.overlays(
            for: snapshot.easymotionLabels, in: snapshot.text)
        let newLabels: [EasymotionLabelOverlay]? =
            labelOverlays.isEmpty ? nil : labelOverlays
        if newLabels != previousEasymotionLabels {
            vimEasymotionLabels = newLabels
            requestRedraw(.full)
        }

        if let unnamed = controllerUnnamedRegisterText(),
           unnamed != vimLastSyncedClipboardText {
            vimLastSyncedClipboardText = unnamed
            UIPasteboard.general.string = unnamed
        }

        updateVimPollTimer(snapshot: snapshot)

        var published = snapshot
        if !accumulatedEffects.isEmpty || !snapshot.effects.isEmpty {
            published.effects = accumulatedEffects.isEmpty
                ? snapshot.effects : accumulatedEffects
        }
        // Issue #51: light any highlightedyank ranges (core #471
        // effect; absent on older cores) for the planner's
        // duration. Runs after `applyCaretSelection` above, whose
        // `setCaret` clears a previous flash.
        updateVimYankFlash(
            effects: published.effects, text: snapshot.text,
            textDidChange: appliedTextEdit)
        onVimSnapshot?(published)
        if !published.effects.isEmpty {
            onVimEffects?(published.effects, published)
        }

        // If a fold-aware landing correction moved the shell caret off a
        // hidden line, keep the core Vim cursor in sync so the next
        // motion starts from the visible position.
        let rawCoreCaret = VimOffsetConverter.characterOffset(
            forScalarOffset: snapshot.cursor, in: snapshot.text)
        if rawCoreCaret != caretCharIndex || snapshot.text != text {
            if vimController?.syncExternalCursor(caretCharIndex, in: text) == true,
               let refreshed = vimController?.refresh() {
                onVimSnapshot?(refreshed)
            }
        }
    }

    /// Lights (or clears) the highlightedyank flash for this
    /// snapshot's effects (issue #51). A fresh yank replaces any
    /// live flash and restarts its timer; a text-changing snapshot
    /// without a yank clears it (stale ranges); any other snapshot
    /// leaves a live flash and its timer untouched.
    private func updateVimYankFlash(
        effects: [VimEffect], text: String, textDidChange: Bool
    ) {
        let scalarRanges = effects.flatMap { effect -> [Range<Int>] in
            if case .yankHighlight(let ranges) = effect { return ranges }
            return []
        }
        let flash = VimYankFlashPlanner.characterRanges(
            forScalarRanges: scalarRanges, in: text)
        if flash.isEmpty {
            guard textDidChange else { return }
            vimYankFlashWorkItem?.cancel()
            vimYankFlashWorkItem = nil
            if vimYankFlashRanges != nil {
                vimYankFlashRanges = nil
                requestRedraw(.full)
            }
            return
        }
        vimYankFlashWorkItem?.cancel()
        vimYankFlashRanges = flash
        requestRedraw(.full)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            vimYankFlashRanges = nil
            vimYankFlashWorkItem = nil
            requestRedraw(.full)
        }
        vimYankFlashWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(VimYankFlashPlanner.durationMilliseconds),
            execute: work)
    }

    private func controllerUnnamedRegisterText() -> String? {
        vimController?.lastSnapshot?.registers.first { $0.name == "\"" }?.text
    }

    // MARK: - Mapping-timeout poll timer

    private func updateVimPollTimer(snapshot: VimSnapshot) {
        if snapshot.pendingKeys.isEmpty {
            stopVimPollTimer()
            return
        }
        guard vimPollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self, let controller = vimController else { return }
            if let document {
                controller.syncFoldStateIfNeeded(document.foldState)
            }
            let previousCaret = geometry.lineAndDisplayColumn(
                forCharacterIndex: caretCharIndex)
            let previousDamage = self.presentationDamageRectsForVimTransition()
            if let polled = controller.poll() {
                applyVimSnapshot(
                    polled, previousCaret: previousCaret,
                    previousDamage: previousDamage)
            }
            if controller.hasPendingMapping == false {
                stopVimPollTimer()
            }
        }
        timer.tolerance = 0.02
        RunLoop.main.add(timer, forMode: .common)
        vimPollTimer = timer
    }

    func stopVimPollTimer() {
        vimPollTimer?.invalidate()
        vimPollTimer = nil
    }

    // MARK: - Shell → core sync (non-engine edits)

    /// Pushes the view's text/caret into the engine after an edit
    /// that bypassed it (touch/Pencil, undo/redo, Cmd paste/cut,
    /// IME commits). No-op while applying a snapshot or while the
    /// texts already agree.
    func syncTextToVimIfNeeded() {
        guard vimEnabled, let controller = vimController, !applyingVimSync else { return }
        // IME marked-text preview stays out of the Vim mirror; commit
        // syncs the committed buffer once.
        guard !isMarkedTextComposing else { return }
        guard controller.lastSnapshot?.text != text else { return }
        if text.contains("\0") {
            // Issue #104: interior NUL cannot be synced into an engine
            // safely on this path; drop it and keep the full text on
            // the plain Swift editing path.
            fallBackToPlainSwiftEditing()
            return
        }
        if let snapshot = controller.syncExternalText(
            text, caretCharacterIndex: caretCharIndex) {
            // Core's replace_text/reseed path drops any pending mark
            // prefix; clear the shell's mirror here and only here (plus
            // Vim toggle/fallback). Caret-sync refreshes, markSaved/
            // markModified/loadVimrc refreshes, and mapping-timeout poll
            // snapshots all preserve core's pending_mark, so their
            // `pendingMarkLanding` must survive.
            pendingMarkLanding = false
            revealNextLanding = false
            applyVimSnapshot(snapshot)
        } else {
            // Refused sync (interior NUL: the pinned core's
            // `kestrel_vim_set_text` is a C-string export with no
            // `*_bytes` sibling, issue #104): the engine still holds
            // the pre-edit text, so feeding it another key would
            // apply its stale snapshot over the view — losing a NUL
            // paste. Drop the engine and edit on the plain Swift
            // path with the full text intact.
            fallBackToPlainSwiftEditing()
        }
    }

    /// Installs the Vim engine after an IME composition ends when the
    /// host enabled Vim while composing. Preserves the selection
    /// anchor and refreshes presentation/host state.
    func ensureVimControllerAfterCompositionIfNeeded() {
        guard vimEnabled, vimController == nil, !isMarkedTextComposing else { return }
        let preservedSelection = document?.primarySelection
        withSuppressedHostUpdates {
            installVimControllerIfNeeded()
            restoreVimPreservedSelection(preservedSelection)
            updateAccessibility()
            refreshTouchOverlays()
            requestRedraw(.full)
        }
        emitHostDocumentChange()
    }

    /// Leaves Vim for plain Swift editing with the document text
    /// intact after the engine could not accept the shell text
    /// (refused sync) or failed to install. Drops the controller so
    /// no key is fed to a stale engine and no later snapshot can be
    /// applied over the view, resets the transient Vim painting
    /// state, and publishes a chrome snapshot with the mode
    /// indicators off so the host status bar stops claiming Vim is
    /// driving the buffer. Mirrors the core-unavailable install
    /// fallback (`vimController = nil`); toggling Vim off and on
    /// (or reopening the document) re-tries the engine.
    private func fallBackToPlainSwiftEditing() {
        let last = vimController?.lastSnapshot
        pendingMarkLanding = false
        revealNextLanding = false
        stopVimPollTimer()
        vimController = nil
        vimCurrentMode = .normal
        vimCaretShape = .bar
        vimAdditionalSelectionRanges = nil
        vimEasymotionLabels = nil
        vimYankFlashWorkItem?.cancel()
        vimYankFlashWorkItem = nil
        vimYankFlashRanges = nil
        // Keep the engine's last options so the host's line-number /
        // wrap chrome does not jump; only the mode surfaces clear.
        onVimSnapshot?(VimSnapshot(
            mode: .normal, text: "", cursor: 0, modified: last?.modified ?? false,
            showMode: false, showCmd: false, showcmdText: "",
            pendingKeys: "", pendingOperator: nil, typedCount: nil,
            exInput: nil, searchInput: nil, incsearchRange: nil,
            visualSelections: [], sneakEnabled: last?.sneakEnabled ?? false,
            whichKeyDelayMs: last?.whichKeyDelayMs ?? 200,
            whichKeyHints: [], registers: [], effects: [],
            options: last?.options ?? VimOptions()))
        requestRedraw(.full)
    }

    /// Pushes a caret-only move (tap, Swift-routed arrow) into the
    /// engine and re-applies so visual selections track the head.
    func syncCursorToVimIfNeeded() {
        guard vimEnabled, let controller = vimController, !applyingVimSync else { return }
        guard !isMarkedTextComposing else { return }
        guard let last = controller.lastSnapshot else { return }
        let coreCaret = VimOffsetConverter.characterOffset(
            forScalarOffset: last.cursor, in: last.text)
        guard coreCaret != caretCharIndex || last.text != text else { return }
        if last.text != text {
            syncTextToVimIfNeeded()
            return
        }
        if text.contains("\0") {
            fallBackToPlainSwiftEditing()
            return
        }
        guard controller.syncExternalCursor(caretCharIndex, in: text) else {
            fallBackToPlainSwiftEditing()
            return
        }
        if let snapshot = controller.refresh() {
            applyVimSnapshot(snapshot)
        }
    }
}
