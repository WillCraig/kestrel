import Foundation
import KestrelEditor
import KestrelVim

/// Conversion and snapshot assembly between `EditorVimSession`
/// (`KestrelVim`) and the shell's `VimSnapshot`/`VimKey`/`VimEffect`
/// chrome model. The session's `Editor` is the single owner of the
/// document text, selections and undo tree; this file never stores a
/// second text copy.
enum VimSessionSupport {
    /// Monotonic millisecond clock for the engine's fake clock
    /// (mapping timeouts, Which-Key delay).
    static func nowMilliseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    /// The engine key sequence for one shell key. A `Character` may be
    /// a grapheme cluster (emoji/combining mark) that the engine models
    /// as separate scalar keys, matching the notation parser.
    static func engineKeys(for key: VimKey) -> [KestrelVim.Key] {
        parseKeys(key.notation)
    }

    /// Composes the `showcmd` status text from the status parts.
    static func showcmdText(
        typedCount: Int?, pendingOperator: String?, pendingMapping: String
    ) -> String {
        var text = ""
        if let typedCount { text += String(typedCount) }
        if let pendingOperator { text += pendingOperator }
        text += pendingMapping
        return text
    }

    /// Assembles one `VimSnapshot` from the session's live `VimState`
    /// and the session's `Editor`. Offsets are Unicode scalar offsets
    /// (the engine's char offsets).
    static func snapshot(
        session: EditorVimSession,
        effects: [VimEffect] = []
    ) -> VimSnapshot {
        let state = session.vimState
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
            text: session.editor.buffer.text,
            cursor: session.cursor,
            modified: state.modified,
            showMode: state.showMode(),
            showCmd: state.showCmd(),
            showcmdText: showcmdText(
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
            registers: registerInfo(session: session, named: "\"").map { [$0] } ?? [],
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

    /// One register's contents as listed by `:registers`.
    static func registerInfo(
        session: EditorVimSession, named name: String
    ) -> VimRegisterInfo? {
        let scalars = Array(name.unicodeScalars)
        guard scalars.count == 1, let register = RegisterName.fromChar(scalars[0]),
              let content = session.vimState.registers.get(register)
        else { return nil }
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

    /// Maps one engine effect to the shell's effect enum. Payload-less
    /// or unsupported effects drop (`nil`).
    static func mapEffect(_ effect: KestrelVim.VimEffect) -> VimEffect? {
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

    static func mapEffects(_ effects: [KestrelVim.VimEffect]) -> [VimEffect] {
        effects.compactMap(mapEffect)
    }

    private static func absoluteLine(_ expr: LineExpr) -> Int? {
        if case .absolute(let n) = expr.base { return n + expr.offset }
        return nil
    }

    /// Installs clipboard callbacks for `clipboard=unnamedplus` on the
    /// session's live state.
    static func installClipboard(
        session: EditorVimSession,
        get: @escaping () -> String?,
        set: @escaping (String) -> Void
    ) {
        session.vimState.registers.clipboard = SessionClipboard(get: get, set: set)
    }

    /// Restores the engine's in-memory clipboard.
    static func clearClipboardCallbacks(session: EditorVimSession) {
        session.vimState.registers.clipboard = InMemoryClipboard()
    }
}

/// Clipboard bridge for `clipboard=unnamedplus`: reads plain text as
/// charwise content and writes text back, skipping interior-NUL
/// content rather than truncating it (pinned NUL-safety contract).
private final class SessionClipboard: VimClipboard {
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
