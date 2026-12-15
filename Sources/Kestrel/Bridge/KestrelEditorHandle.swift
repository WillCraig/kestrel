import Foundation
import KestrelCore

/// Swift bridge to the kestrel-core editor-handle C ABI: document
/// open/close and frame production (`kestrel_editor_open`,
/// `kestrel_editor_close`, `kestrel_frame`, `kestrel_editor_text`),
/// plus the highlight-install exports added for core #329
/// (`kestrel_editor_set_language`, `kestrel_editor_set_highlights`).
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
}
