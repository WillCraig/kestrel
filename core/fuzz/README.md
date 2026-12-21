# Fuzzing

cargo-fuzz (libFuzzer) targets for every Kestrel parser of untrusted input,
buffer and editor operations, protocol codecs, and other hostile-input
surfaces, per the testing strategy in ARCHITECTURE.md and rule 10 in
CONTRIBUTING.md.

This crate is deliberately **excluded from the workspace** (see the empty
`[workspace]` table in `Cargo.toml`): fuzz targets need a nightly compiler
and sanitizer flags, and must not slow down or break the normal
`cargo test --workspace` / clippy CI. Each target is an independent `[[bin]]`
in `fuzz/fuzz_targets/` (with `keymap_json` living in `fuzz/targets/`), so
new targets can be added without touching existing ones. A seed corpus for a
target may live in `fuzz/corpus/<target>/`; 29 of the 53 targets currently
have checked-in seed directories. A missing corpus directory is fine —
libFuzzer starts from generated input and each target derives its structured
input from the raw bytes.

## Targets

All 53 targets live at `fuzz/fuzz_targets/<target>.rs` except `keymap_json`,
whose source is `fuzz/targets/keymap_json.rs`. Each target's input format and
invariants are documented at the top of its source file. Targets decode the
raw bytes themselves (no `arbitrary` derive required by the harness), keeping
this crate's dependency surface to `libfuzzer-sys` plus the crates under test
(and `serde` / `arbitrary` where a target uses them).

| Target | Surface |
|---|---|
| `buffer_index` | `kestrel-buffer` offset conversions and anchors (`Buffer`) |
| `capi_editor_vim` | Editor-side Vim C ABI and bridge reseed path (`kestrel_editor_vim_*`) |
| `capi_insert` | C ABI untrusted-input boundary (`capi_insert` validation and out-strings) |
| `capi_remote` | Remote-workspace C ABI frame bridge (`kestrel_remote_workspace_*` / `kestrel_remote_*`) |
| `capi_vim` | Vim C ABI exports (`kestrel_vim_*`), config load, feed/reseed and setters |
| `decode_frame` | `kestrel-render` display-list decoder |
| `decode_request` | `kestrel-remote-proto::decode` request frames and concatenated streams |
| `decode_response` | `kestrel-remote-proto::decode` response frames and concatenated streams |
| `diff_lines` | `kestrel-git::diff` line-diff engine |
| `editor_edits` | `kestrel-editor` multi-cursor edit transactions and inverse/reapply |
| `finder` | Incremental file-finder index over arbitrary query/path lists |
| `find_query` | `kestrel-editor` find/replace engine (literal and regex patterns) |
| `frame_pipeline` | Editor viewport/frame pipeline: frame, encode, decode |
| `frame_stream` | `kestrel-remote::client::FrameStream` daemon frame decoder |
| `fuzzy_match` | `kestrel-search::fuzzy` matcher, scoring and top-k |
| `host_info` | Remote-host output parsers (`uname`, version, `$HOME`) and shell quoting |
| `jsonc_parse` | `kestrel-settings::jsonc` settings file parser |
| `junit_xml` | `kestrel-tasks::test_results` JUnit XML and Gradle console parsers |
| `keystroke_parse` | `kestrel-commands` keystroke parsing and `kestrel-vim` mode transitions |
| `keymap_json` | `kestrel-commands` keymap JSON loading, predicates, sequences and dispatch (`fuzz/targets/keymap_json.rs`) |
| `load` | `kestrel-buffer::Buffer::load` streaming loader and save path |
| `lsp_decode` | `kestrel-lsp::decode_message` LSP `Content-Length` framing decoder |
| `lsp_framing` | LSP streaming `FrameDecoder` fed in odd-sized chunks |
| `lsp_remote_mapping` | Remote-LSP URI mapping and outbound UTF-8 chunk encoder |
| `motion` | `kestrel-vim` motions and motion key parser |
| `movement` | `kestrel-editor::movement` cursor movements and grapheme boundaries |
| `parse_hex` | `kestrel-theme` hex color parsing/formatting (`parse_hex`, `Rgba`) |
| `parse_tasks_file` | `kestrel-tasks::spec` tasks file parser and variable expander |
| `problem_match` | `kestrel-tasks::problems` problem matchers and ANSI stripping |
| `project_search` | `kestrel-search::project` search, collect and replace preview |
| `pty_output` | `kestrel-remote::pty` lossy UTF-8 decoder, output batcher and size validation |
| `remote_decode` | `kestrel-remote-proto::decode` wire frames plus `kestrel-remote::handle` |
| `remote_output_decode` | `kestrel-remote::exec` incremental lossy UTF-8 output decoder |
| `replace_preview` | `kestrel-search::project` replace-preview builder with hostile match ranges |
| `rope_edits` | `kestrel-buffer::Buffer` insert/delete/replace sequences against a `Vec<char>` model |
| `settings_layers` | `kestrel-settings::SettingsStack` layered load, merge and atomic reload |
| `snippet_parse` | `kestrel-lsp::completion::snippet` parser and expander |
| `status_open` | `kestrel-git` untrusted repo open/status/branch and transport/gutter helpers |
| `syntax_blood` | Blood fallback lexer over arbitrary bytes |
| `syntax_incremental` | Incremental reparse after a fuzzed edit vs a fresh parse |
| `syntax_parse_highlight` | Rust parse and highlight spans (full input and subranges) |
| `syntax_structure` | Bracket index, indent suggestions and fold ranges |
| `task_substitute` | `kestrel-tasks` task variable substitution |
| `terminal` | `kestrel-terminal` VT parser and grid invariants |
| `terminal_output` | `kestrel-terminal::OutputBuffer` streamed scrollback invariants |
| `text_layout` | `kestrel-text::layout` monospace shaper and caret/column math |
| `theme_json` | `kestrel-theme` JSON loader, validator, serializer, resolver and contrast auditor |
| `undo_tree` | `kestrel-editor::undo` branching undo tree with small retention caps |
| `vimrc_parse` | `kestrel-vim::config` IdeaVim config loader and cursor bounds |
| `vim_state` | `kestrel-vim::state::VimState` key-sequence replay engine |
| `vim_visual` | `kestrel-vim` visual selections, ranges and operators |
| `width` | `kestrel-text` display width and column/offset mapping |
| `wrap_text` | `kestrel-text::wrap` wrapping and `WrapMap` invariants |

