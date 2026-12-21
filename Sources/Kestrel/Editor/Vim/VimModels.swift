import Foundation

/// Vim mode in the editor UI (issue #16). Raw values are the exact
/// strings the core status JSON carries (`kestrel_vim_status` in
/// kestrel-capi, #231); an unrecognised mode string decodes as
/// `.normal` so a newer core never wedges the shell.
public enum VimMode: String, CaseIterable {
    case normal
    case insert
    case visual
    case visualLine = "visual_line"
    case visualBlock = "visual_block"
    case select
    case selectLine = "select_line"
    case selectBlock = "select_block"
    case replace

    public init(coreString: String) {
        self = VimMode(rawValue: coreString) ?? .normal
    }

    /// The `showmode` status-bar indicator (`-- NORMAL --`, …).
    public var indicatorText: String {
        switch self {
        case .normal: return "-- NORMAL --"
        case .insert: return "-- INSERT --"
        case .visual: return "-- VISUAL --"
        case .visualLine: return "-- VISUAL LINE --"
        case .visualBlock: return "-- VISUAL BLOCK --"
        case .select: return "-- SELECT --"
        case .selectLine: return "-- SELECT LINE --"
        case .selectBlock: return "-- SELECT BLOCK --"
        case .replace: return "-- REPLACE --"
        }
    }

    /// Whether typed characters insert text (Insert/Replace), as
    /// opposed to running motions/operators (everything else).
    public var allowsInsertTyping: Bool {
        self == .insert || self == .replace
    }

    /// Whether this is a Select-mode variant (typing replaces the
    /// selection; there are no letter motions).
    public var isSelectMode: Bool {
        switch self {
        case .select, .selectLine, .selectBlock: return true
        case .normal, .insert, .visual, .visualLine, .visualBlock, .replace: return false
        }
    }

    /// Whether a visual/select selection is active.
    public var isSelectionMode: Bool {
        switch self {
        case .visual, .visualLine, .visualBlock, .select, .selectLine, .selectBlock:
            return true
        case .normal, .insert, .replace:
            return false
        }
    }

    /// Cursor shape for this mode (issue #16): block in Normal,
    /// bar in Insert, underline in Replace/Select, hollow block in
    /// Visual (the selection itself shows the range; the hollow
    /// caret marks the head without hiding the character under it).
    public var caretShape: VimCaretShape {
        switch self {
        case .normal: return .block
        case .insert: return .bar
        case .replace, .select, .selectLine, .selectBlock: return .underline
        case .visual, .visualLine, .visualBlock: return .hollowBlock
        }
    }
}

/// Caret rendering shape, mapped from `VimMode` and painted by
/// `EditorFrameBuilder` (the display-list wire format is unchanged:
/// block/hollow/underline are rect primitives, bar is the caret
/// primitive).
public enum VimCaretShape: Equatable {
    case block
    case bar
    case underline
    case hollowBlock
}

/// One key fed to the core Vim engine. Mirrors `kestrel_vim::Key`
/// in kestrel-core (`Char`, `Esc`, `Enter`, `Ctrl`, `Backspace`,
/// `Tab`, `Alt`, arrows, Home/End); `notation` is how `VimBridge`
/// encodes it for `kestrel_vim_feed_at`.
public enum VimKey: Equatable {
    case char(Character)
    case esc
    case enter
    case ctrl(Character)
    case backspace
    case tab
    case alt(Character)
    case left
    case right
    case up
    case down
    case home
    case end

    /// The key string in Vim notation for `kestrel_vim_feed_at`
    /// (`"dw"`, `"<Esc>"`, `"<C-V>"`, `"<A-f>"`, `"<Left>"`, …).
    /// A literal `<` char needs no escaping: the core parser treats
    /// an unclosed `<` as the char itself.
    public var notation: String {
        switch self {
        case .char(let c): return String(c)
        case .esc: return "<Esc>"
        case .enter: return "<CR>"
        case .ctrl(let c): return "<C-\(c.uppercased())>"
        case .backspace: return "<BS>"
        case .tab: return "<Tab>"
        case .alt(let c): return "<A-\(c)>"
        case .left: return "<Left>"
        case .right: return "<Right>"
        case .up: return "<Up>"
        case .down: return "<Down>"
        case .home: return "<Home>"
        case .end: return "<End>"
        }
    }
}

