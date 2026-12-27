# Swift rewrite handoff (2026-12-23, after #172)

Fresh starter brief for the next execution thread. Contracts and per-module status remain in
[`swift-rewrite-architecture.md`](swift-rewrite-architecture.md) and
[`swift-rewrite-test-ledger.md`](swift-rewrite-test-ledger.md); the staged UIKit map is
[`swift-rewrite-uikit-cutover-plan.md`](swift-rewrite-uikit-cutover-plan.md) (#148).

## Where the branch stands

- `main`: `710618d`, untouched.
- Integration branch `rewrite/swift-core-next`: `2250266` — clean, pushed, 162 commits ahead of `main`.
- This session merged into `rewrite/swift-core-next`:
  - **#169** Ledger completeness A — KestrelProject 78/79 Rust tests mapped (83 Swift),
    KestrelSearch 93/93 (88), KestrelTasks 144/144 (145), KestrelLsp 137/137 + both jdtls journeys
    (142). Full engine gate 2,202 at exact head.
  - **#170** S8b SSH + daemon — chacha20-poly1305, bcrypt/AES encrypted OpenSSH keys, RSA-SHA2
    userauth (`server-sig-algs`, no SHA-1), keepalives, RFC 4253 rekey, FSEvents daemon watch with
    safe CF retain/release teardown, 3 real `kestrel-remote` binary wire e2e suites. SSH 88 tests,
    daemon 7/7 (run twice in security re-review).
  - **#171** S9 Git + Source Control cutover — shell mirror Git engine deleted, `KestrelGit` is the
    single authority in `SourceControlModel`; real local / smart-HTTP / SSH fetch-pull-push over pure
    Swift transports, Keychain Basic creds, fail-closed host-key prompt bridge, off-main-actor
    progress/cancel/error; imara-diff Histogram/Myers/postprocess port, byte-path/gitlink/symlink/
    lock/checkout hardening. KestrelGit 368 tests; app 972 passed (1 existing skip), UI 3/3, device
    build green.
  - **#172** KestrelVim engine parity — `KestrelVimTests` 416 (289 base + 127 new; 350 unique Rust
    origin refs; corpus 599/599), engine 2,379 green. Closed surround tags, ex `:s`/`:g`/`:v`/
    `:normal`/`:echo`, marks edit-adjustment, fold-hidden motion bridge, per-language indent hook,
    `KestrelRegex` routing (no `NSRegularExpression` left), and added `EditorVimSession` (Editor-backed
    single-authority session; public API in PR #172 body / `Sources/KestrelVim/EditorVimSession.swift`).
- Last verified **combined** gate (on `2f15e28`, after #169–#171): engine **2,253** across 20 test
  bundles, daemon **7**, app simulator **972 passed / 1 existing skip**, serial UI **3/3** (strict
  accessibility audit), generic iOS device build, license script — all exit 0 under `shlock`.
- **#172 post-merge verification was cut short:** at `2250266` the engine package gate passed and
  simulator `KestrelTests` passed, but serial `KestrelUITests` was killed mid-run, and the generic
  device build + `scripts/check-vendored-licenses.sh` were not run. Ledger/handoff entries for #172
  are not yet written. Finish these before treating #172's post-merge gate as verified.

## In-flight work — preserve it, do not reset or drop

### 1. PR #173 — open, unreviewed, unmerged

- URL: <https://github.com/WillCraig/kestrel/pull/173>
- Branch `t3/ledger-completeness-b-buffer-editor`, head `c8685ae6d02d0f45e1d4afcb68dd70a4a4a5124b`.
- Worktree: `/Users/willy/.t3/worktrees/kestrel/t3-ff8e2071-d4079e3eb0a30de8` (clean at `c8685ae`).
- What it contains:
  - KestrelBuffer 87/89 Rust tests mapped (91 Swift tests; omitted
    `load.rs::reader_error_is_returned_not_panicked` and ignored memory benchmark
    `load.rs::load_100mb_peak_memory_bounded`).
  - KestrelEditor 240/240 `#[test]` + 2/2 `tear_pbt` properties mapped (351 Swift tests, +135),
    plus engine bugfixes exposed by parity tests (CRLF/CR/LF paste-newline handling, saturating
    removed chars, `Find` full-buffer line-anchor scan, `FoldState.setFoldlevelClearManual`,
    `shapePrefixChars` Float→Int clamp, `plannedSpan`, folded movement offsets).
  - Additive `Buffer.writeTo` and public `Editor.goalColumn` getter.
  - Cross-module AoC integration journeys in `Tests/KestrelIntegrationTests/`:
    `capi_editor_drives_like_the_shell` and `terminal_links_the_javac_line` (3 passing with smoke).
  - Author reported full engine gate **2,412 passed, 0 failed, 0 skipped** at `c8685ae`.
- **Missing on #173:**
  1. Independent code/test-parity review (the earlier `v4-pro` review was cancelled mid-way; see
     rules below — re-run with a DeepSeek flash reviewer only).
  2. Address any review findings, re-push, re-review.
  3. Merge into `rewrite/swift-core-next` (merge commit, `--delete-branch`), delete local branch.
  4. Run combined post-merge verification (engine, daemon, simulator `KestrelTests`,
     serial `KestrelUITests`, device build, licenses) and update ledger/handoff docs.
- Watch items for that review: `Find` full-buffer scan allocation/caps and CRLF `^` semantics;
  `shapePrefixChars` NaN/overflow before `Int` conversion; `writeTo` UTF-16 surrogate pair split
  across 8 KiB flush boundaries; non-weakening of prior 69 Buffer / 216 Editor tests; property
  sweep seed count reduced to 40–64 deterministic seeds; `Range` reversed-range adaptations.
- Housekeeping done: stale detached review worktree `…/T/opencode/review-pr173-c8685ae` was removed
  and pruned.

### 2. Unfinished editor-surface slice (U2/U3 completion) — **uncommitted partial work**

- Worktree: `/Users/willy/.t3/worktrees/kestrel/t3-102173e7-22e57c9d96481103`
- Branch: `t3/editor-surface-u2-u3-completion`
- HEAD: `1e40ee9` — `wip(wrap): wrap-aware live geometry, remove attach wrap guard` (pushed? verify
  `git status` / `git rev-parse HEAD` vs origin; if not pushed, push a WIP checkpoint first).
- **Uncommitted modifications left when work was stopped** (do not `git reset --hard` or drop):
  - `Sources/Kestrel/Editor/Native/NativeEditorDocument.swift` (+102)
  - `Sources/Kestrel/Editor/Render/MetalEditorView.swift` (+30 / -10 region)
  - `Sources/Kestrel/Editor/Render/SyntaxHighlighting.swift` (+246)
  - `Sources/Kestrel/Search/FindReplaceViewModel.swift` (+141)
  - Untracked `Tests/KestrelTests/EditorLiveSyntaxFindTests.swift`
- This is the in-progress "editor surface completion" brief dispatched after Wave 1:
  1. **Wrap-aware interaction geometry** — item partially/possibly landed in `1e40ee9` (removes the
     live-view wrap guard). Must verify the full requirement against the engine layout facade:
     caret/selection/firstRect/hit-testing (second visual wrap row maps to correct source column),
     `contentSize` using wrapped visual rows, scroll clamping, touch/pointer/loupe/handles,
     `UITextInput` rects and accessibility frames, gutter behavior with wrapped continuation rows,
     and alignment with `LiveEditorFrameSource` rendered rows. Add ≥12 focused wrap geometry tests
     (CJK, emoji, tabs, CRLF, folds + wrap, cross-wrap selection, hit tests, accessibility).
  2. **Direct live syntax + find wiring** — uncommitted work in `SyntaxHighlighting.swift`,
     `FindReplaceViewModel.swift`, `NativeEditorDocument.swift` + new `EditorLiveSyntaxFindTests.swift`
     is incomplete/unverified. Finish: viewport-range syntax spans computed against the document's
     current buffer (no whole-document snapshot per frame; preserve 512 KiB syntax cap, 2,000
     highlight ranges, 100,000 find cap, Blood fallback, token→`EditorFrameTheme` mapping); route
     find highlight matches through document/Editor find APIs so replace-all/undo/edit offsets are
     never stale, including UTF-16 ↔ scalar mapping on emoji/CJK/combining/CRLF. Verify
     `FindReplaceTests` (35), `KestrelCoreTests` (7), `SyntaxHighlightTests` (28 + 1),
     `UnsavedChangesTests` (12) stay green without weakening assertions.
  3. **Glyph atlas / rasterizer hardening + color emoji** — not started:
     - Replace single-page atlas `reset()` overflow behavior with multi-page atlas (bounded pages,
       LRU/frame-boundary-safe eviction; never recycle a page mid-frame while encoded vertices still
       reference it; document policy).
     - Reusable `CTFontDrawGlyphs` coverage bitmap context instead of legacy path-based
       rasterizer/per-glyph context creation; preserve pixel parity tests where applicable; no live
       `waitUntilCompleted`.
     - Color/bitmap emoji RGBA rasterization + shader/vertex color-glyph path (alpha glyphs still
       tinted by foreground); offscreen pixel readback test proving emoji color ink appears (avoid
       fragile OS-specific hex color expectations) alongside CJK fallback.
  4. **Engine damage metadata adoption** — not started: wire `EditorFrameDamage`
     (`none`/`fullRedraw`/rects) from the engine overlay/frame seam into `LiveEditorFrameSource` /
     `MetalEditorRenderer` retained damage decisions; never skip redraw after dropped/backpressured
     frames; full redraw on theme/font/fold/wrap/resize/composition structural changes.
  5. **Doc hygiene** — update stale gap comments in `LiveEditorFrameSource.swift`,
     `MetalEditorGlyphAtlas.swift`, `MetalEditorRenderer.swift`, `MetalEditorView.swift` when items
     land; keep `MetalEditorRenderTests` and `MetalEditorDirectRendererTests` green.
- Acceptance gates for this slice (worktree-local `-derivedDataPath "$PWD/DerivedData"`, all
  `xcodebuild` via `/tmp/kestrel-run-locked.sh`):
  - Focused simulator suites: `MetalEditorDirectRendererTests`, `MetalEditorLiveFrameTests`,
    `MetalEditorRenderTests`, `RenderLogicTests`, `DisplayListCodecTests`,
    `EditorGeometryAdapterTests`, `TouchSelectionTests`, `PointerSupportTests`,
    `AccessibilityTests`, `LargeFileTests`, `ThemeFontSettingsTests`, `EditorTextInputTests`,
    `FoldsTests`, `FindReplaceTests`, `SyntaxHighlightTests`, `UnsavedChangesTests`, plus new tests.
  - Full `KestrelTests`: baseline 972 passed + 1 existing skip + new tests, 0 failures.
  - Serial `KestrelUITests` 3/3; generic iOS device build; `scripts/check-vendored-licenses.sh`.
  - Open PR against `rewrite/swift-core-next`; independent review; merge; docs update.

## Remaining missing work, in recommended order

1. **Finish #172 post-merge gate + docs** (as above): serial `KestrelUITests` 3/3 at `2250266`,
   generic device build, license script; update `docs/swift-rewrite-test-ledger.md` and
   `docs/swift-rewrite-handoff.md` for #172.
2. **Review / merge #173**, re-run combined package + app gate on merged head, delete branches,
   update docs/ledger.
3. **Finish editor-surface slice (W2-C)** from its worktree, review, merge, update docs/ledger.
4. **Shell Vim + find/search/terminal cutover:**
   - Migrate shell Vim (`Sources/Kestrel/Editor/Vim/{VimBridge,VimController,VimUIState,
     VimFeedback,MetalEditorView+Vim}.swift`) onto `EditorVimSession` (new in #172) so `VimState` is
     no longer a full-text mirror; delete `VimBridge` full-text/diff loop where replaced while
     keeping `VimUITests` (79) and NUL-refusal behavior pinned. Documented #172 limits to account
     for: plain `u`/`<C-r>`/`:undo`/`:redo` route through Editor undo, but `:undo {N}` and `U` apply
     an ordinary Editor edit via internal Vim snapshots; built-in indent approximates
     `KestrelSyntax.suggestIndent` (pass provider via `setIndentProvider`); direct
     `setHiddenFoldLines` treats each range as one fold unit (nested use `setFoldRows`/`setFoldState`).
   - Migrate shell find/project search
     (`Sources/Kestrel/Search`, `Bridge/CoreFindEngine`) fully onto `KestrelEditor` find +
     `KestrelSearch`/`KestrelRegex`; remove remaining legacy mirror code when callers are replaced.
   - Terminal shell integration and remaining scratchpad/scenes/accessibility parity.
5. **UIKit chrome cutover (U4/U5):**
   - U4pane: one-owner mechanical extraction of the 4,029-line
     `Sources/Kestrel/Scenes/EditorWindowView.swift` into per-pane files while preserving hierarchy,
     identifiers, shortcuts (required before parallel U4a–U4d; never edit the monolith concurrently).
   - U4a sidebar/file browser/workspace/scratchpad; U4b tabs/toolbar/status bar/inspector/find bar/
     project search/Quick Open/command palette; U4c run panel/task picker/Source Control; U4d
     remote/settings/Vim chrome/unsaved-recovery sheets/alerts. Preserve accessibility identifiers,
     labels, 44 pt targets, toolbar policy, persisted keys (`kestrel.editorSettings.v1`,
     `kestrel.vim.enabled`, vimrc bookmarks, recents, scene restoration, scratchpad session, shell
     caps).
   - U5: replace SwiftUI `@main` (`KestrelApp.swift`) with UIKit scene lifecycle; move/merge the
     existing `KestrelAppDelegate` from `Scenes/ExternalDisplay.swift` (do not declare a second
     same-name class); add scene delegate/window controller; remove SwiftUI root / `ContentView` /
     `EditorWindowView` / `MetalEditorRepresentable` / `VimViews`; decide `@SceneStorage`
     restoration write-through vs one-time-loss approval; preserve multi-window/Split View/Slide
     Over/external display/drag-drop and `LaunchPerformanceTests` lazy-init invariants; startup/perf
     evidence on iPad Air 4 (60 Hz primary target; 120 Hz only if ProMotion hardware).
   - U6 final verification/cleanup.
6. **S10 — benchmark report + Swift 6 strict concurrency:**
   - Produce Rust vs Swift benchmark report across architecture §8 workloads (frame encode, direct
     frame/vertex, buffer/text/editor/syntax/search/Vim/tasks/git/terminal workloads, memory,
     startup) plus host `scripts/swift-rewrite-bench-gate.sh`; record raw numbers and regressions
     honestly. Device measurements on physical iPad Air 4 (60 Hz) still required — `devicectl` had
     Will's iPad unavailable earlier; do not substitute simulator numbers for device gate.
   - Flip `Packages/KestrelEngine` and `Packages/KestrelRemoteDaemon` targets from Swift 5 language
     mode to Swift 6 strict concurrency and keep package tests/benches green. App target may follow
     after S11.
7. **S11 — Rust removal: DONE 2026-12-26** (Will's direct instruction:
   "Delete rust core. Do it right now and merge to main. I don't want rust";
   supersedes the execute-after-S10 sequencing policy above).
   - Deleted `core/` (266 `.rs` files, 19 crates), `scripts/build-core-xcframework.sh`,
     and `Sources/Kestrel/Bridge/KestrelEditorHandle.swift` (the last Rust C-ABI
     importer; zero callers remained — tests had been ported off it in S4-T).
     The gitignored `Frameworks/KestrelCore.xcframework` is gone locally and
     nothing regenerates it.
   - Moved the still-used pure-Swift files out of `Bridge/` into
     `Sources/Kestrel/EngineBridge/` (CoreFindEngine, CoreRecoveryStore,
     CoreRemoteWorkspace, CoreTaskProblems, CoreTaskRunner, KestrelCore).
   - Updated `project.yml` (XCFramework dependency dropped), `.github/workflows/ci.yml`
     (Rust toolchain/cache/build steps removed), README, CONTRIBUTING, LICENSING,
     `.gitignore`, `codegraph.json`, and `scripts/check-vendored-licenses.sh`
     (Swift resources are now canonical; the byte-compare against `core/` is gone).
   - Verification: package tests, app unit tests, license check, and simulator +
     device builds run on the S11 branch before merge (see the PR). Never commit
     generated `Kestrel.xcodeproj`, `Sources/Kestrel/Info.plist`, `.build`,
     `DerivedData`, `Frameworks`.

## Known remaining module gaps / documented limits

- **KestrelBuffer**: 2 Rust tests not ported (`load.rs::reader_error_is_returned_not_panicked`;
  ignored 100 MB peak-memory benchmark `load.rs::load_100mb_peak_memory_bounded`); 87/89 mapped.
  Chunk-directory COW rope retained; profile against Rust budgets / consider persistent B+ tree or
  arena if budgets require.
- **KestrelRemote**: pure-port test mapping still shows a gap vs 228 Rust tests in ledger (149
  Swift in KestrelRemote row; review whether remaining pure-port tests are unported vs mapped
  elsewhere). Optional real-`sshd` interop beyond in-process loopback/fake server.
- **KestrelSSH**: supported algorithms are deliberately narrow. Classic DH group KEX, encrypted
  PKCS#8, legacy PEM encryption, and `chacha20` openssh-key-v1 container cipher fail closed (typed
  errors). Encrypted containers cover aes128/256-ctr + aes128/192/256-cbc + bcrypt; bcrypt rounds
  capped 100,000; RSA userauth offers rsa-sha2-256/512 only (SHA-1 `ssh-rsa` never sent); keepalive
  missed-reply accounting resets on any inbound packet (ClientAlive-like); `first_kex_packet_follows`
  never set by client (benign for curve25519); FSEvents watch uses callback-triggered snapshot diff
  (100 ms polling fallback only if stream creation/start fails).
- **KestrelGit / shell Source Control (#171)**: openat is path-based (`O_NOFOLLOW` final writes +
  parent symlink refusal), not race-free against a hostile concurrent writer; Darwin APFS rejects
  raw non-UTF-8 filename creation with `EILSEQ` (tests synthesize byte-path coverage and auto-run
  full worktree byte coverage where supported); HTTPS credential entry UI and live SSH server
  integration not included (provider/transport unit-tested); gitlink checkout does not create an
  empty directory (matches Rust `tree_entries`); debounced async gutter worker
  (`GutterTask`/`GutterWorker`) not yet wired into the app editor (app uses synchronous
  `LineDiffer` → `KestrelGit.diffTexts`); gitlink changes render no diff in panel; `.onChange` +
  `.task` both call `model.load` (harmless duplicate).
- **KestrelVim**: unported remaining Rust tests: other `state.rs` replay/property suites, broader
  `ideavimrc`/plugin/which-key/easymotion coverage, remaining ex edge cases; `:undo {N}`/`U`
  snapshot-jump limitation (see item 4); CJK `\<`/`\>` follows Rust regex Unicode `\w` unlike
  Vim `iskeyword` (parity-preserved, documented).
- **KestrelSyntax**: two inverted-range Rust assertions adapted because Swift `Range` cannot be
  reversed; test-target fixture exclude/resource warnings in `Package.swift` are harmless cleanup.
- **Pre-existing unrelated draft PRs against `main`**: #117 and #127 (swarm-dec17 branches) remain
  open from earlier work; do not confuse with the rewrite slices.

## Environment, rules, and lessons from this session

- **Model rule — do not repeat this mistake:** Will explicitly forbade dispatching
  `deepseek-v4-pro` (or any model other than DeepSeek flash for subagents). Use only DeepSeek
  flash subagents (`opencode-go/deepseek-v4.1-flash` / `opencode/deepseek-v4.1-flash-free`) unless
  Will explicitly names another model. Do not escalate model tiers on your own.
- **Quota:** OpenCode Go quota can exhaust mid-turn. Commit and push WIP frequently (every
  ~15–20 min) so interruption never strands work. If an agent is cut off with uncommitted files,
  checkpoint-commit and push them on its branch before resuming; never `git reset --hard` or
  re-checkout over WIP. `opencode/deepseek-v4.1-flash-free` was verified working as a free model
  option.
- **T3 delegation issue:** T3's `delegate_task` driver can leave child runs stuck in `starting`
  after `opencode serve` restarts; prefer the harness `subagent` tool with DeepSeek flash and
  explicit isolated-worktree instructions. Never settle/archive/snooze/hide/organize any T3 thread
  (only Will does).
- **Worktrees:** work only in the assigned worktree; never edit root `/Users/willy/Developer/kestrel`
  (`main`). Coordinator integration checkout:
  `/Users/willy/.local/share/opencode/worktree/92ec48/rewrite-swift-core-next` (currently at
  `2250266` + this doc update). Existing carry-over worktree paths:
  - #173 author: `/Users/willy/.t3/worktrees/kestrel/t3-ff8e2071-d4079e3eb0a30de8`
  - editor-surface W2-C: `/Users/willy/.t3/worktrees/kestrel/t3-102173e7-22e57c9d96481103`
  - `t3-675ca016-e7d77dccf71086db` is detached at `2250266` (clean, can be reused for a new branch).
- **Disk:** free disk ~15 GiB; avoid too many parallel heavy builds. Check `df -h /` before
  `xcodebuild`. Clean your own `.build`, `DerivedData`, `Frameworks`, `.xcresult`, temp dirs when
  done. Do not delete incremental `.build`/`DerivedData` while a review-fix cycle is still using
  them; coordinator deletes after merge.
- **Build/test lock:** `/tmp/kestrel-run-locked.sh` already exists and wraps commands with
  `/usr/bin/shlock -f /tmp/kestrel-shell-gate.lock -p $$` (serializes heavy package gates and
  `xcodebuild` across agents — do not overwrite it). Do not run parallel heavy gates outside it.
  If `/tmp/kestrel-shell-gate.lock` is stale from a dead PID, shlock handles it; verify no live
  waiter or remove only if holder PID is dead.
- **Simulator:** use a booted iPad Air (4th gen) simulator by UDID from
  `xcrun simctl list devices available`. There is no XCFramework to copy or
  rebuild since S11 removed Rust (2026-12-26). Always use worktree-local `-derivedDataPath "$PWD/DerivedData"`,
  `CODE_SIGNING_ALLOWED=NO` (and `CODE_SIGNING_REQUIRED=NO` for simulator resource-bundle signing
  quirks), and `-parallel-testing-enabled NO` for serial UI suites. Run `xcodegen generate` after
  any `project.yml` edit; never commit generated `Kestrel.xcodeproj` or `Sources/Kestrel/Info.plist`.
- **Shell gotchas:** shell `grep` is bgrep (`/opt/homebrew/bin/bgrep`) — never pass `-r` (replace
  mode!) or `-E` (encoding); use `git grep` or `/usr/bin/grep -E`. Shell is zsh (1-based arrays, no
  unquoted word splitting). Use `set -o pipefail` rather than bash `PIPESTATUS`.
- **Coordinator hygiene:** after every merge, delete remote + local branch, fetch/prune, clean
  caches, update `docs/swift-rewrite-test-ledger.md` and this handoff, run combined local gate at
  exact merged head. Before every commit check `git status --porcelain` for generated/ignored
  files (`Kestrel.xcodeproj`, `Info.plist`, `.build`, `DerivedData`, `Frameworks`, `.xcresult`).
- **Verification commands** (architecture §12.3):
  ```sh
  /tmp/kestrel-run-locked.sh swift test --package-path Packages/KestrelEngine
  /tmp/kestrel-run-locked.sh swift test --package-path Packages/KestrelRemoteDaemon
  xcodegen generate
  /tmp/kestrel-run-locked.sh xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
    -destination 'platform=iOS Simulator,id=2EDAB2B7-71E6-4D04-B27B-C3693F2F0D62' \
    -configuration Debug CODE_SIGNING_ALLOWED=NO -derivedDataPath "$PWD/DerivedData" \
    -only-testing:KestrelTests
  /tmp/kestrel-run-locked.sh xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
    -destination 'platform=iOS Simulator,id=2EDAB2B7-71E6-4D04-B27B-C3693F2F0D62' \
    -configuration Debug CODE_SIGNING_ALLOWED=NO -derivedDataPath "$PWD/DerivedData" \
    -only-testing:KestrelUITests -parallel-testing-enabled NO
  /tmp/kestrel-run-locked.sh xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel \
    -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO -derivedDataPath "$PWD/DerivedData"
  scripts/check-vendored-licenses.sh
  ```
- **S11 executed 2026-12-26** on Will's direct instruction (see item 7 above); the Rust
  tree, its XCFramework build, and the C-ABI editor handle are deleted. Historical
  Rust references in the test ledger / older docs are kept as port history.
