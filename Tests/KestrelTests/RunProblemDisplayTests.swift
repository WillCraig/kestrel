import CoreText
import UIKit
import XCTest

@testable import Kestrel

/// Run-problem display (issue #47): problems from the core
/// tasks/problems parser mapped to editor underlines, gutter
/// markers and diagnostics; grouped Problems list sections;
/// tappable stack-trace frames; clear-on-success. Unit tests
/// only — no XCUITests tonight by instruction.
final class RunProblemDisplayTests: XCTestCase {

    // MARK: - Core bridge (kestrel_tasks_parse_problems)

    func testCoreParseProblemsFindsJavacError() throws {
        let problems = try TaskProblemsParser.parseProblems(
            "src/main/java/aoc/Day01.java:14:17: error: ';' expected\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems.first?.file, "src/main/java/aoc/Day01.java")
        XCTAssertEqual(problems.first?.line, 14)
        XCTAssertEqual(problems.first?.column, 17)
        XCTAssertEqual(problems.first?.severity, .error)
        XCTAssertEqual(problems.first?.kind, .java)
        XCTAssertTrue(problems.first?.message.contains("expected") ?? false)
    }

    func testCoreParseProblemsEmptyOutput() throws {
        let problems = try TaskProblemsParser.parseProblems("Part 1: 42\nBUILD SUCCESSFUL\n")
        XCTAssertEqual(problems, [])
    }

    // MARK: - Document matching

    func testMatchesDocumentBySuffixAndBasename() {
        XCTAssertTrue(RunProblemDisplay.matchesDocument(
            problemFile: "src/main/java/aoc/Day01.java",
            documentPath: "/w/aoc/src/main/java/aoc/Day01.java"))
        XCTAssertTrue(RunProblemDisplay.matchesDocument(
            problemFile: "Day01.java", documentPath: "/w/src/Day01.java"))
        XCTAssertTrue(RunProblemDisplay.matchesDocument(
            problemFile: "/abs/Day01.java", documentPath: "/abs/Day01.java"))
        XCTAssertFalse(RunProblemDisplay.matchesDocument(
            problemFile: "Day02.java", documentPath: "/w/src/Day01.java"))
        XCTAssertFalse(RunProblemDisplay.matchesDocument(
            problemFile: nil, documentPath: "/w/src/Day01.java"))
        XCTAssertFalse(RunProblemDisplay.matchesDocument(
            problemFile: "Day01.java", documentPath: nil))
    }

    // MARK: - Underlines / diagnostics / gutter

    private let javaDoc = """
        package aoc;

        public class Day01 {
            public int solve(String s) {
                int answer = Integer.parseInt(s)
                return answer;
            }
        }
        """

    func testJavacColumnUnderlinesIdentifierToken() {
        // Line 5 (1-based): "        int answer = ..." — 8 spaces
        // (cols 1-8), "int" (9-11), space (12), so col 13 is the
        // 'a' of `answer`. The underline covers the identifier.
        let problem = TaskProblem(
            severity: .error, message: "';' expected",
            file: "src/main/java/aoc/Day01.java", line: 5, column: 13, kind: .java)
        let markers = RunProblemDisplay.markers(
            problems: [problem],
            documentPath: "/w/src/main/java/aoc/Day01.java",
            text: javaDoc)
        XCTAssertEqual(markers.underlines.count, 1)
        XCTAssertEqual(markers.underlines.first?.lineIndex, 4)
        XCTAssertEqual(markers.underlines.first?.columnIndex, 12)
        XCTAssertEqual(markers.underlines.first?.length, 6) // "answer"
        XCTAssertEqual(markers.underlines.first?.severity, .error)
        XCTAssertEqual(markers.gutterSeverityByLine, [5: .error])

        XCTAssertEqual(markers.diagnostics.count, 1)
        let diagnostic = markers.diagnostics.first
        XCTAssertEqual(diagnostic?.severity, .error)
        XCTAssertEqual(diagnostic?.message, "';' expected")
        XCTAssertEqual(diagnostic?.source, "java")
        let lines = EditorFrameBuilder().splitLines(javaDoc)
        let range = diagnostic!.clampedCharRange(in: javaDoc)
        let token = String(javaDoc.prefix(range.upperBound).suffix(range.count))
        XCTAssertEqual(token, "answer")
        XCTAssertEqual(lines[4].startCharIndex + 12, range.lowerBound)
    }

    func testNoColumnProblemUnderlinesTrimmedLine() {
        let problem = TaskProblem(
            severity: .error, message: "NumberFormatException",
            file: "Day01.java", line: 5, kind: .java)
        let markers = RunProblemDisplay.markers(
            problems: [problem], documentPath: "/w/src/Day01.java", text: javaDoc)
        XCTAssertEqual(markers.underlines.count, 1)
        XCTAssertEqual(markers.underlines.first?.columnIndex, 8)
        let diagnostic = markers.diagnostics.first
        let range = diagnostic!.clampedCharRange(in: javaDoc)
        let token = String(javaDoc.prefix(range.upperBound).suffix(range.count))
        XCTAssertEqual(token, "int answer = Integer.parseInt(s)")
    }

    func testProblemsForOtherDocumentsAndOutOfRangeLinesAreSkipped() {
        let other = TaskProblem(
            severity: .error, message: "x", file: "Day02.java", line: 1, kind: .java)
        let outOfRange = TaskProblem(
            severity: .error, message: "y", file: "Day01.java", line: 999, kind: .java)
        let markers = RunProblemDisplay.markers(
            problems: [other, outOfRange],
            documentPath: "/w/src/Day01.java", text: javaDoc)
        XCTAssertTrue(markers.underlines.isEmpty)
        XCTAssertTrue(markers.diagnostics.isEmpty)
        XCTAssertTrue(markers.gutterSeverityByLine.isEmpty)
    }

    func testGutterKeepsWorstSeverityPerLine() {
        let warning = TaskProblem(
            severity: .warning, message: "w", file: "Day01.java",
            line: 5, column: 21, kind: .java)
        let error = TaskProblem(
            severity: .error, message: "e", file: "Day01.java",
            line: 5, column: 17, kind: .java)
        let note = TaskProblem(
            severity: .note, message: "n", file: "Day01.java",
            line: 6, kind: .java)
        let markers = RunProblemDisplay.markers(
            problems: [warning, error, note],
            documentPath: "/w/src/Day01.java", text: javaDoc)
        XCTAssertEqual(markers.gutterSeverityByLine[5], .error)
        XCTAssertEqual(markers.gutterSeverityByLine[6], .note)
        XCTAssertEqual(markers.diagnostics.map(\.severity), [.warning, .error, .information])
    }

    func testTabIndentationExpandsDisplayColumn() {
        // "\tint answer" — char column 6 is 'a' of answer
        // (tab=1, i=2, n=3, t=4, space=5, a=6); display column
        // expands the tab to the next multiple of 4 -> 8.
        let text = "\tint answer = 1;"
        let problem = TaskProblem(
            severity: .warning, message: "w", file: "Day01.java",
            line: 1, column: 6, kind: .java)
        let markers = RunProblemDisplay.markers(
            problems: [problem], documentPath: "/w/Day01.java", text: text)
        XCTAssertEqual(markers.underlines.first?.columnIndex, 8)
        XCTAssertEqual(markers.underlines.first?.length, 6)
    }

    func testNonIdentifierColumnUnderlinesSingleCharacter() {
        let text = "int x = ;"
        let problem = TaskProblem(
            severity: .error, message: "';' expected", file: "Main.java",
            line: 1, column: 9, kind: .java)
        let markers = RunProblemDisplay.markers(
            problems: [problem], documentPath: "/w/Main.java", text: text)
        XCTAssertEqual(markers.underlines.first?.columnIndex, 8)
        XCTAssertEqual(markers.underlines.first?.length, 1)
    }

    // MARK: - Frame builder painting

    func testFrameBuilderPaintsSquiggleAndGutterBar() {
        let font = MetalEditorView.ctFont(
            from: UIFont.monospacedSystemFont(ofSize: 17, weight: .regular))
        let builder = EditorFrameBuilder()
        let plain = builder.build(
            text: javaDoc, viewportSize: CGSize(width: 400, height: 300),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil, font: font)
        let underline = RunProblemUnderline(
            lineIndex: 4, columnIndex: 20, length: 6, severity: .error)
        let marked = builder.build(
            text: javaDoc, viewportSize: CGSize(width: 400, height: 300),
            scrollOffset: .zero, caretCharIndex: 0, selection: nil, font: font,
            problemUnderlines: [underline])

        func diagnosticRects(_ frame: DisplayListFrame) -> [(x: Float, y: Float, w: Float, h: Float, rgba: UInt32)] {
            frame.primitives.compactMap {
                if case let .rect(x, y, w, h, rgba) = $0, rgba == 0xFF5555FF {
                    return (x, y, w, h, rgba)
                }
                return nil
            }
        }
        XCTAssertTrue(diagnosticRects(plain).isEmpty)
        let rects = diagnosticRects(marked)
        // 6 squiggle segments + 1 gutter bar.
        XCTAssertEqual(rects.count, 7, "\(rects)")
        // Gutter bar: fixed x=3 at the problem line's top.
        let gutter = rects.first { $0.x == 3 }
        XCTAssertNotNil(gutter)
        XCTAssertGreaterThan(gutter?.h ?? 0, 0)
        // Squiggle starts at the token's display column.
        let metrics = EditorFontMetrics.metrics(for: font)
        let squiggle = rects.filter { $0.x > 3 }
        XCTAssertEqual(squiggle.first?.x ?? -1, Float(14 + 20 * metrics.charAdvance), accuracy: 0.5)
    }

    // MARK: - Stack traces

    private let javaTrace = """
        Exception in thread "main" java.lang.NumberFormatException: For input string: "x"
        \tat java.lang.Integer.parseInt(Integer.java:668)
        \tat aoc.Day01.solve(Day01.java:9)
        \tat java.base/java.lang.Thread.run(Thread.java:1583)
        """

    func testMirrorParserRetainsJavaStackFrames() {
        let problems = parseProblems(javaTrace)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        let frames = problems.first?.stackFrames ?? []
        XCTAssertEqual(frames.map(\.name), [
            "java.lang.Integer.parseInt",
            "aoc.Day01.solve",
            "java.base/java.lang.Thread.run",
        ])
        XCTAssertEqual(frames.map(\.file), ["Integer.java", "Day01.java", "Thread.java"])
        XCTAssertEqual(frames.map(\.line), [668, 9, 1583])
        XCTAssertEqual(frames.map(\.isFramework), [true, false, true])
        // Anchoring unchanged: first user-code frame.
        XCTAssertEqual(problems.first?.file, "Day01.java")
        XCTAssertEqual(problems.first?.line, 9)
    }

    func testMirrorParserRetainsPythonStackFrames() {
        let trace = """
        Traceback (most recent call last):
          File "day01.py", line 3, in <module>
            solve()
          File "day01.py", line 9, in solve
            int("x")
        ValueError: invalid literal for int() with base 10: 'x'
        """
        let problems = parseProblems(trace)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems.first?.stackFrames.map(\.line), [3, 9])
        XCTAssertEqual(problems.first?.stackFrames.map(\.file), ["day01.py", "day01.py"])
        XCTAssertEqual(problems.first?.line, 9) // innermost anchor unchanged
    }

