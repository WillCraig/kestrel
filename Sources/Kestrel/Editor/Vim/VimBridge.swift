import Foundation
import KestrelCore
import os

/// Swift bridge to the kestrel-core Vim engine C ABI (the
/// standalone `kestrel_vim_*` handle API from core #231; the
/// editor-handle bridge `kestrel_editor_vim_feed` /
/// `kestrel_editor_vim_mode` / `kestrel_editor_vim_enabled` from
/// core #236 is deliberately not used yet — it does not surface
/// effects/status/which-key, and the Swift view still owns the
/// buffer text, so the documented #231 shell loop applies:
/// feed notation, read text + status + hints back, apply).
///
/// This type owns the handle's lifetime, encodes `VimKey`s as
/// notation strings for `kestrel_vim_feed_at`, and assembles one
/// `VimSnapshot` per feed from the separate `kestrel_vim_text` /
/// `kestrel_vim_status` / `kestrel_vim_which_key_hints` /
/// `kestrel_vim_register` calls (effects JSON from the feed poll
/// is stashed and drained into the next snapshot).
///
/// Not thread-safe: use from the main thread, like `KestrelCore`.
/// Feed and snapshot intervals are signposted (`VimFeed` /
/// `VimSnapshot`, subsystem `com.willcraig.kestrel`, category
/// `Vim`) — this is the frame-adjacent hot path.
///
/// Issue #41 wiring on the standalone handle (the editor handle
/// gained the same exports in core #365/#368; its clipboard
/// export is core #372, still open): the additive `options`
/// object of the status JSON is decoded into every snapshot,
/// the viewport setters (`page_lines`/`wrap_width`/
/// `shiftwidth`/`commentstring`) forward the shell's layout
/// values, and pasteboard callbacks bridge
/// `clipboard=unnamedplus` to `UIPasteboard` in both directions.
public final class VimBridge {
    private var handle: OpaquePointer?
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "Vim")
    /// Effects decoded from the last feed/poll, drained by the
    /// next `snapshot()` call.
    private var pendingEffects: [VimEffect] = []
    /// Retained clipboard backend while callbacks are installed;
    /// the C callbacks reach it through the user-data pointer
    /// (unretained — this property is the sole owner, and the
    /// callbacks are cleared before it is released).
    private var clipboardBox: VimClipboardBox?

    /// Whether the engine handle was created.
    public var isAlive: Bool { handle != nil }

    /// Creates an engine over `text` and applies Will's shipped
    /// ideavimrc (the standalone handle starts from `VimState::new`
    /// defaults, so the shell loads the shipped config explicitly).
    /// `filename` seeds `%` / `:e %` via `kestrel_vim_set_filename`.
    ///
    /// Interior NULs (issue #104): `kestrel_vim_new` is a C-string
    /// export with no length-prefixed sibling in the pinned core
    /// (none at 5edf9ab either), so NUL-containing text would seed
    /// the engine truncated — and the first snapshot would then
    /// overwrite the view's full text with the truncated prefix.
    /// Refuse instead: the handle stays dead (`isAlive == false`),
    /// and callers fall back to plain Swift editing with the
    /// document intact. The fix belongs in kestrel-core
    /// (`kestrel_vim_new_bytes` / `kestrel_vim_set_text_bytes`).
    public init(text: String, filename: String? = nil) {
        guard !text.contains("\0") else {
            handle = nil
            return
        }
        handle = text.withCString { kestrel_vim_new($0) }
        if handle != nil {
            _ = loadShippedIdeavimrc()
            if let filename {
                _ = setFilename(filename)
            }
        }
    }

    deinit {
        if let handle {
            if clipboardBox != nil {
                // Uninstall before releasing the box the C
                // callbacks point at, and before closing.
                _ = kestrel_vim_set_clipboard_callbacks(
                    handle, nil, nil, nil, nil)
                clipboardBox = nil
            }
            kestrel_vim_close(handle)
        }
    }

    /// Monotonic millisecond clock for the engine's fake clock
    /// (mapping timeouts, Which-Key delay are measured against it).
    public static func nowMilliseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    /// Feeds one key as notation. Returns false on a dead handle or
    /// an FFI error (the view then falls back to plain Swift editing).
    @discardableResult
    public func feed(_ key: VimKey, atMilliseconds atMs: UInt64) -> Bool {
        guard let handle else { return false }
        let json = key.notation.withCString { notationPtr in
            stringOut { out in kestrel_vim_feed_at(handle, notationPtr, atMs, out) }
        }
        guard let json else { return false }
        pendingEffects.append(contentsOf: Self.decodeEffects(json))
        return true
    }

    /// Advances the engine clock, expiring mapping timeouts (a lone
    /// buffered Insert `j` lands as text after `timeoutlen`).
    @discardableResult
    public func poll(atMilliseconds atMs: UInt64) -> Bool {
        guard let handle else { return false }
        let json = stringOut { out in kestrel_vim_poll_at(handle, atMs, out) }
        guard let json else { return false }
        pendingEffects.append(contentsOf: Self.decodeEffects(json))
        return true
    }

    /// Assembles the current snapshot (text + status + hints +
    /// the unnamed register, plus any effects drained since the
    /// last snapshot). Nil on a dead handle or undecodable output
    /// (a version-skewed core must not wedge the editor).
    public func snapshot() -> VimSnapshot? {
        guard let handle else { return nil }
        let interval = signposter.beginInterval("VimSnapshot")
        defer { signposter.endInterval("VimSnapshot", interval) }
        guard let text = stringOut({ out in kestrel_vim_text(handle, out) }),
              let statusJSON = stringOut({ out in kestrel_vim_status(handle, out) }),
              let status = Self.decodeStatus(statusJSON),
              let hintsJSON = stringOut({ out in kestrel_vim_which_key_hints(handle, out) })
        else { return nil }

        let effects = pendingEffects
        pendingEffects = []
        return VimSnapshot(
            mode: VimMode(coreString: status.mode),
            text: text,
            cursor: status.cursor,
            modified: status.modified,
            showMode: status.showMode,
            showCmd: status.showCmd,
            showcmdText: Self.showcmdText(
                typedCount: status.typedCount,
                pendingOperator: status.pendingOperator,
                pendingMapping: status.pendingMapping),
            pendingKeys: status.pendingMapping,
            pendingOperator: status.pendingOperator,
            typedCount: status.typedCount,
            exInput: status.exInput,
            searchInput: status.searchInput.map {
                VimSearchInput(isForward: $0.direction != "backward", text: $0.text)
            },
            incsearchRange: status.incsearchPreview.flatMap { pair in
                pair.count == 2 ? pair[0]..<pair[1] : nil
            },
            visualSelections: status.visualSelections.compactMap { pair in
                pair.count == 2 ? pair[0]..<pair[1] : nil
            },
            sneakEnabled: status.sneakEnabled,
            whichKeyDelayMs: status.whichKeyDelayMs ?? 200,
            whichKeyHints: Self.decodeHints(hintsJSON),
            registers: register(named: "\"").map { [$0] } ?? [],
            effects: effects,
            options: status.options?.vimOptions ?? VimOptions(),
            easymotionLabels: (status.easymotionLabels ?? []).map {
                VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
            },
            jumps: status.jumps ?? [],
            jumpIndex: status.jumpIndex,
            marks: status.marks.map { marks in
                marks.map {
                    VimMarkInfo(name: $0.mark, line: $0.line, col: $0.col)
                }
            })
    }

    /// Feeds one key and returns the resulting snapshot.
    public func feedAndSnapshot(_ key: VimKey, atMilliseconds atMs: UInt64) -> VimSnapshot? {
        let interval = signposter.beginInterval("VimFeed")
        defer { signposter.endInterval("VimFeed", interval) }
        guard feed(key, atMilliseconds: atMs) else { return nil }
        return snapshot()
    }

    /// Fetches one register by its single-character name (`a`–`z`,
    /// `A`–`Z`, `0`–`9`, `-`, `+`, `*`, `/`, `%`, `"`, `_`); nil when
    /// the register is empty or invalid.
    public func register(named name: String) -> VimRegisterInfo? {
        guard let handle else { return nil }
        let json = name.withCString { namePtr in
            stringOut { out in kestrel_vim_register(handle, namePtr, out) }
        }
        guard let json, json != "null",
              let data = json.data(using: .utf8),
              let dto = try? JSONDecoder().decode(RegisterDTO.self, from: data)
        else { return nil }
        return VimRegisterInfo(
            name: name, text: dto.text, kind: dto.kind,
            truncated: dto.text.count > 1024)
    }

    /// Replaces the engine text (shell-side edits: touch/Pencil,
    /// Cmd-Z undo, Cmd-V paste) keeping mode/registers — see
    /// `kestrel_vim_set_text`. `cursorScalarOffset` is a core char
    /// (scalar) offset, applied exactly (no Normal clamp).
    ///
    /// Interior NULs (issue #104): `kestrel_vim_set_text` is a
    /// C-string export with no length-prefixed sibling in the
    /// pinned core, so NUL-containing text (a Cmd-V paste of it)
    /// would sync truncated — and the refreshed snapshot would
    /// then overwrite the view's full text with the prefix.
    /// Refuse the sync instead (engine untouched, false returned;
    /// `syncExternalText` surfaces nil and the view drops this
    /// stale controller to stay on the plain Swift path with the
    /// full text — a later key must never apply the pre-edit
    /// snapshot over a NUL paste). The buffer stays plain Swift
    /// until a core `*_bytes` export lands (or Vim is toggled /
    /// the document reopened without the NUL); silent truncation
    /// and stale-snapshot overwrite are both worse failures.
    @discardableResult
    public func setText(_ text: String, cursorScalarOffset: Int) -> Bool {
        guard !text.contains("\0") else { return false }
        guard let handle else { return false }
        return text.withCString {
            kestrel_vim_set_text(handle, $0, cursorScalarOffset).rawValue == 0
        }
    }

    /// Moves the engine cursor to a core scalar offset (shell taps).
    /// The core clamps per its mode rules (`kestrel_vim_set_cursor`).
    @discardableResult
    public func setCursor(scalarOffset: Int) -> Bool {
        guard let handle else { return false }
        return kestrel_vim_set_cursor(handle, scalarOffset).rawValue == 0
    }

    /// Sets the engine's current file name (`%`, `:e %`).
    @discardableResult
    public func setFilename(_ name: String) -> Bool {
        guard let handle else { return false }
        return name.withCString {
            kestrel_vim_set_filename(handle, $0).rawValue == 0
        }
    }

    /// Sets the workspace root used to resolve `gf` file names
    /// when the buffer filename has no directory component
    /// (core #617, `kestrel_vim_set_workspace_root`). Nil (or
    /// empty) clears it. Call when a folder is opened and
    /// whenever the workspace changes.
    @discardableResult
    public func setWorkspaceRoot(_ root: String?) -> Bool {
        guard let handle else { return false }
        return (root ?? "").withCString {
            kestrel_vim_set_workspace_root(handle, $0).rawValue == 0
        }
    }

    /// Marks the buffer clean after a `:w` write completed.
    public func markSaved() {
        guard let handle else { return }
        kestrel_vim_mark_saved(handle)
    }

    /// Marks the buffer modified again. The engine clears its
    /// modified flag when a write effect fires, so the shell calls
    /// this when the actual file write fails (the status bar must
    /// not claim "saved" for a write that never reached disk).
    public func markModified() {
        guard let handle else { return }
        kestrel_vim_mark_modified(handle)
    }

    /// Sets the `<C-f>`/`<C-b>` full-page line count from the
    /// shell viewport (`kestrel_vim_set_page_lines`; the engine
    /// clamps to ≥ 2, half pages use half of it). Call on layout
    /// and font changes; the value survives bridge reseeds.
    @discardableResult
    public func setPageLines(_ lines: Int) -> Bool {
        guard let handle, lines > 0 else { return false }
        return kestrel_vim_set_page_lines(handle, lines).rawValue == 0
    }

    /// Sets the soft-wrap width in columns for `gj`/`gk`
    /// (`kestrel_vim_set_wrap_width`; 0 = lines not wrapped).
    /// The engine only honours it while `wrap` is on.
    @discardableResult
    public func setWrapWidthColumns(_ columns: Int) -> Bool {
        guard let handle, columns >= 0 else { return false }
        return kestrel_vim_set_wrap_width(handle, columns).rawValue == 0
    }

    /// Sets the `>`/`<` shift width in columns
    /// (`kestrel_vim_set_shiftwidth`). Note a later ideavimrc
    /// load re-syncs this from its `shiftwidth` option, so the
    /// shell calls it after loading a config when it wants its
    /// detected/settings value to stand.
    @discardableResult
    public func setShiftwidth(_ columns: Int) -> Bool {
        guard let handle, columns > 0 else { return false }
        return kestrel_vim_set_shiftwidth(handle, columns).rawValue == 0
    }

    /// Sets the commentary `commentstring` (`gcc`/`gc{motion}`),
    /// e.g. `"// %s"`. An explicit value wins over the
    /// filename-derived one from `setFilename`.
    @discardableResult
    public func setCommentstring(_ value: String) -> Bool {
        guard let handle else { return false }
        return value.withCString {
            kestrel_vim_set_commentstring(handle, $0).rawValue == 0
        }
    }

    /// Opts in/out of the easymotion label overlay
    /// (`kestrel_vim_set_easymotion_overlay`, core #550): when on,
    /// a typed sneak gesture (and `<Plug>(easymotion-…)` jumps)
    /// labels every match and waits for a label keypress instead
    /// of landing on the first match. The shell enables this at
    /// install/config-load (see `loadShippedIdeavimrc`); turning
    /// it off drops any pending label session.
    @discardableResult
    public func setEasymotionOverlay(_ enabled: Bool) -> Bool {
        guard let handle else { return false }
        return kestrel_vim_set_easymotion_overlay(
            handle, enabled ? 1 : 0).rawValue == 0
    }

    /// The pending easymotion labels right now
    /// (`kestrel_vim_easymotion_labels`, core #550) — the same
    /// value the status JSON's `easymotion_labels` field carries
    /// into every snapshot. Nil on a dead handle or FFI error.
    public func easymotionLabels() -> [VimEasymotionLabel]? {
        guard let handle else { return nil }
        let json = stringOut { out in kestrel_vim_easymotion_labels(handle, out) }
        guard let json else { return nil }
        return Self.decodeEasymotionLabels(json)
    }

    /// Begins an easymotion label session for `target` ahead of
    /// the cursor (`kestrel_vim_easymotion_begin`, core #550) and
    /// returns the offered labels. With several matches the
    /// session pends (labels ride the next snapshot's
    /// `easymotionLabels`); with exactly one the jump already
    /// happened and with none nothing moved (both return `[]`).
    /// A pending operator is captured and applies to the chosen
    /// match. Nil on a dead handle, wrong-length target, or FFI
    /// error.
    public func beginEasymotion(
        kind: VimEasymotionKind, target: String
    ) -> [VimEasymotionLabel]? {
        guard let handle else { return nil }
        let json = target.withCString { targetPtr in
            stringOut { out in
                kestrel_vim_easymotion_begin(
                    handle, Int32(kind.rawValue), targetPtr, out)
            }
        }
        guard let json else { return nil }
        return Self.decodeEasymotionLabels(json)
    }

    /// Decodes one easymotion-labels JSON array
    /// (`[{"label": string, "offset": char offset}, …]`, core
    /// #550). Internal so unit tests can pin the wire shape
    /// without a live engine.
    static func decodeEasymotionLabels(_ json: String) -> [VimEasymotionLabel] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode(
                [EasymotionLabelDTO].self, from: data)
        else { return [] }
        return dtos.map {
            VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    /// Feeds one setup ex command directly through the C ABI,
    /// discarding its effects JSON (nothing lands in
    /// `pendingEffects`): shell-side opt-ins with no dedicated
    /// setter export (see `loadShippedIdeavimrc`).
    private func feedSetupNotation(_ notation: String) {
        guard let handle else { return }
        _ = notation.withCString { notationPtr in
            stringOut { out in
                kestrel_vim_feed_at(handle, notationPtr, Self.nowMilliseconds(), out)
            }
        }
    }

    /// Installs system-clipboard callbacks for
    /// `clipboard=unnamedplus` routing
    /// (`kestrel_vim_set_clipboard_callbacks`): `get` supplies the
    /// current pasteboard text for puts (nil = empty/unavailable),
    /// `set` receives yanked/deleted register text. Dormant
    /// unless the loaded config sets `unnamedplus`; null
    /// callbacks (see `clearClipboardCallbacks`) restore the
    /// engine's in-memory clipboard. Callbacks run on the
    /// feeding thread (the main thread by contract above).
    @discardableResult
    public func installClipboard(
        get: @escaping () -> String?,
        set: @escaping (String) -> Void
    ) -> Bool {
        guard let handle else { return false }
        let box = VimClipboardBox(get: get, set: set)
        let userData = Unmanaged.passUnretained(box).toOpaque()
        let status = kestrel_vim_set_clipboard_callbacks(
            handle, vimClipboardGet, userData, vimClipboardSet, userData)
        guard status.rawValue == 0 else { return false }
        clipboardBox = box
        return true
    }

    /// Removes the clipboard callbacks, restoring the engine's
    /// in-memory clipboard.
    public func clearClipboardCallbacks() {
        guard let handle, clipboardBox != nil else { return }
        _ = kestrel_vim_set_clipboard_callbacks(handle, nil, nil, nil, nil)
        clipboardBox = nil
    }

    /// Loads a user ideavimrc, returning parse diagnostics with
    /// 1-based line numbers (empty when the file parsed clean).
    public func loadIdeavimrc(_ text: String) -> [VimDiagnostic] {
        guard let handle else { return [] }
        let json = text.withCString { textPtr in
            stringOut { out in kestrel_vim_load_ideavimrc(handle, textPtr, out) }
        }
        let diagnostics = Self.decodeDiagnostics(json)
        // The easymotion overlay opt-in is C-API state, not a
        // vimrc option; re-assert it in case the config load
        // reset engine state (issue #54). Options the user's
        // file sets (or leaves at core defaults) stand as loaded.
        _ = setEasymotionOverlay(true)
        return diagnostics
    }

    /// Reloads Will's shipped ideavimrc ("Reset to Will's defaults").
    public func loadShippedIdeavimrc() -> [VimDiagnostic] {
        guard let handle else { return [] }
        let json = stringOut { out in kestrel_vim_load_shipped_ideavimrc(handle, out) }
        let diagnostics = Self.decodeDiagnostics(json)
        // Shipped-defaults opt-ins (issue #54): core defaults
        // `highlightedyank` off and the shipped config does not
        // set it, so the #52 flash would never fire live; the
        // easymotion overlay (core #550) likewise defaults off.
        // Turn both on for the shipped config only — a user
        // vimrc load replaces them with the file's own values.
        // (`:set` has no dedicated setter export, hence the
        // direct setup feed; its effects JSON is discarded.)
        //
        // Pre-existing on main (#131): core `apply_config` preserves
        // pending input and `replace_text` preserves Insert/Replace
        // mode and does not clear `pending_bracket`/Insert-only flags.
        //
        // Mode-gated improvement (issue #741 slice 6): read the live
        // core mode from the fresh status JSON just before deciding.
        // In Normal/Visual/Select, reset core's cleared transient
        // pendings (pending mark/operator/count/mapping/search/ex and
        // visual selection; text, registers, marks, folds, undo and
        // modified are preserved) through the existing `replace_text`
        // sync (`setText` with unchanged text + cursor) before feeding
        // the setup ex command — no new ABI.
        //
        // Do NOT run that reset in Insert/Replace (or an unknown mode):
        // `replace_text` clears `insert_session` (`state.rs:1732`),
        // which on main survives so Esc commits the insert/replace undo
        // snapshot, sets `modified = true`, and `u` restores pre-reset
        // text. Skipping the reset in Insert/Replace keeps the main
        // path exactly (raw setup feed still runs; pre-existing #131
        // corruption and option-not-applied remain, with session/undo
        // semantics no worse than main). `pending_bracket` is also not
        // cleared by `replace_text`, so Normal with a pending `[`/`]`
        // remains the pre-existing #131 corruption.
        let statusJSON = stringOut { out in kestrel_vim_status(handle, out) }
        let status = statusJSON.flatMap(Self.decodeStatus)
        let coreMode = status?.mode
        let resetIsSafe = coreMode.map(Self.canResetTransientInput(mode:)) ?? false
        let resetSucceeded: Bool
        if resetIsSafe, let status,
           let currentText = stringOut({ out in kestrel_vim_text(handle, out) }),
           setText(currentText, cursorScalarOffset: status.cursor) {
            resetSucceeded = true
        } else {
            resetSucceeded = false
        }
        // Safe mode with a failed reset skips the raw feed (prevents
        // corruption); Insert/Replace/unknown skip the reset and keep
        // main's raw feed so session/undo/modified behavior is unchanged.
        if resetSucceeded || !resetIsSafe {
            feedSetupNotation(":set highlightedyank<CR>")
        }
        _ = setEasymotionOverlay(true)
        return diagnostics
    }

    /// Modes where the same-text `replace_text` reset is a strict
    /// improvement (it clears pending mark/operator/count/mapping/
    /// search/ex/visual without dropping an active insert session).
    /// Insert/Replace are excluded because `replace_text` preserves
    /// the mode but clears `insert_session`, making reset corruption
    /// un-undoable/unmodified versus main (#131).
    static func canResetTransientInput(mode: String) -> Bool {
        switch mode {
        case "normal", "visual", "visual_line", "visual_block",
             "select", "select_line", "select_block":
            return true
        default:
            return false
        }
    }

    /// Composes the `showcmd` status text from the status parts
    /// (the core #231 status JSON has no pre-composed string):
    /// typed count, then operator spelling, then the buffered
    /// mapping prefix — e.g. `2dw`, ` g`, `"a`.
    public static func showcmdText(
        typedCount: Int?, pendingOperator: String?, pendingMapping: String
    ) -> String {
        var text = ""
        if let typedCount { text += String(typedCount) }
        if let pendingOperator { text += pendingOperator }
        text += pendingMapping
        return text
    }

    // MARK: - FFI string-out plumbing

    /// Runs one out-string export and returns the owned string
    /// (freed exactly once), or nil on a non-Ok status.
    private func stringOut(
        _ call: (UnsafeMutablePointer<KestrelString>) -> KestrelStatus
    ) -> String? {
        var out = KestrelString(ptr: nil, len: 0)
        // Free on every path (S5): a non-Ok return can still have
        // filled `out` (some exports write the string before
        // validating), and `kestrel_string_free` on the zeroed
        // string is a core-supported no-op.
        defer { kestrel_string_free(&out) }
        guard call(&out).rawValue == 0 else { return nil }
        guard out.len > 0, let ptr = out.ptr else { return "" }
        return String(decoding: Data(bytes: ptr, count: out.len), as: UTF8.self)
    }

    private static func decodeDiagnostics(_ json: String?) -> [VimDiagnostic] {
        guard let json, let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([DiagnosticDTO].self, from: data)
        else { return [] }
        return dtos.map { VimDiagnostic(line: $0.line, message: $0.message) }
    }

    private static func decodeStatus(_ json: String) -> StatusDTO? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StatusDTO.self, from: data)
    }

    private static func decodeHints(_ json: String) -> [VimWhichKeyHint] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([HintDTO].self, from: data)
        else { return [] }
        return dtos.compactMap { dto in
            guard !dto.hidden else { return nil }
            return VimWhichKeyHint(
                keysDisplay: dto.keysDisplay,
                nextKey: dto.nextKey ?? "",
                description: dto.description,
                isGroup: dto.isGroup)
        }
    }

    /// Decodes one effects JSON array (the `kestrel_vim_feed_at` /
    /// `kestrel_vim_poll_at` out payload). Internal so unit tests
    /// can pin the wire shapes (including additive kinds a pinned
    /// core may not emit yet) without a live engine.
    static func decodeEffects(_ json: String) -> [VimEffect] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([EffectDTO].self, from: data)
        else { return [] }
        return dtos.compactMap(\.effect)
    }
}

