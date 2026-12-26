import Foundation

/// Lifecycle of one remote debug adapter session (issue #194).
enum DAPSessionState: Equatable {
    case idle
    case launching
    case running
    case stopped(reason: String, threadID: Int?, location: DebugLocation?)
    case terminated(exitCode: Int32?)
    case failed(String)

    var isActive: Bool {
        switch self {
        case .launching, .running, .stopped: return true
        case .idle, .terminated, .failed: return false
        }
    }
}

/// Failures from a DAP session.
enum DAPSessionError: Error, Equatable, LocalizedError {
    case notStarted
    case adapter(String)
    case requestFailed(command: String, message: String)
    case closed
    case protocolViolation(String)
    case noThread

    var errorDescription: String? {
        switch self {
        case .notStarted:
            return "No debug adapter is running."
        case .adapter(let message):
            return message
        case .requestFailed(let command, let message):
            return "Debug adapter refused \(command): \(message)"
        case .closed:
            return "The debug adapter session closed."
        case .protocolViolation(let detail):
            return "Debug adapter protocol error: \(detail)"
        case .noThread:
            return "No debuggee thread is available."
        }
    }
}

/// One Debug Adapter Protocol client session over the daemon's DAP
/// channel (issue #194): spawns an adapter on the remote host through
/// `RemoteDaemonClient.spawnDap`, performs the `initialize` →
/// `launch`/`attach` → `setBreakpoints` → `configurationDone` handshake,
/// then serves the stopped/running loop (`threads`, `stackTrace`,
/// `scopes`, `variables`, `continue`, `next`, `stepIn`, `stepOut`,
/// `pause`, `disconnect`).
///
/// All state lives on the main actor so SwiftUI can observe it directly;
/// the session never touches the local filesystem — host paths from the
/// adapter are resolved against the workspace root and opened through the
/// remote workspace session by the host view.
@MainActor
final class RemoteDapSession: ObservableObject {
    @Published private(set) var state: DAPSessionState = .idle
    @Published private(set) var capabilities: DAPCapabilities?
    @Published private(set) var threads: [DAPThread] = []
    @Published private(set) var stackFrames: [DAPStackFrame] = []
    @Published private(set) var scopes: [DAPScope] = []
    /// Variables keyed by `variablesReference`; nested references are
    /// fetched lazily by ``expandVariables(reference:)``.
    @Published private(set) var variablesByReference: [Int: [DAPVariable]] = [:]
    /// Last adapter answer to `setBreakpoints` per host path.
    @Published private(set) var breakpointsByPath: [String: [DAPBreakpoint]] = [:]
    /// Debug console lines: adapter/debuggee `output` events plus the
    /// adapter process's own stderr (phase 2).
    @Published private(set) var consoleLines: [DAPConsoleLine] = []
    /// Plain text of ``consoleLines`` (kept for simple text assertions).
    var outputLines: [String] { consoleLines.map(\.text) }
    /// Watch expressions and their latest values (refreshed on stop and on
    /// frame/thread selection).
    @Published private(set) var watches: [DAPWatch] = []
    /// Thread and stack frame the variables/watches currently reflect.
    @Published private(set) var selectedThreadID: Int?
    @Published private(set) var selectedFrameID: Int?
    /// Last console/watch `evaluate` outcome.
    @Published private(set) var lastEvaluation: DAPEvaluateOutcome?
    /// Adapter exception details when stopped on an exception and the
    /// adapter advertised `supportsExceptionInfoRequest`.
    @Published private(set) var exceptionInfo: DAPExceptionInfo?
    /// Non-fatal error notice (a failed step request, malformed variable
    /// reply, …) shown by the debug panel.
    @Published var failureMessage: String?

    /// Requested breakpoints (line + condition/hit count/log message) per
    /// host file path (1-based); seeded from the persisted
    /// ``BreakpointStore`` before `start` (phase 3).
    private(set) var breakpointSpecsByPath: [String: [BreakpointSpec]] = [:]
    /// 1-based lines per host path (derived from ``breakpointSpecsByPath``).
    var breakpointLinesByPath: [String: Set<Int>] {
        var result: [String: Set<Int>] = [:]
        for (path, specs) in breakpointSpecsByPath {
            let lines = Set(specs.map(\.line).filter { $0 > 0 })
            if !lines.isEmpty { result[path] = lines }
        }
        return result
    }

    private let client: RemoteDaemonClient
    private var adapterSessionID: UInt64?
    private var eventsTask: Task<Void, Never>?
    private var decoder = DAPFrameDecoder()
    private var nextSeq = 1
    private var pending: [Int: CheckedContinuation<DAPMessage, Error>] = [:]
    private var sendChain: Task<Void, Never>?
    private var initializedSeen = false
    private var initializedWaiter: CheckedContinuation<Void, Error>?
    private(set) var workspaceRoot = ""
    private var launchArguments: DAPValue?
    private var refreshGeneration = 0
    private var selectionToken = 0
    private var debuggeeExitCode: Int32?
    private var adapterExitCode: Int32?
    private var canSendBreakpoints = false
    private var consolePartials: [DAPConsoleStream: String] = [:]
    private var nextConsoleLineID = 1
    #if DEBUG
    /// UI-test seam (issue #194 phase 2): populated demo state renders the
    /// Debug tab without a remote host; release builds never compile this.
    private var uiTestDemoMode = false
    #endif

    init(client: RemoteDaemonClient) {
        self.client = client
    }

    // MARK: - Derived state

    var isActive: Bool { state.isActive }

    var stoppedLocation: DebugLocation? {
        if case .stopped(_, _, let location) = state { return location }
        return nil
    }

