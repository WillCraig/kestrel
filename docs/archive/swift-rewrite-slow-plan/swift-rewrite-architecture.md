# Kestrel native Swift rewrite — architecture

Status: **ready for execution (2026-12-21)** — architecture and all decisions D1–D6 are
approved (see §11); this document is the contract for replacing the Rust engine (`core/`)
with native Swift in this repository. The Rust core remains the behavioral specification and
oracle until each module's Swift port passes its ported test suite and benchmark gate;
removing `core/` and the C ABI is a later, separate PR with Will's explicit approval (see
§11). Start the execution thread with §9 slices S1 onward and the runbook in §12.

The current engine is ~208k lines of Rust across 19 crates (`core/crates/*`), 2,617 Rust
`#[test]` functions, property tests and fuzz corpora, reaching the iPad shell through a C ABI
(`Frameworks/KestrelCore.xcframework`). The shell is ~61k lines of Swift with 836 unit tests
and 3 XCUITests. Today Swift owns the displayed string, editing in the view, layout and Metal
drawing; Rust acts as a shadow editor for syntax colours, find, Vim, tasks/problem matching,
remote frames and crash recovery. The rewrite collapses that split:

> **One Swift codebase. No Rust, no XCFramework, no C ABI bridge. The editor is Swift end to
> end: buffer → selection/undo → layout → Metal.**

## 1. Goals, non-negotiables, and measured targets

The engine must match or beat the Rust engine on every existing budget, and meet the product
budgets below on an M-series iPad in Release.

| Path | Budget | Source |
|---|---|---|
| Keystroke input → present (p99) | < 8 ms; target p50 < 2 ms | product bar; core frame budget |
| Scroll (100k-line file) | sustained 120 Hz (8.3 ms/frame) on ProMotion hardware, no dropped frames; primary test device (iPad Air 4, 60 Hz) gated at 60 Hz (16.7 ms) | 120 Hz where hardware supports it |
| Cold launch → editable | < 400 ms (measured on device, median of 5) | `Perf/StartupBudget` |
| Warm launch → editable | < 150 ms | `Perf/StartupBudget` |
| Open 100 MB file → first paint | < 1 s, chunked/lazy; highlighting may trail | core budgets |
| Open 10 MB file, highlighted | < 500 ms | core budgets |
| Incremental reparse after one edit | < 1 ms typical | core budgets |
| Fuzzy file finder, 100k paths/keystroke | < 16 ms | core budgets |
| Project search first result (1 GB tree) | < 200 ms | core budgets |
| Editor frame encode (60 rows) | < 0.5 ms (Rust measured ~0.07–0.4 ms) | `bench/budgets.toml` |
| Memory, 100 MB file open | < 400 MB resident; never jetsam | core budgets |
| Memory per open 10 MB file | < 3× file size | core budgets |
| Typing replay (1,000 keystrokes, 100k-line file) | ≤ 5 ms/iteration Rust budget | `workloads/typing_replay_1000_keystrokes` |
| Multi-cursor edit, 1,000 cursors, 100k lines | ≤ 25 ms Rust budget (measured ~0.8 ms) | `workloads/multi_cursor_edit_1000_cursors` |
| Scroll sweep, 48 rows × 100k lines | ≤ 120 ms Rust budget (measured ~12.6 ms) | `workloads/scroll_sweep_100k_lines` |
| Vim corpus | 592 cases pass identically | `core/tests/vim-corpus` |

Hard constraints:

1. **No Rust, no XCFramework, no C ABI bridge** in the shipped app after the final removal PR.
2. **Editor surface and render path: no SwiftUI.** A `UIView` owning a `CAMetalLayer` drawn
   by our Metal renderer. UIKit for editor-adjacent chrome (preferred over SwiftUI generally;
   see §6.7).
3. **Hot paths allocate nothing per frame** and avoid avoidable ARC traffic, existentials,
   escaping closures, and Swift `String`/`Character` work. Use value types, `UnsafeBufferPointer`
   spans, preallocated pools/rings, and integer indices.
4. **C is allowed only where Swift cannot meet the target, isolated behind a Swift interface**:
   vendored [tree-sitter](https://tree-sitter.github.io) runtime + MIT grammar C sources (the
   same grammars the Rust core links today), plus a minimal C shim for Darwin/POSIX APIs in the
   macOS host daemon (`forkpty`, signals) if Swift's Darwin module cannot express them
   directly. There is no Linux target.
   No Objective-C except where UIKit requires it; no new third-party Swift/SPM runtime
   dependencies.
5. **Behavioral compatibility**: port the Rust tests first, never delete a behavior because it
   is hard; flag it. Preserve the shipped `ideavimrc` semantics, keymaps, theme JSON, recovery
   format (v3 write, v1–v3 read), remote protocol v1/v2 wire format, display-list `KDL1` format, file encodings
   (BOM/UTF-16/UTF-32/CRLF/CR/mixed), and every current shell interaction.
6. **Licensing**: MIT-compatible only (see `LICENSING.md`). Tree-sitter and grammars are MIT;
   no Zed/GPL code. Do not use `libgit2` (GPL-2.0 with linking exception is outside the
   permissive-only policy) or any GPL/LGPL library.
7. **The app builds and runs at every merge.** CI stays paused per Will; the local gate is
   `xcodebuild test` on an iPad simulator plus XCUITests, serialized under
   `/tmp/kestrel-shell-gate.lock`. CI workflows remain `workflow_dispatch` until runners are
   re-enabled, but keep them green when run.

## 2. Architecture at a glance

```text
┌───────────────────────────── UIKit app shell (Kestrel app target) ─────────────────────────────┐
│ Scenes/Windows (UIScene) · Sidebar · Inspector · Find/Project search · Tasks panel ·             │
│ Source control · Settings · Scratchpad · Workspace/file browser · Unsaved-change prompts        │
├────────────────────────────────────────────────────────────────────────────────────────────────┤
│ Editor surface (UIKit, no SwiftUI): MetalEditorView (UIView + CAMetalLayer)                     │
│   Input/IME (UITextInput, marked text) · Hardware keys · Touch/Pencil/Pointer planners           │
│   Accessibility (UIAccessibilityReadingContent, rotors) · Selection handles · Large-file banner  │
│   MetalDisplayListRenderer (triple-buffered ring, glyph atlas, retained backing texture)        │
├────────────────────────────────────────────────────────────────────────────────────────────────┤
│ Swift engine package — Packages/KestrelEngine (platform-neutral except KestrelText/RenderMetal) │
│   KestrelBuffer   rope/piece store · indices · anchors · load/encoding · large-file metadata    │
│   KestrelText     CoreText shaper · layout cache · wrap map · width model                        │
│   KestrelTheme    theme model · built-in palettes · scope resolution · WCAG audit                │
│   KestrelRender   frame primitives · KDL1 codec · Metal vertex builder                           │
│   KestrelEditor   selections · multi-cursor transactions · undo tree · movement · dirty ·        │
│                   find/replace · folds · frame builder                                           │
│   KestrelSyntax   tree-sitter C bridge · language registry/queries · incremental parse/highlight │
│                   fold/indent/brackets/outline · Blood fallback lexer                            │
│   KestrelVim      state machine · motions/operators/text objects · ex · registers · plugins      │
│   KestrelCommands command registry · keymaps · palette · discoverability                         │
│   KestrelSettings JSONC (spans) · layers · validation · schema                                   │
│   KestrelSearch   fuzzy matcher · file finder index · project search · replace preview           │
│   KestrelProject  filesystem abstraction · local fs · scan/ignore · watcher · recovery store     │
│   KestrelLsp      LSP client · diagnostics anchors · completion · navigation · registry          │
│   KestrelTasks    task specs/defaults/run plan · TaskRunner state machine · problem matcher ·    │
│                   JUnit/Gradle results · run-on-save                                              │
│   KestrelGit      object store (loose+pack) · index · diff · status · stage/commit/branch/log    │
│   KestrelTerminal VT parser · styled cell grid · scrollback · wrap/reflow · link detection       │
│   KestrelRemoteProto  protocol v1/v2 messages · framing · golden JSON                             │
│   KestrelRemote   client state machines · known hosts · bootstrap · SSH/TCP channels              │
│   KestrelSSH      SSH client (CryptoKit, D2 resolved) · key exchange/auth/channels            │
│   KestrelRegex    linear-time regex engine (Rust-compatible subset) for find/search/matchers      │
├────────────────────────────────────────────────────────────────────────────────────────────────┤
│ Platform frameworks: Metal · CoreText · UIKit · CryptoKit · Foundation · Security/Keychain ·    │
│   Network.framework/POSIX · os_signpost/OSSignposter · UniformTypeIdentifiers                    │
└────────────────────────────────────────────────────────────────────────────────────────────────┘
Host side (macOS only, not linked into the iOS app):
  Packages/KestrelRemoteDaemon → executable `kestrel-remote` (Swift, macOS executable)
  Wire-compatible kestrel-remote-proto v1/v2 daemon: Exec · PTY · LSP · FS (+v2 mutations) · Search
```

The Swift package lives under `Packages/KestrelEngine/` and is referenced from `project.yml`
(XcodeGen local package, library product `KestrelEngine`). It keeps the Rust crate dependency
order: lower modules never depend on higher ones; only the app target knows about UIKit and
the remote daemon target is separate. Platform-neutral modules are testable with `swift test`
on macOS in addition to the Xcode simulator suite.

The app target keeps `Sources/Kestrel/{Scenes,Workspace,Scratchpad,Remote,Tasks,SourceControl,
Search,Settings,Commands,Accessibility,Perf,Editor}`. `Sources/Kestrel/Bridge/*` (the C ABI
wrappers) is deleted slice by slice as each engine module becomes Swift; `Renderer` and the
editor surface are replaced by the Swift engine + new Metal pipeline in §6.

## 3. Module map and dependency rules

| Swift module | Ports from | Responsibility / key types | Depends on |
|---|---|---|---|
| `KestrelBuffer` | `kestrel-buffer` | Piece-rope text, line/byte/char/UTF-16 index, anchors, version log, load/encode metadata, large-file policy | — |
| `KestrelTheme` | `kestrel-theme` | `Theme`, `Rgba`, scope styles, built-in Night/Day/High-Contrast JSON, contrast audit | — |
| `KestrelText` | `kestrel-text` | `Shaper` (concrete CoreText impl), `LaidOutLine`, `LayoutCache`, `WrapMap`, width + grapheme/column math | KestrelBuffer (indices only) |
| `KestrelRender` | `kestrel-render` | `Frame` value primitives, `KDL1` codec, damage metadata; Metal vertex builder (app/Metal target) | KestrelText, KestrelTheme |
| `KestrelSyntax` | `kestrel-syntax` | `CTreeSitter` C target; language registry, queries, parse/highlight, incremental session, fold, indent, brackets, outline, Blood fallback | KestrelBuffer, C target |
| `KestrelEditor` | `kestrel-editor` | `EditorState`, `SelectionSet`, `Transaction`, `UndoTree`, movement, dirty, find/replace, folds, view/frame builder | Buffer, Text, Render, Theme, Syntax |
| `KestrelCommands` | `kestrel-commands` | Command registry, JSON keymaps, contexts, palette ranking, discoverability | KestrelSearch (fuzzy), KestrelSettings |
| `KestrelSettings` | `kestrel-settings` | JSONC span parser, layers, validation, JSON Schema, defaults | — |
| `KestrelSearch` | `kestrel-search` | Fuzzy matcher, finder index (recency/open boost), project search stream, replace preview | KestrelBuffer (scan), KestrelRegex, KestrelProject |
| `KestrelProject` | `kestrel-project` | `Fs` protocol/struct, `LocalFs`, `FakeFs`, root confinement, scanning/ignore, watcher, `RecoveryStore` v2 | KestrelBuffer (payload load) |
| `KestrelRegex` | (subset of `regex`/`regex-automata` behavior) | Linear-time NFA regex compile/match; Rust dialect subset; used by find/replace/search/problem matcher | — |
| `KestrelVim` | `kestrel-vim` | Full Vim state machine, motions/operators/registers/dot/ex/search/easymotion/sneak/surround/commentary/options/ideavimrc/which-key | KestrelEditor, KestrelCommands, KestrelSearch |
| `KestrelLsp` | `kestrel-lsp` | JSON-RPC framing/client, diagnostics anchor store, completion session/snippets, navigation, server registry/launch plans, remote transport | KestrelBuffer, KestrelRemoteProto, KestrelSettings, KestrelSearch |
| `KestrelRemoteProto` | `kestrel-remote-proto` | `Request`/`Response`/`Notification` model, length+JSON framing, negotiated capabilities, golden fixtures | — |
| `KestrelSSH` | `russh` usage in `kestrel-remote::client` | SSH client transport (KEX/auth/channel/open/exec), host-key verification callback, known_hosts | CryptoKit, Foundation |
| `KestrelRemote` | `kestrel-remote` client modules | Daemon bootstrap/version pairing, channel multiplexing, deadlines, TCP and SSH frame channels, client exec/pty/lsp/fs/search | RemoteProto, SSH, KestrelProject |
| `KestrelTasks` | `kestrel-tasks` | Task specs/defaults, run plans, `TaskRunner`, problem matcher, JUnit/Gradle parsers, run-on-save | RemoteProto, KestrelRegex, KestrelProject |
| `KestrelGit` | `kestrel-git` | Object store, index, diff/line diff/gutter, status, stage, commit, branch, log, transport abstraction | KestrelProject, KestrelRegex |
| `KestrelTerminal` | `kestrel-terminal` | VT state machine, styled cell grid, scrollback, soft-wrap reflow, link detection | — |
| `KestrelRemoteDaemon` | `kestrel-remote` binary | macOS host daemon CLI: roots confinement, token, Exec, PTY, LSP, FS v1/v2, Search, stdio server | RemoteProto, KestrelRegex, KestrelBuffer (search) |

