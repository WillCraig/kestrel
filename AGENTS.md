# kestrel — agent instructions

See README.md for the project. Kestrel is scoped as a **personal office
appliance** (iPad editor + Mac host over Tailscale; in-app Git/DAP/SSH are
gone). Rescope plan: `docs/office-appliance-plan.md`. Real-device proof is
**issue #190** / `docs/office-loop-checklist.md` (agents do not mark it
passed). `docs/remote-security-design.md` is historical (pre-rescope Rust
era); current transport/security copy lives in README.

## Testing map (fast loop)

- Engine: `scripts/dev.sh engine <filter>` (no simulator)
- App logic: `scripts/dev.sh unit <filter>` (one test, gate iPad)
- UI/visual: `scripts/dev.sh ui <filter>`; compile only: `scripts/dev.sh build`
- Erase gate sim only via `scripts/dev.sh reset` or the final gate
- Batch related fixes before retesting; format only changed lines
- Heavy jobs queue Mac-wide: `scripts/with-apple-job-lock.py` (one at a time)
- Reports print every failure (`scripts/test-report.py`); full logs in artifact dirs
- Flake: rerun only that test once, same build; same failure ×2 fixes → stop, inspect artifacts
- Finish: `scripts/test-gate.sh all` (strict final gate, erases sim for UI)

<!-- will-agent-hygiene v4 2026-12-21 -->
## Agent hygiene — finish clean (hard rule)

### ⛔ UNCOMMITTED OR UNPUSHED WORK AT THREAD END = TASK FAILED

Will, Dec 21 2026: "committing and pushing is important, leaving
uncommitted and unpushed work is unacceptable." This is not cleanup. It is
the deliverable. Work that exists only on one disk, in one worktree, in one
thread's context, does not exist — it gets lost, stranded behind a dirty
tree, or rediscovered weeks later by an audit. Code quality does not excuse
it: **a brilliant change left uncommitted or unpushed is a failed task. A
rough WIP committed and pushed is a successful handover.**

- **Commit and push early and often.** First meaningful change: commit+push.
  Before a long build, test run, or risky refactor: commit+push. Whenever
  you have something you would hate to lose: commit+push. Do not save it all
  for the end — threads die, credits run out, machines fill up.
- **WIP commits are fine. Always.** `wip:`, broken build, failing tests,
  half a zone — all fine on your own branch, as long as it is pushed and
  the report says what state it is in. Never leave work local because it
  is "not ready."
- **If you cannot finish, you still push.** Commit everything that exists,
  push it, and say plainly what is done and what is not.
- **Verify the push, don't assume it.** Before your final report:
  `git status --porcelain` empty (or only named, explained leftovers),
  branch has an upstream, ahead count 0. A commit you only made locally
  is unpushed work.
- **If you truly cannot push, say so LOUDLY.** First line of the report,
  not a footnote: `⚠️ NOT PUSHED: <exact reason> <branch> <commit> <path>`.
  Reasons that count: no remote, auth failure, push rejected and
  unresolvable, secrets in the diff. "Ran out of time" and "forgot" do
  not count. Still commit locally even then, unless secrets prevent it.
- **Never commit secrets to satisfy this rule.** `.env`, keys, tokens,
  credentials, personal data stay out. If the diff contains them, commit
  everything else, push that, and flag the held file loudly.
- **Only exceptions:** the brief explicitly says read-only / no commits /
  no push, or there was genuinely nothing to change. Say which exception
  applies in the report. Silence is not an exception.

**Every final report MUST include, explicitly:**
`branch: <name> | commit: <sha> | pushed: YES (ahead 0) / NO + why | PR: <url or none + why> | worktree: <path> safe to remove: yes/no + why`
No such line = not done, whatever else the report claims.

### The rest of finishing clean

You are not done when the code works. You are done when nothing you created
is left lying around. Disk and branches have run away before (Mac 5 GiB free,
Dec 2026); do not add to it.

1. **Work only where you were put.** Your assigned worktree/project. Never
   edit root `main`, never scratch-clone a repo that has a registered T3
   project, scratch in `/tmp`, not the repo.
