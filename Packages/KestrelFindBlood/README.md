# KestrelFindBlood

Blood port of the literal branch of `KestrelEditor.Find`
(`Packages/KestrelEngine/Sources/KestrelEditor/Find.swift`): stateless C-ABI
literal search over UTF-8 bytes returning scalar (char) match ranges.

## Contract

`kestrel_find_literal(haystack, needle, options, start_scalar, prev_scalar,
out_ranges) -> needed_count`

- Options bits: `1` case-insensitive, `2` whole-word, `4` `prev_scalar`
  valid (the scalar just before the haystack, for whole-word checks when
  the caller sliced a larger buffer).
- Returns the needed number of matches and fills flat
  `(start, end)` scalar-offset pairs into `out_ranges` (what fits), like
  `kestrel_regex_compile`'s two-call contract.
- Returns `-1` for invalid UTF-8, requesting the legacy Swift fallback.
  Empty needle yields zero matches (Swift throws `emptyQuery` first).

Semantics mirror the legacy matcher exactly: non-overlapping left-to-right
matches (a whole-word-rejected match still consumes its span),
case-insensitive folding by per-scalar `lowercased()` including
multi-scalar expansions (only U+0130 expands in Swift's stdlib), and
whole-word boundaries over `_` / alphabetic / numeric scalars.

ASCII haystacks and needles take a fast path built on
`std.bytes.find_byte` (SIMD memchr); other inputs decode to scalars and
run KMP. Unicode tables in `find_tables.blood` are generated from the
Swift standard library by `tools/gen_find_tables.swift` — do not edit.

## Build

`./build-xcframework.sh` builds `KestrelFindBlood.xcframework` into
`Packages/KestrelEngine/BinaryTargets/` for macOS arm64, iOS arm64 and
iOS simulator arm64. It is standalone (does not touch the combined
`KestrelEngineBlood.xcframework`).

Tests: `blood test` (hard-coded parity cases plus a randomized comparison
against a naive reference implementation of the legacy algorithm).
