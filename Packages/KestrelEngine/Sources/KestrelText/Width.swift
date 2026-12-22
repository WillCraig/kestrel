// Ported from core/crates/text/src/width.rs
// Unicode display widths and grapheme-aware column mapping.
import Foundation

/// Effective tab width: 0 is treated as 1.
@inline(__always)
func effectiveTabWidth(_ tabWidth: Int) -> Int {
    tabWidth < 1 ? 1 : tabWidth
}

/// `(width, byte_len)` of the ASCII grapheme cluster at `bytes[i]`:
/// a CRLF pair is one zero-width cluster of 2 bytes, other controls
/// are zero-width singles, tabs pad to the next stop, and printable
/// ASCII is one column per byte.
@inline(__always)
func asciiCluster(_ bytes: UnsafeBufferPointer<UInt8>, _ i: Int, _ column: Int, _ tabWidth: Int)
    -> (Int, Int)
{
    let b = bytes[i]
    if b == 0x0D, i + 1 < bytes.count, bytes[i + 1] == 0x0A {
        return (0, 2)
    }
    if b == 0x09 {
        return (tabWidth - column % tabWidth, 1)
    }
    if b <= 0x1F || b == 0x7F {
        return (0, 1)
    }
    return (1, 1)
}

/// Width in columns of a single grapheme cluster that is not a tab.
@inline(__always)
func clusterWidth(_ grapheme: String, column: Int, tabWidth: Int) -> Int {
    if grapheme == "\t" {
        return tabWidth - column % tabWidth
    }
    return graphemeWidth(grapheme)
}

private func isEmojiLike(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isEmoji
}

/// Display width in columns of one extended grapheme cluster.
public func graphemeWidth(_ grapheme: String) -> Int {
    if grapheme.isEmpty { return 0 }
    let scalars = Array(grapheme.unicodeScalars)
    if scalars.allSatisfy({ $0.properties.generalCategory == .control }) {
        return 0
    }
    if scalars.count == 1 {
        return Int(UnicodeWidthTables.singleScalarWidth(scalars[0].value))
    }

    // Well-formed emoji ZWJ sequences are one wide glyph.
    let hasZWJ = scalars.contains(where: { $0.value == 0x200D })
    if hasZWJ && scalars.contains(where: isEmojiLike) {
        return 2
    }

    // Keycap sequences: [0-9#*] + VS16 + U+20E3.
    if scalars.contains(where: { $0.value == 0x20E3 }),
        scalars.contains(where: { $0.value == 0xFE0F })
    {
        return 2
    }

    // Emoji presentation sequences (base + VS16).
    if scalars.contains(where: { $0.value == 0xFE0F }) {
        if scalars.contains(where: isEmojiLike) {
            return 2
        }
    }

    // Emoji modifier sequences (base + skin-tone modifier).
    if scalars.count >= 2,
        let first = scalars.first,
        first.properties.isEmojiModifierBase,
        scalars.contains(where: { (0x1F3FB...0x1F3FF).contains($0.value) })
    {
        return 2
    }

    // Text presentation sequences collapse default-emoji bases to width 1.
    if scalars.last?.value == 0xFE0E, let first = scalars.first,
        first.properties.isEmojiPresentation
    {
        return 1
    }

    // Regional-indicator flags pair into a single wide glyph.
    if scalars.allSatisfy({ (0x1F1E6...0x1F1FF).contains($0.value) }) {
        return (scalars.count / 2) * 2 + (scalars.count % 2)
    }

    // Hangul jamo (L=2, V/T=0 via the per-scalar table) and ordinary clusters:
    // the width of the cluster is the sum of its scalar widths.
    var total = 0
    for scalar in scalars {
        total += Int(UnicodeWidthTables.singleScalarWidth(scalar.value))
    }
    return total
}

/// Display width in columns of a single scalar value, measured exactly as
/// `graphemeWidth` measures a one-scalar grapheme.
public func charGraphemeWidth(_ ch: Unicode.Scalar) -> Int {
    if ch.properties.generalCategory == .control { return 0 }
    return Int(UnicodeWidthTables.singleScalarWidth(ch.value))
}

