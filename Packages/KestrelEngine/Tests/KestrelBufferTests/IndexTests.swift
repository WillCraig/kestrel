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
    // core/crates/buffer/src/index.rs::astral_plane_and_combining_marks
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
    // core/crates/buffer/src/index.rs::crlf_and_lone_cr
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
    // core/crates/buffer/src/index.rs::only_lf_crlf_cr_break_lines
    func testOnlyLFCrlfCrBreakLines() {
        let b = Buffer.fromText("a\u{2028}b\u{b}c\u{85}d\u{c}e\nf")
        XCTAssertEqual(b.lineCount, 2)
        XCTAssertEqual(b.charToPoint(2), Point(line: 0, col: 2))
        XCTAssertEqual(b.charToPoint(9), Point(line: 0, col: 9))
        XCTAssertEqual(b.charToPoint(10), Point(line: 1, col: 0))
    }

    // Port of index.rs::clamping_never_panics
    // core/crates/buffer/src/index.rs::clamping_never_panics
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
    // core/crates/buffer/src/index.rs::empty_and_trailing_newline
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

    // core/crates/buffer/src/index.rs::conversions_match_oracle_across_chunks
    func testConversionsAcrossChunks() {
        for pad in 0..<560 {
            var text = String(repeating: "a", count: pad)
            text += "\r\ncd\re\n😀f\r"
            text += String(repeating: "y", count: 700)
            text += "\nline\r\nend"
            let b = Buffer.fromText(text)
            let model = IndexModel(text)
            for c in 0...b.lenChars {
                let p = b.charToPoint(c)
                XCTAssertEqual(p, model.charToPoint(c), "pad \(pad) char \(c)")
                XCTAssertEqual(model.pointToChar(p), c, "pad \(pad) char \(c)")
                XCTAssertEqual(b.pointToChar(p), c, "pad \(pad) char \(c)")
            }
            for line in 0..<b.lineCount {
                for col in 0..<12 {
                    let p = Point(line: line, col: col)
                    let c = b.pointToChar(p)
                    XCTAssertLessThanOrEqual(c, b.lenChars)
                    XCTAssertEqual(c, model.pointToChar(p), "pad \(pad) point \(p)")
                }
            }
            for line in 0..<model.lineCount {
                XCTAssertEqual(b.lineStartChar(line), model.lineStarts[line])
                let end = line + 1 < model.lineCount ? model.lineStarts[line + 1] : model.lenChars
                XCTAssertEqual(b.lineRangeChar(line), model.lineStarts[line]..<end)
            }
        }
    }

    // Port of index.rs::edits_are_reflected_in_index
    // core/crates/buffer/src/index.rs::edits_are_reflected_in_index
    func testEditsReflectedInIndex() {
        var b = Buffer.fromText("a😀b")
        XCTAssertEqual(b.charToUTF16(3), 4)
        b.insert(at: 3, "\r\nc")
        XCTAssertEqual(b.charToPoint(6), Point(line: 1, col: 1))
        b.delete(1..<2)
        XCTAssertEqual(b.lenUTF16, 5)
        XCTAssertEqual(b.charToPoint(4), Point(line: 1, col: 0))
    }

    // core/crates/buffer/src/index.rs::conversions_match_oracle_for_every_offset
    func testRandomConversionsMatchOracle() {
        var rng = SplitMix64(seed: 0x1234_5678)
        let alphabet: [Unicode.Scalar] = [
            "a", "b", "\n", "\r", "\t", "😀", "𝄞", "é", "\u{301}", "ß", "\u{2028}", "\u{b}",
        ]
        for _ in 0..<200 {
            let len = Int(rng.next() % 49)
            var s = ""
            for _ in 0..<len {
                s.unicodeScalars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
            }
            let b = Buffer.fromText(s)
            let model = IndexModel(s)
            XCTAssertEqual(b.lenChars, model.lenChars)
            XCTAssertEqual(b.lenBytes, model.lenBytes)
            XCTAssertEqual(b.lenUTF16, model.lenUTF16)
            XCTAssertEqual(b.lineCount, model.lineCount)
            for c in 0...model.lenChars {
                XCTAssertEqual(b.charToByte(c), model.byteStarts[c])
                XCTAssertEqual(b.charToUTF16(c), model.utf16Starts[c])
                let point = b.charToPoint(c)
                XCTAssertEqual(point, model.charToPoint(c))
                XCTAssertEqual(b.pointToChar(point), c)
                XCTAssertEqual(b.byteToChar(b.charToByte(c)), c)
                XCTAssertEqual(b.utf16ToChar(b.charToUTF16(c)), c)
                XCTAssertEqual(b.byteToPoint(b.charToByte(c)), point)
                XCTAssertEqual(b.utf16ToPoint(b.charToUTF16(c)), point)
                XCTAssertEqual(b.pointToByte(point), b.charToByte(c))
                XCTAssertEqual(b.pointToUTF16(point), b.charToUTF16(c))
                XCTAssertEqual(b.byteToUTF16(b.charToByte(c)), b.charToUTF16(c))
                XCTAssertEqual(b.utf16ToByte(b.charToUTF16(c)), b.charToByte(c))
            }
            for line in 0..<model.lineCount {
                XCTAssertEqual(b.lineStartChar(line), model.lineStarts[line])
                let end = line + 1 < model.lineCount ? model.lineStarts[line + 1] : model.lenChars
                XCTAssertEqual(b.lineRangeChar(line), model.lineStarts[line]..<end)
            }
        }
    }

    // core/crates/buffer/src/index.rs::arbitrary_offsets_snap_and_clamp_like_oracle
    func testArbitraryOffsetsSnapAndClampLikeOracle() {
        var rng = SplitMix64(seed: 0x5EED_0FF5)
        let alphabet: [Unicode.Scalar] = [
            "a", "b", "\n", "\r", "\t", "😀", "𝄞", "é", "\u{301}", "ß", "\u{2028}", "\u{b}",
        ]
        func arbitrary(_ bound: Int) -> Int {
            switch rng.next() % 6 {
            case 0: return Int.max
            case 1: return 0
            case 2: return bound
            case 3: return min(bound, Int(rng.next() % UInt64(bound + 2)))
            default: return Int(rng.next() % UInt64(max(bound, 1) + 32))
            }
        }
        for _ in 0..<200 {
            let len = Int(rng.next() % 49)
            var text = ""
            for _ in 0..<len {
                text.unicodeScalars.append(alphabet[Int(rng.next() % UInt64(alphabet.count))])
            }
            let buf = Buffer.fromText(text)
            let model = IndexModel(text)

            let byte = arbitrary(model.lenBytes)
            let b = min(byte, model.lenBytes)
            XCTAssertEqual(buf.byteToChar(byte), model.byteToChar(b))
            XCTAssertEqual(buf.clampByteOffset(byte), b)

            let utf16 = arbitrary(model.lenUTF16)
            let u = min(utf16, model.lenUTF16)
            XCTAssertEqual(buf.utf16ToChar(utf16), model.utf16ToChar(u))
            XCTAssertEqual(buf.clampUTF16Offset(utf16), u)

            let point = Point(line: arbitrary(4), col: arbitrary(12))
            XCTAssertEqual(buf.clampPoint(point), model.clampPoint(point))
            XCTAssertEqual(buf.pointToChar(point), model.pointToChar(point))
            let normalised = buf.charToPoint(buf.pointToChar(point))
            XCTAssertEqual(buf.clampPoint(normalised), normalised)

            XCTAssertLessThanOrEqual(buf.pointToChar(point), model.lenChars)
            XCTAssertLessThanOrEqual(buf.byteToChar(byte), model.lenChars)
            XCTAssertLessThanOrEqual(buf.utf16ToChar(utf16), model.lenChars)
            XCTAssertLessThanOrEqual(buf.charToByte(byte), model.lenBytes)
            XCTAssertLessThanOrEqual(buf.charToUTF16(utf16), model.lenUTF16)
        }
    }
}

