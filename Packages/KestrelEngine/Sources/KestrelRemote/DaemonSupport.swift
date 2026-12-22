// Shared macOS daemon infrastructure: framed response sink, bounded queues,
// POSIX process/PTY spawning and errno mapping for the stateful managers.
import Foundation

#if os(macOS)
import Darwin
import KestrelRemoteProto

/// Serialized writer for daemon response frames. Synchronous replies and
/// streamed session frames all go through one sink, so frames can never
/// interleave byte-wise; a slow consumer blocks the writer (backpressure).
public final class ResponseSink: @unchecked Sendable {
    public typealias Writer = @Sendable ([UInt8]) -> Bool

    private let lock = NSLock()
    private let writer: Writer

    public init(_ writer: @escaping Writer) {
        self.writer = writer
    }

    /// Encodes and writes one frame. Oversized responses are replaced by a
    /// terminal `Error` frame for the same request id. Returns `false` when
    /// the underlying writer failed (peer gone).
    @discardableResult
    public func send(_ response: Response) -> Bool {
        let frame: [UInt8]
        if let encoded = try? tryEncode(response) {
            frame = encoded
        } else if let fallback = try? tryEncode(
            Response.error(
                id: response.id, code: .internal,
                message: "response too large to frame"))
        {
            frame = fallback
        } else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return writer(frame)
    }

    /// A sink writing frames to the process's standard output.
    public static func stdout() -> ResponseSink {
        ResponseSink { frame in
            frame.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(
                        STDOUT_FILENO, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    written += n
                }
                return true
            }
        }
    }
}

/// Outcome of a bounded queue wait.
enum QueuePopResult<T> {
    case item(T)
    case timeout
    case closed
}

/// Bounded FIFO queue with condition-variable blocking, used for session
/// input queues (non-blocking producers, polling consumer) and session
/// output/batcher queues (blocking backpressure producers).
final class BoundedQueue<T>: @unchecked Sendable {
    private let condition = NSCondition()
    private var items: [T] = []
    private var closed = false
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// Blocks while full, then appends. Returns false when the queue is
    /// closed (consumer gone).
    @discardableResult
    func push(_ item: T) -> Bool {
        condition.lock()
        while items.count >= capacity && !closed {
            condition.wait(until: Date(timeIntervalSinceNow: 0.05))
        }
        if closed {
            condition.unlock()
            return false
        }
        items.append(item)
        condition.broadcast()
        condition.unlock()
        return true
    }

    /// Appends without blocking; false when full or closed.
    func tryPush(_ item: T) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        if closed || items.count >= capacity { return false }
        items.append(item)
        condition.broadcast()
        return true
    }

    /// Pops the next item, waiting up to `timeout` seconds (nil waits
    /// indefinitely).
    func pop(timeout: TimeInterval?) -> QueuePopResult<T> {
        condition.lock()
        let deadline = timeout.map { Date(timeIntervalSinceNow: $0) }
        while items.isEmpty {
            if closed {
                condition.unlock()
                return .closed
            }
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    condition.unlock()
                    return .timeout
                }
                if !condition.wait(until: Date(timeIntervalSinceNow: remaining)) {
                    if items.isEmpty {
                        if closed {
                            condition.unlock()
                            return .closed
                        }
                        if Date() >= deadline {
                            condition.unlock()
                            return .timeout
                        }
                    }
                }
            } else {
                condition.wait()
            }
        }
        let item = items.removeFirst()
        condition.broadcast()
        condition.unlock()
        return .item(item)
    }

    /// Closes the queue, dropping buffered items and waking every waiter.
    func close() {
        condition.lock()
        closed = true
        items.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }
}

// MARK: - Process spawning

enum SpawnFailure: Error, CustomStringConvertible {
    case failed(String)
    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

struct SpawnedProcess {
    let pid: pid_t
    let stdinWriteFD: Int32?
    let stdoutReadFD: Int32
    let stderrReadFD: Int32
}

/// NUL-terminated C string vector owned for the duration of a spawn call.
final class CStringVector {
    private(set) var pointers: [UnsafeMutablePointer<CChar>?] = []

    init(_ strings: [String]) {
        pointers.reserveCapacity(strings.count + 1)
        for string in strings {
            if let dup = strdup(string) {
                pointers.append(dup)
            } else {
                pointers.append(nil)
            }
        }
        pointers.append(nil)
    }

