// Port of core/crates/vim/src/ex.rs (parser, range resolution and
// command execution subset).
import Foundation
import KestrelRegex

public struct LineExpr: Equatable, Sendable {
    public var base: LineBase
    public var offset: Int

    public init(base: LineBase, offset: Int = 0) {
        self.base = base
        self.offset = offset
    }

    public func resolve(
        _ cursorLine: Int, _ lineCount: Int,
        _ markLines: [(Character, Int)]
    ) -> Int {
        let last = max(0, lineCount - 1)
        let baseValue: Int
        switch base {
        case .absolute(let n): baseValue = max(0, n - 1)
        case .dollar: baseValue = last
        case .dot: baseValue = min(cursorLine, last)
        case .mark(let ch):
            baseValue = markLines.first(where: { $0.0 == ch })?.1 ?? min(cursorLine, last)
        case .pattern: baseValue = min(cursorLine, last)
        }
        return min(max(0, baseValue + offset), last)
    }

    public func missingMark(_ markLines: [(Character, Int)]) -> Character? {
        if case .mark(let ch) = base {
            return markLines.contains(where: { $0.0 == ch }) ? nil : ch
        }
        return nil
    }
}

public enum LineBase: Equatable, Sendable {
    case absolute(Int)
    case dollar
    case dot
    case mark(Character)
    case pattern(pattern: String, backward: Bool)
}

public struct AddressRange: Equatable, Sendable {
    public var start: LineExpr
    public var end: LineExpr

    public init(start: LineExpr, end: LineExpr) {
        self.start = start
        self.end = end
    }

    public func resolve(
        _ cursorLine: Int, _ lineCount: Int,
        _ markLines: [(Character, Int)]
    ) throws -> (Int, Int) {
        if start.missingMark(markLines) != nil || end.missingMark(markLines) != nil {
            throw VimError.message("E20: Mark not set")
        }
        let last = max(0, lineCount - 1)
        func signed(_ e: LineExpr) -> Int {
            let base: Int
            switch e.base {
            case .absolute(let n): base = n - 1
            case .dollar: base = last
            case .dot: base = min(cursorLine, last)
            case .mark(let ch):
                base =
                    markLines.first(where: { $0.0 == ch }).map { min(max(0, $0.1), last) }
                    ?? min(cursorLine, last)
            case .pattern: base = min(cursorLine, last)
            }
            return min(max(-1, base + e.offset), max(0, last))
        }
        if signed(start) > signed(end) {
            throw VimError.message("E493: Backwards range given")
        }
        return (
            start.resolve(cursorLine, lineCount, markLines),
            end.resolve(cursorLine, lineCount, markLines)
        )
    }
}

public struct SubFlags: Equatable, Sendable {
    public var global = false
    public var ignoreCase = false
    public var caseSensitive = false
    public var confirm = false
    public var suppressError = false
    public var countOnly = false
    public var printLines = false
    public var reuseLast = false
    public init() {}
}

public enum ExCommand: Equatable, Sendable {
    case write(path: String?, range: AddressRange?)
    case quit(force: Bool)
    case writeQuit(force: Bool, onlyIfModified: Bool, path: String?, range: AddressRange?)
    case edit(path: String?, force: Bool)
    case bufferDelete(range: AddressRange?, name: String?, force: Bool)
    case bufferNext, bufferPrevious, bufferFirst, bufferLast
    case bufferSwitch(range: AddressRange?, name: String?, force: Bool)
    case split(vertical: Bool, path: String?)
    case windowClose, windowOnly
    case tabNext, tabPrevious, tabFirst, tabLast
    case substitute(
        range: AddressRange?, pattern: String, replacement: String,
        flags: SubFlags, repeatLast: Bool)
    case delete(range: AddressRange?, register: RegisterName?)
    case move(range: AddressRange?, dest: LineExpr)
    case copy(range: AddressRange?, dest: LineExpr)
    case yank(range: AddressRange?, register: RegisterName?)
    case join(range: AddressRange?, force: Bool)
    case shift(range: AddressRange?, right: Bool, times: Int)
    case print(range: AddressRange?, count: Int?)
    case global(range: AddressRange?, pattern: String, invert: Bool, cmd: String)
    case normal(range: AddressRange?, keys: String)
    case gotoLine(LineExpr)
    case noHighlight
    case unknown(name: String)
}

public enum ExEffect: Equatable, Sendable {
    case write(path: String?, range: ClosedRange<Int>?)
    case quit
    case writeQuit(onlyIfModified: Bool, force: Bool, path: String?, range: ClosedRange<Int>?)
    case edit(path: String?, force: Bool)
    case bufferDelete(range: AddressRange?, name: String?, force: Bool)
    case bufferSwitch(range: AddressRange?, name: String?, force: Bool)
    case command(String)
    case clearHighlight
}

public struct ExContext {
    public var filename: String?
    public var modified: Bool
    public var lastSubstitute: String?
    public var marks: [(Character, Int)]
    public var shiftwidth: Int

    public init(
        filename: String? = nil, modified: Bool = false, lastSubstitute: String? = nil,
        marks: [(Character, Int)] = [], shiftwidth: Int = 8
    ) {
        self.filename = filename
        self.modified = modified
        self.lastSubstitute = lastSubstitute
        self.marks = marks
        self.shiftwidth = shiftwidth
    }
}

public struct ExOutcome: Equatable {
    public var text: String
    public var cursor: Int
    public var effects: [ExEffect]
    public var message: String?
    public var substituted: Int
    public var lastSubstitute: String?
    public var deleted: (RegisterName, String)?
    public var yanked: (RegisterName, String)?

    public static func unchanged(_ text: String, _ cursor: Int) -> ExOutcome {
        ExOutcome(
            text: text, cursor: cursor, effects: [], message: nil, substituted: 0,
            lastSubstitute: nil, deleted: nil, yanked: nil)
    }

    public static func == (a: ExOutcome, b: ExOutcome) -> Bool {
        a.text == b.text && a.cursor == b.cursor && a.effects == b.effects
            && a.message == b.message && a.substituted == b.substituted
            && a.lastSubstitute == b.lastSubstitute && a.deleted?.0 == b.deleted?.0
            && a.deleted?.1 == b.deleted?.1 && a.yanked?.0 == b.yanked?.0
            && a.yanked?.1 == b.yanked?.1
    }
}

// MARK: - Parsing

