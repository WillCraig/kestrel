import XCTest

@testable import Kestrel

/// App Intents routing (issue #72) and the timestamped new-scratch-file
/// creator the intent uses (issue #73 adopts it for palette/sidebar).
/// Intents route through `ScratchpadQuickActionCenter`, the same entry
/// point as ⌘⇧J and the Home Screen quick actions (issue #71).
final class ScratchpadIntentTests: XCTestCase {
    // MARK: - Intent routing is consumed exactly once

    func testOpenScratchpadIntentDeliversOpenAndIsTakenOnce() {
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
        defer { notifications.removeObserver(token) }

        // Warm launch: the already-open window gets the notification,
        // and the pending action is still claimed exactly once (the
        // cold-launch path), never twice.
        ScratchpadIntentRouting.openScratchpad(center: center)
        XCTAssertEqual(delivered, .open)
        XCTAssertEqual(center.takePending(), .open)
        XCTAssertNil(center.takePending())
    }

    func testNewScratchFileIntentDeliversNewFileAndIsTakenOnce() {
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
        defer { notifications.removeObserver(token) }

        ScratchpadIntentRouting.newScratchFile(center: center)
        XCTAssertEqual(delivered, .newFile)
        XCTAssertEqual(center.takePending(), .newFile)
        XCTAssertNil(center.takePending())
    }

    func testNewScratchFileIntentHandoffCarriesTheCreatedFileURLOnce() {
        let notifications = NotificationCenter()
        let center = ScratchpadQuickActionCenter(notificationCenter: notifications)
        let created = URL(
            fileURLWithPath: "/icloud/Documents/Scratchpad/Scratch 2026-12-15 18.42.txt")
        var delivered: ScratchpadQuickAction?
        var deliveredURL: URL?
        let token = notifications.addObserver(
            forName: .kestrelScratchpadQuickAction,
            object: nil,
            queue: nil
        ) { note in
            delivered = ScratchpadQuickActionCenter.action(from: note)
            deliveredURL = ScratchpadQuickActionCenter.createdFileURL(from: note)
        }
        defer { notifications.removeObserver(token) }

        ScratchpadIntentRouting.newScratchFile(center: center, createdFileURL: created)
        XCTAssertEqual(delivered, .newFile)
        XCTAssertEqual(deliveredURL, created)
        let pending = center.takePendingRequest()
        XCTAssertEqual(pending?.action, .newFile)
        XCTAssertEqual(pending?.createdFileURL, created)
        XCTAssertNil(center.takePendingRequest())
        XCTAssertNil(center.takePending())
    }

    func testRoutingActionWithoutCreatedFileHasNoHandoffURL() {
        let notifications = NotificationCenter()
        let center = ScratchpadQuickActionCenter(notificationCenter: notifications)
        center.deliver(.newFile)
        let pending = center.takePendingRequest()
        XCTAssertEqual(pending?.action, .newFile)
        XCTAssertNil(pending?.createdFileURL)
    }

    func testCreatedFileValidationAcceptsOnlyExistingFilesInsideScratchpad() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScratchpadHandoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let inside = root.appendingPathComponent("Scratch 2026-12-15 18.42.txt")
        try Data().write(to: inside)
        XCTAssertTrue(ScratchpadNewFileCreator.isUsableCreatedFile(inside, in: root))

        // Missing, a folder, outside the root, and a prefix-sibling
        // are all rejected so the window creates a fresh scratch file
        // instead of opening something unrelated.
        let missing = root.appendingPathComponent("missing.txt")
        XCTAssertFalse(ScratchpadNewFileCreator.isUsableCreatedFile(missing, in: root))
        let folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertFalse(ScratchpadNewFileCreator.isUsableCreatedFile(folder, in: root))
        let outside = root.deletingLastPathComponent()
            .appendingPathComponent("outside-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        XCTAssertFalse(ScratchpadNewFileCreator.isUsableCreatedFile(outside, in: root))
        let siblingRoot = URL(fileURLWithPath: root.path + "-notes", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: siblingRoot) }
        let siblingFile = siblingRoot.appendingPathComponent("Scratch.txt")
        try Data().write(to: siblingFile)
        XCTAssertFalse(ScratchpadNewFileCreator.isUsableCreatedFile(siblingFile, in: root))
    }

    func testAppShortcutsExposeBothScratchpadIntents() {
        // `AppShortcut` exposes no readable intent/phrases; the phrases
        // are verified by the build's App Intents metadata extraction.
        XCTAssertEqual(KestrelShortcuts.appShortcuts.count, 2)
        XCTAssertEqual(OpenScratchpadIntent.openAppWhenRun, true)
        XCTAssertEqual(NewScratchFileIntent.openAppWhenRun, true)
    }

    // MARK: - Timestamped naming (issue #69 §5)

    private var fixedInstant: Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "UTC")
        components.year = 2026
        components.month = 12
        components.day = 15
        components.hour = 18
        components.minute = 42
        return components.date!
    }

    func testScratchFileNamesUseTimestampThenCollisionSuffixes() {
        let utc = TimeZone(identifier: "UTC")!
        let base = ScratchpadNewFileCreator.baseName(at: fixedInstant, timeZone: utc)
        XCTAssertEqual(base, "Scratch 2026-12-15 18.42")
        XCTAssertEqual(
            ScratchpadNewFileCreator.candidateName(baseName: base, suffix: 1),
            "Scratch 2026-12-15 18.42.txt")
        XCTAssertEqual(
            ScratchpadNewFileCreator.candidateName(baseName: base, suffix: 2),
            "Scratch 2026-12-15 18.42 2.txt")
        XCTAssertEqual(
            ScratchpadNewFileCreator.candidateName(baseName: base, suffix: 3),
            "Scratch 2026-12-15 18.42 3.txt")
    }

    func testCreatorMakesEmptyFilesAndNeverOverwrites() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScratchpadIntentTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let utc = TimeZone(identifier: "UTC")!
        let instant = fixedInstant
        let creator = ScratchpadNewFileCreator(
            now: { instant },
            timeZone: utc,
            fileOperations: FileOperations())

        let first = try creator.create(in: directory)
        XCTAssertEqual(first.lastPathComponent, "Scratch 2026-12-15 18.42.txt")
        XCTAssertEqual(try Data(contentsOf: first).count, 0)
        try Data("keep me".utf8).write(to: first)

        // Same minute again: suffixes, and the first file is untouched.
        let second = try creator.create(in: directory)
        XCTAssertEqual(second.lastPathComponent, "Scratch 2026-12-15 18.42 2.txt")
        let third = try creator.create(in: directory)
        XCTAssertEqual(third.lastPathComponent, "Scratch 2026-12-15 18.42 3.txt")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "keep me")
        XCTAssertEqual(try Data(contentsOf: second).count, 0)
        XCTAssertEqual(try Data(contentsOf: third).count, 0)
    }
}
