import XCTest
import Foundation
import Darwin
@testable import KestrelGit

final class BranchUnitTests: XCTestCase {
    private func snapshotTempDir(_ label: String) -> String {
        let dir = NSTemporaryDirectory() + "kestrel-git-snapshot-\(label)-\(getpid())-\(nextTempNumber())"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // core/crates/git/src/branch.rs::snapshot_of_missing_path_is_missing
    func testSnapshotOfMissingPathIsMissing() throws {
        let dir = snapshotTempDir("missing")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let abs = dir + "/gone.txt"
        let snapshot = try WorktreeSnapshot.of(abs)
        XCTAssertEqual(snapshot, .missing)
    }

    // core/crates/git/src/branch.rs::snapshot_of_unreadable_file_errors_and_preserves_it
    func testSnapshotOfUnreadableFileErrorsAndPreservesIt() throws {
        let dir = snapshotTempDir("unreadable")
        defer {
            _ = chmodPath(dir, 0o755)
            try? FileManager.default.removeItem(atPath: dir)
        }
        let abs = dir + "/dirty.txt"
        try Data("user bytes".utf8).write(to: URL(fileURLWithPath: abs))
        _ = chmodPath(abs, 0o000)
        if (try? Data(contentsOf: URL(fileURLWithPath: abs))) != nil {
            _ = chmodPath(abs, 0o644)
            return
        }
        XCTAssertThrowsError(try WorktreeSnapshot.of(abs)) { e in
            guard case GitError.io(let m) = e else {
                return XCTFail("expected typed Io error, got \(e)")
            }
            XCTAssertTrue(m.contains("dirty.txt"), "\(m)")
        }
        let st = try XCTUnwrap(lstatPath(abs))
        XCTAssertEqual(st.permissions & 0o777, 0)
        _ = chmodPath(abs, 0o644)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: abs)), Data("user bytes".utf8))
    }

    // core/crates/git/src/branch.rs::snapshot_of_fifo_errors
    func testSnapshotOfFifoErrors() throws {
        let dir = snapshotTempDir("fifo")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let abs = dir + "/pipe"
        let made = abs.withCString { Darwin.mkfifo($0, 0o644) }
        if made != 0 { return }
        XCTAssertThrowsError(try WorktreeSnapshot.of(abs)) { e in
            guard case GitError.io(let m) = e else {
                return XCTFail("expected typed Io error, got \(e)")
            }
            XCTAssertTrue(m.contains("pipe"), "\(m)")
        }
        let st = try XCTUnwrap(lstatPath(abs))
        XCTAssertEqual(st.mode & 0o170000, 0o010000, "the FIFO itself must be left in place")
    }

    // core/crates/git/src/branch.rs::restore_symlink_recreates_pruned_parent
    func testRestoreSymlinkRecreatesPrunedParent() throws {
        let dir = snapshotTempDir("pruned")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let link = dir + "/a/b/link"
        try FileManager.default.createDirectory(
            atPath: dir + "/a/b", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: "dirty-target")
        let snapshot = try WorktreeSnapshot.of(link)
        try FileManager.default.removeItem(atPath: dir + "/a")
        try snapshot.restore(abs: link)
        XCTAssertEqual(try readLinkBytes(link), Array("dirty-target".utf8))
        let st = try XCTUnwrap(lstatPath(link))
        XCTAssertEqual(st.mode & 0o170000, 0o120000, "restored path must be a symlink")
    }

    // core/crates/git/src/branch.rs::restore_missing_over_directory_errors
    func testRestoreMissingOverDirectoryErrors() throws {
        let dir = snapshotTempDir("missing-dir")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let abs = dir + "/adir"
        try FileManager.default.createDirectory(atPath: abs, withIntermediateDirectories: true)
        XCTAssertThrowsError(try WorktreeSnapshot.missing.restore(abs: abs)) { e in
            guard case GitError.io = e else {
                return XCTFail("expected Io error, got \(e)")
            }
        }
        XCTAssertTrue(lstatIsDirectory(abs), "the directory must be left in place")
    }

    // core/crates/git/src/branch.rs::restore_file_applies_snapshot_mode_over_existing
    func testRestoreFileAppliesSnapshotModeOverExisting() throws {
        let dir = snapshotTempDir("mode-window")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let abs = dir + "/dirty.txt"
        try Data("dirty secret bytes".utf8).write(to: URL(fileURLWithPath: abs))
        _ = chmodPath(abs, 0o600)
        let snapshot = try WorktreeSnapshot.of(abs)
        try Data("checked out bytes".utf8).write(to: URL(fileURLWithPath: abs))
        _ = chmodPath(abs, 0o644)
        try snapshot.restore(abs: abs)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: abs)), Data("dirty secret bytes".utf8))
        let st = try XCTUnwrap(lstatPath(abs))
        XCTAssertEqual(st.permissions & 0o7777, 0o600, "restored mode must be the snapshot's")
    }

    // core/crates/git/src/branch.rs::prune_stops_at_root
    func testPruneStopsAtRoot() {
        let base = NSTemporaryDirectory() + "kestrel-git-prune-test-\(getpid())-\(nextTempNumber())"
        let nested = base + "/a/b/c"
        try! FileManager.default.createDirectory(atPath: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        pruneEmptyParents(root: base, dir: nested)
        XCTAssertFalse(lstatExists(nested))
        XCTAssertTrue(lstatExists(base))
    }
}
