import KestrelTestSupport
import XCTest

@testable import KestrelTasks

private let CARGO_RUSTC = """
       Compiling demo v0.1.0 (/home/dev/demo)
    warning: unused variable: `y`
      --> src/main.rs:2:9
       |
     2 |     let y = 3;
       |         ^
       |
       = note: `#[warn(unused_variables)]` on by default

    error[E0308]: mismatched types
      --> src/main.rs:4:13
       |
     4 |     let x: i32 = "hello";
       |                ^^^^^^^ expected integer, found `&str`
       |
       = note: expected type `i32`
                 found type `&str`

    error: could not compile `demo` (bin "demo") due to 1 previous error

    """

private let CARGO_TEST_PANIC = """
    running 1 test
    test tests::it_panics ... FAILED

    failures:

    ---- tests::it_panics stdout ----

    thread 'tests::it_panics' panicked at src/main.rs:2:5:
    explicit panic

    failures:
        tests::it_panics

    """

private let SWIFT = """
    /home/dev/app/Sources/App/main.swift:12:9: error: cannot find 'foo' in scope
    /home/dev/app/Sources/App/main.swift:20:5: warning: immutable value 'x' was never used; consider replacing it with '_' or removing it
    /home/dev/app/Sources/App/main.swift:25:13: note: did you mean 'bar'?
    /home/dev/app/Sources/App/App.swift:3: error: expected ',' separator
    error: link command failed with exit code 1 (use -v to see invocation)

    """

private let CLANG = """
    src/main.c:3:5: warning: unused variable 'y' [-Wunused-variable]
    src/main.c:5:9: error: use of undeclared identifier 'z'
    src/main.c:5:9: note: previous implicit declaration is here
    src/helper.h:1:10: fatal error: 'missing.h' file not found
    1 warning and 1 error generated.

    """

private let GCC = """
    src/main.c: In function ‘main’:
    src/main.c:7:13: error: ‘x’ undeclared (first use in this function)
        7 |     return x;
          |             ^
    src/main.c:7:13: note: each undeclared identifier is reported only once for each function it appears in

    """

private let TSC_PAREN = """
    src/main.ts(3,5): error TS2322: Type 'string' is not assignable to type 'number'.
    src/lib.ts(10,1): error TS2304: Cannot find name 'foo'.
    src/main.ts(5,9): warning TS6133: 'y' is declared but its value is never read.

    """

private let TSC_PRETTY = """
    src/main.ts:7:3 - error TS2552: Cannot find name 'foo'. Did you mean 'bar'?

    7 foo();
      ~~~
    src/main.ts:9:1
    error TS2304: Cannot find name 'baz'.

    """

private let PYTHON_TRACEBACK = """
    Traceback (most recent call last):
      File "/home/dev/day01.py", line 9, in <module>
        run()
      File "/home/dev/day01.py", line 5, in run
        total = solve(data)
      File "/home/dev/solve.py", line 21, in solve
        return sum(int(x) for x in values) / 0
    ZeroDivisionError: division by zero

    """

private let PYTHON_SYNTAX = """
    Traceback (most recent call last):
      File "/home/dev/day01.py", line 3
        def broken(:
                   ^
    SyntaxError: invalid syntax

    """

private let JAVAC = """
    src/aoc/Day01.java:14: error: ';' expected
            solve(data)
                        ^
    src/aoc/Day01.java:20: warning: [unchecked] unchecked call to add(E) as a member of the raw type List
    Note: Some input files use unchecked or unsafe operations.
    2 errors
    1 warning

    """

private let JAVA_TRACE = """
    Exception in thread "main" java.lang.ArithmeticException: / by zero
    \tat aoc.Day01.solve(Day01.java:21)
    \tat aoc.Day01.run(Day01.java:9)
    \tat aoc.Day01.main(Day01.java:5)

    """

private let GRADLE_COMPILE_FAILURE = """
    > Task :compileJava FAILED
    /home/dev/aoc/src/main/java/aoc/day01/Day01.java:19: error: ';' expected
            return total
                        ^
    /home/dev/aoc/src/main/java/aoc/day01/Day01.java:15: warning: [unchecked] unchecked call to add(E) as a member of the raw type List
    2 errors
    1 warning

    FAILURE: Build failed with an exception.

    * What went wrong:
    Execution failed for task ':compileJava'.
    > Compilation failed; see the compiler error output for details.

    * Try:
    > Run with --stacktrace option to get the stack trace.
    > Run with --info or --debug option to get more log output.

    BUILD FAILED in 1s

    """

private let GRADLE_JUNIT_FAILURE = """
    > Task :test
    Day01Test > part1() FAILED
        org.opentest4j.AssertionFailedError: expected: <42> but was: <41>
            at org.junit.jupiter.api.AssertionUtils.fail(AssertionUtils.java:55)
            at org.junit.jupiter.api.Assertions.fail(Assertions.java:112)
            at aoc.day01.Day01Test.part1(Day01Test.java:42)

    1 test completed, 1 failed

    > Task :test FAILED
    FAILURE: Build failed with an exception.

    * What went wrong:
    Execution failed for task ':test'.
    > There were failing tests. See the report at: file:///home/dev/aoc/build/reports/tests/test/index.html

    * Try:
    > Run with --stacktrace option to get the stack trace.

    BUILD FAILED in 2s

    """

private let GRADLE_JUNIT_SHORT_FAILURE = """
    > Task :test FAILED

    Day02Test > npe() FAILED
        java.lang.NullPointerException at Day02Test.java:15

    Day02Test > boom() FAILED
        java.lang.IllegalStateException at Day02Test.java:9

    Day01Test > part1() FAILED
        org.opentest4j.AssertionFailedError at Day01Test.java:8

    3 tests completed, 3 failed

    FAILURE: Build failed with an exception.

    * What went wrong:
    Execution failed for task ':test'.
    > There were failing tests. See the report at: file:///home/dev/aoc/build/reports/tests/test/index.html

    * Try:
    > Run with --stacktrace option to get the stack trace.

    BUILD FAILED in 8s

    """

private let GROOVY_SCRIPT_ERROR = """
    FAILURE: Build failed with an exception.

    * Where:
    Build file '/home/dev/aoc/build.gradle' line: 11

    * What went wrong:
    Could not compile build file '/home/dev/aoc/build.gradle'.
    > startup failed:
      build file '/home/dev/aoc/build.gradle': 11: Invalid octal number @ line 11, column 18 @ line 11, column 18.
             mavenCentral(0999broken
                          ^
      
      1 error


    * Try:
    > Run with --stacktrace option to get the stack trace.
    > Run with --info or --debug option to get more log output.
    > Run with --scan to get full insights.
    > Get more help at https://help.gradle.org.

    BUILD FAILED in 3s

    """

private let GROOVY_SETTINGS_ERROR = """
    FAILURE: Build failed with an exception.

    * Where:
    Settings file '/home/dev/aoc/settings.gradle' line: 3

    * What went wrong:
    Could not compile settings file '/home/dev/aoc/settings.gradle'.
    > startup failed:
      settings file '/home/dev/aoc/settings.gradle': 3: Unexpected input: 'thisIsNotGroovy(' @ line 3, column 1.
      1 error


    * Try:
    > Run with --stacktrace option to get the stack trace.

    BUILD FAILED in 3s

    """

