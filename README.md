# Kestrel

Kestrel is a personal office appliance: an iPad code editor (iOS 17+, iPad
only) for hardware-keyboard editing — mostly Vim — of Advent of Code /
LeetCode-style files on a Mac host over Tailscale, with language-server
completions at the caret and one-keystroke runs whose output streams back on
the iPad. MIT licensed. In active development (0.1.0).

Scope is deliberately narrow: connect to your own Mac, edit, complete, run,
read output. Everything else is either deleted (in-app Git, DAP debugging,
SSH transports) or frozen (Vim feature work, project search, the legacy
render path). If you want a general-purpose developer editor, this is not it.

This repository is the **Swift-only Kestrel monorepo**: the **iPadOS app
shell** (SwiftUI/UIKit, Metal) lives in `Sources/Kestrel/`, and the **engine**
— rope buffer, text shaping, editing model, tree-sitter syntax, search,
regex, Vim, commands, settings, LSP, tasks and problem matching, remote wire
protocol, crash recovery and terminal — lives in the local Swift package
**[`Packages/KestrelEngine/`](Packages/KestrelEngine/)**. The macOS host
daemon (`kestrel-remote`) is the separate Swift package
**[`Packages/KestrelRemoteDaemon/`](Packages/KestrelRemoteDaemon/)**. The app
links the engine modules directly through SwiftPM (`project.yml`).

## Architecture

Everything is Swift end to end: the UIKit/Metal app shell sits on the
`Packages/KestrelEngine` Swift package, whose modules are platform-neutral
(except CoreText/Metal-facing pieces) and unit-testable with `swift test`:

- **Engine modules** — `KestrelBuffer` (piece-rope text, indices, anchors,
  load/encoding), `KestrelText` (CoreText shaping/layout/wrap), `KestrelTheme`
  (palettes, scope resolution), `KestrelRender` (frame primitives, KDL1
  codec, encoded-frame builder), `KestrelEditor` (one `Editor` per document:
  selections, undo tree, movement, find/replace, folds, dirty state,
  layout/frame), `KestrelSyntax` (vendored tree-sitter C runtime behind a
  Swift interface + MIT grammars, queries, incremental highlight, fold,
  indent, brackets, outline, Blood fallback lexer), `KestrelVim` (state
  machine, motions/operators, ex, search, registers, mappings, ideavimrc,
  Which-Key), `KestrelCommands` (registry, keymaps, palette),
  `KestrelSettings` (JSONC, layers), `KestrelSearch` (fuzzy matcher, finder
  index, project search), `KestrelProject` (fs abstraction, scan/ignore,
  recovery store), `KestrelRegex` (linear-time regex engine), `KestrelLsp`
  (JSON-RPC, diagnostics, completion, registry), `KestrelRemoteProto`
  (length+JSON framing, handshake/capabilities, v1/v2 messages),
  `KestrelRemote` (client channel/bootstrap/exec/fs/search),
  `KestrelTasks` (task specs, defaults, run plans, `TaskRunner`, problem
  matchers, JUnit/Gradle results), and `KestrelTerminal` (VT parser, styled
  grid, scrollback).
- **Documents** — each open document has a `NativeEditorDocument`
  (`Editor/Native/NativeEditorDocument.swift`) owning one
  `KestrelEditor.Editor`: the single authority for text, selections, undo,
  folds, saved baseline, syntax highlights and composition. The Metal editor
  renders live frames built from that engine layout (`LiveEditorFrameSource`
  → `KestrelRender` → `MetalEditorRenderer`); the older `EditorFrameBuilder`
  + KDL1 `DisplayListCodec` path is retained as a legacy fallback/parity
  path (the same wire format `KestrelRender` ports).
- **Vim semantics** — `KestrelVim` drives modes, motions, operators, ex,
  search, registers and Which-Key. The shell feeds keys through the
  engine's `EditorVimSession`, bound to the document's single
  `KestrelEditor.Editor` authority — there is no shell-side copy of the
  text (`Editor/Vim/VimController.swift`); the view applies engine
  snapshots and mirrors clipboard/cmdline history.
