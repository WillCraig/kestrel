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
    /// Watch expressions persisted across sessions in this window.
    @Published private(set) var watchExpressions: [String] = []

    private var cancellables: Set<AnyCancellable> = []
    /// Last projected text per open document path, used to map edits into
    /// breakpoint line shifts (phase 2). Cleared when a document closes.
    private var lastTextByPath: [String: String] = [:]
    private var breakpointEditHistory: [String: [BreakpointEditRecord]] = [:]

    private struct BreakpointEditRecord {
        var beforeFingerprint: BreakpointLineAnchor.Fingerprint
        var afterFingerprint: BreakpointLineAnchor.Fingerprint
        var beforeBreakpoints: [BreakpointSpec]
        var afterBreakpoints: [BreakpointSpec]
    }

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

    /// One row of the Debug tab breakpoint list.
    struct BreakpointRow: Identifiable, Equatable {
        var path: String
        var spec: BreakpointSpec
        var id: String { "\(path):\(spec.line)" }
    }

    /// Every persisted breakpoint across files, sorted by path and line,
    /// for the Debug tab list (phase 3).
    var breakpointRows: [BreakpointRow] {
        breakpoints.allSpecs.map { BreakpointRow(path: $0.path, spec: $0.spec) }
    }

    func breakpointSpec(forPath path: String, line: Int) -> BreakpointSpec? {
        breakpoints.spec(forPath: path, line: line)
    }

    /// Saves condition / hit count / log message edits for a breakpoint and
    /// resends its file's `setBreakpoints` when a session is live.
    @discardableResult
    func updateBreakpoint(
        path: String, line: Int,
        condition: String?, hitCount: String?, logMessage: String?
    ) -> Bool {
        let changed = breakpoints.update(
            path: path, line: line,
            condition: condition, hitCount: hitCount, logMessage: logMessage)
        guard changed else { return false }
        if let session, session.isActive {
            let specs = breakpoints.specs(forPath: path)
            Task { [weak session] in
                await session?.updateBreakpoints(path: path, specs: specs)
            }
        }
        return true
    }

    /// Non-nil when the live adapter lacks a capability for a saved
    /// breakpoint option; those fields are dropped from `setBreakpoints`
    /// and this note explains why in the Debug tab.
    var breakpointCapabilityNotice: String? {
        guard let caps = session?.capabilities else { return nil }
        let specs = breakpoints.breakpointsByPath.values.flatMap { $0 }
        var missing: [String] = []
        if specs.contains(where: { $0.condition != nil }), !caps.supportsConditionalBreakpoints {
            missing.append("conditional breakpoints")
        }
        if specs.contains(where: { $0.hitCount != nil }), !caps.supportsHitConditionalBreakpoints {
            missing.append("hit-count conditions")
        }
        if specs.contains(where: { $0.logMessage != nil }), !caps.supportsLogPoints {
            missing.append("log points")
        }
        guard !missing.isEmpty else { return nil }
        return "This adapter doesn't support \(missing.joined(separator: ", ")); "
            + "saved values aren't sent."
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
            let specs = breakpoints.specs(forPath: path)
            Task { [weak session] in
                await session?.updateBreakpoints(path: path, specs: specs)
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

    // MARK: - Breakpoint anchoring across edits (phase 2)

    /// Call when an edited document's text changes (from the editor's
    /// onChange or explicit model wiring). Remaps that file's stored
    /// breakpoint lines through the edit, persists them, and resends
    /// `setBreakpoints` when a session is live. Undo/redo of a recorded
    /// edit restores the exact previous breakpoint lines (including a
    /// breakpoint removed with its deleted line).
    func documentTextDidChange(path: String, oldText: String, newText: String) {
        guard oldText != newText else {
            lastTextByPath[path] = newText
            return
        }
        if lastTextByPath[path] == newText { return }
        lastTextByPath[path] = newText
        applyDocumentTextChange(path: path, oldText: oldText, newText: newText)
    }

    /// Reconciles the current open documents against the cached text
    /// snapshots, adjusting breakpoints for every document whose text
    /// changed (including non-selected documents edited by replace-all).
    func syncDocumentTexts(_ documents: [EditorDocument]) {
        var open = Set<String>()
        for document in documents {
            open.insert(document.path)
            let previous = lastTextByPath[document.path]
            if let previous, previous != document.text {
                documentTextDidChange(
                    path: document.path, oldText: previous, newText: document.text)
            } else if previous == nil {
                lastTextByPath[document.path] = document.text
            }
        }
        for path in lastTextByPath.keys where !open.contains(path) {
            lastTextByPath.removeValue(forKey: path)
            breakpointEditHistory.removeValue(forKey: path)
        }
    }

    private func applyDocumentTextChange(path: String, oldText: String, newText: String) {
        let beforeFingerprint = BreakpointLineAnchor.fingerprint(oldText)
        let afterFingerprint = BreakpointLineAnchor.fingerprint(newText)
        let current = breakpoints.specs(forPath: path)
        var history = breakpointEditHistory[path] ?? []

        // Exact undo/redo reversal of the last recorded edit: restore the
        // previous breakpoint specs verbatim so a breakpoint (and its
        // condition/log point) removed with its line comes back when the
        // deletion is undone.
        if let last = history.last,
           last.afterFingerprint == beforeFingerprint,
           last.beforeFingerprint == afterFingerprint,
           current == last.afterBreakpoints
        {
            history.removeLast()
            breakpointEditHistory[path] = history
            applyAnchoredBreakpoints(path: path, specs: last.beforeBreakpoints)
            return
        }

        let mapped = BreakpointLineAnchor.remap(
            specs: current, oldText: oldText, newText: newText)
        guard mapped != current else { return }
        if !current.isEmpty || !mapped.isEmpty {
            history.append(BreakpointEditRecord(
                beforeFingerprint: beforeFingerprint,
                afterFingerprint: afterFingerprint,
                beforeBreakpoints: current,
                afterBreakpoints: mapped))
            if history.count > 32 { history.removeFirst(history.count - 32) }
            breakpointEditHistory[path] = history
        }
        applyAnchoredBreakpoints(path: path, specs: mapped)
    }

    private func applyAnchoredBreakpoints(
        path: String, specs: [BreakpointSpec]
    ) {
        let previous = breakpoints.specs(forPath: path)
        guard specs != previous else { return }
        breakpoints.set(path: path, specs: specs)
        if let session, session.isActive {
            let updated = breakpoints.specs(forPath: path)
            Task { [weak session] in
                await session?.updateBreakpoints(path: path, specs: updated)
            }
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
        newSession.seedBreakpointSpecs(breakpoints.breakpointsByPath)
        newSession.seedWatches(watchExpressions)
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

    func selectThread(_ threadID: Int) async {
        await session?.selectThread(threadID)
    }

    /// Capability-gated DAP `restart` (phase 3): delegates to the session,
    /// which is a no-op when the adapter doesn't advertise
    /// `supportsRestartRequest`.
    func restart() async {
        await session?.restart()
    }

    /// Capability-gated DAP `restartFrame` on the selected stopped frame.
    func restartFrame() async {
        await session?.restartFrame()
    }

    // MARK: - Evaluate, watches, console (phase 2)

    /// Evaluates a console expression against the active session.
    @discardableResult
    func evaluateConsole(_ expression: String) async -> DAPEvaluateOutcome? {
        await session?.evaluateConsole(expression)
    }

    /// Adds a watch expression (kept for future sessions too).
    @discardableResult
    func addWatch(_ expression: String) -> Bool {
        let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !watchExpressions.contains(trimmed) else { return false }
        watchExpressions.append(trimmed)
        if let session {
            session.addWatch(trimmed)
        }
        return true
    }

    func removeWatch(_ expression: String) {
        watchExpressions.removeAll { $0 == expression }
        session?.removeWatch(expression)
    }

    func clearConsole() {
        session?.clearConsole()
    }

    /// Stops the active debug session (sends `disconnect`, closes the
    /// adapter). Keeps the session object for its final state.
    func stopDebugging() async {
        guard let session else { return }
        await session.stop()
    }

    #if DEBUG
    /// UI-test seam (issue #194 phase 2): installs a populated demo
    /// session so Debug-tab UI tests can render console/watches/scopes
    /// without a remote host. Release builds never compile this.
    func installUITestDemoSession() {
        let demo = RemoteDapSession.uiTestDemoSession()
        observe(demo)
        watchExpressions = demo.watches.map(\.expression)
        session = demo
        breakpoints.loadDemoBreakpoints()
    }
    #endif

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
