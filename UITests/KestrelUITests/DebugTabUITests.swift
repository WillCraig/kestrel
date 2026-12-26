import XCTest

/// Issue #194 phase 2: the Debug tab renders a stopped session's thread
/// picker, call stack, watches, scope variables and debug console (fed by
/// DAP output events + adapter stderr) on the real app, using the
/// `--kestrel-uitest-debug-demo` launch seam (no remote host required).
final class DebugTabUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "--kestrel-uitest-workspace",
            "--kestrel-uitest-reset-state",
            "--kestrel-uitest-debug-demo",
        ]
    }

    override func tearDownWithError() throws {
        app = nil
    }

    func testDebugTabShowsSessionConsoleWatchesThreadsAndScopes() throws {
        app.launch()
        let editor = app.descendants(matching: .any)
            .matching(identifier: "editor").firstMatch
        XCTAssertTrue(wait(editor, timeout: 20), "editor should appear")

        // The demo session shows the debug toolbar while active.
        let toolbar = app.descendants(matching: .any)
            .matching(identifier: "debug.toolbar").firstMatch
        XCTAssertTrue(wait(toolbar, timeout: 10), "debug toolbar should appear for active session")

        // Open the run panel with ⌘J and switch to the Debug tab.
        app.typeKey("j", modifierFlags: .command)
        let runPanel = app.descendants(matching: .any)
            .matching(identifier: "runPanel").firstMatch
        XCTAssertTrue(wait(runPanel, timeout: 10), "⌘J should open the run panel")
        let debugTab = app.buttons["Debug"].firstMatch
        XCTAssertTrue(wait(debugTab, timeout: 10), "Debug tab segment should exist")
        debugTab.tap()

        let panel = app.descendants(matching: .any)
            .matching(identifier: "debug.panel").firstMatch
        XCTAssertTrue(wait(panel, timeout: 10), "debug panel should appear")
        // Phase 3: breakpoint list with condition + Edit sheet for hit
        // count / log message, saved back to the persisted store.
        XCTAssertTrue(wait(element("debug.breakpoint"), timeout: 5), "breakpoint rows")
        let editBreakpoint = app.buttons.matching(identifier: "debug.breakpoint.edit").firstMatch
        XCTAssertTrue(wait(editBreakpoint, timeout: 5), "breakpoint edit button")
        editBreakpoint.tap()
        XCTAssertTrue(wait(element("breakpoint.editSheet"), timeout: 5), "breakpoint edit sheet")
        let hitField = element("breakpoint.hitCount.input")
        XCTAssertTrue(wait(hitField, timeout: 5), "hit count field")
        hitField.tap()
        hitField.typeText("2")
        let logField = element("breakpoint.logMessage.input")
        XCTAssertTrue(wait(logField, timeout: 5), "log message field")
        logField.tap()
        logField.typeText("log hit")
        let save = app.buttons.matching(identifier: "breakpoint.save").firstMatch
        XCTAssertTrue(wait(save, timeout: 5), "save breakpoint button")
        save.tap()
        XCTAssertTrue(
            waitForNonExistence(element("breakpoint.editSheet"), timeout: 5),
            "edit sheet should dismiss after save")
        XCTAssertTrue(
            app.staticTexts["if a > 0 · hits 2 · log: log hit"].waitForExistence(timeout: 5),
            "saved breakpoint options should show in the list")
        XCTAssertTrue(wait(element("debug.threadPicker"), timeout: 5), "thread picker")
        XCTAssertTrue(wait(element("debug.frame"), timeout: 5), "stack frame rows")
        XCTAssertTrue(wait(element("debug.watch"), timeout: 5), "watch rows")
        let scope = element("debug.scope")
        XCTAssertTrue(wait(scope, timeout: 5), "scope rows")
        scope.tap()
        XCTAssertTrue(wait(element("debug.variable"), timeout: 5), "variable rows")
        XCTAssertTrue(wait(element("debug.console"), timeout: 5), "debug console")
        let consoleLine = element("debug.console.line")
        XCTAssertTrue(wait(consoleLine, timeout: 5), "console lines")
        XCTAssertTrue(
            app.staticTexts["lldb-dap: adapter ready"].exists,
            "adapter stderr line should be shown in the console")
        attach("debug-tab-console-watches")

        // Clear button empties the console without stopping the session.
        let clear = element("debug.console.clear")
        XCTAssertTrue(wait(clear, timeout: 5), "console clear button")
        clear.tap()
        XCTAssertTrue(
            waitForNonExistence(element("debug.console.line"), timeout: 5),
            "clear should remove console lines")
        attach("debug-tab-console-cleared")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func wait(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        element.waitForExistence(timeout: timeout)
    }

    private func waitForNonExistence(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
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
