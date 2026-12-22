// Port of core/crates/vim/src/search.rs (state machine + Vim-regex
// translation over Foundation's ICU regex for the Swift port).
import Foundation

public struct SearchOptions: Equatable, Sendable {
    public var ignorecase: Bool
    public var smartcase: Bool
    public var wrapscan: Bool
    public var hlsearch: Bool
    public var incsearch: Bool

    public init(ignorecase: Bool = false, smartcase: Bool = false, wrapscan: Bool = true,
                hlsearch: Bool = false, incsearch: Bool = false) {
        self.ignorecase = ignorecase
        self.smartcase = smartcase
        self.wrapscan = wrapscan
        self.hlsearch = hlsearch
        self.incsearch = incsearch
    }
}

public enum SearchDirection: Equatable, Sendable {
    case forward
    case backward
    public var opposite: SearchDirection { self == .forward ? .backward : .forward }
}

public enum CaseSensitivity: Equatable, Sendable {
    case insensitive
    case sensitive
}

public func caseSensitivity(_ pattern: String, _ options: SearchOptions) -> CaseSensitivity {
    if !options.ignorecase { return .sensitive }
    if options.smartcase && pattern.unicodeScalars.contains(where: { CharacterSet.uppercaseLetters.contains($0) }) {
        return .sensitive
    }
    return .insensitive
}

enum MagicMode { case magic, veryMagic, noMagic, veryNoMagic }

struct VimRegexTranslator {
    let chars: [Unicode.Scalar]
    var pos = 0
    var out = ""
    var mode: MagicMode = .magic
    var atStart = true
    var zsOpen = false

    var peek: Unicode.Scalar? { pos < chars.count ? chars[pos] : nil }

    mutating func bump() -> Unicode.Scalar? {
        guard pos < chars.count else { return nil }
        let c = chars[pos]
        pos += 1
        return c
    }

    static func pushEscapedLiteral(_ out: inout String, _ c: Unicode.Scalar) {
        if !isAlphanumericScalar(c) && c != " " && c != "\n" && c != "\t" && c != "\r" {
            out.append("\\")
        }
        out.append(Character(c))
    }

    mutating func run() throws -> String {
        while let c = peek {
            if c == "\\" {
                pos += 1
                try escape()
            } else if c == "[" && mode != .veryNoMagic {
                try charClass()
            } else {
                pos += 1
                try bare(c)
            }
        }
        if zsOpen {
            out += ")"
            zsOpen = false
        }
        return out
    }

    mutating func escape() throws {
        guard let c = bump() else { throw VimError.message("trailing backslash in pattern") }
        switch c {
        case "v": mode = .veryMagic
        case "V": mode = .veryNoMagic
        case "m": mode = .magic
        case "M": mode = .noMagic
        case "c":
            out += "(?i)"
            atStart = false
        case "C":
            out += "(?-i)"
            atStart = false
        case "d", "D", "s", "S", "w", "W":
            out += "\\\(Character(c))"
            atStart = false
        case "<":
            out += "(?<!\\w)(?=\\w)"
            atStart = false
        case ">":
            out += "(?<=\\w)(?!\\w)"
            atStart = false
        case "n":
            out += "\n"
            atStart = false
        case "t":
            out += "\t"
            atStart = false
        case "r":
            out += "\r"
            atStart = false
        case "e":
            out.append("\u{1b}")
            atStart = false
        case "a":
            out.append("\u{7}")
            atStart = false
        case "f":
            out.append("\u{c}")
            atStart = false
        case "x":
            var hex = ""
            if peek == "{" {
                pos += 1
                while let h = peek {
                    pos += 1
                    if h == "}" { break }
                    hex.append(Character(h))
                }
            } else {
                for _ in 0..<2 {
                    if let h = peek, h.properties.isASCIIHexDigit {
                        hex.append(Character(h))
                        pos += 1
                    } else { break }
                }
            }
            if hex.isEmpty {
                out += "x"
            } else {
                guard let v = UInt32(hex, radix: 16), let sc = Unicode.Scalar(v) else {
                    throw VimError.message("bad \\x escape")
                }
                VimRegexTranslator.pushEscapedLiteral(&out, sc)
            }
            atStart = false
        case "z" where peek == "s":
            pos += 1
            if zsOpen { out += ")" }
            out += "("
            zsOpen = true
            atStart = true
        case "z" where peek == "e":
            pos += 1
            if zsOpen {
                out += ")"
                zsOpen = false
            }
            atStart = false
        case "z":
            VimRegexTranslator.pushEscapedLiteral(&out, "z")
            atStart = false
        case "(" where mode != .veryMagic:
            out += "("
            atStart = true
        case ")" where mode != .veryMagic:
            out += ")"
            atStart = false
        case "|" where mode != .veryMagic:
            out += "|"
            atStart = true
        case "+" where mode != .veryMagic:
            out += "+"
            atStart = false
        case "?", "=":
            if mode != .veryMagic {
                out += "?"
            } else {
                VimRegexTranslator.pushEscapedLiteral(&out, c)
            }
            atStart = false
        case "{" where mode != .veryMagic:
            try bracedQuantifier()
        case "." where mode == .veryNoMagic:
            out += "\\."
            atStart = false
        case "*" where mode == .veryNoMagic:
            out += "\\*"
            atStart = false
        case "[" where mode == .veryNoMagic:
            pos -= 1
            try charClass()
        case "%" where peek == "(":
            pos += 1
            out += "(?:"
            atStart = true
        case "%" where peek == "[":
            pos += 1
            var opts: [String] = []
            var cur = ""
            while true {
                guard let ch = bump() else { throw VimError.message("unclosed \\%[ in pattern") }
                if ch == "]" {
                    opts.append(cur)
                    break
                }
                cur.append(Character(ch))
                opts.append(cur)
            }
            out += "(?:" + opts.joined(separator: "|") + ")?"
            atStart = false
        case "@":
            throw VimError.message("lookahead/behind is not supported by the regex engine")
        case "1"..."9":
            throw VimError.message("backreference \\\(Character(c)) is not supported")
        default:
            VimRegexTranslator.pushEscapedLiteral(&out, c)
            atStart = false
        }
    }