    deinit {
        for pointer in pointers {
            if let pointer { free(pointer) }
        }
    }
}

func posixErrorMessage(_ code: Int32) -> String {
    "\(String(cString: strerror(code))) (os error \(code))"
}

func setCloseOnExec(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFD)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
    }
}

func makeCloexecPipe() -> (read: Int32, write: Int32)? {
    var fds: [Int32] = [0, 0]
    let result = fds.withUnsafeMutableBufferPointer { buffer -> Int32 in
        pipe(buffer.baseAddress!)
    }
    guard result == 0 else { return nil }
    setCloseOnExec(fds[0])
    setCloseOnExec(fds[1])
    return (fds[0], fds[1])
}

/// Writes every byte to `fd`, retrying on EINTR. Returns false on error.
func writeAllFD(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    bytes.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return true }
        var written = 0
        while written < raw.count {
            let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            written += n
        }
        return true
    }
}

/// Resolves `program` against `PATH` when it contains no slash. Explicit
/// paths are returned unchanged (the exec error pipe reports failures).
func resolveExecutablePath(_ program: String, env: [String: String]) -> String? {
    if program.isEmpty { return nil }
    if program.contains("/") { return program }
    let pathValue =
        env["PATH"]
        ?? ProcessInfo.processInfo.environment["PATH"]
        ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    for rawDir in pathValue.split(separator: ":", omittingEmptySubsequences: false) {
        let dir = rawDir.isEmpty ? "." : String(rawDir)
        let candidate = dir.hasSuffix("/") ? dir + program : dir + "/" + program
        var info = stat()
        if stat(candidate, &info) == 0,
            (info.st_mode & S_IFMT) == S_IFREG,
            access(candidate, X_OK) == 0
        {
            return candidate
        }
    }
    return nil
}

/// Validates an explicit spawn cwd and returns its errno/message on failure.
func validateSpawnCwd(_ cwd: String?, program: String) throws {
    guard let cwd else { return }
    var info = stat()
    if stat(cwd, &info) != 0 {
        let code = errno
        throw SpawnFailure.failed(
            "failed to start \(debugQuoted(program)): \(posixErrorMessage(code))")
    }
    if (info.st_mode & S_IFMT) != S_IFDIR {
        throw SpawnFailure.failed(
            "failed to start \(debugQuoted(program)): Not a directory (os error \(ENOTDIR))")
    }
}

func debugQuoted(_ value: String) -> String {
    "\"\(value)\""
}

private func parentReadSpawnError(_ readFD: Int32, pid: pid_t, program: String) throws {
    var errnoValue: Int32 = 0
    var data = [UInt8](repeating: 0, count: MemoryLayout<Int32>.size)
    var got = 0
    let total = data.count
    while got < total {
        let n = data.withUnsafeMutableBytes { raw -> Int in
            Darwin.read(readFD, raw.baseAddress!.advanced(by: got), total - got)
        }
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        got += n
    }
    Darwin.close(readFD)
    guard got >= MemoryLayout<Int32>.size else { return }
    data.withUnsafeBytes { raw in
        errnoValue = raw.load(as: Int32.self)
    }
    var status: Int32 = 0
    _ = waitpid(pid, &status, 0)
    let code = errnoValue == 0 ? ENOENT : errnoValue
    throw SpawnFailure.failed(
        "failed to start \(debugQuoted(program)): \(posixErrorMessage(code))")
}

@_silgen_name("posix_spawn_file_actions_addchdir_np")
private func kestrelSpawnAddChdir(
    _ actions: UnsafeMutablePointer<posix_spawn_file_actions_t?>,
    _ path: UnsafePointer<CChar>
) -> Int32

