import Foundation
import KestrelCore

/// Swift bridge to the kestrel-core editor-handle C ABI: document
/// open/close and frame production (`kestrel_editor_open`,
/// `kestrel_editor_close`, `kestrel_frame`, `kestrel_editor_text`),
/// plus the highlight-install exports added for core #329
/// (`kestrel_editor_set_language`, `kestrel_editor_set_highlights`),
/// and the dirty-tracking / external-change / save exports added
/// for core #450/#452 (`kestrel_editor_is_dirty`,
/// `kestrel_editor_mark_saved`, `kestrel_editor_check_external`,
/// `kestrel_editor_save_to_path`; issue #50).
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
    init(text: String) {
        handle = text.withCString { kestrel_editor_open($0) }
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

    /// The document text currently in the editor, or nil when the
    /// handle is inert or core reports an error.
    var text: String? {
        guard let handle else { return nil }
        var out = KestrelString(ptr: nil, len: 0)
        guard kestrel_editor_text(handle, &out).rawValue == 0 else {
            _ = kestrel_string_free(&out)
            return nil
        }
        return CoreTaskRunner.takeString(&out)
    }

    /// Installs tree-sitter syntax highlighting for this document
    /// (`kestrel_editor_set_language`, core #329). `designator` may
    /// be a path (`src/Day01.java`), a bare extension with or
    /// without the leading dot (`java`, `.rs`), or a display name
    /// in any case (`Java`, `C++`). Core parses and colours the
    /// buffer against its Kestrel Night (Dracula-derived) theme
    /// and refreshes the colours on the next frame after any edit.
    ///
    /// Designators with no grammar (unknown, `blood`, `json`,
    /// `markdown`, `javascript`) return false and leave any prior
    /// highlights untouched, per the core contract. Installing a
    /// language replaces any manual spans from `setHighlights`.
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
        let data = CoreTaskRunner.takeData(&out)
        return [UInt8](data)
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
        return [UInt8](CoreTaskRunner.takeData(&out))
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
        let handle = KestrelEditorHandle(bytes: [UInt8](savedText.utf8))
        guard handle.isOpen,
              handle.selectAll(),
              handle.pasteBytes([UInt8](bufferText.utf8)),
              let verdict = handle.checkExternalChange(diskBytes: diskBytes)
        else { return nil }
        return ExternalChangeVerdict(verdict)
    }
}
