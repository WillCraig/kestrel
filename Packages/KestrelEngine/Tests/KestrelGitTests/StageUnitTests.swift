import XCTest
@testable import KestrelGit
import KestrelTestSupport

final class StageUnitTests: XCTestCase {
    // core/crates/git/src/stage.rs::apply_all_hunks_reconstructs_new_and_none_keeps_old
    func testApplyAllHunksReconstructsNewAndNoneKeepsOld() throws {
        let old = "a\nb\nc\nd\ne\n"
        let new = "x\na\nB\nc\nE\nf\n"
        let hunks = diffTexts(old, new)
        XCTAssertEqual(try applyHunksTo(oldText: old, newText: new, hunks: hunks), new)
        XCTAssertEqual(try applyHunksTo(oldText: old, newText: new, hunks: []), old)
        XCTAssertEqual(try unstageHunkText(headText: old, indexText: new, hunks: hunks), old)
        XCTAssertEqual(try discardHunkText(indexText: old, worktreeText: new, hunks: hunks), old)
    }

    // core/crates/git/src/stage.rs::apply_subset_splices_only_selected_hunks
    func testApplySubsetSplicesOnlySelectedHunks() throws {
        let old = "a\nb\nc\nd\ne\nf\ng\nh\n"
        let new = "a\nB\nc\nd\ne\nF\ng\nh\n"
        let hunks = diffTexts(old, new)
        XCTAssertEqual(hunks.count, 2, "hunks: \(hunks)")
        XCTAssertEqual(
            try stageHunkText(indexText: old, worktreeText: new, hunks: [hunks[0]]),
            "a\nB\nc\nd\ne\nf\ng\nh\n")
        XCTAssertEqual(
            try stageHunkText(indexText: old, worktreeText: new, hunks: [hunks[1]]),
            "a\nb\nc\nd\ne\nF\ng\nh\n")
        XCTAssertEqual(
            try discardHunkText(indexText: old, worktreeText: new, hunks: [hunks[1]]),
            "a\nB\nc\nd\ne\nf\ng\nh\n")
        XCTAssertEqual(
            try unstageHunkText(headText: old, indexText: new, hunks: [hunks[0]]),
            "a\nb\nc\nd\ne\nF\ng\nh\n")
    }

    // core/crates/git/src/stage.rs::invalid_hunks_are_rejected
    func testInvalidHunksAreRejected() {
        let old = "a\nb\n"
        let new = "a\nB\n"
        XCTAssertThrowsError(try applyHunksTo(oldText: old, newText: new, hunks: [hunk(0..<3, 0..<1)])) { e in
            guard case GitError.invalidHunk = e else { return XCTFail("expected InvalidHunk, got \(e)") }
        }
        XCTAssertThrowsError(try applyHunksTo(oldText: old, newText: new, hunks: [hunk(1..<1, 1..<1)])) { e in
            guard case GitError.invalidHunk = e else { return XCTFail("expected InvalidHunk, got \(e)") }
        }
        XCTAssertThrowsError(try applyHunksTo(
            oldText: old, newText: new, hunks: [hunk(0..<2, 0..<2), hunk(1..<2, 1..<2)])) { e in
            guard case GitError.invalidHunk = e else { return XCTFail("expected InvalidHunk, got \(e)") }
        }
        // Gap: Rust's `Hunk { old_range: 2..1, .. }` (reversed Range) cannot be
        // represented by Swift's Range<Int> (its initializer traps), so the
        // reversed-range case of the origin test is not expressible here.
    }

    // core/crates/git/src/stage.rs::rel_path_validation
    func testRelPathValidation() throws {
        XCTAssertEqual(try relPathBytes("a/b.txt"), Array("a/b.txt".utf8))
        XCTAssertEqual(try relPathBytes("./a.txt"), Array("a.txt".utf8))
        XCTAssertEqual(try relPathBytes("a//b.txt"), Array("a/b.txt".utf8))
        for bad in ["", ".", "..", "../escape", "a/../b", "/abs/path", ".git/index"] {
            XCTAssertThrowsError(try relPathBytes(bad)) { e in
                guard case GitError.invalidPath = e else {
                    return XCTFail("\(bad) must be rejected as InvalidPath, got \(e)")
                }
            }
        }
    }

