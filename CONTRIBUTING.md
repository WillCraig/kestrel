# Contributing to Kestrel (app)

Follow [kestrel-core's CONTRIBUTING.md](https://github.com/WillCraig/kestrel-core/blob/main/CONTRIBUTING.md):
issue first, one branch per issue via `gh issue develop N --name <branch>`, `Closes #N` in the PR,
small PRs, tests required, no Zed code.

App-specific:
- Never commit the generated `Kestrel.xcodeproj`; edit `project.yml`.
- UI work: attach simulator screenshots and add/extend XCUITests.
- Engine logic belongs in kestrel-core, not Swift. Swift owns input, text-input protocols, Metal drawing and platform APIs.
