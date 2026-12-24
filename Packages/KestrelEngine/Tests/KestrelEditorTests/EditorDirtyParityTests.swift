import KestrelBuffer
import XCTest

@testable import KestrelEditor

/// Ports the remaining dirty/external-classification Rust tests
/// (core/crates/editor/src/dirty.rs).
final class EditorDirtyParityTests: XCTestCase {
    private func pasteAtEnd(_ editor: Editor, _ text: String) throws {
        _ = try editor.handle(.setSelections(SelectionSet([.cursor(editor.buffer.lenChars)])))
        _ = try editor.handle(.paste(text))
    }

    // core/crates/editor/src/dirty.rs::bridge_edits_count_toward_dirty
    func testBridgeEditsCountTowardDirty() throws {
        let editor = Editor.fromText("abc")
        let after3 = SelectionSet([.cursor(3)])
        _ = try editor.applyReplaceRange(
            3..<3, "d", selectionsAfter: after3, groupableTyping: false)
        XCTAssertTrue(editor.isDirty)
        editor.markSaved()
        _ = try editor.applyReplaceRange(3..<4, "", selectionsAfter: after3, groupableTyping: false)
        XCTAssertEqual(editor.buffer.text, "abc")
        XCTAssertTrue(editor.isDirty, "saved content was 'abcd'")
        _ = try editor.applyReplaceRange(
            3..<3, "d", selectionsAfter: SelectionSet([.cursor(4)]), groupableTyping: false)
        XCTAssertFalse(editor.isDirty, "content is back to the saved 'abcd'")
    }

    // core/crates/editor/src/dirty.rs::classification_uses_serialized_bytes_in_original_encoding
    func testClassificationUsesSerializedBytesInOriginalEncoding() throws {
        var disk: [UInt8] = [0xFF, 0xFE]
        for unit in "abc".utf16 {
            disk.append(UInt8(unit & 0xFF))
            disk.append(UInt8(unit >> 8))
        }
        let buffer = try Buffer.load(bytes: disk)
        let editor = Editor(buffer: buffer)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: disk), .unchanged)
        var moved = disk
        moved.append(contentsOf: [0x21, 0x00])
        XCTAssertEqual(editor.checkExternalChange(diskBytes: moved), .externalOnly)
        try pasteAtEnd(editor, "x")
        XCTAssertEqual(editor.checkExternalChange(diskBytes: disk), .localOnly)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: moved), .conflict)
        editor.markSaved()
        let saved = editor.buffer.toBytes()
        XCTAssertEqual(editor.checkExternalChange(diskBytes: saved), .unchanged)
    }

    // core/crates/editor/src/dirty.rs::fingerprint_matches_content_ignores_version
    func testFingerprintMatchesContentIgnoresVersion() {
        let a = SavedFingerprint(hash: 7, byteLen: 3, bufferVersion: 41)
        let b = SavedFingerprint(hash: 7, byteLen: 3, bufferVersion: 0)
        XCTAssertTrue(a.matchesContent(b))
        XCTAssertNotEqual(a, b, "version still distinguishes the captures")
        let longer = SavedFingerprint(hash: 7, byteLen: 4, bufferVersion: 0)
        XCTAssertFalse(a.matchesContent(longer))
    }

    // core/crates/editor/src/dirty.rs::large_buffer_is_dirty_skips_hash_fallback
    func testLargeBufferIsDirtySkipsHashFallback() throws {
        // Bounded fixture classified large via a small threshold; same
        // version-only dirty semantics as Rust's ~9.9 MB fixture.
        let text = String(repeating: "let x = 1;\n", count: 100)
        let options = LoadOptions(largeFileMode: LargeFileMode(thresholdBytes: 100))
        let buffer = try Buffer.load(bytes: Array(text.utf8), options: options)
        let editor = Editor(buffer: buffer)
        XCTAssertTrue(editor.buffer.isLargeFile)
        XCTAssertFalse(editor.isDirty)
        let savedBytes = editor.buffer.toBytes()
        try pasteAtEnd(editor, "!")
        XCTAssertTrue(editor.isDirty)
        _ = try editor.handle(.undo)
        XCTAssertEqual(editor.buffer.toBytes(), savedBytes)
        XCTAssertTrue(editor.isDirty, "large files read dirty by version alone")
        XCTAssertTrue(editor.currentFingerprint().matchesContent(editor.savedFingerprint))
        XCTAssertEqual(editor.checkExternalChange(diskBytes: savedBytes), .unchanged)
        editor.markSaved()
        XCTAssertFalse(editor.isDirty)
    }

    // core/crates/editor/src/dirty.rs::lossy_loaded_file_is_not_an_external_change
    func testLossyLoadedFileIsNotAnExternalChange() throws {
        let disk: [UInt8] = [UInt8(ascii: "a"), 0xFF, UInt8(ascii: "b"), 0x0A]
        let buffer = try Buffer.load(bytes: disk)
        XCTAssertEqual(buffer.meta.replacementCount, 1)
        let editor = Editor(buffer: buffer)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: disk), .unchanged)
        try pasteAtEnd(editor, "!")
        XCTAssertEqual(editor.checkExternalChange(diskBytes: disk), .localOnly)
        let disk16: [UInt8] = [0xFF, 0xFE, 0x00, 0xD8, 0x61, 0x00]
        let buffer16 = try Buffer.load(bytes: disk16)
        XCTAssertGreaterThan(buffer16.meta.replacementCount, 0)
        let editor16 = Editor(buffer: buffer16)
        XCTAssertEqual(editor16.checkExternalChange(diskBytes: disk16), .unchanged)
    }

    // core/crates/editor/src/dirty.rs::reencoded_same_text_is_not_an_external_change
    func testReencodedSameTextIsNotAnExternalChange() throws {
        let editor = Editor.fromText("abc")
        var disk16: [UInt8] = [0xFF, 0xFE]
        for unit in "abc".utf16 {
            disk16.append(UInt8(unit & 0xFF))
            disk16.append(UInt8(unit >> 8))
        }
        XCTAssertEqual(editor.checkExternalChange(diskBytes: disk16), .unchanged)
        try pasteAtEnd(editor, "!")
        XCTAssertEqual(editor.checkExternalChange(diskBytes: disk16), .localOnly)
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("abc".utf8)
        XCTAssertEqual(editor.checkExternalChange(diskBytes: bom), .localOnly)
    }

    // core/crates/editor/src/dirty.rs::disk_bytes_fingerprint_agrees_with_buffer_fingerprint
    func testDiskBytesFingerprintAgreesWithBufferFingerprint() {
        let buffer = Buffer.fromText("héllo\nworld")
        let fromBuffer = fingerprintBuffer(buffer)
        let fromBytes = SavedFingerprint.fromDiskBytes(buffer.toBytes())
        XCTAssertEqual(fromBuffer.0, fromBytes.hash)
        XCTAssertEqual(fromBuffer.1, fromBytes.byteLen)
    }
}
