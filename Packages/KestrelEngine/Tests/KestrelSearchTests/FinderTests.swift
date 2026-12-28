import XCTest
@testable import KestrelSearch

final class FinderTests: XCTestCase {
    private func displays(_ hits: [FinderHit]) -> [String] { hits.map { $0.display } }

    // core/crates/search/src/finder.rs::add_contains_remove_and_normalize
    func testAddContainsRemoveAndNormalize() {
        var index = FinderIndex()
        XCTAssertTrue(index.isEmpty)
        XCTAssertTrue(index.add("src/main.rs"))
        XCTAssertFalse(index.add("src/main.rs"))
        XCTAssertFalse(index.add("./src/main.rs"))
        XCTAssertFalse(index.add("src//main.rs"))
        XCTAssertFalse(index.add("src/x/../main.rs"))
        XCTAssertTrue(index.add("src/lib.rs"))
        XCTAssertEqual(index.len, 2)
        XCTAssertTrue(index.contains("src/./main.rs"))
        XCTAssertEqual(index.entry("src/main.rs")?.display, "src/main.rs")
        XCTAssertEqual(index.entry("src/main.rs")?.path, "src/main.rs")
        XCTAssertTrue(index.remove("./src/main.rs"))
        XCTAssertFalse(index.remove("src/main.rs"))
        XCTAssertFalse(index.contains("src/main.rs"))
        XCTAssertEqual(index.len, 1)
        XCTAssertEqual(index.paths, ["src/lib.rs"])
    }

    // finder.rs::invalid_paths_are_rejected
    func testInvalidPathsAreRejected() {
        var index = FinderIndex()
        for bad in ["", ".", "/", "../outside.rs", "a/../../outside.rs"] {
            XCTAssertFalse(index.add(bad), bad)
            XCTAssertFalse(index.contains(bad))
            XCTAssertFalse(index.remove(bad))
            XCTAssertFalse(index.recordAccess(bad, atMs: 1))
            XCTAssertFalse(index.setOpen(bad, true, atMs: 1))
        }
        XCTAssertTrue(index.isEmpty)
        XCTAssertTrue(index.add("/abs/file.rs"))
        XCTAssertTrue(index.contains("/abs/../abs/file.rs"))
    }

    // ".." in an absolute path clamps at the root instead of escaping it;
    // a relative ".." past the first component still escapes and is nil.
    // (Regression: `absolute` used to be computed after the loop that
    // read it, which the coverage build flagged as unreachable code.)
    func testNormalizeAbsoluteDotDotClampsAtRoot() {
        XCTAssertEqual(FinderIndex.normalize("/../b.rs"), "/b.rs")
        XCTAssertEqual(FinderIndex.normalize("/a/../../b.rs"), "/b.rs")
        XCTAssertEqual(FinderIndex.normalize("/a/b/../../c.rs"), "/c.rs")
        XCTAssertNil(FinderIndex.normalize("/.."))
        XCTAssertNil(FinderIndex.normalize("../b.rs"))
        XCTAssertNil(FinderIndex.normalize("a/../../b.rs"))
    }

    // finder.rs::rename_moves_entry_and_keeps_touch_state
    func testRenameMovesEntryAndKeepsTouchState() {
        var index = FinderIndex(paths: ["src/old.rs", "src/keep.rs"])
        index.recordAccess("src/old.rs", atMs: 5_000)
        index.setOpen("src/old.rs", true, atMs: 6_000)
        XCTAssertTrue(index.rename("src/old.rs", "src/new.rs"))
        XCTAssertFalse(index.contains("src/old.rs"))
        let entry = index.entry("src/new.rs")!
        XCTAssertEqual(entry.lastAccessMs, 6_000)
        XCTAssertTrue(entry.isOpen)
        let hits = index.queryAt("", limit: 2, nowMs: 6_000)
        XCTAssertEqual(hits[0].display, "src/new.rs")
        XCTAssertTrue(hits[0].open)
        XCTAssertTrue(index.rename("src/new.rs", "./src/new.rs"))
        XCTAssertFalse(index.rename("src/missing.rs", "src/missing.rs"))
    }

