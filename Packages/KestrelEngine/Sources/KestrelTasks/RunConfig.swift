// Ported from core/crates/tasks/src/run_config.rs
// Run configuration for the current file: a shell-free compile+run plan with
// Advent of Code puzzle-input resolution.
import Foundation

/// Default per-step deadline in milliseconds (2 minutes).
public let DEFAULT_TIMEOUT_MS: UInt64 = 120_000

/// How a resolved puzzle-input file reaches the program.
public enum InputMode: String, Codable, Equatable, Sendable {
    /// Feed the file's contents to the child's stdin.
    case stdin
    /// Pass the input path as the final argument.
    case arg
    /// Do not involve the input file.
    case none
}

/// One shell-free command: a compile step or the run step.
public struct RunConfig: Equatable, Codable, Sendable {
    /// Display label, e.g. `"Rust: Run day01.rs"`.
    public var label: String
    /// Program to execute (name or path), as for remote `Exec`.
    public var program: String
    /// Arguments, excluding the program name.
    public var args: [String]
    /// Working directory; `nil` means the workspace root.
    public var cwd: String?
    /// Extra environment variables layered over the inherited ones.
    public var env: [String: String]
    /// File whose contents are fed to stdin before EOF.
    public var stdinFile: String?
    /// Deadline in milliseconds; `nil` means no daemon deadline.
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

    enum CodingKeys: String, CodingKey {
        case label, program, args, cwd, env
        case stdinFile = "stdin_file"
        case timeoutMs = "timeout_ms"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(program, forKey: .program)
        if !args.isEmpty {
            try container.encode(args, forKey: .args)
        }
        if let cwd {
            try container.encode(cwd, forKey: .cwd)
        }
        if !env.isEmpty {
            try container.encode(env, forKey: .env)
        }
        if let stdinFile {
            try container.encode(stdinFile, forKey: .stdinFile)
        }
        if let timeoutMs {
            try container.encode(timeoutMs, forKey: .timeoutMs)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        label = try container.decode(String.self, forKey: .label)
        program = try container.decode(String.self, forKey: .program)
        args = try container.decodeIfPresent([String].self, forKey: .args) ?? []
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        env = try container.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        stdinFile = try container.decodeIfPresent(String.self, forKey: .stdinFile)
        timeoutMs = try container.decodeIfPresent(UInt64.self, forKey: .timeoutMs)
    }
}

/// A compile step (when the language needs one) plus the run step.
public struct RunPlan: Equatable, Codable, Sendable {
    /// Build step for compiled languages, `nil` for interpreted ones.
    public var compile: RunConfig?
    /// The program under test.
    public var run: RunConfig

    public init(compile: RunConfig? = nil, run: RunConfig) {
        self.compile = compile
        self.run = run
    }

    enum CodingKeys: String, CodingKey {
        case compile, run
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let compile {
            try container.encode(compile, forKey: .compile)
        }
        try container.encode(run, forKey: .run)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        compile = try container.decodeIfPresent(RunConfig.self, forKey: .compile)
        run = try container.decode(RunConfig.self, forKey: .run)
    }
}

/// Everything a run decision needs: where the project is and which file is active.
public struct RunContext: Equatable, Sendable {
    /// Workspace root (the `$ROOT` substitution and `cwd` fallback).
    public var root: String
    /// Active editor file.
    public var file: String
    /// 1-based caret line (`$LINE` substitution), if known.
    public var line: UInt32?
    /// How puzzle input reaches the program.
    public var inputMode: InputMode
    /// Explicit input file overriding `inputCandidates`.
    public var inputOverride: String?
    /// Extra arguments appended to the run step (never the compile step).
    public var extraArgs: [String]
    /// Per-step deadline in milliseconds; `0` disables it.
    public var timeoutMs: UInt64

