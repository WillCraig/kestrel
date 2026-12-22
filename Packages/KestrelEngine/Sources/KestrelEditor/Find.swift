// Ported from core/crates/editor/src/find.rs
import Foundation
import KestrelBuffer
import KestrelRegex

public let DEFAULT_WINDOW_CHARS = 32 * 1024
public let REGEX_OVERLAP_CHARS = 4 * 1024

public struct FindOptions: Equatable, Sendable {
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public var regex: Bool
    public init(caseSensitive: Bool = true, wholeWord: Bool = false, regex: Bool = false) {
        self.caseSensitive = caseSensitive; self.wholeWord = wholeWord; self.regex = regex
    }
    public static let `default` = FindOptions()
    public func withCaseSensitive(_ v: Bool) -> FindOptions {
        var o = self; o.caseSensitive = v; return o
    }
    public func withWholeWord(_ v: Bool) -> FindOptions {
        var o = self; o.wholeWord = v; return o
    }
    public func withRegex(_ v: Bool) -> FindOptions {
        var o = self; o.regex = v; return o
    }
}

public struct FindMatch: Equatable, Hashable, Sendable {
    public var range: Range<Int>
    public init(range: Range<Int>) { self.range = range }
    public var start: Int { range.lowerBound }
    public var end: Int { range.upperBound }
    public var lenChars: Int { range.upperBound - range.lowerBound }
    public var isEmpty: Bool { range.lowerBound == range.upperBound }
    public func text(_ buffer: Buffer) -> String { buffer.slice(range) }
}

public enum FindError: Error, Equatable {
    case emptyQuery
    case invalidRegex(String)
    case edit(EditError)
}

public struct ReplaceOutcome: Equatable, Sendable {
    public var outcome: EditOutcome
    public var replacements: Int
    public var selections: SelectionSet { outcome.selections }
    public var transaction: Transaction { outcome.transaction }
}

private func isWordScalar(_ c: Unicode.Scalar) -> Bool {
    c == "_" || c.properties.isAlphabetic || c.properties.numericType != nil
}

private func scalarArray(_ s: String) -> [Unicode.Scalar] { Array(s.unicodeScalars) }

private func kmpPrefix(_ pattern: [Unicode.Scalar]) -> [Int] {
    var prefix = Array(repeating: 0, count: pattern.count)
    var len = 0
    if pattern.count > 1 {
        for i in 1..<pattern.count {
            while len > 0 && pattern[i] != pattern[len] { len = prefix[len - 1] }
            if pattern[i] == pattern[len] { len += 1 }
            prefix[i] = len
        }
    }
    return prefix
}

private func kmpFind(_ text: [Unicode.Scalar], _ pattern: [Unicode.Scalar], _ prefix: [Int], from: Int) -> (Int, Int)? {
    if pattern.isEmpty { return nil }
    var state = 0
    var i = max(0, from)
    while i < text.count {
        if text[i] == pattern[state] {
            state += 1; i += 1
            if state == pattern.count { return (i - state, i) }
        } else if state > 0 {
            state = prefix[state - 1]
        } else {
            i += 1
        }
    }
    return nil
}

private func buildRegex(_ pattern: String, _ caseSensitive: Bool) throws -> Regex {
    var opts: RegexOptions = [.multiLine]
    if !caseSensitive { opts.insert(.caseInsensitive) }
    do { return try Regex(pattern, options: opts) }
    catch { throw FindError.invalidRegex(String(describing: error)) }
}

enum QueryKind {
    case literal(caseSensitive: Bool, needleChars: Int, folded: [Unicode.Scalar], prefix: [Int])
    case regex(Regex)
}

struct CompiledQuery {
    var kind: QueryKind
    var pattern: String
    var wholeWord: Bool

