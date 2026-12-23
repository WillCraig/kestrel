// Ported from core/crates/tasks/src/problems.rs
// Problem matchers: turn streamed compiler output into structured Problems
// linked to file:line:col locations.
import Foundation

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
            let alnum =
                (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A)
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

// MARK: - String helpers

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

func dropLeadingSpacesTabs(_ s: String) -> String {
    var idx = s.startIndex
    while idx < s.endIndex && (s[idx] == " " || s[idx] == "\t") {
        idx = s.index(after: idx)
    }
    return String(s[idx...])
}

func dropLeadingSpaces(_ s: String) -> String {
    var idx = s.startIndex
    while idx < s.endIndex && s[idx] == " " {
        idx = s.index(after: idx)
    }
    return String(s[idx...])
}

func stripPrefixStr(_ s: String, _ prefix: String) -> String? {
    guard s.hasPrefix(prefix) else { return nil }
    return String(s.dropFirst(prefix.count))
}

func stripSuffixStr(_ s: String, _ suffix: String) -> String? {
    guard s.hasSuffix(suffix) else { return nil }
    return String(s.dropLast(suffix.count))
}

func scalarsString(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
    var s = ""
    s.unicodeScalars.append(contentsOf: scalars)
    return s
}

func leadingASCIIDigits(_ s: String) -> String {
    var out = ""
    for ch in s {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1,
            scalar.value >= 0x30 && scalar.value <= 0x39
        else { break }
        out.append(ch)
    }
    return out
}

func leadingDigits(_ s: String) -> (UInt32, Int)? {
    let digits = leadingASCIIDigits(s)
    if digits.isEmpty { return nil }
    guard let value = UInt32(digits) else { return nil }
    return (value, digits.count)
}

func isASCIIDigits(_ s: String) -> Bool {
    if s.isEmpty { return false }
    for b in s.utf8 where !(b >= 0x30 && b <= 0x39) { return false }
    return true
}

// MARK: - ANSI stripping

/// Strips ANSI escape sequences from a line of compiler output.
public func stripAnsi(_ s: String) -> String {
    let bytes = Array(s.utf8)
    if !bytes.contains(0x1B) {
        return s
    }
    func isCharBoundary(_ i: Int) -> Bool {
        if i == 0 || i == bytes.count { return true }
        return (bytes[i] & 0xC0) != 0x80
    }
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
        if bytes[i] != 0x1B {
            while i < bytes.count && !isCharBoundary(i) {
                i += 1
            }
            let start = i
            while i < bytes.count && bytes[i] != 0x1B {
                i += 1
            }
            out.append(contentsOf: bytes[start..<i])
            continue
        }
        i += 1  // consume ESC
        if i >= bytes.count {
            break
        }
        switch bytes[i] {
        case 0x5B:  // '['
            i += 1
            while i < bytes.count && !(bytes[i] >= 0x40 && bytes[i] <= 0x7E) {
                i += 1
            }
            i = min(i + 1, bytes.count)
        case 0x5D:  // ']'
            i += 1
            while i < bytes.count && bytes[i] != 0x07 && bytes[i] != 0x1B {
                i += 1
            }
            if i < bytes.count && bytes[i] == 0x1B {
                i += 1
            }
            i = min(i + 1, bytes.count)
        case 0x28, 0x29, 0x2A, 0x2B, 0x2D, 0x2E, 0x2F:  // ( ) * + - . /
            i = min(i + 2, bytes.count)
        default:
            i += 1
        }
    }
    return String(decoding: out, as: UTF8.self)
}

// MARK: - Display width for column conversion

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

// MARK: - Parser state

struct PendingDiag {
    var severity: Severity
    var message: String
    var code: String?
}

struct PythonTrace {
    var frames: [(String, UInt32)] = []
    var context: [String] = []
}

struct JavaTrace {
    var header: String
    var frames: [(String, UInt32)] = []
    var enclosing: [(String, UInt32)] = []
    var bare: Bool
}

struct PendingJavac {
    var problem: Problem
    var snippet: String?
}

struct PendingClang {
    var problem: Problem
    var printedCol: UInt32
    var gutterSource: String?
    var gutterRaw: String?
    var candidate: String?
}

struct PendingTscSnippet {
    var problem: Problem
    var printedCol: UInt32
    var snippet: String?
    var snippetRaw: String?
}

struct GradleBlock {
    var lines: [String] = []
    var task: String?
}

struct JunitFailure {
    var test: String?
    var exception: String?
    var code: String?
}

struct TscLocation {
    var file: String
    var line: UInt32?
    var col: UInt32?
}

struct GradleWhere {
    var file: String
    var line: UInt32
    var col: UInt32?
}

struct ColonDiag {
    var severity: Severity
    var message: String
    var code: String?
    var file: String?
    var line: UInt32?
    var col: UInt32?
    var kind: MatcherKind?
}

/// Cap on context lines retained per problem.
let MAX_CONTEXT_LINES = 16

/// Streaming problem matcher.
public struct ProblemParser {
    var enabled: [Bool]
    /// Incomplete trailing line (raw, ANSI not yet stripped).
    var partial: String = ""
    var pending: PendingDiag?
    var pendingTsc: TscLocation?
    var python: PythonTrace?
    var java: JavaTrace?
    var gradleBlock: GradleBlock?
    var junit: JunitFailure?
    var scriptLine: UInt32?
    var gradleWhere: GradleWhere?
    var rustContext: Int?
    var pendingJavac: PendingJavac?
    var pendingClang: PendingClang?
    var pendingTscSnippet: PendingTscSnippet?
    public private(set) var problems: [Problem] = []

    /// A parser recognising only `kinds`.
    public init(kinds: [MatcherKind]) {
        var enabled = [Bool](repeating: false, count: 6)
        for k in kinds {
            enabled[k.index] = true
        }
        self.enabled = enabled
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
        enabled[kind.index]
    }

    /// Drops the partial line, pending multi-line state, and all matched problems.
    public mutating func reset() {
        partial = ""
        pending = nil
        pendingTsc = nil
        python = nil
        java = nil
        gradleBlock = nil
        junit = nil
        scriptLine = nil
        gradleWhere = nil
        rustContext = nil
        pendingJavac = nil
        pendingClang = nil
        pendingTscSnippet = nil
        problems = []
    }

    /// Feeds one streamed chunk; returns the problems completed by this chunk.
    public mutating func feed(_ chunk: String) -> [Problem] {
        var done: [Problem] = []
        for scalar in chunk.unicodeScalars {
            if scalar == "\n" {
                let line = partial
                partial = ""
                processLine(line, &done)
            } else {
                partial.unicodeScalars.append(scalar)
            }
        }
        return done
    }

    /// Feeds one complete line (no trailing `\n` needed).
    public mutating func feedLine(_ line: String) -> [Problem] {
        var done: [Problem] = []
        processLine(line, &done)
        return done
    }

