// Auto-indent suggestions for newline handling (issue #36).
import Foundation

/// How much one indent level is, as a literal string.
public struct IndentOptions: Equatable {
    public let indentUnit: String

    public static let `default` = IndentOptions.spaces(4)

    public init(indentUnit: String) {
        self.indentUnit = indentUnit
    }

    /// Options for a spaces indent (clamped to 1...16).
    public static func spaces(_ count: Int) -> IndentOptions {
        let clamped = max(1, min(16, count))
        return IndentOptions(indentUnit: String(repeating: " ", count: clamped))
    }

    /// Options for one tab per level.
    public static func tabs() -> IndentOptions {
        IndentOptions(indentUnit: "\t")
    }

    /// Per-language defaults: two spaces for TypeScript/TSX, four elsewhere.
    public static func forLanguage(_ language: Language) -> IndentOptions {
        switch language {
        case .typeScript, .tsx: return .spaces(2)
        case .swift, .blood, .rust, .cpp, .c, .python, .java: return .spaces(4)
        }
    }

    public var unit: String { indentUnit }
    public var isTabs: Bool { indentUnit == "\t" }
}

/// The default one-level indent string for `language`.
public func defaultIndentUnit(_ language: Language) -> String {
    switch language {
    case .typeScript, .tsx: return "  "
    case .swift, .blood, .rust, .cpp, .c, .python, .java: return "    "
    }
}

private func bytesOf(_ string: String) -> [UInt8] { Array(string.utf8) }

private func sliceString(_ bytes: [UInt8], _ range: Range<Int>) -> String {
    let lower = max(0, min(range.lowerBound, bytes.count))
    let upper = max(lower, min(range.upperBound, bytes.count))
    return String(decoding: bytes[lower..<upper], as: UTF8.self)
}

/// Snaps `offset` down to a UTF-8 char boundary.
private func snap(_ bytes: [UInt8], _ offset: Int) -> Int {
    var offset = max(0, min(offset, bytes.count))
    while offset > 0 && offset < bytes.count && (bytes[offset] & 0xC0) == 0x80 {
        offset -= 1
    }
    if offset == bytes.count {
        // End is always a boundary; if offset was clamped it is fine.
    }
    return offset
}

private func lineStartOf(_ bytes: [UInt8], _ offset: Int) -> Int {
    let clamped = max(0, min(offset, bytes.count))
    var index = clamped
    while index > 0 {
        if bytes[index - 1] == 0x0A { return index }
        index -= 1
    }
    return 0
}

private func lineEndOf(_ bytes: [UInt8], _ offset: Int) -> Int {
    let start = max(0, min(offset, bytes.count))
    var index = start
    while index < bytes.count {
        if bytes[index] == 0x0A { return index }
        index += 1
    }
    return bytes.count
}

/// Leading spaces/tabs of `line` (a `\r` from CRLF is not indent).
private func leadingWhitespace(_ line: String) -> String {
    let bytes = bytesOf(line)
    var end = 0
    while end < bytes.count && (bytes[end] == 0x20 || bytes[end] == 0x09) {
        end += 1
    }
    return String(decoding: bytes[0..<end], as: UTF8.self)
}