    static func compile(_ pattern: String, _ options: FindOptions) throws -> CompiledQuery {
        if pattern.isEmpty { throw FindError.emptyQuery }
        if options.regex {
            return CompiledQuery(kind: .regex(try buildRegex(pattern, options.caseSensitive)),
                                 pattern: pattern, wholeWord: options.wholeWord)
        }
        let needle = scalarArray(pattern)
        if options.caseSensitive {
            return CompiledQuery(kind: .literal(caseSensitive: true, needleChars: needle.count,
                                                folded: needle, prefix: kmpPrefix(needle)),
                                 pattern: pattern, wholeWord: options.wholeWord)
        }
        var folded: [Unicode.Scalar] = []
        for sc in needle {
            for f in String(sc).lowercased().unicodeScalars { folded.append(f) }
        }
        return CompiledQuery(kind: .literal(caseSensitive: false, needleChars: needle.count,
                                            folded: folded, prefix: kmpPrefix(folded)),
                             pattern: pattern, wholeWord: options.wholeWord)
    }
}

public struct FindIterator {
    private let buffer: Buffer
    private let query: CompiledQuery
    private var matches: [FindMatch]
    private var index = 0

    init(buffer: Buffer, query: CompiledQuery, start: Int, windowChars: Int = DEFAULT_WINDOW_CHARS) {
        self.buffer = buffer
        self.query = query
        self.matches = []
        _ = windowChars
        self.matches = FindIterator.compute(buffer: buffer, query: query, startAt: start)
    }

    public mutating func nextMatch() -> FindMatch? {
        if index >= matches.count { return nil }
        let m = matches[index]
        index += 1
        return m
    }

    private func wordBoundaries(_ start: Int, _ end: Int) -> Bool {
        let beforeOK = start == 0 || !isWordScalar(buffer.slice((start - 1)..<start).unicodeScalars.first ?? "\0")
        let afterOK = end >= buffer.lenChars || !isWordScalar(buffer.slice(end..<(end + 1)).unicodeScalars.first ?? "\0")
        return beforeOK && afterOK
    }

    static func compute(buffer: Buffer, query: CompiledQuery, startAt: Int) -> [FindMatch] {
        let len = buffer.lenChars
        let from = max(0, min(startAt, len))
        var out: [FindMatch] = []
        switch query.kind {
        case let .literal(caseSensitive, needleChars, folded, prefix):
            let hay = scalarArray(buffer.slice(from..<len))
            var pos = 0
            if caseSensitive {
                while pos < hay.count {
                    guard let (s, e) = kmpFind(hay, folded, prefix, from: pos) else { break }
                    let start = from + s
                    let end = from + e
                    pos = e
                    if query.wholeWord && !wordBoundariesStatic(buffer, start, end) { continue }
                    out.append(FindMatch(range: start..<end))
                }
            } else {
                var norm: [Unicode.Scalar] = []
                var map: [Int] = []
                for (i, sc) in hay.enumerated() {
                    let lower = String(sc).lowercased().unicodeScalars
                    if lower.isEmpty {
                        norm.append(sc); map.append(i)
                    } else {
                        for f in lower { norm.append(f); map.append(i) }
                    }
                }
                var normFrom = 0
                while normFrom < norm.count {
                    guard let (ns, ne) = kmpFind(norm, folded, prefix, from: normFrom) else { break }
                    let start = from + map[ns]
                    let end = from + map[ne - 1] + 1
                    normFrom = ne
                    if query.wholeWord && !wordBoundariesStatic(buffer, start, end) { continue }
                    out.append(FindMatch(range: start..<end))
                }
            }
            _ = needleChars
        case let .regex(regex):
            let fullText = buffer.slice(from..<len)
            let scalars = scalarArray(fullText)
            var at = 0
            var prevNonemptyEnd: Int? = nil
            while at <= scalars.count {
                let subText = String(String.UnicodeScalarView(scalars[at..<scalars.count]))
                guard let found = regex.find(in: subText) else { break }
                let startRel = at + found.start
                let endRel = at + found.end
                let empty = startRel == endRel
                let atEnd = endRel >= scalars.count
                // Suppress zero-length match at the end of a non-empty match.
                if empty && prevNonemptyEnd == startRel {
                    if atEnd { break }
                    at = endRel + 1
                    continue
                }
                let start = from + startRel
                let end = from + endRel
                if !(query.wholeWord && !wordBoundariesStatic(buffer, start, end)) {
                    out.append(FindMatch(range: start..<end))
                    if empty { prevNonemptyEnd = nil } else { prevNonemptyEnd = end }
                }
                if atEnd { break }
                at = empty ? endRel + 1 : endRel
                if at <= 0 && empty && !atEnd && endRel == 0 { /* unreachable */ }
            }
        }
        return out
    }

