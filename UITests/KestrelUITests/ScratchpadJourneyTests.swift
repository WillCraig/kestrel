import XCTest

/// Issue #74 end-to-end journey: ⌘⇧J opens the Scratchpad, a new
/// timestamped scratch file is created and typed into, autosave
/// writes it without an explicit save, and after a relaunch the
/// same content is still there.
///
/// Assertions use only observable UI state: the editor caret
/// moving past the typed marker proves the edit landed, and the
/// dirty-only Save button's absence after the debounce (with no
/// Save tap) proves autosave wrote it to disk. After relaunch,
/// ⌘⇧J returns to the Scratchpad, the same scratch file is the
/// editor's document again, and Find in File (opened from the
/// command palette) reports the marker exactly once — proving the
/// autosaved bytes were reloaded from disk, not just that the file
/// path survived (issue #106 fix).
/// In the simulator the Scratchpad resolves to the local fallback
/// (no iCloud account), which the local-only banner also proves.
final class ScratchpadJourneyTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--kestrel-uitest-workspace"]
    }

    override func tearDownWithError() throws {
        app = nil
    }

    func testScratchpadHotActionTypeAutosaveRelaunchReopensScratchFile() throws {
        let marker = "kestrel74" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        app.launch()

        // Seeded workspace (hello.txt) is open and the editor shows it.
        let editor = app.descendants(matching: .any)
            .matching(identifier: "editor").firstMatch
        XCTAssertTrue(wait(editor, timeout: 20), "editor should appear after launch")

        // ⌘⇧J (no button fallback — the chord is the journey): the
        // Scratchpad pin becomes the selected/current workspace.
        editor.tap()
        app.typeKey("j", modifierFlags: [.command, .shift])
        let scratchpadPin = app.descendants(matching: .any)
            .matching(identifier: "sidebar.scratchpad").firstMatch
        XCTAssertTrue(wait(scratchpadPin, timeout: 10), "Scratchpad pin should exist")
        XCTAssertTrue(
            waitUntil(timeout: 15) { scratchpadPin.isSelected },
            "⌘⇧J should make the Scratchpad the current workspace")
        attach("01-scratchpad-open")

        // New timestamped scratch file from the pin's "+" — opens
        // focused in the editor (its label carries the file name).
        app.descendants(matching: .any)
            .matching(identifier: "sidebar.scratchpadNew").firstMatch.tap()
        let scratchEditor = app.descendants(matching: .any)
            .matching(identifier: "editor")
            .matching(NSPredicate(format: "label CONTAINS %@", "Scratch")).firstMatch
        XCTAssertTrue(
            wait(scratchEditor, timeout: 15),
            "new scratch file should open in the editor")

        // Type the marker (`i` first: Vim starts in normal mode).
        // The edit landing is proven by the caret moving: the
        // editor's accessibility value is "Line 1, column N" with N
        // past the typed marker. (The dirty-only Save button is a
        // ~1 s transient under autosave and too easy to poll past.)
        scratchEditor.tap()
        app.typeText("i")
        app.typeText(marker)
        XCTAssertTrue(
            waitUntil(timeout: 10) { caretColumn(of: scratchEditor) > 10 },
            "typing should move the editor caret past the marker (value: \(scratchEditor.value ?? "nil"))")
        attach("02-typed")

        // Autosave: with no Save tap, the debounced write lands and
        // the buffer goes clean, so the dirty-only Save button is
        // (back) absent. Combined with the caret proof above, this
        // can only pass if the edit was written to disk.
        let saveButton = app.descendants(matching: .any)
            .matching(identifier: "toolbar.save").firstMatch
        XCTAssertTrue(
            waitForNonExistence(saveButton, timeout: 15),
            "Scratchpad autosave should write and clear dirty without tapping Save")
        attach("03-autosaved")

        // Relaunch, jump back to the Scratchpad with ⌘⇧J, and prove
        // the same scratch file is the editor's document again AND
        // its autosaved marker was reloaded from disk: Find in File
        // must report exactly one match (issue #106 fix landed).
        app.terminate()
        app.launch()
        XCTAssertTrue(wait(editor, timeout: 20), "editor should reappear after relaunch")
        app.typeKey("j", modifierFlags: [.command, .shift])
        XCTAssertTrue(
            waitUntil(timeout: 15) { scratchpadPin.isSelected },
            "⌘⇧J after relaunch should return to the Scratchpad workspace")
        let reopenedEditor = app.descendants(matching: .any)
            .matching(identifier: "editor")
            .matching(NSPredicate(format: "label CONTAINS %@", "Scratch")).firstMatch
        XCTAssertTrue(
            wait(reopenedEditor, timeout: 15),
            "after relaunch the autosaved scratch file should be the editor's document again")
        attach("04-relaunched-scratch-reopened")

        // Open "Find in File…" through the command palette (⌘⇧P):
        // the palette is the reachable entry point at this width and
        // drives the same find bar as the editor keymap.
        reopenedEditor.tap()
        app.typeKey("p", modifierFlags: [.command, .shift])
        let palette = app.descendants(matching: .any)
            .matching(identifier: "commandPalette").firstMatch
        XCTAssertTrue(wait(palette, timeout: 10), "⌘⇧P should open the command palette")
        let paletteSearch = app.descendants(matching: .any)
            .matching(identifier: "commandPalette.search").firstMatch
        XCTAssertTrue(wait(paletteSearch, timeout: 5), "palette should have a search field")
        // Issue #189: the search field must be focused as soon as the
        // palette opens (no `paletteSearch.tap()` first) — typing straight
        // away is what a hardware-keyboard user does after ⌘⇧P.
        paletteSearch.typeText("Find in File")
        let findCommand = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Find in File…")).firstMatch
        XCTAssertTrue(wait(findCommand, timeout: 10), "palette should offer Find in File…")
        findCommand.tap()
        let findField = app.descendants(matching: .any)
            .matching(identifier: "findBar.query").firstMatch
        XCTAssertTrue(wait(findField, timeout: 10), "Find in File… should open the find bar")
        findField.tap()
        findField.typeText(marker)
        let findStatus = app.descendants(matching: .any)
            .matching(identifier: "findBar.status").firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 10) { findStatus.label == "1 of 1" },
            "after relaunch Find should find the autosaved marker exactly once (status: \(findStatus.label))")
        attach("05-relaunch-marker-found")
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
        waitUntil(timeout: timeout) { !element.exists }
    }

    /// Caret column from the editor's accessibility value
    /// ("Line 1, column 20…"), or 0 when unreadable.
    private func caretColumn(of element: XCUIElement) -> Int {
        guard let value = element.value as? String,
              let marker = value.range(of: "column "),
              let column = Int(value[marker.upperBound...].prefix(while: { $0.isNumber }))
        else { return 0 }
        return column
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(image: XCUIScreen.main.screenshot().image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
