# KestrelSyntaxBlood

The KestrelSyntax pure byte-level scanners rewritten in Blood 0.0.24,
preserving exact Swift behavior (byte offsets, pair/depth arrays, indent
strings, highlight spans):

- `brackets.blood` — lexical bracket scanner for every supported language
  (Rust/Swift/Python/TypeScript/TSX/Java/C/C++/Blood): strings, chars,
  comments (nested Rust block comments), template literals with
  interpolation, TS regex literals, raw strings, Java text blocks.
  Returns sorted pairs plus open/close event arrays.
- `indent.blood` — `suggestIndent` / `lineIndent` (newline and per-line
  indentation, Python colon/backslash/dedent rules, Java `->` and text
  blocks, tab/space level inference). The tree-sitter variant
  (`suggestIndentWithTree`) stays in Swift.
- `blood_lexer.blood` — the Blood fallback highlighter lexer producing
  `(start, end, scope)` spans with Swift `Scope` raw values.
- `ffi.blood` — stateless C ABI (`kestrel_syntax_*`) with needed-count
  output buffers, mirroring `kestrel_regex_compile` conventions.
- `syntax_tests.blood` — parity tests ported from `BracketTests`,
  `IndentTests`, and the `BloodTests` cases in `MiscTests`, plus a
  randomized garbage-invariant sweep.

Language codes follow the Swift `Language` registry order (swift 0,
blood 1, rust 2, cpp 3, c 4, python 5, typeScript 6, tsx 7, java 8).

## Build the xcframework

```sh
Packages/KestrelSyntaxBlood/build-xcframework.sh
```

It writes `Packages/KestrelEngine/BinaryTargets/KestrelSyntaxBlood.xcframework`
(macOS arm64, iOS arm64, iOS simulator arm64). Headers live in a
`KestrelSyntaxBlood/` subdirectory of each slice: SwiftPM copies
binary-target modulemaps into a shared include directory, where a bare
`module.modulemap` collides with `KestrelEngineBlood`'s.

## Test

```sh
cd Packages/KestrelSyntaxBlood && blood test
cd ../.. && swift test --package-path Packages/KestrelEngine --filter KestrelSyntaxTests
```
