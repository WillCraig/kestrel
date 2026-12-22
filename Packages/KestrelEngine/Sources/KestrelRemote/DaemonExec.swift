// Stateful daemon Exec manager: spawn children in their own process group,
// stream stdout/stderr as Output frames, support stdin, timeouts, cancel and
// daemon-shutdown termination, always ending with exactly one terminal frame.
// Ported from core/crates/remote/src/exec.rs.
import Foundation

#if os(macOS)
import Darwin
import KestrelRemoteProto

final class KillFlag: @unchecked Sendable {
    static let none: UInt8 = 0
    static let shutdown: UInt8 = 1
    static let cancel: UInt8 = 2

    private let lock = NSLock()
    private var value: UInt8 = 0

    func raise(_ flag: UInt8) {
        lock.lock()
        if flag > value { value = flag }
        lock.unlock()
    }

    var raw: UInt8 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

func ignoreSIGPIPE() {
    _ = signal(SIGPIPE, SIG_IGN)
}

/// Owns every running exec and multiplexes their frames onto the sink.
public final class ExecManager: @unchecked Sendable {
    private let sink: ResponseSink
    private let roots: RootSet?
    private let lock = NSLock()
    private var registry: [UInt64: KillFlag] = [:]

    public init(sink: ResponseSink, roots: RootSet? = nil) {
        self.sink = sink
        self.roots = roots
        ignoreSIGPIPE()
    }

    public var runningCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return registry.count
    }

    /// Handles `Exec` requests; returns false for anything else.
    public func handle(_ req: Request) -> Bool {
        guard case .exec(
            let id, let program, let args, let cwd, let env, let stdin, let timeoutMs) = req
        else { return false }
        spawn(
            id: id, program: program, args: args, cwd: cwd, env: env, stdin: stdin,
            timeoutMs: timeoutMs)
        return true
    }

    public func spawn(
        id: UInt64, program: String, args: [String], cwd: String?, env: [EnvEntry],
        stdin: String?, timeoutMs: UInt64?
    ) {
        let resolvedCwd: String?
        if let roots {
            switch roots.resolveCwd(cwd) {
            case .success(let dir): resolvedCwd = dir
            case .failure(let forbidden):
                sink.send(.error(id: id, code: .forbidden, message: forbidden.description))
                return
            }
        } else {
            resolvedCwd = cwd
        }

        let flag = KillFlag()
        lock.lock()
        if registry[id] != nil {
            lock.unlock()
            sink.send(
                .error(
                    id: id, code: .invalidInput,
                    message: "exec id \(id) is already running"))
            return
        }
        registry[id] = flag
        lock.unlock()

        var merged = ProcessInfo.processInfo.environment
        for entry in env { merged[entry.key] = entry.value }

        let child: SpawnedProcess
        do {
            child = try spawnProcess(
                program: program, args: args, cwd: resolvedCwd, env: merged,
                stdinPipe: stdin != nil, processGroup: true)
        } catch {
            removeRegistry(id)
            sink.send(.error(id: id, code: .io, message: "\(error)"))
            return
        }

        if let stdin, let stdinFD = child.stdinWriteFD {
            Thread.detachNewThread {
                _ = writeAllFD(stdinFD, Array(stdin.utf8))
                Darwin.close(stdinFD)
            }
        }

        let readers = DispatchGroup()
        readers.enter()
        readers.enter()
        startReader(
            fd: child.stdoutReadFD, id: id, stream: .stdout, group: readers)
        startReader(
            fd: child.stderrReadFD, id: id, stream: .stderr, group: readers)

        let deadline: Date? = timeoutMs.map { Date(timeIntervalSinceNow: Double($0) / 1000.0) }
        let pid = child.pid
        let sink = self.sink
        Thread.detachNewThread { [self] in
            var status: Int32 = 0
            var timedOut = false
            while true {
                if flag.raw != KillFlag.none {
                    killProcess(pid, group: true)
                } else if !timedOut, let deadline, Date() >= deadline {
                    timedOut = true
                    killProcess(pid, group: true)
                }
                if pollWaitExited(pid, status: &status) { break }
                Thread.sleep(forTimeInterval: 0.002)
            }
            readers.wait()
            let terminal: Response
            if flag.raw == KillFlag.cancel {
                terminal = .error(id: id, code: .cancelled, message: "cancelled by client")
            } else if timedOut {
                terminal = .error(
                    id: id, code: .timeout,
                    message: "exceeded timeout of \(timeoutMs ?? 0) ms")
            } else {
                terminal = .exit(id: id, code: waitStatusExitCode(status))
            }
            self.removeRegistry(id)
            sink.send(terminal)
        }
    }

    private func removeRegistry(_ id: UInt64) {
        lock.lock()
        registry.removeValue(forKey: id)
        lock.unlock()
    }

    private func startReader(
        fd: Int32, id: UInt64, stream: KestrelRemoteProto.Stream, group: DispatchGroup
    ) {
        let sink = self.sink
        Thread.detachNewThread {
            var decoder = LossyUtf8Decoder()
            readPipeLoop(fd: fd) { chunk in
                let text = decoder.push(chunk)
                if !text.isEmpty {
                    return sink.send(.output(id: id, stream: stream, data: text))
                }
                return true
            }
            let tail = decoder.finish()
            if !tail.isEmpty {
                sink.send(.output(id: id, stream: stream, data: tail))
            }
            Darwin.close(fd)
            group.leave()
        }
    }

    /// Aborts the exec with `id` (wire Cancel): kills the child group and
    /// ends the stream with Cancelled unless it already exited.
    @discardableResult
    public func kill(_ id: UInt64) -> Bool {
        lock.lock()
        let flag = registry[id]
        lock.unlock()
        guard let flag else { return false }
        flag.raise(KillFlag.cancel)
        return true
    }

    /// Asks every running child to terminate (daemon EOF).
    public func shutdown() {
        lock.lock()
        let flags = Array(registry.values)
        lock.unlock()
        for flag in flags { flag.raise(KillFlag.shutdown) }
    }
}

#endif