private let GROOVY_EVAL_ERROR = """
    FAILURE: Build failed with an exception.

    * Where:
    Build file '/home/dev/aoc/build.gradle' line: 18

    * What went wrong:
    A problem occurred evaluating root project 'aoc'.
    > Could not find method frobnicate() for arguments [] on root project 'aoc' of type org.gradle.api.Project.

    * Try:
    > Run with --stacktrace option to get the stack trace.

    BUILD FAILED in 4s

    """

private let JUNIT_CONSOLE = """
    JUnit Jupiter:Day01Test:part1()
      MethodSource [className = 'aoc.day01.Day01Test', methodName = 'part1', methodParameterTypes = '']
      => org.opentest4j.AssertionFailedError: expected: <42> but was: <41>
         aoc.day01.Day01Test.part1(Day01Test.java:42)

    """

private let KOTLIN_DSL = """
    e: file:///Users/Will%20Craig/aoc/build.gradle.kts:12:5: Unresolved reference: repositories
    w: /Users/Will Craig/aoc/src/main/kotlin/Main.kt:3:9: parameter 'x' is never used

    """

private let KOTLIN_SCRIPT = """
    FAILURE: Build failed with an exception.

    * What went wrong:
    Script compilation errors:

      Line 12:     repositories {
                        ^ Unresolved reference: repositories

    1 error

    * Try:
    > Run with --stacktrace option to get the stack trace.

    BUILD FAILED in 1s

    """

private let GRADLE_SUCCESS = """
    > Task :compileJava
    > Task :test
    Day01Test > part1() PASSED

    BUILD SUCCESSFUL in 2s
    5 actionable tasks: 5 executed

    """

final class ProblemsTests: XCTestCase {
    // core/crates/tasks/src/problems.rs::cargo_rustc_block_with_snippet_and_summary_suppression
    func testCargoRustcBlockWithSnippetAndSummarySuppression() {
        let problems = parseProblems(CARGO_RUSTC)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        let warn = problems[0]
        XCTAssertEqual(warn.severity, .warning)
        XCTAssertEqual(warn.file, "src/main.rs")
        XCTAssertEqual(warn.line, 2)
        XCTAssertEqual(warn.col, 9)
        XCTAssertTrue(warn.message.contains("unused variable"), warn.message)
        XCTAssertFalse(warn.context.isEmpty, "snippet rows kept as context")
        let err = problems[1]
        XCTAssertEqual(err.severity, .error)
        XCTAssertEqual(err.code, "E0308")
        XCTAssertEqual(err.line, 4)
        XCTAssertEqual(err.col, 13)
        XCTAssertTrue(err.hasLocation)
    }

