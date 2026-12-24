import XCTest

@testable import KestrelEditor

final class MovementTests: XCTestCase {
    private let family = "👨\u{200d}👩\u{200d}👧\u{200d}👦"

    // core/crates/editor/src/movement.rs::grapheme_ascii_and_boundaries
    func testGraphemeAsciiAndBoundaries() {
        let t = "abc"
        XCTAssertEqual(nextGrapheme(t, 0), 1)
        XCTAssertEqual(nextGrapheme(t, 2), 3)
        XCTAssertEqual(nextGrapheme(t, 3), 3)
        XCTAssertEqual(prevGrapheme(t, 3), 2)
        XCTAssertEqual(prevGrapheme(t, 0), 0)
        XCTAssertTrue(isGraphemeBoundary(t, 0))
        XCTAssertTrue(isGraphemeBoundary(t, 3))
    }

    // movement.rs::grapheme_combining_and_emoji_variants
    func testGraphemeCombiningAndEmoji() {
        let t = "e\u{301}x"
        XCTAssertEqual(nextGrapheme(t, 0), 2)
        XCTAssertEqual(prevGrapheme(t, 2), 0)
        XCTAssertEqual(prevGrapheme(t, 3), 2)
        let familyText = "a\(family)b"
        XCTAssertEqual(nextGrapheme(familyText, 1), 8)
        XCTAssertEqual(prevGrapheme(familyText, 8), 1)
        XCTAssertEqual(nextGrapheme("x👍🏽", 1), 3)
    }

    // movement.rs::grapheme_crlf_is_one_step
    func testGraphemeCRLF() {
        let t = "a\r\nb"
        XCTAssertEqual(nextGrapheme(t, 1), 3)
        XCTAssertEqual(nextGrapheme(t, 3), 4)
        XCTAssertEqual(prevGrapheme(t, 3), 1)
        XCTAssertEqual(isGraphemeBoundary(t, 2), false)
    }

    // movement.rs::word_kind_word_movement
    func testWordMovement() {
        let t = "hello world"
        XCTAssertEqual(nextWordStart(t, 0, .word), 6)
        XCTAssertEqual(nextWordStart(t, 6, .word), 11)
        XCTAssertEqual(prevWordStart(t, 8, .word), 6)
        XCTAssertEqual(prevWordStart(t, 6, .word), 0)
        XCTAssertEqual(nextWordEnd(t, 0, .word), 5)
        XCTAssertEqual(nextWordEnd(t, 5, .word), 11)
    }

    // movement.rs::word_kind_word_underscore_and_punctuation
    func testWordUnderscorePunctuation() {
        let t = "foo_bar baz"
        XCTAssertEqual(nextWordStart(t, 0, .word), 8)
        XCTAssertEqual(nextWordEnd(t, 0, .word), 7)
        let p = "a++b"
        XCTAssertEqual(nextWordStart(p, 0, .word), 1)
        XCTAssertEqual(nextWordStart(p, 1, .word), 3)
        XCTAssertEqual(nextWordEnd(p, 0, .word), 1)
        XCTAssertEqual(nextWordEnd(p, 1, .word), 3)
        XCTAssertEqual(prevWordStart(p, 4, .word), 3)
        XCTAssertEqual(prevWordStart(p, 3, .word), 1)
        let ws = "a \t\r\n  b"
        XCTAssertEqual(nextWordStart(ws, 0, .word), 7)
        XCTAssertEqual(prevWordStart(ws, 8, .word), 7)
        XCTAssertEqual(prevWordStart(ws, 7, .word), 0)
        XCTAssertEqual(nextWordStart("a ", 0, .word), 2)
        XCTAssertEqual(nextWordStart("   ", 0, .word), 3)
    }

