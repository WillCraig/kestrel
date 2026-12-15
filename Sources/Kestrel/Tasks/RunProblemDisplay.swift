import Foundation

/// One frame of a Java/Python stack trace carried by a
/// `TaskProblem` (issue #47): a tappable jump target in the
/// Problems list's stack-trace view. `name` is the qualified
/// method (`aoc.Day01.solve`) for Java frames and empty for
/// Python frames (whose lines carry no function name in the
/// `File "…", line N` shape). `isFramework` marks JDK/JUnit/
/// Gradle frames so the trace view can dim them — the user
/// cares about the first frame in their own code.
public struct ProblemStackFrame: Equatable, Hashable {
    public var name: String
    public var file: String
    /// 1-based line in `file`.
    public var line: Int
    public var isFramework: Bool

    public init(name: String, file: String, line: Int, isFramework: Bool? = nil) {
        self.name = name
        self.file = file
        self.line = line
        self.isFramework = isFramework ?? Self.isFrameworkName(name)
    }

    /// Whether a qualified Java frame name belongs to the JDK,
    /// the test framework, or the build tool rather than user
    /// code. Mirrors the mirror parser's frame filter
    /// (`ProblemMatcher.swift`), which anchors a trace's problem
    /// at the first non-framework frame.
    public static func isFrameworkName(_ qualifiedName: String) -> Bool {
        let prefixes = [
            "java.", "javax.", "jdk.", "sun.", "com.sun.", "kotlin.",
            "org.junit.", "org.opentest4j.", "org.gradle.", "org.apache.maven.",
            "scala.",
        ]
        return prefixes.contains { qualifiedName.hasPrefix($0) }
    }

    /// Parses one Java frame line (`at aoc.Day01.solve(Day01.java:9)`)
    /// into a stack frame, or `nil` when the line is not a located
    /// Java frame. Used to lift frames out of problem `context`
    /// lines when a producer (the core problems JSON, today)
    /// carries the trace there instead of as structured frames.
    public static func parseJavaFrameLine(_ trimmed: String) -> ProblemStackFrame? {
        guard trimmed.hasPrefix("at ") else { return nil }
        let rest = trimmed.dropFirst(3)
        guard let open = rest.lastIndex(of: "(") else { return nil }
        let name = String(rest[..<open])
        var inside = rest[rest.index(after: open)...]
        guard inside.hasSuffix(")") else { return nil }
        inside = inside.dropLast()
        // Trailing `:line` off `File.java:12` (digits only).
        guard let colon = inside.lastIndex(of: ":") else { return nil }
        let digits = inside[inside.index(after: colon)...]
        guard !digits.isEmpty,
              digits.allSatisfy({ $0.isNumber && $0.isASCII }),
              let line = Int(digits), line > 0
        else { return nil }
        let file = String(inside[..<colon])
        guard !file.isEmpty else { return nil }
        return ProblemStackFrame(name: name, file: file, line: line)
    }
}

/// One squiggle underline to paint in the editor (issue #47):
/// a 0-based line and display column (tab-expanded, the frame
/// builder's coordinates) plus a length in display columns.
/// Length 0 marks a problem on an empty line: it still earns a
/// gutter marker, but there is nothing to underline.
public struct RunProblemUnderline: Equatable {
    public var lineIndex: Int
    public var columnIndex: Int
    public var length: Int
    public var severity: ProblemSeverity

    public init(lineIndex: Int, columnIndex: Int, length: Int, severity: ProblemSeverity) {
        self.lineIndex = lineIndex
        self.columnIndex = columnIndex
        self.length = length
        self.severity = severity
    }
}

/// Everything the editor needs to show one document's run
/// problems: squiggles, VoiceOver diagnostics, and the worst
/// severity per 1-based line for gutter markers.
public struct RunProblemMarkers: Equatable {
    public var underlines: [RunProblemUnderline] = []
    public var diagnostics: [EditorDiagnostic] = []
    /// 1-based line → worst severity reported on it.
    public var gutterSeverityByLine: [Int: ProblemSeverity] = [:]

    public init() {}
}

/// One problem inside a `ProblemSection`: the problem plus its
/// index in the runner's flat problem list (the identity
/// SwiftUI rows and trace-expansion state key on).
public struct ProblemEntry: Identifiable {
    public var index: Int
    public var problem: TaskProblem
    public var id: Int { index }

    public init(index: Int, problem: TaskProblem) {
        self.index = index
        self.problem = problem
    }
}

