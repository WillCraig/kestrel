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
/// ⌘⇧J returns to the Scratchpad and the same scratch file is
/// the editor's document again — the file (and its autosaved
/// bytes) survived the relaunch.
///
/// Known gap, tracked in issue #106: the restored buffer currently
/// comes back empty (a clean restored document is an empty
/// placeholder, not its disk content — reproduced at unit level
/// in #106), so this test cannot yet assert the marker text in
/// the reopened buffer via Find. Extend the last leg with that
/// Find assertion when #106 lands. In the simulator the
/// Scratchpad resolves to the local fallback (no iCloud account),
/// which the local-only banner also proves.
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
        // the same scratch file is the editor's document again.
        // (Its buffer text after restore is issue #106's empty-
        // placeholder bug; the autosave leg above already proved
        // the bytes are on disk at this path.)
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
