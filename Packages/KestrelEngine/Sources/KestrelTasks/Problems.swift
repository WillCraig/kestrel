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
        var dummy: UInt8 = 0
        func invoke(_ out: UnsafeMutablePointer<UInt8>, _ outLen: Int) -> Int32 {
            input.withUnsafeBufferPointer { inp in
                let ptr = inp.baseAddress ?? &dummy
                return withUnsafeMutablePointer(to: &needed) { np in
                    fn(ptr, inp.count, arg1, arg2, out, outLen, np, 1)
                }
            }
        }
        var status = invoke(&dummy, 0)
        var buffer = [UInt8](repeating: 0, count: Int(needed))
        status = buffer.withUnsafeMutableBufferPointer { out in
            invoke(out.baseAddress ?? &dummy, out.count)
        }
        if status == 2 {
            buffer = [UInt8](repeating: 0, count: Int(needed))
            status = buffer.withUnsafeMutableBufferPointer { out in
                invoke(out.baseAddress ?? &dummy, out.count)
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
            let lineRaw = reader.u32()
            let hasCol = reader.u8() != 0
            let colRaw = reader.u32()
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
        let prefix = String(buffer.utf8.prefix(prefixLen))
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