    func testCoreJSONLiftsJavaFramesFromContext() {
        let json: [String: Any] = [
            "severity": "error",
            "message": "NumberFormatException",
            "file": "Day01.java",
            "line": 9,
            "kind": "java",
            "context": [
                "at java.lang.Integer.parseInt(Integer.java:668)",
                "at aoc.Day01.solve(Day01.java:9)",
            ],
        ]
        let problem = TaskProblem.coreJSON(json)
        XCTAssertEqual(problem.stackFrames.map(\.name), [
            "java.lang.Integer.parseInt", "aoc.Day01.solve",
        ])
        XCTAssertEqual(problem.stackFrames.map(\.isFramework), [true, false])
    }

    func testAttachStackFramesGraftsByMessageDespiteDifferentAnchor() {
        // The core-style problem anchors at the first frame
        // (Integer.java:668); the mirror anchors at the user
        // frame. Message matching still grafts the frames.
        let coreStyle = TaskProblem(
            severity: .error,
            message: "Exception in thread \"main\" java.lang.NumberFormatException: For input string: \"x\"",
            file: "Integer.java", line: 668, kind: .java)
        let unrelated = TaskProblem(
            severity: .error, message: "unrelated", file: "Other.java",
            line: 1, kind: .java)
        let enriched = RunProblemDisplay.attachStackFrames(
            to: [coreStyle, unrelated], parsedFromOutput: javaTrace)
        XCTAssertEqual(enriched[0].stackFrames.count, 3)
        XCTAssertEqual(enriched[0].file, "Integer.java") // anchor untouched
        XCTAssertTrue(enriched[1].stackFrames.isEmpty)
    }

