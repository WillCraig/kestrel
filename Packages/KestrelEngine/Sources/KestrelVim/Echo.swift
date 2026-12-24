// Port of core/crates/vim/src/state.rs EchoValue/EchoParser/eval_echo
// (the `:echo` expression subset, issue #737).
import Foundation

enum EchoValue: Equatable {
    case number(Int)
    case text(String)
    case bool(Bool)

    var display: String {
        switch self {
        case .number(let n): return String(n)
        case .text(let s): return s
        case .bool(let b): return b ? "v:true" : "v:false"
        }
    }

    var toNumber: Int {
        switch self {
        case .number(let n): return n
        case .bool(let b): return b ? 1 : 0
        case .text(let s): return echoStrToNumber(s)
        }
    }
}

private func saturatingMulAdd(_ value: Int, _ radix: Int, _ digit: Int) -> Int {
    let (m, over1) = value.multipliedReportingOverflow(by: radix)
    if over1 { return value >= 0 ? Int.max : Int.min }
    let (a, over2) = m.addingReportingOverflow(digit)
    if over2 { return m >= 0 ? Int.max : Int.min }
    return a
}

private func radixRunValue(_ run: String, _ radix: Int) -> Int {
    var value = 0
    for c in run.unicodeScalars {
        let v = Int(c.value)
        let digit: Int
        if v >= 48 && v <= 57 {
            digit = v - 48
        } else if v >= 65 && v <= 90 {
            digit = v - 55
        } else if v >= 97 && v <= 122 {
            digit = v - 87
        } else {
            digit = 0
        }
        value = saturatingMulAdd(value, radix, digit)
    }
    return value
}

private func bareNumberValue(_ run: String) -> Int {
    if run.count > 1 && run.hasPrefix("0")
        && run.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 55 })
    {
        return radixRunValue(run, 8)
    }
    return radixRunValue(run, 10)
}

