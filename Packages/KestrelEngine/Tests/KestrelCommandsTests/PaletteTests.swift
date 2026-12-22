import XCTest
import Foundation
import KestrelTestSupport
@testable import KestrelCommands

private let POOL: [(String, String, String)] = [
    ("a.one", "Toggle Terminal", "workbench"),
    ("b.two", "Toggle Wrap", "workbench"),
    ("a.three", "Find Next", "editor"),
    ("b.four", "Find Previous", "editor"),
    ("c.five", "Run Task", "tasks"),
    ("d.six", "Format Document", "editor"),
]

private func poolRegistry() -> CommandRegistry {
    var registry = CommandRegistry()
    for (i, entry) in POOL.enumerated() {
        let command: Command
        if i == 4 {
            command = Command(id: entry.0, title: entry.1, category: entry.2)
                .withDescription("Build and run it now")
        } else {
            command = Command(id: entry.0, title: entry.1, category: entry.2)
        }
        try! registry.register(command)
    }
    return registry
}

private func fieldText(_ hit: PaletteHit, _ field: MatchedField) -> String {
    switch field {
    case .title:
        return hit.command.title
    case .id:
        return hit.command.id.asString
    case .category:
        return hit.command.category.asString
    case .description:
        return hit.command.description ?? ""
    }
}

private func randomQuery(
    _ rng: inout SplitMix64,
    chars: [Character],
    maxLen: Int
) -> String {
    let len = rng.nextInt(upperBound: maxLen + 1)
    var out = ""
    out.reserveCapacity(len)
    for _ in 0..<len {
        out.append(chars[rng.nextInt(upperBound: chars.count)])
    }
    return out
}

final class PaletteTests: XCTestCase {
    // core/crates/commands/src/palette.rs::fuzzy_ranking_prefers_exact_title
    func testFuzzyRankingPrefersExactTitle() {
        let registry = CommandRegistry.withDefaults()
        let palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        let hits = palette.queryAt("toggle term", limit: 5, nowMs: 1000)
        XCTAssertEqual(hits[0].command.id.asString, "workbench.toggleTerminal")
        XCTAssertEqual(hits[0].matchedField, .title)
        XCTAssertEqual(hits[0].boost, 0, "never used: no boost")
        XCTAssertEqual(hits[0].score, hits[0].fuzzyScore)
        // Every returned hit really fuzzy-matches the query in its field.
        for hit in hits {
            let text = fieldText(hit, hit.matchedField)
            guard let matched = paletteFuzzy("toggle term", text) else {
                XCTFail("hit must match")
                continue
            }
            XCTAssertEqual(matched.score, hit.fuzzyScore)
            XCTAssertEqual(matched.indices, hit.indices)
        }
    }

    // core/crates/commands/src/palette.rs::matches_id_category_and_description_fields
    func testMatchesIdCategoryAndDescriptionFields() {
        let registry = CommandRegistry.withDefaults()
        let palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        // Category match: every editor command matches "editor".
        let hits = palette.queryAt("editor", limit: 50, nowMs: 0)
        XCTAssertTrue(hits.allSatisfy { h in
            h.matchedField == .title
                || h.matchedField == .id
                || h.matchedField == .category
        })
        XCTAssertTrue(
            hits.contains { $0.command.id.asString == "editor.undo" },
            "editor.undo matches via id/category"
        )
        // Description-only word: "modal" appears only in a description.
        let modalHits = palette.queryAt("modal", limit: 5, nowMs: 0)
        XCTAssertEqual(modalHits[0].command.id.asString, "vim.toggleMode")
        XCTAssertEqual(modalHits[0].matchedField, .description)
        // No match at all.
        XCTAssertTrue(palette.queryAt("zzzzzz", limit: 5, nowMs: 0).isEmpty)
        XCTAssertTrue(palette.queryAt("toggle", limit: 0, nowMs: 0).isEmpty, "limit 0")
    }

    // core/crates/commands/src/palette.rs::empty_query_is_mru_then_title_order
    func testEmptyQueryIsMruThenTitleOrder() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        let all = palette.queryAt("", limit: 500, nowMs: 10_000)
        XCTAssertEqual(all.count, registry.len, "empty query lists everything")
        // Never used: alphabetical by title (boost ties broken by title).
        let titles = all.map { $0.command.title }
        XCTAssertEqual(titles, titles.sorted())
        XCTAssertTrue(all.allSatisfy { h in
            h.fuzzyScore == 0 && h.indices.isEmpty
        })

