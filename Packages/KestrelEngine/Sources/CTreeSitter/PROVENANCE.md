# Vendored tree-sitter runtime and grammars

All sources in this directory are vendored verbatim from the local Cargo
registry cache (`~/.cargo/registry/src/index.crates.io-1949cf8c6b5b557f/`) so
Kestrel builds never need the Rust toolchain or cargo cache. Every crate below
declares `license = "MIT"` in its `Cargo.toml`; tree-sitter and the grammars are
MIT-licensed permissive dependencies (see repository `LICENSING.md`).

| Component | Version | Source crate / upstream | License | Vendored files |
|---|---|---|---|---|
| tree-sitter C runtime | 0.25.10 | `tree-sitter-0.25.10`, https://github.com/tree-sitter/tree-sitter | MIT (license: `licenses/tree-sitter-LICENSE`; bundled ICU unicode tables: `licenses/tree-sitter-unicode-LICENSE`) | `include/tree_sitter/api.h`, `runtime/src/*.{c,h}` (Rust bindings and the `src/wasm` feature payload excluded; `wasm_store.c` is included with its built-in dummy stubs when `TREE_SITTER_FEATURE_WASM` is off; `lib.c` aggregate removed so each runtime `.c` is compiled directly) |
| tree-sitter-swift grammar | 0.7.4 | `tree-sitter-swift-0.7.4`, https://github.com/alex-pinkus/tree-sitter-swift (alex-pinkus, MIT) | MIT (license: `licenses/tree-sitter-swift-LICENSE`) | `grammars/swift/src/{parser.c,scanner.c,tree_sitter/*.h}` |
| tree-sitter-rust grammar | 0.24.2 | `tree-sitter-rust-0.24.2`, https://github.com/tree-sitter/tree-sitter-rust | MIT (license: `licenses/tree-sitter-rust-LICENSE`) | `grammars/rust/src/{parser.c,scanner.c,tree_sitter/*.h}` |
| tree-sitter-c grammar | 0.24.2 | `tree-sitter-c-0.24.2`, https://github.com/tree-sitter/tree-sitter-c | MIT (license: `licenses/tree-sitter-c-LICENSE`) | `grammars/c/src/{parser.c,tree_sitter/*.h}` |
| tree-sitter-cpp grammar | 0.23.4 | `tree-sitter-cpp-0.23.4`, https://github.com/tree-sitter/tree-sitter-cpp | MIT (crate declares MIT; archive ships no separate LICENSE file) | `grammars/cpp/src/{parser.c,scanner.c,tree_sitter/*.h}` |
| tree-sitter-python grammar | 0.25.0 | `tree-sitter-python-0.25.0`, https://github.com/tree-sitter/tree-sitter-python | MIT (license: `licenses/tree-sitter-python-LICENSE`) | `grammars/python/src/{parser.c,scanner.c,tree_sitter/*.h}` |
| tree-sitter-typescript grammar (TypeScript) | 0.23.2 | `tree-sitter-typescript-0.23.2`, https://github.com/tree-sitter/tree-sitter-typescript | MIT (crate declares MIT; archive ships no separate LICENSE file) | `grammars/typescript/src/{parser.c,scanner.c,tree_sitter/*.h}`, `grammars/common/scanner.h` |
| tree-sitter-typescript grammar (TSX) | 0.23.2 | `tree-sitter-typescript-0.23.2`, https://github.com/tree-sitter/tree-sitter-typescript | MIT (crate declares MIT; archive ships no separate LICENSE file) | `grammars/tsx/src/{parser.c,scanner.c,tree_sitter/*.h}` |
| tree-sitter-java grammar | 0.23.5 | `tree-sitter-java-0.23.5`, https://github.com/tree-sitter/tree-sitter-java | MIT (crate declares MIT; archive ships no separate LICENSE file) | `grammars/java/src/{parser.c,tree_sitter/*.h}` |

Grammar ABI versions: Swift/Rust/C/Python = 15, C++/Java/TypeScript/TSX = 14,
all inside the runtime's supported ABI window 13–15.

Excluded from compilation: all Rust bindings, grammar `tests/` and `fixtures/`
trees, generated `grammar.json`/`node-types.json`, and tree-sitter's
the `src/wasm` / wasmtime feature payload (built without
`TREE_SITTER_FEATURE_WASM`; `wasm_store.c` supplies the runtime dummy stubs).

The single Kestrel-authored file is `shim/kts.c` plus `include/kts.h` and
`include/module.modulemap`: a thin C shim exposing prefixed opaque handles over
the unmodified runtime API. It is original Kestrel code (MIT, same as the
repository).

Compilation: `CTreeSitter` is a SwiftPM Clang target built with `-O2`, C11,
include path `include/` and `runtime/src/`; grammars are compiled as C sources
with their own `src/` directory relative includes.
