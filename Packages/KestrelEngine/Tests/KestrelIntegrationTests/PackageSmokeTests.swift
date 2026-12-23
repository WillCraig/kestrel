import XCTest
import KestrelBuffer
import KestrelTerminal

/// Smoke test pinning the cross-module integration test target's dependency graph.
/// Expanded with Rust cross-module AoC/e2e journeys by the integration test slice.
final class PackageSmokeTests: XCTestCase {
    func testCrossModuleTargetLinksCoreEngineModules() {
        let buffer = Buffer(text: "abc")
        XCTAssertEqual(buffer.lineCount, 1)
        let term = Terminal(cols: 10, rows: 3)
        XCTAssertEqual(term.grid.cols, 10)
    }
}
