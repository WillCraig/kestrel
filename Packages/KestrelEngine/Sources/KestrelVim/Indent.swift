// Language-aware newline indent (core/crates/vim/src/state.rs
// suggested_newline_indent and core/crates/vim/src/plugins.rs
// indent_width_for_path) plus the additive indent-provider hook.
import Foundation

public struct VimIndentContext: Equatable, Sendable {
    /// Whole buffer text when the provider is consulted.
    public var text: String
    /// Character (Unicode scalar) offset of the break/reindent anchor.
    public var offset: Int
    /// 0-based line index containing `offset`.
    public var line: Int
    /// Column (character offset) of `offset` within its line.
    public var column: Int
    /// Text on the current line before `offset`.
    public var linePrefix: String
    /// Text on the current line at/after `offset`.
    public var lineSuffix: String
    /// Buffer filename, when known.
    public var filename: String?
    /// Current shiftwidth.
    public var shiftwidth: Int
    /// False for newline entry (`o`/`O`/Insert `<CR>`), true when the
    /// `=` / visual `=` operator asks for a line's target indent.
    public var isEqualReindent: Bool

    public init(
        text: String, offset: Int, line: Int, column: Int,
        linePrefix: String, lineSuffix: String, filename: String?,
        shiftwidth: Int, isEqualReindent: Bool
    ) {
        self.text = text
        self.offset = offset
        self.line = line
        self.column = column
        self.linePrefix = linePrefix
        self.lineSuffix = lineSuffix
        self.filename = filename
        self.shiftwidth = shiftwidth
        self.isEqualReindent = isEqualReindent
    }
}

public typealias VimIndentProvider = (VimIndentContext) -> String?

enum VimIndentLanguage: Equatable {
    case java
    case python
    case other
}

func vimIndentWidthForPath(_ path: String) -> Int? {
    let fileName = path.split(separator: "/").last.map(String.init) ?? path
    guard let dot = fileName.lastIndex(of: ".") else { return nil }
    let ext = String(fileName[fileName.index(after: dot)...]).lowercased()
    if ext.isEmpty || ext.count > 8 || ext.contains("/") { return nil }
    switch ext {
    case "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs":
        return 2
    case "swift", "blood", "rs", "c", "h", "cpp", "cxx", "cc", "c++", "hpp", "hh", "hxx",
        "py", "pyi", "java", "gradle", "kts", "kt", "scala":
        return 4
    default:
        return nil
    }
}

func vimLanguageForPath(_ path: String) -> VimIndentLanguage? {
    let fileName = path.split(separator: "/").last.map(String.init) ?? path
    guard let dot = fileName.lastIndex(of: ".") else { return nil }
    let ext = String(fileName[fileName.index(after: dot)...]).lowercased()
    switch ext {
    case "java", "gradle", "kts", "kt", "scala":
        return .java
    case "py", "pyi":
        return .python
    case "swift", "blood", "rs", "c", "h", "cpp", "cxx", "cc", "c++", "hpp", "hh", "hxx",
        "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs":
        return .other
    default:
        return nil
    }
}

func isBlankScalar(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" }

func leadingWhitespace(_ chars: VChars) -> VChars {
    var out: VChars = []
    for c in chars {
        if isBlankScalar(c) { out.append(c) } else { break }
    }
    return out
}

/// Last two significant (non-whitespace, outside comments) chars of a
/// line fragment, oldest first. Mirrors KestrelSyntax's
/// `lastTwoSignificantChars` for the comment syntaxes used here.
private func lastTwoSignificant(_ chars: VChars, _ language: VimIndentLanguage) -> (
    Unicode.Scalar?, Unicode.Scalar?
) {
    var last: Unicode.Scalar?
    var second: Unicode.Scalar?
    let python = language == .python
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if python && c == "#" { break }
        if !python && c == "/" && i + 1 < chars.count && chars[i + 1] == "/" { break }
        if !python && c == "/" && i + 1 < chars.count && chars[i + 1] == "*" {
            var j = i + 2
            while j + 1 < chars.count && !(chars[j] == "*" && chars[j + 1] == "/") { j += 1 }
            i = min(chars.count, j + 2)
            continue
        }
        if c == "\"" || c == "'" {
            let quote = c
            i += 1
            while i < chars.count {
                if chars[i] == "\\" && i + 1 < chars.count {
                    i += 2
                    continue
                }
                if chars[i] == quote {
                    i += 1
                    break
                }
                i += 1
            }
            continue
        }
        if !isBlankScalar(c) && c != "\r" {
            second = last
            last = c
        }
        i += 1
    }
    return (second, last)
}

private func lastSignificantChar(_ chars: VChars, _ language: VimIndentLanguage) -> Unicode.Scalar?
{
    lastTwoSignificant(chars, language).1
}

private func endsWithArrow(_ chars: VChars, _ language: VimIndentLanguage) -> Bool {
    let pair = lastTwoSignificant(chars, language)
    return pair.0 == "-" && pair.1 == ">"
}

