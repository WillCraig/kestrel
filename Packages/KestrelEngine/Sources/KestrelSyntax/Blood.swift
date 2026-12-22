// Blood fallback highlighting (no tree-sitter grammar exists yet).
import Foundation

/// Provisional Blood keywords (declaration/misc). Correct this table when
/// syntax docs land.
private let bloodKeywords: [[UInt8]] = [
    Array("fn".utf8), Array("let".utf8), Array("mut".utf8), Array("const".utf8), Array("var".utf8),
    Array("struct".utf8), Array("enum".utf8), Array("trait".utf8), Array("impl".utf8), Array("pub".utf8),
    Array("mod".utf8), Array("use".utf8), Array("type".utf8), Array("where".utf8), Array("async".utf8),
    Array("await".utf8), Array("move".utf8), Array("ref".utf8), Array("as".utf8), Array("static".utf8),
    Array("self".utf8), Array("super".utf8), Array("crate".utf8),
]

/// Provisional Blood control-flow keywords.
private let bloodControlKeywords: [[UInt8]] = [
    Array("if".utf8), Array("else".utf8), Array("match".utf8), Array("while".utf8), Array("for".utf8),
    Array("return".utf8), Array("break".utf8), Array("continue".utf8), Array("in".utf8),
]

/// Boolean literals.
private let bloodBoolKeywords: [[UInt8]] = [Array("true".utf8), Array("false".utf8)]

/// Lowercase builtin type names common to Rust-family languages.
private let bloodBuiltinTypes: [[UInt8]] = [
    Array("i8".utf8), Array("i16".utf8), Array("i32".utf8), Array("i64".utf8), Array("i128".utf8),
    Array("isize".utf8), Array("u8".utf8), Array("u16".utf8), Array("u32".utf8), Array("u64".utf8),
    Array("u128".utf8), Array("usize".utf8), Array("f32".utf8), Array("f64".utf8), Array("bool".utf8),
    Array("str".utf8), Array("char".utf8),
]

/// Keywords after which an identifier names a type (`struct Foo`, ...).
private let bloodTypeIntroducers: [[UInt8]] = [
    Array("struct".utf8), Array("enum".utf8), Array("trait".utf8), Array("type".utf8),
]

/// Blood fallback lexer/highlighter (module `languages::blood`).
public enum Blood {
    /// Highlights Blood `source` with the fallback lexer.
    public static func highlight(_ source: [UInt8]) -> [HighlightSpan] {
        var lexer = Lexer(source: source)
        lexer.run()
        return lexer.spans
    }
}

private enum Prev {
    case fn
    case typeIntro
    case other
}

private struct Lexer {
    let source: [UInt8]
    var pos = 0
    var spans: [HighlightSpan] = []
    var prevWord: Prev?
    var prevWasDot = false

    init(source: [UInt8]) {
        self.source = source
    }

    func peek(_ offset: Int) -> UInt8? {
        let index = pos + offset
        return source.indices.contains(index) ? source[index] : nil
    }

    mutating func run() {
        while pos < source.count {
            let byte = source[pos]
            switch byte {
            case UInt8(ascii: "/") where peek(1) == UInt8(ascii: "/"):
                lineComment()
            case UInt8(ascii: "/") where peek(1) == UInt8(ascii: "*"):
                blockComment()
            case UInt8(ascii: "\""):
                string()
            case UInt8(ascii: "'"):
                character()
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                number()
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "_"):
                word()
            case UInt8(ascii: "@"):
                attribute()
            case UInt8(ascii: ".") where peek(1).map({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) == true:
                let start = pos
                pos += 1
                numberBody(integerPart: false, start: start)
                spansMark()
            default:
                operatorOrSkip()
            }
        }
    }

    mutating func emit(_ start: Int, _ end: Int, _ scope: Scope) {
        if start >= end { return }
        if var last = spans.last, last.scope == scope, last.endByte == start {
            last.endByte = end
            spans[spans.count - 1] = last
            return
        }
        spans.append(HighlightSpan(startByte: start, endByte: end, scope: scope))
    }

    mutating func spansMark() {
        prevWord = .other
        prevWasDot = false
    }

    mutating func lineComment() {
        let start = pos
        while pos < source.count && source[pos] != 0x0A {
            pos += 1
        }
        emit(start, pos, .comment)
        spansMark()
    }