    /// Flushes the partial line and any pending multi-line diagnostic.
    public mutating func finish() -> [Problem] {
        var done: [Problem] = []
        if !partial.isEmpty {
            let line = partial
            partial = ""
            processLine(line, &done)
        }
        flushPending(&done)
        flushJavac(&done)
        flushClang(&done)
        flushTscSnippet(&done)
        if let trace = python {
            python = nil
            emitPython(trace, exception: nil, &done)
        }
        if let trace = java {
            java = nil
            if !(trace.bare && trace.frames.isEmpty) {
                emitJava(trace, &done)
            }
        }
        if let block = gradleBlock {
            gradleBlock = nil
            emitGradleBlock(block, &done)
        }
        flushJunit(&done)
        scriptLine = nil
        return done
    }

    private func enabledKind(_ kind: MatcherKind) -> Bool {
        enabled[kind.index]
    }

    private func fallbackKind() -> MatcherKind {
        for kind in MatcherKind.all where enabled[kind.index] {
            return kind
        }
        return .rust
    }

    private mutating func emit(_ problem: Problem, _ done: inout [Problem]) {
        var prob = problem
        if prob.kind == .java {
            if let whereLoc = gradleWhere {
                gradleWhere = nil
                if prob.file == nil {
                    prob.file = whereLoc.file
                    prob.line = whereLoc.line > 0 ? whereLoc.line : nil
                    if let c = whereLoc.col, c > 0, prob.line != nil {
                        prob.col = c
                    } else {
                        prob.col = nil
                    }
                }
            }
        }
        problems.append(prob)
        done.append(prob)
    }

    private mutating func flushPending(_ done: inout [Problem]) {
        if let p = pending {
            pending = nil
            if !isSummary(p.message) && enabledKind(.rust) {
                var prob = Problem.make(p.severity, p.message, .rust)
                prob.code = p.code
                emit(prob, &done)
            }
        }
        pendingTsc = nil
    }

    private mutating func holdOrEmitJavac(_ problem: Problem, _ done: inout [Problem]) {
        let holdable =
            problem.kind == .java && problem.col == nil && problem.line != nil
            && (problem.file.map { asciiLower($0).hasSuffix(".java") } ?? false)
        if holdable {
            gradleWhere = nil
            pendingJavac = PendingJavac(problem: problem, snippet: nil)
        } else {
            emit(problem, &done)
        }
    }

    private mutating func flushJavac(_ done: inout [Problem]) {
        if let held = pendingJavac {
            pendingJavac = nil
            emit(held.problem, &done)
        }
    }

    private mutating func holdClang(_ problem: Problem) {
        pendingClang = PendingClang(
            problem: problem,
            printedCol: problem.col ?? 0,
            gutterSource: nil,
            gutterRaw: nil,
            candidate: nil
        )
    }

    private mutating func flushClang(_ done: inout [Problem]) {
        guard let held = pendingClang else { return }
        pendingClang = nil
        var prob = held.problem
        let candidate: String?
        if let source = held.gutterSource {
            prob.col = printedColToCharCol(
                source: source, printed: held.printedCol, unit: .display)
            prob.context = [held.gutterRaw ?? ""]
            candidate = nil
        } else {
            candidate = held.candidate
        }
        emit(prob, &done)
        if let candidate {
            processLine(candidate, &done)
        }
    }

    private mutating func emitClangAtCaret(_ caretLine: String, _ done: inout [Problem]) {
        guard let held = pendingClang else { return }
        pendingClang = nil
        var prob = held.problem
        let source: String
        let raw: String
        let unit: PrintedColUnit
        if let gutterSource = held.gutterSource {
            source = gutterSource
            raw = held.gutterRaw ?? ""
            unit = .display
        } else {
            let candidate = held.candidate ?? ""
            source = candidate
            raw = candidate
            unit = candidate.contains("\t") ? .display : .byte
        }
        prob.col = printedColToCharCol(source: source, printed: held.printedCol, unit: unit)
        prob.context = [raw, dropTrailingWS(caretLine)]
        emit(prob, &done)
    }

    private mutating func holdOrEmitTsc(_ problem: Problem, _ done: inout [Problem]) {
        if let printedCol = problem.col {
            pendingTscSnippet = PendingTscSnippet(
                problem: problem,
                printedCol: printedCol,
                snippet: nil,
                snippetRaw: nil
            )
        } else {
            emit(problem, &done)
        }
    }

    private mutating func flushTscSnippet(_ done: inout [Problem]) {
        if let held = pendingTscSnippet {
            pendingTscSnippet = nil
            emit(held.problem, &done)
        }
    }

    private mutating func emitPython(
        _ trace: PythonTrace, exception: String?, _ done: inout [Problem]
    ) {
        if !enabledKind(.python) || trace.frames.isEmpty { return }
        let (file, line) = trace.frames.last!
        let message = exception ?? "Python traceback"
        var prob = Problem.located(
            severity: .error, message: message, kind: .python,
            file: file, line: line, col: nil)
        prob.context = Array(trace.context.prefix(MAX_CONTEXT_LINES))
        emit(prob, &done)
    }

    private mutating func emitJava(_ trace: JavaTrace, _ done: inout [Problem]) {
        if !enabledKind(.java) { return }
        let prob: Problem
        if let (file, line) = trace.frames.first {
            prob = Problem.located(
                severity: .error, message: trace.header, kind: .java,
                file: file, line: line, col: nil)
        } else {
            prob = Problem.make(.error, trace.header, .java)
        }
        emit(prob, &done)
    }

    private mutating func emitScriptCaret(_ trimmed: String, _ done: inout [Problem]) {
        let n = scriptLine
        scriptLine = nil
        if !enabledKind(.java) { return }
        let afterRaw: String
        if let at = trimmed.range(of: "^", options: .backwards) {
            afterRaw = dropTrailingWS(dropLeadingWS(String(trimmed[at.upperBound...])))
        } else {
            afterRaw = ""
        }
        let message = afterRaw.isEmpty ? "script compilation error" : afterRaw
        var prob = Problem.make(.error, message, .java)
        prob.line = (n ?? 0) > 0 ? n : nil
        emit(prob, &done)
    }

    private mutating func emitGradleBlock(_ block: GradleBlock, _ done: inout [Problem]) {
        if !enabledKind(.java) || block.lines.isEmpty { return }
        var prob = Problem.make(.error, block.lines.joined(separator: " "), .java)
        prob.code = block.task
        emit(prob, &done)
    }

    private mutating func flushJunit(_ done: inout [Problem]) {
        guard let j = junit else { return }
        junit = nil
        if !enabledKind(.java) { return }
        if let exception = j.exception {
            let message: String
            if let test = j.test {
                message = "\(test): \(exception)"
            } else {
                message = exception
            }
            var prob = Problem.make(.error, message, .java)
            prob.code = j.code
            emit(prob, &done)
        }
    }

