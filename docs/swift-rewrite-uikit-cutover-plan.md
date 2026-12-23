# S4-P — UIKit shell cutover map (implementation-ready research)

Status: **research / dispatch map only** (no production code changed).

Worktree base: `710618d` (`main`, merged PR #144).

Target integration branch: `rewrite/swift-core-next` (currently `f5e9135`). PR #147 native oracle
migration, PR #145 direct-frame renderer (head `60c7935`), PR #149 CoreText frame source (head
`ffa44f6`), PR #146 smart-HTTP Git fetch (head `6de9076`), PR #150 U0-DocState baseline/IME seams
(head `a5824a4`), PR #151 layout/hit-test facade (head `1530bf4`), PR #152 frame overlay/theme/
damage seam (head `5cf2426`), PR #153 per-face glyph identity seam (head `ad91b65`), PR #154
direct renderer/atlas per-face adoption (head `5a08e29`), PR #155 document-state hardening (head
`cb474af`), PR #156 U1a NativeEditorDocument foundation (head `4617242`), PR #157 U1b1
NativeEditorDocument hardening (head `dd27a015`), PR #158 U1b2 EditorWindowModel authority
adoption (head `e0a52ec`), PR #159 S9 local Git remote transport (head `92d84f6`), PR #160 U1c1
live `MetalEditorView` document attachment (head `7b475ee`), PR #161 S9b smart-HTTP
push/pull/auth (head `9f5a5f5`), PR #162 U1c2 live direct CoreText/per-face frame rendering
(head `a68c592`), PR #163 U3 interaction geometry migration (head `f2568e5`), PR #164 S9c
SSH Git transport (head `0181510`), PRs #165-#167 S9d-f FETCH_HEAD/remote-HEAD/reflog parity,
streaming HTTP limits and quarantine/cancellation hardening, and PR #168 U1d
`CoreExternalClassifier` relocation (head `46f1f54`) are merged. Remaining U0/U1/U2/U3 work is
wrap-aware interaction geometry, emoji/bitmap rasterization and atlas/rasterizer hardening, legacy
edit-damage/syntax-line fallback migration, and deeper Vim/find/syntax-controller migration;
remaining S9 is real-sshd integration, openat/crash-journal hardening, and shell Source Control
wiring. `CoreExternalClassifier` now lives in
`Sources/Kestrel/Editor/Native/CoreExternalClassifier.swift`; the C-ABI bridge file and artifacts
remain untouched pending S11 approval.

Contract: [`swift-rewrite-architecture.md`](swift-rewrite-architecture.md) §4.2, §4.4, §6.1–§6.7,
§7.3, §9, §12; [`swift-rewrite-handoff.md`](swift-rewrite-handoff.md);
[`swift-rewrite-test-ledger.md`](swift-rewrite-test-ledger.md).

This document is the implementation cutover map for **S4’s native Metal editor surface and UIKit
shell host**. It is written so the coordinator can dispatch implementation PRs without re-surveying
the shell. Paths/symbols below are from worktree base `710618d` and line numbers are approximate
anchors; side notes call out #147/#145/#146/#149 integration state. Proposed filenames are marked
*new* when absent from base; merged PR #145 already adds the renderer files listed in §1.4/§2.5.

Hard guardrails for implementation (from the current brief and architecture):

- Do **not** edit generated `Kestrel.xcodeproj` or `Sources/Kestrel/Info.plist`; `project.yml` changes
  and `xcodegen generate` belong to the coordinator/integration step.
- Do **not** delete `core/`, `Frameworks/KestrelCore.xcframework`,
  `Sources/Kestrel/Bridge/KestrelEditorHandle.swift`, or any Rust/C ABI artifact. S11 needs Will’s
  explicit approval. Oracle tests were already migrated to Swift APIs in merged PR #147; do not
  redo that migration, preserve the pinned assertions/recorded native differences, and leave file
  deletion/dependency removal for S11.
- No new third-party runtime dependencies, no Zed/GPL code, no spawned git/ssh processes on iOS.
- Do not change existing test assertions to make an implementation pass. Port tests to the new API
  with the **same behavioral assertions** first; flag every genuine behavior change for Will.
- Preserve every existing accessibility identifier/label/hint, persisted key/blob/on-disk format,
  fixture, launch argument, alert/sheet wording, and keyboard chord listed in §4.

---

## 1. Current shell inventory (exact symbols and files)

### 1.1 App, scenes, adaptive layout, startup

| Area | Current implementation | Notes for cutover |
|---|---|---|
| App entry | `Sources/Kestrel/KestrelApp.swift` — `@main struct KestrelApp: App` (SwiftUI), `@UIApplicationDelegateAdaptor(KestrelAppDelegate.self)`, `WindowGroup("Editor", id: SceneID.editor.rawValue, for: FileReference.self)` | Must become a UIKit `UIApplicationDelegate` + `UIWindowSceneDelegate` host. Keep launch-profiler start / `DeferredStartupTasks.runWhenFirstFrameReady()` / `LaunchBaseline.record` ordering. |
| Root view | `Sources/Kestrel/ContentView.swift` — `ContentView(initialFile:)` → `EditorWindowView(initialFile:)` | Removed when the UIKit window host lands. |
| App delegate | `Sources/Kestrel/Scenes/ExternalDisplay.swift` — **existing** `KestrelAppDelegate` handles shortcut items (`ScratchpadQuickActionCenter.rememberForLaunch`), returns `ExternalDisplaySceneDelegate` configuration for `UIWindowSceneSessionRoleExternalDisplayNonInteractive`, and currently falls through to SwiftUI for main windows. | There is already a `KestrelAppDelegate`; do **not** declare a second same-named class. Move/merge this existing class as the single UIKit lifecycle owner (e.g. relocate it into `KestrelApp.swift`/app entry file as part of U5) while preserving shortcut handling, `configurationForConnecting`, and external-display config name `"External Display"`. |
| Scene constants | `Sources/Kestrel/Scenes/SceneTypes.swift` — `SceneID.editor = "editor"`, `SceneManifestInfo` (`supportsMultipleScenes`, `supportsMultipleSceneSessions`, `externalDisplayConfigurationName`, `externalDisplayRolePlistKey`), `FileReference` (`Codable`, `Hashable`, `Transferable`; `UTType.data` Codable representation; `transferRepresentation`) | Keep raw values in sync with `project.yml` / generated Info.plist; `SceneLogicTests` asserts the Info.plist keys. Preserve `FileReference` JSON shape for drag/drop and window handoff. |
| Adaptive layout | `Sources/Kestrel/Scenes/AdaptiveLayout.swift` — `AdaptiveLayoutMode` (`slideOver`, `compact`, `regular`, `externalLarge`), `AdaptiveLayoutContext`, `AdaptiveLayout.resolve`, constants `slideOverMaximumWidth = 420`, `compactMaximumWidth = 700`, `externalLargeMinimumWidth = 1600`, `showsSidebarByDefault`, `showsInspectorByDefault`, `sidebarWidth` 300/360, `inspectorWidth` 300/360. | Pure policy stays. UIKit host derives mode from container width, horizontal size class, and external-display flag, notifies layout on size/trait changes. |
| Toolbar policy | `Sources/Kestrel/Scenes/EditorToolbarPolicy.swift` — `EditorToolbarAction` (`save`, `openScratchpad`, `openFolder`, `newWindow`, `openInNewWindow`, `runMenu`, `findMenu`, `commandPalette`, `goToFile`, `settings`, `inspector`), `alwaysVisibleActions`, `overflowActions` | Preserve exact tiers/ordering/partition rules and tests. |
| Drop policy | `Sources/Kestrel/Scenes/FileDropPolicy.swift` — `FileDropAction`, `FileDropPolicy.action(for:isDropInsideTabBar:)`, `shouldOpenNewWindow`, `fileReference(fromDraggedText:)`, `fileReference(fromDraggedData:)` | UIKit drag/drop must use the same policy and `FileReference` JSON/plain-path fallback. |
| External display | `Sources/Kestrel/Scenes/ExternalDisplay.swift` — `ExternalDisplaySceneDelegate` owns its own `EditorWindowModel`, restores from `EditorWindowModel.persistenceKey(scenePersistentIdentifier:) + ".externalDisplay"` and `connectionOptions.userActivities`, presents `UIHostingController(rootView: ExternalDisplayView(...))`; `ExternalDisplayView` is a SwiftUI read-only list/text view. | Migrate to UIKit controller; keep independent scene/model, key suffix, user activity type/key, screen-size label, Increase Contrast colours, labels (`"Files on external display"`, `"<file> on external display"`). |
| Window state | `EditorWindowModel` (`Sources/Kestrel/Scenes/EditorWindowModel.swift`) — `EditorDocument`, `EditorSceneRestorationState` (Codable, sorted-keys JSON), `userActivityType = "com.willcraig.kestrel.editorScene"`, `userActivityRestorationKey = "restorationState"`, `persistenceKey(scenePersistentIdentifier:)`, `restorationState`, `saveRestoration`, `loadRestoration`, `makeUserActivity`, `restorationState(from:)`. **Current split:** main SwiftUI `EditorWindowView` persists only `@SceneStorage("kestrel.editor.restoration") sceneRestorationJSON`; only `ExternalDisplaySceneDelegate` writes `kestrel.editorScene.<sceneID>.externalDisplay` and `NSUserActivity`. Main scenes do **not** currently write `kestrel.editorScene.<sceneID>` defaults. `@AppStorage("kestrel.run.remoteFolder")`, `@AppStorage("kestrel.run.hostID")`. | Keep restoration JSON fields/keys/sorted-key encoding and per-scene defaults keys. Plan a write-through migration in the last SwiftUI release (or get explicit product approval for one-time loss); see §7.5 and U5. |
| Startup/perf | `Sources/Kestrel/Perf/LaunchProfiler.swift` (`Launch`, `CoreInit`, `FirstFrame`, `SessionRestore`, `markFirstFrame`, `withInterval`, `whenFirstFrameReady`), `DeferredStartupTasks.swift` (priority queue, `runDeferredTasks`), `StartupBudget.swift` (`StartupBudgetEvaluator`, `LaunchBaseline` at `kestrel.launchBaseline.v1`), `MemoryWatchdog.swift`, `LargeFilePolicy.swift` (`LargeFileAssessor`, `LargeFileMode`, `LargeFileLimits`), `LargeFileLoader.swift`, `LargeFileBannerView.swift`. | Keep budgets/signposts/lazy-first-frame rules from §6.7; don’t eagerly create editors/syntax/shader pipelines before first frame. |

### 1.2 Window model and current document authority (what must collapse)

`Sources/Kestrel/Scenes/EditorWindowModel.swift` (1,375 lines):

- `EditorDocument` is a **value struct** holding `path`, `text: String`, `savedText: String?`, derived
  `isDirty` (`savedText != text`), `origin: DocumentOrigin` (`.local` / `.remote(hostID:hostName:)`),
  `fileBytes`, `degradation`, `largeFileAssessment`, `holdsFullText`, `diskFingerprint`, `reference`,
  `displayName`, `isPreviewOnly` (`degradation == .previewOnly && !holdsFullText`), `isRemote`.
- `EditorWindowModel` is an `ObservableObject` with `@Published documents: [EditorDocument]`,
  `selectedFileID`, `sidebarVisible`, `cursorLine`, `cursorColumn`, `previousFileID`,
  `memoryWatchdog`, `largeFileLimits`, `recentFiles`, `remoteTextSaver`, `recoveryStore`,
  `recoveryDebounce`, `scratchpadRoot`, `autosaveDebounce`, `onAutosaveConflict`,
  `hasUnresolvedICloudConflict`.
- Document lifecycle methods: `open`, `select(path:)`, `selectNextDocument`,
  `selectPreviousDocument`, `selectDocument(atIndex:)`, `closeDocument(forPath:)`,
  `closeSelectedDocument()`, `updateText(_:forPath:)`, `importFile(at:)`,
  `openTextFile(at:)`, `openRemoteTextFile(...)`, `reloadRemoteText(_:forPath:)`,
  `loadDocument(at:)` (large-file assessment + `LargeFileLoader.preview` / strict UTF-8 read +
  `DiskFingerprint`), `applyMemoryPressure(level:availableBytes:)` (sticky previews, trim only clean
  non-selected docs; dirty docs keep full text), `saveDocument(forPath:forceOverwrite:)` (local
  absolute only; Scratchpad coordinated writer; disk fingerprint conflict refusal),
  `saveDocumentAsync(forPath:)` / `saveDocumentAsync(forPath:toRemotePath:)`,
  `hasExternalChange`, `reloadDocumentFromDisk`, `refreshCleanDocumentsFromDisk`,
  `externalChangeVerdict` (currently calls `CoreExternalClassifier.classify` then
  `ExternalChangePlanner`), `externalConflicts`, recovery debounce/schedule/flush/discard
  (`scheduleRecoveryWrite`, `flushRecoveryWrites`, `discardRecovery`), Scratchpad autosave
  (`isInScratchpad`, `hasUnresolvedScratchpadConflict`, `useOtherConflictVersion`,
  `scheduleAutosave`, `flushAutosave`), recovery queries/restore
  (`recoveryEntries`, `pruneObsoleteRecoveryEntries`, `restoreRecoveredEntry`),
  `saveAllLocalDocuments`, `dirtyDocuments(under:)`, `documents(atOrUnder:)`,
  `renameDocument(from:to:)`, `renameDocumentsUnder(_:to:)`, `closeDocuments(atOrUnder:)`,
  `restorationState(layoutMode:)`, `apply(_:)`.
- `SampleProject` (three starter documents: `advent-of-code/day-01/{solution.py,input.txt,notes.md}`)
  creates every new window’s default tabs; tests rely on the 3-document default.

**Current duplicate/shadow authorities that violate §6.7’s one-document-authority rule:**

1. `EditorWindowModel.documents[i].text/savedText` is a stored `String` baseline copy; every edit
   passes through `updateText` (`EditorWindowModel.swift:395`). Saves, external-change checks,
   recovery payloads, autosave checks, and scene restoration serialize that copy.
2. `MetalEditorView` (`Sources/Kestrel/Editor/Render/MetalEditorView.swift:39`) owns another
   `public var text: String` (`:44-76`), `caretCharIndex`, `selectionAnchor`, `columnSelectionRanges`,
   local `Snapshot`/`UndoManager` undo registration (`:1122-1193`), and reports changes via
   `onTextChange` → `MetalEditorRepresentable.Coordinator` (`:141-297`) → SwiftUI `Binding` →
   `model.updateText` (`EditorWindowView.swift:1541-1584`).
3. `MetalEditorView.foldController = EditorFoldController()` (`:217`, type at
   `Sources/Kestrel/Editor/Folds/EditorFoldController.swift:18`) owns a **second**
   `KestrelEditor.Editor` plus its own fold parser / `FoldDisplayMap`.
4. `MetalEditorView.syntaxHighlighter = SyntaxHighlighter()` (`:293`, type at
   `Sources/Kestrel/Editor/Render/SyntaxHighlighting.swift:248`) keeps its own parsed
   parser/tree/source text cache. It already calls `KestrelSyntax`/`KestrelTheme`, not the C ABI,
   but is a per-view text copy.
5. `MetalEditorView.vimController` (`VimController.swift:11`) wraps `VimBridge`
   (`VimBridge.swift:18`) which owns a standalone `KestrelVim.VimState` text copy; shell syncs full
   text and applies `VimTextDiff` (`MetalEditorView+Vim.swift:585+`, `applyVimSnapshot`).
6. `FindReplaceViewModel` (`Sources/Kestrel/Search/FindReplaceViewModel.swift`) stores query/options
   and calls `CoreFindEngine` (`Sources/Kestrel/Bridge/CoreFindEngine.swift:27`), which constructs a
   fresh `KestrelBuffer.Buffer(text:)` per search/replace and returns Swift `Character` ranges via
   `UTF16OffsetMap`. `EditorWindowView` mirrors `caretCharIndex` and refreshes on every
   `model.selectedDocument?.text` change (`onChange` at `EditorWindowView.swift:515-523`).
7. `EditorWindowView` also holds `private let core = KestrelCore()` (`:222`, wrapper at
   `Sources/Kestrel/Bridge/KestrelCore.swift:14`) only for the inspector’s `Core` version row
   (`EditorWindowView.swift:1655`), not as authority. `KestrelCore` lazily creates a
   `KestrelBuffer.Buffer`; `LaunchPerformanceTests.testKestrelCoreBufferIsCreatedOnFirstUseNotAtInit`
   pins that laziness.
8. `EditorWindowModel.externalChangeVerdict` calls `CoreExternalClassifier.classify`
   (`Bridge/KestrelEditorHandle.swift:657`, Swift implementation over `KestrelEditor.Editor`) and
   falls back to `ExternalChangePlanner`. `CoreExternalClassifier` still lives in
   `Bridge/KestrelEditorHandle.swift` with a **production caller** (`EditorWindowModel.swift:765`);
   relocate it (e.g. into the native document/editor file) before retiring that bridge file. Unlike
   the pre-#147 state, the four app test files no longer reference `KestrelEditorHandle` (see §1.6).
   **Resolved in #168:** production documents call `NativeEditorDocument.checkExternalChange`, and
   the parity oracle now lives in `Editor/Native/CoreExternalClassifier.swift`.

**Target:** one `NativeEditorDocument` per open document owns exactly one
`KestrelEditor.Editor` (the ported `EditorState` of architecture §4.3; in this repository the Swift
type is `KestrelEditor.Editor` in `Packages/KestrelEngine/Sources/KestrelEditor/Editor.swift`).
`EditorWindowModel` keeps only shell metadata/registry/session policy. No second stored `text`
authority is allowed in the window model, editor view, syntax/fold/Vim controllers, or SwiftUI
bindings.

### 1.3 Editor surface today (SwiftUI hosted UIKit view)

- `Sources/Kestrel/Editor/Render/MetalEditorRepresentable.swift` — `MetalEditorViewRef` weak box,
  `MetalEditorRepresentable: UIViewRepresentable` (`text: Binding<String>`, `onEdit`, `vimUI`,
  `vimFilename`, `highlightFilename`, `vimWorkspaceRoot`, `onVimEffects`, `viewRef`,
  `pendingReveal`, `findHighlights`, `problemUnderlines`, `problemDiagnostics`, `pendingFindReplace`,
  `onFindKeyCommand`, `fontSize`, `fontFamily`, `onPinchFontSize`, `onFontKeyCommand`,
  `onRunPanelKeyCommand`, `theme`, `themeIsExplicit`, `smoothScrollingEnabled`), `Coordinator`
  (tracks one-shot tokens, applies vimrc requests), `MetalEditorAvailability.isAvailable`.
- `Sources/Kestrel/Editor/Render/MetalEditorView.swift` (1,640 lines) — `UIView`, `layerClass =
  CAMetalLayer`, stored `text`, caret/selection/column ranges, diagnostics/underlines/symbols,
  find highlights, Vim state (`vimEnabled`, `vimFilename`, `highlightFilename`,
  `vimWorkspaceRoot`, `vimController`, `foldController`, `syntaxHighlighter`, yank flash,
  easymotion labels, caret shape/mode, poll timer), `theme`, `preferredPointSize`,
  `preferredFontFamily`, `currentEditorPointSize`, `onPinchFontSize`, `onFontKeyCommand`,
  `onRunPanelKeyCommand`, `smoothScrollingEnabled`, `builder`, `accessibilityValue` override,
  `layoutSubviews` (sets layer `drawableSize`, `framebufferOnly = false`, `pixelFormat =
  .bgra8Unorm`), `didMoveToWindow` (creates `CADisplayLink` with preferred range 30–120 / preferred
  120 on `.common`), `displayLinkFired` (caret blink ~0.53 s, momentum/smooth-scroll, fold poll,
  `builder.build` + `DisplayListCodec.encode`, `renderer.renderToDrawable`), `highlightSpans`,
  `requestRedraw`, scroll clamping, `touchesBegan/Moved/Ended/Cancelled`, `pressesBegan`.
