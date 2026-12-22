// Pattern parser for the KestrelRegex Rust-`regex` dialect subset.
// Produces a small AST with flags resolved at parse time; unsupported
// constructs fail with RegexError.invalidPattern.

enum AnchorKind: Sendable {
    case startLine
    case endLine
    case startText
    case endText
    case wordBoundary
    case nonWordBoundary
    case wordStart
    case wordEnd
    case wordStartHalf
    case wordEndHalf
}

indirect enum Expr: Sendable {
    case empty
    case literal(Unicode.Scalar, caseInsensitive: Bool)
    case any(dotMatchesNewline: Bool)
    case charClass(CharClass)
    case concat([Expr])
    case alt([Expr])
    case repetition(Expr, min: Int, max: Int?, greedy: Bool)
    case group(index: Int, Expr)
    case anchor(AnchorKind, multiLine: Bool)
}

struct ParsedPattern: Sendable {
    let ast: Expr
    let captureCount: Int
    let captureNames: [String: Int]
}

private struct ParseFlags {
    var caseInsensitive = false
    var multiLine = false
    var dotMatchesNewline = false
    var ignoreWhitespace = false
    var swapGreed = false
}

private enum AtomResult {
    case expr(Expr)
    case flagsOnly
}

final class RegexParser {
    private let scalars: [Unicode.Scalar]
    private let count: Int
    private var pos = 0
    private var flags: ParseFlags
    private var groupCount = 0
    private var captureNames: [String: Int] = [:]
    private var depth = 0
    private let maxRepetition = 10_000
    private let nestLimit = 250

    init(pattern: String, options: RegexOptions) {
        self.scalars = Array(pattern.unicodeScalars)
        self.count = self.scalars.count
        var flags = ParseFlags()
        flags.caseInsensitive = options.contains(.caseInsensitive)
        flags.multiLine = options.contains(.multiLine)
        flags.dotMatchesNewline = options.contains(.dotMatchesNewline)
        flags.ignoreWhitespace = options.contains(.ignoreWhitespace)
        self.flags = flags
    }

    func parse() throws -> ParsedPattern {
        skipIgnored()
        let ast = try parseAlternation()
        skipIgnored()
        if pos < count {
            let scalar = scalars[pos]
            if scalar.value == 0x29 {
                throw error("unopened group")
            }
            throw error("unexpected character '\(scalar)'")
        }
        return ParsedPattern(ast: ast, captureCount: groupCount, captureNames: captureNames)
    }

    private func error(_ message: String) -> RegexError {
        .invalidPattern("\(message) at index \(pos)")
    }

    // MARK: - Whitespace / comments (`x` flag)

    private func skipIgnored() {
        guard flags.ignoreWhitespace else { return }
        while pos < count {
            let scalar = scalars[pos]
            if scalar.properties.isWhitespace {
                pos += 1
                continue
            }
            if scalar.value == 0x23 { // '#'
                pos += 1
                while pos < count && scalars[pos].value != 0x0A {
                    pos += 1
                }
                continue
            }
            break
        }
    }

    // MARK: - Grammar

    private func parseAlternation() throws -> Expr {
        var branches: [Expr] = [try parseConcat()]
        while true {
            skipIgnored()
            guard pos < count, scalars[pos].value == 0x7C else { break } // '|'
            pos += 1
            branches.append(try parseConcat())
        }
        return branches.count == 1 ? branches[0] : .alt(branches)
    }

    private func parseConcat() throws -> Expr {
        var items: [Expr] = []
        while true {
            skipIgnored()
            guard pos < count else { break }
            let value = scalars[pos].value
            if value == 0x7C || value == 0x29 { break } // '|' or ')'
            let atom = try parseAtom()
            skipIgnored()
            switch atom {
            case .flagsOnly:
                continue
            case .expr(let expression):
                items.append(try parseQuantifierIfPresent(expression))
            }
        }
        if items.isEmpty { return .empty }
        if items.count == 1 { return items[0] }
        return .concat(items)
    }