private func firstWord(_ chars: VChars) -> String {
    var out = ""
    for c in chars {
        if c == " " || c == "\t" || c == "\r" || c == "\n" { break }
        out.append(Character(c))
    }
    return out
}

private func isPythonDedentWord(_ word: String) -> Bool {
    ["else", "elif", "except", "finally"].contains(word)
}

private func removeOneLevel(_ indent: VChars, _ unit: VChars) -> VChars {
    if !unit.isEmpty && indent.count >= unit.count && Array(indent.suffix(unit.count)) == unit {
        return Array(indent.dropLast(unit.count))
    }
    var chars = indent
    let spacesToStrip: Int
    if !unit.isEmpty && unit.allSatisfy({ $0 == " " }) {
        spacesToStrip = unit.count
    } else {
        spacesToStrip = 1
    }
    var stripped = 0
    while stripped < spacesToStrip, let last = chars.last {
        if last == " " {
            chars.removeLast()
            stripped += 1
        } else if last == "\t" {
            chars.removeLast()
            stripped += 1
        } else {
            break
        }
    }
    return chars
}

private func inferSourceLevel(_ chars: VChars, _ unit: VChars) -> VChars {
    var minSpace: Int?
    var lineStart = 0
    while lineStart <= chars.count {
        var lineEnd = lineStart
        while lineEnd < chars.count && chars[lineEnd] != "\n" { lineEnd += 1 }
        let line = Array(chars[lineStart..<lineEnd])
        if line.contains(where: { !isBlankScalar($0) && $0 != "\r" }) {
            let indent = leadingWhitespace(line)
            if !indent.isEmpty {
                if indent.allSatisfy({ $0 == "\t" }) {
                    if minSpace == nil { return ["\t"] }
                } else if indent.allSatisfy({ $0 == " " }) {
                    minSpace = min(minSpace ?? indent.count, indent.count)
                }
            }
        }
        if lineEnd >= chars.count { break }
        lineStart = lineEnd + 1
    }
    if unit == ["\t"], let width = minSpace {
        return Array(repeating: " ", count: width)
    }
    return unit
}

private func previousNonblankLine(_ chars: VChars, _ before: Int) -> (VChars, Int)? {
    guard before > 0 else { return nil }
    var end = before - 1
    if end > 0 && chars[end] == "\n" { end -= 1 }
    while true {
        var start = end
        while start > 0 && chars[start - 1] != "\n" { start -= 1 }
        let line = Array(chars[start..<end])
        if line.contains(where: { !isBlankScalar($0) && $0 != "\r" }) {
            return (line, start)
        }
        if start == 0 { return nil }
        end = start - 1
    }
}

func vimSuggestIndent(
    text: VChars, at offsetIn: Int, language: VimIndentLanguage,
    shiftwidth: Int
) -> VChars {
    let offset = min(max(0, offsetIn), text.count)
    let ls = lineStart(text, offset)
    let le = lineEnd(text, offset)
    let fragment = Array(text[ls..<offset])
    let remainder = Array(text[offset..<le])
    let whitespace = CharacterSet.whitespacesAndNewlines
    let fragmentTrim = charsToString(fragment).trimmingCharacters(in: whitespace)
    let prevText: VChars
    let prevStart: Int
    if fragmentTrim.isEmpty {
        guard let (p, s) = previousNonblankLine(text, ls) else { return [] }
        prevText = p
        prevStart = s
    } else {
        prevText = fragment
        prevStart = ls
    }
    let base = leadingWhitespace(prevText)
    var delta = 0
    let last = lastSignificantChar(prevText, language)
    if let last, last == "(" || last == "[" || last == "{" { delta += 1 }
    if language == .java && endsWithArrow(prevText, language) { delta += 1 }
    if language == .python {
        if last == ":" { delta += 1 }
        if last == "\\" { delta += 1 }
        let remTrim = remainder.drop(while: { isBlankScalar($0) || $0 == "\r" })
        if isPythonDedentWord(firstWord(Array(remTrim))) { delta -= 1 }
    }
    let remTrim = remainder.drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" })
    if let next = remTrim.first, next == ")" || next == "]" || next == "}" { delta -= 1 }
    let unit =
        base.isEmpty || base.allSatisfy({ $0 == " " })
        ? Array(repeating: " ", count: max(1, shiftwidth))
        : Array(
            base.allSatisfy({ $0 == "\t" })
                ? ["\t"] : base.prefix(while: { $0 == " " || $0 == "\t" }))
    let sourceUnit = inferSourceLevel(text, unit)
    var out = base
    if delta > 0 {
        for _ in 0..<delta { out.append(contentsOf: sourceUnit) }
    } else if delta < 0 {
        for _ in 0..<(-delta) { out = removeOneLevel(out, sourceUnit) }
    }
    _ = prevStart
    return out
}
