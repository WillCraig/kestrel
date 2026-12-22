# Swift rewrite test ledger

Maintained per architecture doc §7.2 / §12.3. Every ported suite maps tests back to the
Rust origin in comments (`core/crates/<crate>/src/<file>.rs::<test>`). A module row stays
amber until its ported suite is green and benchmark numbers are recorded.

Status legend: **green** = ported suite green on `main`/`rewrite/swift-core`;
**amber** = partially ported or implementation in progress; **pending** = S1 stub only.

| Swift module | Rust crate | Rust tests | Swift tests ported | Status | Notes / gaps |
|---|---|---:|---:|---|---|
| KestrelBuffer | buffer | 89 | 76 | green | index/anchor/load/lib + randomized property checks ported; chunk rope uses chunk-directory COW (tree/arena ABI contract preserved; persistent B+ tree optimization tracked) |
| KestrelTheme | theme | 62 | 0 | pending | resources copied (`kestrel-*.json`) |
| KestrelText | text | 87 | 0 | pending | |
| KestrelRender | render | 10 | 0 | pending | |
| KestrelEditor | editor | 240 | 0 | pending | |
| KestrelSyntax | syntax | 124 | 0 | pending | tree-sitter vendoring not started |
| KestrelCommands | commands | 103 | 0 | pending | keymap resources copied |
| KestrelSettings | settings | 84 | 0 | pending | |
| KestrelSearch | search | 93 | 0 | pending | |
| KestrelProject | project | 79 | 0 | pending | |
| KestrelRegex | (regex subset) | — | 0 | pending | |
| KestrelVim | vim | 616 | 0 | pending | ideavimrc resource copied |
| KestrelLsp | lsp | 108 | 0 | pending | |
| KestrelRemoteProto | remote-proto | 25 | 0 | pending | |
| KestrelSSH | (russh usage) | — | 0 | pending | |
| KestrelRemote | remote | 228 | 0 | pending | |
| KestrelTasks | tasks | 144 | 0 | pending | |
| KestrelGit | git | 183 | 0 | pending | |
| KestrelTerminal | terminal | 30 | 0 | pending | |
| KestrelRemoteDaemon | remote binary | (included above) | 0 | pending | macOS-only package scaffold |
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
