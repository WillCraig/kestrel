import XCTest
@testable import KestrelBuffer

final class IndexTests: XCTestCase {
    // Port of core/crates/buffer/src/index.rs::ascii_conversions
    func testAsciiConversions() {
        let b = Buffer.fromText("abc\ndef")
        XCTAssertEqual(b.lenChars, 7)
        XCTAssertEqual(b.lenBytes, 7)
        XCTAssertEqual(b.lenUTF16, 7)
        XCTAssertEqual(b.charToByte(4), 4)
        XCTAssertEqual(b.byteToChar(6), 6)
        XCTAssertEqual(b.charToUTF16(4), 4)
        XCTAssertEqual(b.utf16ToChar(6), 6)
        XCTAssertEqual(b.charToPoint(0), Point(line: 0, col: 0))
        XCTAssertEqual(b.charToPoint(3), Point(line: 0, col: 3))
        XCTAssertEqual(b.charToPoint(4), Point(line: 1, col: 0))
        XCTAssertEqual(b.charToPoint(7), Point(line: 1, col: 3))
        XCTAssertEqual(b.pointToChar(Point(line: 1, col: 2)), 6)
        XCTAssertEqual(b.pointToByte(Point(line: 1, col: 2)), 6)
        XCTAssertEqual(b.pointToUTF16(Point(line: 1, col: 2)), 6)
        XCTAssertEqual(b.byteToPoint(5), Point(line: 1, col: 1))
        XCTAssertEqual(b.utf16ToPoint(5), Point(line: 1, col: 1))
        XCTAssertEqual(b.lineStartChar(1), 4)
        XCTAssertEqual(b.lineStartByte(1), 4)
        XCTAssertEqual(b.lineStartUTF16(1), 4)
        XCTAssertEqual(b.lineRangeChar(0), 0..<4)
        XCTAssertEqual(b.lineRangeChar(1), 4..<7)
    }

    // Port of index.rs::astral_plane_and_combining_marks
    func testAstralPlaneAndCombiningMarks() {
        let b = Buffer.fromText("a😀e\u{301}ß")
        XCTAssertEqual(b.lenChars, 5)
        XCTAssertEqual(b.lenBytes, 10)
        XCTAssertEqual(b.lenUTF16, 6)
        XCTAssertEqual(b.charToByte(2), 5)
        XCTAssertEqual(b.charToByte(3), 6)
        XCTAssertEqual(b.charToByte(5), 10)
        XCTAssertEqual(b.charToUTF16(1), 1)
        XCTAssertEqual(b.charToUTF16(2), 3)
        XCTAssertEqual(b.charToUTF16(5), 6)
        XCTAssertEqual(b.byteToChar(2), 1)
        XCTAssertEqual(b.byteToChar(4), 1)
        XCTAssertEqual(b.byteToChar(5), 2)
        XCTAssertEqual(b.byteToChar(7), 3)
        XCTAssertEqual(b.utf16ToChar(2), 1)
        XCTAssertEqual(b.utf16ToChar(3), 2)
        XCTAssertEqual(b.charToPoint(2), Point(line: 0, col: 3))
        XCTAssertEqual(b.pointToChar(Point(line: 0, col: 2)), 1)
        XCTAssertEqual(b.pointToChar(Point(line: 0, col: 4)), 3)
        XCTAssertEqual(b.byteToUTF16(2), 1)
        XCTAssertEqual(b.utf16ToByte(2), 1)
        XCTAssertEqual(b.pointToByte(Point(line: 0, col: 6)), 10)
    }