    /// Core per-line state machine. `raw` excludes the `\n`.
    private mutating func processLine(_ raw: String, _ done: inout [Problem]) {
        let strippedRaw = stripAnsi(raw)
        var scalars = Array(strippedRaw.unicodeScalars)
        if scalars.last == "\r" {
            scalars.removeLast()
        }
        let line: String
        if let at = scalars.lastIndex(of: "\r") {
            line = scalarsString(scalars[(at + 1)...])
        } else {
            line = scalarsString(scalars[...])
        }
        let trimmed = trimBothWS(line)
        if trimmed.isEmpty {
            flushPending(&done)
            flushJavac(&done)
            flushClang(&done)
            let tscAwaitingSnippet = pendingTscSnippet?.snippet == nil
            if !tscAwaitingSnippet {
                flushTscSnippet(&done)
            }
            if let trace = java {
                java = nil
                if !trace.frames.isEmpty {
                    emitJava(trace, &done)
                }
            }
            flushJunit(&done)
            scriptLine = nil
            rustContext = nil
            return
        }

        // --- inside a Python traceback ---------------------------------
        if python != nil {
            if let (file, ln) = parsePythonFrame(trimmed) {
                python?.frames.append((file, ln))
                return
            }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let count = python?.context.count, count < MAX_CONTEXT_LINES {
                    python?.context.append(dropTrailingWS(line))
                }
                return
            }
            let trace = python!
            python = nil
            emitPython(trace, exception: dropTrailingWS(line), &done)
            if line.hasPrefix("Traceback (most recent call last):") {
                python = PythonTrace()
            }
            return
        }

        // --- inside a JUnit failure report ------------------------------
        if junit != nil {
            let terminator =
                trimmed.hasPrefix("> Task") || trimmed.hasPrefix("FAILURE:")
                || trimmed.hasPrefix("BUILD ") || trimmed == "* What went wrong:"
                || isJunitSummaryLine(trimmed) || isJavaExceptionHeader(line)
            if terminator {
                flushJunit(&done)
            } else if let (cls, loc) = parseJavaFrameFull(trimmed) {
                if let (file, ln) = loc,
                    !isFrameworkClass(cls),
                    MatcherKind.fromExtension(file) == .java
                {
                    let j = junit!
                    junit = nil
                    let message: String
                    switch (j.test, j.exception) {
                    case (let test?, let ex?):
                        message = "\(test): \(ex)"
                    case (_, let ex?):
                        message = ex
                    case (let test?, nil):
                        message = test
                    default:
                        message = "JUnit failure"
                    }
                    var prob = Problem.located(
                        severity: .error, message: message, kind: .java,
                        file: file, line: ln, col: nil)
                    prob.code = j.code
                    emit(prob, &done)
                    return
                } else {
                    return
                }
            } else if junit?.exception == nil {
                if let (code, exception, file, ln) = parseJunitShortException(trimmed) {
                    let j = junit!
                    junit = nil
                    let message = j.test.map { "\($0): \(exception)" } ?? exception
                    var prob = Problem.located(
                        severity: .error, message: message, kind: .java,
                        file: file, line: ln, col: nil)
                    prob.code = code
                    emit(prob, &done)
                    return
                }
                if let (code, message) = parseJunitException(trimmed) {
                    var j = junit!
                    j.exception = message
                    j.code = code
                    junit = j
                    return
                } else if line.hasPrefix(" ") || line.hasPrefix("\t") {
                    return
                } else {
                    junit = nil
                }
            } else {
                flushJunit(&done)
            }
        }

        // --- inside a Gradle `* What went wrong:` block -------------------
        if gradleBlock != nil {
            if trimmed.hasPrefix("* Try:") || trimmed.hasPrefix("BUILD FAILED")
                || trimmed.hasPrefix("FAILURE:")
            {
                let block = gradleBlock!
                gradleBlock = nil
                emitGradleBlock(block, &done)
            } else {
                if scriptLine != nil && trimmed.contains("^") {
                    emitScriptCaret(trimmed, &done)
                    return
                }
                if let n = parseScriptLine(trimmed) {
                    scriptLine = n
                    return
                }
                if enabledKind(.java), let prob = parseGradleScriptDiag(trimmed) {
                    emit(prob, &done)
                    return
                }
                var block = gradleBlock!
                if block.task == nil {
                    block.task = gradleTaskCode(trimmed)
                }
                if block.lines.count < MAX_CONTEXT_LINES {
                    block.lines.append(trimmed)
                }
                gradleBlock = block
                return
            }
        }

        // --- inside a Java stack trace ---------------------------------
        if java != nil {
            if let more = parseJavaMoreLine(trimmed) {
                var trace = java!
                let skip = trace.enclosing.count > more ? trace.enclosing.count - more : 0
                let omitted = Array(trace.enclosing[skip...])
                trace.frames.append(contentsOf: omitted)
                java = trace
                return
            }
            if let frame = parseJavaFrame(trimmed) {
                if let loc = frame {
                    java!.frames.append(loc)
                }
                return
            }
            let strongHeader = isJavaExceptionHeader(line)
            let restarting = strongHeader || isBareJavaExceptionHeader(line)
            let trace = java!
            java = nil
            let enclosing: [(String, UInt32)] =
                dropLeadingWS(line).hasPrefix("Caused by:") ? trace.frames : []
            if !trace.frames.isEmpty || (!restarting && !trace.bare) {
                emitJava(trace, &done)
            }
            if restarting {
                java = JavaTrace(
                    header: javaHeaderMessage(line),
                    frames: [],
                    enclosing: enclosing,
                    bare: !strongHeader
                )
                return
            }
        }

        // --- held javac diagnostic awaiting its caret line (#397) -------
        if pendingJavac != nil {
            let haveSnippet = pendingJavac?.snippet != nil
            if haveSnippet && trimmed.hasPrefix("^") {
                let held = pendingJavac!
                pendingJavac = nil
                var prob = held.problem
                let snippet = held.snippet!
                prob.col = javacCaretCharCol(snippet: snippet, caretLine: line)
                prob.context = [snippet, dropTrailingWS(line)]
                emit(prob, &done)
                return
            }
            if !haveSnippet && (line.hasPrefix(" ") || line.hasPrefix("\t"))
                && parseColonDiag(line) == nil && !isJavaExceptionHeader(line)
            {
                pendingJavac?.snippet = dropTrailingWS(line)
                return
            }
            flushJavac(&done)
        }

        // --- held gcc/clang diagnostic awaiting snippet/caret (#683) ----
        if pendingClang != nil {
            let awaitingCaret =
                pendingClang?.gutterSource != nil || pendingClang?.candidate != nil
            if !awaitingCaret {
                if let source = parseGccGutterSource(line) {
                    pendingClang?.gutterRaw = dropTrailingWS(line)
                    pendingClang?.gutterSource = source
                    return
                }
                if couldBeVerbatimSnippet(line, trimmed) {
                    pendingClang?.candidate = dropTrailingWS(line)
                    return
                }
                flushClang(&done)
            } else if isCaretLine(line) {
                emitClangAtCaret(line, &done)
                return
            } else {
                flushClang(&done)
            }
        }

        // --- held tsc `--pretty` diagnostic awaiting snippet/tilde (#683)
        if pendingTscSnippet != nil {
            let haveSnippet = pendingTscSnippet?.snippet != nil
            if !haveSnippet {
                if let source = parseTscSnippetSource(line) {
                    pendingTscSnippet?.snippetRaw = dropTrailingWS(line)
                    pendingTscSnippet?.snippet = source
                    return
                }
                flushTscSnippet(&done)
            } else if trimmed.hasPrefix("~") {
                let held = pendingTscSnippet!
                pendingTscSnippet = nil
                var prob = held.problem
                prob.col = printedColToCharCol(
                    source: held.snippet ?? "", printed: held.printedCol, unit: .utf16)
                prob.context = [held.snippetRaw ?? "", dropTrailingWS(line)]
                emit(prob, &done)
                return
            } else {
                flushTscSnippet(&done)
            }
        }

