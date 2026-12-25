import XCTest
import KestrelBuffer
import KestrelEditor
import KestrelSyntax

@testable import Kestrel

/// Unit tests for the shell's engine buffer and editor surface
/// (`EngineBuffer`, `KestrelBuffer.Buffer`, and `KestrelEditor.Editor`).
final class EngineBufferTests: XCTestCase {
    func testVersionComesFromCore() {
        // EngineBuffer reports the native Swift engine version.
        let version = EngineBuffer().version
        XCTAssertFalse(version.isEmpty)
        XCTAssertFalse(version.contains("placeholder"))
    }

    func testInsertUpdatesCharacterCount() {
        // EngineBuffer wraps KestrelBuffer.Buffer; inserting a scalar string
        // counts Unicode scalars (characterCount 5 for "héllo").
        let core = EngineBuffer()
        XCTAssertEqual(core.characterCount, 0)
        XCTAssertTrue(core.insert("héllo", atCharIndex: 0))
        XCTAssertEqual(core.characterCount, 5)
    }

    func testInsertOutOfRangeFailsWithoutMutating() {
        let core = EngineBuffer()
        XCTAssertTrue(core.insert("ab", atCharIndex: 0))
        XCTAssertFalse(core.insert("x", atCharIndex: 99))
        XCTAssertEqual(core.characterCount, 2)
    }

    func testInsertInMiddle() {
        let core = EngineBuffer()
        XCTAssertTrue(core.insert("ab", atCharIndex: 0))
        XCTAssertTrue(core.insert("X", atCharIndex: 1))
        XCTAssertEqual(core.characterCount, 3)
    }

    func testEditorOpenInteriorNulNotTruncated() throws {
        // Issue #104: the native Buffer seed is strict UTF-8/scalar
        // storage, so short, long, and edge fixtures with interior NULs
        // survive verbatim without truncation or heuristic re-decoding.
        let short = KestrelEditor.Editor(
            buffer: KestrelBuffer.Buffer(text: "a\u{0}b"))
        XCTAssertEqual(short.buffer.text, "a\u{0}b")
        XCTAssertEqual(short.buffer.lenChars, 3)

        let longText = String(repeating: "a\u{0}", count: 1500) + "z"
        let long = KestrelEditor.Editor(
            buffer: KestrelBuffer.Buffer(text: longText))
        XCTAssertEqual(long.buffer.text, longText)
        XCTAssertEqual(long.buffer.lenChars, longText.unicodeScalars.count)

        let edges = KestrelEditor.Editor(
            buffer: KestrelBuffer.Buffer(text: "\u{0}mid\u{0}"))
        XCTAssertEqual(edges.buffer.text, "\u{0}mid\u{0}")
    }

    func testInsertInteriorNulNotTruncated() {
        // Issue #41: length-prefixed insert bytes keep text past an
        // interior NUL (a C string would truncate). EngineBuffer's insert
        // routes the Swift String through KestrelBuffer.Buffer.
        let core = EngineBuffer()
        XCTAssertTrue(core.insert("a\u{0}b", atCharIndex: 0))
        XCTAssertEqual(core.characterCount, 3)
        XCTAssertTrue(core.insert("c\u{0}", atCharIndex: 3))
        XCTAssertEqual(core.characterCount, 5)
    }

    /// Fold smoke test through the `KestrelEditor.Editor`
    /// fold/display-row/frame surface: a manually closed fold hides its
    /// rows from the encoded frame and reports them in `FrameInfo` and the
    /// display-row mapping. This drives the engine only — it does not claim
    /// shell fold rendering.
    func testLinkedCoreFoldABIHidesRowsAndReportsFrameInfo() throws {
        let text = "func a() {\n    one()\n    two()\n}"
        let editor = KestrelEditor.Editor.fromText(text)
        // Native `Editor.setFoldRanges` derives start/end rows from the
        // byte range (`lineOfChar`), so the manual rows 0..=2 fold uses a
        // byte range whose end sits on logical line 2 (hiding lines 1–2
        // under the header at line 0, matching the old row API).
        let endByte = editor.buffer.lineStartByte(2)
        editor.setFoldRanges([
            KestrelSyntax.FoldRange(
                startByte: 0, endByte: endByte, startRow: 0, endRow: 2),
        ])
        XCTAssertEqual(editor.foldRanges.count, 1)
        // Closing at hidden line 1 targets the covering fold's header.
        editor.applyFoldAction(.close, line: 1)

        // Mapping exports take the frame's full width; unwrapped here.
        let width: Float = 400
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 2)
        XCTAssertEqual(
            editor.logicalLineForDisplayRow(1, widthPoints: width), 3)
        XCTAssertNil(editor.logicalLineForDisplayRow(2, widthPoints: width))
        XCTAssertEqual(
            editor.displayRowForLogicalLine(2, widthPoints: width), 0,
            "a hidden line maps to its closed fold's header row")
        XCTAssertEqual(
            editor.displayRowForLogicalLine(3, widthPoints: width), 1)
        XCTAssertNil(editor.displayRowForLogicalLine(4, widthPoints: width))

        // The encoded frame records FrameInfo: 4 logical lines, 2 display
        // rows, hidden lines 1–2 reported on the header row.
        let viewport = KestrelEditor.Viewport(
            firstRow: 0, rowCount: 10, widthPoints: width)
        let bytes = try editor.encodeFrame(viewport)
        XCTAssertFalse(bytes.isEmpty)
        let info = try XCTUnwrap(editor.lastFrameInfo)
        XCTAssertEqual(info.firstRow, 0)
        XCTAssertEqual(info.rowCount, 2)
        XCTAssertEqual(info.totalDisplayRows, 2)
        XCTAssertEqual(info.totalLogicalLines, 4)
        XCTAssertEqual(info.firstLogicalLine, 0)
        XCTAssertEqual(info.lastLogicalLine, 3)
        XCTAssertEqual(info.rows.count, 2)
        XCTAssertEqual(info.rows.map(\.logicalLine), [0, 3])
        let fold = try XCTUnwrap(info.rows[0].fold)
        XCTAssertEqual(fold.hiddenLines, 2)
        XCTAssertEqual(fold.level, 1)
        XCTAssertEqual(fold.endLine, 2)
        XCTAssertNil(info.rows[1].fold)

        // Opening restores all four logical rows.
        editor.applyFoldAction(.open, line: 0)
        XCTAssertEqual(editor.displayRowCount(widthPoints: width), 4)
        XCTAssertEqual(
            editor.displayRowForLogicalLine(2, widthPoints: width), 2)
    }
}
