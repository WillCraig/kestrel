# Kestrel

Kestrel is an iPad code editor (iOS 17+, iPad only) for hardware-keyboard
editing, touch and Pencil, and developing against a Mac or Linux host over
SSH. MIT licensed. In active development (0.1.0).

This repository is the **iPadOS app shell** (SwiftUI/UIKit, Metal). The
engine — rope buffer, editing model, tree-sitter syntax, LSP plumbing,
search, Vim, tasks and problem matching, the remote wire protocol, crash
recovery, and the `kestrel-remote` daemon — lives in
**[WillCraig/kestrel-core](https://github.com/WillCraig/kestrel-core)** and
reaches the shell through a C ABI (`kestrel-capi`, linked as
`Frameworks/KestrelCore.xcframework`).

On the iPad you edit, navigate and review; builds, tests and language
servers execute on a remote host. Toolchains by file type include Swift,
Rust, C/C++, Python, TypeScript/JavaScript, Java (Gradle/`jdtls`) and Go.

## Architecture

**Swift owns the text, layout, drawing and platform APIs; kestrel-core is
used as libraries** underneath them:

- **Vim semantics** — the standalone `kestrel_vim_*` handle API
  (`Bridge` → `Editor/Vim/VimBridge.swift`): the shell feeds hardware-key
  notation and applies the returned text, status, effects and
  Which-Key hints. Swift owns only key routing, the status bar, the ex
  line and effect execution (`:w`, `:q`, `:e`, listings).
- **Syntax colours** — each document is mirrored into a shadow core editor
  (`Bridge/KestrelEditorHandle.swift`); the language is installed with
  `kestrel_editor_set_language` and per-glyph colours are read back from
  core `kestrel_frame` blobs (`Editor/Render/SyntaxHighlighting.swift`),
  then remapped onto the active theme. The editor handle is a highlighting
  oracle today — Swift still owns the displayed string and editing.
- **Find/replace** — in-file find runs the core find/replace C ABI through
  `Bridge/CoreFindEngine.swift` over a shadow editor, falling back to the
  Swift mirror (`Search/FindReplaceEngine.swift`) when core cannot run.
  Project search walks files (locally) or runs on the host (remote).
- **Remote workspaces and tasks** — pure frame state machines in core
  (`kestrel_remote_workspace_*`, `kestrel_task_runner_*`): core builds every
  `remote-proto` v2 frame and routes responses by request id; Swift owns
  only the byte transport (`RemoteFrameChannel`), session/gating policy and
  UI. Core performs no I/O on these paths.
- **Crash recovery** — recovery entries come from core
  (`Bridge/CoreRecoveryStore.swift`, `kestrel_recovery_list`).

- **Source control** — the Git panel is a thin bridge to core's git C ABI
  (`Bridge/CoreGitRepository.swift`, `kestrel_git_*`): status, branches,
  diffs, file and per-hunk staging/unstaging/discard, file discard,
  commit/amend and fetch/pull/push all run in kestrel-core (core PR #228
  and #853/#854). Swift keeps only the panel types, model and views;
  remote credential/SSH callbacks are backed by Keychain and a
  fail-closed known-hosts gate (`Bridge/CoreGitAuth.swift`).

## Build

Prerequisites: Xcode, XcodeGen (`brew install xcodegen`), and the Rust iOS
targets:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
scripts/build-core-xcframework.sh   # clones pinned kestrel-core into .build/, writes the XCFramework
xcodegen generate
open Kestrel.xcodeproj
```

`scripts/build-core-xcframework.sh` pins the kestrel-core revision it builds
(`CORE_REF` in the script; currently core main `bafa63f`, the fold C ABI
pin). Override
with `KESTREL_CORE_REF=<tag-or-sha>` to try another revision, or
`KESTREL_CORE_DIR=<checkout>` to build an existing kestrel-core clone as-is.
The XCFramework is gitignored — regenerate it after cloning. Never commit
the generated `Kestrel.xcodeproj`; edit `project.yml` instead.

CI (`.github/workflows/ci.yml`, `macos-latest`) builds for the iOS Simulator
with `CODE_SIGNING_ALLOWED=NO`, then runs the unit tests (`KestrelTests`) and
the UI smoke test (`KestrelUITests`, serial — never parallel) on an iPad
simulator. Mirror those gates locally by picking the first available iPad
simulator UDID from `xcrun simctl list devices available`, then:

```sh
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination "platform=iOS Simulator,id=<UDID>" -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests
# UI smoke test: add -only-testing:KestrelUITests -parallel-testing-enabled NO
```

## The editor surface

The editor pane is a `CAMetalLayer` view (`Editor/Render/MetalEditorView`):
a 120 Hz `CADisplayLink` encodes a frame only when something changed
(edit, scroll, selection, caret blink, resize), with damage-rect partial
redraws into a retained backing texture. The renderer walks the
kestrel-core display-list wire format v1 (`KDL1`, `DisplayListCodec`) and
rasterizes glyph runs with CoreText into a glyph atlas. Swift shapes and
paints every frame (`EditorFrameBuilder`); core supplies the syntax
colours described above. When Metal is unavailable, a plain `TextEditor`
fallback remains.

Text input (`Editor/Input/`) implements the `UITextInput` contract in
UTF-16 via a cached, boundary-snapping `UTF16OffsetMap`, with IME marked
text handled by a pure `MarkedTextState` machine (dictation arrives through
the same path), autocorrection/smart punctuation off for code, and a
data-driven hardware keymap (`EditorKeyCommands`, in kestrel-core's
keystroke grammar) that generates the `UIKeyCommand`s and their dispatch
from one table.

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
Contrast), classic Dracula, **Light** (core's Kestrel Day values) and
**High Contrast** are one tap away. Per-mode Vim colours (NORMAL pink,
INSERT green, VISUAL purple, REPLACE red) paint from the same palette.
Settings → Editor Font picks the (monospace) family and size — including the
bundled OpenMono option (SIL OFL 1.1; license shipped in the app bundle) beside
SF Mono, Menlo, Courier New, Courier and PT Mono; both persist and apply live,
the size also follows a two-finger pinch and ⌘+/⌘−/⌘0.
Gutter-width changes repaint fully, and hit-testing offsets by the same
gutter width the builder paints.

## Vim mode

`Editor/Vim/` puts a full Vim UI on the Metal editor (default ON; toggle
in the inspector). All semantics live in the core engine; Swift is
platform glue: key routing (`VimKeyPlanner`, pure and unit-tested), status
bar, Which-Key popup, ex line, output panel, and effect execution.

Routing while Vim is on: plain/Shift/Ctrl/Alt keys and sequences go to the
engine; any Cmd chord stays on the app keymap. Esc arrives from the Esc
key, Ctrl-[, or a Caps Lock remapped to Escape in iPadOS Settings. Arrows,
Home/End and paging are engine keys per mode. The status bar shows the
core-driven mode and `showcmd`; the caret changes shape by mode. After the
leader (Space), Which-Key appears at the core's configured delay.
`:`/`/`/`?` open the ex line with incsearch, history recall and Tab
completion; `:registers`/`:marks` output lands in a panel above the status
bar. With `clipboard=unnamedplus`, core clipboard callbacks bridge yanks
to `UIPasteboard` both ways. `gf`/`gF` resolve through the engine's
`open_file` effect against the current file, else the workspace root (a
`:line` suffix jumps there); `ZZ`/`ZQ`, ranged `:bd`, and cmdline
`<C-U>`/`<C-W>`/history recall are engine-owned. The shell keeps the
engine's page/wrap sizes matched to the viewport, pushes detected indent
as `shiftwidth` plus a per-extension `commentstring`, and reads the status
`options` (number/wrap/scrolloff/timeouts) for the chrome. Your vimrc
loads from Files (security-scoped bookmark, reloads on change, diagnostics
shown); “Reset to Will's defaults” reloads the shipped ideavimrc.

Live feedback highlights: the highlightedyank flash (~400 ms, opted in via
the shipped config's `:set highlightedyank`), Easymotion jump labels
(including sneak gestures and `<Plug>(easymotion-…)` mappings), and a
status-bar search position (`1 of 12`) — literal patterns only; regex
patterns show no count (see Known limits).

## Find and project search

**⌘F** opens the in-file find bar: query and replace fields with
match-case, whole-word and regex toggles (`^`/`$` anchors,
`$1`/`${name}`/`$$` capture expansion in replacements), an `N of M`
counter, previous/next (**⌘G** / **⌘⇧G**), Replace and Replace All — every
match painted in the editor, the current one selected, each replace one
undoable edit. In-file find runs on the core C ABI (above) with the Swift
mirror as fallback; note the engines differ: core's Rust regex rejects
lookaround/backreferences that the ICU-backed mirror accepts.

**⌘⇧F** opens project search: results grouped by file with the match
highlighted, tap to jump, an optional include glob (`*.py`, `src/**/*.py`),
and Replace All with a per-file before/after preview — open documents are
replaced in the editor, other files on disk atomically. Local search walks
the open workspace (hidden/generated directories and binary or oversized
files skipped, cancellable, bounded with a truncation note; project hits
are line-oriented). Remote workspaces search on the host through the
connected session; with no remote folder open the panel explains instead
of faking hits.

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
Crash-recovery entries from core can be restored or discarded on launch
(`Scenes/UnsavedChangeViews.swift`).

**Scratchpad** (`Scratchpad/`): a pinned sidebar row (plus a “+” for a new
timestamped file) rooted at an iCloud Drive › Kestrel folder when the
iCloud capability is present, falling back to On My iPad › Kestrel
otherwise — a first-launch local folder migrates into iCloud without
clobbering (collisions gain a “(local)” suffix). Scratchpad files autosave
(debounced; tab switches flush; a file changed elsewhere raises a conflict
instead of being overwritten), the root sorts loose files most-recent
first, and project subfolders inside it work as normal workspaces. Reach
it from anywhere with **⌘⇧J**, the command palette, the Home Screen quick
actions, or the **Open Scratchpad** / **New Scratch File** App Intents
(Shortcuts, Siri, Spotlight).

## Windows and scenes

Every editor window is its own SwiftUI scene (`Scenes/`, `KestrelApp`):
open as many windows as iPadOS allows (Stage Manager), “open in new
window,” drag tabs between windows and drop files in. Layout adapts to the
space — Slide Over / compact widths use a sheet file browser, regular
width gets a persistent sidebar, and a connected external display runs as
an independent scene (sidebar + inspector) instead of mirroring the main
screen. Window state (workspace, tabs, caret) restores per scene.

## Remote workspaces and security

Open a folder on a configured build host (sidebar → Development → Open
Remote Folder…): pick a host from **Remote Hosts** and a folder inside one
of its workspace roots, and the sidebar browses the host's tree, files
open/edit/save on the host, the daemon's file watch refreshes listings and
clean buffers live, project search runs on the host, tasks (below) execute
there, and the folder's language server runs there too — diagnostics in
the inspector, completions at the caret. By extension: Java → `jdtls`,
Python → `pyright-langserver`, TypeScript/JavaScript →
`typescript-language-server`, Swift → `sourcekit-lsp`, Rust →
`rust-analyzer`, C/C++ → `clangd`, Go → `gopls`. The wire protocol is
`remote-proto` v2; design background is in
[`docs/remote-security-design.md`](docs/remote-security-design.md).

**SSH (hosts with a key — the default setup).** When a host has an SSH key
configured, framed bytes ride one russh session channel in core
(`kestrel_remote_ssh_*`, `Remote/SSHRemoteFrameChannel.swift`) that execs
`kestrel-remote --stdio` on the host. Install the daemon binary at
`~/.kestrel/bin/kestrel-remote` on the host (`chmod +x`), add this iPad's
public key (Remote Hosts → Copy Key) to `~/.ssh/authorized_keys`, and
connect: the first connection asks you to trust the host's key (SHA256
fingerprint shown; pinned on this iPad afterwards; a changed key is
refused until you Forget it). An SSH failure is reported as an SSH
failure — Kestrel never silently falls back to plaintext.

**Plaintext TCP (hosts explicitly configured without a key).** Expose the
daemon **bound to loopback only** on the host, e.g.:

```sh
socat TCP-LISTEN:7899,bind=127.0.0.1,fork,reuseaddr \
  EXEC:"KESTREL_REMOTE_TOKEN=<token> kestrel-remote --stdio --require-token --root /path/to/project"
```

Generate the token in **Remote Hosts** (stored in this iPad's Keychain) and
put the same value in the daemon's `KESTREL_REMOTE_TOKEN` environment (never
on its command line). A daemon started with `--require-token` refuses any
session whose `Hello` does not present that token, before any capability
is granted. The iPad reaches a loopback-bound daemon only through an SSH
forward run by *another Mac you control* (`ssh -L 7899:127.0.0.1:7899
<host>` from that Mac) — the iPad itself cannot forward to itself.

Plainly, on this TCP path traffic — including file contents and command
output — is readable by anyone on the network path, and the token is a
bearer secret crossing a plaintext connection (an observer can replay it).
Binding a LAN/tailnet address directly is therefore an explicit opt-in: do
it only with `--require-token`, bind the specific private-network interface
address (never all interfaces), and make sure only devices already on your
private network can reach it. The token is the floor, not the fix; prefer
SSH above. **Remote Hosts → Test** runs a real handshake over the host's
transport and reports the negotiated capabilities, with authentication
failures called out distinctly.

## Run, build and test on a remote host

`Tasks/` wires kestrel-core's task model into the window. The toolbar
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
at the reported line/column. Execution is live through kestrel-capi:
`CapiExecTransport` drives the core task runner, which expands the task,
builds the daemon `Exec` frame, streams output and matched problems back,
and finishes with a run summary; cancel sends the core `Cancel` frame.
Frames travel over a `RemoteFrameChannel` to `kestrel-remote` on the
selected host (SSH when the host has a key, plaintext TCP otherwise);
hosts without a reachable endpoint finish with an honest `unavailable`
naming the exact command that would run. Task config/defaults and the
problem-matcher mirror stay Swift-side for discovery/UI continuity, with
the core-ABI path pinned against a fake daemon speaking the genuine wire
format (`CoreTaskRunnerTests`).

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

## Source control

`SourceControl/` is the Git panel: the sidebar's **Source Control** item
(badged with the change count) shows Staged / Changes / Untracked groups
with status badges, tap-through unified diffs, stage/unstage by file,
swipe or single hunk, discard a hunk or file after an explicit
confirmation, commit or amend (leave the message empty to keep the
previous one), a branch picker (checkout, create, delete, ahead/behind
against the configured upstream), and Pull / Push / Fetch buttons wired
to kestrel-core's git transport. `Bridge/CoreGitRepository` decodes
core's JSON payloads into the panel's Swift types; the earlier duplicate
Swift git engine was deleted in issue #105. No hooks, filters or EOL
conversion are applied — blobs are hashed raw.

Remote authentication (issue #118) lives under **Remote → Credentials &
SSH Keys**:

- **HTTPS** — credentials are stored per remote URL in this iPad's
  Keychain (non-synchronizable, `WhenUnlockedThisDeviceOnly`, never
  logged). Core asks the shell for them when a remote requests auth and
  stores any credential the remote accepts.
- **SSH** — pick one of the SSH identities from Remote Hosts; the private
  key stays in the Keychain and is handed to core only for an SSH remote.
- **Host keys** — every SSH host key is verified before authentication.
  A pinned host whose key changes is refused immediately (hard failure,
  no prompt, no trust-anyway). An unknown host shows its SHA-256
  fingerprint and is pinned only if you explicitly tap Trust; Cancel,
  timeout, or no attached window refuses the connection. If a host was
  legitimately reinstalled, verify the new fingerprint and Forget the old
  pin in Credentials & SSH Keys before reconnecting.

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

- **Swift still owns editing.** Documents live in the shell's view; core
  editor handles act as oracles for syntax colours and find. Vim uses the
  standalone-handle loop (feed notation, read text/status back) until the
  view moves onto `kestrel_editor_open`.
- **Git panel limits.** Push/pull/fetch run through core's transport
  (pull is fetch + fast-forward only; divergence is reported). Local-path
  remotes need host `git-upload-pack`/`git-receive-pack`, so they are
  desktop/CI-only and not usable inside the iOS sandbox. No hooks,
  filters or EOL conversion — blobs are hashed raw. The git SSH key
  picker chooses one default identity (the store supports per-`user@host`
  overrides, but there is no per-host picker yet).
- **Two regex dialects.** Core find uses Rust `regex` (no lookaround or
  backreferences); the Swift mirror fallback uses ICU and accepts them —
  a pattern can be valid in one path and invalid in the other.
- **Vim search count is literal-only.** The status-bar `N of M` hides for
  regex patterns, unaligned previews, and very large buffers rather than
  showing a wrong number.
- **Vim marks/jumps** print to the panel, but there is no tracked jumplist
  state in the shell yet.
- **Plaintext TCP is not encrypted.** File contents, output and the daemon
  token cross the wire readable/replayable by anyone on the path. Prefer
  SSH; see Remote workspaces above.
- **Paste sync refuses an interior NUL.** Cmd-V syncs via `set_text`, a
  C-string export with no length-prefixed sibling yet, so the bridge refuses
  to sync text containing an interior NUL instead of truncating it; the view
  then drops the buffer's Vim engine and keeps the full text on the plain
  Swift path (the next key cannot replay the stale snapshot over the paste)
  until kestrel-core grows `kestrel_vim_set_text_bytes`; issue #104. The
  other core text paths are length-prefixed and keep NULs whole: editor
  seed/insert/paste (`*_bytes` exports), clipboard puts via the
  length-prefixed pasteboard-get callback, and remote `fs_write`.
- **Blood** is a reserved task kind with no compiler/tasks yet.
- **Simulator Scratchpad is local-only** (no iCloud entitlement in
  simulator builds); device builds use the iCloud container when enabled.

## Project layout

```text
Sources/Kestrel/
  Bridge/        C ABI bridges: editor handle, Vim, tasks, remote, find, recovery
  Editor/        Render (Metal), Input, Touch, Pointer, Vim, LargeFile
  Workspace/     local folders, file tree, file operations, watcher
  Scratchpad/    iCloud/local scratch folder, hot action, App Intents
  Remote/        hosts, SSH/TCP carriers, daemon client, LSP sessions
  Tasks/         run panel, task specs/defaults, run plans, problems
  Search/        find bar + project search (core + Swift mirror)
  SourceControl/ panel model + views over the core git C ABI bridge
  Commands/      Quick Open, command palette, recents
  Settings/      theme/font/settings store + UI
  Accessibility/ VoiceOver reading, rotors, planners, announcer
  Perf/          launch profiler/budget, memory watchdog, deferred work
  Scenes/        windows, adaptive layout, external display, recovery UI
  KestrelApp.swift / ContentView.swift   app + scene entry points
Tests/KestrelTests/     unit tests (pure planners + bridge fakes)
UITests/KestrelUITests/ UI smoke test (serial)
scripts/                core XCFramework build, app icon generation
docs/                   remote-security-design.md (SSH carrier + token floor)
project.yml             XcodeGen source of truth (never commit the .xcodeproj)
```

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md): issue first, one branch per issue,
`Closes #N` in the PR, tests required, no Zed code (ideas yes, source no —
see [LICENSING.md](LICENSING.md)).

License: MIT. See [LICENSE](LICENSE) and [LICENSING.md](LICENSING.md).