    // finder.rs::rename_onto_existing_merges_and_unknown_rename_adopts_history
    func testRenameMergeAndHistory() {
        var index = FinderIndex(paths: ["src/a.rs", "src/b.rs"])
        index.recordAccess("src/a.rs", atMs: 1_000)
        index.recordAccess("src/b.rs", atMs: 2_000)
        index.setOpen("src/b.rs", true, atMs: 2_000)
        XCTAssertTrue(index.rename("src/a.rs", "src/b.rs"))
        XCTAssertEqual(index.len, 1)
        XCTAssertEqual(index.entry("src/b.rs")?.lastAccessMs, 2_000)
        XCTAssertTrue(index.entry("src/b.rs")!.isOpen)
        index.recordAccess("src/seen.rs", atMs: 3_000)
        XCTAssertFalse(index.rename("src/seen.rs", "src/adopted.rs"))
        XCTAssertTrue(index.contains("src/adopted.rs"))
        XCTAssertEqual(index.entry("src/adopted.rs")?.lastAccessMs, 3_000)
        XCTAssertFalse(index.contains("src/seen.rs"))
        XCTAssertFalse(index.rename("src/b.rs", "../escape.rs"))
        XCTAssertTrue(index.contains("src/b.rs"))
    }

    // finder.rs::directory_events_remove_and_rename_subtrees
    func testDirectoryEvents() {
        var index = FinderIndex(paths: ["src/a.rs", "src/deep/b.rs", "src2/c.rs", "top.rs"])
        index.recordAccess("src/deep/b.rs", atMs: 1_000)
        XCTAssertEqual(index.renameUnder("src", "lib"), 2)
        XCTAssertTrue(index.contains("lib/a.rs"))
        XCTAssertTrue(index.contains("lib/deep/b.rs"))
        XCTAssertFalse(index.contains("src/a.rs"))
        XCTAssertTrue(index.contains("src2/c.rs"))
        XCTAssertEqual(index.entry("lib/deep/b.rs")?.lastAccessMs, 1_000)
        XCTAssertEqual(index.removeUnder("lib/deep"), 1)
        XCTAssertFalse(index.contains("lib/deep/b.rs"))
        XCTAssertEqual(index.removeUnder(""), 0)
        XCTAssertEqual(index.removeUnder("nope"), 0)
        XCTAssertEqual(index.renameUnder("nope", "x"), 0)
        XCTAssertEqual(index.len, 3)
    }

    // finder.rs::events_apply_incrementally
    func testEventsApplyIncrementally() {
        var index = FinderIndex()
        index.apply(.added("src/main.rs"))
        index.applyAll([.added("src/lib.rs"), .renamed(from: "src/lib.rs", to: "src/util.rs")])
        XCTAssertTrue(index.contains("src/main.rs"))
        XCTAssertTrue(index.contains("src/util.rs"))
        XCTAssertFalse(index.contains("src/lib.rs"))
        XCTAssertTrue(index.apply(.removed("src/main.rs")))
        XCTAssertFalse(index.contains("src/main.rs"))
        XCTAssertEqual(index.queryAt("util", limit: 4, nowMs: 0).count, 1)
    }

    // finder.rs::recency_boost_ranks_recent_first_and_decays
    func testRecencyBoostDecays() {
        let config = FinderConfig(recencyHalfLifeMs: 1_000)
        var index = FinderIndex(paths: ["b/main.rs", "a/main.rs"], config: config)
        index.recordAccess("b/main.rs", atMs: 10_000)
        var hits = index.queryAt("main", limit: 2, nowMs: 10_000)
        XCTAssertEqual(hits[0].display, "b/main.rs")
        XCTAssertEqual(hits[0].fuzzyScore, hits[1].fuzzyScore)
        XCTAssertEqual(hits[0].boost, config.recencyBoost)
        XCTAssertEqual(hits[0].score, hits[0].fuzzyScore + hits[0].boost)
        XCTAssertEqual(hits[1].boost, 0)
        hits = index.queryAt("main", limit: 2, nowMs: 11_000)
        XCTAssertEqual(hits[0].boost, 12)
        hits = index.queryAt("main", limit: 2, nowMs: 110_000)
        XCTAssertEqual(hits[0].boost, 0)
        XCTAssertEqual(hits[0].score, hits[1].score)
    }

