// Bracket-pair matching and rainbow depth (issue #36).
import Foundation

/// Which bracket family a pair belongs to.
public enum BracketKind: CaseIterable, Hashable, Sendable {
    /// `( … )`
    case paren
    /// `[ … ]`
    case bracket
    /// `{ … }`
    case brace

    public static let all: [BracketKind] = [.paren, .bracket, .brace]

    public var openByte: UInt8 {
        switch self {
        case .paren: return UInt8(ascii: "(")
        case .bracket: return UInt8(ascii: "[")
        case .brace: return UInt8(ascii: "{")
        }
    }

    public var closeByte: UInt8 {
        switch self {
        case .paren: return UInt8(ascii: ")")
        case .bracket: return UInt8(ascii: "]")
        case .brace: return UInt8(ascii: "}")
        }
    }

    public static func fromOpen(_ byte: UInt8) -> BracketKind? {
        switch byte {
        case UInt8(ascii: "("): return .paren
        case UInt8(ascii: "["): return .bracket
        case UInt8(ascii: "{"): return .brace
        default: return nil
        }
    }

    public static func fromClose(_ byte: UInt8) -> BracketKind? {
        switch byte {
        case UInt8(ascii: ")"): return .paren
        case UInt8(ascii: "]"): return .bracket
        case UInt8(ascii: "}"): return .brace
        default: return nil
        }
    }

    public func matches(_ byte: UInt8) -> Bool {
        byte == openByte || byte == closeByte
    }

    public static func closeForOpen(_ byte: UInt8) -> UInt8? {
        fromOpen(byte)?.closeByte
    }
}

/// One matched bracket pair.
public struct BracketPair: Hashable, Sendable {
    public var openByte: Int
    public var closeByte: Int
    public var kind: BracketKind
    public var depth: UInt32

    public init(openByte: Int, closeByte: Int, kind: BracketKind, depth: UInt32) {
        self.openByte = openByte
        self.closeByte = closeByte
        self.kind = kind
        self.depth = depth
    }

    public var openRange: Range<Int> { openByte..<(openByte + 1) }
    public var closeRange: Range<Int> { closeByte..<(closeByte + 1) }
    public var spanLen: Int { max(0, closeByte - openByte) + 1 }

    public func contains(_ byte: Int) -> Bool {
        openByte < byte && byte < closeByte
    }

    public func isEndpoint(_ byte: Int) -> Bool {
        byte == openByte || byte == closeByte
    }
}

/// A matched-bracket index over one buffer version.
public struct BracketIndex {
    public private(set) var pairs: [BracketPair] = []
    private var byClose: [(Int, Int)] = []
    public private(set) var openEvents: [Int] = []
    public private(set) var closeEvents: [Int] = []
    private var seg: [Int] = []
    private var segBase: Int = 1

    public init() {}

    /// Builds the lexical index for `source` in `language`.
    public static func build(_ source: [UInt8], _ language: Language) -> BracketIndex {
        buildPrefix(source, language, source.count)
    }

    /// Builds the lexical index over `source[..<end]` only (clamped).
    public static func buildPrefix(_ source: [UInt8], _ language: Language, _ end: Int) -> BracketIndex {
        let clamped = max(0, min(end, source.count))
        var scanner = Scanner(source: Array(source[..<clamped]), language: language)
        let (pairs, opens, closes) = scanner.run()
        return fromParts(pairs: pairs, opens: opens, closes: closes)
    }

    /// Builds the index from a tree-sitter tree's delimiter leaves.
    public static func fromTree(_ tree: SyntaxTree, _ source: [UInt8]) -> BracketIndex {
        var events: [(Int, BracketKind, Bool)] = []
        collectDelimiters(tree.rootNode, sourceLen: source.count, out: &events)
        var stack: [(BracketKind, Int, UInt32)] = []
        var pairs: [BracketPair] = []
        var opens: [Int] = []
        var closes: [Int] = []
        opens.reserveCapacity(events.count)
        closes.reserveCapacity(events.count)
        for (byte, kind, isOpen) in events {
            if isOpen {
                let depth = UInt32(stack.count)
                stack.append((kind, byte, depth))
                opens.append(byte)
            } else {
                closes.append(byte)
                if let top = stack.last, top.0 == kind {
                    stack.removeLast()
                    pairs.append(BracketPair(openByte: top.1, closeByte: byte, kind: kind, depth: top.2))
                }
            }
        }
        return fromParts(pairs: pairs, opens: opens, closes: closes)
    }

