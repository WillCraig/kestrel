// Stateful daemon PTY manager: forkpty sessions with bounded input queues,
// 2 ms / 16 KiB output batching, resize, close/cancel and process-group
// termination on shutdown. Ported from core/crates/remote/src/pty.rs.
import Foundation

#if os(macOS)
import Darwin
import KestrelRemoteProto

private enum PtyBatchMessage {
    case data([UInt8])
    case eof
    case exited(Int32)
}

private func seconds(_ duration: Duration) -> TimeInterval {
    let components = duration.components
    return Double(components.seconds) + Double(components.attoseconds) / 1e18
}

private final class PtySession: @unchecked Sendable {
    let id: UInt64
    let pid: pid_t
    let killFlag: KillFlag
    let inputQueue: BoundedQueue<String>
    let batchQueue: BoundedQueue<PtyBatchMessage>
    private let masterLock = NSLock()
    private var master: Int32
    private var masterClosed = false
    private let exitedLock = NSLock()
    private var exitedFlag = false

    init(
        id: UInt64, pid: pid_t, master: Int32, killFlag: KillFlag, config: PtyConfig
    ) {
        self.id = id
        self.pid = pid
        self.killFlag = killFlag
        self.master = master
        self.inputQueue = BoundedQueue<String>(capacity: config.inputQueueCapacity)
        self.batchQueue = BoundedQueue<PtyBatchMessage>(capacity: config.readerQueueCapacity)
    }

    var childExited: Bool {
        exitedLock.lock()
        defer { exitedLock.unlock() }
        return exitedFlag
    }

    func markChildExited() {
        exitedLock.lock()
        exitedFlag = true
        exitedLock.unlock()
        inputQueue.close()
    }

    func readMaster(into buffer: inout [UInt8]) -> Int {
        buffer.withUnsafeMutableBytes { raw -> Int in
            Darwin.read(master, raw.baseAddress, raw.count)
        }
    }