    private func parseAtom() throws -> AtomResult {
        guard pos < count else { throw error("unexpected end of pattern") }
        let scalar = scalars[pos]
        let value = scalar.value
        switch value {
        case 0x28: // '('
            return try parseGroup()
        case 0x5B: // '['
            pos += 1
            return .expr(.charClass(try parseCharClass()))
        case 0x2E: // '.'
            pos += 1
            return .expr(.any(dotMatchesNewline: flags.dotMatchesNewline))
        case 0x5E: // '^'
            pos += 1
            return .expr(.anchor(.startLine, multiLine: flags.multiLine))
        case 0x24: // '$'
            pos += 1
            return .expr(.anchor(.endLine, multiLine: flags.multiLine))
        case 0x5C: // '\\'
            return .expr(try parseEscape())
        case 0x2A, 0x2B, 0x3F, 0x7B: // '*', '+', '?', '{'
            throw error("repetition operator missing expression")
        default:
            pos += 1
            return .expr(.literal(scalar, caseInsensitive: flags.caseInsensitive))
        }
    }

    // MARK: - Quantifiers

    private func parseQuantifierIfPresent(_ expression: Expr) throws -> Expr {
        guard pos < count else { return expression }
        let value = scalars[pos].value
        var min = 0
        var max: Int? = 1
        var lazy = false
        switch value {
        case 0x2A: // '*'
            pos += 1
            min = 0
            max = nil
        case 0x2B: // '+'
            pos += 1
            min = 1
            max = nil
        case 0x3F: // '?'
            pos += 1
            min = 0
            max = 1
        case 0x7B: // '{'
            (min, max) = try parseBracedQuantifier()
        default:
            return expression
        }
        if pos < count && scalars[pos].value == 0x3F { // lazy suffix
            pos += 1
            lazy = true
        }
        if pos < count {
            let next = scalars[pos].value
            if next == 0x2A || next == 0x2B || next == 0x3F || next == 0x7B {
                throw error("multiple or unsupported repetition operator")
            }
        }
        let baseGreedy = !lazy
        let greedy = flags.swapGreed ? !baseGreedy : baseGreedy
        return .repetition(expression, min: min, max: max, greedy: greedy)
    }

    private func parseBracedQuantifier() throws -> (Int, Int?) {
        pos += 1 // consume '{'
        skipIgnored()
        let min = try parseRepetitionCount()
        skipIgnored()
        guard pos < count else { throw error("unclosed counted repetition") }
        if scalars[pos].value == 0x7D { // '}'
            pos += 1
            return (min, min)
        }
        guard scalars[pos].value == 0x2C else { // ','
            throw error("invalid counted repetition")
        }
        pos += 1
        skipIgnored()
        guard pos < count else { throw error("unclosed counted repetition") }
        if scalars[pos].value == 0x7D {
            pos += 1
            return (min, nil)
        }
        let max = try parseRepetitionCount()
        skipIgnored()
        guard pos < count, scalars[pos].value == 0x7D else {
            throw error("unclosed counted repetition")
        }
        pos += 1
        guard max >= min else {
            throw error("invalid repetition range: max is less than min")
        }
        return (min, max)
    }

    private func parseRepetitionCount() throws -> Int {
        var digits: UInt64 = 0
        var digitCount = 0
        while pos < count {
            let value = scalars[pos].value
            guard value >= 0x30 && value <= 0x39 else { break }
            digits = digits * 10 + UInt64(value - 0x30)
            if digits > UInt64(maxRepetition) {
                throw error("repetition count exceeds maximum \(maxRepetition)")
            }
            digitCount += 1
            pos += 1
        }
        guard digitCount > 0 else { throw error("empty counted repetition") }
        return Int(digits)
    }

    // MARK: - Groups and inline flags

