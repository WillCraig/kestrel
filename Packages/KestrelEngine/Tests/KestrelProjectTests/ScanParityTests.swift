import Foundation
import KestrelTestSupport
import XCTest

@testable import KestrelProject

final class ScanParityTests: XCTestCase {
    private func makeTree(_ tag: String) throws -> String {
        let root = NSTemporaryDirectory() + "kestrel-scan-parity-\(tag)-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }
    private func write(_ root: String, _ rel: String, _ content: String = "") throws {
        let full = root + "/" + rel
        try FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try content.write(toFile: full, atomically: true, encoding: .utf8)
    }
    private func remove(_ root: String, _ rel: String) throws {
        try FileManager.default.removeItem(atPath: root + "/" + rel)
    }
    private func testOptions() -> ScanOptions {
        var options = ScanOptions()
        options.respectGlobalGitignore = false
        options.respectParentIgnores = false
        return options
    }
    private func assertTreeInvariants(
        _ tree: FileTree, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let root = tree.rootEntry else {
            return XCTFail("root entry exists", file: file, line: line)
        }
        XCTAssertEqual(root.path, "", file: file, line: line)
        XCTAssertNil(root.parent, file: file, line: line)
        var ids = Set<EntryId>()
        for entry in tree.allEntries {
            XCTAssertTrue(entry.id.isValid, file: file, line: line)
            XCTAssertTrue(ids.insert(entry.id).inserted, "duplicate id", file: file, line: line)
            XCTAssertEqual(
                tree.idByPath(entry.path), entry.id, "path index round-trip", file: file, line: line
            )
            XCTAssertEqual(tree.get(entry.id), entry, file: file, line: line)
            if let parentId = entry.parent {
                guard let parent = tree.get(parentId) else {
                    XCTFail("parent exists", file: file, line: line)
                    continue
                }
                XCTAssertTrue(
                    parent.children.contains(entry.id), "parent lists child", file: file, line: line
                )
                XCTAssertEqual(parentOfPath(entry.path), parent.path, file: file, line: line)
            }
            var seen = Set<EntryId>()
            var previous: FileEntry? = nil
            for childId in entry.children {
                XCTAssertTrue(
                    seen.insert(childId).inserted, "duplicate child", file: file, line: line)
                guard let child = tree.get(childId) else {
                    XCTFail("child exists", file: file, line: line)
                    continue
                }
                XCTAssertEqual(child.parent, entry.id, file: file, line: line)
                if let prev = previous {
                    let order = entryLess(prev, child)
                    XCTAssertTrue(order, "children sorted", file: file, line: line)
                }
                previous = child
            }
        }
        XCTAssertEqual(ids.count, tree.len, "entry count matches id set", file: file, line: line)
    }
    private func parentOfPath(_ path: String) -> String {
        guard let idx = path.lastIndex(of: "/") else { return "" }
        return String(path[..<idx])
    }
    private func entryLess(_ a: FileEntry, _ b: FileEntry) -> Bool {
        let ra = a.kind.rawValue
        let rb = b.kind.rawValue
        if ra != rb { return ra < rb }
        return a.fileName < b.fileName
    }

    // core/crates/project/src/scan.rs::respects_gitignore_even_without_a_git_repository_by_default
    func testRespectsGitignoreWithoutGitRepositoryByDefault() throws {
        let root = try makeTree("no-git")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, ".gitignore", "ignored.rs\n")
        try write(root, "ignored.rs", "nope")
        try write(root, "kept.rs", "ok")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/.git"))
        let tree = try FileTree.scan(root: root, options: testOptions())
        XCTAssertFalse(tree.containsPath("ignored.rs"))
        XCTAssertTrue(tree.containsPath("kept.rs"))
    }

