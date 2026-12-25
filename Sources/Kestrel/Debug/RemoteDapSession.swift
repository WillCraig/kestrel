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
    @Published private(set) var outputLines: [String] = []
    /// Non-fatal error notice (a failed step request, malformed variable
    /// reply, …) shown by the debug panel.
    @Published var failureMessage: String?

    /// Requested breakpoint lines per host file path (1-based); seeded
    /// from the persisted ``BreakpointStore`` before `start`.
    private(set) var breakpointLinesByPath: [String: Set<Int>] = [:]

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
    private var refreshGeneration = 0
    private var debuggeeExitCode: Int32?
    private var adapterExitCode: Int32?
    private var canSendBreakpoints = false
    private var outputPartial = ""

    init(client: RemoteDaemonClient) {
        self.client = client
    }

    // MARK: - Derived state

    var isActive: Bool { state.isActive }

    var stoppedLocation: DebugLocation? {
        if case .stopped(_, _, let location) = state { return location }
        return nil
    }

    /// The thread control requests act on: the stopped thread when known,
    /// else the first reported thread.
    var activeThreadID: Int? {
        if case .stopped(_, let threadID, _) = state, let threadID { return threadID }
        return threads.first?.id
    }

    /// Seeds breakpoints for the initial configuration handshake. Only
    /// meaningful before `start`; later edits go through
    /// ``updateBreakpoints(path:lines:)``.
    func seedBreakpoints(_ linesByPath: [String: Set<Int>]) {
        guard adapterSessionID == nil else { return }
        breakpointLinesByPath = linesByPath.filter { !$0.value.isEmpty }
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
                            self.appendConsole(text, stream: .stderr)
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
            for (path, lines) in breakpointLinesByPath.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                try await applyBreakpoints(path: path, lines: lines)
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
        canSendBreakpoints = false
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

    /// Replaces the breakpoint lines for a host path and resends the
    /// file's `setBreakpoints` request when the session is live. Before
    /// `start` (or after it ends) this only records the lines for the next
    /// `start`/handshake.
    func updateBreakpoints(path: String, lines: Set<Int>) async {
        let valid = lines.filter { $0 > 0 }
        let previous = breakpointLinesByPath[path]
        if valid.isEmpty {
            breakpointLinesByPath.removeValue(forKey: path)
        } else {
            breakpointLinesByPath[path] = valid
        }
        guard canSendBreakpoints, previous != (valid.isEmpty ? nil : valid) else { return }
        do {
            try await applyBreakpoints(path: path, lines: valid)
        } catch {
            failureMessage = "Couldn't set breakpoints: \(error.localizedDescription)"
        }
    }

    /// Re-sends the tracked breakpoints for `path` to the adapter even
    /// when the line set is unchanged (on file open/save/edit resync).
    /// No-op before the session is live or when the file has none.
    func resendBreakpoints(path: String) async {
        guard canSendBreakpoints else { return }
        let lines = breakpointLinesByPath[path] ?? []
        guard !lines.isEmpty else { return }
        do {
            try await applyBreakpoints(path: path, lines: lines)
            failureMessage = nil
        } catch {
            failureMessage = "Couldn't set breakpoints: \(error.localizedDescription)"
        }
    }

    private func applyBreakpoints(path: String, lines: Set<Int>) async throws {
        let sorted = lines.filter { $0 > 0 }.sorted()
        let arguments: DAPValue = .object([
            "source": .object([
                "name": .string((path as NSString).lastPathComponent),
                "path": .string(path),
            ]),
            "breakpoints": .array(sorted.map { line in
                .object(["line": .int(line)])
            }),
            "sourceModified": .bool(false),
        ])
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

    private func sendControl(_ command: String, clearsStopData: Bool) async {
        guard state.isActive else { return }
        guard let threadID = activeThreadID else {
            failureMessage = "No debuggee thread is available yet."
            return
        }
        do {
            _ = try await perform(
                command: command,
                arguments: .object(["threadId": .int(threadID)]))
            failureMessage = nil
            if clearsStopData {
                refreshGeneration &+= 1
                stackFrames = []
                scopes = []
                variablesByReference = [:]
                state = .running
            }
        } catch {
            if case .terminated = state { return }
            if case .failed = state { return }
            failureMessage = "\(command) failed: \(error.localizedDescription)"
        }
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

    /// Fetches a frame's scopes and first-level variables on demand (used
    /// when the user selects another frame in the stack list).
    func selectFrame(_ frameID: Int) async {
        let generation = refreshGeneration
        do {
            let body = try await perform(
                command: "scopes",
                arguments: .object(["frameId": .int(frameID)]))
            guard generation == refreshGeneration else { return }
            let parsed = DAPScope.list(from: body)
            scopes = parsed
            variablesByReference = [:]
            for scope in parsed where scope.variablesReference > 0 {
                let vars = try await perform(
                    command: "variables",
                    arguments: .object(["variablesReference": .int(scope.variablesReference)]))
                guard generation == refreshGeneration else { return }
                variablesByReference[scope.variablesReference] = DAPVariable.list(from: vars)
            }
        } catch {
            guard generation == refreshGeneration else { return }
            failureMessage = "Couldn't read scopes: \(error.localizedDescription)"
        }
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

    /// Answers adapter→client requests (e.g. `runInTerminal`,
    /// `startDebugging`) with an explicit failure so the adapter never
    /// stalls waiting for a reply this shell does not implement.
    private func handleAdapterRequest(_ message: DAPMessage) {
        guard let command = message.command else { return }
        let seq = nextSeq
        nextSeq += 1
        let response = DAPMessage(
            seq: seq, type: .response, command: command,
            requestSeq: message.seq, success: false,
            message: "\(command) is not supported by Kestrel")
        enqueueSend(response)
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
            let generation = refreshGeneration
            state = .stopped(
                reason: event.reason,
                threadID: event.threadID ?? threads.first?.id,
                location: nil)
            Task { [weak self] in
                await self?.refreshStopped(event: event, generation: generation)
            }
        case "continued":
            if case .terminated = state { return }
            if case .failed = state { return }
            state = .running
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
            if let text = body?["output"]?.stringValue, !text.isEmpty {
                appendOutput(text)
            }
        default:
            break
        }
    }

    private func refreshStopped(event: DAPStoppedEvent, generation: Int) async {
        guard generation == refreshGeneration else { return }
        guard state.isActive else { return }
        do {
            var threadID = event.threadID
            if let body = try await perform(command: "threads", arguments: nil) {
                guard generation == refreshGeneration else { return }
                let parsed = DAPThread.list(from: body)
                if !parsed.isEmpty { threads = parsed }
            }
            guard generation == refreshGeneration else { return }
            if threadID == nil { threadID = threads.first?.id }
            guard let threadID else { throw DAPSessionError.noThread }
            guard let stackBody = try await perform(
                command: "stackTrace",
                arguments: .object([
                    "threadId": .int(threadID),
                    "startFrame": .int(0),
                    "levels": .int(20),
                ]))
            else { throw DAPSessionError.adapter("stackTrace returned no body") }
            guard generation == refreshGeneration else { return }
            let frames = DAPStackFrame.list(from: stackBody)
            stackFrames = frames
            var location: DebugLocation?
            if let frame = frames.first {
                if let rawPath = frame.source?.path,
                   let resolved = DebugHostPathResolver.resolve(
                       path: rawPath, workspaceRoot: workspaceRoot) {
                    location = DebugLocation(
                        path: resolved, line: frame.line, column: frame.column)
                }
                if let scopesBody = try await perform(
                    command: "scopes",
                    arguments: .object(["frameId": .int(frame.id)])) {
                    guard generation == refreshGeneration else { return }
                    let parsed = DAPScope.list(from: scopesBody)
                    scopes = parsed
                    variablesByReference = [:]
                    for scope in parsed where scope.variablesReference > 0 {
                        let variablesBody = try await perform(
                            command: "variables",
                            arguments: .object([
                                "variablesReference": .int(scope.variablesReference),
                            ]))
                        guard generation == refreshGeneration else { return }
                        variablesByReference[scope.variablesReference] =
                            DAPVariable.list(from: variablesBody)
                    }
                }
            } else {
                scopes = []
                variablesByReference = [:]
            }
            guard generation == refreshGeneration else { return }
            state = .stopped(reason: event.reason, threadID: threadID, location: location)
        } catch {
            guard generation == refreshGeneration else { return }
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

    private func appendOutput(_ text: String) {
        outputPartial += text
        while let newline = outputPartial.firstIndex(of: "\n") {
            var line = String(outputPartial[..<newline])
            if line.hasSuffix("\r") { line.removeLast() }
            outputLines.append(line)
            outputPartial.removeSubrange(...newline)
        }
        if outputLines.count > 2000 {
            outputLines.removeFirst(outputLines.count - 2000)
        }
        if outputPartial.count > 16 * 1024 {
            outputPartial = String(outputPartial.suffix(16 * 1024))
        }
    }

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