    mutating func blockComment() {
        let start = pos
        pos += 2
        while pos < source.count {
            if source[pos] == UInt8(ascii: "*") && peek(1) == UInt8(ascii: "/") {
                pos += 2
                break
            }
            pos += 1
        }
        emit(start, pos, .comment)
        spansMark()
    }

    mutating func string() {
        let start = pos
        pos += 1
        var segment = start
        while pos < source.count {
            let byte = source[pos]
            if byte == UInt8(ascii: "\"") {
                pos += 1
                break
            }
            if byte == 0x0A {
                break
            }
            if byte == UInt8(ascii: "\\") {
                let escapeStart = pos
                pos += 1
                if let next = peek(0), next < 0x80 {
                    pos += 1
                }
                emit(segment, escapeStart, .string)
                emit(escapeStart, pos, .stringEscape)
                segment = pos
            } else {
                pos += 1
            }
        }
        emit(segment, pos, .string)
        spansMark()
    }

    mutating func character() {
        let start = pos
        let candidate: Int?
        if peek(1) == UInt8(ascii: "\\") {
            if peek(2) == UInt8(ascii: "u") && peek(3) == UInt8(ascii: "{") {
                var j = start + 4
                while j < source.count && source[j] != UInt8(ascii: "}") && source[j] != 0x0A {
                    j += 1
                }
                let end = j + 1
                candidate = source.indices.contains(end) && source[end] == UInt8(ascii: "'") ? end : nil
            } else if let c = peek(2), c < 0x80, peek(3) == UInt8(ascii: "'") {
                candidate = start + 4
            } else {
                candidate = nil
            }
        } else if let c = peek(1), c < 0x80, c != UInt8(ascii: "'"), peek(2) == UInt8(ascii: "'") {
            candidate = start + 3
        } else {
            candidate = nil
        }
        if let end = candidate {
            emit(start, end, .character)
            pos = end
        } else {
            pos = start + 1
        }
        spansMark()
    }

    mutating func number() {
        let start = pos
        numberBody(integerPart: true, start: start)
        spansMark()
    }

    mutating func numberBody(integerPart: Bool, start: Int) {
        if integerPart && source[pos] == UInt8(ascii: "0"),
            let next = peek(1),
            next == UInt8(ascii: "x") || next == UInt8(ascii: "X")
                || next == UInt8(ascii: "b") || next == UInt8(ascii: "B")
                || next == UInt8(ascii: "o") || next == UInt8(ascii: "O")
        {
            let kind = next >= UInt8(ascii: "A") ? next + 32 : next
            pos += 2
            while pos < source.count {
                let b = source[pos]
                let valid: Bool
                if kind == UInt8(ascii: "x") {
                    valid = isHexDigit(b)
                } else if kind == UInt8(ascii: "b") {
                    valid = b == UInt8(ascii: "0") || b == UInt8(ascii: "1")
                } else {
                    valid = b >= UInt8(ascii: "0") && b <= UInt8(ascii: "7")
                }
                if valid || b == UInt8(ascii: "_") {
                    pos += 1
                } else {
                    break
                }
            }
        } else {
            while pos < source.count
                && (isDigit(source[pos]) || source[pos] == UInt8(ascii: "_"))
            {
                pos += 1
            }
            if peek(0) == UInt8(ascii: "."), let next = peek(1), isDigit(next) {
                pos += 1
                while pos < source.count
                    && (isDigit(source[pos]) || source[pos] == UInt8(ascii: "_"))
                {
                    pos += 1
                }
            }
            if let e = peek(0), e == UInt8(ascii: "e") || e == UInt8(ascii: "E") {
                var j = pos + 1
                if let sign = source.indices.contains(j) ? source[j] : nil,
                    sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-")
                {
                    j += 1
                }
                if source.indices.contains(j), isDigit(source[j]) {
                    pos = j
                    while pos < source.count
                        && (isDigit(source[pos]) || source[pos] == UInt8(ascii: "_"))
                    {
                        pos += 1
                    }
                }
            }
        }
        while pos < source.count
            && (isAsciiAlnum(source[pos]) || source[pos] == UInt8(ascii: "_"))
        {
            pos += 1
        }
        emit(start, pos, .number)
    }