private func trimIsEmpty(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
    sliceString(bytes, range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// The previous line above `lineStart` that contains non-whitespace.
private func previousNonblankLine(_ bytes: [UInt8], _ lineStart: Int) -> (String, Int)? {
    if lineStart <= 0 { return nil }
    var end = min(lineStart - 1, bytes.count)
    while true {
        let start = lineStartOf(bytes, end)
        if start < end && !trimIsEmpty(bytes, start..<end) {
            return (sliceString(bytes, start..<end), start)
        }
        if start == 0 { return nil }
        end = start - 1
    }
}

/// First identifier-ish word of `text` (`else`, `elif`, ...).
private func firstWord(_ text: String) -> String {
    let bytes = bytesOf(text)
    var end = 0
    for byte in bytes {
        if isAsciiAlnum(byte) || byte == UInt8(ascii: "_") {
            end += 1
        } else {
            break
        }
    }
    return String(decoding: bytes[0..<end], as: UTF8.self)
}

private func isPythonDedentWord(_ word: String) -> Bool {
    ["else", "elif", "except", "finally"].contains(word)
}

private func levelForBase(_ base: String, _ unit: String, _ spaceFallback: String) -> String {
    let baseBytes = bytesOf(base)
    if !base.isEmpty && baseBytes.allSatisfy({ $0 == 0x09 }) {
        return "\t"
    }
    if unit == "\t" && !base.isEmpty && baseBytes.allSatisfy({ $0 == 0x20 }) {
        return spaceFallback
    }
    return unit
}

private func spaceLevelFallback(
    _ source: [UInt8],
    _ prevText: String,
    _ prevLineStart: Int,
    _ language: Language
) -> String {
    let base = leadingWhitespace(prevText)
    if let (aboveText, _) = previousNonblankLine(source, prevLineStart) {
        let above = leadingWhitespace(aboveText)
        let baseBytes = bytesOf(base)
        let aboveBytes = bytesOf(above)
        if !base.isEmpty
            && baseBytes.allSatisfy({ $0 == 0x20 })
            && aboveBytes.allSatisfy({ $0 == 0x20 })
            && baseBytes.count > aboveBytes.count
            && baseBytes.starts(with: aboveBytes)
        {
            return String(decoding: baseBytes[aboveBytes.count...], as: UTF8.self)
        }
    }
    return defaultIndentUnit(language)
}

private func inferSourceLevel(_ source: [UInt8], _ unit: String) -> String {
    var minSpace: Int?
    var lineStart = 0
    while lineStart <= source.count {
        var lineEnd = lineStart
        while lineEnd < source.count && source[lineEnd] != 0x0A {
            lineEnd += 1
        }
        let lineBytes = Array(source[lineStart..<lineEnd])
        let line = String(decoding: lineBytes, as: UTF8.self)
        if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let indentBytes = bytesOf(leadingWhitespace(line))
            if !indentBytes.isEmpty {
                if indentBytes.allSatisfy({ $0 == 0x09 }) {
                    if minSpace == nil { return "\t" }
                } else if indentBytes.allSatisfy({ $0 == 0x20 }) {
                    minSpace = min(minSpace ?? indentBytes.count, indentBytes.count)
                }
            }
        }
        if lineEnd >= source.count { break }
        lineStart = lineEnd + 1
    }
    if unit == "\t", let width = minSpace {
        return String(repeating: " ", count: width)
    }
    return unit
}

private func adjustIndent(_ base: String, _ unit: String, _ delta: Int) -> String {
    var out = base
    if delta > 0 {
        for _ in 0..<delta { out += unit }
    } else if delta < 0 {
        for _ in 0..<(-delta) { out = removeOneLevel(out, unit) }
    }
    return out
}

private func removeOneLevel(_ indent: String, _ unit: String) -> String {
    if !unit.isEmpty && indent.hasSuffix(unit) {
        return String(indent.dropLast(unit.count))
    }
    var chars = Array(indent)
    let unitBytes = bytesOf(unit)
    let spacesToStrip: Int
    if !unit.isEmpty && unitBytes.allSatisfy({ $0 == 0x20 }) {
        spacesToStrip = unitBytes.count
    } else {
        spacesToStrip = 1
    }
    var stripped = 0
    while stripped < spacesToStrip {
        guard let last = chars.last else { break }
        if last == " " {
            chars.removeLast()
            stripped += 1
        } else if last == "\t" {
            chars.removeLast()
            break
        } else {
            break
        }
    }
    return String(chars)
}

private func lastSignificantChar(_ fragment: String, _ language: Language) -> Character? {
    lastTwoSignificantChars(fragment, language).1
}

private func endsWithArrow(_ fragment: String, _ language: Language) -> Bool {
    let pair = lastTwoSignificantChars(fragment, language)
    return pair.0 == "-" && pair.1 == ">"
}

/// The last two significant (non-whitespace, outside strings/comments)
/// characters of one line fragment, oldest first.
private func lastTwoSignificantChars(
    _ fragment: String,
    _ language: Language
) -> (Character?, Character?) {
    let bytes = bytesOf(fragment)
    let python = language == .python
    var last: Character?
    var secondLast: Character?
    var i = 0
    while i < bytes.count {
        let b = bytes[i]
        if python && b == UInt8(ascii: "#") {
            break
        }
        if !python && b == UInt8(ascii: "/") && i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "/") {
            break
        }
        if !python && b == UInt8(ascii: "/") && i + 1 < bytes.count && bytes[i + 1] == UInt8(ascii: "*") {
            var j = i + 2
            while j + 1 < bytes.count && !(bytes[j] == UInt8(ascii: "*") && bytes[j + 1] == UInt8(ascii: "/")) {
                j += 1
            }
            i = min(j + 2, bytes.count)
            continue
        }
        let quote: UInt8?
        if b == UInt8(ascii: "\"") || b == UInt8(ascii: "'") || (!python && b == UInt8(ascii: "`")) {
            quote = b
        } else {
            quote = nil
        }
        if let quote {
            var j = i + 1
            while j < bytes.count {
                let c = bytes[j]
                if c == UInt8(ascii: "\\") {
                    j += 2
                } else if c == quote {
                    j += 1
                    break
                } else if c == 0x0A {
                    break
                } else {
                    j += 1
                }
            }
            secondLast = last
            last = Character(UnicodeScalar(quote))
            i = min(j, bytes.count)
            continue
        }
        if !isAsciiWhitespace(b) && b != 0x0D {
            if b >= 0x80 {
                let rest = String(decoding: bytes[i...], as: UTF8.self)
                if let c = rest.first {
                    secondLast = last
                    last = c
                    i += c.utf8.count
                } else {
                    i += 1
                }
            } else {
                secondLast = last
                last = Character(UnicodeScalar(b))
                i += 1
            }
        } else {
            i += 1
        }
    }
    return (secondLast, last)
}