    func writeMaster(_ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            if killFlag.raw != KillFlag.none || childExited { return false }
            var event = pollfd(fd: master, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&event, 1, 50)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            let end = min(offset + 1024, bytes.count)
            let chunk = Array(bytes[offset..<end])
            masterLock.lock()
            if masterClosed {
                masterLock.unlock()
                return false
            }
            let n = chunk.withUnsafeBytes { raw -> Int in
                Darwin.write(master, raw.baseAddress, raw.count)
            }
            masterLock.unlock()
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    func resize(cols: UInt16, rows: UInt16) -> Result<Void, PtyError> {
        var size = winsize(
            ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        masterLock.lock()
        defer { masterLock.unlock() }
        if masterClosed {
            return .failure(.resizeFailed("pty session closed"))
        }
        if ioctl(master, TIOCSWINSZ, &size) != 0 {
            return .failure(.resizeFailed(posixErrorMessage(errno)))
        }
        return .success(())
    }

    func closeMaster() {
        masterLock.lock()
        if !masterClosed {
            masterClosed = true
            if master >= 0 { Darwin.close(master) }
        }
        masterLock.unlock()
    }
}

private enum PtySessionState {
    case opening
    case live(PtySession)
}

/// Owns every live PTY session and multiplexes their frames onto the sink.
public final class PtyManager: @unchecked Sendable {
    private let sink: ResponseSink
    private let config: PtyConfig
    private let roots: RootSet?
    private let lock = NSLock()
    private var sessions: [UInt64: PtySessionState] = [:]

    public init(sink: ResponseSink, config: PtyConfig = .default, roots: RootSet? = nil) {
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
    public func open(
        id: UInt64, command: String?, args: [String], cwd: String?, env: [EnvEntry],
        cols: UInt16, rows: UInt16
    ) -> Result<Void, PtyError> {
        do {
            try validateSize(cols: cols, rows: rows)
        } catch let error as PtyError {
            sink.send(error.toResponse(id: id))
            return .failure(error)
        } catch {
            return .failure(.spawnFailed("\(error)"))
        }
        let cwdString: String?
        if let roots {
            switch roots.resolveCwd(cwd) {
            case .success(let dir): cwdString = dir
            case .failure(let forbidden):
                let error = PtyError.forbidden(forbidden.description)
                sink.send(error.toResponse(id: id))
                return .failure(error)
            }
        } else {
            cwdString = cwd
        }
        lock.lock()
        if sessions[id] != nil {
            lock.unlock()
            let error = PtyError.duplicateId(id)
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }
        if sessions.count >= config.maxSessions {
            lock.unlock()
            let error = PtyError.tooManySessions(max: config.maxSessions)
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }
        sessions[id] = .opening
        lock.unlock()

        func tearDown(_ error: PtyError) -> Result<Void, PtyError> {
            lock.lock()
            sessions.removeValue(forKey: id)
            lock.unlock()
            sink.send(error.toResponse(id: id))
            return .failure(error)
        }

        let spec = buildCommand(
            command: command, args: args, cwd: cwdString, env: env)
        let spawned: (pid: pid_t, master: Int32)
        do {
            spawned = try spawnPty(
                program: spec.program, args: spec.args, cwd: spec.cwd, env: spec.env,
                cols: cols, rows: rows)
        } catch {
            return tearDown(.spawnFailed("\(error)"))
        }
        let killFlag = KillFlag()
        let session = PtySession(
            id: id, pid: spawned.pid, master: spawned.master, killFlag: killFlag, config: config)
        lock.lock()
        sessions[id] = .live(session)
        lock.unlock()

        if !sink.send(.ptyOpened(id: id)) {
            killFlag.raise(KillFlag.shutdown)
        }

        let writerGroup = DispatchGroup()
        writerGroup.enter()
        Thread.detachNewThread {
            while true {
                if killFlag.raw != KillFlag.none || session.childExited { break }
                switch session.inputQueue.pop(timeout: 0.05) {
                case .item(let data):
                    if !session.writeMaster(Array(data.utf8)) { break }
                case .timeout:
                    continue
                case .closed:
                    break
                }
                if session.childExited { break }
            }
            writerGroup.leave()
        }

        // Reader thread: blocked pushes into the bounded batcher queue
        // propagate backpressure to the child through the PTY buffer.
        let chunkSize = config.readerChunkBytes
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: max(1, chunkSize))
            while true {
                let n = session.readMaster(into: &buffer)
                if n == 0 {
                    _ = session.batchQueue.push(.eof)
                    break
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    _ = session.batchQueue.push(.eof)
                    break
                }
                let bytes = Array(buffer[0..<n])
                if !session.batchQueue.push(.data(bytes)) { break }
            }
            _ = self
        }

        // Waiter thread: polls the child, escalates SIGHUP to SIGKILL, and
        // reports the exit code to the batcher.
        Thread.detachNewThread { [self] in
            var status: Int32 = 0
            var lastKill: Date?
            var killRounds = 0
            let code: Int32
            while true {
                if killFlag.raw != KillFlag.none {
                    let due = lastKill.map { Date().timeIntervalSince($0) >= 0.2 } ?? true
                    if due {
                        if killRounds == 0 {
                            signalProcessGroup(spawned.pid, signal: SIGHUP)
                        } else {
                            killProcess(spawned.pid, group: true)
                        }
                        killRounds += 1
                        lastKill = Date()
                    }
                }
                if pollWaitExited(spawned.pid, status: &status) {
                    code = waitStatusExitCode(status)
                    break
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            session.markChildExited()
            _ = session.batchQueue.push(.exited(code))
            _ = self
        }

        // Batcher thread: coalesces reads into frames and owns the terminal
        // frame and registry removal.
        let batchWindow = seconds(config.batchWindow)
        let batchMaxBytes = config.batchMaxBytes
        Thread.detachNewThread { [self] in
            var batcher = OutputBatcher(maxBytes: batchMaxBytes)
            var deadline: Date?
            var sawEOF = false
            var exitCode: Int32?
            var outputDead = false
            var stop = false
            while !(sawEOF && exitCode != nil) && !stop {
                let message: PtyBatchMessage?
                if batcher.pendingBytes > 0, let currentDeadline = deadline {
                    let remaining = currentDeadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        if let text = batcher.flush() {
                            if !sink.send(.ptyOutput(id: id, data: text)) {
                                outputDead = true
                                break
                            }
                        }
                        deadline = nil
                        continue
                    }
                    switch session.batchQueue.pop(timeout: remaining) {
                    case .item(let value): message = value
                    case .timeout:
                        if let text = batcher.flush() {
                            if !sink.send(.ptyOutput(id: id, data: text)) {
                                outputDead = true
                            }
                        }
                        deadline = nil
                        continue
                    case .closed:
                        stop = true
                        message = nil
                    }
                } else {
                    switch session.batchQueue.pop(timeout: nil) {
                    case .item(let value): message = value
                    case .closed, .timeout:
                        stop = true
                        message = nil
                    }
                }
                guard let message else { break }
                switch message {
                case .data(let bytes):
                    if batcher.pendingBytes == 0 {
                        deadline = Date(timeIntervalSinceNow: batchWindow)
                    }
                    if let text = batcher.push(bytes) {
                        deadline =
                            batcher.pendingBytes > 0
                            ? Date(timeIntervalSinceNow: batchWindow) : nil
                        if !sink.send(.ptyOutput(id: id, data: text)) {
                            outputDead = true
                            stop = true
                        }
                    }
                case .eof:
                    sawEOF = true
                case .exited(let code):
                    exitCode = code
                }
            }
            if outputDead {
                killFlag.raise(KillFlag.shutdown)
                lock.lock()
                sessions.removeValue(forKey: id)
                lock.unlock()
                session.inputQueue.close()
                session.batchQueue.close()
                return
            }
            let terminal: Response
            if killFlag.raw == KillFlag.cancel {
                terminal = .error(id: id, code: .cancelled, message: "cancelled by client")
            } else {
                terminal = .exit(id: id, code: exitCode ?? -1)
            }
            let tail = batcher.finish()
            lock.lock()
            sessions.removeValue(forKey: id)
            lock.unlock()
            session.markChildExited()
            session.inputQueue.close()
            writerGroup.wait()
            session.closeMaster()
            if let tail {
                if !sink.send(.ptyOutput(id: id, data: tail)) { return }
            }
            sink.send(terminal)
        }
        return .success(())
    }

    @discardableResult
    public func input(id: UInt64, data: String) -> Result<Void, PtyError> {
        lock.lock()
        let session: PtySession?
        if case .live(let live) = sessions[id] { session = live } else { session = nil }
        lock.unlock()
        guard let session else { return .failure(.notFound(id)) }
        if data.isEmpty { return .success(()) }
        if session.inputQueue.tryPush(data) { return .success(()) }
        if session.inputQueue.isClosed { return .failure(.notFound(id)) }
        return .failure(.inputQueueFull(id))
    }

    @discardableResult
    public func resize(id: UInt64, cols: UInt16, rows: UInt16) -> Result<Void, PtyError> {
        do {
            try validateSize(cols: cols, rows: rows)
        } catch let error as PtyError {
            return .failure(error)
        } catch {
            return .failure(.resizeFailed("\(error)"))
        }
        lock.lock()
        let session: PtySession?
        if case .live(let live) = sessions[id] { session = live } else { session = nil }
        lock.unlock()
        guard let session else { return .failure(.notFound(id)) }
        return session.resize(cols: cols, rows: rows)
    }

    public func close(_ id: UInt64) -> Bool {
        signal(id, flag: KillFlag.shutdown)
    }

    public func cancel(_ id: UInt64) -> Bool {
        signal(id, flag: KillFlag.cancel)
    }

    private func signal(_ id: UInt64, flag: UInt8) -> Bool {
        lock.lock()
        let session: PtySession?
        if case .live(let live) = sessions[id] { session = live } else { session = nil }
        lock.unlock()
        guard let session else { return false }
        session.killFlag.raise(flag)
        return true
    }

    public func shutdown() {
        lock.lock()
        let live = sessions.values.compactMap { state -> PtySession? in
            if case .live(let session) = state { return session }
            return nil
        }
        lock.unlock()
        for session in live { session.killFlag.raise(KillFlag.shutdown) }
    }

    public func handle(_ req: Request) -> Bool {
        switch req {
        case .ptyOpen(let id, let command, let args, let cwd, let env, let cols, let rows):
            _ = open(
                id: id, command: command, args: args, cwd: cwd, env: env, cols: cols, rows: rows)
            return true
        case .ptyInput(let id, let data):
            _ = input(id: id, data: data)
            return true
        case .ptyResize(let id, let cols, let rows):
            _ = resize(id: id, cols: cols, rows: rows)
            return true
        case .ptyClose(let id):
            _ = close(id)
            return true
        default:
            return false
        }
    }
}

#endif
