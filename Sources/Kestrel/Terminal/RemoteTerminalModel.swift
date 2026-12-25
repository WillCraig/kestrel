import Combine
import Foundation
import KestrelTerminal

/// Owns one interactive remote terminal pane (issue #192): the
/// `KestrelTerminal.Terminal` (VT parser + styled grid with scrollback)
/// and the daemon PTY session feeding it.
///
/// The heavy lifting lives in the engine: `KestrelTerminal` parses the
/// streamed output and reflows on resize, `KestrelRemoteProto`/`Remote`
/// frames the wire exchange, and `kestrel-remote` runs the real PTY on
/// the host. This type is the main-actor bridge: open the session,
/// append output, coalesce input/resize frames, and expose a plain
/// `State` the pane renders (including the honest "host daemon too old"
/// state when an older daemon did not negotiate the `pty` capability).
@MainActor
final class RemoteTerminalModel: ObservableObject {
    /// What the terminal pane header/placeholder shows.
    enum State: Equatable {
        case idle
        case connecting(host: String)
        case running(host: String, cwd: String?)
        case exited(code: Int32)
        case unavailable(host: String, message: String)
    }

    @Published private(set) var state: State = .idle
    /// Incremented whenever the terminal grid changes (output, resize,
    /// reset) so SwiftUI re-renders the UIKit canvas.
    @Published private(set) var revision: Int = 0

    /// The live VT terminal (public read access for the render view).
    private(set) var terminal: Terminal

    /// Viewport size in cells: last value the pane reported and the size
    /// a newly opened PTY is spawned with.
    private(set) var cols: Int
    private(set) var rows: Int

    private var client: RemoteDaemonClient?
    private var sessionID: UInt64?
    private var hostName = ""
    private var cwd: String?
    private var generation = 0
    private var streamTask: Task<Void, Never>?
    private var inputChain: Task<Void, Never>?

    init(cols: Int = 80, rows: Int = 24) {
        let clampedCols = max(1, min(cols, 500))
        let clampedRows = max(1, min(rows, 200))
        self.cols = clampedCols
        self.rows = clampedRows
        self.terminal = Terminal(cols: clampedCols, rows: clampedRows)
    }

    // MARK: - Session lifecycle

    /// Opens a PTY unless this exact daemon connection already has a
    /// live/connecting session (used when toggling the pane or when a
    /// connection lands while the pane is visible).
    func openIfNeeded(
        client: RemoteDaemonClient, hostName: String, cwd: String?
    ) async {
        if client === self.client,
           case .running = state {
            return
        }
        if client === self.client,
           case .connecting = state {
            return
        }
        await open(client: client, hostName: hostName, cwd: cwd)
    }

    /// Opens a fresh PTY session (restarting any previous one). Waits
    /// for the daemon's `pty_opened` acknowledgement before flipping to
    /// `.running`; a missing `pty` capability becomes the explicit
    /// "host daemon too old" state instead of a crash or silent hang.
    func open(client: RemoteDaemonClient, hostName: String, cwd: String?) async {
        stopSession(sendClose: true)
        generation &+= 1
        let gen = generation
        self.client = client
        self.hostName = hostName
        self.cwd = cwd
        sessionID = nil
        state = .connecting(host: hostName)
        terminal = Terminal(cols: cols, rows: rows)
        revision &+= 1
        do {
            let opened = try await client.openPty(
                command: nil, args: [], cwd: cwd, env: nil,
                cols: UInt16(clamping: cols), rows: UInt16(clamping: rows))
            guard gen == generation else {
                // Superseded while waiting for pty_opened: close the
                // orphaned session and never touch current state.
                try? await client.closePty(id: opened.id)
                return
            }
            sessionID = opened.id
            state = .running(host: hostName, cwd: cwd)
            streamTask = Task { [weak self] in
                do {
                    for try await event in opened.events {
                        guard !Task.isCancelled else { return }
                        await self?.handle(event, generation: gen)
                    }
                    await self?.streamEnded(generation: gen)
                } catch {
                    await self?.streamFailed(error, generation: gen)
                }
            }
        } catch {
            guard gen == generation else { return }
            handleOpenError(error, host: hostName)
        }
    }

