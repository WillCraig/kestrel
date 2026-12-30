# Testing in Kestrel

How Kestrel is tested, how to run everything headlessly, what the tools
landscape looks like (evaluated Dec 2026), and the roadmap for closing the
remaining gaps. This is the reference `CONTRIBUTING.md` points at; the
one-command gate is `scripts/test-gate.sh`.

## The gate

CI is paused (manual-only since Dec 17 2026, unreliable GitHub runners), so
the local gate is the gate. One command runs everything, serially, with no
Simulator window and no Xcode window:

```sh
scripts/test-gate.sh all      # everything, incl. coverage ratchet
scripts/test-gate.sh fast     # engine + daemon + Blood + licenses (no sim)
scripts/test-gate.sh doctor   # check the machine, run nothing
```

Steps are also runnable one at a time: `engine`, `engine-cov`, `daemon`,
`blood`, `licenses`, `file-size`, `app`, `ui`. Heavy steps serialize on the Mac-wide
waiting queue (`scripts/with-apple-job-lock.py`, issue #260): the gate
re-execs itself under the queue once, so `all` holds one reservation end
to end and other repos' jobs wait their turn (the older
`scripts/swift-rewrite-gate.sh` uses the same queue now; it is still
superseded by `test-gate.sh`). Artifacts (xUnit XML, `.xcresult` bundles,
coverage JSON, full logs) land in `$TMPDIR/kestrel-gate`
(`KESTREL_GATE_ARTIFACTS` to override), never in the repo.

### Simulator discipline