App-layer ownership:

- `Sources/Kestrel/Editor/Render` → `KestrelRender` + new `MetalEditorRenderer` (app target,
  UIKit/Metal) and `MetalEditorView`.
- `Sources/Kestrel/Editor/{Input,Touch,Pointer,Vim}` → input/IME/touch/pointer stay in the
  app shell (UIKit glue + pure planners); `Editor/Vim/*` becomes thin wiring to `KestrelVim`.
- `Sources/Kestrel/Bridge/*` deleted; each bridge is replaced by a direct Swift call or by
  moving the logic into its `Kestrel*` module.
- `Sources/Kestrel/{Workspace,Scratchpad,Search,Tasks,SourceControl,Remote,Settings,Commands,
  Accessibility,Perf,Scenes}` remain shell code, calling Swift engine modules.
- Assets move to the package as resources or stay bundled in the app: `core/assets/themes/*.json`
  → `KestrelTheme` resources (or app Resources); `core/crates/vim/assets/ideavimrc` →
  `KestrelVim`; `core/crates/commands/assets/keymaps/*.json` → `KestrelCommands`;
  `core/crates/syntax/queries/**/*.scm` and fixtures → `KestrelSyntax`.

Dependency rule: no lower module imports a higher one; no engine module imports UIKit/SwiftUI
except `KestrelText` (CoreText, available on iOS/macOS), and the Metal renderer/editor surface
live in the app target. `KestrelRemoteDaemon` is built only for host platforms and never
linked into the iOS app.

## 4. Data structures and memory layout

### 4.1 Text store: persistent B+ tree rope of slice chunks over immutable byte arenas

`KestrelBuffer` replaces ropey with a **persistent B+ tree rope whose leaves are UTF-8 byte
slices over immutable arenas** (a rope and piece table combined). The Rust core's contracts
(O(log n) char/byte/UTF-16/line seeks, borrowed streaming line iteration, chunk-local line
scans, cheap snapshots, anchor version log) come from a balanced tree of chunks; a flat piece
list would force index rebuilds or suffix memmoves on edit and copy snapshots.

Why this shape:

- **Zero-copy open of the common case.** Valid UTF-8 files (with or without BOM) are
  memory-mapped and referenced directly by chunk slices: an `mmap` plus one counting pass
  builds the leaf summaries — no 100 MB copy into tree nodes. Non-UTF-8 encodings
  (UTF-16LE/BE, UTF-32LE/BE, BOM or heuristic) decode once, streaming, into a decoded byte
  arena, preserving current `Buffer::load` semantics (`U+FFFD` replacements, `LoadMetadata`,
  binary flag, progress callback). The append-only **edit arena** stores inserted text;
  deleted text stays in its arena while an undo node, snapshot, or anchor log can still reach
  it. Arena lifetimes are reference-counted; compaction copies only when an arena has no
  shared snapshots.
- **Persistent snapshots for background work.** Rope nodes are immutable and path-copied on
  edit; a snapshot is one root reference + version (no chunk array copy). Syntax/search/LSP
  jobs work on `RopeSnapshot` values tagged with their version; stale results are dropped.
- **O(log n) edits and queries with cache-friendly leaves.** Leaves hold 8–16 chunks and
  internal nodes up to 64 children; edits split/merge leaves and copy only the root path
  (typically 3–4 nodes). Every node caches aggregate counts so prefix seeks walk the tree;
  within a leaf chunk, scanning is bounded by the chunk size (target 16 KiB, max 64 KiB),
  with an ASCII fast path. Chunks split at line boundaries where possible and never between
  CR and LF, so line/column math stays correct across chunk seams.
- **Value types in the hot path.** Chunks are small `struct`s stored inline in leaf storage;
  arenas are `final class ByteArena` objects owning `UnsafeRawBufferPointer` memory. The
  frame/find/search path reads borrowed slices through `UnsafeBufferPointer`; no `String`,
  `Character`, dictionary, or per-chunk object is created. Internal node references are
  implementation-owned indices/boxes (a small slab per tree generation), so traversals avoid
  ARC traffic beyond the root.

```swift
struct Chunk {                 // leaf entry; points into an immutable ByteArena
    var arenaID: UInt32        // index into the tree's arena table
    var byteOffset: UInt64     // offset in arena (mmap / decoded / edit arena)
    var byteCount: UInt32      // <= 64 KiB; target 16 KiB
    var charCount: UInt32      // Unicode scalar values (Rust `char` semantics)
    var utf16Count: UInt32     // UTF-16 code units
    var lineBreaks: UInt32     // LF, CRLF, or CR breaks wholly inside the chunk
    var flags: UInt8           // ascii, startsWithCR, endsWithCR, ...
}

struct NodeSummary {           // cached on every leaf and internal node
    var bytes: UInt64
    var chars: UInt64
    var utf16: UInt64
    var lineBreaks: UInt64
    var chunkCount: UInt32
}
// TextRope = root + version + LineEndingCounts + LoadMetadata + arena table
```

Version and edit semantics are observable and must match `core/crates/buffer/src/lib.rs`:

- Every `insert`/`delete` bumps `version` by one and appends one `Edit` record; an empty
  insert/delete still bumps and logs. `replace` is delete-then-insert: 0 bumps for a no-op,
  1 for a pure insert/delete, 2 for a true replacement (see anchor tests).
- Line breaks are exactly LF, CRLF, CR, out of ropey's `cr_lines` mode; U+000B, U+000C,
  U+0085, U+2028, U+2029 are ordinary characters. An empty buffer has 1 line; a trailing
  break starts a final empty line; `line()` clamps to the last line and includes its
  terminator; CRLF is one break and one grapheme cluster, but both scalar chars are
  addressable. Streaming line iteration yields borrowed slices and reuses one carry buffer
  across chunk boundaries, including CRLF split across chunks.
- `LineEndingCounts` are live (incrementally updated on every edit using one-char left/right
  context, so a CRLF split across edit boundaries is recounted correctly; never underflow).
- `Buffer::load` semantics are ported exactly: UTF-32 BOMs checked before UTF-16 before
  UTF-8; BOM-less UTF-16 heuristic over a ≤2048-byte sample (perfect ≥2 pairs / strong ≥4
  pairs, strictly more than the opposite side, low-confidence unless perfect with ≥16
  pairs); invalid bytes → U+FFFD + `replacement_count`; binary = NUL in the raw stream for
  **UTF-8 only** (structural NULs in UTF-16/32 are exempt); source byte count vs decoded
  text; large-file threshold default 8 MiB inclusive (`is_large_file`, feature policy: no
  soft wrap, viewport-only highlight, no LSP by default); load progress callback fires after
  each chunk with the partially loaded buffer at version 0; chunk size 64 KiB (max 1 MiB).
- Saving streams chunks back in the original encoding/BOM and reproduces the bytes (CRLF/CR
  kept verbatim; UTF-16/32 batched; surrogate pairs never split across batches). Atomic save:
  temp sibling + fsync + rename in `KestrelProject.LocalFs`.

Anchors are implemented separately over the rope (§4.2), not attached to leaves.

Line breaks are exactly `\n`, `\r\n`, `\r` (never Unicode line separators), matching
`ropey`'s `cr_lines` behavior. "Char" means **Unicode scalar value** (Rust `char`), not Swift
`Character` (grapheme cluster); grapheme boundaries are computed only for cursor movement,
word/line commands and touch hit-testing.

### 4.2 Coordinate contract and anchors

`KestrelBuffer.Index` is the single implementation of every conversion and must match
`core/crates/buffer/src/index.rs` exactly (including clamping and mid-character snapping):

- `char ↔ byte`: `byte_to_char` snaps a byte inside a multi-byte scalar down to the owning
  scalar; `char_to_byte` returns the first byte of the scalar.
- `char ↔ utf16`: a UTF-16 offset between surrogate halves snaps to the owning scalar.
- `Point { line, col }`: 0-based line; `col` in UTF-16 code units from line start (LSP-style);
  line breaks LF/CRLF/CR each end one line, and `LineEndingCounts` tracks current text live.
- All out-of-range inputs clamp, never trap; O(log chunks) + bounded chunk scan.

Anchors (used by diagnostics, folds, and anything that must stick to text across edits):

- `Anchor { offset: Int, bias: .left/.right, version: UInt64 }` is a small value (no object);
  resolving replays `Edit` records from `anchor.version` to current. Insert at the anchor
  offset shifts `.right` and leaves `.left`; a delete over the anchor collapses it to the
  deletion start under both biases. Out-of-range, forged, future, or pruned anchors
  skip-and-clamp, never trap. Snapshot anchors resolve approximately on the snapshot.
- Store per bias as **blocks of offsets with sqrt-decomposition lazy range-add/range-assign**
  (same design as `core/crates/buffer/src/anchor.rs`; 64/128-slot blocks): map an `Edit` to
  range operations per bias. Batch resolution groups anchors by `(version, bias)` (walk the
  log once, apply blocks, no per-anchor replay) and falls back to per-anchor replay for small
  groups (<64 overall, <8 per bias). Reuse scratch buffers; no per-anchor allocation.
- The version `EditLog` keeps `version - baseVersion == log.count`; prune threshold 4,096
  records retains the newest 1,024. Tests must cover the exact bias contract, multiple
  version bumps from `replace`, log pruning, snapshot log reset, and the 10k-anchor/1k-edit
  benchmark.

### 4.3 Editor state, transactions, undo, dirty, folds

`EditorState` (owned by the main thread; a Swift class around value-structured state) owns a
`TextRope`, `SelectionSet`, `UndoTree<Transaction, SelectionSet>`, layout cache, wrap map,
fold state, dirty fingerprint and optional syntax highlight spans.

- `Selection { anchor, head }` + `SelectionSet` (normalized, non-overlapping, primary index);
  a selection's cursor is its head. Column (rectangular) selections are stored as per-line
  ranges by the shell/Vim visual-block layer and converted to multi-cursor selections for
  edits, as today.
- `Transaction`: `edits` (ascending pre-edit char ranges + replacement text), `inverseEdits`
  (ascending post-edit), `selectionsBefore`, `selectionsAfter`; applying uses last-to-first
  so earlier edits never invalidate pending ranges. One command = one transaction = one undo
  step; consecutive typing may group under the undo tree's rules.
- `UndoTree`: branching tree (undo then edit creates a new branch), `RecordOptions`
  (`groupable` typing, `cursorJump`), defaults 1,024 transactions / 65,536 edits / 300 ms
  typing window; oldest dead branches pruned first, then oldest chain nodes. Undo/redo restores
  the exact selection set; no history is discarded on branch creation. Pending groups flush on
  cursor jump, mode change, explicit break, save, and before undo/redo.
