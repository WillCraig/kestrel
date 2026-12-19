import XCTest

/// Issue #741 shell slice S: usable editor-owned folds in the running
/// app. Launches into the seeded UI-test workspace, opens the
/// deterministic `folds.java` fixture, closes the `alpha` method body
/// fold with Vim `zc`, verifies the placeholder/hidden-row state and
/// cursor via the editor's accessibility value, navigates `j`/`k`
/// across the closed fold without landing on a hidden line, reopens
/// with `zo`, and checks search inside a closed fold reveals it.
final class FoldsUITests: XCTestCase {
    private var app: XCUIApplication!
    private var editor: XCUIElement!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "--kestrel-uitest-workspace",
            "--kestrel-uitest-reset-state",
        ]
    }

    override func tearDownWithError() throws {
        app = nil
        editor = nil
    }

    func testFoldCloseNavigateOpenAndSearchReveal() throws {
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
        // Focus and park at line 1, column 1 without recording a jump.
        typeKeys("99k0")
        assertEditorLocation(line: 1, column: 1)
        attach("01-folds-open")

        // Move to line 2 (`static int alpha... {`) and close the
        // method-body syntax fold with core-owned `zc`.
        typeKeys("j")
        assertEditorLocation(line: 2, column: 1)
        typeKeys("zc")
        XCTAssertTrue(
            waitUntil(timeout: 5, condition: {
                self.editorValue().contains("Fold, 5 lines hidden.")
            }),
            "zc should close the 5-line alpha fold and report it: value=\(editorValue())")
        assertEditorLocation(line: 2, column: 1)
        attach("02-fold-closed")

        // `j` crosses the closed fold to the next visible line (line 8,
        // the blank line after `}`), never resting on hidden lines 3–7.
        typeKeys("j")
        assertEditorLocation(line: 8, column: 1)
        XCTAssertFalse(editorValue().contains("Fold,"),
                       "the line after a closed fold is visible: value=\(editorValue())")
        attach("03-after-j")

        // `k` returns to the closed fold header (line 2), still folded.
        typeKeys("k")
        assertEditorLocation(line: 2, column: 1)
        XCTAssertTrue(editorValue().contains("Fold, 5 lines hidden."),
                      "fold stays closed after navigating: value=\(editorValue())")

        // `zo` reopens it: hidden lines are visible again and the fold
        // indicator state is gone from the accessibility value.
        typeKeys("zo")
        XCTAssertTrue(
            waitUntil(timeout: 5, condition: {
                !self.editorValue().contains("Fold,")
            }),
            "zo should reopen the fold: value=\(editorValue())")
        attach("04-fold-open")

        // Close again and search for text hidden inside the fold: a
        // class-B search landing reveals the fold and lands on the
        // match line (`int b = a * 2;` is line 4).
        typeKeys("zc")
        XCTAssertTrue(
            waitUntil(timeout: 5, condition: {
                self.editorValue().contains("Fold, 5 lines hidden.")
            }),
            "second zc should close the fold again: value=\(editorValue())")
        typeKeys("/int b")
        app.typeText("\n")
        XCTAssertTrue(
            waitUntil(timeout: 5, condition: {
                !self.editorValue().contains("Fold,")
            }),
            "search landing inside the closed fold should reveal it: value=\(editorValue())")
        assertEditorLocation(line: 4, column: 9)
        attach("05-search-revealed")
    }

    // MARK: - Helpers

    /// Feeds keys one character at a time: a multi-character `typeText`
    /// call is routed as one dictation insertion (ignored in Normal
    /// mode), while hardware typing delivers one key at a time.
    private func typeKeys(_ keys: String) {
        for character in keys {
            app.typeText(String(character))
        }
    }

    private func editorValue() -> String {
        (editor.value as? String) ?? ""
    }

    private func assertEditorLocation(
        line: Int, column: Int, timeout: TimeInterval = 10,
        file: StaticString = #filePath, mainLine: UInt = #line
    ) {
        let expected = "Line \(line), column \(column)"
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if editorValue().contains(expected) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail(
            "expected editor caret at \(expected), value=\(editorValue())",
            file: file, line: mainLine)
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