    private func parseGroup() throws -> AtomResult {
        pos += 1 // consume '('
        depth += 1
        defer { depth -= 1 }
        guard depth <= nestLimit else {
            throw error("nest limit of \(nestLimit) exceeded")
        }
        let savedFlags = flags
        guard pos < count else { throw error("unclosed group") }

        if scalars[pos].value == 0x3F { // '?'
            pos += 1
            guard pos < count else { throw error("unclosed group") }
            let kind = scalars[pos].value

            // Look-around, atomic and conditional groups are not in the
            // Rust regex dialect; reject them explicitly.
            if kind == 0x3D || kind == 0x21 { // '=', '!'
                throw error("look-around is not supported")
            }
            if kind == 0x3E || kind == 0x28 || kind == 0x23 || kind == 0x7C { // '>', '(', '#', '|'
                throw error("unsupported group syntax")
            }
            if kind == 0x3A { // ':'
                pos += 1
                let inner = try parseAlternation()
                guard pos < count, scalars[pos].value == 0x29 else {
                    throw error("unclosed group")
                }
                pos += 1
                flags = savedFlags
                return .expr(inner)
            }
            if kind == 0x3C { // '<'
                if pos + 1 < count {
                    let next = scalars[pos + 1].value
                    if next == 0x3D || next == 0x21 { // '<=' or '<!'
                        throw error("look-behind is not supported")
                    }
                }
                pos += 1 // move to capture name
                return .expr(try parseNamedGroup(savedFlags: savedFlags))
            }
            if kind == 0x50 { // 'P'
                if pos + 1 < count {
                    let next = scalars[pos + 1].value
                    if next == 0x3C { // '?P<' named group
                        pos += 2
                        return .expr(try parseNamedGroup(savedFlags: savedFlags))
                    }
                    if next == 0x3D || next == 0x3E { // '?P=' / '?P>' backreference
                        throw error("backreferences are not supported")
                    }
                }
                throw error("invalid named group syntax")
            }

            // Inline flags: (?flags) or (?flags:...)
            return try parseFlagsGroup(savedFlags: savedFlags)
        }

        groupCount += 1
        let index = groupCount
        let inner = try parseAlternation()
        guard pos < count, scalars[pos].value == 0x29 else {
            throw error("unclosed group")
        }
        pos += 1
        flags = savedFlags
        return .expr(.group(index: index, inner))
    }

    private func parseNamedGroup(savedFlags: ParseFlags) throws -> Expr {
        let nameStart = pos
        while pos < count && scalars[pos].value != 0x3E { // '>'
            let scalar = scalars[pos]
            let valid: Bool
            if pos == nameStart {
                valid = scalar.value == 0x5F || scalar.properties.isAlphabetic
            } else {
                let v = scalar.value
                let category = scalar.properties.generalCategory
                let numeric = category == .decimalNumber || category == .letterNumber
                    || category == .otherNumber
                valid = v == 0x5F || v == 0x2E || v == 0x5B || v == 0x5D
                    || scalar.properties.isAlphabetic || numeric
            }
            guard valid else {
                throw error("invalid capture group name")
            }
            pos += 1
        }
        guard pos < count else { throw error("unclosed capture group name") }
        let nameEnd = pos
        guard nameEnd > nameStart else { throw error("empty capture group name") }
        pos += 1 // consume '>'

        var name = ""
        for index in nameStart..<nameEnd {
            name.unicodeScalars.append(scalars[index])
        }
        if captureNames[name] != nil {
            throw error("duplicate capture group name '\(name)'")
        }
        groupCount += 1
        let index = groupCount
        captureNames[name] = index

        let inner = try parseAlternation()
        guard pos < count, scalars[pos].value == 0x29 else {
            throw error("unclosed group")
        }
        pos += 1
        flags = savedFlags
        return .group(index: index, inner)
    }

    private func parseFlagsGroup(savedFlags: ParseFlags) throws -> AtomResult {
        var updated = savedFlags
        var seenFlags = Set<UInt32>()
        var seenNegation = false
        var disabling = false
        var flagCount = 0

        while true {
            guard pos < count else { throw error("unclosed flags group") }
            let value = scalars[pos].value
            if value == 0x3A || value == 0x29 { // ':' or ')'
                if disabling {
                    throw error("dangling '-' in flags")
                }
                if flagCount == 0 {
                    throw error("empty flags group")
                }
                pos += 1
                if value == 0x29 {
                    flags = updated
                    return .flagsOnly
                }
                flags = updated
                let inner = try parseAlternation()
                guard pos < count, scalars[pos].value == 0x29 else {
                    throw error("unclosed group")
                }
                pos += 1
                flags = savedFlags
                return .expr(inner)
            }
            if value == 0x2D { // '-'
                guard !seenNegation else {
                    throw error("duplicate '-' in flags")
                }
                seenNegation = true
                disabling = true
                pos += 1
                continue
            }
            guard seenFlags.insert(value).inserted else {
                throw error("duplicate flag")
            }
            switch value {
            case 0x69: // i
                updated.caseInsensitive = !disabling
            case 0x6D: // m
                updated.multiLine = !disabling
            case 0x73: // s
                updated.dotMatchesNewline = !disabling
            case 0x78: // x
                updated.ignoreWhitespace = !disabling
            case 0x55: // U
                updated.swapGreed = !disabling
            case 0x75: // u
                guard !disabling else {
                    throw error("byte mode (?-u) is not supported")
                }
                // Unicode mode is always on.
                break
            case 0x52: // R
                throw error("CRLF flag (?R) is not supported")
            default:
                throw error("unrecognized flag '\(scalars[pos])'")
            }
            flagCount += 1
            disabling = false
            pos += 1
        }
    }

