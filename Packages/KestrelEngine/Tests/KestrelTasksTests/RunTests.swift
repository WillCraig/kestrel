import KestrelRemoteProto
import XCTest

@testable import KestrelTasks

final class RunTests: XCTestCase {
    private func out(_ id: UInt64, _ stream: KestrelRemoteProto.Stream, _ data: String) -> Response
    {
        .output(id: id, stream: stream, data: data)
    }

    private func assertRunnerError<T>(
        _ expected: RunnerError, _ body: @autoclosure () throws -> T,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as RunnerError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    // core/crates/tasks/src/run.rs::exec_request_for_task_resolves_cwd_and_env
    func testExecRequestForTaskResolvesCwdAndEnv() {
        var spec = TaskSpec(label: "Build it", command: "cargo")
        spec.args = ["build"]
        spec.cwd = "crates/app"
        spec.env["ZED"] = "last"
        spec.env["ALPHA"] = "first"
        spec.group = .build
        let expanded = spec.expand(TaskContext(root: "/work/app"))
        let req = execRequestForTask(5, expanded, "/work/app")
        guard
            case .exec(
                let id, let program, let args, let cwd, let env, let stdin, let timeoutMs
            ) = req
        else {
            XCTFail("expected Exec, got \(req)")
            return
        }
        XCTAssertEqual(id, 5)
        XCTAssertEqual(program, "cargo")
        XCTAssertEqual(args, ["build"])
        XCTAssertEqual(cwd, "/work/app/crates/app")
        XCTAssertEqual(env.count, 2)
        XCTAssertEqual(env[0].key, "ALPHA")
        XCTAssertEqual(env[1].key, "ZED")
        XCTAssertNil(stdin)
        XCTAssertNil(timeoutMs)
        XCTAssertEqual(resolveCwd("/w", "/abs/path"), "/abs/path")
        XCTAssertEqual(resolveCwd("", "rel"), "rel")
        XCTAssertNil(resolveCwd("/w", nil))
    }

    // core/crates/tasks/src/run.rs::full_task_lifecycle_with_problems
    func testFullTaskLifecycleWithProblems() throws {
        let expanded = TaskSpec(label: "Rust: Build", command: "cargo").expand(
            TaskContext(root: "/work/app"))
        var runner = TaskRunner()
        let req = try runner.startTask(expanded, root: "/work/app", nowMs: 1_000)
        let id = req.id
        XCTAssertTrue(runner.isRunning)
        XCTAssertEqual(runner.activeId, id)

        let chunks: [(String, UInt64)] = [
            ("error[E0308]: mismatched types\n  --> src/ma", 1_050),
            ("in.rs:4:13\n   |\n 4 |     let x: i32 = \"hi\";\n", 1_100),
        ]
        for (chunk, now) in chunks {
            XCTAssertEqual(runner.apply(out(id, .stderr, chunk), nowMs: now), .consumed)
        }
        XCTAssertEqual(runner.problems.count, 1)
        XCTAssertEqual(runner.problems[0].line, 4)

        if case .finished(let summary) = runner.apply(.exit(id: id, code: 101), nowMs: 1_400) {
            XCTAssertEqual(summary.label, "Rust: Build")
            XCTAssertEqual(summary.exitCode(), 101)
            XCTAssertFalse(summary.succeeded())
            XCTAssertEqual(summary.problems.count, 1)
            XCTAssertEqual(summary.problems[0].severity, .error)
            XCTAssertEqual(summary.elapsedMs, 400)
        } else {
            XCTFail("expected Finished")
        }
        XCTAssertFalse(runner.isRunning)
        XCTAssertEqual(runner.apply(out(id, .stdout, "late\n"), nowMs: 2_000), .ignored)
        XCTAssertEqual(runner.problems.count, 1)
        XCTAssertEqual(runner.lastSummary?.exitCode(), 101)
    }

    // core/crates/tasks/src/run.rs::interleaved_streams_do_not_mangle_diagnostics
    func testInterleavedStreamsDoNotMangleDiagnostics() throws {
        let expanded = TaskSpec(label: "Java: Run", command: "./gradlew").expand(
            TaskContext(root: "/aoc"))
        var runner = TaskRunner()
        let req = try runner.startTask(expanded, root: "/aoc", nowMs: 1_000)
        let id = req.id
        let frames: [(KestrelRemoteProto.Stream, String)] = [
            (.stdout, "> Task :compileJava FAILED\n"),
            (
                .stdout,
                "* What went wrong:\nExecution failed for task ':compileJava'.\n> Compilation failed; see the compiler error output for details.\n"
            ),
            (
                .stderr,
                "/aoc/src/main/java/Day15.java:21: error: ';' expected\n        return totl\n                   ^\n1 error\n"
            ),
            (.stdout, "BUILD FAILED in 1s\n"),
        ]
        var now: UInt64 = 1_000
        for (stream, chunk) in frames {
            now += 50
            XCTAssertEqual(runner.apply(out(id, stream, chunk), nowMs: now), .consumed)
        }
        if case .finished(let summary) = runner.apply(.exit(id: id, code: 1), nowMs: now + 50) {
            let located = summary.problems.filter { $0.file != nil }
            XCTAssertEqual(located.count, 1, "problems: \(summary.problems)")
            XCTAssertTrue(located[0].file!.hasSuffix("src/main/java/Day15.java"))
            XCTAssertEqual(located[0].line, 21)
            XCTAssertTrue(located[0].message.contains("';' expected"))
        } else {
            XCTFail("expected Finished")
        }
    }

    // core/crates/tasks/src/run.rs::foreign_frames_and_idle_apply_are_ignored
    func testForeignFramesAndIdleApplyAreIgnored() throws {
        var runner = TaskRunner()
        XCTAssertEqual(runner.apply(.exit(id: 1, code: 0), nowMs: 0), .ignored)
        let expanded = TaskSpec(label: "Echo", command: "echo").expand(TaskContext(root: "/w"))
        let req = try runner.startTask(expanded, root: "/w", nowMs: 0)
        XCTAssertEqual(runner.apply(.exit(id: req.id + 99, code: 0), nowMs: 10), .ignored)
        XCTAssertTrue(runner.isRunning, "foreign terminal must not finish the run")
        XCTAssertEqual(runner.apply(.ack(id: 555), nowMs: 10), .ignored)
    }

    // core/crates/tasks/src/run.rs::plan_compile_success_sequences_into_run
    func testPlanCompileSuccessSequencesIntoRun() throws {
        let ctx = RunContext(root: "/w", file: "/w/day01.rs")
        let plan = singleFilePlan(ctx, exists: { _ in false })!
        var runner = TaskRunner()
        let req = try runner.startPlan(plan, stdin: nil, nowMs: 0)
        let compileId = req.id
        if case .exec(_, let program, _, _, _, _, _) = req {
            XCTAssertEqual(program, "rustc")
        } else {
            XCTFail("expected compile Exec")
        }
        XCTAssertEqual(
            runner.apply(out(compileId, .stdout, "compiled\n"), nowMs: 100), .consumed)
        let next = runner.apply(.exit(id: compileId, code: 0), nowMs: 200)
        guard case .next(let nextReq) = next else {
            XCTFail("expected Next, got \(next)")
            return
        }
        var runId: UInt64 = 0
        if case .exec(let id, let program, _, _, _, _, _) = nextReq {
            XCTAssertTrue(program.contains("day01.rs.kestrel-run"))
            runId = id
        } else {
            XCTFail("expected run Exec")
        }
        XCTAssertNotEqual(runId, compileId)
        XCTAssertTrue(runner.isRunning)
        XCTAssertEqual(
            runner.apply(out(runId, .stdout, "answer 42\n"), nowMs: 300), .consumed)
        if case .finished(let summary) = runner.apply(.exit(id: runId, code: 0), nowMs: 450) {
            XCTAssertTrue(summary.succeeded())
            XCTAssertEqual(summary.lineCount, 2, "compile + run lines accumulate")
            XCTAssertEqual(summary.elapsedMs, 450, "step durations accumulate")
        } else {
            XCTFail("expected Finished")
        }
    }

    // core/crates/tasks/src/run.rs::plan_compile_failure_never_starts_run
    func testPlanCompileFailureNeverStartsRun() throws {
        let ctx = RunContext(root: "/w", file: "/w/day01.rs")
        let plan = singleFilePlan(ctx, exists: { _ in false })!
        var runner = TaskRunner()
        let req = try runner.startPlan(plan, stdin: nil, nowMs: 0)
        let id = req.id
        _ = runner.apply(
            out(id, .stderr, "error[E0308]: x\n  --> /w/day01.rs:1:5\n"), nowMs: 50)
        if case .finished(let summary) = runner.apply(.exit(id: id, code: 1), nowMs: 100) {
            XCTAssertEqual(summary.exitCode(), 1)
            XCTAssertEqual(summary.problems.count, 1)
            XCTAssertEqual(summary.problems[0].file, "/w/day01.rs")
        } else {
            XCTFail("expected Finished (no Next)")
        }
        XCTAssertFalse(runner.isRunning)
    }

    // core/crates/tasks/src/run.rs::spawn_failure_error_finishes_run
    func testSpawnFailureErrorFinishesRun() throws {
        let expanded = TaskSpec(label: "Nope", command: "/definitely/missing").expand(
            TaskContext(root: "/w"))
        var runner = TaskRunner()
        let id = try runner.startTask(expanded, root: "/w", nowMs: 0).id
        if case .finished(let summary) = runner.apply(
            .error(id: id, code: .io, message: "failed to start"), nowMs: 10)
        {
            XCTAssertNil(summary.exitCode())
            if case .failed(let code, _) = summary.outcome {
                XCTAssertEqual(code, .io)
            } else {
                XCTFail("expected Failed")
            }
        } else {
            XCTFail("expected Finished")
        }
    }

    // core/crates/tasks/src/run.rs::cancel_targets_active_run_and_finishes_on_cancelled
    func testCancelTargetsActiveRunAndFinishesOnCancelled() throws {
        let expanded = TaskSpec(label: "Sleep", command: "sleep").expand(TaskContext(root: "/w"))
        var runner = TaskRunner()
        XCTAssertNil(runner.cancel(), "idle cancel is None")
        let id = try runner.startTask(expanded, root: "/w", nowMs: 0).id
        guard let cancelReq = runner.cancel() else {
            XCTFail("expected Cancel")
            return
        }
        if case .cancel(let ackId, let target) = cancelReq {
            XCTAssertEqual(target, id)
            XCTAssertNotEqual(ackId, id)
        } else {
            XCTFail("expected Cancel")
        }
        XCTAssertTrue(runner.isRunning, "still running until the daemon ends it")
        if case .finished(let summary) = runner.apply(
            .error(id: id, code: .cancelled, message: "cancelled by client"), nowMs: 500)
        {
            if case .failed(let code, _) = summary.outcome {
                XCTAssertEqual(code, .cancelled)
            } else {
                XCTFail("expected Failed")
            }
        } else {
            XCTFail("expected Finished")
        }
    }

    // core/crates/tasks/src/run.rs::connection_lost_finishes_run_and_unblocks_rerun
    func testConnectionLostFinishesRunAndUnblocksRerun() throws {
        let expanded = TaskSpec(label: "Rust: Build", command: "cargo").expand(
            TaskContext(root: "/work/app"))
        var runner = TaskRunner()
        XCTAssertNil(runner.connectionLost(100, message: "gone"))

        let id = try runner.startTask(expanded, root: "/work/app", nowMs: 1_000).id
        _ = runner.apply(
            out(id, .stderr, "error[E0308]: x\n  --> src/main.rs:4:13\n"), nowMs: 1_100)
        let summary = runner.connectionLost(2_500, message: "socket closed after iPad sleep")
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.label, "Rust: Build")
        XCTAssertEqual(summary?.outcome, .failed(.io, "socket closed after iPad sleep"))
        XCTAssertNil(summary?.exitCode())
        XCTAssertEqual(summary?.succeeded(), false)
        XCTAssertEqual(summary?.elapsedMs, 1_500)
        XCTAssertEqual(summary?.problems.count, 1, "matched problems survive the drop")
        XCTAssertFalse(runner.isRunning)
        XCTAssertEqual(runner.lastSummary, summary)
        XCTAssertNil(runner.connectionLost(3_000, message: "again"))
        XCTAssertEqual(runner.lastSummary, summary)
        XCTAssertEqual(runner.apply(.exit(id: id, code: 0), nowMs: 3_100), .ignored)
        let rerun = try runner.rerunLast(4_000)
        guard case .some(.exec(let newId, _, _, _, _, _, _)) = rerun else {
            XCTFail("expected rerun after connection loss")
            return
        }
        XCTAssertNotEqual(newId, id)
    }

