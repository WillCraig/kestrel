// Port of core/crates/vim/src/text.rs.
//
// Everything addresses text by Unicode scalar (Rust `char`) offset.
// Text is stored as `[Unicode.Scalar]` so offsets match Rust exactly.
import Foundation

public typealias VChars = [Unicode.Scalar]

@inline(__always)
func toChars(_ s: String) -> VChars { Array(s.unicodeScalars) }

@inline(__always)
func charsToString(_ chars: VChars) -> String {
    String(String.UnicodeScalarView(chars))
}

func sliceToString(_ chars: VChars, _ range: Range<Int>) -> String {
    let start = min(max(0, range.lowerBound), chars.count)
    let end = min(max(start, range.upperBound), chars.count)
    return charsToString(Array(chars[start..<end]))
}

func lineStart(_ chars: VChars, _ pos: Int) -> Int {
    let p = min(max(0, pos), chars.count)
    var i = p
    while i > 0 {
        if chars[i - 1] == "\n" { return i }
        i -= 1
    }
    return 0
}

func lineEnd(_ chars: VChars, _ pos: Int) -> Int {
    let p = min(max(0, pos), chars.count)
    var i = p
    while i < chars.count {
        if chars[i] == "\n" { return i }
        i += 1
    }
    return chars.count
}

/// Content end for a raw line end `le`: excludes a `\r` immediately
/// before the `\n` at `le`.
func contentEnd(_ chars: VChars, _ le: Int) -> Int {
    if le > 0 && le < chars.count && chars[le - 1] == "\r" && chars[le] == "\n" {
        return le - 1
    }
    return le
}

func lineEndContent(_ chars: VChars, _ pos: Int) -> Int {
    contentEnd(chars, lineEnd(chars, pos))
}

func lineRanges(_ chars: VChars) -> [(Int, Int)] {
    var lines: [(Int, Int)] = []
    var start = 0
    for (i, c) in chars.enumerated() {
        if c == "\n" {
            lines.append((start, i))
            start = i + 1
        }
    }
    lines.append((start, chars.count))
    return lines
}

func lineOf(_ chars: VChars, _ pos: Int) -> Int {
    let p = min(max(0, pos), chars.count)
    var n = 0
    for i in 0..<p where chars[i] == "\n" { n += 1 }
    return n
}

func colOf(_ chars: VChars, _ pos: Int) -> Int {
    pos - lineStart(chars, pos)
}

/// Offset of the first non-blank in a line range, or line start.
func firstNonblank(_ chars: VChars, _ line: (Int, Int)) -> Int {
    var i = line.0
    while i < line.1 && (chars[i] == " " || chars[i] == "\t") { i += 1 }
    return i < line.1 ? i : line.0
}

/// Clamps a Normal-mode cursor offset onto a character of its line.
func clampNormalCursor(_ chars: VChars, _ pos: Int) -> Int {
    if chars.isEmpty { return 0 }
    let p = min(max(0, pos), chars.count)
    let ls = lineStart(chars, p)
    let le = lineEndContent(chars, p)
    if le == ls { return ls }
    return min(p, le - 1)
}

func charLen(_ s: String) -> Int { s.unicodeScalars.count }

func charAt(_ chars: VChars, _ pos: Int) -> Unicode.Scalar? {
    if pos < 0 || pos >= chars.count { return nil }
    return chars[pos]
}

func sliceCharRange(_ chars: VChars, _ range: Range<Int>) -> String {
    sliceToString(chars, range)
}

func lineRangeByIndex(_ chars: VChars, _ idx: Int) -> (Int, Int) {
    var start = 0
    var cur = 0
    while cur < idx {
        var found = -1
        var i = start
        while i < chars.count {
            if chars[i] == "\n" { found = i; break }
            i += 1
        }
        if found < 0 { break }
        start = found + 1
        cur += 1
    }
    let le = lineEnd(chars, start)
    return (start, le)
}

func firstNonblankString(_ chars: VChars, _ line: (Int, Int)) -> Int {
    firstNonblank(chars, line)
}

func lineColOf(_ chars: VChars, _ offset: Int) -> (Int, Int) {
    let p = min(max(0, offset), chars.count)
    let li = lineOf(chars, p)
    return (li, p - lineStart(chars, p))
}

func offsetOfLineCol(_ chars: VChars, _ lc: (Int, Int)) -> Int {
    let ranges = lineRanges(chars)
    if ranges.isEmpty { return 0 }
    let li = min(max(0, lc.0), ranges.count - 1)
    let (ls, le) = ranges[li]
    return min(ls + max(0, lc.1), le)
}

