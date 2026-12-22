import Foundation
import KestrelBuffer
import KestrelEditor
import KestrelSyntax

/// Per-document fold controller backed by the native Swift editor engine
/// (issue #741 shell slice S; migrated off the C-ABI shadow handle).
///
/// A dedicated `KestrelEditor.Editor` owns the buffer, fold state, fold
/// actions (`close`/`open`/`toggle`/`close_all`/`open_all`/`update`/
/// `open_at_cursor`/…) and display-row mapping. Syntax fold ranges come
/// from the vendored `KestrelSyntax` tree-sitter grammar for the document
/// language; edits are applied through the editor so the fold edit/remap
/// contract opens covering closed folds and keeps unaffected closed folds
/// anchored across typing and undo.
///
/// Main-thread use only, like the Metal editor view.
final class EditorFoldController {
    /// The shell renders unwrapped horizontal-scroll lines, so asking the
    /// editor for display-row queries at a huge width keeps soft-wrap off
    /// and display rows correspond to folded logical lines.
    static let widthPoints: Float = 100_000

    /// Mirrors the syntax highlighter's large-file degradation. Above
    /// this size folds are unavailable and the map stays the identity.
    static let maximumBytes = SyntaxHighlighter.maximumHighlightBytes

    private static let registry = LanguageRegistry.builtin()

    /// Cached editor display-row mapping.
    private(set) var map = FoldDisplayMap(logicalLineCount: 1)

    private var editor: KestrelEditor.Editor?
    private var parser: Parser?
    private var folder: Folder?
    private var installedText: String?
    private var installedFilename: String?

    /// Last display-row count observed from the editor; the full row walk
    /// is rebuilt only when this count or the logical line count changes
    /// (or a fold action install forces it).
    private var cachedDisplayRowCount: Int?
    /// Number of full display-row mappings rebuilt from the editor
    /// (diagnostic for the folded large-document perf regression test).
    private(set) var fullMapRebuildCount = 0

    /// Whether a live fold authority is attached.
    var isActive: Bool { editor != nil }
    /// Editor buffer text (tests / diagnostics).
    var currentText: String? { installedText }
    /// Whether the current display map hides at least one line.
    var hasClosedFolds: Bool { map.hasFolds }

    // MARK: - Text / language synchronization

    /// Synchronizes the fold authority with `text` and `filename` and
    /// refreshes the cached display map. Returns true when the shell-visible
    /// mapping changed (caller should invalidate layout caches and redraw
    /// fully).
    @discardableResult
    func synchronize(text: String, filename: String?) -> Bool {
        guard text.utf8.count <= Self.maximumBytes else {
            teardown()
            return updateMap(FoldDisplayMap(
                logicalLineCount: FoldDisplayMap.logicalLineCount(in: text)))
        }

        if editor == nil || installedFilename != filename {
            rebuild(text: text, filename: filename)
            return rebuildMapIfNeeded(force: true)
        }

        var textChanged = false
        var mappingChanged = false
        if installedText != text, let editor, let oldText = installedText {
            let diff = VimTextDiff.edit(old: oldText, new: text)
            if let diff {
                let oldMap = UTF16OffsetMap(oldText)
                let startChar = editor.buffer.utf16ToChar(
                    oldMap.utf16Offset(forCharIndex: diff.range.lowerBound))
                let endChar = editor.buffer.utf16ToChar(
                    oldMap.utf16Offset(forCharIndex: diff.range.upperBound))
                let clampedStart = max(0, min(startChar, editor.buffer.lenChars))
                let clampedEnd = max(clampedStart, min(endChar, editor.buffer.lenChars))
                let cursor = SelectionSet([Selection(anchor: clampedStart, head: clampedStart)])
                do {
                    _ = try editor.applyReplaceRange(
                        clampedStart..<clampedEnd, diff.insertion,
                        selectionsAfter: cursor, groupableTyping: false)
                } catch {
                    rebuild(text: text, filename: filename)
                    return rebuildMapIfNeeded(force: true)
                }
                installedText = text
                textChanged = true
                refreshFoldRanges(editor: editor, text: text)
            }
        }
        if textChanged, rebuildMapIfNeeded() {
            mappingChanged = true
        }
        return mappingChanged
    }

    /// Polls a pending incremental syntax parse while the display link is
    /// rendering frames after an edit. Parsing is synchronous now, so this
    /// is a cheap no-op kept for the display-link loop.
    @discardableResult
    func tick(text: String, filename: String?) -> Bool {
        guard installedText == text, installedFilename == filename else { return false }
        return false
    }

    /// Re-reads the mapping from the editor (after a fold action or frame
    /// refresh). Returns true when the shell-visible map changed.
    @discardableResult
    func refreshMap() -> Bool {
        rebuildMapIfNeeded(force: true)
    }

    // MARK: - Fold commands

    /// Applies one core `FoldAction` spelling at 0-based logical line
    /// `line`. Returns true when the display mapping changed and a redraw
    /// is needed.
    @discardableResult
    func applyFoldAction(_ action: String, line: Int, count: Int? = nil) -> Bool {
        guard let editor, let foldAction = KestrelEditor.FoldAction(rawValue: action) else {
            return false
        }
        let beforeVersion = editor.foldState.version
        editor.applyFoldAction(foldAction, line: line, count: count)
        guard editor.foldState.version != beforeVersion else { return false }
        // Fold actions are rare; always re-walk display rows because a fold
        // action can swap hidden ranges while keeping the visible row count
        // identical (e.g. zx after a manual open).
        return rebuildMapIfNeeded(force: true)
    }