    // finder.rs::open_boost_applies_while_open_only
    func testOpenBoost() {
        var index = FinderIndex(paths: ["b/main.rs", "a/main.rs"])
        var hits = index.queryAt("main", limit: 2, nowMs: 5_000)
        XCTAssertEqual(displays(hits), ["a/main.rs", "b/main.rs"])
        index.setOpen("b/main.rs", true, atMs: 5_000)
        hits = index.queryAt("main", limit: 2, nowMs: 5_000)
        XCTAssertEqual(hits[0].display, "b/main.rs")
        XCTAssertTrue(hits[0].open)
        XCTAssertEqual(hits[0].boost, 32 + 24)
        index.setOpen("b/main.rs", false, atMs: 6_000)
        hits = index.queryAt("main", limit: 2, nowMs: 6_000)
        let bHit = hits.first { $0.display == "b/main.rs" }!
        XCTAssertFalse(bHit.open)
        XCTAssertLessThan(bHit.boost, 56)
    }

    // finder.rs::empty_query_is_the_mru_list
    func testEmptyQueryMRU() {
        var index = FinderIndex(paths: ["c.rs", "a.rs", "b.rs"])
        index.recordAccess("a.rs", atMs: 1_000)
        index.recordAccess("c.rs", atMs: 2_000)
        index.recordAccess("b.rs", atMs: 3_000)
        let hits = index.queryAt("", limit: 3, nowMs: 3_000)
        XCTAssertEqual(displays(hits), ["b.rs", "c.rs", "a.rs"])
        XCTAssertTrue(hits.allSatisfy { $0.fuzzyScore == 0 && $0.indices.isEmpty })
        var index2 = FinderIndex(paths: ["c.rs", "a.rs"])
        index2.recordAccess("c.rs", atMs: 1_000)
        XCTAssertEqual(displays(index2.queryAt("", limit: 2, nowMs: 1_000)), ["c.rs", "a.rs"])
    }

    // finder.rs::hits_carry_highlight_indices_and_smart_case
    func testHitsCarryIndicesAndSmartCase() {
        let index = FinderIndex(paths: ["src/main.rs", "src/Mé.rs", "README.md"])
        let hits = index.queryAt("mrs", limit: 4, nowMs: 0)
        XCTAssertEqual(hits.count, 2)
        let mainHit = hits.first { $0.display == "src/main.rs" }!
        XCTAssertEqual(mainHit.indices, [4, 9, 10])
        XCTAssertEqual(fuzzyMatch("mrs", "src/main.rs")?.score, mainHit.fuzzyScore)
        let unicodeHits = index.queryAt("mé", limit: 4, nowMs: 0)
        XCTAssertEqual(displays(unicodeHits), ["src/Mé.rs"])
        XCTAssertEqual(unicodeHits[0].indices, [4, 5])
        XCTAssertTrue(index.queryAt("Main", limit: 4, nowMs: 0).isEmpty)
        XCTAssertEqual(index.queryAt("main", limit: 4, nowMs: 0).count, 1)
        XCTAssertTrue(index.queryAt("zzz", limit: 4, nowMs: 0).isEmpty)
        XCTAssertTrue(index.queryAt("mrs", limit: 0, nowMs: 0).isEmpty)
    }

    // finder.rs::touch_before_index_and_remove_readd_keep_recency
    func testTouchBeforeIndexAndReadd() {
        var index = FinderIndex()
        XCTAssertFalse(index.recordAccess("src/main.rs", atMs: 7_000))
        XCTAssertFalse(index.setOpen("src/other.rs", true, atMs: 7_000))
        XCTAssertTrue(index.add("src/main.rs"))
        XCTAssertTrue(index.add("src/other.rs"))
        XCTAssertEqual(index.entry("src/main.rs")?.lastAccessMs, 7_000)
        XCTAssertTrue(index.entry("src/other.rs")!.isOpen)
        XCTAssertEqual(index.entry("src/other.rs")?.lastAccessMs, 7_000)
        XCTAssertTrue(index.remove("src/main.rs"))
        XCTAssertTrue(index.add("src/main.rs"))
        XCTAssertEqual(index.entry("src/main.rs")?.lastAccessMs, 7_000)
    }

