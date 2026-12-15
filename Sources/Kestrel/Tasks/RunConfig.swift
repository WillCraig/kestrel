import Foundation

/// Run configuration for the current file: a shell-free compile+run
/// plan with Advent of Code puzzle-input resolution (issue #31).
///
/// Swift mirror of `kestrel_tasks::run_config` in kestrel-core: where
/// `TaskSpec` describes *named project tasks*, this answers the
/// narrower, more frequent question an editor asks on Cmd-R — "run
/// what I'm looking at". The result is a `RunPlan` — an optional
/// compile step plus exactly one run step — where each step is a
/// single program invocation the remote daemon can execute over
/// `Exec` without a shell.
///
/// Project plans exist only where the entry point is conventional
/// (Gradle `run -Pday=N`, Cargo `run`, SwiftPM `run`); Gradle wins
/// for Java files, with `cwd` at the workspace root so the program
/// finds `inputs/dayNN.txt` itself — no stdin is attached (the
/// project's `Input` helper reads the file). Single-file plans cover
/// the no-project case (`java Day01.java`, `python3 -u day01.py`, …)
/// and attach the day's puzzle input to stdin by default.
///
/// Like the rest of `Sources/Kestrel/Tasks`, this is pure logic with
/// the filesystem injected (`exists` / file reading), so it is
/// unit-tested without touching disk and swaps to the core call when
/// the C ABI grows a run-plan surface, without touching the UI.

/// Default per-step deadline in milliseconds (2 minutes): long
/// enough for AoC part 2, short enough that a stuck loop cannot hang
/// the run panel forever. `0` disables the deadline. Mirrors
/// `DEFAULT_TIMEOUT_MS`.
public let defaultRunTimeoutMs: UInt64 = 120_000

/// How a resolved puzzle-input file reaches the program. Mirrors
/// `InputMode`.
public enum RunInputMode: Equatable {
    /// Feed the file's contents to the child's stdin. The default:
    /// most AoC solutions read stdin.
    case stdin
    /// Pass the input path as the final argument.
    case arg
    /// Do not involve the input file (the program/project locates it
    /// itself, e.g. Gradle AoC code reading `inputs/dayNN.txt`).
    case none
}

/// One shell-free command: a compile step or the run step. Mirrors
/// `RunConfig`.
public struct RunStepConfig: Equatable {
    /// Display label, e.g. `"Gradle: Run day1"`.
    public var label: String
    /// Program to execute (name or path), as for remote `Exec`.
    public var program: String
    /// Arguments, excluding the program name.
    public var args: [String]
    /// Working directory; `nil` means the workspace root.
    public var cwd: String?
    /// Extra environment variables layered over the inherited ones.
    public var env: [String: String]
    /// File whose contents are fed to stdin before EOF. Only ever
    /// set on the run step, never on a compile step.
    public var stdinFile: String?
    /// Deadline in milliseconds; `nil` means no daemon deadline
    /// (the client can still cancel).
    public var timeoutMs: UInt64?

    public init(
        label: String,
        program: String,
        args: [String] = [],
        cwd: String? = nil,
        env: [String: String] = [:],
        stdinFile: String? = nil,
        timeoutMs: UInt64? = nil
    ) {
        self.label = label
        self.program = program
        self.args = args
        self.cwd = cwd
        self.env = env
        self.stdinFile = stdinFile
        self.timeoutMs = timeoutMs
    }
}

/// A compile step (when the language needs one) plus the run step.
/// The runner executes `compile` first and only starts `run` when
/// the compile step exits 0. Mirrors `RunPlan`.
public struct RunPlanConfig: Equatable {
    public var compile: RunStepConfig?
    public var run: RunStepConfig

    public init(compile: RunStepConfig? = nil, run: RunStepConfig) {
        self.compile = compile
        self.run = run
    }

    /// Steps in execution order: compile (if any), then run.
    public var steps: [RunStepConfig] {
        compile.map { [$0, run] } ?? [run]
    }
}

/// Everything a run decision needs: where the project is and which
/// file is active. Mirrors `RunContext`.
public struct DayRunContext: Equatable {
    /// Workspace root (the `$ROOT` substitution and `cwd` fallback).
    public var root: String
    /// Active editor file.
    public var file: String
    /// 1-based caret line (`$LINE` substitution), if known.
    public var line: Int?
    /// How puzzle input reaches the program.
    public var inputMode: RunInputMode
    /// Explicit input file overriding `inputCandidates`.
    public var inputOverride: String?
    /// Extra arguments appended to the run step (never the compile
    /// step).
    public var extraArgs: [String]
    /// Per-step deadline in milliseconds; `0` disables it.
    public var timeoutMs: UInt64