    func testAttachStackFramesLeavesFramedProblemsUntouched() {
        let framed = parseProblems(javaTrace)
        let enriched = RunProblemDisplay.attachStackFrames(
            to: framed, parsedFromOutput: "no traces here\n")
        XCTAssertEqual(enriched, framed)
    }

    func testFrameProblemJumpsToFrameLocation() {
        let frame = ProblemStackFrame(name: "aoc.Day01.solve", file: "Day01.java", line: 9)
        let problem = RunProblemDisplay.problem(forFrame: frame)
        XCTAssertEqual(problem.file, "Day01.java")
        XCTAssertEqual(problem.line, 9)
        XCTAssertTrue(problem.hasLocation)
        XCTAssertFalse(frame.isFramework)
    }

    // MARK: - Sections

    func testSectionsGroupByFileLocationlessLast() {
        func problem(_ file: String?, _ message: String) -> TaskProblem {
            TaskProblem(severity: .error, message: message, file: file, line: 1, kind: .java)
        }
        let problems = [
            problem(nil, "linker failed"),
            problem("Day01.java", "a"),
            problem("Day02.java", "b"),
            problem("Day01.java", "c"),
        ]
        let sections = RunProblemDisplay.sections(problems: problems)
        XCTAssertEqual(sections.map(\.file), ["Day01.java", "Day02.java", nil])
        XCTAssertEqual(sections.map { $0.problems.map(\.index) }, [[1, 3], [2], [0]])
        XCTAssertEqual(sections.map { $0.problems.map(\.problem.message) },
                       [["a", "c"], ["b"], ["linker failed"]])
    }

