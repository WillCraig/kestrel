// Port of `core/crates/commands/src/palette.rs`.
//
// The command palette model: fuzzy search over the registry, ranked by fuzzy
// score plus recency and frequency of use.

import Foundation
import KestrelSearch

/// Ranking tuning for a `CommandPalette`.
///
/// Scores are in the fuzzy matcher's units, so the defaults let recency
/// reorder close alignments without ever hiding a much better one.
public struct PaletteConfig: Equatable, Hashable, Sendable {
    /// Maximum recency bonus, reached by a just-used command and decaying
    /// exponentially. Set to 0 to disable the recency boost.
    public var recencyBoost: Int32
    /// Age at which the recency bonus halves, in milliseconds. Zero is treated
    /// as 1 ms (effectively immediate decay).
    public var recencyHalfLifeMs: UInt64
    /// Flat bonus per recorded use, before the cap.
    public var frequencyPerUse: Int32
    /// Maximum total frequency bonus. Set `frequencyPerUse` to 0 to disable
    /// the frequency boost.
    public var maxFrequencyBoost: Int32

    public init(
        recencyBoost: Int32 = 24,
        recencyHalfLifeMs: UInt64 = 7 * 24 * 60 * 60 * 1000,
        frequencyPerUse: Int32 = 2,
        maxFrequencyBoost: Int32 = 20
    ) {
        self.recencyBoost = recencyBoost
        self.recencyHalfLifeMs = recencyHalfLifeMs
        self.frequencyPerUse = frequencyPerUse
        self.maxFrequencyBoost = maxFrequencyBoost
    }
}

/// Which command field a palette hit matched. Priority order for ties:
/// title, id, category, description.
public enum MatchedField: Equatable, Hashable, Sendable {
    /// The command's human-readable title.
    case title
    /// The stable command id, e.g. `workbench.toggleTerminal`.
    case id
    /// The palette category, e.g. `editor`.
    case category
    /// The optional longer description.
    case description
}

/// Recorded usage of one command: how often it fired and when it last fired.
public struct PaletteUsage: Equatable, Hashable, Sendable {
    public var useCount: UInt64
    public var lastUsedMs: UInt64?
    public var seq: UInt64

    public init(useCount: UInt64 = 0, lastUsedMs: UInt64? = nil, seq: UInt64 = 0) {
        self.useCount = useCount
        self.lastUsedMs = lastUsedMs
        self.seq = seq
    }
}

/// One command's usage history in persistable form.
///
/// Serialized field names match the Rust serde spelling: `id`, `use_count`,
/// `last_used_ms` (with an explicit `null` when absent).
public struct UsageRecord: Equatable, Hashable, Sendable, Codable {
    /// The command id the record belongs to.
    public var id: String
    /// How many times the command fired.
    public var useCount: UInt64
    /// Milliseconds since the Unix epoch of the last recorded use.
    public var lastUsedMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case id
        case useCount = "use_count"
        case lastUsedMs = "last_used_ms"
    }

    public init(id: String, useCount: UInt64, lastUsedMs: UInt64?) {
        self.id = id
        self.useCount = useCount
        self.lastUsedMs = lastUsedMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.useCount = try container.decode(UInt64.self, forKey: .useCount)
        self.lastUsedMs = try container.decodeIfPresent(UInt64.self, forKey: .lastUsedMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(useCount, forKey: .useCount)
        if let lastUsedMs {
            try container.encode(lastUsedMs, forKey: .lastUsedMs)
        } else {
            try container.encodeNil(forKey: .lastUsedMs)
        }
    }

    /// Canonical serde field-order JSON spelling (`id`, `use_count`,
    /// `last_used_ms`).
    public func serdeJSONString() -> String {
        let quotedId: String
        if let data = try? JSONSerialization.data(withJSONObject: [id], options: []),
           let text = String(data: data, encoding: .utf8),
           text.hasPrefix("["), text.hasSuffix("]")
        {
            quotedId = String(text.dropFirst().dropLast())
        } else {
            let escaped = id
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            quotedId = "\"\(escaped)\""
        }
        let lastUsed = lastUsedMs.map { String($0) } ?? "null"
        return "{\"id\":\(quotedId),\"use_count\":\(useCount),\"last_used_ms\":\(lastUsed)}"
    }
}