    public init(
        root: String,
        file: String,
        line: Int? = nil,
        inputMode: RunInputMode = .stdin,
        inputOverride: String? = nil,
        extraArgs: [String] = [],
        timeoutMs: UInt64 = defaultRunTimeoutMs
    ) {
        self.root = root
        self.file = file
        self.line = line
        self.inputMode = inputMode
        self.inputOverride = inputOverride
        self.extraArgs = extraArgs
        self.timeoutMs = timeoutMs
    }

    /// The step deadline as a step sees it: `0` disables it.
    var stepTimeoutMs: UInt64? { timeoutMs != 0 ? timeoutMs : nil }
}

// MARK: - Path helpers (unix-style, mirroring `Path` joins)

private func pathComponents(_ path: String) -> [String] {
    path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
}

private func pathJoin(_ base: String, _ components: [String]) -> String {
    var result = base
    for component in components {
        if result.isEmpty {
            result = component
        } else if result.hasSuffix("/") {
            result += component
        } else {
            result += "/" + component
        }
    }
    return result
}

private func pathFileName(_ path: String) -> String {
    pathComponents(path).last ?? ""
}

private func pathParent(_ path: String) -> String {
    let components = pathComponents(path)
    guard components.count > 1 else { return path.hasPrefix("/") ? "/" : "" }
    let joined = components.dropLast().joined(separator: "/")
    return path.hasPrefix("/") ? "/" + joined : joined
}

private func pathExtension(_ path: String) -> String? {
    let name = pathFileName(path)
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
    return String(name[name.index(after: dot)...]).lowercased()
}

private func pathStem(_ path: String) -> String {
    let name = pathFileName(path)
    guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
    return String(name[..<dot])
}

// MARK: - Day numbers and puzzle input (mirrors core)

private func parseDayComponent(_ component: String) -> Int? {
    let digits: Substring
    if component.count >= 3, component.prefix(3).lowercased() == "day" {
        digits = component.dropFirst(3)
    } else {
        digits = component[...]
    }
    guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return Int(digits)
}

/// The AoC day a path belongs to, if any.
///
/// Looks at the file stem, then the parent directory name: `day01`,
/// `Day01`, `day1` and a bare `01` all yield `1`. Anything else —
/// `solution2024`, `day`, `README` — yields `nil`, so unrelated files
/// never acquire a phantom input. Mirrors `day_number`.
public func dayNumber(forPath path: String) -> Int? {
    parseDayComponent(pathStem(path))
        ?? parseDayComponent(pathFileName(pathParent(path)))
}

/// Where a file's puzzle input would live, most conventional first.
///
/// For `day01.rs` under root `/w`:
///
/// 1. `/w/inputs/day01.txt` (the layout Will's AoC repo uses)
/// 2. `/w/inputs/day1.txt` (unpadded variant)
/// 3. `<file dir>/day01.txt`
/// 4. `<file dir>/input.txt`
/// 5. `<file dir>/inputs/day01.txt`
///
/// Without a day number only the `input.txt` candidate in the file's
/// own directory applies. The list is deduplicated. Mirrors
/// `input_candidates`.
public func inputCandidates(root: String, file: String) -> [String] {
    var out: [String] = []
    func push(_ path: String) {
        if !out.contains(path) { out.append(path) }
    }
    let fileDir = pathParent(file)
    let day = dayNumber(forPath: file)
    if let day {
        push(pathJoin(root, ["inputs", String(format: "day%02d.txt", day)]))
        push(pathJoin(root, ["inputs", "day\(day).txt"]))
        push(pathJoin(fileDir, [String(format: "day%02d.txt", day)]))
    }
    push(pathJoin(fileDir, ["input.txt"]))
    if let day {
        push(pathJoin(fileDir, ["inputs", String(format: "day%02d.txt", day)]))
    }
    return out
}

/// The first input candidate that `exists`, or `nil` when the puzzle
/// input has not been fetched yet (runs then proceed without stdin —
/// the program's own error is more useful than a guessed path).
/// Mirrors `resolve_input`.
public func resolveInput(root: String, file: String, exists: (String) -> Bool) -> String? {
    inputCandidates(root: root, file: file).first(where: exists)
}

/// Deterministic sibling binary path for a compiled single file,
/// e.g. `day01.cpp` → `day01.cpp.kestrel-run`. Keeping the source
/// extension in the name stops `day01.cpp` and `day01.rs` in one AoC
/// folder from clobbering each other's binary. Mirrors
/// `compiled_output_path`.
public func compiledOutputPath(forFile file: String) -> String {
    pathJoin(pathParent(file), [pathFileName(file) + ".kestrel-run"])
}

