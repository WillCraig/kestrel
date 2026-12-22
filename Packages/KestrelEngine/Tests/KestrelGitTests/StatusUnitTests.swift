import XCTest
@testable import KestrelGit

final class StatusUnitTests: XCTestCase {
    private func oid(_ byte: UInt8) -> String {
        String(repeating: String(format: "%02x", byte), count: 20)
    }

    private func treeInfo(_ byte: UInt8, _ mode: UInt32) -> TreeEntryInfo {
        TreeEntryInfo(oid: oid(byte), mode: mode)
    }

    private func indexInfo(_ byte: UInt8, _ mode: UInt32, _ conflicted: Bool) -> IndexEntryInfo {
        IndexEntryInfo(oid: oid(byte), mode: mode, conflicted: conflicted)
    }

    private let regular: UInt32 = 0o100644
    private let executable: UInt32 = 0o100755
    private let symlink: UInt32 = 0o120000
    private let gitlink: UInt32 = 0o160000

    // core/crates/git/src/status.rs::classify_staged_axes
    func testClassifyStagedAxes() {
        let head = treeInfo(0x61, regular)
        XCTAssertEqual(classifyStaged(head: head, index: indexInfo(0x61, regular, false)), .unmodified)
        XCTAssertEqual(classifyStaged(head: head, index: indexInfo(0x62, regular, false)), .modified)
        XCTAssertEqual(classifyStaged(head: head, index: indexInfo(0x61, executable, false)), .modified)
        XCTAssertEqual(classifyStaged(head: head, index: indexInfo(0x61, symlink, false)), .typeChanged)
        XCTAssertEqual(classifyStaged(head: head, index: indexInfo(0x61, gitlink, false)), .typeChanged)
        XCTAssertEqual(classifyStaged(head: nil, index: indexInfo(0x61, regular, false)), .added)
        XCTAssertEqual(classifyStaged(head: head, index: indexInfo(0x61, regular, true)), .conflicted)
    }

    // core/crates/git/src/status.rs::exact_renames_pair_deleted_and_added
    func testExactRenamesPairDeletedAndAdded() {
        var head: [String: TreeEntryInfo] = [:]
        head["old.txt"] = treeInfo(0x61, regular)
        head["kept.txt"] = treeInfo(0x62, regular)
        var index: [String: IndexEntryInfo] = [:]
        index["new.txt"] = indexInfo(0x61, regular, false)
        index["kept.txt"] = indexInfo(0x62, regular, false)
        let staged = computeStaged(head: head, index: index)
        XCTAssertEqual(staged.count, 1, "only the rename remains: \(staged)")
        let entry = staged["new.txt"]
        XCTAssertEqual(entry?.indexStatus, .renamed)
        XCTAssertEqual(entry?.renameFrom, "old.txt")
    }

    // core/crates/git/src/status.rs::modified_rename_is_add_plus_delete
    func testModifiedRenameIsAddPlusDelete() {
        var head: [String: TreeEntryInfo] = [:]
        head["old.txt"] = treeInfo(0x61, regular)
        var index: [String: IndexEntryInfo] = [:]
        index["new.txt"] = indexInfo(0x63, regular, false)
        let staged = computeStaged(head: head, index: index)
        XCTAssertEqual(staged.count, 2)
        XCTAssertEqual(staged["old.txt"]?.indexStatus, .deleted)
        XCTAssertEqual(staged["new.txt"]?.indexStatus, .added)
        XCTAssertTrue(staged.values.allSatisfy { $0.renameFrom == nil })
    }

    // core/crates/git/src/status.rs::cancel_token_lifecycle
    func testCancelTokenLifecycle() throws {
        let token = CancelToken()
        XCTAssertFalse(token.isCancelled)
        XCTAssertNoThrow(try token.check())
        let clone = token
        token.cancel()
        XCTAssertTrue(clone.isCancelled)
        XCTAssertThrowsError(try clone.check()) { e in
            XCTAssertEqual(e as? GitError, .cancelled)
        }
    }

    // core/crates/git/src/status.rs::default_token_is_not_cancelled
    func testDefaultTokenIsNotCancelled() {
        let token = CancelToken()
        XCTAssertFalse(token.isCancelled)
        XCTAssertNoThrow(try token.check())
    }

    // core/crates/git/src/status.rs::entry_helpers
    func testEntryHelpers() {
        let clean = FileStatusEntry(
            path: "a.rs", indexStatus: .unmodified, worktreeStatus: .unmodified, renameFrom: nil)
        XCTAssertFalse(clean.isConflicted)
        XCTAssertFalse(clean.hasUncommittedChanges)
        var ignored = clean
        ignored.worktreeStatus = .ignored
        XCTAssertFalse(ignored.hasUncommittedChanges)
        var conflicted = clean
        conflicted.indexStatus = .conflicted
        XCTAssertTrue(conflicted.isConflicted)
        XCTAssertTrue(conflicted.hasUncommittedChanges)
        var untracked = clean
        untracked.worktreeStatus = .untracked
        XCTAssertTrue(untracked.hasUncommittedChanges)
    }

    // core/crates/git/src/status.rs::status_options_default
    func testStatusOptionsDefault() {
        let options = StatusOptions()
        XCTAssertEqual(options.untracked, .asConfigured)
        XCTAssertFalse(options.includeIgnored)
    }
}