public func parseEx(_ input: String) throws -> ExCommand {
    var s = input.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix(":") { s.removeFirst() }
    let (range, restRaw) = try parseAddressRange(s)
    let rest = restRaw.trimmingCharacters(in: .whitespaces)
    if rest.isEmpty {
        return .gotoLine(range?.end ?? LineExpr(base: .dot))
    }
    if rest.hasPrefix(">") || rest.hasPrefix("<") {
        return try parseShift(range, rest)
    }
    let alphaEnd =
        rest.unicodeScalars.firstIndex {
            !($0.value >= 65 && $0.value <= 90 || $0.value >= 97 && $0.value <= 122)
        }
        ?? rest.endIndex
    var name = String(rest[..<alphaEnd])
    var args = String(rest[alphaEnd...])
    var force = false
    if name.hasSuffix("!") {
        name.removeLast()
        force = true
    }
    if args.hasPrefix("!") {
        force = true
        args.removeFirst()
    }
    let rawArgs = args
    let trimmedArgs = args.trimmingCharacters(in: .whitespaces)
    func nonempty(_ x: String) -> String? { x.isEmpty ? nil : x }
    switch name {
    case "w", "write":
        if trimmedArgs == "!" || trimmedArgs == "q" { return .quit(force: true) }
        return .write(path: nonempty(trimmedArgs), range: range)
    case "q", "quit":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .quit(force: force)
    case "wq":
        return .writeQuit(
            force: force, onlyIfModified: false, path: nonempty(trimmedArgs), range: range)
    case "x":
        return .writeQuit(
            force: force, onlyIfModified: true, path: nonempty(trimmedArgs), range: range)
    case "e", "edit":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .edit(path: nonempty(trimmedArgs), force: force)
    case "bd", "bde", "bdel", "bdele", "bdelet", "bdelete":
        return .bufferDelete(range: range, name: nonempty(trimmedArgs), force: force)
    case "b", "bu", "buf", "buff", "buffe", "buffer":
        return .bufferSwitch(range: range, name: nonempty(trimmedArgs), force: force)
    case "bn", "bne", "bnex", "bnext": return .bufferNext
    case "bp", "bpr", "bpre", "bprev", "bprevi", "bprevio", "bpreviou", "bprevious":
        return .bufferPrevious
    case "bf", "bfi", "bfir", "bfirs", "bfirst": return .bufferFirst
    case "bl", "bla", "blas", "blast": return .bufferLast
    case "sp", "spl", "spli", "split":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .split(vertical: false, path: nonempty(trimmedArgs))
    case "vs", "vsp", "vspl", "vspli", "vsplit":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .split(vertical: true, path: nonempty(trimmedArgs))
    case "cl", "clo", "clos", "close":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .windowClose
    case "on", "onl", "only":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .windowOnly
    case "tabn", "tabne", "tabnex", "tabnext":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .tabNext
    case "tabp", "tabpr", "tabpre", "tabprev", "tabprevi", "tabprevio", "tabpreviou", "tabprevious":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .tabPrevious
    case "tabf", "tabfi", "tabfir", "tabfirs", "tabfirst":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .tabFirst
    case "tabl", "tabla", "tablas", "tablast":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .tabLast
    case "noh", "nohl", "nohls", "nohlse", "nohlsearch":
        if range != nil { throw VimError.message("E481: No range allowed") }
        return .noHighlight
    case "s", "substitute":
        return try parseSubstitute(range, trimmedArgs)
    case "d", "del", "delete":
        return try parseDelete(range, trimmedArgs)
    case "y", "yank":
        return try .yank(range: range, register: parseRegisterArg(trimmedArgs))
    case "m", "move":
        return try parseMoveCopy(range, trimmedArgs, name, true)
    case "t", "co", "copy":
        return try parseMoveCopy(range, trimmedArgs, name, false)
    case "j", "jo", "joi", "join":
        if !trimmedArgs.isEmpty {
            throw VimError.message("E488: Trailing characters: \(trimmedArgs)")
        }
        return .join(range: range, force: force)
    case "p", "pr", "pri", "prin", "print":
        return try parsePrint(range, trimmedArgs, force)
    case "g", "global":
        return try parseGlobal(range, trimmedArgs, force)
    case "v", "vglobal":
        return try parseGlobal(range, trimmedArgs, true)
    case "norm", "normal":
        let leadingStripped = rawArgs.drop(while: { $0 == " " || $0 == "\t" })
        if leadingStripped.isEmpty { throw VimError.message("E471: Argument required: normal") }
        return .normal(range: range, keys: String(leadingStripped))
    default:
        return .unknown(name: name)
    }
}

func exIsMarkName(_ c: Character) -> Bool {
    c.isASCII && (c.isLetter || c.isNumber || c == "<" || c == ">" || c == "'" || c == "`")
}

func exCommandFollows(_ s: String) -> Bool {
    guard let first = s.first else { return true }
    return first.isASCII && (first.isLetter || first == ">" || first == "<")
}

func parseAddressRange(_ s: String) throws -> (AddressRange?, String) {
    let chars = Array(s)
    var i = 0
    func skipBlank() { while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 } }
    skipBlank()
    if i < chars.count && chars[i] == "%" {
        i += 1
        return (
            AddressRange(start: LineExpr(base: .absolute(1)), end: LineExpr(base: .dollar)),
            String(chars[i...])
        )
    }
    if i < chars.count && chars[i] == "," {
        i += 1
        skipBlank()
        let afterComma = String(chars[i...])
        if let end = try parseLineExpr(chars, &i) {
            return (AddressRange(start: LineExpr(base: .dot), end: end), String(chars[i...]))
        }
        if exCommandFollows(afterComma) {
            return (
                AddressRange(start: LineExpr(base: .dot), end: LineExpr(base: .dot)),
                afterComma
            )
        }
        throw VimError.message("E16: Invalid address")
    }
    guard let first = try parseLineExpr(chars, &i) else {
        return (nil, String(chars[i...]))
    }
    let save = i
    skipBlank()
    if i < chars.count && chars[i] == "," {
        i += 1
        skipBlank()
        let afterComma = String(chars[i...])
        if let second = try parseLineExpr(chars, &i) {
            return (AddressRange(start: first, end: second), String(chars[i...]))
        }
        if exCommandFollows(afterComma) {
            return (AddressRange(start: first, end: LineExpr(base: .dot)), afterComma)
        }
        throw VimError.message("E16: Invalid address")
    }
    i = save
    return (AddressRange(start: first, end: first), String(chars[i...]))
}

func parsePatternAddress(_ chars: [Character], _ i: inout Int, _ delim: Character) throws
    -> LineBase
{
    i += 1
    var pattern = ""
    while i < chars.count {
        let ch = chars[i]
        if ch == "\\" {
            guard i + 1 < chars.count else { throw VimError.message("E16: Invalid address") }
            let next = chars[i + 1]
            if next == delim {
                pattern.append(delim)
            } else {
                pattern.append("\\")
                pattern.append(next)
            }
            i += 2
            continue
        }
        if ch == delim {
            i += 1
            return .pattern(pattern: pattern, backward: delim == "?")
        }
        pattern.append(ch)
        i += 1
    }
    throw VimError.message("E16: Invalid address")
}

