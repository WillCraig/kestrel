import Foundation

/// Problem matchers: turn streamed task output into structured
/// `TaskProblem`s linked to `file:line:col` locations (issue #25).
///
/// Swift mirror of `kestrel_tasks::problems` in kestrel-core
/// (PR #187). A `ProblemParser` consumes output in arbitrary chunks
/// (exec output frames split mid-line and mid-escape-sequence),
/// strips ANSI colour, and recognises the diagnostic shapes:
///
/// | Matcher | Shapes |
/// |---|---|
/// | Rust | cargo/rustc blocks (`error[E0308]: …` then `--> src/main.rs:4:13`), `panicked at …` test failures, location-less summaries suppressed |
/// | Swift | `file.swift:12:34: error: …` (swiftc and xcodebuild share the shape) |
/// | Clang/GCC | `file.c:3:5: error: … [-W…]`, `fatal error:`, GCC `In function` prelude lines ignored, `collect2: error: …` location-less link failures |
/// | TypeScript | `src/main.ts(3,5): error TS2322: …`, the `file:3:5 - error TS…` form, and `--pretty` location-then-message blocks |
/// | Python | tracebacks anchored at the innermost frame with the exception line as the message, pytest `test.py:12: SomeError` lines |
/// | Java | javac `file.java:14: error: …`, `Exception in thread`/nested stack traces anchored at the first user-code frame, Gradle/JUnit `Test > method() FAILED` blocks (issue #31), `Execution failed for task …` wrappers |
///
/// Matchers auto-detect per line, so one parser fed the default
/// `MatcherKind.all` set handles mixed output. Construct with
/// `ProblemParser.forProgram` to restrict to one toolchain — that
/// also decides the kind stamped on location-less problems.
///
/// Streaming equivalence is an invariant: feeding text in any chunk
/// split yields exactly the problems `parseProblems` finds in the
/// whole text. The parser never traps on arbitrary input —
/// compiler output is untrusted bytes from a remote host.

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
            // `python3.12`, `clang-17`, `gradlew.bat`, …: strip a
            // trailing version-ish suffix and retry the core name.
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

    /// The matcher kind implied by a source-file extension, for the
    /// shared `path:line:col: severity:` shape. Unknown extensions
    /// return `nil` (the parser then falls back to its enabled set).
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
}

/// Parses every problem in a complete output text. Equivalent to
/// feeding the text to a default `ProblemParser` and calling
/// `finish()`.
public func parseProblems(_ text: String) -> [TaskProblem] {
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
    guard s.contains("\u{1B}") else { return s }
    let bytes = Array(s.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
        if bytes[i] != 0x1B {
            let start = i
            while i < bytes.count && bytes[i] != 0x1B {
                i += 1
            }
            out.append(contentsOf: bytes[start..<i])
            continue
        }
        i += 1 // consume ESC
        guard i < bytes.count else { break }
        switch bytes[i] {
        case 0x5B: // '[' CSI: parameter/intermediate bytes, then one final byte.
            i += 1
            while i < bytes.count && !(0x40...0x7E).contains(bytes[i]) {
                i += 1
            }
            i = min(i + 1, bytes.count)
        case 0x5D: // ']' OSC: until BEL or ESC \ (ST).
            i += 1
            while i < bytes.count && bytes[i] != 0x07 && bytes[i] != 0x1B {
                i += 1
            }
            if i < bytes.count && bytes[i] == 0x1B {
                i += 1
            }
            i = min(i + 1, bytes.count)
        case 0x28, 0x29, 0x2A, 0x2B, 0x2D, 0x2E, 0x2F: // ( ) * + - . / charset designation
            i = min(i + 2, bytes.count)
        default: // Two-byte escape (ESC \, ESC M, …): drop both bytes.
            i += 1
        }
    }
    return String(decoding: out, as: UTF8.self)
}

/// Cap on context lines retained per problem. Bounds memory when
/// a hostile/broken tool floods output after a diagnostic.
private let maxContextLines = 16

/// Cap on stack frames retained per problem (issue #47) — a
/// trace longer than this keeps its head, where the throw site
/// and the user's own frames live.
private let maxStackFrames = 64

private struct PendingDiagnostic {
    var severity: ProblemSeverity
    var message: String
    var code: String?
}

private struct PythonTraceState {
    var frames: [(file: String, line: Int)] = []
    var context: [String] = []
}

private struct JavaTraceState {
    var header: String
    /// Qualified frame name (`pkg.Class.method`), the file, and the
    /// 1-based line — the name lets emission skip framework frames
    /// (JUnit/Gradle/`java.base`) when anchoring the problem.
    var frames: [(name: String, file: String, line: Int)] = []
    /// Gradle/JUnit `FAILED` blocks print the exception on its own
    /// indented line right under the header, before the frames;
    /// while this is set, the first such line folds into `header`.
    var expectingExceptionDetail = false
}

