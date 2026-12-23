import Foundation
import XCTest

@testable import KestrelTasks

final class RunConfigTests: XCTestCase {
    private func existsIn(_ paths: [String]) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    // core/crates/tasks/src/run_config.rs::day_number_from_stems_and_dirs
    func testDayNumberFromStemsAndDirs() {
        let cases: [(String, UInt32?)] = [
            ("day01.rs", 1),
            ("Day01.java", 1),
            ("day1.py", 1),
            ("01.swift", 1),
            ("src/day12/main.c", 12),
            ("aoc/day01/Day01.java", 1),
            ("Day15Test.java", 15),
            ("src/test/java/Day15Test.java", 15),
            ("day1test.py", 1),
            ("01Test.java", 1),
            ("DayTest.java", nil),
            ("Fastest.java", nil),
            ("Contest.py", nil),
            ("solution2024.py", nil),
            ("day.rs", nil),
            ("dayx1.rs", nil),
            ("README.md", nil),
            ("input.txt", nil),
        ]
        for (path, want) in cases {
            XCTAssertEqual(dayNumber(path), want, path)
        }
    }

    // core/crates/tasks/src/run_config.rs::input_candidates_prefer_root_inputs_padded
    func testInputCandidatesPreferRootInputsPadded() {
        let got = inputCandidates(root: "/w", file: "/w/src/day01.rs")
        XCTAssertEqual(got[0], "/w/inputs/day01.txt")
        XCTAssertEqual(got[1], "/w/inputs/day1.txt")
        XCTAssertTrue(got.contains("/w/src/day01.txt"))
        XCTAssertTrue(got.contains("/w/src/input.txt"))
        let generic = inputCandidates(root: "/w", file: "/w/sol.py")
        XCTAssertEqual(generic, ["/w/input.txt"])
    }

    // core/crates/tasks/src/run_config.rs::day_paths_use_the_aoc_layout
    func testDayPathsUseTheAocLayout() {
        var p = dayPaths(root: "/w", day: 15)
        XCTAssertEqual(p.source, "/w/src/main/java/Day15.java")
        XCTAssertEqual(p.input, "/w/inputs/day15.txt")
        p = dayPaths(root: "/w", day: 1)
        XCTAssertEqual(p.source, "/w/src/main/java/Day01.java")
        XCTAssertEqual(p.input, "/w/inputs/day01.txt")
        p = dayPaths(root: "", day: 9)
        XCTAssertEqual(p.source, "src/main/java/Day09.java")
        XCTAssertEqual(p.input, "inputs/day09.txt")
        let wide = dayPaths(root: "/w", day: 100)
        XCTAssertEqual(wide.source, "/w/src/main/java/Day100.java")
        let exists = existsIn(["/w/inputs/day100.txt"])
        XCTAssertEqual(resolveInput(root: "/w", file: wide.source, exists: exists), wide.input)
        XCTAssertEqual(dayNumber(wide.source), 100)
    }

    // core/crates/tasks/src/run_config.rs::java_day_template_matches_its_file_and_layout
    func testJavaDayTemplateMatchesItsFileAndLayout() {
        for day: UInt32 in [1, 9, 15, 25, 100] {
            let template = javaDayTemplate(day: day)
            let source = dayPaths(root: "/w", day: day).source
            let stem = pathFileStem(source)!
            XCTAssertTrue(
                template.contains("public final class \(stem) {"), "day \(day):\n\(template)")
            let inputName = "day\(day < 10 ? "0\(day)" : "\(day)").txt"
            XCTAssertTrue(template.contains("\"inputs/\(inputName)\""), "day \(day):\n\(template)")
            XCTAssertTrue(template.contains("part1(data)"), "day \(day):\n\(template)")
            XCTAssertTrue(template.contains("part2(data)"), "day \(day):\n\(template)")
            XCTAssertTrue(template.hasSuffix("}\n"), "day \(day):\n\(template)")
        }
        let expected =
            [
                "import java.io.IOException;",
                "import java.nio.file.Files;",
                "import java.nio.file.Path;",
                "",
                "public final class Day15 {",
                "    public static void main(String[] args) throws IOException {",
                "        Path input = args.length > 0 ? Path.of(args[0]) : Path.of(\"inputs/day15.txt\");",
                "        String data = Files.readString(input);",
                "        System.out.println(\"part 1: \" + part1(data));",
                "        System.out.println(\"part 2: \" + part2(data));",
                "    }",
                "",
                "    static long part1(String data) {",
                "        // TODO: solve part 1.",
                "        return 0;",
                "    }",
                "",
                "    static long part2(String data) {",
                "        // TODO: solve part 2.",
                "        return 0;",
                "    }",
                "}",
            ].joined(separator: "\n") + "\n"
        XCTAssertEqual(javaDayTemplate(day: 15), expected)
    }