    mutating func word() {
        let start = pos
        while pos < source.count
            && (isAsciiAlnum(source[pos]) || source[pos] == UInt8(ascii: "_"))
        {
            pos += 1
        }
        let word = Array(source[start..<pos])
        let followedByParen = peek(0) == UInt8(ascii: "(")
        let scope = classify(
            word: word,
            prev: prevWord,
            afterDot: prevWasDot,
            followedByParen: followedByParen
        )
        emit(start, pos, scope)
        if word == Array("fn".utf8) {
            prevWord = .fn
        } else if bloodTypeIntroducers.contains(word) {
            prevWord = .typeIntro
        } else {
            prevWord = .other
        }
        prevWasDot = false
    }

    mutating func attribute() {
        pos += 1
        if let first = peek(0),
            (first >= UInt8(ascii: "A") && first <= UInt8(ascii: "Z"))
                || (first >= UInt8(ascii: "a") && first <= UInt8(ascii: "z"))
                || first == UInt8(ascii: "_")
        {
            let start = pos
            while pos < source.count
                && (isAsciiAlnum(source[pos]) || source[pos] == UInt8(ascii: "_"))
            {
                pos += 1
            }
            emit(start, pos, .attribute)
        }
        spansMark()
    }

    mutating func operatorOrSkip() {
        let start = pos
        let ops3: [[UInt8]] = [
            Array("<<=".utf8), Array(">>=".utf8), Array("..=".utf8), Array("**=".utf8),
            Array("//=".utf8), Array("&&=".utf8), Array("||=".utf8),
        ]
        let ops2: [[UInt8]] = [
            Array("->".utf8), Array("=>".utf8), Array("==".utf8), Array("!=".utf8),
            Array("<=".utf8), Array(">=".utf8), Array("&&".utf8), Array("||".utf8),
            Array("<<".utf8), Array(">>".utf8), Array("+=".utf8), Array("-=".utf8),
            Array("*=".utf8), Array("/=".utf8), Array("%=".utf8), Array("&=".utf8),
            Array("|=".utf8), Array("^=".utf8), Array("..".utf8), Array("::".utf8),
            Array("?.".utf8), Array("??".utf8), Array(":=".utf8), Array("**".utf8),
        ]
        var matchedLen: Int?
        for op in ops3 where startsWith(op, at: start) {
            matchedLen = op.count
            break
        }
        if matchedLen == nil {
            for op in ops2 where startsWith(op, at: start) {
                matchedLen = op.count
                break
            }
        }
        if let len = matchedLen {
            pos += len
            emit(start, pos, .operator)
            return
        }
        let byte = source[start]
        let singleOps: [UInt8] = [
            UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "/"),
            UInt8(ascii: "%"), UInt8(ascii: "="), UInt8(ascii: "<"), UInt8(ascii: ">"),
            UInt8(ascii: "!"), UInt8(ascii: "&"), UInt8(ascii: "|"), UInt8(ascii: "^"),
            UInt8(ascii: "~"), UInt8(ascii: "?"), UInt8(ascii: ":"), UInt8(ascii: "."),
        ]
        if singleOps.contains(byte) {
            let isDot = byte == UInt8(ascii: ".")
            pos += 1
            emit(start, pos, .operator)
            prevWasDot = isDot
            prevWord = .other
            return
        }
        if isAsciiWhitespace(byte) {
            pos += 1
            return
        }
        pos += 1
        prevWasDot = false
        prevWord = .other
    }

    func startsWith(_ op: [UInt8], at start: Int) -> Bool {
        guard start + op.count <= source.count else { return false }
        for i in 0..<op.count where source[start + i] != op[i] {
            return false
        }
        return true
    }
}

private func classify(
    word: [UInt8],
    prev: Prev?,
    afterDot: Bool,
    followedByParen: Bool
) -> Scope {
    if bloodControlKeywords.contains(word) { return .keywordControl }
    if bloodKeywords.contains(word) { return .keyword }
    if bloodBoolKeywords.contains(word) { return .bool }
    if bloodBuiltinTypes.contains(word) { return .typeBuiltin }
    if let prev {
        switch prev {
        case .fn: return .function
        case .typeIntro: return .type
        case .other: break
        }
    }
    if followedByParen { return .functionCall }
    if afterDot { return .property }
    if let first = word.first, first >= UInt8(ascii: "A") && first <= UInt8(ascii: "Z") {
        return .type
    }
    return .variable
}

private func isDigit(_ byte: UInt8) -> Bool {
    byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
}

private func isHexDigit(_ byte: UInt8) -> Bool {
    isDigit(byte)
        || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
        || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F"))
}

private func isAsciiAlnum(_ byte: UInt8) -> Bool {
    isDigit(byte)
        || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
        || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
}

private func isAsciiWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
}