/// Streaming problem parser. Feed output in arbitrary chunks;
/// `problems` accumulates every match, and `feed`/`finish` return
/// the problems each call completed.
public struct ProblemParser {
    private var enabled: Set<MatcherKind>
    private var partial: String = ""
    private var pending: PendingDiagnostic?
    private var pendingTsc: (file: String, line: Int?, column: Int?)?
    private var python: PythonTraceState?
    private var java: JavaTraceState?
    private var rustContextIndex: Int?

    /// Every problem matched so far (including one whose context
    /// lines may still accumulate).
    public private(set) var problems: [TaskProblem] = []

    /// A parser recognising only `kinds`. An empty set recognises
    /// nothing.
    public init(kinds: [MatcherKind]) {
        enabled = Set(kinds)
    }

    /// A parser with every matcher enabled (auto-detect per line).
    public init() {
        enabled = Set(MatcherKind.all)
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
        partial = ""
        pending = nil
        pendingTsc = nil
        python = nil
        java = nil
        rustContextIndex = nil
        problems = []
    }

    /// Feeds one streamed chunk; returns the problems *completed*
    /// by this chunk. Chunks may split anywhere, including
    /// mid-line and mid-escape.
    @discardableResult
    public mutating func feed(_ chunk: String) -> [TaskProblem] {
        var done: [TaskProblem] = []
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: "\n") {
            partial += rest[..<newline]
            let line = partial
            partial = ""
            processLine(line, into: &done)
            rest = rest[rest.index(after: newline)...]
        }
        partial += rest
        return done
    }

    /// Feeds one complete line (no trailing `\n` needed).
    @discardableResult
    public mutating func feedLine(_ line: String) -> [TaskProblem] {
        var done: [TaskProblem] = []
        processLine(line, into: &done)
        return done
    }

    /// Flushes the partial line and any pending multi-line
    /// diagnostic, returning the problems completed by the flush.
    @discardableResult
    public mutating func finish() -> [TaskProblem] {
        var done: [TaskProblem] = []
        if !partial.isEmpty {
            let line = partial
            partial = ""
            processLine(line, into: &done)
        }
        flushPending(into: &done)
        if let trace = python {
            python = nil
            emitPython(trace, exception: nil, into: &done)
        }
        if let trace = java {
            java = nil
            emitJava(trace, into: &done)
        }
        return done
    }

    // MARK: - Emission helpers

    /// The fallback kind for location-less problems: the first
    /// enabled in `ALL` order, else Rust.
    private var fallbackKind: MatcherKind {
        MatcherKind.all.first { isEnabled($0) } ?? .rust
    }

    private mutating func emit(_ problem: TaskProblem, into done: inout [TaskProblem]) {
        problems.append(problem)
        done.append(problem)
    }

    /// Emits a pending rustc header (location-less), honouring the
    /// summary-suppression rules.
    private mutating func flushPending(into done: inout [TaskProblem]) {
        if let pending {
            self.pending = nil
            if !isSummary(pending.message) && isEnabled(.rust) {
                var problem = TaskProblem.locationless(
                    severity: pending.severity, message: pending.message, kind: .rust)
                problem.code = pending.code
                emit(problem, into: &done)
            }
        }
        pendingTsc = nil
    }

    private mutating func emitPython(
        _ trace: PythonTraceState, exception: String?, into done: inout [TaskProblem]
    ) {
        guard isEnabled(.python), let frame = trace.frames.last else { return }
        let message = exception ?? "Python traceback"
        var problem = TaskProblem.located(
            severity: .error, message: message, kind: .python,
            file: frame.file, line: frame.line, column: nil)
        problem.context = Array(trace.context.prefix(maxContextLines))
        // Issue #47: keep every frame (outermost first, as
        // printed) for the tappable trace view; the problem
        // itself stays anchored at the innermost frame.
        problem.stackFrames = trace.frames.prefix(maxStackFrames).map {
            ProblemStackFrame(name: "", file: $0.file, line: $0.line, isFramework: false)
        }
        emit(problem, into: &done)
    }

    private mutating func emitJava(_ trace: JavaTraceState, into done: inout [TaskProblem]) {
        guard isEnabled(.java) else { return }
        // Anchor at the first frame in the user's own code: JUnit /
        // Gradle traces lead with framework frames (`org.junit.…`,
        // `java.base/…`) whose lines would jump the reader into
        // library code instead of the failing test (issue #31).
        // A trace with only framework frames falls back to the
        // throw site (first frame), as before.
        let frame = trace.frames.first { !isJavaFrameworkFrame($0.name) } ?? trace.frames.first
        if let frame {
            var problem = TaskProblem.located(
                severity: .error, message: trace.header, kind: .java,
                file: frame.file, line: frame.line, column: nil)
            // Issue #47: keep every frame for the tappable trace
            // view (framework frames included, flagged so the UI
            // can dim them); anchoring is unchanged.
            problem.stackFrames = trace.frames.prefix(maxStackFrames).map {
                ProblemStackFrame(name: $0.name, file: $0.file, line: $0.line)
            }
            emit(problem, into: &done)
        } else {
            emit(TaskProblem.locationless(severity: .error, message: trace.header, kind: .java), into: &done)
        }
    }

    // MARK: - Per-line state machine

    /// Core per-line state machine. `raw` excludes the `\n`.
    private mutating func processLine(_ raw: String, into done: inout [TaskProblem]) {
        var line = stripANSI(raw)
        if line.hasSuffix("\r") { line.removeLast() }
        if let lastCR = line.lastIndex(of: "\r") {
            line = String(line[line.index(after: lastCR)...])
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        if trimmed.isEmpty {
            flushPending(into: &done)
            if let trace = java {
                java = nil
                if !trace.frames.isEmpty {
                    emitJava(trace, into: &done)
                }
            }
            rustContextIndex = nil
            return
        }

        // Inside a Python traceback.
        if python != nil {
            if let frame = parsePythonFrame(trimmed) {
                python?.frames.append(frame)
                return
            }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if (python?.context.count ?? 0) < maxContextLines {
                    python?.context.append(trimmedLineEnd(line))
                }
                return
            }
            let trace = python!
            python = nil
            emitPython(trace, exception: trimmedLineEnd(line), into: &done)
            if line.hasPrefix("Traceback (most recent call last):") {
                python = PythonTraceState()
            }
            return
        }

        // Inside a Java stack trace.
        if java != nil {
            if let frame = parseJavaFrame(trimmed) {
                if let frame {
                    java?.frames.append(frame)
                }
                return
            }
            // Gradle/JUnit `FAILED` header seen: the exception
            // detail is the next indented non-frame line. Fold it
            // into the header so the row reads
            // `Day01Test > part1(): expected: <…> but was: <…>`.
            if java!.expectingExceptionDetail, line.hasPrefix(" ") || line.hasPrefix("\t") {
                java?.header += ": " + trimmedLineEnd(trimmed)
                java?.expectingExceptionDetail = false
                return
            }
            let trace = java!
            java = nil
            if let newTrace = openingJavaTrace(line) {
                // A header with no frames yet, immediately
                // superseded by another header (chained
                // `Caused by:`, next test's `FAILED`): dropped.
                if !trace.frames.isEmpty {
                    emitJava(trace, into: &done)
                }
                java = newTrace
                return
            }
            emitJava(trace, into: &done)
            // Otherwise fall through and process this line afresh.
        }

        // States that open a multi-line diagnostic.
        if line.hasPrefix("Traceback (most recent call last):") && isEnabled(.python) {
            python = PythonTraceState()
            return
        }
        if isEnabled(.java), let trace = openingJavaTrace(line) {
            java = trace
            return
        }

        // rustc pending header awaiting its `-->` location.
        if pending != nil {
            if let (file, lineNumber, column) = parseArrowLocation(trimmed) {
                let held = pending!
                pending = nil
                var problem = TaskProblem.located(
                    severity: held.severity, message: held.message, kind: .rust,
                    file: file, line: lineNumber, column: column)
                problem.code = held.code
                emit(problem, into: &done)
                rustContextIndex = problems.count - 1
                return
            }
            flushPending(into: &done)
        }

        // tsc location awaiting its `error TS…` line.
        if let held = pendingTsc {
            if let (severity, code, message) = parseTscErrorLine(trimmed) {
                pendingTsc = nil
                var problem = TaskProblem.located(
                    severity: severity, message: message, kind: .tsc,
                    file: held.file, line: held.line, column: held.column)
                problem.code = code
                emit(problem, into: &done)
                return
            }
            pendingTsc = nil
        }

        // rustc snippet/context lines for the previous diagnostic.
        if let index = rustContextIndex {
            if isRustSnippetLine(line) {
                if problems[index].context.count < maxContextLines {
                    problems[index].context.append(trimmedLineEnd(line))
                }
                return
            }
        }
        rustContextIndex = nil

        // rustc / cargo header.
        if isEnabled(.rust) {
            if let problem = parseRustPanic(trimmed) {
                emit(problem, into: &done)
                return
            }
            if let (severity, message, code) = parseRustHeader(trimmed) {
                if !isSummary(message) {
                    pending = PendingDiagnostic(severity: severity, message: message, code: code)
                }
                return
            }
            // A bare `-->` with no pending header is a secondary
            // span of an already-emitted diagnostic: ignore it.
            if parseArrowLocation(trimmed) != nil {
                return
            }
        }

        // tsc shapes.
        if isEnabled(.tsc) {
            if let problem = parseTscParen(line) {
                emit(problem, into: &done)
                return
            }
            if let problem = parseTscDash(line) {
                emit(problem, into: &done)
                return
            }
            if let location = parseTscLocationOnly(trimmed) {
                pendingTsc = location
                return
            }
        }

        // Shared `path:line:col: severity:` shape.
        if let colon = parseColonDiagnostic(line) {
            let kind = colon.kind ?? fallbackKind
            // A located diagnostic whose implied kind is disabled
            // is not ours (e.g. a Swift line in a Rust-only parse).
            if colon.kind == nil || isEnabled(colon.kind!) {
                var problem: TaskProblem
                if let file = colon.file {
                    problem = TaskProblem.located(
                        severity: colon.severity, message: colon.message, kind: kind,
                        file: file, line: colon.line, column: colon.column)
                } else {
                    problem = TaskProblem.locationless(
                        severity: colon.severity, message: colon.message, kind: kind)
                }
                problem.code = colon.code
                if !isSummary(colon.message) {
                    emit(problem, into: &done)
                }
            }
            return
        }

        // Gradle task-failure wrapper (`Execution failed for task
        // ':test'.`): the actionable diagnostics were emitted
        // above; this names the failed task (issue #31).
        if isEnabled(.java), trimmed.hasPrefix("Execution failed for task") {
            emit(
                TaskProblem.locationless(
                    severity: .error, message: trimmedLineEnd(trimmed), kind: .java),
                into: &done)
            return
        }

        // Python `path.py:12: SomeError: …` (pytest short summary).
        if isEnabled(.python), let problem = parsePythonColon(line) {
            emit(problem, into: &done)
            return
        }

        // Location-less `error: …` / `warning: …`.
        if let (severity, message) = parseBareSeverityLine(trimmed) {
            guard !isSummary(message), !enabled.isEmpty else { return }
            let kind = fallbackKind
            // Only claim a bare line when it plausibly belongs to
            // an enabled toolchain. In auto-detect mode exclude
            // package-manager banners (`npm …`, `make …`). In
            // single-kind mode only bare *errors* are claimed
            // (linker/driver failures) — a single-kind parser fed
            // a foreign toolchain's bare warnings stays silent.
            let emitBare: Bool
            if enabled.count >= 6 {
                emitBare = !trimmed.hasPrefix("npm ") && !trimmed.hasPrefix("make")
            } else if enabled.count == 1 {
                emitBare = severity == .error && kind != .rust
            } else {
                emitBare = false
            }
            if emitBare {
                emit(TaskProblem.locationless(severity: severity, message: message, kind: kind), into: &done)
            }
        }
    }
}

