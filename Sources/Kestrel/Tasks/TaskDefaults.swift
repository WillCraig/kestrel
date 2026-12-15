import Foundation

/// Built-in default tasks per project kind, and detection of
/// project kinds from workspace marker files (issue #25).
///
/// Swift mirror of `kestrel_tasks::defaults` in kestrel-core
/// (detection is deliberately shallow and filename-only: callers
/// pass the paths of a directory listing, typically the workspace
/// root, and get back the kinds whose marker files are present. It
/// never reads file contents, so it is cheap enough to run on
/// project open and safe on untrusted trees.)
public enum ProjectKind: CaseIterable, Hashable, Comparable {
    case swift
    case rust
    case cmake
    case make
    case python
    case typeScript
    case gradle
    case blood

    /// All kinds in core `ALL` order. Detection results and merged
    /// default task lists follow this order regardless of input
    /// order.
    public static let all: [ProjectKind] = [
        .swift, .rust, .cmake, .make, .python, .typeScript, .gradle, .blood,
    ]

    /// Ordinal in `ALL` order (the core enum derives `Ord` the same
    /// way, which is what `detect_kinds` sorts by).
    public var ordinal: Int {
        ProjectKind.all.firstIndex(of: self) ?? 0
    }

    public static func < (lhs: ProjectKind, rhs: ProjectKind) -> Bool {
        lhs.ordinal < rhs.ordinal
    }

    /// Human-readable kind name for menus and diagnostics.
    public var name: String {
        switch self {
        case .swift: return "Swift"
        case .rust: return "Rust"
        case .cmake: return "C/C++ (CMake)"
        case .make: return "C/C++ (Make)"
        case .python: return "Python"
        case .typeScript: return "TypeScript"
        case .gradle: return "Java (Gradle)"
        case .blood: return "Blood"
        }
    }

    /// Whether built-in tasks for this kind are still TBD. Blood
    /// has no public compiler yet, so there is nothing sensible to
    /// run: `defaultTasks(for:)` returns no tasks for it.
    public var isTBD: Bool { self == .blood }

    /// The workspace-root marker file that identifies this kind, if
    /// any. Blood has no known manifest yet, so it is never detected
    /// from markers.
    public var marker: String? { markers.first }

    /// Every workspace-root file name that identifies this kind.
    /// Most kinds have exactly one marker; Gradle has three (the
    /// Groovy and Kotlin build scripts plus the `gradlew` wrapper),
    /// any one of which identifies a Gradle project.
    public var markers: [String] {
        switch self {
        case .swift: return ["Package.swift"]
        case .rust: return ["Cargo.toml"]
        case .cmake: return ["CMakeLists.txt"]
        case .make: return ["Makefile"]
        case .python: return ["pyproject.toml"]
        case .typeScript: return ["package.json"]
        case .gradle: return ["build.gradle", "build.gradle.kts", "gradlew"]
        case .blood: return []
        }
    }

    /// The kind identified by a bare file name such as
    /// `"Cargo.toml"`. Matching is exact and case-sensitive: marker
    /// files have canonical names, and a case-insensitive match
    /// would misfire on case-sensitive filesystems holding
    /// unrelated files.
    public static func fromMarker(_ fileName: String) -> ProjectKind? {
        all.first { $0.markers.contains(fileName) }
    }
}

/// Detects project kinds from a set of paths (typically a directory
/// listing of the workspace root).
///
/// Only each path's final component is considered, so nested paths
/// such as `crates/foo/Cargo.toml` also match. The result is
/// deduplicated and in `ProjectKind.all` order, regardless of input
/// order.
///
/// If both `CMakeLists.txt` and `Makefile` are present, only
/// `CMake` is reported: CMake is the more specific build system
/// for C/C++, and offering both task sets would duplicate
/// build/test entries.
public func detectProjectKinds(paths: [String]) -> [ProjectKind] {
    var found = Set<ProjectKind>()
    for path in paths {
        let fileName = path.split(separator: "/", omittingEmptySubsequences: false).last
            .map(String.init) ?? path
        if let kind = ProjectKind.fromMarker(fileName) {
            found.insert(kind)
        }
    }
    if found.contains(.cmake) {
        found.remove(.make)
    }
    return ProjectKind.all.filter { found.contains($0) }
}