// MARK: - JSON DTOs (wire mirror of capi vim.rs, core #231)

private struct DiagnosticDTO: Decodable {
    var line: Int
    var message: String
}

private struct StatusDTO: Decodable {
    var mode: String
    var cursor: Int
    var modified: Bool
    var pendingOperator: String?
    var typedCount: Int?
    var searchInput: SearchInputDTO?
    var incsearchPreview: [Int]?
    var exInput: String?
    var visualSelections: [[Int]]
    var pendingMapping: String
    var showMode: Bool
    var showCmd: Bool
    var sneakEnabled: Bool
    var whichKeyDelayMs: Int?
    /// Additive `options` object (core #368); nil on older cores.
    var options: OptionsDTO?
    /// Additive easymotion labels (core #550:
    /// `[{"label", "offset"}, …]`); nil on older cores.
    var easymotionLabels: [EasymotionLabelDTO]?
    /// Additive jump list (core #520: char offsets, oldest
    /// first) plus its current-entry index (kestrel #101 core
    /// PR); nil on older cores.
    var jumps: [Int]?
    var jumpIndex: Int?
    /// Additive named marks (core #841, kestrel #101:
    /// `[{"mark", "line", "col"}, …]` 0-based); nil on cores
    /// older than #841 (the panel then reports marks as not
    /// tracked).
    var marks: [MarkDTO]?