// MARK: - Line-shape parsers (pure functions)

/// Trailing-whitespace trim only (context lines keep their
/// leading indentation, matching the core's `trim_end`).
private func trimmedLineEnd(_ line: String) -> String {
    var end = line.endIndex
    while end > line.startIndex {
        let previous = line.index(before: end)
        guard line[previous] == " " || line[previous] == "\t" || line[previous] == "\r" else { break }
        end = previous
    }
    return String(line[..<end])
}

private struct ColonDiagnostic {
    var severity: ProblemSeverity
    var message: String
    var code: String?
    var file: String?
    var line: Int?
    var column: Int?
    var kind: MatcherKind?
}

/// Summary lines cargo/rustc print after the real diagnostics; the
/// real problems were already emitted, so these would double-count.
private func isSummary(_ message: String) -> Bool {
    message.hasPrefix("could not compile")
        || message.hasPrefix("aborting")
        || message.hasPrefix("build failed")
}

/// Splits `s` at its last `:` when the tail is all digits.
private func splitLeadingNumber(_ s: String) -> (head: String, number: Int)? {
    guard let colon = s.lastIndex(of: ":") else { return nil }
    let tail = s[s.index(after: colon)...]
    guard !tail.isEmpty, tail.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
    guard let value = Int(tail) else { return nil }
    return (String(s[..<colon]), value)
}

