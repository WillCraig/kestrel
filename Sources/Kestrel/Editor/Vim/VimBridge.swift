import Foundation
import KestrelVim
import os

/// Native Swift bridge to the `KestrelVim.VimState` engine (migrated off
/// the C-ABI standalone handle). The shell still owns the displayed buffer
/// text, so the bridge keeps the documented loop: feed key notation, read
/// the state's text/status/hints/registers back, apply effects.
///
/// This type owns the engine state, encodes `VimKey`s as notation strings,
/// installs the clipboard adapter for `clipboard=unnamedplus`, and assembles
/// one `VimSnapshot` per feed from `VimState` accessors plus the effects
/// drained since the previous snapshot.
///
/// Not thread-safe: use from the main thread. Feed and snapshot intervals
/// are signposted (`VimFeed` / `VimSnapshot`, subsystem
/// `com.willcraig.kestrel`, category `Vim`).
public final class VimBridge {
    private var state: VimState?
    private let signposter = OSSignposter(
        subsystem: "com.willcraig.kestrel", category: "Vim")
    /// Effects produced by the last feed/poll, drained by the next
    /// `snapshot()` call.
    private var pendingEffects: [VimEffect] = []
    private var clipboardInstalled = false

    /// Whether the engine is alive.
    public var isAlive: Bool { state != nil }

    /// Creates an engine over `text` and applies Will's shipped ideavimrc
    /// (the shipped config enables highlightedyank and the easymotion
    /// overlay). `filename` seeds `%` / `:e %`.
    ///
    /// Interior NULs (issue #104): refuse instead of risking truncation of
    /// the document; the engine stays dead (`isAlive == false`) and callers
    /// fall back to plain Swift editing with the document intact.
    public init(text: String, filename: String? = nil) {
        guard !text.contains("\0") else { return }
        let state = VimState(text)
        self.state = state
        _ = loadShippedIdeavimrc()
        if let filename {
            _ = setFilename(filename)
        }
    }

    /// Monotonic millisecond clock for the engine's fake clock
    /// (mapping timeouts, Which-Key delay are measured against it).
    public static func nowMilliseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    /// Feeds one key as notation. Returns false on a dead handle.
    @discardableResult
    public func feed(_ key: VimKey, atMilliseconds atMs: UInt64) -> Bool {
        guard let state else { return false }
        let effects = state.feedAt(key.notation, atMs)
        pendingEffects.append(contentsOf: effects.compactMap(mapEffect))
        return true
    }

    /// Advances the engine clock, expiring mapping timeouts.
    @discardableResult
    public func poll(atMilliseconds atMs: UInt64) -> Bool {
        guard let state else { return false }
        pendingEffects.append(contentsOf: state.pollAt(atMs).compactMap(mapEffect))
        return true
    }

    /// Assembles the current snapshot (text + status + hints + unnamed
    /// register, plus any effects drained since the last snapshot). Nil on
    /// a dead handle.
    public func snapshot() -> VimSnapshot? {
        guard let state else { return nil }
        let interval = signposter.beginInterval("VimSnapshot")
        defer { signposter.endInterval("VimSnapshot", interval) }
        let effects = pendingEffects
        pendingEffects = []
        let pendingMapping = state.pendingMapping().map(\.notation).joined()
        let hints = state.whichKeyHints().filter { !$0.hidden }.map { entry in
            VimWhichKeyHint(
                keysDisplay: entry.keysDisplay,
                nextKey: entry.keys.last?.notation ?? "",
                description: entry.description,
                isGroup: entry.isGroup)
        }
        let options = state.options
        let marks = state.marks()
            .sorted { String($0.0) < String($1.0) }
            .map { VimMarkInfo(name: String($0.0), line: $0.1, col: $0.2) }
        return VimSnapshot(
            mode: VimMode(coreString: state.mode.rawValue),
            text: state.text,
            cursor: state.cursor,
            modified: state.modified,
            showMode: state.showMode(),
            showCmd: state.showCmd(),
            showcmdText: Self.showcmdText(
                typedCount: state.typedCount(),
                pendingOperator: state.pendingOperatorValue()?.keys,
                pendingMapping: pendingMapping),
            pendingKeys: pendingMapping,
            pendingOperator: state.pendingOperatorValue()?.keys,
            pendingMark: state.pendingMarkValue().map { String($0) },
            typedCount: state.typedCount(),
            exInput: state.exInput(),
            searchInput: state.searchInput().map { direction, text in
                VimSearchInput(isForward: direction == .forward, text: text)
            },
            incsearchRange: state.incsearchPreview().flatMap { pair in
                pair.0 <= pair.1 ? pair.0..<pair.1 : nil
            },
            visualSelections: state.visualSelections(),
            sneakEnabled: state.sneakEnabledValue(),
            whichKeyDelayMs: Int(state.whichKeyDelayMs()),
            whichKeyHints: hints,
            registers: register(named: "\"").map { [$0] } ?? [],
            effects: effects,
            options: VimOptions(
                number: options.number,
                relativeNumber: options.relativenumber,
                wrap: options.wrap,
                scrolloff: options.scrolloff,
                sidescrolloff: options.sidescrolloff,
                timeout: options.timeout,
                timeoutlen: Int(options.timeoutlen),
                whichKey: options.whichKey),
            easymotionLabels: state.easymotionLabels().map {
                VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
            },
            jumps: state.jumpPositions(),
            jumpIndex: state.jumpIndexValue(),
            marks: marks)
    }