    // core/crates/tasks/src/run_config.rs::resolve_input_picks_first_existing
    func testResolveInputPicksFirstExisting() {
        let exists = existsIn(["/w/src/input.txt", "/w/inputs/day01.txt"])
        XCTAssertEqual(
            resolveInput(root: "/w", file: "/w/src/day01.rs", exists: exists),
            "/w/inputs/day01.txt")
        let none = existsIn([])
        XCTAssertNil(resolveInput(root: "/w", file: "/w/src/day01.rs", exists: none))
    }

    // core/crates/tasks/src/run_config.rs::compiled_output_keeps_extension_to_avoid_collisions
    func testCompiledOutputKeepsExtensionToAvoidCollisions() {
        XCTAssertEqual(compiledOutputPath("/w/day01.cpp"), "/w/day01.cpp.kestrel-run")
        XCTAssertNotEqual(compiledOutputPath("/w/day01.cpp"), compiledOutputPath("/w/day01.rs"))
    }

    // core/crates/tasks/src/run_config.rs::single_file_defaults_per_language
    func testSingleFileDefaultsPerLanguage() {
        let never: (String) -> Bool = { _ in false }
        let cases: [(String, String?, String?)] = [
            ("day01.swift", nil, "swift"),
            ("day01.rs", "rustc", nil),
            ("day01.cpp", "c++", nil),
            ("day01.c", "cc", nil),
            ("day01.py", nil, "python3"),
            ("day01.ts", nil, "bun"),
            ("Day01.java", nil, "java"),
            ("day01.blood", nil, nil),
            ("notes.txt", nil, nil),
        ]
        for (file, compile, run) in cases {
            let ctx = RunContext(root: "/w", file: "/w/\(file)")
            let maybePlan = singleFilePlan(ctx, exists: never)
            if maybePlan == nil {
                XCTAssertNil(compile, "\(file): expected a plan")
                XCTAssertNil(run, "\(file): expected a plan")
                continue
            }
            let plan = maybePlan!
            if let want = compile {
                XCTAssertEqual(plan.compile?.program, want, "\(file) compile")
                let wantRun = run ?? "/w/"
                XCTAssertTrue(
                    plan.run.program.contains(wantRun) || run == nil,
                    "\(file) run program \(plan.run.program)")
                XCTAssertNil(plan.compile?.stdinFile, file)
            } else {
                XCTAssertNil(plan.compile, "\(file) must not compile")
                XCTAssertEqual(plan.run.program, run!, file)
            }
        }
    }

    // core/crates/tasks/src/run_config.rs::input_modes_attach_to_run_step_only
    func testInputModesAttachToRunStepOnly() {
        let exists = existsIn(["/w/inputs/day01.txt"])
        var ctx = RunContext(root: "/w", file: "/w/day01.py")
        var plan = singleFilePlan(ctx, exists: exists)!
        XCTAssertEqual(plan.run.stdinFile, "/w/inputs/day01.txt")

        ctx.inputMode = .arg
        plan = singleFilePlan(ctx, exists: exists)!
        XCTAssertNil(plan.run.stdinFile)
        XCTAssertEqual(plan.run.args.last, "/w/inputs/day01.txt")

        ctx.inputMode = .none
        plan = singleFilePlan(ctx, exists: exists)!
        XCTAssertNil(plan.run.stdinFile)
        XCTAssertFalse(plan.run.args.contains { $0.contains("day01.txt") })

        ctx = RunContext(root: "/w", file: "/w/day01.py", inputOverride: "/elsewhere/sample.txt")
        plan = singleFilePlan(ctx, exists: exists)!
        XCTAssertEqual(plan.run.stdinFile, "/elsewhere/sample.txt")

        plan = singleFilePlan(RunContext(root: "/w", file: "/w/day01.py"), exists: { _ in false })!
        XCTAssertNil(plan.run.stdinFile)
    }

    // core/crates/tasks/src/run_config.rs::gradle_project_plan_uses_day_and_root_cwd
    func testGradleProjectPlanUsesDayAndRootCwd() {
        let exists = existsIn(["/w/gradlew", "/w/build.gradle.kts"])
        let plan = projectPlan(
            root: "/w", file: "/w/src/main/java/aoc/day01/Day01.java", exists: exists)!
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run", "-Pday=1"])
        XCTAssertEqual(plan.run.cwd, "/w")
        XCTAssertNil(plan.run.stdinFile)
        XCTAssertNil(projectPlan(root: "/w", file: "/w/day01.py", exists: exists))
    }

    // core/crates/tasks/src/run_config.rs::gradle_project_plan_without_day_still_uses_gradle
    func testGradleProjectPlanWithoutDayStillUsesGradle() {
        let exists = existsIn(["/w/gradlew", "/w/build.gradle"])
        let plan = projectPlan(
            root: "/w", file: "/w/src/main/java/Solution.java", exists: exists)!
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run"])
        XCTAssertEqual(plan.run.label, "Gradle: Run")
        XCTAssertEqual(plan.run.cwd, "/w")

        let plan2 = projectPlan(root: "/w", file: nil, exists: exists)!
        XCTAssertEqual(plan2.run.args, ["run"])

        let never: (String) -> Bool = { _ in false }
        XCTAssertNil(projectPlan(root: "/w", file: "/w/Solution.java", exists: never))
    }

