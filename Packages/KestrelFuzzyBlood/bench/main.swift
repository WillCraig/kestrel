import Foundation
import OldFuzzy
import KestrelSearch

func measure(_ name: String, iterations: Int, _ body: () -> Int) {
    for _ in 0..<3 { _ = body() }
    var best = Double.infinity
    var total = 0.0
    var checksum = 0
    for _ in 0..<iterations {
        let clock = ContinuousClock()
        let elapsed = clock.measure { checksum &+= body() }
        let ns = Double(elapsed.components.seconds) * 1e9 + Double(elapsed.components.attoseconds) / 1e9
        best = min(best, ns)
        total += ns
    }
    let mean = total / Double(iterations)
    print("\(name)\tmean=\(String(format: "%.1f", mean)) ns\tbest=\(String(format: "%.1f", best)) ns\tchecksum=\(checksum)")
}

let paths = (0..<100_000).map { "src/module_\($0)/file_\($0).rs" }
let mixed = paths.enumerated().map { i, p in i % 10 == 0 ? "src/módulo_\(i)/fïle_\(i).rs" : p }
let noMatch = paths

measure("old batch_scores_mrs_100k", iterations: 5) {
    let s = OldFuzzy.fuzzyBatchScores("mrs", paths)
    var c = 0
    for v in s { c += Int(v ?? Int32(0)) }
    return c
}
measure("new batch_scores_mrs_100k", iterations: 5) {
    let s = KestrelSearch.fuzzyBatchScores("mrs", paths)
    var c = 0
    for v in s { c += Int(v ?? Int32(0)) }
    return c
}
measure("old batch_scores_nomatch_100k", iterations: 5) {
    let s = OldFuzzy.fuzzyBatchScores("zzqz", paths)
    var c = 0
    for v in s where v == nil { c += 1 }
    return c
}
measure("new batch_scores_nomatch_100k", iterations: 5) {
    let s = KestrelSearch.fuzzyBatchScores("zzqz", paths)
    var c = 0
    for v in s where v == nil { c += 1 }
    return c
}
measure("old batch_scores_unicode_100k", iterations: 3) {
    let s = OldFuzzy.fuzzyBatchScores("mód", mixed)
    var c = 0
    for v in s { c += Int(v ?? Int32(0)) }
    return c
}
measure("new batch_scores_unicode_100k", iterations: 3) {
    let s = KestrelSearch.fuzzyBatchScores("mód", mixed)
    var c = 0
    for v in s { c += Int(v ?? Int32(0)) }
    return c
}
measure("old topk_mrs_100k", iterations: 3) {
    let h = OldFuzzy.fuzzyTopK("mrs", paths, 10)
    var c = 0
    for v in h { c += Int(v.score) }
    return c
}
measure("new topk_mrs_100k", iterations: 3) {
    let h = KestrelSearch.fuzzyTopK("mrs", paths, 10)
    var c = 0
    for v in h { c += Int(v.score) }
    return c
}
let sample = ["src/module_12345/file_12345.rs", "src/main.rs", "README.md", "src/models.rs"]
measure("old single_match_4k", iterations: 50) {
    var sum = 0
    for i in 0..<1000 { sum += Int(OldFuzzy.fuzzyMatch("mrs", sample[i % sample.count])?.score ?? 0) }
    return sum
}
measure("new single_match_4k", iterations: 50) {
    var sum = 0
    for i in 0..<1000 { sum += Int(KestrelSearch.fuzzyMatch("mrs", sample[i % sample.count])?.score ?? 0) }
    return sum
}
let longCandidate = String(repeating: "a", count: 500) + "src/main.rs"
measure("old long_match", iterations: 200) { Int(OldFuzzy.fuzzyMatch("mrs", longCandidate)?.score ?? 0) }
measure("new long_match", iterations: 200) { Int(KestrelSearch.fuzzyMatch("mrs", longCandidate)?.score ?? 0) }
let unicodeLong = "src/模块_é/" + String(repeating: "a", count: 100) + "main.rs"
measure("old unicode_long_match", iterations: 200) { Int(OldFuzzy.fuzzyMatch("mrs", unicodeLong)?.score ?? 0) }
measure("new unicode_long_match", iterations: 200) { Int(KestrelSearch.fuzzyMatch("mrs", unicodeLong)?.score ?? 0) }
print("paths=\(paths.count) mixed=\(mixed.count)")
