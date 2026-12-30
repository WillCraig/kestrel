# Kestrel office-appliance plan

- Branch: `harness/office-appliance` (from `origin/main` @ `396bf1c9`, 2026-12-30)
- Coordinator: GLM 5.3 (T3 Code session); implementers: DeepSeek delegates.
- One branch, one major push, one PR. Will reviews; the PR is NOT self-merged.
- Status lives in "Phase status" at the bottom; keep it updated every phase so a
  fresh session can resume from this file + `git log` alone.

## 0. Mission (one paragraph)

Kestrel stops trying to be a general developer editor. It becomes a personal
office appliance: Will opens his iPad in the office, connects over Tailscale
to his Mac host daemon, edits Advent of Code / LeetCode files with (mostly)
Vim, gets LSP suggestions, presses ⌘R, reads output, done. Everything that
does not serve that loop is deleted or frozen. Success = that loop is proven
in the simulator by agents and on the real iPad by Will (human gate, §7).

## 1. Rules that bind every agent

- Branch: `harness/office-appliance`, created from `origin/main` in your
  assigned worktree. Never work on `main`. Record starting HEAD SHA.
- Read `AGENTS.md` and `README.md` first. Testing map (from AGENTS.md):
  engine `scripts/dev.sh engine <filter>` (no sim); app unit
  `scripts/dev.sh unit <filter>` (one test, gate iPad); UI
  `scripts/dev.sh ui <filter>`; compile-only `scripts/dev.sh build`;
  final gate `scripts/test-gate.sh all`. Heavy jobs are serialized Mac-wide
  via `scripts/with-apple-job-lock.py` — one at a time, never parallel UI
  tests. Batch related fixes before retesting. Format only changed lines.
  Flake rule: rerun only that test once on same build; same failure ×2 → stop,
  inspect artifacts, coordinator reassesses.
- Check disk first (`df`). Under 20 GiB free: clean your own artifacts or stop
  and report.
- Commit per sub-phase (bisectable history; deletions are their own commits).
  Push after every phase commit — WIP pushes are expected. Suggested subjects:
  `feat(editor): auto-pair brackets (office-appliance P1)`,
  `feat(lsp): caret completion popup (office-appliance P2)`,
  `chore(ipad): remove DAP/debug (office-appliance P3A)`, etc. Body line:
  `Phase N of docs/office-appliance-plan.md.`
- Never commit secrets/tokens/Keychain exports, generated
  `Kestrel.xcodeproj`/`Info.plist` (gitignored; run `xcodegen generate` if
  `project.yml` changes), `.build/`, DerivedData. No new dependencies without
  coordinator approval; permissive licenses only (`LICENSING.md`).
- NO Zed code, ever — no copying/translating/paraphrasing Zed source, tests,
  or query files. Ideas only.
- Coordinator-only files (implementers propose changes, coordinator applies):
  `Packages/KestrelEngine/Package.swift`, `project.yml`, `README.md`,
  `Sources/Kestrel/Scenes/EditorWindowView.swift`,
  `Sources/Kestrel/Editor/Render/MetalEditorView.swift`.
- An implementer is never "done" without gate output. Return format per packet:
  summary, files touched, tests run with counts, known risks, grep evidence.
- Stop-and-report triggers (do not improvise): inventory mismatch >20%;
  same gate failure ×2; a deletion touches consumers you cannot explain;
  transport spike (§3.2) fails for a security reason; scope wants to grow.

## 2. Baseline inventory (verified 2026-12-30 on main 396bf1c9 — re-verify, don't trust blindly)

Total ~143k lines Swift. Relevant sizes (prod lines / files):

- Keep core: Editor app 18,750/44 · KestrelEditor 8,839 · KestrelBuffer 1,362 ·
  KestrelText 2,969 · KestrelSyntax 3,353 · KestrelTheme 1,075 ·
  KestrelVim 15,162/20 (FREEZE feature work) · KestrelLsp 7,523 ·
  Remote app 7,968/22 · KestrelRemote (daemon+client pure) 7,010 ·
  KestrelRemoteProto 2,124 · Tasks app 4,740 + KestrelTasks 2,841 (narrow, §2) ·
  Terminal app 1,165 + KestrelTerminal 1,139 (FREEZE, escape hatch) ·
  Scratchpad 938 · Workspace 2,370 · Search app 2,093 (in-file find KEPT;
  project-search panel is P3D-optional; KestrelSearch engine 1,866 KEPT — ⌘P needs it) ·
  Accessibility 1,365 + Perf 728 (FREEZE, too small to risk deleting) ·
  Settings 660 + KestrelSettings 2,481 (FREEZE) · Commands 633 + KestrelCommands 2,388.