/// Parses a trailing `:line[:col]` (or `:line`) off `s`. The file
/// part must be non-empty. `0` positions are preserved here;
/// callers map the toolchains' 0 sentinel via `TaskProblem.located`.
private func parseLocationSuffix(_ s: String) -> (file: String, line: Int?, column: Int?)? {
    let trimmed = s.trimmingCharacters(in: .whitespaces)
    guard let (firstHead, firstNumber) = splitLeadingNumber(trimmed) else { return nil }
    if let (file, lineNumber) = splitLeadingNumber(firstHead) {
        guard !file.isEmpty else { return nil }
        return (file, lineNumber, firstNumber)
    }
    guard !firstHead.isEmpty else { return nil }
    return (firstHead, firstNumber, nil)
}

/// Strips a trailing clang-style `[-Wflag]` into a code, and trims.
private func cleanMessage(_ msg: String) -> (message: String, code: String?) {
    let trimmed = msg.trimmingCharacters(in: .whitespaces)
    if trimmed.hasSuffix("]"), let open = trimmed.lastIndex(of: "[") {
        let inner = trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)]
        if inner.hasPrefix("-"), !inner.contains(" ") {
            let head = trimmed[..<open].trimmingCharacters(in: .whitespaces)
            return (head, String(inner))
        }
    }
    return (trimmed, nil)
}