/// One file group in the Problems list (issue #47). Located
/// groups appear in first-appearance order; the location-less
/// group (`file == nil`, problems like linker failures) is last.
public struct ProblemSection: Identifiable {
    public var id: String
    public var file: String?
    /// Problems in run order.
    public var problems: [ProblemEntry]

    public init(file: String?, problems: [ProblemEntry]) {
        self.file = file
        self.id = file ?? "__no_location__"
        self.problems = problems
    }
}

/// Pure mapping from run problems to editor display (issue #47):
/// which problems belong to the open document, where their
/// squiggles and gutter markers go, what VoiceOver should say,
/// and how the Problems list groups them. No view state lives
/// here — the window recomputes markers from the runner's
/// current problems whenever either changes.
public enum RunProblemDisplay {

    // MARK: - Document matching

    /// Whether a problem's file (as written by the toolchain,
    /// often workspace-relative or a bare stack-frame name like
    /// `Day01.java`) refers to the document at `documentPath`.
    /// A bare name matches by basename, the same rule the
    /// jump-to-problem path resolves with.
    public static func matchesDocument(problemFile: String?, documentPath: String?) -> Bool {
        guard let problemFile, let documentPath, !problemFile.isEmpty else { return false }
        if documentPath == problemFile { return true }
        if documentPath.hasSuffix("/" + problemFile) { return true }
        return (problemFile as NSString).lastPathComponent
            == (documentPath as NSString).lastPathComponent
    }

    // MARK: - Editor markers

    /// Underlines, diagnostics, and gutter severities for the
    /// problems that belong to the document at `documentPath`
    /// with the given `text`. Problems pointing past the end of
    /// the document (the file changed since the run) are
    /// skipped — they would clamp onto unrelated lines.
    ///
    /// Columns: toolchains report 1-based character columns;
    /// underlines carry tab-expanded display columns (the
    /// frame builder's space), diagnostics carry a `Character`
    /// range into the line. With a column, the underline covers
    /// the identifier run around it (or the single offending
    /// character); without one, the line's trimmed content.
    public static func markers(
        problems: [TaskProblem],
        documentPath: String?,
        text: String
    ) -> RunProblemMarkers {
        var result = RunProblemMarkers()
        guard documentPath != nil else { return result }
        let builder = EditorFrameBuilder()
        let lines = builder.splitLines(text)
        for problem in problems {
            guard matchesDocument(problemFile: problem.file, documentPath: documentPath),
                  let problemLine = problem.line
            else { continue }
            let lineIndex = problemLine - 1
            guard lineIndex >= 0, lineIndex < lines.count else { continue }
            let line = lines[lineIndex]

            let charRange = tokenCharRange(problem: problem, line: line)
            let startColumn = displayColumn(
                ofCharIndex: line.startCharIndex + charRange.lowerBound,
                in: lines, builder: builder)
            let displayLength = displayColumn(
                ofCharIndex: line.startCharIndex + charRange.upperBound,
                in: lines, builder: builder) - startColumn
            result.underlines.append(RunProblemUnderline(
                lineIndex: lineIndex,
                columnIndex: startColumn,
                length: max(0, displayLength),
                severity: problem.severity))
            result.diagnostics.append(EditorDiagnostic(
                severity: editorSeverity(of: problem.severity),
                message: problem.message,
                charRange: (line.startCharIndex + charRange.lowerBound) ..<
                    (line.startCharIndex + charRange.upperBound),
                source: problem.kind.rawValue))
            let worst = result.gutterSeverityByLine[problemLine]
            if worst == nil || severityRank(problem.severity) > severityRank(worst!) {
                result.gutterSeverityByLine[problemLine] = problem.severity
            }
        }
        return result
    }

    private static func severityRank(_ severity: ProblemSeverity) -> Int {
        switch severity {
        case .note: return 0
        case .warning: return 1
        case .error: return 2
        }
    }

    private static func editorSeverity(of severity: ProblemSeverity) -> EditorDiagnosticSeverity {
        switch severity {
        case .error: return .error
        case .warning: return .warning
        case .note: return .information
        }
    }

