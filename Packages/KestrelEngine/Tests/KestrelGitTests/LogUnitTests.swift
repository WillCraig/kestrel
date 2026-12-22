import XCTest
@testable import KestrelGit

final class LogUnitTests: XCTestCase {
    // core/crates/git/src/log.rs::log_options_default_is_one_page
    func testLogOptionsDefaultIsOnePage() {
        let options = LogOptions()
        XCTAssertEqual(options.limit, 50)
        XCTAssertEqual(options.skip, 0)
    }

    // core/crates/git/src/log.rs::first_seven_truncates
    func testFirstSevenTruncates() {
        XCTAssertEqual(firstSeven("abcdef123456"), "abcdef1")
        XCTAssertEqual(firstSeven("abc"), "abc")
    }
}