/// Finds `: error:` / `: warning:` / `: note:` / `: fatal error:`
/// segments and parses the location to their left. Returns the
/// first segment that yields a located (or plausible location-less,
/// e.g. `collect2: error:`) diagnostic.
private func parseColonDiagnostic(_ line: String) -> ColonDiagnostic? {
    var searchFrom = line.startIndex
    while let colon = line[searchFrom...].firstIndex(of: ":") {
        let afterColon = line[line.index(after: colon)...]
        let restTrimmed = afterColon.drop(while: { $0 == " " || $0 == "\t" })
        let severity: ProblemSeverity
        let after: Substring
        if restTrimmed.hasPrefix("fatal error:") {
            severity = .error
            after = restTrimmed.dropFirst("fatal error:".count)
        } else if restTrimmed.hasPrefix("error:") {
            severity = .error
            after = restTrimmed.dropFirst("error:".count)
        } else if restTrimmed.hasPrefix("warning:") {
            severity = .warning
            after = restTrimmed.dropFirst("warning:".count)
        } else if restTrimmed.hasPrefix("note:") {
            severity = .note
            after = restTrimmed.dropFirst("note:".count)
        } else {
            searchFrom = line.index(after: colon)
            continue
        }
        let left = line[..<colon]
        let (message, code) = cleanMessage(String(after))
        if let (file, lineNumber, column) = parseLocationSuffix(String(left)) {
            return ColonDiagnostic(
                severity: severity, message: message, code: code,
                file: file, line: lineNumber, column: column,
                kind: MatcherKind.fromExtension(file))
        }
        // `collect2: error: ld returned 1 …`: a bare tool name (no
        // path separators/digits) before the severity is a
        // location-less failure, not junk.
        let tool = left.trimmingCharacters(in: .whitespaces)
        if !tool.isEmpty, !tool.contains(" "), !tool.contains(where: { $0.isNumber }) {
            return ColonDiagnostic(
                severity: severity, message: message, code: code,
                file: nil, line: nil, column: nil, kind: nil)
        }
        return nil
    }
    return nil
}

/// Parses a bare `error: msg` / `warning: msg` / `note: msg` line.
private func parseBareSeverityLine(_ trimmed: String) -> (ProblemSeverity, String)? {
    for (word, severity) in [("error:", ProblemSeverity.error),
                             ("warning:", .warning),
                             ("note:", .note)] {
        if trimmed.hasPrefix(word) {
            return (severity, String(trimmed.dropFirst(word.count)).trimmingCharacters(in: .whitespaces))
        }
    }
    return nil
}

/// Parses `error[E0308]: msg` / `warning: msg` / `note: msg` /
/// `help: msg` rustc headers (on the trimmed line).
private func parseRustHeader(_ trimmed: String) -> (ProblemSeverity, String, String?)? {
    let severity: ProblemSeverity
    let rest: Substring
    if trimmed.hasPrefix("error") {
        severity = .error
        rest = trimmed.dropFirst("error".count)
    } else if trimmed.hasPrefix("warning") {
        severity = .warning
        rest = trimmed.dropFirst("warning".count)
    } else if trimmed.hasPrefix("note") {
        severity = .note
        rest = trimmed.dropFirst("note".count)
    } else if trimmed.hasPrefix("help") {
        severity = .note
        rest = trimmed.dropFirst("help".count)
    } else {
        return nil
    }
    var code: String?
    var remainder = rest
    if remainder.hasPrefix("[") {
        guard let close = remainder.firstIndex(of: "]") else { return nil }
        code = String(remainder[remainder.index(after: remainder.startIndex)..<close])
        remainder = remainder[remainder.index(after: close)...]
    }
    guard remainder.hasPrefix(":") else { return nil }
    let message = String(remainder.dropFirst()).trimmingCharacters(in: .whitespaces)
    guard !message.isEmpty else { return nil }
    return (severity, message, code)
}