    /// Feeds one key and returns the resulting snapshot.
    public func feedAndSnapshot(_ key: VimKey, atMilliseconds atMs: UInt64) -> VimSnapshot? {
        let interval = signposter.beginInterval("VimFeed")
        defer { signposter.endInterval("VimFeed", interval) }
        guard feed(key, atMilliseconds: atMs) else { return nil }
        return snapshot()
    }

    /// Fetches one register by its single-character name. Nil when the
    /// register is empty or invalid.
    public func register(named name: String) -> VimRegisterInfo? {
        guard let state else { return nil }
        let scalars = Array(name.unicodeScalars)
        guard scalars.count == 1, let register = RegisterName.fromChar(scalars[0]) else {
            return nil
        }
        guard let content = state.registers.get(register) else { return nil }
        let kind: String
        switch content.kind {
        case .charwise: kind = "charwise"
        case .linewise: kind = "linewise"
        case .blockwise: kind = "blockwise"
        }
        return VimRegisterInfo(
            name: name, text: content.text, kind: kind,
            truncated: content.text.count > 1024)
    }

    /// Replaces the engine text keeping mode/registers. Interior NULs are
    /// refused (never truncated).
    @discardableResult
    public func setText(_ text: String, cursorScalarOffset: Int) -> Bool {
        guard !text.contains("\0") else { return false }
        guard let state else { return false }
        state.replaceText(text, cursor: cursorScalarOffset)
        return true
    }

    /// Moves the engine cursor to a core scalar offset (shell taps).
    @discardableResult
    public func setCursor(scalarOffset: Int) -> Bool {
        guard let state else { return false }
        state.setCursor(scalarOffset)
        return true
    }

    /// Sets the engine's current file name (`%`, `:e %`).
    @discardableResult
    public func setFilename(_ name: String) -> Bool {
        guard let state else { return false }
        state.setFilename(name)
        return true
    }

    /// Sets the workspace root used to resolve `gf` file names.
    @discardableResult
    public func setWorkspaceRoot(_ root: String?) -> Bool {
        guard let state else { return false }
        state.setWorkspaceRoot(root ?? "")
        return true
    }

    /// Marks the buffer clean after a `:w` write completed.
    public func markSaved() {
        state?.markSaved()
    }

    /// Marks the buffer modified again (failed write).
    public func markModified() {
        state?.markModified()
    }

    /// Sets the `<C-f>`/`<C-b>` full-page line count.
    @discardableResult
    public func setPageLines(_ lines: Int) -> Bool {
        guard let state, lines > 0 else { return false }
        state.setPageLines(lines)
        return true
    }

    /// Sets the soft-wrap width in columns for `gj`/`gk` (0 = off).
    @discardableResult
    public func setWrapWidthColumns(_ columns: Int) -> Bool {
        guard let state, columns >= 0 else { return false }
        state.setWrapWidth(columns)
        return true
    }

    /// Sets the `>`/`<` shift width in columns.
    @discardableResult
    public func setShiftwidth(_ columns: Int) -> Bool {
        guard let state, columns > 0 else { return false }
        state.setShiftwidth(columns)
        return true
    }

    /// Sets the commentary `commentstring` (`gcc`/`gc{motion}`).
    @discardableResult
    public func setCommentstring(_ value: String) -> Bool {
        guard let state else { return false }
        state.setCommentstring(value)
        return true
    }

    /// Opts in/out of the easymotion label overlay.
    @discardableResult
    public func setEasymotionOverlay(_ enabled: Bool) -> Bool {
        guard let state else { return false }
        state.setEasymotionOverlay(enabled)
        return true
    }

