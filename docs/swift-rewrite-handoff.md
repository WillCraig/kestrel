# Swift rewrite handoff (2026-12-22)

This is the starter brief for the next execution thread. The architecture contract is
[`swift-rewrite-architecture.md`](swift-rewrite-architecture.md); per-module porting status and
flagged gaps live in [`swift-rewrite-test-ledger.md`](swift-rewrite-test-ledger.md).

## Current state on `main`

- PR [#140](https://github.com/WillCraig/kestrel/pull/140) merged the Swift engine package and all
  green module ports:
  - `Packages/KestrelEngine/` — all 19 engine library targets, test targets, `KestrelEngineBench`.
  - `Packages/KestrelRemoteDaemon/` — macOS-only `kestrel-remote` executable package.
  - `docs/swift-rewrite-test-ledger.md`, `.swift-format`, `scripts/swift-rewrite-gate.sh`,
    `scripts/swift-rewrite-bench-gate.sh`, `scripts/check-vendored-licenses.sh`.
  - `project.yml` declares the local `KestrelEngine` package; the app target still builds with the
    Rust XCFramework/C ABI (old shell) and does not import the Swift engine yet.
- Post-PR #140 progress on `rewrite/swift-core-s4` (2026-12-22):
  - **S8 complete**: stateful Swift daemon managers (`Exec` process groups/stdin/stdio/timeout/
    cancel, PTY forkpty/batching/backpressure/resize/close, LSP pipes/graceful close, `DaemonFs`
    v1 read/write/list/stat + v2 copy/rename/createDir/remove symlink/readonly guards, polling
    watch with lexical path translation, Search via `KestrelSearch`) wired into `kestrel-remote`
    with token/roots/capability/protocol gates and bounded EOF shutdown. `KestrelSSH` integrated
    into `KestrelRemote` (`SshClientConnection`, `DaemonChannel` framed I/O with deadlines and
    16 KiB stderr diagnostics, bootstrap upload/version pairing/roots/auth token, host-key
    verifier bridge with 120 s fail-closed prompt, backoff retry loop). 34 new XCTests in
    `KestrelRemoteTests`; 4 binary stdio integration tests in `KestrelRemoteDaemonTests`.
  - **S4 partial (bridge migrations)**: app target links local `KestrelBuffer`, `KestrelProject`,
    `KestrelEditor`, `KestrelSyntax`, `KestrelTheme`, `KestrelTasks`, `KestrelVim`,
    `KestrelRemoteProto`, `KestrelRemote` and `KestrelSSH` products. `CoreRecoveryStore` uses
    `KestrelProject.RecoveryStore`, `CoreFindEngine` uses `KestrelEditor` find/replace,
    `CoreExternalClassifier` uses `KestrelEditor.Editor` dirty/external tracking, `CoreTaskProblems`
    uses `KestrelTasks.parseProblems`; `LocalFs(root: "/")` now serves absolute paths (recovery C
    ABI parity). **S4 shadow bridge cutover (this branch)**: `SyntaxHighlighter` runs on
    `KestrelSyntax` + `KestrelTheme`; `EditorFoldController` runs on a native
    `KestrelEditor.Editor` fold buffer with `KestrelSyntax` fold ranges; `VimBridge` runs on
    `KestrelVim.VimState` (with upstream core-parity fixes for pending-mark/typed-count status,
    jump/change lists, page counts and Insert `<C-o>` resume); `CoreTaskRunner` runs on
    `KestrelTasks.TaskRunner`; `CoreRemoteWorkspace` runs on `KestrelRemoteProto` framing/types;
    the live SSH daemon carrier runs on `KestrelSSH`/`KestrelRemote`; `KestrelCore` runs on
    `KestrelBuffer.Buffer`. Remaining shadow C-ABI oracle: `KestrelEditorHandle` (tests only)
    plus the UIKit/Metal shell cutover (native editor surface/renderer/widget chrome).
  - Verification at this handoff:
    - `swift test --package-path Packages/KestrelEngine`: **1,844 XCTest methods passed, 0
      failures** across 19 test targets, plus 599/599 Vim corpus replay cases in
      `KestrelVimTests`.
    - `swift test --package-path Packages/KestrelRemoteDaemon`: 4 binary stdio integration tests
      pass (CLI/startup errors, token gate, Exec/Fs/Search/Watch/v2/PTY/LSP, capability/protocol
      gates, roots confinement, EOF shutdown).
    - App device build: `xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel -destination
      generic/platform=iOS CODE_SIGNING_ALLOWED=NO`: exit 0 with the Swift engine products linked.
    - App simulator unit tests (after `KESTREL_CORE_SIM_ONLY=1 scripts/build-core-xcframework.sh`):
      **836 XCTests passed, 1 existing skip, 0 failures** (focused bridge suites: Vim 79,
      Syntax 28, Folds 37, Theme 34, TaskRunner/CoreTaskRunner 71, Remote workspace/client 45,
      SSH carrier 18); serial UI smoke/accessibility suite: **3/3 XCUITests passed**.
    - `scripts/check-vendored-licenses.sh`: passes.
- Environment/tooling: see architecture doc §12.1. CI is paused; local gates are authoritative
  (`shlock -f /tmp/kestrel-shell-gate.lock -p $$` for heavy runs). `gh` is authenticated as
  `WillCraig`. Never commit generated `Kestrel.xcodeproj` / `Info.plist`.

## Landed modules (green suites unless flagged in ledger)

`KestrelBuffer`, `KestrelTheme`, `KestrelSettings`, `KestrelText`, `KestrelRender`,
`KestrelCommands`, `KestrelProject` (37 tests), `KestrelSearch` (65 tests), `KestrelRegex`,
`KestrelEditor` (107 tests), `KestrelSyntax` (129 tests incl. vendored tree-sitter 0.25.10 + 8 MIT
grammars, byte-identical queries/fixtures), `KestrelVim` (288 tests + 599 corpus cases),
`KestrelLsp` (137 tests), `KestrelRemoteProto` (30 tests + 36 golden fixtures + corpus),
`KestrelSSH` (59 tests, pure CryptoKit X25519/AES-GCM/Ed25519/ECDSA + known_hosts/channels),
`KestrelRemote` pure core (114 tests), `KestrelTasks` (142 tests), `KestrelGit` (191 tests incl.
loose/packed fixtures), `KestrelTerminal` (48 tests), `KestrelRemoteDaemon` CLI/stateless stdio
surface. App shell (`Sources/Kestrel`, `Tests/KestrelTests`, `KestrelUITests`) is unchanged and
still C-ABI-backed.

## Remaining work, in recommended order

### 1. S4 — native Metal editor surface + UIKit shell cutover (largest remaining slice)

Architecture §6 / §6.7. Partially started: recovery/find/external-classifier/problems bridges
now run on Swift engine modules and the app links `KestrelProject`/`KestrelEditor`/`KestrelTasks`
(see Current state). Remaining:

- New `MetalEditorView` (`UIView` + `CAMetalLayer`) backed directly by `KestrelEditor.Editor`;
  implement `UITextInput`/`UIKeyInput`/`UITextInputTraits` over the cached UTF-16↔char bridge,
  `MarkedTextState`, hardware keymap via `KestrelCommands`, touch/pointer planners, selection
  handles, Pencil hover, accessibility (`UIAccessibilityReadingContent`, rotors, announcer),
  large-file banner/policy.
- New Metal renderer (`KestrelRender` frame primitives → vertices; precompiled `.metal` shaders;
  triple-buffered ring; retained backing texture + row/scroll damage; glyph atlas keyed by
  `(CTFont, CGGlyph, scale)`; `CADisplayLink` in `.common` modes with 60/120 Hz frame range and
  dirty-frame pause; no per-frame allocations, no SwiftUI in surface).
- Move editor-adjacent chrome to UIKit (window/scene host, sidebar, toolbar, inspector, find bar,
  run panel, source-control panel, remote panels, palette, status bar); preserve accessibility
  identifiers, toolbar tiers, sheets/alerts, multi-window/Split View/Slide Over/external display/
  drag-drop/scene restoration behavior and existing `SceneLogicTests`/`EditorToolbarPolicyTests`.
- Delete the shadow C-ABI oracles slice by slice as each Swift engine module is adopted:
  `SyntaxHighlighter`'s `KestrelEditorHandle`, `EditorFoldController`'s handle,
  `CoreFindEngine`'s cached handle, `CoreExternalClassifier` replay, `VimBridge` standalone handle +
  full-text snapshot/diff loop, `CoreRecoveryStore`, `CoreRemoteWorkspace`, `CoreTaskRunner`,
  `CoreTaskProblems`. Keep existing app tests green and port C-ABI tests to the Swift API with the
  same assertions.
- Link the needed `KestrelEngine` package products in `project.yml` for the app target, add Metal
  shader sources to the target, run `xcodegen generate`; preserve `Sources/Kestrel/Info.plist`
  generation and fixture-copy post-build script.
- Preserve persisted keys/settings migration (`kestrel.editorSettings.v1`, `kestrel.vim.enabled`,
  vimrc bookmarks, recents, scene restoration, scratchpad session) and shell limits listed in
  architecture §6.7/§7.3.

### 2. S8 remaining — SSH gaps and wire/daemon integration polish

- Stateful daemon managers, `kestrel-remote` wiring, token/roots/capability/protocol gates and
  `KestrelSSH` client transport/bootstrap/`DaemonChannel` integration are complete (see above).
  Remaining S8 gaps:
  - SSH algorithm coverage if needed by the shell: ChaCha20-Poly1305 / classic DH group KEX,
    encrypted OpenSSH private keys (bcrypt_pbkdf/CBC), RSA user auth (RSA host verify already
    supported), rekeying, keepalives. Keep algorithm set narrow and security tests/golden vectors
    green.
  - Real-sshd / in-process fake-server end-to-end journeys beyond the scripted session/channel
    fakes now covering transport/bootstrap/channel/daemon paths; daemon watch currently polls a
    25 ms snapshot diff instead of FSEvents.

### 3. S9 remaining — git remote transport + shell parity

- Complete git fetch/pull/push over the Swift SSH and HTTPS transports behind `KestrelGit`'s
  transport seam (D5 hard gate before S11), including pull symlink guard, pack build/parse, report
  parsing and transport integration fixtures. Until then shell keeps honest “unavailable” UI.
- Wire `KestrelGit` into the Source Control shell panel (currently Swift shell mirror types in
  `Sources/Kestrel/SourceControl/`); port remaining shell tests/fixtures to `KestrelGit`.
- Terminal shell integration and remaining scratchpad/scenes/accessibility UI parity; migrate
  shell find/project search (`Sources/Kestrel/Search`, `Bridge/CoreFindEngine`) onto
  `KestrelEditor` find + `KestrelSearch`/`KestrelRegex`; remove stopgap limits only deliberately
  with migrated tests.

### 4. Gaps within landed modules (see ledger for details)

- `KestrelVim`: surround tags, fold-hidden motion stepping/remap bridge to `KestrelEditor`, full
  advanced `:s`/`:g`/`:normal`/`:echo` semantics, marks adjusted through edits, per-language smart
  indent, editor transaction/undo-tree bridge, `VimKeyPlanner` shell routing, remaining Rust
  integration/property tests. Vim search currently translates to Foundation regex instead of
  `KestrelRegex` — switch for dialect parity.
- `KestrelRemote`/daemon: host-key prompt integration, wire/daemon e2e tests, managers/watch.
- `KestrelGit`: remote transport I/O; non-UTF-8 worktree paths/gitlinks; histogram diff parity
  where ambiguous hunk attribution matters.
- `KestrelProject`/`KestrelSearch`/`KestrelEditor`: remaining Rust corpus edge/property tests
  (`Project` 37/79, `Search` 65/93, `Editor` 107/240 — much of remaining editor count is
  fold/dirty/view integration/property tests; port before Rust removal). `Buffer` still uses a
  chunk-directory COW rope; profile against Rust budgets and consider persistent B+ tree/arena
  optimization if needed.
- `KestrelBuffer`/`KestrelText`/`KestrelEditor`: run full benchmark matrix against Rust baselines
  on the same machine; add more workloads to `KestrelEngineBench` and gate scripts; device
  measurements on iPad Air 4 (60 Hz) remain required.
- `KestrelSyntax`: two inverted-range Rust assertions adapted (Swift `Range` cannot be reversed);
  keep `check-vendored-licenses.sh` passing if touching `CTreeSitter`.
- Test-target fixture `exclude`/resources warnings are harmless but can be tidied in
  `Package.swift` (note: `KestrelVimTests` already declares `Fixtures` as a resource).

### 5. S10 — benchmark report + Swift 6 hardening

- Produce Rust vs Swift benchmark report with raw numbers across the workload matrix (§8),
  frame times, memory, startup, 100k-line device run; flag regressions honestly.
- Flip engine/daemon package targets from Swift 5 language mode to Swift 6 strict concurrency
  (D6) and fix warnings/errors; keep tests/benches green.

### 6. S11 — Rust removal proposal (separate PR, requires Will's explicit approval)

- Only after S4–S10 green and git transport landed: delete `core/`, `Frameworks/KestrelCore.xcframework`,
  C ABI bridge files (`Sources/Kestrel/Bridge/*`), build scripts, update `project.yml`,
  README/CONTRIBUTING/LICENSING, regenerate Xcode project, run full local gate (units + serial UI
  smoke + strict accessibility audit on iPad simulator).

## Starting checklist for next thread

1. Read `docs/swift-rewrite-architecture.md` and `docs/swift-rewrite-test-ledger.md`.
2. `git status --porcelain` clean on `main`; create integration branch from `main` (e.g.
   `rewrite/swift-core-s4`) and push immediately.
3. Verify toolchain and disk (architecture §12.1; clean own scratch dirs under
   `/private/var/folders/r3/tcm7plvn161fhf4fxqysqyjc0000gq/T/opencode/`).
4. Run the fast package gate first:
   `swift test --package-path Packages/KestrelEngine`
   (uses warnings-as-errors on engine sources; full run takes ~2 min).
5. Prefer subagents/delegates for independent slices; keep disjoint paths, tests first, commit +
   push early/often, PR into `main` when app builds and package/app tests pass. Use the local
   app gate under `shlock` (build simulator core slice first if running simulator tests).
6. Do not settle/archive/hide T3 threads except by Will's explicit instruction. End reports with
   the required hygiene line (`branch | commit | pushed | PR | worktree path + safe-to-remove`).