/// Parses `-->` / `:::` location lines: `--> src/main.rs:4:13`.
private func parseArrowLocation(_ trimmed: String) -> (String, Int?, Int?)? {
    let rest: Substring
    if trimmed.hasPrefix("-->") {
        rest = trimmed.dropFirst(3)
    } else if trimmed.hasPrefix(":::") {
        rest = trimmed.dropFirst(3)
    } else {
        return nil
    }
    guard let token = rest.split(separator: " ", omittingEmptySubsequences: true).first
        ?? rest.split(separator: "\t", omittingEmptySubsequences: true).first
    else { return nil }
    let tokenText = token.hasSuffix(":") ? String(token.dropLast()) : String(token)
    return parseLocationSuffix(tokenText)
}

/// Whether a line is rustc snippet/gutter context for the previous
/// diagnostic: `   |`, ` 2 | let x = …;`, `   = note: …`.
private func isRustSnippetLine(_ line: String) -> Bool {
    var t = line.drop(while: { $0 == " " || $0 == "\t" })
    if t.hasPrefix("|") || t.hasPrefix("=") {
        return true
    }
    t = t.drop(while: { $0.isNumber || $0 == " " })
    return t.hasPrefix("|")
}

/// Parses rustc panic lines in both spellings:
/// `thread 'x' panicked at src/main.rs:2:5:` (message on following
/// lines — emitted as the message tail when present) and the legacy
/// `thread 'x' panicked at 'msg', src/main.rs:2:5`.
private func parseRustPanic(_ trimmed: String) -> TaskProblem? {
    guard let at = trimmed.range(of: "panicked at ") else { return nil }
    guard trimmed[..<at.lowerBound].contains("thread ") else { return nil }
    let rest = String(trimmed[at.upperBound...]).trimmingCharacters(in: .whitespaces)
    // Legacy: `panicked at 'explicit panic', src/main.rs:2:5`
    if rest.hasPrefix("'") {
        let quoted = rest.dropFirst()
        if let end = quoted.firstIndex(of: "'") {
            let message = String(quoted[..<end])
            var loc = String(quoted[quoted.index(after: end)...])
            while loc.hasPrefix(",") || loc.hasPrefix(" ") {
                loc.removeFirst()
            }
            let token = loc.split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? loc
            let tokenText = token.hasSuffix(":") ? String(token.dropLast()) : token
            if let (file, lineNumber, column) = parseLocationSuffix(tokenText) {
                return TaskProblem.located(
                    severity: .error, message: message, kind: .rust,
                    file: file, line: lineNumber, column: column)
            }
            return TaskProblem.locationless(severity: .error, message: message, kind: .rust)
        }
    }
    // Modern: `panicked at src/main.rs:2:5:` + optional `: message`
    let tokenRaw: String
    var tail = ""
    if let split = rest.firstIndex(where: { $0 == " " || $0 == "\t" }) {
        tokenRaw = String(rest[..<split])
        tail = String(rest[split...]).trimmingCharacters(in: .whitespaces)
    } else {
        tokenRaw = rest
    }
    let tokenText = tokenRaw.hasSuffix(":") ? String(tokenRaw.dropLast()) : tokenRaw
    while tail.hasPrefix(":") {
        tail.removeFirst()
    }
    let tailTrimmed = tail.trimmingCharacters(in: .whitespaces)
    guard let (file, lineNumber, column) = parseLocationSuffix(tokenText) else { return nil }
    let message = tailTrimmed.isEmpty ? "panicked" : tailTrimmed
    return TaskProblem.located(
        severity: .error, message: message, kind: .rust,
        file: file, line: lineNumber, column: column)
}