- Delete: Debug app 4,093/10 + engine `Dap.swift`/`DaemonDap.swift`
  (in `KestrelRemote/`) + DAP in proto `Messages.swift`/`Handshake.swift` (P3A) ·
  SourceControl app 3,072/11 + KestrelGit engine 15,517/29 (P3B) ·
  KestrelSSH engine 6,448/15 + SSH UI in Remote (P3C, transport decision) ·
  legacy render `EditorFrameBuilder.swift` 1,202 + `DisplayListCodec.swift` 523 +
  `MetalDisplayListRenderer.swift` 421 (P3E optional — `Theme`/`splitLines`
  types from EditorFrameBuilder are used in Settings/Scenes/Tasks, extract first).
- Split panes DO NOT EXIST. Nothing to delete; do not build.
- Open issues: #190 (real iPad check — stays open as human gate) · Blood ports
  #224–233, #243 · concurrency/SwiftUI refactors #235–242 · cache #263 (all
  freeze/close in P4). Issues #182–185 are CLOSED (2025-12-25); README "Known
  limits" text calling them in-progress is stale — fix in P4 by verifying each
  claim against code, not by copying this plan.

Already-built plumbing to REUSE (do not reinvent):

- LSP session: `RemoteLspSession.completion()`
  (`Sources/Kestrel/Remote/RemoteLspSession.swift:386`), server map Java→`jdtls`,
  Py→`pyright-langserver`, TS/JS→`typescript-language-server`
  (`RemoteLspSession.swift:184-198`), `didChange` sync on edit
  (`EditorWindowView.swift:4336`), `SnippetExpander` plain-text expansion
  (`RemoteLspSession.swift:118`), engine fuzzy `refilter`
  (`Packages/KestrelEngine/Sources/KestrelLsp/Completion.swift:1032`).
  Current UX is deficient: inspector button
  (`RemoteSearchAndDiagnosticsViews.swift:179`) → modal sheet (`:422`) →
  accept does whole-document `setText` (`EditorWindowView.swift:4361-4370`).
  P2 replaces exactly this.
- Auto-pair table: `KestrelSyntax/EditConfig.autoCloseFor`
  (`Packages/KestrelEngine/Sources/KestrelSyntax/EditConfig.swift:40`) — engine
  only, ZERO app callers. Reuse as the pair table source.
- Insertion paths: plain typing `MetalEditorView.insertText`
  (`Sources/Kestrel/Editor/Render/MetalEditorView.swift:2368`); Vim insert is
  intercepted FIRST at `handleVimInsertTextIfNeeded`
  (`Sources/Kestrel/Editor/Vim/MetalEditorView+Vim.swift:255`) and Vim is ON by
  default — any P1 design covering only the first path is wrong.
- Format is a facade: commands registered (`KestrelCommands/Registry.swift:183,356`)
  but handler falls to default "not available in the iPad shell yet"
  (`EditorWindowView.swift:4999-5000`); no `textDocument/formatting` anywhere.
- Daemon is a 90-line `main.swift` over `KestrelRemote.DaemonServer`
  (`Packages/KestrelRemoteDaemon/Sources/kestrel-remote/main.swift`).

## 3. Phase 0 — baseline, spikes, human checklist (no feature code)

P0.1 Baseline: clean tree proof, branch created, run and RECORD counts:
engine `swift test --package-path Packages/KestrelEngine`, daemon tests
`--package-path Packages/KestrelRemoteDaemon`, `scripts/dev.sh build`.
These counts go in the PR body later. Baseline failures (if any) are listed,
not silently absorbed.

