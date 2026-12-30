# Office loop — human verification checklist (Will, iPad Air 4)

> **STATUS: PENDING.** No agent may ever mark this passed. This is the human
> gate (issue #190): run it on the real iPad against the real Mac before the
> office-appliance rescope is considered proven end-to-end. Record pass/fail
> per line, with a photo/screenshot where handy, and post the result on
> [issue #190](https://github.com/WillCraig/kestrel/issues/190).
>
> Companion doc: `docs/office-appliance-plan.md` (the plan). The rescope
> shipped in PR #270 (merged 2026-12-30); this checklist is what remains.

## One-time Mac setup (do this before the first run)

1. **Tailscale** is installed and logged in on the office Mac; `tailscale ip -4`
   prints the tailnet IP (`100.x.y.z`). The iPad is on the same tailnet
   (Tailscale app, signed into the same network).
2. **Daemon binary**: `kestrel-remote` (built from `Packages/KestrelRemoteDaemon`)
   is at `~/.kestrel/bin/kestrel-remote`, `chmod +x`.
3. **Language servers on the Mac**: `pyright-langserver` (npm `pyright`),
   `typescript-language-server`, and `jdtls` (Java 17+) on PATH.
4. **Listener** — socat bound ONLY to the tailnet IP, token in the daemon
   environment, never on the command line, never `0.0.0.0`:

   ```sh
   socat TCP-LISTEN:7899,bind=100.x.y.z,fork,reuseaddr \
     EXEC:"KESTREL_REMOTE_TOKEN=<token> $HOME/.kestrel/bin/kestrel-remote \
          --stdio --require-token --root $HOME/path/to/aoc-2026"
   ```

   Generate `<token>` in the app (Remote Hosts) so it is stored in the iPad's
   Keychain, and put the same value in the daemon's environment.
   A launchd example lives in the README under Remote workspaces.
5. **A workspace to edit**: an Advent of Code Gradle project
   (`gradlew` + `build.gradle` at the root, `…/dayNN/DayNN.java`) plus at
   least one standalone Python file (`day01.py`) in the same root.

## The loop (cold start → done)

### 1. Cold start
- [ ] Kill Kestrel from the app switcher, relaunch on the iPad. An editable
      editor (scratchpad or last workspace) is on screen within a couple of
      seconds; no hang, no blank Metal canvas.

### 2. Connect over Tailscale
- [ ] Sidebar → Development → Remote Hosts: the host entry for the Mac
      (tailnet IP `100.x.y.z`, port `7899`, token from Keychain, **no SSH
      key** — TCP is the only transport after the rescope).
- [ ] Tap **Test**: reports a real handshake and the negotiated capabilities.
- [ ] Open Remote Folder → pick the AoC project root; the sidebar browses the
      host's tree (this proves the first fs round-trip).
- [ ] If the Mac is reachable only via Tailscale: with Tailscale OFF on the
      iPad, Test fails (it should — honest failure); Tailscale back ON,
      reconnect succeeds.

### 3. Open the working files
- [ ] Open `…/day12/Day12.java` (Gradle project) — Java syntax colours load.
- [ ] Open `day01.py` — Python syntax colours load, diagnostics from
      pyright appear in the inspector within a few seconds.

### 4. Auto-pair (run with Vim ON, then toggle Vim OFF in the inspector and repeat)
- [ ] Insert mode, type `(` → `()` appears, caret between the pair. Same for
      `[`, `{`, `"`, `'`.
- [ ] Type `)` when the next char is already `)` → overtype: caret moves,
      nothing inserted, no new undo step (one ⌘Z goes back one pair, not one char).
- [ ] Type `'` before an alphanumeric char (e.g. `don'|t`) → a single `'`
      inserts (apostrophe guard), no pair.
- [ ] Backspace with the caret between an empty `()` → both chars deleted in
      one undo step.
- [ ] Select a word, type `(` → behavior unchanged (no wrap), as designed for
      this phase.
- [ ] IME/dictation or paste of `(` → no pairing (passthrough), as designed.

### 5. Completion at the caret (remote files only)
- [ ] In `day01.py`, insert mode, type `pri` → after a short debounce a
      floating popup appears anchored at the caret listing `print` etc.
- [ ] Keep typing (`prin`) → the list refilters locally, no visible lag.
- [ ] ↑/↓ move the selection; Enter or Tab accepts; the popup inserts the
      word at the caret — the rest of the document is untouched (an edit far
      below the caret must not move: type some sentinel text at the bottom of
      the file first and check it after accept).
- [ ] Esc with the popup open dismisses ONLY the popup — Vim stays in insert
      mode (status bar still shows INSERT).
- [ ] In the Java file, type `Sys` → after jdtls's slow first start,
      suggestions appear; do not judge the first 30 s.
- [ ] With no language server running on the Mac (stop it), typing is normal,
      silent — never blocked, no error spam.

### 6. ⌘R run
- [ ] With `…/day12/Day12.java` open: ⌘R runs `./gradlew run -Pday=12`
      (Run panel Output tab streams it; exit code is reported).
- [ ] With `day01.py` open: ⌘R runs it as a single file (`python3 -u …`),
      puzzle input resolved by convention if present.
- [ ] A failing run shows problems in the Problems tab; tapping one opens the
      file at the reported line.

### 7. Save / reopen
- [ ] Edit both files, ⌘S, close the tabs, reopen from the sidebar — edits
      persisted (confirm on the host if you like: `cat day01.py` in the
      terminal pane).
- [ ] Change a file on the host (`touch` / edit in terminal) — the open clean
      buffer refreshes (daemon file watch).

### 8. Host git through the terminal (the Git-panel replacement)
- [ ] ⌘` opens the terminal pane in the project root; `git status`,
      `git diff`, `git log` work there. (In-app Git UI is gone by design.)

### 9. Reconnect resilience
- [ ] Lock the iPad for a minute, unlock, return to the editor — the session
      either still works or reconnects cleanly on the next action; no phantom
      edits, no silent data loss.

## Result

| Section | Pass | Notes |
|---------|------|-------|
| 1 Cold start | | |
| 2 Tailscale connect | | |
| 3 Open files | | |
| 4 Auto-pair (Vim on) | | |
| 4 Auto-pair (Vim off) | | |
| 5 Completion (py) | | |
| 5 Completion (java) | | |
| 6 ⌘R run | | |
| 7 Save/reopen | | |
| 8 Terminal git | | |
| 9 Reconnect | | |

Anything failing here becomes a fix (small ones in follow-up PRs) or a new
issue; track overall progress on #190.
