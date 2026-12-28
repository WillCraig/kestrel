// Problem matchers: turn streamed compiler output into structured Problems
// linked to file:line:col locations. The matching core lives in Blood
// (`Packages/KestrelTasksBlood`, C ABI `kestrel_tasks_*`); this file keeps
// the public Swift API and marshals records across the FFI boundary.
import Foundation
import KestrelTasksBlood

/// How severe a `Problem` is.
public enum Severity: String, Equatable, Hashable, Sendable {
    case error
    case warning
    case note

    /// Wire/UI spelling: `error`, `warning`, or `note`.
    public var asString: String {
        rawValue
    }
}

/// Which toolchain's matcher produced a `Problem`.
public enum MatcherKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case rust
    case swift
    case clang
    case tsc
    case python
    case java

    public static let all: [MatcherKind] = MatcherKind.allCases

    /// Short lowercase name for menus/logs (`rust`, `swift`, ...).
    public var name: String {
        rawValue
    }

    var index: Int {
        switch self {
        case .rust: return 0
        case .swift: return 1
        case .clang: return 2
        case .tsc: return 3
        case .python: return 4
        case .java: return 5
        }
    }

    /// The matcher set appropriate for a task program.
    public static func forProgram(_ program: String) -> [MatcherKind] {
        var base: String
        if let slash = program.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            base = String(program[program.index(after: slash)...])
        } else {
            base = program
        }
        base = asciiLower(base)
        switch base {
        case "cargo", "rustc", "rust-analyzer":
            return [.rust]
        case "swift", "swiftc", "xcodebuild":
            return [.swift]
        case "cc", "c++", "cpp", "clang", "clang++", "gcc", "g++", "make", "cmake", "ctest",
            "ld":
            return [.clang]
        case "tsc", "bun", "node", "npm", "npx", "deno", "pnpm", "yarn":
            return [.tsc]
        case "python", "python3", "pytest", "py", "pyright":
            return [.python]
        case "java", "javac", "gradle", "gradlew", "mvn":
            return [.java]
        default:
            var core = base
            while let last = core.unicodeScalars.last,
                (last.value >= 0x30 && last.value <= 0x39) || last == "."
                    || last == "-" || last == "_"
            {
                core.unicodeScalars.removeLast()
            }
            while core.hasSuffix(".bat") { core.removeLast(4) }
            while core.hasSuffix(".exe") { core.removeLast(4) }
            if core != base {
                return forProgram(core)
            }
            return MatcherKind.all
        }
    }

    /// The matcher kind implied by a source-file extension.
    static func fromExtension(_ path: String) -> MatcherKind? {
        let ext: String
        if let dot = path.lastIndex(of: ".") {
            ext = String(path[path.index(after: dot)...])
        } else {
            ext = path
        }
        for scalar in ext.unicodeScalars {
            let v = scalar.value
            let alnum = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            if !alnum && scalar != "+" {
                return nil
            }
        }
        switch asciiLower(ext) {
        case "rs": return .rust
        case "swift": return .swift
        case "c", "cc", "cpp", "cxx", "c++", "h", "hh", "hpp", "hxx", "m", "mm", "s", "ld":
            return .clang
        case "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs": return .tsc
        case "py", "pyi": return .python
        case "java", "kt", "kts", "scala": return .java
        default: return nil
        }
    }
}