    // core/crates/tasks/src/run.rs::connection_lost_with_empty_message_uses_clear_default
    func testConnectionLostWithEmptyMessageUsesClearDefault() throws {
        let expanded = TaskSpec(label: "Echo", command: "echo").expand(TaskContext(root: "/w"))
        var runner = TaskRunner()
        _ = try runner.startTask(expanded, root: "/w", nowMs: 0)
        let summary = runner.connectionLost(10, message: "  ")
        XCTAssertNotNil(summary)
        if case .failed(let code, let message) = summary!.outcome {
            XCTAssertEqual(code, .io)
            XCTAssertTrue(
                message.contains("connection") && message.contains("lost"),
                "default message must name the drop: \(message)")
        } else {
            XCTFail("expected Failed(Io)")
        }
    }

    // core/crates/tasks/src/run.rs::rerun_last_reissues_with_fresh_id
    func testRerunLastReissuesWithFreshId() throws {
        var runner = TaskRunner()
        XCTAssertNil(try runner.rerunLast(0), "nothing run yet")
        let expanded = TaskSpec(label: "Echo", command: "echo").expand(TaskContext(root: "/w"))
        let first = try runner.startTask(expanded, root: "/w", nowMs: 0)
        assertRunnerError(.alreadyRunning(first.id), try runner.rerunLast(10))
        assertRunnerError(
            .alreadyRunning(first.id), try runner.startTask(expanded, root: "/w", nowMs: 10))
        _ = runner.apply(.exit(id: first.id, code: 0), nowMs: 20)
        let rerun = try runner.rerunLast(100)
        guard case .some(.exec(let id, let program, _, _, _, _, _)) = rerun else {
            XCTFail("expected rerun Exec")
            return
        }
        XCTAssertNotEqual(id, first.id)
        XCTAssertEqual(program, "echo")
    }