    enum CodingKeys: String, CodingKey {
        case mode, cursor, modified, exInput = "ex_input"
        case pendingOperator = "pending_operator"
        case typedCount = "typed_count"
        case searchInput = "search_input"
        case incsearchPreview = "incsearch_preview"
        case visualSelections = "visual_selections"
        case pendingMapping = "pending_mapping"
        case showMode = "show_mode"
        case showCmd = "show_cmd"
        case sneakEnabled = "sneak_enabled"
        case whichKeyDelayMs = "which_key_delay_ms"
        case options
        case easymotionLabels = "easymotion_labels"
        case jumps
        case jumpIndex = "jump_index"
        case marks
    }
}

/// Wire mirror of one status mark (kestrel #101 core PR): the
/// mark name and its 0-based (line, col) char position.
private struct MarkDTO: Decodable {
    var mark: String
    var line: Int
    var col: Int
}

/// Wire mirror of one easymotion label (core #550): the keypress
/// label and the buffer char (scalar) offset it jumps to.
private struct EasymotionLabelDTO: Decodable {
    var label: String
    var offset: Int
}

/// Wire mirror of the status JSON `options` object (core
/// #368/#349). Every field optional so a partial/older object
/// still decodes; missing fields fall back to Vim defaults.
private struct OptionsDTO: Decodable {
    var number: Bool?
    var relativenumber: Bool?
    var wrap: Bool?
    var scrolloff: Int?
    var sidescrolloff: Int?
    var timeout: Bool?
    var timeoutlen: Int?
    var whichKey: Bool?