    /// Opens every closed fold covering `line` (`zv` / `open_at_cursor`).
    @discardableResult
    func revealLine(_ line: Int) -> Bool {
        applyFoldAction("open_at_cursor", line: line)
    }

    /// Programmatic manual ranges (tests / future gutter affordances).
    @discardableResult
    func setFoldRanges(startRows: [Int], endRows: [Int]) -> Bool {
        guard let editor, startRows.count == endRows.count else { return false }
        if startRows.isEmpty {
            editor.setFoldRanges([])
            return rebuildMapIfNeeded(force: true)
        }
        var ranges: [FoldRange] = []
        let lineCount = editor.buffer.lineCount
        for (startRow, endRow) in zip(startRows, endRows) {
            guard startRow >= 0, endRow >= startRow, endRow < lineCount else { return false }
            let startByte = editor.buffer.lineStartByte(startRow)
            let endByte = endRow + 1 < lineCount
                ? editor.buffer.lineStartByte(endRow + 1)
                : editor.buffer.lenBytes
            ranges.append(FoldRange(
                startByte: startByte, endByte: endByte, startRow: startRow, endRow: endRow))
        }
        editor.setFoldRanges(ranges)
        return rebuildMapIfNeeded(force: true)
    }

    /// Replaces the buffer text via synchronization (snapshot tests and
    /// edit-sync paths).
    @discardableResult
    func replaceText(_ text: String, filename: String?) -> Bool {
        synchronize(text: text, filename: filename)
    }

    // MARK: - Mapping convenience

    var displayRowCount: Int { map.displayRowCount }

    func displayRow(forLogicalLine line: Int) -> Int? {
        map.displayRow(forLogicalLine: line)
    }

    func logicalLine(forDisplayRow row: Int) -> Int? {
        map.logicalLine(forDisplayRow: row)
    }

    // MARK: - Internals

    private func teardown() {
        editor = nil
        parser = nil
        folder = nil
        installedText = nil
        installedFilename = nil
        cachedDisplayRowCount = nil
    }

    private static func languageForDesignator(_ filename: String?) -> Language? {
        guard let raw = filename, !raw.isEmpty else { return nil }
        if let language = Language.fromPath(raw) { return language }
        let ext = (raw as NSString).pathExtension
        if !ext.isEmpty, let language = Language.fromExtension(ext) { return language }
        if raw.hasPrefix("."), let language = Language.fromExtension(String(raw.dropFirst())) {
            return language
        }
        if let language = Language.fromExtension(raw) { return language }
        let lowered = raw.lowercased()
        for language in Language.all where language.name.lowercased() == lowered {
            return language
        }
        return nil
    }

    private func rebuild(text: String, filename: String?) {
        teardown()
        let buffer = Buffer(text: text)
        let editor = KestrelEditor.Editor(buffer: buffer)
        editor.setWrapEnabled(false)
        if let language = Self.languageForDesignator(filename),
           let definition = Self.registry.get(language)
        {
            parser = try? definition.parser()
            folder = try? definition.folder()
            installSyntaxFolds(editor: editor, text: text)
        }
        self.editor = editor
        installedText = text
        installedFilename = filename
    }

    private func installSyntaxFolds(editor: KestrelEditor.Editor, text: String) {
        guard let parser, let folder else {
            editor.setFoldRanges([])
            return
        }
        let bytes = Array(text.utf8)
        guard let tree = try? parser.parse(bytes) else {
            editor.setFoldRanges([])
            return
        }
        editor.setFoldRanges(folder.foldRanges(tree, bytes))
    }

    private func refreshFoldRanges(editor: KestrelEditor.Editor, text: String) {
        if parser == nil || folder == nil {
            editor.setFoldRanges([])
            return
        }
        installSyntaxFolds(editor: editor, text: text)
    }

    private func updateMap(_ newMap: FoldDisplayMap) -> Bool {
        guard newMap != map else { return false }
        map = newMap
        return true
    }

    /// Refreshes the cached display-row map when the visible row count or
    /// logical line count changed (or `force`).
    @discardableResult
    private func rebuildMapIfNeeded(force: Bool = false) -> Bool {
        let logicalCount = FoldDisplayMap.logicalLineCount(in: installedText ?? "")
        guard let editor else {
            cachedDisplayRowCount = logicalCount
            return updateMap(FoldDisplayMap(logicalLineCount: logicalCount))
        }
        let width = Self.widthPoints
        let displayCount = editor.displayRowCount(widthPoints: width)
        if !force,
           map.logicalLineCount == logicalCount,
           cachedDisplayRowCount == displayCount {
            return false
        }
        cachedDisplayRowCount = displayCount
        fullMapRebuildCount += 1
        guard displayCount > 0, displayCount != logicalCount else {
            return updateMap(FoldDisplayMap(logicalLineCount: logicalCount))
        }
        var logicalLines: [Int] = []
        logicalLines.reserveCapacity(displayCount)
        for row in 0..<displayCount {
            guard let line = editor.logicalLineForDisplayRow(row, widthPoints: width),
                  line >= 0, line < logicalCount
            else {
                return updateMap(FoldDisplayMap(logicalLineCount: logicalCount))
            }
            if let last = logicalLines.last, line <= last {
                return updateMap(FoldDisplayMap(logicalLineCount: logicalCount))
            }
            logicalLines.append(line)
        }
        return updateMap(FoldDisplayMap(
            logicalLines: logicalLines, logicalLineCount: logicalCount))
    }
}
