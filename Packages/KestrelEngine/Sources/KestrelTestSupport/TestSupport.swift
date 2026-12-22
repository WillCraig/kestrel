// KestrelTestSupport — deterministic property/fuzz harness shared by engine tests.
import Foundation

/// Deterministic SplitMix64 generator (replaces Rust tear-pbt RNG in ported property tests).
public struct SplitMix64: RandomNumberGenerator, Sendable {
    public var state: UInt64
    public init(seed: UInt64 = 0x9E3779B97F4A7C15) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    public mutating func nextInt(upperBound: Int) -> Int {
        guard upperBound > 0 else { return 0 }
        return Int(next() % UInt64(upperBound))
    }
    public mutating func bool() -> Bool { next() & 1 == 1 }
}

/// Minimal deterministic property runner with optional shrinking by dropping input suffix.
public struct PropertyHarness {
    public let seed: UInt64
    public let runs: Int
    public init(seed: UInt64 = 0x5EED, runs: Int = 128) {
        self.seed = seed
        self.runs = runs
    }

    public func check<T>(_ gen: (inout SplitMix64) -> T,
                         _ property: (T) throws -> Void) rethrows {
        var rng = SplitMix64(seed: seed)
        for iteration in 0..<runs {
            let value = gen(&rng)
            do {
                try property(value)
            } catch {
                throw PropertyFailure(iteration: iteration, seed: seed, underlying: error)
            }
        }
    }
}

public struct PropertyFailure: Error, CustomStringConvertible {
    public let iteration: Int
    public let seed: UInt64
    public let underlying: Error
    public var description: String { "property failed at iteration \(iteration) (seed \(seed)): \(underlying)" }
}

/// A shared fatal test error for unimplemented stubs (never merged as a pass).
public struct NotImplemented: Error, CustomStringConvertible {
    public let feature: String
    public init(_ feature: String) { self.feature = feature }
    public var description: String { "NotImplemented: \(feature)" }
}

/// Loads a fixture from a package test bundle resource by relative path.
public enum FixtureSupport {
    public static func url(_ path: String, in bundle: Bundle) -> URL? {
        let ns = path as NSString
        let dir = ns.deletingLastPathComponent
        let name = ns.lastPathComponent
        return bundle.url(forResource: name, withExtension: nil, subdirectory: dir.isEmpty ? nil : dir)
    }
}