/// Whether `offset` in `source` lies inside a Java text block (`""" ... """`).
private func insideJavaTextBlock(_ source: [UInt8], _ offset: Int) -> Bool {
    enum State {
        case code, lineComment, blockComment, str, chr, textBlock
    }
    func at(_ i: Int, _ j: Int) -> UInt8? {
        let index = i + j
        return source.indices.contains(index) ? source[index] : nil
    }
    func tripleAt(_ i: Int) -> Bool {
        at(i, 1) == UInt8(ascii: "\"") && at(i, 2) == UInt8(ascii: "\"")
    }
    let end = max(0, min(offset, source.count))
    var state = State.code
    var i = 0
    while i < end {
        switch state {
        case .code:
            switch source[i] {
            case UInt8(ascii: "/") where at(i, 1) == UInt8(ascii: "/"):
                state = .lineComment
                i += 2
            case UInt8(ascii: "/") where at(i, 1) == UInt8(ascii: "*"):
                state = .blockComment
                i += 2
            case UInt8(ascii: "\"") where tripleAt(i):
                state = .textBlock
                i += 3
            case UInt8(ascii: "\""):
                state = .str
                i += 1
            case UInt8(ascii: "'"):
                state = .chr
                i += 1
            default:
                i += 1
            }
        case .lineComment:
            if source[i] == 0x0A { state = .code }
            i += 1
        case .blockComment:
            if source[i] == UInt8(ascii: "*") && at(i, 1) == UInt8(ascii: "/") {
                state = .code
                i += 2
            } else {
                i += 1
            }
        case .str, .chr:
            let quote: UInt8 = state == .str ? UInt8(ascii: "\"") : UInt8(ascii: "'")
            switch source[i] {
            case UInt8(ascii: "\\"):
                i += 2
            case 0x0A:
                state = .code
                i += 1
            case quote:
                state = .code
                i += 1
            default:
                i += 1
            }
        case .textBlock:
            if source[i] == UInt8(ascii: "\\") {
                i += 2
            } else if source[i] == UInt8(ascii: "\"") && tripleAt(i) {
                state = .code
                i += 3
            } else {
                i += 1
            }
        }
    }
    return state == .textBlock
}

