// Port of core/crates/vim/src/ex.rs (parser, range resolution and
// command execution subset).
import Foundation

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
        return try parseMoveCopy(range, trimmedArgs, true)
    case "t", "co", "copy":
        return try parseMoveCopy(range, trimmedArgs, false)
    case "j", "jo", "joi", "join":
        if !trimmedArgs.isEmpty {
            throw VimError.message("E488: Trailing characters: \(trimmedArgs)")
        }
        return .join(range: range, force: force)
    case "p", "pr", "pri", "prin", "print":
        return try parsePrint(range, trimmedArgs, force)
    case "g", "global":
        return try parseGlobal(range, trimmedArgs, force || false)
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

func parseAddressRange(_ s: String) throws -> (AddressRange?, String) {
    let chars = Array(s)
    var i = 0
    func skipBlank() { while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 } }
    skipBlank()
    if i < chars.count && chars[i] == "%" {
        i += 1
        let start = LineExpr(base: .absolute(1))
        let end = LineExpr(base: .dollar)
        skipBlank()
        return (AddressRange(start: start, end: end), String(chars[i...]))
    }
    if i < chars.count && chars[i] == "," {
        i += 1
        let rest = String(chars[i...])
        return (
            AddressRange(start: LineExpr(base: .absolute(1)), end: LineExpr(base: .dollar)), rest
        )
    }
    guard let first = try parseLineExpr(chars, &i) else {
        return (nil, String(chars[i...]))
    }
    skipBlank()
    if i < chars.count && (chars[i] == "," || chars[i] == ";") {
        i += 1
        skipBlank()
        if let second = try parseLineExpr(chars, &i) {
            skipBlank()
            return (AddressRange(start: first, end: second), String(chars[i...]))
        }
        return (AddressRange(start: first, end: first), String(chars[i...]))
    }
    return (AddressRange(start: first, end: first), String(chars[i...]))
}

func parseLineExpr(_ chars: [Character], _ i: inout Int) throws -> LineExpr? {
    func skipBlank() { while i < chars.count && (chars[i] == " " || chars[i] == "\t") { i += 1 } }
    skipBlank()
    guard i < chars.count else { return nil }
    var base: LineBase?
    let c = chars[i]
    if c.isNumber {
        var n = 0
        while i < chars.count && chars[i].isNumber {
            let d = Int(String(chars[i])) ?? 0
            if n > (Int.max - d) / 10 { n = Int.max } else { n = n * 10 + d }
            i += 1
        }
        base = .absolute(n)
    } else if c == "$" {
        i += 1
        base = .dollar
    } else if c == "." {
        i += 1
        base = .dot
    } else if c == "'" || c == "`" {
        i += 1
        guard i < chars.count else { throw VimError.message("E20: Mark not set") }
        let name = chars[i]
        i += 1
        base = .mark(name)
    } else if c == "/" || c == "?" {
        let backward = c == "?"
        i += 1
        var pat = ""
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count {
                pat.append(chars[i])
                pat.append(chars[i + 1])
                i += 2
                continue
            }
            if chars[i] == c {
                i += 1
                break
            }
            pat.append(chars[i])
            i += 1
        }
        base = .pattern(
            pattern: pat.replacingOccurrences(of: "\\\(c)", with: String(c)), backward: backward)
    } else if c == "+" || c == "-" {
        base = .dot
    } else {
        return nil
    }
    var offset = 0
    while i < chars.count {
        if chars[i] == "+" || chars[i] == "-" {
            let sign = chars[i] == "+" ? 1 : -1
            i += 1
            var n = 0
            var any = false
            while i < chars.count && chars[i].isNumber {
                let d = Int(String(chars[i])) ?? 0
                if n > (Int.max - d) / 10 { n = Int.max } else { n = n * 10 + d }
                i += 1
                any = true
            }
            offset = satAdd(offset, satMul(sign, any ? n : 1))
        } else if chars[i] == " " || chars[i] == "\t" {
            var j = i
            while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
            if j < chars.count && (chars[j] == "+" || chars[j] == "-") {
                i = j
            } else {
                break
            }
        } else {
            break
        }
    }
    return LineExpr(base: base ?? .dot, offset: offset)
}