func parseLineExpr(_ chars: [Character], _ i: inout Int) throws -> LineExpr? {
    func skipBlank() { while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 } }
    skipBlank()
    guard i < chars.count else { return nil }
    let c = chars[i]
    var base: LineBase?
    if c.isASCII && c.isNumber {
        var digits = ""
        while i < chars.count && chars[i].isASCII && chars[i].isNumber {
            digits.append(chars[i])
            i += 1
        }
        guard let n = UInt32(digits) else { throw VimError.message("E16: Invalid address") }
        base = .absolute(Int(n))
    } else if c == "$" {
        i += 1
        base = .dollar
    } else if c == "." {
        i += 1
        base = .dot
    } else if c == "/" {
        base = try parsePatternAddress(chars, &i, "/")
    } else if c == "?" {
        base = try parsePatternAddress(chars, &i, "?")
    } else if c == "+" || c == "-" {
        base = .dot
    } else if c == "'" || c == "`" {
        i += 1
        guard i < chars.count, exIsMarkName(chars[i]) else {
            throw VimError.message("E16: Invalid address")
        }
        let name = chars[i]
        i += 1
        base = .mark(name)
    } else {
        return nil
    }
    var offset = 0
    while true {
        let save = i
        skipBlank()
        guard i < chars.count, chars[i] == "+" || chars[i] == "-" else {
            i = save
            break
        }
        let sign = chars[i] == "-" ? -1 : 1
        i += 1
        skipBlank()
        var digits = ""
        while i < chars.count && chars[i].isASCII && chars[i].isNumber {
            digits.append(chars[i])
            i += 1
        }
        let n: Int
        if digits.isEmpty {
            n = 1
        } else {
            guard let parsed = Int64(digits) else { throw VimError.message("E16: Invalid address") }
            n = Int(clamping: parsed)
        }
        offset = satAdd(offset, satMul(sign, n))
    }
    return LineExpr(base: base ?? .dot, offset: offset)
}

func parseSubstitute(_ range: AddressRange?, _ argsIn: String) throws -> ExCommand {
    let args = argsIn.trimmingCharacters(in: .whitespaces)
    if args.isEmpty {
        return .substitute(
            range: range, pattern: "", replacement: "", flags: SubFlags(),
            repeatLast: true)
    }
    let chars = Array(args)
    let delim = chars[0]
    if delim.isASCII && (delim.isLetter || delim.isNumber || delim == " " || delim == "\\") {
        throw VimError.message(
            "E146: Regular expressions can only be used with a delimiter: \(delim)")
    }
    var parts: [String] = []
    var cur = ""
    var i = 1
    while i < chars.count {
        let c = chars[i]
        if c == "\\" {
            if i + 1 < chars.count && chars[i + 1] == delim {
                cur.append(delim)
                i += 2
            } else {
                cur.append("\\")
                i += 1
            }
            continue
        }
        if c == delim {
            parts.append(cur)
            cur = ""
            i += 1
            if parts.count == 2 { break }
            continue
        }
        cur.append(c)
        i += 1
    }
    let pattern: String
    let replacement: String
    let flagsStr: String
    if parts.count == 2 {
        pattern = parts[0]
        replacement = parts[1]
        flagsStr = i < chars.count ? String(chars[i...]) : ""
    } else if parts.count == 1 {
        pattern = parts[0]
        replacement = cur
        flagsStr = ""
    } else {
        pattern = cur
        replacement = ""
        flagsStr = ""
    }
    var flags = SubFlags()
    for (idx, f) in Array(flagsStr.trimmingCharacters(in: .whitespaces)).enumerated() {
        switch f {
        case "&" where idx == 0: flags.reuseLast = true
        case "g": flags.global = true
        case "i":
            flags.ignoreCase = true
            flags.caseSensitive = false
        case "I":
            flags.caseSensitive = true
            flags.ignoreCase = false
        case "c": flags.confirm = true
        case "e": flags.suppressError = true
        case "n": flags.countOnly = true
        case "p": flags.printLines = true
        case "#", "l", "r": flags.printLines = true
        default: throw VimError.message("E488: Trailing characters: \(f)")
        }
    }
    return .substitute(
        range: range, pattern: pattern, replacement: replacement,
        flags: flags, repeatLast: false)
}

func parseDelete(_ range: AddressRange?, _ args: String) throws -> ExCommand {
    .delete(range: range, register: try parseRegisterArg(args))
}

func parseRegisterArg(_ argsIn: String) throws -> RegisterName? {
    let args = argsIn.trimmingCharacters(in: .whitespaces)
    if args.isEmpty { return nil }
    let name = args.hasPrefix("\"") ? String(args.dropFirst()) : args
    let chars = Array(name)
    guard chars.count == 1 else {
        throw VimError.message("E488: Trailing characters: \(args)")
    }
    guard let reg = RegisterName.fromChar(chars[0].unicodeScalars.first!) else {
        throw VimError.message("E354: Invalid register name: '\(chars[0])'")
    }
    return reg
}

func parseMoveCopy(_ range: AddressRange?, _ argsIn: String, _ name: String, _ move: Bool) throws
    -> ExCommand
{
    let args = argsIn.trimmingCharacters(in: .whitespaces)
    if args.isEmpty {
        throw VimError.message("E471: Argument required: \(name)")
    }
    let chars = Array(args)
    var i = 0
    guard let dest = try parseLineExpr(chars, &i) else {
        throw VimError.message("E16: Invalid address")
    }
    let rest = String(chars[i...]).trimmingCharacters(in: .whitespaces)
    if !rest.isEmpty {
        throw VimError.message("E488: Trailing characters: \(rest)")
    }
    return move ? .move(range: range, dest: dest) : .copy(range: range, dest: dest)
}

func parseShift(_ range: AddressRange?, _ restIn: String) throws -> ExCommand {
    let chars = Array(restIn)
    let right = chars.first == ">"
    let targetCh: Character = right ? ">" : "<"
    var i = 0
    var times = 0
    while i < chars.count {
        while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 }
        if i < chars.count && chars[i] == targetCh {
            times += 1
            i += 1
        } else {
            break
        }
    }
    let rest = String(chars[i...]).trimmingCharacters(in: .whitespaces)
    if rest.hasPrefix("!") { throw VimError.message("E477: No ! allowed") }
    if !rest.isEmpty { throw VimError.message("E488: Trailing characters: \(rest)") }
    return .shift(range: range, right: right, times: times)
}

func parsePrint(_ range: AddressRange?, _ argsIn: String, _ force: Bool) throws -> ExCommand {
    if force { throw VimError.message("E477: No ! allowed") }
    let args = argsIn.trimmingCharacters(in: .whitespaces)
    if args.isEmpty { return .print(range: range, count: nil) }
    let chars = Array(args)
    var digits = ""
    var i = 0
    while i < chars.count && chars[i].isASCII && chars[i].isNumber {
        digits.append(chars[i])
        i += 1
    }
    if digits.isEmpty { throw VimError.message("E488: Trailing characters: \(args)") }
    let count = Int(digits) ?? Int.max
    let rest = String(chars[i...]).trimmingCharacters(in: .whitespaces)
    if !rest.isEmpty { throw VimError.message("E488: Trailing characters: \(rest)") }
    if count == 0 { throw VimError.message("E939: Positive count required") }
    return .print(range: range, count: count)
}