    // core/crates/project/src/scan.rs::parent_gitignore_applies_to_single_directory_rescan
    func testParentGitignoreAppliesToSingleDirectoryRescan() throws {
        let root = try makeTree("rescan-parent-ignore")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, ".gitignore", "*.log\n")
        try write(root, "src/main.rs", "fn main() {}")
        var options = testOptions()
        options.respectParentIgnores = true
        var tree = try FileTree.scan(root: root, options: options)
        try write(root, "src/debug.log", "noise")
        try write(root, "src/extra.rs", "ok")
        let report = try tree.rescanDir("src", options: options)
        XCTAssertTrue(report.errors.isEmpty, "errors: \(report.errors)")
        XCTAssertFalse(tree.containsPath("src/debug.log"))
        XCTAssertTrue(tree.containsPath("src/extra.rs"))
        assertTreeInvariants(tree)
    }

    // core/crates/project/src/scan.rs::full_rescan_preserves_survivor_ids_and_reuses_none
    func testFullRescanPreservesSurvivorIdsAndReusesNone() throws {
        let root = try makeTree("full-rescan")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "a.rs", "a")
        try write(root, "dir/b.rs", "b")
        let options = testOptions()
        var tree = try FileTree.scan(root: root, options: options)
        let rootId = tree.rootId
        let aId = try XCTUnwrap(tree.idByPath("a.rs"))
        let bId = try XCTUnwrap(tree.idByPath("dir/b.rs"))
        let maxBefore = [rootId, aId, bId].map(\.rawValue).max()!
        try remove(root, "dir")
        try write(root, "c.rs", "c")
        let report = try tree.rescan(options: options)
        assertTreeInvariants(tree)
        XCTAssertEqual(tree.rootId, rootId)
        XCTAssertEqual(tree.idByPath("a.rs"), aId)
        XCTAssertNil(tree.get(bId), "removed dir id must not resolve")
        let cId = try XCTUnwrap(tree.idByPath("c.rs"))
        XCTAssertGreaterThan(cId.rawValue, maxBefore)
        XCTAssertEqual(report.removed, 2)
        XCTAssertEqual(report.added, 1)
    }

    // core/crates/project/src/scan.rs::rescan_can_attach_a_previously_unknown_directory
    func testRescanCanAttachPreviouslyUnknownDirectory() throws {
        let root = try makeTree("rescan-unknown")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "src/main.rs", "fn main() {}")
        var options = testOptions()
        options.maxDepth = 1
        var tree = try FileTree.scan(root: root, options: options)
        XCTAssertFalse(tree.containsPath("src/nested"))
        try write(root, "src/nested/deep.rs", "x")
        let report = try tree.rescanDir("src/nested", options: testOptions())
        XCTAssertEqual(report.added, 2)
        XCTAssertTrue(tree.containsPath("src/nested/deep.rs"))
        assertTreeInvariants(tree)
    }

    // core/crates/project/src/scan.rs::malformed_gitignore_is_reported_not_fatal
    func testMalformedGitignoreIsReportedNotFatal() throws {
        let root = try makeTree("bad-gitignore")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, ".gitignore", "[invalid\n")
        try write(root, "kept.rs", "ok")
        let tree = try FileTree.scan(root: root, options: testOptions())
        XCTAssertTrue(tree.containsPath("kept.rs"))
        XCTAssertFalse(tree.errors.isEmpty, "malformed .gitignore should surface as a ScanIssue")
    }

    // core/crates/project/src/scan.rs::non_utf8_file_names_scan_without_panicking
    func testNonUtf8FileNamesScanWithoutPanicking() throws {
        #if os(Linux)
            let root = try makeTree("non-utf8")
            defer { try? FileManager.default.removeItem(atPath: root) }
            let weird: [UInt8] = [0x66, 0xFF, 0x2E, 0x72, 0x73]
            let weirdPath = root + "/" + String(decoding: weird, as: UTF8.self)
            FileManager.default.createFile(atPath: weirdPath, contents: Data("x".utf8))
            try write(root, "plain.rs", "ok")
            let tree = try FileTree.scan(root: root, options: testOptions())
            assertTreeInvariants(tree)
            XCTAssertTrue(tree.allEntries.contains { $0.fileName.utf8.count == 4 })
        #else
            // Linux-only fixture: macOS APFS rejects invalid-UTF-8 names at creation
            // (EILSEQ). Verify that platform contract and that a decomposed Unicode
            // name (the closest APFS permits) scans cleanly without panicking.
            let root = try makeTree("unicode-name")
            defer { try? FileManager.default.removeItem(atPath: root) }
            let nfd = "cafe\u{301}.rs"
            try write(root, nfd, "x")
            try write(root, "plain.rs", "ok")
            let tree = try FileTree.scan(root: root, options: testOptions())
            assertTreeInvariants(tree)
            XCTAssertTrue(tree.allEntries.contains { $0.fileName == nfd })
            XCTAssertTrue(tree.containsPath("plain.rs"))
        #endif
    }

    // core/crates/project/src/lib.rs::ignores_build_dirs
    func testIgnoresBuildDirs() {
        XCTAssertTrue(isDefaultIgnored("app/node_modules/x.js"))
        XCTAssertTrue(isDefaultIgnored("target/debug/a"))
        XCTAssertFalse(isDefaultIgnored("src/main.rs"))
    }

    // core/crates/project/src/lib.rs::ignores_gradle_output_dirs
    func testIgnoresGradleOutputDirs() {
        XCTAssertTrue(isDefaultIgnored("build/classes/java/main/Day01.class"))
        XCTAssertTrue(isDefaultIgnored(".gradle/8.5/checksums.bin"))
        XCTAssertFalse(isDefaultIgnored("buildSrc/src/main/java/Build.java"))
        XCTAssertTrue(isDefaultIgnored("src/build/Day01.java"))
    }

    // core/crates/project/src/scan.rs::generated_trees_satisfy_invariants_and_stable_rescan
    func testGeneratedTreesSatisfyInvariantsAndStableRescanProperty() throws {
        func segment(_ rng: inout SplitMix64) -> String {
            let first = "abc"[String.Index(utf16Offset: rng.nextInt(upperBound: 3), in: "abc")]
            let restChars = Array("abc0123456789_")
            let count = rng.nextInt(upperBound: 4)
            var out = String(first)
            for _ in 0..<count { out.append(restChars[rng.nextInt(upperBound: restChars.count)]) }
            return out
        }
        func relPath(_ rng: inout SplitMix64) -> String {
            let count = 1 + rng.nextInt(upperBound: 3)
            return (0..<count).map { _ in segment(&rng) }.joined(separator: "/")
        }
        let harness = PropertyHarness(seed: 0x5CA4, runs: 24)
        try harness.check(
            { rng in
                let count = rng.nextInt(upperBound: 13)
                return (0..<count).map { _ in relPath(&rng) }
            },
            { files in
                let unique = Set(files)
                guard unique.allSatisfy({ !$0.isEmpty }) else { return }
                // A file cannot also be an ancestor directory of another file.
                for a in unique {
                    for b in unique where a != b {
                        if b.hasPrefix(a + "/") { return }
                    }
                }
                let root = try makeTree("prop")
                defer { try? FileManager.default.removeItem(atPath: root) }
                for path in unique {
                    try write(root, path, "content-\(path)")
                }
                var options = testOptions()
                options.threads = 2
                var tree = try FileTree.scan(root: root, options: options)
                assertTreeInvariants(tree)
                for path in unique {
                    let entry = tree.entryByPath(path)
                    XCTAssertNotNil(entry, "generated file \(path) in tree")
                    XCTAssertEqual(entry?.isFile, true)
                }
                XCTAssertEqual(tree.fileCount, unique.count)
                let idsBefore = Dictionary(
                    uniqueKeysWithValues: tree.allEntries.map { ($0.path, $0.id) })
                let report = try tree.rescan(options: options)
                XCTAssertEqual(report.added, 0)
                XCTAssertEqual(report.removed, 0)
                for (path, id) in idsBefore {
                    XCTAssertEqual(tree.idByPath(path), id)
                }
                assertTreeInvariants(tree)
            })
    }
}
