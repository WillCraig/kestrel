import XCTest

@testable import Kestrel

/// Hot-action decisions, the Scratchpad's own session, and quick-action
/// routing (issue #71). ⌘J stays the Run panel; ⌘⇧J is not in the editor
/// keymap and Vim does not consume command-modified keys.
final class ScratchpadHotActionTests: XCTestCase {
    private var scratchpad: URL {
        URL(fileURLWithPath: "/icloud/Documents/Scratchpad", isDirectory: true)
    }

    func testNoWorkspaceOpensTheScratchpadRoot() {
        XCTAssertEqual(
            ScratchpadHotAction.relationship(currentWorkspace: nil, scratchpadRoot: scratchpad),
            .outside)
        XCTAssertEqual(
            ScratchpadHotAction.effect(currentWorkspace: nil, scratchpadRoot: scratchpad),
            .openAndRestore)
    }

    func testAlreadyAtScratchpadRootIsANoOp() {
        let withSlash = URL(fileURLWithPath: "/icloud/Documents/Scratchpad/", isDirectory: true)
        XCTAssertEqual(
            ScratchpadHotAction.relationship(currentWorkspace: withSlash, scratchpadRoot: scratchpad),
            .root)
        XCTAssertEqual(
            ScratchpadHotAction.effect(currentWorkspace: scratchpad, scratchpadRoot: withSlash),
            .none)
    }

    func testSubfolderOpenedAsWorkspaceReturnsToTheRoot() {
        let project = scratchpad.appendingPathComponent("aoc-2026", isDirectory: true)
        XCTAssertEqual(
            ScratchpadHotAction.relationship(currentWorkspace: project, scratchpadRoot: scratchpad),
            .descendant)
        XCTAssertEqual(
            ScratchpadHotAction.effect(currentWorkspace: project, scratchpadRoot: scratchpad),
            .openAndRestore)
    }

    func testPrefixThatIsNotASubfolderStaysOutside() {
        let sibling = URL(fileURLWithPath: "/icloud/Documents/Scratchpad-notes", isDirectory: true)
        XCTAssertEqual(
            ScratchpadHotAction.relationship(currentWorkspace: sibling, scratchpadRoot: scratchpad),
            .outside)
        XCTAssertEqual(
            ScratchpadHotAction.effect(currentWorkspace: sibling, scratchpadRoot: scratchpad),
            .openAndRestore)
    }

    func testUnrelatedWorkspaceOpensTheScratchpad() {
        let project = URL(fileURLWithPath: "/local/Projects/kestrel", isDirectory: true)
        XCTAssertEqual(
            ScratchpadHotAction.effect(currentWorkspace: project, scratchpadRoot: scratchpad),
            .openAndRestore)
    }

    func testSessionRoundTripKeepsTabsSelectionAndCursor() throws {
        let suite = "ScratchpadSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ScratchpadSessionStore(defaults: defaults)
        XCTAssertNil(store.load())

        let saved = EditorSceneRestorationState(
            selectedFilePath: "/icloud/Documents/Scratchpad/notes.txt",
            openFilePaths: [
                "/icloud/Documents/Scratchpad/notes.txt",
                "/icloud/Documents/Scratchpad/aoc-2026/main.txt",
            ],
            documentTexts: ["/icloud/Documents/Scratchpad/notes.txt": "draft"],
            cursorLine: 12,
            cursorColumn: 4,
            sidebarVisible: false)
        store.save(saved)
        XCTAssertEqual(store.load(), saved)
    }

    func testOpenCommandIdentityAndQuickActionTypes() {
        XCTAssertEqual(ScratchpadCommand.openID, "open-scratchpad")
        XCTAssertEqual(ScratchpadCommand.openTitle, "Open Scratchpad")
        XCTAssertEqual(ScratchpadCommand.openShortcut, "⌘⇧J")
        XCTAssertEqual(
            ScratchpadQuickAction(shortcutType: ScratchpadQuickAction.open.rawValue),
            .open)
        XCTAssertEqual(
            ScratchpadQuickAction(shortcutType: ScratchpadQuickAction.newFile.rawValue),
            .newFile)
        XCTAssertNil(ScratchpadQuickAction(shortcutType: "com.willcraig.kestrel.other"))
    }

