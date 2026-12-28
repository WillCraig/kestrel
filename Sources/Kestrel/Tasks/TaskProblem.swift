import Foundation
import KestrelTasks

/// App-facing task problem model. The matcher/parser itself lives in
/// `KestrelTasks` (Blood `KestrelTasksBlood`); this file only holds the
/// shell's panel model and adapts `KestrelTasks.Problem` records.

/// How severe a `TaskProblem` is. `note` covers notes, hints and
/// help blocks — diagnostics that annotate another problem or
/// suggest a fix.
public enum ProblemSeverity: String, CaseIterable, Hashable {
    case error
    case warning
    case note
}

/// Which toolchain's matcher produced a `TaskProblem`.
public enum MatcherKind: String, CaseIterable, Hashable {
    case rust
    case swift
    case clang
    case tsc
    case python
    case java

    /// Every matcher, in core `ALL` order.
    public static var all: [MatcherKind] {
        [.rust, .swift, .clang, .tsc, .python, .java]
    }

    /// Short lowercase name for menus/logs (`rust`, `swift`, …).
    public var name: String { rawValue }

    /// The matcher set appropriate for a task program (basename
    /// match, case-insensitive): `cargo`/`rustc` → Rust,
    /// `swift`/`xcodebuild` → Swift, cc-family/`make`/`cmake` →
    /// Clang, `tsc`/`npm`/`bun` → Tsc, `python*`/`pytest` →
    /// Python, `java*`/`gradle*` → Java. Unknown programs get
    /// `all` (auto-detect), which is the right answer for shell
    /// scripts wrapping a compiler.
    public static func forProgram(_ program: String) -> [MatcherKind] {
        let base = program
            .split(separator: "/", omittingEmptySubsequences: false).last
            .flatMap { $0.split(separator: "\\", omittingEmptySubsequences: false).last }
            .map(String.init) ?? program
        let lowered = base.lowercased()
        switch lowered {
        case "cargo", "rustc", "rust-analyzer":
            return [.rust]
        case "swift", "swiftc", "xcodebuild":
            return [.swift]
        case "cc", "c++", "cpp", "clang", "clang++", "gcc", "g++", "make", "cmake", "ctest", "ld":
            return [.clang]
        case "tsc", "bun", "node", "npm", "npx", "deno", "pnpm", "yarn":
            return [.tsc]
        case "python", "python3", "pytest", "py", "pyright":
            return [.python]
        case "java", "javac", "gradle", "gradlew", "mvn":
            return [.java]
        default:
            var core = lowered
            while let last = core.last, last.isNumber || last == "." || last == "-" || last == "_" {
                core.removeLast()
            }
            for suffix in [".bat", ".exe"] where core.hasSuffix(suffix) {
                core = String(core.dropLast(suffix.count))
            }
            if core != lowered {
                return forProgram(core)
            }
            return all
        }
    }

    /// The matcher kind implied by a source-file extension.
    static func fromExtension(_ path: String) -> MatcherKind? {
        guard let dot = path.lastIndex(of: ".") else { return nil }
        let ext = path[path.index(after: dot)...]
        guard !ext.isEmpty,
              ext.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" })
        else { return nil }
        switch ext.lowercased() {
        case "rs": return .rust
        case "swift": return .swift
        case "c", "cc", "cpp", "cxx", "c++", "h", "hh", "hpp", "hxx", "m", "mm", "s", "ld":
            return .clang
        case "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs":
            return .tsc
        case "py", "pyi": return .python
        case "java", "kt", "kts", "scala": return .java
        default: return nil
        }
    }

    var kestrel: KestrelTasks.MatcherKind {
        KestrelTasks.MatcherKind(rawValue: rawValue) ?? .clang
    }

    init(kestrel: KestrelTasks.MatcherKind) {
        self = MatcherKind(rawValue: kestrel.rawValue) ?? .clang
    }
}

private extension ProblemSeverity {
    init(kestrel: KestrelTasks.Severity) {
        self = ProblemSeverity(rawValue: kestrel.rawValue) ?? .error
    }
}

/// One compiler/runtime diagnostic matched in streamed output.
public struct TaskProblem: Equatable {
    public var severity: ProblemSeverity
    /// Diagnostic text (severity prefix and location stripped). For
    /// a Python traceback this is the exception line; for a Java
    /// stack trace the exception header.
    public var message: String
    /// File path as written by the toolchain (may be relative to
    /// the task's working directory). `nil` for location-less
    /// problems (linker failures, summaries — the well-known
    /// summary lines are suppressed entirely).
    public var file: String?
    /// 1-based line, when the toolchain reported one.
    public var line: Int?
    /// 1-based column, when reported.
    public var column: Int?
    /// Machine code when present: rustc `E0308`, tsc `TS2322`,
    /// clang `-Wunused-variable`.
    public var code: String?
    /// Matcher that produced this problem.
    public var kind: MatcherKind
    /// Following context lines (rustc snippet rows, Python source
    /// lines inside a traceback, …), capped by the parser.
    public var context: [String]
    /// Every located frame of the stack trace this problem was
    /// anchored from, in trace order (issue #47), capped by the
    /// parser. Empty for single-line diagnostics. The anchored
    /// `file`/`line` is one of these frames (never a framework
    /// frame when a user frame exists); the rest are the
    /// tappable rows of the Problems list's trace view.
    public var stackFrames: [ProblemStackFrame]