    // core/crates/tasks/src/problems.rs::cargo_test_panic_is_located
    func testCargoTestPanicIsLocated() {
        let problems = parseProblems(CARGO_TEST_PANIC)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].file, "src/main.rs")
        XCTAssertEqual(problems[0].line, 2)
        XCTAssertEqual(problems[0].col, 5)
        XCTAssertEqual(problems[0].kind, .rust)
    }

    // core/crates/tasks/src/problems.rs::swift_lines_with_and_without_col_and_linker_error
    func testSwiftLinesWithAndWithoutColAndLinkerError() {
        var parser = ProblemParser.forProgram("swift")
        _ = parser.feed(SWIFT)
        _ = parser.finish()
        let problems = parser.problems
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].kind, .swift)
        XCTAssertEqual(problems[0].line, 12)
        XCTAssertEqual(problems[0].col, 9)
        XCTAssertEqual(problems[1].severity, .warning)
        XCTAssertEqual(problems[2].severity, .note)
        XCTAssertEqual(problems[3].line, 3)
        XCTAssertNil(problems[3].col)
        XCTAssertEqual(problems[3].file, "/home/dev/app/Sources/App/App.swift")
        XCTAssertEqual(problems.count, 5, "\(problems)")
        XCTAssertEqual(problems[4].severity, .error)
        XCTAssertFalse(problems[4].hasLocation)
        XCTAssertTrue(problems[4].message.hasPrefix("link command failed"))
    }

    // core/crates/tasks/src/problems.rs::clang_warning_code_stripped_fatal_error_and_note
    func testClangWarningCodeStrippedFatalErrorAndNote() {
        let problems = parseProblems(CLANG)
        XCTAssertEqual(problems.count, 4, "\(problems)")
        XCTAssertEqual(problems[0].severity, .warning)
        XCTAssertEqual(problems[0].code, "-Wunused-variable")
        XCTAssertFalse(problems[0].message.contains("[-W"), problems[0].message)
        XCTAssertEqual(problems[1].severity, .error)
        XCTAssertEqual(problems[2].severity, .note)
        XCTAssertEqual(problems[3].severity, .error)
        XCTAssertEqual(problems[3].line, 1)
        XCTAssertEqual(problems[3].col, 10)
        XCTAssertTrue(problems[3].message.hasPrefix("'missing.h'"), problems[3].message)
        XCTAssertTrue(problems.allSatisfy { $0.kind == .clang })
    }

    // core/crates/tasks/src/problems.rs::gcc_function_prelude_ignored_caret_lines_ignored
    func testGccFunctionPreludeIgnoredCaretLinesIgnored() {
        let problems = parseProblems(GCC)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].line, 7)
        XCTAssertEqual(problems[0].col, 13)
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[1].severity, .note)
    }

    // core/crates/tasks/src/problems.rs::tsc_paren_and_pretty_forms
    func testTscParenAndPrettyForms() {
        let problems = parseProblems(TSC_PAREN)
        XCTAssertEqual(problems.count, 3, "\(problems)")
        XCTAssertEqual(problems[0].code, "TS2322")
        XCTAssertEqual(problems[0].line, 3)
        XCTAssertEqual(problems[0].col, 5)
        XCTAssertEqual(problems[2].severity, .warning)
        XCTAssertEqual(problems[2].code, "TS6133")

        let pretty = parseProblems(TSC_PRETTY)
        XCTAssertEqual(pretty.count, 2, "\(pretty)")
        XCTAssertEqual(pretty[0].code, "TS2552")
        XCTAssertEqual(pretty[0].line, 7)
        XCTAssertEqual(pretty[0].col, 3)
        XCTAssertEqual(pretty[1].code, "TS2304")
        XCTAssertEqual(pretty[1].file, "src/main.ts")
        XCTAssertEqual(pretty[1].line, 9)
        XCTAssertEqual(pretty[1].col, 1)
    }

    // core/crates/tasks/src/problems.rs::python_traceback_anchored_at_innermost_frame
    func testPythonTracebackAnchoredAtInnermostFrame() {
        let problems = parseProblems(PYTHON_TRACEBACK)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        let p = problems[0]
        XCTAssertEqual(p.severity, .error)
        XCTAssertEqual(p.file, "/home/dev/solve.py")
        XCTAssertEqual(p.line, 21)
        XCTAssertNil(p.col)
        XCTAssertEqual(p.message, "ZeroDivisionError: division by zero")
        XCTAssertEqual(p.kind, .python)
        XCTAssertFalse(p.context.isEmpty)

        let syntax = parseProblems(PYTHON_SYNTAX)
        XCTAssertEqual(syntax.count, 1, "\(syntax)")
        XCTAssertEqual(syntax[0].line, 3)
        XCTAssertEqual(syntax[0].message, "SyntaxError: invalid syntax")
    }

    // core/crates/tasks/src/problems.rs::pytest_colon_line_parses
    func testPytestColonLineParses() {
        let problems = parseProblems(
            "tests/test_day01.py:14: ZeroDivisionError: division by zero\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "tests/test_day01.py")
        XCTAssertEqual(problems[0].line, 14)
    }

    // core/crates/tasks/src/problems.rs::javac_errors_and_runtime_trace
    func testJavacErrorsAndRuntimeTrace() {
        let problems = parseProblems(JAVAC)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].line, 14)
        XCTAssertEqual(problems[0].col, 20)
        XCTAssertEqual(problems[1].severity, .warning)

        let trace = parseProblems(JAVA_TRACE)
        XCTAssertEqual(trace.count, 1, "\(trace)")
        XCTAssertEqual(trace[0].file, "Day01.java")
        XCTAssertEqual(trace[0].line, 21)
        XCTAssertTrue(trace[0].message.contains("ArithmeticException"), trace[0].message)
        XCTAssertEqual(trace[0].kind, .java)
    }

    // core/crates/tasks/src/problems.rs::bare_print_stack_trace_header_anchors_wrapper_and_cause
    func testBarePrintStackTraceHeaderAnchorsWrapperAndCause() {
        var text =
            "java.lang.RuntimeException: wrapper\n"
            + "\tat aoc.Day01.run(Day01.java:9)\n"
            + "Caused by: java.io.IOException: disk\n"
            + "\tat aoc.Day01.solve(Day01.java:21)\n"
            + "\t... 1 more\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].file, "Day01.java")
        XCTAssertEqual(problems[0].line, 9)
        XCTAssertEqual(problems[0].message, "java.lang.RuntimeException: wrapper")
        XCTAssertEqual(problems[0].kind, .java)
        XCTAssertEqual(problems[1].file, "Day01.java")
        XCTAssertEqual(problems[1].line, 21)
        XCTAssertEqual(problems[1].message, "java.io.IOException: disk")

        text =
            "aoc.Day01$BadInputException\n"
            + "\tat aoc.Day01.solve(Day01.java:33)\n"
            + "\tat aoc.Day01.main(Day01.java:5)\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].line, 33)
        XCTAssertEqual(problems[0].message, "aoc.Day01$BadInputException")
    }

    // core/crates/tasks/src/problems.rs::caused_by_more_line_anchors_at_first_omitted_frame
    func testCausedByMoreLineAnchorsAtFirstOmittedFrame() {
        var text =
            "Exception in thread \"main\" java.lang.IllegalStateException: boom\n"
            + "\tat Day15R.main(Day15R.java:3)\n"
            + "Caused by: java.io.IOException: disk gone\n"
            + "\t... 1 more\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].file, "Day15R.java")
        XCTAssertEqual(problems[0].line, 3)
        XCTAssertEqual(problems[1].file, "Day15R.java")
        XCTAssertEqual(problems[1].line, 3)
        XCTAssertEqual(problems[1].message, "java.io.IOException: disk gone")

        text =
            "java.lang.RuntimeException: wrapper\n"
            + "\tat aoc.Day15.wrap(Day15.java:10)\n"
            + "\tat aoc.Day15.solve(Day15.java:20)\n"
            + "\tat aoc.Day15.main(Day15.java:30)\n"
            + "Caused by: java.io.IOException: disk\n"
            + "\t... 2 more\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[1].file, "Day15.java")
        XCTAssertEqual(problems[1].line, 20)

        text =
            "java.lang.RuntimeException: wrapper\n"
            + "\tat aoc.Day15.wrap(Day15.java:10)\n"
            + "\tat aoc.Day15.main(Day15.java:30)\n"
            + "Caused by: java.io.IOException: disk\n"
            + "\tat aoc.Day15.read(Day15.java:7)\n"
            + "\t... 1 more\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[1].line, 7)

        text =
            "java.lang.RuntimeException: outer\n"
            + "\tat aoc.Day15.a(Day15.java:10)\n"
            + "\tat aoc.Day15.main(Day15.java:30)\n"
            + "Caused by: java.lang.IllegalStateException: middle\n"
            + "\tat aoc.Day15.b(Day15.java:11)\n"
            + "\t... 1 more\n"
            + "Caused by: java.io.IOException: inner\n"
            + "\t... 2 more\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 3, "\(problems)")
        XCTAssertEqual(problems[1].line, 11, "middle anchors explicitly")
        XCTAssertEqual(problems[2].line, 11, "inner's first omitted = middle[0]")

        text =
            "java.lang.RuntimeException: wrapper\n"
            + "\tat aoc.Day15.main(Day15.java:30)\n"
            + "Caused by: java.io.IOException: disk\n"
            + "\t... 99 more\n"
            + "Trailing output\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[1].line, 30)
    }

    // core/crates/tasks/src/problems.rs::unindented_junit_report_still_anchors_at_user_frame
    func testUnindentedJunitReportStillAnchorsAtUserFrame() {
        let text =
            "Day01Test > part1() FAILED\n"
            + "org.opentest4j.AssertionFailedError: expected: <42> but was: <41>\n"
            + "at org.junit.jupiter.api.Assertions.fail(Assertions.java:112)\n"
            + "at aoc.day01.Day01Test.part1(Day01Test.java:10)\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "Day01Test.java")
        XCTAssertEqual(problems[0].line, 10)
    }

    // core/crates/tasks/src/problems.rs::bare_exception_mentions_without_frames_stay_silent
    func testBareExceptionMentionsWithoutFramesStaySilent() {
        var text =
            "com.example.SomeExceptionalHandler helps parsing\n"
            + "BUILD SUCCESSFUL in 2s\n"
        XCTAssertTrue(parseProblems(text).isEmpty, "\(parseProblems(text))")
        text = "java.lang.IllegalStateException: never thrown\n"
        XCTAssertTrue(parseProblems(text).isEmpty)
        for text in [
            "2026-12-15 INFO  com.example.FailureException - retrying\n",
            "/home/dev/aoc/Day01.java:14: error: ';' expected\n",
            "ZeroDivisionError: division by zero\n",
            "FAILURE: Build failed with an exception.\n",
        ] {
            let problems = parseProblems(text)
            XCTAssertTrue(
                problems.allSatisfy { $0.kind != .java || $0.file != nil },
                "\(text.debugDescription) -> \(problems)")
        }
        let problems = parseProblems("/home/dev/aoc/Day01.java:14: error: ';' expected\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].line, 14)
    }

    // core/crates/tasks/src/problems.rs::gradle_failure_block_becomes_location_less_problem
    func testGradleFailureBlockBecomesLocationLessProblem() {
        let problems = parseProblems(GRADLE_COMPILE_FAILURE)
        XCTAssertEqual(problems.count, 3, "\(problems)")
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].line, 19)
        XCTAssertEqual(problems[1].severity, .warning)
        let block = problems[2]
        XCTAssertEqual(block.kind, .java)
        XCTAssertFalse(block.hasLocation)
        XCTAssertEqual(block.code, ":compileJava")
        XCTAssertTrue(block.message.contains("Compilation failed"), block.message)
        XCTAssertTrue(block.message.contains("Execution failed for task"), block.message)
    }

    // core/crates/tasks/src/problems.rs::junit_gradle_failure_anchors_at_user_frame
    func testJunitGradleFailureAnchorsAtUserFrame() {
        let problems = parseProblems(GRADLE_JUNIT_FAILURE)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        let p = problems[0]
        XCTAssertEqual(p.kind, .java)
        XCTAssertEqual(p.file, "Day01Test.java")
        XCTAssertEqual(p.line, 42)
        XCTAssertEqual(p.code, "org.opentest4j.AssertionFailedError")
        XCTAssertTrue(p.message.contains("Day01Test > part1()"), p.message)
        XCTAssertTrue(p.message.contains("expected: <42> but was: <41>"), p.message)
        XCTAssertEqual(problems[1].code, ":test")
        XCTAssertFalse(problems[1].hasLocation)
    }

    // core/crates/tasks/src/problems.rs::junit_console_form_parses
    func testJunitConsoleFormParses() {
        let problems = parseProblems(JUNIT_CONSOLE)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        let p = problems[0]
        XCTAssertEqual(p.file, "Day01Test.java")
        XCTAssertEqual(p.line, 42)
        XCTAssertTrue(p.message.contains("part1"), p.message)
        XCTAssertTrue(p.message.contains("expected: <42> but was: <41>"), p.message)
    }

    // core/crates/tasks/src/problems.rs::junit_short_console_format_anchors_each_failure
    func testJunitShortConsoleFormatAnchorsEachFailure() {
        let problems = parseProblems(GRADLE_JUNIT_SHORT_FAILURE)
        XCTAssertEqual(problems.count, 4, "\(problems)")
        let cases: [(String, String, String, UInt32)] = [
            (
                "Day02Test > npe(): java.lang.NullPointerException",
                "java.lang.NullPointerException", "Day02Test.java", 15
            ),
            (
                "Day02Test > boom(): java.lang.IllegalStateException",
                "java.lang.IllegalStateException", "Day02Test.java", 9
            ),
            (
                "Day01Test > part1(): org.opentest4j.AssertionFailedError",
                "org.opentest4j.AssertionFailedError", "Day01Test.java", 8
            ),
        ]
        for (problem, expected) in zip(problems, cases) {
            XCTAssertEqual(problem.severity, .error)
            XCTAssertEqual(problem.kind, .java)
            XCTAssertEqual(problem.message, expected.0)
            XCTAssertEqual(problem.code, expected.1)
            XCTAssertEqual(problem.file, expected.2)
            XCTAssertEqual(problem.line, expected.3)
            XCTAssertNil(problem.col)
        }
        let summary = problems[3]
        XCTAssertFalse(summary.hasLocation, "\(summary)")
        XCTAssertEqual(summary.code, ":test")
    }

    // core/crates/tasks/src/problems.rs::junit_short_format_keeps_an_optional_message
    func testJunitShortFormatKeepsAnOptionalMessage() {
        let text =
            "Day02Test > boom() FAILED\n    java.lang.IllegalStateException: boom goes here at Day02Test.java:9\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(
            problems[0].message,
            "Day02Test > boom(): java.lang.IllegalStateException: boom goes here")
        XCTAssertEqual(problems[0].line, 9)
    }

    // core/crates/tasks/src/problems.rs::junit_short_format_rejects_non_jvm_and_framework_only_lines
    func testJunitShortFormatRejectsNonJvmAndFrameworkOnlyLines() {
        for text in [
            "Day01Test > part1() FAILED\n    org.opentest4j.AssertionFailedError at Native Method\n",
            "Day01Test > part1() FAILED\n    org.opentest4j.AssertionFailedError at notes.txt:8\n",
            "Day01Test > part1() FAILED\n    some helper at Day01Test.java:8\n",
        ] {
            let problems = parseProblems(text)
            XCTAssertTrue(
                problems.allSatisfy { !$0.hasLocation },
                "\(text.debugDescription) -> \(problems)")
        }
    }

    // core/crates/tasks/src/problems.rs::junit_failure_without_user_frame_still_emits
    func testJunitFailureWithoutUserFrameStillEmits() {
        let text =
            "Day01Test > part2() FAILED\n"
            + "    org.opentest4j.AssertionFailedError: expected: <7> but was: <6>\n"
            + "        at org.junit.jupiter.api.Assertions.fail(Assertions.java:112)\n\n"
            + "BUILD FAILED in 1s\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertFalse(problems[0].hasLocation)
        XCTAssertEqual(problems[0].code, "org.opentest4j.AssertionFailedError")
        XCTAssertTrue(problems[0].message.contains("part2"), problems[0].message)
    }

    // core/crates/tasks/src/problems.rs::kotlin_e_w_lines_parse_with_url_decoding
    func testKotlinEWLinesParseWithUrlDecoding() {
        let problems = parseProblems(KOTLIN_DSL)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        let err = problems[0]
        XCTAssertEqual(err.severity, .error)
        XCTAssertEqual(err.kind, .java)
        XCTAssertEqual(err.file, "/Users/Will Craig/aoc/build.gradle.kts")
        XCTAssertEqual(err.line, 12)
        XCTAssertEqual(err.col, 5)
        XCTAssertEqual(err.message, "Unresolved reference: repositories")
        XCTAssertEqual(problems[1].severity, .warning)
        XCTAssertEqual(problems[1].line, 3)
        XCTAssertEqual(problems[1].col, 9)
    }

    // core/crates/tasks/src/problems.rs::kotlin_colonless_daemon_forms_keep_the_column
    func testKotlinColonlessDaemonFormsKeepTheColumn() {
        let space = parseProblems(
            "e: file:///home/dev/aoc/src/main/kotlin/Main.kt:7:13 Unresolved reference: solve\n")
        XCTAssertEqual(space.count, 1, "\(space)")
        XCTAssertEqual(space[0].severity, .error)
        XCTAssertEqual(space[0].file, "/home/dev/aoc/src/main/kotlin/Main.kt")
        XCTAssertEqual(space[0].line, 7)
        XCTAssertEqual(space[0].col, 13)
        XCTAssertEqual(space[0].message, "Unresolved reference: solve")

        let paren = parseProblems(
            "e: /home/dev/aoc/app/src/main/java/com/example/MainActivity.kt: (18, 30): Unresolved reference: foo\n"
                + "w: /home/dev/aoc/Main.kt: (3, 9) unused variable\n")
        XCTAssertEqual(paren.count, 2, "\(paren)")
        XCTAssertEqual(paren[0].line, 18)
        XCTAssertEqual(paren[0].col, 30)
        XCTAssertTrue(paren[0].message.contains("Unresolved reference"), paren[0].message)
        XCTAssertEqual(paren[1].severity, .warning)
        XCTAssertEqual(paren[1].line, 3)
        XCTAssertEqual(paren[1].col, 9)

        let colon = parseProblems("e: /home/dev/aoc/Main.kt:7:13: Unresolved reference: solve\n")
        XCTAssertEqual(colon.count, 1, "\(colon)")
        XCTAssertEqual(colon[0].line, 7)
        XCTAssertEqual(colon[0].col, 13)
    }

    // core/crates/tasks/src/problems.rs::javac_cannot_find_symbol_multiline_detail
    func testJavacCannotFindSymbolMultilineDetail() {
        let text =
            "/home/dev/aoc/src/main/java/aoc/Day01.java:14: error: cannot find symbol\n"
            + "        return total + missing;\n"
            + "                       ^\n"
            + "  symbol:   variable missing\n"
            + "  location: class Day01\n"
            + "1 error\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].line, 14)
        XCTAssertTrue(problems[0].message.contains("cannot find symbol"), problems[0].message)
        XCTAssertEqual(problems[0].kind, .java)
        XCTAssertEqual(problems[0].col, 24)
        XCTAssertEqual(
            problems[0].context,
            ["        return total + missing;", "                       ^"])
    }

    // core/crates/tasks/src/problems.rs::javac_caret_line_derives_column_and_context
    func testJavacCaretLineDerivesColumnAndContext() {
        let text =
            "/home/dev/aoc/src/Day01.java:14: error: illegal start of expression\n"
            + "        int x = ;\n"
            + "                ^\n"
            + "1 error\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 17)
        XCTAssertEqual(problems[0].line, 14)
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].context[0], "        int x = ;", "\(problems)")
        let warn =
            "/home/dev/aoc/src/Day01.java:3: warning: [deprecation] old() has been deprecated\n"
            + "        old();\n"
            + "        ^\n"
        let warnProblems = parseProblems(warn)
        XCTAssertEqual(warnProblems.count, 1, "\(warnProblems)")
        XCTAssertEqual(warnProblems[0].severity, .warning)
        XCTAssertEqual(warnProblems[0].col, 9)
    }

    // core/crates/tasks/src/problems.rs::javac_caret_column_is_char_units_not_javac_utf16
    func testJavacCaretColumnIsCharUnitsNotJavacUTF16() {
        var snippet = "        Object o = \"\u{1F600}\u{1F600}x\" + totl;"
        var text =
            "/aoc/src/main/java/Day15.java:3: error: cannot find symbol\n\(snippet)\n"
            + String(repeating: " ", count: 29) + "^\n1 error\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 28, "\(problems)")
        XCTAssertEqual(problems[0].context[0], snippet)

        snippet = "        Object o = \"\u{4E2D}\u{6587}x\" + totl;"
        text =
            "/aoc/src/main/java/Day15.java:3: error: cannot find symbol\n\(snippet)\n"
            + String(repeating: " ", count: 27) + "^\n1 error\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 28, "\(problems)")

        snippet = "\treturn tota1 + totl;"
        text =
            "/aoc/src/main/java/Day15.java:5: error: cannot find symbol\n\(snippet)\n\t"
            + String(repeating: " ", count: 15) + "^\n1 error\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 17, "\(problems)")

        snippet = "        long total = 0"
        XCTAssertEqual(snippet.count, 22)
        text =
            "/aoc/src/main/java/Day15.java:3: error: ';' expected\n\(snippet)\n"
            + String(repeating: " ", count: 22) + "^\n1 error\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 23, "\(problems)")

        XCTAssertEqual(javacCaretCharCol(snippet: "a\u{1F600}b", caretLine: " ^"), 2)
        XCTAssertNil(javacCaretCharCol(snippet: "abc", caretLine: "   "))
    }

    // core/crates/tasks/src/problems.rs::javac_diagnostic_without_caret_line_keeps_no_column
    func testJavacDiagnosticWithoutCaretLineKeepsNoColumn() {
        var text =
            "/home/dev/aoc/src/Day01.java:10: error: annotation processor exploded\n"
            + "/home/dev/aoc/src/Day02.java:3: error: ';' expected\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertNil(problems[0].col)
        XCTAssertTrue(problems[0].context.isEmpty, "\(problems)")
        XCTAssertEqual(problems[1].file, "/home/dev/aoc/src/Day02.java")
        text = "/home/dev/aoc/src/Day01.java:14: error: broken\n        int x = ;\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertNil(problems[0].col)
        text =
            "/home/dev/aoc/src/Day01.java:14: error: broken\n        int x = ;\n\n                ^\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertNil(problems[0].col)
    }

    // core/crates/tasks/src/problems.rs::javac_caret_applies_only_to_java_files
    func testJavacCaretAppliesOnlyToJavaFiles() {
        var text =
            "/home/dev/aoc/src/main.swift:14: error: something broke\n"
            + "        int x = ;\n"
            + "                ^\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertNil(problems[0].col)
        XCTAssertTrue(problems[0].context.isEmpty, "\(problems)")
        text =
            "/home/dev/aoc/src/Day01.java:14:5: error: The method foo() is undefined\n"
            + "        foo();\n"
            + "        ^^^\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 5)
    }

    // core/crates/tasks/src/problems.rs::javac_caret_survives_arbitrary_chunk_splits
    func testJavacCaretSurvivesArbitraryChunkSplits() {
        let text =
            "/home/dev/aoc/src/Day01.java:14: error: illegal start of expression\n        int x = ;\n                ^\n1 error\n"
        var parser = ProblemParser.forProgram("gradlew")
        var got: [Problem] = []
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            let end = min(i + 7, bytes.count)
            got.append(contentsOf: parser.feed(String(decoding: bytes[i..<end], as: UTF8.self)))
            i = end
        }
        got.append(contentsOf: parser.finish())
        XCTAssertEqual(got.count, 1, "\(got)")
        XCTAssertEqual(got[0].col, 17)
        XCTAssertEqual(got, parseProblems(text))
    }

    // core/crates/tasks/src/problems.rs::printed_col_conversion_units
    func testPrintedColConversionUnits() {
        let d = PrintedColUnit.display
        let b = PrintedColUnit.byte
        let u = PrintedColUnit.utf16
        XCTAssertEqual(printedColToCharCol(source: "\t\tx", printed: 17, unit: d), 3)
        XCTAssertEqual(printedColToCharCol(source: "\t\tx", printed: 9, unit: d), 2)
        XCTAssertEqual(printedColToCharCol(source: "\t\tx", printed: 1, unit: d), 1)
        XCTAssertEqual(printedColToCharCol(source: "a\u{4E2D}b", printed: 2, unit: d), 2)
        XCTAssertEqual(printedColToCharCol(source: "a\u{4E2D}b", printed: 3, unit: d), 2)
        XCTAssertEqual(printedColToCharCol(source: "a\u{4E2D}b", printed: 4, unit: d), 3)
        XCTAssertEqual(printedColToCharCol(source: "e\u{301}x", printed: 2, unit: d), 2)
        XCTAssertEqual(printedColToCharCol(source: "e\u{301}x", printed: 3, unit: d), 4)
        XCTAssertEqual(printedColToCharCol(source: "a\u{E9}x", printed: 3, unit: b), 2)
        XCTAssertEqual(printedColToCharCol(source: "a\u{E9}x", printed: 4, unit: b), 3)
        XCTAssertEqual(printedColToCharCol(source: "\treturn totl;", printed: 9, unit: b), 9)
        XCTAssertEqual(printedColToCharCol(source: "a\u{1F600}x", printed: 3, unit: u), 2)
        XCTAssertEqual(printedColToCharCol(source: "a\u{1F600}x", printed: 4, unit: u), 3)
        XCTAssertEqual(printedColToCharCol(source: "ab", printed: 99, unit: d), 3)
        XCTAssertEqual(printedColToCharCol(source: "ab", printed: 3, unit: d), 3)
        XCTAssertEqual(printedColToCharCol(source: "", printed: 5, unit: u), 1)
        XCTAssertEqual(printedColToCharCol(source: "", printed: 1, unit: b), 1)
    }

    // core/crates/tasks/src/problems.rs::gcc_display_cols_convert_to_char_cols_over_the_snippet
    func testGccDisplayColsConvertToCharColsOverTheSnippet() {
        let cjkSnippet = "    const char *s = \"\u{4E2D}\u{6587}x\"; return totl;"
        var gutter = "    3 | \(cjkSnippet)"
        var gutterCaret = "      |" + String(repeating: " ", count: 37) + "^~~~"
        var text =
            "src/main.c: In function \u{2018}main\u{2019}:\n"
            + "src/main.c:3:37: error: \u{2018}totl\u{2019} undeclared (first use in this function)\n"
            + "\(gutter)\n\(gutterCaret)\n"
            + "src/main.c:3:37: note: each undeclared identifier is reported only once for each function it appears in\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].line, 3, "\(problems)")
        XCTAssertEqual(problems[0].col, 35, "\(problems)")
        XCTAssertEqual(problems[0].kind, .clang)
        XCTAssertEqual(problems[0].context.count, 2, "snippet + caret kept as context")
        XCTAssertTrue(problems[0].context[0].contains("\u{4E2D}\u{6587}x"), "\(problems)")
        XCTAssertEqual(problems[1].severity, .note)
        XCTAssertEqual(problems[1].col, 37)

        let combSnippet = "    const char *s = \"e\u{301}e\u{301}x\"; return totl;"
        gutter = "    2 | \(combSnippet)"
        gutterCaret = "      |" + String(repeating: " ", count: 35) + "^~~~"
        text =
            "src/main.c:2:35: error: \u{2018}totl\u{2019} undeclared\n"
            + "\(gutter)\n\(gutterCaret)\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 37, "\(problems)")

        gutter = "    3 | \(cjkSnippet)"
        text =
            "src/main.c:3:37: error: \u{2018}totl\u{2019} undeclared\n"
            + "\(gutter)\n"
            + "src/main.c:4:1: error: next thing broke\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].col, 35, "\(problems)")
        XCTAssertEqual(problems[0].context.count, 1, "gutter line only, no caret seen")
        XCTAssertEqual(problems[1].col, 1)
    }

    // core/crates/tasks/src/problems.rs::gcc_tab_indented_line_keeps_display_col_documented_limitation
    func testGccTabIndentedLineKeepsDisplayColDocumentedLimitation() {
        let text =
            "src/main.c:2:16: error: \u{2018}totl\u{2019} undeclared (first use in this function)\n"
            + "    2 |         return totl;\n"
            + "      |                ^~~~\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 16, "\(problems)")
    }

    // core/crates/tasks/src/problems.rs::clang_byte_cols_convert_to_char_cols_over_the_snippet
    func testClangByteColsConvertToCharColsOverTheSnippet() {
        var caret = String(repeating: " ", count: 36) + "^~~~"
        var text =
            "src/main.c:3:39: error: use of undeclared identifier 'totl'\n"
            + "    const char *s = \"\u{4E2D}\u{6587}x\"; return totl;\n"
            + "\(caret)\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 35, "\(problems)")
        XCTAssertTrue(problems[0].context[0].contains("\u{4E2D}\u{6587}x"), "\(problems)")

        caret = String(repeating: " ", count: 34) + "^~~~"
        text =
            "src/main.c:2:37: error: use of undeclared identifier 'totl'\n"
            + "    const char *s = \"\u{E9}\u{E9}x\"; return totl;\n"
            + "\(caret)\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 35, "\(problems)")

        caret = String(repeating: " ", count: 15) + "^~~~"
        text =
            "src/main.c:2:9: error: use of undeclared identifier 'totl'\n"
            + "        return totl;\n"
            + "\(caret)\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 9, "\(problems)")
    }

    // core/crates/tasks/src/problems.rs::verbatim_snippet_with_tabs_converts_as_display_col
    func testVerbatimSnippetWithTabsConvertsAsDisplayCol() {
        let text =
            "src/main.c:2:16: error: use of undeclared identifier 'totl'\n"
            + "\treturn totl;\n"
            + "               ^~~~\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 9, "\(problems)")
        XCTAssertEqual(problems[0].context[0], "\treturn totl;")
    }

    // core/crates/tasks/src/problems.rs::clang_diagnostic_without_snippet_flushes_unchanged
    func testClangDiagnosticWithoutSnippetFlushesUnchanged() {
        var text =
            "src/main.c:3:5: warning: unused variable 'y' [-Wunused-variable]\n"
            + "src/main.c:5:9: error: use of undeclared identifier 'z'\n"
            + "1 error generated.\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].col, 5)
        XCTAssertEqual(problems[1].col, 9)
        XCTAssertTrue(problems.allSatisfy { $0.context.isEmpty }, "\(problems)")

        text = "src/main.c:5:9: error: first boom\nld: error: ld returned 1 exit status\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].col, 9)
        XCTAssertFalse(problems[1].hasLocation, "\(problems)")
        XCTAssertTrue(problems[1].message.contains("ld returned"), "\(problems)")

        text = "src/main.c:5:9: error: first boom\nerror: link command failed with exit code 1\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].col, 9)
        XCTAssertFalse(problems[1].hasLocation, "\(problems)")
        XCTAssertTrue(problems[1].message.hasPrefix("link command failed"), "\(problems)")

        problems = parseProblems("src/main.c:5:9: error: first boom\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 9)
    }

    // core/crates/tasks/src/problems.rs::held_clang_survives_arbitrary_chunk_splits
    func testHeldClangSurvivesArbitraryChunkSplits() {
        let snippet = "    const char *s = \"\u{4E2D}\u{6587}x\"; return totl;"
        let gutter = "    3 | \(snippet)"
        let gutterCaret = "      |" + String(repeating: " ", count: 37) + "^~~~"
        let text =
            "src/main.c:3:37: error: \u{2018}totl\u{2019} undeclared\n"
            + "\(gutter)\n\(gutterCaret)\n"
        var parser = ProblemParser.forProgram("gcc")
        var got: [Problem] = []
        for scalar in text.unicodeScalars {
            got.append(contentsOf: parser.feed(String(scalar)))
        }
        got.append(contentsOf: parser.finish())
        XCTAssertEqual(got.count, 1, "\(got)")
        XCTAssertEqual(got[0].col, 35)
        XCTAssertEqual(got, parseProblems(text))
    }

    // core/crates/tasks/src/problems.rs::tsc_pretty_utf16_cols_convert_to_char_cols_over_the_snippet
    func testTscPrettyUTF16ColsConvertToCharColsOverTheSnippet() {
        var tilde = String(repeating: " ", count: 39) + "~~~~"
        var text =
            "emoji.ts:1:38 - error TS2304: Cannot find name 'totl'.\n"
            + "\n"
            + "1 const s = \"\u{1F600}\u{1F600}x\"; const y: number = totl;\n"
            + "\(tilde)\n"
            + "\n"
            + "Found 1 error in emoji.ts:1\n"
        var problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].line, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 36, "\(problems)")
        XCTAssertEqual(problems[0].kind, .tsc)
        XCTAssertEqual(problems[0].code, "TS2304")
        XCTAssertEqual(problems[0].context.count, 2, "snippet + tilde kept as context")

        tilde = String(repeating: " ", count: 21) + "~~~~"
        text =
            "tab.ts:1:20 - error TS2304: Cannot find name 'totl'.\n"
            + "\n"
            + "1  const x: number = totl;\n"
            + "\(tilde)\n"
        problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 20, "\(problems)")
    }

    // core/crates/tasks/src/problems.rs::tsc_dash_without_pretty_tail_flushes_unchanged
    func testTscDashWithoutPrettyTailFlushesUnchanged() {
        let text =
            "src/main.ts:7:3 - error TS2552: Cannot find name 'foo'.\n"
            + "src/main.ts:9:1 - error TS2304: Cannot find name 'baz'.\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].col, 3)
        XCTAssertEqual(problems[1].col, 1)
        XCTAssertTrue(problems.allSatisfy { $0.context.isEmpty }, "\(problems)")
    }

    // core/crates/tasks/src/problems.rs::tsc_nonpretty_paren_col_is_utf16_and_carried_verbatim
    func testTscNonprettyParenColIsUTF16AndCarriedVerbatim() {
        let text = "emoji.ts(1,38): error TS2304: Cannot find name 'totl'.\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].col, 38, "\(problems)")
        XCTAssertTrue(problems[0].context.isEmpty)
    }

    // core/crates/tasks/src/problems.rs::kotlin_script_line_and_caret_parse
    func testKotlinScriptLineAndCaretParse() {
        let problems = parseProblems(KOTLIN_SCRIPT)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        let script = problems[0]
        XCTAssertEqual(script.kind, .java)
        XCTAssertEqual(script.line, 12)
        XCTAssertNil(script.file)
        XCTAssertEqual(script.message, "Unresolved reference: repositories")
        XCTAssertTrue(
            problems[1].message.contains("Script compilation errors"), problems[1].message)
    }

    // core/crates/tasks/src/problems.rs::zero_positions_are_dropped_not_emitted
    func testZeroPositionsAreDroppedNotEmitted() {
        let text = KOTLIN_SCRIPT.replacingOccurrences(of: "Line 12:", with: "Line 0:")
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertNil(problems[0].line)
        XCTAssertEqual(problems[0].message, "Unresolved reference: repositories")

        let whereText =
            "FAILURE: Build failed with an exception.\n\n"
            + "* Where:\n"
            + "Build file '/home/dev/aoc/build.gradle' line: 11, column: 0\n\n"
            + "* What went wrong:\n"
            + "Could not compile build file '/home/dev/aoc/build.gradle'.\n\n"
            + "* Try:\n"
            + "> Run with --stacktrace option to get the stack trace.\n\n"
            + "BUILD FAILED in 3s\n"
        let whereProblems = parseProblems(whereText)
        XCTAssertTrue(
            whereProblems.allSatisfy {
                ($0.line == nil || $0.line! > 0) && ($0.col == nil || $0.col! > 0)
            },
            "zero position survived: \(whereProblems)")
        let located = whereProblems.first { $0.file == "/home/dev/aoc/build.gradle" }
        XCTAssertNotNil(located, "block summary located by the * Where: header")
        XCTAssertEqual(located?.line, 11)
        XCTAssertNil(located?.col)
    }

    // core/crates/tasks/src/problems.rs::groovy_gradle_script_line_parses
    func testGroovyGradleScriptLineParses() {
        let problems = parseProblems("/home/dev/aoc/build.gradle: 5: unexpected token: @\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "/home/dev/aoc/build.gradle")
        XCTAssertEqual(problems[0].line, 5)
        XCTAssertEqual(problems[0].severity, .error)
    }

    // core/crates/tasks/src/problems.rs::groovy_quoted_script_diag_parses_with_column
    func testGroovyQuotedScriptDiagParsesWithColumn() {
        let problems = parseProblems(GROOVY_SCRIPT_ERROR)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        let diag = problems[0]
        XCTAssertEqual(diag.kind, .java)
        XCTAssertEqual(diag.severity, .error)
        XCTAssertEqual(diag.file, "/home/dev/aoc/build.gradle")
        XCTAssertEqual(diag.line, 11)
        XCTAssertEqual(diag.col, 18)
        XCTAssertEqual(diag.message, "Invalid octal number")
        let summary = problems[1]
        XCTAssertFalse(summary.hasLocation, "\(summary)")
        XCTAssertTrue(summary.message.contains("Could not compile build file"), summary.message)
    }

    // core/crates/tasks/src/problems.rs::groovy_settings_file_diag_parses
    func testGroovySettingsFileDiagParses() {
        let problems = parseProblems(GROOVY_SETTINGS_ERROR)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        let diag = problems[0]
        XCTAssertEqual(diag.file, "/home/dev/aoc/settings.gradle")
        XCTAssertEqual(diag.line, 3)
        XCTAssertEqual(diag.col, 1)
        XCTAssertEqual(diag.message, "Unexpected input: 'thisIsNotGroovy('")
        XCTAssertFalse(problems[1].hasLocation, "\(problems[1])")
    }

    // core/crates/tasks/src/problems.rs::groovy_where_header_locates_evaluation_error
    func testGroovyWhereHeaderLocatesEvaluationError() {
        let problems = parseProblems(GROOVY_EVAL_ERROR)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        let prob = problems[0]
        XCTAssertEqual(prob.kind, .java)
        XCTAssertEqual(prob.file, "/home/dev/aoc/build.gradle")
        XCTAssertEqual(prob.line, 18)
        XCTAssertNil(prob.col)
        XCTAssertTrue(prob.message.contains("Could not find method frobnicate()"), prob.message)
    }

    // core/crates/tasks/src/problems.rs::groovy_where_header_is_consumed_once
    func testGroovyWhereHeaderIsConsumedOnce() {
        let text =
            GROOVY_EVAL_ERROR
            + "\nFAILURE: Build failed with an exception.\n\n* What went wrong:\nA problem occurred evaluating root project 'aoc'.\n> Could not find method again() for arguments [].\n\nBUILD FAILED in 1s\n"
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertTrue(problems[0].hasLocation, "\(problems[0])")
        XCTAssertFalse(problems[1].hasLocation, "\(problems[1])")
    }

    // core/crates/tasks/src/problems.rs::gradle_success_output_is_silent
    func testGradleSuccessOutputIsSilent() {
        XCTAssertTrue(parseProblems(GRADLE_SUCCESS).isEmpty)
    }

    // core/crates/tasks/src/problems.rs::ansi_colour_does_not_change_results
    func testAnsiColourDoesNotChangeResults() {
        let colored =
            "\u{1b}[1m\u{1b}[31merror\u{1b}[0m[E0308]: mismatched types\n  \u{1b}[36m-->\u{1b}[0m src/main.rs:4:13\n"
        let plain = "error[E0308]: mismatched types\n  --> src/main.rs:4:13\n"
        XCTAssertEqual(parseProblems(colored), parseProblems(plain))
        let linked =
            "\u{1b}]8;;http://example.com\u{1b}\\src/main.rs:4:13: error: boom\u{1b}]8;;\u{1b}\\\n"
        let problems = parseProblems(linked)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "src/main.rs")
    }

    // core/crates/tasks/src/problems.rs::crlf_and_cr_progress_lines
    func testCrlfAndCrProgressLines() {
        var problems = parseProblems(
            "src/main.c:1:1: error: first\r\nsrc/main.c:2:1: error: second\r\n")
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertEqual(problems[0].message, "first")
        problems = parseProblems("noise\rsrc/main.c:3:1: error: third\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].message, "third")
    }

    // core/crates/tasks/src/problems.rs::kind_filtering_and_for_program_sets
    func testKindFilteringAndForProgramSets() {
        XCTAssertEqual(MatcherKind.forProgram("cargo"), [.rust])
        XCTAssertEqual(MatcherKind.forProgram("python3.12"), [.python])
        XCTAssertEqual(MatcherKind.forProgram("clang++-17"), [.clang])
        XCTAssertEqual(MatcherKind.forProgram("./gradlew"), [.java])
        XCTAssertEqual(MatcherKind.forProgram("swiftc"), [.swift])
        XCTAssertEqual(MatcherKind.forProgram("mystery-tool").count, 6)

        var swiftOnly = ProblemParser(kinds: [.swift])
        _ = swiftOnly.feed(CARGO_RUSTC)
        _ = swiftOnly.finish()
        XCTAssertTrue(swiftOnly.problems.isEmpty, "\(swiftOnly.problems)")

        var rustOnly = ProblemParser(kinds: [.rust])
        _ = rustOnly.feed(SWIFT)
        _ = rustOnly.finish()
        XCTAssertTrue(rustOnly.problems.allSatisfy { !$0.hasLocation }, "\(rustOnly.problems)")
    }

    // core/crates/tasks/src/problems.rs::streaming_chunks_equal_one_shot
    func testStreamingChunksEqualOneShot() {
        let fixtures = [
            CARGO_RUSTC, SWIFT, CLANG, GCC, PYTHON_TRACEBACK, TSC_PAREN, TSC_PRETTY, JAVA_TRACE,
            GRADLE_COMPILE_FAILURE, GRADLE_JUNIT_FAILURE, GRADLE_JUNIT_SHORT_FAILURE,
            GROOVY_SCRIPT_ERROR, GROOVY_SETTINGS_ERROR, GROOVY_EVAL_ERROR, JUNIT_CONSOLE,
            KOTLIN_DSL, KOTLIN_SCRIPT,
        ]
        for fixture in fixtures {
            let expected = parseProblems(fixture)
            var parser = ProblemParser()
            for scalar in fixture.unicodeScalars {
                _ = parser.feed(String(scalar))
            }
            _ = parser.finish()
            XCTAssertEqual(
                parser.problems, expected, "fixture: \(fixture.prefix(40))")
        }
    }

    // core/crates/tasks/src/problems.rs::strip_ansi_cases
    func testStripAnsiCases() {
        XCTAssertEqual(stripAnsi("plain"), "plain")
        XCTAssertEqual(stripAnsi("\u{1b}[31merror\u{1b}[0m"), "error")
        XCTAssertEqual(stripAnsi("\u{1b}[1;38;5;196mbold red\u{1b}[m"), "bold red")
        XCTAssertEqual(stripAnsi("a\u{1b}"), "a")
        XCTAssertEqual(stripAnsi("\u{1b}(Bxyz"), "xyz")
        XCTAssertEqual(
            stripAnsi("\u{1b}]8;;uri\u{07}link\u{1b}]8;;\u{1b}\\end"),
            "linkend")
        XCTAssertEqual(stripAnsi("\u{1b}\u{E9}x"), "x")
        XCTAssertEqual(stripAnsi("\u{1b}(\u{E9}x"), "x")
        XCTAssertEqual(stripAnsi("\u{1b}[\u{E9}mx"), "x")
        let once = stripAnsi("\u{1b}[31mx\u{1b}[0m")
        XCTAssertEqual(stripAnsi(once), once)
    }

    // core/crates/tasks/src/problems.rs::zero_positions_normalised
    func testZeroPositionsNormalised() {
        let problems = parseProblems("<unknown>:0: error: something broke\n")
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertNil(problems[0].file)
        XCTAssertNil(problems[0].line)
    }

    // core/crates/tasks/src/problems.rs::reset_clears_state
    func testResetClearsState() {
        var parser = ProblemParser()
        _ = parser.feed("error[E1]: boom\n  --> a.rs:1:1\npartial-no-newline")
        XCTAssertEqual(parser.problems.count, 1)
        parser.reset()
        XCTAssertTrue(parser.problems.isEmpty)
        _ = parser.feed("src/a.c:2:3: error: again\n")
        _ = parser.finish()
        XCTAssertEqual(parser.problems.count, 1)
        XCTAssertEqual(parser.problems[0].kind, .clang)
    }

    private func randomProblemText(_ rng: inout SplitMix64, maxLen: Int) -> String {
        let pieces: [String] = [
            "error[E0308]: mismatched types\n", "  --> src/main.rs:4:13\n", "   |\n",
            "error: could not compile\n", "src/main.c:3:5: warning: x [-Wflag]\n",
            "    3 |     return x;\n", "      |             ^\n", "    2 | \n",
            "src/main.swift:1:2: error: bad\n", "src/main.java:3: error: no\n",
            "        line\n", "        ^\n", "Exception in thread \"main\" java.lang.Error: x\n",
            "\tat a.b.C.m(C.java:4)\n", "\t... 1 more\n", "Caused by: java.io.IOException: y\n",
            "Traceback (most recent call last):\n", "  File \"/x.py\", line 2, in f\n",
            "ValueError: bad\n", "src/main.ts(1,2): error TS1234: bad\n",
            "src/main.ts:7:3 - error TS2552: x\n", "1 error\n", "7 foo();\n", "  ~~~\n",
            "Line 12: x\n", "  ^ msg\n", "Build file '/w/build.gradle' line: 3\n",
            "* What went wrong:\n", "* Where:\n", "e: file:///x.kt:1:2: bad\n",
            "Day01Test > p() FAILED\n", "    org.opentest4j.AssertionFailedError: x\n",
            "org.opentest4j.AssertionFailedError at Day01Test.java:8\n",
            "thread 'x' panicked at src.rs:1:2: boom\n", "x", " ", ":", "\n", "\t", "\"",
            "\u{1b}[31m", "\u{1b}[0m", "‘x’",
        ]
        var out = ""
        let count = Int(rng.nextInt(upperBound: maxLen))
        for _ in 0..<count {
            if rng.bool() {
                out += pieces[Int(rng.nextInt(upperBound: pieces.count))]
            } else {
                let v = rng.next()
                out.unicodeScalars.append(Unicode.Scalar(0x20 + UInt32(v % 95))!)
            }
        }
        return out
    }

    // core/crates/tasks/src/problems.rs::prop::arbitrary_text_never_panics_and_problems_are_well_formed
    func testArbitraryTextNeverPanicsAndProblemsAreWellFormed() {
        var rng = SplitMix64(seed: 0x980B_0001)
        for _ in 0..<256 {
            let text = randomProblemText(&rng, maxLen: 600)
            let problems = parseProblems(text)
            for p in problems {
                if let line = p.line { XCTAssertGreaterThan(line, 0, "line \(p)") }
                if let col = p.col { XCTAssertGreaterThan(col, 0, "col \(p)") }
                if let file = p.file {
                    XCTAssertFalse(file.isEmpty, "empty file \(p)")
                    XCTAssertFalse(file.contains("\n"), "file newline \(p)")
                }
                XCTAssertFalse(p.message.contains("\n"), "message newline \(p)")
                XCTAssertLessThanOrEqual(p.context.count, 16, "context cap \(p)")
            }
        }
    }

    // core/crates/tasks/src/problems.rs::prop::chunked_feed_equals_one_shot
    func testChunkedFeedEqualsOneShot() {
        let chars = Array(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 :,.-[]()'\"/\n\t")
        var rng = SplitMix64(seed: 0x980B_0002)
        for _ in 0..<256 {
            let partCount = Int(rng.nextInt(upperBound: 24))
            var parts: [String] = []
            for _ in 0..<partCount {
                let len = 1 + Int(rng.nextInt(upperBound: 12))
                var s = ""
                for _ in 0..<len {
                    s.append(chars[Int(rng.nextInt(upperBound: chars.count))])
                }
                parts.append(s)
            }
            let text = parts.joined()
            let expected = parseProblems(text)
            var parser = ProblemParser()
            for part in parts {
                _ = parser.feed(part)
            }
            _ = parser.finish()
            XCTAssertEqual(parser.problems, expected)
        }
    }

    // core/crates/tasks/src/problems.rs::prop::strip_ansi_total_and_idempotent
    func testStripAnsiTotalAndIdempotent() {
        var rng = SplitMix64(seed: 0x980B_0003)
        for _ in 0..<256 {
            let text = randomProblemText(&rng, maxLen: 200)
            let once = stripAnsi(text)
            XCTAssertFalse(once.contains("\u{1b}"), "ESC survived: \(once.debugDescription)")
            XCTAssertEqual(stripAnsi(once), once)
        }
    }
}
