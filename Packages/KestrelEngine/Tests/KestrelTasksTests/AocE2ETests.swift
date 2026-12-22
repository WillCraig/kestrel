// Tasks-domain portions of core/crates/tasks/tests/aoc_e2e.rs.
// The Rust file also drives Vim/editor/LSP/capi/Terminal/FinderIndex; those
// cross-module slices live outside KestrelTasks' test target and are flagged
// as gaps in the port report.
import XCTest
import Foundation
import KestrelRemoteProto
@testable import KestrelTasks

final class AocE2ETests: XCTestCase {
    private final class Fixture {
        let root: String
        init() {
            root = NSTemporaryDirectory() + "/kestrel-aoc-e2e-\(UUID().uuidString)"
            write("build.gradle.kts", "plugins {}\n")
            write("settings.gradle.kts", "rootProject.name = \"aoc\"\n")
            write("gradlew", "#!/bin/sh\nexec gradle \"$@\"\n")
            write("src/main/java/aoc/day01/Day01.java", "class Day01 {}\n")
            write("src/test/java/aoc/day01/Day01Test.java", "class Day01Test {}\n")
            write("inputs/day01.txt", "42\n17\n")
            write("nested/pyproject.toml", "")
        }
        deinit {
            try? FileManager.default.removeItem(atPath: root)
        }
        func write(_ rel: String, _ contents: String) {
            let path = root + "/" + rel
            let dir = (path as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: path, contents: Data(contents.utf8))
        }
    }

    private func replay(
        _ runner: inout TaskRunner, id: UInt64, stdout: String, stderr: String,
        exitCode: Int32, now: inout UInt64
    ) throws -> RunSummary {
        let scalars = Array(stdout.unicodeScalars)
        let mid = scalars.count / 2
        var a = ""
        a.unicodeScalars.append(contentsOf: scalars[..<mid])
        var b = ""
        b.unicodeScalars.append(contentsOf: scalars[mid...])
        for chunk in [a, b] where !chunk.isEmpty {
            now += 1
            XCTAssertEqual(
                runner.apply(.output(id: id, stream: .stdout, data: chunk), nowMs: now), .consumed)
        }
        if !stderr.isEmpty {
            now += 1
            XCTAssertEqual(
                runner.apply(.output(id: id, stream: .stderr, data: stderr), nowMs: now), .consumed)
        }
        now += 1
        guard case .finished(let summary) = runner.apply(.exit(id: id, code: exitCode), nowMs: now)
        else {
            throw NSError(domain: "aoc", code: 1, userInfo: [NSLocalizedDescriptionKey: "expected Finished"])
        }
        return summary
    }

    private func startGradleTest(
        _ runner: inout TaskRunner, fixture: Fixture, now: UInt64, mainRel: String
    ) throws -> UInt64 {
        let spec = defaultTasksFor(.gradle).first { $0.group == .test }!
        let ctx = TaskContext(root: fixture.root).withFile(mainRel)
        let expanded = spec.expand(ctx)
        let request = try runner.startTask(expanded, root: fixture.root, nowMs: now)
        guard case .exec(let id, let program, let args, _, _, _, _) = request else {
            XCTFail("exec request")
            return 0
        }
        XCTAssertEqual(program, "./gradlew")
        XCTAssertEqual(args, ["test"])
        return id
    }

    private func compileFailureOutput(root: String) -> String {
        let mainRel = "src/main/java/aoc/day01/Day01.java"
        return "> Task :compileJava FAILED\n"
            + "\(root)/\(mainRel):21: error: ';' expected\n"
            + "        return totl\n"
            + "                   ^\n"
            + "\(root)/\(mainRel):6: warning: [deprecation] Day01 is deprecated\n"
            + "1 error\n"
            + "1 warning\n\n"
            + "FAILURE: Build failed with an exception.\n\n"
            + "* What went wrong:\n"
            + "Execution failed for task ':compileJava'.\n"
            + "> Compilation failed; see the compiler error output for details.\n\n"
            + "* Try:\n"
            + "> Run with --stacktrace option to get the stack trace.\n\n"
            + "BUILD FAILED in 1s\n"
    }