- Extensions:
  - `Sources/Kestrel/Editor/Render/MetalEditorTextInput.swift` — `EditorTextPosition`,
    `EditorTextRange`, `EditorSelectionRect`, `UITextInput` implementation; `markedTextRange16`,
    `markedComposition`, `storedInputDelegate`, `cachedUTF16Map`, `MarkedTextState` lifecycle
    (`setMarkedText`, `unmarkText`, `commitMarkedTextIfNeeded`, `cancelMarkedText`,
    `registerCompositionUndo`), delegate notifications, `EditorTextRange`-based helper methods.
  - `Sources/Kestrel/Editor/Input/MetalEditorView+InputTraits.swift` — `UITextInputTraits`: all
    prose features off; keyboard appearance dark.
  - `Sources/Kestrel/Editor/Input/MetalEditorView+KeyCommands.swift` — `handleEditorKeyCommand`,
    paging (`movePage`, `pageLineCount`), word/line deletes.
  - `Sources/Kestrel/Editor/Input/EditorKeyCommands.swift` — data-driven hardware keymap
    (`EditorKeyAction`, `EditorKeyModifiers`, `EditorKeystroke`, `EditorKeyBinding`,
    `EditorKeyCommands.all/rawCount/makeUIKeyCommands/binding(for:)`), includes accessibility jumps,
    find chords, font chords, `cmd-j` run-panel.
  - `Sources/Kestrel/Editor/Input/MarkedTextState.swift` — pure composition machine
    (`charRange`, `replacedText`, `selectedRange16`, `update`, `cancellationEdit`,
    `preCompositionDocument`, `clampedSelection`).
  - `Sources/Kestrel/Editor/Input/UTF16OffsetMap.swift` — current Character↔UTF-16 map built per
    full String; used by view and tests; **replaced in hot path by `KestrelBuffer.Buffer`
    UTF-16 conversions** (see coordinate contract).
  - `Sources/Kestrel/Editor/Touch/TouchSelectionPlanner.swift` — pure hit-testing/word/line/loupe/
    handle/hover/gesture planner; `MetalEditorView+Touch.swift` — gesture recognizers, loupe timer,
    handles, hover, multi-finger gestures, font pinch, Scribble suppression;
    `TouchOverlayViews.swift` — `TouchLoupeView`, `SelectionHandleView`, `PencilHoverPreviewView`.
  - `Sources/Kestrel/Editor/Pointer/PointerSelection.swift`, `MomentumScroller.swift`,
    `MetalEditorView+Pointer.swift` — pointer I-beam/region `kestrel.editorText`, click/multi-click/
    Shift/Option-drag column selection/edit, momentum, context menu.
  - `Sources/Kestrel/Editor/SmoothScroll.swift` — `SmoothScrollPlanner`, `SmoothScrollAnimation`,
    view methods; `Editor/Touch/FontPinchPlanner.swift`.
  - `Sources/Kestrel/Editor/Vim/MetalEditorView+Vim.swift`, `VimController.swift`, `VimBridge.swift`,
    `VimKeyPlanner.swift`, `VimUIState.swift`, `VimViews.swift`, `VimrcStore.swift`, `VimModels.swift`,
    `VimFeedback.swift`, `VimViewport.swift` — routing/rules/snapshots/UI mirror/vimrc.
  - `Sources/Kestrel/Editor/Folds/EditorFoldController.swift`, `FoldDisplayMap.swift` — fold
    authority/display-row map.
  - `Sources/Kestrel/Editor/LargeFile/LargeFilePolicy.swift` (also mirrors `LargeFileMode`,
    `FeaturePolicy`, `HighlightScope`, `LargeFileAssessment`, `LargeFileAssessor`),
    `LargeFileLoader.swift`, `LargeFileBannerView.swift`.
  - `Sources/Kestrel/Accessibility/EditorAccessibilityModels.swift` (`EditorDiagnostic`,
    `EditorSymbol`, `EditorSymbolKind`, `TextSymbolExtractor`), `EditorAccessibilityPlanner.swift`,
    `EditorAccessibilityAnnouncer.swift`, `EditorAccessibilityTheme.swift`,
    `MetalEditorView+Accessibility.swift` (ReadingContent, rotors, actions, jumps, theme,
    Reduce Motion seam).
  - `Sources/Kestrel/Tasks/MetalEditorView+Reveal.swift` — `EditorRevealRequest`,
    `EditorFindReplaceRequest`, `reveal(line:column:selectionRange:)`, `applyFindReplace`.

### 1.4 Renderer/frame path today

- `Sources/Kestrel/Editor/Render/EditorFrameBuilder.swift` (1,183 lines) — CoreText shaping,
  `EditorFontMetrics`, `VimModePalette`, `Theme` (background/foreground/caret/selection/currentLine/
  line numbers/gutter/tokenRemap/vimPalette/diagnostic colours/fold colours), `build(text:
  viewportSize:scrollOffset:caretCharIndex:selection:additionalSelectionRanges:font:metrics:theme:
  caretShape:caretColor:damage:highlightSpans:problemUnderlines:easymotionLabels:precomputedLines:
  foldMap:)`, layout queries (`caretRect`, `gutterWidth`, `textLeftInset`, `contentSize`,
  `visibleLineRange`, `damageRects`, `splitLines`, `expandedLine`, `lineAndDisplayColumn`,
  `lineAndCharacterColumn`, `charIndex(forLine:displayColumn:in:)`, `charIndex(forDisplayRow:
  displayColumn:in:foldMap:)`, `TextLine`), `FoldDisplayMap` support, full-text `String` inputs.
- `Sources/Kestrel/Editor/Render/DisplayListCodec.swift` (523 lines) — `DisplayListPrimitive`
  (`.rect`, `.glyphRun`, `.caret`), `DisplayListFrame`, `DisplayListDamageRect`,
  `DisplayListCodec.encode/decode`, `DisplayListReader` (KDL1 v1 layout; golden tests).
- `Sources/Kestrel/Editor/Render/MetalDisplayListRenderer.swift` (421 lines) —
  `MetalEditorVertex`, `MetalEditorUniforms`, `MetalDisplayListRenderer`: runtime `MTLLibrary`
  from `shaderSource` (`device.makeLibrary(source:)`), one pipeline, nearest sampler, shared
  single `vertexBuffer` (262,144 vertices), retained `backingTexture` (private), `encode(frameBytes:
  into:on:font:scale:clearColor:)`, `renderOffscreen` (waits), `renderToDrawable` (blit + present),
  `scissorRect`, `buildVertices` using KDL1 `DisplayListReader`, `atlas.entry(glyph: CGGlyph(...))`.
- `Sources/Kestrel/Editor/Render/GlyphAtlas.swift` (272 lines) — `GlyphAtlasEntry`,
  `GlyphShelfPacker`, `GlyphRasterizer` (per-glyph `CTFontCreatePathForGlyph` + `CGContext` +
  row reversal), `GlyphAtlas` keyed by `Key { glyph, fontName: String, pointSize, scaleTimes100 }`
  using `CTFontCopyPostScriptName` per lookup, 2048² `r8Unorm` shared texture, reset clears.
- `Packages/KestrelEngine/Sources/KestrelRender` — `DisplayList.swift` (`Primitive`, `DisplayList`),
  `Encode.swift` (`EncodedFrame`, `EncodedPrimitive` rect/glyphRun/caret, `EncodedGlyph`, `DamageRect`,
  `frameFromDisplayList`, `encode/decode`, KDL1 v1).

**Merged PR #145 (S4-R direct-frame renderer, head `60c7935`): independent re-review clean;
853 app simulator tests (1 existing skip) and the device build are green.** Do not dispatch a
duplicate renderer implementation or describe its files as not existing. Actual added files:

- `Sources/Kestrel/Editor/Render/MetalEditorRenderer.swift` (591 lines) —
  `MetalEditorRendererVertex`, `MetalEditorRendererUniforms`, `MetalEditorVertexEncoder`
  (`requiredVertexCapacity(for:)`, `encode(frame:atlas:font:scale:caretWidthPoints:into:capacity:)`),
  `MetalEditorRenderer` (`slotCount = 3`, `initialVertexCapacity = 32_768`, `atlas:
  MetalEditorGlyphAtlas`, `caretWidthPoints`, `init?(device:library:)`,
  `encode(frame:into:on:font:scale:clearColor:)`, `render(frame:to drawable:font:scale:clearColor:)`,
  `render(frame:to layer:font:scale:clearColor:)`, `scissorRect`, `vertexCapacity(forSlot:)`).
  It consumes `KestrelRender.EncodedFrame` directly (no KDL1 on frame path), compiles shaders into
  `default.metallib` via `device.makeDefaultLibrary()`, uses a 3-slot ring with per-slot vertex/
  uniform buffers + semaphores, retained backing texture, and damage/full-redraw handling.
- `Sources/Kestrel/Editor/Render/MetalEditorGlyphAtlas.swift` (170 lines) — `MetalEditorGlyphAtlas`
  with `FontHandle` (`id`, `font: CTFont`, `scale`), `fontHandle(for:scale:)` and
  `entry(glyph:font:)`; keys entries by `(fontID, CGGlyph)` and resolves PostScript name once per
  font/scale handle. Still reuses legacy `GlyphShelfPacker`/`GlyphRasterizer` (one 2048² shared
  atlas reset on full) — replacing path rasterization/reusable `CGBitmapContext`/multi-page LRU is
  follow-up.
- `Sources/Kestrel/Editor/Render/MetalEditorShaders.metal` (58 lines) — compiled vertex `metalEditorVertex`
  and fragment `metalEditorFragment`, one pipeline for solid and atlas-textured quads.
- `Tests/KestrelTests/MetalEditorDirectRendererTests.swift` (**17 tests** at reviewed head
  `60c7935`): vertex order/capacity, atlas parity/cache, scissor parity/out-of-range safety, 3-slot
  ring/growth, full/damage/direct glyph readback, legacy KDL1 pixel parity, engine
  `Editor.frameWithTheme` → `KestrelRender.encode/decode` direct-vs-KDL1 parity, render-pass reuse,
  backpressure frame skip without deadlock, live blit/retained-backing/resize, and blit-failure
  present/ring-slot safety. PR #145 did not modify `MetalEditorView`, `MetalEditorRepresentable`,
  project.yml, or engine package. Its coordinator simulator gate passed all 17 renderer tests and
  853 app tests (1 existing skip), and its device build succeeded. It remains pre-CoreText:
  #149/#153 provide the CoreText glyph-ID/face-identity seam and #154 adopts full-identity
  per-face handles in the direct renderer/atlas, but the live `MetalEditorView` still uses the
  legacy builder (§2.7), and `MetalEditorView` integration remains open (§3 U2).
- `Packages/KestrelEngine/Sources/KestrelEditor/Frame.swift` — `Viewport`, `HighlightSpan`,
  `FrameTheme`, `Editor.frameWithTheme(_:theme:) -> EncodedFrame`, `decodeFrame`, `encodeFrame`,
  `gutterWidth`, display-map queries (`Display.swift`: `FrameInfo`, `FrameRowInfo`, `FrameFoldInfo`,
  `lastFrameInfo`, `displayRowCount(widthPoints:)`, `logicalLineForDisplayRow`, `displayRowForLogicalLine`).
  *Gap:* default frame glyphs still use `MonospaceShaper` scalar glyph IDs unless the CoreText
  path is selected; #152 adds the overlay/theme/damage seam (`EditorFrameOverlay.swift`,
  `EditorFrameDamage.swift`), #153 adds opt-in per-face `GlyphFaceIdentity`/fallback CGGlyph
  emission, and #154 adopts per-face handles in the direct renderer/atlas; live-view wiring and
  layout/overlay adoption remain; see §2.7/§7.

### 1.5 SwiftUI chrome inventory (all must become UIKit; only static/low-frequency optional screens may remain SwiftUI)

| Feature group | Current files / entry points | Observable/state types | Identifiers (preserve) |
|---|---|---|---|
| Window layout/toolbar/tabs/status/inspector | `Scenes/EditorWindowView.swift` (`body`, `sidebar`, `tabBar`, `editorPane`, `editorContent`, `previewPane`, `inspector`, `statusBar`, `tabShortcutButtons`, toolbar helper buttons, `whichKeyPopup`, `TabBarDropDelegate`, `WindowDropDelegate`) | `EditorWindowModel`, `EditorSettingsStore.shared`, `VimUIState`, `SourceControlModel`, `TaskRunViewModel`, `RemoteWorkspaceSession`, `RemoteHostStore`, `RemoteHostKeyPromptCoordinator`, `WorkspaceSession`, `WorkspaceTreeStore`, `DirectoryWatcher`, etc. | `toolbar.save`, `toolbar.openScratchpad`, `toolbar.openFolder`, `toolbar.runMenu`, `toolbar.findMenu`, `toolbar.commandPalette`, `toolbar.goToFile`, `toolbar.moreMenu`, `sidebar.sourceControl`, `sidebar.remoteHosts`, `sidebar.openRemoteFolder`, `sidebar.newEditorWindow`, `sidebar.remoteSearch`, `editor`, `largeFilePreview`, `largeFileBanner`, `statusBar.problems`; labels in §4.2 |
| Tabs/drop | `tabBar` in `EditorWindowView`; `FileDropPolicy`; `FileReference.transferRepresentation` (`CodableRepresentation(contentType: UTType.data)`) | `model.documents`, `selectedFileID`, `previousFileID` | tab labels `<name> tab`, `<name> tab, unsaved changes`; `accessibilityAddTraits(.isSelected)`; drag out of tab bar opens new window, drop inside selects |
| File browser/sidebar | `Workspace/FileBrowserSidebar.swift` (`FileBrowserLoader`, `WorkspaceTreeStore`, `FileCreationRequest`, `FileNamePromptView`, `ScratchpadPinSection`, `WorkspaceEmptySection`, `RecentWorkspacesSection`, `SidebarSectionHeaderRow`, `WorkspaceTreeSection`, `DirectoryRow`), `Workspace/Workspace.swift` (`WorkspaceSession`, `RecentWorkspacesStore`, `OpenWorkspace`, bookmark resolution/making), `Workspace/WorkspacePicker.swift` (`WorkspaceFolderPicker: UIViewControllerRepresentable` wrapping `UIDocumentPickerViewController`), `Workspace/FileOperations.swift` (`FileOperations`, `AtomicFileWriter`, `DiskFingerprint`, `DirectoryWindowPolicy.pageSize=250`, `UnsavedChangesPolicy`), `Workspace/DirectoryWatcher.swift`, `Workspace/UnsavedChanges.swift` | `@StateObject workspaceSession`, `treeStore`, `directoryWatcher`; callbacks into `EditorWindowView` (`requestOpenFolder`, create/rename/delete, unsaved prompt, workspace switch confirmation) | `sidebar.scratchpad`, `sidebar.scratchpadNew`, `sidebar.workspace.entry`, `file.nameField`, `file.nameSubmit`; labels in §4.2; row windowing 250 / “Show More” |
| Scratchpad/iCloud/Intents | `Scratchpad/ScratchpadStore.swift`, `ScratchpadFiles.swift`, `ScratchpadHotAction.swift` (`ScratchpadQuickActionCenter`, `ScratchpadSessionStore`, `ScratchpadHotAction`, `ScratchpadCommand`, `ScratchpadQuickAction`, `ScratchpadRelationship`), `ScratchpadNewFile.swift` (`ScratchpadNewFileCreator`), `ScratchpadIntents.swift` (`OpenScratchpadIntent`, `NewScratchFileIntent`, `KestrelShortcuts`), `EditorWindowView` Scratchpad methods (`resolveScratchpadRoot`, `openScratchpad`, `newScratchFile`, `handleScratchpadQuickAction`, `captureScratchpadSession`, `restoreScratchpadSessionIfRequested`, `performKeepBoth`, `presentICloudConflictsIfNeeded`, etc.) | `ScratchpadStore.resolve()`, `ScratchpadSessionStore` (`kestrel.scratchpad.session`), `ScratchpadQuickActionCenter.shared`, iCloud metadata monitor/conflict resolver in `ScratchpadFiles.swift` | `sidebar.scratchpad`, `sidebar.scratchpadNew`; quick action types `com.willcraig.kestrel.scratchpad.open` / `.new-file`; labels/local-only banner text |
| Find bar/project search | `Search/FindBarView.swift`, `Search/FindReplaceViewModel.swift`, `Bridge/CoreFindEngine.swift`, `Search/FindReplaceEngine.swift` (Swift mirror fallback), `Search/ProjectSearchPanelView.swift`, `Search/ProjectSearchViewModel.swift`, `Search/ProjectSearch.swift`; `EditorWindowView` find/project methods (`openFindBar`, `closeFindBar`, `refreshFindModel`, `scheduleFindModelRefresh`, `findNextOccurrence`, `findPreviousOccurrence`, `revealFindMatch`, `replaceCurrentFindMatch`, `replaceAllFindMatches`, `applyFindReplaceEdit`, `makeProjectSearchContext`, `jumpToProjectHit`, `applyProjectReplacements`, `handleFindKeyCommand`) | `findModel`, `projectSearchModel`, `showFindBar`, `showProjectSearch`, `findReplaceRequest`, `caretCharIndex` | `findBar`, `findBar.query`, `findBar.status`, `findBar.previous`, `findBar.next`, `findBar.close`, `findBar.replacement`, `findBar.replace`, `findBar.replaceAll`, `projectSearchPanel`, `projectSearch.cancel`, `projectSearch.close`, `projectSearch.query`, `projectSearch.glob`, `projectSearch.run`, `projectSearch.replacement`, `projectSearch.replaceAll`, `projectSearch.results`, `projectSearch.preview`, `projectSearch.footer` |
| Run/tasks/palette | `Tasks/TaskRunner.swift` (`TaskRunViewModel`), `Tasks/RunPanelView.swift` (`RunPanelView`, `TaskPickerView`, `PaletteCommand`, `CommandPaletteView`), `Tasks/CapiExecTransport.swift` (`CapiExecTransport`), `Tasks/TaskRunner.swift` bridge wrapper `Bridge/CoreTaskRunner.swift`, `Bridge/CoreTaskProblems.swift`, `Tasks/ProblemMatcher.swift`, `Tasks/RunConfig.swift`, `Tasks/TaskSpec.swift`, `Tasks/TaskDefaults.swift`, `Tasks/ProblemFileResolver.swift`, `Tasks/RemoteFrameChannel.swift`, `Tasks/RemoteConnectionTester` etc.; `EditorWindowView` run/palette methods (`refreshAvailableTasks`, `runTask`, `currentRunPlan`, `executePlan`, `runDefaultTask`, `rerunLastTask`, `makeExecTransport`, `remoteFrameChannel`, `runProblemMarkers`, `jumpToProblem`, `paletteCommands`) | `taskRunner`, `showRunPanel`, `showTaskPicker`, `showCommandPalette`, `availableTasks`, `availableTasksError`, `revealRequest`; `@AppStorage("kestrel.run.remoteFolder")`, `@AppStorage("kestrel.run.hostID")` | `runPanel`, `runPanel.output`, `runPanel.problems`, `runPanel.cancel`, `runPanel.clear`, `runPanel.close`, `runPanel.problems.traceToggle`, `runPanel.problems.stackFrame`, `runPanel.configureHosts`, `runPanel.hostPicker`, `runPanel.remoteFolder`, `taskPicker`, `commandPalette`, `commandPalette.search`, `search?` (palette command search); see §4.2 labels |
| Source control | `SourceControl/SourceControlModel.swift`, `SourceControlPanel.swift`, `SourceControlDiffView.swift`, `GitTypes.swift`, `LineDiffer.swift`, `GitRepository.swift`, `GitObjectStore.swift`, `GitIndex.swift`, `GitIgnore.swift` | `sourceControl` `@StateObject`; remote sync uses `GitRemoteTransport` (`UnavailableRemoteTransport` until S9); preserve honest unavailable messages | `sourceControl.panel`, `sourceControl.refresh`, `sourceControl.error`, `sourceControl.noWorkspace`, `sourceControl.notARepository`, `sourceControl.conflicts`, `sourceControl.clean`, `sourceControl.branchButton`, `sourceControl.pull`, `sourceControl.push`, `sourceControl.fetch`, `sourceControl.remoteUnavailable`, `sourceControl.commitMessage`, `sourceControl.amendToggle`, `sourceControl.commitButton`, `sourceControl.file.<path>`, `branch.<name>`, `sourceControl.branchPicker`, `diff.view`, `diff.binary` |
| Remote | `Remote/RemoteHostStore.swift`, `RemoteWorkspaceSession.swift`, `RemoteDaemonClient.swift`, `RemoteLspSession.swift`, `RemoteHost.swift`, `RemoteKnownHostsStore.swift`, `RemoteTokenStore.swift`, `SSHIdentity.swift`, `SSHRemoteFrameChannel.swift`, `TCPRemoteFrameChannel.swift`, `Ed25519OpenSSH.swift`, `RemoteConnectionTester.swift`, views `RemoteHostsView.swift`, `AddRemoteHostView.swift`, `RemoteSidebarViews.swift`, `RemoteWorkspacePickerView.swift`, `RemoteSearchAndDiagnosticsViews.swift`, `SSHKeysView.swift`, `RemoteHostKeyPromptCoordinator.swift`; `EditorWindowView` remote methods (`wireRemoteSession`, `openRemoteFileAsync`, `scheduleRemoteLspSync`, `requestCompletions`, `insertCompletion`, `selectedRemoteHostID`, `selectedHost`, `resolvedRemoteRoot`) | `remoteStore` (`deferLoadUntilNeeded: true`), `remoteSession`, `hostKeyPrompts`, `showRemoteHosts`, `showRemotePicker`, `showRemoteSearch`, `showCompletions`, `completionItems`, `lspChangeTask` | all `remote.*` identifiers in `RemoteHostsView`, `AddRemoteHostView`, `RemoteWorkspacePickerView`, `RemoteSearchAndDiagnosticsViews`, `SSHKeysView`, `RemoteHostKeyPromptCoordinator`; sidebar `sidebar.remoteHosts`, `sidebar.openRemoteFolder`, `sidebar.remoteSearch` |
| Quick Open/recents/commands | `Commands/QuickOpen.swift` (`QuickOpenItem`, `QuickOpenRanker`, `WorkspaceFileEnumerator` cap 2,000), `Commands/QuickOpenView.swift`, `Commands/RecentFiles.swift` (`RecentFilesStore` key `kestrel.recentFiles.v1`, max 20), `Commands/CommandRegistry.swift` | `showQuickOpen`, `workspaceFileCache`, `editorSettings` | `quickOpen`, `quickOpen.search`; ranking/order is pinned by `EditorPolishTests` |
| Settings | `Settings/EditorSettings.swift` (`EditorThemeKind`, palettes, `EditorSettings`, `EditorSettingsStore` key `kestrel.editorSettings.v1`), `Settings/EditorSettingsView.swift`, `Settings/EditorFontFamily.swift` | `editorSettings` `@StateObject`; `vimUI`; `showSettings` | `editorSettings`; labels `Editor font size`, `Editor font family`, `Font preview`, `Editor theme`, `Vim mode`, `Smooth scrolling`; clamp 11–28 pt, default nil (Dynamic Type), font size fallback 17 |
| Vim chrome | `Editor/Vim/VimViews.swift` (`VimWhichKeyPopupView`, `VimExLineView`, `VimOutputPanelView`, `VimModeIndicatorView`), `VimUIState`, `VimrcStore` (keys `kestrel.vimrc.bookmark`, `kestrel.vimrc.modified`), `EditorWindowView` Vim methods (`handleVimEffects`, `handleVimCommand`, etc.) | `vimUI`, `metalEditorRef`, `showVimrcPicker`, `vimrcStore` | `Vim mode` label/hint; `Which-Key hints…`, `Command line: …`, `Search match …` labels; ex-line/output/status labels in §4.2 |
| Sheets/alerts/dialogs | `EditorWindowView.swift` sheets/alerts (folder picker, remote picker/search/completions/vimrc importer, task picker, command palette, quick open, settings, close confirmation, workspace switch confirmation, delete confirmation, save conflict, external conflict, iCloud conflict, external diff, recovery, remote hosts, workspace error alert); `UnsavedChangeViews.swift` (`ExternalChangeDiffView`, `RecoveryRestoreView`); `Remote/RemoteHostKeyPromptCoordinator.swift` (`.remoteHostKeyPromptSheet`) | `@State` pending flags/paths in `EditorWindowView` | preserve exact titles/buttons/messages in §4.4; e.g. recovery title `Recover Unsaved Changes`, identifiers `file.nameField`/`file.nameSubmit` |