    /// The thread control requests act on: the selected thread when a
    /// stop is active, else the stopped thread, else the first reported
    /// thread.
    var activeThreadID: Int? {
        if let selectedThreadID, threads.isEmpty || threads.contains(where: { $0.id == selectedThreadID }) {
            return selectedThreadID
        }
        if case .stopped(_, let threadID, _) = state, let threadID { return threadID }
        return threads.first?.id
    }

    var isStopped: Bool {
        if case .stopped = state { return true }
        return false
    }

    /// Whether the adapter can be asked to evaluate expressions right now.
    /// DAP has no separate "supportsEvaluate" capability flag: evaluate is
    /// a core request, and adapters that lack it answer with a failed
    /// response which surfaces as an inline error/console line. Requests
    /// are still gated on a live session.
    var canEvaluate: Bool {
        #if DEBUG
        if uiTestDemoMode { return true }
        #endif
        return adapterSessionID != nil && state.isActive
    }

    /// Whether the adapter advertises DAP `restart` (`supportsRestartRequest`)
    /// while a session is live (phase 3). lldb-dap doesn't advertise it, so
    /// restart stays hidden there.
    var canRestart: Bool {
        capabilities?.supportsRestartRequest == true
            && adapterSessionID != nil && state.isActive
    }

    /// Whether the adapter advertises `restartFrame` and the session is
    /// stopped on a selected frame (phase 3).
    var canRestartFrame: Bool {
        capabilities?.supportsRestartFrame == true && isStopped && selectedFrameID != nil
    }

    /// Seeds breakpoints for the initial configuration handshake. Only
    /// meaningful before `start`; later edits go through
    /// ``updateBreakpoints(path:lines:)`` / ``updateBreakpoints(path:specs:)``.
    func seedBreakpoints(_ linesByPath: [String: Set<Int>]) {
        seedBreakpointSpecs(linesByPath.mapValues { lines in
            lines.filter { $0 > 0 }.sorted().map { BreakpointSpec(line: $0) }
        })
    }

    /// Seeds breakpoints with their condition / hit count / log message
    /// options for the initial configuration handshake.
    func seedBreakpointSpecs(_ specsByPath: [String: [BreakpointSpec]]) {
        guard adapterSessionID == nil else { return }
        var normalized: [String: [BreakpointSpec]] = [:]
        for (path, specs) in specsByPath {
            let sorted = Self.normalizedSpecs(specs)
            if !sorted.isEmpty { normalized[path] = sorted }
        }
        breakpointSpecsByPath = normalized
    }

    /// Seeds watch expressions carried over from a previous session.
    func seedWatches(_ expressions: [String]) {
        for raw in expressions {
            let expression = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !expression.isEmpty,
                  !watches.contains(where: { $0.expression == expression }) else { continue }
            watches.append(DAPWatch(expression: expression))
        }
    }

    // MARK: - Start / stop