        palette.recordUse(CommandId("editor.undo"), atMs: 9000)
        palette.recordUse(CommandId("tasks.run"), atMs: 10_000)
        let mru = palette.queryAt("  ", limit: 2, nowMs: 10_000)
        XCTAssertEqual(mru[0].command.id.asString, "tasks.run", "most recent first")
        XCTAssertEqual(mru[1].command.id.asString, "editor.undo")
        XCTAssertEqual(mru[0].useCount, 1)
        XCTAssertEqual(mru[0].lastUsedMs, 10_000)
    }

    // core/crates/commands/src/palette.rs::recency_decay_and_frequency_caps
    func testRecencyDecayAndFrequencyCaps() {
        var registry = CommandRegistry()
        try! registry.register(Command(id: "a.one", title: "Same", category: "editor"))
        try! registry.register(Command(id: "b.two", title: "Same", category: "editor"))
        let config = PaletteConfig(recencyHalfLifeMs: 1000)
        var palette = CommandPalette.fromRegistry(registry, config: config)
        palette.recordUse(CommandId("b.two"), atMs: 10_000)
        let hits = palette.queryAt("same", limit: 2, nowMs: 10_000)
        XCTAssertEqual(hits[0].command.id.asString, "b.two")
        XCTAssertEqual(hits[0].fuzzyScore, hits[1].fuzzyScore)
        XCTAssertEqual(hits[0].boost, 24 + 2, "fresh recency plus one use")
        XCTAssertEqual(hits[1].boost, 0)
        // One half-life later the recency bonus halves (24 -> 12).
        let laterHits = palette.queryAt("same", limit: 2, nowMs: 11_000)
        let b = laterHits.first { $0.command.id.asString == "b.two" }
        XCTAssertEqual(b?.boost, 12 + 2)
        // Far future: recency decayed away, frequency remains but capped.
        for _ in 0..<30 {
            palette.recordUse(CommandId("b.two"), atMs: 10_000)
        }
        let farHits = palette.queryAt("same", limit: 2, nowMs: 10_000 + 100_000)
        let farB = farHits.first { $0.command.id.asString == "b.two" }
        XCTAssertEqual(farB?.boost, 20, "frequency bonus caps at max_frequency_boost")
        XCTAssertEqual(farB?.useCount, 31)
    }

    // core/crates/commands/src/palette.rs::record_use_unknown_and_forget
    func testRecordUseUnknownAndForget() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        XCTAssertFalse(palette.recordUse(CommandId("no.such"), atMs: 1))
        XCTAssertFalse(palette.contains(CommandId("no.such")))
        XCTAssertTrue(palette.recordUse(CommandId("editor.undo"), atMs: 5))
        XCTAssertTrue(palette.recordUse(CommandId("editor.undo"), atMs: 6))
        let usage = palette.usage(CommandId("editor.undo"))
        XCTAssertEqual(usage?.useCount, 2)
        XCTAssertEqual(usage?.lastUsedMs, 6)
        XCTAssertTrue(palette.forget(CommandId("editor.undo")))
        XCTAssertFalse(palette.forget(CommandId("editor.undo")))
        XCTAssertEqual(palette.historyLen, 0)
    }

    // core/crates/commands/src/palette.rs::export_import_roundtrip_preserves_ranking
    func testExportImportRoundtripPreservesRanking() throws {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        palette.recordUse(CommandId("editor.undo"), atMs: 1000)
        palette.recordUse(CommandId("tasks.run"), atMs: 2000)
        palette.recordUse(CommandId("editor.undo"), atMs: 3000)
        let exported = palette.exportHistory()
        XCTAssertEqual(exported.count, 2)
        // Sequence order: tasks.run fired (seq 2) … undo last fired seq 3,
        // so undo sorts after tasks.run in export order.
        XCTAssertEqual(exported[0].id, "tasks.run")
        XCTAssertEqual(exported[1].id, "editor.undo")
        XCTAssertEqual(exported[1].useCount, 2)

        let json = try JSONEncoder().encode(exported)
        let restored = try JSONDecoder().decode([UsageRecord].self, from: json)
        var copy = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        XCTAssertEqual(copy.importHistory(restored), 2)
        let before = palette.queryAt("", limit: 5, nowMs: 4000).map { $0.command.id.asString }
        let after = copy.queryAt("", limit: 5, nowMs: 4000).map { $0.command.id.asString }
        XCTAssertEqual(before, after)
        XCTAssertEqual(copy.usage(CommandId("editor.undo"))?.useCount, 2)
        // Unknown records are skipped, not stored.
        let stray = [UsageRecord(id: "gone.command", useCount: 9, lastUsedMs: 1)]
        XCTAssertEqual(copy.importHistory(stray), 0)
        XCTAssertFalse(copy.contains(CommandId("gone.command")))
    }

    // core/crates/commands/src/palette.rs::future_timestamps_count_as_just_used
    func testFutureTimestampsCountAsJustUsed() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        palette.recordUse(CommandId("editor.undo"), atMs: 10_000)
        let hits = palette.queryAt("", limit: 1, nowMs: 0)
        XCTAssertEqual(hits[0].command.id.asString, "editor.undo")
        XCTAssertEqual(hits[0].boost, 24 + 2, "age clamps to zero, never negative")
    }

    // core/crates/commands/src/palette.rs::smart_case_is_inherited
    func testSmartCaseIsInherited() {
        let registry = CommandRegistry.withDefaults()
        let palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        XCTAssertFalse(palette.queryAt("Toggle", limit: 5, nowMs: 0).isEmpty)
        XCTAssertTrue(
            palette.queryAt("TOGGLE", limit: 5, nowMs: 0).isEmpty,
            "uppercase query is case-sensitive; no title has TOGGLE"
        )
    }

    // core/crates/commands/src/palette.rs::usage_default_and_palette_accessors
    func testUsageDefaultAndPaletteAccessors() {
        let usage = PaletteUsage()
        XCTAssertEqual(usage.useCount, 0)
        XCTAssertNil(usage.lastUsedMs)

        let registry = CommandRegistry.withDefaults()
        let config = PaletteConfig(recencyBoost: 3)
        var palette = CommandPalette.fromRegistry(registry, config: config)
        XCTAssertEqual(palette.config, config)
        XCTAssertEqual(palette.commandCount, registry.len)
        XCTAssertEqual(palette.historyLen, 0)
        let undo = CommandId("editor.undo")
        XCTAssertFalse(palette.contains(undo))
        XCTAssertNil(palette.usage(undo))

        XCTAssertTrue(palette.recordUse(undo, atMs: 5000))
        XCTAssertTrue(palette.contains(undo))
        XCTAssertEqual(palette.historyLen, 1)
        let recorded = palette.usage(undo)
        XCTAssertEqual(recorded?.useCount, 1)
        XCTAssertEqual(recorded?.lastUsedMs, 5000)
    }

    // core/crates/commands/src/palette.rs::clear_history_drops_all_usage
    func testClearHistoryDropsAllUsage() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        palette.recordUse(CommandId("editor.undo"), atMs: 1000)
        palette.recordUse(CommandId("editor.redo"), atMs: 2000)
        XCTAssertEqual(palette.historyLen, 2)
        palette.clearHistory()
        XCTAssertEqual(palette.historyLen, 0)
        XCTAssertTrue(palette.exportHistory().isEmpty)
        XCTAssertNil(palette.usage(CommandId("editor.undo")))
        // Recording still works after a clear.
        XCTAssertTrue(palette.recordUse(CommandId("editor.undo"), atMs: 3000))
        XCTAssertEqual(palette.historyLen, 1)
    }

    // core/crates/commands/src/palette.rs::import_history_skips_unknown_and_last_duplicate_wins
    func testImportHistorySkipsUnknownAndLastDuplicateWins() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        let records = [
            UsageRecord(id: "editor.undo", useCount: 2, lastUsedMs: 100),
            UsageRecord(id: "not.registered", useCount: 9, lastUsedMs: 200),
            UsageRecord(id: "editor.undo", useCount: 5, lastUsedMs: 300),
        ]
        // Two records apply (the duplicate included); the unknown id is skipped.
        XCTAssertEqual(palette.importHistory(records), 2)
        XCTAssertEqual(palette.historyLen, 1)
        let usage = palette.usage(CommandId("editor.undo"))
        XCTAssertEqual(usage?.useCount, 5, "last duplicate wins")
        XCTAssertEqual(usage?.lastUsedMs, 300)
        XCTAssertNil(palette.usage(CommandId("not.registered")))
        XCTAssertEqual(palette.importHistory([]), 0)
    }

    // core/crates/commands/src/palette.rs::palette_config_defaults_and_lookup_edges
    func testPaletteConfigDefaultsAndLookupEdges() {
        let config = PaletteConfig()
        XCTAssertEqual(config.recencyBoost, 24)
        XCTAssertEqual(config.recencyHalfLifeMs, 7 * 24 * 60 * 60 * 1000)
        XCTAssertEqual(config.frequencyPerUse, 2)
        XCTAssertEqual(config.maxFrequencyBoost, 20)

        let registry = CommandRegistry.withDefaults()
        let palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        let all = palette.queryAt("", limit: Int.max, nowMs: 0)
        XCTAssertEqual(all.count, registry.len)
    }

    // core/crates/commands/src/palette.rs::boost_disable_switches_and_zero_half_life
    func testBoostDisableSwitchesAndZeroHalfLife() {
        var registry = CommandRegistry()
        try! registry.register(Command(id: "b.two", title: "Same", category: "editor"))
        let boostOfB: (CommandPalette, UInt64) -> Int32 = { palette, now in
            palette.queryAt("same", limit: 1, nowMs: now)
                .first { $0.command.id.asString == "b.two" }!.boost
        }

        // recency_boost = 0: only the frequency bonus remains.
        var noRecency = CommandPalette.fromRegistry(
            registry,
            config: PaletteConfig(recencyBoost: 0)
        )
        noRecency.recordUse(CommandId("b.two"), atMs: 10_000)
        XCTAssertEqual(boostOfB(noRecency, 10_000), 2)

        // frequency_per_use = 0: only the recency bonus remains.
        var noFreq = CommandPalette.fromRegistry(
            registry,
            config: PaletteConfig(frequencyPerUse: 0)
        )
        noFreq.recordUse(CommandId("b.two"), atMs: 10_000)
        XCTAssertEqual(boostOfB(noFreq, 10_000), 24)

        // max_frequency_boost = 0: frequency bonus disabled too.
        var noCap = CommandPalette.fromRegistry(
            registry,
            config: PaletteConfig(maxFrequencyBoost: 0)
        )
        noCap.recordUse(CommandId("b.two"), atMs: 10_000)
        XCTAssertEqual(boostOfB(noCap, 10_000), 24)

        // recency_half_life_ms = 0 is treated as 1ms: full bonus at the
        // firing instant, half a millisecond later decayed by one half-life.
        var instantDecay = CommandPalette.fromRegistry(
            registry,
            config: PaletteConfig(recencyHalfLifeMs: 0, frequencyPerUse: 0)
        )
        instantDecay.recordUse(CommandId("b.two"), atMs: 10_000)
        XCTAssertEqual(boostOfB(instantDecay, 10_000), 24)
        XCTAssertEqual(boostOfB(instantDecay, 10_001), 12)
        // Beyond 64 half-lives the recency bonus is gone entirely.
        XCTAssertEqual(boostOfB(instantDecay, 10_000 + 65), 0)
    }

    // core/crates/commands/src/palette.rs::ranking_tie_breaks_by_sequence_then_title_then_id
    func testRankingTieBreaksBySequenceThenTitleThenId() {
        var registry = CommandRegistry()
        // Same title and category; registration order is b before a.
        try! registry.register(Command(id: "b.two", title: "Same", category: "editor"))
        try! registry.register(Command(id: "a.one", title: "Same", category: "editor"))
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())

        // Never used: title ties, so id ascending decides.
        let hits = palette.queryAt("", limit: 2, nowMs: 0)
        XCTAssertEqual(hits[0].command.id.asString, "a.one")
        XCTAssertEqual(hits[1].command.id.asString, "b.two")

        // Same firing timestamp: the later use sequence (b) wins.
        palette.recordUse(CommandId("a.one"), atMs: 5000)
        palette.recordUse(CommandId("b.two"), atMs: 5000)
        let usedHits = palette.queryAt("", limit: 2, nowMs: 5000)
        XCTAssertEqual(
            usedHits[0].command.id.asString,
            "b.two",
            "equal last-used time falls through to use sequence"
        )
        XCTAssertEqual(usedHits[0].boost, usedHits[1].boost)
    }

    // core/crates/commands/src/palette.rs::matched_field_is_category_or_id_when_only_they_match
    func testMatchedFieldIsCategoryOrIdWhenOnlyTheyMatch() {
        var registry = CommandRegistry()
        try! registry.register(Command(id: "x.zebra", title: "Zebra", category: "editor"))
        try! registry.register(Command(id: "editor.undo", title: "Zebra", category: "misc"))
        let palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())

        let hits = palette.queryAt("editor", limit: 5, nowMs: 0)
        guard let categoryHit = hits.first(where: { $0.command.id.asString == "x.zebra" }) else {
            XCTFail("category-only match is returned")
            return
        }
        XCTAssertEqual(categoryHit.matchedField, .category)
        XCTAssertEqual(categoryHit.indices.count, "editor".count)

        let idHits = palette.queryAt("editor.undo", limit: 5, nowMs: 0)
        XCTAssertEqual(idHits.count, 1)
        XCTAssertEqual(idHits[0].matchedField, .id)
        XCTAssertEqual(idHits[0].indices.count, "editor.undo".count)
    }

    // core/crates/commands/src/palette.rs::record_use_and_query_use_the_real_clock
    func testRecordUseAndQueryUseTheRealClock() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        let before = nowMs()
        XCTAssertTrue(palette.recordUse(CommandId("editor.undo")))
        let after = nowMs()
        let usage = palette.usage(CommandId("editor.undo"))
        XCTAssertEqual(usage?.useCount, 1)
        guard let last = usage?.lastUsedMs else {
            XCTFail("real-clock record has a time")
            return
        }
        XCTAssertTrue(
            last >= before && last <= after,
            "\(last) outside [\(before), \(after)]"
        )
        let hits = palette.query("undo", limit: 5)
        XCTAssertEqual(hits[0].command.id.asString, "editor.undo")
        XCTAssertEqual(hits[0].useCount, 1)
    }

    // core/crates/commands/src/palette.rs::record_use_at_overwrites_timestamp_even_when_clock_goes_backwards
    func testRecordUseAtOverwritesTimestampEvenWhenClockGoesBackwards() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        palette.recordUse(CommandId("editor.undo"), atMs: 10_000)
        palette.recordUse(CommandId("editor.undo"), atMs: 5_000)
        let usage = palette.usage(CommandId("editor.undo"))
        XCTAssertEqual(usage?.useCount, 2)
        XCTAssertEqual(usage?.lastUsedMs, 5_000)
    }

    // core/crates/commands/src/palette.rs::import_history_replaces_existing_and_preserves_record_order
    func testImportHistoryReplacesExistingAndPreservesRecordOrder() {
        let registry = CommandRegistry.withDefaults()
        var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
        palette.recordUse(CommandId("editor.undo"), atMs: 999)
        let records = [
            UsageRecord(id: "editor.undo", useCount: 2, lastUsedMs: 50),
            UsageRecord(id: "tasks.run", useCount: 3, lastUsedMs: 60),
            UsageRecord(id: "editor.undo", useCount: 7, lastUsedMs: 70),
        ]
        XCTAssertEqual(palette.importHistory(records), 3)
        XCTAssertEqual(palette.historyLen, 2)
        let usage = palette.usage(CommandId("editor.undo"))
        XCTAssertEqual(usage?.useCount, 7, "last record replaces, never adds")
        XCTAssertEqual(usage?.lastUsedMs, 70)
        let exported = palette.exportHistory()
        XCTAssertEqual(exported.map { $0.id }, ["tasks.run", "editor.undo"])
    }

    // core/crates/commands/src/palette.rs::usage_record_serde_spelling_includes_null_last_used
    func testUsageRecordSerdeSpellingIncludesNullLastUsed() throws {
        let record = UsageRecord(id: "editor.undo", useCount: 3, lastUsedMs: nil)
        XCTAssertEqual(
            record.serdeJSONString(),
            #"{"id":"editor.undo","use_count":3,"last_used_ms":null}"#
        )
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(UsageRecord.self, from: encoded)
        XCTAssertEqual(decoded, record)
        let encodedText = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(encodedText.contains(#""last_used_ms":null"#), encodedText)
    }

    // ---- property tests ----

    // core/crates/commands/src/palette.rs::query_invariants
    func testQueryInvariants() {
        let queryChars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ .")
        var rng = SplitMix64(seed: 0x2001)
        for run in 0..<64 {
            let registry = poolRegistry()
            var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
            var counts: [String: UInt64] = [:]
            let opsCount = rng.nextInt(upperBound: 11)
            for _ in 0..<opsCount {
                let pick = rng.nextInt(upperBound: POOL.count + 1)
                let t = UInt64(rng.nextInt(upperBound: 5))
                if pick < POOL.count {
                    let id = CommandId(POOL[pick].0)
                    XCTAssertTrue(palette.recordUse(id, atMs: 1000 + t * 1000))
                    counts[POOL[pick].0, default: 0] += 1
                } else {
                    // One past the pool: an unregistered id records nothing.
                    XCTAssertFalse(
                        palette.recordUse(CommandId("x.unknown"), atMs: 1000)
                    )
                }
            }
            let query = randomQuery(&rng, chars: queryChars, maxLen: 6)
            let limit = rng.nextInt(upperBound: 9)
            let now: UInt64 = 6000
            let hits = palette.queryAt(query, limit: limit, nowMs: now)
            let trimmed = commandsTrim(query)
            XCTAssertLessThanOrEqual(hits.count, limit)

            // Completeness: all fuzzy matches (every command for an empty
            // query), capped at the limit.
            let matching = registry.commands.filter { cmd in
                if trimmed.isEmpty { return true }
                let texts = [
                    cmd.title,
                    cmd.id.rawValue,
                    cmd.category.rawValue,
                    cmd.description ?? "",
                ]
                return texts.contains { paletteFuzzy(trimmed, $0) != nil }
            }.count
            XCTAssertEqual(hits.count, min(limit, matching), "run \(run)")

            for (i, hit) in hits.enumerated() {
                // Score composition and highlight honesty.
                XCTAssertEqual(
                    hit.score,
                    saturatingAddInt32(hit.fuzzyScore, hit.boost)
                )
                let usage = palette.usage(hit.command.id) ?? PaletteUsage()
                XCTAssertEqual(hit.boost, boostFor(usage, palette.config, now))
                XCTAssertEqual(hit.useCount, usage.useCount)
                XCTAssertEqual(hit.lastUsedMs, usage.lastUsedMs)
                if trimmed.isEmpty {
                    XCTAssertEqual(hit.fuzzyScore, 0)
                    XCTAssertTrue(hit.indices.isEmpty)
                } else {
                    let text = fieldText(hit, hit.matchedField)
                    guard let matched = paletteFuzzy(trimmed, text) else {
                        XCTFail("hit field must match")
                        continue
                    }
                    XCTAssertEqual(hit.fuzzyScore, matched.score)
                    XCTAssertEqual(hit.indices, matched.indices)
                }
                // Order: no later hit outranks an earlier one.
                if i > 0 {
                    let prev = hits[i - 1]
                    let prevSeq = palette.usage(prev.command.id)?.seq ?? 0
                    let seq = palette.usage(hit.command.id)?.seq ?? 0
                    XCTAssertEqual(
                        rankCmp(prev, prevSeq, hit, seq),
                        .orderedAscending,
                        "hits out of order at \(i)"
                    )
                }
            }
            for (id, count) in counts {
                XCTAssertEqual(
                    palette.usage(CommandId(id))?.useCount,
                    count
                )
            }
        }
    }

    // core/crates/commands/src/palette.rs::export_import_preserves_ranking
    func testExportImportPreservesRanking() throws {
        let queryChars = Array("abcdefghijklmnopqrstuvwxyz")
        var rng = SplitMix64(seed: 0x2002)
        for run in 0..<64 {
            let registry = poolRegistry()
            var palette = CommandPalette.fromRegistry(registry, config: PaletteConfig())
            let opsCount = rng.nextInt(upperBound: 11)
            for _ in 0..<opsCount {
                let pick = rng.nextInt(upperBound: POOL.count)
                let t = UInt64(rng.nextInt(upperBound: 5))
                palette.recordUse(
                    CommandId(POOL[pick].0),
                    atMs: 1000 + t * 1000
                )
            }
            let exported = palette.exportHistory()
            let json = try JSONEncoder().encode(exported)
            let restored = try JSONDecoder().decode([UsageRecord].self, from: json)
            XCTAssertEqual(restored, exported)
            var copy = CommandPalette.fromRegistry(registry, config: PaletteConfig())
            XCTAssertEqual(copy.importHistory(restored), exported.count)
            XCTAssertEqual(copy.exportHistory(), exported)
            let query = randomQuery(&rng, chars: queryChars, maxLen: 5)
            let before = palette.queryAt(query, limit: 6, nowMs: 6000)
                .map { $0.command.id.asString }
            let after = copy.queryAt(query, limit: 6, nowMs: 6000)
                .map { $0.command.id.asString }
            XCTAssertEqual(before, after, "run \(run)")
        }
    }
}