        // --- states that open a multi-line diagnostic -------------------
        if line.hasPrefix("Traceback (most recent call last):")
            && enabledKind(.python)
        {
            python = PythonTrace()
            return
        }
        let strongHeader = isJavaExceptionHeader(line)
        if (strongHeader || isBareJavaExceptionHeader(line)) && enabledKind(.java) {
            java = JavaTrace(
                header: javaHeaderMessage(line),
                frames: [],
                enclosing: [],
                bare: !strongHeader
            )
            return
        }
        if enabledKind(.java), let loc = parseGradleWhere(trimmed) {
            gradleWhere = loc
            return
        }
        if trimmed == "* What went wrong:" && enabledKind(.java) {
            gradleBlock = GradleBlock()
            return
        }
        if enabledKind(.java) {
            if let test = parseJunitHeader(line, trimmed) {
                junit = JunitFailure(test: test, exception: nil, code: nil)
                return
            }
            if let test = stripPrefixStr(trimmed, "JUnit Jupiter:") {
                junit = JunitFailure(test: trimBothWS(test), exception: nil, code: nil)
                return
            }
        }

        // --- rustc pending header ---------------------------------------
        if pending != nil {
            if let (file, ln, col) = parseArrowLocation(trimmed) {
                let p = pending!
                pending = nil
                var prob = Problem.located(
                    severity: p.severity, message: p.message, kind: .rust,
                    file: file, line: ln, col: col)
                prob.code = p.code
                emit(prob, &done)
                rustContext = problems.count - 1
                return
            }
            flushPending(&done)
        }

        // --- tsc location awaiting its `error TS...` line -----------------
        if pendingTsc != nil {
            if let (sev, code, msg) = parseTscErrorLine(trimmed) {
                let loc = pendingTsc!
                pendingTsc = nil
                var prob = Problem.located(
                    severity: sev, message: msg, kind: .tsc,
                    file: loc.file, line: loc.line, col: loc.col)
                prob.code = code
                holdOrEmitTsc(prob, &done)
                return
            }
            pendingTsc = nil
        }

        // --- Kotlin DSL `Line <n>:` script-error opener -------------------
        if enabledKind(.java), let n = parseScriptLine(trimmed) {
            scriptLine = n
            return
        }

        // --- Kotlin DSL script-error caret line -------------------------
        if scriptLine != nil {
            if trimmed.contains("^") {
                emitScriptCaret(trimmed, &done)
                return
            }
            scriptLine = nil
        }

        // --- rustc snippet/context lines --------------------------------
        if let idx = rustContext {
            if isRustSnippetLine(line) {
                if problems[idx].context.count < MAX_CONTEXT_LINES {
                    problems[idx].context.append(dropTrailingWS(line))
                }
                if !done.isEmpty && done[done.count - 1].kind == .rust {
                    done[done.count - 1].context = problems[idx].context
                }
                return
            }
        }
        rustContext = nil

        // --- rustc / cargo header ---------------------------------------
        if enabledKind(.rust) {
            if let locProblem = parseRustPanic(trimmed) {
                emit(locProblem, &done)
                return
            }
            if let (sev, msg, code) = parseRustHeader(trimmed) {
                if !isSummary(msg) {
                    pending = PendingDiag(severity: sev, message: msg, code: code)
                }
                return
            }
            if parseArrowLocation(trimmed) != nil {
                return
            }
        }

        // --- tsc shapes ---------------------------------------------------
        if enabledKind(.tsc) {
            if let prob = parseTscParen(line) {
                emit(prob, &done)
                return
            }
            if let prob = parseTscDash(line) {
                holdOrEmitTsc(prob, &done)
                return
            }
            if let loc = parseTscLocationOnly(trimmed) {
                pendingTsc = loc
                return
            }
        }

        // --- Kotlin `e:` / `w:` / `i:` diagnostics ------------------------
        if enabledKind(.java), let prob = parseKotlinDiag(line) {
            emit(prob, &done)
            return
        }

        // --- shared `path:line:col: severity:` shape ----------------------
        if let colon = parseColonDiag(line) {
            let kind = colon.kind ?? fallbackKind()
            if colon.kind == nil || enabledKind(colon.kind!) {
                var prob: Problem
                if let f = colon.file {
                    prob = Problem.located(
                        severity: colon.severity, message: colon.message, kind: kind,
                        file: f, line: colon.line, col: colon.col)
                } else {
                    prob = Problem.make(colon.severity, colon.message, kind)
                }
                prob.code = colon.code
                if !isSummary(colon.message) {
                    if prob.kind == .clang && prob.col != nil {
                        holdClang(prob)
                    } else {
                        holdOrEmitJavac(prob, &done)
                    }
                }
            }
            return
        }

        // --- Groovy DSL `build.gradle: 5: ...` script errors ----------------
        if enabledKind(.java), let prob = parseGradleScriptDiag(line) {
            emit(prob, &done)
            return
        }

        // --- python `path.py:12: SomeError: ...` (pytest short summary) -----
        if enabledKind(.python), let prob = parsePythonColon(line) {
            emit(prob, &done)
            return
        }

        // --- location-less `error: ...` / `warning: ...` ------------------------
        if let (sev, msg) = parseBareSeverityLine(trimmed) {
            if !isSummary(msg) && enabled.contains(true) {
                let kind = fallbackKind()
                let nEnabled = enabled.filter { $0 }.count
                let shouldEmit: Bool
                if nEnabled >= 6 {
                    shouldEmit = !trimmed.hasPrefix("npm ") && !trimmed.hasPrefix("make")
                } else if nEnabled == 1 {
                    shouldEmit = sev == .error && kind != .rust
                } else {
                    shouldEmit = false
                }
                if shouldEmit {
                    emit(Problem.make(sev, msg, kind), &done)
                }
            }
        }
    }
}

/// Parses every problem in a complete output text.
public func parseProblems(_ text: String) -> [Problem] {
    var parser = ProblemParser()
    _ = parser.feed(text)
    _ = parser.finish()
    return parser.problems
}

// MARK: - Parsing helpers

func parseGccGutterSource(_ line: String) -> String? {
    let rest = dropLeadingSpacesTabs(line)
    let digits = leadingASCIIDigits(rest)
    if digits.isEmpty { return nil }
    let afterDigits = dropLeadingSpaces(String(rest.dropFirst(digits.count)))
    guard let afterPipe = stripPrefixStr(afterDigits, "|") else { return nil }
    let source: String
    if afterPipe.hasPrefix(" ") {
        source = String(afterPipe.dropFirst())
    } else {
        source = afterPipe
    }
    return dropTrailingWS(source)
}

func isCaretLine(_ line: String) -> Bool {
    let trimmed = dropLeadingWS(line)
    if trimmed.hasPrefix("^") { return true }
    if let rest = stripPrefixStr(trimmed, "|") {
        return dropLeadingWS(rest).hasPrefix("^")
    }
    return false
}