## Running

Requires a nightly Rust toolchain and a C++ compiler (for libFuzzer):

```sh
rustup toolchain install nightly
cargo install cargo-fuzz
sudo apt-get install clang   # Debian/Ubuntu; macOS ships clang via Xcode CLT

cargo fuzz list                              # all targets
cargo fuzz run rope_edits                    # fuzz until Ctrl-C
cargo fuzz run lsp_decode -- -max_total_time=60
cargo fuzz build remote_decode               # just build the target
```

For the 29 targets with a checked-in `corpus/<target>/`, those seeds are
replayed first on every run, so keeping them valid is part of keeping the
targets green. Other targets still run, starting from generated/mutated
input, and will create their corpus directory on first run.

## CI

`.github/workflows/fuzz.yml` is manual-dispatch-only (paused since
2026-12-17; the original weekly schedule trigger remains commented under
`on:` and can be re-enabled there) and runs on `ubuntu-latest`:

- A `prepare` job discovers every target dynamically from both
  `fuzz/fuzz_targets/*.rs` and `fuzz/targets/*.rs` (using the filename as the
  target name, so there is no list to update) and emits a JSON matrix
  grouping them into 8 shards (7 targets per shard for the current 53
  targets). A target discovered in either directory is automatically
  included.
- Each shard installs nightly + cargo-fuzz and runs its targets
  sequentially for 5 minutes each (`-max_total_time=300 -max_len=8192`),
  keeping a failure in any target from masking the rest of the shard.
- `strategy.fail-fast` is `false`, so all shards run to completion. On
  failure each shard uploads its crash artifacts from `fuzz/artifacts/` as
  `fuzz-crashes-<shard>`.

## When a crash is found

1. Reproduce it: `cargo fuzz run <target> fuzz/artifacts/<target>/crash-<hash>`
   (or minimize with `cargo fuzz tmin <target> <crash-file>`).
2. Fix the bug in the owning crate — a panic in a target is always a bug in
   the code under test, never something to mask inside the target.
3. Turn the crash input into a permanent regression test: a unit test in
   the owning crate using the (minimized) bytes, and keep the input as a
   seed in `corpus/<target>/` so future runs replay it first.
4. Mention the crash and the regression test in the PR that fixes it.
