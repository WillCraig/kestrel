import Foundation
import KestrelCore
import KestrelEditor

/// Swift bridge to the kestrel-core editor-handle C ABI: document
/// open/close and frame production (`kestrel_editor_open`,
/// `kestrel_editor_close`, `kestrel_frame`, `kestrel_editor_text`),
/// plus the highlight-install exports added for core #329
/// (`kestrel_editor_set_language`, `kestrel_editor_set_highlights`),
/// the dirty-tracking / external-change / save exports added
/// for core #450/#452 (`kestrel_editor_is_dirty`,
/// `kestrel_editor_mark_saved`, `kestrel_editor_check_external`,
/// `kestrel_editor_save_to_path`; issue #50), and the in-file
/// find/replace exports from core #530 (`kestrel_editor_find_next`,
/// `kestrel_editor_find_prev`, `kestrel_editor_find_count`,
/// `kestrel_editor_replace_next`, `kestrel_editor_replace_all`;
/// issue #54).
/// See `scripts/build-core-xcframework.sh` for the pinned core
/// revision that provides them.
///
/// This type owns one editor handle's lifetime. Every
/// `KestrelString` out-parameter is copied into Swift storage and
/// released exactly once with `kestrel_string_free` (the same
/// plumbing as `CoreTaskRunner.takeData`), so callers only ever see
/// owned Swift values.
///
/// The app shell still owns the displayed string and editing
/// semantics (see `MetalEditorView`); an editor handle opened
/// through this bridge is used as a highlighting oracle: seed it
/// with the document text, install a language, and read its frames'
/// per-glyph colours back via `frame(firstRow:rowCount:widthPoints:)`.
///
/// Not thread-safe: use from a single thread (the main thread, per
/// the core's foreground contract in kestrel-core's ARCHITECTURE.md).
final class KestrelEditorHandle {
    private var handle: OpaquePointer?

    /// Opens an editor seeded with `text`. On failure (core returns
    /// null) the instance is inert: installs report false and
    /// `frame(...)` returns nil.
    ///
    /// Interior NULs (issue #104): `kestrel_editor_open` is a
    /// C-string export and would truncate `text` at the first NUL.
    /// NUL-free text keeps that path bit-identical. Text containing
    /// a NUL instead opens empty and inserts the full UTF-8 via
    /// the length-prefixed `kestrel_editor_insert_text_bytes` —
    /// deliberately not `kestrel_editor_open_bytes`, whose file
    /// loader sniffs encodings (its BOM-less UTF-16 heuristic over
    /// the first sample can misread NUL-heavy UTF-8) and strips a
    /// leading BOM. That insert is strict UTF-8, so the seed
    /// survives verbatim.
    init(text: String) {
        guard text.contains("\0") else {
            handle = text.withCString { kestrel_editor_open($0) }
            return
        }
        let opened = "".withCString { kestrel_editor_open($0) }
        guard let opened else {
            handle = nil
            return
        }
        let bytes = [UInt8](text.utf8)
        let inserted = bytes.withUnsafeBufferPointer { buffer in
            kestrel_editor_insert_text_bytes(
                opened, buffer.baseAddress, bytes.count).rawValue == 0
        }
        if inserted {
            handle = opened
        } else {
            _ = kestrel_editor_close(opened)
            handle = nil
        }
    }

    /// Opens an editor seeded with raw file `bytes`
    /// (`kestrel_editor_open_bytes`, issue #50): the bytes become
    /// the buffer's saved state, so `isDirty` reads clean until an
    /// edit diverges. Decoding (encoding/BOM) matches core's file
    /// loader. On failure (core returns null) the instance is
    /// inert, exactly like `init(text:)`.
    init(bytes: [UInt8]) {
        handle = bytes.withUnsafeBufferPointer { buffer in
            kestrel_editor_open_bytes(buffer.baseAddress, bytes.count)
        }
    }

    /// Whether `kestrel_editor_open` handed back a live handle.
    var isOpen: Bool { handle != nil }