/// Parses `error TS2322: msg` / `warning TS6133: msg` severity
/// segments (the part after a location, in either tsc shape).
private func parseTscSeverity(_ rest: String) -> (ProblemSeverity, String, String)? {
    let severity: ProblemSeverity
    let tail: String
    if rest.hasPrefix("error TS") {
        severity = .error
        tail = String(rest.dropFirst("error TS".count))
    } else if rest.hasPrefix("warning TS") {
        severity = .warning
        tail = String(rest.dropFirst("warning TS".count))
    } else {
        return nil
    }
    guard let colon = tail.firstIndex(of: ":") else { return nil }
    let digits = tail[..<colon].trimmingCharacters(in: .whitespaces)
    guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
    let message = String(tail[tail.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
    guard !message.isEmpty else { return nil }
    return (severity, "TS\(digits)", message)
}

/// Parses `src/main.ts(3,5): error TS2322: msg` (column optional).
private func parseTscParen(_ line: String) -> TaskProblem? {
    guard let open = line.firstIndex(of: "(") else { return nil }
    let afterOpen = line[line.index(after: open)...]
    guard let closeOffset = afterOpen.firstIndex(of: ")") else { return nil }
    let inside = afterOpen[..<closeOffset]
    let parts = inside.split(separator: ",", omittingEmptySubsequences: false)
    guard let first = parts.first,
          let lineNumber = Int(first.trimmingCharacters(in: .whitespaces)) else { return nil }
    var column: Int?
    if parts.count == 2 {
        guard let value = Int(parts[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        column = value
    } else if parts.count != 1 {
        return nil
    }
    let file = line[..<open].trimmingCharacters(in: .whitespaces)
    guard !file.isEmpty else { return nil }
    var rest = String(line[line.index(after: closeOffset)...]).drop(while: { $0 == " " || $0 == "\t" })
    guard rest.hasPrefix(":") else { return nil }
    rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
    guard let (severity, code, message) = parseTscSeverity(String(rest)) else { return nil }
    var problem = TaskProblem.located(
        severity: severity, message: message, kind: .tsc,
        file: file, line: lineNumber, column: column)
    problem.code = code
    return problem
}

/// Parses `src/main.ts:3:5 - error TS2322: msg` (tsc's non-pretty
/// long form).
private func parseTscDash(_ line: String) -> TaskProblem? {
    for (marker, severity) in [(" - error TS", ProblemSeverity.error),
                               (" - warning TS", .warning)] {
        guard let at = line.range(of: marker) else { continue }
        guard let (file, lineNumber, column) = parseLocationSuffix(String(line[..<at.lowerBound])) else { continue }
        let rest = line[at.upperBound...]
        guard let codeEnd = rest.firstIndex(of: ":") else { return nil }
        let code = "TS" + String(rest[..<codeEnd]).trimmingCharacters(in: .whitespaces)
        let message = String(rest[rest.index(after: codeEnd)...]).trimmingCharacters(in: .whitespaces)
        guard !message.isEmpty else { return nil }
        var problem = TaskProblem.located(
            severity: severity, message: message, kind: .tsc,
            file: file, line: lineNumber, column: column)
        problem.code = code
        return problem
    }
    return nil
}

/// Parses a following-line `error TS2322: msg` (tsc `--pretty` block).
private func parseTscErrorLine(_ trimmed: String) -> (ProblemSeverity, String, String)? {
    parseTscSeverity(trimmed)
}

/// Whether the whole trimmed line is just a `path:line[:col]`
/// location (tsc `--pretty` prints the location on its own line).
private func parseTscLocationOnly(
    _ trimmed: String
) -> (file: String, line: Int?, column: Int?)? {
    guard !trimmed.contains(" ") else { return nil }
    guard let (file, lineNumber, column) = parseLocationSuffix(trimmed) else { return nil }
    // Require a source-ish extension so stray `12:30` times or
    // `error: …` fragments never arm the pending state.
    guard MatcherKind.fromExtension(file) == .tsc else { return nil }
    return (file, lineNumber, column)
}

/// Parses a Python frame line body: `File "x.py", line 12, in f`
/// (on the trimmed line).
private func parsePythonFrame(_ trimmed: String) -> (file: String, line: Int)? {
    guard trimmed.hasPrefix("File \"") else { return nil }
    let rest = trimmed.dropFirst("File \"".count)
    guard let close = rest.firstIndex(of: "\"") else { return nil }
    let file = rest[..<close]
    let after = rest[rest.index(close, offsetBy: 1)...]
    guard after.hasPrefix(", line ") else { return nil }
    let digits = after.dropFirst(", line ".count).prefix(while: { $0.isNumber && $0.isASCII })
    guard !digits.isEmpty, !file.isEmpty, let line = Int(digits) else { return nil }
    return (String(file), line)
}

/// Parses a pytest-style `tests/test_x.py:12: SomeError: msg` line.
private func parsePythonColon(_ line: String) -> TaskProblem? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    // Anchor on the first `.py:` so directories named `*.py` in the
    // middle of a path cannot confuse the split.
    guard let dotPy = trimmed.range(of: ".py:") else { return nil }
    let pathEnd = trimmed.index(dotPy.lowerBound, offsetBy: 3)
    let file = String(trimmed[..<pathEnd])
    var rest = trimmed[pathEnd...]
    guard rest.hasPrefix(":") else { return nil }
    rest = rest.dropFirst()
    let digits = rest.prefix(while: { $0.isNumber && $0.isASCII })
    guard !digits.isEmpty, let number = Int(digits), number != 0 else { return nil }
    rest = rest.dropFirst(digits.count)
    guard rest.hasPrefix(":") else { return nil }
    let tail = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
    let nameEnd = tail.firstIndex(where: { !($0.isLetter || $0.isNumber || $0 == "_") }) ?? tail.endIndex
    let name = tail[..<nameEnd]
    guard let first = name.first, first.isUppercase, name.count >= 2 else { return nil }
    let after = tail[nameEnd...]
    guard after.isEmpty || after.hasPrefix(":") || after.hasPrefix(" ") else { return nil }
    return TaskProblem.located(
        severity: .error, message: tail, kind: .python,
        file: file, line: number, column: nil)
}

/// Whether a line opens a Java exception header.
private func isJavaExceptionHeader(_ line: String) -> Bool {
    line.hasPrefix("Exception in thread")
        || line.hasPrefix("Caused by:")
        || line.hasPrefix("Error in thread")
}

/// The message for a Java trace: the header minus `Caused by: `.
private func javaHeaderMessage(_ line: String) -> String {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("Caused by:") {
        return String(trimmed.dropFirst("Caused by:".count)).trimmingCharacters(in: .whitespaces)
    }
    return trimmed
}

/// Parses a Java frame line `at pkg.Class.method(File.java:12)`.
/// Returns `some(nil)` for a frame with no usable location (native
/// / unknown source), `some(name+location)` for a located frame,
/// and `nil` when the line is not a frame at all.
private func parseJavaFrame(_ trimmed: String) -> (name: String, file: String, line: Int)?? {
    guard trimmed.hasPrefix("at ") else { return nil }
    let rest = trimmed.dropFirst(3)
    guard let open = rest.lastIndex(of: "(") else { return nil }
    let name = String(rest[..<open])
    var inside = rest[rest.index(after: open)...]
    guard inside.hasSuffix(")") else { return nil }
    inside = inside.dropLast()
    if let (file, lineNumber, _) = parseLocationSuffix(String(inside)),
       let lineNumber, lineNumber > 0, !file.isEmpty {
        return .some((name: name, file: file, line: lineNumber))
    }
    return .some(nil)
}

/// Whether a frame belongs to the JDK / test framework rather
/// than the user's code (issue #31): qualified names under the
/// standard platform packages, JUnit, or Gradle's own runtime.
private func isJavaFrameworkFrame(_ qualifiedName: String) -> Bool {
    // Single source in `ProblemStackFrame` (issue #47), shared
    // with the trace view's framework dimming.
    ProblemStackFrame.isFrameworkName(qualifiedName)
}

/// Whether an indented line is a bare Java exception-class line
/// (`org.opentest4j.AssertionFailedError: expected: …`), the shape
/// JUnit/Gradle nest under a `FAILED` test header. The class token
/// must be a dotted identifier whose last component names an
/// exception/error type, so indented compiler continuations
/// (`symbol: …`, `location: …`) never open a trace.
private func isJavaExceptionClassLine(_ trimmed: String) -> Bool {
    let token = trimmed.prefix(while: { $0 != ":" && $0 != " " && $0 != "\t" })
    guard !token.isEmpty else { return false }
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.allSatisfy({ part in
        !part.isEmpty
            && part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" }
            && (part.first?.isLetter == true || part.first == "_")
    }) else { return false }
    guard let last = parts.last.map(String.init) else { return false }
    return last.hasSuffix("Exception") || last.hasSuffix("Error") || last.hasSuffix("Throwable")
}

/// The Java trace state a line opens, if any (issue #31):
/// `Exception in thread …` / `Caused by:` headers, Gradle/JUnit
/// `Test > method() FAILED` headers, and indented bare
/// exception-class lines.
private func openingJavaTrace(_ line: String) -> JavaTraceState? {
    if isJavaExceptionHeader(line) {
        return JavaTraceState(header: javaHeaderMessage(line))
    }
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasSuffix(" FAILED"), trimmed.contains(" > ") {
        return JavaTraceState(
            header: String(trimmed.dropLast(" FAILED".count)),
            expectingExceptionDetail: true)
    }
    if (line.hasPrefix(" ") || line.hasPrefix("\t")), isJavaExceptionClassLine(trimmed) {
        return JavaTraceState(header: trimmedLineEnd(trimmed))
    }
    return nil
}
