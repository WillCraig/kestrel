import UIKit
import XCTest

@testable import Kestrel

/// Issue #192: terminal input encoding and the remote terminal model's
/// open→echo→resize→close wire journey against the scripted fake daemon
/// (plus the old-daemon capability state).
final class TerminalInputEncoderTests: XCTestCase {
    func testControlBytesMatchPosix() {
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "c"), "\u{03}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "C"), "\u{03}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "a"), "\u{01}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "z"), "\u{1a}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "d"), "\u{04}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "["), "\u{1b}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "\\"), "\u{1c}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "]"), "\u{1d}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "^"), "\u{1e}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "_"), "\u{1f}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: " "), "\u{00}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "@"), "\u{00}")
        XCTAssertEqual(TerminalInputEncoder.controlByte(for: "?"), "\u{7f}")
        XCTAssertNil(TerminalInputEncoder.controlByte(for: "1"))
        XCTAssertNil(TerminalInputEncoder.controlByte(for: "é"))
    }

    func testSpecialKeysEmitXtermSequences() {
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputUpArrow, modifiers: []),
            "\u{1b}[A")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputDownArrow, modifiers: []),
            "\u{1b}[B")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputRightArrow, modifiers: []),
            "\u{1b}[C")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputLeftArrow, modifiers: []),
            "\u{1b}[D")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputUpArrow, modifiers: .control),
            "\u{1b}[1;5A")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputLeftArrow, modifiers: .alternate),
            "\u{1b}[1;3D")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputHome, modifiers: []),
            "\u{1b}[H")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputEnd, modifiers: []),
            "\u{1b}[F")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputPageUp, modifiers: []),
            "\u{1b}[5~")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputPageDown, modifiers: []),
            "\u{1b}[6~")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputDelete, modifiers: []),
            "\u{1b}[3~")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: UIKeyCommand.inputEscape, modifiers: []),
            "\u{1b}")
        XCTAssertEqual(TerminalInputEncoder.specialKey(input: "\t", modifiers: []), "\t")
        XCTAssertEqual(
            TerminalInputEncoder.specialKey(input: "\t", modifiers: .shift), "\u{1b}[Z")
        XCTAssertNil(TerminalInputEncoder.specialKey(input: "x", modifiers: []))
    }

    func testTextNormalizationTurnsNewlinesIntoCarriageReturns() {
        XCTAssertEqual(TerminalInputEncoder.normalizedText("ls\n"), "ls\r")
        XCTAssertEqual(TerminalInputEncoder.normalizedText("a\r\nb\nc\r"), "a\rb\rc\r")
        XCTAssertEqual(TerminalInputEncoder.normalizedText("plain"), "plain")
    }
}

@MainActor
final class RemoteTerminalModelTests: XCTestCase {
    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeConnectedClient(
        supportsPty: Bool = true
    ) async throws -> (RemoteDaemonClient, ScriptedDaemonChannel) {
        let fake = ScriptedDaemonChannel(
            root: "/remote/ws", files: [:], dirs: ["/remote/ws"],
            supportsPty: supportsPty)
        let client = RemoteDaemonClient()
        try await client.connect(channel: fake)
        return (client, fake)
    }

    func testOpenEchoResizeCloseJourney() async throws {
        let (client, fake) = try await makeConnectedClient()
        let model = RemoteTerminalModel(cols: 80, rows: 24)
        // The pane reports its geometry before the session opens.
        model.resize(cols: 100, rows: 30)

        await model.open(client: client, hostName: "fake-host", cwd: "/remote/ws")
        XCTAssertEqual(model.state, .running(host: "fake-host", cwd: "/remote/ws"))
        XCTAssertEqual(
            fake.ptyOpenSizesReceived(), [RecordedPtyResize(cols: 100, rows: 30)])

        // Input flows to the shell and echoed output feeds the VT grid.
        model.send("echo hi\r")
        let echoed = await waitUntil { model.plainText.contains("echo hi") }
        XCTAssertTrue(echoed)
        XCTAssertEqual(fake.ptyInputsReceived(), ["echo hi\r"])

        // Split/size change resizes both the engine grid and host PTY.
        model.resize(cols: 120, rows: 40)
        let resized = await waitUntil {
            fake.ptyResizesReceived() == [RecordedPtyResize(cols: 120, rows: 40)]
        }
        XCTAssertTrue(resized)
        XCTAssertEqual(model.cols, 120)
        XCTAssertEqual(model.rows, 40)

        // Closing the pane's session sends pty_close and the fake
        // daemon's exit frame is delivered as a clean exit status.
        let finished = expectation(description: "fake daemon got pty_close")
        Task {
            while fake.ptyClosesReceived() == 0 {
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            finished.fulfill()
        }
        // Disconnect sends pty_close then resets state to idle; the
        // final grid remains readable.
        model.disconnect()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(model.state, .idle)
        XCTAssertTrue(model.plainText.contains("echo hi"))
        await client.disconnect()
    }

    func testOldDaemonShowsHostDaemonTooOldState() async throws {
        let (client, _) = try await makeConnectedClient(supportsPty: false)
        let model = RemoteTerminalModel(cols: 80, rows: 24)
        await model.open(client: client, hostName: "old-host", cwd: "/remote/ws")
        guard case .unavailable(let host, let message) = model.state else {
            return XCTFail("expected unavailable state, got \(model.state)")
        }
        XCTAssertEqual(host, "old-host")
        XCTAssertTrue(message.contains("Host daemon too old"), message)
        await client.disconnect()
    }

    func testOpenIfNeededDoesNotRestartLiveSession() async throws {
        let (client, fake) = try await makeConnectedClient()
        let model = RemoteTerminalModel(cols: 80, rows: 24)
        await model.openIfNeeded(client: client, hostName: "fake-host", cwd: "/remote/ws")
        XCTAssertEqual(model.state, .running(host: "fake-host", cwd: "/remote/ws"))
        await model.openIfNeeded(client: client, hostName: "fake-host", cwd: "/remote/ws")
        XCTAssertEqual(fake.ptyOpenSizesReceived().count, 1)
        model.connectionLost()
        XCTAssertEqual(model.state, .idle)
        await client.disconnect()
    }
}