func asciiLower(_ s: String) -> String {
    var out = ""
    for scalar in s.unicodeScalars {
        if scalar.value >= 0x41 && scalar.value <= 0x5A,
            let lowered = Unicode.Scalar(scalar.value + 32)
        {
            out.unicodeScalars.append(lowered)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

/// One compiler/runtime diagnostic matched in streamed output.
public struct Problem: Equatable, Sendable {
    public var severity: Severity
    /// Diagnostic text (severity prefix and location stripped).
    public var message: String
    /// File path as written by the toolchain.
    public var file: String?
    /// 1-based line, when the toolchain reported one.
    public var line: UInt32?
    /// 1-based char column, when reported.
    public var col: UInt32?
    /// Machine code when present: rustc `E0308`, tsc `TS2322`, clang `-W...`.
    public var code: String?
    /// Matcher that produced this problem.
    public var kind: MatcherKind
    /// Following context lines, capped by the parser.
    public var context: [String]

    public init(
        severity: Severity,
        message: String,
        file: String? = nil,
        line: UInt32? = nil,
        col: UInt32? = nil,
        code: String? = nil,
        kind: MatcherKind,
        context: [String] = []
    ) {
        self.severity = severity
        self.message = message
        self.file = file
        self.line = line
        self.col = col
        self.code = code
        self.kind = kind
        self.context = context
    }

    /// Whether this problem is anchored to a file.
    public var hasLocation: Bool {
        file != nil && line != nil
    }

    static func make(_ severity: Severity, _ message: String, _ kind: MatcherKind) -> Problem {
        Problem(severity: severity, message: message, kind: kind)
    }

    static func located(
        severity: Severity, message: String, kind: MatcherKind,
        file: String, line: UInt32?, col: UInt32?
    ) -> Problem {
        var p = Problem.make(severity, message, kind)
        if line == 0 && file == "<unknown>" {
            p.file = nil
        } else {
            p.file = file
        }
        p.line = (line ?? 0) > 0 ? line : nil
        p.col = (p.line != nil && (col ?? 0) > 0) ? col : nil
        return p
    }
}

// MARK: - String helpers (shared with sibling KestrelTasks files)

func dropLeadingWS(_ s: String) -> String {
    guard let idx = s.firstIndex(where: { !$0.isWhitespace }) else { return "" }
    return String(s[idx...])
}

func dropTrailingWS(_ s: String) -> String {
    var end = s.endIndex
    while end > s.startIndex {
        let prev = s.index(before: end)
        if s[prev].isWhitespace {
            end = prev
        } else {
            break
        }
    }
    return String(s[..<end])
}

func trimBothWS(_ s: String) -> String {
    dropTrailingWS(dropLeadingWS(s))
}

// MARK: - Display width for column conversion
// Kept in Swift for parity tests; the streaming matcher itself runs in Blood.

func unicodeDisplayWidth(_ scalar: Unicode.Scalar) -> Int {
    let cp = scalar.value
    if cp < 0x20 || (cp >= 0x7F && cp < 0xA0) {
        return 0
    }
    if (0x0300...0x036F).contains(cp) || (0x0483...0x0489).contains(cp)
        || (0x0591...0x05BD).contains(cp) || cp == 0x05BF
        || (0x05C1...0x05C2).contains(cp) || (0x05C4...0x05C7).contains(cp)
        || (0x0610...0x061A).contains(cp) || (0x064B...0x065F).contains(cp)
        || cp == 0x0670 || (0x06D6...0x06DC).contains(cp) || cp == 0x0E31
        || (0x0E34...0x0E3A).contains(cp) || (0x0E47...0x0E4E).contains(cp)
        || (0x1AB0...0x1AFF).contains(cp) || (0x1DC0...0x1DFF).contains(cp)
        || (0x20D0...0x20F0).contains(cp) || (0xFE00...0xFE0F).contains(cp)
        || (0xFE20...0xFE2F).contains(cp) || (0x200C...0x200D).contains(cp)
        || (0xE0100...0xE01EF).contains(cp)
    {
        return 0
    }
    if (0x1100...0x115F).contains(cp) || (0x2329...0x232A).contains(cp)
        || (0x2E80...0x303E).contains(cp) || (0x3040...0xA4CF).contains(cp)
        || (0xAC00...0xD7A3).contains(cp) || (0xF900...0xFAFF).contains(cp)
        || (0xFE10...0xFE19).contains(cp) || (0xFE30...0xFE6F).contains(cp)
        || (0xFF00...0xFF60).contains(cp) || (0xFFE0...0xFFE6).contains(cp)
        || (0x1F300...0x1F64F).contains(cp) || (0x1F680...0x1F6FF).contains(cp)
        || (0x1F900...0x1F9FF).contains(cp) || (0x1FA70...0x1FAFF).contains(cp)
        || (0x20000...0x2FFFD).contains(cp) || (0x30000...0x3FFFD).contains(cp)
    {
        return 2
    }
    return 1
}

func displayCharWidth(_ c: Unicode.Scalar, before: Int) -> Int {
    if c == "\t" {
        return 8 - (before % 8)
    }
    return unicodeDisplayWidth(c)
}

private func scalarUtf8Width(_ c: Unicode.Scalar) -> Int {
    let v = c.value
    if v < 0x80 { return 1 }
    if v < 0x800 { return 2 }
    if v < 0x10000 { return 3 }
    return 4
}

private func scalarUtf16Width(_ c: Unicode.Scalar) -> Int {
    c.value > 0xFFFF ? 2 : 1
}

/// The unit a toolchain printed its column in.
enum PrintedColUnit: Equatable {
    case display
    case byte
    case utf16
}

func printedColToCharCol(source: String, printed: UInt32, unit: PrintedColUnit) -> UInt32 {
    let target = Int(printed == 0 ? 0 : printed - 1)
    var acc = 0
    var index: UInt32 = 0
    for c in source.unicodeScalars {
        if acc >= target {
            return index + 1
        }
        switch unit {
        case .display:
            acc += displayCharWidth(c, before: acc)
        case .byte:
            acc += scalarUtf8Width(c)
        case .utf16:
            acc += scalarUtf16Width(c)
        }
        if acc > target {
            return index + 1
        }
        index += 1
    }
    return index + 1
}

func javacCaretCharCol(snippet: String, caretLine: String) -> UInt32? {
    guard let at = caretLine.firstIndex(of: "^") else { return nil }
    let prefix = caretLine[..<at]
    let caretUtf16 = prefix.utf16.count
    let charLen = snippet.unicodeScalars.count
    let totalUtf16 = snippet.utf16.count
    if caretUtf16 >= totalUtf16 {
        return UInt32(charLen + 1)
    }
    var offset = 0
    var index = 0
    for c in snippet.unicodeScalars {
        if offset >= caretUtf16 {
            return UInt32(index + 1)
        }
        offset += scalarUtf16Width(c)
        if caretUtf16 < offset {
            return UInt32(index + 1)
        }
        index += 1
    }
    return UInt32(charLen + 1)
}

// MARK: - Blood FFI bridge

enum TasksBlood {
    typealias Fn = (
        UnsafePointer<UInt8>, Int, UInt64, UInt64,
        UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<UInt32>, Int
    ) -> Int32

    /// Two-pass call: query the payload size, then fill an exact buffer.
    /// Returns the callee status (0 ok, 1 parse error, 2 retry) and payload.
    static func call(_ fn: Fn, input: [UInt8], arg1: UInt64 = 0, arg2: UInt64 = 0) -> (Int32, [UInt8]) {
        var needed: UInt32 = 0
        let emptyIn = UnsafePointer<UInt8>(bitPattern: 1)!
        let emptyOut = UnsafeMutablePointer<UInt8>(bitPattern: 1)!
        func invoke(_ out: UnsafeMutablePointer<UInt8>, _ outLen: Int) -> Int32 {
            input.withUnsafeBufferPointer { inp in
                let ptr = inp.baseAddress ?? emptyIn
                return withUnsafeMutablePointer(to: &needed) { np in
                    fn(ptr, inp.count, arg1, arg2, out, outLen, np, 1)
                }
            }
        }
        var status = invoke(emptyOut, 0)
        var buffer = [UInt8](repeating: 0, count: Int(needed))
        if needed > 0 {
            status = buffer.withUnsafeMutableBufferPointer { out in
                invoke(out.baseAddress ?? emptyOut, out.count)
            }
            if status == 2 {
                buffer = [UInt8](repeating: 0, count: Int(needed))
                status = buffer.withUnsafeMutableBufferPointer { out in
                    invoke(out.baseAddress ?? emptyOut, out.count)
                }
            }
        }
        return (status, buffer)
    }

    static func stripAnsi(_ s: String) -> String {
        let bytes = Array(s.utf8)
        if !bytes.contains(0x1B) { return s }
        let (_, payload) = call(kestrel_tasks_strip_ansi, input: bytes)
        return String(decoding: payload, as: UTF8.self)
    }

    static func parseProblems(text: String, mask: UInt64, finish: Bool) -> [Problem] {
        let (_, payload) = call(
            kestrel_tasks_parse_problems, input: Array(text.utf8),
            arg1: mask, arg2: finish ? 1 : 0)
        var reader = PayloadReader(bytes: payload)
        let count = reader.u32()
        var problems: [Problem] = []
        problems.reserveCapacity(Int(count))
        for _ in 0..<count {
            let sevRaw = reader.u8()
            let severity: Severity = sevRaw == 1 ? .warning : sevRaw == 2 ? .note : .error
            let kind = MatcherKind.allCases[Int(reader.u8())]
            let file = reader.optField()
            let hasLine = reader.u8() != 0
            let lineRaw = hasLine ? reader.u32() : 0
            let hasCol = reader.u8() != 0
            let colRaw = hasCol ? reader.u32() : 0
            let code = reader.optField()
            let message = reader.field()
            let ctxCount = reader.u32()
            var context: [String] = []
            context.reserveCapacity(Int(ctxCount))
            for _ in 0..<ctxCount { context.append(reader.field()) }
            problems.append(Problem(
                severity: severity, message: message, file: file,
                line: hasLine ? lineRaw : nil, col: hasCol ? colRaw : nil,
                code: code, kind: kind, context: context))
        }
        return problems
    }
}

struct PayloadReader {
    let bytes: [UInt8]
    var pos: Int = 0

    mutating func u8() -> UInt8 {
        guard pos < bytes.count else { return 0 }
        defer { pos += 1 }
        return bytes[pos]
    }

    mutating func u32() -> UInt32 {
        le32()
    }

    mutating func field() -> String {
        let len = Int(le32())
        guard len > 0, pos + len <= bytes.count else { pos = min(pos + len, bytes.count); return "" }
        let slice = bytes[pos..<(pos + len)]
        pos += len
        return String(decoding: slice, as: UTF8.self)
    }

    mutating func optField() -> String? {
        u8() != 0 ? field() : nil
    }

    private mutating func le32() -> UInt32 {
        let b0 = UInt32(u8())
        let b1 = UInt32(u8())
        let b2 = UInt32(u8())
        let b3 = UInt32(u8())
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }
}

/// Strips ANSI escape sequences from a line of compiler output.
public func stripAnsi(_ s: String) -> String {
    TasksBlood.stripAnsi(s)
}

// MARK: - Streaming parser

/// Streaming problem matcher. Fed chunks accumulate; each complete-line
/// prefix is re-matched by the Blood core with `finish=false`, so problems
/// surface exactly when their line completes, for any chunk split. The
/// Blood calls are stateless (no shared state, no lock held across FFI),
/// so one parser may be used from a single owner at a time.
public struct ProblemParser {
    private let mask: UInt64
    private var buffer: String = ""
    private var emittedCount: Int = 0
    private var lastPrefixLen: Int = -1
    private var finishedFlag: Bool = false
    public private(set) var problems: [Problem] = []

    /// A parser recognising only `kinds`.
    public init(kinds: [MatcherKind]) {
        var mask: UInt64 = 0
        for kind in kinds { mask |= 1 << UInt64(kind.index) }
        self.mask = mask
    }

    /// A parser with every matcher enabled (auto-detect per line).
    public init() {
        self.init(kinds: MatcherKind.all)
    }

    /// A parser restricted to `MatcherKind.forProgram`'s set.
    public static func forProgram(_ program: String) -> ProblemParser {
        ProblemParser(kinds: MatcherKind.forProgram(program))
    }

    /// Whether `kind` is enabled in this parser.
    public func isEnabled(_ kind: MatcherKind) -> Bool {
        (mask & (1 << UInt64(kind.index))) != 0
    }

    /// Drops the partial line, pending multi-line state, and all matched problems.
    public mutating func reset() {
        buffer = ""
        emittedCount = 0
        lastPrefixLen = -1
        finishedFlag = false
        problems = []
    }

    /// Feeds one streamed chunk; returns the problems completed by this chunk.
    public mutating func feed(_ chunk: String) -> [Problem] {
        buffer += chunk
        finishedFlag = false
        return drainCompleteLines()
    }

    /// Feeds one complete line (no trailing `\n` needed).
    public mutating func feedLine(_ line: String) -> [Problem] {
        buffer += line
        buffer += "\n"
        finishedFlag = false
        return drainCompleteLines()
    }

    /// Flushes the partial line and any pending multi-line diagnostic.
    public mutating func finish() -> [Problem] {
        finishedFlag = true
        let parsed = TasksBlood.parseProblems(text: buffer, mask: mask, finish: true)
        problems = parsed
        let fresh = parsed.count > emittedCount ? Array(parsed[emittedCount...]) : []
        emittedCount = parsed.count
        lastPrefixLen = buffer.utf8.count
        return fresh
    }

    private mutating func drainCompleteLines() -> [Problem] {
        guard let lastNewline = buffer.lastIndex(of: "\n") else { return [] }
        let prefixLen = buffer.utf8.distance(from: buffer.utf8.startIndex, to: lastNewline) + 1
        if prefixLen == lastPrefixLen { return [] }
        lastPrefixLen = prefixLen
        let prefix = String(decoding: Array(buffer.utf8.prefix(prefixLen)), as: UTF8.self)
        let parsed = TasksBlood.parseProblems(text: prefix, mask: mask, finish: false)
        if parsed.count < emittedCount {
            // Only reachable when feeding again after finish(); keep the
            // already-reported (finished) problems as canonical.
            return []
        }
        problems = parsed
        let fresh = Array(parsed[emittedCount...])
        emittedCount = parsed.count
        return fresh
    }
}

/// Parses every problem in a complete output text.
public func parseProblems(_ text: String) -> [Problem] {
    TasksBlood.parseProblems(text: text, mask: 0b111111, finish: true)
}