@inline(__always)
func satAdd(_ a: Int, _ b: Int) -> Int {
    let (r, o) = a.addingReportingOverflow(b)
    if !o { return r }
    return b > 0 ? Int.max : Int.min
}

@inline(__always)
func satMul(_ a: Int, _ b: Int) -> Int {
    let (r, o) = a.multipliedReportingOverflow(by: b)
    if !o { return r }
    return (a < 0) != (b < 0) ? Int.min : Int.max
}

@inline(__always)
func satSub(_ a: Int, _ b: Int) -> Int {
    let (r, o) = a.subtractingReportingOverflow(b)
    if !o { return r }
    return b > 0 ? Int.min : Int.max
}

@inline(__always)
func isBlank(_ c: Unicode.Scalar) -> Bool {
    c == " " || c == "\t"
}

/// Unicode combining mark blocks approximated like the Rust crate.
func isCombiningMark(_ c: Unicode.Scalar) -> Bool {
    let v = c.value
    switch v {
    case 0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF,
         0x05C1...0x05C2, 0x05C4...0x05C7, 0x0610...0x061A, 0x064B...0x065F,
         0x0670, 0x06D6...0x06DC, 0x0E31, 0x0E34...0x0E3A, 0x0E47...0x0E4E,
         0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE00...0xFE0F,
         0xFE20...0xFE2F:
        return true
    default:
        return false
    }
}

func isAlphanumericScalar(_ c: Unicode.Scalar) -> Bool {
    let p = c.properties
    if p.isAlphabetic { return true }
    switch p.generalCategory {
    case .decimalNumber, .letterNumber, .otherNumber: return true
    default: return false
    }
}

func isWordChar(_ c: Unicode.Scalar) -> Bool {
    if c == "_" || isAlphanumericScalar(c) { return true }
    return isCombiningMark(c)
}

func isWordCharString(_ c: Unicode.Scalar) -> Bool { isWordChar(c) }

/// Char class for small-word motions: blanks are ' ', '\t', '\n'.
enum VimCharClass: Equatable {
    case blank, keyword, punct
}

func charClass(_ c: Unicode.Scalar) -> VimCharClass {
    if c == " " || c == "\t" || c == "\n" { return .blank }
    if isWordChar(c) { return .keyword }
    return .punct
}

/// Word class for the WORD motion: non-blank run.
func charClassBig(_ c: Unicode.Scalar) -> VimCharClass {
    if c == " " || c == "\t" || c == "\n" { return .blank }
    return .keyword
}

func mapCase(_ c: Unicode.Scalar, _ op: Operator) -> Unicode.Scalar {
    let s = String(String.UnicodeScalarView([c]))
    switch op {
    case .lowercase:
        return s.lowercased().unicodeScalars.first ?? c
    case .uppercase:
        return s.uppercased().unicodeScalars.first ?? c
    case .toggleCase:
        if c.properties.isLowercase {
            return s.uppercased().unicodeScalars.first ?? c
        } else if c.properties.isUppercase {
            return s.lowercased().unicodeScalars.first ?? c
        }
        return c
    default:
        return c
    }
}

/// Scalar offsets of grapheme cluster starts (extended grapheme clusters
/// via Swift Character), matching the editor movement crate.
func graphemeStartOffsets(_ chars: VChars) -> [Int] {
    let text = charsToString(chars)
    var offs: [Int] = [0]
    var s = 0
    for ch in text {
        s += ch.unicodeScalars.count
        offs.append(s)
    }
    return offs
}

func nextGraphemeOffset(_ chars: VChars, _ pos: Int) -> Int {
    let starts = graphemeStartOffsets(chars)
    let p = min(max(0, pos), chars.count)
    if let next = starts.first(where: { $0 > p }) { return min(next, chars.count) }
    return chars.count
}

func prevGraphemeOffset(_ chars: VChars, _ pos: Int) -> Int {
    let starts = graphemeStartOffsets(chars)
    let p = min(max(0, pos), chars.count)
    if let prev = starts.last(where: { $0 < p }) { return prev }
    return 0
}

/// Helper: scalar index of a UTF-16 offset in text.
func scalarOffset(forUTF16 offset: Int, in text: String) -> Int {
    var u16 = 0
    var scalar = 0
    for c in text.unicodeScalars {
        if u16 >= offset { return scalar }
        u16 += c.utf16.count
        scalar += 1
    }
    return scalar
}

func utf16Offset(forScalar offset: Int, in text: String) -> Int {
    var u16 = 0
    var scalar = 0
    for c in text.unicodeScalars {
        if scalar >= offset { return u16 }
        u16 += c.utf16.count
        scalar += 1
    }
    return u16
}
