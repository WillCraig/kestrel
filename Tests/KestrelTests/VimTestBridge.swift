import Foundation
import KestrelEditor
import KestrelVim
import XCTest

@testable import Kestrel

/// Test-only harness replacing the retired shell `VimBridge`: drives the
/// real `EditorVimSession` over a private `KestrelEditor.Editor` and
/// assembles the shell `VimSnapshot` through `VimSessionSupport`. It
/// keeps the existing `VimUITests`/`FoldsTests` assertions pinned to the
/// single-authority session, including NUL refusal (issue #104).
final class VimBridge {
    private let editor: KestrelEditor.Editor?
    private let session: EditorVimSession?
    private var pendingEffects: [Kestrel.VimEffect] = []

    public var isAlive: Bool { session != nil }

    public init(text: String, filename: String? = nil) {
        guard !text.contains("\0") else {
            editor = nil
            session = nil
            return
        }
        let editor = KestrelEditor.Editor.fromText(text)
        self.editor = editor
        let session = EditorVimSession(editor: editor, filename: filename)
        _ = session.loadShippedIdeavimrc()
        session.setEasymotionOverlay(true)
        self.session = session
    }

    public static func nowMilliseconds() -> UInt64 {
        VimSessionSupport.nowMilliseconds()
    }

    public static func showcmdText(
        typedCount: Int?, pendingOperator: String?, pendingMapping: String
    ) -> String {
        VimSessionSupport.showcmdText(
            typedCount: typedCount, pendingOperator: pendingOperator,
            pendingMapping: pendingMapping)
    }

    @discardableResult
    public func feed(_ key: Kestrel.VimKey, atMilliseconds atMs: UInt64) -> Bool {
        guard let session else { return false }
        var effects: [Kestrel.VimEffect] = []
        for engineKey in VimSessionSupport.engineKeys(for: key) {
            let result = session.feedAt(engineKey, atMs)
            effects.append(contentsOf: VimSessionSupport.mapEffects(result.effects))
        }
        pendingEffects.append(contentsOf: effects)
        return true
    }

    @discardableResult
    public func poll(atMilliseconds atMs: UInt64) -> Bool {
        guard let session else { return false }
        let result = session.poll(atMs: atMs)
        pendingEffects.append(contentsOf: VimSessionSupport.mapEffects(result.effects))
        return true
    }

    public func snapshot() -> Kestrel.VimSnapshot? {
        guard let session else { return nil }
        let effects = pendingEffects
        pendingEffects = []
        return VimSessionSupport.snapshot(session: session, effects: effects)
    }

    public func feedAndSnapshot(
        _ key: Kestrel.VimKey, atMilliseconds atMs: UInt64
    ) -> Kestrel.VimSnapshot? {
        guard feed(key, atMilliseconds: atMs) else { return nil }
        return snapshot()
    }

    public func register(named name: String) -> Kestrel.VimRegisterInfo? {
        guard let session else { return nil }
        return VimSessionSupport.registerInfo(session: session, named: name)
    }

    @discardableResult
    public func setText(_ text: String, cursorScalarOffset: Int) -> Bool {
        guard !text.contains("\0") else { return false }
        guard let editor, let session else { return false }
        let clamped = editor.buffer.clampCharOffset(cursorScalarOffset)
        let selection = SelectionSet([.cursor(clamped)])
        _ = try? editor.applyReplaceRange(
            0..<editor.buffer.lenChars, text, selectionsAfter: selection,
            groupableTyping: false)
        _ = session.syncFromEditor()
        return true
    }

    @discardableResult
    public func setCursor(scalarOffset: Int) -> Bool {
        guard let session else { return false }
        _ = session.setCursor(scalarOffset)
        return true
    }

    @discardableResult
    public func setFilename(_ name: String) -> Bool {
        guard let session else { return false }
        session.setFilename(name)
        return true
    }

    @discardableResult
    public func setWorkspaceRoot(_ root: String?) -> Bool {
        guard let session else { return false }
        session.setWorkspaceRoot(root)
        return true
    }

    public func markSaved() {
        session?.markSaved()
    }

    public func markModified() {
        session?.markModified()
    }

    @discardableResult
    public func setPageLines(_ lines: Int) -> Bool {
        guard let session else { return false }
        return session.setPageLines(lines)
    }

    @discardableResult
    public func setWrapWidthColumns(_ columns: Int) -> Bool {
        guard let session else { return false }
        return session.setWrapWidthColumns(columns)
    }

