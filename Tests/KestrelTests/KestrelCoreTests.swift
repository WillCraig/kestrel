import XCTest

@testable import Kestrel

/// Unit tests for the kestrel-core bridge (`Sources/Kestrel/Bridge`).
/// These exercise the real C ABI linked from KestrelCore.xcframework.
final class KestrelCoreTests: XCTestCase {
    func testVersionComesFromCore() {
        let version = KestrelCore().version
        XCTAssertFalse(version.isEmpty)
        XCTAssertFalse(version.contains("placeholder"))
    }

    func testInsertUpdatesCharacterCount() {
        let core = KestrelCore()
        XCTAssertEqual(core.characterCount, 0)
        XCTAssertTrue(core.insert("héllo", atCharIndex: 0))
        XCTAssertEqual(core.characterCount, 5)
    }

    func testInsertOutOfRangeFailsWithoutMutating() {
        let core = KestrelCore()
        XCTAssertTrue(core.insert("ab", atCharIndex: 0))
        XCTAssertFalse(core.insert("x", atCharIndex: 99))
        XCTAssertEqual(core.characterCount, 2)
    }

    func testInsertInMiddle() {
        let core = KestrelCore()
        XCTAssertTrue(core.insert("ab", atCharIndex: 0))
        XCTAssertTrue(core.insert("X", atCharIndex: 1))
        XCTAssertEqual(core.characterCount, 3)
    }

    func testEditorOpenInteriorNulNotTruncated() {
        // Issue #104: `kestrel_editor_open` is a C-string export, so
        // `KestrelEditorHandle(text:)` routes NUL-containing seed
        // text through the length-prefixed insert instead. The
        // long alternating case pins the route choice: open_bytes'
        // file loader would misread >2KiB of "a\0" as UTF-16 from
        // its NUL-position heuristic, the strict insert must not.
        let short = KestrelEditorHandle(text: "a\u{0}b")
        XCTAssertTrue(short.isOpen)
        XCTAssertEqual(short.text, "a\u{0}b")

        let long = String(repeating: "a\u{0}", count: 1500) + "z"
        let handle = KestrelEditorHandle(text: long)
        XCTAssertTrue(handle.isOpen)
        XCTAssertEqual(handle.text, long)

        let edges = KestrelEditorHandle(text: "\u{0}mid\u{0}")
        XCTAssertTrue(edges.isOpen)
        XCTAssertEqual(edges.text, "\u{0}mid\u{0}")
    }

    func testInsertInteriorNulNotTruncated() {
        // Issue #41 / core #373: length-prefixed insert bytes keep
        // text past an interior NUL (a C string would truncate).
        let core = KestrelCore()
        XCTAssertTrue(core.insert("a\u{0}b", atCharIndex: 0))
        XCTAssertEqual(core.characterCount, 3)
        XCTAssertTrue(core.insert("c\u{0}", atCharIndex: 3))
        XCTAssertEqual(core.characterCount, 5)
    }

    /// Pin/ABI smoke for core main bafa63f (issue #741 slice 9, core
    /// #869): the linked KestrelCore.xcframework exposes the additive
    /// editor-owned fold surface, and a manually closed fold hides its
    /// rows from the encoded frame and reports them in `FrameInfo` and
    /// the display-row mapping exports. This drives the raw
    /// `KestrelEditorHandle` bridge only — it does not claim shell fold
    /// rendering (slice S is held pending the viewport decision).
    func testLinkedCoreFoldABIHidesRowsAndReportsFrameInfo() throws {
        let handle = KestrelEditorHandle(
            text: "func a() {\n    one()\n    two()\n}")
        XCTAssertTrue(handle.isOpen)

        // Manual fold over logical lines 0..=2 (0-based inclusive).
        XCTAssertTrue(handle.setFoldRanges(startRows: [0], endRows: [2]))
        // Closing at hidden line 1 targets the covering fold's header.
        XCTAssertTrue(handle.foldAction("close", line: 1))

        // Mapping exports take the frame's full width; unwrapped here.
        let width: Float = 400
        XCTAssertEqual(handle.displayRowCount(widthPoints: width), 2)
        XCTAssertEqual(handle.logicalLine(forDisplayRow: 1, widthPoints: width), 3)
        XCTAssertNil(handle.logicalLine(forDisplayRow: 2, widthPoints: width))
        XCTAssertEqual(handle.displayRow(forLogicalLine: 2, widthPoints: width), 0,
                       "a hidden line maps to its closed fold's header row")
        XCTAssertEqual(handle.displayRow(forLogicalLine: 3, widthPoints: width), 1)
        XCTAssertNil(handle.displayRow(forLogicalLine: 4, widthPoints: width))

        // The encoded frame records FrameInfo: 4 logical lines, 2 display
        // rows, hidden lines 1–2 reported on the header row.
        let bytes = try XCTUnwrap(handle.frame(firstRow: 0, rowCount: 10, widthPoints: width))
        XCTAssertFalse(bytes.isEmpty)
        let infoJSON = try XCTUnwrap(handle.frameInfoJSON())
        let info = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(infoJSON.utf8)) as? [String: Any])
        XCTAssertEqual(info["first_row"] as? Int, 0)
        XCTAssertEqual(info["row_count"] as? Int, 2)
        XCTAssertEqual(info["total_display_rows"] as? Int, 2)
        XCTAssertEqual(info["total_logical_lines"] as? Int, 4)
        XCTAssertEqual(info["first_logical_line"] as? Int, 0)
        XCTAssertEqual(info["last_logical_line"] as? Int, 3)
        let rows = try XCTUnwrap(info["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map { $0["logical_line"] as? Int }, [0, 3])
        let fold = try XCTUnwrap(rows[0]["fold"] as? [String: Any])
        XCTAssertEqual(fold["hidden_lines"] as? Int, 2)
        XCTAssertEqual(fold["level"] as? Int, 1)
        XCTAssertEqual(fold["end_line"] as? Int, 2)
        XCTAssertTrue(rows[1]["fold"] is NSNull)

        // Opening restores all four logical rows.
        XCTAssertTrue(handle.foldAction("open", line: 0))
        XCTAssertEqual(handle.displayRowCount(widthPoints: width), 4)
        XCTAssertEqual(handle.displayRow(forLogicalLine: 2, widthPoints: width), 2)
    }
}