func parseSubstitute(_ range: AddressRange?, _ args: String) throws -> ExCommand {
    if args.isEmpty {
        return .substitute(
            range: range, pattern: "", replacement: "", flags: SubFlags(), repeatLast: true)
    }
    let chars = Array(args)
    let delim = chars[0]
    var parts: [String] = []
    var cur = ""
    var i = 1
    while i < chars.count {
        if chars[i] == "\\" && i + 1 < chars.count {
            if chars[i + 1] == delim {
                cur.append(delim)
            } else {
                cur.append(chars[i])
                cur.append(chars[i + 1])
            }
            i += 2
            continue
        }
        if chars[i] == delim {
            parts.append(cur)
            cur = ""
            i += 1
            if parts.count == 2 { break }
            continue
        }
        cur.append(chars[i])
        i += 1
    }
    if parts.isEmpty { throw VimError.message("E471: Argument required") }
    if parts.count == 1 { parts.append("") }
    if parts.count < 2 { parts.append("") }
    let pattern = parts[0]
    let replacement = parts[1]
    var flagsStr = ""
    if i < chars.count { flagsStr = String(chars[i...]).trimmingCharacters(in: .whitespaces) }
    var flags = SubFlags()
    for (idx, ch) in flagsStr.enumerated() {
        switch ch {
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
        case "&": if idx == 0 { flags.reuseLast = true }
        default: throw VimError.message("E488: Trailing characters: \(flagsStr)")
        }
    }
    return .substitute(
        range: range, pattern: pattern, replacement: replacement,
        flags: flags, repeatLast: false)
}

func parseDelete(_ range: AddressRange?, _ args: String) throws -> ExCommand {
    let reg = parseRegisterArg(args)
    if !args.isEmpty {
        let leftover = args.replacingOccurrences(of: "\"", with: "").replacingOccurrences(
            of: " ", with: "")
        if leftover.count > 1 { throw VimError.message("E488: Trailing characters: \(args)") }
    }
    return .delete(range: range, register: reg)
}

func parseRegisterArg(_ args: String) -> RegisterName? {
    let t = args.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return nil }
    var nameStr = t
    if nameStr.hasPrefix("\"") { nameStr.removeFirst() }
    guard let sc = nameStr.unicodeScalars.first, nameStr.unicodeScalars.count >= 1 else {
        return nil
    }
    return RegisterName.fromChar(sc)
}

func parseMoveCopy(_ range: AddressRange?, _ args: String, _ move: Bool) throws -> ExCommand {
    let chars = Array(args)
    var i = 0
    guard let dest = try parseLineExpr(chars, &i),
        i >= chars.count || String(chars[i...]).trimmingCharacters(in: .whitespaces).isEmpty
    else {
        throw VimError.message("E14: Invalid address")
    }
    return move ? .move(range: range, dest: dest) : .copy(range: range, dest: dest)
}

func parseShift(_ range: AddressRange?, _ rest: String) throws -> ExCommand {
    let trimmed = rest.trimmingCharacters(in: .whitespaces)
    let right = trimmed.hasPrefix(">")
    let ch: Character = right ? ">" : "<"
    var times = 0
    for c in trimmed {
        if c == ch {
            times += 1
        } else if c == " " || c == "\t" {
            continue
        } else {
            throw VimError.message("E488: Trailing characters: \(trimmed)")
        }
    }
    if times == 0 { throw VimError.message("E471: Argument required") }
    return .shift(range: range, right: right, times: times)
}

func parsePrint(_ range: AddressRange?, _ args: String, _ force: Bool) throws -> ExCommand {
    if force { throw VimError.message("E477: No ! allowed") }
    if args.isEmpty { return .print(range: range, count: nil) }
    guard let n = Int(args), n > 0 else {
        throw VimError.message("E488: Trailing characters: \(args)")
    }
    return .print(range: range, count: n)
}

func parseGlobal(_ range: AddressRange?, _ args: String, _ invert: Bool) throws -> ExCommand {
    if args.isEmpty { throw VimError.message("E35: No previous regular expression") }
    let chars = Array(args)
    let delim = chars[0]
    var i = 1
    var pat = ""
    while i < chars.count {
        if chars[i] == "\\" && i + 1 < chars.count {
            pat.append(chars[i])
            pat.append(chars[i + 1])
            i += 2
            continue
        }
        if chars[i] == delim {
            i += 1
            break
        }
        pat.append(chars[i])
        i += 1
    }
    let cmd = i < chars.count ? String(chars[i...]) : ""
    return .global(range: range, pattern: pat, invert: invert, cmd: cmd)
}

// MARK: - Execution