    public init(
        severity: ProblemSeverity,
        message: String,
        file: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        code: String? = nil,
        kind: MatcherKind,
        context: [String] = [],
        stackFrames: [ProblemStackFrame] = []
    ) {
        self.severity = severity
        self.message = message
        self.file = file
        self.line = line
        self.column = column
        self.code = code
        self.kind = kind
        self.context = context
        self.stackFrames = stackFrames
    }

    /// Whether this problem is anchored to a file (tapping it can
    /// open the editor at `line`/`column`).
    public var hasLocation: Bool { file != nil && line != nil }

    /// `file:line:col` as written, for Problems-list rows.
    public var locationText: String? {
        guard let file else { return nil }
        var text = file
        if let line { text += ":\(line)" }
        if let column { text += ":\(column)" }
        return text
    }

    static func locationless(
        severity: ProblemSeverity, message: String, kind: MatcherKind
    ) -> TaskProblem {
        TaskProblem(severity: severity, message: message, kind: kind)
    }

    /// Located problem applying the core's `0`-sentinel rules:
    /// `<unknown>:0` drops the file; `0` line/column means unknown;
    /// a column without a line is dropped.
    static func located(
        severity: ProblemSeverity,
        message: String,
        kind: MatcherKind,
        file: String,
        line: Int?,
        column: Int?
    ) -> TaskProblem {
        var problem = TaskProblem(severity: severity, message: message, kind: kind)
        problem.file = (line == 0 && file == "<unknown>") ? nil : file
        problem.line = (line ?? 0) > 0 ? line : nil
        if let column, column > 0, problem.line != nil {
            problem.column = column
        }
        return problem
    }

    init(kestrel problem: KestrelTasks.Problem) {
        let context = problem.context
        let frames = context.compactMap {
            ProblemStackFrame.parseJavaFrameLine($0.trimmingCharacters(in: .whitespaces))
        }
        self.init(
            severity: ProblemSeverity(kestrel: problem.severity),
            message: problem.message,
            file: problem.file,
            line: problem.line.map(Int.init),
            column: problem.col.map(Int.init),
            code: problem.code,
            kind: MatcherKind(kestrel: problem.kind),
            context: context,
            stackFrames: frames)
    }
}

/// Parses every problem in a complete output text. Equivalent to
/// feeding the text to a default `ProblemParser` and calling
/// `finish()`.
public func parseProblems(_ text: String) -> [TaskProblem] {
    parseTaskProblems(text)
}

/// Top-level implementation used by `TaskProblemsParser` (which shares
/// the `parseProblems` method name).
func parseTaskProblems(_ text: String) -> [TaskProblem] {
    var parser = ProblemParser()
    _ = parser.feed(text)
    _ = parser.finish()
    return parser.problems
}

/// Strips ANSI escape sequences (CSI colour/cursor, OSC
/// hyperlinks, charset designations) from a line of compiler
/// output. Total and idempotent: arbitrary/untrusted input cannot
/// trap, and stripping an already-clean string returns it
/// unchanged. A lone trailing ESC is dropped.
public func stripANSI(_ s: String) -> String {
    KestrelTasks.stripAnsi(s)
}

/// Cap on stack frames retained per problem (issue #47).
private let maxStackFrames = 64

/// Streaming problem parser backed by the Blood `KestrelTasks` parser.
/// Feed output in arbitrary chunks; `problems` accumulates every match,
/// and `feed`/`finish` return the problems each call completed.
public struct ProblemParser {
    private var enabled: Set<MatcherKind>
    private var inner: KestrelTasks.ProblemParser
    private var output = ""

    /// Every problem matched so far (including one whose context
    /// lines may still accumulate).
    public private(set) var problems: [TaskProblem] = []

    /// A parser recognising only `kinds`. An empty set recognises
    /// nothing.
    public init(kinds: [MatcherKind]) {
        enabled = Set(kinds)
        inner = KestrelTasks.ProblemParser(kinds: kinds.map(\.kestrel))
    }

    /// A parser with every matcher enabled (auto-detect per line).
    public init() {
        enabled = Set(MatcherKind.all)
        inner = KestrelTasks.ProblemParser()
    }

    /// A parser restricted to `MatcherKind.forProgram`'s set — the
    /// right default for a task whose program is known.
    public static func forProgram(_ program: String) -> ProblemParser {
        ProblemParser(kinds: MatcherKind.forProgram(program))
    }

    public func isEnabled(_ kind: MatcherKind) -> Bool {
        enabled.contains(kind)
    }

