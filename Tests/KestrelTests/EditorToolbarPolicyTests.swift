import XCTest
@testable import Kestrel

/// Unit tests for the editor-toolbar visibility policy (issue #96):
/// Save and the key actions must stay directly visible at iPad Air
/// widths (820pt portrait, 1180pt landscape) and degrade to a
/// bounded direct set in Stage Manager / Slide Over widths, with
/// everything else compacted into the More menu.
final class EditorToolbarPolicyTests: XCTestCase {

    private func visible(
        _ width: Double,
        dirty: Bool = true,
        selected: Bool = true
    ) -> [EditorToolbarAction] {
        EditorToolbarPolicy.alwaysVisibleActions(
            containerWidth: width,
            hasDirtySave: dirty,
            hasSelectedDocument: selected)
    }

    private func overflow(
        _ width: Double,
        dirty: Bool = true,
        selected: Bool = true
    ) -> [EditorToolbarAction] {
        EditorToolbarPolicy.overflowActions(
            containerWidth: width,
            hasDirtySave: dirty,
            hasSelectedDocument: selected)
    }

    // MARK: - iPad Air sizes (issue #96)

    func testIPadAirPortraitKeepsSaveFirstAndKeyActionsVisible() {
        let actions = visible(820)
        XCTAssertEqual(actions.first, .save)
        XCTAssertTrue(actions.contains(.commandPalette))
        XCTAssertTrue(actions.contains(.runMenu))
        XCTAssertTrue(actions.contains(.findMenu))
        XCTAssertTrue(actions.contains(.goToFile))
        XCTAssertTrue(actions.contains(.openScratchpad))
    }

    func testIPadAirLandscapeKeepsSaveFirstAndKeyActionsVisible() {
        let actions = visible(1180)
        XCTAssertEqual(actions.first, .save)
        XCTAssertEqual(actions, visible(820))
    }

    func testCleanBufferHasNoSaveButKeepsKeyActionsAtAirWidth() {
        let actions = visible(820, dirty: false)
        XCTAssertFalse(actions.contains(.save))
        XCTAssertTrue(actions.contains(.commandPalette))
        XCTAssertTrue(actions.contains(.runMenu))
        XCTAssertTrue(actions.contains(.findMenu))
    }

    // MARK: - Narrower windows (Stage Manager / Split View / Slide Over)

    func testCompactWidthKeepsSaveRunPaletteAndGoToFile() {
        let actions = visible(600)
        XCTAssertEqual(actions.first, .save)
        XCTAssertTrue(actions.contains(.runMenu))
        XCTAssertTrue(actions.contains(.commandPalette))
        XCTAssertTrue(actions.contains(.goToFile))
        XCTAssertFalse(actions.contains(.findMenu))
        XCTAssertFalse(actions.contains(.openScratchpad))
    }

    func testSlideOverWidthKeepsOnlySaveAndCommandPaletteDirect() {
        XCTAssertEqual(visible(360), [.save, .commandPalette])
        XCTAssertEqual(visible(360, dirty: false), [.commandPalette])
    }

    func testWidthTierBoundariesFollowAdaptiveLayoutConstants() {
        XCTAssertTrue(visible(AdaptiveLayout.compactMaximumWidth).contains(.findMenu))
        XCTAssertFalse(visible(AdaptiveLayout.compactMaximumWidth - 1).contains(.findMenu))
        XCTAssertTrue(visible(AdaptiveLayout.slideOverMaximumWidth).contains(.runMenu))
        XCTAssertFalse(visible(AdaptiveLayout.slideOverMaximumWidth - 1).contains(.runMenu))
    }

    // MARK: - Overflow (More menu)

    func testSecondaryActionsAlwaysOverflow() {
        for width in [320.0, 600, 820, 1180, 1366] {
            let overflow = overflow(width)
            XCTAssertTrue(overflow.contains(.openFolder), "width \(width)")
            XCTAssertTrue(overflow.contains(.newWindow), "width \(width)")
            XCTAssertTrue(overflow.contains(.settings), "width \(width)")
            XCTAssertTrue(overflow.contains(.inspector), "width \(width)")
            // Direct and overflow sets partition the action list
            // (Save included only when dirty).
            let combined = Set(visible(width)).union(overflow)
            XCTAssertEqual(combined, Set(EditorToolbarAction.allCases), "width \(width)")
            XCTAssertTrue(Set(visible(width)).isDisjoint(with: overflow), "width \(width)")
        }
    }

    func testOpenInNewWindowOverflowsOnlyWithASelectedDocument() {
        XCTAssertTrue(overflow(820, selected: true).contains(.openInNewWindow))
        XCTAssertFalse(overflow(820, selected: false).contains(.openInNewWindow))
    }

    func testTieredActionsOverflowBelowTheirTier() {
        XCTAssertTrue(overflow(600).contains(.findMenu))
        XCTAssertTrue(overflow(600).contains(.openScratchpad))
        XCTAssertTrue(overflow(360).contains(.runMenu))
        XCTAssertTrue(overflow(360).contains(.goToFile))
        XCTAssertFalse(overflow(360).contains(.commandPalette))
        XCTAssertFalse(overflow(360).contains(.save))
    }
}