func resolveLine(
    _ expr: LineExpr, _ chars: VChars, _ cursor: Int, _ ctx: ExContext,
    _ search: inout SearchState
) throws -> Int {
    if expr.missingMark(ctx.marks) != nil { throw VimError.message("E20: Mark not set") }
    if case .pattern(let pat, let backward) = expr.base {
        let effective = pat.isEmpty ? search.pattern : pat
        if effective.isEmpty { throw VimError.message("E35: No previous regular expression") }
        let caseSens = caseSensitivity(effective, search.options)
        let re = try compileWithCase(effective, caseSens)
        let text = charsToString(chars)
        let matches = allMatchesInString(re, text)
        let lineCount = lineRanges(chars).count
        let cursorLine = lineOf(chars, cursor)
        var starts: [Int] = []
        for m in matches {
            let li = lineOf(chars, m.start)
            if starts.last != li { starts.append(min(li, lineCount - 1)) }
        }
        let found: Int?
        if backward {
            found =
                starts.last(where: { $0 < cursorLine })
                ?? (search.options.wrapscan ? starts.last(where: { $0 >= cursorLine }) : nil)
        } else {
            found =
                starts.first(where: { $0 > cursorLine })
                ?? (search.options.wrapscan ? starts.first(where: { $0 <= cursorLine }) : nil)
        }
        try? search.setPattern(effective, backward ? .backward : .forward)
        guard let li = found else {
            if search.options.wrapscan {
                throw VimError.message("E486: Pattern not found: \(effective)")
            }
            throw VimError.message(
                backward
                    ? "E384: Search hit TOP without match for: \(effective)"
                    : "E385: Search hit BOTTOM without match for: \(effective)")
        }
        let last = max(0, lineCount - 1)
        return min(max(0, li + expr.offset), last)
    }
    let last = max(0, lineRanges(chars).count - 1)
    let base: Int
    switch expr.base {
    case .absolute(let n): base = n - 1
    case .dollar: base = last
    case .dot: base = min(lineOf(chars, cursor), last)
    case .mark(let ch):
        base =
            ctx.marks.first(where: { $0.0 == ch }).map { min(max(0, $0.1), last) }
            ?? min(lineOf(chars, cursor), last)
    case .pattern: base = min(lineOf(chars, cursor), last)
    }
    let v = satAdd(base, expr.offset)
    if v < -1 || v > last { throw VimError.message("E16: Invalid range") }
    return max(0, v)
}