/// One Which-Key hint from the core model: the next key to press,
/// its full key sequence as written (`<leader>ff`), the
/// `g:WhichKeyDesc_*` description, and whether it opens a prefix
/// group (groups sort first, per `WhichKey_SortOrder`).
public struct VimWhichKeyHint: Equatable {
    public var keysDisplay: String
    public var nextKey: String
    public var description: String
    public var isGroup: Bool

    public init(keysDisplay: String, nextKey: String, description: String, isGroup: Bool) {
        self.keysDisplay = keysDisplay
        self.nextKey = nextKey
        self.description = description
        self.isGroup = isGroup
    }
}

/// One register's contents as listed by the snapshot (for the
/// `:registers` output panel and unnamed-register clipboard sync).
public struct VimRegisterInfo: Equatable {
    public var name: String
    public var text: String
    public var kind: String
    public var truncated: Bool

    public init(name: String, text: String, kind: String, truncated: Bool) {
        self.name = name
        self.text = text
        self.kind = kind
        self.truncated = truncated
    }
}

/// One named mark from the core status (`marks` field, kestrel
/// #101): the mark name (`a`–`z`, `A`–`Z`, `0`–`9`, `<`, `>`, or
/// the context marks `'`/`` ` ``) and its 0-based (line, col) char
/// position. Display converts to 1-based (`VimListingLines`).
public struct VimMarkInfo: Equatable {
    public var name: String
    public var line: Int
    public var col: Int

    public init(name: String, line: Int, col: Int) {
        self.name = name
        self.line = line
        self.col = col
    }
}

/// Pure `:marks` / `:jumps` panel line formatting (issue #101),
/// modeled on the registers panel: one line per entry, 1-based
/// line/column, with the entry's buffer line as an excerpt
/// (truncated like the registers excerpt). Jump offsets are core
/// char (scalar) offsets into `text`, oldest first; the current
/// entry (`jumpIndex`, the engine's `<C-o>` position) carries the
/// `>` marker Vim shows.
public enum VimListingLines {
    public static func jumpLines(
        offsets: [Int], jumpIndex: Int?, in text: String
    ) -> [String] {
        offsets.enumerated().map { index, offset in
            let (line, col, excerpt) = locate(scalarOffset: offset, in: text)
            let marker = index == jumpIndex ? ">" : " "
            return "\(marker) \(index + 1)  \(line + 1)  \(col + 1)  \(excerpt)"
        }
    }

    public static func markLines(marks: [VimMarkInfo], in text: String) -> [String] {
        marks.map { mark in
            let excerpt = lineText(atLine: mark.line, in: text)
            return "\(mark.name)  \(mark.line + 1)  \(mark.col + 1)  \(excerpt)"
        }
    }

    /// 0-based (line, col, excerpt) for a core scalar offset,
    /// clamped into the buffer at the ends.
    static func locate(scalarOffset: Int, in text: String) -> (line: Int, col: Int, excerpt: String) {
        let scalars = Array(text.unicodeScalars)
        let clamped = max(0, min(scalarOffset, scalars.count))
        var line = 0
        var lineStart = 0
        for index in 0..<clamped where scalars[index].value == 10 {
            line += 1
            lineStart = index + 1
        }
        return (line, clamped - lineStart, lineText(atLine: line, in: text))
    }

    /// The full text of 0-based `line` (no newline), truncated to
    /// 60 characters with an ellipsis like the registers excerpt;
    /// empty when the line is past the buffer end.
    static func lineText(atLine line: Int, in text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard line >= 0, line < lines.count else { return "" }
        let excerpt = String(lines[line])
        return excerpt.count > 60 ? String(excerpt.prefix(60)) + "…" : excerpt
    }
}