    // core/crates/tasks/src/run.rs::rerun_last_for_plan_replays_stdin
    func testRerunLastForPlanReplaysStdin() throws {
        let exists: (String) -> Bool = { $0 == "/w/inputs/day01.txt" }
        let ctx = RunContext(root: "/w", file: "/w/day01.py", inputMode: .stdin)
        let plan = singleFilePlan(ctx, exists: exists)!
        XCTAssertNotNil(plan.run.stdinFile)
        var runner = TaskRunner()
        assertRunnerError(
            .missingStdin, try runner.startPlan(plan, stdin: nil, nowMs: 0))
        let first = try runner.startPlan(plan, stdin: "puzzle\n", nowMs: 0)
        let id = first.id
        _ = runner.apply(.exit(id: id, code: 0), nowMs: 10)
        let rerun = try runner.rerunLast(100)
        guard case .some(.exec(_, _, _, _, _, let stdin, _)) = rerun else {
            XCTFail("expected rerun with stdin")
            return
        }
        XCTAssertEqual(stdin, "puzzle\n")
    }

    // core/crates/tasks/src/run.rs::plan_stdin_attaches_even_without_stdin_file
    func testPlanStdinAttachesEvenWithoutStdinFile() throws {
        let never: (String) -> Bool = { _ in false }
        let ctx = RunContext(root: "/w", file: "/w/Day15.java", inputMode: .none)
        let plan = singleFilePlan(ctx, exists: never)!
        XCTAssertNil(plan.run.stdinFile)
        var runner = TaskRunner()
        let req = try runner.startPlan(plan, stdin: "1 2 3\n", nowMs: 0)
        if case .exec(_, _, _, _, _, let stdin, _) = req {
            XCTAssertEqual(stdin, "1 2 3\n")
        } else {
            XCTFail("expected Exec with stdin")
        }
        let id = runner.activeId!
        _ = runner.apply(.exit(id: id, code: 0), nowMs: 10)
        let rerun = try runner.rerunLast(100)
        guard case .some(.exec(_, _, _, _, _, let stdin, _)) = rerun else {
            XCTFail("expected rerun with stdin")
            return
        }
        XCTAssertEqual(stdin, "1 2 3\n")

        let ctx2 = RunContext(root: "/w", file: "/w/day01.cpp", inputMode: .none)
        let plan2 = singleFilePlan(ctx2, exists: never)!
        XCTAssertNotNil(plan2.compile)
        XCTAssertNil(plan2.run.stdinFile)
        let compileProgram = plan2.compile!.program
        let runProgram = plan2.run.program
        var runner2 = TaskRunner()
        let req2 = try runner2.startPlan(plan2, stdin: "1 2 3\n", nowMs: 0)
        if case .exec(_, let program, _, _, _, let stdin, _) = req2 {
            XCTAssertEqual(program, compileProgram)
            XCTAssertNil(stdin)
        } else {
            XCTFail("expected compile Exec without stdin")
        }
        var now: UInt64 = 10
        for rerunIter in [false, true] {
            let compileId = runner2.activeId!
            let next = runner2.apply(.exit(id: compileId, code: 0), nowMs: now)
            guard case .next(let runReq) = next else {
                XCTFail("expected run Exec with stdin")
                return
            }
            if case .exec(_, let program, _, _, _, let stdin, _) = runReq {
                XCTAssertEqual(program, runProgram)
                XCTAssertEqual(stdin, "1 2 3\n")
            } else {
                XCTFail("expected run Exec with stdin")
            }
            let runId = runner2.activeId!
            _ = runner2.apply(.exit(id: runId, code: 0), nowMs: now + 10)
            if rerunIter { break }
            now = 100
            let rerunReq = try runner2.rerunLast(now)
            guard case .some(.exec(_, let program, _, _, _, let stdin, _)) = rerunReq else {
                XCTFail("expected rerun compile Exec without stdin")
                return
            }
            XCTAssertEqual(program, compileProgram)
            XCTAssertNil(stdin)
        }
    }

