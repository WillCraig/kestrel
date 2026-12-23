import Foundation
import KestrelTestSupport
import XCTest

@testable import KestrelTasks

final class DefaultsTests: XCTestCase {
    private func hasGroup(_ tasks: [TaskSpec], _ group: TaskGroup) -> Bool {
        tasks.contains { $0.group == group }
    }

    // core/crates/tasks/src/defaults.rs::detects_each_marker
    func testDetectsEachMarker() {
        let cases: [(String, ProjectKind)] = [
            ("Package.swift", .swift),
            ("Cargo.toml", .rust),
            ("CMakeLists.txt", .cmake),
            ("Makefile", .make),
            ("pyproject.toml", .python),
            ("package.json", .typeScript),
            ("build.gradle", .gradle),
        ]
        for (marker, kind) in cases {
            XCTAssertEqual(ProjectKind.fromMarker(marker), kind, marker)
            XCTAssertEqual(kind.marker, marker, marker)
            XCTAssertEqual(detectKinds(paths: [marker]), [kind], marker)
        }
        XCTAssertNil(ProjectKind.blood.marker)
        for k in ProjectKind.all {
            if let m = k.marker {
                XCTAssertTrue(detectKinds(paths: [m]).contains(k))
            }
        }
    }

    // core/crates/tasks/src/defaults.rs::ignores_non_markers_and_matches_nested_paths
    func testIgnoresNonMarkersAndMatchesNestedPaths() {
        XCTAssertEqual(
            detectKinds(paths: ["README.md", "src/main.rs", "cargo.toml"]),
            [])
        XCTAssertEqual(
            detectKinds(paths: ["crates/foo/Cargo.toml"]),
            [.rust])
        XCTAssertNil(ProjectKind.fromMarker(""))
        XCTAssertNil(ProjectKind.fromMarker("Cargo.toml.bak"))
    }

    // core/crates/tasks/src/defaults.rs::gradle_markers_kts_and_wrapper_detect_once
    func testGradleMarkersKtsAndWrapperDetectOnce() {
        for marker in ["build.gradle", "build.gradle.kts", "gradlew"] {
            XCTAssertEqual(ProjectKind.fromMarker(marker), .gradle, marker)
            XCTAssertEqual(detectKinds(paths: [marker]), [.gradle], marker)
        }
        XCTAssertEqual(
            detectKinds(paths: [
                "build.gradle.kts", "/aoc/gradlew", "/aoc/settings.gradle.kts", "sub/build.gradle",
            ]),
            [.gradle])
        XCTAssertEqual(ProjectKind.gradle.marker, "build.gradle")
        XCTAssertEqual(ProjectKind.gradle.markers, ["build.gradle", "build.gradle.kts", "gradlew"])
        XCTAssertNil(ProjectKind.fromMarker("Build.gradle"))
        XCTAssertNil(ProjectKind.fromMarker("gradle"))
        XCTAssertNil(ProjectKind.fromMarker("settings.gradle"))
    }

    // core/crates/tasks/src/defaults.rs::gradle_defaults_use_the_wrapper
    func testGradleDefaultsUseTheWrapper() {
        let tasks = defaultTasksFor(.gradle)
        XCTAssertEqual(tasks.count, 3)
        for t in tasks {
            XCTAssertEqual(t.command, "./gradlew", t.label)
        }
        XCTAssertEqual(tasks.first { $0.group == .run }?.args, ["run"])
        XCTAssertFalse(ProjectKind.gradle.isTbd)
    }

    // core/crates/tasks/src/defaults.rs::cmake_takes_precedence_over_make
    func testCmakeTakesPrecedenceOverMake() {
        XCTAssertEqual(detectKinds(paths: ["Makefile", "CMakeLists.txt"]), [.cmake])
    }

    // core/crates/tasks/src/defaults.rs::detection_deduplicates_and_orders_canonically
    func testDetectionDeduplicatesAndOrdersCanonically() {
        let a = detectKinds(paths: [
            "package.json", "Cargo.toml", "sub/Cargo.toml", "Package.swift",
        ])
        let b = detectKinds(paths: ["Package.swift", "Cargo.toml", "package.json"])
        XCTAssertEqual(a, b)
        XCTAssertEqual(a, [.swift, .rust, .typeScript])
    }

