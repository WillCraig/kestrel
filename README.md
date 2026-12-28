# Kestrel

Kestrel is an iPad code editor (iOS 17+, iPad only) for hardware-keyboard
editing, touch and Pencil, and developing against a Mac or Linux host over
SSH. MIT licensed. In active development (0.1.0).

This repository is the **Swift-only Kestrel monorepo**: the **iPadOS app
shell** (SwiftUI/UIKit, Metal) lives in `Sources/Kestrel/`, and the **engine**
— rope buffer, text shaping, editing model, tree-sitter syntax, search,
regex, Vim, commands, settings, LSP, tasks and problem matching, pure-Swift
SSH, remote wire protocol, crash recovery, git, and terminal — lives in the
local Swift package **[`Packages/KestrelEngine/`](Packages/KestrelEngine/)**.
The macOS host daemon (`kestrel-remote`) is the separate Swift package
**[`Packages/KestrelRemoteDaemon/`](Packages/KestrelRemoteDaemon/)**. The app
links the engine modules directly through SwiftPM (`project.yml`).

On the iPad you edit, navigate and review; builds, tests and language
servers execute on a remote host. Toolchains by file type include Swift,
Rust, C/C++, Python, TypeScript/JavaScript, Java (Gradle/`jdtls`) and Go.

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
  Which-Key), `KestrelCommands` (registry, keymaps, palette), `KestrelSettings`
  (JSONC, layers), `KestrelSearch` (fuzzy matcher, finder index, project
  search), `KestrelProject` (fs abstraction, scan/ignore, recovery store),
  `KestrelRegex` (linear-time regex engine), `KestrelLsp` (JSON-RPC,
  diagnostics, completion, registry), `KestrelRemoteProto` (length+JSON
  framing, handshake/capabilities, v1/v2 messages), `KestrelSSH` (pure-Swift
  SSH client: KEX, auth, channels, host-key verification), `KestrelRemote`
  (client channel/bootstrap/exec/fs/search), `KestrelTasks` (task specs,
  defaults, run plans, `TaskRunner`, problem matchers, JUnit/Gradle results),
  `KestrelGit` (loose+pack object store, index, diff, status, stage, commit,
  branch, log, local/smart-HTTP/SSH transports), and `KestrelTerminal` (VT
  parser, styled grid, scrollback).
- **Documents** — each open document has a `NativeEditorDocument`
  (`Editor/Native/NativeEditorDocument.swift`) owning one
  `KestrelEditor.Editor`: the single authority for text, selections, undo,
  folds, saved baseline, syntax highlights and composition. The Metal editor
  renders live frames built from that engine layout (`LiveEditorFrameSource`
  → `KestrelRender` → `MetalEditorRenderer`); the older `EditorFrameBuilder`
  + KDL1 `DisplayListCodec` path is retained as a legacy fallback/parity
  path (the same wire format `KestrelRender` ports).