    private func junitFailureOutput(root: String) -> String {
        return "> Task :test\n"
            + "Day01Test > part1() FAILED\n"
            + "    org.opentest4j.AssertionFailedError: expected: <41> but was: <42>\n"
            + "        at org.junit.jupiter.api.AssertionUtils.fail(AssertionUtils.java:55)\n"
            + "        at org.junit.jupiter.api.Assertions.fail(Assertions.java:112)\n"
            + "        at aoc.day01.Day01Test.part1(Day01Test.java:10)\n\n"
            + "1 test completed, 1 failed\n\n"
            + "> Task :test FAILED\n"
            + "FAILURE: Build failed with an exception.\n\n"
            + "* What went wrong:\n"
            + "Execution failed for task ':test'.\n"
            + "> There were failing tests. See the report at: file://\(root)/build/reports/tests/test/index.html\n\n"
            + "* Try:\n"
            + "> Run with --stacktrace option to get the stack trace.\n\n"
            + "BUILD FAILED in 2s\n"
    }

    private let successOutput = "> Task :compileJava\n"
        + "> Task :processResources NO-SOURCE\n"
        + "> Task :classes\n"
        + "> Task :compileTestJava\n"
        + "> Task :test\n\n"
        + "BUILD SUCCESSFUL in 2s\n"
        + "5 actionable tasks: 5 executed\n"

    private let appCrashOutput = "> Task :run FAILED\n"
        + "Exception in thread \"main\" java.lang.NullPointerException: Cannot invoke \"String.trim()\" because \"data\" is null\n"
        + "\tat aoc.day01.Day01.solve(Day01.java:16)\n"
        + "\tat aoc.day01.Day01.main(Day01.java:12)\n\n"
        + "FAILURE: Build failed with an exception.\n\n"
        + "* What went wrong:\n"
        + "Execution failed for task ':run'.\n"
        + "> Process 'command '/opt/jdk/bin/java'' finished with non-zero exit value 1\n\n"
        + "* Try:\n"
        + "> Run with --stacktrace option to get the stack trace.\n\n"
        + "BUILD FAILED in 1s\n"

    // core/crates/tasks/tests/aoc_e2e.rs::open_folder_scan_find_and_detect_gradle
    // (tasks slice: project detection + default Gradle task set)
    func testOpenFolderDetectGradleAndDefaults() {
        let fixture = Fixture()
        XCTAssertEqual(detectInDir(fixture.root), [.gradle])
        let tasks = defaultTasksFor(.gradle)
        let byGroup: (TaskGroup) -> TaskSpec = { group in
            tasks.first { $0.group == group }!
        }
        XCTAssertEqual(byGroup(.build).command, "./gradlew")
        XCTAssertEqual(byGroup(.build).args, ["build"])
        XCTAssertEqual(byGroup(.run).args, ["run"])
        XCTAssertEqual(byGroup(.test).args, ["test"])
    }