    // core/crates/git/src/stage.rs::swap_roundtrip
    func testSwapRoundtrip() {
        let hunks = [hunk(1..<3, 1..<2)]
        XCTAssertEqual(swapHunks(swapHunks(hunks)), hunks)
    }

    // core/crates/git/src/stage.rs::full_selection_reconstructs_new_empty_keeps_old
    func testFullSelectionReconstructsNewEmptyKeepsOld() throws {
        let pool = ["a\n", "b\n", "c\n", "\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0x11)
        for _ in 0..<256 {
            let oldCount = rng.nextInt(upperBound: 21)
            let newCount = rng.nextInt(upperBound: 21)
            var old = ""
            var new = ""
            for _ in 0..<oldCount { old += pool[rng.nextInt(upperBound: pool.count)] }
            for _ in 0..<newCount { new += pool[rng.nextInt(upperBound: pool.count)] }
            let hunks = diffTexts(old, new)
            XCTAssertEqual(try applyHunksTo(oldText: old, newText: new, hunks: hunks), new)
            XCTAssertEqual(try applyHunksTo(oldText: old, newText: new, hunks: []), old)
            XCTAssertEqual(try unstageHunkText(headText: old, indexText: new, hunks: hunks), old)
            XCTAssertEqual(try discardHunkText(indexText: old, worktreeText: new, hunks: hunks), old)
        }
    }

    // core/crates/git/src/stage.rs::subset_line_count_and_gap_invariant
    func testSubsetLineCountAndGapInvariant() throws {
        let pool = ["a\n", "b\n", "c\n", "\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0x22)
        for _ in 0..<256 {
            let oldCount = rng.nextInt(upperBound: 21)
            let newCount = rng.nextInt(upperBound: 21)
            var old = ""
            var new = ""
            for _ in 0..<oldCount { old += pool[rng.nextInt(upperBound: pool.count)] }
            for _ in 0..<newCount { new += pool[rng.nextInt(upperBound: pool.count)] }
            let hunks = diffTexts(old, new)
            let seed = rng.next()
            let selected = hunks.enumerated().filter { index, _ in
                (seed >> UInt64(index % 64)) & 1 == 1
            }.map { $0.element }
            let staged = try stageHunkText(indexText: old, worktreeText: new, hunks: selected)
            let stagedLines = splitLines(staged)
            let delta = selected.reduce(0) { $0 + ($1.newLen - $1.oldLen) }
            XCTAssertEqual(stagedLines.count, splitLines(old).count + delta)
            if selected.count == hunks.count {
                let restored = try discardHunkText(indexText: old, worktreeText: staged, hunks: selected)
                XCTAssertEqual(restored, old)
            }
        }
    }

    // core/crates/git/src/stage.rs::stage_then_unstage_full_selection_roundtrips
    func testStageThenUnstageFullSelectionRoundtrips() throws {
        let pool = ["a\n", "b\n", "c\n", "\n", "let x = 1;\n"]
        var rng = SplitMix64(seed: 0x33)
        for _ in 0..<256 {
            let oldCount = rng.nextInt(upperBound: 21)
            let newCount = rng.nextInt(upperBound: 21)
            var old = ""
            var new = ""
            for _ in 0..<oldCount { old += pool[rng.nextInt(upperBound: pool.count)] }
            for _ in 0..<newCount { new += pool[rng.nextInt(upperBound: pool.count)] }
            let hunks = diffTexts(old, new)
            let staged = try stageHunkText(indexText: old, worktreeText: new, hunks: hunks)
            XCTAssertEqual(staged, new)
            XCTAssertEqual(try unstageHunkText(headText: old, indexText: staged, hunks: hunks), old)
        }
    }
}
