// Port of core/crates/remote/src/cli.rs tests.
import XCTest
@testable import KestrelRemote

final class CliTests: XCTestCase {
    // core/crates/remote/src/cli.rs::parses_version_and_help
    func testParsesVersionAndHelp() {
        XCTAssertEqual(parseArgs(["--version"]), .success(.version))
        XCTAssertEqual(parseArgs(["-V"]), .success(.version))
        XCTAssertEqual(parseArgs(["--help"]), .success(.help))
        XCTAssertEqual(parseArgs(["-h"]), .success(.help))
    }

    // core/crates/remote/src/cli.rs::parses_stdio_with_repeated_roots
    func testParsesStdioWithRepeatedRoots() {
        XCTAssertEqual(
            parseArgs(["--stdio"]),
            .success(.serve(roots: [], requireToken: false)))
        XCTAssertEqual(
            parseArgs(["--stdio", "--root", "/a", "--root=/b c", "--root", "rel"]),
            .success(.serve(roots: ["/a", "/b c", "rel"], requireToken: false)))
        XCTAssertEqual(
            parseArgs(["--root", "/a", "--stdio"]),
            .success(.serve(roots: ["/a"], requireToken: false)))
    }

    // core/crates/remote/src/cli.rs::parses_require_token_with_stdio
    func testParsesRequireTokenWithStdio() {
        XCTAssertEqual(
            parseArgs(["--stdio", "--require-token"]),
            .success(.serve(roots: [], requireToken: true)))
        XCTAssertEqual(
            parseArgs(["--require-token", "--stdio", "--root", "/a"]),
            .success(.serve(roots: ["/a"], requireToken: true)))
        XCTAssertEqual(
            parseArgs(["--stdio"]),
            .success(.serve(roots: [], requireToken: false)))
    }

    // core/crates/remote/src/cli.rs::rejects_bad_invocations
    func testRejectsBadInvocations() {
        let cases: [([String], String)] = [
            (["--bogus"], "unknown flag"),
            (["-x"], "unknown flag"),
            (["serve"], "unexpected argument"),
            (["--root"], "missing value for --root"),
            (["--stdio", "--root"], "missing value for --root"),
            (["--stdio", "--root", "--stdio"], "missing value for --root"),
            (["--stdio", "--root="], "missing value for --root="),
            (["--version", "--stdio"], "cannot be combined"),
            (["--version", "--root", "/a"], "cannot be combined"),
            (["--version", "--require-token"], "cannot be combined"),
            (["--root", "/a"], "--root requires --stdio"),
            (["--require-token"], "--require-token requires --stdio"),
            ([], "no mode given"),
        ]
        for (input, needle) in cases {
            guard case .failure(let error) = parseArgs(input) else {
                XCTFail("\(input): expected failure")
                continue
            }
            XCTAssertTrue(
                error.description.contains(needle),
                "\(input): expected \(needle) in \(error)")
        }
    }

    // core/crates/remote/src/cli.rs::help_documents_roots_and_version_pairing
    func testHelpDocumentsRootsAndVersionPairing() {
        XCTAssertTrue(cliHelp.contains("--root <dir>"))
        XCTAssertTrue(cliHelp.contains("--version"))
        XCTAssertTrue(cliHelp.contains("forbidden"))
        XCTAssertTrue(cliHelp.contains("2   Usage"))
    }

    // core/crates/remote/src/cli.rs::help_documents_require_token
    func testHelpDocumentsRequireToken() {
        XCTAssertTrue(cliHelp.contains("--require-token"))
        XCTAssertTrue(cliHelp.contains("KESTREL_REMOTE_TOKEN"))
        XCTAssertTrue(cliUsage.contains("--require-token"))
    }
}