func parseTscSnippetSource(_ line: String) -> String? {
    let rest = dropLeadingSpaces(line)
    let digits = leadingASCIIDigits(rest)
    if digits.isEmpty { return nil }
    let afterDigits = String(rest.dropFirst(digits.count))
    guard let source = stripPrefixStr(afterDigits, " ") else { return nil }
    return dropTrailingWS(source)
}

func couldBeVerbatimSnippet(_ line: String, _ trimmed: String) -> Bool {
    if trimmed.isEmpty || isCaretLine(line) { return false }
    if parseColonDiag(line) != nil { return false }
    if parseBareSeverityLine(trimmed) != nil { return false }
    if parseRustHeader(trimmed) != nil { return false }
    if parseArrowLocation(trimmed) != nil { return false }
    if isJavaExceptionHeader(line) { return false }
    if isBareJavaExceptionHeader(line) { return false }
    if line.hasPrefix("Traceback (most recent call last):") { return false }
    if trimmed == "* What went wrong:" { return false }
    if parseGradleWhere(trimmed) != nil { return false }
    if parseScriptLine(trimmed) != nil { return false }
    if parseJunitHeader(line, trimmed) != nil { return false }
    if parseTscLocationOnly(trimmed) != nil { return false }
    if parseTscErrorLine(trimmed) != nil { return false }
    if parseTscParen(line) != nil { return false }
    if parseTscDash(line) != nil { return false }
    return true
}

func parseColonDiag(_ line: String) -> ColonDiag? {
    var idx = line.startIndex
    while idx < line.endIndex {
        if line[idx] == ":" {
            let afterColon = line[line.index(after: idx)...]
            let rest = dropLeadingWS(String(afterColon))
            var severity: Severity?
            var after = ""
            if let a = stripPrefixStr(rest, "fatal error:") {
                severity = .error
                after = a
            } else if let a = stripPrefixStr(rest, "error:") {
                severity = .error
                after = a
            } else if let a = stripPrefixStr(rest, "warning:") {
                severity = .warning
                after = a
            } else if let a = stripPrefixStr(rest, "note:") {
                severity = .note
                after = a
            }
            if let sev = severity {
                let left = String(line[..<idx])
                let (message, code) = cleanMessage(trimBothWS(after))
                if let (file, ln, col) = parseLocationSuffix(left) {
                    let kind = MatcherKind.fromExtension(file)
                    return ColonDiag(
                        severity: sev, message: message, code: code,
                        file: file, line: ln, col: col, kind: kind)
                } else {
                    let tool = trimBothWS(left)
                    let hasDigit = tool.utf8.contains { $0 >= 0x30 && $0 <= 0x39 }
                    if !tool.isEmpty && !tool.contains(" ") && !hasDigit {
                        return ColonDiag(
                            severity: sev, message: message, code: code,
                            file: nil, line: nil, col: nil, kind: nil)
                    }
                    return nil
                }
            }
        }
        idx = line.index(after: idx)
    }
    return nil
}

func parseLocationSuffix(_ s: String) -> (String, UInt32?, UInt32?)? {
    let trimmed = dropTrailingWS(s)
    guard let (firstColon, firstNum) = splitLeadingNumber(trimmed) else { return nil }
    if let (file, ln) = splitTrailingNumber(firstColon) {
        if file.isEmpty { return nil }
        return (file, ln, firstNum)
    } else {
        if firstColon.isEmpty { return nil }
        return (firstColon, firstNum, nil)
    }
}

func splitLeadingNumber(_ s: String) -> (String, UInt32)? {
    guard let at = s.lastIndex(of: ":") else { return nil }
    let tail = String(s[s.index(after: at)...])
    if tail.isEmpty || !isASCIIDigits(tail) { return nil }
    guard let value = UInt32(tail) else { return nil }
    return (String(s[..<at]), value)
}

func splitTrailingNumber(_ s: String) -> (String, UInt32)? {
    splitLeadingNumber(s)
}

func cleanMessage(_ msg: String) -> (String, String?) {
    let trimmed = trimBothWS(msg)
    if trimmed.hasSuffix("]") {
        let close = String(trimmed.dropLast())
        if let open = close.range(of: "[", options: .backwards) {
            let inner = String(close[open.upperBound...])
            if inner.hasPrefix("-") && !inner.contains(" ") {
                return (dropTrailingWS(String(close[..<open.lowerBound])), inner)
            }
        }
    }
    return (trimmed, nil)
}

func isSummary(_ message: String) -> Bool {
    message.hasPrefix("could not compile") || message.hasPrefix("aborting")
        || message.hasPrefix("build failed")
}

func parseBareSeverityLine(_ trimmed: String) -> (Severity, String)? {
    let cases: [(String, Severity)] = [
        ("error:", .error), ("warning:", .warning), ("note:", .note),
    ]
    for (word, sev) in cases {
        if let rest = stripPrefixStr(trimmed, word) {
            return (sev, trimBothWS(rest))
        }
    }
    return nil
}

func parseRustHeader(_ trimmed: String) -> (Severity, String, String?)? {
    var sev: Severity
    var rest: String
    if let r = stripPrefixStr(trimmed, "error") {
        sev = .error
        rest = r
    } else if let r = stripPrefixStr(trimmed, "warning") {
        sev = .warning
        rest = r
    } else if let r = stripPrefixStr(trimmed, "note") {
        sev = .note
        rest = r
    } else if let r = stripPrefixStr(trimmed, "help") {
        sev = .note
        rest = r
    } else {
        return nil
    }
    var code: String? = nil
    if rest.hasPrefix("[") {
        let inner = String(rest.dropFirst())
        guard let close = inner.firstIndex(of: "]") else { return nil }
        code = String(inner[..<close])
        rest = String(inner[inner.index(after: close)...])
    }
    guard let colonRest = stripPrefixStr(rest, ":") else { return nil }
    let msg = trimBothWS(colonRest)
    if msg.isEmpty { return nil }
    return (sev, msg, code)
}

func parseArrowLocation(_ trimmed: String) -> (String, UInt32?, UInt32?)? {
    let rest: String
    if let r = stripPrefixStr(trimmed, "-->") {
        rest = r
    } else if let r = stripPrefixStr(trimmed, ":::") {
        rest = r
    } else {
        return nil
    }
    guard let tokenRaw = rest.split(whereSeparator: { $0.isWhitespace }).first else {
        return nil
    }
    var token = String(tokenRaw)
    if token.hasSuffix(":") {
        token.removeLast()
    }
    return parseLocationSuffix(token)
}

func isRustSnippetLine(_ line: String) -> Bool {
    let t = dropLeadingWS(line)
    if t.hasPrefix("|") || t.hasPrefix("=") { return true }
    var idx = t.startIndex
    while idx < t.endIndex {
        let ch = t[idx]
        if ch == " " || (ch.isASCII && ch.isNumber) {
            idx = t.index(after: idx)
        } else {
            break
        }
    }
    return t[idx...].hasPrefix("|")
}