    /// Closes the current session and returns to the idle state.
    func disconnect() {
        stopSession(sendClose: true)
        client = nil
        hostName = ""
        cwd = nil
        state = .idle
    }

    /// Ends the session tracking without sending a close (used when the
    /// remote workspace itself disconnected; its frames are gone).
    func connectionLost() {
        stopSession(sendClose: false)
        client = nil
        hostName = ""
        cwd = nil
        state = .idle
    }

    private func stopSession(sendClose: Bool) {
        generation &+= 1
        let closingID = sessionID
        let closingClient = client
        sessionID = nil
        streamTask?.cancel()
        streamTask = nil
        inputChain?.cancel()
        inputChain = nil
        if sendClose, let closingID, let closingClient {
            Task { try? await closingClient.closePty(id: closingID) }
        }
    }

    // MARK: - Output and errors

    private func handle(_ event: RemotePtyEvent, generation gen: Int) {
        guard gen == generation else { return }
        switch event {
        case .output(let text):
            terminal.feedStr(text)
            revision &+= 1
        case .exited(let code):
            sessionID = nil
            state = .exited(code: code)
            revision &+= 1
        }
    }

    private func streamEnded(generation gen: Int) {
        guard gen == generation else { return }
        if case .running = state {
            state = .unavailable(
                host: hostName,
                message: "The terminal connection to \(hostName) closed unexpectedly.")
        }
    }

    private func streamFailed(_ error: Error, generation gen: Int) {
        guard gen == generation else { return }
        if case .exited = state { return }
        state = errorState(for: error, host: hostName)
    }

    private func handleOpenError(_ error: Error, host: String) {
        state = errorState(for: error, host: host)
        sessionID = nil
    }

    private func errorState(for error: Error, host: String) -> State {
        if let clientError = error as? RemoteClientError {
            switch clientError {
            case .capabilityNotNegotiated(.pty):
                return .unavailable(host: host, message: Self.oldDaemonMessage)
            case .daemon(let code, let message):
                if code == .notImplemented {
                    return .unavailable(host: host, message: Self.oldDaemonMessage)
                }
                return .unavailable(
                    host: host,
                    message: "Couldn't open a shell on \(host): \(message)")
            case .closed:
                return .unavailable(
                    host: host,
                    message: "The connection to \(host) closed before the terminal opened.")
            default:
                return .unavailable(
                    host: host,
                    message: "Couldn't open a shell on \(host): \(clientError.localizedDescription)")
            }
        }
        return .unavailable(
            host: host,
            message: "Couldn't open a shell on \(host): \(error.localizedDescription)")
    }

    static let oldDaemonMessage =
        "Host daemon too old: kestrel-remote on this host does not advertise the "
        + "terminal capability. Update kestrel-remote on the host to use the terminal."

    // MARK: - Input, resize, scrollback

    /// Sends hardware-keyboard input (text or an escape sequence) to the
    /// shell. Calls are chained so rapid keystrokes reach the daemon in
    /// the order they were typed even though the client is an actor.
    func send(_ text: String) {
        guard !text.isEmpty else { return }
        guard case .running = state, let id = sessionID, let client else { return }
        let previous = inputChain
        inputChain = Task {
            _ = await previous?.value
            try? await client.sendPtyInput(id: id, data: text)
        }
    }

    /// Propagates a terminal viewport size (in cells) to the grid and the
    /// host PTY (`pty_resize` → `TIOCSWINSZ`). No-op when unchanged.
    func resize(cols newCols: Int, rows newRows: Int) {
        let clampedCols = max(1, min(newCols, 500))
        let clampedRows = max(1, min(newRows, 200))
        guard clampedCols != cols || clampedRows != rows else { return }
        cols = clampedCols
        rows = clampedRows
        terminal.resize(cols: clampedCols, rows: clampedRows)
        revision &+= 1
        guard case .running = state, let id = sessionID, let client else { return }
        Task {
            try? await client.resizePty(
                id: id, cols: UInt16(clamping: clampedCols),
                rows: UInt16(clamping: clampedRows))
        }
    }

    /// Plain text of the current selection-like snapshot helpers used by
    /// tests and copy: all retained scrollback plus the visible screen.
    var plainText: String { terminal.grid.plainText }
}