- **Syntax colours** — `Editor/Render/SyntaxHighlighting.swift` uses the
  native `KestrelSyntax` tree-sitter engine and `KestrelTheme` scope colours
  over the visible line window.
- **Find/replace** — in-file find runs `Search/EditorFindEngine.swift` over
  `KestrelEditor`'s find/replace on `KestrelRegex` (linear-time,
  Rust-compatible dialect), with the older ICU-backed Swift mirror
  (`Search/FindReplaceEngine.swift`) as fallback. The two engines differ —
  a pattern can be valid on one path and invalid on the other; unifying them
  is a known limit below. Project search (⌘⇧F) walks files locally with the
  Swift mirror or runs on the host (remote).
- **Remote workspaces and tasks** — pure state machines in
  `KestrelRemoteProto`/`KestrelRemote`/`KestrelTasks` wrapped by
  `Remote/RemoteWorkspaceFrames.swift` and `Tasks/RemoteTaskRunner.swift`:
  they build every wire frame, route responses by request id and do no I/O
  themselves. The shell owns the byte transport (`RemoteFrameChannel`,
  `TCPRemoteFrameChannel` — TCP+token is the only transport), session/gating
  policy and UI. The macOS daemon `kestrel-remote` lives in
  `Packages/KestrelRemoteDaemon/`.
- **Crash recovery** — recovery entries come from
  `KestrelProject.RecoveryStore` through `Workspace/EditorRecoveryStore.swift`
  (format v3 write, v1–v3 read).

## Build

Prerequisites: Xcode (iOS 17+ SDK), XcodeGen (`brew install xcodegen`), and
an iPad simulator runtime (none ships preinstalled with Xcode; install one
with `xcodebuild -downloadPlatform iOS` if `xcrun simctl list devices
available` shows no iPad). No extra toolchain setup is needed:

```sh
xcodegen generate
open Kestrel.xcodeproj
```

`Kestrel.xcodeproj` and `Sources/Kestrel/Info.plist` are generated from
`project.yml` and gitignored. Never commit them; edit `project.yml` instead.

### Local gates

CI (`.github/workflows/ci.yml`, `macos-latest`) is **manual-only**
(`workflow_dispatch`) while GitHub-hosted runners are unreliable; local gates
are the gate. From the repository root:

```sh
# Engine and host-daemon package tests (macOS, no simulator needed)
swift test --package-path Packages/KestrelEngine
swift test --package-path Packages/KestrelRemoteDaemon

# License/provenance check for vendored tree-sitter sources and resources
scripts/check-vendored-licenses.sh

# App: generate, then unit tests on an iPad simulator
xcodegen generate
UDID=$(xcrun simctl list devices available | /usr/bin/grep -F iPad \
  | /usr/bin/grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' | head -n 1)
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests

# UI smoke test, one test at a time (never parallel)
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelUITests -parallel-testing-enabled NO

# Generic iOS device build (compile/link gate, no signing)
xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel \
  -destination 'generic/platform=iOS' -configuration Debug CODE_SIGNING_ALLOWED=NO
```

The fast inner loop is `scripts/dev.sh` (see `docs/testing.md`); the strict
final gate is `scripts/test-gate.sh all`. Serialize heavy local builds/tests
under `/tmp/kestrel-shell-gate.lock` (`shlock`; see
`scripts/swift-rewrite-gate.sh` and `CONTRIBUTING.md`).

## The editor surface

The editor pane is a `CAMetalLayer` view (`Editor/Render/MetalEditorView`):
a 120 Hz `CADisplayLink` encodes a frame only when something changed
(edit, scroll, selection, caret blink, resize), with damage-rect partial
redraws into a retained backing texture. Live frames come from the
`NativeEditorDocument` engine layout (CoreText shaping in `KestrelText` /
`KestrelRender` via `LiveEditorFrameSource`) into `MetalEditorRenderer` and
a glyph atlas. When Metal is unavailable, a plain `TextEditor` fallback
remains.

