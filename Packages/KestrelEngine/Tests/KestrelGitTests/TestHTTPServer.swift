import Foundation
import Darwin

/// Minimal in-process HTTP/1.1 test server for the smart-HTTP fetch
/// fixture. Test-only; production code uses URLSession only.
final class TestHTTPServer {
    struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: [UInt8]
    }

    struct Response {
        var status: Int
        var headers: [String: String]
        var body: [UInt8]
        typealias ChunkEmitter = ([UInt8]) -> Bool
        /// Optional chunked streaming body. The closure receives an emitter
        /// returning false once the peer has closed the connection; TestHTTPServer
        /// wraps each emitted chunk in HTTP/1.1 chunked framing and closes the
        /// stream with a terminating zero chunk.
        var streamingBody: ((ChunkEmitter) -> Void)?

        init(
            status: Int,
            headers: [String: String] = [:],
            body: [UInt8] = [],
            streamingBody: ((ChunkEmitter) -> Void)? = nil
        ) {
            self.status = status
            self.headers = headers
            self.body = body
            self.streamingBody = streamingBody
        }
    }

    enum ServerError: Error, CustomStringConvertible {
        case socket(String)
        case bind(String)

        var description: String {
            switch self {
            case .socket(let message): return "test HTTP socket error: \(message)"
            case .bind(let message): return "test HTTP bind error: \(message)"
            }
        }
    }

    let port: UInt16
    private let listenFD: Int32
    private let handler: (Request) -> Response
    private let lock = NSLock()
    private var requestLog: [Request] = []
    private var stopRequested = false
    private var threadFinished = false
    private var thread: Thread?

    init(handler: @escaping (Request) -> Response) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ServerError.socket(String(cString: strerror(errno)))
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ServerError.bind(message)
        }
        guard listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ServerError.bind(message)
        }
        var bound = sockaddr_in()
        var boundLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(fd, sockaddrPointer, &boundLength)
            }
        }
        guard nameResult == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ServerError.bind(message)
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)
        self.handler = handler
        let worker = Thread { [weak self] in self?.acceptLoop() }
        worker.name = "kestrel-test-http-server"
        self.thread = worker
        worker.start()
    }

    deinit {
        stop()
    }

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return requestLog
    }

    func stop() {
        lock.lock()
        if stopRequested {
            lock.unlock()
            return
        }
        stopRequested = true
        lock.unlock()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            lock.lock()
            let finished = threadFinished
            lock.unlock()
            if finished { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        close(listenFD)
    }

    private func shouldStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private func acceptLoop() {
        while !shouldStop() {
            var descriptor = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 50)
            if ready <= 0 { continue }
            var clientAddress = sockaddr()
            var clientLength = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(listenFD, &clientAddress, &clientLength)
            if client < 0 { continue }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(
                client, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                socklen_t(MemoryLayout<timeval>.size))
            handleClient(client)
            close(client)
        }
        lock.lock()
        threadFinished = true
        lock.unlock()
    }

    private func findHeaderEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        let marker: [UInt8] = [0x0d, 0x0a, 0x0d, 0x0a]
        var index = 0
        while index + 4 <= bytes.count {
            if bytes[index] == marker[0], bytes[index + 1] == marker[1],
               bytes[index + 2] == marker[2], bytes[index + 3] == marker[3]
            {
                return index + 4
            }
            index += 1
        }
        return nil
    }

    private func handleClient(_ client: Int32) {
        var received: [UInt8] = []
        var headerEnd: Int?
        var buffer = [UInt8](repeating: 0, count: 4096)
        while headerEnd == nil {
            let count = buffer.withUnsafeMutableBytes { pointer in
                recv(client, pointer.baseAddress!, pointer.count, 0)
            }
            if count <= 0 { return }
            received.append(contentsOf: buffer[0..<count])
            headerEnd = findHeaderEnd(received)
            if received.count > 1 << 20 { return }
        }
        guard let headerEnd else { return }
        let headerText = String(decoding: received[0..<headerEnd], as: UTF8.self)
        let headerLines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = headerLines.first else { return }
        let requestParts = requestLine.split(separator: " ")
        guard requestParts.count >= 2 else { return }
        let method = String(requestParts[0])
        let path = String(requestParts[1])
        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        var body = Array(received[headerEnd...])
        while body.count < contentLength {
            let count = buffer.withUnsafeMutableBytes { pointer in
                recv(client, pointer.baseAddress!, pointer.count, 0)
            }
            if count <= 0 { break }
            body.append(contentsOf: buffer[0..<count])
        }
        if body.count > contentLength { body = Array(body.prefix(contentLength)) }

        let request = Request(method: method, path: path, headers: headers, body: body)
        lock.lock()
        requestLog.append(request)
        lock.unlock()
        let response = handler(request)
        writeResponse(response, to: client)
    }

    private func writeResponse(_ response: Response, to client: Int32) {
        let reasons: [Int: String] = [
            200: "OK", 301: "Moved Permanently", 302: "Found", 303: "See Other",
            307: "Temporary Redirect", 308: "Permanent Redirect",
            400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
            404: "Not Found", 500: "Internal Server Error",
        ]
        var head = "HTTP/1.1 \(response.status) \(reasons[response.status] ?? "OK")\r\n"
        for (key, value) in response.headers.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        if let streamingBody = response.streamingBody {
            let hasTransferEncoding = response.headers.keys.contains {
                $0.lowercased() == "transfer-encoding"
            }
            if !hasTransferEncoding {
                head += "Transfer-Encoding: chunked\r\n"
            }
            head += "Connection: close\r\n\r\n"
            guard Self.sendAll(client, Array(head.utf8)) else { return }
            let emit: ([UInt8]) -> Bool = { chunk in
                guard !chunk.isEmpty else { return true }
                var framed = Array("\(String(chunk.count, radix: 16))\r\n".utf8)
                framed.append(contentsOf: chunk)
                framed.append(contentsOf: [0x0d, 0x0a])
                return Self.sendAll(client, framed)
            }
            streamingBody(emit)
            _ = Self.sendAll(client, Array("0\r\n\r\n".utf8))
            return
        }
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var bytes = Array(head.utf8)
        bytes.append(contentsOf: response.body)
        _ = Self.sendAll(client, bytes)
    }

    private static func sendAll(_ client: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        return bytes.withUnsafeBufferPointer { pointer in
            while sent < pointer.count {
                let written = send(client, pointer.baseAddress! + sent, pointer.count - sent, 0)
                if written <= 0 { return false }
                sent += written
            }
            return true
        }
    }
}
