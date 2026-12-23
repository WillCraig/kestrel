import XCTest

@testable import KestrelProject

final class ScanTests: XCTestCase {
    private func makeTree(_ name: String) throws -> String {
        let root = NSTemporaryDirectory() + "kestrel-scan-\(name)-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }
    private func write(_ root: String, _ rel: String, _ content: String = "") throws {
        let full = root + "/" + rel
        try FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try content.write(toFile: full, atomically: true, encoding: .utf8)
    }

    // core/crates/project/src/scan.rs::scans_nested_tree_with_sorted_children_and_metadata
    func testScanNestedSorted() throws {
        let root = try makeTree("basic")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "src/main.rs", "fn main() {}\n")
        try write(root, "README.md", "readme")
        try write(root, "src/lib.rs", "")
        try FileManager.default.createDirectory(
            atPath: root + "/empty", withIntermediateDirectories: true)
        let tree = try FileTree.scan(root: root)
        XCTAssertEqual(tree.rootEntry?.kind, .directory)
        XCTAssertTrue(tree.containsPath(""))
        XCTAssertTrue(tree.containsPath("."))
        XCTAssertEqual(tree.entryByPath("src/main.rs")?.kind, .file)
        XCTAssertEqual(tree.entryByPath("src/main.rs")?.size, 13)
        XCTAssertNotNil(tree.entryByPath("src/main.rs")?.modified)
        let rootChildren = tree.children(tree.rootId).compactMap { tree.get($0)?.fileName }
        // Directories first, then files, each sorted.
        XCTAssertEqual(rootChildren, ["empty", "src", "README.md"])
        let srcId = tree.idByPath("src")!
        let srcChildren = tree.children(srcId).compactMap { tree.get($0)?.fileName }
        XCTAssertEqual(srcChildren, ["lib.rs", "main.rs"])
        XCTAssertEqual(tree.fileCount, 3)
        XCTAssertEqual(tree.directoryCount, 3)
        XCTAssertEqual(tree.descendants(tree.rootId).count, 5)
        XCTAssertEqual(tree.entryByPath("/absolute")?.path, nil)
        XCTAssertNil(tree.entryByPath("../escape"))
    }