    private static func fromParts(
        pairs input: [BracketPair],
        opens: [Int],
        closes: [Int]
    ) -> BracketIndex {
        var pairs = input
        pairs.sort { $0.openByte < $1.openByte }
        var byClose: [(Int, Int)] = pairs.enumerated().map { ($0.element.closeByte, $0.offset) }
        byClose.sort { $0.0 < $1.0 || ($0.0 == $1.0 && $0.1 < $1.1) }
        let n = pairs.count
        var base = 1
        while base < n { base <<= 1 }
        var seg = [Int](repeating: 0, count: 2 * base)
        for (i, pair) in pairs.enumerated() {
            seg[base + i] = pair.closeByte
        }
        if base >= 2 {
            for i in stride(from: base - 1, through: 1, by: -1) {
                seg[i] = max(seg[2 * i], seg[2 * i + 1])
            }
        }
        var index = BracketIndex()
        index.pairs = pairs
        index.byClose = byClose
        index.openEvents = opens
        index.closeEvents = closes
        index.seg = seg
        index.segBase = base
        return index
    }

    public var isEmpty: Bool { pairs.isEmpty }

    public func pairAt(_ byte: Int) -> BracketPair? {
        let byOpen = Self.partitionPoint(pairs) { $0.openByte <= byte }
        if byOpen > 0 && pairs[byOpen - 1].openByte == byte {
            return pairs[byOpen - 1]
        }
        var lo = 0
        var hi = byClose.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if byClose[mid].0 < byte {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo < byClose.count && byClose[lo].0 == byte {
            return pairs[byClose[lo].1]
        }
        return nil
    }

    /// The byte offset of the bracket matching the bracket at `byte`.
    public func matching(_ byte: Int) -> Int? {
        guard let pair = pairAt(byte) else { return nil }
        return byte == pair.openByte ? pair.closeByte : pair.openByte
    }

    /// Rainbow depth of the pair at `byte` (0 = outermost).
    public func rainbowDepth(_ byte: Int) -> UInt32? {
        pairAt(byte)?.depth
    }

    /// The innermost pair strictly enclosing `byte`.
    public func enclosingPair(_ byte: Int) -> BracketPair? {
        let bound = Self.partitionPoint(pairs) { $0.openByte < byte }
        if bound == 0 { return nil }
        guard let idx = rightmostWithCloseGt(bound: bound, byte: byte) else { return nil }
        return pairs.indices.contains(idx) ? pairs[idx] : nil
    }

    /// Net lexical bracket depth just before `byte`: openers before `byte`
    /// minus closers before `byte`, saturating at 0.
    public func depthBefore(_ byte: Int) -> Int {
        let opens = Self.partitionPoint(openEvents) { $0 < byte }
        let closes = Self.partitionPoint(closeEvents) { $0 < byte }
        return max(0, opens - closes)
    }

    private func rightmostWithCloseGt(bound: Int, byte: Int) -> Int? {
        let pairsLen = pairs.count
        let seg = self.seg
        let segBase = self.segBase
        func search(_ node: Int, _ lo: Int, _ hi: Int) -> Int? {
            if lo >= bound || seg[node] <= byte { return nil }
            if hi - lo == 1 {
                return lo < pairsLen ? lo : nil
            }
            let mid = (lo + hi) / 2
            if let right = search(2 * node + 1, mid, hi) { return right }
            return search(2 * node, lo, mid)
        }
        return search(1, 0, segBase)
    }

    private static func partitionPoint<T>(_ array: [T], _ predicate: (T) -> Bool) -> Int {
        var lo = 0
        var hi = array.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if predicate(array[mid]) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}

/// Collects delimiter leaves in document (preorder) order.
private func collectDelimiters(
    _ root: TSNode,
    sourceLen: Int,
    out: inout [(Int, BracketKind, Bool)]
) {
    var stack: [TSNode] = [root]
    var children: [TSNode] = []
    while let current = stack.popLast() {
        if current.isNamed {
            let kind = current.kind
            if kind.contains("comment")
                || kind.contains("char_literal")
                || (kind.contains("string") && kind != "template_string")
            {
                continue
            }
        }
        let childCount = current.childCount
        if childCount == 0 {
            if let parent = current.parent(), parent.kind == "template_substitution" {
                continue
            }
            let kind = current.kind
            let bytes = Array(kind.utf8)
            if bytes.count == 1 {
                if let bracket = BracketKind.fromOpen(bytes[0]) {
                    out.append((min(current.startByte, sourceLen), bracket, true))
                } else if let bracket = BracketKind.fromClose(bytes[0]) {
                    out.append((min(current.startByte, sourceLen), bracket, false))
                }
            }
            continue
        }
        children.removeAll(keepingCapacity: true)
        for i in 0..<childCount {
            if let child = current.child(i) {
                children.append(child)
            }
        }
        for child in children.reversed() {
            stack.append(child)
        }
    }
}

private enum Family {
    case rust
    case python
    case cStyle
}

private func familyOf(_ language: Language) -> Family {
    switch language {
    case .rust: return .rust
    case .python: return .python
    case .swift, .blood, .cpp, .c, .typeScript, .tsx, .java: return .cStyle
    }
}

private enum Frame {
    case open(kind: BracketKind, byte: Int, depth: UInt32)
    case template
    case interp
}

private struct Scanner {
    let source: [UInt8]
    let language: Language
    let family: Family
    var pos = 0
    var frames: [Frame] = []
    var pairs: [BracketPair] = []
    var opens: [Int] = []
    var closes: [Int] = []
    var prevByte: UInt8?
    var prevWord: [UInt8] = []

    init(source: [UInt8], language: Language) {
        self.source = source
        self.language = language
        self.family = familyOf(language)
    }

    func byteAt(_ offset: Int) -> UInt8? {
        let index = pos + offset
        return source.indices.contains(index) ? source[index] : nil
    }

    mutating func run() -> ([BracketPair], [Int], [Int]) {
        while pos < source.count {
            if case .template = frames.last {
                stepTemplateText()
                continue
            }
            stepCode()
        }
        return (pairs, opens, closes)
    }

    func openDepth() -> UInt32 {
        var count: UInt32 = 0
        for frame in frames {
            if case .open = frame { count += 1 }
        }
        return count
    }

    mutating func noteSignificant(_ byte: UInt8) {
        if isAsciiAlphanumeric(byte) || byte == UInt8(ascii: "_") {
            prevWord.append(byte)
        } else {
            prevWord.removeAll(keepingCapacity: true)
        }
        prevByte = byte
    }

    mutating func stepTemplateText() {
        guard let byte = byteAt(0) else {
            pos = source.count
            return
        }
        switch byte {
        case UInt8(ascii: "\\"):
            pos = min(pos + 2, source.count)
        case UInt8(ascii: "`"):
            pos += 1
            frames.removeLast()
            noteSignificant(byte)
        case UInt8(ascii: "$") where byteAt(1) == UInt8(ascii: "{"):
            pos += 2
            frames.append(.interp)
            prevWord.removeAll()
            prevByte = UInt8(ascii: "{")
        default:
            pos += 1
        }
    }

    mutating func stepCode() {
        let byte = source[pos]
        if family == .python {
            if byte == UInt8(ascii: "#") {
                skipLineComment()
                return
            }
        } else {
            if byte == UInt8(ascii: "/") && byteAt(1) == UInt8(ascii: "/") {
                skipLineComment()
                return
            }
            if byte == UInt8(ascii: "/") && byteAt(1) == UInt8(ascii: "*") {
                skipBlockComment()
                return
            }
        }

        if let end = stringTokenEnd() {
            pos = end
            let last = end > 0 ? source[end - 1] : byte
            prevWord.removeAll(keepingCapacity: true)
            prevByte = last
            return
        }

        if byte == UInt8(ascii: "`") && (language == .typeScript || language == .tsx) {
            frames.append(.template)
            pos += 1
            noteSignificant(byte)
            return
        }

        if byte == UInt8(ascii: "/")
            && (language == .typeScript || language == .tsx)
            && regexAllowed()
        {
            if let end = regexEnd() {
                pos = end
                prevWord.removeAll(keepingCapacity: true)
                prevByte = UInt8(ascii: "/")
                return
            }
        }

        if let kind = BracketKind.fromOpen(byte) {
            let depth = openDepth()
            frames.append(.open(kind: kind, byte: pos, depth: depth))
            opens.append(pos)
            pos += 1
            noteSignificant(byte)
            return
        }

        if let kind = BracketKind.fromClose(byte) {
            var closesInterp = false
            if kind == .brace, case .interp = frames.last {
                closesInterp = true
            }
            if !closesInterp {
                closes.append(pos)
            }
            pos += 1
            handleClose(kind)
            noteSignificant(byte)
            return
        }

        if isAsciiWhitespace(byte) {
            pos += 1
            return
        }
        noteSignificant(byte)
        pos += 1
    }

    mutating func handleClose(_ kind: BracketKind) {
        if kind == .brace, case .interp = frames.last {
            frames.removeLast()
            return
        }
        if let last = frames.last, case let .open(openKind, openByte, depth) = last {
            if openKind == kind {
                frames.removeLast()
                pairs.append(
                    BracketPair(openByte: openByte, closeByte: pos - 1, kind: kind, depth: depth)
                )
            }
        }
    }

    mutating func skipLineComment() {
        while pos < source.count && source[pos] != 0x0A {
            pos += 1
        }
    }

    mutating func skipBlockComment() {
        let nested = family == .rust
        pos += 2
        var depth = 1
        while pos < source.count && depth > 0 {
            let byte = source[pos]
            let next = byteAt(1)
            if nested && byte == UInt8(ascii: "/") && next == UInt8(ascii: "*") {
                depth += 1
                pos += 2
            } else if byte == UInt8(ascii: "*") && next == UInt8(ascii: "/") {
                depth -= 1
                pos += 2
            } else {
                pos += 1
            }
        }
    }

    func regexAllowed() -> Bool {
        guard let prev = prevByte else { return true }
        let allowedBefore: [UInt8] = [
            UInt8(ascii: "("), UInt8(ascii: ","), UInt8(ascii: "="), UInt8(ascii: ":"),
            UInt8(ascii: "["), UInt8(ascii: "!"), UInt8(ascii: "&"), UInt8(ascii: "|"),
            UInt8(ascii: "?"), UInt8(ascii: ";"), UInt8(ascii: "{"), UInt8(ascii: "}"),
            UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "%"),
            UInt8(ascii: "<"), UInt8(ascii: ">"), UInt8(ascii: "^"), UInt8(ascii: "~"),
        ]
        if allowedBefore.contains(prev) { return true }
        let word = String(decoding: prevWord, as: UTF8.self)
        return ["return", "typeof", "case", "delete", "void", "in", "of", "yield", "await", "new"].contains(word)
    }

    func regexEnd() -> Int? {
        var i = pos + 1
        var inClass = false
        while i < source.count {
            switch source[i] {
            case 0x0A:
                return nil
            case UInt8(ascii: "\\"):
                i += 2
            case UInt8(ascii: "["):
                inClass = true
                i += 1
            case UInt8(ascii: "]"):
                inClass = false
                i += 1
            case UInt8(ascii: "/") where !inClass:
                i += 1
                while i < source.count && (isAsciiAlphabetic(source[i]) || source[i] == UInt8(ascii: "_")) {
                    i += 1
                }
                return min(i, source.count)
            default:
                i += 1
            }
        }
        return nil
    }

    func stringTokenEnd() -> Int? {
        switch family {
        case .python:
            return pythonStringEnd()
        case .rust:
            return rustStringEnd()
        case .cStyle:
            switch language {
            case .cpp:
                return cppRawStringEnd() ?? cStyleStringEnd(chars: true)
            case .swift:
                return swiftStringEnd()
            case .java:
                return javaStringEnd()
            case .c, .blood:
                return cStyleStringEnd(chars: true)
            case .typeScript, .tsx:
                return cStyleStringEnd(chars: false)
            case .rust, .python:
                return nil
            }
        }
    }

    func quotedEnd(start: Int, quote: UInt8, multiline: Bool) -> Int {
        var i = start + 1
        while i < source.count {
            let byte = source[i]
            if byte == UInt8(ascii: "\\") {
                i += 2
            } else if byte == quote {
                return min(i + 1, source.count)
            } else if byte == 0x0A && !multiline {
                return i
            } else {
                i += 1
            }
        }
        return source.count
    }

    func charLiteralEnd(start: Int) -> Int? {
        func at(_ offset: Int) -> UInt8? {
            let index = start + offset
            return source.indices.contains(index) ? source[index] : nil
        }
        if at(1) == UInt8(ascii: "\\") {
            if at(2) == UInt8(ascii: "u") && at(3) == UInt8(ascii: "{") {
                var i = start + 4
                while i < source.count && source[i] != UInt8(ascii: "}") && source[i] != 0x0A {
                    i += 1
                }
                if at(i - start) == UInt8(ascii: "}"), at(i + 1 - start) == UInt8(ascii: "'") {
                    return i + 2
                }
                return nil
            }
            if let c = at(2), c < 0x80, c != UInt8(ascii: "'"), at(3) == UInt8(ascii: "'") {
                return start + 4
            }
            return nil
        }
        if let c = at(1), c < 0x80, c != UInt8(ascii: "'"), at(2) == UInt8(ascii: "'") {
            return start + 3
        }
        return nil
    }

    func rustStringEnd() -> Int? {
        let byte = source[pos]
        func at(_ offset: Int) -> UInt8? {
            let index = pos + offset
            return source.indices.contains(index) ? source[index] : nil
        }
        var rawStart: Int?
        if byte == UInt8(ascii: "r") {
            rawStart = pos + 1
        } else if byte == UInt8(ascii: "b") && at(1) == UInt8(ascii: "r") {
            rawStart = pos + 2
        }
        if var i = rawStart {
            var hashes = 0
            while source.indices.contains(i) && source[i] == UInt8(ascii: "#") {
                hashes += 1
                i += 1
            }
            if source.indices.contains(i) && source[i] == UInt8(ascii: "\"") {
                var j = i + 1
                while j < source.count {
                    if source[j] == UInt8(ascii: "\"") {
                        let after = Array(source[(j + 1)...].prefix(hashes))
                        if after.count == hashes && after.allSatisfy({ $0 == UInt8(ascii: "#") }) {
                            return min(j + 1 + hashes, source.count)
                        }
                    }
                    j += 1
                }
                return source.count
            }
            if hashes > 0 {
                return nil
            }
        }
        if byte == UInt8(ascii: "\"") {
            return quotedEnd(start: pos, quote: byte, multiline: false)
        }
        if byte == UInt8(ascii: "'") {
            return charLiteralEnd(start: pos)
        }
        return nil
    }

    func pythonStringEnd() -> Int? {
        var i = pos
        var prefixLen = 0
        while prefixLen < 2 {
            guard source.indices.contains(i) else { break }
            let c = source[i]
            if c == UInt8(ascii: "r") || c == UInt8(ascii: "R")
                || c == UInt8(ascii: "b") || c == UInt8(ascii: "B")
                || c == UInt8(ascii: "f") || c == UInt8(ascii: "F")
                || c == UInt8(ascii: "u") || c == UInt8(ascii: "U")
            {
                i += 1
                prefixLen += 1
            } else {
                break
            }
        }
        guard source.indices.contains(i) else { return nil }
        let quote = source[i]
        if quote != UInt8(ascii: "\"") && quote != UInt8(ascii: "'") { return nil }
        if source.indices.contains(i + 1) && source[i + 1] == quote
            && source.indices.contains(i + 2) && source[i + 2] == quote
        {
            var j = i + 3
            while j < source.count {
                if source[j] == UInt8(ascii: "\\") {
                    j += 2
                    continue
                }
                if source[j] == quote
                    && source.indices.contains(j + 1) && source[j + 1] == quote
                    && source.indices.contains(j + 2) && source[j + 2] == quote
                {
                    return min(j + 3, source.count)
                }
                j += 1
            }
            return source.count
        }
        return quotedEnd(start: i, quote: quote, multiline: false)
    }

    func cStyleStringEnd(chars: Bool) -> Int? {
        var i = pos
        if chars {
            if source.indices.contains(i) && source[i] == UInt8(ascii: "u")
                && source.indices.contains(i + 1) && source[i + 1] == UInt8(ascii: "8")
            {
                i += 2
            } else if source.indices.contains(i),
                source[i] == UInt8(ascii: "u") || source[i] == UInt8(ascii: "U")
                    || source[i] == UInt8(ascii: "L")
            {
                i += 1
            }
        }
        guard source.indices.contains(i) else { return nil }
        if source[i] == UInt8(ascii: "\"") {
            return quotedEnd(start: i, quote: UInt8(ascii: "\""), multiline: false)
        }
        if source[i] == UInt8(ascii: "'") {
            if chars {
                return charLiteralEnd(start: i)
            }
            return quotedEnd(start: i, quote: UInt8(ascii: "'"), multiline: false)
        }
        return nil
    }

    func cppRawStringEnd() -> Int? {
        var i = pos
        if source.indices.contains(i) && source[i] == UInt8(ascii: "u")
            && source.indices.contains(i + 1) && source[i + 1] == UInt8(ascii: "8")
        {
            i += 2
        } else if source.indices.contains(i),
            source[i] == UInt8(ascii: "u") || source[i] == UInt8(ascii: "U")
                || source[i] == UInt8(ascii: "L")
        {
            i += 1
        }
        guard source.indices.contains(i), source[i] == UInt8(ascii: "R"),
            source.indices.contains(i + 1), source[i + 1] == UInt8(ascii: "\"")
        else { return nil }
        var j = i + 2
        let delimStart = j
        while j < source.count
            && source[j] != UInt8(ascii: "(")
            && source[j] != 0x0A
            && source[j] != UInt8(ascii: " ")
            && source[j] != UInt8(ascii: "\"")
            && j - delimStart <= 16
        {
            j += 1
        }
        guard source.indices.contains(j), source[j] == UInt8(ascii: "(") else { return nil }
        let delim = Array(source[delimStart..<j])
        var k = j + 1
        while k < source.count {
            if source[k] == UInt8(ascii: ")") {
                let end = k + 1
                if end + delim.count < source.count || end + delim.count == source.count {
                    let slice = Array(source[end..<min(source.count, end + delim.count)])
                    if slice == delim && source.indices.contains(end + delim.count)
                        && source[end + delim.count] == UInt8(ascii: "\"")
                    {
                        return end + delim.count + 1
                    }
                }
            }
            k += 1
        }
        return source.count
    }

    func swiftStringEnd() -> Int? {
        func at(_ offset: Int) -> UInt8? {
            let index = pos + offset
            return source.indices.contains(index) ? source[index] : nil
        }
        if at(0) == UInt8(ascii: "\"") && at(1) == UInt8(ascii: "\"") && at(2) == UInt8(ascii: "\"") {
            var j = pos + 3
            while j + 2 < source.count {
                if source[j] == UInt8(ascii: "\"")
                    && source[j + 1] == UInt8(ascii: "\"")
                    && source[j + 2] == UInt8(ascii: "\"")
                {
                    return j + 3
                }
                j += 1
            }
            return source.count
        }
        if at(0) == UInt8(ascii: "#") {
            var i = pos
            var hashes = 0
            while source.indices.contains(i) && source[i] == UInt8(ascii: "#") {
                hashes += 1
                i += 1
            }
            if source.indices.contains(i) && source[i] == UInt8(ascii: "\"") {
                var j = i + 1
                while j < source.count {
                    if source[j] == UInt8(ascii: "\"") {
                        let after = Array(source[(j + 1)...].prefix(hashes))
                        if after.count == hashes && after.allSatisfy({ $0 == UInt8(ascii: "#") }) {
                            return min(j + 1 + hashes, source.count)
                        }
                    }
                    j += 1
                }
                return source.count
            }
            return nil
        }
        if at(0) == UInt8(ascii: "\"") {
            return quotedEnd(start: pos, quote: UInt8(ascii: "\""), multiline: false)
        }
        return nil
    }

    func javaStringEnd() -> Int? {
        func at(_ offset: Int) -> UInt8? {
            let index = pos + offset
            return source.indices.contains(index) ? source[index] : nil
        }
        if at(0) == UInt8(ascii: "\"") && at(1) == UInt8(ascii: "\"") && at(2) == UInt8(ascii: "\"") {
            var j = pos + 3
            while j < source.count {
                if source[j] == UInt8(ascii: "\\") {
                    j += 2
                } else if source[j] == UInt8(ascii: "\"")
                    && source.indices.contains(j + 1) && source[j + 1] == UInt8(ascii: "\"")
                    && source.indices.contains(j + 2) && source[j + 2] == UInt8(ascii: "\"")
                {
                    return min(j + 3, source.count)
                } else {
                    j += 1
                }
            }
            return source.count
        }
        return cStyleStringEnd(chars: true)
    }
}

private func isAsciiAlphanumeric(_ byte: UInt8) -> Bool {
    (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
        || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
        || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
}

private func isAsciiAlphabetic(_ byte: UInt8) -> Bool {
    (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
        || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
}

private func isAsciiWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
}
