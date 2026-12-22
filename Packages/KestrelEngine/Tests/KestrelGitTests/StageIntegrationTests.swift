import XCTest
import Foundation
@testable import KestrelGit

final class StageIntegrationTests: XCTestCase {
    private let eightLines = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n"
    private let eightLinesEdited = "line1\nLINE2\nline3\nline4\nline5\nline6\nLINE7\nline8\n"
    private let onlyFirstEdit = "line1\nLINE2\nline3\nline4\nline5\nline6\nline7\nline8\n"
    private let onlySecondEdit = "line1\nline2\nline3\nline4\nline5\nline6\nLINE7\nline8\n"

    private func seededRepo() -> TestRepo {
        let repo = TestRepo()
        repo.write("tracked.txt", "one\n")
        repo.commitAll("seed")
        return repo
    }

    private func seededEightLineRepo() -> TestRepo {
        let repo = TestRepo()
        repo.write("tracked.txt", eightLines)
        repo.commitAll("seed")
        return repo
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
    }

    // core/crates/git/tests/stage.rs::stage_modified_file
    func testStageModifiedFile() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two (longer)\n")
        try repo.open().stageFile("tracked.txt")
        let entry = try XCTUnwrap(try repo.entry("tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .modified)
        XCTAssertEqual(entry.worktreeStatus, .unmodified)
        XCTAssertEqual(repo.indexContent("tracked.txt"), "two (longer)")
        XCTAssertFalse(repo.exists(".git/index.lock"), "index lock must not be left behind")
    }

    // core/crates/git/tests/stage.rs::stage_untracked_and_deleted_files
    func testStageUntrackedAndDeletedFiles() throws {
        let repo = seededRepo()
        repo.write("new.txt", "brand new\n")
        try FileManager.default.removeItem(atPath: repo.dir + "/tracked.txt")
        let handle = try repo.open()
        try handle.stageFiles(["new.txt", "tracked.txt"])
        let entries = try repo.status()
        let added = try XCTUnwrap(findEntry(entries, "new.txt"))
        XCTAssertEqual(added.indexStatus, .added)
        XCTAssertEqual(added.worktreeStatus, .unmodified)
        let deleted = try XCTUnwrap(findEntry(entries, "tracked.txt"))
        XCTAssertEqual(deleted.indexStatus, .deleted)
        XCTAssertEqual(repo.indexContent("new.txt"), "brand new")
        XCTAssertFalse(repo.git(["show", ":tracked.txt"]).0, "deleted path must be gone from index")
    }

    // core/crates/git/tests/stage.rs::stage_files_invalid_path_aborts_whole_batch_atomically
    func testStageFilesInvalidPathAbortsWholeBatchAtomically() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "changed\n")
        repo.write("other.txt", "other\n")
        repo.gitOk(["add", "other.txt"])
        repo.gitOk(["commit", "-m", "add other"])
        repo.write("other.txt", "other changed\n")
        let before = repo.indexBytes()
        XCTAssertThrowsError(try repo.open().stageFiles(["tracked.txt", "../evil.txt"])) { e in
            guard case GitError.invalidPath = e else {
                return XCTFail("expected InvalidPath, got \(e)")
            }
        }
        XCTAssertEqual(repo.indexBytes(), before, "a rejected batch must not touch the index")
        try repo.open().stageFiles(["tracked.txt", "other.txt"])
        let entries = try repo.status()
        for path in ["tracked.txt", "other.txt"] {
            XCTAssertEqual(findEntry(entries, path)?.indexStatus, .modified,
                           "\(path) staged: \(entries)")
        }
    }

    // core/crates/git/tests/stage.rs::stage_exec_bit_and_symlink
    func testStageExecBitAndSymlink() throws {
        let repo = seededRepo()
        let tracked = repo.dir + "/tracked.txt"
        XCTAssertTrue(chmodPath(tracked, 0o755))
        try repo.open().stageFile("tracked.txt")
        let ls = repo.gitOut(["ls-files", "-s", "tracked.txt"])
        XCTAssertTrue(ls.hasPrefix("100755 "), "exec bit staged: \(ls)")
        try FileManager.default.removeItem(atPath: tracked)
        try FileManager.default.createSymbolicLink(atPath: tracked, withDestinationPath: "some-target")
        try repo.open().stageFile("tracked.txt")
        let ls2 = repo.gitOut(["ls-files", "-s", "tracked.txt"])
        XCTAssertTrue(ls2.hasPrefix("120000 "), "symlink staged: \(ls2)")
        XCTAssertEqual(repo.indexContent("tracked.txt"), "some-target")
    }

    // core/crates/git/tests/stage.rs::unstage_modified_added_and_deleted_files
    func testUnstageModifiedAddedAndDeletedFiles() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "two\n")
        repo.write("added.txt", "added\n")
        let handle = try repo.open()
        try handle.stageFiles(["tracked.txt", "added.txt"])
        try handle.unstageFiles(["tracked.txt", "added.txt"])
        let entries = try repo.statusFiles()
        let modified = try XCTUnwrap(findEntry(entries, "tracked.txt"))
        XCTAssertEqual(modified.indexStatus, .unmodified)
        XCTAssertEqual(modified.worktreeStatus, .modified)
        XCTAssertEqual(repo.indexContent("tracked.txt"), "one")
        let added = try XCTUnwrap(findEntry(entries, "added.txt"))
        XCTAssertEqual(added.worktreeStatus, .untracked)
        try FileManager.default.removeItem(atPath: repo.dir + "/tracked.txt")
        try handle.stageFile("tracked.txt")
        XCTAssertEqual(try repo.entry("tracked.txt")?.indexStatus, .deleted)
        repo.write("tracked.txt", "one\n")
        try handle.unstageFile("tracked.txt")
        XCTAssertNil(try repo.entry("tracked.txt"), "restored tracked.txt is clean again")
    }

    // core/crates/git/tests/stage.rs::stage_one_hunk_of_two
    func testStageOneHunkOfTwo() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        XCTAssertEqual(hunks.count, 2, "fixture must produce two hunks: \(hunks)")
        try repo.open().stageHunk("tracked.txt", hunks[0])
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(onlyFirstEdit),
                       "only the first hunk is staged")
        let entry = try XCTUnwrap(try repo.entry("tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .modified)
        XCTAssertEqual(entry.worktreeStatus, .modified, "second hunk still unstaged")
    }

    // core/crates/git/tests/stage.rs::stage_multiple_hunks_then_unstage_one
    func testStageMultipleHunksThenUnstageOne() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        XCTAssertEqual(hunks.count, 2)
        let handle = try repo.open()
        try handle.stageHunks("tracked.txt", hunks)
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(eightLinesEdited))
        XCTAssertEqual(try repo.entry("tracked.txt")?.worktreeStatus, .unmodified)
        try handle.unstageHunk("tracked.txt", hunks[0])
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(onlySecondEdit))
        XCTAssertEqual(try repo.entry("tracked.txt")?.worktreeStatus, .modified)
    }

    // core/crates/git/tests/stage.rs::unstage_hunks_all_the_way_restores_head_content
    func testUnstageHunksAllTheWayRestoresHeadContent() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        let handle = try repo.open()
        try handle.stageHunks("tracked.txt", hunks)
        try handle.unstageHunks("tracked.txt", hunks)
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(eightLines))
        let entry = try XCTUnwrap(try repo.entry("tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .unmodified)
        XCTAssertEqual(entry.worktreeStatus, .modified)
    }

    // core/crates/git/tests/stage.rs::discard_hunk_requires_confirmation_and_leaves_file_untouched
    func testDiscardHunkRequiresConfirmationAndLeavesFileUntouched() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        XCTAssertThrowsError(try repo.open().discardHunk("tracked.txt", hunks[1], confirmed: false)) { e in
            XCTAssertEqual(e as? GitError, .confirmationRequired)
        }
        XCTAssertEqual(repo.read("tracked.txt"), eightLinesEdited)
    }

    // core/crates/git/tests/stage.rs::discard_one_hunk_keeps_other_changes_and_index
    func testDiscardOneHunkKeepsOtherChangesAndIndex() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        XCTAssertEqual(hunks.count, 2)
        try repo.open().discardHunk("tracked.txt", hunks[1], confirmed: true)
        XCTAssertEqual(repo.read("tracked.txt"), onlyFirstEdit, "second edit discarded, first kept")
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(eightLines),
                       "discard must not touch the index")
        let entry = try XCTUnwrap(try repo.entry("tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .unmodified)
        XCTAssertEqual(entry.worktreeStatus, .modified)
    }

    // core/crates/git/tests/stage.rs::discard_file_requires_confirmation_and_reverts_tracked_edit
    func testDiscardFileRequiresConfirmationAndRevertsTrackedEdit() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "changed\n")
        let handle = try repo.open()
        XCTAssertThrowsError(try handle.discardFile("tracked.txt", confirmed: false)) { e in
            XCTAssertEqual(e as? GitError, .confirmationRequired)
        }
        XCTAssertEqual(repo.read("tracked.txt"), "changed\n")
        try handle.discardFile("tracked.txt", confirmed: true)
        XCTAssertEqual(repo.read("tracked.txt"), "one\n")
        XCTAssertEqual(repo.indexContent("tracked.txt"), "one", "discard must not touch the index")
        XCTAssertNil(try repo.entry("tracked.txt"), "reverted file is clean again")
    }

    // core/crates/git/tests/stage.rs::discard_file_restores_deleted_tracked_file_and_removes_untracked
    func testDiscardFileRestoresDeletedTrackedFileAndRemovesUntracked() throws {
        let repo = seededRepo()
        let handle = try repo.open()
        try FileManager.default.removeItem(atPath: repo.dir + "/tracked.txt")
        try handle.discardFile("tracked.txt", confirmed: true)
        XCTAssertEqual(repo.read("tracked.txt"), "one\n")
        repo.write("scratch.txt", "throwaway\n")
        try handle.discardFile("scratch.txt", confirmed: true)
        XCTAssertFalse(repo.exists("scratch.txt"), "untracked file must be deleted")
        try handle.discardFile("scratch.txt", confirmed: true)
    }

    // core/crates/git/tests/stage.rs::discard_file_reverts_edit_after_staging_to_staged_content
    func testDiscardFileRevertsEditAfterStagingToStagedContent() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "staged\n")
        let handle = try repo.open()
        try handle.stageFile("tracked.txt")
        repo.write("tracked.txt", "staged then more\n")
        try handle.discardFile("tracked.txt", confirmed: true)
        XCTAssertEqual(repo.read("tracked.txt"), "staged\n")
        let entry = try XCTUnwrap(try repo.entry("tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .modified)
        XCTAssertEqual(entry.worktreeStatus, .unmodified)
    }

    // core/crates/git/tests/stage.rs::discard_rewrite_preserves_mode_and_leaves_no_temp_files
    func testDiscardRewritePreservesModeAndLeavesNoTempFiles() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let path = repo.dir + "/tracked.txt"
        _ = chmodPath(path, 0o640)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        try repo.open().discardHunk("tracked.txt", hunks[1], confirmed: true)
        XCTAssertEqual(repo.read("tracked.txt"), onlyFirstEdit)
        let st = try XCTUnwrap(lstatPath(path))
        XCTAssertEqual(st.permissions & 0o777, 0o640, "discard rewrite must preserve permissions")
        let litter = ((try? FileManager.default.contentsOfDirectory(atPath: repo.dir)) ?? [])
            .filter { $0.hasPrefix(".kestrel-git-tmp-") }
        XCTAssertTrue(litter.isEmpty, "temp litter after discard: \(litter)")
    }

    // core/crates/git/tests/stage.rs::out_of_bounds_hunk_is_rejected_without_touching_index
    func testOutOfBoundsHunkIsRejectedWithoutTouchingIndex() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let before = repo.indexBytes()
        let bogus = Hunk(oldRange: 0..<99, newRange: 0..<99)
        XCTAssertThrowsError(try repo.open().stageHunk("tracked.txt", bogus)) { e in
            guard case GitError.invalidHunk = e else {
                return XCTFail("expected InvalidHunk, got \(e)")
            }
        }
        XCTAssertEqual(repo.indexBytes(), before)
    }

    // core/crates/git/tests/stage.rs::stage_hunk_on_untracked_file_stages_the_whole_file_hunk
    func testStageHunkOnUntrackedFileStagesTheWholeFileHunk() throws {
        let repo = seededRepo()
        repo.write("new.txt", "a\nb\nc\nd\ne\n")
        let hunk = Hunk(oldRange: 0..<0, newRange: 0..<5)
        try repo.open().stageHunk("new.txt", hunk)
        XCTAssertEqual(repo.indexContent("new.txt"), "a\nb\nc\nd\ne")
        let entry = try XCTUnwrap(findEntry(try repo.statusFiles(), "new.txt"))
        XCTAssertEqual(entry.indexStatus, .added)
        XCTAssertEqual(entry.worktreeStatus, .unmodified)
    }

    // core/crates/git/tests/stage.rs::stale_hunk_is_rejected_without_touching_index
    func testStaleHunkIsRejectedWithoutTouchingIndex() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let before = repo.indexBytes()
        let stale = Hunk(oldRange: 0..<1, newRange: 0..<1)
        XCTAssertThrowsError(try repo.open().stageHunk("tracked.txt", stale)) { e in
            guard case GitError.invalidHunk = e else {
                return XCTFail("expected InvalidHunk, got \(e)")
            }
        }
        XCTAssertEqual(repo.indexBytes(), before)
        repo.write(
            "tracked.txt",
            "line0\nline1\nLINE2\nline3\nline4\nline5\nline6\nLINE7\nline8\n")
        let shifted = Hunk(oldRange: 1..<2, newRange: 1..<2)
        XCTAssertThrowsError(try repo.open().stageHunk("tracked.txt", shifted)) { e in
            guard case GitError.invalidHunk = e else {
                return XCTFail("expected InvalidHunk, got \(e)")
            }
        }
        XCTAssertEqual(repo.indexBytes(), before)
    }

    // core/crates/git/tests/stage.rs::binary_file_stages_wholesale_but_rejects_hunks
    func testBinaryFileStagesWholesaleButRejectsHunks() throws {
        let repo = TestRepo()
        repo.writeBytes("bin.dat", [0xff, 0x00, 0xfe, 0x0A])
        repo.commitAll("binary seed")
        repo.writeBytes("bin.dat", [0xff, 0x00, 0xfd, 0x0A, 0x78])
        let handle = try repo.open()
        try handle.stageFile("bin.dat")
        XCTAssertEqual(try repo.entry("bin.dat")?.indexStatus, .modified)
        let hunk = Hunk(oldRange: 0..<1, newRange: 0..<1)
        XCTAssertThrowsError(try handle.stageHunk("bin.dat", hunk)) { e in
            guard case GitError.binaryFile = e else {
                return XCTFail("expected BinaryFile, got \(e)")
            }
        }
    }

    // core/crates/git/tests/stage.rs::unborn_repo_stage_then_unstage
    func testUnbornRepoStageThenUnstage() throws {
        let repo = TestRepo()
        repo.write("new.txt", "x\n")
        let handle = try repo.open()
        try handle.stageFile("new.txt")
        XCTAssertEqual(try repo.entry("new.txt")?.indexStatus, .added)
        try handle.unstageFile("new.txt")
        let entry = try XCTUnwrap(findEntry(try repo.statusFiles(), "new.txt"))
        XCTAssertEqual(entry.worktreeStatus, .untracked)
    }

    // core/crates/git/tests/stage.rs::invalid_paths_are_rejected
    func testInvalidPathsAreRejected() throws {
        let repo = seededRepo()
        let handle = try repo.open()
        for bad in ["../evil", "a/../b", "/abs/path", "", ".", ".git/index"] {
            XCTAssertThrowsError(try handle.stageFile(bad), "\(bad) must be rejected") { e in
                guard case GitError.invalidPath = e else {
                    return XCTFail("expected InvalidPath for \(bad), got \(e)")
                }
            }
        }
        repo.write("subdir/file.txt", "nested\n")
        XCTAssertThrowsError(try handle.stageFile("subdir")) { e in
            guard case GitError.invalidPath = e else {
                return XCTFail("expected InvalidPath, got \(e)")
            }
        }
    }

    // core/crates/git/tests/stage.rs::bare_repository_stage_errors
    func testBareRepositoryStageErrors() throws {
        let bare = TestRepo(label: "bare", bare: true)
        XCTAssertThrowsError(try bare.open().stageFile("anything.txt")) { e in
            XCTAssertEqual(e as? GitError, .bareRepository)
        }
    }

    // core/crates/git/tests/stage.rs::discard_hunk_in_symlink_is_refused
    func testDiscardHunkInSymlinkIsRefused() throws {
        let repo = seededRepo()
        let tracked = repo.dir + "/tracked.txt"
        try FileManager.default.removeItem(atPath: tracked)
        try FileManager.default.createSymbolicLink(atPath: tracked, withDestinationPath: "some-target")
        let hunk = Hunk(oldRange: 0..<1, newRange: 0..<1)
        XCTAssertThrowsError(try repo.open().discardHunk("tracked.txt", hunk, confirmed: true)) { e in
            guard case GitError.invalidPath = e else {
                return XCTFail("expected InvalidPath, got \(e)")
            }
        }
    }

    // core/crates/git/tests/stage.rs::symlinked_parent_directory_is_refused_for_stage_and_discard
    func testSymlinkedParentDirectoryIsRefusedForStageAndDiscard() throws {
        let repo = TestRepo()
        repo.write("linkdir/file.txt", "committed\n")
        repo.commitAll("seed")
        let outside = makeTempDir("outside")
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try Data("outside secret\n".utf8).write(to: URL(fileURLWithPath: outside + "/file.txt"))
        try FileManager.default.removeItem(atPath: repo.dir + "/linkdir")
        try FileManager.default.createSymbolicLink(
            atPath: repo.dir + "/linkdir", withDestinationPath: outside)
        let handle = try repo.open()
        let hunk = Hunk(oldRange: 0..<1, newRange: 0..<1)
        XCTAssertThrowsError(try handle.stageFile("linkdir/file.txt")) { e in
            guard case GitError.invalidPath = e else {
                return XCTFail("stage_file expected InvalidPath, got \(e)")
            }
        }
        XCTAssertEqual(repo.indexContent("linkdir/file.txt"), "committed")
        XCTAssertThrowsError(try handle.stageHunk("linkdir/file.txt", hunk)) { e in
            guard case GitError.invalidPath = e else {
                return XCTFail("stage_hunk expected InvalidPath, got \(e)")
            }
        }
        XCTAssertThrowsError(try handle.discardHunk("linkdir/file.txt", hunk, confirmed: true)) { e in
            guard case GitError.invalidPath = e else {
                return XCTFail("discard_hunk expected InvalidPath, got \(e)")
            }
        }
        XCTAssertEqual(
            try String(contentsOfFile: outside + "/file.txt", encoding: .utf8),
            "outside secret\n", "discard must not rewrite the outside file")
    }

    // core/crates/git/tests/stage.rs::discard_hunk_in_readonly_file_is_refused_untouched
    func testDiscardHunkInReadonlyFileIsRefusedUntouched() throws {
        let repo = seededRepo()
        let tracked = repo.dir + "/tracked.txt"
        repo.write("tracked.txt", "changed\n")
        _ = chmodPath(tracked, 0o444)
        let hunk = Hunk(oldRange: 0..<1, newRange: 0..<1)
        var result: Error?
        do { try repo.open().discardHunk("tracked.txt", hunk, confirmed: true) } catch { result = error }
        let bytes = repo.read("tracked.txt")
        let mode = try XCTUnwrap(lstatPath(tracked)).permissions
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: repo.dir)) ?? []).sorted()
        _ = chmodPath(tracked, 0o644)
        guard let error = result, case GitError.io(let message) = error else {
            return XCTFail("expected read-only refusal, got \(String(describing: result))")
        }
        XCTAssertTrue(message.contains("read-only"), "\(message)")
        XCTAssertEqual(bytes, "changed\n", "bytes untouched")
        XCTAssertEqual(mode & 0o777, 0o444, "mode untouched")
        XCTAssertEqual(names, [".git", "tracked.txt"], "no temp litter")
    }

    // core/crates/git/tests/stage.rs::sequential_operations_on_one_handle_see_each_others_writes
    func testSequentialOperationsOnOneHandleSeeEachOthersWrites() throws {
        let repo = seededEightLineRepo()
        repo.write("tracked.txt", eightLinesEdited)
        let hunks = diffTexts(eightLines, eightLinesEdited)
        XCTAssertEqual(hunks.count, 2)
        let handle = try repo.open()
        try handle.stageHunk("tracked.txt", hunks[0])
        try handle.stageHunk("tracked.txt", hunks[1])
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(eightLinesEdited))
        try handle.unstageHunk("tracked.txt", hunks[0])
        XCTAssertEqual(repo.indexContent("tracked.txt"), trimmed(onlySecondEdit))
    }

    // core/crates/git/tests/stage.rs::empty_hunk_selection_is_a_noop
    func testEmptyHunkSelectionIsANoop() throws {
        let repo = seededRepo()
        repo.write("tracked.txt", "changed\n")
        let handle = try repo.open()
        try handle.stageHunks("tracked.txt", [])
        try handle.unstageHunks("tracked.txt", [])
        try handle.discardHunks("tracked.txt", [], confirmed: true)
        XCTAssertEqual(repo.read("tracked.txt"), "changed\n")
        let entry = try XCTUnwrap(try repo.entry("tracked.txt"))
        XCTAssertEqual(entry.indexStatus, .unmodified)
        XCTAssertEqual(entry.worktreeStatus, .modified)
    }
}