private func radixPrefix(_ s: String, _ radix: Int) -> String {
    var out = ""
    for c in s.unicodeScalars {
        let v = Int(c.value)
        let ok: Bool
        switch radix {
        case 16: ok = (v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
        case 8: ok = v >= 48 && v <= 55
        case 2: ok = v == 48 || v == 49
        default: ok = false
        }
        if !ok { break }
        out.unicodeScalars.append(c)
    }
    return out
}

func echoStrToNumber(_ s: String) -> Int {
    var negative = false
    var rest = s
    if rest.hasPrefix("-") {
        negative = true
        rest.removeFirst()
    }
    let magnitude: Int
    if rest.hasPrefix("0x") || rest.hasPrefix("0X") {
        magnitude = radixRunValue(radixPrefix(String(rest.dropFirst(2)), 16), 16)
    } else if rest.hasPrefix("0o") || rest.hasPrefix("0O") {
        magnitude = radixRunValue(radixPrefix(String(rest.dropFirst(2)), 8), 8)
    } else if rest.hasPrefix("0b") || rest.hasPrefix("0B") {
        magnitude = radixRunValue(radixPrefix(String(rest.dropFirst(2)), 2), 2)
    } else {
        let run = String(rest.prefix { $0.isASCII && $0.isNumber })
        magnitude = bareNumberValue(run)
    }
    if negative {
        let (n, over) = 0.subtractingReportingOverflow(magnitude)
        return over ? Int.min : n
    }
    return magnitude
}

struct EchoParser {
    let chars: [Character]
    var pos = 0
    let source: String
    let state: VimState

    init(_ text: String, _ state: VimState) {
        chars = Array(text)
        source = text
        self.state = state
    }

    func invalid() -> VimError {
        .message("E15: Invalid expression: \"\(source)\"")
    }

    func peek() -> Character? { pos < chars.count ? chars[pos] : nil }

    mutating func bump() -> Character? {
        guard pos < chars.count else { return nil }
        let c = chars[pos]
        pos += 1
        return c
    }

    mutating func skipWs() {
        while let c = peek(), c.isWhitespace { pos += 1 }
    }

    mutating func atEnd() -> Bool {
        skipWs()
        return pos >= chars.count
    }

    mutating func parseExpr() throws -> EchoValue {
        var lhs = try parseTerm()
        while true {
            skipWs()
            switch peek() {
            case "+", "-":
                let op = bump()!
                let rhs = try parseTerm().toNumber
                let l = lhs.toNumber
                lhs = .number(op == "+" ? l &+ rhs : l &- rhs)
            case ".":
                _ = bump()
                if peek() == "." { _ = bump() }
                let rhs = try parseTerm()
                lhs = .text(lhs.display + rhs.display)
            default:
                return lhs
            }
        }
    }

    mutating func parseTerm() throws -> EchoValue {
        var lhs = try parseFactor()
        while true {
            skipWs()
            guard let op = peek(), op == "*" || op == "/" || op == "%" else { return lhs }
            _ = bump()
            let rhs = try parseFactor().toNumber
            let l = lhs.toNumber
            let result: Int
            switch op {
            case "*":
                result = l &* rhs
            case "/":
                if rhs == 0 {
                    result = l < 0 ? Int.min + 1 : Int.max
                } else if l == Int.min && rhs == -1 {
                    result = Int.min
                } else {
                    result = l / rhs
                }
            default:
                if rhs == 0 || (l == Int.min && rhs == -1) {
                    result = 0
                } else {
                    result = l % rhs
                }
            }
            lhs = .number(result)
        }
    }

    mutating func parseFactor() throws -> EchoValue {
        skipWs()
        switch peek() {
        case "-":
            _ = bump()
            let v = try parseFactor().toNumber
            return .number(0 &- v)
        case "+":
            _ = bump()
            return .number(try parseFactor().toNumber)
        case "!":
            _ = bump()
            return .number(try parseFactor().toNumber == 0 ? 1 : 0)
        default:
            return try parsePrimary()
        }
    }

    mutating func parsePrimary() throws -> EchoValue {
        skipWs()
        guard let c = peek() else { throw invalid() }
        if c == "(" {
            _ = bump()
            let value = try parseExpr()
            skipWs()
            guard bump() == ")" else { throw invalid() }
            return value
        }
        if c == "\"" {
            return .text(try parseDoubleQuoted())
        }
        if c == "'" {
            return .text(try parseSingleQuoted())
        }
        if c.isASCII && c.isNumber {
            return try parseNumberLiteral()
        }
        if c == "&" {
            _ = bump()
            let name = takeIdent(false)
            if name.isEmpty { throw invalid() }
            return try state.optionEcho(name)
        }
        if c.isLetter || c == "_" {
            let name = takeIdent(true)
            return try state.variableEcho(name)
        }
        throw invalid()
    }

    mutating func parseNumberLiteral() throws -> EchoValue {
        var radix: Int?
        if peek() == "0" {
            let next = pos + 1 < chars.count ? chars[pos + 1] : nil
            switch next {
            case "x", "X": radix = 16
            case "o", "O": radix = 8
            case "b", "B": radix = 2
            default: radix = nil
            }
        }
        let value: Int
        if let radix = radix {
            _ = bump()
            _ = bump()
            var run = ""
            while let ch = peek(), isDigitForRadix(ch, radix) {
                run.append(ch)
                _ = bump()
            }
            if run.isEmpty { throw invalid() }
            value = radixRunValue(run, radix)
        } else {
            var run = ""
            while let ch = peek(), ch.isASCII && ch.isNumber {
                run.append(ch)
                _ = bump()
            }
            value = bareNumberValue(run)
        }
        if let next = peek(), next.isLetter || next.isNumber || next == "_" {
            throw invalid()
        }
        return .number(value)
    }

    func isDigitForRadix(_ c: Character, _ radix: Int) -> Bool {
        guard let sc = c.unicodeScalars.first else { return false }
        let v = Int(sc.value)
        switch radix {
        case 16: return (v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
        case 8: return v >= 48 && v <= 55
        case 2: return v == 48 || v == 49
        default: return false
        }
    }

    mutating func takeIdent(_ colons: Bool) -> String {
        var name = ""
        while let c = peek() {
            if c.isLetter || c.isNumber || c == "_" || (colons && c == ":") {
                name.append(c)
                _ = bump()
            } else {
                break
            }
        }
        return name
    }

    mutating func parseDoubleQuoted() throws -> String {
        _ = bump()
        var out = ""
        while true {
            guard let c = bump() else { throw invalid() }
            if c == "\"" { return out }
            if c == "\\" {
                guard let esc = peek() else { throw invalid() }
                switch esc {
                case "n":
                    _ = bump()
                    out.append("\n")
                case "t":
                    _ = bump()
                    out.append("\t")
                case "r":
                    _ = bump()
                    out.append("\r")
                case "e":
                    _ = bump()
                    out.append("\u{1b}")
                case "\\":
                    _ = bump()
                    out.append("\\")
                case "\"":
                    _ = bump()
                    out.append("\"")
                case "0"..."7":
                    var value = 0
                    for _ in 0..<3 {
                        if let d = peek(), d.isASCII && d.isNumber, let dv = Int(String(d)), dv < 8
                        {
                            _ = bump()
                            value = value * 8 + dv
                        } else {
                            break
                        }
                    }
                    if let sc = Unicode.Scalar(value) {
                        out.append(Character(sc))
                    } else {
                        out.append("\0")
                    }
                default:
                    _ = bump()
                    out.append(esc)
                }
            } else {
                out.append(c)
            }
        }
    }

    mutating func parseSingleQuoted() throws -> String {
        _ = bump()
        var out = ""
        while true {
            guard let c = bump() else { throw invalid() }
            if c == "'" {
                if peek() == "'" {
                    _ = bump()
                    out.append("'")
                } else {
                    return out
                }
            } else {
                out.append(c)
            }
        }
    }
}

extension VimState {
    func evalEchoExpression(_ args: String) -> String {
        var parser = EchoParser(args, self)
        var parts: [String] = []
        do {
            while !parser.atEnd() {
                parts.append(try parser.parseExpr().display)
            }
        } catch let e as VimError {
            return e.message
        } catch {
            return "\(error)"
        }
        return parts.joined(separator: " ")
    }

    func optionEcho(_ name: String) throws -> EchoValue {
        if let b = options.boolValue(name) {
            return .number(b ? 1 : 0)
        }
        if let line = try? options.queryToken(name) {
            let value = line.split(separator: "=").dropFirst().joined(separator: "=")
                .trimmingCharacters(in: .whitespaces)
            if let n = Int(value) { return .number(n) }
            return .text(value)
        }
        throw VimError.message("E113: Unknown option: \(name)")
    }

    func variableEcho(_ name: String) throws -> EchoValue {
        if name == "v:true" { return .bool(true) }
        if name == "v:false" { return .bool(false) }
        let key = name.hasPrefix("g:") ? String(name.dropFirst(2)) : name
        guard let value = appliedConfig?.globals[key] else {
            throw VimError.message("E121: Undefined variable: \(name)")
        }
        switch value {
        case .string(let s): return .text(s)
        case .int(let n): return .number(n)
        case .bool(let b): return .bool(b)
        }
    }
}
