import XCTest
import Foundation
@testable import KestrelGit

final class RepoTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kestrel-git-atomic-test-\(getpid())-\(nextTempNumber())"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func names(in dir: String) -> [String] {
        let list = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return list.sorted()
    }

    // core/crates/git/src/repo.rs::git_error_display_and_source
    func testGitErrorDisplayAndSource() {
        let cancelled = GitError.cancelled
        XCTAssertEqual(cancelled.description, "operation cancelled")
        let walk = GitError.walk("boom")
        XCTAssertTrue(walk.description.contains("boom"))
    }

    // core/crates/git/src/repo.rs::bytes_to_path_roundtrip
    func testBytesToPathRoundtrip() {
        XCTAssertEqual(bytesToPath(Array("src/main.rs".utf8)), GitBytePath("src/main.rs"))
        XCTAssertEqual(bytesToPath([]), GitBytePath(""))
    }

    // core/crates/git/src/repo.rs::bytes_to_path_preserves_non_utf8
    func testBytesToPathPreservesNonUTF8() {
        let raw: [UInt8] = Array("bad-".utf8) + [0xFF] + Array("-name.rs".utf8)
        let path = bytesToPath(raw)
        XCTAssertEqual(path.bytes, raw, "non-UTF-8 bytes must survive the conversion")
    }

    // core/crates/git/src/repo.rs::write_atomic_creates_replaces_exactly_and_leaves_no_temp
    func testWriteAtomicCreatesReplacesExactlyAndLeavesNoTemp() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/f.txt"
        try writeAtomic(file, data: Data("hello\r\n".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("hello\r\n".utf8))
        try writeAtomic(file, data: Data("x".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("x".utf8))
        XCTAssertEqual(names(in: dir), ["f.txt"])
    }

    // core/crates/git/src/repo.rs::write_atomic_preserves_existing_mode
    func testWriteAtomicPreservesExistingMode() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/script.sh"
        try writeAtomic(file, data: Data("#!/bin/sh\n".utf8))
        XCTAssertTrue(chmodPath(file, 0o750))
        try writeAtomic(file, data: Data("#!/bin/sh\nexit 0\n".utf8))
        let st = try XCTUnwrap(lstatPath(file))
        XCTAssertEqual(st.permissions & 0o777, 0o750)
    }

    // core/crates/git/src/repo.rs::write_atomic_with_mode_applies_override_mode
    func testWriteAtomicWithModeAppliesOverrideMode() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/data.txt"
        try writeAtomic(file, data: Data("one".utf8))
        _ = chmodPath(file, 0o644)
        try writeAtomicWithMode(file, data: Data("two".utf8), modeOverride: 0o600)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("two".utf8))
        var st = try XCTUnwrap(lstatPath(file))
        XCTAssertEqual(st.permissions & 0o7777, 0o600)
        try writeAtomicWithMode(file, data: Data("three".utf8), modeOverride: nil)
        st = try XCTUnwrap(lstatPath(file))
        XCTAssertEqual(st.permissions & 0o7777, 0o600)
    }

    // core/crates/git/src/repo.rs::write_atomic_long_filename_at_name_max
    func testWriteAtomicLongFilenameAtNameMax() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let name = String(repeating: "a", count: 251) + ".txt"
        XCTAssertEqual(name.utf8.count, 255)
        let file = dir + "/" + name
        try writeAtomic(file, data: Data("data".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("data".utf8))
        try writeAtomic(file, data: Data("x".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("x".utf8))
        XCTAssertEqual(names(in: dir), [name])
    }

    // core/crates/git/src/repo.rs::write_atomic_skips_stale_temp_from_crashed_process
    func testWriteAtomicSkipsStaleTempFromCrashedProcess() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/f.txt"
        try writeAtomic(file, data: Data("old".utf8))
        let firstCounter = nextAtomicCounter()
        var planted: [String] = []
        for c in firstCounter..<(firstCounter + 8) {
            let name = ".kestrel-git-tmp-\(getpid())-\(c)-f.txt"
            try Data("stale".utf8).write(to: URL(fileURLWithPath: dir + "/" + name))
            planted.append(name)
        }
        try writeAtomic(file, data: Data("new content".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("new content".utf8))
        for name in planted {
            XCTAssertEqual(
                try Data(contentsOf: URL(fileURLWithPath: dir + "/" + name)),
                Data("stale".utf8),
                "stale temp \(name) must be left untouched")
        }
    }

    // core/crates/git/src/repo.rs::write_atomic_missing_parent_errors_without_litter
    func testWriteAtomicMissingParentErrorsWithoutLitter() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/nope/f.txt"
        XCTAssertThrowsError(try writeAtomic(file, data: Data("x".utf8)))
        XCTAssertEqual(names(in: dir), [])
    }

    // core/crates/git/src/repo.rs::refuse_symlinked_parent_path_checks_only_parent_components
    func testRefuseSymlinkedParentPathChecksOnlyParentComponents() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let root = dir
        try FileManager.default.createDirectory(
            atPath: root + "/real/deep", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root + "/linkdir", withDestinationPath: "real")
        try FileManager.default.createSymbolicLink(
            atPath: root + "/link", withDestinationPath: "real/deep")
        // Final-component symlink and missing ancestors pass.
        XCTAssertNoThrow(try refuseSymlinkedParentPath(workDir: root, rel: "link"))
        XCTAssertNoThrow(try refuseSymlinkedParentPath(workDir: root, rel: "missing/file.txt"))
        XCTAssertNoThrow(try refuseSymlinkedParentPath(workDir: root, rel: "real/deep/file.txt"))
        XCTAssertNoThrow(try refuseSymlinkedParentPath(workDir: root, rel: "file.txt"))
        // Symlinked parents at first and deeper level refuse.
        XCTAssertThrowsError(try refuseSymlinkedParentPath(workDir: root, rel: "linkdir/file.txt")) { e in
            guard case GitError.invalidPath(let m) = e else {
                return XCTFail("expected InvalidPath, got \(e)")
            }
            XCTAssertTrue(m.contains("linkdir/file.txt"), "\(m)")
        }
        XCTAssertThrowsError(try refuseSymlinkedParentPath(workDir: root, rel: "link/file.txt"))
    }

    // core/crates/git/src/repo.rs::write_atomic_failure_leaves_original_intact
    func testWriteAtomicFailureLeavesOriginalIntact() throws {
        let dir = tempDir()
        defer {
            _ = chmodPath(dir, 0o755)
            try? FileManager.default.removeItem(atPath: dir)
        }
        let file = dir + "/keep.txt"
        try writeAtomic(file, data: Data("original".utf8))
        _ = chmodPath(dir, 0o500)
        var result: Error?
        do { try writeAtomic(file, data: Data("replacement".utf8)) } catch { result = error }
        _ = chmodPath(dir, 0o755)
        if result == nil { return }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("original".utf8))
        XCTAssertEqual(names(in: dir), ["keep.txt"])
    }
}
