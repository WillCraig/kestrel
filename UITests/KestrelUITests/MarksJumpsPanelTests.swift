import XCTest

/// Issue #187: user-visible `:marks` / `:jumps` panels, exercised
/// end to end on the real app. The app is launched with the same
/// seeded UI-test workspace as the smoke test; in addition to
/// `hello.txt`, the test seam writes a deterministic four-line
/// `marks.txt` fixture (`alpha` / `beta` / `gamma` / `delta`) so
/// mark and jump line/column assertions never depend on a previous
/// run's edits.
///
/// Command output is a read-only list of lines with a Dismiss
/// button — rows are not tappable to jump. Mark jumps (`'a`) and
/// jump-list navigation (`<C-o>` / `<C-i>`) are engine keys; these
/// tests verify the panel rows, the `>` current-entry marker, and
/// the editor's caret line/column (its accessibility value) after
/// each jump. The simulator test host delivers `<C-o>` / `<C-i>`
/// through UIKit key commands, so these assertions also cover the
/// priority fix that lets them reach Vim instead of being consumed
/// as text-editing commands.
final class MarksJumpsPanelTests: XCTestCase {
    private var app: XCUIApplication!
    private var editor: XCUIElement!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "--kestrel-uitest-workspace",
            // Issue #96: discard leftover crash-recovery entries and
            // rewrite the seeded fixtures so runs start deterministic.
            "--kestrel-uitest-reset-state",
        ]
    }

    override func tearDownWithError() throws {
        app = nil
        editor = nil
    }

    // MARK: - Tests

    func testMarksPanelListsSetMarksAndMarkJumpUpdatesCursorAndJumpList() throws {
        launchMarksFixture()

        // Fresh buffer: the panel shows its honest empty state.
        runExCommand("marks")
        XCTAssertTrue(waitForPanel(title: "Marks"), "`:marks` should open the Marks panel")
        attach("01-marks-empty")
        assertPanelLines(["No marks are set yet."])
        dismissPanel()

        // Set mark `a` on beta (line 2) and `B` on gamma (line 3).
        typeKeys("j")
        assertEditorLocation(line: 2, column: 1)
        typeKeys("ma")
        typeKeys("j")
        assertEditorLocation(line: 3, column: 1)
        typeKeys("mB")

        // The panel lists both marks 1-based, sorted by name, with
        // the buffer line as the excerpt.
        runExCommand("marks")
        XCTAssertTrue(waitForPanel(title: "Marks"), "`:marks` should show the set marks")
        attach("02-marks-panel")
        assertPanelLines([
            "B  3  1  gamma",
            "a  2  1  beta",
        ])
        dismissPanel()

        // Mark jump: `'a` moves the engine caret back to beta's
        // first non-blank (line 2, column 1) and records the origin
        // (line 3) as a jump-list entry.
        typeKeys("'a")
        assertEditorLocation(line: 2, column: 1)
        attach("03-after-mark-jump")

        runExCommand("jumps")
        XCTAssertTrue(waitForPanel(title: "Jumps"), "`:jumps` should show the mark jump origin")
        attach("04-jumps-after-mark-jump")
        assertPanelLines(["  1  3  1  gamma"])
        dismissPanel()

        // Dismissing leaves the editor focused and the engine cursor
        // intact: `<C-o>` returns to the recorded origin (line 3).
        pressControl("o")
        assertEditorLocation(line: 3, column: 1)
    }

    func testJumpsPanelTracksSearchAndCtrlOCtrlINavigation() throws {
        launchMarksFixture()

        // Fresh buffer: the jump list starts empty.
        runExCommand("jumps")
        XCTAssertTrue(waitForPanel(title: "Jumps"), "`:jumps` should open the Jumps panel")
        attach("05-jumps-empty")
        assertPanelLines(["The jump list is empty."])
        dismissPanel()

        // Search from line 1 to delta on line 4; the origin (line 1)
        // is recorded on the jump list, and the present carries no
        // `>` marker.
        typeKeys("/delta")
        pressReturn()
        assertEditorLocation(line: 4, column: 1)
        runExCommand("jumps")
        XCTAssertTrue(waitForPanel(title: "Jumps"), "`:jumps` should list the search origin")
        attach("06-jumps-search-origin")
        assertPanelLines(["  1  1  1  alpha"])
        dismissPanel()

        // `<C-o>` steps back to the origin (line 1); the panel marks
        // entry 1 with `>` and now lists the present as entry 2.
        pressControl("o")
        assertEditorLocation(line: 1, column: 1)
        runExCommand("jumps")
        XCTAssertTrue(waitForPanel(title: "Jumps"), "`:jumps` should mark the current entry")
        attach("07-jumps-after-ctrl-o")
        assertPanelLines([
            "> 1  1  1  alpha",
            "  2  4  1  delta",
        ])
        dismissPanel()

        // `<C-i>` steps forward to delta (line 4); the `>` marker
        // moves to entry 2.
        pressControl("i")
        assertEditorLocation(line: 4, column: 1)
        runExCommand("jumps")
        XCTAssertTrue(waitForPanel(title: "Jumps"), "`:jumps` should mark entry 2")
        attach("08-jumps-after-ctrl-i")
        assertPanelLines([
            "  1  1  1  alpha",
            "> 2  4  1  delta",
        ])
        dismissPanel()
    }

    func testMarksPanelShowsContextMarksSetBySearch() throws {
        launchMarksFixture()

        // A search landing sets the context marks (`'` and `` ` ``)
        // at its origin (line 1); setting `a` on the landing adds a
        // named mark at line 4.
        typeKeys("/delta")
        pressReturn()
        assertEditorLocation(line: 4, column: 1)
        typeKeys("ma")

        runExCommand("marks")
        XCTAssertTrue(waitForPanel(title: "Marks"), "`:marks` should include context marks")
        attach("09-marks-context-and-a")
        assertPanelLines([
            "'  1  1  alpha",
            "`  1  1  alpha",
            "a  4  1  delta",
        ])
        dismissPanel()
    }

    // MARK: - Fixture + key helpers

    /// Launches into the seeded workspace, opens the deterministic
    /// `marks.txt` fixture, focuses the editor and parks the caret
    /// at line 1, column 1 without recording any jump.
    private func launchMarksFixture() {
        app.launch()
        let initialEditor = app.descendants(matching: .any)
            .matching(identifier: "editor").firstMatch
        XCTAssertTrue(wait(initialEditor, timeout: 20),
                      "editor should appear after launch into the seeded workspace")

        let marksRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Open file marks.txt"))
            .firstMatch
        XCTAssertTrue(wait(marksRow, timeout: 10),
                      "file browser should list the seeded marks.txt fixture")
        marksRow.tap()

        let marksEditor = app.descendants(matching: .any)
            .matching(identifier: "editor")
            .matching(NSPredicate(format: "label CONTAINS %@", "marks.txt editor"))
            .firstMatch
        XCTAssertTrue(wait(marksEditor, timeout: 10),
                      "marks.txt should open in the editor")
        editor = marksEditor
        editor.tap()
        // The tap focuses the editor and places the caret somewhere
        // in the buffer; 99k clamps to the first line (not a jump
        // motion, so the jump list stays empty) and 0 goes to col 1.
        typeKeys("99k0")
        assertEditorLocation(line: 1, column: 1)
        XCTAssertTrue(
            editorValue().contains("-- NORMAL -- mode."),
            "Vim Normal mode should be active after launch, value=\(editorValue())")
    }

    /// Feeds keys one character at a time: a multi-character
    /// `typeText` call is routed as a single dictation insertion
    /// (ignored in Normal mode), whereas hardware typing delivers
    /// one `insertText` per key.
    private func typeKeys(_ keys: String) {
        for character in keys {
            app.typeText(String(character))
        }
    }

    private func pressReturn() {
        app.typeText("\n")
    }

    private func pressControl(_ key: String) {
        app.typeKey(key, modifierFlags: .control)
    }

    private func runExCommand(_ command: String) {
        typeKeys(":" + command)
        pressReturn()
    }

    // MARK: - Panel helpers

    private var panel: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "vimOutputPanel").firstMatch
    }

    private func panelElement(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func waitForPanel(title: String, timeout: TimeInterval = 10) -> Bool {
        guard wait(panel, timeout: timeout) else { return false }
        let titleElement = panelElement("vimOutputPanel.title")
        guard wait(titleElement, timeout: timeout) else { return false }
        return titleElement.label == title
    }

    private func assertPanelLines(
        _ expected: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (index, text) in expected.enumerated() {
            let row = panelElement("vimOutputPanel.line.\(index)")
            XCTAssertTrue(
                wait(row, timeout: 5),
                "expected panel line \(index) “\(text)” to exist",
                file: file, line: line)
            XCTAssertEqual(
                row.label, text, "panel line \(index)",
                file: file, line: line)
        }
        let rendered = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "vimOutputPanel.line."))
        XCTAssertEqual(
            rendered.count, expected.count,
            "panel should render exactly \(expected.count) line(s)",
            file: file, line: line)
    }

    private func dismissPanel() {
        let close = panelElement("vimOutputPanel.close")
        XCTAssertTrue(wait(close, timeout: 5),
                      "output panel Dismiss button should exist")
        close.tap()
        XCTAssertTrue(waitForNonExistence(panel, timeout: 10),
                      "output panel should close after Dismiss")
    }

    // MARK: - Editor helpers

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

    // MARK: - Waiting + attachments

    private func wait(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        element.waitForExistence(timeout: timeout)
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