    deinit {
        close()
    }

    /// Releases the handle; safe to call more than once.
    func close() {
        guard let handle else { return }
        trackClose(handle)
        self.handle = nil
    }

    private func trackClose(_ handle: OpaquePointer) {
        _ = kestrel_editor_close(handle)
    }

    /// Copies a core-owned string's bytes and frees it exactly once.
    private static func takeData(_ string: inout KestrelString) -> Data {
        var owned = string
        defer { _ = kestrel_string_free(&owned) }
        let source = string
        guard let ptr = source.ptr, source.len > 0 else { return Data() }
        return Data(bytes: ptr, count: source.len)
    }

    private static func takeString(_ string: inout KestrelString) -> String {
        let data = takeData(&string)
        return String(decoding: data, as: UTF8.self)
    }

    /// The document text currently in the editor, or nil when the
    /// handle is inert or core reports an error.
    var text: String? {
        guard let handle else { return nil }
        var out = KestrelString(ptr: nil, len: 0)
        guard kestrel_editor_text(handle, &out).rawValue == 0 else {
            _ = kestrel_string_free(&out)
            return nil
        }
        return Self.takeString(&out)
    }

    /// Installs tree-sitter syntax highlighting for this document
    /// (`kestrel_editor_set_language`, core #329). `designator` may
    /// be a path (`src/Day01.java`), a bare extension with or
    /// without the leading dot (`java`, `.rs`), or a display name
    /// in any case (`Java`, `C++`). Core parses and colours the
    /// buffer against its Kestrel Night (Dracula-derived) theme
    /// and refreshes the colours on the next frame after any edit.
    ///
    /// Clearing to plain text (core #498): an explicit no-language
    /// designator (`""`, `"none"`, `"text"`, `"plain-text"`,
    /// `"plaintext"`/`"plain_text"`/`"txt"`, case-insensitive) or a
    /// path/dotted designator with no grammar (`"data.json"`,
    /// `".txt"`, `"inputs/day15.txt"`) clears any installed language
    /// and highlights and returns true — so callers can invoke this
    /// unconditionally on open-file. Bare designators with no
    /// grammar (unknown names, `blood`, `json`, `markdown`,
    /// `javascript`) return false and leave any prior highlights
    /// untouched. Installing a language replaces any manual spans
    /// from `setHighlights`.
    @discardableResult
    func setLanguage(_ designator: String) -> Bool {
        guard let handle else { return false }
        return designator.withCString {
            kestrel_editor_set_language(handle, $0).rawValue == 0
        }
    }

    /// Installs caller-computed highlight spans
    /// (`kestrel_editor_set_highlights`, core #329), replacing any
    /// language highlighting. Spans carry UTF-8 byte ranges in the
    /// buffer text plus packed `0xRRGGBBAA` colours; core converts
    /// byte ranges to buffer chars, drops empty/reversed/stale
    /// spans, and resolves overlaps last-wins per glyph. An empty
    /// array clears highlighting (core accepts a null array with
    /// count 0).
    ///
    /// Manual spans are not refreshed after edits: they colour
    /// whatever glyphs now sit under their ranges until replaced
    /// or `setLanguage` reinstalls automatic highlighting.
    @discardableResult
    func setHighlights(byteSpans: [(startByte: Int, endByte: Int, rgba: UInt32)]) -> Bool {
        guard let handle else { return false }
        let spans = byteSpans.map {
            KestrelHighlightSpan(
                start_byte: $0.startByte,
                end_byte: $0.endByte,
                rgba: $0.rgba)
        }
        return spans.withUnsafeBufferPointer { buffer in
            kestrel_editor_set_highlights(
                handle, buffer.baseAddress, spans.count).rawValue == 0
        }
    }

    // MARK: - In-file find/replace (core #530, issue #54)

    private func coreFindOptions(_ options: FindOptions) -> KestrelFindOptions {
        KestrelFindOptions(
            case_sensitive: options.caseSensitive ? 1 : 0,
            whole_word: options.wholeWord ? 1 : 0,
            regex: options.useRegex ? 1 : 0)
    }

