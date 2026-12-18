import Foundation

/// Per-document bridge to the core-owned fold authority (issue #741
/// shell slice S).
///
/// The shell does not own fold state or hide lines itself. A dedicated
/// `KestrelEditorHandle` mirrors the document text, installs the
/// document's language (so core's slice-8 syntax fold refresh installs
/// fold ranges), receives `z…` fold effects from the Vim bridge via
/// `kestrel_editor_fold_action`, and answers display-row mapping
/// queries. `map` is only a cached mirror of those core answers for
/// the unwrapped Metal renderer; every change re-queries core.
///
/// A dedicated handle (rather than the syntax highlighter's shadow
/// editor) is deliberate: the highlighter relies on the positional
/// glyph ↔ logical-line zip of an unfolded `kestrel_frame` window, and
/// closing folds on that same handle would hide rows from that oracle.
/// Both handles are seeded from the same Swift-owned document text.
///
/// Main-thread use only, like `KestrelEditorHandle` and the view.
final class EditorFoldController {
    /// The shell renders unwrapped horizontal-scroll lines, so asking
    /// core for display-row queries at a huge width keeps soft-wrap off
    /// and display rows correspond to folded logical lines.
    static let widthPoints: Float = 100_000

    /// Mirrors the syntax highlighter's large-file degradation. Above
    /// this size folds are unavailable and the map stays the identity.
    static let maximumBytes = SyntaxHighlighter.maximumHighlightBytes

    /// Cached core display-row mapping.
    private(set) var map = FoldDisplayMap(logicalLineCount: 1)

    private var editor: KestrelEditorHandle?
    private var installedText: String?
    private var installedFilename: String?

    /// Background incremental parses (after an edit) commit when a frame
    /// is requested; poll for a short settle window while frames render.
    private var pollDeadline: UInt64 = 0
    private var lastTickUptime: UInt64 = 0
    private let tickIntervalNanoseconds: UInt64 = 50_000_000
    private let reparseSettleNanoseconds: UInt64 = 500_000_000

    /// Last display-row count observed from core; the full row walk is
    /// rebuilt only when this count or the logical line count changes
    /// (or a fold range install forces it), so typing on a visible line
    /// of a large folded document stays O(1) FFI calls, not O(rows).
    private var cachedDisplayRowCount: Int?
    /// Number of full display-row mappings rebuilt from core (diagnostic
    /// for the folded large-document perf regression test).
    private(set) var fullMapRebuildCount = 0

    /// Whether a live core fold authority is attached.
    var isActive: Bool { editor?.isOpen == true }
    /// Core buffer text (tests / diagnostics).
    var currentText: String? { editor?.text }
    /// Whether the current display map hides at least one line.
    var hasClosedFolds: Bool { map.hasFolds }

    deinit {
        editor?.close()
    }

    // MARK: - Text / language synchronization

    /// Synchronizes the core fold authority with `text` and `filename`
    /// (the document's language designator) and refreshes the cached
    /// display map. Returns true when the shell-visible mapping changed
    /// (caller should invalidate layout caches and redraw fully).
    @discardableResult
    func synchronize(text: String, filename: String?) -> Bool {
        guard text.utf8.count <= Self.maximumBytes else {
            teardown()
            return updateMap(FoldDisplayMap(
                logicalLineCount: FoldDisplayMap.logicalLineCount(in: text)))
        }

        if editor == nil || installedFilename != filename {
            rebuild(text: text, filename: filename)
            return rebuildMapFromCoreIfNeeded(force: true)
        }

        var textChanged = false
        var mappingChanged = false
        if installedText != text {
            // Core's edit-opens-fold rule (docs/vim-folds.md §3.4) opens
            // any closed fold touched by an edit hunk before applying it.
            // `syncText` installs the diff range as a selection first,
            // and core's selection snap would map a hidden endpoint to
            // the fold header, so open covering folds explicitly before
            // the incremental sync (the shell-visible equivalent of
            // core's pre-apply edit check).
            if let editor, editor.isOpen, map.hasFolds, let oldText = installedText,
               let diff = VimTextDiff.edit(old: oldText, new: text) {
                let startLine = Self.lineIndex(
                    forCharIndex: diff.range.lowerBound, in: oldText)
                let endIndex = max(diff.range.lowerBound, diff.range.upperBound - 1)
                let endLine = Self.lineIndex(forCharIndex: endIndex, in: oldText)
                let lastLine = min(max(startLine, endLine),
                                   FoldDisplayMap.logicalLineCount(in: oldText) - 1)
                var opened = false
                if startLine <= lastLine {
                    for line in startLine...lastLine where map.isHidden(line) {
                        if editor.foldAction("open_at_cursor", line: line, count: nil) {
                            opened = true
                        }
                    }
                }
                if opened {
                    _ = editor.frame(
                        firstRow: 0, rowCount: 1, widthPoints: Self.widthPoints)
                    if rebuildMapFromCoreIfNeeded(force: true) {
                        mappingChanged = true
                    }
                }
            }
            guard let editor, editor.isOpen,
                  editor.syncText(from: installedText ?? "", to: text)
            else {
                // A refused incremental sync falls back to a clean
                // reseed of the same document (fold state is in-memory;
                // the core handle's contract clears it on reseed).
                rebuild(text: text, filename: filename)
                return rebuildMapFromCoreIfNeeded(force: true)
            }
            installedText = text
            textChanged = true
            let now = DispatchTime.now().uptimeNanoseconds
            pollDeadline = now + reparseSettleNanoseconds
            // A frame call runs core's syntax refresh lifecycle: it may
            // install/update fold ranges from the committed tree.
            _ = editor.frame(
                firstRow: 0, rowCount: 1, widthPoints: Self.widthPoints)
        }
        if textChanged, rebuildMapFromCoreIfNeeded() {
            mappingChanged = true
        }
        return mappingChanged
    }