P0.2 Transport spike (decides P3C; coordinator owns the call, do not poll
Will): Test TCP+token over Tailscale end-to-end: confirm Tailscale on the Mac
(`tailscale status`, `tailscale ip -4`), run daemon behind socat bound ONLY to
the tailnet IP with `--require-token` (ephemeral test token via environment,
never committed, never on a LAN/`0.0.0.0` bind), connect the simulator app via
existing `TCPRemoteFrameChannel`, prove handshake + one fs round-trip + one
exec (`echo`). PASS → P3C deletes SSH. FAIL for a concrete technical reason →
document reason in PR, P3C deletes TCP/token paths instead. Either way exactly
ONE transport survives.

P0.3 Write `docs/office-loop-checklist.md` (in-branch): the human-verifiable
office script for Will's iPad Air 4 — cold start, Tailscale connect, open AoC
Gradle project + one Python file, auto-pair check (Vim on/off), completion
check (pyright + jdtls), ⌘R on a DayNN + a single file, save/reopen, host git
via terminal. Agents must NEVER claim this passed; it is pending at PR time.

Gate: baseline counts recorded + transport decision written down + checklist
committed.

## 4. Phase 1 — auto-pair brackets/quotes (S/M; implementer A)

Behavior spec (all required):

- Pairs `() [] {}` and quotes `"" ''`, sourced from `EditConfig.autoCloseFor`
  (or a planner table test-proven equal to it — no divergent second table).
- Trigger: single-character typed insertion, empty selection, caret only,
  NOT during IME marked-text composition, NOT column selection, NOT paste/
  dictation/multi-char (those pass through unchanged). Setting
  `autoPairBrackets` in EditorSettings, default ON, persisted.
- Open char → insert pair, caret between. Close char when next char is that
  same closer → overtype (caret moves, no edit, no undo entry). Quote typed
  when next char is alphanumeric → insert single (apostrophe guard).
- Backspace with caret between an EMPTY pair → delete both chars, one undo step.
- Non-empty selection: Phase-1 behavior = unchanged (no wrap-surround).
- Enter between pair: unchanged (no triple-line expansion).

Implementation constraints:

- Pure `AutoPairPlanner` under `Sources/Kestrel/Editor/Input/` (follow the
  existing pure-planner pattern of Touch/Pointer planners): input
  (typed char, selection, char-before, char-after, composing flag) →
  decision (insertPair / overtype / deletePair / plain).
- Wire BELOW both insertion paths (§2): trace the Vim apply path
  (`executeVimRoute` → VimBridge/EditorVimSession → document mutation) and the
  plain path (`applyEdit`, `MetalEditorView.swift:2257`) to the shared choke
  point (`document.replaceRange` family). If truly no single choke point,
  consult the planner at both sites with the same pure function and prove
  Vim mirror text lands correctly (closing char present, caret between).
  Getting this wrong in Vim-on default mode is the #1 risk — test both modes.

Tests: planner table tests (pair, overtype, quote-guard, pair-backspace,
mid-word quote, composing bypass, selection bypass); document integration
(insert `{` → `{}` caret between; overtype adds nothing; undo is one step);
Vim-insert integration if harness allows, else unit-level route test + manual
simulator screenshot in gate evidence.
Acceptance: grep shows app caller(s) of the planner/table; Vim ON and OFF
both verified; full unit gate green.

## 5. Phase 2 — LSP completion popup (M/L; implementer B)

Replace the sheet UX (§2) with as-you-type suggestions for REMOTE docs only.
Typing must never block on LSP: no server / not ready / error → silent no-op
(manual invocation may surface the existing errorMessage).

1. Trigger: pure `CompletionTriggerPlanner` state machine. Auto-trigger
   (debounced ~300 ms after a `didChange` sync) when last inserted char is an
   identifier char or `.` (plus server `completionProvider.triggerCharacters`
   IF already captured in capabilities — do not build capability parsing for
   this alone). Manual trigger: pick ONE keybinding free in both keymaps
   (check `EditorKeyCommands` + Vim letter commands; Ctrl+Space is the first
   candidate — coordinator records the choice in the keymap table and PR).
   Ensure `didChange` for current text is sent/awaited before requesting
   (reuse `didChangeIfOpen`, `RemoteLspSession.swift:525`).