    /// A context anchored at `root`/`file` with stdin input and the default deadline.
    public init(
        root: String,
        file: String,
        line: UInt32? = nil,
        inputMode: InputMode = .stdin,
        inputOverride: String? = nil,
        extraArgs: [String] = [],
        timeoutMs: UInt64 = DEFAULT_TIMEOUT_MS
    ) {
        self.root = root
        self.file = file
        self.line = line
        self.inputMode = inputMode
        self.inputOverride = inputOverride
        self.extraArgs = extraArgs
        self.timeoutMs = timeoutMs
    }

    func timeout() -> UInt64? {
        timeoutMs != 0 ? timeoutMs : nil
    }

    func step(_ label: String, _ program: String, _ args: [String]) -> RunConfig {
        RunConfig(
            label: label,
            program: program,
            args: args,
            cwd: root,
            env: [:],
            stdinFile: nil,
            timeoutMs: timeout()
        )
    }
}

func day2(_ day: UInt32) -> String {
    day < 10 ? "0\(day)" : "\(day)"
}

/// The AoC day a path belongs to, if any.
public func dayNumber(_ path: String) -> UInt32? {
    guard let stem = pathFileStem(path) else { return nil }
    if let day = parseDayComponent(stem) {
        return day
    }
    guard let parent = pathParent(path), let name = pathFileName(parent) else {
        return nil
    }
    return parseDayComponent(name)
}

func parseDayComponent(_ component: String) -> UInt32? {
    var digits = component
    let bytes = Array(component.utf8)
    if bytes.count >= 3
        && (bytes[0] == 0x64 || bytes[0] == 0x44)  // d / D
        && (bytes[1] == 0x61 || bytes[1] == 0x41)  // a / A
        && (bytes[2] == 0x79 || bytes[2] == 0x59)  // y / Y
    {
        digits = String(decoding: bytes[3...], as: UTF8.self)
    }
    if digits.hasSuffix("Test") {
        let stripped = String(digits.dropLast(4))
        if !stripped.isEmpty { digits = stripped }
    } else if digits.hasSuffix("test") && digits.utf8.count > 4 {
        let stripped = String(digits.dropLast(4))
        if !stripped.isEmpty { digits = stripped }
    }
    if digits.isEmpty { return nil }
    for b in digits.utf8 where !(b >= 0x30 && b <= 0x39) {
        return nil
    }
    return UInt32(digits)
}

/// Where a file's puzzle input would live, most conventional first.
public func inputCandidates(root: String, file: String) -> [String] {
    var out: [String] = []
    var seen: Set<String> = []
    func push(_ p: String) {
        if seen.insert(p).inserted {
            out.append(p)
        }
    }
    let fileDir = pathParent(file) ?? ""
    let day = dayNumber(file)
    if let day {
        let nn = day2(day)
        push(pathJoin(pathJoin(root, "inputs"), "day\(nn).txt"))
        push(pathJoin(pathJoin(root, "inputs"), "day\(day).txt"))
        push(pathJoin(fileDir, "day\(nn).txt"))
    }
    push(pathJoin(fileDir, "input.txt"))
    if let day {
        push(pathJoin(pathJoin(fileDir, "inputs"), "day\(day2(day)).txt"))
    }
    return out
}

/// The first input candidate that `exists`, or `nil` when none exists.
public func resolveInput(
    root: String, file: String, exists: (String) -> Bool
) -> String? {
    for candidate in inputCandidates(root: root, file: file) {
        if exists(candidate) {
            return candidate
        }
    }
    return nil
}

/// The conventional source and puzzle-input paths for `day` under `root`.
public func dayPaths(root: String, day: UInt32) -> (source: String, input: String) {
    let nn = day2(day)
    let source = pathJoin(pathJoin(root, "src/main/java"), "Day\(nn).java")
    let input = pathJoin(pathJoin(root, "inputs"), "day\(nn).txt")
    return (source, input)
}

/// The starting `DayNN.java` for a new AoC day.
public func javaDayTemplate(day: UInt32) -> String {
    let nn = day2(day)
    var out = ""
    out += "import java.io.IOException;\n"
    out += "import java.nio.file.Files;\n"
    out += "import java.nio.file.Path;\n\n"
    out += "public final class Day\(nn) {\n"
    out += "    public static void main(String[] args) throws IOException {\n"
    out +=
        "        Path input = args.length > 0 ? Path.of(args[0]) : Path.of(\"inputs/day\(nn).txt\");\n"
    out += "        String data = Files.readString(input);\n"
    out += "        System.out.println(\"part 1: \" + part1(data));\n"
    out += "        System.out.println(\"part 2: \" + part2(data));\n"
    out += "    }\n\n"
    out += "    static long part1(String data) {\n"
    out += "        // TODO: solve part 1.\n"
    out += "        return 0;\n    }\n\n"
    out += "    static long part2(String data) {\n"
    out += "        // TODO: solve part 2.\n"
    out += "        return 0;\n    }\n"
    out += "}\n"
    return out
}

/// Deterministic sibling binary path for a compiled single file.
public func compiledOutputPath(_ file: String) -> String {
    let name = (pathFileName(file) ?? "") + ".kestrel-run"
    return pathWithFileName(file, name)
}

func applyInput(
    _ ctx: RunContext, _ exists: (String) -> Bool, _ run: inout RunConfig
) {
    let resolved: String?
    if let override = ctx.inputOverride {
        resolved = override
    } else {
        switch ctx.inputMode {
        case .none:
            resolved = nil
        case .stdin, .arg:
            resolved = resolveInput(root: ctx.root, file: ctx.file, exists: exists)
        }
    }
    if let path = resolved {
        switch ctx.inputMode {
        case .stdin:
            run.stdinFile = path
        case .arg:
            run.args.append(path)
        case .none:
            break
        }
    }
    if !ctx.extraArgs.isEmpty {
        run.args.append(contentsOf: ctx.extraArgs)
    }
}

private enum SourceKind {
    case swift, blood, rust, cpp, c, python, typeScript, java

