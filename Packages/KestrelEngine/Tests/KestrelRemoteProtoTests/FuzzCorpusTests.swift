// Port of core/crates/remote-proto/tests/fuzz_corpus.rs plus a seeded mutation
// sweep over the copied corpus seeds. The untrusted-input decode boundary must
// return a result (never trap) and consumed byte counts stay in bounds.
import XCTest
import KestrelTestSupport
@testable import KestrelRemoteProto

final class FuzzCorpusTests: XCTestCase {
    private func corpusFiles(target: String) throws -> [URL] {
        let directory = TestFixtures.directory
            .appendingPathComponent("Corpus")
            .appendingPathComponent(target)
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func checkNoPanic(_ data: [UInt8]) {
        do {
            let decoded: (Request, Int)? = try decode(data)
            if let (_, used) = decoded {
                XCTAssertTrue(used >= 4 && used <= data.count)
            }
        } catch is DecodeError {
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
        do {
            let decoded: (Response, Int)? = try decode(data)
            if let (_, used) = decoded {
                XCTAssertTrue(used >= 4 && used <= data.count)
            }
        } catch is DecodeError {
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
        // Walk concatenated frames the way a streaming reader would.
        var rest = data[...]
        while !rest.isEmpty {
            do {
                let decoded: (Request, Int)? = try decode(rest)
                guard let (_, used) = decoded else { break }
                XCTAssertTrue(used >= 4 && used <= rest.count)
                guard used > 0 else { break }
                rest = rest.dropFirst(used)
            } catch {
                break
            }
        }
    }

    // Port of fuzz_corpus.rs::seed_corpus_decodes_without_panicking
    func testSeedCorpusDecodesWithoutPanicking() throws {
        var checked = 0
        for target in ["decode_request", "decode_response"] {
            for file in try corpusFiles(target: target) {
                let data = [UInt8](try Data(contentsOf: file))
                checkNoPanic(data)
                checked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 4, "seed corpus missing (\(checked) files checked)")
    }

    // Swift additional deterministic mutation sweep around the corpus seeds.
    func testSeededMutationSweepNeverPanics() throws {
        var rng = SplitMix64(seed: 0x5245_4D4F_5445_5052)
        var checked = 0
        for target in ["decode_request", "decode_response"] {
            for file in try corpusFiles(target: target) {
                let seed = [UInt8](try Data(contentsOf: file))
                for _ in 0..<32 {
                    var mutated = seed
                    let mutations = Int(rng.next() % 5)
                    for _ in 0..<mutations {
                        if mutated.isEmpty {
                            mutated.append(UInt8(truncatingIfNeeded: rng.next()))
                        } else if rng.bool() {
                            let index = Int(rng.next() % UInt64(mutated.count))
                            mutated[index] = UInt8(truncatingIfNeeded: rng.next())
                        } else {
                            // Truncate or extend with a random byte.
                            if rng.bool() {
                                mutated.removeLast()
                            } else {
                                mutated.append(UInt8(truncatingIfNeeded: rng.next()))
                            }
                        }
                    }
                    checkNoPanic(mutated)
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 128)
    }
}