    func testQuickActionDeliveredWhileRunningIsTakenOnce() {
        let notifications = NotificationCenter()
        let center = ScratchpadQuickActionCenter(notificationCenter: notifications)
        var delivered: ScratchpadQuickAction?
        let token = notifications.addObserver(
            forName: .kestrelScratchpadQuickAction,
            object: nil,
            queue: nil
        ) { note in
            delivered = ScratchpadQuickActionCenter.action(from: note)
        }

        center.deliver(.open)
        XCTAssertEqual(delivered, .open)
        XCTAssertEqual(center.takePending(), .open)
        XCTAssertNil(center.takePending())
        notifications.removeObserver(token)
    }

    func testLaunchQuickActionIsRememberedUntilTheWindowTakesIt() {
        let center = ScratchpadQuickActionCenter(notificationCenter: NotificationCenter())
        center.rememberForLaunch(.newFile)
        XCTAssertEqual(center.takePending(), .newFile)
        XCTAssertNil(center.takePending())
    }

    func testParentOfTheScratchpadIsOutside() {
        let parent = URL(fileURLWithPath: "/icloud/Documents", isDirectory: true)
        XCTAssertEqual(
            ScratchpadHotAction.relationship(currentWorkspace: parent, scratchpadRoot: scratchpad),
            .outside)
        XCTAssertEqual(
            ScratchpadHotAction.effect(currentWorkspace: parent, scratchpadRoot: scratchpad),
            .openAndRestore)
    }

    func testSessionSaveOverwritesAndCorruptDataLoadsAsNil() throws {
        let suite = "ScratchpadSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ScratchpadSessionStore(defaults: defaults)

        let first = EditorSceneRestorationState(
            selectedFilePath: "/icloud/Documents/Scratchpad/a.txt",
            openFilePaths: ["/icloud/Documents/Scratchpad/a.txt"],
            cursorLine: 1, cursorColumn: 1, sidebarVisible: true)
        let second = EditorSceneRestorationState(
            selectedFilePath: "/icloud/Documents/Scratchpad/b.txt",
            openFilePaths: ["/icloud/Documents/Scratchpad/b.txt"],
            cursorLine: 9, cursorColumn: 2, sidebarVisible: false)
        store.save(first)
        store.save(second)
        XCTAssertEqual(store.load(), second)

        defaults.set(Data("not a session".utf8), forKey: ScratchpadSessionStore.defaultsKey)
        XCTAssertNil(store.load())
    }

    func testEmptyQuickActionCenterAndActionlessNotificationDecodeToNil() {
        let center = ScratchpadQuickActionCenter(notificationCenter: NotificationCenter())
        XCTAssertNil(center.takePending())
        XCTAssertNil(center.takePendingRequest())

        let note = Notification(
            name: .kestrelScratchpadQuickAction, object: nil, userInfo: nil)
        XCTAssertNil(ScratchpadQuickActionCenter.action(from: note))
        XCTAssertNil(ScratchpadQuickActionCenter.createdFileURL(from: note))
    }

    func testNewDeliveredActionDiscardsAStaleCreatedFileHandoff() {
        let center = ScratchpadQuickActionCenter(notificationCenter: NotificationCenter())
        let created = URL(fileURLWithPath: "/icloud/Documents/Scratchpad/Scratch.txt")
        center.deliver(.newFile, createdFileURL: created)
        XCTAssertEqual(center.takePending(), .newFile)

        // A later open action never carries the previous handoff URL.
        center.deliver(.open)
        let pending = center.takePendingRequest()
        XCTAssertEqual(pending?.action, .open)
        XCTAssertNil(pending?.createdFileURL)
        XCTAssertNil(center.takePendingRequest())
    }

    func testCommandShiftJIsNotAnEditorKeyBindingAndVimLetsItThrough() {
        let commandShiftJ = EditorKeyCommands.all.contains { binding in
            binding.keystroke.uiInput == "j"
                && binding.keystroke.modifiers.contains(.command)
                && binding.keystroke.modifiers.contains(.shift)
        }
        XCTAssertFalse(commandShiftJ)

        let context = VimRouteContext(
            vimEnabled: true, mode: .normal, hasMarkedText: false, cmdline: nil)
        XCTAssertEqual(
            VimKeyPlanner.routeUnboundCommand(
                input: "j",
                modifiers: [.command, .shift],
                context: context),
            .fallThrough)
        XCTAssertEqual(
            VimKeyPlanner.routePress(
                charactersIgnoringModifiers: "j",
                isControl: false,
                isCommand: true,
                context: context),
            .fallThrough)
    }
}