func parseGlobal(_ range: AddressRange?, _ argsIn: String, _ invert: Bool) throws -> ExCommand {
    let chars = Array(argsIn.drop(while: { $0 == " " || $0 == "\t" }))
    guard let delim = chars.first,
        !(delim.isASCII && (delim.isLetter || delim.isNumber || delim == " " || delim == "\\"))
    else {
        throw VimError.message("E146: Regular expressions can't be delimited by letters")
    }
    var i = 1
    var pattern = ""
    var foundSecond = false
    while i < chars.count {
        let c = chars[i]
        if c == "\\" && i + 1 < chars.count && chars[i + 1] == delim {
            pattern.append(delim)
            i += 2
            continue
        }
        if c == delim {
            foundSecond = true
            i += 1
            break
        }
        pattern.append(c)
        i += 1
    }
    let cmd = foundSecond && i < chars.count ? String(chars[i...]) : ""
    return .global(range: range, pattern: pattern, invert: invert, cmd: cmd)
}

// MARK: - Execution

func patternHaystack(_ chars: VChars) -> String {
    charsToString(chars).replacingOccurrences(of: "\r\n", with: "\n")
}

func matchStartLines(_ re: KestrelRegex.Regex, _ haystack: String, _ lineCount: Int) -> [Int] {
    let scalars = Array(haystack.unicodeScalars)
    let last = max(0, lineCount - 1)
    var starts: [Int] = []
    var pos = 0
    var countedTo = 0
    var line = 0
    while pos <= scalars.count {
        guard let m = re.find(in: haystack, from: pos) else { break }
        let ms = min(max(m.start, 0), scalars.count)
        let me = min(max(m.end, ms), scalars.count)
        if ms > countedTo {
            for k in countedTo..<ms where scalars[k] == "\n" { line += 1 }
        }
        countedTo = ms
        starts.append(min(line, last))
        if ms == me {
            if me < scalars.count { pos = me + 1 } else { break }
        } else if let nl = scalars[ms..<me].firstIndex(of: "\n") {
            pos = nl + 1
        } else {
            pos = me
        }
    }
    return starts
}

func patternAddressLine(
    _ pattern: String, _ backward: Bool, _ cursorLine: Int,
    _ chars: VChars, _ lineCount: Int,
    _ search: inout SearchState
) throws -> Int {
    let effective = pattern.isEmpty ? search.pattern : pattern
    if effective.isEmpty {
        throw VimError.message("E35: No previous regular expression")
    }
    let cursor = min(max(0, cursorLine), max(0, lineCount - 1))
    let options = search.options
    let caseSens = caseSensitivity(effective, options)
    let re = try compileWithCase(effective, caseSens)
    let starts = matchStartLines(re, patternHaystack(chars), lineCount)
    let found: Int?
    if backward {
        found =
            starts.reversed().first(where: { $0 < cursor })
            ?? (options.wrapscan ? starts.reversed().first(where: { $0 >= cursor }) : nil)
    } else {
        found =
            starts.first(where: { $0 > cursor })
            ?? (options.wrapscan ? starts.first(where: { $0 <= cursor }) : nil)
    }
    if let li = found {
        try? search.setPattern(effective, backward ? .backward : .forward)
        return li
    }
    try? search.setPattern(effective, backward ? .backward : .forward)
    if options.wrapscan {
        throw VimError.message("E486: Pattern not found: \(effective)")
    }
    throw VimError.message(
        backward
            ? "E384: Search hit TOP without match for: \(effective)"
            : "E385: Search hit BOTTOM without match for: \(effective)")
}

func resolveNonpatternChecked(
    _ expr: LineExpr, _ cursorLine: Int, _ lineCount: Int,
    _ markLines: [(Character, Int)], mapOverflow: Bool = false
) throws -> Int {
    let last = max(0, lineCount - 1)
    let base: Int
    switch expr.base {
    case .absolute(let n): base = n - 1
    case .dollar: base = last
    case .dot: base = min(cursorLine, last)
    case .mark(let ch):
        base =
            markLines.first(where: { $0.0 == ch }).map { min(max(0, $0.1), last) }
            ?? min(cursorLine, last)
    case .pattern: base = min(cursorLine, last)
    }
    let value = satAdd(base, expr.offset)
    if value < -1 { throw VimError.message("E16: Invalid range") }
    if value > last {
        if mapOverflow { return last }
        throw VimError.message("E16: Invalid range")
    }
    return value
}

func resolveExprSigned(
    _ expr: LineExpr, _ cursorLine: Int, _ chars: VChars,
    _ cursor: Int, _ ctx: ExContext,
    _ search: inout SearchState, mapOverflow: Bool = false
) throws -> Int {
    if case .pattern(let pattern, let backward) = expr.base {
        let lineCount = lineRanges(chars).count
        let curLine = min(lineOf(chars, cursor), max(0, lineCount - 1))
        let line = try patternAddressLine(pattern, backward, curLine, chars, lineCount, &search)
        let last = max(0, lineCount - 1)
        return min(max(0, satAdd(line, expr.offset)), last)
    }
    if expr.missingMark(ctx.marks) != nil {
        throw VimError.message("E20: Mark not set")
    }
    return try resolveNonpatternChecked(
        expr, lineOf(chars, cursor),
        lineRanges(chars).count, ctx.marks, mapOverflow: mapOverflow)
}

func resolveLine(
    _ expr: LineExpr, _ chars: VChars, _ cursor: Int, _ ctx: ExContext,
    _ search: inout SearchState, mapOverflow: Bool = false
) throws -> Int {
    max(
        0,
        try resolveExprSigned(
            expr, lineOf(chars, cursor), chars, cursor, ctx, &search,
            mapOverflow: mapOverflow))
}

func resolveRangeLines(
    _ range: AddressRange?, _ chars: VChars, _ cursor: Int,
    _ ctx: ExContext, _ search: inout SearchState
) throws -> (Int, Int) {
    let lineCount = lineRanges(chars).count
    let last = max(0, lineCount - 1)
    let curLine = min(lineOf(chars, cursor), last)
    guard let r = range else { return (curLine, curLine) }
    let a = try resolveExprSigned(r.start, curLine, chars, cursor, ctx, &search)
    let b = try resolveExprSigned(r.end, curLine, chars, cursor, ctx, &search)
    if a > b { throw VimError.message("E493: Backwards range given") }
    return (max(0, a), max(0, b))
}