    static func fromExtension(_ ext: String?) -> SourceKind? {
        guard let ext else { return nil }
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

private func compilerLanguageName(_ compiler: String) -> String {
    switch compiler {
    case "rustc": return "Rust"
    case "c++": return "C++"
    case "cc": return "C"
    default: return "Compiled"
    }
}

private func compiledPlan(
    _ ctx: RunContext, _ stemLabel: String, _ compiler: String, _ baseArgs: [String]
) -> (RunConfig?, RunConfig) {
    let out = compiledOutputPath(ctx.file)
    var args = baseArgs
    args.append("-o")
    args.append(out)
    let language = compilerLanguageName(compiler)
    let compile = ctx.step("\(language): Build \(stemLabel)", compiler, args)
    let run = ctx.step("\(language): Run \(stemLabel)", out, [])
    return (compile, run)
}

/// Plan for running one source file directly, with no project system.
public func singleFilePlan(
    _ ctx: RunContext, exists: (String) -> Bool
) -> RunPlan? {
    let fileArg = ctx.file
    let stemLabel = pathFileName(ctx.file) ?? "file"
    let ext = pathExtension(ctx.file)?.lowercased()
    let compile: RunConfig?
    let run: RunConfig
    switch SourceKind.fromExtension(ext) {
    case .java:
        compile = nil
        run = ctx.step("Java: Run \(stemLabel)", "java", [fileArg])
    case .swift:
        compile = nil
        run = ctx.step("Swift: Run \(stemLabel)", "swift", [fileArg])
    case .rust:
        (compile, run) = compiledPlan(ctx, stemLabel, "rustc", ["-O", fileArg])
    case .cpp:
        (compile, run) = compiledPlan(ctx, stemLabel, "c++", ["-O2", "-std=c++20", fileArg])
    case .c:
        (compile, run) = compiledPlan(ctx, stemLabel, "cc", ["-O2", "-std=c17", fileArg])
    case .python:
        compile = nil
        run = ctx.step("Python: Run \(stemLabel)", "python3", ["-u", fileArg])
    case .typeScript:
        compile = nil
        run = ctx.step("TypeScript: Run \(stemLabel)", "bun", ["run", fileArg])
    case .blood, nil:
        return nil
    }
    var plan = RunPlan(compile: compile, run: run)
    applyInput(ctx, exists, &plan.run)
    return plan
}

private func asciiLowerCase(_ s: String) -> String {
    var out = ""
    for scalar in s.unicodeScalars {
        if scalar.value >= 0x41 && scalar.value <= 0x5A,
            let lowered = Unicode.Scalar(scalar.value + 32)
        {
            out.unicodeScalars.append(lowered)
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

/// Plan for running the project at `root` (entry point by convention).
public func projectPlan(
    root: String, file: String?, exists: (String) -> Bool
) -> RunPlan? {
    let ext = file.flatMap { pathExtension($0)?.lowercased() }
    func compatible(_ wanted: String) -> Bool {
        guard let ext else { return true }
        return ext == wanted
    }
    var puzzleInput = false
    if ext == "txt", let f = file, dayNumber(f) != nil,
        let parent = pathParent(f), let name = pathFileName(parent),
        asciiLowerCase(name) == "inputs"
    {
        puzzleInput = true
    }
    let gradleMarkers =
        exists(pathJoin(root, "gradlew"))
        || exists(pathJoin(root, "build.gradle.kts"))
        || exists(pathJoin(root, "build.gradle"))
    if (compatible("java") || puzzleInput) && gradleMarkers {
        let label: String
        let args: [String]
        if let f = file, let day = dayNumber(f) {
            label = "Gradle: Run day\(day)"
            args = ["run", "-Pday=\(day)"]
        } else {
            label = "Gradle: Run"
            args = ["run"]
        }
        return RunPlan(
            compile: nil,
            run: RunConfig(
                label: label,
                program: "./gradlew",
                args: args,
                cwd: root,
                env: [:],
                stdinFile: nil,
                timeoutMs: DEFAULT_TIMEOUT_MS
            )
        )
    }
    if compatible("rs") && exists(pathJoin(root, "Cargo.toml")) {
        return RunPlan(
            compile: nil,
            run: RunConfig(
                label: "Rust: Run (cargo)",
                program: "cargo",
                args: ["run"],
                cwd: root,
                env: [:],
                stdinFile: nil,
                timeoutMs: DEFAULT_TIMEOUT_MS
            )
        )
    }
    if compatible("swift") && exists(pathJoin(root, "Package.swift")) {
        return RunPlan(
            compile: nil,
            run: RunConfig(
                label: "Swift: Run (package)",
                program: "swift",
                args: ["run"],
                cwd: root,
                env: [:],
                stdinFile: nil,
                timeoutMs: DEFAULT_TIMEOUT_MS
            )
        )
    }
    return nil
}

/// The plan for the editor's current file.
public func runPlan(_ ctx: RunContext, exists: (String) -> Bool) -> RunPlan? {
    if let plan = projectPlan(root: ctx.root, file: ctx.file, exists: exists) {
        return plan
    }
    return singleFilePlan(ctx, exists: exists)
}

/// Bridge from a named `TaskSpec` to a `RunConfig`.
public func fromTaskSpec(
    _ spec: TaskSpec, _ ctx: RunContext, exists: (String) -> Bool
) -> RunConfig {
    let vars = [
        "FILE": ctx.file,
        "ROOT": ctx.root,
        "LINE": ctx.line.map(String.init) ?? "",
    ]
    var run = ctx.step(
        spec.label,
        substitute(spec.command, vars: vars),
        spec.args.map { substitute($0, vars: vars) }
    )
    if let cwd = spec.cwd {
        run.cwd = substitute(cwd, vars: vars)
    }
    var env: [String: String] = [:]
    for (key, value) in spec.env {
        env[key] = substitute(value, vars: vars)
    }
    run.env = env
    applyInput(ctx, exists, &run)
    return run
}