    enum CodingKeys: String, CodingKey {
        case number, relativenumber, wrap, scrolloff, sidescrolloff
        case timeout, timeoutlen
        case whichKey = "which_key"
    }

    var vimOptions: VimOptions {
        let fallback = VimOptions()
        return VimOptions(
            number: number ?? fallback.number,
            relativeNumber: relativenumber ?? fallback.relativeNumber,
            wrap: wrap ?? fallback.wrap,
            scrolloff: scrolloff ?? fallback.scrolloff,
            sidescrolloff: sidescrolloff ?? fallback.sidescrolloff,
            timeout: timeout ?? fallback.timeout,
            timeoutlen: timeoutlen ?? fallback.timeoutlen,
            whichKey: whichKey ?? fallback.whichKey)
    }
}

private struct SearchInputDTO: Decodable {
    var direction: String
    var text: String
}

private struct HintDTO: Decodable {
    var name: String
    var keysDisplay: String
    var description: String
    var hidden: Bool
    var isGroup: Bool
    var nextKey: String?

    enum CodingKeys: String, CodingKey {
        case name, description, hidden, isGroup = "is_group"
        case keysDisplay = "keys_display"
        case nextKey = "next_key"
    }
}

private struct RegisterDTO: Decodable {
    var text: String
    var kind: String
    var width: Int?
}