/// Suggests the indentation to insert after a newline at `offset`.
public func suggestIndent(
    source: String,
    byteOffset: Int,
    language: Language,
    options: IndentOptions
) -> String {
    let bytes = bytesOf(source)
    let offset = snap(bytes, min(max(0, byteOffset), bytes.count))
    let lineStart = lineStartOf(bytes, offset)
    let fragment = sliceString(bytes, lineStart..<offset)
    let remainder = sliceString(bytes, offset..<lineEndOf(bytes, offset))

    let prevText: String
    let prevLineStart: Int
    if fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        guard let (text, start) = previousNonblankLine(bytes, lineStart) else { return "" }
        prevText = text
        prevLineStart = start
    } else {
        prevText = fragment
        prevLineStart = lineStart
    }

    let base = leadingWhitespace(prevText)
    if language == .java && insideJavaTextBlock(bytes, offset) {
        return base
    }

    var delta = 0
    let last = lastSignificantChar(prevText, language)
    if let last, let b = last.asciiValue, BracketKind.fromOpen(b) != nil {
        delta += 1
    }
    if language == .java && endsWithArrow(prevText, language) {
        delta += 1
    }
    if language == .python {
        let index = BracketIndex.buildPrefix(bytes, language, offset)
        let depthBeforePrev = index.depthBefore(prevLineStart)
        let depthNow = index.depthBefore(offset)
        let balanced = depthBeforePrev == depthNow
        if balanced && last == ":" { delta += 1 }
        if balanced && last == "\\" { delta += 1 }
        let trimmedRemainder = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPythonDedentWord(firstWord(trimmedRemainder)) {
            delta -= 1
        }
    }

    let remBytes = bytesOf(remainder)
    var remIndex = 0
    while remIndex < remBytes.count,
        remBytes[remIndex] == 0x20 || remBytes[remIndex] == 0x09 || remBytes[remIndex] == 0x0D
    {
        remIndex += 1
    }
    if remIndex < remBytes.count, BracketKind.fromClose(remBytes[remIndex]) != nil {
        delta -= 1
    }

    let level = levelForBase(
        base,
        options.unit,
        spaceLevelFallback(bytes, prevText, prevLineStart, language)
    )
    return adjustIndent(base, level, delta)
}

/// The correct indentation for the line containing `lineOffset`.
public func lineIndent(
    source: String,
    lineOffset: Int,
    language: Language,
    options: IndentOptions
) -> String {
    let bytes = bytesOf(source)
    let offset = snap(bytes, min(max(0, lineOffset), bytes.count))
    let start = lineStartOf(bytes, offset)
    let end = lineEndOf(bytes, offset)
    let line = sliceString(bytes, start..<end)
    let lineBytes = bytesOf(line)
    var trimIndex = 0
    while trimIndex < lineBytes.count,
        lineBytes[trimIndex] == 0x20 || lineBytes[trimIndex] == 0x09 || lineBytes[trimIndex] == 0x0D
    {
        trimIndex += 1
    }
    let trimmedStart = sliceString(lineBytes, trimIndex..<lineBytes.count)
    if trimmedStart.isEmpty {
        return leadingWhitespace(line)
    }
    let firstByte = start + trimIndex
    let firstChar = trimmedStart.first ?? "\0"

    if language == .java && insideJavaTextBlock(bytes, firstByte) {
        return leadingWhitespace(line)
    }

    if language == .python {
        guard let (prevText, prevStart) = previousNonblankLine(bytes, start) else {
            return ""
        }
        var delta = 0
        let index = BracketIndex.buildPrefix(bytes, language, end)
        let balanced = index.depthBefore(prevStart) == index.depthBefore(start)
        let last = lastSignificantChar(prevText, language)
        if balanced && (last == ":" || last == "\\") {
            delta += 1
        }
        if isPythonDedentWord(firstWord(trimmedStart)) {
            delta -= 1
        }
        let base = leadingWhitespace(prevText)
        let level = levelForBase(
            base,
            options.unit,
            spaceLevelFallback(bytes, prevText, prevStart, language)
        )
        return adjustIndent(base, level, delta)
    }

    let index = BracketIndex.buildPrefix(bytes, language, firstByte + 1)
    var depth = index.depthBefore(firstByte)
    if let ascii = firstChar.asciiValue, BracketKind.fromClose(ascii) != nil {
        depth -= 1
    }
    if language == .java,
        let (prev, _) = previousNonblankLine(bytes, start),
        endsWithArrow(prev, language)
    {
        depth += 1
    }
    let unit = inferSourceLevel(bytes, options.unit)
    if depth <= 0 { return "" }
    return String(repeating: unit, count: depth)
}