    private static func wordBoundariesStatic(_ buffer: Buffer, _ start: Int, _ end: Int) -> Bool {
        let before: Bool
        if start == 0 { before = true }
        else {
            let sc = buffer.slice((start - 1)..<start).unicodeScalars.first ?? "\0"
            before = !isWordScalar(sc)
        }
        let after: Bool
        if end >= buffer.lenChars { after = true }
        else {
            let sc = buffer.slice(end..<(end + 1)).unicodeScalars.first ?? "\0"
            after = !isWordScalar(sc)
        }
        return before && after
    }
}

public func findIter(_ buffer: Buffer, _ pattern: String, _ options: FindOptions = .default) throws -> FindIterator {
    let q = try CompiledQuery.compile(pattern, options)
    return FindIterator(buffer: buffer, query: q, start: 0)
}

public func findAll(_ buffer: Buffer, _ pattern: String, _ options: FindOptions = .default) throws -> [FindMatch] {
    var it = try findIter(buffer, pattern, options)
    var out: [FindMatch] = []
    while let m = it.nextMatch() { out.append(m) }
    return out
}

public func findNext(_ buffer: Buffer, _ pattern: String, _ options: FindOptions = .default,
                     fromChar: Int, wrap: Bool) throws -> FindMatch? {
    let q = try CompiledQuery.compile(pattern, options)
    let from = max(0, min(fromChar, buffer.lenChars))
    var fwd = FindIterator(buffer: buffer, query: q, start: from)
    if let m = fwd.nextMatch() { return m }
    if wrap && from > 0 {
        var wrapped = FindIterator(buffer: buffer, query: q, start: 0)
        return wrapped.nextMatch()
    }
    return nil
}

public func findPrev(_ buffer: Buffer, _ pattern: String, _ options: FindOptions = .default,
                     fromChar: Int, wrap: Bool) throws -> FindMatch? {
    let from = max(0, min(fromChar, buffer.lenChars))
    let all = try findAll(buffer, pattern, options)
    let before = all.last(where: { $0.start < from })
    return before ?? (wrap ? all.last : nil)
}

public func selectAllOccurrences(_ buffer: Buffer, _ pattern: String,
                                 _ options: FindOptions = .default) throws -> SelectionSet {
    var selections: [Selection] = []
    for found in try findAll(buffer, pattern, options) {
        if let last = selections.last, found.start <= last.end {
            selections[selections.count - 1].head = max(last.head, found.end)
        } else {
            selections.append(Selection(anchor: found.start, head: found.end))
        }
    }
    return SelectionSet(selections)
}

private struct Coverage {
    let selections: [Selection]
    var index = 0
    mutating func covers(_ start: Int, _ end: Int) -> Bool {
        while index < selections.count && selections[index].end < start { index += 1 }
        guard index < selections.count else { return false }
        return selections[index].start <= start && end <= selections[index].end
    }
}

public func addNextOccurrence(_ buffer: Buffer, _ pattern: String, _ options: FindOptions = .default,
                              current: SelectionSet) throws -> SelectionSet? {
    guard let found = try chooseNextOccurrence(buffer, pattern, options, current) else { return nil }
    var set = current
    set.add(Selection(anchor: found.start, head: found.end))
    return set
}

public func addPreviousOccurrence(_ buffer: Buffer, _ pattern: String, _ options: FindOptions = .default,
                                  current: SelectionSet) throws -> SelectionSet? {
    guard let found = try choosePreviousOccurrence(buffer, pattern, options, current) else { return nil }
    var set = current
    set.add(Selection(anchor: found.start, head: found.end))
    return set
}