2. Request lifecycle: generation counter; stale responses discarded; reuse
   `RemoteLspSession.completion()`; keep the UTF-16-vs-character caveat at
   `EditorWindowView.swift:4344-4346` in mind (BMP-only code at caret is fine).
3. UI: caret-anchored floating popup rendered in the Metal editor overlay
   layer (follow `TouchOverlayViews` pattern), NOT a SwiftUI sheet. Label +
   detail rows, selection highlight, clamp to editor bounds, flip above caret
   near bottom. Position from engine caret geometry; if geometry unknown,
   hide popup rather than misplace it.
4. Key routing (popup visible ⇒ popup wins, in Vim insert mode too):
   ↑/↓ navigate; Enter or Tab accepts; Esc dismisses ONLY the popup (Vim stays
   in insert); ←/→ and all other keys fall through to existing routing.
   Printable chars/backspace refilter LOCALLY via engine
   `CompletionSession.refilter` (`Completion.swift:1032`) against the current
   word; re-query server only on new trigger char or manual invoke.
   Implement routing in the planner layer (extend `VimKeyPlanner` /
   route context), with unit tests for precedence.
5. Accept: replace ONLY the current identifier word range via
   `replaceRange` (delete the whole-document `setText` accept path at
   `EditorWindowView.swift:4364-4370`), insert `SnippetExpander` plain text
   (tabstop navigation is out of scope), one undo step, caret after insertion,
   popup dismissed, then normal `didChange` sync.
6. Server registry trim: `RemoteLspConfiguration.server(forRemotePath:)`
   keeps java/py/ts/tsx/js/jsx; remove swift/rs/c/cpp/go entries. Host
   prerequisites documented in P4: `pyright-langserver`, `jdtls`,
   `typescript-language-server` on the Mac.
7. Delete the old sheet + inspector button path
   (`RemoteCompletionSheet`, `RemoteDiagnosticsSection` completion button,
   `insertCompletion` setText route) once popup accept works — no dead UX.

Tests: trigger planner (debounce inputs are time-free/planner-level),
word-range extraction, accept-replaces-word-only (fake session), stale
generation discard, key-routing precedence incl. Esc-in-Vim-insert,
refilter while typing. UI evidence: simulator screenshot of popup on a remote
Python file with pyright (or scripted fake session if host server unavailable —
say which in PR).
Acceptance: type `Pri…` in remote py → popup → keep typing filters → Enter
accepts word-only replacement → Esc dismisses popup only. `jdtls` smoke noted
(slow startup expected; do not block P2 on Gradle indexing).

P2-stretch (ONLY if P1+P2 green and coordinator judges it ≤½ day):
real Format Document. Add `textDocument/formatting` request in
`RemoteLspSession` (reuse raw request + `WorkspaceEdit` applier already used
by rename), wire `editor.formatDocument`/`lsp.format`, delete the
"not available yet" default for it. Any doubt → skip, note in PR.

### P2 review adjudications (coordinator, 2026-12-30 — spec amendments)

The independent P2 review (APPROVE-WITH-FIXES) flagged two deviations from
the written spec; the coordinator ruled them improvements and amends the
spec here so plan and code agree:

1. **Non-identifier printable characters dismiss the popup** (spec §5.2/5.4
   said "refilter"). Typing a space or punctuation ends the word being
   completed — dismissing is the correct behavior; identifier characters and
   Backspace still refilter locally. AMENDED: identifier chars + Backspace
   refilter; other printable characters dismiss.
2. **After an explicit Esc dismissal, auto-trigger stays suppressed** until
   the next trigger character (`.` etc.), a new word start, or manual invoke
   (spec §5.1 said auto-trigger on every identifier char). The user said "go
   away" — re-popping on the very next keystroke would be hostile. AMENDED
   as described.
3. **Latest-wins in-flight semantics** accepted (a superseded request is not
   cancelled but its response is discarded by generation — pinned by test);
   noted instead of the literal "one in-flight request max".

