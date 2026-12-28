// Bracket-pair matching and rainbow depth (issue #36).
// The lexical scanner lives in Blood (Packages/KestrelSyntaxBlood);
// this file keeps the Swift index types and query helpers.
import Foundation
import KestrelSyntaxBlood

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
        let code = language.syntaxBloodCode
        var counts: [Int64] = [0, 0, 0]
        var dummyPairs: [Int64] = [0]
        var dummyOpens: [Int64] = [0]
        var dummyCloses: [Int64] = [0]
        source.withUnsafeBufferPointer { src in
            counts.withUnsafeMutableBufferPointer { cnt in
                dummyPairs.withUnsafeMutableBufferPointer { dp in
                    dummyOpens.withUnsafeMutableBufferPointer { do_ in
                        dummyCloses.withUnsafeMutableBufferPointer { dc in
                            _ = kestrel_syntax_bracket_scan(
                                src.baseAddress, src.count, code, Int64(clamped),
                                dp.baseAddress, dp.count,
                                do_.baseAddress, do_.count,
                                dc.baseAddress, dc.count,
                                cnt.baseAddress, cnt.count
                            )
                        }
                    }
                }
            }
        }
        let pairCount = Int(counts[0])
        let openCount = Int(counts[1])
        let closeCount = Int(counts[2])
        var pairWords = [Int64](repeating: 0, count: pairCount * 4)
        var opens = [Int64](repeating: 0, count: openCount)
        var closes = [Int64](repeating: 0, count: closeCount)
        if pairCount > 0 || openCount > 0 || closeCount > 0 {
            source.withUnsafeBufferPointer { src in
                counts.withUnsafeMutableBufferPointer { cnt in
                    pairWords.withUnsafeMutableBufferPointer { pw in
                        opens.withUnsafeMutableBufferPointer { op in
                            closes.withUnsafeMutableBufferPointer { cl in
                                _ = kestrel_syntax_bracket_scan(
                                    src.baseAddress, src.count, code, Int64(clamped),
                                    pw.baseAddress, pw.count,
                                    op.baseAddress, op.count,
                                    cl.baseAddress, cl.count,
                                    cnt.baseAddress, cnt.count
                                )
                            }
                        }
                    }
                }
            }
        }
        var pairs: [BracketPair] = []
        pairs.reserveCapacity(pairCount)
        for i in 0..<pairCount {
            let base = i * 4
            let kind: BracketKind = pairWords[base + 2] == 0 ? .paren : (pairWords[base + 2] == 1 ? .bracket : .brace)
            pairs.append(BracketPair(
                openByte: Int(pairWords[base]),
                closeByte: Int(pairWords[base + 1]),
                kind: kind,
                depth: UInt32(clamping: pairWords[base + 3])
            ))
        }
        return fromParts(pairs: pairs, opens: opens.map { Int($0) }, closes: closes.map { Int($0) })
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

extension Language {
    /// Code for the Blood scanner FFI, matching the Swift registry order.
    var syntaxBloodCode: Int64 {
        switch self {
        case .swift: return 0
        case .blood: return 1
        case .rust: return 2
        case .cpp: return 3
        case .c: return 4
        case .python: return 5
        case .typeScript: return 6
        case .tsx: return 7
        case .java: return 8
        }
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

