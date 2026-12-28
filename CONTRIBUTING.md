# Contributing to Kestrel

Kestrel is a Swift-only monorepo: the iPadOS app shell (SwiftUI/UIKit,
Metal) lives in `Sources/Kestrel/`, the engine lives in the Swift package
`Packages/KestrelEngine/` (modules `KestrelBuffer`, `KestrelText`,
`KestrelTheme`, `KestrelRender`, `KestrelEditor`, `KestrelSyntax`,
`KestrelVim`, `KestrelCommands`, `KestrelSettings`, `KestrelSearch`,
`KestrelProject`, `KestrelRegex`, `KestrelLsp`, `KestrelRemoteProto`,
`KestrelSSH`, `KestrelRemote`, `KestrelTasks`, `KestrelGit`,
`KestrelTerminal`), and the macOS host daemon `kestrel-remote` lives in
`Packages/KestrelRemoteDaemon/`. The app links the engine modules directly
through SwiftPM.

Workflow: issue first, one branch per issue (e.g.
`gh issue develop N --name <branch>`), `Closes #N` in the PR, small PRs,
tests required, no Zed code (ideas yes, source no — see
[LICENSING.md](LICENSING.md)).

## Where code belongs

- **Engine logic belongs in `Packages/KestrelEngine`**, not in the app
  shell. Modules stay platform-neutral where possible (except the
  CoreText/Metal-facing pieces) and depend downward (e.g. `KestrelEditor`
  depends on `KestrelBuffer`/`KestrelText`/`KestrelRender`/`KestrelTheme`/
  `KestrelSyntax`/`KestrelRegex`); don't create cycles or pull UIKit into
  the engine. The only C is the vendored tree-sitter runtime/grammars
  behind `KestrelSyntax`'s Swift interface (MIT; provenance checked by
  `scripts/check-vendored-licenses.sh`). No new third-party Swift/SPM
  runtime dependencies, no libgit2 or other GPL/LGPL code.
- **Shell code belongs in `Sources/Kestrel`**: UIKit/Metal views, input and
  text-input protocols, scenes/windows, sidebar/inspector/find/tasks/
  source-control/settings UI, accessibility, performance plumbing, and
  platform APIs (Files, Keychain, pasteboard, iCloud). Engine-facing
  adapters live in their feature folders under `Sources/Kestrel/` (e.g.
  `Search/EditorFindEngine`, `Tasks/RemoteTaskRunner`,
  `Remote/RemoteWorkspaceFrames`, `Workspace/EditorRecoveryStore`).
- **Host daemon code belongs in `Packages/KestrelRemoteDaemon`**; keep it
  wire-compatible with `KestrelRemoteProto` and test it with its own tests.
- Never commit the generated `Kestrel.xcodeproj` or
  `Sources/Kestrel/Info.plist`; edit `project.yml` and run
  `xcodegen generate`. Never commit build artifacts (`DerivedData/`,
  `.build/`, `*.xcresult`, `docs/benchmarks/`).
- UI work: attach simulator screenshots and add/extend XCUITests in
  `UITests/KestrelUITests` (and unit tests in `Tests/KestrelTests`).
- Engine changes need tests in the matching `Packages/KestrelEngine/Tests/`
  target; run them with `swift test`.

## Local gates and paused CI (Dec 17 2026)

GitHub Actions CI is paused (manual `workflow_dispatch` only) while the
GitHub-hosted runners are unreliable. **Local gates are the gate.** The
canonical gate is `scripts/test-gate.sh` (see [docs/testing.md](docs/testing.md)
for the design, coverage ratchet and tool evaluations):

```sh
scripts/test-gate.sh doctor   # verify tools/simulators/disk
scripts/test-gate.sh fast     # engine + daemon + Blood + licenses
scripts/test-gate.sh all      # everything, incl. app + UI on the gate sim
```

Fast inner loop while iterating (batch related fixes first, then run one
filtered command per area; finish with `test-gate.sh all`):

```sh
scripts/dev.sh engine <filter>   # filtered engine tests, no simulator
scripts/dev.sh unit <filter>     # one filtered unit test (gate iPad)
scripts/dev.sh ui <filter>       # one filtered UI test
scripts/dev.sh build             # compile only
```

The individual commands it wraps, for reference:

- Serialize heavy local gates (builds/tests) on the Mac-wide waiting
  queue (`scripts/with-apple-job-lock.py`, issue #260): the same
  flock/file as Cadentri/MacType (`~/Library/Caches/com.willcsoftware/apple-test.lock`),
  FIFO tickets, current holder and waiting position printed. Both
  `scripts/dev.sh` and `scripts/test-gate.sh` use it; other repos adopt
  it by invoking that script under the same lock (see
  [docs/testing.md](docs/testing.md), "Adopting the Mac-wide queue").
- Engine and daemon package tests (macOS, no simulator needed):

  ```sh
  swift test --package-path Packages/KestrelEngine
  swift test --package-path Packages/KestrelRemoteDaemon
  ```

- License/provenance check (vendored tree-sitter sources/resources):

  ```sh
  scripts/check-vendored-licenses.sh
  ```

- App gates on the dedicated `Kestrel Gate iPad Air 4` simulator. If
  `xcrun simctl list devices available` shows no iPad, install a runtime
  first with `xcodebuild -downloadPlatform iOS`. Use the wrapper — it
  manages the simulator, per-worktree DerivedData, build reuse and the
  Mac-wide queue (raw `xcodebuild test` still works, but is not the
  recommended path):

  ```sh
  scripts/dev.sh build
  scripts/dev.sh unit KestrelTests/AccessibilityTests
  scripts/dev.sh ui KestrelUITests/MarksJumpsPanelTests/testJumpListShowsMarkers
  scripts/dev.sh reset   # explicit only: erase the gate simulator
  # Generic iOS device compile/link gate, no signing (queued like the rest):
  python3 scripts/with-apple-job-lock.py --label kestrel:generic-build -- \
    xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel \
      -destination 'generic/platform=iOS' -configuration Debug \
      CODE_SIGNING_ALLOWED=NO
  ```

- Run the full unit tests and the strict iPad UI smoke test
  (`UITests/KestrelUITests`, including the strict accessibility audit) before
  merging, plus a combined-main re-gate after merge.
- CI definitions keep the speed improvements (concurrency, docs-only skip
  in the commented triggers) so future runs are faster when the runners
  return. Re-enable automatic triggers in `.github/workflows/ci.yml` when
  the runner problems are resolved.

## Agent hygiene

Follow `AGENTS.md`: commit and push early and often on your branch (a WIP
commit is fine), open a PR against `main` with `Closes #N`, leave the
worktree git-clean and pushed, delete your branch after merge, and clean
your build artifacts (`.build/`, `DerivedData/`, generated
`Kestrel.xcodeproj`/`Info.plist`, `*.xcresult`). Never settle, archive or
hide T3 threads.