### 1.6 Existing tests that pin the shell (names/counts at base `710618d`; in-flight deltas noted below)

App unit at base (`Tests/KestrelTests`, 836 tests, 1 existing skip): `AccessibilityTests` (36),
`CoreTaskRunnerTests` (26), `DisplayListCodecTests` (7), `EditorPolishTests` (27),
`EditorTextInputTests` (22), `EditorToolbarPolicyTests` (9), `FileBrowserTests` (32),
`FindReplaceTests` (35), `FoldsTests` (37), `KestrelCoreTests` (7), `LargeFileTests` (24),
`LaunchPerformanceTests` (19), `MetalEditorRenderTests` (5), `PointerSupportTests` (28),
`ProjectSearchTests` (14), `RemoteTests` (21), `RemoteWorkspaceTests` (45), `RenderLogicTests` (23),
`RunConfigTests` (13), `RunProblemDisplayTests` (21), `SSHRemoteFrameChannelTests` (18),
`SceneLogicTests` (17), `ScratchpadHotActionTests` (14), `ScratchpadIntentTests` (8),
`ScratchpadSidebarTests` (31), `ScratchpadStoreTests` (20), `SourceControlTests` (26),
`SyntaxHighlightTests` (29 file methods: 28 in `SyntaxHighlightTests` + 1 in
`SyntaxHighlightRenderTests`), `TaskRunnerTests` (45), `ThemeFontSettingsTests` (34),
`TouchSelectionTests` (36), `UnsavedChangesTests` (12), `VimUITests` (79), `WorkspaceTests` (16).
**Merged PR #145** adds `MetalEditorDirectRendererTests` with **17 app tests** at head `60c7935`
(not in the base 836; merged after independent re-review and simulator gate). **Merged PR #146**
adds **56 engine tests** (`KestrelGitTests` 247 total = 191 existing + 56 new; reviewed-head full
engine gate 1,900 XCTests). **Merged PR #149** adds 21 engine tests and the combined integration gate passes **1,865** full-engine
XCTests (KestrelText 98, KestrelEditor 121).

UI (`UITests/KestrelUITests`, 3 serial tests): `KestrelSmokeTests.testSmokeLaunchOpenEditSavePaletteRunPanelScratchpad`
(also runs strict `app.performAccessibilityAudit` with **no** filtered issue categories on the final
Scratchpad screen), `FoldsUITests.testFoldCloseNavigateOpenAndSearchReveal`,
`ScratchpadJourneyTests.testScratchpadHotActionTypeAutosaveRelaunchReopensScratchFile`.

Package gates at base (reference counts): `swift test --package-path Packages/KestrelEngine` →
1,844 XCTest methods + 599 Vim corpus cases; `swift test --package-path
Packages/KestrelRemoteDaemon` → 4 tests. #146’s reviewed-head full gate is **1,900 XCTests green**
(247 Git tests); #149’s combined gate was 1,865. The combined #146+integration gate on `50a1918`
was 1,921 XCTests; combined gates through #150 on `7678f90` were 1,945 green, through #151 on
`07e06a4` were 1,967 green, through #152 on `6f02efe` were 1,992 green, and through #153 on
`7a8b91d` were 2,006 engine XCTests green (exact-head package trees at `1530bf4`, `5cf2426`, and
`ad91b65` verified). #154’s exact-head app gate on `5a08e29` passed 859 unit tests (1 skip),
35 focused renderer/codec tests, UI 3/3 after one flake rerun, and the device build; merged app
files match tested head at `e208a9f`. #155’s exact-head engine gate on `cb474af` passed **2,015
XCTests** (Editor 206); merged package tree matches tested head at `a12a847`. #156’s exact-head
gates on `4617242` passed engine **2,020 XCTests** (Editor 211), app **875 unit tests** (1 skip,
16 NativeEditorDocument tests), UI 3/3, and the device build; merged files match tested head at
`0f83fc5`. #157’s exact-head gates on `dd27a015` passed engine **2,021 XCTests** (Editor 212),
app **884 unit tests** (1 skip, 25 NativeEditorDocument tests), UI 3/3, and the device build;
merged files match tested head at `f5e9135`. #158’s exact-head gates on `e0a52ec` passed app
**903 unit tests** (1 skip, 17 model-authority + 27 NativeEditorDocument tests), UI 3/3, and the
device build; merged files match tested head at `774ada2`. #159’s exact-head engine gate on
`92d84f6` passed **2,047 XCTests** (KestrelGit 273, 26 local-transport tests); merged files match
tested head at `b146aa7`. #160’s exact-head gates on `7b475ee` passed app **925 unit tests**
(1 skip, 22 MetalEditorDocumentCutoverTests), UI 3/3, and the device build; merged files match
tested head at `7677cd1`. #161’s exact-head engine gate on `9f5a5f5` passed **2,076 XCTests**
(KestrelGit 302); merged files match tested head at `b1a9326`. #162’s exact-head gates on
`a68c592` passed engine **2,080 XCTests** (KestrelEditor 216), app **939 unit tests** (1 skip,
14 live-frame tests), UI 3/3, and the device build; merged files match tested head at `1634949`.
#163’s exact-head gates on `f2568e5` passed app **959 unit tests** (1 skip, 19 geometry-adapter +
28 NativeEditorDocument tests), UI 3/3, and the device build; merged files match tested head at
`23de6a5`. #164’s exact-head engine gate on `0181510` passed **2,099 XCTests** (KestrelGit 321,
19 SSHRemoteTransportTests); merged files match tested head at `735e8c2`.

**C-ABI oracle migration is already complete (PR #147, merged into `rewrite/swift-core-next` at
`6522db2`).** `FindReplaceTests`, `KestrelCoreTests`, `SyntaxHighlightTests`, and
`UnsavedChangesTests` were migrated to native `KestrelEditor`/`KestrelBuffer`/`KestrelSyntax` APIs;
none reference `KestrelEditorHandle` anymore. The corrected focused simulator test count for those
four migrated suites is **82 tests** = FindReplaceTests 35 + KestrelCoreTests 7 +
SyntaxHighlightTests class 28 + UnsavedChangesTests 12 (the file also contains the separate
`SyntaxHighlightRenderTests` class’s 1 test, making 83 file methods if the whole file/target is
counted; the focused four-class count is 82). Intentional native differences pinned by #147:
- `Language.blood` is accepted by native `SyntaxHighlighter` (lexical Blood fallback), whereas the
  old `kestrel_editor_set_language` ABI rejected `"blood"`; `"blood"` now produces fallback spans.
- Unknown bare designators such as `"json"` are stateless in the native `SyntaxHighlighter`: they
  resolve to no grammar and paint plain text (and installing that designator clears prior colours),
  whereas the old stateful `KestrelEditorHandle.setLanguage("json")` returned false and preserved
  previously installed highlights.
- Native `Editor.setHighlights` takes scalar-range `HighlightSpan`s rather than the old C-ABI
  byte-span array; the migrated tests pin the native behavior with the same expected glyph
  counts/colors.
`CoreExternalClassifier` remains in `Sources/Kestrel/Bridge/KestrelEditorHandle.swift` and still has
a production caller (`EditorWindowModel.externalChangeVerdict`), so it must be relocated before that
file can be retired; S11 deletion remains separately approval-gated.

---

## 2. Target authority and minimal interfaces

### 2.1 Ownership diagram

```text
UIKit window host (EditorWindowSceneDelegate / EditorWindowViewController)
  ├─ EditorWindowModel (shell metadata/registry/session policy, no text storage)
  │    └─ [NativeEditorDocument]  one per open document, main-actor owned
  │         └─ KestrelEditor.Editor  ONE authority for text/selections/undo/folds/dirty/highlights
  │         └─ syntax job coordinator (KestrelSyntax IncrementalSession)
  │         └─ save/recovery/encoding adapter (KestrelBuffer + LocalFs/RecoveryStore)
  ├─ MetalEditorView (UIView, document-backed, no stored document string)
  │    ├─ UITextInput / UIKeyInput / UITextInputTraits / accessibility
  │    ├─ MetalEditorView+Touch / +Pointer / +KeyCommands / +Accessibility
  │    └─ MetalEditorRenderer (renderer workstream; GPU only, EncodedFrame in)
  ├─ UIKit chrome controllers (tabs, toolbar, sidebar, inspector, find, search, run,
  │    source-control, remote, palette, settings, status, alerts/sheets)
  ├─ WorkspaceSession / WorkspaceTreeStore / RemoteWorkspaceSession / TaskRunViewModel /
  │    SourceControlModel / FindReplaceViewModel / ProjectSearchViewModel / EditorSettingsStore
  └─ LaunchProfiler / DeferredStartupTasks / MemoryWatchdog / StartupBudget
```

### 2.2 Coordinate contract (must be explicit in every API; migration hazard)

Architecture §4.2 defines the engine’s “char” as a **Unicode scalar value**
(`KestrelBuffer.Buffer.lenChars`, `Selection`, `EditorCommand`, `FindMatch`, `KestrelVim` scalar
offsets). It explicitly says grapheme clusters are not `Character` counts; grapheme boundaries are
for cursor movement, word/line commands and touch hit-testing. **The current shell uses Swift
`Character` (grapheme cluster) indices almost everywhere** (`MetalEditorView.caretCharIndex`,
`UTF16OffsetMap`, `EditorFrameBuilder`, `TouchSelectionPlanner`, `PointerSelectionPlanner`,
`FindReplaceViewModel` matches, `EditorRevealRequest.selectionRange`, `EditorDiagnostic.charRange`,
`EditorSymbol.charRange`, `RunProblemDisplay`, `VimOffsetConverter`). Those two units agree for ASCII
and single-scalar emoji but diverge for regional-indicator flags, combining marks and CRLF.

Target contract (two distinct layers; do not conflate them):

- **UTF-16 ↔ scalar:** `KestrelBuffer.Buffer.charToUTF16` / `utf16ToChar` handle UTF-16 surrogate
  pairs and clamp/snap offsets that land inside a surrogate pair to the owning scalar. They do
  **not** understand grapheme clusters (regional-indicator flags, combining sequences, emoji ZWJ
  sequences) and may legitimately address a scalar boundary inside a grapheme; do not describe them
  as grapheme-snapping conversions.
- **Scalar ↔ grapheme cluster:** `KestrelText` layout clusters (`LaidOutLine.clusters`, cluster
  boundaries from `CoreTextMonospaceShaper`/layout) and the engine layout/hit-test seam (§2.7) own
  grapheme snapping for caret placement, cursor movement, word/line commands, touch/pointer taps,
  drags, `firstRect`/`selectionRects`, accessibility line/column reads and Vim motions. A caret
  exposed to UIKit/accessibility never splits a grapheme where the shipped editors snapped to a
  cluster boundary. CRLF is one line break in the engine line model while its scalar offsets remain
  addressable; layout/line-column math must match existing CRLF tests.
- `NativeEditorDocument` exposes **engine scalar offsets** for buffer/edit/selection/find/Vim APIs;
  `MetalEditorView`’s `UITextInput` converts UTF-16 ↔ scalar through `Buffer` O(log chunks)
  conversions, then consults the layout/cluster seam when a query needs grapheme/display-row
  snapping. No full-String `UTF16OffsetMap` rebuild on hot `UITextInput` paths.
- Layout/hit-testing/selection planners consume the engine layout seam (`caretRect`,
  `firstRect`/`selectionRects`, `lineAndDisplayColumn`, `lineAndCharacterColumn`,
  `charIndex(forLine:displayColumn:)`/display-row equivalents, `splitLines`/`expandedLine`,
  `contentSize`, visible ranges, hit-testing, VoiceOver line access). Word/line planning takes
  scalar offsets and snaps to cluster edges. Keep existing behavior tests
  (`TouchSelectionTests`, `PointerSupportTests`, `EditorTextInputTests`) and add flag/combining/
  CRLF cases proving no caret splits a grapheme or mishandles line breaks.
- `EditorRevealRequest.selectionRange`, `EditorFindReplaceRequest.range`, `EditorDiagnostic.charRange`,
  `EditorSymbol.charRange`, `RunProblemUnderline` and `FindMatch.range` must all be documented in
  one unit in the new API. Recommended: scalar offsets everywhere in shell models and
  `NativeEditorDocument`; convert to UTF-16 only at `UITextInput`/VoiceOver rotor target ranges. Do
  not leave mixed units.
- `MarkedTextState` keeps its pure logic but its callers supply scalar ranges or an implicitly-scoped
  composed range; `selectedRange16` remains UTF-16 for UIKit IME. Port `EditorTextInputTests`
  assertions to the chosen representation, preserving behavior (replacement not append; cancel
  restores; commit one undo; mid-surrogate snap; flag/combining fixtures).

### 2.3 Minimal `NativeEditorDocument` interface (proposed new file `Sources/Kestrel/Editor/Native/NativeEditorDocument.swift`)

The concrete facade owned by the window model; one instance per open tab. `editor` is the ported
`EditorState` (`KestrelEditor.Editor`). Metadata is shell-only; no second text copy.

```swift
@MainActor
final class NativeEditorDocument {
    // Identity + shell metadata (mirrors EditorDocument fields)
    let id: String                      // stable tab id (path, or generated for untitled)
    private(set) var path: String
    var origin: DocumentOrigin           // .local / .remote(hostID:hostName:)
    var fileBytes: UInt64
    var degradation: LargeFileDegradation
    var largeFileAssessment: LargeFileAssessment?
    var holdsFullText: Bool
    var diskFingerprint: DiskFingerprint?
    var savedBaselinePresent: Bool       // false for imported/restored carried text without a disk baseline

    // THE single authority
    let editor: KestrelEditor.Editor

    // Value snapshot for background jobs / restoration (never a live authority)
    func snapshot() -> EditorDocumentSnapshot
    // struct EditorDocumentSnapshot { let id: String; let path: String; let version: UInt64; let buffer: KestrelBuffer.Buffer }

    // All edits are Editor commands/transactions; no String round-trip
    @discardableResult func handle(_ command: EditorCommand) throws -> HandleOutcome
    @discardableResult func replace(_ range: Range<Int>, with insertion: String,
                                    groupableTyping: Bool) throws -> HandleOutcome
    @discardableResult func applyReplaceHunks(_ hunks: [Edit], selectionsAfter: SelectionSet,
                                             groupableTyping: Bool) throws -> HandleOutcome
    func setSelections(_ selections: SelectionSet) throws
    @discardableResult func undo() -> Bool // true when buffer/selection changed
    @discardableResult func redo() -> Bool
    func flushUndoGroup()
    // IME contract (see §7 for engine API need)
    func updateMarkedComposition(replacing: Range<Int>, with text: String,
                                 selectedRange16: NSRange) // preview; no undo
    func commitMarkedComposition()        // one undo transaction for the composition
    func cancelMarkedComposition()        // restore replaced text

    // Folds / syntax / find (delegates to the same editor)
    func installFoldRanges(_ ranges: [FoldRange]) // from KestrelSyntax Folder
    @discardableResult func applyFoldAction(_ action: FoldAction, line: Int, count: Int?) -> Bool
    @discardableResult func revealLine(_ line: Int) -> Bool
    func setSyntaxSpans(_ spans: [KestrelSyntax.HighlightSpan], theme: KestrelTheme.Theme)
    func findMatchCount(...) / findNextMatch(...) / findPrevMatch(...) /
    replaceNextMatch(...) / replaceAllMatches(...) // direct Editor APIs

    // Dirty / durability / external-change
    func markSaved(diskFingerprint: DiskFingerprint?) // Editor.markSaved + metadata baseline
    func checkExternalChange(diskBytes: [UInt8]?) -> ExternalChange // Editor.checkExternalChange
    func reloadFromBuffer(_ buffer: KestrelBuffer.Buffer,
                          metadata: DocumentMetadata) // reseed + baseline per reload/recovery rules
    var isDirty: Bool { get }            // !savedBaselinePresent || editor.isDirty (plus remote/preview rules)
    var isPreviewOnly: Bool { get }
    var isRemote: Bool { get }

    // Coalesced change event to host/chrome; no full text payload (implemented #156/#157)
    struct Change: Equatable {
        var id: String
        var path: String
        var bufferEpoch: UInt64       // monotonic reseed generation; reload-safe cache key
        var bufferVersion: UInt64
        var foldVersion: UInt64
        var isDirty: Bool
        var selectedRange: Range<Int> // scalar offsets
        var caretLine: Int            // 1-based for status
        var caretColumn: Int          // 1-based
    }
    var onChange: ((Change) -> Void)?
}
```

