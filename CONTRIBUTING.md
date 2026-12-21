# Contributing to Kestrel (app)

This is the Kestrel monorepo: the iPad app shell lives here at the repo root,
and the Rust engine lives in [`core/`](core/README.md) (formerly
`WillCraig/kestrel-core`). Follow [core/CONTRIBUTING.md](core/CONTRIBUTING.md)
for engine work: issue first, one branch per issue via
`gh issue develop N --name <branch>`, `Closes #N` in the PR, small PRs, tests
required, no Zed code.

App-specific:
- Never commit the generated `Kestrel.xcodeproj`; edit `project.yml`.
- UI work: attach simulator screenshots and add/extend XCUITests.
- Engine logic belongs in `core/`, not Swift. Swift owns input, text-input protocols, Metal drawing and platform APIs.

## Local gates and paused CI (Dec 17 2026)

GitHub Actions CI is paused (manual `workflow_dispatch` only) while the
GitHub-hosted runners are unreliable. **Local gates are the gate:**

- Serialize heavy local gates (builds/tests) under `/tmp/kestrel-shell-gate.lock`
  (macOS `shlock`; see the `gate.sh` pattern in recent scratch worktrees).
- Run the full unit tests and the strict iPad UI smoke test
  (`UITests/KestrelUITests`, including the strict accessibility audit) before
  merging, plus a combined-main re-gate after merge.
- CI definitions keep the speed improvements (sim-only core XCFramework,
  cache, PR concurrency, docs-only skip) so future runs are faster when the
  runners return. Re-enable automatic triggers in `.github/workflows/ci.yml`
  when the runner problems are resolved. The XCFramework cache-hit path is
  untested until then.