    // movement.rs::subword_camel_and_acronym
    func testSubwordCamelAndAcronym() {
        let t = "parseXMLParser"
        XCTAssertEqual(nextWordStart(t, 0, .subword), 5)
        XCTAssertEqual(nextWordStart(t, 5, .subword), 8)
        XCTAssertEqual(nextWordStart(t, 8, .subword), 14)
        XCTAssertEqual(prevWordStart(t, 14, .subword), 8)
    }

    // movement.rs::subword_snake_digits_and_leading_underscore
    func testSubwordSnakeDigits() {
        let t = "snake_case_name"
        XCTAssertEqual(nextWordStart(t, 0, .subword), 6)
        XCTAssertEqual(nextWordStart(t, 6, .subword), 11)
        let s = "_leading_foo"
        XCTAssertEqual(nextWordStart(s, 0, .subword), 1)
        XCTAssertEqual(nextWordStart(s, 1, .subword), 9)
    }

    // movement.rs::line_start_and_end_lf_crlf_cr
    func testLineStartEnd() {
        let t = "ab\ncd\r\nef\rgh"
        XCTAssertEqual(lineStart(t, 0), 0)
        XCTAssertEqual(lineStart(t, 4), 3)
        XCTAssertEqual(lineStart(t, 8), 7)
        XCTAssertEqual(lineStart(t, 11), 10)
        XCTAssertEqual(lineEnd(t, 0), 2)
        XCTAssertEqual(lineEnd(t, 4), 5)
        XCTAssertEqual(lineEnd(t, 8), 9)
        XCTAssertEqual(lineEnd(t, 11), 12)
    }

    // movement.rs::smart_home_toggles
    func testSmartHome() {
        let t = "    fn main()"
        XCTAssertEqual(smartLineStart(t, 12), 4)
        XCTAssertEqual(smartLineStart(t, 4), 0)
        XCTAssertEqual(smartLineStart(t, 0), 4)
        let blank = "   "
        XCTAssertEqual(smartLineStart(blank, 0), 3)
        XCTAssertEqual(smartLineStart(blank, 3), 0)
    }

    // movement.rs::paragraph_movement
    func testParagraphMovement() {
        let t = "one\ntwo\n\nthree\nfour\n   \nfive"
        XCTAssertEqual(nextParagraphStart(t, 0), 9)
        XCTAssertEqual(nextParagraphStart(t, 9), 24)
        XCTAssertEqual(prevParagraphStart(t, 21), 9)
        XCTAssertEqual(nextParagraphStart(t, 24), 28)
        XCTAssertEqual(prevParagraphStart(t, 9), 0)
    }

    // movement.rs::vertical_moves_preserve_goal_column
    func testVerticalMovesGoalColumn() {
        let t = "long line here\nx\nanother line"
        let (p1, g1) = moveDown(t, 4, goalColumn: nil)
        XCTAssertEqual(p1, 16)
        let (p2, g2) = moveDown(t, p1, goalColumn: g1)
        XCTAssertEqual(p2, 21)
        XCTAssertEqual(g2, 4)
        let (p3, _) = moveUp(t, p1, goalColumn: 4)
        XCTAssertEqual(p3, 4)
    }

    // movement.rs::vertical_moves_at_document_edges
    func testVerticalEdges() {
        let t = "ab\ncd"
        let (up, goal) = moveUp(t, 1, goalColumn: nil)
        XCTAssertEqual(up, 0)
        XCTAssertEqual(goal, 1)
        let (down, _) = moveDown(t, 4, goalColumn: nil)
        XCTAssertEqual(down, 5)
    }

    // movement.rs::apply_motion_folded doc
    func testFoldedMotion() {
        let text = "header\nhidden a\nhidden b\ntail"
        let hidden = [1..<3]
        let (down, goal) = applyMotionFolded(text, 0, .down, hidden: hidden)
        XCTAssertEqual(down, 25)
        let (up, _) = applyMotionFolded(text, down, .up, goalColumn: goal, hidden: hidden)
        XCTAssertEqual(up, 0)
    }
}