    /// Drops the partial line, pending multi-line state, and all
    /// matched problems — ready to parse a fresh run's output.
    public mutating func reset() {
        inner = KestrelTasks.ProblemParser(kinds: enabled.map(\.kestrel))
        output = ""
        problems = []
    }

    /// Feeds one streamed chunk; returns the problems *completed*
    /// by this chunk. Chunks may split anywhere, including
    /// mid-line and mid-escape.
    @discardableResult
    public mutating func feed(_ chunk: String) -> [TaskProblem] {
        output += chunk
        let before = inner.problems.count
        _ = inner.feed(chunk)
        refresh()
        let newCount = min(inner.problems.count, problems.count)
        guard newCount > before else { return [] }
        return Array(problems[before..<newCount])
    }

    /// Feeds one complete line (no trailing `\n` needed).
    @discardableResult
    public mutating func feedLine(_ line: String) -> [TaskProblem] {
        output += line
        output += "\n"
        let before = inner.problems.count
        _ = inner.feedLine(line)
        refresh()
        let newCount = min(inner.problems.count, problems.count)
        guard newCount > before else { return [] }
        return Array(problems[before..<newCount])
    }

    /// Flushes the partial line and any pending multi-line
    /// diagnostic, returning the problems completed by the flush.
    @discardableResult
    public mutating func finish() -> [TaskProblem] {
        let before = inner.problems.count
        _ = inner.finish()
        refresh()
        let newCount = min(inner.problems.count, problems.count)
        guard newCount > before else { return [] }
        return Array(problems[before..<newCount])
    }

    private mutating func refresh() {
        let mapped = inner.problems.map(TaskProblem.init(kestrel:))
        problems = attachTraceFrames(to: mapped, output: output)
    }
}

// MARK: - Trace frame enrichment

/// Small scanner for Java/Python stack frames in raw output; the
/// diagnostics themselves are parsed in Blood. Frames are attached to
/// problems whose anchored file/line matches a trace.
private func attachTraceFrames(to problems: [TaskProblem], output: String) -> [TaskProblem] {
    guard !problems.isEmpty else { return problems }
    let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var javaBatches: [[ProblemStackFrame]] = []
    var pythonBatches: [[ProblemStackFrame]] = []
    var currentJava: [ProblemStackFrame] = []
    var currentPython: [ProblemStackFrame]?
    func flushJava() {
        if !currentJava.isEmpty {
            javaBatches.append(currentJava)
            currentJava = []
        }
    }
    func flushPython() {
        if let frames = currentPython, !frames.isEmpty {
            pythonBatches.append(frames)
        }
        currentPython = nil
    }
    for raw in lines {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("Traceback (most recent call last):") {
            flushJava()
            flushPython()
            currentPython = []
            continue
        }
        if currentPython != nil {
            if trimmed.hasPrefix("File \""), let frame = parsePythonFrameLine(trimmed) {
                currentPython?.append(frame)
                continue
            }
            if !trimmed.isEmpty && !raw.hasPrefix(" ") && !raw.hasPrefix("\t") {
                flushPython()
            } else {
                continue
            }
        }
        if let frame = ProblemStackFrame.parseJavaFrameLine(trimmed) {
            if currentJava.count >= maxStackFrames { flushJava() }
            currentJava.append(frame)
        } else if !currentJava.isEmpty && trimmed.isEmpty {
            flushJava()
        }
    }
    flushJava()
    flushPython()
    guard !javaBatches.isEmpty || !pythonBatches.isEmpty else { return problems }
    return problems.map { problem in
        guard problem.stackFrames.isEmpty else { return problem }
        let batches: [[ProblemStackFrame]]
        switch problem.kind {
        case .java: batches = javaBatches
        case .python: batches = pythonBatches
        default: return problem
        }
        guard let frames = batches.first(where: { batch in
            batch.contains { $0.file == problem.file && $0.line == problem.line }
        }) else { return problem }
        var enriched = problem
        enriched.stackFrames = Array(frames.prefix(maxStackFrames))
        // The app's Problems panel anchors Java traces at the first
        // user-code frame rather than the library throw site.
        if enriched.kind == .java,
           let userFrame = enriched.stackFrames.first(where: { !$0.isFramework }) {
            enriched.file = userFrame.file
            enriched.line = userFrame.line
        }
        return enriched
    }
}

private func parsePythonFrameLine(_ trimmed: String) -> ProblemStackFrame? {
    guard trimmed.hasPrefix("File \"") else { return nil }
    let after = trimmed.dropFirst(6)
    guard let quote = after.firstIndex(of: "\"") else { return nil }
    let file = String(after[..<quote])
    let rest = after[after.index(after: quote)...]
    guard let lineRange = rest.range(of: "line ") else { return nil }
    let digits = rest[lineRange.upperBound...].prefix { $0.isNumber }
    guard !digits.isEmpty, let line = Int(digits), line > 0 else { return nil }
    return ProblemStackFrame(name: "", file: file, line: line, isFramework: false)
}