2. **PR it.** Code changes go up as a PR against `main` (`Closes #N` when
   there is an issue, tests actually run with counts). Docs-only and
   clean+safe+green PRs self-merge; holds are only art gates Will named,
   data/signing/release risk, credentials, destructive ops, explicit
   eyeballs. Merge with `--delete-branch` (repos also delete head on merge).
   Never squash a subtree/monorepo history merge — merge commit.
3. **Delete your branch when it lands.** After merge/close: remote branch
   gone (verify), local branch deleted, `git fetch --prune`. Never delete
   `main`, long-lived/kept branches named in the brief, or anyone else's
   branch.
4. **Clean your build artifacts before you finish.** Remove what you made:
   `target/`, DerivedData for your build, `.build/`, `node_modules` you
   installed, renders/exports not committed. Regenerable = delete it.
   Never delete tracked files, user data, caches other threads are using,
   or anything outside your worktree you did not create.
5. **Worktree:** you usually cannot remove the worktree you are running in.
   Leave it **git-clean and pushed** so settle can remove it, and end your
   report with the exact worktree path + `safe to remove: yes/no + why`.
   If you are a coordinator/merger, remove finished slices' worktrees
   yourself (`git worktree remove`, then prune) — never dirty, unpushed,
   live, or coordinator trees.
6. **NOBODY settles T3 threads except Will himself.** Will, Dec 21 2026
   3:23 PM ET: "Yes do that. I was working on these browser extension
   threads and they are just disappearing. Be sure to let me work in t3
   now. It is not your primary situation anymore." Do NOT settle, archive,
   shut, snooze, or hide your own thread or any other thread — not on
   completion, not after a report is read, not as cleanup, not as a
   coordinator, not ever. This OVERRIDES any older wording anywhere:
   "settle yourself" (v1/v2), "coordinator settles after review" (v3),
   completion-driven settling, repo AGENTS.md, project READMEs, briefs
   repeating old blocks. Only exception: Will himself, in that moment,
   explicitly naming a thread to settle. A brief from an agent does not
   count. T3 is Will's primary work surface now; Muse/agents work there
   only when Will explicitly asks, do not manage or clean his sidebar,
   and do not touch his threads. Finished threads stay visible. Period.
7. **Check disk before heavy builds.** Under 20 GiB free: no parallel
   build-heavy work; clean your own artifacts first or report. Never dump
   whole config directories or print secrets.
8. **Hygiene line:** the branch/commit/pushed line above, plus branch
   deleted or why not, artifacts cleaned (approx size), thread
   left unsettled for review. No hygiene line = not done.
9. **ENV: `grep` is bgrep (Blood, ripgrep-flavored) on this machine** —
   do NOT use `-r` (recursive is default with a directory; `-r` means
   `--replace` and corrupts output), do NOT use `-E` (means `--encoding`;
   plain regex supports alternation, use `-P` for PCRE), use `-g`/`--glob`
   not `--include`. System grep is `/usr/bin/grep` if GNU semantics are
   required.

If a brief contradicts this (e.g. "no merge", "keep the worktree"), the
brief wins for that item — say which item you skipped and why. A brief
that simply doesn't mention committing does NOT waive the commit+push rule.
<!-- /will-agent-hygiene -->

<!-- CODEGRAPH_START -->
## CodeGraph

In repositories indexed by CodeGraph (a `.codegraph/` directory exists at the repo root), reach for it BEFORE grep/find or reading files when you need to understand or locate code:

- **MCP tool** (when available): `codegraph_codegraph_explore` answers most code questions in one call — the relevant symbols' verbatim source plus the call paths between them, including dynamic-dispatch hops grep can't follow. Name a file or symbol in the query to read its current line-numbered source. If it's listed but deferred, load it by name via tool search.
- **Shell** (always works): `codegraph explore "<symbol names or question>"` prints the same output.

If there is no `.codegraph/` directory, skip CodeGraph entirely — indexing is the user's decision.

OpenCode puts the MCP server's key in front of each tool's name, so it lists this tool as `codegraph_codegraph_explore` where other agents list `codegraph_explore`; if the server is registered under another key, that key replaces the first `codegraph_`.
<!-- CODEGRAPH_END -->
