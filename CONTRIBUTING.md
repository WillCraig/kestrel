# Contributing to kestrel-core

Most work here is done by parallel coding agents. These rules keep 50 of them from colliding.

## The rules

1. **Issue first.** Every change starts from a GitHub issue. No issue, no PR.
2. **One issue per branch.** Create the branch from the issue:
   ```sh
   gh issue develop <N> --name <N>-short-slug --base main --checkout
   ```
3. **`Closes #N` in the PR body** so the issue closes on merge.
4. **Stay in your lane.** Touch only the crate(s) and files the issue names. If you must change a
   shared type in another crate, keep it additive and say so in the PR.
5. **Small PRs.** Aim for under ~500 changed lines. Split if bigger.
6. **Tests required.** Every PR adds or updates tests that prove the behaviour.
7. **Benchmarks for perf-sensitive code.** Anything on the edit, layout, render, search or parse path
   adds or updates a criterion bench in `crates/bench` and reports before/after numbers in the PR.
8. **No Zed code.** Zed is GPL/AGPL; Kestrel is MIT. Read LICENSING.md. Ideas yes, code no.
9. **Permissive dependencies only.** MIT/Apache/BSD/ISC/Zlib. Justify every new dependency in the PR.
10. **Fuzz untrusted input.** Any parser of external bytes (LSP, remote protocol, terminal output, files) gets a cargo-fuzz target in fuzz/.
11. **Document it.** rustdoc on every public item; update ARCHITECTURE.md when a design or contract changes.
12. **Respect blockers.** If an issue says "Blocked by #N", don't start until #N is merged.

## Before pushing

```sh
cargo fmt --all
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
cargo test -p kestrel-bench --benches   # bench smoke
```

CI runs the same on ubuntu-latest and macos-latest (GitHub-hosted runners only).

## Labels

- `area:<crate>` — which crate the work lives in
- `wave:1|2|3` — wave 1 has no blockers and can start now
- `risk:1|2|3|5` — 1 trivial, 2 contained, 3 behaviour change, 5 could break or hard to undo
- `effort:S|M|L`