/// One palette query result: the matched command and everything the shell
/// needs to render and rank it.
public struct PaletteHit: Equatable, Hashable, Sendable {
    /// The matched command (a copy from the registry).
    public let command: Command
    /// Combined ranking score, `fuzzyScore + boost` (saturating). Higher is
    /// better.
    public let score: Int32
    /// The fuzzy alignment score alone, against `matchedField`.
    public let fuzzyScore: Int32
    /// The recency + frequency boost added to `fuzzyScore`.
    public let boost: Int32
    /// The field the query matched best.
    public let matchedField: MatchedField
    /// Character indices into the matched field's text of the matched query
    /// characters, for highlighting. Empty for an empty query.
    public let indices: [UInt32]
    /// How many times the command was recorded as fired.
    public let useCount: UInt64
    /// Milliseconds since the Unix epoch of the last recorded use.
    public let lastUsedMs: UInt64?

    public init(
        command: Command,
        score: Int32,
        fuzzyScore: Int32,
        boost: Int32,
        matchedField: MatchedField,
        indices: [UInt32],
        useCount: UInt64,
        lastUsedMs: UInt64?
    ) {
        self.command = command
        self.score = score
        self.fuzzyScore = fuzzyScore
        self.boost = boost
        self.matchedField = matchedField
        self.indices = indices
        self.useCount = useCount
        self.lastUsedMs = lastUsedMs
    }
}

/// The command palette over a registry copy: usage history plus ranked fuzzy
/// queries.
public struct CommandPalette: Sendable {
    private let registry: CommandRegistry
    public var config: PaletteConfig
    private var usage: [CommandId: PaletteUsage]
    private var nextSeq: UInt64

    /// A palette over `registry` ranking with `config`.
    public init(registry: CommandRegistry, config: PaletteConfig = PaletteConfig()) {
        self.registry = registry
        self.config = config
        self.usage = [:]
        self.nextSeq = 1
    }

    /// A palette over `registry` ranking with `config`.
    public static func fromRegistry(
        _ registry: CommandRegistry,
        config: PaletteConfig = PaletteConfig()
    ) -> CommandPalette {
        CommandPalette(registry: registry, config: config)
    }

    /// Number of commands in the underlying registry.
    public var commandCount: Int { registry.count }

    /// Number of commands with recorded usage history.
    public var historyLen: Int { usage.count }

    /// Whether the command has recorded usage history.
    public func contains(_ id: CommandId) -> Bool {
        usage[id] != nil
    }

    /// The recorded usage of `id`, when it ever fired.
    public func usage(_ id: CommandId) -> PaletteUsage? {
        usage[id]
    }

    /// Records a firing of `id` at the current time. Returns `false` (recording
    /// nothing) when `id` is not in the registry.
    @discardableResult
    public mutating func recordUse(_ id: CommandId) -> Bool {
        recordUse(id, atMs: nowMs())
    }

    /// `recordUse` with an explicit firing time (milliseconds since the Unix
    /// epoch).
    @discardableResult
    public mutating func recordUse(_ id: CommandId, atMs: UInt64) -> Bool {
        if !registry.contains(id) {
            return false
        }
        let seq = allocSeq()
        var current = usage[id] ?? PaletteUsage()
        current.useCount = current.useCount == UInt64.max ? UInt64.max : current.useCount + 1
        current.lastUsedMs = atMs
        current.seq = seq
        usage[id] = current
        return true
    }

