import XCTest
import Foundation
@testable import KestrelGit

final class GutterIntegrationTests: XCTestCase {
    private func seeded() -> TestRepo {
        let repo = TestRepo()
        repo.write("src.txt", "one\ntwo\nthree\n")
        repo.commitAll("seed")
        return repo
    }

    // core/crates/git/tests/gutter.rs::base_text_from_index_and_head
    func testBaseTextFromIndexAndHead() throws {
        let repo = seeded()
        let handle = try repo.open()
        XCTAssertEqual(try handle.loadBaseText("src.txt", .head), "one\ntwo\nthree\n")
        XCTAssertEqual(try handle.loadBaseText("src.txt", .index), "one\ntwo\nthree\n")
        repo.write("src.txt", "one\nSTAGED\nthree\n")
        repo.gitOk(["add", "src.txt"])
        XCTAssertEqual(try handle.loadBaseText("src.txt", .index), "one\nSTAGED\nthree\n")
        XCTAssertEqual(try handle.loadBaseText("src.txt", .head), "one\ntwo\nthree\n")
        repo.write("new.txt", "untracked\n")
        XCTAssertNil(try handle.loadBaseText("new.txt", .index))
        XCTAssertNil(try handle.loadBaseText("missing.txt", .head))
    }

    // core/crates/git/tests/gutter.rs::gutter_for_open_buffer_and_reload_on_stage
    func testGutterForOpenBufferAndReloadOnStage() throws {
        let repo = seeded()
        let handle = try repo.open()
        var gutter = try handle.gutterFor("src.txt", .index)
        _ = gutter.updateImmediate("one\nTWO\nthree\n", version: 1)
        XCTAssertEqual(gutter.hunks.count, 1)
        XCTAssertEqual(gutter.hunks[0].newRange, 1..<2)
        repo.write("src.txt", "one\nTWO\nthree\n")
        repo.gitOk(["add", "src.txt"])
        let base = try XCTUnwrap(try handle.loadBaseText("src.txt", .index))
        let update = gutter.reloadBase(base)
        XCTAssertEqual(update?.hunks.count, 0)
        XCTAssertTrue(gutter.hunks.isEmpty)
    }

    // core/crates/git/tests/gutter.rs::untracked_buffer_diffs_against_empty_base
    func testUntrackedBufferDiffsAgainstEmptyBase() throws {
        let repo = seeded()
        var gutter = try repo.open().gutterFor("brand-new.txt", .index)
        XCTAssertEqual(gutter.baseText, "")
        _ = gutter.updateImmediate("hello\nworld\n", version: 1)
        XCTAssertEqual(gutter.hunks.count, 1)
        XCTAssertEqual(gutter.hunks[0].mark(), .added)
        XCTAssertEqual(gutter.markAt(0, newLineCount: 2), .added)
    }

    private func waitForUpdate(_ task: GutterTask, wantVersion: UInt64) -> GutterUpdate {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let update = task.poll(), update.version >= wantVersion {
                return update
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTFail("timed out waiting for v\(wantVersion)")
        return GutterUpdate(version: 0, hunks: [])
    }

    // core/crates/git/tests/gutter.rs::background_gutter_is_debounced_and_versioned
    func testBackgroundGutterIsDebouncedAndVersioned() throws {
        let repo = seeded()
        let handle = try repo.open()
        let task = try handle.spawnGutter("src.txt", .index, debounce: 0.030)
        XCTAssertTrue(task.submit("one\nTWO\nthree\n", version: 1))
        XCTAssertTrue(task.submit("one\nTWO!\nthree\n", version: 2))
        let update = waitForUpdate(task, wantVersion: 2)
        XCTAssertEqual(update.hunks.count, 1)
        XCTAssertEqual(update.hunks[0].newRange, 1..<2)

        repo.write("src.txt", "one\nTWO!\nthree\n")
        repo.gitOk(["add", "src.txt"])
        XCTAssertTrue(task.requestBaseReload())
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let update = task.poll(), update.hunks.isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertLessThan(Date(), deadline, "reload rediff never arrived")
        task.join()
    }

    // core/crates/git/tests/gutter.rs::pure_buffer_gutter_needs_no_repo
    func testPureBufferGutterNeedsNoRepo() {
        var gutter = BufferGutter(path: "mem.txt", source: .index, baseText: "x\ny\n")
        _ = gutter.updateImmediate("x\nY\n", version: 1)
        XCTAssertEqual(gutter.hunks.count, 1)
        XCTAssertEqual(gutter.markAt(1, newLineCount: 2), .modified)
    }
}
