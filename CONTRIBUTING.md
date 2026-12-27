# Contributing to Kestrel (app)

This is the Kestrel monorepo: the iPad app shell lives here at the repo root
and the (pure-Swift) engine lives in
[`Packages/KestrelEngine`](Packages/KestrelEngine), plus the remote daemon
package in `Packages/KestrelRemoteDaemon`. The Rust core (`core/`, formerly
`WillCraig/kestrel-core`) was removed in S11 (2026-12-26) once the Swift
port reached parity. For engine work: issue first, one branch per issue via
`gh issue develop N --name <branch>`, `Closes #N` in the PR, small PRs, tests
required, no Zed code.

App-specific:
- Never commit the generated `Kestrel.xcodeproj`; edit `project.yml`.
- UI work: attach simulator screenshots and add/extend XCUITests.
- Engine logic belongs in `Packages/KestrelEngine` (or `Packages/KestrelRemoteDaemon` for the host daemon), not in the app shell. The shell owns input, text-input protocols, Metal drawing and platform APIs.

## Local gates and paused CI (Dec 17 2026)

GitHub Actions CI is paused (manual `workflow_dispatch` only) while the
GitHub-hosted runners are unreliable. **Local gates are the gate:**

- Serialize heavy local gates (builds/tests) under `/tmp/kestrel-shell-gate.lock`
  (macOS `shlock`; see the `gate.sh` pattern in recent scratch worktrees).
- Run the full unit tests and the strict iPad UI smoke test
  (`UITests/KestrelUITests`, including the strict accessibility audit) before
  merging, plus a combined-main re-gate after merge.
- CI definitions keep the speed improvements (PR concurrency, docs-only
  skip) so future runs are faster when the runners return. Re-enable
  automatic triggers in `.github/workflows/ci.yml` when the runner problems
  are resolved.