    // core/crates/tasks/tests/aoc_e2e.rs::aoc_loop_compile_fail_fix_junit_fail_fix_green
    // (tasks slice: debounce-gated runs, problem matching, Gradle run plan)
    func testAocLoopTasksJourney() throws {
        let fixture = Fixture()
        let mainRel = "src/main/java/aoc/day01/Day01.java"
        var runner = TaskRunner()
        var now: UInt64 = 1_000
        var onSave = RunOnSave(debounceMs: DEFAULT_DEBOUNCE_MS)

        XCTAssertEqual(onSave.onSaved(now, relevant: true), .schedule(now + DEFAULT_DEBOUNCE_MS))
        XCTAssertNil(onSave.poll(now + DEFAULT_DEBOUNCE_MS - 1))
        XCTAssertNotNil(onSave.poll(now + DEFAULT_DEBOUNCE_MS))
        let id = try startGradleTest(&runner, fixture: fixture, now: now, mainRel: mainRel)
        let summary = try replay(
            &runner, id: id, stdout: compileFailureOutput(root: fixture.root), stderr: "",
            exitCode: 1, now: &now)
        XCTAssertEqual(summary.exitCode(), 1)
        XCTAssertNil(onSave.onRunFinished(now))
        XCTAssertEqual(summary.problems.count, 3, "\(summary.problems)")
        let block = summary.problems.first { $0.code == ":compileJava" }
        XCTAssertNotNil(block)
        XCTAssertFalse(block?.hasLocation ?? true)
        let located = summary.problems.filter { $0.file != nil }
        XCTAssertEqual(located.count, 2)

        XCTAssertEqual(onSave.onSaved(now, relevant: true), .schedule(now + DEFAULT_DEBOUNCE_MS))
        XCTAssertNotNil(onSave.poll(now + DEFAULT_DEBOUNCE_MS))
        let id2 = try startGradleTest(&runner, fixture: fixture, now: now, mainRel: mainRel)
        let junitSummary = try replay(
            &runner, id: id2, stdout: junitFailureOutput(root: fixture.root), stderr: "",
            exitCode: 1, now: &now)
        XCTAssertEqual(junitSummary.exitCode(), 1)
        XCTAssertEqual(junitSummary.problems.count, 2, "\(junitSummary.problems)")
        let anchored = junitSummary.problems.first { $0.file == "Day01Test.java" }
        XCTAssertEqual(anchored?.line, 10)
        XCTAssertEqual(anchored?.code, "org.opentest4j.AssertionFailedError")
        XCTAssertEqual(junitSummary.problems.first { $0.code == ":test" }?.hasLocation, false)
        XCTAssertNil(onSave.onRunFinished(now))

        XCTAssertEqual(onSave.onSaved(now, relevant: true), .schedule(now + DEFAULT_DEBOUNCE_MS))
        XCTAssertNotNil(onSave.poll(now + DEFAULT_DEBOUNCE_MS))
        let id3 = try startGradleTest(&runner, fixture: fixture, now: now, mainRel: mainRel)
        let green = try replay(
            &runner, id: id3, stdout: successOutput, stderr: "", exitCode: 0, now: &now)
        XCTAssertEqual(green.exitCode(), 0)
        XCTAssertTrue(green.problems.isEmpty, "\(green.problems)")
        XCTAssertNil(onSave.onRunFinished(now))

        let exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
        let ctx = RunContext(root: fixture.root, file: fixture.root + "/" + mainRel)
        let plan = runPlan(ctx, exists: exists)!
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run", "-Pday=1"])
        XCTAssertEqual(plan.run.cwd, fixture.root)
        let req = try runner.startPlan(plan, stdin: nil, nowMs: now)
        guard case .exec(let planId, let program, let args, _, _, _, _) = req else {
            XCTFail("exec request")
            return
        }
        XCTAssertEqual(program, "./gradlew")
        XCTAssertEqual(args, ["run", "-Pday=1"])
        let runSummary = try replay(
            &runner, id: planId, stdout: appCrashOutput, stderr: "", exitCode: 1, now: &now)
        XCTAssertEqual(runSummary.outcome, .exited(1))
        XCTAssertEqual(runSummary.problems.count, 2, "\(runSummary.problems)")
        XCTAssertEqual(runSummary.problems[0].file, "Day01.java")
        XCTAssertEqual(runSummary.problems[0].line, 16)
        XCTAssertEqual(runSummary.problems[1].code, ":run")
    }

    // core/crates/tasks/tests/aoc_e2e.rs::kotlin_dsl_error_maps_to_build_script
    // (tasks slice: Build task expansion + matcher anchors the Kotlin DSL error)
    func testKotlinDSLErrorMapsToBuildScript() throws {
        let fixture = Fixture()
        var runner = TaskRunner()
        var now: UInt64 = 5_000
        let spec = defaultTasksFor(.gradle).first { $0.group == .build }!
        let expanded = spec.expand(TaskContext(root: fixture.root))
        let request = try runner.startTask(expanded, root: fixture.root, nowMs: now)
        guard case .exec(let id, _, _, _, _, _, _) = request else {
            XCTFail("exec request")
            return
        }
        let stderr = "e: file://\(fixture.root)/build.gradle.kts:12:5: Unresolved reference: repositories\n"
        let summary = try replay(
            &runner, id: id, stdout: "", stderr: stderr, exitCode: 1, now: &now)
        XCTAssertEqual(summary.exitCode(), 1)
        XCTAssertEqual(summary.problems.count, 1, "\(summary.problems)")
        let p = summary.problems[0]
        XCTAssertEqual(p.file, fixture.root + "/build.gradle.kts")
        XCTAssertEqual(p.line, 12)
        XCTAssertEqual(p.col, 5)
        XCTAssertTrue(p.message.contains("Unresolved reference"))
    }
}