public func executeEx(
    _ text: String, _ cursorIn: Int, _ search: inout SearchState,
    _ cmd: ExCommand, _ ctx: ExContext,
    confirm: (Int, String, String) -> Bool = { _, _, _ in true }
) -> ExOutcome {
    let chars = toChars(text)
    let cursor = clampNormalCursor(chars, cursorIn)
    func writePath(_ path: String?) -> String? { path ?? ctx.filename }
    switch cmd {
    case .write(let path, let range):
        do {
            let r = try optionalRange(range, chars, cursor, ctx, &search)
            return ExOutcome(
                text: text, cursor: cursor,
                effects: [.write(path: writePath(path), range: r)],
                message: nil, substituted: 0, lastSubstitute: nil, deleted: nil, yanked: nil)
        } catch {
            var o = ExOutcome.unchanged(text, cursor)
            o.message = (error as? VimError)?.message
            return o
        }
    case .quit(let force):
        if ctx.modified && !force {
            var o = ExOutcome.unchanged(text, cursor)
            o.message = "E37: No write since last change (add ! to override)"
            return o
        }
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.quit]
        return o
    case .writeQuit(let force, let onlyIfModified, let path, let range):
        do {
            let r = try optionalRange(range, chars, cursor, ctx, &search)
            var o = ExOutcome.unchanged(text, cursor)
            o.effects = [
                .writeQuit(
                    onlyIfModified: onlyIfModified, force: force,
                    path: writePath(path), range: r)
            ]
            return o
        } catch {
            var o = ExOutcome.unchanged(text, cursor)
            o.message = (error as? VimError)?.message
            return o
        }
    case .edit(let path, let force):
        let p: String?
        if path == "%" { p = ctx.filename ?? "%" } else { p = path }
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.edit(path: p, force: force)]
        return o
    case .bufferDelete(let range, let name, let force):
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.bufferDelete(range: range, name: name, force: force)]
        return o
    case .bufferSwitch(let range, let name, let force):
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.bufferSwitch(range: range, name: name, force: force)]
        return o
    case .bufferNext, .tabNext:
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command("buffer.nextTab")]
        return o
    case .bufferPrevious, .tabPrevious:
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command("buffer.previousTab")]
        return o
    case .bufferFirst, .tabFirst:
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command("buffer.firstTab")]
        return o
    case .bufferLast, .tabLast:
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command("buffer.lastTab")]
        return o
    case .split(let vertical, let path):
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command(vertical ? "window.splitRight" : "window.splitBelow")]
        if let path = path { o.effects.append(.edit(path: path, force: false)) }
        return o
    case .windowClose:
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command("window.close")]
        return o
    case .windowOnly:
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.command("window.closeOthers")]
        return o
    case .noHighlight:
        search.clearHighlight()
        var o = ExOutcome.unchanged(text, cursor)
        o.effects = [.clearHighlight]
        return o
    case .gotoLine(let expr):
        do {
            let li = try resolveLine(expr, chars, cursor, ctx, &search)
            let ranges = lineRanges(chars)
            var o = ExOutcome.unchanged(text, cursor)
            o.cursor = firstNonblank(chars, ranges[li])
            return o
        } catch {
            var o = ExOutcome.unchanged(text, cursor)
            o.message = (error as? VimError)?.message
            return o
        }
    case .unknown(let name):
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E492: Not an editor command: \(name)"
        return o
    case .delete(let range, let register):
        return executeExDelete(text, cursor, &search, range, register, ctx)
    case .yank(let range, let register):
        return executeExYank(text, cursor, &search, range, register, ctx)
    case .move(let range, let dest):
        return executeExMoveCopy(text, cursor, &search, range, dest, true, ctx)
    case .copy(let range, let dest):
        return executeExMoveCopy(text, cursor, &search, range, dest, false, ctx)
    case .join(let range, let force):
        return executeExJoin(text, cursor, &search, range, force, ctx)
    case .shift(let range, let right, let times):
        return executeExShift(text, cursor, &search, range, right, times, ctx)
    case .print(let range, let count):
        return executeExPrint(text, cursor, &search, range, count, ctx)
    case .global(let range, let pattern, let invert, let cmdStr):
        return executeExGlobal(text, cursor, &search, range, pattern, invert, cmdStr, ctx, confirm)
    case .normal:
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E492: Not an editor command: normal"
        return o
    case .substitute(let range, let pattern, let replacement, let flags, let repeatLast):
        return executeExSubstitute(
            text, cursor, &search, range, pattern, replacement, flags, repeatLast, ctx, confirm)
    }
}

func optionalRange(
    _ range: AddressRange?, _ chars: VChars, _ cursor: Int,
    _ ctx: ExContext, _ search: inout SearchState
) throws -> ClosedRange<Int>? {
    guard let range = range else { return nil }
    let (a, b) = try resolveRangeLines(Optional(range), chars, cursor, ctx, &search)
    return a...b
}