    // MARK: - Escapes (outside classes)

    private func parseEscape() throws -> Expr {
        let escapeStart = pos
        pos += 1 // consume '\\'
        guard pos < count else { throw error("trailing backslash") }
        let scalar = scalars[pos]
        let value = scalar.value

        switch value {
        case 0x64, 0x44, 0x77, 0x57, 0x73, 0x53: // d D w W s S
            pos += 1
            let predicate: PropertyPredicate
            var negated = false
            switch value {
            case 0x64: predicate = .digit
            case 0x44: predicate = .digit; negated = true
            case 0x77: predicate = .word
            case 0x57: predicate = .word; negated = true
            case 0x73: predicate = .whitespace
            default: predicate = .whitespace; negated = true
            }
            return .charClass(CharClass(
                negated: negated,
                caseInsensitive: flags.caseInsensitive,
                atoms: [.predicate(predicate, negated: false)]
            ))
        case 0x70, 0x50: // p P
            pos += 1
            let (predicate, negated) = try parsePropertySpec(letterNegated: value == 0x50)
            return .charClass(CharClass(
                negated: negated,
                caseInsensitive: flags.caseInsensitive,
                atoms: [.predicate(predicate, negated: false)]
            ))
        case 0x78, 0x75, 0x55: // x u U
            pos += 1
            let scalarValue = try parseHexScalar(prefix: value)
            return .literal(scalarValue, caseInsensitive: flags.caseInsensitive)
        case 0x61: // a
            pos += 1
            return .literal(Unicode.Scalar(0x07)!, caseInsensitive: flags.caseInsensitive)
        case 0x66: // f
            pos += 1
            return .literal(Unicode.Scalar(0x0C)!, caseInsensitive: flags.caseInsensitive)
        case 0x74: // t
            pos += 1
            return .literal(Unicode.Scalar(0x09)!, caseInsensitive: flags.caseInsensitive)
        case 0x6E: // n
            pos += 1
            return .literal(Unicode.Scalar(0x0A)!, caseInsensitive: flags.caseInsensitive)
        case 0x72: // r
            pos += 1
            return .literal(Unicode.Scalar(0x0D)!, caseInsensitive: flags.caseInsensitive)
        case 0x76: // v
            pos += 1
            return .literal(Unicode.Scalar(0x0B)!, caseInsensitive: flags.caseInsensitive)
        case 0x41: // A
            pos += 1
            return .anchor(.startText, multiLine: false)
        case 0x7A: // z
            pos += 1
            return .anchor(.endText, multiLine: false)
        case 0x62: // b
            pos += 1
            if pos < count, scalars[pos].value == 0x7B,
               let special = specialWordBoundaryAhead() {
                pos = special.end
                return .anchor(special.kind, multiLine: false)
            }
            return .anchor(.wordBoundary, multiLine: false)
        case 0x42: // B
            pos += 1
            return .anchor(.nonWordBoundary, multiLine: false)
        case 0x3C: // <
            pos += 1
            return .anchor(.wordStart, multiLine: false)
        case 0x3E: // >
            pos += 1
            return .anchor(.wordEnd, multiLine: false)
        case 0x30...0x39: // \0..\9
            pos = escapeStart
            throw error("backreferences and octal escapes are not supported")
        case 0x6B, 0x67: // k, g
            pos = escapeStart
            throw error("backreferences are not supported")
        default:
            guard isEscapableASCII(scalar) else {
                throw error("unrecognized escape sequence '\\\(scalar)'")
            }
            pos += 1
            return .literal(scalar, caseInsensitive: flags.caseInsensitive)
        }
    }