    /// `KestrelStatus.InvalidPattern` — raw value 13, a stable
    /// append-only ABI discriminant in `kestrel.h` (the Swift
    /// importer exposes no named member for it).
    private func isInvalidPattern(_ status: KestrelStatus) -> Bool {
        status.rawValue == 13
    }

    private func findStep(
        status: KestrelStatus, found: Int32, startUTF16: Int, endUTF16: Int
    ) -> EditorFindStep {
        if isInvalidPattern(status) {
            return .invalidPattern
        }
        guard status.rawValue == 0 else { return .failed }
        return found != 0
            ? .match(utf16Range: startUTF16..<endUTF16)
            : .noMatch
    }

    private func replaceOutcome(
        status: KestrelStatus, replaced: Int
    ) -> EditorReplaceOutcome {
        if isInvalidPattern(status) {
            return .invalidPattern
        }
        return status.rawValue == 0 ? .replaced(count: replaced) : .failed
    }

    /// Finds the next match of `pattern` at or after the current
    /// selection head (`kestrel_editor_find_next`, core #530),
    /// moving the editor selection onto it. `wrap` continues from
    /// the top of the buffer on a miss from the head. An empty
    /// pattern or an uncompilable regex reports `.invalidPattern`;
    /// no match (without wrap) is `.noMatch`, not an error.
    func findNext(
        pattern: String, options: FindOptions, wrap: Bool
    ) -> EditorFindStep {
        guard let handle else { return .failed }
        var found: Int32 = 0
        var start = 0
        var end = 0
        let status = pattern.withCString { patternPtr in
            kestrel_editor_find_next(
                handle, patternPtr, coreFindOptions(options),
                wrap ? 1 : 0, &found, &start, &end)
        }
        return findStep(
            status: status, found: found, startUTF16: start, endUTF16: end)
    }

    /// Finds the previous match of `pattern` — the last match
    /// starting before the selection start
    /// (`kestrel_editor_find_prev`, core #530), the mirror of
    /// `findNext(pattern:options:wrap:)`.
    func findPrev(
        pattern: String, options: FindOptions, wrap: Bool
    ) -> EditorFindStep {
        guard let handle else { return .failed }
        var found: Int32 = 0
        var start = 0
        var end = 0
        let status = pattern.withCString { patternPtr in
            kestrel_editor_find_prev(
                handle, patternPtr, coreFindOptions(options),
                wrap ? 1 : 0, &found, &start, &end)
        }
        return findStep(
            status: status, found: found, startUTF16: start, endUTF16: end)
    }

    /// The number of matches of `pattern` in the buffer
    /// (`kestrel_editor_find_count`, core #530) — the Cmd-F
    /// counter's total. Nil on an inert handle or a core error
    /// (including an invalid regex pattern).
    func findCount(pattern: String, options: FindOptions) -> Int? {
        guard let handle else { return nil }
        var count = 0
        let status = pattern.withCString { patternPtr in
            kestrel_editor_find_count(
                handle, patternPtr, coreFindOptions(options), &count)
        }
        guard status.rawValue == 0 else { return nil }
        return count
    }

    /// Replaces the next occurrence of `pattern` at or after the
    /// selection start (`kestrel_editor_replace_next`, core #530),
    /// wrapping to the first occurrence when `wrap` is set. A
    /// selection sitting on a match is itself replaced. Regex
    /// replacements expand captures (`$1`, `${name}`, `$$`);
    /// literal replacements are verbatim. One undo step in core.
    func replaceNext(
        pattern: String, options: FindOptions, replacement: String, wrap: Bool
    ) -> EditorReplaceOutcome {
        guard let handle else { return .failed }
        var replaced = 0
        let status = pattern.withCString { patternPtr in
            replacement.withCString { replacementPtr in
                kestrel_editor_replace_next(
                    handle, patternPtr, coreFindOptions(options),
                    replacementPtr, wrap ? 1 : 0, &replaced)
            }
        }
        return replaceOutcome(status: status, replaced: replaced)
    }