    // scan.rs::honours_root_gitignore_and_dot_ignore_with_negation
    func testIgnoreFilesAndNegation() throws {
        let root = try makeTree("ignore")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, ".gitignore", "*.log\n!keep.log\nbuild/\n")
        try write(root, ".ignore", "secret.txt\n")
        try write(root, "a.log")
        try write(root, "keep.log")
        try write(root, "secret.txt")
        try write(root, "ok.txt")
        let tree = try FileTree.scan(root: root)
        XCTAssertTrue(tree.containsPath("keep.log"))
        XCTAssertTrue(tree.containsPath("ok.txt"))
        XCTAssertFalse(tree.containsPath("a.log"))
        XCTAssertFalse(tree.containsPath("secret.txt"))
        // .gitignore itself is visible by default.
        XCTAssertTrue(tree.containsPath(".gitignore"))
    }

    // core/crates/project/src/scan.rs::honours_nested_gitignores
    func testNestedGitignore() throws {
        let root = try makeTree("nested")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, ".gitignore", "*.tmp\n")
        try write(root, "top.tmp", "nope")
        try write(root, "sub/.gitignore", "gen.rs\n!y.tmp\n")
        try write(root, "sub/gen.rs", "nope")
        try write(root, "sub/keep.rs", "ok")
        try write(root, "sub/y.tmp", "negated by sub")
        try write(root, "sub/z.tmp", "nope")
        try write(root, "other/gen.rs", "ok elsewhere")
        let tree = try FileTree.scan(root: root)
        XCTAssertFalse(tree.containsPath("top.tmp"))
        XCTAssertFalse(tree.containsPath("sub/gen.rs"))
        XCTAssertFalse(tree.containsPath("sub/z.tmp"))
        XCTAssertTrue(tree.containsPath("sub/keep.rs"))
        XCTAssertTrue(
            tree.containsPath("sub/y.tmp"), "nested negation overrides the root *.tmp rule")
        XCTAssertTrue(tree.containsPath("other/gen.rs"))
        // Scoping: the sub/.gitignore gen.rs rule must not leak to root-level
        // or sibling directories.
        try write(root, "gen.rs", "root gen")
        let scoped = try FileTree.scan(root: root)
        XCTAssertTrue(scoped.containsPath("gen.rs"))
        XCTAssertFalse(scoped.containsPath("sub/gen.rs"))
        XCTAssertTrue(scoped.containsPath("other/gen.rs"))
    }

    // scan.rs::default_ignored_dirs_are_pruned_and_configurable
    func testDefaultIgnoredDirs() throws {
        let root = try makeTree("defaults")
        defer { try? FileManager.default.removeItem(atPath: root) }
        for dir in [".git", "node_modules", "target", "src"] {
            try write(root, "\(dir)/file.txt")
        }
        let tree = try FileTree.scan(root: root)
        XCTAssertFalse(tree.containsPath(".git"))
        XCTAssertFalse(tree.containsPath("node_modules"))
        XCTAssertFalse(tree.containsPath("target"))
        XCTAssertTrue(tree.containsPath("src/file.txt"))
        var opts = ScanOptions()
        opts.useDefaultIgnores = false
        opts.ignoredDirNames = ["src"]
        let tree2 = try FileTree.scan(root: root, options: opts)
        XCTAssertFalse(tree2.containsPath("src/file.txt"))
        XCTAssertTrue(tree2.containsPath("target/file.txt"))
    }

    // scan.rs::hidden_files_included_by_default_and_excluded_on_request
    func testHiddenToggle() throws {
        let root = try makeTree("hidden")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, ".hidden")
        try write(root, "visible")
        XCTAssertTrue(try FileTree.scan(root: root).containsPath(".hidden"))
        var opts = ScanOptions()
        opts.includeHidden = false
        XCTAssertFalse(try FileTree.scan(root: root, options: opts).containsPath(".hidden"))
        XCTAssertTrue(try FileTree.scan(root: root, options: opts).containsPath("visible"))
    }

    // scan.rs::max_depth_limits_the_walk
    func testMaxDepth() throws {
        let root = try makeTree("depth")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "a/b/c.txt")
        var opts = ScanOptions()
        opts.maxDepth = 1
        let tree = try FileTree.scan(root: root, options: opts)
        XCTAssertTrue(tree.containsPath("a"))
        XCTAssertFalse(tree.containsPath("a/b"))
        opts.maxDepth = 0
        let tree0 = try FileTree.scan(root: root, options: opts)
        XCTAssertEqual(tree0.len, 1)
    }

    // scan.rs::empty_directory_scans_to_a_bare_root
    func testEmptyDir() throws {
        let root = try makeTree("empty")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let tree = try FileTree.scan(root: root)
        XCTAssertEqual(tree.len, 1)
        XCTAssertEqual(tree.rootEntry?.children, [])
    }

    // scan.rs::scan_rejects_missing_and_file_roots
    func testBadRoots() throws {
        let root = try makeTree("bad")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "file.txt")
        XCTAssertThrowsError(try FileTree.scan(root: root + "/missing")) { e in
            guard case .some(.rootNotFound) = e as? ScanError else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try FileTree.scan(root: root + "/file.txt")) { e in
            guard case .some(.rootNotDirectory) = e as? ScanError else { return XCTFail("\(e)") }
        }
    }

    // scan.rs::rescan_dir_is_incremental_and_preserves_ids
    func testRescanPreservesIds() throws {
        let root = try makeTree("rescan")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "src/a.rs")
        try write(root, "src/b.rs")
        try write(root, "top.txt")
        var tree = try FileTree.scan(root: root)
        let srcId = tree.idByPath("src")!
        let aId = tree.idByPath("src/a.rs")!
        let topId = tree.idByPath("top.txt")!
        try write(root, "src/c.rs")
        try FileManager.default.removeItem(atPath: root + "/src/b.rs")
        try FileManager.default.removeItem(atPath: root + "/top.txt")
        let report = try tree.rescanDir("src")
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(report.removed, 1)
        XCTAssertEqual(tree.idByPath("src"), srcId)
        XCTAssertEqual(tree.idByPath("src/a.rs"), aId)
        XCTAssertTrue(tree.containsPath("src/c.rs"))
        XCTAssertFalse(tree.containsPath("src/b.rs"))
        let newId = tree.idByPath("src/c.rs")!
        XCTAssertGreaterThan(newId, topId)
        // rescanned dir counts include the dir itself in unchanged (src id, a.rs)
        XCTAssertGreaterThanOrEqual(report.unchanged, 1)
    }

    // scan.rs::rescan_of_deleted_directory_removes_its_subtree
    func testRescanDeletedDir() throws {
        let root = try makeTree("deleted")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "d/a.rs")
        var tree = try FileTree.scan(root: root)
        try FileManager.default.removeItem(atPath: root + "/d")
        let report = try tree.rescanDir("d")
        XCTAssertEqual(report.removed, 2)
        XCTAssertFalse(tree.containsPath("d"))
        XCTAssertTrue(tree.containsPath(""))
    }

    // scan.rs::symlinks_are_recorded_not_followed_by_default
    func testSymlinksNotFollowed() throws {
        let root = try makeTree("symlink")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "real/f.txt")
        try FileManager.default.createDirectory(
            atPath: root + "/links", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root + "/links/dirlink", withDestinationPath: root + "/real")
        let tree = try FileTree.scan(root: root)
        let entry = tree.entryByPath("links/dirlink")
        XCTAssertEqual(entry?.kind, .symlink)
        XCTAssertEqual(entry?.isSymlink, true)
        XCTAssertFalse(tree.containsPath("links/dirlink/f.txt"))
    }

    // core/crates/project/src/scan.rs::rescan_rejects_escapes_files_and_orphans
    func testRescanErrors() throws {
        let root = try makeTree("errors")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try write(root, "src/main.rs", "fn main() {}")
        var tree = try FileTree.scan(root: root)
        XCTAssertThrowsError(try tree.rescanDir("../outside")) { e in
            guard case .some(.invalidPath) = e as? ScanError else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try tree.rescanDir("/absolute/path")) { e in
            guard case .some(.invalidPath) = e as? ScanError else { return XCTFail("\(e)") }
        }
        XCTAssertThrowsError(try tree.rescanDir("src/main.rs")) { e in
            guard case .some(.notADirectory) = e as? ScanError else { return XCTFail("\(e)") }
        }
        // Parent chain missing from the tree (max-depth scan): the new
        // subtree cannot be attached.
        try write(root, "src/deeper/inner/x.rs", "x")
        var shallow = ScanOptions()
        shallow.maxDepth = 1
        var shallowTree = try FileTree.scan(root: root, options: shallow)
        XCTAssertFalse(shallowTree.containsPath("src/deeper"))
        XCTAssertThrowsError(try shallowTree.rescanDir("src/deeper/inner")) { e in
            guard case .some(.parentNotInTree) = e as? ScanError else { return XCTFail("\(e)") }
        }
    }
}