private func chooseNextOccurrence(_ buffer: Buffer, _ pattern: String, _ options: FindOptions,
                                  _ current: SelectionSet) throws -> FindMatch? {
    let all = try findAll(buffer, pattern, options)
    var coverage = Coverage(selections: current.asSlice)
    let anchor = current.asSlice.last?.head ?? 0
    var selectedAny = false
    var candidate: FindMatch?
    var firstUnselected: FindMatch?
    var seed: FindMatch?
    for found in all {
        if coverage.covers(found.start, found.end) {
            selectedAny = true
            candidate = nil
        } else {
            if firstUnselected == nil { firstUnselected = found }
            if selectedAny && candidate == nil { candidate = found }
            if seed == nil && found.end > anchor { seed = found }
        }
    }
    if let c = candidate { return c }
    if !selectedAny { return seed ?? firstUnselected }
    return firstUnselected
}

private func choosePreviousOccurrence(_ buffer: Buffer, _ pattern: String, _ options: FindOptions,
                                      _ current: SelectionSet) throws -> FindMatch? {
    let all = try findAll(buffer, pattern, options)
    var coverage = Coverage(selections: current.asSlice)
    let anchor = current.asSlice.last?.head ?? 0
    var seenSelected = false
    var prevCandidate: FindMatch?
    var lastUnselected: FindMatch?
    var seed: FindMatch?
    for found in all {
        if coverage.covers(found.start, found.end) {
            if !seenSelected {
                prevCandidate = lastUnselected
                seenSelected = true
            }
        } else {
            if found.start < anchor { seed = found }
            lastUnselected = found
        }
    }
    if seenSelected { return prevCandidate ?? lastUnselected }
    return seed ?? lastUnselected
}

private func expansionFor(_ buffer: Buffer, _ regex: Regex?, _ found: FindMatch, _ replacement: String) -> String {
    guard let regex = regex else { return replacement }
    let len = buffer.lenChars
    let ctxStart = max(0, found.start - 1)
    let ctxEnd = min(len, found.end + 1)
    let haystack = buffer.slice(ctxStart..<ctxEnd)
    let wantStart = found.start - ctxStart
    let wantEnd = found.end - ctxStart
    var it = regex.findIter(in: haystack)
    while let m = it.next() {
        if m.start == wantStart && m.end == wantEnd {
            return regex.expandReplacement(template: replacement, match: m)
        }
    }
    return replacement
}

private func replaceMatches(_ buffer: inout Buffer, _ matches: [FindMatch], _ pattern: String,
                            _ options: FindOptions, _ replacement: String) throws -> ReplaceOutcome {
    let regex: Regex? = options.regex ? try buildRegex(pattern, options.caseSensitive) : nil
    let ranges = matches.map { $0.range }
    let texts = matches.map { expansionFor(buffer, regex, $0, replacement) }
    let before = ranges.map { Selection(anchor: $0.lowerBound, head: $0.upperBound) }
    let replacements = matches.count
    let outcome: EditOutcome
    do {
        outcome = try EditEngine.replaceRanges(&buffer, ranges: ranges, texts: texts, before: before)
    } catch let e as EditError {
        throw FindError.edit(e)
    }
    return ReplaceOutcome(outcome: outcome, replacements: replacements)
}

@discardableResult
public func replaceAll(_ buffer: inout Buffer, _ pattern: String, _ options: FindOptions = .default,
                       _ replacement: String) throws -> ReplaceOutcome {
    let matches = try findAll(buffer, pattern, options)
    return try replaceMatches(&buffer, matches, pattern, options, replacement)
}

@discardableResult
public func replaceNext(_ buffer: inout Buffer, _ pattern: String, _ options: FindOptions = .default,
                        _ replacement: String, fromChar: Int, wrap: Bool) throws -> ReplaceOutcome? {
    guard let found = try findNext(buffer, pattern, options, fromChar: fromChar, wrap: wrap) else { return nil }
    return try replaceMatches(&buffer, [found], pattern, options, replacement)
}