Text input (`Editor/Input/`) implements the `UITextInput` contract in
UTF-16 via a cached, boundary-snapping `UTF16OffsetMap`, with IME marked
text handled by a pure `MarkedTextState` machine (dictation arrives through
the same path), autocorrection/smart punctuation off for code, and a
data-driven hardware keymap (`EditorKeyCommands`) that generates the
`UIKeyCommand`s and their dispatch from one table.

**Auto-pair brackets and quotes** (`Editor/Input/AutoPairPlanner.swift`,
on by default; Settings → Editing → Auto-pair Brackets): typing `(`, `[`,
`{`, `"` or `'` (per-language table from `KestrelSyntax`) inserts the pair
with the caret between; typing a closer right before the same closer
overtypes; Backspace between an empty pair deletes both as one undo step;
an apostrophe before an alphanumeric inserts singly. Works with Vim on and
off; IME composition, column selection and multi-character input never
pair.

**Completions at the caret** (`Editor/Input/`, remote documents only): as
you type an identifier (debounced ~300 ms after the edit syncs to the host),
or manually with **Ctrl+Space**, the host language server's suggestions
appear in a floating popup anchored at the caret — label + detail rows,
up/down navigation, Enter or Tab to accept, Esc to dismiss only the popup
(Vim stays in insert mode). Typing refilters locally; accepting replaces
just the current word in one undo step. No server / not ready / error →
silent no-op while typing (manual invocations may surface the workspace
error). Java → `jdtls`, Python → `pyright-langserver`, TypeScript/
JavaScript → `typescript-language-server`; no other languages are
configured.

Touch and Pencil (`Editor/Touch/`, pure `TouchSelectionPlanner` + UIKit
glue): tap places the caret, double-tap selects a word, triple-tap a line,
drag selects, tap-hold-then-drag runs the loupe, selections get draggable
(and VoiceOver-adjustable) handles, Pencil hover previews the caret, and
Scribble is suppressed in code. Two-finger tap undoes, three-finger tap
redoes, three-finger swipes undo/redo/cut/copy, pinch-out pastes; the edit
menu carries Undo/Redo alongside Copy/Cut/Paste/Select All.

Trackpad/pointer (`Editor/Pointer/`): I-beam cursor over text, click /
double-click word / triple-click line / Shift-click extend / drag select,
Option-drag column (rectangular) selection — edits then act on every
segment as one undo step — 120 Hz momentum scrolling, and a right-click
context menu. Pointer decisions are pure planners
(`PointerSelectionPlanner`, `MomentumScroller`) covered without hardware.

### Themes and fonts

Settings → Theme picks the palette: fresh installs default to **Dracula
Colorful**; Automatic (Dracula, switching to high-contrast under Increase
Contrast), classic Dracula, **Light** (Kestrel Day values) and
**High Contrast** are one tap away. Per-mode Vim colours (NORMAL pink,
INSERT green, VISUAL purple, REPLACE red) paint from the same palette.
Settings → Editor Font picks the (monospace) family and size — including
the bundled OpenMono option (SIL OFL 1.0; license shipped in the app bundle)
beside SF Mono, Menlo, Courier New, Courier and PT Mono; both persist and
apply live, the size also follows a two-finger pinch and ⌘+/⌘−/⌘0.
Gutter-width changes repaint fully, and hit-testing offsets by the same
gutter width the builder paints.

## Vim mode

`Editor/Vim/` puts a full Vim UI on the Metal editor (default ON; toggle
in the inspector). All semantics live in the `KestrelVim` engine package;
Swift is platform glue: key routing (`VimKeyPlanner`, pure and unit-tested),
status bar, Which-Key popup, ex line, output panel, and effect execution.
Keys feed the engine's `EditorVimSession`, which writes the document's
single `Editor` authority directly — the view applies snapshots, and there
is no second copy of the text to drift.