    // Port of index.rs::crlf_and_lone_cr
    func testCRLFAndLoneCR() {
        let b = Buffer.fromText("ab\r\ncd\re\nf")
        XCTAssertEqual(b.lineCount, 4)
        XCTAssertEqual(b.lineStartChar(1), 4)
        XCTAssertEqual(b.lineStartChar(2), 7)
        XCTAssertEqual(b.lineStartChar(3), 9)
        XCTAssertEqual(b.lineRangeChar(0), 0..<4)
        XCTAssertEqual(b.lineRangeChar(1), 4..<7)
        XCTAssertEqual(b.lineRangeChar(2), 7..<9)
        for c in 0...b.lenChars {
            XCTAssertEqual(b.pointToChar(b.charToPoint(c)), c, "char \(c)")
        }
        XCTAssertEqual(b.charToPoint(2), Point(line: 0, col: 2))
        XCTAssertEqual(b.charToPoint(3), Point(line: 0, col: 3))
        XCTAssertEqual(b.charToPoint(4), Point(line: 1, col: 0))
        XCTAssertEqual(b.charToPoint(6), Point(line: 1, col: 2))
        XCTAssertEqual(b.charToPoint(7), Point(line: 2, col: 0))
        XCTAssertEqual(b.pointToChar(Point(line: 0, col: 3)), 3)
        XCTAssertEqual(b.pointToChar(Point(line: 0, col: 4)), 4)
        XCTAssertEqual(b.pointToChar(Point(line: 0, col: 99)), 4)
    }

    // Port of index.rs::only_lf_crlf_cr_break_lines
    func testOnlyLFCrlfCrBreakLines() {
        let b = Buffer.fromText("a\u{2028}b\u{b}c\u{85}d\u{c}e\nf")
        XCTAssertEqual(b.lineCount, 2)
        XCTAssertEqual(b.charToPoint(2), Point(line: 0, col: 2))
        XCTAssertEqual(b.charToPoint(9), Point(line: 0, col: 9))
        XCTAssertEqual(b.charToPoint(10), Point(line: 1, col: 0))
    }

    // Port of index.rs::clamping_never_panics
    func testClampingNeverPanics() {
        let b = Buffer.fromText("ab\ncd")
        let inf = Int.max
        XCTAssertEqual(b.clampCharOffset(inf), 5)
        XCTAssertEqual(b.clampByteOffset(inf), 5)
        XCTAssertEqual(b.clampUTF16Offset(inf), 5)
        XCTAssertEqual(b.charToByte(inf), 5)
        XCTAssertEqual(b.byteToChar(inf), 5)
        XCTAssertEqual(b.charToUTF16(inf), 5)
        XCTAssertEqual(b.utf16ToChar(inf), 5)
        XCTAssertEqual(b.charToPoint(inf), Point(line: 1, col: 2))
        XCTAssertEqual(b.pointToChar(Point(line: inf, col: inf)), 5)
        XCTAssertEqual(b.clampPoint(Point(line: inf, col: inf)), Point(line: 1, col: 2))
        XCTAssertEqual(b.clampPoint(Point(line: 0, col: inf)), Point(line: 0, col: 3))
        XCTAssertEqual(b.lineStartChar(inf), 3)
        XCTAssertEqual(b.byteToPoint(inf), Point(line: 1, col: 2))
        XCTAssertEqual(b.pointToByte(Point(line: inf, col: inf)), 5)
        XCTAssertEqual(b.pointToUTF16(Point(line: 0, col: inf)), 3)
    }

    // Port of index.rs::empty_and_trailing_newline
    func testEmptyAndTrailingNewline() {
        let empty = Buffer.fromText("")
        XCTAssertEqual(empty.lineCount, 1)
        XCTAssertEqual(empty.charToPoint(0), Point(line: 0, col: 0))
        XCTAssertEqual(empty.pointToChar(Point(line: 9, col: 9)), 0)
        XCTAssertEqual(empty.charToByte(9), 0)
        let trailing = Buffer.fromText("a\n")
        XCTAssertEqual(trailing.lineCount, 2)
        XCTAssertEqual(trailing.charToPoint(2), Point(line: 1, col: 0))
        XCTAssertEqual(trailing.lineRangeChar(0), 0..<2)
        XCTAssertEqual(trailing.lineRangeChar(1), 2..<2)
        XCTAssertEqual(trailing.pointToChar(Point(line: 1, col: 0)), 2)
        XCTAssertEqual(trailing.pointToChar(Point(line: 0, col: 1)), 1)
        XCTAssertEqual(trailing.pointToChar(Point(line: 0, col: 2)), 2)
    }