    private func specialWordBoundaryAhead() -> (kind: AnchorKind, end: Int)? {
        var i = pos + 1
        var content = ""
        while i < count {
            let v = scalars[i].value
            if v == 0x7D { // '}'
                switch content {
                case "start": return (.wordStart, i + 1)
                case "end": return (.wordEnd, i + 1)
                case "start-half": return (.wordStartHalf, i + 1)
                case "end-half": return (.wordEndHalf, i + 1)
                default: return nil
                }
            }
            if (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x2D {
                content.unicodeScalars.append(scalars[i])
                i += 1
            } else {
                return nil
            }
        }
        return nil
    }

    private func isEscapableASCII(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v >= 128 { return false }
        if (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) {
            return false
        }
        return true
    }

    private func parseHexScalar(prefix: UInt32) throws -> Unicode.Scalar {
        if pos < count && scalars[pos].value == 0x7B { // '{'
            pos += 1
            var value: UInt32 = 0
            var digits = 0
            while pos < count && scalars[pos].value != 0x7D {
                guard let digit = isHexDigit(scalars[pos]) else {
                    throw error("invalid hexadecimal escape")
                }
                if digits >= 8 || value > 0x10FFFF {
                    throw error("hexadecimal escape out of range")
                }
                value = value * 16 + digit
                digits += 1
                pos += 1
            }
            guard pos < count, scalars[pos].value == 0x7D else {
                throw error("unclosed hexadecimal escape")
            }
            pos += 1
            guard digits > 0, let scalar = Unicode.Scalar(value) else {
                throw error("invalid Unicode scalar escape")
            }
            return scalar
        }
        let needed: Int
        if prefix == 0x78 { needed = 2 }
        else if prefix == 0x75 { needed = 4 }
        else { needed = 8 }
        var value: UInt32 = 0
        for _ in 0..<needed {
            guard pos < count, let digit = isHexDigit(scalars[pos]) else {
                throw error("invalid hexadecimal escape")
            }
            if value > 0x10FFFF { throw error("hexadecimal escape out of range") }
            value = value * 16 + digit
            pos += 1
        }
        guard let scalar = Unicode.Scalar(value) else {
            throw error("invalid Unicode scalar escape")
        }
        return scalar
    }

    private func parsePropertySpec(letterNegated: Bool) throws -> (PropertyPredicate, Bool) {
        guard pos < count else { throw error("incomplete Unicode property escape") }
        var raw = ""
        if scalars[pos].value == 0x7B { // '{'
            pos += 1
            let start = pos
            while pos < count && scalars[pos].value != 0x7D {
                raw.unicodeScalars.append(scalars[pos])
                pos += 1
            }
            guard pos < count else { throw error("unclosed Unicode property escape") }
            guard pos > start else { throw error("empty Unicode property escape") }
            pos += 1
        } else {
            let scalar = scalars[pos]
            guard isASCIIAlpha(scalar) else {
                throw error("invalid Unicode property escape")
            }
            raw.unicodeScalars.append(scalar)
            pos += 1
        }
        var negated = letterNegated
        if raw.hasPrefix("^") {
            negated.toggle()
            raw.removeFirst()
        }
        guard !raw.isEmpty else { throw error("empty Unicode property escape") }
        let predicate = try resolveUnicodeProperty(raw)
        return (predicate, negated)
    }

    // MARK: - Character classes

    private enum ClassAtomResult {
        case scalar(Unicode.Scalar)
        case item(ClassAtom)
    }

    private func parseCharClass() throws -> CharClass {
        var negated = false
        if pos < count && scalars[pos].value == 0x5E { // '^'
            negated = true
            pos += 1
        }
        var atoms: [ClassAtom] = []
        var first = true
        var closed = false

        while true {
            skipIgnored()
            guard pos < count else { break }
            let value = scalars[pos].value
            if value == 0x5D && !first { // ']'
                pos += 1
                closed = true
                break
            }
            if value == 0x5B { // '['
                throw error("nested character classes are not supported")
            }
            if value == 0x26, pos + 1 < count, scalars[pos + 1].value == 0x26 {
                throw error("character class intersection (&&) is not supported")
            }
            if value == 0x2D, pos + 1 < count, scalars[pos + 1].value == 0x2D {
                throw error("character class difference (--) is not supported")
            }
            if value == 0x7E, pos + 1 < count, scalars[pos + 1].value == 0x7E {
                throw error("character class symmetric difference (~~) is not supported")
            }

            let atom = try parseClassAtom()
            first = false
            skipIgnored()

            if case .scalar(let low) = atom,
               pos < count, scalars[pos].value == 0x2D { // '-'
                let dashPosition = pos
                pos += 1
                skipIgnored()
                if pos < count && scalars[pos].value == 0x5D {
                    // Trailing '-' is a literal; the next loop closes.
                    atoms.append(.range(low.value, low.value))
                    atoms.append(.range(0x2D, 0x2D))
                } else {
                    if pos < count && scalars[pos].value == 0x2D {
                        pos = dashPosition
                        throw error("character class difference (--) is not supported")
                    }
                    let highAtom = try parseClassAtom()
                    guard case .scalar(let high) = highAtom else {
                        throw error("invalid character class range endpoint")
                    }
                    guard low.value <= high.value else {
                        throw error("invalid character class range")
                    }
                    atoms.append(.range(low.value, high.value))
                }
            } else {
                switch atom {
                case .scalar(let scalar):
                    atoms.append(.range(scalar.value, scalar.value))
                case .item(let item):
                    atoms.append(item)
                }
            }
        }
        guard closed else { throw error("unclosed character class") }
        return CharClass(negated: negated, caseInsensitive: flags.caseInsensitive, atoms: atoms)
    }

    private func parseClassAtom() throws -> ClassAtomResult {
        guard pos < count else { throw error("unclosed character class") }
        let scalar = scalars[pos]
        if scalar.value != 0x5C { // '\\'
            pos += 1
            return .scalar(scalar)
        }
        pos += 1 // consume '\\'
        guard pos < count else { throw error("unclosed character class") }
        let escaped = scalars[pos]
        let value = escaped.value

        switch value {
        case 0x64, 0x44, 0x77, 0x57, 0x73, 0x53:
            pos += 1
            var negated = false
            let predicate: PropertyPredicate
            switch value {
            case 0x64: predicate = .digit
            case 0x44: predicate = .digit; negated = true
            case 0x77: predicate = .word
            case 0x57: predicate = .word; negated = true
            case 0x73: predicate = .whitespace
            default: predicate = .whitespace; negated = true
            }
            return .item(.predicate(predicate, negated: negated))
        case 0x70, 0x50:
            pos += 1
            let (predicate, negated) = try parsePropertySpec(letterNegated: value == 0x50)
            return .item(.predicate(predicate, negated: negated))
        case 0x78, 0x75, 0x55:
            pos += 1
            return .scalar(try parseHexScalar(prefix: value))
        case 0x61:
            pos += 1
            return .scalar(Unicode.Scalar(0x07)!)
        case 0x66:
            pos += 1
            return .scalar(Unicode.Scalar(0x0C)!)
        case 0x74:
            pos += 1
            return .scalar(Unicode.Scalar(0x09)!)
        case 0x6E:
            pos += 1
            return .scalar(Unicode.Scalar(0x0A)!)
        case 0x72:
            pos += 1
            return .scalar(Unicode.Scalar(0x0D)!)
        case 0x76:
            pos += 1
            return .scalar(Unicode.Scalar(0x0B)!)
        case 0x30...0x39:
            throw error("backreferences and octal escapes are not supported in character classes")
        case 0x62, 0x42, 0x41, 0x7A, 0x3C, 0x3E:
            throw error("assertions are not allowed in character classes")
        default:
            guard isEscapableASCII(escaped) else {
                throw error("unrecognized escape sequence '\\\(escaped)' in character class")
            }
            pos += 1
            return .scalar(escaped)
        }
    }
}