P2 review fixes applied by the coordinator: the popup now follows/hides on
pointer + momentum + smooth-scroll movement (applyPointerScrollOffset refresh
— was the review's blocker), a failed accept rolls the controller's document
snapshot back (onReplaceText returns success), and the typed-buffer accept
undo-separation is pinned by test.

## 6. Phase 3 — deletions (strictly sequential; one implementer; coordinator-only Package.swift/project.yml edits)

After EACH sub-phase: code search shows no stale references, `scripts/dev.sh build`,
affected unit tests, commit. Deleting is not done when files are gone; it is
done when the app builds and the office loop (simulator) still works.

P3A DAP: delete `Sources/Kestrel/Debug/`; engine `KestrelRemote/Dap.swift` +
`DaemonDap.swift` and their `DaemonServer`/`Remote.swift` handling; proto
DAP cases in `Messages.swift`/`Handshake.swift` (app+daemon ship together —
paired versions only); Run Panel Debug tab + Start Debugging command +
breakpoint keybinding/store refs (`RunPanelView.swift`, keymaps, settings);
tests (`RemoteDapSessionTests`, `DebugTabUITests`, daemon DAP tests).
Grep gate: no `RemoteDapSession|BreakpointStore|DebugPanelView` remains.

P3B Git: delete `Sources/Kestrel/SourceControl/` and engine `KestrelGit`
(+ `CKestrelGitBlood` if it is Git's C shim — verify), remove from
`Package.swift` and every dependent target; sidebar Source Control item +
status-bar branch display and their tests. Replacement documented in P4:
host git through the kept terminal pane.

P3C Transport (per P0.2 decision): if TCP won — delete `KestrelSSH` module,
`SSHRemoteFrameChannel`, `SSHIdentity`, `RemoteKnownHostsStore`,
`RemoteHostKeyPromptCoordinator`, `SSHKeysView`, `Ed25519OpenSSH`, SSH fields
in RemoteHost UI; simplify RemoteConnectionTester to the TCP handshake.
Invariant: daemon instructions bind socat to tailnet IP only + `--require-token`.
If SSH won — delete `TCPRemoteFrameChannel` + token store/UI/test paths instead.

P3D (optional, coordinator call): project-search panel + ⌘⇧F wiring
(keep in-file find; keep `KestrelSearch` engine for ⌘P). High coupling → freeze instead.

P3E (optional stretch): legacy render path (§2). Extract `Theme`/`splitLines`
to a small shared type first (Settings/Scenes/Tasks consumers), then delete
the three files. Only if P0/gate screenshots prove the live path on device
class hardware; otherwise defer with a note — do not spend the push's budget here.

## 7. Phase 4 — freeze, docs, issue hygiene (coordinator, with implementer draft)

- `gh issue close` with comment "Frozen: Kestrel rescoped to a personal office
  appliance (AoC/LeetCode over Tailscale). Reopen if scope changes." for
  #224–233, #235–243, #263. #190 stays OPEN, commented with a link to
  `docs/office-loop-checklist.md` and this PR.
- README rewrite, verified claim-by-claim against final code (grep every
  feature sentence): delete DAP/Git/SSH-or-TCP sections per actual P3 outcome;
  add scope statement, Tailscale setup (socat bound to tailnet IP, token,
  launchd example), host prerequisites (daemon binary, pyright/jdtls),
  completion and auto-pair usage. Fix stale #182–185 "in progress" limits.
  Anything removed but still documented = P4 not done.

## 8. Phase 5 — final verification and PR (coordinator runs; author never self-approves)

8.1 Gates, sequential under the job lock, counts recorded: full engine tests,
daemon tests, `scripts/dev.sh unit` (full), `scripts/dev.sh build`,
`scripts/dev.sh ui` smoke (serial), `scripts/test-gate.sh all` (strict final).
8.2 Simulator evidence screenshots into `docs/screenshots/office-appliance/`:
auto-pair (Vim on + off), completion popup accept, ⌘R run output on a sample
Day file, reconnect. Screenshots must not contain tokens/host secrets.
8.3 One PR to `main` (do NOT self-merge — thousands of deleted lines need
Will's review). Body MUST contain: before/after prod+test line counts
(`git diff --stat origin/main...HEAD` summarized), per-phase commits, transport
decision + spike evidence, gate counts, P3D/P3E/P2-stretch outcomes (done or
deferred + why), and the pending human checklist. Link #190 (do not close it).
8.4 This plan file lives at `docs/office-appliance-plan.md` on the branch from
the first commit; coordinator keeps its checkboxes updated per phase so a
fresh session can resume from plan + `git log` alone.

## 9. Task packet template (coordinator → each DeepSeek implementer)

Phase/goal · exact files (from §2 inventory, re-verified) · behavior spec
section · tests to add/run with expected counts · forbidden files/changes ·
commit subject · return format (§1). Parallel only P1 ∥ P2 (coordinator
integrates; `EditorWindowView.swift`/`MetalEditorView.swift` changes merge
through coordinator). Everything else sequential. Reviewer pass per phase:
reuse of existing helpers, no Zed-derived code, tests assert behavior not
mocks, no new whole-document `setText` hacks, formatting changed lines only.

## 10. Definition of done (whole push)

- [x] Office loop proveable in simulator per phase gates; human checklist PENDING honestly
- [x] Auto-pair works Vim on/off; completion popup replaces sheet UX (functional chain proven on sim; pixels pending hardware — see P5 compositing note)
- [x] DAP gone; Git gone; exactly one transport; greps clean; build green
- [x] Full gate counts in PR; [#270](https://github.com/WillCraig/kestrel/pull/270) merged to `main` @ 3eb59b1c (2026-12-30)
- [x] README matches shipped code; frozen issues closed with rationale; #190 open

## Phase status (coordinator log — update every phase)

- [x] Branch `harness/office-appliance` created from `origin/main` @ 396bf1c9; clean tree verified.
- [x] P0.1 baseline counts recorded (engine / daemon / app build). See "P0.1 record" below.
- [x] P0.1 baseline — inventory re-verified against §2: exact match (Debug 4,093/10 ·
      SourceControl 3,072/11 · KestrelGit 15,517/29 · KestrelSSH 6,448/15 ·
      legacy render 1,202+523+421 · CKestrelGitBlood confirmed as Git's Blood
      C shim). No mismatch trigger.

### P0.1 record (2026-12-30, base = origin/main @ 396bf1c9)

| Gate | Result |
|---|---|
| `swift test --package-path Packages/KestrelEngine` | **21/21 bundles passed · 2,586 tests · 0 failures · exit 0** |
| `swift test --package-path Packages/KestrelRemoteDaemon` | **1 bundle passed · 10 tests · 0 failures · exit 0** |
| `scripts/dev.sh build` (app, gate iPad sim) | **build OK · exit 0 · 45.2 s · 34 GiB free** |

Baseline failures on main: **none**.
- [x] P0.2 transport spike run; decision written down. **DECISION: TCP+token
      survives; P3C deletes the SSH surface.** See "P0.2 record" below.
- [x] P0.3 `docs/office-loop-checklist.md` committed.

### P0.2 record (2026-12-30) — transport spike + decision

**Decision: TCP+token over the tailnet is the one transport. P3C deletes
`KestrelSSH` + the app's SSH surface.** Evidence, all produced 2026-12-30 on
this Mac with the real daemon (`kestrel-remote 0.1.0`, built from
`Packages/KestrelRemoteDaemon`):

| Claim | Evidence |
|---|---|
| App-side TCP handshake | The simulator app's Remote Hosts → **Test** against a loopback daemon connected over `TCPRemoteFrameChannel` and completed the framed exchange: with `--require-token` it rendered the daemon's verdict ("The daemon at 127.0.0.1:7899 **answered** but refused this session's token"); without the token requirement it reported **"Connected to kestrel-remote, kestrel-remote 0.1.0 at 127.0.0.1:7900 over plaintext TCP. Enabled: Remote terminal, Remote language server, Remote file reading, Remote file writing, Remote file watching, Remote project search, Remote file mutation, Remote debugging (DAP)."** |
| Token gate + authenticated handshake | A direct framed client (4-byte BE length + JSON `hello` with `auth_token`) against the token daemon: correct token → `pong`, protocol v2, all capabilities; wrong/missing token → `forbidden` ("authentication required: missing or incorrect daemon token"). Daemon stderr shows each forked instance enforcing `--require-token`. |
| fs round-trip via the app | Open Remote Folder → the sidebar listed the host tree (`fs_list`); `day01.py` opened with its content rendered in the editor (`fs_read`); the run-task picker listed `echo-spike` from the host's `.kestrel/tasks.json`. Screenshot: `docs/screenshots/office-appliance/p02-spike-remote-file-open.png`. |
| exec via the app | Run → echo-spike ran **on the host** through the daemon's exec channel: run panel shows "exit 0 , 195ms • 1 line", Output `kestrel-spike-exec-ok`, Problems (0). Screenshot: `docs/screenshots/office-appliance/p02-spike-exec-output.png`. |

Environment gaps, honestly recorded (neither is a transport or app defect):

1. **Tailscale is not installed on this Mac** (no app, no CLI, no tailnet
   interface). The spike ran against socat bound to **127.0.0.1 only** — the
   README's documented safe pattern. Tailnet-IP binding is the same mechanics
   one interface over; the tailnet leg is on the human checklist
   (`docs/office-loop-checklist.md` §2).
2. **The token-authenticated session was not driven through the app UI**
   because the app's Keychain (`KeychainRemoteTokenStore`) cannot write in the
   unsigned simulator builds this repo's gates produce (`CODE_SIGNING_ALLOWED=NO`
   → `SecItemAdd` fails, so `setDaemonToken` throws and the host's token never
   stores). Properly signed sim builds currently fail on this machine at the
   SwiftPM resource-bundle codesign step ("bundle format unrecognized" on
   `KestrelEngine_*` bundles — reproducible, including a manual `codesign` on a
   structurally valid bundle), and ad-hoc signatures with injected
   keychain entitlements are refused at exec by this iOS 27.3 sim. On a real
   device the Keychain path is the production path (covered by the human
   checklist / #190). The token gate itself is proven end-to-end by the direct
   client + the app's Test showing the daemon refusing tokenless sessions.
3. fs **write** through the app UI was not exercised (simulator
   keyboard/HID synthesis limitations in the drive tooling); the app's
   `RemoteWorkspaceTests` and the daemon's own tests pin the fs_write path.

Spike fixtures (ephemeral, loopback-only, token via environment, never
committed): daemon behind `socat TCP-LISTEN:7899,bind=127.0.0.1` with
`KESTREL_REMOTE_TOKEN` + `--require-token --root <spike-root>`; the app-driven
fs/exec leg ran against a second tokenless listener on 127.0.0.1:7900.

- [x] P1 auto-pair implemented, reviewed, integrated, gate green.
      Implementer 2817f80c (worktree) + coordinator patch → 4907a4cd; review
      fixes → 2260f2d4. Gates: AutoPairTests 31/31, ThemeFont 37/37,
      VimUITests 87/87, EditorTextInput 23/23, engine KestrelSyntaxTests 129/129,
      build green.
- [x] P2 completion popup implemented, reviewed, integrated, gate green.
      Implementer 13a9d560 (worktree) + coordinator patches + merge-conflict
      resolution → 8c63f77b; review fixes + adjudicated spec amendments →
      c1887af2. Gates: CompletionPopupTests 19/19, RemoteWorkspaceTests 11/11,
      VimUITests 87/87, EditorTextInput 23/23, build green.
- [x] P2-stretch decision recorded: **SKIPPED** — Format Document is off the
      office-loop critical path and the remaining push budget belongs to
      P3/P4/P5 (plan guidance: any doubt → skip).
- [x] P3A DAP deleted; greps clean; build green.
      dd61df8e (−8,704 lines: app Debug/, engine Dap/DaemonDap, proto cases,
      Run Panel Debug tab, gutter/⌥⌘B/palette/demo-seam wiring, all tests) +
      ab190b61 (review follow-ups: dead Debug Which-Key group + 9 engine
      stubs removed, stale file-size pin fixed + baseline regenerated,
      legacy dap-key decode pinned). Gates: build green, RemoteWorkspace 10/10,
      RemoteProto 31/31, RemoteTests 151/151, daemon 7/7, Vim 423/423,
      Commands 103/103, grep gate zero. Frozen (verified inert): gutter
      breakpoint rendering plumbing; README's debugging section is P4's.
- [x] P3B Git deleted; greps clean; build green.
      c0367279 (SourceControl app + KestrelGit engine −18.6k lines, app
      consumers, coordinator manifest edits folded so it builds standalone,
      LineDiffer replaced by a self-contained CollectionDifference
      implementation) + 4456cdb8 (KestrelGitBlood binary + CKestrelGitBlood
      shim + Packages/KestrelGitBlood source + gate/coverage/baseline lines)
      + da6ef87e/42b2c4d4 (review fixes: CRLF splitting, context-0 empty-side
      anchors, right-to-left reconstruction tests, stale Development copy).
      Gates: build green, RemoteWorkspace 10/10, LineDiffer 12/12,
      ChromeSnapshot 4/4, RemoteTests 151/151, ProjectTests 83/83, file-size
      + grep gates clean. Tracked for later: Frameworks/KestrelCore.xcframework
      headers still export kestrel_git C API (legacy binary, out of scope).
- [x] P3C transport deleted per P0.2 decision; greps clean; build green.
      99cd2408: KestrelSSH engine (6,448 lines), app SSH surface (keys,
      known-hosts, prompts, key UI), host-store key machinery, RemoteHost.keyID
      all gone; factory relocated TCP-only; token machinery intact with
      distinct auth-failure reporting; coordinator manifests + EditorWindowView
      wiring folded in (builds standalone). Gates: build green, RemoteWorkspace
      10/10, RemoteTests 11/11, RemoteTaskRunner 26/26, LaunchPerf 19/19,
      engine RemoteTests 128, RemoteProto 31/31, daemon 7/7, file-size + SSH
      grep gates clean. Old persisted hosts with keyID still decode (pinned).
- [x] P3D decision recorded: **FREEZE the project-search panel** (and the
      ⌘⇧F wiring) — high coupling, works today, off the office-loop critical
      path; in-file find and the KestrelSearch engine (⌘P) stay as-is.
- [x] P3E decision recorded: **DEFER the legacy render deletion**
      (EditorFrameBuilder/DisplayListCodec/MetalDisplayListRenderer, 2,146
      lines) — it sits behind a Theme/splitLines extraction refactor touching
      Settings/Scenes/Tasks consumers; the live path is proven on
      iPad-Air-4-class simulator hardware (P0.2 spike), but the extraction is
      real budget this push should not spend. Follow-up noted for the PR.
- [x] P4 README verified claim-by-claim; issues closed; #190 commented.
      Frozen+closed with rationale: #224-233, #235-242, #243, #263. #190
      open, commented with the checklist + plan links. README/CONTRIBUTING
      rewritten (ad324d26): every sentence grep-verified — Vim section
      corrected to the landed EditorVimSession cutover (the stale
      "migration in progress" limit is gone), DAP/Git/SSH sections deleted,
      TCP+token-over-Tailscale setup documented (launchd example, host
      prerequisites), Known limits rewritten. Follow-ups noted for the PR:
      orphaned SSH Keychain identities (one-time cleanup),
      KeychainRemoteTokenStore round-trip test gap (pre-existing),
      Port/Username copy-vs-validation mismatch (cosmetic).
- [x] P5 gates run with counts; screenshots captured; PR #270 merged (human checklist still pending — #190).
      `scripts/test-gate.sh all` **PASS**: app unit test plan **1055/1055**,
      coverage ratchet PASS, UI test plan **8/8**; full engine suite
      **19/19 bundles, 2,090 XCTest tests, 0 failures** (exit 0); daemon
      package **7/7**; `scripts/dev.sh build` green. (`scripts/dev.sh
      unit`/`ui` with no filter is a usage error — the full suites ran
      inside the strict gate.) Evidence in `docs/screenshots/office-appliance/`:
      auto-pair (Vim on + off), ⌘R run output (exit 0 · 74 ms, output 6),
      disconnect → reconnect, completion popup against live pyright.
      **Simulator compositing finding (documented honestly):** this iOS 27.3
      simulator does not composite UIKit subviews over CAMetalLayer — proven
      with a minimal control app (blue box subview over a metal-backed view:
      a11y-exposed, zero pixels). It hides the P2 completion popup AND the
      pre-existing touch selection handles on the simulator; on-device pixel
      verification is the human checklist's job (#190 §5). The popup's full
      functional chain (trigger → pyright via the daemon → rows → a11y →
      accept) is proven here.