    // core/crates/tasks/src/run_config.rs::gradle_plan_accepts_any_single_marker
    func testGradlePlanAcceptsAnySingleMarker() {
        for marker in ["gradlew", "build.gradle", "build.gradle.kts"] {
            let exists = existsIn(["/w/\(marker)"])
            let plan = projectPlan(
                root: "/w", file: "/w/src/main/java/Day15.java", exists: exists)
            XCTAssertNotNil(plan, "single marker \(marker) must plan Gradle")
            XCTAssertEqual(plan?.run.program, "./gradlew", marker)
            XCTAssertEqual(plan?.run.args, ["run", "-Pday=15"], marker)
        }
        let exists = existsIn(["/w/gradlew"])
        XCTAssertNil(projectPlan(root: "/w", file: "/w/day01.py", exists: exists))
    }

    // core/crates/tasks/src/run_config.rs::gradle_plan_for_active_puzzle_input
    func testGradlePlanForActivePuzzleInput() {
        let exists = existsIn(["/w/build.gradle"])
        let plan = projectPlan(root: "/w", file: "/w/inputs/day15.txt", exists: exists)!
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run", "-Pday=15"])
        XCTAssertNil(plan.run.stdinFile)

        XCTAssertNil(projectPlan(root: "/w", file: "/w/day15.txt", exists: exists))
        XCTAssertNil(projectPlan(root: "/w", file: "/w/inputs/input.txt", exists: exists))
        let never: (String) -> Bool = { _ in false }
        XCTAssertNil(projectPlan(root: "/w", file: "/w/inputs/day15.txt", exists: never))
    }

    // core/crates/tasks/src/run_config.rs::gradle_plan_for_flat_test_file_keeps_its_day
    func testGradlePlanForFlatTestFileKeepsItsDay() {
        let exists = existsIn(["/w/gradlew", "/w/build.gradle", "/w/inputs/day15.txt"])
        let plan = projectPlan(root: "/w", file: "/w/src/test/java/Day15Test.java", exists: exists)!
        XCTAssertEqual(plan.run.args, ["run", "-Pday=15"])
        let ctx = RunContext(root: "/w", file: "/w/src/test/java/Day15Test.java")
        XCTAssertEqual(
            resolveInput(root: ctx.root, file: ctx.file, exists: exists), "/w/inputs/day15.txt")
    }

    // core/crates/tasks/src/run_config.rs::run_plan_falls_back_to_single_file
    func testRunPlanFallsBackToSingleFile() {
        let never: (String) -> Bool = { _ in false }
        let ctx = RunContext(root: "/w", file: "/w/loose/day02.py")
        let plan = runPlan(ctx, exists: never)!
        XCTAssertEqual(plan.run.program, "python3")
    }

    // core/crates/tasks/src/run_config.rs::from_task_spec_substitutes_and_attaches_input
    func testFromTaskSpecSubstitutesAndAttachesInput() {
        let exists = existsIn(["/w/inputs/day01.txt"])
        let spec = TaskSpec(label: "Mine", command: "python3", args: ["$FILE"])
        let ctx = RunContext(root: "/w", file: "/w/day01.py", line: 7)
        let run = fromTaskSpec(spec, ctx, exists: exists)
        XCTAssertEqual(run.args, ["/w/day01.py"])
        XCTAssertEqual(run.stdinFile, "/w/inputs/day01.txt")
        XCTAssertEqual(run.timeoutMs, DEFAULT_TIMEOUT_MS)
    }

    // core/crates/tasks/src/run_config.rs::from_task_spec_applies_cwd_and_env
    func testFromTaskSpecAppliesCwdAndEnv() {
        let never: (String) -> Bool = { _ in false }
        let spec = TaskSpec(
            label: "Mine",
            command: "python3",
            args: ["$FILE"],
            cwd: "$ROOT/sub",
            env: ["INPUT": "$FILE", "PLAIN": "x"]
        )
        let ctx = RunContext(root: "/w", file: "/w/day01.py")
        let run = fromTaskSpec(spec, ctx, exists: never)
        XCTAssertEqual(run.cwd, "/w/sub")
        XCTAssertEqual(run.env["INPUT"], "/w/day01.py")
        XCTAssertEqual(run.env["PLAIN"], "x")
    }

    // core/crates/tasks/src/run_config.rs::serde_round_trip
    func testSerdeRoundTrip() throws {
        let ctx = RunContext(root: "/w", file: "/w/day01.rs")
        let plan = singleFilePlan(ctx, exists: { _ in false })!
        let data = try JSONEncoder().encode(plan)
        let back = try JSONDecoder().decode(RunPlan.self, from: data)
        XCTAssertEqual(back, plan)
    }
}