    // core/crates/tasks/src/run.rs::empty_command_and_compile_stdin_rejected
    func testEmptyCommandAndCompileStdinRejected() {
        var runner = TaskRunner()
        let expanded = TaskSpec(label: "Empty", command: "").expand(TaskContext(root: "/w"))
        assertRunnerError(
            .emptyCommand, try runner.startTask(expanded, root: "/w", nowMs: 0))
        var plan = singleFilePlan(
            RunContext(root: "/w", file: "/w/day01.rs"), exists: { _ in false })!
        plan.compile?.stdinFile = "/w/in.txt"
        assertRunnerError(
            .unexpectedStdin, try runner.startPlan(plan, stdin: nil, nowMs: 0))
    }

    // core/crates/tasks/src/run.rs::config_request_carries_timeout_and_cwd
    func testConfigRequestCarriesTimeoutAndCwd() {
        let ctx = RunContext(root: "/w", file: "/w/day01.cpp")
        let plan = singleFilePlan(ctx, exists: { _ in false })!
        let compile = plan.compile!
        let req = execRequestForConfig(4, compile, stdin: nil)
        if case .exec(_, _, _, let cwd, let env, _, let timeoutMs) = req {
            XCTAssertEqual(cwd, "/w")
            XCTAssertTrue(env.isEmpty)
            XCTAssertEqual(timeoutMs, DEFAULT_TIMEOUT_MS)
        } else {
            XCTFail("expected Exec")
        }
        XCTAssertEqual(envEntries([:]).count, 0)
    }
}
