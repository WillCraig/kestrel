# KestrelRegexBlood

The regex engine behind `KestrelRegex`, rewritten in Blood 0.0.24.

- `parser.blood` — Rust-`regex` dialect subset parser (same accepted/rejected patterns).
- `compiler.blood` — AST lowering into a flat `u64` bytecode blob: instructions,
  character classes, capture names, a required literal prefix, a first-byte set,
  and a fixed-offset atom probe used to skip candidate positions with SIMD.
- `vm.blood` — linear-time Thompson NFA / PikeVM over UTF-8 bytes with scalar
  offsets tracked alongside. Literal prefixes use `std.bytes.find_byte` (SIMD
  byte scan), literal-only patterns bypass the VM, probe offsets use
  `std.bytes.ByteSet.find_first`, and an anchored scan that runs past 256 bytes
  falls back to the single linear unanchored pass.
- `unicode.blood`, `unicode_tables.blood`, `script_tables.blood` — Unicode
  predicates, simple case folding, general categories and scripts generated
  from the Swift standard library so matching semantics match the old Swift
  engine.
- `ffi.blood` — C ABI: `kestrel_regex_compile` and `kestrel_regex_search`.
  Programs are caller-owned `u64` word buffers; there are no handles, no
  global state and no per-regex memory to free.

## Build the xcframework

The SwiftPM target `KestrelRegex` links the prebuilt
`Packages/KestrelEngine/BinaryTargets/KestrelEngineBlood.xcframework` (macOS
arm64, iOS arm64, iOS simulator arm64). Rebuild the combined regex+fuzzy xcframework with:

```sh
Packages/KestrelRegexBlood/build-xcframework.sh
```

## Test

```sh
cd Packages/KestrelRegexBlood && blood test
cd ../.. && swift test --package-path Packages/KestrelEngine --filter KestrelRegexTests
```

## Benchmark

```sh
scripts/bench-kestrel-regex.sh
```

`bench/results.txt` holds the last recorded run (macOS arm64, release). See
the repository PR for the summary table.
