import XCTest

@testable import Kestrel

/// Issue #31: run configuration for the current file — the Swift
/// mirror of kestrel-core's `run_config` (Gradle day plan,
/// puzzle-input candidates, single-file plans) and the problem
/// file resolver that makes "jump to the line" work for Java
/// stack frames.
final class RunConfigTests: XCTestCase {

    private func existsIn(_ paths: [String]) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    // MARK: - Day numbers

    func testDayNumberFromStemsAndDirs() {
        let cases: [(String, Int?)] = [
            ("day01.rs", 1),
            ("Day01.java", 1),
            ("day1.py", 1),
            ("01.swift", 1),
            ("src/day12/main.c", 12),
            ("aoc/day01/Day01.java", 1),
            ("solution2024.py", nil),
            ("day.rs", nil),
            ("dayx1.rs", nil),
            ("README.md", nil),
            ("input.txt", nil),
            ("/w/src/main/java/aoc/day09/Day09.java", 9),
        ]
        for (path, want) in cases {
            XCTAssertEqual(dayNumber(forPath: path), want, path)
        }
    }

    // MARK: - Puzzle input candidates

    func testInputCandidatesPreferRootInputsPadded() {
        let got = inputCandidates(root: "/w", file: "/w/src/day01.rs")
        XCTAssertEqual(got, [
            "/w/inputs/day01.txt",
            "/w/inputs/day1.txt",
            "/w/src/day01.txt",
            "/w/src/input.txt",
            "/w/src/inputs/day01.txt",
        ])
        // No day number: only the generic candidate survives.
        XCTAssertEqual(
            inputCandidates(root: "/w", file: "/w/sol.py"), ["/w/input.txt"])
    }

    func testResolveInputPicksFirstExisting() {
        let exists = existsIn(["/w/src/input.txt", "/w/inputs/day01.txt"])
        XCTAssertEqual(
            resolveInput(root: "/w", file: "/w/src/day01.rs", exists: exists),
            "/w/inputs/day01.txt")
        XCTAssertNil(
            resolveInput(root: "/w", file: "/w/src/day01.rs", exists: existsIn([])))
    }

    func testCompiledOutputKeepsExtension() {
        XCTAssertEqual(
            compiledOutputPath(forFile: "/w/day01.cpp"), "/w/day01.cpp.kestrel-run")
        XCTAssertNotEqual(
            compiledOutputPath(forFile: "/w/day01.cpp"),
            compiledOutputPath(forFile: "/w/day01.rs"))
    }

    // MARK: - Single-file plans

    func testSingleFileDefaultsPerLanguage() {
        let never = existsIn([])
        func plan(_ file: String) -> RunPlanConfig {
            let context = DayRunContext(root: "/w", file: "/w/\(file)")
            return singleFilePlan(context: context, exists: never)!
        }

        let java = plan("Day01.java")
        XCTAssertNil(java.compile)
        XCTAssertEqual(java.run.program, "java")
        XCTAssertEqual(java.run.args, ["/w/Day01.java"])
        XCTAssertEqual(java.run.label, "Java: Run Day01.java")

        let swift = plan("day01.swift")
        XCTAssertNil(swift.compile)
        XCTAssertEqual(swift.run.program, "swift")

        let python = plan("day01.py")
        XCTAssertNil(python.compile)
        XCTAssertEqual(python.run.program, "python3")
        XCTAssertEqual(python.run.args, ["-u", "/w/day01.py"])

        let typeScript = plan("day01.ts")
        XCTAssertEqual(typeScript.run.program, "bun")
        XCTAssertEqual(typeScript.run.args, ["run", "/w/day01.ts"])

        let rust = plan("day01.rs")
        XCTAssertEqual(rust.compile?.program, "rustc")
        XCTAssertEqual(
            rust.compile?.args, ["-O", "/w/day01.rs", "-o", "/w/day01.rs.kestrel-run"])
        XCTAssertEqual(rust.run.program, "/w/day01.rs.kestrel-run")
        XCTAssertNil(rust.compile?.stdinFile)

        let cpp = plan("day01.cpp")
        XCTAssertEqual(cpp.compile?.program, "c++")
        XCTAssertEqual(
            cpp.compile?.args,
            ["-O2", "-std=c++20", "/w/day01.cpp", "-o", "/w/day01.cpp.kestrel-run"])

        let c = plan("day01.c")
        XCTAssertEqual(c.compile?.program, "cc")

        let blood = singleFilePlan(
            context: DayRunContext(root: "/w", file: "/w/day01.blood"), exists: never)
        XCTAssertNil(blood)
        let notes = singleFilePlan(
            context: DayRunContext(root: "/w", file: "/w/notes.txt"), exists: never)
        XCTAssertNil(notes)
    }