    /// Replaces every occurrence of `pattern`
    /// (`kestrel_editor_replace_all`, core #530) as one core undo
    /// step, returning how many matches were replaced (0 when
    /// there were none — buffer and selections untouched).
    func replaceAll(
        pattern: String, options: FindOptions, replacement: String
    ) -> EditorReplaceOutcome {
        guard let handle else { return .failed }
        var replaced = 0
        let status = pattern.withCString { patternPtr in
            replacement.withCString { replacementPtr in
                kestrel_editor_replace_all(
                    handle, patternPtr, coreFindOptions(options),
                    replacementPtr, &replaced)
            }
        }
        return replaceOutcome(status: status, replaced: replaced)
    }

    /// Replaces the selection with the UTF-16 range
    /// `anchor..<head` (`kestrel_editor_set_selection_utf16`).
    @discardableResult
    func setSelectionUTF16(_ range: Range<Int>) -> Bool {
        guard let handle, range.lowerBound >= 0,
              range.upperBound >= range.lowerBound else { return false }
        return kestrel_editor_set_selection_utf16(
            handle, range.lowerBound, range.upperBound).rawValue == 0
    }

    /// Encodes one display-list frame (`kestrel_frame`, KDL1 wire
    /// format — see `DisplayListCodec`) for `rowCount` rows starting
    /// at `firstRow`. Row/width sanitisation matches core's
    /// `Editor::frame`: absurd rows clamp to the document and a
    /// non-finite or non-positive width yields an empty frame.
    ///
    /// Returns nil without trapping when the handle is inert or
    /// core reports an error. The returned bytes are owned by Swift
    /// (the core string is freed exactly once before returning).
    func frame(firstRow: Int, rowCount: Int, widthPoints: Float) -> [UInt8]? {
        guard let handle, firstRow >= 0, rowCount >= 0 else { return nil }
        var out = KestrelString(ptr: nil, len: 0)
        guard kestrel_frame(
            handle, firstRow, rowCount, widthPoints, &out).rawValue == 0
        else {
            _ = kestrel_string_free(&out)
            return nil
        }
        let data = Self.takeData(&out)
        return [UInt8](data)
    }

    // MARK: - Editor-owned fold C ABI (issue #741, docs/vim-folds.md §1.4/§10)
    //
    // Direct, additive bindings to the fold exports pinned by core main
    // bafa63f (slice 9, core #869). Nothing in the view calls these yet
    // — shell slice S is held pending the viewport-architecture decision
    // (the shell view still renders from Swift `EditorFrameBuilder`
    // rather than core `kestrel_frame` blobs) — but they pin the linked
    // header/ABI and let unit tests exercise fold hiding + metadata
    // through the real XCFramework.

    /// Last frame's additive `FrameInfo` JSON (`kestrel_editor_frame_info`),
    /// or nil on an inert handle/core error. Pre-frame it returns the
    /// documented zeroed shape (`first_row: 0`, empty `rows`).
    func frameInfoJSON() -> String? {
        guard let handle else { return nil }
        var out = KestrelString(ptr: nil, len: 0)
        guard kestrel_editor_frame_info(handle, &out).rawValue == 0 else {
            _ = kestrel_string_free(&out)
            return nil
        }
        return Self.takeString(&out)
    }

    /// Whole-buffer composed display-row count at `widthPoints`
    /// (`kestrel_editor_display_row_count`; width is the full viewport
    /// width including the gutter, like `frame`). Nil on error.
    func displayRowCount(widthPoints: Float) -> Int? {
        guard let handle else { return nil }
        var out = 0
        guard kestrel_editor_display_row_count(handle, widthPoints, &out).rawValue == 0
        else { return nil }
        return out
    }

