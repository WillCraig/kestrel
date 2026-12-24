# Swift rewrite test ledger

Maintained per architecture doc §7.2 / §12.3. Every ported suite maps tests back to the
Rust origin in comments (`core/crates/<crate>/src/<file>.rs::<test>`). A module row stays
amber until its ported suite is green and benchmark numbers are recorded.

Status legend: **green** = ported suite green on `main`/`rewrite/swift-core`;
**amber** = partially ported or implementation in progress; **pending** = not started.

| Swift module | Rust crate | Rust tests | Swift tests ported | Status | Notes / gaps |
|---|---|---:|---:|---|---|
| KestrelBuffer | buffer | 89 | 69 | green | index/anchor/load/encoding/save + randomized property sweeps; chunk-directory COW storage (persistent B+ tree optimization tracked) |
| KestrelTheme | theme | 62 | 64 | green | color/model/defaults/builtins/core suites; JSON loader/validator/cascade/contrast audit; resources byte-identical |
| KestrelSettings | settings | 84 | 84 | green | JSONC span parser/edits, layers/null-clear, validation, schema |
| KestrelText | text | 87 | 103 | green | width model, greedy wrap + incremental WrapMap splice, layout/cache/shaper invariants; #149 resolved-font CoreText shaping, complete multi-glyph clusters/faces, tab/advance cache keys, controls and fallback identity; #153 validated `GlyphFaceIdentity` (PostScript/size/traits/matrix/numeric variation axes) and real variable-font round-trip tests |
| KestrelRender | render | 10 | 13 | green | DisplayList + KDL1 v1 codec canonical/damage/malformed/mutation property tests; #152 overlay-compatible frame KDL1 round-trip unchanged; #153 primary frames byte-identical and non-primary face-tagged frames rejected explicitly |
| KestrelCommands | commands | 103 | 103 | green | keystroke grammar, registry, JSON keymaps/default/vim no-conflict, palette ranking, discoverability; resources byte-identical |
| KestrelProject | project | 79 | 83 | green | #169: 78/79 Rust tests mapped (sole omission `fs.rs::block_on_drives_pending_then_ready_futures`, Rust-only executor plumbing since Swift `Fs` is synchronous); FakeFs createDirAll/rename, LocalFs O_NOFOLLOW final-component/symlink containment, atomic temp UTF-8 boundary names + stale-temp sweep, watch absolute paths/cleanup, Scan nested negation/malformed-ignore parity, RecoveryStore v1-v3 parity suites green |
| KestrelSearch | search | 93 | 88 | green | #169: 93/93 Rust tests mapped via 88 XCTest methods (grouped property/multi-case methods verified non-duplicative); fuzzy DP, FinderIndex, project search streaming/cancel/globs/preview green; #169 fixed fuzzyTopK eviction comparator, matchedText UTF-8 boundary validation, leading BOM stripping, single-file-root include-glob filtering |
| KestrelRegex | (regex subset) | — | 40 | green | linear-time PikeVM compiled bytecode, Rust dialect subset, Unicode classes/scripts/case folding, replacement templates, fuzz/non-backtracking sweeps |
| KestrelEditor | editor | 240 | 216 | green | selections, multi-cursor transactions, branching undo tree, folds, movement, dirty tracking, find/replace, Editor command surface, composed display map, KDL1 frame builder with wraps/folds/highlights, syntax auto-indent + theme-resolved syntax highlights; #149 CoreText direct frames/fallback spans/tab/advance invalidation; #150 saved-baseline/async-save/IME preview-commit-fold restore; #151 active CoreText-aware layout/hit-test facade, fold-hidden selection coverage, CRLF/cluster snapping, content size/visible ranges/line-column APIs and default tab sync; #152 additive frame overlay/theme/damage seam; #153 opt-in per-face fallback CGGlyph/identity emission; #155 guarded buffer/fold/wrap state, monotonic foldVersion, non-committing unchanged fold refresh, save typing-group flush; #156 adoptSavedBaseline(text:/bytes:) baseline adoption preserving live state; #157 honest BOM/lossy/total-loader baseline docs + test; #162 live-frame engine seams (contentWidth clip width, fullViewportHiddenFoldSelection, primeCoreTextLayout contract/tests); remaining property/fold integration tests, U3 geometry/facade migration flagged |
| KestrelSyntax | syntax | 124 | 129 | green | vendored tree-sitter 0.25.10 + 8 MIT grammars (PROVENANCE/licenses), queries byte-identical, registry/scopes/highlighter/folds/indent/brackets/outline/edit config/Blood fallback/incremental scheduler/viewport cache |
| KestrelVim | vim | 616 | 289 (+599 corpus) | amber | full key/mode/motion/operator/visual/text-object/search/ex/register/options/keymap/plugins/easymotion/sneak/surround/commentary/which-key/ideavimrc/state port; 599/599 corpus replay green. Flagged gaps: surround tags, fold-hidden motion/remap bridge, advanced :s/:g/:normal/echo, marks edit-adjust, smart indent, editor transaction bridge, remaining Rust integration/property tests |
| KestrelLsp | lsp | 108 (137 src tests) | 142 | green | transport/client lifecycle, diagnostics anchor/version/pull resultIds, completion/filter/snippets, navigation normalization, registry launch plans, remote plumbing; #169: 137/137 src tests + 2/2 java_jdtls journeys ported in-memory plus 3 real-process protocol-faithful jdtls stdio simulator journeys over OS pipes (bounded waits/SIGKILL/reap); real jdtls binary not installed on host (environmental XCTSkip only if python3 missing) |
| KestrelRemoteProto | remote-proto | 25 | 30 | green | ordered JSON model, v1/v2 messages, framing, capabilities, 36 golden fixtures + fuzz corpus byte-identical |
| KestrelSSH | (russh usage) | — | 88 | green | pure CryptoKit/Security/CommonCrypto SSH-2: X25519 KEX, Ed25519/ECDSA host keys + RSA verify, AES-GCM + `chacha20-poly1305@openssh.com` (OpenSSH two-key construction, OpenSSL cross-checked + RFC 8439 vectors), Ed25519/ECDSA + RSA-SHA2-256/512 user auth (`server-sig-algs` honored, SHA-1 `ssh-rsa` never offered, fails closed on SHA-1-only servers), unencrypted + bcrypt/aes-ctr/aes-cbc encrypted OpenSSH keys, known_hosts plain/hashed/learn(0600), keepalives, client/server rekey (initial session ID + seq numbers preserved, in-flight packets queued), channels/exec/stderr tail/timeouts; #170 security review approved; classic DH and legacy/encrypted PKCS#8 key encryption fail closed by design |
| KestrelRemote | remote | 228 | 149 | green | pure port plus stateful daemon managers (Exec/PTY/LSP/Fs+watch/Search/v2 mutations) and SSH integration (SshClientConnection, DaemonChannel framed I/O, bootstrap/upload/version pairing, verifier bridge, backoff retries); #170 macOS watch upgraded from 25 ms polling to FSEvents with CF retain/release context ownership + serialized idempotent queue-drained disposal (UAF-free, stress-tested) and 100 ms polling fallback only when FSEvents unavailable; remaining remote pure-port test count gap tracked separately |
| KestrelTasks | tasks | 144 | 145 | green | spec/defaults/run plans/AoC helpers, TaskRunner pure state machine, problem matcher chunk-split invariance + toolchain matchers, JUnit XML/Gradle results, run-on-save; #169: 144/144 Rust tests mapped (13 property tests included) and tasks-expressible slices of both deferred AoC journeys ported; full cross-module Editor/Vim/Terminal AoC test-target dependency wiring tracked for S11 prep |
| KestrelGit | git | 183 | 368 | green | #171: imara-diff 0.2.0 Histogram+Myers+postprocess port for Rust-identical ambiguous hunk attribution; lossless byte-path index/status/stage/commit/diff/checkout + gitlink mode 160000 handling; O_NOFOLLOW + symlinked-parent refusals on ref/HEAD/packed-refs/FETCH_HEAD/object writes, PID-xattr dead-lock reclaim (EPERM treated as alive), partial-checkout rollback fix; earlier: | loose+packed delta object store, index v2/v3/v4, diff/gutter, ignore, status/stage/commit/amend/branch/log, local fixtures; #146 bounded smart-HTTP fetch, pack/delta ingest with thin-base/alternates limits, strict OID/commit/tag validation, transactional ref locks/CAS/rollback and redirect/body hardening; #159 opt-in LocalRemoteTransport (path/file:// bare/non-bare fetch, push accepted-only pack/refspec/report parsing, fast-forward pull with conflict-aware worktree+index+branch rollback, packed-refs-deletion locking/rollback, strict commit/unforced push validation, tag-depth/source-ref validation; 26 LocalRemoteTransportTests); #161 smart-HTTP push/pull + Basic auth (receive-pack discovery/commands/pack upload, strict fail-closed report-status/sideband framing, shared push validation/pack closure, shared fast-forward pull rollback, bounded Basic 401 retry/credential provider/same-origin redirect hardening; 29 new auth/push/pull/report tests); #164 opt-in SSHRemoteTransport over KestrelSSH (ssh/scp/named remotes, PEM+host-key fail-closed adapter, streaming upload/receive-pack decoders, shared push/pull/ref helpers, chunked sends/deadlines/cleanup; 19 SSHRemoteTransportTests); #165 shared fetch finalization (atomic symlink-safe FETCH_HEAD, mapped-only remote HEAD, core.logAllRefUpdates/existing/bare reflog rules, branch/pull/push-deletion reflogs, aggregated post-commit reflog failures, rollback cleanup), URL credential redaction, temp staging outside refs, bounded forced-fetch ancestry, decoder copy/flush-boundary, huge-timeout clamp, verifier host/port assertion and extended-data filtering (15 FetchParityTests, 5 TransportHardeningTests); #166 streaming URLSessionDataDelegate response collection with incremental Content-Length/chunk maxResponseBytes enforcement, early overflow cancellation and configurable SmartHTTPRemoteTransport limits (4 HTTPStreamingTests); #167 hidden per-writer quarantine staging/publish with published-object rollback on failure/cancellation, stale quarantine cleanup, non-regular object refusal, and cancellation threaded through push collection/tag augment/pack build/local fetch collection/pull checkout rollback (PackIngest +2, TransportPlanning +2). Real-sshd integration, openat/crash-journal hardening and shell wiring remain open; default transport stays unavailable |
| KestrelTerminal | terminal | 30 | 48 | green | VT parser/SGR/cursor/scroll/alt screen, styled grid/scrollback/reflow/links, lossy UTF-8 + output batching (incl. 15 daemon decoder/batcher tests) |
| KestrelRemoteDaemon | remote binary | (included above) | 7 | green | macOS-only package builds; CLI --version/--help/--stdio/--root/--require-token, frame loop, token/roots/capability/protocol gates, stateful Exec/PTY/LSP/Fs+watch/Search managers, v2 mutations, Cancel and EOF bounded shutdown; 4 binary stdio integration tests + #170 3 real-binary wire e2e journeys driving spawned `kestrel-remote` over OS stdin/stdout pipes (token/root escape + symlink containment, exec cancel/timeout, PTY, Fs v2 guards, live FSEvents watch events over wire, Search, EOF bounded exit) |
| App shell (`Tests/KestrelTests`) | capi + shell | 247 + 836 Swift | 972 existing | green (main) | full C ABI migration/cutover lands with S4 (Metal/UIKit shell) and S11 removal; app target links local KestrelBuffer/Project/Editor/Syntax/Theme/Tasks/Vim/RemoteProto/Remote/SSH products. Swift-engine paths: CoreRecoveryStore, CoreFindEngine, CoreExternalClassifier, CoreTaskProblems, SyntaxHighlighter, EditorFoldController, VimBridge, CoreTaskRunner, CoreRemoteWorkspace, live SSH daemon carrier, KestrelCore. #147 ported the four oracle suites to Swift APIs (82/82 focused simulator tests green); KestrelEditorHandle has no callers, but its file still houses the native CoreExternalClassifier definition (no production caller after #158) and must be split before deletion. #145 adds the unwired direct Metal renderer foundation (17 renderer tests; 853 integration app tests green, 1 skip); #154 adds per-face glyph identity/atlas adoption in the direct renderer (23 renderer tests total; 859 app tests green, 1 skip, UI 3/3 after one flake rerun, device build green); #156 adds the `NativeEditorDocument` foundation (16 focused app tests; 875 app tests green, 1 skip, UI 3/3, device build green); #157 hardens it (`@MainActor`, stable id/metadata, `Change`+`onChange`, reload rules, strict no-baseline parity; 25 NativeEditorDocument tests; 884 app tests green, 1 skip, UI 3/3, device build green); #158 adopts it as EditorWindowModel's single authority (registry/projection/lifecycle/save/recovery/external parity; 17 EditorWindowModelDocumentTests + 27 NativeEditorDocument tests; 903 app tests green, 1 skip, UI 3/3, device build green); #160 attaches it as live MetalEditorView/MetalEditorRepresentable authority (no Binding<String>/view text/Snapshot undo, IME/Vim/fold safety, host callbacks; 22 MetalEditorDocumentCutoverTests; 925 app tests green, 1 skip, UI 3/3, device build green); #162 wires live frames to CoreText per-face `LiveEditorFrameSource` + direct `MetalEditorRenderer` (no KDL1/legacy renderer on live path; 14 MetalEditorLiveFrameTests; 939 app tests green, 1 skip, UI 3/3, device build green); #163 migrates geometry/hit-test/touch/pointer/reveal/Vim/accessibility/status columns to `EditorGeometryAdapter` engine layout facade with Character-indexed view boundary (19 EditorGeometryAdapterTests + 1 native column test; 959 app tests green, 1 skip, UI 3/3, device build green). Legacy builder remains for edit damage/syntax line mapping, wrap geometry guard, and direct-init fallback; #168 relocates the native `CoreExternalClassifier` parity oracle out of `Bridge/KestrelEditorHandle.swift` into `Editor/Native/CoreExternalClassifier.swift` (behavior unchanged; bridge file/artifacts retained only until S11 approval); #171 replaced shell mirror Git engine (`GitRepository`/`GitObjectStore`/`GitIndex`/`GitIgnore` removed, typealiases to KestrelGit; `LineDiffer` thin wrapper over `KestrelGit.diffTexts`) with `KestrelGit`-backed `SourceControlModel` + real local/smart-HTTP/SSH fetch/pull/push routing, Keychain HTTPS credentials, fail-closed host-key prompt bridge, off-main-actor async/busy/progress/cancellation/error surfacing (SourceControlCutoverTests 11, SourceControlBytePathAndGitlinkTests 2; app 972 passed, 1 skip, UI 3/3, device build) |