    func testInputModesAttachToRunStepOnly() {
        let exists = existsIn(["/w/inputs/day01.txt"])
        func pythonPlan(_ context: DayRunContext) -> RunPlanConfig {
            singleFilePlan(context: context, exists: exists)!
        }

        // Stdin (default): the input becomes the run step's stdin.
        let stdinPlan = pythonPlan(DayRunContext(root: "/w", file: "/w/day01.py"))
        XCTAssertEqual(stdinPlan.run.stdinFile, "/w/inputs/day01.txt")

        // Arg: the input path is appended to the run args.
        let argPlan = pythonPlan(
            DayRunContext(root: "/w", file: "/w/day01.py", inputMode: .arg))
        XCTAssertNil(argPlan.run.stdinFile)
        XCTAssertEqual(argPlan.run.args.last, "/w/inputs/day01.txt")

        // None: the program locates its input itself.
        let nonePlan = pythonPlan(
            DayRunContext(root: "/w", file: "/w/day01.py", inputMode: .none))
        XCTAssertNil(nonePlan.run.stdinFile)
        XCTAssertFalse(nonePlan.run.args.contains { $0.contains("day01.txt") })

        // Explicit override wins over candidates.
        let overridePlan = pythonPlan(DayRunContext(
            root: "/w", file: "/w/day01.py",
            inputOverride: "/elsewhere/sample.txt"))
        XCTAssertEqual(overridePlan.run.stdinFile, "/elsewhere/sample.txt")

        // Missing input: run bare instead of inventing a path.
        let bare = singleFilePlan(
            context: DayRunContext(root: "/w", file: "/w/day01.py"),
            exists: existsIn([]))!
        XCTAssertNil(bare.run.stdinFile)
    }

    // MARK: - Project plans (Gradle day task)

    func testGradleProjectPlanUsesDayAndRootCwd() {
        let exists = existsIn(["/w/gradlew", "/w/build.gradle.kts"])
        let plan = projectPlan(
            root: "/w",
            file: "/w/src/main/java/aoc/day01/Day01.java",
            exists: exists)!
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run", "-Pday=1"])
        XCTAssertEqual(plan.run.cwd, "/w")
        XCTAssertEqual(plan.run.label, "Gradle: Run day1")
        XCTAssertEqual(plan.run.timeoutMs, defaultRunTimeoutMs)
        XCTAssertNil(
            plan.run.stdinFile, "Gradle program reads inputs/ itself")

        // Incompatible file (Python in a Gradle folder): no plan.
        XCTAssertNil(projectPlan(root: "/w", file: "/w/day01.py", exists: exists))
    }

    func testGradleProjectPlanWithoutDayStillUsesGradle() {
        // A day-less Java file in a Gradle root (the conventional
        // `Solution.java` entry point) must not fall back to the JDK
        // single-file launcher.
        let exists = existsIn(["/w/gradlew", "/w/build.gradle"])
        let plan = projectPlan(
            root: "/w", file: "/w/src/main/java/Solution.java", exists: exists)!
        XCTAssertEqual(plan.run.program, "./gradlew")
        XCTAssertEqual(plan.run.args, ["run"])
        XCTAssertEqual(plan.run.label, "Gradle: Run")
        XCTAssertEqual(plan.run.cwd, "/w")

        // No file at all (run-the-project entry point) also plans Gradle.
        let noFile = projectPlan(root: "/w", file: nil, exists: exists)!
        XCTAssertEqual(noFile.run.args, ["run"])

        // Markerless folder: still no plan (single-file fallback owns it).
        XCTAssertNil(projectPlan(
            root: "/w", file: "/w/Solution.java", exists: existsIn([])))
    }

    func testCargoAndSwiftProjectPlans() {
        let rustPlan = projectPlan(
            root: "/w", file: "/w/src/main.rs",
            exists: existsIn(["/w/Cargo.toml"]))!
        XCTAssertEqual(rustPlan.run.program, "cargo")
        XCTAssertEqual(rustPlan.run.args, ["run"])
        XCTAssertEqual(rustPlan.run.label, "Rust: Run (cargo)")

        let swiftPlan = projectPlan(
            root: "/w", file: "/w/main.swift",
            exists: existsIn(["/w/Package.swift"]))!
        XCTAssertEqual(swiftPlan.run.program, "swift")
        XCTAssertEqual(swiftPlan.run.label, "Swift: Run (package)")
    }

    func testRunPlanFallsBackToSingleFile() {
        let plan = runPlan(
            context: DayRunContext(root: "/w", file: "/w/loose/day02.py"),
            exists: existsIn([]))!
        XCTAssertEqual(plan.run.program, "python3")
        XCTAssertEqual(plan.run.args, ["-u", "/w/loose/day02.py"])
    }

    // MARK: - Plan → executable tasks

