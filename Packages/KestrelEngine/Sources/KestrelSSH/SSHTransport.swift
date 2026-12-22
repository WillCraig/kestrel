// Blocking byte-stream transports with explicit monotonic deadlines.
//
// The SSH client keeps all socket I/O on a dedicated handshake/reader thread
// (or the caller's thread for sync connect). Reads and writes poll the file
// descriptor under the caller's deadline, so a stalled host can never hang
// teardown or bypass the connect timeout.
import Foundation
import Darwin

/// Low-level stream errors mapped by the client to `SSHError`.
enum SSHStreamError: Error, Equatable {
    case timeout
    case eof
    case io(Int32, String)
}

/// Abstract byte stream used by the packet codec (TCP sockets in production,
/// in-memory streams in unit tests).
protocol SSHByteStream: AnyObject {
    func writeAll(_ bytes: [UInt8], deadline: SSHDeadline?) throws
    func readExactly(_ count: Int, deadline: SSHDeadline?) throws -> [UInt8]
    func readLine(maxLength: Int, deadline: SSHDeadline?) throws -> [UInt8]
    func shutdown()
    func close()
}

private func sshErrnoString(_ code: Int32) -> String {
    String(cString: strerror(code))
}

/// POLLIN/POLLOUT helper that waits until `fd` is ready or `deadline` expires.
/// Returns true when ready, false on timeout. Throws `SSHStreamError.io` on
/// poll failure.
private func sshPoll(fd: Int32, events: Int16, deadline: SSHDeadline?) throws -> Bool {
    while true {
        if let deadline, deadline.expired {
            return false
        }
        let timeoutMS: Int32 = deadline?.pollMilliseconds ?? -1
        var pollFD = pollfd(fd: fd, events: events, revents: 0)
        let result = Darwin.poll(&pollFD, 1, timeoutMS)
        if result > 0 {
            return true
        }
        if result == 0 {
            return false
        }
        let code = errno
        if code == EINTR { continue }
        throw SSHStreamError.io(code, sshErrnoString(code))
    }
}

/// TCP socket byte stream (non-blocking fd + poll deadlines).
final class SSHSocketStream: SSHByteStream {
    private var fd: Int32
    private let lock = NSLock()
    private var isClosed = false
    private var readBuffer: [UInt8] = []
    private var readOffset = 0

    init(fd: Int32) {
        self.fd = fd
    }