/// Spawns a child process with pipes for stdout/stderr (and optionally
/// stdin) using posix_spawn. The child leads its own process group when
/// `processGroup` is true so termination kills the whole tree.
func spawnProcess(
    program: String,
    args: [String],
    cwd: String?,
    env: [String: String],
    stdinPipe: Bool,
    processGroup: Bool
) throws -> SpawnedProcess {
    guard let executable = resolveExecutablePath(program, env: env) else {
        throw SpawnFailure.failed(
            "failed to start \(debugQuoted(program)): No such file or directory (os error \(ENOENT))")
    }
    guard let stdoutPipe = makeCloexecPipe(),
        let stderrPipe = makeCloexecPipe()
    else {
        throw SpawnFailure.failed("failed to create pipes: \(posixErrorMessage(errno))")
    }
    var stdinPipeFDs: (read: Int32, write: Int32)?
    if stdinPipe {
        guard let pipe = makeCloexecPipe() else {
            Darwin.close(stdoutPipe.read); Darwin.close(stdoutPipe.write)
            Darwin.close(stderrPipe.read); Darwin.close(stderrPipe.write)
            throw SpawnFailure.failed("failed to create stdin pipe: \(posixErrorMessage(errno))")
        }
        stdinPipeFDs = pipe
    }
    let stdinChildFD: Int32
    if let stdinPipeFDs {
        stdinChildFD = stdinPipeFDs.read
    } else {
        stdinChildFD = open("/dev/null", O_RDONLY)
        guard stdinChildFD >= 0 else {
            Darwin.close(stdoutPipe.read); Darwin.close(stdoutPipe.write)
            Darwin.close(stderrPipe.read); Darwin.close(stderrPipe.write)
            throw SpawnFailure.failed(
                "failed to open /dev/null: \(posixErrorMessage(errno))")
        }
        setCloseOnExec(stdinChildFD)
    }

    let argv = CStringVector([program] + args)
    let envStrings = env.map { "\($0.key)=\($0.value)" }.sorted()
    let envv = CStringVector(envStrings)

    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    var flags: Int16 = 0
    if processGroup { flags |= Int16(POSIX_SPAWN_SETPGROUP) }
    posix_spawnattr_setflags(&attr, flags)
    if processGroup { posix_spawnattr_setpgroup(&attr, 0) }
    var actions: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_adddup2(&actions, stdinChildFD, STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stdoutPipe.write, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stderrPipe.write, STDERR_FILENO)
    if let cwd {
        let addResult = cwd.withCString { kestrelSpawnAddChdir(&actions, $0) }
        if addResult != 0 {
            Darwin.close(stdoutPipe.read); Darwin.close(stdoutPipe.write)
            Darwin.close(stderrPipe.read); Darwin.close(stderrPipe.write)
            Darwin.close(stdinChildFD)
            if let stdinPipeFDs { Darwin.close(stdinPipeFDs.write) }
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
            throw SpawnFailure.failed(
                "failed to start \(debugQuoted(program)): \(posixErrorMessage(addResult))")
        }
    }

    var pid: pid_t = 0
    let spawnResult: Int32 = argv.pointers.withUnsafeBufferPointer { argvBuf in
        envv.pointers.withUnsafeBufferPointer { envBuf in
            executable.withCString { pathPtr in
                posix_spawn(
                    &pid, pathPtr, &actions, &attr, argvBuf.baseAddress, envBuf.baseAddress)
            }
        }
    }
    posix_spawn_file_actions_destroy(&actions)
    posix_spawnattr_destroy(&attr)
    Darwin.close(stdinChildFD)
    if let stdinPipeFDs { Darwin.close(stdinPipeFDs.read) }
    Darwin.close(stdoutPipe.write)
    Darwin.close(stderrPipe.write)
    if spawnResult != 0 {
        Darwin.close(stdoutPipe.read)
        Darwin.close(stderrPipe.read)
        if let stdinPipeFDs { Darwin.close(stdinPipeFDs.write) }
        throw SpawnFailure.failed(
            "failed to start \(debugQuoted(program)): \(posixErrorMessage(spawnResult))")
    }
    return SpawnedProcess(
        pid: pid,
        stdinWriteFD: stdinPipeFDs?.write,
        stdoutReadFD: stdoutPipe.read,
        stderrReadFD: stderrPipe.read)
}