    /// Maps composed display row `row` to its logical buffer line
    /// (`kestrel_editor_logical_line_for_display_row`). Nil when out of
    /// range or on error.
    func logicalLine(forDisplayRow row: Int, widthPoints: Float) -> Int? {
        guard let handle else { return nil }
        var out = 0
        guard kestrel_editor_logical_line_for_display_row(
            handle, widthPoints, row, &out).rawValue == 0 else { return nil }
        return out
    }

    /// Maps logical buffer line `line` to its composed display row
    /// (`kestrel_editor_display_row_for_logical_line`); a hidden line
    /// maps to its enclosing closed fold's header row. Nil when out of
    /// range or on error.
    func displayRow(forLogicalLine line: Int, widthPoints: Float) -> Int? {
        guard let handle else { return nil }
        var out = 0
        guard kestrel_editor_display_row_for_logical_line(
            handle, widthPoints, line, &out).rawValue == 0 else { return nil }
        return out
    }

    /// Applies one editor-owned fold action at 0-based logical buffer
    /// line `line` (`kestrel_editor_fold_action`). `action` takes the
    /// `FoldAction::as_str()` spelling shared with the `fold` effect
    /// JSON (`"close"`, `"toggle_recursive"`, …); `count` nil means no
    /// count. False on an inert handle or unknown spelling.
    @discardableResult
    func foldAction(_ action: String, line: Int, count: Int? = nil) -> Bool {
        guard let handle else { return false }
        let countValue = Int64(count ?? -1)
        return action.withCString {
            kestrel_editor_fold_action(handle, $0, line, countValue).rawValue == 0
        }
    }

    /// Installs programmatic manual fold ranges from 0-based inclusive
    /// `startRows[i]...endRows[i]` line pairs
    /// (`kestrel_editor_set_fold_ranges`). Empty arrays (or nil arrays
    /// with count 0) clear back to syntax folds; mismatched counts or an
    /// inert handle return false.
    @discardableResult
    func setFoldRanges(startRows: [Int], endRows: [Int]) -> Bool {
        guard let handle, startRows.count == endRows.count else { return false }
        if startRows.isEmpty {
            return kestrel_editor_set_fold_ranges(handle, nil, nil, 0).rawValue == 0
        }
        return startRows.withUnsafeBufferPointer { starts in
            endRows.withUnsafeBufferPointer { ends in
                kestrel_editor_set_fold_ranges(
                    handle, starts.baseAddress, ends.baseAddress, startRows.count
                ).rawValue == 0
            }
        }
    }

    // MARK: - Dirty tracking, external change, save (issue #50)

    /// The buffer serialized the way a save writes it
    /// (`kestrel_editor_save_bytes`: original encoding/BOM/line
    /// endings), or nil when inert/on error. This is the payload
    /// core's crash-recovery flow prescribes for
    /// `kestrel_recovery_save`.
    var saveBytes: [UInt8]? {
        guard let handle else { return nil }
        var out = KestrelString(ptr: nil, len: 0)
        guard kestrel_editor_save_bytes(handle, &out).rawValue == 0 else {
            _ = kestrel_string_free(&out)
            return nil
        }
        return [UInt8](Self.takeData(&out))
    }

    /// Reseeds the buffer from raw file `bytes`
    /// (`kestrel_editor_replace_bytes`): selections carry over
    /// clamped, undo history resets, and the reseeded content
    /// becomes the saved state (core's `reseed` contract).
    @discardableResult
    func replaceBytes(_ bytes: [UInt8]) -> Bool {
        guard let handle else { return false }
        return bytes.withUnsafeBufferPointer { buffer in
            kestrel_editor_replace_bytes(
                handle, buffer.baseAddress, bytes.count).rawValue == 0
        }
    }

    /// Whether the buffer content differs from its saved state
    /// (`kestrel_editor_is_dirty`, core #450). Nil when the handle
    /// is inert or core reports an error — callers fall back to
    /// their own snapshot comparison rather than guess.
    var isDirty: Bool? {
        guard let handle else { return nil }
        var out: Int32 = 0
        guard kestrel_editor_is_dirty(handle, &out).rawValue == 0 else {
            return nil
        }
        return out != 0
    }

