import XCTest
@testable import Kestrel

/// Issue #25: task config parsing/expansion, built-in defaults,
/// problem-matcher mapping, and the run view model. Expected
/// values mirror `kestrel_tasks` (spec/defaults/problems/run) in
/// kestrel-core; these tests pin the Swift mirror (discovery,
/// defaults, fallback parsing for scripted runs) to the core
/// contract. The live core-ABI path is covered separately by
/// `CoreTaskRunnerTests` (issue #30).
final class TaskRunnerTests: XCTestCase {

    // MARK: - Tasks file parsing

    func testParseObjectFormWithDefaults() throws {
        let json = """
        {"version": 1, "tasks": [
          {"label": "Python: Run", "command": "python3", "args": ["$FILE"], "group": "run", "env": {"PYTHONUNBUFFERED": "1"}}
        ]}
        """
        let file = try parseTasksFile(json)
        XCTAssertEqual(file.version, 1)
        XCTAssertEqual(file.tasks.count, 1)
        XCTAssertEqual(file.tasks[0].label, "Python: Run")
        XCTAssertEqual(file.tasks[0].args, ["$FILE"])
        XCTAssertEqual(file.tasks[0].group, .run)
        XCTAssertEqual(file.tasks[0].env, ["PYTHONUNBUFFERED": "1"])
        XCTAssertNil(file.tasks[0].cwd)
    }