    mutating func bracedQuantifier() throws {
        var body = "{"
        var seenComma = false
        while true {
            guard let c = bump() else { throw VimError.message("malformed \\{n,m} quantifier") }
            if c.properties.isASCIIHexDigit || (c.value >= 48 && c.value <= 57) {
                body.append(Character(c))
            } else if c == "," && !seenComma {
                body.append(",")
                seenComma = true
            } else if c == "}" {
                body.append("}")
                break
            } else {
                throw VimError.message("malformed \\{n,m} quantifier")
            }
        }
        out += body
        atStart = false
    }

    mutating func charClass() throws {
        pos += 1
        out += "["
        if peek == "^" {
            out += "^"
            pos += 1
        }
        var first = true
        while true {
            guard let c = bump() else { throw VimError.message("unclosed character class in pattern") }
            if c == "]" && !first {
                out += "]"
                break
            }
            if c == "\\" {
                guard let e = bump() else { throw VimError.message("trailing backslash in pattern") }
                switch e {
                case "d", "D", "s", "S", "w", "W":
                    out += "\\\(Character(e))"
                case "n": out += "\n"
                case "t": out += "\t"
                case "r": out += "\r"
                default:
                    if e.properties.generalCategory == .mathSymbol || e.properties.isASCIIHexDigit == false && !isAlphanumericScalar(e) {
                        out += "\\\(Character(e))"
                    } else {
                        out.append(Character(e))
                    }
                }
            } else {
                out.append(Character(c))
            }
            first = false
        }
        atStart = false
    }

    mutating func bare(_ c: Unicode.Scalar) throws {
        switch mode {
        case .magic, .noMagic:
            switch c {
            case "." where mode == .magic:
                out += "."
                atStart = false
            case "*":
                out += "*"
                atStart = false
            case "^":
                if atStart { out += "^" } else { VimRegexTranslator.pushEscapedLiteral(&out, "^") }
                atStart = false
            case "$":
                out += "$"
                atStart = false
            case "(", ")", "|", "+", "?", "{", "}":
                VimRegexTranslator.pushEscapedLiteral(&out, c)
                atStart = false
            default:
                VimRegexTranslator.pushEscapedLiteral(&out, c)
                atStart = false
            }
        case .veryMagic:
            switch c {
            case "(":
                out += "("
                atStart = true
            case ")":
                out += ")"
                atStart = false
            case "|":
                out += "|"
                atStart = true
            case "+", "?", "*", "{", "}":
                out.append(Character(c))
                atStart = false
            case ".":
                out += "."
                atStart = false
            case "^":
                if atStart { out += "^" } else { VimRegexTranslator.pushEscapedLiteral(&out, "^") }
                atStart = false
            case "$":
                out += "$"
                atStart = false
            default:
                VimRegexTranslator.pushEscapedLiteral(&out, c)
                atStart = false
            }
        case .veryNoMagic:
            VimRegexTranslator.pushEscapedLiteral(&out, c)
            atStart = false
        }
    }
}