func parseRustPanic(_ trimmed: String) -> Problem? {
    guard let at = trimmed.range(of: "panicked at ") else { return nil }
    let before = String(trimmed[..<at.lowerBound])
    if !before.contains("thread ") { return nil }
    let rest = trimBothWS(String(trimmed[at.upperBound...]))
    if rest.hasPrefix("'") {
        let quoted = String(rest.dropFirst())
        if let end = quoted.firstIndex(of: "'") {
            let msg = String(quoted[..<end])
            var loc = String(quoted[quoted.index(after: end)...])
            while let first = loc.first, first == "," || first == " " {
                loc.removeFirst()
            }
            let tokenRaw: String
            if let ws = loc.firstIndex(where: { $0.isWhitespace }) {
                tokenRaw = String(loc[..<ws])
            } else {
                tokenRaw = loc
            }
            var token = tokenRaw
            if token.hasSuffix(":") { token.removeLast() }
            if let (file, ln, col) = parseLocationSuffix(token) {
                return Problem.located(
                    severity: .error, message: msg, kind: .rust,
                    file: file, line: ln, col: col)
            }
            return Problem.make(.error, msg, .rust)
        }
    }
    let tokRaw: String
    let tailRaw: String
    if let ws = rest.firstIndex(where: { $0.isWhitespace }) {
        tokRaw = String(rest[..<ws])
        tailRaw = trimBothWS(String(rest[ws...]))
    } else {
        tokRaw = rest
        tailRaw = ""
    }
    var token = tokRaw
    if token.hasSuffix(":") { token.removeLast() }
    var tail = tailRaw
    while tail.hasPrefix(":") { tail.removeFirst() }
    tail = trimBothWS(tail)
    if let (file, ln, col) = parseLocationSuffix(token) {
        let message = tail.isEmpty ? "panicked" : tail
        return Problem.located(
            severity: .error, message: message, kind: .rust,
            file: file, line: ln, col: col)
    }
    return nil
}

func parseTscParen(_ line: String) -> Problem? {
    guard let open = line.firstIndex(of: "(") else { return nil }
    guard let close = line[open...].firstIndex(of: ")") else { return nil }
    let inside = String(line[line.index(after: open)..<close])
    let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
    guard !parts.isEmpty else { return nil }
    guard let ln = UInt32(trimBothWS(String(parts[0]))) else { return nil }
    var col: UInt32? = nil
    if parts.count >= 2 {
        if parts.count > 2 { return nil }
        guard let c = UInt32(trimBothWS(String(parts[1]))) else { return nil }
        col = c
    }
    let file = trimBothWS(String(line[..<open]))
    if file.isEmpty { return nil }
    var rest = dropLeadingWS(String(line[line.index(after: close)...]))
    guard let afterColon = stripPrefixStr(rest, ":") else { return nil }
    rest = dropLeadingWS(afterColon)
    guard let (sev, code, msg) = parseTscSeverity(rest) else { return nil }
    var prob = Problem.located(
        severity: sev, message: msg, kind: .tsc,
        file: file, line: ln, col: col)
    prob.code = code
    return prob
}

func parseTscDash(_ line: String) -> Problem? {
    let markers: [(String, Severity)] = [
        (" - error TS", .error), (" - warning TS", .warning),
    ]
    for (marker, sev) in markers {
        if let at = line.range(of: marker) {
            guard let (file, ln, col) = parseLocationSuffix(String(line[..<at.lowerBound])) else {
                return nil
            }
            let rest = String(line[at.upperBound...])
            guard let codeEnd = rest.firstIndex(of: ":") else { return nil }
            let code = "TS" + trimBothWS(String(rest[..<codeEnd]))
            let msg = trimBothWS(String(rest[rest.index(after: codeEnd)...]))
            if msg.isEmpty { return nil }
            var prob = Problem.located(
                severity: sev, message: msg, kind: .tsc,
                file: file, line: ln, col: col)
            prob.code = code
            return prob
        }
    }
    return nil
}

func parseTscSeverity(_ rest: String) -> (Severity, String, String)? {
    let sev: Severity
    let after: String
    if let r = stripPrefixStr(rest, "error TS") {
        sev = .error
        after = r
    } else if let r = stripPrefixStr(rest, "warning TS") {
        sev = .warning
        after = r
    } else {
        return nil
    }
    guard let colon = after.firstIndex(of: ":") else { return nil }
    let digits = trimBothWS(String(after[..<colon]))
    if digits.isEmpty || !isASCIIDigits(digits) { return nil }
    let msg = trimBothWS(String(after[after.index(after: colon)...]))
    if msg.isEmpty { return nil }
    return (sev, "TS" + digits, msg)
}

func parseTscErrorLine(_ trimmed: String) -> (Severity, String, String)? {
    parseTscSeverity(trimmed)
}

func parseTscLocationOnly(_ trimmed: String) -> TscLocation? {
    if trimmed.contains(" ") { return nil }
    guard let (file, ln, col) = parseLocationSuffix(trimmed) else { return nil }
    guard MatcherKind.fromExtension(file) == .tsc else { return nil }
    return TscLocation(file: file, line: ln, col: col)
}

func parsePythonFrame(_ trimmed: String) -> (String, UInt32)? {
    guard let rest = stripPrefixStr(trimmed, "File \"") else { return nil }
    guard let close = rest.firstIndex(of: "\"") else { return nil }
    let file = String(rest[..<close])
    let afterQuote = String(rest[close...])
    guard let afterPrefix = stripPrefixStr(afterQuote, "\", line ") else { return nil }
    let after = dropLeadingWS(afterPrefix)
    let digits = leadingASCIIDigits(after)
    if digits.isEmpty || file.isEmpty { return nil }
    guard let line = UInt32(digits) else { return nil }
    return (file, line)
}

func parsePythonColon(_ line: String) -> Problem? {
    let trimmed = trimBothWS(line)
    guard let pyRange = trimmed.range(of: ".py:") else { return nil }
    let pathEnd = trimmed.index(pyRange.lowerBound, offsetBy: 3)
    let file = String(trimmed[..<pathEnd])
    let restRaw = String(trimmed[pathEnd...])
    guard let rest = stripPrefixStr(restRaw, ":") else { return nil }
    let digits = leadingASCIIDigits(rest)
    if digits.isEmpty { return nil }
    guard let num = UInt32(digits), num != 0 else { return nil }
    let tailRaw = String(rest.dropFirst(digits.count))
    guard let tailAfterColon = stripPrefixStr(tailRaw, ":") else { return nil }
    let tail = trimBothWS(tailAfterColon)
    var name = ""
    for ch in tail {
        if ch == "_" || ch.isLetter || ch.isNumber {
            name.append(ch)
        } else {
            break
        }
    }
    let nameChars = Array(name)
    guard !nameChars.isEmpty else { return nil }
    guard let firstScalar = nameChars[0].unicodeScalars.first,
        nameChars[0].unicodeScalars.count == 1,
        firstScalar.value >= 0x41 && firstScalar.value <= 0x5A
    else { return nil }
    if name.utf8.count < 2 { return nil }
    let after = String(tail.dropFirst(nameChars.count))
    if !(after.isEmpty || after.hasPrefix(":") || after.hasPrefix(" ")) {
        return nil
    }
    return Problem.located(
        severity: .error, message: tail, kind: .python,
        file: file, line: num, col: nil)
}

func isJavaExceptionHeader(_ line: String) -> Bool {
    line.hasPrefix("Exception in thread") || line.hasPrefix("Caused by:")
        || line.hasPrefix("Error in thread")
}

