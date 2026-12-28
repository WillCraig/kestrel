import XCTest

/// Issue #2 smoke test: the core daily loop a user performs by hand —
/// launch into a workspace, open a file, edit it, save it, peek at
/// the command palette and Run panel, then jump to the Scratchpad
/// with the ⌘⇧J hot action. One test, run on its own (never in
/// parallel): UI tests in this repo run one at a time.
///
/// The workspace is seeded by the app itself when launched with
/// `--kestrel-uitest-workspace` (Documents/UITestWorkspace/hello.txt
/// in the app container), which is the state the Files folder
/// picker would produce; driving the system picker from XCUITest is
/// not portable to CI.
///
/// Issue #96: this journey is run on an iPad Air (4th generation)
/// simulator (820×1180pt) — the narrower width where the toolbar
/// used to collapse Save into the overflow. CI selects/creates
/// that device explicitly (see .github/workflows/ci.yml). The
/// `--kestrel-uitest-reset-state` argument makes each run start
/// deterministic: the app discards any leftover crash-recovery
/// entries instead of presenting the recovery sheet, and rewrites
/// the seeded file to its canonical contents.
///
/// Screenshots are attached at every stage so a failure (or a
/// reviewer) can judge the real experience, not just green asserts.
final class KestrelSmokeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "--kestrel-uitest-workspace",
            // Issue #96: deterministic reset — no leftover
            // crash-recovery sheet from a previous failed run.
            "--kestrel-uitest-reset-state",
        ]
    }

    override func tearDownWithError() throws {
        app = nil
    }

    func testSmokeLaunchOpenEditSavePaletteRunPanelScratchpad() throws {
        app.launch()

        // Launch + workspace: the seeded folder is open, its file is
        // in the file browser, and the editor shows it.
        let editor = app.descendants(matching: .any)
            .matching(identifier: "editor").firstMatch
        XCTAssertTrue(
            wait(editor, timeout: 20),
            "editor should appear after launch into the seeded workspace")
        let helloRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@",
                                  "Open file hello.txt")).firstMatch
        XCTAssertTrue(
            wait(helloRow, timeout: 10),
            "file browser should list hello.txt from the opened workspace")
        // Issue #96: the reset launch argument must have cleared
        // any crash-recovery state from a previous run — the
        // recovery sheet (non-dismissable) would block the
        // interactions below.
        let recoveryTitle = app.staticTexts["Recover Unsaved Changes"].firstMatch
        XCTAssertTrue(
            waitForNonExistence(recoveryTitle, timeout: 3),
            "reset launch argument should discard leftover recovery entries, not present the recovery sheet")
        attach("01-launch-workspace")

        // Edit: focus the editor and type. Vim is on by default, so
        // `i` enters insert mode first; the Save toolbar button only
        // exists while the buffer is dirty, which proves the edit
        // landed in the document.
        editor.tap()
        app.typeText("i")
        app.typeText(" smoke")
        let saveButton = app.descendants(matching: .any)
            .matching(identifier: "toolbar.save").firstMatch
        XCTAssertTrue(
            wait(saveButton, timeout: 10),
            "editing should dirty the buffer and reveal Save")
        // Issue #96: at iPad Air width (820pt portrait) Save and
        // the key actions must be directly visible in the
        // toolbar — hittable, not folded into the overflow menu.
        XCTAssertTrue(
            saveButton.isHittable,
            "Save should be directly visible in the toolbar at iPad Air width, not in the overflow")
        for identifier in ["toolbar.runMenu", "toolbar.findMenu",
                           "toolbar.commandPalette", "toolbar.goToFile"] {
            let keyButton = app.descendants(matching: .any)
                .matching(identifier: identifier).firstMatch
            XCTAssertTrue(
                wait(keyButton, timeout: 5),
                "\(identifier) should exist at iPad Air width")
            XCTAssertTrue(
                keyButton.isHittable,
                "\(identifier) should be directly visible at iPad Air width, not in the overflow")
        }
        attach("02-edited-dirty")

        // Save: tapping Save writes the file and the button goes
        // away with the dirty state.
        saveButton.tap()
        XCTAssertTrue(
            waitForNonExistence(saveButton, timeout: 10),
            "after saving, the dirty-only Save button should disappear")
        attach("03-saved")

        // Tab shortcuts (issue #81): the ⌘1–⌘9 buttons are hidden
        // from the toolbar, but the shortcuts themselves must
        // still fire. ⌘1 selects the first tab (the starter
        // sample), which the editor's accessibility label proves.
        let tabOneButton = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Tab 1")).firstMatch
        XCTAssertTrue(
            waitForNonExistence(tabOneButton, timeout: 3),
            "hidden tab-shortcut buttons should not appear as toolbar controls")
        app.typeKey("1", modifierFlags: .command)
        let firstTabEditor = app.descendants(matching: .any)
            .matching(identifier: "editor")
            .matching(NSPredicate(format: "label CONTAINS %@",
                                  "solution.py editor")).firstMatch
        XCTAssertTrue(
            wait(firstTabEditor, timeout: 10),
            "⌘1 should select the first tab even though its button is hidden")

        // Command palette (⌘⇧P): opens over the editor, dismisses
        // with its close button (desktop-chrome pass: floating
        // palette, no Cancel chrome; Esc also closes) without
        // changing the document. The shortcut is the driver; the
        // (directly visible, issue #96) title-bar button is the
        // fallback.
        app.typeKey("p", modifierFlags: [.command, .shift])
        let palette = app.descendants(matching: .any)
            .matching(identifier: "commandPalette").firstMatch
        if !wait(palette, timeout: 5) {
            app.descendants(matching: .any)
                .matching(identifier: "toolbar.commandPalette").firstMatch.tap()
        }
        XCTAssertTrue(wait(palette, timeout: 10), "command palette should open")
        attach("04-command-palette")
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Close command palette")).firstMatch.tap()
        XCTAssertTrue(
            waitForNonExistence(palette, timeout: 10),
            "command palette should dismiss with its close button")

        // Run panel via ⌘J (issue #85): the shortcut lives in
        // the editor keymap (plus a hidden toolbar button for
        // non-editor focus), so it must fire here with the
        // editor having been edited in moments ago. No fallback:
        // if ⌘J does not open the panel, the test should fail.
        app.typeKey("j", modifierFlags: .command)
        let runPanel = app.descendants(matching: .any)
            .matching(identifier: "runPanel").firstMatch
        XCTAssertTrue(wait(runPanel, timeout: 10), "⌘J should open the run panel")
        attach("05-run-panel")
        // Issue #82 fix: the panel container no longer shadows
        // its children's identifiers, so the close button is
        // addressable as runPanel.close.
        let closeButton = app.descendants(matching: .any)
            .matching(identifier: "runPanel.close").firstMatch
        XCTAssertTrue(wait(closeButton, timeout: 10), "run panel close button should exist")
        closeButton.tap()
        XCTAssertTrue(
            waitForNonExistence(runPanel, timeout: 10),
            "run panel should close")

        // Issue #96: iPad Air landscape (1180pt) must keep the key
        // toolbar actions directly visible too — check the same
        // buttons are hittable in the toolbar (buffer is clean
        // here, so Save is correctly absent).
        XCUIDevice.shared.orientation = .landscapeLeft
        for identifier in ["toolbar.runMenu", "toolbar.findMenu",
                           "toolbar.commandPalette", "toolbar.goToFile"] {
            let keyButton = app.descendants(matching: .any)
                .matching(identifier: identifier).firstMatch
            XCTAssertTrue(
                wait(keyButton, timeout: 10),
                "\(identifier) should exist in landscape at iPad Air width")
            XCTAssertTrue(
                keyButton.isHittable,
                "\(identifier) should be directly visible in landscape at iPad Air width, not in the overflow")
        }
        attach("06-landscape-toolbar")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(
            wait(editor, timeout: 10),
            "editor should be present again after rotating back to portrait")

        // Scratchpad hot action: ⌘⇧J (the button carries the same
        // shortcut; if a simulator run has no hardware keyboard
        // focus for the chord, fall back to the button so the
        // workspace switch itself is still covered).
        app.typeKey("j", modifierFlags: [.command, .shift])
        // Issue #98: wait for the Scratchpad pin to become the selected
        // workspace (a real state change) rather than matching the
        // always-present "Scratchpad" pin/header text, which let the
        // test move on before the workspace switch and tree load had
        // happened.
        let scratchpadPin = app.descendants(matching: .any)
            .matching(identifier: "sidebar.scratchpad").firstMatch
        if !waitUntil(timeout: 5, condition: { scratchpadPin.isSelected }) {
            // Button fallback: direct in the toolbar at this
            // width; if a future width tier compacts it into
            // the More menu (issue #96), open the menu first.
            let scratchpadButton = app.descendants(matching: .any)
                .matching(identifier: "toolbar.openScratchpad").firstMatch
            if scratchpadButton.isHittable {
                scratchpadButton.tap()
            } else {
                app.descendants(matching: .any)
                    .matching(identifier: "toolbar.moreMenu").firstMatch.tap()
                XCTAssertTrue(
                    wait(scratchpadButton, timeout: 5),
                    "Open Scratchpad should appear in the More menu")
                scratchpadButton.tap()
            }
        }
        XCTAssertTrue(
            waitUntil(timeout: 15, condition: { scratchpadPin.isSelected }),
            "⌘⇧J should make the Scratchpad the current workspace")

        // Issue #98: wait for the switched workspace's root listing to
        // finish loading before auditing (a settled listing is either
        // the empty-folder row or a real workspace entry row), instead
        // of sleeping a fixed interval. The audit's Dynamic Type pass
        // resizes the UI and can re-render the sidebar; auditing while
        // the async tree load is still settling caught transient rows
        // and reported "Dynamic Type font sizes are unsupported" with
        // Element:(null).
        let scratchpadListingSettled = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "identifier == %@ OR label == %@",
                "sidebar.workspace.entry", "Empty folder"))
            .firstMatch
        XCTAssertTrue(
            wait(scratchpadListingSettled, timeout: 15),
            "Scratchpad root listing should finish loading before the audit")
        attach("07-scratchpad")

        // Issue #2 acceptance, enforced strictly since issue #84:
        // the full accessibility audit on the final screen (iOS
        // 17+) with no category let through — sidebar text scales
        // with Dynamic Type, nothing clips at larger sizes,
        // filename/path labels are human-readable sentences, and
        // sidebar action text passes contrast. The shared helper
        // (issue #258) collects every issue into one JSON attachment
        // while keeping the audit strict, so one run reports all
        // issues instead of failing on the first printed line.
        try performStrictAccessibilityAudit(on: app)
    }

    // MARK: - Helpers

    private func wait(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        element.waitForExistence(timeout: timeout)
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return condition()
    }

    private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists {
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !element.exists
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(image: XCUIScreen.main.screenshot().image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