/// A side effect the core produced while handling keys. File and
/// window effects are executed by the shell (`EditorWindowView`);
/// messages and listing commands are shown in the output panel.
public enum VimEffect: Equatable {
    case write(path: String?)
    case quit
    case writeQuit(onlyIfModified: Bool, force: Bool, path: String?)
    case edit(path: String?, force: Bool)
    /// `gf`/`gF` (core #617): open the file named under the
    /// cursor. `path` is resolved lexically by the engine
    /// (against the current file's directory, else the
    /// workspace root); `raw` is the name as written, for the
    /// shell's workspace-root fallback.
    case openFile(path: String, raw: String)
    /// `:bd[elete]` (core #613): close a buffer. `buffer` is
    /// the 1-based buffer-number address (`:2bd`), `range` a
    /// leading address range (`:1,3bd`), `name` the buffer-name
    /// argument (`:bd foo.txt`); all nil means the current
    /// buffer. `force` is `!`. Decoded from the
    /// `buffer.close` command effect, which keeps its plain
    /// (payload-less) shape for a bare `:bd`.
    case bufferClose(buffer: Int?, range: VimBufferRange?, name: String?, force: Bool)
    case message(String)
    case command(String)
    /// Completed yank to flash (`set highlightedyank`, core #471):
    /// Unicode-scalar ranges the shell highlights briefly, then
    /// clears. Additive in the effects JSON
    /// (`{"kind":"yank_highlight","ranges":[[start,end],…]}`), so
    /// older cores simply never emit it.
    case yankHighlight(ranges: [Range<Int>])
    /// Fold command from the core Vim engine (issue #741, slice 5:
    /// `{"kind":"fold","action":"close","line":3,"count":2}`).
    /// `line` is a 0-based logical buffer line and `count` nil when
    /// absent. The Metal editor routes this to the editor-owned fold
    /// authority (`kestrel_editor_fold_action`), never dropping it.
    case fold(action: String, line: Int, count: Int?)
}

/// One `:bd` leading address range (`:1,3bd`, `:%bd`, core
/// #613): the absolute 1-based endpoints when the range ends
/// are literal buffer numbers, nil for a non-absolute base
/// (`.`, `$`, mark, or search pattern — the shell resolves
/// those against its buffer list only for absolute ends).
public struct VimBufferRange: Equatable {
    public var startLine: Int?
    public var endLine: Int?

    public init(startLine: Int?, endLine: Int?) {
        self.startLine = startLine
        self.endLine = endLine
    }
}

/// The in-progress `/` or `?` cmdline, with its direction.
public struct VimSearchInput: Equatable {
    public var isForward: Bool
    public var text: String

    public init(isForward: Bool, text: String) {
        self.isForward = isForward
        self.text = text
    }

    /// The prompt character shown in the ex line (`/` or `?`).
    public var prompt: String { isForward ? "/" : "?" }
}

/// The core cmdline currently open for input, if any. The core owns
/// the buffer; the shell only displays it (keys keep flowing to the
/// editor view, which feeds them to the engine).
/// Which easymotion gesture produced a label session (core #550):
/// the stable codes crossing the C boundary for
/// `kestrel_vim_easymotion_begin` — 0 for a two-character target
/// (`(easymotion-s)`), 1 for a one-character target
/// (`(easymotion-f)`).
public enum VimEasymotionKind: Int, Equatable {
    case twoChar = 0
    case oneChar = 1
}

/// One pending easymotion jump target (core #550): when the user
/// types `label`, the engine lands (or operates to)
/// `scalarOffset`, a Unicode-scalar char offset into the buffer
/// text. Labels are 1 char normally, 2 chars once the candidate
/// pool overflows the single-char key pool.
public struct VimEasymotionLabel: Equatable {
    public var label: String
    public var scalarOffset: Int