/// Tree-sitter-driven newline indent: one unit past the opening line of the
/// innermost fold enclosing `offset`, falling back to `suggestIndent`.
public func suggestIndentWithTree(
    folder: Folder,
    tree: SyntaxTree,
    source: [UInt8],
    offset: Int,
    language: Language,
    options: IndentOptions
) -> String {
    guard let text = String(bytes: source, encoding: .utf8) else {
        return ""
    }
    let bytes = bytesOf(text)
    let offset = snap(bytes, min(max(0, offset), bytes.count))
    if language == .java {
        let lineStart = lineStartOf(bytes, offset)
        let prevEndsArrow = previousNonblankLine(bytes, lineStart)
            .map { endsWithArrow($0.0, language) } ?? false
        if insideJavaTextBlock(bytes, offset) || prevEndsArrow {
            return suggestIndent(source: text, byteOffset: offset, language: language, options: options)
        }
    }
    var cursorRow = 0
    if offset > 0 {
        for i in 0..<offset where bytes[i] == 0x0A {
            cursorRow += 1
        }
    }
    let folds = folder.foldRanges(tree, source)
    var enclosing: FoldRange?
    for fold in folds where fold.startByte < offset && offset <= fold.endByte && fold.startRow < cursorRow {
        if let current = enclosing {
            if fold.startByte >= current.startByte {
                enclosing = fold
            }
        } else {
            enclosing = fold
        }
    }
    guard let fold = enclosing else {
        return suggestIndent(source: text, byteOffset: offset, language: language, options: options)
    }
    let foldStart = min(fold.startByte, bytes.count)
    let foldLineStart = lineStartOf(bytes, foldStart)
    let foldLineEnd = lineEndOf(bytes, foldStart)
    let foldLine = sliceString(bytes, foldLineStart..<foldLineEnd)
    let base = leadingWhitespace(foldLine)
    let remainder = sliceString(bytes, offset..<lineEndOf(bytes, offset))
    let remBytes = bytesOf(remainder)
    var remIndex = 0
    while remIndex < remBytes.count,
        remBytes[remIndex] == 0x20 || remBytes[remIndex] == 0x09 || remBytes[remIndex] == 0x0D
    {
        remIndex += 1
    }
    let closerFirst = remIndex < remBytes.count && BracketKind.fromClose(remBytes[remIndex]) != nil
    let level = levelForBase(base, options.unit, defaultIndentUnit(language))
    return closerFirst
        ? adjustIndent(base, level, 0)
        : adjustIndent(base, level, 1)
}

private func isDigitIndent(_ byte: UInt8) -> Bool {
    byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
}

private func isAsciiAlnum(_ byte: UInt8) -> Bool {
    isDigitIndent(byte)
        || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
        || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
}

private func isAsciiWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
}