    /// Polls a pending incremental syntax parse while the display link
    /// is rendering frames after an edit. Cheap in steady state.
    @discardableResult
    func tick(text: String, filename: String?) -> Bool {
        guard let editor, editor.isOpen,
              installedText == text, installedFilename == filename
        else { return false }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < pollDeadline,
              now &- lastTickUptime >= tickIntervalNanoseconds
        else { return false }
        lastTickUptime = now
        _ = editor.frame(firstRow: 0, rowCount: 1, widthPoints: Self.widthPoints)
        return rebuildMapFromCoreIfNeeded()
    }

    /// Re-reads the mapping from core (used after a fold action or a
    /// frame refresh). Returns true when the shell-visible map changed.
    @discardableResult
    func refreshMap() -> Bool {
        rebuildMapFromCoreIfNeeded(force: true)
    }

    // MARK: - Fold commands

    /// Applies one core `FoldAction` spelling at 0-based logical line
    /// `line` (`kestrel_editor_fold_action`). Returns true when the
    /// display mapping changed and a redraw is needed.
    @discardableResult
    func applyFoldAction(_ action: String, line: Int, count: Int? = nil) -> Bool {
        guard let editor, editor.isOpen else { return false }
        guard editor.foldAction(action, line: line, count: count) else {
            return false
        }
        // Fold actions are rare; always re-walk core's authoritative
        // display rows because a fold action can swap hidden ranges
        // while keeping the visible row count identical (e.g. zx after
        // a manual open: rows [0,1,2,...] become [0,4,5,...] with the
        // same count). Typing/ticks keep the cheap count-compare path.
        return rebuildMapFromCoreIfNeeded(force: true)
    }

    /// Opens every closed fold covering `line` (core `zv` /
    /// `open_at_cursor`).
    @discardableResult
    func revealLine(_ line: Int) -> Bool {
        applyFoldAction("open_at_cursor", line: line)
    }

    /// Programmatic manual ranges (tests / future gutter affordances).
    @discardableResult
    func setFoldRanges(startRows: [Int], endRows: [Int]) -> Bool {
        guard let editor, editor.isOpen,
              editor.setFoldRanges(startRows: startRows, endRows: endRows)
        else { return false }
        _ = editor.frame(firstRow: 0, rowCount: 1, widthPoints: Self.widthPoints)
        return rebuildMapFromCoreIfNeeded(force: true)
    }

    /// Replaces the shadow buffer text without altering fold state for
    /// incremental edits (snapshot tests and edit-sync paths).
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
        editor?.close()
        editor = nil
        installedText = nil
        installedFilename = nil
        pollDeadline = 0
        cachedDisplayRowCount = nil
    }

    private func rebuild(text: String, filename: String?) {
        teardown()
        let handle = KestrelEditorHandle(text: text)
        guard handle.isOpen else {
            installedText = text
            installedFilename = filename
            return
        }
        editor = handle
        installedText = text
        installedFilename = filename
        _ = handle.setLanguage(filename ?? "")
        // The first frame triggers core's initial syntax parse and its
        // slice-8 fold-range refresh.
        _ = handle.frame(firstRow: 0, rowCount: 1, widthPoints: Self.widthPoints)
    }

    private func updateMap(_ newMap: FoldDisplayMap) -> Bool {
        guard newMap != map else { return false }
        map = newMap
        return true
    }

    private static func lineIndex(forCharIndex index: Int, in text: String) -> Int {
        let clamped = max(0, index)
        var line = 0
        var chars = 0
        for character in text {
            if chars >= clamped { break }
            if character == "\n" || character == "\r" || character == "\r\n" {
                line += 1
            }
            chars += 1
        }
        return line
    }

    /// Refreshes the cached display-row map from core when the visible
    /// row count or logical line count changed (or `force`). Core remains
    /// the fold authority; the Swift map is only its cached answers.
    @discardableResult
    private func rebuildMapFromCoreIfNeeded(force: Bool = false) -> Bool {
        let logicalCount = FoldDisplayMap.logicalLineCount(in: installedText ?? "")
        guard let editor, editor.isOpen else {
            cachedDisplayRowCount = logicalCount
            return updateMap(FoldDisplayMap(logicalLineCount: logicalCount))
        }
        let width = Self.widthPoints
        let displayCount = editor.displayRowCount(widthPoints: width) ?? logicalCount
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
            guard let line = editor.logicalLine(
                forDisplayRow: row, widthPoints: width),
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