func executeExDelete(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ register: RegisterName?,
    _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    do {
        let (first, last) = try resolveRangeLines(range, chars, cursor, ctx, &search)
        let start = ranges[first].0
        let end = ranges[last].1
        let deleted = sliceToString(chars, start..<end)
        let fullLinewise =
            ranges.count == 1
            ? start..<(chars.count)
            : start..<min(chars.count, end + (last < ranges.count - 1 ? 1 : 0))
        var rest = chars
        var s = start
        var e = end
        if last < ranges.count - 1 {
            e = ranges[last].1 + 1
        } else if first > 0 {
            s = ranges[first].0 - 1
            if s > 0 && chars[s - 1] == "\r" { s -= 1 }
        }
        rest.removeSubrange(min(s, rest.count)..<min(max(s, e), rest.count))
        _ = fullLinewise
        let newRanges = lineRanges(rest)
        let newLine = min(first, max(0, newRanges.count - 1))
        let newCursor = rest.isEmpty ? 0 : firstNonblank(rest, newRanges[newLine])
        return ExOutcome(
            text: charsToString(rest), cursor: newCursor, effects: [],
            message: nil, substituted: 0, lastSubstitute: nil,
            deleted: (register ?? .unnamed, deleted), yanked: nil)
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
}

func executeExYank(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ register: RegisterName?,
    _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    do {
        let (first, last) = try resolveRangeLines(range, chars, cursor, ctx, &search)
        let s = ranges[first].0
        let e = ranges[last].1
        let yanked = sliceToString(chars, s..<e)
        var o = ExOutcome.unchanged(text, cursor)
        o.yanked = (register ?? .unnamed, yanked)
        return o
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
}

func executeExMoveCopy(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ dest: LineExpr, _ move: Bool,
    _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    let curLine = lineOf(chars, cursor)
    func failed(_ message: String) -> ExOutcome {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = message
        return o
    }
    let first: Int
    let last: Int
    if let r = range {
        do {
            let res = try resolveRangeLines(r, chars, cursor, ctx, &search)
            first = res.0
            last = res.1
        } catch {
            return failed((error as? VimError)?.message ?? "\(error)")
        }
    } else {
        first = curLine
        last = curLine
    }
    let pos: Int
    if case .absolute(0) = dest.base {
        let value = dest.offset
        if value < 0 || value > ranges.count { return failed("E16: Invalid range") }
        pos = value
    } else {
        do {
            let line = try resolveLine(dest, chars, cursor, ctx, &search, mapOverflow: false)
            pos = line + 1
        } catch {
            return failed((error as? VimError)?.message ?? "\(error)")
        }
    }
    let clampedPos = min(max(0, pos), ranges.count)
    if move && clampedPos > first && clampedPos <= last + 1 {
        return failed("E134: Cannot move lines into themselves")
    }
    let lines: [String] = ranges.map { sliceToString(chars, $0.0..<$0.1) }
    let block = Array(lines[first...last])
    let count = block.count
    var newLines = lines
    let insertAt: Int
    if move {
        newLines.removeSubrange(first...last)
        insertAt = clampedPos > last + 1 ? clampedPos - count : clampedPos
    } else {
        insertAt = clampedPos
    }
    for (i, line) in block.enumerated() {
        newLines.insert(line, at: insertAt + i)
    }
    let newText = newLines.joined(separator: "\n")
    let newChars = toChars(newText)
    let newRanges = lineRanges(newChars)
    let cursorLine = min(insertAt, newRanges.count - 1)
    return ExOutcome.unchanged(newText, firstNonblank(newChars, newRanges[cursorLine]))
}

func joinSeparator(_ joined: String) -> String {
    let chars = Array(joined)
    var trailingSpaces = 0
    while trailingSpaces < chars.count && chars[chars.count - 1 - trailingSpaces] == " " {
        trailingSpaces += 1
    }
    let beforeTrailing = chars[..<(chars.count - trailingSpaces)]
    let sentenceEnd: Bool = {
        guard let lastNonBlank = beforeTrailing.reversed().first(where: { $0 != " " && $0 != "\t" })
        else {
            return false
        }
        return lastNonBlank == "." || lastNonBlank == "!" || lastNonBlank == "?"
    }()
    if joined.hasSuffix("\t") { return "" }
    if trailingSpaces > 0 {
        return (sentenceEnd && trailingSpaces == 1) ? " " : ""
    }
    return sentenceEnd ? "  " : " "
}

func joinLinesVim(_ segment: [String]) -> String {
    var joined = ""
    var prevBlank = false
    for (i, line) in segment.enumerated() {
        if i == 0 {
            joined = line
            prevBlank = line.allSatisfy { $0 == " " || $0 == "\t" }
            continue
        }
        let seg = String(line.drop(while: { $0 == " " || $0 == "\t" }))
        if seg.isEmpty {
            prevBlank = true
            continue
        }
        if !joined.isEmpty {
            if prevBlank {
                if !(joined.hasSuffix(" ") || joined.hasSuffix("\t")) {
                    joined += " "
                }
            } else {
                joined += joinSeparator(joined)
            }
        }
        joined += seg
        prevBlank = false
    }
    return joined
}

func executeExJoin(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ force: Bool, _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    var first: Int
    var last: Int
    do {
        if let r = range {
            let res = try resolveRangeLines(r, chars, cursor, ctx, &search)
            first = res.0
            last = res.1
        } else {
            let cur = lineOf(chars, cursor)
            first = cur
            last = cur
        }
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message ?? "\(error)"
        return o
    }
    if first == last {
        last = min(first + 1, ranges.count - 1)
    }
    if first == last {
        let curLine = lineOf(chars, cursor)
        let curCol = cursor - ranges[curLine].0
        let (ls, le) = ranges[first]
        let col = le > ls ? min(curCol, le - ls - 1) : 0
        return ExOutcome.unchanged(text, ls + col)
    }
    let lines: [String] = ranges.map { sliceToString(chars, $0.0..<$0.1) }
    let joined = force ? lines[first...last].joined() : joinLinesVim(Array(lines[first...last]))
    var newLines = Array(lines[..<first])
    newLines.append(joined)
    if last + 1 < lines.count { newLines.append(contentsOf: lines[(last + 1)...]) }
    let newText = newLines.joined(separator: "\n")
    let newChars = toChars(newText)
    let newRanges = lineRanges(newChars)
    return ExOutcome.unchanged(
        newText, firstNonblank(newChars, newRanges[min(first, newRanges.count - 1)]))
}

func executeExShift(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ right: Bool, _ times: Int,
    _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    let first: Int
    let last: Int
    do {
        if let r = range {
            let res = try resolveRangeLines(r, chars, cursor, ctx, &search)
            first = res.0
            last = res.1
        } else {
            let cur = lineOf(chars, cursor)
            first = cur
            last = cur
        }
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message ?? "\(error)"
        return o
    }
    let sw = max(1, ctx.shiftwidth)
    let step = satMul(sw, max(1, times))
    var newLines: [String] = ranges.map { sliceToString(chars, $0.0..<$0.1) }
    for li in first...max(first, last) {
        var line = newLines[li]
        if right {
            if !line.isEmpty {
                line = String(repeating: " ", count: step) + line
            }
        } else {
            var cols = 0
            var removeEnd = 0
            let lchars = Array(line)
            var j = 0
            while j < lchars.count && cols < step {
                let c = lchars[j]
                if c == " " {
                    cols += 1
                    removeEnd += 1
                    j += 1
                } else if c == "\t" {
                    cols += sw
                    removeEnd += 1
                    j += 1
                } else {
                    break
                }
            }
            line = String(lchars.dropFirst(removeEnd))
        }
        newLines[li] = line
    }
    let newText = newLines.joined(separator: "\n")
    let newChars = toChars(newText)
    let newRanges = lineRanges(newChars)
    return ExOutcome.unchanged(
        newText, firstNonblank(newChars, newRanges[min(last, newRanges.count - 1)]))
}

func executeExPrint(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ count: Int?, _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    do {
        var (first, last) = try resolveRangeLines(range, chars, cursor, ctx, &search)
        if let count = count {
            first = last
            last = min(satAdd(last, count - 1), ranges.count - 1)
        }
        let lines = (first...last).map { li -> String in
            let (s, e) = ranges[li]
            return sliceToString(chars, s..<e)
        }
        var o = ExOutcome.unchanged(text, cursor)
        o.message = lines.joined(separator: "\n")
        o.cursor = ranges[min(last, ranges.count - 1)].0
        return o
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
}

func executeExGlobal(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ pattern: String, _ invert: Bool,
    _ cmdStr: String, _ ctx: ExContext,
    _ confirm: (Int, String, String) -> Bool
) -> ExOutcome {
    let chars0 = toChars(text)
    let ranges0 = lineRanges(chars0)
    let first: Int
    let last: Int
    do {
        if let r = range {
            let resolved = try resolveRangeLines(r, chars0, cursor, ctx, &search)
            first = resolved.0
            last = resolved.1
        } else {
            first = 0
            last = max(0, ranges0.count - 1)
        }
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
    let patternEff = pattern.isEmpty ? search.pattern : pattern
    if patternEff.isEmpty {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E35: No previous regular expression"
        return o
    }
    let caseSens = caseSensitivity(patternEff, search.options)
    let re: KestrelRegex.Regex
    do {
        re = try compileWithCase(patternEff, caseSens)
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message ?? "\(error)"
        return o
    }
    try? search.setPattern(patternEff, .forward)
    var hasMatch = [Bool](repeating: false, count: ranges0.count)
    for li in matchStartLines(re, patternHaystack(chars0), ranges0.count) {
        if li >= 0 && li < hasMatch.count { hasMatch[li] = true }
    }
    let matched = (first...max(first, last)).filter { hasMatch[$0] != invert }
    if cmdStr.trimmingCharacters(in: .whitespaces).isEmpty {
        let lines = matched.map { li -> String in
            let (s, e) = ranges0[li]
            return sliceToString(chars0, s..<e)
        }
        var o = ExOutcome.unchanged(text, cursor)
        o.message = lines.isEmpty ? nil : lines.joined(separator: "\n")
        o.cursor = matched.last.map { ranges0[$0].0 } ?? cursor
        return o
    }
    let inner: ExCommand
    do {
        inner = try parseEx(cmdStr)
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message ?? "\(error)"
        return o
    }
    switch inner {
    case .normal:
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E492: Not an editor command: normal"
        return o
    case .global:
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E492: Not an editor command: global"
        return o
    default: break
    }
    var curText = text
    var curCursor = cursor
    var effects: [ExEffect] = []
    var deleted: (RegisterName, String)?
    var yanked: (RegisterName, String)?
    var lastSub: String?
    var delta = 0
    for li in matched {
        let curChars = toChars(curText)
        let curRanges = lineRanges(curChars)
        if curRanges.isEmpty { break }
        let target = min(max(0, li + delta), curRanges.count - 1)
        let beforeLines = curRanges.count
        let out = executeEx(curText, curRanges[target].0, &search, inner, ctx, confirm: confirm)
        curText = out.text
        curCursor = out.cursor
        effects.append(contentsOf: out.effects)
        if let d = out.deleted { deleted = d }
        if let y = out.yanked { yanked = y }
        if let s = out.lastSubstitute { lastSub = s }
        let finalChars = toChars(curText)
        let nowLines = lineRanges(finalChars).count
        delta += nowLines - beforeLines
    }
    let finalChars = toChars(curText)
    return ExOutcome(
        text: curText, cursor: clampNormalCursor(finalChars, curCursor),
        effects: effects, message: nil, substituted: 0,
        lastSubstitute: lastSub, deleted: deleted, yanked: yanked)
}

public func expandReplacement(_ groups: [String?], _ template: String) -> String {
    enum Case { case none, upper, lower }
    func mapChar(_ ch: Character, _ region: Case, _ next: inout Case?) -> String {
        let mapped: String
        switch (next, region) {
        case (.upper, _), (_, .upper):
            mapped = String(ch).uppercased()
        case (.lower, _), (_, .lower):
            mapped = String(ch).lowercased()
        default:
            mapped = String(ch)
        }
        next = nil
        return mapped
    }
    func group(_ i: Int) -> String {
        guard i < groups.count, let g = groups[i] else { return "" }
        return g
    }
    var out = ""
    var regionCase = Case.none
    var nextCase: Case?
    func pushText(_ s: String) {
        for ch in s {
            out += mapChar(ch, regionCase, &nextCase)
        }
    }
    let chars = Array(template)
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if c == "&" {
            pushText(group(0))
            i += 1
        } else if c == "\\" {
            guard i + 1 < chars.count else {
                out.append("\\")
                i += 1
                continue
            }
            let d = chars[i + 1]
            i += 2
            if d.isASCII && d.isNumber {
                let idx = Int(String(d)) ?? 0
                pushText(group(idx))
            } else {
                switch d {
                case "u": nextCase = .upper
                case "l": nextCase = .lower
                case "U": regionCase = .upper
                case "L": regionCase = .lower
                case "E": regionCase = .none
                case "r": out.append("\n")
                case "n": out.append("\0")
                default:
                    pushText(String(d))
                }
            }
        } else {
            pushText(String(c))
            i += 1
        }
    }
    return out
}

func resolveReplacementTilde(_ template: String, _ previous: String) -> String {
    let chars = Array(template.unicodeScalars)
    var out = ""
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if c == "\\" {
            out.unicodeScalars.append(c)
            if i + 1 < chars.count {
                out.unicodeScalars.append(chars[i + 1])
                i += 2
            } else {
                i += 1
            }
        } else if c == "~" {
            out += previous
            i += 1
        } else {
            out.unicodeScalars.append(c)
            i += 1
        }
    }
    return out
}

func resolvePatternTilde(_ pattern: String, _ previous: String) -> String {
    enum TildeMode { case magic, veryMagic, noMagic, veryNoMagic }
    func literalPrevious(_ prev: [Unicode.Scalar], _ mode: TildeMode) -> String {
        var out = ""
        for c in prev {
            let escape: Bool
            switch mode {
            case .magic:
                escape = [".", "*", "[", "]", "^", "$", "~", "\\"].contains(c)
            case .veryMagic:
                escape = [
                    ".", "*", "[", "]", "^", "$", "~", "\\", "(", ")", "|", "+", "?", "{", "}",
                ].contains(c)
            case .noMagic:
                escape = ["*", "[", "]", "^", "$", "\\"].contains(c)
            case .veryNoMagic:
                escape = c == "\\"
            }
            if escape { out.append("\\") }
            out.unicodeScalars.append(c)
        }
        return out
    }
    let prev = Array(previous.unicodeScalars)
    let cs = Array(pattern.unicodeScalars)
    var mode = TildeMode.magic
    var out = ""
    var inClass = false
    var classFirst = false
    var i = 0
    while i < cs.count {
        let c = cs[i]
        i += 1
        if inClass {
            out.unicodeScalars.append(c)
            if c == "\\" {
                if i < cs.count {
                    out.unicodeScalars.append(cs[i])
                    i += 1
                }
            } else if c == "]" && !classFirst {
                inClass = false
            }
            classFirst = false
            continue
        }
        if c == "\\" {
            if i < cs.count {
                let d = cs[i]
                i += 1
                switch d {
                case "v":
                    mode = .veryMagic
                    out += "\\v"
                case "V":
                    mode = .veryNoMagic
                    out += "\\V"
                case "m":
                    mode = .magic
                    out += "\\m"
                case "M":
                    mode = .noMagic
                    out += "\\M"
                case "~":
                    if mode == .noMagic || mode == .veryNoMagic {
                        out += literalPrevious(prev, mode)
                    } else {
                        out += "~"
                    }
                default:
                    out.append("\\")
                    out.unicodeScalars.append(d)
                }
            } else {
                out.append("\\")
            }
        } else if c == "[" && mode != .veryNoMagic {
            inClass = true
            classFirst = true
            out.append("[")
            if i < cs.count && cs[i] == "^" {
                out.append("^")
                i += 1
            }
        } else if c == "~" && (mode == .magic || mode == .veryMagic) {
            out += literalPrevious(prev, mode)
        } else {
            out.unicodeScalars.append(c)
        }
    }
    return out
}

func mergeReusedFlags(
    _ flagsIn: SubFlags,
    last: (String, String, SubFlags)?
) -> SubFlags {
    if !flagsIn.reuseLast { return flagsIn }
    var flags = flagsIn
    flags.reuseLast = false
    guard let (_, _, prev) = last else { return flags }
    flags.global = flags.global || prev.global
    flags.confirm = flags.confirm || prev.confirm
    flags.suppressError = flags.suppressError || prev.suppressError
    flags.countOnly = flags.countOnly || prev.countOnly
    flags.printLines = flags.printLines || prev.printLines
    if !flags.ignoreCase && !flags.caseSensitive {
        flags.ignoreCase = prev.ignoreCase
        flags.caseSensitive = prev.caseSensitive
    }
    return flags
}

func executeExSubstitute(
    _ text: String, _ cursorIn: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ patternIn: String, _ replacementIn: String,
    _ flagsIn: SubFlags, _ repeatLast: Bool, _ ctx: ExContext,
    _ confirm: (Int, String, String) -> Bool
) -> ExOutcome {
    var chars = toChars(text)
    let ranges = lineRanges(chars)
    let pattern: String
    let replacement: String
    let flags: SubFlags
    let remember: String
    if repeatLast {
        guard let body = ctx.lastSubstitute, let parsed = parseSubstituteBody(body) else {
            var o = ExOutcome.unchanged(text, cursorIn)
            o.message = "E35: No previous substitute"
            return o
        }
        var f = parsed.2
        f.reuseLast = false
        pattern = parsed.0
        replacement = parsed.1
        flags = f
        remember = substituteBodyString(pattern, replacement, flags)
    } else {
        let parsedLast = ctx.lastSubstitute.flatMap(parseSubstituteBody)
        let previous = parsedLast?.1 ?? ""
        let resolvedPattern = resolvePatternTilde(patternIn, previous)
        let resolvedReplacement = resolveReplacementTilde(replacementIn, previous)
        pattern = resolvedPattern
        replacement = resolvedReplacement
        flags = mergeReusedFlags(flagsIn, last: parsedLast)
        remember = substituteBodyString(pattern, replacement, flags)
    }
    let (first, last): (Int, Int)
    do {
        let resolved = try resolveRangeLines(range, chars, cursorIn, ctx, &search)
        first = resolved.0
        last = resolved.1
    } catch {
        var o = ExOutcome.unchanged(text, cursorIn)
        o.message = (error as? VimError)?.message
        return o
    }
    let effectivePattern = pattern.isEmpty ? search.pattern : pattern
    if effectivePattern.isEmpty {
        var o = ExOutcome.unchanged(text, cursorIn)
        o.message = "E35: No previous regular expression"
        return o
    }
    let cs: CaseSensitivity
    if flags.caseSensitive {
        cs = .sensitive
    } else if flags.ignoreCase {
        cs = .insensitive
    } else {
        cs = caseSensitivity(effectivePattern, search.options)
    }
    let re: KestrelRegex.Regex
    do {
        re = try compileWithCase(effectivePattern, cs)
    } catch {
        var o = ExOutcome.unchanged(text, cursorIn)
        o.message = (error as? VimError)?.message ?? "\(error)"
        return o
    }
    struct Planned {
        var start: Int
        var end: Int
        var repl: String
        var accept: Bool
    }
    var plans: [(Int, [Planned])] = []
    var matchNo = 0
    var counted = 0
    for li in first...max(first, last) {
        let (ls, le) = ranges[li]
        let fullLine = sliceToString(chars, ls..<le)
        let hadCr = le > ls && chars[le - 1] == "\r" && le < chars.count && chars[le] == "\n"
        let lineText = hadCr ? String(fullLine.dropLast()) : fullLine
        let matches = re.findAll(in: lineText)
        var planned: [Planned] = []
        for (idx, m) in matches.enumerated() {
            if !flags.global && idx > 0 { break }
            matchNo += 1
            var groups: [String?] = []
            for gi in 0..<m.captures.count {
                groups.append(m.captures[gi]?.text)
            }
            let repl = expandReplacement(groups, replacement)
            let accept = flags.confirm ? confirm(matchNo, m.text, repl) : true
            if flags.countOnly { counted += 1 }
            planned.append(Planned(start: m.start, end: m.end, repl: repl, accept: accept))
        }
        plans.append((li, planned))
    }
    var substituted = counted
    var printed: [String] = []
    var lastChangedLine: Int?
    if !flags.countOnly {
        for (li, planned) in plans.reversed() {
            let (ls, le) = ranges[li]
            let fullLine = sliceToString(chars, ls..<le)
            let hadCr = le > ls && chars[le - 1] == "\r" && le < chars.count && chars[le] == "\n"
            let lineChars = toChars(hadCr ? String(fullLine.dropLast()) : fullLine)
            var rebuilt = VChars()
            var lastScalar = 0
            var count = 0
            for m in planned where m.accept {
                let s = min(m.start, lineChars.count)
                let e = min(max(s, m.end), lineChars.count)
                if lastScalar < s { rebuilt.append(contentsOf: lineChars[lastScalar..<s]) }
                rebuilt.append(contentsOf: toChars(m.repl))
                lastScalar = e
                count += 1
                lastChangedLine = max(lastChangedLine ?? li, li)
            }
            if count > 0 {
                if lastScalar < lineChars.count {
                    rebuilt.append(contentsOf: lineChars[lastScalar...])
                }
                substituted += count
                let rebuiltStr = charsToString(rebuilt)
                if flags.printLines { printed.append(rebuiltStr) }
                var finalChars = rebuilt
                if hadCr { finalChars.append("\r") }
                chars.replaceSubrange(ls..<le, with: finalChars)
            }
        }
        printed.reverse()
    }
    if substituted == 0 && !flags.countOnly {
        try? search.setPattern(effectivePattern, .forward)
        var o = ExOutcome.unchanged(text, cursorIn)
        o.message = flags.suppressError ? nil : "E486: Pattern not found: \(effectivePattern)"
        o.lastSubstitute = remember
        return o
    }
    try? search.setPattern(effectivePattern, .forward)
    let newCursor: Int
    if let li = lastChangedLine {
        let newRanges = lineRanges(chars)
        let idx = min(li, newRanges.count - 1)
        newCursor = firstNonblank(chars, newRanges[idx])
    } else {
        newCursor = cursorIn
    }
    var o = ExOutcome(
        text: charsToString(chars),
        cursor: flags.countOnly ? cursorIn : newCursor,
        effects: [], message: nil, substituted: substituted,
        lastSubstitute: remember, deleted: nil, yanked: nil)
    if flags.countOnly {
        o.message = String(substituted)
    } else if flags.printLines {
        o.message = printed.joined(separator: "\n")
    }
    return o
}

func parseSubstituteBody(_ body: String) -> (String, String, SubFlags)? {
    guard let cmd = try? parseEx("s\(body)"), case .substitute(_, let p, let r, let f, _) = cmd
    else {
        return nil
    }
    return (p, r, f)
}

func substituteBodyString(_ pattern: String, _ replacement: String, _ flags: SubFlags) -> String {
    var f = ""
    if flags.global { f.append("g") }
    if flags.caseSensitive {
        f.append("I")
    } else if flags.ignoreCase {
        f.append("i")
    }
    if flags.confirm { f.append("c") }
    if flags.suppressError { f.append("e") }
    if flags.countOnly { f.append("n") }
    if flags.printLines { f.append("p") }
    func esc(_ s: String) -> String { s.replacingOccurrences(of: "/", with: "\\/") }
    return "/\(esc(pattern))/\(esc(replacement))/\(f)"
}
