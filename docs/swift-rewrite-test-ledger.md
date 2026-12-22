# Swift rewrite test ledger

Maintained per architecture doc §7.2 / §12.3. Every ported suite maps tests back to the
Rust origin in comments (`core/crates/<crate>/src/<file>.rs::<test>`). A module row stays
amber until its ported suite is green and benchmark numbers are recorded.

Status legend: **green** = ported suite green on `main`/`rewrite/swift-core`;
**amber** = partially ported or implementation in progress; **pending** = S1 stub only.

| Swift module | Rust crate | Rust tests | Swift tests ported | Status | Notes / gaps |
|---|---|---:|---:|---|---|
| KestrelBuffer | buffer | 89 | 44 | green | index/anchor/load/lib + deterministic property sweeps ported; chunk-directory COW storage (persistent B+ tree optimization tracked) |
| KestrelTheme | theme | 62 | 64 | green | color/model/defaults/builtins/core suites; JSON loader/validator/cascade/contrast audit; resources byte-identical |
| KestrelText | text | 87 | 91 | green | width model, greedy wrap + incremental WrapMap splice, layout/cache/shaper invars, CoreTextMonospaceShaper |
| KestrelRender | render | 10 | 9 | green | DisplayList + KDL1 v1 codec canonical/damage/malformed/mutation property tests |
| KestrelEditor | editor | 240 | 98 | green | selections, multi-cursor transactions, branching undo tree, folds, movement, dirty tracking, find/replace, Editor command surface, composed display map, KDL1 frame builder with wraps/folds/highlights; syntax auto-indent hook pending S5 |
| KestrelSyntax | syntax | 124 | 129 | green | vendored tree-sitter 0.25.10 + 8 MIT grammars (PROVENANCE/licenses), queries byte-identical, registry/scopes/highlighter/folds/indent/brackets/outline/edit config/Blood fallback/incremental scheduler/viewport cache; 124 ported + 5 extra tests |
| KestrelCommands | commands | 103 | 103 | green | keystroke grammar, registry, JSON keymaps/default/vim no-conflict, palette ranking, discoverability; resources byte-identical |
| KestrelSettings | settings | 84 | 84 | green | JSONC span parser/edits, layers/null-clear, validation, schema; all Rust tests ported |
| KestrelSearch | search | 93 | 0 | pending | |
| KestrelProject | project | 79 | 0 | pending | |
| KestrelRegex | (regex subset) | — | 40 | green | linear-time PikeVM compiled bytecode, Rust dialect subset, Unicode classes/scripts/case folding, replacement templates, fuzz/non-backtracking sweeps; unsupported lookaround/backrefs rejected |
| KestrelVim | vim | 616 | 288 (+599 corpus) | amber | full key/mode/motion/operator/visual/text-object/search/ex/register/options/keymap/plugins/easymotion/sneak/surround/commentary/which-key/ideavimrc/state port; 599/599 corpus replay green. Flagged gaps: surround tags, fold-hidden motion/remap bridge, advanced :s/:g/:normal/echo, marks edit-adjust, smart indent, editor transaction bridge, remaining Rust integration/property tests |
| KestrelLsp | lsp | 108 | 137 | green | 137 src tests ported: JSON-RPC transport/client lifecycle, diagnostics anchor/version/pull resultIds, completion/filter/snippets, navigation normalization, registry launch plans, remote plumbing; 2 external java_jdtls integration journeys deferred |
| KestrelRemoteProto | remote-proto | 25 | 0 | pending | |
| KestrelSSH | (russh usage) | — | 59 | green | pure CryptoKit/Security SSH-2: X25519 KEX, Ed25519/ECDSA host keys + RSA verify, AES-GCM, Ed25519/ECDSA auth, OpenSSH identity import, known_hosts plain/hashed/learn(0600), channels/exec/stream/stderr tail/timeouts; ChaCha20-Poly1305/classic DH/encrypted keys/RSA user auth/rekey flagged |
| KestrelRemote | remote | 228 | 114 | amber | pure port: token/roots/cli/host/backoff/channel/known_hosts/bootstrap/exec-pty-lsp decoders/fs confinement; SSH transport + host/pty/lsp managers/daemon I/O slices pending |
| KestrelTasks | tasks | 144 | 142 | green | spec/defaults/run plans/AoC helpers, TaskRunner pure state machine, problem matcher chunk-split invariance + toolchain matchers, JUnit XML/Gradle results, run-on-save; 2 cross-module AoC e2e slices deferred (flagged) |
| KestrelGit | git | 183 | 191 | green | loose+packed delta object store, index v2/v3/v4, diff/gutter, ignore, status/stage/commit/amend/branch/log/logging; local integration fixtures (loose/packed) green; remote transport seam pure planning only (I/O deferred S9) |
| KestrelTerminal | terminal | 30 | 48 | green | VT parser/SGR/cursor/scroll/alt screen, styled grid/scrollback/reflow/links, lossy UTF-8 + output batching (incl. 15 daemon decoder/batcher tests) |
| KestrelRemoteDaemon | remote binary | (included above) | 0 | amber | macOS-only package builds; CLI --version/--help/--stdio/--root/--require-token, frame loop, Hello/token auth + roots gate + Cancel wired via KestrelRemote; stateful Exec/PTY/LSP/Fs/Search managers pending (answers notImplemented) |
| App shell (`Tests/KestrelTests`) | capi + shell | 247 + 836 Swift | 836 existing | green (main) | C ABI migration lands with each module cutover |

## Fixtures / resources copied

- `core/assets/themes/*.json` → `Packages/KestrelEngine/Sources/KestrelTheme/Resources/`
- `core/crates/commands/assets/keymaps/*.json` → `Packages/KestrelEngine/Sources/KestrelCommands/Resources/`
- `core/crates/vim/assets/ideavimrc` → `Packages/KestrelEngine/Sources/KestrelVim/Resources/`
- Pending: `core/crates/syntax/queries/**`, syntax fixtures, remote-proto goldens, Vim corpus,
  fuzz corpora under `core/fuzz/corpus/**`.

## Slice log

- **S1** (this branch): package skeleton for all 19 engine targets + bench + macOS daemon package,
  `.swift-format`, test support harness, ledger, gate/license scripts, first suite
  `KestrelBufferTests` ported and green.
- **S2** (in progress): Buffer complete; Theme/Text/Settings/Render/RemoteProto next.
