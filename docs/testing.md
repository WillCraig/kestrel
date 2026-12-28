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
`blood`, `licenses`, `app`, `ui`. Heavy steps serialize under
`/tmp/kestrel-shell-gate.lock` (same lock as the older
`scripts/swift-rewrite-gate.sh`, which still works but is superseded by
`test-gate.sh`). Artifacts (xUnit XML, `.xcresult` bundles, coverage JSON)
land in `$TMPDIR/kestrel-gate` (`KESTREL_GATE_ARTIFACTS` to override), never
in the repo.

### Simulator discipline

The app and UI steps use a **dedicated simulator**, `Kestrel Gate iPad Air
4` (820×1180pt, the width that hid the issue #96 toolbar bug), created on
first use. The gate never touches anyone's personal simulators. Before UI
tests it erases that simulator, boots it headlessly, and pins appearance
(light) and the status bar (9:41, full battery/wifi) so screenshots and
accessibility state are deterministic. UI tests run through the
`Kestrel-UI` test plan, serially (`-parallel-testing-enabled NO`), and unit
tests through `Kestrel-Unit` (see `TestPlans/`).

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
2. UI coverage is 8 tests for a 56k-line app shell; no screenshot/snapshot
   regression beyond the strict accessibility audit in the smoke test.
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
- **swift-snapshot-testing** (Point-Free) — test-only SPM dependency,
  approved but not yet added. Phase 2: snapshot the Metal editor's
  rendered frames and key SwiftUI panels at the Air-4 size in both
  appearances, PNGs reviewed in PRs. This is the snapshot layer XCUITest
  screenshots can't be (fast, in-process, no simulator).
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

**Phase 2 — visual and framework depth.** Add swift-snapshot-testing
(test-only) for editor frames and panels; write new engine tests in Swift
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