- **Vim semantics** — `KestrelVim` drives modes, motions, operators, ex,
  search, registers and Which-Key. Today the shell calls `KestrelVim.VimState`
  through `Editor/Vim/VimBridge.swift` in a feed/apply loop; the engine also
  carries `EditorVimSession` (an Editor-backed single-authority session), and
  moving the app onto it is in progress (#183).
- **Syntax colours** — `Editor/Render/SyntaxHighlighting.swift` uses the
  native `KestrelSyntax` tree-sitter engine and `KestrelTheme` scope colours.
  The document-backed live path over the visible line window is merged but
  not yet verified in the running app (#182, in progress).
- **Find/replace** — in-file find runs `Search/EditorFindEngine.swift` over
  `KestrelEditor`'s find/replace on `KestrelRegex` (linear-time,
  Rust-compatible dialect), with the older ICU-backed Swift mirror
  (`Search/FindReplaceEngine.swift`) as fallback. Project search walks files
  locally with the Swift mirror or runs on the host (remote); consolidating
  both onto `KestrelEditor`/`KestrelSearch`/`KestrelRegex` is in progress
  (#184).
- **Remote workspaces and tasks** — pure state machines in
  `KestrelRemoteProto`/`KestrelRemote`/`KestrelTasks` wrapped by
  `Remote/RemoteWorkspaceFrames.swift` and `Tasks/RemoteTaskRunner.swift`: they
  build every wire frame, route responses by request id and do no I/O
  themselves. The shell owns the byte transport (`RemoteFrameChannel`,
  `TCPRemoteFrameChannel`, native `KestrelSSH`-backed
  `SSHRemoteFrameChannel`), session/gating policy and UI. The macOS daemon
  `kestrel-remote` lives in `Packages/KestrelRemoteDaemon/`.
- **Crash recovery** — recovery entries come from
  `KestrelProject.RecoveryStore` through `Workspace/EditorRecoveryStore.swift`
  (format v3 write, v1–v3 read).
- **Source control** — `KestrelGit` is the single engine behind
  `SourceControlModel`: object store, index, diff, status, stage, commit,
  branch, log, and fetch/pull/push over local, smart-HTTP and SSH transports
  with Keychain HTTPS credentials and fail-closed SSH host-key prompts.
  Clone, remote URL editing, in-app Git identity and a credentials UI are in
  progress (#185, see Known limits).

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

Serialize heavy local builds/tests under `/tmp/kestrel-shell-gate.lock`
(`shlock`; see `scripts/swift-rewrite-gate.sh` and `CONTRIBUTING.md`).

## The editor surface

The editor pane is a `CAMetalLayer` view (`Editor/Render/MetalEditorView`):
a 120 Hz `CADisplayLink` encodes a frame only when something changed
(edit, scroll, selection, caret blink, resize), with damage-rect partial
redraws into a retained backing texture. Live frames come from the
`NativeEditorDocument` engine layout (CoreText shaping in `KestrelText` /
`KestrelRender` via `LiveEditorFrameSource`) into `MetalEditorRenderer` and
a glyph atlas. The older `EditorFrameBuilder` + KDL1 display-list wire
format (`DisplayListCodec`, ported from the deleted core) remains as a
legacy fallback/parity path. When Metal is unavailable, a plain `TextEditor`
fallback remains.

Text input (`Editor/Input/`) implements the `UITextInput` contract in
UTF-16 via a cached, boundary-snapping `UTF16OffsetMap`, with IME marked
text handled by a pure `MarkedTextState` machine (dictation arrives through
the same path), autocorrection/smart punctuation off for code, and a
data-driven hardware keymap (`EditorKeyCommands`) that generates the
`UIKeyCommand`s and their dispatch from one table.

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
Settings → Editor Font picks the (monospace) family and size — including the
bundled OpenMono option (SIL OFL 1.1; license shipped in the app bundle) beside
SF Mono, Menlo, Courier New, Courier and PT Mono; both persist and apply live,
the size also follows a two-finger pinch and ⌘+/⌘−/⌘0.
Gutter-width changes repaint fully, and hit-testing offsets by the same
gutter width the builder paints.

## Vim mode

`Editor/Vim/` puts a full Vim UI on the Metal editor (default ON; toggle
in the inspector). All semantics live in the `KestrelVim` engine package;
Swift is platform glue: key routing (`VimKeyPlanner`, pure and unit-tested),
status bar, Which-Key popup, ex line, output panel, and effect execution.
The shell currently drives `VimState` through `VimBridge`'s text mirror;
moving onto the engine's Editor-backed `EditorVimSession` is in progress
(#183).

Routing while Vim is on: plain/Shift/Ctrl/Alt keys and sequences go to the
engine; any Cmd chord stays on the app keymap. Esc arrives from the Esc
key, Ctrl-[, or a Caps Lock remapped to Escape in iPadOS Settings. Arrows,
Home/End and paging are engine keys per mode. The status bar shows the
engine-driven mode and `showcmd`; the caret changes shape by mode. After the
leader (Space), Which-Key appears at the engine's configured delay.
`:`/`/`/`?` open the ex line with incsearch, history recall and Tab
completion; `:registers`/`:marks` output lands in a panel above the status
bar. With `clipboard=unnamedplus`, engine clipboard callbacks bridge yanks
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
counter, previous/next (**⌘G** / **⌘⇧G**), Replace and Replace All, each
replace one undoable edit. In-file find runs on `EditorFindEngine` over
`KestrelEditor`/`KestrelRegex` with the ICU-backed Swift mirror as
fallback; the two engines differ — `KestrelRegex` rejects
lookaround/backreferences that ICU accepts. Unifying find and project search
onto one engine, and verifying highlight painting in the running editor, are
in progress (#182, #184).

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
Crash-recovery entries from the `KestrelProject` recovery store can be
restored or discarded on launch (`Scenes/UnsavedChangeViews.swift`).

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

The chrome follows a desktop-editor (Zed/LazyVim) layout rather than a
typical iPad app: an integrated title bar (sidebar toggle, workspace
name, centered ⌘P search pill, tiered icon actions), flush rectangular
tabs that merge into the editor canvas, one tabbed bottom dock for the
run panel / terminal / project search (⌘J / ⌘` switch tabs), and a
single-row status line (Vim mode pill, file, branch, problems, Ln/Col).
Quick Open (⌘P) and the command palette (⌘⇧P) are floating palettes
with ↑/↓ selection. Density scales up at accessibility Dynamic Type
sizes (44pt targets, two-row status bar) so the audit-sized layout
never clips.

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
`KestrelRemoteProto` (protocol v2); design background is in
[`docs/remote-security-design.md`](docs/remote-security-design.md).

**SSH (hosts with a key — the default setup).** When a host has an SSH key
configured, framed bytes ride one session channel of the pure-Swift
`KestrelSSH` client (`KestrelRemote` client transport,
`Remote/SSHRemoteFrameChannel.swift`) that execs `kestrel-remote --stdio` on
the host. Install the daemon binary at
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
auth, roots checks for the session cwd, and `--require-token` all apply.
A daemon that predates the capability gets an honest "Host daemon too old"
state with Update/Retry guidance instead of a crash. Tasks keep their
separate `exec` connection.

## Debugging on a remote host

The bottom run panel's **Debug** tab (`Debug/`, issue #194; **⌘J** opens
the panel) drives a real Debug Adapter Protocol session running on the
connected remote host, spawned by the daemon's `dap_*` channel. Starting a
session (**⌘⇧P** → "Start Debugging…") picks a configuration from the
workspace's `.kestrel/launch.json` (`launch` or `attach`, `program`, `args`,
`cwd`, `env`, plus `adapter`/`adapterArgs`) or the built-in default that
runs `xcrun lldb-dap` on the active file. The app performs the DAP
`initialize` → `launch`/`attach` → `setBreakpoints` → `configurationDone`
handshake, then shows session status, a thread picker, the call stack
(tapping a frame selects it and opens its host file through the remote
workspace), scope variables with lazy child expansion, watches, and a debug
console that merges debuggee `output` events, adapter stderr and Kestrel's
own evaluate echoes. Still stopped, you can step over/in/out, pause,
continue, stop, and evaluate expressions (REPL) against the selected
thread/frame; an adapter that stopped on an exception gets `exceptionInfo`
when it advertises `supportsExceptionInfoRequest`.

**Breakpoints.** Tap the gutter strip to toggle a breakpoint, or **⌥⌘B**
at the caret; they persist on the device in the window's breakpoint store
and are re-sent on file open/save/edit. The Debug tab always lists
breakpoints across files, and each row's edit button opens a sheet for a
**condition**, **hit count** (`hitCondition`) and **log message** (a DAP
log point that prints instead of stopping); this list + sheet is the
single edit path (the gutter only toggles, there is no long-press menu).
`setBreakpoints` sends
`condition` only when the adapter advertises
`supportsConditionalBreakpoints`, `hitCondition` for
`supportsHitConditionalBreakpoints`, and `logMessage` for
`supportsLogPoints`; values for unsupported capabilities are still saved
for later adapters, dropped from the wire request, and called out by a
notice in the Debug tab and the edit sheet. Breakpoints track document
edits: inserting/removing lines above shifts them, deleting their line
drops them, and undo restores the previous specs including their
condition/hit count/log message (user edits to the options are kept on
the anchored line).

**Adapter→client requests.** When an adapter asks the client mid-session
for a `source`, Kestrel resolves the source path against the open remote
workspace (absolute, relative or `file://` host paths) and reads it in
chunks through the daemon's `fs_read`, answering with `content` and a
`mimeType` hint; failures (missing file, in-memory `sourceReference`,
unreadable path) get a DAP error response and never end the session.
`runInTerminal` is not implemented and is answered with an explicit DAP
error response (adapters must run the debuggee themselves); any other
unknown adapter request also receives a DAP error response instead of
hanging.

**Restart.** `Debug: Restart` (`restart`) and `Debug: Restart Frame`
(`restartFrame`) appear in the debug toolbar and command palette only when
the adapter advertises `supportsRestartRequest` / `supportsRestartFrame`
and the session has a selected stopped frame. They are clean no-ops when
not advertised; `xcrun lldb-dap` as of Xcode 27 does not advertise either,
so with lldb-dap those buttons are hidden rather than faked — the fake
adapter in `RemoteDapSessionTests` covers both requests.

**Evidence.** `Packages/KestrelRemoteDaemon` tests cover the daemon DAP
channel with a scripted fake adapter and with the real `xcrun lldb-dap`
end-to-end (hit breakpoint, real locals/evaluate, continue/exit, and a
conditional breakpoint that skips false iterations and stops when `i == 2`
in `testDapRealLldbConditionalBreakpointFalseThenTrue`). App-level
`RemoteDapSessionTests` drive the full journey through a scripted fake
daemon channel (handshake, conditional/hit/log breakpoint payloads,
capability gating, stepping, console, watches/evaluate, thread/frame
selection, adapter `source`/`runInTerminal`/unknown requests, restart and
restartFrame); `DebugTabUITests` exercises the Debug tab and breakpoint
edit sheet on the simulator with a demo session. These are
simulator/fake-daemon and host-daemon tests — not yet a real-SSH-host +
iPad device pass (#190).

## Run, build and test on a remote host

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
at the reported line/column. Execution is live through `RemoteExecTransportBridge`,
which drives `RemoteTaskRunner` over the native `KestrelTasks`
`TaskRunner`: expands the task, builds the daemon `Exec` frame through
`KestrelRemoteProto`, streams output and matched problems back, and
finishes with a run summary; cancel sends the `Cancel` frame. Frames travel
over a `RemoteFrameChannel` to `kestrel-remote` on the selected host (SSH
when the host has a key, plaintext TCP otherwise); hosts without a reachable
endpoint finish with an honest `unavailable` naming the exact command that
would run. Task config/defaults and the shell-side problem-matcher mirror
stay in `Tasks/` for discovery/UI continuity; the engine path is pinned
against a fake daemon speaking the genuine wire format
(`RemoteTaskRunnerTests`).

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
with status badges, tap-through unified diffs with per-hunk stage /
unstage / discard, stage/unstage by file or swipe, commit with message and
amend (reword included), and a branch picker (checkout, create, delete,
ahead/behind against the configured upstream). The engine is the native
Swift `KestrelGit` package (loose + packed objects, delta chains, index
v2/v3/v4, diff): fetch/pull/push select a real transport by remote URL
(local, smart HTTP(S) with Keychain credentials, or SSH with fail-closed
host-key prompts). Clone, remote URL editing, in-app author identity and a
credentials screen are in progress (#185); no hooks, filters or EOL
conversion are applied — blobs are hashed raw.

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

- **Editor surface work is in progress (#182).** Wrap-aware live geometry,
  live syntax highlighting and find highlight painting are merged as a
  checkpoint with unit tests, but have not been verified in the running
  iPad app yet; treat wrap/syntax/find display as in progress.
- **Vim session migration is in progress (#183).** The shell still drives
  `VimBridge`'s copy of the text through `KestrelVim.VimState`; the engine's
  single-authority `EditorVimSession` is not wired into `Sources/Kestrel`
  yet, so the Vim text copy can drift from the document.
- **Search has two engines for now (#184).** In-file find uses
  `EditorFindEngine` over `KestrelEditor`/`KestrelRegex` (linear-time
  Rust-compatible dialect: no lookaround or backreferences) with the
  NSRegularExpression/ICU-backed Swift mirror (`FindReplaceEngine`) as
  fallback; local project search still uses that mirror. A pattern can be
  valid on one path and invalid on the other. Unifying onto
  `KestrelEditor`/`KestrelSearch`/`KestrelRegex` is in progress.
- **Source control is missing clone and setup (#185).** Fetch/pull/push
  work over local/smart-HTTP/SSH, but there is no clone action (open a
  folder that already contains `.git`), no remote-URL editor, no in-app
  `user.name`/`user.email` setup (commit needs identity in `.git/config`),
  and no credentials-entry UI yet. No hooks, filters or EOL conversion —
  blobs are hashed raw.
- **Vim search count is literal-only.** The status-bar `N of M` hides for
  regex patterns, unaligned previews, and very large buffers rather than
  showing a wrong number.
- **Vim marks/jumps** print to the panel, but there is no tracked jumplist
  state in the shell yet.
- **Interactive terminal is remote-only and single-session (#192).** The
  bottom terminal pane (`` ⌘` `` / `` ⌘\ `` / More menu → Show Terminal) opens one shell
  on the connected remote host over the daemon's PTY (`pty_open` /
  `pty_input` / `pty_resize` / `pty_close`); the iPad sandbox cannot spawn
  a local PTY. An older `kestrel-remote` without the negotiated `pty`
  capability shows an explicit "Host daemon too old" state. Selection is
  long-press-drag (⌘A selects all retained rows, ⌘C copies the selection);
  scrollback scrolls by drag or Shift-PageUp/PageDown. The Run panel's
  task execution stays on its own `exec` connection.
- **Debugging is not yet verified on a real SSH host from the iPad
  (#194, #190 device pass).** DAP sessions, launch.json, breakpoints
  (including condition/hit count/log message), stepping, variables/watches/
  evaluate, console, threads/frames, adapter `source` requests and
  capability-gated restart/restartFrame work against the fake adapter and
  the real `xcrun lldb-dap` on the host daemon and in simulator tests. Known
  gaps: there is no attach process picker (use a `launch.json` `attach`
  config), no exception-breakpoint filter UI, `runInTerminal` is answered
  as unsupported (adapters must run the debuggee themselves), DAP
  `sourceReference` memory sources are not served (only host files with a
  path), and `lldb-dap` does not advertise `supportsRestartRequest` /
  `supportsRestartFrame`, so restart controls stay hidden there.
- **Plaintext TCP is not encrypted.** File contents, output and the daemon
  token cross the wire readable/replayable by anyone on the path. Prefer
  SSH; see Remote workspaces above.
- **Vim refuses an interior NUL.** `VimBridge` will not seed `KestrelVim`
  with text containing an interior NUL; the view drops the Vim engine and
  keeps editing the full text on the plain Swift path rather than risking
  truncation. Other text paths keep NULs whole (buffer `Buffer` is
  length-prefixed, and remote `fs_write` is length-prefixed).
- **Blood** is a reserved task kind with no compiler/tasks yet.
- **Simulator Scratchpad is local-only** (no iCloud entitlement in
  simulator builds); device builds use the iCloud container when enabled.

## Project layout

```text
Sources/Kestrel/
  Editor/        Native document facade, Render (Metal), Input, Touch, Pointer, Vim, LargeFile, Folds
  Workspace/     local folders, file tree, file operations, watcher
  Scratchpad/    iCloud/local scratch folder, hot action, App Intents
  Remote/        hosts, SSH/TCP carriers, daemon client, LSP sessions
  Debug/         DAP session, launch.json, breakpoints, debug panel/toolbar
  Tasks/         run panel, task specs/defaults, run plans, problems
  Search/        find bar + project search
  SourceControl/ Git panel + KestrelGit wiring (model, diff view)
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
                 KestrelVim, KestrelLsp, KestrelRemoteProto, KestrelSSH, KestrelRemote,
                 KestrelTasks, KestrelGit, KestrelTerminal, KestrelTestSupport, KestrelEngineBench
  Tests/         engine unit/integration tests (run with swift test)
Packages/KestrelRemoteDaemon/
  Sources/kestrel-remote/ macOS host daemon (stdio server, roots, token, exec/pty/lsp/fs/search)
  Tests/         daemon stdio/wire tests
Tests/KestrelTests/     app unit tests (pure planners + engine adapters)
UITests/KestrelUITests/ UI smoke test (serial)
scripts/                app icon generation, license check, Swift gate/bench scripts
docs/                   remote-security-design.md (SSH carrier + token floor), screenshots
project.yml             XcodeGen source of truth (never commit the .xcodeproj or Info.plist)
```

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md): issue first, one branch per issue,
`Closes #N` in the PR, tests required, no Zed code (ideas yes, source no —
see [LICENSING.md](LICENSING.md)).

License: MIT. See [LICENSE](LICENSE) and [LICENSING.md](LICENSING.md).