func isBareJavaExceptionHeader(_ line: String) -> Bool {
    guard let first = line.first else { return false }
    if first.isWhitespace { return false }
    let head: String
    if let colon = line.firstIndex(of: ":") {
        head = String(line[..<colon])
    } else {
        head = dropTrailingWS(line)
    }
    guard let headFirst = head.unicodeScalars.first else { return false }
    let v = headFirst.value
    let firstOk = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x5F
    if !firstOk || !head.contains(".") { return false }
    if !(head.hasSuffix("Exception") || head.hasSuffix("Error")
        || head.hasSuffix("Throwable"))
    {
        return false
    }
    for scalar in head.unicodeScalars {
        let c = scalar.value
        let alnum =
            (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A)
            || (c >= 0x61 && c <= 0x7A)
        if !(alnum || scalar == "." || scalar == "_" || scalar == "$") {
            return false
        }
    }
    return true
}

func javaHeaderMessage(_ line: String) -> String {
    let trimmed = dropTrailingWS(line)
    if let rest = stripPrefixStr(trimmed, "Caused by:") {
        return dropLeadingWS(rest)
    }
    return trimmed
}

func parseJavaMoreLine(_ trimmed: String) -> Int? {
    guard let rest0 = stripPrefixStr(trimmed, "...") else { return nil }
    let rest = trimBothWS(rest0)
    guard let digitsRaw = stripSuffixStr(rest, "more") else { return nil }
    let digits = trimBothWS(digitsRaw)
    if digits.isEmpty || !isASCIIDigits(digits) { return nil }
    return Int(digits)
}

func parseJavaFrameFull(_ trimmed: String) -> (String, (String, UInt32)?)? {
    let bare = !trimmed.hasPrefix("at ")
    let rest = bare ? trimmed : String(trimmed.dropFirst(3))
    guard let open = rest.lastIndex(of: "(") else { return nil }
    let afterOpen = String(rest[rest.index(after: open)...])
    guard let inside = stripSuffixStr(afterOpen, ")") else { return nil }
    let head = String(rest[..<open])
    guard let dot = head.lastIndex(of: ".") else { return nil }
    let cls = String(head[..<dot])
    let method = String(head[head.index(after: dot)...])
    if cls.isEmpty || method.isEmpty || cls.contains(" ") || method.contains(" ") {
        return nil
    }
    var loc: (String, UInt32)? = nil
    if let (file, lnOpt, _) = parseLocationSuffix(inside), let ln = lnOpt,
        ln > 0, !file.isEmpty
    {
        loc = (file, ln)
    }
    if bare && loc == nil { return nil }
    return (cls, loc)
}

func parseJavaFrame(_ trimmed: String) -> (String, UInt32)?? {
    guard let (_, loc) = parseJavaFrameFull(trimmed) else { return nil }
    if trimmed.hasPrefix("at ") {
        return .some(loc)
    }
    return nil
}

func isFrameworkClass(_ cls: String) -> Bool {
    cls.hasPrefix("org.junit.") || cls.hasPrefix("org.opentest4j.")
        || cls.hasPrefix("java.") || cls.hasPrefix("jdk.")
        || cls.hasPrefix("sun.") || cls.hasPrefix("org.gradle.")
}

func parseJunitHeader(_ line: String, _ trimmed: String) -> String? {
    if line.hasPrefix(" ") || line.hasPrefix("\t") { return nil }
    if trimmed.hasPrefix("> Task") { return nil }
    guard let name = stripSuffixStr(trimmed, " FAILED") else { return nil }
    if !name.contains(" > ") || name.isEmpty { return nil }
    return name
}

func parseJunitException(_ trimmed: String) -> (String, String)? {
    let text = stripPrefixStr(trimmed, "=> ") ?? trimmed
    guard let colon = text.firstIndex(of: ":") else { return nil }
    let head = String(text[..<colon])
    if head.isEmpty || head.contains(" ") || !head.contains(".") { return nil }
    if !(head.hasSuffix("Exception") || head.hasSuffix("Error")
        || head.contains("opentest4j.") || head.contains("junit."))
    {
        return nil
    }
    return (head, dropTrailingWS(text))
}

func parseJunitShortException(_ trimmed: String) -> (String, String, String, UInt32)? {
    let text = stripPrefixStr(trimmed, "=> ") ?? trimmed
    guard let at = text.range(of: " at ", options: .backwards) else { return nil }
    let head = String(text[..<at.lowerBound])
    let loc = String(text[at.upperBound...])
    guard let (file, lineOpt, _) = parseLocationSuffix(loc) else { return nil }
    guard let line = lineOpt, line != 0, !file.isEmpty else { return nil }
    guard MatcherKind.fromExtension(file) == .java else { return nil }
    let code: String
    let message: String?
    if let sep = head.range(of: ": ") {
        code = String(head[..<sep.lowerBound])
        message = dropTrailingWS(String(head[sep.upperBound...]))
    } else {
        code = head
        message = nil
    }
    if code.isEmpty || code.contains(" ") || !code.contains(".") { return nil }
    if !(code.hasSuffix("Exception") || code.hasSuffix("Error")
        || code.contains("opentest4j.") || code.contains("junit."))
    {
        return nil
    }
    let exception: String
    if let message, !message.isEmpty {
        exception = "\(code): \(message)"
    } else {
        exception = code
    }
    return (code, exception, file, line)
}

func isJunitSummaryLine(_ trimmed: String) -> Bool {
    guard let first = trimmed.unicodeScalars.first,
        first.value >= 0x30 && first.value <= 0x39
    else { return false }
    return trimmed.contains(" test") && trimmed.contains("failed")
}

func gradleTaskCode(_ line: String) -> String? {
    guard let at = line.range(of: "Execution failed for task '") else { return nil }
    let rest = String(line[at.upperBound...])
    guard let end = rest.firstIndex(of: "'") else { return nil }
    let task = String(rest[..<end])
    return task.isEmpty ? nil : task
}

func parseKotlinDiag(_ line: String) -> Problem? {
    let prefixes: [(String, Severity)] = [
        ("e: ", .error), ("w: ", .warning), ("i: ", .note),
    ]
    var severity: Severity?
    var rest = ""
    for (prefix, sev) in prefixes {
        if let r = stripPrefixStr(line, prefix) {
            severity = sev
            rest = r
            break
        }
    }
    guard let severity else { return nil }
    if let p = parseKotlinSpaceDiag(rest, severity) { return p }
    if let p = parseKotlinParenDiag(rest, severity) { return p }
    for idx in rest.indices.reversed() where rest[idx] == ":" {
        guard let (file0, ln, col) = parseLocationSuffix(String(rest[..<idx])) else {
            continue
        }
        let stripped = stripPrefixStr(file0, "file://") ?? file0
        let file = percentDecode(stripped)
        let isJvmSource = [".kts", ".kt", ".java", ".gradle", ".scala"].contains {
            file.hasSuffix($0)
        }
        if !isJvmSource { continue }
        let message = trimBothWS(String(rest[rest.index(after: idx)...]))
        if message.isEmpty { return nil }
        return Problem.located(
            severity: severity, message: message, kind: .java,
            file: file, line: ln, col: col)
    }
    return nil
}