func resolveRangeLines(
    _ range: AddressRange?, _ chars: VChars, _ cursor: Int,
    _ ctx: ExContext, _ search: inout SearchState
) throws -> (Int, Int) {
    let lineCount = lineRanges(chars).count
    let last = max(0, lineCount - 1)
    guard let r = range else {
        let li = min(lineOf(chars, cursor), last)
        return (li, li)
    }
    let a = try resolveLine(r.start, chars, cursor, ctx, &search)
    let b = try resolveLine(r.end, chars, cursor, ctx, &search)
    if a > b { throw VimError.message("E493: Backwards range given") }
    return (a, b)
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
    do {
        let (first, last) = try resolveRangeLines(range, chars, cursor, ctx, &search)
        let destLine = try resolveLine(dest, chars, cursor, ctx, &search)
        var lines = ranges.map { range -> String in
            let (s, e) = range
            return String(String.UnicodeScalarView(chars[s..<e]))
        }
        let block = Array(lines[first...last])
        if move { lines.removeSubrange(first...last) }
        // Insert after destLine (adjusted for removed lines).
        var target = destLine + 1
        if move && destLine >= last {
            target -= (last - first + 1)
        } else if move && destLine >= first {
            target = first
        }
        target = min(max(0, target), lines.count)
        lines.insert(contentsOf: block, at: target)
        let newText = lines.joined(separator: "\n")
        let newChars = toChars(newText)
        var o = ExOutcome.unchanged(newText, min(cursor, newChars.count))
        if move {
            o.cursor = clampNormalCursor(
                newChars,
                lineRanges(newChars)[min(target, max(0, lineRanges(newChars).count - 1))].0)
        }
        return o
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
}

func joinLinesVim(_ segments: [String]) -> String {
    var joined = ""
    for (i, segIn) in segments.enumerated() {
        if i == 0 {
            joined = segIn
        } else {
            let trimmed = String(segIn.drop(while: { $0 == " " || $0 == "\t" }))
            if !joined.isEmpty && !joined.hasSuffix(" ") && !joined.hasSuffix("\t")
                && !trimmed.isEmpty
            {
                joined +=
                    joined.hasSuffix(".") || joined.hasSuffix("!") || joined.hasSuffix("?")
                    ? "  " : " "
            }
            joined += trimmed
        }
    }
    return joined
}

func executeExJoin(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ force: Bool, _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    let ranges = lineRanges(chars)
    let last = max(0, ranges.count - 1)
    let firstLine: Int
    let lastLine: Int
    do {
        if let r = range {
            let resolved = try resolveRangeLines(r, chars, cursor, ctx, &search)
            firstLine = resolved.0
            lastLine = resolved.1 == resolved.0 ? min(firstLine + 1, last) : resolved.1
        } else {
            let cur = min(lineOf(chars, cursor), last)
            firstLine = cur
            lastLine = min(cur + 1, last)
        }
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
    if lastLine <= firstLine {
        return ExOutcome.unchanged(text, cursor)
    }
    let segments = (firstLine...lastLine).map { li -> String in
        let (s, e) = ranges[li]
        return sliceToString(chars, s..<contentEnd(chars, e))
    }
    let joined: String
    if force {
        joined = segments.joined()
    } else {
        joined = joinLinesVim(segments)
    }
    var out = Array(chars[..<ranges[firstLine].0])
    out.append(contentsOf: toChars(joined))
    out.append(contentsOf: chars[contentEnd(chars, ranges[lastLine].1)...])
    let cursorPos = min(ranges[firstLine].0 + joined.unicodeScalars.count, out.count)
    return ExOutcome.unchanged(charsToString(out), clampNormalCursor(out, cursorPos))
}

func executeExShift(
    _ text: String, _ cursor: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ right: Bool, _ times: Int,
    _ ctx: ExContext
) -> ExOutcome {
    let chars = toChars(text)
    do {
        let (first, last) = try resolveRangeLines(range, chars, cursor, ctx, &search)
        var out = chars
        let op: Operator = right ? .indentRight : .indentLeft
        var changed = false
        for _ in 0..<max(1, times) {
            changed = shiftLines(&out, first, last, op, ctx.shiftwidth) || changed
        }
        _ = changed
        let ranges = lineRanges(out)
        var o = ExOutcome.unchanged(charsToString(out), clampNormalCursor(out, cursor))
        o.cursor = firstNonblank(out, ranges[min(last, ranges.count - 1)])
        return o
    } catch {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = (error as? VimError)?.message
        return o
    }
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
    let chars = toChars(text)
    let lineCount = lineRanges(chars).count
    let first: Int
    let lastLine: Int
    do {
        if let r = range {
            let resolved = try resolveRangeLines(r, chars, cursor, ctx, &search)
            first = resolved.0
            lastLine = resolved.1
        } else {
            first = 0
            lastLine = lineCount - 1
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
    guard let re = try? compileWithCase(patternEff, caseSens) else {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "invalid pattern"
        return o
    }
    try? search.setPattern(patternEff, .forward)
    let hay: String = charsToString(chars).replacingOccurrences(of: "\r\n", with: "\n")
    let matches = allMatchesInString(re, hay)
    var marked = Set<Int>()
    for m in matches { marked.insert(min(lineOf(chars, m.start), lineCount - 1)) }
    let matched = (first...lastLine).filter { marked.contains($0) != invert }
    if cmdStr.trimmingCharacters(in: .whitespaces).isEmpty {
        let lines = matched.map { li -> String in
            let (s, e) = lineRanges(chars)[li]
            return sliceToString(chars, s..<e)
        }
        var o = ExOutcome.unchanged(text, cursor)
        o.message = lines.isEmpty ? nil : lines.joined(separator: "\n")
        o.cursor = matched.last.map { lineRanges(chars)[$0].0 } ?? cursor
        return o
    }
    guard let inner = try? parseEx(cmdStr) else {
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E492: Not an editor command: \(cmdStr)"
        return o
    }
    switch inner {
    case .normal, .global:
        var o = ExOutcome.unchanged(text, cursor)
        o.message = "E492: Not an editor command: \(cmdStr)"
        return o
    default: break
    }
    var curText = text
    var curCursor = cursor
    var delta = 0
    var deleted: (RegisterName, String)?
    var yanked: (RegisterName, String)?
    var lastSub: String?
    for li in matched {
        let curRanges = lineRanges(toChars(curText))
        if curRanges.isEmpty { break }
        let target = min(max(0, li + delta), curRanges.count - 1)
        let out = executeEx(curText, curRanges[target].0, &search, inner, ctx, confirm: confirm)
        curText = out.text
        curCursor = out.cursor
        if let d = out.deleted { deleted = d }
        if let y = out.yanked { yanked = y }
        if let s = out.lastSubstitute { lastSub = s }
        let nowLines = lineRanges(toChars(curText)).count
        delta += nowLines - curRanges.count
    }
    return ExOutcome(
        text: curText, cursor: clampNormalCursor(toChars(curText), curCursor),
        effects: [], message: nil, substituted: 0, lastSubstitute: lastSub,
        deleted: deleted, yanked: yanked)
}

public func expandReplacement(_ groups: [String?], _ template: String) -> String {
    let chars = Array(template)
    var out = ""
    var i = 0
    var mode = 0  // 0 none, 1 upper, 2 lower, 3 upperNext, 4 lowerNext
    func emit(_ s: String) {
        switch mode {
        case 1: out += s.uppercased()
        case 2: out += s.lowercased()
        case 3:
            if let first = s.first {
                out += String(first).uppercased()
                out += String(s.dropFirst())
            }
            mode = 0
        case 4:
            if let first = s.first {
                out += String(first).lowercased()
                out += String(s.dropFirst())
            }
            mode = 0
        default: out += s
        }
    }
    while i < chars.count {
        let c = chars[i]
        if c == "&" {
            emit(groups.first.flatMap { $0 } ?? "")
            i += 1
            continue
        }
        if c == "\\" && i + 1 < chars.count {
            let n = chars[i + 1]
            i += 2
            switch n {
            case "0": emit(groups.first.flatMap { $0 } ?? "")
            case "1"..."9":
                let idx = Int(String(n)) ?? 0
                emit(idx < groups.count ? (groups[idx] ?? "") : "")
            case "u": mode = 3
            case "l": mode = 4
            case "U": mode = 1
            case "L": mode = 2
            case "E", "e": mode = 0
            case "r": emit("\n")
            case "n": emit("\0")
            case "&": emit("&")
            case "\\": emit("\\")
            case "t": emit("\t")
            default:
                emit(String(n))
            }
            continue
        }
        if c == "~" {
            emit("")
            i += 1
            continue
        }
        emit(String(c))
        i += 1
    }
    return out
}

func executeExSubstitute(
    _ text: String, _ cursorIn: Int, _ search: inout SearchState,
    _ range: AddressRange?, _ patternIn: String, _ replacementIn: String,
    _ flagsIn: SubFlags, _ repeatLast: Bool, _ ctx: ExContext,
    _ confirm: (Int, String, String) -> Bool
) -> ExOutcome {
    var chars = toChars(text)
    let ranges = lineRanges(chars)
    var flags = flagsIn
    var pattern = patternIn
    var replacement = replacementIn
    var remember: String?
    if repeatLast {
        guard let body = ctx.lastSubstitute, let parsed = parseSubstituteBody(body) else {
            var o = ExOutcome.unchanged(text, cursorIn)
            o.message = "E35: No previous substitute"
            return o
        }
        pattern = parsed.0
        replacement = parsed.1
        flags = parsed.2
        flags.reuseLast = false
    } else {
        if let body = ctx.lastSubstitute, let parsed = parseSubstituteBody(body) {
            if flags.reuseLast {
                let prev = parsed.2
                flags.global = flags.global || prev.global
                if !flags.caseSensitive && !flags.ignoreCase {
                    flags.ignoreCase = prev.ignoreCase
                    flags.caseSensitive = prev.caseSensitive
                }
                flags.confirm = flags.confirm || prev.confirm
                flags.suppressError = flags.suppressError || prev.suppressError
                flags.countOnly = flags.countOnly || prev.countOnly
                flags.printLines = flags.printLines || prev.printLines
                flags.reuseLast = false
            }
        }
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
    guard let re = try? compileWithCase(effectivePattern, cs) else {
        var o = ExOutcome.unchanged(text, cursorIn)
        o.message = "invalid pattern"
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
    for li in first...last {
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
    var body = "/\(pattern)/\(replacement)/"
    if flags.global { body += "g" }
    if flags.ignoreCase { body += "i" }
    if flags.caseSensitive { body += "I" }
    if flags.confirm { body += "c" }
    if flags.suppressError { body += "e" }
    if flags.countOnly { body += "n" }
    if flags.printLines { body += "p" }
    return body
}