    public init(label: String, scalarOffset: Int) {
        self.label = label
        self.scalarOffset = scalarOffset
    }
}

public enum VimCmdline: Equatable {
    case ex(String)
    case search(VimSearchInput)

    public var prompt: String {
        switch self {
        case .ex: return ":"
        case .search(let input): return input.prompt
        }
    }

    public var buffer: String {
        switch self {
        case .ex(let text): return text
        case .search(let input): return input.text
        }
    }

    /// Display text for the ex line (`:wq`, `/pat`, `?pat`).
    public var displayText: String { prompt + buffer }
}

/// Display/behaviour options in force in the engine, decoded from
/// the additive `options` object in the core status JSON
/// (core #368/#349; shared by the standalone and editor-path
/// status exports). The shell renderer/status bar reads these
/// instead of duplicating ideavimrc values. Absent on pre-#368
/// cores, where `VimOptions()` (Vim defaults) stands in.
public struct VimOptions: Equatable {
    public var number: Bool
    public var relativeNumber: Bool
    public var wrap: Bool
    public var scrolloff: Int
    public var sidescrolloff: Int
    public var timeout: Bool
    public var timeoutlen: Int
    public var whichKey: Bool

    public init(
        number: Bool = false,
        relativeNumber: Bool = false,
        wrap: Bool = true,
        scrolloff: Int = 0,
        sidescrolloff: Int = 0,
        timeout: Bool = true,
        timeoutlen: Int = 1000,
        whichKey: Bool = false
    ) {
        self.number = number
        self.relativeNumber = relativeNumber
        self.wrap = wrap
        self.scrolloff = scrolloff
        self.sidescrolloff = sidescrolloff
        self.timeout = timeout
        self.timeoutlen = timeoutlen
        self.whichKey = whichKey
    }
}

/// One full engine snapshot, assembled by `VimBridge` from the
/// core's text/status/hints/register calls plus drained effects
/// (core #231). Offsets (`cursor`, `visualSelections`,
/// `incsearchRange`) are core char (Unicode scalar) offsets —
/// convert with `VimOffsetConverter` before applying to the Swift
/// view, whose caret counts `Character`s (graphemes).
public struct VimSnapshot: Equatable {
    public var mode: VimMode
    public var text: String
    public var cursor: Int
    public var modified: Bool
    public var showMode: Bool
    public var showCmd: Bool
    public var showcmdText: String
    public var pendingKeys: String
    public var pendingOperator: String?
    /// Pending mark-jump key (`'` or `` ` ``) from the status
    /// JSON's additive `pending_mark` field (kestrel#131 core
    /// slice); nil when no mark key awaits its name (including on
    /// cores that predate the field).
    public var pendingMark: String?
    public var typedCount: Int?
    public var exInput: String?
    public var searchInput: VimSearchInput?
    public var incsearchRange: Range<Int>?
    public var visualSelections: [Range<Int>]
    public var sneakEnabled: Bool
    public var whichKeyDelayMs: Int
    public var whichKeyHints: [VimWhichKeyHint]
    public var registers: [VimRegisterInfo]
    public var effects: [VimEffect]
    /// Options in force (`options` object of the status JSON);
    /// defaults when the linked core predates it.
    public var options: VimOptions
    /// Pending easymotion jump labels (`easymotion_labels` field
    /// of the status JSON, core #550): empty unless a label
    /// session is pending, in which case the view draws each
    /// label at its buffer offset and the next keypress fed to
    /// the engine resolves it. Empty on pre-#550 cores.
    public var easymotionLabels: [VimEasymotionLabel]
    /// Jump list char (scalar) offsets, oldest first (`jumps`
    /// field of the status JSON, core #520; issue #101): the
    /// origins `<C-o>`/`<C-i>` navigate between. Empty when no
    /// jump has been recorded (or on pre-#520 cores).
    public var jumps: [Int]
    /// Index into `jumps` of the current entry after `<C-o>`
    /// navigation (`jump_index` field, kestrel #101 core PR);
    /// nil at the present. Always nil on cores predating it.
    public var jumpIndex: Int?
    /// Named marks (`marks` field, kestrel #101 core PR):
    /// nil when the linked core predates the field (the `:marks`
    /// panel then keeps its honest not-tracked message), else
    /// the marks sorted by name (possibly empty).
    public var marks: [VimMarkInfo]?