/// Scanning oracle mirroring core/crates/buffer/src/index.rs's Model.
private struct IndexModel {
    let byteStarts: [Int]
    let utf16Starts: [Int]
    let lineStarts: [Int]
    let lenChars: Int

    init(_ text: String) {
        let chars = Array(text.unicodeScalars)
        var bytes = [0]
        var utf16 = [0]
        for ch in chars {
            bytes.append(bytes.last! + ch.utf8.count)
            utf16.append(utf16.last! + ch.utf16.count)
        }
        var lines = [0]
        var i = 0
        while i < chars.count {
            if chars[i] == "\r" {
                i += (i + 1 < chars.count && chars[i + 1] == "\n") ? 2 : 1
                lines.append(i)
            } else if chars[i] == "\n" {
                i += 1
                lines.append(i)
            } else {
                i += 1
            }
        }
        byteStarts = bytes
        utf16Starts = utf16
        lineStarts = lines
        lenChars = chars.count
    }

    var lenBytes: Int { byteStarts.last! }
    var lenUTF16: Int { utf16Starts.last! }
    var lineCount: Int { lineStarts.count }

    func byteToChar(_ b: Int) -> Int { greatestIndex(byteStarts, atMost: b) }
    func utf16ToChar(_ u: Int) -> Int { greatestIndex(utf16Starts, atMost: u) }
    func charToLine(_ c: Int) -> Int { greatestIndex(lineStarts, atMost: c) }
    private func greatestIndex(_ starts: [Int], atMost value: Int) -> Int {
        var lo = 0
        var hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= value { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
    func charToPoint(_ c: Int) -> Point {
        let line = charToLine(c)
        return Point(line: line, col: utf16Starts[c] - utf16Starts[lineStarts[line]])
    }
    func clampPoint(_ p: Point) -> Point {
        let line = min(p.line, lineCount - 1)
        let start = lineStarts[line]
        let end = line + 1 < lineCount ? lineStarts[line + 1] : lenChars
        let maxCol = utf16Starts[end] - utf16Starts[start]
        return Point(line: line, col: min(p.col, maxCol))
    }
    func pointToChar(_ p: Point) -> Int {
        let clamped = clampPoint(p)
        return utf16ToChar(utf16Starts[lineStarts[clamped.line]] + clamped.col)
    }
}

/// Deterministic SplitMix64 RNG (ported into KestrelTestSupport later).
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