    /// Drops the recorded usage of `id`, returning whether any was recorded.
    @discardableResult
    public mutating func forget(_ id: CommandId) -> Bool {
        usage.removeValue(forKey: id) != nil
    }

    /// Drops all recorded usage history.
    public mutating func clearHistory() {
        usage.removeAll()
    }

    /// Exports the usage history in use-sequence order (oldest firing first).
    public func exportHistory() -> [UsageRecord] {
        var entries = Array(usage)
        entries.sort { $0.value.seq < $1.value.seq }
        return entries.map { id, record in
            UsageRecord(id: id.rawValue, useCount: record.useCount, lastUsedMs: record.lastUsedMs)
        }
    }

    /// Imports records previously produced by `exportHistory`, applying them
    /// in order (for a repeated id the last record wins) and re-stamping the
    /// use sequence in that order. Records naming unregistered commands are
    /// skipped. Returns how many records were applied.
    @discardableResult
    public mutating func importHistory(_ records: [UsageRecord]) -> Int {
        var applied = 0
        for record in records {
            let id = CommandId(record.id)
            if !registry.contains(id) {
                continue
            }
            let seq = allocSeq()
            usage[id] = PaletteUsage(
                useCount: record.useCount,
                lastUsedMs: record.lastUsedMs,
                seq: seq
            )
            applied += 1
        }
        return applied
    }

    /// The top `limit` hits for `query`, ranked as described in the module
    /// docs, with "now" taken from the system clock.
    public func query(_ query: String, limit: Int) -> [PaletteHit] {
        queryAt(query, limit: limit, nowMs: nowMs())
    }

    /// `query` with an explicit "now" (milliseconds since the Unix epoch) for
    /// recency decay.
    ///
    /// The query is trimmed. An empty query matches every command and ranks
    /// purely by boost (the most-recently-used list, then frequency, then
    /// title). A non-empty query returns only fuzzy matches. `limit == 0`
    /// returns nothing.
    public func queryAt(_ query: String, limit: Int, nowMs: UInt64) -> [PaletteHit] {
        if limit == 0 {
            return []
        }
        let trimmed = commandsTrim(query)
        var ranked: [(hit: PaletteHit, seq: UInt64)] = []
        ranked.reserveCapacity(registry.count)
        for command in registry.commands {
            let fuzzyScore: Int32
            let matchedField: MatchedField
            let indices: [UInt32]
            if trimmed.isEmpty {
                fuzzyScore = 0
                matchedField = .title
                indices = []
            } else {
                guard let found = bestMatch(trimmed, command) else { continue }
                fuzzyScore = found.score
                matchedField = found.field
                indices = found.indices
            }
            let currentUsage = usage[command.id] ?? PaletteUsage()
            let boost = boostFor(currentUsage, config, nowMs)
            let hit = PaletteHit(
                command: command,
                score: saturatingAddInt32(fuzzyScore, boost),
                fuzzyScore: fuzzyScore,
                boost: boost,
                matchedField: matchedField,
                indices: indices,
                useCount: currentUsage.useCount,
                lastUsedMs: currentUsage.lastUsedMs
            )
            ranked.append((hit, currentUsage.seq))
        }
        ranked.sort { a, b in
            rankCmp(a.hit, a.seq, b.hit, b.seq) == .orderedAscending
        }
        return ranked.prefix(limit).map { $0.hit }
    }

    private mutating func allocSeq() -> UInt64 {
        let seq = nextSeq
        nextSeq = nextSeq == UInt64.max ? UInt64.max : nextSeq + 1
        return seq
    }
}

func saturatingAddInt32(_ a: Int32, _ b: Int32) -> Int32 {
    Int32(clamping: Int64(a) + Int64(b))
}

/// Test-visible wrapper over `KestrelSearch.fuzzyMatch` (avoids leaking the
/// FuzzyMatch type across the module boundary in internal tests).
func paletteFuzzy(_ query: String, _ candidate: String) -> (score: Int32, indices: [UInt32])? {
    guard let matched = fuzzyMatch(query, candidate) else { return nil }
    return (matched.score, matched.indices)
}