    /// The pending easymotion labels right now.
    public func easymotionLabels() -> [VimEasymotionLabel]? {
        guard let state else { return nil }
        return state.easymotionLabels().map {
            VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    /// Begins an easymotion label session for `target` ahead of the cursor
    /// and returns the offered labels. Nil on a dead handle or invalid
    /// target length.
    public func beginEasymotion(
        kind: VimEasymotionKind, target: String
    ) -> [VimEasymotionLabel]? {
        guard let state else { return nil }
        let easymotionKind: EasymotionKind = kind == .twoChar ? .twoChar : .oneChar
        guard easymotionValidTarget(easymotionKind, target) else { return nil }
        _ = state.beginEasymotion(easymotionKind, target)
        return state.easymotionLabels().map {
            VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    /// Decodes one easymotion-labels JSON array (wire fixture tests).
    static func decodeEasymotionLabels(_ json: String) -> [VimEasymotionLabel] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode(
                [EasymotionLabelDTO].self, from: data)
        else { return [] }
        return dtos.map {
            VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    /// Installs clipboard callbacks for `clipboard=unnamedplus` routing.
    @discardableResult
    public func installClipboard(
        get: @escaping () -> String?,
        set: @escaping (String) -> Void
    ) -> Bool {
        guard let state else { return false }
        state.registers.clipboard = BridgeClipboard(get: get, set: set)
        clipboardInstalled = true
        return true
    }

    /// Removes the clipboard callbacks, restoring the engine's in-memory
    /// clipboard.
    public func clearClipboardCallbacks() {
        guard let state, clipboardInstalled else { return }
        state.registers.clipboard = InMemoryClipboard()
        clipboardInstalled = false
    }

    /// Loads a user ideavimrc, returning parse diagnostics with 1-based
    /// line numbers.
    public func loadIdeavimrc(_ text: String) -> [VimDiagnostic] {
        guard let state else { return [] }
        let diagnostics = state.loadIdeavimrc(text).map {
            VimDiagnostic(line: $0.line, message: $0.message)
        }
        // The easymotion overlay opt-in is shell state, not a vimrc option;
        // re-assert it in case the config load reset engine state.
        _ = setEasymotionOverlay(true)
        return diagnostics
    }

    /// Reloads Will's shipped ideavimrc ("Reset to Will's defaults").
    public func loadShippedIdeavimrc() -> [VimDiagnostic] {
        guard let state else { return [] }
        let diagnostics = state.loadShippedIdeavimrc().map {
            VimDiagnostic(line: $0.line, message: $0.message)
        }
        _ = setEasymotionOverlay(true)
        return diagnostics
    }

    /// Composes the `showcmd` status text from the status parts.
    public static func showcmdText(
        typedCount: Int?, pendingOperator: String?, pendingMapping: String
    ) -> String {
        var text = ""
        if let typedCount { text += String(typedCount) }
        if let pendingOperator { text += pendingOperator }
        text += pendingMapping
        return text
    }

    /// Decodes one effects JSON array (wire fixture tests for the C ABI
    /// shapes; live feeds map `KestrelVim.VimEffect` directly).
    static func decodeEffects(_ json: String) -> [VimEffect] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([EffectDTO].self, from: data)
        else { return [] }
        return dtos.compactMap(\.effect)
    }

    // MARK: - Effect mapping

    private func mapEffect(_ effect: KestrelVim.VimEffect) -> VimEffect? {
        switch effect {
        case .write(let path, _):
            return .write(path: path)
        case .quit:
            return .quit
        case .writeQuit(let onlyIfModified, let force, let path, _):
            return .writeQuit(onlyIfModified: onlyIfModified, force: force, path: path)
        case .edit(let path, let force):
            return .edit(path: path, force: force)
        case .openFile(let path, let raw):
            return .openFile(path: path, raw: raw)
        case .bufferDelete(let range, let name, let force):
            var buffer: Int?
            var vimRange: VimBufferRange?
            if let range {
                if range.start == range.end,
                   case .absolute(let n) = range.start.base,
                   range.start.offset == 0
                {
                    buffer = n
                } else {
                    vimRange = VimBufferRange(
                        startLine: absoluteLine(range.start),
                        endLine: absoluteLine(range.end))
                }
            }
            return .bufferClose(buffer: buffer, range: vimRange, name: name, force: force)
        case .message(let text):
            return .message(text)
        case .command(let id):
            return .command(id)
        case .yankHighlight(let ranges):
            return ranges.isEmpty ? nil : .yankHighlight(ranges: ranges)
        case .fold(let action, let line, let count):
            return .fold(action: action.asString, line: line, count: count)
        case .openUrl, .unconsumedKey, .bufferSwitch:
            return nil
        }
    }

    private func absoluteLine(_ expr: LineExpr) -> Int? {
        if case .absolute(let n) = expr.base { return n + expr.offset }
        return nil
    }
}

/// Clipboard bridge for `clipboard=unnamedplus`: reads plain text as
/// charwise content and writes text back, skipping interior-NUL content
/// rather than truncating it (matching the previous C callback contract).
private final class BridgeClipboard: VimClipboard {
    private let getTextClosure: () -> String?
    private let setTextClosure: (String) -> Void

    init(get: @escaping () -> String?, set: @escaping (String) -> Void) {
        self.getTextClosure = get
        self.setTextClosure = set
    }

    func setText(_ content: RegisterContent) {
        guard !content.text.contains("\0") else { return }
        setTextClosure(content.text)
    }

    func getText() -> RegisterContent? {
        guard let text = getTextClosure() else { return nil }
        return .charwise(text)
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
    /// Additive pending mark-jump key (`'` or `` ` ``, kestrel#131
    /// core slice); nil when no mark key is awaiting its name.
    var pendingMark: String?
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
        case pendingMark = "pending_mark"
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