    /// Spawns the host adapter and completes the DAP startup handshake:
    /// `initialize`, the `launch`/`attach` request, `setBreakpoints` for
    /// seeded files after the adapter's `initialized` event, and
    /// `configurationDone`. Throws (and leaves `state` `.failed`) when
    /// the adapter cannot be spawned or refuses a request.
    func start(launch: ResolvedDebugLaunch) async throws {
        guard adapterSessionID == nil else {
            throw DAPSessionError.adapter("The debug session has already started.")
        }
        state = .launching
        failureMessage = nil
        workspaceRoot = launch.workspaceRoot
        launchArguments = launch.launchArguments
        do {
            let spawned = try await client.spawnDap(
                program: launch.adapterProgram,
                args: launch.adapterArgs,
                cwd: launch.workspaceRoot)
            adapterSessionID = spawned.id
            eventsTask = Task { [weak self] in
                do {
                    for try await event in spawned.events {
                        guard let self, !Task.isCancelled else { return }
                        switch event {
                        case .spawned:
                            break
                        case .data(let chunk):
                            self.handleIncoming(chunk)
                        case .stderr(let text):
                            self.appendConsole(text, stream: .adapter)
                        case .exited(let code):
                            self.adapterExitCode = code
                        }
                    }
                    self?.handleStreamEnded(error: nil)
                } catch {
                    self?.handleStreamEnded(error: error)
                }
            }
            let initializeArguments: DAPValue = .object([
                "clientID": .string("kestrel"),
                "clientName": .string("Kestrel"),
                "adapterID": .string(launch.adapterID),
                "pathFormat": .string("path"),
                "linesStartAt1": .bool(true),
                "columnsStartAt1": .bool(true),
                "supportsConfigurationDoneRequest": .bool(true),
                "supportsRunInTerminalRequest": .bool(false),
            ])
            let initialized = try await perform(
                command: "initialize", arguments: initializeArguments)
            capabilities = DAPCapabilities(body: initialized)
            let launchTask = Task { [weak self] in
                guard let self else { throw DAPSessionError.closed }
                return try await self.perform(
                    command: launch.request, arguments: launch.launchArguments)
            }
            try await waitForInitialized()
            canSendBreakpoints = true
            for (path, specs) in breakpointSpecsByPath.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                try await applyBreakpoints(path: path, specs: specs)
            }
            if capabilities?.supportsConfigurationDoneRequest ?? false {
                _ = try await perform(command: "configurationDone", arguments: nil)
            }
            _ = try await launchTask.value
            if case .launching = state {
                state = .running
            }
        } catch {
            let mapped = Self.mapStartError(error)
            canSendBreakpoints = false
            if let id = adapterSessionID {
                try? await client.closeDap(id: id)
            }
            failAllPending(with: mapped)
            state = .failed(mapped.localizedDescription)
            throw mapped
        }
    }

    /// Sends `disconnect` (best effort), closes the adapter process and
    /// moves to `.terminated`. Safe to call when never started.
    func stop() async {
        refreshGeneration &+= 1
        selectionToken &+= 1
        canSendBreakpoints = false
        flushConsolePartials()
        if adapterSessionID != nil || state.isActive {
            state = .terminated(exitCode: debuggeeExitCode)
        }
        if let id = adapterSessionID {
            let disconnect = DAPMessage(
                seq: nextSeq, type: .request, command: "disconnect",
                body: .object([
                    "restart": .bool(false),
                    "terminateDebuggee": .bool(true),
                ]))
            nextSeq += 1
            if let text = try? disconnect.encodedString() {
                try? await client.sendDapData(id: id, data: text)
            }
            try? await client.closeDap(id: id)
        }
        let error = DAPSessionError.closed
        failAllPending(with: error)
        resumeInitializedWaiter(with: error)
    }

    // MARK: - Breakpoints

    /// Replaces the breakpoint lines for a host path (preserving stored
    /// condition options on lines that remain) and resends the file's
    /// `setBreakpoints` request when the session is live. Before `start`
    /// (or after it ends) this only records the specs for the next
    /// `start`/handshake.
    func updateBreakpoints(path: String, lines: Set<Int>) async {
        let existing = Dictionary(
            (breakpointSpecsByPath[path] ?? []).map { ($0.line, $0) },
            uniquingKeysWith: { first, _ in first })
        let specs = lines.filter { $0 > 0 }.sorted().map { line in
            existing[line] ?? BreakpointSpec(line: line)
        }
        await updateBreakpoints(path: path, specs: specs)
    }

    /// Replaces the breakpoint specs (line + condition / hit count / log
    /// message) for a host path and resends `setBreakpoints` when live.
    func updateBreakpoints(path: String, specs: [BreakpointSpec]) async {
        let normalized = Self.normalizedSpecs(specs)
        let previous = breakpointSpecsByPath[path]
        if normalized.isEmpty {
            breakpointSpecsByPath.removeValue(forKey: path)
        } else {
            breakpointSpecsByPath[path] = normalized
        }
        guard canSendBreakpoints, previous != (normalized.isEmpty ? nil : normalized) else { return }
        do {
            try await applyBreakpoints(path: path, specs: normalized)
        } catch {
            failureMessage = "Couldn't set breakpoints: \(error.localizedDescription)"
        }
    }

    /// Re-sends the tracked breakpoints for `path` to the adapter even
    /// when the spec set is unchanged (on file open/save/edit resync).
    /// No-op before the session is live or when the file has none.
    func resendBreakpoints(path: String) async {
        guard canSendBreakpoints else { return }
        let specs = breakpointSpecsByPath[path] ?? []
        guard !specs.isEmpty else { return }
        do {
            try await applyBreakpoints(path: path, specs: specs)
            failureMessage = nil
        } catch {
            failureMessage = "Couldn't set breakpoints: \(error.localizedDescription)"
        }
    }

    private static func normalizedSpecs(_ specs: [BreakpointSpec]) -> [BreakpointSpec] {
        var byLine: [Int: BreakpointSpec] = [:]
        for spec in specs where spec.line > 0 {
            byLine[spec.line] = BreakpointSpec(
                line: spec.line, condition: spec.condition,
                hitCount: spec.hitCount, logMessage: spec.logMessage)
        }
        return byLine.values.sorted { $0.line < $1.line }
    }

    /// Builds each DAP `SourceBreakpoint`, including `condition`,
    /// `hitCondition` (hit count) and `logMessage` only when the adapter
    /// advertised the matching capability. Unsupported options are
    /// dropped silently here; the Debug tab shows a capability notice.
    func breakpointArguments(path: String, specs: [BreakpointSpec]) -> DAPValue {
        let sorted = Self.normalizedSpecs(specs)
        let caps = capabilities
        return .object([
            "source": .object([
                "name": .string((path as NSString).lastPathComponent),
                "path": .string(path),
            ]),
            "breakpoints": .array(sorted.map { spec in
                var object: [String: DAPValue] = ["line": .int(spec.line)]
                if let condition = spec.condition,
                   caps?.supportsConditionalBreakpoints == true {
                    object["condition"] = .string(condition)
                }
                if let hitCount = spec.hitCount,
                   caps?.supportsHitConditionalBreakpoints == true {
                    object["hitCondition"] = .string(hitCount)
                }
                if let logMessage = spec.logMessage,
                   caps?.supportsLogPoints == true {
                    object["logMessage"] = .string(logMessage)
                }
                return .object(object)
            }),
            "sourceModified": .bool(false),
        ])
    }

    private func applyBreakpoints(path: String, specs: [BreakpointSpec]) async throws {
        let arguments = breakpointArguments(path: path, specs: specs)
        let body = try await perform(command: "setBreakpoints", arguments: arguments)
        breakpointsByPath[path] = DAPBreakpoint.list(from: body)
    }

    // MARK: - Execution control

    func continueExecution() async {
        await sendControl("continue", clearsStopData: true)
    }

    func stepOver() async {
        await sendControl("next", clearsStopData: true)
    }

    func stepIn() async {
        await sendControl("stepIn", clearsStopData: true)
    }

    func stepOut() async {
        await sendControl("stepOut", clearsStopData: true)
    }

    func pause() async {
        await sendControl("pause", clearsStopData: false)
    }

    /// Asks the adapter to restart the debuggee (DAP `restart`). Only
    /// available when the adapter advertised `supportsRestartRequest`;
    /// otherwise this is a clean no-op. Sends the original launch/attach
    /// arguments per the DAP `RestartArguments` contract.
    func restart() async {
        guard canRestart else { return }
        let generationBefore = refreshGeneration
        var arguments: [String: DAPValue] = [:]
        if let launchArguments { arguments["arguments"] = launchArguments }
        do {
            _ = try await perform(
                command: "restart",
                arguments: arguments.isEmpty ? nil : .object(arguments))
            failureMessage = nil
            // If the adapter already emitted a fresh stopped/terminated
            // event, don't clobber it with .running.
            if generationBefore == refreshGeneration, state.isActive {
                clearStopDataForRunning()
            }
        } catch {
            if case .terminated = state { return }
            if case .failed = state { return }
            failureMessage = "restart failed: \(error.localizedDescription)"
        }
    }

    /// Restarts the selected stopped stack frame (DAP `restartFrame`).
    /// Only available when the adapter advertised `supportsRestartFrame`
    /// and a frame is selected; otherwise a clean no-op. The adapter is
    /// expected to answer and then emit a `stopped` event (reason
    /// `restart`) which refreshes the panel through the normal event path.
    func restartFrame() async {
        guard canRestartFrame, let frameID = selectedFrameID else { return }
        do {
            _ = try await perform(
                command: "restartFrame",
                arguments: .object(["frameId": .int(frameID)]))
            failureMessage = nil
        } catch {
            if case .terminated = state { return }
            if case .failed = state { return }
            failureMessage = "restartFrame failed: \(error.localizedDescription)"
        }
    }

    private func sendControl(_ command: String, clearsStopData: Bool) async {
        guard state.isActive else { return }
        guard let threadID = activeThreadID else {
            failureMessage = "No debuggee thread is available yet."
            return
        }
        let generationBefore = refreshGeneration
        do {
            _ = try await perform(
                command: command,
                arguments: .object(["threadId": .int(threadID)]))
            failureMessage = nil
            // Adapters often emit the next stopped/continued/exited event
            // immediately after the response (sometimes in the same chunk).
            // If an event already advanced the generation while awaiting
            // the response, don't clobber that new state with .running.
            if clearsStopData, generationBefore == refreshGeneration {
                clearStopDataForRunning()
            }
        } catch {
            if case .terminated = state { return }
            if case .failed = state { return }
            failureMessage = "\(command) failed: \(error.localizedDescription)"
        }
    }

    /// Clears per-stop inspection state and marks the session running.
    private func clearStopDataForRunning() {
        refreshGeneration &+= 1
        selectionToken &+= 1
        stackFrames = []
        scopes = []
        variablesByReference = [:]
        selectedFrameID = nil
        exceptionInfo = nil
        for index in watches.indices {
            watches[index].result = nil
            watches[index].type = nil
            watches[index].error = nil
            watches[index].isLoading = false
        }
        state = .running
    }

    /// Lazily loads child variables for an expandable `variablesReference`
    /// (already-loaded references are a no-op). Preserves the current
    /// stop generation so a stale stop can't repopulate the panel.
    func expandVariables(reference: Int) async {
        guard reference > 0, variablesByReference[reference] == nil else { return }
        let generation = refreshGeneration
        do {
            let body = try await perform(
                command: "variables",
                arguments: .object(["variablesReference": .int(reference)]))
            guard generation == refreshGeneration else { return }
            variablesByReference[reference] = DAPVariable.list(from: body)
        } catch {
            guard generation == refreshGeneration else { return }
            failureMessage = "Couldn't read variables: \(error.localizedDescription)"
        }
    }

    /// Selects a thread while stopped: fetches its stack trace, selects
    /// the top frame, reloads scopes/variables and refreshes watches.
    func selectThread(_ threadID: Int) async {
        guard adapterSessionID != nil, state.isActive else { return }
        guard threads.isEmpty || threads.contains(where: { $0.id == threadID }) else { return }
        selectedThreadID = threadID
        selectedFrameID = nil
        stackFrames = []
        scopes = []
        variablesByReference = [:]
        selectionToken &+= 1
        let token = selectionToken
        let generation = refreshGeneration
        do {
            let body = try await perform(
                command: "stackTrace",
                arguments: .object([
                    "threadId": .int(threadID),
                    "startFrame": .int(0),
                    "levels": .int(20),
                ]))
            guard generation == refreshGeneration, token == selectionToken else { return }
            let frames = DAPStackFrame.list(from: body)
            stackFrames = frames
            if let first = frames.first {
                selectedFrameID = first.id
                try await loadScopes(frameID: first.id, generation: generation, token: token)
            }
            guard generation == refreshGeneration, token == selectionToken else { return }
            await refreshWatches(generation: generation, token: token)
        } catch {
            guard generation == refreshGeneration, token == selectionToken else { return }
            failureMessage = "Couldn't read thread stack: \(error.localizedDescription)"
        }
    }

    /// Fetches a frame's scopes and first-level variables on demand (used
    /// when the user selects another frame in the stack list) and refreshes
    /// watches in that frame's context.
    func selectFrame(_ frameID: Int) async {
        guard adapterSessionID != nil, state.isActive else { return }
        selectedFrameID = frameID
        selectionToken &+= 1
        let token = selectionToken
        let generation = refreshGeneration
        do {
            try await loadScopes(frameID: frameID, generation: generation, token: token)
            guard generation == refreshGeneration, token == selectionToken else { return }
            await refreshWatches(generation: generation, token: token)
        } catch {
            guard generation == refreshGeneration, token == selectionToken else { return }
            failureMessage = "Couldn't read scopes: \(error.localizedDescription)"
        }
    }

    private func loadScopes(frameID: Int, generation: Int, token: Int) async throws {
        let body = try await perform(
            command: "scopes",
            arguments: .object(["frameId": .int(frameID)]))
        guard generation == refreshGeneration, token == selectionToken else { return }
        let parsed = DAPScope.list(from: body)
        scopes = parsed
        variablesByReference = [:]
        for scope in parsed where scope.variablesReference > 0 {
            let vars = try await perform(
                command: "variables",
                arguments: .object(["variablesReference": .int(scope.variablesReference)]))
            guard generation == refreshGeneration, token == selectionToken else { return }
            variablesByReference[scope.variablesReference] = DAPVariable.list(from: vars)
        }
    }

    // MARK: - Evaluate and watches (phase 2)

    /// Evaluates a console expression (`repl` context) against the selected
    /// stopped frame, echoes it in the debug console and returns the
    /// outcome (failures are reported inline, never thrown).
    @discardableResult
    func evaluateConsole(_ rawExpression: String) async -> DAPEvaluateOutcome {
        let expression = rawExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty else {
            return DAPEvaluateOutcome(expression: expression, error: "Enter an expression to evaluate.")
        }
        guard canEvaluate else {
            let outcome = DAPEvaluateOutcome(
                expression: expression,
                error: "No live debug session to evaluate in.")
            lastEvaluation = outcome
            return outcome
        }
        appendConsole("> \(expression)\n", stream: .console)
        let frameID = isStopped ? selectedFrameID : nil
        let outcome = await evaluateExpression(expression, context: "repl", frameID: frameID)
        guard adapterSessionID != nil else { return outcome }
        if let error = outcome.error {
            appendConsole("\(error)\n", stream: .stderr)
        } else if let result = outcome.result {
            appendConsole("\(result)\n", stream: .stdout)
        }
        lastEvaluation = outcome
        return outcome
    }

    /// Adds a watch expression and evaluates it immediately when stopped.
    /// Returns false for an empty/duplicate expression.
    @discardableResult
    func addWatch(_ rawExpression: String) -> Bool {
        let expression = rawExpression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expression.isEmpty,
              !watches.contains(where: { $0.expression == expression }) else { return false }
        watches.append(DAPWatch(expression: expression, isLoading: isStopped && canEvaluate))
        guard state.isActive, canEvaluate else { return true }
        let generation = refreshGeneration
        let token = selectionToken
        Task { [weak self] in
            await self?.refreshWatch(
                expression: expression, generation: generation, token: token)
        }
        return true
    }

    func removeWatch(_ expression: String) {
        watches.removeAll { $0.expression == expression }
    }

    private func evaluateExpression(
        _ expression: String, context: String, frameID: Int?
    ) async -> DAPEvaluateOutcome {
        var arguments: [String: DAPValue] = [
            "expression": .string(expression),
            "context": .string(context),
        ]
        if let frameID {
            arguments["frameId"] = .int(frameID)
        }
        do {
            let body = try await perform(
                command: "evaluate", arguments: .object(arguments))
            return DAPEvaluateOutcome(expression: expression, body: body)
        } catch {
            return DAPEvaluateOutcome(
                expression: expression, error: error.localizedDescription)
        }
    }

    private func refreshWatches(generation: Int, token: Int) async {
        let expressions = watches.map(\.expression)
        for expression in expressions {
            guard generation == refreshGeneration, token == selectionToken else { return }
            await refreshWatch(expression: expression, generation: generation, token: token)
        }
    }

    private func refreshWatch(expression: String, generation: Int, token: Int) async {
        guard let index = watches.firstIndex(where: { $0.expression == expression }) else { return }
        watches[index].isLoading = true
        watches[index].error = nil
        let frameID = isStopped ? selectedFrameID : nil
        let outcome = await evaluateExpression(expression, context: "watch", frameID: frameID)
        guard generation == refreshGeneration, token == selectionToken else { return }
        guard let current = watches.firstIndex(where: { $0.expression == expression }) else { return }
        watches[current].isLoading = false
        if let error = outcome.error {
            watches[current].result = nil
            watches[current].type = nil
            watches[current].error = error
        } else {
            watches[current].result = outcome.result ?? ""
            watches[current].type = outcome.type
            watches[current].error = nil
        }
    }

    // MARK: - Debug console (phase 2)

    /// Appends adapter/debuggee output text to the console, splitting lines
    /// per stream so partial chunks from different streams never interleave.
    private func appendConsole(_ text: String, stream: DAPConsoleStream) {
        guard !text.isEmpty else { return }
        var partial = consolePartials[stream] ?? ""
        partial += text
        while let newline = partial.firstIndex(of: "\n") {
            var line = String(partial[..<newline])
            if line.hasSuffix("\r") { line.removeLast() }
            consoleLines.append(
                DAPConsoleLine(id: nextConsoleLineID, stream: stream, text: line))
            nextConsoleLineID += 1
            partial.removeSubrange(...newline)
        }
        if consoleLines.count > 2000 {
            consoleLines.removeFirst(consoleLines.count - 2000)
        }
        if partial.count > 16 * 1024 {
            partial = String(partial.suffix(16 * 1024))
        }
        consolePartials[stream] = partial
    }

    private func flushConsolePartials() {
        for stream in [DAPConsoleStream.stdout, .stderr, .console, .adapter] {
            guard var partial = consolePartials[stream], !partial.isEmpty else { continue }
            if partial.hasSuffix("\r") { partial.removeLast() }
            consoleLines.append(
                DAPConsoleLine(id: nextConsoleLineID, stream: stream, text: partial))
            nextConsoleLineID += 1
            consolePartials.removeValue(forKey: stream)
        }
        if consoleLines.count > 2000 {
            consoleLines.removeFirst(consoleLines.count - 2000)
        }
    }

    /// Clears the debug console lines (the session stays live).
    func clearConsole() {
        consoleLines.removeAll()
        consolePartials.removeAll()
    }

    // MARK: - DAP request plumbing

    private func perform(command: String, arguments: DAPValue?) async throws -> DAPValue? {
        let response = try await requestResponse(command: command, arguments: arguments)
        guard response.success == true else {
            throw DAPSessionError.requestFailed(
                command: command,
                message: response.message?.isEmpty == false
                    ? response.message! : "request was rejected")
        }
        return response.body
    }

    private func requestResponse(command: String, arguments: DAPValue?) async throws -> DAPMessage {
        guard adapterSessionID != nil else { throw DAPSessionError.notStarted }
        let seq = nextSeq
        nextSeq += 1
        let message = DAPMessage(
            seq: seq, type: .request, command: command, body: arguments)
        return try await withCheckedThrowingContinuation { continuation in
            pending[seq] = continuation
            enqueueSend(message)
        }
    }

    private func enqueueSend(_ message: DAPMessage) {
        let previous = sendChain
        sendChain = Task { [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await self.deliver(message)
            } catch {
                self.failRequest(
                    seq: message.seq,
                    error: DAPSessionError.adapter(error.localizedDescription))
            }
        }
    }

    private func deliver(_ message: DAPMessage) async throws {
        guard let id = adapterSessionID else { throw DAPSessionError.closed }
        let text = try message.encodedString()
        try await client.sendDapData(id: id, data: text)
    }

    private func failRequest(seq: Int, error: Error) {
        pending.removeValue(forKey: seq)?.resume(throwing: error)
    }

    private func failAllPending(with error: Error) {
        let waiters = pending
        pending.removeAll()
        for waiter in waiters.values { waiter.resume(throwing: error) }
    }

    private func waitForInitialized() async throws {
        if initializedSeen { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if initializedSeen {
                continuation.resume()
            } else {
                initializedWaiter = continuation
            }
        }
    }

    private func resumeInitializedWaiter(with error: Error) {
        guard let waiter = initializedWaiter else { return }
        initializedWaiter = nil
        waiter.resume(throwing: error)
    }

    // MARK: - Incoming messages

    private func handleIncoming(_ chunk: String) {
        decoder.append(Data(chunk.utf8))
        while true {
            let message: DAPMessage?
            do {
                message = try decoder.nextMessage()
            } catch {
                handleProtocolFailure(error)
                return
            }
            guard let message else { return }
            route(message)
        }
    }

    private func route(_ message: DAPMessage) {
        switch message.type {
        case .response:
            guard let requestSeq = message.requestSeq,
                  let waiter = pending.removeValue(forKey: requestSeq) else { return }
            waiter.resume(returning: message)
        case .event:
            if let event = message.event {
                handleEvent(name: event, body: message.body)
            }
        case .request:
            handleAdapterRequest(message)
        }
    }

    /// Answers adapter→client requests (phase 3): `source` reads a host
    /// file through the daemon filesystem and returns its content;
    /// `runInTerminal` and unknown requests get an explicit DAP error
    /// response so the adapter never stalls waiting for a reply this
    /// shell does not implement. Failures never end the session.
    private func handleAdapterRequest(_ message: DAPMessage) {
        guard let command = message.command else { return }
        switch command {
        case "source":
            Task { [weak self] in
                await self?.handleSourceRequest(message)
            }
        case "runInTerminal":
            enqueueAdapterResponse(makeAdapterErrorResponse(
                for: message,
                message: "runInTerminal is not supported by Kestrel: "
                    + "debug adapters must launch the debuggee themselves."))
        default:
            enqueueAdapterResponse(makeAdapterErrorResponse(
                for: message,
                message: "\(command) is not supported by Kestrel"))
        }
    }

    private func enqueueAdapterResponse(_ message: DAPMessage) {
        enqueueSend(message)
    }

    private func makeAdapterResponse(for request: DAPMessage, body: DAPValue) -> DAPMessage {
        let seq = nextSeq
        nextSeq += 1
        return DAPMessage(
            seq: seq, type: .response, command: request.command ?? "",
            requestSeq: request.seq, success: true, body: body)
    }

    /// DAP error response form: `success: false`, short `message`, and
    /// `body.error` with `id`/`format`/`showUser` (matching real adapters
    /// such as lldb-dap).
    private func makeAdapterErrorResponse(for request: DAPMessage, message: String) -> DAPMessage {
        let seq = nextSeq
        nextSeq += 1
        return DAPMessage(
            seq: seq, type: .response, command: request.command ?? "",
            requestSeq: request.seq, success: false, message: message,
            body: .object([
                "error": .object([
                    "id": .int(1001),
                    "format": .string(message),
                    "showUser": .bool(true),
                ]),
            ]))
    }

    /// DAP `source` request: `{source: {path?, sourceReference?}, sourceReference?}`.
    /// Host paths (absolute, workspace-relative or file://) are read in
    /// chunks through the daemon's `fs_read`; in-memory `sourceReference`s
    /// have no daemon-side mapping and get an error response.
    private func handleSourceRequest(_ message: DAPMessage) async {
        let source = message.body?["source"]
        let rawPath = source?["path"]?.stringValue
        let reference = message.body?["sourceReference"]?.intValue
            ?? source?["sourceReference"]?.intValue
        guard let rawPath,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let detail: String
            if let reference, reference > 0 {
                detail = "Kestrel can't serve source reference \(reference): "
                    + "only host files with a path can be read."
            } else {
                detail = "source request has no path."
            }
            enqueueAdapterResponse(makeAdapterErrorResponse(for: message, message: detail))
            return
        }
        guard let resolved = DebugHostPathResolver.resolve(
            path: rawPath, workspaceRoot: workspaceRoot) else {
            enqueueAdapterResponse(makeAdapterErrorResponse(
                for: message, message: "source request has an invalid path."))
            return
        }
        do {
            let content = try await readHostSource(path: resolved)
            enqueueAdapterResponse(makeAdapterResponse(
                for: message,
                body: .object([
                    "content": .string(content),
                    "mimeType": .string(Self.mimeType(forPath: resolved)),
                ])))
        } catch {
            enqueueAdapterResponse(makeAdapterErrorResponse(
                for: message,
                message: "Couldn't read source \(resolved): \(error.localizedDescription)"))
        }
    }

    /// Reads a whole host source file through the daemon in `fs_read`
    /// slices (each at most 1 MiB, bounded to 16 MiB total).
    private func readHostSource(path: String) async throws -> String {
        let chunk = 1024 * 1024
        let limit = 16 * 1024 * 1024
        var content = ""
        var offset: UInt64 = 0
        while true {
            let read = try await client.readFile(
                path: path, offset: offset, maxBytes: chunk)
            content += read.data
            offset += UInt64(read.data.utf8.count)
            if read.eof { break }
            if read.data.isEmpty { break }
            if content.utf8.count >= limit {
                throw DAPSessionError.adapter("source file is larger than 16 MiB")
            }
        }
        return content
    }

    /// MIME type hint for a DAP `source` response, by file extension.
    static func mimeType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return "text/x-swift"
        case "c", "h": return "text/x-c"
        case "m", "mm": return "text/x-objc"
        case "cc", "cpp", "cxx", "hpp", "hh": return "text/x-c++"
        case "py": return "text/x-python"
        case "rs": return "text/x-rust"
        case "go": return "text/x-go"
        case "java": return "text/x-java"
        case "kt", "kts": return "text/x-kotlin"
        case "js", "mjs", "cjs": return "text/javascript"
        case "ts", "tsx": return "text/typescript"
        case "json": return "application/json"
        case "md": return "text/markdown"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "sh", "bash", "zsh": return "text/x-shellscript"
        default: return "text/plain"
        }
    }

    private func handleEvent(name: String, body: DAPValue?) {
        switch name {
        case "initialized":
            initializedSeen = true
            if let waiter = initializedWaiter {
                initializedWaiter = nil
                waiter.resume()
            }
        case "stopped":
            let event = DAPStoppedEvent(body: body)
            refreshGeneration &+= 1
            selectionToken &+= 1
            let generation = refreshGeneration
            let token = selectionToken
            selectedThreadID = event.threadID ?? threads.first?.id
            selectedFrameID = nil
            exceptionInfo = nil
            state = .stopped(
                reason: event.reason,
                threadID: event.threadID ?? threads.first?.id,
                location: nil)
            Task { [weak self] in
                await self?.refreshStopped(
                    event: event, generation: generation, token: token)
            }
        case "continued":
            if case .terminated = state { return }
            if case .failed = state { return }
            clearStopDataForRunning()
        case "terminated":
            handleTerminated()
        case "exited":
            if let code = body?["exitCode"]?.intValue {
                debuggeeExitCode = Int32(clamping: code)
            }
            if case .terminated = state {
                state = .terminated(exitCode: debuggeeExitCode)
            }
        case "output":
            let event = DAPOutputEvent(body: body)
            if !event.output.isEmpty {
                appendConsole(event.output, stream: event.stream)
            }
        default:
            break
        }
    }

    private func refreshStopped(
        event: DAPStoppedEvent, generation: Int, token: Int
    ) async {
        guard generation == refreshGeneration, token == selectionToken else { return }
        guard state.isActive else { return }
        do {
            var threadID = event.threadID
            if let body = try await perform(command: "threads", arguments: nil) {
                guard generation == refreshGeneration else { return }
                let parsed = DAPThread.list(from: body)
                if !parsed.isEmpty { threads = parsed }
            }
            guard generation == refreshGeneration, token == selectionToken else { return }
            if threadID == nil { threadID = threads.first?.id }
            guard let threadID else { throw DAPSessionError.noThread }
            selectedThreadID = threadID
            guard let stackBody = try await perform(
                command: "stackTrace",
                arguments: .object([
                    "threadId": .int(threadID),
                    "startFrame": .int(0),
                    "levels": .int(20),
                ]))
            else { throw DAPSessionError.adapter("stackTrace returned no body") }
            guard generation == refreshGeneration, token == selectionToken else { return }
            let frames = DAPStackFrame.list(from: stackBody)
            stackFrames = frames
            var location: DebugLocation?
            if let frame = frames.first {
                selectedFrameID = frame.id
                if let rawPath = frame.source?.path,
                   let resolved = DebugHostPathResolver.resolve(
                       path: rawPath, workspaceRoot: workspaceRoot) {
                    location = DebugLocation(
                        path: resolved, line: frame.line, column: frame.column)
                }
                try await loadScopes(
                    frameID: frame.id, generation: generation, token: token)
            } else {
                selectedFrameID = nil
                scopes = []
                variablesByReference = [:]
            }
            guard generation == refreshGeneration, token == selectionToken else { return }
            if event.reason == "exception",
               capabilities?.supportsExceptionInfoRequest == true {
                if let infoBody = try? await perform(
                    command: "exceptionInfo",
                    arguments: .object(["threadId": .int(threadID)])) {
                    guard generation == refreshGeneration, token == selectionToken else { return }
                    exceptionInfo = DAPExceptionInfo(body: infoBody)
                }
            }
            guard generation == refreshGeneration, token == selectionToken else { return }
            state = .stopped(reason: event.reason, threadID: threadID, location: location)
            await refreshWatches(generation: generation, token: token)
        } catch {
            guard generation == refreshGeneration, token == selectionToken else { return }
            if case .terminated = state { return }
            if case .failed = state { return }
            failureMessage = "Couldn't read the stopped state: \(error.localizedDescription)"
            state = .stopped(
                reason: event.reason,
                threadID: event.threadID ?? threads.first?.id,
                location: nil)
        }
    }

    private func handleTerminated() {
        refreshGeneration &+= 1
        selectionToken &+= 1
        flushConsolePartials()
        state = .terminated(exitCode: debuggeeExitCode)
        canSendBreakpoints = false
        guard let id = adapterSessionID else { return }
        let seq = nextSeq
        nextSeq += 1
        let disconnect = DAPMessage(
            seq: seq, type: .request, command: "disconnect",
            body: .object([
                "restart": .bool(false),
                "terminateDebuggee": .bool(false),
            ]))
        Task { [weak self] in
            guard let self else { return }
            if let text = try? disconnect.encodedString() {
                try? await self.client.sendDapData(id: id, data: text)
            }
            try? await self.client.closeDap(id: id)
        }
    }

    private func handleStreamEnded(error: Error?) {
        refreshGeneration &+= 1
        selectionToken &+= 1
        flushConsolePartials()
        canSendBreakpoints = false
        adapterSessionID = nil
        eventsTask = nil
        let closedError: Error = error ?? DAPSessionError.closed
        failAllPending(with: closedError)
        resumeInitializedWaiter(with: closedError)
        if case .terminated = state {
            if let code = debuggeeExitCode {
                state = .terminated(exitCode: code)
            } else if let code = adapterExitCode {
                state = .terminated(exitCode: code)
            }
            return
        }
        if case .failed = state { return }
        if let code = debuggeeExitCode {
            state = .terminated(exitCode: code)
            return
        }
        let detail: String
        if let error, !(error is DAPSessionError) {
            detail = error.localizedDescription
        } else if let code = adapterExitCode {
            detail = "The debug adapter exited with code \(code)."
        } else {
            detail = "The debug adapter stopped unexpectedly."
        }
        state = .failed(detail)
        failureMessage = detail
    }

    private func handleProtocolFailure(_ error: Error) {
        let sessionError = DAPSessionError.protocolViolation(error.localizedDescription)
        failureMessage = sessionError.localizedDescription
        refreshGeneration &+= 1
        canSendBreakpoints = false
        failAllPending(with: sessionError)
        resumeInitializedWaiter(with: sessionError)
        guard adapterSessionID != nil else { return }
        state = .failed(sessionError.localizedDescription)
    }

    #if DEBUG
    /// UI-test seam: a non-networked, stopped demo session with threads,
    /// frames, scopes, watches and console lines for UI screenshots.
    static func uiTestDemoSession() -> RemoteDapSession {
        let demo = RemoteDapSession(client: RemoteDaemonClient())
        demo.uiTestDemoMode = true
        demo.state = .stopped(reason: "breakpoint", threadID: 1, location: nil)
        demo.capabilities = DAPCapabilities(body: .object([
            "supportsConfigurationDoneRequest": .bool(true),
            "supportsConditionalBreakpoints": .bool(true),
            "supportsHitConditionalBreakpoints": .bool(true),
            "supportsLogPoints": .bool(true),
            "supportsExceptionInfoRequest": .bool(true),
        ]))
        demo.threads = [
            DAPThread(id: 1, name: "main"),
            DAPThread(id: 2, name: "worker"),
        ]
        demo.selectedThreadID = 1
        let source = DAPSource(name: "main.c", path: "/host/workspace/src/main.c")
        demo.stackFrames = [
            DAPStackFrame(id: 100, name: "add", source: source, line: 3, column: 15),
            DAPStackFrame(id: 101, name: "main", source: source, line: 7, column: 18),
        ]
        demo.selectedFrameID = 100
        demo.scopes = [
            DAPScope(name: "Locals", variablesReference: 1000, expensive: false),
            DAPScope(name: "Globals", variablesReference: 0, expensive: false),
        ]
        demo.variablesByReference = [
            1000: [
                DAPVariable(name: "a", value: "40", type: "int", variablesReference: 0),
                DAPVariable(name: "b", value: "2", type: "int", variablesReference: 0),
                DAPVariable(name: "obj", value: "Object", type: "Obj", variablesReference: 1001),
            ],
            1001: [
                DAPVariable(name: "field", value: "7", type: "int", variablesReference: 0),
            ],
        ]
        demo.watches = [
            DAPWatch(expression: "a + b", result: "42", type: "int"),
            DAPWatch(expression: "obj.field", result: "7", type: "int"),
        ]
        demo.consoleLines = [
            DAPConsoleLine(id: 1, stream: .console, text: "> a + b"),
            DAPConsoleLine(id: 2, stream: .stdout, text: "42"),
            DAPConsoleLine(id: 3, stream: .stdout, text: "result=42"),
            DAPConsoleLine(id: 4, stream: .stderr, text: "warning: sample debuggee stderr"),
            DAPConsoleLine(id: 5, stream: .adapter, text: "lldb-dap: adapter ready"),
        ]
        demo.nextConsoleLineID = 6
        return demo
    }
    #endif

    private static func mapStartError(_ error: Error) -> DAPSessionError {
        if let error = error as? DAPSessionError { return error }
        if let error = error as? RemoteClientError {
            switch error {
            case .capabilityNotNegotiated(.dap):
                return .adapter(
                    "Host daemon too old: kestrel-remote on this host does not advertise "
                    + "the DAP capability. Update kestrel-remote on the host to debug.")
            case .daemon(let code, let message):
                if code == .notImplemented {
                    return .adapter(
                        "Host daemon too old: kestrel-remote on this host does not support "
                        + "DAP sessions. Update kestrel-remote on the host to debug.")
                }
                return .adapter(message.isEmpty ? "The host daemon refused the debug adapter." : message)
            default:
                return .adapter(error.localizedDescription)
            }
        }
        return .adapter(error.localizedDescription)
    }
}
