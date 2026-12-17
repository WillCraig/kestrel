import XCTest

/// Issue #74 end-to-end journey: ⌘⇧J opens the Scratchpad, a new
/// timestamped scratch file is created and typed into, autosave
/// writes it without an explicit save, and after a relaunch the
/// same content is still there.
///
/// Assertions use only observable UI state, the same way the smoke
/// test does: the dirty-only Save button proves the edit then the
/// autosave (it appears on edit, disappears when the debounced
/// write lands — no Save tap), and the find bar's `N of M` status
/// on a unique marker proves the typed content is present in the
/// reopened document after relaunch. In the simulator the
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

    func testScratchpadHotActionTypeAutosaveRelaunchContentPresent() throws {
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
        // The dirty-only Save button appearing proves the edit
        // landed in the buffer.
        scratchEditor.tap()
        app.typeText("i")
        app.typeText(marker)
        let saveButton = app.descendants(matching: .any)
            .matching(identifier: "toolbar.save").firstMatch
        XCTAssertTrue(
            wait(saveButton, timeout: 10),
            "typing in the scratch file should dirty the buffer (Save appears)")
        attach("02-typed-dirty")

        // Autosave: with no Save tap, the debounced write lands and
        // the buffer goes clean, so the Save button disappears.
        XCTAssertTrue(
            waitForNonExistence(saveButton, timeout: 15),
            "Scratchpad autosave should write and clear dirty without tapping Save")
        attach("03-autosaved")

        // Relaunch, jump back to the Scratchpad with ⌘⇧J, and prove
        // the marker is in the reopened document via Find: `1 of 1`.
        app.terminate()
        app.launch()
        XCTAssertTrue(wait(editor, timeout: 20), "editor should reappear after relaunch")
        app.typeKey("j", modifierFlags: [.command, .shift])
        XCTAssertTrue(
            waitUntil(timeout: 15) { scratchpadPin.isSelected },
            "⌘⇧J after relaunch should return to the Scratchpad workspace")
        attach("04-relaunched")

        app.typeKey("f", modifierFlags: .command)
        let findField = app.descendants(matching: .any)
            .matching(identifier: "findBar.query").firstMatch
        XCTAssertTrue(wait(findField, timeout: 10), "⌘F should open the find bar")
        findField.tap()
        app.typeText(marker)
        let findStatus = app.descendants(matching: .any)
            .matching(identifier: "findBar.status").firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 10) { findStatus.label == "1 of 1" },
            "after relaunch the autosaved marker should be found exactly once (status: \(findStatus.label))")
        attach("05-content-present")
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

    private func attach(_ name: String) {
        let attachment = XCTAttachment(image: XCUIScreen.main.screenshot().image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
