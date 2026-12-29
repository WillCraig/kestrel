import XCTest

/// Issue #259: direct-launch accessibility audit. Launches straight
/// into the Scratchpad via the DEBUG-only
/// `--kestrel-uitest-open-scratchpad` argument (compiled out of
/// release builds) and runs the same strict audit the smoke journey
/// used to run at the end of its long launch/edit/save/tabs/palette/
/// Run-panel/rotation path — so accessibility iteration does not
/// repeat that whole journey. This test is part of the
/// `KestrelUITests` target, so the existing `Kestrel-UI` test plan
/// (and therefore the full gate) runs it; the smoke test no longer
/// audits its final screen, avoiding a duplicate audit every gate
/// run (issue #259).
final class DirectScratchpadAccessibilityTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "--kestrel-uitest-open-scratchpad",
            // Issue #96: deterministic reset — no leftover
            // crash-recovery sheet from a previous failed run.
            "--kestrel-uitest-reset-state",
        ]
    }

    override func tearDownWithError() throws {
        app = nil
    }

    func testDirectScratchpadLaunchSettledStrictAccessibilityAudit() throws {
        app.launch()

        // The sidebar must settle on the Scratchpad as the current
        // workspace (issue #98: a real state change, not the
        // always-present pin/header text).
        let scratchpadPin = app.descendants(matching: .any)
            .matching(identifier: "sidebar.scratchpad").firstMatch
        XCTAssertTrue(
            wait(scratchpadPin, timeout: 20),
            "sidebar Scratchpad pin should appear after direct launch")
        XCTAssertTrue(
            waitUntil(timeout: 15, condition: { scratchpadPin.isSelected }),
            "direct launch should make the Scratchpad the current workspace")

        // Issue #98 (same wait as the smoke journey): the switched
        // workspace's root listing must finish loading before
        // auditing — either the empty-folder row or a real entry.
        let scratchpadListingSettled = app.descendants(matching: .any)
            .matching(
                NSPredicate(
                    format: "identifier == %@ OR label == %@",
                    "sidebar.workspace.entry", "Empty folder")
            )
            .firstMatch
        XCTAssertTrue(
            wait(scratchpadListingSettled, timeout: 15),
            "Scratchpad root listing should finish loading before the audit")
        attach("01-scratchpad-direct")

        // Issue #2 acceptance, enforced strictly since issue #84:
        // the full accessibility audit with no category let through.
        // The shared helper (issue #258) collects every issue into
        // one JSON attachment while keeping the audit strict, so one
        // run reports all issues instead of failing on the first
        // printed line.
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

    private func attach(_ name: String) {
        let attachment = XCTAttachment(image: XCUIScreen.main.screenshot().image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
