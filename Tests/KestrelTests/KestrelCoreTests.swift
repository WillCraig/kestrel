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
}
