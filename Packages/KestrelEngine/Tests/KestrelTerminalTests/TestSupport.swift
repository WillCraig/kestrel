import Foundation

/// Deterministic SplitMix64 PRNG for ported property tests.
struct TestRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }

    mutating func range(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + int(range.count)
    }

    mutating func bytes(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(UInt8(next() & 0xFF))
        }
        return out
    }
}

func utf8Slice(_ bytes: [UInt8], _ start: Int, _ end: Int) -> String {
    String(decoding: bytes[start..<end], as: UTF8.self)
}

func trimmedTrailingSpaces(_ text: String) -> String {
    var result = text
    while result.hasSuffix(" ") {
        result.removeLast()
    }
    return result
}