    public init(
        mode: VimMode, text: String, cursor: Int, modified: Bool,
        showMode: Bool, showCmd: Bool, showcmdText: String,
        pendingKeys: String, pendingOperator: String?,
        pendingMark: String? = nil,
        typedCount: Int?,
        exInput: String?, searchInput: VimSearchInput?,
        incsearchRange: Range<Int>?, visualSelections: [Range<Int>],
        sneakEnabled: Bool, whichKeyDelayMs: Int,
        whichKeyHints: [VimWhichKeyHint], registers: [VimRegisterInfo],
        effects: [VimEffect], options: VimOptions = VimOptions(),
        easymotionLabels: [VimEasymotionLabel] = [],
        jumps: [Int] = [], jumpIndex: Int? = nil, marks: [VimMarkInfo]? = nil
    ) {
        self.mode = mode
        self.text = text
        self.cursor = cursor
        self.modified = modified
        self.showMode = showMode
        self.showCmd = showCmd
        self.showcmdText = showcmdText
        self.pendingKeys = pendingKeys
        self.pendingOperator = pendingOperator
        self.pendingMark = pendingMark
        self.typedCount = typedCount
        self.exInput = exInput
        self.searchInput = searchInput
        self.incsearchRange = incsearchRange
        self.visualSelections = visualSelections
        self.sneakEnabled = sneakEnabled
        self.whichKeyDelayMs = whichKeyDelayMs
        self.whichKeyHints = whichKeyHints
        self.registers = registers
        self.effects = effects
        self.options = options
        self.easymotionLabels = easymotionLabels
        self.jumps = jumps
        self.jumpIndex = jumpIndex
        self.marks = marks
    }

    /// The cmdline currently open, if any (ex wins: the engine never
    /// has both pending at once).
    public var cmdline: VimCmdline? {
        if let exInput { return .ex(exInput) }
        if let searchInput { return .search(searchInput) }
        return nil
    }
}

/// One vimrc loader diagnostic (`{line, message}` from the core
/// config loader), shown with its 1-based line number.
public struct VimDiagnostic: Equatable {
    public var line: Int
    public var message: String

    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }

    public var displayText: String { "Line \(line): \(message)" }
}

/// Converts between the core's Unicode-scalar offsets and the
/// view's `Character` (grapheme-cluster) offsets. Identical for
/// ASCII (the AoC common case); grapheme-aware so an emoji before
/// the cursor does not shift it. Pure functions of the text, which
/// the snapshot already carries.
public enum VimOffsetConverter {
    /// `Character` offset for a core scalar offset in `text`
    /// (clamped/snapped to a grapheme boundary, rounding down).
    public static func characterOffset(forScalarOffset scalarOffset: Int, in text: String) -> Int {
        var scalars = 0
        var characters = 0
        for character in text {
            let width = character.unicodeScalars.count
            if scalars + width > scalarOffset { break }
            scalars += width
            characters += 1
        }
        return characters
    }

    /// Core scalar offset for a `Character` offset in `text`.
    public static func scalarOffset(forCharacterOffset characterOffset: Int, in text: String) -> Int {
        var scalars = 0
        var characters = 0
        for character in text {
            if characters >= characterOffset { break }
            scalars += character.unicodeScalars.count
            characters += 1
        }
        return scalars
    }

    public static func characterRange(forScalarRange range: Range<Int>, in text: String) -> Range<Int> {
        let lower = characterOffset(forScalarOffset: range.lowerBound, in: text)
        let upper = characterOffset(forScalarOffset: range.upperBound, in: text)
        return lower..<upper
    }
}
