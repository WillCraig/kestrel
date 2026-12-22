// Port of core/crates/vim/src/sneak.rs and easymotion.rs.
import Foundation

public func sneakTarget(_ text: String, _ cursorIn: Int, _ needle: String,
                        _ backward: Bool, _ count: Int) -> Int? {
    let chars = toChars(text)
    let pat = toChars(needle)
    if pat.isEmpty || count == 0 || chars.isEmpty { return nil }
    let cursor = min(max(0, cursorIn), chars.count)
    var found = 0
    if backward {
        var start = max(0, cursor - 1)
        while true {
            if start + pat.count <= chars.count && Array(chars[start..<(start + pat.count)]) == pat {
                found += 1
                if found == count { return start }
            }
            if start == 0 { return nil }
            start -= 1
        }
    } else {
        var start = cursor + 1
        while start + pat.count <= chars.count {
            if Array(chars[start..<(start + pat.count)]) == pat {
                found += 1
                if found == count { return start }
            }
            start += 1
        }
        return nil
    }
}

public enum EasymotionKind: Equatable, Sendable {
    case twoChar
    case oneChar

    public init?(code: Int) {
        switch code {
        case 0: self = .twoChar
        case 1: self = .oneChar
        default: return nil
        }
    }

    public var code: Int { self == .twoChar ? 0 : 1 }
}

public enum EasymotionBegin: Equatable, Sendable {
    case pending, jumped, noMatch
}

public struct EasymotionCandidate: Equatable, Sendable {
    public var offset: Int
    public var label: String
    public init(offset: Int, label: String) {
        self.offset = offset
        self.label = label
    }
}

public let EASYMOTION_LABEL_KEYS = "asdfghjkl;qwertyuiopzxcvbnm"
public let EASYMOTION_MAX_CANDIDATES = EASYMOTION_LABEL_KEYS.count * EASYMOTION_LABEL_KEYS.count

public func easymotionValidTarget(_ kind: EasymotionKind, _ target: String) -> Bool {
    let n = target.unicodeScalars.count
    switch kind {
    case .twoChar: return n == 2
    case .oneChar: return n == 1
    }
}

func assignEasymotionLabels(_ n: Int) -> [String] {
    let pool = Array(EASYMOTION_LABEL_KEYS)
    let p = pool.count
    return (0..<n).map { i in
        if n <= p {
            return String(pool[i])
        }
        return String(pool[i / p]) + String(pool[i % p])
    }
}

public func easymotionCandidates(_ text: String, _ cursorIn: Int, _ target: String,
                                 _ kind: EasymotionKind) -> [EasymotionCandidate] {
    if !easymotionValidTarget(kind, target) { return [] }
    let pat = toChars(target)
    let chars = toChars(text)
    let cursor = min(max(0, cursorIn), chars.count)
    var offsets: [Int] = []
    var start = cursor + 1
    while start + pat.count <= chars.count && offsets.count < EASYMOTION_MAX_CANDIDATES {
        if Array(chars[start..<(start + pat.count)]) == pat {
            offsets.append(start)
        }
        start += 1
    }
    let labels = assignEasymotionLabels(offsets.count)
    return zip(labels, offsets).map { EasymotionCandidate(offset: $0.1, label: $0.0) }
}
