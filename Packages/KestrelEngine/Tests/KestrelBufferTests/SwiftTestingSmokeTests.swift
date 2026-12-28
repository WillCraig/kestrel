import Testing

@testable import KestrelBuffer

/// First Swift Testing suite in the repo (docs/testing.md, roadmap phase 2).
/// Proves the headless gate runs `Testing` alongside XCTest and sets the
/// pattern new engine tests should follow: `@Test` with arguments instead of
/// hand-rolled loops, `#expect` instead of XCTAssert.
@Suite("Buffer invariants (Swift Testing)")
struct SwiftTestingSmokeTests {

    @Test("line count follows newlines", arguments: [
        ("", 1),
        ("hello", 1),
        ("a\nb", 2),
        ("a\nb\n", 3),
        ("\n\n\n", 4),
    ])
    func lineCount(text: String, expected: Int) {
        #expect(Buffer(text: text).lineCount == expected)
    }

    @Test("empty buffer has one empty line")
    func emptyBuffer() {
        let buffer = Buffer(text: "")
        #expect(buffer.isEmpty)
        #expect(buffer.lineCount == 1)
        #expect(buffer.text == "")
    }
}