Rules for `NativeEditorDocument`:

- It is the only place that calls mutating `KestrelEditor.Editor` methods. `MetalEditorView`,
  Vim/fold/syntax/find controllers, and chrome never mutate `editor.buffer` directly.
- `savedBaselinePresent` preserves the shipped `EditorDocument.savedText == nil` semantics exactly.
  Imported/restored carried-text dirty documents have no saved baseline. Recovered entries instead
  use the current disk text as their baseline when that file is readable (preserving
  `UnsavedChangesTests.testPruneAndRestoreRecoveredEntry` and the resulting `.localOnly` verdict);
  they have no baseline only when disk is missing or unreadable. This needs an additive engine hook
  (see §2.7) or a carefully tested facade baseline; do not silently drop the distinction:
  - **External-change truth table when `savedBaselinePresent == false`:**
    `buffer == disk` → `.unchanged`; `disk` exists but differs → `.conflict`; `disk` missing →
    `.deleted` (current `ExternalChangePlanner.classify(savedText: nil, bufferText:, diskText:)`
    behavior; `CoreExternalClassifier` and direct `Editor.checkExternalChange` must agree).
  - **Reseed/reload baseline rules:** `Editor.reseed(_:)` captures a saved fingerprint for the new
    buffer and clears undo/folds/highlights. Clean file reload (open/reload/restore clean) and
    recovery with readable disk text must establish that loaded/disk text as the saved baseline.
    Imported/restored carried-text dirty documents and recovery with missing/unreadable disk must
    have baseline cleared **after** any reseed so they stay dirty against disk; explicit save
    (`saveDocument`, `saveDocumentAsync` success, Scratchpad autosave) calls `markSaved`/re-baselines
    only after the write succeeds. Rename preserves baseline/dirty state. Do not let a reseed
    silently mark a carried-text dirty buffer clean.
  - **Large-file dirty:** delegate to `Editor.isDirty`’s version-only rule for large files (no hash
    fallback) and preserve existing `LargeFileTests` dirty/preview refusal behavior; add explicit
    version-only dirty tests (edit/undo/back-to-saved) where the old model’s `savedText != text`
    comparison differed. Keep these semantics documented as engine contract, not silent drift.
- `Editor.isDirty` fingerprint semantics replace `savedText != text` exact comparison; all cases in
  `UnsavedChangesTests` / `FileBrowserTests` dirty truth table must pass unchanged.
- `update()/persist()` in the window model must not call `buffer.text` on per-keystroke paths.
  Restoration/save/recovery/encoding may call `snapshot().buffer` on deliberate low-frequency
  operations; frame/input uses direct editor layout/frame APIs.

### 2.4 Minimal `MetalEditorView` interface (same file path, rewritten around the document)

```swift
@MainActor
protocol MetalEditorViewDelegate: AnyObject {
    func editorView(_ view: MetalEditorView, didRequestFind action: EditorKeyAction)
    func editorViewDidRequestToggleRunPanel(_ view: MetalEditorView)
    func editorView(_ view: MetalEditorView, didRequestFontCommand action: EditorKeyAction,
                    currentSize: CGFloat)
    func editorView(_ view: MetalEditorView, didRequestPinchFontSize size: Double)
    func editorViewDidRenderFirstFrame(_ view: MetalEditorView)
    func editorView(_ view: MetalEditorView, didChangeSelectionIn document: NativeEditorDocument)
    func editorView(_ view: MetalEditorView, didPerformEditIn document: NativeEditorDocument)
}

@MainActor
final class MetalEditorView: UIView,
    UITextInput, UIKeyInput, UITextInputTraits,
    UIAccessibilityReadingContent {
    weak var delegate: MetalEditorViewDelegate?
    private(set) var document: NativeEditorDocument? // set via attach/detach
    func attach(document: NativeEditorDocument)
    func detach()

    // View-owned presentation state (never document authority)
    // Transitional type: `EditorFrameBuilder.Theme` until the proposed frame-theme type
    // (working name `EditorFrameTheme`, not an existing type) is defined by the §2.7 contract.
    var theme: EditorFrameBuilder.Theme
    var preferredPointSize: CGFloat?
    var preferredFontFamily: EditorFontFamily
    var smoothScrollingEnabled: Bool
    var diagnostics: [EditorDiagnostic]
    var externalSymbols: [EditorSymbol]?
    var accessibilityAnnouncer: AccessibilityAnnouncer
    var findHighlightRanges: [Range<Int>]
    var problemUnderlines: [RunProblemUnderline]
    var pendingReveal: EditorRevealRequest?
    var pendingFindReplace: EditorFindReplaceRequest?
    // Read for host chrome / tests
    var currentEditorPointSize: CGFloat { get }
    var scrollOffset: CGPoint { get }
    // Intents from host
    func reveal(line: Int, column: Int, selectionRange: Range<Int>?)
    func applyFindReplace(_ request: EditorFindReplaceRequest)
    // Fallback/factory
    static var isMetalAvailable: Bool { get }
}
```

- `MetalEditorView` implements `UITextInput`/`UIKeyInput`/`UITextInputTraits` directly against
  `document` (`NativeEditorDocument`), using `MarkedTextState` for composition and
  `EditorKeyCommands`/`VimKeyPlanner` for hardware chords. No `text` storage, no `@Binding<String>`,
  no local `Snapshot` undo; edit menu/gestures call document undo/redo.
