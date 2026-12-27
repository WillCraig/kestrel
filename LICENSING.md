# Licensing stance

Kestrel is **MIT-licensed** so it can ship on the App Store and be embedded freely.

## Zed: ideas yes, code no

Zed (zed-industries/zed) is GPL-3.0 / AGPL-3.0. We study its *published design* — GPUI's
retained display list, the SumTree rope with anchors, tree-sitter syntax maps, multibuffers,
the LSP store, and remote development over SSH with a headless server — and we re-derive
our own designs from first principles.

- **Do not copy, translate, or paraphrase Zed source code**, tests, grammars-config, or
  query files into this repository. Do not paste Zed code into prompts used to generate code here.
- Reading Zed docs, blog posts and talks for ideas is fine. Cite them in design notes.
- If a PR looks derived from Zed (or any GPL/AGPL source), it will be closed.

## Dependencies

Only permissive licenses: MIT, Apache-2.0, BSD-2/3, ISC, Zlib, Unicode-3.0, MPL-2.0 (file-level,
case by case). No GPL, LGPL, AGPL or SSPL dependencies. `scripts/check-vendored-licenses.sh`
enforces the vendored-tree-sitter provenance and license-marker rules.

Preferred building blocks: our own Swift engine (`Packages/KestrelEngine`: rope buffer,
tree-sitter syntax via the vendored C grammars, git, LSP, SSH/remote), Metal rendering.

Tree-sitter query files (`highlights.scm` etc.) must come from MIT/Apache grammar repos or be
written here — never from Zed's `languages/` directory.

## Bundled fonts

OpenMono (https://openmono.com, anomalyco/openmono v1.002) is bundled as an
optional editor font under `Sources/Kestrel/Resources/Fonts/OpenMono/`. It is
licensed under the SIL Open Font License 1.1; the unmodified `OFL.txt` ships
alongside the font files and in the app bundle. The default editor font remains
SF Mono.