private func applyInput(
    _ context: DayRunContext,
    exists: (String) -> Bool,
    to run: inout RunStepConfig
) {
    let resolved: String?
    if let override = context.inputOverride {
        resolved = override
    } else {
        switch context.inputMode {
        case .none:
            resolved = nil
        case .stdin, .arg:
            resolved = resolveInput(root: context.root, file: context.file, exists: exists)
        }
    }
    if let resolved {
        switch context.inputMode {
        case .stdin:
            run.stdinFile = resolved
        case .arg:
            run.args.append(resolved)
        case .none:
            break
        }
    }
    run.args.append(contentsOf: context.extraArgs)
}

// MARK: - Plans (mirrors core `single_file_plan` / `project_plan`)

/// Source kinds with single-file run defaults. Deliberately local
/// (extension table only), mirroring core `SourceKind`.
private enum RunSourceKind {
    case swift, rust, cpp, c, python, typeScript, java, blood

    static func fromExtension(_ ext: String?) -> RunSourceKind? {
        switch ext {
        case "swift": return .swift
        case "blood": return .blood
        case "rs": return .rust
        case "cc", "cpp", "cxx", "c++", "hpp", "hh", "hxx": return .cpp
        case "c", "h": return .c
        case "py", "pyi": return .python
        case "ts", "tsx", "mts", "cts": return .typeScript
        case "java": return .java
        default: return nil
        }
    }
}

private func makeStep(
    _ context: DayRunContext,
    label: String,
    program: String,
    args: [String]
) -> RunStepConfig {
    RunStepConfig(
        label: label,
        program: program,
        args: args,
        cwd: context.root,
        timeoutMs: context.stepTimeoutMs
    )
}

private func compiledPlan(
    _ context: DayRunContext,
    stemLabel: String,
    compiler: String,
    args: [String],
    language: String
) -> (compile: RunStepConfig, run: RunStepConfig) {
    let out = compiledOutputPath(forFile: context.file)
    let compile = makeStep(
        context,
        label: "\(language): Build \(stemLabel)",
        program: compiler,
        args: args + ["-o", out]
    )
    let run = makeStep(
        context,
        label: "\(language): Run \(stemLabel)",
        program: out,
        args: []
    )
    return (compile, run)
}

/// Plan for running one source file directly, with no project system.
///
/// Returns `nil` for Blood (no public compiler yet) and for files in
/// languages Kestrel does not detect. `exists` decides which puzzle
/// input (if any) is attached; pass `{ _ in false }` for a bare run.
/// Mirrors `single_file_plan`.
public func singleFilePlan(
    context: DayRunContext,
    exists: (String) -> Bool
) -> RunPlanConfig? {
    let fileArg = context.file
    let stemLabel = pathFileName(context.file)
    let plan: RunPlanConfig
    switch RunSourceKind.fromExtension(pathExtension(context.file)) {
    case .java:
        // JDK 11+ single-file source-code programs: `java Day01.java`.
        // Multi-file Gradle projects take the project plan instead.
        plan = RunPlanConfig(run: makeStep(
            context, label: "Java: Run \(stemLabel)", program: "java", args: [fileArg]))
    case .swift:
        plan = RunPlanConfig(run: makeStep(
            context, label: "Swift: Run \(stemLabel)", program: "swift", args: [fileArg]))
    case .rust:
        let steps = compiledPlan(
            context, stemLabel: stemLabel, compiler: "rustc",
            args: ["-O", fileArg], language: "Rust")
        plan = RunPlanConfig(compile: steps.compile, run: steps.run)
    case .cpp:
        let steps = compiledPlan(
            context, stemLabel: stemLabel, compiler: "c++",
            args: ["-O2", "-std=c++20", fileArg], language: "C++")
        plan = RunPlanConfig(compile: steps.compile, run: steps.run)
    case .c:
        let steps = compiledPlan(
            context, stemLabel: stemLabel, compiler: "cc",
            args: ["-O2", "-std=c17", fileArg], language: "C")
        plan = RunPlanConfig(compile: steps.compile, run: steps.run)
    case .python:
        plan = RunPlanConfig(run: makeStep(
            context, label: "Python: Run \(stemLabel)", program: "python3",
            args: ["-u", fileArg]))
    case .typeScript:
        plan = RunPlanConfig(run: makeStep(
            context, label: "TypeScript: Run \(stemLabel)", program: "bun",
            args: ["run", fileArg]))
    case .blood, nil:
        return nil
    }
    var result = plan
    applyInput(context, exists: exists, to: &result.run)
    return result
}