    /// The line-local `Character` range a problem underlines:
    /// the identifier run around its column, that single
    /// character when it is not an identifier character, or the
    /// trimmed line content when the toolchain gave no column.
    private static func tokenCharRange(
        problem: TaskProblem, line: EditorFrameBuilder.TextLine
    ) -> Range<Int> {
        let chars = Array(line.text)
        if let column = problem.column, column > 0 {
            let at = min(column - 1, chars.count)
            guard at < chars.count else { return chars.count..<chars.count }
            if isIdentifierChar(chars[at]) {
                var lower = at
                while lower > 0, isIdentifierChar(chars[lower - 1]) { lower -= 1 }
                var upper = at + 1
                while upper < chars.count, isIdentifierChar(chars[upper]) { upper += 1 }
                return lower..<upper
            }
            return at..<(at + 1)
        }
        var lower = 0
        while lower < chars.count, chars[lower] == " " || chars[lower] == "\t" { lower += 1 }
        var upper = chars.count
        while upper > lower, chars[upper - 1] == " " || chars[upper - 1] == "\t" { upper -= 1 }
        return lower..<upper
    }

    private static func isIdentifierChar(_ char: Character) -> Bool {
        char == "_" || char == "$" || char.isLetter || char.isNumber
    }

    private static func displayColumn(
        ofCharIndex charIndex: Int,
        in lines: [EditorFrameBuilder.TextLine],
        builder: EditorFrameBuilder
    ) -> Int {
        builder.lineAndDisplayColumn(forCharIndex: charIndex, lines: lines).column
    }

    // MARK: - Problems-list grouping

    /// Groups problems by file for the Problems list, located
    /// groups in first-appearance order and the location-less
    /// group last. Order within a group is run order.
    public static func sections(problems: [TaskProblem]) -> [ProblemSection] {
        var order: [String] = []
        var byKey: [String: ProblemSection] = [:]
        for (index, problem) in problems.enumerated() {
            let key = problem.file ?? "__no_location__"
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = ProblemSection(file: problem.file, problems: [])
            }
            byKey[key]?.problems.append(ProblemEntry(index: index, problem: problem))
        }
        var result = order.compactMap { byKey[$0] }
        if let locationless = result.firstIndex(where: { $0.file == nil }) {
            result.append(result.remove(at: locationless))
        }
        return result
    }

    /// The `TaskProblem` a stack-trace frame row jumps with:
    /// the frame's file/line, the frame name as the message.
    public static func problem(forFrame frame: ProblemStackFrame) -> TaskProblem {
        TaskProblem(
            severity: .error,
            message: frame.name.isEmpty ? "\(frame.file):\(frame.line)" : frame.name,
            file: frame.file,
            line: frame.line,
            kind: .java)
    }

    // MARK: - Stack-frame enrichment

    /// Attaches stack frames parsed from complete run `output`
    /// to problems that carry none (issue #47). The core
    /// problems parser at the pinned revision anchors a Java
    /// trace at one frame and exports no structured frames, so
    /// live-run problems arrive frameless; the Swift mirror
    /// parser (which mirrors the same core grammar) does retain
    /// frames, and this grafts them on by matching, in order:
    /// kind+file+line+message, then unique kind+message, then
    /// unique kind+file+line. Each parsed trace attaches once;
    /// unmatched problems pass through unchanged.
    public static func attachStackFrames(
        to problems: [TaskProblem], parsedFromOutput output: String
    ) -> [TaskProblem] {
        var sources = parseProblems(output).filter { !$0.stackFrames.isEmpty }
        guard !sources.isEmpty else { return problems }
        return problems.map { problem in
            guard problem.stackFrames.isEmpty else { return problem }
            var match: TaskProblem?
            if let exact = sources.firstIndex(where: {
                $0.kind == problem.kind && $0.file == problem.file
                    && $0.line == problem.line && $0.message == problem.message
            }) {
                match = sources.remove(at: exact)
            } else if let byMessage = uniqueIndex(in: sources, matching: {
                $0.kind == problem.kind && $0.message == problem.message
            }) {
                match = sources.remove(at: byMessage)
            } else if let byLocation = uniqueIndex(in: sources, matching: {
                $0.kind == problem.kind && $0.file == problem.file && $0.line == problem.line
            }) {
                match = sources.remove(at: byLocation)
            }
            guard let match else { return problem }
            var enriched = problem
            enriched.stackFrames = match.stackFrames
            return enriched
        }
    }

    private static func uniqueIndex(
        in problems: [TaskProblem], matching predicate: (TaskProblem) -> Bool
    ) -> Int? {
        var found: Int?
        for (index, problem) in problems.enumerated() where predicate(problem) {
            if found != nil { return nil }
            found = index
        }
        return found
    }
}