    // core/crates/tasks/src/defaults.rs::every_kind_except_blood_has_build_and_test_defaults
    func testEveryKindExceptBloodHasBuildAndTestDefaults() {
        for kind in ProjectKind.all {
            let tasks = defaultTasksFor(kind)
            if kind.isTbd {
                XCTAssertTrue(tasks.isEmpty, "\(kind) is TBD and must have no tasks")
                continue
            }
            XCTAssertTrue(hasGroup(tasks, .build), "\(kind) needs a build task")
            XCTAssertTrue(hasGroup(tasks, .test), "\(kind) needs a test task")
            for t in tasks {
                XCTAssertFalse(t.command.isEmpty, "\(kind) task \(t.label) has no command")
                XCTAssertNotNil(t.group, "\(kind) task \(t.label) is ungrouped")
            }
        }
        XCTAssertTrue(ProjectKind.blood.isTbd)
        XCTAssertFalse(ProjectKind.rust.isTbd)
    }

    // core/crates/tasks/src/defaults.rs::run_defaults_where_conventional
    func testRunDefaultsWhereConventional() {
        for kind in [ProjectKind.swift, .rust, .make, .python, .typeScript, .gradle] {
            XCTAssertTrue(hasGroup(defaultTasksFor(kind), .run), "\(kind) should have a run task")
        }
        XCTAssertFalse(hasGroup(defaultTasksFor(.cmake), .run))
    }

    // core/crates/tasks/src/defaults.rs::python_run_uses_file_var_and_unbuffered_env
    func testPythonRunUsesFileVarAndUnbufferedEnv() {
        let run = defaultTasksFor(.python).first { $0.group == .run }!
        XCTAssertEqual(run.command, "python3")
        XCTAssertEqual(run.args, ["$FILE"])
        XCTAssertEqual(run.env["PYTHONUNBUFFERED"], "1")
    }

    // core/crates/tasks/src/defaults.rs::tasks_file_for_concatenates_dedupes_and_orders
    func testTasksFileForConcatenatesDedupesAndOrders() {
        let file = tasksFileFor([.rust, .swift, .rust])
        XCTAssertEqual(file.tasks.count, 6)
        XCTAssertEqual(file.tasks[0].label, "Swift: Build")
        XCTAssertEqual(file.tasks[3].label, "Rust: Build")

        XCTAssertTrue(tasksFileFor([]).tasks.isEmpty)
        XCTAssertTrue(tasksFileFor([.blood]).tasks.isEmpty)
    }

    // core/crates/tasks/src/defaults.rs::detect_in_dir_reads_top_level_only
    func testDetectInDirReadsTopLevelOnly() {
        let root = NSTemporaryDirectory() + "/kestrel-tasks-detect-test-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: root + "/nested", withIntermediateDirectories: true)
        for name in ["Package.swift", "Cargo.toml", "build.gradle.kts", "gradlew"] {
            fm.createFile(atPath: root + "/" + name, contents: Data())
        }
        fm.createFile(atPath: root + "/nested/pyproject.toml", contents: Data())

        XCTAssertEqual(detectInDir(root), [.swift, .rust, .gradle])
        XCTAssertEqual(detectInDir("/nonexistent/kestrel-tasks-detect-test"), [])
    }

    private let anyPaths = [
        "Package.swift", "Cargo.toml", "CMakeLists.txt", "Makefile", "pyproject.toml",
        "package.json", "build.gradle", "build.gradle.kts", "gradlew", "README.md",
        "src/main.rs", "cargo.toml", "x/Cargo.toml", "deep/nested/Makefile",
        "deep/nested/build.gradle.kts",
    ]

    // core/crates/tasks/src/defaults.rs::prop::detection_is_order_independent
    func testDetectionIsOrderIndependent() {
        var rng = SplitMix64(seed: 0xD0D0_D001)
        for _ in 0..<256 {
            let count = Int(rng.nextInt(upperBound: 16))
            var paths: [String] = []
            for _ in 0..<count {
                paths.append(anyPaths[Int(rng.nextInt(upperBound: anyPaths.count))])
            }
            let forward = detectKinds(paths: paths)
            let backward = detectKinds(paths: paths.reversed())
            XCTAssertEqual(forward, backward)
        }
    }

    // core/crates/tasks/src/defaults.rs::prop::detection_has_no_duplicates_and_is_sound
    func testDetectionHasNoDuplicatesAndIsSound() {
        var rng = SplitMix64(seed: 0xD0D0_D002)
        for _ in 0..<256 {
            let count = Int(rng.nextInt(upperBound: 16))
            var paths: [String] = []
            for _ in 0..<count {
                paths.append(anyPaths[Int(rng.nextInt(upperBound: anyPaths.count))])
            }
            let kinds = detectKinds(paths: paths)
            XCTAssertEqual(kinds.count, Set(kinds).count)
            for kind in kinds {
                let present = kind.markers.contains { marker in
                    paths.contains { pathFileName($0) == marker }
                }
                XCTAssertTrue(present, "kind \(kind) reported but no marker present")
            }
            XCTAssertFalse(kinds.contains(.cmake) && kinds.contains(.make))
        }
    }
}