The app and UI steps use a **dedicated simulator**, `Kestrel Gate iPad Air
4` (820×1180pt, the width that hid the issue #96 toolbar bug), created on
first use. Keeping this device separate from the shared standard pair is
intentional (issue #268): the gate erases and hard-boots it, so folding it
into a shared device would fight other projects. The gate never touches
anyone's personal simulators. Before UI tests it erases that simulator,
boots it headlessly, and pins appearance (light) and the status bar (9:41,
full battery/wifi) so screenshots and accessibility state are
deterministic. UI tests run through the `Kestrel-UI` test plan, serially
(`-parallel-testing-enabled NO`), and unit tests through `Kestrel-Unit`
(see `TestPlans/`).

CI unit tests pin the iPad Air (4th generation) device type on the newest
installed iOS runtime instead of floating to the first available iPad. CI
device creation (`kestrel-unit-air` for unit tests, `kestrel-ui-air` for
the UI smoke test) is intentionally ephemeral to the runner image and
never touches the local gate device or the shared standard pair.

### Coverage ratchet

`engine-cov` and `app` measure line coverage and compare it against
`scripts/coverage-baseline.json`. Floors are *measured coverage minus two
points*, per engine module and for `Kestrel.app`; dropping below a floor
fails the gate. There are no vanity thresholds: the point is that coverage
can only ratchet up. After deliberate refactors, regenerate and review the
diff like any other change:

```sh
UPDATE_BASELINE=1 scripts/test-gate.sh engine-cov
UPDATE_BASELINE=1 scripts/test-gate.sh app
```

Turning on coverage already earned its keep on day one: the coverage
build's per-file compile with warnings-as-errors flagged an unreachable
branch in `KestrelSearch.FinderIndex.normalize` — `absolute` was computed
after the loop that read it, so absolute paths climbing to the root were
rejected instead of clamped. Fixed with a regression test; keep coverage
builds warning-free for the same reason.

### File-size lint

`file-size` runs `scripts/check-file-size.py` (issue #262): shipping
Swift files (`Sources/`, `Packages/*/Sources/`) may not exceed 1,000
lines. Files already over the limit are pinned at their current size
in `scripts/file-size-baseline.json` and cannot grow; a failure prints
how to fix it (split a cohesive section into its own file). The
ratchet only tightens — when a pinned file shrinks under the limit
its pin goes stale and must be regenerated away. Regenerating is
deliberate, like the coverage floors:
`python3 scripts/check-file-size.py --write-baseline`, then review
the baseline diff in the PR. The lint is part of `fast` and `all`;
its own tests live in `scripts/tests/test_check_file_size.py`.

## Fast inner loop: `scripts/dev.sh`, the queue, and compact reports

`scripts/test-gate.sh` is the strict final gate. While iterating, use
`scripts/dev.sh` (issue #257): batch related fixes, then run one filtered
command per area instead of a whole plan.

```sh
scripts/dev.sh engine KestrelThemeTests          # filtered swift test, no sim
scripts/dev.sh unit KestrelTests/AccessibilityTests
scripts/dev.sh ui KestrelUITests/MarksJumpsPanelTests/testJumpListShowsMarkers
scripts/dev.sh build                             # compile only
scripts/dev.sh reset                             # explicit: erase gate sim
scripts/dev.sh --dry-run unit KestrelTests/FooTests/testBar   # print, run nothing
```

Mechanics:

- **Queue.** All heavy work (including SwiftPM) runs under
  `scripts/with-apple-job-lock.py`. `dev.sh` and `test-gate.sh` re-exec
  themselves `--locked` inside it, so fingerprint/xcodegen/build
  decisions happen inside the lock; nested calls reuse the inherited
  lock instead of deadlocking. The wrapper prints the current holder
  and waiting position, forwards signals, and preserves the child's
  exit code. Queue time is recorded to a timing JSON the report shows.
- **Build reuse.** `unit`/`ui` run `build-for-testing` once, then
  `test-without-building` against the `.xctestrun`. Reuse is keyed by a
  working-tree fingerprint (`scripts/devlib.py`: tracked + untracked,
  uncommitted included; artifacts excluded), so a second run on
  unchanged code does not rebuild and any source change does.
  `xcodegen generate` runs only when `project.yml`, the source file
  list, or a missing generated project requires it.
- **Isolation.** Each worktree gets its own DerivedData and artifact
  dir under `$TMPDIR/kestrel-dev/<worktree-id>/` (SwiftPM gets its own
  `--scratch-path` too), so concurrent worktrees never overwrite each
  other's products. The gate simulator stays booted between inner-loop
  runs with appearance/content size pinned; UI suites reset app state
  via `--kestrel-uitest-reset-state`. Erasing happens only in
  `dev.sh reset` and the final UI gate.
- **Reports.** Full logs are saved next to the artifacts;
  `scripts/test-report.py` (issue #258) prints counts, the
  queue/build/simulator/tests time split, and *every* failure with its
  message — no tail truncation. Screenshot paths are shown only for
  failing tests (exported `--only-failures` attachments). The strict
  accessibility audit writes all issues (type, compact/detailed
  description, element identifier/label/frame, nil-safe) to one JSON
  attachment via `AccessibilityAuditHelper`; the report prints every
  issue. Missing/malformed result bundles fall back to the log's build
  errors and never report success; wrappers pass the original exit code
  through. Retry policy: a suspected flake gets one rerun of only that
  test against the same build; the same failure after two fix attempts
  means stop and inspect the saved artifacts.
- **Disk.** Guardrails are unchanged: simulator/build commands refuse
  below 8 GiB free, and heavy work never runs in parallel (queue), per
  the AGENTS.md 20 GiB rule.

### Contrast, snapshot, preview, and final-gate layers (issue #261)

Four visual layers, fastest first. Reach for the cheapest one that
can catch the regression you are worried about; the strict gate
stays the authority for shipping.

- **Contrast tests** (`KestrelThemeTests/ContrastAuditTests`,
  `scripts/dev.sh engine KestrelThemeTests`, no simulator): use
  whenever a theme color changes. The suite enumerates *every*
  foreground/background pair the built-in themes can paint —
  editor text, current-line and gutter surfaces, selection,
  line numbers, every scope color, caret and diff markers — at
  WCAG AA 4.5:1 for text and 3:1 for non-text indicators
  (caret/diff gutter markers, WCAG 1.4.11), and prints every
  failing pair with its measured ratio. Kestrel Day and Kestrel
  Night High Contrast must pass everything. Kestrel Night is
  deliberately dim: 15 pairs (the `#6272a4` comment/line-number
  gray, and several hues on the `#44475a` current-line highlight)
  sit below AA and are pinned in `nightKnownFailures` with their
  ratios. The pin is a ratchet, not an excuse — a new failure (or
  a pinned pair drifting/fixing) fails the suite. Never loosen a
  threshold or drop a pair to get green: fix the theme, or re-pin
  with the new ratio and say why in the PR.
- **Snapshot tests** (`KestrelTests/EditorChromeSnapshotTests`,
  `scripts/dev.sh unit KestrelTests/EditorChromeSnapshotTests`):
  use for chrome layout/appearance changes (tab bar, status line,
  Quick Open, command palette). Point-Free
  `swift-snapshot-testing` (test-only dependency, `project.yml`
  `SnapshotTesting` package, from 1.18.0) hosts each component in
  a `UIHostingController` at **820pt and 1180pt**, light and dark,
  at `large` and `accessibility1` Dynamic Type — 32 combinations.
  Fixtures include the PR #256 accessibility lessons (icon-only
  labelled close/new buttons, a long tab title that truncates at
  standard sizes and wraps at accessibility sizes, a dirty tab,
  status-line text with Vim pill/problems/Ln·Col). Reference
  images live next to the tests in
  `Tests/KestrelTests/__Snapshots__/EditorChromeSnapshotTests/`
  (named `<test>.<width>-<scheme>-<type>.png`, excluded from the
  test bundle; they are read/written in place). To record or
  update them:

  ```sh
  SNAPSHOT_TESTING_RECORD=all scripts/dev.sh unit KestrelTests/EditorChromeSnapshotTests
  ```

  The recording run *fails* with "Automatically recorded" — that
  is the library's first-run behaviour, not a regression. Then:
  review every changed PNG yourself, commit only the reference
  images (never failure diffs or `.xcresult` bundles), and delete
  references for combinations that no longer exist. A plain
  re-run must pass unchanged; if it does not, the harness (host
  sizing, focus/caret, async layout) is non-deterministic — fix
  that, not the reference. Two harness facts learned the hard
  way: snapshot through the library's SwiftUI strategy (fixed
  layout + trait overrides), not a hand-hosted `UIView` — the
  latter shifts `List` rows sideways and clips icons/badges; and
  heights hug content (palettes keep the real 440pt sheet detent)
  so images stay small (@2x, component-sized, 32 files ≈ 3.3 MiB
  at introduction). The whole editor is deliberately *not*
  snapshotted: UIKit/Metal content does not render reliably
  offscreen, and `ImageRenderer` has the same problem — the
  editor canvas stays covered by the UI gate below.
- **Previews** (eyeballing only, never a gate): the four
  components above carry `#Preview` blocks (both gate widths,
  appearance and Dynamic Type variants via environment
  overrides). Render them quickly with the registered Xcode MCP
  server (`xcode` in `opencode.jsonc`, `xcrun mcpbridge`): open
  the workspace, call `RenderPreview` on the component's file,
  and use the Xcode 27 preview *variants* it reports back —
  appearance (light/dark), orientation, and type size — to flip
  the same axes the snapshot matrix covers, without booting the
  app. `ENABLE_PREVIEWS: YES` is set on the app target
  (`project.yml`); keep it. A preview that looks wrong is a
  lead, not a verdict — confirm with snapshots (layout) and the
  UI gate (truth).
- **Final UI gate** (`scripts/test-gate.sh all`, incl. the strict
  accessibility audit): the authority. Snapshots and previews
  catch *local* regressions fast (seconds, in-process, no
  simulator archaeology); only the XCUITest audit sees the real
  window, real trait propagation, VoiceOver element tree and
  clipped-element detection. Nothing here weakens or replaces
  it — every accessibility audit category still runs.

### Adopting the Mac-wide queue in other repos

The queue is Kestrel's `scripts/with-apple-job-lock.py`, protocol-compatible
with Cadentri's `~/Developer/Cadentri/scripts/with-apple-job-lock.py`:

1. Wrap every heavy Xcode/SwiftPM/simulator command:
   `python3 <path>/scripts/with-apple-job-lock.py --label <repo>:<job> -- <cmd> …`
   (invoke by absolute path to a merged checkout, or copy the script in).
2. Keep the same lock file for every caller —
   `~/Library/Caches/com.willcsoftware/apple-test.lock` (override
   `APPLE_TEST_LOCK` only if *all* repos override identically). Never
   unlink it; a replaced inode breaks mutual exclusion.
3. Existing Cadentri-script calls already exclude Kestrel jobs through
   the shared flock. Switching a repo to this script additionally gets
   FIFO tickets among queue-aware callers (a Cadentri-only job can still
   occasionally pass a polling ticket — exclusion always holds).
4. Nesting is free: children inherit `APPLE_TEST_LOCK_FD` and detect the
   held lock (`--check`); shell nesting needs nothing, Python nesters
   must `pass_fds` that fd. `--status` prints holder + queue as JSON.
5. MacType adoption is tracked separately; until it lands, its existing
   Cadentri-script invocations already interoperate as in step 3.

## What exists today (audited Dec 2026)

About 3,700 tests and ~107k lines of test code against ~148k lines of
source. Every engine module has its own test target. Notable strengths to
preserve:

- Seeded property/adversarial tests (buffer load, editor robustness),
  fuzz corpora and golden fixtures (wire protocol), a Vim corpus replay,
  and parity suites carried over from the Rust implementation.
- Security hardening suites: Git fetch/pack, symlink/lock, ref path
  traversal, SSH known-hosts/crypto with an in-process fake SSH server and
  fake HTTP servers — no network, deterministic.
- Environment-gated `XCTSkip`s only (fonts, Metal, Keychain, real
  `jdtls`/`lldb-dap`); no disabled-because-broken tests.
- `LaunchPerformanceTests` plus standalone bench gates for the Blood
  regex/fuzzy engines.

Known gaps (for example `docs/archive` aside — this list is the live one):

1. Cross-module integration is thin (3 tests; one is a link smoke check).
2. UI coverage is 8 tests for a 56k-line app shell; the editor chrome
   (tab bar, status line, palettes) now has in-process snapshot
   regression coverage (issue #261) plus previews, but the Metal
   editor canvas itself is still covered only by the strict
   accessibility audit in the smoke test — offscreen rendering of
   UIKit/Metal content is not reliable enough to snapshot.
3. Light relative coverage in `KestrelVim`, `KestrelTerminal`,
   `KestrelSSH`, `KestrelRemote` (see the per-module baseline).
4. No mutation testing, no randomized test-order/parallel runs to shake
   out shared-state flakes, and performance tests are sparse.
5. Everything is XCTest; Swift Testing's parameterized tests and traits
   would simplify many hand-rolled loops (first suite now in
   `KestrelBufferTests/SwiftTestingSmokeTests.swift` as the pattern).

## Tool landscape (evaluated Dec 2026)

Test-only tools are allowed; new *runtime* SPM dependencies still are not
(see `CONTRIBUTING.md`). What is installed on this Mac today is marked ✓.

### Agent/headless drivers

- **Xcode 27 headless MCP** (`xcrun mcp-server`, bridge `xcrun mcpbridge`) ✓
  installed and enabled. Apple's own agent tools: builds, tests, test
  plans, coverage, simulator runs, with Xcode closed. This is the
  long-term canonical path; `opencode.jsonc` registers it as `xcode`.
  Caveat: still a preview surface — expect command drift between betas,
  and folder approvals are broad (grant per parent folder). Pin usage to
  build/test/coverage, keep `xcodebuild` in the gate as ground truth.
- **MobileBuildMCP** (was XcodeBuildMCP, now Sentry's, MIT) ✓ installed.
  ~100 tools/CLI commands incl. LLDB debugging, UI automation
  (tap/swipe/type/screenshot), and `coverage get-coverage-report` /
  `get-file-coverage` over an `.xcresult` — the fastest way for an agent
  to ask "what in this file is uncovered". Registered in `opencode.jsonc`
  as `mobilebuild`. Use it for interactive debugging and exploration; the
  gate itself stays plain `xcodebuild` + `xccov` so CI needs no Node.
- **T3 device tools / `agent-device`** ✓ available through T3's device
  hub (not on PATH). Same role as MobileBuildMCP's UI automation inside
  T3 threads: open a simulator in the Device panel, drive it, screenshot.
  Good for agent eyeballing; not a gate dependency.
- **idb** (Meta) — not installed. Scriptable simulator/device control
  (tap, text, video) below XCUITest. Worth it only if XCUITest +
  MobileBuildMCP prove too slow/coarse for editor-canvas gestures;
  install: `brew install facebook/fb/idb-companion && pip install fb-idb`.
- **Maestro** — not installed. YAML black-box flows, fast to author, good
  for smoke journeys readable by non-Swift contributors. Overlaps
  XCUITest, which Kestrel already uses with a strict accessibility audit;
  adopt only if UI-test authoring speed becomes the bottleneck. Sim-only
  in the open-source CLI. Install: see maestro.mobile.dev.
- **serve-sim / opencode-simulator, MobileCode** (OpenCode/Anomaly
  ecosystem) — live-simulator streaming inside the agent UI. Nice for
  humans watching, irrelevant to a headless pass/fail gate.

### Anomalyco tools

- **Tear** (`anomalyco/tear`) — deterministic simulation and model-based
  testing with shrinking and replay tokens. For mobile, the app *dials
  in*: a Swift `TearHost` compiled into the app connects over loopback TCP
  to `tear test --listen`, which drives choices/acts/checks and shrinks
  failing sequences. This is a genuinely good fit for Kestrel's pure state
  machines — `KestrelVim` sessions, the editor undo/selection model, and
  the remote wire protocol — where we already hand-roll seeded random
  tests that can't shrink. It does **not** do pixels or accessibility
  taps. Status: pre-release and moving fast; not installed here. Verdict:
  spike in phase 3 (below), don't gate on it yet.
- **Rune** (`anomalyco/rune`) — headless-by-design Rust UI (render to PNG,
  dump the element tree). Relevant as *inspiration*: Kestrel's closest
  analogue is driving `KestrelRender` frame output headlessly instead of
  a live Metal view. Not adoptable in a Swift app.

### Frameworks and Xcode features

- **Swift Testing** (`import Testing`) — adopt incrementally for new
  engine tests: parameterized `@Test(arguments:)`, traits for tagging
  (`.tags(.slow)`), better failure diffs. Coexists with XCTest in one
  target; the gate already discovers it (`swift test` runs both).
  Xcode 27's `modernize-tests` skill can bulk-migrate later; don't churn
  working XCTest suites without a reason.
- **Xcode test plans** ✓ now in `TestPlans/` — configurations, coverage,
  language/region pinning, timeouts, and (unused yet) test repetition for
  flake hunting: `xcodebuild test -testIterations` / plan repetitions.
- **`xccov` / `llvm-cov`** ✓ used by the ratchet. For humans,
  MobileBuildMCP's file-level coverage is friendlier.
- **swift-snapshot-testing** (Point-Free) ✓ added (issue #261) —
  test-only SPM dependency (`SnapshotTesting` in `project.yml`,
  from 1.18.0), linked only into `KestrelTests`. Snapshots the
  SwiftUI editor chrome (tab bar, status line, Quick Open, command
  palette) at both gate widths in light/dark at standard and
  accessibility Dynamic Type sizes, PNGs reviewed in PRs. It does
  *not* snapshot the Metal editor canvas (offscreen UIKit/Metal
  rendering is unreliable; `ImageRenderer` likewise) — that stays
  with the accessibility audit. See "Contrast, snapshot, preview,
  and final-gate layers" above for recording.
- **Mutation testing** — no maintained Swift mutator worth gating on
  today; revisit yearly. The property/parity suites are our substitute.

## Roadmap

**Phase 1 — done in this change.** `scripts/test-gate.sh` (doctor/engine/
daemon/Blood/licenses/app/ui/all), coverage ratchet + baseline (measured:
engine modules 80–99% lines, `KestrelVim`/`KestrelRemote` lowest at ~81%;
`Kestrel.app` 53.6%), test plans, dedicated deterministic gate simulator,
MCP servers registered in `opencode.jsonc`, first Swift Testing suite,
the Finder normalize fix the coverage build surfaced, and polling-based
rewrites of three fixed-sleep recovery-debounce tests that flaked under
parallel simulator load (fixed sleeps are now a documented anti-pattern:
poll with a deadline).

**Phase 2 — visual and framework depth.** swift-snapshot-testing
(test-only) landed for the SwiftUI chrome in issue #261 (editor
frames remain audit-covered — offscreen Metal rendering is not
snapshot-safe); write new engine tests in Swift
Testing and migrate the loop-heavy suites opportunistically; grow
`KestrelIntegrationTests` with real cross-module journeys (open → edit →
undo → save → search across Buffer/Editor/Search/Project); add a dark-
appearance UI configuration to the plan.

**Phase 3 — model-based testing spike.** Trial Tear against
`EditorVimSession`: a Swift `TearHost` in a test-only target, dial-in over
loopback from a KestrelEngine test run on macOS (no simulator needed for
the engine), model = a trivial reference buffer, checks = buffer/selection
invariants we already assert in `RobustnessPropertyTests`. Success
criterion: a shrunk counter-example for a planted bug, replayable from its
token in the normal gate. If it clears that bar, extend to
`KestrelRemoteProto` session handling; if Tear is still too unstable,
port the shrinking idea into `KestrelTestSupport` instead.

**Phase 4 — flake and performance hardening.** Nightly-style local runs
with test repetitions and randomized order for the engine; XCTMetric
budgets for scroll/frame building next to `LaunchPerformanceTests`;
re-enable automatic CI (`.github/workflows/ci.yml` triggers) when the
runners are trusted again — the gate steps map 1:1 onto CI jobs.

## Rules of thumb

- New engine code ships with tests in its module target; prefer Swift
  Testing for new test files, XCTest where a suite already lives.
- A UI-visible change needs the UI plan green, not just unit tests.
- Never fix a flake by retrying in the gate; quarantine with an issue and
  a `XCTSkip` referencing it, or fix the race. Sole exception: the UI
  smoke step retries a failed test once (`-retry-tests-on-failure`),
  because simulator launches intermittently stall under load; retries
  stay visible as flaky in the `.xcresult`, and a test that flakes
  repeatedly is a bug to file, not a retry to widen.
- Coverage floors move only via `UPDATE_BASELINE=1` in a reviewed PR.
- Headless first: if a test needs a window, a human, or the network, it
  belongs in a manually-run suite, not the gate.