/// Built-in starting tasks for a project kind.
///
/// Every non-TBD kind gets at least a build and a test task. Run
/// tasks are included where the entry point is conventional
/// (Swift/Rust packages, `./gradlew run`, `make run`,
/// `python3 $FILE`, `npm start`); CMake gets configure + build
/// instead, because the produced binary's name is project-specific.
/// Gradle defaults go through the `gradlew` wrapper; projects on a
/// bare system `gradle` override the command in
/// `.kestrel/tasks.json`.
///
/// These are conventions, not guarantees: e.g. `npm run build`
/// assumes a `build` script exists in `package.json`. Users refine
/// them in `.kestrel/tasks.json`.
public func defaultTasks(for kind: ProjectKind) -> [TaskSpec] {
    func task(_ label: String, _ command: String, _ args: [String], _ group: TaskGroup) -> TaskSpec {
        TaskSpec(label: label, command: command, args: args, group: group)
    }
    switch kind {
    case .swift:
        return [
            task("Swift: Build", "swift", ["build"], .build),
            task("Swift: Run", "swift", ["run"], .run),
            task("Swift: Test", "swift", ["test"], .test),
        ]
    case .rust:
        return [
            task("Rust: Build", "cargo", ["build"], .build),
            task("Rust: Run", "cargo", ["run"], .run),
            task("Rust: Test", "cargo", ["test"], .test),
        ]
    case .cmake:
        return [
            task("C/C++: Configure (CMake)", "cmake", ["-S", ".", "-B", "build"], .build),
            task("C/C++: Build (CMake)", "cmake", ["--build", "build"], .build),
            task("C/C++: Test (CMake)", "ctest", ["--test-dir", "build"], .test),
        ]
    case .make:
        return [
            task("C/C++: Build (Make)", "make", [], .build),
            task("C/C++: Run (Make)", "make", ["run"], .run),
            task("C/C++: Test (Make)", "make", ["test"], .test),
        ]
    case .python:
        // Stream output unbuffered so print() shows up live in the
        // task terminal while a script runs.
        var run = task("Python: Run", "python3", ["$FILE"], .run)
        run.env["PYTHONUNBUFFERED"] = "1"
        return [
            task("Python: Build", "python3", ["-m", "compileall", "."], .build),
            run,
            task("Python: Test", "python3", ["-m", "pytest"], .test),
        ]
    case .typeScript:
        return [
            task("TypeScript: Build", "npm", ["run", "build"], .build),
            task("TypeScript: Run", "npm", ["start"], .run),
            task("TypeScript: Test", "npm", ["test"], .test),
            task("TypeScript: Typecheck", "tsc", ["--noEmit"], .build),
        ]
    case .gradle:
        return [
            task("Java: Build (Gradle)", "./gradlew", ["build"], .build),
            task("Java: Run (Gradle)", "./gradlew", ["run"], .run),
            task("Java: Test (Gradle)", "./gradlew", ["test"], .test),
        ]
    case .blood:
        return []
    }
}

/// A `TasksFile` pre-populated with the defaults for `kinds`.
///
/// Kinds are emitted in `ProjectKind.all` order and deduplicated,
/// so the result does not depend on the caller's ordering.
public func tasksFile(for kinds: [ProjectKind]) -> TasksFile {
    var tasks: [TaskSpec] = []
    for kind in ProjectKind.all where kinds.contains(kind) {
        tasks.append(contentsOf: defaultTasks(for: kind))
    }
    return TasksFile(tasks: tasks)
}

/// Discovers the tasks available in a workspace folder (issue #25):
/// the project's `.kestrel/tasks.json` when present, otherwise the
/// built-in defaults for the kinds detected from the folder's root
/// listing. A present-but-invalid tasks file yields its tasks as
/// empty plus an error message to show the user (never a silent
/// fallback to defaults the project did not ask for). Returns an
/// empty list when neither applies — callers decide what empty
/// means (the window offers the Python `$FILE` run task for
/// Advent-of-Code-style folders, see `EditorWindowView`).
public func discoveredTasks(in folderURL: URL) -> (tasks: [TaskSpec], error: String?) {
    let tasksURL = folderURL.appendingPathComponent(tasksFileRelativePath)
    if FileManager.default.fileExists(atPath: tasksURL.path) {
        do {
            let data = try Data(contentsOf: tasksURL)
            guard let text = String(data: data, encoding: .utf8) else {
                return ([], "`.kestrel/tasks.json` is not UTF-8 text, so Kestrel can't read its tasks.")
            }
            let parsed = try parseTasksFile(text)
            return (parsed.tasks, nil)
        } catch let error as TasksFileParseError {
            return ([], error.localizedDescription)
        } catch {
            return ([], "Couldn't read `.kestrel/tasks.json`: \(error.localizedDescription)")
        }
    }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? []
    return (tasksFile(for: detectProjectKinds(paths: names)).tasks, nil)
}