private struct EffectDTO: Decodable {
    var kind: String
    var path: String?
    var onlyIfModified: Bool?
    var force: Bool?
    /// Message text (`{"kind":"message","text":…}`).
    var text: String?
    /// Registry command id (`{"kind":"command","id":…}`).
    var id: String?
    /// Yank ranges (`{"kind":"yank_highlight","ranges":[[s,e],…]}`,
    /// core #471; absent on older cores).
    var ranges: [[Int]]?
    /// File name as written (`{"kind":"open_file","raw":…}`,
    /// core #617).
    var raw: String?
    /// `:bd` payload (core #613, on the `buffer.close`
    /// command): 1-based buffer number, buffer name, and the
    /// leading address range. Absent for a bare `:bd`.
    var buffer: Int?
    var name: String?
    var range: BufferRangeDTO?
    /// Fold effect payload (issue #741 slice 5): action spelling,
    /// 0-based logical line, and optional count.
    var action: String?
    var line: Int?
    var count: Int?

    enum CodingKeys: String, CodingKey {
        case kind, path, force, text, id, ranges, raw, buffer, name, range
        case action, line, count
        case onlyIfModified = "only_if_modified"
    }

    var effect: VimEffect? {
        switch kind {
        case "write": return .write(path: path)
        case "quit": return .quit
        case "write_quit":
            return .writeQuit(
                onlyIfModified: onlyIfModified ?? false,
                force: force ?? false, path: path)
        case "edit": return .edit(path: path, force: force ?? false)
        case "open_file":
            // `gf`/`gF` (core #617): a payload-less open_file
            // (skewed core) drops instead of opening "".
            guard let path, !path.isEmpty else { return nil }
            return .openFile(path: path, raw: raw ?? path)
        case "message": return .message(text ?? "")
        case "command":
            // `:bd[elete]` rides the `buffer.close` command id
            // (core #613) with its target payload; surface it
            // as its own effect so the shell closes the right
            // tab instead of always the current one.
            if id == "buffer.close" {
                return .bufferClose(
                    buffer: buffer, range: range?.vimRange,
                    name: name, force: force ?? false)
            }
            return .command(id ?? "")
        case "yank_highlight":
            let ranges = (ranges ?? []).compactMap { pair -> Range<Int>? in
                guard pair.count == 2, pair[0] <= pair[1] else { return nil }
                return pair[0]..<pair[1]
            }
            return ranges.isEmpty ? nil : .yankHighlight(ranges: ranges)
        case "fold":
            guard let action, !action.isEmpty, let line else { return nil }
            return .fold(action: action, line: line, count: count)
        default: return nil
        }
    }
}