    func testParseBareArrayAndMissingOptionals() throws {
        let file = try parseTasksFile(#"[{"label": "Build", "command": "make"}]"#)
        XCTAssertEqual(file.version, 1)
        XCTAssertEqual(file.tasks[0].args, [])
        XCTAssertEqual(file.tasks[0].env, [:])
        XCTAssertNil(file.tasks[0].group)
    }

    func testParseRejectsOversizedAndInvalid() {
        let huge = String(repeating: " ", count: maxTasksFileBytes + 1)
        XCTAssertThrowsError(try parseTasksFile(huge)) { error in
            guard case TasksFileParseError.tooLarge = error else {
                return XCTFail("expected tooLarge, got \(error)")
            }
        }
        XCTAssertThrowsError(try parseTasksFile(#"{"tasks": "nope"}"#))
        XCTAssertThrowsError(try parseTasksFile(#"[{"command": "make"}]"#)) // label required
        XCTAssertThrowsError(try parseTasksFile(#"{"tasks": [{"label": "x", "command": "y", "group": "deploy"}]}"#))
    }

    func testTasksFileRoundTrips() throws {
        let original = TasksFile(tasks: [
            TaskSpec(label: "Java: Test (Gradle)", command: "./gradlew", args: ["test"], group: .test),
            TaskSpec(label: "Python: Run", command: "python3", args: ["$FILE"],
                     cwd: "day-01", env: ["PYTHONUNBUFFERED": "1"], group: .run),
        ])
        let reparsed = try parseTasksFile(original.toJSON())
        XCTAssertEqual(reparsed, original)
    }

    // MARK: - Variable substitution / expansion

    func testSubstituteKnownBracedAndUnknown() {
        let variables: [String: String] = ["FILE": "src/main.rs", "ROOT": "/w"]
        func lookup(_ name: String) -> String? { variables[name] }
        XCTAssertEqual(substitute("rustc $FILE -o $ROOT/out", lookup: lookup), "rustc src/main.rs -o /w/out")
        XCTAssertEqual(substitute("echo $NOPE $", lookup: lookup), "echo $NOPE $")
        XCTAssertEqual(substitute("rustc ${FILE}x", lookup: lookup), "rustc src/main.rsx")
        XCTAssertEqual(substitute("${ROOT}::${FILE}", lookup: lookup), "/w::src/main.rs")
        XCTAssertEqual(substitute("${NOPE}", lookup: lookup), "${NOPE}")
        XCTAssertEqual(substitute("${} ${FILE", lookup: lookup), "${} ${FILE")
        XCTAssertEqual(substitute("$file", lookup: lookup), "$file")
        XCTAssertEqual(substitute("$FILE2", lookup: lookup), "src/main.rs2")
        XCTAssertEqual(substitute("$$FILE", lookup: lookup), "$src/main.rs")
        XCTAssertEqual(substitute("costs $5", lookup: lookup), "costs $5")
        XCTAssertEqual(substitute("$FILE$ROOT", lookup: lookup), "src/main.rs/w")
    }

    func testExpandUsesContextAndLeavesLabelAndEnvKeys() {
        var spec = TaskSpec(label: "Run $FILE", command: "python3", args: ["$FILE", "--line", "$LINE"])
        spec.cwd = "sub"
        spec.env = ["$FILE": "$ROOT/env", "PLAIN": "v"]
        let context = TaskContext(file: "app/main.py", root: "/work/app", line: 7)
        let expanded = spec.expand(context)
        XCTAssertEqual(expanded.label, "Run $FILE") // label never expanded
        XCTAssertEqual(expanded.command, "python3")
        XCTAssertEqual(expanded.args, ["app/main.py", "--line", "7"])
        XCTAssertEqual(expanded.cwd, "sub")
        XCTAssertEqual(expanded.env["$FILE"], "/work/app/env") // value expanded, key verbatim
        XCTAssertEqual(expanded.env["PLAIN"], "v")
    }

    func testExpandUnsetKnownVariablesBecomeEmpty() {
        let spec = TaskSpec(label: "Run", command: "python3", args: ["$FILE", "$LINE"])
        let expanded = spec.expand(TaskContext(root: "/w"))
        XCTAssertEqual(expanded.args, ["", ""])
    }

    // MARK: - Built-in defaults & detection

    func testGradleDefaultsUseWrapper() {
        let tasks = defaultTasks(for: .gradle)
        XCTAssertEqual(tasks.map(\.label), ["Java: Build (Gradle)", "Java: Run (Gradle)", "Java: Test (Gradle)"])
        XCTAssertEqual(tasks.map(\.command), ["./gradlew", "./gradlew", "./gradlew"])
        XCTAssertEqual(tasks.map(\.args), [["build"], ["run"], ["test"]])
        XCTAssertEqual(tasks.map(\.group), [.build, .run, .test])
    }

    func testPythonDefaultsStreamUnbuffered() {
        let tasks = defaultTasks(for: .python)
        XCTAssertEqual(tasks.count, 3)
        let run = tasks.first { $0.group == .run }
        XCTAssertEqual(run?.command, "python3")
        XCTAssertEqual(run?.args, ["$FILE"])
        XCTAssertEqual(run?.env["PYTHONUNBUFFERED"], "1")
    }

    func testAllKindsHaveBuildAndTestExceptBlood() {
        for kind in ProjectKind.all where !kind.isTBD {
            let tasks = defaultTasks(for: kind)
            XCTAssertTrue(tasks.contains { $0.group == .build }, "\(kind.name) needs a build task")
            XCTAssertTrue(tasks.contains { $0.group == .test }, "\(kind.name) needs a test task")
        }
        XCTAssertTrue(defaultTasks(for: .blood).isEmpty)
        XCTAssertEqual(ProjectKind.blood.name, "Blood")
    }

    func testDetectKindsMarkersOrderAndDedup() {
        XCTAssertEqual(detectProjectKinds(paths: ["build.gradle"]), [.gradle])
        XCTAssertEqual(detectProjectKinds(paths: ["build.gradle.kts"]), [.gradle])
        XCTAssertEqual(detectProjectKinds(paths: ["gradlew"]), [.gradle])
        XCTAssertEqual(
            detectProjectKinds(paths: ["build.gradle", "build.gradle.kts", "gradlew", "sub/build.gradle"]),
            [.gradle])
        // ALL order regardless of input order.
        XCTAssertEqual(
            detectProjectKinds(paths: ["gradlew", "Cargo.toml", "Package.swift"]),
            [.swift, .rust, .gradle])
        // Case-sensitive canonical names only.
        XCTAssertEqual(detectProjectKinds(paths: ["Build.gradle"]), [])
        XCTAssertEqual(detectProjectKinds(paths: ["settings.gradle"]), [])
        // Nested paths match on basename.
        XCTAssertEqual(detectProjectKinds(paths: ["crates/foo/Cargo.toml"]), [.rust])
    }

    func testDetectKindsCMakeSuppressesMake() {
        XCTAssertEqual(detectProjectKinds(paths: ["Makefile", "CMakeLists.txt"]), [.cmake])
        XCTAssertEqual(detectProjectKinds(paths: ["Makefile"]), [.make])
    }

    func testTasksFileForKindsUsesAllOrder() {
        let file = tasksFile(for: [.gradle, .rust, .rust])
        XCTAssertEqual(file.tasks.first?.label, "Rust: Build")
        XCTAssertEqual(file.tasks.last?.label, "Java: Test (Gradle)")
        XCTAssertEqual(file.tasks.count, 6)
    }

    // MARK: - Exec request building

    func testResolveExecCwd() {
        XCTAssertNil(resolveExecCwd(root: "/w", cwd: nil))
        XCTAssertEqual(resolveExecCwd(root: "/w", cwd: "/abs"), "/abs")
        XCTAssertEqual(resolveExecCwd(root: "", cwd: "rel"), "rel")
        XCTAssertEqual(resolveExecCwd(root: "/w", cwd: ""), "/w")
        XCTAssertEqual(resolveExecCwd(root: "/w", cwd: "sub"), "/w/sub")
        XCTAssertEqual(resolveExecCwd(root: "/w/", cwd: "sub"), "/w/sub")
    }

    func testExecRequestResolvesCwdAndSortsEnv() {
        var spec = TaskSpec(label: "Run", command: "python3", args: ["$FILE"])
        spec.cwd = "sub"
        spec.env = ["ZED": "1", "ALPHA": "2"]
        let expanded = spec.expand(TaskContext(file: "main.py", root: "/work/app"))
        let request = execRequest(id: 9, task: expanded, root: "/work/app")
        XCTAssertEqual(request.id, 9)
        XCTAssertEqual(request.program, "python3")
        XCTAssertEqual(request.args, ["main.py"])
        XCTAssertEqual(request.cwd, "/work/app/sub")
        XCTAssertEqual(request.env.map(\.key), ["ALPHA", "ZED"])
        XCTAssertNil(request.stdin)
        XCTAssertNil(request.timeoutMs)
    }

    func testFormatElapsed() {
        XCTAssertEqual(formatElapsed(ms: 0), "0ms")
        XCTAssertEqual(formatElapsed(ms: 999), "999ms")
        XCTAssertEqual(formatElapsed(ms: 1_000), "1.00s")
        XCTAssertEqual(formatElapsed(ms: 1_250), "1.25s")
        XCTAssertEqual(formatElapsed(ms: 12_340), "12.34s")
        XCTAssertEqual(formatElapsed(ms: 65_000), "1m05s")
        XCTAssertEqual(formatElapsed(ms: 7_380_000), "2h03m")
    }

    // MARK: - Problem matchers

    func testMatcherKindForProgram() {
        XCTAssertEqual(MatcherKind.forProgram("cargo"), [.rust])
        XCTAssertEqual(MatcherKind.forProgram("/opt/tools/gradlew"), [.java])
        XCTAssertEqual(MatcherKind.forProgram("./gradlew"), [.java])
        XCTAssertEqual(MatcherKind.forProgram("make"), [.clang])
        XCTAssertEqual(MatcherKind.forProgram("python3.12"), [.python])
        XCTAssertEqual(MatcherKind.forProgram("clang-17"), [.clang])
        XCTAssertEqual(MatcherKind.forProgram("xcodebuild"), [.swift])
        XCTAssertEqual(MatcherKind.forProgram("npm"), [.tsc])
        XCTAssertEqual(MatcherKind.forProgram("sh"), MatcherKind.all)
        XCTAssertEqual(MatcherKind.forProgram("swift"), [.swift])
    }

    func testSwiftDiagnosticLine() {
        let problems = parseProblems("/w/Sources/App.swift:12:34: error: cannot find 'x' in scope\n")
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].file, "/w/Sources/App.swift")
        XCTAssertEqual(problems[0].line, 12)
        XCTAssertEqual(problems[0].column, 34)
        XCTAssertEqual(problems[0].message, "cannot find 'x' in scope")
        XCTAssertEqual(problems[0].kind, .swift)
        XCTAssertTrue(problems[0].hasLocation)
    }

    func testClangWarningWithCodeAndFatalError() {
        let warning = parseProblems("src/main.c:3:5: warning: unused variable 'x' [-Wunused-variable]\n")
        XCTAssertEqual(warning.count, 1)
        XCTAssertEqual(warning[0].severity, .warning)
        XCTAssertEqual(warning[0].code, "-Wunused-variable")
        XCTAssertEqual(warning[0].message, "unused variable 'x'")
        XCTAssertEqual(warning[0].kind, .clang)

        let fatal = parseProblems("src/main.c:1:10: fatal error: 'missing.h' file not found\n")
        XCTAssertEqual(fatal.count, 1)
        XCTAssertEqual(fatal[0].severity, .error)
        XCTAssertEqual(fatal[0].message, "'missing.h' file not found")

        // Bare tool-name shape (`clang: error: …`): a digit-free
        // tool before the severity is a location-less failure.
        // (The core's digit exclusion means the `collect2:` spelling
        // yields no problem; mirrored faithfully here.)
        let linker = parseProblems("clang: error: linker command failed with exit code 1\n")
        XCTAssertEqual(linker.count, 1)
        XCTAssertNil(linker[0].file)
        XCTAssertEqual(linker[0].message, "linker command failed with exit code 1")
    }

    func testRustBlockWithCodeAndSnippetContext() {
        let text = """
        error[E0308]: mismatched types
          --> src/main.rs:4:13
           |
        4 |     let x: i32 = "hi";
           |                ^^^^ expected integer, found &str

        """
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].code, "E0308")
        XCTAssertEqual(problems[0].file, "src/main.rs")
        XCTAssertEqual(problems[0].line, 4)
        XCTAssertEqual(problems[0].column, 13)
        XCTAssertEqual(problems[0].kind, .rust)
        XCTAssertTrue(problems[0].context.contains { $0.contains("expected integer") })
    }

    func testRustSummarySuppressedAndLocationlessHeaderFlushed() {
        let summaryOnly = parseProblems("error: could not compile `app` (bin \"app\") due to 1 previous error\n")
        XCTAssertTrue(summaryOnly.isEmpty, "\(summaryOnly)")

        let headerOnly = parseProblems("error: aborting due to 1 previous error\nwarning: unused import\n")
        // `warning: unused import` is a rustc header pending a
        // location; finish() flushes it location-less.
        XCTAssertEqual(headerOnly.count, 1)
        XCTAssertEqual(headerOnly[0].severity, .warning)
        XCTAssertEqual(headerOnly[0].message, "unused import")
        XCTAssertNil(headerOnly[0].file)
    }

    func testRustPanicModernAndLegacy() {
        let modern = parseProblems("thread 'main' panicked at src/main.rs:2:5:\nindex out of bounds\n")
        XCTAssertEqual(modern.count, 1)
        XCTAssertEqual(modern[0].file, "src/main.rs")
        XCTAssertEqual(modern[0].line, 2)
        XCTAssertEqual(modern[0].column, 5)

        let legacy = parseProblems("thread 'main' panicked at 'explicit panic', src/main.rs:9:1\n")
        XCTAssertEqual(legacy.count, 1)
        XCTAssertEqual(legacy[0].message, "explicit panic")
        XCTAssertEqual(legacy[0].line, 9)
    }

    func testTscShapes() {
        let paren = parseProblems("src/main.ts(3,5): error TS2322: Type 'string' is not assignable to type 'number'.\n")
        XCTAssertEqual(paren.count, 1)
        XCTAssertEqual(paren[0].code, "TS2322")
        XCTAssertEqual(paren[0].file, "src/main.ts")
        XCTAssertEqual(paren[0].line, 3)
        XCTAssertEqual(paren[0].column, 5)

        let dash = parseProblems("src/main.ts:3:5 - error TS2322: bad type\n")
        XCTAssertEqual(dash.count, 1)
        XCTAssertEqual(dash[0].code, "TS2322")

        let pretty = parseProblems("src/main.ts:3:5\nerror TS2322: bad type\n")
        XCTAssertEqual(pretty.count, 1)
        XCTAssertEqual(pretty[0].message, "bad type")
        XCTAssertEqual(pretty[0].line, 3)
    }

    func testPythonTracebackAnchorsInnermostFrame() {
        let text = """
        Traceback (most recent call last):
          File "day01.py", line 10, in <module>
            solve(data)
          File "day01.py", line 4, in solve
            return int(line)
        ValueError: invalid literal for int() with base 10: 'x'

        """
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].severity, .error)
        XCTAssertEqual(problems[0].file, "day01.py")
        XCTAssertEqual(problems[0].line, 4)
        XCTAssertEqual(problems[0].message, "ValueError: invalid literal for int() with base 10: 'x'")
        XCTAssertEqual(problems[0].kind, .python)
    }

    func testPythonPytestColonLine() {
        let problems = parseProblems("tests/test_day01.py:12: AssertionError: assert 3 == 4\n")
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].file, "tests/test_day01.py")
        XCTAssertEqual(problems[0].line, 12)
        XCTAssertNil(problems[0].column)
        XCTAssertEqual(problems[0].message, "AssertionError: assert 3 == 4")
    }

    func testJavaJavacLineAndStackTraceFirstFrame() {
        let javac = parseProblems("src/Main.java:14: error: ';' expected\n")
        XCTAssertEqual(javac.count, 1)
        XCTAssertEqual(javac[0].kind, .java)
        XCTAssertEqual(javac[0].line, 14)
        XCTAssertEqual(javac[0].message, "';' expected")

        let trace = """
        Exception in thread "main" java.lang.IllegalStateException: boom
        \tat com.example.Main.solve(Main.java:27)
        \tat com.example.Main.main(Main.java:10)

        """
        let problems = parseProblems(trace)
        XCTAssertEqual(problems.count, 1)
        XCTAssertEqual(problems[0].file, "Main.java")
        XCTAssertEqual(problems[0].line, 27) // throw site = first frame
        XCTAssertTrue(problems[0].message.contains("IllegalStateException"))
    }

    func testANSIStrippedAndUnknownZeroDropped() {
        let colored = parseProblems("\u{1B}[31merror\u{1B}[0m: boom\n")
        XCTAssertEqual(colored.count, 1)
        XCTAssertEqual(colored[0].message, "boom")

        let unknown = parseProblems("<unknown>:0: error: something broke\n")
        XCTAssertEqual(unknown.count, 1)
        XCTAssertNil(unknown[0].file)
        XCTAssertFalse(unknown[0].hasLocation)
    }

    func testStreamingChunkSplitsMatchWholeText() {
        let text = "error[E0308]: mismatched types\n  --> src/main.rs:4:13\nsrc/main.ts(3,5): error TS2322: bad\n"
        let whole = parseProblems(text)
        XCTAssertEqual(whole.count, 2)

        var parser = ProblemParser()
        for character in text {
            _ = parser.feed(String(character))
        }
        _ = parser.finish()
        XCTAssertEqual(parser.problems, whole)
    }

    func testParserForProgramRestrictsKinds() {
        var parser = ProblemParser.forProgram("./gradlew")
        _ = parser.feed("src/main.rs:1:1: error: not java\n")
        _ = parser.feed("src/Main.java:2: error: broken\n")
        _ = parser.finish()
        XCTAssertEqual(parser.problems.count, 1)
        XCTAssertEqual(parser.problems[0].kind, .java)
    }

    func testStripANSI() {
        XCTAssertEqual(stripANSI("\u{1B}[31merror\u{1B}[0m: boom"), "error: boom")
        XCTAssertEqual(stripANSI("plain"), "plain")
        XCTAssertEqual(stripANSI("a\u{1B}"), "a")
    }

    // MARK: - Run view model

    @MainActor
    private func awaitFinished(_ viewModel: TaskRunViewModel, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where viewModel.isRunning {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertFalse(viewModel.isRunning, "run never finished", file: file, line: line)
    }

    @MainActor
    func testViewModelStreamsOutputParsesProblemsAndSummarizes() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(
            chunks: [
                (.stdout, "> Task :compileJava\n"),
                (.stderr, "src/Main.java:14: error: ';' expected\n"),
                (.stdout, "BUILD FAILED\n"),
            ],
            outcome: .exited(1))
        let spec = TaskSpec(label: "Java: Build (Gradle)", command: "./gradlew", args: ["build"], group: .build)
        viewModel.run(spec: spec, context: TaskContext(root: "~/aoc"), root: "~/aoc", transport: transport)
        await awaitFinished(viewModel)

        XCTAssertEqual(transport.executions.count, 1)
        XCTAssertEqual(transport.executions[0].task.command, "./gradlew")
        // No task cwd override: nil on the wire means the daemon
        // runs the task in the workspace root (~/aoc, retained by
        // the runner for cwd-relative resolution).
        XCTAssertNil(transport.executions[0].task.cwd)
        XCTAssertEqual(transport.executions[0].root, "~/aoc")
        XCTAssertEqual(viewModel.outputLines.map(\.text),
                       ["> Task :compileJava", "src/Main.java:14: error: ';' expected", "BUILD FAILED"])
        XCTAssertEqual(viewModel.outputLines.map(\.stream), [.stdout, .stderr, .stdout])
        XCTAssertEqual(viewModel.problems.count, 1)
        XCTAssertEqual(viewModel.problems[0].file, "src/Main.java")
        XCTAssertEqual(viewModel.outcome, .exited(1))
        XCTAssertEqual(viewModel.outcome?.succeeded, false)
        XCTAssertEqual(viewModel.currentLabel, "Java: Build (Gradle)")
        XCTAssertTrue(viewModel.statusText?.hasPrefix("exit 1 ·") ?? false, viewModel.statusText ?? "nil")
        XCTAssertTrue(viewModel.canRerunLast)
    }

    @MainActor
    func testViewModelRerunLastReusesExpandedTask() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(chunks: [(.stdout, "ok\n")], outcome: .exited(0))
        var spec = TaskSpec(label: "Python: Run", command: "python3", args: ["$FILE"], group: .run)
        spec.env = ["PYTHONUNBUFFERED": "1"]
        viewModel.run(spec: spec, context: TaskContext(file: "day01.py", root: "/w", line: 3),
                      root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.outcome?.succeeded, true)

        XCTAssertTrue(viewModel.rerunLast(transport: transport))
        await awaitFinished(viewModel)
        XCTAssertEqual(transport.executions.count, 2)
        XCTAssertEqual(transport.executions[1].task.args, ["day01.py"]) // expanded verbatim, not re-expanded
        XCTAssertEqual(transport.executions[1].file, "day01.py")
        XCTAssertEqual(transport.executions[1].line, 3)
        XCTAssertEqual(viewModel.outputLines.map(\.text), ["ok"]) // fresh scrollback per run
    }

    @MainActor
    func testViewModelKeepsPartialLineLiveAndFlushesAtExit() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(
            chunks: [(.stdout, "Part 1: 42\nPart 2:")],
            outcome: .exited(0))
        viewModel.run(
            expanded: ExpandedTask(label: "Run", command: "python3", args: ["day01.py"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.outputLines.map(\.text), ["Part 1: 42", "Part 2:"])
        XCTAssertTrue(viewModel.partialLines.isEmpty)
    }

    @MainActor
    func testViewModelCancelForwardsToTransport() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(chunks: [], outcome: .failed(code: "cancelled", message: "cancelled"))
        viewModel.run(
            expanded: ExpandedTask(label: "Run", command: "./gradlew", args: ["run"]),
            root: "/w", transport: transport)
        // Scripted transport completes synchronously; cancel may
        // land after finish, in which case there is nothing to do.
        viewModel.cancel()
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.outcome, .failed(code: "cancelled", message: "cancelled"))
        XCTAssertTrue(viewModel.statusText?.hasPrefix("error cancelled ·") ?? false, viewModel.statusText ?? "nil")
    }

    @MainActor
    func testViewModelFailToStartRecordsNoticeExactlyOnce() async {
        let viewModel = TaskRunViewModel()
        viewModel.failToStart(message: "No remote host configured.")
        XCTAssertEqual(viewModel.state, .finished)
        XCTAssertEqual(viewModel.outputLines.map(\.text), ["No remote host configured."])
        XCTAssertEqual(viewModel.outputLines.first?.stream, .stderr)
        XCTAssertEqual(viewModel.statusText, "No remote host configured.")
        XCTAssertFalse(viewModel.canRerunLast)
    }

    @MainActor
    func testCoreProblemsReplaceMirrorParserResults() async {
        // When a transport reports problems itself (the live core
        // path), the panel shows those — not whatever the Swift
        // mirror parser would find in the same output.
        let coreProblem = TaskProblem(
            severity: .error, message: "';' expected",
            file: "src/Main.java", line: 14, kind: .java)
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(
            chunks: [(.stderr, "src/Other.java:1: error: mirror would find this\n")],
            outcome: .exited(1),
            problems: [coreProblem])
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Build (Gradle)", command: "./gradlew", args: ["build"]),
            root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.problems, [coreProblem])
    }

    @MainActor
    func testCapiTransportWithoutChannelIsHonest() async {
        // No frame channel vended (SSH layer not linked yet): the
        // live transport must say so plainly, name the command,
        // and finish `unavailable` — never fake a run.
        let viewModel = TaskRunViewModel()
        let host = RemoteHost(
            name: "Builder", host: "builder.local", username: "will")
        let transport = CapiExecTransport(host: host, channelProvider: { _ in nil })
        viewModel.run(
            expanded: ExpandedTask(label: "Java: Test (Gradle)", command: "./gradlew", args: ["test"]),
            root: "~/aoc", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.outcome?.succeeded, false)
        if case .failed(let code, _) = viewModel.outcome {
            XCTAssertEqual(code, "unavailable")
        } else {
            XCTFail("expected unavailable failure, got \(String(describing: viewModel.outcome))")
        }
        XCTAssertTrue(
            viewModel.outputLines.contains { $0.text.contains("can't run tasks") },
            "\(viewModel.outputLines.map(\.text))")
        XCTAssertTrue(
            viewModel.outputLines.contains { $0.text.contains("./gradlew test") },
            "\(viewModel.outputLines.map(\.text))")
    }

    @MainActor
    func testViewModelCapsScrollback() async {
        let viewModel = TaskRunViewModel(maxLines: 3)
        let transport = ScriptedExecTransport(
            chunks: [(.stdout, "1\n2\n3\n4\n5\n")],
            outcome: .exited(0))
        viewModel.run(expanded: ExpandedTask(label: "Run", command: "seq"), root: "/w", transport: transport)
        await awaitFinished(viewModel)
        XCTAssertEqual(viewModel.outputLines.map(\.text), ["3", "4", "5"])
    }

    // MARK: - Java/Gradle problems (issue #31)

    private let junitFailure = """
    > Task :test
    Day01Test > part1() FAILED
        org.opentest4j.AssertionFailedError: expected: <42> but was: <41>
            at org.junit.jupiter.api.AssertionUtils.fail(AssertionUtils.java:53)
            at org.junit.jupiter.api.AssertionFailures.assertEquals(AssertionFailures.java:110)
            at aoc.Day01Test.part1(Day01Test.java:42)
            at java.base/java.lang.Thread.run(Thread.java:1583)

    1 test completed, 1 failed

    > Task :test FAILED
    Execution failed for task ':test'.
    """

    func testJUnitGradleFailureAnchorsAtUserFrame() {
        let problems = parseProblems(junitFailure)
        let failure = problems.first { $0.message.contains("AssertionFailedError") }
        XCTAssertNotNil(failure, "\(problems)")
        XCTAssertEqual(failure?.kind, .java)
        XCTAssertEqual(failure?.severity, .error)
        XCTAssertEqual(failure?.file, "Day01Test.java")
        XCTAssertEqual(failure?.line, 42, "first user frame, not JUnit internals")
        XCTAssertTrue(
            failure?.message.hasPrefix("Day01Test > part1()") ?? false,
            failure?.message ?? "nil")
        XCTAssertTrue(failure?.message.contains("expected: <42> but was: <41>") ?? false)

        // The Gradle wrapper names the failed task, location-less.
        let wrapper = problems.first { $0.message.contains("Execution failed for task") }
        XCTAssertNotNil(wrapper, "\(problems)")
        XCTAssertNil(wrapper?.file)
        XCTAssertEqual(wrapper?.kind, .java)
    }

    func testBareIndentedExceptionAnchorsAtUserFrame() {
        let text = """
            java.lang.NullPointerException: Cannot invoke "String.length()" because "s" is null
                at java.base/java.util.Objects.requireNonNull(Objects.java:209)
                at aoc.Day01.solve(Day01.java:17)
        """
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "Day01.java")
        XCTAssertEqual(problems[0].line, 17)
    }

    func testJavaTraceSkipsLibraryThrowSiteForUserFrame() {
        let text = """
        Exception in thread "main" java.lang.NumberFormatException: For input string: "x"
        \tat java.lang.Integer.parseInt(Integer.java:668)
        \tat aoc.Day01.solve(Day01.java:9)

        """
        let problems = parseProblems(text)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertEqual(problems[0].file, "Day01.java")
        XCTAssertEqual(problems[0].line, 9)
    }

    func testJUnitBlockStreamingMatchesWholeText() {
        let whole = parseProblems(junitFailure)
        var parser = ProblemParser.forProgram("./gradlew")
        for character in junitFailure {
            _ = parser.feed(String(character))
        }
        _ = parser.finish()
        XCTAssertEqual(parser.problems, whole)
    }

    // MARK: - Multi-step runs (issue #31)

    @MainActor
    func testViewModelRunsCompileThenRunSteps() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(script: [
            (chunks: [(.stdout, "built\n")], outcome: .exited(0)),
            (chunks: [(.stdout, "Part 1: 42\n")], outcome: .exited(0)),
        ])
        viewModel.run(steps: [
            ExpandedTask(label: "Rust: Build day01.rs", command: "rustc",
                         args: ["-O", "day01.rs", "-o", "day01.rs.kestrel-run"], group: .build),
            ExpandedTask(label: "Rust: Run day01.rs", command: "day01.rs.kestrel-run",
                         group: .run, stdin: "7\n8\n", timeoutMs: 120_000),
        ], root: "/w", file: "day01.rs", line: 3, transport: transport)
        await awaitFinished(viewModel)

        XCTAssertEqual(
            transport.executions.map(\.task.command), ["rustc", "day01.rs.kestrel-run"])
        XCTAssertEqual(transport.executions.map(\.file), ["day01.rs", "day01.rs"])
        XCTAssertNil(transport.executions[0].task.stdin)
        XCTAssertEqual(transport.executions[1].task.stdin, "7\n8\n")
        XCTAssertEqual(transport.executions[1].task.timeoutMs, 120_000)
        XCTAssertEqual(viewModel.outputLines.map(\.text), ["built", "Part 1: 42"])
        XCTAssertEqual(viewModel.currentLabel, "Rust: Run day01.rs")
        XCTAssertTrue(viewModel.outcome?.succeeded ?? false)
        XCTAssertTrue(viewModel.canRerunLast)
    }

    @MainActor
    func testViewModelCompileFailureStopsPlan() async {
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(script: [
            (chunks: [(.stderr, "src/day01.rs:3:5: error: expected expression\n")], outcome: .exited(1)),
            (chunks: [(.stdout, "never runs\n")], outcome: .exited(0)),
        ])
        viewModel.run(steps: [
            ExpandedTask(label: "Rust: Build day01.rs", command: "rustc", args: ["day01.rs"], group: .build),
            ExpandedTask(label: "Rust: Run day01.rs", command: "day01.rs.kestrel-run", group: .run),
        ], root: "/w", file: nil, line: nil, transport: transport)
        await awaitFinished(viewModel)

        XCTAssertEqual(transport.executions.count, 1, "run step must not start after a failed compile")
        XCTAssertEqual(viewModel.outcome, .exited(1))
        XCTAssertEqual(viewModel.problems.first?.file, "src/day01.rs")
        XCTAssertEqual(viewModel.problems.first?.line, 3)
    }

    @MainActor
    func testViewModelPlanAccumulatesCoreProblemsAcrossSteps() async {
        // Issue #31 on #34's transport: problems reported by the
        // transport (core matchers live) accumulate across plan
        // steps instead of the later step replacing the earlier.
        func problem(_ file: String, _ line: Int, _ message: String) -> TaskProblem {
            TaskProblem(severity: .error, message: message, file: file, line: line, kind: .rust)
        }
        let viewModel = TaskRunViewModel()
        let transport = ScriptedExecTransport(script: [
            (chunks: [(.stderr, "warning: unused\n")],
             problems: [problem("day01.rs", 3, "compile note")], outcome: .exited(0)),
            (chunks: [(.stdout, "Part 1: 42\n")],
             problems: [problem("day01.rs", 9, "run failure")], outcome: .exited(1)),
        ])
        let steps = [
            ExpandedTask(label: "Build", command: "rustc", group: .build),
            ExpandedTask(label: "Run", command: "day01.rs.kestrel-run", group: .run),
        ]
        viewModel.run(steps: steps, root: "/w", file: nil, line: nil, transport: transport)
        await awaitFinished(viewModel)

        XCTAssertEqual(viewModel.problems.map(\.message), ["compile note", "run failure"])
        XCTAssertEqual(viewModel.outcome, .exited(1))

        // Rerun repeats the whole retained plan (both steps).
        // (A fresh scripted transport: the drained queue's
        // fallback replays the last entry, which would mask the
        // compile step's outcome.)
        let rerunTransport = ScriptedExecTransport(script: [
            (chunks: [], problems: [], outcome: .exited(0)),
            (chunks: [], problems: [], outcome: .exited(0)),
        ])
        XCTAssertTrue(viewModel.rerunLast(transport: rerunTransport))
        await awaitFinished(viewModel)
        XCTAssertEqual(
            rerunTransport.executions.map(\.task.command),
            ["rustc", "day01.rs.kestrel-run"])
    }
}
