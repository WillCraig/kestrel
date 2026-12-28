import Foundation
import KestrelBuffer
import KestrelFindBlood

/// Which literal-find implementation the public APIs dispatch to.
public enum FindEngine: String, Sendable {
    /// The Blood-backed matcher (default).
    case blood
    /// The original Swift matcher kept for the settings switch.
    case swift
}

private final class FindEngineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: FindEngine = .blood

    func get() -> FindEngine {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }

    func set(_ value: FindEngine) {
        lock.lock()
        engine = value
        lock.unlock()
    }
}

/// Runtime selector for the literal-find engine. Mirrors
/// `FuzzyEngineSelection` in KestrelSearch.
public enum FindEngineSelection {
    private static let box = FindEngineBox()

    /// The active engine. Defaults to `.blood`.
    public static var current: FindEngine {
        get { box.get() }
        set { box.set(newValue) }
    }
}

/// Runs the Blood literal kernel over `buffer` sliced from `from`.
/// Returns nil when the kernel asks for the legacy fallback (its -1
/// invalid-UTF-8 marker; unreachable for Swift strings, kept as a guard).
func bloodFindLiteralMatches(
    buffer: Buffer, from: Int, pattern: String,
    caseSensitive: Bool, wholeWord: Bool
) -> [FindMatch]? {
    guard !pattern.isEmpty else { return nil }
    let len = buffer.lenChars
    let haystack = Array(buffer.slice(from..<len).utf8)
    let needle = Array(pattern.utf8)
    var options: UInt32 = 0
    if !caseSensitive { options |= 1 }
    if wholeWord { options |= 2 }
    var prevScalar: UInt32 = 0
    if from > 0 {
        options |= 4
        prevScalar = buffer.slice((from - 1)..<from).unicodeScalars.first?.value ?? 0
    }
    func call(_ out: inout UnsafeMutableBufferPointer<UInt64>) -> Int64 {
        haystack.withUnsafeBufferPointer { hb in
            needle.withUnsafeBufferPointer { nb in
                kestrel_find_literal(
                    hb.baseAddress, hb.count, nb.baseAddress, nb.count,
                    options, 0, prevScalar, out.baseAddress, out.count)
            }
        }
    }
    var probe: [UInt64] = [0]
    let needed = probe.withUnsafeMutableBufferPointer(call)
    if needed < 0 { return nil }
    if needed == 0 { return [] }
    var out = [UInt64](repeating: 0, count: Int(needed) * 2)
    let filled = out.withUnsafeMutableBufferPointer(call)
    guard filled == needed else { return nil }
    var matches: [FindMatch] = []
    matches.reserveCapacity(Int(needed))
    var i = 0
    while i < out.count {
        let start = from + Int(out[i])
        let end = from + Int(out[i + 1])
        matches.append(FindMatch(range: start..<end))
        i += 2
    }
    return matches
}