/// Wire mirror of one `:bd` address (`{"start":…,"end":…}`,
/// core #613): each end is a line expr carrying at most one
/// base (`absolute`/`dollar`/`dot`/`mark`/`pattern`+`backward`)
/// plus an `offset`. Only the absolute base resolves to a
/// buffer number shell-side; the rest decode as nil.
private struct BufferRangeDTO: Decodable {
    var start: LineExprDTO?
    var end: LineExprDTO?

    var vimRange: VimBufferRange {
        VimBufferRange(
            startLine: start?.absolute, endLine: end?.absolute)
    }
}

private struct LineExprDTO: Decodable {
    var absolute: Int?
    var offset: Int?
}

// MARK: - Clipboard callbacks (issue #41)

/// Retained owner of the clipboard closures; the C callbacks
/// recover it from the user-data pointer. The owning `VimBridge`
/// clears the callbacks before releasing the box, so the
/// unretained pointer is valid for every call.
private final class VimClipboardBox {
    let get: () -> String?
    let set: (String) -> Void

    init(get: @escaping () -> String?, set: @escaping (String) -> Void) {
        self.get = get
        self.set = set
    }
}

/// `KestrelVimClipboardGetCallback`: supply the current
/// pasteboard text as a core-owned string (via
/// `kestrel_string_clone`, freed by the core after the call).
/// Returns 0 when no text is available.
private func vimClipboardGet(
    _ userData: UnsafeMutableRawPointer?,
    _ out: UnsafeMutablePointer<KestrelString>?
) -> Int32 {
    guard let userData, let out else { return 0 }
    let box = Unmanaged<VimClipboardBox>.fromOpaque(userData).takeUnretainedValue()
    guard let text = box.get() else { return 0 }
    let bytes = [UInt8](text.utf8)
    let status = bytes.withUnsafeBufferPointer { buffer in
        kestrel_string_clone(buffer.baseAddress, bytes.count, out)
    }
    return status.rawValue == 0 ? 1 : 0
}

/// `KestrelVimClipboardSetCallback`: record yanked/deleted
/// register text on the pasteboard. The kind code/block width
/// are ignored — the pasteboard carries plain text (blockwise
/// registers lose their rectangle, as with any system-clipboard
/// yank). Interior-NUL text never reaches here (the core skips
/// it rather than truncating; the callback is a C string with no
/// length-prefixed sibling yet, issue #104). The shell still
/// delivers such yanks to the pasteboard: the snapshot's
/// unnamed register arrives length-prefixed (register JSON) and
/// `MetalEditorView+Vim` mirrors it to `UIPasteboard`.
private func vimClipboardSet(
    _ userData: UnsafeMutableRawPointer?,
    _ text: UnsafePointer<CChar>?,
    _ kind: Int32,
    _ width: Int
) {
    guard let userData, let text else { return }
    let box = Unmanaged<VimClipboardBox>.fromOpaque(userData).takeUnretainedValue()
    box.set(String(cString: text))
}
