import XCTest

/// Issue #181: drives the live editor in a real Java document through
/// typed edits, soft-wrap toggle, scrolling and fold close/open, capturing
/// screenshots at each stage so partial/damage redraws can be inspected for
/// stale pixels or caret trails.
final class DamageRedrawUITests: XCTestCase {
    private var app: XCUIApplication!
    private var editor: XCUIElement!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "--kestrel-uitest-workspace",
            "--kestrel-uitest-reset-state",
            "--kestrel-uitest-wrap-toggle",
        ]
    }

    override func tearDownWithError() throws {
        app = nil
        editor = nil
    }

    func testTypeEditWrapToggleScrollAndFoldUnfoldInJavaFile() throws {
        app.launch()
        let initialEditor = app.descendants(matching: .any)
            .matching(identifier: "editor").firstMatch
        XCTAssertTrue(wait(initialEditor, timeout: 20),
                      "editor should appear after launch into the seeded workspace")

        let foldsRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Open file folds.java"))
            .firstMatch
        XCTAssertTrue(wait(foldsRow, timeout: 10),
                      "file browser should list the seeded folds.java fixture")
        foldsRow.tap()

        let foldsEditor = app.descendants(matching: .any)
            .matching(identifier: "editor")
            .matching(NSPredicate(format: "label CONTAINS %@", "folds.java editor"))
            .firstMatch
        XCTAssertTrue(wait(foldsEditor, timeout: 10),
                      "folds.java should open in the editor")
        editor = foldsEditor
        editor.tap()
        app.typeText("G")
        attach("01-open-before-typing")

        // Open a fresh Java line below the class and type a long
        // expression that soft-wraps once wrap is enabled.
        typeKeys("o")
        app.typeText(
            "static int total = alpha(1) + beta(2) + alpha(3) + beta(4) + alpha(5) + beta(6);")
        pressEscape()
        typeKeys("0")
        attach("02-typed-java-expression")

        // Toggle soft wrap through the engine; the view must force a full
        // redraw and paint wrapped rows with no stale lines.
        toggleWrap()
        attach("03-wrap-enabled")

        // Edit the first wrapped visual row in place and type a few chars.
        typeKeys("0i")
        app.typeText("final ")
        pressEscape()
        typeKeys("0")
        attach("04-edited-wrapped-line")

        // Scroll the wrapped document up/down with half-page commands.
        app.typeKey("d", modifierFlags: [.control])
        app.typeKey("d", modifierFlags: [.control])
        attach("05-scrolled-down")
        typeKeys("gg")
        attach("06-scrolled-top")

        // Close and reopen the alpha method fold while wrap is on.
        typeKeys("j")
        typeKeys("zc")
        XCTAssertTrue(
            waitUntil(timeout: 5, condition: {
                self.editorValue().contains("Fold, 5 lines hidden.")
            }),
            "zc should close the alpha fold: value=\(editorValue())")
        attach("07-fold-closed-wrapped")
        typeKeys("zo")
        XCTAssertTrue(
            waitUntil(timeout: 5, condition: {
                !self.editorValue().contains("Fold,")
            }),
            "zo should reopen the fold: value=\(editorValue())")
        attach("08-fold-open-wrapped")

        // Toggle wrap off again and edit once more to prove the full
        // redraw leaves no stale wrapped continuation rows.
        toggleWrap()
        typeKeys("G0i")
        app.typeText("int tail = 7; ")
        pressEscape()
        typeKeys("0")
        attach("09-wrap-disabled-after-edit")
    }

    // MARK: - Helpers

    private func typeKeys(_ keys: String) {
        for character in keys {
            app.typeText(String(character))
        }
    }

    private func pressEscape() {
        app.typeKey("[", modifierFlags: [.control])
        Thread.sleep(forTimeInterval: 0.2)
    }

    private func toggleWrap() {
        app.typeKey("t", modifierFlags: [.command, .option])
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func editorValue() -> String {
        (editor.value as? String) ?? ""
    }

    private func wait(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        element.waitForExistence(timeout: timeout)
    }

    private func waitUntil(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return condition()
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(image: XCUIScreen.main.screenshot().image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