/// Total display width of `line` in columns, expanding tabs to `tabWidth` stops.
public func displayColumns(_ line: String, _ tabWidth: Int) -> Int {
    let tabWidth = effectiveTabWidth(tabWidth)
    if isASCIIString(line) {
        return withUTF8Bytes(line) { bytes in
            var col = 0
            for byte in bytes {
                if byte == 0x09 {
                    col = saturatingAdd(col, tabWidth - col % tabWidth)
                } else if byte <= 0x1F || byte == 0x7F {
                    continue
                } else {
                    col = saturatingAdd(col, 1)
                }
            }
            return col
        }
    }
    var col = 0
    for grapheme in splitGraphemes(line) {
        col = saturatingAdd(col, clusterWidth(grapheme.text, column: col, tabWidth: tabWidth))
    }
    return col
}

/// Column at which the grapheme containing char offset `charOffset` starts.
public func charOffsetToColumn(_ line: String, _ charOffset: Int, _ tabWidth: Int) -> Int {
    let tabWidth = effectiveTabWidth(tabWidth)
    if isASCIIString(line) {
        return withUTF8Bytes(line) { bytes in
            var col = 0
            var ch = 0
            var i = 0
            while i < bytes.count {
                let (w, n) = asciiCluster(bytes, i, col, tabWidth)
                if charOffset < ch + n {
                    return col
                }
                col = saturatingAdd(col, w)
                ch += n
                i += n
            }
            return col
        }
    }
    var col = 0
    var ch = 0
    for grapheme in splitGraphemes(line) {
        let nChars = grapheme.scalarCount
        if charOffset < ch + nChars {
            return col
        }
        col = saturatingAdd(col, clusterWidth(grapheme.text, column: col, tabWidth: tabWidth))
        ch += nChars
    }
    return col
}

/// Char offset of the grapheme whose column span contains `column`.
public func columnToCharOffset(_ line: String, _ column: Int, _ tabWidth: Int) -> Int {
    let tabWidth = effectiveTabWidth(tabWidth)
    if isASCIIString(line) {
        return withUTF8Bytes(line) { bytes in
            var col = 0
            var ch = 0
            var i = 0
            while i < bytes.count {
                let (w, n) = asciiCluster(bytes, i, col, tabWidth)
                if column < saturatingAdd(col, w) {
                    return ch
                }
                col = saturatingAdd(col, w)
                ch += n
                i += n
            }
            return ch
        }
    }
    var col = 0
    var ch = 0
    for grapheme in splitGraphemes(line) {
        let width = clusterWidth(grapheme.text, column: col, tabWidth: tabWidth)
        if column < saturatingAdd(col, width) {
            return ch
        }
        col = saturatingAdd(col, width)
        ch += grapheme.scalarCount
    }
    return ch
}

/// Column at which the grapheme containing byte offset `byteOffset` starts.
public func byteOffsetToColumn(_ line: String, _ byteOffset: Int, _ tabWidth: Int) -> Int {
    let tabWidth = effectiveTabWidth(tabWidth)
    if isASCIIString(line) {
        return withUTF8Bytes(line) { bytes in
            var col = 0
            var i = 0
            while i < bytes.count {
                let (w, n) = asciiCluster(bytes, i, col, tabWidth)
                if byteOffset < i + n {
                    return col
                }
                col = saturatingAdd(col, w)
                i += n
            }
            return col
        }
    }
    var col = 0
    for grapheme in splitGraphemes(line) {
        if byteOffset < grapheme.byteEnd {
            return col
        }
        col = saturatingAdd(col, clusterWidth(grapheme.text, column: col, tabWidth: tabWidth))
    }
    return col
}

/// Byte offset of the grapheme whose column span contains `column`.
public func columnToByteOffset(_ line: String, _ column: Int, _ tabWidth: Int) -> Int {
    let tabWidth = effectiveTabWidth(tabWidth)
    if isASCIIString(line) {
        return withUTF8Bytes(line) { bytes in
            var col = 0
            var i = 0
            while i < bytes.count {
                let (w, n) = asciiCluster(bytes, i, col, tabWidth)
                if column < saturatingAdd(col, w) {
                    return i
                }
                col = saturatingAdd(col, w)
                i += n
            }
            return bytes.count
        }
    }
    var col = 0
    for grapheme in splitGraphemes(line) {
        let width = clusterWidth(grapheme.text, column: col, tabWidth: tabWidth)
        if column < saturatingAdd(col, width) {
            return grapheme.byteStart
        }
        col = saturatingAdd(col, width)
    }
    return line.utf8.count
}
