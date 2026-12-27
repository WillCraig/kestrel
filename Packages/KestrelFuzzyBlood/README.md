# KestrelFuzzyBlood

The KestrelSearch fuzzy matcher rewritten in Blood 0.0.24, preserving the
exact `Fuzzy.swift` / `fuzzy.rs` scoring, smart-case rules, Unicode folding and
indices.

- `unicode.blood`, `fuzzy_tables.blood` — Unicode predicates and per-scalar
  `lowercased()` keys generated from the Swift standard library.
- `fuzzy.blood` — `fuzzy_match_bytes`, `fuzzy_score_bytes`,
  `fuzzy_batch_scores_bytes`, `fuzzy_top_k_flat`, with a specialized ASCII
  fast path, reusable DP scratch across a batch, subsequence prefilter and an
  ASCII-candidate rejection shortcut for non-ASCII queries.
- `ffi.blood` — C ABI used by `KestrelSearch`: `kestrel_fuzzy_match`,
  `kestrel_fuzzy_score`, `kestrel_fuzzy_batch_scores`, `kestrel_fuzzy_top_k`.
- `fuzzy_tests.blood` — full 1:1 port of the 22 `FuzzyTests` cases including
  the randomized optimal-alignment property test.

## Build the xcframework

The combined Blood library (regex + fuzzy) is built by:

```sh
scripts/build-kestrel-engine-blood.sh
```

It writes `Packages/KestrelEngine/BinaryTargets/KestrelEngineBlood.xcframework`.

## Test

```sh
cd Packages/KestrelFuzzyBlood && blood test
cd ../.. && swift test --package-path Packages/KestrelEngine --filter FuzzyTests
```

## Benchmark

```sh
scripts/bench-kestrel-fuzzy.sh
```

`bench/results.txt` holds the last recorded run (macOS arm64, release).
