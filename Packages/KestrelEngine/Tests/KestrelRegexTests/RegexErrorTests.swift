import XCTest
@testable import KestrelRegex

private typealias Rx = KestrelRegex.Regex

final class RegexErrorTests: XCTestCase {

    private func assertInvalid(
        _ pattern: String,
        options: RegexOptions = .defaultOptions,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try Rx(pattern, options: options), file: file, line: line) { error in
            guard case RegexError.invalidPattern = error else {
                XCTFail("expected RegexError.invalidPattern for \(pattern), got \(error)", file: file, line: line)
                return
            }
        }
    }

    func testUnsupportedLookaroundAndGroupConstructs() {
        assertInvalid("(?=a)")
        assertInvalid("(?!a)")
        assertInvalid("(?<=a)")
        assertInvalid("(?<!a)")
        assertInvalid("a(?=b)c")
        assertInvalid("a(?!b)c")
        assertInvalid("(?>a)")
        assertInvalid("(?(1)a|b)")
        assertInvalid("(?#comment)")
        assertInvalid("(?|a)")
        assertInvalid("(?P>name)")
    }

    func testBackreferencesAndOctalRejected() {
        assertInvalid("(a)\\1")
        assertInvalid("\\0")
        assertInvalid("\\1")
        assertInvalid("\\9")
        assertInvalid("\\k<name>")
        assertInvalid("\\g<1>")
        assertInvalid("\\g{name}")
        assertInvalid("(?P=name)")
        assertInvalid("(?P<name>a)(?P=name)")
    }

    func testInvalidEscapes() {
        assertInvalid("\\")
        assertInvalid("a\\")
        assertInvalid("\\q")
        assertInvalid("\\e")
        assertInvalid("\\Z")
        assertInvalid("\\Qabc\\E")
        assertInvalid("\\x")
        assertInvalid("\\xG0")
        assertInvalid("\\x{")
        assertInvalid("\\x{110000}")
        assertInvalid("\\x{D800}")
        assertInvalid("\\x{}")
        assertInvalid("\\u12")
        assertInvalid("\\U0000004")
        assertInvalid("\\p")
        assertInvalid("\\p{}")
        assertInvalid("\\p{UnknownProperty}")
        assertInvalid("\\p{sc=NoSuchScript}")
        assertInvalid("\\p{Greek")
        assertInvalid("\\P{Not_A_Property}")
        assertInvalid("[\\q]")
        assertInvalid("[\\p{Unknown}]")
    }

    func testUnclosedGroupsAndClasses() {
        assertInvalid("(")
        assertInvalid("(abc")
        assertInvalid(")")
        assertInvalid("(?:abc")
        assertInvalid("(?i:abc")
        assertInvalid("(?i")
        assertInvalid("(?P<name>abc")
        assertInvalid("(?<name>abc")
        assertInvalid("(?P<")
        assertInvalid("(?P<>a)")
        assertInvalid("(?P<1a>a)")
        assertInvalid("(?P<a>a)(?P<a>b)")
        assertInvalid("(?<abc")
        assertInvalid("[")
        assertInvalid("[abc")
        assertInvalid("[a-")
        assertInvalid("[^")
        assertInvalid("[]")
        assertInvalid("[z-a]")
        assertInvalid("[a-\\d]")
        assertInvalid("[a[b]]")
        assertInvalid("[a&&b]")
        assertInvalid("[a--b]")
        assertInvalid("[a~~b]")
        assertInvalid("[\\b]")
    }

    func testInvalidQuantifiersAndRepetitionBounds() {
        assertInvalid("*a")
        assertInvalid("+")
        assertInvalid("?")
        assertInvalid("{2}a")
        assertInvalid("a{")
        assertInvalid("a{2")
        assertInvalid("a{2,")
        assertInvalid("a{2,3")
        assertInvalid("a{2,1}")
        assertInvalid("a{,2}")
        assertInvalid("a{foo}")
        assertInvalid("a{2}{3}")
        assertInvalid("a**")
        assertInvalid("a++")
        assertInvalid("a*+")
        assertInvalid("a+?+")
        assertInvalid("a???")
        assertInvalid("a{10001}")
        assertInvalid("(?:a{1000}){1000}")
    }

    func testInvalidFlags() {
        assertInvalid("(?z)")
        assertInvalid("(?i-i)")
        assertInvalid("(?i-)")
        assertInvalid("(?-)")
        assertInvalid("(?)")
        assertInvalid("(?imsx!")
        assertInvalid("(?R)a")
        assertInvalid("(?-u)a")
    }

    func testErrorsAreTypedAndDescribed() {
        do {
            _ = try Rx("(")
            XCTFail("expected throw")
        } catch let error as RegexError {
            guard case .invalidPattern(let message) = error else {
                return XCTFail("wrong case")
            }
            XCTAssertFalse(message.isEmpty)
            XCTAssertTrue(error.description.hasPrefix("invalid regex:"))
        } catch {
            XCTFail("unexpected error type \(error)")
        }
    }

    func testValidEdgePatternsCompile() throws {
        // Empty patterns and empty branches are valid in Rust's regex crate.
        XCTAssertEqual(try Rx("").find(in: "abc")?.range, 0..<0)
        XCTAssertEqual(try Rx("a|").find(in: "a")?.range, 0..<1)
        XCTAssertEqual(try Rx("(?:)").find(in: "abc")?.range, 0..<0)
        // Stray `}` and `]` are literal outside classes in Rust regex.
        XCTAssertEqual(try Rx("}").find(in: "x}")?.range, 1..<2)
        XCTAssertEqual(try Rx("]").find(in: "x]")?.range, 1..<2)
        // Repetition of an assertion is accepted by the Rust parser.
        XCTAssertEqual(try Rx("^*").find(in: "abc")?.range, 0..<0)
        // Unicode flag is a no-op (Unicode mode is always on).
        XCTAssertEqual(try Rx("(?u)é").find(in: "é")?.range, 0..<1)
    }

    func testHugeCountedRepetitionIsBoundedButValidBelowLimit() throws {
        // Counted repetitions expand to a linear program below the size guard.
        let size = 300
        let re = try Rx("a{\(size)}")
        XCTAssertNil(re.find(in: "a"))
        XCTAssertNil(re.find(in: String(repeating: "a", count: size - 1)))
        let match = try XCTUnwrap(re.find(in: String(repeating: "a", count: size)))
        XCTAssertEqual(match.range, 0..<size)
    }
}
