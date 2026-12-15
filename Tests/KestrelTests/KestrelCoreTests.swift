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
}