func kotlinJvmFile(_ raw: String) -> String? {
    let stripped = stripPrefixStr(raw, "file://") ?? raw
    let file = percentDecode(stripped)
    let isJvmSource = [".kts", ".kt", ".java", ".gradle", ".scala"].contains {
        file.hasSuffix($0)
    }
    if isJvmSource && !file.isEmpty { return file }
    return nil
}

func parseKotlinSpaceDiag(_ rest: String, _ severity: Severity) -> Problem? {
    for idx in rest.indices.reversed() where rest[idx] == ":" {
        let after = String(rest[rest.index(after: idx)...])
        guard let (ln, n1) = leadingDigits(after) else { continue }
        let afterLine = String(after.dropFirst(n1))
        guard let afterColonRaw = stripPrefixStr(afterLine, ":") else { continue }
        guard let (col, n2) = leadingDigits(afterColonRaw) else { continue }
        let tail = String(afterColonRaw.dropFirst(n2))
        if !(tail.hasPrefix(" ") || tail.hasPrefix("\t")) { continue }
        let message = trimBothWS(tail)
        if message.isEmpty { continue }
        guard let file = kotlinJvmFile(String(rest[..<idx])) else { continue }
        return Problem.located(
            severity: severity, message: message, kind: .java,
            file: file, line: ln, col: col)
    }
    return nil
}

func parseKotlinParenDiag(_ rest: String, _ severity: Severity) -> Problem? {
    guard let at = rest.range(of: ": (") else { return nil }
    guard let file = kotlinJvmFile(String(rest[..<at.lowerBound])) else { return nil }
    let after = String(rest[at.upperBound...])
    guard let (ln, n1) = leadingDigits(after) else { return nil }
    let afterLineRaw = String(after.dropFirst(n1))
    guard let afterComma = stripPrefixStr(afterLineRaw, ",") else { return nil }
    let afterLine = dropLeadingWS(afterComma)
    guard let (col, n2) = leadingDigits(afterLine) else { return nil }
    let tail0 = String(afterLine.dropFirst(n2))
    guard let tail1 = stripPrefixStr(tail0, ")") else { return nil }
    let tail = dropLeadingWS(tail1)
    let messageRaw = stripPrefixStr(tail, ":") ?? tail
    let message = trimBothWS(messageRaw)
    if message.isEmpty { return nil }
    return Problem.located(
        severity: severity, message: message, kind: .java,
        file: file, line: ln, col: col)
}

func percentDecode(_ s: String) -> String {
    if !s.contains("%") { return s }
    let bytes = Array(s.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }
    var i = 0
    while i < bytes.count {
        if bytes[i] == 0x25, i + 2 < bytes.count,
            let hi = hexVal(bytes[i + 1]), let lo = hexVal(bytes[i + 2])
        {
            out.append(hi * 16 + lo)
            i += 3
            continue
        }
        out.append(bytes[i])
        i += 1
    }
    return String(decoding: out, as: UTF8.self)
}

func parseScriptLine(_ trimmed: String) -> UInt32? {
    guard let rest = stripPrefixStr(trimmed, "Line ") else { return nil }
    let digits = leadingASCIIDigits(rest)
    if digits.isEmpty { return nil }
    let after = String(rest.dropFirst(digits.count))
    if !after.hasPrefix(":") { return nil }
    return UInt32(digits)
}

func parseGradleScriptDiag(_ line: String) -> Problem? {
    guard let atRange = line.range(of: ".gradle") else { return nil }
    let at = atRange.lowerBound
    var pathEnd = atRange.upperBound
    if line[pathEnd...].hasPrefix(".kts") {
        pathEnd = line.index(pathEnd, offsetBy: 4)
    }
    let file: String
    let beforeAt = line[..<at]
    if let q = beforeAt.lastIndex(where: { $0 == "'" || $0 == "\"" }) {
        file = String(line[line.index(after: q)..<pathEnd])
    } else {
        file = trimBothWS(String(line[..<pathEnd]))
    }
    if file.isEmpty { return nil }
    if file.contains(where: { $0.isWhitespace }) && !file.contains("/") {
        return nil
    }
    var rest = String(line[pathEnd...])
    if rest.hasPrefix("'") || rest.hasPrefix("\"") {
        rest = String(rest.dropFirst())
    }
    guard let afterColon = stripPrefixStr(rest, ":") else { return nil }
    rest = dropLeadingWS(afterColon)
    let digits = leadingASCIIDigits(rest)
    if digits.isEmpty { return nil }
    guard let ln = UInt32(digits), ln != 0 else { return nil }
    let messageRaw = String(rest.dropFirst(digits.count))
    guard let messageAfterColon = stripPrefixStr(messageRaw, ":") else { return nil }
    let messageFull = trimBothWS(messageAfterColon)
    if messageFull.isEmpty || messageFull.hasPrefix("error:")
        || messageFull.hasPrefix("warning:")
    {
        return nil
    }
    var message = messageFull
    var col: UInt32? = nil
    if let atLine = messageFull.range(of: " @ line ") {
        let suffix = String(messageFull[atLine.upperBound...])
        if let colSep = suffix.range(of: ", column ") {
            let afterSep = String(suffix[colSep.upperBound...])
            let colDigits = leadingASCIIDigits(afterSep)
            col = UInt32(colDigits)
        }
        message = dropTrailingWS(String(messageFull[..<atLine.lowerBound]))
    }
    if message.isEmpty { return nil }
    return Problem.located(
        severity: .error, message: message, kind: .java,
        file: file, line: ln, col: col)
}

func parseGradleWhere(_ trimmed: String) -> GradleWhere? {
    let rest: String
    if let r = stripPrefixStr(trimmed, "Build file ") {
        rest = r
    } else if let r = stripPrefixStr(trimmed, "Settings file ") {
        rest = r
    } else {
        return nil
    }
    guard let quote = rest.first else { return nil }
    if quote != "'" && quote != "\"" { return nil }
    let afterFirst = rest.index(after: rest.startIndex)
    guard let close = rest[afterFirst...].range(of: String(quote)) else { return nil }
    let path = String(rest[afterFirst..<close.lowerBound])
    if path.isEmpty { return nil }
    let afterRaw = String(rest[rest.index(after: close.lowerBound)...])
    let afterOne = dropLeadingWS(afterRaw)
    guard let afterLineRaw = stripPrefixStr(afterOne, "line:") else { return nil }
    let after = dropLeadingWS(afterLineRaw)
    let digits = leadingASCIIDigits(after)
    if digits.isEmpty { return nil }
    guard let line = UInt32(digits), line != 0 else { return nil }
    let tail = dropLeadingWS(String(after.dropFirst(digits.count)))
    var col: UInt32? = nil
    if let t1 = stripPrefixStr(tail, ",") {
        let t2 = dropLeadingWS(t1)
        if let t3 = stripPrefixStr(t2, "column") {
            let t4 = dropLeadingWS(t3)
            let t5 = stripPrefixStr(t4, ":") ?? t4
            let colDigits = leadingASCIIDigits(t5)
            col = UInt32(colDigits)
        }
    }
    return GradleWhere(file: path, line: line, col: col)
}
