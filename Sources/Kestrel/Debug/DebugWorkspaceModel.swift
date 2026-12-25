import Combine
import Foundation

/// Window-scoped debugging model (issue #194): owns the persisted
/// breakpoint store and the currently active ``RemoteDapSession``, and
/// forwards the session's changes so SwiftUI hosts observe both.
///
/// The window view drives gutters/commands through `toggleBreakpoint` and
/// the debug panel/toolbar through `session`, `perform(_:)`, and
/// `expandVariables(reference:)`. Starting a session resolves a
/// ``LaunchConfiguration`` from the remote workspace (`.kestrel/launch.json`
/// read through the daemon, never local disk) plus the active document's
/// host path.
@MainActor
final class DebugWorkspaceModel: ObservableObject {
    enum Control {
        case continueExecution
        case stepOver
        case stepIn
        case stepOut
        case pause
    }

    let breakpoints: BreakpointStore
    @Published private(set) var session: RemoteDapSession?
    @Published private(set) var launchConfigurations: [LaunchConfiguration] =
        LaunchConfiguration.builtInConfigurations
    @Published private(set) var launchConfigError: String?
    @Published private(set) var startError: String?

    private var cancellables: Set<AnyCancellable> = []

    init(breakpoints: BreakpointStore? = nil) {
        let store = breakpoints ?? BreakpointStore()
        self.breakpoints = store
        // Forward nested observable changes so hosts observing this model
        // re-render when breakpoints or session state change.
        store.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Derived state

    var isActive: Bool { session?.isActive ?? false }

    var state: DAPSessionState { session?.state ?? .idle }

    var stoppedLocation: DebugLocation? { session?.stoppedLocation }

    /// Human-readable state for the toolbar/panel header.
    var statusText: String {
        guard let session else { return "No debug session" }
        switch session.state {
        case .idle:
            return "No debug session"
        case .launching:
            return "Starting debug adapter…"
        case .running:
            return "Running"
        case .stopped(let reason, _, let location):
            if let location {
                let name = (location.path as NSString).lastPathComponent
                return "Stopped (\(reason)) at \(name):\(location.line)"
            }
            return "Stopped (\(reason))"
        case .terminated(let exitCode):
            if let exitCode { return "Debug session ended (exit \(exitCode))" }
            return "Debug session ended"
        case .failed(let message):
            return message
        }
    }

    /// Visible error line: startup failures and non-fatal session notices.
    var notice: String? {
        startError ?? session?.failureMessage
    }

    func breakpointLines(forPath path: String) -> Set<Int> {
        breakpoints.lines(forPath: path)
    }

    /// Clears the transient debugger notice/error banner.
    func clearNotice() {
        startError = nil
        session?.failureMessage = nil
    }

    /// Reports a precondition failure to the debugger notice banner.
    func report(_ message: String) {
        startError = message
    }

    // MARK: - Breakpoints

    /// Toggles the breakpoint at 1-based `line` in the host file `path`,
    /// persists it, and resends the file's `setBreakpoints` request when
    /// a session is live.
    @discardableResult
    func toggleBreakpoint(path: String, line: Int) -> Bool {
        let nowSet = breakpoints.toggle(path: path, line: line)
        if let session {
            let lines = breakpoints.lines(forPath: path)
            Task { [weak session] in
                await session?.updateBreakpoints(path: path, lines: lines)
            }
        }
        return nowSet
    }

    /// Re-sends `path`'s tracked breakpoints to the live adapter (file
    /// open/save/edit resync). No-op when no session is active.
    func resendBreakpoints(forPath path: String) {
        guard let session, session.isActive else { return }
        Task { [weak session] in
            await session?.resendBreakpoints(path: path)
        }
    }

    // MARK: - Launch

    /// Refreshes launch configurations from the open remote workspace
    /// (`.kestrel/launch.json` via the daemon, plus the built-in default).
    func refreshLaunchConfigurations(using remoteSession: RemoteWorkspaceSession) async {
        let discovered = await remoteSession.discoverLaunchConfigurations()
        launchConfigurations = discovered.configs
        launchConfigError = discovered.error
    }

    /// Resolves `configuration` against the open remote workspace and
    /// active host file, then starts a new ``RemoteDapSession``. Replaces
    /// any previous session. Returns the started session on success (nil
    /// when a precondition or the startup handshake failed; the reason is
    /// in `notice` and the session state).
    @discardableResult
    func startDebugging(
        configuration: LaunchConfiguration,
        remoteSession: RemoteWorkspaceSession,
        activeFile: String?
    ) async -> RemoteDapSession? {
        startError = nil
        guard let client = remoteSession.client,
              let workspace = remoteSession.openWorkspace else {
            startError = "Connect to a remote host and open a workspace folder to debug."
            return nil
        }
        let resolved: ResolvedDebugLaunch
        switch configuration.resolve(
            workspaceRoot: workspace.rootPath, activeFile: activeFile) {
        case .success(let launch):
            resolved = launch
        case .failure(let error):
            startError = error.localizedDescription
            return nil
        }
        if let existing = session {
            await existing.stop()
        }
        let newSession = RemoteDapSession(client: client)
        newSession.seedBreakpoints(breakpoints.linesByPath)
        observe(newSession)
        session = newSession
        do {
            try await newSession.start(launch: resolved)
            return newSession
        } catch {
            startError = error.localizedDescription
            return nil
        }
    }

    private func observe(_ session: RemoteDapSession) {
        cancellables.removeAll()
        // Re-subscribe the breakpoint store forwarding removed above.
        breakpoints.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        session.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Controls

    func perform(_ control: Control) async {
        guard let session else { return }
        switch control {
        case .continueExecution:
            await session.continueExecution()
        case .stepOver:
            await session.stepOver()
        case .stepIn:
            await session.stepIn()
        case .stepOut:
            await session.stepOut()
        case .pause:
            await session.pause()
        }
    }

    func expandVariables(reference: Int) async {
        await session?.expandVariables(reference: reference)
    }

    func selectFrame(_ frameID: Int) async {
        await session?.selectFrame(frameID)
    }

    /// Stops the active debug session (sends `disconnect`, closes the
    /// adapter). Keeps the session object for its final state.
    func stopDebugging() async {
        guard let session else { return }
        await session.stop()
    }

    /// Drops the session when the remote workspace disconnects.
    func connectionLost() {
        guard let session else { return }
        if session.isActive {
            Task { await session.stop() }
        }
        self.session = nil
        startError = nil
        launchConfigError = nil
    }
}