/// Plan for running the project at `root` (entry point by
/// convention).
///
/// Gradle wins for Java files: `./gradlew run -Pday=<N>` (plain
/// `./gradlew run` when the file carries no day number) with `cwd`
/// set to the root so the program finds `inputs/dayNN.txt` itself —
/// no stdin is attached (the project's `Input` helper reads the
/// file). A marker only produces a plan when it is compatible with
/// `file` (a Python file in a mixed-language folder never gets a
/// Gradle run). Mirrors `project_plan`.
public func projectPlan(
    root: String,
    file: String?,
    exists: (String) -> Bool
) -> RunPlanConfig? {
    let ext = file.flatMap(pathExtension)
    func compatible(_ wanted: String) -> Bool {
        ext == nil || ext == wanted
    }
    func step(_ label: String, _ program: String, _ args: [String]) -> RunPlanConfig {
        RunPlanConfig(run: RunStepConfig(
            label: label, program: program, args: args, cwd: root,
            timeoutMs: defaultRunTimeoutMs))
    }
    if compatible("java"),
       exists(pathJoin(root, ["gradlew"])),
       (exists(pathJoin(root, ["build.gradle.kts"])) || exists(pathJoin(root, ["build.gradle"]))) {
        // With a day number the project reads it from `-Pday=<N>`;
        // a day-less file (the `Solution.java` entry point, a helper
        // class) still belongs to the Gradle project — running it via
        // the JDK single-file launcher would bypass the build and
        // its `inputs/` layout entirely.
        if let file, let day = dayNumber(forPath: file) {
            return step("Gradle: Run day\(day)", "./gradlew", ["run", "-Pday=\(day)"])
        }
        return step("Gradle: Run", "./gradlew", ["run"])
    }
    if compatible("rs"), exists(pathJoin(root, ["Cargo.toml"])) {
        return step("Rust: Run (cargo)", "cargo", ["run"])
    }
    if compatible("swift"), exists(pathJoin(root, ["Package.swift"])) {
        return step("Swift: Run (package)", "swift", ["run"])
    }
    return nil
}

/// The plan for the editor's current file: the compatible project
/// plan when one exists (multi-file AoC solutions, the Gradle
/// `Input` helper), otherwise the single-file plan. Mirrors
/// `run_plan`.
public func runPlan(context: DayRunContext, exists: (String) -> Bool) -> RunPlanConfig? {
    projectPlan(root: context.root, file: context.file, exists: exists)
        ?? singleFilePlan(context: context, exists: exists)
}

// MARK: - Plan → executable tasks

/// Converts a plan into the runner's executable steps.
///
/// Plans carry *local* paths (the workspace folder as opened on
/// this iPad); tasks run on the remote host in `remoteRoot`, so the
/// conversion adapts: a step whose `cwd` is the plan root gets no
/// cwd (the runner already resolves against `remoteRoot`), and the
/// file argument — when it lives under the plan root — becomes
/// workspace-relative, which the daemon resolves against that same
/// root. The puzzle input, by contrast, is read *here* (it is a
/// local workspace file) and inlined as the run step's stdin;
/// `readStdinFile` returning `nil` (unreadable, or the input lives
/// only on the host) runs bare, mirroring core's "the program's own
/// error is more useful than a guessed path".
public func expandedTasks(
    for plan: RunPlanConfig,
    root: String,
    file: String,
    readStdinFile: (String) -> String?
) -> [ExpandedTask] {
    /// A local path under `root` becomes workspace-relative (the
    /// daemon resolves it against the remote root); anything else
    /// passes through.
    func remotePath(_ path: String) -> String {
        path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
    }
    func convert(_ step: RunStepConfig, group: TaskGroup) -> ExpandedTask {
        let args = step.args.map(remotePath)
        return ExpandedTask(
            label: step.label,
            // The compiled single-file run step's program is the
            // sibling binary path — under root, so it relativizes
            // like the file argument does.
            command: remotePath(step.program),
            args: args,
            cwd: step.cwd.flatMap { $0 == root ? nil : $0 },
            env: step.env,
            group: group,
            stdin: step.stdinFile.flatMap(readStdinFile),
            stdinFile: step.stdinFile,
            timeoutMs: step.timeoutMs
        )
    }
    var tasks: [ExpandedTask] = []
    if let compile = plan.compile {
        tasks.append(convert(compile, group: .build))
    }
    tasks.append(convert(plan.run, group: .run))
    return tasks
}