## Package verification

- `swift test --package-path Packages/KestrelEngine` on `ad8eef3` (+ LocalFs root regression):
  **1,844 XCTest methods passed, 0 failures** across 19 test targets, plus 599 Vim corpus cases
  replayed inside `KestrelVimTests`.
- #149 combined integration gate on `d93e767`: **1,865 XCTest methods passed, 0 failures** across
  19 targets (KestrelText 98, KestrelEditor 121), plus the Vim corpus.
- #146 full engine gate on reviewed head `6de9076`: **1,900 XCTest methods passed, 0 failures**
  across 19 targets (KestrelGit 247), plus the Vim corpus.
- #150 clean full engine gate on reviewed head `a5824a4`: **1,889 XCTest methods passed,
  0 failures** across 19 targets (KestrelEditor 145), plus the Vim corpus.
- Combined integration gate on `50a1918` (all merged slices before #150): **1,921 XCTest methods
  passed, 0 failures** across 19 targets, plus the Vim corpus.
- Combined integration gate on `7678f90` (all merged slices through #150): **1,945 XCTest methods
  passed, 0 failures** across 19 targets, plus the Vim corpus.
- #151 exact-head full engine gate on `1530bf4`: **1,967 XCTest methods passed, 0 failures**
  across 19 targets (KestrelEditor 167, LayoutFacadeTests 22); merged package files identical at
  `07e06a4`.
- #152 exact-head full engine gate on `5cf2426`: **1,992 XCTest methods passed, 0 failures**
  across 19 targets (KestrelEditor 191, FrameOverlayTests 24, KestrelRender 10); merged package
  files identical at `6f02efe`.
- #153 exact-head full engine gate on `ad91b65`: **2,006 XCTest methods passed, 0 failures**
  across 19 targets (KestrelText 103, KestrelEditor 197, FaceIdentityFrameTests 7, KestrelRender 13,
  FaceIdentityEncodeTests 3); merged package files identical at `7a8b91d`.
- #154 exact-head app gate on `5a08e29`: **859 KestrelTests passed, 1 existing skip, 0 failures**
  (MetalEditorDirectRendererTests 23, focused renderer/codec 35/35); serial UI **3/3 passed** after
  an initial `FoldsUITests` simulator flake reran green; generic iOS device build succeeded; merged
  app files identical at `e208a9f`.
- #155 exact-head full engine gate on `cb474af`: **2,015 XCTest methods passed, 0 failures**
  across 19 targets (KestrelEditor 206, DocStateHardeningTests 9); merged package files identical
  at `a12a847`.
- #156 exact-head gates on `4617242`: engine **2,020 XCTest methods passed, 0 failures**
  (KestrelEditor 211, 5 baseline-adoption tests); app **875 KestrelTests passed, 1 existing skip**
  (16 NativeEditorDocument tests); serial UI **3/3 passed**; generic iOS device build succeeded;
  merged files identical at `0f83fc5`.
- #157 exact-head gates on `dd27a015`: engine **2,021 XCTest methods passed, 0 failures**
  (KestrelEditor 212); app **884 KestrelTests passed, 1 existing skip** (25 NativeEditorDocument
  tests); serial UI **3/3 passed**; generic iOS device build succeeded; merged files identical at
  `f5e9135`.
- #158 exact-head gates on `e0a52ec`: app **903 KestrelTests passed, 1 existing skip**
  (17 EditorWindowModelDocumentTests, 27 NativeEditorDocument tests); serial UI **3/3 passed**;
  generic iOS device build succeeded; merged files identical at `774ada2`.
- #159 exact-head gate on `92d84f6`: engine **2,047 XCTest methods passed, 0 failures** across
  19 targets (KestrelGit 273, 26 LocalRemoteTransportTests); merged files identical at `b146aa7`.
- #160 exact-head gates on `7b475ee`: app **925 KestrelTests passed, 1 existing skip**
  (22 MetalEditorDocumentCutoverTests); serial UI **3/3 passed**; generic iOS device build
  succeeded; merged files identical at `7677cd1`.
- #161 exact-head gate on `9f5a5f5`: engine **2,076 XCTest methods passed, 0 failures** across
  19 targets (KestrelGit 302); merged files identical at `b1a9326`.
- #162 exact-head gates on `a68c592`: engine **2,080 XCTest methods passed, 0 failures**
  (KestrelEditor 216); app **939 KestrelTests passed, 1 existing skip** (14
  MetalEditorLiveFrameTests); serial UI **3/3 passed**; generic iOS device build succeeded;
  merged files identical at `1634949`.
- #163 exact-head gates on `f2568e5`: app **959 KestrelTests passed, 1 existing skip**
  (19 EditorGeometryAdapterTests, 28 NativeEditorDocumentTests); serial UI **3/3 passed**;
  generic iOS device build succeeded; merged files identical at `23de6a5`.
- #164 exact-head gate on `0181510`: engine **2,099 XCTest methods passed, 0 failures** across
  19 targets (KestrelGit 321, 19 SSHRemoteTransportTests); merged files identical at `735e8c2`.
- #165 exact-head gate on `d0ba944`: engine **2,119 XCTest methods passed, 0 failures** across
  19 targets (KestrelGit 341, 15 FetchParityTests, 5 TransportHardeningTests); merged files
  identical at `83f3ccc`.
- #166 exact-head gate on `4782222`: engine **2,123 XCTest methods passed, 0 failures** across
  19 targets (KestrelGit 345, 4 HTTPStreamingTests); merged files identical at `4b5a841`.
- #167 exact-head gate on `f0957f5`: engine **2,127 XCTest methods passed, 0 failures** across
  19 targets (KestrelGit 349, quarantine/cancellation tests); merged files identical at `eec8fba`.
- #168 exact-head app gate on `46f1f54`: app **959 KestrelTests passed, 1 existing skip**
  (`CoreExternalClassifier` relocation); serial UI **3/3 passed** after a simulator reboot (initial
  harness run missed app-idle animation); generic iOS device build succeeded; merged files identical
  at `298cdf9`.
- #169 exact-head gates at `6bc14ac`: full engine **2,202 XCTest methods passed, 0 failures** (base 2,127,
  +75; focused Project 83, Search 88, Tasks 145, Lsp 142 all green); daemon **4 tests passed, 0 failures**.
  Independent DeepSeek v4-pro review + re-review APPROVE at `6bc14ac` (restored nested-gitignore negation,
  BOM `[0,6]` and single-file include-glob assertions; fixed tautological score check). Merged into
  `rewrite/swift-core-next` at `ffdd613`. Combined integration gate on `ffdd613` (19/19 bundles)
  re-verified **2,202 passed, 0 failures**. Flake watch: one first-run `SSHRemoteTransportTests
  .testSSHFetchNonFastForwardFailsUnlessForcedRefspec` timing flake reran green.
- #170 exact-head gates at `c0984be`: engine **2,158 passed, 0 failures** on its pre-#169 base (SSH 88,
  KestrelRemote 149); daemon **7 passed, 0 failures** (repeated twice in security review); iOS
  cross-compile of KestrelSSH and KestrelRemote clean. Combined integration gate on merged
  `rewrite/swift-core-next` at `7b6704d` (with #169): **2,233 XCTest methods passed across 19
  targets, 0 failures**; merged daemon gate **7/7 passed**.
- #171 exact-head gates at `ceb1f06`: KestrelGit **368 passed, 0 failures** (reviewer ran full
  KestrelGitTests twice at 368/368 plus `SSHRemoteTransportTests` twice at 19/19 — no flake reproduced);
  full engine **2,146 passed** on its pre-#169/#170 base; app **972 KestrelTests passed, 1 existing skip,
  0 failures**; serial UI **3/3 passed**; generic iOS device build succeeded; licenses pass. Independent
  `v4-pro` review APPROVE (zero blockers/majors; all 26 SourceControlTests unweakened or stronger).
  Merged at `c697314` (remote/local branches deleted).