Routing while Vim is on: plain/Shift/Ctrl/Alt keys and sequences go to the
engine; any Cmd chord stays on the app keymap; the completion popup owns
its keys first while visible. Esc arrives from the Esc key, Ctrl-[, or a
Caps Lock remapped to Escape in iPadOS Settings. Arrows, Home/End and
paging are engine keys per mode. The status bar shows the engine-driven
mode and `showcmd`; the caret changes shape by mode. After the leader
(Space), Which-Key appears at the engine's configured delay.
`:`/`/`/`?` open the ex line with incsearch, history recall and Tab
completion; `:registers`/`:marks` output lands in a panel above the status
bar. With `clipboard=unnamedplus`, engine clipboard callbacks bridge yanks
to `UIPasteboard` both ways. `gf`/`gF` resolve through the engine's
`open_file` effect; `ZZ`/`ZQ`, ranged `:bd`, and cmdline
`<C-U>`/`<C-W>`/history recall are engine-owned. The shell keeps the
engine's page/wrap sizes matched to the viewport, pushes detected indent
as `shiftwidth` plus a per-extension `commentstring`, and reads the status
`options` (number/wrap/scrolloff/timeouts) for the chrome. Your vimrc
loads from Files (security-scoped bookmark, reloads on change, diagnostics
shown); "Reset to Will's defaults" reloads the shipped ideavimrc — whose
`<leader>` groups cover files, search, git-hunk jumps, run tasks (Space d
keeps IDEA's key names aliased to run/cancel/panel), windows, diagnostics
and more.

Live feedback highlights: the highlightedyank flash (~400 ms, opted in via
the shipped config's `:set highlightedyank`), Easymotion jump labels
(including sneak gestures and `<Plug>(easymotion-…)` mappings), and a
status-bar search position (`1 of 12`) — literal patterns only; regex
patterns show no count (see Known limits).

## Find and project search

**⌘F** opens the in-file find bar: query and replace fields with
match-case, whole-word and regex toggles (`^`/`$` anchors,
`$1`/`${name}`/`$$` capture expansion in replacements), an `N of M`
counter, previous/next (**⌘G** / **⌘⇧G**), Replace and Replace All, each
replace one undoable edit. In-file find runs on `EditorFindEngine` over
`KestrelEditor`/`KestrelRegex` with the ICU-backed Swift mirror as
fallback; the two engines differ — `KestrelRegex` rejects
lookaround/backreferences that ICU accepts.

**⌘⇧F** opens project search: results grouped by file with the match
highlighted, tap to jump, an optional include glob (`*.py`, `src/**/*.py`),
and Replace All with a per-file before/after preview — open documents are
replaced in the editor, other files on disk atomically. Local search walks
the open workspace; remote workspaces search on the host through the
connected session.

## Files, workspaces and the Scratchpad

**Local workspaces** (`Workspace/`): open any folder from Files via the
document picker; security-scoped bookmarks persist with stale recovery and
a recents list. The sidebar tree works on disk as-is — **New File / New
Folder**, **Rename**, **Delete** (always confirmed) — with name validation
that refuses to clobber, renames re-pointing open tabs while preserving
dirty buffers, off-main-thread listings in 250-row windows, and a kernel
vnode `DirectoryWatcher` refreshing visible folders when files change
outside Kestrel (clean documents reload in place). Saves are atomic
(temp sibling, fsync, rename; permissions preserved). Saving over a file
that changed on disk pauses for an explicit overwrite/reload choice, and
switching or closing a workspace with unsaved changes prompts first.
Crash-recovery entries from the `KestrelProject` recovery store can be
restored or discarded on launch (`Scenes/UnsavedChangeViews.swift`, which
also diffs an externally changed file against your buffer line by line
before you choose).

**Scratchpad** (`Scratchpad/`): a pinned sidebar row (plus a “+” for a new
timestamped file) rooted at an iCloud Drive › Kestrel folder when the
iCloud capability is present, falling back to On My iPad › Kestrel
otherwise. Scratchpad files autosave (debounced; tab switches flush; a file
changed elsewhere raises a conflict instead of being overwritten), the root
sorts loose files most-recent first, and project subfolders inside it work
as normal workspaces. Reach it from anywhere with **⌘⇧J**, the command
palette, the Home Screen quick actions, or the **Open Scratchpad** /
**New Scratch File** App Intents (Shortcuts, Siri, Spotlight).

## Windows and scenes

Every editor window is its own SwiftUI scene (`Scenes/`, `KestrelApp`):
open as many windows as iPadOS allows (Stage Manager), “open in new
window,” drag tabs between windows and drop files in. Layout adapts to the
space — Slide Over / compact widths use a sheet file browser, regular
width gets a persistent sidebar, and a connected external display runs as
an independent scene (sidebar + inspector) instead of mirroring the main
screen. Window state (workspace, tabs, caret) restores per scene.

The chrome follows a desktop-editor (Zed/LazyVim) layout: an integrated
title bar (sidebar toggle, workspace name, centered ⌘P search pill, tiered
icon actions), flush rectangular tabs that merge into the editor canvas,
one tabbed bottom dock for the run panel / terminal / project search
(⌘J / ⌘` switch tabs), and a single-row status line (Vim mode pill, file,
problems, Ln/Col). Quick Open (⌘P) and the command palette (⌘⇧P) are
floating palettes with ↑/↓ selection. Density scales up at accessibility
Dynamic Type sizes (44pt targets, two-row status bar) so the audit-sized
layout never clips.

## Remote workspaces: TCP+token over Tailscale

Kestrel connects to exactly one kind of host endpoint: a `kestrel-remote`
daemon reached over **plaintext TCP with a shared-secret token**, intended
to run on your own Mac, reachable from the iPad through **Tailscale** (or
any private network you control). There is no other transport — in-app
SSH, Git and DAP are gone.

**Host setup (once, on the Mac):**

1. Install the daemon binary at `~/.kestrel/bin/kestrel-remote` (build it
   from `Packages/KestrelRemoteDaemon`, `chmod +x`).
2. Install the language servers you want on `PATH`:
   `pyright-langserver` (npm `pyright`), `typescript-language-server`,
   and/or `jdtls` (Java 17+).
3. Run Tailscale and note the Mac's tailnet IP (`tailscale ip -4` —
   typically `100.x.y.z`).
4. Expose the daemon bound **only to the tailnet IP**, with the token in
   the daemon's environment (never on its command line):

   ```sh
   socat TCP-LISTEN:7899,bind=100.x.y.z,fork,reuseaddr \
     EXEC:"KESTREL_REMOTE_TOKEN=<token> $HOME/.kestrel/bin/kestrel-remote \
          --stdio --require-token --root $HOME/path/to/aoc-2026"
   ```

   A launchd agent keeps it up (the token rides the daemon's inherited
   environment, never its command line):

   ```xml
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0"><dict>
     <key>Label</key><string>com.willcraig.kestrel-remote</string>
     <key>ProgramArguments</key><array>
       <string>/opt/homebrew/bin/socat</string>
       <string>TCP-LISTEN:7899,bind=100.x.y.z,fork,reuseaddr</string>
       <string>EXEC:$HOME/.kestrel/bin/kestrel-remote --stdio --require-token --root /Users/you/aoc-2026</string>
     </array>
     <key>EnvironmentVariables</key><dict>
       <key>KESTREL_REMOTE_TOKEN</key><string>your-shared-secret</string>
     </dict>
     <key>KeepAlive</key><true/>
   </dict></plist>
   ```

   (Adjust to taste; the load-bearing invariants are: bind the specific
   tailnet interface address — never `0.0.0.0` or a LAN address — and
   always run the daemon with `--require-token`.)

**iPad side:** sidebar → **Remote Hosts** → add a host (name, the Mac's
tailnet IP, daemon port 7899, workspace roots, and the daemon token —
generate one there; it is stored in this iPad's Keychain). **Test** runs a
real handshake over the transport and reports the negotiated capabilities,
with authentication failures called out distinctly. **Open Remote
Folder…** picks a host and one of its workspace roots; the sidebar then
browses the host's tree, files open/edit/save on the host, the daemon's
file watch refreshes listings and clean buffers live, project search runs
on the host, tasks execute there, and the folder's language server runs
there too — diagnostics in the inspector, completions at the caret.

**Security posture, plainly.** The wire is not encrypted: on the tailnet
that is usually acceptable (WireGuard underneath), but understand that
file contents, output and the token itself cross the TCP connection
readable by anything on the path, and the token is a bearer secret. The
`--require-token` gate stops unauthenticated sessions — the daemon refuses
any session whose Hello does not present the token before any capability
is granted — but it is an authentication floor, not confidentiality.
Binding to the tailnet IP only is what keeps the surface private; the
token alone on a LAN address would be a mistake. The daemon also confines
Fs/Search paths and session cwds to its `--root`s.

The one-time office-loop checklist for a real iPad lives in
[`docs/office-loop-checklist.md`](docs/office-loop-checklist.md); the
rescope plan with per-phase evidence is
[`docs/office-appliance-plan.md`](docs/office-appliance-plan.md).

## Interactive terminal on the remote host

**Command-Backtick** (`` ⌘` ``) or **⌘\\** (or the toolbar More menu's **Show Terminal** / command palette
"Show Terminal") opens the bottom terminal pane (`Terminal/`). With a
remote host connected, the pane asks the daemon for an interactive PTY
session in the open remote folder (or the daemon's first root) and renders
its output with `KestrelTerminal`'s VT parser, styled grid, scrollback and
reflow; the pane uses the editor's theme and font settings. Hardware
keyboard input includes Ctrl combos, arrows, Home/End, PageUp/PageDown,
Delete, Esc, Tab and paste (⌘V); resizing the pane/window sends
`pty_resize` so `stty size` on the host matches the pane. Drag or
Shift-PageUp/PageDown scrolls scrollback; a long-press drag selects text
for ⌘C copy (⌘A selects all retained rows). The `pty` capability is
negotiated in the handshake and gated exactly like `exec`/LSP/FS — token
auth, roots checks, and `--require-token` all apply. This is also where
host-side `git` lives now: clone, branch, commit and push from the
terminal on the Mac.

## Run, build and test on the remote host

`Tasks/` wires the `KestrelTasks` engine into the window. The toolbar
**Run** menu runs the first build/run/test task (**⌘B / ⌘R / ⌘U**),
**Rerun Last Task** (**⌘⇧R**) repeats the last expanded command, **⌘J**
toggles the bottom run panel, and **⌘⇧P** opens a command palette over
every available task. Tasks come from `.kestrel/tasks.json` in the
workspace folder (`{"version": 1, "tasks": [{"label", "command", "args",
"cwd", "env", "group"}]}`, with `$FILE`/`$ROOT`/`$LINE` expansion) or,
when no file is present, from built-in per-kind defaults detected from
root marker files — `./gradlew build|run|test` for Gradle/Java projects,
`swift`/`cargo`/`make`/`python3`/`npm` equivalents otherwise (plus a
Python `$FILE` run task for Advent-of-Code-style folders with no marker).
The panel footer picks the remote host and workspace folder tasks run in.

Runs stream into the panel's **Output** tab and are parsed live into the
**Problems** tab (Swift/clang/GCC/Rust/TypeScript/Python/Java diagnostic
shapes, ANSI-stripped, chunk-split safe); tapping a problem opens its file
at the reported line/column. Execution is live through `RemoteExecTransportBridge`
over one TCP channel per run to `kestrel-remote` on the selected host;
hosts without a reachable endpoint finish with an honest `unavailable`
naming the exact command that would run. Task config/defaults and the
shell-side problem-matcher mirror stay in `Tasks/` for discovery/UI
continuity; the engine path is pinned against a fake daemon speaking the
genuine wire format (`RemoteTaskRunnerTests`).

**Run what you're looking at** (`Tasks/RunConfig.swift`): ⌘R follows the
open file, not just the first task in a group. In a Gradle project
(`gradlew` + `build.gradle[.kts]` at the root) an open
`…/day12/Day12.java` runs `./gradlew run -Pday=12` with the workspace as
cwd — the project's own `Input` helper finds `inputs/day12.txt`, so no
stdin is attached — and ⌘⇧R reruns exactly that. Without a project plan,
single-file defaults apply (`java Day01.java`, `python3 -u day01.py`,
compiled `rustc`/`cc`/`c++` pairs), with the day's puzzle input resolved
by convention (`inputs/dayNN.txt`, `dayNN.txt`, `input.txt`, …) and fed to
stdin or passed as an argument. Multi-step plans run compile-then-run
through the same transport: each step must exit 0 before the next starts,
into one scrollback and problems list.

When a run fails, its problems show where they belong: squiggle underlines
and gutter markers in the editor, a Problems tab grouped by file with
context lines and expandable, tappable stack traces (JUnit/Gradle frames
skip to your first user frame; bare stack-frame names like `Day01.java:42`
resolve by basename search under the workspace), and the same set on the
Diagnostics rotor (VoiceOver). The next successful run clears them.

## Keyboard-first daily use

**⌘P** opens Quick Open over recent files, open tabs and the workspace
folder (pure `QuickOpenRanker`, file-name matches weighted double);
**⌘⇧P** searches built-in editor commands plus discovered run tasks
(`CommandRegistry` + `FuzzyMatcher`). Tabs switch by **⌘1–⌘9** and
**⌘[ / ⌘]** (wrapping) and close with **⌘W** (dirty tabs confirm first).
Persisted settings (font size, theme, Vim on/off, smooth scrolling) persist
in one JSON blob; reveal jumps animate unless Reduce Motion is on.

## Accessibility and performance

`Accessibility/` gives VoiceOver the same editor sighted users get:
`MetalEditorView` is a single `UIAccessibilityReadingContent` element
(line-by-line reading — blank lines read as “Blank line”, diagnostics
spoken as a suffix — viewport page content, **Diagnostics** and **Symbols**
rotors, custom actions, and keyboard jumps to problems/declarations).
Task results announce through the same announcer; Dynamic Type scales the
editor font and chrome (reflowing instead of clipping), Increase Contrast
swaps themes canvas-and-chrome together, and Reduce Motion disables
momentum glides. Decisions are pure planners pinned by
`AccessibilityTests`.

Cold launch to an editable editor budgets **400 ms cold / 150 ms warm**,
measured on device (`Perf/LaunchProfiler` signposts Launch, CoreInit,
FirstFrame and SessionRestore under `com.willcraig.kestrel`;
`StartupBudgetEvaluator` gates them; deferred work runs after the first
frame). Measure in Release with Instruments Time Profiler → Points of
Interest and take the median of 5 runs; simulator numbers are an upper
bound, never the gate.

Large files must never get the app jetsammed: `Perf/MemoryWatchdog` reacts
to system memory pressure and `Editor/LargeFile/` degrades features by
size/memory tier (wrap/highlight/LSP shed first); very large files open as
bounded, read-only previews that cannot overwrite the original — the
banner says which features are paused. See `LargeFileTests` for the table.

## Known limits

- **Search has two engines for now.** In-file find uses
  `EditorFindEngine` over `KestrelEditor`/`KestrelRegex` (linear-time
  Rust-compatible dialect: no lookaround or backreferences) with the
  NSRegularExpression/ICU-backed Swift mirror (`FindReplaceEngine`) as
  fallback; local project search still uses that mirror. A pattern can be
  valid on one path and invalid on the other.
- **Vim search count is literal-only.** The status-bar `N of M` hides for
  regex patterns, unaligned previews, and very large buffers rather than
  showing a wrong number.
- **Vim marks/jumps** print to the panel, but there is no tracked jumplist
  state in the shell yet.
- **Vim dot-repeat (`.`) does not replay auto-paired characters.**
  Shell-side pair edits sync the mirror as external text changes, which
  ends the engine's insert session — a follow-on typing session's `.`
  repeats only what the engine itself recorded.
- **The remote transport is plaintext TCP.** File contents, output and the
  daemon token cross the wire readable on the path (see the security
  posture above). Use it only over a tailnet/private network, bound to the
  tailnet IP, always with `--require-token`.
- **Completions are BMP-only at the caret.** Positions are computed as
  characters; a non-BMP character immediately at the caret can offset the
  request by one UTF-16 unit.
- **The legacy render path is still linked.** `EditorFrameBuilder` +
  `DisplayListCodec` + `MetalDisplayListRenderer` remain as the KDL1
  parity/fallback path; deleting them needs a shared-Theme extraction
  first and is deferred.
- **Interactive terminal is remote-only and single-session (#192).** The
  iPad sandbox cannot spawn a local PTY. An older `kestrel-remote` without
  the negotiated `pty` capability shows an explicit "Host daemon too old"
  state. The Run panel's task execution stays on its own `exec`
  connection.
- **Vim refuses an interior NUL.** `VimBridge` will not seed `KestrelVim`
  with text containing an interior NUL; the view drops the Vim engine and
  keeps editing the full text on the plain Swift path rather than risking
  truncation. Other text paths keep NULs whole.
- **Blood** is a reserved task kind with no compiler/tasks yet.
- **Simulator Scratchpad is local-only** (no iCloud entitlement in
  simulator builds); device builds use the iCloud container when enabled.
- **The simulator cannot exercise token storage in unsigned builds.**
  Gate builds are `CODE_SIGNING_ALLOWED=NO`, under which the app's
  Keychain writes fail — the real-iPad checklist covers the token flow.

## Project layout

```text
Sources/Kestrel/
  Editor/        Native document facade, Render (Metal), Input, Touch, Pointer, Vim, LargeFile, Folds
  Workspace/     local folders, file tree, file operations, watcher
  Scratchpad/    iCloud/local scratch folder, hot action, App Intents
  Remote/        hosts, TCP carrier, daemon client, LSP sessions, completion popup
  Tasks/         run panel, task specs/defaults, run plans, problems
  Search/        find bar + project search
  Commands/      Quick Open, command palette, recents
  Settings/      theme/font/settings store + UI
  Accessibility/ VoiceOver reading, rotors, planners, announcer
  Perf/          launch profiler/budget, memory watchdog, deferred work
  Scenes/        windows, adaptive layout, external display, recovery UI
  KestrelApp.swift / ContentView.swift   app + scene entry points
Packages/KestrelEngine/
  Package.swift  SwiftPM engine package (iOS 17+ / macOS 14+)
  Sources/       KestrelBuffer, KestrelText, KestrelTheme, KestrelRender, KestrelEditor,
                 KestrelSyntax (+ vendored CTreeSitter tree-sitter runtime/grammars),
                 KestrelCommands, KestrelSettings, KestrelSearch, KestrelProject, KestrelRegex,
                 KestrelVim, KestrelLsp, KestrelRemoteProto, KestrelRemote,
                 KestrelTasks, KestrelTerminal, KestrelTestSupport
  Tests/         engine unit/integration tests (run with swift test)
Packages/KestrelRemoteDaemon/
  Sources/kestrel-remote/ macOS host daemon (stdio server, roots, token, exec/pty/lsp/fs/search)
  Tests/         daemon stdio/wire tests
Tests/KestrelTests/     app unit tests (pure planners + engine adapters)
UITests/KestrelUITests/ UI smoke test (serial)
scripts/                app icon generation, license check, Swift gate/bench scripts
docs/                   office-appliance plan, office-loop checklist, remote security design, screenshots
project.yml             XcodeGen source of truth (never commit the .xcodeproj or Info.plist)
```

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md): issue first, one branch per issue,
`Closes #N` in the PR, tests required, no Zed code (ideas yes, source no —
see [LICENSING.md](LICENSING.md)).

License: MIT. See [LICENSE](LICENSE) and [LICENSING.md](LICENSING.md).