    /// Opens a TCP connection to `host:port`, bounded by `deadline`.
    static func connect(
        host: String, port: UInt16, deadline: SSHDeadline?
    ) throws -> SSHSocketStream {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let first = result else {
            let message = status == 0
                ? "no addresses for host"
                : String(cString: gai_strerror(status))
            throw SSHError.unreachable("cannot resolve \(host): \(message)")
        }
        defer { freeaddrinfo(first) }
        var lastError = "connection failed"
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            cursor = info.pointee.ai_next
            if let deadline, deadline.expired {
                throw SSHError.timeout
            }
            let descriptor = Darwin.socket(
                info.pointee.ai_family,
                info.pointee.ai_socktype,
                info.pointee.ai_protocol)
            if descriptor < 0 {
                let code = errno
                lastError = "socket: \(sshErrnoString(code))"
                continue
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size))
            var noDelay: Int32 = 1
            _ = setsockopt(
                descriptor, IPPROTO_TCP, TCP_NODELAY, &noDelay,
                socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(descriptor, F_GETFL, 0)
            if flags < 0 || fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) < 0 {
                let code = errno
                lastError = "fcntl: \(sshErrnoString(code))"
                Darwin.close(descriptor)
                continue
            }
            let connectResult = Darwin.connect(
                descriptor, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if connectResult == 0 {
                return SSHSocketStream(fd: descriptor)
            }
            let connectErrno = errno
            if connectErrno == EINPROGRESS {
                do {
                    let ready = try sshPoll(fd: descriptor, events: Int16(POLLOUT), deadline: deadline)
                    if !ready {
                        Darwin.close(descriptor)
                        if let deadline, deadline.expired {
                            throw SSHError.timeout
                        }
                        lastError = "connection timed out"
                        continue
                    }
                    var socketError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(
                        descriptor, SOL_SOCKET, SO_ERROR, &socketError, &length) != 0
                    {
                        socketError = errno
                    }
                    if socketError == 0 {
                        return SSHSocketStream(fd: descriptor)
                    }
                    lastError = "connect: \(sshErrnoString(socketError))"
                    Darwin.close(descriptor)
                    continue
                } catch let error as SSHStreamError {
                    Darwin.close(descriptor)
                    if case .timeout = error { throw SSHError.timeout }
                    throw SSHError.unreachable("connect failed: \(error)")
                }
            }
            lastError = "connect: \(sshErrnoString(connectErrno))"
            Darwin.close(descriptor)
        }
        throw SSHError.unreachable("cannot connect to \(host):\(port): \(lastError)")
    }

    private func currentFD() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, fd >= 0 else {
            throw SSHStreamError.io(EBADF, "socket closed")
        }
        return fd
    }

    func shutdown() {
        lock.lock()
        if !isClosed, fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        lock.unlock()
    }

    func close() {
        lock.lock()
        if !isClosed {
            isClosed = true
            if fd >= 0 {
                _ = Darwin.close(fd)
                fd = -1
            }
        }
        lock.unlock()
    }

    private func bufferedCount() -> Int {
        readBuffer.count - readOffset
    }

    private func drainBuffer(_ count: Int) -> [UInt8] {
        let available = bufferedCount()
        let take = min(count, available)
        if take == 0 { return [] }
        let slice = Array(readBuffer[readOffset..<(readOffset + take)])
        readOffset += take
        if readOffset == readBuffer.count {
            readBuffer.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        return slice
    }

    private func fillBuffer(deadline: SSHDeadline?) throws {
        var temp = [UInt8](repeating: 0, count: 32 * 1024)
        while true {
            let descriptor = try currentFD()
            let ready = try sshPoll(fd: descriptor, events: Int16(POLLIN), deadline: deadline)
            guard ready else { throw SSHStreamError.timeout }
            let count: Int
            while true {
                let n = temp.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.recv(descriptor, base, raw.count, 0)
                }
                if n >= 0 {
                    count = n
                    break
                }
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    count = -2
                    break
                }
                throw SSHStreamError.io(code, sshErrnoString(code))
            }
            if count == -2 {
                if let deadline, deadline.expired { throw SSHStreamError.timeout }
                continue
            }
            if count == 0 {
                throw SSHStreamError.eof
            }
            if readOffset > 0 {
                readBuffer.removeFirst(readOffset)
                readOffset = 0
            }
            readBuffer.append(contentsOf: temp[0..<count])
            return
        }
    }

    func readExactly(_ count: Int, deadline: SSHDeadline?) throws -> [UInt8] {
        guard count >= 0 else {
            throw SSHStreamError.io(EINVAL, "negative read length")
        }
        if count == 0 { return [] }
        while bufferedCount() < count {
            try fillBuffer(deadline: deadline)
        }
        return drainBuffer(count)
    }

    func readLine(maxLength: Int, deadline: SSHDeadline?) throws -> [UInt8] {
        var line: [UInt8] = []
        while true {
            if bufferedCount() == 0 {
                try fillBuffer(deadline: deadline)
            }
            while readOffset < readBuffer.count {
                let byte = readBuffer[readOffset]
                readOffset += 1
                line.append(byte)
                if byte == 0x0A {
                    if readOffset == readBuffer.count {
                        readBuffer.removeAll(keepingCapacity: true)
                        readOffset = 0
                    }
                    return line
                }
                if line.count > maxLength {
                    throw SSHError.protocolError("SSH identification line too long")
                }
            }
        }
    }

    func writeAll(_ bytes: [UInt8], deadline: SSHDeadline?) throws {
        if bytes.isEmpty { return }
        var offset = 0
        while offset < bytes.count {
            let descriptor = try currentFD()
            let ready = try sshPoll(fd: descriptor, events: Int16(POLLOUT), deadline: deadline)
            guard ready else { throw SSHStreamError.timeout }
            let written: Int
            while true {
                let n = bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.send(
                        descriptor, base.advanced(by: offset), bytes.count - offset, 0)
                }
                if n >= 0 {
                    written = n
                    break
                }
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK {
                    written = -2
                    break
                }
                throw SSHStreamError.io(code, sshErrnoString(code))
            }
            if written == -2 {
                if let deadline, deadline.expired { throw SSHStreamError.timeout }
                continue
            }
            if written == 0 {
                throw SSHStreamError.io(EPIPE, "socket write returned zero")
            }
            offset += written
        }
    }
}

/// In-memory byte stream used by protocol vector tests.
final class MemoryByteStream: SSHByteStream {
    private let lock = NSLock()
    private var readBuffer: [UInt8]
    private var readOffset = 0
    private(set) var written: [UInt8] = []
    private var isShutdown = false
    private var isClosed = false

    init(readBytes: [UInt8] = []) {
        self.readBuffer = readBytes
    }

    func writeAll(_ bytes: [UInt8], deadline: SSHDeadline?) throws {
        lock.lock()
        written.append(contentsOf: bytes)
        lock.unlock()
    }

    func readExactly(_ count: Int, deadline: SSHDeadline?) throws -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        guard readBuffer.count - readOffset >= count else {
            throw SSHStreamError.eof
        }
        let slice = Array(readBuffer[readOffset..<(readOffset + count)])
        readOffset += count
        return slice
    }

    func readLine(maxLength: Int, deadline: SSHDeadline?) throws -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        var line: [UInt8] = []
        while readOffset < readBuffer.count {
            let byte = readBuffer[readOffset]
            readOffset += 1
            line.append(byte)
            if byte == 0x0A { return line }
            if line.count > maxLength {
                throw SSHError.protocolError("SSH identification line too long")
            }
        }
        throw SSHStreamError.eof
    }

    func shutdown() {
        lock.lock()
        isShutdown = true
        lock.unlock()
    }

    func close() {
        lock.lock()
        isClosed = true
        lock.unlock()
    }
}

/// Maps low-level stream failures into the public error taxonomy.
func sshMapStreamError(_ error: Error, duringConnect: Bool) -> SSHError {
    if let error = error as? SSHError {
        return error
    }
    if let streamError = error as? SSHStreamError {
        switch streamError {
        case .timeout:
            return .timeout
        case .eof:
            return duringConnect ? .closed : .closed
        case .io(let code, let message):
            if duringConnect {
                return .io("\(message) (errno \(code))")
            }
            return .io("\(message) (errno \(code))")
        }
    }
    return .io(String(describing: error))
}
