# Kestrel

The fastest, most complete code editor for iPad. MIT licensed.

This repo is the **iPadOS app shell** (SwiftUI/UIKit, Metal). The engine — rope buffer, editing,
tree-sitter syntax, LSP, git, search, Vim mode and the `kestrel-remote` daemon — lives in
**[WillCraig/kestrel-core](https://github.com/WillCraig/kestrel-core)** and is linked through a C ABI.

Languages: Swift, Blood, Rust, C++, C, Python, TypeScript. Builds, runs, tests and language
servers execute on a remote Mac or Linux host over SSH.

## Build

```sh
brew install xcodegen
xcodegen generate
open Kestrel.xcodeproj
```

CI builds for the iOS Simulator on GitHub-hosted `macos-latest` with `CODE_SIGNING_ALLOWED=NO`.

## Status

Scaffold. The bridge (`Sources/Kestrel/Bridge`) is a Swift placeholder; linking the Rust
xcframework is tracked in the issues. Workspaces (`Sources/Kestrel/Workspace`) open any
folder from Files via the document picker, persist security-scoped bookmarks with stale
recovery and a recents list, browse real folder contents, and edit/save text files in the
opened folder. See kestrel-core's ARCHITECTURE.md and CONTRIBUTING.md —
the same agent rules (issue first, `gh issue develop`, `Closes #N`, no Zed code) apply here.
UI changes need simulator screenshots in the PR and XCUITest coverage.

License: MIT. See LICENSING.md.
