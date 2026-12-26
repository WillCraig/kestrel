// Stateful daemon DAP manager (issue #194): spawns a debug adapter
// (lldb-dap, debugpy, …) with stdin/stdout/stderr pipes, streams
// lossy-decoded stdout as DapData, drains stderr, and ends each session
// with exactly one terminal frame. Close closes stdin and escalates to
// SIGKILL after the shutdown grace; cancel ends Cancelled. Modeled on
// DaemonLsp.swift so the pipe lifecycle, backpressure and shutdown
// semantics match the language-server channel.
import Foundation

#if os(macOS)
import Darwin
import KestrelRemoteProto

private enum DapSessionMessage {
    case data([UInt8])
    case stderr(String)
    case eof
    case exited(Int32)
}

private func dapSeconds(_ duration: Duration) -> TimeInterval {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

private final class DapSession: @unchecked Sendable {
    let id: UInt64
    let pid: pid_t
    let stdinFD: Int32
    let killFlag: KillFlag
    let inputQueue: BoundedQueue<String>
    let aggregateQueue: BoundedQueue<DapSessionMessage>

    init(
        id: UInt64, pid: pid_t, stdinFD: Int32, killFlag: KillFlag, config: DapConfig
    ) {
        self.id = id
        self.pid = pid
        self.stdinFD = stdinFD
        self.killFlag = killFlag
        self.inputQueue = BoundedQueue<String>(capacity: config.inputQueueCapacity)
        self.aggregateQueue = BoundedQueue<DapSessionMessage>(
            capacity: config.readerQueueCapacity)
    }
}

private enum DapSessionState {
    case opening
    case live(DapSession)
}

/// Owns every debug-adapter session and multiplexes their frames onto the
/// response sink.
public final class DapManager: @unchecked Sendable {
    private let sink: ResponseSink
    private let config: DapConfig
    private let roots: RootSet?
    private let lock = NSLock()
    private var sessions: [UInt64: DapSessionState] = [:]

    public init(sink: ResponseSink, config: DapConfig = .default, roots: RootSet? = nil) {
        self.sink = sink
        self.config = config.sanitized()
        self.roots = roots
        ignoreSIGPIPE()
    }

    public var runningCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.filter {
            if case .live = $0 { return true }
            return false
        }.count
    }

    public func contains(_ id: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .live = sessions[id] { return true }
        return false
    }

    @discardableResult
    public func spawn(
        id: UInt64, program: String, args: [String], cwd: String?, env: [EnvEntry]
    ) -> Result<Void, DapError> {
        if program.isEmpty {
            let error = DapError.spawnFailed("empty program")
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }
        let cwdDir: String?
        if let roots {
            switch roots.resolveCwd(cwd) {
            case .success(let dir): cwdDir = dir
            case .failure(let forbidden):
                let error = DapError.forbidden(forbidden.description)
                sink.send(error.toResponse(id: id))
                return .failure(error)
            }
        } else {
            cwdDir = cwd
        }
        lock.lock()
        if sessions[id] != nil {
            lock.unlock()
            let error = DapError.duplicateId(id)
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }
        if sessions.count >= config.maxSessions {
            lock.unlock()
            let error = DapError.tooManySessions(max: config.maxSessions)
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }
        sessions[id] = .opening
        lock.unlock()

        func tearDown(_ error: DapError) -> Result<Void, DapError> {
            lock.lock()
            sessions.removeValue(forKey: id)
            lock.unlock()
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }

        var merged = ProcessInfo.processInfo.environment
        for entry in env { merged[entry.key] = entry.value }
        let child: SpawnedProcess
        do {
            child = try spawnProcess(
                program: program, args: args, cwd: cwdDir, env: merged,
                stdinPipe: true, processGroup: true)
        } catch {
            return tearDown(.spawnFailed("\(error)"))
        }
        guard let stdinFD = child.stdinWriteFD else {
            _ = kill(child.pid, SIGKILL)
            return tearDown(.spawnFailed("child stdin pipe unavailable"))
        }
        let killFlag = KillFlag()
        let session = DapSession(
            id: id, pid: child.pid, stdinFD: stdinFD, killFlag: killFlag, config: config)
        lock.lock()
        sessions[id] = .live(session)
        lock.unlock()

        if !sink.send(.dapSpawned(id: id)) {
            killFlag.raise(KillFlag.shutdown)
        }

        // Writer thread: drains bounded input into the adapter's stdin and
        // closes it on termination (delivering EOF to a polite adapter).
        Thread.detachNewThread {
            loop: while true {
                if killFlag.raw != KillFlag.none { break }
                switch session.inputQueue.pop(timeout: 0.05) {
                case .item(let data):
                    if !writeAllFD(stdinFD, Array(data.utf8)) { break loop }
                case .timeout:
                    continue
                case .closed:
                    break loop
                }
            }
            Darwin.close(stdinFD)
        }

        // Forward stderr as dap_stderr frames (lossy UTF-8) so adapter
        // diagnostics reach the debug console instead of filling the pipe.
        let stderrFD = child.stderrReadFD
        Thread.detachNewThread {
            var decoder = LossyUtf8Decoder()
            readPipeLoop(fd: stderrFD) { bytes in
                let text = decoder.push(bytes)
                if !text.isEmpty {
                    return session.aggregateQueue.push(.stderr(text))
                }
                return true
            }
            let tail = decoder.finish()
            if !tail.isEmpty {
                _ = session.aggregateQueue.push(.stderr(tail))
            }
            Darwin.close(stderrFD)
        }

        // Stdout reader: blocked pushes into the bounded aggregator queue
        // propagate backpressure to the adapter.
        let stdoutFD = child.stdoutReadFD
        let chunkSize = config.readerChunkBytes
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: max(1, chunkSize))
            while true {
                let n = buffer.withUnsafeMutableBytes { raw -> Int in
                    Darwin.read(stdoutFD, raw.baseAddress, raw.count)
                }
                if n == 0 {
                    _ = session.aggregateQueue.push(.eof)
                    break
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    _ = session.aggregateQueue.push(.eof)
                    break
                }
                let bytes = Array(buffer[0..<n])
                if !session.aggregateQueue.push(.data(bytes)) { break }
            }
            Darwin.close(stdoutFD)
        }

        // Waiter thread: polls the adapter; on termination request waits the
        // shutdown grace (stdin is already closed) then kills the process group.
        let grace = dapSeconds(config.shutdownGrace)
        Thread.detachNewThread {
            var status: Int32 = 0
            var killDeadline: Date?
            let code: Int32
            while true {
                if killFlag.raw != KillFlag.none {
                    if killDeadline == nil {
                        killDeadline = Date(timeIntervalSinceNow: grace)
                    }
                    if let killDeadline, Date() >= killDeadline {
                        killProcess(child.pid, group: true)
                    }
                }
                if pollWaitExited(child.pid, status: &status) {
                    code = waitStatusExitCode(status)
                    break
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            session.inputQueue.close()
            _ = session.aggregateQueue.push(.exited(code))
        }

        // Aggregator thread: forwards stdout as DapData, then owns the
        // terminal frame and registry removal.
        let drainGrace = dapSeconds(config.exitDrainGrace)
        Thread.detachNewThread { [self] in
            var decoder = LossyUtf8Decoder()
            var sawEOF = false
            var exitCode: Int32?
            var drainDeadline: Date?
            var outputDead = false
            var stop = false
            while !(sawEOF && exitCode != nil) && !stop {
                var wait = 0.05
                if let drainDeadline {
                    let remaining = drainDeadline.timeIntervalSinceNow
                    if remaining <= 0 { break }
                    wait = min(wait, remaining)
                }
                switch session.aggregateQueue.pop(timeout: wait) {
                case .item(.data(let bytes)):
                    let text = decoder.push(bytes)
                    if !text.isEmpty, !sink.send(.dapData(id: id, data: text)) {
                        outputDead = true
                        stop = true
                    }
                case .item(.stderr(let text)):
                    if !sink.send(.dapStderr(id: id, data: text)) {
                        outputDead = true
                        stop = true
                    }
                case .item(.eof):
                    sawEOF = true
                case .item(.exited(let code)):
                    exitCode = code
                    drainDeadline = Date(timeIntervalSinceNow: drainGrace)
                case .timeout:
                    continue
                case .closed:
                    stop = true
                }
            }
            if outputDead {
                killFlag.raise(KillFlag.shutdown)
                lock.lock()
                sessions.removeValue(forKey: id)
                lock.unlock()
                session.inputQueue.close()
                session.aggregateQueue.close()
                return
            }
            let terminal: Response
            if killFlag.raw == KillFlag.cancel {
                terminal = .error(id: id, code: .cancelled, message: "cancelled by client")
            } else {
                terminal = .exit(id: id, code: exitCode ?? -1)
            }
            let tail = decoder.finish()
            lock.lock()
            sessions.removeValue(forKey: id)
            lock.unlock()
            session.inputQueue.close()
            if !tail.isEmpty {
                if !sink.send(.dapData(id: id, data: tail)) { return }
            }
            session.aggregateQueue.close()
            sink.send(terminal)
        }
        return .success(())
    }

    @discardableResult
    public func writeData(id: UInt64, data: String) -> Result<Void, DapError> {
        lock.lock()
        let session: DapSession?
        if case .live(let live) = sessions[id] { session = live } else { session = nil }
        lock.unlock()
        guard let session else { return .failure(.notFound(id)) }
        if data.isEmpty { return .success(()) }
        if session.inputQueue.tryPush(data) { return .success(()) }
        if session.inputQueue.isClosed { return .failure(.notFound(id)) }
        return .failure(.inputQueueFull(id))
    }

    public func close(_ id: UInt64) -> Bool {
        signal(id, flag: KillFlag.shutdown)
    }

    public func cancel(_ id: UInt64) -> Bool {
        signal(id, flag: KillFlag.cancel)
    }

    private func signal(_ id: UInt64, flag: UInt8) -> Bool {
        lock.lock()
        let session: DapSession?
        if case .live(let live) = sessions[id] { session = live } else { session = nil }
        lock.unlock()
        guard let session else { return false }
        session.killFlag.raise(flag)
        return true
    }

    public func shutdown() {
        lock.lock()
        let live = sessions.values.compactMap { state -> DapSession? in
            if case .live(let session) = state { return session }
            return nil
        }
        lock.unlock()
        for session in live { session.killFlag.raise(KillFlag.shutdown) }
    }

    public func handle(_ req: Request) -> Bool {
        switch req {
        case .dapSpawn(let id, let program, let args, let cwd, let env):
            _ = spawn(id: id, program: program, args: args, cwd: cwd, env: env)
            return true
        case .dapData(let id, let data):
            _ = writeData(id: id, data: data)
            return true
        case .dapClose(let id):
            _ = close(id)
            return true
        default:
            return false
        }
    }
}

#endif