/// Spawns a child attached to a fresh pseudo-terminal (forkpty), returning
/// the child pid and the master fd in the parent.
func spawnPty(
    program: String,
    args: [String],
    cwd: String?,
    env: [String: String],
    cols: UInt16,
    rows: UInt16
) throws -> (pid: pid_t, master: Int32) {
    guard let executable = resolveExecutablePath(program, env: env) else {
        throw SpawnFailure.failed(
            "failed to start \(debugQuoted(program)): No such file or directory (os error \(ENOENT))")
    }
    try validateSpawnCwd(cwd, program: program)
    guard let errorPipe = makeCloexecPipe() else {
        throw SpawnFailure.failed("failed to create error pipe: \(posixErrorMessage(errno))")
    }
    let argv = CStringVector([program] + args)
    let envStrings = env.map { "\($0.key)=\($0.value)" }.sorted()
    let envv = CStringVector(envStrings)
    let errorWriteFD = errorPipe.write
    let cwdArg = cwd
    var master: Int32 = 0
    var size = winsize(
        ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)

    let pid: pid_t = argv.pointers.withUnsafeBufferPointer { argvBuf in
        envv.pointers.withUnsafeBufferPointer { envBuf in
            executable.withCString { pathPtr in
                let openPty: (UnsafePointer<CChar>?) -> pid_t = { cwdPtr in
                    let child = forkpty(&master, nil, nil, &size)
                    if child == 0 {
                        if let cwdPtr { _ = chdir(cwdPtr) }
                        _ = execve(pathPtr, argvBuf.baseAddress, envBuf.baseAddress)
                        var code = errno
                        _ = withUnsafeMutableBytes(of: &code) { raw in
                            Darwin.write(errorWriteFD, raw.baseAddress, raw.count)
                        }
                        _exit(127)
                    }
                    return child
                }
                if let cwdArg {
                    return cwdArg.withCString { cwdPtr in openPty(cwdPtr) }
                }
                return openPty(nil)
            }
        }
    }

    Darwin.close(errorPipe.write)
    if pid < 0 {
        let code = errno
        Darwin.close(errorPipe.read)
        throw SpawnFailure.failed(
            "failed to start \(debugQuoted(program)): \(posixErrorMessage(code))")
    }
    do {
        try parentReadSpawnError(errorPipe.read, pid: pid, program: program)
    } catch {
        if master >= 0 { Darwin.close(master) }
        throw error
    }
    setCloseOnExec(master)
    return (pid, master)
}

// MARK: - Child readers and wait helpers

enum PipeReadEvent {
    case data([UInt8])
    case eof
}

/// Reads a pipe fd to EOF, delivering 8 KiB chunks. Stops early when
/// `stop` becomes true.
func readPipeLoop(
    fd: Int32, chunkSize: Int = 8 * 1024, onChunk: ([UInt8]) -> Bool
) {
    var buffer = [UInt8](repeating: 0, count: max(1, chunkSize))
    while true {
        let n = buffer.withUnsafeMutableBytes { raw -> Int in
            Darwin.read(fd, raw.baseAddress, raw.count)
        }
        if n > 0 {
            let chunk = Array(buffer[0..<n])
            if !onChunk(chunk) { break }
            continue
        }
        if n < 0 && errno == EINTR { continue }
        break
    }
}

/// Extracts the shell-convention exit code from a `waitpid` status: the
/// exit code, or `128 + signal` when terminated by a signal.
func waitStatusExitCode(_ status: Int32) -> Int32 {
    let termsig = status & 0x7f
    if termsig == 0 {
        return (status >> 8) & 0xff
    }
    if termsig == 0x7f {
        return -1
    }
    return 128 + termsig
}

func waitStatusSignaled(_ status: Int32) -> Bool {
    let termsig = status & 0x7f
    return termsig != 0 && termsig != 0x7f
}

/// Signals a child (and its process group when `group` is true) with
/// SIGKILL, falling back to the direct child. Safe on already-reaped kids.
func killProcess(_ pid: pid_t, group: Bool) {
    if group {
        if kill(-pid, SIGKILL) == 0 { return }
    }
    _ = kill(pid, SIGKILL)
}

func signalProcessGroup(_ pid: pid_t, signal sig: Int32) {
    _ = kill(-pid, sig)
}

/// Non-blocking `waitpid(WNOHANG)`: returns nil while still running.
func pollWaitExited(_ pid: pid_t, status: UnsafeMutablePointer<Int32>) -> Bool {
    let result = waitpid(pid, status, WNOHANG)
    if result == pid { return true }
    if result < 0 && errno == ECHILD { return true }
    return false
}

/// Best-effort fsync of a directory.
func syncDirectory(_ path: String) {
    let fd = open(path, O_RDONLY)
    if fd >= 0 {
        _ = fsync(fd)
        Darwin.close(fd)
    }
}

#endif