    // Port of index.rs::conversions_match_oracle_across_chunks
    func testConversionsAcrossChunks() {
        for pad in 0..<560 {
            var text = String(repeating: "a", count: pad)
            text += "\r\ncd\re\n😀f\r"
            text += String(repeating: "y", count: 700)
            text += "\nline\r\nend"
            let b = Buffer.fromText(text)
            for c in 0...b.lenChars {
                let p = b.charToPoint(c)
                XCTAssertEqual(b.pointToChar(p), c, "pad \(pad) char \(c)")
            }
            for line in 0..<b.lineCount {
                for col in 0..<12 {
                    let p = Point(line: line, col: col)
                    let c = b.pointToChar(p)
                    XCTAssertLessThanOrEqual(c, b.lenChars)
                }
            }
        }
    }

    // Port of index.rs::edits_are_reflected_in_index
    func testEditsReflectedInIndex() {
        var b = Buffer.fromText("a😀b")
        XCTAssertEqual(b.charToUTF16(3), 4)
        b.insert(at: 3, "\r\nc")
        XCTAssertEqual(b.charToPoint(6), Point(line: 1, col: 1))
        b.delete(1..<2)
        XCTAssertEqual(b.lenUTF16, 5)
        XCTAssertEqual(b.charToPoint(4), Point(line: 1, col: 0))
    }

    // Port of index.rs property tests (randomized, bounded)
    func testRandomConversionsMatchOracle() {
        var rng = SplitMix64(seed: 0x1234_5678)
        let alphabet: [Unicode.Scalar] = ["a", "b", "\n", "\r", "\t", "😀", "𝄞", "é", "\u{301}", "ß", "\u{2028}", "\u{b}"]
        for _ in 0..<200 {
            let len = Int(rng.next() % 49)
            var s = ""
            for _ in 0..<len { s.unicodeScalars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))]) }
            let b = Buffer.fromText(s)
            let scalars = Array(s.unicodeScalars)
            var lineStarts = [0]
            var i = 0
            while i < scalars.count {
                if scalars[i] == "\r" {
                    i += (i + 1 < scalars.count && scalars[i + 1] == "\n") ? 2 : 1
                    lineStarts.append(i)
                } else if scalars[i] == "\n" {
                    i += 1
                    lineStarts.append(i)
                } else { i += 1 }
            }
            var byteStarts = [0], utf16Starts = [0]
            for sc in scalars {
                byteStarts.append(byteStarts.last! + sc.utf8.count)
                utf16Starts.append(utf16Starts.last! + sc.utf16.count)
            }
            XCTAssertEqual(b.lenChars, scalars.count)
            XCTAssertEqual(b.lenBytes, byteStarts.last!)
            XCTAssertEqual(b.lenUTF16, utf16Starts.last!)
            XCTAssertEqual(b.lineCount, lineStarts.count)
            for c in 0...scalars.count {
                XCTAssertEqual(b.charToByte(c), byteStarts[c])
                XCTAssertEqual(b.charToUTF16(c), utf16Starts[c])
                let p = b.charToPoint(c)
                let expectedLine = lineStarts.lastIndex(where: { $0 <= c })!
                let expectedCol = utf16Starts[c] - utf16Starts[lineStarts[expectedLine]]
                XCTAssertEqual(p, Point(line: expectedLine, col: expectedCol))
                XCTAssertEqual(b.pointToChar(p), c)
            }
        }
    }
}

/// Deterministic SplitMix64 RNG (ported into KestrelTestSupport later).
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
