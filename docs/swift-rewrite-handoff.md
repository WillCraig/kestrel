# Swift rewrite handoff (2026-12-23)

Fresh starter brief for the next execution thread. The architecture contract is
[`swift-rewrite-architecture.md`](swift-rewrite-architecture.md); per-module status and known
gaps are in [`swift-rewrite-test-ledger.md`](swift-rewrite-test-ledger.md). The staged UIKit/document/
renderer dispatch map is [`swift-rewrite-uikit-cutover-plan.md`](swift-rewrite-uikit-cutover-plan.md)
(#148).

## Where main stands

`main` contains the Swift engine package, the macOS remote daemon, all green module ports, the
stateful daemon/SSH integrations, and the app-shell bridge cutover.

| PR | What landed |
|---|---|
| [#140](https://github.com/WillCraig/kestrel/pull/140) | `Packages/KestrelEngine` (19 library targets, test targets, `KestrelEngineBench`), `Packages/KestrelRemoteDaemon`, ledger, `.swift-format`, gate/bench/license scripts, local package declaration in `project.yml`. |
| [#142](https://github.com/WillCraig/kestrel/pull/142) | S8 stateful Swift daemon managers + `KestrelSSH` integration into `KestrelRemote`; first S4 bridge migrations (`CoreRecoveryStore`, `CoreFindEngine`, `CoreExternalClassifier`, `CoreTaskProblems`). |
| [#143](https://github.com/WillCraig/kestrel/pull/143) | Remaining S4 shadow-bridge cutover: `SyntaxHighlighter`, `EditorFoldController`, `VimBridge`, `CoreTaskRunner`, `CoreRemoteWorkspace`, live SSH daemon carrier, `KestrelCore`. |

Integration increments:
- [#147](https://github.com/WillCraig/kestrel/pull/147) ported the four remaining C-ABI oracle test
  suites to native Swift APIs (82/82 focused simulator tests passed; device build succeeded).
- [#145](https://github.com/WillCraig/kestrel/pull/145) added the unwired direct-frame Metal
  renderer foundation: build-time shaders, direct `EncodedFrame` vertices, nonblocking triple-buffer
  ring, retained damage/blit recovery, glyph atlas, and 17 focused renderer tests. Production view/
  document wiring, CoreText frame integration, atlas/rasterizer allocation and synchronization work,
  and the full UIKit cutover remain open.
- [#149](https://github.com/WillCraig/kestrel/pull/149) added the CoreText direct frame source:
  real `CGGlyph` IDs and metrics, complete multi-glyph clusters, tab/advance-aware caches and wrap
  maps, control-glyph filtering, and explicit unsupported-fallback spans. Fallback faces are withheld
  rather than rendered with the wrong font; per-face atlas rendering and CoreText-aware display/
  hit-test helpers remain cutover work.
- [#146](https://github.com/WillCraig/kestrel/pull/146) added the pure-Swift smart-HTTP Git fetch
  foundation: pkt-line/ref advertisement and sideband parsing with bounded retained metadata,
  pack v2/v3 and OFS/REF/thin-delta ingestion with memory/depth caps, validated OIDs/commit/tag
  metadata, symlink-safe ref path checks, transactional ref locks/CAS/rollback, redirect/body
  hardening and focused real-fixture tests. Pull, push, SSH/local remotes, HTTP auth, reflog/
  FETCH_HEAD parity, streaming body limits, openat/crash-journal hardening and shell Source Control
  wiring remain open; `Repository.open` still defaults to `UnavailableRemoteTransport`.
- [#150](https://github.com/WillCraig/kestrel/pull/150) added U0 document-state seams: optional
  saved-baseline absence with no-baseline external verdicts, async-save capture/re-baseline race
  handling, and IME marked-text preview/cancel/one-undo commit with fold-state restore and
  composition flushing on folds/save/find/hunks. Remaining cutover follow-up: `NativeEditorDocument`
  facade adoption; the state-hardening items were completed by #155.
- [#151](https://github.com/WillCraig/kestrel/pull/151) added the CoreText-aware engine layout and
  hit-test facade: active frame layout context, caret/selection/firstRect geometry, fold/wrap display
  rows, visible ranges, content size, point/line/column/scalar conversions, line/text access, and
  shell/frame gutter options. Fold-hidden selection coverage, CRLF/cluster snapping, and default
  tab-width synchronization are pinned by 22 layout tests.
- [#152](https://github.com/WillCraig/kestrel/pull/152) added the additive engine frame overlay seam:
  `EditorFrameTheme` shell theme parity, overlay selections/find highlights/problem underlines/gutter
  markers/easymotion labels/caret shapes and Vim colours, shell/frame gutter options, pure frame
  damage metadata (`none`/`fullRedraw`/rects), real CoreText easymotion glyph shaping, and scalar-
  correct CRLF damage snapshots. Legacy frame bytes and KDL1 encoding are unchanged.
- [#153](https://github.com/WillCraig/kestrel/pull/153) added the opt-in per-face glyph identity
  seam: `GlyphFaceIdentity` captures validated CoreText face fields (PostScript name, size, traits,
  matrix, numeric variation axes) with `resolvedFont() -> CTFont?`; shaped glyphs and encoded frames
  can carry fallback faces, and CoreText frame/overlay APIs emit real fallback `CGGlyph`s when
  `perFaceGlyphs` is enabled. Default/legacy frames still withhold fallback spans byte-identically;
  KDL1 rejects non-primary face-tagged frames explicitly.
- [#154](https://github.com/WillCraig/kestrel/pull/154) adopted per-face identity in the direct
  Metal renderer/atlas: font handles are cached by full `GlyphFaceIdentity` + scale, fallback
  faces resolve through `resolvedFont()` with cached failures, vertex encoding switches to each
  glyph's face handle, and unresolvable faces are skipped rather than painted through the primary
  font. Six new app tests cover real CJK/Devanagari fallback vertices, full-identity/scale keys,
  optional variable-font variations, offscreen/live pixel readback, and unresolved-face caching.
  Remaining gaps: `MetalEditorView` still uses the legacy builder/live path (`perFaceGlyphs` not
  enabled there yet), app wiring of layout/overlay/damage, emoji bitmap rasterization, remaining
  shell palette presets, and U1 facade/coordinate cutover.
- [#155](https://github.com/WillCraig/kestrel/pull/155) hardened document state before U1:
  `Editor.buffer`/`foldState`/`wrapMap` are externally read-only with COW snapshot docs; composition
  cancel restores semantic fold state while keeping `foldState.version` monotonic; unchanged
  `setFoldRanges` syntax refreshes no longer commit active compositions; and `captureSaveBytes`/
  `markSaved` flush pending typing undo groups. Nine new hardening tests cover value snapshots,
  reveal/remap/no-op cancel versions, unchanged/changed fold refresh, and save/stale-async undo
  boundaries. Remaining gap: `NativeEditorDocument` adoption and live view wiring.
- [#156](https://github.com/WillCraig/kestrel/pull/156) added the U1a `NativeEditorDocument`
  foundation and minimal `Editor.adoptSavedBaseline(text:)`/`bytes(:)` engine API. The document
  owns exactly one `Editor` with computed text/selection projections, UTF-16 bridges, edit/undo,
  save/dirty/external verdicts, folds, syntax/find hooks, and IME wrappers; no second text/fold/
  undo authority. 5 new engine baseline tests and 16 app document tests pass.
- [#157](https://github.com/WillCraig/kestrel/pull/157) hardened U1b1 `NativeEditorDocument`:
  `@MainActor` confinement; stable `id` with rename-preserving `path`; shell metadata mirroring
  `EditorDocument`; compact `Change` (`path`, `bufferEpoch`, `bufferVersion`, fold version, dirty,
  scalar selection, 1-based caret line/column) and `onChange`; reload/reseed baseline rules and
  metadata updates; strict-UTF-8 no-baseline external parity; and honest engine baseline docs.
  `Change.bufferEpoch` makes clean reloads distinguishable even when the fresh buffer restarts at
  version 0. 25 app tests + 1 engine baseline test pass.
- [#158](https://github.com/WillCraig/kestrel/pull/158) adopted `NativeEditorDocument` as the
  single authority in `EditorWindowModel`: ordered registry + stable-id lookup, reconciled
  `@Published documents` projection, lifecycle/save/recovery/reload/rename/memory-pressure routing
  with frozen baseline rules, native external verdicts (production `CoreExternalClassifier` caller
  removed), and `@MainActor` confinement. Projection preserves large-file version-only dirty state
  and custom equality; late `apply` reseeds carried text with an absent baseline while preserving
  genuinely dirty buffers; debounced recovery IO is generation-checked and main-actor serialized.
  Transitional whole-text `updateText` routes through `NativeEditorDocument.setText` (U1c replaces
  it with command routing); 17 focused model-authority tests. Remaining U1c: `MetalEditorRepresentable`/
  `MetalEditorView` and Vim/find/syntax controller wiring, live per-face frame path, and relocating
  `CoreExternalClassifier` out of the C-ABI bridge file.
- [#159](https://github.com/WillCraig/kestrel/pull/159) added the opt-in pure-Swift local Git
  remote transport: `LocalRemoteTransport` resolves path/`file://` remotes (bare and non-bare)
  without spawning processes and supports fetch, push (accepted-only pack upload, default/custom
  refspecs, forced/delete/tag paths, report parsing) and fast-forward-only pull with conflict-aware
  worktree/index/branch-ref update and rollback. Ref deletion transactions lock and preserve
  `packed-refs`/peeled state; unforced branch pushes fail closed on non-commit objects; push source
  refspec/tag-depth validation and strict `file://` parsing included. 26 `KestrelGit` tests (273
  total); full engine gate 2,047. Default `Repository.open` remains `UnavailableRemoteTransport`;
  SSH/smart-HTTP push-pull/auth/reflog/FETCH_HEAD parity and shell Source Control wiring remain.
- [#160](https://github.com/WillCraig/kestrel/pull/160) completed U1c1 live-view document
  attachment: `MetalEditorRepresentable` now passes the selected `NativeEditorDocument` and
  `MetalEditorView` derives text/caret/selection/undo/IME/clipboard/find/reveal/Vim edits from that
  single authority (no stored view text, local Snapshot undo, duplicate fold `Editor`, or full-text
  binding round-trip). Host change callbacks stay fresh across views/IME/deferred SwiftUI updates;
  IME composition is guarded from Vim snapshots/fold sync; Vim selection survives document
  switches/vimrc loads; observer delivery recomputes fold versions; preview-only edits fail closed;
  accessibility/touch/pointer behavior preserved. 22 cutover tests; app gate 925 tests (1 skip),
  UI 3/3, device build. Remaining U1c2: live CoreText/per-face/per-face frame source with
  overlay/layout adoption; Vim remains on its interim mirror and find/syntax still consume text
  snapshots; relocate `CoreExternalClassifier` out of the bridge file.
- [#161](https://github.com/WillCraig/kestrel/pull/161) completed S9 smart-HTTP push/pull and
  Basic auth: receive-pack discovery/commands/pack upload/response parsing with strict fail-closed
  pkt-line/report-status framing (no raw-text fallback; one status per command; empty-reason `ng`
  rejected; no `packIsEmpty` success inference), shared accepted-only push validation/pack closure
  with `LocalRemoteTransport`, smart-HTTP pull reusing shared fast-forward/worktree rollback, and
  bounded Basic 401 retry/credential-provider get/store with same-origin-only auth, cross-origin
  redirect refusal, one-pass URL userinfo decoding, safe redaction, and Basic-challenge gating.
  Shared helpers refactored into `PushSupport.swift`/`SmartHTTPPushSupport.swift`; 29 new tests
  (KestrelGit 302 total), full engine gate 2,076. Remaining S9: SSH transport, reflog/FETCH_HEAD/
  remote-HEAD parity, streaming HTTP body limits, quarantine/dangling-object cleanup, deeper
  cancellation in pack collection/checkout, and shell Source Control wiring.
- [#162](https://github.com/WillCraig/kestrel/pull/162) completed U1c2 live direct rendering:
  `LiveEditorFrameSource` builds per-face CoreText `EditorFrameRequest`s from the attached
  `NativeEditorDocument` and `MetalEditorView` presents direct `EncodedFrame`s through
  `MetalEditorRenderer`/per-face atlas on the normal path (no KDL1 encode/decode or legacy
  renderer; legacy path only for direct-init fallback/parity tests). Review rounds fixed
  horizontal-scroll content clipping (`EditorFrameOptions.contentWidth`), engine-metric row/advance
  translation for leading/non-Menlo fonts, retry of dropped/backpressured frames, full-viewport
  hidden-fold selection geometry, wrap guard/documentation, non-ASCII overlay/syntax mapping, and
  `primeCoreTextLayout`/`showPrimarySelection` contracts. 14 live-frame tests + 2 engine tests;
  engine gate 2,080 (KestrelEditor 216), app gate 939 tests (1 skip), UI 3/3, device build.
  Remaining: builder-based geometry/hit-test/content-size/touch/accessibility (U3), emoji/bitmap
  rasterization, single-page atlas reset/rasterizer hardening, Vim mirror/find/syntax snapshot
  migration, and `CoreExternalClassifier` relocation.
- [#163](https://github.com/WillCraig/kestrel/pull/163) completed U3 interaction geometry
  migration: `EditorGeometryAdapter`/`EditorGeometrySupport`/`EditorGraphemeMap` drive
  caret/selection/first rects, hit-testing, content size, scroll clamping, touch/pointer planners,
  loupe/handles/hover, reveal, UITextInput, Vim fold/goal-column geometry, and accessibility from
  the engine layout facade instead of shell `EditorFrameMetrics`/builder helpers; public view
  caret/selection APIs remain Character-indexed with explicit scalar/UTF-16/grapheme boundary
  conversion. Review rounds fixed Character-vs-scalar columns for reveal, accessibility, spoken
  diagnostics and status bar (`NativeEditorDocument.Change.caretColumn`), cached CTFont, identity
  cache clearing, wrap guard at attach (removed getter mutation), fold-inset clamping, and
  Vim/wide-line parity. 19 geometry-adapter tests + 1 native change-column test; app gate 959
  tests (1 skip), UI 3/3, device build. Remaining U3/U2 gaps: wrap-aware interaction geometry and
  guarded wrap, emoji/bitmap rasterization, atlas/rasterizer hardening, legacy builder edit
  damage/syntax line mapping/fallback, Vim mirror/find/syntax snapshot migration, and
  `CoreExternalClassifier` relocation.
- [#164](https://github.com/WillCraig/kestrel/pull/164) added the opt-in pure-Swift SSH Git
  transport: `SSHRemoteTransport`/`GitSSHRemoteTransport` uses `KestrelSSH` channels with no
  process spawning; resolves `ssh://`/scp-like/named remotes; maps `RemoteOptions.ssh` to
  OpenSSH PEM identity and fail-closed SHA-256 host-key verification; streams upload-pack/
  receive-pack fetch, push (shared fail-closed validation/pack/report-status) and pull
  (shared `finishLocalPull` rollback) with chunked sends, deadlines, cancellation bounds, stderr
  tails and channel/session cleanup. Shared `AdvertisementStreamDecoder`/`UploadPackStreamDecoder`
  support SSH streaming and smart HTTP; first-line-only capability framing fixed for receive-pack.
  19 scripted fake-channel tests with real local git fixtures (KestrelGit 321 total); full engine
  gate 2,099. Follow-ups: avoid double copy in HTTP upload-pack decoder, clamp huge-timeout
  Durations, check host/port fields in verifier adapter, decoder flush-boundary edge, buffered
  receive-pack response, real-sshd integration; reflog/FETCH_HEAD/remote-HEAD parity, streaming
  HTTP body limits, quarantine cleanup and shell Source Control wiring remain.
- [#165](https://github.com/WillCraig/kestrel/pull/165) completed S9d transport side-effect parity
  and #164 decoder/SSH hardening: shared fetch finalization for HTTP/local/SSH writes Git-compatible
  atomic, symlink-safe `FETCH_HEAD` (merge/not-for-merge ordering, branches/tags, up-to-date and
  empty-remote rules) and updates named-remote `refs/remotes/<remote>/HEAD` only from advertised
  `HEAD`/fallback OID targets whose branch is mapped by configured fetch refspecs; transactional
  fetches, pulls, branch create/delete and local push deletions write reflogs honoring
  `core.logAllRefUpdates`/existing/bare rules, with rollback cleanup and aggregated post-commit
  failure surfacing. Review fixes redact URL authority credentials from `FETCH_HEAD`/URL reflog
  labels, stage temp files outside `refs/` with stale cleanup and transient-name filtering, bound
  forced-fetch ancestry walks with cancellation, revert pull branch refs when post-commit logging
  fails, and refuse non-regular/symlinked reflogs and parents. Decoder/SSH hardening removes an
  upload-pack copy, handles flush/split-raw-pack boundaries, requires sideband flush completion,
  clamps huge timeouts, asserts host/port in the verifier adapter and ignores non-stderr extended
  data. Added 20 focused tests (15 `FetchParityTests`, 5 `TransportHardeningTests`; KestrelGit 341),
  full engine gate 2,119 across 19 targets. Remaining S9: streaming HTTP body limits,
  quarantine/dangling cleanup, deeper cancellation in pack collection/checkout, optional real-sshd
  integration, openat/crash-journal hardening and shell Source Control wiring.
- [#166](https://github.com/WillCraig/kestrel/pull/166) streamed smart-HTTP responses through a
  `URLSessionDataDelegate` collector instead of whole-body `dataTask` buffering; declared
  `Content-Length` and delivered chunks are checked incrementally against `maxResponseBytes`
  (configurable on `SmartHTTPRemoteTransport`), overflowing responses cancel before full buffering,
  and auth-challenge/redirect/cancellation semantics are preserved. Added chunked-response test
  server support and 4 `HTTPStreamingTests` (ordered chunk assembly, Content-Length rejection,
  streaming overflow early abort, mid-body cancellation; KestrelGit 345, full engine 2,123).
  Remaining S9: quarantine/dangling cleanup, deeper cancellation in pack collection/checkout,
  optional real-sshd integration, openat/crash-journal hardening and shell Source Control wiring.
- [#167](https://github.com/WillCraig/kestrel/pull/167) added quarantine/dangling cleanup and
  deeper S9 cancellation: pack ingestion stages resolved objects in a hidden per-writer quarantine
  directory, publishes loose objects only after staging, and rolls back quarantine state plus
  batch-published objects on publish failure/cancellation while preserving pre-existing objects and
  refusing non-regular object paths; stale dead-pid quarantine directories are cleaned best-effort.
  Cancellation now threads through push object/tree/tag collection, non-commit tip augmentation,
  pack building, local fetch collection, and pull checkout mutation with rollback (plain checkout
  cancels safely in preflight). Added quarantine rollback/stale-cleanup/cancellation and push/
  checkout cancellation tests (KestrelGit 349, full engine 2,127). Remaining S9: optional real-sshd
  integration, openat/crash-journal hardening and shell Source Control wiring.
- [#168](https://github.com/WillCraig/kestrel/pull/168) relocated the native
  `CoreExternalClassifier` parity oracle from `Bridge/KestrelEditorHandle.swift` to
  `Editor/Native/CoreExternalClassifier.swift` and dropped the bridge file's unused KestrelEditor
  import; classification behavior is unchanged and production documents continue to call
  `NativeEditorDocument.checkExternalChange(diskBytes:)`. App gate: 959 unit tests (1 existing skip),
  serial UI 3/3, device build; `Bridge/KestrelEditorHandle.swift` and all Rust/C-ABI artifacts remain
  in place pending S11 approval.
- [#169](https://github.com/WillCraig/kestrel/pull/169) completed Ledger completeness A:
  `KestrelProject` 83 tests (78/79 Rust tests mapped; only Rust `block_on` executor plumbing omitted),
  `KestrelSearch` 88 tests (93/93 mapped), `KestrelTasks` 145 tests (144/144 mapped + tasks-side AoC
  slices), `KestrelLsp` 142 tests (137/137 src + 2/2 jdtls journeys in-memory + 3 real-process python3
  stdio simulator journeys). Fixed real bugs in fuzzyTopK eviction, UTF-8 match boundaries, BOM strip,
  single-file glob filtering, FakeFs/LocalFs errno/symlink/temp/watch semantics and Scan ignore
  precedence. Full engine 2,202 passed (0 failures), daemon 4 passed. Remaining follow-up: add
  cross-module test-target deps for full Editor/Vim/Terminal AoC journey assertions.
- [#170](https://github.com/WillCraig/kestrel/pull/170) completed S8b SSH + daemon polish:
  `chacha20-poly1305@openssh.com` (verified against OpenSSH source, RFC 8439 vectors and OpenSSL
  cross-check), encrypted OpenSSH keys (bcrypt + AES-CTR/CBC, real `ssh-keygen` tests), RSA-SHA2
  userauth with `server-sig-algs` (SHA-1 excluded), keepalives and client/server rekeying (session ID
  and sequence numbers preserved); macOS daemon watch moved to FSEvents with hardened lifetime and
  serialized disposal; 3 real-binary wire e2e test suites (daemon gate now 7 green, KestrelSSH 88,
  KestrelRemote 149). Security review + re-review approved; combined engine gate at `7b6704d`
  verified 2,233 passed (0 failures).
- [#171](https://github.com/WillCraig/kestrel/pull/171) cut shell Source Control over to `KestrelGit`:
  deleted shell mirror `GitRepository`/`GitIndex`/`GitObjectStore`/`GitIgnore` (typealiases + thin
  `LineDiffer` wrapper over `KestrelGit.diffTexts`), wired real local/smart-HTTP/SSH fetch/pull/push
  (Keychain Basic credentials, fail-closed host-key prompt bridge, off-main-actor work, progress/busy/
  cancellation and honest error outcomes), and ported imara-diff Histogram/Myers/postprocess hunk
  parity, lossless byte-path/gitlink handling and symlink/lock/checkout hardening. Gates: app 972
  passed (1 skip), UI 3/3, device build; combined integration gate at `2f15e28` passed engine 2,253,
  daemon 7, app 972 (1 skip), UI 3/3, device build, licenses. `KestrelGit` package product added to
  `project.yml`.

The app target (`project.yml`) now links these local `KestrelEngine` products:
`KestrelBuffer`, `KestrelProject`, `KestrelEditor`, `KestrelSyntax`, `KestrelTheme`,
`KestrelTasks`, `KestrelVim`, `KestrelRemoteProto`, `KestrelRemote`, `KestrelSSH`, `KestrelGit`.
It still links `Frameworks/KestrelCore.xcframework` pending S11. The C-ABI
`KestrelEditorHandle` has no callers and no longer houses the native `CoreExternalClassifier`
(relocated in #168); its source file and C-ABI/XCFramework artifacts are retained only until S11
approval.

## What runs on the Swift engine now

### Engine modules (`Packages/KestrelEngine`)

All 19 library targets are ported and green (see the ledger for per-module test counts and gaps):

`KestrelBuffer`, `KestrelTheme`, `KestrelSettings`, `KestrelText`, `KestrelRender`,
`KestrelCommands`, `KestrelProject`, `KestrelSearch`, `KestrelRegex`, `KestrelEditor`,
`KestrelSyntax`, `KestrelVim`, `KestrelLsp`, `KestrelRemoteProto`, `KestrelSSH`,
`KestrelRemote`, `KestrelTasks`, `KestrelGit`, `KestrelTerminal`.

Highlights:
- `KestrelSyntax`: vendored tree-sitter 0.25.10 + 8 MIT grammars, byte-identical queries/fixtures,
  parser/highlighter/folds/indent/outline/Blood fallback/incremental scheduler.
- `KestrelVim`: 289 XCTests + 599/599 corpus replay cases. Jump/change-list stepping, page-line
  counts, Insert `<C-o>` resume, and pending-mark/typed-count status accessors were fixed to match
  pinned core behavior (#143).
- `KestrelRemote` / `KestrelSSH`: pure CryptoKit SSH-2, stateful daemon managers
  (`Exec`/`PTY`/`LSP`/`DaemonFs`/watch/`Search`/v2 mutations), framed `DaemonChannel`,
  bootstrap/upload/version pairing, host-key verifier bridge with fail-closed prompt, backoff.
- `KestrelTasks`: `TaskRunner` pure state machine plus public `parseTaskSpecJSON` (#143).
- `KestrelRemoteDaemon`: macOS-only `kestrel-remote` binary with CLI, token/roots/capability/
  protocol gates and bounded EOF shutdown.

### App shell (`Sources/Kestrel`)

Migrated paths now own Swift-engine state instead of C-ABI handles:
- `Bridge/CoreRecoveryStore.swift` → `KestrelProject.RecoveryStore`.
- `Bridge/CoreFindEngine.swift` → `KestrelEditor` find/replace.
- `CoreExternalClassifier` → `KestrelEditor.Editor` dirty/external tracking.
- `Bridge/CoreTaskProblems.swift` → `KestrelTasks.parseProblems`.
- `Editor/Render/SyntaxHighlighting.swift` → `KestrelSyntax` + `KestrelTheme`.
- `Editor/Folds/EditorFoldController.swift` → native `KestrelEditor.Editor` + `KestrelSyntax` folds.
- `Editor/Vim/VimBridge.swift` → `KestrelVim.VimState`.
- `Bridge/CoreTaskRunner.swift` → `KestrelTasks.TaskRunner`.
- `Bridge/CoreRemoteWorkspace.swift` → `KestrelRemoteProto` framing/types.
- `Remote/SSHRemoteFrameChannel.swift` live carrier → `KestrelSSH`/`KestrelRemote`.
- `Bridge/KestrelCore.swift` → `KestrelBuffer.Buffer` (inspector version string is `0.1.0-swift`).

No test suite still uses `KestrelEditorHandle` after #147. Its source file remains because it also
contains the native `CoreExternalClassifier`, which `EditorWindowModel` still calls. Keep the file
and XCFramework until that wrapper is relocated and S11 is approved. The production editor surface
is still the existing SwiftUI + `MetalEditorRepresentable` shell, not the architecture §6 native
UIKit/Metal surface.

## Verification at this handoff

Run from repo root; local gates are authoritative because CI is paused. Use
`shlock -f /tmp/kestrel-shell-gate.lock -p $$` around heavy `xcodebuild` runs.

```bash
# Fast package gate (~2 min, warnings-as-errors on engine sources)
swift test --package-path Packages/KestrelEngine

# Daemon package gate
swift test --package-path Packages/KestrelRemoteDaemon

# App device build (needs the device slice of Frameworks/KestrelCore.xcframework)
xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO

# Simulator unit tests (needs the simulator slice; see below)
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination 'platform=iOS Simulator,id=<booted-sim-udid>' \
  -configuration Debug CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests

# Serial UI smoke suite
xcodebuild test ... -only-testing:KestrelUITests
```

Latest recorded results:
- Base engine gate: **1,844 XCTest methods passed, 0 failures** across 19 test targets, plus
  **599/599** Vim corpus replay cases.
- #149 combined integration engine gate: **1,865 XCTest methods passed, 0 failures** across 19
  targets (KestrelText 98, KestrelEditor 121), plus the Vim corpus.
- #146 full engine gate at reviewed head: **1,900 XCTest methods passed, 0 failures** across 19
  targets (KestrelGit 247), plus the Vim corpus.
- Combined integration engine gate on `50a1918` (with #145/#147/#148/#149/#146 merged):
  **1,921 XCTest methods passed, 0 failures** across 19 targets, plus the Vim corpus.
- #150 clean full engine gate at reviewed head: **1,889 XCTest methods passed, 0 failures** across
  19 targets (KestrelEditor 145).
- Combined integration gate on `7678f90` (all merged slices through #150):
  **1,945 XCTest methods passed, 0 failures** across 19 targets, plus the Vim corpus.
- #151 exact-head full engine gate at `1530bf4`: **1,967 XCTest methods passed, 0 failures**
  across 19 targets (KestrelEditor 167); merged package tree verified identical at `07e06a4`.
- #152 exact-head full engine gate at `5cf2426`: **1,992 XCTest methods passed, 0 failures**
  across 19 targets (KestrelEditor 191, KestrelRender 10); merged package tree verified identical
  at `6f02efe`.
- #153 exact-head full engine gate at `ad91b65`: **2,006 XCTest methods passed, 0 failures**
  across 19 targets (KestrelText 103, KestrelEditor 197, KestrelRender 13); merged package tree
  verified identical at `7a8b91d`.
- #154 exact-head app gate at `5a08e29`: **859 KestrelTests passed, 1 existing skip, 0 failures**
  (including 23/23 direct-renderer tests; focused 35/35); serial UI **3/3 passed** after one
  `FoldsUITests` simulator flake reran green; generic iOS device build succeeded; merged app tree
  verified identical at `e208a9f`.
- #155 exact-head full engine gate at `cb474af`: **2,015 XCTest methods passed, 0 failures**
  across 19 targets (KestrelEditor 206, DocStateHardeningTests 9); merged package tree verified
  identical at `a12a847`.
- #156 exact-head gates at `4617242`: engine **2,020/2,020** (KestrelEditor 211, 5 baseline tests);
  app **875 KestrelTests passed, 1 existing skip, 0 failures** (including 16 NativeEditorDocument
  tests); serial UI **3/3 passed**; generic iOS device build succeeded; merged files verified
  identical at `0f83fc5`.
- #157 exact-head gates at `dd27a015`: engine **2,021/2,021** (KestrelEditor 212); app
  **884 KestrelTests passed, 1 existing skip, 0 failures** (25 NativeEditorDocument tests); serial
  UI **3/3 passed**; generic iOS device build succeeded; merged files verified identical at
  `f5e9135`.
- #158 exact-head gates at `e0a52ec`: app **903 KestrelTests passed, 1 existing skip, 0 failures**
  (17 EditorWindowModelDocumentTests, 27 NativeEditorDocumentTests); serial UI **3/3 passed**;
  generic iOS device build succeeded; merged files verified identical at `774ada2`.
- #159 exact-head gate at `92d84f6`: engine **2,047/2,047** across 19 targets (KestrelGit 273,
  26 `LocalRemoteTransportTests`); merged files verified identical at `b146aa7`.
- #160 exact-head gates at `7b475ee`: app **925 KestrelTests passed, 1 existing skip, 0 failures**
  (22 MetalEditorDocumentCutoverTests); serial UI **3/3 passed**; generic iOS device build
  succeeded; merged files verified identical at `7677cd1`.
- #161 exact-head gate at `9f5a5f5`: engine **2,076/2,076** across 19 targets (KestrelGit 302);
  merged files verified identical at `b1a9326`.
- #162 exact-head gates at `a68c592`: engine **2,080/2,080** (KestrelEditor 216); app
  **939 KestrelTests passed, 1 existing skip, 0 failures** (14 MetalEditorLiveFrameTests); serial
  UI **3/3 passed**; generic iOS device build succeeded; merged files verified identical at
  `1634949`.
- #163 exact-head gates at `f2568e5`: app **959 KestrelTests passed, 1 existing skip, 0 failures**
  (19 EditorGeometryAdapterTests, 28 NativeEditorDocumentTests); serial UI **3/3 passed**; generic
  iOS device build succeeded; merged files verified identical at `23de6a5`.
- #164 exact-head gate at `0181510`: engine **2,099/2,099** across 19 targets (KestrelGit 321,
  19 SSHRemoteTransportTests); merged files verified identical at `735e8c2`.
- `swift test --package-path Packages/KestrelRemoteDaemon`: 4 binary stdio integration tests pass
  (CLI/startup errors, token gate, session journey, capability/protocol gates, EOF shutdown).
- App simulator `KestrelTests`: **836 passed, 1 existing skip, 0 failures**.
  Focused bridge suites all green: Vim 79, Syntax 28, Folds 37, Theme 34, TaskRunner/CoreTaskRunner
  71, Remote workspace/client 45, SSH carrier 18, CoreRemoteWorkspace 8.
- #147 native oracle migration: **82/82 focused simulator tests passed** (Find 35, Core 7,
  Syntax 28, Unsaved Changes 12), 0 failures; generic iOS device build succeeded.
- #145 direct renderer: **853 app simulator tests passed, 1 existing skip, 0 failures**, including
  **17/17** direct-renderer tests; serial UI rerun **3/3 passed** and generic iOS device build
  succeeded.
- App simulator `KestrelUITests`: **3/3 passed** (Folds, Smoke, Scratchpad journey).
- App device build (`generic/platform=iOS`, `CODE_SIGNING_ALLOWED=NO`): succeeds.
- `scripts/check-vendored-licenses.sh`: passes.

### Simulator vs device XCFramework slice

The checked-in XCFramework is gitignored and is restored to the **device-only** slice at
handoff. Running simulator tests against the C ABI oracle requires the simulator slice:

```bash
# Back up device slice, build simulator-only slice, run tests, then restore device slice
cp -R Frameworks/KestrelCore.xcframework /tmp/KestrelCore-device-backup.xcframework
KESTREL_CORE_SIM_ONLY=1 scripts/build-core-xcframework.sh
# ... run xcodebuild test ...
rm -rf Frameworks/KestrelCore.xcframework
cp -R /tmp/KestrelCore-device-backup.xcframework Frameworks/KestrelCore.xcframework
rm -rf /tmp/KestrelCore-device-backup.xcframework
```

Rebuilding from `core/` takes ~1.5–2 minutes after clean; always delete `core/target`,
`Packages/*/.build`, and Kestrel DerivedData before finishing (do not commit generated
`Kestrel.xcodeproj` or `Info.plist`).

## Remaining work, in recommended order

### 1. S4 — native Metal editor surface + UIKit shell cutover (largest remaining slice)

The bridge layer is done; the production surface still follows the old shell. Use the staged
U0–U6 ownership and gate plan in `docs/swift-rewrite-uikit-cutover-plan.md` (#148). The baseline/IME
(#150), layout/hit-test (#151), frame overlay/theme/damage (#152), per-face glyph identity (#153),
direct renderer/atlas per-face adoption (#154), document-state hardening (#155), the
`NativeEditorDocument` foundation (#156) and hardening (#157), U1b2 `EditorWindowModel` authority
adoption (#158), U1c1 `MetalEditorView`/`MetalEditorRepresentable` document attachment (#160),
U1c2 live direct CoreText/per-face frame rendering (#162), and U3 interaction
geometry/touch/pointer/accessibility migration onto the engine layout facade (#163) are in place;
next work is wrap-aware interaction geometry, emoji/bitmap rasterization and atlas/rasterizer
hardening, deeper Vim/find/syntax-controller snapshot migration, and U4+ UIKit chrome/scene cutover
(`CoreExternalClassifier` was relocated out of the C-ABI bridge file in #168).

- New `MetalEditorView` (`UIView` + `CAMetalLayer`) backed directly by `KestrelEditor.Editor`.
  Implement `UITextInput`/`UIKeyInput`/`UITextInputTraits` over the cached UTF-16↔char bridge,
  `MarkedTextState`, hardware keymap via `KestrelCommands`, touch/pointer planners, selection
  handles, Pencil hover, accessibility (`UIAccessibilityReadingContent`, rotors, announcer), and
  large-file banner/policy.
- New Metal renderer: `KestrelRender` frame primitives → vertices; precompiled `.metal` shaders;
  triple-buffered ring; retained backing texture + row/scroll damage; glyph atlas keyed by
  `(CTFont, CGGlyph, scale)`; `CADisplayLink` in `.common` modes with 60/120 Hz frame range and
  dirty-frame pause; no per-frame allocations and no SwiftUI in the surface.
- Move editor-adjacent chrome to UIKit (window/scene host, sidebar, toolbar, inspector, find bar,
  run panel, source-control panel, remote panels, palette, status bar). Preserve accessibility
  identifiers, toolbar tiers, sheets/alerts, multi-window/Split View/Slide Over/external display/
  drag-drop/scene restoration behavior, and existing `SceneLogicTests`/
  `EditorToolbarPolicyTests`.
- Preserve persisted keys/settings migration: `kestrel.editorSettings.v1`, `kestrel.vim.enabled`,
  vimrc bookmarks, recents, scene restoration, scratchpad session, and shell limits in
  architecture §6.7/§7.3.
- The four C-ABI oracle test files are ported onto Swift APIs (#147), and the native
  `CoreExternalClassifier` moved out of `Bridge/KestrelEditorHandle.swift` (#168). Any
  Rust/XCFramework/C-ABI deletion still requires S11 approval.

### 2. S9 — git remote transport + Shell Source Control parity (D5 gate before S11)

- `KestrelGit` has bounded smart-HTTP fetch (#146), opt-in pure-Swift local-path/`file://` fetch,
  push and fast-forward pull (#159, bare/non-bare, conflict-aware worktree rollback,
  packed-refs-deletion safety), smart-HTTP push/pull + Basic authentication (#161, strict
  fail-closed report-status, shared push validation/packing, same-origin auth and redirect
  hardening), and opt-in pure-Swift SSH fetch/push/pull over `KestrelSSH` channels (#164,
  ssh/scp URLs, PEM key + host-key verification, streaming decoders, shared push/pull helpers), plus
  shared `FETCH_HEAD`/remote-HEAD/reflog parity across transports and decoder/SSH hardening (#165,
  bounded forced-fetch ancestry, credential redaction, temp staging outside `refs/`, post-commit
  reflog failure surfacing). #166 streams smart-HTTP responses with incremental `maxResponseBytes`
  enforcement instead of buffering full bodies; #167 adds quarantine/dangling cleanup for pack
  object writes and deeper cancellation through pack collection/checkout. Package `Repository.open`
  default remains `UnavailableRemoteTransport` for source compatibility, but the shell Source Control
  model now routes real local/HTTP/SSH transports and no longer uses the mirror Git engine (#171).
- Complete remaining remote Git I/O polish: optional real-sshd integration,
  openat/crash-journal hardening, and shell Source Control wiring. Port the remaining
  Rust `core/crates/git/src/transport.rs` behavior
  without spawning processes on iOS. Local transport documents non-bare refs-only push (no
  worktree/index update or `receive.denyCurrentBranch`); SSH keys are limited to KestrelSSH-supported
  OpenSSH PEM Ed25519/ECDSA (encrypted/RSA user keys remain S8 gaps).
- Wire `KestrelGit` into `Sources/Kestrel/SourceControl/`, replacing the shell mirror repository
  types and `UnavailableRemoteTransport`; port the remaining shell source-control tests/fixtures.
- Terminal shell integration, remaining scratchpad/scenes/accessibility parity, and migrating
  shell find/project search (`Sources/Kestrel/Search`, `CoreFindEngine`) fully onto
  `KestrelEditor` find + `KestrelSearch`/`KestrelRegex`.

### 3. S8 — remaining SSH and daemon polish

- ChaCha20-Poly1305, bcrypt/AES encrypted OpenSSH keys, RSA-SHA2 userauth, keepalives and rekeying
  landed in #170 (security-reviewed). Narrow optional extras only if needed: classic DH group KEX,
  encrypted PKCS#8 / legacy PEM encryption, `chacha20` `openssh-key-v1` container cipher (all fail
  closed with typed errors today).
- Loopback in-process fake-server e2e and real `kestrel-remote` binary wire e2e landed (#170);
  daemon watch now uses FSEvents on macOS (polling fallback). Optional real `sshd` interop beyond
  loopback harness remains a nice-to-have; host-key prompt UX integration in shell Source Control
  is tracked with S9 Source Control wiring (#171).

### 4. Remaining gaps in landed modules (see ledger)

- `KestrelVim`: surround tags, fold-hidden motion stepping/remap bridge to `KestrelEditor`, full
  advanced `:s`/`:g`/`:normal`/`:echo`, marks adjusted through edits, per-language smart indent,
  editor transaction/undo-tree bridge, `VimKeyPlanner` shell routing, remaining Rust
  integration/property tests. Vim search still uses Foundation regex instead of `KestrelRegex`.
- `KestrelGit`: optional real-sshd integration, openat/crash-journal hardening, non-UTF-8
  worktree paths/gitlinks, histogram diff parity for ambiguous hunk attribution.
- `KestrelEditor` (216/240 ported) and `KestrelBuffer` (69/89 ported): remaining Rust
  property/fold integration and buffer tests (Project 78/79 and Search 93/93 completed in #169).
  `Buffer` keeps its chunk-directory COW rope; profile against Rust budgets and consider persistent
  B+ tree/arena optimization if needed. Add cross-module AoC integration test-target deps to
  `KestrelTasksTests` for the full Editor/Vim/Terminal journey assertions deferred from #169.
- `KestrelRemoteDaemon`: real-binary wire/daemon e2e landed in #170; host-key prompt integration in
  shell Source Control is part of S9 Source Control wiring (#171).
- `KestrelEngineBench` / S10: run the full benchmark matrix against Rust baselines on the same
  machine (frame times, memory, startup, 100k-line device run), record raw numbers and regressions
  honestly; device measurements on iPad Air 4 (60 Hz) still required.
- `KestrelSyntax`: two inverted-range Rust assertions adapted (Swift `Range` cannot be reversed);
  keep `check-vendored-licenses.sh` passing when touching `CTreeSitter`.
- Test-target fixture `exclude`/resources warnings in `Package.swift` are harmless cleanup.

### 5. S10 — benchmark report + Swift 6 strict concurrency

- Produce the Rust vs Swift benchmark report across architecture §8 workloads (frame times,
  memory, startup, 100k-line device run).
- Flip engine/daemon package targets from Swift 5 language mode to Swift 6 strict concurrency
  (D6), fixing warnings/errors and keeping tests/benches green.

### 6. S11 — Rust removal proposal (separate PR, requires Will's explicit approval)

Only after S4–S10 are green and git transport has landed:
- Delete `core/`, `Frameworks/KestrelCore.xcframework`, `Sources/Kestrel/Bridge/*`, and the
  core build scripts; update `project.yml`, README/CONTRIBUTING/LICENSING; regenerate the Xcode
  project; run the full local gate (units + serial UI smoke + strict accessibility audit on an
  iPad simulator).
- Approval status: Will granted explicit S11 approval on 2026-12-23 ("if you feel it is time, then
  you could delete the rust") conditioned on coordinator judgment — coordinator policy is to run S11
  as a separate PR only AFTER S4–S10 are green and Rust benchmark baselines/test ports are captured
  (so Rust ground truth is preserved until parity is proven).

## Environment, conventions, and starting checklist

1. Read `docs/swift-rewrite-architecture.md` and `docs/swift-rewrite-test-ledger.md`.
2. Work from a clean `main`; create and push an integration branch (for example
   `rewrite/swift-core-next`) before starting. Commit and push WIP early and often; PR slices into
   `main` and merge with `--delete-branch` once app + package + focused app tests are green.
3. Environment: macOS/Xcode toolchain as in architecture §12.1; `gh` is authenticated as
   `WillCraig`; CI is paused. Check free disk before heavy builds (stay above ~20 GiB), clean
   `core/target`, package `.build`, and Xcode DerivedData.
4. Fast gate first: `swift test --package-path Packages/KestrelEngine` (warnings-as-errors).
5. For app simulator tests, build the simulator XCFramework slice only after backing up the
   device slice (see commands above), then restore it and verify the device build.
6. Never commit generated `Kestrel.xcodeproj` / `Info.plist`, build artifacts, or secrets.
7. Do not settle/archive/hide T3 threads except by Will's explicit instruction. End reports with
   the required hygiene line (`branch | commit | pushed | PR | worktree path + safe-to-remove`).