- Dirty tracking: saved fingerprint (streaming FNV-1a over decoded text's UTF-8 + byte length +
  version) and `ExternalChange` classification (`unchanged`, `externalOnly`, `localOnly`,
  `conflict`, `deleted`) exactly as `editor/dirty.rs`; a version match is clean; otherwise
  compare cached per-version hashes; large files skip the hash fallback in `is_dirty` (blame
  version only) while an explicit external check always decodes and compares **decoded text**
  (encoding/BOM/lossy-load agnostic — not serialized bytes); undo back to saved content reads
  clean. `mark_saved` adopts a pending captured save fingerprint only when the live buffer
  still matches the captured content (issue #642) and is not cleared by reseed (issue #723);
  `save_to_path_guarded` re-checks disk and refuses to overwrite an external conflict.
- Folds: editor-owned `FoldState` maps logical lines ↔ composed display rows. Installed fold
  ranges are laminar (outermost first), deduped by byte anchors, levels capped at 99;
  manual open/closed overrides are keyed by byte `(start, end)`; effective closed =
  `enabled && manual[key].unwrapOr(level > foldlevel)` with default `foldlevel = 99`.
  `z` actions (`zc/zo/za/zC/zO/zA/zv/zx/zX/zm/zr/zM/zR`) write manual state even while
  disabled and re-enable on close/normalize. Frames build only visible composed display rows
  (closed-fold body rows hidden, header suffix `"  ... N line(s)"`, gutter marker); `FrameInfo`
  reports `firstDisplayRow`, row map (display/logical/fold), totals, and `anchored_first_row`.
  Fold remap on edits uses start/end byte affinity (`map_start`/`map_end`): insert at start
  moves start, insert at end leaves end, interior edit expands to replacement bounds, fully
  deleted spans collapse and drop; row offsets shift by hunk line delta. Edits intersecting
  hidden lines open the covering fold first (edits on the header do not); undo/redo hidden
  edits open first; selections clamp/snap to the header; Vim/editor vertical motions skip
  hidden ranges as one step and other motions snap landings to the header. Soft wrap composes
  after fold filtering (display row = fold-filtered logical line → wrap segments); a display
  cache is keyed by `(foldVersion, wrapGeneration)`, never the buffer version.
- Find/replace lives in `KestrelEditor` over `TextRope` windows (32,768-char windows; literal
  overlap = needle length−1 folded as needed, regex overlap 4,096 with doubled-window rescan
  when a match touches the window end; regex `multiLine` so `^`/`$` anchor lines unless
  inline `(?-m)`). Zero-length regex matches advance one scalar and suppress a zero-length
  match immediately after a non-empty one. Whole word = neighbors not Unicode alphanumeric/`_`.
  Case-insensitive literal folds Unicode lowercase and maps folded offsets back. Regex
  replacement expands `$1`, `${name}`, `$0`, `$$` with one char of context re-match and a
  literal fallback; find-next/prev/count and replace-one/all port all matching rules; replace
  builds one multi-cursor `Transaction` (one undo step); empty pattern/invalid regex returns
  `InvalidPattern` and mutates nothing.

### 4.4 Text shaping and layout

`KestrelText` implements the shaping trait as a concrete, final `CoreTextMonospaceShaper`
(no existential on the hot path; protocol/generic used only for tests/fallback). It speaks
**bytes and scalar offsets**, never `String` per glyph.

- ASCII fast path: `CTFontGetGlyphsForCharacters` into a reusable glyph buffer; advances via
  `CTFontGetAdvancesForGlyphs` (or the font's fixed advance for genuine monospace); column
  mapping without grapheme segmentation. This is the path for code and all benchmarks.
- Non-ASCII / grapheme clusters: CoreText shaping over clusters (`CTLine`/`CTRun` on the
  cluster or short run), cached; tabs expand to tab stops; no TextKit/NSLayoutManager anywhere.
  Terminators are never shaped. Widths follow the ported `width` model (control clusters incl.
  CRLF width 0, tabs to next stop, East-Asian wide/emoji 2, combining marks 0; offsets inside
  a cluster snap to its start, columns inside wide glyphs/tabs snap left). `x_for_column` snaps
  toward cluster start; `column_for_x` splits at the cluster midpoint (ties downstream) and is
  NaN-safe; zero-advance clusters are skipped; clusters are stored in increasing-x order
  (bidi/RTL visual reorder is out of scope for the monospace fallback, as in Rust).
- `LaidOutLine` stores glyphs (`CGGlyph`, cluster index, x, advance), runs, clusters
  (char/byte ranges, x, advance), width, source scalar count, with the invariants asserted:
  clusters partition chars, non-empty ranges, glyph cluster indices valid, runs in bounds.
  `LayoutCache` is a bounded intrusive LRU (default 512 lines) keyed by an FNV-1a content
  hash (8-byte chunks) + font key/hash + sanitized size bits; a hit verifies full text and
  font before use, so collisions cost a reshape, never wrong glyphs. Font size sanitizes to
  default 12; `FontMetrics` defaults 0.8/0.2 of size when missing. Fonts are fixed per editor
  instance; a font/size change bumps the cache key.
- Soft wrap (`WrapMap`): greedy word wrap with break opportunities only on runs of exact
  `" "`/`"\t"` clusters; a too-wide word moves whole if it fit after earlier words, else
  hard-breaks at grapheme boundaries; single cluster wider than the row is placed whole;
  continuation rows preserve leading indent unless indent ≥ width or disabled; whitespace-only
  lines get no continuation indent; non-positive/NaN widths mean unbounded; widths sanitize
  bad values to 0. Segments partition the stripped line contiguously; trailing separator
  bytes stay in the previous segment range but not its width. `WrapMap` is flat line entries
  + segments, updated incrementally per edit by splicing only affected lines and shifting
  later row starts (row-delta suffix shift is a measured hot spot; a Fenwick/lazy row offset
  may replace the flat shift if the ported benchmark needs it, without changing mapping
  results). Unwrapped rows shape only a viewport-sized prefix (`cols*8+64`, min 1,024 chars)
  plus one column of margin; wrapped rows shape only to their segment end; caret/selection x
  past the prefix clamps (issue #509) while carets are still emitted and clipped by the shell.

### 4.5 Theme, syntax and search structures

- `KestrelTheme`: parse the same theme JSON (`kestrel-night`, `kestrel-night-high-contrast`,
  `kestrel-day`); packed `Rgba` `0xRRGGBBAA`; `parse_hex` accepts only `#rrggbb`/`#rrggbbaa`;
  rules expand comma selectors (trim + ASCII lowercase) and resolve per field by longest
  dot-boundary prefix, `"*"` specificity 0, later rule wins ties, fallback to
  `ui.foreground`; unknown fields ignored, version 1 only, input ≤1 MiB / 4,096 rules /
  name ≤128 chars; WCAG luminance ignores alpha, thresholds 4.5 AA / 7 AAA / 3 non-text, and
  contrast audit checks the exact label set (editor/gutter/selection/caret/every rule fg on
  bg and current line, selection-fg fallback, tolerance). Built-ins: Night (intentionally not
  AA for dim comments), Night High Contrast, Day. Resolve scopes through a prebuilt flat table
  so theme switches cost one rebuild, never per-frame work.
- `KestrelSyntax`: vendored tree-sitter runtime 0.25.10 (ABI 13–15, MIT) + grammars compiled
  as C sources from the cargo registry cache into a `CTreeSitter` target behind a Swift
  wrapper (`TSLanguage`, `TSParser`, `TSTree`, `TSQuery`, `TSQueryCursor`): Swift 0.7.4,
  Rust 0.24.2, C 0.24.2, C++ 0.23.4, Python 0.25.0, TypeScript/TSX 0.23.2 (both grammar
  directories), Java 0.23.5 — all MIT; record versions/sources/licenses; vendor the C sources
  into the repo so builds do not need the cargo cache. Port the `Language`/`GrammarStatus`
  registry (8 Ready, Blood AwaitingUpstream; extension table `.h`→C), all 17 hand-written
  query files (`queries/<lang>/{highlights,folds}.scm`, Java `outline.scm`; no predicates),
  `Scope` 23 variants (append-only raw values; dotted capture fallback), scope→palette slot
  resolution, `Highlighter` (compiled query per grammar, capture index → Scope, clip captures
  to requested range, drop unknowns), deterministic overlap sweep (shorter span wins byte;
  same-range tie → later query capture; adjacent same-scope coalesce; sorted disjoint
  non-empty clipped spans), fold queries (multi-line nodes only, sorted start asc / longer
  outer first, deduped, `hidden_line_range = start_row+1..=end_row`; Blood best-effort bracket
  pairs), lexical indent/auto-indent (`IndentOptions` defaults, C-family/Python/Java rules,
  shiftwidth explicit precedence, existing-indent wins), bracket index (lexical skipping
  strings/chars/raw strings/comments/templates/regex; tree-builder agreement; angle brackets
  never paired; O(log n) matching + rainbow depth), outline (Java `@range`/`@name.<kind>`),
  edit config table (comment markers/block comments/indent/auto-pairs; Rust unpaired `'`,
  Python `#` only; Gradle `.gradle`/`.kts`), and the Blood fallback lexer (provisional table
  kept verbatim). Incremental contract is ported exactly: char→byte `ByteEdit` → `InputEdit`
  (rows by `\n`, byte cols) applied to a clone of the head tree; one in-flight background
  job + one coalesced stash, cancellation token polled via parse progress, optional deadline;
  any old tree with ERROR/MISSING forces a full parse so incremental results always equal a
  fresh parse; commit drops stale/epoch-mismatched results (`targetVersion <= committedVersion`),
  clears cache when head version moved, invalidates changed ranges (whole source by default,
  exact tree-to-tree ranges opt-in), and fills the viewport ± 100 lines lazily; the shell
  cache holds sorted spans + coverage intervals. Syntax runs on a snapshot and never blocks a
  frame: first frame paints foreground, colours fill when jobs commit.
- `KestrelSearch`: port the DP fuzzy matcher exactly (scores: match 16, exact-case +1,
  consecutive +5, boundary/start +8, path separator +8, word boundary +7, camelCase +7,
  digit transition +6, filename start +4, in-filename +2; gap/trailing penalties; smart-case
  only when query has uppercase, per-char simple folding; ASCII byte fast path; character
  indices strictly increasing, one per query char; deterministic top-k tie by input index;
  parallel batch over scoped threads equivalent when large, deterministic). `FinderIndex`:
  dense entries + path map + 2,048-entry touch history, path normalization rejecting empty/
  `.`/`..`/root/`../` escapes, byte-exact non-UTF-8 paths, O(1) add/remove/rename (swap-remove)
  and directory events, reconcile against `FileTree`, combined score = fuzzy + open boost 32
  + recency boost `24 × 0.5^(age/24h)` (future age 0), ordered by combined score, latest
  access sequence, display string, slot; empty query lists all by MRU; only top-k survivors
  get indices. Port the walker/ignore rules (`.gitignore`/`.ignore`/global/parent excludes,
  hidden toggle, `.git` excluded, binary skip, globset include/exclude with basename fallback
  for patterns without `/`), line-oriented `SearchMatch` (1-based line, stripped terminator
  `\n`/`\r\n`/`\r`, merged sorted byte ranges on char boundaries), deterministic parallel
  collection, capped results with truncation/cancelled stats, streaming producer with
  bounded backpressure and cancellation at match/file boundaries, and pure replace preview
  (grouping/order, byte splicing with hostile-range defense, `$` template expansion with
  literal fallback). The current Swift local project search is a simplified stopgap
  (FileManager walk, no `.gitignore`, ICU regex, 5 MB file cap); the rewrite unifies on the
  ported engine while keeping shell UX limits intentional where tests pin them.
- `KestrelRegex`: **linear-time Thompson NFA/PikeVM** compiled to bytecode, matching the Rust
  `regex` dialect subset the engine actually exposes (literals, classes, Unicode classes used
  by tests, `\d \w \s`, anchors `^ $ \b \B`, groups incl. named capture, alternation,
  greedy/lazy `* + ? {m,n}`, `(?i)`/case modes, replacement `$1`/`${name}`/`$0`/`$$`,
  multi-line line anchors, leftmost-first non-overlapping, exact zero-length advance and
  post-non-empty suppression). Unsupported constructs (lookaround, backreferences) must fail
  with `InvalidPattern`, exactly like the Rust engine. Do **not** use ICU/NSRegularExpression
  for this contract: it accepts lookaround/backreferences and can backtrack. Tests port the
  Rust pattern/error cases and the fuzz corpora; any dialect gap is flagged, not silently
  accepted.

### 4.6 Remote, LSP, tasks, git, terminal, recovery structures

- `KestrelRemoteProto`: enums/structs for `Request`/`Response` (Hello/Pong, Exec, Output, Exit,
  PtyOpen/PtyData/PtyInput/PtyClose, LspSpawn/LspData/LspClose, FsRead/Write/List/Stat/Watch/
  FsCopy/FsRename/FsCreateDir/FsRemove, Search, Cancel, Error, Ack), protocol 1 and 2,
  8 capabilities (Exec, Pty, Lsp, FsRead, FsWrite, FsWatch, Search, FsMutate) with
  intersection negotiation; max frame 16 MiB; invalid/unknown/missing fields follow serde
  rules (unknown fields ignored, unknown enum variants error, default/null fields omitted).
  Framing = 4-byte big-endian length + UTF-8 JSON; an ordered JSON encoder keeps field
  order/key names byte-compatible with the 37 golden fixtures (`remote-proto/tests/fixtures/
  *.json`, `golden.rs`, plus behaviour/proptest/fuzz corpus tests) and `decode` returns
  "need more bytes" on every proper prefix, never panics on arbitrary bytes. `KestrelRemote`
  clients keep the pure state machines: per-request id (never reused while in flight),
  route streamed frames by id, exactly one terminal `Exit`/`Error` per stream, connection-lost
  synthesizes one terminal `Error{io}` per pending id, explicit deadlines/timeouts, bootstrap
  version probe/upload path, root-confinement helpers, exit code `128 + signal`. Swift
  `Task`/actor for I/O but frame channel bookkeeping stays lock-bounded and closure-light.
  Remote transport default connect timeout 15 s; host-key prompt 120 s fail-closed; bootstrap
  command timeout 60 s; bounded stderr tail 16 KiB.
- `KestrelSSH` (D2 resolved: pure Swift CryptoKit): SSH-2 client over CryptoKit (X25519 KEX,
  Ed25519/RSA/ECDSA host and user keys via Security/CryptoKit, AES-GCM/ChaCha20-Poly1305,
  SHA-2) with host-key verification callback, known_hosts persistence, session channel
  opening and exec. Keys stay in Keychain via the shell; no private keys in logs. Interop
  tests against local `sshd` fixtures where available; protocol vectors pinned.
- `KestrelLsp`: JSON-RPC over pipes/remote channel; diagnostics anchored via `KestrelBuffer`
  anchors (start right bias, end left bias), versioned publish stale-drop, pull full/unchanged
  resultIds, 10k cap; completion session with trigger policy, local re-filter via fuzzy matcher,
  resolve lazily, snippet parser (tabstops/placeholders/choices/variables, `$0`, mirrored
  indices) ported with fuzz corpus; navigation request normalization; server registry launch
  plans with root markers/probe/settings overrides/crash backoff.
- `KestrelTasks`: pure `TaskRunner` state machine (no I/O, injected clock) for task/plan steps,
  streamed output, compile→run `Next`, cancel/rerun, connection-lost; `ProblemParser`
  chunk-split invariant (any chunking yields the one-shot result), ANSI stripping, CR rewrite,
  per-program matchers (cargo/rustc, swiftc/xcodebuild, clang/gcc, tsc, Python, javac/Gradle);
  JUnit XML + Gradle console test results; task specs/defaults/run plans/AoC day helpers.
- `KestrelGit`: port `git` contracts to pure Swift — loose and packed objects with delta
  chains, index v2/v3/v4 (the shell's `GitObjectStore`/`GitIndex`/`LineDiffer` are the starting
  point and are largely already in Swift), status/diff/gutter, stage/unstage/discard,
  commit/amend, branches/log, config/upstream, ignore rules. No libgit2. Remote transport
  (push/pull/fetch) is completed in S9 (D5 resolved) and is required before Rust removal,
  reusing the Swift SSH/HTTPS transports.
- `KestrelTerminal`: VT parser port (SGR 16/256/truecolor, cursor motion, erase, scroll
  regions, alternate screen, LF/CRLF mode 20/IND), styled cell grid with capped scrollback,
  row soft-wrap metadata with reflow on resize, cursor remap, `file:line:col` link detection;
  output batching/UTF-8 lossy decoder (split character hold) matches daemon batching tests.
- `KestrelProject.RecoveryStore`: **on-disk format preserved**. One file per entry
  `<id>.kestrel-recovery` (id = 16-hex FNV-1a of key), header line JSON + `\n` + raw payload;
  current writer is **format version 3** (header carries id, key, target path, saved-at ms,
  payload length + FNV-1a hash, saved fingerprint, per-store monotonic `seq`, and a header
  digest over all fields; v1 has no digest, v2 has digest without `seq`) and must read v1,
  v2, and v3, rejecting tampered/truncated/unsupported bytes as typed `Corrupt` and never
  panicking. Per-store sequence lives in `.kestrel-seq` (recover from max surviving seq if
  lost); caps 64 entries / 256 MiB total payload; prune oldest by `seq`, never the entry just
  saved; `list` skips corrupt entries; prune claims by rename then re-verifies before delete
  (race-safe); `prune_clean`/`discard_if_unchanged` semantics kept. Existing recovery files
  written by the Rust build must restore in Swift and vice versa. Atomic writes via `LocalFs`
  (temp sibling, fsync, rename, permissions preserved, symlink save-through rules).
- `KestrelProject.LocalFs`/`FakeFs`: the rooted `Fs` abstraction, lexical `..`/symlink escape
  checks, dangling-symlink behavior, directory fsync semantics, deterministic `FakeFs`
  (logical clock/synchronous watch) for tests, watch events (FSEvents/DispatchSource; polling
  fallback only where necessary), atomic write (temp `.kestrel-tmp-*`, permissions
  applied before writing, read-only refusal, stale temp sweep), and scanning (`FileTree` with
  stable entry ids, default ignored dirs `.git,target,node_modules,.build,.gradle,build,
  DerivedData,__pycache__`, ignore/gitignore/parent rules, incremental `rescan_dir`).
- `KestrelRemoteDaemon`: host CLI `kestrel-remote` with `--stdio`, `--version`, `--help`,
  repeatable `--root`, `--require-token` (`KESTREL_REMOTE_TOKEN` env, min 16 chars, constant-
  time compare on every Hello before capabilities; never argv), exit 2 on usage/root errors,
  root canonicalization/containment (symlink-aware deepest-existing-ancestor resolution;
  routes are a routing boundary, not a sandbox), `Exec` process groups/kill and stdio,
  bounded queues, real PTY with bounded queues and 2 ms/16 KiB output batching, incremental
  lossy UTF-8 hold, `LspSpawn` pipes, `Fs*` v1 + v2 mutations (`FsMutate` + protocol ≥2),
  watch events, Search delegated to `KestrelSearch`, Cancel acks, EOF kills children and
  waits ≤5 s; stdio-only (no listener). Platform: **macOS only** (D1 resolved: no Linux
  target).

## 5. Threading, ownership and lifetime model

- **Main thread owns the document.** Input handling, `EditorState` mutations, selection/undo,
  layout/frame building and Metal encoding run on the main thread (the `@MainActor` shell
  controller owns the editor; pure engine structs are nonisolated for speed and debug-invariant
  checked). No locks are held across frame production; no background thread mutates a live
  buffer.
- **Snapshots go out, version-tagged results come back.** Parsing/highlighting, save encoding,
  project search, file-tree scanning, git status, LSP decode and diffing operate on immutable
  `TextRope` snapshots or file bytes on background tasks (bounded worker pool / `Task.detached`
  with priorities). Results carry `(bufferVersion, ranges)`; the main thread drops stale
  versions. No closures are invoked from background threads into the UI: completion resumes on
  the main actor or pushes into a bounded event queue drained once per frame.
- **One in-flight job per document**, with one coalesced pending edit (syntax/highlight);
  cancellation via a lock/atomic token checked at chunk boundaries (using
  `OSAllocatedUnfairLock`/atomic flag — no per-candidate closure allocations).
- **I/O never touches the frame path.** SSH/TCP reads, LSP pipes, daemon streams and file
  watchers live on dedicated tasks/queues; the frame path reads only cached state. Deadlines
  are explicit on remote one-shots.
- **Isolation choices**: value types (`struct`, `enum`, `ContiguousArray`,
  `UnsafeBufferPointer`) for data; final classes only for arenas, controllers and I/O
  transports. Avoid actors in per-frame paths (actor hops cost latency); actors are fine for
  remote/LSP/session coordinators. All targets build with the Swift 6 compiler in Swift 5
  language mode during S1–S9 (D6 resolved), with explicit `@MainActor`/actor boundaries and
  strict-concurrency warnings; the engine/daemon package targets flip to Swift 6 strict mode
  in S10.

## 6. Render pipeline and editor surface

### 6.1 Metal renderer

- `MetalEditorView` is a `UIView` whose backing layer is a `CAMetalLayer`
  (`layerClass` override or explicitly installed): `pixelFormat = .bgra8Unorm`,
  `framebufferOnly = true`, `maximumDrawableCount = 3`, `displaySyncEnabled = true`,
  `drawableSize = bounds.size × contentScaleFactor` updated on resize/scale changes.
- **Triple buffering**: 3 slots of (vertex buffer, uniform buffer, in-flight semaphore). The
  renderer never waits for the GPU while encoding; `waitUntilCompleted` is never called on the
  frame path. Acquire a drawable with `nextDrawable()`; if nil, skip the frame.
- **No allocations per frame**: vertex storage is a preallocated `MTLBuffer` ring (grown only
  on resize/overflow) written through `UnsafeMutableBufferPointer`; frame primitives are built
  in a reusable `FrameBuffer`; glyph runs reference cache entries by index; uniform data uses
  `setVertexBytes`. No `String`, `Array` growth, closure, or existential in the loop.
- **Compiled at build time**: shaders live in `.metal` source files compiled into the app's
  default `MTLLibrary` (no runtime `makeLibrary(source:)` on launch/first frame). Pipeline and
  sampler states are created once; if first-frame pipeline setup is measurable, initialize
  it before the first drawable but outside the editor's document-open path.
- Pipeline: one shader/pipeline for solid and atlas-textured quads (an explicit `textured`
  flag; alpha blend as today). The renderer walks the editor's frame primitives (rects, glyph
  runs, carets) and appends vertices in paint order: background, gutter background,
  current-line/fold-header rects, selection rects, glyph runs, fold suffix, gutter numbers,
  carets. Highlight spans are resolved in one forward sweep, clipped to the viewport text width
  plus one advance; selection rects clip to text width; carets past the clip are still
  emitted (shell clips). No `Array` literals or closure arrays per quad. A later optimization
  (instanced unit quads with a compact instance buffer) is allowed if vertex assembly shows
  up in profiles; primitive output must stay identical.
- **Retained backing texture + damage**: keep the current shell's partial-redraw design
  (retained `bgra8Unorm` texture, one scissored pass per damage rect, then blit to the
  drawable) for edited rows/scroll bands; a full-redraw frame clears and draws unclipped.
  Damage is optional correctness-wise (drawing the whole viewport is the fallback); row-band
  damage is computed by the editor on edit/scroll. `KDL1` `damage` semantics stay compatible
  for tests.
- **Display link**: `CADisplayLink` scheduled on the main run loop in `.common` modes (so
  scrolling/tracking does not pause it); `preferredFrameRateRange = CAFrameRateRange(minimum:
  60, maximum: 120, preferred: 120)` when the screen supports it (`UIScreen.maximumFramesPerSecond`).
  The link is paused when there is nothing to draw (no edit, scroll, selection, caret blink or
  animation) and resumed on invalidation, matching the existing dirty-frame model; caret blink
  schedules frames only on its phase changes. Scrolling on the display link interpolates from
  the momentum planner at the display's refresh rate (60 Hz on the primary iPad Air 4,
  120 Hz where ProMotion hardware is available); touch/pointer events update target offset
  immediately.
- **Glyph atlas**: `r8Unorm` coverage atlas with shelf packing, multi-page/LRU eviction (or
  reset + rebuild visible rows) and a key derived from `(CTFont, CGGlyph, scale)` — never
  `CTFontCopyPostScriptName(... ) as String` per glyph as the current shell does. Cache
  `CTFont`, PostScript name, and `EditorFontMetrics` per (font, size, scale) once. Glyph
  bitmaps rasterize via `CTFontDrawGlyphs` into a reusable grayscale `CGBitmapContext`
  (coverage buffer) and upload to the atlas; no per-glyph `CGContext`/path/row-reversal
  allocations. Colour is in the vertex; theme changes do not re-rasterize. Precompute
  glyph quad geometry/UVs per shaped run once, not per display-link tick. Fonts: system
  monospace options and bundled OpenMono (OFL) preserved.
- **Current shell hotspots this replaces** (all must disappear): whole-text `String` rebuild
  per edit (`prefix+insert+suffix`), full line-split/`damageRects` O(n) per edit, per-segment
  `NSAttributedString`/`CTLine` shaping and prefix re-shaping, `DisplayListCodec.encode`
  allocating a blob then re-validating it in the renderer, per-glyph atlas key `String`,
  per-frame pass/encoder allocation and backing-texture blit, runtime shader source compile,
  and SwiftUI `@Published documents` updates re-evaluating the 4,000-line window view per
  keystroke. The new pipeline reads the Swift editor directly via cached layout.

### 6.2 Frame production

`EditorState.frame(viewport:)` (KestrelEditor) builds a value `Frame` for the visible rows only:

1. Compose display rows: fold filter → soft-wrap segments; viewport is
   `(firstDisplayRow, rowCount, widthPoints)` with all inputs sanitized (NaN/negative → empty).
2. For each visible row: resolve logical line from `TextRope` (O(log chunks) + line seek),
   shape only the viewport-width prefix (+1 column margin) through the layout cache, clip glyph
   runs at the text width, resolve highlight spans (sorted spans, binary search from cursor)
   through the theme to packed colours, and split runs at colour boundaries.
3. Emit background/gutter/current-line/selection rects, glyph runs (glyph id + x advance +
   colour), carets. Fold headers draw background + placeholder suffix (`…`/fold text) as in
   core; hidden lines are skipped. Selection and caret columns use the exact layout mappings.
4. Keep `FrameInfo` (`totalDisplayRows`, row map, anchored first row) for the shell's scrollbar
   and hit-testing, and `Viewport` clamping identical to `core/crates/editor/src/frame.rs`.
5. `KestrelRender` also keeps the `KDL1` encoder/decoder (wire-format v1) tested against the
   same encoded fixtures; the Metal path consumes the Swift `Frame` directly and has a parity
   test that the old KDL1 path and direct path produce identical primitives. `KDL1` remains
   the golden format for tests/debug and any future decoupling.

### 6.3 Text input, hardware keyboard, IME

- Keep the current `UITextInput` contract in UIKit: `MetalEditorView` implements `UITextInput`,
  `UIKeyInput`, `UITextInputTraits` directly against `EditorState` through a cached
  UTF-16↔char offset bridge (O(log chunks), no full-text fetch). Marked text / composition:
  pure `MarkedTextState` machine ported unchanged; `setMarkedText`/`unmarkText` replace the
  composition region; explicit commands/selections end composition keeping text; dictation and
  autocorrection/smart punctuation are disabled for code.
- Hardware keys: data-driven keymap (`EditorKeyCommands` + `KestrelCommands` keymap data);
  UIKit key commands/`pressesBegan` route platform chords (Cmd combos, arrows, Home/End,
  shift-extend, Cmd+A, etc.) while plain keys go to Insert mode or `KestrelVim` when enabled.
  Command routing rules from the shell's current key planner (`VimKeyPlanner`) remain: plain/
  Shift/Ctrl/Alt sequences go to Vim; any Cmd chord stays on the app keymap; Esc, Ctrl-[,
  arrows/Home/End/paging are engine keys; Caps Lock remapped to Escape in iPadOS settings.
- Vim wiring replaces the C ABI `kestrel_vim_*` shadow loop with direct `KestrelVim` calls:
  key notation parser, status/which-key/ex-line/output models, incsearch, history, effects
  (`:w`, `:q`, `:e`, `:bd`, `gf`/`gF`, fold actions) executed by shell/editor. `clipboard=
  unnamedplus` bridges registers to `UIPasteboard`; interior NULs stay intact (length-prefixed
  Swift strings).
- On-screen keyboard: `UIKeyInput` insertion/deletion, software keyboard observing; no
  `UITextView`/TextKit anywhere; `UITextInput`'s `firstRect`/`caretRect` use layout geometry
  for candidate bar/IME placement.

### 6.4 Touch, Pencil, pointer

Keep the existing pure planners and behavior, now driving `EditorState` directly (no shadow
text): tap caret, double-tap word, triple-tap line, loupe tap-hold-drag, selection handles
(draggable + VoiceOver adjustable), two-finger pan scroll with momentum, two-finger taps
undo/redo, three-finger taps/swipes, pinch-to-paste/font size, Pencil hover caret preview,
Scribble suppressed, pointer I-beam/click/double/triple/shift-click/drag/option-drag column
selection, 120 Hz momentum scrolling, right-click context menu/edit menu. Planners
(`TouchSelectionPlanner`, `PointerSelectionPlanner`, `MomentumScroller`,
`FontPinchPlanner`, `SmoothScroll`) stay pure and unit-tested; the view glue is UIKit only.
Large-file feature degradation (`Editor/LargeFile/` policy + memory watchdog) must consult
`LoadMetadata`/`LargeFileMode` from the Swift buffer.

### 6.5 Accessibility

Preserve `MetalEditorView` as one accessibility element implementing
`UIAccessibilityReadingContent`: line-by-line reading, "Blank line", diagnostics spoken as
suffix, viewport page content, Diagnostics/Symbols rotors, custom actions, keyboard jumps to
next/prev problem/declaration, announcements through the announcer, Dynamic Type for editor
font and chrome (reflow), Increase Contrast themes, Reduce Motion disables momentum. Source
line content and line counts come from `TextRope`/display rows without building full strings
where possible. Port and keep `AccessibilityTests`.

### 6.6 Metal fallback and simulator

If `MTLCreateSystemDefaultDevice()`/pipeline creation fails, keep a plain `UITextView`/UIKit
fallback view (current shell falls back to `TextEditor`/TextKit); simulator renders must work
for tests/XCUITests. Renderer tests use a small offscreen/readback path and must be updated to
the new direct frame path; keep `DisplayListCodecTests` for KDL1.

### 6.7 App shell: UIKit, scenes, startup

- **UIKit-first (D4 resolved: full UIKit for chrome).** The editor window/scene is a UIKit
  `UIWindowScene` host (UIViewController hierarchy) with the Metal editor view, sidebar,
  toolbar, inspector, panels. Migrate the existing SwiftUI chrome (`EditorWindowView`,
  toolbar, sidebar, inspector, find bar, run panel, source-control panel, remote panels,
  palette, status bar) to UIKit; only static low-frequency screens (About/advanced settings
  if kept) may remain SwiftUI — never the editor/render/input path or per-keystroke state.
- Preserve scenes/multitasking: multiple windows, Split View/Slide Over adaptive layouts,
  external display independent scene, drag tabs/files between windows, per-scene window state
  restoration (`SceneTypes`, `AdaptiveLayout`, `FileDropPolicy`, `ExternalDisplay`, tests
  `SceneLogicTests`).
- Workspace: security-scoped bookmarks, recents, file browser with new/rename/delete
  (confirmation + validation + no clobber), off-main listings in 250-row windows, directory
  watcher refreshing visible folders, atomic saves, external-change prompt, unsaved-changes
  prompts, crash recovery restore/discard.
- Scratchpad: iCloud container with On My iPad fallback, migration, hot action, App Intents,
  autosave/conflict handling, timestamped new file (preserve current behavior and intents).
- Startup: construct no editor/buffer/syntax until a document opens; first frame before
  deferred work (syntax warm-up, recovery listing, workspace scan, remote status), using
  `Perf/DeferredStartupTasks`/`LaunchProfiler` signposts (Launch, CoreInit→remove, FirstFrame,
  SessionRestore) and `StartupBudgetEvaluator`; warm/cold budgets stay enforced with median of
  5 Releases on device. `MemoryWatchdog` triggers feature degradation and large-file preview
  mode. Defer shader/pipeline creation, recovery listing, task specs, scratchpad resolution,
  Vimrc load, directory watchers, and any full-file read past the first frame.
- **One document authority.** Delete the shadow-edit oracles: `SyntaxHighlighter`'s
  `KestrelEditorHandle`, `EditorFoldController`'s second handle, `CoreFindEngine`'s cached
  handle, `CoreExternalClassifier`'s replay, and `VimBridge`'s standalone handle +
  full-text JSON snapshot/diff loop. The window owns one `EditorState` per open document;
  `EditorWindowModel` keeps only shell metadata (path, origin, degradation, remote saver).
  No `@Binding<String>` full-document round-trip; the Metal view and status chrome read
  small observable fields updated at coalesced/display-link cadence, not a 1,375-line
  `@Published` model re-rendering a 4,029-line view per keystroke.
- **Settings and persistence:** keep the existing persisted keys and behavior during
  migration (`EditorSettings` JSON blob in `kestrel.editorSettings.v1`, font size 11–28,
  theme/font family/smooth scroll; `kestrel.vim.enabled` default ON; vimrc bookmark/mtime;
  recents; scene restoration; scratchpad session). Port the Rust `settings` JSONC/layers/
  schema module for workspace/engine settings; if it replaces the editor-settings blob, add a
  one-time migration that reads the old key and preserves every current value and default.
  The settings UI/tests keep their existing labels/identifiers.
- **Current shell limits to keep or change deliberately:** `SyntaxHighlighter` 512 KiB cap,
  2,000 find-highlight ranges / 100,000 matches, `WorkspaceFileEnumerator` 2,000-file cap,
  5 MB project-search file cap, 8/4/2 MiB large-file tiers and 32 MiB preview-only policy,
  512 KiB preview read, and the `QuickOpenRanker`/`WorkspaceFileEnumerator` ordering. The
  Rust `FinderIndex`/fuzzy DP is the engine-level contract; the shell's Quick Open UA may
  preserve its current ordering as a shell policy while core `finder` tests pass against the
  Rust semantics (do not silently change Command-P order).

## 7. Behavior porting order, tests, and contract details

### 7.1 Port-tests-first workflow

For each module:

1. Read the Rust tests and use CodeGraph/blast-radius to map the behavior and callers.
2. Port the tests to Swift **before** implementation (Swift Testing/XCTest under
   `Packages/KestrelEngine/Tests/<Module>Tests` or `Tests/KestrelTests` for app-facing
   contracts). Tests compile against the Swift API stubs; unimplemented stubs fail explicitly
   (`NotImplemented`/`XCTSkip` only on the rewrite branch, never merged to main as skips).
   Keep test names mapping to the Rust origin in comments so parity is auditable.
3. Implement until the ported suite is green, then benchmark against the Rust baseline.
4. Land the slice on the rewrite branch; merge to main only when the app builds, runs, and all
   active tests on main pass.
5. Never delete a behavior test because porting is hard; flag the gap in the PR/report.

Property/fuzz coverage ported without Rust dependencies: a small Swift property harness
(deterministic SplitMix64 RNG + shrinking) reproduces the `tear-pbt` invariants; all 29
checked-in fuzz seed corpora under `core/fuzz/corpus/**` (53 fuzz targets between them) and
the 599-case `core/tests/vim-corpus/corpus.json` are copied unchanged and replayed as
deterministic Swift tests (the `tear` crate itself is not a runtime dependency). Wire,
parser, regex, JSONC, recovery, Vim and terminal fuzz inputs run as fixture tables plus a
seeded mutation sweep in the test target.

### 7.2 Test inventory (contract to port)

Rust: **2,617** `#[test]` functions across 19 crates (plus property/fuzz/golden fixtures):

| Crate | `#[test]` | Notable fixtures/contracts |
|---|---|---|
| vim | 616 | 599-case `vim-corpus` (`corpus.json`, 268 KB), ideavimrc, easymotion, sneak, surround, folds, CRLF, select mode, replay, property tests |
| capi | 247 | C ABI contract (becomes Swift API tests), header hygiene, AoC journeys, Vim shipped-config parity, remote SSH |
| editor | 240 | undo tree, transactions, dirtiness, folds, frames, find, movement, property tests |
| remote | 228 | daemon stdio, roots, token, FS, PTY, LSP e2e, probe, client |
| git | 183 | real git fixture repos (loose/packed), index, diff, stage, commit, branch/log, transport |
| tasks | 144 | AoC run plan, problem matcher streaming, JUnit XML, Gradle console results, run-on-save |
| syntax | 124 | golden highlight fixtures + all grammars/queries, incremental, fold, indent, brackets, outline, Blood |
| lsp | 108 | client lifecycle, completion/snippets, diagnostics anchors, navigation, registry/launch plans |
| commands | 103 | default keymaps no-conflict, registry, keymap grammar, palette, discoverability |
| search | 93 | fuzzy scoring/ranking, finder recency/updates, project search, replace preview |
| buffer | 89 | rope/index conversions, anchors/bias, load adversarial encodings, large files |
| text | 87 | layout/wrap/width/cache, column mapping, sanitization |
| settings | 84 | JSONC spans/comments, layers/null-clear, validation, schema |
| project | 79 | LocalFs/FakeFs containment/atomic save, recovery store format v3 (reads v1–v3, 64 entries/256 MiB cap, seq counter), scan/ignore |
| theme | 62 | built-ins, theme JSON, contrast audit |
| bench | 53 | budget/gate harness tests |
| terminal | 30 | VT grid state, wrap/reflow, links |
| remote-proto | 25 | golden JSON v1/v2, round-trip property, fuzz corpus |
| render | 10 | KDL1 encode/decode canonical, damage, malformed rejection |

Swift today: **836** unit test functions in `Tests/KestrelTests` (79 VimUITests, 45
TaskRunnerTests, 45 RemoteWorkspaceTests, 37 FoldsTests, 36 TouchSelectionTests, 36
AccessibilityTests, 35 FindReplaceTests, 34 ThemeFontSettingsTests, 32 FileBrowserTests, 31
ScratchpadSidebarTests, 29 SyntaxHighlightTests, 28 PointerSupportTests, 27 EditorPolishTests,
26 SourceControlTests, 26 CoreTaskRunnerTests, 24 LargeFileTests, 23 RenderLogicTests, 22
EditorTextInputTests, 21 RunProblemDisplayTests, 21 RemoteTests, 20 ScratchpadStoreTests, 19
LaunchPerformanceTests, 18 SSHRemoteFrameChannelTests, 17 SceneLogicTests, 16 WorkspaceTests,
14 ScratchpadHotActionTests, 14 ProjectSearchTests, 13 RunConfigTests, 12 UnsavedChangesTests,
9 EditorToolbarPolicyTests, 8 ScratchpadIntentTests, 7 KestrelCoreTests, 7 DisplayListCodecTests,
5 MetalEditorRenderTests) and **3** XCUITests (`KestrelUITests`, strict accessibility audit).

Rules:

- Existing Swift pure-planner tests stay green throughout (they pin shell behavior). Tests
  that call `kestrel_*`/`import KestrelCore` (8 source/test files touch C symbols; 36+ files
  invoke `kestrel_*` across Bridge/Editor/Folds/Perf/Remote/Tasks/Settings/Scenes) are ported
  to the Swift API as their module lands, keeping the same assertions and fixtures. The C ABI
  header/bridge is deleted only after all such tests pass against Swift.
- Golden fixtures copied verbatim: syntax highlight goldens (`core/crates/syntax/tests/fixtures`),
  remote-proto golden JSON, Vim corpus JSON, themes, keymaps, `ideavimrc`, recovery entries,
  KDL1 golden blobs. Byte-exact where the contract is byte-exact (wire JSON ordering keys,
  recovery header, KDL1).
- App-level journeys: `aoc_capi_journey`, `aoc_day15_walkthrough`, `aoc_dress_rehearsal`,
  `vim_shipped_config_parity`, `editor_vim_sequence_proptest`, remote daemon stdio/PTY/LSP/FS
  e2e, plus the XCUITest smoke + accessibility audit must pass against the Swift engine.

### 7.3 Behaviors most likely to be lost (explicit checklists)

- **Encoding/load**: BOM/UTF-16/UTF-32 detection order, invalid-byte replacement counts,
  low-confidence UTF-16 flag, binary detection (NUL rule, UTF-16 exempt), CRLF/CR/LF mixed
  counts maintained incrementally across edits, saving in original encoding verbatim, symlink
  save-through, atomic temp+fsync+rename, permissions, read-only refusal.
- **Indices**: scalar vs grapheme vs UTF-16, clamping/snap rules, `Point.col` in UTF-16, line
  breaks only LF/CRLF/CR, folding + wrapping composed display rows, viewport clipping and
  prefix shaping, zero-width/NaN sanitization.
- **Undo/dirty**: branching tree, grouping window/cursor-jump cancellation, selection restore,
  primitive grouping across Vim/typing, undo-to-saved clean via fingerprint, mark-saved race,
  external-change classification.
- **Vim**: shipped `ideavimrc` options/mappings/plugins, key notation and mappings, counts,
  dot-repeat, macros, registers/clipboard routing, search smartcase and `n`/`N` LazyVim rule,
  incsearch, ex range/commands/history/completion, visual/select/block modes, easymotion/sneak
  labels and gestures, commentary/surround, folds (`z` effects), `gf`/`gF` path+line suffix,
  which-key timing, pasted text sync including interior NULs.
- **Syntax**: each language's queries and scope→theme mapping, incremental reparse invariants
  (ERROR fallback, stale drop, cancellation, cache invalidation), viewport-only highlight for
  large files, Blood fallback keywords/spans, fold/indent/bracket/outline edge cases.
- **Search/regex**: Rust dialect subset + `InvalidPattern`, literal fold/case-insensitive
  mapping, zero-length match suppression, window overlap at match boundaries, replace
  expansion, find-all memory windowing, project ignore/binary/glob rules, finder recency/ties.
- **Remote**: exact JSON framing/ordering/capabilities, root confinement/symlink canonicalization,
  token floor and auth-failure distinction, host-key unknown/changed behavior, per-id terminal
  frames, connection-lost synthesis, deadlines, daemon bootstrap/version pairing, PTY batching
  and child kill on EOF/close, LSP UTF-8 chunk holding and URI mapping, FS v2 mutations gated
  on protocol+capability, search streaming/cancel.
- **Tasks/git/terminal/recovery**: problem-matcher chunk-split invariance and every language
  shape, AoC day plan/input resolution, JUnit/Gradle results, git loose+packed delta chains,
  index v2/v3/v4 and worktree status, terminal SGR/cursor/scroll/reflow/link detection, recovery
  format v1–v3 header hash/digest/seq semantics and pruning races, existing recovery files
  restorable.
- **Shell limits and persisted state pinned today**: syntax/fold highlighting refuses files
  over 512 KiB (`SyntaxHighlighter.maximumHighlightBytes`), find highlights cap 2,000 ranges
  and 100,000 matches, `WorkspaceFileEnumerator` caps at 2,000 files, project search skips
  files >5 MB, iCloud scratchpad vs local fallback, `EditorSettings` JSON blob in
  `kestrel.editorSettings.v1` (font size 11–28 clamp, theme, font family, smooth scroll),
  `kestrel.vim.enabled`, `kestrel.vimrc.bookmark/.modified`, `kestrel.recentFiles.v1` /
  `kestrel.recentWorkspaces.v1`, scene restoration keys. The rewrite either preserves these
  or changes them deliberately with migrated tests — never silently.
- **Shell/UX**: touch/pointer gestures, Pencil hover, Scribble suppressed, selection handles,
  accessibility reading/rotors/announcements/Dynamic Type/Increase Contrast/Reduce Motion,
  large-file banner/policy, memory watchdog tiers, multi-scene layouts and external display,
  scratchpad iCloud/local migration and conflicts, autosave, App Intents, quick actions.

## 8. Benchmark plan

**Harness.** New `KestrelEngineBench` executable (release) in the package plus XCTest measure
hooks for CI smoke. On macOS/device: warmup, run N iterations, record wall time via
`ContinuousClock`/`mach_absolute_time`, report mean, p50, p95, p99, min, max and allocations
(`os_proc_available_memory`/`task_info` for footprint where relevant, signpost intervals around
phases). Run the same fixtures and machine for the Rust baseline (`cargo bench -p kestrel-bench`
with `--quick`/record mode) and Swift; keep machine idle and log hardware/OS/Xcode/toolchain.
CI bench gate covers budgets and a >5% regression check on stable frames workloads (adapt
`crates/bench/src/gate.rs` semantics, noise-adjusted, to Swift/Rust comparison during the
rewrite; after Rust removal the Swift baseline becomes the reference).

**Workload matrix (must include every existing budget name plus device-only numbers):**

- Buffer: index conversions (1M each char↔point, byte↔char, UTF-16↔char),
  insert-middle 100k lines, load 100k lines, streaming load 10 MB/100 MB, to-bytes UTF-16 1 MB,
  anchors 10k after 1k edits (single + batch, no edits), undo record/undo/redo/prune/jump,
  multi-cursor 1,000 cursors edit, typing replay 1,000 keystrokes, scroll sweep 100k lines.
- Text: viewport 60 cold/warm/no-cache, column mapping ASCII, hit-test, rewrap 100k lines,
  incremental edit 100k lines (same rows / row delta), movement suites (grapheme/word/line/
  fold up/down 10k/100k docs), fold close/open.
- Editor/frame: type char 1,000 cursors 100k lines, frame encode 60 rows (KDL1) **and** direct
  frame build + vertex assembly + Metal encode (port `MetalEditorRenderTests`' 60-line frame
  best-round median < 8.3 ms budget into the new path); p50/p99 input→present on device via
  `OSSignposter` (touch/key down timestamp → first `present`), scroll frame pacing/dropped
  frames at the primary device's 60 Hz (16.7 ms) and, when ProMotion hardware is available,
  separately at 120 Hz (8.3 ms).
- Syntax: parse/highlight 10k lines; per language parse/highlight 5k lines (Swift, Rust, C,
  C++, Python, TypeScript, TSX, Java, Blood fallback); highlight viewport 50 lines;
  incremental edit 10k lines; cold first frame after language install.
- Search/find: fuzzy 10k/100k paths, top-k 100k (k=10/100), finder query/update 100k,
  project search 50k files (literal/regex/streaming), find-all literal/case-insensitive/regex
  10 MB and 100 MB, replace-all literal 10 MB, log search 10 MB.
- Vim: word forward 100k lines (+count), down 100k, find char 100k, goto last line 100k,
  percent count 100k, full corpus replay; settings parse/layers/schema; theme style 1k scopes,
  load, contrast audit; render encode; remote proto encode/decode frames, SSH known_hosts,
  frame chunk decode, PTY UTF-8 decode/batch 1 MiB; tasks problem parsing/streaming, JUnit/
  Gradle parsing; git diff 100k lines/100 edits, rediff window, status/stage fixtures;
  project scan 100k files/rescan; terminal grid/parser throughput; recovery save/list/restore.
- Memory/startup: resident + peak memory with 10 MB and 100 MB files, per-open-file ratio,
  allocation counts on hot paths; cold/warm launch to editable (Instruments/Points of Interest,
  median of 5 Release device runs); session restore 10 tabs.

**Acceptance:** every existing budget stays at or below its Rust budget; Swift must not
regress >5% on stable frame-path workloads without sign-off. Device report gives p50/p99
input-to-photon, scroll dropped-frame count, startup and memory on the named primary iPad
(Air 4th generation, 60 Hz, decision D3 resolved). 120 Hz ProMotion numbers are reported
separately only if ProMotion hardware is available; until then the 120 Hz claim stays
unverified and the device gate is 60 Hz. Simulator numbers are an upper bound only, never the
gate. A benchmark report PR compares Rust vs Swift with raw numbers and flags any regression
instead of hiding it.

## 9. Delivery slices (PR order)

Work happens on the long-lived integration branch `rewrite/swift-core` (created from main).
Each slice is a PR into the integration branch: tests ported first, implementation, benchmark
numbers, commit+push early/often. A slice (or group) that leaves the app building and running
is merged to `main` as a working slice; `main` never carries broken builds or failing active
tests. Rust stays linked until the final removal PR; temporary coexistence uses direct Swift
calls where available and the old C bridge only for not-yet-ported modules.

1. **S0 — Architecture document** (this PR, docs-only): decisions and contracts.
2. **S1 — Swift package skeleton + test-porting harness + tooling**: `Packages/KestrelEngine`
   targets/stubs, `Packages/KestrelRemoteDaemon` layout, `.swift-format`, fixture/resource
   copies, `KestrelTestSupport` property/fuzz harness, gate/benchmark/license scripts,
   `docs/swift-rewrite-test-ledger.md`, and the first pure test suites (buffer index/anchor/
   load, theme, text width/wrap, settings JSONC, commands/keymaps, search fuzzy,
   remote-proto golden, render KDL1) against stubs. Integration branch only until stubs are
   implemented (or tests compile with explicit failures reported).
3. **S2 — Buffer + text + theme**: full buffer/index/anchor/load/encoding/save + snapshot/
   version; CoreText shaper/layout/wrap; theme. Benchmarks vs Rust. Green ported suites.
4. **S3 — Editor core + frame**: selections/multi-cursor/transactions/undo/movement/dirty/
   find/folds/frame builder + KDL1 parity; ported editor/render/text tests; benchmark frame
   build. No UI cutover yet.
5. **S4 — Native Metal editor surface + UIKit shell host**: replace the Swift display-list
   builder and C-ABI shadow handles in the app with the Swift editor; new Metal pipeline
   (triple buffering, display-refresh display link up to 120 Hz, direct frame, precompiled
   shaders, retained damage, no SwiftUI in surface) and full UIKit window/chrome migration
   (D4); input/IME/key/touch/pointer/accessibility wiring; wire open/edit/save/dirty/undo/
   folds; existing Swift tests migrated. App runs the new editor without syntax/Vim yet.
6. **S5 — Syntax + large-file**: vendored tree-sitter C target and queries, registry,
   incremental parse/highlight, folds/indent/brackets/outline, Blood fallback, large-file
   policy + syntax benchmarks; remove the `KestrelEditorHandle` highlight oracle.
7. **S6 — Vim + commands + settings**: full Vim engine port with 599-case corpus and shipped
   `ideavimrc` parity; direct Vim wiring in the shell; commands/keymaps/palette/discoverability;
   settings store (migrating `EditorSettings` keys/defaults); remove `VimBridge` C ABI.
8. **S7 — Find/replace, regex, search, project**: `KestrelRegex`, in-file find/replace,
   fuzzy/project search/finder, `LocalFs`/watch/scan, recovery store; remove `CoreFindEngine`/
   `CoreRecoveryStore` C bridges; workspace tests green.
9. **S8 — Remote, SSH, daemon, LSP, tasks**: remote-proto Swift (+golden), pure-Swift SSH
   stack (D2), client channels, **macOS-only** Swift `kestrel-remote` daemon (D1), LSP,
   completion/navigation/diagnostics, tasks/problem matcher/test results; remove
   `CoreRemoteWorkspace`/`CoreTaskRunner`/remote C bridges.
10. **S9 — Git + terminal + polish**: pure-Swift git engine with local parity + remote
    fetch/pull/push over Swift SSH/HTTPS (D5 — required before S11), terminal emulator,
    remaining shell integration, scratchpad/scenes/accessibility UI test parity.
11. **S10 — Benchmark report + Swift 6 hardening** (deliverable 4): Rust vs Swift p50/p99,
    frame times, memory, startup, 100k-line file on the iPad Air 4 (60 Hz) + simulator;
    record 120 Hz only on ProMotion hardware if available; flip engine/daemon package targets
    to Swift 6 language mode with strict concurrency and re-run tests/benches (D6).
12. **S11 — Rust removal proposal** (deliverable 5, separate PR, only when 1–4 green and with
    Will's explicit approval): delete `core/`, `Frameworks/KestrelCore.xcframework`, C ABI
    bridge files, build scripts, update `project.yml`, README/CONTRIBUTING/LICENSING;
    regenerate Xcode project; full local gate (units + UI smoke + accessibility audit).

## 10. Risks and mitigations

- **Swift vs Rust hot-path cost** (ARC, bounds checks, string bridging): persistent
  chunk-tree rope with value-type chunks, raw buffers, ASCII fast paths, preallocated pools;
  benchmark every hot module against the Rust baseline before cutover; signpost/Instruments
  evidence; C exception only if a measured target cannot be met.
- **Tree-sitter C integration**: vendored C sources only (MIT), compile with `-O2`/ABI 13–15
  compatible; unit tests assert language load, parse, queries and golden spans; keep the
  `.scm` files byte-identical.
- **Regex dialect divergence**: custom linear-time engine + full Rust pattern tests; reject
  unsupported constructs as `InvalidPattern`; fuzz corpus replay. Starting slice uses literal
  fast paths; regex needed by find/search/tasks must be finished before removing Rust.
- **SSH from scratch**: highest security risk; D2 resolved as pure Swift CryptoKit/Security
  (no libssh2). Mitigations: narrow algorithm suite, host-key verification, known_hosts,
  key auth from Keychain, no plaintext fallback, interop tests against OpenSSH/fake server
  and pinned protocol vectors, explicit failure surfacing.
- **macOS daemon build**: Swift executable for macOS only (D1 resolved: no Linux target, no
  cross-platform PTY/inotify pipeline). Protocol golden tests and stdio daemon integration
  tests are the gate; keep the daemon separate from the app target so the iOS build never
  depends on host code.
- **Git completeness**: pure Swift scope is large (packfiles, delta, index, transport). The
  existing Swift shell mirror de-risks object store/index/diff; complete in S9; keep current
  disabled push/pull behavior honest until implemented.
- **Large file / memory**: mmap zero-copy chunks, streaming decode, no whole-text copies in
  frame/find/search, memory watchdog tiers, tests with 10 MB/100 MB fixtures and jetsam
  budgets.
- **Behavior regressions in shell features**: exhaustive test porting, golden fixtures,
  XCUITests/accessibility audit, manual on-device smoke checklists per slice.

## 11. Decisions — all resolved (Will, 2026-12-21)

All architectural choices are settled; the execution thread can build directly to this
document without further sign-off.

- **D1 — Host daemon (`kestrel-remote`) — RESOLVED:** **macOS only, no Linux target.**
  Separate Swift executable target for macOS (host architecture; include x86_64 universal
  only if Intel Macs are still used), keeping protocol v1/v2 wire-compatible, the
  `--stdio`/`--root`/`--require-token` contract and the manual
  `~/.kestrel/bin/kestrel-remote` install path. No Linux pipeline, no Linux PTY/inotify
  stubs.
- **D2 — SSH client — RESOLVED:** **pure Swift over CryptoKit/Security** (X25519 KEX,
  Ed25519/RSA/ECDSA keys, AES-GCM/ChaCha20-Poly1305, SHA-2) with host-key verification
  callbacks and known_hosts. No libssh2. Narrow, well-tested algorithm set; interop tests
  against OpenSSH/the fake server; unchanged-keyed-host is a hard failure; never silently
  falls back to plaintext TCP.
- **D3 — Benchmark device — RESOLVED:** primary device is the **iPad Air (4th generation),
  11-inch class**, a 60 Hz display. Device gating (p50/p99 input→photon, scroll
  dropped-frame count, startup, memory) runs there in Release with the deterministic
  in-repo 100k-line and 100 MB fixtures at the 60 Hz / 16.7 ms budget. 120 Hz ProMotion
  verification is conditional on ProMotion hardware and remains explicitly unverified until
  then; CPU frame-build budgets still target 8.3 ms / 120 Hz.
- **D4 — UIKit scope — RESOLVED:** **full UIKit** for the editor window and all chrome
  (toolbar, sidebar, inspector, find, run, source-control, palette, remote panels, status
  bar). SwiftUI may remain only for static, low-frequency screens such as About/advanced
  settings if useful, never in the editor, render, input, or per-keystroke state path.
  Preserve accessibility identifiers, toolbar tiers, sheets/alerts, and XCUITest journeys.
- **D5 — Git scope/transport — RESOLVED:** **pure Swift only** (licensing excludes
  libgit2). Local parity first (objects/pack+delta, index v2/v3/v4, status, diff/gutter,
  stage/unstage/discard, commit/amend, branch, log, ignore) reusing/extending the shell's
  object-store/index/diff work; fetch/pull/push over the Swift SSH/HTTPS transports is
  completed in S9 and is a **hard gate for the Rust removal PR**. Until then, the panel keeps
  today's honest "unavailable" message rather than faking transport.
- **D6 — Swift language mode/concurrency — RESOLVED:** build with the **Swift 6 compiler**
  but keep **Swift 5 language mode** (`swiftLanguageModes: [.v5]`) across the app and new
  engine/daemon targets during S1–S9, with explicit `@MainActor`/actor boundaries, documented
  ownership rules, and strict-concurrency warnings enabled. Flip the engine/daemon package
  targets to Swift 6 strict mode as a dedicated hardening step in S10 (compiler/test/bench
  gates remain the gate; app target may follow after Rust removal).

## 12. Tooling, workflow, and execution handoff

### 12.1 Verified local toolchain (2026-12-21)

| Tool | State / path | Use |
|---|---|---|
| macOS / Xcode | macOS 27.0.1, Xcode 27.3 (27C47) | iOS 17+ builds, device/simulator |
| Swift | Apple Swift 6.4.4 (`swiftlang-6.4.4.3.6`), target arm64-macOS 27 | package builds/tests |
| XcodeGen | 2.49.1 (`/opt/homebrew/bin/xcodegen`) | regenerate `Kestrel.xcodeproj` from `project.yml` |
| `xcrun simctl` / `xctrace` / `devicectl` | present in Xcode toolchain | simulators, Instruments, device install/launch |
| `xcrun swift-format` | present under toolchain (`xcrun --find swift-format`) | format/lint new package Swift files |
| `shlock` | `/usr/bin/shlock` (`shlock -f <lock> -p $$`) | serialize heavy local gates under `/tmp/kestrel-shell-gate.lock` |
| `gh` | authenticated as WillCraig | PRs, review, merge |
| CodeGraph | CLI 1.6.7 (`/Users/willy/.local/bin/codegraph`), `.codegraph/` index initialized + gitignored | symbol/call-graph/blast-radius exploration |
| `bgrep` | `/opt/homebrew/bin/bgrep` (aliases `grep`) | see shell note below |
| Rust baseline (pre-removal only) | cargo/rustc 1.100.1; targets aarch64-apple-ios, aarch64-apple-ios-sim, x86_64-apple-ios | Rust oracle tests/criterion until S11 |
| Simulator | iOS 27.0 runtime only; iPad Air 4 sim `Keyflow-Rune-iPad-Air-4` (`2EDAB2B7-71E6-4D04-B27B-C3693F2F0D62`, booted), plus other iPad/Air sims | local `xcodebuild test` |
| Disk | ~51 GiB free at plan time | recheck before heavy parallel builds |

Notes:

- **Rust baseline caveat:** the checked-in `Frameworks/KestrelCore.xcframework` currently has
  only the device slice (`ios-arm64`). Before simulator tests, rebuild a simulator slice with
  `KESTREL_CORE_SIM_ONLY=1 scripts/build-core-xcframework.sh` (or the full script). For
  benchmarks, run criterion from `core/` directly; do not depend on the XCFramework cache
  layout. All tree-sitter C sources are available in
  `~/.cargo/registry/src/index.crates.io-*/tree-sitter-*` for vendoring; do not rely on the
  cargo cache at build time after vendoring.
- **Shell search note:** on this machine `grep` is `bgrep`. Do **not** pass `-r` (bgrep's
  `-r` means `--replace`) or `-E` (bgrep's `-E` means `--encoding`); patterns are recursive
  by default on directories, use `-g/--glob` for globs and `-P` for PCRE, or invoke
  `/usr/bin/grep` when GNU semantics are required. Prefer CodeGraph, `read`, and `glob`
  first.
- **No new third-party packages:** no SwiftPM/SwiftNIO/fetch dependencies; the only C code is
  the vendored MIT tree-sitter runtime/grammars plus, if needed, a tiny Darwin C shim in the
  daemon. No Rust in app or daemon targets after S11.

### 12.2 Package and project-generation layout

- `Packages/KestrelEngine/Package.swift` — `swift-tools-version: 6.0`, platforms
  `.iOS(.v17)` and `.macOS(.v14)` (adjust macOS floor if CoreText APIs require), Swift
  language mode `.v5` per D6. Targets: the engine modules in §3 (`KestrelBuffer`,
  `KestrelTheme`, `KestrelText`, `KestrelRender`, `KestrelSyntax`, `KestrelEditor`,
  `KestrelCommands`, `KestrelSettings`, `KestrelSearch`, `KestrelProject`, `KestrelRegex`,
  `KestrelVim`, `KestrelLsp`, `KestrelTasks`, `KestrelGit`, `KestrelTerminal`,
  `KestrelRemoteProto`, `KestrelSSH`, `KestrelRemote`, plus `KestrelTestSupport` test
  target), the vendored Clang target `CTreeSitter`, test targets per module, and the
  `KestrelEngineBench` executable. Export each engine module as its own library product so
  the app and daemon import only what they need.
- `Packages/KestrelRemoteDaemon/Package.swift` — separate macOS-only executable package
  (`platforms: [.macOS(.v14)]`) depending on the engine package's products; product
  `kestrel-remote`. It is never a dependency of the iOS app target.
- Resources: move `core/assets/themes/*.json`, `core/crates/commands/assets/keymaps/*.json`,
  and `core/crates/vim/assets/ideavimrc` into package resources (`.copy`/`.process`, loaded
  through `Bundle.module`) or app resources with the same bytes; OpenMono fonts + OFL stay in
  `Sources/Kestrel/Resources/Fonts/OpenMono` with `UIAppFonts` unchanged.
- C target: vendor tree-sitter runtime 0.25.10 and the eight grammar source trees under
  `Packages/KestrelEngine/Sources/CTreeSitter/` with `include/` headers, a module map, and
  license files; exclude Rust bindings/tests/grammar fixtures from compilation; compile with
  `-O2`; expose only the typed Swift wrapper in `KestrelSyntax`.
- `project.yml`: add the local package (`packages: KestrelEngine: path: Packages/KestrelEngine`),
  link app target to the needed products, link `KestrelTests` to package products if needed,
  add Metal shader sources so they compile into the app's default `MTLLibrary`, keep the
  fixture-copy post-build script, and drop `Frameworks/KestrelCore.xcframework` only in S11.
  Never commit `Kestrel.xcodeproj` or generated `Sources/Kestrel/Info.plist`; run
  `xcodegen generate` after every `project.yml` edit.
- New app-shell code goes under the existing `Sources/Kestrel/` folders; new files are
  picked up by XcodeGen's path source; delete `Sources/Kestrel/Bridge/*` slice by slice.

### 12.3 Build and test commands

```sh
# 1. Regenerate project after project.yml/package changes
xcodegen generate

# 2. Fast inner loop: platform-neutral engine tests on macOS (no simulator)
swift build --package-path Packages/KestrelEngine
swift test  --package-path Packages/KestrelEngine --filter KestrelBufferTests
swift test  --package-path Packages/KestrelEngine --filter AnchorTests

# 3. App build + unit tests on the iPad simulator (pick the Air 4 sim UDID)
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination "platform=iOS Simulator,id=<UDID>" -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests

# 4. XCUITest smoke + strict accessibility audit, serial on an iPad Air sim
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination "platform=iOS Simulator,id=<UDID>" -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelUITests -parallel-testing-enabled NO

# 5. Full local gate under the lock (before every merge + combined main re-gate)
shlock -f /tmp/kestrel-shell-gate.lock -p $$
# gate script (to add in S1) runs: xcodegen, package tests, app build, unit tests, UI tests

# 6. Host daemon (macOS only, after S8)
swift build -c release --package-path Packages/KestrelRemoteDaemon --product kestrel-remote
mkdir -p ~/.kestrel/bin && cp .build/release/kestrel-remote ~/.kestrel/bin/ && chmod 755 ~/.kestrel/bin/kestrel-remote
```

- Use XCTest for both package and app targets (one test model; existing app tests are
  XCTest). No test framework dependency. Ported tests live in
  `Packages/KestrelEngine/Tests/<Module>Tests/` mirroring the Rust source/test layout; each
  test carries a comment with the Rust origin (`core/crates/<crate>/src/<file>.rs:<test>`)
  and asserts the same behavior/fixture.
- `KestrelTestSupport` provides the deterministic property harness (SplitMix64 seed +
  shrinking), fixture loading (`Bundle.module` resources or copied fixtures), a table-driven
  fuzz-corpus replayer, and test clocks. Property/fuzz tests must be bounded and
  deterministic in normal `swift test`; deep fuzzing is an optional local mode, not a merge
  gate.
- Maintain `docs/swift-rewrite-test-ledger.md`: per crate/module, Rust test count and
  source files, Swift ported count/status, golden/fuzz fixture mapping, and any gaps flagged
  for Will. Update it in every slice PR; a module is not done until its ledger row is green.
- Existing Swift test files stay green unchanged until their module lands; then C-ABI tests
  are migrated to the Swift API with the same assertions. XCUITests pin launch arguments
  (`--kestrel-uitest-workspace`, `--kestrel-uitest-reset-state`, `--kestrel-warm-launch`),
  UI fixtures, accessibility identifiers, and screenshots.
- `XCTSkip` is permitted only on the rewrite branch for unimplemented stubs; nothing skipped
  may merge to `main`. A failing ported test is fixed or flagged, never deleted.
- Local gate must run under `shlock` and the combined-main re-gate per `CONTRIBUTING.md`;
  CI remains `workflow_dispatch` until runners are re-enabled, and workflow definitions
  stay updated (remove XCFramework cache/build steps in S11).
- Test artifacts: temporary fixtures/test files under `NSTemporaryDirectory()`; `xcresult`
  bundles are disposable (not committed). Delete `.build/`, `Packages/*/.build/`,
  `DerivedData/`, and `Frameworks/KestrelCore.xcframework` after S11; never commit generated
  Xcode files or build output.

### 12.4 Benchmark, profiling, and device tooling

- **Benchmark harness**: `KestrelEngineBench` (release executable) with `--filter`,
  `--iterations`, `--warmup`, `--json <path>`, deterministic fixture generation (100k-line
  text of Rust/Swift/TypeScript/Java, 10 MB/100 MB logs). Outputs mean/min/p50/p95/p99/max
  ns/iteration and memory/alloc evidence. Timing uses `ContinuousClock`/`mach_absolute_time`;
  allocations/footprint via `task_vm_info.phys_footprint`, `malloc_zone_statistics` and
  `os_proc_available_memory`; per-phase spans via `OSSignposter`.
- **Rust baseline**: run criterion from `core/` (`cargo bench -p kestrel-bench` with
  `--quick` for smoke; frame/workload filters as needed), and use the existing
  `bench-gate` semantics (`core/crates/bench/src/bin/bench-gate.rs`: absolute budgets from
  `core/crates/bench/budgets.toml`, >5% noise-adjusted regression gate on frame-path
  workloads, `--allow-regression <justification>` only with Will's approval). Record raw
  JSON/estimates under `docs/benchmarks/<date>-<slice>.json` or PR artifacts and summarize
  Rust vs Swift in the benchmark report PR (deliverable 4); do not hide regressions or
  loosen budgets.
- **Signposts/Instruments**: subsystem `com.willcraig.kestrel`, categories already in use
  (`Launch`, `EditorRender`, `EditorTouch`, `Vim`, `LargeFile`, `Workspace`, `Memory`).
  Add `InputToPresent` (touch/key-down timestamp → `presentedHandler` for the frame),
  `FrameBuild` (fold/wrap/shape/encode), `VertexEncode`, `ScrollTick`, `SyntaxJob`,
  `ParseJob`, `SearchJob`, `MetalEncode` intervals. Inspect with Xcode Instruments (Time
  Profiler, Points of Interest, Allocations, VM Tracker, Metal System Trace) or
  `xcrun xctrace record --template 'Points of Interest'` / `Time Profiler`; save `.trace`
  outside the repo. Measure in Release with Release-only optimizations enabled.
- **Device (iPad Air 4, 60 Hz)**: install/launch the Release build with Xcode or
  `xcrun devicectl`; run the 100k-line and 100 MB fixtures. Measure launch to editable as
  median of 5 cold/warm runs on device (launch profiler intervals + Instruments); frame
  pacing/dropped frames via `CADisplayLink` timestamps and presented handlers during
  scripted scroll/edit; p50/p99 input→photon from `InputToPresent` signposts; memory via
  `task_vm_info`/Instruments. Simulator numbers are upper-level diagnostics only. Report
  60 Hz device numbers as the device gate; report 120 Hz only when ProMotion hardware is
  available.
- **Budget gate for Swift**: in S1/S2 add a Swift gate runner with the same semantics
  (absolute per-bench budgets + noise-adjusted >5% regression check on stable frame-path
  benches, with an explicit `--allow-regression` justification path). Until Rust removal,
  compare Swift runs against fresh Rust baselines on the same machine; after removal, the
  Swift baseline becomes the reference. Add a self-test that trips the gate on a slowed
  bench.

### 12.5 CodeGraph, formatting, licensing, and repository conventions

- **CodeGraph**: the project-local index is initialized (`.codegraph/`, gitignored;
  `codegraph.json` excludes build/vendor/assets). Use `codegraph explore "<symbol/question>"`
  (or the MCP `codegraph_codegraph_explore` tool in OpenCode) for architecture/call
  paths/dependents before reading or editing; `codegraph node`, `callers`, `callees`,
  `impact` for focused questions; run `codegraph sync` after substantial edits. Verify
  answers against source — CodeGraph misses some C ABI/FFI, trait/macro, and dynamic-dispatch
  edges. Use `swift package` / repo `glob`/`read` for files it does not index.
- **Formatting/linting**: `xcrun swift-format` is available in the toolchain. Format/lint
  new package sources and changed Swift files with `xcrun swift-format`; add a
  `.swift-format` config in S1 and keep generated/vendored C and existing app files
  un-churned (formatting-only diffs are not graded well and make reviews noisy). Build new
  engine targets warning-clean (`-warnings-as-errors` where practical); do not mass-clean
  legacy shell warnings during the rewrite. No SwiftLint/Homebrew tool dependency.
- **Licensing**: keep `LICENSING.md` current; every vendored tree-sitter runtime/grammar
  source keeps its MIT header/license file and is listed in §7/§13; add
  `scripts/check-vendored-licenses.sh` in S1 to fail if a vendored file lacks provenance or
  if a non-permissive dependency appears. Assets (themes/keymaps/ideavimrc/OpenMono OFL)
  stay byte-identical. Never copy Zed code/queries/tests.
- **Git/issue/PR/hygiene**: integration branch `rewrite/swift-core` (created from `main` at
  S1); each slice is a focused PR into it (or a working slice PR to `main` once green),
  `Closes #N` when an issue exists. Commit and push early/often (WIP commits welcome);
  keep worktrees clean and pushed; do not leave uncommitted work; delete branches after
  merge; never commit Xcode projects, `Info.plist`, build artifacts, or secrets; lock heavy
  local gates; check free disk (<20 GiB free → no parallel heavy builds). **Nobody settles,
  archives, snoozes, or hides T3 threads except Will himself** — not on completion, not after
  a report, not as cleanup, not as coordinator; finished threads stay visible. Every report
  ends with the hygiene line: branch | commit | pushed | PR | worktree path + safe-to-remove.
- **Execution thread start (S1)**: read this document; confirm clean `main` and
  `rewrite/swift-core`; create/refresh the package skeleton under `Packages/KestrelEngine`
  (targets stubs with `NotImplemented` errors), `KestrelTestSupport`, fixture/resource
  copies, `.swift-format`, gate/benchmark/license scripts, `docs/swift-rewrite-test-ledger.md`;
  port the first pure test suites (buffer index/anchor/load, theme, text width/wrap,
  settings JSONC, commands/keymaps, search fuzzy, remote-proto golden, render KDL1) against
  stubs; commit and push; run `xcodegen generate` and verify the existing app still builds
  and existing tests stay green on main-compatible paths. Then proceed S2→S9 module slices
  with the tests-first workflow in §7.1.

### 12.6 CI and orchestration

- `.github/workflows/ci.yml` is manual (`workflow_dispatch`) and must be updated as the
  build changes: remove XCFramework restore/build/cache steps and Rust targets once S11
  removes Rust; add `swift test`/package tests to the workflow where the runner supports it;
  keep simulator unit + serial UI/accessibility smoke. `core/.github/workflows/*` stay
  reference-only and are deleted from the active tree in S11. Because CI is paused, the
  local gate (§12.3) is authoritative; rerun it on combined `main` after each merge.
- Parallel agents work in separate git worktrees per module; each owns a disjoint path and
  branch, tests first, commits+pushed WIP early. The coordinator resolves cross-module
  conflicts, keeps the architecture doc/ledger updated, and never settles/archives/hides any
  thread (only Will does). Never run two heavy local gates at once (use the lock); check
  disk before builds.
- Security-sensitive slices (SSH, remote protocol, recovery, fs atomic writes) get explicit
  review gates: golden/wire fixtures, adversarial/fuzz inputs, host-key/token tests, and
  failure-path checks before merging.

## 13. References

- `core/ARCHITECTURE.md` — current Rust engine contracts, budgets, C ABI/display-list detail.
- `core/crates/*` — behavioral specification and test suite (2,617 tests; fuzz/fixtures).
- `README.md` — current app behavior, features, known limits, build instructions.
- `project.yml` — XcodeGen project definition (iOS 17, Swift 5 mode, targets/tests).
- `docs/remote-security-design.md` — SSH carrier and token-floor design.
- `core/docs/vim-folds.md`, `core/docs/blood.md`, `core/docs/tear.md`.
- `LICENSING.md` — MIT stance; permissive dependency policy; no Zed code.
- `core/crates/bench/budgets.toml` — 175 benchmark budgets (perf contract).
- `core/crates/bench/src/bin/bench-gate.rs` — reference benchmark-gate semantics.