/// The best fuzzy match of `query` over a command's fields, in priority order:
/// a later field only wins with a strictly higher score.
private func bestMatch(
    _ query: String,
    _ command: Command
) -> (score: Int32, field: MatchedField, indices: [UInt32])? {
    var best: (score: Int32, field: MatchedField, indices: [UInt32])?
    let fields: [(MatchedField, String)] = [
        (.title, command.title),
        (.id, command.id.rawValue),
        (.category, command.category.rawValue),
        (.description, command.description ?? ""),
    ]
    for (field, text) in fields {
        if text.isEmpty { continue }
        guard let matched = fuzzyMatch(query, text) else { continue }
        let wins: Bool
        if let currentBest = best {
            wins = matched.score > currentBest.score
        } else {
            wins = true
        }
        if wins {
            best = (matched.score, field, matched.indices)
        }
    }
    return best
}

/// Best-first ordering: combined score, then last-used time, then use
/// sequence, then use count, then title, then id. `.orderedAscending` means
/// `a` ranks before `b`. Total for any two distinct commands because ids are
/// unique.
func rankCmp(
    _ a: PaletteHit,
    _ aSeq: UInt64,
    _ b: PaletteHit,
    _ bSeq: UInt64
) -> ComparisonResult {
    if a.score != b.score {
        return a.score > b.score ? .orderedAscending : .orderedDescending
    }
    let al = a.lastUsedMs
    let bl = b.lastUsedMs
    if al != bl {
        if let al, let bl {
            return al > bl ? .orderedAscending : .orderedDescending
        }
        // Some before None.
        return al != nil ? .orderedAscending : .orderedDescending
    }
    if aSeq != bSeq {
        return aSeq > bSeq ? .orderedAscending : .orderedDescending
    }
    if a.useCount != b.useCount {
        return a.useCount > b.useCount ? .orderedAscending : .orderedDescending
    }
    if a.command.title != b.command.title {
        return a.command.title < b.command.title ? .orderedAscending : .orderedDescending
    }
    if a.command.id != b.command.id {
        return a.command.id < b.command.id ? .orderedAscending : .orderedDescending
    }
    return .orderedSame
}

/// Recency + frequency bonus for one usage record at `nowMs`.
/// Timestamps in the future count as age zero; never-used commands get no
/// bonus.
func boostFor(_ usage: PaletteUsage, _ config: PaletteConfig, _ nowMs: UInt64) -> Int32 {
    var boost: Int64 = 0
    if config.recencyBoost != 0 {
        if let at = usage.lastUsedMs {
            let halfLife = max(UInt64(1), config.recencyHalfLifeMs)
            let age = nowMs >= at ? nowMs - at : 0
            let limit = halfLife > UInt64.max / 64 ? UInt64.max : halfLife * 64
            if age < limit {
                let decay = Foundation.pow(0.5, Double(age) / Double(halfLife))
                boost += Int64(Double(config.recencyBoost) * decay)
            }
        }
    }
    if config.frequencyPerUse != 0 && config.maxFrequencyBoost > 0 {
        let perUse = Int64(config.frequencyPerUse)
        let count = Int64(min(usage.useCount, UInt64(Int32.max)))
        boost += min(count * perUse, Int64(config.maxFrequencyBoost))
    }
    let clamped = max(Int64(Int32.min), min(Int64(Int32.max), boost))
    return Int32(clamped)
}

/// Milliseconds since the Unix epoch (0 before it, saturating after).
func nowMs() -> UInt64 {
    let seconds = Date().timeIntervalSince1970
    if seconds <= 0 { return 0 }
    let ms = seconds * 1000.0
    if ms >= Double(UInt64.max) { return UInt64.max }
    return UInt64(ms)
}
