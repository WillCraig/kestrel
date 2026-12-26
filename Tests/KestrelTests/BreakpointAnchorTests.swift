import XCTest
@testable import Kestrel

/// Issue #194 phase 2: breakpoint lines track document edits (insert/delete
/// above shifts, deleting the breakpoint line removes it, undo restores)
/// and the live session receives the shifted setBreakpoints request.
@MainActor
final class BreakpointAnchorTests: XCTestCase {
    private let root = "/remote/ws"
    private var sourcePath: String { root + "/src/main.swift" }
    private let oldText = "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\n"

    private func waitUntil(
        timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Pure line remapping

    func testInsertionAboveShiftsBreakpointAndUndoRestores() {
        let inserted = "newA\nnewB\n" + oldText
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [3, 7], oldText: oldText, newText: inserted),
            [5, 9])
        // Same transformation reversed (undo) maps back.
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [5, 9], oldText: inserted, newText: oldText),
            [3, 7])
    }

    func testDeletionAboveShiftsAndDeletingBreakpointLineDropsIt() {
        let deletedAbove = "line1\nline3\nline4\nline5\nline6\nline7\nline8\n"
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [4, 7], oldText: oldText, newText: deletedAbove),
            [3, 6])
        // Delete line 3 ("line3") which carries a breakpoint: dropped;
        // later breakpoints shift up.
        let deletedLine3 = "line1\nline2\nline4\nline5\nline6\nline7\nline8\n"
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [3, 7], oldText: oldText, newText: deletedLine3),
            [6])
    }

    func testEditingLineContentsKeepsBreakpointOnThatLine() {
        let edited = "line1\nline2\nline3 changed\nline4\nline5\nline6\nline7\nline8\n"
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [3, 7], oldText: oldText, newText: edited),
            [3, 7])
    }

    func testReplacingMultipleLinesClampsBreakpointsAndEmptyDocumentDrops() {
        let replaced = "line1\nmerged\nline4\nline5\nline6\nline7\nline8\n"
        // Old lines 2-3 collapse into one line: both map to line 2.
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [2, 3, 7], oldText: oldText, newText: replaced),
            [2, 6])
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [3, 7], oldText: oldText, newText: ""),
            [])
        XCTAssertEqual(
            BreakpointLineAnchor.remap(
                lines: [3], oldText: oldText, newText: oldText),
            [3])
    }

    // MARK: - Model integration + live resend

    func testModelShiftsBreakpointsResendsAndRestoresOnUndo() async throws {
        let launchJSON = """
        {"configurations": []}
        """
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [sourcePath: oldText],
            dirs: [root, root + "/src", root + "/.kestrel"])
        let remoteSession = RemoteWorkspaceSession()
        let host = RemoteHost(
            name: "Fake Host", host: "fake.local", username: "will", roots: [root])
        await remoteSession.connect(host: host, channelFactory: { _, _ in fake })
        await remoteSession.openFolder(at: root)
        _ = launchJSON

        let suiteName = "com.willcraig.kestrel.tests.anchor.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = DebugWorkspaceModel(
            breakpoints: BreakpointStore(defaults: defaults, scopeKey: "anchor"))

        XCTAssertTrue(model.toggleBreakpoint(path: sourcePath, line: 7))
        let config = LaunchConfiguration(
            name: "Fake", type: "fake", request: "launch",
            program: "${workspaceRoot}/src/main.swift",
            adapter: "python3", adapterArgs: ["fake.py"])
        let started = await model.startDebugging(
            configuration: config, remoteSession: remoteSession, activeFile: sourcePath)
        XCTAssertNotNil(started)
        let stopped = await waitUntil { model.stoppedLocation?.line == 7 }
        XCTAssertTrue(stopped, "state \(model.state)")
        XCTAssertEqual(fake.dapBreakpointsReceived()[sourcePath], [7])

        // Insert two lines above: breakpoint line 7 shifts to 9 and the
        // live session gets the shifted setBreakpoints request.
        let inserted = "newA\nnewB\n" + oldText
        model.documentTextDidChange(path: sourcePath, oldText: oldText, newText: inserted)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [9])
        let shifted = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [9] }
        XCTAssertTrue(shifted, "breakpoints: \(String(describing: fake.dapBreakpointsReceived()))")

        // Undo the insertion: breakpoint moves back and is resent.
        model.documentTextDidChange(path: sourcePath, oldText: inserted, newText: oldText)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [7])
        let undone = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [7] }
        XCTAssertTrue(undone)

        // Delete the breakpoint's line ("line7"): breakpoint removed and
        // an empty setBreakpoints sent.
        let deletedLine7 = "line1\nline2\nline3\nline4\nline5\nline6\nline8\n"
        model.documentTextDidChange(path: sourcePath, oldText: oldText, newText: deletedLine7)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [])
        let cleared = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [] }
        XCTAssertTrue(cleared)

        // Undo the deletion: the breakpoint line is restored verbatim and
        // resent (not just left removed).
        model.documentTextDidChange(path: sourcePath, oldText: deletedLine7, newText: oldText)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [7])
        let restored = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [7] }
        XCTAssertTrue(restored)

        // syncDocumentTexts (the onChange(model.documents) path) shifts the
        // same way for non-selected document edits.
        model.syncDocumentTexts([EditorDocument(path: sourcePath, text: inserted)])
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [9])
        let synced = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [9] }
        XCTAssertTrue(synced)

        await model.stopDebugging()
        remoteSession.disconnect()
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    func testConditionedBreakpointSurvivesShiftUndoAndDeleteRestore() async throws {
        let launchJSON = """
        {"configurations": []}
        """
        let fake = ScriptedDaemonChannel(
            root: root,
            files: [sourcePath: oldText],
            dirs: [root, root + "/src", root + "/.kestrel"],
            dapExtraCapabilities: [
                "supportsHitConditionalBreakpoints": true,
                "supportsLogPoints": true,
            ])
        let remoteSession = RemoteWorkspaceSession()
        let host = RemoteHost(
            name: "Fake Host", host: "fake.local", username: "will", roots: [root])
        await remoteSession.connect(host: host, channelFactory: { _, _ in fake })
        await remoteSession.openFolder(at: root)
        _ = launchJSON

        let suiteName = "com.willcraig.kestrel.tests.anchor.condition.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = DebugWorkspaceModel(
            breakpoints: BreakpointStore(defaults: defaults, scopeKey: "anchorCondition"))

        XCTAssertTrue(model.toggleBreakpoint(path: sourcePath, line: 7))
        XCTAssertTrue(model.updateBreakpoint(
            path: sourcePath, line: 7,
            condition: "count > 2", hitCount: "3", logMessage: nil))
        let config = LaunchConfiguration(
            name: "Fake", type: "fake", request: "launch",
            program: "${workspaceRoot}/src/main.swift",
            adapter: "python3", adapterArgs: ["fake.py"])
        let started = await model.startDebugging(
            configuration: config, remoteSession: remoteSession, activeFile: sourcePath)
        XCTAssertNotNil(started)
        let stopped = await waitUntil { model.stoppedLocation?.line == 7 }
        XCTAssertTrue(stopped, "state \(model.state)")
        let initial = try XCTUnwrap(fake.dapBreakpointPayloadsReceived()[sourcePath]?.first)
        XCTAssertEqual(initial["line"] as? Int, 7)
        XCTAssertEqual(initial["condition"] as? String, "count > 2")
        XCTAssertEqual(initial["hitCondition"] as? String, "3")

        // Two lines inserted above: the conditioned breakpoint shifts to 9
        // with its options intact and is resent that way.
        let inserted = "newA\nnewB\n" + oldText
        model.documentTextDidChange(path: sourcePath, oldText: oldText, newText: inserted)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [9])
        let shiftedSpec = try XCTUnwrap(model.breakpointSpec(forPath: sourcePath, line: 9))
        XCTAssertEqual(shiftedSpec.condition, "count > 2")
        XCTAssertEqual(shiftedSpec.hitCount, "3")
        let shifted = await waitUntil {
            let payload = fake.dapBreakpointPayloadsReceived()[sourcePath]?.first
            return (payload?["line"] as? Int) == 9
                && (payload?["condition"] as? String) == "count > 2"
                && (payload?["hitCondition"] as? String) == "3"
        }
        XCTAssertTrue(shifted, "payloads: \(String(describing: fake.dapBreakpointPayloadsReceived()))")

        // Undo the insertion: back to 7 with the condition still attached.
        model.documentTextDidChange(path: sourcePath, oldText: inserted, newText: oldText)
        XCTAssertEqual(model.breakpointSpec(forPath: sourcePath, line: 7)?.condition, "count > 2")
        let undone = await waitUntil {
            let payload = fake.dapBreakpointPayloadsReceived()[sourcePath]?.first
            return (payload?["line"] as? Int) == 7
                && (payload?["condition"] as? String) == "count > 2"
        }
        XCTAssertTrue(undone)

        // Delete the breakpoint's line: dropped; undo restores the whole
        // conditioned spec (history carries options, not just lines).
        let deletedLine7 = "line1\nline2\nline3\nline4\nline5\nline6\nline8\n"
        model.documentTextDidChange(path: sourcePath, oldText: oldText, newText: deletedLine7)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [])
        let cleared = await waitUntil { fake.dapBreakpointsReceived()[sourcePath] == [] }
        XCTAssertTrue(cleared)
        model.documentTextDidChange(path: sourcePath, oldText: deletedLine7, newText: oldText)
        XCTAssertEqual(model.breakpointLines(forPath: sourcePath), [7])
        let restored = try XCTUnwrap(model.breakpointSpec(forPath: sourcePath, line: 7))
        XCTAssertEqual(restored.condition, "count > 2")
        XCTAssertEqual(restored.hitCount, "3")
        let resent = await waitUntil {
            let payload = fake.dapBreakpointPayloadsReceived()[sourcePath]?.first
            return (payload?["line"] as? Int) == 7
                && (payload?["condition"] as? String) == "count > 2"
                && (payload?["hitCondition"] as? String) == "3"
        }
        XCTAssertTrue(resent)

        await model.stopDebugging()
        remoteSession.disconnect()
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
}