- Input routing rules from §6.3 stay: Cmd chords → app keymap; plain/Shift/Ctrl/Alt → Vim when
  enabled; Esc/Ctrl-[ via `pressesBegan`; arrows/Home/End/paging engine keys; Caps Lock remap to Esc
  arrives via `UIPress`; IME marked text never routed to Vim; `clipboard=unnamedplus` → `UIPasteboard`.
- View-specific state stays in view/extension: scroll offset, momentum/smooth-scroll animations,
  touch press/tap state, loupe/handles/hover overlay views, column drag ranges, visual transient
  ranges, pending reveal/find tokens, theme/font caches, display link. No duplicate document text.
- The view owns the `CADisplayLink` lifecycle (`.common`, 60–120 Hz range / preferred 120 on supported
  screens, paused when idle) and frame scheduling; renderer gets a completed `EncodedFrame`.
- In UIKit host, the **single** editor accessibility element is `MetalEditorView` itself:
  `isAccessibilityElement = true`, `accessibilityIdentifier = "editor"`, and when attached to a
  document `accessibilityLabel = "<displayName> editor"`; detached/unit-test default label is
  `"Editor"` (preserve `AccessibilityTests` direct-view behavior). Reconcile the current two-layer
  SwiftUI hierarchy (inner `MetalEditorView` label `"Editor"` + outer representable override label
  `"<file> editor"`/identifier `"editor"`) into this one element in UIKit; do not add a second
  outer accessibility element/label. `UITextInput`/rotor/ReadingContent methods stay on the same
  element; `UIAccessibility` traits `.staticText`/`.causesPageTurn`, `canBecomeFocused/FirstResponder`
  preserved.
- Metal-unavailable fallback: architecture §6.6 requires a plain `UITextView`/UIKit fallback
  (`PlainTextEditorFallbackViewController`/view) editing the same `NativeEditorDocument` through
  transactions (not a SwiftUI `TextEditor` binding) when Metal/pipeline creation fails; simulator
  renders must still exercise the Metal path where a Metal device exists. Preview-only documents
  keep the read-only preview view (`accessibilityIdentifier = "largeFilePreview"`).

### 2.5 Renderer interface — actual PR #145 API plus integration contract (renderer workstream owns these files)

PR #145 (`t3/s4-direct-frame-metal-renderer`, reviewed head `60c7935`) is merged into
`rewrite/swift-core-next` after independent re-review and a green simulator/device gate. Its current
API is:

```swift
// Sources/Kestrel/Editor/Render/MetalEditorRenderer.swift (exists on PR #145, not base)
final class MetalEditorRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let atlas: MetalEditorGlyphAtlas
    var caretWidthPoints: Float
    init?(device: MTLDevice, library: MTLLibrary? = nil) // default: device.makeDefaultLibrary()
    @discardableResult
    func encode(frame: KestrelRender.EncodedFrame,
                into target: MTLTexture,
                on commandBuffer: MTLCommandBuffer,
                font: CTFont, scale: CGFloat,
                clearColor: MTLClearColor) -> Bool
    @discardableResult
    func render(frame: KestrelRender.EncodedFrame,
                to drawable: CAMetalDrawable,
                font: CTFont, scale: CGFloat,
                clearColor: MTLClearColor) -> Bool
    @discardableResult
    func render(frame: KestrelRender.EncodedFrame,
                to layer: CAMetalLayer,
                font: CTFont, scale: CGFloat,
                clearColor: MTLClearColor) -> Bool
    static func scissorRect(for damage: DamageRect, targetWidth: Int,
                            targetHeight: Int, scale: Float) -> MTLScissorRect?
}

struct MetalEditorVertexEncoder {
    static func requiredVertexCapacity(for frame: KestrelRender.EncodedFrame) -> Int
    @discardableResult
    static func encode(frame: KestrelRender.EncodedFrame,
                       atlas: MetalEditorGlyphAtlas,
                       font: MetalEditorGlyphAtlas.FontHandle,
                       scale: Float, caretWidthPoints: Float,
                       into buffer: UnsafeMutablePointer<MetalEditorRendererVertex>,
                       capacity: Int) -> Int
}

final class MetalEditorGlyphAtlas {
    struct FontHandle { let id: Int; let font: CTFont; let scale: CGFloat }
    func fontHandle(for font: CTFont, scale: CGFloat) -> FontHandle
    func entry(glyph: CGGlyph, font: FontHandle) -> GlyphAtlasEntry?
}
```

Integration contract / what remains after #145:

- Input is `KestrelRender.EncodedFrame` (direct `KestrelEditor` frame primitives + damage), plus
  `CTFont`, display scale, clear colour. Renderer **never** reads document text, never builds
  `EditorFrameBuilder`/`DisplayListFrame`, never calls `DisplayListCodec.encode` on the live path.
  PR #145 already consumes `EncodedFrame` directly, uses `MetalEditorShaders.metal` through
  `device.makeDefaultLibrary()` (no runtime `makeLibrary(source:)`), implements the 3-slot ring,
  retained backing texture, and scissor/full-redraw logic, and adds parity/readback tests in
  `Tests/KestrelTests/MetalEditorDirectRendererTests.swift` (**17 merged tests** at head `60c7935`,
  beyond the base-836 count). `MetalEditorView`, `MetalEditorRepresentable`, and document cutover are
  explicitly untouched by #145 and still need U1/U2 integration. The coordinator must run
  `xcodegen generate` so the existing path sources discover the `.metal` and test files; no per-file
  `project.yml` entries are required.
- **U2 live-view/frame-source wiring merged (#162, `a68c592`):** `LiveEditorFrameSource` now
  builds per-face CoreText `EditorFrameRequest`s from the attached document
  (`perFaceGlyphs: true`) and the normal `MetalEditorView` path presents direct
  `MetalEditorRenderer`/atlas frames (no `EditorFrameBuilder.build`, KDL1 codec, or legacy renderer
  on the live direct path; legacy retained for direct-init fallback/parity tests). Remaining U2/U3:
  builder-based geometry/hit-test/content-size/touch/accessibility migration, bitmap/color emoji
  rasterization, single-page atlas reset/rasterizer hardening, and wrap-enabled geometry parity;
  do not retire `EditorFrameBuilder` until those land.
- Renderer follow-ups from #145’s own gap list: replace path-based `GlyphRasterizer`/per-glyph
  `CGContext` + row reversal with reusable `CTFontDrawGlyphs` grayscale coverage context; replace
  single-page reset-on-full with multi-page/LRU eviction; add relocatable ring allocation checks and
  allocation/frame-time measurements; verify iOS simulator Metal tests once simulator slice/build
  path is available. Renderer never calls `waitUntilCompleted` on live path; offscreen tests use
  completion handler + `XCTestExpectation` (existing issue #98 pattern).
- View owns display link pacing/caret blink/momentum interpolation and passes damage in the frame.
  Preserve `CARender` pixels: y-down top-left origin, BGRA8, nearest atlas sampling, pixel-aligned
  glyph quads; existing `MetalEditorRenderTests` assertions (background fill, top-left orientation,
  damaged-quadrant scissor, glyph ink, 60-line encode budget <8.3 ms best-of-3 rounds) carry over,
  and direct-frame parity must stay byte-identical with the legacy KDL1 path until retired.

### 2.6 Minimal UIKit window-host interface (U5)

```swift
// Sources/Kestrel/KestrelApp.swift — replace the SwiftUI @main App with UIKit lifecycle.
// The existing `KestrelAppDelegate` in Sources/Kestrel/Scenes/ExternalDisplay.swift must be
// MOVED/MERGED here (single class name/definition); do not declare a second KestrelAppDelegate.
@main
final class KestrelAppDelegate: UIResponder, UIApplicationDelegate {
    func application(_:didFinishLaunchingWithOptions:) -> Bool
    func application(_:configurationForConnecting:options:) -> UISceneConfiguration
    // keep shortcut item handling -> ScratchpadQuickActionCenter
    // keep ExternalDisplaySceneDelegate configuration for external display role
}
// Sources/Kestrel/Scenes/EditorWindowSceneDelegate.swift (new)
final class EditorWindowSceneDelegate: UIResponder, UIWindowSceneDelegate {
    // owns UIWindow + EditorWindowViewController; restores per-scene state; saves on background
    func scene(_:willConnectTo:options:)
    func scene(_:restoreInteractionStateWith:)
    func scene(_:continue:) // handle FileReference/restoration user activities
    func stateRestorationActivity(for scene: UIScene) -> NSUserActivity?
    func sceneDidEnterBackground(_:)
}
// Sources/Kestrel/Scenes/EditorWindowViewController.swift (new)
@MainActor
final class EditorWindowViewController: UIViewController {
    let model: EditorWindowModel               // shell metadata/registry; owns NativeEditorDocuments
    let editorView: MetalEditorView            // attached to selected document
    // child/owned chrome controllers: tab bar, toolbar coordinator, sidebar, inspector,
    // find bar, project search, run panel, status bar; presentation of sheets/alerts
}
```

Host responsibilities:

- Create **one** `EditorWindowModel`/scene and one `NativeEditorDocument` per open document; switch
  `MetalEditorView.document` on selection; re-create/attach view only as needed (current `.id(path)`
  semantics can become attach/detach; preserve undo/fold/selection per document).
- Keep `EditorWindowModel` as the session/facade used by tests; expose metadata/summaries for
  tabs/chrome and `NativeEditorDocument` for the active editor. No SwiftUI `@Published` full-text
  model; use coalesced `Change` notifications/display-link cadence.
- Window scene creation must handle:
  - `connectionOptions.userActivities` / `NSUserActivity` with `FileReference` (open in new window)
    and restoration state (`activityType == EditorWindowModel.userActivityType`, userInfo key
    `restorationState`), matching `FileReference` encoding/drop behavior; implement
    `stateRestorationActivity(for:)` and `scene(_:continue:)` and add `FileReference` activity tests.
  - Per-scene defaults keys `kestrel.editorScene.<session.persistentIdentifier>` and external-display
    suffix `.externalDisplay` exactly. **Main scenes currently do not write these keys** (only
    `ExternalDisplaySceneDelegate` does); see §7.5 for required write-through migration in the last
    SwiftUI release or explicit product decision for one-time restoration loss.
  - Multi-window new-scene request replacing `openWindow(id: SceneID.editor.rawValue)` and
    `openWindow(id:value:)`; use `UIWindowScene.requestSceneSessionActivation`/user activity so
    multiple scenes and Stage Manager tabs remain independent. Preserve `FileDropPolicy` for tab
    drag out vs drop inside; `FileReference`/`UTType.data` JSON payload.
- Restoration verification must cover `stateRestorationActivity(for:)` round-trip, `scene(_:continue:)`
  for new-window/FileReference and restored-state activities, plus per-scene defaults isolation.
- Preserve `AdaptiveLayout` behavior using available window width + horizontal size class +
  external-display flag; toolbar via `EditorToolbarPolicy` exactly; sidebar sheet in
  slideOver/compact; inspector default visibility externalLarge; sidebar/inspector widths; status bar
  two-row layout/reflow at accessibility Dynamic Type; external display scene.
- Present all sheets/alerts as UIKit controllers with same titles/buttons/messages/detents;
  keyboard chords via `UIKeyCommand`s on view controller/responder chain (`canBecomeFirstResponder`,
  `pressesBegan` for editor) preserving all SwiftUI `.keyboardShortcut`s and discoverability semantics
  (hidden shortcut buttons must not appear as accessibility elements).
- Startup: no eager editor/syntax/shader creation before first frame beyond what current tests
  require; register/deferred work with `DeferredStartupTasks` priorities (UITestWorkspace 5,
  RestoreWorkspace 10, StartMemoryWatchdog 20, LoadVimrc 30), keep `LaunchProfiler` intervals and
  `StartupBudgetEvaluator`; first frame from display link marks frame and runs deferred tasks.

### 2.7 Engine additions required before/during U1–U2 (keep package tests green; do not change app project in this docs task)

These are the concrete gaps between the ported engine and the shell; each needs an owner and tests
before the dependent app PR:

1. **Saved-baseline absence** (`EditorDocument.savedText == nil`): PR #150 merged the engine seam
   (`clearSavedBaseline()`, `savedBaselinePresent`, `savedBaselineFingerprint`, no-baseline dirty/
   external truth table, async-save capture/`markSaved` race handling). Facade adoption must use
   `savedBaselineFingerprint`, discard/refresh stale pending captures before synchronous saves, and
   preserve recovered-with-readable-disk baseline while clearing carried-text/ missing-disk baselines
   after reseed. PR #155 completed the engine follow-ups: buffer/fold/wrap state is externally
   read-only, foldVersion stays monotonic across cancel, unchanged syntax-fold refresh does not
   commit composition, and save boundaries flush pending typing groups. Large-file version-only
   dirty tests are preserved.
2. **IME composition transaction**: PR #150 merged the engine seam
   (`updateMarkedComposition`, `commitMarkedComposition`, `cancelMarkedComposition`, UTF-16
   overload, monotonic fold snapshot/restore (#155), non-committing unchanged fold refresh, and
   flush-on-conflict/save/fold/find/hunk rules). Facade adoption still needs to map
   `MarkedTextState` lifecycle and delegate notifications through this API and decide/document
   grapheme snapping at layout-cluster boundaries; the engine overload snaps only scalar/surrogate
   boundaries.
3. **CoreText glyph IDs / face identity in direct frames (PR #149/#151/#152/#153 engine seams
   and #154 renderer/atlas adoption + #162 live-view wiring merged):** #162's
   `LiveEditorFrameSource` selects CoreText frames with `perFaceGlyphs: true` for the live
   `MetalEditorView`, and direct frames use real CoreText `CGGlyph`s + full `GlyphFaceIdentity`
   atlas handles; #154 resolves/skips unresolvable faces. Remaining: engine default
   `.frame`/legacy paths still use `MonospaceShaper` concrete glyph IDs, bitmap/color emoji
   rasterization is pending, and geometry still reads `EditorFrameBuilder` until U3.
4. **Frame overlays/damage/caret shapes (PR #152 merged)**: `EditorFrameTheme`, `EditorFrameOverlay`,
   `EditorFrameOptions`, `EditorFrameRequest`, `Editor.frame(_:)`, CoreText framing overloads and
   pure `EditorFrameDamage` metadata now cover the shell overlay/theme/damage contract with
   legacy-output/KDL1 parity tests. Remaining cutover work is app wiring, UTF-16/`Character`→scalar
   conversion, full shell palette presets, host-enforced full redraws for fold/wrap/overlay/theme
   changes, and renderer damage application; U2 still cannot delete `EditorFrameBuilder` from the
   live path until that adoption lands.
5. **Coordinate API (two layers):** expose/confirm scalar-offset semantics for `Editor` movements,
   find matches, Vim offsets, and layout queries; keep `Buffer.charToUTF16`/`utf16ToChar`
   surrogate-pair snapping separate from `KestrelText` scalar↔grapheme cluster snapping (flags,
   combining marks, emoji ZWJ sequences); add cluster-snap helpers so planners/tests don’t need a
   separate `UTF16OffsetMap`. Add tests for surrogate, flag, combining, CRLF and mixed line endings
   vs scalar offsets.
6. **Vim single-authority hook**: `KestrelVim.VimState` owns a mutable `chars` buffer and
   `replaceText`/`text` operations; shell currently diff-syncs full text. Decide whether to add an
   `Editor`-backed Vim session/action API or a versioned single-writer adapter; see §7 blocker.
7. **Maybe `Editor` direct transaction/selection methods**: `NativeEditorDocument` can wrap existing
   `handle(.setSelections)`, `applyReplaceRange`, `applyReplaceHunks`, `find*`, `replace*`,
   `setSyntaxHighlights`, fold APIs. If undo grouping or explicit record options need control,
   expose a documented `applyTransaction`/`recordOptions` API rather than reaching into internals.
8. **Engine layout/hit-test/document-line seam (required for U1/U3 and retiring
   `EditorFrameBuilder`):** `KestrelEditor.Editor` currently exposes display-row counts/mapping and
   `frameWithTheme`, but the shell still relies on `EditorFrameBuilder`/full-String helpers for all
   UIKit/layout geometry. U0 must add (or expose/verify with tests) an engine/app-facing seam for:
   - `caretRect` (including fold/wrap/theme/gutter/inset inputs) and `selectionRects`/`firstRect`
     for a UTF-16/scalar range (UITextInput candidate bar, IME placement, caret placement);
   - `lineAndDisplayColumn(forCharIndex:in:)` and `lineAndCharacterColumn(forCharIndex:in:)`
     (status bar 1-based line/column, diagnostics, reveal, VoiceOver);
   - `charIndex(forLine:displayColumn:)` and display-row-aware
     `charIndex(forDisplayRow:displayColumn:)` (tab/midpoint snapping, touches, pointer, column
     selection);
   - `splitLines`/`expandedLine` equivalents or a document-line API over `Buffer` (without forcing a
     full `String` copy), plus `contentSize`, visible row/line ranges and scroll clamping;
   - hit testing (`closestPosition`/point→char) and `UIAccessibilityReadingContent` line access
     (line number/content/frame/page content) over display rows/layout clusters.
   U3 **cannot** simply leave `TouchSelectionPlanner`/`PointerSelectionPlanner`/accessibility glue
   unchanged without this facade; U1 needs it for `MetalEditorView` input/reveal and U3 for
   touch/pointer/accessibility. Add focused tests for tabs, CRLF, folds, wrap, gutter and non-ASCII
   clusters before deleting `EditorFrameBuilder` from any path.

---

## 3. Staged PR plan (every merge builds and runs the app)

### Stage U0 — Engine seam prep (package-only; #149/#150/#151/#152/#153/#155 merged; #154 renderer adoption)

- **Goal:** land additive engine APIs/tests from §2.7 without changing app behavior. **PRs #149
  (CoreText glyph IDs/multi-glyph clusters), #150 (baseline/IME seams), #151 (layout/hit-test/
  document-line facade), #152 (overlay/theme/damage seam), #153 (per-face glyph identity seam),
  #154 (direct renderer/atlas per-face adoption), and #155 (document-state hardening) are merged.**
  Remaining work is live-view wiring and app usage of these seams (§2.7 items 3 and 8).
- **Paths:** `Packages/KestrelEngine/Sources/KestrelEditor/*`, `KestrelText/*`, `KestrelRender/*`,
  `KestrelVim/*` (only if Vim hook is chosen), and matching `Packages/KestrelEngine/Tests/*`.
- **Implementation:** tests first (same Rust-origin comments); add saved-baseline absence,
  composition transaction, CoreText glyph/face frame path (U0-CoreText), overlay/damage/frame-theme
  support, coordinate helpers, and the layout/hit-test/document-line facade (`caretRect`,
  `firstRect`/`selectionRects`, `lineAndDisplayColumn`, `lineAndCharacterColumn`,
  `charIndex(forLine:displayColumn:)` + display-row variant, `splitLines`/`expandedLine`/line API,
  `contentSize`, visible ranges, hit testing, VoiceOver line access). Keep existing package
  API/tests and benchmark targets green. No `project.yml`, app Swift, or generated project changes
  in this package PR.
- **Tests:**
  `swift test --package-path Packages/KestrelEngine --filter KestrelEditorTests` (and
  `KestrelTextTests`, `KestrelRenderTests`, `KestrelVimTests` if touched), then full
  `swift test --package-path Packages/KestrelEngine` (base 1,844 + 599 corpus; merged #149 brings
  1,865 and merged #146 1,900 at their reviewed heads; combined gate is recorded in the ledger).
- **Exit:** package suite green (1,844 + 599 corpus baseline plus new tests); layout/CoreText
  contract tests cover tabs, CRLF, folds, wrap, gutter, fallback fonts, non-ASCII clusters and
  surrogate boundaries; app still builds unchanged on `rewrite/swift-core-next`. Do not mark
  U0-CoreText complete until fallback face identity and layout facade tests are green.

### Stage U1 — One-document authority + editor model/input cutover (SwiftUI host retained temporarily)

- **U1a merged (#156, `4617242`):** `NativeEditorDocument` foundation wraps one `Editor` with
  baseline adoption (`Editor.adoptSavedBaseline(text:/bytes:)`), computed text/selection/UTF-16
  projections, edit/undo, save/dirty/external, fold/display rows, syntax/find hooks, and IME
  wrappers; 16 app tests.
- **U1b1 hardening merged (#157, `dd27a015`):** added `@MainActor` confinement, stable id/path,
  shell metadata, `Change` (`path`, `bufferEpoch`, versions, dirty, selection, caret) + `onChange`,
  reload/reseed baseline rules, strict-UTF-8 no-baseline external parity, and re-review blocker fix
  making clean reloads distinguishable; 25 app tests.
- **U1b2 model authority merged (#158, `e0a52ec`):** `EditorWindowModel` now owns an ordered
  `NativeEditorDocument` registry as its single text/undo/baseline/fold authority and keeps a
  reconciled `EditorDocument` projection for SwiftUI/tests; lifecycle/save/recovery/external
  verdicts route through native documents (`CoreExternalClassifier` production caller removed),
  with large-file dirty, late-`apply` carried baselines, and recovery-store serialization fixed
  across review rounds; 17 model-authority tests.
- **U1c1 live view attachment merged (#160, `7b475ee`):** `MetalEditorRepresentable` passes the
  selected `NativeEditorDocument`; `MetalEditorView` routes edits/caret/selection/undo/clipboard/
  IME/touch/pointer/find/reveal/Vim edits through the single authority with no view text, local
  Snapshot undo, duplicate fold `Editor`, or whole-text binding round-trip. Review rounds fixed host
  callbacks/deferred SwiftUI updates, IME safety across fold/Vim snapshots, Vim selection across
  vimrc/switch, observer final fold version delivery, preview guards; 22 cutover tests. U1c2 still
  must wire live CoreText/per-face frames and migrate remaining Vim-mirror/find/syntax snapshot
  consumers, and relocate `CoreExternalClassifier` (below).
- **Goal:** realize §6.7 one-document-authority rule in production: one `KestrelEditor.Editor` per
  open document; wire editing, undo, dirty/external, folds, syntax, find, Vim to it; remove
  `EditorWindowModel`’s stored text array and `MetalEditorRepresentable`’s `Binding<String>`
  round-trip. Keep the existing SwiftUI window/chrome and existing frame rendering path for this PR so
  behavior/identifier proof stays focused.
- **New/changed paths:**
  - *new* `Sources/Kestrel/Editor/Native/NativeEditorDocument.swift` (and split helper files under
    `Sources/Kestrel/Editor/Native/` if needed; single owner).
  - `Sources/Kestrel/Scenes/EditorWindowModel.swift` — registry/metadata shell; `EditorDocument` is a
    value projection for chrome/tests/QuickOpen (no long-lived text store); lifecycle/save/recovery/
    rename/restore APIs delegate to `NativeEditorDocument`; direct `Editor.checkExternalChange`
    replaces `CoreExternalClassifier.classify`.
  - `Sources/Kestrel/Editor/Render/MetalEditorRepresentable.swift` — accept `NativeEditorDocument`
    (or document id lookup) instead of `Binding<String>`; remove `Coordinator.handleEdit` text echo;
    pass metadata/commands.
  - `Sources/Kestrel/Editor/Render/MetalEditorView.swift` + `MetalEditorTextInput.swift`,
    `Input/MetalEditorView+KeyCommands.swift`, `Input/MetalEditorView+InputTraits.swift`,
    `Input/MarkedTextState.swift`, `Editor/Render/SyntaxHighlighting.swift`,
    `Editor/Folds/EditorFoldController.swift`, `Editor/Vim/MetalEditorView+Vim.swift`,
    `VimController.swift`/`VimBridge.swift` (as constrained by Vim blocker),
    `Sources/Kestrel/Bridge/CoreFindEngine.swift` callers and `Search/FindReplaceViewModel.swift` —
    route through `NativeEditorDocument` / `Editor` APIs; delete view-local String/UndoManager
    snapshots and duplicate fold Editor; absorb fold/syntax jobs into document/native coordinator.
  - `Sources/Kestrel/Scenes/EditorWindowView.swift` — replace text bindings/`onEdit`/caret mirror where
    needed with document change notifications; keep all identifiers, sheets, alerts, toolbar and
    chrome behavior unchanged in this stage.
  - Do **not** delete `Bridge/KestrelEditorHandle.swift`, any `Bridge/*` Swift file, `core/`, or the
    XCFramework; switch production callers only (leave unused bridge code for S11 if desired).
- **Implementation notes:**
  - Preserve `EditorDocument`/`EditorWindowModel` public method behavior used by tests (tab switching,
    last-tab cannot close, import dirty, open clean, remote reload only clean, preview refusal,
    memory-pressure trim rules, Scratchpad autosave debounce, recovery v3 flow, rename/close-under,
    restoration JSON shape). Temporary test-only helpers may read `editor.buffer.text` (never
    per-keystroke production paths).
  - Keep existing shell loading/saving behavior unchanged in this stage: strict UTF-8 full load +
    `LargeFileLoader.preview` + `AtomicFileWriter` / `ScratchpadCoordinatedWriter` + remote saver +
    `DiskFingerprint` conflict guards. Do not switch to `KestrelBuffer.load` encoding sniffing here
    (see §7 decision).
  - Migrate `FoldsTests` controller cases to `NativeEditorDocument`/single Editor (same fold behavior);
    `EditorFoldController` may remain as a test helper only if it wraps the same document Editor, not
    a second one.
  - Syntax: use `KestrelSyntax.IncrementalSession`/`ReparseScheduler` snapshots and
    `Editor.setSyntaxHighlights`/`KestrelTheme`; preserve 512 KiB cap (`SyntaxHighlighter.maximumHighlightBytes`)
    and theme remap; no full-String reparse per frame.
  - Find: `FindReplaceViewModel` uses document’s `Editor.find*`/`replace*` (no transient
    `Buffer(text:)` per search) preserving caps `maxHighlightRanges=2000`, `maxMatches=100_000`,
    `maximumFindBytes=512 KiB`, debounce 0.15 s, status strings, regex invalid message.
  - Vim: wire through `VimController` directly to `KestrelVim.VimState` with document sync as
    minimal as possible. Do not delete `VimBridge` until the engine/Vim authority decision in §7
    lands. U1 exit is **conditional on that Vim authority decision**: either remove the mirror by
    the Editor-backed engine hook, or explicitly allow a documented versioned adapter exception
    (single writer, never read for rendering/dirty/save) and record it as a known interim residual.
    Preserve current interior-NUL refusal fallback behavior (`MetalEditorView+Vim.swift`
    `fallBackToPlainSwiftEditing`; tests `testViewInteriorNulSyncRefusalFallsBackToPlainSwiftEditing`,
    `testViewInteriorNulOnReEnableStaysOnPlainSwiftPath`, `testBridgeInteriorNulInitAndSetTextRefused`):
    a document containing NUL must not feed a stale Vim snapshot over text; either retain the
    documented plain-Swift fallback or flag the deliberate change if engine NUL support is added.
  - Include U0 layout/hit-test facade adoption in `MetalEditorView` input/reveal and accessibility
    geometry (caret/first rect, selection rects, line/column conversion, split/expanded line,
    content size, visible ranges, hit testing/VoiceOver line access); do not leave these calls on
    full-String `EditorFrameBuilder` helpers once U1 deletes the text round-trip.
- **Tests:**
  - Package gate: `swift test --package-path Packages/KestrelEngine` (plus new engine tests).
  - Focused app suites: `EditorTextInputTests` (22), `FoldsTests` (37), `FindReplaceTests` (35),
    `SyntaxHighlightTests` (class 28 + `SyntaxHighlightRenderTests` 1), `VimUITests` (79),
    `UnsavedChangesTests` (12), `LargeFileTests` (24), `SceneLogicTests` (17), `EditorPolishTests`
    (27), `FileBrowserTests` (32), `WorkspaceTests` (16), `LaunchPerformanceTests` (19),
    `RenderLogicTests` (23), `KestrelCoreTests` (7). #147 already migrated the four oracle suites
    (focused simulator count 82); do not redo that migration.
  - Serial UI: all 3 (`KestrelSmokeTests`, `FoldsUITests`, `ScratchpadJourneyTests`) because smoke
    edits/saves, folds use editor docs, scratchpad uses autosave + find.
  - Device build (`generic/platform=iOS`, `CODE_SIGNING_ALLOWED=NO`).
- **Exit (conditional):** no production shadow `text` copy/round-trip; all existing
  identifiers/behaviors pass; app runnable in SwiftUI host with document-backed `MetalEditorView`;
  U0 layout seam consumed; Vim exit condition met via engine hook or explicitly documented
  versioned-adapter exception (including NUL-refusal fallback decision).

### Stage U2 — Renderer workstream: integrate/review PR #145 + complete direct-frame pipeline

- **Goal:** integrate merged PR #145 (reviewed head `60c7935`) and finish the direct-frame pipeline
  rather than dispatching a duplicate implementation. #145 already adds
  `Sources/Kestrel/Editor/Render/{MetalEditorRenderer.swift,MetalEditorGlyphAtlas.swift,
  MetalEditorShaders.metal}` and `Tests/KestrelTests/MetalEditorDirectRendererTests.swift`
  (**17 merged tests**). It consumes `KestrelRender.EncodedFrame` with
  `encode(frame:into:on:font:scale:clearColor:)` /
  `render(frame:to drawable/layer:font:scale:clearColor:)`, build-time `default.metallib`,
  3-slot ring, retained backing texture/damage and atlas keyed by `(fontID, CGGlyph)`; it does not
  touch `MetalEditorView`/`MetalEditorRepresentable`/document cutover.
- **Paths (renderer owner):**
  - Merged PR #145 files above. Coordinator runs `xcodegen generate` so the existing path sources
    discover them; only package-product/scene changes require `project.yml` edits. Never commit
    generated project/Info.plist.
  - Legacy `MetalDisplayListRenderer.swift`/`GlyphAtlas.swift`/`MetalEditorView` frame loop:
    integrate direct `MetalEditorRenderer` from `NativeEditorDocument`/`Editor` frame path; keep
    legacy KDL1 path only for parity/golden tests until `EditorFrameBuilder` retires.
  - Add the engine/app frame-source + CoreText integration from U0-CoreText just before consuming
    editor frames; `MetalEditorView` must use CoreText `CGGlyph`s and preserve fallback face/glyph
    identity (or documented fallback), not hand MonoSpace scalar IDs to the Metal atlas.
  - Resolve #145 follow-up gaps: replace legacy path-based `GlyphRasterizer`/single-page atlas reset
    with reusable `CTFontDrawGlyphs` bitmap context + multi-page/LRU or documented reset policy; no
    live `waitUntilCompleted`; add allocation/frame measurements and simulator run once possible.
  - `MetalEditorView`/display link integration: pause when idle, `.common` mode, frame pacing,
    damage/full-redraw, present handler/signposts for `InputToPresent`.
- **Implementation notes:** preserve pixel parity with `MetalEditorRenderTests` 5 tests and
  `MetalEditorDirectRendererTests` 17 tests (not base baseline; merged PR #145 at `60c7935`);
  async completion test helper; 60-line encode budget <8.3 ms best-of-3 rounds; direct-frame vs KDL1
  encode/decode parity; `DisplayListCodecTests` (7) stays green for KDL1 golden. CoreText/face
  identity remains an explicit blocker, not silently solved by PR #145.
- **Tests:** `MetalEditorDirectRendererTests` (17/17 green on the coordinator simulator gate),
  `MetalEditorRenderTests` (5), `RenderLogicTests` (23),
  `DisplayListCodecTests` (7), `ThemeFontSettingsTests` (34), `SyntaxHighlightTests` (28 + 1
  render), package `KestrelRenderTests`/`KestrelEditorTests`/`KestrelTextTests`;
  `KestrelSmokeTests` visual smoke; device build; simulator Metal gate when slice available.
- **Exit:** PR #145 review fixes landed/integrated; live path has no runtime shader compile, no KDL1
  blob encode/decode, no per-frame SwiftUI or full-text layout; direct path uses real CoreText glyph
  IDs/face identity; offscreen/pixel/parity/budget tests green; no unverified perf claims.

### Stage U3 — Touch/Pencil/pointer + accessibility + fallback against the document-backed view

- **Goal:** finish §6.3–§6.6 surface behavior after U1/U2: touch/Pencil/pointer planners wired to
  `NativeEditorDocument`, accessibility reading/rotors/actions/theme, large-file banner/feature
  policy, fallback.
- **Paths:** `Editor/Touch/*`, `Editor/Pointer/*`, `Touch/Pointer` overlay views,
  `Accessibility/*` (`MetalEditorView+Accessibility.swift`, planner/announcer/theme already pure),
  `Editor/LargeFile/*`, `Editor/SmoothScroll.swift`, `Editor/Input` remaining view pieces, plus
  corresponding tests. Keep pure planners/overlay views unchanged unless scalar-offset contract
  requires adaptation; update only snap access.
- **Implementation notes:** replace `undoManager` calls in gestures/menus with document undo/redo;
  column edits as one Editor multi-range transaction; selection handles/overlays use document
  selection; `UIAccessibilityReadingContent` reads display rows/buffer lines via the U0 layout seam
  without full String splits where possible, preserves blank-line/diagnostic suffix/page content;
  rotors/actions/jumps use accessible ranges; theme resolver/Increase Contrast/Dynamic Type/Reduce
  Motion; Pencil hover/Scribble suppression/pointer region `kestrel.editorText`/context menu/
  right-click select word; large-file banner identifier/label and preview read-only; text fallback
  for no Metal uses same document. **U3 cannot simply leave planner glue unchanged:** all point/
  selection/line/column/loupe/handle/context-menu/VoiceOver hit-testing must call the U0 layout/
  hit-test/document-line facade over the live Editor/layout clusters (no `EditorFrameBuilder`
  dependency); keep planners pure where possible but adapt inputs/outputs to the facade contract.
- **Merged (#163, `f2568e5`):** `EditorGeometryAdapter`/`EditorGeometrySupport`/
  `EditorGraphemeMap` now drive caret/selection/first rects, hit-testing, content size, scroll
  clamping, touch/pointer planners, loupe/handles/hover, reveal, UITextInput, Vim fold/goal
  columns, accessibility and status columns from the engine layout facade; view APIs remain
  Character-indexed at the boundary. Review rounds fixed Character-vs-scalar reveal/
  accessibility/diagnostic/status columns, cached CTFont, identity cache clearing, wrap guard at
  attach, fold-inset bounds, and Vim/wide-line parity. 19 geometry-adapter tests + 1 native column
  test; app gate 959 tests (1 skip), UI 3/3, device build. Remaining: wrap-aware interaction
  geometry, emoji/bitmap rasterization, atlas/rasterizer hardening, builder-based edit-damage/
  syntax-line helpers/fallback, and Vim/find/syntax snapshot migration.
- **Tests:** `TouchSelectionTests` (36), `PointerSupportTests` (28), `AccessibilityTests` (36),
  `LargeFileTests` (24), `ThemeFontSettingsTests` (34), `EditorPolishTests` (27),
  `EditorTextInputTests` (22 if input changes), `FoldsTests` (37 if fold view changes); serial UI
  all 3 (smoke includes strict accessibility audit).
- **Exit:** all gesture/accessibility/large-file behavior tests green; `performAccessibilityAudit`
  has zero filtered issues; manual/compat check no SwiftUI `TextEditor` fallback.

### Stage U4 — UIKit chrome cutover in mergeable sub-PRs (temporary SwiftUI host wrapper allowed)

Each sub-PR introduces UIKit controllers/models under the feature folders, keeps the SwiftUI window
root temporarily (embedding each UIKit controller through a thin `UIViewControllerRepresentable`
host only until U5 flips the root), and preserves identifiers/labels/alerts/shortcuts. This keeps
every merge runnable and lets chrome agents work in parallel without blocking U1–U3.

**Monolithic `EditorWindowView.swift` sequencing rule:** U4a–U4d **cannot all freely edit the
4,029-line `EditorWindowView.swift` in parallel**. The coordinator must sequence a mechanical
pane/extraction pre-step (one owner, no behavior change): split the monolithic body into dedicated
per-pane SwiftUI files (or per-pane subviews with explicit closures/models) while preserving the
existing view hierarchy/identifiers/shortcuts and tests. After that, each U4 sub-PR owns only its
feature-folder UIKit controller and the extracted mount file for that pane; the root
`EditorWindowView` mount points are merged serially by one owner/coordinator, never edited
concurrently. (Alternative acceptable sequence: land U4a→U4d linearly, each touching only its panes
and mount points; no concurrent U4 edits to the monolith.)

- **U4a — Sidebar, file browser, workspace/scratchpad picker/UI:**
  - Replace SwiftUI `FileBrowserSidebar` views (`ScratchpadPinSection`, `WorkspaceTreeSection`,
    `DirectoryRow`, `RecentWorkspacesSection`, `WorkspaceEmptySection`,
    `SidebarSectionHeaderRow`, `FileNamePromptView`) with a UIKit sidebar controller/list data source
    using existing `WorkspaceTreeStore`, `WorkspaceSession`, `FileBrowserLoader`, `DirectoryWatcher`;
    keep async windowed loading (250 rows, “Show More”), context menus, swipe remove, hit targets
    ≥44pt, Dynamic Type fonts on text labels, identifiers/labels in §4.2; replace
    `WorkspaceFolderPicker` wrapper with direct `UIDocumentPickerViewController` presentation; keep
    `FileNamePromptView` validation/no-clobber.
  - Tests: `FileBrowserTests` (32), `WorkspaceTests` (16), `ScratchpadSidebarTests` (31),
    `ScratchpadHotActionTests` (14), `ScratchpadIntentTests` (8), `ScratchpadStoreTests` (20),
    `SceneLogicTests` (17), UI smoke + ScratchpadJourney + Folds.
- **U4b — Shell chrome: tabs, toolbar, status bar, inspector, find bar, project search, Quick Open,
  command palette:**
  - UIKit tab bar/tab items with drag/context menu/shortcut labels (`Tab 1…9`, next/previous/close,
    dirty dot, 44pt capsule), toolbar coordinator implementing `EditorToolbarPolicy` exact direct/
    overflow placement with `UIBarButtonItem`/custom-view buttons and `UIMenu` (verify identifiers
    surface to XCUITest; if `UIBarButtonItem` identifier is unreliable use `customView` button +
    identifier), status bar two-row layout/Dynamic Type reflow, inspector panel (file metadata,
    Layout, Core version, Vim toggle/mode/vimrc load/reset/warnings, RemoteDiagnosticsSection),
    FindBarViewController and ProjectSearchPanelViewController, QuickOpen, CommandPaletteView; keep
    all find/search models and methods; keyboard shortcuts via responder key commands.
  - Tests: `FindReplaceTests` (35), `ProjectSearchTests` (14), `EditorToolbarPolicyTests` (9),
    `EditorPolishTests` (27), `SceneLogicTests` (17), `ThemeFontSettingsTests` (34),
    `AccessibilityTests` (36), `SyntaxHighlightTests` (29), UI all 3.
- **U4c — Run panel, task picker, Source Control:**
  - UIKit RunPanelViewController (Output/Problems tabs, trace expansion, host/folder footer, cancel/
    clear/close), TaskPickerViewController, command palette if not done in U4b (preserve
    `PaletteCommand` order/actions); merge U4c independently. SourceControlPanel/DiffView/
    BranchPicker UIKit equivalents using `SourceControlModel`/`Git*`; preserve unavailable remote
    message/buttons disabled behavior, diff hunk buttons, swipe/context actions, identifiers.
  - Tests: `RunProblemDisplayTests` (21), `RunConfigTests` (13), `TaskRunnerTests` (45),
    `CoreTaskRunnerTests` (26), `SourceControlTests` (26); UI smoke (run panel & Source Control
    sidebar) + device build.
- **U4d — Remote, settings, Vim chrome, unsaved/recovery sheets/alerts:**
  - UIKit RemoteHostsView/AddRemoteHostView/RemoteSidebarViews/RemoteWorkspacePickerView/
    RemoteSearchView/RemoteDiagnosticsSection/RemoteCompletionSheet/SSHKeysView/
    RemoteHostKeyPromptCoordinator sheet; UIKit EditorSettingsView; UIKit VimWhichKey/ExLine/
    Output/ModeIndicator (all labels/hints/identifiers); UIKit ExternalChangeDiffView/
    RecoveryRestoreView/confirmation alerts with exact button roles/order/detents.
  - Tests: `RemoteTests` (21), `RemoteWorkspaceTests` (45), `SSHRemoteFrameChannelTests` (18),
    `ThemeFontSettingsTests` (34), `EditorPolishTests` (27), `VimUITests` (79),
    `UnsavedChangesTests` (12), `AccessibilityTests` (36), UI all 3 especially Folds (Vim UI state)
    and Scratchpad (conflicts/recovery) — note smoke checks recovery sheet absence.
- **Exit for U4:** all chrome implementations are UIKit; no per-keystroke state or editor path in
  SwiftUI; temporary representable bridges are confined to the root host awaiting U5.

### Stage U5 — UIKit window/scene host flip, restoration, startup, final SwiftUI removal

- **Goal:** replace SwiftUI lifecycle/root with UIKit scenes (architecture D4); finish §6.7 scenes,
  multitasking, startup, restoration; remove SwiftUI shell.
- **Paths:**
  - Replace `Sources/Kestrel/KestrelApp.swift` SwiftUI `@main` with UIKit lifecycle. **Move/merge
    the existing `KestrelAppDelegate` currently declared in `Scenes/ExternalDisplay.swift`** as the
    single `UIApplicationDelegate` owner (do not declare a second same-named class; preserve its
    quick-action shortcut handling and external-display configuration behavior). Add new
    `Scene/EditorWindowSceneDelegate.swift` / `EditorWindowViewController.swift`; replace
    `ContentView.swift`, `EditorWindowView.swift` (delete once parity verified), and external-display
    SwiftUI root in `Scenes/ExternalDisplay.swift` with UIKit root; remove
    `Scene/UnsavedChangeViews.swift` SwiftUI or convert to UIKit controllers (U4d); remove
    `Editor/Render/MetalEditorRepresentable.swift` and `Editor/Vim/VimViews.swift` SwiftUI surfaces.
  - `project.yml`: add app scene configuration class (`EditorWindowSceneDelegate`) under
    `UIWindowSceneSessionRoleApplication` in `UIApplicationSceneManifest` while keeping existing
    `UIApplicationSupportsMultipleScenes`, `UIApplicationSupportsMultipleSceneSessions`, external
    display role/config name; coordinator edits and runs `xcodegen generate` after every
    `project.yml` change (never commit generated `Kestrel.xcodeproj`/Info.plist; generated files are
    not committed).
  - Keep static optional About/advanced settings in SwiftUI only if useful; no SwiftUI in editor,
    render, input, or per-keystroke state.
- **Implementation notes:**
  - `UIApplicationDelegate` / scene delegate wiring from §2.6; scene restoration via
    `NSUserActivity` + per-scene defaults keys; implement `stateRestorationActivity(for:)` /
    `scene(_:continue:)`; preserve `FileReference` new-window/drag handoff; external display
    independent scene/UIKit read-only controller; all alerts/sheets present from window VC;
    responder chain/keyboard commands preserve every shortcut in §4.4; adaptive layout, toolbar
    policy, sidebar sheet, inspector, status bar; `DeferredStartupTasks` ordering and first-frame
    profiler unchanged; `MemoryWatchdog` still drives large-file degradation.
  - Preserve `LaunchPerformanceTests` lazy-init invariants: don't construct `KestrelEditor.Editor`/
    syntax/shader pipeline before needed; if sample docs create metadata at init, make editor/buffer
    creation lazy until selected/first layout and verify first-frame budget (device numbers on iPad
    Air 4 are gate; simulator diagnostics only). Keep `KestrelCore` inspector version row behavior or
    replace with equivalent `"0.1.0-swift"` only if tests updated deliberately (not silent).
  - **Scene restoration migration:** main SwiftUI scenes today persist only
    `@SceneStorage("kestrel.editor.restoration")`; they do **not** write
    `kestrel.editorScene.<sceneID>`. Do one of: (a) in the last SwiftUI release, add write-through
    persistence to the per-scene defaults key (and `stateRestorationActivity`-equivalent user
    activity) while still reading old `@SceneStorage`; or (b) obtain explicit product approval for
    one-time loss during the UIKit switch. Do not claim main scenes already write per-scene defaults.
    Preserve existing external-display `.externalDisplay` key and `NSUserActivity` restoration.
  - **Perf gate:** measure Release on primary iPad Air 4 device: median of 5 cold/warm launch to
    editable (cold budget <400 ms, warm <150 ms) via LaunchProfiler/Instruments; `InputToPresent`
    signposts; 60 Hz scroll/dropped-frame gate on Air 4 (120 Hz only reported if ProMotion hardware
    available; simulator not gate); run `scripts/swift-rewrite-bench-gate.sh` (Release
    `KestrelEngineBench`, budgets + optional `--baseline` >5% regression) and record raw numbers;
    no new performance claims from simulator/host runs alone.
- **Tests:** full `KestrelTests` (base 836 + any new; #145 adds 17 merged tests),
  `LaunchPerformanceTests` (19), `SceneLogicTests` (17), `EditorToolbarPolicyTests` (9),
  `LargeFileTests` (24), `UnsavedChangesTests` (12), `AccessibilityTests` (36),
  `ThemeFontSettingsTests` (34), `VimUITests` (79), serial `KestrelUITests` (3/3, strict
  accessibility audit), simulator and device builds, package gates (`KestrelEngine`,
  `KestrelRemoteDaemon`), `xcodegen generate` for project changes, bench gate on device release.
- **Exit:** app launches from UIKit lifecycle with multiple windows/Scenes/Split View/Slide Over/
  external display/drag-drop/restoration intact; no SwiftUI in editor/chrome/per-keystroke paths;
  device perf gate/benchmark evidence recorded or explicitly flagged missing.

### Stage U6 — Final verification, cleanup, S11 gating (oracle migration already merged in #147)

- **Oracle migration is already complete (PR #147 merged into `rewrite/swift-core-next` at
  `6522db2`).** Do not schedule or redo oracle porting: `FindReplaceTests`, `KestrelCoreTests`,
  `SyntaxHighlightTests`, `UnsavedChangesTests` now run against native `KestrelEditor` /
  `KestrelBuffer` / `KestrelSyntax` APIs with pinned behavior. Focused simulator count for the four
  migrated suites is **82 tests** (35 + 7 + 28 + 12; separate `SyntaxHighlightRenderTests` adds 1
  file-level test). Record/keep the intentional native differences in test comments/docs: Blood
  designator accepted via lexical fallback; unknown bare `json`/unknown designators are stateless
  and paint plain text/clear prior highlights instead of preserving them. `CoreExternalClassifier`
  still lives in `Bridge/KestrelEditorHandle.swift` with a production caller
  (`EditorWindowModel.externalChangeVerdict`); **relocate that type** to the native document/editor
  owner before retiring the file.
- **Remaining U6 work is verification and S11 gating, not oracle migration:** remove dead
  shadow/oracle production code only when replaced and tests ported (old `EditorFrameBuilder`/
  `DisplayListCodec` from live path after U0 layout seam + U2 direct renderer; keep KDL1 codec/tests
  as golden; `SyntaxHighlighter`/`CoreHighlightExtractor` after syntax coordinator owns spans;
  `EditorFoldController`/`FoldDisplayMap` if no test needs them; `CoreFindEngine` if
  `FindReplaceViewModel` calls document APIs directly; `VimBridge` only after §7 Vim authority
  resolution; `MetalEditorRepresentable`/old `MetalDisplayListRenderer`/`GlyphAtlas` old APIs after
  parity tests). Keep `Bridge/KestrelEditorHandle.swift` (until relocated and S11 approved),
  `Frameworks/KestrelCore.xcframework`, `core/`, and all C-ABI artifacts; S11 deletion requires
  Will’s explicit approval.
- **Tests/gate:** full local gate (§5) including package gates, device build, simulator
  `KestrelTests`, serial `KestrelUITests` + strict accessibility audit, license script, and device
  Release perf/bench evidence (`scripts/swift-rewrite-bench-gate.sh`, iPad Air 4 median-of-5
  cold/warm + InputToPresent/60 Hz gate). Update ledger/handoff in coordinator-owned docs (this
  document does not edit them); report any remaining gaps honestly.

---

## 4. Behavior, identifier, and persisted-key checklist

### 4.1 Behavior checklist (pinned by existing tests/architecture)

- **Input/IME/hardware keys (§6.3):** `UITextInput`/`UIKeyInput`/`UITextInputTraits` directly on
  `MetalEditorView`; traits all disabled for code (`autocorrection/spellChecking/smartQuotes/
  smartDashes/smartInsertDelete = .no`, `autocapitalization = .none`, `textContentType = nil`,
  `keyboardAppearance = .dark`); marked text replacement (not append), cancellation restores
  replaced text, composition commit is one undo, insertion during composition commits first,
  positions snap off UTF-16 surrogate boundaries, input delegate stored and text/selection change
  callbacks forwarded; keymap table complete/discoverable/findable (`EditorKeyCommands`); Cmd
  chords app keymap; plain/Shift/Ctrl/Alt routed to Vim when enabled; Esc/Ctrl-[ via `pressesBegan`
  including Caps-Lock-to-Esc; arrows/Home/End/paging/word/line/delete/undo/redo/cut/copy/paste;
  find chords, font chords `⌘+`/`⌘=`/`⌘−`/`⌘0`, `⌘J` run panel; Vim ex/cmdline/history/which-key/
  easymotion/yank flash/clipboard unnamedplus; interior NUL text preserved (no C-string truncation);
  current NUL-refusal Vim fallback behavior (`fallBackToPlainSwiftEditing`; document stays on plain
  editing if Vim sync refuses interior NUL) preserved or explicitly changed only with flagged
  decision; `UIAccessibility` focus stop and Full Keyboard Access; no `UITextView`/TextKit in
  primary path.
- **Touch/Pencil/pointer (§6.4):** tap caret with grapheme midpoint snapping; double-tap word run
  (letters/digits/underscore/combining); triple-tap line; tap sequence timing/slop; touch press
  becomes loupe only when held still (finger only, not Pencil/pointer); loupe snippet same-line
  context/tab expansion; selection handles draggable/crossing/orientation preserved, VoiceOver
  adjustable ±1, hidden pre-layout; Pencil/pointer hover caret preview hidden while touching; Scribble
  suppressed everywhere; two-finger pan + momentum (Reduce Motion disables momentum/smooth scroll);
  two-finger tap undo/three-finger tap redo/3-finger swipe directions undo/redo/cut/copy/3-finger
  pinch-out paste; two-finger pinch font size 11–28 clamp/half-point emit; pointer I-beam region
  `kestrel.editorText`, click/double/triple/Shift-click/Option-drag column selection, column
  typing/delete/copy/paste per line, right-click word-first/context menu enabling, edit menu
  Undo/Redo/Copy/Cut/Paste/Select All; large-file banner dismiss/announcement; 60/120 Hz display
  link `.common`, idle pause, damage partial redraw.
- **Accessibility (§6.5):** one editor accessibility element (`MetalEditorView` itself: identifier
  `"editor"`, attached label `"<file> editor"`, detached label `"Editor"`; outer SwiftUI label is
  not duplicated as a second element), `.staticText` + `.causesPageTurn`; `accessibilityValue`
  line/column (1-based) + problem count on caret line + Vim mode when on + fold hidden-line suffix;
  `accessibilityHint` exact wording; ReadingContent line numbers/display rows, blank line
  `"Blank line"`, diagnostic suffix `"Severity: message"`, page content viewport-bounded;
  Diagnostics/Symbols rotors only when non-empty, custom actions only when relevant, keyboard jumps
  Ctrl-G/Ctrl-Shift-G/Ctrl-Up/Down announcing; announcements high priority for new errors, dedupe
  same set/resolution `"All problems resolved."`, task results wording; Increase Contrast theme
  resolver high-contrast; explicit theme not overridden; reduce motion; Dynamic Type; contrast
  ratios/theme colors (`ThemeFontSettingsTests`).
- **Scenes/multitasking (§6.7):** multiple scenes/windows independent models; adaptive thresholds/
  widths/default visibility; `sidebarVisible` persisted/restored; inspector toggle/default;
  external display separate scene/read-only controller & `.externalDisplay` key; Split View/Slide
  Over/Stage Manager adaptable; open-in-new-window (`FileReference`), drag tab out/drop inside,
  drag/drop file path fallback; `stateRestorationActivity(for:)`/`scene(_:continue:)` handle
  restoration + `FileReference` activities; tab switches ⌘1–⌘9 (out-of-range ignored), ⌘]/⌘[ wrap, ⌘W close
  (confirm dirty, last tab never closes), ⌘⇧N new window; workspace switching unsaved prompt
  (Save & Switch / Switch Without Saving / Cancel, close variant Save & Close), recents/bookmarks
  stale recovery/pruning/caps; file browser create/rename/delete validation/no-clobber/confirmation,
  folder rename remaps open docs, close deleted docs, off-main listings/250 window, watcher reloads,
  external-change auto-reload clean / prompt dirty; Scratchpad iCloud/local fallback/migration/
  autosave debounce 1 s/evicted download/banner, session capture/restore, conflict Keep Mine/Use
  Other/Keep Both; recovery restore/discard/prune/sheet; unsaved `Save` only dirty absolute;
  Save All failures; preview-only read-only/unsavable/not restored; memory pressure trim rules.
- **Startup (§6.7):** `LaunchProfiler` intervals `Launch`/`FirstFrame`/`SessionRestore`/`CoreInit`;
  `DeferredStartupTasks` priority order and run-once; `StartupBudget` cold 400 ms/warm 150 ms
  evaluator; lazy `KestrelCore` buffer test; defer workspace restore/memory watchdog/vimrc/shader/
  recovery/task discovery/watchers/full-file reads; first frame marks profiler and runs deferred
  tasks; `MemoryWatchdog` tiers feed large-file policy.
- **Large-file/shell limits (§6.7):** keep 8/4/2 MiB memory-adjusted thresholds, 32 MiB full-text
  preview-only limit, 512 KiB preview read, 512 KiB syntax/find cap, 2,000 find highlight ranges,
  100,000 find matches, 2,000 Quick Open workspace file cap, 5 MB project-search skip cap,
  `WorkspaceFileEnumerator` ordering, `QuickOpenRanker` ordering. Do not silently adopt engine
  viewport highlighting policy at 8 MiB where shell currently skips >512 KiB syntax; flag any
  deliberate change.

### 4.2 Accessibility identifiers / labels (must exist on UIKit elements)

**Identifiers (flat list from current sources):**

- Toolbar/window: `toolbar.moreMenu`, `toolbar.save`, `toolbar.openScratchpad`,
  `toolbar.openFolder`, `toolbar.runMenu`, `toolbar.findMenu`, `toolbar.commandPalette`,
  `toolbar.goToFile`, `editor`, `largeFilePreview`, `largeFileBanner`, `statusBar.problems`.
- Sidebar/workspace/scratchpad: `sidebar.sourceControl`, `sidebar.remoteHosts`,
  `sidebar.openRemoteFolder`, `sidebar.newEditorWindow`, `sidebar.remoteSearch`,
  `sidebar.scratchpad`, `sidebar.scratchpadNew`, `sidebar.workspace.entry`,
  `file.nameField`, `file.nameSubmit`.
- Search: `findBar`, `findBar.query`, `findBar.status`, `findBar.previous`, `findBar.next`,
  `findBar.close`, `findBar.replacement`, `findBar.replace`, `findBar.replaceAll`,
  `projectSearchPanel`, `projectSearch.cancel`, `projectSearch.close`, `projectSearch.query`,
  `projectSearch.glob`, `projectSearch.run`, `projectSearch.replacement`,
  `projectSearch.replaceAll`, `projectSearch.results`, `projectSearch.preview`,
  `projectSearch.footer`.
- Run/tasks/palette/quick open: `runPanel`, `runPanel.output`, `runPanel.problems`,
  `runPanel.cancel`, `runPanel.clear`, `runPanel.close`, `runPanel.problems.traceToggle`,
  `runPanel.problems.stackFrame`, `runPanel.configureHosts`, `runPanel.hostPicker`,
  `runPanel.remoteFolder`, `taskPicker`, `commandPalette`, `commandPalette.search`, `quickOpen`,
  `quickOpen.search`.
- Source control/diff: `sourceControl.panel`, `sourceControl.refresh`, `sourceControl.error`,
  `sourceControl.noWorkspace`, `sourceControl.notARepository`, `sourceControl.conflicts`,
  `sourceControl.clean`, `sourceControl.branchButton`, `sourceControl.pull`,
  `sourceControl.push`, `sourceControl.fetch`, `sourceControl.remoteUnavailable`,
  `sourceControl.commitMessage`, `sourceControl.amendToggle`, `sourceControl.commitButton`,
  `sourceControl.file.<path>`, `branch.<name>`, `sourceControl.branchPicker`, `diff.view`,
  `diff.binary`.
- Remote: `remote.hostName`, `remote.host`, `remote.daemonPort`, `remote.port`, `remote.username`,
  `remote.roots`, `remote.addKeyFromHostForm`, `remote.keyPicker`, `remote.daemonToken`,
  `remote.generateTokenField`, `remote.saveHost`, `remote.hostKey.cancel`,
  `remote.hostKey.trust`, `remote.addHost.emptyState`, `remote.manageKeys`, `remote.addHost`,
  `remote.test.<uuid>`, `remote.copyKey.<uuid>`, `remote.copyToken.<uuid>`,
  `remote.regenerateToken.<uuid>`, `remote.generateToken.<uuid>`, `remote.edit.<uuid>`,
  `remote.forgetHostKey.<uuid>`, `remote.search.query`, `remote.search.run`,
  `remote.search.result`, `remote.diagnostics.completions`, `remote.completion.item`,
  `remote.openFolder.confirm`, `remote.openFolder.host`, `remote.openFolder.daemonPort`,
  `remote.openFolder.path`, `remote.keys.emptyGenerate`, `remote.keys.emptyImport`,
  `remote.deleteKey.<uuid>`, `remote.generateKey`, `remote.importKey`, `remote.importLabel`,
  `remote.importPEM`, `remote.importConfirm`.
- Settings: `editorSettings`.

**Labels/hints/values to preserve (harness/smoke/audit rely on them):**

- Toolbar/buttons: `Save file`, hint `Writes changes back to <file>`, `Open Scratchpad`, hint
  `Opens the Scratchpad folder and restores its tabs`, `Open folder`, hint `Choose a folder from
  Files to open as a workspace`, `Open a new editor window`, `Open <file> in a new window`,
  `Run, build, or test a task`, `Find and search`, `Open command palette`, `Go to file`, hint
  `Search recent files, open tabs, and workspace files`, `Editor settings`, `Toggle inspector`,
  `More actions`, `Toggle file browser`.
- Sidebar/sidebar rows: `Files`, `Open file <name>`, `Open file <name>, unsaved changes`,
  `Open file <name>, not downloaded, in iCloud`, `Open file <name> on the host`, `Collapse/Expand
  folder <name>`, `Show more items, <n> total`, `Show more items in <name>, <n> total`,
  `Loading folder contents`, `Empty folder`, `Empty folder <name>`, `Loading <name>`, `Open
  Scratchpad`, `New scratch file`, `New scratch file` hint `Creates a timestamped file in the
  Scratchpad and opens it`, `Create a new scratch file in the Scratchpad`, `Open a folder on a
  remote host`, `Search files on the remote host`, `Open another folder`, `Close workspace`,
  `New file in <name>`, `New folder in <name>`, `New project folder in Scratchpad`, `Open
  <name> as workspace`, `Rename <name>`, `Delete <name>`, `Open <recent>`, `Remove <recent> from
  recents`, `Open a new editor window`, source control `Source Control`, `Source Control, <n>
  changes`, `Remote Hosts`.
- Tabs: label `<displayName> tab` or `<displayName> tab, unsaved changes`, trait `.isSelected`;
  tab bar label `Open files. Drag a tab out of the bar to open it in a new window.`; `Tab 1`…`Tab 9`
  hidden shortcut labels must not appear as accessibility toolbar elements.
- Editor/preview: view label `Editor` (accessibilityLabel) + host label `<file> editor` and
  identifier `editor`; preview label `<file> preview, read-only. Large files open as a bounded
  preview so they cannot run out of memory.` + identifier `largeFilePreview`; banner label
  `assessment.accessibilityLabel`, dismiss label `Dismiss large file notice` + hint `Hides this
  banner. Paused features stay paused for this file.`; loading text `Downloading from iCloud…`
  combined label `Downloading <name> from iCloud`.
- Inspector: `Inspector`, rows File/Lines (preview)/Characters/State/File size/Editor mode/Layout/
  Core/Mode, `Vim Mode` toggle label/hint, vimrc buttons/hints, warnings combined label.
- Status bar: path `Current file path: <path>`, edited text `Edited`, problems label
  `<n> problems from the last task run. Show run panel.`, `Ln <line>, Col <col>`, layout raw value,
  Vim mode indicator label `-- NORMAL --` etc., pending `Pending keys: …`, search `Search match …`.
- Find/search/run/source-control/remote/settings alerts: labels listed in source files
  (`Find`, `Find previous`, `Find next`, `Close find bar`, `Replace`, `Find and replace bar`,
  `Project search results mode`, `Project search panel`, `Cancel project search`, `Hide project
  search panel`, `Project search query`, `Include pattern`, `Run project search`, `Project replace
  text`, `Replace all matches`, `Project search results`, `Replacement preview`, `Run panel tab`,
  `Run panel`, `Cancel running task`, `Clear run output`, `Hide run panel`, `Task output`,
  `<file>, <n> problems`, `Problems`, stack trace labels/hints, `Run <task label>`, etc.). Preserve
  exact strings from existing views; do not normalize wording.

### 4.3 Persisted keys, defaults, and on-disk formats

| Store | Key / path | Format / behavior |
|---|---|---|
| Editor settings | `kestrel.editorSettings.v1` (UserDefaults Data) | `EditorSettings` JSON blob fields `fontSize` (optional, clamp 11–28, default nil → Dynamic Type, fallback 17), `fontFamily` (raw values incl. `openMono`), `theme` (raw values `automatic`/`draculaColorful`/`dracula`/`light`/`highContrast`; fresh default `.draculaColorful`, stored blobs keep value), `vimEnabled` (mirror; default false in blob), `smoothScrollingEnabled` (default true); corrupt/partial fields fall back field-by-field. |
| Vim | `kestrel.vim.enabled` (Bool, default true; only stored `false` disables); `kestrel.vimrc.bookmark` (Data security-scoped bookmark); `kestrel.vimrc.modified` (Date) | Preserve on toggle/load/reset (`clearBookmark` removes both); reload on app active if modified; reset reloads shipped `ideavimrc`. |
| Recents/files | `kestrel.recentFiles.v1` (JSON `[RecentFile]`, max 20, absolute standardized paths only, most-recent-first); `kestrel.recentWorkspaces.v1` (JSON `[RecentWorkspace]`, max 12, bookmark Data) | Same caps/dedupe/order; ignore relative sample paths in recent files. |
| Scene/window | `kestrel.editorScene.<scenePersistentIdentifier>` (Data JSON `EditorSceneRestorationState`, sorted keys), `.externalDisplay` suffix for external display; `NSUserActivity` type `com.willcraig.kestrel.editorScene` key `restorationState`; SwiftUI `@SceneStorage("kestrel.editor.restoration")` JSON string | State fields `selectedFilePath`, `openFilePaths`, `documentTexts` (dirty only; remote/preview excluded), cursorLine/Column (clamped ≥1), sidebarVisible, layoutModeRawValue. Preserve migration/compat (see §7). |
| Run/remote UI | `kestrel.run.remoteFolder` (String), `kestrel.run.hostID` (UUID string) | `@AppStorage` equivalents; preserve empty defaults/fallback to first host/root. |
| Remote | `kestrel.remote.hosts.v1`, `kestrel.remote.keys.v1` (JSON, no private keys/token), `kestrel.remote.knownHosts.v1` (pinned host keys); Keychain services `com.willcraig.kestrel.ssh-identity`, `com.willcraig.kestrel.remote-token` | Never put secrets/tokens/private keys in UserDefaults; preserve privacy invariant tests. |
| Scratchpad | `kestrel.scratchpad.session` (Data `EditorSceneRestorationState`); iCloud container `iCloud.com.willcraig.kestrel`, folder `Documents/Scratchpad`; local fallback app Documents/Scratchpad; quick-action types `com.willcraig.kestrel.scratchpad.open` / `.new-file`, notification `kestrel.scratchpad.quickAction` (name string), userInfo keys `action`/`createdFileURL` | Preserve local-only banner `"Scratchpad is stored only on this iPad"`, timestamped naming `Scratch yyyy-MM-dd HH.mm.txt` with ` 2`, ` 3`, conflict naming/Keep Both, migration/local copy rules. |
| Launch baseline | `kestrel.launchBaseline.v1` (Data `LaunchBaseline`) | Preserve cold/warm sample caps and median persistence. |
| Recovery on disk | `Application Support/Kestrel/Recovery/` (fallback temp if support dir unavailable), files `<id>.kestrel-recovery` + `.kestrel-seq`; header v1/v2/v3, writer v3, reader v1–v3; `id = FNV-1a-64(key)`; payload raw bytes; caps 64 entries / 256 MiB | Use `KestrelProject.RecoveryStore`/`CoreRecoveryStore` wrapper; preserve v1–v3 compatibility, header digest/seq/prune race behavior, `save(key:targetPath:payload:)` currently records `savedFingerprint: nil`. |
| Editor file save | Atomic sibling temp `.kestrel-tmp-*` + fsync + rename via `AtomicFileWriter` / Scratchpad `NSFileCoordinator`; disk fingerprint mtime+size | Preserve permissions/read-only refusal/symlink semantics as currently tested by `FileBrowserTests`; decide explicitly before switching encoding/loader (see §7). |

### 4.4 Exact keyboard shortcuts / dialogs to preserve

- Viewer/window actions: `⌘S` save, `⌘⇧J` open Scratchpad, `⌘⇧N` new window, `⌘R` run,
  `⌘B` build, `⌘U` test, `⌘⇧R` rerun last, `⌘⇧P` command palette, `⌘P` go to file, `⌘,` settings,
  `⌘J` toggle run panel, `⌘F` find, `⌘G` find next, `⌘⇧G` find previous, `⌘⇧F` project search,
  `⌘1`–`⌘9` select tab, `⌘]` next tab, `⌘[` previous tab, `⌘W` close tab (dirty confirm),
  `⌘X/C/V/Z/⇧Z/A`, arrows/alt-arrows/home/end/page/delete/backspace per `EditorKeyCommands`,
  `⌃G/⌃⇧G/⌃Up/⌃Down` accessibility jumps, `⌘+/⌘=/⌘−/⌘0` font size (11–28), plus
  `EditorKeyCommands` full table; Vim routes plain/shift/ctrl/alt and Esc/Ctrl-[ (Caps Lock->Esc).
- Alerts/sheets exact titles/buttons/messages:
  - `"Close Without Saving?"`: `Close Without Saving` (destructive), `Cancel`.
  - `"Unsaved Changes"`: `Save & Switch`/`Save & Close`, `Switch Without Saving`/`Close Without
    Saving` (destructive), `Cancel`; message from `workspaceSwitchMessage`.
  - `"Delete Item?"`: `Delete` (destructive), `Cancel`; message `deleteConfirmationText`.
  - `"File Changed on Disk"` save conflict: `Overwrite Disk Version` (destructive), `Reload Disk
    Version`, `Cancel`.
  - `"File Changed on Disk"` external conflict: `Reload Disk Version` (unless deleted), `Keep Both`
    (Scratchpad non-deleted), `View Diff`, `Save Again to Scratchpad` (Scratchpad deleted),
    `Discard & Close Tab` (destructive, deleted), `Keep Mine` (cancel).
  - `"Conflicting Version in iCloud"`: `Keep Mine`, `Use Other`, `Keep Both`, `Later` (cancel).
  - Recovery sheet title `"Recover Unsaved Changes"`; intro text; rows with `Restore`/`Discard`;
    toolbar `Discard All` (destructive), `Done`; `.medium/.large` detents; interactive dismiss
    disabled; empty -> hide.
  - External diff sheet `ExternalChangeDiffView`: `Keep Mine` (cancel), `Reload Disk Version`
    (destructive, omitted if file deleted), presentation detents medium/large; diff row labels
    `Added in your buffer: …`, `Only on disk: …`, context text.
  - File name prompt `FileCreationRequest` titles `New File`/`New Folder`, submit `Create`; rename
    `Rename`; validation duplicate message; `.height(260)` detent; `Name`/`Cancel` labels/ids.
  - Workspace error alert `"Workspace"` with `OK`; exact error copy from tests/sources.
  - Sheet titles/detents: sidebar sheet `Done` toolbar + `.medium/.large`; workspace picker;
    remote picker/search/completions/vimrc importer; task picker; command palette; quick open;
    settings `Done`; remote hosts `Done`; host-key prompt `Cancel`/`Trust` with identifiers
    `remote.hostKey.cancel`/`.trust`.

---

## 5. Test gates and exact commands

### 5.1 Commands (do not run heavy gates in S4-P docs task)

```sh
# Fast package gate (authoritative local gate; run under shlock for heavy batches)
shlock -f /tmp/kestrel-shell-gate.lock -p $$   # in a wrapper shell, then:
swift test --package-path Packages/KestrelEngine
swift test --package-path Packages/KestrelRemoteDaemon
# Focused examples:
swift test --package-path Packages/KestrelEngine --filter KestrelEditorTests
swift test --package-path Packages/KestrelEngine --filter KestrelTextTests

# Regenerate project after any project.yml/package change (never commit generated files)
xcodegen generate

# App device build (needs device XCFramework slice; current handoff checked-in slice is device-only)
xcodebuild build -project Kestrel.xcodeproj -scheme Kestrel \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO

# App simulator unit tests (needs simulator XCFramework slice; see handoff backup/restore commands)
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination 'platform=iOS Simulator,id=<UDID>' -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests
# Focused suite(s): append -only-testing:KestrelTests/<SuiteName> for each suite; e.g.
#   -only-testing:KestrelTests/EditorTextInputTests -only-testing:KestrelTests/FoldsTests
# Migrated oracle suites focused count (merged PR #147): 82 tests total =
#   -only-testing:KestrelTests/FindReplaceTests (35)
#   -only-testing:KestrelTests/KestrelCoreTests (7)
#   -only-testing:KestrelTests/SyntaxHighlightTests (28 class tests; separate
#     SyntaxHighlightRenderTests adds 1 in same file)
#   -only-testing:KestrelTests/UnsavedChangesTests (12)

# Serial UI smoke + accessibility audit
xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
  -destination 'platform=iOS Simulator,id=<UDID>' -configuration Debug \
  CODE_SIGNING_ALLOWED=NO -only-testing:KestrelUITests -parallel-testing-enabled NO

# Release benchmark gate (host runner; device perf gate separate, see U5/§7.11)
scripts/swift-rewrite-bench-gate.sh [--filter NAME] [--baseline FILE]

# Licenses / hygiene
scripts/check-vendored-licenses.sh
```

Simulator slice precondition (from handoff): back up device slice to a temp dir, run
`KESTREL_CORE_SIM_ONLY=1 scripts/build-core-xcframework.sh`, run simulator tests, then restore
device slice and remove temp backup. **Base `710618d` counts:** engine package 1,844 XCTest methods
+ 599 Vim corpus; daemon package 4 tests; simulator `KestrelTests` 836 passed + 1 existing skip;
`KestrelUITests` 3/3; device build succeeds. **In-flight/merged deltas (not base baselines):** PR
#147 merged at `6522db2` (oracle suites migrated; focused four-class simulator count 82; no new test
methods, intentional native differences per §1.6); PR #145 adds 17 app tests
(`MetalEditorDirectRendererTests`, head `60c7935`, merged after independent re-review and simulator gate); PR #146 adds 56 engine tests (`KestrelGitTests` 247 total, reviewed-head engine gate 1,900). Record combined counts only after integration.

### 5.2 Per-stage suite matrix

| Stage | Focused app suites (base counts; PR #145 `MetalEditorDirectRendererTests` 17 merged at `60c7935`) | Package/UI/device gates |
|---|---|---|
| U0 | (none app; build unchanged) | `KestrelEditorTests`, `KestrelTextTests`, `KestrelRenderTests`, `KestrelBufferTests`, `KestrelSyntaxTests`, `KestrelVimTests` if touched; full `KestrelEngine` package (base 1,844 + 599; merged #149/#146 elevate the reviewed baselines per ledger) |
| U1 authority/input | `EditorTextInputTests` 22, `FoldsTests` 37, `FindReplaceTests` 35, `SyntaxHighlightTests` 28 (+1 render), `VimUITests` 79, `UnsavedChangesTests` 12, `LargeFileTests` 24, `SceneLogicTests` 17, `EditorPolishTests` 27, `FileBrowserTests` 32, `WorkspaceTests` 16, `LaunchPerformanceTests` 19, `RenderLogicTests` 23, `KestrelCoreTests` 7 | engine package full; app device build; serial `KestrelUITests` all 3 |
| U2 renderer (integrate #145 + U0-CoreText) | `MetalEditorDirectRendererTests` 17 (merged #145 head `60c7935`), `MetalEditorRenderTests` 5, `RenderLogicTests` 23, `DisplayListCodecTests` 7, `ThemeFontSettingsTests` 34, `SyntaxHighlightTests` 28 (+1 render) | package `KestrelRenderTests`/`KestrelEditorTests`/`KestrelTextTests`; `xcodegen generate` for #145 files; device build; simulator Metal gate when slice available; `KestrelSmokeTests` visual smoke |
| U3 touch/a11y/fallback | `TouchSelectionTests` 36, `PointerSupportTests` 28, `AccessibilityTests` 36, `LargeFileTests` 24, `ThemeFontSettingsTests` 34, `EditorPolishTests` 27, `EditorTextInputTests` 22, `FoldsTests` 37 | serial `KestrelUITests` all 3 (strict audit); device build |
| U4a sidebar/workspace/scratchpad | `FileBrowserTests` 32, `WorkspaceTests` 16, `ScratchpadSidebarTests` 31, `ScratchpadHotActionTests` 14, `ScratchpadIntentTests` 8, `ScratchpadStoreTests` 20, `SceneLogicTests` 17 | device build; UI Smoke + ScratchpadJourney + Folds (all 3) |
| U4b shell chrome/find/search/quick open | `FindReplaceTests` 35, `ProjectSearchTests` 14, `EditorToolbarPolicyTests` 9, `EditorPolishTests` 27, `SceneLogicTests` 17, `ThemeFontSettingsTests` 34, `AccessibilityTests` 36, `SyntaxHighlightTests` 28 (+1 render) | device build; UI all 3 |
| U4c run/tasks/source control | `RunProblemDisplayTests` 21, `RunConfigTests` 13, `TaskRunnerTests` 45, `CoreTaskRunnerTests` 26, `SourceControlTests` 26 | device build; UI Smoke (+ Folds if shared toolbar/sidebar changed) |
| U4d remote/settings/Vim/unsaved | `RemoteTests` 21, `RemoteWorkspaceTests` 45, `SSHRemoteFrameChannelTests` 18, `ThemeFontSettingsTests` 34, `EditorPolishTests` 27, `VimUITests` 79, `UnsavedChangesTests` 12, `AccessibilityTests` 36 | device build; UI all 3 |
| U5 UIKit host flip | full `KestrelTests` (base 836; #145 +17 merged), focus `SceneLogicTests` 17, `EditorToolbarPolicyTests` 9, `LaunchPerformanceTests` 19, `LargeFileTests` 24, `AccessibilityTests` 36, `ThemeFontSettingsTests` 34, `VimUITests` 79, `UnsavedChangesTests` 12 | `xcodegen generate`; engine + daemon packages (base counts + in-flight deltas noted); device build; serial `KestrelUITests` 3/3; license script; Release iPad Air 4 median-of-5 cold/warm + `InputToPresent`/60 Hz gate; `scripts/swift-rewrite-bench-gate.sh` |
| U6 verification/S11 gating | full `KestrelTests` including migrated #147 suites (82 focused; 836 base + #145 17 merged); no oracle migration work | full local gate + package gates (base + in-flight) + license script + device perf/bench evidence; leave all S11 artifacts/deletions to approved PR |

---

## 6. Ownership / parallel conflict boundaries

Use one worktree per workstream; merge order is dependency-driven. Files with multiple concerns must
have a single primary owner until their stage lands.

| Owner | Owned paths | Do not edit concurrently |
|---|---|---|
| **Engine seam owner** (U0) | `Packages/KestrelEngine/Sources/KestrelEditor/**`, `KestrelText/**`, `KestrelRender/**`, `KestrelBuffer/**`, `KestrelSyntax/**`, `KestrelVim/**`, matching package tests | App shell (`Sources/Kestrel/**`), `project.yml`, generated project/Info.plist; only additive engine APIs requested by app owners |
| **U0-CoreText/layout workstream (PR #149 + #151 layout facade + #152 overlay seam + #153 per-face identity merged; #154 adopted them in the direct renderer/atlas)** | CoreText-shaped frame glyphs/face identity in `Packages/KestrelEngine/Sources/KestrelText/**` + `KestrelEditor/Frame.swift`, layout/hit-test facade (`EditorLayout.swift`), and overlay/theme/damage seam (`EditorFrameOverlay.swift`, `EditorFrameDamage.swift`) | Do not mark complete without live-view per-face/layout/overlay adoption and app overlay/layout parity; coordinate with renderer owner for damage/palette adoption and with U1/U3 surface owners |
| **Document authority owner** (U1) | `Sources/Kestrel/Editor/Native/**` (new), `Sources/Kestrel/Scenes/EditorWindowModel.swift`, `Sources/Kestrel/Editor/Render/MetalEditorRepresentable.swift`, `Sources/Kestrel/Search/FindReplaceViewModel.swift`, `Sources/Kestrel/Bridge/CoreFindEngine.swift` callers, `Sources/Kestrel/Scenes/EditorWindowView.swift` model wiring only, tests `SceneLogicTests`/`UnsavedChangesTests`/`LargeFileTests`/`FileBrowserTests`/`WorkspaceTests`/`EditorPolishTests` model sections | `MetalEditorView` renderer internals, feature chrome views (until U4), engine package (U0 owners); coordinator moves `CoreExternalClassifier` out of `KestrelEditorHandle.swift` before retirement |
| **Editor surface/input owner** (U1/U3) | `Sources/Kestrel/Editor/Render/MetalEditorView.swift`, `MetalEditorTextInput.swift`, `Editor/Input/**`, `Editor/Folds/**`, `Editor/Vim/**`, `Editor/Touch/**`, `Editor/Pointer/**`, `Editor/LargeFile/**`, `Editor/SmoothScroll.swift`, `Accessibility/**`, tests `EditorTextInputTests`/`FoldsTests`/`TouchSelectionTests`/`PointerSupportTests`/`AccessibilityTests`/`VimUITests`/`FindReplaceTests` view portions | Renderer files (U2/#145 owner), `EditorWindowModel.swift` (authority owner), chrome panels |
| **Renderer owner** (U2, merged PR #145 + #154 per-face adoption) | PR #145 + #154 files: `Sources/Kestrel/Editor/Render/MetalEditorRenderer.swift`, `MetalEditorGlyphAtlas.swift`, `MetalEditorShaders.metal`, `Tests/KestrelTests/MetalEditorDirectRendererTests.swift`; legacy `MetalDisplayListRenderer.swift`, `GlyphAtlas.swift`, renderer portions of `MetalEditorView` frame loop (coordinate with surface owner), tests `MetalEditorRenderTests`, `RenderLogicTests`, `DisplayListCodecTests` | Engine package / CoreText seam (U0-CoreText owner), `NativeEditorDocument`, input/touch/accessibility files, chrome, generated project |
| **Git transport owner** (PR #146 smart-HTTP fetch + PR #159 local transport + PR #161 smart-HTTP push/pull/auth + PR #164 SSH transport merged, S9) | `Packages/KestrelEngine/Sources/KestrelGit/{Protocol,PackIngest,HTTPRemoteTransport,LocalRemoteTransport,SSHRemoteTransport,PushSupport,SmartHTTPPushSupport,ObjectStore,Repository,Branch,Transport,RefTransaction}.swift` and `Packages/KestrelEngine/Tests/KestrelGitTests/{HTTPFetchTransportTests,HTTPAuthTransportTests,HTTPPullTransportTests,HTTPPushTransportTests,HTTPPushReportHardeningTests,SSHRemoteTransportTests,HTTPTestSupport,LocalRemoteTransportTests,PackIngestTests,RemoteProtocolFoundationTests,RefPathTraversalTests,FetchHardeningTests,TestHTTPServer}.swift` | App shell chrome (`SourceControl/*` view/controllers owned by chrome/feature owners; S9 shell wiring coordinates through models); no `project.yml`/generated files |
| **UIKit window/chrome owner(s)** (U4/U5) | New controllers under `Sources/Kestrel/Scenes/` (except `EditorWindowModel`), `Sources/Kestrel/Search/*ViewController*`, `Workspace/*ViewController*`, `Tasks/*ViewController*`, `SourceControl/*ViewController*`, `Remote/*ViewController*`, `Settings/*ViewController*`, `Commands/*ViewController*`, `Editor/Vim/Vim*View*Controller*`, `Scenes/ExternalDisplay*`; plus the corresponding SwiftUI views only when deleting them. U4pane pre-extraction of `EditorWindowView.swift` has one owner before U4a–d split | `NativeEditorDocument`, engine package, renderer files, `MetalEditorView` input/touch internals; coordinator flips root only after U4 sub-PRs; U4a–d must not concurrently edit monolithic `EditorWindowView.swift` |
| **Feature logic agents** (search/tasks/source-control/remote/workspace/scratchpad) | Their feature folders (`Search/FindReplaceEngine`, `ProjectSearch`, `Tasks`, `SourceControl`, `Remote`, `Workspace`, `Scratchpad`, `Commands`, `Settings` logic not views) | View files owned by chrome owner while UI migration is in flight; coordinate via existing model APIs/tests |
| **Coordinator / integration** | `project.yml`, generated `Kestrel.xcodeproj`/`Info.plist` (never commit generated files), `docs/swift-rewrite-test-ledger.md`, `docs/swift-rewrite-handoff.md`, merge conflict resolution, full gate | Individual feature implementations; S11 deletions require Will’s approval |

Shared-file rules: `EditorWindowView.swift` and `EditorWindowModel.swift` are contention hotspots;
sequence U1 authority owner first, then U4 sub-PRs touch only the relevant pane/sheet code and
delete SwiftUI files only in U5 after all panels moved. `MetalEditorView.swift` changes from U1,
U2, and U3 must merge in that order or coordinate via separate extension files and protocol files
(`EditorFrameSource` / delegate) so renderer and input owners touch disjoint files. `Tests/KestrelTests/*`
shared across stages: each stage owns only its listed suites; if a behavioral helper move is needed,
land it in an earlier PR with tests green before later suites depend on it.

---

## 7. Unresolved blockers / decisions (do not invent answers)

1. **Geometry/U3 gap after live direct-path wiring (#162 merged; PR #145/#149/#151/#152/#153/#154):
   ** `LiveEditorFrameSource` now calls the engine CoreText per-face frame path with
   `perFaceGlyphs: true`, and `MetalEditorView` renders through
   `MetalEditorRenderer`/`MetalEditorVertexEncoder`/`MetalEditorGlyphAtlas` on the live direct
   path (legacy builder/KDL1 retained for direct-init fallback and parity tests). Remaining before
   retiring `EditorFrameBuilder`: migrate geometry/hit-test/content-size/touch/pointer/
   accessibility off shell `EditorFontMetrics`/`EditorFrameBuilder` onto the layout facade (U3),
   support wrap-enabled geometry, rasterize bitmap/color emoji, and harden the single-page atlas/
   rasterizer. Default engine `.frame`/KDL1 paths still emit Monospace scalar glyph IDs.
2. **Vim single-document authority:** `KestrelVim.VimState` owns an independent mutable buffer and
   current shell does full-text/diff sync via `VimBridge`/`VimController`. Architecture §6.7 calls
   for deleting the standalone handle + full-text snapshot/diff loop. Decide whether U0 adds an
   Editor-backed Vim action/session API (largest engine change) or whether a documented versioned
   single-writer adapter is acceptable as an explicit U1 exit exception; until resolved, `VimBridge`
   cannot be removed and the “one document authority” claim has a documented Vim mirror exception.
   Preserve or explicitly change current NUL-refusal fallback behavior (`fallBackToPlainSwiftEditing`
   and tests). Do not delete it silently.
3. **Coordinate units:** shell/tests currently use Swift `Character` (grapheme) indices while
   `KestrelBuffer`/`KestrelEditor` use Unicode scalar offsets. `Buffer.charToUTF16`/`utf16ToChar`
   snap only UTF-16 surrogate pairs; they do **not** snap combining/flag/ZWJ grapheme clusters.
   `KestrelText`/layout clusters via the U0 layout seam own grapheme/midpoint/tab/line-break
   snapping. Need a staged migration (planners, diagnostics/symbols, reveal/find requests, Vim
   converter, tests) with surrogate/flag/combining/CRLF/mixed-line-ending parity tests. Do not treat
   Character and scalar offsets interchangeably or attribute grapheme snapping to `Buffer`.
4. **Saved-baseline absence and composition transactions:** `Editor` currently always has a saved
   fingerprint and always records undo on `applyReplaceRange`. Need additive engine APIs (or an
   explicitly tested facade design) for imported/restored carried-text dirty docs
   (`savedText == nil`): no-baseline external verdicts must be identical buffer/disk → `.unchanged`,
   differing disk → `.conflict`, missing disk → `.deleted`; `reseed` must clear/re-establish baseline
   per §2.3 (clean reload and recovered-with-readable-disk establish baseline; carried-text dirty
   restore and recovered-missing/unreadable-disk clear it after reseed). Recovered entries use the
   current disk text as baseline whenever readable, preserving the pinned `.localOnly` verdict.
   Large-file version-only dirty tests must be preserved. IME marked-text preview/cancel/one-undo-
   commit API also needed before U1 can preserve all `UnsavedChangesTests` and
   `EditorTextInputTests` assertions.
5. **`@SceneStorage` → UIKit restoration migration:** main SwiftUI `EditorWindowView` stores
   restoration JSON in `@SceneStorage("kestrel.editor.restoration")`; main scenes do **not** today
   write `kestrel.editorScene.<id>` defaults (only `ExternalDisplaySceneDelegate` writes
   `.externalDisplay` and `NSUserActivity`). SwiftUI scene storage is system-managed. Do one of:
   (a) in the last SwiftUI release, add write-through persistence of main-scene restoration into
   the per-scene `UserDefaults` key (and user activity) while still reading `@SceneStorage`; or
   (b) get explicit product approval for one-time loss of old scene restoration. Do not assume main
   scenes already write per-scene defaults. Include `stateRestorationActivity(for:)` /
   `scene(_:continue:)` handling and tests for restoration + `FileReference` activities; also
   verify how `openWindow(id:value:)`/`WindowGroup(for: FileReference.self)` encodes `FileReference`
   into `NSUserActivity` so drag-out/new-window compatibility is preserved or migrated.
6. **Loading/saving encoding behavior:** current shell full-text loader is strict UTF-8 + bounded
   lossy preview + `AtomicFileWriter`; `KestrelBuffer.Buffer.load/toBytes` supports encoding
   sniffing/BOM/UTF-16/32/lossy replacements and was designed as the engine contract. Decide whether
   S4 preserves current shell strict behavior (and tests) first or deliberately migrates to
   `Buffer.load`/`toBytes` with new/updated tests; do not silently change rejection/save bytes or
   recovery payload framing. Recovery store writes `savedFingerprint: nil` today; preserve unless
   explicitly changed.
7. **Large-file/shell caps vs engine policy:** preserve current 512 KiB syntax/find cap, 2,000
   highlight ranges, 100,000 matches, 8/4/2 MiB memory tiers, 32 MiB preview-only/512 KiB preview,
   2,000 Quick Open files, 5 MB project-search skip, and ordering rules. Engine large-file policy at
   8 MiB (viewport-only highlighting) conflicts with current shell syntax cap; choose deliberately
   later, don’t silently adopt engine policy in S4.
8. **XCUITest identification of UIKit controls:** verify early that `UIBarButtonItem`/`UIMenu`
   identifiers, labels, and `isSelected` states surface identically to SwiftUI under XCUITest (if
   not, use custom-view controls with explicit `accessibilityIdentifier` and preserve hierarchy).
   The strict `performAccessibilityAudit` smoke test allows no filtered issues; UIKit font/hit-target/
   label structure must be validated (44pt targets, Dynamic Type fonts on `UILabel`s, combined vs
   containing elements, labels on text not containers).
9. **`project.yml`/generated project ownership and app package products:** integrating PR #145
   renderer files, linking `KestrelRender` (and likely `KestrelText`), and U5 UIKit scene
   configuration require coordinator edits to `project.yml` and running `xcodegen generate` after
   each change (never commit generated `Kestrel.xcodeproj`/`Info.plist`). Keep Info.plist scene keys
   tested by `SceneLogicTests`. #145’s `.metal` and test files are discovered by the existing path
   sources on `xcodegen generate`; no per-file `project.yml` entries are needed.
10. **C-ABI oracle / S11 (oracle migration already merged in #147):** #147 (`6522db2`) migrated
    `FindReplaceTests`, `KestrelCoreTests`, `SyntaxHighlightTests`, `UnsavedChangesTests` onto native
    Swift APIs; none reference `KestrelEditorHandle` anymore, and focused simulator count is 82
    (35+7+28+12; separate `SyntaxHighlightRenderTests` = 1 more file method). Do not redo oracle
    migration. **Resolved in #168:** `CoreExternalClassifier` moved to
    `Editor/Native/CoreExternalClassifier.swift` and production classification uses direct
    `NativeEditorDocument.checkExternalChange`; the bridge file itself remains intact until approved
    S11 removal. No approved S11 deletion of `core/`,
    `Frameworks/KestrelCore.xcframework`, `Bridge/KestrelEditorHandle.swift`, or C ABI dependency
    from `project.yml` in S4. Preserve `KestrelCore.swift` lazy inspector version behavior until
    deliberate cleanup/S11; preserve intentional #147 native differences (Blood fallback accepted;
    unknown bare json stateless/plain/clears prior highlights).
11. **Performance/device validation:** merged PR #145 (head `60c7935`, 17/17 simulator tests green)
    makes no input→photon or zero-allocation perf claims; `MetalEditorRenderTests` 60-line
    encode budget currently measures the legacy KDL1 encode path on host. Architecture §8 requires
    direct frame build + vertex/Metal encode budget and Release device measurements on primary iPad
    Air 4: median-of-5 cold launch to editable (<400 ms) and warm (<150 ms); `InputToPresent` p50/p99
    + 60 Hz scroll/dropped-frame gate (120 Hz only reported on ProMotion hardware if available);
    runner `scripts/swift-rewrite-bench-gate.sh` (Release `KestrelEngineBench`, budgets + optional
    `--baseline` >5% regression gate). Simulator numbers are diagnostics only; report actual gaps,
    don’t invent product decisions or claim device gate from simulator.

---

## 8. Suggested dispatch batches (after coordinator confirms §7 decisions)

1. **Batch A (live-view integration + app adoption):** merged PR #149 supplies the direct glyph
   path, PR #150 the baseline/IME seams, PR #151 the layout/hit-test/document-line facade, PR #152
   the frame overlay/theme/damage seam, PR #153 the per-face glyph identity seam, and PR #154 the
   direct renderer/atlas per-face adoption (`5a08e29`, 23 direct-renderer tests). Wire the live
   `MetalEditorView`/frame source onto the direct CoreText/overlay/layout path with
   `perFaceGlyphs` enabled, then continue U1/U2 document/input/chrome adoption.
2. **Batch B (authority + surface):** U1 document authority/input/model cutover (including U0 layout
   seam adoption, `MetalEditorRepresentable`/`FindReplaceViewModel`, Vim conditional decision,
   saved-baseline/NUL behavior) with tests and UI smoke; then U3 touch/pointer/accessibility/
   large-file/fallback using the layout seam. Renderer U2 integration merges after U0-CoreText and
   U1/U0 contract or alongside on disjoint files.
3. **Batch C (parallel UIKit chrome):** after one-owner U4pane pre-extraction of monolithic
   `EditorWindowView.swift`, U4a sidebar/workspace/scratchpad, U4b shell/find/search/quick open, U4c
   run/tasks/source-control, U4d remote/settings/Vim/unsaved sheets can be parallel worktrees with
   the ownership table in §6; each embeds its UIKit controller under the temporary SwiftUI root and
   runs its focused suites + affected UI tests; mount-point edits merge serially.
4. **Batch D:** U5 UIKit scene/window flip (moving/merging existing `KestrelAppDelegate`, no
   duplicate class) + restoration/write-through migration + startup/perf (Release iPad Air 4
   median-of-5 cold/warm, InputToPresent/60 Hz, bench gate script, `xcodegen generate`) + final
   SwiftUI removal; then U6 verification/S11 gating (oracle migration already merged in #147;
   `CoreExternalClassifier` relocated in #168; preserve all S11 artifacts for Will’s explicit
   approval).