    func testExpandedTasksAdaptLocalPathsToRemoteRoot() {
        let exists = existsIn(["/w/gradlew", "/w/build.gradle", "/w/inputs/day01.txt"])
        let gradle = projectPlan(
            root: "/w", file: "/w/src/main/java/aoc/day01/Day01.java",
            exists: exists)!
        let gradleTasks = expandedTasks(
            for: gradle, root: "/w", file: "/w/src/main/java/aoc/day01/Day01.java",
            readStdinFile: { _ in "must not be read" })
        XCTAssertEqual(gradleTasks.count, 1)
        XCTAssertNil(gradleTasks[0].cwd, "plan root becomes the runner's remote root")
        XCTAssertNil(gradleTasks[0].stdin, "Gradle reads inputs/ itself")
        XCTAssertNil(gradleTasks[0].stdinFile)
        XCTAssertEqual(gradleTasks[0].args, ["run", "-Pday=1"])
        XCTAssertEqual(gradleTasks[0].timeoutMs, defaultRunTimeoutMs)

        // Single-file Python: file arg goes workspace-relative, the
        // input is read locally and inlined as stdin.
        let python = singleFilePlan(
            context: DayRunContext(root: "/w", file: "/w/day01.py"),
            exists: exists)!
        let pythonTasks = expandedTasks(
            for: python, root: "/w", file: "/w/day01.py",
            readStdinFile: { path in path == "/w/inputs/day01.txt" ? "7\n8\n" : nil })
        XCTAssertEqual(pythonTasks.count, 1)
        XCTAssertEqual(pythonTasks[0].args, ["-u", "day01.py"])
        XCTAssertEqual(pythonTasks[0].stdin, "7\n8\n")
        XCTAssertEqual(pythonTasks[0].stdinFile, "/w/inputs/day01.txt")
        XCTAssertEqual(pythonTasks[0].group, .run)

        // Compiled language: two steps, build group then run group,
        // stdin only on the run step.
        let rust = singleFilePlan(
            context: DayRunContext(root: "/w", file: "/w/day01.rs"),
            exists: existsIn(["/w/inputs/day01.txt"]))!
        let rustTasks = expandedTasks(
            for: rust, root: "/w", file: "/w/day01.rs",
            readStdinFile: { _ in "input\n" })
        XCTAssertEqual(rustTasks.map(\.group), [.build, .run])
        XCTAssertNil(rustTasks[0].stdin)
        XCTAssertEqual(rustTasks[1].stdin, "input\n")
        XCTAssertEqual(rustTasks[1].command, "day01.rs.kestrel-run")

        let bareTasks = expandedTasks(
            for: rust, root: "/w", file: "/w/day01.rs",
            readStdinFile: { _ in nil })
        XCTAssertNil(bareTasks[1].stdin, "unreadable input runs bare")
    }

    // MARK: - Problem file resolution

    private func makeResolverWorkspace() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("KestrelResolverTests-\(UUID().uuidString)")
        let files = [
            "src/main/java/aoc/Day01.java",
            "src/main/java/aoc/Day02.java",
            "src/test/java/aoc/Day01Test.java",
            "Day01.java", // decoy at the root
            "build/Day01.java", // decoy in skipped build output
        ]
        for relative in files {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try "// fixture\n".write(to: url, atomically: true, encoding: .utf8)
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    func testResolveProblemFileDirectAndBareJavaNames() throws {
        let root = try makeResolverWorkspace()

        // Workspace-relative paths resolve directly.
        XCTAssertEqual(
            resolveProblemFile("src/main/java/aoc/Day02.java", workspaceRoot: root),
            root.appendingPathComponent("src/main/java/aoc/Day02.java"))

        // Bare stack-frame files search by basename, preferring
        // src/main/java over the root decoy (and never build/).
        XCTAssertEqual(
            resolveProblemFile("Day01.java", workspaceRoot: root),
            root.appendingPathComponent("src/main/java/aoc/Day01.java"))
        XCTAssertEqual(
            resolveProblemFile("Day01Test.java", workspaceRoot: root),
            root.appendingPathComponent("src/test/java/aoc/Day01Test.java"))

        XCTAssertNil(resolveProblemFile("Nope.java", workspaceRoot: root))
        XCTAssertNil(resolveProblemFile("Day01.java", workspaceRoot: nil))
    }

    func testResolveProblemFileAbsolutePassthrough() throws {
        let root = try makeResolverWorkspace()
        let existing = root.appendingPathComponent("src/main/java/aoc/Day01.java")
        XCTAssertEqual(
            resolveProblemFile(existing.path, workspaceRoot: root), existing)
        XCTAssertNil(
            resolveProblemFile("/definitely/not/here/Day01.java", workspaceRoot: root))
    }
}