    @discardableResult
    public func setShiftwidth(_ columns: Int) -> Bool {
        guard let session, columns > 0 else { return false }
        session.setShiftwidth(columns)
        return true
    }

    @discardableResult
    public func setCommentstring(_ value: String) -> Bool {
        guard let session else { return false }
        session.setCommentstring(value)
        return true
    }

    public func setIndentProvider(_ provider: VimIndentProvider?) {
        session?.setIndentProvider(provider)
    }

    @discardableResult
    public func setEasymotionOverlay(_ enabled: Bool) -> Bool {
        guard let session else { return false }
        session.setEasymotionOverlay(enabled)
        return true
    }

    public func easymotionLabels() -> [Kestrel.VimEasymotionLabel]? {
        guard let session else { return nil }
        return session.vimState.easymotionLabels().map {
            Kestrel.VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    public func beginEasymotion(
        kind: Kestrel.VimEasymotionKind, target: String
    ) -> [Kestrel.VimEasymotionLabel]? {
        guard let session else { return nil }
        let easymotionKind: EasymotionKind = kind == .twoChar ? .twoChar : .oneChar
        guard easymotionValidTarget(easymotionKind, target) else { return nil }
        _ = session.vimState.beginEasymotion(easymotionKind, target)
        return session.vimState.easymotionLabels().map {
            Kestrel.VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    @discardableResult
    public func installClipboard(
        get: @escaping () -> String?,
        set: @escaping (String) -> Void
    ) -> Bool {
        guard let session else { return false }
        VimSessionSupport.installClipboard(session: session, get: get, set: set)
        return true
    }

    public func clearClipboardCallbacks() {
        guard let session else { return }
        VimSessionSupport.clearClipboardCallbacks(session: session)
    }

    public func loadIdeavimrc(_ text: String) -> [Kestrel.VimDiagnostic] {
        guard let session else { return [] }
        let diagnostics = session.loadIdeavimrc(text).map {
            Kestrel.VimDiagnostic(line: $0.line, message: $0.message)
        }
        session.setEasymotionOverlay(true)
        return diagnostics
    }

    public func loadShippedIdeavimrc() -> [Kestrel.VimDiagnostic] {
        guard let session else { return [] }
        let diagnostics = session.loadShippedIdeavimrc().map {
            Kestrel.VimDiagnostic(line: $0.line, message: $0.message)
        }
        session.setEasymotionOverlay(true)
        return diagnostics
    }

    // MARK: - Wire-fixture decoders (kept for existing tests)

    static func decodeEasymotionLabels(_ json: String) -> [Kestrel.VimEasymotionLabel] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([EasymotionLabelDTO].self, from: data)
        else { return [] }
        return dtos.map {
            Kestrel.VimEasymotionLabel(label: $0.label, scalarOffset: $0.offset)
        }
    }

    static func decodeEffects(_ json: String) -> [Kestrel.VimEffect] {
        guard let data = json.data(using: .utf8),
              let dtos = try? JSONDecoder().decode([EffectDTO].self, from: data)
        else { return [] }
        return dtos.compactMap(\.effect)
    }
}

private struct EasymotionLabelDTO: Decodable {
    var label: String
    var offset: Int
}

private struct EffectDTO: Decodable {
    var kind: String
    var path: String?
    var onlyIfModified: Bool?
    var force: Bool?
    var text: String?
    var id: String?
    var ranges: [[Int]]?
    var raw: String?
    var buffer: Int?
    var name: String?
    var range: BufferRangeDTO?
    var action: String?
    var line: Int?
    var count: Int?

    enum CodingKeys: String, CodingKey {
        case kind, path, force, text, id, ranges, raw, buffer, name, range
        case action, line, count
        case onlyIfModified = "only_if_modified"
    }

    var effect: Kestrel.VimEffect? {
        switch kind {
        case "write": return .write(path: path)
        case "quit": return .quit
        case "write_quit":
            return .writeQuit(
                onlyIfModified: onlyIfModified ?? false,
                force: force ?? false, path: path)
        case "edit": return .edit(path: path, force: force ?? false)
        case "open_file":
            guard let path, !path.isEmpty else { return nil }
            return .openFile(path: path, raw: raw ?? path)
        case "message": return .message(text ?? "")
        case "command":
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

private struct BufferRangeDTO: Decodable {
    var start: LineExprDTO?
    var end: LineExprDTO?

    var vimRange: Kestrel.VimBufferRange {
        Kestrel.VimBufferRange(
            startLine: start?.absolute, endLine: end?.absolute)
    }
}

private struct LineExprDTO: Decodable {
    var absolute: Int?
    var offset: Int?
}
