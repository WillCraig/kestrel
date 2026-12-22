// Ported from core/crates/tasks/src/defaults.rs
// Built-in default tasks per project kind, and detection of project kinds
// from workspace marker files.
import Foundation

/// A kind of project Kestrel can offer built-in tasks for.
public enum ProjectKind: Int, CaseIterable, Comparable, Hashable, Sendable {
    case swift = 0
    case rust
    case cmake
    case make
    case python
    case typeScript
    case gradle
    case blood

    /// All kinds in canonical order.
    public static let all: [ProjectKind] = ProjectKind.allCases

    public static func < (lhs: ProjectKind, rhs: ProjectKind) -> Bool {
        lhs.rawValue < rhs.rawValue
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

    /// Whether built-in tasks for this kind are still TBD.
    public var isTbd: Bool {
        self == .blood
    }

    /// The workspace-root marker file that identifies this kind, if any.
    public var marker: String? {
        markers.first
    }

    /// Every workspace-root file name that identifies this kind.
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

    /// The kind identified by a bare file name such as `"Cargo.toml"`.
    public static func fromMarker(_ fileName: String) -> ProjectKind? {
        for kind in ProjectKind.all {
            if kind.markers.contains(fileName) {
                return kind
            }
        }
        return nil
    }
}

/// Detects project kinds from a set of paths (typically a directory listing).
public func detectKinds(paths: [String]) -> [ProjectKind] {
    var found: Set<ProjectKind> = []
    for path in paths {
        guard let name = pathFileName(path) else { continue }
        if let kind = ProjectKind.fromMarker(name) {
            found.insert(kind)
        }
    }
    if found.contains(.cmake) {
        found.remove(.make)
    }
    return ProjectKind.all.filter { found.contains($0) }
}

/// Detects project kinds from the top level of `root`.
public func detectInDir(_ root: String) -> [ProjectKind] {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root) else {
        return []
    }
    return detectKinds(paths: entries)
}

private func defaultTask(
    _ label: String, _ command: String, _ args: [String], _ group: TaskGroup
) -> TaskSpec {
    var spec = TaskSpec(label: label, command: command)
    spec.args = args
    spec.group = group
    return spec
}

/// Built-in starting tasks for a project kind.
public func defaultTasksFor(_ kind: ProjectKind) -> [TaskSpec] {
    switch kind {
    case .swift:
        return [
            defaultTask("Swift: Build", "swift", ["build"], .build),
            defaultTask("Swift: Run", "swift", ["run"], .run),
            defaultTask("Swift: Test", "swift", ["test"], .test),
        ]
    case .rust:
        return [
            defaultTask("Rust: Build", "cargo", ["build"], .build),
            defaultTask("Rust: Run", "cargo", ["run"], .run),
            defaultTask("Rust: Test", "cargo", ["test"], .test),
        ]
    case .cmake:
        return [
            defaultTask("C/C++: Configure (CMake)", "cmake", ["-S", ".", "-B", "build"], .build),
            defaultTask("C/C++: Build (CMake)", "cmake", ["--build", "build"], .build),
            defaultTask("C/C++: Test (CMake)", "ctest", ["--test-dir", "build"], .test),
        ]
    case .make:
        return [
            defaultTask("C/C++: Build (Make)", "make", [], .build),
            defaultTask("C/C++: Run (Make)", "make", ["run"], .run),
            defaultTask("C/C++: Test (Make)", "make", ["test"], .test),
        ]
    case .python:
        var run = defaultTask("Python: Run", "python3", ["$FILE"], .run)
        run.env["PYTHONUNBUFFERED"] = "1"
        return [
            defaultTask("Python: Build", "python3", ["-m", "compileall", "."], .build),
            run,
            defaultTask("Python: Test", "python3", ["-m", "pytest"], .test),
        ]
    case .typeScript:
        return [
            defaultTask("TypeScript: Build", "npm", ["run", "build"], .build),
            defaultTask("TypeScript: Run", "npm", ["start"], .run),
            defaultTask("TypeScript: Test", "npm", ["test"], .test),
            defaultTask("TypeScript: Typecheck", "tsc", ["--noEmit"], .build),
        ]
    case .gradle:
        return [
            defaultTask("Java: Build (Gradle)", "./gradlew", ["build"], .build),
            defaultTask("Java: Run (Gradle)", "./gradlew", ["run"], .run),
            defaultTask("Java: Test (Gradle)", "./gradlew", ["test"], .test),
        ]
    case .blood:
        return []
    }
}

/// A `TasksFile` pre-populated with the defaults for `kinds`.
public func tasksFileFor(_ kinds: [ProjectKind]) -> TasksFile {
    var tasks: [TaskSpec] = []
    for kind in ProjectKind.all where kinds.contains(kind) {
        tasks.append(contentsOf: defaultTasksFor(kind))
    }
    return TasksFile(tasks: tasks)
}