extension Unicode.Scalar {
    var isASCIIHexDigit: Bool {
        (value >= 48 && value <= 57) || (value >= 65 && value <= 70) || (value >= 97 && value <= 102)
    }
}

public func translateVimRegex(_ pattern: String, options: SearchOptions) throws -> String {
    try translateWithCase(pattern, caseSensitivity(pattern, options))
}

public func translateWithCase(_ pattern: String, _ caseSensitivity: CaseSensitivity) throws -> String {
    var prefix = "(?m)"
    if caseSensitivity == .insensitive { prefix += "(?i)" }
    var tr = VimRegexTranslator(chars: Array(pattern.unicodeScalars), out: prefix)
    return try tr.run()
}

func compileVimRegex(_ pattern: String, _ options: SearchOptions) throws -> NSRegularExpression {
    try compileWithCase(pattern, caseSensitivity(pattern, options))
}

func compileWithCase(_ pattern: String, _ cs: CaseSensitivity) throws -> NSRegularExpression {
    let translated = try translateWithCase(pattern, cs)
    do {
        return try NSRegularExpression(pattern: translated, options: [.anchorsMatchLines])
    } catch {
        throw VimError.message("invalid pattern \(pattern): \(error.localizedDescription)")
    }
}

/// String-level match helper converting NSRange (UTF-16) to scalar offsets.
struct RegexMatch {
    var start: Int
    var end: Int
}

func regexFirstMatch(_ re: NSRegularExpression, _ text: String, fromUTF16: Int) -> RegexMatch? {
    let ns = text as NSString
    let range = NSRange(location: min(max(0, fromUTF16), ns.length), length: max(0, ns.length - min(max(0, fromUTF16), ns.length)))
    guard let m = re.firstMatch(in: text, options: [], range: range) else { return nil }
    return RegexMatch(start: scalarOffset(forUTF16: m.range.location, in: text),
                      end: scalarOffset(forUTF16: NSMaxRange(m.range), in: text))
}

func allMatchesInString(_ re: NSRegularExpression, _ text: String) -> [RegexMatch] {
    let ns = text as NSString
    let matches = re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
    return matches.map { m in
        let r: NSRange
        if m.numberOfRanges > 1 && m.range(at: 1).location != NSNotFound {
            r = m.range(at: 1)
        } else {
            r = m.range
        }
        return RegexMatch(start: scalarOffset(forUTF16: r.location, in: text),
                          end: scalarOffset(forUTF16: NSMaxRange(r), in: text))
    }
}

public final class SearchState {
    public private(set) var pattern = ""
    public private(set) var direction: SearchDirection = .forward
    private var highlight = false
    public private(set) var history: [String] = []
    public private(set) var options: SearchOptions

    public init(options: SearchOptions = SearchOptions()) {
        self.options = options
    }

    public func setOptions(_ options: SearchOptions) { self.options = options }
    public func highlightActive() -> Bool { highlight && options.hlsearch }
    public func clearHighlight() { highlight = false }

    public func setPattern(_ pattern: String, _ direction: SearchDirection) throws {
        _ = try compileVimRegex(pattern, options)
        self.pattern = pattern
        self.direction = direction
        highlight = true
        if !pattern.isEmpty && history.last != pattern {
            history.append(pattern)
            if history.count > 100 { history.removeFirst() }
        }
    }

    public func setWordPattern(_ pattern: String, _ direction: SearchDirection) {
        self.pattern = pattern
        self.direction = direction
        highlight = true
    }

    public func next(_ chars: VChars, _ from: Int, _ count: Int) -> (Int, Int)? {
        nextDir(chars, from, direction, count)
    }

    public func next(_ text: String, _ from: Int, _ count: Int) -> (Int, Int)? {
        next(toChars(text), from, count)
    }

    public func nextDir(_ chars: VChars, _ from: Int, _ dir: SearchDirection, _ count: Int) -> (Int, Int)? {
        if pattern.isEmpty { return nil }
        guard let re = try? compileVimRegex(pattern, options) else { return nil }
        var cur = from
        var found: (Int, Int)?
        for _ in 0..<max(1, min(count, 100_000)) {
            guard let m = findOnce(chars, re, cur, dir, options.wrapscan, false) else { return nil }
            cur = m.0
            found = m
        }
        return found
    }

    public func nextDir(_ text: String, _ from: Int, _ dir: SearchDirection, _ count: Int) -> (Int, Int)? {
        nextDir(toChars(text), from, dir, count)
    }