    /// Records the current buffer content as the saved state
    /// (`kestrel_editor_mark_saved`, core #450): call after this
    /// handle's `saveBytes` were durably written by Swift.
    @discardableResult
    func markSaved() -> Bool {
        guard let handle else { return false }
        return kestrel_editor_mark_saved(handle).rawValue == 0
    }

    /// Classifies `diskBytes` against this editor's saved state
    /// and live buffer (`kestrel_editor_check_external`, core
    /// #450). A nil `diskBytes` means the file is missing/deleted;
    /// an empty-but-present file passes `[]` (a valid pointer with
    /// len 0 — never null, which core reads as Deleted). Nil on
    /// inert handle/core error.
    func checkExternalChange(diskBytes: [UInt8]?) -> KestrelExternalChange? {
        guard let handle else { return nil }
        var out = KestrelExternalChange(rawValue: 0)
        let status: KestrelStatus
        switch diskBytes {
        case nil:
            status = kestrel_editor_check_external(handle, nil, 0, &out)
        case let disk? where disk.isEmpty:
            // One dummy byte keeps the pointer non-null at len 0.
            var dummy: UInt8 = 0
            status = withUnsafePointer(to: &dummy) {
                kestrel_editor_check_external(handle, $0, 0, &out)
            }
        case let disk?:
            status = disk.withUnsafeBufferPointer { buffer in
                kestrel_editor_check_external(
                    handle, buffer.baseAddress, disk.count, &out)
            }
        }
        guard status.rawValue == 0 else { return nil }
        return out
    }

    /// Atomically saves the buffer to `path`
    /// (`kestrel_editor_save_to_path`, core #452): sibling temp +
    /// fsync + rename preserving permissions, then marks the
    /// editor saved. A failed save leaves the file and the dirty
    /// state untouched.
    @discardableResult
    func saveToPath(_ path: String) -> Bool {
        guard let handle else { return false }
        return path.withCString {
            kestrel_editor_save_to_path(handle, $0).rawValue == 0
        }
    }

    /// Selects the whole buffer (`kestrel_editor_set_selection_utf16`
    /// over `kestrel_editor_len_utf16`). Issue #50's external-change
    /// oracle pairs this with `pasteBytes(_:)` to replay the app
    /// buffer's text into a core editor seeded with the saved
    /// bytes — core comparisons then run over the true saved vs
    /// live contents even though the shell owns the live string.
    @discardableResult
    func selectAll() -> Bool {
        guard let handle else { return false }
        let length = kestrel_editor_len_utf16(handle)
        return kestrel_editor_set_selection_utf16(
            handle, 0, length).rawValue == 0
    }

    /// Inserts `bytes` over every selection
    /// (`kestrel_editor_insert_text_bytes`, length-prefixed so
    /// interior NULs survive): the typing-path counterpart of
    /// `pasteBytes`, for text that may contain interior NULs. Null
    /// data with length 0 inserts empty text (deletes the
    /// selection), matching core's contract.
    @discardableResult
    func insertBytes(_ bytes: [UInt8]) -> Bool {
        guard let handle else { return false }
        return bytes.withUnsafeBufferPointer { buffer in
            kestrel_editor_insert_text_bytes(
                handle, buffer.baseAddress, bytes.count).rawValue == 0
        }
    }

    /// Pastes `bytes` over the current selection
    /// (`kestrel_editor_paste_bytes`, length-prefixed so interior
    /// NULs survive). Paste is an edit: it dirties the buffer
    /// against the saved state unless the result matches it.
    @discardableResult
    func pasteBytes(_ bytes: [UInt8]) -> Bool {
        guard let handle else { return false }
        return bytes.withUnsafeBufferPointer { buffer in
            kestrel_editor_paste_bytes(
                handle, buffer.baseAddress, bytes.count).rawValue == 0
        }
    }