    // MARK: - View model: frames + clear-on-success

    @MainActor
    func testViewModelAttachesStackFramesToCoreProblems() async {
        // The transport reports the core-style problem (header
        // message, user-frame anchor); the view model grafts the
        // frames the mirror parser sees in the same output.
        let traceProblem = TaskProblem(
            severity: .error,
            message: "Exception in thread \"main\" java.lang.NumberFormatException: For input string: \"x\"",
            file: "Day01.java", line: 9, kind: .java)
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(
            chunks: [(.stderr, javaTrace + "\n")],
            outcome: .exited(1),
            problems: [traceProblem])
        viewModel.run(
            expanded: ExpandedTask(label: "Run", command: "java", args: ["Day01"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.problems.count, 1)
        XCTAssertEqual(viewModel.problems.first?.stackFrames.count, 3)
        XCTAssertEqual(viewModel.problems.first?.stackFrames.map(\.line), [668, 9, 1583])
    }

    @MainActor
    func testViewModelSuccessfulRunClearsProblems() async {
        let viewModel = TaskRunViewModel()
        // A warning reported by the transport on an otherwise
        // successful run: exit 0 clears the list (issue #47).
        let warning = TaskProblem(
            severity: .warning, message: "deprecated API",
            file: "Day01.java", line: 3, kind: .java)
        let transport = ScriptedExecTransport(
            chunks: [(.stdout, "ok\n")], outcome: .exited(0), problems: [warning])
        viewModel.run(
            expanded: ExpandedTask(label: "Run", command: "java", args: ["Day01"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertTrue(viewModel.outcome?.succeeded ?? false)
        XCTAssertEqual(viewModel.problems, [])
    }

    @MainActor
    func testViewModelSuccessfulRerunClearsPreviousFailure() async {
        let viewModel = TaskRunViewModel()
        let failing = ScriptedExecTransport(
            chunks: [(.stderr, "src/Day01.java:5:21: error: ';' expected\n")],
            outcome: .exited(1))
        viewModel.run(
            expanded: ExpandedTask(label: "Build", command: "javac", args: ["Day01.java"]),
            root: "/w", transport: failing)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.problems.count, 1)

        let succeeding = ScriptedExecTransport(
            chunks: [(.stdout, "compiled\n")], outcome: .exited(0))
        XCTAssertTrue(viewModel.rerunLast(transport: succeeding))
        await awaitFinished(viewModel)
        XCTAssertTrue(viewModel.outcome?.succeeded ?? false)
        XCTAssertEqual(viewModel.problems, [])
    }

    @MainActor
    func testViewModelFailedRunKeepsProblems() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(
            chunks: [(.stderr, "src/Day01.java:5:21: error: ';' expected\n")],
            outcome: .exited(1))
        viewModel.run(
            expanded: ExpandedTask(label: "Build", command: "javac", args: ["Day01.java"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.problems.count, 1)
        XCTAssertEqual(viewModel.problems.first?.file, "src/Day01.java")
        XCTAssertEqual(viewModel.problems.first?.column, 21)
    }

    // MARK: - Helpers

    @MainActor
    private func awaitFinished(_ viewModel: TaskRunViewModel) async {
        for _ in 0..<200 {
            if viewModel.state == .finished { return }
            await Task.yield()
        }
        XCTFail("view model never finished (state: \(viewModel.state))")
    }
}