    public func incsearchMatch(_ chars: VChars, _ origin: Int, _ pattern: String, _ dir: SearchDirection) -> (Int, Int)? {
        if pattern.isEmpty { return nil }
        guard let re = try? compileVimRegex(pattern, options) else { return nil }
        return findOnce(chars, re, origin, dir, options.wrapscan, true)
    }

    public func incsearchMatch(_ text: String, _ origin: Int, _ pattern: String, _ dir: SearchDirection) -> (Int, Int)? {
        incsearchMatch(toChars(text), origin, pattern, dir)
    }

    public func allMatches(_ chars: VChars) -> [(Int, Int)] {
        let text = charsToString(chars)
        guard let re = try? compileVimRegex(pattern, options) else { return [] }
        let matches = allMatchesInString(re, text)
        return matches.map { ($0.start, $0.end) }
    }

    public func allMatches(_ text: String) -> [(Int, Int)] {
        allMatches(toChars(text))
    }

    func findOnce(_ chars: VChars, _ re: NSRegularExpression, _ from: Int,
                  _ dir: SearchDirection, _ wrapscan: Bool, _ inclusive: Bool) -> (Int, Int)? {
        let text = charsToString(chars)
        if text.contains("\r\n") && !pattern.contains("\\r") && !pattern.contains("\r") {
            let collapsed = text.replacingOccurrences(of: "\r\n", with: "\n")
            // map scalar offset in original to collapsed
            let fromCollapsed = collapsedOffset(chars, from)
            guard let m = findOnceString(collapsed, re, fromCollapsed, dir, wrapscan, inclusive) else { return nil }
            let map = crlfMap(chars)
            return (map[m.0] ?? m.0, map[m.1] ?? m.1)
        }
        return findOnceString(text, re, from, dir, wrapscan, inclusive)
    }

    private func collapsedOffset(_ chars: VChars, _ from: Int) -> Int {
        var collapsed = 0
        var i = 0
        let end = min(max(0, from), chars.count)
        while i < end {
            if chars[i] == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                i += 1
                continue
            }
            i += 1
            collapsed += 1
        }
        return collapsed
    }

    private func crlfMap(_ chars: VChars) -> [Int: Int] {
        var map: [Int: Int] = [:]
        var collapsed = 0
        var orig = 0
        while orig < chars.count {
            map[collapsed] = orig
            if chars[orig] == "\r" && orig + 1 < chars.count && chars[orig + 1] == "\n" {
                orig += 2
            } else {
                orig += 1
            }
            collapsed += 1
        }
        map[collapsed] = orig
        return map
    }

    private func findOnceString(_ text: String, _ re: NSRegularExpression, _ from: Int,
                                _ dir: SearchDirection, _ wrapscan: Bool, _ inclusive: Bool) -> (Int, Int)? {
        let matches = allMatchesInString(re, text)
        guard !matches.isEmpty else { return nil }
        switch dir {
        case .forward:
            if let m = matches.first(where: { $0.start > from || (inclusive && $0.start == from) }) {
                return (m.start, m.end)
            }
            if wrapscan, let first = matches.first { return (first.start, first.end) }
            return nil
        case .backward:
            if let m = matches.last(where: { $0.start < from || (inclusive && $0.start == from) }) {
                return (m.start, m.end)
            }
            if wrapscan, let last = matches.last { return (last.start, last.end) }
            return nil
        }
    }
}

public func wordAt(_ chars: VChars, _ cursor: Int) -> (Int, Int, String)? {
    if chars.isEmpty { return nil }
    let effective = min(max(0, cursor), chars.count - 1)
    let ch = chars[effective]
    if !isWordChar(ch) { return nil }
    var start = effective
    while start > 0 && isWordChar(chars[start - 1]) { start -= 1 }
    var end = effective + 1
    while end < chars.count && isWordChar(chars[end]) { end += 1 }
    return (start, end, sliceToString(chars, start..<end))
}

public func wordAt(_ text: String, _ cursor: Int) -> (Int, Int, String)? {
    wordAt(toChars(text), cursor)
}

public func wordSearchPattern(_ word: String, _ anchored: Bool) -> String {
    var escaped = ""
    for c in word.unicodeScalars {
        if isAlphanumericScalar(c) || c == "_" {
            escaped.append(Character(c))
        } else {
            escaped.append("\\")
            escaped.append(Character(c))
        }
    }
    return anchored ? "\\<\(escaped)\\>" : escaped
}