    /// Incrementally brings this editor's buffer from `oldText` to
    /// `newText` with one selection-scoped insert (wave-2C S3):
    /// the single `Character` diff (`VimTextDiff`, the same edit
    /// the view applies for one undo group) is converted to the
    /// UTF-16 range in `oldText` that
    /// `kestrel_editor_set_selection_utf16` speaks and inserted over.
    /// Keeps the handle — and, for the highlighting oracle, its
    /// installed language and tree — alive across keystrokes, so
    /// core applies an incremental reparse on the next frame
    /// instead of the shell closing/reopening the editor (whole
    /// document reseed + language reinstall) per edit. Returns
    /// true when the texts already agree; false leaves the buffer
    /// state unknown to the caller, which falls back to a reseed.
    @discardableResult
    func syncText(from oldText: String, to newText: String) -> Bool {
        guard let diff = VimTextDiff.edit(old: oldText, new: newText) else {
            return true
        }
        let map = UTF16OffsetMap(oldText)
        let utf16Range = map.utf16Offset(forCharIndex: diff.range.lowerBound)
            ..< map.utf16Offset(forCharIndex: diff.range.upperBound)
        guard setSelectionUTF16(utf16Range) else { return false }
        // Insert-text (the typing path), not paste: after a frame
        // has coloured the viewport, a paste edit leaves core's
        // committed spans stale for the edited range, while the
        // insert path applies the incremental reparse the
        // `kestrel_editor_set_language` contract promises.
        return insertBytes([UInt8](diff.insertion.utf8))
    }
}

/// One step of a core in-file find (core #530): the match's UTF-16
/// range, an honest no-match, an invalid pattern (empty, or a regex
/// the core's Rust `regex` crate rejects), or a failed/inert call
/// (the shell falls back to its Swift mirror then).
enum EditorFindStep: Equatable {
    case match(utf16Range: Range<Int>)
    case noMatch
    case invalidPattern
    case failed
}

/// The outcome of a core replace (core #530): how many matches were
/// replaced (0 is a result, not an error), an invalid pattern, or a
/// failed/inert call.
enum EditorReplaceOutcome: Equatable {
    case replaced(count: Int)
    case invalidPattern
    case failed
}

extension ExternalChangeVerdict {
    /// Maps core's `KestrelExternalChange` verdict (stable ABI
    /// discriminants 0–4, core #450) onto the shell vocabulary.
    /// Unknown future discriminants read as `.conflict` — prompt,
    /// never silent overwrite.
    init(_ core: KestrelExternalChange) {
        switch core.rawValue {
        case 0: self = .unchanged
        case 1: self = .externalOnly
        case 2: self = .localOnly
        case 3: self = .conflict
        case 4: self = .deleted
        default: self = .conflict
        }
    }
}

/// Asks kestrel-core to classify an external change (issue #50).
///
/// The shell owns the live buffer string, so the oracle editor is
/// seeded with the *saved* bytes (becoming core's saved state),
/// the live buffer text is replayed as a select-all + paste edit,
/// and `kestrel_editor_check_external` then compares disk vs
/// saved and buffer vs saved over the true contents. `reseed`
/// cannot be used for the replay — it re-baselines as clean by
/// contract. Returns nil when core cannot run (inert handle,
/// rejected paste), leaving the caller to its Swift planner,
/// whose truth table is identical.
enum CoreExternalClassifier {
    static func classify(
        savedText: String,
        bufferText: String,
        diskBytes: [UInt8]?
    ) -> ExternalChangeVerdict? {
        let editor = KestrelEditor.Editor.fromText(savedText)
        let all = KestrelEditor.SelectionSet([
            KestrelEditor.Selection(anchor: 0, head: editor.buffer.lenChars)
        ])
        do {
            _ = try editor.handle(.setSelections(all))
            _ = try editor.handle(.paste(bufferText))
        } catch {
            return nil
        }
        switch editor.checkExternalChange(diskBytes: diskBytes) {
        case .unchanged: return .unchanged
        case .externalOnly: return .externalOnly
        case .localOnly: return .localOnly
        case .conflict: return .conflict
        case .deleted: return .deleted
        }
    }
}