    // finder.rs::history_capacity_evicts_oldest_touch
    func testHistoryCapacityEvictsOldest() {
        var index = FinderIndex(config: FinderConfig(historyCapacity: 2))
        index.recordAccess("old.rs", atMs: 1_000)
        index.recordAccess("mid.rs", atMs: 2_000)
        index.recordAccess("new.rs", atMs: 3_000)
        XCTAssertTrue(index.add("old.rs"))
        XCTAssertTrue(index.add("new.rs"))
        XCTAssertNil(index.entry("old.rs")?.lastAccessMs)
        XCTAssertEqual(index.entry("new.rs")?.lastAccessMs, 3_000)
    }

    // finder.rs::future_timestamps_count_as_just_accessed
    func testFutureTimestamps() {
        var index = FinderIndex(paths: ["a.rs"])
        index.recordAccess("a.rs", atMs: 10_000)
        XCTAssertEqual(index.queryAt("", limit: 1, nowMs: 0)[0].boost, 24)
    }

    // finder.rs::sync_with_paths_diffs_and_preserves_survivors
    func testSyncWithPaths() {
        var index = FinderIndex(paths: ["src/a.rs", "src/b.rs", "src/gone.rs"])
        index.recordAccess("src/a.rs", atMs: 4_000)
        let report = index.syncWithPaths(["src/b.rs", "src/a.rs", "src/new.rs"])
        XCTAssertEqual(report, SyncReport(added: 1, removed: 1))
        XCTAssertFalse(index.contains("src/gone.rs"))
        XCTAssertTrue(index.contains("src/new.rs"))
        XCTAssertEqual(index.entry("src/a.rs")?.lastAccessMs, 4_000)
        index.recordAccess("src/gone.rs", atMs: 3_000)
        let report2 = index.syncWithPaths(["src/a.rs", "src/b.rs", "src/new.rs", "src/gone.rs"])
        XCTAssertEqual(report2.added, 1)
        XCTAssertEqual(index.entry("src/gone.rs")?.lastAccessMs, 3_000)
        index.clear()
        XCTAssertTrue(index.isEmpty)
        XCTAssertTrue(index.add("src/a.rs"))
        XCTAssertEqual(index.entry("src/a.rs")?.lastAccessMs, 4_000)
    }

    // finder.rs::finder_config_defaults_match_documented_values
    func testConfigDefaults() {
        let c = FinderConfig.default
        XCTAssertEqual(c.openBoost, 32)
        XCTAssertEqual(c.recencyBoost, 24)
        XCTAssertEqual(c.recencyHalfLifeMs, 24 * 60 * 60 * 1000)
        XCTAssertEqual(c.historyCapacity, 2048)
    }

    // finder.rs::add_all_counts_only_newly_indexed_valid_paths
    func testAddAllCountsOnlyNew() {
        var index = FinderIndex()
        XCTAssertEqual(index.addAll(["src/a.rs", "src/a.rs", "../bad.rs", "src/b.rs"]), 2)
        XCTAssertEqual(index.len, 2)
        XCTAssertEqual(index.addAll(["src/a.rs", "src/c.rs"]), 1)
        XCTAssertEqual(index.len, 3)
    }

    // finder.rs::zero_recency_half_life_decays_immediately
    func testZeroHalfLife() {
        let config = FinderConfig(recencyHalfLifeMs: 0)
        var index = FinderIndex(paths: ["a.rs", "b.rs"], config: config)
        index.recordAccess("a.rs", atMs: 100)
        let hits0 = index.queryAt("", limit: 2, nowMs: 100)
        XCTAssertEqual(hits0[0].boost, 24)
        let hits1 = index.queryAt("", limit: 2, nowMs: 101)
        XCTAssertEqual(hits1[1].boost, 0)
    }

    // finder.rs::sync_with_empty_paths_clears_the_index
    func testSyncWithEmptyClears() {
        var index = FinderIndex(paths: ["src/a.rs", "src/b.rs"])
        let report = index.syncWithPaths([])
        XCTAssertEqual(report, SyncReport(added: 0, removed: 2))
        XCTAssertTrue(index.isEmpty)
    }
}