- Full combined integration gate on `2f15e28` (#169 + #170 + #171 + target prep merged):
  engine **2,253 passed across 20 test bundles, 0 failures**; daemon **7 passed, 0 failures**; app
  simulator `KestrelTests` **972 passed, 1 existing skip, 0 failures**; serial `KestrelUITests`
  **3/3 passed** (strict accessibility audit); generic iOS device build **succeeded**;
  `scripts/check-vendored-licenses.sh` **passed** (all exit 0, serialized under `shlock`).
- `swift test --package-path Packages/KestrelRemoteDaemon`: 4 daemon binary stdio integration tests pass (7 after #170).
- App simulator unit tests (`KestrelTests`): **836 tests passed, 1 existing skip, 0 failures**;
  serial `KestrelUITests`: **3/3 passed** (Folds, Smoke, Scratchpad journey). Device build
  (`generic/platform=iOS`, CODE_SIGNING_ALLOWED=NO) succeeds with the Swift engine products linked.
- `swift test --package-path Packages/KestrelEngine --target KestrelEngineBench` builds in release;
  measured `frame_encode_60_rows` p50 ≈ 0.48 ms (KDL1 60 rows, budget 0.5 ms on this Mac).
- `xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel -destination generic/platform=iOS
  CODE_SIGNING_ALLOWED=NO` succeeds with the Swift engine products linked in `project.yml`.
- `scripts/check-vendored-licenses.sh` passes.

## Fixtures / resources copied

- `core/assets/themes/*.json` → `Packages/KestrelEngine/Sources/KestrelTheme/Resources/`
- `core/crates/commands/assets/keymaps/*.json` → `Packages/KestrelEngine/Sources/KestrelCommands/Resources/`
- `core/crates/vim/assets/ideavimrc` → `Packages/KestrelEngine/Sources/KestrelVim/Resources/`
- `core/crates/syntax/queries/**` → `Packages/KestrelEngine/Sources/KestrelSyntax/Resources/queries/`
- `core/crates/syntax/tests/fixtures` → `Tests/KestrelSyntaxTests/Fixtures/`
- `core/crates/remote-proto/tests/fixtures/*.json` (36 files) + fuzz corpus seeds → `Tests/KestrelRemoteProtoTests/Fixtures/`
- `core/tests/vim-corpus/corpus.json` → `Tests/KestrelVimTests/Fixtures/corpus.json`
- `Tests/KestrelGitTests/Fixtures/{LooseRepo,PackedRepo}` (fixture repos, `dotgit` naming)
- `Tests/KestrelSSHTests/Fixtures` (OpenSSH test keys/known_hosts)

## Slice log

- **S1**: package skeleton for all 19 engine targets + bench + macOS daemon package, `.swift-format`,
  test support harness, ledger, gate/license scripts, Buffer suite ported green.
- **S2–S3**: Buffer/Theme/Settings/Text/Render/Search/Project/Editor (incl. KDL1 frame builder,
  display map, folds, find/replace) + Regex ported green; Buffer/Theme/Settings/Render/Text/Editor
  benchmarks/harness scaffold; app builds unchanged.
- **S5**: tree-sitter C runtime 0.25.10 + 8 grammars vendored with PROVENANCE/licenses; queries and
  syntax goldens byte-identical; Syntax registry/highlighter/folds/indent/brackets/outline/Blood/
  incremental ported green; Editor syntax-indent + syntax-highlight hooks wired.
- **S6**: Commands (103 tests) and Vim engine (288 tests + 599 corpus replay) ported green.
- **S7**: Find/replace, regex engine, project search/streaming/preview, finder index, LocalFs/FakeFs,
  recovery store, scan ported green.
- **S8**: remote-proto goldens, remote pure core, pure-Swift CryptoKit SSH client, LSP, tasks
  ported; macOS daemon CLI/stateless stdio surface wired (stateful managers pending).
- **S9**: terminal emulator ported green; pure-Swift git engine (object store/index/diff/status/
  stage/commit/branch/log/ignore) ported green with local fixtures; remote git transport planning
  only.
- **S8 completion**: stateful Swift daemon managers (Exec process groups/stdio/timeouts/cancel,
  PTY forkpty + batching/backpressure/resize/close, LSP pipes/graceful close, DaemonFs v1 read/
  write/list/stat + v2 copy/rename/createDir/remove symlink/readonly guards, watch with lexical
  path translation, Search via KestrelSearch) wired into `kestrel-remote` with token/roots/
  capability/protocol gates and bounded EOF shutdown; KestrelSSH integrated into KestrelRemote
  (SshClientConnection, DaemonChannel with 16 KiB stderr diagnostics/deadlines, bootstrap upload/
  version pairing/roots/auth token, host-key verifier bridge with 120 s fail-closed prompt, backoff
  retry loop); 34 new XCTest methods plus 4 daemon binary integration tests.
- **S4 (partial, bridge migrations)**: app target links local `KestrelProject`, `KestrelEditor`,
  `KestrelTasks` (and `KestrelBuffer`/`KestrelSyntax`/`KestrelTheme`/`KestrelVim`/
  `KestrelRemoteProto`/`KestrelRemote`/`KestrelSSH`). `CoreRecoveryStore` → `KestrelProject.RecoveryStore`
  (same on-disk v1-v3 recovery format), `CoreFindEngine` → `KestrelEditor` find/replace,
  `CoreExternalClassifier` → `KestrelEditor.Editor` dirty/external tracking, `CoreTaskProblems` →
  `KestrelTasks.parseProblems`. Follow-up bridge slice: `SyntaxHighlighter` → `KestrelSyntax` +
  `KestrelTheme`; `EditorFoldController` → native `KestrelEditor.Editor` + `KestrelSyntax` folds;
  `VimBridge` → `KestrelVim.VimState` (also fixed `KestrelVim` pending-mark/typed-count accessors,
  jump/change-list stepping, page-line counts and Insert `<C-o>` resume to match pinned core);
  `CoreTaskRunner` → `KestrelTasks.TaskRunner` (adds public `parseTaskSpecJSON`); `CoreRemoteWorkspace`
  → `KestrelRemoteProto`; live SSH carrier → `KestrelSSH`/`KestrelRemote`; `KestrelCore` →
  `KestrelBuffer.Buffer`. Remaining shadow C-ABI oracle: `KestrelEditorHandle` (tests only) and
  the Metal/UIKit shell cutover.
- **S4 bridge migration merge (#143)**: merged the remaining Swift-engine bridge cutover into
  `main` (SyntaxHighlighter, EditorFoldController, VimBridge, CoreTaskRunner, CoreRemoteWorkspace,
  live SSH carrier, KestrelCore); verified 1,844 engine XCTests, 836 app unit tests (1 skip), 3/3 UI
  tests, device build, and vendored licenses. Fresh handover written in
  `docs/swift-rewrite-handoff.md`.
- **S4 oracle test migration (#147)**: ported FindReplaceTests, KestrelCoreTests,
  SyntaxHighlightTests, and UnsavedChangesTests to native Swift APIs with preserved behavior
  assertions; 82/82 focused simulator tests passed and the generic iOS device build succeeded.
  `KestrelEditorHandle` no longer has callers; `CoreExternalClassifier` must move out of its source
  file before that file or the XCFramework can be retired under S11.
- **S4 direct-frame renderer foundation (#145)**: added build-time Metal shaders, direct
  `EncodedFrame` vertex encoding, nonblocking triple-buffer acquisition, retained backing/damage and
  blit-failure recovery, numeric font-handle atlas keys, and 17 focused renderer tests including
  live/failure/resize/backpressure/scissor coverage. Verified 853 app simulator tests (1 existing
  skip), serial UI 3/3, and generic iOS device build. Production view/document wiring, CoreText
  frames, atlas GPU synchronization/reset behavior, reusable rasterization, broader font identity,
  and remaining per-frame encoder/closure allocations are explicit cutover follow-ups.
- **S4 UIKit cutover map (#148)**: added `docs/swift-rewrite-uikit-cutover-plan.md`, a staged
  U0–U6 implementation map covering document authority, CoreText/layout seams, renderer integration,
  UIKit chrome/scenes, persistence/accessibility/performance gates, and ownership boundaries.
- **U0 CoreText direct frame source (#149)**: added resolved-font CoreText frames with real
  `CGGlyph` IDs/advances/metrics, complete CTRun multi-glyph clusters, tab/advance-aware cache and
  wrap keys, control filtering, and explicit unsupported-fallback spans. Default Monospace frames
  remain byte-identical and KDL1/fold/wrap/highlight ordering green. Combined integration gate:
  1,865 engine XCTests. Per-face atlas rendering, CoreText-aware display/hit-test/gutter helpers,
  variation/matrix identity, and allocation benchmarks remain follow-ups.
- **S9 smart-HTTP Git fetch foundation (#146)**: added bounded pkt-line/advertisement/sideband
  parsing, pack v2/v3 OFS/REF/thin-delta ingestion with memory/depth limits, strict OID/commit/tag
  validation, symlink-safe and transactional ref updates, redirect/body hardening and real fixture
  coverage. Full reviewed-head engine gate: 1,900 XCTests (KestrelGit 247). Pull/push/SSH/local/auth,
  reflog/FETCH_HEAD parity, streaming HTTP bodies, openat/crash journaling and shell wiring remain.
- **U0 document baseline + IME seams (#150)**: added optional saved-baseline absence with exact
  no-baseline dirty/external semantics, recovered-readable-disk baseline support, async-save
  capture/re-baseline race handling (#642/#723), and IME marked-text preview/cancel/single-undo
  commit. Fold state is snapshotted/restored on cancel; fold/save/find/hunk entry points commit
  active composition first. Clean full gate: 1,889 XCTest methods (KestrelEditor 145). Cutover
  follow-ups: facade adoption; the state-hardening items were completed by #155.
- **U0 CoreText-aware layout/hit-test facade (#151)**: added active frame layout context and
  additive geometry/hit-test/document-line APIs covering caret/selection/firstRect, fold+wrap display
  rows, visible ranges, content size, point/line/column/scalar conversions, shell vs frame gutter
  options, hidden-fold selection coverage, CRLF/cluster snapping, and default tab-width sync.
  Exact-head full gate: 1,967 XCTests (Editor 167, LayoutFacadeTests 22); merged tree matches tested
  head.
- **U0 frame overlay/theme/damage seam (#152)**: added additive `EditorFrameTheme`, overlay
  selections/find highlights/problem underlines/gutter markers/easymotion labels/caret shapes,
  shell/frame gutter options, pure damage metadata, real CoreText easymotion glyph shaping, and
  scalar-correct CRLF damage snapshots. Fixed review blockers for default-foreground token remap,
  append-order span precedence, and shell/frame wrap-width parity. Legacy frame bytes and KDL1 are
  unchanged. Exact-head full gate: 1,992 XCTests (Editor 191, FrameOverlayTests 24, Render 10);
  merged tree matches tested head. Remaining U0: fallback-face identity/rendering, app adoption of
  layout/overlay/damage APIs, and remaining palette presets.
- **U0 per-face glyph identity seam (#153)**: added validated `GlyphFaceIdentity` with immutable
  normalized fields and numeric variation-axis round-trip (`resolvedFont() -> CTFont?`), real
  fallback CTFont Identity stamped by CoreText shaper, opt-in `perFaceGlyphs` emission of fallback
  `CGGlyph`s/identities for CoreText frames and overlays, and explicit KDL1 rejection of
  non-primary face-tagged frames. Fixed review blockers for stringified variation axes/wrong-font
  substitution and mutable NaN identity fields. Legacy CoreText frame bytes pinned by frozen hash;
  auxiliary gutter/fold/easymotion per-face coverage added. Exact-head full gate: 2,006 XCTests
  (Text 103, Editor 197, Render 13); merged tree matches tested head.
- **U2 per-face renderer/atlas adoption (#154)**: atlas font handles now key full
  `GlyphFaceIdentity` + scale, cache resolved/failed faces, and vertex encoding switches to each
  glyph's own face handle while skipping unresolvable faces. Added 6 app tests including real
  CJK/Devanagari fallback vertices, full-identity/scale/reset keys, optional KefaIII variation
  identities, unresolved-face caching, and offscreen/live pixel readback proving fallback ink is
  not painted through the primary font. Exact-head app gate: 859 unit tests (1 skip), 35 focused
  renderer/codec tests, UI 3/3 after one flaky initial rerun, device build succeeded; merged files
  match tested head. Remaining U2: live `MetalEditorView`/frame-source wiring (`perFaceGlyphs` off
  on the legacy path), app layout/overlay/damage adoption, and bitmap/color emoji rasterization.
- **U0 document-state hardening (#155)**: made `Editor.buffer`/`foldState`/`wrapMap` externally
  read-only with Buffer COW docs; added `FoldState.restoreSnapshot`/`installedFolds`; composition
  cancel restores semantic fold state with monotonic version; unchanged `setFoldRanges` refresh
  skips composition commit; `captureSaveBytes`/`markSaved` flush pending typing undo groups. Nine
  new hardening tests; exact-head full gate: 2,015 XCTests (Editor 206); merged tree matches tested
  head.
- **U1a NativeEditorDocument authority foundation (#156)**: added `Editor.adoptSavedBaseline`
  (text/bytes) preserving live buffer/undo/selections/folds/composition/pending capture, and
  `Sources/Kestrel/Editor/Native/NativeEditorDocument.swift` wrapping one `Editor` with computed
  text/selection/UTF-16 projections, edit/undo, save/dirty/external, fold/display rows, syntax/find
  hooks, and IME wrappers. No duplicate text/fold/undo authority and no live model/view wiring yet.
  Exact-head gates: engine 2,020 (Editor 211), app 875 unit tests (1 skip), UI 3/3, device build;
  merged files match tested head.
- **U1b1 NativeEditorDocument hardening (#157)**: added `@MainActor` confinement, stable id +
  rename-preserving path, shell metadata, compact `Change` with `bufferEpoch`/`path` +
  `onChange`, reload/reseed baseline rules, strict-UTF-8 no-baseline external parity, and
  engine baseline docs/tests. Review blocker fixed by adding epoch so clean untouched reload emits
  a distinguishable Change. Exact-head gates: engine 2,021 (Editor 212), app 884 unit tests (1 skip,
  25 NativeEditorDocument tests), UI 3/3, device build; merged files match tested head at
  `f5e9135`.
- **S9 local Git remote transport (#159)**: added `LocalRemoteTransport` for local path and
  `file://` remotes (bare/non-bare) with pure-Swift fetch, push and fast-forward-only pull,
  conflict-aware worktree/index/branch-ref update + rollback for file↔dir transitions, safe
  packed-refs deletion transactions/locking, strict unforced push commit/ancestry validation, and
  accepted-only pack upload. Review rounds fixed pull rollback, nested/packed ref deletion rollback
  and fail-open non-commit push; 26 focused tests (KestrelGit 273). Exact-head engine gate 2,047
  tests (0 failures); merged files match tested head at `b146aa7`. Remaining S9: SSH/smart-HTTP
  push/pull/auth, reflog/FETCH_HEAD/remote-HEAD parity, quarantine cleanup, shell Source Control
  wiring; default transport remains unavailable.
- **U1b2 EditorWindowModel authority adoption (#158)**: replaced stored document text/baseline
  with an ordered `NativeEditorDocument` registry + reconciled projection, routed lifecycle/save/
  recovery/reload/rename/memory-pressure through native docs, switched external verdicts to
  `NativeEditorDocument.checkExternalChange` (removing production `CoreExternalClassifier` caller),
  and confined model to `@MainActor`. Review rounds fixed large-file version-only dirty projection,
  production late-`apply` carried baselines, recovery-store serialization/generation checks, custom
  equality, and equal-text recovery scheduling. Exact-head gates: app 903 unit tests (1 skip,
  17 model-authority + 27 NativeEditorDocument tests), UI 3/3, device build; merged files match
  tested head at `774ada2`. Remaining U1c: view/representable command routing and Vim/find/syntax
  controllers + CoreExternalClassifier relocation.
- **U1c1 live view document attachment (#160)**: `MetalEditorRepresentable` now passes the selected
  `NativeEditorDocument`; `MetalEditorView` derives text/caret/selection/undo/clipboard/IME/touch/
  pointer/find/reveal/Vim edits from the single authority and removes stored view text, local
  Snapshot undo, duplicate fold `Editor`, and whole-text binding round-trips. Review rounds fixed
  host status/caret callback propagation, display-link/fold-sync and Vim-snapshot IME safety,
  Vim selection preservation across vimrc/switch, observer final fold version delivery, preview
  guards, and deferred SwiftUI update batching. 22 cutover tests; exact-head gates: app 925 unit
  tests (1 skip), UI 3/3, device build; merged files match tested head at `7677cd1`. Remaining
  U1c2: live CoreText/per-face frame source + overlay/layout adoption, Vim mirror/find/syntax
  snapshot migration, CoreExternalClassifier relocation.
- **S9b smart-HTTP push/pull + Basic auth (#161)**: added smart-HTTP receive-pack push (discovery/
  commands/pack upload/sideband/report-status), smart-HTTP pull reusing shared fast-forward
  worktree rollback, and bounded Basic 401 credential retry with same-origin auth/redirect
  hardening, one-pass userinfo decoding and redaction. Review fixed fail-open report-status
  (missing/duplicate/malformed statuses, empty-reason `ng`, missing flush, deletion-only unpack
  error); 29 new tests (KestrelGit 302). Exact-head engine gate 2,076 tests (0 failures); merged
  files match tested head at `b1a9326`. Remaining S9: SSH transport, reflog/FETCH_HEAD/remote-HEAD
  parity, streaming body limits, quarantine cleanup, deeper cancellation, shell Source Control
  wiring.
- **U1c2 live direct CoreText/per-face rendering (#162)**: added `LiveEditorFrameSource` mapping
  document/view overlays through UTF-16 to scalar engine `EditorFrameRequest`s with
  `perFaceGlyphs: true`, and wired `MetalEditorView` to direct `MetalEditorRenderer`/atlas (no
  `EditorFrameBuilder.build`, KDL1 encode/decode, or legacy renderer on live path; legacy retained
  for fallback/parity tests). Review round fixed horizontal-scroll contentWidth clipping,
  engine-metric translation, retry of dropped/backpressured frames, hidden-fold gutter selection,
  wrap guard/docs, and non-ASCII overlay tests; added 2 engine tests. Exact-head gates: engine
  2,080 (KestrelEditor 216), app 939 unit tests (1 skip, 14 live-frame tests), UI 3/3, device
  build; merged files match tested head at `1634949`. Remaining U1c2/U3: builder geometry/touch/
  pointer/accessibility migration, emoji/bitmap rasterization, atlas/rasterizer hardening,
  Vim/find/syntax snapshot consumers, CoreExternalClassifier relocation.
- **U3 interaction geometry migration (#163)**: added `EditorGeometryAdapter`/`Support`/
  `EditorGraphemeMap` and migrated caret/selection/first rects, hit-testing, content size, scroll
  clamp, touch/pointer planners, loupe/handles/hover, reveal, UITextInput, Vim fold/goal columns,
  accessibility and status columns to the engine layout facade with Character-indexed view APIs.
  Review rounds fixed reveal/accessibility/diagnostic/status Character columns, cached CTFont,
  identity cache clearing, attach-time wrap guard, fold-inset bounds, Vim/wide-line parity.
  Exact-head gates: app 959 unit tests (1 skip, 19 adapter + 28 NativeEditorDocument tests),
  UI 3/3, device build; merged files match tested head at `23de6a5`. Remaining: wrap-aware
  geometry, emoji/bitmap rasterization, atlas/rasterizer hardening, legacy edit-damage/syntax-line
  fallback, Vim/find/syntax snapshot migration, CoreExternalClassifier relocation.
- **S9c SSH Git remote transport (#164)**: added opt-in `SSHRemoteTransport` over KestrelSSH
  exec channels (ssh/scp/named remotes, PEM identity and fail-closed SHA-256 host-key provider
  adapter, streaming upload/receive-pack fetch/push, shared push validation/pack/report-status and
  pull rollback, chunked sends/deadlines/cancel/cleanup). Shared `AdvertisementStreamDecoder`/
  `UploadPackStreamDecoder` and receive-pack first-line capability framing; 19 scripted fake-channel
  tests with real local git fixtures (KestrelGit 321). Exact-head engine gate 2,099 (0 failures);
  merged files match tested head at `735e8c2`. Follow-ups: HTTP decoder double copy, huge-timeout
  clamp, verifier host/port assertion, flush-boundary edge, buffered receive-pack response,
  real-sshd integration; remaining S9 reflog/FETCH_HEAD parity, streaming HTTP limits, quarantine
  cleanup and shell Source Control wiring.
- **S9d FETCH_HEAD/remote-HEAD/reflog parity + SSH/decoder hardening (#165)**: shared fetch
  finalization across HTTP/local/SSH writes atomic symlink-safe `FETCH_HEAD`, mapped-only
  `refs/remotes/<remote>/HEAD`, transactional reflogs honoring config/existing/bare rules, and
  rollback-safe branch/pull/push-deletion reflogs. Review fixes redacted URL authority credentials
  from `FETCH_HEAD`/URL reflog labels, restricted remote HEAD to refs mapped by configured fetch
  refspecs, staged temp files outside `refs/` with stale cleanup and transient-name filtering,
  bounded forced-fetch ancestry walks with cancellation, surfaced aggregated post-commit reflog
  failures while reverting pull branch refs, refused non-regular/symlinked reflogs and parents,
  and sanitized reflog fields. Decoder/SSH follow-ups removed an upload-pack copy, fixed
  flush/split-raw-pack boundaries and sideband flush completion, clamped huge timeouts, asserted
  verifier host/port and ignored non-stderr extended data. 20 focused tests added (15
  `FetchParityTests`, 5 `TransportHardeningTests`; KestrelGit 341). Exact-head engine gate 2,119
  tests (0 failures); merged files identical at `83f3ccc`. Remaining S9: streaming HTTP body
  limits, quarantine/dangling cleanup, deeper pack/checkout cancellation, real-sshd integration,
  shell Source Control wiring.
- **S9e streaming smart-HTTP response limits (#166)**: replaced whole-body `URLSession.dataTask`
  buffering with `URLSessionDataDelegate` streaming collection; declared Content-Length (non-3xx)
  and delivered chunks enforce `maxResponseBytes` incrementally and cancel overflowing responses
  early; auth-challenge/redirect/error-redaction and cancellation polling preserved; additive
  `SmartHTTPRemoteTransport.maxResponseBytes`/`defaultMaxResponseBytes`. Chunked test-server support
  plus 4 `HTTPStreamingTests` (ordered chunk assembly, Content-Length rejection, streaming overflow
  early abort, mid-body cancellation; KestrelGit 345). Exact-head engine gate 2,123 (0 failures);
  merged files identical at `4b5a841`. Remaining S9: quarantine/dangling cleanup, deeper
  pack/checkout cancellation, real-sshd integration, shell Source Control wiring.
- **S9f pack object quarantine + deeper cancellation (#167)**: pack ingestion stages resolved
  objects in a hidden per-writer `.kestrel-quarantine-<pid>-*` directory, publishes loose objects
  only after staging, rolls back quarantine state and batch-published objects on publish failure/
  cancellation, preserves pre-existing objects, refuses non-regular object paths, and cleans stale
  dead-pid quarantine directories. Cancellation threads through push commit/tree/tag collection,
  non-commit tip augmentation, pack building, local fetch collection, and pull checkout mutation
  with rollback; tests cover quarantine rollback/stale cleanup/cancellation and push/checkout
  cancellation. Exact-head engine gate 2,127 (0 failures; KestrelGit 349); merged files identical
  at `eec8fba`. Remaining S9: real-sshd integration, openat/crash-journal hardening, shell Source
  Control wiring.
- **U1d CoreExternalClassifier relocation (#168)**: moved the native external-change parity
  oracle from `Bridge/KestrelEditorHandle.swift` to `Editor/Native/CoreExternalClassifier.swift`,
  dropped the bridge file's unused `KestrelEditor` import, and left behavior/direct
  `NativeEditorDocument.checkExternalChange` production path unchanged. Exact-head app gate: 959
  unit tests (1 existing skip), serial UI 3/3 (after simulator reboot), generic iOS device build
  succeeded; merged files identical at `298cdf9`. `Bridge/KestrelEditorHandle.swift`, `core/`,
  `Frameworks/KestrelCore.xcframework`, and C-ABI artifacts remain pending S11 approval.
- **Ledger completeness A (#169)**: ported remaining Rust tests for Project (37→83 Swift tests,
  78/79 mapped with documented `block_on` omission), Search (65→88 tests, 93/93 mapped), Tasks
  (143→145, 144/144 mapped + tasks-side AoC slices), and LSP (137→142, 137/137 src + 2/2 jdtls
  journeys + 3 real-process stdio simulator journeys). Fixed real bugs in fuzzyTopK eviction,
  matchedText UTF-8 boundaries, BOM stripping, single-file globs, FakeFs/LocalFs/Scan/errno/watch
  semantics (review-verified against Rust). Full engine 2,202 green, daemon 4 green; merged `ffdd613`.
- **S8b SSH & daemon polish (#170)**: added `chacha20-poly1305@openssh.com` (OpenSSH K1/K2/nonce/AAD
  construction verified against OpenSSH source + RFC 8439 vectors + independent OpenSSL POLY1305
  check), bcrypt + AES-CTR/CBC encrypted OpenSSH key import (`ssh-keygen` cross-checked), RSA-SHA2
  userauth with `server-sig-algs` enforcement (no SHA-1), keepalives (poll-deadline driven, typed
  timeout on missed replies), RFC 4253 rekeying (session ID + seqnr preserved, deferred packets,
  identical-cookie duplicate KEXINIT coalesced, `maxPacketLength` 1 MiB cap), bcrypt rounds cap
  100,000; macOS daemon watch → FSEvents (secure context retain/release + queue-drained idempotent
  dispose + stress test); 3 real `kestrel-remote` binary wire e2e suites (daemon gate 7 green, SSH 88,
  KestrelRemote 149). Security review + re-review APPROVE at `c0984be`; merged at `7b6704d`.
- **S9 Source Control cutover & Git parity (#171)**: shell mirror Git engine replaced by KestrelGit
  (typealiases; `LineDiffer` delegates to `KestrelGit.diffTexts`); SourceControlModel routes real
  local/smart-HTTP/SSH fetch/pull/push over pure Swift transports (no Process spawning), Keychain Basic
  auth, fail-closed host-key verifier prompt bridge (exactly-once continuation), async busy/progress/
  cancellation and honest error surfacing. Engine: imara-diff Histogram/Myers/postprocess port, byte
  paths/gitlinks, symlink/lock/checkout hardening. App 972 (1 skip), UI 3/3, device build green;
  combined integration gate at `2f15e28` engine 2,253 / daemon 7 / app 972 / UI 3/3 all green.
- **Pending next slices**: W2-A Buffer/Editor/AoC parity and W2-B Vim engine parity in flight,
  renderer/atlas/rasterizer
  hardening + wrap-aware geometry + Vim/find/syntax single-authority cutover, U4pane extraction +
  U4a–U4d UIKit chrome, U5 UIKit host flip, Buffer/Editor/Vim remaining Rust tests, S10 benchmark
  report + Swift 6 strict mode flip, S11 Rust/XCFramework/C ABI removal (Will approved execution once
  S4–S10 and Rust baselines are complete and green).
